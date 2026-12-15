%%%-------------------------------------------------------------------
%%% @doc Main runtime entrypoint, VM lifecycle, module system, closures,
%%% exceptions, async/await, and generators for sunbeam on OTP 29.
%%%-------------------------------------------------------------------
-module(sunbeam_rt).

%% Compile-time ref boundary: startup/init refs are < 2^40; post-server-start global refs
%% are allocated >= 2^40 so hot read paths skip persistent_term probes with a single compare.
-define(POST_INIT_REF_BASE, 1099511627776).

%% VM lifecycle
-export([
    init/0,
    reset/0,
    run_entry/1,
    run_entry_no_halt/1,
    mark_server_started/0,
    alloc_global_ref/0,
    compile_const_cache/0,
    reset_const_cache/0,
    const_cache_info/0
]).

%% Module system
-export([
    module_exports/1,
    module_object/1,
    finish_module/1,
    cjs_init/2,
    cjs_init/3,
    cjs_require/2,
    cjs_resolve/2,
    cjs_require_fn/1,
    cjs_create_require/1,
    cjs_filename/1,
    cjs_dirname/1,
    cjs_finish/1,
    import_mod/1,
    import_node/1,
    import_sunbeam/1,
    import_otp/1,
    import_extern/1,
    reload_module/1,
    instantiate_isolated/1,
    instantiate_isolated/2,
    instantiate_isolated_async/1,
    instantiate_isolated_async/2,
    iso_turn_leave_if_held/0,
    iso_turn_enter_if_iso/0,
    get_mod_atom_for_fn/1,
    get_mod_atom_for_handler/1,
    dynamic_import/2,
    require/2,
    reexport_all/2,
    meta_url/1,
    register_module_alias/2
]).

%% Globals
-export([
    global_this/0,
    get_global/1,
    set_global/2,
    typeof_global/1
]).

%% Mutable closure cells
-export([
    cell_new/1,
    cell_get/1,
    cell_set/2,
    cell_pre_incr/2,
    cell_post_incr/2,
    cell_add_assign/2
]).

%% Functions, calls, construction, super
-export([
    make_fn/2,
    make_fn/3,
    make_fn/4,
    make_fn/5,
    make_fn_mfa/6,
    make_fn_direct/5,
    make_native_fn/3,
    make_native_ctor/3,
    call/3,
    call0/2,
    call1/3,
    call2/4,
    call3/5,
    call_method/3,
    call_method0/2,
    call_method1/3,
    call_method2/4,
    call_method3/5,
    call_await/3,
    call_await0/2,
    call_await1/3,
    call_await2/4,
    call_await3/5,
    call_method_await/3,
    call_method_await0/2,
    call_method_await1/3,
    call_method_await2/4,
    call_method_await3/5,
    call_tail_async/3,
    call_tail_async0/2,
    call_tail_async1/3,
    call_tail_async2/4,
    call_tail_async3/5,
    call_method_tail_async/3,
    call_method_tail_async0/2,
    call_method_tail_async1/3,
    call_method_tail_async2/4,
    call_method_tail_async3/5,
    construct/2,
    construct/3,
    is_constructor/1,
    construct_super/3,
    call_super_method/4,
    get_super_prop/3,
    set_super_prop/4,
    bind/3,
    apply_fn/3,
    make_arguments/1,
    arg_at/2,
    rest_args/2,
    new_target/0
]).

%% Exceptions
-export([
    throw_js/1,
    is_js_throw/1,
    unwrap_throw/1,
    catch_error/3,
    rethrow/3,
    make_error/2,
    format_exception/1
]).

%% Async / Await / Generators / Parallel Isolation
-export([
    async_spawn/1,
    await/1,
    run_isolated/1,
    run_isolated/2,
    drain_local_microtasks/0,
    gen_create/1,
    async_gen_create/1,
    gen_yield/1,
    gen_yield_star/1,
    gen_next/2,
    gen_return/2,
    gen_throw/2
]).

%% Internal ETS state & AsyncLocalStorage propagation helpers
-export([
    get_state/1,
    get_state/2,
    put_state/2,
    register_fn_call/3,
    resolve_fn_call/1,
    promote_proto/1,
    promote_static/1,
    promote_fn/1,
    invalidate_promoted_protos/0,
    clear_promoted_protos/0,
    invalidate_promoted_proto_ref/1,
    invalidate_promoted_static/1,
    invalidate_promoted_ro_obj/1,
    invalidate_global_snap/0,
    invalidate_global_key/1,
    update_global_key/2,
    refresh_global_snap/1,
    promote_ro_obj/2,
    promote_ro_fn_lite/5,
    promote_ro_arr/2,
    invalidate_ro_arr/1,
    capture_als/0,
    install_als/1,
    with_als/2,
    als_get/1,
    als_put/2,
    als_erase/1,
    als_enable_fast_mode/0,
    begin_req_arena/0,
    begin_async_arena/0,
    promote_async_return_val/1,
    real_arena_tab/1,
    spill_new/0,
    spill_get/2,
    spill_put/3,
    spill_free/1,
    reset_req_arena/0,
    end_req_arena/0,
    end_req_arena/1,
    destroy_req_arena/0,
    escape_req_arena/0,
    is_local_ref/1,
    maybe_escape_val/1,
    maybe_escape_for_target/2,
    maybe_defer_escape_cell/2,
    maybe_defer_escape_obj/3,
    try_overlay_obj_prop/3,
    overlay_get_obj/2,
    overlay_del_obj/2,
    overlay_flush_if_obj/1,
    overlay_patch_entry/2,
    flush_overlay/0,
    flush_deferred_escapes/0,
    with_deferred_escape/1,
    track_arena_weak_key/1,
    start_iso_loop/0,
    start_iso_loop/1,
    stop_iso_loop/1,
    with_iso_turn/2,
    iso_enqueue_microtask/2,
    heap_lookup/1,
    heap_insert/2
]).

%%====================================================================
%% VM Lifecycle
%%====================================================================

init() ->
    ensure_ets_tables(),
    sunbeam_event_loop:ensure_started(),
    sunbeam_builtins:ensure_promise_mgr(),
    sunbeam_gc:ensure_started(),
    case ets:lookup(sunbeam_state, initialized) of
        [{initialized, true}] ->
            ok;
        [] ->
            ets:insert(sunbeam_state, {initialized, initializing}),
            GlobalObj = sunbeam_js:new_object(),
            ets:insert(sunbeam_state, {global_this, GlobalObj}),
            persistent_term:put({sunbeam_pt, global_this}, GlobalObj),
            sunbeam_builtins:install_globals(GlobalObj),
            %% Optionally install Node.js globals if runtime/erl/node is compiled & present
            case code:ensure_loaded(sunbeam_node_registry) of
                {module, sunbeam_node_registry} ->
                    sunbeam_node_registry:install_globals(GlobalObj);
                _ ->
                    ok
            end,
            snapshot_init_caches(GlobalObj),
            ets:insert(sunbeam_state, {initialized, true}),
            ok
    end.

%% Reset runtime state (primarily for tests)
reset() ->
    ensure_ets_tables(),
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined ->
            ok;
        OldAtomics ->
            _ = atomics:add_get(OldAtomics, 13, 1),
            atomics:put(OldAtomics, 4, 3),
            ok
    end,
    sunbeam_event_loop:reset(),
    sunbeam_gc:reset(),
    ets:delete_all_objects(sunbeam_heap),
    ets:delete_all_objects(sunbeam_props),
    ets:delete_all_objects(sunbeam_modules),
    ets:delete_all_objects(sunbeam_state),
    ets:delete_all_objects(sunbeam_fn_call),
    ets:delete_all_objects(sunbeam_proto_cache),
    ets:delete_all_objects(sunbeam_cached_protos),
    ets:delete_all_objects(sunbeam_re_cache),
    ets:delete_all_objects(sunbeam_arr_elems),
    ets:delete_all_objects(sunbeam_arr_len),
    ets:delete_all_objects(sunbeam_promoted_protos),
    ets:delete_all_objects(sunbeam_promoted_refs),
    ets:delete_all_objects(sunbeam_promoted_fns),
    ets:delete_all_objects(sunbeam_arena_esc),
    lists:foreach(
        fun(T) -> try ets:delete_all_objects(T) catch _:_ -> ok end end,
        tuple_to_list(persistent_term:get({sunbeam_pt, arena_esc_shards}, {}))
    ),
    lists:foreach(
        fun
            ({{sunbeam_pt, arena_esc_shards}, _}) ->
                ok;
            ({{sunbeam_pt, gc_atomics}, _}) ->
                ok;
            ({{Tag, _} = K, _})
              when Tag =:= sunbeam_pt; Tag =:= sunbeam_ro; Tag =:= sunbeam_pc;
                   Tag =:= sunbeam_rc; Tag =:= sunbeam_fc; Tag =:= sunbeam_sp;
                   Tag =:= sunbeam_ra; Tag =:= sunbeam_ac;
                   Tag =:= sunbeam_proto; Tag =:= sunbeam_ctor ->
                persistent_term:erase(K);
            ({sunbeam_ref_base = K, _}) ->
                persistent_term:erase(K);
            (_) -> ok
        end,
        persistent_term:get()
    ),
    reset_const_cache(),
    init().

ensure_ets_tables() ->
    case whereis(sunbeam_ets_owner) of
        undefined ->
            Self = self(),
            Tag = make_ref(),
            Pid = spawn(fun() -> ets_owner_loop(Self, Tag) end),
            receive
                {ets_ready, Tag} -> ok
            after 5000 ->
                error(sunbeam_ets_init_timeout)
            end,
            _ = Pid,
            ok;
        _Pid ->
            ok
    end.

ets_owner_loop(Caller, Tag) ->
    try register(sunbeam_ets_owner, self()) of
        true ->
            Opts = [named_table, public, set, {read_concurrency, true}, {write_concurrency, auto}, {decentralized_counters, true}],
            _ = ets:new(sunbeam_heap, Opts),
            _ = ets:new(sunbeam_props, Opts),
            _ = ets:new(sunbeam_modules, Opts),
            _ = ets:new(sunbeam_state, Opts),
            _ = ets:new(sunbeam_fn_call, Opts),
            _ = ets:new(sunbeam_proto_cache, Opts),
            _ = ets:new(sunbeam_cached_protos, Opts),
            _ = ets:new(sunbeam_re_cache, Opts),
            _ = ets:new(sunbeam_arr_elems, Opts),
            _ = ets:new(sunbeam_arr_len, Opts),
            _ = ets:new(sunbeam_promoted_protos, Opts),
            _ = ets:new(sunbeam_promoted_refs, Opts),
            _ = ets:new(sunbeam_promoted_fns, Opts),
            _ = ets:new(sunbeam_arena_esc, Opts),
            EscShards = list_to_tuple([
                sunbeam_arena_esc
                | [ets:new(sunbeam_arena_esc_shard, [public, set, {read_concurrency, true}, {write_concurrency, auto}, {decentralized_counters, true}])
                   || _ <- lists:seq(1, 15)]
            ]),
            persistent_term:put({sunbeam_pt, arena_esc_shards}, EscShards),
            Caller ! {ets_ready, Tag},
            ets_owner_wait()
    catch
        error:badarg ->
            %% Lost race with another process initializing ETS tables
            wait_for_tables(50),
            Caller ! {ets_ready, Tag}
    end.

wait_for_tables(0) -> ok;
wait_for_tables(N) ->
    case ets:info(sunbeam_state) of
        undefined ->
            timer:sleep(1),
            wait_for_tables(N - 1);
        _ ->
            ok
    end.

ets_owner_wait() ->
    receive
        stop -> ok;
        _ -> ets_owner_wait()
    end.

get_state({proto, Name} = Key) ->
    case sunbeam_const:proto(Name) of
        undefined ->
            case persistent_term:get({sunbeam_proto, Name}, undefined) of
                undefined ->
                    case ets:lookup(sunbeam_state, Key) of
                        [{Key, Val}] -> {ok, Val};
                        [] -> undefined
                    end;
                Val ->
                    {ok, Val}
            end;
        Val ->
            {ok, Val}
    end;
get_state({ctor, Name} = Key) ->
    case sunbeam_const:ctor(Name) of
        undefined ->
            case persistent_term:get({sunbeam_ctor, Name}, undefined) of
                undefined ->
                    case ets:lookup(sunbeam_state, Key) of
                        [{Key, Val}] -> {ok, Val};
                        [] -> undefined
                    end;
                Val ->
                    {ok, Val}
            end;
        Val ->
            {ok, Val}
    end;
get_state(Key) ->
    case ets:lookup(sunbeam_state, Key) of
        [{Key, Val}] -> {ok, Val};
        [] -> undefined
    end.

get_state({proto, Name}, Default) ->
    case sunbeam_const:proto(Name) of
        undefined ->
            case persistent_term:get({sunbeam_proto, Name}, undefined) of
                undefined -> Default;
                Val -> Val
            end;
        Val -> Val
    end;
get_state({ctor, Name}, Default) ->
    case sunbeam_const:ctor(Name) of
        undefined ->
            case persistent_term:get({sunbeam_ctor, Name}, undefined) of
                undefined -> Default;
                Val -> Val
            end;
        Val -> Val
    end;
get_state(Key, Default) ->
    case ets:lookup(sunbeam_state, Key) of
        [{Key, Val}] -> Val;
        [] -> Default
    end.

put_state({proto, Name} = Key, Val) ->
    maybe_escape_val(Val),
    sunbeam_gc:barrier_ets_old(sunbeam_state, Key),
    ets:insert(sunbeam_state, {Key, Val}),
    sunbeam_gc:barrier(Val),
    persistent_term:put({sunbeam_proto, Name}, Val),
    invalidate_const_cache(),
    ok;
put_state({ctor, Name} = Key, Val) ->
    maybe_escape_val(Val),
    sunbeam_gc:barrier_ets_old(sunbeam_state, Key),
    ets:insert(sunbeam_state, {Key, Val}),
    sunbeam_gc:barrier(Val),
    persistent_term:put({sunbeam_ctor, Name}, Val),
    invalidate_const_cache(),
    ok;
put_state(Key, Val) ->
    maybe_escape_val(Val),
    sunbeam_gc:barrier_ets_old(sunbeam_state, Key),
    ets:insert(sunbeam_state, {Key, Val}),
    sunbeam_gc:barrier(Val),
    ok.

%% Cache atomics slots (1 single atomics ref in persistent_term):
%% 1: global_dirty (0/1)
%% 2: static_dirty (0/1)
%% 3: proto_dirty  (0/1)
%% 4: const_cache_state (0=idle, 1=compiling/scheduled, 2=compiled, 3=disabled_after_cap)
%% 5: max_static_ref
%% 6: max_fn_ref
%% 7: promoted_proto_count  (cap 8192)
%% 8: promoted_fn_count     (cap 65536)
%% 9: promoted_ro_obj_count (cap 65536)
%% 10: promoted_ro_cell_count (cap 16384)
%% 11: promoted_ro_arr_count (cap 4096)
%% 12: promoted_atomics_cell_count (cap 1024)
%% 13: const_gen (monotonic generation bumped on every invalidation & reset)
%% 14: const_invalidation_count (post-compile invalidations, for backoff + thrash cap)
%% 15: const_last_compile_ms (system_time(millisecond) of last load)
%% 16: const_compiled_promo_total (sum of slots 7..11 at last compile)
%% 17: const_auto_compile_count (total automatic compiles in this VM session)
%% 18: const_last_compile_us (wall time in microseconds of last compile + load)

mark_server_started() ->
    case persistent_term:get(sunbeam_ref_base, 0) of
        ?POST_INIT_REF_BASE -> ok;
        _ ->
            persistent_term:put(sunbeam_ref_base, ?POST_INIT_REF_BASE),
            case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
                undefined -> ok;
                Atomics -> maybe_schedule_const_compile(Atomics)
            end,
            ok
    end.

alloc_global_ref() ->
    case erlang:get(sunbeam_init_phase) of
        true -> erlang:unique_integer([positive, monotonic]);
        _ -> erlang:unique_integer([positive, monotonic]) + persistent_term:get(sunbeam_ref_base, 0)
    end.

snapshot_init_caches({ts_obj, GlobalRef}) ->
    CacheAtomics = atomics:new(18, [{signed, false}]),
    persistent_term:put({sunbeam_pt, cache_atomics}, CacheAtomics),

    %% 1. Snapshot plain globalThis data properties into persistent_term
    GlobalSnap = case sunbeam_js:get_heap(GlobalRef) of
        #{props := GProps} -> extract_plain_props(GProps);
        _ -> #{}
    end,
    sunbeam_js:mark_watched(GlobalRef),
    persistent_term:put({sunbeam_pt, global_ref}, GlobalRef),
    persistent_term:put({sunbeam_pt, global_snap}, GlobalSnap),

    %% 2. Precompile common String.prototype.split patterns
    CommonSeps = [<<"/">>, <<"&">>, <<"=">>, <<"?">>, <<"\n">>, <<"\r\n">>,
                  <<",">>, <<" ">>, <<":">>, <<".">>, <<"-">>, <<"_">>],
    lists:foreach(
        fun(Sep) -> persistent_term:put({sunbeam_sp, Sep}, binary:compile_pattern(Sep)) end,
        CommonSeps
    ),

    %% 3. Promote all init-time built-in functions into individual persistent_term keys (0 ETS on call/3!)
    ets:foldl(
        fun
            ({FRef, fn_lite, Kind, CallSpec, _, _}, _) ->
                promote_fn_entry(FRef, Kind, CallSpec, CacheAtomics),
                ok;
            ({FRef, #{type := fn, kind := Kind, call := CallSpec}}, _) ->
                promote_fn_entry(FRef, Kind, CallSpec, CacheAtomics),
                ok;
            (_, _) ->
                ok
        end,
        ok,
        sunbeam_heap
    ),
    ets:foldl(
        fun({FRef, Kind, CallSpec}, _) ->
            promote_fn_entry(FRef, Kind, CallSpec, CacheAtomics),
            ok
        end,
        ok,
        sunbeam_fn_call
    ),

    %% 4. Promote hot static namespaces/ctors (Math, JSON, Object, Array, Promise, Buffer, ...)
    StaticNames = [
        <<"Math">>, <<"JSON">>, <<"Object">>, <<"Array">>, <<"Promise">>,
        <<"Number">>, <<"String">>, <<"Boolean">>, <<"Symbol">>, <<"BigInt">>,
        <<"Date">>, <<"RegExp">>, <<"Reflect">>, <<"Buffer">>, <<"console">>,
        <<"performance">>
    ],
    lists:foreach(
        fun(Name) ->
            case maps:find(Name, GlobalSnap) of
                {ok, Obj} -> promote_static(Obj);
                error -> ok
            end
        end,
        StaticNames
    ),

    %% 5. Promote all built-in prototypes (both sunbeam_state {proto,_} AND .prototype of every global ctor like Buffer!)
    ProtoObjs1 = ets:foldl(
        fun
            ({{proto, _}, {Tag, _} = P}, Acc) when Tag =:= ts_obj; Tag =:= ts_fn -> [P | Acc];
            (_, Acc) -> Acc
        end,
        [],
        sunbeam_state
    ),
    ProtoObjs2 = maps:fold(
        fun(_Name, Val, Acc) ->
            case Val of
                {ts_fn, CtorRef} ->
                    case sunbeam_js:get_heap(CtorRef) of
                        #{props := #{<<"prototype">> := Desc}} ->
                            case extract_plain_val(Desc) of
                                {ok, {PTag, _} = PObj} when PTag =:= ts_obj; PTag =:= ts_fn -> [PObj | Acc];
                                _ -> Acc
                            end;
                        _ -> Acc
                    end;
                _ -> Acc
            end
        end,
        ProtoObjs1,
        GlobalSnap
    ),
    lists:foreach(fun(P) -> promote_proto(P) end, ProtoObjs2),
    %% Store direct shortcuts for Array.prototype, String.prototype, RegExp.prototype, Buffer.prototype
    case get_state({proto, array}, undefined) of
        {ts_obj, ArrPRef} ->
            persistent_term:put({sunbeam_pt, arr_proto_ref}, ArrPRef),
            case persistent_term:get({sunbeam_pc, ArrPRef}, undefined) of
                undefined -> ok;
                ArrChain -> persistent_term:put({sunbeam_pt, arr_proto_pc}, ArrChain)
            end;
        _ -> ok
    end,
    case get_state({proto, string}, undefined) of
        {ts_obj, StrPRef} ->
            persistent_term:put({sunbeam_pt, str_proto_ref}, StrPRef),
            case persistent_term:get({sunbeam_pc, StrPRef}, undefined) of
                undefined -> ok;
                StrChain -> persistent_term:put({sunbeam_pt, str_proto_pc}, StrChain)
            end;
        _ -> ok
    end,
    case get_state({proto, regexp}, undefined) of
        {ts_obj, RePRef} = ReProto ->
            persistent_term:put({sunbeam_pt, re_proto_ref}, RePRef),
            case persistent_term:get({sunbeam_pc, RePRef}, undefined) of
                undefined -> ok;
                _ReChain -> persistent_term:put({sunbeam_pt, re_proto}, ReProto)
            end;
        _ -> ok
    end,
    case get_state({proto, set}, undefined) of
        {ts_obj, SetPRef} = SetProto ->
            persistent_term:put({sunbeam_pt, set_proto_ref}, SetPRef),
            case persistent_term:get({sunbeam_pc, SetPRef}, undefined) of
                undefined -> ok;
                _SetChain -> persistent_term:put({sunbeam_pt, set_proto}, SetProto)
            end;
        _ -> ok
    end,
    case get_state({proto, map}, undefined) of
        {ts_obj, MapPRef} = MapProto ->
            persistent_term:put({sunbeam_pt, map_proto_ref}, MapPRef),
            case persistent_term:get({sunbeam_pc, MapPRef}, undefined) of
                undefined -> ok;
                _MapChain -> persistent_term:put({sunbeam_pt, map_proto}, MapProto)
            end;
        _ -> ok
    end,
    case maps:find(<<"Buffer">>, GlobalSnap) of
        {ok, {ts_fn, BufCtorRef}} ->
            case sunbeam_js:get_heap(BufCtorRef) of
                #{props := #{<<"prototype">> := BPDesc}} ->
                    case extract_plain_val(BPDesc) of
                        {ok, {_, BufPRef}} -> persistent_term:put({sunbeam_pt, buf_proto_ref}, BufPRef);
                        _ -> ok
                    end;
                _ -> ok
            end;
        _ -> ok
    end,
    BufFast = erlang:function_exported(sunbeam_node_buffer, buf_call0, 2)
        andalso erlang:function_exported(sunbeam_node_buffer, buf_call1, 3)
        andalso erlang:function_exported(sunbeam_node_buffer, buf_call2, 4)
        andalso erlang:function_exported(sunbeam_node_buffer, buf_call3, 5),
    persistent_term:put({sunbeam_pt, buf_fast_dispatch}, BufFast),
    ArgsIterSym = sunbeam_builtins:well_known_symbol(iterator),
    ArgsIterFn = make_native_fn(fun(This, _Args) ->
        sunbeam_js:make_array_like_iterator(This)
    end, <<"values">>, 0),
    promote_fn(ArgsIterFn),
    persistent_term:put({sunbeam_pt, args_iter}, {ArgsIterSym, ArgsIterFn}),
    ok.

extract_plain_val({v, Val}) -> {ok, Val};
extract_plain_val({desc, #{value := Val}}) -> {ok, Val};
extract_plain_val(_) -> error.

resolve_fn_slot({ts_fn, FRef} = FnObj) ->
    case resolve_fn_call(FRef) of
        {ok, Kind, CallSpec} -> {fn, FnObj, Kind, CallSpec};
        error -> {v, FnObj}
    end;
resolve_fn_slot({ts_fast_fn, Tag, F, _, _} = FnObj) ->
    {fn, FnObj, regular, {Tag, F}};
resolve_fn_slot(Val) ->
    {v, Val}.

resolve_ro_fn_slot({ts_fn, FRef} = FnObj) ->
    case resolve_fn_call(FRef) of
        {ok, Kind, CallSpec} -> {ro_fn, FnObj, Kind, CallSpec};
        error -> {ro_v, FnObj}
    end;
resolve_ro_fn_slot({ts_fast_fn, Tag, F, _, _} = FnObj) ->
    {ro_fn, FnObj, regular, {Tag, F}};
resolve_ro_fn_slot(Val) ->
    {ro_v, Val}.

extract_static_slots(Props) ->
    maps:fold(
        fun
            (K, {v, Val}, Acc) -> Acc#{K => resolve_fn_slot(Val)};
            (K, {desc, #{value := Val}}, Acc) -> Acc#{K => resolve_fn_slot(Val)};
            (_K, _GetterOrOther, Acc) -> Acc
        end,
        #{},
        Props
    ).

clear_promoted_protos() ->
    ets:foldl(
        fun
            ({{pc, PRef}, true}, _) ->
                persistent_term:erase({sunbeam_pc, PRef}),
                ok;
            (_, _) -> ok
        end,
        ok,
        sunbeam_promoted_protos
    ),
    ets:delete_all_objects(sunbeam_promoted_protos),
    ets:match_delete(sunbeam_promoted_refs, {{proto, '_'}, '_'}),
    ets:match_delete(sunbeam_promoted_refs, {{proto_dep, '_', '_'}, '_'}),
    persistent_term:erase({sunbeam_pt, arr_proto_pc}),
    persistent_term:erase({sunbeam_pt, str_proto_pc}),
    persistent_term:erase({sunbeam_pt, re_proto}),
    persistent_term:erase({sunbeam_pt, set_proto}),
    persistent_term:erase({sunbeam_pt, map_proto}),
    persistent_term:erase({sunbeam_pt, buf_fast_dispatch}),
    invalidate_const_cache(),
    ok.

invalidate_promoted_protos() ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined -> ok;
        Atomics ->
            case atomics:compare_exchange(Atomics, 3, 0, 1) of
                ok ->
                    ets:foldl(
                        fun
                            ({{pc, PRef}, true}, _) ->
                                persistent_term:erase({sunbeam_pc, PRef}),
                                ok;
                            (_, _) -> ok
                        end,
                        ok,
                        sunbeam_promoted_protos
                    ),
                    persistent_term:erase({sunbeam_pt, arr_proto_pc}),
                    persistent_term:erase({sunbeam_pt, str_proto_pc}),
                    persistent_term:erase({sunbeam_pt, re_proto}),
                    persistent_term:erase({sunbeam_pt, set_proto}),
                    persistent_term:erase({sunbeam_pt, map_proto}),
                    persistent_term:erase({sunbeam_pt, buf_fast_dispatch}),
                    invalidate_const_cache(),
                    ok;
                _ ->
                    ok
            end
    end.

%% Selective ancestor-based invalidation: mutating AncestorRef ONLY evicts flattened
%% prototype chains that actually traverse AncestorRef, leaving unrelated prototypes
%% (e.g. Array.prototype, String.prototype, app.response) 100% hot in persistent_term!
invalidate_promoted_proto_ref(AncestorRef) ->
    case ets:take(sunbeam_promoted_refs, {proto, AncestorRef}) of
        [] -> ok;
        _ ->
            Deps = ets:select(sunbeam_promoted_refs, [{{{proto_dep, AncestorRef, '$1'}, true}, [], ['$1']}]),
            ets:select_delete(sunbeam_promoted_refs, [{{{proto_dep, AncestorRef, '_'}, true}, [], [true]}]),
            ArrPRef = persistent_term:get({sunbeam_pt, arr_proto_ref}, -1),
            StrPRef = persistent_term:get({sunbeam_pt, str_proto_ref}, -1),
            RePRef = persistent_term:get({sunbeam_pt, re_proto_ref}, -1),
            SetPRef = persistent_term:get({sunbeam_pt, set_proto_ref}, -1),
            MapPRef = persistent_term:get({sunbeam_pt, map_proto_ref}, -1),
            BufPRef = persistent_term:get({sunbeam_pt, buf_proto_ref}, -1),
            lists:foreach(
                fun(RootPRef) ->
                    persistent_term:erase({sunbeam_pc, RootPRef}),
                    ets:delete(sunbeam_promoted_protos, {pc, RootPRef}),
                    Evicts = ets:update_counter(sunbeam_promoted_protos, {pc_evict, RootPRef}, {2, 1}, {{pc_evict, RootPRef}, 0}),
                    if Evicts >= 4 ->
                        ets:insert(sunbeam_promoted_protos, {{pc_blacklisted, RootPRef}, true});
                       true -> ok
                    end,
                    if RootPRef =:= ArrPRef -> persistent_term:erase({sunbeam_pt, arr_proto_pc}); true -> ok end,
                    if RootPRef =:= StrPRef -> persistent_term:erase({sunbeam_pt, str_proto_pc}); true -> ok end,
                    if RootPRef =:= RePRef -> persistent_term:erase({sunbeam_pt, re_proto}); true -> ok end,
                    if RootPRef =:= SetPRef -> persistent_term:erase({sunbeam_pt, set_proto}); true -> ok end,
                    if RootPRef =:= MapPRef -> persistent_term:erase({sunbeam_pt, map_proto}); true -> ok end,
                    if RootPRef =:= BufPRef -> persistent_term:erase({sunbeam_pt, buf_fast_dispatch}); true -> ok end
                end,
                Deps
            ),
            invalidate_const_cache(),
            ok
    end.

invalidate_promoted_static(Ref) ->
    invalidate_promoted_ro_obj(Ref).

invalidate_promoted_ro_obj(Ref) ->
    case ets:take(sunbeam_promoted_refs, {ro_obj, Ref}) of
        [] -> ok;
        _ ->
            persistent_term:erase({sunbeam_ro, Ref}),
            invalidate_const_cache(),
            ok
    end.

%%====================================================================
%% JIT-Compiled BEAM Constants Module (sunbeam_const)
%%====================================================================

-define(CONST_COMPILE_OPTS, [from_core, no_line_info, no_copt, no_ssa_opt, no_postopt]).
-define(CONST_INITIAL_SETTLE_MS, 200).
-define(CONST_DEPLOY_SETTLE_MS, 250).
-define(CONST_DEPLOY_COOLDOWN_MS, 3000).
-define(CONST_DEBOUNCE_STEP_MS, 200).
-define(CONST_MAX_INVALIDATIONS, 8).
-define(CONST_MAX_AUTO_COMPILES, 12).
-define(CONST_RECOMPILE_PROMO_DELTA, 128).

%% Bounded clause + literal-pool byte caps (guarantees compile+load < 50ms even with 40k+ PT entries)
-define(CONST_CAP_RO, 512).
-define(CONST_CAP_PC, 256).
-define(CONST_CAP_RC, 512).
-define(CONST_CAP_RA, 384).
-define(CONST_CAP_FC, 3072).
-define(CONST_CAP_PROTO, 256).
-define(CONST_CAP_CTOR, 256).

-define(CONST_MAX_ENTRY_BYTES_PC, 16384).
-define(CONST_MAX_ENTRY_BYTES_RO, 8192).
-define(CONST_MAX_ENTRY_BYTES_RC, 4096).
-define(CONST_MAX_ENTRY_BYTES_RA, 4096).

-define(CONST_MAX_TOTAL_BYTES_PC, 393216).
-define(CONST_MAX_TOTAL_BYTES_RO, 262144).
-define(CONST_MAX_TOTAL_BYTES_RC, 131072).
-define(CONST_MAX_TOTAL_BYTES_RA, 131072).

const_invalidation_backoff_ms(1) -> 500;
const_invalidation_backoff_ms(2) -> 1500;
const_invalidation_backoff_ms(3) -> 3000;
const_invalidation_backoff_ms(_) -> 5000.

const_promo_total(Atomics) ->
    atomics:get(Atomics, 7) +
    atomics:get(Atomics, 8) +
    atomics:get(Atomics, 9) +
    atomics:get(Atomics, 10) +
    atomics:get(Atomics, 11).

const_cache_info() ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined ->
            #{compiled => sunbeam_const:compiled(), state => 0};
        Atomics ->
            #{
                compiled => sunbeam_const:compiled(),
                state => atomics:get(Atomics, 4),
                gen => atomics:get(Atomics, 13),
                invalidations => atomics:get(Atomics, 14),
                last_compile_ms => atomics:get(Atomics, 15),
                compiled_promo_total => atomics:get(Atomics, 16),
                auto_compiles => atomics:get(Atomics, 17),
                last_compile_us => atomics:get(Atomics, 18)
            }
    end.

ensure_const_mgr() ->
    case whereis(sunbeam_const_mgr) of
        undefined ->
            Self = self(),
            Tag = make_ref(),
            _Pid = spawn(fun() -> const_mgr_start(Self, Tag) end),
            receive
                {const_mgr_ready, Tag} -> ok
            after 5000 ->
                error(sunbeam_const_mgr_init_timeout)
            end;
        _Pid ->
            ok
    end.

const_mgr_start(Caller, Tag) ->
    try register(sunbeam_const_mgr, self()) of
        true ->
            StubBin = compile_const_stub_bin(),
            Caller ! {const_mgr_ready, Tag},
            const_mgr_loop(StubBin)
    catch
        error:badarg ->
            wait_for_const_mgr(50),
            Caller ! {const_mgr_ready, Tag}
    end.

wait_for_const_mgr(0) -> ok;
wait_for_const_mgr(N) ->
    case whereis(sunbeam_const_mgr) of
        undefined ->
            timer:sleep(1),
            wait_for_const_mgr(N - 1);
        _ ->
            ok
    end.

compile_const_stub_bin() ->
    CoreMod = build_const_stub_core(),
    {ok, sunbeam_const, Bin} = compile:forms(CoreMod, ?CONST_COMPILE_OPTS),
    Bin.

try_soft_purge(_Mod, 0) ->
    false;
try_soft_purge(Mod, Attempts) ->
    case code:soft_purge(Mod) of
        true ->
            true;
        false ->
            if Attempts > 40 -> erlang:yield();
               true -> timer:sleep(1)
            end,
            try_soft_purge(Mod, Attempts - 1)
    end.

const_mgr_loop(StubBin) ->
    receive
        {load, From, Tag, Atomics, Gen0, Bin, PromoTotal, CompileUs, Mode} ->
            Res = handle_const_mgr_load(Atomics, Gen0, Bin, PromoTotal, CompileUs, Mode),
            From ! {Tag, Res},
            const_mgr_loop(StubBin);
        {invalidate, From, Tag, Atomics} ->
            Res = handle_const_mgr_invalidate(Atomics, StubBin),
            From ! {Tag, Res},
            const_mgr_loop(StubBin);
        {reset, From, Tag} ->
            _ = load_const_stub_now(StubBin),
            From ! {Tag, ok},
            const_mgr_loop(StubBin);
        _ ->
            const_mgr_loop(StubBin)
    end.

handle_const_mgr_load(Atomics, Gen0, Bin, PromoTotal, CompileUs, Mode) ->
    IsCurrent = persistent_term:get({sunbeam_pt, cache_atomics}, undefined) =:= Atomics,
    CurGen = case IsCurrent of
        true -> atomics:get(Atomics, 13);
        false -> -1
    end,
    case IsCurrent andalso CurGen =:= Gen0 of
        false ->
            %% Generation changed (concurrent invalidation or reset/0): NEVER load stale binary!
            case IsCurrent of
                true ->
                    InvCount = atomics:get(Atomics, 14),
                    ShouldRetry = (Mode =:= auto)
                        andalso (InvCount =< ?CONST_MAX_INVALIDATIONS)
                        andalso (atomics:get(Atomics, 17) < ?CONST_MAX_AUTO_COMPILES),
                    NextState = case InvCount > ?CONST_MAX_INVALIDATIONS of
                        true -> 3;
                        false -> 0
                    end,
                    _ = atomics:compare_exchange(Atomics, 4, 1, NextState),
                    {stale, ShouldRetry};
                false ->
                    {stale, false}
            end;
        true ->
            TLoad0 = erlang:monotonic_time(microsecond),
            case try_soft_purge(sunbeam_const, 5) of
                true ->
                    {module, sunbeam_const} = code:load_binary(sunbeam_const, "sunbeam_const.erl", Bin),
                    TotalUs = CompileUs + (erlang:monotonic_time(microsecond) - TLoad0),
                    atomics:put(Atomics, 15, erlang:system_time(millisecond)),
                    atomics:put(Atomics, 16, PromoTotal),
                    atomics:put(Atomics, 18, TotalUs),
                    case Mode of
                        auto -> _ = atomics:add_get(Atomics, 17, 1);
                        force -> ok
                    end,
                    atomics:put(Atomics, 4, 2),
                    ok;
                false ->
                    _ = atomics:compare_exchange(Atomics, 4, 1, 0),
                    purge_busy
            end
    end.

handle_const_mgr_invalidate(Atomics, StubBin) ->
    WasCompiled = sunbeam_const:compiled(),
    case WasCompiled of
        true -> _ = load_const_stub_now(StubBin);
        false -> ok
    end,
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) =:= Atomics of
        false ->
            {ok, false, 0};
        true ->
            case WasCompiled of
                true ->
                    InvCount = atomics:add_get(Atomics, 14, 1),
                    case InvCount > ?CONST_MAX_INVALIDATIONS of
                        true ->
                            atomics:put(Atomics, 4, 3),
                            {ok, false, InvCount};
                        false ->
                            atomics:put(Atomics, 4, 0),
                            {ok, true, InvCount}
                    end;
                false ->
                    %% Already stub (in-flight compile will see bumped Gen and drop Bin).
                    %% Do not consume invalidation quota on bursts before compile completes.
                    {ok, false, atomics:get(Atomics, 14)}
            end
    end.

load_const_stub_now(StubBin) ->
    case sunbeam_const:compiled() of
        false ->
            ok;
        true ->
            case try_soft_purge(sunbeam_const, 50) of
                true ->
                    {module, sunbeam_const} = code:load_binary(sunbeam_const, "sunbeam_const.erl", StubBin),
                    ok;
                false ->
                    ok
            end
    end.

call_const_mgr(Req) ->
    ensure_const_mgr(),
    Pid = whereis(sunbeam_const_mgr),
    Mon = erlang:monitor(process, Pid),
    Tag = make_ref(),
    Msg = case Req of
        {load, Atomics, Gen0, Bin, PromoTotal, CompileUs, Mode} ->
            {load, self(), Tag, Atomics, Gen0, Bin, PromoTotal, CompileUs, Mode};
        {invalidate, Atomics} ->
            {invalidate, self(), Tag, Atomics};
        reset ->
            {reset, self(), Tag}
    end,
    Pid ! Msg,
    receive
        {Tag, Res} ->
            erlang:demonitor(Mon, [flush]),
            Res;
        {'DOWN', Mon, process, Pid, _Reason} ->
            error
    after 5000 ->
        erlang:demonitor(Mon, [flush]),
        timeout
    end.

maybe_schedule_const_compile(Atomics) ->
    maybe_schedule_const_compile(Atomics, ?CONST_INITIAL_SETTLE_MS).

maybe_schedule_const_compile(Atomics, DelayMs) ->
    case persistent_term:get(sunbeam_ref_base, 0) of
        ?POST_INIT_REF_BASE ->
            case atomics:get(Atomics, 4) of
                0 ->
                    case atomics:get(Atomics, 17) < ?CONST_MAX_AUTO_COMPILES
                         andalso atomics:get(Atomics, 14) =< ?CONST_MAX_INVALIDATIONS of
                        true ->
                            case atomics:compare_exchange(Atomics, 4, 0, 1) of
                                ok ->
                                    spawn_const_compiler(Atomics, DelayMs);
                                _ ->
                                    ok
                            end;
                        false ->
                            ok
                    end;
                2 ->
                    %% Already compiled: if a newly deployed app promoted >= delta new entries
                    %% and cooldown has elapsed, schedule one debounced refresh while keeping
                    %% the current valid sunbeam_const active during compilation.
                    CurTotal = const_promo_total(Atomics),
                    LastTotal = atomics:get(Atomics, 16),
                    case (CurTotal - LastTotal) >= ?CONST_RECOMPILE_PROMO_DELTA
                         andalso atomics:get(Atomics, 17) < ?CONST_MAX_AUTO_COMPILES
                         andalso atomics:get(Atomics, 14) =< ?CONST_MAX_INVALIDATIONS of
                        true ->
                            NowMs = erlang:system_time(millisecond),
                            LastMs = atomics:get(Atomics, 15),
                            case (NowMs - LastMs) >= ?CONST_DEPLOY_COOLDOWN_MS of
                                true ->
                                    case atomics:compare_exchange(Atomics, 4, 2, 1) of
                                        ok ->
                                            spawn_const_compiler(Atomics, ?CONST_DEPLOY_SETTLE_MS);
                                        _ ->
                                            ok
                                    end;
                                false ->
                                    ok
                            end;
                        false ->
                            ok
                    end;
                _ ->
                    ok
            end;
        _ ->
            ok
    end.

maybe_schedule_const_compile_current() ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined -> ok;
        Atomics -> maybe_schedule_const_compile(Atomics, ?CONST_DEPLOY_SETTLE_MS)
    end.

spawn_const_compiler(Atomics, DelayMs) ->
    spawn(fun() ->
        sunbeam_gc:mark_quiescent([]),
        try
            settle_wait(Atomics, DelayMs, 3),
            case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) =:= Atomics
                 andalso atomics:get(Atomics, 4) =:= 1 of
                true ->
                    case do_compile_const_cache(Atomics, auto) of
                        {stale, true} ->
                            Inv = max(1, atomics:get(Atomics, 14)),
                            maybe_schedule_const_compile(Atomics, const_invalidation_backoff_ms(Inv));
                        _ ->
                            ok
                    end;
                false ->
                    ok
            end
        catch
            _:_ ->
                _ = atomics:compare_exchange(Atomics, 4, 1, 0),
                ok
        end
    end),
    ok.

settle_wait(_Atomics, _DelayMs, 0) ->
    ok;
settle_wait(Atomics, DelayMs, Retries) ->
    GenBefore = atomics:get(Atomics, 13),
    timer:sleep(DelayMs),
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) =:= Atomics
         andalso atomics:get(Atomics, 4) =:= 1 of
        false ->
            ok;
        true ->
            case atomics:get(Atomics, 13) of
                GenBefore ->
                    ok;
                _Changed ->
                    settle_wait(Atomics, ?CONST_DEBOUNCE_STEP_MS, Retries - 1)
            end
    end.

compile_const_cache() ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined ->
            ok;
        Atomics ->
            atomics:put(Atomics, 4, 1),
            _ = do_compile_const_cache(Atomics, force),
            ok
    end.

do_compile_const_cache(Atomics, Mode) ->
    try
        Gen0 = atomics:get(Atomics, 13),
        PromoTotal = const_promo_total(Atomics),
        T0 = erlang:monotonic_time(microsecond),
        Entries = persistent_term:get(),
        {Ro, Pc, Rc, Ra, Fc, Proto, Ctor} = select_const_entries(Entries),
        CoreMod = build_const_core(Ro, Pc, Rc, Ra, Fc, Proto, Ctor),
        case compile:forms(CoreMod, ?CONST_COMPILE_OPTS) of
            {ok, sunbeam_const, Bin} ->
                CompileUs = erlang:monotonic_time(microsecond) - T0,
                call_const_mgr({load, Atomics, Gen0, Bin, PromoTotal, CompileUs, Mode});
            _ ->
                _ = atomics:compare_exchange(Atomics, 4, 1, 0),
                error
        end
    catch
        _:_ ->
            _ = atomics:compare_exchange(Atomics, 4, 1, 0),
            error
    end.

invalidate_const_cache() ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined ->
            ok;
        Atomics ->
            %% Bump generation FIRST so any in-flight compiler cannot commit a stale snapshot!
            _ = atomics:add_get(Atomics, 13, 1),
            case atomics:get(Atomics, 4) of
                0 ->
                    ok;
                3 ->
                    ok;
                _ ->
                    case call_const_mgr({invalidate, Atomics}) of
                        {ok, true, InvCount} ->
                            DelayMs = const_invalidation_backoff_ms(InvCount),
                            maybe_schedule_const_compile(Atomics, DelayMs);
                        _ ->
                            ok
                    end
            end
    end.

reset_const_cache() ->
    _ = call_const_mgr(reset),
    ok.

select_const_entries(Entries) ->
    {RoRaw, PcRaw, RcRaw, RaRaw, FcRaw, ProtoRaw, CtorRaw} =
        partition_const_raw(Entries, [], [], [], [], [], [], []),
    {
        select_bounded_sized(RoRaw, ?CONST_CAP_RO, ?CONST_MAX_ENTRY_BYTES_RO, ?CONST_MAX_TOTAL_BYTES_RO, fun sanitize_ro_val/1),
        select_bounded_sized(PcRaw, ?CONST_CAP_PC, ?CONST_MAX_ENTRY_BYTES_PC, ?CONST_MAX_TOTAL_BYTES_PC, fun sanitize_chain_map/1),
        select_bounded_sized(RcRaw, ?CONST_CAP_RC, ?CONST_MAX_ENTRY_BYTES_RC, ?CONST_MAX_TOTAL_BYTES_RC, fun sanitize_const_safe/1),
        select_bounded_sized(RaRaw, ?CONST_CAP_RA, ?CONST_MAX_ENTRY_BYTES_RA, ?CONST_MAX_TOTAL_BYTES_RA, fun sanitize_const_safe/1),
        select_bounded_fc(FcRaw, ?CONST_CAP_FC),
        select_safe_atoms(ProtoRaw, ?CONST_CAP_PROTO),
        select_safe_atoms(CtorRaw, ?CONST_CAP_CTOR)
    }.

%% O(N) first pass: bucket raw persistent_term tuples by tag WITHOUT deep-walking all 40k+ values!
%% Deep external_size + sanitize_*/is_const_safe only runs on the bounded candidate window.
partition_const_raw([], Ro, Pc, Rc, Ra, Fc, Proto, Ctor) ->
    {Ro, Pc, Rc, Ra, Fc, Proto, Ctor};
partition_const_raw([{{sunbeam_ro, Ref}, Val} | Rest], Ro, Pc, Rc, Ra, Fc, Proto, Ctor)
  when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    partition_const_raw(Rest, [{Ref, Val} | Ro], Pc, Rc, Ra, Fc, Proto, Ctor);
partition_const_raw([{{sunbeam_pc, Ref}, ChainMap} | Rest], Ro, Pc, Rc, Ra, Fc, Proto, Ctor)
  when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_map(ChainMap) ->
    partition_const_raw(Rest, Ro, [{Ref, ChainMap} | Pc], Rc, Ra, Fc, Proto, Ctor);
partition_const_raw([{{sunbeam_rc, Ref}, Val} | Rest], Ro, Pc, Rc, Ra, Fc, Proto, Ctor)
  when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    partition_const_raw(Rest, Ro, Pc, [{Ref, Val} | Rc], Ra, Fc, Proto, Ctor);
partition_const_raw([{{sunbeam_ra, Ref}, Snap} | Rest], Ro, Pc, Rc, Ra, Fc, Proto, Ctor)
  when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    partition_const_raw(Rest, Ro, Pc, Rc, [{Ref, Snap} | Ra], Fc, Proto, Ctor);
partition_const_raw([{{sunbeam_fc, Ref}, Slot} | Rest], Ro, Pc, Rc, Ra, Fc, Proto, Ctor)
  when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    partition_const_raw(Rest, Ro, Pc, Rc, Ra, [{Ref, Slot} | Fc], Proto, Ctor);
partition_const_raw([{{sunbeam_proto, Name}, Val} | Rest], Ro, Pc, Rc, Ra, Fc, Proto, Ctor)
  when is_atom(Name) ->
    partition_const_raw(Rest, Ro, Pc, Rc, Ra, Fc, [{Name, Val} | Proto], Ctor);
partition_const_raw([{{sunbeam_ctor, Name}, Val} | Rest], Ro, Pc, Rc, Ra, Fc, Proto, Ctor)
  when is_atom(Name) ->
    partition_const_raw(Rest, Ro, Pc, Rc, Ra, Fc, Proto, [{Name, Val} | Ctor]);
partition_const_raw([_ | Rest], Ro, Pc, Rc, Ra, Fc, Proto, Ctor) ->
    partition_const_raw(Rest, Ro, Pc, Rc, Ra, Fc, Proto, Ctor).

sanitize_const_safe(Val) ->
    case is_const_safe(Val) of
        true -> {ok, Val};
        false -> error
    end.

%% Keep core boot built-ins (lowest Refs) + hottest recently-deployed app entries (highest Refs)
%% within both clause count and total literal-pool byte budget. Only sanitizes candidates we inspect!
select_bounded_sized(Items, MaxCount, MaxEntryBytes, MaxTotalBytes, SanitizeFun) ->
    Sorted = lists:keysort(1, Items),
    N = length(Sorted),
    case N =< MaxCount of
        true ->
            {Kept, _Used} = filter_sized(Sorted, MaxCount, MaxEntryBytes, MaxTotalBytes, SanitizeFun, 0, []),
            Kept;
        false ->
            BootQuota = MaxCount div 3,
            AppQuota = MaxCount - BootQuota,
            BootCandLimit = min(N, BootQuota * 2),
            {BootCand, Rest} = lists:split(BootCandLimit, Sorted),
            {BootKept, BootUsed} = filter_sized(BootCand, BootQuota, MaxEntryBytes, MaxTotalBytes div 2, SanitizeFun, 0, []),
            AppCandRev = lists:sublist(lists:reverse(Rest), AppQuota * 2),
            {AppKept, _AppUsed} = filter_sized(AppCandRev, AppQuota, MaxEntryBytes, MaxTotalBytes - BootUsed, SanitizeFun, 0, []),
            lists:keysort(1, BootKept ++ AppKept)
    end.

filter_sized([], _RemCount, _MaxEntry, _RemBytes, _SanitizeFun, Used, Acc) ->
    {lists:reverse(Acc), Used};
filter_sized(_List, 0, _MaxEntry, _RemBytes, _SanitizeFun, Used, Acc) ->
    {lists:reverse(Acc), Used};
filter_sized([{K, V} | Rest], RemCount, MaxEntry, RemBytes, SanitizeFun, Used, Acc) ->
    Sz = erlang:external_size(V),
    case Sz =< MaxEntry andalso Sz =< RemBytes of
        false ->
            filter_sized(Rest, RemCount, MaxEntry, RemBytes, SanitizeFun, Used, Acc);
        true ->
            case SanitizeFun(V) of
                {ok, Safe} ->
                    filter_sized(Rest, RemCount - 1, MaxEntry, RemBytes - Sz, SanitizeFun, Used + Sz, [{K, Safe} | Acc]);
                error ->
                    filter_sized(Rest, RemCount, MaxEntry, RemBytes, SanitizeFun, Used, Acc)
            end
    end.

select_bounded_fc(Items, MaxCount) ->
    Sorted = lists:keysort(1, Items),
    N = length(Sorted),
    case N =< MaxCount of
        true ->
            filter_safe_count(Sorted, MaxCount, []);
        false ->
            BootQuota = MaxCount div 3,
            AppQuota = MaxCount - BootQuota,
            BootCandLimit = min(N, BootQuota * 2),
            {BootCand, Rest} = lists:split(BootCandLimit, Sorted),
            BootKept = filter_safe_count(BootCand, BootQuota, []),
            AppCandRev = lists:sublist(lists:reverse(Rest), AppQuota * 2),
            AppKept = filter_safe_count(AppCandRev, AppQuota, []),
            lists:keysort(1, BootKept ++ AppKept)
    end.

filter_safe_count([], _Rem, Acc) ->
    lists:reverse(Acc);
filter_safe_count(_List, 0, Acc) ->
    lists:reverse(Acc);
filter_safe_count([{K, V} | Rest], Rem, Acc) ->
    case is_const_safe(V) of
        true -> filter_safe_count(Rest, Rem - 1, [{K, V} | Acc]);
        false -> filter_safe_count(Rest, Rem, Acc)
    end.

select_safe_atoms(Items, MaxCount) ->
    filter_safe_count(lists:keysort(1, Items), MaxCount, []).

sanitize_ro_val({static, StaticMap, Entry}) ->
    case is_const_safe(Entry) of
        false ->
            error;
        true ->
            case sanitize_chain_map(StaticMap) of
                {ok, SafeMap} -> {ok, {static, SafeMap, Entry}};
                error -> error
            end
    end;
sanitize_ro_val(Val) ->
    case is_const_safe(Val) of
        true -> {ok, Val};
        false -> error
    end.

%% Degrade any local-fun {fn, FnObj, Kind, CallSpec} slot in a prototype/static map
%% to {v, FnObj} (100% identical semantics via FnObj ref!) so the entire map compiles!
sanitize_chain_map(Map) ->
    try
        Safe = maps:map(
            fun
                (K, {fn, FnObj, Kind, CallSpec}) ->
                    case is_const_safe(K) andalso is_const_safe(FnObj) of
                        false -> throw(unsafe);
                        true ->
                            case is_const_safe(CallSpec) of
                                true -> {fn, FnObj, Kind, CallSpec};
                                false -> {v, FnObj}
                            end
                    end;
                (K, {ro_fn, FnObj, Kind, CallSpec}) ->
                    case is_const_safe(K) andalso is_const_safe(FnObj) of
                        false -> throw(unsafe);
                        true ->
                            case is_const_safe(CallSpec) of
                                true -> {ro_fn, FnObj, Kind, CallSpec};
                                false -> {ro_v, FnObj}
                            end
                    end;
                (K, V) ->
                    case is_const_safe(K) andalso is_const_safe(V) of
                        true -> V;
                        false -> throw(unsafe)
                    end
            end,
            Map
        ),
        {ok, Safe}
    catch
        throw:unsafe -> error
    end.

is_const_safe(T) when is_integer(T); is_float(T); is_atom(T); is_binary(T) -> true;
is_const_safe([]) -> true;
is_const_safe([H | T]) -> is_const_safe(H) andalso is_const_safe(T);
is_const_safe(T) when is_tuple(T) -> is_const_safe_tuple(T, 1, tuple_size(T));
is_const_safe(M) when is_map(M) -> is_const_safe_iter(maps:next(maps:iterator(M)));
is_const_safe(F) when is_function(F) ->
    erlang:fun_info(F, type) =:= {type, external};
is_const_safe(_) -> false.

is_const_safe_tuple(_T, I, Sz) when I > Sz -> true;
is_const_safe_tuple(T, I, Sz) ->
    is_const_safe(element(I, T)) andalso is_const_safe_tuple(T, I + 1, Sz).

is_const_safe_iter(none) -> true;
is_const_safe_iter({K, V, Iter}) ->
    is_const_safe(K) andalso is_const_safe(V) andalso is_const_safe_iter(maps:next(Iter)).

build_core_lookup_fn(Name, Pairs, DefaultAtom) ->
    Var = cerl:c_var('K'),
    Clauses = [cerl:c_clause([cerl:abstract(K)], cerl:abstract(V)) || {K, V} <- Pairs]
              ++ [cerl:c_clause([cerl:c_var('_')], cerl:c_atom(DefaultAtom))],
    {cerl:c_fname(Name, 1), cerl:c_fun([Var], cerl:c_case(Var, Clauses))}.

build_core_module_info_defs() ->
    KeyVar = cerl:c_var('Key'),
    [
        {cerl:c_fname(module_info, 0),
         cerl:c_fun([], cerl:c_call(cerl:c_atom(erlang), cerl:c_atom(get_module_info), [cerl:c_atom(sunbeam_const)]))},
        {cerl:c_fname(module_info, 1),
         cerl:c_fun([KeyVar], cerl:c_call(cerl:c_atom(erlang), cerl:c_atom(get_module_info), [cerl:c_atom(sunbeam_const), KeyVar]))}
    ].

build_const_core(Ro, Pc, Rc, Ra, Fc, Proto, Ctor) ->
    Exports = [
        cerl:c_fname(ro, 1), cerl:c_fname(pc, 1), cerl:c_fname(rc, 1),
        cerl:c_fname(ra, 1), cerl:c_fname(fc, 1), cerl:c_fname(proto, 1),
        cerl:c_fname(ctor, 1), cerl:c_fname(compiled, 0),
        cerl:c_fname(module_info, 0), cerl:c_fname(module_info, 1)
    ],
    Defs = [
        build_core_lookup_fn(ro, Ro, undefined),
        build_core_lookup_fn(pc, Pc, undefined),
        build_core_lookup_fn(rc, Rc, '$sunbeam_cell_miss'),
        build_core_lookup_fn(ra, Ra, undefined),
        build_core_lookup_fn(fc, Fc, undefined),
        build_core_lookup_fn(proto, Proto, undefined),
        build_core_lookup_fn(ctor, Ctor, undefined),
        {cerl:c_fname(compiled, 0), cerl:c_fun([], cerl:c_atom(true))}
    ] ++ build_core_module_info_defs(),
    cerl:c_module(cerl:c_atom(sunbeam_const), Exports, [], Defs).

build_const_stub_core() ->
    Exports = [
        cerl:c_fname(ro, 1), cerl:c_fname(pc, 1), cerl:c_fname(rc, 1),
        cerl:c_fname(ra, 1), cerl:c_fname(fc, 1), cerl:c_fname(proto, 1),
        cerl:c_fname(ctor, 1), cerl:c_fname(compiled, 0),
        cerl:c_fname(module_info, 0), cerl:c_fname(module_info, 1)
    ],
    Defs = [
        build_core_lookup_fn(ro, [], undefined),
        build_core_lookup_fn(pc, [], undefined),
        build_core_lookup_fn(rc, [], '$sunbeam_cell_miss'),
        build_core_lookup_fn(ra, [], undefined),
        build_core_lookup_fn(fc, [], undefined),
        build_core_lookup_fn(proto, [], undefined),
        build_core_lookup_fn(ctor, [], undefined),
        {cerl:c_fname(compiled, 0), cerl:c_fun([], cerl:c_atom(false))}
    ] ++ build_core_module_info_defs(),
    cerl:c_module(cerl:c_atom(sunbeam_const), Exports, [], Defs).

can_promote_ro() ->
    erlang:get(sunbeam_arena_active) =/= undefined orelse
        (persistent_term:get(sunbeam_ref_base, 0) =:= ?POST_INIT_REF_BASE andalso
         erlang:get(sunbeam_init_phase) =/= true).

promote_ro_obj(_Ref, #{mutable := true}) ->
    ok;
promote_ro_obj(_Ref, #{ro_promoted := true}) ->
    ok;
promote_ro_obj(_Ref, #{type := obj, props := Props}) when map_size(Props) =:= 0 ->
    ok;
promote_ro_obj(_Ref, #{type := Type, items := Items})
  when (Type =:= map orelse Type =:= set), map_size(Items) =:= 0 ->
    ok;
promote_ro_obj(_Ref, #{type := fn, kind := regular, props := Props}) when not is_map_key(<<"prototype">>, Props) ->
    ok;
promote_ro_obj(Ref, #{type := Type} = Entry)
  when is_integer(Ref), Ref < ?POST_INIT_REF_BASE,
       (Type =:= obj orelse Type =:= fn orelse Type =:= regexp orelse Type =:= set orelse Type =:= map) ->
    case (Type =:= set orelse Type =:= map) andalso maps:get(weak, Entry, false) =:= true of
        true -> ok;
        false ->
            case can_promote_ro() of
        false -> ok;
        true ->
            case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                true -> ok;
                false ->
                    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
                        undefined -> ok;
                        Atomics ->
                            case atomics:get(Atomics, 9) < 65536 of
                                false -> ok;
                                true ->
                                    case ets:insert_new(sunbeam_promoted_protos, {{ro, Ref}, true}) of
                                        false -> ok;
                                        true ->
                                            %% Mark watched in ETS BEFORE publishing to persistent_term so any
                                            %% concurrent writer is guaranteed to invalidate!
                                            case ets:lookup(sunbeam_heap, Ref) of
                                                [{Ref, #{mutable := true}}] ->
                                                    ok;
                                                [{Ref, #{type := T} = CurEntry}]
                                                  when T =:= obj; T =:= fn; T =:= regexp;
                                                       ((T =:= set orelse T =:= map) andalso not is_map_key(weak, CurEntry));
                                                       T =:= set; T =:= map ->
                                                    case (T =:= set orelse T =:= map) andalso maps:get(weak, CurEntry, false) =:= true of
                                                        true -> ok;
                                                        false ->
                                                            Watched = CurEntry#{watched => true, ro_promoted => true},
                                                            ets:insert(sunbeam_promoted_refs, {{ro_obj, Ref}, true}),
                                                            ets:insert(sunbeam_heap, {Ref, Watched}),
                                                            _ = atomics:add_get(Atomics, 9, 1),
                                                            persistent_term:put({sunbeam_ro, Ref}, {ro, Watched}),
                                                            maybe_schedule_const_compile(Atomics),
                                                            ok
                                                    end;
                                                _ ->
                                                    ok
                                            end
                                    end
                            end
                    end
            end
    end
    end;
promote_ro_obj(_, _) ->
    ok.

promote_ro_fn_lite(Ref, Kind, CallSpec, Name, Arity) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case can_promote_ro() of
        false -> ok;
        true ->
            case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
                undefined -> ok;
                Atomics ->
                    case atomics:get(Atomics, 9) < 65536 of
                        false -> ok;
                        true ->
                            case ets:insert_new(sunbeam_promoted_protos, {{ro, Ref}, true}) of
                                false -> ok;
                                true ->
                                    case ets:lookup(sunbeam_heap, Ref) of
                                        [{Ref, fn_lite, Kind, CallSpec, Name, Arity}] ->
                                            ets:insert(sunbeam_promoted_refs, {{ro_obj, Ref}, true}),
                                            _ = atomics:add_get(Atomics, 9, 1),
                                            persistent_term:put({sunbeam_ro, Ref}, {fn_lite, Kind, CallSpec, Name, Arity}),
                                            %% Dekker post-check: abort if materialized/mutated concurrently!
                                            case ets:lookup(sunbeam_heap, Ref) of
                                                [{Ref, fn_lite, _, _, _, _}] ->
                                                    maybe_schedule_const_compile(Atomics),
                                                    ok;
                                                _ -> invalidate_promoted_ro_obj(Ref)
                                            end;
                                        _ ->
                                            ok
                                    end
                            end
                    end
            end
    end;
promote_ro_fn_lite(_, _, _, _, _) ->
    ok.

promote_ro_arr(Ref, Len) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_integer(Len), Len >= 0, Len =< 256 ->
    case can_promote_ro() of
        false -> ok;
        true ->
            case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
                undefined -> ok;
                Atomics ->
                    case atomics:get(Atomics, 11) < 16384 of
                        false -> ok;
                        true ->
                            case ets:insert_new(sunbeam_promoted_protos, {{ro_arr, Ref}, true}) of
                                false -> ok;
                                true ->
                                    ets:insert(sunbeam_promoted_refs, {{ro_arr, Ref}, true}),
                                    case ets:select_replace(sunbeam_arr_len, [{{Ref, '$1', 0, clean}, [], [{{Ref, '$1', 0, watched}}]}]) of
                                        1 ->
                                            case ets:lookup(sunbeam_arr_len, Ref) of
                                                [{Ref, CurLen, 0, watched}] when CurLen >= 0, CurLen =< 256 ->
                                                    Snap = snapshot_ro_arr(Ref, CurLen),
                                                    _ = atomics:add_get(Atomics, 11, 1),
                                                    persistent_term:put({sunbeam_ra, Ref}, Snap),
                                                    maybe_schedule_const_compile(Atomics),
                                                    %% Dekker post-check: abort if mutated concurrently!
                                                    case ets:lookup(sunbeam_arr_len, Ref) of
                                                        [{Ref, CurLen, 0, watched}] -> ok;
                                                        _ -> invalidate_ro_arr(Ref)
                                                    end;
                                                _ ->
                                                    invalidate_ro_arr(Ref)
                                            end;
                                        0 ->
                                            ets:delete(sunbeam_promoted_refs, {ro_arr, Ref}),
                                            ok
                                    end
                            end
                    end
            end
    end;
promote_ro_arr(_, _) ->
    ok.

snapshot_ro_arr(Ref, Len) ->
    snapshot_ro_arr_loop(Ref, 0, Len, [], #{}, true).

snapshot_ro_arr_loop(_Ref, Idx, Len, AccRev, _Map, true) when Idx >= Len ->
    {dense, Len, list_to_tuple(lists:reverse(AccRev))};
snapshot_ro_arr_loop(_Ref, Idx, Len, _AccRev, Map, false) when Idx >= Len ->
    {sparse, Len, Map};
snapshot_ro_arr_loop(Ref, Idx, Len, AccRev, Map, IsDense) ->
    case ets:lookup(sunbeam_arr_elems, {Ref, Idx}) of
        [{{Ref, Idx}, Val}] ->
            snapshot_ro_arr_loop(Ref, Idx + 1, Len, [Val | AccRev], Map#{Idx => Val}, IsDense);
        [] ->
            snapshot_ro_arr_loop(Ref, Idx + 1, Len, AccRev, Map, false)
    end.

invalidate_ro_arr(Ref) ->
    case ets:take(sunbeam_promoted_refs, {ro_arr, Ref}) of
        [] -> ok;
        _ ->
            persistent_term:erase({sunbeam_ra, Ref}),
            invalidate_const_cache(),
            ok
    end.

invalidate_global_snap() ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined -> ok;
        Atomics ->
            case atomics:compare_exchange(Atomics, 1, 0, 1) of
                ok ->
                    persistent_term:erase({sunbeam_pt, global_snap}),
                    ok;
                _ ->
                    ok
            end
    end.

%% Selective per-key eviction from global_snap so polyfilling or deleting one global
%% (e.g. globalThis.Response or globalThis.fetch) keeps all other 200+ built-ins hot in PT!
invalidate_global_key(Key) ->
    case persistent_term:get({sunbeam_pt, global_snap}, undefined) of
        undefined -> ok;
        Snap ->
            case maps:is_key(Key, Snap) of
                true ->
                    persistent_term:put({sunbeam_pt, global_snap}, maps:remove(Key, Snap)),
                    ok;
                false ->
                    ok
            end
    end.

%% Update an existing global_snap entry in place for low-frequency boot polyfills
%% (e.g. globalThis.Response = PatchedResponse) so hot globals never drop to 30KB ETS copies!
update_global_key(Key, Val) ->
    case persistent_term:get({sunbeam_pt, global_snap}, undefined) of
        undefined -> ok;
        Snap ->
            case maps:is_key(Key, Snap) of
                false -> ok;
                true ->
                    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
                        undefined ->
                            persistent_term:put({sunbeam_pt, global_snap}, maps:remove(Key, Snap));
                        Atomics ->
                            case atomics:add_get(Atomics, 1, 1) =< 32 of
                                true ->
                                    persistent_term:put({sunbeam_pt, global_snap}, Snap#{Key => Val});
                                false ->
                                    persistent_term:put({sunbeam_pt, global_snap}, maps:remove(Key, Snap))
                            end
                    end,
                    ok
            end
    end.

refresh_global_snap(GProps) when is_map(GProps) ->
    case persistent_term:get({sunbeam_pt, global_snap}, undefined) of
        undefined -> ok;
        Snap ->
            %% Only evict keys whose value actually changed or was deleted.
            %% Untouched built-ins (Object, Array, Date, Map, Set, Promise, JSON, ...)
            %% stay 100% hot in persistent_term forever with zero churn on unrelated writes!
            Changed = maps:fold(
                fun(K, OldV, Acc) ->
                    case maps:find(K, GProps) of
                        {ok, {v, OldV}} -> Acc;
                        {ok, {desc, #{value := OldV}}} -> Acc;
                        _ -> [K | Acc]
                    end
                end,
                [],
                Snap
            ),
            case Changed of
                [] -> ok;
                _ ->
                    persistent_term:put({sunbeam_pt, global_snap}, maps:without(Changed, Snap)),
                    ok
            end
    end.

promote_fn({ts_fn, {lref, _, _}}) -> ok;
promote_fn({ts_fn, Ref}) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined -> ok;
        Atomics ->
            case atomics:get(Atomics, 8) < 65536 of
                true ->
                    case resolve_fn_call(Ref) of
                        {ok, Kind, CallSpec} ->
                            promote_fn_entry(Ref, Kind, CallSpec, Atomics);
                        error -> ok
                    end;
                false -> ok
            end
    end;
promote_fn(_) -> ok.

promote_fn_entry(Ref, Kind, CallSpec, Atomics) ->
    case ets:insert_new(sunbeam_promoted_fns, {Ref, true}) of
        true ->
            _ = atomics:add_get(Atomics, 8, 1),
            persistent_term:put({sunbeam_fc, Ref}, {Kind, CallSpec}),
            ok;
        false ->
            ok
    end.

promote_static({_, {lref, _, _}}) -> ok;
promote_static({Tag, Ref}) when (Tag =:= ts_obj orelse Tag =:= ts_fn), is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined -> ok;
        Atomics ->
            case ets:insert_new(sunbeam_promoted_protos, {{ro, Ref}, true}) of
                true ->
                    case sunbeam_js:get_heap(Ref) of
                        #{props := Props} = Entry ->
                            Flat = extract_static_slots(Props),
                            Watched = Entry#{watched => true, ro_promoted => true},
                            ets:insert(sunbeam_promoted_refs, {{ro_obj, Ref}, true}),
                            ets:insert(sunbeam_heap, {Ref, Watched}),
                            persistent_term:put({sunbeam_ro, Ref}, {static, Flat, Watched}),
                            maps:foreach(
                                fun
                                    (_K, {fn, FnObj, _, _}) -> promote_fn(FnObj);
                                    (_, _) -> ok
                                end,
                                Flat
                            ),
                            case can_promote_ro() of
                                true -> maybe_schedule_const_compile(Atomics);
                                false -> ok
                            end,
                            ok;
                        _ -> ok
                    end;
                false -> ok
            end
    end;
promote_static(_) -> ok.

promote_proto({_, {lref, _, _}}) -> ok;
promote_proto({Tag, PRef}) when (Tag =:= ts_obj orelse Tag =:= ts_fn), is_integer(PRef), PRef < ?POST_INIT_REF_BASE ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined -> ok;
        Atomics ->
            case atomics:get(Atomics, 3) =:= 0
                 andalso atomics:get(Atomics, 7) < 8192
                 andalso (not ets:member(sunbeam_promoted_protos, {pc_blacklisted, PRef})) of
                true ->
                    case ets:insert_new(sunbeam_promoted_protos, {{pc, PRef}, true}) of
                        true ->
                            case build_proto_chain_snap(PRef, #{}, #{}) of
                                {ok, ChainMap, VisitedRefs} ->
                                    _ = atomics:add_get(Atomics, 7, 1),
                                    maps:foreach(
                                        fun(VRef, _) ->
                                            ets:insert(sunbeam_promoted_refs, {{proto, VRef}, true}),
                                            ets:insert(sunbeam_promoted_refs, {{proto_dep, VRef, PRef}, true}),
                                            sunbeam_js:mark_watched(VRef)
                                        end,
                                        VisitedRefs
                                    ),
                                    persistent_term:put({sunbeam_pc, PRef}, ChainMap),
                                    %% Promote all method/getter/setter functions on this prototype into persistent_term too!
                                    maps:foreach(
                                        fun
                                            (_K, {fn, FnObj, _, _}) -> promote_fn(FnObj);
                                            (_K, {ro_fn, FnObj, _, _}) -> promote_fn(FnObj);
                                            (_K, {get, {ts_fn, _} = Fn}) -> promote_fn(Fn);
                                            (_K, {acc, G, S}) ->
                                                case G of {ts_fn, _} -> promote_fn(G); _ -> ok end,
                                                case S of {ts_fn, _} -> promote_fn(S); _ -> ok end;
                                            (_, _) -> ok
                                        end,
                                        ChainMap
                                    ),
                                    case can_promote_ro() of
                                        true -> maybe_schedule_const_compile(Atomics);
                                        false -> ok
                                    end,
                                    ok;
                                uncacheable ->
                                    ets:delete(sunbeam_promoted_protos, {pc, PRef}),
                                    ok
                            end;
                        false -> ok
                    end;
                false -> ok
            end
    end;
promote_proto(_) -> ok.

promote_node_module(Normalized, ModExports) ->
    case ets:insert_new(sunbeam_state, {{node_promoted, Normalized}, true}) of
        true ->
            promote_static(ModExports),
            case ModExports of
                {Tag, Ref} when Tag =:= ts_obj; Tag =:= ts_fn ->
                    case sunbeam_js:get_heap(Ref) of
                        #{props := Props} ->
                            maps:foreach(
                                fun(_K, Desc) ->
                                    case extract_plain_val(Desc) of
                                        {ok, {ts_fn, CtorRef} = Fn} ->
                                            promote_fn(Fn),
                                            case sunbeam_js:get_heap(CtorRef) of
                                                #{props := #{<<"prototype">> := PDesc}} ->
                                                    case extract_plain_val(PDesc) of
                                                        {ok, PObj} -> promote_proto(PObj);
                                                        _ -> ok
                                                    end;
                                                _ -> ok
                                            end;
                                        {ok, {ts_obj, _} = SubObj} ->
                                            promote_static(SubObj);
                                        _ -> ok
                                    end
                                end,
                                Props
                            );
                        _ -> ok
                    end;
                _ -> ok
            end;
        false ->
            ok
    end.

extract_plain_props(Props) ->
    maps:fold(
        fun
            (K, {v, Val}, Acc) -> Acc#{K => Val};
            (K, {desc, #{value := Val}}, Acc) -> Acc#{K => Val};
            (_K, _GetterOrOther, Acc) -> Acc
        end,
        #{},
        Props
    ).

build_proto_chain_snap(Ref, ChainMap, RefAcc) ->
    case maps:is_key(Ref, RefAcc) of
        true ->
            {ok, ChainMap, RefAcc};
        false ->
            case sunbeam_js:get_heap(Ref) of
                #{props := Props} = Entry ->
                    RefAcc1 = RefAcc#{Ref => true},
                    ChainMap1 = maps:fold(
                        fun(K, Desc, Acc) ->
                            case maps:is_key(K, Acc) of
                                true -> Acc;
                                false ->
                                    case Desc of
                                        {v, V} -> Acc#{K => resolve_fn_slot(V)};
                                        {desc, #{set := S} = DM} when S =/= undefined ->
                                            Acc#{K => {acc, maps:get(get, DM, undefined), S}};
                                        {desc, #{get := G}} ->
                                            Acc#{K => {get, G}};
                                        {desc, #{set := undefined}} ->
                                            Acc#{K => {get, undefined}};
                                        {desc, #{value := V, writable := false}} ->
                                            Acc#{K => resolve_ro_fn_slot(V)};
                                        {desc, #{value := V}} ->
                                            Acc#{K => resolve_fn_slot(V)};
                                        {desc, _} ->
                                            Acc#{K => {ro_v, undefined}}
                                    end
                            end
                        end,
                        ChainMap,
                        Props
                    ),
                    case maps:get(proto, Entry, undefined) of
                        undefined -> {ok, ChainMap1, RefAcc1};
                        null -> {ok, ChainMap1, RefAcc1};
                        {_, {lref, _, _}} -> uncacheable;
                        {Tag, NextRef} when Tag =:= ts_obj; Tag =:= ts_fn ->
                            build_proto_chain_snap(NextRef, ChainMap1, RefAcc1);
                        _ ->
                            uncacheable
                    end;
                _ ->
                    {ok, ChainMap, RefAcc}
            end
    end.

register_fn_call(Ref, Kind, CallSpec) ->
    ets:insert(sunbeam_fn_call, {Ref, Kind, CallSpec}),
    if is_integer(Ref), Ref < ?POST_INIT_REF_BASE -> sunbeam_gc:remember(Ref); true -> ok end,
    ok.

resolve_fn_call({lref, Tab, Id}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {fn_lite, Kind, CallSpec, _, _} -> {ok, Kind, CallSpec};
                #{kind := Kind, call := CallSpec} -> {ok, Kind, CallSpec};
                _ -> error
            end;
        _ ->
            case ets:lookup(real_arena_tab(Tab), Id) of
                [{Id, fn_lite, Kind, CallSpec, _, _}] -> {ok, Kind, CallSpec};
                [{Id, #{kind := Kind, call := CallSpec}}] -> {ok, Kind, CallSpec};
                _ -> error
            end
    end;
resolve_fn_call(Ref) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            {ok, Kind, CallSpec};
        undefined ->
            resolve_fn_call_ets(Ref)
    end;
resolve_fn_call(Ref) ->
    resolve_fn_call_ets(Ref).

const_or_pt_fc(Ref) ->
    case sunbeam_const:fc(Ref) of
        undefined -> persistent_term:get({sunbeam_fc, Ref}, undefined);
        Hit -> Hit
    end.

const_or_pt_ro(Ref) ->
    case sunbeam_const:ro(Ref) of
        undefined -> persistent_term:get({sunbeam_ro, Ref}, undefined);
        Hit -> Hit
    end.

const_or_pt_pc(Ref) ->
    case sunbeam_const:pc(Ref) of
        undefined -> persistent_term:get({sunbeam_pc, Ref}, undefined);
        Hit -> Hit
    end.

resolve_fn_call_ets(Ref) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, fn_lite, Kind, CallSpec, _, _}] -> {ok, Kind, CallSpec};
        [{Ref, #{kind := Kind, call := CallSpec}}] -> {ok, Kind, CallSpec};
        _ ->
            case ets:lookup(sunbeam_fn_call, Ref) of
                [{Ref, Kind, CallSpec}] -> {ok, Kind, CallSpec};
                [] -> error
            end
    end.

%%====================================================================
%% Per-Process Request Arena (Zero-Copy Pdict + ETS Escape Fallback)
%%====================================================================

real_arena_tab({esc, Base}) ->
    case persistent_term:get({sunbeam_pt, arena_esc_shards}, undefined) of
        undefined -> sunbeam_arena_esc;
        Shards -> element(((Base bsr 20) band 15) + 1, Shards)
    end;
real_arena_tab(Tab) -> Tab.

spill_new() ->
    ets:new(sunbeam_y_spill, [set, private]).

spill_get(Tab, Slot) ->
    ets:lookup_element(Tab, Slot, 2, undefined).

spill_put(Tab, Slot, Val) ->
    ets:insert(Tab, {Slot, Val}),
    ok.

spill_free(Tab) ->
    try ets:delete(Tab) catch error:badarg -> ok end,
    ok.

%% Zero-ets:new arena for short-lived async_spawn processes: uses a disjoint monotonic
%% ID range [Base+1 .. Base+1048575] in the process dictionary, and if escaped flushes
%% into the single shared `sunbeam_arena_esc` ETS table (ZERO ETS table leaks ever!).
begin_async_arena() ->
    case erlang:get(sunbeam_arena_pdict) of
        undefined -> ok;
        _ -> end_req_arena(true)
    end,
    Base = erlang:unique_integer([positive, monotonic]) bsl 20,
    Tag = {esc, Base},
    erlang:put(sunbeam_arena_active, Tag),
    erlang:put(sunbeam_arena_pdict, Tag),
    erlang:put(sunbeam_arena_seq, Base),
    erlang:put(sunbeam_arena_base, Base),
    erlang:put(sunbeam_arena_hwm, Base),
    erlang:put(sunbeam_arena_escaped, false),
    ok.

begin_req_arena() ->
    case erlang:get(sunbeam_arena_pdict) of
        undefined -> ok;
        _ -> end_req_arena(true)
    end,
    Tab = case erlang:get(sunbeam_arena_tab) of
        undefined ->
            T = ets:new(sunbeam_req_arena, [set, public]),
            erlang:put(sunbeam_arena_tab, T),
            T;
        T ->
            T
    end,
    erlang:put(sunbeam_arena_active, Tab),
    erlang:put(sunbeam_arena_pdict, Tab),
    erlang:put(sunbeam_arena_seq, 0),
    erlang:erase(sunbeam_arena_base),
    erlang:put(sunbeam_arena_escaped, false),
    ok.

%% Zero-erase reset for keep-alive connections: overwrites -1..-Seq in place
%% on the next request without iterating erase_arena_ids/1 or ets:delete_all_objects/1.
reset_req_arena() ->
    flush_deferred_escapes(),
    Tab = erlang:get(sunbeam_arena_active),
    PdictTab = erlang:get(sunbeam_arena_pdict),
    Escaped = erlang:get(sunbeam_arena_escaped),
    case Tab =/= undefined andalso PdictTab =:= Tab andalso Escaped =/= true of
        true ->
            erase_arena_weak_keys(),
            Base = case erlang:get(sunbeam_arena_base) of undefined -> 0; B -> B end,
            Seq = case erlang:get(sunbeam_arena_seq) of undefined -> Base; S -> S end,
            HWM = case erlang:get(sunbeam_arena_hwm) of undefined -> Base; H -> H end,
            NewHWM = case HWM > Seq + 64 of
                true ->
                    erase_arena_range(Seq + 1, HWM),
                    Seq;
                false ->
                    max(Seq, HWM)
            end,
            erlang:put(sunbeam_arena_hwm, NewHWM),
            erlang:put(sunbeam_arena_seq, Base),
            ok;
        false ->
            IsShared = case Tab of {esc, _} -> true; _ -> false end,
            if Tab =/= undefined -> end_req_arena(true); true -> ok end,
            case IsShared of
                true -> begin_async_arena();
                false -> begin_req_arena()
            end
    end.

end_req_arena() ->
    end_req_arena(false).

end_req_arena(KeepAlive) ->
    flush_deferred_escapes(),
    Tab = erlang:erase(sunbeam_arena_active),
    PdictTab = erlang:erase(sunbeam_arena_pdict),
    Base = case erlang:erase(sunbeam_arena_base) of undefined -> 0; B -> B end,
    Seq = case erlang:erase(sunbeam_arena_seq) of undefined -> Base; S -> S end,
    Escaped = erlang:erase(sunbeam_arena_escaped),
    case Tab of
        undefined ->
            ok;
        _ ->
            case KeepAlive orelse (Escaped =:= true) of
                true ->
                    HWM = case erlang:erase(sunbeam_arena_hwm) of undefined -> Base; H -> H end,
                    if PdictTab =:= Tab ->
                        flush_arena_ids_range(real_arena_tab(Tab), Base, Seq),
                        erase_arena_range(Seq + 1, HWM);
                       true -> ok
                    end,
                    flush_escaped_weak_keys(),
                    case Tab of
                        {esc, _} -> ok;
                        _ ->
                            give_arena_to_owner(Tab),
                            erlang:erase(sunbeam_arena_tab)
                    end,
                    ok;
                false ->
                    erase_arena_weak_keys(),
                    if PdictTab =:= Tab ->
                        HWM = case erlang:get(sunbeam_arena_hwm) of undefined -> Base; H -> H end,
                        NewHWM = case HWM > Seq + 64 of
                            true ->
                                erase_arena_range(Seq + 1, HWM),
                                Seq;
                            false ->
                                max(Seq, HWM)
                        end,
                        erlang:put(sunbeam_arena_hwm, NewHWM),
                        ok;
                       true ->
                        case Tab of
                            {esc, _} -> ok;
                            _ -> ets:delete_all_objects(Tab)
                        end,
                        ok
                    end
            end
    end.

%% Full cleanup on connection teardown: erases all -1..-HWM pdict slots & deletes cached ETS table.
destroy_req_arena() ->
    flush_deferred_escapes(),
    Tab = erlang:erase(sunbeam_arena_active),
    PdictTab = erlang:erase(sunbeam_arena_pdict),
    Base = case erlang:erase(sunbeam_arena_base) of undefined -> 0; B -> B end,
    Seq = case erlang:erase(sunbeam_arena_seq) of undefined -> Base; S -> S end,
    HWM = case erlang:erase(sunbeam_arena_hwm) of undefined -> Base; H -> H end,
    Escaped = erlang:erase(sunbeam_arena_escaped),
    case Tab =/= undefined andalso Escaped =:= true of
        true ->
            if PdictTab =:= Tab ->
                flush_arena_ids_range(real_arena_tab(Tab), Base, Seq),
                erase_arena_range(Seq + 1, HWM);
               true -> ok
            end,
            case Tab of
                {esc, _} -> ok;
                _ ->
                    give_arena_to_owner(Tab),
                    erlang:erase(sunbeam_arena_tab)
            end,
            ok;
        false ->
            erase_arena_range(Base + 1, max(Seq, HWM)),
            erase_arena_node_pdict(),
            case erlang:erase(sunbeam_arena_tab) of
                undefined -> ok;
                SavedTab ->
                    try ets:delete(SavedTab) catch error:badarg -> ok end
            end,
            ok
    end.

erase_arena_node_pdict() ->
    erase_arena_weak_keys(),
    erlang:erase(sunbeam_node_pdict_tab),
    case erlang:erase(sunbeam_node_pdict_keys) of
        undefined -> ok;
        [] -> ok;
        Keys -> lists:foreach(fun(K) -> erlang:erase(K) end, Keys)
    end.

escape_req_arena() ->
    erlang:erase(sunbeam_dirty_globals),
    Overlay = erlang:erase(sunbeam_overlay),
    upgrade_sync_thenable_cells(),
    case erlang:get(sunbeam_arena_active) of
        undefined ->
            ok;
        Tab ->
            Base = case erlang:get(sunbeam_arena_base) of undefined -> 0; B -> B end,
            Seq = case erlang:get(sunbeam_arena_seq) of undefined -> Base; S -> S end,
            NodeKeys = erlang:get(sunbeam_node_pdict_keys),
            case Seq =:= Base andalso (NodeKeys =:= undefined orelse NodeKeys =:= []) of
                true ->
                    %% Empty arena: nothing has been allocated yet — no need to flush or leak ETS table!
                    ok;
                false ->
                    erlang:erase(sunbeam_arena_active),
                    PdictTab = erlang:erase(sunbeam_arena_pdict),
                    erlang:erase(sunbeam_arena_seq),
                    erlang:erase(sunbeam_arena_base),
                    HWM = case erlang:erase(sunbeam_arena_hwm) of undefined -> Base; H -> H end,
                    erlang:put(sunbeam_arena_escaped, true),
                    RealTab = real_arena_tab(Tab),
                    if PdictTab =:= Tab ->
                        flush_arena_ids_range(RealTab, Base, Seq),
                        erase_arena_range(Seq + 1, HWM);
                       true -> ok
                    end,
                    flush_escaped_node_pdict(),
                    flush_escaped_weak_keys(),
                    case Tab of
                        {esc, EscBase} ->
                            case erlang:get(sunbeam_gc_pin_esc) of
                                true -> sunbeam_gc:pin_esc_base(EscBase);
                                _ -> ok
                            end;
                        _ ->
                            give_arena_to_owner(Tab),
                            erlang:erase(sunbeam_arena_tab)
                    end,
                    ok
            end
    end,
    case Overlay of
        undefined -> ok;
        M when map_size(M) =:= 0 -> ok;
        M -> commit_overlay_map(M)
    end,
    ok.

track_arena_weak_key(PKey) ->
    case erlang:get(sunbeam_arena_weak_keys) of
        undefined -> erlang:put(sunbeam_arena_weak_keys, [PKey]);
        Keys -> erlang:put(sunbeam_arena_weak_keys, [PKey | Keys])
    end,
    ok.

erase_arena_weak_keys() ->
    case erlang:erase(sunbeam_arena_weak_keys) of
        undefined -> ok;
        [] -> ok;
        Keys -> lists:foreach(fun(K) -> erlang:erase(K) end, Keys)
    end.

flush_escaped_weak_keys() ->
    case erlang:erase(sunbeam_arena_weak_keys) of
        undefined -> ok;
        [] -> ok;
        Keys ->
            lists:foreach(
                fun
                    ({weak_set, WRef, _Id} = PKey) ->
                        case erlang:erase(PKey) of
                            undefined -> ok;
                            Val ->
                                try
                                    #{items := Items} = Entry = sunbeam_js:get_heap(WRef),
                                    sunbeam_js:put_heap_noscan(WRef, Entry#{items => Items#{{k_val, Val} => Val}})
                                catch _:_ -> ok end
                        end;
                    ({weak_map, WRef, _Id} = PKey) ->
                        case erlang:erase(PKey) of
                            undefined -> ok;
                            {K, V} ->
                                try
                                    #{items := Items} = Entry = sunbeam_js:get_heap(WRef),
                                    sunbeam_js:put_heap_noscan(WRef, Entry#{items => Items#{{k_val, K} => {K, V}}})
                                catch _:_ -> ok end
                        end
                end,
                Keys
            )
    end.

flush_escaped_node_pdict() ->
    NodeTab = erlang:erase(sunbeam_node_pdict_tab),
    case erlang:erase(sunbeam_node_pdict_keys) of
        undefined ->
            ok;
        [] ->
            ok;
        Keys ->
            RealTab = case NodeTab of
                undefined -> undefined;
                _ ->
                    erlang:put(sunbeam_node_tab_dirty, NodeTab),
                    real_arena_tab(NodeTab)
            end,
            flush_escaped_node_keys(Keys, RealTab)
    end.

flush_escaped_node_keys([], _Tab) ->
    ok;
flush_escaped_node_keys([Key | Rest], Tab) ->
    case erlang:erase(Key) of
        undefined ->
            ok;
        Val ->
            if Tab =/= undefined ->
                try ets:insert(Tab, {Key, Val}), sunbeam_gc:barrier(Val) catch error:badarg -> ok end;
               true ->
                ok
            end
    end,
    flush_escaped_node_keys(Rest, Tab).

erase_arena_range(From, To) when From > To -> ok;
erase_arena_range(From, To) ->
    erlang:erase(-From),
    erase_arena_range(From + 1, To).

flush_arena_ids_range(_Tab, Base, Id) when Id =< Base -> ok;
flush_arena_ids_range(Tab, Base, Id) ->
    RealTab = real_arena_tab(Tab),
    Rows = collect_arena_rows(Base, Id, []),
    case Rows of
        [] -> ok;
        _ ->
            ets:insert(RealTab, Rows),
            sunbeam_gc:barrier_rows(Rows)
    end,
    ok.

collect_arena_rows(Base, Id, Acc) when Id =< Base ->
    Acc;
collect_arena_rows(Base, Id, Acc) ->
    Acc1 = case erlang:erase(-Id) of
        undefined ->
            Acc;
        {arr, Len, Flags, ElemMap} ->
            Acc0 = [{{al, Id}, Len, Flags} | Acc],
            maps:fold(fun(Idx, V, A) -> [{{ae, Id, Idx}, V} | A] end, Acc0, ElemMap);
        {arr_slow, Len, Flags, ElemMap, Entry} ->
            Acc0 = [{Id, Entry}, {{al, Id}, Len, Flags} | Acc],
            maps:fold(fun(Idx, V, A) -> [{{ae, Id, Idx}, V} | A] end, Acc0, ElemMap);
        {fn_lite, Kind, CallSpec, Name, Arity} ->
            [{Id, fn_lite, Kind, CallSpec, Name, Arity} | Acc];
        {cell, Val} ->
            [{Id, cell, Val} | Acc];
        Entry ->
            [{Id, Entry} | Acc]
    end,
    collect_arena_rows(Base, Id - 1, Acc1).

give_arena_to_owner(Tab) ->
    case whereis(sunbeam_ets_owner) of
        undefined -> ok;
        Owner ->
            try ets:give_away(Tab, Owner, escaped)
            catch error:badarg -> ok
            end
    end.

is_local_ref({lref, _, _}) -> true;
is_local_ref({_, {lref, _, _}}) -> true;
is_local_ref(_) -> false.

maybe_escape_for_target({_, {lref, Tab, _}}, Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab -> ok;
        _ -> maybe_escape_val(Val)
    end;
maybe_escape_for_target({lref, Tab, _}, Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab -> ok;
        _ -> maybe_escape_val(Val)
    end;
maybe_escape_for_target(_GlobalTarget, Val) -> maybe_escape_val(Val).

maybe_escape_val(Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    ok;
maybe_escape_val({_, R}) when is_integer(R) ->
    ok;
maybe_escape_val({_, {lref, Tab, _}}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab -> escape_req_arena();
        _ -> ok
    end;
maybe_escape_val({lref, Tab, _}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab -> escape_req_arena();
        _ -> ok
    end;
maybe_escape_val(Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        undefined -> ok;
        Tab ->
            case contains_lref_of(Val, Tab) of
                true -> escape_req_arena();
                false -> ok
            end
    end.

%% Deferred escape for exclusive single-threaded Worker isolate turns:
%% Allows synchronous scratch globals (Zod v4 `_zodDesc`, Svelte 5 `ssr_context`)
%% to temporarily hold local `{lref, Tab, Id}` values without killing the request
%% arena. Before any cross-process handoff or arena teardown, `flush_deferred_escapes/0`
%% checks if any recorded target STILL holds an `lref` from `Tab` and escapes if so.
%%====================================================================
%% Per-Isolate Turn-Locked Microtask Loop (V8-equivalent single-threaded
%% isolate semantics per worker instance, 100% parallel across BEAM cores!)
%%====================================================================

start_iso_loop() ->
    start_iso_loop(false).

start_iso_loop(IsolateGlobals) ->
    PendingRef = atomics:new(1, [{signed, true}]),
    Pid = spawn(fun() ->
        put(sunbeam_iso_loop, self()),
        put(sunbeam_iso_pending, PendingRef),
        case IsolateGlobals of
            true -> put(sunbeam_iso_g, self());
            _ -> ok
        end,
        iso_loop_idle(PendingRef, queue:new(), queue:new())
    end),
    ets:insert(sunbeam_state, {{iso_pending, Pid}, PendingRef}),
    Pid.

stop_iso_loop(IsoLoop) when is_pid(IsoLoop) ->
    IsoLoop ! iso_stop,
    ok;
stop_iso_loop(_) ->
    ok.

cleanup_iso_loop() ->
    Self = self(),
    ets:delete(sunbeam_state, {iso_pending, Self}),
    ets:delete(sunbeam_state, {iso_g_enabled, Self}),
    case ets:take(sunbeam_state, {iso_mod_tab, Self}) of
        [{_, IsoTab}] ->
            try ets:delete(IsoTab) catch _:_ -> ok end;
        [] ->
            ok
    end,
    try ets:match_delete(sunbeam_state, {{iso_g, Self, '_'}, '_'}) catch _:_ -> ok end,
    sunbeam_gc:mark_quiescent(undefined),
    ok.

iso_pending_ref(IsoLoop) when is_pid(IsoLoop) ->
    case erlang:get(sunbeam_iso_loop) of
        IsoLoop ->
            case erlang:get(sunbeam_iso_pending) of
                undefined ->
                    case ets:lookup_element(sunbeam_state, {iso_pending, IsoLoop}, 2, undefined) of
                        undefined -> undefined;
                        ARef ->
                            erlang:put(sunbeam_iso_pending, ARef),
                            ARef
                    end;
                ARef ->
                    ARef
            end;
        _ ->
            ets:lookup_element(sunbeam_state, {iso_pending, IsoLoop}, 2, undefined)
    end.

iso_enqueue_microtask(IsoLoop, Fun) when is_pid(IsoLoop), is_function(Fun, 0) ->
    sunbeam_gc:barrier(Fun),
    case iso_pending_ref(IsoLoop) of
        undefined -> ok;
        ARef -> atomics:add(ARef, 1, 1)
    end,
    IsoLoop ! {iso_microtask, Fun},
    ok.

with_iso_turn(IsoLoop, Fun) when is_pid(IsoLoop), is_function(Fun, 0) ->
    PrevLoop = erlang:put(sunbeam_iso_loop, IsoLoop),
    PrevPending = case ets:lookup_element(sunbeam_state, {iso_pending, IsoLoop}, 2, undefined) of
        undefined -> erlang:erase(sunbeam_iso_pending);
        PRef -> erlang:put(sunbeam_iso_pending, PRef)
    end,
    PrevG = case ets:member(sunbeam_state, {iso_g_enabled, IsoLoop}) of
        true -> erlang:put(sunbeam_iso_g, IsoLoop);
        false -> erlang:get(sunbeam_iso_g)
    end,
    PrevModTab = case ets:lookup(sunbeam_state, {iso_mod_tab, IsoLoop}) of
        [{_, IsoModTab}] -> erlang:put(sunbeam_mod_tab, IsoModTab);
        [] -> erlang:get(sunbeam_mod_tab)
    end,
    PrevDefer = erlang:put(sunbeam_defer_escape, root),
    iso_turn_enter(IsoLoop),
    try
        Fun()
    after
        flush_deferred_escapes(),
        iso_turn_leave_if_held(),
        case PrevDefer of
            undefined -> erlang:erase(sunbeam_defer_escape);
            _ -> erlang:put(sunbeam_defer_escape, PrevDefer)
        end,
        case PrevModTab of
            undefined -> erlang:erase(sunbeam_mod_tab);
            _ -> erlang:put(sunbeam_mod_tab, PrevModTab)
        end,
        case PrevG of
            undefined -> erlang:erase(sunbeam_iso_g);
            _ -> erlang:put(sunbeam_iso_g, PrevG)
        end,
        case PrevPending of
            undefined -> erlang:erase(sunbeam_iso_pending);
            _ -> erlang:put(sunbeam_iso_pending, PrevPending)
        end,
        case PrevLoop of
            undefined -> erlang:erase(sunbeam_iso_loop);
            _ -> erlang:put(sunbeam_iso_loop, PrevLoop)
        end
    end;
with_iso_turn(_, Fun) ->
    with_deferred_escape(Fun).

iso_turn_enter(IsoLoop) when is_pid(IsoLoop) ->
    case IsoLoop =:= self() of
        true -> ok;
        false ->
            case iso_pending_ref(IsoLoop) of
                undefined -> ok;
                ARef -> atomics:add(ARef, 1, 1)
            end,
            Ref = make_ref(),
            IsoLoop ! {iso_turn_enter, self(), Ref},
            receive
                {iso_turn_granted, Ref} ->
                    erlang:put(sunbeam_has_iso_turn, IsoLoop),
                    ok
            end
    end.

iso_turn_enter_if_iso() ->
    case erlang:get(sunbeam_iso_loop) of
        IsoLoop when is_pid(IsoLoop) ->
            case erlang:get(sunbeam_has_iso_turn) of
                IsoLoop -> ok;
                _ -> iso_turn_enter(IsoLoop)
            end;
        _ ->
            ok
    end.

iso_turn_leave_if_held() ->
    case erlang:erase(sunbeam_has_iso_turn) of
        IsoLoop when is_pid(IsoLoop) ->
            IsoLoop ! {iso_turn_leave, self()},
            ok;
        _ ->
            ok
    end.

iso_loop_idle(PendingRef, Micros, Waiters) ->
    case queue:out(Micros) of
        {{value, Fun}, Micros1} ->
            atomics:sub(PendingRef, 1, 1),
            sunbeam_gc:mark_active(),
            sunbeam_gc:barrier(Fun),
            erlang:put(sunbeam_gc_roots, Micros1),
            run_iso_microtask(Fun),
            iso_loop_idle(PendingRef, Micros1, Waiters);
        {empty, _} ->
            case queue:out(Waiters) of
                {{value, {Pid, Ref}}, Waiters1} ->
                    atomics:sub(PendingRef, 1, 1),
                    case is_process_alive(Pid) of
                        true ->
                            MonRef = erlang:monitor(process, Pid),
                            Pid ! {iso_turn_granted, Ref},
                            iso_loop_busy(PendingRef, Pid, MonRef, Micros, Waiters1);
                        false ->
                            iso_loop_idle(PendingRef, Micros, Waiters1)
                    end;
                {empty, _} ->
                    case erlang:get(sunbeam_iso_stopping) of
                        true ->
                            cleanup_iso_loop();
                        _ ->
                            sunbeam_gc:mark_quiescent(undefined),
                            receive
                                iso_stop ->
                                    cleanup_iso_loop();
                                {iso_microtask, Fun} ->
                                    atomics:sub(PendingRef, 1, 1),
                                    sunbeam_gc:mark_active(),
                                    sunbeam_gc:barrier(Fun),
                                    run_iso_microtask(Fun),
                                    iso_loop_idle(PendingRef, Micros, Waiters);
                                {iso_turn_enter, Pid, Ref} ->
                                    atomics:sub(PendingRef, 1, 1),
                                    MonRef = erlang:monitor(process, Pid),
                                    Pid ! {iso_turn_granted, Ref},
                                    iso_loop_busy(PendingRef, Pid, MonRef, Micros, Waiters)
                            end
                    end
            end
    end.

iso_loop_busy(PendingRef, Holder, MonRef, Micros, Waiters) ->
    sunbeam_gc:mark_quiescent(Micros),
    receive
        {iso_turn_leave, Holder} ->
            erlang:demonitor(MonRef, [flush]),
            iso_loop_idle(PendingRef, Micros, Waiters);
        {'DOWN', MonRef, process, Holder, _} ->
            iso_loop_idle(PendingRef, Micros, Waiters);
        {iso_microtask, Fun} ->
            iso_loop_busy(PendingRef, Holder, MonRef, queue:in(Fun, Micros), Waiters);
        {iso_turn_enter, Pid, Ref} ->
            iso_loop_busy(PendingRef, Holder, MonRef, Micros, queue:in({Pid, Ref}, Waiters));
        iso_stop ->
            erlang:put(sunbeam_iso_stopping, true),
            iso_loop_busy(PendingRef, Holder, MonRef, Micros, Waiters)
    end.

run_iso_microtask(Fun) ->
    case erlang:get(sunbeam_mod_tab) of
        undefined ->
            case ets:lookup(sunbeam_state, {iso_mod_tab, self()}) of
                [{_, IsoModTab}] -> erlang:put(sunbeam_mod_tab, IsoModTab);
                [] -> ok
            end;
        _ -> ok
    end,
    begin_async_arena(),
    try
        with_deferred_escape(Fun)
    catch
        _:_ -> ok
    after
        destroy_req_arena()
    end.

with_deferred_escape(Fun) when is_function(Fun, 0) ->
    Prev = erlang:put(sunbeam_defer_escape, root),
    try
        Fun()
    after
        flush_deferred_escapes(),
        case Prev of
            undefined -> erlang:erase(sunbeam_defer_escape);
            _ -> erlang:put(sunbeam_defer_escape, Prev)
        end
    end.

maybe_defer_escape_cell(_Ref, Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    ok;
maybe_defer_escape_cell(Ref, Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        undefined -> ok;
        Tab ->
            case contains_lref_of(Val, Tab) of
                false -> ok;
                true ->
                    case erlang:get(sunbeam_defer_escape) of
                        D when D =:= true; D =:= root ->
                            record_dirty_global({cell, Ref});
                        _ ->
                            escape_req_arena()
                    end
            end
    end.

maybe_defer_escape_obj(_Ref, _Key, Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    ok;
maybe_defer_escape_obj(Ref, Key, Val) when is_integer(Ref) ->
    case erlang:get(sunbeam_arena_pdict) of
        undefined -> ok;
        Tab ->
            case contains_lref_of(Val, Tab) of
                false -> ok;
                true ->
                    D = erlang:get(sunbeam_defer_escape),
                    case (D =:= true orelse D =:= root)
                         andalso Ref =/= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                        true ->
                            record_dirty_global({obj, Ref, Key});
                        false ->
                            escape_req_arena()
                    end
            end
    end;
maybe_defer_escape_obj(Ref, _Key, Val) ->
    maybe_escape_for_target(Ref, Val).

record_dirty_global(Item) ->
    case erlang:get(sunbeam_dirty_globals) of
        undefined ->
            erlang:put(sunbeam_dirty_globals, #{Item => true}),
            ok;
        M when is_map_key(Item, M) ->
            ok;
        M ->
            erlang:put(sunbeam_dirty_globals, M#{Item => true}),
            ok
    end.

flush_deferred_escapes() ->
    flush_overlay(),
    case erlang:erase(sunbeam_dirty_globals) of
        undefined ->
            ok;
        M when map_size(M) =:= 0 ->
            ok;
        M ->
            case erlang:get(sunbeam_arena_pdict) of
                undefined ->
                    ok;
                Tab ->
                    case any_dirty_still_local(maps:keys(M), Tab) of
                        true -> escape_req_arena();
                        false -> ok
                    end
            end
    end.

%% Process-local deferred overlay for transient scratch global mutations
%% (e.g., Zod v4 `_zodDesc.value = _zod; ...; _zodDesc.value = undefined;`
%% and Svelte 5 `ssr_context = ctx; ...; ssr_context = null;`).
%% Keeps local `{lref, Tab, Id}` values process-local so concurrent processes
%% (e.g., multiple Durable Objects sharing one module) can NEVER observe an
%% unflushed `lref` or race on scratch descriptors, while avoiding arena escape
%% and ETS writes completely when overwritten before the turn ends!
try_overlay_obj_prop(_Ref, _Key, Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    false;
try_overlay_obj_prop(_Ref, _Key, {_, R}) when is_integer(R) ->
    false;
try_overlay_obj_prop(Ref, Key, Val) when is_integer(Ref) ->
    case erlang:get(sunbeam_arena_pdict) of
        undefined -> false;
        Tab ->
            case contains_lref_of(Val, Tab) of
                false -> false;
                true ->
                    case Ref =/= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                        true ->
                            overlay_put_obj(Ref, Key, Val),
                            true;
                        false ->
                            false
                    end
            end
    end;
try_overlay_obj_prop(_, _, _) ->
    false.

overlay_put_obj(Ref, Key, Val) ->
    case erlang:get(sunbeam_overlay) of
        undefined ->
            erlang:put(sunbeam_overlay, #{Ref => #{Key => Val}});
        M ->
            case maps:find(Ref, M) of
                {ok, KMap} -> erlang:put(sunbeam_overlay, M#{Ref => KMap#{Key => Val}});
                error -> erlang:put(sunbeam_overlay, M#{Ref => #{Key => Val}})
            end
    end,
    ok.

overlay_get_obj(Ref, Key) ->
    case erlang:get(sunbeam_overlay) of
        undefined -> miss;
        M ->
            case maps:find(Ref, M) of
                {ok, KMap} ->
                    case maps:find(Key, KMap) of
                        {ok, Val} -> {ok, Val};
                        error -> miss
                    end;
                error -> miss
            end
    end.

overlay_del_obj(Ref, Key) ->
    case erlang:get(sunbeam_overlay) of
        undefined -> ok;
        M ->
            case maps:find(Ref, M) of
                error -> ok;
                {ok, KMap} ->
                    case maps:is_key(Key, KMap) of
                        false -> ok;
                        true ->
                            KMap1 = maps:remove(Key, KMap),
                            M1 = case map_size(KMap1) of
                                0 -> maps:remove(Ref, M);
                                _ -> M#{Ref => KMap1}
                            end,
                            case map_size(M1) of
                                0 -> erlang:erase(sunbeam_overlay);
                                _ -> erlang:put(sunbeam_overlay, M1)
                            end,
                            ok
                    end
            end
    end.

overlay_flush_if_obj(Ref) ->
    case erlang:get(sunbeam_overlay) of
        undefined -> ok;
        M ->
            case maps:is_key(Ref, M) of
                true -> flush_overlay();
                false -> ok
            end
    end.

overlay_patch_entry(Ref, #{props := Props} = Entry) ->
    case erlang:get(sunbeam_overlay) of
        undefined -> Entry;
        M ->
            case maps:find(Ref, M) of
                error -> Entry;
                {ok, KMap} ->
                    Props1 = maps:fold(
                        fun(K, V, Acc) ->
                            case maps:find(K, Acc) of
                                {ok, {v, _}} -> Acc#{K => {v, V}};
                                _ -> Acc
                            end
                        end,
                        Props,
                        KMap
                    ),
                    Entry#{props => Props1}
            end
    end;
overlay_patch_entry(_Ref, Entry) ->
    Entry.

try_overlay_cell(_Ref, Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    false;
try_overlay_cell(_Ref, {_, R}) when is_integer(R) ->
    false;
try_overlay_cell(Ref, Val) when is_integer(Ref) ->
    case erlang:get(sunbeam_arena_pdict) of
        undefined -> false;
        Tab ->
            case contains_lref_of(Val, Tab) of
                false -> false;
                true ->
                    overlay_put_cell(Ref, Val),
                    true
            end
    end;
try_overlay_cell(_, _) ->
    false.

overlay_put_cell(Ref, Val) ->
    Key = {cell, Ref},
    case erlang:get(sunbeam_overlay) of
        undefined -> erlang:put(sunbeam_overlay, #{Key => Val});
        M -> erlang:put(sunbeam_overlay, M#{Key => Val})
    end,
    ok.

overlay_del_cell(Ref) ->
    Key = {cell, Ref},
    case erlang:get(sunbeam_overlay) of
        undefined -> ok;
        M ->
            case maps:is_key(Key, M) of
                false -> ok;
                true ->
                    M1 = maps:remove(Key, M),
                    case map_size(M1) of
                        0 -> erlang:erase(sunbeam_overlay);
                        _ -> erlang:put(sunbeam_overlay, M1)
                    end,
                    ok
            end
    end.

flush_overlay() ->
    case erlang:erase(sunbeam_overlay) of
        undefined -> ok;
        M when map_size(M) =:= 0 -> ok;
        M ->
            escape_req_arena(),
            commit_overlay_map(M)
    end.

commit_overlay_map(M) ->
    maps:foreach(
        fun
            ({cell, Ref}, Val) ->
                commit_overlay_cell(Ref, Val);
            (Ref, KMap) when is_integer(Ref), is_map(KMap) ->
                maps:foreach(
                    fun(PropKey, Val) ->
                        sunbeam_js:commit_overlay_prop(Ref, PropKey, Val)
                    end,
                    KMap
                )
        end,
        M
    ),
    ok.

commit_overlay_cell(Ref, Val) when Ref < ?POST_INIT_REF_BASE ->
    case persistent_term:get({sunbeam_ac, Ref}, undefined) of
        undefined ->
            sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
            case ets:lookup(sunbeam_heap, Ref) of
                [{Ref, cell, {atomic, _ARef}, atomics}] ->
                    retire_atomic_cell(Ref, Val);
                [{Ref, cell, _, clean}] ->
                    ets:update_element(sunbeam_heap, Ref, [{3, Val}, {4, mutable}]),
                    invalidate_ro_cell(Ref);
                [{Ref, cell, _, watched}] ->
                    ets:update_element(sunbeam_heap, Ref, [{3, Val}, {4, mutable}]),
                    invalidate_ro_cell(Ref);
                _ ->
                    ets:update_element(sunbeam_heap, Ref, {3, Val})
            end,
            sunbeam_gc:barrier_write(Ref, Val),
            ok;
        _ARef ->
            retire_atomic_cell(Ref, Val),
            sunbeam_gc:barrier_write(Ref, Val),
            ok
    end;
commit_overlay_cell(Ref, Val) ->
    sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
    ets:update_element(sunbeam_heap, Ref, {3, Val}),
    sunbeam_gc:barrier(Val),
    ok.

any_dirty_still_local([], _Tab) ->
    false;
any_dirty_still_local([{cell, Ref} | Rest], Tab) ->
    StillLocal = case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, cell, CurVal}] -> contains_lref_of(CurVal, Tab);
        [{Ref, cell, CurVal, _}] -> contains_lref_of(CurVal, Tab);
        _ -> false
    end,
    StillLocal orelse any_dirty_still_local(Rest, Tab);
any_dirty_still_local([{obj, Ref, Key} | Rest], Tab) ->
    StillLocal = case ets:lookup(sunbeam_props, {Ref, Key}) of
        [{{Ref, Key}, CurVal}] ->
            contains_lref_of(CurVal, Tab);
        [] ->
            case ets:lookup(sunbeam_heap, Ref) of
                [{Ref, #{props := Props}}] ->
                    case maps:find(Key, Props) of
                        {ok, {v, CurVal}} -> contains_lref_of(CurVal, Tab);
                        {ok, {desc, DM}} -> contains_lref_of(DM, Tab);
                        _ -> false
                    end;
                _ -> false
            end
    end,
    StillLocal orelse any_dirty_still_local(Rest, Tab).

contains_lref_of(V, _Tab) when is_integer(V); is_float(V); is_binary(V); is_atom(V); is_pid(V); is_reference(V) ->
    false;
contains_lref_of({lref, Tab, _}, Tab) -> true;
contains_lref_of({lref, _, _}, _Tab) -> false;
contains_lref_of({_, {lref, Tab, _}}, Tab) -> true;
contains_lref_of({_, {lref, _, _}}, _Tab) -> false;
contains_lref_of({_, R}, _Tab) when is_integer(R) -> false;
contains_lref_of({ts_sym, _, _}, _Tab) -> false;
contains_lref_of({v, V}, Tab) -> contains_lref_of(V, Tab);
contains_lref_of({desc, DM}, Tab) -> contains_lref_of(DM, Tab);
contains_lref_of({ts_fast_fn, _, DirectFun, _, _}, Tab) when is_function(DirectFun) ->
    case erlang:fun_info(DirectFun, env) of
        {env, []} -> false;
        {env, Env} -> contains_lref_of(Env, Tab);
        _ -> false
    end;
contains_lref_of(F, Tab) when is_function(F) ->
    case erlang:fun_info(F, env) of
        {env, []} -> false;
        {env, Env} -> contains_lref_of(Env, Tab);
        _ -> false
    end;
contains_lref_of(T, Tab) when is_tuple(T) -> contains_lref_of_tuple(T, tuple_size(T), Tab);
contains_lref_of([H | T], Tab) -> contains_lref_of(H, Tab) orelse contains_lref_of(T, Tab);
contains_lref_of(M, Tab) when is_map(M) ->
    contains_lref_of_map_iter(maps:next(maps:iterator(M)), Tab);
contains_lref_of(_, _Tab) -> false.

contains_lref_of_map_iter(none, _Tab) -> false;
contains_lref_of_map_iter({K, V, Iter}, Tab) ->
    contains_lref_of(V, Tab) orelse contains_lref_of(K, Tab) orelse contains_lref_of_map_iter(maps:next(Iter), Tab).

contains_lref_of_tuple(_T, 0, _Tab) -> false;
contains_lref_of_tuple(T, I, Tab) ->
    contains_lref_of(element(I, T), Tab) orelse contains_lref_of_tuple(T, I - 1, Tab).

heap_lookup({lref, Tab, Id}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                undefined -> [];
                {arr, _, _, _} -> [];
                {arr_slow, _, _, _, Entry} -> [{Id, Entry}];
                {fn_lite, K, CS, N, A} -> [{Id, fn_lite, K, CS, N, A}];
                {cell, V} -> [{Id, cell, V}];
                Entry -> [{Id, Entry}]
            end;
        _ ->
            ets:lookup(real_arena_tab(Tab), Id)
    end;
heap_lookup(Ref) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_ro(Ref) of
        {ro, Entry} -> [{Ref, Entry}];
        {static, _Flat, Entry} -> [{Ref, Entry}];
        {fn_lite, K, CS, N, A} -> [{Ref, fn_lite, K, CS, N, A}];
        undefined -> ets:lookup(sunbeam_heap, Ref)
    end;
heap_lookup(Ref) ->
    ets:lookup(sunbeam_heap, Ref).

heap_insert({lref, Tab, Id}, Entry) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            erlang:put(-Id, Entry),
            true;
        _ ->
            maybe_escape_val(Entry),
            RealTab = real_arena_tab(Tab),
            sunbeam_gc:barrier_ets_old(RealTab, Id),
            Res = ets:insert(RealTab, {Id, Entry}),
            sunbeam_gc:barrier(Entry),
            Res
    end;
heap_insert(Ref, Entry) ->
    maybe_escape_val(Entry),
    sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
    Res = ets:insert(sunbeam_heap, {Ref, Entry}),
    sunbeam_gc:barrier_write(Ref, Entry),
    Res.

als_enable_fast_mode() ->
    ok.

als_get(Key) ->
    case erlang:get(sunbeam_als_map) of
        Map when is_map(Map) -> maps:get(Key, Map, undefined);
        _ -> undefined
    end.

als_put(Key, Val) ->
    Map = case erlang:get(sunbeam_als_map) of
        M when is_map(M) -> M;
        _ -> #{}
    end,
    erlang:put(sunbeam_als_map, Map#{Key => Val}),
    Val.

als_erase(Key) ->
    case erlang:get(sunbeam_als_map) of
        M when is_map(M) ->
            Prev = maps:get(Key, M, undefined),
            M1 = maps:remove(Key, M),
            case map_size(M1) of
                0 -> erlang:erase(sunbeam_als_map);
                _ -> erlang:put(sunbeam_als_map, M1)
            end,
            Prev;
        _ ->
            undefined
    end.

capture_als() ->
    case erlang:get(sunbeam_als_map) of
        Map when is_map(Map), map_size(Map) > 0 ->
            maps:to_list(Map);
        _ ->
            []
    end.

install_als([]) ->
    ok;
install_als(AlsEntries) ->
    Map0 = case erlang:get(sunbeam_als_map) of
        M when is_map(M) -> M;
        _ -> #{}
    end,
    Map1 = lists:foldl(fun({K, V}, Acc) -> Acc#{K => V} end, Map0, AlsEntries),
    erlang:put(sunbeam_als_map, Map1),
    ok.

with_als([], Fun) ->
    Fun();
with_als(AlsEntries, Fun) ->
    PrevMap = erlang:get(sunbeam_als_map),
    erlang:put(sunbeam_als_map, maps:from_list(AlsEntries)),
    try
        Fun()
    after
        case PrevMap of
            undefined -> erlang:erase(sunbeam_als_map);
            _ -> erlang:put(sunbeam_als_map, PrevMap)
        end
    end.

run_entry(ModAtom) ->
    try
        init(),
        _ = import_mod(ModAtom),
        sunbeam_event_loop:drain(),
        %% Respect process.exitCode if set by Node process module
        ExitCode = get_state(exit_code, 0),
        erlang:halt(ExitCode)
    catch
        throw:{ts_throw, ErrVal} ->
            io:put_chars(standard_error, format_exception(ErrVal)),
            io:put_chars(standard_error, "\n"),
            erlang:halt(1);
        Class:Reason:Stack ->
            ErrVal = catch_error(Class, Reason, Stack),
            io:put_chars(standard_error, format_exception(ErrVal)),
            io:put_chars(standard_error, "\n"),
            erlang:halt(1)
    end.

run_entry_no_halt(ModAtom) ->
    init(),
    Exports = import_mod(ModAtom),
    sunbeam_event_loop:drain(),
    Exports.

%%====================================================================
%% Module System & CommonJS
%%====================================================================

current_mod_tab() ->
    case erlang:get(sunbeam_mod_tab) of
        undefined -> sunbeam_modules;
        Tab -> Tab
    end.

ensure_module_slot(ModAtom) ->
    ModTab = current_mod_tab(),
    case ets:lookup(ModTab, ModAtom) of
        [{ModAtom, _State, ExportsObj, ModuleObj}] ->
            {ExportsObj, ModuleObj};
        [] ->
            ExportsObj = sunbeam_js:new_object(),
            ModuleObj = sunbeam_js:new_object([
                {<<"exports">>, ExportsObj},
                {<<"loaded">>, false},
                {<<"children">>, sunbeam_js:new_array()},
                {<<"paths">>, sunbeam_js:new_array()}
            ]),
            ets:insert(ModTab, {ModAtom, loading, ExportsObj, ModuleObj}),
            {ExportsObj, ModuleObj}
    end.

module_exports(ModAtom) ->
    {ExportsObj, _ModuleObj} = ensure_module_slot(ModAtom),
    ExportsObj.

module_object(ModAtom) ->
    {_ExportsObj, ModuleObj} = ensure_module_slot(ModAtom),
    ModuleObj.

finish_module(ModAtom) ->
    cjs_finish(ModAtom).

cjs_finish(ModAtom) ->
    ModTab = current_mod_tab(),
    case ets:lookup(ModTab, ModAtom) of
        [{ModAtom, _State, _ExportsObj, ModuleObj}] ->
            sunbeam_js:set_prop(ModuleObj, <<"loaded">>, true),
            FinalExports = sunbeam_js:get_prop(ModuleObj, <<"exports">>),
            ets:insert(ModTab, {ModAtom, loaded, FinalExports, ModuleObj}),
            case ModTab of
                sunbeam_modules -> promote_static(FinalExports);
                _ -> ok
            end,
            FinalExports;
        [] ->
            ExportsObj = sunbeam_js:new_object(),
            ModuleObj = sunbeam_js:new_object([{<<"exports">>, ExportsObj}, {<<"loaded">>, true}]),
            ets:insert(ModTab, {ModAtom, loaded, ExportsObj, ModuleObj}),
            ExportsObj
    end.

cjs_init(ModAtom, RequireMap) ->
    cjs_init(ModAtom, atom_to_binary(ModAtom, utf8), RequireMap).

cjs_init(ModAtom, SourcePathBin, RequireMapList) when is_atom(ModAtom) ->
    PathBin = if is_binary(SourcePathBin) -> SourcePathBin; true -> sunbeam_js:to_string(SourcePathBin) end,
    DirBin = compute_dirname(PathBin),
    ReqMap = case RequireMapList of
        M when is_map(M) -> M;
        L when is_list(L) -> maps:from_list(L);
        _ -> #{}
    end,
    put_state({cjs_meta, ModAtom}, #{
        filename => PathBin,
        dirname => DirBin,
        require_map => ReqMap
    }),
    {_ExportsObj, ModuleObj} = ensure_module_slot(ModAtom),
    sunbeam_js:set_prop(ModuleObj, <<"id">>, PathBin),
    sunbeam_js:set_prop(ModuleObj, <<"filename">>, PathBin),
    sunbeam_js:set_prop(ModuleObj, <<"path">>, DirBin),
    Cache = get_require_cache(),
    sunbeam_js:set_prop(Cache, PathBin, ModuleObj),
    put_state({cjs_path_to_mod, PathBin}, ModAtom),
    %% Register every statically resolved dependency path in cjs_path_to_mod so
    %% dynamic createRequire(import.meta.url)('./relative.js') can find them before load!
    maps:foreach(
        fun
            (_, {mod, TargetAtom, ResolvedPath}) when is_binary(ResolvedPath) ->
                put_state({cjs_path_to_mod, ResolvedPath}, TargetAtom);
            (_, _) ->
                ok
        end,
        ReqMap
    ),
    case get_state(cjs_main_module) of
        undefined -> put_state(cjs_main_module, ModuleObj);
        _ -> ok
    end,
    sunbeam_js:set_prop(ModuleObj, <<"require">>, cjs_require_fn(ModAtom)),
    ok.

get_require_cache() ->
    case get_state(cjs_require_cache) of
        {ok, Cache} -> Cache;
        undefined ->
            Cache = sunbeam_js:new_object_with_proto(null),
            put_state(cjs_require_cache, Cache),
            Cache
    end.

compute_dirname(<<>>) -> <<".">>;
compute_dirname(PathBin) ->
    case filename:dirname(PathBin) of
        <<>> -> <<".">>;
        D -> D
    end.

cjs_filename(ModAtom) ->
    case get_state({cjs_meta, ModAtom}) of
        {ok, #{filename := F}} -> F;
        _ -> atom_to_binary(ModAtom, utf8)
    end.

cjs_dirname(ModAtom) ->
    case get_state({cjs_meta, ModAtom}) of
        {ok, #{dirname := D}} -> D;
        _ -> <<".">>
    end.

cjs_require_fn(ImporterMod) ->
    case get_state({cjs_req_fn, ImporterMod}) of
        {ok, Fn} ->
            Fn;
        undefined ->
            Fn = make_native_fn(fun(_This, Args) ->
                cjs_require(arg_at(Args, 0), ImporterMod)
            end, <<"require">>, 1),
            ResolveFn = make_native_fn(fun(_This, Args) ->
                cjs_resolve(arg_at(Args, 0), ImporterMod)
            end, <<"resolve">>, 1),
            sunbeam_js:set_prop(Fn, <<"resolve">>, ResolveFn),
            sunbeam_js:set_prop(Fn, <<"cache">>, get_require_cache()),
            sunbeam_js:set_prop(Fn, <<"main">>, get_state(cjs_main_module, undefined)),
            sunbeam_js:set_prop(Fn, <<"extensions">>, sunbeam_js:new_object()),
            put_state({cjs_req_fn, ImporterMod}, Fn),
            Fn
    end.

cjs_create_require(BaseUrlOrPath) ->
    BasePath = normalize_base_path(BaseUrlOrPath),
    Fn = make_native_fn(fun(_This, Args) ->
        cjs_require(arg_at(Args, 0), BasePath)
    end, <<"require">>, 1),
    ResolveFn = make_native_fn(fun(_This, Args) ->
        cjs_resolve(arg_at(Args, 0), BasePath)
    end, <<"resolve">>, 1),
    sunbeam_js:set_prop(Fn, <<"resolve">>, ResolveFn),
    sunbeam_js:set_prop(Fn, <<"cache">>, get_require_cache()),
    sunbeam_js:set_prop(Fn, <<"main">>, get_state(cjs_main_module, undefined)),
    sunbeam_js:set_prop(Fn, <<"extensions">>, sunbeam_js:new_object()),
    Fn.

normalize_base_path(undefined) ->
    {ok, Cwd} = file:get_cwd(),
    unicode:characters_to_binary(Cwd);
normalize_base_path(Val) ->
    Raw = sunbeam_js:to_string(Val),
    case Raw of
        <<"file://", Rest/binary>> ->
            percent_decode_path(Rest);
        _ ->
            Raw
    end.

percent_decode_path(Bin) ->
    percent_decode_loop(Bin, []).

percent_decode_loop(<<>>, Acc) -> iolist_to_binary(lists:reverse(Acc));
percent_decode_loop(<<"%", H1, H2, Rest/binary>>, Acc) ->
    try
        B = list_to_integer([H1, H2], 16),
        percent_decode_loop(Rest, [<<B>> | Acc])
    catch _:_ ->
        percent_decode_loop(Rest, [<<"%", H1, H2>> | Acc])
    end;
percent_decode_loop(<<C, Rest/binary>>, Acc) ->
    percent_decode_loop(Rest, [<<C>> | Acc]).

cjs_require(SpecVal, Importer) when is_binary(Importer) ->
    BasePath = normalize_base_path(Importer),
    SpecBin = sunbeam_js:to_string(SpecVal),
    case get_state({cjs_path_to_mod, BasePath}) of
        {ok, ImporterMod} ->
            cjs_require_with_fallback_dir(SpecBin, ImporterMod, compute_base_dir(BasePath));
        undefined ->
            cjs_require_with_fallback_dir(SpecBin, undefined, compute_base_dir(BasePath))
    end;
cjs_require(SpecVal, ImporterMod) ->
    SpecBin = sunbeam_js:to_string(SpecVal),
    cjs_require_with_fallback_dir(SpecBin, ImporterMod, cjs_dirname(ImporterMod)).

cjs_require_with_fallback_dir(SpecBin, ImporterMod, BaseDir) ->
    ReqMap = case ImporterMod of
        undefined -> #{};
        _ ->
            case get_state({cjs_meta, ImporterMod}) of
                {ok, #{require_map := RM}} -> RM;
                _ -> #{}
            end
    end,
    case maps:find(SpecBin, ReqMap) of
        {ok, {mod, TargetAtom, _ResolvedPath}} ->
            import_mod(TargetAtom);
        {ok, {mod, TargetAtom}} ->
            import_mod(TargetAtom);
        {ok, {node, BareSpec}} ->
            import_node(BareSpec);
        {ok, {sunbeam, SunbeamSpec}} ->
            import_sunbeam(SunbeamSpec);
        {ok, {otp, OtpAtom}} ->
            import_otp(OtpAtom);
        {ok, {extern, ExtAtom, _ResolvedPath}} ->
            import_extern(ExtAtom);
        {ok, {extern, ExtAtom}} ->
            import_extern(ExtAtom);
        error ->
            cjs_require_dynamic(SpecBin, BaseDir)
    end.

compute_base_dir(BasePath) ->
    case filelib:is_dir(BasePath) of
        true -> BasePath;
        false -> compute_dirname(BasePath)
    end.

cjs_require_dynamic(<<"otp:", Rest/binary>>, _BaseDir) ->
    import_otp(binary_to_atom(Rest, utf8));
cjs_require_dynamic(<<"node:", Rest/binary>>, _BaseDir) ->
    import_node(Rest);
cjs_require_dynamic(<<"sunbeam">>, _BaseDir) ->
    import_sunbeam(<<"sunbeam">>);
cjs_require_dynamic(<<"sunbeam/", _/binary>> = SpecBin, _BaseDir) ->
    import_sunbeam(SpecBin);
cjs_require_dynamic(SpecBin, BaseDir) ->
    case is_node_builtin(SpecBin) of
        true ->
            import_node(SpecBin);
        false ->
            case lookup_registered_path(SpecBin) of
                {ok, TargetAtom, _MatchedPath} ->
                    import_mod(TargetAtom);
                undefined ->
                    case get_state({mod_alias, SpecBin}) of
                        {ok, ModAtom} ->
                            import_mod(ModAtom);
                        undefined ->
                            cjs_require_fallback(SpecBin, BaseDir)
                    end
            end
    end.

cjs_require_fallback(SpecBin, BaseDir) ->
    Candidate = resolve_relative_path(BaseDir, SpecBin),
    case lookup_registered_path(Candidate) of
        {ok, TargetAtom, _MatchedPath} ->
            import_mod(TargetAtom);
        undefined ->
            case try_load_json_file(SpecBin, Candidate) of
                {ok, JsonVal} ->
                    JsonVal;
                not_found ->
                    ModAtom = try binary_to_existing_atom(SpecBin, utf8) catch _:_ -> undefined end,
                    case ModAtom of
                        undefined ->
                            throw_module_not_found(SpecBin);
                        Atom ->
                            case code:ensure_loaded(Atom) of
                                {module, Atom} ->
                                    case erlang:function_exported(Atom, '__sunbeam_init', 0) of
                                        true -> import_mod(Atom);
                                        false -> import_extern(Atom)
                                    end;
                                _ ->
                                    throw_module_not_found(SpecBin)
                            end
                    end
            end
    end.

resolve_relative_path(_BaseDir, <<"/", _/binary>> = Abs) ->
    normalize_posix_path(Abs);
resolve_relative_path(BaseDir, Rel) ->
    normalize_posix_path(filename:join(BaseDir, Rel)).

normalize_posix_path(PathBin) ->
    IsAbs = case PathBin of <<"/", _/binary>> -> true; _ -> false end,
    Parts = binary:split(PathBin, <<"/">>, [global]),
    Cleaned = lists:reverse(lists:foldl(
        fun
            (<<>>, Acc) -> Acc;
            (<<".">>, Acc) -> Acc;
            (<<"..">>, [_ | Rest]) -> Rest;
            (<<"..">>, []) when IsAbs -> [];
            (<<"..">>, Acc) -> [<<"..">> | Acc];
            (Seg, Acc) -> [Seg | Acc]
        end,
        [],
        Parts
    )),
    Joined = iolist_to_binary(lists:join(<<"/">>, Cleaned)),
    case IsAbs of
        true -> <<"/", Joined/binary>>;
        false -> Joined
    end.

lookup_registered_path(PathBin) ->
    Suffixes = [<<>>, <<".js">>, <<".cjs">>, <<".mjs">>, <<".ts">>, <<".tsx">>,
                <<"/index.js">>, <<"/index.cjs">>, <<"/index.mjs">>, <<"/index.ts">>],
    lookup_registered_path_loop(PathBin, Suffixes).

lookup_registered_path_loop(_Base, []) ->
    undefined;
lookup_registered_path_loop(Base, [Suf | Rest]) ->
    Cand = <<Base/binary, Suf/binary>>,
    case get_state({cjs_path_to_mod, Cand}) of
        {ok, ModAtom} -> {ok, ModAtom, Cand};
        undefined -> lookup_registered_path_loop(Base, Rest)
    end.

try_load_json_file(SpecBin, Candidate) ->
    case binary:longest_common_suffix([SpecBin, <<".json">>]) =:= 5 of
        true ->
            case file:read_file(SpecBin) of
                {ok, Bin} -> {ok, sunbeam_builtins:json_parse(Bin, undefined)};
                {error, _} ->
                    case file:read_file(Candidate) of
                        {ok, Bin2} -> {ok, sunbeam_builtins:json_parse(Bin2, undefined)};
                        {error, _} -> not_found
                    end
            end;
        false ->
            not_found
    end.

cjs_resolve(SpecVal, Importer) when is_binary(Importer) ->
    BasePath = normalize_base_path(Importer),
    SpecBin = sunbeam_js:to_string(SpecVal),
    case get_state({cjs_path_to_mod, BasePath}) of
        {ok, ImporterMod} -> cjs_resolve_with_dir(SpecBin, ImporterMod, compute_base_dir(BasePath));
        undefined -> cjs_resolve_with_dir(SpecBin, undefined, compute_base_dir(BasePath))
    end;
cjs_resolve(SpecVal, ImporterMod) ->
    SpecBin = sunbeam_js:to_string(SpecVal),
    cjs_resolve_with_dir(SpecBin, ImporterMod, cjs_dirname(ImporterMod)).

cjs_resolve_with_dir(SpecBin, ImporterMod, BaseDir) ->
    ReqMap = case ImporterMod of
        undefined -> #{};
        _ ->
            case get_state({cjs_meta, ImporterMod}) of
                {ok, #{require_map := RM}} -> RM;
                _ -> #{}
            end
    end,
    case maps:find(SpecBin, ReqMap) of
        {ok, {mod, _TargetAtom, ResolvedPath}} -> ResolvedPath;
        {ok, {mod, TargetAtom}} -> cjs_filename(TargetAtom);
        {ok, {node, BareSpec}} -> BareSpec;
        {ok, {sunbeam, SunbeamSpec}} -> SunbeamSpec;
        {ok, {otp, OtpAtom}} -> <<"otp:", (atom_to_binary(OtpAtom, utf8))/binary>>;
        {ok, {extern, _ExtAtom, ResolvedPath}} -> ResolvedPath;
        {ok, {extern, ExtAtom}} -> atom_to_binary(ExtAtom, utf8);
        error ->
            case SpecBin of
                <<"otp:", _/binary>> -> SpecBin;
                <<"node:", Rest/binary>> -> Rest;
                _ ->
                    case is_node_builtin(SpecBin) of
                        true -> SpecBin;
                        false ->
                            Cand = resolve_relative_path(BaseDir, SpecBin),
                            case lookup_registered_path(Cand) of
                                {ok, _TargetAtom, MatchedPath} -> MatchedPath;
                                undefined ->
                                    case get_state({cjs_path_to_mod, SpecBin}) of
                                        {ok, _} -> SpecBin;
                                        undefined -> throw_module_not_found(SpecBin)
                                    end
                            end
                    end
            end
    end.

throw_module_not_found(SpecBin) ->
    Err = make_error(<<"Error">>, <<"Cannot find module '", SpecBin/binary, "'">>),
    sunbeam_js:set_prop(Err, <<"code">>, <<"MODULE_NOT_FOUND">>),
    throw_js(Err).

import_mod(ModAtom) when is_atom(ModAtom) ->
    ModTab = current_mod_tab(),
    case ets:lookup(ModTab, ModAtom) of
        [{ModAtom, loaded, ExportsObj, _ModObj}] ->
            ExportsObj;
        [{ModAtom, loading, _OldExports, ModuleObj}] ->
            %% Circular import: return live module.exports!
            sunbeam_js:get_prop(ModuleObj, <<"exports">>);
        [] ->
            PrevInitPhase = erlang:put(sunbeam_init_phase, true),
            try
                {_ExportsObj, _ModuleObj} = ensure_module_slot(ModAtom),
                case code:ensure_loaded(ModAtom) of
                    {module, ModAtom} ->
                        _ = ModAtom:'__sunbeam_init'(),
                        cjs_finish(ModAtom);
                    {error, Reason} ->
                        ets:delete(ModTab, ModAtom),
                        Err = make_error(<<"Error">>, iolist_to_binary(
                            io_lib:format("Cannot find module '~p': ~p", [ModAtom, Reason])
                        )),
                        sunbeam_js:set_prop(Err, <<"code">>, <<"MODULE_NOT_FOUND">>),
                        throw_js(Err)
                end
            after
                case PrevInitPhase of
                    undefined -> erlang:erase(sunbeam_init_phase);
                    _ -> erlang:put(sunbeam_init_phase, PrevInitPhase)
                end
            end
    end.

import_node(SpecBin) when is_binary(SpecBin) ->
    Normalized = strip_node_prefix(SpecBin),
    case code:ensure_loaded(sunbeam_node_registry) of
        {module, sunbeam_node_registry} ->
            PrevInitPhase = erlang:put(sunbeam_init_phase, true),
            try
                ModExports = sunbeam_node_registry:import_node(Normalized),
                promote_node_module(Normalized, ModExports),
                ModExports
            after
                case PrevInitPhase of
                    undefined -> erlang:erase(sunbeam_init_phase);
                    _ -> erlang:put(sunbeam_init_phase, PrevInitPhase)
                end
            end;
        _ ->
            throw_js(make_error(<<"Error">>, <<"Node.js stdlib module not loaded: ", Normalized/binary>>))
    end;
import_node(Spec) ->
    import_node(sunbeam_js:to_string(Spec)).

import_sunbeam(SpecBin) when is_binary(SpecBin) ->
    Norm = normalize_sunbeam_spec(SpecBin),
    case get_state({sunbeam_mod, Norm}) of
        {ok, Cached} ->
            Cached;
        undefined ->
            case code:ensure_loaded(sunbeam_std_registry) of
                {module, sunbeam_std_registry} ->
                    ModExports = sunbeam_std_registry:import_sunbeam(Norm),
                    put_state({sunbeam_mod, Norm}, ModExports),
                    promote_node_module({sunbeam, Norm}, ModExports),
                    ModExports;
                _ ->
                    throw_js(make_error(<<"Error">>, <<"sunbeam OTP stdlib module not loaded: ", SpecBin/binary>>))
            end
    end;
import_sunbeam(Spec) ->
    import_sunbeam(sunbeam_js:to_string(Spec)).

normalize_sunbeam_spec(<<"sunbeam">>) -> <<"sunbeam">>;
normalize_sunbeam_spec(<<"sunbeam/", Rest/binary>>) -> <<"sunbeam/", Rest/binary>>;
normalize_sunbeam_spec(Other) -> Other.

%% Instantiate a completely independent isolate copy of a loaded BEAM JS module
%% graph (fresh module-level cells, scratch globals, and caches) in a clean
%% arena-free helper process without mutating `sunbeam_modules`.
instantiate_isolated(Mod) ->
    instantiate_isolated(Mod, undefined).

instantiate_isolated(ModBin, IsoLoop) when is_binary(ModBin) ->
    instantiate_isolated(binary_to_atom(ModBin, utf8), IsoLoop);
instantiate_isolated(ModAtom, IsoLoop) when is_atom(ModAtom) ->
    Self = self(),
    Tag = make_ref(),
    {_Pid, MonRef} = spawn_monitor(fun() ->
        IsoTab = ets:new(sunbeam_iso_mods, [set, public, {read_concurrency, true}]),
        erlang:put(sunbeam_mod_tab, IsoTab),
        erlang:put(sunbeam_init_phase, true),
        case IsoLoop of
            P when is_pid(P) ->
                erlang:put(sunbeam_iso_loop, P),
                erlang:put(sunbeam_iso_g, P),
                ets:insert(sunbeam_state, {{iso_g_enabled, P}, true}),
                ets:insert(sunbeam_state, {{iso_mod_tab, P}, IsoTab});
            _ -> ok
        end,
        try
            Exports = import_mod(ModAtom),
            case IsoLoop of
                P2 when is_pid(P2) ->
                    case whereis(sunbeam_ets_owner) of
                        Owner when is_pid(Owner) ->
                            try ets:give_away(IsoTab, Owner, iso_mods) catch _:_ -> ok end;
                        _ -> ok
                    end;
                _ ->
                    try ets:delete(IsoTab) catch _:_ -> ok end
            end,
            Self ! {Tag, ok, Exports}
        catch
            throw:{ts_throw, Err} ->
                try ets:delete(IsoTab) catch _:_ -> ok end,
                Self ! {Tag, js_throw, Err};
            Class:Reason:Stack ->
                try ets:delete(IsoTab) catch _:_ -> ok end,
                Self ! {Tag, erl_err, Class, Reason, Stack}
        after
            erlang:erase(sunbeam_iso_g),
            erlang:erase(sunbeam_iso_loop),
            erlang:erase(sunbeam_init_phase),
            erlang:erase(sunbeam_mod_tab)
        end
    end),
    receive
        {Tag, ok, Exports} ->
            demonitor(MonRef, [flush]),
            Exports;
        {Tag, js_throw, Err} ->
            demonitor(MonRef, [flush]),
            throw_js(Err);
        {Tag, erl_err, Class, Reason, Stack} ->
            demonitor(MonRef, [flush]),
            erlang:raise(Class, Reason, Stack);
        {'DOWN', MonRef, process, _, Reason} ->
            throw_js(make_error(<<"Error">>, iolist_to_binary(
                io_lib:format("Isolate init crashed for '~p': ~p", [ModAtom, Reason])
            )))
    end.

%% Non-blocking asynchronous isolate instantiation: spawns the isolated module
%% loader on a dedicated BEAM process and immediately returns a JS Promise so
%% background pre-warming never blocks `sunbeam_event_loop` or HTTP handlers.
instantiate_isolated_async(Mod) ->
    instantiate_isolated_async(Mod, undefined).

instantiate_isolated_async(ModBin, IsoLoop) when is_binary(ModBin) ->
    instantiate_isolated_async(binary_to_atom(ModBin, utf8), IsoLoop);
instantiate_isolated_async(ModAtom, IsoLoop) when is_atom(ModAtom) ->
    Promise = sunbeam_builtins:promise_new(),
    sunbeam_gc:barrier(Promise),
    spawn(fun() ->
        IsoTab = ets:new(sunbeam_iso_mods, [set, public, {read_concurrency, true}]),
        erlang:put(sunbeam_mod_tab, IsoTab),
        erlang:put(sunbeam_init_phase, true),
        case IsoLoop of
            P when is_pid(P) ->
                erlang:put(sunbeam_iso_loop, P),
                erlang:put(sunbeam_iso_g, P),
                ets:insert(sunbeam_state, {{iso_g_enabled, P}, true}),
                ets:insert(sunbeam_state, {{iso_mod_tab, P}, IsoTab});
            _ -> ok
        end,
        try
            Exports = import_mod(ModAtom),
            case IsoLoop of
                P2 when is_pid(P2) ->
                    case is_process_alive(P2) of
                        true ->
                            case whereis(sunbeam_ets_owner) of
                                Owner when is_pid(Owner) ->
                                    try ets:give_away(IsoTab, Owner, iso_mods) catch _:_ -> ok end;
                                _ -> ok
                            end,
                            %% Dekker check: if IsoLoop stopped concurrently before give_away, clean up.
                            case is_process_alive(P2) of
                                true -> ok;
                                false ->
                                    ets:delete(sunbeam_state, {iso_mod_tab, P2}),
                                    ets:delete(sunbeam_state, {iso_g_enabled, P2}),
                                    try ets:match_delete(sunbeam_state, {{iso_g, P2, '_'}, '_'}) catch _:_ -> ok end,
                                    try ets:delete(IsoTab) catch _:_ -> ok end
                            end;
                        false ->
                            ets:delete(sunbeam_state, {iso_mod_tab, P2}),
                            ets:delete(sunbeam_state, {iso_g_enabled, P2}),
                            try ets:match_delete(sunbeam_state, {{iso_g, P2, '_'}, '_'}) catch _:_ -> ok end,
                            try ets:delete(IsoTab) catch _:_ -> ok end
                    end;
                _ ->
                    try ets:delete(IsoTab) catch _:_ -> ok end
            end,
            sunbeam_gc:barrier(Exports),
            sunbeam_builtins:promise_resolve(Promise, Exports)
        catch
            throw:{ts_throw, Err} ->
                try ets:delete(IsoTab) catch _:_ -> ok end,
                sunbeam_builtins:promise_reject(Promise, Err);
            Class:Reason:Stack ->
                try ets:delete(IsoTab) catch _:_ -> ok end,
                Caught = catch_error(Class, Reason, Stack),
                sunbeam_builtins:promise_reject(Promise, Caught)
        after
            erlang:erase(sunbeam_iso_g),
            erlang:erase(sunbeam_iso_loop),
            erlang:erase(sunbeam_init_phase),
            erlang:erase(sunbeam_mod_tab)
        end
    end),
    Promise.

%% Re-evaluate a freshly hot-loaded BEAM module so its updated exports &
%% classes are immediately visible to live GenServer code_change / callers.
reload_module(ModBin) when is_binary(ModBin) ->
    reload_module(binary_to_atom(ModBin, utf8));
reload_module(ModAtom) when is_atom(ModAtom) ->
    case ets:take(sunbeam_modules, ModAtom) of
        [{ModAtom, _, OldExports, _}] ->
            case OldExports of
                {_, OldRef} -> invalidate_promoted_static(OldRef);
                _ -> ok
            end,
            clear_promoted_protos();
        _ ->
            %% First load of a brand-new (e.g. versioned) module: nothing was overwritten,
            %% so keep all promoted prototype & JIT const caches hot!
            ok
    end,
    {_ExportsObj, _ModuleObj} = ensure_module_slot(ModAtom),
    case code:ensure_loaded(ModAtom) of
        {module, ModAtom} ->
            PrevInitPhase = erlang:put(sunbeam_init_phase, true),
            try
                _ = ModAtom:'__sunbeam_init'(),
                Res = cjs_finish(ModAtom),
                Res
            after
                case PrevInitPhase of
                    undefined -> erlang:erase(sunbeam_init_phase);
                    _ -> erlang:put(sunbeam_init_phase, PrevInitPhase)
                end,
                maybe_schedule_const_compile_current()
            end;
        {error, Reason} ->
            ets:delete(sunbeam_modules, ModAtom),
            Err = make_error(<<"Error">>, iolist_to_binary(
                io_lib:format("Cannot reload module '~p': ~p", [ModAtom, Reason])
            )),
            sunbeam_js:set_prop(Err, <<"code">>, <<"MODULE_NOT_FOUND">>),
            throw_js(Err)
    end.

%% Inspect a JS function / class constructor to find its defining BEAM module atom.
get_mod_atom_for_fn({ts_fn, Ref}) ->
    CallSpec = case resolve_fn_call(Ref) of
        {ok, _Kind, Spec} -> Spec;
        error -> undefined
    end,
    callspec_to_mod(CallSpec);
get_mod_atom_for_fn({ts_fast_fn, _Tag, DirectFun, _Name, _Arity}) when is_function(DirectFun) ->
    case erlang:fun_info(DirectFun, module) of
        {module, M} -> {ok, M};
        _ -> undefined
    end;
get_mod_atom_for_fn(Fun) when is_function(Fun) ->
    case erlang:fun_info(Fun, module) of
        {module, M} -> {ok, M};
        _ -> undefined
    end;
get_mod_atom_for_fn(_) ->
    undefined.

callspec_to_mod({mfa, Mod, _Fun, _Env}) ->
    {ok, Mod};
callspec_to_mod({fun2, BeamFun}) when is_function(BeamFun) ->
    case erlang:fun_info(BeamFun, module) of
        {module, M} -> {ok, M};
        _ -> undefined
    end;
callspec_to_mod({Tag, DirectFun})
  when is_function(DirectFun),
       (Tag =:= direct0 orelse Tag =:= direct1 orelse Tag =:= direct2 orelse Tag =:= direct3 orelse
        Tag =:= direct_this0 orelse Tag =:= direct_this1 orelse Tag =:= direct_this2 orelse Tag =:= direct_this3) ->
    case erlang:fun_info(DirectFun, module) of
        {module, M} -> {ok, M};
        _ -> undefined
    end;
callspec_to_mod({class, CtorFn, _Super}) ->
    get_mod_atom_for_fn(CtorFn);
callspec_to_mod({bound, TargetFn, _This, _Args}) ->
    get_mod_atom_for_fn(TargetFn);
callspec_to_mod(_) ->
    undefined.

%% Find the user TS module atom that defines a GenServer handler (class, instance, or plain object).
get_mod_atom_for_handler({ts_fn, _} = Ctor) ->
    case get_mod_atom_for_fn(Ctor) of
        {ok, M} ->
            case is_user_ts_mod(M) of
                true -> {ok, M};
                false -> find_mod_in_obj_methods(sunbeam_js:get_prop(Ctor, <<"prototype">>))
            end;
        undefined ->
            find_mod_in_obj_methods(sunbeam_js:get_prop(Ctor, <<"prototype">>))
    end;
get_mod_atom_for_handler({ts_obj, _} = Obj) ->
    find_mod_in_obj_methods(Obj);
get_mod_atom_for_handler(_) ->
    undefined.

find_mod_in_obj_methods(Obj) ->
    case sunbeam_js:is_object_like(Obj) of
        false -> undefined;
        true ->
            Candidates = [<<"handleCall">>, <<"init">>, <<"handleCast">>, <<"handleInfo">>, <<"codeChange">>, <<"terminate">>],
            case find_first_user_mod(Obj, Candidates) of
                {ok, _} = Found -> Found;
                undefined ->
                    OwnKeys = sunbeam_js:own_string_keys(Obj),
                    find_first_user_mod(Obj, OwnKeys)
            end
    end.

find_first_user_mod(_Obj, []) ->
    undefined;
find_first_user_mod(Obj, [K | Rest]) ->
    case (try sunbeam_js:get_prop(Obj, K) catch _:_ -> undefined end) of
        Fn when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
            case get_mod_atom_for_fn(Fn) of
                {ok, M} ->
                    case is_user_ts_mod(M) of
                        true -> {ok, M};
                        false -> find_first_user_mod(Obj, Rest)
                    end;
                undefined ->
                    find_first_user_mod(Obj, Rest)
            end;
        _ ->
            find_first_user_mod(Obj, Rest)
    end.

is_user_ts_mod(ModAtom) when is_atom(ModAtom) ->
    Bin = atom_to_binary(ModAtom, utf8),
    case Bin of
        <<"sunbeam$mod$", _/binary>> -> true;
        <<"sunbeam_", _/binary>> -> false;
        _ -> true
    end.

import_otp(ModAtom) when is_atom(ModAtom) ->
    sunbeam_otp:import_otp(ModAtom);
import_otp(SpecBin) when is_binary(SpecBin) ->
    sunbeam_otp:import_otp(binary_to_atom(SpecBin, utf8)).

import_extern(ModAtom) when is_atom(ModAtom) ->
    sunbeam_otp:import_extern(ModAtom);
import_extern(SpecBin) when is_binary(SpecBin) ->
    sunbeam_otp:import_extern(binary_to_atom(SpecBin, utf8)).

dynamic_import(SpecVal, ImporterMod) ->
    async_spawn(fun() ->
        cjs_require(SpecVal, ImporterMod)
    end).

require(SpecVal, ImporterMod) ->
    cjs_require(SpecVal, ImporterMod).

register_module_alias(SpecBin, ModAtom) ->
    put_state({mod_alias, SpecBin}, ModAtom).

reexport_all(TargetExports, SourceExports) ->
    Keys = sunbeam_js:own_enumerable_keys(SourceExports),
    lists:foreach(
        fun(Key) ->
            case Key of
                <<"default">> -> ok;
                <<"__esModule">> -> ok;
                _ ->
                    Val = sunbeam_js:get_prop(SourceExports, Key),
                    sunbeam_js:set_prop(TargetExports, Key, Val)
            end
        end,
        Keys
    ),
    ok.

meta_url(PathBin) when is_binary(PathBin) ->
    case PathBin of
        <<"file://", _/binary>> -> PathBin;
        <<"/", _/binary>> -> <<"file://", PathBin/binary>>;
        _ ->
            {ok, Cwd} = file:get_cwd(),
            CwdBin = unicode:characters_to_binary(Cwd),
            <<"file://", CwdBin/binary, "/", PathBin/binary>>
    end.

strip_node_prefix(<<"node:", Rest/binary>>) -> Rest;
strip_node_prefix(Other) -> Other.

is_node_builtin(SpecBin) ->
    case code:ensure_loaded(sunbeam_node_registry) of
        {module, sunbeam_node_registry} ->
            sunbeam_node_registry:is_builtin(SpecBin);
        _ ->
            false
    end.

%%====================================================================
%% Globals
%%====================================================================

global_this() ->
    case persistent_term:get({sunbeam_pt, global_this}, undefined) of
        undefined ->
            case ets:lookup(sunbeam_state, global_this) of
                [{global_this, Obj}] -> Obj;
                [] ->
                    init(),
                    persistent_term:get({sunbeam_pt, global_this})
            end;
        Obj ->
            Obj
    end.

get_global(NameBin) when is_binary(NameBin) ->
    case erlang:get(sunbeam_iso_g) of
        IsoG when is_pid(IsoG) ->
            case ets:lookup_element(sunbeam_state, {iso_g, IsoG, NameBin}, 2, '$sunbeam_iso_miss') of
                '$sunbeam_iso_miss' -> get_global_host(NameBin);
                {iso_desc, #{get := Getter}} when Getter =/= undefined -> call0(Getter, global_this());
                {iso_desc, #{value := V}} -> V;
                {iso_desc, _} -> undefined;
                IsoVal -> IsoVal
            end;
        _ ->
            get_global_host(NameBin)
    end.

get_global_host(NameBin) ->
    case persistent_term:get({sunbeam_pt, global_snap}, undefined) of
        undefined ->
            get_global_slow_host(NameBin);
        Snap ->
            case maps:find(NameBin, Snap) of
                {ok, Val} -> Val;
                error -> get_global_slow_host(NameBin)
            end
    end.

get_global_slow_host(NameBin) ->
    {ts_obj, GlobalRef} = Global = global_this(),
    case ets:lookup(sunbeam_heap, GlobalRef) of
        [{GlobalRef, #{props := Props} = Entry}] ->
            case maps:find(NameBin, Props) of
                {ok, {v, Val}} -> Val;
                {ok, {desc, #{value := Val}}} -> Val;
                {ok, {desc, #{get := Getter}}} ->
                    case Getter of
                        undefined -> undefined;
                        _ -> call(Getter, Global, [])
                    end;
                {ok, {desc, _}} -> undefined;
                error ->
                    case sunbeam_js:has_prop(NameBin, maps:get(proto, Entry, null)) of
                        true -> sunbeam_js:get_prop(Global, NameBin);
                        false -> throw_js(make_error(<<"ReferenceError">>, <<NameBin/binary, " is not defined">>))
                    end
            end;
        [] ->
            throw_js(make_error(<<"ReferenceError">>, <<NameBin/binary, " is not defined">>))
    end.

set_global(NameBin, Val) when is_binary(NameBin) ->
    sunbeam_js:set_prop(global_this(), NameBin, Val).

typeof_global(NameBin) when is_binary(NameBin) ->
    case erlang:get(sunbeam_iso_g) of
        undefined ->
            case persistent_term:get({sunbeam_pt, global_snap}, undefined) of
                Snap when is_map(Snap) ->
                    case maps:find(NameBin, Snap) of
                        {ok, Val} -> sunbeam_js:typeof(Val);
                        error ->
                            Global = global_this(),
                            case sunbeam_js:has_prop(NameBin, Global) of
                                true -> sunbeam_js:typeof(sunbeam_js:get_prop(Global, NameBin));
                                false -> <<"undefined">>
                            end
                    end;
                _ ->
                    Global = global_this(),
                    case sunbeam_js:has_prop(NameBin, Global) of
                        true -> sunbeam_js:typeof(sunbeam_js:get_prop(Global, NameBin));
                        false -> <<"undefined">>
                    end
            end;
        _ ->
            Global = global_this(),
            case sunbeam_js:has_prop(NameBin, Global) of
                true -> sunbeam_js:typeof(sunbeam_js:get_prop(Global, NameBin));
                false -> <<"undefined">>
            end
    end.

%%====================================================================
%% Mutable Closure Cells
%%====================================================================

cell_new(InitVal) ->
    case erlang:get(sunbeam_init_phase) of
        true ->
            maybe_escape_val(InitVal),
            Ref = alloc_global_ref(),
            ets:insert(sunbeam_heap, {Ref, cell, InitVal, clean}),
            sunbeam_gc:barrier_write(Ref, InitVal),
            {ts_cell, Ref};
        _ ->
            case erlang:get(sunbeam_arena_pdict) of
                undefined ->
                    maybe_escape_val(InitVal),
                    Ref = alloc_global_ref(),
                    ets:insert(sunbeam_heap, {Ref, cell, InitVal, clean}),
                    sunbeam_gc:barrier_write(Ref, InitVal),
                    {ts_cell, Ref};
                Tab ->
                    Id = erlang:get(sunbeam_arena_seq) + 1,
                    erlang:put(sunbeam_arena_seq, Id),
                    erlang:put(-Id, {cell, InitVal}),
                    {ts_cell, {lref, Tab, Id}}
            end
    end.

cell_get({ts_cell, {lref, Tab, Id}}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            {cell, V} = erlang:get(-Id),
            V;
        _ ->
            ets:lookup_element(real_arena_tab(Tab), Id, 3)
    end;
cell_get({ts_cell, Ref}) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case erlang:get(sunbeam_overlay) of
        undefined ->
            cell_get_preinit_fast(Ref);
        M ->
            case maps:find({cell, Ref}, M) of
                {ok, OVal} -> OVal;
                error -> cell_get_preinit_fast(Ref)
            end
    end;
cell_get({ts_cell, Ref}) ->
    case erlang:get(sunbeam_overlay) of
        undefined ->
            ets:lookup_element(sunbeam_heap, Ref, 3);
        M ->
            case maps:find({cell, Ref}, M) of
                {ok, OVal} -> OVal;
                error -> ets:lookup_element(sunbeam_heap, Ref, 3)
            end
    end.

cell_get_preinit_fast(Ref) ->
    case sunbeam_const:rc(Ref) of
        '$sunbeam_cell_miss' ->
            case persistent_term:get({sunbeam_rc, Ref}, '$sunbeam_cell_miss') of
                '$sunbeam_cell_miss' ->
                    case persistent_term:get({sunbeam_ac, Ref}, undefined) of
                        undefined ->
                            case ets:lookup(sunbeam_heap, Ref) of
                                [{Ref, cell, {atomic, ARef}, _Flag}] ->
                                    atomics:get(ARef, 1);
                                [{Ref, cell, Val, clean}] ->
                                    maybe_promote_ro_cell(Ref),
                                    Val;
                                [{Ref, cell, Val, _Flag}] ->
                                    Val
                            end;
                        ARef ->
                            atomics:get(ARef, 1)
                    end;
                Val ->
                    Val
            end;
        Val ->
            Val
    end.

%% Promote read-only global CJS binding cells into persistent_term once (cap 1024).
%% Uses atomic ets:select_replace (clean -> watched) + Dekker post-check so concurrent
%% cell_set/cell_*_incr can NEVER leave a stale value in persistent_term.
maybe_promote_ro_cell(Ref) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case can_promote_ro() of
        false -> ok;
        true ->
            case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
                undefined -> ok;
                Atomics ->
                    case atomics:get(Atomics, 10) < 16384 of
                        false -> ok;
                        true ->
                            case ets:insert_new(sunbeam_promoted_protos, {{ro_cell, Ref}, true}) of
                                false -> ok;
                                true ->
                                    ets:insert(sunbeam_promoted_refs, {{ro_cell, Ref}, true}),
                                    case ets:select_replace(sunbeam_heap, [{{Ref, cell, '$1', clean}, [], [{{Ref, cell, '$1', watched}}]}]) of
                                        1 ->
                                            case ets:lookup(sunbeam_heap, Ref) of
                                                [{Ref, cell, CurVal, watched}] ->
                                                    _ = atomics:add_get(Atomics, 10, 1),
                                                    persistent_term:put({sunbeam_rc, Ref}, CurVal),
                                                    maybe_schedule_const_compile(Atomics),
                                                    case ets:lookup_element(sunbeam_heap, Ref, 4) of
                                                        watched -> ok;
                                                        _ -> invalidate_ro_cell(Ref)
                                                    end;
                                                _ ->
                                                    invalidate_ro_cell(Ref)
                                            end;
                                        0 ->
                                            ets:delete(sunbeam_promoted_refs, {ro_cell, Ref}),
                                            ok
                                    end
                            end
                    end
            end
    end;
maybe_promote_ro_cell(_) ->
    ok.

invalidate_ro_cell(Ref) ->
    case ets:take(sunbeam_promoted_refs, {ro_cell, Ref}) of
        [] -> ok;
        _ ->
            persistent_term:erase({sunbeam_rc, Ref}),
            invalidate_const_cache(),
            ok
    end.

mark_global_cell_mutable(Ref) ->
    case ets:lookup_element(sunbeam_heap, Ref, 4) of
        mutable -> ok;
        atomics -> ok;
        retired -> ok;
        _ ->
            _ = ets:select_replace(sunbeam_heap, [
                {{Ref, cell, '$1', clean}, [], [{{Ref, cell, '$1', mutable}}]},
                {{Ref, cell, '$1', watched}, [], [{{Ref, cell, '$1', mutable}}]}
            ]),
            invalidate_ro_cell(Ref)
    end.

%% Promote hot global integer counter cell to a lock-free OTP atomics slot at {sunbeam_ac, Ref}.
%% Uses atomic ets:select_replace ({Ref, cell, CurVal, Flag} -> {Ref, cell, {atomic, ARef}, atomics})
%% so even 16–96 cores concurrently running cell_post_incr from iteration 0 lose 0 updates and 0 duplicates.
maybe_promote_atomic_cell(Ref) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined -> ok;
        Atomics ->
            case atomics:get(Atomics, 12) < 1024 of
                false -> ok;
                true ->
                    case ets:lookup(sunbeam_heap, Ref) of
                        [{Ref, cell, CurVal, Flag}]
                          when is_integer(CurVal), Flag =/= retired, Flag =/= atomics,
                               CurVal >= -4503599627370495, CurVal =< 4503599627370495 ->
                            ARef = atomics:new(1, [{signed, true}]),
                            atomics:put(ARef, 1, CurVal),
                            case ets:select_replace(
                                sunbeam_heap,
                                [{{Ref, cell, CurVal, Flag}, [], [{{Ref, cell, {const, {atomic, ARef}}, atomics}}]}]
                            ) of
                                1 ->
                                    invalidate_ro_cell(Ref),
                                    ets:insert(sunbeam_promoted_refs, {{atomic_cell, Ref}, true}),
                                    _ = atomics:add_get(Atomics, 12, 1),
                                    persistent_term:put({sunbeam_ac, Ref}, ARef),
                                    case ets:lookup_element(sunbeam_heap, Ref, 4) of
                                        atomics -> ok;
                                        _ ->
                                            ets:delete(sunbeam_promoted_refs, {atomic_cell, Ref}),
                                            persistent_term:erase({sunbeam_ac, Ref}),
                                            ok
                                    end;
                                0 ->
                                    ok
                            end;
                        _ ->
                            ok
                    end
            end
    end;
maybe_promote_atomic_cell(_) ->
    ok.

retire_atomic_cell(Ref, Val) ->
    ets:update_element(sunbeam_heap, Ref, [{3, Val}, {4, retired}]),
    case ets:take(sunbeam_promoted_refs, {atomic_cell, Ref}) of
        [] ->
            case persistent_term:get({sunbeam_ac, Ref}, undefined) of
                undefined -> ok;
                _ -> persistent_term:erase({sunbeam_ac, Ref}), ok
            end;
        _ ->
            persistent_term:erase({sunbeam_ac, Ref}),
            ok
    end.

atomic_cell_pre_incr(Ref, ARef, Delta) ->
    NewVal = atomics:add_get(ARef, 1, Delta),
    if NewVal >= -9007199254740991, NewVal =< 9007199254740991 ->
           NewVal;
       true ->
           Safe = sunbeam_js:add(NewVal - Delta, Delta),
           retire_atomic_cell(Ref, Safe),
           Safe
    end.

atomic_cell_post_incr(Ref, ARef, Delta) ->
    NewVal = atomics:add_get(ARef, 1, Delta),
    OldVal = NewVal - Delta,
    if NewVal >= -9007199254740991, NewVal =< 9007199254740991 ->
           OldVal;
       true ->
           Safe = sunbeam_js:add(OldVal, Delta),
           retire_atomic_cell(Ref, Safe),
           sunbeam_js:to_number(OldVal)
    end.

atomic_cell_add_assign(Ref, ARef, Val) ->
    NewVal = atomics:add_get(ARef, 1, Val),
    if NewVal >= -9007199254740991, NewVal =< 9007199254740991 ->
           NewVal;
       true ->
           Safe = sunbeam_js:add(NewVal - Val, Val),
           retire_atomic_cell(Ref, Safe),
           Safe
    end.

cell_set({ts_cell, {lref, Tab, Id}}, Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            erlang:put(-Id, {cell, Val}),
            Val;
        _ ->
            maybe_escape_val(Val),
            RealTab = real_arena_tab(Tab),
            sunbeam_gc:barrier_ets_old(RealTab, Id),
            ets:update_element(RealTab, Id, {3, Val}),
            sunbeam_gc:barrier(Val),
            Val
    end;
cell_set({ts_cell, Ref}, Val) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case try_overlay_cell(Ref, Val) of
        true ->
            Val;
        false ->
            overlay_del_cell(Ref),
            case persistent_term:get({sunbeam_ac, Ref}, undefined) of
                undefined ->
                    maybe_defer_escape_cell(Ref, Val),
                    sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
                    case ets:lookup(sunbeam_heap, Ref) of
                        [{Ref, cell, {atomic, ARef}, atomics}] ->
                            if is_integer(Val), Val >= -9007199254740991, Val =< 9007199254740991 ->
                                   atomics:put(ARef, 1, Val);
                               true ->
                                   retire_atomic_cell(Ref, Val)
                            end;
                        [{Ref, cell, OldVal, _}] when OldVal =:= Val, not is_float(Val) ->
                            ok;
                        [{Ref, cell, _, clean}] ->
                            case erlang:get(sunbeam_arena_active) of
                                undefined -> ets:update_element(sunbeam_heap, Ref, {3, Val});
                                _ ->
                                    ets:update_element(sunbeam_heap, Ref, [{3, Val}, {4, mutable}]),
                                    invalidate_ro_cell(Ref)
                            end;
                        [{Ref, cell, _, watched}] ->
                            ets:update_element(sunbeam_heap, Ref, [{3, Val}, {4, mutable}]),
                            invalidate_ro_cell(Ref);
                        _ ->
                            ets:update_element(sunbeam_heap, Ref, {3, Val})
                    end,
                    sunbeam_gc:barrier_write(Ref, Val),
                    Val;
                ARef ->
                    if is_integer(Val), Val >= -9007199254740991, Val =< 9007199254740991 ->
                           atomics:put(ARef, 1, Val),
                           Val;
                       true ->
                           maybe_escape_val(Val),
                           retire_atomic_cell(Ref, Val),
                           sunbeam_gc:barrier_write(Ref, Val),
                           Val
                    end
            end
    end;
cell_set({ts_cell, Ref}, Val) ->
    case try_overlay_cell(Ref, Val) of
        true ->
            Val;
        false ->
            overlay_del_cell(Ref),
            maybe_defer_escape_cell(Ref, Val),
            sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
            ets:update_element(sunbeam_heap, Ref, {3, Val}),
            sunbeam_gc:barrier(Val),
            Val
    end.

%% Lock-free atomic ++x / --x / x += k / x -= k across parallel BEAM cores!
cell_pre_incr({ts_cell, {lref, Tab, Id}}, Delta) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            {cell, OldVal} = erlang:get(-Id),
            NewVal = if is_integer(OldVal), is_integer(Delta), OldVal >= -4503599627370495, OldVal =< 4503599627370495 ->
                            OldVal + Delta;
                        true ->
                            cell_incr_js(OldVal, Delta)
                     end,
            erlang:put(-Id, {cell, NewVal}),
            NewVal;
        _ ->
            cell_pre_incr_tab(Tab, Id, Delta)
    end;
cell_pre_incr({ts_cell, Ref}, Delta) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_integer(Delta) ->
    case persistent_term:get({sunbeam_ac, Ref}, undefined) of
        undefined ->
            cell_pre_incr_global_ets(Ref, Delta);
        ARef ->
            atomic_cell_pre_incr(Ref, ARef, Delta)
    end;
cell_pre_incr({ts_cell, Ref}, Delta) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case persistent_term:get({sunbeam_ac, Ref}, undefined) of
        undefined ->
            Res = cell_pre_incr_tab(sunbeam_heap, Ref, Delta),
            mark_global_cell_mutable(Ref),
            Res;
        ARef ->
            OldVal = atomics:get(ARef, 1),
            NewVal = cell_incr_js(OldVal, Delta),
            retire_atomic_cell(Ref, NewVal),
            NewVal
    end;
cell_pre_incr({ts_cell, Ref}, Delta) ->
    cell_pre_incr_tab(sunbeam_heap, Ref, Delta).

cell_pre_incr_global_ets(Ref, Delta) ->
    try ets:update_counter(sunbeam_heap, Ref, {3, Delta}) of
        NewVal when NewVal >= -9007199254740991, NewVal =< 9007199254740991 ->
            maybe_promote_atomic_cell(Ref),
            mark_global_cell_mutable(Ref),
            NewVal;
        BigVal ->
            Safe = sunbeam_js:add(BigVal - Delta, Delta),
            ets:update_element(sunbeam_heap, Ref, [{3, Safe}, {4, retired}]),
            invalidate_ro_cell(Ref),
            Safe
    catch
        error:badarg ->
            case ets:lookup_element(sunbeam_heap, Ref, 3) of
                {atomic, ARef} ->
                    atomic_cell_pre_incr(Ref, ARef, Delta);
                OldVal ->
                    NewVal = cell_incr_js(OldVal, Delta),
                    ets:update_element(sunbeam_heap, Ref, {3, NewVal}),
                    mark_global_cell_mutable(Ref),
                    NewVal
            end
    end.

cell_pre_incr_tab(Tab, Key, Delta) when is_integer(Delta) ->
    try ets:update_counter(real_arena_tab(Tab), Key, {3, Delta}) of
        NewVal when NewVal >= -9007199254740991, NewVal =< 9007199254740991 ->
            NewVal;
        BigVal ->
            Safe = sunbeam_js:add(BigVal - Delta, Delta),
            ets:update_element(real_arena_tab(Tab), Key, {3, Safe}),
            Safe
    catch
        error:badarg ->
            OldVal = ets:lookup_element(real_arena_tab(Tab), Key, 3),
            NewVal = cell_incr_js(OldVal, Delta),
            ets:update_element(real_arena_tab(Tab), Key, {3, NewVal}),
            NewVal
    end;
cell_pre_incr_tab(Tab, Key, Delta) ->
    case ets:lookup_element(real_arena_tab(Tab), Key, 3) of
        {atomic, ARef} ->
            OldVal = atomics:get(ARef, 1),
            NewVal = cell_incr_js(OldVal, Delta),
            retire_atomic_cell(Key, NewVal),
            NewVal;
        OldVal ->
            NewVal = cell_incr_js(OldVal, Delta),
            ets:update_element(real_arena_tab(Tab), Key, {3, NewVal}),
            NewVal
    end.

cell_post_incr({ts_cell, {lref, Tab, Id}}, Delta) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            {cell, OldVal} = erlang:get(-Id),
            case OldVal of
                I when is_integer(I), is_integer(Delta), I >= -4503599627370495, I =< 4503599627370495 ->
                    erlang:put(-Id, {cell, I + Delta}),
                    I;
                {ts_bigint, BI} ->
                    erlang:put(-Id, {cell, {ts_bigint, BI + trunc(Delta)}}),
                    OldVal;
                _ ->
                    OldNum = sunbeam_js:to_number(OldVal),
                    erlang:put(-Id, {cell, sunbeam_js:add(OldNum, Delta)}),
                    OldNum
            end;
        _ ->
            cell_post_incr_tab(Tab, Id, Delta)
    end;
cell_post_incr({ts_cell, Ref}, Delta) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_integer(Delta) ->
    case persistent_term:get({sunbeam_ac, Ref}, undefined) of
        undefined ->
            cell_post_incr_global_ets(Ref, Delta);
        ARef ->
            atomic_cell_post_incr(Ref, ARef, Delta)
    end;
cell_post_incr({ts_cell, Ref}, Delta) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case persistent_term:get({sunbeam_ac, Ref}, undefined) of
        undefined ->
            Res = cell_post_incr_tab(sunbeam_heap, Ref, Delta),
            mark_global_cell_mutable(Ref),
            Res;
        ARef ->
            OldVal = atomics:get(ARef, 1),
            NewVal = sunbeam_js:add(OldVal, Delta),
            retire_atomic_cell(Ref, NewVal),
            OldVal
    end;
cell_post_incr({ts_cell, Ref}, Delta) ->
    cell_post_incr_tab(sunbeam_heap, Ref, Delta).

cell_post_incr_global_ets(Ref, Delta) ->
    try ets:update_counter(sunbeam_heap, Ref, {3, Delta}) of
        NewVal when NewVal >= -9007199254740991, NewVal =< 9007199254740991 ->
            maybe_promote_atomic_cell(Ref),
            mark_global_cell_mutable(Ref),
            NewVal - Delta;
        BigVal ->
            OldVal = BigVal - Delta,
            Safe = sunbeam_js:add(OldVal, Delta),
            ets:update_element(sunbeam_heap, Ref, [{3, Safe}, {4, retired}]),
            invalidate_ro_cell(Ref),
            sunbeam_js:to_number(OldVal)
    catch
        error:badarg ->
            case ets:lookup_element(sunbeam_heap, Ref, 3) of
                {atomic, ARef} ->
                    atomic_cell_post_incr(Ref, ARef, Delta);
                {ts_bigint, I} = OldVal ->
                    ets:update_element(sunbeam_heap, Ref, {3, {ts_bigint, I + Delta}}),
                    mark_global_cell_mutable(Ref),
                    OldVal;
                OldVal ->
                    OldNum = sunbeam_js:to_number(OldVal),
                    NewVal = sunbeam_js:add(OldNum, Delta),
                    ets:update_element(sunbeam_heap, Ref, {3, NewVal}),
                    mark_global_cell_mutable(Ref),
                    OldNum
            end
    end.

cell_post_incr_tab(Tab, Key, Delta) when is_integer(Delta) ->
    try ets:update_counter(real_arena_tab(Tab), Key, {3, Delta}) of
        NewVal when NewVal >= -9007199254740991, NewVal =< 9007199254740991 ->
            NewVal - Delta;
        BigVal ->
            OldVal = BigVal - Delta,
            Safe = sunbeam_js:add(OldVal, Delta),
            ets:update_element(real_arena_tab(Tab), Key, {3, Safe}),
            sunbeam_js:to_number(OldVal)
    catch
        error:badarg ->
            OldVal = ets:lookup_element(real_arena_tab(Tab), Key, 3),
            case OldVal of
                {ts_bigint, I} ->
                    ets:update_element(real_arena_tab(Tab), Key, {3, {ts_bigint, I + Delta}}),
                    OldVal;
                _ ->
                    OldNum = sunbeam_js:to_number(OldVal),
                    NewVal = sunbeam_js:add(OldNum, Delta),
                    ets:update_element(real_arena_tab(Tab), Key, {3, NewVal}),
                    OldNum
            end
    end;
cell_post_incr_tab(Tab, Key, Delta) ->
    case ets:lookup_element(real_arena_tab(Tab), Key, 3) of
        {atomic, ARef} ->
            OldVal = atomics:get(ARef, 1),
            NewVal = sunbeam_js:add(OldVal, Delta),
            retire_atomic_cell(Key, NewVal),
            OldVal;
        {ts_bigint, I} = OldVal ->
            ets:update_element(real_arena_tab(Tab), Key, {3, {ts_bigint, I + trunc(Delta)}}),
            OldVal;
        OldVal ->
            OldNum = sunbeam_js:to_number(OldVal),
            NewVal = sunbeam_js:add(OldNum, Delta),
            ets:update_element(real_arena_tab(Tab), Key, {3, NewVal}),
            OldNum
    end.

%% Atomic `cell += val` for safe integers with full JS `+` fallback (strings, floats, BigInt).
cell_add_assign({ts_cell, {lref, Tab, Id}}, Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            {cell, OldVal} = erlang:get(-Id),
            NewVal = if is_integer(OldVal), is_integer(Val), OldVal >= -4503599627370495, OldVal =< 4503599627370495,
                        Val >= -4503599627370495, Val =< 4503599627370495 ->
                            OldVal + Val;
                        true ->
                            sunbeam_js:add(OldVal, Val)
                     end,
            erlang:put(-Id, {cell, NewVal}),
            NewVal;
        _ ->
            maybe_escape_val(Val),
            cell_add_assign_tab(Tab, Id, Val)
    end;
cell_add_assign({ts_cell, Ref}, Val) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_integer(Val) ->
    case persistent_term:get({sunbeam_ac, Ref}, undefined) of
        undefined ->
            cell_add_assign_global_ets(Ref, Val);
        ARef ->
            atomic_cell_add_assign(Ref, ARef, Val)
    end;
cell_add_assign({ts_cell, Ref}, Val) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    maybe_escape_val(Val),
    case persistent_term:get({sunbeam_ac, Ref}, undefined) of
        undefined ->
            Res = cell_add_assign_tab(sunbeam_heap, Ref, Val),
            mark_global_cell_mutable(Ref),
            Res;
        ARef ->
            OldVal = atomics:get(ARef, 1),
            NewVal = sunbeam_js:add(OldVal, Val),
            retire_atomic_cell(Ref, NewVal),
            NewVal
    end;
cell_add_assign({ts_cell, Ref}, Val) ->
    maybe_escape_val(Val),
    cell_add_assign_tab(sunbeam_heap, Ref, Val).

cell_add_assign_global_ets(Ref, Val) ->
    try ets:update_counter(sunbeam_heap, Ref, {3, Val}) of
        NewVal when NewVal >= -9007199254740991, NewVal =< 9007199254740991 ->
            maybe_promote_atomic_cell(Ref),
            mark_global_cell_mutable(Ref),
            NewVal;
        BigVal ->
            Safe = sunbeam_js:add(BigVal - Val, Val),
            ets:update_element(sunbeam_heap, Ref, [{3, Safe}, {4, retired}]),
            invalidate_ro_cell(Ref),
            Safe
    catch
        error:badarg ->
            case ets:lookup_element(sunbeam_heap, Ref, 3) of
                {atomic, ARef} ->
                    atomic_cell_add_assign(Ref, ARef, Val);
                OldVal ->
                    NewVal = sunbeam_js:add(OldVal, Val),
                    ets:update_element(sunbeam_heap, Ref, {3, NewVal}),
                    mark_global_cell_mutable(Ref),
                    NewVal
            end
    end.

cell_add_assign_tab(Tab, Key, Val) when is_integer(Val) ->
    try ets:update_counter(real_arena_tab(Tab), Key, {3, Val}) of
        NewVal when NewVal >= -9007199254740991, NewVal =< 9007199254740991 ->
            NewVal;
        BigVal ->
            Safe = sunbeam_js:add(BigVal - Val, Val),
            ets:update_element(real_arena_tab(Tab), Key, {3, Safe}),
            Safe
    catch
        error:badarg ->
            OldVal = ets:lookup_element(real_arena_tab(Tab), Key, 3),
            NewVal = sunbeam_js:add(OldVal, Val),
            ets:update_element(real_arena_tab(Tab), Key, {3, NewVal}),
            NewVal
    end;
cell_add_assign_tab(Tab, Key, Val) ->
    case ets:lookup_element(real_arena_tab(Tab), Key, 3) of
        {atomic, ARef} ->
            OldVal = atomics:get(ARef, 1),
            NewVal = sunbeam_js:add(OldVal, Val),
            retire_atomic_cell(Key, NewVal),
            NewVal;
        OldVal ->
            NewVal = sunbeam_js:add(OldVal, Val),
            ets:update_element(real_arena_tab(Tab), Key, {3, NewVal}),
            NewVal
    end.

cell_incr_js({ts_bigint, I}, Delta) when is_integer(Delta) ->
    {ts_bigint, I + Delta};
cell_incr_js(OldVal, Delta) ->
    sunbeam_js:add(sunbeam_js:to_number(OldVal), Delta).

%% Execute a JS callback inside an isolated parallel BEAM process (e.g. HTTP/TCP
%% connection process), keeping the event loop alive while active and catching
%% all uncaught JS throws or Erlang crashes cleanly without crashing the server.
run_isolated(Fun) when is_function(Fun, 0) ->
    sunbeam_event_loop:enter_active_proc(),
    try
        Val = Fun(),
        {ok, Val}
    catch
        throw:{ts_throw, JsErr} ->
            {error, JsErr};
        Class:Reason:Stack ->
            {error, catch_error(Class, Reason, Stack)}
    after
        sunbeam_event_loop:leave_active_proc()
    end.

%% Like run_isolated/1, and also routes both sync throws and rejected Promises
%% (from `async (req, res) => ...` handlers) to OnErrorFun(JsErr).
run_isolated(Fun, OnErrorFun) when is_function(Fun, 0), is_function(OnErrorFun, 1) ->
    case run_isolated(Fun) of
        {ok, {ts_promise, _} = P} ->
            sunbeam_builtins:promise_attach_erl(P, fun
                (rejected, Reason) ->
                    try OnErrorFun(Reason) catch _:_ -> ok end;
                (fulfilled, _) ->
                    ok
            end),
            {ok, P};
        {ok, Val} ->
            {ok, Val};
        {error, JsErr} ->
            try OnErrorFun(JsErr) catch _:_ -> ok end,
            {error, JsErr}
    end.

drain_local_microtasks() ->
    sunbeam_event_loop:drain_microtasks().

%%====================================================================
%% Functions, Calls, Construction, Super
%%====================================================================

make_fn(BeamFun2, NameBin) ->
    make_fn(BeamFun2, NameBin, 0, regular).

make_fn(BeamFun2, NameBin, Arity) ->
    make_fn(BeamFun2, NameBin, Arity, regular).

make_fn(BeamFun2, NameBin, Arity, Kind) ->
    make_fn_internal({fun2, BeamFun2}, NameBin, Arity, Kind).

make_fn(BeamFun2, NameBin, Arity, Kind, _Meta) ->
    make_fn_internal({fun2, BeamFun2}, NameBin, Arity, Kind).

make_fn_mfa(Mod, Fun, Env, NameBin, Arity, Kind) ->
    make_fn_internal({mfa, Mod, Fun, Env}, NameBin, Arity, Kind).

make_fn_direct(DirectFun, TagAtom, NameBin, JsArity, Kind) ->
    make_fn_internal({TagAtom, DirectFun}, NameBin, JsArity, Kind).

make_native_fn(NativeFun, NameBin, Arity) ->
    make_fn_internal({native, NativeFun}, NameBin, Arity, method).

make_native_ctor(NativeCtorFun, NameBin, Arity) ->
    make_fn_internal({native_ctor, NativeCtorFun}, NameBin, Arity, regular).

make_fn_internal(CallSpec, NameBin, Arity, Kind) ->
    Name = if is_binary(NameBin) -> NameBin; true -> sunbeam_js:to_string(NameBin) end,
    case erlang:get(sunbeam_init_phase) of
        true ->
            maybe_escape_val(CallSpec),
            Ref = alloc_global_ref(),
            ets:insert(sunbeam_heap, {Ref, fn_lite, Kind, CallSpec, Name, Arity}),
            sunbeam_gc:barrier_write(Ref, CallSpec),
            {ts_fn, Ref};
        _ ->
            case erlang:get(sunbeam_arena_pdict) of
                undefined ->
                    Ref = alloc_global_ref(),
                    ets:insert(sunbeam_heap, {Ref, fn_lite, Kind, CallSpec, Name, Arity}),
                    sunbeam_gc:barrier_write(Ref, CallSpec),
                    {ts_fn, Ref};
                Tab ->
                    Id = erlang:get(sunbeam_arena_seq) + 1,
                    erlang:put(sunbeam_arena_seq, Id),
                    erlang:put(-Id, {fn_lite, Kind, CallSpec, Name, Arity}),
                    {ts_fn, {lref, Tab, Id}}
            end
    end.

call({ts_fast_fn, Tag, F, _, _}, ThisVal, ArgsList) when is_list(ArgsList) ->
    dispatch_fn_call(regular, {Tag, F}, ThisVal, ArgsList);
call({ts_fn, {lref, Tab, Id}}, ThisVal, ArgsList) when is_list(ArgsList) ->
    call_from_arena(Tab, Id, ThisVal, ArgsList);
call({ts_fn, Ref}, ThisVal, ArgsList) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_list(ArgsList) ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_fn_call(Kind, CallSpec, ThisVal, ArgsList);
        undefined ->
            call_from_ets(Ref, ThisVal, ArgsList)
    end;
call({ts_fn, Ref}, ThisVal, ArgsList) when is_list(ArgsList) ->
    call_from_ets(Ref, ThisVal, ArgsList);
call({ts_proxy, Ref}, ThisVal, ArgsList) when is_list(ArgsList) ->
    case heap_lookup(Ref) of
        [{_, #{revoked := true}}] ->
            throw_js(make_error(<<"TypeError">>, <<"Cannot perform 'apply' on a proxy that has been revoked">>));
        [{_, #{target := Target, handler := Handler}}] ->
            case sunbeam_js:get_prop(Handler, <<"apply">>) of
                undefined -> call(Target, ThisVal, ArgsList);
                null -> call(Target, ThisVal, ArgsList);
                Trap -> call(Trap, Handler, [Target, ThisVal, sunbeam_js:new_array(ArgsList)])
            end
    end;
call(Fun, ThisVal, ArgsList) when is_function(Fun, 2), is_list(ArgsList) ->
    Fun(ThisVal, ArgsList);
call(Fun, _ThisVal, ArgsList) when is_function(Fun), is_list(ArgsList) ->
    erlang:apply(Fun, ArgsList);
call(Other, _ThisVal, _ArgsList) ->
    TypeStr = sunbeam_js:typeof(Other),
    throw_js(make_error(<<"TypeError">>, <<TypeStr/binary, " is not a function">>)).

%% Zero-list arity-specialized call helpers (ABI.md §7 + Wave 14 direct + Wave 17 ts_fast_fn)
call0({ts_fast_fn, Tag, F, _, _}, ThisVal) ->
    dispatch_fn_call0(regular, {Tag, F}, ThisVal);
call0({ts_fn, {lref, Tab, Id}}, ThisVal) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_fn_call0(Kind, CallSpec, ThisVal);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, [], false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call0({ts_fn, Ref}, ThisVal) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} -> dispatch_fn_call0(Kind, CallSpec, ThisVal);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_fn_call0(Kind, CallSpec, ThisVal);
                {entry, Entry} -> invoke_entry(Entry, ThisVal, [], false);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call0({ts_fn, Ref}, ThisVal) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_fn_call0(Kind, CallSpec, ThisVal);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, [], false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call0(Fn, ThisVal) ->
    call(Fn, ThisVal, []).

call1({ts_fast_fn, Tag, F, _, _}, ThisVal, A1) ->
    dispatch_fn_call1(regular, {Tag, F}, ThisVal, A1);
call1({ts_fn, {lref, Tab, Id}}, ThisVal, A1) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_fn_call1(Kind, CallSpec, ThisVal, A1);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, [A1], false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call1({ts_fn, Ref}, ThisVal, A1) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} -> dispatch_fn_call1(Kind, CallSpec, ThisVal, A1);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_fn_call1(Kind, CallSpec, ThisVal, A1);
                {entry, Entry} -> invoke_entry(Entry, ThisVal, [A1], false);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call1({ts_fn, Ref}, ThisVal, A1) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_fn_call1(Kind, CallSpec, ThisVal, A1);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, [A1], false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call1(Fn, ThisVal, A1) ->
    call(Fn, ThisVal, [A1]).

call2({ts_fast_fn, Tag, F, _, _}, ThisVal, A1, A2) ->
    dispatch_fn_call2(regular, {Tag, F}, ThisVal, A1, A2);
call2({ts_fn, {lref, Tab, Id}}, ThisVal, A1, A2) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_fn_call2(Kind, CallSpec, ThisVal, A1, A2);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, [A1, A2], false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call2({ts_fn, Ref}, ThisVal, A1, A2) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} -> dispatch_fn_call2(Kind, CallSpec, ThisVal, A1, A2);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_fn_call2(Kind, CallSpec, ThisVal, A1, A2);
                {entry, Entry} -> invoke_entry(Entry, ThisVal, [A1, A2], false);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call2({ts_fn, Ref}, ThisVal, A1, A2) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_fn_call2(Kind, CallSpec, ThisVal, A1, A2);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, [A1, A2], false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call2(Fn, ThisVal, A1, A2) ->
    call(Fn, ThisVal, [A1, A2]).

call3({ts_fast_fn, Tag, F, _, _}, ThisVal, A1, A2, A3) ->
    dispatch_fn_call3(regular, {Tag, F}, ThisVal, A1, A2, A3);
call3({ts_fn, {lref, Tab, Id}}, ThisVal, A1, A2, A3) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_fn_call3(Kind, CallSpec, ThisVal, A1, A2, A3);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, [A1, A2, A3], false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call3({ts_fn, Ref}, ThisVal, A1, A2, A3) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} -> dispatch_fn_call3(Kind, CallSpec, ThisVal, A1, A2, A3);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_fn_call3(Kind, CallSpec, ThisVal, A1, A2, A3);
                {entry, Entry} -> invoke_entry(Entry, ThisVal, [A1, A2, A3], false);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call3({ts_fn, Ref}, ThisVal, A1, A2, A3) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_fn_call3(Kind, CallSpec, ThisVal, A1, A2, A3);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, [A1, A2, A3], false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call3(Fn, ThisVal, A1, A2, A3) ->
    call(Fn, ThisVal, [A1, A2, A3]).

resolve_arena_fn(Tab, Id) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {fn_lite, Kind, CallSpec, _, _} -> {ok, Kind, CallSpec};
                #{kind := Kind, call := CallSpec} -> {ok, Kind, CallSpec};
                Entry when is_map(Entry) -> {entry, Entry};
                _ -> error
            end;
        _ ->
            case ets:lookup(real_arena_tab(Tab), Id) of
                [{Id, fn_lite, Kind, CallSpec, _, _}] -> {ok, Kind, CallSpec};
                [{Id, #{kind := Kind, call := CallSpec}}] -> {ok, Kind, CallSpec};
                [{Id, Entry}] -> {entry, Entry};
                [] -> error
            end
    end.

resolve_ets_fn(Ref) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, fn_lite, Kind, CallSpec, _, _}] ->
            maybe_promote_hot_fn(Ref, Kind, CallSpec),
            {ok, Kind, CallSpec};
        [{Ref, #{kind := Kind, call := CallSpec}}] ->
            maybe_promote_hot_fn(Ref, Kind, CallSpec),
            {ok, Kind, CallSpec};
        [{Ref, Entry}] ->
            {entry, Entry};
        [] ->
            case ets:lookup(sunbeam_fn_call, Ref) of
                [{Ref, Kind, CallSpec}] ->
                    maybe_promote_hot_fn(Ref, Kind, CallSpec),
                    {ok, Kind, CallSpec};
                [] -> error
            end
    end.

call_from_arena(Tab, Id, ThisVal, ArgsList) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_fn_call(Kind, CallSpec, ThisVal, ArgsList);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, ArgsList, false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end.

call_from_ets(Ref, ThisVal, ArgsList) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_fn_call(Kind, CallSpec, ThisVal, ArgsList);
        {entry, Entry} -> invoke_entry(Entry, ThisVal, ArgsList, false);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end.

%% Auto-promote global module/route functions invoked during live requests into persistent_term
%% (immutable CallSpec -> never erased, zero global GC, zero ETS lookups on all subsequent reqs!).
maybe_promote_hot_fn(Ref, Kind, CallSpec) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case erlang:get(sunbeam_arena_active) of
        undefined -> ok;
        _ ->
            case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
                undefined -> ok;
                Atomics ->
                    case atomics:get(Atomics, 8) < 65536 of
                        true -> promote_fn_entry(Ref, Kind, CallSpec, Atomics);
                        false -> ok
                    end
            end
    end;
maybe_promote_hot_fn(_, _, _) ->
    ok.

dispatch_fn_call0(arrow, {direct0, F}, _This) -> F();
dispatch_fn_call0(arrow, {direct_this0, F}, This) -> F(This);
dispatch_fn_call0(arrow, {direct1, F}, _This) -> F(undefined);
dispatch_fn_call0(arrow, {direct2, F}, _This) -> F(undefined, undefined);
dispatch_fn_call0(arrow, {direct3, F}, _This) -> F(undefined, undefined, undefined);
dispatch_fn_call0(arrow, {direct_this1, F}, This) -> F(This, undefined);
dispatch_fn_call0(arrow, {direct_this2, F}, This) -> F(This, undefined, undefined);
dispatch_fn_call0(arrow, {direct_this3, F}, This) -> F(This, undefined, undefined, undefined);
dispatch_fn_call0(Kind, {Tag, _} = CS, This)
  when (Kind =:= regular orelse Kind =:= method),
       (Tag =:= direct0 orelse Tag =:= direct_this0 orelse Tag =:= direct1 orelse Tag =:= direct2 orelse
        Tag =:= direct3 orelse Tag =:= direct_this1 orelse Tag =:= direct_this2 orelse Tag =:= direct_this3) ->
    case get(sunbeam_new_target) of
        undefined -> invoke_direct0(CS, This);
        PrevNT ->
            erase(sunbeam_new_target),
            try invoke_direct0(CS, This)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call0(Kind, CallSpec, This) ->
    dispatch_fn_call(Kind, CallSpec, This, []).

dispatch_fn_call1(arrow, {direct1, F}, _This, A0) -> F(A0);
dispatch_fn_call1(arrow, {direct_this1, F}, This, A0) -> F(This, A0);
dispatch_fn_call1(arrow, {direct0, F}, _This, _A0) -> F();
dispatch_fn_call1(arrow, {direct2, F}, _This, A0) -> F(A0, undefined);
dispatch_fn_call1(arrow, {direct3, F}, _This, A0) -> F(A0, undefined, undefined);
dispatch_fn_call1(arrow, {direct_this0, F}, This, _A0) -> F(This);
dispatch_fn_call1(arrow, {direct_this2, F}, This, A0) -> F(This, A0, undefined);
dispatch_fn_call1(arrow, {direct_this3, F}, This, A0) -> F(This, A0, undefined, undefined);
dispatch_fn_call1(Kind, {Tag, _} = CS, This, A0)
  when (Kind =:= regular orelse Kind =:= method),
       (Tag =:= direct1 orelse Tag =:= direct_this1 orelse Tag =:= direct0 orelse Tag =:= direct2 orelse
        Tag =:= direct3 orelse Tag =:= direct_this0 orelse Tag =:= direct_this2 orelse Tag =:= direct_this3) ->
    case get(sunbeam_new_target) of
        undefined -> invoke_direct1(CS, This, A0);
        PrevNT ->
            erase(sunbeam_new_target),
            try invoke_direct1(CS, This, A0)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call1(Kind, CallSpec, This, A0) ->
    dispatch_fn_call(Kind, CallSpec, This, [A0]).

dispatch_fn_call2(arrow, {direct2, F}, _This, A0, A1) -> F(A0, A1);
dispatch_fn_call2(arrow, {direct_this2, F}, This, A0, A1) -> F(This, A0, A1);
dispatch_fn_call2(arrow, {direct0, F}, _This, _A0, _A1) -> F();
dispatch_fn_call2(arrow, {direct1, F}, _This, A0, _A1) -> F(A0);
dispatch_fn_call2(arrow, {direct3, F}, _This, A0, A1) -> F(A0, A1, undefined);
dispatch_fn_call2(arrow, {direct_this0, F}, This, _A0, _A1) -> F(This);
dispatch_fn_call2(arrow, {direct_this1, F}, This, A0, _A1) -> F(This, A0);
dispatch_fn_call2(arrow, {direct_this3, F}, This, A0, A1) -> F(This, A0, A1, undefined);
dispatch_fn_call2(Kind, {Tag, _} = CS, This, A0, A1)
  when (Kind =:= regular orelse Kind =:= method),
       (Tag =:= direct2 orelse Tag =:= direct_this2 orelse Tag =:= direct0 orelse Tag =:= direct1 orelse
        Tag =:= direct3 orelse Tag =:= direct_this0 orelse Tag =:= direct_this1 orelse Tag =:= direct_this3) ->
    case get(sunbeam_new_target) of
        undefined -> invoke_direct2(CS, This, A0, A1);
        PrevNT ->
            erase(sunbeam_new_target),
            try invoke_direct2(CS, This, A0, A1)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call2(Kind, CallSpec, This, A0, A1) ->
    dispatch_fn_call(Kind, CallSpec, This, [A0, A1]).

dispatch_fn_call3(arrow, {direct3, F}, _This, A0, A1, A2) -> F(A0, A1, A2);
dispatch_fn_call3(arrow, {direct_this3, F}, This, A0, A1, A2) -> F(This, A0, A1, A2);
dispatch_fn_call3(arrow, {direct0, F}, _This, _A0, _A1, _A2) -> F();
dispatch_fn_call3(arrow, {direct1, F}, _This, A0, _A1, _A2) -> F(A0);
dispatch_fn_call3(arrow, {direct2, F}, _This, A0, A1, _A2) -> F(A0, A1);
dispatch_fn_call3(arrow, {direct_this0, F}, This, _A0, _A1, _A2) -> F(This);
dispatch_fn_call3(arrow, {direct_this1, F}, This, A0, _A1, _A2) -> F(This, A0);
dispatch_fn_call3(arrow, {direct_this2, F}, This, A0, A1, _A2) -> F(This, A0, A1);
dispatch_fn_call3(Kind, {Tag, _} = CS, This, A0, A1, A2)
  when (Kind =:= regular orelse Kind =:= method),
       (Tag =:= direct3 orelse Tag =:= direct_this3 orelse Tag =:= direct0 orelse Tag =:= direct1 orelse
        Tag =:= direct2 orelse Tag =:= direct_this0 orelse Tag =:= direct_this1 orelse Tag =:= direct_this2) ->
    case get(sunbeam_new_target) of
        undefined -> invoke_direct3(CS, This, A0, A1, A2);
        PrevNT ->
            erase(sunbeam_new_target),
            try invoke_direct3(CS, This, A0, A1, A2)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call3(Kind, CallSpec, This, A0, A1, A2) ->
    dispatch_fn_call(Kind, CallSpec, This, [A0, A1, A2]).

invoke_direct0({direct0, F}, _This) -> F();
invoke_direct0({direct_this0, F}, This) -> F(This);
invoke_direct0({direct1, F}, _This) -> F(undefined);
invoke_direct0({direct2, F}, _This) -> F(undefined, undefined);
invoke_direct0({direct3, F}, _This) -> F(undefined, undefined, undefined);
invoke_direct0({direct_this1, F}, This) -> F(This, undefined);
invoke_direct0({direct_this2, F}, This) -> F(This, undefined, undefined);
invoke_direct0({direct_this3, F}, This) -> F(This, undefined, undefined, undefined).

invoke_direct1({direct1, F}, _This, A0) -> F(A0);
invoke_direct1({direct_this1, F}, This, A0) -> F(This, A0);
invoke_direct1({direct0, F}, _This, _A0) -> F();
invoke_direct1({direct2, F}, _This, A0) -> F(A0, undefined);
invoke_direct1({direct3, F}, _This, A0) -> F(A0, undefined, undefined);
invoke_direct1({direct_this0, F}, This, _A0) -> F(This);
invoke_direct1({direct_this2, F}, This, A0) -> F(This, A0, undefined);
invoke_direct1({direct_this3, F}, This, A0) -> F(This, A0, undefined, undefined).

invoke_direct2({direct2, F}, _This, A0, A1) -> F(A0, A1);
invoke_direct2({direct_this2, F}, This, A0, A1) -> F(This, A0, A1);
invoke_direct2({direct0, F}, _This, _A0, _A1) -> F();
invoke_direct2({direct1, F}, _This, A0, _A1) -> F(A0);
invoke_direct2({direct3, F}, _This, A0, A1) -> F(A0, A1, undefined);
invoke_direct2({direct_this0, F}, This, _A0, _A1) -> F(This);
invoke_direct2({direct_this1, F}, This, A0, _A1) -> F(This, A0);
invoke_direct2({direct_this3, F}, This, A0, A1) -> F(This, A0, A1, undefined).

invoke_direct3({direct3, F}, _This, A0, A1, A2) -> F(A0, A1, A2);
invoke_direct3({direct_this3, F}, This, A0, A1, A2) -> F(This, A0, A1, A2);
invoke_direct3({direct0, F}, _This, _A0, _A1, _A2) -> F();
invoke_direct3({direct1, F}, _This, A0, _A1, _A2) -> F(A0);
invoke_direct3({direct2, F}, _This, A0, A1, _A2) -> F(A0, A1);
invoke_direct3({direct_this0, F}, This, _A0, _A1, _A2) -> F(This);
invoke_direct3({direct_this1, F}, This, A0, _A1, _A2) -> F(This, A0);
invoke_direct3({direct_this2, F}, This, A0, A1, _A2) -> F(This, A0, A1).

invoke_direct_list({direct0, F}, _This, _Args) -> F();
invoke_direct_list({direct1, F}, _This, [A0 | _]) -> F(A0);
invoke_direct_list({direct1, F}, _This, []) -> F(undefined);
invoke_direct_list({direct2, F}, _This, [A0, A1 | _]) -> F(A0, A1);
invoke_direct_list({direct2, F}, _This, [A0]) -> F(A0, undefined);
invoke_direct_list({direct2, F}, _This, []) -> F(undefined, undefined);
invoke_direct_list({direct3, F}, _This, [A0, A1, A2 | _]) -> F(A0, A1, A2);
invoke_direct_list({direct3, F}, _This, [A0, A1]) -> F(A0, A1, undefined);
invoke_direct_list({direct3, F}, _This, [A0]) -> F(A0, undefined, undefined);
invoke_direct_list({direct3, F}, _This, []) -> F(undefined, undefined, undefined);
invoke_direct_list({direct_this0, F}, This, _Args) -> F(This);
invoke_direct_list({direct_this1, F}, This, [A0 | _]) -> F(This, A0);
invoke_direct_list({direct_this1, F}, This, []) -> F(This, undefined);
invoke_direct_list({direct_this2, F}, This, [A0, A1 | _]) -> F(This, A0, A1);
invoke_direct_list({direct_this2, F}, This, [A0]) -> F(This, A0, undefined);
invoke_direct_list({direct_this2, F}, This, []) -> F(This, undefined, undefined);
invoke_direct_list({direct_this3, F}, This, [A0, A1, A2 | _]) -> F(This, A0, A1, A2);
invoke_direct_list({direct_this3, F}, This, [A0, A1]) -> F(This, A0, A1, undefined);
invoke_direct_list({direct_this3, F}, This, [A0]) -> F(This, A0, undefined, undefined);
invoke_direct_list({direct_this3, F}, This, []) -> F(This, undefined, undefined, undefined).

dispatch_fn_call(arrow, {fun2, BeamFun2}, ThisVal, ArgsList) ->
    BeamFun2(ThisVal, ArgsList);
dispatch_fn_call(arrow, {mfa, Mod, Fun, Env}, ThisVal, ArgsList) ->
    Mod:Fun(ThisVal, ArgsList, Env);
dispatch_fn_call(arrow, {Tag, _} = CS, ThisVal, ArgsList)
  when Tag =:= direct0; Tag =:= direct1; Tag =:= direct2; Tag =:= direct3;
       Tag =:= direct_this0; Tag =:= direct_this1; Tag =:= direct_this2; Tag =:= direct_this3 ->
    invoke_direct_list(CS, ThisVal, ArgsList);
dispatch_fn_call(Kind, {Tag, _} = CS, ThisVal, ArgsList)
  when (Kind =:= regular orelse Kind =:= method),
       (Tag =:= direct0 orelse Tag =:= direct1 orelse Tag =:= direct2 orelse Tag =:= direct3 orelse
        Tag =:= direct_this0 orelse Tag =:= direct_this1 orelse Tag =:= direct_this2 orelse Tag =:= direct_this3) ->
    case get(sunbeam_new_target) of
        undefined -> invoke_direct_list(CS, ThisVal, ArgsList);
        PrevNT ->
            erase(sunbeam_new_target),
            try invoke_direct_list(CS, ThisVal, ArgsList)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call(method, {native, NativeFun}, ThisVal, ArgsList) ->
    case get(sunbeam_new_target) of
        undefined -> NativeFun(ThisVal, ArgsList);
        PrevNT ->
            erase(sunbeam_new_target),
            try NativeFun(ThisVal, ArgsList)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call(regular, {fun2, BeamFun2}, ThisVal, ArgsList) ->
    case get(sunbeam_new_target) of
        undefined -> BeamFun2(ThisVal, ArgsList);
        PrevNT ->
            erase(sunbeam_new_target),
            try BeamFun2(ThisVal, ArgsList)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call(method, {fun2, BeamFun2}, ThisVal, ArgsList) ->
    case get(sunbeam_new_target) of
        undefined -> BeamFun2(ThisVal, ArgsList);
        PrevNT ->
            erase(sunbeam_new_target),
            try BeamFun2(ThisVal, ArgsList)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call(regular, {mfa, Mod, Fun, Env}, ThisVal, ArgsList) ->
    case get(sunbeam_new_target) of
        undefined -> Mod:Fun(ThisVal, ArgsList, Env);
        PrevNT ->
            erase(sunbeam_new_target),
            try Mod:Fun(ThisVal, ArgsList, Env)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call(method, {mfa, Mod, Fun, Env}, ThisVal, ArgsList) ->
    case get(sunbeam_new_target) of
        undefined -> Mod:Fun(ThisVal, ArgsList, Env);
        PrevNT ->
            erase(sunbeam_new_target),
            try Mod:Fun(ThisVal, ArgsList, Env)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call(arrow, {native, NativeFun}, ThisVal, ArgsList) ->
    NativeFun(ThisVal, ArgsList);
dispatch_fn_call(regular, {native, NativeFun}, ThisVal, ArgsList) ->
    case get(sunbeam_new_target) of
        undefined -> NativeFun(ThisVal, ArgsList);
        PrevNT ->
            erase(sunbeam_new_target),
            try NativeFun(ThisVal, ArgsList)
            after put(sunbeam_new_target, PrevNT)
            end
    end;
dispatch_fn_call(Kind, CallSpec, ThisVal, ArgsList) ->
    invoke_entry(#{kind => Kind, call => CallSpec}, ThisVal, ArgsList, false).

invoke_entry(#{kind := class}, _ThisVal, _ArgsList, false) ->
    throw_js(make_error(<<"TypeError">>, <<"Class constructor cannot be invoked without 'new'">>));
invoke_entry(#{kind := async} = Entry, ThisVal, ArgsList, _IsCtor) ->
    async_spawn(fun() -> invoke_sync(Entry, ThisVal, ArgsList) end);
invoke_entry(#{kind := async_sync} = Entry, ThisVal, ArgsList, _IsCtor) ->
    run_async_sync(Entry, ThisVal, ArgsList);
invoke_entry(#{kind := generator} = Entry, ThisVal, ArgsList, _IsCtor) ->
    gen_create(fun() -> invoke_sync(Entry, ThisVal, ArgsList) end);
invoke_entry(#{kind := async_generator} = Entry, ThisVal, ArgsList, _IsCtor) ->
    async_gen_create(fun() -> invoke_sync(Entry, ThisVal, ArgsList) end);
invoke_entry(#{kind := arrow} = Entry, ThisVal, ArgsList, false) ->
    %% Arrow functions inherit lexical new.target
    invoke_sync(Entry, ThisVal, ArgsList);
invoke_entry(Entry, ThisVal, ArgsList, false) ->
    %% Fast path: skip erase/restore & try/after when not inside a constructor (99.9% of calls!)
    case get(sunbeam_new_target) of
        undefined ->
            invoke_sync(Entry, ThisVal, ArgsList);
        PrevNT ->
            erase(sunbeam_new_target),
            try
                invoke_sync(Entry, ThisVal, ArgsList)
            after
                put(sunbeam_new_target, PrevNT)
            end
    end;
invoke_entry(Entry, ThisVal, ArgsList, true) ->
    invoke_sync(Entry, ThisVal, ArgsList).

invoke_sync(#{call := {fun2, BeamFun2}}, ThisVal, ArgsList) ->
    BeamFun2(ThisVal, ArgsList);
invoke_sync(#{call := {mfa, Mod, Fun, Env}}, ThisVal, ArgsList) ->
    Mod:Fun(ThisVal, ArgsList, Env);
invoke_sync(#{call := {Tag, _} = CS}, ThisVal, ArgsList)
  when Tag =:= direct0; Tag =:= direct1; Tag =:= direct2; Tag =:= direct3;
       Tag =:= direct_this0; Tag =:= direct_this1; Tag =:= direct_this2; Tag =:= direct_this3 ->
    invoke_direct_list(CS, ThisVal, ArgsList);
invoke_sync(#{call := {native, NativeFun}}, ThisVal, ArgsList) ->
    NativeFun(ThisVal, ArgsList);
invoke_sync(#{call := {native_ctor, CtorFun}}, ThisVal, ArgsList) ->
    CtorFun(ThisVal, ArgsList);
invoke_sync(#{call := {bound, TargetFn, BoundThis, BoundArgs}}, _ThisVal, ArgsList) ->
    call(TargetFn, BoundThis, BoundArgs ++ ArgsList);
invoke_sync(#{call := {class, CtorFn, _SuperClass}}, ThisVal, ArgsList) ->
    case CtorFn of
        undefined -> ThisVal;
        {ts_fn, CRef} ->
            case heap_lookup(CRef) of
                [{_, fn_lite, _Kind, CallSpec, _, _}] ->
                    invoke_sync(#{call => CallSpec}, ThisVal, ArgsList);
                [{_, CEntry}] ->
                    invoke_sync(CEntry, ThisVal, ArgsList)
            end;
        _ ->
            call(CtorFn, ThisVal, ArgsList)
    end.

call_method({ts_obj, {lref, Tab, Id}} = Obj, Key, Args) when is_binary(Key), is_list(Args) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                #{props := Props, proto := Proto} ->
                    case maps:find(Key, Props) of
                        {ok, {v, FnVal}} -> call(FnVal, Obj, Args);
                        {ok, _Desc} -> call(sunbeam_js:get_prop(Obj, Key), Obj, Args);
                        error -> call_proto_method(Proto, Key, Obj, Args)
                    end;
                _ ->
                    call(undefined, Obj, Args)
            end;
        _ ->
            case ets:lookup(real_arena_tab(Tab), Id) of
                [{Id, #{props := Props, proto := Proto}}] ->
                    case maps:find(Key, Props) of
                        {ok, {v, FnVal}} -> call(FnVal, Obj, Args);
                        {ok, _Desc} -> call(sunbeam_js:get_prop(Obj, Key), Obj, Args);
                        error -> call_proto_method(Proto, Key, Obj, Args)
                    end;
                _ ->
                    call(undefined, Obj, Args)
            end
    end;
call_method({ts_obj, Ref} = Obj, Key, Args)
  when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_binary(Key), is_list(Args) ->
    case erlang:get(sunbeam_iso_g) of
        IsoG when is_pid(IsoG) ->
            case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                true ->
                    case ets:lookup_element(sunbeam_state, {iso_g, IsoG, Key}, 2, '$sunbeam_iso_miss') of
                        '$sunbeam_iso_miss' -> call_method_obj_preinit(Obj, Ref, Key, Args);
                        IsoFn -> call(IsoFn, Obj, Args)
                    end;
                false ->
                    call_method_obj_preinit(Obj, Ref, Key, Args)
            end;
        _ ->
            call_method_obj_preinit(Obj, Ref, Key, Args)
    end;
call_method({ts_obj, Ref} = Obj, Key, Args) when is_binary(Key), is_list(Args) ->
    call_method_obj_split_or_heap(Obj, Ref, Key, Args);
call_method({ts_fast_fn, Tag, F, _, _}, <<"call">>, Args) when is_list(Args) ->
    case Args of
        [] -> dispatch_fn_call0(regular, {Tag, F}, undefined);
        [ThisArg | Rest] -> dispatch_fn_call(regular, {Tag, F}, ThisArg, Rest)
    end;
call_method({ts_fast_fn, _, _, _, _} = FnObj, <<"apply">>, Args) when is_list(Args) ->
    apply_fn(FnObj, arg_at(Args, 0), arg_at(Args, 1));
call_method({ts_fast_fn, _, _, _, _} = FnObj, Key, Args) when is_binary(Key), is_list(Args) ->
    case persistent_term:get({sunbeam_pt, has_fast_fn_side}, false) of
        true -> call(sunbeam_js:get_prop(FnObj, Key), FnObj, Args);
        false -> call_proto_method(get_state({proto, function}, undefined), Key, FnObj, Args)
    end;
call_method({ts_fn, {lref, Tab, Id}} = FnObj, Key, Args) when is_binary(Key), is_list(Args) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {fn_lite, _, _, _, _} when Key =/= <<"length">>, Key =/= <<"name">>, Key =/= <<"prototype">> ->
                    call_proto_method(get_state({proto, function}, undefined), Key, FnObj, Args);
                _ ->
                    call(sunbeam_js:get_prop(FnObj, Key), FnObj, Args)
            end;
        _ ->
            case ets:lookup(real_arena_tab(Tab), Id) of
                [{Id, fn_lite, _, _, _, _}] when Key =/= <<"length">>, Key =/= <<"name">>, Key =/= <<"prototype">> ->
                    call_proto_method(get_state({proto, function}, undefined), Key, FnObj, Args);
                _ ->
                    call(sunbeam_js:get_prop(FnObj, Key), FnObj, Args)
            end
    end;
call_method({ts_fn, Ref} = FnObj, Key, Args)
  when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_binary(Key), is_list(Args) ->
    case const_or_pt_ro(Ref) of
        {fn_lite, _, _, _, _} when Key =/= <<"length">>, Key =/= <<"name">>, Key =/= <<"prototype">> ->
            call_proto_method(get_state({proto, function}, undefined), Key, FnObj, Args);
        {fn_lite, _, _, _, _} ->
            call(sunbeam_js:get_prop(FnObj, Key), FnObj, Args);
        {static, StaticMap, Entry} ->
            case maps:find(Key, StaticMap) of
                {ok, {fn, _, Kind, CallSpec}} ->
                    dispatch_fn_call(Kind, CallSpec, FnObj, Args);
                {ok, {v, Val}} ->
                    call(Val, FnObj, Args);
                error ->
                    case maps:find(Key, maps:get(props, Entry)) of
                        {ok, {v, FnVal}} -> call(FnVal, FnObj, Args);
                        {ok, _Desc} -> call(sunbeam_js:get_prop(FnObj, Key), FnObj, Args);
                        error -> call_proto_method(maps:get(proto, Entry, undefined), Key, FnObj, Args)
                    end
            end;
        {ro, #{props := Props, proto := Proto}} ->
            case maps:find(Key, Props) of
                {ok, {v, FnVal}} -> call(FnVal, FnObj, Args);
                {ok, _Desc} -> call(sunbeam_js:get_prop(FnObj, Key), FnObj, Args);
                error -> call_proto_method(Proto, Key, FnObj, Args)
            end;
        undefined ->
            call_method_fn_ets(FnObj, Ref, Key, Args)
    end;
call_method({ts_fn, Ref} = FnObj, Key, Args) when is_binary(Key), is_list(Args) ->
    call_method_fn_ets(FnObj, Ref, Key, Args);
call_method({ts_buf, Ref} = Buf, Key, Args) when is_binary(Key), is_list(Args) ->
    case heap_lookup(Ref) of
        [{_, #{props := Props, proto := Proto}}] when map_size(Props) =:= 0 ->
            call_proto_method(Proto, Key, Buf, Args);
        _ ->
            call(sunbeam_js:get_prop(Buf, Key), Buf, Args)
    end;
call_method({ts_arr, Ref} = Arr, <<C, _/binary>> = Key, Args) when (C < $0 orelse C > $9), is_list(Args) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined ->
                    call(sunbeam_js:get_prop(Arr, Key), Arr, Args);
                ChainMap ->
                    dispatch_chain_slot(ChainMap, Key, Arr, Args)
            end;
        _ ->
            call(sunbeam_js:get_prop(Arr, Key), Arr, Args)
    end;
call_method(Str, Key, Args) when is_binary(Str), is_binary(Key), is_list(Args) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined ->
            call(sunbeam_js:get_prop(Str, Key), Str, Args);
        ChainMap ->
            dispatch_chain_slot(ChainMap, Key, Str, Args)
    end;
call_method({ts_promise, Ref} = P, Key, Args) when is_binary(Key), is_list(Args) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{props := Props, proto := Proto}}] when map_size(Props) =:= 0 ->
            call_proto_method(Proto, Key, P, Args);
        _ ->
            call(sunbeam_js:get_prop(P, Key), P, Args)
    end;
call_method(ObjVal, KeyVal, ArgsList) ->
    FnVal = sunbeam_js:get_prop(ObjVal, KeyVal),
    call(FnVal, ObjVal, ArgsList).

call_method_obj_split_or_heap(Obj, Ref, Key, Args) ->
    case erlang:get(sunbeam_overlay) of
        undefined ->
            call_method_obj_split_or_heap_ets(Obj, Ref, Key, Args);
        M ->
            case maps:find(Ref, M) of
                {ok, #{Key := OVal}} -> call(OVal, Obj, Args);
                _ -> call_method_obj_split_or_heap_ets(Obj, Ref, Key, Args)
            end
    end.

call_method_obj_split_or_heap_ets(Obj, Ref, Key, Args) ->
    case ets:lookup_element(sunbeam_props, {Ref, Key}, 2, '$sunbeam_prop_miss') of
        '$sunbeam_prop_miss' ->
            case ets:lookup_element(sunbeam_props, {Ref, '$proto'}, 2, '$sunbeam_prop_miss') of
                '$sunbeam_prop_miss' ->
                    call_method_obj_from_heap(Obj, Ref, Key, Args);
                Proto ->
                    call_proto_method(Proto, Key, Obj, Args)
            end;
        '$sunbeam_desc' ->
            call_method_obj_from_heap(Obj, Ref, Key, Args);
        {'$sunbeam_val_desc', FnVal} ->
            call(FnVal, Obj, Args);
        FnVal ->
            call(FnVal, Obj, Args)
    end.

call_method_obj_from_heap(Obj, Ref, Key, Args) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{props := Props, proto := Proto} = Entry}] ->
            case Entry of
                #{split_props := true} -> ok;
                _ when Ref >= ?POST_INIT_REF_BASE -> sunbeam_js:promote_split_props_on_read(Ref, Entry);
                #{mutable := true} -> ok;
                #{ro_promoted := true} -> ok;
                _ -> promote_ro_obj(Ref, Entry)
            end,
            case maps:find(Key, Props) of
                {ok, {v, FnVal}} ->
                    call(FnVal, Obj, Args);
                {ok, _Desc} ->
                    call(sunbeam_js:get_prop(Obj, Key), Obj, Args);
                error ->
                    call_proto_method(Proto, Key, Obj, Args)
            end;
        _ ->
            call(undefined, Obj, Args)
    end.

%%====================================================================
%% Zero-List-Allocation Arity-Specialized Method Dispatch (call_method0..3)
%%====================================================================

call_method0({ts_arr, Ref} = Arr, <<"pop">>) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"pop">>, []);
                _ -> sunbeam_js:array_pop(Arr)
            end;
        _ -> call_method(Arr, <<"pop">>, [])
    end;
call_method0({ts_arr, Ref} = Arr, <<"join">>) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"join">>, []);
                _ -> sunbeam_builtins_proto:fast_arr_join(Arr, <<",">>)
            end;
        _ -> call_method(Arr, <<"join">>, [])
    end;
call_method0(Bin, <<"toLowerCase">>) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"toLowerCase">>, []);
        _ -> sunbeam_builtins_proto:fast_lowercase(Bin)
    end;
call_method0(Bin, <<"toUpperCase">>) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"toUpperCase">>, []);
        _ -> string:uppercase(Bin)
    end;
call_method0(Bin, <<"trim">>) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"trim">>, []);
        _ -> sunbeam_builtins_proto:fast_trim(Bin, both)
    end;
call_method0(Bin, <<"trimStart">>) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"trimStart">>, []);
        _ -> sunbeam_builtins_proto:fast_trim(Bin, leading)
    end;
call_method0(Bin, <<"trimEnd">>) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"trimEnd">>, []);
        _ -> sunbeam_builtins_proto:fast_trim(Bin, trailing)
    end;
call_method0({ts_buf, _} = Buf, Key) when is_binary(Key) ->
    case persistent_term:get({sunbeam_pt, buf_fast_dispatch}, false) of
        true ->
            case sunbeam_node_buffer:buf_call0(Buf, Key) of
                {ok, Res} -> Res;
                fallback -> call_method(Buf, Key, [])
            end;
        false ->
            call_method(Buf, Key, [])
    end;
call_method0({ts_obj, {lref, Tab, Id}} = Obj, Key) when is_binary(Key) ->
    case lookup_lref_method(Tab, Id, Key, Obj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call0(Kind, CallSpec, Obj);
        {val, FnVal} -> call0(FnVal, Obj)
    end;
call_method0({ts_obj, Ref} = Obj, Key) when is_binary(Key) ->
    case lookup_obj_method(Ref, Key, Obj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call0(Kind, CallSpec, Obj);
        {val, FnVal} -> call0(FnVal, Obj)
    end;
call_method0({ts_fn, {lref, Tab, Id}} = FnObj, Key) when is_binary(Key) ->
    case lookup_fn_lref_method(Tab, Id, Key, FnObj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call0(Kind, CallSpec, FnObj);
        {val, FnVal} -> call0(FnVal, FnObj)
    end;
call_method0({ts_fn, Ref} = FnObj, Key) when is_binary(Key) ->
    case lookup_fn_method(Ref, Key, FnObj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call0(Kind, CallSpec, FnObj);
        {val, FnVal} -> call0(FnVal, FnObj)
    end;
call_method0({ts_fast_fn, Tag, F, _, _}, <<"call">>) ->
    dispatch_fn_call0(regular, {Tag, F}, undefined);
call_method0({ts_fast_fn, _, _, _, _} = FnObj, Key) when is_binary(Key) ->
    case persistent_term:get({sunbeam_pt, has_fast_fn_side}, false) of
        true -> call0(sunbeam_js:get_prop(FnObj, Key), FnObj);
        false ->
            case lookup_proto_method(get_state({proto, function}, undefined), Key, FnObj) of
                {slot, Kind, CallSpec} -> dispatch_fn_call0(Kind, CallSpec, FnObj);
                {val, FnVal} -> call0(FnVal, FnObj)
            end
    end;
call_method0(Obj, Key) ->
    call_method(Obj, Key, []).

call_method1({ts_arr, Ref} = Arr, <<"push">>, V) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"push">>, [V]);
                _ -> sunbeam_js:array_push_len(Arr, V)
            end;
        _ -> call_method(Arr, <<"push">>, [V])
    end;
call_method1({ts_arr, Ref} = Arr, <<"join">>, Sep) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"join">>, [Sep]);
                _ -> sunbeam_builtins_proto:fast_arr_join(Arr, Sep)
            end;
        _ -> call_method(Arr, <<"join">>, [Sep])
    end;
call_method1({ts_arr, Ref} = Arr, <<"includes">>, Target) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"includes">>, [Target]);
                _ -> sunbeam_builtins_proto:fast_arr_includes(Arr, Target)
            end;
        _ -> call_method(Arr, <<"includes">>, [Target])
    end;
call_method1({ts_arr, Ref} = Arr, <<"indexOf">>, Target) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"indexOf">>, [Target]);
                _ -> sunbeam_builtins_proto:fast_arr_index_of(Arr, Target)
            end;
        _ -> call_method(Arr, <<"indexOf">>, [Target])
    end;
call_method1({ts_arr, Ref} = Arr, <<"slice">>, Start) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"slice">>, [Start]);
                _ -> sunbeam_builtins_proto:fast_arr_slice(Arr, Start, undefined)
            end;
        _ -> call_method(Arr, <<"slice">>, [Start])
    end;
call_method1(Bin, <<"charCodeAt">>, Idx) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"charCodeAt">>, [Idx]);
        _ -> sunbeam_builtins_proto:fast_char_code_at(Bin, Idx)
    end;
call_method1(Bin, <<"charAt">>, Idx) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"charAt">>, [Idx]);
        _ -> sunbeam_builtins_proto:fast_char_at(Bin, Idx)
    end;
call_method1(Bin, <<"slice">>, Start) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"slice">>, [Start]);
        _ -> sunbeam_builtins_proto:fast_str_slice(Bin, Start, undefined)
    end;
call_method1(Bin, <<"indexOf">>, Needle) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"indexOf">>, [Needle]);
        _ -> sunbeam_builtins_proto:fast_str_index_of(Bin, Needle, 0)
    end;
call_method1(Bin, <<"includes">>, Needle) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"includes">>, [Needle]);
        _ -> sunbeam_builtins_proto:fast_str_index_of(Bin, Needle, 0) =/= -1
    end;
call_method1(Bin, <<"startsWith">>, Needle) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"startsWith">>, [Needle]);
        _ -> sunbeam_builtins_proto:fast_str_starts_with(Bin, Needle)
    end;
call_method1(Bin, <<"endsWith">>, Needle) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"endsWith">>, [Needle]);
        _ -> sunbeam_builtins_proto:fast_str_ends_with(Bin, Needle)
    end;
call_method1(Bin, <<"split">>, Sep) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"split">>, [Sep]);
        _ -> sunbeam_builtins_proto:fast_str_split(Bin, Sep, unlimited)
    end;
call_method1({ts_set, Ref} = S, <<"has">>, Arg) ->
    case persistent_term:get({sunbeam_pt, set_proto}, undefined) of
        undefined -> call_method(S, <<"has">>, [Arg]);
        SetProto ->
            case sunbeam_js:get_heap_raw(Ref) of
                #{type := set, weak := false, props := Props, proto := SetProto, items := Items}
                  when map_size(Props) =:= 0 ->
                    sunbeam_builtins:fast_set_has_items(Items, Arg);
                _ ->
                    call_method(S, <<"has">>, [Arg])
            end
    end;
call_method1({ts_map, Ref} = M, <<"get">>, Arg) ->
    case persistent_term:get({sunbeam_pt, map_proto}, undefined) of
        undefined -> call_method(M, <<"get">>, [Arg]);
        MapProto ->
            case sunbeam_js:get_heap_raw(Ref) of
                #{type := map, weak := false, props := Props, proto := MapProto, items := Items}
                  when map_size(Props) =:= 0 ->
                    sunbeam_builtins:fast_map_get_items(Items, Arg);
                _ ->
                    call_method(M, <<"get">>, [Arg])
            end
    end;
call_method1({ts_map, Ref} = M, <<"has">>, Arg) ->
    case persistent_term:get({sunbeam_pt, map_proto}, undefined) of
        undefined -> call_method(M, <<"has">>, [Arg]);
        MapProto ->
            case sunbeam_js:get_heap_raw(Ref) of
                #{type := map, weak := false, props := Props, proto := MapProto, items := Items}
                  when map_size(Props) =:= 0 ->
                    sunbeam_builtins:fast_map_has_items(Items, Arg);
                _ ->
                    call_method(M, <<"has">>, [Arg])
            end
    end;
call_method1({ts_regexp, Ref} = Re, <<"exec">>, Arg) ->
    case persistent_term:get({sunbeam_pt, re_proto}, undefined) of
        undefined -> call_method(Re, <<"exec">>, [Arg]);
        ReProto ->
            case heap_lookup(Ref) of
                [{_, #{props := Props, proto := ReProto} = Entry}] when map_size(Props) =:= 0 ->
                    case Entry of
                        #{ro_promoted := true} -> ok;
                        #{mutable := true} -> ok;
                        _ when is_integer(Ref) -> promote_ro_obj(Ref, Entry);
                        _ -> ok
                    end,
                    Str = if is_binary(Arg) -> Arg; true -> sunbeam_js:to_string(Arg) end,
                    sunbeam_builtins:regexp_exec_entry(Ref, Entry, Str);
                _ ->
                    call_method(Re, <<"exec">>, [Arg])
            end
    end;
call_method1({ts_regexp, Ref} = Re, <<"test">>, Arg) ->
    case persistent_term:get({sunbeam_pt, re_proto}, undefined) of
        undefined -> call_method(Re, <<"test">>, [Arg]);
        ReProto ->
            case heap_lookup(Ref) of
                [{_, #{props := Props, proto := ReProto} = Entry}] when map_size(Props) =:= 0 ->
                    case Entry of
                        #{ro_promoted := true} -> ok;
                        #{mutable := true} -> ok;
                        _ when is_integer(Ref) -> promote_ro_obj(Ref, Entry);
                        _ -> ok
                    end,
                    Str = if is_binary(Arg) -> Arg; true -> sunbeam_js:to_string(Arg) end,
                    sunbeam_builtins:regexp_test_entry(Ref, Entry, Str);
                _ ->
                    call_method(Re, <<"test">>, [Arg])
            end
    end;
call_method1({ts_buf, _} = Buf, Key, A1) when is_binary(Key) ->
    case persistent_term:get({sunbeam_pt, buf_fast_dispatch}, false) of
        true ->
            case sunbeam_node_buffer:buf_call1(Buf, Key, A1) of
                {ok, Res} -> Res;
                fallback -> call_method(Buf, Key, [A1])
            end;
        false ->
            call_method(Buf, Key, [A1])
    end;
call_method1({ts_obj, {lref, Tab, Id}} = Obj, Key, A1) when is_binary(Key) ->
    case lookup_lref_method(Tab, Id, Key, Obj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call1(Kind, CallSpec, Obj, A1);
        {val, FnVal} -> call1(FnVal, Obj, A1)
    end;
call_method1({ts_obj, Ref} = Obj, Key, A1) when is_binary(Key) ->
    case lookup_obj_method(Ref, Key, Obj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call1(Kind, CallSpec, Obj, A1);
        {val, FnVal} -> call1(FnVal, Obj, A1)
    end;
call_method1({ts_fn, {lref, Tab, Id}} = FnObj, Key, A1) when is_binary(Key) ->
    case lookup_fn_lref_method(Tab, Id, Key, FnObj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call1(Kind, CallSpec, FnObj, A1);
        {val, FnVal} -> call1(FnVal, FnObj, A1)
    end;
call_method1({ts_fn, Ref} = FnObj, Key, A1) when is_binary(Key) ->
    case lookup_fn_method(Ref, Key, FnObj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call1(Kind, CallSpec, FnObj, A1);
        {val, FnVal} -> call1(FnVal, FnObj, A1)
    end;
call_method1({ts_fast_fn, Tag, F, _, _}, <<"call">>, ThisArg) ->
    dispatch_fn_call0(regular, {Tag, F}, ThisArg);
call_method1({ts_fast_fn, _, _, _, _} = FnObj, Key, A1) when is_binary(Key) ->
    case persistent_term:get({sunbeam_pt, has_fast_fn_side}, false) of
        true -> call1(sunbeam_js:get_prop(FnObj, Key), FnObj, A1);
        false ->
            case lookup_proto_method(get_state({proto, function}, undefined), Key, FnObj) of
                {slot, Kind, CallSpec} -> dispatch_fn_call1(Kind, CallSpec, FnObj, A1);
                {val, FnVal} -> call1(FnVal, FnObj, A1)
            end
    end;
call_method1(Obj, Key, A1) ->
    call_method(Obj, Key, [A1]).

call_method2({ts_arr, Ref} = Arr, <<"push">>, V1, V2) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"push">>, [V1, V2]);
                _ -> sunbeam_js:array_push_many(Arr, [V1, V2])
            end;
        _ -> call_method(Arr, <<"push">>, [V1, V2])
    end;
call_method2({ts_arr, Ref} = Arr, <<"slice">>, Start, End) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"slice">>, [Start, End]);
                _ -> sunbeam_builtins_proto:fast_arr_slice(Arr, Start, End)
            end;
        _ -> call_method(Arr, <<"slice">>, [Start, End])
    end;
call_method2(Bin, <<"slice">>, Start, End) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"slice">>, [Start, End]);
        _ -> sunbeam_builtins_proto:fast_str_slice(Bin, Start, End)
    end;
call_method2(Bin, <<"indexOf">>, Needle, From) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"indexOf">>, [Needle, From]);
        _ -> sunbeam_builtins_proto:fast_str_index_of(Bin, Needle, From)
    end;
call_method2(Bin, <<"split">>, Sep, Limit) when is_binary(Bin) ->
    case persistent_term:get({sunbeam_pt, str_proto_pc}, undefined) of
        undefined -> call_method(Bin, <<"split">>, [Sep, Limit]);
        _ -> sunbeam_builtins_proto:fast_str_split(Bin, Sep, Limit)
    end;
call_method2({ts_buf, _} = Buf, Key, A1, A2) when is_binary(Key) ->
    case persistent_term:get({sunbeam_pt, buf_fast_dispatch}, false) of
        true ->
            case sunbeam_node_buffer:buf_call2(Buf, Key, A1, A2) of
                {ok, Res} -> Res;
                fallback -> call_method(Buf, Key, [A1, A2])
            end;
        false ->
            call_method(Buf, Key, [A1, A2])
    end;
call_method2({ts_obj, {lref, Tab, Id}} = Obj, Key, A1, A2) when is_binary(Key) ->
    case lookup_lref_method(Tab, Id, Key, Obj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call2(Kind, CallSpec, Obj, A1, A2);
        {val, FnVal} -> call2(FnVal, Obj, A1, A2)
    end;
call_method2({ts_obj, Ref} = Obj, Key, A1, A2) when is_binary(Key) ->
    case lookup_obj_method(Ref, Key, Obj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call2(Kind, CallSpec, Obj, A1, A2);
        {val, FnVal} -> call2(FnVal, Obj, A1, A2)
    end;
call_method2({ts_fn, {lref, Tab, Id}} = FnObj, Key, A1, A2) when is_binary(Key) ->
    case lookup_fn_lref_method(Tab, Id, Key, FnObj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call2(Kind, CallSpec, FnObj, A1, A2);
        {val, FnVal} -> call2(FnVal, FnObj, A1, A2)
    end;
call_method2({ts_fn, Ref} = FnObj, Key, A1, A2) when is_binary(Key) ->
    case lookup_fn_method(Ref, Key, FnObj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call2(Kind, CallSpec, FnObj, A1, A2);
        {val, FnVal} -> call2(FnVal, FnObj, A1, A2)
    end;
call_method2({ts_fast_fn, Tag, F, _, _}, <<"call">>, ThisArg, A1) ->
    dispatch_fn_call1(regular, {Tag, F}, ThisArg, A1);
call_method2({ts_fast_fn, _, _, _, _} = FnObj, <<"apply">>, ThisArg, ArgsArg) ->
    apply_fn(FnObj, ThisArg, ArgsArg);
call_method2({ts_fast_fn, _, _, _, _} = FnObj, Key, A1, A2) when is_binary(Key) ->
    case persistent_term:get({sunbeam_pt, has_fast_fn_side}, false) of
        true -> call2(sunbeam_js:get_prop(FnObj, Key), FnObj, A1, A2);
        false ->
            case lookup_proto_method(get_state({proto, function}, undefined), Key, FnObj) of
                {slot, Kind, CallSpec} -> dispatch_fn_call2(Kind, CallSpec, FnObj, A1, A2);
                {val, FnVal} -> call2(FnVal, FnObj, A1, A2)
            end
    end;
call_method2(Obj, Key, A1, A2) ->
    call_method(Obj, Key, [A1, A2]).

call_method3({ts_arr, Ref} = Arr, <<"push">>, V1, V2, V3) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined -> call_method(Arr, <<"push">>, [V1, V2, V3]);
                _ -> sunbeam_js:array_push_many(Arr, [V1, V2, V3])
            end;
        _ -> call_method(Arr, <<"push">>, [V1, V2, V3])
    end;
call_method3({ts_buf, _} = Buf, Key, A1, A2, A3) when is_binary(Key) ->
    case persistent_term:get({sunbeam_pt, buf_fast_dispatch}, false) of
        true ->
            case sunbeam_node_buffer:buf_call3(Buf, Key, A1, A2, A3) of
                {ok, Res} -> Res;
                fallback -> call_method(Buf, Key, [A1, A2, A3])
            end;
        false ->
            call_method(Buf, Key, [A1, A2, A3])
    end;
call_method3({ts_obj, {lref, Tab, Id}} = Obj, Key, A1, A2, A3) when is_binary(Key) ->
    case lookup_lref_method(Tab, Id, Key, Obj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call3(Kind, CallSpec, Obj, A1, A2, A3);
        {val, FnVal} -> call3(FnVal, Obj, A1, A2, A3)
    end;
call_method3({ts_obj, Ref} = Obj, Key, A1, A2, A3) when is_binary(Key) ->
    case lookup_obj_method(Ref, Key, Obj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call3(Kind, CallSpec, Obj, A1, A2, A3);
        {val, FnVal} -> call3(FnVal, Obj, A1, A2, A3)
    end;
call_method3({ts_fn, {lref, Tab, Id}} = FnObj, Key, A1, A2, A3) when is_binary(Key) ->
    case lookup_fn_lref_method(Tab, Id, Key, FnObj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call3(Kind, CallSpec, FnObj, A1, A2, A3);
        {val, FnVal} -> call3(FnVal, FnObj, A1, A2, A3)
    end;
call_method3({ts_fn, Ref} = FnObj, Key, A1, A2, A3) when is_binary(Key) ->
    case lookup_fn_method(Ref, Key, FnObj) of
        {slot, Kind, CallSpec} -> dispatch_fn_call3(Kind, CallSpec, FnObj, A1, A2, A3);
        {val, FnVal} -> call3(FnVal, FnObj, A1, A2, A3)
    end;
call_method3({ts_fast_fn, Tag, F, _, _}, <<"call">>, ThisArg, A1, A2) ->
    dispatch_fn_call2(regular, {Tag, F}, ThisArg, A1, A2);
call_method3({ts_fast_fn, _, _, _, _} = FnObj, Key, A1, A2, A3) when is_binary(Key) ->
    case persistent_term:get({sunbeam_pt, has_fast_fn_side}, false) of
        true -> call3(sunbeam_js:get_prop(FnObj, Key), FnObj, A1, A2, A3);
        false ->
            case lookup_proto_method(get_state({proto, function}, undefined), Key, FnObj) of
                {slot, Kind, CallSpec} -> dispatch_fn_call3(Kind, CallSpec, FnObj, A1, A2, A3);
                {val, FnVal} -> call3(FnVal, FnObj, A1, A2, A3)
            end
    end;
call_method3(Obj, Key, A1, A2, A3) ->
    call_method(Obj, Key, [A1, A2, A3]).

lookup_lref_method(Tab, Id, Key, Obj) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                #{props := Props, proto := Proto} ->
                    case maps:find(Key, Props) of
                        {ok, {v, FnVal}} -> {val, FnVal};
                        {ok, _Desc} -> {val, sunbeam_js:get_prop(Obj, Key)};
                        error -> lookup_proto_method(Proto, Key, Obj)
                    end;
                _ ->
                    {val, undefined}
            end;
        _ ->
            case ets:lookup(real_arena_tab(Tab), Id) of
                [{Id, #{props := Props, proto := Proto}}] ->
                    case maps:find(Key, Props) of
                        {ok, {v, FnVal}} -> {val, FnVal};
                        {ok, _Desc} -> {val, sunbeam_js:get_prop(Obj, Key)};
                        error -> lookup_proto_method(Proto, Key, Obj)
                    end;
                _ ->
                    {val, undefined}
            end
    end.

lookup_obj_method(Ref, Key, Obj) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case erlang:get(sunbeam_iso_g) of
        IsoG when is_pid(IsoG) ->
            case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                true ->
                    case ets:lookup_element(sunbeam_state, {iso_g, IsoG, Key}, 2, '$sunbeam_iso_miss') of
                        '$sunbeam_iso_miss' -> lookup_obj_method_preinit(Ref, Key, Obj);
                        IsoFn -> {val, IsoFn}
                    end;
                false ->
                    lookup_obj_method_preinit(Ref, Key, Obj)
            end;
        _ ->
            lookup_obj_method_preinit(Ref, Key, Obj)
    end;
lookup_obj_method(Ref, Key, Obj) ->
    lookup_obj_method_split_or_heap(Ref, Key, Obj).

lookup_obj_method_preinit(Ref, Key, Obj) ->
    case erlang:get(sunbeam_overlay) of
        undefined ->
            lookup_obj_method_preinit_ro(Ref, Key, Obj);
        M ->
            case maps:find(Ref, M) of
                {ok, #{Key := OVal}} -> {val, OVal};
                _ -> lookup_obj_method_preinit_ro(Ref, Key, Obj)
            end
    end.

lookup_obj_method_preinit_ro(Ref, Key, Obj) ->
    case const_or_pt_ro(Ref) of
        {static, StaticMap, Entry} ->
            case maps:find(Key, StaticMap) of
                {ok, {fn, _, Kind, CallSpec}} -> {slot, Kind, CallSpec};
                {ok, {v, Val}} -> {val, Val};
                error ->
                    case maps:find(Key, maps:get(props, Entry)) of
                        {ok, {v, FnVal}} -> {val, FnVal};
                        {ok, _Desc} -> {val, sunbeam_js:get_prop(Obj, Key)};
                        error -> lookup_proto_method(maps:get(proto, Entry, undefined), Key, Obj)
                    end
            end;
        {ro, #{props := Props, proto := Proto}} ->
            case maps:find(Key, Props) of
                {ok, {v, FnVal}} -> {val, FnVal};
                {ok, _Desc} -> {val, sunbeam_js:get_prop(Obj, Key)};
                error -> lookup_proto_method(Proto, Key, Obj)
            end;
        undefined ->
            lookup_obj_method_split_or_heap_ets(Ref, Key, Obj)
    end.

call_method_obj_preinit(Obj, Ref, Key, Args) ->
    case erlang:get(sunbeam_overlay) of
        undefined ->
            call_method_obj_preinit_ro(Obj, Ref, Key, Args);
        M ->
            case maps:find(Ref, M) of
                {ok, #{Key := OVal}} -> call(OVal, Obj, Args);
                _ -> call_method_obj_preinit_ro(Obj, Ref, Key, Args)
            end
    end.

call_method_obj_preinit_ro(Obj, Ref, Key, Args) ->
    case const_or_pt_ro(Ref) of
        {static, StaticMap, Entry} ->
            case maps:find(Key, StaticMap) of
                {ok, {fn, _, Kind, CallSpec}} ->
                    dispatch_fn_call(Kind, CallSpec, Obj, Args);
                {ok, {v, Val}} ->
                    call(Val, Obj, Args);
                error ->
                    case maps:find(Key, maps:get(props, Entry)) of
                        {ok, {v, FnVal}} -> call(FnVal, Obj, Args);
                        {ok, _Desc} -> call(sunbeam_js:get_prop(Obj, Key), Obj, Args);
                        error -> call_proto_method(maps:get(proto, Entry, undefined), Key, Obj, Args)
                    end
            end;
        {ro, #{props := Props, proto := Proto}} ->
            case maps:find(Key, Props) of
                {ok, {v, FnVal}} -> call(FnVal, Obj, Args);
                {ok, _Desc} -> call(sunbeam_js:get_prop(Obj, Key), Obj, Args);
                error -> call_proto_method(Proto, Key, Obj, Args)
            end;
        undefined ->
            call_method_obj_split_or_heap_ets(Obj, Ref, Key, Args)
    end.

call_method_fn_ets(FnObj, Ref, Key, Args) ->
    case ets:lookup_element(sunbeam_props, {Ref, Key}, 2, '$sunbeam_prop_miss') of
        '$sunbeam_prop_miss' ->
            case ets:lookup_element(sunbeam_props, {Ref, '$proto'}, 2, '$sunbeam_prop_miss') of
                '$sunbeam_prop_miss' ->
                    call_method_fn_from_heap(FnObj, Ref, Key, Args);
                Proto when Key =/= <<"prototype">> ->
                    call_proto_method(Proto, Key, FnObj, Args);
                _ ->
                    call_method_fn_from_heap(FnObj, Ref, Key, Args)
            end;
        '$sunbeam_desc' ->
            call_method_fn_from_heap(FnObj, Ref, Key, Args);
        {'$sunbeam_val_desc', FnVal} ->
            call(FnVal, FnObj, Args);
        FnVal ->
            call(FnVal, FnObj, Args)
    end.

call_method_fn_from_heap(FnObj, Ref, Key, Args) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, fn_lite, K, CS, N, A}] when Key =/= <<"length">>, Key =/= <<"name">>, Key =/= <<"prototype">> ->
            if Ref < ?POST_INIT_REF_BASE -> promote_ro_fn_lite(Ref, K, CS, N, A); true -> ok end,
            call_proto_method(get_state({proto, function}, undefined), Key, FnObj, Args);
        [{Ref, #{props := Props, proto := Proto} = Entry}] ->
            case Entry of
                #{split_props := true} -> ok;
                #{mutable := true} -> sunbeam_js:promote_split_props_on_read(Ref, Entry);
                #{ro_promoted := true} -> ok;
                _ when Ref < ?POST_INIT_REF_BASE -> promote_ro_obj(Ref, Entry);
                _ -> sunbeam_js:promote_split_props_on_read(Ref, Entry)
            end,
            case maps:find(Key, Props) of
                {ok, {v, FnVal}} -> call(FnVal, FnObj, Args);
                {ok, _Desc} -> call(sunbeam_js:get_prop(FnObj, Key), FnObj, Args);
                error -> call_proto_method(Proto, Key, FnObj, Args)
            end;
        _ ->
            call(sunbeam_js:get_prop(FnObj, Key), FnObj, Args)
    end.

lookup_obj_method_split_or_heap(Ref, Key, Obj) ->
    case erlang:get(sunbeam_overlay) of
        undefined ->
            lookup_obj_method_split_or_heap_ets(Ref, Key, Obj);
        M ->
            case maps:find(Ref, M) of
                {ok, #{Key := OVal}} -> {val, OVal};
                _ -> lookup_obj_method_split_or_heap_ets(Ref, Key, Obj)
            end
    end.

lookup_obj_method_split_or_heap_ets(Ref, Key, Obj) ->
    case ets:lookup_element(sunbeam_props, {Ref, Key}, 2, '$sunbeam_prop_miss') of
        '$sunbeam_prop_miss' ->
            case ets:lookup_element(sunbeam_props, {Ref, '$proto'}, 2, '$sunbeam_prop_miss') of
                '$sunbeam_prop_miss' ->
                    lookup_obj_method_from_heap(Ref, Key, Obj);
                Proto ->
                    lookup_proto_method(Proto, Key, Obj)
            end;
        '$sunbeam_desc' ->
            lookup_obj_method_from_heap(Ref, Key, Obj);
        {'$sunbeam_val_desc', FnVal} ->
            {val, FnVal};
        FnVal ->
            {val, FnVal}
    end.

lookup_obj_method_from_heap(Ref, Key, Obj) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{props := Props, proto := Proto} = Entry}] ->
            case Entry of
                #{split_props := true} -> ok;
                _ when Ref >= ?POST_INIT_REF_BASE -> sunbeam_js:promote_split_props_on_read(Ref, Entry);
                #{mutable := true} -> ok;
                #{ro_promoted := true} -> ok;
                _ -> promote_ro_obj(Ref, Entry)
            end,
            case maps:find(Key, Props) of
                {ok, {v, FnVal}} -> {val, FnVal};
                {ok, _Desc} -> {val, sunbeam_js:get_prop(Obj, Key)};
                error -> lookup_proto_method(Proto, Key, Obj)
            end;
        _ ->
            {val, undefined}
    end.

lookup_fn_lref_method(Tab, Id, Key, FnObj) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {fn_lite, _, _, _, _} when Key =/= <<"length">>, Key =/= <<"name">>, Key =/= <<"prototype">> ->
                    lookup_proto_method(get_state({proto, function}, undefined), Key, FnObj);
                _ ->
                    {val, sunbeam_js:get_prop(FnObj, Key)}
            end;
        _ ->
            case ets:lookup(real_arena_tab(Tab), Id) of
                [{Id, fn_lite, _, _, _, _}] when Key =/= <<"length">>, Key =/= <<"name">>, Key =/= <<"prototype">> ->
                    lookup_proto_method(get_state({proto, function}, undefined), Key, FnObj);
                _ ->
                    {val, sunbeam_js:get_prop(FnObj, Key)}
            end
    end.

lookup_fn_method(Ref, Key, FnObj) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_ro(Ref) of
        {fn_lite, _, _, _, _} when Key =/= <<"length">>, Key =/= <<"name">>, Key =/= <<"prototype">> ->
            lookup_proto_method(get_state({proto, function}, undefined), Key, FnObj);
        {fn_lite, _, _, _, _} ->
            {val, sunbeam_js:get_prop(FnObj, Key)};
        {static, StaticMap, Entry} ->
            case maps:find(Key, StaticMap) of
                {ok, {fn, _, Kind, CallSpec}} -> {slot, Kind, CallSpec};
                {ok, {v, Val}} -> {val, Val};
                error ->
                    case maps:find(Key, maps:get(props, Entry)) of
                        {ok, {v, FnVal}} -> {val, FnVal};
                        {ok, _Desc} -> {val, sunbeam_js:get_prop(FnObj, Key)};
                        error -> lookup_proto_method(maps:get(proto, Entry, undefined), Key, FnObj)
                    end
            end;
        {ro, #{props := Props, proto := Proto}} ->
            case maps:find(Key, Props) of
                {ok, {v, FnVal}} -> {val, FnVal};
                {ok, _Desc} -> {val, sunbeam_js:get_prop(FnObj, Key)};
                error -> lookup_proto_method(Proto, Key, FnObj)
            end;
        undefined ->
            lookup_fn_method_ets(Ref, Key, FnObj)
    end;
lookup_fn_method(Ref, Key, FnObj) ->
    lookup_fn_method_ets(Ref, Key, FnObj).

lookup_fn_method_ets(Ref, Key, FnObj) ->
    case ets:lookup_element(sunbeam_props, {Ref, Key}, 2, '$sunbeam_prop_miss') of
        '$sunbeam_prop_miss' ->
            case ets:lookup_element(sunbeam_props, {Ref, '$proto'}, 2, '$sunbeam_prop_miss') of
                '$sunbeam_prop_miss' ->
                    lookup_fn_method_from_heap(Ref, Key, FnObj);
                Proto when Key =/= <<"prototype">> ->
                    lookup_proto_method(Proto, Key, FnObj);
                _ ->
                    lookup_fn_method_from_heap(Ref, Key, FnObj)
            end;
        '$sunbeam_desc' ->
            lookup_fn_method_from_heap(Ref, Key, FnObj);
        {'$sunbeam_val_desc', FnVal} ->
            {val, FnVal};
        FnVal ->
            {val, FnVal}
    end.

lookup_fn_method_from_heap(Ref, Key, FnObj) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, fn_lite, K, CS, N, A}] when Key =/= <<"length">>, Key =/= <<"name">>, Key =/= <<"prototype">> ->
            if Ref < ?POST_INIT_REF_BASE -> promote_ro_fn_lite(Ref, K, CS, N, A); true -> ok end,
            lookup_proto_method(get_state({proto, function}, undefined), Key, FnObj);
        [{Ref, #{props := Props, proto := Proto} = Entry}] ->
            case Entry of
                #{split_props := true} -> ok;
                #{mutable := true} -> sunbeam_js:promote_split_props_on_read(Ref, Entry);
                #{ro_promoted := true} -> ok;
                _ when Ref < ?POST_INIT_REF_BASE -> promote_ro_obj(Ref, Entry);
                _ -> sunbeam_js:promote_split_props_on_read(Ref, Entry)
            end,
            case maps:find(Key, Props) of
                {ok, {v, FnVal}} -> {val, FnVal};
                {ok, _Desc} -> {val, sunbeam_js:get_prop(FnObj, Key)};
                error -> lookup_proto_method(Proto, Key, FnObj)
            end;
        _ ->
            {val, sunbeam_js:get_prop(FnObj, Key)}
    end.

lookup_proto_method({PTag, PRef} = Proto, Key, Recv)
  when (PTag =:= ts_obj orelse PTag =:= ts_fn), is_integer(PRef), PRef < ?POST_INIT_REF_BASE ->
    case const_or_pt_pc(PRef) of
        undefined ->
            _ = promote_proto(Proto),
            case persistent_term:get({sunbeam_pc, PRef}, undefined) of
                undefined -> lookup_proto_method_cache(PRef, Proto, Key, Recv);
                ChainMap -> lookup_chain_slot(ChainMap, Key, Recv)
            end;
        ChainMap ->
            lookup_chain_slot(ChainMap, Key, Recv)
    end;
lookup_proto_method({PTag, PRef} = Proto, Key, Recv)
  when (PTag =:= ts_obj orelse PTag =:= ts_fn), is_integer(PRef) ->
    lookup_proto_method_cache(PRef, Proto, Key, Recv);
lookup_proto_method(_Proto, Key, Recv) ->
    {val, sunbeam_js:get_prop(Recv, Key)}.

lookup_proto_method_cache(PRef, Proto, Key, Recv) ->
    case sunbeam_js:lookup_proto_slot(PRef, Proto, Key) of
        {fn, _, Kind, CallSpec} -> {slot, Kind, CallSpec};
        {ro_fn, _, Kind, CallSpec} -> {slot, Kind, CallSpec};
        {v, Val} -> {val, Val};
        {ro_v, Val} -> {val, Val};
        {acc, undefined, _} -> {val, undefined};
        {acc, Getter, _} -> {val, call0(Getter, Recv)};
        miss -> {val, undefined};
        uncacheable -> {val, sunbeam_js:get_prop_with_receiver(Proto, Key, Recv)}
    end.

lookup_chain_slot(ChainMap, Key, Recv) ->
    case maps:find(Key, ChainMap) of
        {ok, {fn, _, Kind, CallSpec}} -> {slot, Kind, CallSpec};
        {ok, {ro_fn, _, Kind, CallSpec}} -> {slot, Kind, CallSpec};
        {ok, {v, Val}} -> {val, Val};
        {ok, {ro_v, Val}} -> {val, Val};
        {ok, {get, undefined}} -> {val, undefined};
        {ok, {get, Getter}} -> {val, call0(Getter, Recv)};
        {ok, {acc, undefined, _}} -> {val, undefined};
        {ok, {acc, Getter, _}} -> {val, call0(Getter, Recv)};
        error -> {val, undefined}
    end.

call_proto_method({PTag, PRef} = Proto, Key, Recv, Args)
  when (PTag =:= ts_obj orelse PTag =:= ts_fn), is_integer(PRef), PRef < ?POST_INIT_REF_BASE ->
    case const_or_pt_pc(PRef) of
        undefined ->
            _ = promote_proto(Proto),
            case persistent_term:get({sunbeam_pc, PRef}, undefined) of
                undefined -> call_proto_method_cache(PRef, Proto, Key, Recv, Args);
                ChainMap -> dispatch_chain_slot(ChainMap, Key, Recv, Args)
            end;
        ChainMap ->
            dispatch_chain_slot(ChainMap, Key, Recv, Args)
    end;
call_proto_method({PTag, PRef} = Proto, Key, Recv, Args)
  when (PTag =:= ts_obj orelse PTag =:= ts_fn), is_integer(PRef) ->
    call_proto_method_cache(PRef, Proto, Key, Recv, Args);
call_proto_method(_Proto, Key, Recv, Args) ->
    call(sunbeam_js:get_prop(Recv, Key), Recv, Args).

call_proto_method_cache(PRef, Proto, Key, Recv, Args) ->
    case sunbeam_js:lookup_proto_slot(PRef, Proto, Key) of
        {fn, _, Kind, CallSpec} -> dispatch_fn_call(Kind, CallSpec, Recv, Args);
        {ro_fn, _, Kind, CallSpec} -> dispatch_fn_call(Kind, CallSpec, Recv, Args);
        {v, Val} -> call(Val, Recv, Args);
        {ro_v, Val} -> call(Val, Recv, Args);
        {acc, undefined, _} -> call(undefined, Recv, Args);
        {acc, Getter, _} -> call(call0(Getter, Recv), Recv, Args);
        miss -> call(undefined, Recv, Args);
        uncacheable -> call(sunbeam_js:get_prop_with_receiver(Proto, Key, Recv), Recv, Args)
    end.

dispatch_chain_slot(ChainMap, Key, Recv, Args) ->
    case maps:find(Key, ChainMap) of
        {ok, {fn, _, Kind, CallSpec}} -> dispatch_fn_call(Kind, CallSpec, Recv, Args);
        {ok, {ro_fn, _, Kind, CallSpec}} -> dispatch_fn_call(Kind, CallSpec, Recv, Args);
        {ok, {v, Val}} -> call(Val, Recv, Args);
        {ok, {ro_v, Val}} -> call(Val, Recv, Args);
        {ok, {get, undefined}} -> call(undefined, Recv, Args);
        {ok, {get, Getter}} -> call(call0(Getter, Recv), Recv, Args);
        {ok, {acc, undefined, _}} -> call(undefined, Recv, Args);
        {ok, {acc, Getter, _}} -> call(call0(Getter, Recv), Recv, Args);
        error -> call(undefined, Recv, Args)
    end.

is_constructor({ts_proxy, Ref}) ->
    case heap_lookup(Ref) of
        [{_, #{revoked := false, target := Target}}] -> is_constructor(Target);
        _ -> false
    end;
is_constructor({ts_fn, Ref}) ->
    case heap_lookup(Ref) of
        [{_, fn_lite, Kind, _, _, _}] when Kind =:= arrow; Kind =:= method; Kind =:= async; Kind =:= async_sync; Kind =:= generator; Kind =:= async_generator ->
            false;
        [{_, fn_lite, _, {bound, TargetFn, _, _}, _, _}] ->
            is_constructor(TargetFn);
        [{_, fn_lite, _, _, _, _}] ->
            true;
        [{_, #{kind := Kind}}] when Kind =:= arrow; Kind =:= method; Kind =:= async; Kind =:= async_sync; Kind =:= generator; Kind =:= async_generator ->
            false;
        [{_, #{call := {bound, TargetFn, _, _}}}] ->
            is_constructor(TargetFn);
        [{_, _}] ->
            true;
        [] ->
            false
    end;
is_constructor(_) ->
    false.

construct(CtorVal, ArgsList) ->
    construct(CtorVal, ArgsList, CtorVal).

construct({ts_proxy, Ref}, ArgsList, NewTarget) when is_list(ArgsList) ->
    case heap_lookup(Ref) of
        [{_, #{revoked := true}}] ->
            throw_js(make_error(<<"TypeError">>, <<"Cannot perform 'construct' on a proxy that has been revoked">>));
        [{_, #{target := Target, handler := Handler}}] ->
            case sunbeam_js:get_prop(Handler, <<"construct">>) of
                undefined -> construct(Target, ArgsList, NewTarget);
                null -> construct(Target, ArgsList, NewTarget);
                Trap -> call(Trap, Handler, [Target, sunbeam_js:new_array(ArgsList), NewTarget])
            end
    end;
construct({ts_fn, Ref} = CtorVal, ArgsList, NewTarget) when is_list(ArgsList) ->
    case is_constructor(NewTarget) of
        false ->
            throw_js(make_error(<<"TypeError">>, <<"newTarget is not a constructor">>));
        true ->
            case heap_lookup(Ref) of
                [{_, fn_lite, Kind, _CS, Name, _}] when Kind =:= arrow; Kind =:= method; Kind =:= async; Kind =:= async_sync; Kind =:= generator; Kind =:= async_generator ->
                    Label = case Name of <<>> -> <<"Value">>; _ -> Name end,
                    throw_js(make_error(<<"TypeError">>, <<Label/binary, " is not a constructor">>));
                [{_, fn_lite, _, {bound, TargetFn, _BoundThis, BoundArgs}, _, _}] ->
                    EffNT = case NewTarget =:= CtorVal of true -> TargetFn; false -> NewTarget end,
                    construct(TargetFn, BoundArgs ++ ArgsList, EffNT);
                [{_, fn_lite, _, {native_ctor, CtorFun}, _, _}] ->
                    construct_native(CtorFun, CtorVal, ArgsList, NewTarget);
                [{_, fn_lite, _, CallSpec, _, _}] ->
                    construct_js(#{call => CallSpec}, ArgsList, NewTarget);
                [{_, #{kind := Kind, name := Name}}] when Kind =:= arrow; Kind =:= method; Kind =:= async; Kind =:= async_sync; Kind =:= generator; Kind =:= async_generator ->
                    Label = case Name of <<>> -> <<"Value">>; _ -> Name end,
                    throw_js(make_error(<<"TypeError">>, <<Label/binary, " is not a constructor">>));
                [{_, #{call := {bound, TargetFn, _BoundThis, BoundArgs}}}] ->
                    EffNT = case NewTarget =:= CtorVal of true -> TargetFn; false -> NewTarget end,
                    construct(TargetFn, BoundArgs ++ ArgsList, EffNT);
                [{_, #{call := {native_ctor, CtorFun}}}] ->
                    construct_native(CtorFun, CtorVal, ArgsList, NewTarget);
                [{_, Entry}] ->
                    construct_js(Entry, ArgsList, NewTarget);
                [] ->
                    throw_js(make_error(<<"TypeError">>, <<"Constructor not found">>))
            end
    end;
construct(Other, _ArgsList, _NewTarget) ->
    TypeStr = sunbeam_js:typeof(Other),
    throw_js(make_error(<<"TypeError">>, <<TypeStr/binary, " is not a constructor">>)).

construct_native(CtorFun, CtorVal, ArgsList, NewTarget) ->
    PrevNT = put(sunbeam_new_target, NewTarget),
    try
        Proto = get_ctor_proto(NewTarget),
        Instance = sunbeam_js:new_object_with_proto(Proto),
        Ret = CtorFun(Instance, ArgsList),
        case sunbeam_js:is_object_like(Ret) of
            true ->
                case NewTarget =/= CtorVal of
                    true -> sunbeam_js:set_proto(Ret, Proto);
                    false -> ok
                end,
                Ret;
            false -> Instance
        end
    after
        restore_new_target(PrevNT)
    end.

construct_js(Entry, ArgsList, NewTarget) ->
    PrevNT = put(sunbeam_new_target, NewTarget),
    try
        Proto = get_ctor_proto(NewTarget),
        Instance = sunbeam_js:new_object_with_proto(Proto),
        Ret = invoke_sync(Entry, Instance, ArgsList),
        case sunbeam_js:is_object_like(Ret) of
            true -> Ret;
            false -> Instance
        end
    after
        restore_new_target(PrevNT)
    end.

construct_super(SuperCtor, ThisVal, ArgsList) when is_list(ArgsList) ->
    case SuperCtor of
        {ts_fn, Ref} ->
            case heap_lookup(Ref) of
                [{_, fn_lite, _, {native_ctor, CtorFun}, _, _}] ->
                    construct_super_native(CtorFun, ThisVal, ArgsList);
                [{_, fn_lite, _, CallSpec, _, _}] ->
                    Ret = invoke_sync(#{call => CallSpec}, ThisVal, ArgsList),
                    case sunbeam_js:is_object_like(Ret) of
                        true -> Ret;
                        false -> ThisVal
                    end;
                [{_, #{call := {native_ctor, CtorFun}}}] ->
                    construct_super_native(CtorFun, ThisVal, ArgsList);
                [{_, Entry}] ->
                    Ret = invoke_sync(Entry, ThisVal, ArgsList),
                    case sunbeam_js:is_object_like(Ret) of
                        true -> Ret;
                        false -> ThisVal
                    end;
                [] ->
                    throw_js(make_error(<<"TypeError">>, <<"Super constructor not found">>))
            end;
        null ->
            ThisVal;
        undefined ->
            ThisVal;
        _ ->
            throw_js(make_error(<<"TypeError">>, <<"Super expression must either be null or a function">>))
    end.

construct_super_native(CtorFun, ThisVal, ArgsList) ->
    Ret = CtorFun(ThisVal, ArgsList),
    case sunbeam_js:is_object_like(Ret) of
        true ->
            %% Preserve subclass prototype when native ctor creates a specialized heap tag (like ts_err, ts_arr, ts_map)
            case Ret =:= ThisVal of
                true -> ThisVal;
                false ->
                    SubProto = sunbeam_js:get_proto(ThisVal),
                    sunbeam_js:set_proto(Ret, SubProto),
                    Ret
            end;
        false ->
            ThisVal
    end.

get_super_prop(SuperClass, ThisVal, KeyVal) ->
    case SuperClass of
        null -> undefined;
        undefined -> undefined;
        _ ->
            SuperProto = sunbeam_js:get_prop(SuperClass, <<"prototype">>),
            sunbeam_js:get_prop_with_receiver(SuperProto, KeyVal, ThisVal)
    end.

set_super_prop(SuperClass, ThisVal, KeyVal, Val) ->
    case SuperClass of
        null ->
            sunbeam_js:set_prop(ThisVal, KeyVal, Val);
        undefined ->
            sunbeam_js:set_prop(ThisVal, KeyVal, Val);
        _ ->
            SuperProto = sunbeam_js:get_prop(SuperClass, <<"prototype">>),
            sunbeam_js:set_prop_with_receiver(SuperProto, KeyVal, Val, ThisVal)
    end.

call_super_method(SuperClass, ThisVal, KeyVal, ArgsList) ->
    Fn = get_super_prop(SuperClass, ThisVal, KeyVal),
    call(Fn, ThisVal, ArgsList).

bind(FnVal, ThisArg, BoundArgs) when is_list(BoundArgs) ->
    OrigName = case sunbeam_js:get_prop(FnVal, <<"name">>) of
        B when is_binary(B) -> <<"bound ", B/binary>>;
        _ -> <<"bound ">>
    end,
    OrigLen = case sunbeam_js:get_prop(FnVal, <<"length">>) of
        L when is_integer(L) -> max(0, L - length(BoundArgs));
        _ -> 0
    end,
    make_fn_internal({bound, FnVal, ThisArg, BoundArgs}, OrigName, OrigLen, regular).

apply_fn(FnVal, ThisArg, ArgsArg) ->
    ArgsList = case ArgsArg of
        undefined -> [];
        null -> [];
        L when is_list(L) -> L;
        {ts_arr, _} -> sunbeam_js:array_to_list(ArgsArg);
        _ ->
            Len = trunc(sunbeam_js:to_number_raw(sunbeam_js:get_prop(ArgsArg, <<"length">>))),
            [sunbeam_js:get_prop(ArgsArg, I) || I <- lists:seq(0, max(0, Len) - 1)]
    end,
    call(FnVal, ThisArg, ArgsList).

make_arguments(ArgsList) when is_list(ArgsList) ->
    {IterSym, IterFn} = case persistent_term:get({sunbeam_pt, args_iter}, undefined) of
        undefined ->
            IS = sunbeam_builtins:well_known_symbol(iterator),
            IF = make_native_fn(fun(This, _Args) ->
                sunbeam_js:make_array_like_iterator(This)
            end, <<"values">>, 0),
            {IS, IF};
        Cached ->
            Cached
    end,
    {Props0, OrderRev, Len} = build_args_props(ArgsList, 0, #{}, []),
    Props = Props0#{
        <<"length">> => {desc, #{value => Len, writable => true, enumerable => false, configurable => true}},
        IterSym => {desc, #{value => IterFn, writable => true, enumerable => false, configurable => true}}
    },
    Ref = sunbeam_js:alloc_ref(),
    Entry = #{
        type => obj,
        is_arguments => true,
        props => Props,
        rorder => [IterSym, <<"length">> | OrderRev],
        proto => get_state({proto, object}, undefined),
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_obj, Ref}.

build_args_props([], Idx, Props, OrderRev) ->
    {Props, OrderRev, Idx};
build_args_props([H | T], Idx, Props, OrderRev) ->
    K = integer_to_binary(Idx),
    build_args_props(T, Idx + 1, Props#{K => {v, H}}, [K | OrderRev]).

arg_at([], _Idx) -> undefined;
arg_at([H | _], 0) -> H;
arg_at([_ | T], Idx) when Idx > 0 -> arg_at(T, Idx - 1);
arg_at(_, _) -> undefined.

rest_args(ArgsList, StartIdx) when is_list(ArgsList), is_integer(StartIdx), StartIdx >= 0 ->
    Rest = drop_n(StartIdx, ArgsList),
    sunbeam_js:new_array(Rest).

drop_n(0, L) -> L;
drop_n(_, []) -> [];
drop_n(N, [_ | T]) -> drop_n(N - 1, T).

new_target() ->
    case get(sunbeam_new_target) of
        undefined -> undefined;
        Val -> Val
    end.

restore_new_target(undefined) -> erase(sunbeam_new_target);
restore_new_target(Prev) -> put(sunbeam_new_target, Prev).

get_ctor_proto(CtorVal) ->
    case sunbeam_js:get_prop(CtorVal, <<"prototype">>) of
        P when is_tuple(P) ->
            case sunbeam_js:is_object_like(P) of
                true -> P;
                false -> get_state({proto, object}, null)
            end;
        _ ->
            get_state({proto, object}, null)
    end.

%%====================================================================
%% Exceptions
%%====================================================================

throw_js(Val) ->
    erlang:throw({ts_throw, Val}).

is_js_throw({ts_throw, _}) -> true;
is_js_throw(_) -> false.

unwrap_throw({ts_throw, Val}) -> Val;
unwrap_throw(Other) -> Other.

catch_error(throw, {ts_gen_return, _} = GenRet, _Stack) ->
    %% Never let JS catch blocks swallow generator.return(); let finally run!
    erlang:throw(GenRet);
catch_error(throw, {ts_throw, Val}, _Stack) ->
    Val;
catch_error(error, badarith, Stack) ->
    sunbeam_builtins:new_error(<<"RangeError">>, <<"Arithmetic error">>, format_stack(Stack));
catch_error(error, undef, Stack) ->
    sunbeam_builtins:new_error(<<"ReferenceError">>, <<"Undefined function">>, format_stack(Stack));
catch_error(Class, Reason, Stack) ->
    Msg = iolist_to_binary(io_lib:format("Erlang ~p: ~p", [Class, Reason])),
    sunbeam_builtins:new_error(<<"Error">>, Msg, format_stack(Stack)).

rethrow(Class, Reason, Stack) ->
    erlang:raise(Class, Reason, Stack).

make_error(TypeBin, MsgBin) ->
    sunbeam_builtins:new_error(TypeBin, MsgBin).

format_stack(Stack) when is_list(Stack) ->
    Lines = lists:map(
        fun
            ({M, F, A, Info}) when is_integer(A) ->
                Line = proplists:get_value(line, Info, 0),
                io_lib:format("    at ~s.~s (~p:~p)", [M, F, M, Line]);
            ({M, F, Args, Info}) when is_list(Args) ->
                Line = proplists:get_value(line, Info, 0),
                io_lib:format("    at ~s.~s (~p:~p)", [M, F, M, Line]);
            (Other) ->
                io_lib:format("    at ~p", [Other])
        end,
        lists:sublist(Stack, 15)
    ),
    iolist_to_binary(lists:join("\n", Lines));
format_stack(_) ->
    <<>>.

format_exception({ts_err, _} = Err) ->
    case sunbeam_js:get_prop(Err, <<"stack">>) of
        Stack when is_binary(Stack), byte_size(Stack) > 0 ->
            Stack;
        _ ->
            Name = sunbeam_js:to_string(sunbeam_js:get_prop(Err, <<"name">>)),
            Msg = sunbeam_js:to_string(sunbeam_js:get_prop(Err, <<"message">>)),
            case Msg of
                <<>> -> Name;
                _ -> <<Name/binary, ": ", Msg/binary>>
            end
    end;
format_exception(Val) ->
    <<"Uncaught ", (sunbeam_js:to_string(Val))/binary>>.

%%====================================================================
%% Async / Await
%%====================================================================

%% Executes Thunk inside a lightweight BEAM process, running synchronously
%% until the first await (or completion) so JS sync-prefix ordering holds!
%% Uses a per-async-process pdict arena post-init so temporary objects/arrays
%% stay zero-ETS and die on exit, promoting only the reachable return value.
async_spawn(Thunk) when is_function(Thunk, 0) ->
    AlsEntries = capture_als(),
    flush_deferred_escapes(),
    maybe_escape_val(Thunk),
    maybe_escape_val(AlsEntries),
    sunbeam_gc:barrier(Thunk),
    Promise = sunbeam_builtins:promise_new(),
    Caller = self(),
    Tag = make_ref(),
    IsoLoop = erlang:get(sunbeam_iso_loop),
    IsoPending = erlang:get(sunbeam_iso_pending),
    IsoG = erlang:get(sunbeam_iso_g),
    IsoModTab = erlang:get(sunbeam_mod_tab),
    %% Inside a turn-locked isolate (`is_pid(IsoLoop)`), `IsoLoop` strictly serializes all
    %% execution, so nested `async_spawn` children safely keep `sunbeam_defer_escape = true`
    %% (flushing deferred escapes BEFORE waking caller / releasing turn). Outside an isolate,
    %% only hand `true` to depth-1 children so concurrent `Promise.all` siblings cannot race!
    ChildDefer = case erlang:get(sunbeam_defer_escape) of
        root ->
            case is_pid(IsoLoop) of
                true -> true;
                false ->
                    erlang:put(sunbeam_defer_escape, false),
                    true
            end;
        true ->
            case is_pid(IsoLoop) of
                true -> true;
                false ->
                    erlang:put(sunbeam_defer_escape, false),
                    false
            end;
        _ ->
            false
    end,
    UseArena = persistent_term:get(sunbeam_ref_base, 0) =:= ?POST_INIT_REF_BASE
               andalso erlang:get(sunbeam_init_phase) =/= true,
    _Pid = spawn(fun() ->
        sunbeam_gc:mark_active(),
        erlang:put(sunbeam_gc_root, Thunk),
        sunbeam_event_loop:async_started(self()),
        put(sunbeam_in_async_proc, true),
        case IsoLoop of
            P when is_pid(P) -> put(sunbeam_iso_loop, P);
            _ -> ok
        end,
        case IsoPending of
            undefined -> ok;
            PRef -> put(sunbeam_iso_pending, PRef)
        end,
        case IsoG of
            PG when is_pid(PG) -> put(sunbeam_iso_g, PG);
            _ -> ok
        end,
        case IsoModTab of
            undefined -> ok;
            MT -> put(sunbeam_mod_tab, MT)
        end,
        case ChildDefer of
            true -> put(sunbeam_defer_escape, true);
            false -> ok
        end,
        case AlsEntries of
            [] -> ok;
            _ -> install_als(AlsEntries)
        end,
        put(sunbeam_async_caller, {Caller, Tag}),
        case UseArena of
            true -> begin_async_arena();
            false -> ok
        end,
        try
            Val = Thunk(),
            flush_deferred_escapes(),
            PromotedVal = promote_async_return_val(Val),
            notify_async_caller(),
            sunbeam_builtins:promise_resolve(Promise, PromotedVal)
        catch
            throw:{ts_throw, Err} ->
                flush_deferred_escapes(),
                PromotedErr = promote_async_return_val(Err),
                notify_async_caller(),
                sunbeam_builtins:promise_reject(Promise, PromotedErr);
            Class:Reason:Stack ->
                flush_deferred_escapes(),
                Caught = catch_error(Class, Reason, Stack),
                PromotedCaught = promote_async_return_val(Caught),
                notify_async_caller(),
                sunbeam_builtins:promise_reject(Promise, PromotedCaught)
        after
            destroy_req_arena(),
            notify_async_caller(),
            iso_turn_leave_if_held(),
            sunbeam_event_loop:async_finished(self())
        end
    end),
    receive
        {sunbeam_async_yielded, Tag} ->
            Promise
    end.

%% Selectively promote only the reachable local arena graph of an exiting async
%% process's return value into global ETS, so all dead intermediate temporaries
%% and the arena ETS table itself are freed immediately by destroy_req_arena/0!
promote_async_return_val(Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    Val;
promote_async_return_val(Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        undefined ->
            Val;
        Tab ->
            case erlang:get(sunbeam_arena_escaped) of
                true ->
                    Val;
                _ ->
                    NodeIdx = index_local_node_pdict(Tab),
                    case clone_arena_val(Val, Tab, NodeIdx, #{}, 0) of
                        {ok, NewVal, _Seen, _Cnt} ->
                            NewVal;
                        bail ->
                            Val
                    end
            end
    end.

index_local_node_pdict(Tab) ->
    case erlang:get(sunbeam_node_pdict_tab) of
        Tab ->
            case erlang:get(sunbeam_node_pdict_keys) of
                Keys when is_list(Keys), Keys =/= [] ->
                    lists:foldl(
                        fun({node_st, Tag, Id} = K, Acc) ->
                            case erlang:get(K) of
                                undefined -> Acc;
                                V -> maps:update_with(Id, fun(L) -> [{Tag, V} | L] end, [{Tag, V}], Acc)
                            end;
                           (_, Acc) -> Acc
                        end,
                        #{},
                        Keys
                    );
                _ ->
                    #{}
            end;
        _ ->
            #{}
    end.

clone_arena_val(_Val, _Tab, _NodeIdx, _Seen, Cnt) when Cnt > 256 ->
    bail;
clone_arena_val(Val, _Tab, _NodeIdx, Seen, Cnt)
  when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    {ok, Val, Seen, Cnt};
clone_arena_val({Tag, {lref, Tab, Id}}, Tab, NodeIdx, Seen, Cnt)
  when Tag =:= ts_obj; Tag =:= ts_err ->
    case maps:find(Id, Seen) of
        {ok, GRef} ->
            {ok, {Tag, GRef}, Seen, Cnt};
        error ->
            case erlang:get(-Id) of
                #{type := EType, props := Props} = Entry when EType =:= obj; EType =:= err ->
                    case check_cloneable_node_st(maps:get(Id, NodeIdx, []), Tab) of
                        bail -> bail;
                        {ok, NodeEntries} ->
                            GRef = alloc_global_ref(),
                            Seen1 = Seen#{Id => GRef},
                            case clone_props_map(Props, Tab, NodeIdx, Seen1, Cnt + 1) of
                                {ok, NewProps, Seen2, Cnt2} ->
                                    PrivRes = case maps:find(private, Entry) of
                                        error -> {ok, none, Seen2, Cnt2};
                                        {ok, PrivMap} when is_map(PrivMap) ->
                                            clone_plain_map(maps:to_list(PrivMap), Tab, NodeIdx, Seen2, Cnt2, #{});
                                        _ -> bail
                                    end,
                                    case PrivRes of
                                        bail -> bail;
                                        {ok, NewPriv, Seen2b, Cnt2b} ->
                                            Proto0 = maps:get(proto, Entry, null),
                                            case clone_arena_val(Proto0, Tab, NodeIdx, Seen2b, Cnt2b) of
                                                {ok, NewProto, Seen3, Cnt3} ->
                                                    NewEntry0 = Entry#{props => NewProps, proto => NewProto},
                                                    NewEntry = case NewPriv of
                                                        none -> NewEntry0;
                                                        _ -> NewEntry0#{private => NewPriv}
                                                    end,
                                                    ets:insert(sunbeam_heap, {GRef, NewEntry}),
                                                    sunbeam_gc:barrier(NewEntry),
                                                    NewObj = {Tag, GRef},
                                                    lists:foreach(
                                                        fun({NTag, NVal}) ->
                                                            ets:insert(sunbeam_node_state, {{NTag, NewObj}, NVal}),
                                                            sunbeam_gc:barrier(NVal)
                                                        end,
                                                        NodeEntries
                                                    ),
                                                    {ok, NewObj, Seen3, Cnt3};
                                                bail -> bail
                                            end
                                    end;
                                bail -> bail
                            end
                    end;
                _ ->
                    bail
            end
    end;
clone_arena_val({ts_arr, {lref, Tab, Id}}, Tab, NodeIdx, Seen, Cnt) ->
    case maps:find(Id, Seen) of
        {ok, GRef} ->
            {ok, {ts_arr, GRef}, Seen, Cnt};
        error ->
            case erlang:get(-Id) of
                {arr, Len, Flags, ElemMap} when Len =< 256, not is_map_key(Id, NodeIdx) ->
                    GRef = alloc_global_ref(),
                    Seen1 = Seen#{Id => GRef},
                    case clone_arr_elems(maps:to_list(ElemMap), Tab, NodeIdx, Seen1, Cnt + 1, []) of
                        {ok, Rows, Seen2, Cnt2} ->
                            ets:insert(sunbeam_arr_len, {GRef, Len, Flags, mutable}),
                            case Rows of
                                [] -> ok;
                                _ ->
                                    ArrRows = [{{GRef, K}, V} || {K, V} <- Rows],
                                    ets:insert(sunbeam_arr_elems, ArrRows),
                                    sunbeam_gc:barrier_rows(ArrRows)
                            end,
                            {ok, {ts_arr, GRef}, Seen2, Cnt2};
                        bail -> bail
                    end;
                _ ->
                    bail
            end
    end;
clone_arena_val({ts_buf, {lref, Tab, Id}}, Tab, NodeIdx, Seen, Cnt) ->
    case maps:find(Id, Seen) of
        {ok, GRef} ->
            {ok, {ts_buf, GRef}, Seen, Cnt};
        error ->
            case erlang:get(-Id) of
                #{type := buf, props := Props} = Entry when not is_map_key(Id, NodeIdx) ->
                    GRef = alloc_global_ref(),
                    Seen1 = Seen#{Id => GRef},
                    case clone_props_map(Props, Tab, NodeIdx, Seen1, Cnt + 1) of
                        {ok, NewProps, Seen2, Cnt2} ->
                            URes = case maps:find(underlying, Entry) of
                                error -> {ok, none, Seen2, Cnt2};
                                {ok, {lref, Tab, _} = URef} ->
                                    case clone_arena_val({ts_buf, URef}, Tab, NodeIdx, Seen2, Cnt2) of
                                        {ok, {ts_buf, GURef}, S3, C3} -> {ok, GURef, S3, C3};
                                        bail -> bail
                                    end;
                                {ok, GURef} -> {ok, GURef, Seen2, Cnt2}
                            end,
                            case URes of
                                bail -> bail;
                                {ok, NewU, Seen3, Cnt3} ->
                                    Proto0 = maps:get(proto, Entry, null),
                                    case clone_arena_val(Proto0, Tab, NodeIdx, Seen3, Cnt3) of
                                        {ok, NewProto, Seen4, Cnt4} ->
                                            NewEntry0 = Entry#{props => NewProps, proto => NewProto},
                                            NewEntry = case NewU of
                                                none -> NewEntry0;
                                                _ -> NewEntry0#{underlying => NewU}
                                            end,
                                            ets:insert(sunbeam_heap, {GRef, NewEntry}),
                                            sunbeam_gc:barrier(NewEntry),
                                            {ok, {ts_buf, GRef}, Seen4, Cnt4};
                                        bail -> bail
                                    end
                            end;
                        bail -> bail
                    end;
                _ ->
                    bail
            end
    end;
clone_arena_val({ts_typed_arr, {lref, Tab, Id}}, Tab, NodeIdx, Seen, Cnt) ->
    case maps:find(Id, Seen) of
        {ok, GRef} ->
            {ok, {ts_typed_arr, GRef}, Seen, Cnt};
        error ->
            case erlang:get(-Id) of
                #{type := typed_arr, buf_ref := BRef, props := Props} = Entry when not is_map_key(Id, NodeIdx) ->
                    GRef = alloc_global_ref(),
                    Seen1 = Seen#{Id => GRef},
                    BRes = case BRef of
                        {lref, Tab, _} ->
                            case clone_arena_val({ts_buf, BRef}, Tab, NodeIdx, Seen1, Cnt + 1) of
                                {ok, {ts_buf, GBRef}, S2, C2} -> {ok, GBRef, S2, C2};
                                bail -> bail
                            end;
                        _ ->
                            {ok, BRef, Seen1, Cnt + 1}
                    end,
                    case BRes of
                        bail -> bail;
                        {ok, NewBRef, Seen2, Cnt2} ->
                            case clone_props_map(Props, Tab, NodeIdx, Seen2, Cnt2) of
                                {ok, NewProps, Seen3, Cnt3} ->
                                    Proto0 = maps:get(proto, Entry, null),
                                    case clone_arena_val(Proto0, Tab, NodeIdx, Seen3, Cnt3) of
                                        {ok, NewProto, Seen4, Cnt4} ->
                                            NewEntry = Entry#{buf_ref => NewBRef, props => NewProps, proto => NewProto},
                                            ets:insert(sunbeam_heap, {GRef, NewEntry}),
                                            sunbeam_gc:barrier(NewEntry),
                                            {ok, {ts_typed_arr, GRef}, Seen4, Cnt4};
                                        bail -> bail
                                    end;
                                bail -> bail
                            end
                    end;
                _ ->
                    bail
            end
    end;
clone_arena_val({ts_regexp, {lref, Tab, Id}}, Tab, NodeIdx, Seen, Cnt) ->
    case maps:find(Id, Seen) of
        {ok, GRef} ->
            {ok, {ts_regexp, GRef}, Seen, Cnt};
        error ->
            case erlang:get(-Id) of
                #{type := regexp, props := Props} = Entry when not is_map_key(Id, NodeIdx) ->
                    GRef = alloc_global_ref(),
                    Seen1 = Seen#{Id => GRef},
                    case clone_props_map(Props, Tab, NodeIdx, Seen1, Cnt + 1) of
                        {ok, NewProps, Seen2, Cnt2} ->
                            Proto0 = maps:get(proto, Entry, null),
                            case clone_arena_val(Proto0, Tab, NodeIdx, Seen2, Cnt2) of
                                {ok, NewProto, Seen3, Cnt3} ->
                                    NewEntry = Entry#{props => NewProps, proto => NewProto},
                                    ets:insert(sunbeam_heap, {GRef, NewEntry}),
                                    sunbeam_gc:barrier(NewEntry),
                                    {ok, {ts_regexp, GRef}, Seen3, Cnt3};
                                bail -> bail
                            end;
                        bail -> bail
                    end;
                _ ->
                    bail
            end
    end;
clone_arena_val({_, {lref, Tab, _}}, Tab, _NodeIdx, _Seen, _Cnt) ->
    bail;
clone_arena_val(Other, _Tab, _NodeIdx, Seen, Cnt) ->
    {ok, Other, Seen, Cnt}.

check_cloneable_node_st([], _Tab) ->
    {ok, []};
check_cloneable_node_st([{web_body, Body} | Rest], Tab) when is_binary(Body); Body =:= null_body ->
    case check_cloneable_node_st(Rest, Tab) of
        {ok, Acc} -> {ok, [{web_body, Body} | Acc]};
        bail -> bail
    end;
check_cloneable_node_st([{web_headers, Entries} | Rest], Tab) when is_list(Entries) ->
    case check_cloneable_node_st(Rest, Tab) of
        {ok, Acc} -> {ok, [{web_headers, Entries} | Acc]};
        bail -> bail
    end;
check_cloneable_node_st([{ws_read_ref, Pid} | Rest], Tab) when is_pid(Pid) ->
    case check_cloneable_node_st(Rest, Tab) of
        {ok, Acc} -> {ok, [{ws_read_ref, Pid} | Acc]};
        bail -> bail
    end;
check_cloneable_node_st(_, _Tab) ->
    bail.

clone_props_map(Props, Tab, NodeIdx, Seen, Cnt) ->
    clone_props_list(maps:to_list(Props), Tab, NodeIdx, Seen, Cnt, #{}).

clone_props_list([], _Tab, _NodeIdx, Seen, Cnt, Acc) ->
    {ok, Acc, Seen, Cnt};
clone_props_list([{K, {v, V}} | Rest], Tab, NodeIdx, Seen, Cnt, Acc) ->
    case clone_arena_val(V, Tab, NodeIdx, Seen, Cnt) of
        {ok, NV, Seen1, Cnt1} ->
            clone_props_list(Rest, Tab, NodeIdx, Seen1, Cnt1, Acc#{K => {v, NV}});
        bail ->
            bail
    end;
clone_props_list([{K, {desc, #{value := V} = DM}} | Rest], Tab, NodeIdx, Seen, Cnt, Acc)
  when not is_map_key(get, DM), not is_map_key(set, DM) ->
    case clone_arena_val(V, Tab, NodeIdx, Seen, Cnt) of
        {ok, NV, Seen1, Cnt1} ->
            clone_props_list(Rest, Tab, NodeIdx, Seen1, Cnt1, Acc#{K => {desc, DM#{value => NV}}});
        bail ->
            bail
    end;
clone_props_list(_, _Tab, _NodeIdx, _Seen, _Cnt, _Acc) ->
    bail.

clone_arr_elems([], _Tab, _NodeIdx, Seen, Cnt, Acc) ->
    {ok, Acc, Seen, Cnt};
clone_arr_elems([{Idx, V} | Rest], Tab, NodeIdx, Seen, Cnt, Acc) ->
    case clone_arena_val(V, Tab, NodeIdx, Seen, Cnt) of
        {ok, NV, Seen1, Cnt1} ->
            clone_arr_elems(Rest, Tab, NodeIdx, Seen1, Cnt1, [{Idx, NV} | Acc]);
        bail ->
            bail
    end.

clone_plain_map([], _Tab, _NodeIdx, Seen, Cnt, Acc) ->
    {ok, Acc, Seen, Cnt};
clone_plain_map([{K, V} | Rest], Tab, NodeIdx, Seen, Cnt, Acc) ->
    case clone_arena_val(V, Tab, NodeIdx, Seen, Cnt) of
        {ok, NV, Seen1, Cnt1} ->
            clone_plain_map(Rest, Tab, NodeIdx, Seen1, Cnt1, Acc#{K => NV});
        bail ->
            bail
    end.

notify_async_caller() ->
    case erase(sunbeam_async_caller) of
        {Caller, Tag} ->
            Caller ! {sunbeam_async_yielded, Tag},
            ok;
        undefined ->
            ok
    end.

maybe_rearm_async_arena() ->
    case erlang:get(sunbeam_in_async_proc) of
        true ->
            case erlang:get(sunbeam_arena_active) of
                undefined ->
                    case persistent_term:get(sunbeam_ref_base, 0) =:= ?POST_INIT_REF_BASE
                         andalso erlang:get(sunbeam_init_phase) =/= true of
                        true -> begin_async_arena();
                        false -> ok
                    end;
                _ ->
                    ok
            end;
        _ ->
            ok
    end.

await({ts_promise, Ref} = Promise) ->
    %% Fast lock-free path when promise is already settled, caller already yielded,
    %% and no microtasks/waiters are queued on this isolate/event-loop!
    case erlang:get(sunbeam_async_caller) =:= undefined
         andalso erlang:get(sunbeam_in_async_proc) =:= true
         andalso not has_pending_microtasks_here() of
        true ->
            case ets:lookup(sunbeam_heap, Ref) of
                [{Ref, #{state := fulfilled, value := Val}}] ->
                    Val;
                [{Ref, #{state := rejected, value := Err}}] ->
                    throw_js(Err);
                _ ->
                    await_promise_slow(Promise)
            end;
        false ->
            await_promise_slow(Promise)
    end;
await(Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    await_non_thenable(Val);
await(Val) ->
    case sunbeam_js:is_object_like(Val) of
        true ->
            case sunbeam_js:get_prop(Val, <<"then">>) of
                ThenFn when is_tuple(ThenFn), (element(1, ThenFn) =:= ts_fn orelse element(1, ThenFn) =:= ts_fast_fn) ->
                    await_thenable(Val, ThenFn);
                _ ->
                    await_non_thenable(Val)
            end;
        false ->
            await_non_thenable(Val)
    end.

await_promise_slow(Promise) ->
    %% If this is the first await in an async function, yield control back to caller
    %% and release any per-isolate turn lock while parked, then re-acquire on resume!
    flush_deferred_escapes(),
    notify_async_caller(),
    iso_turn_leave_if_held(),
    try
        sunbeam_builtins:promise_await(Promise)
    after
        iso_turn_enter_if_iso(),
        maybe_rearm_async_arena()
    end.

await_non_thenable(Val) ->
    case erlang:get(sunbeam_in_async_proc) of
        true ->
            maybe_yield_inline_await(Val);
        _ ->
            flush_deferred_escapes(),
            notify_async_caller(),
            iso_turn_leave_if_held(),
            try
                await_microtask_tick(Val)
            after
                iso_turn_enter_if_iso(),
                maybe_rearm_async_arena()
            end
    end.

%% Zero-escape synchronous thenable fast path (e.g. Svelte 5 `await render(App)`):
%% Keeps the settlement cell and resolve/reject closures in the process-local pdict arena.
%% If `ThenFn` calls `resolve(Res)` synchronously without escaping, ZERO `promise_new`,
%% ZERO `promise_mgr_call`, and ZERO `escape_req_arena` occur!
%% If `escape_req_arena/0` triggers during `ThenFn` (cross-process handoff/timer/spawn),
%% `upgrade_sync_thenable_cells/0` upgrades the cell to `{async_promise, P, SettledA}`
%% BEFORE flushing to `sunbeam_arena_esc`, making concurrent resolution 100% race-free!
await_thenable(Val, ThenFn) ->
    case erlang:get(sunbeam_arena_pdict) of
        undefined ->
            await_thenable_promise(Val, ThenFn);
        _Tab ->
            Cell = cell_new(sync_pending),
            PrevCells = case erlang:get(sunbeam_sync_thenable_cells) of
                undefined -> [];
                L -> L
            end,
            erlang:put(sunbeam_sync_thenable_cells, [Cell | PrevCells]),
            ResolveFn = make_native_fn(fun(_, Args) ->
                case cell_get(Cell) of
                    sync_pending ->
                        cell_set(Cell, {sync_fulfilled, arg_at(Args, 0)}),
                        undefined;
                    {async_promise, P, SettledA} ->
                        case atomics:compare_exchange(SettledA, 1, 0, 1) of
                            ok -> sunbeam_builtins:promise_resolve(P, arg_at(Args, 0));
                            _ -> ok
                        end,
                        undefined;
                    _ ->
                        undefined
                end
            end, <<"resolve">>, 1),
            RejectFn = make_native_fn(fun(_, Args) ->
                case cell_get(Cell) of
                    sync_pending ->
                        cell_set(Cell, {sync_rejected, arg_at(Args, 0)}),
                        undefined;
                    {async_promise, P, SettledA} ->
                        case atomics:compare_exchange(SettledA, 1, 0, 1) of
                            ok -> sunbeam_builtins:promise_reject(P, arg_at(Args, 0));
                            _ -> ok
                        end,
                        undefined;
                    _ ->
                        undefined
                end
            end, <<"reject">>, 1),
            try
                call2(ThenFn, Val, ResolveFn, RejectFn)
            catch
                throw:{ts_throw, E} ->
                    settle_thenable_cell_err(Cell, E);
                Class:Reason:Stack ->
                    settle_thenable_cell_err(Cell, catch_error(Class, Reason, Stack))
            after
                pop_sync_thenable_cell(Cell)
            end,
            case cell_get(Cell) of
                {sync_fulfilled, Res} ->
                    cell_set(Cell, settled),
                    finish_inline_await_ok(Res);
                {sync_rejected, Err} ->
                    cell_set(Cell, settled),
                    finish_inline_await_throw(Err);
                {async_promise, P, _SettledA} ->
                    await_promise_slow(P);
                sync_pending ->
                    P = sunbeam_builtins:promise_new(),
                    SettledA = atomics:new(1, []),
                    cell_set(Cell, {async_promise, P, SettledA}),
                    escape_req_arena(),
                    await_promise_slow(P)
            end
    end.

await_thenable_promise(Val, ThenFn) ->
    P = sunbeam_builtins:promise_new(),
    SettledA = atomics:new(1, []),
    ResolveFn = make_native_fn(fun(_, Args) ->
        case atomics:compare_exchange(SettledA, 1, 0, 1) of
            ok -> sunbeam_builtins:promise_resolve(P, arg_at(Args, 0));
            _ -> ok
        end,
        undefined
    end, <<"resolve">>, 1),
    RejectFn = make_native_fn(fun(_, Args) ->
        case atomics:compare_exchange(SettledA, 1, 0, 1) of
            ok -> sunbeam_builtins:promise_reject(P, arg_at(Args, 0));
            _ -> ok
        end,
        undefined
    end, <<"reject">>, 1),
    try
        call2(ThenFn, Val, ResolveFn, RejectFn)
    catch
        throw:{ts_throw, E} ->
            case atomics:compare_exchange(SettledA, 1, 0, 1) of
                ok -> sunbeam_builtins:promise_reject(P, E);
                _ -> ok
            end;
        Class:Reason:Stack ->
            case atomics:compare_exchange(SettledA, 1, 0, 1) of
                ok -> sunbeam_builtins:promise_reject(P, catch_error(Class, Reason, Stack));
                _ -> ok
            end
    end,
    await_promise_slow(P).

settle_thenable_cell_err(Cell, Err) ->
    case cell_get(Cell) of
        sync_pending ->
            cell_set(Cell, {sync_rejected, Err});
        {async_promise, P, SettledA} ->
            case atomics:compare_exchange(SettledA, 1, 0, 1) of
                ok -> sunbeam_builtins:promise_reject(P, Err);
                _ -> ok
            end;
        _ ->
            ok
    end.

pop_sync_thenable_cell(Cell) ->
    case erlang:get(sunbeam_sync_thenable_cells) of
        [Cell] -> erlang:erase(sunbeam_sync_thenable_cells);
        [Cell | Rest] -> erlang:put(sunbeam_sync_thenable_cells, Rest);
        L when is_list(L) ->
            case lists:delete(Cell, L) of
                [] -> erlang:erase(sunbeam_sync_thenable_cells);
                L2 -> erlang:put(sunbeam_sync_thenable_cells, L2)
            end;
        _ -> ok
    end,
    ok.

upgrade_sync_thenable_cells() ->
    case erlang:erase(sunbeam_sync_thenable_cells) of
        undefined -> ok;
        [] -> ok;
        Cells ->
            lists:foreach(fun(Cell) ->
                case cell_get(Cell) of
                    sync_pending ->
                        P = sunbeam_builtins:promise_new(),
                        SettledA = atomics:new(1, []),
                        cell_set(Cell, {async_promise, P, SettledA});
                    _ ->
                        ok
                end
            end, Cells)
    end.

%%====================================================================
%% In-Process async/await Fast Path (`call_await*`, `call_method_await*`,
%% `call_tail_async*`, `call_method_tail_async*`, `async_sync`)
%%====================================================================

can_inline_async() ->
    case erlang:get(sunbeam_in_async_proc) of
        true ->
            case erlang:get(sunbeam_arena_pdict) of
                undefined ->
                    true;
                _ ->
                    Seq = erlang:get(sunbeam_arena_seq),
                    Base = case erlang:get(sunbeam_arena_base) of undefined -> 0; B -> B end,
                    if is_integer(Seq), (Seq - Base) >= 65536 ->
                        escape_req_arena(),
                        begin_async_arena(),
                        true;
                       true ->
                        true
                    end
            end;
        _ ->
            false
    end.

can_inline_tail_async() ->
    erlang:get(sunbeam_no_tail_inline) =/= true andalso can_inline_async().

has_pending_microtasks_here() ->
    case erlang:get(sunbeam_iso_pending) of
        undefined ->
            case erlang:get(sunbeam_iso_loop) of
                P when is_pid(P) -> true;
                _ -> sunbeam_event_loop:has_pending_microtasks()
            end;
        ARef ->
            atomics:get(ARef, 1) > 0
    end.

maybe_yield_inline_await(Val) ->
    case erlang:get(sunbeam_async_caller) of
        undefined ->
            case has_pending_microtasks_here() of
                false -> Val;
                true -> yield_inline_await(Val)
            end;
        _ ->
            yield_inline_await(Val)
    end.

yield_inline_await(Val) ->
    flush_deferred_escapes(),
    notify_async_caller(),
    case erlang:get(sunbeam_iso_loop) of
        IsoLoop when is_pid(IsoLoop) ->
            iso_turn_leave_if_held(),
            iso_turn_enter_if_iso(),
            maybe_rearm_async_arena(),
            Val;
        _ ->
            try
                await_microtask_tick(Val)
            after
                maybe_rearm_async_arena()
            end
    end.

finish_inline_await_ok(Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    maybe_yield_inline_await(Val);
finish_inline_await_ok({ts_promise, _} = P) ->
    await(P);
finish_inline_await_ok(Val) ->
    case sunbeam_js:is_object_like(Val) of
        true ->
            case sunbeam_js:get_prop(Val, <<"then">>) of
                ThenFn when is_tuple(ThenFn), (element(1, ThenFn) =:= ts_fn orelse element(1, ThenFn) =:= ts_fast_fn) ->
                    await_thenable(Val, ThenFn);
                _ ->
                    maybe_yield_inline_await(Val)
            end;
        false ->
            maybe_yield_inline_await(Val)
    end.

finish_inline_await_throw(Err) ->
    _ = maybe_yield_inline_await(Err),
    throw_js(Err).

%% Zero-await `async` function invoked unawaited: runs synchronously in caller's process
%% (with `sunbeam_no_tail_inline = true` so any tail `return otherAsync()` still spawns!)
%% and wraps the result in a fresh Promise with zero `erlang:spawn`!
run_async_sync(Entry, ThisVal, ArgsList) ->
    PrevNoTail = erlang:put(sunbeam_no_tail_inline, true),
    try
        Val = case get(sunbeam_new_target) of
            undefined -> invoke_sync(Entry, ThisVal, ArgsList);
            PrevNT ->
                erase(sunbeam_new_target),
                try invoke_sync(Entry, ThisVal, ArgsList)
                after put(sunbeam_new_target, PrevNT)
                end
        end,
        async_sync_wrap_ok(Val)
    catch
        throw:{ts_throw, Err} ->
            sunbeam_builtins:promise_new_settled(rejected, Err);
        Class:Reason:Stack ->
            sunbeam_builtins:promise_new_settled(rejected, catch_error(Class, Reason, Stack))
    after
        case PrevNoTail of
            undefined -> erlang:erase(sunbeam_no_tail_inline);
            _ -> erlang:put(sunbeam_no_tail_inline, PrevNoTail)
        end
    end.

async_sync_wrap_ok({ts_promise, _} = Other) ->
    P = sunbeam_builtins:promise_new(),
    sunbeam_builtins:promise_resolve(P, Other),
    P;
async_sync_wrap_ok(Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    sunbeam_builtins:promise_new_settled(fulfilled, Val);
async_sync_wrap_ok(Val) ->
    case sunbeam_js:is_object_like(Val) of
        true ->
            case (try sunbeam_js:get_prop(Val, <<"then">>) catch _:_ -> undefined end) of
                ThenFn when is_tuple(ThenFn), (element(1, ThenFn) =:= ts_fn orelse element(1, ThenFn) =:= ts_fast_fn) ->
                    P = sunbeam_builtins:promise_new(),
                    sunbeam_builtins:promise_resolve(P, Val),
                    P;
                _ ->
                    sunbeam_builtins:promise_new_settled(fulfilled, Val)
            end;
        false ->
            sunbeam_builtins:promise_new_settled(fulfilled, Val)
    end.

%% Direct `await callee(args...)` helpers
call_await({ts_fast_fn, Tag, F, _, _}, ThisVal, ArgsList) when is_list(ArgsList) ->
    await(dispatch_fn_call(regular, {Tag, F}, ThisVal, ArgsList));
call_await({ts_fn, {lref, Tab, Id}}, ThisVal, ArgsList) when is_list(ArgsList) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_await(Kind, CallSpec, ThisVal, ArgsList);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, ArgsList);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await({ts_fn, Ref}, ThisVal, ArgsList) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_list(ArgsList) ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_await(Kind, CallSpec, ThisVal, ArgsList);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_await(Kind, CallSpec, ThisVal, ArgsList);
                {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, ArgsList);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_await({ts_fn, Ref}, ThisVal, ArgsList) when is_list(ArgsList) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_await(Kind, CallSpec, ThisVal, ArgsList);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, ArgsList);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await(Fn, ThisVal, ArgsList) ->
    await(call(Fn, ThisVal, ArgsList)).

call_await0({ts_fast_fn, Tag, F, _, _}, ThisVal) ->
    await(dispatch_fn_call0(regular, {Tag, F}, ThisVal));
call_await0({ts_fn, {lref, Tab, Id}}, ThisVal) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_await0(Kind, CallSpec, ThisVal);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, []);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await0({ts_fn, Ref}, ThisVal) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_await0(Kind, CallSpec, ThisVal);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_await0(Kind, CallSpec, ThisVal);
                {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, []);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_await0({ts_fn, Ref}, ThisVal) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_await0(Kind, CallSpec, ThisVal);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, []);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await0(Fn, ThisVal) ->
    await(call0(Fn, ThisVal)).

call_await1({ts_fast_fn, Tag, F, _, _}, ThisVal, A0) ->
    await(dispatch_fn_call1(regular, {Tag, F}, ThisVal, A0));
call_await1({ts_fn, {lref, Tab, Id}}, ThisVal, A0) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_await1(Kind, CallSpec, ThisVal, A0);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, [A0]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await1({ts_fn, Ref}, ThisVal, A0) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_await1(Kind, CallSpec, ThisVal, A0);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_await1(Kind, CallSpec, ThisVal, A0);
                {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, [A0]);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_await1({ts_fn, Ref}, ThisVal, A0) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_await1(Kind, CallSpec, ThisVal, A0);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, [A0]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await1(Fn, ThisVal, A0) ->
    await(call1(Fn, ThisVal, A0)).

call_await2({ts_fast_fn, Tag, F, _, _}, ThisVal, A0, A1) ->
    await(dispatch_fn_call2(regular, {Tag, F}, ThisVal, A0, A1));
call_await2({ts_fn, {lref, Tab, Id}}, ThisVal, A0, A1) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_await2(Kind, CallSpec, ThisVal, A0, A1);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, [A0, A1]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await2({ts_fn, Ref}, ThisVal, A0, A1) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_await2(Kind, CallSpec, ThisVal, A0, A1);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_await2(Kind, CallSpec, ThisVal, A0, A1);
                {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, [A0, A1]);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_await2({ts_fn, Ref}, ThisVal, A0, A1) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_await2(Kind, CallSpec, ThisVal, A0, A1);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, [A0, A1]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await2(Fn, ThisVal, A0, A1) ->
    await(call2(Fn, ThisVal, A0, A1)).

call_await3({ts_fast_fn, Tag, F, _, _}, ThisVal, A0, A1, A2) ->
    await(dispatch_fn_call3(regular, {Tag, F}, ThisVal, A0, A1, A2));
call_await3({ts_fn, {lref, Tab, Id}}, ThisVal, A0, A1, A2) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_await3(Kind, CallSpec, ThisVal, A0, A1, A2);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, [A0, A1, A2]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await3({ts_fn, Ref}, ThisVal, A0, A1, A2) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_await3(Kind, CallSpec, ThisVal, A0, A1, A2);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_await3(Kind, CallSpec, ThisVal, A0, A1, A2);
                {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, [A0, A1, A2]);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_await3({ts_fn, Ref}, ThisVal, A0, A1, A2) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_await3(Kind, CallSpec, ThisVal, A0, A1, A2);
        {entry, Entry} -> dispatch_entry_await(Entry, ThisVal, [A0, A1, A2]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_await3(Fn, ThisVal, A0, A1, A2) ->
    await(call3(Fn, ThisVal, A0, A1, A2)).

dispatch_entry_await(#{kind := Kind, call := CallSpec}, ThisVal, ArgsList) ->
    dispatch_call_await(Kind, CallSpec, ThisVal, ArgsList);
dispatch_entry_await(Entry, ThisVal, ArgsList) ->
    await(invoke_entry(Entry, ThisVal, ArgsList, false)).

dispatch_call_await(Kind, CallSpec, ThisVal, ArgsList)
  when Kind =:= async; Kind =:= async_sync ->
    case can_inline_async() of
        true ->
            try
                Val = invoke_sync(#{call => CallSpec}, ThisVal, ArgsList),
                finish_inline_await_ok(Val)
            catch
                throw:{ts_throw, Err} ->
                    finish_inline_await_throw(Err);
                Class:Reason:Stack ->
                    finish_inline_await_throw(catch_error(Class, Reason, Stack))
            end;
        false ->
            await(dispatch_fn_call(Kind, CallSpec, ThisVal, ArgsList))
    end;
dispatch_call_await(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal, ArgsList) ->
    call_await(TargetFn, BoundThis, BoundArgs ++ ArgsList);
dispatch_call_await(Kind, CallSpec, ThisVal, ArgsList) ->
    await(dispatch_fn_call(Kind, CallSpec, ThisVal, ArgsList)).

dispatch_call_await0(Kind, {Tag, _} = CS, ThisVal)
  when (Kind =:= async orelse Kind =:= async_sync),
       (Tag =:= direct0 orelse Tag =:= direct_this0 orelse Tag =:= direct1 orelse Tag =:= direct2 orelse
        Tag =:= direct3 orelse Tag =:= direct_this1 orelse Tag =:= direct_this2 orelse Tag =:= direct_this3) ->
    case can_inline_async() of
        true ->
            try
                Val = invoke_direct0(CS, ThisVal),
                finish_inline_await_ok(Val)
            catch
                throw:{ts_throw, Err} ->
                    finish_inline_await_throw(Err);
                Class:Reason:Stack ->
                    finish_inline_await_throw(catch_error(Class, Reason, Stack))
            end;
        false ->
            await(dispatch_fn_call0(Kind, CS, ThisVal))
    end;
dispatch_call_await0(Kind, CallSpec, ThisVal)
  when Kind =:= async; Kind =:= async_sync ->
    dispatch_call_await(Kind, CallSpec, ThisVal, []);
dispatch_call_await0(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal) ->
    call_await(TargetFn, BoundThis, BoundArgs);
dispatch_call_await0(Kind, CallSpec, ThisVal) ->
    await(dispatch_fn_call0(Kind, CallSpec, ThisVal)).

dispatch_call_await1(Kind, {Tag, _} = CS, ThisVal, A0)
  when (Kind =:= async orelse Kind =:= async_sync),
       (Tag =:= direct1 orelse Tag =:= direct_this1 orelse Tag =:= direct0 orelse Tag =:= direct2 orelse
        Tag =:= direct3 orelse Tag =:= direct_this0 orelse Tag =:= direct_this2 orelse Tag =:= direct_this3) ->
    case can_inline_async() of
        true ->
            try
                Val = invoke_direct1(CS, ThisVal, A0),
                finish_inline_await_ok(Val)
            catch
                throw:{ts_throw, Err} ->
                    finish_inline_await_throw(Err);
                Class:Reason:Stack ->
                    finish_inline_await_throw(catch_error(Class, Reason, Stack))
            end;
        false ->
            await(dispatch_fn_call1(Kind, CS, ThisVal, A0))
    end;
dispatch_call_await1(Kind, CallSpec, ThisVal, A0)
  when Kind =:= async; Kind =:= async_sync ->
    dispatch_call_await(Kind, CallSpec, ThisVal, [A0]);
dispatch_call_await1(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal, A0) ->
    call_await(TargetFn, BoundThis, BoundArgs ++ [A0]);
dispatch_call_await1(Kind, CallSpec, ThisVal, A0) ->
    await(dispatch_fn_call1(Kind, CallSpec, ThisVal, A0)).

dispatch_call_await2(Kind, {Tag, _} = CS, ThisVal, A0, A1)
  when (Kind =:= async orelse Kind =:= async_sync),
       (Tag =:= direct2 orelse Tag =:= direct_this2 orelse Tag =:= direct0 orelse Tag =:= direct1 orelse
        Tag =:= direct3 orelse Tag =:= direct_this0 orelse Tag =:= direct_this1 orelse Tag =:= direct_this3) ->
    case can_inline_async() of
        true ->
            try
                Val = invoke_direct2(CS, ThisVal, A0, A1),
                finish_inline_await_ok(Val)
            catch
                throw:{ts_throw, Err} ->
                    finish_inline_await_throw(Err);
                Class:Reason:Stack ->
                    finish_inline_await_throw(catch_error(Class, Reason, Stack))
            end;
        false ->
            await(dispatch_fn_call2(Kind, CS, ThisVal, A0, A1))
    end;
dispatch_call_await2(Kind, CallSpec, ThisVal, A0, A1)
  when Kind =:= async; Kind =:= async_sync ->
    dispatch_call_await(Kind, CallSpec, ThisVal, [A0, A1]);
dispatch_call_await2(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal, A0, A1) ->
    call_await(TargetFn, BoundThis, BoundArgs ++ [A0, A1]);
dispatch_call_await2(Kind, CallSpec, ThisVal, A0, A1) ->
    await(dispatch_fn_call2(Kind, CallSpec, ThisVal, A0, A1)).

dispatch_call_await3(Kind, {Tag, _} = CS, ThisVal, A0, A1, A2)
  when (Kind =:= async orelse Kind =:= async_sync),
       (Tag =:= direct3 orelse Tag =:= direct_this3 orelse Tag =:= direct0 orelse Tag =:= direct1 orelse
        Tag =:= direct2 orelse Tag =:= direct_this0 orelse Tag =:= direct_this1 orelse Tag =:= direct_this2) ->
    case can_inline_async() of
        true ->
            try
                Val = invoke_direct3(CS, ThisVal, A0, A1, A2),
                finish_inline_await_ok(Val)
            catch
                throw:{ts_throw, Err} ->
                    finish_inline_await_throw(Err);
                Class:Reason:Stack ->
                    finish_inline_await_throw(catch_error(Class, Reason, Stack))
            end;
        false ->
            await(dispatch_fn_call3(Kind, CS, ThisVal, A0, A1, A2))
    end;
dispatch_call_await3(Kind, CallSpec, ThisVal, A0, A1, A2)
  when Kind =:= async; Kind =:= async_sync ->
    dispatch_call_await(Kind, CallSpec, ThisVal, [A0, A1, A2]);
dispatch_call_await3(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal, A0, A1, A2) ->
    call_await(TargetFn, BoundThis, BoundArgs ++ [A0, A1, A2]);
dispatch_call_await3(Kind, CallSpec, ThisVal, A0, A1, A2) ->
    await(dispatch_fn_call3(Kind, CallSpec, ThisVal, A0, A1, A2)).

%% Fast method lookup helper for `call_method_await*` and `call_method_tail_async*`
resolve_method_val({ts_obj, {lref, Tab, Id}} = Obj, Key) when is_binary(Key) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                #{props := Props} ->
                    case maps:find(Key, Props) of
                        {ok, {v, FnVal}} -> FnVal;
                        _ -> sunbeam_js:get_prop(Obj, Key)
                    end;
                _ ->
                    sunbeam_js:get_prop(Obj, Key)
            end;
        _ ->
            sunbeam_js:get_prop(Obj, Key)
    end;
resolve_method_val(Obj, Key) ->
    sunbeam_js:get_prop(Obj, Key).

call_method_await(Obj, Key, Args) when is_list(Args) ->
    call_await(resolve_method_val(Obj, Key), Obj, Args).

call_method_await0(Obj, Key) ->
    call_await0(resolve_method_val(Obj, Key), Obj).

call_method_await1(Obj, Key, A0) ->
    call_await1(resolve_method_val(Obj, Key), Obj, A0).

call_method_await2(Obj, Key, A0, A1) ->
    call_await2(resolve_method_val(Obj, Key), Obj, A0, A1).

call_method_await3(Obj, Key, A0, A1, A2) ->
    call_await3(resolve_method_val(Obj, Key), Obj, A0, A1, A2).

%% Tail `return callee(args...)` inside an `async` function (outside try/catch/finally/for-of):
%% Inlines `async` / `async_sync` callees without spawning, and returns non-async results as-is!
call_tail_async({ts_fast_fn, Tag, F, _, _}, ThisVal, ArgsList) when is_list(ArgsList) ->
    dispatch_fn_call(regular, {Tag, F}, ThisVal, ArgsList);
call_tail_async({ts_fn, {lref, Tab, Id}}, ThisVal, ArgsList) when is_list(ArgsList) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async(Kind, CallSpec, ThisVal, ArgsList);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, ArgsList);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async({ts_fn, Ref}, ThisVal, ArgsList) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_list(ArgsList) ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_tail_async(Kind, CallSpec, ThisVal, ArgsList);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_tail_async(Kind, CallSpec, ThisVal, ArgsList);
                {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, ArgsList);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_tail_async({ts_fn, Ref}, ThisVal, ArgsList) when is_list(ArgsList) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async(Kind, CallSpec, ThisVal, ArgsList);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, ArgsList);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async(Fn, ThisVal, ArgsList) ->
    call(Fn, ThisVal, ArgsList).

call_tail_async0({ts_fast_fn, Tag, F, _, _}, ThisVal) ->
    dispatch_fn_call0(regular, {Tag, F}, ThisVal);
call_tail_async0({ts_fn, {lref, Tab, Id}}, ThisVal) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async0(Kind, CallSpec, ThisVal);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, []);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async0({ts_fn, Ref}, ThisVal) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_tail_async0(Kind, CallSpec, ThisVal);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_tail_async0(Kind, CallSpec, ThisVal);
                {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, []);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_tail_async0({ts_fn, Ref}, ThisVal) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async0(Kind, CallSpec, ThisVal);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, []);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async0(Fn, ThisVal) ->
    call0(Fn, ThisVal).

call_tail_async1({ts_fast_fn, Tag, F, _, _}, ThisVal, A0) ->
    dispatch_fn_call1(regular, {Tag, F}, ThisVal, A0);
call_tail_async1({ts_fn, {lref, Tab, Id}}, ThisVal, A0) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async1(Kind, CallSpec, ThisVal, A0);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, [A0]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async1({ts_fn, Ref}, ThisVal, A0) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_tail_async1(Kind, CallSpec, ThisVal, A0);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_tail_async1(Kind, CallSpec, ThisVal, A0);
                {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, [A0]);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_tail_async1({ts_fn, Ref}, ThisVal, A0) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async1(Kind, CallSpec, ThisVal, A0);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, [A0]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async1(Fn, ThisVal, A0) ->
    call1(Fn, ThisVal, A0).

call_tail_async2({ts_fast_fn, Tag, F, _, _}, ThisVal, A0, A1) ->
    dispatch_fn_call2(regular, {Tag, F}, ThisVal, A0, A1);
call_tail_async2({ts_fn, {lref, Tab, Id}}, ThisVal, A0, A1) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async2(Kind, CallSpec, ThisVal, A0, A1);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, [A0, A1]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async2({ts_fn, Ref}, ThisVal, A0, A1) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_tail_async2(Kind, CallSpec, ThisVal, A0, A1);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_tail_async2(Kind, CallSpec, ThisVal, A0, A1);
                {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, [A0, A1]);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_tail_async2({ts_fn, Ref}, ThisVal, A0, A1) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async2(Kind, CallSpec, ThisVal, A0, A1);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, [A0, A1]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async2(Fn, ThisVal, A0, A1) ->
    call2(Fn, ThisVal, A0, A1).

call_tail_async3({ts_fast_fn, Tag, F, _, _}, ThisVal, A0, A1, A2) ->
    dispatch_fn_call3(regular, {Tag, F}, ThisVal, A0, A1, A2);
call_tail_async3({ts_fn, {lref, Tab, Id}}, ThisVal, A0, A1, A2) ->
    case resolve_arena_fn(Tab, Id) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async3(Kind, CallSpec, ThisVal, A0, A1, A2);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, [A0, A1, A2]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async3({ts_fn, Ref}, ThisVal, A0, A1, A2) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_fc(Ref) of
        {Kind, CallSpec} ->
            dispatch_call_tail_async3(Kind, CallSpec, ThisVal, A0, A1, A2);
        undefined ->
            case resolve_ets_fn(Ref) of
                {ok, Kind, CallSpec} -> dispatch_call_tail_async3(Kind, CallSpec, ThisVal, A0, A1, A2);
                {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, [A0, A1, A2]);
                error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
            end
    end;
call_tail_async3({ts_fn, Ref}, ThisVal, A0, A1, A2) ->
    case resolve_ets_fn(Ref) of
        {ok, Kind, CallSpec} -> dispatch_call_tail_async3(Kind, CallSpec, ThisVal, A0, A1, A2);
        {entry, Entry} -> dispatch_entry_tail_async(Entry, ThisVal, [A0, A1, A2]);
        error -> throw_js(make_error(<<"TypeError">>, <<"Function reference not found">>))
    end;
call_tail_async3(Fn, ThisVal, A0, A1, A2) ->
    call3(Fn, ThisVal, A0, A1, A2).

dispatch_entry_tail_async(#{kind := Kind, call := CallSpec}, ThisVal, ArgsList) ->
    dispatch_call_tail_async(Kind, CallSpec, ThisVal, ArgsList);
dispatch_entry_tail_async(Entry, ThisVal, ArgsList) ->
    invoke_entry(Entry, ThisVal, ArgsList, false).

dispatch_call_tail_async(Kind, CallSpec, ThisVal, ArgsList)
  when Kind =:= async; Kind =:= async_sync ->
    case can_inline_tail_async() of
        true -> invoke_sync(#{call => CallSpec}, ThisVal, ArgsList);
        false -> dispatch_fn_call(Kind, CallSpec, ThisVal, ArgsList)
    end;
dispatch_call_tail_async(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal, ArgsList) ->
    call_tail_async(TargetFn, BoundThis, BoundArgs ++ ArgsList);
dispatch_call_tail_async(Kind, CallSpec, ThisVal, ArgsList) ->
    dispatch_fn_call(Kind, CallSpec, ThisVal, ArgsList).

dispatch_call_tail_async0(Kind, {Tag, _} = CS, ThisVal)
  when (Kind =:= async orelse Kind =:= async_sync),
       (Tag =:= direct0 orelse Tag =:= direct_this0 orelse Tag =:= direct1 orelse Tag =:= direct2 orelse
        Tag =:= direct3 orelse Tag =:= direct_this1 orelse Tag =:= direct_this2 orelse Tag =:= direct_this3) ->
    case can_inline_tail_async() of
        true -> invoke_direct0(CS, ThisVal);
        false -> dispatch_fn_call0(Kind, CS, ThisVal)
    end;
dispatch_call_tail_async0(Kind, CallSpec, ThisVal)
  when Kind =:= async; Kind =:= async_sync ->
    dispatch_call_tail_async(Kind, CallSpec, ThisVal, []);
dispatch_call_tail_async0(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal) ->
    call_tail_async(TargetFn, BoundThis, BoundArgs);
dispatch_call_tail_async0(Kind, CallSpec, ThisVal) ->
    dispatch_fn_call0(Kind, CallSpec, ThisVal).

dispatch_call_tail_async1(Kind, {Tag, _} = CS, ThisVal, A0)
  when (Kind =:= async orelse Kind =:= async_sync),
       (Tag =:= direct1 orelse Tag =:= direct_this1 orelse Tag =:= direct0 orelse Tag =:= direct2 orelse
        Tag =:= direct3 orelse Tag =:= direct_this0 orelse Tag =:= direct_this2 orelse Tag =:= direct_this3) ->
    case can_inline_tail_async() of
        true -> invoke_direct1(CS, ThisVal, A0);
        false -> dispatch_fn_call1(Kind, CS, ThisVal, A0)
    end;
dispatch_call_tail_async1(Kind, CallSpec, ThisVal, A0)
  when Kind =:= async; Kind =:= async_sync ->
    dispatch_call_tail_async(Kind, CallSpec, ThisVal, [A0]);
dispatch_call_tail_async1(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal, A0) ->
    call_tail_async(TargetFn, BoundThis, BoundArgs ++ [A0]);
dispatch_call_tail_async1(Kind, CallSpec, ThisVal, A0) ->
    dispatch_fn_call1(Kind, CallSpec, ThisVal, A0).

dispatch_call_tail_async2(Kind, {Tag, _} = CS, ThisVal, A0, A1)
  when (Kind =:= async orelse Kind =:= async_sync),
       (Tag =:= direct2 orelse Tag =:= direct_this2 orelse Tag =:= direct0 orelse Tag =:= direct1 orelse
        Tag =:= direct3 orelse Tag =:= direct_this0 orelse Tag =:= direct_this1 orelse Tag =:= direct_this3) ->
    case can_inline_tail_async() of
        true -> invoke_direct2(CS, ThisVal, A0, A1);
        false -> dispatch_fn_call2(Kind, CS, ThisVal, A0, A1)
    end;
dispatch_call_tail_async2(Kind, CallSpec, ThisVal, A0, A1)
  when Kind =:= async; Kind =:= async_sync ->
    dispatch_call_tail_async(Kind, CallSpec, ThisVal, [A0, A1]);
dispatch_call_tail_async2(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal, A0, A1) ->
    call_tail_async(TargetFn, BoundThis, BoundArgs ++ [A0, A1]);
dispatch_call_tail_async2(Kind, CallSpec, ThisVal, A0, A1) ->
    dispatch_fn_call2(Kind, CallSpec, ThisVal, A0, A1).

dispatch_call_tail_async3(Kind, {Tag, _} = CS, ThisVal, A0, A1, A2)
  when (Kind =:= async orelse Kind =:= async_sync),
       (Tag =:= direct3 orelse Tag =:= direct_this3 orelse Tag =:= direct0 orelse Tag =:= direct1 orelse
        Tag =:= direct2 orelse Tag =:= direct_this0 orelse Tag =:= direct_this1 orelse Tag =:= direct_this2) ->
    case can_inline_tail_async() of
        true -> invoke_direct3(CS, ThisVal, A0, A1, A2);
        false -> dispatch_fn_call3(Kind, CS, ThisVal, A0, A1, A2)
    end;
dispatch_call_tail_async3(Kind, CallSpec, ThisVal, A0, A1, A2)
  when Kind =:= async; Kind =:= async_sync ->
    dispatch_call_tail_async(Kind, CallSpec, ThisVal, [A0, A1, A2]);
dispatch_call_tail_async3(_Kind, {bound, TargetFn, BoundThis, BoundArgs}, _ThisVal, A0, A1, A2) ->
    call_tail_async(TargetFn, BoundThis, BoundArgs ++ [A0, A1, A2]);
dispatch_call_tail_async3(Kind, CallSpec, ThisVal, A0, A1, A2) ->
    dispatch_fn_call3(Kind, CallSpec, ThisVal, A0, A1, A2).

call_method_tail_async(Obj, Key, Args) when is_list(Args) ->
    call_tail_async(resolve_method_val(Obj, Key), Obj, Args).

call_method_tail_async0(Obj, Key) ->
    call_tail_async0(resolve_method_val(Obj, Key), Obj).

call_method_tail_async1(Obj, Key, A0) ->
    call_tail_async1(resolve_method_val(Obj, Key), Obj, A0).

call_method_tail_async2(Obj, Key, A0, A1) ->
    call_tail_async2(resolve_method_val(Obj, Key), Obj, A0, A1).

call_method_tail_async3(Obj, Key, A0, A1, A2) ->
    call_tail_async3(resolve_method_val(Obj, Key), Obj, A0, A1, A2).

await_microtask_tick(Val) ->
    case get(sunbeam_in_async_proc) of
        true ->
            Self = self(),
            Tag = make_ref(),
            sunbeam_gc:mark_parked(Val),
            sunbeam_event_loop:async_yield_microtask(Self, fun() ->
                Self ! {sunbeam_tick, Tag}
            end),
            receive
                {sunbeam_tick, Tag} ->
                    sunbeam_gc:mark_active(),
                    Val
            end;
        _ ->
            sunbeam_event_loop:drain_microtasks(),
            Val
    end.

%%====================================================================
%% Generators & Async Generators
%%====================================================================

gen_create(Thunk) when is_function(Thunk, 0) ->
    make_generator(Thunk, false).

async_gen_create(Thunk) when is_function(Thunk, 0) ->
    make_generator(Thunk, true).

make_generator(Thunk, IsAsync) ->
    escape_req_arena(),
    sunbeam_gc:barrier(Thunk),
    AlsEntries = capture_als(),
    Ref = alloc_global_ref(),
    IsPostInit = Ref >= ?POST_INIT_REF_BASE,
    Pid = spawn(fun() ->
        erlang:put(sunbeam_gc_root, Thunk),
        case IsPostInit of
            true ->
                erlang:put(sunbeam_gc_post_init, true),
                erlang:put(sunbeam_gc_pin_esc, true);
            false ->
                ok
        end,
        install_als(AlsEntries),
        gen_proc_start(Thunk, IsPostInit)
    end),
    ProtoKey = case IsAsync of
        true -> async_generator;
        false -> generator
    end,
    Proto = get_state({proto, ProtoKey}, undefined),
    Entry = #{
        type => gen,
        pid => Pid,
        async => IsAsync,
        state => suspended_start,
        props => #{},
        rorder => [],
        proto => Proto,
        extensible => true
    },
    ets:insert(sunbeam_heap, {Ref, Entry}),
    sunbeam_gc:barrier(Entry),
    {ts_gen, Ref}.

gen_proc_start(Thunk, IsPostInit) ->
    sunbeam_gc:mark_quiescent(Thunk),
    receive
        {gen_cmd, Caller, Tag, {next, _InitialArg}} ->
            sunbeam_gc:mark_active(),
            put(sunbeam_gen_caller, {Caller, Tag}),
            case IsPostInit of
                true -> begin_async_arena();
                false -> ok
            end,
            try
                gen_proc_run(Thunk)
            after
                destroy_req_arena()
            end;
        {gen_cmd, Caller, Tag, {return, RetVal}} ->
            Caller ! {gen_res, Tag, {done, RetVal}},
            ok;
        {gen_cmd, Caller, Tag, {throw, ErrVal}} ->
            Caller ! {gen_res, Tag, {error, ErrVal}},
            ok
    end.

gen_proc_run(Thunk) ->
    try Thunk() of
        RetVal ->
            Promoted = promote_async_return_val(RetVal),
            maybe_escape_val(Promoted),
            sunbeam_gc:barrier(Promoted),
            {Caller, Tag} = get(sunbeam_gen_caller),
            Caller ! {gen_res, Tag, {done, Promoted}}
    catch
        throw:{ts_gen_return, GenRetVal} ->
            Promoted1 = promote_async_return_val(GenRetVal),
            maybe_escape_val(Promoted1),
            sunbeam_gc:barrier(Promoted1),
            {Caller1, Tag1} = get(sunbeam_gen_caller),
            Caller1 ! {gen_res, Tag1, {done, Promoted1}};
        throw:{ts_throw, ErrVal} ->
            Promoted2 = promote_async_return_val(ErrVal),
            maybe_escape_val(Promoted2),
            sunbeam_gc:barrier(Promoted2),
            {Caller2, Tag2} = get(sunbeam_gen_caller),
            Caller2 ! {gen_res, Tag2, {error, Promoted2}};
        Class:Reason:Stack ->
            Caught = catch_error(Class, Reason, Stack),
            Promoted3 = promote_async_return_val(Caught),
            maybe_escape_val(Promoted3),
            sunbeam_gc:barrier(Promoted3),
            {Caller3, Tag3} = get(sunbeam_gen_caller),
            Caller3 ! {gen_res, Tag3, {error, Promoted3}}
    end.

gen_yield(Val) ->
    case get(sunbeam_gen_caller) of
        {Caller, Tag} ->
            maybe_escape_val(Val),
            sunbeam_gc:barrier(Val),
            Caller ! {gen_res, Tag, {yield, Val}},
            case erlang:get(sunbeam_gc_post_init) of
                true -> sunbeam_gc:mark_parked(Val);
                _ -> sunbeam_gc:mark_quiescent(Val)
            end,
            receive
                {gen_cmd, NextCaller, NextTag, {next, Arg}} ->
                    sunbeam_gc:mark_active(),
                    erlang:put(sunbeam_gc_last_arg, Arg),
                    put(sunbeam_gen_caller, {NextCaller, NextTag}),
                    Arg;
                {gen_cmd, NextCaller, NextTag, {return, RetVal}} ->
                    sunbeam_gc:mark_active(),
                    put(sunbeam_gen_caller, {NextCaller, NextTag}),
                    erlang:throw({ts_gen_return, RetVal});
                {gen_cmd, NextCaller, NextTag, {throw, ErrVal}} ->
                    sunbeam_gc:mark_active(),
                    put(sunbeam_gen_caller, {NextCaller, NextTag}),
                    throw_js(ErrVal)
            end;
        undefined ->
            throw_js(make_error(<<"TypeError">>, <<"yield called outside of generator">>))
    end.

gen_yield_star(Iterable) ->
    Iter = sunbeam_js:get_iterator(Iterable),
    gen_yield_star_loop(Iter, undefined).

gen_yield_star_loop(Iter, SentVal) ->
    case sunbeam_js:iter_next_with_arg(Iter, SentVal) of
        {more, Val} ->
            NextSent = try
                gen_yield(Val)
            catch
                throw:{ts_gen_return, RetVal} ->
                    sunbeam_js:iter_close(Iter),
                    erlang:throw({ts_gen_return, RetVal})
            end,
            gen_yield_star_loop(Iter, NextSent);
        {done, RetVal} ->
            RetVal;
        done ->
            undefined
    end.

gen_next({ts_gen, Ref}, Arg) ->
    gen_send_cmd(Ref, {next, Arg}).

gen_return({ts_gen, Ref}, Val) ->
    gen_send_cmd(Ref, {return, Val}).

gen_throw({ts_gen, Ref}, Err) ->
    gen_send_cmd(Ref, {throw, Err}).

gen_send_cmd(Ref, Cmd) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{async := true} = Entry}] ->
            async_spawn(fun() -> gen_send_cmd_sync(Ref, Entry, Cmd) end);
        [{Ref, Entry}] ->
            gen_send_cmd_sync(Ref, Entry, Cmd);
        [] ->
            throw_js(make_error(<<"TypeError">>, <<"Invalid generator">>))
    end.

gen_send_cmd_sync(_Ref, #{state := completed}, {next, _}) ->
    make_iter_result(undefined, true);
gen_send_cmd_sync(_Ref, #{state := completed}, {return, Val}) ->
    make_iter_result(Val, true);
gen_send_cmd_sync(_Ref, #{state := completed}, {throw, Err}) ->
    throw_js(Err);
gen_send_cmd_sync(Ref, #{pid := Pid} = Entry, Cmd) ->
    case is_process_alive(Pid) of
        false ->
            ets:insert(sunbeam_heap, {Ref, Entry#{state => completed}}),
            gen_send_cmd_sync(Ref, Entry#{state => completed}, Cmd);
        true ->
            maybe_escape_val(Cmd),
            sunbeam_gc:barrier(Cmd),
            Tag = make_ref(),
            MRef = erlang:monitor(process, Pid),
            Pid ! {gen_cmd, self(), Tag, Cmd},
            receive
                {gen_res, Tag, {yield, Val}} ->
                    erlang:demonitor(MRef, [flush]),
                    ets:insert(sunbeam_heap, {Ref, Entry#{state => suspended_yield}}),
                    make_iter_result(Val, false);
                {gen_res, Tag, {done, Val}} ->
                    erlang:demonitor(MRef, [flush]),
                    ets:insert(sunbeam_heap, {Ref, Entry#{state => completed}}),
                    make_iter_result(Val, true);
                {gen_res, Tag, {error, Err}} ->
                    erlang:demonitor(MRef, [flush]),
                    ets:insert(sunbeam_heap, {Ref, Entry#{state => completed}}),
                    throw_js(Err);
                {'DOWN', MRef, process, Pid, _Reason} ->
                    ets:insert(sunbeam_heap, {Ref, Entry#{state => completed}}),
                    make_iter_result(undefined, true)
            end
    end.

make_iter_result(Val, Done) ->
    sunbeam_js:new_object([{<<"value">>, Val}, {<<"done">>, Done}]).
