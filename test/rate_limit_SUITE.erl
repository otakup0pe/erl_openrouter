-module(rate_limit_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("openrouter.hrl").

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1,
         init_per_testcase/2, end_per_testcase/2]).
-export([
    retry_on_429/1,
    retry_on_500/1,
    retry_on_502/1,
    gives_up_after_max_retries/1,
    succeeds_after_retry/1,
    whole_call_timeout_includes_retry_delay/1,
    neutral_route_endpoint_and_scope/1
]).

all() -> [{group, rate_limit}].

groups() ->
    [{rate_limit, [sequence], [
        retry_on_429,
        retry_on_500,
        retry_on_502,
        gives_up_after_max_retries,
        succeeds_after_retry,
        whole_call_timeout_includes_retry_delay,
        neutral_route_endpoint_and_scope
    ]}].

init_per_suite(Config) ->
    application:ensure_all_started(cowboy),
    application:ensure_all_started(inets),
    application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_testcase(_TC, Config) ->
    ok = mock_openrouter:start(),
    Port = mock_openrouter:port(),
    BaseUrl = "http://localhost:" ++ integer_to_list(Port) ++ "/api/v1",
    {ok, Pid} = openrouter_client:start_link(#{
        base_url => BaseUrl,
        auth_callback => fun() -> {ok, <<"sk-test">>} end,
        backoff_base => 10,
        backoff_max => 10
    }),
    unlink(Pid),
    [{client_pid, Pid}, {base_url, BaseUrl} | Config].

end_per_testcase(_TC, Config) ->
    Pid = proplists:get_value(client_pid, Config),
    gen_server:stop(Pid),
    mock_openrouter:stop().

%% Tests

msg() ->
    [#{<<"role">> => <<"user">>, <<"content">> => <<"hi">>}].

expected_attempts() ->
    4.

retry_on_429(_Config) ->
    %% Server returns 429, client should retry
    {ok, ErrorBody} = openrouter_json:encode(#{
        <<"error">> => #{<<"code">> => 429, <<"message">> => <<"Rate limited">>}
    }),
    mock_openrouter:set_response({429, ErrorBody}),
    {error, Error} = openrouter:chat(msg()),
    ?assertEqual(rate_limited, Error#api_error.type),
    ?assertEqual(expected_attempts(), mock_openrouter:request_count()).

retry_on_500(_Config) ->
    {ok, ErrorBody} = openrouter_json:encode(#{
        <<"error">> => #{<<"code">> => 500, <<"message">> => <<"Internal server error">>}
    }),
    mock_openrouter:set_response({500, ErrorBody}),
    {error, Error} = openrouter:chat(msg()),
    ?assertEqual(server_error, Error#api_error.type),
    ?assertEqual(expected_attempts(), mock_openrouter:request_count()).

retry_on_502(_Config) ->
    {ok, ErrorBody} = openrouter_json:encode(#{
        <<"error">> => #{<<"code">> => 502, <<"message">> => <<"Bad gateway">>}
    }),
    mock_openrouter:set_response({502, ErrorBody}),
    {error, Error} = openrouter:chat(msg()),
    ?assertEqual(server_error, Error#api_error.type),
    ?assertEqual(expected_attempts(), mock_openrouter:request_count()).

gives_up_after_max_retries(_Config) ->
    {ok, ErrorBody} = openrouter_json:encode(#{
        <<"error">> => #{<<"code">> => 429, <<"message">> => <<"Rate limited">>}
    }),
    mock_openrouter:set_response({429, ErrorBody}),
    {error, _} = openrouter:chat(msg(), #{max_retries => 1}),
    ?assertEqual(2, mock_openrouter:request_count()).

succeeds_after_retry(_Config) ->
    %% First 2 requests return 429, third succeeds
    Counter = counters:new(1, []),
    {ok, SuccessBody} = openrouter_json:encode(#{
        <<"id">> => <<"gen-retry-ok">>,
        <<"model">> => <<"test">>,
        <<"choices">> => [#{
            <<"message">> => #{<<"role">> => <<"assistant">>, <<"content">> => <<"Finally!">>},
            <<"finish_reason">> => <<"stop">>
        }],
        <<"usage">> => #{<<"prompt_tokens">> => 5, <<"completion_tokens">> => 2, <<"total_tokens">> => 7}
    }),
    {ok, ErrorBody} = openrouter_json:encode(#{
        <<"error">> => #{<<"code">> => 429, <<"message">> => <<"Rate limited">>}
    }),
    mock_openrouter:set_handler(fun(_Method, _Endpoint, _Body, _Headers, Req) ->
        counters:add(Counter, 1, 1),
        N = counters:get(Counter, 1),
        {Status, Body} = case N of
            X when X =< 2 -> {429, ErrorBody};
            _ -> {200, SuccessBody}
        end,
        Req2 = cowboy_req:reply(Status,
            #{<<"content-type">> => <<"application/json">>},
            Body, Req),
        {ok, Req2, done}
    end),
    {ok, Response} = openrouter:chat(msg()),
    ?assertEqual(<<"gen-retry-ok">>, Response#chat_response.id),
    ?assertEqual(3, mock_openrouter:request_count()).


whole_call_timeout_includes_retry_delay(_Config) ->
    {ok, ErrorBody} = openrouter_json:encode(#{
        <<"error">> => #{<<"code">> => 429, <<"message">> => <<"slow down">>}
    }),
    mock_openrouter:set_response(
        {429, #{<<"retry-after">> => <<"5">>}, ErrorBody}),
    OldTimeout = application:get_env(erl_openrouter, call_timeout),
    application:set_env(erl_openrouter, call_timeout, 500),
    try
        ?assertExit({timeout, _}, openrouter:chat(msg()))
    after
        case OldTimeout of
            {ok, Milliseconds} ->
                application:set_env(erl_openrouter, call_timeout, Milliseconds);
            undefined ->
                application:unset_env(erl_openrouter, call_timeout)
        end
    end.

neutral_route_endpoint_and_scope(Config) ->
    BaseUrl = proplists:get_value(base_url, Config),
    Endpoint = list_to_binary(BaseUrl ++ "/"),
    Opts = #{
        endpoint => Endpoint,
        base_url => BaseUrl ++ "/wrong",
        model => <<"test/model">>
    },
    Messages = openrouter_backend:to_neutral_messages(msg()),
    Rejected = Opts#{credential_scope => wrong_scope},
    lists:foreach(
        fun({error, Error}) ->
            ?assertEqual(invalid_request, erl_llm:error_type(Error)),
            ?assertEqual({unsupported_credential_scope, wrong_scope},
                         maps:get(reason, erl_llm:error_metadata(Error)))
        end,
        [openrouter_backend:validate_chat_opts(Rejected),
         openrouter_backend:send_chat(Messages, Rejected),
         openrouter_backend:send_embeddings(<<"hello">>, Rejected)]),
    ?assertEqual(0, mock_openrouter:request_count()),
    Routed = Opts#{credential_scope => default},
    ?assertMatch({ok, _}, openrouter_backend:send_chat(Messages, Routed)),
    ?assertMatch(#{endpoint := chat_completions}, mock_openrouter:last_request()),
    {ok, EmbeddingsBody} = openrouter_json:encode(#{
        <<"model">> => <<"test/model">>,
        <<"data">> => [#{<<"index">> => 0, <<"embedding">> => [0.1]}]
    }),
    mock_openrouter:set_response({200, EmbeddingsBody}),
    ?assertMatch({ok, _}, openrouter_backend:send_embeddings(<<"hello">>, Routed)),
    ?assertMatch(#{endpoint := embeddings}, mock_openrouter:last_request()),
    ?assertEqual(2, mock_openrouter:request_count()).
