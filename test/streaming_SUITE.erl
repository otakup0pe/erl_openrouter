-module(streaming_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("eunit/include/eunit.hrl").
-include("openrouter.hrl").

-export([all/0, groups/0,
         init_per_suite/1, end_per_suite/1,
         init_per_group/2, end_per_group/2,
         init_per_testcase/2, end_per_testcase/2]).

-export([
    stream_content_basic/1,
    stream_finish_reason/1,
    stream_done_event/1,
    stream_timeout/1,
    stream_tool_call/1,
    stream_partial_chunks/1,
    stream_cancel/1,
    stream_incomplete/1,
    stream_reports_upstream_error/1,
    stream_through_client/1,
    stream_explicit_openrouter_route/1,
    stream_unknown_route_rejected/1,
    stream_client_capacity/1
]).

%% -- CT callbacks ----------------------------------------------------

all() -> [{group, streaming}, {group, client_streaming}].

groups() ->
    [{streaming, [sequence], [
        stream_content_basic,
        stream_finish_reason,
        stream_done_event,
        stream_timeout,
        stream_tool_call,
        stream_partial_chunks,
        stream_cancel,
        stream_incomplete,
        stream_reports_upstream_error
    ]},
    {client_streaming, [sequence], [
        stream_through_client,
        stream_explicit_openrouter_route,
        stream_unknown_route_rejected,
        stream_client_capacity
    ]}].

init_per_suite(Config) ->
    application:ensure_all_started(cowboy),
    application:ensure_all_started(inets),
    application:ensure_all_started(ssl),
    Config.

end_per_suite(_Config) ->
    ok.

init_per_group(_Group, Config) ->
    Config.

end_per_group(_Group, _Config) ->
    ok.

init_per_testcase(TC, Config) when TC =:= stream_through_client;
                                   TC =:= stream_explicit_openrouter_route;
                                   TC =:= stream_unknown_route_rejected;
                                   TC =:= stream_client_capacity ->
    ok = mock_openrouter:start(),
    Port = mock_openrouter:port(),
    BaseUrl = "http://localhost:" ++ integer_to_list(Port) ++ "/api/v1",
    application:set_env(erl_openrouter, api_key, <<"sk-test-client-stream">>),
    ClientOpts = case TC of
        stream_client_capacity ->
            #{base_url => BaseUrl, max_in_flight => 1, max_retries => 0};
        _ ->
            #{base_url => BaseUrl, max_retries => 0}
    end,
    {ok, ClientPid} = openrouter_client:start_link(ClientOpts),
    [{base_url, BaseUrl}, {client_pid, ClientPid} | Config];
init_per_testcase(_TC, Config) ->
    ok = mock_openrouter:start(),
    Port = mock_openrouter:port(),
    BaseUrl = "http://localhost:" ++ integer_to_list(Port) ++ "/api/v1",
    [{base_url, BaseUrl} | Config].

end_per_testcase(TC, Config) when TC =:= stream_through_client;
                                  TC =:= stream_explicit_openrouter_route;
                                  TC =:= stream_unknown_route_rejected;
                                  TC =:= stream_client_capacity ->
    ClientPid = proplists:get_value(client_pid, Config),
    gen_server:stop(ClientPid),
    application:unset_env(erl_openrouter, api_key),
    mock_openrouter:stop(),
    ok;
end_per_testcase(_TC, _Config) ->
    mock_openrouter:stop(),
    ok.

stream_reports_upstream_error(Config) ->
    Body = binary:copy(<<"upstream details ">>, 64),
    Sample = binary:part(Body, 0, 512),
    mock_openrouter:set_handler(fun(_Method, Endpoint, _Body, _Headers, Req) ->
        Resp = cowboy_req:reply(503, #{
            <<"retry-after">> => <<"0">>,
            <<"x-request-id">> => <<"stream-wire-503">>
        }, Body, Req),
        {ok, Resp, Endpoint}
    end),
    Capture = fun
        (#{msg := {report, #{what := upstream_error_response, provider := openrouter} = Event}}, Pid) ->
            Pid ! {upstream_error_response, Event},
            stop;
        (_Event, _Pid) ->
            ignore
    end,
    ok = logger:add_primary_filter(upstream_error_capture, {Capture, self()}),
    try
        check_stream_http_error(Config),
        receive {upstream_error_response, Event} -> ct:fail(Event) after 0 -> ok end,
        ok = application:set_env(erl_openrouter, log_upstream_errors, true),
        check_stream_http_error(Config),
        receive
            {upstream_error_response, Report} ->
                ?assertMatch(#{status := 503, request_id := <<"stream-wire-503">>,
                               body_sample := Sample, body_truncated := true}, Report)
        after 1000 ->
            ct:fail(upstream_response_not_sampled)
        end,
        ?assertEqual(2, mock_openrouter:request_count())
    after
        ok = application:unset_env(erl_openrouter, log_upstream_errors),
        ok = logger:remove_primary_filter(upstream_error_capture)
    end.

check_stream_http_error(Config) ->
    {Ref, _Worker} = start_stream(Config),
    ?assertMatch([{error, #api_error{code = 503, metadata = #{request_id := <<"stream-wire-503">>}}}],
                 collect_events(Ref, 1000)).

%% -- Helpers ---------------------------------------------------------

sse_data(JsonMap) ->
    {ok, Encoded} = openrouter_json:encode(JsonMap),
    <<"data: ", Encoded/binary, "\n\n">>.

sse_done() ->
    <<"data: [DONE]\n\n">>.

content_chunk(Text) ->
    sse_data(#{
        <<"choices">> => [#{
            <<"delta">> => #{<<"content">> => Text},
            <<"index">> => 0,
            <<"finish_reason">> => null
        }]
    }).

finish_chunk(Reason) ->
    sse_data(#{
        <<"choices">> => [#{
            <<"delta">> => #{},
            <<"index">> => 0,
            <<"finish_reason">> => Reason
        }]
    }).

tool_call_chunk(Index, Id, Name, Args) ->
    TC = #{<<"index">> => Index},
    TC1 = case Id of
              undefined -> TC;
              _ -> TC#{<<"id">> => Id}
          end,
    TC2 = case Name of
              undefined -> TC1;
              _ -> TC1#{<<"function">> => #{<<"name">> => Name, <<"arguments">> => Args}}
          end,
    TC3 = case Name of
              undefined ->
                  case Args of
                      undefined -> TC2;
                      _ -> TC2#{<<"function">> => #{<<"arguments">> => Args}}
                  end;
              _ -> TC2
          end,
    sse_data(#{
        <<"choices">> => [#{
            <<"delta">> => #{<<"tool_calls">> => [TC3]},
            <<"index">> => 0,
            <<"finish_reason">> => null
        }]
    }).

messages() ->
    [#{<<"role">> => <<"user">>, <<"content">> => <<"Hello">>}].

%% Build a request body and spawn the stream worker directly.
%% This avoids needing a registered openrouter_client process.
start_stream(Config, Timeout) ->
    BaseUrl = proplists:get_value(base_url, Config),
    Request = openrouter_chat:build_request(messages(), #{}),
    StreamRef = make_ref(),
    Self = self(),
    Pid = spawn(fun() ->
        openrouter_stream_worker:start(
            Self, StreamRef,
            BaseUrl ++ "/chat/completions",
            Request,
            #{auth => {ok, <<"sk-test-stream">>},
              timeout => Timeout,
              extra_headers => []})
    end),
    {StreamRef, Pid}.

start_stream(Config) ->
    start_stream(Config, 10000).

%% Collect all stream events until done or error, with a timeout.
collect_events(Ref, Timeout) ->
    collect_events(Ref, Timeout, []).

collect_events(Ref, Timeout, Acc) ->
    receive
        {stream_event, Ref, done} ->
            lists:reverse([done | Acc]);
        {stream_event, Ref, {error, _} = Err} ->
            lists:reverse([Err | Acc]);
        {stream_event, Ref, Event} ->
            collect_events(Ref, Timeout, [Event | Acc])
    after Timeout ->
        ct:fail({timeout_collecting_events, lists:reverse(Acc)})
    end.

%% Collect events with worker monitoring -- reports crash reason on failure.
collect_events_or_crash(Ref, MonRef, WorkerPid, Timeout) ->
    collect_events_or_crash(Ref, MonRef, WorkerPid, Timeout, []).

collect_events_or_crash(Ref, MonRef, WorkerPid, Timeout, Acc) ->
    receive
        {stream_event, Ref, done} ->
            lists:reverse([done | Acc]);
        {stream_event, Ref, {error, _} = Err} ->
            lists:reverse([Err | Acc]);
        {stream_event, Ref, Event} ->
            collect_events_or_crash(Ref, MonRef, WorkerPid, Timeout, [Event | Acc]);
        {'DOWN', MonRef, process, WorkerPid, normal} ->
            %% Worker exited normally but we didn't get done -- drain remaining
            drain_events(Ref, Acc);
        {'DOWN', MonRef, process, WorkerPid, Reason} ->
            ct:fail({worker_crashed, Reason, collected_events, lists:reverse(Acc)})
    after Timeout ->
        ct:fail({timeout_collecting_events, lists:reverse(Acc)})
    end.

drain_events(Ref, Acc) ->
    receive
        {stream_event, Ref, done} ->
            lists:reverse([done | Acc]);
        {stream_event, Ref, {error, _} = Err} ->
            lists:reverse([Err | Acc]);
        {stream_event, Ref, Event} ->
            drain_events(Ref, [Event | Acc])
    after 0 ->
        lists:reverse(Acc)
    end.

%% Collect events expecting an error terminator rather than done.
collect_error_events(Ref, Timeout) ->
    collect_error_events(Ref, Timeout, []).

collect_error_events(Ref, Timeout, Acc) ->
    receive
        {stream_event, Ref, done} ->
            lists:reverse([done | Acc]);
        {stream_event, Ref, {error, _} = Err} ->
            lists:reverse([Err | Acc]);
        {stream_event, Ref, Event} ->
            collect_error_events(Ref, Timeout, [Event | Acc])
    after Timeout ->
        ct:fail({timeout_waiting_for_error, lists:reverse(Acc)})
    end.

%% -- Test cases ------------------------------------------------------

stream_content_basic(Config) ->
    C1 = content_chunk(<<"Hello">>),
    C2 = content_chunk(<<" beautiful">>),
    C3 = content_chunk(<<" world">>),
    Fin = finish_chunk(<<"stop">>),
    Done = sse_done(),
    Scenario = [
        {0, C1},
        {10, C2},
        {10, C3},
        {10, Fin},
        {0, Done, fin}
    ],
    mock_sse_handler:install(Scenario),
    {Ref, WorkerPid} = start_stream(Config),
    MonRef = monitor(process, WorkerPid),
    Events = collect_events_or_crash(Ref, MonRef, WorkerPid, 5000),
    ContentParts = [T || {content, T} <- Events],
    ?assertEqual([<<"Hello">>, <<" beautiful">>, <<" world">>], ContentParts),
    FullText = iolist_to_binary(ContentParts),
    ?assertEqual(<<"Hello beautiful world">>, FullText).

stream_finish_reason(Config) ->
    Scenario = [
        {0, content_chunk(<<"Hi">>)},
        {10, finish_chunk(<<"stop">>)},
        {0, sse_done(), fin}
    ],
    mock_sse_handler:install(Scenario),
    {Ref, _Pid} = start_stream(Config),
    Events = collect_events(Ref, 5000),
    FinishEvents = [R || {finish, R} <- Events],
    ?assertEqual([stop], FinishEvents),
    %% finish must come before done
    FinishIdx = index_of({finish, stop}, Events),
    DoneIdx = index_of(done, Events),
    ?assert(FinishIdx < DoneIdx).

stream_done_event(Config) ->
    Scenario = [
        {0, content_chunk(<<"ok">>)},
        {10, finish_chunk(<<"stop">>)},
        {0, sse_done(), fin}
    ],
    mock_sse_handler:install(Scenario),
    {Ref, _Pid} = start_stream(Config),
    Events = collect_events(Ref, 5000),
    ?assertEqual(done, lists:last(Events)).

stream_timeout(Config) ->
    Scenario = [
        {wait, self()},
        {0, content_chunk(<<"late">>)},
        {0, sse_done(), fin}
    ],
    mock_sse_handler:install(Scenario),
    {Ref, _Pid} = start_stream(Config, 500),
    Handler = wait_for_sse_handler(),
    Events = collect_error_events(Ref, 3000),
    ?assert(lists:member({error, timeout}, Events)),
    Handler ! mock_sse_release.

stream_tool_call(Config) ->
    Scenario = [
        {0, tool_call_chunk(0, <<"call_abc">>, <<"get_weather">>, <<"{\"city\":">>)},
        {10, tool_call_chunk(0, undefined, undefined, <<"\"NYC\"}">>)},
        {10, finish_chunk(<<"tool_calls">>)},
        {0, sse_done(), fin}
    ],
    mock_sse_handler:install(Scenario),
    {Ref, _Pid} = start_stream(Config),
    Events = collect_events(Ref, 5000),
    ToolDeltas = [Idx || {tool_call_delta, Idx} <- Events],
    ?assertEqual([0, 0], ToolDeltas),
    FinishEvents = [R || {finish, R} <- Events],
    ?assertEqual([tool_calls], FinishEvents).

stream_partial_chunks(Config) ->
    %% Send a single SSE data line split across two TCP writes.
    %% The parser should buffer the partial line and deliver the
    %% event only after the second chunk completes the line.
    FullLine = content_chunk(<<"buffered">>),
    SplitPos = byte_size(FullLine) div 2,
    Part1 = binary:part(FullLine, 0, SplitPos),
    Part2 = binary:part(FullLine, SplitPos, byte_size(FullLine) - SplitPos),
    Scenario = [
        {0, Part1},
        {50, Part2},
        {10, finish_chunk(<<"stop">>)},
        {0, sse_done(), fin}
    ],
    mock_sse_handler:install(Scenario),
    {Ref, _Pid} = start_stream(Config),
    Events = collect_events(Ref, 5000),
    ContentParts = [T || {content, T} <- Events],
    ?assertEqual([<<"buffered">>], ContentParts).

stream_cancel(Config) ->
    Scenario = [
        {wait, self()},
        {0, content_chunk(<<"never">>)},
        {0, sse_done(), fin}
    ],
    mock_sse_handler:install(Scenario),
    {Ref, WorkerPid} = start_stream(Config, 30000),
    Handler = wait_for_sse_handler(),
    MonRef = monitor(process, WorkerPid),
    openrouter:cancel_stream(WorkerPid),
    receive
        {stream_event, Ref, {error, cancelled}} -> ok
    after 5000 ->
        ct:fail(cancel_event_not_received)
    end,
    Handler ! mock_sse_release,
    receive
        {'DOWN', MonRef, process, WorkerPid, normal} -> ok
    after 5000 ->
        ct:fail(cancelled_worker_still_running)
    end.

stream_incomplete(Config) ->
    %% Mock closes connection without sending [DONE].
    Scenario = [
        {0, content_chunk(<<"partial">>)},
        {10, finish_chunk(<<"stop">>), fin}
    ],
    mock_sse_handler:install(Scenario),
    {Ref, WorkerPid} = start_stream(Config),
    MonRef = monitor(process, WorkerPid),
    Events = collect_events_or_crash(Ref, MonRef, WorkerPid, 5000),
    ?assert(lists:member({error, incomplete_stream}, Events)).

%% -- Client streaming tests ------------------------------------------

stream_through_client(_Config) ->
    %% Exercise the full path: openrouter:chat_stream/2 -> openrouter_client
    %% -> stream worker -> mock SSE server.
    C1 = content_chunk(<<"Hello">>),
    C2 = content_chunk(<<" from">>),
    C3 = content_chunk(<<" client">>),
    Fin = finish_chunk(<<"stop">>),
    Done = sse_done(),
    Scenario = [
        {0, C1},
        {10, C2},
        {10, C3},
        {10, Fin},
        {0, Done, fin}
    ],
    mock_sse_handler:install(Scenario),
    Messages = messages(),
    {ok, StreamRef, WorkerPid} = openrouter:chat_stream(Messages, #{}),
    ?assert(is_reference(StreamRef)),
    ?assert(is_pid(WorkerPid)),
    MonRef = monitor(process, WorkerPid),
    Events = collect_events_or_crash(StreamRef, MonRef, WorkerPid, 5000),
    ContentParts = [T || {content, T} <- Events],
    ?assertEqual([<<"Hello">>, <<" from">>, <<" client">>], ContentParts),
    ?assert(lists:member({finish, stop}, Events)),
    ?assert(lists:member(done, Events)).

stream_explicit_openrouter_route(_Config) ->
    Scenario = [
        {0, content_chunk(<<"explicit">>)},
        {10, finish_chunk(<<"stop">>)},
        {0, sse_done(), fin}
    ],
    mock_sse_handler:install(Scenario),
    {ok, StreamRef, WorkerPid} = openrouter:chat_stream(
        messages(), #{provider_route => openrouter}),
    MonRef = monitor(process, WorkerPid),
    Events = collect_events_or_crash(
        StreamRef, MonRef, WorkerPid, 5000),
    ?assert(lists:member({content, <<"explicit">>}, Events)),
    ?assert(lists:member(done, Events)).

stream_unknown_route_rejected(_Config) ->
    ?assertEqual(
        {error, {unsupported_provider_route, unknown}},
        openrouter:chat_stream(
            messages(), #{provider_route => unknown})).

stream_client_capacity(_Config) ->
    Scenario = [
        {wait, self()},
        {0, content_chunk(<<"slow">>)},
        {0, finish_chunk(<<"stop">>)},
        {0, sse_done(), fin}
    ],
    mock_sse_handler:install(Scenario),
    Messages = messages(),
    {ok, StreamRef, WorkerPid} = openrouter:chat_stream(Messages, #{}),
    Handler = wait_for_sse_handler(),
    Result = openrouter:chat_stream(Messages, #{}),
    ?assertMatch({error, #api_error{type = overloaded}}, Result),
    MonRef = monitor(process, WorkerPid),
    openrouter:cancel_stream(WorkerPid),
    receive
        {stream_event, StreamRef, {error, cancelled}} -> ok
    after 5000 ->
        ct:fail(cancel_event_not_received)
    end,
    receive
        {'DOWN', MonRef, process, WorkerPid, normal} -> ok
    after 5000 ->
        ct:fail(cancelled_worker_still_running)
    end,
    Handler ! mock_sse_release.

%% -- Internal helpers ------------------------------------------------

wait_for_sse_handler() ->
    receive
        {mock_sse_waiting, Handler} -> Handler
    after 5000 ->
        ct:fail(sse_handler_not_waiting)
    end.

index_of(Elem, List) ->
    index_of(Elem, List, 1).

index_of(_Elem, [], _N) ->
    ct:fail(element_not_found);
index_of(Elem, [Elem | _], N) ->
    N;
index_of(Elem, [_ | Rest], N) ->
    index_of(Elem, Rest, N + 1).
