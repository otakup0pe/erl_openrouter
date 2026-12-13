-module(openrouter_provider).

-export_type([headers/0]).

-type headers() :: [{string(), string()}].

-callback contract_version() -> pos_integer().
-callback id() -> atom().
-callback capabilities() -> [atom()].
-callback base_url(map(), string()) -> string().
-callback resolve_auth(map(), term()) -> {ok, binary()} | {error, no_api_key}.
-callback auth_error() -> term().
-callback chat_path() -> string().
-callback build_chat_request([map()], map()) -> binary().
-callback parse_chat_response(binary()) -> {ok, term()} | {error, term()}.
-callback headers(term(), headers()) -> headers().
-callback find_request_id(headers()) -> binary() | undefined.
-callback parse_retry_after(headers()) -> pos_integer() | undefined.
-callback classify_error(integer(), binary()) -> term().
-callback prepare_stream_request(binary()) -> binary().
-callback new_stream() -> term().
-callback stream_feed(binary(), term()) -> {[term()], term()}.
-callback stream_done(term()) -> boolean().
