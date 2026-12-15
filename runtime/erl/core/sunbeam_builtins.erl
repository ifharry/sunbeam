%%%-------------------------------------------------------------------
%%% @doc JavaScript built-in constructors, globals, Promises, Errors,
%%% JSON, RegExp, Date, Map/Set/WeakMap/WeakSet, ArrayBuffer/DataView/
%%% TypedArrays, Proxy, Reflect, and global utility functions.
%%%-------------------------------------------------------------------
-module(sunbeam_builtins).
-compile({no_auto_import, [map_get/2]}).

%% Main setup & symbols
-export([
    install_globals/1,
    well_known_symbol/1
]).

%% Promise API (also called by sunbeam_rt & node-stdlib)
-export([
    ensure_promise_mgr/0,
    promise_new/0,
    promise_new_settled/2,
    promise_resolve/2,
    promise_reject/2,
    promise_then/3,
    promise_attach_erl/2,
    promise_await/1
]).

%% Error API
-export([
    new_error/2,
    new_error/3
]).

%% Buffer & TypedArray API (also called by sunbeam_js & node-stdlib)
-export([
    buf_new/1,
    buf_new/2,
    buf_bytes/1,
    buf_set_bytes/2,
    typed_array_new/2,
    typed_array_bpe/1,
    typed_array_get/2,
    typed_array_set/3
]).

%% RegExp & String regex integration
-export([
    make_regexp/2,
    regexp_exec/2,
    regexp_exec_entry/3,
    regexp_test/2,
    regexp_test_entry/3,
    string_replace/4,
    string_match/2,
    string_match_all/2,
    string_search/2,
    string_split_regexp/3,
    fast_set_has_items/2,
    fast_map_get_items/2,
    fast_map_has_items/2
]).

%% JSON & numeric parsing
-export([
    json_parse/2,
    json_stringify/3,
    js_parse_int/2,
    js_parse_float/1
]).

%%====================================================================
%% Helpers
%%====================================================================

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
%% Well-known Symbols
%%====================================================================

well_known_symbol(iterator) -> {ts_sym, iterator, <<"Symbol.iterator">>};
well_known_symbol(async_iterator) -> {ts_sym, async_iterator, <<"Symbol.asyncIterator">>};
well_known_symbol(to_string_tag) -> {ts_sym, to_string_tag, <<"Symbol.toStringTag">>};
well_known_symbol(to_primitive) -> {ts_sym, to_primitive, <<"Symbol.toPrimitive">>};
well_known_symbol(has_instance) -> {ts_sym, has_instance, <<"Symbol.hasInstance">>};
well_known_symbol(species) -> {ts_sym, species, <<"Symbol.species">>};
well_known_symbol(is_concat_spreadable) -> {ts_sym, is_concat_spreadable, <<"Symbol.isConcatSpreadable">>};
well_known_symbol(match) -> {ts_sym, match, <<"Symbol.match">>};
well_known_symbol(match_all) -> {ts_sym, match_all, <<"Symbol.matchAll">>};
well_known_symbol(replace) -> {ts_sym, replace, <<"Symbol.replace">>};
well_known_symbol(search) -> {ts_sym, search, <<"Symbol.search">>};
well_known_symbol(split) -> {ts_sym, split, <<"Symbol.split">>};
well_known_symbol(unscopables) -> {ts_sym, unscopables, <<"Symbol.unscopables">>};
well_known_symbol(dispose) -> {ts_sym, dispose, <<"Symbol.dispose">>};
well_known_symbol(async_dispose) -> {ts_sym, async_dispose, <<"Symbol.asyncDispose">>}.

%%====================================================================
%% Global Installation
%%====================================================================

install_globals(GlobalObj) ->
    sunbeam_builtins_proto:install_core_protos(GlobalObj),
    install_errors(GlobalObj),
    install_promise(GlobalObj),
    install_json(GlobalObj),
    install_regexp(GlobalObj),
    install_date(GlobalObj),
    install_collections(GlobalObj),
    install_binary_data(GlobalObj),
    install_proxy_reflect(GlobalObj),
    install_intl(GlobalObj),
    install_global_utils(GlobalObj),
    ok.

%%====================================================================
%% 16-Way Sharded Promise Manager + Lock-Free Settled Fast Paths
%%====================================================================

-define(PMGR_SHARDS, 16).
-define(PT_PMGR, sunbeam_pmgr_shards).

ensure_promise_mgr() ->
    case persistent_term:get(?PT_PMGR, undefined) of
        undefined ->
            start_promise_mgr_pool();
        _ ->
            ok
    end.

start_promise_mgr_pool() ->
    case whereis(sunbeam_promise_mgr) of
        undefined ->
            Self = self(),
            Tag = make_ref(),
            spawn(fun() ->
                try register(sunbeam_promise_mgr, self()) of
                    true ->
                        Shards = list_to_tuple([
                            spawn_link(fun() -> promise_mgr_loop() end)
                            || _ <- lists:seq(1, ?PMGR_SHARDS)
                        ]),
                        persistent_term:put(?PT_PMGR, Shards),
                        Self ! {pmgr_ready, Tag},
                        pmgr_supervisor_wait()
                catch
                    error:badarg ->
                        wait_for_pmgr_pt(50),
                        Self ! {pmgr_ready, Tag}
                end
            end),
            receive
                {pmgr_ready, Tag} -> ok
            after 5000 ->
                error(promise_mgr_start_timeout)
            end;
        _Pid ->
            wait_for_pmgr_pt(50),
            ok
    end.

wait_for_pmgr_pt(0) -> ok;
wait_for_pmgr_pt(N) ->
    case persistent_term:get(?PT_PMGR, undefined) of
        undefined -> timer:sleep(1), wait_for_pmgr_pt(N - 1);
        _ -> ok
    end.

pmgr_supervisor_wait() ->
    receive
        _ -> pmgr_supervisor_wait()
    end.

promise_mgr_call(Ref, Req) ->
    Shards = case persistent_term:get(?PT_PMGR, undefined) of
        undefined ->
            ensure_promise_mgr(),
            persistent_term:get(?PT_PMGR);
        S -> S
    end,
    ShardPid = element((Ref band (?PMGR_SHARDS - 1)) + 1, Shards),
    Tag = make_ref(),
    ShardPid ! {pmgr_call, self(), Tag, Req},
    receive
        {pmgr_reply, Tag, Reply} -> Reply
    end.

promise_mgr_loop() ->
    receive
        {pmgr_call, From, Tag, Req} ->
            Reply = handle_pmgr(Req),
            From ! {pmgr_reply, Tag, Reply},
            promise_mgr_loop();
        _ ->
            promise_mgr_loop()
    end.

handle_pmgr({settle, Ref, NewState, Val}) ->
    case sunbeam_js:get_heap(Ref) of
        #{state := pending, reactions := Reactions} = Entry ->
            sunbeam_gc:barrier({Reactions, Val}),
            ets:insert(sunbeam_heap, {Ref, Entry#{state => NewState, value => Val, reactions => []}}),
            sunbeam_gc:barrier_write(Ref, Val),
            trigger_reactions(lists:reverse(Reactions), NewState, Val),
            ok;
        _ ->
            already_settled
    end;
handle_pmgr({add_reaction, Ref, Reaction}) ->
    sunbeam_gc:barrier_write(Ref, Reaction),
    case sunbeam_js:get_heap(Ref) of
        #{state := pending, reactions := Reactions} = Entry ->
            ets:insert(sunbeam_heap, {Ref, Entry#{reactions => [Reaction | Reactions], handled => true}}),
            queued;
        #{state := State, value := Val} = Entry ->
            ets:insert(sunbeam_heap, {Ref, Entry#{handled => true}}),
            trigger_reactions([Reaction], State, Val),
            settled;
        _ ->
            error
    end;
handle_pmgr({add_waiter, Ref, Pid, WTag}) ->
    case sunbeam_js:get_heap(Ref) of
        #{state := pending, reactions := Reactions} = Entry ->
            ets:insert(sunbeam_heap, {Ref, Entry#{reactions => [{waiter, Pid, WTag} | Reactions], handled => true}}),
            sunbeam_event_loop:async_parked(Pid),
            pending;
        #{state := State, value := Val} = Entry ->
            ets:insert(sunbeam_heap, {Ref, Entry#{handled => true}}),
            sunbeam_event_loop:async_yield_microtask(Pid, fun() ->
                Pid ! {sunbeam_promise_settled, WTag, State, Val}
            end),
            pending;
        _ ->
            Err = new_error(<<"Error">>, <<"Invalid promise">>),
            sunbeam_event_loop:async_yield_microtask(Pid, fun() ->
                Pid ! {sunbeam_promise_settled, WTag, rejected, Err}
            end),
            pending
    end.

trigger_reactions([], _State, _Val) ->
    ok;
trigger_reactions(Reactions, State, Val) ->
    lists:foreach(fun(R) -> trigger_reaction(R, State, Val) end, Reactions).

trigger_reaction({waiter, Pid, WTag}, State, Val) ->
    sunbeam_event_loop:async_resumed(Pid),
    Pid ! {sunbeam_promise_settled, WTag, State, Val},
    ok;
trigger_reaction({erl_cb, CbFun, IsoLoop}, State, Val) when is_pid(IsoLoop) ->
    sunbeam_rt:iso_enqueue_microtask(IsoLoop, fun() -> CbFun(State, Val) end),
    ok;
trigger_reaction({erl_cb, CbFun, _}, State, Val) ->
    sunbeam_event_loop:queue_microtask(fun() -> CbFun(State, Val) end),
    ok;
trigger_reaction({erl_cb, CbFun}, State, Val) ->
    sunbeam_event_loop:queue_microtask(fun() -> CbFun(State, Val) end),
    ok;
trigger_reaction({then, OnFulfilled, OnRejected, ChildPromise, AlsCtx, IsoLoop}, State, Val) when is_pid(IsoLoop) ->
    sunbeam_rt:iso_enqueue_microtask(IsoLoop, fun() ->
        sunbeam_rt:with_als(AlsCtx, fun() ->
            run_then_reaction_arena(State, Val, OnFulfilled, OnRejected, ChildPromise)
        end)
    end),
    ok;
trigger_reaction({then, OnFulfilled, OnRejected, ChildPromise, AlsCtx, _}, State, Val) ->
    trigger_reaction({then, OnFulfilled, OnRejected, ChildPromise, AlsCtx}, State, Val);
trigger_reaction({then, OnFulfilled, OnRejected, ChildPromise, AlsCtx}, State, Val) ->
    sunbeam_event_loop:queue_microtask(fun() ->
        UseArena = persistent_term:get(sunbeam_ref_base, 0) =:= 1099511627776
                   andalso erlang:get(sunbeam_arena_active) =:= undefined
                   andalso erlang:get(sunbeam_init_phase) =/= true,
        case UseArena of
            true ->
                sunbeam_rt:begin_async_arena(),
                try
                    sunbeam_rt:with_als(AlsCtx, fun() ->
                        run_then_reaction_arena(State, Val, OnFulfilled, OnRejected, ChildPromise)
                    end)
                after
                    sunbeam_rt:destroy_req_arena()
                end;
            false ->
                sunbeam_rt:with_als(AlsCtx, fun() ->
                    run_then_reaction(State, Val, OnFulfilled, OnRejected, ChildPromise)
                end)
        end
    end),
    ok.

run_then_reaction_arena(fulfilled, Val, OnFulfilled, _OnRejected, ChildPromise) ->
    case is_js_fn(OnFulfilled) of
        true ->
            try
                Res = sunbeam_rt:call1(OnFulfilled, undefined, Val),
                sunbeam_rt:flush_deferred_escapes(),
                Promoted = sunbeam_rt:promote_async_return_val(Res),
                promise_resolve(ChildPromise, Promoted)
            catch
                throw:{ts_throw, Err} ->
                    sunbeam_rt:flush_deferred_escapes(),
                    promise_reject(ChildPromise, sunbeam_rt:promote_async_return_val(Err));
                C:R:S ->
                    sunbeam_rt:flush_deferred_escapes(),
                    promise_reject(ChildPromise, sunbeam_rt:promote_async_return_val(sunbeam_rt:catch_error(C, R, S)))
            end;
        false ->
            promise_resolve(ChildPromise, Val)
    end;
run_then_reaction_arena(rejected, Reason, _OnFulfilled, OnRejected, ChildPromise) ->
    case is_js_fn(OnRejected) of
        true ->
            try
                Res = sunbeam_rt:call1(OnRejected, undefined, Reason),
                sunbeam_rt:flush_deferred_escapes(),
                Promoted = sunbeam_rt:promote_async_return_val(Res),
                promise_resolve(ChildPromise, Promoted)
            catch
                throw:{ts_throw, Err} ->
                    sunbeam_rt:flush_deferred_escapes(),
                    promise_reject(ChildPromise, sunbeam_rt:promote_async_return_val(Err));
                C:R:S ->
                    sunbeam_rt:flush_deferred_escapes(),
                    promise_reject(ChildPromise, sunbeam_rt:promote_async_return_val(sunbeam_rt:catch_error(C, R, S)))
            end;
        false ->
            promise_reject(ChildPromise, Reason)
    end.

run_then_reaction(fulfilled, Val, OnFulfilled, _OnRejected, ChildPromise) ->
    case is_js_fn(OnFulfilled) of
        true ->
            try
                Res = sunbeam_rt:call1(OnFulfilled, undefined, Val),
                promise_resolve(ChildPromise, Res)
            catch
                throw:{ts_throw, Err} -> promise_reject(ChildPromise, Err);
                C:R:S -> promise_reject(ChildPromise, sunbeam_rt:catch_error(C, R, S))
            end;
        false ->
            promise_resolve(ChildPromise, Val)
    end;
run_then_reaction(rejected, Reason, _OnFulfilled, OnRejected, ChildPromise) ->
    case is_js_fn(OnRejected) of
        true ->
            try
                Res = sunbeam_rt:call1(OnRejected, undefined, Reason),
                promise_resolve(ChildPromise, Res)
            catch
                throw:{ts_throw, Err} -> promise_reject(ChildPromise, Err);
                C:R:S -> promise_reject(ChildPromise, sunbeam_rt:catch_error(C, R, S))
            end;
        false ->
            promise_reject(ChildPromise, Reason)
    end.

is_js_fn({ts_fn, _}) -> true;
is_js_fn({ts_fast_fn, _, _, _, _}) -> true;
is_js_fn(_) -> false.

promise_new() ->
    Ref = sunbeam_rt:alloc_global_ref(),
    Proto = sunbeam_rt:get_state({proto, promise}, undefined),
    Entry = #{
        type => promise,
        state => pending,
        value => undefined,
        reactions => [],
        handled => false,
        props => #{},
        rorder => [],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_promise, Ref}.

promise_attach_erl({ts_promise, Ref}, CbFun) ->
    sunbeam_rt:flush_deferred_escapes(),
    sunbeam_rt:maybe_escape_val(CbFun),
    IsoLoop = erlang:get(sunbeam_iso_loop),
    Reaction = {erl_cb, CbFun, IsoLoop},
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{state := State, value := Val}}] when State =/= pending ->
            trigger_reaction(Reaction, State, Val),
            ok;
        _ ->
            _ = promise_mgr_call(Ref, {add_reaction, Ref, Reaction}),
            ok
    end.

promise_resolve({ts_promise, Ref} = Self, {ts_promise, Ref}) ->
    promise_reject(Self, new_error(<<"TypeError">>, <<"Chaining cycle detected for promise">>));
promise_resolve({ts_promise, _} = Self, {ts_promise, _OtherRef} = Other) ->
    promise_attach_erl(Other, fun
        (fulfilled, V) -> promise_resolve(Self, V);
        (rejected, R) -> promise_reject(Self, R)
    end),
    ok;
promise_resolve({ts_promise, Ref} = Self, Val) ->
    sunbeam_rt:maybe_escape_val(Val),
    %% Check if Val is a custom thenable
    case sunbeam_js:is_object_like(Val) of
        true ->
            case (try sunbeam_js:get_prop(Val, <<"then">>) catch _:_ -> undefined end) of
                ThenFn when is_tuple(ThenFn), (element(1, ThenFn) =:= ts_fn orelse element(1, ThenFn) =:= ts_fast_fn) ->
                    sunbeam_rt:escape_req_arena(),
                    ResFn = sunbeam_rt:make_native_fn(fun(_, Args) -> promise_resolve(Self, arg(Args, 0)), undefined end, <<>>, 1),
                    RejFn = sunbeam_rt:make_native_fn(fun(_, Args) -> promise_reject(Self, arg(Args, 0)), undefined end, <<>>, 1),
                    try sunbeam_rt:call(ThenFn, Val, [ResFn, RejFn])
                    catch throw:{ts_throw, E} -> promise_reject(Self, E)
                    end,
                    ok;
                _ ->
                    _ = promise_mgr_call(Ref, {settle, Ref, fulfilled, Val}),
                    ok
            end;
        false ->
            _ = promise_mgr_call(Ref, {settle, Ref, fulfilled, Val}),
            ok
    end.

promise_reject({ts_promise, Ref}, Reason) ->
    sunbeam_rt:maybe_escape_val(Reason),
    _ = promise_mgr_call(Ref, {settle, Ref, rejected, Reason}),
    ok.

promise_then({ts_promise, Ref}, OnFulfilled, OnRejected) ->
    sunbeam_rt:flush_deferred_escapes(),
    sunbeam_rt:maybe_escape_val(OnFulfilled),
    sunbeam_rt:maybe_escape_val(OnRejected),
    Child = promise_new(),
    AlsCtx = sunbeam_rt:capture_als(),
    sunbeam_rt:maybe_escape_val(AlsCtx),
    IsoLoop = erlang:get(sunbeam_iso_loop),
    Reaction = {then, OnFulfilled, OnRejected, Child, AlsCtx, IsoLoop},
    %% Fast lock-free path when promise is already settled!
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{state := State, value := Val}}] when State =/= pending ->
            trigger_reaction(Reaction, State, Val),
            Child;
        _ ->
            _ = promise_mgr_call(Ref, {add_reaction, Ref, Reaction}),
            Child
    end.

promise_await({ts_promise, Ref}) ->
    %% Fast lock-free path when promise is already settled!
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{state := State, value := Val}}] when State =/= pending ->
            case get(sunbeam_in_async_proc) of
                true ->
                    case erlang:get(sunbeam_iso_loop) of
                        IsoLoop when is_pid(IsoLoop) ->
                            %% Caller (`sunbeam_rt:await/1`) released & re-acquires `IsoLoop`,
                            %% which drains any queued isolate microtasks in strict FIFO order
                            %% with zero global `sunbeam_event_loop` serialization!
                            case State of
                                fulfilled -> Val;
                                rejected -> sunbeam_rt:throw_js(Val)
                            end;
                        _ ->
                            WTag = make_ref(),
                            Self = self(),
                            sunbeam_gc:mark_parked({ts_promise, Ref}),
                            sunbeam_event_loop:async_yield_microtask(Self, fun() ->
                                Self ! {sunbeam_promise_settled, WTag, State, Val}
                            end),
                            receive
                                {sunbeam_promise_settled, WTag, fulfilled, V} ->
                                    sunbeam_gc:mark_active(),
                                    V;
                                {sunbeam_promise_settled, WTag, rejected, R} ->
                                    sunbeam_gc:mark_active(),
                                    sunbeam_rt:throw_js(R)
                            end
                    end;
                _ ->
                    sunbeam_event_loop:drain_microtasks(),
                    case State of
                        fulfilled -> Val;
                        rejected -> sunbeam_rt:throw_js(Val)
                    end
            end;
        _ ->
            WTag = make_ref(),
            Self = self(),
            case get(sunbeam_in_async_proc) of
                true -> sunbeam_gc:mark_parked({ts_promise, Ref});
                _ -> ok
            end,
            pending = promise_mgr_call(Ref, {add_waiter, Ref, Self, WTag}),
            {State, Res} = case get(sunbeam_in_async_proc) of
                true ->
                    receive
                        {sunbeam_promise_settled, WTag, S, V} ->
                            sunbeam_gc:mark_active(),
                            {S, V}
                    end;
                _ ->
                    %% Top-level `await` (or await on main/non-async process): pump event loop!
                    sunbeam_event_loop:drain_until_settled(WTag)
            end,
            case State of
                fulfilled -> Res;
                rejected -> sunbeam_rt:throw_js(Res)
            end
    end.

install_promise(GlobalObj) ->
    ObjProto = sunbeam_rt:get_state({proto, object}, null),
    PromiseProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, promise}, PromiseProto),

    PromiseCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        Executor = arg(Args, 0),
        P = promise_new(),
        SettledCell = sunbeam_rt:cell_new(false),
        ResolveFn = sunbeam_rt:make_native_fn(fun(_, RArgs) ->
            case sunbeam_rt:cell_get(SettledCell) of
                true -> undefined;
                false ->
                    sunbeam_rt:cell_set(SettledCell, true),
                    promise_resolve(P, arg(RArgs, 0)),
                    undefined
            end
        end, <<"resolve">>, 1),
        RejectFn = sunbeam_rt:make_native_fn(fun(_, RArgs) ->
            case sunbeam_rt:cell_get(SettledCell) of
                true -> undefined;
                false ->
                    sunbeam_rt:cell_set(SettledCell, true),
                    promise_reject(P, arg(RArgs, 0)),
                    undefined
            end
        end, <<"reject">>, 1),
        try
            sunbeam_rt:call(Executor, undefined, [ResolveFn, RejectFn])
        catch
            throw:{ts_throw, Err} ->
                case sunbeam_rt:cell_get(SettledCell) of
                    false ->
                        sunbeam_rt:cell_set(SettledCell, true),
                        promise_reject(P, Err);
                    true -> ok
                end
        end,
        P
    end, <<"Promise">>, 1),
    def_const(PromiseCtor, <<"prototype">>, PromiseProto),
    def_prop(PromiseProto, <<"constructor">>, PromiseCtor),
    def_const(PromiseProto, well_known_symbol(to_string_tag), <<"Promise">>),
    sunbeam_rt:put_state({ctor, promise}, PromiseCtor),

    def_fn(PromiseProto, <<"then">>, 2, fun(This, Args) ->
        promise_then(This, arg(Args, 0), arg(Args, 1))
    end),
    def_fn(PromiseProto, <<"catch">>, 1, fun(This, Args) ->
        promise_then(This, undefined, arg(Args, 0))
    end),
    def_fn(PromiseProto, <<"finally">>, 1, fun(This, Args) ->
        OnFinally = arg(Args, 0),
        case is_js_fn(OnFinally) of
            true ->
                OnF = sunbeam_rt:make_native_fn(fun(_, FArgs) ->
                    Val = arg(FArgs, 0),
                    Res = sunbeam_rt:call(OnFinally, undefined, []),
                    promise_then(promise_resolve_val(Res),
                        sunbeam_rt:make_native_fn(fun(_, _) -> Val end, <<>>, 0),
                        undefined)
                end, <<>>, 1),
                OnR = sunbeam_rt:make_native_fn(fun(_, RArgs) ->
                    Reason = arg(RArgs, 0),
                    Res = sunbeam_rt:call(OnFinally, undefined, []),
                    promise_then(promise_resolve_val(Res),
                        sunbeam_rt:make_native_fn(fun(_, _) -> sunbeam_rt:throw_js(Reason) end, <<>>, 0),
                        undefined)
                end, <<>>, 1),
                promise_then(This, OnF, OnR);
            _ ->
                promise_then(This, OnFinally, OnFinally)
        end
    end),

    %% Static methods
    def_fn(PromiseCtor, <<"resolve">>, 1, fun(_, Args) -> promise_resolve_val(arg(Args, 0)) end),
    def_fn(PromiseCtor, <<"reject">>, 1, fun(_, Args) ->
        promise_new_settled(rejected, arg(Args, 0))
    end),
    def_fn(PromiseCtor, <<"withResolvers">>, 0, fun(_, _) ->
        P = promise_new(),
        ResFn = sunbeam_rt:make_native_fn(fun(_, A) -> promise_resolve(P, arg(A, 0)), undefined end, <<"resolve">>, 1),
        RejFn = sunbeam_rt:make_native_fn(fun(_, A) -> promise_reject(P, arg(A, 0)), undefined end, <<"reject">>, 1),
        sunbeam_js:new_object([{<<"promise">>, P}, {<<"resolve">>, ResFn}, {<<"reject">>, RejFn}])
    end),
    def_fn(PromiseCtor, <<"all">>, 1, fun(_, Args) -> promise_all(arg(Args, 0)) end),
    def_fn(PromiseCtor, <<"race">>, 1, fun(_, Args) -> promise_race(arg(Args, 0)) end),
    def_fn(PromiseCtor, <<"allSettled">>, 1, fun(_, Args) -> promise_all_settled(arg(Args, 0)) end),
    def_fn(PromiseCtor, <<"any">>, 1, fun(_, Args) -> promise_any(arg(Args, 0)) end),

    def_prop(GlobalObj, <<"Promise">>, PromiseCtor),
    ok.

promise_new_settled(State, Val) ->
    sunbeam_rt:maybe_escape_val(Val),
    Ref = sunbeam_rt:alloc_global_ref(),
    Proto = sunbeam_rt:get_state({proto, promise}, undefined),
    Entry = #{
        type => promise,
        state => State,
        value => Val,
        reactions => [],
        handled => false,
        props => #{},
        rorder => [],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_promise, Ref}.

promise_resolve_val({ts_promise, _} = P) -> P;
promise_resolve_val(Val) ->
    case sunbeam_js:is_object_like(Val) of
        false ->
            promise_new_settled(fulfilled, Val);
        true ->
            P = promise_new(),
            promise_resolve(P, Val),
            P
    end.

alloc_sized_array(Len) ->
    Ref = sunbeam_rt:alloc_global_ref(),
    ets:insert(sunbeam_arr_len, {Ref, Len, 0, mutable}),
    {ts_arr, Ref}.

promise_all(Iterable) ->
    Items = collect_iterable(Iterable),
    Total = length(Items),
    case Total of
        0 ->
            promise_new_settled(fulfilled, sunbeam_js:new_array());
        _ ->
            {ts_arr, ResRef} = ResArr = alloc_sized_array(Total),
            promise_all_scan(Items, 0, ResRef, ResArr, [])
    end.

%% Fast lock-free scan: directly fills already-fulfilled promises and non-thenable values
%% without allocating intermediate Promises or queuing global event-loop microtasks!
promise_all_scan([], _Idx, _ResRef, ResArr, []) ->
    promise_new_settled(fulfilled, ResArr);
promise_all_scan([], _Idx, ResRef, ResArr, Pending) ->
    Out = promise_new(),
    RemRef = atomics:new(1, [{signed, true}]),
    atomics:put(RemRef, 1, length(Pending)),
    lists:foreach(
        fun({Idx, P}) ->
            promise_attach_erl(P, fun
                (fulfilled, Val) ->
                    sunbeam_rt:maybe_escape_val(Val),
                    ets:insert(sunbeam_arr_elems, {{ResRef, Idx}, Val}),
                    sunbeam_gc:barrier_write(ResRef, Val),
                    case atomics:sub_get(RemRef, 1, 1) of
                        0 -> promise_resolve(Out, ResArr);
                        _ -> ok
                    end;
                (rejected, Reason) ->
                    promise_reject(Out, Reason)
            end)
        end,
        lists:reverse(Pending)
    ),
    Out;
promise_all_scan([{ts_promise, PRef} = P | Rest], Idx, ResRef, ResArr, Pending) ->
    case ets:lookup(sunbeam_heap, PRef) of
        [{PRef, #{state := fulfilled, value := Val}}] ->
            ets:insert(sunbeam_arr_elems, {{ResRef, Idx}, Val}),
            sunbeam_gc:barrier_write(ResRef, Val),
            promise_all_scan(Rest, Idx + 1, ResRef, ResArr, Pending);
        [{PRef, #{state := rejected, value := Reason}}] ->
            promise_new_settled(rejected, Reason);
        _ ->
            promise_all_scan(Rest, Idx + 1, ResRef, ResArr, [{Idx, P} | Pending])
    end;
promise_all_scan([Item | Rest], Idx, ResRef, ResArr, Pending)
  when is_integer(Item); is_float(Item); is_binary(Item); is_atom(Item) ->
    ets:insert(sunbeam_arr_elems, {{ResRef, Idx}, Item}),
    promise_all_scan(Rest, Idx + 1, ResRef, ResArr, Pending);
promise_all_scan([Item | Rest], Idx, ResRef, ResArr, Pending) ->
    case sunbeam_js:is_object_like(Item) of
        true ->
            case (try sunbeam_js:get_prop(Item, <<"then">>) catch _:_ -> undefined end) of
                ThenFn when is_tuple(ThenFn), (element(1, ThenFn) =:= ts_fn orelse element(1, ThenFn) =:= ts_fast_fn) ->
                    P = promise_resolve_val(Item),
                    promise_all_scan(Rest, Idx + 1, ResRef, ResArr, [{Idx, P} | Pending]);
                _ ->
                    sunbeam_rt:maybe_escape_val(Item),
                    ets:insert(sunbeam_arr_elems, {{ResRef, Idx}, Item}),
                    sunbeam_gc:barrier_write(ResRef, Item),
                    promise_all_scan(Rest, Idx + 1, ResRef, ResArr, Pending)
            end;
        false ->
            sunbeam_rt:maybe_escape_val(Item),
            ets:insert(sunbeam_arr_elems, {{ResRef, Idx}, Item}),
            sunbeam_gc:barrier_write(ResRef, Item),
            promise_all_scan(Rest, Idx + 1, ResRef, ResArr, Pending)
    end.

promise_race(Iterable) ->
    Items = collect_iterable(Iterable),
    Out = promise_new(),
    lists:foreach(
        fun(Item) ->
            P = promise_resolve_val(Item),
            promise_attach_erl(P, fun
                (fulfilled, Val) -> promise_resolve(Out, Val);
                (rejected, Reason) -> promise_reject(Out, Reason)
            end)
        end,
        Items
    ),
    Out.

promise_all_settled(Iterable) ->
    Items = collect_iterable(Iterable),
    Out = promise_new(),
    Total = length(Items),
    case Total of
        0 ->
            promise_resolve(Out, sunbeam_js:new_array()),
            Out;
        _ ->
            {ts_arr, ResRef} = ResArr = alloc_sized_array(Total),
            RemRef = atomics:new(1, [{signed, true}]),
            atomics:put(RemRef, 1, Total),
            lists:foldl(
                fun(Item, Idx) ->
                    P = promise_resolve_val(Item),
                    promise_attach_erl(P, fun
                        (fulfilled, Val) ->
                            Obj = sunbeam_js:new_object([{<<"status">>, <<"fulfilled">>}, {<<"value">>, Val}]),
                            ets:insert(sunbeam_arr_elems, {{ResRef, Idx}, Obj}),
                            sunbeam_gc:barrier_write(ResRef, Obj),
                            case atomics:sub_get(RemRef, 1, 1) of
                                0 -> promise_resolve(Out, ResArr);
                                _ -> ok
                            end;
                        (rejected, Reason) ->
                            Obj = sunbeam_js:new_object([{<<"status">>, <<"rejected">>}, {<<"reason">>, Reason}]),
                            ets:insert(sunbeam_arr_elems, {{ResRef, Idx}, Obj}),
                            sunbeam_gc:barrier_write(ResRef, Obj),
                            case atomics:sub_get(RemRef, 1, 1) of
                                0 -> promise_resolve(Out, ResArr);
                                _ -> ok
                            end
                    end),
                    Idx + 1
                end,
                0,
                Items
            ),
            Out
    end.

promise_any(Iterable) ->
    Items = collect_iterable(Iterable),
    Out = promise_new(),
    Total = length(Items),
    case Total of
        0 ->
            Err = make_aggregate_error(sunbeam_js:new_array(), <<"All promises were rejected">>),
            promise_reject(Out, Err),
            Out;
        _ ->
            {ts_arr, ErrsRef} = ErrsArr = alloc_sized_array(Total),
            RemRef = atomics:new(1, [{signed, true}]),
            atomics:put(RemRef, 1, Total),
            lists:foldl(
                fun(Item, Idx) ->
                    P = promise_resolve_val(Item),
                    promise_attach_erl(P, fun
                        (fulfilled, Val) ->
                            promise_resolve(Out, Val);
                        (rejected, Reason) ->
                            ets:insert(sunbeam_arr_elems, {{ErrsRef, Idx}, Reason}),
                            sunbeam_gc:barrier_write(ErrsRef, Reason),
                            case atomics:sub_get(RemRef, 1, 1) of
                                0 -> promise_reject(Out, make_aggregate_error(ErrsArr, <<"All promises were rejected">>));
                                _ -> ok
                            end
                    end),
                    Idx + 1
                end,
                0,
                Items
            ),
            Out
    end.

collect_iterable({ts_arr, Ref} = Arr) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined) of
                undefined ->
                    Iter = sunbeam_js:get_iterator(Arr),
                    collect_iter_loop(Iter, []);
                _ ->
                    sunbeam_js:array_to_list(Arr)
            end;
        _ ->
            Iter = sunbeam_js:get_iterator(Arr),
            collect_iter_loop(Iter, [])
    end;
collect_iterable(Iterable) ->
    Iter = sunbeam_js:get_iterator(Iterable),
    collect_iter_loop(Iter, []).

collect_iterable_or_array_like(Src) ->
    IterSym = well_known_symbol(iterator),
    case Src of
        Str when is_binary(Str) ->
            collect_iterable(Str);
        _ ->
            case sunbeam_js:get_prop(Src, IterSym) of
                Fn when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
                    collect_iterable(Src);
                _ ->
                    Len = sunbeam_js:to_uint32(sunbeam_js:get_prop(Src, <<"length">>)),
                    [sunbeam_js:get_prop(Src, I) || I <- lists:seq(0, Len - 1)]
            end
    end.

collect_iter_loop(Iter, Acc) ->
    case sunbeam_js:iter_next(Iter) of
        {more, V} -> collect_iter_loop(Iter, [V | Acc]);
        done -> lists:reverse(Acc)
    end.

%%====================================================================
%% Errors
%%====================================================================

install_errors(GlobalObj) ->
    ObjProto = sunbeam_rt:get_state({proto, object}, null),
    ErrProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, error}, ErrProto),

    def_prop(ErrProto, <<"name">>, <<"Error">>),
    def_prop(ErrProto, <<"message">>, <<>>),
    def_fn(ErrProto, <<"toString">>, 0, fun(This, _) ->
        Name = case sunbeam_js:get_prop(This, <<"name">>) of
            undefined -> <<"Error">>;
            N -> sunbeam_js:to_string(N)
        end,
        Msg = case sunbeam_js:get_prop(This, <<"message">>) of
            undefined -> <<>>;
            M -> sunbeam_js:to_string(M)
        end,
        case {Name, Msg} of
            {<<>>, _} -> Msg;
            {_, <<>>} -> Name;
            _ -> <<Name/binary, ": ", Msg/binary>>
        end
    end),

    ErrCtor = make_error_ctor(<<"Error">>, ErrProto),
    def_prop(ErrCtor, <<"stackTraceLimit">>, 10),
    def_fn(ErrCtor, <<"captureStackTrace">>, 2, fun(_, Args) ->
        Target = arg(Args, 0),
        case sunbeam_js:is_object_like(Target) of
            true ->
                StackVal = build_error_stack(Target, ErrCtor),
                sunbeam_js:define_property(Target, <<"stack">>, #{
                    value => StackVal, writable => true, enumerable => false, configurable => true
                });
            false -> ok
        end,
        undefined
    end),
    def_prop(GlobalObj, <<"Error">>, ErrCtor),
    sunbeam_rt:put_state({ctor, error}, ErrCtor),

    SubTypes = [
        <<"TypeError">>, <<"RangeError">>, <<"SyntaxError">>,
        <<"ReferenceError">>, <<"URIError">>, <<"EvalError">>
    ],
    lists:foreach(
        fun(TypeBin) ->
            SubProto = sunbeam_js:new_object_with_proto(ErrProto),
            def_prop(SubProto, <<"name">>, TypeBin),
            def_prop(SubProto, <<"message">>, <<>>),
            sunbeam_rt:put_state({proto, error_key(TypeBin)}, SubProto),
            SubCtor = make_error_ctor(TypeBin, SubProto),
            sunbeam_js:set_proto(SubCtor, ErrCtor),
            def_prop(GlobalObj, TypeBin, SubCtor)
        end,
        SubTypes
    ),

    %% AggregateError(errors, message, options)
    AggProto = sunbeam_js:new_object_with_proto(ErrProto),
    def_prop(AggProto, <<"name">>, <<"AggregateError">>),
    def_prop(AggProto, <<"message">>, <<>>),
    sunbeam_rt:put_state({proto, aggregate_error}, AggProto),
    AggCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        Errs = sunbeam_js:new_array(collect_iterable(arg(Args, 0))),
        Msg = case arg(Args, 1) of
            undefined -> <<>>;
            M -> sunbeam_js:to_string(M)
        end,
        Err = make_aggregate_error(Errs, Msg),
        maybe_set_cause(Err, arg(Args, 2)),
        Err
    end, <<"AggregateError">>, 2),
    def_const(AggCtor, <<"prototype">>, AggProto),
    def_prop(AggProto, <<"constructor">>, AggCtor),
    sunbeam_js:set_proto(AggCtor, ErrCtor),
    def_prop(GlobalObj, <<"AggregateError">>, AggCtor),
    ok.

make_error_ctor(TypeBin, Proto) ->
    Ctor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        Msg = case arg(Args, 0) of
            undefined -> <<>>;
            M -> sunbeam_js:to_string(M)
        end,
        Err = new_error(TypeBin, Msg),
        maybe_set_cause(Err, arg(Args, 1)),
        case sunbeam_rt:get_state({ctor, error}, undefined) of
            undefined -> ok;
            ErrCtor ->
                case sunbeam_js:get_prop(ErrCtor, <<"prepareStackTrace">>) of
                    Fn when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
                        StackVal = build_error_stack(Err, ErrCtor),
                        sunbeam_js:define_property(Err, <<"stack">>, #{
                            value => StackVal, writable => true, enumerable => false, configurable => true
                        });
                    _ -> ok
                end
        end,
        Err
    end, TypeBin, 1),
    def_const(Ctor, <<"prototype">>, Proto),
    def_prop(Proto, <<"constructor">>, Ctor),
    Ctor.

build_error_stack(Target, ErrCtor) ->
    Limit = case sunbeam_js:get_prop(ErrCtor, <<"stackTraceLimit">>) of
        N when is_integer(N), N >= 0 -> N;
        F when is_float(F), F >= 0.0 -> trunc(F);
        {ts_num, inf} -> 100;
        _ -> 10
    end,
    CallSites = capture_call_sites(Limit),
    case sunbeam_js:get_prop(ErrCtor, <<"prepareStackTrace">>) of
        PrepFn when is_tuple(PrepFn), (element(1, PrepFn) =:= ts_fn orelse element(1, PrepFn) =:= ts_fast_fn) ->
            sunbeam_rt:call(PrepFn, ErrCtor, [Target, sunbeam_js:new_array(CallSites)]);
        _ ->
            Name = case sunbeam_js:get_prop(Target, <<"name">>) of
                B when is_binary(B), byte_size(B) > 0 -> B;
                _ -> <<"Error">>
            end,
            Msg = case sunbeam_js:get_prop(Target, <<"message">>) of
                M when is_binary(M), byte_size(M) > 0 -> <<": ", M/binary>>;
                _ -> <<>>
            end,
            Lines = [<<"    at ", (sunbeam_rt:call_method(CS, <<"toString">>, []))/binary>> || CS <- CallSites],
            iolist_to_binary(lists:join(<<"\n">>, [<<Name/binary, Msg/binary>> | Lines]))
    end.

capture_call_sites(Limit) ->
    {current_stacktrace, RawFrames} = erlang:process_info(self(), current_stacktrace),
    Filtered = lists:filter(
        fun({Mod, _Fun, _Arity, _Info}) -> not is_internal_stack_mod(Mod) end,
        RawFrames
    ),
    Frames0 = case Filtered of
        [] -> [{anonymous, anonymous, 0, [{file, "<anonymous>"}, {line, 1}]}];
        _ -> Filtered
    end,
    %% Ensure at least 3 frames exist (so depd's stack[1]/stack[2] after slice(1) never hits undefined)
    Frames1 = pad_frames(Frames0, 3),
    Truncated = lists:sublist(Frames1, Limit),
    [make_call_site(Frame) || Frame <- Truncated].

is_internal_stack_mod(sunbeam_builtins) -> true;
is_internal_stack_mod(sunbeam_builtins_proto) -> true;
is_internal_stack_mod(sunbeam_rt) -> true;
is_internal_stack_mod(sunbeam_js) -> true;
is_internal_stack_mod(sunbeam_otp) -> true;
is_internal_stack_mod(sunbeam_event_loop) -> true;
is_internal_stack_mod(erl_eval) -> true;
is_internal_stack_mod(proc_lib) -> true;
is_internal_stack_mod(_) -> false.

pad_frames(Frames, MinLen) when length(Frames) >= MinLen -> Frames;
pad_frames(Frames, MinLen) ->
    Last = lists:last(Frames),
    pad_frames(Frames ++ [Last], MinLen).

make_call_site({Mod, Fun, _Arity, Info}) ->
    FileBin = case proplists:get_value(file, Info) of
        F when is_list(F), F =/= [] -> unicode:characters_to_binary(F);
        F when is_binary(F), byte_size(F) > 0 -> F;
        _ ->
            case sunbeam_rt:cjs_filename(Mod) of
                <<>> -> atom_to_binary(Mod, utf8);
                Path -> Path
            end
    end,
    Line = proplists:get_value(line, Info, 1),
    FnName = case Fun of
        '__sunbeam_init' -> null;
        anonymous -> null;
        _ -> atom_to_binary(Fun, utf8)
    end,
    LocStr = <<FileBin/binary, ":", (integer_to_binary(Line))/binary, ":1">>,
    FullStr = case FnName of
        null -> LocStr;
        _ -> <<FnName/binary, " (", LocStr/binary, ")">>
    end,
    CS = sunbeam_js:new_object(),
    def_fn(CS, <<"getThis">>, 0, fun(_, _) -> undefined end),
    def_fn(CS, <<"getTypeName">>, 0, fun(_, _) -> null end),
    def_fn(CS, <<"getFunction">>, 0, fun(_, _) -> undefined end),
    def_fn(CS, <<"getFunctionName">>, 0, fun(_, _) -> FnName end),
    def_fn(CS, <<"getMethodName">>, 0, fun(_, _) -> null end),
    def_fn(CS, <<"getFileName">>, 0, fun(_, _) -> FileBin end),
    def_fn(CS, <<"getLineNumber">>, 0, fun(_, _) -> Line end),
    def_fn(CS, <<"getColumnNumber">>, 0, fun(_, _) -> 1 end),
    def_fn(CS, <<"getEvalOrigin">>, 0, fun(_, _) -> undefined end),
    def_fn(CS, <<"isToplevel">>, 0, fun(_, _) -> true end),
    def_fn(CS, <<"isEval">>, 0, fun(_, _) -> false end),
    def_fn(CS, <<"isNative">>, 0, fun(_, _) -> false end),
    def_fn(CS, <<"isConstructor">>, 0, fun(_, _) -> false end),
    def_fn(CS, <<"isAsync">>, 0, fun(_, _) -> false end),
    def_fn(CS, <<"isPromiseAll">>, 0, fun(_, _) -> false end),
    def_fn(CS, <<"getPromiseIndex">>, 0, fun(_, _) -> null end),
    def_fn(CS, <<"toString">>, 0, fun(_, _) -> FullStr end),
    CS.

maybe_set_cause(Err, Opts) ->
    case sunbeam_js:is_object_like(Opts) of
        true ->
            case sunbeam_js:has_prop(<<"cause">>, Opts) of
                true ->
                    sunbeam_js:define_property(Err, <<"cause">>, #{
                        value => sunbeam_js:get_prop(Opts, <<"cause">>),
                        writable => true, enumerable => false, configurable => true
                    });
                false -> ok
            end;
        false -> ok
    end.

make_aggregate_error(ErrsArr, MsgBin) ->
    Err = new_error(<<"AggregateError">>, MsgBin),
    sunbeam_js:define_property(Err, <<"errors">>, #{
        value => ErrsArr, writable => true, enumerable => false, configurable => true
    }),
    Err.

new_error(TypeBin, MsgBin) ->
    Stack = <<TypeBin/binary, ": ", MsgBin/binary>>,
    new_error(TypeBin, MsgBin, Stack).

new_error(TypeBin, MsgBin, StackBin) ->
    Ref = sunbeam_js:alloc_ref(),
    Proto = sunbeam_rt:get_state({proto, error_key(TypeBin)}, sunbeam_rt:get_state({proto, error}, undefined)),
    FullStack = case StackBin of
        <<>> -> <<TypeBin/binary, ": ", MsgBin/binary>>;
        _ ->
            Header = <<TypeBin/binary, ": ", MsgBin/binary>>,
            case binary:match(StackBin, Header) of
                {0, _} -> StackBin;
                _ -> <<Header/binary, "\n", StackBin/binary>>
            end
    end,
    Props = #{
        <<"name">> => {desc, #{value => TypeBin, writable => true, enumerable => false, configurable => true}},
        <<"message">> => {desc, #{value => MsgBin, writable => true, enumerable => false, configurable => true}},
        <<"stack">> => {desc, #{value => FullStack, writable => true, enumerable => false, configurable => true}}
    },
    Entry = #{
        type => err,
        name => TypeBin,
        message => MsgBin,
        stack => FullStack,
        props => Props,
        rorder => [<<"stack">>, <<"message">>, <<"name">>],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap(Ref, Entry),
    {ts_err, Ref}.

error_key(<<"Error">>) -> error;
error_key(<<"TypeError">>) -> type_error;
error_key(<<"RangeError">>) -> range_error;
error_key(<<"SyntaxError">>) -> syntax_error;
error_key(<<"ReferenceError">>) -> reference_error;
error_key(<<"URIError">>) -> uri_error;
error_key(<<"EvalError">>) -> eval_error;
error_key(<<"AggregateError">>) -> aggregate_error;
error_key(_) -> error.

%%====================================================================
%% JSON
%%====================================================================

install_json(GlobalObj) ->
    Json = sunbeam_js:new_object(),
    def_const(Json, well_known_symbol(to_string_tag), <<"JSON">>),
    def_fn(Json, <<"parse">>, 2, fun(_, Args) ->
        json_parse(arg(Args, 0), arg(Args, 1))
    end),
    def_fn(Json, <<"stringify">>, 3, fun(_, Args) ->
        json_stringify(arg(Args, 0), arg(Args, 1), arg(Args, 2))
    end),
    def_prop(GlobalObj, <<"JSON">>, Json),
    ok.

json_parse(TextVal, Reviver) ->
    Bin = sunbeam_js:to_string(TextVal),
    ObjProto = sunbeam_rt:get_state({proto, object}, null),
    Dec = #{
        object_start => fun(_Acc) -> {#{}, []} end,
        object_push => fun(K, V, {P, O}) ->
            P1 = P#{K => {v, V}},
            O1 = case maps:is_key(K, P) of true -> O; false -> [K | O] end,
            {P1, O1}
        end,
        object_finish => fun({P, O}, OldAcc) ->
            Ref = sunbeam_js:alloc_ref(),
            sunbeam_js:put_heap_new(Ref, #{
                type => obj,
                props => P,
                rorder => O,
                proto => ObjProto,
                extensible => true
            }),
            {{ts_obj, Ref}, OldAcc}
        end,
        array_start => fun(_Acc) -> {[], 0} end,
        array_push => fun(V, {Rev, I}) -> {[V | Rev], I + 1} end,
        array_finish => fun({Rev, Len}, OldAcc) ->
            {sunbeam_js:new_array_rev(Rev, Len), OldAcc}
        end
    },
    JsVal = try
        case json:decode(Bin, ok, Dec) of
            {Val, ok, <<>>} -> Val;
            _ -> erlang:error(trailing_garbage)
        end
    catch
        _:Reason ->
            Msg = iolist_to_binary(io_lib:format("JSON.parse error: ~p", [Reason])),
            sunbeam_rt:throw_js(new_error(<<"SyntaxError">>, Msg))
    end,
    case is_js_fn(Reviver) of
        true ->
            Holder = sunbeam_js:new_object([{<<>>, JsVal}]),
            json_revive(Holder, <<>>, Reviver);
        false ->
            JsVal
    end.

json_revive(Holder, Key, Reviver) ->
    Val = sunbeam_js:get_prop(Holder, Key),
    case Val of
        {ts_arr, _} ->
            Len = sunbeam_js:array_len(Val),
            lists:foreach(
                fun(I) ->
                    K = integer_to_binary(I),
                    NewV = json_revive(Val, K, Reviver),
                    case NewV of
                        undefined -> sunbeam_js:del_prop(Val, K);
                        _ -> sunbeam_js:set_prop(Val, K, NewV)
                    end
                end,
                lists:seq(0, Len - 1)
            );
        {ts_obj, _} ->
            lists:foreach(
                fun(K) ->
                    NewV = json_revive(Val, K, Reviver),
                    case NewV of
                        undefined -> sunbeam_js:del_prop(Val, K);
                        _ -> sunbeam_js:set_prop(Val, K, NewV)
                    end
                end,
                sunbeam_js:own_enumerable_keys(Val)
            );
        _ -> ok
    end,
    sunbeam_rt:call(Reviver, Holder, [Key, Val]).

json_stringify(Val, Replacer, Space) ->
    Gap = case Space of
        N when is_integer(N); is_float(N) ->
            Count = max(0, min(10, trunc(N))),
            binary:copy(<<" ">>, Count);
        B when is_binary(B) ->
            case byte_size(B) > 10 of
                true -> binary:part(B, 0, 10);
                false -> B
            end;
        _ -> <<>>
    end,
    RepSpec = case Replacer of
        {ts_fn, _} -> {fn, Replacer};
        {ts_fast_fn, _, _, _, _} -> {fn, Replacer};
        {ts_arr, _} -> {list, [sunbeam_js:to_string(K) || K <- sunbeam_js:array_to_list(Replacer)]};
        _ -> none
    end,
    case {RepSpec, Gap} of
        {none, <<>>} ->
            ObjProto = sunbeam_rt:get_state({proto, object}, null),
            ArrProto = sunbeam_rt:get_state({proto, array}, null),
            Ctx = {ObjProto, ArrProto, proto_has_to_json(ObjProto), proto_has_to_json(ArrProto)},
            case fast_json_val(<<>>, Val, #{}, Ctx) of
                omit -> undefined;
                IOData -> iolist_to_binary(IOData)
            end;
        _ ->
            Holder = sunbeam_js:new_object([{<<>>, Val}]),
            case json_str_prop(<<>>, Holder, RepSpec, Gap, <<>>, #{}) of
                omit -> undefined;
                Bin -> Bin
            end
    end.

proto_has_to_json(null) -> false;
proto_has_to_json(undefined) -> false;
proto_has_to_json(Proto) -> sunbeam_js:get_prop(Proto, <<"toJSON">>) =/= undefined.

key_to_bin({idx, I}) -> integer_to_binary(I);
key_to_bin(B) when is_binary(B) -> B.

has_digit_key([]) -> false;
has_digit_key([<<C, _/binary>> | _]) when C >= $0, C =< $9 -> true;
has_digit_key([_ | T]) -> has_digit_key(T).

fast_json_val(_Key, undefined, _Seen, _Ctx) -> omit;
fast_json_val(_Key, {ts_fn, _}, _Seen, _Ctx) -> omit;
fast_json_val(_Key, {ts_fast_fn, _, _, _, _}, _Seen, _Ctx) -> omit;
fast_json_val(_Key, {ts_sym, _, _}, _Seen, _Ctx) -> omit;
fast_json_val(_Key, {ts_bigint, _}, _Seen, _Ctx) ->
    sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"Do not know how to serialize a BigInt">>));
fast_json_val(_Key, null, _Seen, _Ctx) -> <<"null">>;
fast_json_val(_Key, true, _Seen, _Ctx) -> <<"true">>;
fast_json_val(_Key, false, _Seen, _Ctx) -> <<"false">>;
fast_json_val(_Key, {ts_num, _}, _Seen, _Ctx) -> <<"null">>;
fast_json_val(_Key, I, _Seen, _Ctx) when is_integer(I) -> integer_to_binary(I);
fast_json_val(_Key, F, _Seen, _Ctx) when is_float(F) -> sunbeam_js:format_number(F);
fast_json_val(_Key, S, _Seen, _Ctx) when is_binary(S) -> json:encode(S);
fast_json_val(_Key, {ts_otp_atom, A}, _Seen, _Ctx) -> json:encode(atom_to_binary(A, utf8));
fast_json_val(Key, {ts_arr, Ref} = Arr, Seen, {_ObjProto, ArrProto, _ObjHas, ArrHas} = Ctx) ->
    case sunbeam_js:arr_len_lookup(Ref) of
        [{_, Len, 0}] when not ArrHas ->
            fast_json_arr(Ref, Arr, Len, Seen, Ctx);
        [{_, Len, _}] ->
            #{props := Props, proto := Proto} = sunbeam_js:get_heap(Ref),
            MaybeToJson = ArrHas orelse maps:is_key(<<"toJSON">>, Props) orelse (Proto =/= ArrProto andalso Proto =/= null),
            case MaybeToJson of
                true ->
                    case sunbeam_js:get_prop(Arr, <<"toJSON">>) of
                        ToJson when is_tuple(ToJson), (element(1, ToJson) =:= ts_fn orelse element(1, ToJson) =:= ts_fast_fn) ->
                            NewVal = sunbeam_rt:call(ToJson, Arr, [key_to_bin(Key)]),
                            json_str_val(NewVal, none, <<>>, <<>>, Seen);
                        _ ->
                            fast_json_arr(Ref, Arr, Len, Seen, Ctx)
                    end;
                false ->
                    fast_json_arr(Ref, Arr, Len, Seen, Ctx)
            end;
        [] ->
            <<"[]">>
    end;
fast_json_val(Key, {ts_obj, Ref} = Obj, Seen, {ObjProto, _ArrProto, ObjHas, _ArrHas} = Ctx) ->
    Entry = #{props := Props, proto := Proto} = sunbeam_js:get_heap_raw(Ref),
    Order = sunbeam_js:entry_order(Entry),
    case maps:is_key(primitive_value, Entry) of
        true ->
            json_str_prop_direct(key_to_bin(Key), Obj, Seen);
        false ->
            MaybeToJson = ObjHas orelse maps:is_key(<<"toJSON">>, Props) orelse (Proto =/= ObjProto andalso Proto =/= null),
            case MaybeToJson of
                true ->
                    case sunbeam_js:get_prop(Obj, <<"toJSON">>) of
                        ToJson when is_tuple(ToJson), (element(1, ToJson) =:= ts_fn orelse element(1, ToJson) =:= ts_fast_fn) ->
                            NewVal = sunbeam_rt:call(ToJson, Obj, [key_to_bin(Key)]),
                            json_str_val(NewVal, none, <<>>, <<>>, Seen);
                        _ ->
                            fast_json_obj(Ref, Obj, Props, Order, Seen, Ctx)
                    end;
                false ->
                    fast_json_obj(Ref, Obj, Props, Order, Seen, Ctx)
            end
    end;
fast_json_val(Key, Obj, Seen, _Ctx) ->
    case sunbeam_js:is_object_like(Obj) of
        true -> json_str_prop_direct(key_to_bin(Key), Obj, Seen);
        false -> omit
    end.

json_str_prop_direct(KeyBin, Obj, Seen) ->
    Val1 = case sunbeam_js:get_prop(Obj, <<"toJSON">>) of
        ToJson when is_tuple(ToJson), (element(1, ToJson) =:= ts_fn orelse element(1, ToJson) =:= ts_fast_fn) -> sunbeam_rt:call(ToJson, Obj, [KeyBin]);
        _ -> Obj
    end,
    json_str_val(Val1, none, <<>>, <<>>, Seen).

fast_json_arr(Ref, _Arr, 0, Seen, _Ctx) ->
    check_cycle(Ref, Seen),
    <<"[]">>;
fast_json_arr(Ref, Arr, Len, Seen, Ctx) ->
    check_cycle(Ref, Seen),
    Seen1 = Seen#{Ref => true},
    [<<$[>>, fast_json_arr_loop(0, Len, Ref, Arr, Seen1, Ctx, []), <<$]>>].

fast_json_arr_loop(I, Len, _Ref, _Arr, _Seen, _Ctx, Acc) when I >= Len ->
    lists:reverse(Acc);
fast_json_arr_loop(I, Len, Ref, Arr, Seen, Ctx, Acc) ->
    E = case sunbeam_js:arr_elems_lookup(Ref, I) of
        [{_, V}] -> V;
        [] -> sunbeam_js:get_prop(Arr, I)
    end,
    Enc = case fast_json_val({idx, I}, E, Seen, Ctx) of
        omit -> <<"null">>;
        IO -> IO
    end,
    Acc1 = case Acc of
        [] -> [Enc];
        _ -> [[<<$,>>, Enc] | Acc]
    end,
    fast_json_arr_loop(I + 1, Len, Ref, Arr, Seen, Ctx, Acc1).

fast_json_obj(Ref, Obj, Props, Order, Seen, Ctx) ->
    check_cycle(Ref, Seen),
    Seen1 = Seen#{Ref => true},
    Keys = case has_digit_key(Order) of
        false -> Order;
        true -> sunbeam_js:own_enumerable_keys(Obj)
    end,
    fast_json_obj_pairs(Keys, Props, Obj, Seen1, Ctx, []).

fast_json_obj_pairs([], _Props, _Obj, _Seen, _Ctx, []) ->
    <<"{}">>;
fast_json_obj_pairs([], _Props, _Obj, _Seen, _Ctx, Acc) ->
    [<<${>>, lists:reverse(Acc), <<$}>>];
fast_json_obj_pairs([K | Rest], Props, Obj, Seen, Ctx, Acc) when is_binary(K) ->
    case maps:find(K, Props) of
        {ok, {v, V}} ->
            case fast_json_val(K, V, Seen, Ctx) of
                omit ->
                    fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, Acc);
                EncV ->
                    Entry = case Acc of
                        [] -> [json:encode(K), <<$:>>, EncV];
                        _ -> [<<$,>>, json:encode(K), <<$:>>, EncV]
                    end,
                    fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, [Entry | Acc])
            end;
        {ok, {desc, #{enumerable := false}}} ->
            fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, Acc);
        {ok, {desc, #{value := V}}} ->
            case fast_json_val(K, V, Seen, Ctx) of
                omit ->
                    fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, Acc);
                EncV ->
                    Entry = case Acc of
                        [] -> [json:encode(K), <<$:>>, EncV];
                        _ -> [<<$,>>, json:encode(K), <<$:>>, EncV]
                    end,
                    fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, [Entry | Acc])
            end;
        {ok, {desc, #{get := G}}} ->
            V = case is_js_fn(G) of
                true -> sunbeam_rt:call(G, Obj, []);
                false -> undefined
            end,
            case fast_json_val(K, V, Seen, Ctx) of
                omit ->
                    fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, Acc);
                EncV ->
                    Entry = case Acc of
                        [] -> [json:encode(K), <<$:>>, EncV];
                        _ -> [<<$,>>, json:encode(K), <<$:>>, EncV]
                    end,
                    fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, [Entry | Acc])
            end;
        {ok, {desc, _}} ->
            fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, Acc);
        error ->
            fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, Acc)
    end;
fast_json_obj_pairs([_Sym | Rest], Props, Obj, Seen, Ctx, Acc) ->
    fast_json_obj_pairs(Rest, Props, Obj, Seen, Ctx, Acc).

json_str_prop(Key, Holder, RepSpec, Gap, Indent, Seen) ->
    Val0 = sunbeam_js:get_prop(Holder, Key),
    Val1 = case sunbeam_js:is_object_like(Val0) of
        true ->
            case sunbeam_js:get_prop(Val0, <<"toJSON">>) of
                ToJson when is_tuple(ToJson), (element(1, ToJson) =:= ts_fn orelse element(1, ToJson) =:= ts_fast_fn) -> sunbeam_rt:call(ToJson, Val0, [Key]);
                _ -> Val0
            end;
        false -> Val0
    end,
    Val2 = case RepSpec of
        {fn, RepFn} -> sunbeam_rt:call(RepFn, Holder, [Key, Val1]);
        _ -> Val1
    end,
    json_str_val(Val2, RepSpec, Gap, Indent, Seen).

json_str_val(undefined, _, _, _, _) -> omit;
json_str_val({ts_fn, _}, _, _, _, _) -> omit;
json_str_val({ts_fast_fn, _, _, _, _}, _, _, _, _) -> omit;
json_str_val({ts_sym, _, _}, _, _, _, _) -> omit;
json_str_val({ts_bigint, _}, _, _, _, _) ->
    sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"Do not know how to serialize a BigInt">>));
json_str_val(null, _, _, _, _) -> <<"null">>;
json_str_val(true, _, _, _, _) -> <<"true">>;
json_str_val(false, _, _, _, _) -> <<"false">>;
json_str_val({ts_num, _}, _, _, _, _) -> <<"null">>;
json_str_val(N, _, _, _, _) when is_integer(N); is_float(N) ->
    sunbeam_js:format_number(N);
json_str_val(S, _, _, _, _) when is_binary(S) ->
    json_quote(S);
json_str_val({ts_otp_atom, A}, _, _, _, _) ->
    json_quote(atom_to_binary(A, utf8));
json_str_val({ts_arr, Ref} = Arr, RepSpec, Gap, Indent, Seen) ->
    check_cycle(Ref, Seen),
    Seen1 = Seen#{Ref => true},
    StepIndent = <<Indent/binary, Gap/binary>>,
    Len = sunbeam_js:array_len(Arr),
    Items = [
        case json_str_prop(integer_to_binary(I), Arr, RepSpec, Gap, StepIndent, Seen1) of
            omit -> <<"null">>;
            Bin -> Bin
        end || I <- lists:seq(0, Len - 1)
    ],
    case Items of
        [] -> <<"[]">>;
        _ ->
            case Gap of
                <<>> -> iolist_to_binary([<<"[">>, lists:join(<<",">>, Items), <<"]">>]);
                _ ->
                    Sep = <<",\n", StepIndent/binary>>,
                    iolist_to_binary([<<"[\n">>, StepIndent, lists:join(Sep, Items), <<"\n">>, Indent, <<"]">>])
            end
    end;
json_str_val({_, Ref} = Obj, RepSpec, Gap, Indent, Seen) ->
    case sunbeam_js:is_object_like(Obj) of
        false -> <<"null">>;
        true ->
            check_cycle(Ref, Seen),
            Seen1 = Seen#{Ref => true},
            StepIndent = <<Indent/binary, Gap/binary>>,
            Keys = case RepSpec of
                {list, AllowList} -> AllowList;
                _ -> sunbeam_js:own_enumerable_keys(Obj)
            end,
            Colon = case Gap of <<>> -> <<":">>; _ -> <<": ">> end,
            Pairs = lists:filtermap(
                fun(K) ->
                    case json_str_prop(K, Obj, RepSpec, Gap, StepIndent, Seen1) of
                        omit -> false;
                        VBin -> {true, <<(json_quote(K))/binary, Colon/binary, VBin/binary>>}
                    end
                end,
                Keys
            ),
            case Pairs of
                [] -> <<"{}">>;
                _ ->
                    case Gap of
                        <<>> -> iolist_to_binary([<<"{">>, lists:join(<<",">>, Pairs), <<"}">>]);
                        _ ->
                            Sep = <<",\n", StepIndent/binary>>,
                            iolist_to_binary([<<"{\n">>, StepIndent, lists:join(Sep, Pairs), <<"\n">>, Indent, <<"}">>])
                    end
            end
    end;
json_str_val(_, _, _, _, _) -> omit.

check_cycle(Ref, Seen) ->
    case maps:is_key(Ref, Seen) of
        true -> sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"Converting circular structure to JSON">>));
        false -> ok
    end.

json_quote(Bin) ->
    iolist_to_binary(json:encode(Bin)).

%%====================================================================
%% RegExp (OTP `re` backed)
%%====================================================================

install_regexp(GlobalObj) ->
    ObjProto = sunbeam_rt:get_state({proto, object}, null),
    ReProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, regexp}, ReProto),

    ReCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        case arg(Args, 0) of
            {ts_regexp, Ref} ->
                #{pattern := Pat, flags := OldFlags} = sunbeam_js:get_heap(Ref),
                Flags = case arg(Args, 1) of
                    undefined -> OldFlags;
                    F -> sunbeam_js:to_string(F)
                end,
                make_regexp(Pat, Flags);
            undefined ->
                make_regexp(<<"(?:)">>, <<>>);
            PatArg ->
                Pat = sunbeam_js:to_string(PatArg),
                Flags = case arg(Args, 1) of
                    undefined -> <<>>;
                    F -> sunbeam_js:to_string(F)
                end,
                make_regexp(Pat, Flags)
        end
    end, <<"RegExp">>, 2),
    def_const(ReCtor, <<"prototype">>, ReProto),
    def_prop(ReProto, <<"constructor">>, ReCtor),
    sunbeam_rt:put_state({ctor, regexp}, ReCtor),

    def_fn(ReProto, <<"exec">>, 1, fun(This, Args) ->
        regexp_exec(This, sunbeam_js:to_string(arg(Args, 0)))
    end),
    def_fn(ReProto, <<"test">>, 1, fun(This, Args) ->
        regexp_test(This, sunbeam_js:to_string(arg(Args, 0)))
    end),
    def_fn(ReProto, <<"toString">>, 0, fun({ts_regexp, Ref}, _) ->
        #{pattern := Pat, flags := Flags} = sunbeam_js:get_heap(Ref),
        P = case Pat of <<>> -> <<"(?:)">>; _ -> Pat end,
        <<"/", P/binary, "/", Flags/binary>>
    end),

    def_prop(GlobalObj, <<"RegExp">>, ReCtor),
    ok.

make_regexp(PatternBin, FlagsBin) ->
    Pat = if PatternBin =:= <<>> -> <<"(?:)">>; true -> PatternBin end,
    CacheKey = {Pat, FlagsBin},
    {Compiled, FastRe, IsGlobal, IsSticky, Names} =
        case ets:lookup_element(sunbeam_re_cache, CacheKey, 2, '$re_miss') of
            '$re_miss' ->
                PcrePat = translate_js_regexp(Pat),
                Opts = flags_to_re_opts(FlagsBin),
                C = case compile_pcre_with_fallback(PcrePat, Opts) of
                    {ok, MP} -> MP;
                    {error, {ErrStr, _Pos}} ->
                        sunbeam_rt:throw_js(new_error(<<"SyntaxError">>, iolist_to_binary(["Invalid regular expression: ", ErrStr, " in /", Pat, "/"])))
                end,
                IG = binary:match(FlagsBin, <<"g">>) =/= nomatch,
                IS = binary:match(FlagsBin, <<"y">>) =/= nomatch,
                Ns = case re:inspect(C, namelist) of
                    {namelist, N} -> N;
                    _ -> []
                end,
                FR = case IG orelse IS orelse Ns =/= []
                          orelse binary:match(FlagsBin, <<"m">>) =/= nomatch
                          orelse binary:match(FlagsBin, <<"u">>) =/= nomatch of
                    true -> none;
                    false -> compile_fast_re(Pat, binary:match(FlagsBin, <<"i">>) =/= nomatch)
                end,
                Tuple = {C, FR, IG, IS, Ns},
                case ets:info(sunbeam_re_cache, size) of
                    Sz when is_integer(Sz), Sz >= 4096 ->
                        ets:delete_all_objects(sunbeam_re_cache);
                    _ -> ok
                end,
                ets:insert(sunbeam_re_cache, {CacheKey, Tuple}),
                Tuple;
            Hit ->
                Hit
        end,
    Ref = sunbeam_js:alloc_ref(),
    case Ref of
        {lref, _, _} -> erlang:erase({sunbeam_re_li, Ref});
        _ -> ok
    end,
    Proto = sunbeam_rt:get_state({proto, regexp}, undefined),
    Entry = #{
        type => regexp,
        pattern => Pat,
        flags => FlagsBin,
        compiled => Compiled,
        fast_re => FastRe,
        is_global => IsGlobal,
        is_sticky => IsSticky,
        namelist => Names,
        props => #{},
        rorder => [],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_regexp, Ref}.

%% Translate JS RegExp syntax differences to PCRE2:
%% - \u{HEX} -> \x{HEX}
%% - \uXXXX  -> \x{XXXX}
%% - Unescaped [^] -> [\s\S], [] -> (?!)
compile_pcre_with_fallback(PcrePat, Opts) ->
    case re:compile(PcrePat, Opts) of
        {ok, MP} -> {ok, MP};
        {error, {"regular expression is too large", _}} ->
            %% PCRE2 unrolls large bounded quantifiers like {1,1024} on complex groups;
            %% relax {M,N} where N >= 100 to unbounded {M,} (matches encodeurl, etc.)
            Relaxed = re:replace(PcrePat, <<"\\{(\\d+),\\d{3,}\\}">>, <<"{\\1,}">>, [global, {return, binary}]),
            compile_pcre_with_fallback(Relaxed, Opts);
        {error, {ErrStr, _}} when is_list(ErrStr) ->
            case string:find(ErrStr, "disallowed Unicode code point") of
                nomatch ->
                    {error, {ErrStr, 0}};
                _ ->
                    %% UTF-16 surrogates (0xD800-0xDFFF) cannot occur in UTF-8 strings;
                    %% replace negated surrogate classes with [\s\S], pure surrogate classes with (?!),
                    %% and strip surrogate ranges from mixed classes.
                    S0 = re:replace(PcrePat, <<"\\[\\^\\\\x\\{[dD][89a-fA-F][0-9a-fA-F]{2}\\}(?:-\\\\x\\{[dD][89a-fA-F][0-9a-fA-F]{2}\\})?\\]">>, <<"[\\\\s\\\\S]">>, [global, {return, binary}]),
                    S1 = re:replace(S0, <<"\\[\\\\x\\{[dD][89a-fA-F][0-9a-fA-F]{2}\\}(?:-\\\\x\\{[dD][89a-fA-F][0-9a-fA-F]{2}\\})?\\]">>, <<"(?!)">>, [global, {return, binary}]),
                    S2 = re:replace(S1, <<"\\\\x\\{[dD][89a-fA-F][0-9a-fA-F]{2}\\}(?:-\\\\x\\{[dD][89a-fA-F][0-9a-fA-F]{2}\\})?">>, <<>>, [global, {return, binary}]),
                    re:compile(S2, Opts)
            end;
        Err ->
            Err
    end.

translate_js_regexp(Bin) ->
    translate_re_loop(Bin, false, []).

translate_re_loop(<<>>, _, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
translate_re_loop(<<"\\u{", Rest/binary>>, InClass, Acc) ->
    case binary:split(Rest, <<"}">>) of
        [Hex, After] ->
            translate_re_loop(After, InClass, [<<"}">>, Hex, <<"\\x{">> | Acc]);
        _ ->
            translate_re_loop(Rest, InClass, [<<"\\u{">> | Acc])
    end;
translate_re_loop(<<"\\u", H1, H2, H3, H4, Rest/binary>>, InClass, Acc) ->
    case is_hex(H1) andalso is_hex(H2) andalso is_hex(H3) andalso is_hex(H4) of
        true ->
            translate_re_loop(Rest, InClass, [<<"\\x{", H1, H2, H3, H4, "}">> | Acc]);
        false ->
            translate_re_loop(<<H1, H2, H3, H4, Rest/binary>>, InClass, [<<"\\u">> | Acc])
    end;
translate_re_loop(<<"\\", P, "{", Rest/binary>>, InClass, Acc) when P =:= $p; P =:= $P ->
    case binary:split(Rest, <<"}">>) of
        [PropName, After] ->
            Mapped = map_unicode_prop(PropName),
            translate_re_loop(After, InClass, [<<"}">>, Mapped, <<$\\, P, ${>> | Acc]);
        _ ->
            translate_re_loop(Rest, InClass, [<<$\\, P, ${>> | Acc])
    end;
translate_re_loop(<<"\\", C, "-", Next, Rest/binary>>, true, Acc)
  when (C =:= $d orelse C =:= $D orelse C =:= $s orelse C =:= $S orelse C =:= $w orelse C =:= $W),
       Next =/= $] ->
    %% In non-unicode JS RegExp, `[\s-_]` treats `-` after a shorthand class as literal `-`;
    %% PCRE2 rejects it as an invalid range unless escaped as `\-`.
    translate_re_loop(<<Next, Rest/binary>>, true, [<<$\\, C, $\\, $->> | Acc]);
translate_re_loop(<<"\\", C, Rest/binary>>, InClass, Acc) ->
    translate_re_loop(Rest, InClass, [<<$\\, C>> | Acc]);
translate_re_loop(<<"[^]", Rest/binary>>, false, Acc) ->
    translate_re_loop(Rest, false, [<<"[\\s\\S]">> | Acc]);
translate_re_loop(<<"[]", Rest/binary>>, false, Acc) ->
    translate_re_loop(Rest, false, [<<"(?!)">> | Acc]);
translate_re_loop(<<"[", Rest/binary>>, false, Acc) ->
    translate_re_loop(Rest, true, [<<"[">> | Acc]);
translate_re_loop(<<"]", Rest/binary>>, true, Acc) ->
    translate_re_loop(Rest, false, [<<"]">> | Acc]);
translate_re_loop(<<C, Rest/binary>>, InClass, Acc) ->
    translate_re_loop(Rest, InClass, [<<C>> | Acc]).

is_hex(C) ->
    (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F).

map_unicode_prop(Prop) ->
    Raw = case binary:split(Prop, <<"=">>) of
        [Prefix, Val] when Prefix =:= <<"General_Category">>; Prefix =:= <<"gc">>; Prefix =:= <<"Script">>; Prefix =:= <<"sc">>; Prefix =:= <<"Script_Extensions">>; Prefix =:= <<"scx">> ->
            Val;
        _ ->
            Prop
    end,
    case Raw of
        <<"Surrogate">> -> <<"Cs">>;
        <<"Control">> -> <<"Cc">>;
        <<"Format">> -> <<"Cf">>;
        <<"Private_Use">> -> <<"Co">>;
        <<"Unassigned">> -> <<"Cn">>;
        <<"Other">> -> <<"C">>;
        <<"Letter">> -> <<"L">>;
        <<"Lowercase_Letter">> -> <<"Ll">>;
        <<"Modifier_Letter">> -> <<"Lm">>;
        <<"Other_Letter">> -> <<"Lo">>;
        <<"Titlecase_Letter">> -> <<"Lt">>;
        <<"Uppercase_Letter">> -> <<"Lu">>;
        <<"Cased_Letter">> -> <<"L&">>;
        <<"Mark">> -> <<"M">>;
        <<"Spacing_Mark">> -> <<"Mc">>;
        <<"Enclosing_Mark">> -> <<"Me">>;
        <<"Nonspacing_Mark">> -> <<"Mn">>;
        <<"Number">> -> <<"N">>;
        <<"Decimal_Number">> -> <<"Nd">>;
        <<"Letter_Number">> -> <<"Nl">>;
        <<"Other_Number">> -> <<"No">>;
        <<"Punctuation">> -> <<"P">>;
        <<"Connector_Punctuation">> -> <<"Pc">>;
        <<"Dash_Punctuation">> -> <<"Pd">>;
        <<"Close_Punctuation">> -> <<"Pe">>;
        <<"Final_Punctuation">> -> <<"Pf">>;
        <<"Initial_Punctuation">> -> <<"Pi">>;
        <<"Other_Punctuation">> -> <<"Po">>;
        <<"Open_Punctuation">> -> <<"Ps">>;
        <<"Symbol">> -> <<"S">>;
        <<"Currency_Symbol">> -> <<"Sc">>;
        <<"Modifier_Symbol">> -> <<"Sk">>;
        <<"Math_Symbol">> -> <<"Sm">>;
        <<"Other_Symbol">> -> <<"So">>;
        <<"Separator">> -> <<"Z">>;
        <<"Line_Separator">> -> <<"Zl">>;
        <<"Paragraph_Separator">> -> <<"Zp">>;
        <<"Space_Separator">> -> <<"Zs">>;
        <<"White_Space">> -> <<"Xsp">>;
        <<"ASCII">> -> <<"Any">>;
        <<"Alphabetic">> -> <<"L">>;
        <<"Hex_Digit">> -> <<"Xan">>;
        <<"ASCII_Hex_Digit">> -> <<"Xan">>;
        <<"ID_Start">> -> <<"L">>;
        <<"ID_Continue">> -> <<"Xwd">>;
        _ -> Raw
    end.

flags_to_re_opts(FlagsBin) ->
    Base = [unicode],
    F1 = case binary:match(FlagsBin, <<"i">>) of nomatch -> Base; _ -> [caseless | Base] end,
    F2 = case binary:match(FlagsBin, <<"m">>) of nomatch -> F1; _ -> [multiline | F1] end,
    F3 = case binary:match(FlagsBin, <<"s">>) of nomatch -> F2; _ -> [dotall | F2] end,
    F4 = case binary:match(FlagsBin, <<"u">>) of nomatch -> F3; _ -> [ucp | F3] end,
    F4.

regexp_exec({ts_regexp, Ref}, Str) ->
    Entry = sunbeam_js:get_heap_raw(Ref),
    regexp_exec_entry(Ref, Entry, Str).

regexp_exec_entry(Ref, #{fast_re := FastRe} = Entry, Str) when FastRe =/= none ->
    case fast_re_exec(FastRe, Str) of
        {match, StartPos, MatchBin} ->
            sunbeam_js:new_match_array([MatchBin], StartPos, Str, undefined);
        nomatch ->
            null;
        fallback ->
            regexp_exec_pcre(Ref, Entry, Str)
    end;
regexp_exec_entry(Ref, Entry, Str) ->
    regexp_exec_pcre(Ref, Entry, Str).

regexp_exec_pcre(Ref, #{compiled := MP, is_global := IsGlobal, is_sticky := IsSticky, namelist := Names}, Str) ->
    Stateful = IsGlobal orelse IsSticky,
    Offset = case Stateful of
        true ->
            LI = sunbeam_js:get_regexp_last_index(Ref),
            case LI of
                I when is_integer(I), I >= 0 -> I;
                _ -> max(0, trunc(sunbeam_js:to_number_raw(LI)))
            end;
        false ->
            0
    end,
    IsAscii = sunbeam_js:is_ascii(Str),
    ByteOffset = case Offset of
        0 -> 0;
        _ when IsAscii -> Offset;
        _ -> char_idx_to_byte_offset(Str, Offset)
    end,
    case ByteOffset > byte_size(Str) of
        true ->
            if Stateful -> sunbeam_js:set_regexp_last_index(Ref, 0); true -> ok end,
            null;
        false ->
            RunOpts = case IsSticky of
                true -> [{capture, all, index}, {offset, ByteOffset}, anchored];
                false -> [{capture, all, index}, {offset, ByteOffset}]
            end,
            case re:run(Str, MP, RunOpts) of
                nomatch ->
                    if Stateful -> sunbeam_js:set_regexp_last_index(Ref, 0); true -> ok end,
                    null;
                {match, [{StartByte, LenByte} | GroupIdxs]} ->
                    FullMatch = binary:part(Str, StartByte, LenByte),
                    Groups = pad_capture_groups(MP, Str, GroupIdxs),
                    {MatchCharIdx, EndCharIdx} = case IsAscii of
                        true -> {StartByte, StartByte + LenByte};
                        false ->
                            {byte_offset_to_char_idx(Str, StartByte),
                             byte_offset_to_char_idx(Str, StartByte + LenByte)}
                    end,
                    GroupsObj = extract_named_groups_fast(Names, MP, Str, ByteOffset, IsSticky),
                    if Stateful ->
                        sunbeam_js:set_regexp_last_index(Ref, EndCharIdx);
                       true -> ok
                    end,
                    sunbeam_js:new_match_array([FullMatch | Groups], MatchCharIdx, Str, GroupsObj)
            end
    end.

regexp_test({ts_regexp, Ref}, Str) ->
    Entry = sunbeam_js:get_heap_raw(Ref),
    regexp_test_entry(Ref, Entry, Str).

regexp_test_entry(Ref, #{fast_re := FastRe} = Entry, Str) when FastRe =/= none ->
    case fast_re_test(FastRe, Str) of
        true -> true;
        false -> false;
        fallback -> regexp_test_pcre(Ref, Entry, Str)
    end;
regexp_test_entry(Ref, Entry, Str) ->
    regexp_test_pcre(Ref, Entry, Str).

regexp_test_pcre(Ref, #{compiled := MP, is_global := IsGlobal, is_sticky := IsSticky}, Str) ->
    case IsGlobal orelse IsSticky of
        false ->
            re:run(Str, MP, [{capture, none}]) =:= match;
        true ->
            LI = sunbeam_js:get_regexp_last_index(Ref),
            Offset = case LI of
                I when is_integer(I), I >= 0 -> I;
                _ -> max(0, trunc(sunbeam_js:to_number_raw(LI)))
            end,
            IsAscii = sunbeam_js:is_ascii(Str),
            ByteOffset = case Offset of
                0 -> 0;
                _ when IsAscii -> Offset;
                _ -> char_idx_to_byte_offset(Str, Offset)
            end,
            case ByteOffset > byte_size(Str) of
                true ->
                    sunbeam_js:set_regexp_last_index(Ref, 0),
                    false;
                false ->
                    RunOpts = case IsSticky of
                        true -> [{capture, first, index}, {offset, ByteOffset}, anchored];
                        false -> [{capture, first, index}, {offset, ByteOffset}]
                    end,
                    case re:run(Str, MP, RunOpts) of
                        nomatch ->
                            sunbeam_js:set_regexp_last_index(Ref, 0),
                            false;
                        {match, [{StartByte, LenByte}]} ->
                            EndCharIdx = case IsAscii of
                                true -> StartByte + LenByte;
                                false -> byte_offset_to_char_idx(Str, StartByte + LenByte)
                            end,
                            sunbeam_js:set_regexp_last_index(Ref, EndCharIdx),
                            true
                    end
            end
    end.

pad_capture_groups({re_pattern, NumCaps, _, _, _}, Str, GroupIdxs) ->
    Present = [
        case C of
            {-1, 0} -> undefined;
            {S, L} -> binary:part(Str, S, L)
        end || C <- GroupIdxs
    ],
    Missing = max(0, NumCaps - length(Present)),
    Present ++ lists:duplicate(Missing, undefined);
pad_capture_groups(_, Str, GroupIdxs) ->
    [
        case C of
            {-1, 0} -> undefined;
            {S, L} -> binary:part(Str, S, L)
        end || C <- GroupIdxs
    ].

%%====================================================================
%% Zero-PCRE Fast Binary Matcher for Simple RegExps (Wave 20)
%%====================================================================

compile_fast_re(<<"^\\/?$">>, _CI) ->
    {path_root, true};
compile_fast_re(<<"^\\/?(?=\\/|$)">>, _CI) ->
    {path_root, false};
compile_fast_re(<<"^", Rest/binary>> = Pat, CI) ->
    case try_parse_path_prefix(Rest, CI) of
        {ok, Spec} ->
            Spec;
        error ->
            case try_parse_anchored_class_pat(Rest, CI) of
                {ok, Spec} ->
                    Spec;
                error ->
                    Sz = byte_size(Rest),
                    case Sz > 1 andalso binary:at(Rest, Sz - 1) =:= $$ of
                        true ->
                            Inner = binary:part(Rest, 0, Sz - 1),
                            case parse_plain_literal(Inner) of
                                {ok, Lit} -> {exact_lit, normalize_ci_lit(Lit, CI), CI};
                                error -> none
                            end;
                        false ->
                            case parse_plain_literal(Rest) of
                                {ok, Lit} -> {prefix_lit, normalize_ci_lit(Lit, CI), CI};
                                error -> compile_fast_re_unanchored(Pat, CI)
                            end
                    end
            end
    end;
compile_fast_re(Pat, CI) ->
    compile_fast_re_unanchored(Pat, CI).

compile_fast_re_unanchored(<<"[", Rest/binary>>, CI) ->
    case parse_char_class_bracket(Rest, CI) of
        {ok, Mask, HasHigh, <<>>} ->
            {char_class_any, Mask, HasHigh};
        _ ->
            none
    end;
compile_fast_re_unanchored(Pat, CI) ->
    case parse_plain_literal(Pat) of
        {ok, Lit} ->
            Norm = normalize_ci_lit(Lit, CI),
            Cp = case CI of
                false -> binary:compile_pattern(Norm);
                true -> undefined
            end,
            {sub_lit, Norm, Cp, CI};
        error ->
            none
    end.

%% Match Express / path-to-regexp patterns:
%%   \/lit\/?$        and   \/lit\/?(?=\/|$)
try_parse_path_prefix(<<"\\/", Rest/binary>>, CI) ->
    Sz = byte_size(Rest),
    if Sz > 11 ->
           Tail11 = binary:part(Rest, Sz - 11, 11),
           case Tail11 of
               <<"\\/?(?=\\/|$)">> ->
                   Mid = binary:part(Rest, 0, Sz - 11),
                   case parse_plain_literal(Mid) of
                       {ok, Lit} ->
                           Pref = <<"/", (normalize_ci_lit(Lit, CI))/binary>>,
                           {ok, {path_prefix, Pref, false, CI}};
                       error -> error
                   end;
               _ ->
                   try_parse_path_prefix_end(Rest, Sz, CI)
           end;
       true ->
           try_parse_path_prefix_end(Rest, Sz, CI)
    end;
try_parse_path_prefix(_, _) ->
    error.

try_parse_path_prefix_end(Rest, Sz, CI) when Sz > 4 ->
    case binary:part(Rest, Sz - 4, 4) of
        <<"\\/?$">> ->
            Mid = binary:part(Rest, 0, Sz - 4),
            case parse_plain_literal(Mid) of
                {ok, Lit} ->
                    Pref = <<"/", (normalize_ci_lit(Lit, CI))/binary>>,
                    {ok, {path_prefix, Pref, true, CI}};
                error -> error
            end;
        _ ->
            error
    end;
try_parse_path_prefix_end(_, _, _) ->
    error.

%% Match ^[class]+$ and ^[class]+\/[class]+$ (content-type TOKEN/TEXT/TYPE_REGEXP!)
try_parse_anchored_class_pat(<<"[", Rest/binary>>, CI) ->
    case parse_char_class_bracket(Rest, CI) of
        {ok, Mask1, HasHigh1, <<"+$">>} ->
            {ok, {full_class_plus, Mask1, HasHigh1}};
        {ok, Mask1, HasHigh1, <<"+\\/[", Rest2/binary>>} ->
            case parse_char_class_bracket(Rest2, CI) of
                {ok, Mask2, HasHigh2, <<"+$">>} ->
                    {ok, {two_class_slash, Mask1, Mask2, HasHigh1 orelse HasHigh2}};
                _ ->
                    error
            end;
        _ ->
            error
    end;
try_parse_anchored_class_pat(_, _) ->
    error.

parse_char_class_bracket(<<"^", Rest/binary>>, CI) ->
    case parse_char_class_items(Rest, 0, false, CI, false) of
        {ok, Mask, _HasHigh, After} ->
            NegMask = (bnot Mask) band ((1 bsl 128) - 1),
            {ok, NegMask, true, After};
        error ->
            error
    end;
parse_char_class_bracket(Rest, CI) ->
    parse_char_class_items(Rest, 0, false, CI, false).

parse_char_class_items(<<"]", Rest/binary>>, Mask, HasHigh, _CI, true) ->
    {ok, Mask, HasHigh, Rest};
parse_char_class_items(<<>>, _Mask, _HasHigh, _CI, _HasAny) ->
    error;
parse_char_class_items(Bin, Mask, HasHigh, CI, _HasAny) ->
    case read_cc_atom(Bin) of
        {ok, C1, <<"-", Rest1/binary>>} when byte_size(Rest1) > 0 ->
            case Rest1 of
                <<"]", _/binary>> ->
                    %% Literal trailing '-'
                    {M1, H1} = cc_add_char(C1, Mask, HasHigh, CI),
                    {M2, H2} = cc_add_char($-, M1, H1, CI),
                    parse_char_class_items(Rest1, M2, H2, CI, true);
                _ ->
                    case read_cc_atom(Rest1) of
                        {ok, C2, Rest2} when C2 >= C1 ->
                            {M1, H1} = cc_add_range(C1, C2, Mask, HasHigh, CI),
                            parse_char_class_items(Rest2, M1, H1, CI, true);
                        _ ->
                            error
                    end
            end;
        {ok, C1, Rest1} ->
            {M1, H1} = cc_add_char(C1, Mask, HasHigh, CI),
            parse_char_class_items(Rest1, M1, H1, CI, true);
        error ->
            error
    end.

read_cc_atom(<<"\\u", H1, H2, H3, H4, Rest/binary>>) ->
    case is_hex(H1) andalso is_hex(H2) andalso is_hex(H3) andalso is_hex(H4) of
        true -> {ok, list_to_integer([H1, H2, H3, H4], 16), Rest};
        false -> error
    end;
read_cc_atom(<<"\\x", H1, H2, Rest/binary>>) ->
    case is_hex(H1) andalso is_hex(H2) of
        true -> {ok, list_to_integer([H1, H2], 16), Rest};
        false -> error
    end;
read_cc_atom(<<"\\t", Rest/binary>>) -> {ok, 9, Rest};
read_cc_atom(<<"\\n", Rest/binary>>) -> {ok, 10, Rest};
read_cc_atom(<<"\\v", Rest/binary>>) -> {ok, 11, Rest};
read_cc_atom(<<"\\f", Rest/binary>>) -> {ok, 12, Rest};
read_cc_atom(<<"\\r", Rest/binary>>) -> {ok, 13, Rest};
read_cc_atom(<<"\\", C, Rest/binary>>) when C < 128 ->
    case C of
        $d -> error; $D -> error; $w -> error; $W -> error;
        $s -> error; $S -> error; $p -> error; $P -> error;
        $b -> error; $B -> error; $c -> error; $0 -> error;
        _ when C >= $1, C =< $9 -> error;
        _ -> {ok, C, Rest}
    end;
read_cc_atom(<<C, Rest/binary>>) when C < 128, C =/= $\\ ->
    {ok, C, Rest};
read_cc_atom(_) ->
    error.

cc_add_char(C, Mask, HasHigh, CI) when C < 128 ->
    M1 = Mask bor (1 bsl C),
    M2 = case CI of
        true when C >= $A, C =< $Z -> M1 bor (1 bsl (C + 32));
        true when C >= $a, C =< $z -> M1 bor (1 bsl (C - 32));
        _ -> M1
    end,
    {M2, HasHigh};
cc_add_char(_C, Mask, _HasHigh, _CI) ->
    {Mask, true}.

cc_add_range(C1, C2, Mask, HasHigh, _CI) when C1 > C2 ->
    {Mask, HasHigh};
cc_add_range(C1, C2, Mask, _HasHigh, _CI) when C1 >= 128 ->
    _ = C2,
    {Mask, true};
cc_add_range(C1, C2, Mask, HasHigh, CI) ->
    {M1, H1} = cc_add_char(C1, Mask, HasHigh, CI),
    cc_add_range(C1 + 1, C2, M1, H1, CI).

parse_plain_literal(<<>>) ->
    error;
parse_plain_literal(Bin) ->
    parse_plain_literal_loop(Bin, []).

parse_plain_literal_loop(<<>>, []) ->
    error;
parse_plain_literal_loop(<<>>, Acc) ->
    {ok, list_to_binary(lists:reverse(Acc))};
parse_plain_literal_loop(<<"\\", C, Rest/binary>>, Acc)
  when C =:= $/; C =:= $.; C =:= $-; C =:= $_; C =:= $:; C =:= $;; C =:= $= ->
    parse_plain_literal_loop(Rest, [C | Acc]);
parse_plain_literal_loop(<<C, Rest/binary>>, Acc)
  when C < 128, C =/= $^, C =/= $$, C =/= $\\, C =/= $., C =/= $*, C =/= $+,
       C =/= $?, C =/= $(, C =/= $), C =/= $[, C =/= $], C =/= ${, C =/= $}, C =/= $| ->
    parse_plain_literal_loop(Rest, [C | Acc]);
parse_plain_literal_loop(_, _) ->
    error.

normalize_ci_lit(Bin, false) -> Bin;
normalize_ci_lit(Bin, true) -> ascii_lower(Bin).

ascii_lower(Bin) ->
    << <<(if C >= $A, C =< $Z -> C + 32; true -> C end)>> || <<C>> <= Bin >>.

ascii_eq_ci(<<>>, <<>>) -> true;
ascii_eq_ci(<<A, R1/binary>>, <<B, R2/binary>>) when A < 128 ->
    LA = if A >= $A, A =< $Z -> A + 32; true -> A end,
    if LA =:= B -> ascii_eq_ci(R1, R2);
       true -> false
    end;
ascii_eq_ci(_, _) -> false.

ascii_prefix_ci(Str, LowerPref) ->
    PLen = byte_size(LowerPref),
    if byte_size(Str) < PLen -> false;
       true -> ascii_eq_ci(binary:part(Str, 0, PLen), LowerPref)
    end.

ascii_find_ci(Str, LowerNeedle) ->
    SLen = byte_size(Str),
    NLen = byte_size(LowerNeedle),
    if SLen < NLen -> nomatch;
       true -> ascii_find_ci_loop(Str, LowerNeedle, 0, SLen - NLen, NLen)
    end.

ascii_find_ci_loop(_Str, _Needle, Pos, MaxPos, _NLen) when Pos > MaxPos ->
    nomatch;
ascii_find_ci_loop(Str, Needle, Pos, MaxPos, NLen) ->
    case ascii_eq_ci(binary:part(Str, Pos, NLen), Needle) of
        true -> {Pos, NLen};
        false -> ascii_find_ci_loop(Str, Needle, Pos + 1, MaxPos, NLen)
    end.

fast_re_test({exact_lit, Lit, false}, Str) ->
    Str =:= Lit;
fast_re_test({exact_lit, LowerLit, true}, Str) ->
    case sunbeam_js:is_ascii(Str) of
        true -> byte_size(Str) =:= byte_size(LowerLit) andalso ascii_eq_ci(Str, LowerLit);
        false -> fallback
    end;
fast_re_test({prefix_lit, Lit, false}, Str) ->
    PLen = byte_size(Lit),
    byte_size(Str) >= PLen andalso binary:part(Str, 0, PLen) =:= Lit;
fast_re_test({prefix_lit, LowerLit, true}, Str) ->
    case sunbeam_js:is_ascii(Str) of
        true -> ascii_prefix_ci(Str, LowerLit);
        false -> fallback
    end;
fast_re_test({sub_lit, _Lit, Cp, false}, Str) ->
    binary:match(Str, Cp) =/= nomatch;
fast_re_test({sub_lit, LowerLit, _, true}, Str) ->
    case sunbeam_js:is_ascii(Str) of
        true -> ascii_find_ci(Str, LowerLit) =/= nomatch;
        false -> fallback
    end;
fast_re_test({path_root, true}, Str) ->
    Str =:= <<>> orelse Str =:= <<"/">>;
fast_re_test({path_root, false}, Str) ->
    Str =:= <<>> orelse (byte_size(Str) > 0 andalso binary:at(Str, 0) =:= $/);
fast_re_test({path_prefix, Pref, EndOnly, CI}, Str) ->
    case match_path_prefix(Pref, EndOnly, CI, Str) of
        {ok, _} -> true;
        nomatch -> false;
        fallback -> fallback
    end;
fast_re_test({char_class_any, Mask, HasHigh}, Str) ->
    fast_cc_any_test(Str, Mask, HasHigh);
fast_re_test({full_class_plus, Mask, HasHigh}, Str) ->
    case byte_size(Str) of
        0 -> false;
        _ -> fast_cc_all_test(Str, Mask, HasHigh)
    end;
fast_re_test({two_class_slash, Mask1, Mask2, HasHigh}, Str) ->
    fast_two_class_slash(Str, Mask1, Mask2, HasHigh).

fast_re_exec({exact_lit, Lit, false}, Str) ->
    if Str =:= Lit -> {match, 0, Str}; true -> nomatch end;
fast_re_exec({exact_lit, LowerLit, true}, Str) ->
    case sunbeam_js:is_ascii(Str) of
        true ->
            if byte_size(Str) =:= byte_size(LowerLit) ->
                   case ascii_eq_ci(Str, LowerLit) of
                       true -> {match, 0, Str};
                       false -> nomatch
                   end;
               true -> nomatch
            end;
        false -> fallback
    end;
fast_re_exec({prefix_lit, Lit, false}, Str) ->
    PLen = byte_size(Lit),
    if byte_size(Str) >= PLen ->
           Part = binary:part(Str, 0, PLen),
           if Part =:= Lit -> {match, 0, Part}; true -> nomatch end;
       true -> nomatch
    end;
fast_re_exec({prefix_lit, LowerLit, true}, Str) ->
    case sunbeam_js:is_ascii(Str) of
        true ->
            PLen = byte_size(LowerLit),
            if byte_size(Str) >= PLen ->
                   Part = binary:part(Str, 0, PLen),
                   case ascii_eq_ci(Part, LowerLit) of
                       true -> {match, 0, Part};
                       false -> nomatch
                   end;
               true -> nomatch
            end;
        false -> fallback
    end;
fast_re_exec({sub_lit, _Lit, Cp, false}, Str) ->
    case sunbeam_js:is_ascii(Str) of
        true ->
            case binary:match(Str, Cp) of
                nomatch -> nomatch;
                {Pos, Len} -> {match, Pos, binary:part(Str, Pos, Len)}
            end;
        false -> fallback
    end;
fast_re_exec({sub_lit, LowerLit, _, true}, Str) ->
    case sunbeam_js:is_ascii(Str) of
        true ->
            case ascii_find_ci(Str, LowerLit) of
                nomatch -> nomatch;
                {Pos, Len} -> {match, Pos, binary:part(Str, Pos, Len)}
            end;
        false -> fallback
    end;
fast_re_exec({path_root, true}, Str) ->
    case Str of
        <<>> -> {match, 0, <<>>};
        <<"/">> -> {match, 0, <<"/">>};
        _ -> nomatch
    end;
fast_re_exec({path_root, false}, Str) ->
    case Str of
        <<>> -> {match, 0, <<>>};
        <<"/">> -> {match, 0, <<"/">>};
        <<"//", _/binary>> -> {match, 0, <<"/">>};
        <<"/", _/binary>> -> {match, 0, <<>>};
        _ -> nomatch
    end;
fast_re_exec({path_prefix, Pref, EndOnly, CI}, Str) ->
    case match_path_prefix(Pref, EndOnly, CI, Str) of
        {ok, Len} -> {match, 0, binary:part(Str, 0, Len)};
        nomatch -> nomatch;
        fallback -> fallback
    end;
fast_re_exec({char_class_any, Mask, _HasHigh}, Str) ->
    case sunbeam_js:is_ascii(Str) of
        true -> fast_cc_any_exec(Str, 0, Mask);
        false -> fallback
    end;
fast_re_exec({full_class_plus, Mask, HasHigh}, Str) ->
    case byte_size(Str) of
        0 -> nomatch;
        _ ->
            case fast_cc_all_test(Str, Mask, HasHigh) of
                true -> {match, 0, Str};
                false -> nomatch;
                fallback -> fallback
            end
    end;
fast_re_exec({two_class_slash, Mask1, Mask2, HasHigh}, Str) ->
    case fast_two_class_slash(Str, Mask1, Mask2, HasHigh) of
        true -> {match, 0, Str};
        false -> nomatch;
        fallback -> fallback
    end.

match_path_prefix(Pref, EndOnly, CI, Str) ->
    PLen = byte_size(Pref),
    SLen = byte_size(Str),
    if SLen < PLen ->
           nomatch;
       CI ->
           case sunbeam_js:is_ascii(Str) of
               false -> fallback;
               true ->
                   case ascii_eq_ci(binary:part(Str, 0, PLen), Pref) of
                       false -> nomatch;
                       true -> match_path_suffix(Str, PLen, SLen, EndOnly)
                   end
           end;
       true ->
           case binary:part(Str, 0, PLen) =:= Pref of
               false -> nomatch;
               true -> match_path_suffix(Str, PLen, SLen, EndOnly)
           end
    end.

match_path_suffix(_Str, PLen, SLen, _EndOnly) when SLen =:= PLen ->
    {ok, PLen};
match_path_suffix(Str, PLen, SLen, true) ->
    case SLen =:= PLen + 1 andalso binary:at(Str, PLen) =:= $/ of
        true -> {ok, SLen};
        false -> nomatch
    end;
match_path_suffix(Str, PLen, SLen, false) ->
    case binary:at(Str, PLen) of
        $/ ->
            case SLen =:= PLen + 1 of
                true -> {ok, SLen};
                false ->
                    case binary:at(Str, PLen + 1) of
                        $/ -> {ok, PLen + 1};
                        _ -> {ok, PLen}
                    end
            end;
        _ ->
            nomatch
    end.

fast_cc_any_test(<<>>, _Mask, _HasHigh) -> false;
fast_cc_any_test(<<C, Rest/binary>>, Mask, HasHigh) when C < 128 ->
    case (Mask bsr C) band 1 of
        1 -> true;
        0 -> fast_cc_any_test(Rest, Mask, HasHigh)
    end;
fast_cc_any_test(_, _Mask, true) -> fallback;
fast_cc_any_test(<<_, Rest/binary>>, Mask, false) ->
    fast_cc_any_test(Rest, Mask, false).

fast_cc_any_exec(<<>>, _Pos, _Mask) -> nomatch;
fast_cc_any_exec(<<C, Rest/binary>>, Pos, Mask) ->
    case (Mask bsr C) band 1 of
        1 -> {match, Pos, <<C>>};
        0 -> fast_cc_any_exec(Rest, Pos + 1, Mask)
    end.

fast_cc_all_test(<<>>, _Mask, _HasHigh) -> true;
fast_cc_all_test(<<C, Rest/binary>>, Mask, HasHigh) when C < 128 ->
    case (Mask bsr C) band 1 of
        1 -> fast_cc_all_test(Rest, Mask, HasHigh);
        0 -> false
    end;
fast_cc_all_test(_, _Mask, true) -> fallback;
fast_cc_all_test(_, _Mask, false) -> false.

fast_two_class_slash(Str, Mask1, Mask2, HasHigh) ->
    fast_two_class_part1(Str, Mask1, Mask2, HasHigh, false).

fast_two_class_part1(<<>>, _Mask1, _Mask2, _HasHigh, _Seen1) -> false;
fast_two_class_part1(<<"/", Rest/binary>>, _Mask1, Mask2, HasHigh, true) ->
    case byte_size(Rest) of
        0 -> false;
        _ -> fast_cc_all_test(Rest, Mask2, HasHigh)
    end;
fast_two_class_part1(<<C, Rest/binary>>, Mask1, Mask2, HasHigh, _Seen1) when C < 128 ->
    case (Mask1 bsr C) band 1 of
        1 -> fast_two_class_part1(Rest, Mask1, Mask2, HasHigh, true);
        0 -> false
    end;
fast_two_class_part1(_, _Mask1, _Mask2, true, _Seen1) -> fallback;
fast_two_class_part1(_, _Mask1, _Mask2, false, _Seen1) -> false.

extract_named_groups_fast([], _MP, _Str, _ByteOffset, _IsSticky) ->
    undefined;
extract_named_groups_fast(Names, MP, Str, ByteOffset, IsSticky) ->
    RunOpts = case IsSticky of
        true -> [{capture, Names, index}, {offset, ByteOffset}, anchored];
        false -> [{capture, Names, index}, {offset, ByteOffset}]
    end,
    case re:run(Str, MP, RunOpts) of
        {match, Captures} ->
            Obj = sunbeam_js:new_object_with_proto(null),
            lists:foreach(
                fun
                    ({Name, {-1, 0}}) -> sunbeam_js:set_prop(Obj, Name, undefined);
                    ({Name, {S, L}}) -> sunbeam_js:set_prop(Obj, Name, binary:part(Str, S, L))
                end,
                lists:zip(Names, Captures)
            ),
            Obj;
        _ ->
            undefined
    end.

char_idx_to_byte_offset(Str, 0) ->
    _ = Str, 0;
char_idx_to_byte_offset(Str, Idx) ->
    char_walk_bytes(Str, Idx, 0).

char_walk_bytes(_, 0, Acc) -> Acc;
char_walk_bytes(<<>>, _, Acc) -> Acc + 1;
char_walk_bytes(<<C/utf8, Rest/binary>>, N, Acc) ->
    Size = byte_size(<<C/utf8>>),
    char_walk_bytes(Rest, N - 1, Acc + Size).

byte_offset_to_char_idx(Str, ByteOff) ->
    Prefix = binary:part(Str, 0, min(ByteOff, byte_size(Str))),
    sunbeam_js:str_len(Prefix).

string_match(Str, {ts_regexp, Ref} = Re) ->
    #{is_global := IsGlobal} = sunbeam_js:get_heap(Ref),
    case IsGlobal of
        false ->
            regexp_exec(Re, Str);
        true ->
            sunbeam_js:set_regexp_last_index(Ref, 0),
            Matches = collect_global_matches(Re, Str, []),
            case Matches of
                [] -> null;
                _ -> sunbeam_js:new_array(Matches)
            end
    end;
string_match(Str, PatVal) ->
    Re = make_regexp(sunbeam_js:to_string(PatVal), <<>>),
    regexp_exec(Re, Str).

collect_global_matches({ts_regexp, Ref} = Re, Str, Acc) ->
    case regexp_exec(Re, Str) of
        null -> lists:reverse(Acc);
        MatchArr ->
            MatchedStr = sunbeam_js:get_prop(MatchArr, 0),
            case MatchedStr of
                <<>> ->
                    LI = sunbeam_js:get_regexp_last_index(Ref),
                    sunbeam_js:set_regexp_last_index(Ref, LI + 1);
                _ -> ok
            end,
            collect_global_matches(Re, Str, [MatchedStr | Acc])
    end.

string_match_all(Str, {ts_regexp, Ref}) ->
    #{pattern := Pat, flags := Flags, is_global := IsGlobal} = sunbeam_js:get_heap(Ref),
    case IsGlobal of
        false ->
            sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"String.prototype.matchAll called with a non-global RegExp argument">>));
        true ->
            Clone = make_regexp(Pat, Flags),
            Matches = collect_global_match_objs(Clone, Str, []),
            sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(Matches))
    end;
string_match_all(Str, PatVal) ->
    Re = make_regexp(sunbeam_js:to_string(PatVal), <<"g">>),
    string_match_all(Str, Re).

collect_global_match_objs({ts_regexp, Ref} = Re, Str, Acc) ->
    case regexp_exec(Re, Str) of
        null -> lists:reverse(Acc);
        MatchArr ->
            case sunbeam_js:get_prop(MatchArr, 0) of
                <<>> ->
                    LI = sunbeam_js:get_regexp_last_index(Ref),
                    sunbeam_js:set_regexp_last_index(Ref, LI + 1);
                _ -> ok
            end,
            collect_global_match_objs(Re, Str, [MatchArr | Acc])
    end.

string_search(Str, {ts_regexp, Ref}) ->
    #{compiled := MP} = sunbeam_js:get_heap(Ref),
    case re:run(Str, MP, [{capture, first, index}]) of
        nomatch -> -1;
        {match, [{StartByte, _}]} ->
            case sunbeam_js:is_ascii(Str) of
                true -> StartByte;
                false -> byte_offset_to_char_idx(Str, StartByte)
            end
    end;
string_search(Str, PatVal) ->
    Re = make_regexp(sunbeam_js:to_string(PatVal), <<>>),
    string_search(Str, Re).

string_split_regexp(Str, {ts_regexp, Ref}, Limit) ->
    #{compiled := MP} = sunbeam_js:get_heap(Ref),
    Parts = re:split(Str, MP, [{return, binary}]),
    Limited = case Limit of
        unlimited -> Parts;
        N -> lists:sublist(Parts, N)
    end,
    sunbeam_js:new_array(Limited).

string_replace(Str, {ts_regexp, Ref}, Replacement, ReplaceAll) ->
    #{compiled := MP, is_global := IsGlobal} = sunbeam_js:get_heap(Ref),
    case ReplaceAll andalso (not IsGlobal) of
        true ->
            sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"String.prototype.replaceAll called with a non-global RegExp argument">>));
        false ->
            if IsGlobal -> sunbeam_js:set_regexp_last_index(Ref, 0); true -> ok end,
            DoGlobal = IsGlobal orelse ReplaceAll,
            replace_with_mp(Str, MP, Replacement, DoGlobal, 0, [])
    end;
string_replace(Str, SearchVal, Replacement, ReplaceAll) ->
    Needle = sunbeam_js:to_string(SearchVal),
    IsFn = is_js_fn(Replacement),
    case {Needle, ReplaceAll, IsFn} of
        {<<>>, false, true} ->
            Rep = sunbeam_js:to_string(sunbeam_rt:call(Replacement, undefined, [<<>>, 0, Str])),
            <<Rep/binary, Str/binary>>;
        {<<>>, false, false} ->
            Rep = sunbeam_js:to_string(Replacement),
            <<Rep/binary, Str/binary>>;
        {_, false, true} ->
            case binary:match(Str, Needle) of
                nomatch -> Str;
                {Pos, Len} ->
                    Pre = binary:part(Str, 0, Pos),
                    Post = binary:part(Str, Pos + Len, byte_size(Str) - Pos - Len),
                    Rep = sunbeam_js:to_string(sunbeam_rt:call(Replacement, undefined, [Needle, byte_offset_to_char_idx(Str, Pos), Str])),
                    <<Pre/binary, Rep/binary, Post/binary>>
            end;
        {_, false, false} ->
            case binary:match(Str, Needle) of
                nomatch -> Str;
                {Pos, Len} ->
                    Pre = binary:part(Str, 0, Pos),
                    Post = binary:part(Str, Pos + Len, byte_size(Str) - Pos - Len),
                    Rep = expand_replacement_str(sunbeam_js:to_string(Replacement), Needle, [], Pre, Post),
                    <<Pre/binary, Rep/binary, Post/binary>>
            end;
        {_, true, true} ->
            replace_all_str_fn(Str, Needle, Replacement, 0, []);
        {_, true, false} ->
            RepBin = sunbeam_js:to_string(Replacement),
            case Needle of
                <<>> ->
                    Chars = [<<C/utf8>> || <<C/utf8>> <= Str],
                    iolist_to_binary([RepBin, lists:join(RepBin, Chars), RepBin]);
                _ ->
                    binary:replace(Str, Needle, RepBin, [global])
            end
    end.

replace_all_str_fn(Str, <<>>, Fn, _, _) ->
    Chars = [<<C/utf8>> || <<C/utf8>> <= Str],
    {Parts, _} = lists:mapfoldl(
        fun(Ch, Idx) ->
            Rep = sunbeam_js:to_string(sunbeam_rt:call(Fn, undefined, [<<>>, Idx, Str])),
            {[Rep, Ch], Idx + 1}
        end,
        0,
        Chars
    ),
    EndRep = sunbeam_js:to_string(sunbeam_rt:call(Fn, undefined, [<<>>, length(Chars), Str])),
    iolist_to_binary([Parts, EndRep]);
replace_all_str_fn(Str, Needle, Fn, Pos, Acc) ->
    Size = byte_size(Str),
    case binary:match(Str, Needle, [{scope, {Pos, Size - Pos}}]) of
        nomatch ->
            Rest = binary:part(Str, Pos, Size - Pos),
            iolist_to_binary(lists:reverse([Rest | Acc]));
        {MPos, MLen} ->
            Pre = binary:part(Str, Pos, MPos - Pos),
            Rep = sunbeam_js:to_string(sunbeam_rt:call(Fn, undefined, [Needle, byte_offset_to_char_idx(Str, MPos), Str])),
            replace_all_str_fn(Str, Needle, Fn, MPos + MLen, [Rep, Pre | Acc])
    end.

replace_with_mp(Str, MP, Replacement, DoGlobal, ByteOff, Acc) ->
    Size = byte_size(Str),
    case ByteOff > Size of
        true -> iolist_to_binary(lists:reverse(Acc));
        false ->
            case re:run(Str, MP, [{capture, all, index}, {offset, ByteOff}]) of
                nomatch ->
                    Rest = binary:part(Str, ByteOff, Size - ByteOff),
                    iolist_to_binary(lists:reverse([Rest | Acc]));
                {match, [{StartB, LenB} | GroupIdxs]} ->
                    PreChunk = binary:part(Str, ByteOff, StartB - ByteOff),
                    FullPre = binary:part(Str, 0, StartB),
                    FullPost = binary:part(Str, StartB + LenB, Size - StartB - LenB),
                    MatchBin = binary:part(Str, StartB, LenB),
                    Groups = pad_capture_groups(MP, Str, GroupIdxs),
                    RepBin = case is_js_fn(Replacement) of
                        true ->
                            OffsetChar = byte_offset_to_char_idx(Str, StartB),
                            FnArgs = [MatchBin | Groups] ++ [OffsetChar, Str],
                            sunbeam_js:to_string(sunbeam_rt:call(Replacement, undefined, FnArgs));
                        false ->
                            expand_replacement_str(sunbeam_js:to_string(Replacement), MatchBin, Groups, FullPre, FullPost)
                    end,
                    case DoGlobal of
                        false ->
                            iolist_to_binary(lists:reverse([FullPost, RepBin, PreChunk | Acc]));
                        true ->
                            NextOff = case LenB of
                                0 -> StartB + 1;
                                _ -> StartB + LenB
                            end,
                            Acc1 = case LenB of
                                0 when StartB < Size ->
                                    ExtraByte = binary:part(Str, StartB, 1),
                                    [ExtraByte, RepBin, PreChunk | Acc];
                                _ ->
                                    [RepBin, PreChunk | Acc]
                            end,
                            replace_with_mp(Str, MP, Replacement, true, NextOff, Acc1)
                    end
            end
    end.

expand_replacement_str(Rep, Match, Groups, Pre, Post) ->
    expand_rep_loop(Rep, Match, Groups, Pre, Post, []).

expand_rep_loop(<<>>, _, _, _, _, Acc) -> iolist_to_binary(lists:reverse(Acc));
expand_rep_loop(<<"$$", Rest/binary>>, M, G, Pre, Post, Acc) ->
    expand_rep_loop(Rest, M, G, Pre, Post, [<<"$">> | Acc]);
expand_rep_loop(<<"$&", Rest/binary>>, M, G, Pre, Post, Acc) ->
    expand_rep_loop(Rest, M, G, Pre, Post, [M | Acc]);
expand_rep_loop(<<"$`", Rest/binary>>, M, G, Pre, Post, Acc) ->
    expand_rep_loop(Rest, M, G, Pre, Post, [Pre | Acc]);
expand_rep_loop(<<"$'", Rest/binary>>, M, G, Pre, Post, Acc) ->
    expand_rep_loop(Rest, M, G, Pre, Post, [Post | Acc]);
expand_rep_loop(<<"$", D, Rest/binary>>, M, G, Pre, Post, Acc) when D >= $1, D =< $9 ->
    Idx = D - $0,
    Val = case Idx =< length(G) of
        true ->
            case lists:nth(Idx, G) of
                undefined -> <<>>;
                B -> B
            end;
        false -> <<"$", D>>
    end,
    expand_rep_loop(Rest, M, G, Pre, Post, [Val | Acc]);
expand_rep_loop(<<C, Rest/binary>>, M, G, Pre, Post, Acc) ->
    expand_rep_loop(Rest, M, G, Pre, Post, [<<C>> | Acc]).

%%====================================================================
%% Date
%%====================================================================

install_date(GlobalObj) ->
    ObjProto = sunbeam_rt:get_state({proto, object}, null),
    DateProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, date}, DateProto),

    DateCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        case sunbeam_rt:new_target() of
            undefined ->
                %% Called without `new`: returns string of current date
                format_date_iso(erlang:system_time(millisecond));
            _ ->
                Ms = case Args of
                    [] -> erlang:system_time(millisecond);
                    [V] -> parse_date_arg(V);
                    [Y, M | Rest] -> compute_date_ms(Y, M, Rest)
                end,
                make_date(Ms)
        end
    end, <<"Date">>, 7),
    def_const(DateCtor, <<"prototype">>, DateProto),
    def_prop(DateProto, <<"constructor">>, DateCtor),
    sunbeam_rt:put_state({ctor, date}, DateCtor),

    def_fn(DateCtor, <<"now">>, 0, fun(_, _) -> erlang:system_time(millisecond) end),
    def_fn(DateCtor, <<"parse">>, 1, fun(_, Args) -> parse_date_string(sunbeam_js:to_string(arg(Args, 0))) end),
    def_fn(DateCtor, <<"UTC">>, 7, fun(_, Args) ->
        case Args of
            [Y, M | Rest] -> compute_date_ms(Y, M, Rest);
            [Y] -> compute_date_ms(Y, 0, []);
            [] -> {ts_num, nan}
        end
    end),

    def_fn(DateProto, <<"getTime">>, 0, fun({ts_date, Ref}, _) -> maps:get(ms, sunbeam_js:get_heap(Ref)) end),
    def_fn(DateProto, <<"valueOf">>, 0, fun({ts_date, Ref}, _) -> maps:get(ms, sunbeam_js:get_heap(Ref)) end),
    def_fn(DateProto, <<"setTime">>, 1, fun({ts_date, Ref}, Args) ->
        Ms = case sunbeam_js:to_number(arg(Args, 0)) of
            {ts_num, _} -> {ts_num, nan};
            N -> trunc(N)
        end,
        Entry = sunbeam_js:get_heap(Ref),
        sunbeam_js:put_heap(Ref, Entry#{ms => Ms}),
        Ms
    end),
    def_fn(DateProto, <<"toISOString">>, 0, fun({ts_date, Ref}, _) ->
        case maps:get(ms, sunbeam_js:get_heap(Ref)) of
            {ts_num, _} -> sunbeam_rt:throw_js(new_error(<<"RangeError">>, <<"Invalid time value">>));
            Ms -> format_date_iso(Ms)
        end
    end),
    def_fn(DateProto, <<"toJSON">>, 0, fun(This, _) ->
        case sunbeam_rt:call_method(This, <<"getTime">>, []) of
            {ts_num, _} -> null;
            Ms -> format_date_iso(Ms)
        end
    end),
    def_fn(DateProto, <<"toString">>, 0, fun({ts_date, Ref}, _) ->
        case maps:get(ms, sunbeam_js:get_heap(Ref)) of
            {ts_num, _} -> <<"Invalid Date">>;
            Ms -> format_date_iso(Ms)
        end
    end),
    def_fn(DateProto, <<"toUTCString">>, 0, fun({ts_date, Ref}, _) ->
        case maps:get(ms, sunbeam_js:get_heap(Ref)) of
            {ts_num, _} -> <<"Invalid Date">>;
            Ms -> format_date_iso(Ms)
        end
    end),
    def_fn(DateProto, <<"getTimezoneOffset">>, 0, fun(_, _) -> 0 end),

    DateGetters = [
        {<<"getFullYear">>, year}, {<<"getUTCFullYear">>, year},
        {<<"getMonth">>, month}, {<<"getUTCMonth">>, month},
        {<<"getDate">>, day}, {<<"getUTCDate">>, day},
        {<<"getDay">>, dow}, {<<"getUTCDay">>, dow},
        {<<"getHours">>, hour}, {<<"getUTCHours">>, hour},
        {<<"getMinutes">>, minute}, {<<"getUTCMinutes">>, minute},
        {<<"getSeconds">>, second}, {<<"getUTCSeconds">>, second},
        {<<"getMilliseconds">>, ms}, {<<"getUTCMilliseconds">>, ms}
    ],
    lists:foreach(
        fun({Name, Field}) ->
            def_fn(DateProto, Name, 0, fun({ts_date, Ref}, _) ->
                case maps:get(ms, sunbeam_js:get_heap(Ref)) of
                    {ts_num, _} -> {ts_num, nan};
                    Ms -> extract_date_field(Ms, Field)
                end
            end)
        end,
        DateGetters
    ),

    def_prop(GlobalObj, <<"Date">>, DateCtor),
    ok.

make_date(Ms) ->
    Ref = sunbeam_js:alloc_ref(),
    Entry = #{
        type => date,
        ms => Ms,
        props => #{},
        order => [],
        proto => sunbeam_rt:get_state({proto, date}, undefined),
        extensible => true
    },
    sunbeam_js:put_heap(Ref, Entry),
    {ts_date, Ref}.

parse_date_arg({ts_date, Ref}) -> maps:get(ms, sunbeam_js:get_heap(Ref));
parse_date_arg(N) when is_integer(N) -> N;
parse_date_arg(F) when is_float(F) -> trunc(F);
parse_date_arg(S) when is_binary(S) -> parse_date_string(S);
parse_date_arg(Other) ->
    case sunbeam_js:to_number(Other) of
        {ts_num, _} -> {ts_num, nan};
        N -> trunc(N)
    end.

parse_date_string(Bin) ->
    S = string:trim(Bin),
    %% Try OTP calendar:rfc3339_to_system_time first
    try
        calendar:rfc3339_to_system_time(binary_to_list(S), [{unit, millisecond}])
    catch _:_ ->
        %% Try YYYY-MM-DD shorthand
        case re:run(S, <<"^(\\d{4})-(\\d{2})-(\\d{2})$">>, [{capture, all_but_first, binary}]) of
            {match, [YB, MB, DB]} ->
                compute_date_ms(binary_to_integer(YB), binary_to_integer(MB) - 1, [binary_to_integer(DB)]);
            _ ->
                {ts_num, nan}
        end
    end.

compute_date_ms(YArg, MArg, Rest) ->
    Y0 = trunc(sunbeam_js:to_number_raw(YArg)),
    Y = if Y0 >= 0, Y0 =< 99 -> 1900 + Y0; true -> Y0 end,
    M = trunc(sunbeam_js:to_number_raw(MArg)),
    D = trunc(sunbeam_js:to_number_raw(arg(Rest, 0, 1))),
    H = trunc(sunbeam_js:to_number_raw(arg(Rest, 1, 0))),
    Min = trunc(sunbeam_js:to_number_raw(arg(Rest, 2, 0))),
    Sec = trunc(sunbeam_js:to_number_raw(arg(Rest, 3, 0))),
    Ms = trunc(sunbeam_js:to_number_raw(arg(Rest, 4, 0))),
    %% Normalize month overflow
    TotalMonths = Y * 12 + M,
    Year1 = floor_div(TotalMonths, 12),
    Month1 = (TotalMonths - Year1 * 12) + 1,
    EpochGreg = calendar:datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}}),
    BaseGreg = calendar:datetime_to_gregorian_seconds({{Year1, Month1, 1}, {0, 0, 0}}),
    TotalSec = (BaseGreg - EpochGreg) + (D - 1) * 86400 + H * 3600 + Min * 60 + Sec,
    TotalSec * 1000 + Ms.

floor_div(A, B) when A >= 0 -> A div B;
floor_div(A, B) -> -((-A + B - 1) div B).

format_date_iso(Ms) ->
    Sec = floor_div(Ms, 1000),
    RemMs = Ms - Sec * 1000,
    EpochGreg = calendar:datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}}),
    {{Y, Mo, D}, {H, Mi, S}} = calendar:gregorian_seconds_to_datetime(EpochGreg + Sec),
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0BT~2..0B:~2..0B:~2..0B.~3..0BZ", [Y, Mo, D, H, Mi, S, RemMs])).

extract_date_field(Ms, Field) ->
    Sec = floor_div(Ms, 1000),
    RemMs = Ms - Sec * 1000,
    EpochGreg = calendar:datetime_to_gregorian_seconds({{1970, 1, 1}, {0, 0, 0}}),
    {{Y, Mo, D}, {H, Mi, S}} = calendar:gregorian_seconds_to_datetime(EpochGreg + Sec),
    case Field of
        year -> Y;
        month -> Mo - 1;
        day -> D;
        dow -> calendar:day_of_the_week(Y, Mo, D) rem 7;
        hour -> H;
        minute -> Mi;
        second -> S;
        ms -> RemMs
    end.

%%====================================================================
%% Map, Set, WeakMap, WeakSet
%%====================================================================

norm_key({ts_num, nan}) -> {k_nan};
norm_key(N) when is_number(N), N == 0 -> {k_num, 0};
norm_key(N) when is_float(N) ->
    case trunc(N) of
        I when I == N -> {k_num, I};
        _ -> {k_num, N}
    end;
norm_key(I) when is_integer(I) -> {k_num, I};
norm_key(K) -> {k_val, K}.

install_collections(GlobalObj) ->
    ObjProto = sunbeam_rt:get_state({proto, object}, null),
    IterSym = well_known_symbol(iterator),
    TagSym = well_known_symbol(to_string_tag),

    %% ---- Map ----
    MapProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, map}, MapProto),
    def_const(MapProto, TagSym, <<"Map">>),

    MapCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        M = new_map(false),
        case arg(Args, 0) of
            undefined -> M;
            null -> M;
            Iterable ->
                lists:foreach(
                    fun(Pair) ->
                        K = sunbeam_js:get_prop(Pair, 0),
                        V = sunbeam_js:get_prop(Pair, 1),
                        map_set(M, K, V)
                    end,
                    collect_iterable(Iterable)
                ),
                M
        end
    end, <<"Map">>, 0),
    def_const(MapCtor, <<"prototype">>, MapProto),
    def_prop(MapProto, <<"constructor">>, MapCtor),

    def_fn(MapProto, <<"set">>, 2, fun(This, Args) -> map_set(This, arg(Args, 0), arg(Args, 1)) end),
    def_fn(MapProto, <<"get">>, 1, fun(This, Args) -> map_get(This, arg(Args, 0)) end),
    def_fn(MapProto, <<"has">>, 1, fun(This, Args) -> map_has(This, arg(Args, 0)) end),
    def_fn(MapProto, <<"delete">>, 1, fun(This, Args) -> map_delete(This, arg(Args, 0)) end),
    def_fn(MapProto, <<"clear">>, 0, fun({ts_map, Ref}, _) ->
        Entry = sunbeam_js:get_heap_for_write(Ref),
        sunbeam_js:put_heap(Ref, Entry#{items => #{}, order => []}),
        undefined
    end),
    def_fn(MapProto, <<"forEach">>, 1, fun({ts_map, Ref} = This, Args) ->
        Cb = arg(Args, 0),
        ThisArg = arg(Args, 1),
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        lists:foreach(
            fun(NK) ->
                {K, V} = maps:get(NK, Items),
                sunbeam_rt:call(Cb, ThisArg, [V, K, This])
            end,
            Order
        ),
        undefined
    end),
    def_fn(MapProto, <<"keys">>, 0, fun({ts_map, Ref}, _) ->
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        Ks = [element(1, maps:get(NK, Items)) || NK <- Order],
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(Ks))
    end),
    def_fn(MapProto, <<"values">>, 0, fun({ts_map, Ref}, _) ->
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        Vs = [element(2, maps:get(NK, Items)) || NK <- Order],
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(Vs))
    end),
    EntriesFn = fun({ts_map, Ref}, _) ->
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        Ps = [begin {K, V} = maps:get(NK, Items), sunbeam_js:new_array([K, V]) end || NK <- Order],
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(Ps))
    end,
    def_fn(MapProto, <<"entries">>, 0, EntriesFn),
    def_fn(MapProto, IterSym, 0, EntriesFn),

    def_fn(MapCtor, <<"groupBy">>, 2, fun(_, Args) ->
        Items = collect_iterable(arg(Args, 0)),
        Cb = arg(Args, 1),
        Res = new_map(false),
        lists:foldl(
            fun(Item, Idx) ->
                K = sunbeam_rt:call(Cb, undefined, [Item, Idx]),
                Arr = case map_has(Res, K) of
                    true -> map_get(Res, K);
                    false ->
                        A = sunbeam_js:new_array(),
                        map_set(Res, K, A),
                        A
                end,
                sunbeam_js:array_push(Arr, Item),
                Idx + 1
            end,
            0,
            Items
        ),
        Res
    end),
    def_prop(GlobalObj, <<"Map">>, MapCtor),

    %% ---- WeakMap ----
    WeakMapProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, weak_map}, WeakMapProto),
    def_const(WeakMapProto, TagSym, <<"WeakMap">>),
    WeakMapCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        M = new_map(true),
        case arg(Args, 0) of
            undefined -> M;
            null -> M;
            Iterable ->
                lists:foreach(
                    fun(Pair) ->
                        map_set(M, sunbeam_js:get_prop(Pair, 0), sunbeam_js:get_prop(Pair, 1))
                    end,
                    collect_iterable(Iterable)
                ),
                M
        end
    end, <<"WeakMap">>, 0),
    def_const(WeakMapCtor, <<"prototype">>, WeakMapProto),
    def_prop(WeakMapProto, <<"constructor">>, WeakMapCtor),
    def_fn(WeakMapProto, <<"set">>, 2, fun(This, Args) -> weak_map_set(This, arg(Args, 0), arg(Args, 1)) end),
    def_fn(WeakMapProto, <<"get">>, 1, fun(This, Args) -> weak_map_get(This, arg(Args, 0)) end),
    def_fn(WeakMapProto, <<"has">>, 1, fun(This, Args) -> weak_map_has(This, arg(Args, 0)) end),
    def_fn(WeakMapProto, <<"delete">>, 1, fun(This, Args) -> weak_map_delete(This, arg(Args, 0)) end),
    def_prop(GlobalObj, <<"WeakMap">>, WeakMapCtor),

    %% ---- Set ----
    SetProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, set}, SetProto),
    def_const(SetProto, TagSym, <<"Set">>),

    SetCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        S = new_set(false),
        case arg(Args, 0) of
            undefined -> S;
            null -> S;
            Iterable ->
                lists:foreach(fun(V) -> set_add(S, V) end, collect_iterable(Iterable)),
                S
        end
    end, <<"Set">>, 0),
    def_const(SetCtor, <<"prototype">>, SetProto),
    def_prop(SetProto, <<"constructor">>, SetCtor),

    def_fn(SetProto, <<"add">>, 1, fun(This, Args) -> set_add(This, arg(Args, 0)) end),
    def_fn(SetProto, <<"has">>, 1, fun(This, Args) -> set_has(This, arg(Args, 0)) end),
    def_fn(SetProto, <<"delete">>, 1, fun(This, Args) -> set_delete(This, arg(Args, 0)) end),
    def_fn(SetProto, <<"clear">>, 0, fun({ts_set, Ref}, _) ->
        Entry = sunbeam_js:get_heap_for_write(Ref),
        sunbeam_js:put_heap(Ref, Entry#{items => #{}, order => []}),
        undefined
    end),
    def_fn(SetProto, <<"forEach">>, 1, fun({ts_set, Ref} = This, Args) ->
        Cb = arg(Args, 0),
        ThisArg = arg(Args, 1),
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        lists:foreach(
            fun(NK) ->
                V = maps:get(NK, Items),
                sunbeam_rt:call(Cb, ThisArg, [V, V, This])
            end,
            Order
        ),
        undefined
    end),
    SetValsFn = fun({ts_set, Ref}, _) ->
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        Vs = [maps:get(NK, Items) || NK <- Order],
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(Vs))
    end,
    def_fn(SetProto, <<"values">>, 0, SetValsFn),
    def_fn(SetProto, <<"keys">>, 0, SetValsFn),
    def_fn(SetProto, IterSym, 0, SetValsFn),
    def_fn(SetProto, <<"entries">>, 0, fun({ts_set, Ref}, _) ->
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        Ps = [begin V = maps:get(NK, Items), sunbeam_js:new_array([V, V]) end || NK <- Order],
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(Ps))
    end),
    %% ES2025 Set methods (union, intersection, difference, symmetricDifference, isSubsetOf, isSupersetOf, isDisjointFrom)
    def_fn(SetProto, <<"union">>, 1, fun({ts_set, Ref}, Args) ->
        Other = arg(Args, 0),
        Out = new_set(false),
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        lists:foreach(fun(NK) -> set_add(Out, maps:get(NK, Items)) end, Order),
        lists:foreach(fun(V) -> set_add(Out, V) end, collect_set_like(Other)),
        Out
    end),
    def_fn(SetProto, <<"intersection">>, 1, fun({ts_set, Ref}, Args) ->
        Other = arg(Args, 0),
        Out = new_set(false),
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        lists:foreach(fun(NK) ->
            V = maps:get(NK, Items),
            case set_like_has(Other, V) of
                true -> set_add(Out, V);
                false -> ok
            end
        end, Order),
        Out
    end),
    def_fn(SetProto, <<"difference">>, 1, fun({ts_set, Ref}, Args) ->
        Other = arg(Args, 0),
        Out = new_set(false),
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        lists:foreach(fun(NK) ->
            V = maps:get(NK, Items),
            case set_like_has(Other, V) of
                true -> ok;
                false -> set_add(Out, V)
            end
        end, Order),
        Out
    end),
    def_fn(SetProto, <<"symmetricDifference">>, 1, fun({ts_set, Ref}, Args) ->
        Other = arg(Args, 0),
        Out = new_set(false),
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        lists:foreach(fun(NK) -> set_add(Out, maps:get(NK, Items)) end, Order),
        lists:foreach(fun(V) ->
            case set_has(Out, V) of
                true -> set_delete(Out, V);
                false -> set_add(Out, V)
            end
        end, collect_set_like(Other)),
        Out
    end),
    def_fn(SetProto, <<"isSubsetOf">>, 1, fun({ts_set, Ref}, Args) ->
        Other = arg(Args, 0),
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        lists:all(fun(NK) -> set_like_has(Other, maps:get(NK, Items)) end, Order)
    end),
    def_fn(SetProto, <<"isSupersetOf">>, 1, fun({ts_set, _} = This, Args) ->
        Other = arg(Args, 0),
        lists:all(fun(V) -> set_has(This, V) end, collect_set_like(Other))
    end),
    def_fn(SetProto, <<"isDisjointFrom">>, 1, fun({ts_set, Ref}, Args) ->
        Other = arg(Args, 0),
        #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
        not lists:any(fun(NK) -> set_like_has(Other, maps:get(NK, Items)) end, Order)
    end),
    def_prop(GlobalObj, <<"Set">>, SetCtor),

    %% ---- WeakSet ----
    WeakSetProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, weak_set}, WeakSetProto),
    def_const(WeakSetProto, TagSym, <<"WeakSet">>),
    WeakSetCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        S = new_set(true),
        case arg(Args, 0) of
            undefined -> S;
            null -> S;
            Iterable ->
                lists:foreach(fun(V) -> set_add(S, V) end, collect_iterable(Iterable)),
                S
        end
    end, <<"WeakSet">>, 0),
    def_const(WeakSetCtor, <<"prototype">>, WeakSetProto),
    def_prop(WeakSetProto, <<"constructor">>, WeakSetCtor),
    def_fn(WeakSetProto, <<"add">>, 1, fun(This, Args) -> weak_set_add(This, arg(Args, 0)) end),
    def_fn(WeakSetProto, <<"has">>, 1, fun(This, Args) -> weak_set_has(This, arg(Args, 0)) end),
    def_fn(WeakSetProto, <<"delete">>, 1, fun(This, Args) -> weak_set_delete(This, arg(Args, 0)) end),
    def_prop(GlobalObj, <<"WeakSet">>, WeakSetCtor),

    %% ---- WeakRef (ES2021) ----
    WeakRefProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, weak_ref}, WeakRefProto),
    def_const(WeakRefProto, TagSym, <<"WeakRef">>),
    WeakRefCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        Target = arg(Args, 0),
        case is_weak_target(Target) of
            true ->
                {ts_obj, Ref} = Obj = sunbeam_js:new_object_with_proto(WeakRefProto),
                Entry = sunbeam_js:get_heap(Ref),
                sunbeam_js:put_heap(Ref, Entry#{weak_ref_target => Target}),
                Obj;
            false ->
                sunbeam_rt:throw_type_error(<<"Invalid value used as weak ref target">>)
        end
    end, <<"WeakRef">>, 1),
    def_const(WeakRefCtor, <<"prototype">>, WeakRefProto),
    def_prop(WeakRefProto, <<"constructor">>, WeakRefCtor),
    def_fn(WeakRefProto, <<"deref">>, 0, fun(This, _Args) ->
        case This of
            {ts_obj, Ref} ->
                case sunbeam_js:get_heap(Ref) of
                    #{weak_ref_target := Target} -> Target;
                    _ -> undefined
                end;
            _ -> undefined
        end
    end),
    def_prop(GlobalObj, <<"WeakRef">>, WeakRefCtor),

    %% ---- FinalizationRegistry (ES2021) ----
    FinRegProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, finalization_registry}, FinRegProto),
    def_const(FinRegProto, TagSym, <<"FinalizationRegistry">>),
    FinRegCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        Cb = arg(Args, 0),
        case sunbeam_js:typeof(Cb) =:= <<"function">> of
            true ->
                {ts_obj, Ref} = Obj = sunbeam_js:new_object_with_proto(FinRegProto),
                Entry = sunbeam_js:get_heap(Ref),
                sunbeam_js:put_heap(Ref, Entry#{fin_reg_cb => Cb, fin_reg_tokens => #{}}),
                Obj;
            false ->
                sunbeam_rt:throw_type_error(<<"FinalizationRegistry cleanup callback must be a function">>)
        end
    end, <<"FinalizationRegistry">>, 1),
    def_const(FinRegCtor, <<"prototype">>, FinRegProto),
    def_prop(FinRegProto, <<"constructor">>, FinRegCtor),
    def_fn(FinRegProto, <<"register">>, 2, fun({ts_obj, Ref}, Args) ->
        Target = arg(Args, 0),
        _Held = arg(Args, 1),
        Token = arg(Args, 2),
        case is_weak_target(Target) of
            false -> sunbeam_rt:throw_type_error(<<"Invalid value used as FinalizationRegistry target">>);
            true ->
                case Token of
                    undefined -> undefined;
                    _ ->
                        case is_weak_target(Token) of
                            false -> sunbeam_rt:throw_type_error(<<"Invalid unregister token">>);
                            true ->
                                Entry = sunbeam_js:get_heap(Ref),
                                Toks = maps:get(fin_reg_tokens, Entry, #{}),
                                sunbeam_js:put_heap(Ref, Entry#{fin_reg_tokens => Toks#{Token => true}}),
                                undefined
                        end
                end
        end
    end),
    def_fn(FinRegProto, <<"unregister">>, 1, fun({ts_obj, Ref}, Args) ->
        Token = arg(Args, 0),
        case is_weak_target(Token) of
            false -> sunbeam_rt:throw_type_error(<<"Invalid unregister token">>);
            true ->
                Entry = sunbeam_js:get_heap(Ref),
                Toks = maps:get(fin_reg_tokens, Entry, #{}),
                case maps:is_key(Token, Toks) of
                    true ->
                        sunbeam_js:put_heap(Ref, Entry#{fin_reg_tokens => maps:remove(Token, Toks)}),
                        true;
                    false ->
                        false
                end
        end
    end),
    def_prop(GlobalObj, <<"FinalizationRegistry">>, FinRegCtor),
    ok.

is_weak_target({ts_obj, _}) -> true;
is_weak_target({ts_arr, _}) -> true;
is_weak_target({ts_fn, _}) -> true;
is_weak_target({ts_map, _}) -> true;
is_weak_target({ts_set, _}) -> true;
is_weak_target({ts_promise, _}) -> true;
is_weak_target({ts_date, _}) -> true;
is_weak_target({ts_regexp, _}) -> true;
is_weak_target({ts_ab, _}) -> true;
is_weak_target({ts_ta, _}) -> true;
is_weak_target({ts_dv, _}) -> true;
is_weak_target({ts_sym, _, _}) -> true;
is_weak_target({ts_error, _}) -> true;
is_weak_target(_) -> false.

new_map(IsWeak) ->
    Ref = sunbeam_js:alloc_ref(),
    ProtoKey = case IsWeak of true -> weak_map; false -> map end,
    Entry = #{
        type => map,
        weak => IsWeak,
        items => #{},
        order => [],
        props => #{},
        order_props => [],
        proto => sunbeam_rt:get_state({proto, ProtoKey}, undefined),
        extensible => true
    },
    sunbeam_js:put_heap(Ref, Entry),
    {ts_map, Ref}.

map_set({ts_map, Ref} = M, K, V) ->
    Entry = #{items := Items, order := Order} = sunbeam_js:get_heap_for_write(Ref),
    NK = norm_key(K),
    NewOrder = case maps:is_key(NK, Items) of
        true -> Order;
        false -> Order ++ [NK]
    end,
    sunbeam_js:put_heap(Ref, Entry#{items => Items#{NK => {K, V}}, order => NewOrder}),
    M.

map_get({ts_map, Ref}, K) ->
    #{items := Items} = sunbeam_js:get_heap_raw(Ref),
    case maps:find(norm_key(K), Items) of
        {ok, {_, V}} -> V;
        error -> undefined
    end.

fast_map_get_items(Items, K) ->
    case maps:find(norm_key(K), Items) of
        {ok, {_, V}} -> V;
        error -> undefined
    end.

map_has({ts_map, Ref}, K) ->
    #{items := Items} = sunbeam_js:get_heap_raw(Ref),
    maps:is_key(norm_key(K), Items).

fast_map_has_items(Items, K) ->
    maps:is_key(norm_key(K), Items).

map_delete({ts_map, Ref}, K) ->
    Entry = #{items := Items, order := Order} = sunbeam_js:get_heap_for_write(Ref),
    NK = norm_key(K),
    case maps:is_key(NK, Items) of
        false -> false;
        true ->
            sunbeam_js:put_heap(Ref, Entry#{
                items => maps:remove(NK, Items),
                order => lists:delete(NK, Order)
            }),
            true
    end.

new_set(IsWeak) ->
    Ref = sunbeam_js:alloc_ref(),
    ProtoKey = case IsWeak of true -> weak_set; false -> set end,
    Entry = #{
        type => set,
        weak => IsWeak,
        items => #{},
        order => [],
        props => #{},
        proto => sunbeam_rt:get_state({proto, ProtoKey}, undefined),
        extensible => true
    },
    sunbeam_js:put_heap(Ref, Entry),
    {ts_set, Ref}.

%% Arena-aware WeakMap / WeakSet:
%% Local `{lref, Tab, Id}` keys live in the owning process's pdict (zero ETS,
%% zero arena escape, automatic GC when the request arena ends!) and are flushed
%% into the WeakMap/WeakSet's ETS entry only if `escape_req_arena/0` fires.
weak_map_set({ts_map, WRef} = M, {_, {lref, Tab, Id}} = K, V) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            PKey = {weak_map, WRef, Id},
            case erlang:put(PKey, {K, V}) of
                undefined -> sunbeam_rt:track_arena_weak_key(PKey);
                _ -> ok
            end,
            M;
        _ ->
            Entry = #{items := Items} = sunbeam_js:get_heap(WRef),
            sunbeam_js:put_heap(WRef, Entry#{items => Items#{norm_key(K) => {K, V}}}),
            M
    end;
weak_map_set({ts_map, WRef} = M, K, V) ->
    Entry = #{items := Items} = sunbeam_js:get_heap(WRef),
    sunbeam_js:put_heap(WRef, Entry#{items => Items#{norm_key(K) => {K, V}}}),
    M.

weak_map_get({ts_map, WRef}, {_, {lref, Tab, Id}} = K) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get({weak_map, WRef, Id}) of
                {_, V} -> V;
                undefined -> map_get({ts_map, WRef}, K)
            end;
        _ ->
            map_get({ts_map, WRef}, K)
    end;
weak_map_get(M, K) ->
    map_get(M, K).

weak_map_has({ts_map, WRef}, {_, {lref, Tab, Id}} = K) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get({weak_map, WRef, Id}) of
                {_, _} -> true;
                undefined -> map_has({ts_map, WRef}, K)
            end;
        _ ->
            map_has({ts_map, WRef}, K)
    end;
weak_map_has(M, K) ->
    map_has(M, K).

weak_map_delete({ts_map, WRef}, {_, {lref, Tab, Id}} = K) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:erase({weak_map, WRef, Id}) of
                {_, _} -> true;
                undefined -> map_delete({ts_map, WRef}, K)
            end;
        _ ->
            map_delete({ts_map, WRef}, K)
    end;
weak_map_delete(M, K) ->
    map_delete(M, K).

weak_set_add({ts_set, WRef} = S, {_, {lref, Tab, Id}} = V) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            PKey = {weak_set, WRef, Id},
            case erlang:put(PKey, V) of
                undefined -> sunbeam_rt:track_arena_weak_key(PKey);
                _ -> ok
            end,
            S;
        _ ->
            Entry = #{items := Items} = sunbeam_js:get_heap(WRef),
            NK = norm_key(V),
            case maps:is_key(NK, Items) of
                true -> S;
                false ->
                    sunbeam_js:put_heap(WRef, Entry#{items => Items#{NK => V}}),
                    S
            end
    end;
weak_set_add({ts_set, WRef} = S, V) ->
    Entry = #{items := Items} = sunbeam_js:get_heap(WRef),
    NK = norm_key(V),
    case maps:is_key(NK, Items) of
        true -> S;
        false ->
            sunbeam_js:put_heap(WRef, Entry#{items => Items#{NK => V}}),
            S
    end.

weak_set_has({ts_set, WRef}, {_, {lref, Tab, Id}} = V) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get({weak_set, WRef, Id}) of
                undefined -> set_has({ts_set, WRef}, V);
                _ -> true
            end;
        _ ->
            set_has({ts_set, WRef}, V)
    end;
weak_set_has(S, V) ->
    set_has(S, V).

weak_set_delete({ts_set, WRef}, {_, {lref, Tab, Id}} = V) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:erase({weak_set, WRef, Id}) of
                undefined -> set_delete({ts_set, WRef}, V);
                _ -> true
            end;
        _ ->
            set_delete({ts_set, WRef}, V)
    end;
weak_set_delete(S, V) ->
    set_delete(S, V).

set_add({ts_set, Ref} = S, V) ->
    Entry = #{items := Items, order := Order} = sunbeam_js:get_heap_for_write(Ref),
    NK = norm_key(V),
    case maps:is_key(NK, Items) of
        true -> S;
        false ->
            sunbeam_js:put_heap(Ref, Entry#{items => Items#{NK => V}, order => Order ++ [NK]}),
            S
    end.

set_has({ts_set, Ref}, V) ->
    #{items := Items} = sunbeam_js:get_heap_raw(Ref),
    maps:is_key(norm_key(V), Items).

fast_set_has_items(Items, V) ->
    maps:is_key(norm_key(V), Items).

set_delete({ts_set, Ref}, V) ->
    Entry = #{items := Items, order := Order} = sunbeam_js:get_heap_for_write(Ref),
    NK = norm_key(V),
    case maps:is_key(NK, Items) of
        false -> false;
        true ->
            sunbeam_js:put_heap(Ref, Entry#{
                items => maps:remove(NK, Items),
                order => lists:delete(NK, Order)
            }),
            true
    end.

collect_set_like({ts_set, Ref}) ->
    #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
    [maps:get(NK, Items) || NK <- Order];
collect_set_like(Other) ->
    case sunbeam_js:is_object_like(Other) of
        false -> sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"Set argument must be an object">>));
        true ->
            KeysFn = sunbeam_js:get_prop(Other, <<"keys">>),
            case is_js_fn(KeysFn) of
                true ->
                    Iter = sunbeam_rt:call(KeysFn, Other, []),
                    drain_js_iter(Iter, []);
                false ->
                    collect_iterable(Other)
            end
    end.

drain_js_iter(Iter, Acc) ->
    Step = sunbeam_rt:call_method0(Iter, <<"next">>),
    case sunbeam_js:to_bool(sunbeam_js:get_prop(Step, <<"done">>)) of
        true -> lists:reverse(Acc);
        false -> drain_js_iter(Iter, [sunbeam_js:get_prop(Step, <<"value">>) | Acc])
    end.

set_like_has({ts_set, _} = S, V) ->
    set_has(S, V);
set_like_has(Other, V) ->
    sunbeam_js:to_bool(sunbeam_rt:call_method1(Other, <<"has">>, V)).

%%====================================================================
%% ArrayBuffer, SharedArrayBuffer, DataView, TypedArrays & Buffer API
%%====================================================================

buf_new(Bin) when is_binary(Bin) ->
    buf_new(Bin, node_buffer).

buf_new(Bin, Kind) when is_binary(Bin) ->
    Ref = sunbeam_js:alloc_ref(),
    ProtoKey = case Kind of
        array_buffer -> array_buffer;
        shared_array_buffer -> shared_array_buffer;
        data_view -> data_view;
        node_buffer -> node_buffer
    end,
    Proto = sunbeam_rt:get_state({proto, ProtoKey}, sunbeam_rt:get_state({proto, array_buffer}, undefined)),
    Entry = #{
        type => buf,
        kind => Kind,
        bin => Bin,
        byte_offset => 0,
        byte_length => byte_size(Bin),
        props => #{},
        order => [],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap(Ref, Entry),
    {ts_buf, Ref}.

buf_bytes(Bin) when is_binary(Bin) -> Bin;
buf_bytes({ts_buf, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{mutbuf := Res, byte_offset := Off, byte_length := Len} ->
            sunbeam_nif:mutbuf_to_bin(Res, Off, Len);
        #{bin := Bin, byte_offset := Off, byte_length := Len} ->
            binary:part(Bin, Off, Len);
        _ -> <<>>
    end;
buf_bytes({ts_typed_arr, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{kind := Kind, buf_ref := BRef, byte_offset := Off, length := Len} ->
            Bpe = typed_array_bpe(Kind),
            case sunbeam_js:get_heap(BRef) of
                #{mutbuf := Res} -> sunbeam_nif:mutbuf_to_bin(Res, Off, Len * Bpe);
                #{bin := Bin} -> binary:part(Bin, Off, Len * Bpe)
            end;
        _ -> <<>>
    end;
buf_bytes({ts_otp_bin, Bin}) -> Bin;
buf_bytes(_) -> <<>>.

buf_set_bytes({ts_buf, Ref}, NewBin) when is_binary(NewBin) ->
    Entry = sunbeam_js:get_heap(Ref),
    case maps:is_key(mutbuf, Entry) of
        true ->
            Res = sunbeam_nif:mutbuf_from_bin(NewBin),
            sunbeam_rt:heap_insert(Ref, Entry#{mutbuf => Res, byte_offset => 0, byte_length => byte_size(NewBin)});
        false ->
            sunbeam_rt:heap_insert(Ref, Entry#{bin => NewBin, byte_offset => 0, byte_length => byte_size(NewBin)})
    end,
    ok.

typed_array_bpe(uint8) -> 1;
typed_array_bpe(int8) -> 1;
typed_array_bpe(uint8_clamped) -> 1;
typed_array_bpe(uint16) -> 2;
typed_array_bpe(int16) -> 2;
typed_array_bpe(uint32) -> 4;
typed_array_bpe(int32) -> 4;
typed_array_bpe(float16) -> 2;
typed_array_bpe(float32) -> 4;
typed_array_bpe(float64) -> 8;
typed_array_bpe(bigint64) -> 8;
typed_array_bpe(biguint64) -> 8.

typed_array_new(Kind, Bin) when is_binary(Bin) ->
    Bpe = typed_array_bpe(Kind),
    Len = byte_size(Bin) div Bpe,
    {ts_buf, BRef} = buf_new(Bin, array_buffer),
    make_typed_arr_ref(Kind, BRef, 0, Len);
typed_array_new(Kind, Len) when is_integer(Len), Len >= 0 ->
    Bpe = typed_array_bpe(Kind),
    {ts_buf, BRef} = buf_new(binary:copy(<<0>>, Len * Bpe), array_buffer),
    make_typed_arr_ref(Kind, BRef, 0, Len).

make_typed_arr_ref(Kind, BRef, Offset, Len) ->
    Ref = sunbeam_js:alloc_ref(),
    Proto = sunbeam_rt:get_state({proto, {typed_arr, Kind}}, sunbeam_rt:get_state({proto, typed_arr}, undefined)),
    Entry = #{
        type => typed_arr,
        kind => Kind,
        buf_ref => BRef,
        byte_offset => Offset,
        length => Len,
        props => #{},
        order => [],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap(Ref, Entry),
    {ts_typed_arr, Ref}.

typed_array_get({ts_typed_arr, Ref}, Idx) ->
    #{kind := Kind, buf_ref := BRef, byte_offset := Off, length := Len} = sunbeam_js:get_heap_raw(Ref),
    if Idx < 0 orelse Idx >= Len -> undefined;
       Kind =:= uint8 orelse Kind =:= uint8_clamped ->
           case sunbeam_js:get_heap_raw(BRef) of
               #{mutbuf := Res} -> sunbeam_nif:mutbuf_get_u8(Res, Off + Idx);
               #{bin := Bin} -> binary:at(Bin, Off + Idx)
           end;
       true ->
           Bpe = typed_array_bpe(Kind),
           Slice = case sunbeam_js:get_heap_raw(BRef) of
               #{mutbuf := Res} -> sunbeam_nif:mutbuf_to_bin(Res, Off + Idx * Bpe, Bpe);
               #{bin := Bin} -> binary:part(Bin, Off + Idx * Bpe, Bpe)
           end,
           decode_typed_elem(Kind, Slice)
    end.

typed_array_set({ts_typed_arr, Ref}, Idx, Val) ->
    #{kind := Kind, buf_ref := BRef, byte_offset := Off, length := Len} = sunbeam_js:get_heap_raw(Ref),
    if Idx < 0 orelse Idx >= Len -> ok;
       Kind =:= uint8 ->
           Byte = (if is_integer(Val) -> Val; true -> sunbeam_js:to_int32(Val) end) band 16#FF,
           Pos = Off + Idx,
           case sunbeam_js:get_heap_raw(BRef) of
               #{mutbuf := Res} ->
                   _ = sunbeam_nif:mutbuf_set_u8(Res, Pos, Byte),
                   ok;
               #{bin := Bin} = BEntry when byte_size(Bin) >= 32 ->
                   case sunbeam_nif:is_loaded() of
                       true ->
                           Res = sunbeam_nif:mutbuf_from_bin(Bin),
                           _ = sunbeam_nif:mutbuf_set_u8(Res, Pos, Byte),
                           sunbeam_js:put_heap(BRef, (maps:remove(bin, BEntry))#{mutbuf => Res}),
                           ok;
                       false ->
                           <<Pre:Pos/binary, _:8, Post/binary>> = Bin,
                           sunbeam_rt:heap_insert(BRef, BEntry#{bin => <<Pre/binary, Byte:8, Post/binary>>}),
                           ok
                   end;
               #{bin := Bin} = BEntry ->
                   <<Pre:Pos/binary, _:8, Post/binary>> = Bin,
                   sunbeam_rt:heap_insert(BRef, BEntry#{bin => <<Pre/binary, Byte:8, Post/binary>>}),
                   ok
           end;
       true ->
           Bpe = typed_array_bpe(Kind),
           Pos = Off + Idx * Bpe,
           Encoded = encode_typed_elem(Kind, Val),
           case sunbeam_js:get_heap(BRef) of
               #{mutbuf := Res} ->
                   _ = sunbeam_nif:mutbuf_write_bytes(Res, Pos, Encoded),
                   ok;
               #{bin := Bin} = BEntry when byte_size(Bin) >= 32 ->
                   case sunbeam_nif:is_loaded() of
                       true ->
                           Res = sunbeam_nif:mutbuf_from_bin(Bin),
                           _ = sunbeam_nif:mutbuf_write_bytes(Res, Pos, Encoded),
                           sunbeam_js:put_heap(BRef, (maps:remove(bin, BEntry))#{mutbuf => Res}),
                           ok;
                       false ->
                           <<Pre:Pos/binary, _:Bpe/binary, Post/binary>> = Bin,
                           sunbeam_rt:heap_insert(BRef, BEntry#{bin => <<Pre/binary, Encoded/binary, Post/binary>>}),
                           ok
                   end;
               #{bin := Bin} = BEntry ->
                   <<Pre:Pos/binary, _:Bpe/binary, Post/binary>> = Bin,
                   sunbeam_rt:heap_insert(BRef, BEntry#{bin => <<Pre/binary, Encoded/binary, Post/binary>>}),
                   ok
           end
    end.

typed_array_write_bin(_BRef, _Pos, <<>>) ->
    ok;
typed_array_write_bin(BRef, Pos, Chunk) ->
    W = byte_size(Chunk),
    case sunbeam_js:get_heap(BRef) of
        #{mutbuf := Res} ->
            _ = sunbeam_nif:mutbuf_write_bytes(Res, Pos, Chunk),
            ok;
        #{bin := Bin} = BEntry ->
            <<Pre:Pos/binary, _:W/binary, Post/binary>> = Bin,
            sunbeam_js:put_heap(BRef, BEntry#{bin => <<Pre/binary, Chunk/binary, Post/binary>>}),
            ok
    end.

decode_typed_elem(uint8, <<V:8/unsigned>>) -> V;
decode_typed_elem(uint8_clamped, <<V:8/unsigned>>) -> V;
decode_typed_elem(int8, <<V:8/signed>>) -> V;
decode_typed_elem(uint16, <<V:16/little-unsigned>>) -> V;
decode_typed_elem(int16, <<V:16/little-signed>>) -> V;
decode_typed_elem(uint32, <<V:32/little-unsigned>>) -> V;
decode_typed_elem(int32, <<V:32/little-signed>>) -> V;
decode_typed_elem(float16, Bin) -> decode_f16(Bin, true);
decode_typed_elem(float32, <<V:32/little-float>>) -> V;
decode_typed_elem(float64, <<V:64/little-float>>) -> V;
decode_typed_elem(bigint64, <<V:64/little-signed>>) -> {ts_bigint, V};
decode_typed_elem(biguint64, <<V:64/little-unsigned>>) -> {ts_bigint, V}.

encode_typed_elem(uint8, V) -> <<(sunbeam_js:to_int32(V) band 16#FF):8/unsigned>>;
encode_typed_elem(uint8_clamped, V) ->
    N = sunbeam_js:to_number_raw(V),
    C = if N < 0 -> 0; N > 255 -> 255; true -> round(N) end,
    <<C:8/unsigned>>;
encode_typed_elem(int8, V) -> <<(sunbeam_js:to_int32(V)):8/signed>>;
encode_typed_elem(uint16, V) -> <<(sunbeam_js:to_int32(V)):16/little-unsigned>>;
encode_typed_elem(int16, V) -> <<(sunbeam_js:to_int32(V)):16/little-signed>>;
encode_typed_elem(uint32, V) -> <<(sunbeam_js:to_uint32(V)):32/little-unsigned>>;
encode_typed_elem(int32, V) -> <<(sunbeam_js:to_int32(V)):32/little-signed>>;
encode_typed_elem(float16, V) -> encode_f16(V, true);
encode_typed_elem(float32, V) -> <<(float(sunbeam_js:to_number_raw(V))):32/little-float>>;
encode_typed_elem(float64, V) -> <<(float(sunbeam_js:to_number_raw(V))):64/little-float>>;
encode_typed_elem(bigint64, V) ->
    {ts_bigint, I} = sunbeam_js:new_bigint(V),
    <<I:64/little-signed>>;
encode_typed_elem(biguint64, V) ->
    {ts_bigint, I} = sunbeam_js:new_bigint(V),
    <<I:64/little-unsigned>>.

decode_f16(Bin, LE) ->
    try
        if LE -> <<V:16/little-float>> = Bin, V; true -> <<V:16/big-float>> = Bin, V end
    catch
        error:{badmatch, _} ->
            Bits = if LE -> <<U:16/little-unsigned>> = Bin, U; true -> <<U:16/big-unsigned>> = Bin, U end,
            Sign = Bits bsr 15,
            Frac = Bits band 16#3FF,
            if
                Frac =/= 0 -> {ts_num, nan};
                Sign =:= 0 -> {ts_num, inf};
                true -> {ts_num, neg_inf}
            end
    end.

encode_f16(V, LE) ->
    case sunbeam_js:to_number(V) of
        {ts_num, nan} -> if LE -> <<16#7E00:16/little-unsigned>>; true -> <<16#7E00:16/big-unsigned>> end;
        {ts_num, inf} -> if LE -> <<16#7C00:16/little-unsigned>>; true -> <<16#7C00:16/big-unsigned>> end;
        {ts_num, neg_inf} -> if LE -> <<16#FC00:16/little-unsigned>>; true -> <<16#FC00:16/big-unsigned>> end;
        N ->
            F = float(N),
            try
                if LE -> <<F:16/little-float>>; true -> <<F:16/big-float>> end
            catch
                _:_ ->
                    if F >= 0 -> if LE -> <<16#7C00:16/little-unsigned>>; true -> <<16#7C00:16/big-unsigned>> end;
                       true -> if LE -> <<16#FC00:16/little-unsigned>>; true -> <<16#FC00:16/big-unsigned>> end
                    end
            end
    end.

install_binary_data(GlobalObj) ->
    ObjProto = sunbeam_rt:get_state({proto, object}, null),
    TagSym = well_known_symbol(to_string_tag),
    IterSym = well_known_symbol(iterator),

    %% ArrayBuffer
    ABProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, array_buffer}, ABProto),
    def_const(ABProto, TagSym, <<"ArrayBuffer">>),
    sunbeam_js:define_getter(ABProto, <<"byteLength">>, sunbeam_rt:make_native_fn(fun
        ({ts_buf, Ref}, _) ->
            case sunbeam_js:get_heap(Ref) of
                #{kind := array_buffer, byte_length := BLen} -> BLen;
                _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Method get ArrayBuffer.prototype.byteLength called on incompatible receiver">>))
            end;
        (_, _) ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Method get ArrayBuffer.prototype.byteLength called on incompatible receiver">>))
    end, <<"get byteLength">>, 0)),
    def_fn(ABProto, <<"slice">>, 2, fun({ts_buf, Ref}, Args) ->
        Entry = #{byte_offset := Off, byte_length := BLen} = sunbeam_js:get_heap(Ref),
        S = resolve_slice_idx(arg(Args, 0, 0), BLen),
        E = resolve_slice_idx(arg(Args, 1, BLen), BLen),
        Sub = if S >= E -> <<>>;
                 true ->
                     case Entry of
                         #{mutbuf := Res} -> sunbeam_nif:mutbuf_to_bin(Res, Off + S, E - S);
                         #{bin := Bin} -> binary:part(Bin, Off + S, E - S)
                     end
              end,
        buf_new(Sub, array_buffer)
    end),
    ABCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        Len = max(0, trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0)))),
        buf_new(binary:copy(<<0>>, Len), array_buffer)
    end, <<"ArrayBuffer">>, 1),
    def_const(ABCtor, <<"prototype">>, ABProto),
    def_prop(ABProto, <<"constructor">>, ABCtor),
    def_fn(ABCtor, <<"isView">>, 1, fun(_, Args) ->
        case arg(Args, 0) of
            {ts_typed_arr, _} -> true;
            {ts_buf, Ref} ->
                case sunbeam_js:get_heap(Ref) of
                    #{kind := data_view} -> true;
                    #{kind := node_buffer} -> true;
                    _ -> false
                end;
            _ -> false
        end
    end),
    def_prop(GlobalObj, <<"ArrayBuffer">>, ABCtor),

    %% SharedArrayBuffer
    SABProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, shared_array_buffer}, SABProto),
    def_const(SABProto, TagSym, <<"SharedArrayBuffer">>),
    sunbeam_js:define_getter(SABProto, <<"byteLength">>, sunbeam_rt:make_native_fn(fun
        ({ts_buf, Ref}, _) ->
            case sunbeam_js:get_heap(Ref) of
                #{kind := shared_array_buffer, byte_length := BLen} -> BLen;
                _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Method get SharedArrayBuffer.prototype.byteLength called on incompatible receiver">>))
            end;
        (_, _) ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Method get SharedArrayBuffer.prototype.byteLength called on incompatible receiver">>))
    end, <<"get byteLength">>, 0)),
    def_fn(SABProto, <<"slice">>, 2, fun({ts_buf, Ref}, Args) ->
        Entry = #{byte_offset := Off, byte_length := BLen} = sunbeam_js:get_heap(Ref),
        S = resolve_slice_idx(arg(Args, 0, 0), BLen),
        E = resolve_slice_idx(arg(Args, 1, BLen), BLen),
        Sub = if S >= E -> <<>>;
                 true ->
                     case Entry of
                         #{mutbuf := Res} -> sunbeam_nif:mutbuf_to_bin(Res, Off + S, E - S);
                         #{bin := Bin} -> binary:part(Bin, Off + S, E - S)
                     end
              end,
        buf_new(Sub, shared_array_buffer)
    end),
    SABCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        Len = max(0, trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0)))),
        buf_new(binary:copy(<<0>>, Len), shared_array_buffer)
    end, <<"SharedArrayBuffer">>, 1),
    def_const(SABCtor, <<"prototype">>, SABProto),
    def_prop(SABProto, <<"constructor">>, SABCtor),
    def_prop(GlobalObj, <<"SharedArrayBuffer">>, SABCtor),

    %% DataView
    DVProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, data_view}, DVProto),
    def_const(DVProto, TagSym, <<"DataView">>),
    DVCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        {ts_buf, BRef} = arg(Args, 0),
        BEntry = #{byte_length := BLen} = sunbeam_js:get_heap(BRef),
        Off = max(0, trunc(sunbeam_js:to_number_raw(arg(Args, 1, 0)))),
        Len = case arg(Args, 2) of
            undefined -> BLen - Off;
            L -> trunc(sunbeam_js:to_number_raw(L))
        end,
        Ref = sunbeam_js:alloc_ref(),
        BaseEntry = #{
            type => buf, kind => data_view,
            byte_offset => Off, byte_length => Len, underlying => BRef,
            props => #{}, rorder => [], proto => DVProto, extensible => true
        },
        Entry = case BEntry of
            #{mutbuf := Res} -> BaseEntry#{mutbuf => Res};
            #{bin := Bin} -> BaseEntry#{bin => Bin}
        end,
        sunbeam_js:put_heap_new(Ref, Entry),
        {ts_buf, Ref}
    end, <<"DataView">>, 1),
    def_const(DVCtor, <<"prototype">>, DVProto),
    def_prop(DVProto, <<"constructor">>, DVCtor),
    install_dataview_methods(DVProto),
    def_prop(GlobalObj, <<"DataView">>, DVCtor),

    %% TypedArray shared base prototype
    TAProto = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_rt:put_state({proto, typed_arr}, TAProto),
    def_fn(TAProto, <<"set">>, 2, fun({ts_typed_arr, DRef} = This, Args) ->
        Src = arg(Args, 0),
        Off = max(0, trunc(sunbeam_js:to_number_raw(arg(Args, 1, 0)))),
        #{kind := DKind, buf_ref := DBRef, byte_offset := DBOff, length := DLen} = sunbeam_js:get_heap(DRef),
        case Src of
            {ts_typed_arr, SRef} ->
                #{kind := SKind, length := SLen} = sunbeam_js:get_heap(SRef),
                case SKind =:= DKind andalso Off + SLen =< DLen of
                    true when SLen =:= 0 ->
                        undefined;
                    true ->
                        SrcBin = buf_bytes(Src),
                        Bpe = typed_array_bpe(DKind),
                        typed_array_write_bin(DBRef, DBOff + Off * Bpe, SrcBin),
                        undefined;
                    false ->
                        lists:foreach(
                            fun(I) -> typed_array_set(This, Off + I, typed_array_get(Src, I)) end,
                            lists:seq(0, SLen - 1)
                        ),
                        undefined
                end;
            {ts_buf, _} when DKind =:= uint8; DKind =:= uint8_clamped ->
                SrcBin = buf_bytes(Src),
                SLen = byte_size(SrcBin),
                if SLen =:= 0 -> undefined;
                   Off + SLen =< DLen ->
                       typed_array_write_bin(DBRef, DBOff + Off, SrcBin),
                       undefined;
                   true ->
                       CopyLen = max(0, DLen - Off),
                       if CopyLen > 0 -> typed_array_write_bin(DBRef, DBOff + Off, binary:part(SrcBin, 0, CopyLen));
                          true -> ok
                       end,
                       undefined
                end;
            _ ->
                SrcLen = sunbeam_js:to_uint32(sunbeam_js:get_prop(Src, <<"length">>)),
                lists:foreach(
                    fun(I) -> typed_array_set(This, Off + I, sunbeam_js:get_prop(Src, I)) end,
                    lists:seq(0, SrcLen - 1)
                ),
                undefined
        end
    end),
    def_fn(TAProto, <<"subarray">>, 2, fun({ts_typed_arr, Ref}, Args) ->
        #{kind := Kind, buf_ref := BRef, byte_offset := Off, length := Len} = sunbeam_js:get_heap(Ref),
        S = resolve_slice_idx(arg(Args, 0, 0), Len),
        E = resolve_slice_idx(arg(Args, 1, Len), Len),
        NewLen = max(0, E - S),
        make_typed_arr_ref(Kind, BRef, Off + S * typed_array_bpe(Kind), NewLen)
    end),
    def_fn(TAProto, <<"slice">>, 2, fun({ts_typed_arr, Ref}, Args) ->
        #{kind := Kind, buf_ref := BRef, byte_offset := Off, length := Len} = sunbeam_js:get_heap(Ref),
        S = resolve_slice_idx(arg(Args, 0, 0), Len),
        E = resolve_slice_idx(arg(Args, 1, Len), Len),
        NewLen = max(0, E - S),
        case NewLen of
            0 ->
                typed_array_new(Kind, 0);
            _ ->
                Bpe = typed_array_bpe(Kind),
                StartByte = Off + S * Bpe,
                ByteLen = NewLen * Bpe,
                SliceBin = case sunbeam_js:get_heap(BRef) of
                    #{mutbuf := Res} -> sunbeam_nif:mutbuf_to_bin(Res, StartByte, ByteLen);
                    #{bin := Bin} -> binary:part(Bin, StartByte, ByteLen)
                end,
                typed_array_new(Kind, SliceBin)
        end
    end),
    def_fn(TAProto, <<"fill">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{kind := Kind, buf_ref := BRef, byte_offset := Off, length := Len} = sunbeam_js:get_heap(Ref),
        Val = arg(Args, 0),
        S = resolve_slice_idx(arg(Args, 1, 0), Len),
        E = resolve_slice_idx(arg(Args, 2, Len), Len),
        FillLen = max(0, E - S),
        if FillLen =:= 0 ->
               This;
           Kind =:= uint8 ->
               Byte = sunbeam_js:to_int32(Val) band 16#FF,
               case sunbeam_js:get_heap(BRef) of
                   #{mutbuf := Res} ->
                       _ = sunbeam_nif:mutbuf_fill(Res, Off + S, Off + E, <<Byte:8>>),
                       This;
                   #{bin := Bin} = BEntry ->
                       Pos = Off + S,
                       FillBin = binary:copy(<<Byte:8>>, FillLen),
                       <<Pre:Pos/binary, _:FillLen/binary, Post/binary>> = Bin,
                       sunbeam_js:put_heap(BRef, BEntry#{bin => <<Pre/binary, FillBin/binary, Post/binary>>}),
                       This
               end;
           true ->
               lists:foreach(fun(I) -> typed_array_set(This, I, Val) end, lists:seq(S, E - 1)),
               This
        end
    end),
    def_fn(TAProto, <<"forEach">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Cb = arg(Args, 0),
        ThisArg = arg(Args, 1),
        lists:foreach(fun(I) -> sunbeam_rt:call(Cb, ThisArg, [typed_array_get(This, I), I, This]) end, lists:seq(0, Len - 1)),
        undefined
    end),
    def_fn(TAProto, <<"map">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{kind := Kind, length := Len} = sunbeam_js:get_heap(Ref),
        Cb = arg(Args, 0),
        ThisArg = arg(Args, 1),
        Out = typed_array_new(Kind, Len),
        lists:foreach(
            fun(I) -> typed_array_set(Out, I, sunbeam_rt:call(Cb, ThisArg, [typed_array_get(This, I), I, This])) end,
            lists:seq(0, Len - 1)
        ),
        Out
    end),
    def_fn(TAProto, <<"join">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Sep = case arg(Args, 0) of undefined -> <<",">>; S -> sunbeam_js:to_string(S) end,
        Parts = [sunbeam_js:to_string(typed_array_get(This, I)) || I <- lists:seq(0, Len - 1)],
        iolist_to_binary(lists:join(Sep, Parts))
    end),
    def_fn(TAProto, <<"toString">>, 0, fun(This, _) ->
        sunbeam_rt:call_method(This, <<"join">>, [<<",">>])
    end),
    def_fn(TAProto, <<"at">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Idx = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
        Norm = if Idx < 0 -> Len + Idx; true -> Idx end,
        typed_array_get(This, Norm)
    end),
    def_fn(TAProto, IterSym, 0, fun(This, _) -> sunbeam_js:make_array_like_iterator(This) end),
    def_fn(TAProto, <<"values">>, 0, fun(This, _) -> sunbeam_js:make_array_like_iterator(This) end),
    def_fn(TAProto, <<"keys">>, 0, fun({ts_typed_arr, Ref}, _) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(lists:seq(0, Len - 1)))
    end),
    def_fn(TAProto, <<"entries">>, 0, fun({ts_typed_arr, Ref} = This, _) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Pairs = [sunbeam_js:new_array([I, typed_array_get(This, I)]) || I <- lists:seq(0, Len - 1)],
        sunbeam_js:make_array_like_iterator(sunbeam_js:new_array(Pairs))
    end),
    def_fn(TAProto, <<"indexOf">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Target = arg(Args, 0),
        From0 = trunc(sunbeam_js:to_number_raw(arg(Args, 1, 0))),
        Start = max(0, if From0 < 0 -> Len + From0; true -> From0 end),
        ta_index_of(This, Target, Start, Len)
    end),
    def_fn(TAProto, <<"lastIndexOf">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Target = arg(Args, 0),
        From0 = case arg(Args, 1) of
            undefined -> Len - 1;
            F -> trunc(sunbeam_js:to_number_raw(F))
        end,
        Start = min(Len - 1, if From0 < 0 -> Len + From0; true -> From0 end),
        ta_last_index_of(This, Target, Start)
    end),
    def_fn(TAProto, <<"includes">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Target = arg(Args, 0),
        From0 = trunc(sunbeam_js:to_number_raw(arg(Args, 1, 0))),
        Start = max(0, if From0 < 0 -> Len + From0; true -> From0 end),
        ta_includes(This, Target, Start, Len)
    end),
    def_fn(TAProto, <<"find">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Fn = arg(Args, 0),
        ThisArg = arg(Args, 1),
        ta_find(This, Fn, ThisArg, 0, Len, value)
    end),
    def_fn(TAProto, <<"findIndex">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Fn = arg(Args, 0),
        ThisArg = arg(Args, 1),
        ta_find(This, Fn, ThisArg, 0, Len, index)
    end),
    def_fn(TAProto, <<"some">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Fn = arg(Args, 0),
        ThisArg = arg(Args, 1),
        ta_find(This, Fn, ThisArg, 0, Len, index) =/= -1
    end),
    def_fn(TAProto, <<"every">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Fn = arg(Args, 0),
        ThisArg = arg(Args, 1),
        ta_every(This, Fn, ThisArg, 0, Len)
    end),
    def_fn(TAProto, <<"filter">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{kind := Kind, length := Len} = sunbeam_js:get_heap(Ref),
        Fn = arg(Args, 0),
        ThisArg = arg(Args, 1),
        Kept = lists:filtermap(fun(I) ->
            V = typed_array_get(This, I),
            case sunbeam_js:to_bool(sunbeam_rt:call(Fn, ThisArg, [V, I, This])) of
                true -> {true, V};
                false -> false
            end
        end, lists:seq(0, Len - 1)),
        Out = typed_array_new(Kind, length(Kept)),
        lists:foldl(fun(V, I) -> typed_array_set(Out, I, V), I + 1 end, 0, Kept),
        Out
    end),
    def_fn(TAProto, <<"map">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{kind := Kind, length := Len} = sunbeam_js:get_heap(Ref),
        Fn = arg(Args, 0),
        ThisArg = arg(Args, 1),
        Out = typed_array_new(Kind, Len),
        lists:foreach(fun(I) ->
            V = typed_array_get(This, I),
            typed_array_set(Out, I, sunbeam_rt:call(Fn, ThisArg, [V, I, This]))
        end, lists:seq(0, Len - 1)),
        Out
    end),
    def_fn(TAProto, <<"reduce">>, 1, fun({ts_typed_arr, Ref} = This, Args) ->
        #{length := Len} = sunbeam_js:get_heap(Ref),
        Fn = arg(Args, 0),
        case length(Args) >= 2 of
            true ->
                lists:foldl(fun(I, Acc) ->
                    sunbeam_rt:call(Fn, undefined, [Acc, typed_array_get(This, I), I, This])
                end, arg(Args, 1), lists:seq(0, Len - 1));
            false when Len =:= 0 ->
                sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"Reduce of empty array with no initial value">>));
            false ->
                lists:foldl(fun(I, Acc) ->
                    sunbeam_rt:call(Fn, undefined, [Acc, typed_array_get(This, I), I, This])
                end, typed_array_get(This, 0), lists:seq(1, Len - 1))
        end
    end),
    sunbeam_js:define_getter(TAProto, TagSym, sunbeam_rt:make_native_fn(fun
        ({ts_typed_arr, Ref}, _) ->
            #{kind := Kind} = sunbeam_js:get_heap(Ref),
            typed_array_name(Kind);
        (_, _) ->
            undefined
    end, <<"get [Symbol.toStringTag]">>, 0)),
    sunbeam_js:define_getter(TAProto, <<"buffer">>, sunbeam_rt:make_native_fn(fun
        ({ts_typed_arr, Ref}, _) ->
            #{buf_ref := BRef} = sunbeam_js:get_heap(Ref),
            {ts_buf, BRef};
        (_, _) ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Method get %TypedArray%.prototype.buffer called on incompatible receiver">>))
    end, <<"get buffer">>, 0)),
    sunbeam_js:define_getter(TAProto, <<"byteLength">>, sunbeam_rt:make_native_fn(fun
        ({ts_typed_arr, Ref}, _) ->
            #{kind := Kind, length := Len} = sunbeam_js:get_heap(Ref),
            Len * typed_array_bpe(Kind);
        (_, _) ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Method get %TypedArray%.prototype.byteLength called on incompatible receiver">>))
    end, <<"get byteLength">>, 0)),
    sunbeam_js:define_getter(TAProto, <<"byteOffset">>, sunbeam_rt:make_native_fn(fun
        ({ts_typed_arr, Ref}, _) ->
            #{byte_offset := Off} = sunbeam_js:get_heap(Ref),
            Off;
        (_, _) ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Method get %TypedArray%.prototype.byteOffset called on incompatible receiver">>))
    end, <<"get byteOffset">>, 0)),
    sunbeam_js:define_getter(TAProto, <<"length">>, sunbeam_rt:make_native_fn(fun
        ({ts_typed_arr, Ref}, _) ->
            #{length := Len} = sunbeam_js:get_heap(Ref),
            Len;
        (_, _) ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Method get %TypedArray%.prototype.length called on incompatible receiver">>))
    end, <<"get length">>, 0)),

    TypedArrays = [
        {<<"Uint8Array">>, uint8}, {<<"Int8Array">>, int8}, {<<"Uint8ClampedArray">>, uint8_clamped},
        {<<"Uint16Array">>, uint16}, {<<"Int16Array">>, int16},
        {<<"Uint32Array">>, uint32}, {<<"Int32Array">>, int32},
        {<<"Float16Array">>, float16}, {<<"Float32Array">>, float32}, {<<"Float64Array">>, float64},
        {<<"BigInt64Array">>, bigint64}, {<<"BigUint64Array">>, biguint64}
    ],
    lists:foreach(
        fun({NameBin, Kind}) ->
            SubProto = sunbeam_js:new_object_with_proto(TAProto),
            Bpe = typed_array_bpe(Kind),
            def_const(SubProto, TagSym, NameBin),
            def_const(SubProto, <<"BYTES_PER_ELEMENT">>, Bpe),
            sunbeam_rt:put_state({proto, {typed_arr, Kind}}, SubProto),
            Ctor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
                construct_typed_array(Kind, Args)
            end, NameBin, 3),
            def_const(Ctor, <<"prototype">>, SubProto),
            def_const(Ctor, <<"BYTES_PER_ELEMENT">>, Bpe),
            def_prop(SubProto, <<"constructor">>, Ctor),
            def_fn(Ctor, <<"from">>, 1, fun(_, Args) ->
                Src = arg(Args, 0),
                MapFn = arg(Args, 1),
                ThisArg = arg(Args, 2),
                RawItems = collect_iterable_or_array_like(Src),
                Items = case MapFn of
                    undefined -> RawItems;
                    _ ->
                        {Mapped, _} = lists:mapfoldl(
                            fun(E, I) -> {sunbeam_rt:call(MapFn, ThisArg, [E, I]), I + 1} end,
                            0,
                            RawItems
                        ),
                        Mapped
                end,
                TA = typed_array_new(Kind, length(Items)),
                lists:foldl(fun(V, I) -> typed_array_set(TA, I, V), I + 1 end, 0, Items),
                TA
            end),
            def_fn(Ctor, <<"of">>, 0, fun(_, Args) ->
                TA = typed_array_new(Kind, length(Args)),
                lists:foldl(fun(V, I) -> typed_array_set(TA, I, V), I + 1 end, 0, Args),
                TA
            end),
            def_prop(GlobalObj, NameBin, Ctor)
        end,
        TypedArrays
    ),
    ok.

construct_typed_array(Kind, []) ->
    typed_array_new(Kind, 0);
construct_typed_array(Kind, [N]) when is_integer(N); is_float(N) ->
    typed_array_new(Kind, max(0, trunc(N)));
construct_typed_array(Kind, [{ts_buf, BRef} | Rest]) ->
    #{byte_length := BLen} = sunbeam_js:get_heap(BRef),
    Bpe = typed_array_bpe(Kind),
    Off = max(0, trunc(sunbeam_js:to_number_raw(arg(Rest, 0, 0)))),
    Len = case arg(Rest, 1) of
        undefined -> (BLen - Off) div Bpe;
        L -> trunc(sunbeam_js:to_number_raw(L))
    end,
    make_typed_arr_ref(Kind, BRef, Off, Len);
construct_typed_array(Kind, [Src | _]) ->
    Items = collect_iterable(Src),
    TA = typed_array_new(Kind, length(Items)),
    lists:foldl(fun(V, I) -> typed_array_set(TA, I, V), I + 1 end, 0, Items),
    TA.

install_dataview_methods(DVProto) ->
    Getters = [
        {<<"getInt8">>, 1, fun(B, _) -> <<V:8/signed>> = B, V end},
        {<<"getUint8">>, 1, fun(B, _) -> <<V:8/unsigned>> = B, V end},
        {<<"getInt16">>, 2, fun(B, LE) -> if LE -> <<V:16/little-signed>> = B, V; true -> <<V:16/big-signed>> = B, V end end},
        {<<"getUint16">>, 2, fun(B, LE) -> if LE -> <<V:16/little-unsigned>> = B, V; true -> <<V:16/big-unsigned>> = B, V end end},
        {<<"getInt32">>, 4, fun(B, LE) -> if LE -> <<V:32/little-signed>> = B, V; true -> <<V:32/big-signed>> = B, V end end},
        {<<"getUint32">>, 4, fun(B, LE) -> if LE -> <<V:32/little-unsigned>> = B, V; true -> <<V:32/big-unsigned>> = B, V end end},
        {<<"getFloat16">>, 2, fun(B, LE) -> decode_f16(B, LE) end},
        {<<"getFloat32">>, 4, fun(B, LE) -> if LE -> <<V:32/little-float>> = B, V; true -> <<V:32/big-float>> = B, V end end},
        {<<"getFloat64">>, 8, fun(B, LE) -> if LE -> <<V:64/little-float>> = B, V; true -> <<V:64/big-float>> = B, V end end},
        {<<"getBigInt64">>, 8, fun(B, LE) -> if LE -> <<V:64/little-signed>> = B, {ts_bigint, V}; true -> <<V:64/big-signed>> = B, {ts_bigint, V} end end},
        {<<"getBigUint64">>, 8, fun(B, LE) -> if LE -> <<V:64/little-unsigned>> = B, {ts_bigint, V}; true -> <<V:64/big-unsigned>> = B, {ts_bigint, V} end end}
    ],
    lists:foreach(
        fun({Name, Size, Dec}) ->
            def_fn(DVProto, Name, 1, fun({ts_buf, Ref}, Args) ->
                #{byte_offset := BaseOff, byte_length := ViewLen, underlying := URef} = sunbeam_js:get_heap(Ref),
                RelOff = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
                if RelOff < 0 orelse RelOff + Size > ViewLen ->
                    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Offset is outside the bounds of the DataView">>));
                   true -> ok
                end,
                Off = BaseOff + RelOff,
                LE = sunbeam_js:to_bool(arg(Args, 1, false)),
                Slice = case sunbeam_js:get_heap(URef) of
                    #{mutbuf := Res} -> sunbeam_nif:mutbuf_to_bin(Res, Off, Size);
                    #{bin := Bin} -> binary:part(Bin, Off, Size)
                end,
                Dec(Slice, LE)
            end)
        end,
        Getters
    ),
    Setters = [
        {<<"setInt8">>, 1, fun(V, _) -> <<(sunbeam_js:to_int32(V)):8/signed>> end},
        {<<"setUint8">>, 1, fun(V, _) -> <<(sunbeam_js:to_int32(V)):8/unsigned>> end},
        {<<"setInt16">>, 2, fun(V, LE) -> I = sunbeam_js:to_int32(V), if LE -> <<I:16/little-signed>>; true -> <<I:16/big-signed>> end end},
        {<<"setUint16">>, 2, fun(V, LE) -> I = sunbeam_js:to_int32(V), if LE -> <<I:16/little-unsigned>>; true -> <<I:16/big-unsigned>> end end},
        {<<"setInt32">>, 4, fun(V, LE) -> I = sunbeam_js:to_int32(V), if LE -> <<I:32/little-signed>>; true -> <<I:32/big-signed>> end end},
        {<<"setUint32">>, 4, fun(V, LE) -> I = sunbeam_js:to_uint32(V), if LE -> <<I:32/little-unsigned>>; true -> <<I:32/big-unsigned>> end end},
        {<<"setFloat16">>, 2, fun(V, LE) -> encode_f16(V, LE) end},
        {<<"setFloat32">>, 4, fun(V, LE) -> F = float(sunbeam_js:to_number_raw(V)), if LE -> <<F:32/little-float>>; true -> <<F:32/big-float>> end end},
        {<<"setFloat64">>, 8, fun(V, LE) -> F = float(sunbeam_js:to_number_raw(V)), if LE -> <<F:64/little-float>>; true -> <<F:64/big-float>> end end},
        {<<"setBigInt64">>, 8, fun(V, LE) -> {ts_bigint, I} = sunbeam_js:new_bigint(V), if LE -> <<I:64/little-signed>>; true -> <<I:64/big-signed>> end end},
        {<<"setBigUint64">>, 8, fun(V, LE) -> {ts_bigint, I} = sunbeam_js:new_bigint(V), if LE -> <<I:64/little-unsigned>>; true -> <<I:64/big-unsigned>> end end}
    ],
    lists:foreach(
        fun({Name, Size, Enc}) ->
            def_fn(DVProto, Name, 2, fun({ts_buf, Ref}, Args) ->
                Entry = #{byte_offset := BaseOff, byte_length := ViewLen, underlying := URef} = sunbeam_js:get_heap(Ref),
                RelOff = trunc(sunbeam_js:to_number_raw(arg(Args, 0, 0))),
                if RelOff < 0 orelse RelOff + Size > ViewLen ->
                    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Offset is outside the bounds of the DataView">>));
                   true -> ok
                end,
                Off = BaseOff + RelOff,
                Bytes = Enc(arg(Args, 1), sunbeam_js:to_bool(arg(Args, 2, false))),
                case sunbeam_js:get_heap(URef) of
                    #{mutbuf := Res} ->
                        _ = sunbeam_nif:mutbuf_write_bytes(Res, Off, Bytes),
                        undefined;
                    #{bin := Bin} = UEntry ->
                        <<Pre:Off/binary, _:Size/binary, Post/binary>> = Bin,
                        NewBin = <<Pre/binary, Bytes/binary, Post/binary>>,
                        sunbeam_rt:heap_insert(URef, UEntry#{bin => NewBin}),
                        sunbeam_rt:heap_insert(Ref, Entry#{bin => NewBin}),
                        undefined
                end
            end)
        end,
        Setters
    ),
    ok.

resolve_slice_idx(Val, Len) ->
    I = trunc(sunbeam_js:to_number_raw(Val)),
    if I < 0 -> max(0, Len + I); true -> min(Len, I) end.

%%====================================================================
%% Proxy & Reflect
%%====================================================================

install_proxy_reflect(GlobalObj) ->
    ProxyCtor = sunbeam_rt:make_native_ctor(fun(_This, Args) ->
        make_proxy(arg(Args, 0), arg(Args, 1))
    end, <<"Proxy">>, 2),
    def_fn(ProxyCtor, <<"revocable">>, 2, fun(_, Args) ->
        {ts_proxy, Ref} = P = make_proxy(arg(Args, 0), arg(Args, 1)),
        RevokeFn = sunbeam_rt:make_native_fn(fun(_, _) ->
            Entry = sunbeam_js:get_heap(Ref),
            sunbeam_js:put_heap(Ref, Entry#{revoked => true}),
            undefined
        end, <<"revoke">>, 0),
        sunbeam_js:new_object([{<<"proxy">>, P}, {<<"revoke">>, RevokeFn}])
    end),
    def_prop(GlobalObj, <<"Proxy">>, ProxyCtor),

    Reflect = sunbeam_js:new_object(),
    def_const(Reflect, well_known_symbol(to_string_tag), <<"Reflect">>),
    def_fn(Reflect, <<"get">>, 2, fun(_, Args) ->
        Target = arg(Args, 0),
        Key = arg(Args, 1),
        Recv = arg(Args, 2, Target),
        sunbeam_js:get_prop_with_receiver(Target, Key, Recv)
    end),
    def_fn(Reflect, <<"set">>, 3, fun(_, Args) ->
        Target = arg(Args, 0),
        Key = arg(Args, 1),
        Val = arg(Args, 2),
        Recv = arg(Args, 3, Target),
        sunbeam_js:set_prop_with_receiver(Target, Key, Val, Recv),
        true
    end),
    def_fn(Reflect, <<"has">>, 2, fun(_, Args) ->
        sunbeam_js:has_prop(arg(Args, 1), arg(Args, 0))
    end),
    def_fn(Reflect, <<"deleteProperty">>, 2, fun(_, Args) ->
        sunbeam_js:del_prop(arg(Args, 0), arg(Args, 1))
    end),
    def_fn(Reflect, <<"apply">>, 3, fun(_, Args) ->
        sunbeam_rt:apply_fn(arg(Args, 0), arg(Args, 1), arg(Args, 2))
    end),
    def_fn(Reflect, <<"construct">>, 2, fun(_, Args) ->
        Target = arg(Args, 0),
        case sunbeam_rt:is_constructor(Target) of
            false ->
                sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"Target is not a constructor">>));
            true ->
                NewTarget = case length(Args) >= 3 of
                    true -> arg(Args, 2);
                    false -> Target
                end,
                case sunbeam_rt:is_constructor(NewTarget) of
                    false ->
                        sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"newTarget is not a constructor">>));
                    true ->
                        ArgsArg = arg(Args, 1),
                        ArgsList = case ArgsArg of
                            {ts_arr, _} -> sunbeam_js:array_to_list(ArgsArg);
                            _ ->
                                case sunbeam_js:is_object_like(ArgsArg) of
                                    true ->
                                        Len = sunbeam_js:to_uint32(sunbeam_js:get_prop(ArgsArg, <<"length">>)),
                                        [sunbeam_js:get_prop(ArgsArg, I) || I <- lists:seq(0, Len - 1)];
                                    false ->
                                        sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"CreateListFromArrayLike called on non-object">>))
                                end
                        end,
                        sunbeam_rt:construct(Target, ArgsList, NewTarget)
                end
        end
    end),
    def_fn(Reflect, <<"ownKeys">>, 1, fun(_, Args) ->
        sunbeam_js:new_array(sunbeam_js:own_keys(arg(Args, 0)))
    end),
    def_fn(Reflect, <<"getPrototypeOf">>, 1, fun(_, Args) -> sunbeam_js:get_proto(arg(Args, 0)) end),
    def_fn(Reflect, <<"setPrototypeOf">>, 2, fun(_, Args) ->
        sunbeam_js:set_proto(arg(Args, 0), arg(Args, 1)),
        true
    end),
    def_fn(Reflect, <<"isExtensible">>, 1, fun(_, Args) -> sunbeam_js:is_extensible(arg(Args, 0)) end),
    def_fn(Reflect, <<"preventExtensions">>, 1, fun(_, Args) ->
        sunbeam_js:prevent_extensions(arg(Args, 0)),
        true
    end),
    def_fn(Reflect, <<"getOwnPropertyDescriptor">>, 2, fun(_, Args) ->
        sunbeam_js:get_own_property_descriptor(arg(Args, 0), arg(Args, 1))
    end),
    def_fn(Reflect, <<"defineProperty">>, 3, fun(_, Args) ->
        ObjCtor = sunbeam_rt:get_state({ctor, object}, undefined),
        try
            sunbeam_rt:call_method(ObjCtor, <<"defineProperty">>, Args),
            true
        catch _:_ -> false
        end
    end),
    def_prop(GlobalObj, <<"Reflect">>, Reflect),
    ok.

make_proxy(Target, Handler) ->
    case sunbeam_js:is_object_like(Target) andalso sunbeam_js:is_object_like(Handler) of
        false ->
            sunbeam_rt:throw_js(new_error(<<"TypeError">>, <<"Cannot create proxy with a non-object as target or handler">>));
        true ->
            Ref = sunbeam_js:alloc_ref(),
            sunbeam_js:put_heap(Ref, #{type => proxy, target => Target, handler => Handler, revoked => false}),
            {ts_proxy, Ref}
    end.

%%====================================================================
%% Global Utilities, URI, Base64, Timers, structuredClone, Console
%%====================================================================

install_global_utils(GlobalObj) ->
    def_const(GlobalObj, <<"undefined">>, undefined),
    def_const(GlobalObj, <<"NaN">>, {ts_num, nan}),
    def_const(GlobalObj, <<"Infinity">>, {ts_num, inf}),
    def_prop(GlobalObj, <<"globalThis">>, GlobalObj),
    def_prop(GlobalObj, <<"global">>, GlobalObj),

    def_fn(GlobalObj, <<"parseInt">>, 2, fun(_, Args) -> js_parse_int(arg(Args, 0), arg(Args, 1)) end),
    def_fn(GlobalObj, <<"parseFloat">>, 1, fun(_, Args) -> js_parse_float(arg(Args, 0)) end),
    def_fn(GlobalObj, <<"eval">>, 1, fun(_, Args) ->
        case arg(Args, 0) of
            Code when is_binary(Code) ->
                case code:ensure_loaded(sunbeam_node_runtime_mods) of
                    {module, sunbeam_node_runtime_mods} ->
                        case erlang:function_exported(sunbeam_node_runtime_mods, eval_js, 2) of
                            true -> sunbeam_node_runtime_mods:eval_js(Code, GlobalObj);
                            false -> undefined
                        end;
                    _ -> undefined
                end;
            Other -> Other
        end
    end),
    def_fn(GlobalObj, <<"escape">>, 1, fun(_, Args) ->
        encode_uri_bin(sunbeam_js:to_string(arg(Args, 0)), component)
    end),
    def_fn(GlobalObj, <<"unescape">>, 1, fun(_, Args) ->
        decode_uri_bin(sunbeam_js:to_string(arg(Args, 0)))
    end),
    def_fn(GlobalObj, <<"isNaN">>, 1, fun(_, Args) -> sunbeam_js:to_number(arg(Args, 0)) =:= {ts_num, nan} end),
    def_fn(GlobalObj, <<"isFinite">>, 1, fun(_, Args) ->
        N = sunbeam_js:to_number(arg(Args, 0)),
        is_integer(N) orelse is_float(N)
    end),
    def_fn(GlobalObj, <<"encodeURIComponent">>, 1, fun(_, Args) ->
        encode_uri_bin(sunbeam_js:to_string(arg(Args, 0)), component)
    end),
    def_fn(GlobalObj, <<"decodeURIComponent">>, 1, fun(_, Args) ->
        decode_uri_bin(sunbeam_js:to_string(arg(Args, 0)))
    end),
    def_fn(GlobalObj, <<"encodeURI">>, 1, fun(_, Args) ->
        encode_uri_bin(sunbeam_js:to_string(arg(Args, 0)), full)
    end),
    def_fn(GlobalObj, <<"decodeURI">>, 1, fun(_, Args) ->
        decode_uri_bin(sunbeam_js:to_string(arg(Args, 0)))
    end),
    def_fn(GlobalObj, <<"btoa">>, 1, fun(_, Args) ->
        base64:encode(sunbeam_js:to_string(arg(Args, 0)))
    end),
    def_fn(GlobalObj, <<"atob">>, 1, fun(_, Args) ->
        try base64:decode(sunbeam_js:to_string(arg(Args, 0)))
        catch _:_ -> sunbeam_rt:throw_js(new_error(<<"DOMException">>, <<"The string to be decoded is not correctly encoded.">>))
        end
    end),
    def_fn(GlobalObj, <<"structuredClone">>, 1, fun(_, Args) ->
        deep_clone(arg(Args, 0), #{})
    end),
    def_fn(GlobalObj, <<"queueMicrotask">>, 1, fun(_, Args) ->
        Cb = arg(Args, 0),
        sunbeam_event_loop:queue_microtask(fun() -> sunbeam_rt:call(Cb, undefined, []) end),
        undefined
    end),

    %% Timers
    def_fn(GlobalObj, <<"setTimeout">>, 2, fun(_, Args) ->
        Cb = arg(Args, 0),
        Ms = max(0, trunc(sunbeam_js:to_number_raw(arg(Args, 1, 0)))),
        Extra = case Args of [_, _ | R] -> R; _ -> [] end,
        sunbeam_event_loop:set_timeout(fun() -> sunbeam_rt:call(Cb, undefined, Extra) end, Ms)
    end),
    def_fn(GlobalObj, <<"clearTimeout">>, 1, fun(_, Args) ->
        sunbeam_event_loop:clear_timer(arg(Args, 0)),
        undefined
    end),
    def_fn(GlobalObj, <<"setInterval">>, 2, fun(_, Args) ->
        Cb = arg(Args, 0),
        Ms = max(1, trunc(sunbeam_js:to_number_raw(arg(Args, 1, 0)))),
        Extra = case Args of [_, _ | R] -> R; _ -> [] end,
        sunbeam_event_loop:set_interval(fun() -> sunbeam_rt:call(Cb, undefined, Extra) end, Ms)
    end),
    def_fn(GlobalObj, <<"clearInterval">>, 1, fun(_, Args) ->
        sunbeam_event_loop:clear_timer(arg(Args, 0)),
        undefined
    end),
    def_fn(GlobalObj, <<"setImmediate">>, 1, fun(_, Args) ->
        Cb = arg(Args, 0),
        Extra = case Args of [_ | R] -> R; _ -> [] end,
        sunbeam_event_loop:set_immediate(fun() -> sunbeam_rt:call(Cb, undefined, Extra) end)
    end),
    def_fn(GlobalObj, <<"clearImmediate">>, 1, fun(_, Args) ->
        sunbeam_event_loop:clear_timer(arg(Args, 0)),
        undefined
    end),

    %% Baseline console (node-stdlib may enhance it)
    Console = sunbeam_js:new_object(),
    LogFun = fun(Device) ->
        fun(_, Args) ->
            Line = iolist_to_binary(lists:join(<<" ">>, [format_console_arg(A) || A <- Args])),
            io:put_chars(Device, [Line, <<"\n">>]),
            undefined
        end
    end,
    def_fn(Console, <<"log">>, 0, LogFun(standard_io)),
    def_fn(Console, <<"info">>, 0, LogFun(standard_io)),
    def_fn(Console, <<"debug">>, 0, LogFun(standard_io)),
    def_fn(Console, <<"dir">>, 1, LogFun(standard_io)),
    def_fn(Console, <<"warn">>, 0, LogFun(standard_error)),
    def_fn(Console, <<"error">>, 0, LogFun(standard_error)),
    def_fn(Console, <<"trace">>, 0, LogFun(standard_error)),
    def_fn(Console, <<"assert">>, 1, fun(_, Args) ->
        case sunbeam_js:to_bool(arg(Args, 0)) of
            true -> undefined;
            false ->
                Rest = case Args of [_ | T] -> T; _ -> [] end,
                Msg = iolist_to_binary(lists:join(<<" ">>, [<<"Assertion failed:">> | [format_console_arg(A) || A <- Rest]])),
                io:put_chars(standard_error, [Msg, <<"\n">>]),
                undefined
        end
    end),
    def_prop(GlobalObj, <<"console">>, Console),
    ok.

format_console_arg(S) when is_binary(S) -> S;
format_console_arg({ts_arr, _} = A) ->
    Parts = [format_console_arg(E) || E <- sunbeam_js:array_to_list(A)],
    iolist_to_binary([<<"[ ">>, lists:join(<<", ">>, Parts), <<" ]">>]);
format_console_arg({ts_obj, _} = O) ->
    try json_stringify(O, undefined, undefined)
    catch _:_ -> <<"[Object]">>
    end;
format_console_arg({ts_err, _} = E) ->
    sunbeam_rt:format_exception(E);
format_console_arg(V) ->
    sunbeam_js:to_string(V).

js_parse_int(Val, RadixArg) ->
    S0 = string:trim(sunbeam_js:to_string(Val), leading),
    {Sign, S1} = case S0 of
        <<"-", R/binary>> -> {-1, R};
        <<"+", R/binary>> -> {1, R};
        _ -> {1, S0}
    end,
    R0 = case RadixArg of
        undefined -> 0;
        _ -> sunbeam_js:to_int32(RadixArg)
    end,
    {Radix, S2} = case {R0, S1} of
        {0, <<"0x", Hex/binary>>} -> {16, Hex};
        {0, <<"0X", Hex/binary>>} -> {16, Hex};
        {16, <<"0x", Hex/binary>>} -> {16, Hex};
        {16, <<"0X", Hex/binary>>} -> {16, Hex};
        {0, _} -> {10, S1};
        _ -> {R0, S1}
    end,
    if Radix < 2 orelse Radix > 36 -> {ts_num, nan};
       true ->
           case take_radix_digits(S2, Radix, []) of
               <<>> -> {ts_num, nan};
               Digits -> Sign * binary_to_integer(Digits, Radix)
           end
    end.

take_radix_digits(<<C, Rest/binary>>, Radix, Acc) ->
    D = digit_val(C),
    case D >= 0 andalso D < Radix of
        true -> take_radix_digits(Rest, Radix, [C | Acc]);
        false -> list_to_binary(lists:reverse(Acc))
    end;
take_radix_digits(<<>>, _, Acc) ->
    list_to_binary(lists:reverse(Acc)).

digit_val(C) when C >= $0, C =< $9 -> C - $0;
digit_val(C) when C >= $a, C =< $z -> 10 + (C - $a);
digit_val(C) when C >= $A, C =< $Z -> 10 + (C - $A);
digit_val(_) -> -1.

js_parse_float(Val) ->
    S = string:trim(sunbeam_js:to_string(Val), leading),
    case S of
        <<"Infinity", _/binary>> -> {ts_num, inf};
        <<"+Infinity", _/binary>> -> {ts_num, inf};
        <<"-Infinity", _/binary>> -> {ts_num, neg_inf};
        _ ->
            case re:run(S, <<"^[+-]?(?:\\d+\\.?\\d*|\\.\\d+)(?:[eE][+-]?\\d+)?">>, [{capture, first, binary}]) of
                {match, [Match]} -> sunbeam_js:parse_number_str(Match);
                nomatch -> {ts_num, nan}
            end
    end.

encode_uri_bin(Bin, Mode) ->
    << <<(encode_uri_byte(B, Mode))/binary>> || <<B:8>> <= Bin >>.

encode_uri_byte(B, Mode) ->
    Unreserved = (B >= $A andalso B =< $Z) orelse (B >= $a andalso B =< $z) orelse
                 (B >= $0 andalso B =< $9) orelse
                 lists:member(B, "$-_.!*'()"),
    FullSafe = (Mode =:= full) andalso lists:member(B, ";,/?:@&=+$#"),
    case Unreserved orelse FullSafe of
        true -> <<B>>;
        false -> iolist_to_binary(io_lib:format("%~2.16.0B", [B]))
    end.

decode_uri_bin(Bin) ->
    decode_uri_loop(Bin, []).

decode_uri_loop(<<>>, Acc) -> iolist_to_binary(lists:reverse(Acc));
decode_uri_loop(<<"%", H1, H2, Rest/binary>>, Acc) ->
    D1 = digit_val(H1),
    D2 = digit_val(H2),
    if D1 >= 0, D1 < 16, D2 >= 0, D2 < 16 ->
        Byte = (D1 bsl 4) bor D2,
        decode_uri_loop(Rest, [<<Byte>> | Acc]);
       true ->
        sunbeam_rt:throw_js(new_error(<<"URIError">>, <<"URI malformed">>))
    end;
decode_uri_loop(<<"%", _/binary>>, _) ->
    sunbeam_rt:throw_js(new_error(<<"URIError">>, <<"URI malformed">>));
decode_uri_loop(<<C, Rest/binary>>, Acc) ->
    decode_uri_loop(Rest, [<<C>> | Acc]).

deep_clone(Val, Seen) ->
    case Val of
        {ts_arr, Ref} ->
            case maps:find(Ref, Seen) of
                {ok, Cloned} -> Cloned;
                error ->
                    Copy = sunbeam_js:new_array(),
                    Seen1 = Seen#{Ref => Copy},
                    lists:foreach(fun(E) -> sunbeam_js:array_push(Copy, deep_clone(E, Seen1)) end, sunbeam_js:array_to_list(Val)),
                    Copy
            end;
        {ts_obj, Ref} ->
            case maps:find(Ref, Seen) of
                {ok, Cloned} -> Cloned;
                error ->
                    Copy = sunbeam_js:new_object(),
                    Seen1 = Seen#{Ref => Copy},
                    lists:foreach(
                        fun(K) -> sunbeam_js:set_prop(Copy, K, deep_clone(sunbeam_js:get_prop(Val, K), Seen1)) end,
                        sunbeam_js:own_enumerable_keys(Val)
                    ),
                    Copy
            end;
        {ts_map, Ref} ->
            #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
            Copy = new_map(false),
            Seen1 = Seen#{Ref => Copy},
            lists:foreach(
                fun(NK) ->
                    {K, V} = maps:get(NK, Items),
                    map_set(Copy, deep_clone(K, Seen1), deep_clone(V, Seen1))
                end,
                Order
            ),
            Copy;
        {ts_set, Ref} ->
            #{items := Items, order := Order} = sunbeam_js:get_heap(Ref),
            Copy = new_set(false),
            Seen1 = Seen#{Ref => Copy},
            lists:foreach(fun(NK) -> set_add(Copy, deep_clone(maps:get(NK, Items), Seen1)) end, Order),
            Copy;
        {ts_date, Ref} ->
            make_date(maps:get(ms, sunbeam_js:get_heap(Ref)));
        {ts_regexp, Ref} ->
            #{pattern := Pat, flags := Flags} = sunbeam_js:get_heap(Ref),
            make_regexp(Pat, Flags);
        {ts_buf, Ref} ->
            Entry = sunbeam_js:get_heap(Ref),
            Kind = maps:get(kind, Entry, array_buffer),
            buf_new(binary:copy(buf_bytes(Val)), Kind);
        {ts_typed_arr, Ref} ->
            #{kind := Kind} = sunbeam_js:get_heap(Ref),
            typed_array_new(Kind, binary:copy(buf_bytes(Val)));
        _ ->
            Val
    end.

%%====================================================================
%% %TypedArray% Helpers & Intl Global
%%====================================================================

ta_index_of(_This, _Target, I, Len) when I >= Len -> -1;
ta_index_of(This, Target, I, Len) ->
    case sunbeam_js:strict_eq(typed_array_get(This, I), Target) of
        true -> I;
        false -> ta_index_of(This, Target, I + 1, Len)
    end.

ta_last_index_of(_This, _Target, I) when I < 0 -> -1;
ta_last_index_of(This, Target, I) ->
    case sunbeam_js:strict_eq(typed_array_get(This, I), Target) of
        true -> I;
        false -> ta_last_index_of(This, Target, I - 1)
    end.

ta_includes(_This, _Target, I, Len) when I >= Len -> false;
ta_includes(This, Target, I, Len) ->
    V = typed_array_get(This, I),
    Same = (V =:= {ts_num, nan} andalso Target =:= {ts_num, nan}) orelse sunbeam_js:strict_eq(V, Target),
    case Same of
        true -> true;
        false -> ta_includes(This, Target, I + 1, Len)
    end.

ta_find(_This, _Fn, _ThisArg, I, Len, value) when I >= Len -> undefined;
ta_find(_This, _Fn, _ThisArg, I, Len, index) when I >= Len -> -1;
ta_find(This, Fn, ThisArg, I, Len, Mode) ->
    V = typed_array_get(This, I),
    case sunbeam_js:to_bool(sunbeam_rt:call(Fn, ThisArg, [V, I, This])) of
        true -> case Mode of value -> V; index -> I end;
        false -> ta_find(This, Fn, ThisArg, I + 1, Len, Mode)
    end.

ta_every(_This, _Fn, _ThisArg, I, Len) when I >= Len -> true;
ta_every(This, Fn, ThisArg, I, Len) ->
    V = typed_array_get(This, I),
    case sunbeam_js:to_bool(sunbeam_rt:call(Fn, ThisArg, [V, I, This])) of
        true -> ta_every(This, Fn, ThisArg, I + 1, Len);
        false -> false
    end.

typed_array_name(uint8) -> <<"Uint8Array">>;
typed_array_name(int8) -> <<"Int8Array">>;
typed_array_name(uint8_clamped) -> <<"Uint8ClampedArray">>;
typed_array_name(uint16) -> <<"Uint16Array">>;
typed_array_name(int16) -> <<"Int16Array">>;
typed_array_name(uint32) -> <<"Uint32Array">>;
typed_array_name(int32) -> <<"Int32Array">>;
typed_array_name(float16) -> <<"Float16Array">>;
typed_array_name(float32) -> <<"Float32Array">>;
typed_array_name(float64) -> <<"Float64Array">>;
typed_array_name(bigint64) -> <<"BigInt64Array">>;
typed_array_name(biguint64) -> <<"BigUint64Array">>.

install_intl(GlobalObj) ->
    ObjProto = sunbeam_rt:get_state({proto, object}, null),
    TagSym = well_known_symbol(to_string_tag),
    Intl = sunbeam_js:new_object(),
    def_const(Intl, TagSym, <<"Intl">>),

    %% Intl.NumberFormat
    NFProto = sunbeam_js:new_object_with_proto(ObjProto),
    def_const(NFProto, TagSym, <<"Intl.NumberFormat">>),
    def_fn(NFProto, <<"format">>, 1, fun(This, Args) ->
        Opts = sunbeam_js:get_prop(This, <<"__opts">>),
        intl_format_number(arg(Args, 0, 0), Opts)
    end),
    def_fn(NFProto, <<"resolvedOptions">>, 0, fun(This, _) ->
        Locale = sunbeam_js:get_prop(This, <<"__locale">>),
        Opts = sunbeam_js:get_prop(This, <<"__opts">>),
        Out = sunbeam_js:new_object([{<<"locale">>, Locale}]),
        case sunbeam_js:is_object_like(Opts) of
            true ->
                lists:foreach(fun(K) ->
                    sunbeam_js:set_prop(Out, K, sunbeam_js:get_prop(Opts, K))
                end, sunbeam_js:own_enumerable_keys(Opts));
            false -> ok
        end,
        Out
    end),
    NFCtor = sunbeam_rt:make_native_ctor(fun(This, Args) ->
        Loc = intl_extract_locale(arg(Args, 0)),
        Opts = case arg(Args, 1) of
            O when is_tuple(O) -> O;
            _ -> sunbeam_js:new_object()
        end,
        Inst = case sunbeam_js:is_object_like(This) of
            true -> This;
            false -> sunbeam_js:new_object_with_proto(NFProto)
        end,
        sunbeam_js:set_prop(Inst, <<"__locale">>, Loc),
        sunbeam_js:set_prop(Inst, <<"__opts">>, Opts),
        Inst
    end, <<"NumberFormat">>, 0),
    def_const(NFCtor, <<"prototype">>, NFProto),
    def_prop(NFProto, <<"constructor">>, NFCtor),
    def_prop(Intl, <<"NumberFormat">>, NFCtor),

    %% Intl.DateTimeFormat
    DTFProto = sunbeam_js:new_object_with_proto(ObjProto),
    def_const(DTFProto, TagSym, <<"Intl.DateTimeFormat">>),
    def_fn(DTFProto, <<"format">>, 1, fun(This, Args) ->
        Opts = sunbeam_js:get_prop(This, <<"__opts">>),
        intl_format_date(arg(Args, 0), Opts)
    end),
    def_fn(DTFProto, <<"resolvedOptions">>, 0, fun(This, _) ->
        Locale = sunbeam_js:get_prop(This, <<"__locale">>),
        Opts = sunbeam_js:get_prop(This, <<"__opts">>),
        TZ = case sunbeam_js:is_object_like(Opts) of
            true ->
                case sunbeam_js:get_prop(Opts, <<"timeZone">>) of
                    B when is_binary(B), byte_size(B) > 0 -> B;
                    _ -> <<"UTC">>
                end;
            false -> <<"UTC">>
        end,
        sunbeam_js:new_object([
            {<<"locale">>, Locale},
            {<<"calendar">>, <<"gregory">>},
            {<<"numberingSystem">>, <<"latn">>},
            {<<"timeZone">>, TZ}
        ])
    end),
    DTFCtor = sunbeam_rt:make_native_ctor(fun(This, Args) ->
        Loc = intl_extract_locale(arg(Args, 0)),
        Opts = case arg(Args, 1) of
            O when is_tuple(O) -> O;
            _ -> sunbeam_js:new_object()
        end,
        Inst = case sunbeam_js:is_object_like(This) of
            true -> This;
            false -> sunbeam_js:new_object_with_proto(DTFProto)
        end,
        sunbeam_js:set_prop(Inst, <<"__locale">>, Loc),
        sunbeam_js:set_prop(Inst, <<"__opts">>, Opts),
        Inst
    end, <<"DateTimeFormat">>, 0),
    def_const(DTFCtor, <<"prototype">>, DTFProto),
    def_prop(DTFProto, <<"constructor">>, DTFCtor),
    def_prop(Intl, <<"DateTimeFormat">>, DTFCtor),

    %% Intl.Collator
    ColProto = sunbeam_js:new_object_with_proto(ObjProto),
    def_fn(ColProto, <<"compare">>, 2, fun(_, Args) ->
        A = sunbeam_js:to_string(arg(Args, 0, <<>>)),
        B = sunbeam_js:to_string(arg(Args, 1, <<>>)),
        if A < B -> -1; A > B -> 1; true -> 0 end
    end),
    def_fn(ColProto, <<"resolvedOptions">>, 0, fun(This, _) ->
        sunbeam_js:new_object([{<<"locale">>, sunbeam_js:get_prop(This, <<"__locale">>)}])
    end),
    ColCtor = sunbeam_rt:make_native_ctor(fun(This, Args) ->
        Inst = case sunbeam_js:is_object_like(This) of true -> This; false -> sunbeam_js:new_object_with_proto(ColProto) end,
        sunbeam_js:set_prop(Inst, <<"__locale">>, intl_extract_locale(arg(Args, 0))),
        Inst
    end, <<"Collator">>, 0),
    def_const(ColCtor, <<"prototype">>, ColProto),
    def_prop(ColProto, <<"constructor">>, ColCtor),
    def_prop(Intl, <<"Collator">>, ColCtor),

    %% Intl.PluralRules
    PRProto = sunbeam_js:new_object_with_proto(ObjProto),
    def_fn(PRProto, <<"select">>, 1, fun(_, Args) ->
        case sunbeam_js:to_number_raw(arg(Args, 0, 0)) of
            N when N == 1 -> <<"one">>;
            _ -> <<"other">>
        end
    end),
    PRCtor = sunbeam_rt:make_native_ctor(fun(This, _) ->
        case sunbeam_js:is_object_like(This) of true -> This; false -> sunbeam_js:new_object_with_proto(PRProto) end
    end, <<"PluralRules">>, 0),
    def_const(PRCtor, <<"prototype">>, PRProto),
    def_prop(PRProto, <<"constructor">>, PRCtor),
    def_prop(Intl, <<"PluralRules">>, PRCtor),

    %% Intl.ListFormat
    LFProto = sunbeam_js:new_object_with_proto(ObjProto),
    def_fn(LFProto, <<"format">>, 1, fun(_, Args) ->
        Items = [sunbeam_js:to_string(X) || X <- collect_iterable(arg(Args, 0))],
        iolist_to_binary(lists:join(<<", ">>, Items))
    end),
    LFCtor = sunbeam_rt:make_native_ctor(fun(This, _) ->
        case sunbeam_js:is_object_like(This) of true -> This; false -> sunbeam_js:new_object_with_proto(LFProto) end
    end, <<"ListFormat">>, 0),
    def_const(LFCtor, <<"prototype">>, LFProto),
    def_prop(LFProto, <<"constructor">>, LFCtor),
    def_prop(Intl, <<"ListFormat">>, LFCtor),

    %% Intl.RelativeTimeFormat
    RTFProto = sunbeam_js:new_object_with_proto(ObjProto),
    def_fn(RTFProto, <<"format">>, 2, fun(_, Args) ->
        Val = sunbeam_js:to_string(arg(Args, 0, 0)),
        Unit = sunbeam_js:to_string(arg(Args, 1, <<>>)),
        <<Val/binary, " ", Unit/binary>>
    end),
    RTFCtor = sunbeam_rt:make_native_ctor(fun(This, _) ->
        case sunbeam_js:is_object_like(This) of true -> This; false -> sunbeam_js:new_object_with_proto(RTFProto) end
    end, <<"RelativeTimeFormat">>, 0),
    def_const(RTFCtor, <<"prototype">>, RTFProto),
    def_prop(RTFProto, <<"constructor">>, RTFCtor),
    def_prop(Intl, <<"RelativeTimeFormat">>, RTFCtor),

    def_prop(GlobalObj, <<"Intl">>, Intl),
    ok.

intl_extract_locale(undefined) -> <<"en-US">>;
intl_extract_locale({ts_arr, _} = Arr) ->
    case sunbeam_js:array_to_list(Arr) of
        [H | _] -> sunbeam_js:to_string(H);
        [] -> <<"en-US">>
    end;
intl_extract_locale(Val) ->
    sunbeam_js:to_string(Val).

intl_opt(Opts, Key, Default) ->
    case sunbeam_js:is_object_like(Opts) of
        true ->
            case sunbeam_js:get_prop(Opts, Key) of
                undefined -> Default;
                V -> V
            end;
        false -> Default
    end.

intl_format_number(RawVal, Opts) ->
    Num = sunbeam_js:to_number(RawVal),
    case Num of
        {ts_num, nan} -> <<"NaN">>;
        {ts_num, inf} -> <<"∞"/utf8>>;
        {ts_num, neg_inf} -> <<"-∞"/utf8>>;
        {ts_num, neg_zero} -> intl_format_finite(0.0, true, Opts);
        N when is_integer(N) -> intl_format_finite(float(N), N < 0, Opts);
        N when is_float(N) -> intl_format_finite(N, N < 0.0 orelse (N == 0.0 andalso <<N:64/float>> =:= <<-0.0:64/float>>), Opts);
        _ -> <<"NaN">>
    end.

intl_format_finite(N, Neg, Opts) ->
    Style = sunbeam_js:to_string(intl_opt(Opts, <<"style">>, <<"decimal">>)),
    Notation = sunbeam_js:to_string(intl_opt(Opts, <<"notation">>, <<"standard">>)),
    UseGrouping = intl_opt(Opts, <<"useGrouping">>, true) =/= false,
    Abs0 = abs(N),
    Abs1 = case Style of <<"percent">> -> Abs0 * 100.0; _ -> Abs0 end,
    {Abs2, Suffix} = case Notation of
        <<"compact">> ->
            if
                Abs1 >= 1.0e12 -> {Abs1 / 1.0e12, <<"T">>};
                Abs1 >= 1.0e9  -> {Abs1 / 1.0e9, <<"B">>};
                Abs1 >= 1.0e6  -> {Abs1 / 1.0e6, <<"M">>};
                Abs1 >= 1.0e3  -> {Abs1 / 1.0e3, <<"K">>};
                true -> {Abs1, <<>>}
            end;
        _ -> {Abs1, <<>>}
    end,
    DefMin = case {Style, Notation} of
        {<<"currency">>, Not} when Not =/= <<"compact">> -> 2;
        _ -> 0
    end,
    DefMax = case {Style, Notation} of
        {<<"currency">>, <<"compact">>} -> 1;
        {<<"currency">>, _} -> 2;
        {<<"percent">>, _} -> 0;
        {_, <<"compact">>} -> 1;
        _ -> 3
    end,
    MinFrac = case intl_opt(Opts, <<"minimumFractionDigits">>, undefined) of
        undefined -> DefMin;
        V1 -> max(0, min(20, trunc(sunbeam_js:to_number_raw(V1))))
    end,
    MaxFrac = case intl_opt(Opts, <<"maximumFractionDigits">>, undefined) of
        undefined -> max(MinFrac, DefMax);
        V2 -> max(MinFrac, min(20, trunc(sunbeam_js:to_number_raw(V2))))
    end,
    Body = intl_format_decimal(Abs2, MinFrac, MaxFrac, UseGrouping andalso Suffix =:= <<>>),
    Sign = case Neg of true -> <<"-">>; false -> <<>> end,
    WithSuffix = <<Body/binary, Suffix/binary>>,
    case Style of
        <<"currency">> ->
            Code = string:uppercase(sunbeam_js:to_string(intl_opt(Opts, <<"currency">>, <<"USD">>))),
            Sym = intl_currency_symbol(Code),
            <<Sign/binary, Sym/binary, WithSuffix/binary>>;
        <<"percent">> ->
            <<Sign/binary, WithSuffix/binary, "%">>;
        _ ->
            <<Sign/binary, WithSuffix/binary>>
    end.

intl_currency_symbol(<<"USD">>) -> <<"$">>;
intl_currency_symbol(<<"EUR">>) -> <<"€"/utf8>>;
intl_currency_symbol(<<"GBP">>) -> <<"£"/utf8>>;
intl_currency_symbol(<<"JPY">>) -> <<"¥"/utf8>>;
intl_currency_symbol(<<"CNY">>) -> <<"¥"/utf8>>;
intl_currency_symbol(<<"CAD">>) -> <<"CA$">>;
intl_currency_symbol(<<"AUD">>) -> <<"A$">>;
intl_currency_symbol(<<"INR">>) -> <<"₹"/utf8>>;
intl_currency_symbol(<<"KRW">>) -> <<"₩"/utf8>>;
intl_currency_symbol(Code) -> <<Code/binary, " ">>.

intl_format_decimal(Val, MinFrac, MaxFrac, UseGrouping) ->
    Factor = math:pow(10, MaxFrac),
    Rounded = float(round(Val * Factor)) / Factor,
    RawStr = case MaxFrac of
        0 -> integer_to_list(round(Rounded));
        _ -> float_to_list(Rounded, [{decimals, MaxFrac}])
    end,
    {IntStr, FracStr} = case string:split(RawStr, ".") of
        [I, F] -> {I, trim_frac(F, MinFrac)};
        [I] -> {I, lists:duplicate(MinFrac, $0)}
    end,
    Grouped = case UseGrouping of
        true -> add_thousands_sep(IntStr);
        false -> IntStr
    end,
    case FracStr of
        "" -> list_to_binary(Grouped);
        _ -> list_to_binary(Grouped ++ "." ++ FracStr)
    end.

trim_frac(FracStr, MinFrac) ->
    Rev = lists:reverse(FracStr),
    TrimmedRev = drop_trailing_zeros(Rev, length(FracStr) - MinFrac),
    lists:reverse(TrimmedRev).

drop_trailing_zeros([$0 | Rest], CanDrop) when CanDrop > 0 ->
    drop_trailing_zeros(Rest, CanDrop - 1);
drop_trailing_zeros(List, _) ->
    List.

add_thousands_sep(IntStr) ->
    lists:reverse(insert_commas(lists:reverse(IntStr), 0)).

insert_commas([], _) -> [];
insert_commas([C | Rest], 3) -> [$,, C | insert_commas(Rest, 1)];
insert_commas([C | Rest], N) -> [C | insert_commas(Rest, N + 1)].

intl_format_date(RawVal, Opts) ->
    Ms = case RawVal of
        undefined -> erlang:system_time(millisecond);
        {ts_date, Ref} -> maps:get(ms, sunbeam_js:get_heap(Ref));
        N -> sunbeam_js:to_number(N)
    end,
    case is_number(Ms) of
        false -> <<"Invalid Date">>;
        true ->
            Secs = floor(Ms / 1000),
            {{Y, M, D}, _} = calendar:system_time_to_universal_time(Secs, second),
            MonthOpt = intl_opt(Opts, <<"month">>, undefined),
            DayOpt = intl_opt(Opts, <<"day">>, undefined),
            YearOpt = intl_opt(Opts, <<"year">>, undefined),
            MonthShort = element(M, {<<"Jan">>,<<"Feb">>,<<"Mar">>,<<"Apr">>,<<"May">>,<<"Jun">>,<<"Jul">>,<<"Aug">>,<<"Sep">>,<<"Oct">>,<<"Nov">>,<<"Dec">>}),
            MonthLong = element(M, {<<"January">>,<<"February">>,<<"March">>,<<"April">>,<<"May">>,<<"June">>,<<"July">>,<<"August">>,<<"September">>,<<"October">>,<<"November">>,<<"December">>}),
            MonthBin = case MonthOpt of
                <<"long">> -> MonthLong;
                <<"short">> -> MonthShort;
                <<"2-digit">> -> iolist_to_binary(io_lib:format("~2..0B", [M]));
                <<"numeric">> -> integer_to_binary(M);
                _ -> <<>>
            end,
            DayBin = case DayOpt of
                <<"2-digit">> -> iolist_to_binary(io_lib:format("~2..0B", [D]));
                <<"numeric">> -> integer_to_binary(D);
                _ -> <<>>
            end,
            YearBin = case YearOpt of
                <<"2-digit">> -> iolist_to_binary(io_lib:format("~2..0B", [Y rem 100]));
                <<"numeric">> -> integer_to_binary(Y);
                _ -> <<>>
            end,
            case MonthOpt of
                MO when MO =:= <<"short">>; MO =:= <<"long">> ->
                    MD = case DayBin of <<>> -> MonthBin; _ -> <<MonthBin/binary, " ", DayBin/binary>> end,
                    case YearBin of <<>> -> MD; _ -> <<MD/binary, ", ", YearBin/binary>> end;
                _ when MonthBin =/= <<>> orelse DayBin =/= <<>> orelse YearBin =/= <<>> ->
                    Parts = [P || P <- [MonthBin, DayBin, YearBin], P =/= <<>>],
                    iolist_to_binary(lists:join(<<"/">>, Parts));
                _ ->
                    iolist_to_binary([integer_to_binary(M), <<"/">>, integer_to_binary(D), <<"/">>, integer_to_binary(Y)])
            end
    end.
