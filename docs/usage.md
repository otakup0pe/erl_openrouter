# Usage Guide

Detailed examples for erl_openrouter. For quick start, see the [README](../README.md).

## Basic Chat

```erlang
-include_lib("erl_openrouter/include/openrouter.hrl").

{ok, #chat_response{choices = Choices, usage = Usage}} =
    openrouter:chat([
        #{<<"role">> => <<"system">>, <<"content">> => <<"You know about Erlang.">>},
        #{<<"role">> => <<"user">>, <<"content">> => <<"What is OTP?">>}
    ], #{model => <<"anthropic/claude-sonnet-4">>}).
```

## Chat with Tool Use

```erlang
Tools = [#{
    <<"type">> => <<"function">>,
    <<"function">> => #{
        <<"name">> => <<"get_weather">>,
        <<"description">> => <<"Get current weather">>,
        <<"parameters">> => #{
            <<"type">> => <<"object">>,
            <<"properties">> => #{
                <<"location">> => #{<<"type">> => <<"string">>}
            },
            <<"required">> => [<<"location">>]
        }
    }
}],

{ok, #chat_response{choices = [#{<<"message">> := Msg} | _]}} =
    openrouter:chat([
        #{<<"role">> => <<"user">>, <<"content">> => <<"Weather in Black Rock City, Nevada?">>}
    ], #{model => <<"openai/gpt-4o">>, tools => Tools, tool_choice => auto}).
```

When the model returns `tool_calls`, encode both follow-up messages. The assistant encoder removes response-only fields that some providers reject while preserving OpenRouter reasoning fields:

```erlang
AssistantReplay =
    openrouter_tools:encode_assistant_tool_call_message(AssistantMsg),
ToolResult = openrouter_tools:encode_tool_result_message(
    ToolCallId,
    <<"{\"temperature\": \"28C\", \"condition\": \"sunny\"}">>),
{ok, Resp2} = openrouter:chat(
    OriginalMessages ++ [AssistantReplay, ToolResult],
    #{model => <<"openai/gpt-4o">>, tools => Tools}).
```

## Error Handling

Set `log_upstream_errors` to `true` in the `erl_openrouter` application
environment to emit a notice for each upstream error response. The event
includes the HTTP status, request ID when supplied, and up to 512 bytes of the
response body. Sampling is off by default. Enable it with a log destination
appropriate for provider responses, which can contain request content.

All first party API errors return `{error, #api_error{}}` with a `type` atom and
`metadata` map. Local failures such as missing auth or exhausted in-flight
capacity carry `source => local`; upstream errors carry `source => remote`.

```erlang
case openrouter:chat(Messages, Opts) of
    {ok, #chat_response{} = Resp} ->
        handle_response(Resp);
    {error, #api_error{type = auth_error}} ->
        io:format("Bad API key~n");
    {error, #api_error{type = rate_limited, metadata = #{source := remote}}} ->
        io:format("OpenRouter rate limit hit~n");
    {error, #api_error{type = overloaded}} ->
        io:format("Too many in-flight requests~n");
    {error, #api_error{type = timeout}} ->
        io:format("Request timed out~n");
    {error, #api_error{type = Type, code = Code, message = Msg}} ->
        io:format("Error ~p (~p): ~s~n", [Type, Code, Msg])
end.
```

## Generation Stats

Fetch server-side diagnostics for any completed request using the generation ID:

```erlang
{ok, #chat_response{id = GenId}} = openrouter:chat(Messages, Opts),
{ok, Stats} = openrouter:generation(GenId).
```

The `Stats` map includes:

* `latency` / `generation_time` / `moderation_latency` -- timing in milliseconds
* `provider_name` -- which provider served the request
* `provider_responses` -- all provider attempts including fallbacks, each with individual latency and HTTP status
* `tokens_prompt` / `tokens_completion` -- token counts
* `total_cost` / `usage` -- cost in USD

The `provider_responses` field is especially useful for diagnosing timeouts -- it shows whether the delay was at the model, provider, or routing level.

## Telemetry and external orchestration

The standalone provider app does not emit route, limiter, breaker, or retry
telemetry. Applications that need those concerns can register
`openrouter_backend` with an external orchestrator such as
[lachesis](https://github.com/otakup0pe/lachesis) and call that
orchestrator's API. Its events and configuration belong to that dependency;
using `openrouter:chat/2` directly does not start or consult Lachesis.

## Configuration Reference

All settings are optional application env keys under `erl_openrouter`.

| Key | Default | Description |
|-----|---------|-------------|
| `base_url` | `"https://openrouter.ai/api/v1"` | API base URL |
| `timeout` | `30000` | HTTP request timeout (ms) |
| `log_upstream_errors` | `false` | Log a sample of upstream error responses |
| `api_key` | `undefined` | API key (binary or string). Falls back to `OPENROUTER_API_KEY` env var |
| `max_in_flight` | `50` | Maximum concurrent in-flight requests |
| `call_timeout` | `90000` | Whole-call timeout including retries (ms) |
| `embedding_model` | `undefined` | Model used by `openrouter:embeddings/1`. With no value set, that function returns a `config_error` -- pass `model` in the opts map to `openrouter:embeddings/2` instead |
| `client_opts` | `#{}` | Options handed straight to the client process at startup (see below) |

Set via `sys.config`:

```erlang
[
    {erl_openrouter, [
        {api_key, <<"sk-or-...">>},
        {timeout, 60000},
        {max_in_flight, 100}
    ]}
].
```

### Client options

`client_opts` is the map the supervisor passes to the client process
when it starts. `base_url`, `timeout` and `max_in_flight` in that map
take precedence over their application settings. Additional client options:

| Key | Default | Description |
|-----|---------|-------------|
| `max_retries` | `3` | Retries after the first attempt for first party request/response calls. Chat can override it per request. Streams make one attempt. |
| `backoff_base` | `1000` | First backoff delay (ms); doubles per attempt, with jitter |
| `backoff_max` | `30000` | Ceiling on the backoff delay (ms) |
| `extra_headers` | `[]` | Extra HTTP headers added to every request |
| `auth_callback` | `undefined` | Zero-arity function returning the API key. Takes precedence over `api_key` and the environment variable |

```erlang
[
    {erl_openrouter, [
        {client_opts, #{max_retries => 1, backoff_max => 5000}}
    ]}
].
```

For first party retries, a `Retry-After` header wins when it is
longer than the computed backoff.

### External admission and resilience

`erl_openrouter` does not own a token bucket or circuit breaker. Standalone
chat and other first party request/response calls use
the client options above. For route-scoped admission, rate limiting, circuit
breaking, and telemetry, configure an external orchestrator such as Lachesis
and register `openrouter_backend` there. Keep that configuration in the
consumer application; it is not an `erl_openrouter` application env surface.

## Streaming

`openrouter:chat_stream/2` returns `{ok, StreamRef, WorkerPid}` as soon
as the request is accepted and delivers the response to the calling
process as `{stream_event, StreamRef, Event}` messages:

```erlang
{ok, Ref, Worker} = openrouter:chat_stream([
    #{<<"role">> => <<"user">>, <<"content">> => <<"Count to three">>}
], #{model => <<"openai/gpt-4o">>}),

collect(Ref, Worker).

collect(Ref, Worker) ->
    receive
        {stream_event, Ref, {content, Text}} ->
            io:put_chars(Text),
            collect(Ref, Worker);
        {stream_event, Ref, {finish, _Reason}} ->
            collect(Ref, Worker);
        {stream_event, Ref, done} ->
            ok;
        {stream_event, Ref, {error, Reason}} ->
            {error, Reason}
    end.
```

The events are:

* `{content, Text}` -- a chunk of the reply
* `{tool_call_delta, Index}` -- a tool call is being assembled
* `{finish, Reason}` -- the model stopped, with `stop`, `length` or `tool_calls`
* `done` -- the server sent its end-of-stream sentinel
* `{error, Reason}` -- the stream failed; no further events follow

A stream is terminated by `done` or by `{error, Reason}`, so a receive
loop that stops on either of those will stop.

`openrouter:cancel_stream(WorkerPid)` stops a stream early. The worker
cancels the underlying HTTP request and delivers
`{stream_event, StreamRef, {error, cancelled}}`.

A stream is one upstream attempt. It uses the client's in-flight capacity
accounting but no local rate limiter or circuit breaker, and it is never
retried once delivery begins.
