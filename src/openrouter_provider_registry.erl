-module(openrouter_provider_registry).

-export([resolve/1]).

-spec resolve(map()) ->
    {ok, openrouter_provider_openrouter} |
    {error, {unsupported_provider_route, term()}}.
resolve(Opts) when is_map(Opts) ->
    case maps:get(provider_route, Opts, openrouter) of
        openrouter ->
            {ok, openrouter_provider_openrouter};
        Route ->
            {error, {unsupported_provider_route, Route}}
    end.
