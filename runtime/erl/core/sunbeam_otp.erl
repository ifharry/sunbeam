%%%-------------------------------------------------------------------
%%% @doc Dynamic "otp:<module>" bindings for ALL Erlang/OTP 29 libraries
%%% and compiled `.erl` extern modules, with bidirectional JS <-> Erlang
%%% term marshaling and JS closure <-> Erlang fun callback wrapping.
%%%-------------------------------------------------------------------
-module(sunbeam_otp).

-export([
    import_otp/1,
    import_extern/1,
    to_erlang/1,
    from_erlang/1,
    to_erlang_disterl/1,
    from_erlang_disterl/1,
    wrap_js_fun/2,
    interop_module/0,
    list_otp_modules/0
]).

%%====================================================================
%% Public Module Import API
%%====================================================================

import_otp(interop) ->
    case sunbeam_rt:get_state({otp_mod, interop}) of
        {ok, ModObj} -> ModObj;
        undefined ->
            ModObj = interop_module(),
            sunbeam_rt:put_state({otp_mod, interop}, ModObj),
            ModObj
    end;
import_otp(ModAtom) when is_atom(ModAtom) ->
    load_and_wrap_module(ModAtom, otp).

import_extern(ModAtom) when is_atom(ModAtom) ->
    load_and_wrap_module(ModAtom, extern).

load_and_wrap_module(ModAtom, Kind) ->
    CacheKey = {otp_mod, ModAtom},
    case sunbeam_rt:get_state(CacheKey) of
        {ok, ModObj} ->
            ModObj;
        undefined ->
            case code:ensure_loaded(ModAtom) of
                {module, ModAtom} ->
                    ModObj = build_module_object(ModAtom, Kind),
                    sunbeam_rt:put_state(CacheKey, ModObj),
                    ModObj;
                {error, Reason} ->
                    Msg = iolist_to_binary(io_lib:format(
                        "Cannot load ~p module '~p': ~p", [Kind, ModAtom, Reason]
                    )),
                    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"Error">>, Msg))
            end
    end.

build_module_object(ModAtom, _Kind) ->
    Exports = ModAtom:module_info(exports),
    Grouped = group_exports(Exports, #{}),
    ModObj = sunbeam_js:new_object(),
    maps:foreach(
        fun(FunAtom, Arities) ->
            case FunAtom of
                module_info -> ok;
                _ ->
                    NameBin = atom_to_binary(FunAtom, utf8),
                    MinArity = lists:min(Arities),
                    JsFn = sunbeam_rt:make_native_fn(
                        fun(_This, Args) ->
                            invoke_erlang_export(ModAtom, FunAtom, Arities, Args)
                        end,
                        NameBin,
                        MinArity
                    ),
                    sunbeam_js:set_prop(ModObj, NameBin, JsFn)
            end
        end,
        Grouped
    ),
    %% Add interop helpers to otp:erlang without overwriting existing BIFs
    case ModAtom of
        erlang -> attach_erlang_helpers(ModObj);
        _ -> ok
    end,
    %% Expose default export pointing to module object itself for ESM/CJS convenience
    sunbeam_js:define_property(ModObj, <<"default">>, #{
        value => ModObj, writable => true, enumerable => false, configurable => true
    }),
    ModObj.

group_exports([], Acc) -> Acc;
group_exports([{Fun, Arity} | Rest], Acc) ->
    List = maps:get(Fun, Acc, []),
    group_exports(Rest, Acc#{Fun => [Arity | List]}).

invoke_erlang_export(ModAtom, FunAtom, Arities, JsArgs) ->
    Arity = length(JsArgs),
    case lists:member(Arity, Arities) of
        false ->
            Msg = iolist_to_binary(io_lib:format(
                "Undefined function ~p:~p/~p (available arities: ~p)",
                [ModAtom, FunAtom, Arity, lists:sort(Arities)]
            )),
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, Msg));
        true ->
            ErlArgs = marshal_call_args(ModAtom, FunAtom, Arity, JsArgs),
            try
                Res = erlang:apply(ModAtom, FunAtom, ErlArgs),
                from_erlang(Res)
            catch
                throw:{ts_throw, _} = JsErr ->
                    erlang:throw(JsErr);
                Class:Reason:Stack ->
                    sunbeam_rt:throw_js(sunbeam_rt:catch_error(Class, Reason, Stack))
            end
    end.

%% Marshal call arguments, supplying expected callback arity hints for
%% common higher-order OTP functions when JS callbacks have 0 declared arity
%% (e.g. rest params or variadic wrappers).
marshal_call_args(Mod, Fun, Arity, JsArgs) ->
    {Mapped, _} = lists:mapfoldl(
        fun(Arg, Idx) ->
            Marshaled = case Arg of
                {ts_fn, _} ->
                    Hint = callback_arity_hint(Mod, Fun, Arity, Idx),
                    EffArity = case Hint of
                        none -> js_fn_arity(Arg);
                        H -> H
                    end,
                    wrap_js_fun(Arg, EffArity);
                {ts_fast_fn, _, _, _, _} ->
                    Hint = callback_arity_hint(Mod, Fun, Arity, Idx),
                    EffArity = case Hint of
                        none -> js_fn_arity(Arg);
                        H -> H
                    end,
                    wrap_js_fun(Arg, EffArity);
                _ ->
                    to_erlang(Arg)
            end,
            {Marshaled, Idx + 1}
        end,
        0,
        JsArgs
    ),
    Mapped.

callback_arity_hint(lists, map, 2, 0) -> 1;
callback_arity_hint(lists, flatmap, 2, 0) -> 1;
callback_arity_hint(lists, filter, 2, 0) -> 1;
callback_arity_hint(lists, filtermap, 2, 0) -> 1;
callback_arity_hint(lists, foreach, 2, 0) -> 1;
callback_arity_hint(lists, any, 2, 0) -> 1;
callback_arity_hint(lists, all, 2, 0) -> 1;
callback_arity_hint(lists, partition, 2, 0) -> 1;
callback_arity_hint(lists, takewhile, 2, 0) -> 1;
callback_arity_hint(lists, dropwhile, 2, 0) -> 1;
callback_arity_hint(lists, splitwith, 2, 0) -> 1;
callback_arity_hint(lists, search, 2, 0) -> 1;
callback_arity_hint(lists, sort, 2, 0) -> 2;
callback_arity_hint(lists, usort, 2, 0) -> 2;
callback_arity_hint(lists, foldl, 3, 0) -> 2;
callback_arity_hint(lists, foldr, 3, 0) -> 2;
callback_arity_hint(lists, mapfoldl, 3, 0) -> 2;
callback_arity_hint(lists, mapfoldr, 3, 0) -> 2;
callback_arity_hint(lists, zipwith, 3, 0) -> 2;
callback_arity_hint(lists, zipwith3, 4, 0) -> 3;
callback_arity_hint(maps, map, 2, 0) -> 2;
callback_arity_hint(maps, filter, 2, 0) -> 2;
callback_arity_hint(maps, filtermap, 2, 0) -> 2;
callback_arity_hint(maps, foreach, 2, 0) -> 2;
callback_arity_hint(maps, fold, 3, 0) -> 3;
callback_arity_hint(maps, groups_from_list, 2, 0) -> 1;
callback_arity_hint(maps, groups_from_list, 3, 0) -> 1;
callback_arity_hint(maps, groups_from_list, 3, 1) -> 1;
callback_arity_hint(erlang, spawn, 1, 0) -> 0;
callback_arity_hint(erlang, spawn_link, 1, 0) -> 0;
callback_arity_hint(erlang, spawn_monitor, 1, 0) -> 0;
callback_arity_hint(timer, tc, 1, 0) -> 0;
callback_arity_hint(timer, tc, 2, 0) -> 0;
callback_arity_hint(_, _, _, _) -> none.

js_fn_arity({ts_fast_fn, _, _, _, Arity}) when is_integer(Arity), Arity >= 0 ->
    Arity;
js_fn_arity({ts_fn, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{arity := A} when is_integer(A), A >= 0 -> A;
        _ -> 1
    end.

%%====================================================================
%% Special "otp:interop" Module
%%====================================================================

interop_module() ->
    Obj = sunbeam_js:new_object(),
    Add = fun(Name, Arity, Fun) ->
        Fn = sunbeam_rt:make_native_fn(Fun, Name, Arity),
        sunbeam_js:set_prop(Obj, Name, Fn)
    end,

    Add(<<"atom">>, 1, fun(_, Args) ->
        Val = sunbeam_rt:arg_at(Args, 0),
        case Val of
            {ts_otp_atom, _} -> Val;
            A when is_atom(A) -> {ts_otp_atom, A};
            _ -> {ts_otp_atom, binary_to_atom(sunbeam_js:to_string(Val), utf8)}
        end
    end),
    Add(<<"tuple">>, 0, fun(_, Args) ->
        {ts_otp_tuple, list_to_tuple([to_erlang(A) || A <- Args])}
    end),
    Add(<<"charlist">>, 1, fun(_, Args) ->
        S = sunbeam_js:to_string(sunbeam_rt:arg_at(Args, 0)),
        {ts_otp_charlist, unicode:characters_to_list(S)}
    end),
    Add(<<"binary">>, 1, fun(_, Args) ->
        Val = sunbeam_rt:arg_at(Args, 0),
        Bin = case Val of
            B when is_binary(B) -> B;
            {ts_otp_bin, B} -> B;
            {ts_buf, _} -> sunbeam_builtins:buf_bytes(Val);
            {ts_typed_arr, _} -> sunbeam_builtins:buf_bytes(Val);
            {ts_arr, _} -> list_to_binary([sunbeam_js:to_int32(E) band 16#FF || E <- sunbeam_js:array_to_list(Val)]);
            _ -> sunbeam_js:to_string(Val)
        end,
        {ts_otp_bin, Bin}
    end),
    Add(<<"list">>, 0, fun(_, Args) ->
        {ts_otp_list, [to_erlang(A) || A <- Args]}
    end),
    Add(<<"isTuple">>, 1, fun(_, Args) ->
        case sunbeam_rt:arg_at(Args, 0) of
            {ts_otp_tuple, _} -> true;
            _ -> false
        end
    end),
    Add(<<"isAtom">>, 1, fun(_, Args) ->
        case sunbeam_rt:arg_at(Args, 0) of
            {ts_otp_atom, _} -> true;
            _ -> false
        end
    end),
    Add(<<"isPid">>, 1, fun(_, Args) -> is_pid(sunbeam_rt:arg_at(Args, 0)) end),
    Add(<<"isRef">>, 1, fun(_, Args) -> is_reference(sunbeam_rt:arg_at(Args, 0)) end),
    Add(<<"isPort">>, 1, fun(_, Args) -> is_port(sunbeam_rt:arg_at(Args, 0)) end),
    Add(<<"isBinary">>, 1, fun(_, Args) ->
        case sunbeam_rt:arg_at(Args, 0) of
            {ts_otp_bin, _} -> true;
            B when is_binary(B) -> true;
            _ -> false
        end
    end),
    Add(<<"toErlang">>, 1, fun(_, Args) ->
        to_erlang(sunbeam_rt:arg_at(Args, 0))
    end),
    Add(<<"fromErlang">>, 1, fun(_, Args) ->
        from_erlang(sunbeam_rt:arg_at(Args, 0))
    end),
    Add(<<"self">>, 0, fun(_, _) -> self() end),
    Add(<<"send">>, 2, fun(_, Args) ->
        Dest = to_erlang(sunbeam_rt:arg_at(Args, 0)),
        Msg = to_erlang(sunbeam_rt:arg_at(Args, 1)),
        sunbeam_rt:escape_req_arena(),
        Dest ! Msg,
        sunbeam_rt:arg_at(Args, 1)
    end),
    Add(<<"receive">>, 1, fun(_, Args) ->
        case sunbeam_rt:arg_at(Args, 0) of
            undefined ->
                receive
                    Msg -> from_erlang(Msg)
                end;
            TimeoutVal ->
                Timeout = max(0, trunc(sunbeam_js:to_number_raw(TimeoutVal))),
                receive
                    Msg -> from_erlang(Msg)
                after Timeout ->
                    undefined
                end
        end
    end),
    Add(<<"spawn">>, 1, fun(_, Args) ->
        sunbeam_rt:escape_req_arena(),
        Fn = sunbeam_rt:arg_at(Args, 0),
        spawn(fun() -> sunbeam_rt:call(Fn, undefined, []) end)
    end),
    Add(<<"spawnLink">>, 1, fun(_, Args) ->
        sunbeam_rt:escape_req_arena(),
        Fn = sunbeam_rt:arg_at(Args, 0),
        spawn_link(fun() -> sunbeam_rt:call(Fn, undefined, []) end)
    end),
    Add(<<"makeRef">>, 0, fun(_, _) -> erlang:make_ref() end),
    Add(<<"listModules">>, 0, fun(_, _) ->
        sunbeam_js:new_array(list_otp_modules())
    end),

    sunbeam_js:define_property(Obj, <<"default">>, #{
        value => Obj, writable => true, enumerable => false, configurable => true
    }),
    Obj.

attach_erlang_helpers(ErlModObj) ->
    Interop = interop_module(),
    ExtraNames = [
        <<"atom">>, <<"tuple">>, <<"charlist">>, <<"binary">>, <<"list">>,
        <<"isTuple">>, <<"isAtom">>, <<"isPid">>, <<"isRef">>,
        <<"toErlang">>, <<"fromErlang">>, <<"receive">>, <<"listModules">>
    ],
    lists:foreach(
        fun(Name) ->
            case sunbeam_js:has_own_prop(ErlModObj, Name) of
                true -> ok;
                false -> sunbeam_js:set_prop(ErlModObj, Name, sunbeam_js:get_prop(Interop, Name))
            end
        end,
        ExtraNames
    ),
    ok.

list_otp_modules() ->
    Paths = code:get_path(),
    ModSet = lists:foldl(
        fun(Dir, Acc) ->
            case file:list_dir(Dir) of
                {ok, Files} ->
                    lists:foldl(
                        fun(File, A) ->
                            case filename:extension(File) of
                                ".beam" ->
                                    Base = list_to_binary(filename:rootname(File, ".beam")),
                                    A#{Base => true};
                                _ ->
                                    A
                            end
                        end,
                        Acc,
                        Files
                    );
                {error, _} ->
                    Acc
            end
        end,
        #{},
        Paths
    ),
    lists:sort(maps:keys(ModSet)).

%%====================================================================
%% JS <-> Erlang Term Marshaling
%%====================================================================

to_erlang(N) when is_integer(N); is_float(N) -> N;
to_erlang(true) -> true;
to_erlang(false) -> false;
to_erlang(null) -> null;
to_erlang(undefined) -> undefined;
to_erlang({ts_num, nan}) -> nan;
to_erlang({ts_num, inf}) -> infinity;
to_erlang({ts_num, neg_inf}) -> neg_infinity;
to_erlang(B) when is_binary(B) -> B;
to_erlang({ts_bigint, I}) -> I;
to_erlang({ts_otp_atom, A}) -> A;
to_erlang({ts_otp_tuple, T}) -> T;
to_erlang({ts_otp_charlist, L}) -> L;
to_erlang({ts_otp_bin, B}) -> B;
to_erlang({ts_otp_list, L}) -> L;
to_erlang({ts_arr, _} = Arr) ->
    [to_erlang(E) || E <- sunbeam_js:array_to_list(Arr)];
to_erlang({ts_buf, _} = Buf) ->
    sunbeam_builtins:buf_bytes(Buf);
to_erlang({ts_typed_arr, _} = TA) ->
    sunbeam_builtins:buf_bytes(TA);
to_erlang({ts_fn, _} = Fn) ->
    wrap_js_fun(Fn, js_fn_arity(Fn));
to_erlang({ts_fast_fn, _, _, _, _} = Fn) ->
    wrap_js_fun(Fn, js_fn_arity(Fn));
to_erlang({ts_map, Ref}) ->
    #{items := Items} = sunbeam_js:get_heap(Ref),
    maps:fold(
        fun(_, {K, V}, Acc) -> Acc#{to_erlang(K) => to_erlang(V)} end,
        #{},
        Items
    );
to_erlang({ts_set, Ref}) ->
    #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
    [to_erlang(maps:get(NK, Items)) || NK <- Order];
to_erlang({ts_obj, _} = Obj) ->
    Keys = sunbeam_js:own_enumerable_keys(Obj),
    lists:foldl(
        fun(K, Acc) ->
            Acc#{K => to_erlang(sunbeam_js:get_prop(Obj, K))}
        end,
        #{},
        Keys
    );
to_erlang(Pid) when is_pid(Pid) -> Pid;
to_erlang(Ref) when is_reference(Ref) -> Ref;
to_erlang(Port) when is_port(Port) -> Port;
to_erlang(Other) -> Other.

from_erlang(N) when is_integer(N); is_float(N) -> N;
from_erlang(true) -> true;
from_erlang(false) -> false;
from_erlang(null) -> null;
from_erlang(undefined) -> undefined;
from_erlang(A) when is_atom(A) -> {ts_otp_atom, A};
from_erlang(B) when is_binary(B) ->
    case unicode:characters_to_binary(B, utf8) of
        B -> B;
        _ -> {ts_otp_bin, B}
    end;
from_erlang(L) when is_list(L) ->
    case is_proper_list(L) of
        true -> sunbeam_js:new_array([from_erlang(E) || E <- L]);
        false -> {ts_otp_list, L}
    end;
from_erlang(M) when is_map(M) ->
    Pairs = [{erl_key_to_js(K), from_erlang(V)} || {K, V} <- maps:to_list(M)],
    sunbeam_js:new_object(Pairs);
from_erlang(T) when is_tuple(T) ->
    {ts_otp_tuple, T};
from_erlang(Pid) when is_pid(Pid) -> Pid;
from_erlang(Ref) when is_reference(Ref) -> Ref;
from_erlang(Port) when is_port(Port) -> Port;
from_erlang(Fun) when is_function(Fun) ->
    {arity, Arity} = erlang:fun_info(Fun, arity),
    sunbeam_rt:make_native_fn(
        fun(_This, JsArgs) ->
            ErlArgs = [to_erlang(A) || A <- JsArgs],
            from_erlang(erlang:apply(Fun, ErlArgs))
        end,
        <<"erl_fun">>,
        Arity
    );
from_erlang(Other) -> Other.

is_proper_list([]) -> true;
is_proper_list([_ | T]) -> is_proper_list(T);
is_proper_list(_) -> false.

erl_key_to_js(K) when is_binary(K) -> K;
erl_key_to_js(K) when is_atom(K) -> atom_to_binary(K, utf8);
erl_key_to_js(K) when is_integer(K) -> integer_to_binary(K);
erl_key_to_js(K) -> iolist_to_binary(io_lib:format("~p", [K])).

%%====================================================================
%% Distributed Erlang (disterl) Wire Marshaling (ZERO local ETS refs!)
%%====================================================================

to_erlang_disterl(Val) ->
    to_disterl(Val, #{}).

to_disterl(N, _Seen) when is_integer(N); is_float(N) -> N;
to_disterl(true, _Seen) -> true;
to_disterl(false, _Seen) -> false;
to_disterl(null, _Seen) -> null;
to_disterl(undefined, _Seen) -> undefined;
to_disterl(B, _Seen) when is_binary(B) -> B;
to_disterl(Pid, _Seen) when is_pid(Pid) -> Pid;
to_disterl(Ref, _Seen) when is_reference(Ref) -> Ref;
to_disterl(Port, _Seen) when is_port(Port) -> Port;
to_disterl({ts_num, Special}, _Seen) -> {sunbeam_wire_num, Special};
to_disterl({ts_bigint, I}, _Seen) -> {sunbeam_wire_bigint, I};
to_disterl({ts_otp_atom, A}, _Seen) -> A;
to_disterl({ts_otp_charlist, L}, _Seen) -> L;
to_disterl({ts_otp_bin, B}, _Seen) -> {sunbeam_wire_bin, B};
to_disterl({ts_otp_tuple, T}, Seen) ->
    list_to_tuple([to_disterl(E, Seen) || E <- tuple_to_list(T)]);
to_disterl({ts_otp_list, L}, _Seen) -> L;
to_disterl({ts_buf, _} = Buf, _Seen) ->
    {sunbeam_wire_buf, sunbeam_builtins:buf_bytes(Buf)};
to_disterl({ts_typed_arr, _} = TA, _Seen) ->
    {sunbeam_wire_buf, sunbeam_builtins:buf_bytes(TA)};
to_disterl({ts_date, Ref}, _Seen) ->
    #{ms := Ms} = sunbeam_js:get_heap(Ref),
    {sunbeam_wire_date, Ms};
to_disterl({ts_err, Ref}, _Seen) ->
    #{name := Name, message := Msg} = sunbeam_js:get_heap(Ref),
    {sunbeam_wire_err, Name, Msg};
to_disterl({ts_arr, Ref} = Arr, Seen) ->
    check_disterl_cycle(Ref, Seen),
    Seen1 = Seen#{Ref => true},
    [to_disterl(E, Seen1) || E <- sunbeam_js:array_to_list(Arr)];
to_disterl({ts_map, Ref}, Seen) ->
    check_disterl_cycle(Ref, Seen),
    Seen1 = Seen#{Ref => true},
    #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
    Entries = [
        begin
            {K, V} = maps:get(NK, Items),
            {to_disterl(K, Seen1), to_disterl(V, Seen1)}
        end || NK <- Order
    ],
    {sunbeam_wire_map, Entries};
to_disterl({ts_set, Ref}, Seen) ->
    check_disterl_cycle(Ref, Seen),
    Seen1 = Seen#{Ref => true},
    #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
    {sunbeam_wire_set, [to_disterl(maps:get(NK, Items), Seen1) || NK <- Order]};
to_disterl({ts_obj, Ref} = Obj, Seen) ->
    check_disterl_cycle(Ref, Seen),
    Seen1 = Seen#{Ref => true},
    Keys = sunbeam_js:own_enumerable_keys(Obj),
    lists:foldl(
        fun(K, Acc) ->
            case sunbeam_js:get_prop(Obj, K) of
                {ts_fn, _} -> Acc;
                {ts_fast_fn, _, _, _, _} -> Acc;
                V -> Acc#{K => to_disterl(V, Seen1)}
            end
        end,
        #{},
        Keys
    );
to_disterl({ts_fn, _}, _Seen) ->
    undefined;
to_disterl({ts_fast_fn, _, _, _, _}, _Seen) ->
    undefined;
to_disterl(Other, _Seen) ->
    Other.

check_disterl_cycle(Ref, Seen) ->
    case maps:is_key(Ref, Seen) of
        true ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot serialize circular structure across BEAM nodes">>));
        false ->
            ok
    end.

from_erlang_disterl(N) when is_integer(N); is_float(N) -> N;
from_erlang_disterl(true) -> true;
from_erlang_disterl(false) -> false;
from_erlang_disterl(null) -> null;
from_erlang_disterl(undefined) -> undefined;
from_erlang_disterl(Pid) when is_pid(Pid) -> Pid;
from_erlang_disterl(Ref) when is_reference(Ref) -> Ref;
from_erlang_disterl(Port) when is_port(Port) -> Port;
from_erlang_disterl({sunbeam_wire_num, S}) -> {ts_num, S};
from_erlang_disterl({sunbeam_wire_bigint, I}) -> {ts_bigint, I};
from_erlang_disterl({sunbeam_wire_bin, B}) -> {ts_otp_bin, B};
from_erlang_disterl({sunbeam_wire_buf, Bin}) ->
    case code:ensure_loaded(sunbeam_node_buffer) of
        {module, sunbeam_node_buffer} -> sunbeam_node_buffer:from_binary(Bin);
        _ -> sunbeam_builtins:typed_array_new(uint8, Bin)
    end;
from_erlang_disterl({sunbeam_wire_date, Ms}) ->
    sunbeam_builtins:make_date(Ms);
from_erlang_disterl({sunbeam_wire_err, Name, Msg}) ->
    sunbeam_rt:make_error(Name, Msg);
from_erlang_disterl({sunbeam_wire_map, Entries}) ->
    MapCtor = sunbeam_rt:get_global(<<"Map">>),
    M = sunbeam_rt:construct(MapCtor, []),
    lists:foreach(
        fun({K, V}) ->
            sunbeam_rt:call_method(M, <<"set">>, [from_erlang_disterl(K), from_erlang_disterl(V)])
        end,
        Entries
    ),
    M;
from_erlang_disterl({sunbeam_wire_set, Items}) ->
    SetCtor = sunbeam_rt:get_global(<<"Set">>),
    S = sunbeam_rt:construct(SetCtor, []),
    lists:foreach(
        fun(V) -> sunbeam_rt:call_method(S, <<"add">>, [from_erlang_disterl(V)]) end,
        Items
    ),
    S;
from_erlang_disterl(A) when is_atom(A) ->
    atom_to_binary(A, utf8);
from_erlang_disterl(B) when is_binary(B) ->
    case unicode:characters_to_binary(B, utf8) of
        B -> B;
        _ -> {ts_otp_bin, B}
    end;
from_erlang_disterl(L) when is_list(L) ->
    case is_proper_list(L) of
        true -> sunbeam_js:new_array([from_erlang_disterl(E) || E <- L]);
        false -> {ts_otp_list, L}
    end;
from_erlang_disterl(M) when is_map(M) ->
    Pairs = [{erl_key_to_js(K), from_erlang_disterl(V)} || {K, V} <- maps:to_list(M)],
    sunbeam_js:new_object(Pairs);
from_erlang_disterl(T) when is_tuple(T) ->
    sunbeam_js:new_array([from_erlang_disterl(E) || E <- tuple_to_list(T)]);
from_erlang_disterl(Other) ->
    Other.

%%====================================================================
%% JS Closure -> Erlang Fun Callback Wrapper (Arity 0..8)
%%====================================================================

wrap_js_fun(JsFn, 0) ->
    fun() -> to_erlang(sunbeam_rt:call(JsFn, undefined, [])) end;
wrap_js_fun(JsFn, 1) ->
    fun(A1) -> to_erlang(sunbeam_rt:call(JsFn, undefined, [from_erlang(A1)])) end;
wrap_js_fun(JsFn, 2) ->
    fun(A1, A2) -> to_erlang(sunbeam_rt:call(JsFn, undefined, [from_erlang(A1), from_erlang(A2)])) end;
wrap_js_fun(JsFn, 3) ->
    fun(A1, A2, A3) -> to_erlang(sunbeam_rt:call(JsFn, undefined, [from_erlang(A1), from_erlang(A2), from_erlang(A3)])) end;
wrap_js_fun(JsFn, 4) ->
    fun(A1, A2, A3, A4) ->
        to_erlang(sunbeam_rt:call(JsFn, undefined, [from_erlang(A1), from_erlang(A2), from_erlang(A3), from_erlang(A4)]))
    end;
wrap_js_fun(JsFn, 5) ->
    fun(A1, A2, A3, A4, A5) ->
        to_erlang(sunbeam_rt:call(JsFn, undefined, [from_erlang(A1), from_erlang(A2), from_erlang(A3), from_erlang(A4), from_erlang(A5)]))
    end;
wrap_js_fun(JsFn, 6) ->
    fun(A1, A2, A3, A4, A5, A6) ->
        to_erlang(sunbeam_rt:call(JsFn, undefined, [from_erlang(A1), from_erlang(A2), from_erlang(A3), from_erlang(A4), from_erlang(A5), from_erlang(A6)]))
    end;
wrap_js_fun(JsFn, 7) ->
    fun(A1, A2, A3, A4, A5, A6, A7) ->
        to_erlang(sunbeam_rt:call(JsFn, undefined, [from_erlang(A1), from_erlang(A2), from_erlang(A3), from_erlang(A4), from_erlang(A5), from_erlang(A6), from_erlang(A7)]))
    end;
wrap_js_fun(JsFn, 8) ->
    fun(A1, A2, A3, A4, A5, A6, A7, A8) ->
        to_erlang(sunbeam_rt:call(JsFn, undefined, [from_erlang(A1), from_erlang(A2), from_erlang(A3), from_erlang(A4), from_erlang(A5), from_erlang(A6), from_erlang(A7), from_erlang(A8)]))
    end;
wrap_js_fun(JsFn, _) ->
    wrap_js_fun(JsFn, 1).
