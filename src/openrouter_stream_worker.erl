-module(openrouter_stream_worker).
%% @private
%% Internal module -- spawned by openrouter_client for streaming requests.

-export([start/5]).

-include("openrouter.hrl").

-record(ws, {
    request_id :: reference(),
    caller :: pid(),
    stream_ref :: reference(),
    provider :: module(),
    parser :: term(),
    idle_timeout :: pos_integer()
}).

-spec start(pid(), reference(), string(), binary(), map()) -> ok.
start(CallerPid, StreamRef, Url, Request, Opts) ->
    Provider = maps:get(
        provider, Opts, openrouter_provider_openrouter),
    StreamRequest = Provider:prepare_stream_request(Request),
    Auth = maps:get(auth, Opts),
    Timeout = maps:get(timeout, Opts),
    ExtraHeaders = maps:get(extra_headers, Opts, []),
    Headers = Provider:headers(Auth, ExtraHeaders),

    case openrouter_http:post_stream_headers(
             Url, StreamRequest, Headers, Timeout) of
        {ok, RequestId} ->
            State = #ws{
                request_id = RequestId,
                caller = CallerPid,
                stream_ref = StreamRef,
                provider = Provider,
                parser = Provider:new_stream(),
                idle_timeout = Timeout
            },
            loop(State);
        {error, Reason} ->
            CallerPid ! {stream_event, StreamRef, {error, Reason}},
            ok
    end.

loop(#ws{request_id = ReqId, caller = Caller, stream_ref = Ref,
         provider = Provider, parser = Parser, idle_timeout = Timeout} = State) ->
    receive
        {http, {ReqId, stream_start, _Headers, _StatusCode}} ->
            loop(State);
        {http, {ReqId, stream_start, _Headers}} ->
            loop(State);
        {http, {ReqId, stream, Chunk}} ->
            {Events, NewParser} = Provider:stream_feed(Chunk, Parser),
            lists:foreach(fun(Ev) ->
                Caller ! {stream_event, Ref, Ev}
            end, Events),
            loop(State#ws{parser = NewParser});
        {http, {ReqId, stream_end, _Headers}} ->
            case Provider:stream_done(Parser) of
                true -> ok;
                false ->
                    Caller ! {stream_event, Ref, {error, incomplete_stream}}
            end;
        {http, {ReqId, {error, Reason}}} ->
            Caller ! {stream_event, Ref, {error, Reason}};
        cancel ->
            %% A caller changing its mind says nothing about upstream
            %% health, so it is reported to neither breaker.
            httpc:cancel_request(ReqId),
            Caller ! {stream_event, Ref, {error, cancelled}}
    after Timeout ->
        httpc:cancel_request(ReqId),
        Caller ! {stream_event, Ref, {error, timeout}}
    end.
