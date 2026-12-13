-module(async_worker_SUITE).

-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("openrouter.hrl").

-export([all/0, groups/0, init_per_suite/1, end_per_suite/1,
         init_per_testcase/2, end_per_testcase/2]).
-export([
    concurrent_chat_calls_run_in_parallel/1,
    error_response_propagates_and_client_survives/1,
    gen_server_stays_responsive_during_long_call/1,
    many_concurrent_calls_all_complete/1
]).

all() -> [{group, async_worker}].

groups() ->
    [{async_worker, [sequence], [
        concurrent_chat_calls_run_in_parallel,
        error_response_propagates_and_client_survives,
        gen_server_stays_responsive_during_long_call,
        many_concurrent_calls_all_complete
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
    application:set_env(erl_openrouter, api_key, <<"sk-test-key">>),
    application:set_env(erl_openrouter, base_url, BaseUrl),
    {ok, Pid} = openrouter_client:start_link(#{
        base_url => BaseUrl,
        auth_callback => fun() -> {ok, <<"sk-test-key">>} end,
        max_retries => 0
    }),
    unlink(Pid),
    [{client_pid, Pid}, {base_url, BaseUrl} | Config].

end_per_testcase(_TC, Config) ->
    Pid = proplists:get_value(client_pid, Config),
    gen_server:stop(Pid),
    mock_openrouter:stop(),
    application:unset_env(erl_openrouter, api_key).

%%--------------------------------------------------------------------
%% Tests
%%--------------------------------------------------------------------

concurrent_chat_calls_run_in_parallel(_Config) ->
    mock_openrouter:hold_requests(self()),
    Messages = [#{<<"role">> => <<"user">>, <<"content">> => <<"Hello">>}],
    N = 3,
    spawn_calls(N, Messages),
    Handlers = collect_waiting_handlers(N, []),
    ?assertEqual(N, mock_openrouter:request_count()),
    ok = mock_openrouter:release_requests(Handlers),
    Results = collect_results(N, []),
    [?assertMatch({ok, #chat_response{}}, R) || R <- Results].

error_response_propagates_and_client_survives(_Config) ->
    mock_openrouter:set_response(
      chat_completions,
      {500, <<"{\"error\": {\"code\": 500, \"message\": \"boom\"}}">>}),
    Messages = [#{<<"role">> => <<"user">>, <<"content">> => <<"Hello">>}],
    Result = openrouter:chat(Messages),
    ?assertMatch({error, _}, Result),
    ?assert(is_process_alive(whereis(openrouter_client))),
    mock_openrouter:reset(),
    {ok, _} = openrouter:chat(Messages),
    ok.

gen_server_stays_responsive_during_long_call(_Config) ->
    mock_openrouter:hold_requests(self()),
    Messages = [#{<<"role">> => <<"user">>, <<"content">> => <<"Slow">>}],
    spawn_calls(1, Messages),
    [FirstHandler] = collect_waiting_handlers(1, []),
    spawn_calls(1, Messages),
    [SecondHandler] = collect_waiting_handlers(1, []),
    ?assertNotEqual(FirstHandler, SecondHandler),
    ok = mock_openrouter:release_requests([FirstHandler, SecondHandler]),
    Results = collect_results(2, []),
    [?assertMatch({ok, #chat_response{}}, R) || R <- Results].

many_concurrent_calls_all_complete(_Config) ->
    mock_openrouter:hold_requests(self()),
    Messages = [#{<<"role">> => <<"user">>, <<"content">> => <<"Hi">>}],
    N = 10,
    spawn_calls(N, Messages),
    Handlers = collect_waiting_handlers(N, []),
    ?assertEqual(N, mock_openrouter:request_count()),
    ok = mock_openrouter:release_requests(Handlers),
    Results = collect_results(N, []),
    [?assertMatch({ok, #chat_response{}}, R) || R <- Results].

spawn_calls(N, Messages) ->
    Self = self(),
    lists:foreach(fun(I) ->
        spawn_link(fun() ->
            Result = openrouter:chat(Messages),
            Self ! {done, I, Result}
        end)
    end, lists:seq(1, N)).

collect_waiting_handlers(0, Acc) ->
    Acc;
collect_waiting_handlers(N, Acc) ->
    receive
        {mock_openrouter_waiting, Handler} ->
            collect_waiting_handlers(N - 1, [Handler | Acc])
    after 5000 ->
        ct:fail({timeout_waiting_for_handlers, N, length(Acc)})
    end.

collect_results(0, Acc) ->
    Acc;
collect_results(N, Acc) ->
    receive
        {done, _I, Result} ->
            collect_results(N - 1, [Result | Acc])
    after 5000 ->
        ct:fail({timeout_waiting_for_results, N, length(Acc)})
    end.
