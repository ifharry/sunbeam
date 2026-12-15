%%%-------------------------------------------------------------------
%%% @doc Shared runtime helpers for all sunbeam Node.js stdlib modules.
%%% Abstracts core runtime calls (sunbeam_rt, sunbeam_js, sunbeam_event_loop)
%%% and manages the public ETS table `sunbeam_node_state` for internal
%%% stdlib handles (EventEmitter listeners, sockets, FDs, servers, etc.)
%%% without polluting enumerable JS properties.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_helpers).

-export([
    %% ETS internal state table & NIF / persistent_term fast cache
    ensure_table/0,
    nif_loaded/0,
    pt_get/1,
    pt_get/2,
    pt_put/2,
    pt_clear_all/0,
    state_new/1,
    state_get/1,
    state_get/2,
    state_put/2,
    state_del/1,
    obj_state_get/2,
    obj_state_get/3,
    obj_state_put/3,
    obj_state_del/2,
    clear_arena_node_state/0,
    flush_arena_node_state/0,

    %% Function & class helpers
    fn/2,
    fn/3,
    async_fn/2,
    async_fn/3,
    ctor/3,
    method/3,
    static_method/3,
    direct_method/5,
    direct_static_method/5,
    getter/3,
    setter/3,
    class_getter/3,
    class_setter/3,

    %% Argument & value helpers
    arg/2,
    arg/3,
    to_bin/1,
    to_str/1,
    to_num/1,
    to_int/2,
    to_bool/1,
    is_nullish/1,
    is_callable/1,
    arr_to_list/1,
    list_to_arr/1,
    obj_keys/1,
    obj_pairs/1,
    obj_to_map/1,
    map_to_obj/1,
    new_obj/0,
    new_obj/1,
    new_obj_proto/2,
    new_obj_proto_map/3,
    new_obj_proto_rmap/3,
    set_props/2,
    get/2,
    get/3,
    set/3,
    del/2,
    has/2,
    call/3,
    call_method/3,
    construct/2,

    %% Errors & POSIX errors
    make_error/2,
    throw_error/2,
    throw_type_error/1,
    throw_range_error/1,
    make_sys_error/4,
    throw_posix/3,
    posix_code/1,
    posix_message/1,

    %% Binary / Buffer helpers
    to_bytes/1,
    to_bytes/2,
    from_bytes/1,
    from_bytes/2,
    encode_bytes/2,
    decode_bytes/2,
    is_buffer/1,

    %% Promises / Async / Event Loop hooks
    resolved_promise/1,
    rejected_promise/1,
    make_deferred/0,
    event_loop_ref/0,
    event_loop_unref/0,
    event_loop_ref/1,
    event_loop_unref/1,
    post_callback/1,
    next_tick/1,

    %% Module export helper (sets default export + named exports)
    make_module/1,
    make_module/2,
    set_default/2
]).

-define(NODE_STATE_TAB, sunbeam_node_state).

%%====================================================================
%% ETS Internal State Table
%%====================================================================

ensure_table() ->
    case ets:whereis(?NODE_STATE_TAB) of
        undefined ->
            Self = self(),
            Tag = make_ref(),
            spawn(fun() ->
                try
                    ets:new(?NODE_STATE_TAB, [
                        named_table,
                        public,
                        set,
                        {read_concurrency, true},
                        {write_concurrency, auto},
                        {decentralized_counters, true}
                    ]),
                    Self ! {Tag, ok},
                    receive stop -> ok end
                catch
                    error:badarg ->
                        Self ! {Tag, ok}
                end
            end),
            receive {Tag, ok} -> ok end;
        _Tid ->
            ok
    end.

pt_get(Key) ->
    persistent_term:get({sunbeam_node_pt, Key}, undefined).

pt_get(Key, Default) ->
    persistent_term:get({sunbeam_node_pt, Key}, Default).

pt_put(Key, Val) ->
    flush_arena_node_state(),
    sunbeam_rt:maybe_escape_for_target(global, Val),
    persistent_term:put({sunbeam_node_pt, Key}, Val),
    ok.

pt_clear_all() ->
    lists:foreach(fun
        ({{sunbeam_node_pt, _} = K, _}) -> persistent_term:erase(K);
        ({sunbeam_dc_has_subs, _}) -> persistent_term:erase(sunbeam_dc_has_subs);
        ({sunbeam_dc_has_stores, _}) -> persistent_term:erase(sunbeam_dc_has_stores);
        (_) -> ok
    end, persistent_term:get()),
    ok.

nif_loaded() ->
    case persistent_term:get(sunbeam_nif_loaded_flag, undefined) of
        true -> true;
        false -> false;
        undefined ->
            Loaded = case code:ensure_loaded(sunbeam_nif) of
                {module, sunbeam_nif} ->
                    try sunbeam_nif:is_loaded()
                    catch _:_ -> false
                    end;
                _ ->
                    false
            end,
            persistent_term:put(sunbeam_nif_loaded_flag, Loaded),
            Loaded
    end.

state_new(Val) ->
    flush_arena_node_state(),
    sunbeam_rt:maybe_escape_for_target(global, Val),
    Ref = erlang:unique_integer([positive]),
    try
        ets:insert(?NODE_STATE_TAB, {Ref, Val})
    catch
        error:badarg ->
            ensure_table(),
            ets:insert(?NODE_STATE_TAB, {Ref, Val})
    end,
    Ref.

state_get(Key) ->
    state_get(Key, undefined).

state_get(Key, Default) ->
    try ets:lookup(?NODE_STATE_TAB, Key) of
        [{_, Val}] -> Val;
        [] -> Default
    catch
        error:badarg ->
            ensure_table(),
            Default
    end.

state_put(Key, Val) ->
    flush_arena_node_state(),
    sunbeam_rt:maybe_escape_for_target(global, Val),
    state_put_raw(Key, Val).

state_put_raw(Key, Val) ->
    sunbeam_gc:barrier_ets_old(?NODE_STATE_TAB, Key),
    try
        ets:insert(?NODE_STATE_TAB, {Key, Val})
    catch
        error:badarg ->
            ensure_table(),
            ets:insert(?NODE_STATE_TAB, {Key, Val})
    end,
    sunbeam_gc:barrier(Val),
    ok.

state_del(Key) ->
    sunbeam_gc:barrier_ets_old(?NODE_STATE_TAB, Key),
    try
        ets:delete(?NODE_STATE_TAB, Key)
    catch
        error:badarg ->
            ensure_table()
    end,
    ok.

obj_state_get(Tag, Obj) ->
    obj_state_get(Tag, Obj, undefined).

obj_state_get(Tag, {_, {lref, Tab, Id}}, Default) ->
    case erlang:get(sunbeam_node_pdict_tab) of
        Tab ->
            case erlang:get({node_st, Tag, Id}) of
                undefined ->
                    case erlang:get(sunbeam_arena_escaped) =:= true orelse erlang:get(sunbeam_node_tab_dirty) =:= Tab of
                        true ->
                            try ets:lookup(sunbeam_rt:real_arena_tab(Tab), {node_st, Tag, Id}) of
                                [{_, Val}] -> Val;
                                [] -> Default
                            catch
                                error:badarg -> Default
                            end;
                        false ->
                            Default
                    end;
                Val ->
                    Val
            end;
        _ ->
            try ets:lookup(sunbeam_rt:real_arena_tab(Tab), {node_st, Tag, Id}) of
                [{_, Val}] -> Val;
                [] -> Default
            catch
                error:badarg -> Default
            end
    end;
obj_state_get(Tag, Obj, Default) ->
    state_get({Tag, Obj}, Default).

obj_state_put(Tag, {_, {lref, Tab, Id}}, Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(sunbeam_arena_escaped) =:= true orelse erlang:get(sunbeam_node_tab_dirty) =:= Tab of
                true ->
                    flush_arena_node_state(),
                    try ets:insert(sunbeam_rt:real_arena_tab(Tab), {{node_st, Tag, Id}, Val}), sunbeam_gc:barrier(Val) catch error:badarg -> ok end;
                false ->
                    Key = {node_st, Tag, Id},
                    case erlang:put(Key, Val) of
                        undefined ->
                            erlang:put(sunbeam_node_pdict_tab, Tab),
                            Keys = case erlang:get(sunbeam_node_pdict_keys) of
                                undefined -> [Key];
                                Ks -> [Key | Ks]
                            end,
                            erlang:put(sunbeam_node_pdict_keys, Keys);
                        _ ->
                            ok
                    end
            end;
        _ ->
            flush_arena_node_state(),
            erlang:put(sunbeam_node_tab_dirty, Tab),
            try ets:insert(sunbeam_rt:real_arena_tab(Tab), {{node_st, Tag, Id}, Val}), sunbeam_gc:barrier(Val) catch error:badarg -> ok end
    end,
    ok;
obj_state_put(Tag, Obj, Val) ->
    flush_arena_node_state(),
    sunbeam_rt:maybe_escape_for_target(Obj, Val),
    state_put_raw({Tag, Obj}, Val).

obj_state_del(Tag, {_, {lref, Tab, Id}}) ->
    case erlang:get(sunbeam_node_pdict_tab) of
        Tab ->
            erlang:erase({node_st, Tag, Id}),
            case erlang:get(sunbeam_arena_escaped) =:= true orelse erlang:get(sunbeam_node_tab_dirty) =:= Tab of
                true -> try ets:delete(sunbeam_rt:real_arena_tab(Tab), {node_st, Tag, Id}) catch error:badarg -> ok end;
                false -> ok
            end;
        _ ->
            try ets:delete(sunbeam_rt:real_arena_tab(Tab), {node_st, Tag, Id}) catch error:badarg -> ok end
    end,
    ok;
obj_state_del(Tag, Obj) ->
    state_del({Tag, Obj}).

%% Flush pdict-buffered {node_st, Tag, Id} rows into the arena ETS table before
%% an arena escapes to another process (timers, async/SSE handlers, global stores).
flush_arena_node_state() ->
    Tab = erlang:erase(sunbeam_node_pdict_tab),
    case erlang:erase(sunbeam_node_pdict_keys) of
        undefined ->
            ok;
        [] ->
            ok;
        Keys ->
            RealTab = case Tab of
                undefined -> undefined;
                _ ->
                    erlang:put(sunbeam_node_tab_dirty, Tab),
                    sunbeam_rt:real_arena_tab(Tab)
            end,
            flush_node_pdict_keys(Keys, RealTab)
    end.

flush_node_pdict_keys([], _Tab) ->
    ok;
flush_node_pdict_keys([Key | Rest], Tab) ->
    case erlang:erase(Key) of
        undefined ->
            ok;
        Val ->
            if Tab =/= undefined ->
                try ets:insert(Tab, {Key, Val}) catch error:badarg -> ok end;
               true ->
                ok
            end
    end,
    flush_node_pdict_keys(Rest, Tab).

erase_node_pdict_keys([]) ->
    ok;
erase_node_pdict_keys([Key | Rest]) ->
    erlang:erase(Key),
    erase_node_pdict_keys(Rest).

%% Clear any {node_st, Tag, Id} rows written in the current request arena
%% before zero-erase reset_req_arena()/end_req_arena(false) reuses IDs 1..Seq.
%% If the arena escaped, flush pdict rows to Tab instead of deleting them!
clear_arena_node_state() ->
    Escaped = erlang:get(sunbeam_arena_escaped) =:= true,
    case Escaped of
        true ->
            flush_arena_node_state(),
            erlang:erase(sunbeam_node_tab_dirty),
            ok;
        false ->
            erlang:erase(sunbeam_node_pdict_tab),
            case erlang:erase(sunbeam_node_pdict_keys) of
                undefined -> ok;
                [] -> ok;
                Keys -> erase_node_pdict_keys(Keys)
            end,
            case erlang:erase(sunbeam_node_tab_dirty) of
                undefined ->
                    ok;
                Tab ->
                    try ets:delete_all_objects(Tab) catch error:badarg -> ok end,
                    ok
            end
    end.

%%====================================================================
%% Function & Class Construction Helpers
%%====================================================================

fn(Fun2, NameBin) ->
    fn(Fun2, NameBin, 0).

fn(Fun2, NameBin, Arity) ->
    sunbeam_rt:make_fn(Fun2, NameBin, Arity, regular).

async_fn(Fun2, NameBin) ->
    async_fn(Fun2, NameBin, 0).

async_fn(Fun2, NameBin, Arity) ->
    sunbeam_rt:make_fn(Fun2, NameBin, Arity, async).

ctor(NameBin, Fun2, SuperClass) ->
    CtorFn = sunbeam_rt:make_fn(Fun2, NameBin, 0, regular),
    sunbeam_js:create_ctor(NameBin, CtorFn, SuperClass).

key_name_bin(B) when is_binary(B) -> B;
key_name_bin({ts_sym, _, Desc}) when is_binary(Desc) -> <<"[", Desc/binary, "]">>;
key_name_bin({ts_sym, Id, _}) when is_atom(Id) -> <<"[", (atom_to_binary(Id, utf8))/binary, "]">>;
key_name_bin(Other) -> to_bin(Other).

method(ClassFn, Key, Fun2) ->
    sunbeam_js:define_method(ClassFn, Key, sunbeam_rt:make_fn(Fun2, key_name_bin(Key), 0, method), false).

static_method(ClassFn, Key, Fun2) ->
    sunbeam_js:define_method(ClassFn, Key, sunbeam_rt:make_fn(Fun2, key_name_bin(Key), 0, method), true).

direct_method(ClassFn, Key, TagAtom, Arity, DirectFun) ->
    sunbeam_js:define_method(ClassFn, Key, sunbeam_rt:make_fn_direct(DirectFun, TagAtom, key_name_bin(Key), Arity, method), false).

direct_static_method(ClassFn, Key, TagAtom, Arity, DirectFun) ->
    sunbeam_js:define_method(ClassFn, Key, sunbeam_rt:make_fn_direct(DirectFun, TagAtom, key_name_bin(Key), Arity, method), true).

getter(Obj, Key, Fun2) ->
    sunbeam_js:define_getter(Obj, Key, sunbeam_rt:make_fn(Fun2, key_name_bin(Key), 0, method)).

setter(Obj, Key, Fun2) ->
    sunbeam_js:define_setter(Obj, Key, sunbeam_rt:make_fn(Fun2, key_name_bin(Key), 0, method)).

class_getter(ClassFn, Key, Fun2) ->
    sunbeam_js:define_accessor(ClassFn, Key, get, sunbeam_rt:make_fn(Fun2, key_name_bin(Key), 0, method), false).

class_setter(ClassFn, Key, Fun2) ->
    sunbeam_js:define_accessor(ClassFn, Key, set, sunbeam_rt:make_fn(Fun2, key_name_bin(Key), 0, method), false).

%%====================================================================
%% Argument & Value Helpers
%%====================================================================

arg([A | _], 0) -> A;
arg([_, A | _], 1) -> A;
arg([_, _, A | _], 2) -> A;
arg([_, _, _, A | _], 3) -> A;
arg(Args, Index) ->
    arg(Args, Index, undefined).

arg([undefined | _], 0, Default) -> Default;
arg([A | _], 0, _Default) -> A;
arg([_, undefined | _], 1, Default) -> Default;
arg([_, A | _], 1, _Default) -> A;
arg([_, _, undefined | _], 2, Default) -> Default;
arg([_, _, A | _], 2, _Default) -> A;
arg([_, _, _, undefined | _], 3, Default) -> Default;
arg([_, _, _, A | _], 3, _Default) -> A;
arg(Args, Index, Default) when is_list(Args), Index >= 0 ->
    case nth_or_undef(Args, Index) of
        undefined -> Default;
        Val -> Val
    end;
arg(_, _, Default) ->
    Default.

nth_or_undef([], _) -> undefined;
nth_or_undef([H | _], 0) -> H;
nth_or_undef([_ | T], N) -> nth_or_undef(T, N - 1).

to_bin(B) when is_binary(B) -> B;
to_bin(Val) -> sunbeam_js:to_string(Val).

to_str(Val) ->
    Bin = to_bin(Val),
    case unicode:characters_to_list(Bin, utf8) of
        List when is_list(List) -> List;
        _ -> binary_to_list(Bin)
    end.

to_num(N) when is_integer(N); is_float(N) -> N;
to_num(Val) -> sunbeam_js:to_number(Val).

to_int(I, _Default) when is_integer(I) -> I;
to_int(F, _Default) when is_float(F) -> trunc(F);
to_int(undefined, Default) -> Default;
to_int(null, Default) -> Default;
to_int(Val, Default) ->
    case to_num(Val) of
        I when is_integer(I) -> I;
        F when is_float(F) -> trunc(F);
        _ -> Default
    end.

to_bool(B) when is_boolean(B) -> B;
to_bool(Val) -> sunbeam_js:to_bool(Val).

is_nullish(undefined) -> true;
is_nullish(null) -> true;
is_nullish(_) -> false.

is_callable({ts_fn, _}) -> true;
is_callable({ts_fast_fn, _, _, _, _}) -> true;
is_callable(Val) -> sunbeam_js:typeof(Val) =:= <<"function">>.

arr_to_list(Val) when is_list(Val) ->
    Val;
arr_to_list({ts_arr, _} = Arr) ->
    sunbeam_js:array_to_list(Arr);
arr_to_list(Val) ->
    case is_nullish(Val) of
        true -> [];
        false ->
            case get(Val, <<"length">>) of
                Len when is_integer(Len), Len >= 0 ->
                    [get(Val, I) || I <- lists:seq(0, Len - 1)];
                Len when is_float(Len), Len >= 0 ->
                    L = trunc(Len),
                    [get(Val, I) || I <- lists:seq(0, L - 1)];
                _ ->
                    %% Fallback to JS iterator protocol
                    try
                        Iter = sunbeam_js:get_iterator(Val),
                        collect_iter(Iter, [])
                    catch
                        _:_ -> []
                    end
            end
    end.

collect_iter(Iter, Acc) ->
    case sunbeam_js:iter_next(Iter) of
        {more, Item} -> collect_iter(Iter, [Item | Acc]);
        done -> lists:reverse(Acc)
    end.

list_to_arr(List) ->
    sunbeam_js:new_array(List).

obj_keys(Obj) ->
    case is_nullish(Obj) of
        true -> [];
        false -> sunbeam_js:for_in_keys(Obj)
    end.

obj_pairs(Obj) ->
    [{K, get(Obj, K)} || K <- obj_keys(Obj)].

obj_to_map(Obj) ->
    case is_nullish(Obj) of
        true -> #{};
        false ->
            lists:foldl(
                fun(K, Acc) -> Acc#{K => get(Obj, K)} end,
                #{},
                obj_keys(Obj)
            )
    end.

map_to_obj(Map) when is_map(Map) ->
    Pairs = maps:fold(
        fun(K, V, Acc) ->
            KeyBin = if
                is_binary(K) -> K;
                is_atom(K) -> atom_to_binary(K, utf8);
                is_list(K) -> unicode:characters_to_binary(K, utf8);
                is_integer(K) -> integer_to_binary(K);
                true -> to_bin(K)
            end,
            [{KeyBin, erl_to_js(V)} | Acc]
        end,
        [],
        Map
    ),
    sunbeam_js:new_object(lists:reverse(Pairs)).

erl_to_js(M) when is_map(M) -> map_to_obj(M);
erl_to_js(L) when is_list(L) ->
    case io_lib:printable_unicode_list(L) of
        true -> unicode:characters_to_binary(L, utf8);
        false -> sunbeam_js:new_array([erl_to_js(E) || E <- L])
    end;
erl_to_js(B) when is_binary(B) -> B;
erl_to_js(N) when is_integer(N); is_float(N) -> N;
erl_to_js(true) -> true;
erl_to_js(false) -> false;
erl_to_js(null) -> null;
erl_to_js(undefined) -> undefined;
erl_to_js(A) when is_atom(A) -> atom_to_binary(A, utf8);
erl_to_js(Other) -> Other.

new_obj() ->
    sunbeam_js:new_object().

new_obj(Pairs) ->
    sunbeam_js:new_object(Pairs).

new_obj_proto(Proto, []) ->
    sunbeam_js:new_object_with_proto(Proto);
new_obj_proto(Proto, Pairs) when is_list(Pairs) ->
    sunbeam_js:new_object([{<<"__proto__">>, Proto} | Pairs]).

new_obj_proto_map(Proto, PropsMap, Order) ->
    Ref = sunbeam_js:alloc_ref(),
    Entry = #{
        type => obj,
        props => PropsMap,
        rorder => lists:reverse(Order),
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_obj, Ref}.

new_obj_proto_rmap(Proto, PropsMap, RevOrder) ->
    Ref = sunbeam_js:alloc_ref(),
    Entry = #{
        type => obj,
        props => PropsMap,
        rorder => RevOrder,
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_obj, Ref}.

set_props({ts_obj, Ref}, Pairs) when is_list(Pairs) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{props := Props0, rorder := RevOrder0} = Entry when not is_map_key(split_props, Entry) ->
            {Props1, RevOrder1} = set_props_loop_rev(Pairs, Props0, RevOrder0),
            sunbeam_js:put_heap(Ref, Entry#{props => Props1, rorder => RevOrder1}),
            ok;
        #{props := Props0, order := Order0} = Entry when not is_map_key(split_props, Entry) ->
            {Props1, RevNew} = set_props_loop(Pairs, Props0, []),
            Order1 = case RevNew of
                [] -> Order0;
                _ -> Order0 ++ lists:reverse(RevNew)
            end,
            sunbeam_js:put_heap(Ref, Entry#{props => Props1, order => Order1}),
            ok;
        _ ->
            lists:foreach(fun({K, V}) -> set({ts_obj, Ref}, K, V) end, Pairs),
            ok
    end;
set_props(Obj, Pairs) when is_list(Pairs) ->
    lists:foreach(fun({K, V}) -> set(Obj, K, V) end, Pairs),
    ok.

set_props_loop_rev([], Props, RevOrder) ->
    {Props, RevOrder};
set_props_loop_rev([{K, V} | Rest], Props, RevOrder) ->
    case maps:is_key(K, Props) of
        true -> set_props_loop_rev(Rest, Props#{K => {v, V}}, RevOrder);
        false -> set_props_loop_rev(Rest, Props#{K => {v, V}}, [K | RevOrder])
    end.

set_props_loop([], Props, RevNew) ->
    {Props, RevNew};
set_props_loop([{K, V} | Rest], Props, RevNew) ->
    case maps:is_key(K, Props) of
        true -> set_props_loop(Rest, Props#{K => {v, V}}, RevNew);
        false -> set_props_loop(Rest, Props#{K => {v, V}}, [K | RevNew])
    end.

get(Obj, Key) ->
    case is_nullish(Obj) of
        true -> undefined;
        false -> sunbeam_js:get_prop(Obj, Key)
    end.

get(Obj, Key, Default) ->
    case get(Obj, Key) of
        undefined -> Default;
        Val -> Val
    end.

set(Obj, Key, Val) ->
    sunbeam_js:set_prop(Obj, Key, Val).

del(Obj, Key) ->
    sunbeam_js:del_prop(Obj, Key).

has(Key, Obj) ->
    sunbeam_js:has_prop(Key, Obj).

call(Fn, This, Args) ->
    sunbeam_rt:call(Fn, This, Args).

call_method(Obj, Key, Args) ->
    sunbeam_rt:call_method(Obj, Key, Args).

construct(Ctor, Args) ->
    sunbeam_rt:construct(Ctor, Args).

%%====================================================================
%% Errors & POSIX Error Translation
%%====================================================================

make_error(TypeBin, MsgBin) ->
    sunbeam_rt:make_error(TypeBin, MsgBin).

throw_error(TypeBin, MsgBin) ->
    sunbeam_rt:throw_js(make_error(TypeBin, MsgBin)).

throw_type_error(MsgBin) ->
    throw_error(<<"TypeError">>, MsgBin).

throw_range_error(MsgBin) ->
    throw_error(<<"RangeError">>, MsgBin).

make_sys_error(CodeBin, SyscallBin, PathBin, MsgBin) ->
    FullMsg = case PathBin of
        undefined ->
            <<CodeBin/binary, ": ", MsgBin/binary, ", ", SyscallBin/binary>>;
        <<>> ->
            <<CodeBin/binary, ": ", MsgBin/binary, ", ", SyscallBin/binary>>;
        _ ->
            <<CodeBin/binary, ": ", MsgBin/binary, ", ", SyscallBin/binary, " '", PathBin/binary, "'">>
    end,
    Err = make_error(<<"Error">>, FullMsg),
    set(Err, <<"code">>, CodeBin),
    set(Err, <<"syscall">>, SyscallBin),
    case PathBin of
        undefined -> ok;
        _ -> set(Err, <<"path">>, PathBin)
    end,
    Err.

throw_posix(Reason, SyscallBin, PathBin) ->
    Code = posix_code(Reason),
    Msg = posix_message(Reason),
    Err = make_sys_error(Code, SyscallBin, PathBin, Msg),
    sunbeam_rt:throw_js(Err).

posix_code(Atom) when is_atom(Atom) ->
    string:uppercase(atom_to_binary(Atom, utf8));
posix_code(Bin) when is_binary(Bin) ->
    string:uppercase(Bin);
posix_code(_) ->
    <<"ERR_UNKNOWN">>.

posix_message(enoent) -> <<"no such file or directory">>;
posix_message(eexist) -> <<"file already exists">>;
posix_message(eacces) -> <<"permission denied">>;
posix_message(eperm) -> <<"operation not permitted">>;
posix_message(eisdir) -> <<"illegal operation on a directory">>;
posix_message(enotdir) -> <<"not a directory">>;
posix_message(enotempty) -> <<"directory not empty">>;
posix_message(einval) -> <<"invalid argument">>;
posix_message(ebadf) -> <<"bad file descriptor">>;
posix_message(emfile) -> <<"too many open files">>;
posix_message(enospc) -> <<"no space left on device">>;
posix_message(erofs) -> <<"read-only file system">>;
posix_message(exdev) -> <<"cross-device link not permitted">>;
posix_message(ebusy) -> <<"resource busy or locked">>;
posix_message(econnrefused) -> <<"connection refused">>;
posix_message(eaddrinuse) -> <<"address already in use">>;
posix_message(econnreset) -> <<"connection reset by peer">>;
posix_message(epipe) -> <<"broken pipe">>;
posix_message(etimedout) -> <<"operation timed out">>;
posix_message(closed) -> <<"connection closed">>;
posix_message(nxdomain) -> <<"host not found">>;
posix_message(Reason) when is_atom(Reason) ->
    atom_to_binary(Reason, utf8);
posix_message(Reason) ->
    iolist_to_binary(io_lib:format("~p", [Reason])).

%%====================================================================
%% Binary / Buffer Conversion Helpers
%%====================================================================

to_bytes(Val) ->
    to_bytes(Val, <<"utf8">>).

to_bytes(Bin, Encoding) when is_binary(Bin) ->
    encode_bytes(Bin, Encoding);
to_bytes({ts_otp_bin, Bin}, _Encoding) when is_binary(Bin) ->
    Bin;
to_bytes({ts_buf, _} = Buf, _Encoding) ->
    sunbeam_node_buffer:get_bytes(Buf);
to_bytes({ts_typed_arr, _} = TA, _Encoding) ->
    sunbeam_node_buffer:get_bytes(TA);
to_bytes({ts_obj, _} = Obj, Encoding) ->
    case sunbeam_node_buffer:is_buffer(Obj) of
        true -> sunbeam_node_buffer:get_bytes(Obj);
        false ->
            %% Check if ArrayBuffer / TypedArray view with byteLength
            case get(Obj, <<"buffer">>) of
                undefined ->
                    encode_bytes(to_bin(Obj), Encoding);
                _InnerBuf ->
                    sunbeam_node_buffer:get_bytes(Obj)
            end
    end;
to_bytes({ts_arr, _} = Arr, _Encoding) ->
    Elems = arr_to_list(Arr),
    <<<<(to_int(E, 0) band 16#ff):8>> || E <- Elems>>;
to_bytes(Val, Encoding) ->
    encode_bytes(to_bin(Val), Encoding).

from_bytes(Bin) when is_binary(Bin) ->
    sunbeam_node_buffer:from_binary(Bin);
from_bytes(IoList) ->
    sunbeam_node_buffer:from_binary(iolist_to_binary(IoList)).

from_bytes(Bin, Encoding) when is_binary(Bin) ->
    case is_nullish(Encoding) of
        true -> from_bytes(Bin);
        false ->
            Enc = normalize_encoding(Encoding),
            case Enc of
                <<"buffer">> -> from_bytes(Bin);
                _ -> decode_bytes(Bin, Enc)
            end
    end.

is_buffer(Val) ->
    sunbeam_node_buffer:is_buffer(Val).

normalize_encoding(<<"utf8">>) -> <<"utf8">>;
normalize_encoding(<<"utf-8">>) -> <<"utf8">>;
normalize_encoding(<<"hex">>) -> <<"hex">>;
normalize_encoding(<<"base64">>) -> <<"base64">>;
normalize_encoding(<<"base64url">>) -> <<"base64url">>;
normalize_encoding(<<"latin1">>) -> <<"latin1">>;
normalize_encoding(<<"binary">>) -> <<"latin1">>;
normalize_encoding(<<"ascii">>) -> <<"ascii">>;
normalize_encoding(<<"utf16le">>) -> <<"utf16le">>;
normalize_encoding(<<"utf-16le">>) -> <<"utf16le">>;
normalize_encoding(<<"ucs2">>) -> <<"utf16le">>;
normalize_encoding(<<"ucs-2">>) -> <<"utf16le">>;
normalize_encoding(<<"buffer">>) -> <<"buffer">>;
normalize_encoding(Enc) ->
    Bin = to_bin(Enc),
    Lower = case nif_loaded() of
        true -> sunbeam_nif:ascii_lowercase(Bin);
        false -> string:lowercase(Bin)
    end,
    case Lower of
        <<"utf-8">> -> <<"utf8">>;
        <<"utf_8">> -> <<"utf8">>;
        <<"utf8">> -> <<"utf8">>;
        <<"binary">> -> <<"latin1">>;
        <<"latin1">> -> <<"latin1">>;
        <<"latin-1">> -> <<"latin1">>;
        <<"ascii">> -> <<"ascii">>;
        <<"hex">> -> <<"hex">>;
        <<"base64">> -> <<"base64">>;
        <<"base64url">> -> <<"base64url">>;
        <<"utf16le">> -> <<"utf16le">>;
        <<"utf-16le">> -> <<"utf16le">>;
        <<"ucs2">> -> <<"utf16le">>;
        <<"ucs-2">> -> <<"utf16le">>;
        Other -> Other
    end.

encode_bytes(StrBin, Encoding) when is_binary(StrBin) ->
    case normalize_encoding(Encoding) of
        <<"utf8">> -> StrBin;
        <<"latin1">> ->
            %% In JS, latin1 takes low 8 bits of each UTF-16 code unit
            case unicode:characters_to_list(StrBin, utf8) of
                Chars when is_list(Chars) ->
                    <<<<(C band 16#ff):8>> || C <- Chars>>;
                _ -> StrBin
            end;
        <<"ascii">> ->
            case unicode:characters_to_list(StrBin, utf8) of
                Chars when is_list(Chars) ->
                    <<<<(C band 16#7f):8>> || C <- Chars>>;
                _ -> StrBin
            end;
        <<"hex">> ->
            case nif_loaded() of
                true -> sunbeam_nif:buf_hex_decode(StrBin);
                false -> decode_hex(StrBin)
            end;
        <<"base64">> ->
            case nif_loaded() of
                true -> sunbeam_nif:buf_b64_decode(StrBin, false);
                false -> decode_base64_lenient(StrBin)
            end;
        <<"base64url">> ->
            case nif_loaded() of
                true -> sunbeam_nif:buf_b64_decode(StrBin, true);
                false ->
                    B64 = binary:replace(binary:replace(StrBin, <<"-">>, <<"+">>, [global]), <<"_">>, <<"/">>, [global]),
                    decode_base64_lenient(B64)
            end;
        <<"utf16le">> ->
            case unicode:characters_to_binary(StrBin, utf8, {utf16, little}) of
                Res when is_binary(Res) -> Res;
                _ -> StrBin
            end;
        _ ->
            StrBin
    end.

decode_bytes(Bin, Encoding) when is_binary(Bin) ->
    case normalize_encoding(Encoding) of
        <<"utf8">> ->
            case nif_loaded() of
                true -> sunbeam_nif:utf8_valid_replace(Bin);
                false ->
                    case unicode:characters_to_binary(Bin, utf8, utf8) of
                        Res when is_binary(Res) -> Res;
                        _ -> utf8_lossy(Bin)
                    end
            end;
        <<"latin1">> ->
            unicode:characters_to_binary(binary_to_list(Bin), latin1, utf8);
        <<"ascii">> ->
            <<<<(B band 16#7f):8>> || <<B:8>> <= Bin>>;
        <<"hex">> ->
            case nif_loaded() of
                true -> sunbeam_nif:buf_hex_encode(Bin);
                false -> string:lowercase(binary:encode_hex(Bin))
            end;
        <<"base64">> ->
            case nif_loaded() of
                true -> sunbeam_nif:buf_b64_encode(Bin, false);
                false -> base64:encode(Bin)
            end;
        <<"base64url">> ->
            case nif_loaded() of
                true -> sunbeam_nif:buf_b64_encode(Bin, true);
                false ->
                    B64 = base64:encode(Bin),
                    B1 = binary:replace(B64, <<"+">>, <<"-">>, [global]),
                    B2 = binary:replace(B1, <<"/">>, <<"_">>, [global]),
                    binary:replace(B2, <<"=">>, <<>>, [global])
            end;
        <<"utf16le">> ->
            EvenLen = (byte_size(Bin) div 2) * 2,
            <<EvenBin:EvenLen/binary, _/binary>> = Bin,
            case unicode:characters_to_binary(EvenBin, {utf16, little}, utf8) of
                Res when is_binary(Res) -> Res;
                _ -> <<>>
            end;
        _ ->
            Bin
    end.

decode_hex(Bin) ->
    Clean = <<<<C>> || <<C>> <= Bin,
        (C >= $0 andalso C =< $9) orelse
        (C >= $a andalso C =< $f) orelse
        (C >= $A andalso C =< $F)>>,
    EvenLen = (byte_size(Clean) div 2) * 2,
    <<Prefix:EvenLen/binary, _/binary>> = Clean,
    binary:decode_hex(Prefix).

decode_base64_lenient(Bin) ->
    Clean = <<<<C>> || <<C>> <= Bin,
        (C >= $A andalso C =< $Z) orelse
        (C >= $a andalso C =< $z) orelse
        (C >= $0 andalso C =< $9) orelse
        C =:= $+ orelse C =:= $/>>,
    PadLen = case byte_size(Clean) rem 4 of
        0 -> 0;
        2 -> 2;
        3 -> 1;
        1 -> 0
    end,
    Trimmed = case byte_size(Clean) rem 4 of
        1 -> binary:part(Clean, 0, byte_size(Clean) - 1);
        _ -> Clean
    end,
    Padded = <<Trimmed/binary, (binary:copy(<<"=">>, PadLen))/binary>>,
    try base64:decode(Padded)
    catch _:_ -> <<>>
    end.

utf8_lossy(Bin) ->
    utf8_lossy_loop(Bin, <<>>).

utf8_lossy_loop(<<>>, Acc) -> Acc;
utf8_lossy_loop(Bin, Acc) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Valid when is_binary(Valid) ->
            <<Acc/binary, Valid/binary>>;
        {error, Good, Rest} ->
            <<_:8, Tail/binary>> = Rest,
            utf8_lossy_loop(Tail, <<Acc/binary, Good/binary, 16#ef, 16#bf, 16#bd>>);
        {incomplete, Good, _Rest} ->
            <<Acc/binary, Good/binary, 16#ef, 16#bf, 16#bd>>
    end.

%%====================================================================
%% Promises, Async & Event Loop Hooks
%%====================================================================

resolved_promise(Val) ->
    P = sunbeam_builtins:promise_new(),
    sunbeam_builtins:promise_resolve(P, Val),
    P.

rejected_promise(Err) ->
    P = sunbeam_builtins:promise_new(),
    sunbeam_builtins:promise_reject(P, Err),
    P.

%% Returns {Promise, ResolveFun1, RejectFun1}
make_deferred() ->
    P = sunbeam_builtins:promise_new(),
    Resolve = fun(V) -> sunbeam_builtins:promise_resolve(P, V) end,
    Reject = fun(E) -> sunbeam_builtins:promise_reject(P, E) end,
    {P, Resolve, Reject}.

event_loop_ref() ->
    sunbeam_event_loop:ensure_started(),
    Id = erlang:unique_integer([positive]),
    Stack = state_get(event_loop_anon_refs, []),
    state_put(event_loop_anon_refs, [Id | Stack]),
    sunbeam_event_loop:add_ref(Id),
    Id.

event_loop_unref() ->
    case state_get(event_loop_anon_refs, []) of
        [Id | Rest] ->
            state_put(event_loop_anon_refs, Rest),
            sunbeam_event_loop:remove_ref(Id),
            ok;
        [] ->
            ok
    end.

event_loop_ref(HandleId) ->
    sunbeam_event_loop:ensure_started(),
    sunbeam_event_loop:add_ref(HandleId),
    ok.

event_loop_unref(HandleId) ->
    sunbeam_event_loop:remove_ref(HandleId),
    ok.

post_callback(Thunk) when is_function(Thunk, 0) ->
    flush_arena_node_state(),
    sunbeam_event_loop:ensure_started(),
    sunbeam_event_loop:post_callback(Thunk),
    ok.

next_tick(Thunk) when is_function(Thunk, 0) ->
    flush_arena_node_state(),
    sunbeam_event_loop:ensure_started(),
    sunbeam_event_loop:next_tick(Thunk),
    ok.

%%====================================================================
%% Module Object Helpers
%%====================================================================

make_module(Pairs) ->
    Mod = new_obj(Pairs),
    set(Mod, <<"default">>, Mod),
    Mod.

make_module(DefaultVal, Pairs) ->
    Mod = new_obj(Pairs),
    set(Mod, <<"default">>, DefaultVal),
    Mod.

set_default(Mod, DefaultVal) ->
    set(Mod, <<"default">>, DefaultVal),
    Mod.
