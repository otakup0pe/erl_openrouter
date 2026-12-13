-module(openrouter_backend_contract_tests).

-include_lib("eunit/include/eunit.hrl").
-include("openrouter.hrl").

provider_contract_test() ->
    _ = code:ensure_loaded(openrouter_backend),
    ?assert(erlang:function_exported(
        openrouter_backend, contract_version, 0)),
    ?assertEqual(openrouter, openrouter_backend:id()).

%% Asserted as properties of the module rather than a frozen copy of the
%% list: a copy breaks on every correct addition and still cannot see a
%% capability declared with no implementation behind it.
declared_capabilities_are_backed_test() ->
    _ = code:ensure_loaded(openrouter_backend),
    Capabilities = openrouter_backend:capabilities(),
    ?assert(lists:all(fun is_atom/1, Capabilities)),
    ?assertEqual(
        lists:usort(Capabilities),
        lists:sort(Capabilities)),
    ?assert(lists:member(chat, Capabilities)),
    ?assertEqual(
        lists:member(embeddings, Capabilities),
        erlang:function_exported(openrouter_backend, send_embeddings, 2)).

contract_version_matches_erl_llm_test() ->
    ?assertEqual(
        erl_llm:contract_version(),
        openrouter_backend:contract_version()).

%% `send_chat/2' is the one-attempt boundary. The public facade owns
%% standalone retries and an external orchestrator owns routed retries.
send_chat_is_the_only_chat_entry_point_test() ->
    _ = code:ensure_loaded(openrouter_backend),
    ?assert(erlang:function_exported(openrouter_backend, send_chat, 2)),
    ?assertNot(erlang:function_exported(openrouter_backend, chat, 2)).

send_embeddings_is_the_one_attempt_entry_point_test() ->
    _ = code:ensure_loaded(openrouter_backend),
    ?assert(erlang:function_exported(
        openrouter_backend, send_embeddings, 2)),
    ?assert(erlang:function_exported(
        openrouter_client, embeddings_once, 2)).

neutral_embedding_result_conformance_test() ->
    {ok, Body} = openrouter_json:encode(#{
        <<"model">> => <<"openai/text-embedding-3-small">>,
        <<"data">> => [
            #{<<"index">> => 0, <<"embedding">> => [0.1, -0.2]},
            #{<<"index">> => 1, <<"embedding">> => [0.3, 0.4]}
        ],
        <<"usage">> => #{
            <<"prompt_tokens">> => 4,
            <<"total_tokens">> => 4
        }
    }),
    {ok, Native} = openrouter_embeddings:parse_response(Body),
    {ok, Response} =
        openrouter_backend:translate_embedding_response(Native),
    ?assertEqual(ok, erl_llm:validate_embedding_result({ok, Response})),
    Embeddings = erl_llm:embedding_response_embeddings(Response),
    ?assertEqual([0, 1],
                 [erl_llm:embedding_index(E) || E <- Embeddings]),
    ?assertEqual([[0.1, -0.2], [0.3, 0.4]],
                 [erl_llm:embedding_vector(E) || E <- Embeddings]),
    Usage = erl_llm:embedding_response_usage(Response),
    ?assertEqual(4, erl_llm:usage_input_tokens(Usage)),
    ?assertEqual(0, erl_llm:usage_output_tokens(Usage)),
    ?assertEqual(4, erl_llm:usage_total_tokens(Usage)).

neutral_result_conformance_test() ->
    {200, Body} = mock_openrouter:default_success_response(),
    {ok, Response} = openrouter_chat:parse_response(Body),
    Result = openrouter_backend:translate_response(Response),
    ?assertEqual(ok, erl_llm:validate_result(Result)).

provider_message_state_survives_tool_turn_replay_test() ->
    RawMessage = #{
        <<"role">> => <<"assistant">>,
        <<"content">> => [
            #{<<"type">> => <<"thinking">>,
              <<"thinking">> => <<"private chain">>},
            #{<<"type">> => <<"text">>,
              <<"text">> => <<"working">>}
        ],
        <<"reasoning">> => <<"working">>,
        <<"reasoning_details">> => [
            #{<<"type">> => <<"reasoning.encrypted">>,
              <<"data">> => <<"signed-state">>}
        ],
        <<"tool_calls">> => [#{
            <<"id">> => <<"call-1">>,
            <<"type">> => <<"function">>,
            <<"function">> => #{
                <<"name">> => <<"lookup">>,
                <<"arguments">> => <<"{\"key\":\"value\"}">>
            }
        }]
    },
    Native = #chat_response{
        id = <<"response-1">>,
        model = <<"test/model">>,
        choices = [#{
            <<"index">> => 0,
            <<"message">> => RawMessage,
            <<"finish_reason">> => <<"tool_calls">>
        }],
        usage = #{}
    },
    {ok, Response} = openrouter_backend:translate_response(Native),
    [Output] = erl_llm:response_outputs(Response),
    Message = erl_llm:output_message(Output),
    ?assertEqual(<<"working">>, erl_llm:message_content(Message)),
    ?assertEqual(
        [RawMessage],
        openrouter_backend:from_neutral_messages([Message])).

%% Every local reason an adapter module can hand back must survive
%% translation, or it reaches the caller as a function_clause
%% crash instead of an error return. Each reason here is taken from the
%% producer that really raises or returns it, so introducing a new one
%% without widening ?IS_LOCAL_REASON fails this test rather than a
%% caller in production.
local_reasons_all_translate_test() ->
    lists:foreach(
        fun(Reason) ->
            Error = openrouter_backend:translate_error(Reason),
            ?assertEqual(ok, erl_llm:validate_result({error, Error})),
            ?assertEqual(invalid_request, erl_llm:error_type(Error)),
            Metadata = erl_llm:error_metadata(Error),
            ?assertEqual(local, maps:get(source, Metadata)),
            ?assertEqual(openrouter, maps:get(provider, Metadata)),
            ?assertEqual(Reason, maps:get(reason, Metadata))
        end,
        produced_local_reasons()).

%% These are also exactly what openrouter:chat/2 unwraps back into the
%% raw tuple callers have always matched on. A producer that stops
%% raising, or a kind added to ?IS_LOCAL_REASON with nothing producing
%% it, shows up here.
local_reasons_cover_every_kind_test() ->
    Kinds = [element(1, Reason) || Reason <- produced_local_reasons()],
    ?assertEqual(
        lists:usort([duplicate_tool_name, invalid_tool, invalid_tool_choice,
                     stream_not_supported, unsupported_provider_route]),
        lists:usort(Kinds)).

%% A response body this client could not read has to survive the same
%% round trip, or it reaches the core as a function_clause crash
%% instead of an error return -- and callers match on the raw tuple, so
%% native_error/1 has to hand exactly that back. Each reason comes from
%% the parser that really returns it, chat's included.
response_reasons_all_translate_test() ->
    lists:foreach(
        fun(Reason) ->
            Error = openrouter_backend:translate_error(Reason),
            ?assertEqual(ok, erl_llm:validate_result({error, Error})),
            ?assertEqual(malformed_response, erl_llm:error_type(Error)),
            Metadata = erl_llm:error_metadata(Error),
            ?assertEqual(remote, maps:get(source, Metadata)),
            ?assertEqual(Reason, maps:get(reason, Metadata)),
            ?assertEqual(Reason, openrouter_backend:native_error(Error))
        end,
        produced_response_reasons()).

response_reasons_cover_every_kind_test() ->
    Kinds = [element(1, Reason) || Reason <- produced_response_reasons()],
    ?assertEqual(
        lists:usort([unexpected_response, parse_error]),
        lists:usort(Kinds)).

provider_tool_definition_is_preserved_test() ->
    Native = weather_tool(),
    Neutral = erl_llm:new_tool(#{
        name => <<"get_weather">>,
        provider_data => #{openrouter => Native}
    }),
    ?assertEqual(
        #{tools => [Native]},
        openrouter_backend:translate_opts(#{tools => [Neutral]})).

neutral_tools_are_translated_test() ->
    Neutral = erl_llm:new_tool(#{
        name => <<"get_weather">>,
        description => <<"Get weather for a city">>,
        parameters => weather_parameters()
    }),
    ?assertEqual(
        #{tools => [weather_tool()]},
        openrouter_backend:translate_opts(#{tools => [Neutral]})).

opts_without_tools_are_untouched_test() ->
    Opts = #{model => <<"test/model">>, temperature => 0.5},
    ?assertEqual(Opts, openrouter_backend:translate_opts(Opts)).

%% -- Fixtures --------------------------------------------------------

weather_parameters() ->
    #{<<"type">> => <<"object">>,
      <<"properties">> => #{<<"city">> => #{<<"type">> => <<"string">>}}}.

weather_tool() ->
    #tool{function = #tool_function{
        name = <<"get_weather">>,
        description = <<"Get weather for a city">>,
        parameters = weather_parameters()
    }}.

%% Drive each producer rather than hand-writing the tuples it emits.
produced_local_reasons() ->
    Tool = weather_tool(),
    [
        raised(fun() ->
            openrouter_chat:build_request([], #{stream => true})
        end),
        raised(fun() ->
            openrouter_chat:build_request([], #{tools => [Tool, Tool]})
        end),
        raised(fun() ->
            openrouter_chat:build_request([], #{tools => [not_a_tool]})
        end),
        raised(fun() ->
            openrouter_chat:build_request(
                [], #{tools => [Tool], tool_choice => not_a_choice})
        end),
        returned(fun() ->
            openrouter_provider_registry:resolve(#{provider_route => unknown})
        end)
    ].

%% Drive each parser rather than hand-writing the tuples it emits.
produced_response_reasons() ->
    [
        returned_reason(fun() ->
            openrouter_models:parse_response(<<"{\"no_data\":1}">>)
        end),
        returned_reason(fun() ->
            openrouter_credits:parse_response(<<"not json at all">>)
        end),
        returned_reason(fun() ->
            openrouter_chat:parse_response(<<"not json at all">>)
        end)
    ].

returned_reason(Fun) ->
    {error, {_Kind, _} = Reason} = Fun(),
    Reason.

raised(Fun) ->
    try Fun() of
        Built -> erlang:error({expected_a_raised_reason, Built})
    catch
        error:{Kind, _} = Reason when ?IS_RAISED_LOCAL_REASON(Kind) ->
            Reason
    end.

returned(Fun) ->
    {error, {Kind, _} = Reason} = Fun(),
    true = Kind =:= unsupported_provider_route,
    Reason.
