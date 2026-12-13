-module(openrouter).

-moduledoc """
Public API for the OpenRouter client.

Chat completions, embeddings, model listing, key introspection,
generation stats, and credits.
""".

%% Public API - convenience wrappers around openrouter_client
-export([chat/1, chat/2, validate_chat_opts/1]).
-export([chat_stream/1, chat_stream/2, cancel_stream/1]).
-export([embeddings/1, embeddings/2]).
-export([models/0]).
-export([key_info/0]).
-export([generation/1]).
-export([credits/0]).
-export([usage_snapshot/0, usage_snapshot/1, usage_reset/0, usage_reset/1,
         usage_compute_cost/2]).

-include("openrouter.hrl").

-export_type([local_reason/0, response_reason/0, chat_error/0,
              validate_error/0]).
-export_type([usage_counts/0, usage_snapshot_map/0, price_table/0]).

-doc """
A request this client refused to send, described by the offending
value rather than an `#api_error{}`.
""".
-type local_reason() ::
    {duplicate_tool_name, binary()} |
    {invalid_tool, term()} |
    {invalid_tool_choice, term()} |
    {stream_not_supported, binary()} |
    {unsupported_provider_route, term()}.

-doc """
A response body this client could not use, described by the
offending value rather than an `#api_error{}`.
""".
-type response_reason() ::
    {unexpected_response, term()} |
    {parse_error, term()}.

-doc """
Every reason `chat/1` and `chat/2` can fail.

`#api_error{}` covers everything the request reached: auth, rate
limiting, transport and provider responses.
`t:local_reason/0` covers the pre-flight rejections.
`t:response_reason/0` covers a 200 whose body could not be read.
""".
-type chat_error() ::
    #api_error{} | local_reason() | response_reason().

-doc """
Every reason `validate_chat_opts/1` can reject an opts map.
""".
-type validate_error() :: #api_error{} | local_reason().

-doc "Per-model request and token counts for the current node.".
-type usage_counts() :: #{requests := non_neg_integer(),
                          prompt_tokens := non_neg_integer(),
                          completion_tokens := non_neg_integer(),
                          total_tokens := non_neg_integer()}.

-doc "A snapshot of usage counts keyed by model ID.".
-type usage_snapshot_map() :: #{binary() => usage_counts()}.

-doc "Dollar prices per prompt and completion token, keyed by model ID.".
-type price_table() :: #{binary() => #{prompt => float(), completion => float()}}.

-doc """
Send a chat completion request with default options.
Equivalent to `chat(Messages, #{})`.
""".
-spec chat(Messages :: [map()]) -> {ok, #chat_response{}} | {error, chat_error()}.
chat(Messages) ->
    chat(Messages, #{}).

-doc """
Send a chat completion request.

Messages is a list of maps with `<<"role">>` and `<<"content">>` keys.
Opts may include `model`, `temperature`, `max_tokens`, `tools`, etc.

Native chat uses the client's retry and backoff settings. `call_timeout`
bounds the entire call, including retries.
""".
-spec chat(Messages :: [map()], Opts :: map()) ->
    {ok, #chat_response{}} | {error, chat_error()}.
chat(Messages, Opts) ->
    openrouter_client:chat(Messages, Opts).

-doc """
Check an opts map without sending a request.
""".
-spec validate_chat_opts(map()) -> ok | {error, validate_error()}.
validate_chat_opts(Opts) when is_map(Opts) ->
    case openrouter_provider_registry:resolve(Opts) of
        {error, _} = Error ->
            Error;
        {ok, Provider} ->
            ClientOpts = application:get_env(erl_openrouter, client_opts, #{}),
            DefaultAuth = openrouter_auth:resolve(ClientOpts),
            Auth = Provider:resolve_auth(Opts, DefaultAuth),
            validate_chat_auth(Auth, Provider, Opts)
    end.

validate_chat_auth({error, no_api_key}, Provider, _Opts) ->
    {error, Provider:auth_error()};
validate_chat_auth({ok, _Key}, Provider, Opts) ->
    try Provider:build_chat_request([], Opts) of
        _Request -> ok
    catch
        error:{Kind, _} = Reason when ?IS_RAISED_LOCAL_REASON(Kind) ->
            {error, Reason}
    end.

-doc """
Start a streaming chat completion with default options.
Equivalent to `chat_stream(Messages, #{})`.
""".
-spec chat_stream(Messages :: [map()]) -> {ok, reference(), pid()} | {error, term()}.
chat_stream(Messages) ->
    chat_stream(Messages, #{}).

-doc """
Start a streaming chat completion.

Returns `{ok, StreamRef, WorkerPid}` immediately. Events are
delivered as messages to the calling process:
`{stream_event, StreamRef, Event}`.

Events:
- `{content, Text}` -- a content chunk
- `{tool_call_delta, Index}` -- a tool call update
- `{finish, Reason}` -- stream finishing (stop, length, tool_calls)
- `done` -- server sent [DONE] sentinel
- `{error, Reason}` -- an error occurred

Use `cancel_stream/1` with the WorkerPid to stop a stream early.
""".
-spec chat_stream(Messages :: [map()], Opts :: map()) ->
    {ok, reference(), pid()} | {error, term()}.
chat_stream(Messages, Opts) ->
    openrouter_client:chat_stream(Messages, Opts).

-doc """
Cancel an active stream.

Sends a cancel signal to the stream worker, which will cancel the
underlying HTTP request and deliver `{stream_event, StreamRef,
{error, cancelled}}` to the caller.
""".
-spec cancel_stream(pid()) -> ok.
cancel_stream(WorkerPid) when is_pid(WorkerPid) ->
    WorkerPid ! cancel,
    ok.

-doc """
Generate embeddings using the default model.

Uses the `embedding_model` app env key if set, otherwise returns
an error. Set a default via:
`application:set_env(erl_openrouter, embedding_model, <<"openai/text-embedding-3-small">>)`
""".
-spec embeddings(Input :: binary() | [binary()]) ->
    {ok, #embedding_response{}} | {error, term()}.
embeddings(Input) ->
    case application:get_env(erl_openrouter, embedding_model) of
        {ok, Model} when is_binary(Model) ->
            embeddings(Input, #{model => Model});
        undefined ->
            {error, {config_error, <<"No embedding model configured. "
                "Set erl_openrouter app env embedding_model or pass "
                "model in opts.">>}}
    end.

-doc """
Generate embeddings for one or more input texts.

Opts MUST include `model` -- OpenRouter requires an explicit embedding
model (e.g. `<<"openai/text-embedding-3-small">>`).
Other opts: `dimensions`.
""".
-spec embeddings(Input :: binary() | [binary()], Opts :: map()) ->
    {ok, #embedding_response{}} | {error, term()}.
embeddings(Input, Opts) ->
    openrouter_client:embeddings(Input, Opts).

-doc """
List all models available on OpenRouter.
""".
-spec models() -> {ok, [map()]} | {error, term()}.
models() ->
    openrouter_client:models().

-doc """
Retrieve metadata about the currently configured API key.
""".
-spec key_info() -> {ok, map()} | {error, term()}.
key_info() ->
    openrouter_client:key_info().

-doc """
Fetch server-side generation stats for a completed request.
""".
-spec generation(GenId :: binary()) -> {ok, map()} | {error, term()}.
generation(GenId) ->
    openrouter_client:generation(GenId).

-doc """
Fetch the current credit balance for the configured API key.
""".
-spec credits() -> {ok, map()} | {error, term()}.
credits() ->
    openrouter_client:credits().

-doc """
Snapshot of per-model token usage accumulated by this node.

Returns a map keyed by model id, each value containing `requests`,
`prompt_tokens`, `completion_tokens`, `total_tokens`. Counts are
in-process only -- they do not survive a node restart.
""".
-spec usage_snapshot() -> usage_snapshot_map().
usage_snapshot() ->
    openrouter_usage:snapshot().

-doc """
Snapshot of a single model's usage, or `undefined` if unseen.
""".
-spec usage_snapshot(Model :: binary()) ->
    usage_counts() | undefined.
usage_snapshot(Model) ->
    openrouter_usage:snapshot(Model).

-doc """
Reset all per-model usage counters.
""".
-spec usage_reset() -> ok.
usage_reset() ->
    openrouter_usage:reset().

-doc """
Reset a single model's usage counters.
""".
-spec usage_reset(Model :: binary()) -> ok.
usage_reset(Model) ->
    openrouter_usage:reset(Model).

-doc """
Compute dollar cost from a usage snapshot and a price table.

`PriceTable` maps model id to `#{prompt => Float, completion =>
Float}`, where each float is dollars per token. Pricing is
available from `models/0` (each entry has a `pricing` object
with `prompt` / `completion` as USD-per-token strings).

Returns `#{models => #{Model => Cost}, missing_prices => [Model],
total => TotalCost}`.
""".
-spec usage_compute_cost(usage_snapshot_map(),
                         price_table()) ->
    #{models := #{binary() => float()},
      missing_prices := [binary()],
      total := float()}.
usage_compute_cost(Snapshot, PriceTable) ->
    openrouter_usage:compute_cost(Snapshot, PriceTable).
