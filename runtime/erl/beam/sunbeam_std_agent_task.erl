%%%-------------------------------------------------------------------
%%% @doc First-class TypeScript `Agent` (`sunbeam/agent`, backed by OTP
%%% `-behaviour(gen_server)`) and `Task` (`sunbeam/task`, backed by
%%% lightweight BEAM processes with 16-core parallel `asyncStream`).
%%%-------------------------------------------------------------------
-module(sunbeam_std_agent_task).
-behaviour(gen_server).

%% Module exports
-export([
    agent_exports/0,
    agent_module_exports/0,
    task_exports/0,
    task_module_exports/0,
    start_link_agent_child/1,
    start_link_task_child/1
]).

%% gen_server callbacks (backing Agent)
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(H, sunbeam_std_helpers).

%%====================================================================
%% JS Module Construction: Agent
%%====================================================================

agent_module_exports() ->
    Ag = agent_exports(),
    ?H:wrap_module_default([{<<"Agent">>, Ag}], Ag).

agent_exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"startLink">>, 1, fun(_, Args) ->
        js_agent_start(start_link, Args)
    end),
    ?H:add_fn(Obj, <<"start">>, 1, fun(_, Args) ->
        js_agent_start(start, Args)
    end),
    ?H:add_fn(Obj, <<"childSpec">>, 1, fun(_, Args) ->
        js_agent_child_spec(Args)
    end),
    ?H:add_fn(Obj, <<"get">>, 2, fun(_, Args) ->
        agent_get(
            sunbeam_rt:arg_at(Args, 0),
            sunbeam_rt:arg_at(Args, 1),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 2), 5000)
        )
    end),
    ?H:add_fn(Obj, <<"update">>, 2, fun(_, Args) ->
        agent_update(
            sunbeam_rt:arg_at(Args, 0),
            sunbeam_rt:arg_at(Args, 1),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 2), 5000)
        )
    end),
    ?H:add_fn(Obj, <<"getAndUpdate">>, 2, fun(_, Args) ->
        agent_get_and_update(
            sunbeam_rt:arg_at(Args, 0),
            sunbeam_rt:arg_at(Args, 1),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 2), 5000)
        )
    end),
    ?H:add_fn(Obj, <<"cast">>, 2, fun(_, Args) ->
        agent_cast(sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"stop">>, 1, fun(_, Args) ->
        agent_stop(
            sunbeam_rt:arg_at(Args, 0),
            sunbeam_rt:arg_at(Args, 1),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 2), infinity)
        )
    end),
    Obj.

js_agent_start(Mode, Args) ->
    InitFnOrVal = sunbeam_rt:arg_at(Args, 0),
    Opts = sunbeam_rt:arg_at(Args, 1),
    {RegSpec, NameBin} = parse_agent_reg(Opts),
    Res = do_agent_start(Mode, RegSpec, InitFnOrVal),
    case Res of
        {ok, Pid} ->
            case ?H:opt_bool(Opts, <<"unref">>, false) of
                true -> ?H:unref_process(Pid);
                false -> ?H:track_process(Pid)
            end,
            make_agent_ref(Pid, NameBin);
        {error, Reason} ->
            ?H:throw_error(<<"Error">>,
                <<"Agent start failed: ", (?H:format_reason(Reason))/binary>>)
    end.

parse_agent_reg(Opts) ->
    LocalName = ?H:opt_bin(Opts, <<"name">>, undefined),
    GlobalName = ?H:opt_bin(Opts, <<"global">>, undefined),
    case {LocalName, GlobalName} of
        {undefined, undefined} -> {unnamed, null};
        {undefined, G} -> {{global, ?H:to_atom(G)}, G};
        {L, _} -> {{local, ?H:to_atom(L)}, L}
    end.

do_agent_start(start_link, unnamed, InitFnOrVal) ->
    sunbeam_rt:escape_req_arena(),
    gen_server:start_link(?MODULE, {agent_init, InitFnOrVal}, []);
do_agent_start(start_link, RegSpec, InitFnOrVal) ->
    sunbeam_rt:escape_req_arena(),
    gen_server:start_link(RegSpec, ?MODULE, {agent_init, InitFnOrVal}, []);
do_agent_start(start, unnamed, InitFnOrVal) ->
    sunbeam_rt:escape_req_arena(),
    gen_server:start(?MODULE, {agent_init, InitFnOrVal}, []);
do_agent_start(start, RegSpec, InitFnOrVal) ->
    sunbeam_rt:escape_req_arena(),
    gen_server:start(RegSpec, ?MODULE, {agent_init, InitFnOrVal}, []).

js_agent_child_spec(Args) ->
    InitFnOrVal = sunbeam_rt:arg_at(Args, 0),
    Opts = sunbeam_rt:arg_at(Args, 1),
    SpecKey = erlang:unique_integer([positive]),
    ?H:put_meta({agent_child_spec, SpecKey}, {InitFnOrVal, Opts}),
    Id = case ?H:opt_bin(Opts, <<"id">>, undefined) of
        undefined ->
            case ?H:opt_bin(Opts, <<"name">>, undefined) of
                undefined ->
                    case ?H:opt_bin(Opts, <<"global">>, undefined) of
                        undefined -> <<"agent_", (integer_to_binary(SpecKey))/binary>>;
                        G -> G
                    end;
                N -> N
            end;
        I -> I
    end,
    Restart = ?H:opt_bin(Opts, <<"restart">>, <<"permanent">>),
    StartFn = ?H:make_fn(fun(_, _) ->
        case start_link_agent_child(SpecKey) of
            {ok, Pid} ->
                NameBin = ?H:opt_bin(Opts, <<"name">>, ?H:opt_bin(Opts, <<"global">>, null)),
                make_agent_ref(Pid, NameBin);
            {error, Reason} ->
                ?H:throw_error(<<"Error">>,
                    <<"Agent child start failed: ", (?H:format_reason(Reason))/binary>>)
        end
    end, <<"start">>, 0),
    SpecObj = sunbeam_js:new_object([
        {<<"id">>, Id},
        {<<"start">>, StartFn},
        {<<"restart">>, Restart},
        {<<"shutdown">>, 5000},
        {<<"type">>, <<"worker">>}
    ]),
    sunbeam_js:define_property(SpecObj, <<"__sunbeam_mfa_id">>, #{
        value => SpecKey, writable => false, enumerable => false, configurable => true
    }),
    ?H:put_meta({child_mfa, SpecKey}, {?MODULE, start_link_agent_child, [SpecKey]}),
    SpecObj.

start_link_agent_child(SpecKey) ->
    case ?H:get_meta({agent_child_spec, SpecKey}) of
        {InitFnOrVal, Opts} ->
            {RegSpec, _NameBin} = parse_agent_reg(Opts),
            case do_agent_start(start_link, RegSpec, InitFnOrVal) of
                {ok, Pid} = Ok ->
                    ?H:track_process(Pid),
                    Ok;
                Other ->
                    Other
            end;
        undefined ->
            {error, {missing_agent_spec, SpecKey}}
    end.

make_agent_ref(Pid, NameVal) ->
    Obj = sunbeam_js:new_object([
        {<<"pid">>, Pid},
        {<<"name">>, NameVal}
    ]),
    ?H:add_fn(Obj, <<"get">>, 1, fun(_, Args) ->
        agent_get(Pid, sunbeam_rt:arg_at(Args, 0), ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000))
    end),
    ?H:add_fn(Obj, <<"update">>, 1, fun(_, Args) ->
        agent_update(Pid, sunbeam_rt:arg_at(Args, 0), ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000))
    end),
    ?H:add_fn(Obj, <<"getAndUpdate">>, 1, fun(_, Args) ->
        agent_get_and_update(Pid, sunbeam_rt:arg_at(Args, 0), ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000))
    end),
    ?H:add_fn(Obj, <<"cast">>, 1, fun(_, Args) ->
        agent_cast(Pid, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"stop">>, 0, fun(_, Args) ->
        agent_stop(Pid, sunbeam_rt:arg_at(Args, 0), ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), infinity))
    end),
    ?H:add_fn(Obj, <<"alive">>, 0, fun(_, _) ->
        erlang:is_process_alive(Pid)
    end),
    ?H:add_fn(Obj, <<"ref">>, 0, fun(_, _) ->
        ?H:ref_process(Pid),
        Obj
    end),
    ?H:add_fn(Obj, <<"unref">>, 0, fun(_, _) ->
        ?H:unref_process(Pid),
        Obj
    end),
    Obj.

agent_get(Target, Fn, Timeout) ->
    ErlTarget = sunbeam_std_gen_server:resolve_target(Target),
    agent_call(ErlTarget, {agent_get, Fn}, Timeout).

agent_update(Target, Fn, Timeout) ->
    ErlTarget = sunbeam_std_gen_server:resolve_target(Target),
    _ = agent_call(ErlTarget, {agent_update, Fn}, Timeout),
    undefined.

agent_get_and_update(Target, Fn, Timeout) ->
    ErlTarget = sunbeam_std_gen_server:resolve_target(Target),
    agent_call(ErlTarget, {agent_get_and_update, Fn}, Timeout).

agent_cast(Target, Fn) ->
    sunbeam_rt:escape_req_arena(),
    ErlTarget = sunbeam_std_gen_server:resolve_target(Target),
    ok = gen_server:cast(ErlTarget, {agent_cast, Fn}),
    undefined.

agent_stop(Target, Reason, Timeout) ->
    sunbeam_std_gen_server:stop_target(Target, Reason, Timeout).

agent_call(ErlTarget, Req, Timeout) ->
    sunbeam_rt:escape_req_arena(),
    try gen_server:call(ErlTarget, Req, Timeout) of
        {ok, Val} -> Val;
        {js_error, ErrVal} -> sunbeam_rt:throw_js(ErrVal)
    catch
        exit:{timeout, _} ->
            ?H:throw_error(<<"Error">>, <<"Agent operation timed out">>);
        exit:{noproc, _} ->
            ?H:throw_error(<<"Error">>, <<"Agent process is not running">>);
        exit:{{js_error, ErrVal}, _} ->
            sunbeam_rt:throw_js(ErrVal);
        exit:Reason ->
            ?H:throw_error(<<"Error">>,
                <<"Agent operation failed: ", (?H:format_reason(Reason))/binary>>)
    end.

%%====================================================================
%% OTP gen_server Callbacks for Agent
%%====================================================================

init({agent_init, InitFn}) when is_tuple(InitFn), (element(1, InitFn) =:= ts_fn orelse element(1, InitFn) =:= ts_fast_fn) ->
    sunbeam_gc:mark_active(),
    try
        State = sunbeam_rt:call(InitFn, undefined, []),
        sunbeam_gc:mark_quiescent(State),
        {ok, State}
    catch
        throw:{ts_throw, ErrVal} ->
            {stop, {js_error, ErrVal}}
    end;
init({agent_init, InitVal}) ->
    sunbeam_gc:mark_quiescent(InitVal),
    {ok, InitVal}.

handle_call({agent_get, Fn}, _From, State) when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
    sunbeam_gc:mark_active(),
    try
        Res = sunbeam_rt:call(Fn, undefined, [State]),
        sunbeam_gc:barrier(Res),
        sunbeam_gc:mark_quiescent(State),
        {reply, {ok, Res}, State}
    catch
        throw:{ts_throw, ErrVal} ->
            sunbeam_gc:mark_quiescent(State),
            {reply, {js_error, ErrVal}, State}
    end;
handle_call({agent_get, undefined}, _From, State) ->
    sunbeam_gc:barrier(State),
    sunbeam_gc:mark_quiescent(State),
    {reply, {ok, State}, State};
handle_call({agent_update, Fn}, _From, State) when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
    sunbeam_gc:mark_active(),
    try
        NewState = sunbeam_rt:call(Fn, undefined, [State]),
        sunbeam_gc:mark_quiescent(NewState),
        {reply, {ok, undefined}, NewState}
    catch
        throw:{ts_throw, ErrVal} ->
            sunbeam_gc:mark_quiescent(State),
            {reply, {js_error, ErrVal}, State}
    end;
handle_call({agent_get_and_update, Fn}, _From, State) when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
    sunbeam_gc:mark_active(),
    try
        Res = sunbeam_rt:call(Fn, undefined, [State]),
        case interpret_get_and_update(Res) of
            {ok, RetVal, NewState} ->
                sunbeam_gc:barrier(RetVal),
                sunbeam_gc:mark_quiescent(NewState),
                {reply, {ok, RetVal}, NewState};
            error ->
                Err = sunbeam_rt:make_error(<<"TypeError">>,
                    <<"Agent.getAndUpdate callback must return [value, newState] or { value, state }">>),
                sunbeam_gc:mark_quiescent(State),
                {reply, {js_error, Err}, State}
        end
    catch
        throw:{ts_throw, ErrVal} ->
            sunbeam_gc:mark_quiescent(State),
            {reply, {js_error, ErrVal}, State}
    end;
handle_call(_Other, _From, State) ->
    sunbeam_gc:mark_quiescent(State),
    {reply, {ok, State}, State}.

handle_cast({agent_cast, Fn}, State) when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
    sunbeam_gc:mark_active(),
    try
        NewState = sunbeam_rt:call(Fn, undefined, [State]),
        sunbeam_gc:mark_quiescent(NewState),
        {noreply, NewState}
    catch
        throw:{ts_throw, ErrVal} ->
            exit({js_error, ErrVal})
    end;
handle_cast(_Other, State) ->
    sunbeam_gc:mark_quiescent(State),
    {noreply, State}.

handle_info(_Info, State) ->
    sunbeam_gc:mark_quiescent(State),
    {noreply, State}.

terminate(_Reason, _State) ->
    ?H:untrack_process(self()),
    ok.

code_change(_OldVsn, State, _Extra) ->
    sunbeam_gc:mark_quiescent(State),
    {ok, State}.

interpret_get_and_update({ts_arr, _} = Arr) ->
    case sunbeam_js:array_to_list(Arr) of
        [Val, NewState] -> {ok, Val, NewState};
        _ -> error
    end;
interpret_get_and_update({ts_obj, _} = Obj) ->
    case sunbeam_js:has_own_prop(Obj, <<"value">>) andalso sunbeam_js:has_own_prop(Obj, <<"state">>) of
        true ->
            {ok, sunbeam_js:get_prop(Obj, <<"value">>), sunbeam_js:get_prop(Obj, <<"state">>)};
        false ->
            error
    end;
interpret_get_and_update(_) ->
    error.

%%====================================================================
%% JS Module Construction: Task
%%====================================================================

task_module_exports() ->
    T = task_exports(),
    ?H:wrap_module_default([{<<"Task">>, T}], T).

task_exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"async">>, 1, fun(_, Args) ->
        js_task_async(sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"await">>, 1, fun(_, Args) ->
        js_task_await(
            sunbeam_rt:arg_at(Args, 0),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000)
        )
    end),
    ?H:add_fn(Obj, <<"awaitMany">>, 1, fun(_, Args) ->
        js_task_await_many(
            sunbeam_rt:arg_at(Args, 0),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000)
        )
    end),
    ?H:add_fn(Obj, <<"yield">>, 1, fun(_, Args) ->
        js_task_yield(
            sunbeam_rt:arg_at(Args, 0),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000)
        )
    end),
    ?H:add_fn(Obj, <<"shutdown">>, 1, fun(_, Args) ->
        js_task_shutdown(
            sunbeam_rt:arg_at(Args, 0),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000)
        )
    end),
    ?H:add_fn(Obj, <<"start">>, 1, fun(_, Args) ->
        Fn = sunbeam_rt:arg_at(Args, 0),
        validate_fn(Fn, <<"Task.start">>),
        sunbeam_rt:escape_req_arena(),
        Als = sunbeam_rt:capture_als(),
        spawn(fun() ->
            sunbeam_rt:install_als(Als),
            sunbeam_rt:call(Fn, undefined, [])
        end)
    end),
    ?H:add_fn(Obj, <<"startLink">>, 1, fun(_, Args) ->
        Fn = sunbeam_rt:arg_at(Args, 0),
        validate_fn(Fn, <<"Task.startLink">>),
        sunbeam_rt:escape_req_arena(),
        Als = sunbeam_rt:capture_als(),
        spawn_link(fun() ->
            sunbeam_rt:install_als(Als),
            sunbeam_rt:call(Fn, undefined, [])
        end)
    end),
    ?H:add_fn(Obj, <<"childSpec">>, 1, fun(_, Args) ->
        js_task_child_spec(Args)
    end),
    ?H:add_fn(Obj, <<"asyncStream">>, 2, fun(_, Args) ->
        js_task_async_stream(
            sunbeam_rt:arg_at(Args, 0),
            sunbeam_rt:arg_at(Args, 1),
            sunbeam_rt:arg_at(Args, 2)
        )
    end),
    ?H:add_fn(Obj, <<"parallel">>, 1, fun(_, Args) ->
        js_task_parallel(
            sunbeam_rt:arg_at(Args, 0),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000)
        )
    end),
    ?H:add_fn(Obj, <<"race">>, 1, fun(_, Args) ->
        js_task_race(
            sunbeam_rt:arg_at(Args, 0),
            ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000)
        )
    end),
    Obj.

validate_fn({ts_fn, _}, _Name) -> ok;
validate_fn({ts_fast_fn, _, _, _, _}, _Name) -> ok;
validate_fn(_, Name) ->
    ?H:throw_error(<<"TypeError">>, <<Name/binary, " requires a function">>).

js_task_async(Fn) ->
    validate_fn(Fn, <<"Task.async">>),
    sunbeam_rt:escape_req_arena(),
    Caller = self(),
    Als = sunbeam_rt:capture_als(),
    Tag = make_ref(),
    {Pid, MRef} = spawn_monitor(fun() ->
        sunbeam_rt:install_als(Als),
        try
            Val = sunbeam_rt:call(Fn, undefined, []),
            Caller ! {sunbeam_task_done, Tag, {ok, Val}}
        catch
            throw:{ts_throw, ErrVal} ->
                Caller ! {sunbeam_task_done, Tag, {js_error, ErrVal}};
            Class:Reason:Stack ->
                ErrVal = sunbeam_rt:catch_error(Class, Reason, Stack),
                Caller ! {sunbeam_task_done, Tag, {js_error, ErrVal}}
        end
    end),
    TaskId = erlang:unique_integer([positive]),
    ?H:put_meta({task_ref, TaskId}, #{pid => Pid, mref => MRef, tag => Tag, owner => Caller}),
    TaskObj = sunbeam_js:new_object([
        {<<"pid">>, Pid},
        {<<"ref">>, MRef}
    ]),
    sunbeam_js:define_property(TaskObj, <<"__sunbeam_task_id">>, #{
        value => TaskId, writable => false, enumerable => false, configurable => true
    }),
    ?H:add_fn(TaskObj, <<"await">>, 0, fun(_, Args) ->
        js_task_await(TaskObj, ?H:to_timeout(sunbeam_rt:arg_at(Args, 0), 5000))
    end),
    ?H:add_fn(TaskObj, <<"yield">>, 0, fun(_, Args) ->
        js_task_yield(TaskObj, ?H:to_timeout(sunbeam_rt:arg_at(Args, 0), 5000))
    end),
    ?H:add_fn(TaskObj, <<"shutdown">>, 0, fun(_, Args) ->
        js_task_shutdown(TaskObj, ?H:to_timeout(sunbeam_rt:arg_at(Args, 0), 5000))
    end),
    TaskObj.

get_task_info({ts_obj, _} = TaskObj) ->
    case sunbeam_js:get_prop(TaskObj, <<"__sunbeam_task_id">>) of
        TaskId when is_integer(TaskId) ->
            case ?H:get_meta({task_ref, TaskId}) of
                undefined ->
                    ?H:throw_error(<<"Error">>, <<"Task has already been awaited or shut down">>);
                Info ->
                    {TaskId, Info}
            end;
        _ ->
            ?H:throw_error(<<"TypeError">>, <<"Expected a TaskRef">>)
    end;
get_task_info(_) ->
    ?H:throw_error(<<"TypeError">>, <<"Expected a TaskRef">>).

js_task_await(TaskObj, Timeout) ->
    {TaskId, #{pid := Pid, mref := MRef, tag := Tag}} = get_task_info(TaskObj),
    receive
        {sunbeam_task_done, Tag, {ok, Val}} ->
            erlang:demonitor(MRef, [flush]),
            ?H:del_meta({task_ref, TaskId}),
            Val;
        {sunbeam_task_done, Tag, {js_error, ErrVal}} ->
            erlang:demonitor(MRef, [flush]),
            ?H:del_meta({task_ref, TaskId}),
            sunbeam_rt:throw_js(ErrVal);
        {'DOWN', MRef, process, Pid, Reason} ->
            ?H:del_meta({task_ref, TaskId}),
            receive
                {sunbeam_task_done, Tag, {ok, Val}} -> Val;
                {sunbeam_task_done, Tag, {js_error, ErrVal}} -> sunbeam_rt:throw_js(ErrVal)
            after 0 ->
                ?H:throw_error(<<"Error">>,
                    <<"Task exited abnormally: ", (?H:format_reason(Reason))/binary>>)
            end
    after Timeout ->
        erlang:demonitor(MRef, [flush]),
        exit(Pid, kill),
        ?H:del_meta({task_ref, TaskId}),
        ?H:throw_error(<<"Error">>, <<"Task.await timed out">>)
    end.

js_task_yield(TaskObj, Timeout) ->
    {TaskId, #{pid := Pid, mref := MRef, tag := Tag}} = get_task_info(TaskObj),
    receive
        {sunbeam_task_done, Tag, {ok, Val}} ->
            erlang:demonitor(MRef, [flush]),
            ?H:del_meta({task_ref, TaskId}),
            sunbeam_js:new_object([{<<"ok">>, Val}]);
        {sunbeam_task_done, Tag, {js_error, ErrVal}} ->
            erlang:demonitor(MRef, [flush]),
            ?H:del_meta({task_ref, TaskId}),
            sunbeam_js:new_object([{<<"exit">>, ErrVal}]);
        {'DOWN', MRef, process, Pid, Reason} ->
            ?H:del_meta({task_ref, TaskId}),
            receive
                {sunbeam_task_done, Tag, {ok, Val}} ->
                    sunbeam_js:new_object([{<<"ok">>, Val}]);
                {sunbeam_task_done, Tag, {js_error, ErrVal}} ->
                    sunbeam_js:new_object([{<<"exit">>, ErrVal}])
            after 0 ->
                sunbeam_js:new_object([{<<"exit">>, ?H:from_wire(Reason)}])
            end
    after Timeout ->
        null
    end.

js_task_shutdown(TaskObj, Timeout) ->
    case sunbeam_js:get_prop(TaskObj, <<"__sunbeam_task_id">>) of
        TaskId when is_integer(TaskId) ->
            case ?H:get_meta({task_ref, TaskId}) of
                undefined ->
                    null;
                #{pid := Pid, mref := MRef, tag := Tag} ->
                    %% Check if result already arrived
                    receive
                        {sunbeam_task_done, Tag, {ok, Val}} ->
                            erlang:demonitor(MRef, [flush]),
                            ?H:del_meta({task_ref, TaskId}),
                            sunbeam_js:new_object([{<<"ok">>, Val}]);
                        {sunbeam_task_done, Tag, {js_error, ErrVal}} ->
                            erlang:demonitor(MRef, [flush]),
                            ?H:del_meta({task_ref, TaskId}),
                            sunbeam_js:new_object([{<<"exit">>, ErrVal}])
                    after 0 ->
                        exit(Pid, shutdown),
                        receive
                            {sunbeam_task_done, Tag, {ok, Val}} ->
                                erlang:demonitor(MRef, [flush]),
                                ?H:del_meta({task_ref, TaskId}),
                                sunbeam_js:new_object([{<<"ok">>, Val}]);
                            {sunbeam_task_done, Tag, {js_error, ErrVal}} ->
                                erlang:demonitor(MRef, [flush]),
                                ?H:del_meta({task_ref, TaskId}),
                                sunbeam_js:new_object([{<<"exit">>, ErrVal}]);
                            {'DOWN', MRef, process, Pid, shutdown} ->
                                ?H:del_meta({task_ref, TaskId}),
                                null;
                            {'DOWN', MRef, process, Pid, Reason} ->
                                ?H:del_meta({task_ref, TaskId}),
                                sunbeam_js:new_object([{<<"exit">>, ?H:from_wire(Reason)}])
                        after Timeout ->
                            exit(Pid, kill),
                            erlang:demonitor(MRef, [flush]),
                            ?H:del_meta({task_ref, TaskId}),
                            null
                        end
                    end
            end;
        _ ->
            ?H:throw_error(<<"TypeError">>, <<"Expected a TaskRef">>)
    end.

js_task_await_many({ts_arr, _} = Arr, Timeout) ->
    Tasks = sunbeam_js:array_to_list(Arr),
    Deadline = case Timeout of
        infinity -> infinity;
        Ms -> erlang:monotonic_time(millisecond) + Ms
    end,
    Results = [
        begin
            Rem = remaining_ms(Deadline),
            js_task_await(T, Rem)
        end
        || T <- Tasks
    ],
    sunbeam_js:new_array(Results);
js_task_await_many(_, _) ->
    ?H:throw_error(<<"TypeError">>, <<"Task.awaitMany requires an array of TaskRef">>).

remaining_ms(infinity) -> infinity;
remaining_ms(Deadline) ->
    max(0, Deadline - erlang:monotonic_time(millisecond)).

js_task_child_spec(Args) ->
    Fn = sunbeam_rt:arg_at(Args, 0),
    Opts = sunbeam_rt:arg_at(Args, 1),
    validate_fn(Fn, <<"Task.childSpec">>),
    SpecKey = erlang:unique_integer([positive]),
    ?H:put_meta({task_child_spec, SpecKey}, Fn),
    Id = ?H:opt_bin(Opts, <<"id">>, <<"task_", (integer_to_binary(SpecKey))/binary>>),
    Restart = ?H:opt_bin(Opts, <<"restart">>, <<"temporary">>),
    StartFn = ?H:make_fn(fun(_, _) ->
        {ok, Pid} = start_link_task_child(SpecKey),
        Pid
    end, <<"start">>, 0),
    SpecObj = sunbeam_js:new_object([
        {<<"id">>, Id},
        {<<"start">>, StartFn},
        {<<"restart">>, Restart},
        {<<"shutdown">>, 5000},
        {<<"type">>, <<"worker">>}
    ]),
    sunbeam_js:define_property(SpecObj, <<"__sunbeam_mfa_id">>, #{
        value => SpecKey, writable => false, enumerable => false, configurable => true
    }),
    ?H:put_meta({child_mfa, SpecKey}, {?MODULE, start_link_task_child, [SpecKey]}),
    SpecObj.

start_link_task_child(SpecKey) ->
    case ?H:get_meta({task_child_spec, SpecKey}) of
        Fn when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
            Pid = spawn_link(fun() ->
                sunbeam_rt:call(Fn, undefined, [])
            end),
            {ok, Pid};
        undefined ->
            {error, {missing_task_spec, SpecKey}}
    end.

%%====================================================================
%% 16-Core Bounded-Concurrency Parallel `Task.asyncStream`
%%====================================================================

js_task_async_stream(Iterable, Fn, Opts) ->
    validate_fn(Fn, <<"Task.asyncStream">>),
    Items = materialize_iterable(Iterable),
    DefaultConc = max(1, erlang:system_info(schedulers_online)),
    MaxConc = max(1, ?H:opt_int(Opts, <<"maxConcurrency">>, DefaultConc)),
    Timeout = ?H:to_timeout(?H:opt(Opts, <<"timeout">>, undefined), 5000),
    Ordered = ?H:opt_bool(Opts, <<"ordered">>, true),
    Indexed = lists:zip(lists:seq(1, length(Items)), Items),
    Als = sunbeam_rt:capture_als(),
    StreamTag = make_ref(),
    Results = run_async_stream(Indexed, Fn, Als, StreamTag, MaxConc, Timeout, #{}, #{}, [], Ordered),
    sunbeam_js:new_array(Results).

materialize_iterable({ts_arr, _} = Arr) ->
    sunbeam_js:array_to_list(Arr);
materialize_iterable(Iterable) ->
    Iter = sunbeam_js:get_iterator(Iterable),
    collect_iter(Iter, []).

collect_iter(Iter, Acc) ->
    case sunbeam_js:iter_next(Iter) of
        {more, Val} -> collect_iter(Iter, [Val | Acc]);
        done -> lists:reverse(Acc)
    end.

run_async_stream([], _Fn, _Als, _Tag, _MaxConc, _Timeout, ActiveByPid, _ActiveByMRef, Done, Ordered)
        when map_size(ActiveByPid) =:= 0 ->
    case Ordered of
        true ->
            [Val || {_Idx, Val} <- lists:keysort(1, Done)];
        false ->
            [Val || {_Idx, Val} <- lists:reverse(Done)]
    end;
run_async_stream([{Idx, Item} | Rest], Fn, Als, StreamTag, MaxConc, Timeout, ActiveByPid, ActiveByMRef, Done, Ordered)
        when map_size(ActiveByPid) < MaxConc ->
    sunbeam_rt:escape_req_arena(),
    Caller = self(),
    {Pid, MRef} = spawn_monitor(fun() ->
        sunbeam_rt:install_als(Als),
        try
            Res = sunbeam_rt:call(Fn, undefined, [Item]),
            Caller ! {sunbeam_stream_done, StreamTag, Idx, self(), {ok, Res}}
        catch
            throw:{ts_throw, ErrVal} ->
                Caller ! {sunbeam_stream_done, StreamTag, Idx, self(), {js_error, ErrVal}};
            Class:Reason:Stack ->
                ErrVal = sunbeam_rt:catch_error(Class, Reason, Stack),
                Caller ! {sunbeam_stream_done, StreamTag, Idx, self(), {js_error, ErrVal}}
        end
    end),
    run_async_stream(
        Rest, Fn, Als, StreamTag, MaxConc, Timeout,
        ActiveByPid#{Pid => {Idx, MRef}},
        ActiveByMRef#{MRef => {Idx, Pid}},
        Done, Ordered
    );
run_async_stream(Pending, Fn, Als, StreamTag, MaxConc, Timeout, ActiveByPid, ActiveByMRef, Done, Ordered) ->
    receive
        {sunbeam_stream_done, StreamTag, Idx, WorkerPid, {ok, Val}} ->
            case maps:take(WorkerPid, ActiveByPid) of
                {{Idx, MRef}, ActiveByPid1} ->
                    erlang:demonitor(MRef, [flush]),
                    ActiveByMRef1 = maps:remove(MRef, ActiveByMRef),
                    run_async_stream(
                        Pending, Fn, Als, StreamTag, MaxConc, Timeout,
                        ActiveByPid1, ActiveByMRef1, [{Idx, Val} | Done], Ordered
                    );
                error ->
                    run_async_stream(
                        Pending, Fn, Als, StreamTag, MaxConc, Timeout,
                        ActiveByPid, ActiveByMRef, Done, Ordered
                    )
            end;
        {sunbeam_stream_done, StreamTag, _Idx, WorkerPid, {js_error, ErrVal}} ->
            ActiveByPid1 = case maps:take(WorkerPid, ActiveByPid) of
                {{_, MRef}, RestPids} ->
                    erlang:demonitor(MRef, [flush]),
                    RestPids;
                error ->
                    ActiveByPid
            end,
            kill_active_workers(ActiveByPid1),
            sunbeam_rt:throw_js(ErrVal);
        {'DOWN', MRef, process, WorkerPid, Reason} when is_map_key(MRef, ActiveByMRef) ->
            {{Idx, WorkerPid}, ActiveByMRef1} = maps:take(MRef, ActiveByMRef),
            ActiveByPid1 = maps:remove(WorkerPid, ActiveByPid),
            receive
                {sunbeam_stream_done, StreamTag, Idx, WorkerPid, {ok, Val}} ->
                    run_async_stream(
                        Pending, Fn, Als, StreamTag, MaxConc, Timeout,
                        ActiveByPid1, ActiveByMRef1, [{Idx, Val} | Done], Ordered
                    );
                {sunbeam_stream_done, StreamTag, Idx, WorkerPid, {js_error, ErrVal}} ->
                    kill_active_workers(ActiveByPid1),
                    sunbeam_rt:throw_js(ErrVal)
            after 0 ->
                kill_active_workers(ActiveByPid1),
                ?H:throw_error(<<"Error">>,
                    <<"Task.asyncStream worker exited: ", (?H:format_reason(Reason))/binary>>)
            end
    after Timeout ->
        kill_active_workers(ActiveByPid),
        ?H:throw_error(<<"Error">>, <<"Task.asyncStream timed out">>)
    end.

kill_active_workers(ActiveByPid) ->
    maps:foreach(
        fun(Pid, {_Idx, MRef}) ->
            erlang:demonitor(MRef, [flush]),
            exit(Pid, kill)
        end,
        ActiveByPid
    ).

%%====================================================================
%% Task.parallel(fns, timeoutMs?) & Task.race(fns, timeoutMs?)
%%====================================================================

js_task_parallel(FnsIterable, Timeout) ->
    Fns = materialize_iterable(FnsIterable),
    lists:foreach(fun(Fn) -> validate_fn(Fn, <<"Task.parallel">>) end, Fns),
    Tasks = [js_task_async(Fn) || Fn <- Fns],
    js_task_await_many(sunbeam_js:new_array(Tasks), Timeout).

js_task_race(FnsIterable, Timeout) ->
    Fns = materialize_iterable(FnsIterable),
    case Fns of
        [] ->
            ?H:throw_error(<<"TypeError">>, <<"Task.race requires a non-empty array of functions">>);
        _ ->
            lists:foreach(fun(Fn) -> validate_fn(Fn, <<"Task.race">>) end, Fns),
            sunbeam_rt:escape_req_arena(),
            Caller = self(),
            Als = sunbeam_rt:capture_als(),
            RaceTag = make_ref(),
            Workers = lists:foldl(
                fun(Fn, Acc) ->
                    {Pid, MRef} = spawn_monitor(fun() ->
                        sunbeam_rt:install_als(Als),
                        try
                            Val = sunbeam_rt:call(Fn, undefined, []),
                            Caller ! {sunbeam_race_done, RaceTag, self(), {ok, Val}}
                        catch
                            throw:{ts_throw, ErrVal} ->
                                Caller ! {sunbeam_race_done, RaceTag, self(), {js_error, ErrVal}};
                            Class:Reason:Stack ->
                                ErrVal = sunbeam_rt:catch_error(Class, Reason, Stack),
                                Caller ! {sunbeam_race_done, RaceTag, self(), {js_error, ErrVal}}
                        end
                    end),
                    Acc#{Pid => MRef}
                end,
                #{},
                Fns
            ),
            await_race_winner(RaceTag, Workers, Timeout)
    end.

await_race_winner(RaceTag, Workers, Timeout) ->
    receive
        {sunbeam_race_done, RaceTag, WinnerPid, {ok, Val}} ->
            cleanup_race_workers(Workers, WinnerPid),
            Val;
        {sunbeam_race_done, RaceTag, WinnerPid, {js_error, ErrVal}} ->
            cleanup_race_workers(Workers, WinnerPid),
            sunbeam_rt:throw_js(ErrVal);
        {'DOWN', _MRef, process, Pid, Reason} when is_map_key(Pid, Workers) ->
            receive
                {sunbeam_race_done, RaceTag, Pid, {ok, Val}} ->
                    cleanup_race_workers(Workers, Pid),
                    Val;
                {sunbeam_race_done, RaceTag, Pid, {js_error, ErrVal}} ->
                    cleanup_race_workers(Workers, Pid),
                    sunbeam_rt:throw_js(ErrVal)
            after 0 ->
                cleanup_race_workers(Workers, Pid),
                ?H:throw_error(<<"Error">>,
                    <<"Task.race worker exited: ", (?H:format_reason(Reason))/binary>>)
            end
    after Timeout ->
        cleanup_race_workers(Workers, undefined),
        ?H:throw_error(<<"Error">>, <<"Task.race timed out">>)
    end.

cleanup_race_workers(Workers, WinnerPid) ->
    maps:foreach(
        fun(Pid, MRef) ->
            erlang:demonitor(MRef, [flush]),
            case Pid =:= WinnerPid of
                true -> ok;
                false -> exit(Pid, kill)
            end
        end,
        Workers
    ).
