%%%-------------------------------------------------------------------
%%% @doc Complete ES2024 built-in constructors, prototypes, and methods
%%% for Object, Function, Array, String, Number, Boolean, Symbol,
%%% BigInt, Math, Generator, and AsyncGenerator.
%%%-------------------------------------------------------------------
-module(sunbeam_builtins_proto).

-export([
    install_core_protos/1,
    install_math/1,
    install_generators/0,
    num_to_radix/2,
    %% Zero-list-alloc fast helpers called by sunbeam_rt:call_method0..3
    fast_arr_join/2,
    fast_arr_includes/2,
    fast_arr_index_of/2,
    fast_arr_slice/3,
    fast_lowercase/1,
    fast_trim/2,
    fast_char_code_at/2,
    fast_char_at/2,
    fast_str_slice/3,
    fast_str_index_of/3,
    fast_str_starts_with/2,
    fast_str_ends_with/2,
    fast_str_split/3
]).

%% Helper to define non-enumerable method on an object
def_fn(Obj, Key, Arity, Fun) ->
    Name = case Key of
        {ts_sym, _, Desc} when is_binary(Desc) -> <<"[", Desc/binary, "]">>;
        {ts_sym, _, _} -> <<>>;
        B when is_binary(B) -> B
    end,
    Fn = sunbeam_rt:make_native_fn(Fun, Name, Arity),
    sunbeam_js:define_property(Obj, Key, #{
        value => Fn, writable => true, enumerable => false, configurable => true
    }),
    ok.

def_const(Obj, Key, Val) ->
    sunbeam_js:define_property(Obj, Key, #{
        value => Val, writable => false, enumerable => false, configurable => false
    }),
    ok.

def_prop(Obj, Key, Val) ->
    sunbeam_js:define_property(Obj, Key, #{
        value => Val, writable => true, enumerable => false, configurable => true
    }),
    ok.

arg(Args, Idx) -> sunbeam_rt:arg_at(Args, Idx).
arg(Args, Idx, Default) ->
    case sunbeam_rt:arg_at(Args, Idx) of
        undefined -> Default;
        V -> V
    end.

%%====================================================================
%% Install Core Prototypes & Constructors
%%====================================================================

install_core_protos(GlobalObj) ->
    %% 1. Allocate base Object.prototype (proto = null) & Function.prototype
    ObjProto = sunbeam_js:new_object_with_proto(null),
    FnProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, object}, ObjProto),
    sunbeam_rt:put_state({proto, function}, FnProto),

    %% Also set GlobalObj's proto to Object.prototype
    sunbeam_js:set_proto(GlobalObj, ObjProto),

    %% Allocate other core prototypes inheriting from Object.prototype
    ArrProto = sunbeam_js:new_object_with_proto(ObjProto),
    StrProto = sunbeam_js:new_object_with_proto(ObjProto),
    NumProto = sunbeam_js:new_object_with_proto(ObjProto),
    BoolProto = sunbeam_js:new_object_with_proto(ObjProto),
    SymProto = sunbeam_js:new_object_with_proto(ObjProto),
    BigIntProto = sunbeam_js:new_object_with_proto(ObjProto),

    sunbeam_rt:put_state({proto, array}, ArrProto),
    sunbeam_rt:put_state({proto, string}, StrProto),
    sunbeam_rt:put_state({proto, number}, NumProto),
    sunbeam_rt:put_state({proto, boolean}, BoolProto),
    sunbeam_rt:put_state({proto, symbol}, SymProto),
    sunbeam_rt:put_state({proto, bigint}, BigIntProto),

    %% Install each constructor & prototype
    install_object(GlobalObj, ObjProto),
    install_function(GlobalObj, FnProto),
    install_array(GlobalObj, ArrProto),
    install_string(GlobalObj, StrProto),
    install_number(GlobalObj, NumProto),
    install_boolean(GlobalObj, BoolProto),
    install_symbol(GlobalObj, SymProto),
    install_bigint(GlobalObj, BigIntProto),
    install_generators(),
    install_math(GlobalObj),
    ok.

%%====================================================================
%% Object
%%====================================================================

install_object(GlobalObj, ObjProto) ->
    ObjCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        case arg(Args, 0) of
            undefined -> sunbeam_js:new_object();
            null -> sunbeam_js:new_object();
            V ->
                case sunbeam_js:is_object_like(V) of
                    true -> V;
                    false -> box_primitive(V)
                end
        end
    end, <<"Object">>, 1),
    def_const(ObjCtor, <<"prototype">>, ObjProto),
    def_prop(ObjProto, <<"constructor">>, ObjCtor),
    sunbeam_rt:put_state({ctor, object}, ObjCtor),

    %% Object.prototype methods
    def_fn(ObjProto, <<"toString">>, 0, fun(This, _Args) -> object_to_string(This) end),
    def_fn(ObjProto, <<"toLocaleString">>, 0, fun(This, _Args) ->
        sunbeam_rt:call_method(This, <<"toString">>, [])
    end),
    def_fn(ObjProto, <<"valueOf">>, 0, fun(This, _Args) -> This end),
    def_fn(ObjProto, <<"hasOwnProperty">>, 1, fun(This, Args) ->
        sunbeam_js:has_own_prop(This, arg(Args, 0))
    end),
    def_fn(ObjProto, <<"isPrototypeOf">>, 1, fun(This, Args) ->
        is_proto_of(This, arg(Args, 0))
    end),
    def_fn(ObjProto, <<"propertyIsEnumerable">>, 1, fun(This, Args) ->
        Key = sunbeam_js:to_prop_key(arg(Args, 0)),
        lists:member(Key, sunbeam_js:own_enumerable_keys(This))
    end),
    def_fn(ObjProto, <<"__defineGetter__">>, 2, fun(This, Args) ->
        Key = sunbeam_js:to_prop_key(arg(Args, 0)),
        Fn = arg(Args, 1),
        case is_tuple(Fn) andalso (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) of
            false -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Getter must be a function">>));
            true ->
                sunbeam_js:define_property(This, Key, #{get => Fn, enumerable => true, configurable => true}),
                undefined
        end
    end),
    def_fn(ObjProto, <<"__defineSetter__">>, 2, fun(This, Args) ->
        Key = sunbeam_js:to_prop_key(arg(Args, 0)),
        Fn = arg(Args, 1),
        case is_tuple(Fn) andalso (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) of
            false -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Setter must be a function">>));
            true ->
                sunbeam_js:define_property(This, Key, #{set => Fn, enumerable => true, configurable => true}),
                undefined
        end
    end),
    def_fn(ObjProto, <<"__lookupGetter__">>, 1, fun(This, Args) ->
        lookup_accessor(This, sunbeam_js:to_prop_key(arg(Args, 0)), get)
    end),
    def_fn(ObjProto, <<"__lookupSetter__">>, 1, fun(This, Args) ->
        lookup_accessor(This, sunbeam_js:to_prop_key(arg(Args, 0)), set)
    end),
    sunbeam_js:define_property(ObjProto, <<"__proto__">>, #{
        get => sunbeam_rt:make_native_fn(fun(This, _) -> sunbeam_js:get_proto(This) end, <<"get __proto__">>, 0),
        set => sunbeam_rt:make_native_fn(fun(This, Args) ->
            Proto = arg(Args, 0),
            case Proto =:= null orelse sunbeam_js:is_object_like(Proto) of
                true -> sunbeam_js:set_proto(This, Proto);
                false -> ok
            end,
            undefined
        end, <<"set __proto__">>, 1),
        enumerable => false,
        configurable => true
    }),

    %% Object static methods
    def_fn(ObjCtor, <<"keys">>, 1, fun(_, Args) ->
        Target = require_obj_coercible(arg(Args, 0)),
        sunbeam_js:new_array(sunbeam_js:own_enumerable_keys(Target))
    end),
    def_fn(ObjCtor, <<"values">>, 1, fun(_, Args) ->
        Target = require_obj_coercible(arg(Args, 0)),
        Keys = sunbeam_js:own_enumerable_keys(Target),
        sunbeam_js:new_array([sunbeam_js:get_prop(Target, K) || K <- Keys])
    end),
    def_fn(ObjCtor, <<"entries">>, 1, fun(_, Args) ->
        Target = require_obj_coercible(arg(Args, 0)),
        Keys = sunbeam_js:own_enumerable_keys(Target),
        sunbeam_js:new_array([sunbeam_js:new_array([K, sunbeam_js:get_prop(Target, K)]) || K <- Keys])
    end),
    def_fn(ObjCtor, <<"fromEntries">>, 1, fun(_, Args) ->
        Iter = sunbeam_js:get_iterator(arg(Args, 0)),
        Obj = sunbeam_js:new_object(),
        from_entries_loop(Iter, Obj)
    end),
    def_fn(ObjCtor, <<"assign">>, 2, fun(_, Args) ->
        case Args of
            [] -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot convert undefined or null to object">>));
            [Target | Sources] ->
                T = require_obj_coercible(Target),
                lists:foreach(
                    fun(Src) -> sunbeam_js:object_assign_spread(T, Src) end,
                    Sources
                ),
                T
        end
    end),
    def_fn(ObjCtor, <<"create">>, 2, fun(_, Args) ->
        Proto = arg(Args, 0),
        Obj = sunbeam_js:new_object_with_proto(Proto),
        case arg(Args, 1) of
            undefined -> Obj;
            PropsObj ->
                define_properties_from_obj(Obj, PropsObj),
                Obj
        end
    end),
    def_fn(ObjCtor, <<"defineProperty">>, 3, fun(_, Args) ->
        Obj = arg(Args, 0),
        Key = arg(Args, 1),
        DescObj = arg(Args, 2),
        DescMap = js_obj_to_desc_map(DescObj),
        sunbeam_js:define_property(Obj, Key, DescMap)
    end),
    def_fn(ObjCtor, <<"defineProperties">>, 2, fun(_, Args) ->
        Obj = arg(Args, 0),
        define_properties_from_obj(Obj, arg(Args, 1)),
        Obj
    end),
    def_fn(ObjCtor, <<"getOwnPropertyDescriptor">>, 2, fun(_, Args) ->
        sunbeam_js:get_own_property_descriptor(arg(Args, 0), arg(Args, 1))
    end),
    def_fn(ObjCtor, <<"getOwnPropertyDescriptors">>, 1, fun(_, Args) ->
        Target = require_obj_coercible(arg(Args, 0)),
        Res = sunbeam_js:new_object(),
        lists:foreach(
            fun(K) ->
                case sunbeam_js:get_own_property_descriptor(Target, K) of
                    undefined -> ok;
                    D -> sunbeam_js:set_prop(Res, K, D)
                end
            end,
            sunbeam_js:own_keys(Target)
        ),
        Res
    end),
    def_fn(ObjCtor, <<"getOwnPropertyNames">>, 1, fun(_, Args) ->
        Target = require_obj_coercible(arg(Args, 0)),
        sunbeam_js:new_array(sunbeam_js:own_string_keys(Target))
    end),
    def_fn(ObjCtor, <<"getOwnPropertySymbols">>, 1, fun(_, Args) ->
        Target = require_obj_coercible(arg(Args, 0)),
        sunbeam_js:new_array(sunbeam_js:own_symbol_keys(Target))
    end),
    def_fn(ObjCtor, <<"getPrototypeOf">>, 1, fun(_, Args) ->
        sunbeam_js:get_proto(require_obj_coercible(arg(Args, 0)))
    end),
    def_fn(ObjCtor, <<"setPrototypeOf">>, 2, fun(_, Args) ->
        sunbeam_js:set_proto(arg(Args, 0), arg(Args, 1))
    end),
    def_fn(ObjCtor, <<"freeze">>, 1, fun(_, Args) -> sunbeam_js:freeze(arg(Args, 0)) end),
    def_fn(ObjCtor, <<"seal">>, 1, fun(_, Args) -> sunbeam_js:seal(arg(Args, 0)) end),
    def_fn(ObjCtor, <<"preventExtensions">>, 1, fun(_, Args) -> sunbeam_js:prevent_extensions(arg(Args, 0)) end),
    def_fn(ObjCtor, <<"isFrozen">>, 1, fun(_, Args) -> sunbeam_js:is_frozen(arg(Args, 0)) end),
    def_fn(ObjCtor, <<"isSealed">>, 1, fun(_, Args) -> sunbeam_js:is_sealed(arg(Args, 0)) end),
    def_fn(ObjCtor, <<"isExtensible">>, 1, fun(_, Args) -> sunbeam_js:is_extensible(arg(Args, 0)) end),
    def_fn(ObjCtor, <<"is">>, 2, fun(_, Args) -> sunbeam_js:same_value(arg(Args, 0), arg(Args, 1)) end),
    def_fn(ObjCtor, <<"hasOwn">>, 2, fun(_, Args) -> sunbeam_js:has_own_prop(arg(Args, 0), arg(Args, 1)) end),
    def_fn(ObjCtor, <<"groupBy">>, 2, fun(_, Args) ->
        Items = sunbeam_js:get_iterator(arg(Args, 0)),
        Cb = arg(Args, 1),
        Res = sunbeam_js:new_object_with_proto(null),
        group_by_loop(Items, Cb, 0, Res)
    end),

    def_prop(GlobalObj, <<"Object">>, ObjCtor),
    ok.

group_by_loop(Iter, Cb, Idx, Res) ->
    case sunbeam_js:iter_next(Iter) of
        done -> Res;
        {more, Val} ->
            Key = sunbeam_js:to_prop_key(sunbeam_rt:call(Cb, undefined, [Val, Idx])),
            Arr = case sunbeam_js:has_own_prop(Res, Key) of
                true -> sunbeam_js:get_prop(Res, Key);
                false ->
                    A = sunbeam_js:new_array(),
                    sunbeam_js:set_prop(Res, Key, A),
                    A
            end,
            sunbeam_js:array_push(Arr, Val),
            group_by_loop(Iter, Cb, Idx + 1, Res)
    end.

from_entries_loop(Iter, Obj) ->
    case sunbeam_js:iter_next(Iter) of
        done -> Obj;
        {more, Pair} ->
            K = sunbeam_js:get_prop(Pair, 0),
            V = sunbeam_js:get_prop(Pair, 1),
            sunbeam_js:set_prop(Obj, K, V),
            from_entries_loop(Iter, Obj)
    end.

define_properties_from_obj(Obj, PropsObj) ->
    lists:foreach(
        fun(K) ->
            DescObj = sunbeam_js:get_prop(PropsObj, K),
            sunbeam_js:define_property(Obj, K, js_obj_to_desc_map(DescObj))
        end,
        sunbeam_js:own_enumerable_keys(PropsObj)
    ).

js_obj_to_desc_map(DescObj) ->
    case sunbeam_js:js_obj_to_desc_map_fast(DescObj) of
        fallback ->
            Fields = [
                {<<"value">>, value},
                {<<"writable">>, writable},
                {<<"enumerable">>, enumerable},
                {<<"configurable">>, configurable},
                {<<"get">>, get},
                {<<"set">>, set}
            ],
            lists:foldl(
                fun({BinK, AtomK}, Acc) ->
                    case sunbeam_js:has_prop(BinK, DescObj) of
                        true ->
                            V = sunbeam_js:get_prop(DescObj, BinK),
                            V1 = case AtomK of
                                writable -> sunbeam_js:to_bool(V);
                                enumerable -> sunbeam_js:to_bool(V);
                                configurable -> sunbeam_js:to_bool(V);
                                _ -> V
                            end,
                            Acc#{AtomK => V1};
                        false ->
                            Acc
                    end
                end,
                #{},
                Fields
            );
        FastMap ->
            FastMap
    end.

object_to_string(undefined) -> <<"[object Undefined]">>;
object_to_string(null) -> <<"[object Null]">>;
object_to_string(B) when is_boolean(B) -> <<"[object Boolean]">>;
object_to_string(N) when is_number(N) -> <<"[object Number]">>;
object_to_string({ts_num, _}) -> <<"[object Number]">>;
object_to_string(S) when is_binary(S) -> <<"[object String]">>;
object_to_string({ts_sym, _, _}) -> <<"[object Symbol]">>;
object_to_string({ts_bigint, _}) -> <<"[object BigInt]">>;
object_to_string(Obj) ->
    TagSym = sunbeam_builtins:well_known_symbol(to_string_tag),
    case sunbeam_js:get_prop(Obj, TagSym) of
        Tag when is_binary(Tag) -> <<"[object ", Tag/binary, "]">>;
        _ ->
            Tag = case Obj of
                {ts_arr, _} -> <<"Array">>;
                {ts_fn, _} -> <<"Function">>;
                {ts_fast_fn, _, _, _, _} -> <<"Function">>;
                {ts_err, _} -> <<"Error">>;
                {ts_regexp, _} -> <<"RegExp">>;
                {ts_date, _} -> <<"Date">>;
                {ts_map, _} -> <<"Map">>;
                {ts_set, _} -> <<"Set">>;
                {ts_promise, _} -> <<"Promise">>;
                {ts_obj, Ref} ->
                    case sunbeam_js:get_heap(Ref) of
                        #{is_arguments := true} -> <<"Arguments">>;
                        #{primitive_value := PV} ->
                            if
                                is_boolean(PV) -> <<"Boolean">>;
                                is_number(PV) -> <<"Number">>;
                                is_binary(PV) -> <<"String">>;
                                true ->
                                    case PV of
                                        {ts_num, _} -> <<"Number">>;
                                        {ts_sym, _, _} -> <<"Symbol">>;
                                        {ts_bigint, _} -> <<"BigInt">>;
                                        _ -> <<"Object">>
                                    end
                            end;
                        _ -> <<"Object">>
                    end;
                _ -> <<"Object">>
            end,
            <<"[object ", Tag/binary, "]">>
    end.

is_proto_of(_Proto, Val) when not is_tuple(Val) -> false;
is_proto_of(Proto, Val) ->
    case sunbeam_js:get_proto(Val) of
        null -> false;
        undefined -> false;
        P when P =:= Proto -> true;
        P -> is_proto_of(Proto, P)
    end.

require_obj_coercible(undefined) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot convert undefined or null to object">>));
require_obj_coercible(null) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot convert undefined or null to object">>));
require_obj_coercible(V) -> V.

box_primitive(B) when is_boolean(B) ->
    {ts_obj, Ref} = Obj = sunbeam_js:new_object_with_proto(sunbeam_rt:get_state({proto, boolean}, null)),
    Entry = sunbeam_js:get_heap(Ref),
    sunbeam_js:put_heap(Ref, Entry#{primitive_value => B}),
    Obj;
box_primitive(N) when is_integer(N); is_float(N) ->
    {ts_obj, Ref} = Obj = sunbeam_js:new_object_with_proto(sunbeam_rt:get_state({proto, number}, null)),
    Entry = sunbeam_js:get_heap(Ref),
    sunbeam_js:put_heap(Ref, Entry#{primitive_value => N}),
    Obj;
box_primitive({ts_num, _} = N) ->
    {ts_obj, Ref} = Obj = sunbeam_js:new_object_with_proto(sunbeam_rt:get_state({proto, number}, null)),
    Entry = sunbeam_js:get_heap(Ref),
    sunbeam_js:put_heap(Ref, Entry#{primitive_value => N}),
    Obj;
box_primitive(S) when is_binary(S) ->
    Obj = sunbeam_js:new_object_with_proto(sunbeam_rt:get_state({proto, string}, null)),
    init_boxed_string(Obj, S);
box_primitive({ts_sym, _, _} = Sym) ->
    {ts_obj, Ref} = Obj = sunbeam_js:new_object_with_proto(sunbeam_rt:get_state({proto, symbol}, null)),
    Entry = sunbeam_js:get_heap(Ref),
    sunbeam_js:put_heap(Ref, Entry#{primitive_value => Sym}),
    Obj;
box_primitive({ts_bigint, _} = BI) ->
    {ts_obj, Ref} = Obj = sunbeam_js:new_object_with_proto(sunbeam_rt:get_state({proto, bigint}, null)),
    Entry = sunbeam_js:get_heap(Ref),
    sunbeam_js:put_heap(Ref, Entry#{primitive_value => BI}),
    Obj;
box_primitive(V) ->
    sunbeam_js:new_object([{<<"value">>, V}]).

init_boxed_string({ts_obj, Ref} = Obj, S) ->
    Entry = sunbeam_js:get_heap(Ref),
    sunbeam_js:put_heap(Ref, Entry#{primitive_value => S}),
    Len = utf16_len(S),
    lists:foreach(
        fun(I) ->
            Ch = utf16_slice(S, I, I + 1),
            sunbeam_js:define_property(Obj, integer_to_binary(I), #{
                value => Ch, writable => false, enumerable => true, configurable => false
            })
        end,
        lists:seq(0, Len - 1)
    ),
    sunbeam_js:define_property(Obj, <<"length">>, #{
        value => Len, writable => false, enumerable => false, configurable => false
    }),
    Obj.

unbox_string(S) when is_binary(S) -> S;
unbox_string({ts_obj, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{primitive_value := S} when is_binary(S) -> S;
        _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"String.prototype method called on incompatible receiver">>))
    end;
unbox_string(_) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"String.prototype method called on incompatible receiver">>)).

unbox_number(N) when is_integer(N); is_float(N) -> N;
unbox_number({ts_num, _} = N) -> N;
unbox_number({ts_obj, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{primitive_value := N} when is_integer(N); is_float(N) -> N;
        #{primitive_value := {ts_num, _} = N} -> N;
        _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Number.prototype method called on incompatible receiver">>))
    end;
unbox_number(_) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Number.prototype method called on incompatible receiver">>)).

unbox_boolean(B) when is_boolean(B) -> B;
unbox_boolean({ts_obj, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{primitive_value := B} when is_boolean(B) -> B;
        _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Boolean.prototype method called on incompatible receiver">>))
    end;
unbox_boolean(_) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Boolean.prototype method called on incompatible receiver">>)).

unbox_symbol({ts_sym, _, _} = S) -> S;
unbox_symbol({ts_obj, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{primitive_value := {ts_sym, _, _} = S} -> S;
        _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Symbol.prototype method called on incompatible receiver">>))
    end;
unbox_symbol(_) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Symbol.prototype method called on incompatible receiver">>)).

unbox_bigint({ts_bigint, _} = BI) -> BI;
unbox_bigint({ts_obj, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{primitive_value := {ts_bigint, _} = BI} -> BI;
        _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"BigInt.prototype method called on incompatible receiver">>))
    end;
unbox_bigint(_) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"BigInt.prototype method called on incompatible receiver">>)).

%%====================================================================
%% Function
%%====================================================================

install_function(GlobalObj, FnProto) ->
    FnCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        construct_dynamic_function(Args)
    end, <<"Function">>, 1),
    def_const(FnCtor, <<"prototype">>, FnProto),
    def_prop(FnProto, <<"constructor">>, FnCtor),
    sunbeam_rt:put_state({ctor, function}, FnCtor),

    def_fn(FnProto, <<"call">>, 1, fun(This, Args) ->
        case Args of
            [] -> sunbeam_rt:call(This, undefined, []);
            [ThisArg | Rest] -> sunbeam_rt:call(This, ThisArg, Rest)
        end
    end),
    def_fn(FnProto, <<"apply">>, 2, fun(This, Args) ->
        sunbeam_rt:apply_fn(This, arg(Args, 0), arg(Args, 1))
    end),
    def_fn(FnProto, <<"bind">>, 1, fun(This, Args) ->
        case Args of
            [] -> sunbeam_rt:bind(This, undefined, []);
            [ThisArg | BoundArgs] -> sunbeam_rt:bind(This, ThisArg, BoundArgs)
        end
    end),
    def_fn(FnProto, <<"toString">>, 0, fun(This, _Args) ->
        Name = case sunbeam_js:get_prop(This, <<"name">>) of
            B when is_binary(B) -> B;
            _ -> <<>>
        end,
        <<"function ", Name/binary, "() { [native code] }">>
    end),

    def_prop(GlobalObj, <<"Function">>, FnCtor),
    ok.

construct_dynamic_function([]) ->
    sunbeam_rt:make_native_fn(fun(_, _) -> undefined end, <<"anonymous">>, 0);
construct_dynamic_function(Args) ->
    StrArgs = [sunbeam_js:to_string(A) || A <- Args],
    Body = lists:last(StrArgs),
    ParamStrs = lists:sublist(StrArgs, length(StrArgs) - 1),
    Params = lists:flatmap(
        fun(P) -> [string:trim(X) || X <- binary:split(P, <<",">>, [global]), string:trim(X) =/= <<>>] end,
        ParamStrs
    ),
    TrimBody = string:trim(Body),
    %% Handle common npm dynamic Function patterns:
    %% 1. new Function('return this') -> returns globalThis
    %% 2. depd wrapfunction: new Function('fn', 'log', 'return function ...() { ... return fn.apply(this, arguments) }')
    case TrimBody of
        <<"return this">> ->
            sunbeam_rt:make_native_fn(fun(This, _) ->
                case This of undefined -> sunbeam_rt:global_this(); _ -> This end
            end, <<"anonymous">>, 0);
        <<"return this;">> ->
            sunbeam_rt:make_native_fn(fun(This, _) ->
                case This of undefined -> sunbeam_rt:global_this(); _ -> This end
            end, <<"anonymous">>, 0);
        _ ->
            case binary:match(Body, <<"fn.apply(this, arguments)">>) =/= nomatch of
                true ->
                    %% depd-style wrapper factory: first param is fn (or find 'fn' index)
                    FnIdx = index_of_param(<<"fn">>, Params, 0),
                    InnerName = extract_inner_fn_name(Body),
                    sunbeam_rt:make_native_fn(fun(_, FactoryArgs) ->
                        TargetFn = sunbeam_rt:arg_at(FactoryArgs, FnIdx),
                        TargetLen = case sunbeam_js:get_prop(TargetFn, <<"length">>) of
                            L when is_integer(L) -> L;
                            _ -> 0
                        end,
                        sunbeam_rt:make_fn(fun(CallThis, CallArgs) ->
                            sunbeam_rt:call(TargetFn, CallThis, CallArgs)
                        end, InnerName, TargetLen, regular)
                    end, <<"anonymous">>, length(Params));
                false ->
                    sunbeam_rt:make_native_fn(fun(CallThis, CallArgs) ->
                        case code:ensure_loaded(sunbeam_node_runtime_mods) of
                            {module, sunbeam_node_runtime_mods} ->
                                case erlang:function_exported(sunbeam_node_runtime_mods, eval_js, 2) of
                                    true ->
                                        Ctx = sunbeam_js:new_object([{<<"this">>, CallThis}]),
                                        lists:foldl(
                                            fun(PName, I) ->
                                                sunbeam_js:set_prop(Ctx, PName, sunbeam_rt:arg_at(CallArgs, I)),
                                                I + 1
                                            end,
                                            0,
                                            Params
                                        ),
                                        try sunbeam_node_runtime_mods:eval_js(Body, Ctx)
                                        catch _:_ -> undefined
                                        end;
                                    false -> undefined
                                end;
                            _ -> undefined
                        end
                    end, <<"anonymous">>, length(Params))
            end
    end.

index_of_param(_Name, [], _Idx) -> 0;
index_of_param(Name, [Name | _], Idx) -> Idx;
index_of_param(Name, [_ | T], Idx) -> index_of_param(Name, T, Idx + 1).

extract_inner_fn_name(Body) ->
    case re:run(Body, <<"return\\s+function\\s+([A-Za-z_$][A-Za-z0-9_$]*)">>, [{capture, all_but_first, binary}]) of
        {match, [Name]} -> Name;
        _ -> <<"anonymous">>
    end.

%%====================================================================
%% Array
%%====================================================================

install_array(GlobalObj, ArrProto) ->
    ArrCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        case Args of
            [N] when is_integer(N), N >= 0 ->
                Arr = sunbeam_js:new_array(),
                sunbeam_js:set_prop(Arr, <<"length">>, N),
                Arr;
            [N] when is_integer(N); is_float(N) ->
                sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Invalid array length">>));
            _ ->
                sunbeam_js:new_array(Args)
        end
    end, <<"Array">>, 1),
    def_const(ArrCtor, <<"prototype">>, ArrProto),
    def_prop(ArrProto, <<"constructor">>, ArrCtor),
    sunbeam_rt:put_state({ctor, array}, ArrCtor),

    %% Static methods
    def_fn(ArrCtor, <<"isArray">>, 1, fun(_, Args) ->
        case arg(Args, 0) of
            {ts_arr, _} -> true;
            {ts_proxy, Ref} ->
                case sunbeam_js:get_heap(Ref) of
                    #{target := {ts_arr, _}} -> true;
                    _ -> false
                end;
            _ -> false
        end
    end),
    def_fn(ArrCtor, <<"of">>, 0, fun(_, Args) -> sunbeam_js:new_array(Args) end),
    def_fn(ArrCtor, <<"from">>, 1, fun(_, Args) ->
        Src = arg(Args, 0),
        MapFn = arg(Args, 1),
        ThisArg = arg(Args, 2),
        Items = array_from_source(Src),
        Mapped = case MapFn of
            undefined -> Items;
            _ ->
                {Res, _} = lists:mapfoldl(
                    fun(E, I) -> {sunbeam_rt:call(MapFn, ThisArg, [E, I]), I + 1} end,
                    0,
                    Items
                ),
                Res
        end,
        sunbeam_js:new_array(Mapped)
    end),

    %% Prototype methods
    def_fn(ArrProto, <<"push">>, 1, fun
        ({ts_arr, _} = This, []) ->
            sunbeam_js:array_len(This);
        ({ts_arr, _} = This, [V]) ->
            sunbeam_js:array_push_len(This, V);
        ({ts_arr, _} = This, Args) ->
            sunbeam_js:array_push_many(This, Args);
        (This, Args) ->
            lists:foreach(fun(V) -> sunbeam_js:array_push(This, V) end, Args),
            sunbeam_js:get_prop(This, <<"length">>)
    end),
    def_fn(ArrProto, <<"pop">>, 0, fun(This, _Args) ->
        arr_pop(This)
    end),
    def_fn(ArrProto, <<"shift">>, 0, fun(This, _Args) ->
        arr_shift(This)
    end),
    def_fn(ArrProto, <<"unshift">>, 1, fun(This, Args) ->
        arr_unshift(This, Args)
    end),
    def_fn(ArrProto, <<"slice">>, 2, fun(This, Args) ->
        List = to_list_like(This),
        Len = length(List),
        Start = resolve_index(arg(Args, 0, 0), Len),
        End = resolve_index(arg(Args, 1, Len), Len),
        Sub = if Start >= End -> []; true -> lists:sublist(List, Start + 1, End - Start) end,
        sunbeam_js:new_array(Sub)
    end),
    def_fn(ArrProto, <<"splice">>, 2, fun(This, Args) ->
        arr_splice(This, Args)
    end),
    def_fn(ArrProto, <<"concat">>, 1, fun(This, Args) ->
        SpreadableSym = sunbeam_builtins:well_known_symbol(is_concat_spreadable),
        Expand = fun(V) ->
            IsSpreadable = case sunbeam_js:is_object_like(V) of
                true ->
                    case sunbeam_js:get_prop(V, SpreadableSym) of
                        undefined ->
                            case V of {ts_arr, _} -> true; _ -> false end;
                        Flag -> sunbeam_js:to_bool(Flag)
                    end;
                false -> false
            end,
            case IsSpreadable of
                true -> to_list_like(V);
                false -> [V]
            end
        end,
        Base = Expand(This),
        Extra = lists:flatmap(Expand, Args),
        sunbeam_js:new_array(Base ++ Extra)
    end),
    def_fn(ArrProto, <<"join">>, 1, fun(This, Args) ->
        Sep = case arg(Args, 0) of
            undefined -> <<",">>;
            S -> sunbeam_js:to_string(S)
        end,
        Parts = [
            case E of
                undefined -> <<>>;
                null -> <<>>;
                _ -> sunbeam_js:to_string(E)
            end || E <- to_list_like(This)
        ],
        iolist_to_binary(lists:join(Sep, Parts))
    end),
    def_fn(ArrProto, <<"toString">>, 0, fun(This, _Args) ->
        sunbeam_rt:call_method(This, <<"join">>, [<<",">>])
    end),
    def_fn(ArrProto, <<"toLocaleString">>, 0, fun(This, _Args) ->
        sunbeam_rt:call_method(This, <<"join">>, [<<",">>])
    end),
    def_fn(ArrProto, <<"map">>, 1, fun(This, Args) ->
        Cb = arg(Args, 0),
        ThisArg = arg(Args, 1),
        List = to_list_like(This),
        {Res, _} = lists:mapfoldl(
            fun(E, I) -> {sunbeam_rt:call(Cb, ThisArg, [E, I, This]), I + 1} end,
            0,
            List
        ),
        sunbeam_js:new_array(Res)
    end),
    def_fn(ArrProto, <<"filter">>, 1, fun(This, Args) ->
        Cb = arg(Args, 0),
        ThisArg = arg(Args, 1),
        List = to_list_like(This),
        {Res, _} = lists:foldl(
            fun(E, {Acc, I}) ->
                case sunbeam_js:to_bool(sunbeam_rt:call(Cb, ThisArg, [E, I, This])) of
                    true -> {[E | Acc], I + 1};
                    false -> {Acc, I + 1}
                end
            end,
            {[], 0},
            List
        ),
        sunbeam_js:new_array(lists:reverse(Res))
    end),
    def_fn(ArrProto, <<"forEach">>, 1, fun(This, Args) ->
        Cb = arg(Args, 0),
        ThisArg = arg(Args, 1),
        List = to_list_like(This),
        lists:foldl(
            fun(E, I) ->
                _ = sunbeam_rt:call(Cb, ThisArg, [E, I, This]),
                I + 1
            end,
            0,
            List
        ),
        undefined
    end),
    def_fn(ArrProto, <<"reduce">>, 1, fun(This, Args) ->
        Cb = arg(Args, 0),
        List = to_list_like(This),
        case length(Args) >= 2 of
            true ->
                {Res, _} = lists:foldl(
                    fun(E, {Acc, I}) -> {sunbeam_rt:call(Cb, undefined, [Acc, E, I, This]), I + 1} end,
                    {arg(Args, 1), 0},
                    List
                ),
                Res;
            false ->
                case List of
                    [] -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Reduce of empty array with no initial value">>));
                    [First | Rest] ->
                        {Res, _} = lists:foldl(
                            fun(E, {Acc, I}) -> {sunbeam_rt:call(Cb, undefined, [Acc, E, I, This]), I + 1} end,
                            {First, 1},
                            Rest
                        ),
                        Res
                end
        end
    end),
    def_fn(ArrProto, <<"reduceRight">>, 1, fun(This, Args) ->
        Cb = arg(Args, 0),
        List = to_list_like(This),
        Indexed = lists:reverse(lists:zip(List, lists:seq(0, length(List) - 1))),
        case length(Args) >= 2 of
            true ->
                lists:foldl(
                    fun({E, I}, Acc) -> sunbeam_rt:call(Cb, undefined, [Acc, E, I, This]) end,
                    arg(Args, 1),
                    Indexed
                );
            false ->
                case Indexed of
                    [] -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Reduce of empty array with no initial value">>));
                    [{First, _} | Rest] ->
                        lists:foldl(
                            fun({E, I}, Acc) -> sunbeam_rt:call(Cb, undefined, [Acc, E, I, This]) end,
                            First,
                            Rest
                        )
                end
        end
    end),
    def_fn(ArrProto, <<"find">>, 1, fun(This, Args) ->
        arr_find(This, arg(Args, 0), arg(Args, 1), value)
    end),
    def_fn(ArrProto, <<"findIndex">>, 1, fun(This, Args) ->
        arr_find(This, arg(Args, 0), arg(Args, 1), index)
    end),
    def_fn(ArrProto, <<"findLast">>, 1, fun(This, Args) ->
        arr_find_last(This, arg(Args, 0), arg(Args, 1), value)
    end),
    def_fn(ArrProto, <<"findLastIndex">>, 1, fun(This, Args) ->
        arr_find_last(This, arg(Args, 0), arg(Args, 1), index)
    end),
    def_fn(ArrProto, <<"some">>, 1, fun(This, Args) ->
        arr_some(to_list_like(This), 0, arg(Args, 0), arg(Args, 1), This)
    end),
    def_fn(ArrProto, <<"every">>, 1, fun(This, Args) ->
        arr_every(to_list_like(This), 0, arg(Args, 0), arg(Args, 1), This)
    end),
    def_fn(ArrProto, <<"includes">>, 1, fun(This, Args) ->
        Target = arg(Args, 0),
        List = to_list_like(This),
        From = resolve_index(arg(Args, 1, 0), length(List)),
        Sub = drop_n(From, List),
        lists:any(fun(E) -> sunbeam_js:same_value_zero(E, Target) end, Sub)
    end),
    def_fn(ArrProto, <<"indexOf">>, 1, fun(This, Args) ->
        Target = arg(Args, 0),
        List = to_list_like(This),
        From = resolve_index(arg(Args, 1, 0), length(List)),
        find_eq_index(drop_n(From, List), Target, From)
    end),
    def_fn(ArrProto, <<"lastIndexOf">>, 1, fun(This, Args) ->
        Target = arg(Args, 0),
        List = to_list_like(This),
        Len = length(List),
        From = case length(Args) >= 2 of
            true ->
                F = trunc(sunbeam_js:to_number_raw(arg(Args, 1))),
                if F < 0 -> Len + F; true -> min(F, Len - 1) end;
            false -> Len - 1
        end,
        find_last_eq_index(List, Target, From)
    end),
    def_fn(ArrProto, <<"flat">>, 0, fun(This, Args) ->
        Depth = case arg(Args, 0) of
            undefined -> 1;
            {ts_num, inf} -> 1000000;
            D -> max(0, trunc(sunbeam_js:to_number_raw(D)))
        end,
        sunbeam_js:new_array(arr_flatten(to_list_like(This), Depth))
    end),
    def_fn(ArrProto, <<"flatMap">>, 1, fun(This, Args) ->
        Cb = arg(Args, 0),
        ThisArg = arg(Args, 1),
        List = to_list_like(This),
        {Mapped, _} = lists:mapfoldl(
            fun(E, I) -> {sunbeam_rt:call(Cb, ThisArg, [E, I, This]), I + 1} end,
            0,
            List
        ),
        sunbeam_js:new_array(arr_flatten(Mapped, 1))
    end),
    def_fn(ArrProto, <<"sort">>, 1, fun(This, Args) ->
        Cmp = arg(Args, 0),
        Sorted = sort_list(to_list_like(This), Cmp),
        replace_array_elems(This, Sorted),
        This
    end),
    def_fn(ArrProto, <<"toSorted">>, 1, fun(This, Args) ->
        sunbeam_js:new_array(sort_list(to_list_like(This), arg(Args, 0)))
    end),
    def_fn(ArrProto, <<"reverse">>, 0, fun(This, _Args) ->
        Rev = lists:reverse(to_list_like(This)),
        replace_array_elems(This, Rev),
        This
    end),
    def_fn(ArrProto, <<"toReversed">>, 0, fun(This, _Args) ->
        sunbeam_js:new_array(lists:reverse(to_list_like(This)))
    end),
    def_fn(ArrProto, <<"toSpliced">>, 2, fun(This, Args) ->
        Copy = sunbeam_js:new_array(to_list_like(This)),
        _ = arr_splice(Copy, Args),
        Copy
    end),
    def_fn(ArrProto, <<"with">>, 2, fun(This, Args) ->
        List = to_list_like(This),
        Len = length(List),
        RawIdx = trunc(sunbeam_js:to_number_raw(arg(Args, 0))),
        Idx = if RawIdx < 0 -> Len + RawIdx; true -> RawIdx end,
        if
            Idx < 0 orelse Idx >= Len ->
                sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Invalid index">>));
            true ->
                Val = arg(Args, 1),
                Copy = sunbeam_js:new_array(List),
                sunbeam_js:set_prop(Copy, Idx, Val),
                Copy
        end
    end),
    def_fn(ArrProto, <<"fill">>, 1, fun(This, Args) ->
        Val = arg(Args, 0),
        List = to_list_like(This),
        Len = length(List),
        Start = resolve_index(arg(Args, 1, 0), Len),
        End = resolve_index(arg(Args, 2, Len), Len),
        lists:foreach(fun(I) -> sunbeam_js:set_prop(This, I, Val) end, lists:seq(Start, End - 1)),
        This
    end),
    def_fn(ArrProto, <<"copyWithin">>, 2, fun(This, Args) ->
        List = to_list_like(This),
        Len = length(List),
        Target = resolve_index(arg(Args, 0, 0), Len),
        Start = resolve_index(arg(Args, 1, 0), Len),
        End = resolve_index(arg(Args, 2, Len), Len),
        Count = min(End - Start, Len - Target),
        Slice = if Count > 0 -> lists:sublist(List, Start + 1, Count); true -> [] end,
        lists:foldl(
            fun(V, I) -> sunbeam_js:set_prop(This, I, V), I + 1 end,
            Target,
            Slice
        ),
        This
    end),
    def_fn(ArrProto, <<"at">>, 1, fun(This, Args) ->
        List = to_list_like(This),
        Len = length(List),
        Idx = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
        Norm = if Idx < 0 -> Len + Idx; true -> Idx end,
        if Norm < 0 orelse Norm >= Len -> undefined; true -> lists:nth(Norm + 1, List) end
    end),
    def_fn(ArrProto, <<"keys">>, 0, fun(This, _Args) ->
        Len = length(to_list_like(This)),
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(lists:seq(0, Len - 1)))
    end),
    def_fn(ArrProto, <<"values">>, 0, fun(This, _Args) ->
        sunbeam_js:make_array_like_iterator(This)
    end),
    def_fn(ArrProto, <<"entries">>, 0, fun(This, _Args) ->
        List = to_list_like(This),
        Pairs = [sunbeam_js:new_array([I, V]) || {V, I} <- lists:zip(List, lists:seq(0, length(List) - 1))],
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(Pairs))
    end),
    IterSym = sunbeam_builtins:well_known_symbol(iterator),
    def_fn(ArrProto, IterSym, 0, fun(This, _Args) ->
        sunbeam_js:make_array_like_iterator(This)
    end),

    def_prop(GlobalObj, <<"Array">>, ArrCtor),
    ok.

array_from_source(Src) ->
    IterSym = sunbeam_builtins:well_known_symbol(iterator),
    case sunbeam_js:get_prop(Src, IterSym) of
        Fn when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
            Iter = sunbeam_js:get_iterator(Src),
            collect_iter(Iter, []);
        _ ->
            Len = sunbeam_js:to_uint32(sunbeam_js:get_prop(Src, <<"length">>)),
            [sunbeam_js:get_prop(Src, I) || I <- lists:seq(0, Len - 1)]
    end.

collect_iter(Iter, Acc) ->
    case sunbeam_js:iter_next(Iter) of
        {more, V} -> collect_iter(Iter, [V | Acc]);
        done -> lists:reverse(Acc)
    end.

to_list_like({ts_arr, _} = A) -> sunbeam_js:array_to_list(A);
to_list_like(Obj) ->
    Len = sunbeam_js:to_uint32(sunbeam_js:get_prop(Obj, <<"length">>)),
    [sunbeam_js:get_prop(Obj, I) || I <- lists:seq(0, Len - 1)].

replace_array_elems({ts_arr, _} = Arr, List) ->
    sunbeam_js:array_replace_elems(Arr, List);
replace_array_elems(Obj, List) ->
    lists:foldl(fun(V, I) -> sunbeam_js:set_prop(Obj, I, V), I + 1 end, 0, List),
    sunbeam_js:set_prop(Obj, <<"length">>, length(List)).

arr_pop({ts_arr, _} = Arr) ->
    sunbeam_js:array_pop(Arr);
arr_pop(Obj) ->
    Len = sunbeam_js:to_uint32(sunbeam_js:get_prop(Obj, <<"length">>)),
    case Len of
        0 ->
            sunbeam_js:set_prop(Obj, <<"length">>, 0),
            undefined;
        _ ->
            LastIdx = Len - 1,
            Val = sunbeam_js:get_prop(Obj, LastIdx),
            sunbeam_js:del_prop(Obj, LastIdx),
            sunbeam_js:set_prop(Obj, <<"length">>, LastIdx),
            Val
    end.

arr_shift(This) ->
    List = to_list_like(This),
    case List of
        [] -> undefined;
        [H | T] ->
            replace_array_elems(This, T),
            H
    end.

arr_unshift(This, Items) ->
    List = Items ++ to_list_like(This),
    replace_array_elems(This, List),
    length(List).

arr_splice(This, Args) ->
    List = to_list_like(This),
    Len = length(List),
    case Args of
        [] -> sunbeam_js:new_array();
        [StartArg | Rest] ->
            Start = resolve_index(StartArg, Len),
            {DelCount, InsertItems} = case Rest of
                [] -> {Len - Start, []};
                [DelArg | Ins] -> {max(0, min(trunc(sunbeam_js:to_number_raw(DelArg)), Len - Start)), Ins}
            end,
            Before = lists:sublist(List, 1, Start),
            Removed = lists:sublist(List, Start + 1, DelCount),
            After = drop_n(Start + DelCount, List),
            replace_array_elems(This, Before ++ InsertItems ++ After),
            sunbeam_js:new_array(Removed)
    end.

resolve_index(undefined, Len) -> Len;
resolve_index(IdxVal, Len) ->
    case sunbeam_js:to_number(IdxVal) of
        {ts_num, nan} -> 0;
        {ts_num, inf} -> Len;
        {ts_num, neg_inf} -> 0;
        N ->
            I = trunc(N),
            if I < 0 -> max(0, Len + I); true -> min(Len, I) end
    end.

arr_find(This, Cb, ThisArg, Mode) ->
    arr_find_loop(to_list_like(This), 0, Cb, ThisArg, This, Mode).

arr_find_loop([], _I, _Cb, _ThisArg, _This, value) -> undefined;
arr_find_loop([], _I, _Cb, _ThisArg, _This, index) -> -1;
arr_find_loop([H | T], I, Cb, ThisArg, This, Mode) ->
    case sunbeam_js:to_bool(sunbeam_rt:call(Cb, ThisArg, [H, I, This])) of
        true ->
            case Mode of value -> H; index -> I end;
        false ->
            arr_find_loop(T, I + 1, Cb, ThisArg, This, Mode)
    end.

arr_find_last(This, Cb, ThisArg, Mode) ->
    List = to_list_like(This),
    Indexed = lists:reverse(lists:zip(List, lists:seq(0, length(List) - 1))),
    arr_find_last_loop(Indexed, Cb, ThisArg, This, Mode).

arr_find_last_loop([], _Cb, _ThisArg, _This, value) -> undefined;
arr_find_last_loop([], _Cb, _ThisArg, _This, index) -> -1;
arr_find_last_loop([{H, I} | T], Cb, ThisArg, This, Mode) ->
    case sunbeam_js:to_bool(sunbeam_rt:call(Cb, ThisArg, [H, I, This])) of
        true ->
            case Mode of value -> H; index -> I end;
        false ->
            arr_find_last_loop(T, Cb, ThisArg, This, Mode)
    end.

arr_some([], _I, _Cb, _ThisArg, _This) -> false;
arr_some([H | T], I, Cb, ThisArg, This) ->
    case sunbeam_js:to_bool(sunbeam_rt:call(Cb, ThisArg, [H, I, This])) of
        true -> true;
        false -> arr_some(T, I + 1, Cb, ThisArg, This)
    end.

arr_every([], _I, _Cb, _ThisArg, _This) -> true;
arr_every([H | T], I, Cb, ThisArg, This) ->
    case sunbeam_js:to_bool(sunbeam_rt:call(Cb, ThisArg, [H, I, This])) of
        false -> false;
        true -> arr_every(T, I + 1, Cb, ThisArg, This)
    end.

find_eq_index([], _Target, _Idx) -> -1;
find_eq_index([H | T], Target, Idx) ->
    case sunbeam_js:strict_eq(H, Target) of
        true -> Idx;
        false -> find_eq_index(T, Target, Idx + 1)
    end.

find_last_eq_index(_List, _Target, From) when From < 0 -> -1;
find_last_eq_index(List, Target, From) ->
    Indexed = lists:reverse(lists:sublist(lists:zip(List, lists:seq(0, length(List) - 1)), 1, From + 1)),
    case lists:search(fun({E, _}) -> sunbeam_js:strict_eq(E, Target) end, Indexed) of
        {value, {_, I}} -> I;
        false -> -1
    end.

arr_flatten(List, 0) -> List;
arr_flatten(List, Depth) ->
    lists:flatmap(
        fun
            ({ts_arr, _} = A) -> arr_flatten(sunbeam_js:array_to_list(A), Depth - 1);
            (V) -> [V]
        end,
        List
    ).

sort_list(List, undefined) ->
    lists:sort(
        fun
            (undefined, _) -> false;
            (_, undefined) -> true;
            (A, B) -> sunbeam_js:to_string(A) =< sunbeam_js:to_string(B)
        end,
        List
    );
sort_list(List, CmpFn) ->
    lists:sort(
        fun(A, B) ->
            Res = sunbeam_js:to_number_raw(sunbeam_rt:call(CmpFn, undefined, [A, B])),
            Res =< 0
        end,
        List
    ).

drop_n(0, L) -> L;
drop_n(_, []) -> [];
drop_n(N, [_ | T]) -> drop_n(N - 1, T).

%% Zero-list-alloc Array fast helpers for sunbeam_rt:call_method0..3
fast_arr_join(Arr, undefined) ->
    fast_arr_join(Arr, <<",">>);
fast_arr_join(Arr, SepArg) ->
    Sep = if is_binary(SepArg) -> SepArg; true -> sunbeam_js:to_string(SepArg) end,
    Parts = [
        case E of
            undefined -> <<>>;
            null -> <<>>;
            B when is_binary(B) -> B;
            I when is_integer(I) -> integer_to_binary(I);
            _ -> sunbeam_js:to_string(E)
        end || E <- sunbeam_js:array_to_list(Arr)
    ],
    iolist_to_binary(lists:join(Sep, Parts)).

fast_arr_includes(Arr, Target) ->
    lists:any(fun(E) -> sunbeam_js:same_value_zero(E, Target) end, sunbeam_js:array_to_list(Arr)).

fast_arr_index_of(Arr, Target) ->
    find_eq_index(sunbeam_js:array_to_list(Arr), Target, 0).

fast_arr_slice(Arr, StartArg, EndArg) ->
    List = sunbeam_js:array_to_list(Arr),
    Len = length(List),
    Start = resolve_index(StartArg, Len),
    End = resolve_index(EndArg, Len),
    Sub = if Start >= End -> []; true -> lists:sublist(List, Start + 1, End - Start) end,
    sunbeam_js:new_array(Sub).

%% Zero-list-alloc String fast helpers for sunbeam_rt:call_method0..3
fast_char_code_at(Bin, IdxArg) ->
    Idx = if is_integer(IdxArg) -> IdxArg; true -> trunc(sunbeam_js:to_number_raw(IdxArg)) end,
    if Idx < 0 -> {ts_num, nan};
       true -> utf16_char_code_at(Bin, Idx)
    end.

fast_char_at(Bin, IdxArg) ->
    Idx = if is_integer(IdxArg) -> IdxArg; true -> trunc(sunbeam_js:to_number_raw(IdxArg)) end,
    if Idx < 0 -> <<>>;
       true -> utf16_slice(Bin, Idx, Idx + 1)
    end.

fast_str_slice(Bin, StartArg, EndArg) ->
    Len = utf16_len(Bin),
    Start = resolve_index(StartArg, Len),
    End = resolve_index(EndArg, Len),
    if Start >= End -> <<>>;
       true -> utf16_slice(Bin, Start, End)
    end.

fast_str_index_of(Bin, NeedleArg, FromArg) ->
    Needle = if is_binary(NeedleArg) -> NeedleArg; true -> sunbeam_js:to_string(NeedleArg) end,
    From = if is_integer(FromArg), FromArg >= 0 -> FromArg;
              true -> max(0, trunc(sunbeam_js:to_number_raw(FromArg)))
           end,
    str_index_of(Bin, Needle, From).

fast_str_starts_with(Bin, NeedleArg) ->
    Needle = if is_binary(NeedleArg) -> NeedleArg; true -> sunbeam_js:to_string(NeedleArg) end,
    NLen = byte_size(Needle),
    case Bin of
        <<Needle:NLen/binary, _/binary>> -> true;
        _ -> false
    end.

fast_str_ends_with(Bin, NeedleArg) ->
    Needle = if is_binary(NeedleArg) -> NeedleArg; true -> sunbeam_js:to_string(NeedleArg) end,
    NLen = byte_size(Needle),
    SLen = byte_size(Bin),
    if NLen > SLen -> false;
       true -> binary:part(Bin, SLen - NLen, NLen) =:= Needle
    end.

fast_str_split(Bin, SepArg, unlimited) ->
    str_split(Bin, SepArg, unlimited);
fast_str_split(Bin, SepArg, undefined) ->
    str_split(Bin, SepArg, unlimited);
fast_str_split(Bin, SepArg, LimitArg) ->
    str_split(Bin, SepArg, sunbeam_js:to_uint32(LimitArg)).

%%====================================================================
%% String
%%====================================================================

install_string(GlobalObj, StrProto) ->
    StrCtor = sunbeam_rt:make_native_ctor(fun(This, Args) ->
        Str = case Args of
            [] -> <<>>;
            [{ts_sym, _, undefined}] ->
                case sunbeam_rt:new_target() of
                    undefined -> <<"Symbol()">>;
                    _ -> sunbeam_js:to_string(arg(Args, 0))
                end;
            [{ts_sym, _, Desc}] ->
                case sunbeam_rt:new_target() of
                    undefined -> <<"Symbol(", Desc/binary, ")">>;
                    _ -> sunbeam_js:to_string(arg(Args, 0))
                end;
            [V | _] -> sunbeam_js:to_string(V)
        end,
        case {sunbeam_rt:new_target(), This} of
            {NT, {ts_obj, _}} when NT =/= undefined -> init_boxed_string(This, Str);
            _ -> Str
        end
    end, <<"String">>, 1),
    def_const(StrCtor, <<"prototype">>, StrProto),
    def_prop(StrProto, <<"constructor">>, StrCtor),
    sunbeam_rt:put_state({ctor, string}, StrCtor),

    %% Static methods
    def_fn(StrCtor, <<"fromCharCode">>, 1, fun(_, Args) ->
        Units = [sunbeam_js:to_uint32(A) band 16#FFFF || A <- Args],
        encode_utf16_units_wtf8(Units, [])
    end),
    def_fn(StrCtor, <<"fromCodePoint">>, 1, fun(_, Args) ->
        CPs = lists:map(
            fun(A) ->
                N = sunbeam_js:to_number_raw(A),
                I = trunc(N),
                if I < 0 orelse I > 16#10FFFF orelse I /= N ->
                    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Invalid code point">>));
                true -> I
                end
            end,
            Args
        ),
        unicode:characters_to_binary(CPs)
    end),
    def_fn(StrCtor, <<"raw">>, 1, fun(_, Args) ->
        Template = arg(Args, 0),
        Raw = sunbeam_js:get_prop(Template, <<"raw">>),
        RawList = to_list_like(Raw),
        Subs = case Args of [_ | T] -> T; _ -> [] end,
        string_raw_join(RawList, Subs, [])
    end),

    %% Prototype methods
    def_fn(StrProto, <<"toString">>, 0, fun(This, _) -> unbox_string(This) end),
    def_fn(StrProto, <<"valueOf">>, 0, fun(This, _) -> unbox_string(This) end),
    def_fn(StrProto, <<"charAt">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Idx = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
        if Idx < 0 -> <<>>;
           true -> utf16_slice(S, Idx, Idx + 1)
        end
    end),
    def_fn(StrProto, <<"charCodeAt">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Idx = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
        if Idx < 0 ->
               {ts_num, nan};
           true ->
               utf16_char_code_at(S, Idx)
        end
    end),
    def_fn(StrProto, <<"codePointAt">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Idx = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
        U16 = wtf8_to_utf16(S),
        Len = byte_size(U16) div 2,
        if Idx < 0 orelse Idx >= Len -> undefined;
           true ->
               <<_:Idx/unit:16, CU:16/big-unsigned-integer, Rest/binary>> = U16,
               case CU >= 16#D800 andalso CU =< 16#DBFF of
                   true ->
                       case Rest of
                           <<Lo:16/big-unsigned-integer, _/binary>> when Lo >= 16#DC00, Lo =< 16#DFFF ->
                               16#10000 + ((CU - 16#D800) bsl 10) + (Lo - 16#DC00);
                           _ -> CU
                       end;
                   false -> CU
               end
        end
    end),
    def_fn(StrProto, <<"at">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Len = utf16_len(S),
        Idx = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
        Norm = if Idx < 0 -> Len + Idx; true -> Idx end,
        if Norm < 0 orelse Norm >= Len -> undefined;
           true -> utf16_slice(S, Norm, Norm + 1)
        end
    end),
    def_fn(StrProto, <<"slice">>, 2, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Len = utf16_len(S),
        Start = resolve_index(arg(Args, 0, 0), Len),
        End = resolve_index(arg(Args, 1, Len), Len),
        if Start >= End -> <<>>; true -> utf16_slice(S, Start, End) end
    end),
    def_fn(StrProto, <<"substring">>, 2, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Len = utf16_len(S),
        RawS = max(0, min(Len, trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))))),
        RawE = case arg(Args, 1) of
            undefined -> Len;
            V -> max(0, min(Len, trunc(sunbeam_js:to_number_raw(V))))
        end,
        {Start, End} = if RawS > RawE -> {RawE, RawS}; true -> {RawS, RawE} end,
        utf16_slice(S, Start, End)
    end),
    def_fn(StrProto, <<"substr">>, 2, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Len = utf16_len(S),
        Start = resolve_index(arg(Args, 0, 0), Len),
        Count = case arg(Args, 1) of
            undefined -> Len - Start;
            V -> max(0, trunc(sunbeam_js:to_number_raw(V)))
        end,
        utf16_slice(S, Start, min(Len, Start + Count))
    end),
    def_fn(StrProto, <<"concat">>, 1, fun(This, Args) ->
        lists:foldl(
            fun(A, Acc) -> sunbeam_js:concat_wtf8(Acc, sunbeam_js:to_string(A)) end,
            sunbeam_js:to_string(This),
            Args
        )
    end),
    def_fn(StrProto, <<"toLowerCase">>, 0, fun(This, _) ->
        fast_lowercase(sunbeam_js:to_string(This))
    end),
    def_fn(StrProto, <<"toLocaleLowerCase">>, 0, fun(This, _) ->
        fast_lowercase(sunbeam_js:to_string(This))
    end),
    def_fn(StrProto, <<"toUpperCase">>, 0, fun(This, _) ->
        string:uppercase(sunbeam_js:to_string(This))
    end),
    def_fn(StrProto, <<"toLocaleUpperCase">>, 0, fun(This, _) ->
        string:uppercase(sunbeam_js:to_string(This))
    end),
    def_fn(StrProto, <<"trim">>, 0, fun(This, _) ->
        fast_trim(sunbeam_js:to_string(This), both)
    end),
    def_fn(StrProto, <<"trimStart">>, 0, fun(This, _) ->
        fast_trim(sunbeam_js:to_string(This), leading)
    end),
    def_fn(StrProto, <<"trimLeft">>, 0, fun(This, _) ->
        fast_trim(sunbeam_js:to_string(This), leading)
    end),
    def_fn(StrProto, <<"trimEnd">>, 0, fun(This, _) ->
        fast_trim(sunbeam_js:to_string(This), trailing)
    end),
    def_fn(StrProto, <<"trimRight">>, 0, fun(This, _) ->
        fast_trim(sunbeam_js:to_string(This), trailing)
    end),
    def_fn(StrProto, <<"repeat">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        N = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
        if N < 0 -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Invalid count value">>));
           true -> binary:copy(S, N)
        end
    end),
    def_fn(StrProto, <<"padStart">>, 1, fun(This, Args) ->
        str_pad(sunbeam_js:to_string(This), arg(Args, 0, 0), arg(Args, 1), start)
    end),
    def_fn(StrProto, <<"padEnd">>, 1, fun(This, Args) ->
        str_pad(sunbeam_js:to_string(This), arg(Args, 0, 0), arg(Args, 1), trailing)
    end),
    def_fn(StrProto, <<"indexOf">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Needle = sunbeam_js:to_string(arg(Args, 0)),
        From = max(0, trunc(sunbeam_js:to_number_raw(arg(Args, 1, 0)))),
        str_index_of(S, Needle, From)
    end),
    def_fn(StrProto, <<"lastIndexOf">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Needle = sunbeam_js:to_string(arg(Args, 0)),
        Len = utf16_len(S),
        From = case arg(Args, 1) of
            undefined -> Len;
            V -> max(0, min(Len, trunc(sunbeam_js:to_number_raw(V))))
        end,
        str_last_index_of(S, Needle, From)
    end),
    def_fn(StrProto, <<"includes">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Needle = sunbeam_js:to_string(arg(Args, 0)),
        From = max(0, trunc(sunbeam_js:to_number_raw(arg(Args, 1, 0)))),
        str_index_of(S, Needle, From) =/= -1
    end),
    def_fn(StrProto, <<"startsWith">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Needle = sunbeam_js:to_string(arg(Args, 0)),
        NLen = byte_size(Needle),
        case arg(Args, 1) of
            undefined ->
                case S of
                    <<Needle:NLen/binary, _/binary>> -> true;
                    _ -> false
                end;
            PosArg ->
                Pos = max(0, trunc(sunbeam_js:to_number_raw(PosArg))),
                case Pos of
                    0 ->
                        case S of
                            <<Needle:NLen/binary, _/binary>> -> true;
                            _ -> false
                        end;
                    _ ->
                        Sub = utf16_slice(S, Pos, utf16_len(S)),
                        case Sub of
                            <<Needle:NLen/binary, _/binary>> -> true;
                            _ -> false
                        end
                end
        end
    end),
    def_fn(StrProto, <<"endsWith">>, 1, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Needle = sunbeam_js:to_string(arg(Args, 0)),
        NLen = byte_size(Needle),
        case arg(Args, 1) of
            undefined ->
                SLen = byte_size(S),
                if NLen > SLen -> false;
                   true -> binary:part(S, SLen - NLen, NLen) =:= Needle
                end;
            V ->
                Len = utf16_len(S),
                EndPos = max(0, min(Len, trunc(sunbeam_js:to_number_raw(V)))),
                Sub = utf16_slice(S, 0, EndPos),
                SLen = byte_size(Sub),
                if NLen > SLen -> false;
                   true -> binary:part(Sub, SLen - NLen, NLen) =:= Needle
                end
        end
    end),
    def_fn(StrProto, <<"split">>, 2, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        Sep = arg(Args, 0),
        Limit = case arg(Args, 1) of
            undefined -> unlimited;
            L -> sunbeam_js:to_uint32(L)
        end,
        str_split(S, Sep, Limit)
    end),
    def_fn(StrProto, <<"replace">>, 2, fun(This, Args) ->
        sunbeam_builtins:string_replace(sunbeam_js:to_string(This), arg(Args, 0), arg(Args, 1), false)
    end),
    def_fn(StrProto, <<"replaceAll">>, 2, fun(This, Args) ->
        sunbeam_builtins:string_replace(sunbeam_js:to_string(This), arg(Args, 0), arg(Args, 1), true)
    end),
    def_fn(StrProto, <<"match">>, 1, fun(This, Args) ->
        sunbeam_builtins:string_match(sunbeam_js:to_string(This), arg(Args, 0))
    end),
    def_fn(StrProto, <<"matchAll">>, 1, fun(This, Args) ->
        sunbeam_builtins:string_match_all(sunbeam_js:to_string(This), arg(Args, 0))
    end),
    def_fn(StrProto, <<"search">>, 1, fun(This, Args) ->
        sunbeam_builtins:string_search(sunbeam_js:to_string(This), arg(Args, 0))
    end),
    def_fn(StrProto, <<"normalize">>, 0, fun(This, Args) ->
        S = sunbeam_js:to_string(This),
        case arg(Args, 0, <<"NFC">>) of
            <<"NFC">> -> unicode:characters_to_nfc_binary(S);
            <<"NFD">> -> unicode:characters_to_nfd_binary(S);
            <<"NFKC">> -> unicode:characters_to_nfkc_binary(S);
            <<"NFKD">> -> unicode:characters_to_nfkd_binary(S);
            _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"The normalization form should be one of NFC, NFD, NFKC, NFKD">>))
        end
    end),
    def_fn(StrProto, <<"localeCompare">>, 1, fun(This, Args) ->
        A = sunbeam_js:to_string(This),
        B = sunbeam_js:to_string(arg(Args, 0)),
        if A < B -> -1; A > B -> 1; true -> 0 end
    end),
    IterSym = sunbeam_builtins:well_known_symbol(iterator),
    def_fn(StrProto, IterSym, 0, fun(This, _) ->
        S = sunbeam_js:to_string(This),
        Chars = [<<C/utf8>> || <<C/utf8>> <= S],
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(Chars))
    end),

    def_prop(GlobalObj, <<"String">>, StrCtor),
    ok.

string_raw_join([], _, Acc) -> iolist_to_binary(lists:reverse(Acc));
string_raw_join([R], _, Acc) -> iolist_to_binary(lists:reverse([sunbeam_js:to_string(R) | Acc]));
string_raw_join([R | Rs], [], Acc) -> string_raw_join(Rs, [], [sunbeam_js:to_string(R) | Acc]);
string_raw_join([R | Rs], [Sub | Subs], Acc) ->
    string_raw_join(Rs, Subs, [sunbeam_js:to_string(Sub), sunbeam_js:to_string(R) | Acc]).

encode_utf16_units_wtf8([], Acc) ->
    iolist_to_binary(lists:reverse(Acc));
encode_utf16_units_wtf8([Hi, Lo | Rest], Acc) when Hi >= 16#D800, Hi =< 16#DBFF, Lo >= 16#DC00, Lo =< 16#DFFF ->
    CP = 16#10000 + ((Hi - 16#D800) bsl 10) + (Lo - 16#DC00),
    encode_utf16_units_wtf8(Rest, [<<CP/utf8>> | Acc]);
encode_utf16_units_wtf8([U | Rest], Acc) when U >= 16#D800, U =< 16#DFFF ->
    B2 = 16#A0 + ((U - 16#D800) bsr 6),
    B3 = 16#80 + (U band 16#3F),
    encode_utf16_units_wtf8(Rest, [<<16#ED, B2, B3>> | Acc]);
encode_utf16_units_wtf8([U | Rest], Acc) ->
    encode_utf16_units_wtf8(Rest, [<<U/utf8>> | Acc]).

wtf8_to_utf16(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf16) of
        Res when is_binary(Res) -> Res;
        _ -> wtf8_to_utf16_slow(Bin, [])
    end.

wtf8_to_utf16_slow(<<>>, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
wtf8_to_utf16_slow(<<16#ED, B2, B3, Rest/binary>>, Acc) when B2 >= 16#A0, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF ->
    U = 16#D800 + ((B2 - 16#A0) bsl 6) + (B3 - 16#80),
    wtf8_to_utf16_slow(Rest, [<<U:16/big>> | Acc]);
wtf8_to_utf16_slow(<<CP/utf8, Rest/binary>>, Acc) ->
    Encoded = unicode:characters_to_binary([CP], utf8, utf16),
    wtf8_to_utf16_slow(Rest, [Encoded | Acc]);
wtf8_to_utf16_slow(<<B, Rest/binary>>, Acc) ->
    wtf8_to_utf16_slow(Rest, [<<B:16/big>> | Acc]).

utf16_len(Bin) ->
    sunbeam_js:string_utf16_len(Bin).

utf16_char_code_at(_Bin, Idx) when Idx < 0 ->
    {ts_num, nan};
utf16_char_code_at(Bin, Idx) when byte_size(Bin) >= 64 ->
    case cached_utf16_rep(Bin) of
        ascii ->
            if Idx >= byte_size(Bin) -> {ts_num, nan};
               true -> binary:at(Bin, Idx)
            end;
        {utf16, U16} ->
            Len = byte_size(U16) div 2,
            if Idx >= Len -> {ts_num, nan};
               true ->
                   <<_:Idx/unit:16, CU:16/big-unsigned-integer, _/binary>> = U16,
                   CU
            end
    end;
utf16_char_code_at(Bin, Idx) ->
    try sunbeam_nif:utf16_char_code_at(Bin, Idx) of
        undefined -> {ts_num, nan};
        CU -> CU
    catch
        error:_ ->
            case cached_utf16_rep(Bin) of
                ascii ->
                    if Idx >= byte_size(Bin) -> {ts_num, nan};
                       true -> binary:at(Bin, Idx)
                    end;
                {utf16, U16} ->
                    Len = byte_size(U16) div 2,
                    if Idx >= Len -> {ts_num, nan};
                       true ->
                           <<_:Idx/unit:16, CU:16/big-unsigned-integer, _/binary>> = U16,
                           CU
                    end
            end
    end.

%% 1-slot process-dictionary cache for repeated charCodeAt/slice scans over the
%% same refc binary (e.g. `for (let i = 0; i < s.length; i++) s.charCodeAt(i)`).
%% Refc binary identity (`=:=`) is O(1) pointer equality in ERTS, turning O(N^2)
%% scans into O(N).
cached_utf16_rep(Bin) when byte_size(Bin) >= 64 ->
    case erlang:get('$sunbeam_u16_cache') of
        {CachedBin, Rep} when CachedBin =:= Bin ->
            Rep;
        _ ->
            Rep = case is_ascii_bin(Bin) of
                      true -> ascii;
                      false -> {utf16, wtf8_to_utf16(Bin)}
                  end,
            erlang:put('$sunbeam_u16_cache', {Bin, Rep}),
            Rep
    end;
cached_utf16_rep(Bin) ->
    case is_ascii_bin(Bin) of
        true -> ascii;
        false -> {utf16, wtf8_to_utf16(Bin)}
    end.

utf16_slice(Bin, Start, End) when byte_size(Bin) >= 64 ->
    case cached_utf16_rep(Bin) of
        ascii ->
            Len = byte_size(Bin),
            S = max(0, min(Len, Start)),
            E = max(S, min(Len, End)),
            if S =:= 0, E =:= Len -> Bin;
               S >= E -> <<>>;
               true -> binary:part(Bin, S, E - S)
            end;
        {utf16, U16} ->
            Len = byte_size(U16) div 2,
            S = max(0, min(Len, Start)),
            E = max(S, min(Len, End)),
            Count = E - S,
            if Count =< 0 -> <<>>;
               true ->
                   Slice16 = binary:part(U16, S * 2, Count * 2),
                   case unicode:characters_to_binary(Slice16, {utf16, big}, utf8) of
                       Out when is_binary(Out) -> Out;
                       _ ->
                           Units = [U || <<U:16/big-unsigned-integer>> <= Slice16],
                           encode_utf16_units_wtf8(Units, [])
                   end
            end
    end;
utf16_slice(Bin, Start, End) ->
    try sunbeam_nif:utf16_slice(Bin, Start, End)
    catch
        error:_ ->
            case is_ascii_bin(Bin) of
                true ->
                    Len = byte_size(Bin),
                    S = max(0, min(Len, Start)),
                    E = max(S, min(Len, End)),
                    if S =:= 0, E =:= Len -> Bin;
                       true -> binary:part(Bin, S, E - S)
                    end;
                false ->
                    U16 = wtf8_to_utf16(Bin),
                    Len = byte_size(U16) div 2,
                    S = max(0, min(Len, Start)),
                    E = max(S, min(Len, End)),
                    Count = E - S,
                    Slice16 = binary:part(U16, S * 2, Count * 2),
                    Units = [U || <<U:16/big-unsigned-integer>> <= Slice16],
                    encode_utf16_units_wtf8(Units, [])
            end
    end.

fast_lowercase(Bin) ->
    try
        case sunbeam_nif:is_ascii(Bin) of
            true -> sunbeam_nif:ascii_lowercase(Bin);
            false -> string:lowercase(Bin)
        end
    catch
        error:_ -> string:lowercase(Bin)
    end.

fast_ascii_lowercase(Bin) ->
    try sunbeam_nif:ascii_lowercase(Bin)
    catch
        error:_ -> string:lowercase(Bin)
    end.

is_ascii_bin(Bin) ->
    try sunbeam_nif:is_ascii(Bin)
    catch
        error:_ -> is_ascii_swar(Bin)
    end.

is_ascii_swar(<<W:64/unsigned-integer, Rest/binary>>) ->
    case (W band 16#8080808080808080) of
        0 -> is_ascii_swar(Rest);
        _ -> false
    end;
is_ascii_swar(<<B, Rest/binary>>) when B < 128 ->
    is_ascii_swar(Rest);
is_ascii_swar(<<>>) ->
    true;
is_ascii_swar(_) ->
    false.

str_pad(S, TargetLenArg, PadArg, Side) ->
    TargetLen = trunc(sunbeam_js:to_number_raw(TargetLenArg)),
    CurLen = utf16_len(S),
    if TargetLen =< CurLen -> S;
       true ->
           PadStr = case PadArg of
               undefined -> <<" ">>;
               _ -> sunbeam_js:to_string(PadArg)
           end,
           PadLen = utf16_len(PadStr),
           if PadLen =:= 0 -> S;
              true ->
                  Need = TargetLen - CurLen,
                  Reps = (Need div PadLen) + 1,
                  Filler = utf16_slice(binary:copy(PadStr, Reps), 0, Need),
                  case Side of
                      start -> <<Filler/binary, S/binary>>;
                      trailing -> <<S/binary, Filler/binary>>
                  end
           end
    end.

str_index_of(S, <<>>, From) ->
    min(From, utf16_len(S));
str_index_of(S, Needle, From) ->
    case is_ascii_bin(S) andalso is_ascii_bin(Needle) of
        true ->
            Size = byte_size(S),
            if From > Size -> -1;
               true ->
                   case binary:match(S, Needle, [{scope, {From, Size - From}}]) of
                       nomatch -> -1;
                       {Pos, _} -> Pos
                   end
            end;
        false ->
            U16S = wtf8_to_utf16(S),
            U16N = wtf8_to_utf16(Needle),
            Len = byte_size(U16S) div 2,
            if From > Len -> -1;
               true ->
                   find_u16_aligned(U16S, U16N, From * 2)
            end
    end.

find_u16_aligned(U16S, U16N, ByteOff) ->
    Size = byte_size(U16S),
    case ByteOff > Size of
        true -> -1;
        false ->
            case binary:match(U16S, U16N, [{scope, {ByteOff, Size - ByteOff}}]) of
                nomatch -> -1;
                {Pos, _} when (Pos rem 2) =:= 0 -> Pos div 2;
                {Pos, _} -> find_u16_aligned(U16S, U16N, Pos + 1)
            end
    end.

str_last_index_of(S, <<>>, From) ->
    min(From, utf16_len(S));
str_last_index_of(S, Needle, From) ->
    case is_ascii_bin(S) andalso is_ascii_bin(Needle) of
        true ->
            Size = byte_size(S),
            NLen = byte_size(Needle),
            MaxPos = min(From, Size - NLen),
            if MaxPos < 0 -> -1;
               true -> find_last_bin_match(S, Needle, 0, Size, MaxPos, -1)
            end;
        false ->
            U16S = wtf8_to_utf16(S),
            U16N = wtf8_to_utf16(Needle),
            Matches = [Pos div 2 || {Pos, _} <- binary:matches(U16S, U16N), (Pos rem 2) =:= 0, (Pos div 2) =< From],
            case Matches of
                [] -> -1;
                _ -> lists:last(Matches)
            end
    end.

find_last_bin_match(_S, _Needle, Start, _Size, MaxPos, Best) when Start > MaxPos ->
    Best;
find_last_bin_match(S, Needle, Start, Size, MaxPos, Best) ->
    case binary:match(S, Needle, [{scope, {Start, Size - Start}}]) of
        nomatch -> Best;
        {Pos, _} when Pos =< MaxPos ->
            find_last_bin_match(S, Needle, Pos + 1, Size, MaxPos, Pos);
        _ -> Best
    end.

str_split(S, undefined, _) ->
    sunbeam_js:new_array([S]);
str_split(_, _, 0) ->
    sunbeam_js:new_array();
str_split(S, {ts_regexp, _} = Re, Limit) ->
    sunbeam_builtins:string_split_regexp(S, Re, Limit);
str_split(S, SepVal, Limit) ->
    Sep = sunbeam_js:to_string(SepVal),
    Parts = case Sep of
        <<>> ->
            [<<C/utf8>> || <<C/utf8>> <= S];
        _ ->
            Pat = case persistent_term:get({sunbeam_sp, Sep}, undefined) of
                undefined -> Sep;
                Compiled -> Compiled
            end,
            binary:split(S, Pat, [global])
    end,
    Limited = case Limit of
        unlimited -> Parts;
        N -> lists:sublist(Parts, N)
    end,
    sunbeam_js:new_array(Limited).

fast_trim(<<>>, _Dir) -> <<>>;
fast_trim(Bin, leading) ->
    trim_lead(Bin);
fast_trim(Bin, trailing) ->
    trim_trail(Bin, byte_size(Bin));
fast_trim(Bin, both) ->
    B1 = trim_lead(Bin),
    trim_trail(B1, byte_size(B1)).

trim_lead(<<C, Rest/binary>>) when C =:= $\s; C =:= $\t; C =:= $\n; C =:= $\r; C =:= 11; C =:= 12 ->
    trim_lead(Rest);
trim_lead(<<C, _/binary>> = Bin) when C >= 128 ->
    string:trim(Bin, leading);
trim_lead(Bin) ->
    Bin.

trim_trail(_Bin, 0) -> <<>>;
trim_trail(Bin, Len) ->
    C = binary:at(Bin, Len - 1),
    if
        C =:= $\s; C =:= $\t; C =:= $\n; C =:= $\r; C =:= 11; C =:= 12 ->
            trim_trail(Bin, Len - 1);
        C >= 128 ->
            Sub = if Len =:= byte_size(Bin) -> Bin; true -> binary:part(Bin, 0, Len) end,
            string:trim(Sub, trailing);
        Len =:= byte_size(Bin) ->
            Bin;
        true ->
            binary:part(Bin, 0, Len)
    end.

%%====================================================================
%% Number
%%====================================================================

install_number(GlobalObj, NumProto) ->
    NumCtor = sunbeam_rt:make_native_ctor(fun(This, Args) ->
        Num = case Args of
            [] -> 0;
            [{ts_bigint, I} | _] -> I;
            [V | _] -> sunbeam_js:to_number(V)
        end,
        case {sunbeam_rt:new_target(), This} of
            {NT, {ts_obj, Ref}} when NT =/= undefined ->
                Entry = sunbeam_js:get_heap(Ref),
                sunbeam_js:put_heap(Ref, Entry#{primitive_value => Num}),
                This;
            _ -> Num
        end
    end, <<"Number">>, 1),
    def_const(NumCtor, <<"prototype">>, NumProto),
    def_prop(NumProto, <<"constructor">>, NumCtor),
    sunbeam_rt:put_state({ctor, number}, NumCtor),

    %% Constants
    def_const(NumCtor, <<"MAX_SAFE_INTEGER">>, 9007199254740991),
    def_const(NumCtor, <<"MIN_SAFE_INTEGER">>, -9007199254740991),
    def_const(NumCtor, <<"MAX_VALUE">>, 1.7976931348623157e308),
    def_const(NumCtor, <<"MIN_VALUE">>, 5.0e-324),
    def_const(NumCtor, <<"EPSILON">>, 2.220446049250313e-16),
    def_const(NumCtor, <<"POSITIVE_INFINITY">>, {ts_num, inf}),
    def_const(NumCtor, <<"NEGATIVE_INFINITY">>, {ts_num, neg_inf}),
    def_const(NumCtor, <<"NaN">>, {ts_num, nan}),

    %% Static methods
    def_fn(NumCtor, <<"isNaN">>, 1, fun(_, Args) -> arg(Args, 0) =:= {ts_num, nan} end),
    def_fn(NumCtor, <<"isFinite">>, 1, fun(_, Args) ->
        V = arg(Args, 0),
        is_integer(V) orelse is_float(V)
    end),
    def_fn(NumCtor, <<"isInteger">>, 1, fun(_, Args) ->
        case arg(Args, 0) of
            I when is_integer(I) -> true;
            F when is_float(F) -> trunc(F) == F;
            _ -> false
        end
    end),
    def_fn(NumCtor, <<"isSafeInteger">>, 1, fun(_, Args) ->
        case arg(Args, 0) of
            I when is_integer(I) -> abs(I) =< 9007199254740991;
            F when is_float(F) -> trunc(F) == F andalso abs(trunc(F)) =< 9007199254740991;
            _ -> false
        end
    end),
    def_fn(NumCtor, <<"parseInt">>, 2, fun(_, Args) ->
        sunbeam_builtins:js_parse_int(arg(Args, 0), arg(Args, 1))
    end),
    def_fn(NumCtor, <<"parseFloat">>, 1, fun(_, Args) ->
        sunbeam_builtins:js_parse_float(arg(Args, 0))
    end),

    %% Prototype methods
    def_fn(NumProto, <<"valueOf">>, 0, fun(This, _) -> unbox_number(This) end),
    def_fn(NumProto, <<"toString">>, 1, fun(This, Args) ->
        N = unbox_number(This),
        Radix = case arg(Args, 0) of
            undefined -> 10;
            R -> trunc(sunbeam_js:to_number_raw(R))
        end,
        if Radix < 2 orelse Radix > 36 ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"toString() radix argument must be between 2 and 36">>));
           true ->
               num_to_radix(N, Radix)
        end
    end),
    def_fn(NumProto, <<"toLocaleString">>, 0, fun(This, _) -> sunbeam_js:format_number(unbox_number(This)) end),
    def_fn(NumProto, <<"toFixed">>, 1, fun(This, Args) ->
        Num = unbox_number(This),
        Digits = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
        if Digits < 0 orelse Digits > 100 ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"toFixed() digits argument must be between 0 and 100">>));
           true ->
               case Num of
                   {ts_num, _} -> sunbeam_js:format_number(Num);
                   N when is_number(N) ->
                       float_to_binary(float(N), [{decimals, Digits}])
               end
        end
    end),
    def_fn(NumProto, <<"toPrecision">>, 1, fun(This, Args) ->
        Num = unbox_number(This),
        case arg(Args, 0) of
            undefined -> sunbeam_js:format_number(Num);
            PArg ->
                P = trunc(sunbeam_js:to_number_raw(PArg)),
                if P < 1 orelse P > 100 ->
                    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"toPrecision() argument must be between 1 and 100">>));
                   true ->
                       case Num of
                           {ts_num, _} -> sunbeam_js:format_number(Num);
                           N -> iolist_to_binary(io_lib:format("~.*g", [P, float(N)]))
                       end
                end
        end
    end),
    def_fn(NumProto, <<"toExponential">>, 1, fun(This, Args) ->
        Num = unbox_number(This),
        case Num of
            {ts_num, _} -> sunbeam_js:format_number(Num);
            N ->
                case arg(Args, 0) of
                    undefined -> iolist_to_binary(io_lib:format("~e", [float(N)]));
                    DArg ->
                        D = trunc(sunbeam_js:to_number_raw(DArg)),
                        float_to_binary(float(N), [{scientific, D}])
                end
        end
    end),

    def_prop(GlobalObj, <<"Number">>, NumCtor),
    ok.

num_to_radix({ts_num, _} = N, _Radix) -> sunbeam_js:format_number(N);
num_to_radix(N, 10) -> sunbeam_js:format_number(N);
num_to_radix(I, Radix) when is_integer(I) ->
    fast_ascii_lowercase(integer_to_binary(I, Radix));
num_to_radix(F, Radix) when is_float(F) ->
    case trunc(F) of
        I when I == F -> fast_ascii_lowercase(integer_to_binary(I, Radix));
        _ ->
            Sign = if F < 0 -> <<"-">>; true -> <<>> end,
            AbsF = abs(F),
            IntPart = trunc(AbsF),
            FracPart = AbsF - IntPart,
            IntBin = fast_ascii_lowercase(integer_to_binary(IntPart, Radix)),
            FracBin = frac_to_radix(FracPart, Radix, 16, []),
            <<Sign/binary, IntBin/binary, ".", FracBin/binary>>
    end.

frac_to_radix(F, _Radix, 0, Acc) when F >= 0 -> list_to_binary(lists:reverse(Acc));
frac_to_radix(F, _Radix, _, Acc) when F == 0.0 -> list_to_binary(lists:reverse(Acc));
frac_to_radix(F, Radix, N, Acc) ->
    P = F * Radix,
    D = trunc(P),
    Char = if D < 10 -> $0 + D; true -> $a + (D - 10) end,
    frac_to_radix(P - D, Radix, N - 1, [Char | Acc]).

%%====================================================================
%% Boolean
%%====================================================================

install_boolean(GlobalObj, BoolProto) ->
    BoolCtor = sunbeam_rt:make_native_ctor(fun(This, Args) ->
        B = sunbeam_js:to_bool(arg(Args, 0)),
        case {sunbeam_rt:new_target(), This} of
            {NT, {ts_obj, Ref}} when NT =/= undefined ->
                Entry = sunbeam_js:get_heap(Ref),
                sunbeam_js:put_heap(Ref, Entry#{primitive_value => B}),
                This;
            _ -> B
        end
    end, <<"Boolean">>, 1),
    def_const(BoolCtor, <<"prototype">>, BoolProto),
    def_prop(BoolProto, <<"constructor">>, BoolCtor),
    sunbeam_rt:put_state({ctor, boolean}, BoolCtor),

    def_fn(BoolProto, <<"toString">>, 0, fun(This, _) -> sunbeam_js:to_string(unbox_boolean(This)) end),
    def_fn(BoolProto, <<"valueOf">>, 0, fun(This, _) -> unbox_boolean(This) end),

    def_prop(GlobalObj, <<"Boolean">>, BoolCtor),
    ok.

%%====================================================================
%% Symbol
%%====================================================================

install_symbol(GlobalObj, SymProto) ->
    SymCtor = sunbeam_rt:make_native_fn(fun(_This, Args) ->
        Desc = case arg(Args, 0) of
            undefined -> undefined;
            V -> sunbeam_js:to_string(V)
        end,
        {ts_sym, erlang:unique_integer([positive]), Desc}
    end, <<"Symbol">>, 0),
    def_const(SymCtor, <<"prototype">>, SymProto),
    def_prop(SymProto, <<"constructor">>, SymCtor),
    sunbeam_rt:put_state({ctor, symbol}, SymCtor),

    %% Well-known symbols
    WellKnown = [
        {<<"iterator">>, iterator},
        {<<"asyncIterator">>, async_iterator},
        {<<"toStringTag">>, to_string_tag},
        {<<"toPrimitive">>, to_primitive},
        {<<"hasInstance">>, has_instance},
        {<<"species">>, species},
        {<<"isConcatSpreadable">>, is_concat_spreadable},
        {<<"match">>, match},
        {<<"matchAll">>, match_all},
        {<<"replace">>, replace},
        {<<"search">>, search},
        {<<"split">>, split},
        {<<"unscopables">>, unscopables},
        {<<"dispose">>, dispose},
        {<<"asyncDispose">>, async_dispose}
    ],
    lists:foreach(
        fun({JsName, AtomId}) ->
            def_const(SymCtor, JsName, sunbeam_builtins:well_known_symbol(AtomId))
        end,
        WellKnown
    ),

    def_fn(SymCtor, <<"for">>, 1, fun(_, Args) ->
        Key = sunbeam_js:to_string(arg(Args, 0)),
        {ts_sym, {global, Key}, Key}
    end),
    def_fn(SymCtor, <<"keyFor">>, 1, fun(_, Args) ->
        case arg(Args, 0) of
            {ts_sym, {global, Key}, _} -> Key;
            {ts_sym, _, _} -> undefined;
            _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Argument is not a symbol">>))
        end
    end),

    def_fn(SymProto, <<"toString">>, 0, fun(This, _) ->
        case unbox_symbol(This) of
            {ts_sym, _, undefined} -> <<"Symbol()">>;
            {ts_sym, _, Desc} -> <<"Symbol(", Desc/binary, ")">>
        end
    end),
    def_fn(SymProto, <<"valueOf">>, 0, fun(This, _) -> unbox_symbol(This) end),

    def_prop(GlobalObj, <<"Symbol">>, SymCtor),
    ok.

%%====================================================================
%% BigInt
%%====================================================================

install_bigint(GlobalObj, BigIntProto) ->
    BigIntCtor = sunbeam_rt:make_native_fn(fun(_This, Args) ->
        sunbeam_js:new_bigint(arg(Args, 0))
    end, <<"BigInt">>, 1),
    def_const(BigIntCtor, <<"prototype">>, BigIntProto),
    def_prop(BigIntProto, <<"constructor">>, BigIntCtor),
    sunbeam_rt:put_state({ctor, bigint}, BigIntCtor),

    def_fn(BigIntCtor, <<"asIntN">>, 2, fun(_, Args) ->
        Bits = trunc(sunbeam_js:to_number_raw(arg(Args, 0))),
        {ts_bigint, Val} = sunbeam_js:new_bigint(arg(Args, 1)),
        case Bits of
            0 -> {ts_bigint, 0};
            _ ->
                Mask = (1 bsl Bits) - 1,
                Mod = Val band Mask,
                Half = 1 bsl (Bits - 1),
                Res = if Mod >= Half -> Mod - (1 bsl Bits); true -> Mod end,
                {ts_bigint, Res}
        end
    end),
    def_fn(BigIntCtor, <<"asUintN">>, 2, fun(_, Args) ->
        Bits = trunc(sunbeam_js:to_number_raw(arg(Args, 0))),
        {ts_bigint, Val} = sunbeam_js:new_bigint(arg(Args, 1)),
        Mask = (1 bsl Bits) - 1,
        {ts_bigint, Val band Mask}
    end),

    def_fn(BigIntProto, <<"toString">>, 1, fun(This, Args) ->
        {ts_bigint, I} = unbox_bigint(This),
        Radix = case arg(Args, 0) of
            undefined -> 10;
            R -> trunc(sunbeam_js:to_number_raw(R))
        end,
        string:lowercase(integer_to_binary(I, Radix))
    end),
    def_fn(BigIntProto, <<"valueOf">>, 0, fun(This, _) -> unbox_bigint(This) end),
    def_fn(BigIntProto, <<"toLocaleString">>, 0, fun(This, _) ->
        {ts_bigint, I} = unbox_bigint(This),
        integer_to_binary(I)
    end),

    def_prop(GlobalObj, <<"BigInt">>, BigIntCtor),
    ok.

%%====================================================================
%% Generators & AsyncGenerators Prototypes
%%====================================================================

install_generators() ->
    ObjProto = sunbeam_rt:get_state({proto, object}, null),
    GenProto = sunbeam_js:new_object_with_proto(ObjProto),
    AsyncGenProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, generator}, GenProto),
    sunbeam_rt:put_state({proto, async_generator}, AsyncGenProto),

    IterSym = sunbeam_builtins:well_known_symbol(iterator),
    AsyncIterSym = sunbeam_builtins:well_known_symbol(async_iterator),
    TagSym = sunbeam_builtins:well_known_symbol(to_string_tag),

    def_fn(GenProto, <<"next">>, 1, fun(This, Args) -> sunbeam_rt:gen_next(This, arg(Args, 0)) end),
    def_fn(GenProto, <<"return">>, 1, fun(This, Args) -> sunbeam_rt:gen_return(This, arg(Args, 0)) end),
    def_fn(GenProto, <<"throw">>, 1, fun(This, Args) -> sunbeam_rt:gen_throw(This, arg(Args, 0)) end),
    def_fn(GenProto, IterSym, 0, fun(This, _) -> This end),
    def_const(GenProto, TagSym, <<"Generator">>),

    def_fn(AsyncGenProto, <<"next">>, 1, fun(This, Args) -> sunbeam_rt:gen_next(This, arg(Args, 0)) end),
    def_fn(AsyncGenProto, <<"return">>, 1, fun(This, Args) -> sunbeam_rt:gen_return(This, arg(Args, 0)) end),
    def_fn(AsyncGenProto, <<"throw">>, 1, fun(This, Args) -> sunbeam_rt:gen_throw(This, arg(Args, 0)) end),
    def_fn(AsyncGenProto, AsyncIterSym, 0, fun(This, _) -> This end),
    def_const(AsyncGenProto, TagSym, <<"AsyncGenerator">>),
    ok.

%%====================================================================
%% Math
%%====================================================================

install_math(GlobalObj) ->
    Math = sunbeam_js:new_object(),
    def_const(Math, sunbeam_builtins:well_known_symbol(to_string_tag), <<"Math">>),
    def_const(Math, <<"E">>, 2.718281828459045),
    def_const(Math, <<"LN10">>, 2.302585092994046),
    def_const(Math, <<"LN2">>, 0.6931471805599453),
    def_const(Math, <<"LOG10E">>, 0.4342944819032518),
    def_const(Math, <<"LOG2E">>, 1.4426950408889634),
    def_const(Math, <<"PI">>, 3.141592653589793),
    def_const(Math, <<"SQRT1_2">>, 0.7071067811865476),
    def_const(Math, <<"SQRT2">>, 1.4142135623730951),

    def_fn(Math, <<"abs">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            {ts_num, nan} -> {ts_num, nan};
            {ts_num, _} -> {ts_num, inf};
            N -> abs(N)
        end
    end),
    def_fn(Math, <<"floor">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            {ts_num, _} = S -> S;
            I when is_integer(I) -> I;
            F -> trunc(math:floor(F))
        end
    end),
    def_fn(Math, <<"ceil">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            {ts_num, _} = S -> S;
            I when is_integer(I) -> I;
            F -> trunc(math:ceil(F))
        end
    end),
    def_fn(Math, <<"round">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            {ts_num, _} = S -> S;
            I when is_integer(I) -> I;
            F -> trunc(math:floor(F + 0.5))
        end
    end),
    def_fn(Math, <<"trunc">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            {ts_num, _} = S -> S;
            N -> trunc(N)
        end
    end),
    def_fn(Math, <<"sign">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            {ts_num, nan} -> {ts_num, nan};
            {ts_num, inf} -> 1;
            {ts_num, neg_inf} -> -1;
            N when N > 0 -> 1;
            N when N < 0 -> -1;
            _ -> 0
        end
    end),
    def_fn(Math, <<"sqrt">>, 1, fun(_, Args) -> safe_math1(fun math:sqrt/1, arg(Args, 0)) end),
    def_fn(Math, <<"cbrt">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            {ts_num, _} = S -> S;
            N when N < 0 -> -math:pow(-float(N), 1.0 / 3.0);
            N -> math:pow(float(N), 1.0 / 3.0)
        end
    end),
    def_fn(Math, <<"pow">>, 2, fun(_, Args) -> sunbeam_js:pow(arg(Args, 0), arg(Args, 1)) end),
    def_fn(Math, <<"sin">>, 1, fun(_, Args) -> safe_math1(fun math:sin/1, arg(Args, 0)) end),
    def_fn(Math, <<"cos">>, 1, fun(_, Args) -> safe_math1(fun math:cos/1, arg(Args, 0)) end),
    def_fn(Math, <<"tan">>, 1, fun(_, Args) -> safe_math1(fun math:tan/1, arg(Args, 0)) end),
    def_fn(Math, <<"asin">>, 1, fun(_, Args) -> safe_math1(fun math:asin/1, arg(Args, 0)) end),
    def_fn(Math, <<"acos">>, 1, fun(_, Args) -> safe_math1(fun math:acos/1, arg(Args, 0)) end),
    def_fn(Math, <<"atan">>, 1, fun(_, Args) -> safe_math1(fun math:atan/1, arg(Args, 0)) end),
    def_fn(Math, <<"atan2">>, 2, fun(_, Args) ->
        Y = sunbeam_js:to_number(arg(Args, 0)),
        X = sunbeam_js:to_number(arg(Args, 1)),
        case {Y, X} of
            {{ts_num, nan}, _} -> {ts_num, nan};
            {_, {ts_num, nan}} -> {ts_num, nan};
            _ when is_number(Y), is_number(X) -> math:atan2(float(Y), float(X));
            _ -> {ts_num, nan}
        end
    end),
    def_fn(Math, <<"sinh">>, 1, fun(_, Args) -> safe_math1(fun math:sinh/1, arg(Args, 0)) end),
    def_fn(Math, <<"cosh">>, 1, fun(_, Args) -> safe_math1(fun math:cosh/1, arg(Args, 0)) end),
    def_fn(Math, <<"tanh">>, 1, fun(_, Args) -> safe_math1(fun math:tanh/1, arg(Args, 0)) end),
    def_fn(Math, <<"asinh">>, 1, fun(_, Args) -> safe_math1(fun math:asinh/1, arg(Args, 0)) end),
    def_fn(Math, <<"acosh">>, 1, fun(_, Args) -> safe_math1(fun math:acosh/1, arg(Args, 0)) end),
    def_fn(Math, <<"atanh">>, 1, fun(_, Args) -> safe_math1(fun math:atanh/1, arg(Args, 0)) end),
    def_fn(Math, <<"exp">>, 1, fun(_, Args) -> safe_math1(fun math:exp/1, arg(Args, 0)) end),
    def_fn(Math, <<"expm1">>, 1, fun(_, Args) ->
        case safe_math1(fun math:exp/1, arg(Args, 0)) of
            {ts_num, _} = S -> S;
            V -> V - 1.0
        end
    end),
    def_fn(Math, <<"log">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            N when is_number(N), N == 0 -> {ts_num, neg_inf};
            {ts_num, inf} -> {ts_num, inf};
            V -> safe_math1(fun math:log/1, V)
        end
    end),
    def_fn(Math, <<"log10">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            N when is_number(N), N == 0 -> {ts_num, neg_inf};
            {ts_num, inf} -> {ts_num, inf};
            V -> safe_math1(fun math:log10/1, V)
        end
    end),
    def_fn(Math, <<"log2">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            N when is_number(N), N == 0 -> {ts_num, neg_inf};
            {ts_num, inf} -> {ts_num, inf};
            V -> safe_math1(fun math:log2/1, V)
        end
    end),
    def_fn(Math, <<"log1p">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            N when is_number(N), N == -1 -> {ts_num, neg_inf};
            N when is_number(N), N > -1 -> math:log(1.0 + float(N));
            {ts_num, inf} -> {ts_num, inf};
            _ -> {ts_num, nan}
        end
    end),
    def_fn(Math, <<"random">>, 0, fun(_, _) -> rand:uniform() end),
    def_fn(Math, <<"max">>, 2, fun(_, Args) ->
        Nums = [sunbeam_js:to_number(A) || A <- Args],
        math_max(Nums, {ts_num, neg_inf})
    end),
    def_fn(Math, <<"min">>, 2, fun(_, Args) ->
        Nums = [sunbeam_js:to_number(A) || A <- Args],
        math_min(Nums, {ts_num, inf})
    end),
    def_fn(Math, <<"hypot">>, 2, fun(_, Args) ->
        SumSq = lists:foldl(
            fun(A, Acc) ->
                case {Acc, sunbeam_js:to_number(A)} of
                    {{ts_num, inf}, _} -> {ts_num, inf};
                    {_, {ts_num, inf}} -> {ts_num, inf};
                    {_, {ts_num, neg_inf}} -> {ts_num, inf};
                    {{ts_num, nan}, _} -> {ts_num, nan};
                    {_, {ts_num, nan}} -> {ts_num, nan};
                    {S, N} -> S + float(N) * float(N)
                end
            end,
            0.0,
            Args
        ),
        case SumSq of
            {ts_num, _} = Special -> Special;
            S -> math:sqrt(S)
        end
    end),
    def_fn(Math, <<"imul">>, 2, fun(_, Args) ->
        A = sunbeam_js:to_int32(arg(Args, 0)),
        B = sunbeam_js:to_int32(arg(Args, 1)),
        sunbeam_js:to_int32(A * B)
    end),
    def_fn(Math, <<"clz32">>, 1, fun(_, Args) ->
        N = sunbeam_js:to_uint32(arg(Args, 0)),
        clz32(N, 32)
    end),
    def_fn(Math, <<"fround">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number(arg(Args, 0)) of
            {ts_num, _} = S -> S;
            N ->
                <<F32:32/float>> = <<(float(N)):32/float>>,
                F32
        end
    end),

    def_prop(GlobalObj, <<"Math">>, Math),
    ok.

safe_math1(Fun, Val) ->
    case sunbeam_js:to_number(Val) of
        {ts_num, _} -> {ts_num, nan};
        N ->
            try Fun(float(N))
            catch error:badarith -> {ts_num, nan}
            end
    end.

math_max([], Acc) -> Acc;
math_max([{ts_num, nan} | _], _) -> {ts_num, nan};
math_max([H | T], Acc) ->
    Next = case sunbeam_js:gt(H, Acc) of true -> H; false -> Acc end,
    math_max(T, Next).

math_min([], Acc) -> Acc;
math_min([{ts_num, nan} | _], _) -> {ts_num, nan};
math_min([H | T], Acc) ->
    Next = case sunbeam_js:lt(H, Acc) of true -> H; false -> Acc end,
    math_min(T, Next).

clz32(0, Acc) -> Acc;
clz32(N, _Acc) ->
    clz32_loop(N, 31, 0).

clz32_loop(_N, -1, C) -> C;
clz32_loop(N, Bit, C) ->
    case (N bsr Bit) band 1 of
        1 -> C;
        0 -> clz32_loop(N, Bit - 1, C + 1)
    end.

lookup_accessor(null, _Key, _Which) ->
    undefined;
lookup_accessor(undefined, _Key, _Which) ->
    undefined;
lookup_accessor(Obj, Key, Which) ->
    case sunbeam_js:is_object_like(Obj) of
        false ->
            undefined;
        true ->
            WhichKey = case Which of get -> <<"get">>; set -> <<"set">> end,
            case sunbeam_js:get_own_property_descriptor(Obj, Key) of
                undefined ->
                    lookup_accessor(sunbeam_js:get_proto(Obj), Key, Which);
                DescObj ->
                    case sunbeam_js:get_prop(DescObj, WhichKey) of
                        undefined -> undefined;
                        Fn -> Fn
                    end
            end
    end.
