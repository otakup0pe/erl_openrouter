## erl_openrouter

[![CI Status](https://img.shields.io/github/actions/workflow/status/otakup0pe/erl_openrouter/test.yml)](https://github.com/otakup0pe/erl_openrouter/actions/workflows/test.yml)
[![Maintenance](https://img.shields.io/maintenance/yes/2026.svg)](https://github.com/otakup0pe/erl_openrouter)
[![Release](https://img.shields.io/github/v/release/otakup0pe/erl_openrouter)](https://github.com/otakup0pe/erl_openrouter/releases)
[![License](https://img.shields.io/github/license/otakup0pe/erl_openrouter)](https://github.com/otakup0pe/erl_openrouter/blob/mainline/LICENSE)

Erlang/OTP client for the [OpenRouter API](https://openrouter.ai/). Chat completions, tool use, embeddings, streaming, and retries.

[API reference](https://otakup0pe.github.io/erl_openrouter/) · [Usage guide](docs/usage.md)

## Requirements

* OTP 27+ (uses built-in `json` module; `jsx` as optional fallback for OTP < 27)
* rebar3

## Quick Start

Add `erl_openrouter` to your `rebar.config` deps, picking a version from
[releases](https://github.com/otakup0pe/erl_openrouter/releases).

Set your API key and make a request:

```erlang
%% Set OPENROUTER_API_KEY in your shell before starting the application.
application:ensure_all_started(erl_openrouter),
{ok, Response} = openrouter:chat([
    #{<<"role">> => <<"user">>, <<"content">> => <<"Hello">>}
], #{model => <<"openai/gpt-4o">>}).
```

Auth can also be set via application env (`api_key`) or per-request callback (`auth_callback` in opts).

## Configuration

Two commonly adjusted settings. The full set, with defaults, is in the
[configuration reference](docs/usage.md#configuration-reference).

* `timeout` (default `30000`) -- HTTP request timeout in milliseconds.
* `max_in_flight` (default `50`) -- Maximum concurrent requests before backpressure kicks in.

First party chat, embeddings and other request/response calls use the client's
retry and backoff settings. A stream is one attempt. The
`erl_llm_backend` chat and embeddings callbacks each make exactly one upstream
attempt and return provider-neutral values so an external orchestrator owns
retry policy. Rate limiting, circuit breaking, route identity, and admission
policy belong to an optional external orchestrator such as
[lachesis](https://github.com/otakup0pe/lachesis), not this provider app.

## Features

* Chat completions with tool use (function calling, parallel tool calls, tool_choice)
* Thinking model content block normalization
* Embeddings, model listing, key info, credits
* Streaming chat completions over SSE, with cancellation
* Standalone retry and exponential backoff, with one-attempt backend dispatch for external orchestrators
* Generation stats endpoint for server-side request diagnostics

See [docs/usage.md](docs/usage.md) for detailed examples (chat, tool
use, streaming, error handling, retries, generation stats).

## Testing

Run `make test` for the development suite and `make test-locked` to test
with release dependencies. `make docs` builds the API reference in `doc/`.
Run the live suite with an exported `OPENROUTER_API_KEY` and `make integration`.
The live suite uses a paid model.

## Note on AI Usage

This project has been developed with AI assistance. Contributions
making use of AI generated content are welcome, however they _must_ be
human reviewed prior to submission as pull requests, or issues. All
contributors must be able to fully explain and defend any AI generated
code, documentation, issues, or tests they submit. Contributions
making use of AI must have this explicitly declared in the pull
request or issue. This also applies to utilization of AI for reviewing
of pull requests.

## Feedback, bug-reports, requests, ...

Are all [welcome](https://github.com/otakup0pe/erl_openrouter/issues)!

## License

Apache License 2.0. See [LICENSE](LICENSE).
