-module(openrouter_provider_openrouter).
-behaviour(openrouter_provider).

-include("openrouter.hrl").

-export([
    contract_version/0,
    id/0,
    capabilities/0,
    base_url/2,
    resolve_auth/2,
    auth_error/0,
    chat_path/0,
    build_chat_request/2,
    parse_chat_response/1,
    headers/2,
    find_request_id/1,
    parse_retry_after/1,
    classify_error/2,
    prepare_stream_request/1,
    new_stream/0,
    stream_feed/2,
    stream_done/1
]).

contract_version() ->
    1.

-spec id() -> openrouter.
id() ->
    openrouter.

capabilities() ->
    [chat, streaming, tools, structured_output, embeddings, reasoning].

base_url(Opts, Default) ->
    maps:get(base_url, Opts, Default).

resolve_auth(Opts, Default) ->
    case maps:is_key(auth_callback, Opts) of
        true ->
            case openrouter_auth:resolve(Opts) of
                {error, no_api_key} -> Default;
                Resolved -> Resolved
            end;
        false ->
            Default
    end.

auth_error() ->
    openrouter_error:local_error(
        auth_error,
        <<"No API key configured. Set OPENROUTER_API_KEY env var, "
          "erl_openrouter app env api_key, or pass auth_callback in opts.">>).

chat_path() ->
    "/chat/completions".

-spec build_chat_request([map()], map()) -> binary().
build_chat_request(Messages, Opts) ->
    openrouter_chat:build_request(Messages, Opts).

-spec parse_chat_response(binary()) ->
    {ok, #chat_response{}} |
    {error, #api_error{} |
            {parse_error,
             {parse_error,
              badarg | {term(), term()} | {term(), term(), term()}}}}.
parse_chat_response(Body) ->
    openrouter_chat:parse_response(Body).

-spec headers(term(), openrouter_http:extra_headers()) ->
    [{string(), string()}, ...].
headers(Auth, ExtraHeaders) ->
    openrouter_http:headers(Auth, ExtraHeaders).

-spec find_request_id(openrouter_http:resp_headers()) ->
    binary() | undefined.
find_request_id(Headers) ->
    openrouter_http:find_request_id(Headers).

-spec parse_retry_after(openrouter_http:resp_headers()) ->
    pos_integer() | undefined.
parse_retry_after(Headers) ->
    openrouter_http:parse_retry_after(Headers).

-spec classify_error(integer(), binary()) -> #api_error{}.
classify_error(StatusCode, Body) ->
    openrouter_error:classify(StatusCode, Body).

-spec prepare_stream_request(binary()) -> binary().
prepare_stream_request(RequestBody) ->
    case openrouter_json:decode(RequestBody) of
        {ok, Map} when is_map(Map) ->
            {ok, Encoded} =
                openrouter_json:encode(Map#{<<"stream">> => true}),
            Encoded;
        {error, _} ->
            RequestBody
    end.

new_stream() ->
    openrouter_stream:new().

stream_feed(Chunk, State) ->
    openrouter_stream:feed(Chunk, State).

stream_done(State) ->
    openrouter_stream:done(State).
