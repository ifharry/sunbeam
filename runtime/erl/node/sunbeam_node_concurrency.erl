%%%-------------------------------------------------------------------
%%% @doc Node.js concurrency & instrumentation modules for sunbeam:
%%%   - worker_threads (backed by real BEAM processes!)
%%%   - async_hooks (AsyncLocalStorage, AsyncResource)
%%%   - perf_hooks (performance, PerformanceObserver)
%%%   - diagnostics_channel (Channel, TracingChannel)
%%%   - cluster
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_concurrency).

-export([
    worker_threads_exports/0,
    cluster_exports/0,
    async_hooks_exports/0,
    perf_hooks_exports/0,
    diagnostics_channel_exports/0,
    performance_object/0,
    message_channel_ctor/0,
    message_port_ctor/0
]).

-define(H, sunbeam_node_helpers).
-define(SHARE_ENV_SYM, {ts_sym, {global, <<"nodejs.worker_threads.SHARE_ENV">>}, <<"nodejs.worker_threads.SHARE_ENV">>}).

%%====================================================================
%% 1. worker_threads (Real BEAM Processes)
%%====================================================================

worker_threads_exports() ->
    ensure_port_q(),
    PortCtor = message_port_ctor(),
    ChannelCtor = message_channel_ctor(PortCtor),
    WorkerCtor = make_worker_ctor(PortCtor),
    BroadcastCtor = make_broadcast_channel_ctor(),
    Mod = ?H:make_module([
        {<<"MessagePort">>, PortCtor},
        {<<"MessageChannel">>, ChannelCtor},
        {<<"Worker">>, WorkerCtor},
        {<<"BroadcastChannel">>, BroadcastCtor},
        {<<"SHARE_ENV">>, ?SHARE_ENV_SYM},
        {<<"receiveMessageOnPort">>, ?H:fn(fun wt_receive_message_on_port/2, <<"receiveMessageOnPort">>, 1)},
        {<<"setEnvironmentData">>, ?H:fn(fun wt_set_env_data/2, <<"setEnvironmentData">>, 2)},
        {<<"getEnvironmentData">>, ?H:fn(fun wt_get_env_data/2, <<"getEnvironmentData">>, 1)},
        {<<"markAsUntransferable">>, ?H:fn(fun(_, _) -> undefined end, <<"markAsUntransferable">>, 1)},
        {<<"isMarkedAsUntransferable">>, ?H:fn(fun(_, _) -> false end, <<"isMarkedAsUntransferable">>, 1)},
        {<<"moveMessagePortToContext">>, ?H:fn(fun(_, Args) -> ?H:arg(Args, 0) end, <<"moveMessagePortToContext">>, 2)},
        {<<"resourceLimits">>, ?H:new_obj()}
    ]),
    %% Dynamic getters reading current BEAM process context (propagated via sunbeam_rt ALS!)
    ?H:getter(Mod, <<"isMainThread">>, fun(_, _) ->
        case sunbeam_rt:als_get({sunbeam_als, sunbeam_worker_ctx}) of
            #{is_main := false} -> false;
            _ ->
                case erlang:get(sunbeam_worker_is_main) of
                    false -> false;
                    _ -> true
                end
        end
    end),
    ?H:getter(Mod, <<"parentPort">>, fun(_, _) ->
        case sunbeam_rt:als_get({sunbeam_als, sunbeam_worker_ctx}) of
            #{parent_port := P} -> P;
            _ ->
                case erlang:get(sunbeam_worker_parent_port) of
                    undefined -> null;
                    P -> P
                end
        end
    end),
    ?H:getter(Mod, <<"workerData">>, fun(_, _) ->
        case sunbeam_rt:als_get({sunbeam_als, sunbeam_worker_ctx}) of
            #{data := D} -> D;
            _ ->
                case erlang:get(sunbeam_worker_data) of
                    undefined -> null;
                    D -> D
                end
        end
    end),
    ?H:getter(Mod, <<"threadId">>, fun(_, _) ->
        case sunbeam_rt:als_get({sunbeam_als, sunbeam_worker_ctx}) of
            #{thread_id := Id} -> Id;
            _ ->
                case erlang:get(sunbeam_worker_thread_id) of
                    undefined -> 0;
                    Id -> Id
                end
        end
    end),
    ?H:getter(Mod, <<"threadName">>, fun(_, _) ->
        case sunbeam_rt:als_get({sunbeam_als, sunbeam_worker_ctx}) of
            #{thread_name := N} -> N;
            _ ->
                case erlang:get(sunbeam_worker_thread_name) of
                    undefined -> <<>>;
                    N -> N
                end
        end
    end),
    Mod.

current_worker_pid() ->
    case sunbeam_rt:als_get({sunbeam_als, sunbeam_worker_ctx}) of
        #{worker_pid := Pid} when is_pid(Pid) -> Pid;
        _ -> undefined
    end.

-define(PORT_Q_TAB, sunbeam_port_q_set).

ensure_port_q() ->
    case ets:whereis(?PORT_Q_TAB) of
        undefined ->
            Self = self(),
            Tag = make_ref(),
            spawn(fun() ->
                try
                    ets:new(?PORT_Q_TAB, [
                        named_table,
                        public,
                        set,
                        {read_concurrency, true},
                        {write_concurrency, true},
                        {decentralized_counters, true}
                    ]),
                    Self ! {Tag, ok},
                    sunbeam_gc:mark_quiescent(undefined),
                    receive stop -> ok end
                catch
                    error:badarg ->
                        Self ! {Tag, ok}
                end
            end),
            receive {Tag, ok} -> ok end;
        _ ->
            ok
    end.

port_q_push(PortId, Flag, Val) ->
    Seq = atomics:add_get(Flag, 4, 1),
    try
        ets:insert(?PORT_Q_TAB, {{PortId, Seq}, Val})
    catch
        error:badarg ->
            ensure_port_q(),
            ets:insert(?PORT_Q_TAB, {{PortId, Seq}, Val})
    end,
    atomics:put(Flag, 2, 1),
    ok.

port_q_take_all(PortId, Flag) ->
    WriteSeq = atomics:get(Flag, 4),
    ReadSeq = atomics:get(Flag, 5),
    case ReadSeq >= WriteSeq of
        true ->
            {[], false};
        false ->
            {Msgs, NewRead, Incomplete} = port_q_take_range(PortId, ReadSeq + 1, WriteSeq, []),
            if NewRead > ReadSeq -> atomics:put(Flag, 5, NewRead); true -> ok end,
            {Msgs, Incomplete}
    end.

port_q_take_range(_PortId, Cur, End, Acc) when Cur > End ->
    {lists:reverse(Acc), End, false};
port_q_take_range(PortId, Cur, End, Acc) ->
    case take_slot_with_retry(PortId, Cur, 4) of
        {ok, Val} ->
            port_q_take_range(PortId, Cur + 1, End, [Val | Acc]);
        missing ->
            {lists:reverse(Acc), Cur - 1, true}
    end.

take_slot_with_retry(PortId, Seq, Retries) ->
    try ets:take(?PORT_Q_TAB, {PortId, Seq}) of
        [{_, Val}] -> {ok, Val};
        [] when Retries > 0 ->
            erlang:yield(),
            take_slot_with_retry(PortId, Seq, Retries - 1);
        [] ->
            missing
    catch
        error:badarg -> missing
    end.

port_q_pop_one(PortId, Flag) ->
    WriteSeq = atomics:get(Flag, 4),
    ReadSeq = atomics:get(Flag, 5),
    case ReadSeq >= WriteSeq of
        true ->
            empty;
        false ->
            Next = ReadSeq + 1,
            case take_slot_with_retry(PortId, Next, 4) of
                {ok, Val} ->
                    atomics:put(Flag, 5, Next),
                    {ok, Val};
                missing ->
                    empty
            end
    end.

port_q_clear(PortId, Flag) ->
    WriteSeq = atomics:get(Flag, 4),
    ReadSeq = atomics:get(Flag, 5),
    if
        WriteSeq > ReadSeq ->
            atomics:put(Flag, 5, WriteSeq),
            try
                lists:foreach(fun(S) -> ets:delete(?PORT_Q_TAB, {PortId, S}) end, lists:seq(ReadSeq + 1, WriteSeq))
            catch
                error:badarg -> ok
            end;
        true ->
            ok
    end,
    ok.

message_port_proto() ->
    case ?H:pt_get(proto_message_port) of
        undefined ->
            Ctor = message_port_ctor(),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_message_port, Proto),
            Proto;
        Cached ->
            Cached
    end.

message_port_ctor() ->
    case ?H:pt_get(ctor_message_port) of
        undefined ->
            EE = sunbeam_node_events:event_emitter_ctor(),
            Cls = ?H:ctor(<<"MessagePort">>, fun(This, _Args) ->
                PortId = erlang:unique_integer([positive]),
                ?H:obj_state_put(msg_port, This, #{
                    id => PortId,
                    peer => undefined,
                    closed => false,
                    started => true,
                    drain_flag => atomics:new(5, [{signed, false}]),
                    worker_pid => current_worker_pid(),
                    ref_handle => undefined
                }),
                This
            end, EE),

            OnMethod = fun(Self, Args) ->
                Ev = ?H:arg(Args, 0),
                Fn = ?H:arg(Args, 1),
                Res = sunbeam_node_events:add_listener(Self, Ev, Fn),
                case Ev of
                    <<"message">> ->
                        erlang:put({wt_port_has_listener, Self}, true),
                        ensure_parent_port_msg_state(Self),
                        schedule_port_drain(Self);
                    _ -> ok
                end,
                Res
            end,
            ?H:method(Cls, <<"on">>, OnMethod),
            ?H:method(Cls, <<"addListener">>, OnMethod),
            ?H:method(Cls, <<"once">>, fun(Self, Args) ->
                Ev = ?H:arg(Args, 0),
                Fn = ?H:arg(Args, 1),
                Res = sunbeam_node_events:add_once_listener(Self, Ev, Fn),
                case Ev of
                    <<"message">> ->
                        erlang:put({wt_port_has_listener, Self}, true),
                        ensure_parent_port_msg_state(Self),
                        schedule_port_drain(Self);
                    _ -> ok
                end,
                Res
            end),

            ?H:method(Cls, <<"postMessage">>, fun(This, Args) ->
                Val = ?H:arg(Args, 0),
                port_post_message(This, Val),
                undefined
            end),

            ?H:method(Cls, <<"close">>, fun(This, Args) ->
                ensure_parent_port_msg_state(This),
                Cb = ?H:arg(Args, 0),
                msg_port_close(This),
                case ?H:is_callable(Cb) of
                    true -> ?H:call(Cb, This, []);
                    false -> ok
                end,
                undefined
            end),

            ?H:method(Cls, <<"start">>, fun(This, _Args) ->
                ensure_parent_port_msg_state(This),
                case ?H:obj_state_get(msg_port, This) of
                    St when is_map(St) ->
                        ?H:obj_state_put(msg_port, This, St#{started => true}),
                        schedule_port_drain(This);
                    _ -> ok
                end,
                undefined
            end),

            ?H:method(Cls, <<"ref">>, fun(This, _Args) ->
                ensure_parent_port_msg_state(This),
                case ?H:obj_state_get(msg_port, This) of
                    #{ref_handle := undefined, closed := false} = St ->
                        RefId = {msg_port, erlang:unique_integer([positive])},
                        loop_add_ref(RefId),
                        ?H:obj_state_put(msg_port, This, St#{ref_handle => RefId});
                    _ -> ok
                end,
                This
            end),

            ?H:method(Cls, <<"unref">>, fun(This, _Args) ->
                ensure_parent_port_msg_state(This),
                case ?H:obj_state_get(msg_port, This) of
                    #{ref_handle := RefId} = St when RefId =/= undefined ->
                        loop_remove_ref(RefId),
                        ?H:obj_state_put(msg_port, This, St#{ref_handle => undefined});
                    _ -> ok
                end,
                This
            end),

            ?H:pt_put(proto_message_port, ?H:get(Cls, <<"prototype">>)),
            ?H:pt_put(ctor_message_port, Cls),
            Cls;
        Cached ->
            Cached
    end.

message_channel_ctor() ->
    message_channel_ctor(message_port_ctor()).

message_channel_ctor(PortCtor) ->
    case ?H:pt_get(ctor_message_channel) of
        undefined ->
            Cls = ?H:ctor(<<"MessageChannel">>, fun(This, _Args) ->
                P1 = ?H:construct(PortCtor, []),
                P2 = ?H:construct(PortCtor, []),
                link_ports(P1, P2),
                ?H:set(This, <<"port1">>, P1),
                ?H:set(This, <<"port2">>, P2),
                This
            end, undefined),
            ?H:pt_put(ctor_message_channel, Cls),
            Cls;
        Cached ->
            Cached
    end.

link_ports(P1, P2) ->
    St1 = ?H:obj_state_get(msg_port, P1, #{}),
    St2 = ?H:obj_state_get(msg_port, P2, #{}),
    ?H:obj_state_put(msg_port, P1, St1#{peer => P2}),
    ?H:obj_state_put(msg_port, P2, St2#{peer => P1}),
    ok.

port_post_message(Port, Val) ->
    case erlang:get({wt_peer_fast, Port}) of
        {worker_peer, Peer, WPid} ->
            WPid ! {sunbeam_port_val, Peer, Val},
            ok;
        {main_peer, Peer, PeerId, Flag} ->
            port_q_push(PeerId, Flag, Val),
            schedule_drain_atomic(Peer, PeerId, Flag);
        undefined ->
            case ?H:obj_state_get(msg_port, Port) of
                #{closed := false, peer := Peer} when Peer =/= undefined ->
                    case ?H:obj_state_get(msg_port, Peer) of
                        #{closed := false, worker_pid := WPid} when is_pid(WPid) ->
                            erlang:put({wt_peer_fast, Port}, {worker_peer, Peer, WPid}),
                            WPid ! {sunbeam_port_val, Peer, Val},
                            ok;
                        #{closed := false, id := PeerId, started := true, drain_flag := Flag} ->
                            erlang:put({wt_peer_fast, Port}, {main_peer, Peer, PeerId, Flag}),
                            port_q_push(PeerId, Flag, Val),
                            schedule_drain_atomic(Peer, PeerId, Flag);
                        #{closed := false, id := PeerId, started := false, drain_flag := Flag} ->
                            port_q_push(PeerId, Flag, Val),
                            ok;
                        _ -> ok
                    end;
                _ -> ok
            end
    end.

msg_port_close(Port) ->
    erlang:erase({wt_peer_fast, Port}),
    erlang:erase({wt_drain_flag, Port}),
    erlang:erase({wt_msg_fn, Port}),
    case ?H:obj_state_get(msg_port, Port) of
        #{closed := false, id := PortId, drain_flag := Flag} = St ->
            atomics:put(Flag, 3, 1),
            case maps:get(peer, St, undefined) of
                undefined -> ok;
                Peer -> erlang:erase({wt_peer_fast, Peer})
            end,
            case maps:get(ref_handle, St, undefined) of
                undefined -> ok;
                RefId -> loop_remove_ref(RefId)
            end,
            ?H:obj_state_put(msg_port, Port, St#{closed => true, ref_handle => undefined}),
            port_q_clear(PortId, Flag),
            case maps:get(worker_pid, St, undefined) of
                Pid when is_pid(Pid) -> Pid ! {sunbeam_port_closed, Port};
                _ -> ok
            end,
            sunbeam_node_events:emit(Port, <<"close">>, []),
            case ?H:obj_state_get(ee_state, Port) of
                #{listeners := LMap, order := Ord} = EESt ->
                    ?H:obj_state_put(ee_state, Port, EESt#{
                        listeners => maps:remove(<<"message">>, LMap),
                        order => lists:delete(<<"message">>, Ord)
                    });
                _ -> ok
            end;
        _ -> ok
    end.

schedule_drain_atomic(Port, PortId, Flag) ->
    case atomics:compare_exchange(Flag, 1, 0, 1) of
        ok ->
            loop_post_callback(fun() -> drain_port_queue_fast(Port, PortId, Flag) end);
        _ ->
            ok
    end.

schedule_port_drain(Port) ->
    case ?H:obj_state_get(msg_port, Port) of
        #{closed := false, worker_pid := WPid} when is_pid(WPid) ->
            WPid ! {sunbeam_port_msg, Port},
            ok;
        #{closed := false, id := PortId, started := true, drain_flag := Flag} ->
            case atomics:get(Flag, 2) of
                0 -> ok;
                _ -> schedule_drain_atomic(Port, PortId, Flag)
            end;
        _ -> ok
    end.

drain_port_queue(Port) ->
    case ?H:obj_state_get(msg_port, Port) of
        #{closed := false, id := PortId, drain_flag := Flag} ->
            drain_port_queue_fast(Port, PortId, Flag);
        _ -> ok
    end.

drain_port_queue_fast(Port, PortId, Flag) ->
    case atomics:get(Flag, 3) of
        1 -> ok;
        _ ->
            _ = atomics:exchange(Flag, 1, 0),
            _ = atomics:exchange(Flag, 2, 0),
            Ver = sunbeam_node_events:mut_version(),
            Incomplete = case erlang:get({wt_msg_fn, Port}) of
                {Ver, Inv} ->
                    {Msgs, Inc} = port_q_take_all(PortId, Flag),
                    dispatch_port_batch_fast(Port, Inv, Msgs),
                    Inc;
                _ ->
                    case ?H:obj_state_get(ee_state, Port) of
                        #{listeners := #{<<"message">> := [{Fn, false}]}} ->
                            case get_own_onmessage(Port) of
                                undefined ->
                                    Inv = sunbeam_node_events:resolve_invoker(Fn),
                                    erlang:put({wt_msg_fn, Port}, {Ver, Inv}),
                                    {Msgs, Inc} = port_q_take_all(PortId, Flag),
                                    dispatch_port_batch_fast(Port, Inv, Msgs),
                                    Inc;
                                OnMsgFn ->
                                    {Msgs, Inc} = port_q_take_all(PortId, Flag),
                                    dispatch_port_batch_with_onmsg(Port, OnMsgFn, Msgs),
                                    Inc
                            end;
                        #{listeners := #{<<"message">> := [_ | _]}} ->
                            {Msgs, Inc} = port_q_take_all(PortId, Flag),
                            dispatch_port_batch(Port, Msgs),
                            Inc;
                        _ ->
                            case get_own_onmessage(Port) of
                                undefined -> false;
                                OnMsgFn ->
                                    {Msgs, Inc} = port_q_take_all(PortId, Flag),
                                    dispatch_port_batch_with_onmsg(Port, OnMsgFn, Msgs),
                                    Inc
                            end
                    end
            end,
            case Incomplete of
                true ->
                    atomics:put(Flag, 2, 1),
                    schedule_drain_atomic(Port, PortId, Flag);
                false ->
                    ok
            end
    end.

dispatch_port_batch_fast(_Port, _Inv, []) -> ok;
dispatch_port_batch_fast(Port, Inv, [Msg | Rest]) ->
    sunbeam_node_events:invoke_fast(Inv, Port, [Msg]),
    dispatch_port_batch_fast(Port, Inv, Rest).

dispatch_port_batch_with_onmsg(_Port, _OnMsgFn, []) -> ok;
dispatch_port_batch_with_onmsg(Port, OnMsgFn, [Msg | Rest]) ->
    Evt = ?H:new_obj([{<<"data">>, Msg}]),
    ?H:call(OnMsgFn, Port, [Evt]),
    sunbeam_node_events:emit(Port, <<"message">>, [Msg]),
    dispatch_port_batch_with_onmsg(Port, OnMsgFn, Rest).

get_own_onmessage({ts_obj, Ref}) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{props := #{<<"onmessage">> := {v, Fn}}} when element(1, Fn) =:= ts_fn; element(1, Fn) =:= ts_fast_fn ->
            Fn;
        _ ->
            undefined
    end;
get_own_onmessage(_) ->
    undefined.

dispatch_port_batch(_Port, []) -> ok;
dispatch_port_batch(Port, [Msg | Rest]) ->
    dispatch_port_message(Port, Msg),
    dispatch_port_batch(Port, Rest).

has_message_listeners(Port) ->
    case ?H:obj_state_get(ee_state, Port) of
        #{listeners := #{<<"message">> := [_ | _]}} -> true;
        _ -> get_own_onmessage(Port) =/= undefined
    end.

dispatch_port_message(Port, Msg) ->
    case get_own_onmessage(Port) of
        undefined -> ok;
        Fn ->
            Evt = ?H:new_obj([{<<"data">>, Msg}]),
            ?H:call(Fn, Port, [Evt])
    end,
    sunbeam_node_events:emit(Port, <<"message">>, [Msg]),
    ok.

wt_receive_message_on_port(_This, Args) ->
    Port = ?H:arg(Args, 0),
    case ?H:obj_state_get(msg_port, Port) of
        #{id := PortId, drain_flag := Flag} ->
            case port_q_pop_one(PortId, Flag) of
                {ok, Msg} -> ?H:new_obj([{<<"message">>, Msg}]);
                empty -> undefined
            end;
        _ ->
            undefined
    end.

wt_set_env_data(_This, Args) ->
    Key = ?H:arg(Args, 0),
    Val = ?H:arg(Args, 1),
    EnvMap = ?H:state_get(wt_env_data, #{}),
    NewMap = case Val of
        undefined -> maps:remove(Key, EnvMap);
        _ -> EnvMap#{Key => Val}
    end,
    ?H:state_put(wt_env_data, NewMap),
    undefined.

wt_get_env_data(_This, Args) ->
    Key = ?H:arg(Args, 0),
    EnvMap = ?H:state_get(wt_env_data, #{}),
    maps:get(Key, EnvMap, undefined).

%%====================================================================
%% Worker Class (Real BEAM Process per Worker)
%%====================================================================

make_worker_ctor(_PortCtor) ->
    EE = sunbeam_node_events:event_emitter_ctor(),
    Cls = ?H:ctor(<<"Worker">>, fun(This, Args) ->
        Script = ?H:arg(Args, 0),
        Opts = ?H:arg(Args, 1),
        {IsEval, WorkerData, ThreadName} = case Opts of
            undefined -> {false, undefined, <<>>};
            null -> {false, undefined, <<>>};
            {ts_obj, OptsRef} ->
                case sunbeam_js:get_heap(OptsRef) of
                    #{props := OptsProps} ->
                        Ev = case maps:find(<<"eval">>, OptsProps) of
                            {ok, {v, V}} -> ?H:to_bool(V);
                            _ -> false
                        end,
                        WD = case maps:find(<<"workerData">>, OptsProps) of
                            {ok, {v, V2}} -> V2;
                            {ok, _} -> ?H:get(Opts, <<"workerData">>);
                            error -> undefined
                        end,
                        validate_cloneable_fast(WD),
                        TN = case maps:find(<<"name">>, OptsProps) of
                            {ok, {v, undefined}} -> <<>>;
                            {ok, {v, N}} when is_binary(N) -> N;
                            {ok, {v, N}} -> ?H:to_bin(N);
                            _ -> <<>>
                        end,
                        {Ev, WD, TN};
                    _ ->
                        Ev = ?H:to_bool(?H:get(Opts, <<"eval">>, false)),
                        WD = ?H:get(Opts, <<"workerData">>),
                        validate_cloneable_fast(WD),
                        TN = case ?H:get(Opts, <<"name">>) of
                            undefined -> <<>>;
                            N -> ?H:to_bin(N)
                        end,
                        {Ev, WD, TN}
                end;
            _ ->
                Ev = ?H:to_bool(?H:get(Opts, <<"eval">>, false)),
                WD = ?H:get(Opts, <<"workerData">>),
                validate_cloneable_fast(WD),
                TN = case ?H:get(Opts, <<"name">>) of
                    undefined -> <<>>;
                    N -> ?H:to_bin(N)
                end,
                {Ev, WD, TN}
        end,
        ThreadId = next_thread_id(),
        case ThreadName of
            <<>> -> ?H:set_props(This, [{<<"threadId">>, ThreadId}]);
            _ -> ?H:set_props(This, [{<<"threadId">>, ThreadId}, {<<"threadName">>, ThreadName}])
        end,

        %% Defer ParentPort creation & msg_port init to the spawned worker BEAM process
        %% so 512/1024 workers initialize across all 16 cores with minimal main-thread ETS ops.
        %% Merge worker_state into msg_port (1 ETS insert BEFORE spawn, 0 races!).
        WorkerPortId = erlang:unique_integer([positive]),
        DrainFlag = atomics:new(5, [{signed, false}]),
        ExitedFlag = atomics:new(2, [{signed, false}]),
        RefId = {worker, ThreadId},
        loop_add_ref(RefId),

        ?H:obj_state_put(msg_port, This, #{
            id => WorkerPortId,
            peer => undefined,
            closed => false,
            started => true,
            drain_flag => DrainFlag,
            worker_pid => undefined,
            ref_handle => undefined,
            thread_id => ThreadId,
            thread_name => ThreadName,
            ref_id => RefId,
            exited_flag => ExitedFlag,
            terminate_resolvers => []
        }),
        erlang:put({wt_drain_flag, This}, {WorkerPortId, DrainFlag}),

        SelfWorker = This,
        sunbeam_rt:escape_req_arena(),
        Pid = spawn(fun() ->
            run_worker_process(SelfWorker, WorkerPortId, DrainFlag, RefId, ExitedFlag, ThreadId, ThreadName, Script, IsEval, WorkerData)
        end),
        erlang:put({wt_peer_fast, This}, {worker_main_pid, Pid}),
        ?H:obj_state_put(worker_pid, This, Pid),
        This
    end, EE),
    WProto = ?H:get(Cls, <<"prototype">>),
    ?H:set_props(WProto, [
        {<<"threadName">>, <<>>},
        {<<"stdin">>, null},
        {<<"stdout">>, null},
        {<<"stderr">>, null}
    ]),

    OnMethod = fun(Self, Args) ->
        Ev = ?H:arg(Args, 0),
        Fn = ?H:arg(Args, 1),
        Res = sunbeam_node_events:add_listener(Self, Ev, Fn),
        case Ev of
            <<"message">> ->
                case erlang:get({wt_drain_flag, Self}) of
                    {PortId, Flag} ->
                        case atomics:get(Flag, 2) of
                            0 -> ok;
                            _ -> schedule_drain_atomic(Self, PortId, Flag)
                        end;
                    undefined ->
                        schedule_port_drain(Self)
                end;
            <<"online">> ->
                case erlang:put({wt_online_posted, Self}, true) of
                    undefined ->
                        loop_post_callback(fun() ->
                            sunbeam_node_events:emit(Self, <<"online">>, [])
                        end);
                    _ -> ok
                end;
            _ -> ok
        end,
        Res
    end,
    ?H:method(Cls, <<"on">>, OnMethod),
    ?H:method(Cls, <<"addListener">>, OnMethod),
    ?H:method(Cls, <<"once">>, fun(Self, Args) ->
        Ev = ?H:arg(Args, 0),
        Fn = ?H:arg(Args, 1),
        Res = sunbeam_node_events:add_once_listener(Self, Ev, Fn),
        case Ev of
            <<"message">> ->
                case erlang:get({wt_drain_flag, Self}) of
                    {PortId, Flag} ->
                        case atomics:get(Flag, 2) of
                            0 -> ok;
                            _ -> schedule_drain_atomic(Self, PortId, Flag)
                        end;
                    undefined ->
                        schedule_port_drain(Self)
                end;
            <<"online">> ->
                case erlang:put({wt_online_posted, Self}, true) of
                    undefined ->
                        loop_post_callback(fun() ->
                            sunbeam_node_events:emit(Self, <<"online">>, [])
                        end);
                    _ -> ok
                end;
            _ -> ok
        end,
        Res
    end),

    ?H:method(Cls, <<"postMessage">>, fun(This, Args) ->
        Val = ?H:arg(Args, 0),
        case erlang:get({wt_peer_fast, This}) of
            {worker_main_pid, WPid} ->
                WPid ! {sunbeam_worker_main_msg, Val},
                undefined;
            _ ->
                case ?H:obj_state_get(worker_pid, This) of
                    WPid when is_pid(WPid) ->
                        erlang:put({wt_peer_fast, This}, {worker_main_pid, WPid}),
                        WPid ! {sunbeam_worker_main_msg, Val},
                        undefined;
                    _ ->
                        port_post_message(This, Val),
                        undefined
                end
        end
    end),

    ?H:method(Cls, <<"terminate">>, fun(This, _Args) ->
        {Prom, Resolve, _Reject} = ?H:make_deferred(),
        case ?H:obj_state_get(msg_port, This) of
            #{exited_flag := ExitedFlag, terminate_resolvers := ResList} = WSt ->
                case atomics:get(ExitedFlag, 1) of
                    1 ->
                        Resolve(0);
                    _ ->
                        atomics:put(ExitedFlag, 2, 1),
                        ?H:obj_state_put(msg_port, This, WSt#{terminate_resolvers => [Resolve | ResList]}),
                        Pid = ?H:obj_state_get(worker_pid, This),
                        case is_pid(Pid) andalso is_process_alive(Pid) of
                            true ->
                                Pid ! sunbeam_worker_terminate;
                            false ->
                                finish_worker(This, 0, undefined)
                        end
                end;
            _ ->
                Resolve(0)
        end,
        Prom
    end),

    ?H:method(Cls, <<"ref">>, fun(This, _Args) ->
        case ?H:obj_state_get(msg_port, This) of
            #{exited_flag := ExitedFlag, ref_id := RefId} ->
                case atomics:get(ExitedFlag, 1) of
                    0 -> loop_add_ref(RefId);
                    _ -> ok
                end;
            _ -> ok
        end,
        This
    end),

    ?H:method(Cls, <<"unref">>, fun(This, _Args) ->
        case ?H:obj_state_get(msg_port, This) of
            #{ref_id := RefId} -> loop_remove_ref(RefId);
            _ -> ok
        end,
        This
    end),

    Cls.

validate_cloneable_fast(V) when is_integer(V); is_float(V); is_binary(V); is_boolean(V); V =:= undefined; V =:= null ->
    ok;
validate_cloneable_fast({ts_obj, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{props := Props} ->
            validate_flat_props(maps:iterator(Props), Ref);
        _ -> ok
    end;
validate_cloneable_fast(Other) ->
    validate_cloneable(Other, #{}).

validate_flat_props(Iter, RootRef) ->
    case maps:next(Iter) of
        none -> ok;
        {_K, {v, Val}, Next} when is_integer(Val); is_float(Val); is_binary(Val); is_boolean(Val); Val =:= undefined; Val =:= null ->
            validate_flat_props(Next, RootRef);
        {_K, {v, Val}, Next} ->
            validate_cloneable(Val, #{RootRef => true}),
            validate_flat_props(Next, RootRef);
        {_K, {desc, #{value := Val}}, Next} ->
            validate_cloneable(Val, #{RootRef => true}),
            validate_flat_props(Next, RootRef);
        {_K, _, Next} ->
            validate_flat_props(Next, RootRef)
    end.

validate_cloneable({ts_fn, _}, _Visited) ->
    throw_data_clone_error();
validate_cloneable({ts_fast_fn, _, _, _, _}, _Visited) ->
    throw_data_clone_error();
validate_cloneable({ts_sym, _, _}, _Visited) ->
    throw_data_clone_error();
validate_cloneable({ts_promise, _}, _Visited) ->
    throw_data_clone_error();
validate_cloneable({ts_proxy, _}, _Visited) ->
    throw_data_clone_error();
validate_cloneable({ts_arr, Ref} = Arr, Visited) ->
    case maps:is_key(Ref, Visited) of
        true -> ok;
        false ->
            V2 = Visited#{Ref => true},
            lists:foreach(fun(E) -> validate_cloneable(E, V2) end, ?H:arr_to_list(Arr))
    end;
validate_cloneable({ts_obj, Ref}, Visited) ->
    case maps:is_key(Ref, Visited) of
        true -> ok;
        false ->
            V2 = Visited#{Ref => true},
            case sunbeam_js:get_heap(Ref) of
                #{props := Props} ->
                    maps:foreach(fun
                        (_K, {v, Val}) -> validate_cloneable(Val, V2);
                        (_K, {desc, #{value := Val}}) -> validate_cloneable(Val, V2);
                        (_K, _) -> ok
                    end, Props);
                _ -> ok
            end
    end;
validate_cloneable(_, _Visited) ->
    ok.

throw_data_clone_error() ->
    Err = ?H:make_error(<<"DataCloneError">>, <<"Data cannot be cloned, out of memory or unsupported value.">>),
    ?H:set(Err, <<"code">>, 25),
    sunbeam_rt:throw_js(Err).

next_thread_id() ->
    erlang:unique_integer([positive]).

ensure_parent_port_msg_state(Port) ->
    case erlang:erase({wt_lazy_parent_port, Port}) of
        {WorkerObj, WorkerPid} ->
            ParentPortId = erlang:unique_integer([positive]),
            ?H:obj_state_put(msg_port, Port, #{
                id => ParentPortId,
                peer => WorkerObj,
                closed => false,
                started => true,
                drain_flag => atomics:new(5, [{signed, false}]),
                worker_pid => WorkerPid,
                ref_handle => undefined
            }),
            ok;
        undefined ->
            ok
    end.

run_worker_process(WorkerObj, WorkerPortId, WorkerDrainFlag, RefId, ExitedFlag, ThreadId, ThreadName, Script, IsEval, WorkerData) ->
    %% Zero sunbeam_node_state ETS ops for 1-shot workers!
    %% ParentPort's msg_port is materialized lazily only if on/close/start/ref/unref is called;
    %% parentPort.postMessage uses the pre-primed process-dict peer fast cache.
    ParentPort = ?H:new_obj_proto(message_port_proto(), []),
    erlang:put({wt_lazy_parent_port, ParentPort}, {WorkerObj, self()}),
    erlang:put({wt_peer_fast, ParentPort}, {main_peer, WorkerObj, WorkerPortId, WorkerDrainFlag}),
    WorkerCtx = #{
        is_main => false,
        data => WorkerData,
        parent_port => ParentPort,
        thread_id => ThreadId,
        thread_name => ThreadName,
        worker_pid => self()
    },
    sunbeam_rt:als_put({sunbeam_als, sunbeam_worker_ctx}, WorkerCtx),
    erlang:put(sunbeam_worker_is_main, false),
    erlang:put(sunbeam_worker_data, WorkerData),
    erlang:put(sunbeam_worker_parent_port, ParentPort),
    erlang:put(sunbeam_worker_thread_id, ThreadId),
    erlang:put(sunbeam_worker_thread_name, ThreadName),

    ExecRes = try
        execute_worker_entry(Script, IsEval, ParentPort, WorkerData),
        ok
    catch
        throw:{ts_throw, JsErr} ->
            {error, JsErr};
        Class:Reason:Stack ->
            {error, sunbeam_rt:catch_error(Class, Reason, Stack)}
    end,

    case ExecRes of
        {error, Err} ->
            finish_worker_fast(WorkerObj, WorkerPortId, WorkerDrainFlag, RefId, ExitedFlag, 1, Err);
        ok ->
            %% Fast exit for 1-shot workers: 0 sunbeam_node_state ETS lookups!
            HasListeners = case erlang:get({wt_port_has_listener, ParentPort}) of
                true -> has_message_listeners(ParentPort);
                _ -> get_own_onmessage(ParentPort) =/= undefined
            end,
            case HasListeners of
                false ->
                    finish_worker_fast(WorkerObj, WorkerPortId, WorkerDrainFlag, RefId, ExitedFlag, 0, undefined);
                true ->
                    ensure_parent_port_msg_state(ParentPort),
                    drain_port_queue(ParentPort),
                    worker_idle_check_and_loop(WorkerObj, ParentPort)
            end
    end.

worker_idle_check_and_loop(WorkerObj, ParentPort) ->
    ParentSt = ?H:obj_state_get(msg_port, ParentPort, #{closed => true}),
    Closed = maps:get(closed, ParentSt, true),
    case Closed orelse (not has_message_listeners(ParentPort)) of
        true ->
            finish_worker(WorkerObj, 0, undefined);
        false ->
            worker_idle_loop(WorkerObj, ParentPort)
    end.

worker_idle_loop(WorkerObj, ParentPort) ->
    receive
        {sunbeam_worker_main_msg, Val} ->
            worker_dispatch_port_val(WorkerObj, ParentPort, ParentPort, Val),
            worker_idle_loop(WorkerObj, ParentPort);
        {sunbeam_port_val, TargetPort, Val} ->
            worker_dispatch_port_val(WorkerObj, ParentPort, TargetPort, Val),
            worker_idle_loop(WorkerObj, ParentPort);
        {sunbeam_port_msg, TargetPort} ->
            try
                drain_port_queue(TargetPort)
            catch
                throw:{ts_throw, JsErr} ->
                    finish_worker(WorkerObj, 1, JsErr);
                Class:Reason:Stack ->
                    finish_worker(WorkerObj, 1, sunbeam_rt:catch_error(Class, Reason, Stack))
            end,
            worker_idle_check_and_loop(WorkerObj, ParentPort);
        {sunbeam_port_closed, ParentPort} ->
            finish_worker(WorkerObj, 0, undefined);
        {sunbeam_port_closed, _OtherPort} ->
            worker_idle_loop(WorkerObj, ParentPort);
        sunbeam_worker_terminate ->
            finish_worker(WorkerObj, 1, undefined)
    end.

worker_dispatch_port_val(WorkerObj, _ParentPort, TargetPort, Val) ->
    try
        Ver = sunbeam_node_events:mut_version(),
        case erlang:get({wt_msg_fn, TargetPort}) of
            {Ver, Inv} ->
                sunbeam_node_events:invoke_fast(Inv, TargetPort, [Val]);
            _ ->
                case ?H:obj_state_get(ee_state, TargetPort) of
                    #{listeners := #{<<"message">> := [{Fn, false}]}} ->
                        case get_own_onmessage(TargetPort) of
                            undefined ->
                                Inv = sunbeam_node_events:resolve_invoker(Fn),
                                erlang:put({wt_msg_fn, TargetPort}, {Ver, Inv}),
                                sunbeam_node_events:invoke_fast(Inv, TargetPort, [Val]);
                            OnMsgFn ->
                                Evt = ?H:new_obj([{<<"data">>, Val}]),
                                ?H:call(OnMsgFn, TargetPort, [Evt]),
                                ?H:call(Fn, TargetPort, [Val])
                        end;
                    #{listeners := #{<<"message">> := [_ | _]}} ->
                        dispatch_port_message(TargetPort, Val);
                    _ ->
                        case get_own_onmessage(TargetPort) of
                            undefined ->
                                case ?H:obj_state_get(msg_port, TargetPort) of
                                    #{closed := false, id := TargetId, drain_flag := Flag} ->
                                        port_q_push(TargetId, Flag, Val);
                                    _ -> ok
                                end;
                            OnMsgFn ->
                                Evt = ?H:new_obj([{<<"data">>, Val}]),
                                ?H:call(OnMsgFn, TargetPort, [Evt])
                        end
                end
        end
    catch
        throw:{ts_throw, JsErr} ->
            finish_worker(WorkerObj, 1, JsErr);
        Class:Reason:Stack ->
            finish_worker(WorkerObj, 1, sunbeam_rt:catch_error(Class, Reason, Stack))
    end.

finish_worker(WorkerObj, ExitCode, ErrVal) ->
    case ?H:obj_state_get(msg_port, WorkerObj) of
        #{id := WorkerPortId, drain_flag := WorkerDrainFlag, ref_id := RefId, exited_flag := ExitedFlag} ->
            finish_worker_fast(WorkerObj, WorkerPortId, WorkerDrainFlag, RefId, ExitedFlag, ExitCode, ErrVal);
        _ ->
            ok
    end.

finish_worker_fast(WorkerObj, WorkerPortId, WorkerDrainFlag, RefId, ExitedFlag, ExitCode, ErrVal) ->
    case atomics:compare_exchange(ExitedFlag, 1, 0, 1) of
        ok ->
            loop_post_callback(fun() ->
                %% Guarantee any messages posted before exit are delivered before 'exit'
                case atomics:get(WorkerDrainFlag, 2) of
                    0 -> ok;
                    _ -> drain_port_queue_fast(WorkerObj, WorkerPortId, WorkerDrainFlag)
                end,
                Resolvers = case atomics:get(ExitedFlag, 2) of
                    0 -> [];
                    _ ->
                        case ?H:obj_state_get(msg_port, WorkerObj) of
                            #{terminate_resolvers := Rs} = WSt when Rs =/= [] ->
                                ?H:obj_state_put(msg_port, WorkerObj, WSt#{terminate_resolvers => []}),
                                Rs;
                            _ ->
                                []
                        end
                end,
                erlang:erase({wt_drain_flag, WorkerObj}),
                erlang:erase({wt_peer_fast, WorkerObj}),
                erlang:erase({wt_online_posted, WorkerObj}),
                erlang:erase({wt_msg_fn, WorkerObj}),
                ?H:set(WorkerObj, <<"threadName">>, null),
                case ErrVal of
                    undefined -> ok;
                    _ -> sunbeam_node_events:emit(WorkerObj, <<"error">>, [ErrVal])
                end,
                sunbeam_node_events:emit(WorkerObj, <<"exit">>, [ExitCode]),
                lists:foreach(fun(R) -> R(ExitCode) end, Resolvers),
                loop_remove_ref(RefId)
            end);
        _ ->
            ok
    end.

execute_worker_entry({ts_fn, _} = Fn, _IsEval, _ParentPort, WorkerData) ->
    ?H:call(Fn, undefined, [WorkerData]);
execute_worker_entry({ts_fast_fn, _, _, _, _} = Fn, _IsEval, _ParentPort, WorkerData) ->
    ?H:call(Fn, undefined, [WorkerData]);
execute_worker_entry(CodeBin, true, ParentPort, WorkerData) when is_binary(CodeBin) ->
    Sandbox = ?H:new_obj([
        {<<"parentPort">>, ParentPort},
        {<<"workerData">>, WorkerData},
        {<<"isMainThread">>, false},
        {<<"threadId">>, erlang:get(sunbeam_worker_thread_id)},
        {<<"threadName">>, erlang:get(sunbeam_worker_thread_name)},
        {<<"console">>, sunbeam_node_console:console_object()},
        {<<"require">>, ?H:fn(fun(_, Args) ->
            Spec = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            sunbeam_rt:import_node(Spec)
        end, <<"require">>, 1)}
    ]),
    sunbeam_node_runtime_mods:eval_js(CodeBin, Sandbox);
execute_worker_entry(PathOrMod, false, ParentPort, WorkerData) ->
    RawPath = ?H:to_bin(PathOrMod),
    case ?H:pt_get({worker_mod_cache, RawPath}) of
        ModAtom when is_atom(ModAtom), ModAtom =/= undefined ->
            ModAtom:'__sunbeam_init'();
        _ ->
            PathBin = normalize_worker_path(RawPath),
            case lookup_worker_module(PathBin) of
                {ok, ModAtom} ->
                    case code:ensure_loaded(ModAtom) of
                        {module, ModAtom} ->
                            case erlang:function_exported(ModAtom, '__sunbeam_init', 0) of
                                true ->
                                    ?H:pt_put({worker_mod_cache, RawPath}, ModAtom),
                                    ModAtom:'__sunbeam_init'();
                                false -> execute_worker_file(PathBin, ParentPort, WorkerData)
                            end;
                        _ ->
                            execute_worker_file(PathBin, ParentPort, WorkerData)
                    end;
                undefined ->
                    execute_worker_file(PathBin, ParentPort, WorkerData)
            end
    end.

lookup_worker_module(PathBin) ->
    case sunbeam_rt:get_state({cjs_path_to_mod, PathBin}) of
        {ok, ModAtom} ->
            {ok, ModAtom};
        undefined ->
            case file:get_cwd() of
                {ok, Cwd} ->
                    CwdPrefix = <<(unicode:characters_to_binary(Cwd, utf8))/binary, "/">>,
                    PrefixLen = byte_size(CwdPrefix),
                    case PathBin of
                        <<CwdPrefix:PrefixLen/binary, RelPath/binary>> ->
                            sunbeam_rt:get_state({cjs_path_to_mod, RelPath});
                        _ ->
                            undefined
                    end;
                _ ->
                    undefined
            end
    end.

normalize_worker_path(<<"file://", Rest/binary>>) ->
    %% Strip file:// prefix and decode %20 etc.
    uri_string:percent_decode(Rest);
normalize_worker_path(PathBin) ->
    case PathBin of
        <<"/", _/binary>> -> PathBin;
        _ ->
            case file:get_cwd() of
                {ok, Cwd} ->
                    CwdBin = unicode:characters_to_binary(Cwd, utf8),
                    Joined = filename:join([CwdBin, PathBin]),
                    iolist_to_binary(Joined);
                _ ->
                    PathBin
            end
    end.

execute_worker_file(PathBin, ParentPort, WorkerData) ->
    case file:read_file(PathBin) of
        {ok, CodeBin} ->
            execute_worker_entry(CodeBin, true, ParentPort, WorkerData);
        {error, _} ->
            %% Try loading as compiled BEAM module
            try
                ModAtom = binary_to_existing_atom(PathBin, utf8),
                sunbeam_rt:import_mod(ModAtom)
            catch
                _:_ ->
                    ?H:throw_error(<<"Error">>, <<"Cannot load worker script: ", PathBin/binary>>)
            end
    end.

%%====================================================================
%% BroadcastChannel
%%====================================================================

make_broadcast_channel_ctor() ->
    Cls = ?H:ctor(<<"BroadcastChannel">>, fun(This, Args) ->
        Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        sunbeam_node_events:attach_emitter_methods(This),
        ?H:set(This, <<"name">>, Name),
        ?H:obj_state_put(bc_closed, This, false),
        Members = ?H:state_get({bc_members, Name}, []),
        ?H:state_put({bc_members, Name}, [This | Members]),
        This
    end, undefined),

    ?H:method(Cls, <<"postMessage">>, fun(This, Args) ->
        case ?H:obj_state_get(bc_closed, This, false) of
            true -> ?H:throw_error(<<"Error">>, <<"BroadcastChannel is closed">>);
            false ->
                Msg = ?H:arg(Args, 0),
                Name = ?H:get(This, <<"name">>),
                Members = ?H:state_get({bc_members, Name}, []),
                Targets = [M || M <- Members, M =/= This, ?H:obj_state_get(bc_closed, M, false) =:= false],
                lists:foreach(fun(T) ->
                    loop_post_callback(fun() ->
                        Evt = ?H:new_obj([{<<"data">>, Msg}]),
                        case ?H:get(T, <<"onmessage">>) of
                            Fn when element(1, Fn) =:= ts_fn; element(1, Fn) =:= ts_fast_fn -> ?H:call(Fn, T, [Evt]);
                            _ -> ok
                        end,
                        sunbeam_node_events:emit(T, <<"message">>, [Evt])
                    end)
                end, Targets),
                undefined
        end
    end),

    ?H:method(Cls, <<"close">>, fun(This, _Args) ->
        ?H:obj_state_put(bc_closed, This, true),
        Name = ?H:get(This, <<"name">>),
        Members = ?H:state_get({bc_members, Name}, []),
        ?H:state_put({bc_members, Name}, [M || M <- Members, M =/= This]),
        undefined
    end),

    ?H:method(Cls, <<"ref">>, fun(This, _) -> This end),
    ?H:method(Cls, <<"unref">>, fun(This, _) -> This end),
    Cls.

%%====================================================================
%% 2. async_hooks (AsyncLocalStorage, AsyncResource)
%%====================================================================

async_hooks_exports() ->
    AlsCtor = make_als_ctor(),
    ArCtor = make_async_resource_ctor(),
    ?H:make_module([
        {<<"AsyncLocalStorage">>, AlsCtor},
        {<<"AsyncResource">>, ArCtor},
        {<<"executionAsyncId">>, ?H:fn(fun(_, _) -> get_exec_async_id() end, <<"executionAsyncId">>, 0)},
        {<<"triggerAsyncId">>, ?H:fn(fun(_, _) -> get_trigger_async_id() end, <<"triggerAsyncId">>, 0)},
        {<<"executionAsyncResource">>, ?H:fn(fun(_, _) -> get_exec_async_resource() end, <<"executionAsyncResource">>, 0)},
        {<<"createHook">>, ?H:fn(fun ah_create_hook/2, <<"createHook">>, 1)}
    ]).

make_als_ctor() ->
    Cls = ?H:ctor(<<"AsyncLocalStorage">>, fun(This, _Args) ->
        AlsId = erlang:unique_integer([positive]),
        ?H:obj_state_put(als_id, This, AlsId),
        ?H:obj_state_put(als_enabled, This, true),
        This
    end, undefined),

    ?H:method(Cls, <<"getStore">>, fun(This, _Args) ->
        case ?H:obj_state_get(als_enabled, This, true) of
            false -> undefined;
            true ->
                AlsId = ?H:obj_state_get(als_id, This),
                sunbeam_rt:als_get({sunbeam_als, AlsId})
        end
    end),

    ?H:method(Cls, <<"enterWith">>, fun(This, Args) ->
        Store = ?H:arg(Args, 0),
        AlsId = ?H:obj_state_get(als_id, This),
        ?H:obj_state_put(als_enabled, This, true),
        mark_als_used(),
        sunbeam_rt:als_put({sunbeam_als, AlsId}, Store),
        undefined
    end),

    ?H:method(Cls, <<"run">>, fun(This, Args) ->
        Store = ?H:arg(Args, 0),
        Fn = ?H:arg(Args, 1),
        RestArgs = case length(Args) > 2 of
            true -> lists:nthtail(2, Args);
            false -> []
        end,
        AlsId = ?H:obj_state_get(als_id, This),
        ?H:obj_state_put(als_enabled, This, true),
        mark_als_used(),
        Key = {sunbeam_als, AlsId},
        Prev = sunbeam_rt:als_get(Key),
        sunbeam_rt:als_put(Key, Store),
        try
            ?H:call(Fn, undefined, RestArgs)
        after
            restore_als(Key, Prev)
        end
    end),

    ?H:method(Cls, <<"exit">>, fun(This, Args) ->
        Fn = ?H:arg(Args, 0),
        RestArgs = case Args of
            [_ | T] -> T;
            [] -> []
        end,
        AlsId = ?H:obj_state_get(als_id, This),
        Key = {sunbeam_als, AlsId},
        Prev = sunbeam_rt:als_erase(Key),
        try
            ?H:call(Fn, undefined, RestArgs)
        after
            restore_als(Key, Prev)
        end
    end),

    ?H:method(Cls, <<"disable">>, fun(This, _Args) ->
        AlsId = ?H:obj_state_get(als_id, This),
        ?H:obj_state_put(als_enabled, This, false),
        sunbeam_rt:als_erase({sunbeam_als, AlsId}),
        undefined
    end),

    ?H:static_method(Cls, <<"snapshot">>, fun(_This, _Args) ->
        Snap = capture_als_snapshot(),
        ?H:fn(fun(_, CallArgs) ->
            Fn = ?H:arg(CallArgs, 0),
            FnArgs = case CallArgs of
                [_ | T] -> T;
                [] -> []
            end,
            with_als_snapshot(Snap, fun() -> ?H:call(Fn, undefined, FnArgs) end)
        end, <<"snapshot">>, 1)
    end),

    ?H:static_method(Cls, <<"bind">>, fun(_This, Args) ->
        Fn = ?H:arg(Args, 0),
        case ?H:is_callable(Fn) of
            false ->
                Err = ?H:make_error(<<"TypeError">>, <<"The \"fn\" argument must be of type function">>),
                ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_TYPE">>),
                sunbeam_rt:throw_js(Err);
            true ->
                Snap = capture_als_snapshot(),
                ?H:fn(fun(CallThis, CallArgs) ->
                    with_als_snapshot(Snap, fun() -> ?H:call(Fn, CallThis, CallArgs) end)
                end, <<"bound">>, 0)
        end
    end),

    Cls.

make_async_resource_ctor() ->
    Cls = ?H:ctor(<<"AsyncResource">>, fun(This, Args) ->
        Type = ?H:to_bin(?H:arg(Args, 0, <<"AsyncResource">>)),
        TrigArg = ?H:arg(Args, 1),
        TrigId = case TrigArg of
            I when is_integer(I) -> I;
            {ts_obj, _} -> ?H:to_int(?H:get(TrigArg, <<"triggerAsyncId">>, get_exec_async_id()), get_exec_async_id());
            _ -> get_exec_async_id()
        end,
        AsyncId = erlang:unique_integer([positive]),
        Snap = capture_als_snapshot(),
        ?H:obj_state_put(ar_state, This, #{
            type => Type,
            async_id => AsyncId,
            trigger_id => TrigId,
            snapshot => Snap,
            destroyed => false
        }),
        This
    end, undefined),

    ?H:method(Cls, <<"runInAsyncScope">>, fun(This, Args) ->
        Fn = ?H:arg(Args, 0),
        ThisArg = ?H:arg(Args, 1),
        RestArgs = case length(Args) > 2 of
            true -> lists:nthtail(2, Args);
            false -> []
        end,
        #{async_id := AId, trigger_id := TId, snapshot := Snap} = ?H:obj_state_get(ar_state, This),
        PrevExec = erlang:put(sunbeam_exec_async_id, AId),
        PrevTrig = erlang:put(sunbeam_trigger_async_id, TId),
        PrevRes = erlang:put(sunbeam_exec_async_res, This),
        try
            with_als_snapshot(Snap, fun() -> ?H:call(Fn, ThisArg, RestArgs) end)
        after
            restore_pdict(sunbeam_exec_async_id, PrevExec),
            restore_pdict(sunbeam_trigger_async_id, PrevTrig),
            restore_pdict(sunbeam_exec_async_res, PrevRes)
        end
    end),

    ?H:method(Cls, <<"bind">>, fun(This, Args) ->
        Fn = ?H:arg(Args, 0),
        ThisArg = ?H:arg(Args, 1, This),
        RunFn = ?H:get(This, <<"runInAsyncScope">>),
        ?H:fn(fun(_, CallArgs) ->
            ?H:call(RunFn, This, [Fn, ThisArg | CallArgs])
        end, <<"bound">>, 0)
    end),

    ?H:static_method(Cls, <<"bind">>, fun(SelfCls, Args) ->
        Fn = ?H:arg(Args, 0),
        Type = ?H:arg(Args, 1, <<"bound-anonymous-fn">>),
        ThisArg = ?H:arg(Args, 2),
        Res = ?H:construct(SelfCls, [Type]),
        ?H:call_method(Res, <<"bind">>, [Fn, ThisArg])
    end),

    ?H:method(Cls, <<"asyncId">>, fun(This, _) ->
        maps:get(async_id, ?H:obj_state_get(ar_state, This))
    end),

    ?H:method(Cls, <<"triggerAsyncId">>, fun(This, _) ->
        maps:get(trigger_id, ?H:obj_state_get(ar_state, This))
    end),

    ?H:method(Cls, <<"emitDestroy">>, fun(This, _) ->
        St = ?H:obj_state_get(ar_state, This),
        ?H:obj_state_put(ar_state, This, St#{destroyed => true}),
        This
    end),

    Cls.

ah_create_hook(_This, _Args) ->
    Hook = ?H:new_obj(),
    ?H:set(Hook, <<"enable">>, ?H:fn(fun(Self, _) -> Self end, <<"enable">>, 0)),
    ?H:set(Hook, <<"disable">>, ?H:fn(fun(Self, _) -> Self end, <<"disable">>, 0)),
    Hook.

get_exec_async_id() ->
    case erlang:get(sunbeam_exec_async_id) of
        undefined -> 1;
        Id -> Id
    end.

get_trigger_async_id() ->
    case erlang:get(sunbeam_trigger_async_id) of
        undefined -> 0;
        Id -> Id
    end.

get_exec_async_resource() ->
    case erlang:get(sunbeam_exec_async_res) of
        undefined -> ?H:new_obj();
        R -> R
    end.

als_used_atomic() ->
    case persistent_term:get(sunbeam_node_als_used_atomic, undefined) of
        undefined ->
            Ref = atomics:new(1, [{signed, false}]),
            persistent_term:put(sunbeam_node_als_used_atomic, Ref),
            Ref;
        Ref ->
            Ref
    end.

mark_als_used() ->
    A = als_used_atomic(),
    case atomics:get(A, 1) of
        1 -> ok;
        _ -> atomics:put(A, 1, 1)
    end.

capture_als_snapshot() ->
    case erlang:get(sunbeam_als_map) of
        Map when is_map(Map) -> Map;
        _ ->
            case atomics:get(als_used_atomic(), 1) of
                0 -> #{};
                _ -> #{}
            end
    end.

with_als_snapshot(Snap, Thunk) when map_size(Snap) =:= 0 ->
    case erlang:get(sunbeam_als_map) of
        undefined ->
            Thunk();
        PrevMap ->
            erlang:erase(sunbeam_als_map),
            try Thunk()
            after erlang:put(sunbeam_als_map, PrevMap)
            end
    end;
with_als_snapshot(Snap, Thunk) ->
    PrevMap = erlang:get(sunbeam_als_map),
    erlang:put(sunbeam_als_map, Snap),
    try
        Thunk()
    after
        restore_pdict(sunbeam_als_map, PrevMap)
    end.

restore_als(Key, undefined) -> sunbeam_rt:als_erase(Key);
restore_als(Key, Val) -> sunbeam_rt:als_put(Key, Val).

restore_pdict(Key, undefined) -> erlang:erase(Key);
restore_pdict(Key, Val) -> erlang:put(Key, Val).

%%====================================================================
%% 3. perf_hooks (performance & PerformanceObserver)
%%====================================================================

perf_hooks_exports() ->
    Perf = performance_object(),
    TimerifyFn = ?H:get(Perf, <<"timerify">>),
    ObserverCtor = make_perf_observer_ctor(),
    EntryCtor = ?H:ctor(<<"PerformanceEntry">>, fun(This, _) -> This end, undefined),
    MarkCtor = ?H:ctor(<<"PerformanceMark">>, fun(This, _) -> This end, EntryCtor),
    MeasureCtor = ?H:ctor(<<"PerformanceMeasure">>, fun(This, _) -> This end, EntryCtor),
    Consts = ?H:new_obj([
        {<<"NODE_PERFORMANCE_GC_MAJOR">>, 4},
        {<<"NODE_PERFORMANCE_GC_MINOR">>, 1},
        {<<"NODE_PERFORMANCE_GC_INCREMENTAL">>, 8},
        {<<"NODE_PERFORMANCE_GC_WEAKCB">>, 16}
    ]),
    ?H:make_module([
        {<<"performance">>, Perf},
        {<<"timerify">>, TimerifyFn},
        {<<"PerformanceObserver">>, ObserverCtor},
        {<<"PerformanceEntry">>, EntryCtor},
        {<<"PerformanceMark">>, MarkCtor},
        {<<"PerformanceMeasure">>, MeasureCtor},
        {<<"monitorEventLoopDelay">>, ?H:fn(fun perf_monitor_eld/2, <<"monitorEventLoopDelay">>, 1)},
        {<<"constants">>, Consts}
    ]).

ensure_perf_origin() ->
    case ?H:state_get(perf_origin) of
        undefined ->
            MonoNs = erlang:monotonic_time(nanosecond),
            WallMs = float(erlang:system_time(millisecond)),
            Origin = {MonoNs, WallMs},
            ?H:state_put(perf_origin, Origin),
            Origin;
        Origin ->
            Origin
    end.

perf_now_ms() ->
    {StartMonoNs, _WallMs} = ensure_perf_origin(),
    (erlang:monotonic_time(nanosecond) - StartMonoNs) / 1.0e6.

performance_object() ->
    case ?H:state_get(perf_singleton) of
        undefined ->
            {_StartMonoNs, WallMs} = ensure_perf_origin(),
            Obj = ?H:new_obj([
                {<<"timeOrigin">>, WallMs},
                {<<"now">>, ?H:fn(fun(_, _) -> perf_now_ms() end, <<"now">>, 0)},
                {<<"mark">>, ?H:fn(fun perf_mark/2, <<"mark">>, 2)},
                {<<"measure">>, ?H:fn(fun perf_measure/2, <<"measure">>, 3)},
                {<<"getEntries">>, ?H:fn(fun perf_get_entries/2, <<"getEntries">>, 0)},
                {<<"getEntriesByName">>, ?H:fn(fun perf_get_entries_by_name/2, <<"getEntriesByName">>, 2)},
                {<<"getEntriesByType">>, ?H:fn(fun perf_get_entries_by_type/2, <<"getEntriesByType">>, 1)},
                {<<"clearMarks">>, ?H:fn(fun perf_clear_marks/2, <<"clearMarks">>, 1)},
                {<<"clearMeasures">>, ?H:fn(fun perf_clear_measures/2, <<"clearMeasures">>, 1)},
                {<<"timerify">>, ?H:fn(fun perf_timerify/2, <<"timerify">>, 1)},
                {<<"toJSON">>, ?H:fn(fun(_, _) -> ?H:new_obj([{<<"timeOrigin">>, WallMs}]) end, <<"toJSON">>, 0)}
            ]),
            ?H:state_put(perf_singleton, Obj),
            Obj;
        Cached ->
            Cached
    end.

perf_mark(_This, Args) ->
    Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Opts = ?H:arg(Args, 1),
    StartTime = case ?H:is_nullish(Opts) of
        true -> perf_now_ms();
        false ->
            case ?H:get(Opts, <<"startTime">>) of
                N when is_integer(N); is_float(N) -> float(N);
                _ -> perf_now_ms()
            end
    end,
    Detail = case ?H:is_nullish(Opts) of
        true -> null;
        false -> ?H:get(Opts, <<"detail">>, null)
    end,
    Entry = ?H:new_obj([
        {<<"name">>, Name},
        {<<"entryType">>, <<"mark">>},
        {<<"startTime">>, StartTime},
        {<<"duration">>, 0},
        {<<"detail">>, Detail}
    ]),
    record_perf_entry(Entry, <<"mark">>),
    Entry.

perf_measure(_This, Args) ->
    Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Arg1 = ?H:arg(Args, 1),
    Arg2 = ?H:arg(Args, 2),
    Now = perf_now_ms(),
    {StartTime, Duration, Detail} = case Arg1 of
        {ts_obj, _} ->
            Det = ?H:get(Arg1, <<"detail">>, null),
            SVal = ?H:get(Arg1, <<"start">>),
            EVal = ?H:get(Arg1, <<"end">>),
            DVal = ?H:get(Arg1, <<"duration">>),
            S = resolve_mark_time(SVal, 0.0),
            case {EVal, DVal} of
                {undefined, D} when is_integer(D); is_float(D) ->
                    {S, float(D), Det};
                {undefined, _} ->
                    {S, Now - S, Det};
                _ ->
                    E = resolve_mark_time(EVal, Now),
                    {S, E - S, Det}
            end;
        _ ->
            S = resolve_mark_time(Arg1, 0.0),
            E = resolve_mark_time(Arg2, Now),
            {S, E - S, null}
    end,
    Entry = ?H:new_obj([
        {<<"name">>, Name},
        {<<"entryType">>, <<"measure">>},
        {<<"startTime">>, StartTime},
        {<<"duration">>, Duration},
        {<<"detail">>, Detail}
    ]),
    record_perf_entry(Entry, <<"measure">>),
    Entry.

resolve_mark_time(undefined, Default) -> Default;
resolve_mark_time(null, Default) -> Default;
resolve_mark_time(N, _Default) when is_integer(N); is_float(N) -> float(N);
resolve_mark_time(MarkName, _Default) ->
    NameBin = ?H:to_bin(MarkName),
    Entries = ?H:state_get(perf_entries, []),
    Marks = [E || E <- Entries, ?H:get(E, <<"entryType">>) =:= <<"mark">>, ?H:get(E, <<"name">>) =:= NameBin],
    case lists:reverse(Marks) of
        [Latest | _] -> float(?H:get(Latest, <<"startTime">>, 0.0));
        [] -> ?H:throw_error(<<"Error">>, <<"The '", NameBin/binary, "' performance mark has not been set">>)
    end.

record_perf_entry(Entry, TypeBin) ->
    Entries = ?H:state_get(perf_entries, []),
    ?H:state_put(perf_entries, Entries ++ [Entry]),
    Observers = ?H:state_get(perf_observers, #{}),
    maps:foreach(fun(_Id, #{obs := ObsObj, cb := Cb, types := Types}) ->
        case lists:member(TypeBin, Types) of
            true ->
                EntryList = make_perf_entry_list([Entry]),
                loop_post_callback(fun() ->
                    ?H:call(Cb, ObsObj, [EntryList, ObsObj])
                end);
            false -> ok
        end
    end, Observers),
    ok.

make_perf_entry_list(Entries) ->
    ?H:new_obj([
        {<<"getEntries">>, ?H:fn(fun(_, _) -> ?H:list_to_arr(Entries) end, <<"getEntries">>, 0)},
        {<<"getEntriesByName">>, ?H:fn(fun(_, Args) ->
            Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            Type = ?H:arg(Args, 1),
            Filtered = [E || E <- Entries,
                ?H:get(E, <<"name">>) =:= Name,
                ?H:is_nullish(Type) orelse ?H:get(E, <<"entryType">>) =:= ?H:to_bin(Type)],
            ?H:list_to_arr(Filtered)
        end, <<"getEntriesByName">>, 2)},
        {<<"getEntriesByType">>, ?H:fn(fun(_, Args) ->
            Type = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            ?H:list_to_arr([E || E <- Entries, ?H:get(E, <<"entryType">>) =:= Type])
        end, <<"getEntriesByType">>, 1)}
    ]).

perf_get_entries(_This, _Args) ->
    ?H:list_to_arr(?H:state_get(perf_entries, [])).

perf_get_entries_by_name(_This, Args) ->
    Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Type = ?H:arg(Args, 1),
    Entries = ?H:state_get(perf_entries, []),
    Filtered = [E || E <- Entries,
        ?H:get(E, <<"name">>) =:= Name,
        ?H:is_nullish(Type) orelse ?H:get(E, <<"entryType">>) =:= ?H:to_bin(Type)],
    ?H:list_to_arr(Filtered).

perf_get_entries_by_type(_This, Args) ->
    Type = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Entries = ?H:state_get(perf_entries, []),
    ?H:list_to_arr([E || E <- Entries, ?H:get(E, <<"entryType">>) =:= Type]).

perf_clear_marks(_This, Args) ->
    Name = ?H:arg(Args, 0),
    Entries = ?H:state_get(perf_entries, []),
    Filtered = case ?H:is_nullish(Name) of
        true -> [E || E <- Entries, ?H:get(E, <<"entryType">>) =/= <<"mark">>];
        false ->
            NB = ?H:to_bin(Name),
            [E || E <- Entries, not (?H:get(E, <<"entryType">>) =:= <<"mark">> andalso ?H:get(E, <<"name">>) =:= NB)]
    end,
    ?H:state_put(perf_entries, Filtered),
    undefined.

perf_clear_measures(_This, Args) ->
    Name = ?H:arg(Args, 0),
    Entries = ?H:state_get(perf_entries, []),
    Filtered = case ?H:is_nullish(Name) of
        true -> [E || E <- Entries, ?H:get(E, <<"entryType">>) =/= <<"measure">>];
        false ->
            NB = ?H:to_bin(Name),
            [E || E <- Entries, not (?H:get(E, <<"entryType">>) =:= <<"measure">> andalso ?H:get(E, <<"name">>) =:= NB)]
    end,
    ?H:state_put(perf_entries, Filtered),
    undefined.

perf_timerify(_This, Args) ->
    Fn = ?H:arg(Args, 0),
    case ?H:is_callable(Fn) of
        false -> ?H:throw_type_error(<<"The \"fn\" argument must be of type function">>);
        true ->
            RawName = ?H:to_bin(?H:get(Fn, <<"name">>, <<>>)),
            Name = case RawName of
                <<>> -> <<"anonymous">>;
                _ -> RawName
            end,
            Handler = ?H:new_obj([
                {<<"apply">>, ?H:fn(fun(_, TrapArgs) ->
                    Target = ?H:arg(TrapArgs, 0),
                    ThisArg = ?H:arg(TrapArgs, 1),
                    ArgsArr = ?H:arg(TrapArgs, 2),
                    CallArgs = ?H:arr_to_list(ArgsArr),
                    T0 = perf_now_ms(),
                    Res = ?H:call(Target, ThisArg, CallArgs),
                    T1 = perf_now_ms(),
                    record_timerify_entry(Name, T0, T1),
                    Res
                end, <<"apply">>, 3)},
                {<<"construct">>, ?H:fn(fun(_, TrapArgs) ->
                    Target = ?H:arg(TrapArgs, 0),
                    ArgsArr = ?H:arg(TrapArgs, 1),
                    CallArgs = ?H:arr_to_list(ArgsArr),
                    T0 = perf_now_ms(),
                    Res = sunbeam_rt:construct(Target, CallArgs, Target),
                    T1 = perf_now_ms(),
                    record_timerify_entry(Name, T0, T1),
                    Res
                end, <<"construct">>, 3)}
            ]),
            ProxyCtor = sunbeam_rt:get_global(<<"Proxy">>),
            ?H:construct(ProxyCtor, [Fn, Handler])
    end.

record_timerify_entry(Name, T0, T1) ->
    Entry = ?H:new_obj([
        {<<"name">>, Name},
        {<<"entryType">>, <<"function">>},
        {<<"startTime">>, T0},
        {<<"duration">>, T1 - T0}
    ]),
    record_perf_entry(Entry, <<"function">>).

make_perf_observer_ctor() ->
    Cls = ?H:ctor(<<"PerformanceObserver">>, fun(This, Args) ->
        Cb = ?H:arg(Args, 0),
        case ?H:is_callable(Cb) of
            false -> ?H:throw_type_error(<<"The \"callback\" argument must be of type function">>);
            true ->
                Id = erlang:unique_integer([positive]),
                ?H:obj_state_put(po_state, This, #{id => Id, cb => Cb}),
                This
        end
    end, undefined),

    ?H:method(Cls, <<"observe">>, fun(This, Args) ->
        Opts = ?H:arg(Args, 0, ?H:new_obj()),
        #{id := Id, cb := Cb} = ?H:obj_state_get(po_state, This),
        Types = case ?H:get(Opts, <<"entryTypes">>) of
            {ts_arr, _} = Arr -> [?H:to_bin(T) || T <- ?H:arr_to_list(Arr)];
            _ ->
                case ?H:get(Opts, <<"type">>) of
                    undefined -> [];
                    T -> [?H:to_bin(T)]
                end
        end,
        Observers = ?H:state_get(perf_observers, #{}),
        ?H:state_put(perf_observers, Observers#{Id => #{obs => This, cb => Cb, types => Types}}),
        case ?H:to_bool(?H:get(Opts, <<"buffered">>, false)) of
            true ->
                Entries = [E || E <- ?H:state_get(perf_entries, []),
                                lists:member(?H:get(E, <<"entryType">>), Types)],
                case Entries of
                    [] -> ok;
                    _ ->
                        EntryList = make_perf_entry_list(Entries),
                        loop_post_callback(fun() ->
                            try ?H:call(Cb, This, [EntryList, This]) catch _:_ -> ok end
                        end)
                end;
            false -> ok
        end,
        undefined
    end),

    ?H:method(Cls, <<"disconnect">>, fun(This, _Args) ->
        case ?H:obj_state_get(po_state, This) of
            #{id := Id} ->
                Observers = ?H:state_get(perf_observers, #{}),
                ?H:state_put(perf_observers, maps:remove(Id, Observers));
            _ -> ok
        end,
        undefined
    end),

    ?H:method(Cls, <<"takeRecords">>, fun(_, _) -> ?H:list_to_arr([]) end),
    ?H:set(Cls, <<"supportedEntryTypes">>, ?H:list_to_arr([<<"mark">>, <<"measure">>, <<"function">>, <<"gc">>, <<"resource">>])),
    Cls.

perf_monitor_eld(_This, _Args) ->
    ?H:new_obj([
        {<<"enable">>, ?H:fn(fun(_, _) -> true end, <<"enable">>, 0)},
        {<<"disable">>, ?H:fn(fun(_, _) -> true end, <<"disable">>, 0)},
        {<<"reset">>, ?H:fn(fun(_, _) -> undefined end, <<"reset">>, 0)},
        {<<"min">>, 0},
        {<<"max">>, 0},
        {<<"mean">>, 0},
        {<<"stddev">>, 0},
        {<<"exceeds">>, 0},
        {<<"percentile">>, ?H:fn(fun(_, _) -> 0 end, <<"percentile">>, 1)}
    ]).

%%====================================================================
%% 4. diagnostics_channel
%%====================================================================

diagnostics_channel_exports() ->
    ChanCtor = make_diag_channel_ctor(),
    ?H:make_module([
        {<<"Channel">>, ChanCtor},
        {<<"channel">>, ?H:fn(fun(_, Args) -> get_or_create_channel(?H:arg(Args, 0), ChanCtor) end, <<"channel">>, 1)},
        {<<"hasSubscribers">>, ?H:fn(fun(_, Args) ->
            case persistent_term:get(sunbeam_dc_has_subs, false) of
                false -> false;
                true ->
                    Name = ?H:arg(Args, 0),
                    case ?H:state_get({diag_channel, Name}) of
                        undefined -> false;
                        Ch -> ?H:to_bool(?H:get(Ch, <<"hasSubscribers">>, false))
                    end
            end
        end, <<"hasSubscribers">>, 1)},
        {<<"subscribe">>, ?H:fn(fun(_, Args) ->
            Ch = get_or_create_channel(?H:arg(Args, 0), ChanCtor),
            ?H:call_method(Ch, <<"subscribe">>, [?H:arg(Args, 1)]),
            undefined
        end, <<"subscribe">>, 2)},
        {<<"unsubscribe">>, ?H:fn(fun(_, Args) ->
            Name = ?H:arg(Args, 0),
            case ?H:state_get({diag_channel, Name}) of
                undefined -> false;
                Ch -> ?H:call_method(Ch, <<"unsubscribe">>, [?H:arg(Args, 1)])
            end
        end, <<"unsubscribe">>, 2)},
        {<<"tracingChannel">>, ?H:fn(fun(_, Args) -> make_tracing_channel(?H:arg(Args, 0), ChanCtor) end, <<"tracingChannel">>, 1)}
    ]).

get_or_create_channel(Name, ChanCtor) ->
    case ?H:state_get({diag_channel, Name}) of
        undefined ->
            Ch = ?H:construct(ChanCtor, [Name]),
            ?H:state_put({diag_channel, Name}, Ch),
            Ch;
        Ch ->
            Ch
    end.

make_diag_channel_ctor() ->
    Cls = ?H:ctor(<<"Channel">>, fun(This, Args) ->
        Name = ?H:arg(Args, 0),
        ?H:set(This, <<"name">>, Name),
        ?H:obj_state_put(dc_subs, This, []),
        ?H:obj_state_put(dc_stores, This, []),
        This
    end, undefined),

    ?H:class_getter(Cls, <<"hasSubscribers">>, fun(This, _) ->
        case persistent_term:get(sunbeam_dc_has_subs, false) of
            false -> false;
            true -> ?H:obj_state_get(dc_subs, This, []) =/= []
        end
    end),

    ?H:method(Cls, <<"subscribe">>, fun(This, Args) ->
        Fn = ?H:arg(Args, 0),
        case ?H:is_callable(Fn) of
            false -> ?H:throw_type_error(<<"The \"subscription\" argument must be of type function">>);
            true ->
                Subs = ?H:obj_state_get(dc_subs, This, []),
                ?H:obj_state_put(dc_subs, This, Subs ++ [Fn]),
                case persistent_term:get(sunbeam_dc_has_subs, false) of
                    true -> ok;
                    false -> persistent_term:put(sunbeam_dc_has_subs, true)
                end,
                undefined
        end
    end),

    ?H:method(Cls, <<"unsubscribe">>, fun(This, Args) ->
        case persistent_term:get(sunbeam_dc_has_subs, false) of
            false -> false;
            true ->
                Fn = ?H:arg(Args, 0),
                Subs = ?H:obj_state_get(dc_subs, This, []),
                case remove_first(Fn, Subs, []) of
                    {ok, Rest} ->
                        ?H:obj_state_put(dc_subs, This, Rest),
                        true;
                    not_found ->
                        false
                end
        end
    end),

    ?H:method(Cls, <<"publish">>, fun(This, Args) ->
        case persistent_term:get(sunbeam_dc_has_subs, false) of
            false -> undefined;
            true ->
                case ?H:obj_state_get(dc_subs, This, []) of
                    [] -> undefined;
                    Subs ->
                        Msg = ?H:arg(Args, 0),
                        Name = ?H:get(This, <<"name">>),
                        lists:foreach(fun(Sub) ->
                            ?H:call(Sub, undefined, [Msg, Name])
                        end, Subs),
                        undefined
                end
        end
    end),

    ?H:method(Cls, <<"bindStore">>, fun(This, Args) ->
        Store = ?H:arg(Args, 0),
        Transform = ?H:arg(Args, 1),
        Stores = ?H:obj_state_get(dc_stores, This, []),
        ?H:obj_state_put(dc_stores, This, Stores ++ [{Store, Transform}]),
        case persistent_term:get(sunbeam_dc_has_stores, false) of
            true -> ok;
            false -> persistent_term:put(sunbeam_dc_has_stores, true)
        end,
        undefined
    end),

    ?H:method(Cls, <<"unbindStore">>, fun(This, Args) ->
        case persistent_term:get(sunbeam_dc_has_stores, false) of
            false -> false;
            true ->
                Store = ?H:arg(Args, 0),
                Stores = ?H:obj_state_get(dc_stores, This, []),
                NewStores = [S || {St, _} = S <- Stores, St =/= Store],
                ?H:obj_state_put(dc_stores, This, NewStores),
                length(NewStores) < length(Stores)
        end
    end),

    ?H:method(Cls, <<"runStores">>, fun(This, Args) ->
        Ctx = ?H:arg(Args, 0),
        Fn = ?H:arg(Args, 1),
        ThisArg = ?H:arg(Args, 2),
        RestArgs = case length(Args) > 3 of
            true -> lists:nthtail(3, Args);
            false -> []
        end,
        case persistent_term:get(sunbeam_dc_has_stores, false) of
            false ->
                ?H:call(Fn, ThisArg, RestArgs);
            true ->
                Stores = ?H:obj_state_get(dc_stores, This, []),
                run_dc_stores(Stores, Ctx, fun() -> ?H:call(Fn, ThisArg, RestArgs) end)
        end
    end),

    Cls.

run_dc_stores([], _Ctx, Thunk) ->
    Thunk();
run_dc_stores([{Als, Transform} | Rest], Ctx, Thunk) ->
    Val = case ?H:is_callable(Transform) of
        true -> ?H:call(Transform, undefined, [Ctx]);
        false -> Ctx
    end,
    NextFn = ?H:fn(fun(_, _) -> run_dc_stores(Rest, Ctx, Thunk) end, <<"runStoreStep">>, 0),
    ?H:call_method(Als, <<"run">>, [Val, NextFn]).

make_tracing_channel(NameOrObj, ChanCtor) ->
    {Start, End, AsyncStart, AsyncEnd, Err} = case NameOrObj of
        {ts_obj, _} ->
            {?H:get(NameOrObj, <<"start">>),
             ?H:get(NameOrObj, <<"end">>),
             ?H:get(NameOrObj, <<"asyncStart">>),
             ?H:get(NameOrObj, <<"asyncEnd">>),
             ?H:get(NameOrObj, <<"error">>)};
        _ ->
            Prefix = ?H:to_bin(NameOrObj),
            {get_or_create_channel(<<"tracing:", Prefix/binary, ":start">>, ChanCtor),
             get_or_create_channel(<<"tracing:", Prefix/binary, ":end">>, ChanCtor),
             get_or_create_channel(<<"tracing:", Prefix/binary, ":asyncStart">>, ChanCtor),
             get_or_create_channel(<<"tracing:", Prefix/binary, ":asyncEnd">>, ChanCtor),
             get_or_create_channel(<<"tracing:", Prefix/binary, ":error">>, ChanCtor)}
    end,
    TC = ?H:new_obj([
        {<<"start">>, Start},
        {<<"end">>, End},
        {<<"asyncStart">>, AsyncStart},
        {<<"asyncEnd">>, AsyncEnd},
        {<<"error">>, Err}
    ]),
    ?H:getter(TC, <<"hasSubscribers">>, fun(_, _) ->
        case persistent_term:get(sunbeam_dc_has_subs, false) of
            false -> false;
            true ->
                ?H:to_bool(?H:get(Start, <<"hasSubscribers">>)) orelse
                ?H:to_bool(?H:get(End, <<"hasSubscribers">>)) orelse
                ?H:to_bool(?H:get(AsyncStart, <<"hasSubscribers">>)) orelse
                ?H:to_bool(?H:get(AsyncEnd, <<"hasSubscribers">>)) orelse
                ?H:to_bool(?H:get(Err, <<"hasSubscribers">>))
        end
    end),
    ?H:set(TC, <<"subscribe">>, ?H:fn(fun(_, Args) ->
        Subs = ?H:arg(Args, 0, ?H:new_obj()),
        maybe_sub(Start, ?H:get(Subs, <<"start">>)),
        maybe_sub(End, ?H:get(Subs, <<"end">>)),
        maybe_sub(AsyncStart, ?H:get(Subs, <<"asyncStart">>)),
        maybe_sub(AsyncEnd, ?H:get(Subs, <<"asyncEnd">>)),
        maybe_sub(Err, ?H:get(Subs, <<"error">>)),
        undefined
    end, <<"subscribe">>, 1)),
    ?H:set(TC, <<"unsubscribe">>, ?H:fn(fun(_, Args) ->
        Subs = ?H:arg(Args, 0, ?H:new_obj()),
        R1 = maybe_unsub(Start, ?H:get(Subs, <<"start">>)),
        R2 = maybe_unsub(End, ?H:get(Subs, <<"end">>)),
        R3 = maybe_unsub(AsyncStart, ?H:get(Subs, <<"asyncStart">>)),
        R4 = maybe_unsub(AsyncEnd, ?H:get(Subs, <<"asyncEnd">>)),
        R5 = maybe_unsub(Err, ?H:get(Subs, <<"error">>)),
        R1 andalso R2 andalso R3 andalso R4 andalso R5
    end, <<"unsubscribe">>, 1)),
    ?H:set(TC, <<"traceSync">>, ?H:fn(fun(_, Args) ->
        Fn = ?H:arg(Args, 0),
        Ctx = ?H:arg(Args, 1, ?H:new_obj()),
        ThisArg = ?H:arg(Args, 2),
        RestArgs = case length(Args) > 3 of
            true -> lists:nthtail(3, Args);
            false -> []
        end,
        ?H:call_method(Start, <<"publish">>, [Ctx]),
        try
            Res = ?H:call(Fn, ThisArg, RestArgs),
            ?H:set(Ctx, <<"result">>, Res),
            ?H:call_method(End, <<"publish">>, [Ctx]),
            Res
        catch
            throw:{ts_throw, E} ->
                ?H:set(Ctx, <<"error">>, E),
                ?H:call_method(Err, <<"publish">>, [Ctx]),
                ?H:call_method(End, <<"publish">>, [Ctx]),
                sunbeam_rt:throw_js(E);
            Class:Reason:Stack ->
                E = sunbeam_rt:catch_error(Class, Reason, Stack),
                ?H:set(Ctx, <<"error">>, E),
                ?H:call_method(Err, <<"publish">>, [Ctx]),
                ?H:call_method(End, <<"publish">>, [Ctx]),
                sunbeam_rt:throw_js(E)
        end
    end, <<"traceSync">>, 3)),
    TC.

maybe_sub(Ch, Fn) ->
    case ?H:is_callable(Fn) of
        true -> ?H:call_method(Ch, <<"subscribe">>, [Fn]);
        false -> ok
    end.

maybe_unsub(Ch, Fn) ->
    case ?H:is_callable(Fn) of
        true -> ?H:to_bool(?H:call_method(Ch, <<"unsubscribe">>, [Fn]));
        false -> true
    end.

remove_first(_Item, [], _Acc) -> not_found;
remove_first(Item, [Item | T], Acc) -> {ok, lists:reverse(Acc, T)};
remove_first(Item, [H | T], Acc) -> remove_first(Item, T, [H | Acc]).

%%====================================================================
%% 5. cluster
%%====================================================================

cluster_exports() ->
    Settings = ?H:new_obj(),
    Workers = ?H:new_obj(),
    Mod = ?H:new_obj([
        {<<"isPrimary">>, true},
        {<<"isMaster">>, true},
        {<<"isWorker">>, false},
        {<<"workers">>, Workers},
        {<<"settings">>, Settings},
        {<<"schedulingPolicy">>, 2},
        {<<"SCHED_NONE">>, 1},
        {<<"SCHED_RR">>, 2}
    ]),
    sunbeam_node_events:attach_emitter_methods(Mod),
    SetupFn = ?H:fn(fun(_, Args) ->
        Opts = ?H:arg(Args, 0, ?H:new_obj()),
        lists:foreach(fun(K) -> ?H:set(Settings, K, ?H:get(Opts, K)) end, ?H:obj_keys(Opts)),
        sunbeam_node_events:emit(Mod, <<"setup">>, [Settings]),
        undefined
    end, <<"setupPrimary">>, 1),
    ?H:set(Mod, <<"setupPrimary">>, SetupFn),
    ?H:set(Mod, <<"setupMaster">>, SetupFn),
    ?H:set(Mod, <<"fork">>, ?H:fn(fun(_, _Args) ->
        WId = next_thread_id(),
        Worker = ?H:new_obj([{<<"id">>, WId}]),
        sunbeam_node_events:attach_emitter_methods(Worker),
        ?H:set(Worker, <<"isDead">>, ?H:fn(fun(_, _) -> false end, <<"isDead">>, 0)),
        ?H:set(Worker, <<"isConnected">>, ?H:fn(fun(_, _) -> true end, <<"isConnected">>, 0)),
        ?H:set(Worker, <<"send">>, ?H:fn(fun(_, _) -> true end, <<"send">>, 1)),
        ?H:set(Worker, <<"kill">>, ?H:fn(fun(_, _) ->
            sunbeam_node_events:emit(Worker, <<"exit">>, [0, <<"SIGTERM">>]),
            undefined
        end, <<"kill">>, 1)),
        ?H:set(Worker, <<"disconnect">>, ?H:fn(fun(_, _) ->
            sunbeam_node_events:emit(Worker, <<"disconnect">>, []),
            Worker
        end, <<"disconnect">>, 0)),
        ?H:set(Workers, integer_to_binary(WId), Worker),
        sunbeam_node_events:emit(Mod, <<"fork">>, [Worker]),
        Worker
    end, <<"fork">>, 1)),
    ?H:set(Mod, <<"disconnect">>, ?H:fn(fun(_, Args) ->
        Cb = ?H:arg(Args, 0),
        case ?H:is_callable(Cb) of
            true -> ?H:call(Cb, undefined, []);
            false -> ok
        end,
        undefined
    end, <<"disconnect">>, 1)),
    ?H:set(Mod, <<"default">>, Mod),
    Mod.

%%====================================================================
%% Event Loop Integration Helpers
%%====================================================================

loop_post_callback(Fun) ->
    case code:ensure_loaded(sunbeam_event_loop) of
        {module, sunbeam_event_loop} ->
            case erlang:function_exported(sunbeam_event_loop, post_callback, 1) of
                true -> sunbeam_event_loop:post_callback(Fun);
                false -> ?H:next_tick(Fun)
            end;
        _ ->
            ?H:next_tick(Fun)
    end.

loop_add_ref(HandleId) ->
    case code:ensure_loaded(sunbeam_event_loop) of
        {module, sunbeam_event_loop} ->
            case erlang:function_exported(sunbeam_event_loop, add_ref, 1) of
                true -> sunbeam_event_loop:add_ref(HandleId);
                false -> ok
            end;
        _ -> ok
    end.

loop_remove_ref(HandleId) ->
    case code:ensure_loaded(sunbeam_event_loop) of
        {module, sunbeam_event_loop} ->
            case erlang:function_exported(sunbeam_event_loop, remove_ref, 1) of
                true -> sunbeam_event_loop:remove_ref(HandleId);
                false -> ok
            end;
        _ -> ok
    end.
