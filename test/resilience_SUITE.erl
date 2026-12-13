-module(resilience_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("openrouter.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1,
         init_per_testcase/2, end_per_testcase/2]).
-export([
    auth_fail_fast_no_http/1,
    stream_opt_rejected/1,
    all_errors_are_api_error/1,
    retry_after_header_respected/1,
    retry_after_absent_leaves_no_metadata/1
]).

all() -> [
    auth_fail_fast_no_http,
    stream_opt_rejected,
    all_errors_are_api_error,
    retry_after_header_respected,
    retry_after_absent_leaves_no_metadata
].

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
    {ok, ClientPid} = openrouter_client:start_link(#{
        base_url => BaseUrl,
        auth_callback => fun() -> {ok, <<"sk-test">>} end,
        max_retries => 0
    }),
    unlink(ClientPid),
    [{client_pid, ClientPid}, {base_url, BaseUrl} | Config].

end_per_testcase(_TC, Config) ->
    Pid = proplists:get_value(client_pid, Config),
    case is_process_alive(Pid) of
        true -> ok = gen_server:stop(Pid);
        false -> ok
    end,
    mock_openrouter:stop().

msg() ->
    [#{<<"role">> => <<"user">>, <<"content">> => <<"hi">>}].

chat_opts() ->
    #{max_retries => 0}.

auth_fail_fast_no_http(Config) ->
    gen_server:stop(proplists:get_value(client_pid, Config)),
    OldKey = os:getenv("OPENROUTER_API_KEY"),
    os:unsetenv("OPENROUTER_API_KEY"),
    OldAppKey = application:get_env(erl_openrouter, api_key),
    application:unset_env(erl_openrouter, api_key),
    BaseUrl = proplists:get_value(base_url, Config),
    {ok, NoAuthPid} = openrouter_client:start_link(#{base_url => BaseUrl}),
    unlink(NoAuthPid),
    CountBefore = mock_openrouter:request_count(),
    {error, Err} = openrouter:chat(msg(), chat_opts()),
    ?assertEqual(auth_error, Err#api_error.type),
    ?assertEqual(local, maps:get(source, Err#api_error.metadata)),
    Opts = #{model => <<"test/model">>},
    {error, BackendError} = openrouter_backend:validate_chat_opts(Opts),
    ?assertEqual(auth_error, erl_llm:error_type(BackendError)),
    ?assertEqual(ok, openrouter_backend:validate_chat_opts(
        Opts#{auth_callback => fun() -> {ok, <<"sk-test">>} end})),
    ?assertEqual(CountBefore, mock_openrouter:request_count()),
    gen_server:stop(NoAuthPid),
    restore_os_env("OPENROUTER_API_KEY", OldKey),
    restore_app_env(erl_openrouter, api_key, OldAppKey).

stream_opt_rejected(_Config) ->
    {error, {stream_not_supported, _}} = openrouter:chat(
        msg(), (chat_opts())#{stream => true}).

all_errors_are_api_error(_Config) ->
    {ok, ErrorBody} = openrouter_json:encode(#{
        <<"error">> => #{<<"code">> => 500, <<"message">> => <<"boom">>}
    }),
    mock_openrouter:set_response({500, ErrorBody}),
    {error, ServerErr} = openrouter:chat(msg(), chat_opts()),
    ?assert(is_record(ServerErr, api_error)),
    ?assertEqual(remote, maps:get(source, ServerErr#api_error.metadata)).

retry_after_header_respected(_Config) ->
    {ok, ErrorBody} = openrouter_json:encode(#{
        <<"error">> => #{<<"code">> => 429, <<"message">> => <<"slow down">>}
    }),
    mock_openrouter:set_response(
        {429, #{<<"retry-after">> => <<"2">>}, ErrorBody}),
    {error, Err} = openrouter:chat(msg(), chat_opts()),
    ?assertEqual(rate_limited, Err#api_error.type),
    ?assertEqual(2000, maps:get(retry_after_ms, Err#api_error.metadata)).

retry_after_absent_leaves_no_metadata(_Config) ->
    {ok, ErrorBody} = openrouter_json:encode(#{
        <<"error">> => #{<<"code">> => 429, <<"message">> => <<"slow down">>}
    }),
    mock_openrouter:set_response({429, ErrorBody}),
    {error, Err} = openrouter:chat(msg(), chat_opts()),
    ?assertEqual(rate_limited, Err#api_error.type),
    ?assertNot(maps:is_key(retry_after_ms, Err#api_error.metadata)).

restore_os_env(Name, false) ->
    os:unsetenv(Name);
restore_os_env(Name, Value) ->
    os:putenv(Name, Value).

restore_app_env(App, Key, undefined) ->
    application:unset_env(App, Key);
restore_app_env(App, Key, {ok, Value}) ->
    application:set_env(App, Key, Value).
