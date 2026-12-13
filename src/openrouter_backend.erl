-module(openrouter_backend).
-moduledoc """
Provider-neutral OpenRouter adapter for erl_llm and orchestrators.
Register this module as the `openrouter` backend. The chat and
embedding callbacks return normalized results and make one upstream
attempt.
""".

-behaviour(erl_llm_backend).

-export([
    contract_version/0,
    id/0,
    capabilities/0,
    send_chat/2,
    validate_chat_opts/1,
    send_embeddings/2
]).
-export([
    to_neutral/1,
    from_neutral/1,
    native_error/1,
    to_neutral_messages/1,
    from_neutral_messages/1
]).

-ifdef(TEST).
-export([translate_opts/1, translate_response/1,
         translate_embedding_response/1, translate_error/1]).
-endif.

-include("openrouter.hrl").

-doc """
Version of the erl_llm backend contract implemented here.
""".
contract_version() -> 2.
-doc """
Provider ID used in the backend registry.
""".
id() -> openrouter.

-doc """
Features supplied by this provider.
""".
capabilities() ->
    [chat, streaming, tools, structured_output, embeddings, reasoning].

-doc """
Convert native error results to erl_llm errors.
""".
-spec to_neutral({ok, term()} |
                 {error, #api_error{} | openrouter:local_reason() |
                         openrouter:response_reason()}) ->
    {ok, term()} | {error, erl_llm:error()}.
to_neutral({ok, Payload}) ->
    {ok, Payload};
to_neutral({error, Error}) ->
    {error, translate_error(Error)}.

-doc """
Convert erl_llm error results to native OpenRouter errors.
""".
-spec from_neutral({ok, term()} | {error, erl_llm:error()}) ->
    {ok, term()} |
    {error, #api_error{} | openrouter:local_reason() |
            openrouter:response_reason()}.
from_neutral({ok, Payload}) ->
    {ok, Payload};
from_neutral({error, Error}) ->
    {error, native_error(Error)}.

-doc """
Recover the native failure reason from a normalized error.
""".
-spec native_error(erl_llm:error()) ->
    #api_error{} | openrouter:local_reason() | openrouter:response_reason().
native_error(Error) ->
    unwrap_reason(
        erl_llm:error_type(Error), erl_llm:error_metadata(Error), Error).

unwrap_reason(invalid_request,
              #{source := local, provider := openrouter, reason := Reason},
              _Error) when is_tuple(Reason) ->
    Reason;
unwrap_reason(malformed_response,
              #{source := remote, provider := openrouter, reason := Reason},
              _Error) when is_tuple(Reason) ->
    Reason;
unwrap_reason(Type, Metadata, Error) when is_atom(Type), is_map(Metadata) ->
    #api_error{
        type = Type,
        code = erl_llm:error_code(Error),
        message = erl_llm:error_message(Error),
        metadata = Metadata
    }.

-doc """
Send a single chat completion using neutral messages and options.
""".
send_chat(Messages, Opts) ->
    case route_opts(Opts) of
        {ok, RoutedOpts} ->
            NativeMessages = from_neutral_messages(Messages),
            case openrouter_client:chat_once(
                NativeMessages, adapter_opts(RoutedOpts)
            ) of
                {ok, Response} -> translate_response(Response);
                {error, Error} -> {error, translate_error(Error)}
            end;
        {error, _} = Error ->
            Error
    end.

-doc """
Send a single embedding request for one string or a list of strings.
""".
send_embeddings(Input, Opts) ->
    case route_opts(Opts) of
        {ok, RoutedOpts} ->
            case openrouter_client:embeddings_once(
                Input, adapter_opts(RoutedOpts)
            ) of
                {ok, Response} -> translate_embedding_response(Response);
                {error, Error} -> {error, translate_error(Error)}
            end;
        {error, _} = Error ->
            Error
    end.

-doc """
Check routed options and resolve credentials without sending a request.
""".
validate_chat_opts(Opts) ->
    case route_opts(Opts) of
        {ok, RoutedOpts} ->
            case openrouter:validate_chat_opts(adapter_opts(RoutedOpts)) of
                ok -> ok;
                {error, Error} -> {error, translate_error(Error)}
            end;
        {error, _} = Error ->
            Error
    end.

route_opts(Opts) ->
    case maps:get(credential_scope, Opts, default) of
        default -> route_endpoint(maps:remove(credential_scope, Opts));
        Scope -> {error, reason_error(
            invalid_request, local, {unsupported_credential_scope, Scope})}
    end.

route_endpoint(Opts) ->
    case maps:take(endpoint, Opts) of
        error -> {ok, Opts};
        {<<>>, Rest} -> {ok, Rest};
        {Endpoint, Rest} when is_binary(Endpoint) ->
            {ok, Rest#{base_url => string:trim(binary_to_list(Endpoint),
                                               trailing, "/")}};
        {Invalid, _Rest} ->
            {error, reason_error(
                invalid_request, local, {invalid_endpoint, Invalid})}
    end.

adapter_opts(Opts) ->
    Translated = translate_opts(Opts),
    case maps:get(model, Translated, undefined) of
        <<>> -> maps:remove(model, Translated);
        Model when is_binary(Model) -> Translated;
        undefined -> Translated
    end.

translate_opts(Opts) ->
    case maps:find(tools, Opts) of
        {ok, Tools} -> Opts#{tools => [translate_tool(Tool) || Tool <- Tools]};
        error -> Opts
    end.

translate_tool(Tool) ->
    case erl_llm:provider_data(Tool, openrouter) of
        {ok, Native} when is_record(Native, tool); is_map(Native) ->
            Native;
        error ->
            #tool{
                function = #tool_function{
                    name = erl_llm:tool_name(Tool),
                    description = erl_llm:tool_description(Tool),
                    parameters = erl_llm:tool_parameters(Tool),
                    strict = erl_llm:tool_strict(Tool)
                }
            }
    end.

-doc """
Convert OpenRouter wire messages to provider-neutral messages.
""".
-spec to_neutral_messages([map()]) -> [erl_llm:message()].
to_neutral_messages(Messages) ->
    [case normalize_message(Message) of
         {ok, Neutral} -> Neutral;
         {error, Reason} -> erlang:error({invalid_message, Reason})
     end || Message <- Messages].

-doc """
Convert neutral messages to OpenRouter wire messages.
""".
-spec from_neutral_messages([erl_llm:message()]) -> [map()].
from_neutral_messages(Messages) ->
    [from_neutral_message(Message) || Message <- Messages].

from_neutral_message(Message) ->
    case erl_llm:provider_data(Message, openrouter) of
        {ok, Native} when is_map(Native) ->
            Native;
        error ->
            build_native_message(Message)
    end.

build_native_message(Message) ->
    Role = role_binary(erl_llm:message_role(Message)),
    Content = native_content(
        erl_llm:message_role(Message),
        erl_llm:message_content(Message)),
    Base = #{<<"role">> => Role, <<"content">> => Content},
    WithCalls = case erl_llm:message_tool_calls(Message) of
        [] -> Base;
        Calls ->
            Base#{<<"tool_calls">> =>
                [from_neutral_tool_call(Call) || Call <- Calls]}
    end,
    case erl_llm:message_tool_call_id(Message) of
        undefined -> WithCalls;
        ToolCallId -> WithCalls#{<<"tool_call_id">> => ToolCallId}
    end.

from_neutral_tool_call(Call) ->
    case erl_llm:provider_data(Call, openrouter) of
        {ok, Native} when is_map(Native) ->
            Native;
        error ->
            {ok, Arguments} =
                openrouter_json:encode(erl_llm:tool_call_arguments(Call)),
            #{
                <<"id">> => erl_llm:tool_call_id(Call),
                <<"type">> => <<"function">>,
                <<"function">> => #{
                    <<"name">> => erl_llm:tool_call_name(Call),
                    <<"arguments">> => Arguments
                }
            }
    end.

translate_response(Native = #chat_response{
    id = Id,
    model = Model,
    choices = Choices,
    usage = RawUsage,
    cost = Cost,
    request_id = RequestId
}) ->
    case normalize_outputs(Choices, []) of
        {ok, Outputs} ->
            Usage = erl_llm:new_usage(#{
                input_tokens => maps:get(<<"prompt_tokens">>, RawUsage, 0),
                output_tokens => maps:get(
                    <<"completion_tokens">>, RawUsage, 0),
                total_tokens => maps:get(
                    <<"total_tokens">>, RawUsage,
                    maps:get(<<"prompt_tokens">>, RawUsage, 0) +
                    maps:get(<<"completion_tokens">>, RawUsage, 0)),
                provider_data => #{openrouter => RawUsage}
            }),
            {ok, erl_llm:new_response(#{
                id => Id,
                model => Model,
                outputs => Outputs,
                usage => Usage,
                cost => Cost,
                request_id => RequestId,
                provider_data => #{openrouter => Native}
            })};
        {error, Reason} ->
            {error, reason_error(
                malformed_response, remote,
                {invalid_tool_arguments, Reason})}
    end.

translate_embedding_response(Native = #embedding_response{
    model = Model,
    data = Data,
    usage = RawUsage,
    request_id = RequestId
}) ->
    case normalize_embeddings(Data, []) of
        {ok, Embeddings} ->
            InputTokens = maps:get(
                <<"prompt_tokens">>, RawUsage,
                maps:get(<<"total_tokens">>, RawUsage, 0)),
            Usage = erl_llm:new_usage(#{
                input_tokens => InputTokens,
                output_tokens => 0,
                total_tokens => maps:get(
                    <<"total_tokens">>, RawUsage, InputTokens),
                provider_data => #{openrouter => RawUsage}
            }),
            {ok, erl_llm:new_embedding_response(#{
                model => Model,
                embeddings => Embeddings,
                usage => Usage,
                request_id => RequestId,
                provider_data => #{openrouter => Native}
            })};
        {error, Reason} ->
            {error, reason_error(
                malformed_response, remote, Reason)}
    end.

normalize_embeddings([], Acc) ->
    {ok, lists:reverse(Acc)};
normalize_embeddings([Item | Rest], Acc) ->
    case normalize_embedding(Item) of
        {ok, Embedding} ->
            normalize_embeddings(Rest, [Embedding | Acc]);
        {error, _Reason} = Error ->
            Error
    end.

normalize_embedding(#{index := Index, embedding := Vector} = Item)
  when is_integer(Index), Index >= 0, is_list(Vector), Vector =/= [] ->
    case lists:all(fun is_number/1, Vector) of
        true ->
            {ok, erl_llm:new_embedding(#{
                index => Index,
                vector => Vector,
                provider_data => #{openrouter => Item}
            })};
        false ->
            {error, {invalid_embedding_vector, Index}}
    end;
normalize_embedding(Item) ->
    {error, {invalid_embedding_item, Item}}.

normalize_outputs([], Acc) ->
    {ok, lists:reverse(Acc)};
normalize_outputs([Choice | Rest], Acc) ->
    case normalize_output(Choice) of
        {ok, Output} -> normalize_outputs(Rest, [Output | Acc]);
        {error, _Reason} = Error -> Error
    end.

normalize_output(Choice) ->
    case normalize_message(maps:get(<<"message">>, Choice, #{})) of
        {ok, Message} ->
            {ok, erl_llm:new_output(#{
                index => maps:get(<<"index">>, Choice, 0),
                message => Message,
                finish_reason => normalize_finish_reason(
                    maps:get(<<"finish_reason">>, Choice, undefined)),
                provider_data => #{openrouter => Choice}
            })};
        {error, _Reason} = Error ->
            Error
    end.

normalize_message(Message) when is_map(Message) ->
    case normalize_role(maps:get(<<"role">>, Message, undefined)) of
        {ok, Role} ->
            RawChoice = #{<<"message">> => Message},
            Content = normalize_content(
                openrouter_chat:extract_text_content(RawChoice)),
            case normalize_tool_calls(
                maps:get(<<"tool_calls">>, Message, []), []) of
                {ok, ToolCalls} ->
                    {ok, erl_llm:new_message(#{
                        role => Role,
                        content => Content,
                        tool_calls => ToolCalls,
                        tool_call_id => maps:get(
                            <<"tool_call_id">>, Message, undefined),
                        provider_data => #{openrouter => Message}
                    })};
                {error, _Reason} = Error ->
                    Error
            end;
        {error, _Reason} = Error ->
            Error
    end.

normalize_tool_calls([], Acc) ->
    {ok, lists:reverse(Acc)};
normalize_tool_calls([Call | Rest], Acc) ->
    case normalize_tool_call(Call) of
        {ok, ToolCall} -> normalize_tool_calls(Rest, [ToolCall | Acc]);
        {error, _Reason} = Error -> Error
    end.

normalize_tool_call(#{
    <<"id">> := Id,
    <<"function">> := #{
        <<"name">> := Name,
        <<"arguments">> := Arguments
    }
} = Call) ->
    case decode_arguments(Arguments) of
        {ok, ArgumentMap} ->
            {ok, erl_llm:new_tool_call(#{
                id => Id,
                name => Name,
                arguments => ArgumentMap,
                provider_data => #{openrouter => Call}
            })};
        {error, _Reason} = Error ->
            Error
    end.

decode_arguments(Arguments) when is_map(Arguments) ->
    {ok, Arguments};
decode_arguments(Arguments) when is_binary(Arguments) ->
    case openrouter_json:decode(Arguments) of
        {ok, Map} when is_map(Map) -> {ok, Map};
        {ok, Other} -> {error, {arguments_not_object, Other}};
        {error, Reason} -> {error, Reason}
    end.

normalize_role(<<"system">>) -> {ok, system};
normalize_role(<<"user">>) -> {ok, user};
normalize_role(<<"assistant">>) -> {ok, assistant};
normalize_role(<<"tool">>) -> {ok, tool};
normalize_role(Other) -> {error, {unsupported_role, Other}}.

normalize_content(null) -> undefined;
normalize_content(Content) when is_binary(Content) -> Content.

normalize_finish_reason(<<"stop">>) -> stop;
normalize_finish_reason(<<"tool_calls">>) -> tool_calls;
normalize_finish_reason(<<"length">>) -> length;
normalize_finish_reason(<<"content_filter">>) -> content_filter;
normalize_finish_reason(undefined) -> undefined;
normalize_finish_reason(null) -> undefined;
normalize_finish_reason(Other) when is_binary(Other) -> {provider, Other}.

role_binary(system) -> <<"system">>;
role_binary(user) -> <<"user">>;
role_binary(assistant) -> <<"assistant">>;
role_binary(tool) -> <<"tool">>.

native_content(assistant, undefined) -> null;
native_content(_Role, Content) -> Content.

translate_error(#api_error{
    type = Type,
    code = Code,
    message = Message,
    metadata = Metadata
}) ->
    erl_llm:new_error(#{
        type => Type,
        code => Code,
        message => Message,
        metadata => Metadata
    });
translate_error({Kind, _} = Reason) when ?IS_LOCAL_REASON(Kind) ->
    reason_error(invalid_request, local, Reason);
translate_error({Kind, _} = Reason) when ?IS_RESPONSE_REASON(Kind) ->
    reason_error(malformed_response, remote, Reason).

reason_error(Type, Source, Reason) ->
    erl_llm:new_error(#{
        type => Type,
        message => iolist_to_binary(io_lib:format("~p", [Reason])),
        metadata => #{
            source => Source,
            provider => openrouter,
            reason => Reason
        }
    }).
