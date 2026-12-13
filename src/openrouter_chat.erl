-module(openrouter_chat).
%% @private
%% Internal module -- use {@link openrouter} for the public API.

-include("openrouter.hrl").

-export([build_request/2, parse_response/1]).
-export([classify_finish_reason/1]).
-export([extract_text_content/1]).

-spec build_request(Messages :: [map()], Opts :: map()) -> binary().
build_request(Messages, Opts) ->
    SafeMessages = openrouter_text:sanitize_messages(Messages),
    Base = #{<<"messages">> => SafeMessages},
    WithModel = maybe_set(<<"model">>, model, Opts, Base),
    WithTemp = maybe_set(<<"temperature">>, temperature, Opts, WithModel),
    WithTopP = maybe_set(<<"top_p">>, top_p, Opts, WithTemp),
    WithTopK = maybe_set(<<"top_k">>, top_k, Opts, WithTopP),
    WithFreq = maybe_set(<<"frequency_penalty">>, frequency_penalty, Opts, WithTopK),
    WithPres = maybe_set(<<"presence_penalty">>, presence_penalty, Opts, WithFreq),
    WithRep = maybe_set(<<"repetition_penalty">>, repetition_penalty, Opts, WithPres),
    WithMinP = maybe_set(<<"min_p">>, min_p, Opts, WithRep),
    WithTopA = maybe_set(<<"top_a">>, top_a, Opts, WithMinP),
    WithSeed = maybe_set(<<"seed">>, seed, Opts, WithTopA),
    WithMax = maybe_set(<<"max_tokens">>, max_tokens, Opts, WithSeed),
    WithStop = maybe_set(<<"stop">>, stop, Opts, WithMax),
    WithFmt = maybe_set(<<"response_format">>, response_format, Opts, WithStop),
    WithStream = guard_stream_opt(maybe_set(<<"stream">>, stream, Opts, WithFmt)),
    WithTools = maybe_add_tools(Opts, WithStream),
    WithChoice = maybe_add_tool_choice(Opts, WithTools),
    WithProvider = maybe_set(<<"provider">>, provider, Opts, WithChoice),
    {ok, Json} = openrouter_json:encode(WithProvider),
    Json.

-spec parse_response(Body :: binary()) ->
    {ok, #chat_response{}} |
    {error, #api_error{} |
            {parse_error, {parse_error, badarg | {term(), term()} | {term(), term(), term()}}}}.
parse_response(Body) ->
    case openrouter_json:decode(Body) of
        {ok, #{<<"error">> := _} = ErrorMap} ->
            {error, openrouter_error:from_body(ErrorMap)};
        {ok, Map} ->
            RawChoices = maps:get(<<"choices">>, Map, []),
            case validate_choices(RawChoices) of
                ok ->
                    Response = #chat_response{
                        id = maps:get(<<"id">>, Map, undefined),
                        model = maps:get(<<"model">>, Map, undefined),
                        choices = RawChoices,
                        usage = maps:get(<<"usage">>, Map, #{}),
                        cost = maps:get(<<"cost">>, Map, undefined)
                    },
                    {ok, Response};
                {error, _} = Err ->
                    Err
            end;
        {error, Reason} ->
            {error, {parse_error, Reason}}
    end.

-spec classify_finish_reason(binary() | undefined) ->
    undefined | stop | length | tool_calls | content_filter | binary().
classify_finish_reason(undefined) -> undefined;
classify_finish_reason(<<"stop">>) -> stop;
classify_finish_reason(<<"length">>) -> length;
classify_finish_reason(<<"tool_calls">>) -> tool_calls;
classify_finish_reason(<<"content_filter">>) -> content_filter;
classify_finish_reason(Other) when is_binary(Other) -> Other.

%% @doc Extract text content from a chat response choice message.
%% Handles three content formats:
%%   - Binary: plain text content (standard)
%%   - List: content blocks (extended thinking models return
%%     [{type: "thinking", ...}, {type: "text", text: "..."}])
%%   - null: content is absent, check reasoning_content fallback
%%
%% Returns the text content as a binary, or null if no text found.
-spec extract_text_content(map()) -> binary() | null.
extract_text_content(#{<<"message">> := Msg}) ->
    normalize_message_content(Msg);
extract_text_content(_) ->
    null.

%% ---- Internal -------------------------------------------------------

normalize_message_content(Msg) ->
    case maps:get(<<"content">>, Msg, null) of
        Bin when is_binary(Bin) ->
            Bin;
        Blocks when is_list(Blocks) ->
            %% Content blocks format from extended thinking models.
            %% Extract the text block(s), concatenate if multiple.
            extract_text_from_blocks(Blocks);
        null ->
            %% null or missing -- check reasoning_content fallback
            %% (some providers surface response text here for thinking models)
            case maps:get(<<"reasoning_content">>, Msg, undefined) of
                RC when is_binary(RC), RC =/= <<>> -> RC;
                undefined -> null;
                null -> null;
                <<>> -> null
            end
    end.

extract_text_from_blocks([]) -> null;
extract_text_from_blocks(Blocks) ->
    Texts = [T || #{<<"type">> := <<"text">>, <<"text">> := T} <- Blocks,
                  is_binary(T)],
    case Texts of
        [] -> null;
        [Single] -> Single;
        Multiple -> iolist_to_binary(lists:join(<<"\n">>, Multiple))
    end.

guard_stream_opt(#{<<"stream">> := true}) ->
    erlang:error({stream_not_supported,
                  <<"Streaming requires openrouter:chat_stream/2, not openrouter:chat/2">>});
guard_stream_opt(Map) ->
    Map.

maybe_set(JsonKey, OptKey, Opts, Map) ->
    openrouter_json:maybe_set(JsonKey, OptKey, Opts, Map).

maybe_add_tools(Opts, Map) ->
    case maps:get(tools, Opts, undefined) of
        undefined -> Map;
        [] -> Map;
        Tools when is_list(Tools) ->
            case openrouter_tools:validate_tools(Tools) of
                ok ->
                    Map#{<<"tools">> => openrouter_tools:encode_tools(Tools)};
                {error, Reason} ->
                    erlang:error(Reason)
            end
    end.

maybe_add_tool_choice(Opts, Map) ->
    case maps:get(tool_choice, Opts, undefined) of
        undefined -> Map;
        Choice ->
            case openrouter_tools:encode_tool_choice(Choice) of
                undefined -> Map;
                Encoded -> Map#{<<"tool_choice">> => Encoded}
            end
    end.

validate_choices(Choices) when is_list(Choices) ->
    validate_choices_1(Choices);
validate_choices(Choices) when not is_list(Choices) ->
    malformed_response(
        {choices_not_array, Choices},
        <<"response.choices must be an array">>).

validate_choices_1([]) ->
    ok;
validate_choices_1([Choice | Rest]) when is_map(Choice) ->
    case validate_choice(Choice) of
        ok -> validate_choices_1(Rest);
        {error, #api_error{}} = Error -> Error
    end;
validate_choices_1([Choice | _Rest]) when not is_map(Choice) ->
    malformed_response(
        {choice_not_object, Choice},
        <<"response choice must be an object">>);
validate_choices_1(ImproperTail) when not is_list(ImproperTail) ->
    malformed_response(
        {choices_improper_list, ImproperTail},
        <<"response.choices must be a proper array">>).

validate_choice(Choice) ->
    FinishReason = maps:get(<<"finish_reason">>, Choice, undefined),
    case validate_finish_reason(FinishReason) of
        ok ->
            case maps:find(<<"message">>, Choice) of
                {ok, Message} when is_map(Message) ->
                    validate_message(Message, FinishReason);
                {ok, Message} when not is_map(Message) ->
                    malformed_response(
                        {message_not_object, Message},
                        <<"choice.message must be an object">>);
                error ->
                    malformed_response(
                        missing_message,
                        <<"choice.message is required">>)
            end;
        {error, #api_error{}} = Error ->
            Error
    end.

validate_finish_reason(undefined) -> ok;
validate_finish_reason(null) -> ok;
validate_finish_reason(Reason) when is_binary(Reason) -> ok;
validate_finish_reason(Reason) when not is_binary(Reason) ->
    malformed_response(
        {finish_reason_not_string, Reason},
        <<"choice.finish_reason must be a string or null">>).

validate_message(Message, FinishReason) ->
    case validate_message_content(Message) of
        ok -> validate_message_tool_calls(Message, FinishReason);
        {error, #api_error{}} = Error -> Error
    end.

validate_message_content(Message) ->
    case maps:get(<<"content">>, Message, null) of
        Content when is_binary(Content); is_list(Content) ->
            ok;
        null ->
            case maps:get(<<"reasoning_content">>, Message, undefined) of
                Reasoning when is_binary(Reasoning) -> ok;
                undefined -> ok;
                null -> ok;
                Reasoning ->
                    malformed_response(
                        {reasoning_content_not_string, Reasoning},
                        <<"message.reasoning_content must be a string or null">>)
            end;
        Content ->
            malformed_response(
                {content_invalid, Content},
                <<"message.content must be a string, block array, or null">>)
    end.

validate_message_tool_calls(Message, FinishReason) ->
    case maps:find(<<"tool_calls">>, Message) of
        error when FinishReason =:= <<"tool_calls">> ->
            malformed_response(
                missing_tool_calls,
                <<"finish_reason=tool_calls but message.tool_calls missing">>);
        {ok, []} when FinishReason =:= <<"tool_calls">> ->
            malformed_response(
                empty_tool_calls,
                <<"finish_reason=tool_calls but message.tool_calls is empty">>);
        error ->
            ok;
        {ok, ToolCalls} when is_list(ToolCalls) ->
            validate_tool_calls(ToolCalls);
        {ok, ToolCalls} when not is_list(ToolCalls) ->
            malformed_response(
                {tool_calls_not_array, ToolCalls},
                <<"message.tool_calls must be an array">>)
    end.

validate_tool_calls([]) ->
    ok;
validate_tool_calls([#{
    <<"id">> := Id,
    <<"function">> := #{
        <<"name">> := Name,
        <<"arguments">> := Arguments
    }
} | Rest])
        when is_binary(Id), is_binary(Name),
             (is_binary(Arguments) orelse is_map(Arguments)) ->
    validate_tool_calls(Rest);
validate_tool_calls([ToolCall | _Rest]) when is_map(ToolCall) ->
    malformed_response(
        {invalid_tool_call, ToolCall},
        <<"tool call requires binary id, function.name, and object or JSON arguments">>);
validate_tool_calls([ToolCall | _Rest]) when not is_map(ToolCall) ->
    malformed_response(
        {tool_call_not_object, ToolCall},
        <<"tool call must be an object">>);
validate_tool_calls(ImproperTail) when not is_list(ImproperTail) ->
    malformed_response(
        {tool_calls_improper_list, ImproperTail},
        <<"message.tool_calls must be a proper array">>).

malformed_response(Reason, Message) ->
    {error, #api_error{
        type = malformed_response,
        message = Message,
        metadata = #{reason => {malformed_response, Reason}}
    }}.
