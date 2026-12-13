-module(openrouter_sup).
%% @private
%% OTP infrastructure -- not part of the public API.
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy => one_for_one,
        intensity => 5,
        period => 60
    },
    Children = [
        #{
            id => openrouter_usage,
            start => {openrouter_usage, start_link, []},
            restart => permanent,
            type => worker
        },
        #{
            id => openrouter_client,
            start => {openrouter_client, start_link, [client_opts()]},
            restart => permanent,
            type => worker
        }
    ],
    {ok, {SupFlags, Children}}.

client_opts() ->
    application:get_env(erl_openrouter, client_opts, #{}).
