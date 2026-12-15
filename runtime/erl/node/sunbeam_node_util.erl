%%%-------------------------------------------------------------------
%%% @doc Node.js `util` and `util/types` implementation for sunbeam.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_util).

-export([
    exports/0,
    types_exports/0,
    text_encoder_ctor/0,
    text_decoder_ctor/0,
    format_args/1,
    inspect_val/1,
    is_deep_strict_equal/2
]).

-define(H, sunbeam_node_helpers).
-define(CUSTOM_PROMISIFY_SYM, {ts_sym, {global, <<"nodejs.util.promisify.custom">>}, <<"nodejs.util.promisify.custom">>}).
-define(CUSTOM_INSPECT_SYM, {ts_sym, {global, <<"nodejs.util.inspect.custom">>}, <<"nodejs.util.inspect.custom">>}).
-define(TO_STRING_TAG, {ts_sym, to_string_tag, <<"Symbol.toStringTag">>}).

%%====================================================================
%% Module Exports
%%====================================================================

exports() ->
    case ?H:state_get(mod_util) of
        undefined ->
            Types = types_exports(),
            TextEncoder = text_encoder_ctor(),
            TextDecoder = text_decoder_ctor(),
            Promisify = make_promisify_fn(),
            Inspect = make_inspect_fn(),
            Mod = ?H:make_module([
                {<<"format">>, ?H:fn(fun util_format/2, <<"format">>, 1)},
                {<<"formatWithOptions">>, ?H:fn(fun util_format_with_options/2, <<"formatWithOptions">>, 2)},
                {<<"inspect">>, Inspect},
                {<<"promisify">>, Promisify},
                {<<"callbackify">>, ?H:fn(fun util_callbackify/2, <<"callbackify">>, 1)},
                {<<"inherits">>, ?H:fn(fun util_inherits/2, <<"inherits">>, 2)},
                {<<"deprecate">>, ?H:fn(fun util_deprecate/2, <<"deprecate">>, 2)},
                {<<"debuglog">>, ?H:fn(fun util_debuglog/2, <<"debuglog">>, 1)},
                {<<"debug">>, ?H:fn(fun util_debuglog/2, <<"debug">>, 1)},
                {<<"isDeepStrictEqual">>, ?H:fn(fun util_is_deep_strict_equal/2, <<"isDeepStrictEqual">>, 2)},
                {<<"TextEncoder">>, TextEncoder},
                {<<"TextDecoder">>, TextDecoder},
                {<<"parseArgs">>, ?H:fn(fun util_parse_args/2, <<"parseArgs">>, 1)},
                {<<"stripVTControlCharacters">>, ?H:fn(fun util_strip_vt/2, <<"stripVTControlCharacters">>, 1)},
                {<<"styleText">>, ?H:fn(fun util_style_text/2, <<"styleText">>, 2)},
                {<<"toUSVString">>, ?H:fn(fun util_to_usv_string/2, <<"toUSVString">>, 1)},
                {<<"getSystemErrorName">>, ?H:fn(fun util_get_sys_err_name/2, <<"getSystemErrorName">>, 1)},
                {<<"getCallSites">>, ?H:fn(fun util_get_call_sites/2, <<"getCallSites">>, 2)},
                {<<"types">>, Types},
                %% Legacy type predicates still occasionally used
                {<<"isArray">>, ?H:fn(fun(_, Args) -> is_js_array(?H:arg(Args, 0)) end, <<"isArray">>, 1)},
                {<<"isBoolean">>, ?H:fn(fun(_, Args) -> is_boolean(?H:arg(Args, 0)) end, <<"isBoolean">>, 1)},
                {<<"isNull">>, ?H:fn(fun(_, Args) -> ?H:arg(Args, 0) =:= null end, <<"isNull">>, 1)},
                {<<"isNullOrUndefined">>, ?H:fn(fun(_, Args) -> ?H:is_nullish(?H:arg(Args, 0)) end, <<"isNullOrUndefined">>, 1)},
                {<<"isNumber">>, ?H:fn(fun(_, Args) -> is_js_number(?H:arg(Args, 0)) end, <<"isNumber">>, 1)},
                {<<"isString">>, ?H:fn(fun(_, Args) -> is_binary(?H:arg(Args, 0)) end, <<"isString">>, 1)},
                {<<"isSymbol">>, ?H:fn(fun(_, Args) -> is_js_symbol(?H:arg(Args, 0)) end, <<"isSymbol">>, 1)},
                {<<"isUndefined">>, ?H:fn(fun(_, Args) -> ?H:arg(Args, 0) =:= undefined end, <<"isUndefined">>, 1)},
                {<<"isObject">>, ?H:fn(fun(_, Args) -> is_js_object(?H:arg(Args, 0)) end, <<"isObject">>, 1)},
                {<<"isFunction">>, ?H:fn(fun(_, Args) -> ?H:is_callable(?H:arg(Args, 0)) end, <<"isFunction">>, 1)},
                {<<"isDate">>, ?H:fn(fun(_, Args) -> type_is_date(?H:arg(Args, 0)) end, <<"isDate">>, 1)},
                {<<"isRegExp">>, ?H:fn(fun(_, Args) -> type_is_regexp(?H:arg(Args, 0)) end, <<"isRegExp">>, 1)},
                {<<"isError">>, ?H:fn(fun(_, Args) -> type_is_native_error(?H:arg(Args, 0)) end, <<"isError">>, 1)},
                {<<"isBuffer">>, ?H:fn(fun(_, Args) -> ?H:is_buffer(?H:arg(Args, 0)) end, <<"isBuffer">>, 1)},
                {<<"isPrimitive">>, ?H:fn(fun(_, Args) -> is_js_primitive(?H:arg(Args, 0)) end, <<"isPrimitive">>, 1)}
            ]),
            ?H:state_put(mod_util, Mod),
            Mod;
        Cached ->
            Cached
    end.

types_exports() ->
    case ?H:state_get(mod_util_types) of
        undefined ->
            Mod = ?H:make_module([
                {<<"isDate">>, ?H:fn(fun(_, A) -> type_is_date(?H:arg(A, 0)) end, <<"isDate">>, 1)},
                {<<"isRegExp">>, ?H:fn(fun(_, A) -> type_is_regexp(?H:arg(A, 0)) end, <<"isRegExp">>, 1)},
                {<<"isPromise">>, ?H:fn(fun(_, A) -> type_is_promise(?H:arg(A, 0)) end, <<"isPromise">>, 1)},
                {<<"isMap">>, ?H:fn(fun(_, A) -> type_is_map(?H:arg(A, 0)) end, <<"isMap">>, 1)},
                {<<"isSet">>, ?H:fn(fun(_, A) -> type_is_set(?H:arg(A, 0)) end, <<"isSet">>, 1)},
                {<<"isUint8Array">>, ?H:fn(fun(_, A) -> type_is_uint8_array(?H:arg(A, 0)) end, <<"isUint8Array">>, 1)},
                {<<"isTypedArray">>, ?H:fn(fun(_, A) -> type_is_typed_array(?H:arg(A, 0)) end, <<"isTypedArray">>, 1)},
                {<<"isArrayBuffer">>, ?H:fn(fun(_, A) -> type_is_array_buffer(?H:arg(A, 0)) end, <<"isArrayBuffer">>, 1)},
                {<<"isAnyArrayBuffer">>, ?H:fn(fun(_, A) -> type_is_any_array_buffer(?H:arg(A, 0)) end, <<"isAnyArrayBuffer">>, 1)},
                {<<"isSharedArrayBuffer">>, ?H:fn(fun(_, A) -> type_is_shared_array_buffer(?H:arg(A, 0)) end, <<"isSharedArrayBuffer">>, 1)},
                {<<"isDataView">>, ?H:fn(fun(_, A) -> type_is_data_view(?H:arg(A, 0)) end, <<"isDataView">>, 1)},
                {<<"isNativeError">>, ?H:fn(fun(_, A) -> type_is_native_error(?H:arg(A, 0)) end, <<"isNativeError">>, 1)},
                {<<"isAsyncFunction">>, ?H:fn(fun(_, A) -> type_is_async_fn(?H:arg(A, 0)) end, <<"isAsyncFunction">>, 1)},
                {<<"isGeneratorFunction">>, ?H:fn(fun(_, A) -> type_is_generator_fn(?H:arg(A, 0)) end, <<"isGeneratorFunction">>, 1)},
                {<<"isGeneratorObject">>, ?H:fn(fun(_, A) -> type_is_generator_obj(?H:arg(A, 0)) end, <<"isGeneratorObject">>, 1)},
                {<<"isBoxedPrimitive">>, ?H:fn(fun(_, A) -> type_is_boxed_primitive(?H:arg(A, 0)) end, <<"isBoxedPrimitive">>, 1)},
                {<<"isNumberObject">>, ?H:fn(fun(_, A) -> type_is_boxed_type(?H:arg(A, 0), <<"Number">>) end, <<"isNumberObject">>, 1)},
                {<<"isStringObject">>, ?H:fn(fun(_, A) -> type_is_boxed_type(?H:arg(A, 0), <<"String">>) end, <<"isStringObject">>, 1)},
                {<<"isBooleanObject">>, ?H:fn(fun(_, A) -> type_is_boxed_type(?H:arg(A, 0), <<"Boolean">>) end, <<"isBooleanObject">>, 1)},
                {<<"isBigIntObject">>, ?H:fn(fun(_, A) -> type_is_boxed_type(?H:arg(A, 0), <<"BigInt">>) end, <<"isBigIntObject">>, 1)},
                {<<"isSymbolObject">>, ?H:fn(fun(_, A) -> type_is_boxed_type(?H:arg(A, 0), <<"Symbol">>) end, <<"isSymbolObject">>, 1)},
                {<<"isProxy">>, ?H:fn(fun(_, A) -> type_is_proxy(?H:arg(A, 0)) end, <<"isProxy">>, 1)},
                {<<"isWeakMap">>, ?H:fn(fun(_, A) -> type_is_weak_map(?H:arg(A, 0)) end, <<"isWeakMap">>, 1)},
                {<<"isWeakSet">>, ?H:fn(fun(_, A) -> type_is_weak_set(?H:arg(A, 0)) end, <<"isWeakSet">>, 1)},
                {<<"isArrayBufferView">>, ?H:fn(fun(_, A) -> type_is_array_buffer_view(?H:arg(A, 0)) end, <<"isArrayBufferView">>, 1)},
                {<<"isInt8Array">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"Int8Array">>) end, <<"isInt8Array">>, 1)},
                {<<"isUint8ClampedArray">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"Uint8ClampedArray">>) end, <<"isUint8ClampedArray">>, 1)},
                {<<"isInt16Array">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"Int16Array">>) end, <<"isInt16Array">>, 1)},
                {<<"isUint16Array">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"Uint16Array">>) end, <<"isUint16Array">>, 1)},
                {<<"isInt32Array">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"Int32Array">>) end, <<"isInt32Array">>, 1)},
                {<<"isUint32Array">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"Uint32Array">>) end, <<"isUint32Array">>, 1)},
                {<<"isFloat32Array">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"Float32Array">>) end, <<"isFloat32Array">>, 1)},
                {<<"isFloat64Array">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"Float64Array">>) end, <<"isFloat64Array">>, 1)},
                {<<"isBigInt64Array">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"BigInt64Array">>) end, <<"isBigInt64Array">>, 1)},
                {<<"isBigUint64Array">>, ?H:fn(fun(_, A) -> type_is_named_typed_array(?H:arg(A, 0), <<"BigUint64Array">>) end, <<"isBigUint64Array">>, 1)}
            ]),
            ?H:state_put(mod_util_types, Mod),
            Mod;
        Cached ->
            Cached
    end.

%%====================================================================
%% util.format & util.formatWithOptions
%%====================================================================

util_format(_This, Args) ->
    format_args(Args).

util_format_with_options(_This, []) ->
    <<>>;
util_format_with_options(_This, [_Opts]) ->
    <<>>;
util_format_with_options(_This, [Opts | Rest]) ->
    format_args_opts(Rest, parse_inspect_opts(Opts)).

format_args(Args) ->
    format_args_opts(Args, default_inspect_opts()).

format_args_opts([], _Opts) ->
    <<>>;
format_args_opts([Fmt | Rest], Opts) when is_binary(Fmt) ->
    {Formatted, Remaining} = format_string(Fmt, Rest, Opts, []),
    Extra = [format_extra_arg(A, Opts) || A <- Remaining],
    case Extra of
        [] -> Formatted;
        _ -> iolist_to_binary([Formatted, [[<<" ">>, E] || E <- Extra]])
    end;
format_args_opts(Args, Opts) ->
    Parts = [format_extra_arg(A, Opts) || A <- Args],
    iolist_to_binary(lists:join(<<" ">>, Parts)).

format_extra_arg(B, _Opts) when is_binary(B) -> B;
format_extra_arg(Val, Opts) -> inspect_impl(Val, Opts).

format_string(<<>>, Rest, _Opts, Acc) ->
    {iolist_to_binary(lists:reverse(Acc)), Rest};
format_string(Fmt, Rest, Opts, Acc) ->
    case binary:match(Fmt, <<"%">>) of
        nomatch ->
            {iolist_to_binary(lists:reverse([Fmt | Acc])), Rest};
        {0, 1} ->
            format_spec(Fmt, Rest, Opts, Acc);
        {Pos, 1} ->
            Prefix = binary:part(Fmt, 0, Pos),
            After = binary:part(Fmt, Pos, byte_size(Fmt) - Pos),
            format_spec(After, Rest, Opts, [Prefix | Acc])
    end.

format_spec(<<"%%", Tail/binary>>, Rest, Opts, Acc) ->
    format_string(Tail, Rest, Opts, [<<"%">> | Acc]);
format_spec(<<"%s", Tail/binary>>, [Arg | Rest], Opts, Acc) ->
    S = case Arg of
        B when is_binary(B) -> B;
        I when is_integer(I) -> integer_to_binary(I);
        {ts_bigint, I} -> <<(integer_to_binary(I))/binary, "n">>;
        {ts_sym, _, Desc} -> format_symbol(Desc);
        _ -> ?H:to_bin(Arg)
    end,
    format_string(Tail, Rest, Opts, [S | Acc]);
format_spec(<<"%d", Tail/binary>>, [Arg | Rest], Opts, Acc) ->
    S = case Arg of
        I when is_integer(I) -> integer_to_binary(I);
        {ts_bigint, I} -> <<(integer_to_binary(I))/binary, "n">>;
        {ts_sym, _, _} -> <<"NaN">>;
        _ -> format_num(?H:to_num(Arg))
    end,
    format_string(Tail, Rest, Opts, [S | Acc]);
format_spec(<<"%i", Tail/binary>>, [Arg | Rest], Opts, Acc) ->
    S = case Arg of
        I when is_integer(I) -> integer_to_binary(I);
        {ts_bigint, I} -> <<(integer_to_binary(I))/binary, "n">>;
        {ts_sym, _, _} -> <<"NaN">>;
        B when is_binary(B) ->
            ParseIntFn = sunbeam_rt:get_global(<<"parseInt">>),
            case ?H:is_callable(ParseIntFn) of
                true -> format_num(?H:call(ParseIntFn, undefined, [B, 10]));
                false -> format_num(?H:to_num(B))
            end;
        _ ->
            case ?H:to_num(Arg) of
                I when is_integer(I) -> integer_to_binary(I);
                F when is_float(F) -> integer_to_binary(trunc(F));
                _ -> <<"NaN">>
            end
    end,
    format_string(Tail, Rest, Opts, [S | Acc]);
format_spec(<<"%f", Tail/binary>>, [Arg | Rest], Opts, Acc) ->
    S = case Arg of
        {ts_sym, _, _} -> <<"NaN">>;
        _ -> format_num(?H:to_num(Arg))
    end,
    format_string(Tail, Rest, Opts, [S | Acc]);
format_spec(<<"%j", Tail/binary>>, [Arg | Rest], Opts, Acc) ->
    S = safe_json_stringify(Arg),
    format_string(Tail, Rest, Opts, [S | Acc]);
format_spec(<<"%o", Tail/binary>>, [Arg | Rest], Opts, Acc) ->
    S = inspect_impl(Arg, Opts#{show_hidden => true}),
    format_string(Tail, Rest, Opts, [S | Acc]);
format_spec(<<"%O", Tail/binary>>, [Arg | Rest], Opts, Acc) ->
    S = inspect_impl(Arg, Opts),
    format_string(Tail, Rest, Opts, [S | Acc]);
format_spec(<<"%c", Tail/binary>>, [_Arg | Rest], Opts, Acc) ->
    format_string(Tail, Rest, Opts, Acc);
format_spec(<<C, Tail/binary>>, Rest, Opts, Acc) ->
    format_string(Tail, Rest, Opts, [<<C>> | Acc]).

safe_json_stringify(Val) ->
    try
        JsonObj = sunbeam_rt:get_global(<<"JSON">>),
        case ?H:is_nullish(JsonObj) of
            false ->
                case ?H:call_method(JsonObj, <<"stringify">>, [Val]) of
                    B when is_binary(B) -> B;
                    _ -> inspect_val(Val)
                end;
            true ->
                inspect_val(Val)
        end
    catch
        _:_ -> <<"[Circular]">>
    end.

%%====================================================================
%% util.inspect
%%====================================================================

make_inspect_fn() ->
    Fn = ?H:fn(fun util_inspect/2, <<"inspect">>, 2),
    ?H:set(Fn, <<"custom">>, ?CUSTOM_INSPECT_SYM),
    DefaultOpts = ?H:new_obj([
        {<<"showHidden">>, false},
        {<<"depth">>, 2},
        {<<"colors">>, false},
        {<<"customInspect">>, true},
        {<<"showProxy">>, false},
        {<<"maxArrayLength">>, 100},
        {<<"maxStringLength">>, 10000},
        {<<"compact">>, 3},
        {<<"sorted">>, false}
    ]),
    ?H:set(Fn, <<"defaultOptions">>, DefaultOpts),
    Fn.

util_inspect(_This, Args) ->
    Val = ?H:arg(Args, 0),
    OptsVal = ?H:arg(Args, 1),
    Opts = parse_inspect_opts(OptsVal),
    inspect_impl(Val, Opts).

inspect_val(Val) ->
    inspect_impl(Val, default_inspect_opts()).

default_inspect_opts() ->
    #{depth => 2, max_array => 100, show_hidden => false, custom_inspect => true}.

parse_inspect_opts(Val) when is_integer(Val) ->
    (default_inspect_opts())#{depth => Val};
parse_inspect_opts({ts_obj, _} = Obj) ->
    D = case ?H:get(Obj, <<"depth">>) of
        null -> 999;
        {ts_num, inf} -> 999;
        I when is_integer(I) -> I;
        _ -> 2
    end,
    MA = case ?H:get(Obj, <<"maxArrayLength">>) of
        null -> 1000000;
        I2 when is_integer(I2) -> I2;
        _ -> 100
    end,
    SH = ?H:to_bool(?H:get(Obj, <<"showHidden">>, false)),
    CI = case ?H:get(Obj, <<"customInspect">>) of
        false -> false;
        _ -> true
    end,
    #{depth => D, max_array => MA, show_hidden => SH, custom_inspect => CI};
parse_inspect_opts(_) ->
    default_inspect_opts().

inspect_impl(Val, Opts) ->
    iolist_to_binary(inspect_rec(Val, 0, #{}, Opts)).

inspect_rec(undefined, _Depth, _Seen, _Opts) -> <<"undefined">>;
inspect_rec(null, _Depth, _Seen, _Opts) -> <<"null">>;
inspect_rec(true, _Depth, _Seen, _Opts) -> <<"true">>;
inspect_rec(false, _Depth, _Seen, _Opts) -> <<"false">>;
inspect_rec({ts_num, nan}, _Depth, _Seen, _Opts) -> <<"NaN">>;
inspect_rec({ts_num, inf}, _Depth, _Seen, _Opts) -> <<"Infinity">>;
inspect_rec({ts_num, neg_inf}, _Depth, _Seen, _Opts) -> <<"-Infinity">>;
inspect_rec(N, _Depth, _Seen, _Opts) when is_integer(N); is_float(N) ->
    format_num(N);
inspect_rec({ts_bigint, I}, _Depth, _Seen, _Opts) ->
    <<(integer_to_binary(I))/binary, "n">>;
inspect_rec({ts_sym, _, Desc}, _Depth, _Seen, _Opts) ->
    format_symbol(Desc);
inspect_rec(B, _Depth, _Seen, _Opts) when is_binary(B) ->
    quote_js_string(B);
inspect_rec({ts_otp_atom, A}, _Depth, _Seen, _Opts) ->
    atom_to_binary(A, utf8);
inspect_rec({ts_otp_tuple, T}, Depth, Seen, Opts) ->
    Elems = [inspect_rec(E, Depth + 1, Seen, Opts) || E <- tuple_to_list(T)],
    [<<"{ ">>, lists:join(<<", ">>, Elems), <<" }">>];
inspect_rec({ts_date, _} = D, _Depth, _Seen, _Opts) ->
    try
        ?H:call_method(D, <<"toISOString">>, [])
    catch
        _:_ -> <<"Invalid Date">>
    end;
inspect_rec({ts_regexp, _} = R, _Depth, _Seen, _Opts) ->
    Src = ?H:to_bin(?H:get(R, <<"source">>, <<>>)),
    Flags = ?H:to_bin(?H:get(R, <<"flags">>, <<>>)),
    [<<"/">>, Src, <<"/">>, Flags];
inspect_rec({ts_err, _} = E, _Depth, _Seen, _Opts) ->
    case ?H:get(E, <<"stack">>) of
        S when is_binary(S), byte_size(S) > 0 -> S;
        _ ->
            Name = ?H:to_bin(?H:get(E, <<"name">>, <<"Error">>)),
            Msg = ?H:to_bin(?H:get(E, <<"message">>, <<>>)),
            case Msg of
                <<>> -> Name;
                _ -> [Name, <<": ">>, Msg]
            end
    end;
inspect_rec({ts_promise, _}, _Depth, _Seen, _Opts) ->
    <<"Promise { <pending> }">>;
inspect_rec({ts_fast_fn, _, _, Name, _}, _Depth, _Seen, _Opts) ->
    case Name of
        <<>> -> <<"[Function (anonymous)]">>;
        _ when is_binary(Name) -> [<<"[Function: ">>, Name, <<"]">>];
        _ -> <<"[Function (anonymous)]">>
    end;
inspect_rec({ts_fn, _} = Fn, _Depth, _Seen, _Opts) ->
    Name = case ?H:get(Fn, <<"name">>) of
        N when is_binary(N), byte_size(N) > 0 -> N;
        _ -> <<>>
    end,
    case Name of
        <<>> -> <<"[Function (anonymous)]">>;
        _ -> [<<"[Function: ">>, Name, <<"]">>]
    end;
inspect_rec({ts_buf, _} = Buf, _Depth, _Seen, _Opts) ->
    inspect_buffer_or_ab(Buf);
inspect_rec({ts_typed_arr, _} = TA, _Depth, _Seen, _Opts) ->
    inspect_typed_array(TA);
inspect_rec({ts_map, Ref} = M, Depth, Seen, Opts) ->
    case maps:is_key(Ref, Seen) of
        true -> <<"[Circular *1]">>;
        false ->
            case type_is_weak_map(M) of
                true -> <<"WeakMap { <items unknown> }">>;
                false ->
                    MaxDepth = maps:get(depth, Opts, 2),
                    Size = ?H:get(M, <<"size">>, 0),
                    case Depth > MaxDepth of
                        true -> [<<"Map(">>, integer_to_binary(Size), <<") [Map]">>];
                        false ->
                            Seen2 = Seen#{Ref => true},
                            Pairs = collect_map_entries(M),
                            case Pairs of
                                [] -> <<"Map(0) {}">>;
                                _ ->
                                    Items = [
                                        [inspect_rec(K, Depth + 1, Seen2, Opts), <<" => ">>, inspect_rec(V, Depth + 1, Seen2, Opts)]
                                        || {K, V} <- Pairs
                                    ],
                                    [<<"Map(">>, integer_to_binary(length(Pairs)), <<") { ">>,
                                     lists:join(<<", ">>, Items), <<" }">>]
                            end
                    end
            end
    end;
inspect_rec({ts_set, Ref} = S, Depth, Seen, Opts) ->
    case maps:is_key(Ref, Seen) of
        true -> <<"[Circular *1]">>;
        false ->
            case type_is_weak_set(S) of
                true -> <<"WeakSet { <items unknown> }">>;
                false ->
                    MaxDepth = maps:get(depth, Opts, 2),
                    Size = ?H:get(S, <<"size">>, 0),
                    case Depth > MaxDepth of
                        true -> [<<"Set(">>, integer_to_binary(Size), <<") [Set]">>];
                        false ->
                            Seen2 = Seen#{Ref => true},
                            Elems = collect_set_values(S),
                            case Elems of
                                [] -> <<"Set(0) {}">>;
                                _ ->
                                    Items = [inspect_rec(E, Depth + 1, Seen2, Opts) || E <- Elems],
                                    [<<"Set(">>, integer_to_binary(length(Elems)), <<") { ">>,
                                     lists:join(<<", ">>, Items), <<" }">>]
                            end
                    end
            end
    end;
inspect_rec({ts_arr, Ref} = Arr, Depth, Seen, Opts) ->
    case maps:is_key(Ref, Seen) of
        true -> <<"[Circular *1]">>;
        false ->
            MaxDepth = maps:get(depth, Opts, 2),
            case Depth > MaxDepth of
                true -> <<"[Array]">>;
                false ->
                    Seen2 = Seen#{Ref => true},
                    Elems = ?H:arr_to_list(Arr),
                    MaxLen = maps:get(max_array, Opts, 100),
                    Len = length(Elems),
                    {Shown, Extra} = if
                        Len > MaxLen -> {lists:sublist(Elems, MaxLen), Len - MaxLen};
                        true -> {Elems, 0}
                    end,
                    Items = [inspect_rec(E, Depth + 1, Seen2, Opts) || E <- Shown],
                    AllItems = case Extra of
                        0 -> Items;
                        N -> Items ++ [[<<"... ">>, integer_to_binary(N), <<" more items">>]]
                    end,
                    case AllItems of
                        [] -> <<"[]">>;
                        _ -> [<<"[ ">>, lists:join(<<", ">>, AllItems), <<" ]">>]
                    end
            end
    end;
inspect_rec({ts_obj, Ref} = Obj, Depth, Seen, Opts) ->
    case ?H:is_buffer(Obj) of
        true -> inspect_buffer_or_ab(Obj);
        false ->
            case maps:is_key(Ref, Seen) of
                true -> <<"[Circular *1]">>;
                false ->
                    %% Check custom inspect
                    Custom = case maps:get(custom_inspect, Opts, true) of
                        true -> ?H:get(Obj, ?CUSTOM_INSPECT_SYM);
                        false -> undefined
                    end,
                    case ?H:is_callable(Custom) of
                        true ->
                            try
                                ?H:to_bin(?H:call(Custom, Obj, [Depth]))
                            catch
                                _:_ -> inspect_plain_obj(Obj, Ref, Depth, Seen, Opts)
                            end;
                        false ->
                            inspect_plain_obj(Obj, Ref, Depth, Seen, Opts)
                    end
            end
    end;
inspect_rec({ts_proxy, _}, _Depth, _Seen, _Opts) ->
    <<"Proxy {}">>;
inspect_rec({ts_gen, _}, _Depth, _Seen, _Opts) ->
    <<"Object [Generator] {}">>;
inspect_rec(Other, _Depth, _Seen, _Opts) ->
    iolist_to_binary(io_lib:format("~p", [Other])).

inspect_plain_obj(Obj, Ref, Depth, Seen, Opts) ->
    MaxDepth = maps:get(depth, Opts, 2),
    CtorName = get_ctor_name(Obj),
    Prefix = case CtorName of
        undefined -> <<>>;
        <<"Object">> -> <<>>;
        Name -> <<Name/binary, " ">>
    end,
    case Depth > MaxDepth of
        true ->
            case CtorName of
                undefined -> <<"[Object]">>;
                N -> [<<"[">>, N, <<"]">>]
            end;
        false ->
            Seen2 = Seen#{Ref => true},
            Keys = ?H:obj_keys(Obj),
            case Keys of
                [] -> [Prefix, <<"{}">>];
                _ ->
                    Items = [
                        [format_key(K), <<": ">>, inspect_rec(?H:get(Obj, K), Depth + 1, Seen2, Opts)]
                        || K <- Keys
                    ],
                    [Prefix, <<"{ ">>, lists:join(<<", ">>, Items), <<" }">>]
            end
    end.

inspect_buffer_or_ab(Buf) ->
    case ?H:is_buffer(Buf) of
        true ->
            Bytes = sunbeam_node_buffer:get_bytes(Buf),
            inspect_hex_bytes(<<"Buffer">>, Bytes, 50);
        false ->
            CtorName = get_ctor_name(Buf),
            case CtorName of
                <<"DataView">> ->
                    BL = ?H:get(Buf, <<"byteLength">>, 0),
                    [<<"DataView { byteLength: ">>, integer_to_binary(?H:to_int(BL, 0)), <<" }">>];
                _ ->
                    BL = ?H:get(Buf, <<"byteLength">>, 0),
                    [<<"ArrayBuffer { byteLength: ">>, integer_to_binary(?H:to_int(BL, 0)), <<" }">>]
            end
    end.

inspect_typed_array(TA) ->
    Name = case get_ctor_name(TA) of
        undefined -> <<"Uint8Array">>;
        N -> N
    end,
    case ?H:is_buffer(TA) of
        true ->
            Bytes = sunbeam_node_buffer:get_bytes(TA),
            inspect_hex_bytes(<<"Buffer">>, Bytes, 50);
        false ->
            Elems = ?H:arr_to_list(TA),
            Len = length(Elems),
            Shown = lists:sublist(Elems, 50),
            Strs = [format_num(E) || E <- Shown],
            [Name, <<"(">>, integer_to_binary(Len), <<") [ ">>, lists:join(<<", ">>, Strs), <<" ]">>]
    end.

inspect_hex_bytes(Label, Bytes, MaxBytes) ->
    Len = byte_size(Bytes),
    {Shown, Extra} = if
        Len > MaxBytes -> {binary:part(Bytes, 0, MaxBytes), Len - MaxBytes};
        true -> {Bytes, 0}
    end,
    HexParts = [string:lowercase(binary:encode_hex(<<B>>)) || <<B:8>> <= Shown],
    Tail = case Extra of
        0 -> <<>>;
        N -> [<<" ... ">>, integer_to_binary(N), <<" more bytes">>]
    end,
    case HexParts of
        [] -> [<<"<">>, Label, <<">">>];
        _ -> [<<"<">>, Label, <<" ">>, lists:join(<<" ">>, HexParts), Tail, <<">">>]
    end.

format_key(K) when is_binary(K) ->
    case is_valid_ident(K) of
        true -> K;
        false -> quote_js_string(K)
    end;
format_key(K) ->
    quote_js_string(?H:to_bin(K)).

is_valid_ident(<<>>) -> false;
is_valid_ident(<<C, Rest/binary>>) ->
    is_ident_start(C) andalso is_ident_rest(Rest).

is_ident_start(C) ->
    (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse C =:= $_ orelse C =:= $$.

is_ident_rest(<<>>) -> true;
is_ident_rest(<<C, Rest/binary>>) ->
    (is_ident_start(C) orelse (C >= $0 andalso C =< $9)) andalso is_ident_rest(Rest).

quote_js_string(Bin) ->
    Escaped = escape_js_str(Bin, <<>>),
    <<"'", Escaped/binary, "'">>.

escape_js_str(<<>>, Acc) -> Acc;
escape_js_str(<<$', Rest/binary>>, Acc) -> escape_js_str(Rest, <<Acc/binary, "\\'">>);
escape_js_str(<<$\\, Rest/binary>>, Acc) -> escape_js_str(Rest, <<Acc/binary, "\\\\">>);
escape_js_str(<<$\n, Rest/binary>>, Acc) -> escape_js_str(Rest, <<Acc/binary, "\\n">>);
escape_js_str(<<$\r, Rest/binary>>, Acc) -> escape_js_str(Rest, <<Acc/binary, "\\r">>);
escape_js_str(<<$\t, Rest/binary>>, Acc) -> escape_js_str(Rest, <<Acc/binary, "\\t">>);
escape_js_str(<<C, Rest/binary>>, Acc) -> escape_js_str(Rest, <<Acc/binary, C>>).

format_num({ts_num, nan}) -> <<"NaN">>;
format_num({ts_num, inf}) -> <<"Infinity">>;
format_num({ts_num, neg_inf}) -> <<"-Infinity">>;
format_num(I) when is_integer(I) -> integer_to_binary(I);
format_num(F) when is_float(F) ->
    case F == trunc(F) andalso abs(F) < 1.0e15 of
        true ->
            %% Check -0.0
            case <<F/float>> of
                <<1:1, 0:63>> -> <<"-0">>;
                _ -> integer_to_binary(trunc(F))
            end;
        false ->
            float_to_binary(F, [short])
    end;
format_num(Other) -> ?H:to_bin(Other).

format_symbol(undefined) -> <<"Symbol()">>;
format_symbol(Desc) when is_binary(Desc) -> <<"Symbol(", Desc/binary, ")">>;
format_symbol(_) -> <<"Symbol()">>.

%%====================================================================
%% util.promisify & util.callbackify & inherits & deprecate & debuglog
%%====================================================================

make_promisify_fn() ->
    Fn = ?H:fn(fun util_promisify/2, <<"promisify">>, 1),
    ?H:set(Fn, <<"custom">>, ?CUSTOM_PROMISIFY_SYM),
    Fn.

util_promisify(_This, Args) ->
    Orig = ?H:arg(Args, 0),
    case ?H:is_callable(Orig) of
        false ->
            ?H:throw_type_error(<<"The \"original\" argument must be of type Function">>);
        true ->
            case ?H:get(Orig, ?CUSTOM_PROMISIFY_SYM) of
                Custom when Custom =/= undefined ->
                    case ?H:is_callable(Custom) of
                        true -> Custom;
                        false -> ?H:throw_type_error(<<"The \"util.promisify.custom\" property must be of type Function">>)
                    end;
                undefined ->
                    ?H:fn(fun(CallThis, CallArgs) ->
                        {Prom, Resolve, Reject} = ?H:make_deferred(),
                        Cb = ?H:fn(fun(_CbThis, CbArgs) ->
                            Err = ?H:arg(CbArgs, 0),
                            case ?H:is_nullish(Err) of
                                true ->
                                    Val = ?H:arg(CbArgs, 1),
                                    Resolve(Val);
                                false ->
                                    Reject(Err)
                            end,
                            undefined
                        end, <<"promisifyCallback">>, 2),
                        try
                            ?H:call(Orig, CallThis, CallArgs ++ [Cb])
                        catch
                            throw:{ts_throw, E} ->
                                Reject(E);
                            Class:Reason:Stack ->
                                JsErr = sunbeam_rt:catch_error(Class, Reason, Stack),
                                Reject(JsErr)
                        end,
                        Prom
                    end, <<"promisified">>, 0)
            end
    end.

util_callbackify(_This, Args) ->
    Orig = ?H:arg(Args, 0),
    case ?H:is_callable(Orig) of
        false ->
            ?H:throw_type_error(<<"The \"original\" argument must be of type Function">>);
        true ->
            ?H:fn(fun(CallThis, CallArgs) ->
                case lists:reverse(CallArgs) of
                    [] ->
                        ?H:throw_type_error(<<"The last argument must be of type Function">>);
                    [Cb | RevRest] ->
                        case ?H:is_callable(Cb) of
                            false ->
                                ?H:throw_type_error(<<"The last argument must be of type Function">>);
                            true ->
                                FnArgs = lists:reverse(RevRest),
                                Prom = ?H:call(Orig, CallThis, FnArgs),
                                OnFulfilled = ?H:fn(fun(_, A) ->
                                    ?H:call(Cb, undefined, [null, ?H:arg(A, 0)]),
                                    undefined
                                end, <<"onFulfilled">>, 1),
                                OnRejected = ?H:fn(fun(_, A) ->
                                    Reason = ?H:arg(A, 0),
                                    Err = case ?H:to_bool(Reason) of
                                        true -> Reason;
                                        false ->
                                            E = ?H:make_error(<<"Error">>, <<"Promise was rejected with a falsy value">>),
                                            ?H:set(E, <<"reason">>, Reason),
                                            E
                                    end,
                                    ?H:call(Cb, undefined, [Err]),
                                    undefined
                                end, <<"onRejected">>, 1),
                                case ?H:is_callable(?H:get(Prom, <<"then">>)) of
                                    true ->
                                        ?H:call_method(Prom, <<"then">>, [OnFulfilled, OnRejected]);
                                    false ->
                                        ?H:call(Cb, undefined, [null, Prom])
                                end,
                                undefined
                        end
                end
            end, <<"callbackified">>, 0)
    end.

util_inherits(_This, Args) ->
    Ctor = ?H:arg(Args, 0),
    SuperCtor = ?H:arg(Args, 1),
    case ?H:is_nullish(Ctor) of
        true ->
            throw_invalid_arg_type(<<"ctor">>, <<"argument">>, <<"function">>, Ctor);
        false -> ok
    end,
    case ?H:is_nullish(SuperCtor) of
        true ->
            throw_invalid_arg_type(<<"superCtor">>, <<"argument">>, <<"function">>, SuperCtor);
        false -> ok
    end,
    SuperProto = ?H:get(SuperCtor, <<"prototype">>),
    case SuperProto =:= undefined of
        true ->
            throw_invalid_arg_type(<<"superCtor.prototype">>, <<"property">>, <<"object">>, SuperProto);
        false -> ok
    end,
    sunbeam_js:define_property(Ctor, <<"super_">>, #{
        value => SuperCtor,
        writable => true,
        enumerable => false,
        configurable => true
    }),
    ObjectGlobal = sunbeam_rt:get_global(<<"Object">>),
    case ?H:is_nullish(ObjectGlobal) of
        true -> ok;
        false ->
            CtorProto = ?H:get(Ctor, <<"prototype">>),
            case ?H:is_nullish(CtorProto) of
                true ->
                    NewProto = ?H:call_method(ObjectGlobal, <<"create">>, [SuperProto]),
                    ?H:set(NewProto, <<"constructor">>, Ctor),
                    ?H:set(Ctor, <<"prototype">>, NewProto);
                false ->
                    ?H:call_method(ObjectGlobal, <<"setPrototypeOf">>, [CtorProto, SuperProto])
            end
    end,
    undefined.

throw_invalid_arg_type(Name, Kind, Expected, Received) ->
    RecStr = case Received of
        undefined -> <<"undefined">>;
        null -> <<"null">>;
        B when is_binary(B) -> <<"type string ('", B/binary, "')">>;
        Other ->
            T = sunbeam_js:typeof(Other),
            <<"type ", T/binary>>
    end,
    Msg = <<"The \"", Name/binary, "\" ", Kind/binary, " must be of type ", Expected/binary, ". Received ", RecStr/binary>>,
    Err = ?H:make_error(<<"TypeError">>, Msg),
    ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_TYPE">>),
    sunbeam_rt:throw_js(Err).

util_deprecate(_This, Args) ->
    Fn = ?H:arg(Args, 0),
    Msg = ?H:to_bin(?H:arg(Args, 1, <<>>)),
    Code = ?H:arg(Args, 2),
    WarnedRef = ?H:state_new(false),
    ?H:fn(fun(CallThis, CallArgs) ->
        case ?H:state_get(WarnedRef, false) of
            false ->
                ?H:state_put(WarnedRef, true),
                Prefix = case ?H:is_nullish(Code) of
                    true -> <<"DeprecationWarning: ">>;
                    false -> <<"[", (?H:to_bin(Code))/binary, "] DeprecationWarning: ">>
                end,
                io:put_chars(standard_error, <<Prefix/binary, Msg/binary, "\n">>);
            true ->
                ok
        end,
        ?H:call(Fn, CallThis, CallArgs)
    end, <<"deprecated">>, 0).

util_debuglog(_This, Args) ->
    Section = string:uppercase(?H:to_bin(?H:arg(Args, 0, <<>>))),
    Enabled = is_debug_enabled(Section),
    Fn = ?H:fn(fun(_T, CallArgs) ->
        case Enabled of
            true ->
                Text = format_args(CallArgs),
                Pid = list_to_binary(os:getpid()),
                io:put_chars(standard_error, <<Section/binary, " ", Pid/binary, ": ", Text/binary, "\n">>);
            false ->
                ok
        end,
        undefined
    end, <<"debug">>, 0),
    ?H:set(Fn, <<"enabled">>, Enabled),
    Fn.

is_debug_enabled(Section) ->
    case os:getenv("NODE_DEBUG") of
        false -> false;
        Val ->
            Tokens = string:split(string:uppercase(list_to_binary(Val)), <<",">>, all),
            lists:any(fun(T) ->
                Trimmed = string:trim(T),
                Trimmed =:= Section orelse Trimmed =:= <<"*">>
            end, Tokens)
    end.

%%====================================================================
%% util.isDeepStrictEqual
%%====================================================================

util_is_deep_strict_equal(_This, Args) ->
    SkipProto = ?H:to_bool(?H:arg(Args, 2, false)),
    deep_eq(?H:arg(Args, 0), ?H:arg(Args, 1), #{}, SkipProto).

is_deep_strict_equal(A, B) ->
    deep_eq(A, B, #{}, false).

deep_eq({ts_num, nan}, {ts_num, nan}, _Seen, _SkipProto) -> true;
deep_eq(A, B, _Seen, _SkipProto) when is_float(A), is_float(B) ->
    %% Distinguish +0.0 and -0.0 like Object.is
    case {<<A/float>>, <<B/float>>} of
        {<<0:64>>, <<1:1, 0:63>>} -> false;
        {<<1:1, 0:63>>, <<0:64>>} -> false;
        _ -> A == B
    end;
deep_eq(A, B, _Seen, _SkipProto) when is_integer(A), is_float(B) ->
    case <<B/float>> of
        <<1:1, 0:63>> when A =:= 0 -> false;
        _ -> A == B
    end;
deep_eq(A, B, _Seen, _SkipProto) when is_float(A), is_integer(B) ->
    case <<A/float>> of
        <<1:1, 0:63>> when B =:= 0 -> false;
        _ -> A == B
    end;
deep_eq(A, A, _Seen, _SkipProto) -> true;
deep_eq({ts_bigint, I1}, {ts_bigint, I2}, _Seen, _SkipProto) -> I1 =:= I2;
deep_eq({ts_date, R1} = D1, {ts_date, R2} = D2, Seen, SkipProto) ->
    proto_eq(D1, D2, SkipProto) andalso
    deep_eq(?H:call_method(D1, <<"getTime">>, []), ?H:call_method(D2, <<"getTime">>, []), #{}, SkipProto) andalso
    deep_eq_obj_props(D1, D2, Seen#{{R1, R2} => true}, SkipProto);
deep_eq({ts_regexp, R1} = Reg1, {ts_regexp, R2} = Reg2, Seen, SkipProto) ->
    proto_eq(Reg1, Reg2, SkipProto) andalso
    ?H:get(Reg1, <<"source">>) =:= ?H:get(Reg2, <<"source">>) andalso
    ?H:get(Reg1, <<"flags">>) =:= ?H:get(Reg2, <<"flags">>) andalso
    deep_eq_obj_props(Reg1, Reg2, Seen#{{R1, R2} => true}, SkipProto);
deep_eq({ts_buf, R1} = B1, {ts_buf, R2} = B2, Seen, SkipProto) ->
    proto_eq(B1, B2, SkipProto) andalso
    sunbeam_node_buffer:get_bytes(B1) =:= sunbeam_node_buffer:get_bytes(B2) andalso
    deep_eq_obj_props(B1, B2, Seen#{{R1, R2} => true}, SkipProto);
deep_eq({ts_typed_arr, R1} = T1, {ts_typed_arr, R2} = T2, Seen, SkipProto) ->
    proto_eq(T1, T2, SkipProto) andalso
    sunbeam_node_buffer:get_bytes(T1) =:= sunbeam_node_buffer:get_bytes(T2) andalso
    deep_eq_obj_props(T1, T2, Seen#{{R1, R2} => true}, SkipProto);
deep_eq({ts_typed_arr, R1} = T1, {ts_buf, R2} = B2, Seen, SkipProto) ->
    ?H:is_buffer(B2) andalso
    proto_eq(T1, B2, SkipProto) andalso
    sunbeam_node_buffer:get_bytes(T1) =:= sunbeam_node_buffer:get_bytes(B2) andalso
    deep_eq_obj_props(T1, B2, Seen#{{R1, R2} => true}, SkipProto);
deep_eq({ts_buf, R1} = B1, {ts_typed_arr, R2} = T2, Seen, SkipProto) ->
    ?H:is_buffer(B1) andalso
    proto_eq(B1, T2, SkipProto) andalso
    sunbeam_node_buffer:get_bytes(B1) =:= sunbeam_node_buffer:get_bytes(T2) andalso
    deep_eq_obj_props(B1, T2, Seen#{{R1, R2} => true}, SkipProto);
deep_eq({ts_arr, R1} = A1, {ts_arr, R2} = A2, Seen, SkipProto) ->
    Pair = {R1, R2},
    case maps:is_key(Pair, Seen) of
        true -> true;
        false ->
            E1 = sunbeam_js:get_heap(R1),
            E2 = sunbeam_js:get_heap(R2),
            ProtoOk = SkipProto orelse (maps:get(proto, E1, undefined) =:= maps:get(proto, E2, undefined)),
            ProtoOk andalso
            begin
                Seen2 = Seen#{Pair => true},
                Len1 = maps:get(length, E1, 0),
                Len2 = maps:get(length, E2, 0),
                Len1 =:= Len2 andalso
                deep_eq_lists(sunbeam_js:array_to_list(A1), sunbeam_js:array_to_list(A2), Seen2, SkipProto) andalso
                begin
                    P1 = maps:get(props, E1, #{}),
                    P2 = maps:get(props, E2, #{}),
                    case map_size(P1) =:= 0 andalso map_size(P2) =:= 0 of
                        true -> true;
                        false -> deep_eq_obj_props(A1, A2, Seen2, SkipProto)
                    end
                end
            end
    end;
deep_eq({ts_map, R1} = M1, {ts_map, R2} = M2, Seen, SkipProto) ->
    Pair = {R1, R2},
    case maps:is_key(Pair, Seen) of
        true -> true;
        false ->
            proto_eq(M1, M2, SkipProto) andalso
            begin
                E1 = collect_map_entries(M1),
                E2 = collect_map_entries(M2),
                Seen2 = Seen#{Pair => true},
                length(E1) =:= length(E2) andalso
                    deep_eq_map_entries(E1, E2, Seen2, SkipProto) andalso
                    deep_eq_obj_props(M1, M2, Seen2, SkipProto)
            end
    end;
deep_eq({ts_set, R1} = S1, {ts_set, R2} = S2, Seen, SkipProto) ->
    Pair = {R1, R2},
    case maps:is_key(Pair, Seen) of
        true -> true;
        false ->
            proto_eq(S1, S2, SkipProto) andalso
            begin
                E1 = collect_set_values(S1),
                E2 = collect_set_values(S2),
                Seen2 = Seen#{Pair => true},
                length(E1) =:= length(E2) andalso
                    deep_eq_set_values(E1, E2, Seen2, SkipProto) andalso
                    deep_eq_obj_props(S1, S2, Seen2, SkipProto)
            end
    end;
deep_eq({ts_err, R1} = E1, {ts_err, R2} = E2, Seen, SkipProto) ->
    proto_eq(E1, E2, SkipProto) andalso
    ?H:get(E1, <<"name">>) =:= ?H:get(E2, <<"name">>) andalso
    ?H:get(E1, <<"message">>) =:= ?H:get(E2, <<"message">>) andalso
    deep_eq_obj_props(E1, E2, Seen#{{R1, R2} => true}, SkipProto);
deep_eq({ts_obj, R1} = O1, {ts_obj, R2} = O2, Seen, SkipProto) ->
    Pair = {R1, R2},
    case maps:is_key(Pair, Seen) of
        true -> true;
        false ->
            E1 = sunbeam_js:get_heap(R1),
            E2 = sunbeam_js:get_heap(R2),
            ProtoOk = SkipProto orelse (maps:get(proto, E1, undefined) =:= maps:get(proto, E2, undefined)),
            case ProtoOk of
                false -> false;
                true ->
                    Seen2 = Seen#{Pair => true},
                    case {maps:find(primitive_value, E1), maps:find(primitive_value, E2)} of
                        {{ok, P1}, {ok, P2}} ->
                            boxed_prim_eq(P1, P2) andalso
                            deep_eq_heap_props(O1, O2, E1, E2, Seen2, SkipProto);
                        {error, error} ->
                            deep_eq_heap_props(O1, O2, E1, E2, Seen2, SkipProto);
                        _ ->
                            false
                    end
            end
    end;
deep_eq(A, B, _Seen, SkipProto) ->
    case {?H:is_buffer(A), ?H:is_buffer(B)} of
        {true, true} ->
            proto_eq(A, B, SkipProto) andalso
            sunbeam_node_buffer:get_bytes(A) =:= sunbeam_node_buffer:get_bytes(B);
        _ ->
            false
    end.

deep_eq_heap_props(O1, O2, #{props := P1}, #{props := P2}, Seen, SkipProto) ->
    case map_size(P1) =:= map_size(P2) of
        true ->
            case deep_eq_fast_props(maps:next(maps:iterator(P1)), P2, Seen, SkipProto) of
                fallback -> deep_eq_obj_props(O1, O2, Seen, SkipProto);
                Bool -> Bool
            end;
        false ->
            deep_eq_obj_props(O1, O2, Seen, SkipProto)
    end;
deep_eq_heap_props(O1, O2, _E1, _E2, Seen, SkipProto) ->
    deep_eq_obj_props(O1, O2, Seen, SkipProto).

deep_eq_fast_props(none, _P2, _Seen, _SkipProto) ->
    true;
deep_eq_fast_props({K, {v, V1}, Iter}, P2, Seen, SkipProto) when is_binary(K) ->
    case maps:find(K, P2) of
        {ok, {v, V2}} ->
            case deep_eq(V1, V2, Seen, SkipProto) of
                true -> deep_eq_fast_props(maps:next(Iter), P2, Seen, SkipProto);
                false -> false
            end;
        {ok, _} ->
            fallback;
        error ->
            false
    end;
deep_eq_fast_props(_, _P2, _Seen, _SkipProto) ->
    fallback.

proto_eq(_A, _B, true) -> true;
proto_eq(A, B, false) -> sunbeam_js:get_proto(A) =:= sunbeam_js:get_proto(B).

get_boxed_prim({ts_obj, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{primitive_value := Prim} -> {ok, Prim};
        _ -> none
    end;
get_boxed_prim(_) ->
    none.

boxed_prim_eq(P1, P2) when is_boolean(P1), is_boolean(P2) -> P1 =:= P2;
boxed_prim_eq(P1, P2) when is_binary(P1), is_binary(P2) -> P1 =:= P2;
boxed_prim_eq({ts_sym, Id1, _}, {ts_sym, Id2, _}) -> Id1 =:= Id2;
boxed_prim_eq({ts_bigint, I1}, {ts_bigint, I2}) -> I1 =:= I2;
boxed_prim_eq(P1, P2) ->
    case is_js_number(P1) andalso is_js_number(P2) of
        true -> deep_eq(P1, P2, #{}, false);
        false -> false
    end.

deep_eq_lists([], [], _Seen, _SkipProto) -> true;
deep_eq_lists([H1 | T1], [H2 | T2], Seen, SkipProto) ->
    deep_eq(H1, H2, Seen, SkipProto) andalso deep_eq_lists(T1, T2, Seen, SkipProto);
deep_eq_lists(_, _, _, _) -> false.

deep_eq_obj_props(O1, O2, Seen, SkipProto) ->
    K1 = lists:sort(sunbeam_js:own_enumerable_keys(O1)),
    K2 = lists:sort(sunbeam_js:own_enumerable_keys(O2)),
    K1 =:= K2 andalso
    lists:all(fun(K) ->
        deep_eq(?H:get(O1, K), ?H:get(O2, K), Seen, SkipProto)
    end, K1) andalso
    begin
        S1 = own_enumerable_symbols(O1),
        S2 = own_enumerable_symbols(O2),
        length(S1) =:= length(S2) andalso
        lists:all(fun(Sym) ->
            lists:member(Sym, S2) andalso
            deep_eq(?H:get(O1, Sym), ?H:get(O2, Sym), Seen, SkipProto)
        end, S1)
    end.

own_enumerable_symbols({Tag, Ref}) when Tag =:= ts_map; Tag =:= ts_set ->
    case sunbeam_js:get_heap(Ref) of
        #{props := Props} ->
            [K || {K, V} <- maps:to_list(Props),
                  is_tuple(K), element(1, K) =:= ts_sym,
                  is_prop_entry_enum(V)];
        _ -> []
    end;
own_enumerable_symbols(Obj) ->
    [S || S <- sunbeam_js:own_symbol_keys(Obj), is_own_sym_enumerable(Obj, S)].

is_prop_entry_enum({v, _}) -> true;
is_prop_entry_enum({desc, M}) -> maps:get(enumerable, M, false);
is_prop_entry_enum(_) -> false.

is_own_sym_enumerable(Obj, Sym) ->
    case sunbeam_js:get_own_property_descriptor(Obj, Sym) of
        undefined -> false;
        Desc -> ?H:get(Desc, <<"enumerable">>, false) =:= true
    end.

deep_eq_map_entries([], [], _Seen, _SkipProto) -> true;
deep_eq_map_entries([{K1, V1} | Rest1], Entries2, Seen, SkipProto) ->
    case take_matching_entry(K1, V1, Entries2, Seen, SkipProto, []) of
        {ok, Rem2} -> deep_eq_map_entries(Rest1, Rem2, Seen, SkipProto);
        not_found -> false
    end;
deep_eq_map_entries(_, _, _, _) -> false.

take_matching_entry(_K, _V, [], _Seen, _SkipProto, _Acc) -> not_found;
take_matching_entry(K1, V1, [{K2, V2} | T], Seen, SkipProto, Acc) ->
    case deep_eq(K1, K2, Seen, SkipProto) andalso deep_eq(V1, V2, Seen, SkipProto) of
        true -> {ok, lists:reverse(Acc, T)};
        false -> take_matching_entry(K1, V1, T, Seen, SkipProto, [{K2, V2} | Acc])
    end.

deep_eq_set_values([], [], _Seen, _SkipProto) -> true;
deep_eq_set_values([V1 | Rest1], Vals2, Seen, SkipProto) ->
    case take_matching_val(V1, Vals2, Seen, SkipProto, []) of
        {ok, Rem2} -> deep_eq_set_values(Rest1, Rem2, Seen, SkipProto);
        not_found -> false
    end;
deep_eq_set_values(_, _, _, _) -> false.

take_matching_val(_V, [], _Seen, _SkipProto, _Acc) -> not_found;
take_matching_val(V1, [V2 | T], Seen, SkipProto, Acc) ->
    case deep_eq(V1, V2, Seen, SkipProto) of
        true -> {ok, lists:reverse(Acc, T)};
        false -> take_matching_val(V1, T, Seen, SkipProto, [V2 | Acc])
    end.

%%====================================================================
%% TextEncoder & TextDecoder
%%====================================================================

text_encoder_ctor() ->
    case ?H:pt_get(ctor_text_encoder) of
        undefined ->
            Cls = ?H:ctor(<<"TextEncoder">>, fun(This, _Args) ->
                ?H:set(This, <<"encoding">>, <<"utf-8">>),
                This
            end, undefined),
            ?H:method(Cls, <<"encode">>, fun(_This, Args) ->
                Str = case ?H:arg(Args, 0) of
                    undefined -> <<>>;
                    B when is_binary(B) -> B;
                    V -> ?H:to_bin(V)
                end,
                sunbeam_builtins:typed_array_new(uint8, Str)
            end),
            ?H:method(Cls, <<"encodeInto">>, fun(_This, Args) ->
                Src = case ?H:arg(Args, 0) of
                    undefined -> <<>>;
                    B when is_binary(B) -> B;
                    V -> ?H:to_bin(V)
                end,
                Dest = ?H:arg(Args, 1),
                DestLen = ?H:to_int(?H:get(Dest, <<"length">>, 0), 0),
                {Read, Written, OutBytes} = encode_into_fast(Src, DestLen),
                write_bytes_to_dest(Dest, OutBytes),
                ?H:new_obj([{<<"read">>, Read}, {<<"written">>, Written}])
            end),
            ?H:pt_put(ctor_text_encoder, Cls),
            Cls;
        Cached ->
            Cached
    end.

encode_into_fast(<<>>, _Limit) ->
    {0, 0, <<>>};
encode_into_fast(_Src, Limit) when Limit =< 0 ->
    {0, 0, <<>>};
encode_into_fast(Src, Limit) ->
    case sunbeam_nif:is_loaded() andalso sunbeam_nif:is_ascii(Src) of
        true ->
            Len = byte_size(Src),
            if
                Len =< Limit -> {Len, Len, Src};
                true -> {Limit, Limit, binary:part(Src, 0, Limit)}
            end;
        false ->
            encode_into_chars(Src, Limit, 0, 0, [])
    end.

encode_into_chars(<<>>, _Limit, Read, Written, Acc) ->
    {Read, Written, iolist_to_binary(lists:reverse(Acc))};
encode_into_chars(Bin, Limit, Read, Written, Acc) ->
    case Bin of
        <<CP/utf8, Rest/binary>> ->
            Encoded = <<CP/utf8>>,
            Size = byte_size(Encoded),
            if
                Written + Size > Limit ->
                    {Read, Written, iolist_to_binary(lists:reverse(Acc))};
                true ->
                    Utf16Units = if CP > 16#FFFF -> 2; true -> 1 end,
                    encode_into_chars(Rest, Limit, Read + Utf16Units, Written + Size, [Encoded | Acc])
            end;
        <<_, Rest/binary>> ->
            Repl = <<16#EF, 16#BF, 16#BD>>,
            if
                Written + 3 > Limit ->
                    {Read, Written, iolist_to_binary(lists:reverse(Acc))};
                true ->
                    encode_into_chars(Rest, Limit, Read + 1, Written + 3, [Repl | Acc])
            end
    end.

write_bytes_to_dest(_Dest, <<>>) ->
    ok;
write_bytes_to_dest({ts_typed_arr, Ref} = Dest, OutBytes) ->
    W = byte_size(OutBytes),
    case sunbeam_js:get_heap(Ref) of
        #{kind := uint8, buf_ref := BRef, byte_offset := Off, length := Len} when W =< Len ->
            case sunbeam_js:get_heap(BRef) of
                #{mutbuf := Res} ->
                    _ = sunbeam_nif:mutbuf_write_bytes(Res, Off, OutBytes),
                    ok;
                #{bin := Bin} = BEntry ->
                    <<Pre:Off/binary, _:W/binary, Post/binary>> = Bin,
                    sunbeam_js:put_heap(BRef, BEntry#{bin => <<Pre/binary, OutBytes/binary, Post/binary>>}),
                    ok
            end;
        _ ->
            write_bytes_to_dest_slow(Dest, OutBytes, 0)
    end;
write_bytes_to_dest(Dest, OutBytes) ->
    write_bytes_to_dest_slow(Dest, OutBytes, 0).

write_bytes_to_dest_slow(_Dest, <<>>, _Idx) -> ok;
write_bytes_to_dest_slow(Dest, <<B:8, Rest/binary>>, Idx) ->
    ?H:set(Dest, Idx, B),
    write_bytes_to_dest_slow(Dest, Rest, Idx + 1).

text_decoder_ctor() ->
    case ?H:pt_get(ctor_text_decoder) of
        undefined ->
            Cls = ?H:ctor(<<"TextDecoder">>, fun(This, Args) ->
                Label = case ?H:arg(Args, 0) of
                    undefined -> <<"utf-8">>;
                    L -> normalize_td_encoding(?H:to_bin(L))
                end,
                Opts = ?H:arg(Args, 1),
                Fatal = case ?H:is_nullish(Opts) of
                    true -> false;
                    false -> ?H:to_bool(?H:get(Opts, <<"fatal">>, false))
                end,
                IgnoreBOM = case ?H:is_nullish(Opts) of
                    true -> false;
                    false -> ?H:to_bool(?H:get(Opts, <<"ignoreBOM">>, false))
                end,
                ?H:set(This, <<"encoding">>, Label),
                ?H:set(This, <<"fatal">>, Fatal),
                ?H:set(This, <<"ignoreBOM">>, IgnoreBOM),
                ?H:obj_state_put(td_state, This, {Label, Fatal, IgnoreBOM, <<>>}),
                This
            end, undefined),
            ?H:method(Cls, <<"decode">>, fun(This, Args) ->
                Input = ?H:arg(Args, 0),
                Opts = ?H:arg(Args, 1),
                Stream = case ?H:is_nullish(Opts) of
                    true -> false;
                    false -> ?H:to_bool(?H:get(Opts, <<"stream">>, false))
                end,
                {Enc, Fatal, IgnoreBOM, Prev} = ?H:obj_state_get(td_state, This, {<<"utf-8">>, false, false, <<>>}),
                NewBytes = case Input of
                    undefined -> <<>>;
                    null -> <<>>;
                    {ts_typed_arr, _} -> sunbeam_builtins:buf_bytes(Input);
                    {ts_buf, _} -> sunbeam_builtins:buf_bytes(Input);
                    _ -> ?H:to_bytes(Input)
                end,
                Combined = case Prev of
                    <<>> -> NewBytes;
                    _ -> <<Prev/binary, NewBytes/binary>>
                end,
                decode_td_bytes(Combined, Enc, Fatal, IgnoreBOM, Stream, This, Prev =/= <<>>)
            end),
            ?H:pt_put(ctor_text_decoder, Cls),
            Cls;
        Cached ->
            Cached
    end.

normalize_td_encoding(Label) ->
    Lower = string:trim(string:lowercase(Label)),
    case Lower of
        <<"utf-8">> -> <<"utf-8">>;
        <<"utf8">> -> <<"utf-8">>;
        <<"unicode-1-1-utf-8">> -> <<"utf-8">>;
        <<"latin1">> -> <<"windows-1252">>;
        <<"iso-8859-1">> -> <<"windows-1252">>;
        <<"ascii">> -> <<"windows-1252">>;
        <<"us-ascii">> -> <<"windows-1252">>;
        <<"windows-1252">> -> <<"windows-1252">>;
        <<"utf-16le">> -> <<"utf-16le">>;
        <<"utf-16">> -> <<"utf-16le">>;
        <<"utf-16be">> -> <<"utf-16be">>;
        _ ->
            ?H:throw_range_error(<<"The \"", Label/binary, "\" encoding is not supported">>)
    end.

clear_td_pending(_This, _Enc, _Fatal, _IgnoreBOM, false) -> ok;
clear_td_pending(This, Enc, Fatal, IgnoreBOM, true) ->
    ?H:obj_state_put(td_state, This, {Enc, Fatal, IgnoreBOM, <<>>}).

decode_td_bytes(Bin, <<"utf-8">>, false, IgnoreBOM, false, This, HadPrev) ->
    Bin1 = case IgnoreBOM of
        false ->
            case Bin of
                <<16#EF, 16#BB, 16#BF, StripRest/binary>> -> StripRest;
                _ -> Bin
            end;
        true -> Bin
    end,
    clear_td_pending(This, <<"utf-8">>, false, IgnoreBOM, HadPrev),
    case ?H:nif_loaded() of
        true ->
            sunbeam_nif:utf8_valid_replace(Bin1);
        false ->
            case unicode:characters_to_binary(Bin1, utf8, utf8) of
                Valid when is_binary(Valid) -> Valid;
                _ -> ?H:decode_bytes(Bin1, <<"utf8">>)
            end
    end;
decode_td_bytes(Bin, <<"utf-8">>, Fatal, IgnoreBOM, Stream, This, HadPrev) ->
    Bin1 = case IgnoreBOM of
        false ->
            case Bin of
                <<16#EF, 16#BB, 16#BF, StripRest/binary>> -> StripRest;
                _ -> Bin
            end;
        true -> Bin
    end,
    case unicode:characters_to_binary(Bin1, utf8, utf8) of
        Valid when is_binary(Valid) ->
            clear_td_pending(This, <<"utf-8">>, Fatal, IgnoreBOM, HadPrev),
            Valid;
        {incomplete, Good, IncRest} when Stream =:= true ->
            ?H:obj_state_put(td_state, This, {<<"utf-8">>, Fatal, IgnoreBOM, IncRest}),
            Good;
        {incomplete, _Good, _Rest} when Fatal =:= true ->
            clear_td_pending(This, <<"utf-8">>, Fatal, IgnoreBOM, HadPrev),
            ?H:throw_type_error(<<"The encoded data was not valid for encoding utf-8">>);
        {error, _Good, _Rest} when Fatal =:= true ->
            clear_td_pending(This, <<"utf-8">>, Fatal, IgnoreBOM, HadPrev),
            ?H:throw_type_error(<<"The encoded data was not valid for encoding utf-8">>);
        _ ->
            clear_td_pending(This, <<"utf-8">>, Fatal, IgnoreBOM, HadPrev),
            ?H:decode_bytes(Bin1, <<"utf8">>)
    end;
decode_td_bytes(Bin, <<"windows-1252">>, Fatal, IgnoreBOM, _Stream, This, HadPrev) ->
    clear_td_pending(This, <<"windows-1252">>, Fatal, IgnoreBOM, HadPrev),
    ?H:decode_bytes(Bin, <<"latin1">>);
decode_td_bytes(Bin, <<"utf-16le">>, Fatal, IgnoreBOM, _Stream, This, HadPrev) ->
    clear_td_pending(This, <<"utf-16le">>, Fatal, IgnoreBOM, HadPrev),
    Bin1 = case IgnoreBOM of
        false ->
            case Bin of
                <<16#FF, 16#FE, Rest/binary>> -> Rest;
                _ -> Bin
            end;
        true -> Bin
    end,
    ?H:decode_bytes(Bin1, <<"utf16le">>);
decode_td_bytes(Bin, <<"utf-16be">>, Fatal, IgnoreBOM, _Stream, This, HadPrev) ->
    clear_td_pending(This, <<"utf-16be">>, Fatal, IgnoreBOM, HadPrev),
    Bin1 = case IgnoreBOM of
        false ->
            case Bin of
                <<16#FE, 16#FF, Rest/binary>> -> Rest;
                _ -> Bin
            end;
        true -> Bin
    end,
    EvenLen = (byte_size(Bin1) div 2) * 2,
    <<Even:EvenLen/binary, _/binary>> = Bin1,
    case unicode:characters_to_binary(Even, {utf16, big}, utf8) of
        Res when is_binary(Res) -> Res;
        _ -> <<>>
    end.

%%====================================================================
%% util.parseArgs
%%====================================================================

util_parse_args(_This, Args) ->
    Config = ?H:arg(Args, 0, ?H:new_obj()),
    RawArgs = case ?H:get(Config, <<"args">>) of
        undefined ->
            %% Default to process.argv.slice(2)
            Proc = sunbeam_rt:get_global(<<"process">>),
            case ?H:is_nullish(Proc) of
                true -> [];
                false ->
                    Argv = ?H:arr_to_list(?H:get(Proc, <<"argv">>)),
                    case length(Argv) > 2 of
                        true -> lists:nthtail(2, Argv);
                        false -> []
                    end
            end;
        A ->
            [?H:to_bin(X) || X <- ?H:arr_to_list(A)]
    end,
    Strict = case ?H:get(Config, <<"strict">>) of
        false -> false;
        _ -> true
    end,
    AllowPos = case ?H:get(Config, <<"allowPositionals">>) of
        undefined -> not Strict;
        V -> ?H:to_bool(V)
    end,
    AllowNeg = ?H:to_bool(?H:get(Config, <<"allowNegative">>, false)),
    ReturnTokens = ?H:to_bool(?H:get(Config, <<"tokens">>, false)),
    OptDefs = parse_opt_defs(?H:get(Config, <<"options">>)),
    {ValuesMap, Positionals, Tokens} = parse_args_loop(
        RawArgs, OptDefs, Strict, AllowPos, AllowNeg, #{}, [], [], 0
    ),
    %% Apply defaults
    FinalValues = maps:fold(fun(Name, Def, Acc) ->
        case maps:is_key(Name, Acc) of
            true -> Acc;
            false ->
                case maps:get(default, Def, undefined) of
                    undefined -> Acc;
                    DefaultVal -> Acc#{Name => DefaultVal}
                end
        end
    end, ValuesMap, maps:get(by_long, OptDefs)),
    ValuesObj = ?H:new_obj(maps:to_list(FinalValues)),
    PosArr = ?H:list_to_arr(lists:reverse(Positionals)),
    Res = ?H:new_obj([
        {<<"values">>, ValuesObj},
        {<<"positionals">>, PosArr}
    ]),
    case ReturnTokens of
        true -> ?H:set(Res, <<"tokens">>, ?H:list_to_arr(lists:reverse(Tokens)));
        false -> ok
    end,
    Res.

parse_opt_defs(Obj) ->
    case ?H:is_nullish(Obj) of
        true -> #{by_long => #{}, by_short => #{}};
        false ->
            Keys = ?H:obj_keys(Obj),
            lists:foldl(fun(LongName, #{by_long := BL, by_short := BS} = Acc) ->
                Spec = ?H:get(Obj, LongName),
                Type = ?H:to_bin(?H:get(Spec, <<"type">>, <<"boolean">>)),
                Short = case ?H:get(Spec, <<"short">>) of
                    S when is_binary(S), byte_size(S) =:= 1 -> S;
                    _ -> undefined
                end,
                Multiple = ?H:to_bool(?H:get(Spec, <<"multiple">>, false)),
                Default = ?H:get(Spec, <<"default">>),
                Def = #{
                    name => LongName,
                    type => Type,
                    short => Short,
                    multiple => Multiple,
                    default => Default
                },
                BS2 = case Short of
                    undefined -> BS;
                    Sh -> BS#{Sh => LongName}
                end,
                Acc#{by_long => BL#{LongName => Def}, by_short => BS2}
            end, #{by_long => #{}, by_short => #{}}, Keys)
    end.

parse_args_loop([], _Defs, _Strict, _AllowPos, _AllowNeg, Vals, Pos, Toks, _Idx) ->
    {Vals, Pos, Toks};
parse_args_loop([<<"--">> | Rest], _Defs, _Strict, AllowPos, _AllowNeg, Vals, Pos, Toks, Idx) ->
    case AllowPos orelse Rest =:= [] of
        false -> ?H:throw_type_error(<<"Unexpected positional argument">>);
        true ->
            {NewPos, NewToks} = lists:foldl(fun(Arg, {PAcc, TAcc}) ->
                T = ?H:new_obj([{<<"kind">>, <<"positional">>}, {<<"value">>, Arg}]),
                {[Arg | PAcc], [T | TAcc]}
            end, {Pos, [?H:new_obj([{<<"kind">>, <<"option-terminator">>}, {<<"index">>, Idx}]) | Toks]}, Rest),
            {Vals, NewPos, NewToks}
    end;
parse_args_loop([<<"--", LongPart/binary>> | Rest], Defs, Strict, AllowPos, AllowNeg, Vals, Pos, Toks, Idx) ->
    {RawName, InlineVal} = case binary:split(LongPart, <<"=">>) of
        [N, V] -> {N, {inline, V}};
        [N] -> {N, none}
    end,
    {Name, IsNegated} = case {AllowNeg, RawName} of
        {true, <<"no-", Actual/binary>>} -> {Actual, true};
        _ -> {RawName, false}
    end,
    ByLong = maps:get(by_long, Defs),
    case maps:find(Name, ByLong) of
        {ok, #{type := <<"string">>, multiple := Mult}} ->
            {Val, Rest2, Idx2} = case InlineVal of
                {inline, V1} -> {V1, Rest, Idx + 1};
                none ->
                    case Rest of
                        [Next | Tail] -> {Next, Tail, Idx + 2};
                        [] -> ?H:throw_type_error(<<"Option '--", Name/binary, "' argument missing">>)
                    end
            end,
            Vals2 = store_opt_val(Vals, Name, Val, Mult),
            Tok = ?H:new_obj([{<<"kind">>, <<"option">>}, {<<"name">>, Name}, {<<"value">>, Val}]),
            parse_args_loop(Rest2, Defs, Strict, AllowPos, AllowNeg, Vals2, Pos, [Tok | Toks], Idx2);
        {ok, #{type := <<"boolean">>, multiple := Mult}} ->
            case InlineVal of
                {inline, _} when Strict ->
                    ?H:throw_type_error(<<"Option '--", Name/binary, "' does not take an argument">>);
                _ -> ok
            end,
            BoolVal = not IsNegated,
            Vals2 = store_opt_val(Vals, Name, BoolVal, Mult),
            Tok = ?H:new_obj([{<<"kind">>, <<"option">>}, {<<"name">>, Name}, {<<"value">>, BoolVal}]),
            parse_args_loop(Rest, Defs, Strict, AllowPos, AllowNeg, Vals2, Pos, [Tok | Toks], Idx + 1);
        error when Strict ->
            ?H:throw_type_error(<<"Unknown option '--", RawName/binary, "'">>);
        error ->
            Val = case InlineVal of {inline, V1} -> V1; none -> not IsNegated end,
            Vals2 = Vals#{Name => Val},
            Tok = ?H:new_obj([{<<"kind">>, <<"option">>}, {<<"name">>, Name}, {<<"value">>, Val}]),
            parse_args_loop(Rest, Defs, Strict, AllowPos, AllowNeg, Vals2, Pos, [Tok | Toks], Idx + 1)
    end;
parse_args_loop([<<"-", ShortPart/binary>> = Arg | Rest], Defs, Strict, AllowPos, AllowNeg, Vals, Pos, Toks, Idx) when byte_size(ShortPart) >= 1 ->
    {Vals2, Rest2, Toks2, Idx2} = parse_short_cluster(ShortPart, Rest, Defs, Strict, Vals, Toks, Idx, Arg),
    parse_args_loop(Rest2, Defs, Strict, AllowPos, AllowNeg, Vals2, Pos, Toks2, Idx2);
parse_args_loop([Arg | Rest], Defs, Strict, AllowPos, AllowNeg, Vals, Pos, Toks, Idx) ->
    case AllowPos of
        false ->
            ?H:throw_type_error(<<"Unexpected argument '", Arg/binary, "'">>);
        true ->
            Tok = ?H:new_obj([{<<"kind">>, <<"positional">>}, {<<"index">>, Idx}, {<<"value">>, Arg}]),
            parse_args_loop(Rest, Defs, Strict, AllowPos, AllowNeg, Vals, [Arg | Pos], [Tok | Toks], Idx + 1)
    end.

parse_short_cluster(<<>>, Rest, _Defs, _Strict, Vals, Toks, Idx, _Orig) ->
    {Vals, Rest, Toks, Idx + 1};
parse_short_cluster(<<C:8, More/binary>>, Rest, Defs, Strict, Vals, Toks, Idx, Orig) ->
    Short = <<C:8>>,
    ByShort = maps:get(by_short, Defs),
    ByLong = maps:get(by_long, Defs),
    case maps:find(Short, ByShort) of
        {ok, LongName} ->
            #{type := Type, multiple := Mult} = maps:get(LongName, ByLong),
            case Type of
                <<"string">> ->
                    {Val, Rest2, Idx2} = case More of
                        <<>> ->
                            case Rest of
                                [Next | Tail] -> {Next, Tail, Idx + 2};
                                [] -> ?H:throw_type_error(<<"Option '-", Short/binary, "' argument missing">>)
                            end;
                        _ ->
                            {More, Rest, Idx + 1}
                    end,
                    Vals2 = store_opt_val(Vals, LongName, Val, Mult),
                    Tok = ?H:new_obj([{<<"kind">>, <<"option">>}, {<<"name">>, LongName}, {<<"value">>, Val}]),
                    {Vals2, Rest2, [Tok | Toks], Idx2};
                _ ->
                    Vals2 = store_opt_val(Vals, LongName, true, Mult),
                    Tok = ?H:new_obj([{<<"kind">>, <<"option">>}, {<<"name">>, LongName}, {<<"value">>, true}]),
                    parse_short_cluster(More, Rest, Defs, Strict, Vals2, [Tok | Toks], Idx, Orig)
            end;
        error when Strict ->
            ?H:throw_type_error(<<"Unknown option '-", Short/binary, "'">>);
        error ->
            Vals2 = Vals#{Short => true},
            Tok = ?H:new_obj([{<<"kind">>, <<"option">>}, {<<"name">>, Short}, {<<"value">>, true}]),
            parse_short_cluster(More, Rest, Defs, Strict, Vals2, [Tok | Toks], Idx, Orig)
    end.

store_opt_val(Vals, Name, Val, false) ->
    Vals#{Name => Val};
store_opt_val(Vals, Name, Val, true) ->
    Prev = case maps:get(Name, Vals, undefined) of
        undefined -> [];
        Arr -> ?H:arr_to_list(Arr)
    end,
    Vals#{Name => ?H:list_to_arr(Prev ++ [Val])}.

%%====================================================================
%% stripVTControlCharacters & styleText & toUSVString
%%====================================================================

util_strip_vt(_This, Args) ->
    Str = ?H:arg(Args, 0),
    case is_binary(Str) of
        false -> ?H:throw_type_error(<<"The \"str\" argument must be of type string">>);
        true ->
            case ?H:nif_loaded() of
                true -> sunbeam_nif:strip_vt(Str);
                false -> strip_ansi(Str, <<>>)
            end
    end.

strip_ansi(<<>>, Acc) -> Acc;
%% CSI sequence: ESC [ ... final byte 0x40..0x7E
strip_ansi(<<27, $[, Rest/binary>>, Acc) ->
    strip_ansi(skip_csi(Rest), Acc);
%% OSC sequence: ESC ] ... BEL or ESC \
strip_ansi(<<27, $], Rest/binary>>, Acc) ->
    strip_ansi(skip_osc(Rest), Acc);
%% 2-byte ESC sequence
strip_ansi(<<27, _, Rest/binary>>, Acc) ->
    strip_ansi(Rest, Acc);
strip_ansi(<<C, Rest/binary>>, Acc) ->
    strip_ansi(Rest, <<Acc/binary, C>>).

skip_csi(<<>>) -> <<>>;
skip_csi(<<C, Rest/binary>>) when C >= 16#40, C =< 16#7E -> Rest;
skip_csi(<<_, Rest/binary>>) -> skip_csi(Rest).

skip_osc(<<>>) -> <<>>;
skip_osc(<<7, Rest/binary>>) -> Rest;
skip_osc(<<27, $\\, Rest/binary>>) -> Rest;
skip_osc(<<_, Rest/binary>>) -> skip_osc(Rest).

util_style_text(_This, Args) ->
    Format = ?H:arg(Args, 0),
    Text = ?H:to_bin(?H:arg(Args, 1, <<>>)),
    Formats = case is_js_array(Format) of
        true -> [?H:to_bin(F) || F <- ?H:arr_to_list(Format)];
        false -> [?H:to_bin(Format)]
    end,
    lists:foldl(fun(F, Acc) ->
        case ansi_style_codes(F) of
            {Open, Close} -> <<27, $[, Open/binary, $m, Acc/binary, 27, $[, Close/binary, $m>>;
            undefined -> ?H:throw_type_error(<<"Unknown style format: ", F/binary>>)
        end
    end, Text, Formats).

ansi_style_codes(<<"reset">>) -> {<<"0">>, <<"0">>};
ansi_style_codes(<<"bold">>) -> {<<"1">>, <<"22">>};
ansi_style_codes(<<"dim">>) -> {<<"2">>, <<"22">>};
ansi_style_codes(<<"italic">>) -> {<<"3">>, <<"23">>};
ansi_style_codes(<<"underline">>) -> {<<"4">>, <<"24">>};
ansi_style_codes(<<"blink">>) -> {<<"5">>, <<"25">>};
ansi_style_codes(<<"inverse">>) -> {<<"7">>, <<"27">>};
ansi_style_codes(<<"hidden">>) -> {<<"8">>, <<"28">>};
ansi_style_codes(<<"strikethrough">>) -> {<<"9">>, <<"29">>};
ansi_style_codes(<<"doubleunderline">>) -> {<<"21">>, <<"24">>};
ansi_style_codes(<<"framed">>) -> {<<"51">>, <<"54">>};
ansi_style_codes(<<"overlined">>) -> {<<"53">>, <<"55">>};
ansi_style_codes(<<"black">>) -> {<<"30">>, <<"39">>};
ansi_style_codes(<<"red">>) -> {<<"31">>, <<"39">>};
ansi_style_codes(<<"green">>) -> {<<"32">>, <<"39">>};
ansi_style_codes(<<"yellow">>) -> {<<"33">>, <<"39">>};
ansi_style_codes(<<"blue">>) -> {<<"34">>, <<"39">>};
ansi_style_codes(<<"magenta">>) -> {<<"35">>, <<"39">>};
ansi_style_codes(<<"cyan">>) -> {<<"36">>, <<"39">>};
ansi_style_codes(<<"white">>) -> {<<"37">>, <<"39">>};
ansi_style_codes(<<"gray">>) -> {<<"90">>, <<"39">>};
ansi_style_codes(<<"grey">>) -> {<<"90">>, <<"39">>};
ansi_style_codes(<<"redBright">>) -> {<<"91">>, <<"39">>};
ansi_style_codes(<<"greenBright">>) -> {<<"92">>, <<"39">>};
ansi_style_codes(<<"yellowBright">>) -> {<<"93">>, <<"39">>};
ansi_style_codes(<<"blueBright">>) -> {<<"94">>, <<"39">>};
ansi_style_codes(<<"magentaBright">>) -> {<<"95">>, <<"39">>};
ansi_style_codes(<<"cyanBright">>) -> {<<"96">>, <<"39">>};
ansi_style_codes(<<"whiteBright">>) -> {<<"97">>, <<"39">>};
ansi_style_codes(<<"bgBlack">>) -> {<<"40">>, <<"49">>};
ansi_style_codes(<<"bgRed">>) -> {<<"41">>, <<"49">>};
ansi_style_codes(<<"bgGreen">>) -> {<<"42">>, <<"49">>};
ansi_style_codes(<<"bgYellow">>) -> {<<"43">>, <<"49">>};
ansi_style_codes(<<"bgBlue">>) -> {<<"44">>, <<"49">>};
ansi_style_codes(<<"bgMagenta">>) -> {<<"45">>, <<"49">>};
ansi_style_codes(<<"bgCyan">>) -> {<<"46">>, <<"49">>};
ansi_style_codes(<<"bgWhite">>) -> {<<"47">>, <<"49">>};
ansi_style_codes(<<"bgGray">>) -> {<<"100">>, <<"49">>};
ansi_style_codes(<<"bgGrey">>) -> {<<"100">>, <<"49">>};
ansi_style_codes(<<"bgRedBright">>) -> {<<"101">>, <<"49">>};
ansi_style_codes(<<"bgGreenBright">>) -> {<<"102">>, <<"49">>};
ansi_style_codes(<<"bgYellowBright">>) -> {<<"103">>, <<"49">>};
ansi_style_codes(<<"bgBlueBright">>) -> {<<"104">>, <<"49">>};
ansi_style_codes(<<"bgMagentaBright">>) -> {<<"105">>, <<"49">>};
ansi_style_codes(<<"bgCyanBright">>) -> {<<"106">>, <<"49">>};
ansi_style_codes(<<"bgWhiteBright">>) -> {<<"107">>, <<"49">>};
ansi_style_codes(_) -> undefined.

util_to_usv_string(_This, Args) ->
    Bin = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    ?H:decode_bytes(Bin, <<"utf8">>).

util_get_sys_err_name(_This, Args) ->
    Code = ?H:to_int(?H:arg(Args, 0), 0),
    case Code of
        -2 -> <<"ENOENT">>;
        -13 -> <<"EACCES">>;
        -17 -> <<"EEXIST">>;
        -21 -> <<"EISDIR">>;
        -22 -> <<"EINVAL">>;
        -110 -> <<"ETIMEDOUT">>;
        -111 -> <<"ECONNREFUSED">>;
        _ -> <<"UNKNOWN">>
    end.

%%====================================================================
%% util.types Helpers
%%====================================================================

type_is_date({ts_date, _}) -> true;
type_is_date(_) -> false.

type_is_regexp({ts_regexp, _}) -> true;
type_is_regexp(_) -> false.

type_is_promise({ts_promise, _}) -> true;
type_is_promise(_) -> false.

type_is_map({ts_map, _} = M) -> not type_is_weak_map(M);
type_is_map(_) -> false.

type_is_weak_map({ts_map, _} = M) ->
    get_ctor_name(M) =:= <<"WeakMap">> orelse
        ?H:get(M, ?TO_STRING_TAG) =:= <<"WeakMap">>;
type_is_weak_map(_) -> false.

type_is_set({ts_set, _} = S) -> not type_is_weak_set(S);
type_is_set(_) -> false.

type_is_weak_set({ts_set, _} = S) ->
    get_ctor_name(S) =:= <<"WeakSet">> orelse
        ?H:get(S, ?TO_STRING_TAG) =:= <<"WeakSet">>;
type_is_weak_set(_) -> false.

type_is_uint8_array(Val) ->
    case ?H:is_buffer(Val) of
        true -> true;
        false -> type_is_named_typed_array(Val, <<"Uint8Array">>)
    end.

type_is_named_typed_array({ts_typed_arr, _} = V, Name) ->
    get_ctor_name(V) =:= Name orelse ?H:get(V, ?TO_STRING_TAG) =:= Name;
type_is_named_typed_array(_, _) -> false.

type_is_typed_array({ts_typed_arr, _}) -> true;
type_is_typed_array(Val) -> ?H:is_buffer(Val).

type_is_array_buffer({ts_buf, _} = V) ->
    (not ?H:is_buffer(V)) andalso
    (not type_is_data_view(V)) andalso
    (not type_is_shared_array_buffer(V));
type_is_array_buffer(_) -> false.

type_is_shared_array_buffer({ts_buf, _} = V) ->
    get_ctor_name(V) =:= <<"SharedArrayBuffer">> orelse
        ?H:get(V, ?TO_STRING_TAG) =:= <<"SharedArrayBuffer">>;
type_is_shared_array_buffer(_) -> false.

type_is_any_array_buffer(V) ->
    type_is_array_buffer(V) orelse type_is_shared_array_buffer(V).

type_is_data_view({ts_buf, _} = V) ->
    get_ctor_name(V) =:= <<"DataView">> orelse
        ?H:get(V, ?TO_STRING_TAG) =:= <<"DataView">>;
type_is_data_view({ts_obj, _} = V) ->
    get_ctor_name(V) =:= <<"DataView">> orelse
        ?H:get(V, ?TO_STRING_TAG) =:= <<"DataView">>;
type_is_data_view(_) -> false.

type_is_array_buffer_view(V) ->
    type_is_typed_array(V) orelse type_is_data_view(V).

type_is_native_error({ts_err, _}) -> true;
type_is_native_error(_) -> false.

type_is_async_fn({ts_fn, Ref} = F) ->
    Kind = case sunbeam_js:get_heap(Ref) of
        #{kind := K} -> K;
        _ -> undefined
    end,
    Kind =:= async orelse Kind =:= async_generator orelse
        ?H:get(F, ?TO_STRING_TAG) =:= <<"AsyncFunction">> orelse
        get_ctor_name(F) =:= <<"AsyncFunction">>;
type_is_async_fn(_) -> false.

type_is_generator_fn({ts_fn, Ref} = F) ->
    Kind = case sunbeam_js:get_heap(Ref) of
        #{kind := K} -> K;
        _ -> undefined
    end,
    Tag = ?H:get(F, ?TO_STRING_TAG),
    Name = get_ctor_name(F),
    Kind =:= generator orelse Kind =:= async_generator orelse
        Tag =:= <<"GeneratorFunction">> orelse Tag =:= <<"AsyncGeneratorFunction">> orelse
        Name =:= <<"GeneratorFunction">> orelse Name =:= <<"AsyncGeneratorFunction">>;
type_is_generator_fn(_) -> false.

type_is_generator_obj({ts_gen, _}) -> true;
type_is_generator_obj(_) -> false.

type_is_proxy({ts_proxy, _}) -> true;
type_is_proxy(_) -> false.

type_is_boxed_type({ts_obj, _} = O, Name) ->
    case get_boxed_prim(O) of
        {ok, Prim} ->
            case Name of
                <<"Number">> -> is_js_number(Prim);
                <<"String">> -> is_binary(Prim);
                <<"Boolean">> -> is_boolean(Prim);
                <<"BigInt">> -> is_tuple(Prim) andalso element(1, Prim) =:= ts_bigint;
                <<"Symbol">> -> is_js_symbol(Prim);
                _ -> false
            end;
        none ->
            false
    end;
type_is_boxed_type(_, _) -> false.

type_is_boxed_primitive(V) ->
    get_boxed_prim(V) =/= none.

%%====================================================================
%% Internal Helpers
%%====================================================================

is_js_array({ts_arr, _}) -> true;
is_js_array(_) -> false.

is_js_number(N) when is_integer(N); is_float(N) -> true;
is_js_number({ts_num, _}) -> true;
is_js_number(_) -> false.

is_js_symbol({ts_sym, _, _}) -> true;
is_js_symbol(_) -> false.

is_js_object({ts_obj, _}) -> true;
is_js_object({ts_arr, _}) -> true;
is_js_object({ts_date, _}) -> true;
is_js_object({ts_regexp, _}) -> true;
is_js_object({ts_map, _}) -> true;
is_js_object({ts_set, _}) -> true;
is_js_object({ts_buf, _}) -> true;
is_js_object({ts_typed_arr, _}) -> true;
is_js_object({ts_err, _}) -> true;
is_js_object({ts_promise, _}) -> true;
is_js_object({ts_proxy, _}) -> true;
is_js_object(_) -> false.

is_js_primitive(V) ->
    (not is_js_object(V)) andalso (not ?H:is_callable(V)).

get_ctor_name(Val) ->
    case ?H:get(Val, <<"constructor">>) of
        undefined -> undefined;
        null -> undefined;
        Ctor ->
            case ?H:get(Ctor, <<"name">>) of
                N when is_binary(N), byte_size(N) > 0 -> N;
                _ -> undefined
            end
    end.

collect_map_entries(MapObj) ->
    try
        Iter = sunbeam_js:get_iterator(MapObj),
        collect_pairs(Iter, [])
    catch
        _:_ -> []
    end.

collect_pairs(Iter, Acc) ->
    case sunbeam_js:iter_next(Iter) of
        {more, Pair} ->
            K = ?H:get(Pair, 0),
            V = ?H:get(Pair, 1),
            collect_pairs(Iter, [{K, V} | Acc]);
        done ->
            lists:reverse(Acc)
    end.

collect_set_values(SetObj) ->
    try
        Iter = sunbeam_js:get_iterator(SetObj),
        collect_vals(Iter, [])
    catch
        _:_ -> []
    end.

collect_vals(Iter, Acc) ->
    case sunbeam_js:iter_next(Iter) of
        {more, V} -> collect_vals(Iter, [V | Acc]);
        done -> lists:reverse(Acc)
    end.

%%====================================================================
%% util.getCallSites(frameCount?, options?)
%%====================================================================

util_get_call_sites(_This, Args) ->
    FrameCount = case ?H:arg(Args, 0) of
        N when is_integer(N), N >= 1 -> min(N, 200);
        F when is_float(F), F >= 1 -> min(trunc(F), 200);
        _ -> 10
    end,
    {current_stacktrace, RawStack} = erlang:process_info(self(), current_stacktrace),
    UserFrames = lists:filtermap(fun(Frame) ->
        case Frame of
            {Mod, Fun, _ArityOrArgs, Loc} when is_atom(Mod) ->
                ModBin = atom_to_binary(Mod, utf8),
                case is_internal_runtime_mod(ModBin) of
                    true -> false;
                    false ->
                        FileStr = proplists:get_value(file, Loc, ""),
                        Line = proplists:get_value(line, Loc, 1),
                        ScriptBin = case FileStr of
                            "" -> ModBin;
                            S when is_list(S) -> unicode:characters_to_binary(S, utf8);
                            B when is_binary(B) -> B;
                            _ -> ModBin
                        end,
                        FnName = format_callsite_fn(Fun),
                        {true, make_callsite_obj(FnName, ScriptBin, Line)}
                end;
            _ ->
                false
        end
    end, RawStack),
    Padded = case UserFrames of
        [] ->
            [make_callsite_obj(<<>>, <<"anonymous">>, 1),
             make_callsite_obj(<<>>, <<"anonymous">>, 1)];
        [Single] ->
            [Single, make_callsite_obj(<<>>, <<"anonymous">>, 1)];
        Many ->
            Many
    end,
    ?H:list_to_arr(lists:sublist(Padded, FrameCount)).

is_internal_runtime_mod(<<"sunbeam_rt">>) -> true;
is_internal_runtime_mod(<<"sunbeam_js">>) -> true;
is_internal_runtime_mod(<<"sunbeam_builtins">>) -> true;
is_internal_runtime_mod(<<"sunbeam_builtins_proto">>) -> true;
is_internal_runtime_mod(<<"sunbeam_event_loop">>) -> true;
is_internal_runtime_mod(<<"sunbeam_otp">>) -> true;
is_internal_runtime_mod(<<"sunbeam_node_", _/binary>>) -> true;
is_internal_runtime_mod(<<"erlang">>) -> true;
is_internal_runtime_mod(<<"erl_eval">>) -> true;
is_internal_runtime_mod(<<"init">>) -> true;
is_internal_runtime_mod(_) -> false.

format_callsite_fn('__sunbeam_init') -> <<>>;
format_callsite_fn('__sunbeam_main') -> <<>>;
format_callsite_fn(Fun) when is_atom(Fun) ->
    B = atom_to_binary(Fun, utf8),
    case B of
        <<"__fn_", _/binary>> -> <<>>;
        _ -> B
    end.

make_callsite_obj(FnName, ScriptName, Line) ->
    ?H:new_obj([
        {<<"functionName">>, FnName},
        {<<"scriptName">>, ScriptName},
        {<<"scriptId">>, <<"1">>},
        {<<"lineNumber">>, Line},
        {<<"columnNumber">>, 1}
    ]).
