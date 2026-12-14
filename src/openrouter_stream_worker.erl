-module(openrouter_stream_worker).
%% @private
%% Internal module -- spawned by openrouter_client for streaming requests.

-export([start/5]).

-define(MAX_ERROR_BODY_BYTES, 65536).

-record(ws, {
    connection :: pid(),
    caller :: pid(),
    stream_ref :: reference(),
    provider :: module(),
    parser :: term(),
    idle_timeout :: pos_integer(),
    status :: integer() | undefined,
    headers = [] :: openrouter_http:resp_headers(),
    error_body = <<>> :: binary()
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
        {ok, Connection} ->
            State = #ws{
                connection = Connection,
                caller = CallerPid,
                stream_ref = StreamRef,
                provider = Provider,
                parser = Provider:new_stream(),
                idle_timeout = Timeout
            },
            try loop(State)
            after
                hackney:close(Connection)
            end;
        {error, Reason} ->
            report_stream_error(CallerPid, StreamRef, Reason)
    end.

loop(#ws{connection = Conn, caller = Caller, stream_ref = Ref,
         provider = Provider, parser = Parser, idle_timeout = Timeout,
         status = Status, error_body = ErrorBody} = State) ->
    receive
        {hackney_response, Conn, {informational, _, _, _}} ->
            loop(State);
        {hackney_response, Conn, {status, StatusCode, _Reason}} ->
            loop(State#ws{status = StatusCode});
        {hackney_response, Conn, {headers, Headers}} ->
            ok = hackney:stream_next(Conn),
            loop(State#ws{headers = openrouter_http:response_headers(Headers)});
        {hackney_response, Conn, Chunk} when is_binary(Chunk), Status =:= 200 ->
            {Events, NewParser} = Provider:stream_feed(Chunk, Parser),
            lists:foreach(fun(Event) ->
                Caller ! {stream_event, Ref, Event}
            end, Events),
            ok = hackney:stream_next(Conn),
            loop(State#ws{parser = NewParser});
        {hackney_response, Conn, Chunk} when is_binary(Chunk) ->
            receive_error_chunk(State, Chunk);
        {hackney_response, Conn, done} when Status =:= 200 ->
            case Provider:stream_done(Parser) of
                true -> ok;
                false ->
                    report_stream_error(Caller, Ref, incomplete_stream)
            end;
        {hackney_response, Conn, done} ->
            report_http_error(State, ErrorBody);
        {hackney_response, Conn, {error, Reason}} ->
            report_stream_error(Caller, Ref, Reason);
        cancel ->
            report_stream_error(Caller, Ref, cancelled)
    after Timeout ->
        report_stream_error(Caller, Ref, timeout)
    end.

receive_error_chunk(#ws{connection = Conn, error_body = Body} = State, Chunk) ->
    Remaining = ?MAX_ERROR_BODY_BYTES - byte_size(Body),
    case byte_size(Chunk) > Remaining of
        true ->
            <<Prefix:Remaining/binary, _/binary>> = Chunk,
            report_http_error(State, <<Body/binary, Prefix/binary>>);
        false ->
            ok = hackney:stream_next(Conn),
            loop(State#ws{error_body = <<Body/binary, Chunk/binary>>})
    end.

report_http_error(#ws{caller = Caller, stream_ref = Ref, provider = Provider,
                      status = Status, headers = Headers}, Body) ->
    {error, Reason} = openrouter_client:classify_http_error(Provider, Status, Headers, Body),
    report_stream_error(Caller, Ref, Reason).

report_stream_error(Caller, Ref, Reason) ->
    Caller ! {stream_event, Ref, {error, Reason}},
    ok.
