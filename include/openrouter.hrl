-ifndef(OPENROUTER_HRL).
-define(OPENROUTER_HRL, true).

-record(tool_function, {
    name :: binary(),
    description = <<>> :: binary(),
    parameters = #{} :: map(),
    strict = false :: boolean()
}).

-record(tool, {
    type = <<"function">> :: binary(),
    function :: #tool_function{} | undefined
}).

-record(tool_call, {
    id :: binary() | undefined,
    type = <<"function">> :: binary(),
    function_name :: binary() | undefined,
    function_arguments = <<>> :: binary()
}).

-record(message, {
    role :: binary() | undefined,
    content :: binary() | null | undefined,
    name :: binary() | undefined,
    tool_calls = [] :: [#tool_call{}],
    tool_call_id :: binary() | undefined
}).

-record(chat_response, {
    id :: binary(),
    model :: binary(),
    choices :: [map()],
    usage :: map(),
    cost :: float() | undefined,
    request_id :: binary() | undefined
}).

-record(embedding_response, {
    model :: binary(),
    data :: [#{index := non_neg_integer(), embedding := [float()]}],
    usage :: map(),
    request_id :: binary() | undefined
}).

-record(api_error, {
    %% External orchestrators may return capability or backend-contract
    %% failures through openrouter:chat/2's first party error translation.
    type :: auth_error | rate_limited | insufficient_credits
          | forbidden | server_error | timeout | connect_failed | parse_error
          | malformed_response | worker_crashed | overloaded | circuit_open
          | unsupported_capability | invalid_provider_result,
    code :: integer() | undefined,
    message :: binary(),
    metadata = #{} :: map()
}).

%% Reason tuples that request building RAISES. One definition, used as a
%% guard by every site that catches them, so a new kind cannot be added
%% to one catch site and missed at another.
-define(IS_RAISED_LOCAL_REASON(Kind),
        Kind =:= duplicate_tool_name;
        Kind =:= invalid_tool;
        Kind =:= invalid_tool_choice;
        Kind =:= stream_not_supported).

%% The raised set plus the one local reason that is RETURNED rather than
%% raised: openrouter_provider_registry:resolve/1 rejecting an unknown
%% route. This is what openrouter_backend:translate_error/1 must cover.
-define(IS_LOCAL_REASON(Kind),
        ?IS_RAISED_LOCAL_REASON(Kind);
        Kind =:= unsupported_provider_route).

%% Reasons a response BODY was unusable, returned by every
%% `parse_response/1'. The upstream answered, so these are not local
%% rejections -- but callers match on the raw tuple, so they have to
%% survive the neutral round trip the same way ?IS_LOCAL_REASON does.
%% A kind added to one and not the other reaches the core as a
%% function_clause crash instead of an error return.
-define(IS_RESPONSE_REASON(Kind),
        Kind =:= unexpected_response;
        Kind =:= parse_error).

-endif.
