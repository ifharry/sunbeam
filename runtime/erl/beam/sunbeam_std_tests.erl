%%%-------------------------------------------------------------------
%%% @doc Comprehensive EUnit test suite for the first-class TypeScript
%%% BEAM/OTP standard library (`runtime/erl/beam/`).
%%%-------------------------------------------------------------------
-module(sunbeam_std_tests).
-include_lib("eunit/include/eunit.hrl").

%%====================================================================
%% Test Helpers
%%====================================================================

setup() ->
    sunbeam_rt:reset(),
    sunbeam_std_helpers:reset_tables(),
    ok.

js_call(Obj, Prop, Args) ->
    Fn = sunbeam_js:get_prop(Obj, Prop),
    sunbeam_rt:call(Fn, Obj, Args).

make_fn(Arity, Fun) ->
    sunbeam_rt:make_native_fn(Fun, <<"test_fn">>, Arity).

wait_until(Pred, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_until_loop(Pred, Deadline).

wait_until_loop(Pred, Deadline) ->
    case Pred() of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true -> error(wait_until_timeout);
                false ->
                    timer:sleep(10),
                    wait_until_loop(Pred, Deadline)
            end
    end.

%% Build a real JS class `Counter` implementing GenServer<State, Call, Cast>
make_counter_class() ->
    CtorFn = make_fn(0, fun(This, _Args) -> This end),
    Cls = sunbeam_js:create_class(<<"Counter">>, CtorFn, undefined),
    sunbeam_js:define_method(Cls, <<"init">>, make_fn(1, fun(_This, Args) ->
        InitVal = case sunbeam_rt:arg_at(Args, 0) of
            undefined -> 0;
            N -> N
        end,
        sunbeam_js:new_object([{<<"ok">>, InitVal}])
    end), false),
    sunbeam_js:define_method(Cls, <<"handleCall">>, make_fn(3, fun(_This, Args) ->
        Msg = sunbeam_rt:arg_at(Args, 0),
        From = sunbeam_rt:arg_at(Args, 1),
        State = sunbeam_rt:arg_at(Args, 2),
        Type = sunbeam_js:get_prop(Msg, <<"type">>),
        case Type of
            <<"inc">> ->
                By = case sunbeam_js:get_prop(Msg, <<"by">>) of
                    undefined -> 1;
                    N -> N
                end,
                NewState = State + By,
                %% Object form { reply, state }
                sunbeam_js:new_object([{<<"reply">>, NewState}, {<<"state">>, NewState}]);
            <<"get">> ->
                %% 2-element array form [reply, state]
                sunbeam_js:new_array([State, State]);
            <<"async_get">> ->
                %% Async reply using GenServer.reply(from, val) + { noreply: state }
                GS = sunbeam_js:get_prop(sunbeam_rt:import_sunbeam(<<"sunbeam/gen_server">>), <<"GenServer">>),
                spawn(fun() ->
                    timer:sleep(15),
                    js_call(GS, <<"reply">>, [From, State * 2])
                end),
                sunbeam_js:new_object([{<<"noreply">>, State}]);
            <<"crash">> ->
                sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"Error">>, <<"intentional crash">>));
            <<"stop_now">> ->
                sunbeam_js:new_object([
                    {<<"stop">>, <<"normal">>},
                    {<<"reply">>, <<"bye">>},
                    {<<"state">>, State}
                ])
        end
    end), false),
    sunbeam_js:define_method(Cls, <<"handleCast">>, make_fn(2, fun(_This, Args) ->
        Msg = sunbeam_rt:arg_at(Args, 0),
        State = sunbeam_rt:arg_at(Args, 1),
        case sunbeam_js:get_prop(Msg, <<"type">>) of
            <<"add">> ->
                %% Bare new state return!
                State + sunbeam_js:get_prop(Msg, <<"by">>);
            <<"reset">> ->
                sunbeam_js:new_object([{<<"noreply">>, 0}])
        end
    end), false),
    sunbeam_js:define_method(Cls, <<"handleInfo">>, make_fn(2, fun(_This, Args) ->
        Msg = sunbeam_rt:arg_at(Args, 0),
        State = sunbeam_rt:arg_at(Args, 1),
        case sunbeam_js:get_prop(Msg, <<"bump">>) of
            N when is_number(N) -> State + N;
            _ -> State
        end
    end), false),
    Cls.

%%====================================================================
%% 1. Registry Barrel & All Subpaths
%%====================================================================

registry_barrel_and_subpaths_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    ExpectedExports = [
        <<"GenServer">>, <<"Supervisor">>, <<"DynamicSupervisor">>,
        <<"Agent">>, <<"Task">>, <<"ETS">>, <<"Registry">>,
        <<"Process">>, <<"Cluster">>, <<"HotReload">>, <<"Application">>
    ],
    lists:foreach(
        fun(Key) ->
            ?assert(sunbeam_js:is_object_like(sunbeam_js:get_prop(Barrel, Key)))
        end,
        ExpectedExports
    ),
    ?assertEqual(Barrel, sunbeam_js:get_prop(Barrel, <<"default">>)),

    Subpaths = [
        {<<"sunbeam/gen_server">>, <<"GenServer">>},
        {<<"sunbeam/supervisor">>, <<"Supervisor">>},
        {<<"sunbeam/agent">>, <<"Agent">>},
        {<<"sunbeam/task">>, <<"Task">>},
        {<<"sunbeam/ets">>, <<"ETS">>},
        {<<"sunbeam/registry">>, <<"Registry">>},
        {<<"sunbeam/process">>, <<"Process">>},
        {<<"sunbeam/cluster">>, <<"Cluster">>},
        {<<"sunbeam/hot_reload">>, <<"HotReload">>}
    ],
    lists:foreach(
        fun({Spec, MainExport}) ->
            Mod = sunbeam_rt:import_sunbeam(Spec),
            Val = sunbeam_js:get_prop(Mod, MainExport),
            ?assert(sunbeam_js:is_object_like(Val)),
            ?assertEqual(Val, sunbeam_js:get_prop(Mod, <<"default">>))
        end,
        Subpaths
    ),
    %% Supervisor subpath also exports DynamicSupervisor
    SupMod = sunbeam_rt:import_sunbeam(<<"sunbeam/supervisor">>),
    ?assert(sunbeam_js:is_object_like(sunbeam_js:get_prop(SupMod, <<"DynamicSupervisor">>))),

    %% Unknown subpath throws clean JS Error
    ?assertThrow({ts_throw, _}, sunbeam_rt:import_sunbeam(<<"sunbeam/does_not_exist">>)).

%%====================================================================
%% 2. GenServer: Class, Plain Object, Factory, Global, Wire Marshaling
%%====================================================================

gen_server_class_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    GS = sunbeam_js:get_prop(Barrel, <<"GenServer">>),
    Proc = sunbeam_js:get_prop(Barrel, <<"Process">>),
    CounterCls = make_counter_class(),

    Opts = sunbeam_js:new_object([{<<"name">>, <<"cls_counter_test">>}]),
    Ref = js_call(GS, <<"startLink">>, [CounterCls, 10, Opts]),
    Pid = sunbeam_js:get_prop(Ref, <<"pid">>),
    ?assert(is_pid(Pid)),
    ?assertEqual(<<"cls_counter_test">>, sunbeam_js:get_prop(Ref, <<"name">>)),
    ?assertEqual(true, js_call(Ref, <<"alive">>, [])),

    %% { reply, state }
    ?assertEqual(15, js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"inc">>}, {<<"by">>, 5}])])),
    %% [reply, state] via string name target
    ?assertEqual(15, js_call(GS, <<"call">>, [<<"cls_counter_test">>, sunbeam_js:new_object([{<<"type">>, <<"get">>}])])),
    %% handleCast bare new state
    js_call(Ref, <<"cast">>, [sunbeam_js:new_object([{<<"type">>, <<"add">>}, {<<"by">>, 20}])]),
    ?assertEqual(35, js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"get">>}])])),
    %% handleInfo via Process.send
    js_call(Proc, <<"send">>, [Ref, sunbeam_js:new_object([{<<"bump">>, 7}])]),
    ?assertEqual(42, js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"get">>}])])),
    %% Async noreply + GenServer.reply
    ?assertEqual(84, js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"async_get">>}])])),
    %% whereis returns live GenServerRef
    Found = js_call(GS, <<"whereis">>, [<<"cls_counter_test">>]),
    ?assertEqual(Pid, sunbeam_js:get_prop(Found, <<"pid">>)),
    %% Disterl wire envelope round-trip directly through gen_server:call
    {sunbeam_wire, WireReply} = gen_server:call(Pid, {sunbeam_wire, #{<<"type">> => <<"inc">>, <<"by">> => 3}}),
    ?assertEqual(45, WireReply),
    %% { stop: "normal", reply, state }
    ?assertEqual(<<"bye">>, js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"stop_now">>}])])),
    wait_until(fun() -> not erlang:is_process_alive(Pid) end, 1000),
    ?assertEqual(false, js_call(Ref, <<"alive">>, [])),
    ?assertEqual(null, js_call(GS, <<"whereis">>, [<<"cls_counter_test">>])).

gen_server_object_factory_and_global_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    GS = sunbeam_js:get_prop(Barrel, <<"GenServer">>),
    Cluster = sunbeam_js:get_prop(Barrel, <<"Cluster">>),

    %% Plain object literal handler (bare init state)
    PlainHandler = sunbeam_js:new_object([
        {<<"init">>, make_fn(1, fun(_, Args) -> sunbeam_rt:arg_at(Args, 0) end)},
        {<<"handleCall">>, make_fn(3, fun(_, Args) ->
            Msg = sunbeam_rt:arg_at(Args, 0),
            State = sunbeam_rt:arg_at(Args, 2),
            Next = <<State/binary, ":", Msg/binary>>,
            sunbeam_js:new_array([Next, Next])
        end)}
    ]),
    GlobalOpts = sunbeam_js:new_object([{<<"global">>, <<"global_echo_srv">>}]),
    GRef = js_call(GS, <<"startLink">>, [PlainHandler, <<"hi">>, GlobalOpts]),
    ?assertEqual(<<"hi:world">>, js_call(Cluster, <<"callGlobal">>, [<<"global_echo_srv">>, <<"world">>])),
    FoundGlobal = js_call(GS, <<"whereis">>, [sunbeam_js:new_object([{<<"global">>, <<"global_echo_srv">>}])]),
    ?assertEqual(sunbeam_js:get_prop(GRef, <<"pid">>), sunbeam_js:get_prop(FoundGlobal, <<"pid">>)),
    js_call(GRef, <<"stop">>, []),

    %% Factory function handler
    Factory = make_fn(0, fun(_, _) ->
        sunbeam_js:new_object([
            {<<"init">>, make_fn(1, fun(_, _) -> 99 end)},
            {<<"handleCall">>, make_fn(3, fun(_, Args) ->
                S = sunbeam_rt:arg_at(Args, 2),
                sunbeam_js:new_object([{<<"reply">>, S}, {<<"state">>, S + 1}])
            end)}
        ])
    end),
    FRef = js_call(GS, <<"start">>, [Factory]),
    ?assertEqual(99, js_call(FRef, <<"call">>, [<<"ping">>])),
    ?assertEqual(100, js_call(FRef, <<"call">>, [<<"ping">>])),
    js_call(FRef, <<"stop">>, []),

    %% { ignore: true } returns null; { stop: "bad" } throws JS Error
    IgnoreHandler = sunbeam_js:new_object([
        {<<"init">>, make_fn(1, fun(_, _) -> sunbeam_js:new_object([{<<"ignore">>, true}]) end)}
    ]),
    ?assertEqual(null, js_call(GS, <<"start">>, [IgnoreHandler])),
    FailHandler = sunbeam_js:new_object([
        {<<"init">>, make_fn(1, fun(_, _) -> sunbeam_js:new_object([{<<"stop">>, <<"bad_config">>}]) end)}
    ]),
    ?assertThrow({ts_throw, _}, js_call(GS, <<"start">>, [FailHandler])).

%%====================================================================
%% 3. Supervisor (Crash & Auto-Restart) & DynamicSupervisor
%%====================================================================

supervisor_crash_and_restart_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    GS = sunbeam_js:get_prop(Barrel, <<"GenServer">>),
    Sup = sunbeam_js:get_prop(Barrel, <<"Supervisor">>),
    Proc = sunbeam_js:get_prop(Barrel, <<"Process">>),
    CounterCls = make_counter_class(),

    Spec1 = js_call(GS, <<"childSpec">>, [
        CounterCls, 100, sunbeam_js:new_object([{<<"name">>, <<"sup_counter_1">>}, {<<"id">>, <<"counter_1">>}])
    ]),
    Spec2 = js_call(GS, <<"childSpec">>, [
        CounterCls, 500, sunbeam_js:new_object([{<<"name">>, <<"sup_counter_2">>}, {<<"id">>, <<"counter_2">>}])
    ]),
    SupRef = js_call(Sup, <<"startLink">>, [sunbeam_js:new_object([
        {<<"name">>, <<"test_root_sup">>},
        {<<"strategy">>, <<"one_for_one">>},
        {<<"maxRestarts">>, 5},
        {<<"maxSeconds">>, 10},
        {<<"children">>, sunbeam_js:new_array([Spec1, Spec2])}
    ])]),

    ?assertEqual(true, js_call(SupRef, <<"alive">>, [])),
    Counts = js_call(SupRef, <<"countChildren">>, []),
    ?assertEqual(2, sunbeam_js:get_prop(Counts, <<"specs">>)),
    ?assertEqual(2, sunbeam_js:get_prop(Counts, <<"active">>)),
    ?assertEqual(2, sunbeam_js:get_prop(Counts, <<"workers">>)),
    ?assertEqual(0, sunbeam_js:get_prop(Counts, <<"supervisors">>)),

    Children = sunbeam_js:array_to_list(js_call(SupRef, <<"whichChildren">>, [])),
    ?assertEqual(2, length(Children)),

    Pid1Before = sunbeam_js:get_prop(js_call(GS, <<"whereis">>, [<<"sup_counter_1">>]), <<"pid">>),
    Pid2Before = sunbeam_js:get_prop(js_call(GS, <<"whereis">>, [<<"sup_counter_2">>]), <<"pid">>),

    %% Mutate child 1 state
    ?assertEqual(105, js_call(GS, <<"call">>, [<<"sup_counter_1">>, sunbeam_js:new_object([{<<"type">>, <<"inc">>}, {<<"by">>, 5}])])),

    %% Crash child 1 intentionally!
    js_call(Proc, <<"exit">>, [Pid1Before, <<"boom">>]),

    %% Wait for OTP Supervisor to automatically restart child 1 with a brand-new PID
    wait_until(fun() ->
        case whereis(sup_counter_1) of
            NewPid when is_pid(NewPid), NewPid =/= Pid1Before -> true;
            _ -> false
        end
    end, 2000),

    Pid1After = whereis(sup_counter_1),
    Pid2After = whereis(sup_counter_2),
    ?assertNotEqual(Pid1Before, Pid1After),
    %% one_for_one: child 2 stayed completely untouched!
    ?assertEqual(Pid2Before, Pid2After),
    %% Freshly restarted child 1 responds with fresh initial state 100!
    ?assertEqual(100, js_call(GS, <<"call">>, [<<"sup_counter_1">>, sunbeam_js:new_object([{<<"type">>, <<"get">>}])])),

    %% terminateChild / restartChild / deleteChild
    js_call(SupRef, <<"terminateChild">>, [<<"counter_2">>]),
    ?assertEqual(null, js_call(GS, <<"whereis">>, [<<"sup_counter_2">>])),
    RestartedPid2 = js_call(SupRef, <<"restartChild">>, [<<"counter_2">>]),
    ?assert(is_pid(RestartedPid2)),
    ?assertEqual(500, js_call(GS, <<"call">>, [<<"sup_counter_2">>, sunbeam_js:new_object([{<<"type">>, <<"get">>}])])),

    js_call(SupRef, <<"stop">>, []),
    ?assertEqual(false, js_call(SupRef, <<"alive">>, [])).

dynamic_supervisor_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    GS = sunbeam_js:get_prop(Barrel, <<"GenServer">>),
    DynSup = sunbeam_js:get_prop(Barrel, <<"DynamicSupervisor">>),
    CounterCls = make_counter_class(),

    DSRef = js_call(DynSup, <<"startLink">>, [sunbeam_js:new_object([
        {<<"name">>, <<"test_dyn_sup">>},
        {<<"maxChildren">>, 2}
    ])]),
    WorkerSpec = js_call(GS, <<"childSpec">>, [CounterCls, 1]),
    P1 = js_call(DSRef, <<"startChild">>, [WorkerSpec]),
    P2 = js_call(DSRef, <<"startChild">>, [WorkerSpec]),
    ?assert(is_pid(P1)),
    ?assert(is_pid(P2)),
    ?assertNotEqual(P1, P2),
    ?assertEqual(2, sunbeam_js:get_prop(js_call(DSRef, <<"countChildren">>, []), <<"active">>)),

    %% Exceeding maxChildren throws clean JS Error
    ?assertThrow({ts_throw, _}, js_call(DSRef, <<"startChild">>, [WorkerSpec])),

    %% Terminate child by PID
    js_call(DSRef, <<"terminateChild">>, [P1]),
    ?assertEqual(false, erlang:is_process_alive(P1)),
    ?assertEqual(1, sunbeam_js:get_prop(js_call(DSRef, <<"countChildren">>, []), <<"active">>)),
    ?assertEqual(1, js_call(GS, <<"call">>, [P2, sunbeam_js:new_object([{<<"type">>, <<"get">>}])])),

    js_call(DSRef, <<"stop">>, []),
    ?assertEqual(false, js_call(DSRef, <<"alive">>, [])).

%%====================================================================
%% 4. Agent & Task (+ 16-Core Task.asyncStream)
%%====================================================================

agent_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    Agent = sunbeam_js:get_prop(Barrel, <<"Agent">>),

    AgRef = js_call(Agent, <<"startLink">>, [
        make_fn(0, fun(_, _) -> 10 end),
        sunbeam_js:new_object([{<<"name">>, <<"test_agent_1">>}])
    ]),
    ?assertEqual(10, js_call(AgRef, <<"get">>, [make_fn(1, fun(_, [S]) -> S end)])),
    js_call(AgRef, <<"update">>, [make_fn(1, fun(_, [S]) -> S + 5 end)]),
    ?assertEqual(15, js_call(Agent, <<"get">>, [<<"test_agent_1">>, make_fn(1, fun(_, [S]) -> S end)])),

    %% getAndUpdate with [value, newState]
    Prev1 = js_call(AgRef, <<"getAndUpdate">>, [make_fn(1, fun(_, [S]) -> sunbeam_js:new_array([S, S * 2]) end)]),
    ?assertEqual(15, Prev1),
    ?assertEqual(30, js_call(AgRef, <<"get">>, [make_fn(1, fun(_, [S]) -> S end)])),

    %% getAndUpdate with { value, state }
    Prev2 = js_call(AgRef, <<"getAndUpdate">>, [
        make_fn(1, fun(_, [S]) -> sunbeam_js:new_object([{<<"value">>, S + 1}, {<<"state">>, S + 10}]) end)
    ]),
    ?assertEqual(31, Prev2),
    ?assertEqual(40, js_call(AgRef, <<"get">>, [make_fn(1, fun(_, [S]) -> S end)])),

    %% cast
    js_call(AgRef, <<"cast">>, [make_fn(1, fun(_, [S]) -> S + 2 end)]),
    ?assertEqual(42, js_call(AgRef, <<"get">>, [make_fn(1, fun(_, [S]) -> S end)])),

    js_call(AgRef, <<"stop">>, []),
    ?assertEqual(false, js_call(AgRef, <<"alive">>, [])).

task_and_async_stream_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    Task = sunbeam_js:get_prop(Barrel, <<"Task">>),

    %% Task.async + await
    T1 = js_call(Task, <<"async">>, [make_fn(0, fun(_, _) -> 21 * 2 end)]),
    ?assertEqual(42, js_call(T1, <<"await">>, [])),

    %% Task.awaitMany
    Tasks = sunbeam_js:new_array([
        js_call(Task, <<"async">>, [make_fn(0, fun(_, _) -> I * I end)])
        || I <- lists:seq(1, 5)
    ]),
    ManyRes = sunbeam_js:array_to_list(js_call(Task, <<"awaitMany">>, [Tasks])),
    ?assertEqual([1, 4, 9, 16, 25], ManyRes),

    %% Task.yield returns null before completion, then { ok: val }
    SlowTask = js_call(Task, <<"async">>, [make_fn(0, fun(_, _) ->
        timer:sleep(60),
        <<"done">>
    end)]),
    ?assertEqual(null, js_call(SlowTask, <<"yield">>, [5])),
    YieldRes = js_call(SlowTask, <<"yield">>, [500]),
    ?assertEqual(<<"done">>, sunbeam_js:get_prop(YieldRes, <<"ok">>)),

    %% Task.shutdown kills long-running task cleanly
    ForeverTask = js_call(Task, <<"async">>, [make_fn(0, fun(_, _) ->
        timer:sleep(10000),
        <<"never">>
    end)]),
    ?assertEqual(null, js_call(ForeverTask, <<"shutdown">>, [50])),
    ?assertEqual(false, erlang:is_process_alive(sunbeam_js:get_prop(ForeverTask, <<"pid">>))),

    %% Task.async exception propagates cleanly into JS throw
    FailTask = js_call(Task, <<"async">>, [make_fn(0, fun(_, _) ->
        sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"Error">>, <<"task_boom">>))
    end)]),
    ?assertThrow({ts_throw, _}, js_call(FailTask, <<"await">>, [])),

    %% Task.asyncStream ordered & unordered across BEAM cores
    Items = sunbeam_js:new_array(lists:seq(1, 40)),
    StreamOrdered = sunbeam_js:array_to_list(js_call(Task, <<"asyncStream">>, [
        Items,
        make_fn(1, fun(_, [X]) -> X * 3 end),
        sunbeam_js:new_object([{<<"maxConcurrency">>, 8}, {<<"ordered">>, true}])
    ])),
    ?assertEqual([X * 3 || X <- lists:seq(1, 40)], StreamOrdered),

    StreamUnordered = sunbeam_js:array_to_list(js_call(Task, <<"asyncStream">>, [
        Items,
        make_fn(1, fun(_, [X]) -> X + 1 end),
        sunbeam_js:new_object([{<<"maxConcurrency">>, 8}, {<<"ordered">>, false}])
    ])),
    ?assertEqual([X + 1 || X <- lists:seq(1, 40)], lists:sort(StreamUnordered)).

%%====================================================================
%% 5. ETS, Registry & Process
%%====================================================================

ets_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    ETS = sunbeam_js:get_prop(Barrel, <<"ETS">>),

    Tbl = js_call(ETS, <<"new">>, [<<"test_kv_tbl">>, sunbeam_js:new_object([{<<"type">>, <<"set">>}])]),
    ?assertEqual(<<"test_kv_tbl">>, sunbeam_js:get_prop(Tbl, <<"name">>)),
    ?assertEqual(0, sunbeam_js:get_prop(Tbl, <<"size">>)),

    js_call(Tbl, <<"set">>, [<<"a">>, 1]),
    js_call(Tbl, <<"put">>, [<<"b">>, 2]),
    ?assertEqual(1, js_call(Tbl, <<"get">>, [<<"a">>])),
    ?assertEqual(true, js_call(Tbl, <<"has">>, [<<"b">>])),
    ?assertEqual(2, sunbeam_js:get_prop(Tbl, <<"size">>)),

    %% Open existing named table
    Opened = js_call(ETS, <<"open">>, [<<"test_kv_tbl">>]),
    ?assertEqual(2, js_call(Opened, <<"get">>, [<<"b">>])),
    ?assertEqual(null, js_call(ETS, <<"open">>, [<<"nonexistent_tbl_xyz">>])),

    %% Atomic updateCounter
    ?assertEqual(1, js_call(Tbl, <<"updateCounter">>, [<<"hits">>, 1])),
    ?assertEqual(6, js_call(Tbl, <<"updateCounter">>, [<<"hits">>, 5])),
    ?assertEqual(15, js_call(Tbl, <<"updateCounter">>, [<<"score">>, 5, 10])),

    ?assertEqual(true, js_call(Tbl, <<"delete">>, [<<"a">>])),
    ?assertEqual(false, js_call(Tbl, <<"delete">>, [<<"a">>])),
    ?assertEqual(3, length(sunbeam_js:array_to_list(js_call(Tbl, <<"keys">>, [])))),
    ?assertEqual(3, length(sunbeam_js:array_to_list(js_call(Tbl, <<"values">>, [])))),
    ?assertEqual(3, length(sunbeam_js:array_to_list(js_call(Tbl, <<"entries">>, [])))),

    js_call(Tbl, <<"clear">>, []),
    ?assertEqual(0, sunbeam_js:get_prop(Tbl, <<"size">>)),
    js_call(Tbl, <<"drop">>, []),
    ?assertEqual(null, js_call(ETS, <<"open">>, [<<"test_kv_tbl">>])).

registry_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    Reg = sunbeam_js:get_prop(Barrel, <<"Registry">>),

    %% Unique registry + auto-cleanup on process death
    UReg = js_call(Reg, <<"startLink">>, [sunbeam_js:new_object([
        {<<"name">>, <<"test_uniq_reg">>},
        {<<"keys">>, <<"unique">>}
    ])]),
    js_call(UReg, <<"register">>, [<<"room:1">>, <<"host">>]),
    Entries1 = sunbeam_js:array_to_list(js_call(UReg, <<"lookup">>, [<<"room:1">>])),
    ?assertEqual(1, length(Entries1)),
    ?assertEqual(self(), sunbeam_js:get_prop(hd(Entries1), <<"pid">>)),
    ?assertEqual(<<"host">>, sunbeam_js:get_prop(hd(Entries1), <<"value">>)),
    ?assertEqual([<<"room:1">>], sunbeam_js:array_to_list(js_call(UReg, <<"keys">>, []))),
    ?assertEqual(1, js_call(UReg, <<"count">>, [])),

    %% Duplicate key rejected in unique mode
    ?assertThrow({ts_throw, _}, js_call(UReg, <<"register">>, [<<"room:1">>, <<"other">>])),

    %% Dead process auto-unregisters via monitor
    Self = self(),
    ChildPid = spawn(fun() ->
        js_call(Reg, <<"register">>, [<<"test_uniq_reg">>, <<"ephemeral">>, 123]),
        Self ! child_registered,
        receive stop -> ok end
    end),
    receive child_registered -> ok after 1000 -> error(timeout) end,
    ?assertEqual(1, length(sunbeam_js:array_to_list(js_call(UReg, <<"lookup">>, [<<"ephemeral">>])) )),
    ChildPid ! stop,
    wait_until(fun() ->
        length(sunbeam_js:array_to_list(js_call(UReg, <<"lookup">>, [<<"ephemeral">>])) ) =:= 0
    end, 1000),
    js_call(UReg, <<"stop">>, []),

    %% Duplicate registry + dispatch
    DReg = js_call(Reg, <<"startLink">>, [sunbeam_js:new_object([
        {<<"name">>, <<"test_dup_reg">>},
        {<<"keys">>, <<"duplicate">>}
    ])]),
    js_call(DReg, <<"register">>, [<<"topic:a">>, 1]),
    js_call(DReg, <<"register">>, [<<"topic:a">>, 2]),
    DispatchedCell = sunbeam_rt:cell_new(0),
    js_call(DReg, <<"dispatch">>, [<<"topic:a">>, make_fn(1, fun(_, [Arr]) ->
        sunbeam_rt:cell_set(DispatchedCell, length(sunbeam_js:array_to_list(Arr))),
        undefined
    end)]),
    ?assertEqual(2, sunbeam_rt:cell_get(DispatchedCell)),
    js_call(DReg, <<"stop">>, []).

process_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    Proc = sunbeam_js:get_prop(Barrel, <<"Process">>),

    ?assertEqual(self(), js_call(Proc, <<"self">>, [])),
    ?assertEqual(true, js_call(Proc, <<"alive">>, [self()])),

    %% send + receive + timeout
    Self = self(),
    Worker = js_call(Proc, <<"spawn">>, [make_fn(0, fun(_, _) ->
        Msg = js_call(Proc, <<"receive">>, [1000]),
        js_call(Proc, <<"send">>, [Self, sunbeam_js:new_object([{<<"echo">>, Msg}])])
    end)]),
    MRef = js_call(Proc, <<"monitor">>, [Worker]),
    js_call(Proc, <<"send">>, [Worker, <<"hello_beam">>]),
    EchoObj = js_call(Proc, <<"receive">>, [1000]),
    ?assertEqual(<<"hello_beam">>, sunbeam_js:get_prop(EchoObj, <<"echo">>)),
    %% Receive DOWN message from monitor
    DownMsg = js_call(Proc, <<"receive">>, [1000]),
    ?assertNotEqual(undefined, DownMsg),
    js_call(Proc, <<"demonitor">>, [MRef]),
    ?assertEqual(undefined, js_call(Proc, <<"receive">>, [10])),

    %% register / whereis / unregister
    js_call(Proc, <<"register">>, [<<"test_self_proc">>]),
    ?assertEqual(self(), js_call(Proc, <<"whereis">>, [<<"test_self_proc">>])),
    js_call(Proc, <<"unregister">>, [<<"test_self_proc">>]),
    ?assertEqual(null, js_call(Proc, <<"whereis">>, [<<"test_self_proc">>])),

    %% info
    Info = js_call(Proc, <<"info">>, []),
    ?assert(sunbeam_js:is_object_like(Info)),
    ?assertEqual(<<"running">>, sunbeam_js:get_prop(Info, <<"status">>)).

%%====================================================================
%% 6. Cluster Strategies, pg Process Groups & RPC
%%====================================================================

cluster_strategies_and_pg_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    Cluster = sunbeam_js:get_prop(Barrel, <<"Cluster">>),
    Proc = sunbeam_js:get_prop(Barrel, <<"Process">>),
    Strat = sunbeam_js:get_prop(Cluster, <<"Strategy">>),

    SelfNode = js_call(Cluster, <<"self">>, []),
    ?assert(is_binary(SelfNode)),
    ?assert(is_list(sunbeam_js:array_to_list(js_call(Cluster, <<"nodes">>, [])))),
    ?assert(is_boolean(js_call(Cluster, <<"isDistributed">>, []))),

    %% Strategy configs
    EpmdCfg = js_call(Strat, <<"Epmd">>, [sunbeam_js:new_object([{<<"hosts">>, sunbeam_js:new_array([<<"a@localhost">>])}])]),
    ?assertEqual(<<"epmd">>, sunbeam_js:get_prop(EpmdCfg, <<"strategy">>)),
    LocalCfg = js_call(Strat, <<"LocalEpmd">>, [sunbeam_js:new_object([{<<"prefix">>, <<"app_">>}])]),
    ?assertEqual(<<"local_epmd">>, sunbeam_js:get_prop(LocalCfg, <<"strategy">>)),
    GossipCfg = js_call(Strat, <<"Gossip">>, [sunbeam_js:new_object([{<<"port">>, 0}, {<<"secret">>, <<"s3cr3t">>}])]),
    ?assertEqual(<<"gossip">>, sunbeam_js:get_prop(GossipCfg, <<"strategy">>)),
    DnsCfg = js_call(Strat, <<"Dns">>, [sunbeam_js:new_object([{<<"query">>, <<"localhost">>}, {<<"nodeBasename">>, <<"app">>}])]),
    ?assertEqual(<<"dns">>, sunbeam_js:get_prop(DnsCfg, <<"strategy">>)),

    %% Start Cluster topology manager
    CRef = js_call(Cluster, <<"startLink">>, [sunbeam_js:new_object([
        {<<"name">>, <<"test_cluster_mgr">>},
        {<<"topologies">>, sunbeam_js:new_object([
            {<<"local">>, LocalCfg},
            {<<"static">>, EpmdCfg},
            {<<"gossip">>, GossipCfg}
        ])}
    ])]),
    ?assertEqual(true, js_call(CRef, <<"alive">>, [])),
    UnsubUp = js_call(Cluster, <<"onNodeUp">>, [make_fn(1, fun(_, _) -> undefined end)]),
    UnsubDown = js_call(Cluster, <<"onNodeDown">>, [make_fn(1, fun(_, _) -> undefined end)]),
    sunbeam_rt:call(UnsubUp, undefined, []),
    sunbeam_rt:call(UnsubDown, undefined, []),

    %% OTP pg process groups + pgBroadcast
    Parent = self(),
    SubPid = js_call(Proc, <<"spawn">>, [make_fn(0, fun(_, _) ->
        js_call(Cluster, <<"pgJoin">>, [<<"chat:general">>]),
        Parent ! pg_joined,
        Msg = js_call(Proc, <<"receive">>, [2000]),
        Parent ! {pg_got, sunbeam_js:get_prop(Msg, <<"text">>)}
    end)]),
    receive pg_joined -> ok after 1000 -> error(timeout) end,
    Members = sunbeam_js:array_to_list(js_call(Cluster, <<"pgMembers">>, [<<"chat:general">>])),
    ?assert(lists:member(SubPid, Members)),
    LocalMembers = sunbeam_js:array_to_list(js_call(Cluster, <<"pgLocalMembers">>, [<<"chat:general">>])),
    ?assert(lists:member(SubPid, LocalMembers)),
    js_call(Cluster, <<"pgBroadcast">>, [<<"chat:general">>, sunbeam_js:new_object([{<<"text">>, <<"hello_pg">>}])]),
    receive
        {pg_got, <<"hello_pg">>} -> ok
    after 1000 ->
        error(pg_broadcast_timeout)
    end,

    %% Cluster.rpc on self node
    RevRes = sunbeam_js:array_to_list(js_call(Cluster, <<"rpc">>, [
        SelfNode, <<"lists">>, <<"reverse">>, sunbeam_js:new_array([sunbeam_js:new_array([1, 2, 3])])
    ])),
    ?assertEqual([3, 2, 1], RevRes),

    js_call(CRef, <<"stop">>, []),
    ?assertEqual(false, js_call(CRef, <<"alive">>, [])).

%%====================================================================
%% 7. Zero-Downtime Hot Code Reload (Live GenServer State Preserved!)
%%====================================================================

compile_hot_mod_beam(ModAtom, VersionBin, IncStep) ->
    %% Dynamically compile a real BEAM module with '__sunbeam_init'/0 exporting
    %% a GenServer class `HotCounter` whose behavior changes between v1 and v2!
    Src = lists:flatten(io_lib:format(
        "-module(~p).\n"
        "-export(['__sunbeam_init'/0, '__sunbeam_exports'/0, init_fn/2, call_fn/2, change_fn/2]).\n"
        "'__sunbeam_exports'() -> sunbeam_rt:import_mod(~p).\n"
        "'__sunbeam_init'() ->\n"
        "    Exports = sunbeam_rt:module_exports(~p),\n"
        "    Ctor = sunbeam_rt:make_fn(fun(This, _Args) -> This end, <<\"HotCounter\">>, 0, regular),\n"
        "    Cls = sunbeam_js:create_class(<<\"HotCounter\">>, Ctor, undefined),\n"
        "    sunbeam_js:define_method(Cls, <<\"init\">>, sunbeam_rt:make_fn(fun ~p:init_fn/2, <<\"init\">>, 1, method), false),\n"
        "    sunbeam_js:define_method(Cls, <<\"handleCall\">>, sunbeam_rt:make_fn(fun ~p:call_fn/2, <<\"handleCall\">>, 3, method), false),\n"
        "    sunbeam_js:define_method(Cls, <<\"codeChange\">>, sunbeam_rt:make_fn(fun ~p:change_fn/2, <<\"codeChange\">>, 3, method), false),\n"
        "    sunbeam_js:set_prop(Exports, <<\"HotCounter\">>, Cls),\n"
        "    sunbeam_rt:finish_module(~p).\n"
        "init_fn(_This, Args) ->\n"
        "    Start = case sunbeam_rt:arg_at(Args, 0) of undefined -> 0; N -> N end,\n"
        "    sunbeam_js:new_object([{<<\"count\">>, Start}, {<<\"migrated\">>, false}]).\n"
        "call_fn(_This, [Msg, _From, State]) ->\n"
        "    Count = sunbeam_js:get_prop(State, <<\"count\">>),\n"
        "    Migrated = sunbeam_js:get_prop(State, <<\"migrated\">>),\n"
        "    case sunbeam_js:get_prop(Msg, <<\"type\">>) of\n"
        "        <<\"inc\">> ->\n"
        "            Next = Count + ~p,\n"
        "            NewState = sunbeam_js:new_object([{<<\"count\">>, Next}, {<<\"migrated\">>, Migrated}]),\n"
        "            Reply = sunbeam_js:new_object([{<<\"count\">>, Next}, {<<\"version\">>, <<\"~s\">>}, {<<\"migrated\">>, Migrated}]),\n"
        "            sunbeam_js:new_object([{<<\"reply\">>, Reply}, {<<\"state\">>, NewState}]);\n"
        "        <<\"info\">> ->\n"
        "            Reply = sunbeam_js:new_object([{<<\"count\">>, Count}, {<<\"version\">>, <<\"~s\">>}, {<<\"migrated\">>, Migrated}]),\n"
        "            sunbeam_js:new_object([{<<\"reply\">>, Reply}, {<<\"state\">>, State}])\n"
        "    end.\n"
        "change_fn(_This, [_OldVsn, State, _Extra]) ->\n"
        "    Count = sunbeam_js:get_prop(State, <<\"count\">>),\n"
        "    sunbeam_js:new_object([{<<\"ok\">>, sunbeam_js:new_object([{<<\"count\">>, Count}, {<<\"migrated\">>, true}])}]).\n",
        [ModAtom, ModAtom, ModAtom, ModAtom, ModAtom, ModAtom, ModAtom, IncStep, VersionBin, VersionBin]
    )),
    {ok, Tokens, _} = erl_scan:string(Src),
    Forms = parse_all_forms(Tokens),
    {ok, ModAtom, BeamBin} = compile:forms(Forms, [return_errors]),
    BeamBin.

parse_all_forms([]) -> [];
parse_all_forms(Tokens) ->
    {FormTokens, Rest} = split_dot(Tokens, []),
    {ok, Form} = erl_parse:parse_form(FormTokens),
    [Form | parse_all_forms(Rest)].

split_dot([{dot, _} = Dot | Rest], Acc) ->
    {lists:reverse([Dot | Acc]), Rest};
split_dot([Tok | Rest], Acc) ->
    split_dot(Rest, [Tok | Acc]).

hot_reload_zero_downtime_test() ->
    setup(),
    ModAtom = 'sunbeam$mod$hot_counter_eunit_00000001',
    V1Bin = compile_hot_mod_beam(ModAtom, "v1", 1),
    {module, ModAtom} = code:load_binary(ModAtom, "hot_counter_v1.beam", V1Bin),

    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    GS = sunbeam_js:get_prop(Barrel, <<"GenServer">>),
    HR = sunbeam_js:get_prop(Barrel, <<"HotReload">>),

    ModV1 = sunbeam_rt:import_mod(ModAtom),
    CounterV1 = sunbeam_js:get_prop(ModV1, <<"HotCounter">>),

    Ref = js_call(GS, <<"startLink">>, [
        CounterV1, 40, sunbeam_js:new_object([{<<"name">>, <<"hot_counter_live">>}])
    ]),
    Pid1 = sunbeam_js:get_prop(Ref, <<"pid">>),

    %% Mutate v1 state to 42 (+1 twice)
    _ = js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"inc">>}])]),
    R1 = js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"inc">>}])]),
    ?assertEqual(42, sunbeam_js:get_prop(R1, <<"count">>)),
    ?assertEqual(<<"v1">>, sunbeam_js:get_prop(R1, <<"version">>)),
    ?assertEqual(false, sunbeam_js:get_prop(R1, <<"migrated">>)),

    %% Compile v2 (+10 per inc, version "v2", codeChange sets migrated = true)
    V2Bin = compile_hot_mod_beam(ModAtom, "v2", 10),
    UpgradeRes = js_call(HR, <<"upgradeModule">>, [
        atom_to_binary(ModAtom, utf8),
        {ts_otp_bin, V2Bin},
        sunbeam_js:new_object([{<<"oldVsn">>, <<"v1">>}, {<<"extra">>, <<"live_upgrade">>}])
    ]),
    ?assertEqual(1, sunbeam_js:get_prop(UpgradeRes, <<"upgradedServers">>)),
    ?assertEqual([atom_to_binary(ModAtom, utf8)], sunbeam_js:array_to_list(sunbeam_js:get_prop(UpgradeRes, <<"upgradedModules">>))),

    %% ZERO DOWNTIME: exact same PID is still running!
    ?assertEqual(Pid1, whereis(hot_counter_live)),
    %% State was preserved & migrated by v2 codeChange!
    InfoAfter = js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"info">>}])]),
    ?assertEqual(42, sunbeam_js:get_prop(InfoAfter, <<"count">>)),
    ?assertEqual(<<"v2">>, sunbeam_js:get_prop(InfoAfter, <<"version">>)),
    ?assertEqual(true, sunbeam_js:get_prop(InfoAfter, <<"migrated">>)),

    %% New v2 logic (+10) now runs on the live state (42 -> 52)!
    R2 = js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"inc">>}])]),
    ?assertEqual(52, sunbeam_js:get_prop(R2, <<"count">>)),
    ?assertEqual(<<"v2">>, sunbeam_js:get_prop(R2, <<"version">>)),

    %% Also test apply_remote_upgrade/1 RPC entrypoint (v2 -> v3 with +100)
    V3Bin = compile_hot_mod_beam(ModAtom, "v3", 100),
    {ok, #{upgraded_modules := [ModAtom], upgraded_servers := 1}} =
        sunbeam_std_hot_reload:apply_remote_upgrade([{ModAtom, "hot_counter_v3.beam", V3Bin}]),
    ?assertEqual(Pid1, whereis(hot_counter_live)),
    R3 = js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"inc">>}])]),
    ?assertEqual(152, sunbeam_js:get_prop(R3, <<"count">>)),
    ?assertEqual(<<"v3">>, sunbeam_js:get_prop(R3, <<"version">>)),

    js_call(Ref, <<"stop">>, []),
    _ = code:purge(ModAtom),
    _ = code:delete(ModAtom),
    ok.

%%====================================================================
%% 8. Application Helper
%%====================================================================

application_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    App = sunbeam_js:get_prop(Barrel, <<"Application">>),
    GS = sunbeam_js:get_prop(Barrel, <<"GenServer">>),
    CounterCls = make_counter_class(),

    AppRef = js_call(App, <<"start">>, [sunbeam_js:new_object([
        {<<"children">>, sunbeam_js:new_array([
            js_call(GS, <<"childSpec">>, [CounterCls, 7, sunbeam_js:new_object([{<<"name">>, <<"app_counter">>}])])
        ])}
    ])]),
    ?assert(is_pid(sunbeam_js:get_prop(AppRef, <<"pid">>))),
    ?assertEqual(7, js_call(GS, <<"call">>, [<<"app_counter">>, sunbeam_js:new_object([{<<"type">>, <<"get">>}])])),

    js_call(App, <<"putEnv">>, [<<"sunbeam_test_app">>, <<"port">>, 8080]),
    ?assertEqual(8080, js_call(App, <<"getEnv">>, [<<"sunbeam_test_app">>, <<"port">>, 3000])),
    ?assertEqual(3000, js_call(App, <<"getEnv">>, [<<"sunbeam_test_app">>, <<"missing">>, 3000])),
    ?assert(length(sunbeam_js:array_to_list(js_call(App, <<"startedApplications">>, []))) > 0),

    js_call(App, <<"stop">>, [AppRef]),
    ?assertEqual(null, js_call(GS, <<"whereis">>, [<<"app_counter">>])).

%%====================================================================
%% 9. Nested Supervision Tree (Supervisor + DynamicSupervisor + Agent +
%%    Registry + Cluster + Custom JS ChildSpec)
%%====================================================================

nested_supervision_tree_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    Sup = sunbeam_js:get_prop(Barrel, <<"Supervisor">>),
    DynSup = sunbeam_js:get_prop(Barrel, <<"DynamicSupervisor">>),
    GS = sunbeam_js:get_prop(Barrel, <<"GenServer">>),
    Agent = sunbeam_js:get_prop(Barrel, <<"Agent">>),
    Reg = sunbeam_js:get_prop(Barrel, <<"Registry">>),
    Cluster = sunbeam_js:get_prop(Barrel, <<"Cluster">>),
    Strat = sunbeam_js:get_prop(Cluster, <<"Strategy">>),
    CounterCls = make_counter_class(),

    SubSupSpec = js_call(Sup, <<"childSpec">>, [sunbeam_js:new_object([
        {<<"id">>, <<"sub_sup">>},
        {<<"name">>, <<"nested_sub_sup">>},
        {<<"strategy">>, <<"one_for_all">>},
        {<<"children">>, sunbeam_js:new_array([
            js_call(GS, <<"childSpec">>, [CounterCls, 11, sunbeam_js:new_object([{<<"name">>, <<"nested_counter">>}])])
        ])}
    ])]),
    DynSupSpec = js_call(DynSup, <<"childSpec">>, [sunbeam_js:new_object([
        {<<"id">>, <<"dyn_sup">>},
        {<<"name">>, <<"nested_dyn_sup">>}
    ])]),
    AgentSpec = js_call(Agent, <<"childSpec">>, [
        make_fn(0, fun(_, _) -> <<"hello_agent">> end),
        sunbeam_js:new_object([{<<"name">>, <<"nested_agent">>}])
    ]),
    RegSpec = js_call(Reg, <<"childSpec">>, [sunbeam_js:new_object([
        {<<"name">>, <<"nested_reg">>},
        {<<"keys">>, <<"unique">>}
    ])]),
    ClusterSpec = js_call(Cluster, <<"childSpec">>, [sunbeam_js:new_object([
        {<<"name">>, <<"nested_cluster">>},
        {<<"topologies">>, sunbeam_js:new_object([
            {<<"local">>, js_call(Strat, <<"LocalEpmd">>, [sunbeam_js:new_object([{<<"prefix">>, <<"nested_">>}])])}
        ])}
    ])]),

    RootSup = js_call(Sup, <<"startLink">>, [sunbeam_js:new_object([
        {<<"name">>, <<"nested_root_sup">>},
        {<<"strategy">>, <<"one_for_one">>},
        {<<"children">>, sunbeam_js:new_array([SubSupSpec, DynSupSpec, AgentSpec, RegSpec, ClusterSpec])}
    ])]),

    Counts = js_call(RootSup, <<"countChildren">>, []),
    ?assertEqual(5, sunbeam_js:get_prop(Counts, <<"active">>)),
    ?assertEqual(2, sunbeam_js:get_prop(Counts, <<"supervisors">>)),
    ?assertEqual(3, sunbeam_js:get_prop(Counts, <<"workers">>)),

    ?assertEqual(11, js_call(GS, <<"call">>, [<<"nested_counter">>, sunbeam_js:new_object([{<<"type">>, <<"get">>}])])),
    ?assertEqual(<<"hello_agent">>, js_call(Agent, <<"get">>, [<<"nested_agent">>, make_fn(1, fun(_, [S]) -> S end)])),
    js_call(Reg, <<"register">>, [<<"nested_reg">>, <<"k1">>, 99]),
    ?assertEqual(1, length(sunbeam_js:array_to_list(js_call(Reg, <<"lookup">>, [<<"nested_reg">>, <<"k1">>])) )),

    js_call(RootSup, <<"stop">>, []),
    ?assertEqual(null, js_call(GS, <<"whereis">>, [<<"nested_counter">>])).

%%====================================================================
%% 10. Unhandled Throw in GenServer handleCall -> Caller Catches JS Error
%%     AND Supervisor Automatically Restarts Child
%%====================================================================

gen_server_throw_restarts_under_supervisor_test() ->
    setup(),
    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    Sup = sunbeam_js:get_prop(Barrel, <<"Supervisor">>),
    GS = sunbeam_js:get_prop(Barrel, <<"GenServer">>),
    CounterCls = make_counter_class(),

    SupRef = js_call(Sup, <<"startLink">>, [sunbeam_js:new_object([
        {<<"strategy">>, <<"one_for_one">>},
        {<<"maxRestarts">>, 5},
        {<<"maxSeconds">>, 10},
        {<<"children">>, sunbeam_js:new_array([
            js_call(GS, <<"childSpec">>, [CounterCls, 50, sunbeam_js:new_object([{<<"name">>, <<"crashable_srv">>}])])
        ])}
    ])]),
    Pid1 = whereis(crashable_srv),
    ?assert(is_pid(Pid1)),
    ?assertEqual(55, js_call(GS, <<"call">>, [<<"crashable_srv">>, sunbeam_js:new_object([{<<"type">>, <<"inc">>}, {<<"by">>, 5}])])),

    %% Trigger unhandled JS throw inside handleCall -> caller catches {ts_throw, Err}
    ?assertThrow({ts_throw, _},
        js_call(GS, <<"call">>, [<<"crashable_srv">>, sunbeam_js:new_object([{<<"type">>, <<"crash">>}])])
    ),

    %% Supervisor automatically restarts the crashed GenServer with a new PID and clean state 50!
    wait_until(fun() ->
        case whereis(crashable_srv) of
            NewPid when is_pid(NewPid), NewPid =/= Pid1 -> true;
            _ -> false
        end
    end, 2000),
    ?assertEqual(50, js_call(GS, <<"call">>, [<<"crashable_srv">>, sunbeam_js:new_object([{<<"type">>, <<"get">>}])])),
    js_call(SupRef, <<"stop">>, []).

%%====================================================================
%% 11. HotReload.upgradeFromDir (Upgrades .beam Files From Disk)
%%====================================================================

hot_reload_from_dir_test() ->
    setup(),
    ModAtom = 'sunbeam$mod$hot_dir_eunit_00000002',
    V1Bin = compile_hot_mod_beam(ModAtom, "dir_v1", 2),
    {module, ModAtom} = code:load_binary(ModAtom, "hot_dir_v1.beam", V1Bin),

    Barrel = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    GS = sunbeam_js:get_prop(Barrel, <<"GenServer">>),
    HR = sunbeam_js:get_prop(Barrel, <<"HotReload">>),

    ModV1 = sunbeam_rt:import_mod(ModAtom),
    CounterV1 = sunbeam_js:get_prop(ModV1, <<"HotCounter">>),
    Ref = js_call(GS, <<"startLink">>, [CounterV1, 10, sunbeam_js:new_object([{<<"name">>, <<"hot_dir_live">>}])]),
    Pid1 = sunbeam_js:get_prop(Ref, <<"pid">>),
    R1 = js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"inc">>}])]),
    ?assertEqual(12, sunbeam_js:get_prop(R1, <<"count">>)),

    %% Write v2 .beam to a temporary directory and upgrade via upgradeFromDir
    TmpDir = "/tmp/sunbeam_hot_dir_test_" ++ integer_to_list(erlang:unique_integer([positive])),
    ok = filelib:ensure_dir(filename:join(TmpDir, "x")),
    V2Bin = compile_hot_mod_beam(ModAtom, "dir_v2", 20),
    BeamPath = filename:join(TmpDir, atom_to_list(ModAtom) ++ ".beam"),
    ok = file:write_file(BeamPath, V2Bin),

    Res = js_call(HR, <<"upgradeFromDir">>, [list_to_binary(TmpDir)]),
    ?assertEqual(1, sunbeam_js:get_prop(Res, <<"upgradedServers">>)),
    ?assertEqual(Pid1, whereis(hot_dir_live)),
    R2 = js_call(Ref, <<"call">>, [sunbeam_js:new_object([{<<"type">>, <<"inc">>}])]),
    ?assertEqual(32, sunbeam_js:get_prop(R2, <<"count">>)),
    ?assertEqual(<<"dir_v2">>, sunbeam_js:get_prop(R2, <<"version">>)),
    ?assertEqual(true, sunbeam_js:get_prop(R2, <<"migrated">>)),

    js_call(Ref, <<"stop">>, []),
    _ = file:delete(BeamPath),
    _ = file:del_dir(TmpDir),
    _ = code:purge(ModAtom),
    _ = code:delete(ModAtom),
    ok.

%%====================================================================
%% 12. Sunbeam + Sunbeam Aliases (All 13 Built-in Modules)
%%====================================================================

sunbeam_and_sunbeam_aliases_test() ->
    setup(),
    Sun = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    Ts = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    ?assertEqual(Sun, Ts),
    ExpectedAll = [
        <<"GenServer">>, <<"defineServer">>, <<"Supervisor">>, <<"DynamicSupervisor">>,
        <<"Agent">>, <<"Task">>, <<"ETS">>, <<"Registry">>,
        <<"Process">>, <<"Cluster">>, <<"HotReload">>,
        <<"PubSub">>, <<"Cache">>, <<"Application">>
    ],
    lists:foreach(
        fun(Key) ->
            Val = sunbeam_js:get_prop(Sun, Key),
            ?assert(Val =/= undefined)
        end,
        ExpectedAll
    ),
    NewSubpaths = [
        {<<"sunbeam/pubsub">>, <<"PubSub">>},
        {<<"sunbeam/pubsub">>, <<"PubSub">>},
        {<<"sunbeam/cache">>, <<"Cache">>},
        {<<"sunbeam/cache">>, <<"Cache">>},
        {<<"sunbeam/application">>, <<"Application">>},
        {<<"sunbeam/application">>, <<"Application">>},
        {<<"sunbeam/gen_server">>, <<"defineServer">>}
    ],
    lists:foreach(
        fun({Spec, Export}) ->
            Mod = sunbeam_rt:import_sunbeam(Spec),
            ?assertNotEqual(undefined, sunbeam_js:get_prop(Mod, Export))
        end,
        NewSubpaths
    ).

%%====================================================================
%% 13. defineServer: Direct Typed Calls/Casts, Connect, Remote & Supervisor
%%====================================================================

define_server_local_remote_and_supervised_test() ->
    setup(),
    Sun = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    DefineServer = sunbeam_js:get_prop(Sun, <<"defineServer">>),
    Sup = sunbeam_js:get_prop(Sun, <<"Supervisor">>),
    Proc = sunbeam_js:get_prop(Sun, <<"Process">>),
    Cluster = sunbeam_js:get_prop(Sun, <<"Cluster">>),

    CounterDef = sunbeam_rt:call(DefineServer, undefined, [sunbeam_js:new_object([
        {<<"init">>, make_fn(1, fun(_, [Start]) -> Start end)},
        {<<"calls">>, sunbeam_js:new_object([
            {<<"get">>, make_fn(1, fun(_, [State]) -> sunbeam_js:new_array([State, State]) end)},
            {<<"inc">>, make_fn(2, fun(_, [State, By]) ->
                Next = State + By,
                sunbeam_js:new_array([Next, Next])
            end)}
        ])},
        {<<"casts">>, sunbeam_js:new_object([
            {<<"reset">>, make_fn(0, fun(_, _) -> 0 end)}
        ])}
    ])]),

    %% Direct typed handle
    C = js_call(CounterDef, <<"startLink">>, [10, sunbeam_js:new_object([{<<"name">>, <<"def_counter_1">>}])]),
    ?assertEqual(10, js_call(C, <<"get">>, [])),
    ?assertEqual(15, js_call(C, <<"inc">>, [5])),
    js_call(C, <<"reset">>, []),
    ?assertEqual(0, js_call(C, <<"get">>, [])),

    %% Counter.connect("def_counter_1") and Counter.remote("def_counter_1", selfNode)
    Conn = js_call(CounterDef, <<"connect">>, [<<"def_counter_1">>]),
    ?assertEqual(4, js_call(Conn, <<"inc">>, [4])),
    SelfNode = js_call(Cluster, <<"self">>, []),
    Rem = js_call(CounterDef, <<"remote">>, [<<"def_counter_1">>, SelfNode]),
    ?assertEqual(11, js_call(Rem, <<"inc">>, [7])),
    js_call(C, <<"stop">>, []),

    %% Counter.childSpec under OTP Supervisor with crash & restart!
    SupRef = js_call(Sup, <<"startLink">>, [sunbeam_js:new_object([
        {<<"strategy">>, <<"one_for_one">>},
        {<<"children">>, sunbeam_js:new_array([
            js_call(CounterDef, <<"childSpec">>, [50, sunbeam_js:new_object([{<<"name">>, <<"sup_def_counter">>}])])
        ])}
    ])]),
    Pid1 = whereis(sup_def_counter),
    ?assert(is_pid(Pid1)),
    SConn = js_call(CounterDef, <<"connect">>, [<<"sup_def_counter">>]),
    ?assertEqual(58, js_call(SConn, <<"inc">>, [8])),
    js_call(Proc, <<"exit">>, [Pid1, <<"boom">>]),
    wait_until(fun() ->
        case whereis(sup_def_counter) of
            NewPid when is_pid(NewPid), NewPid =/= Pid1 -> true;
            _ -> false
        end
    end, 2000),
    ?assertEqual(50, js_call(SConn, <<"get">>, [])),
    js_call(SupRef, <<"stop">>, []).

%%====================================================================
%% 14. GenServer Helpers (reply/noreply/stopResult), handleContinue,
%%     timeout, and hibernate
%%====================================================================

gen_server_continue_timeout_hibernate_test() ->
    setup(),
    Sun = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    GS = sunbeam_js:get_prop(Sun, <<"GenServer">>),

    Handler = sunbeam_js:new_object([
        {<<"init">>, make_fn(1, fun(_, [Start]) ->
            sunbeam_js:new_object([
                {<<"ok">>, sunbeam_js:new_object([{<<"val">>, Start}, {<<"warmed">>, false}, {<<"timeouts">>, 0}])},
                {<<"continue">>, <<"warmup">>}
            ])
        end)},
        {<<"handleContinue">>, make_fn(2, fun(_, [Arg, State]) ->
            Val = sunbeam_js:get_prop(State, <<"val">>),
            Next = sunbeam_js:new_object([
                {<<"val">>, Val + 100},
                {<<"warmed">>, Arg},
                {<<"timeouts">>, sunbeam_js:get_prop(State, <<"timeouts">>)}
            ]),
            js_call(GS, <<"noreply">>, [Next])
        end)},
        {<<"handleCall">>, make_fn(3, fun(_, [Msg, _From, State]) ->
            case Msg of
                <<"state">> ->
                    js_call(GS, <<"reply">>, [State, State]);
                <<"arm_timeout">> ->
                    js_call(GS, <<"reply">>, [<<"armed">>, State, sunbeam_js:new_object([{<<"timeout">>, 25}])]);
                <<"hibernate_me">> ->
                    js_call(GS, <<"reply">>, [<<"zzz">>, State, sunbeam_js:new_object([{<<"hibernate">>, true}])]);
                <<"halt">> ->
                    js_call(GS, <<"stopResult">>, [<<"normal">>, State, <<"stopped_ok">>])
            end
        end)},
        {<<"handleInfo">>, make_fn(2, fun(_, [Info, State]) ->
            case Info of
                <<"timeout">> ->
                    T = sunbeam_js:get_prop(State, <<"timeouts">>),
                    Next = sunbeam_js:new_object([
                        {<<"val">>, sunbeam_js:get_prop(State, <<"val">>)},
                        {<<"warmed">>, sunbeam_js:get_prop(State, <<"warmed">>)},
                        {<<"timeouts">>, T + 1}
                    ]),
                    js_call(GS, <<"noreply">>, [Next]);
                _ ->
                    State
            end
        end)}
    ]),

    Ref = js_call(GS, <<"startLink">>, [Handler, 5]),
    S1 = js_call(Ref, <<"call">>, [<<"state">>]),
    ?assertEqual(105, sunbeam_js:get_prop(S1, <<"val">>)),
    ?assertEqual(<<"warmup">>, sunbeam_js:get_prop(S1, <<"warmed">>)),
    ?assertEqual(0, sunbeam_js:get_prop(S1, <<"timeouts">>)),

    %% Trigger OTP inactivity timeout -> sleep >25ms without messaging server so OTP delivers "timeout" to handleInfo
    ?assertEqual(<<"armed">>, js_call(Ref, <<"call">>, [<<"arm_timeout">>])),
    timer:sleep(60),
    S2 = js_call(Ref, <<"call">>, [<<"state">>]),
    ?assert(sunbeam_js:get_prop(S2, <<"timeouts">>) >= 1),

    %% Trigger OTP hibernate -> wakes cleanly for next call
    ?assertEqual(<<"zzz">>, js_call(Ref, <<"call">>, [<<"hibernate_me">>])),
    ?assertEqual(105, sunbeam_js:get_prop(js_call(Ref, <<"call">>, [<<"state">>]), <<"val">>)),

    %% GenServer.stopResult
    ?assertEqual(<<"stopped_ok">>, js_call(Ref, <<"call">>, [<<"halt">>])),
    wait_until(fun() -> not js_call(Ref, <<"alive">>, []) end, 1000).

%%====================================================================
%% 15. PubSub (subscribe / broadcast / broadcastFrom / unsubscribe)
%%====================================================================

pubsub_test() ->
    setup(),
    Sun = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    PubSub = sunbeam_js:get_prop(Sun, <<"PubSub">>),
    Proc = sunbeam_js:get_prop(Sun, <<"Process">>),

    Parent = self(),
    Sub1 = js_call(Proc, <<"spawn">>, [make_fn(0, fun(_, _) ->
        js_call(PubSub, <<"subscribe">>, [<<"room:42">>]),
        Parent ! {ready, 1},
        M1 = js_call(Proc, <<"receive">>, [1000]),
        M2 = js_call(Proc, <<"receive">>, [200]),
        Parent ! {sub1, M1, M2}
    end)]),
    Sub2 = js_call(Proc, <<"spawn">>, [make_fn(0, fun(_, _) ->
        js_call(PubSub, <<"subscribe">>, [<<"room:42">>]),
        Parent ! {ready, 2},
        M1 = js_call(Proc, <<"receive">>, [1000]),
        M2 = js_call(Proc, <<"receive">>, [1000]),
        Parent ! {sub2, M1, M2}
    end)]),
    receive {ready, 1} -> ok after 1000 -> error(timeout) end,
    receive {ready, 2} -> ok after 1000 -> error(timeout) end,

    Subs = sunbeam_js:array_to_list(js_call(PubSub, <<"subscribers">>, [<<"room:42">>])),
    ?assert(lists:member(Sub1, Subs)),
    ?assert(lists:member(Sub2, Subs)),

    %% broadcast goes to BOTH Sub1 and Sub2
    js_call(PubSub, <<"broadcast">>, [<<"room:42">>, <<"hello_all">>]),
    %% broadcastFrom(Sub1, ...) goes ONLY to Sub2 (not Sub1!)
    js_call(PubSub, <<"broadcastFrom">>, [Sub1, <<"room:42">>, <<"only_others">>]),

    receive {sub1, <<"hello_all">>, undefined} -> ok after 1000 -> error(sub1_mismatch) end,
    receive {sub2, <<"hello_all">>, <<"only_others">>} -> ok after 1000 -> error(sub2_mismatch) end,

    js_call(PubSub, <<"subscribe">>, [<<"room:self">>]),
    ?assertEqual(1, length(sunbeam_js:array_to_list(js_call(PubSub, <<"subscribers">>, [<<"room:self">>])) )),
    js_call(PubSub, <<"unsubscribe">>, [<<"room:self">>]),
    ?assertEqual(0, length(sunbeam_js:array_to_list(js_call(PubSub, <<"subscribers">>, [<<"room:self">>])) )).

%%====================================================================
%% 16. Cache (TTL Expiry, Background Sweeper, fetch, stats, childSpec)
%%====================================================================

cache_ttl_fetch_and_sweep_test() ->
    setup(),
    Sun = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    Cache = sunbeam_js:get_prop(Sun, <<"Cache">>),

    C = js_call(Cache, <<"startLink">>, [sunbeam_js:new_object([
        {<<"name">>, <<"test_ttl_cache">>},
        {<<"ttlMs">>, 60},
        {<<"sweepIntervalMs">>, 20}
    ])]),

    ?assertEqual(undefined, js_call(C, <<"get">>, [<<"missing">>])),
    js_call(C, <<"set">>, [<<"k1">>, <<"v1">>]),
    ?assertEqual(true, js_call(C, <<"has">>, [<<"k1">>])),
    ?assertEqual(<<"v1">>, js_call(C, <<"get">>, [<<"k1">>])),
    ?assertEqual(1, js_call(C, <<"size">>, [])),

    %% fetch computes once on miss, then hits cache!
    ComputeCount = sunbeam_rt:cell_new(0),
    ComputeFn = make_fn(0, fun(_, _) ->
        N = sunbeam_rt:cell_get(ComputeCount) + 1,
        sunbeam_rt:cell_set(ComputeCount, N),
        <<"computed_", (integer_to_binary(N))/binary>>
    end),
    ?assertEqual(<<"computed_1">>, js_call(C, <<"fetch">>, [<<"k2">>, ComputeFn, 5000])),
    ?assertEqual(<<"computed_1">>, js_call(C, <<"fetch">>, [<<"k2">>, ComputeFn, 5000])),
    ?assertEqual(1, sunbeam_rt:cell_get(ComputeCount)),

    %% Wait for k1 (60ms TTL) to expire & get swept while k2 (5000ms TTL) survives!
    wait_until(fun() ->
        js_call(C, <<"has">>, [<<"k1">>]) =:= false
    end, 1000),
    ?assertEqual(true, js_call(C, <<"has">>, [<<"k2">>])),

    Stats = js_call(C, <<"stats">>, []),
    ?assert(sunbeam_js:get_prop(Stats, <<"hits">>) >= 2),
    ?assert(sunbeam_js:get_prop(Stats, <<"misses">>) >= 2),
    ?assert(sunbeam_js:get_prop(Stats, <<"evictions">>) >= 1),

    ?assertEqual(true, js_call(C, <<"delete">>, [<<"k2">>])),
    ?assertEqual(false, js_call(C, <<"delete">>, [<<"k2">>])),
    js_call(C, <<"clear">>, []),
    ?assertEqual(0, js_call(C, <<"size">>, [])),
    js_call(C, <<"stop">>, []).

%%====================================================================
%% 17. Application.start (with Cluster) + Task.parallel/race +
%%     Cluster.broadcastCall
%%====================================================================

application_cluster_task_and_broadcast_call_test() ->
    setup(),
    Sun = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    App = sunbeam_js:get_prop(Sun, <<"Application">>),
    DefineServer = sunbeam_js:get_prop(Sun, <<"defineServer">>),
    Cluster = sunbeam_js:get_prop(Sun, <<"Cluster">>),
    Strat = sunbeam_js:get_prop(Cluster, <<"Strategy">>),
    Task = sunbeam_js:get_prop(Sun, <<"Task">>),
    GS = sunbeam_js:get_prop(Sun, <<"GenServer">>),

    CounterDef = sunbeam_rt:call(DefineServer, undefined, [sunbeam_js:new_object([
        {<<"init">>, make_fn(1, fun(_, [Start]) -> Start end)},
        {<<"calls">>, sunbeam_js:new_object([
            {<<"get">>, make_fn(1, fun(_, [S]) -> sunbeam_js:new_array([S, S]) end)}
        ])}
    ])]),

    %% Application.start with cluster topologies auto-supervised!
    AppRef = js_call(App, <<"start">>, [sunbeam_js:new_object([
        {<<"name">>, <<"my_app_root">>},
        {<<"cluster">>, sunbeam_js:new_object([
            {<<"local">>, js_call(Strat, <<"LocalEpmd">>, [sunbeam_js:new_object([{<<"prefix">>, <<"sunbeam_app_">>}])])}
        ])},
        {<<"children">>, sunbeam_js:new_array([
            js_call(CounterDef, <<"childSpec">>, [77, sunbeam_js:new_object([{<<"name">>, <<"app_bcast_srv">>}])])
        ])}
    ])]),
    SupRef = sunbeam_js:get_prop(AppRef, <<"supervisor">>),
    Counts = js_call(SupRef, <<"countChildren">>, []),
    ?assertEqual(2, sunbeam_js:get_prop(Counts, <<"active">>)),

    %% Cluster.broadcastCall hits local + connected nodes!
    SelfNode = js_call(Cluster, <<"self">>, []),
    BcastRes = js_call(Cluster, <<"broadcastCall">>, [
        <<"app_bcast_srv">>,
        sunbeam_js:new_object([{<<"__sb_call">>, <<"get">>}, {<<"args">>, sunbeam_js:new_array()}])
    ]),
    Replies = sunbeam_js:get_prop(BcastRes, <<"replies">>),
    BadNodes = sunbeam_js:array_to_list(sunbeam_js:get_prop(BcastRes, <<"badNodes">>)),
    ?assertEqual(77, sunbeam_js:get_prop(Replies, SelfNode)),
    ?assertEqual([], BadNodes),

    %% Missing server reports self node in badNodes
    BcastMiss = js_call(Cluster, <<"broadcastCall">>, [<<"no_such_bcast_srv">>, <<"ping">>]),
    ?assertEqual([SelfNode], sunbeam_js:array_to_list(sunbeam_js:get_prop(BcastMiss, <<"badNodes">>))),

    js_call(App, <<"stop">>, [AppRef]),
    ?assertEqual(null, js_call(GS, <<"whereis">>, [<<"app_bcast_srv">>])),

    %% Task.parallel
    ParRes = sunbeam_js:array_to_list(js_call(Task, <<"parallel">>, [sunbeam_js:new_array([
        make_fn(0, fun(_, _) -> timer:sleep(20), <<"a">> end),
        make_fn(0, fun(_, _) -> <<"b">> end),
        make_fn(0, fun(_, _) -> 123 end)
    ])])),
    ?assertEqual([<<"a">>, <<"b">>, 123], ParRes),

    %% Task.race returns fastest winner and kills losers
    RaceRes = js_call(Task, <<"race">>, [sunbeam_js:new_array([
        make_fn(0, fun(_, _) -> timer:sleep(5000), <<"slow">> end),
        make_fn(0, fun(_, _) -> timer:sleep(10), <<"fast">> end)
    ])]),
    ?assertEqual(<<"fast">>, RaceRes).

local_epmd_host_fallback_test() ->
    %% Ensure epmd is running so local_epmd_names/1 can query both 127.0.0.1 and fallback.
    _ = os:cmd("epmd -daemon"),
    case net_adm:names("127.0.0.1") of
        {ok, DirectNames} ->
            ?assertMatch({ok, _}, sunbeam_std_cluster:local_epmd_names(<<"127.0.0.1">>)),
            ?assertEqual({ok, DirectNames}, sunbeam_std_cluster:local_epmd_names(<<"127.0.0.1">>));
        {error, _} ->
            ok
    end,
    %% Empty/unresolvable host part falls back cleanly to 0-arity net_adm:names/0 without crashing.
    ExpectedFallback = net_adm:names(),
    ?assertEqual(
        ExpectedFallback,
        sunbeam_std_cluster:local_epmd_names(<<"">>)
    ).

direct_fn_extract_handler_mod_test() ->
    setup(),
    DirectInit = sunbeam_rt:make_fn_direct(fun(Start) -> Start end, direct1, <<"init">>, 1, regular),
    DirectCall = sunbeam_rt:make_fn_direct(
        fun(_This, Msg, _From, State) -> sunbeam_js:new_array([Msg, State]) end,
        direct_this3,
        <<"handleCall">>,
        3,
        method
    ),
    Handler = sunbeam_js:new_object([
        {<<"init">>, DirectInit},
        {<<"handleCall">>, DirectCall}
    ]),
    {Mod, _Key, _Hint} = sunbeam_std_gen_server:extract_handler_info(Handler),
    ?assertEqual(?MODULE, Mod),
    %% Also verify defineServer detects Mod from make_fn_direct handlers!
    Sun = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    DefineServer = sunbeam_js:get_prop(Sun, <<"defineServer">>),
    DefObj = sunbeam_rt:call(DefineServer, undefined, [sunbeam_js:new_object([
        {<<"init">>, DirectInit},
        {<<"calls">>, sunbeam_js:new_object([
            {<<"get">>, sunbeam_rt:make_fn_direct(
                fun(S) -> sunbeam_js:new_array([S, S]) end,
                direct1,
                <<"get">>,
                1,
                arrow
            )}
        ])}
    ])]),
    Ref = js_call(DefObj, <<"startLink">>, [42]),
    Pid = sunbeam_js:get_prop(Ref, <<"pid">>),
    ?assertEqual(42, js_call(Ref, <<"get">>, [])),
    ?assertMatch([{Pid, #{mod := ?MODULE}}], ets:lookup(sunbeam_gs_registry, Pid)),
    js_call(Ref, <<"stop">>, []).

ts_fast_fn_beam_stdlib_test() ->
    setup(),
    Sun = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    GS = sunbeam_js:get_prop(Sun, <<"GenServer">>),
    DefineServer = sunbeam_js:get_prop(Sun, <<"defineServer">>),
    Agent = sunbeam_js:get_prop(Sun, <<"Agent">>),
    Task = sunbeam_js:get_prop(Sun, <<"Task">>),
    Sup = sunbeam_js:get_prop(Sun, <<"Supervisor">>),
    Cluster = sunbeam_js:get_prop(Sun, <<"Cluster">>),
    App = sunbeam_js:get_prop(Sun, <<"Application">>),

    %% 1. defineServer with {ts_fast_fn, ...} init/calls/casts + module detection
    FastInit = {ts_fast_fn, direct1, fun(N) -> N end, <<"init">>, 1},
    FastGet = {ts_fast_fn, direct1, fun(S) -> sunbeam_js:new_array([S, S]) end, <<"get">>, 1},
    FastInc = {ts_fast_fn, direct2, fun(S, By) -> sunbeam_js:new_array([S + By, S + By]) end, <<"inc">>, 2},
    FastReset = {ts_fast_fn, direct0, fun() -> 0 end, <<"reset">>, 0},
    DefObj = sunbeam_rt:call(DefineServer, undefined, [sunbeam_js:new_object([
        {<<"init">>, FastInit},
        {<<"calls">>, sunbeam_js:new_object([{<<"get">>, FastGet}, {<<"inc">>, FastInc}])},
        {<<"casts">>, sunbeam_js:new_object([{<<"reset">>, FastReset}])}
    ])]),
    CRef = js_call(DefObj, <<"startLink">>, [10]),
    CPid = sunbeam_js:get_prop(CRef, <<"pid">>),
    ?assertEqual(15, js_call(CRef, <<"inc">>, [5])),
    js_call(CRef, <<"reset">>, []),
    ?assertEqual(0, js_call(CRef, <<"get">>, [])),
    ?assertMatch([{CPid, #{mod := ?MODULE}}], ets:lookup(sunbeam_gs_registry, CPid)),
    js_call(CRef, <<"stop">>, []),

    %% 2. GenServer factory function as {ts_fast_fn, ...}
    FastFactory = {ts_fast_fn, direct0, fun() ->
        sunbeam_js:new_object([
            {<<"init">>, {ts_fast_fn, direct1, fun(X) -> X end, <<"init">>, 1}},
            {<<"handleCall">>, {ts_fast_fn, direct3, fun(Msg, _From, S) ->
                sunbeam_js:new_array([S + Msg, S + Msg])
            end, <<"handleCall">>, 3}}
        ])
    end, <<"factory">>, 0},
    FRef = js_call(GS, <<"start">>, [FastFactory, 100]),
    ?assertEqual(107, js_call(FRef, <<"call">>, [7])),
    js_call(FRef, <<"stop">>, []),

    %% 3. Agent with {ts_fast_fn, ...} callbacks
    Ag = js_call(Agent, <<"startLink">>, [{ts_fast_fn, direct0, fun() -> 5 end, <<"init">>, 0}]),
    ?assertEqual(5, js_call(Ag, <<"get">>, [{ts_fast_fn, direct1, fun(S) -> S end, <<"get">>, 1}])),
    js_call(Ag, <<"update">>, [{ts_fast_fn, direct1, fun(S) -> S + 3 end, <<"upd">>, 1}]),
    ?assertEqual(8, js_call(Ag, <<"getAndUpdate">>, [
        {ts_fast_fn, direct1, fun(S) -> sunbeam_js:new_array([S, S * 2]) end, <<"gau">>, 1}
    ])),
    js_call(Ag, <<"cast">>, [{ts_fast_fn, direct1, fun(S) -> S + 1 end, <<"cast">>, 1}]),
    ?assertEqual(17, js_call(Ag, <<"get">>, [{ts_fast_fn, direct1, fun(S) -> S end, <<"get">>, 1}])),
    js_call(Ag, <<"stop">>, []),

    %% 4. Task (async, asyncStream, parallel, race) with {ts_fast_fn, ...}
    T = js_call(Task, <<"async">>, [{ts_fast_fn, direct0, fun() -> 99 end, <<"t">>, 0}]),
    ?assertEqual(99, js_call(T, <<"await">>, [])),
    StreamRes = sunbeam_js:array_to_list(js_call(Task, <<"asyncStream">>, [
        sunbeam_js:new_array([1, 2, 3]),
        {ts_fast_fn, direct1, fun(X) -> X * 10 end, <<"m">>, 1}
    ])),
    ?assertEqual([10, 20, 30], StreamRes),
    ParRes = sunbeam_js:array_to_list(js_call(Task, <<"parallel">>, [sunbeam_js:new_array([
        {ts_fast_fn, direct0, fun() -> <<"x">> end, <<"p1">>, 0},
        {ts_fast_fn, direct0, fun() -> <<"y">> end, <<"p2">>, 0}
    ])])),
    ?assertEqual([<<"x">>, <<"y">>], ParRes),
    RaceRes = js_call(Task, <<"race">>, [sunbeam_js:new_array([
        {ts_fast_fn, direct0, fun() -> <<"win">> end, <<"r1">>, 0}
    ])]),
    ?assertEqual(<<"win">>, RaceRes),

    %% 5. Supervisor custom childSpec with {ts_fast_fn, ...} start callback
    CustomSpec = sunbeam_js:new_object([
        {<<"id">>, <<"fast_custom_child">>},
        {<<"start">>, {ts_fast_fn, direct0, fun() ->
            js_call(GS, <<"startLink">>, [FastFactory, 200])
        end, <<"start">>, 0}}
    ]),
    SupRef = js_call(Sup, <<"startLink">>, [sunbeam_js:new_object([
        {<<"children">>, sunbeam_js:new_array([CustomSpec])}
    ])]),
    ?assertEqual(1, sunbeam_js:get_prop(js_call(SupRef, <<"countChildren">>, []), <<"active">>)),
    js_call(SupRef, <<"stop">>, []),

    %% 6. Cluster.onNodeUp / onNodeDown & Application.stop with {ts_fast_fn, ...}
    Unsub = js_call(Cluster, <<"onNodeUp">>, [{ts_fast_fn, direct1, fun(_N) -> undefined end, <<"cb">>, 1}]),
    sunbeam_rt:call(Unsub, undefined, []),
    StopFlag = sunbeam_rt:cell_new(false),
    FakeApp = sunbeam_js:new_object([
        {<<"stop">>, {ts_fast_fn, direct0, fun() -> sunbeam_rt:cell_set(StopFlag, true) end, <<"stop">>, 0}}
    ]),
    js_call(App, <<"stop">>, [FakeApp]),
    ?assertEqual(true, sunbeam_rt:cell_get(StopFlag)).

gc_preserves_gen_server_state_and_no_gs_from_leak_test() ->
    setup(),
    sunbeam_rt:mark_server_started(),
    sunbeam_gc:set_enabled(false),

    Sun = sunbeam_rt:import_sunbeam(<<"sunbeam">>),
    GS = sunbeam_js:get_prop(Sun, <<"GenServer">>),
    Handler = sunbeam_js:new_object([
        {<<"init">>, sunbeam_rt:make_native_fn(fun(_, Args) ->
            InitVal = sunbeam_rt:arg_at(Args, 0),
            sunbeam_js:new_object([{<<"items">>, sunbeam_js:new_array([InitVal])}])
        end, <<"init">>, 1)},
        {<<"handleCall">>, sunbeam_rt:make_native_fn(fun(_, Args) ->
            Msg = sunbeam_rt:arg_at(Args, 0),
            StateObj = sunbeam_rt:arg_at(Args, 2),
            Arr = sunbeam_js:get_prop(StateObj, <<"items">>),
            case Msg of
                <<"get">> ->
                    sunbeam_js:new_array([sunbeam_js:array_len(Arr), StateObj]);
                _ ->
                    %% Allocate temporary dead object on every call + append to live state
                    _ = sunbeam_js:new_object([{<<"tmp">>, Msg}]),
                    sunbeam_js:array_push(Arr, Msg),
                    sunbeam_js:new_array([sunbeam_js:array_len(Arr), StateObj])
            end
        end, <<"handleCall">>, 3)}
    ]),
    SrvRef = js_call(GS, <<"startLink">>, [Handler, <<"boot">>]),
    sunbeam_rt:set_global(<<"__gc_gs_ref">>, SrvRef),

    MetaBefore = ets:info(sunbeam_std_meta, size),
    lists:foreach(
        fun(I) ->
            Len = js_call(SrvRef, <<"call">>, [sunbeam_js:new_object([{<<"n">>, I}])]),
            ?assertEqual(I + 1, Len)
        end,
        lists:seq(1, 50)
    ),
    %% Synchronous handleCall MUST clean up {gs_from, Id} so sunbeam_std_meta never leaks!
    ?assertEqual(MetaBefore, ets:info(sunbeam_std_meta, size)),

    %% Allocate extra dead objects and run GC while GenServer is alive!
    lists:foreach(fun(I) -> _ = sunbeam_js:new_object([{<<"dead">>, I}]) end, lists:seq(1, 200)),
    GcRes = sunbeam_gc:collect(),
    ?assertEqual(true, maps:get(ok, GcRes)),
    ?assert(maps:get(freed_heap, GcRes) >= 200),

    %% GenServer state MUST be 100% intact after GC!
    ?assertEqual(51, js_call(SrvRef, <<"call">>, [<<"get">>])),
    js_call(SrvRef, <<"stop">>, []),
    sunbeam_rt:reset().
