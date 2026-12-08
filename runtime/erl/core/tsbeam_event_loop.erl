%%%-------------------------------------------------------------------
%%% @doc Event loop, microtasks, nextTick, timers, and active handle
%%% refcounting for tsbeam on Erlang/OTP 29.
%%%-------------------------------------------------------------------
-module(tsbeam_event_loop).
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
    async_started/1,
    async_parked/1,
    async_resumed/1,
    async_yield_microtask/2,
    async_finished/1,
    drain/0,
    drain_until_settled/1,
    drain_microtasks/0,
    has_active_handles/0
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

-record(state, {
    next_timer_id = 1 :: pos_integer(),
    timers = #{} :: #{pos_integer() => map()},
    cancelled_timers = #{} :: #{pos_integer() => true},
    next_ticks = queue:new() :: queue:queue(),
    microtasks = queue:new() :: queue:queue(),
    callbacks = queue:new() :: queue:queue(),
    handles = #{} :: #{term() => true},
    running_async = #{} :: #{pid() => reference()},
    parked_async = #{} :: #{pid() => reference()},
    waiter = undefined :: undefined | pid()
}).

%%====================================================================
%% Public API
%%====================================================================

ensure_started() ->
    case whereis(?MODULE) of
        undefined ->
            case gen_server:start({local, ?MODULE}, ?MODULE, [], []) of
                {ok, _Pid} -> ok;
                {error, {already_started, _Pid}} -> ok
            end;
        _Pid ->
            ok
    end.

%% Reset timers/queues/handles (useful between EUnit tests).
reset() ->
    ensure_started(),
    gen_server:call(?MODULE, reset).

set_timeout(Fun, Ms) when is_function(Fun, 0) ->
    ensure_started(),
    Delay = normalize_delay(Ms),
    gen_server:call(?MODULE, {set_timer, timeout, wrap_als(Fun), Delay}).

set_interval(Fun, Ms) when is_function(Fun, 0) ->
    ensure_started(),
    Delay = max(1, normalize_delay(Ms)),
    gen_server:call(?MODULE, {set_timer, interval, wrap_als(Fun), Delay}).

set_immediate(Fun) when is_function(Fun, 0) ->
    ensure_started(),
    gen_server:call(?MODULE, {set_timer, immediate, wrap_als(Fun), 0}).

clear_timer(TimerId) when is_integer(TimerId) ->
    ensure_started(),
    gen_server:call(?MODULE, {clear_timer, TimerId});
clear_timer(_) ->
    ok.

ref_timer(TimerId) when is_integer(TimerId) ->
    ensure_started(),
    gen_server:call(?MODULE, {set_timer_ref, TimerId, true});
ref_timer(_) ->
    ok.

unref_timer(TimerId) when is_integer(TimerId) ->
    ensure_started(),
    gen_server:call(?MODULE, {set_timer_ref, TimerId, false});
unref_timer(_) ->
    ok.

queue_microtask(Fun) when is_function(Fun, 0) ->
    ensure_started(),
    gen_server:call(?MODULE, {queue_microtask, wrap_als(Fun)}).

next_tick(Fun) when is_function(Fun, 0) ->
    ensure_started(),
    gen_server:call(?MODULE, {next_tick, wrap_als(Fun)}).

post_callback(Fun) when is_function(Fun, 0) ->
    ensure_started(),
    gen_server:call(?MODULE, {post_callback, wrap_als(Fun)}).

add_ref(HandleId) ->
    ensure_started(),
    gen_server:call(?MODULE, {add_ref, HandleId}).

remove_ref(HandleId) ->
    ensure_started(),
    gen_server:call(?MODULE, {remove_ref, HandleId}).

async_started(Pid) when is_pid(Pid) ->
    ensure_started(),
    gen_server:call(?MODULE, {async_started, Pid}).

async_parked(Pid) when is_pid(Pid) ->
    ensure_started(),
    gen_server:call(?MODULE, {async_parked, Pid}).

async_resumed(Pid) when is_pid(Pid) ->
    ensure_started(),
    gen_server:call(?MODULE, {async_resumed, Pid}).

async_yield_microtask(Pid, WakeFun) when is_pid(Pid), is_function(WakeFun, 0) ->
    ensure_started(),
    gen_server:call(?MODULE, {async_yield_microtask, Pid, WakeFun}).

async_finished(Pid) when is_pid(Pid) ->
    ensure_started(),
    gen_server:call(?MODULE, {async_finished, Pid}).

has_active_handles() ->
    ensure_started(),
    gen_server:call(?MODULE, has_active_handles).

drain_microtasks() ->
    ensure_started(),
    case gen_server:call(?MODULE, pop_microtask) of
        {ok, Fun} ->
            Fun(),
            drain_microtasks();
        empty ->
            ok
    end.

%% Drain microtasks, callbacks, timers, active async tasks, and active handles
%% until nothing refed/pending remains.
drain() ->
    ensure_started(),
    drain_loop().

drain_loop() ->
    drain_microtasks(),
    case gen_server:call(?MODULE, {next_action, self()}) of
        {run_callback, Fun} ->
            Fun(),
            drain_loop();
        {wait} ->
            receive
                tsbeam_loop_wake ->
                    drain_loop()
            after 100 ->
                drain_loop()
            end;
        done ->
            ok
    end.

%% Pump the event loop on the calling process (e.g., main process during
%% top-level `await`) until `{tsbeam_promise_settled, WTag, State, Val}` arrives.
drain_until_settled(WTag) ->
    ensure_started(),
    drain_until_loop(WTag).

drain_until_loop(WTag) ->
    receive
        {tsbeam_promise_settled, WTag, State, Val} ->
            {State, Val}
    after 0 ->
        drain_microtasks(),
        receive
            {tsbeam_promise_settled, WTag, State, Val} ->
                {State, Val}
        after 0 ->
            case gen_server:call(?MODULE, {next_action, self()}) of
                {run_callback, Fun} ->
                    Fun(),
                    drain_until_loop(WTag);
                {wait} ->
                    receive
                        {tsbeam_promise_settled, WTag, State, Val} ->
                            {State, Val};
                        tsbeam_loop_wake ->
                            drain_until_loop(WTag)
                    after 50 ->
                        drain_until_loop(WTag)
                    end;
                done ->
                    receive
                        {tsbeam_promise_settled, WTag, State, Val} ->
                            {State, Val};
                        tsbeam_loop_wake ->
                            drain_until_loop(WTag)
                    after 50 ->
                        drain_until_loop(WTag)
                    end
            end
        end
    end.

%%====================================================================
%% gen_server callbacks
%%====================================================================

init([]) ->
    {ok, #state{}}.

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
    {reply, ok, #state{}};

handle_call({set_timer, Kind, Fun, Delay}, _From, State = #state{next_timer_id = Id, timers = Timers}) ->
    TRef = case Kind of
        immediate ->
            self() ! {timer_fired, Id},
            undefined;
        _ ->
            erlang:send_after(Delay, self(), {timer_fired, Id})
    end,
    Entry = #{
        id => Id,
        kind => Kind,
        cb => Fun,
        delay => Delay,
        tref => TRef,
        refed => true
    },
    State1 = State#state{
        next_timer_id = Id + 1,
        timers = Timers#{Id => Entry}
    },
    {reply, Id, wake_waiter(State1)};

handle_call({clear_timer, TimerId}, _From, State = #state{timers = Timers, cancelled_timers = Cancelled}) ->
    State1 = case maps:take(TimerId, Timers) of
        {#{tref := TRef}, Rest} ->
            case TRef of
                undefined -> ok;
                _ -> erlang:cancel_timer(TRef)
            end,
            State#state{timers = Rest, cancelled_timers = Cancelled#{TimerId => true}};
        error ->
            %% Timer may already have fired into the `callbacks` queue (e.g. setImmediate);
            %% record it as cancelled so it is skipped when popped!
            State#state{cancelled_timers = Cancelled#{TimerId => true}}
    end,
    {reply, ok, wake_waiter(State1)};

handle_call({set_timer_ref, TimerId, Refed}, _From, State = #state{timers = Timers}) ->
    State1 = case maps:find(TimerId, Timers) of
        {ok, Entry} ->
            State#state{timers = Timers#{TimerId => Entry#{refed => Refed}}};
        error ->
            State
    end,
    {reply, ok, wake_waiter(State1)};

handle_call({add_ref, HandleId}, _From, State = #state{handles = Handles}) ->
    {reply, ok, State#state{handles = Handles#{HandleId => true}}};

handle_call({remove_ref, HandleId}, _From, State = #state{handles = Handles}) ->
    State1 = State#state{handles = maps:remove(HandleId, Handles)},
    {reply, ok, wake_waiter(State1)};

handle_call({async_started, Pid}, _From, State = #state{running_async = Running}) ->
    MRef = erlang:monitor(process, Pid),
    {reply, ok, State#state{running_async = Running#{Pid => MRef}}};

handle_call(has_active_handles, _From, State) ->
    {reply, is_active(State), State};

handle_call(pop_microtask, _From, State = #state{next_ticks = NT, microtasks = MT}) ->
    case queue:out(NT) of
        {{value, Fun}, NT1} ->
            {reply, {ok, Fun}, State#state{next_ticks = NT1}};
        {empty, _} ->
            case queue:out(MT) of
                {{value, {async_wake, Pid, WakeFun}}, MT1} ->
                    State1 = resume_async_pid(Pid, State#state{microtasks = MT1}),
                    {reply, {ok, WakeFun}, State1};
                {{value, Fun}, MT1} ->
                    {reply, {ok, Fun}, State#state{microtasks = MT1}};
                {empty, _} ->
                    {reply, empty, State}
            end
    end;

handle_call({next_action, WaiterPid}, _From, State = #state{
    next_ticks = NT,
    microtasks = MT,
    callbacks = CB,
    cancelled_timers = Cancelled
}) ->
    case queue:is_empty(NT) andalso queue:is_empty(MT) of
        false ->
            %% Microtask arrived right before next_action; wake immediately
            {reply, {run_callback, fun() -> ok end}, State#state{waiter = undefined}};
        true ->
            case pop_live_callback(CB, Cancelled) of
                {ok, Fun, CB1, Cancelled1} ->
                    {reply, {run_callback, Fun}, State#state{callbacks = CB1, cancelled_timers = Cancelled1, waiter = undefined}};
                {empty, CB1, Cancelled1} ->
                    State1 = State#state{callbacks = CB1, cancelled_timers = Cancelled1},
                    case is_active(State1) of
                        true ->
                            {reply, {wait}, State1#state{waiter = WaiterPid}};
                        false ->
                            {reply, done, State1#state{waiter = undefined}}
                    end
            end
    end;

handle_call({queue_microtask, Fun}, _From, State = #state{microtasks = MT}) ->
    {reply, ok, wake_waiter(State#state{microtasks = queue:in(Fun, MT)})};

handle_call({next_tick, Fun}, _From, State = #state{next_ticks = NT}) ->
    {reply, ok, wake_waiter(State#state{next_ticks = queue:in(Fun, NT)})};

handle_call({post_callback, Fun}, _From, State = #state{callbacks = CB}) ->
    {reply, ok, wake_waiter(State#state{callbacks = queue:in(Fun, CB)})};

handle_call({async_parked, Pid}, _From, State = #state{running_async = Running, parked_async = Parked}) ->
    State1 = case maps:take(Pid, Running) of
        {MRef, Running1} ->
            State#state{running_async = Running1, parked_async = Parked#{Pid => MRef}};
        error ->
            State
    end,
    {reply, ok, wake_waiter(State1)};

handle_call({async_resumed, Pid}, _From, State) ->
    {reply, ok, wake_waiter(resume_async_pid(Pid, State))};

handle_call({async_yield_microtask, Pid, WakeFun}, _From, State = #state{
    running_async = Running,
    parked_async = Parked,
    microtasks = MT
}) ->
    State1 = case maps:take(Pid, Running) of
        {MRef, Running1} ->
            State#state{running_async = Running1, parked_async = Parked#{Pid => MRef}};
        error ->
            State
    end,
    MT1 = queue:in({async_wake, Pid, WakeFun}, MT),
    {reply, ok, wake_waiter(State1#state{microtasks = MT1})};

handle_call({async_finished, Pid}, _From, State = #state{running_async = Running, parked_async = Parked}) ->
    State1 = remove_async_pid(Pid, Running, Parked, State),
    {reply, ok, wake_waiter(State1)};

handle_call(_Req, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({timer_fired, TimerId}, State = #state{timers = Timers, callbacks = CB}) ->
    case maps:find(TimerId, Timers) of
        {ok, Entry = #{kind := interval, cb := Fun, delay := Delay}} ->
            NewTRef = erlang:send_after(Delay, self(), {timer_fired, TimerId}),
            Timers1 = Timers#{TimerId => Entry#{tref => NewTRef}},
            CB1 = queue:in({timer_cb, TimerId, Fun}, CB),
            {noreply, wake_waiter(State#state{timers = Timers1, callbacks = CB1})};
        {ok, #{cb := Fun}} ->
            Timers1 = maps:remove(TimerId, Timers),
            CB1 = queue:in({timer_cb, TimerId, Fun}, CB),
            {noreply, wake_waiter(State#state{timers = Timers1, callbacks = CB1})};
        error ->
            %% Timer was cleared
            {noreply, State}
    end;

handle_info({'DOWN', _MRef, process, Pid, _Reason}, State = #state{running_async = Running, parked_async = Parked}) ->
    State1 = remove_async_pid(Pid, Running, Parked, State),
    {noreply, wake_waiter(State1)};

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%====================================================================
%% Internal helpers
%%====================================================================

normalize_delay(Ms) when is_integer(Ms), Ms >= 0 -> Ms;
normalize_delay(Ms) when is_float(Ms), Ms >= 0.0 -> trunc(Ms);
normalize_delay(_) -> 0.

pop_live_callback(CB, Cancelled) ->
    case queue:out(CB) of
        {{value, {timer_cb, TimerId, Fun}}, CB1} ->
            case maps:is_key(TimerId, Cancelled) of
                true ->
                    pop_live_callback(CB1, maps:remove(TimerId, Cancelled));
                false ->
                    {ok, Fun, CB1, Cancelled}
            end;
        {{value, Fun}, CB1} ->
            {ok, Fun, CB1, Cancelled};
        {empty, CB1} ->
            {empty, CB1, Cancelled}
    end.

wrap_als(Fun) ->
    case tsbeam_rt:capture_als() of
        [] -> Fun;
        Als -> fun() -> tsbeam_rt:with_als(Als, Fun) end
    end.

is_active(#state{timers = Timers, handles = Handles, running_async = Running}) ->
    (map_size(Handles) > 0) orelse
    (map_size(Running) > 0) orelse
    has_refed_timer(Timers).

has_refed_timer(Timers) ->
    maps:fold(
        fun(_Id, #{refed := Refed}, Acc) -> Acc orelse Refed end,
        false,
        Timers
    ).

wake_waiter(State = #state{waiter = undefined}) ->
    State;
wake_waiter(State = #state{waiter = Pid}) ->
    Pid ! tsbeam_loop_wake,
    State#state{waiter = undefined}.

resume_async_pid(Pid, State = #state{running_async = Running, parked_async = Parked}) ->
    case maps:take(Pid, Parked) of
        {MRef, Parked1} ->
            State#state{running_async = Running#{Pid => MRef}, parked_async = Parked1};
        error ->
            %% Only parked async_spawn processes transition back to running_async;
            %% never insert the main process into running_async.
            State
    end.

remove_async_pid(Pid, Running, Parked, State) ->
    {Running1, MRef1} = case maps:take(Pid, Running) of
        {R1, Rem1} -> {Rem1, R1};
        error -> {Running, undefined}
    end,
    {Parked1, MRef2} = case maps:take(Pid, Parked) of
        {R2, Rem2} -> {Rem2, R2};
        error -> {Parked, undefined}
    end,
    case MRef1 of
        undefined -> ok;
        _ -> erlang:demonitor(MRef1, [flush])
    end,
    case MRef2 of
        undefined -> ok;
        _ -> erlang:demonitor(MRef2, [flush])
    end,
    State#state{running_async = Running1, parked_async = Parked1}.
