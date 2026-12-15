%%%-------------------------------------------------------------------
%%% @doc Lock-free 16-core event loop, microtasks, nextTick, timers,
%%% and active handle refcounting for sunbeam on Erlang/OTP 29.
%%%
%%% Hot paths (queue_microtask, next_tick, post_callback, set_immediate,
%%% add_ref, remove_ref, async_started/parked/resumed/finished,
%%% drain_microtasks) operate directly on lock-free atomics + public
%%% ETS tables ({write_concurrency, auto}, {decentralized_counters, true})
%%% with zero gen_server serialization!
%%%-------------------------------------------------------------------
-module(sunbeam_event_loop).
-behaviour(gen_server).

%% Public API
-export([
    ensure_started/0,
    reset/0,
    set_timeout/2,
    set_interval/2,
    set_immediate/1,
    clear_timer/1,
    ref_timer/1,
    unref_timer/1,
    queue_microtask/1,
    next_tick/1,
    post_callback/1,
    add_ref/1,
    remove_ref/1,
    enter_active_proc/0,
    leave_active_proc/0,
    async_started/1,
    async_parked/1,
    async_resumed/1,
    async_yield_microtask/2,
    async_finished/1,
    drain/0,
    drain_until_settled/1,
    drain_microtasks/0,
    has_active_handles/0,
    has_pending_microtasks/0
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

-define(IDX_REFS, 1).
-define(IDX_ASYNC, 2).
-define(IDX_TIMERS, 3).
-define(IDX_PENDING, 4).
-define(IDX_ACTIVE_PROCS, 5).
-define(IDX_WAITERS, 6).
-define(PT_ATOMICS, sunbeam_el_atomics).

-record(state, {
    timers = #{} :: #{pos_integer() => map()}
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

%% Reset timers/queues/handles (primarily between EUnit tests).
reset() ->
    ensure_started(),
    gen_server:call(?MODULE, reset).

set_timeout(Fun, Ms) when is_function(Fun, 0) ->
    Delay = normalize_delay(Ms),
    Id = erlang:unique_integer([positive]),
    sunbeam_gc:barrier(Fun),
    case erlang:get(sunbeam_iso_loop) of
        IsoLoop when is_pid(IsoLoop), Delay =:= 0 ->
            ensure_started(),
            ets:insert(sunbeam_el_active_timers, {Id, iso}),
            Wrapped = wrap_als(Fun),
            sunbeam_rt:iso_enqueue_microtask(IsoLoop, fun() ->
                ets:delete(sunbeam_el_active_timers, Id),
                case ets:take(sunbeam_el_cancelled, Id) of
                    [{_, true}] -> ok;
                    [] -> Wrapped()
                end
            end),
            Id;
        IsoLoop when is_pid(IsoLoop) ->
            ensure_started(),
            Wrapped = wrap_als(Fun),
            Dispatch = fun() -> sunbeam_rt:iso_enqueue_microtask(IsoLoop, Wrapped) end,
            gen_server:call(?MODULE, {set_timer, Id, timeout, Dispatch, Delay});
        _ ->
            ensure_started(),
            gen_server:call(?MODULE, {set_timer, Id, timeout, wrap_als(Fun), Delay})
    end.

set_interval(Fun, Ms) when is_function(Fun, 0) ->
    ensure_started(),
    sunbeam_gc:barrier(Fun),
    Delay = max(1, normalize_delay(Ms)),
    Id = erlang:unique_integer([positive]),
    Cb = case erlang:get(sunbeam_iso_loop) of
        IsoLoop when is_pid(IsoLoop) ->
            Wrapped = wrap_als(Fun),
            fun() -> sunbeam_rt:iso_enqueue_microtask(IsoLoop, Wrapped) end;
        _ ->
            wrap_als(Fun)
    end,
    gen_server:call(?MODULE, {set_timer, Id, interval, Cb, Delay}).

%% Lock-free setImmediate — zero gen_server round-trip!
set_immediate(Fun) when is_function(Fun, 0) ->
    Id = erlang:unique_integer([positive]),
    sunbeam_gc:barrier(Fun),
    case erlang:get(sunbeam_iso_loop) of
        IsoLoop when is_pid(IsoLoop) ->
            ensure_started(),
            ets:insert(sunbeam_el_active_timers, {Id, iso}),
            Wrapped = wrap_als(Fun),
            sunbeam_rt:iso_enqueue_microtask(IsoLoop, fun() ->
                ets:delete(sunbeam_el_active_timers, Id),
                case ets:take(sunbeam_el_cancelled, Id) of
                    [{_, true}] -> ok;
                    [] -> Wrapped()
                end
            end),
            Id;
        _ ->
            A = get_atomics(),
            ets:insert(sunbeam_el_active_timers, {Id, imm}),
            Seq = erlang:unique_integer([monotonic, positive]),
            atomics:add(A, ?IDX_PENDING, 1),
            Wrapped = wrap_als(Fun),
            ets:insert(sunbeam_el_callbacks, {Seq, {timer_cb, Id, Wrapped}}),
            sunbeam_gc:barrier(Wrapped),
            wake_waiter(),
            Id
    end.

clear_timer(TimerId) when is_integer(TimerId) ->
    ensure_started(),
    case ets:lookup(sunbeam_el_active_timers, TimerId) of
        [{TimerId, true}] ->
            ets:insert(sunbeam_el_cancelled, {TimerId, true}),
            gen_server:call(?MODULE, {clear_timer, TimerId});
        [{TimerId, _}] ->
            %% Pending 0ms IsoLoop timeout or setImmediate: mark cancelled so it skips on run
            ets:insert(sunbeam_el_cancelled, {TimerId, true}),
            ok;
        [] ->
            %% Already fired or unknown; only insert tombstone if callbacks are queued
            case ets:info(sunbeam_el_callbacks, size) > 0 of
                true -> ets:insert(sunbeam_el_cancelled, {TimerId, true});
                false -> ok
            end,
            ok
    end;
clear_timer(_) ->
    ok.

ref_timer(TimerId) when is_integer(TimerId) ->
    ensure_started(),
    case ets:member(sunbeam_el_active_timers, TimerId) of
        true -> gen_server:call(?MODULE, {set_timer_ref, TimerId, true});
        false -> ok
    end;
ref_timer(_) ->
    ok.

unref_timer(TimerId) when is_integer(TimerId) ->
    ensure_started(),
    case ets:member(sunbeam_el_active_timers, TimerId) of
        true -> gen_server:call(?MODULE, {set_timer_ref, TimerId, false});
        false -> ok
    end;
unref_timer(_) ->
    ok.

%% Lock-free microtask / nextTick / callback enqueueing!
%% Increment ?IDX_PENDING BEFORE inserting into ETS so concurrent drainers
%% can never observe a popped item before its counter increment.
queue_microtask(Fun) when is_function(Fun, 0) ->
    sunbeam_gc:barrier(Fun),
    case erlang:get(sunbeam_iso_loop) of
        IsoLoop when is_pid(IsoLoop) ->
            sunbeam_rt:iso_enqueue_microtask(IsoLoop, wrap_als(Fun)),
            ok;
        _ ->
            A = get_atomics(),
            Seq = erlang:unique_integer([monotonic, positive]),
            atomics:add(A, ?IDX_PENDING, 1),
            Wrapped = wrap_als(Fun),
            ets:insert(sunbeam_el_microtasks, {Seq, Wrapped}),
            sunbeam_gc:barrier(Wrapped),
            wake_waiter(),
            ok
    end.

next_tick(Fun) when is_function(Fun, 0) ->
    sunbeam_gc:barrier(Fun),
    case erlang:get(sunbeam_iso_loop) of
        IsoLoop when is_pid(IsoLoop) ->
            sunbeam_rt:iso_enqueue_microtask(IsoLoop, wrap_als(Fun)),
            ok;
        _ ->
            A = get_atomics(),
            Seq = erlang:unique_integer([monotonic, positive]),
            atomics:add(A, ?IDX_PENDING, 1),
            Wrapped = wrap_als(Fun),
            ets:insert(sunbeam_el_next_ticks, {Seq, Wrapped}),
            sunbeam_gc:barrier(Wrapped),
            wake_waiter(),
            ok
    end.

post_callback(Fun) when is_function(Fun, 0) ->
    sunbeam_gc:barrier(Fun),
    A = get_atomics(),
    Seq = erlang:unique_integer([monotonic, positive]),
    atomics:add(A, ?IDX_PENDING, 1),
    Wrapped = wrap_als(Fun),
    ets:insert(sunbeam_el_callbacks, {Seq, Wrapped}),
    sunbeam_gc:barrier(Wrapped),
    wake_waiter(),
    ok.

%% Zero-ETS lock-free active request/handler process tracking across all 16 cores.
enter_active_proc() ->
    A = get_atomics(),
    atomics:add(A, ?IDX_ACTIVE_PROCS, 1),
    ok.

leave_active_proc() ->
    A = get_atomics(),
    case atomics:sub_get(A, ?IDX_ACTIVE_PROCS, 1) of
        0 -> wake_waiter();
        _ -> ok
    end.

%% Lock-free idempotent active handle refcounting!
add_ref(HandleId) ->
    A = get_atomics(),
    case ets:insert_new(sunbeam_el_refs, {HandleId, true}) of
        true ->
            atomics:add(A, ?IDX_REFS, 1),
            ok;
        false ->
            ok
    end.

remove_ref(HandleId) ->
    A = get_atomics(),
    case ets:take(sunbeam_el_refs, HandleId) of
        [{HandleId, true}] ->
            case atomics:sub_get(A, ?IDX_REFS, 1) of
                0 -> wake_waiter();
                _ -> ok
            end;
        [] ->
            ok
    end.

%% Lock-free atomic CAS async process lifecycle tracking!
async_started(Pid) when is_pid(Pid) ->
    A = get_atomics(),
    case ets:insert_new(sunbeam_el_async, {Pid, running}) of
        true ->
            atomics:add(A, ?IDX_ASYNC, 1),
            ok;
        false ->
            ok
    end.

async_parked(Pid) when is_pid(Pid) ->
    A = get_atomics(),
    case ets:select_replace(sunbeam_el_async, [{{Pid, running}, [], [{{Pid, parked}}]}]) of
        1 ->
            case atomics:sub_get(A, ?IDX_ASYNC, 1) of
                0 -> wake_waiter();
                _ -> ok
            end;
        0 ->
            ok
    end.

async_resumed(Pid) when is_pid(Pid) ->
    A = get_atomics(),
    case ets:select_replace(sunbeam_el_async, [{{Pid, parked}, [], [{{Pid, running}}]}]) of
        1 ->
            atomics:add(A, ?IDX_ASYNC, 1),
            wake_waiter(),
            ok;
        0 ->
            ok
    end.

%% Atomically enqueue wake microtask BEFORE parking Pid so pending+running never dips to 0!
async_yield_microtask(Pid, WakeFun) when is_pid(Pid), is_function(WakeFun, 0) ->
    A = get_atomics(),
    Seq = erlang:unique_integer([monotonic, positive]),
    atomics:add(A, ?IDX_PENDING, 1),
    ets:insert(sunbeam_el_microtasks, {Seq, {async_wake, Pid, WakeFun}}),
    async_parked(Pid),
    wake_waiter(),
    ok.

async_finished(Pid) when is_pid(Pid) ->
    A = get_atomics(),
    case ets:take(sunbeam_el_async, Pid) of
        [{Pid, running}] ->
            case atomics:sub_get(A, ?IDX_ASYNC, 1) of
                0 -> wake_waiter();
                _ -> ok
            end;
        _ ->
            ok
    end.

has_active_handles() ->
    A = get_atomics(),
    is_active_atomics(A).

has_pending_microtasks() ->
    case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined -> false;
        A -> atomics:get(A, ?IDX_PENDING) > 0
    end.

%% Lock-free tight microtask drain loop!
drain_microtasks() ->
    A = get_atomics(),
    drain_microtasks_loop(A).

drain_microtasks_loop(A) ->
    case pop_ordered(sunbeam_el_next_ticks) of
        {ok, Fun} ->
            sunbeam_gc:mark_active(),
            sunbeam_gc:barrier(Fun),
            atomics:sub(A, ?IDX_PENDING, 1),
            Fun(),
            drain_microtasks_loop(A);
        empty ->
            case pop_ordered(sunbeam_el_microtasks) of
                {ok, {async_wake, Pid, WakeFun}} ->
                    %% Resume Pid BEFORE decrementing pending so active count never dips to 0!
                    sunbeam_gc:barrier(WakeFun),
                    async_resumed(Pid),
                    atomics:sub(A, ?IDX_PENDING, 1),
                    WakeFun(),
                    drain_microtasks_loop(A);
                {ok, Fun} ->
                    sunbeam_gc:mark_active(),
                    sunbeam_gc:barrier(Fun),
                    atomics:sub(A, ?IDX_PENDING, 1),
                    Fun(),
                    drain_microtasks_loop(A);
                empty ->
                    ok
            end
    end.

%% Drain microtasks, callbacks, timers, active async tasks, and active handles
%% until nothing refed/pending remains.
drain() ->
    A = get_atomics(),
    drain_loop(A).

drain_loop(A) ->
    drain_microtasks_loop(A),
    case pop_live_callback(A) of
        {ok, Fun} ->
            sunbeam_gc:mark_active(),
            sunbeam_gc:barrier(Fun),
            Fun(),
            drain_loop(A);
        empty ->
            %% Register waiter BEFORE double-checking counters to avoid lost wakeups!
            Self = self(),
            register_waiter(A, Self),
            case has_pending_work(A) of
                true ->
                    unregister_waiter(A, Self),
                    drain_loop(A);
                false ->
                    case is_active_atomics(A) of
                        true ->
                            sunbeam_gc:mark_quiescent(undefined),
                            receive
                                sunbeam_loop_wake ->
                                    unregister_waiter(A, Self),
                                    drain_loop(A)
                            after 50 ->
                                unregister_waiter(A, Self),
                                drain_loop(A)
                            end;
                        false ->
                            unregister_waiter(A, Self),
                            %% Final check in case work arrived right before delete
                            case has_pending_work(A) orelse is_active_atomics(A) of
                                true -> drain_loop(A);
                                false -> ok
                            end
                    end
            end
    end.

%% Pump the event loop on the calling process (e.g. main process during
%% top-level `await`) until `{sunbeam_promise_settled, WTag, State, Val}` arrives.
drain_until_settled(WTag) ->
    A = get_atomics(),
    drain_until_loop(WTag, A).

drain_until_loop(WTag, A) ->
    receive
        {sunbeam_promise_settled, WTag, State, Val} ->
            {State, Val}
    after 0 ->
        drain_microtasks_loop(A),
        receive
            {sunbeam_promise_settled, WTag, State, Val} ->
                {State, Val}
        after 0 ->
            case pop_live_callback(A) of
                {ok, Fun} ->
                    Fun(),
                    drain_until_loop(WTag, A);
                empty ->
                    Self = self(),
                    register_waiter(A, Self),
                    case has_pending_work(A) of
                        true ->
                            unregister_waiter(A, Self),
                            drain_until_loop(WTag, A);
                        false ->
                            receive
                                {sunbeam_promise_settled, WTag, State, Val} ->
                                    unregister_waiter(A, Self),
                                    {State, Val};
                                sunbeam_loop_wake ->
                                    unregister_waiter(A, Self),
                                    drain_until_loop(WTag, A)
                            after 25 ->
                                unregister_waiter(A, Self),
                                drain_until_loop(WTag, A)
                            end
                    end
            end
        end
    end.

%%====================================================================
%% gen_server callbacks (Timers & Table Ownership ONLY)
%%====================================================================

init([]) ->
    SetOpts = [named_table, public, set, {read_concurrency, true}, {write_concurrency, auto}, {decentralized_counters, true}],
    OrdOpts = [named_table, public, ordered_set, {read_concurrency, true}, {write_concurrency, auto}],
    ensure_tab(sunbeam_el_next_ticks, OrdOpts),
    ensure_tab(sunbeam_el_microtasks, OrdOpts),
    ensure_tab(sunbeam_el_callbacks, OrdOpts),
    ensure_tab(sunbeam_el_refs, SetOpts),
    ensure_tab(sunbeam_el_async, SetOpts),
    ensure_tab(sunbeam_el_cancelled, SetOpts),
    ensure_tab(sunbeam_el_active_timers, SetOpts),
    ensure_tab(sunbeam_el_waiter, SetOpts),
    A = atomics:new(6, [{signed, true}]),
    persistent_term:put(?PT_ATOMICS, A),
    sunbeam_gc:mark_quiescent(#{}),
    {ok, #state{}}.

ensure_tab(Name, Opts) ->
    case ets:info(Name) of
        undefined -> ets:new(Name, Opts);
        _ -> Name
    end.

handle_call(reset, _From, State) ->
    maps:foreach(
        fun(_Id, #{tref := TRef}) ->
            case TRef of
                undefined -> ok;
                _ -> erlang:cancel_timer(TRef)
            end
        end,
        State#state.timers
    ),
    ets:delete_all_objects(sunbeam_el_next_ticks),
    ets:delete_all_objects(sunbeam_el_microtasks),
    ets:delete_all_objects(sunbeam_el_callbacks),
    ets:delete_all_objects(sunbeam_el_refs),
    ets:delete_all_objects(sunbeam_el_async),
    ets:delete_all_objects(sunbeam_el_cancelled),
    ets:delete_all_objects(sunbeam_el_active_timers),
    ets:delete_all_objects(sunbeam_el_waiter),
    A = persistent_term:get(?PT_ATOMICS),
    atomics:put(A, ?IDX_REFS, 0),
    atomics:put(A, ?IDX_ASYNC, 0),
    atomics:put(A, ?IDX_TIMERS, 0),
    atomics:put(A, ?IDX_PENDING, 0),
    atomics:put(A, ?IDX_ACTIVE_PROCS, 0),
    atomics:put(A, ?IDX_WAITERS, 0),
    sunbeam_gc:mark_quiescent(#{}),
    {reply, ok, #state{}};

handle_call({set_timer, Id, Kind, Fun, Delay}, _From, State = #state{timers = Timers}) ->
    TRef = erlang:send_after(Delay, self(), {timer_fired, Id}),
    Entry = #{
        id => Id,
        kind => Kind,
        cb => Fun,
        delay => Delay,
        tref => TRef,
        refed => true
    },
    ets:insert(sunbeam_el_active_timers, {Id, true}),
    A = persistent_term:get(?PT_ATOMICS),
    atomics:add(A, ?IDX_TIMERS, 1),
    Timers1 = Timers#{Id => Entry},
    sunbeam_gc:mark_quiescent(Timers1),
    {reply, Id, State#state{timers = Timers1}};

handle_call({clear_timer, TimerId}, _From, State = #state{timers = Timers}) ->
    ets:delete(sunbeam_el_active_timers, TimerId),
    State1 = case maps:take(TimerId, Timers) of
        {#{tref := TRef, refed := Refed}, Rest} ->
            %% Timer was cancelled before firing; delete its cancelled marker so sunbeam_el_cancelled stays flat.
            ets:delete(sunbeam_el_cancelled, TimerId),
            case TRef of
                undefined -> ok;
                _ -> erlang:cancel_timer(TRef)
            end,
            case Refed of
                true ->
                    A = persistent_term:get(?PT_ATOMICS),
                    case atomics:sub_get(A, ?IDX_TIMERS, 1) of
                        0 -> wake_waiter();
                        _ -> ok
                    end;
                false -> ok
            end,
            sunbeam_gc:mark_quiescent(Rest),
            State#state{timers = Rest};
        error ->
            State
    end,
    {reply, ok, State1};

handle_call({set_timer_ref, TimerId, Refed}, _From, State = #state{timers = Timers}) ->
    State1 = case maps:find(TimerId, Timers) of
        {ok, #{refed := Refed}} ->
            State;
        {ok, Entry} ->
            A = persistent_term:get(?PT_ATOMICS),
            case Refed of
                true -> atomics:add(A, ?IDX_TIMERS, 1);
                false ->
                    case atomics:sub_get(A, ?IDX_TIMERS, 1) of
                        0 -> wake_waiter();
                        _ -> ok
                    end
            end,
            State#state{timers = Timers#{TimerId => Entry#{refed => Refed}}};
        error ->
            State
    end,
    {reply, ok, State1};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({timer_fired, TimerId}, State = #state{timers = Timers}) ->
    case maps:find(TimerId, Timers) of
        {ok, Entry = #{kind := interval, cb := Fun, delay := Delay}} ->
            NewTRef = erlang:send_after(Delay, self(), {timer_fired, TimerId}),
            Timers1 = Timers#{TimerId => Entry#{tref => NewTRef}},
            sunbeam_gc:mark_quiescent(Timers1),
            A = persistent_term:get(?PT_ATOMICS),
            Seq = erlang:unique_integer([monotonic, positive]),
            atomics:add(A, ?IDX_PENDING, 1),
            ets:insert(sunbeam_el_callbacks, {Seq, {timer_cb, TimerId, Fun}}),
            sunbeam_gc:barrier(Fun),
            wake_waiter(),
            {noreply, State#state{timers = Timers1}};
        {ok, #{cb := Fun, refed := Refed}} ->
            ets:delete(sunbeam_el_active_timers, TimerId),
            Timers1 = maps:remove(TimerId, Timers),
            sunbeam_gc:mark_quiescent(Timers1),
            A = persistent_term:get(?PT_ATOMICS),
            Seq = erlang:unique_integer([monotonic, positive]),
            atomics:add(A, ?IDX_PENDING, 1),
            ets:insert(sunbeam_el_callbacks, {Seq, {timer_cb, TimerId, Fun}}),
            sunbeam_gc:barrier(Fun),
            case Refed of
                true -> atomics:sub(A, ?IDX_TIMERS, 1);
                false -> ok
            end,
            wake_waiter(),
            {noreply, State#state{timers = Timers1}};
        error ->
            {noreply, State}
    end;

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%====================================================================
%% Internal Helpers
%%====================================================================

get_atomics() ->
    case persistent_term:get(?PT_ATOMICS, undefined) of
        undefined ->
            ensure_started(),
            persistent_term:get(?PT_ATOMICS);
        A ->
            A
    end.

is_active_atomics(A) ->
    (atomics:get(A, ?IDX_REFS) > 0) orelse
    (atomics:get(A, ?IDX_ASYNC) > 0) orelse
    (atomics:get(A, ?IDX_TIMERS) > 0) orelse
    (atomics:get(A, ?IDX_ACTIVE_PROCS) > 0).

has_pending_work(A) ->
    atomics:get(A, ?IDX_PENDING) > 0.

register_waiter(A, Pid) ->
    ets:insert(sunbeam_el_waiter, {Pid, true}),
    atomics:add(A, ?IDX_WAITERS, 1),
    ok.

unregister_waiter(A, Pid) ->
    atomics:sub(A, ?IDX_WAITERS, 1),
    ets:delete(sunbeam_el_waiter, Pid),
    ok.

wake_waiter() ->
    A = get_atomics(),
    case atomics:get(A, ?IDX_WAITERS) of
        0 ->
            ok;
        _ ->
            ets:foldl(
                fun({Pid, true}, _) ->
                    Pid ! sunbeam_loop_wake,
                    ok
                end,
                ok,
                sunbeam_el_waiter
            )
    end.

pop_ordered(Tab) ->
    case ets:first(Tab) of
        '$end_of_table' ->
            empty;
        Key ->
            case ets:take(Tab, Key) of
                [{Key, Val}] -> {ok, Val};
                [] -> pop_ordered(Tab)
            end
    end.

pop_live_callback(A) ->
    case pop_ordered(sunbeam_el_callbacks) of
        {ok, {timer_cb, TimerId, Fun}} ->
            ets:delete(sunbeam_el_active_timers, TimerId),
            atomics:sub(A, ?IDX_PENDING, 1),
            case ets:take(sunbeam_el_cancelled, TimerId) of
                [{TimerId, true}] ->
                    pop_live_callback(A);
                [] ->
                    {ok, Fun}
            end;
        {ok, Fun} ->
            atomics:sub(A, ?IDX_PENDING, 1),
            {ok, Fun};
        empty ->
            empty
    end.

normalize_delay(Ms) when is_integer(Ms), Ms >= 0 -> Ms;
normalize_delay(Ms) when is_float(Ms), Ms >= 0.0 -> trunc(Ms);
normalize_delay(_) -> 0.

wrap_als(Fun) ->
    sunbeam_rt:escape_req_arena(),
    Als = sunbeam_rt:capture_als(),
    IsoG = erlang:get(sunbeam_iso_g),
    ModTab = erlang:get(sunbeam_mod_tab),
    case Als =:= [] andalso IsoG =:= undefined andalso ModTab =:= undefined of
        true ->
            Fun;
        false ->
            %% Note: NEVER propagate `sunbeam_iso_loop` onto the global `sunbeam_event_loop`
            %% process — timer/IO callbacks on the global event loop must not block on an
            %% isolate turn lock. Only inherit `sunbeam_als_map`, `sunbeam_iso_g`, `sunbeam_mod_tab`.
            fun() ->
                PrevG = case IsoG of undefined -> undefined; _ -> erlang:put(sunbeam_iso_g, IsoG) end,
                PrevM = case ModTab of undefined -> undefined; _ -> erlang:put(sunbeam_mod_tab, ModTab) end,
                try
                    sunbeam_rt:with_als(Als, Fun)
                after
                    restore_iso_pdict(ModTab, PrevM, sunbeam_mod_tab),
                    restore_iso_pdict(IsoG, PrevG, sunbeam_iso_g)
                end
            end
    end.

restore_iso_pdict(undefined, _Prev, _Key) -> ok;
restore_iso_pdict(_Val, undefined, Key) -> erlang:erase(Key), ok;
restore_iso_pdict(_Val, Prev, Key) -> erlang:put(Key, Prev), ok.
