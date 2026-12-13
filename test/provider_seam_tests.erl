-module(provider_seam_tests).

%% The provider seam itself, not any particular provider: that
%% openrouter_provider_openrouter is reachable through the registry, is
%% byte-for-byte equivalent to the native modules it wraps, and that an
%% unknown route is rejected rather than guessed at.

-include_lib("eunit/include/eunit.hrl").
-include("openrouter.hrl").

default_route_is_openrouter_test() ->
    ?assertEqual(
        {ok, openrouter_provider_openrouter},
        openrouter_provider_registry:resolve(#{})).

explicit_openrouter_route_is_supported_test() ->
    ?assertEqual(
        {ok, openrouter_provider_openrouter},
        openrouter_provider_registry:resolve(#{provider_route => openrouter})).

unknown_route_is_rejected_test() ->
    ?assertEqual(
        {error, {unsupported_provider_route, unknown}},
        openrouter_provider_registry:resolve(#{provider_route => unknown})).

openrouter_request_contract_is_byte_equivalent_test() ->
    Messages = [
        #{<<"role">> => <<"system">>, <<"content">> => <<"Be concise.">>},
        #{<<"role">> => <<"user">>, <<"content">> => <<"Hello">>}
    ],
    Opts = #{
        model => <<"test/model">>,
        temperature => 0.25,
        max_tokens => 64
    },
    ?assertEqual(
        openrouter_chat:build_request(Messages, Opts),
        openrouter_provider_openrouter:build_chat_request(Messages, Opts)).

openrouter_response_contract_is_record_equivalent_test() ->
    {200, Body} = mock_openrouter:default_success_response(),
    ?assertEqual(
        openrouter_chat:parse_response(Body),
        openrouter_provider_openrouter:parse_chat_response(Body)).

openrouter_header_contract_is_equivalent_test() ->
    Auth = {ok, <<"sk-test">>},
    Extras = [{"X-Title", "contract"}],
    ?assertEqual(
        openrouter_http:headers(Auth, Extras),
        openrouter_provider_openrouter:headers(Auth, Extras)).

openrouter_error_contract_is_equivalent_test() ->
    {ok, Body} = openrouter_json:encode(#{
        <<"error">> => #{
            <<"code">> => 401,
            <<"message">> => <<"bad key">>
        }
    }),
    ?assertEqual(
        openrouter_error:classify(401, Body),
        openrouter_provider_openrouter:classify_error(401, Body)).

openrouter_stream_contract_is_equivalent_test() ->
    Chunk = <<"data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"},",
              "\"finish_reason\":null}]}\n\n">>,
    NativeState = openrouter_stream:new(),
    ProviderState = openrouter_provider_openrouter:new_stream(),
    ?assertEqual(
        openrouter_stream:feed(Chunk, NativeState),
        openrouter_provider_openrouter:stream_feed(
            Chunk, ProviderState)).

openrouter_stream_request_flag_is_preserved_test() ->
    Request = openrouter_chat:build_request(
        [#{<<"role">> => <<"user">>, <<"content">> => <<"Hi">>}],
        #{model => <<"test/model">>}),
    Prepared =
        openrouter_provider_openrouter:prepare_stream_request(Request),
    {ok, Decoded} = openrouter_json:decode(Prepared),
    ?assertEqual(true, maps:get(<<"stream">>, Decoded)).

chat_option_preflight_validates_provider_contract_test() ->
    ?assertEqual(
        ok,
        openrouter:validate_chat_opts(#{
            model => <<"test/model">>,
            auth_callback => fun() -> <<"sk-test">> end
        })),
    ?assertEqual(
        {error, {unsupported_provider_route, unknown}},
        openrouter:validate_chat_opts(#{
            provider_route => unknown,
            model => <<"test/model">>,
            auth_callback => fun() -> <<"sk-test">> end
        })).

auth_failure_is_provider_attributable_test() ->
    PreviousApp = application:get_env(erl_openrouter, api_key),
    PreviousOs = os:getenv("OPENROUTER_API_KEY"),
    application:unset_env(erl_openrouter, api_key),
    os:unsetenv("OPENROUTER_API_KEY"),
    try
        ?assertMatch(
            {error, #api_error{type = auth_error}},
            openrouter:validate_chat_opts(#{model => <<"test/model">>}))
    after
        restore_app_env(erl_openrouter, api_key, PreviousApp),
        restore_os_env("OPENROUTER_API_KEY", PreviousOs)
    end.

restore_app_env(App, Key, undefined) ->
    application:unset_env(App, Key);
restore_app_env(App, Key, {ok, Value}) ->
    application:set_env(App, Key, Value).

restore_os_env(Name, false) ->
    os:unsetenv(Name);
restore_os_env(Name, Value) ->
    os:putenv(Name, Value).
