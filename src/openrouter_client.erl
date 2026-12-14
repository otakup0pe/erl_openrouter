-module(openrouter_client).
%% @private
%% Internal module -- use {@link openrouter} for the public API.
-behaviour(gen_server).

-include("openrouter.hrl").

-export([start_link/0, start_link/1]).
-export([chat/2, chat_once/2, chat_stream/2,
         embeddings/2, embeddings_once/2, models/0,
         key_info/0, generation/1, credits/0]).
-export([classify_http_error/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {
    auth :: term(),
    base_url :: string(),
    timeout :: pos_integer(),
    max_retries :: non_neg_integer(),
    backoff_base :: pos_integer(),
    backoff_max :: pos_integer(),
    extra_headers = [] :: [{string(), string()}],
    max_in_flight :: pos_integer(),
    call_timeout :: pos_integer(),
    in_flight = #{} :: #{reference() => {term(), atom()}}
}).

%% Transport settings shared by all upstream attempts.
-record(call_config, {
    provider = openrouter_provider_openrouter :: module(),
    auth :: term(),
    base_url :: string(),
    timeout :: pos_integer(),
    extra_headers = [] :: [{string(), string()}]
}).

-type parse() :: fun((binary()) -> {ok, term()} | {error, #api_error{}}).
-type request() ::
    {get, string(), parse()} | {post, string(), binary(), parse()}.

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    start_link(#{}).

-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% @doc Send a chat completion request.
%%
%% The request holds one worker slot while its attempts are in progress.
-spec chat([map()], map()) ->
    {ok, #chat_response{}} | {error, openrouter:chat_error()}.
chat(Messages, Opts) ->
    gen_server:call(?MODULE, {chat, Messages, Opts}, call_timeout()).

%% @doc One upstream attempt, unmetered.
%%
%% Used by erl_llm and external orchestrators. It performs no retry,
%% rate limiting or circuit breaking. It uses the same request builder
%% and transport as chat/2.
-spec chat_once([map()], map()) -> {ok, #chat_response{}} | {error, term()}.
chat_once(Messages, Opts) ->
    gen_server:call(?MODULE, {chat_once, Messages, Opts}, call_timeout()).

-spec chat_stream([map()], map()) -> {ok, reference(), pid()} | {error, term()}.
chat_stream(Messages, Opts) ->
    gen_server:call(?MODULE, {chat_stream, Messages, Opts}, call_timeout()).

-spec embeddings(binary() | [binary()], map()) ->
    {ok, #embedding_response{}} | {error, term()}.
embeddings(Input, Opts) ->
    gen_server:call(?MODULE, {embeddings, Input, Opts}, call_timeout()).

-spec embeddings_once(binary() | [binary()], map()) ->
    {ok, #embedding_response{}} | {error, term()}.
embeddings_once(Input, Opts) ->
    gen_server:call(?MODULE, {embeddings_once, Input, Opts}, call_timeout()).

-spec models() -> {ok, [map()]} | {error, term()}.
models() ->
    gen_server:call(?MODULE, models, call_timeout()).

-spec key_info() -> {ok, map()} | {error, term()}.
key_info() ->
    gen_server:call(?MODULE, key_info, call_timeout()).

-spec generation(binary()) -> {ok, map()} | {error, term()}.
generation(GenId) ->
    gen_server:call(?MODULE, {generation, GenId}, call_timeout()).

-spec credits() -> {ok, map()} | {error, term()}.
credits() ->
    gen_server:call(?MODULE, credits, call_timeout()).

-spec call_timeout() -> pos_integer().
call_timeout() ->
    application:get_env(erl_openrouter, call_timeout, 90000).

%% @doc Retries after the initial attempt, so N here means N+1 attempts.
-spec default_max_retries() -> non_neg_integer().
default_max_retries() ->
    maps:get(max_retries,
             application:get_env(erl_openrouter, client_opts, #{}),
             3).

init(Opts) ->
    BaseUrl = maps:get(base_url, Opts,
        application:get_env(erl_openrouter, base_url, "https://openrouter.ai/api/v1")),
    Timeout = maps:get(timeout, Opts,
        application:get_env(erl_openrouter, timeout, 30000)),
    Auth = openrouter_auth:resolve(Opts),
    MaxRetries = maps:get(max_retries, Opts, default_max_retries()),
    BackoffBase = maps:get(backoff_base, Opts, 1000),
    BackoffMax = maps:get(backoff_max, Opts, 30000),
    MaxInFlight = maps:get(max_in_flight, Opts,
        application:get_env(erl_openrouter, max_in_flight, 50)),
    CallTimeout = maps:get(call_timeout, Opts,
        application:get_env(erl_openrouter, call_timeout, 90000)),
    ExtraHeaders = case maps:get(extra_headers, Opts, []) of
                       L when is_list(L) -> L;
                       _ -> []
                   end,
    {ok, #state{
        auth = Auth,
        base_url = BaseUrl,
        timeout = Timeout,
        max_retries = MaxRetries,
        backoff_base = BackoffBase,
        backoff_max = BackoffMax,
        extra_headers = ExtraHeaders,
        max_in_flight = MaxInFlight,
        call_timeout = CallTimeout
    }}.

handle_call({Mode, Messages, Opts}, From, State)
  when Mode =:= chat; Mode =:= chat_once ->
    case check_capacity(State) of
        {error, _} = Err -> {reply, Err, State};
        ok -> chat_resolved(Mode, Messages, Opts, From, State)
    end;

handle_call({chat_stream, Messages, Opts}, {CallerPid, _Tag}, State) ->
    case check_capacity(State) of
        {error, _} = Err -> {reply, Err, State};
        ok -> stream_resolved(CallerPid, Messages, Opts, State)
    end;

handle_call({embeddings, Input, Opts}, From, State) ->
    dispatch(fun() -> embeddings_verb(Input, Opts, State) end,
             Opts, From, State);

handle_call({embeddings_once, Input, Opts}, From, State) ->
    dispatch_once(fun() -> embeddings_verb(Input, Opts, State) end,
                  Opts, From, State);

handle_call(models, From, State) ->
    dispatch(fun() ->
                 account_verb(models, "/models",
                              fun openrouter_models:parse_response/1, State)
             end, #{}, From, State);

handle_call(key_info, From, State) ->
    dispatch(fun() ->
                 account_verb(key_info, "/auth/key",
                              fun openrouter_key:parse_response/1, State)
             end, #{}, From, State);

handle_call({generation, GenId}, From, State) ->
    dispatch(fun() ->
                 account_verb(
                     generation,
                     "/generation?id=" ++ binary_to_list(GenId),
                     fun openrouter_generation:parse_response/1, State)
             end, #{}, From, State);

handle_call(credits, From, State) ->
    dispatch(fun() ->
                 account_verb(credits, "/credits",
                              fun openrouter_credits:parse_response/1, State)
             end, #{}, From, State);

handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', MonRef, process, _Pid, Reason}, State) ->
    case maps:take(MonRef, State#state.in_flight) of
        {{From, Op}, NewInFlight} ->
            case Reason of
                normal ->
                    {noreply, State#state{in_flight = NewInFlight}};
                _ when Op =:= chat_stream ->
                    %% Stream reply (ok, StreamRef, WorkerPid) was already
                    %% sent. The caller is waiting for stream_event messages.
                    %% Deliver a terminal error so the caller doesn't hang.
                    {CallerPid, StreamRef} = From,
                    CallerPid ! {stream_event, StreamRef, {error, {worker_crashed, Reason}}},
                    logger:warning(
                      "openrouter_client stream worker crashed: ~p",
                      [Reason]),
                    {noreply, State#state{in_flight = NewInFlight}};
                _ ->
                    Error = {error, openrouter_error:local_error(
                        worker_crashed,
                        iolist_to_binary(io_lib:format("Worker for ~p crashed: ~p", [Op, Reason])))},
                    gen_server:reply(From, Error),
                    logger:warning(
                      "openrouter_client worker for ~p crashed: ~p",
                      [Op, Reason]),
                    {noreply, State#state{in_flight = NewInFlight}}
            end;
        error ->
            {noreply, State}
    end;

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

%% Internal

%% This cap counts HTTP workers, including streams.
check_capacity(#state{in_flight = InFlight, max_in_flight = Max}) ->
    case maps:size(InFlight) >= Max of
        true ->
            {error, openrouter_error:local_error(
                overloaded,
                <<"Too many in-flight requests">>)};
        false ->
            ok
    end.

check_auth(#call_config{
              auth = {error, no_api_key}, provider = Provider}) ->
    {error, Provider:auth_error()};
check_auth(_) ->
    ok.

%% -- Native operations -----------------------------------------------

dispatch(BuildVerb, Opts, From, State) ->
    case check_capacity(State) of
        {error, _} = Err -> {reply, Err, State};
        ok -> dispatch_resolved(BuildVerb, Opts, From, State)
    end.

dispatch_resolved(BuildVerb, Opts, From, State) ->
    case openrouter_provider_registry:resolve(Opts) of
        {error, _} = Err ->
            {reply, Err, State};
        {ok, Provider} ->
            Config = call_config(Opts, Provider, State),
            case check_auth(Config) of
                {error, _} = Err ->
                    {reply, Err, State};
                ok ->
                    {noreply, start_request(
                        BuildVerb(), Config, From, State)}
            end
    end.

dispatch_once(BuildVerb, Opts, From, State) ->
    case check_capacity(State) of
        {error, _} = Err -> {reply, Err, State};
        ok -> dispatch_once_resolved(BuildVerb, Opts, From, State)
    end.

dispatch_once_resolved(BuildVerb, Opts, From, State) ->
    case openrouter_provider_registry:resolve(Opts) of
        {error, _} = Err ->
            {reply, Err, State};
        {ok, Provider} ->
            Config = call_config(Opts, Provider, State),
            case check_auth(Config) of
                {error, _} = Err ->
                    {reply, Err, State};
                ok ->
                    {noreply, start_request_once(
                        BuildVerb(), Config, From, State)}
            end
    end.

start_request_once(Verb, Config, From, State) ->
    Model = maps:get(model, Verb),
    {_Pid, MonRef} = spawn_monitor(fun() ->
        Result = exchange(maps:get(request, Verb), Config),
        record_usage(Model, Result),
        gen_server:reply(From, Result)
    end),
    track_worker(From, maps:get(name, Verb), MonRef, State).

start_request(Verb, Config, From, State) ->
    start_request(Verb, Config, From, State, State#state.max_retries).

start_request(Verb, Config, From, State, MaxRetries) ->
    Model = maps:get(model, Verb),
    {_Pid, MonRef} = spawn_monitor(fun() ->
        Result = request_with_retry(Verb, Config, State, MaxRetries, 0),
        record_usage(Model, Result),
        gen_server:reply(From, Result)
    end),
    track_worker(From, maps:get(name, Verb), MonRef, State).

request_with_retry(Verb, Config, State, MaxRetries, Attempt) ->
    Result = exchange(maps:get(request, Verb), Config),
    case retryable(Result, Attempt, MaxRetries) of
        true ->
            timer:sleep(retry_delay(Result, Attempt, State)),
            request_with_retry(Verb, Config, State, MaxRetries, Attempt + 1);
        false ->
            Result
    end.

retryable({error, #api_error{type = Type}}, Attempt,
          Max) when Attempt < Max ->
    lists:member(Type, [timeout, connect_failed, rate_limited,
                        overloaded, server_error]);
retryable({error, #api_error{}}, Attempt,
          Max) when Attempt >= Max ->
    false;
retryable({error, {Kind, _Reason}}, _Attempt, _State)
  when ?IS_RESPONSE_REASON(Kind) ->
    false;
retryable({ok, _Payload}, _Attempt, _State) ->
    false.

retry_delay({error, #api_error{metadata = Metadata}}, Attempt,
            #state{backoff_base = Base, backoff_max = Max}) ->
    Backoff = openrouter_backoff:delay(
        Attempt, #{base => Base, max => Max}),
    RetryAfter = case maps:find(retry_after_ms, Metadata) of
        {ok, Ms} when is_integer(Ms), Ms > 0 -> Ms;
        {ok, _Invalid} -> 0;
        error -> 0
    end,
    max(Backoff, RetryAfter).

account_verb(Name, Path, Parse, _State) ->
    #{name => Name, model => <<>>, request => {get, Path, Parse}}.

embeddings_verb(Input, Opts, _State) ->
    #{
        name => embeddings,
        model => maps:get(model, Opts, <<>>),
        request => {post, "/embeddings",
                    openrouter_embeddings:build_request(Input, Opts),
                    fun openrouter_embeddings:parse_response/1}
    }.

-spec exchange(request(), #call_config{}) ->
    {ok, term()} | {error, #api_error{} | openrouter:response_reason()}.
exchange({get, Path, Parse}, #call_config{base_url = BaseUrl} = Config) ->
    get_once(BaseUrl ++ Path, Config, Parse);
exchange({post, Path, Body, Parse}, #call_config{base_url = BaseUrl} = Config) ->
    post_once(BaseUrl ++ Path, Body, Config, Parse).

%% -- Streaming -------------------------------------------------------

stream_resolved(CallerPid, Messages, Opts, State) ->
    case openrouter_provider_registry:resolve(Opts) of
        {error, _} = Err ->
            {reply, Err, State};
        {ok, Provider} ->
            Config = call_config(Opts, Provider, State),
            case check_auth(Config) of
                {error, _} = Err ->
                    {reply, Err, State};
                ok ->
                    stream_request(CallerPid, Messages, Opts, Config, State)
            end
    end.

stream_request(CallerPid, Messages, Opts,
               #call_config{provider = Provider} = Config, State) ->
    try Provider:build_chat_request(Messages, Opts) of
        Request ->
            stream_admitted(CallerPid, Request, Opts, Config, State)
    catch
        error:{Kind, _} = Reason when ?IS_RAISED_LOCAL_REASON(Kind) ->
            {reply, {error, Reason}, State}
    end.

stream_admitted(CallerPid, Request, _Opts,
                #call_config{provider = Provider} = Config, State) ->
    Url = Config#call_config.base_url ++ Provider:chat_path(),
    StreamOpts = #{
        provider => Provider,
        auth => Config#call_config.auth,
        timeout => Config#call_config.timeout,
        extra_headers => Config#call_config.extra_headers
    },
    StreamRef = make_ref(),
    {WorkerPid, MonRef} = spawn_monitor(fun() ->
        openrouter_stream_worker:start(
            CallerPid, StreamRef, Url, Request, StreamOpts)
    end),
    {reply, {ok, StreamRef, WorkerPid},
     track_worker({CallerPid, StreamRef}, chat_stream, MonRef, State)}.

%% -- Chat ------------------------------------------------------------

chat_resolved(Mode, Messages, Opts, From, State) ->
    case openrouter_provider_registry:resolve(Opts) of
        {error, _} = Err ->
            {reply, Err, State};
        {ok, Provider} ->
            Config = call_config(Opts, Provider, State),
            case check_auth(Config) of
                {error, _} = Err ->
                    {reply, Err, State};
                ok ->
                    post_chat(Mode, Config, Messages, Opts, From, State)
            end
    end.

post_chat(Mode, #call_config{provider = Provider} = Config,
          Messages, Opts, From, State) ->
    try Provider:build_chat_request(Messages, Opts) of
        Request ->
            Verb = #{name => chat, model => extract_model(Request),
                     request => {post, Provider:chat_path(), Request,
                                 fun Provider:parse_chat_response/1}},
            start_chat(Mode, Verb, Config, Opts, From, State)
    catch
        error:{Kind, _} = Reason when ?IS_RAISED_LOCAL_REASON(Kind) ->
            {reply, {error, Reason}, State}
    end.

start_chat(chat_once, Verb, Config, _Opts, From, State) ->
    {noreply, start_request_once(Verb, Config, From, State)};
start_chat(chat, Verb, Config, Opts, From, State) ->
    MaxRetries = maps:get(max_retries, Opts, State#state.max_retries),
    case is_integer(MaxRetries) andalso MaxRetries >= 0 of
        true ->
            {noreply, start_request(Verb, Config, From, State, MaxRetries)};
        false ->
            Error = openrouter_error:local_error(
                invalid_request, <<"max_retries must be a non-negative integer">>),
            {reply, {error, Error}, State}
    end.

%% -- Transport -------------------------------------------------------

call_config(Opts, Provider, #state{} = State) ->
    #call_config{
        provider = Provider,
        auth = Provider:resolve_auth(Opts, State#state.auth),
        base_url = Provider:base_url(Opts, State#state.base_url),
        timeout = resolve_request_timeout(Opts, State#state.timeout),
        extra_headers = resolve_extra_headers(Opts, State#state.extra_headers)
    }.

resolve_extra_headers(Opts, Default) when is_map(Opts) ->
    case maps:get(extra_headers, Opts, undefined) of
        undefined -> Default;
        L when is_list(L) -> L;
        Bad ->
            logger:warning("extra_headers must be a list, got: ~p", [Bad]),
            Default
    end.

resolve_request_timeout(Opts, DefaultTimeout) when is_map(Opts) ->
    maps:get(timeout, Opts, DefaultTimeout).

track_worker(From, Op, MonRef, State) ->
    NewInFlight = maps:put(MonRef, {From, Op}, State#state.in_flight),
    State#state{in_flight = NewInFlight}.

post_once(Url, Request, #call_config{provider = Provider} = Config, Parse) ->
    Headers = Provider:headers(
        Config#call_config.auth, Config#call_config.extra_headers),
    classify_http_result(
        openrouter_http:post_headers(
            Url, Request, Headers, Config#call_config.timeout),
        Parse, Config).

get_once(Url, Config, Parse) ->
    classify_http_result(
        openrouter_http:get(
            Url, Config#call_config.auth, Config#call_config.timeout,
            Config#call_config.extra_headers),
        Parse, Config).

%% Whether a failure is worth another attempt is the core's decision,
%% taken from error METADATA, so everything this reports has to travel
%% in the error rather than alongside it.
classify_http_result({ok, 200, Headers, Body}, ParseFun,
                     #call_config{provider = Provider}) ->
    RequestId = Provider:find_request_id(Headers),
    case ParseFun(Body) of
        {error, _} = Error ->
            log_upstream_error(200, RequestId, Body),
            inject_request_id(Error, RequestId);
        {ok, _} = Success ->
            inject_request_id(Success, RequestId)
    end;
classify_http_result({ok, StatusCode, Headers, Body}, _ParseFun,
                     #call_config{provider = Provider}) ->
    classify_http_error(Provider, StatusCode, Headers, Body);
classify_http_result({error, Reason}, _ParseFun, _Config) ->
    {error, openrouter_error:classify(Reason)}.

-spec classify_http_error(module(), integer(), openrouter_http:resp_headers(), binary()) ->
    {error, #api_error{}}.
classify_http_error(Provider, StatusCode, Headers, Body) ->
    RequestId = Provider:find_request_id(Headers),
    log_upstream_error(StatusCode, RequestId, Body),
    Error = inject_request_id_into_error(
                Provider:classify_error(StatusCode, Body), RequestId),
    {error, with_retry_after(Error, Provider:parse_retry_after(Headers))}.

log_upstream_error(Status, RequestId, Body) ->
    case application:get_env(erl_openrouter, log_upstream_errors) of
        {ok, true} ->
            SampleSize = min(byte_size(Body), 512),
            logger:notice(#{
                what => upstream_error_response,
                provider => openrouter,
                status => Status,
                request_id => RequestId,
                body_sample => binary:copy(binary:part(Body, 0, SampleSize)),
                body_truncated => byte_size(Body) > SampleSize
            });
        _Disabled ->
            ok
    end.

%% parse_retry_after/1 yields seconds or undefined.
with_retry_after(#api_error{} = Error, undefined) ->
    Error;
with_retry_after(#api_error{metadata = Meta} = Error, Seconds)
  when is_integer(Seconds), Seconds > 0, is_map(Meta) ->
    Error#api_error{metadata = Meta#{retry_after_ms => Seconds * 1000}}.

extract_model(RequestBinary) when is_binary(RequestBinary) ->
    try
        case openrouter_json:decode(RequestBinary) of
            {ok, #{<<"model">> := Model}} when is_binary(Model) -> Model;
            {ok, _} -> undefined;
            {error, _} -> undefined
        end
    catch
        error:badarg -> undefined
    end.

record_usage(Model, {ok, #chat_response{usage = Usage}}) ->
    openrouter_usage:record(Model, Usage);
record_usage(Model, {ok, #embedding_response{usage = Usage}}) ->
    openrouter_usage:record(Model, Usage);
record_usage(_, _) ->
    ok.

inject_request_id({ok, #chat_response{id = BodyId} = R}, RequestId) ->
    Id = coalesce_request_id(RequestId, BodyId),
    {ok, R#chat_response{request_id = Id}};
inject_request_id({ok, #embedding_response{} = R}, RequestId) ->
    {ok, R#embedding_response{request_id = RequestId}};
inject_request_id({error, #api_error{} = E}, RequestId) ->
    {error, inject_request_id_into_error(E, RequestId)};
inject_request_id(Other, _RequestId) ->
    Other.

inject_request_id_into_error(#api_error{metadata = Meta} = E, undefined) when is_map(Meta) ->
    E;
inject_request_id_into_error(#api_error{metadata = Meta} = E, RequestId) when is_map(Meta) ->
    E#api_error{metadata = Meta#{request_id => RequestId}}.

coalesce_request_id(undefined, BodyId) when is_binary(BodyId) -> BodyId;
coalesce_request_id(HeaderId, _) when is_binary(HeaderId) -> HeaderId.
