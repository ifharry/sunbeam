%%%-------------------------------------------------------------------
%%% @doc Concurrent, Epoch-Safe SATB ETS Garbage Collector for sunbeam.
%%%
%%% Reclaims unreachable post-init JS objects (Ref >= ?POST_INIT_REF_BASE)
%%% and escaped request/async arena entries (`sunbeam_arena_esc` 16 shards)
%%% across:
%%%   - `sunbeam_heap`, `sunbeam_props`, `sunbeam_arr_len`,
%%%     `sunbeam_arr_elems`, `sunbeam_fn_call`
%%%   - `sunbeam_arena_esc` + 15 `sunbeam_arena_esc_shard` tables
%%%   - `sunbeam_node_state` (dependent per-object entries)
%%%   - `sunbeam_state` (`{fast_fn_side, Fn}` entries for dead closures)
%%%   - Ephemeron cleanup of dead keys/targets in `WeakMap`, `WeakSet`,
%%%     `WeakRef`, and `FinalizationRegistry`
%%%
%%% Soundness invariants (zero use-after-free on BEAM without STW):
%%%   1. Allocation cutoff: only refs < CutoffRef (and esc IDs < CutoffEsc)
%%%      taken AFTER enabling the SATB write barrier are sweep candidates.
%%%   2. Combined SATB barrier (OldVal + NewVal): while `gc_marking = 1`,
%%%      mutators record overwritten/inserted values in `sunbeam_gc_satb`
%%%      using Dekker ordering (write ETS, then check `gc_marking`).
%%%      When `gc_marking = 0` (idle), hot-path overhead is 1 L1 atomic read.
%%%   3. Quiescent/Parked process safety:
%%%      - Quiescent processes mirror loop-held JS roots in `sunbeam_gc_roots`.
%%%      - Active turns are awaited until they exit, quiesce, or park.
%%%      - Long-parked processes (e.g. `await` on slow I/O / Workflow sleep)
%%%        record `{parked, QSeq, ParkRef, ParkEsc}` before `receive`, so GC
%%%        protects `<= MaxParkRef` while STILL reclaiming all newer requests
%%%        in `(MaxParkRef, CutoffRef)` immediately!
%%%      - If any non-parked process fails to quiesce within the wait budget,
%%%        sweep is aborted cleanly (zero STW, zero UAF).
%%%-------------------------------------------------------------------
-module(sunbeam_gc).
-behaviour(gen_server).

-define(POST_INIT_REF_BASE, 1099511627776).

-define(IS_HEAP_TAG(T),
    (T =:= ts_obj orelse T =:= ts_arr orelse T =:= ts_fn orelse T =:= ts_cell orelse
     T =:= ts_promise orelse T =:= ts_map orelse T =:= ts_set orelse T =:= ts_err orelse
     T =:= ts_regexp orelse T =:= ts_buf orelse T =:= ts_typed_arr orelse T =:= ts_date orelse
     T =:= ts_proxy orelse T =:= ts_gen)).

-define(PT_ATOMICS, {sunbeam_pt, gc_atomics}).
-define(SATB_TAB, sunbeam_gc_satb).
-define(REM_TAB, sunbeam_gc_rem).

%% Atomics slot indices
-define(GC_MARKING, 1).
-define(GC_EPOCH, 2).
-define(GC_ENABLED, 3).
-define(GC_RUNS, 4).
-define(GC_FREED_HEAP, 5).
-define(GC_FREED_ESC, 6).
-define(GC_LAST_MS, 7).
-define(GC_LAST_LIVE_HEAP, 8).

%% Auto-trigger thresholds & tick interval
-define(TICK_MS, 250).
-define(HEAP_DELTA_TRIGGER, 12000).
-define(ESC_SIZE_TRIGGER, 24000).
-define(PROPS_DELTA_TRIGGER, 24000).
-define(AUTO_WAIT_BUDGET_MS, 100).
-define(SYNC_WAIT_BUDGET_MS, 300).

%% Public API
-export([
    ensure_started/0,
    reset/0,
    collect/0,
    collect/1,
    stats/0,
    set_enabled/1,
    is_marking/0,
    mark_quiescent/1,
    mark_active/0,
    mark_parked/1,
    pin_esc_base/1,
    remember/1,
    barrier/1,
    barrier_write/2,
    barrier_ets_old/2,
    barrier_rows/1
]).

%% gen_server callbacks
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-record(gc_state, {
    baseline_heap = 0 :: non_neg_integer(),
    baseline_props = 0 :: non_neg_integer(),
    last_stats = #{} :: map()
}).

%%====================================================================
%% Public API
%%====================================================================

ensure_started() ->
    case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined ->
            start_server();
        _ ->
            case whereis(?MODULE) of
                undefined -> start_server();
                _ -> ok
            end
    end.

start_server() ->
    case gen_server:start({local, ?MODULE}, ?MODULE, [], []) of
        {ok, _Pid} -> ok;
        {error, {already_started, _Pid}} -> ok
    end.

reset() ->
    ensure_started(),
    gen_server:call(?MODULE, reset, 10000).

collect() ->
    collect(#{}).

collect(Opts) when is_map(Opts) ->
    ensure_started(),
    gen_server:call(?MODULE, {collect, self(), Opts}, 30000).

stats() ->
    case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined ->
            #{runs => 0, freed_heap => 0, freed_esc => 0, last_ms => 0, marking => false};
        A ->
            #{
                runs => atomics:get(A, ?GC_RUNS),
                freed_heap => atomics:get(A, ?GC_FREED_HEAP),
                freed_esc => atomics:get(A, ?GC_FREED_ESC),
                last_ms => atomics:get(A, ?GC_LAST_MS),
                last_live_heap => atomics:get(A, ?GC_LAST_LIVE_HEAP),
                marking => atomics:get(A, ?GC_MARKING) =:= 1,
                enabled => atomics:get(A, ?GC_ENABLED) =:= 1
            }
    end.

set_enabled(Bool) when is_boolean(Bool) ->
    ensure_started(),
    A = persistent_term:get(?PT_ATOMICS),
    atomics:put(A, ?GC_ENABLED, case Bool of true -> 1; false -> 0 end),
    ok.

%%====================================================================
%% Hot-Path Process Quiescence & Write Barriers (Zero-Lock, ~5-15ns)
%%====================================================================

-compile({inline, [is_marking/0, mark_quiescent/1, mark_active/0, remember/1, barrier/1, barrier_write/2]}).

is_marking() ->
    case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined -> false;
        A -> atomics:get(A, ?GC_MARKING) =:= 1
    end.

mark_quiescent(Roots) ->
    QSeq = case erlang:get(sunbeam_gc_qseq) of
        undefined -> 1;
        N -> N + 1
    end,
    erlang:put(sunbeam_gc_qseq, QSeq),
    erlang:put(sunbeam_gc_roots, Roots),
    erlang:put(sunbeam_gc_q, {quiescent, QSeq}),
    ok.

mark_active() ->
    QSeq = case erlang:get(sunbeam_gc_qseq) of
        undefined -> 1;
        N -> N
    end,
    erlang:put(sunbeam_gc_q, {active, QSeq}),
    ok.

mark_parked(ExtraRoot) ->
    QSeq = case erlang:get(sunbeam_gc_qseq) of
        undefined -> 1;
        N -> N
    end,
    erlang:put(sunbeam_gc_park_root, ExtraRoot),
    U = erlang:unique_integer([positive, monotonic]),
    Base = persistent_term:get(sunbeam_ref_base, 0),
    erlang:put(sunbeam_gc_q, {parked, QSeq, U + Base, U bsl 20}),
    ok.

pin_esc_base(Base) when is_integer(Base) ->
    case erlang:get(sunbeam_gc_pinned_bases) of
        undefined -> erlang:put(sunbeam_gc_pinned_bases, [Base]);
        List -> erlang:put(sunbeam_gc_pinned_bases, [Base | List])
    end,
    ok.

remember(Ref) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case persistent_term:get(sunbeam_ref_base, 0) of
        ?POST_INIT_REF_BASE ->
            try
                case ets:member(?REM_TAB, Ref) of
                    true -> ok;
                    false -> ets:insert(?REM_TAB, {Ref}), ok
                end
            catch error:badarg -> ok
            end;
        _ ->
            ok
    end;
remember(_) ->
    ok.

barrier_write(_Ref, Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    ok;
barrier_write(Ref, Val) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case erlang:get(sunbeam_init_phase) of
        true ->
            case persistent_term:get(sunbeam_ref_base, 0) =:= ?POST_INIT_REF_BASE
                 andalso term_has_post_init_ref(Val) of
                true -> remember(Ref);
                false -> ok
            end;
        _ ->
            remember(Ref)
    end,
    barrier(Val);
barrier_write(_Ref, Val) ->
    barrier(Val).

barrier(Val) when is_integer(Val); is_float(Val); is_binary(Val); is_atom(Val) ->
    ok;
barrier(Val) ->
    case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined -> ok;
        A ->
            case atomics:get(A, ?GC_MARKING) of
                0 -> ok;
                1 -> record_barrier_term(Val)
            end
    end.

barrier_ets_old(Tab, Key) ->
    case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined -> ok;
        A ->
            case atomics:get(A, ?GC_MARKING) of
                0 -> ok;
                1 ->
                    try ets:lookup(Tab, Key) of
                        [] -> ok;
                        Rows -> lists:foreach(fun record_barrier_term/1, Rows)
                    catch error:badarg -> ok
                    end
            end
    end.

barrier_rows([]) ->
    ok;
barrier_rows(Rows) ->
    case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined -> ok;
        A ->
            case atomics:get(A, ?GC_MARKING) of
                0 -> ok;
                1 -> lists:foreach(fun record_barrier_term/1, Rows)
            end
    end.

record_barrier_term(T) when is_integer(T); is_float(T); is_binary(T); is_atom(T) ->
    ok;
record_barrier_term({ts_bigint, _}) ->
    ok;
record_barrier_term({ts_num, _}) ->
    ok;
record_barrier_term({ts_sym, _, _}) ->
    ok;
record_barrier_term({Tag, Ref}) when ?IS_HEAP_TAG(Tag), is_integer(Ref), Ref >= ?POST_INIT_REF_BASE ->
    try ets:insert(?SATB_TAB, {{ref, Ref}}) catch error:badarg -> ok end,
    ok;
record_barrier_term({Tag, {lref, {esc, Base}, Id}}) when ?IS_HEAP_TAG(Tag), is_integer(Base), is_integer(Id) ->
    try ets:insert(?SATB_TAB, {{esc, Base, Id}}) catch error:badarg -> ok end,
    ok;
record_barrier_term({lref, {esc, Base}, Id}) when is_integer(Base), is_integer(Id) ->
    try ets:insert(?SATB_TAB, {{esc, Base, Id}}) catch error:badarg -> ok end,
    ok;
record_barrier_term({ts_fast_fn, _, DirectFun, _, _} = Fn) when is_function(DirectFun) ->
    try ets:insert(?SATB_TAB, {{fast_fn, Fn}}) catch error:badarg -> ok end,
    record_barrier_fun(DirectFun);
record_barrier_term(Fun) when is_function(Fun) ->
    record_barrier_fun(Fun);
record_barrier_term(List) when is_list(List) ->
    record_barrier_list(List);
record_barrier_term(Map) when is_map(Map) ->
    case Map of
        #{buf_ref := BRef} -> record_barrier_bare_ref(BRef);
        _ -> ok
    end,
    case Map of
        #{underlying := URef} -> record_barrier_bare_ref(URef);
        _ -> ok
    end,
    record_barrier_map_iter(maps:next(maps:iterator(Map)));
record_barrier_term(Tuple) when is_tuple(Tuple) ->
    record_barrier_tuple(Tuple, tuple_size(Tuple));
record_barrier_term(_) ->
    ok.

record_barrier_bare_ref(Ref) when is_integer(Ref), Ref >= ?POST_INIT_REF_BASE ->
    try ets:insert(?SATB_TAB, {{ref, Ref}}) catch error:badarg -> ok end,
    ok;
record_barrier_bare_ref({lref, {esc, Base}, Id}) when is_integer(Base), is_integer(Id) ->
    try ets:insert(?SATB_TAB, {{esc, Base, Id}}) catch error:badarg -> ok end,
    ok;
record_barrier_bare_ref(_) ->
    ok.

record_barrier_fun(Fun) ->
    case erlang:fun_info(Fun, env) of
        {env, []} -> ok;
        {env, Env} -> record_barrier_list(Env);
        _ -> ok
    end.

record_barrier_list([]) ->
    ok;
record_barrier_list([H | T]) ->
    record_barrier_term(H),
    record_barrier_list(T);
record_barrier_list(ImproperTail) ->
    record_barrier_term(ImproperTail).

record_barrier_tuple(_T, 0) ->
    ok;
record_barrier_tuple(T, I) ->
    record_barrier_term(element(I, T)),
    record_barrier_tuple(T, I - 1).

record_barrier_map_iter(none) ->
    ok;
record_barrier_map_iter({K, V, Iter}) ->
    record_barrier_term(K),
    record_barrier_term(V),
    record_barrier_map_iter(maps:next(Iter)).

%%====================================================================
%% gen_server Callbacks
%%====================================================================

init([]) ->
    case ets:info(?SATB_TAB) of
        undefined ->
            ets:new(?SATB_TAB, [
                named_table, public, set,
                {write_concurrency, auto},
                {decentralized_counters, true}
            ]);
        _ ->
            ok
    end,
    case ets:info(?REM_TAB) of
        undefined ->
            ets:new(?REM_TAB, [
                named_table, public, set,
                {read_concurrency, true},
                {write_concurrency, auto},
                {decentralized_counters, true}
            ]);
        _ ->
            ok
    end,
    A = case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined ->
            A0 = atomics:new(8, [{signed, false}]),
            atomics:put(A0, ?GC_ENABLED, 1),
            persistent_term:put(?PT_ATOMICS, A0),
            A0;
        Existing ->
            atomics:put(Existing, ?GC_MARKING, 0),
            atomics:put(Existing, ?GC_ENABLED, 1),
            Existing
    end,
    _ = A,
    erlang:send_after(?TICK_MS, self(), gc_tick),
    {ok, #gc_state{}}.

handle_call(reset, _From, _State) ->
    A = case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined ->
            A0 = atomics:new(8, [{signed, false}]),
            atomics:put(A0, ?GC_ENABLED, 1),
            persistent_term:put(?PT_ATOMICS, A0),
            A0;
        Existing ->
            Existing
    end,
    atomics:put(A, ?GC_MARKING, 0),
    atomics:put(A, ?GC_RUNS, 0),
    atomics:put(A, ?GC_FREED_HEAP, 0),
    atomics:put(A, ?GC_FREED_ESC, 0),
    atomics:put(A, ?GC_LAST_MS, 0),
    atomics:put(A, ?GC_LAST_LIVE_HEAP, 0),
    ets:delete_all_objects(?SATB_TAB),
    ets:delete_all_objects(?REM_TAB),
    erlang:erase(gc_pt_sig),
    erlang:erase(gc_pt_always),
    erlang:erase(gc_pt_dirty),
    {reply, ok, #gc_state{}};

handle_call({collect, CallerPid, Opts}, _From, State) ->
    WaitMs = maps:get(wait_ms, Opts, ?SYNC_WAIT_BUDGET_MS),
    Excl = [CallerPid | maps:get(exclude, Opts, [])],
    Res = run_gc_cycle(Excl, WaitMs),
    State1 = update_baselines(State, Res),
    {reply, Res, State1};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(gc_tick, State) ->
    State1 = maybe_auto_gc(State),
    erlang:send_after(?TICK_MS, self(), gc_tick),
    {noreply, State1};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined -> ok;
        A -> atomics:put(A, ?GC_MARKING, 0)
    end,
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%====================================================================
%% Auto-Trigger Logic
%%====================================================================

maybe_auto_gc(State = #gc_state{baseline_heap = BaseHeap, baseline_props = BaseProps}) ->
    case persistent_term:get(sunbeam_ref_base, 0) of
        ?POST_INIT_REF_BASE ->
            A = persistent_term:get(?PT_ATOMICS),
            case atomics:get(A, ?GC_ENABLED) of
                0 ->
                    State;
                1 ->
                    HeapSz = safe_ets_size(sunbeam_heap),
                    PropsSz = safe_ets_size(sunbeam_props),
                    EscSz = sum_esc_sizes(),
                    EffBaseHeap = case BaseHeap of 0 -> HeapSz; _ -> BaseHeap end,
                    EffBaseProps = case BaseProps of 0 -> PropsSz; _ -> BaseProps end,
                    NeedGc = (HeapSz - EffBaseHeap >= ?HEAP_DELTA_TRIGGER)
                             orelse (EscSz >= ?ESC_SIZE_TRIGGER)
                             orelse (PropsSz - EffBaseProps >= ?PROPS_DELTA_TRIGGER),
                    case NeedGc of
                        true ->
                            Res = run_gc_cycle([], ?AUTO_WAIT_BUDGET_MS),
                            update_baselines(State#gc_state{
                                baseline_heap = EffBaseHeap,
                                baseline_props = EffBaseProps
                            }, Res);
                        false ->
                            State#gc_state{
                                baseline_heap = min(EffBaseHeap, HeapSz),
                                baseline_props = min(EffBaseProps, PropsSz)
                            }
                    end
            end;
        _ ->
            State
    end.

update_baselines(State, #{ok := true} = Res) ->
    State#gc_state{
        baseline_heap = safe_ets_size(sunbeam_heap),
        baseline_props = safe_ets_size(sunbeam_props),
        last_stats = Res
    };
update_baselines(State, Res) ->
    State#gc_state{last_stats = Res}.

safe_ets_size(Tab) ->
    case ets:info(Tab, size) of
        I when is_integer(I) -> I;
        _ -> 0
    end.

get_esc_shards() ->
    case persistent_term:get({sunbeam_pt, arena_esc_shards}, undefined) of
        undefined -> [sunbeam_arena_esc];
        Tuple -> tuple_to_list(Tuple)
    end.

sum_esc_sizes() ->
    lists:foldl(fun(T, Acc) -> Acc + safe_ets_size(T) end, 0, get_esc_shards()).

%%====================================================================
%% Core Concurrent Epoch-Safe SATB Mark-Sweep Cycle
%%====================================================================

-record(mark, {
    cutoff_ref :: integer(),
    cutoff_esc :: integer(),
    marked_heap :: ets:tid(),
    marked_esc :: ets:tid(),
    work_heap = [] :: [integer()],
    work_esc = [] :: [{integer(), integer()}],
    live_fast_fns = #{} :: #{term() => true},
    fast_fn_side = #{} :: #{term() => term()},
    node_deps_heap = #{} :: #{integer() => [{term(), term()}]},
    node_deps_esc = #{} :: #{integer() => [{term(), term()}]},
    esc_node_deps = #{} :: #{integer() => [term()]},
    weak_maps = [] :: [integer() | {esc, integer(), integer()}],
    weak_sets = [] :: [integer() | {esc, integer(), integer()}],
    weak_refs = [] :: [integer() | {esc, integer(), integer()}],
    fin_regs = [] :: [integer() | {esc, integer(), integer()}],
    large_arrs = #{} :: #{integer() => true},
    large_esc_arrs = #{} :: #{integer() => term()},
    pinned_bases = #{} :: #{integer() => true}
}).

run_gc_cycle(ExcludePids, WaitBudgetMs) ->
    T0 = erlang:monotonic_time(millisecond),
    A = persistent_term:get(?PT_ATOMICS),
    ets:delete_all_objects(?SATB_TAB),
    %% 1. Enable SATB write barrier FIRST (Dekker ordering with mutators).
    atomics:put(A, ?GC_MARKING, 1),
    _ = atomics:add_get(A, ?GC_EPOCH, 1),
    MarkHeapTab = ets:new(sunbeam_gc_mark_heap, [set, private]),
    MarkEscTab = ets:new(sunbeam_gc_mark_esc, [set, private]),
    try
        do_gc_cycle(T0, A, MarkHeapTab, MarkEscTab, ExcludePids, WaitBudgetMs)
    catch
        Class:Reason:Stack ->
            atomics:put(A, ?GC_MARKING, 0),
            ets:delete_all_objects(?SATB_TAB),
            #{ok => false, reason => {gc_error, Class, Reason, lists:sublist(Stack, 5)}}
    after
        try ets:delete(MarkHeapTab) catch error:badarg -> ok end,
        try ets:delete(MarkEscTab) catch error:badarg -> ok end
    end.

do_gc_cycle(T0, A, MarkHeapTab, MarkEscTab, ExcludePids, WaitBudgetMs) ->
    RefBase = persistent_term:get(sunbeam_ref_base, 0),
    U = erlang:unique_integer([positive, monotonic]),
    CutoffRef = case RefBase of
        ?POST_INIT_REF_BASE -> U + ?POST_INIT_REF_BASE;
        _ -> ?POST_INIT_REF_BASE
    end,
    CutoffEsc = U bsl 20,

    %% 2. Snapshot all live processes & classify quiescent / parked / active.
    ExclSet = maps:from_list([{P, true} || P <- [self() | ExcludePids]]),
    {WaitProcs0, MaxParkRef0, MaxParkEsc0, ProcRoots, PinnedBases0} =
        snapshot_processes(ExclSet),

    %% 3. Index dependent rows in sunbeam_node_state, sunbeam_state, and esc shards.
    {NodeDepsHeap, NodeDepsEsc, NodeRootTerms} = index_node_state(),
    {FastFnSide, StateRootTerms} = index_sunbeam_state(),
    EscNodeDeps = index_esc_node_deps(),

    M0 = #mark{
        cutoff_ref = CutoffRef,
        cutoff_esc = CutoffEsc,
        marked_heap = MarkHeapTab,
        marked_esc = MarkEscTab,
        fast_fn_side = FastFnSide,
        node_deps_heap = NodeDepsHeap,
        node_deps_esc = NodeDepsEsc,
        esc_node_deps = EscNodeDeps,
        pinned_bases = PinnedBases0
    },

    %% 4. Scan ALL root sources!
    M1 = extract_term(ProcRoots, M0),
    M2 = extract_term(NodeRootTerms, M1),
    M3 = extract_term(StateRootTerms, M2),
    M4 = scan_pinned_bases(M3),
    M5 = scan_persistent_terms(M4),
    M6 = scan_remembered_preinit(M5),
    M7 = scan_other_ets_tables(M6),
    M8 = drain_worklist(M7),
    M9 = scan_large_arr_elems(M8),
    M12 = drain_worklist(M9),

    %% 5. Wait for in-flight active processes from Procs0 to exit or quiesce.
    case wait_for_quiescence(WaitProcs0, MaxParkRef0, MaxParkEsc0, CutoffRef, CutoffEsc, WaitBudgetMs) of
        {timeout, StillActive} ->
            atomics:put(A, ?GC_MARKING, 0),
            ets:delete_all_objects(?SATB_TAB),
            ActiveInfo = [{P, Q, (try process_info(P, current_function) catch _:_ -> dead end)}
                          || {P, Q} <- lists:sublist(StillActive, 5)],
            #{ok => false, reason => active_procs_timeout, active => ActiveInfo};
        {ok, MaxParkRef, MaxParkEsc} ->
            SafeMinRef = max(?POST_INIT_REF_BASE, MaxParkRef + 1),
            SafeMinEsc = max(1, MaxParkEsc + 1),

            %% 6. Final SATB drain + ephemeron fixpoint while barrier is still ON.
            M13 = drain_satb_and_ephemerons(M12, SafeMinRef, SafeMinEsc),
            %% Drain once more to catch any last concurrent barrier writes.
            M14 = drain_satb_and_ephemerons(M13, SafeMinRef, SafeMinEsc),

            %% 7. Turn OFF write barrier before sweeping.
            atomics:put(A, ?GC_MARKING, 0),
            ets:delete_all_objects(?SATB_TAB),

            %% 8. Sweep unreachable refs in [SafeMinRef, CutoffRef) & [SafeMinEsc, CutoffEsc).
            SweepRes = sweep_all(M14, SafeMinRef, CutoffRef, SafeMinEsc, CutoffEsc),

            LiveHeap = ets:info(MarkHeapTab, size),
            LiveEsc = ets:info(MarkEscTab, size),
            ElapsedMs = max(0, erlang:monotonic_time(millisecond) - T0),
            FreedHeap = maps:get(freed_heap, SweepRes, 0),
            FreedEsc = maps:get(freed_esc, SweepRes, 0),
            _ = atomics:add_get(A, ?GC_RUNS, 1),
            _ = atomics:add_get(A, ?GC_FREED_HEAP, FreedHeap),
            _ = atomics:add_get(A, ?GC_FREED_ESC, FreedEsc),
            atomics:put(A, ?GC_LAST_MS, ElapsedMs),
            atomics:put(A, ?GC_LAST_LIVE_HEAP, LiveHeap),

            SweepRes#{
                ok => true,
                duration_ms => ElapsedMs,
                live_post_init_heap => LiveHeap,
                live_esc => LiveEsc,
                safe_min_ref => SafeMinRef,
                cutoff_ref => CutoffRef,
                safe_min_esc => SafeMinEsc,
                cutoff_esc => CutoffEsc
            }
    end.

%%====================================================================
%% Process Classification & Quiescence Waiting
%%====================================================================

snapshot_processes(ExclSet) ->
    snapshot_processes(erlang:processes(), ExclSet, [], 0, 0, [], #{}).

snapshot_processes([], _ExclSet, WaitAcc, MaxPR, MaxPE, RootsAcc, PinnedAcc) ->
    {WaitAcc, MaxPR, MaxPE, RootsAcc, PinnedAcc};
snapshot_processes([Pid | Rest], ExclSet, WaitAcc, MaxPR, MaxPE, RootsAcc, PinnedAcc) ->
    case maps:is_key(Pid, ExclSet) of
        true ->
            snapshot_processes(Rest, ExclSet, WaitAcc, MaxPR, MaxPE, RootsAcc, PinnedAcc);
        false ->
            case erlang:process_info(Pid, [registered_name, initial_call, current_function, dictionary, messages]) of
                undefined ->
                    snapshot_processes(Rest, ExclSet, WaitAcc, MaxPR, MaxPE, RootsAcc, PinnedAcc);
                Info ->
                    RegName = proplists:get_value(registered_name, Info, []),
                    InitCall = proplists:get_value(initial_call, Info, undefined),
                    CurFn = proplists:get_value(current_function, Info, undefined),
                    Dict = proplists:get_value(dictionary, Info, []),
                    Msgs = proplists:get_value(messages, Info, []),
                    case is_pure_system_proc(RegName, InitCall, CurFn, Dict) of
                        true ->
                            snapshot_processes(Rest, ExclSet, WaitAcc, MaxPR, MaxPE, RootsAcc, PinnedAcc);
                        false ->
                            RootsAcc1 = [Dict, Msgs | RootsAcc],
                            PinnedAcc1 = collect_pinned_bases(Dict, PinnedAcc),
                            case lists:keyfind(sunbeam_gc_q, 1, Dict) of
                                {sunbeam_gc_q, {quiescent, _QSeq}} ->
                                    snapshot_processes(Rest, ExclSet, WaitAcc, MaxPR, MaxPE, RootsAcc1, PinnedAcc1);
                                {sunbeam_gc_q, {parked, _QSeq, PR, PE}} ->
                                    snapshot_processes(Rest, ExclSet, WaitAcc, max(MaxPR, PR), max(MaxPE, PE), RootsAcc1, PinnedAcc1);
                                {sunbeam_gc_q, {active, QSeq}} ->
                                    snapshot_processes(Rest, ExclSet, [{Pid, QSeq} | WaitAcc], MaxPR, MaxPE, RootsAcc1, PinnedAcc1);
                                false ->
                                    case is_safe_untagged_proc(CurFn, Dict) of
                                        true ->
                                            snapshot_processes(Rest, ExclSet, WaitAcc, MaxPR, MaxPE, RootsAcc1, PinnedAcc1);
                                        false ->
                                            snapshot_processes(Rest, ExclSet, [{Pid, untagged} | WaitAcc], MaxPR, MaxPE, RootsAcc1, PinnedAcc1)
                                    end
                            end
                    end
            end
    end.

collect_pinned_bases(Dict, Acc) ->
    case lists:keyfind(sunbeam_gc_pinned_bases, 1, Dict) of
        {sunbeam_gc_pinned_bases, Bases} when is_list(Bases) ->
            lists:foldl(fun(B, M) -> M#{B => true} end, Acc, Bases);
        _ ->
            Acc
    end.

is_pure_system_proc(RegName, InitCall, CurFn, Dict) ->
    is_pure_system_reg(RegName)
        orelse is_pure_system_init(InitCall)
        orelse is_pure_system_cur(CurFn, Dict).

is_pure_system_init({Mod, _Fun, _Arity}) ->
    case Mod of
        erl_init -> true;
        erts_code_purger -> true;
        erts_literal_area_collector -> true;
        erts_dirty_process_signal_handler -> true;
        erts_trace_cleaner -> true;
        prim_file -> true;
        socket_registry -> true;
        application_master -> true;
        inet_tcp_dist -> true;
        inet_gethost_native -> true;
        net_kernel -> true;
        eunit_server -> true;
        eunit_tty -> true;
        eunit_data -> true;
        eunit_listener -> true;
        eunit_serial -> true;
        erpc -> true;
        _ -> false
    end;
is_pure_system_init(_) ->
    false.

is_pure_system_reg(RegName) when is_atom(RegName), RegName =/= [] ->
    case RegName of
        init -> true;
        erts_code_purger -> true;
        socket_registry -> true;
        erl_prim_loader -> true;
        logger -> true;
        application_controller -> true;
        kernel_sup -> true;
        code_server -> true;
        standard_error_sup -> true;
        standard_error -> true;
        file_server_2 -> true;
        standard_error_writer -> true;
        inet_db -> true;
        rex -> true;
        global_name_server -> true;
        net_sup -> true;
        erl_epmd -> true;
        auth -> true;
        net_kernel -> true;
        global_group -> true;
        global_group_check -> true;
        erl_signal_server -> true;
        user_drv -> true;
        user_drv_writer -> true;
        user_drv_reader -> true;
        user -> true;
        logger_sup -> true;
        logger_handler_watcher -> true;
        logger_proxy -> true;
        kernel_refc -> true;
        kernel_safe_sup -> true;
        logger_std_h_default -> true;
        pg -> true;
        ssl_manager -> true;
        ssl_sup -> true;
        crypto -> true;
        public_key -> true;
        inets_sup -> true;
        httpc_manager -> true;
        sunbeam_ets_owner -> true;
        sunbeam_const_mgr -> true;
        sunbeam_beam_ets_owner -> true;
        sunbeam_promise_mgr -> true;
        sunbeam_node_sup -> true;
        sunbeam_gc -> true;
        eunit_server -> true;
        _ -> false
    end;
is_pure_system_reg(_) ->
    false.

is_pure_system_cur({Mod, Fun, _Arity}, _Dict) ->
    case Mod of
        erts_literal_area_collector -> true;
        erts_dirty_process_signal_handler -> true;
        erts_trace_cleaner -> true;
        prim_file -> true;
        prim_inet -> true;
        prim_tty -> true;
        application_master -> true;
        rpc -> true;
        global -> true;
        inet_tcp_dist -> true;
        inet_gethost_native -> true;
        net_kernel -> true;
        dist_util -> true;
        logger_std_h -> true;
        gen_event -> true;
        gen_statem -> true;
        supervisor -> true;
        eunit -> true;
        eunit_server -> true;
        eunit_tty -> true;
        eunit_data -> true;
        eunit_listener -> true;
        eunit_serial -> true;
        eunit_proc when Fun =:= insulator_wait; Fun =:= group_leader_loop; Fun =:= wait_for_exit -> true;
        erpc -> true;
        erl_eval -> true;
        shell -> true;
        group -> true;
        disk_log -> true;
        disk_log_server -> true;
        disk_log_sup -> true;
        ssl_connection -> true;
        tls_connection -> true;
        dtls_connection -> true;
        sunbeam_gc -> true;
        sunbeam_builtins when Fun =:= promise_mgr_loop; Fun =:= pmgr_supervisor_wait -> true;
        sunbeam_rt when Fun =:= ets_owner_wait; Fun =:= const_mgr_loop; Fun =:= settle_wait -> true;
        sunbeam_std_helpers when Fun =:= ets_owner_wait; Fun =:= '-track_process/1-fun-0-' -> true;
        sunbeam_node_helpers when Fun =:= '-ensure_table/0-fun-0-' -> true;
        sunbeam_node_sup when Fun =:= lsock_holder_loop -> true;
        sunbeam_node_http when Fun =:= http_accept_loop -> true;
        sunbeam_node_net when Fun =:= upgrade_dispatcher_loop -> true;
        _ -> false
    end;
is_pure_system_cur(_, _) ->
    false.

%% Safe untagged OTP gen_servers (e.g. logger children, sunbeam_std_supervisor,
%% sunbeam_std_cache, sunbeam_std_pubsub) and boot-time pre-init generators/receivers.
is_safe_untagged_proc({erlang, hibernate, 3}, _Dict) ->
    %% erlang:hibernate/3 discards the entire Erlang stack (e.g. erts_trace_cleaner).
    true;
is_safe_untagged_proc({gen_server, Fun, _}, Dict) when Fun =:= loop; Fun =:= loop_hibernate ->
    case lists:keyfind('$initial_call', 1, Dict) of
        {'$initial_call', {sunbeam_std_gen_server, _, _}} -> false;
        {'$initial_call', {sunbeam_std_agent_task, _, _}} -> false;
        {'$initial_call', {sunbeam_event_loop, _, _}} -> false;
        _ -> true
    end;
is_safe_untagged_proc({sunbeam_event_loop, drain_loop, _}, _Dict) ->
    true;
is_safe_untagged_proc({sunbeam_rt, gen_yield, _}, Dict) ->
    %% Boot-time generator created before mark_server_started() holds only pre-init refs.
    not lists:keymember(sunbeam_gc_post_init, 1, Dict);
is_safe_untagged_proc({sunbeam_std_ets_reg, js_process_receive, _}, Dict) ->
    %% Boot-time Process.spawn loop (e.g. EventBus) holds only pre-init refs while waiting.
    not lists:keymember(sunbeam_gc_post_init, 1, Dict);
is_safe_untagged_proc({sunbeam_node_net, tcp_accept_loop, _}, _Dict) ->
    true;
is_safe_untagged_proc(_, _) ->
    false.

wait_for_quiescence([], MaxPR, MaxPE, _CutoffRef, _CutoffEsc, _BudgetMs) ->
    {ok, MaxPR, MaxPE};
wait_for_quiescence(WaitProcs, MaxPR, MaxPE, CutoffRef, CutoffEsc, BudgetMs) ->
    Deadline = erlang:monotonic_time(millisecond) + BudgetMs,
    wait_loop(WaitProcs, MaxPR, MaxPE, CutoffRef, CutoffEsc, Deadline).

wait_loop([], MaxPR, MaxPE, _CutoffRef, _CutoffEsc, _Deadline) ->
    {ok, MaxPR, MaxPE};
wait_loop(WaitProcs, MaxPR, MaxPE, CutoffRef, CutoffEsc, Deadline) ->
    {Remaining, MaxPR1, MaxPE1} = check_wait_procs(WaitProcs, [], MaxPR, MaxPE, CutoffRef, CutoffEsc),
    case Remaining of
        [] ->
            {ok, MaxPR1, MaxPE1};
        _ ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true ->
                    {timeout, Remaining};
                false ->
                    timer:sleep(1),
                    wait_loop(Remaining, MaxPR1, MaxPE1, CutoffRef, CutoffEsc, Deadline)
            end
    end.

check_wait_procs([], RemAcc, MaxPR, MaxPE, _CutoffRef, _CutoffEsc) ->
    {RemAcc, MaxPR, MaxPE};
check_wait_procs([{Pid, OrigQSeq} | Rest], RemAcc, MaxPR, MaxPE, CutoffRef, CutoffEsc) ->
    case erlang:process_info(Pid, [current_function, dictionary]) of
        undefined ->
            %% Process exited -> stack is gone!
            check_wait_procs(Rest, RemAcc, MaxPR, MaxPE, CutoffRef, CutoffEsc);
        Info ->
            Dict = proplists:get_value(dictionary, Info, []),
            case lists:keyfind(sunbeam_gc_q, 1, Dict) of
                {sunbeam_gc_q, {quiescent, _}} ->
                    check_wait_procs(Rest, RemAcc, MaxPR, MaxPE, CutoffRef, CutoffEsc);
                {sunbeam_gc_q, {parked, _QSeq, PR, PE}} when PR < CutoffRef, PE < CutoffEsc ->
                    %% Parked strictly BEFORE CutoffRef/CutoffEsc -> safe to accept!
                    check_wait_procs(Rest, RemAcc, max(MaxPR, PR), max(MaxPE, PE), CutoffRef, CutoffEsc);
                {sunbeam_gc_q, {parked, _QSeq, _PR, _PE}} ->
                    %% Transiently parked AFTER CutoffRef (e.g. short await in in-flight req):
                    %% keep waiting for it to finish so it doesn't poison SafeMinRef >= CutoffRef!
                    check_wait_procs(Rest, [{Pid, OrigQSeq} | RemAcc], MaxPR, MaxPE, CutoffRef, CutoffEsc);
                {sunbeam_gc_q, {active, NewQSeq}} when OrigQSeq =/= untagged, NewQSeq =/= OrigQSeq ->
                    %% Passed through a quiescent boundary since T_start!
                    check_wait_procs(Rest, RemAcc, MaxPR, MaxPE, CutoffRef, CutoffEsc);
                {sunbeam_gc_q, {active, _}} ->
                    check_wait_procs(Rest, [{Pid, OrigQSeq} | RemAcc], MaxPR, MaxPE, CutoffRef, CutoffEsc);
                false ->
                    CurFn = proplists:get_value(current_function, Info, undefined),
                    case is_safe_untagged_proc(CurFn, Dict) of
                        true -> check_wait_procs(Rest, RemAcc, MaxPR, MaxPE, CutoffRef, CutoffEsc);
                        false -> check_wait_procs(Rest, [{Pid, OrigQSeq} | RemAcc], MaxPR, MaxPE, CutoffRef, CutoffEsc)
                    end
            end
    end.

%%====================================================================
%% Root Indexing & Scanning
%%====================================================================

index_node_state() ->
    case ets:info(sunbeam_node_state, size) of
        undefined ->
            {#{}, #{}, []};
        _ ->
            ets:foldl(
                fun({Key, Val} = Row, {HDeps, EDeps, Roots}) ->
                    case classify_node_state_key(Key, Val) of
                        {dep_heap, Ref} ->
                            HDeps1 = maps:update_with(Ref, fun(L) -> [Row | L] end, [Row], HDeps),
                            {HDeps1, EDeps, Roots};
                        {dep_esc, Id} ->
                            EDeps1 = maps:update_with(Id, fun(L) -> [Row | L] end, [Row], EDeps),
                            {HDeps, EDeps1, Roots};
                        root ->
                            {HDeps, EDeps, [Row | Roots]}
                    end
                end,
                {#{}, #{}, []},
                sunbeam_node_state
            )
    end.

classify_node_state_key({Tag, {_, Ref}}, Val)
  when is_atom(Tag), is_integer(Ref), Ref >= ?POST_INIT_REF_BASE ->
    case is_root_node_state_tag(Tag, Val) of
        true -> root;
        false -> {dep_heap, Ref}
    end;
classify_node_state_key({Tag, {_, {lref, {esc, _Base}, Id}}}, Val)
  when is_atom(Tag), is_integer(Id) ->
    case is_root_node_state_tag(Tag, Val) of
        true -> root;
        false -> {dep_esc, Id}
    end;
classify_node_state_key(_, _) ->
    root.

is_root_node_state_tag(http_server, #{listening := true}) -> true;
is_root_node_state_tag(net_server, #{listening := true}) -> true;
is_root_node_state_tag(dgram_socket, #{bound := true}) -> true;
is_root_node_state_tag(timer_info, #{id := TimerId}) ->
    try ets:member(sunbeam_el_active_timers, TimerId) catch error:badarg -> false end;
is_root_node_state_tag(_, _) ->
    false.

index_sunbeam_state() ->
    ets:foldl(
        fun
            ({{fast_fn_side, Fn}, Entry}, {FFMap, Roots}) ->
                case term_has_post_init_ref(Fn) of
                    true -> {FFMap#{Fn => Entry}, Roots};
                    false -> {FFMap, [Entry | Roots]}
                end;
            (Row, {FFMap, Roots}) ->
                {FFMap, [Row | Roots]}
        end,
        {#{}, []},
        sunbeam_state
    ).

index_esc_node_deps() ->
    lists:foldl(
        fun(ShardTab, Acc) ->
            try ets:select(ShardTab, [{{{node_st, '_', '$1'}, '$2'}, [], [{{'$1', '$2'}}]}]) of
                [] -> Acc;
                Pairs ->
                    lists:foldl(
                        fun({Id, Val}, M) ->
                            maps:update_with(Id, fun(L) -> [Val | L] end, [Val], M)
                        end,
                        Acc,
                        Pairs
                    )
            catch error:badarg -> Acc
            end
        end,
        #{},
        get_esc_shards()
    ).

scan_pinned_bases(M = #mark{pinned_bases = Pinned}) when map_size(Pinned) =:= 0 ->
    M;
scan_pinned_bases(M = #mark{pinned_bases = Pinned}) ->
    maps:fold(
        fun(Base, _, Acc) ->
            ShardTab = sunbeam_rt:real_arena_tab({esc, Base}),
            MaxId = Base + 1048575,
            try ets:foldl(
                fun(Row, A0) ->
                    case esc_row_id(element(1, Row)) of
                        Id when is_integer(Id), Id > Base, Id =< MaxId ->
                            A1 = mark_esc(Base, Id, A0),
                            extract_term(Row, A1);
                        _ ->
                            A0
                    end
                end,
                Acc,
                ShardTab
            )
            catch error:badarg -> Acc
            end
        end,
        M,
        Pinned
    ).

pt_cache_sig() ->
    Info = persistent_term:info(),
    PromoSig = case persistent_term:get({sunbeam_pt, cache_atomics}, undefined) of
        undefined -> none;
        CA ->
            {
                atomics:get(CA, 7),
                atomics:get(CA, 8),
                atomics:get(CA, 9),
                atomics:get(CA, 10),
                atomics:get(CA, 11),
                atomics:get(CA, 13)
            }
    end,
    {maps:get(count, Info, 0), maps:get(memory, Info, 0), PromoSig}.

scan_persistent_terms(M) ->
    Sig = pt_cache_sig(),
    case erlang:get(gc_pt_sig) of
        Sig ->
            %% Fast path: persistent_term set unchanged! Skip persistent_term:get/0 (90k+ entries)
            %% and scan ONLY mutable sunbeam_pt/sunbeam_node_pt keys + cached dirty immutable keys.
            AlwaysKeys = case erlang:get(gc_pt_always) of undefined -> []; AK -> AK end,
            DirtyKeys = case erlang:get(gc_pt_dirty) of undefined -> []; DK -> DK end,
            M1 = lists:foldl(
                fun(K, Acc) ->
                    case persistent_term:get(K, '$gc_pt_miss') of
                        '$gc_pt_miss' -> Acc;
                        Val -> extract_term(Val, Acc)
                    end
                end,
                M,
                AlwaysKeys
            ),
            lists:foldl(
                fun(K, Acc) ->
                    case persistent_term:get(K, '$gc_pt_miss') of
                        '$gc_pt_miss' -> Acc;
                        Val -> extract_term(Val, Acc)
                    end
                end,
                M1,
                DirtyKeys
            );
        _ ->
            %% Slow refresh: scan persistent_term:get/0 once, classify immutable keys that
            %% actually contain post-init/esc refs into gc_pt_dirty (~0.5% of keys).
            {M1, AlwaysAcc, DirtyAcc} = lists:foldl(
                fun
                    ({{sunbeam_pt, arena_esc_shards}, _}, Acc) -> Acc;
                    ({{sunbeam_pt, gc_atomics}, _}, Acc) -> Acc;
                    ({{sunbeam_pt, cache_atomics}, _}, Acc) -> Acc;
                    ({{sunbeam_sp, _}, _}, Acc) -> Acc;
                    ({{sunbeam_pt, _} = K, Val}, {MAcc, AAcc, DAcc}) ->
                        {extract_term(Val, MAcc), [K | AAcc], DAcc};
                    ({{sunbeam_node_pt, _} = K, Val}, {MAcc, AAcc, DAcc}) ->
                        {extract_term(Val, MAcc), [K | AAcc], DAcc};
                    ({{Tag, _} = K, Val}, {MAcc, AAcc, DAcc})
                      when Tag =:= sunbeam_ro; Tag =:= sunbeam_pc;
                           Tag =:= sunbeam_rc; Tag =:= sunbeam_ra; Tag =:= sunbeam_fc;
                           Tag =:= sunbeam_proto; Tag =:= sunbeam_ctor ->
                        case term_has_post_init_ref(Val) of
                            true ->
                                {extract_term(Val, MAcc), AAcc, [K | DAcc]};
                            false ->
                                {MAcc, AAcc, DAcc}
                        end;
                    (_, Acc) ->
                        Acc
                end,
                {M, [], []},
                persistent_term:get()
            ),
            erlang:put(gc_pt_sig, Sig),
            erlang:put(gc_pt_always, AlwaysAcc),
            erlang:put(gc_pt_dirty, DirtyAcc),
            M1
    end.

%% Generational remembered-set scan: traces ONLY pre-init refs (< ?POST_INIT_REF_BASE)
%% that were mutated or allocated after mark_server_started(), plus globalThis.
%% Avoids re-scanning 180k+ immutable pre-init module/prototype objects on every cycle!
scan_remembered_preinit(M0) ->
    M1 = case persistent_term:get({sunbeam_pt, global_ref}, undefined) of
        GRef when is_integer(GRef) -> trace_global_ref(GRef, M0);
        _ -> M0
    end,
    ets:foldl(
        fun({Ref}, Acc) -> trace_global_ref(Ref, Acc) end,
        M1,
        ?REM_TAB
    ).

scan_other_ets_tables(M) ->
    lists:foldl(
        fun(Tab, Acc) ->
            case ets:info(Tab, name) of
                undefined -> Acc;
                Name ->
                    case should_scan_as_root_table(Name) of
                        false -> Acc;
                        true ->
                            try ets:foldl(fun(Row, A0) -> extract_term(Row, A0) end, Acc, Tab)
                            catch error:badarg -> Acc
                            end
                    end
            end
        end,
        M,
        ets:all()
    ).

should_scan_as_root_table(Name) ->
    case Name of
        %% GC-managed tables (handled specifically)
        sunbeam_heap -> false;
        sunbeam_props -> false;
        sunbeam_arr_len -> false;
        sunbeam_arr_elems -> false;
        sunbeam_fn_call -> false;
        sunbeam_arena_esc -> false;
        sunbeam_arena_esc_shard -> false;
        sunbeam_gc_satb -> false;
        sunbeam_gc_rem -> false;
        sunbeam_node_state -> false;
        sunbeam_state -> false;
        sunbeam_promoted_protos -> false;
        sunbeam_promoted_refs -> false;
        sunbeam_promoted_fns -> false;
        sunbeam_proto_cache -> false;
        sunbeam_cached_protos -> false;
        sunbeam_re_cache -> false;
        sunbeam_el_refs -> false;
        sunbeam_el_async -> false;
        sunbeam_el_cancelled -> false;
        sunbeam_el_active_timers -> false;
        sunbeam_el_waiter -> false;
        %% OTP / ERTS system tables
        code_server -> false;
        code_names -> false;
        inet_db -> false;
        inet_sockets -> false;
        inet_cache -> false;
        inet_hosts_byname -> false;
        inet_hosts_byaddr -> false;
        inet_hosts_file_byname -> false;
        inet_hosts_file_byaddr -> false;
        global_names -> false;
        global_names_ext -> false;
        global_locks -> false;
        global_pid_names -> false;
        global_pid_ids -> false;
        global_lost_connections -> false;
        global_node_resources -> false;
        ac_tab -> false;
        logger -> false;
        cookies -> false;
        sys_dist -> false;
        pg -> false;
        rex_nodes_observer -> false;
        file_io_servers -> false;
        ssl_otp_cacertificate_db -> false;
        ssl_otp_ca_file_ref -> false;
        ssl_otp_pem_cache -> false;
        ssl_otp_crl_cache -> false;
        ssl_otp_crl_issuer_mapping -> false;
        %% Everything else: sunbeam_modules, sunbeam_iso_mods, sunbeam_el_next_ticks,
        %% sunbeam_el_microtasks, sunbeam_el_callbacks, sunbeam_std_meta,
        %% sunbeam_std_cache, sunbeam_ets_anon, sunbeam_req_arena, and ANY user ETS table!
        _ -> true
    end.

scan_large_arr_elems(M = #mark{large_arrs = LargeArrs, large_esc_arrs = LargeEsc}) ->
    M1 = case map_size(LargeArrs) of
        0 -> M;
        _ ->
            ets:foldl(
                fun
                    ({{Ref, _Idx}, Val}, Acc) when is_map_key(Ref, LargeArrs) ->
                        extract_term(Val, Acc);
                    (_, Acc) ->
                        Acc
                end,
                M,
                sunbeam_arr_elems
            )
    end,
    case map_size(LargeEsc) of
        0 -> M1;
        _ ->
            Shards = lists:usort(maps:values(LargeEsc)),
            lists:foldl(
                fun(ShardTab, Acc) ->
                    try ets:foldl(
                        fun
                            ({{ae, Id, _Idx}, Val}, A0) when is_map_key(Id, LargeEsc) ->
                                extract_term(Val, A0);
                            (_, A0) ->
                                A0
                        end,
                        Acc,
                        ShardTab
                    )
                    catch error:badarg -> Acc
                    end
                end,
                M1,
                Shards
            )
    end.

%%====================================================================
%% Worklist Marking & Ephemeron Fixpoint
%%====================================================================

drain_worklist(M = #mark{work_heap = [], work_esc = []}) ->
    M;
drain_worklist(M = #mark{work_heap = [Ref | Rest]}) ->
    M1 = trace_global_ref(Ref, M#mark{work_heap = Rest}),
    drain_worklist(M1);
drain_worklist(M = #mark{work_esc = [{Base, Id} | Rest]}) ->
    M1 = trace_esc_ref(Base, Id, M#mark{work_esc = Rest}),
    drain_worklist(M1).

trace_global_ref(Ref, M0) ->
    M1 = case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, Entry}] ->
            trace_heap_entry(Ref, Entry, M0);
        [{Ref, fn_lite, _Kind, CallSpec, _Name, _Arity}] ->
            extract_term(CallSpec, M0);
        [{Ref, cell, Val, _Flag}] ->
            extract_term(Val, M0);
        [{Ref, cell, Val}] ->
            extract_term(Val, M0);
        [] ->
            case ets:lookup(sunbeam_fn_call, Ref) of
                [{Ref, _Kind, CallSpec}] -> extract_term(CallSpec, M0);
                [] -> M0
            end
    end,
    M2 = case ets:lookup(sunbeam_arr_len, Ref) of
        [{Ref, Len, _Flags, _Watch}] ->
            trace_global_array(Ref, Len, M1);
        [{Ref, Len, _Flags}] ->
            trace_global_array(Ref, Len, M1);
        [] ->
            M1
    end,
    case maps:find(Ref, M2#mark.node_deps_heap) of
        {ok, DepRows} ->
            lists:foldl(fun({_K, V}, Acc) -> extract_term(V, Acc) end, M2, DepRows);
        error ->
            M2
    end.

trace_global_array(Ref, Len, M) when is_integer(Len), Len > 0, Len =< 512 ->
    trace_global_arr_loop(Ref, 0, Len, M);
trace_global_array(Ref, Len, M) when is_integer(Len), Len > 512 ->
    M#mark{large_arrs = (M#mark.large_arrs)#{Ref => true}};
trace_global_array(_Ref, _Len, M) ->
    M.

trace_global_arr_loop(_Ref, Idx, Len, M) when Idx >= Len ->
    M;
trace_global_arr_loop(Ref, Idx, Len, M) ->
    M1 = case ets:lookup(sunbeam_arr_elems, {Ref, Idx}) of
        [{{Ref, Idx}, Val}] -> extract_term(Val, M);
        [] -> M
    end,
    trace_global_arr_loop(Ref, Idx + 1, Len, M1).

trace_esc_ref(Base, Id, M0) ->
    ShardTab = sunbeam_rt:real_arena_tab({esc, Base}),
    M1 = try ets:lookup(ShardTab, Id) of
        [{Id, Entry}] ->
            trace_heap_entry({esc, Base, Id}, Entry, M0);
        [{Id, fn_lite, _Kind, CallSpec, _Name, _Arity}] ->
            extract_term(CallSpec, M0);
        [{Id, cell, Val}] ->
            extract_term(Val, M0);
        [] ->
            M0
    catch error:badarg -> M0
    end,
    M2 = try ets:lookup(ShardTab, {al, Id}) of
        [{{al, Id}, Len, _Flags}] ->
            trace_esc_array(ShardTab, Id, Len, M1);
        [] ->
            M1
    catch error:badarg -> M1
    end,
    M3 = case maps:find(Id, M2#mark.esc_node_deps) of
        {ok, Vals} ->
            lists:foldl(fun(V, Acc) -> extract_term(V, Acc) end, M2, Vals);
        error ->
            M2
    end,
    case maps:find(Id, M3#mark.node_deps_esc) of
        {ok, DepRows} ->
            lists:foldl(fun({_K, V}, Acc) -> extract_term(V, Acc) end, M3, DepRows);
        error ->
            M3
    end.

trace_esc_array(ShardTab, Id, Len, M) when is_integer(Len), Len > 0, Len =< 512 ->
    trace_esc_arr_loop(ShardTab, Id, 0, Len, M);
trace_esc_array(ShardTab, Id, Len, M) when is_integer(Len), Len > 512 ->
    M#mark{large_esc_arrs = (M#mark.large_esc_arrs)#{Id => ShardTab}};
trace_esc_array(_ShardTab, _Id, _Len, M) ->
    M.

trace_esc_arr_loop(_ShardTab, _Id, Idx, Len, M) when Idx >= Len ->
    M;
trace_esc_arr_loop(ShardTab, Id, Idx, Len, M) ->
    M1 = try ets:lookup(ShardTab, {ae, Id, Idx}) of
        [{{ae, Id, Idx}, Val}] -> extract_term(Val, M);
        [] -> M
    catch error:badarg -> M
    end,
    trace_esc_arr_loop(ShardTab, Id, Idx + 1, Len, M1).

%% Trace a heap entry map, handling WeakMap/WeakSet/WeakRef/FinalizationRegistry,
%% split_props, and bare ref fields (buf_ref, underlying).
trace_heap_entry(IdKey, #{type := map, weak := true} = Entry, M) ->
    M1 = M#mark{weak_maps = [IdKey | M#mark.weak_maps]},
    trace_weak_container_strong_fields(IdKey, Entry, M1);
trace_heap_entry(IdKey, #{type := set, weak := true} = Entry, M) ->
    M1 = M#mark{weak_sets = [IdKey | M#mark.weak_sets]},
    trace_weak_container_strong_fields(IdKey, Entry, M1);
trace_heap_entry(IdKey, #{weak_ref_target := _} = Entry, M) ->
    M1 = M#mark{weak_refs = [IdKey | M#mark.weak_refs]},
    trace_weak_container_strong_fields(IdKey, Entry, M1);
trace_heap_entry(IdKey, #{fin_reg_cb := Cb, fin_reg_tokens := _} = Entry, M) ->
    M1 = M#mark{fin_regs = [IdKey | M#mark.fin_regs]},
    M2 = extract_term(Cb, M1),
    trace_weak_container_strong_fields(IdKey, Entry, M2);
trace_heap_entry(IdKey, #{split_props := true, props := Props} = Entry, M) when is_integer(IdKey) ->
    M1 = extract_map_entry(Entry, M),
    M2 = case ets:lookup(sunbeam_props, {IdKey, '$proto'}) of
        [{_, Proto}] -> extract_term(Proto, M1);
        [] -> M1
    end,
    maps:fold(
        fun(K, _, Acc) ->
            case ets:lookup(sunbeam_props, {IdKey, K}) of
                [{_, '$sunbeam_desc'}] -> Acc;
                [{_, Val}] -> extract_term(Val, Acc);
                [] -> Acc
            end
        end,
        M2,
        Props
    );
trace_heap_entry(_IdKey, Entry, M) when is_map(Entry) ->
    extract_map_entry(Entry, M);
trace_heap_entry(_IdKey, Other, M) ->
    extract_term(Other, M).

trace_weak_container_strong_fields(IdKey, Entry, M) ->
    M1 = case maps:find(props, Entry) of
        {ok, Props} -> extract_term(Props, M);
        error -> M
    end,
    M2 = case maps:find(proto, Entry) of
        {ok, Proto} -> extract_term(Proto, M1);
        error -> M1
    end,
    M3 = case maps:find(private, Entry) of
        {ok, Priv} -> extract_term(Priv, M2);
        error -> M2
    end,
    case is_integer(IdKey) andalso maps:get(split_props, Entry, false) =:= true of
        true ->
            PropsMap = maps:get(props, Entry, #{}),
            maps:fold(
                fun(K, _, Acc) ->
                    case ets:lookup(sunbeam_props, {IdKey, K}) of
                        [{_, '$sunbeam_desc'}] -> Acc;
                        [{_, Val}] -> extract_term(Val, Acc);
                        [] -> Acc
                    end
                end,
                M3,
                PropsMap
            );
        false ->
            M3
    end.

extract_map_entry(Entry, M0) ->
    M1 = case Entry of
        #{buf_ref := BRef} -> mark_bare_ref(BRef, M0);
        _ -> M0
    end,
    M2 = case Entry of
        #{underlying := URef} -> mark_bare_ref(URef, M1);
        _ -> M1
    end,
    extract_map_iter(maps:next(maps:iterator(Entry)), M2).

mark_bare_ref(Ref, M) when is_integer(Ref), Ref >= ?POST_INIT_REF_BASE ->
    mark_heap(Ref, M);
mark_bare_ref({lref, {esc, Base}, Id}, M) when is_integer(Base), is_integer(Id) ->
    mark_esc(Base, Id, M);
mark_bare_ref(_, M) ->
    M.

mark_heap(Ref, M = #mark{cutoff_ref = CutoffRef, marked_heap = MH, work_heap = WH}) ->
    if
        Ref >= CutoffRef ->
            M;
        true ->
            case ets:insert_new(MH, {Ref}) of
                true -> M#mark{work_heap = [Ref | WH]};
                false -> M
            end
    end.

mark_esc(Base, Id, M = #mark{cutoff_esc = CutoffEsc, marked_esc = ME, work_esc = WE}) ->
    if
        Id >= CutoffEsc ->
            M;
        true ->
            case ets:insert_new(ME, {Id}) of
                true -> M#mark{work_esc = [{Base, Id} | WE]};
                false -> M
            end
    end.

extract_term(T, M) when is_integer(T); is_float(T); is_binary(T); is_atom(T) ->
    M;
extract_term({ts_bigint, _}, M) ->
    M;
extract_term({ts_num, _}, M) ->
    M;
extract_term({ts_sym, _, _}, M) ->
    M;
extract_term({Tag, Ref}, M) when ?IS_HEAP_TAG(Tag), is_integer(Ref), Ref >= ?POST_INIT_REF_BASE ->
    mark_heap(Ref, M);
extract_term({Tag, {lref, {esc, Base}, Id}}, M) when ?IS_HEAP_TAG(Tag), is_integer(Base), is_integer(Id) ->
    mark_esc(Base, Id, M);
extract_term({lref, {esc, Base}, Id}, M) when is_integer(Base), is_integer(Id) ->
    mark_esc(Base, Id, M);
extract_term({ts_fast_fn, _, DirectFun, _, _} = Fn, M = #mark{live_fast_fns = LFF, fast_fn_side = FFS})
  when is_function(DirectFun) ->
    M1 = case is_map_key(Fn, LFF) of
        true -> M;
        false ->
            Ma = M#mark{live_fast_fns = LFF#{Fn => true}},
            case maps:find(Fn, FFS) of
                {ok, SideEntry} -> extract_term(SideEntry, Ma);
                error -> Ma
            end
    end,
    extract_fun(DirectFun, M1);
extract_term(Fun, M) when is_function(Fun) ->
    extract_fun(Fun, M);
extract_term(List, M) when is_list(List) ->
    extract_list(List, M);
extract_term(Map, M) when is_map(Map) ->
    extract_map_entry(Map, M);
extract_term(Tuple, M) when is_tuple(Tuple) ->
    extract_tuple(Tuple, tuple_size(Tuple), M);
extract_term(_, M) ->
    M.

extract_fun(Fun, M) ->
    case erlang:fun_info(Fun, env) of
        {env, []} -> M;
        {env, Env} -> extract_list(Env, M);
        _ -> M
    end.

extract_list([], M) ->
    M;
extract_list([H | T], M) ->
    extract_list(T, extract_term(H, M));
extract_list(ImproperTail, M) ->
    extract_term(ImproperTail, M).

extract_tuple(_T, 0, M) ->
    M;
extract_tuple(T, I, M) ->
    extract_tuple(T, I - 1, extract_term(element(I, T), M)).

extract_map_iter(none, M) ->
    M;
extract_map_iter({K, V, Iter}, M) ->
    M1 = extract_term(K, M),
    M2 = extract_term(V, M1),
    extract_map_iter(maps:next(Iter), M2).

%% Drain SATB barrier table + run ephemeron WeakMap fixpoint + scan any newly discovered large arrays.
drain_satb_and_ephemerons(M0, SafeMinRef, SafeMinEsc) ->
    SatbRows = ets:tab2list(?SATB_TAB),
    case SatbRows of
        [] -> ok;
        _ -> lists:foreach(fun(Row) -> ets:delete(?SATB_TAB, element(1, Row)) end, SatbRows)
    end,
    M1 = lists:foldl(
        fun
            ({{ref, Ref}}, Acc) -> mark_heap(Ref, Acc);
            ({{esc, Base, Id}}, Acc) -> mark_esc(Base, Id, Acc);
            ({{fast_fn, Fn}}, Acc) -> extract_term(Fn, Acc);
            (Other, Acc) -> extract_term(Other, Acc)
        end,
        M0,
        SatbRows
    ),
    PrevLarge = map_size(M1#mark.large_arrs) + map_size(M1#mark.large_esc_arrs),
    M2 = drain_worklist(M1),
    M3 = case (map_size(M2#mark.large_arrs) + map_size(M2#mark.large_esc_arrs)) > PrevLarge of
        true -> drain_worklist(scan_large_arr_elems(M2));
        false -> M2
    end,
    ephemeron_fixpoint(M3, SafeMinRef, SafeMinEsc).

ephemeron_fixpoint(M0 = #mark{marked_heap = MH, marked_esc = ME}, SafeMinRef, SafeMinEsc) ->
    PrevCount = ets:info(MH, size) + ets:info(ME, size),
    M1 = lists:foldl(
        fun(WMKey, Acc) ->
            case lookup_weak_entry(WMKey) of
                {ok, #{items := Items}} ->
                    maps:fold(
                        fun(_NK, {K, V}, A0) ->
                            case is_val_live(K, A0, SafeMinRef, SafeMinEsc) of
                                true -> extract_term(V, A0);
                                false -> A0
                            end
                        end,
                        Acc,
                        Items
                    );
                error ->
                    Acc
            end
        end,
        M0,
        M0#mark.weak_maps
    ),
    M2 = drain_worklist(M1),
    NewCount = ets:info(MH, size) + ets:info(ME, size),
    case NewCount > PrevCount of
        true -> ephemeron_fixpoint(M2, SafeMinRef, SafeMinEsc);
        false -> M2
    end.

lookup_weak_entry(Ref) when is_integer(Ref) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, Entry}] when is_map(Entry) -> {ok, Entry};
        _ -> error
    end;
lookup_weak_entry({esc, Base, Id}) ->
    ShardTab = sunbeam_rt:real_arena_tab({esc, Base}),
    try ets:lookup(ShardTab, Id) of
        [{Id, Entry}] when is_map(Entry) -> {ok, Entry};
        _ -> error
    catch error:badarg -> error
    end.

is_val_live({Tag, Ref}, #mark{marked_heap = MH, cutoff_ref = CutoffRef}, SafeMinRef, _SafeMinEsc)
  when ?IS_HEAP_TAG(Tag), is_integer(Ref) ->
    if
        Ref < SafeMinRef -> true;
        Ref >= CutoffRef -> true;
        true -> ets:member(MH, Ref)
    end;
is_val_live({Tag, {lref, {esc, _Base}, Id}}, #mark{marked_esc = ME, cutoff_esc = CutoffEsc}, _SafeMinRef, SafeMinEsc)
  when ?IS_HEAP_TAG(Tag), is_integer(Id) ->
    if
        Id < SafeMinEsc -> true;
        Id >= CutoffEsc -> true;
        true -> ets:member(ME, Id)
    end;
is_val_live({lref, {esc, _Base}, Id}, #mark{marked_esc = ME, cutoff_esc = CutoffEsc}, _SafeMinRef, SafeMinEsc)
  when is_integer(Id) ->
    if
        Id < SafeMinEsc -> true;
        Id >= CutoffEsc -> true;
        true -> ets:member(ME, Id)
    end;
is_val_live(_, _, _, _) ->
    true.

%%====================================================================
%% Sweep Phase (Non-Blocking, Only [SafeMin, Cutoff) & Unmarked)
%%====================================================================

sweep_all(M, SafeMinRef, CutoffRef, SafeMinEsc, CutoffEsc) ->
    CleanedWeak = sweep_weak_containers(M, SafeMinRef, SafeMinEsc),
    FreedHeap = case SafeMinRef < CutoffRef of
        true -> sweep_heap(M#mark.marked_heap, SafeMinRef, CutoffRef);
        false -> 0
    end,
    FreedProps = case SafeMinRef < CutoffRef of
        true -> sweep_pair_key_tab(sunbeam_props, M#mark.marked_heap, SafeMinRef, CutoffRef);
        false -> 0
    end,
    FreedArrLen = case SafeMinRef < CutoffRef of
        true -> sweep_int_key_tab(sunbeam_arr_len, M#mark.marked_heap, SafeMinRef, CutoffRef);
        false -> 0
    end,
    FreedArrElems = case SafeMinRef < CutoffRef of
        true -> sweep_pair_key_tab(sunbeam_arr_elems, M#mark.marked_heap, SafeMinRef, CutoffRef);
        false -> 0
    end,
    FreedFnCall = case SafeMinRef < CutoffRef of
        true -> sweep_int_key_tab(sunbeam_fn_call, M#mark.marked_heap, SafeMinRef, CutoffRef);
        false -> 0
    end,
    FreedProtoCache = case SafeMinRef < CutoffRef of
        true ->
            C1 = sweep_pair_key_tab(sunbeam_proto_cache, M#mark.marked_heap, SafeMinRef, CutoffRef),
            C2 = sweep_int_key_tab(sunbeam_cached_protos, M#mark.marked_heap, SafeMinRef, CutoffRef),
            C1 + C2;
        false -> 0
    end,
    FreedEsc = case SafeMinEsc < CutoffEsc of
        true -> sweep_esc_shards(M#mark.marked_esc, SafeMinEsc, CutoffEsc);
        false -> 0
    end,
    FreedNodeState = sweep_node_state(M, SafeMinRef, CutoffRef, SafeMinEsc, CutoffEsc),
    FreedFastFn = sweep_fast_fn_side(M, SafeMinRef, CutoffRef, SafeMinEsc, CutoffEsc),
    #{
        freed_heap => FreedHeap,
        freed_props => FreedProps,
        freed_arr_len => FreedArrLen,
        freed_arr_elems => FreedArrElems,
        freed_fn_call => FreedFnCall,
        freed_proto_cache => FreedProtoCache,
        freed_esc => FreedEsc,
        freed_node_state => FreedNodeState,
        freed_fast_fn => FreedFastFn,
        cleaned_weak => CleanedWeak
    }.

sweep_weak_containers(M, SafeMinRef, SafeMinEsc) ->
    C1 = lists:foldl(fun(K, Acc) -> Acc + clean_weak_map(K, M, SafeMinRef, SafeMinEsc) end, 0, M#mark.weak_maps),
    C2 = lists:foldl(fun(K, Acc) -> Acc + clean_weak_set(K, M, SafeMinRef, SafeMinEsc) end, C1, M#mark.weak_sets),
    C3 = lists:foldl(fun(K, Acc) -> Acc + clean_weak_ref(K, M, SafeMinRef, SafeMinEsc) end, C2, M#mark.weak_refs),
    lists:foldl(fun(K, Acc) -> Acc + clean_fin_reg(K, M, SafeMinRef, SafeMinEsc) end, C3, M#mark.fin_regs).

clean_weak_map(WMKey, M, SafeMinRef, SafeMinEsc) ->
    case lookup_weak_entry(WMKey) of
        {ok, #{items := Items} = Entry} when map_size(Items) > 0 ->
            {NewItems, Removed} = maps:fold(
                fun(NK, {K, _V} = Pair, {AccMap, Rem}) ->
                    case is_val_live(K, M, SafeMinRef, SafeMinEsc) of
                        true -> {AccMap#{NK => Pair}, Rem};
                        false -> {AccMap, Rem + 1}
                    end
                end,
                {#{}, 0},
                Items
            ),
            case Removed > 0 of
                true ->
                    cas_update_weak(WMKey, Entry, Entry#{items => NewItems}),
                    Removed;
                false ->
                    0
            end;
        _ ->
            0
    end.

clean_weak_set(WSKey, M, SafeMinRef, SafeMinEsc) ->
    case lookup_weak_entry(WSKey) of
        {ok, #{items := Items} = Entry} when map_size(Items) > 0 ->
            {NewItems, Removed} = maps:fold(
                fun(NK, V, {AccMap, Rem}) ->
                    case is_val_live(V, M, SafeMinRef, SafeMinEsc) of
                        true -> {AccMap#{NK => V}, Rem};
                        false -> {AccMap, Rem + 1}
                    end
                end,
                {#{}, 0},
                Items
            ),
            case Removed > 0 of
                true ->
                    cas_update_weak(WSKey, Entry, Entry#{items => NewItems}),
                    Removed;
                false ->
                    0
            end;
        _ ->
            0
    end.

clean_weak_ref(WRKey, M, SafeMinRef, SafeMinEsc) ->
    case lookup_weak_entry(WRKey) of
        {ok, #{weak_ref_target := Target} = Entry} when Target =/= undefined ->
            case is_val_live(Target, M, SafeMinRef, SafeMinEsc) of
                true ->
                    0;
                false ->
                    cas_update_weak(WRKey, Entry, Entry#{weak_ref_target => undefined}),
                    1
            end;
        _ ->
            0
    end.

clean_fin_reg(FRKey, M, SafeMinRef, SafeMinEsc) ->
    case lookup_weak_entry(FRKey) of
        {ok, #{fin_reg_tokens := Toks} = Entry} when map_size(Toks) > 0 ->
            {NewToks, Removed} = maps:fold(
                fun(Tok, Val, {AccMap, Rem}) ->
                    case is_val_live(Tok, M, SafeMinRef, SafeMinEsc) of
                        true -> {AccMap#{Tok => Val}, Rem};
                        false -> {AccMap, Rem + 1}
                    end
                end,
                {#{}, 0},
                Toks
            ),
            case Removed > 0 of
                true ->
                    cas_update_weak(FRKey, Entry, Entry#{fin_reg_tokens => NewToks}),
                    Removed;
                false ->
                    0
            end;
        _ ->
            0
    end.

cas_update_weak(Ref, OldEntry, NewEntry) when is_integer(Ref) ->
    try ets:select_replace(sunbeam_heap, [{{Ref, '$1'}, [{'=:=', '$1', {const, OldEntry}}], [{{Ref, {const, NewEntry}}}]}])
    catch error:badarg -> 0
    end;
cas_update_weak({esc, Base, Id}, OldEntry, NewEntry) ->
    ShardTab = sunbeam_rt:real_arena_tab({esc, Base}),
    try ets:select_replace(ShardTab, [{{Id, '$1'}, [{'=:=', '$1', {const, OldEntry}}], [{{Id, {const, NewEntry}}}]}])
    catch error:badarg -> 0
    end.

-define(SWEEP_CHUNK, 4096).

sweep_heap(MarkHeapTab, SafeMinRef, CutoffRef) ->
    MS = [
        {{'$1', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinRef}, {'<', '$1', CutoffRef}], ['$1']},
        {{'$1', '_', '_', '_', '_', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinRef}, {'<', '$1', CutoffRef}], ['$1']},
        {{'$1', '_', '_', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinRef}, {'<', '$1', CutoffRef}], ['$1']},
        {{'$1', '_', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinRef}, {'<', '$1', CutoffRef}], ['$1']}
    ],
    sweep_select_int_keys(sunbeam_heap, MS, MarkHeapTab).

sweep_int_key_tab(Tab, MarkHeapTab, SafeMinRef, CutoffRef) ->
    MS = [
        {{'$1', '_', '_', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinRef}, {'<', '$1', CutoffRef}], ['$1']},
        {{'$1', '_', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinRef}, {'<', '$1', CutoffRef}], ['$1']},
        {{'$1', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinRef}, {'<', '$1', CutoffRef}], ['$1']}
    ],
    sweep_select_int_keys(Tab, MS, MarkHeapTab).

sweep_pair_key_tab(Tab, MarkHeapTab, SafeMinRef, CutoffRef) ->
    MS = [
        {{{'$1', '$2'}, '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinRef}, {'<', '$1', CutoffRef}], [{{'$1', '$2'}}]}
    ],
    ets:safe_fixtable(Tab, true),
    try
        sweep_pair_chunks(ets:select(Tab, MS, ?SWEEP_CHUNK), Tab, MarkHeapTab, 0)
    after
        ets:safe_fixtable(Tab, false)
    end.

sweep_select_int_keys(Tab, MS, MarkTab) ->
    ets:safe_fixtable(Tab, true),
    try
        sweep_int_chunks(ets:select(Tab, MS, ?SWEEP_CHUNK), Tab, MarkTab, 0)
    after
        ets:safe_fixtable(Tab, false)
    end.

sweep_int_chunks('$end_of_table', _Tab, _MarkTab, Acc) ->
    Acc;
sweep_int_chunks({Refs, Cont}, Tab, MarkTab, Acc) ->
    Acc1 = lists:foldl(
        fun(Ref, Cnt) ->
            case ets:member(MarkTab, Ref) of
                true -> Cnt;
                false ->
                    ets:delete(Tab, Ref),
                    Cnt + 1
            end
        end,
        Acc,
        Refs
    ),
    sweep_int_chunks(ets:select(Cont), Tab, MarkTab, Acc1).

sweep_pair_chunks('$end_of_table', _Tab, _MarkTab, Acc) ->
    Acc;
sweep_pair_chunks({Keys, Cont}, Tab, MarkTab, Acc) ->
    Acc1 = lists:foldl(
        fun({Ref, _} = Key, Cnt) ->
            case ets:member(MarkTab, Ref) of
                true -> Cnt;
                false ->
                    ets:delete(Tab, Key),
                    Cnt + 1
            end
        end,
        Acc,
        Keys
    ),
    sweep_pair_chunks(ets:select(Cont), Tab, MarkTab, Acc1).

sweep_esc_shards(MarkEscTab, SafeMinEsc, CutoffEsc) ->
    MS = [
        {{'$1', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinEsc}, {'<', '$1', CutoffEsc}], [{{'$1', '$1'}}]},
        {{'$1', '_', '_', '_', '_', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinEsc}, {'<', '$1', CutoffEsc}], [{{'$1', '$1'}}]},
        {{'$1', '_', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinEsc}, {'<', '$1', CutoffEsc}], [{{'$1', '$1'}}]},
        {{{al, '$1'}, '_', '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinEsc}, {'<', '$1', CutoffEsc}], [{{'$1', {{al, '$1'}}}}]},
        {{{ae, '$1', '$2'}, '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinEsc}, {'<', '$1', CutoffEsc}], [{{'$1', {{ae, '$1', '$2'}}}}]},
        {{{node_st, '$2', '$1'}, '_'}, [{is_integer, '$1'}, {'>=', '$1', SafeMinEsc}, {'<', '$1', CutoffEsc}], [{{'$1', {{node_st, '$2', '$1'}}}}]}
    ],
    lists:foldl(
        fun(ShardTab, TotalAcc) ->
            case safe_ets_size(ShardTab) of
                0 ->
                    TotalAcc;
                _ ->
                    ets:safe_fixtable(ShardTab, true),
                    try
                        sweep_esc_chunks(ets:select(ShardTab, MS, ?SWEEP_CHUNK), ShardTab, MarkEscTab, TotalAcc)
                    catch error:badarg ->
                        TotalAcc
                    after
                        try ets:safe_fixtable(ShardTab, false) catch error:badarg -> ok end
                    end
            end
        end,
        0,
        get_esc_shards()
    ).

sweep_esc_chunks('$end_of_table', _Tab, _MarkEscTab, Acc) ->
    Acc;
sweep_esc_chunks({Pairs, Cont}, Tab, MarkEscTab, Acc) ->
    Acc1 = lists:foldl(
        fun({Id, Key}, Cnt) ->
            case ets:member(MarkEscTab, Id) of
                true -> Cnt;
                false ->
                    ets:delete(Tab, Key),
                    Cnt + 1
            end
        end,
        Acc,
        Pairs
    ),
    sweep_esc_chunks(ets:select(Cont), Tab, MarkEscTab, Acc1).

esc_row_id(Id) when is_integer(Id) -> Id;
esc_row_id({al, Id}) when is_integer(Id) -> Id;
esc_row_id({ae, Id, _Idx}) when is_integer(Id) -> Id;
esc_row_id({node_st, _Tag, Id}) when is_integer(Id) -> Id;
esc_row_id(_) -> undefined.

sweep_node_state(#mark{marked_heap = MH, marked_esc = ME, node_deps_heap = HDeps, node_deps_esc = EDeps},
                 SafeMinRef, CutoffRef, SafeMinEsc, CutoffEsc) ->
    C1 = maps:fold(
        fun(Ref, Rows, Acc) ->
            case Ref >= SafeMinRef andalso Ref < CutoffRef andalso (not ets:member(MH, Ref)) of
                true ->
                    lists:foreach(fun({K, _}) -> try ets:delete(sunbeam_node_state, K) catch error:badarg -> ok end end, Rows),
                    Acc + length(Rows);
                false ->
                    Acc
            end
        end,
        0,
        HDeps
    ),
    maps:fold(
        fun(Id, Rows, Acc) ->
            case Id >= SafeMinEsc andalso Id < CutoffEsc andalso (not ets:member(ME, Id)) of
                true ->
                    lists:foreach(fun({K, _}) -> try ets:delete(sunbeam_node_state, K) catch error:badarg -> ok end end, Rows),
                    Acc + length(Rows);
                false ->
                    Acc
            end
        end,
        C1,
        EDeps
    ).

sweep_fast_fn_side(#mark{live_fast_fns = LFF, fast_fn_side = FFS} = M, SafeMinRef, _CutoffRef, SafeMinEsc, _CutoffEsc) ->
    maps:fold(
        fun(Fn, _Entry, Acc) ->
            case is_map_key(Fn, LFF) of
                true ->
                    Acc;
                false ->
                    case all_post_init_refs_dead(Fn, M, SafeMinRef, SafeMinEsc) of
                        true ->
                            ets:delete(sunbeam_state, {fast_fn_side, Fn}),
                            Acc + 1;
                        false ->
                            Acc
                    end
            end
        end,
        0,
        FFS
    ).

%%====================================================================
%% Helpers for fast_fn_side liveness classification
%%====================================================================

term_has_post_init_ref({Tag, Ref}) when ?IS_HEAP_TAG(Tag), is_integer(Ref), Ref >= ?POST_INIT_REF_BASE ->
    true;
term_has_post_init_ref({Tag, {lref, {esc, _}, _}}) when ?IS_HEAP_TAG(Tag) ->
    true;
term_has_post_init_ref({lref, {esc, _}, _}) ->
    true;
term_has_post_init_ref({ts_fast_fn, _, DirectFun, _, _}) when is_function(DirectFun) ->
    case erlang:fun_info(DirectFun, env) of
        {env, []} -> false;
        {env, Env} -> term_has_post_init_ref(Env);
        _ -> false
    end;
term_has_post_init_ref(Fun) when is_function(Fun) ->
    case erlang:fun_info(Fun, env) of
        {env, []} -> false;
        {env, Env} -> term_has_post_init_ref(Env);
        _ -> false
    end;
term_has_post_init_ref([H | T]) ->
    term_has_post_init_ref(H) orelse term_has_post_init_ref(T);
term_has_post_init_ref(T) when is_tuple(T) ->
    tuple_has_post_init_ref(T, tuple_size(T));
term_has_post_init_ref(M) when is_map(M) ->
    maps:fold(fun(K, V, Acc) -> Acc orelse term_has_post_init_ref(K) orelse term_has_post_init_ref(V) end, false, M);
term_has_post_init_ref(_) ->
    false.

tuple_has_post_init_ref(_T, 0) -> false;
tuple_has_post_init_ref(T, I) ->
    term_has_post_init_ref(element(I, T)) orelse tuple_has_post_init_ref(T, I - 1).

%% Returns true iff Fn's env contains >= 1 post-init/esc ref AND every such ref is dead (in sweep window & unmarked).
all_post_init_refs_dead({ts_fast_fn, _, DirectFun, _, _}, M, SafeMinRef, SafeMinEsc) when is_function(DirectFun) ->
    case erlang:fun_info(DirectFun, env) of
        {env, Env} when Env =/= [] ->
            case check_env_refs_dead(Env, M, SafeMinRef, SafeMinEsc, false) of
                {ok, true} -> true;
                _ -> false
            end;
        _ ->
            false
    end;
all_post_init_refs_dead(_, _, _, _) ->
    false.

check_env_refs_dead({Tag, Ref} = Val, M, SafeMinRef, SafeMinEsc, _SawAny)
  when ?IS_HEAP_TAG(Tag), is_integer(Ref), Ref >= ?POST_INIT_REF_BASE ->
    case is_val_live(Val, M, SafeMinRef, SafeMinEsc) of
        true -> alive;
        false -> {ok, true}
    end;
check_env_refs_dead({Tag, {lref, {esc, _}, _}} = Val, M, SafeMinRef, SafeMinEsc, _SawAny) when ?IS_HEAP_TAG(Tag) ->
    case is_val_live(Val, M, SafeMinRef, SafeMinEsc) of
        true -> alive;
        false -> {ok, true}
    end;
check_env_refs_dead({lref, {esc, _}, _} = Val, M, SafeMinRef, SafeMinEsc, _SawAny) ->
    case is_val_live(Val, M, SafeMinRef, SafeMinEsc) of
        true -> alive;
        false -> {ok, true}
    end;
check_env_refs_dead(Fun, M, SafeMinRef, SafeMinEsc, SawAny) when is_function(Fun) ->
    case erlang:fun_info(Fun, env) of
        {env, Env} -> check_env_refs_dead(Env, M, SafeMinRef, SafeMinEsc, SawAny);
        _ -> {ok, SawAny}
    end;
check_env_refs_dead([], _M, _SafeMinRef, _SafeMinEsc, SawAny) ->
    {ok, SawAny};
check_env_refs_dead([H | T], M, SafeMinRef, SafeMinEsc, SawAny) ->
    case check_env_refs_dead(H, M, SafeMinRef, SafeMinEsc, SawAny) of
        alive -> alive;
        {ok, Saw1} -> check_env_refs_dead(T, M, SafeMinRef, SafeMinEsc, Saw1)
    end;
check_env_refs_dead(Tuple, M, SafeMinRef, SafeMinEsc, SawAny) when is_tuple(Tuple) ->
    check_tuple_refs_dead(Tuple, tuple_size(Tuple), M, SafeMinRef, SafeMinEsc, SawAny);
check_env_refs_dead(Map, M, SafeMinRef, SafeMinEsc, SawAny) when is_map(Map) ->
    check_env_refs_dead(maps:to_list(Map), M, SafeMinRef, SafeMinEsc, SawAny);
check_env_refs_dead(_, _M, _SafeMinRef, _SafeMinEsc, SawAny) ->
    {ok, SawAny}.

check_tuple_refs_dead(_T, 0, _M, _SafeMinRef, _SafeMinEsc, SawAny) ->
    {ok, SawAny};
check_tuple_refs_dead(T, I, M, SafeMinRef, SafeMinEsc, SawAny) ->
    case check_env_refs_dead(element(I, T), M, SafeMinRef, SafeMinEsc, SawAny) of
        alive -> alive;
        {ok, Saw1} -> check_tuple_refs_dead(T, I - 1, M, SafeMinRef, SafeMinEsc, Saw1)
    end.
