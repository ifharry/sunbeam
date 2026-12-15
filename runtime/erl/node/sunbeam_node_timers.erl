%%%-------------------------------------------------------------------
%%% @doc Node.js `timers` and `timers/promises` modules.
%%% Backed by `sunbeam_event_loop`.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_timers).

-export([
    exports/0,
    promises_exports/0,
    set_timeout_fn/0,
    clear_timeout_fn/0,
    set_interval_fn/0,
    clear_interval_fn/0,
    set_immediate_fn/0,
    clear_immediate_fn/0
]).

-define(H, sunbeam_node_helpers).

exports() ->
    case ?H:state_get(mod_timers) of
        undefined ->
            Proms = promises_exports(),
            Mod = ?H:make_module([
                {<<"setTimeout">>, set_timeout_fn()},
                {<<"clearTimeout">>, clear_timeout_fn()},
                {<<"setInterval">>, set_interval_fn()},
                {<<"clearInterval">>, clear_interval_fn()},
                {<<"setImmediate">>, set_immediate_fn()},
                {<<"clearImmediate">>, clear_immediate_fn()},
                {<<"promises">>, Proms}
            ]),
            ?H:state_put(mod_timers, Mod),
            Mod;
        Cached ->
            Cached
    end.

promises_exports() ->
    case ?H:state_get(mod_timers_promises) of
        undefined ->
            Mod = ?H:make_module([
                {<<"setTimeout">>, ?H:fn(fun(_, Args) -> promises_set_timeout(Args) end, <<"setTimeout">>, 2)},
                {<<"setImmediate">>, ?H:fn(fun(_, Args) -> promises_set_immediate(Args) end, <<"setImmediate">>, 1)},
                {<<"setInterval">>, ?H:fn(fun(_, Args) -> promises_set_interval(Args) end, <<"setInterval">>, 2)}
            ]),
            ?H:state_put(mod_timers_promises, Mod),
            Mod;
        Cached ->
            Cached
    end.

%%====================================================================
%% Global / Callback Timer Functions
%%====================================================================

set_timeout_fn() ->
    ?H:fn(fun(_This, Args) ->
        Cb = ?H:arg(Args, 0),
        Ms = max(0, ?H:to_int(?H:arg(Args, 1), 0)),
        ExtraArgs = case length(Args) > 2 of
            true -> lists:nthtail(2, Args);
            false -> []
        end,
        case ?H:is_callable(Cb) of
            false -> ?H:throw_type_error(<<"Callback must be a function">>);
            true -> ok
        end,
        ?H:flush_arena_node_state(),
        sunbeam_event_loop:ensure_started(),
        Thunk = fun() -> ?H:call(Cb, undefined, ExtraArgs) end,
        TimerId = sunbeam_event_loop:set_timeout(Thunk, Ms),
        make_timer_handle(TimerId, timeout, Thunk, Ms)
    end, <<"setTimeout">>, 2).

clear_timeout_fn() ->
    ?H:fn(fun(_This, Args) ->
        clear_handle(?H:arg(Args, 0)),
        undefined
    end, <<"clearTimeout">>, 1).

set_interval_fn() ->
    ?H:fn(fun(_This, Args) ->
        Cb = ?H:arg(Args, 0),
        Ms = max(1, ?H:to_int(?H:arg(Args, 1), 1)),
        ExtraArgs = case length(Args) > 2 of
            true -> lists:nthtail(2, Args);
            false -> []
        end,
        case ?H:is_callable(Cb) of
            false -> ?H:throw_type_error(<<"Callback must be a function">>);
            true -> ok
        end,
        ?H:flush_arena_node_state(),
        sunbeam_event_loop:ensure_started(),
        Thunk = fun() -> ?H:call(Cb, undefined, ExtraArgs) end,
        TimerId = sunbeam_event_loop:set_interval(Thunk, Ms),
        make_timer_handle(TimerId, interval, Thunk, Ms)
    end, <<"setInterval">>, 2).

clear_interval_fn() ->
    ?H:fn(fun(_This, Args) ->
        clear_handle(?H:arg(Args, 0)),
        undefined
    end, <<"clearInterval">>, 1).

set_immediate_fn() ->
    ?H:fn(fun(_This, Args) ->
        Cb = ?H:arg(Args, 0),
        ExtraArgs = case length(Args) > 1 of
            true -> lists:nthtail(1, Args);
            false -> []
        end,
        case ?H:is_callable(Cb) of
            false -> ?H:throw_type_error(<<"Callback must be a function">>);
            true -> ok
        end,
        ?H:flush_arena_node_state(),
        sunbeam_event_loop:ensure_started(),
        Thunk = fun() -> ?H:call(Cb, undefined, ExtraArgs) end,
        TimerId = sunbeam_event_loop:set_immediate(Thunk),
        make_timer_handle(TimerId, immediate, Thunk, 0)
    end, <<"setImmediate">>, 1).

clear_immediate_fn() ->
    ?H:fn(fun(_This, Args) ->
        clear_handle(?H:arg(Args, 0)),
        undefined
    end, <<"clearImmediate">>, 1).

timer_handle_proto() ->
    case ?H:pt_get(proto_timer_handle) of
        undefined ->
            Ctor = ?H:ctor(<<"Timeout">>, fun(This, _Args) -> This end, undefined),
            ?H:method(Ctor, <<"ref">>, fun(Self, _) ->
                Info = ?H:obj_state_get(timer_info, Self),
                sunbeam_event_loop:ref_timer(maps:get(id, Info)),
                ?H:obj_state_put(timer_info, Self, Info#{refed => true}),
                Self
            end),
            ?H:method(Ctor, <<"unref">>, fun(Self, _) ->
                Info = ?H:obj_state_get(timer_info, Self),
                sunbeam_event_loop:unref_timer(maps:get(id, Info)),
                ?H:obj_state_put(timer_info, Self, Info#{refed => false}),
                Self
            end),
            ?H:method(Ctor, <<"hasRef">>, fun(Self, _) ->
                Info = ?H:obj_state_get(timer_info, Self, #{}),
                maps:get(refed, Info, false)
            end),
            ?H:method(Ctor, <<"refresh">>, fun(Self, _) ->
                Info = ?H:obj_state_get(timer_info, Self),
                sunbeam_event_loop:clear_timer(maps:get(id, Info)),
                NewId = case maps:get(kind, Info) of
                    timeout -> sunbeam_event_loop:set_timeout(maps:get(thunk, Info), maps:get(ms, Info));
                    interval -> sunbeam_event_loop:set_interval(maps:get(thunk, Info), maps:get(ms, Info));
                    immediate -> sunbeam_event_loop:set_immediate(maps:get(thunk, Info))
                end,
                ?H:obj_state_put(timer_info, Self, Info#{id => NewId}),
                case ?H:get(Self, <<"_id">>) of
                    NumId when is_integer(NumId) -> ?H:state_put({timer_by_num, NumId}, NewId);
                    _ -> ok
                end,
                Self
            end),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ToPrimSym = sunbeam_builtins:well_known_symbol(to_primitive),
            ?H:set(Proto, ToPrimSym, ?H:fn(fun(Self, _) -> ?H:get(Self, <<"_id">>, 0) end, <<"[Symbol.toPrimitive]">>)),
            ?H:pt_put(proto_timer_handle, Proto),
            Proto;
        Cached ->
            Cached
    end.

make_timer_handle(TimerId, Kind, Thunk, Ms) ->
    NumId = if is_integer(TimerId) -> TimerId; true -> erlang:unique_integer([positive]) end,
    Handle = ?H:new_obj_proto(timer_handle_proto(), [
        {<<"_id">>, NumId},
        {<<"_destroyed">>, false}
    ]),
    ?H:obj_state_put(timer_info, Handle, #{id => TimerId, kind => Kind, thunk => Thunk, ms => Ms, refed => true}),
    Handle.

clear_handle(undefined) -> ok;
clear_handle(null) -> ok;
clear_handle(N) when is_integer(N) ->
    case ?H:state_get({timer_by_num, N}) of
        undefined -> sunbeam_event_loop:clear_timer(N);
        RealId ->
            ?H:state_del({timer_by_num, N}),
            sunbeam_event_loop:clear_timer(RealId)
    end,
    ok;
clear_handle(F) when is_float(F) ->
    clear_handle(trunc(F));
clear_handle(Handle) ->
    case ?H:obj_state_get(timer_info, Handle) of
        undefined -> ok;
        Info ->
            ?H:set(Handle, <<"_destroyed">>, true),
            case ?H:get(Handle, <<"_id">>) of
                NumId when is_integer(NumId) -> ?H:state_del({timer_by_num, NumId});
                _ -> ok
            end,
            sunbeam_event_loop:clear_timer(maps:get(id, Info)),
            ok
    end.

%%====================================================================
%% timers/promises
%%====================================================================

promises_set_timeout(Args) ->
    Ms = max(0, ?H:to_int(?H:arg(Args, 0), 0)),
    Val = ?H:arg(Args, 1, undefined),
    Opts = ?H:arg(Args, 2),
    case ?H:is_nullish(Opts) of
        true ->
            %% Zero-closure fast path when no AbortSignal / ref option is passed
            Prom = sunbeam_builtins:promise_new(),
            sunbeam_event_loop:ensure_started(),
            _TimerId = sunbeam_event_loop:set_timeout(fun() ->
                sunbeam_builtins:promise_resolve(Prom, Val)
            end, Ms),
            Prom;
        false ->
            {Prom, Resolve, Reject} = ?H:make_deferred(),
            Signal = ?H:get(Opts, <<"signal">>),
            case not ?H:is_nullish(Signal) andalso ?H:get(Signal, <<"aborted">>) =:= true of
                true ->
                    Reject(?H:get(Signal, <<"reason">>, ?H:make_error(<<"AbortError">>, <<"The operation was aborted">>))),
                    Prom;
                false ->
                    sunbeam_event_loop:ensure_started(),
                    SettledRef = ?H:state_new(false),
                    TimerId = sunbeam_event_loop:set_timeout(fun() ->
                        case ?H:state_get(SettledRef, false) of
                            true -> ok;
                            false ->
                                ?H:state_put(SettledRef, true),
                                Resolve(Val)
                        end
                    end, Ms),
                    case ?H:get(Opts, <<"ref">>) of
                        false -> sunbeam_event_loop:unref_timer(TimerId);
                        _ -> ok
                    end,
                    case ?H:is_nullish(Signal) of
                        false ->
                            ?H:call_method(Signal, <<"addEventListener">>, [
                                <<"abort">>,
                                ?H:fn(fun(_, _) ->
                                    case ?H:state_get(SettledRef, false) of
                                        true -> undefined;
                                        false ->
                                            ?H:state_put(SettledRef, true),
                                            sunbeam_event_loop:clear_timer(TimerId),
                                            Reject(?H:get(Signal, <<"reason">>, ?H:make_error(<<"AbortError">>, <<"The operation was aborted">>))),
                                            undefined
                                    end
                                end, <<"onAbort">>)
                            ]);
                        true -> ok
                    end,
                    Prom
            end
    end.

promises_set_immediate(Args) ->
    Val = ?H:arg(Args, 0, undefined),
    Opts = ?H:arg(Args, 1),
    Signal = case ?H:is_nullish(Opts) of true -> undefined; false -> ?H:get(Opts, <<"signal">>) end,
    case not ?H:is_nullish(Signal) andalso ?H:get(Signal, <<"aborted">>) =:= true of
        true ->
            ?H:rejected_promise(?H:get(Signal, <<"reason">>, ?H:make_error(<<"AbortError">>, <<"The operation was aborted">>)));
        false ->
            Prom = sunbeam_builtins:promise_new(),
            sunbeam_event_loop:ensure_started(),
            _TimerId = sunbeam_event_loop:set_immediate(fun() ->
                sunbeam_builtins:promise_resolve(Prom, Val)
            end),
            Prom
    end.

promises_set_interval(Args) ->
    Ms = max(1, ?H:to_int(?H:arg(Args, 0), 1)),
    Val = ?H:arg(Args, 1, undefined),
    Opts = ?H:arg(Args, 2),
    Signal = case ?H:is_nullish(Opts) of true -> undefined; false -> ?H:get(Opts, <<"signal">>) end,
    StRef = ?H:state_new(#{closed => false, timer => undefined, waiters => [], ticks => 0}),
    sunbeam_event_loop:ensure_started(),
    TimerId = sunbeam_event_loop:set_interval(fun() ->
        St = ?H:state_get(StRef),
        case maps:get(closed, St) of
            true -> ok;
            false ->
                case maps:get(waiters, St) of
                    [Res | Rest] ->
                        ?H:state_put(StRef, St#{waiters => Rest}),
                        Res(?H:new_obj([{<<"value">>, Val}, {<<"done">>, false}]));
                    [] ->
                        ?H:state_put(StRef, St#{ticks => maps:get(ticks, St) + 1})
                end
        end
    end, Ms),
    St0 = ?H:state_get(StRef),
    ?H:state_put(StRef, St0#{timer => TimerId}),
    CloseFn = fun() ->
        St = ?H:state_get(StRef),
        sunbeam_event_loop:clear_timer(maps:get(timer, St)),
        ?H:state_put(StRef, St#{closed => true, waiters => []}),
        lists:foreach(fun(Res) ->
            Res(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
        end, maps:get(waiters, St))
    end,
    case ?H:is_nullish(Signal) of
        false ->
            case ?H:get(Signal, <<"aborted">>) of
                true -> CloseFn();
                _ ->
                    ?H:call_method(Signal, <<"addEventListener">>, [
                        <<"abort">>,
                        ?H:fn(fun(_, _) -> CloseFn(), undefined end, <<"onAbort">>)
                    ])
            end;
        true -> ok
    end,
    Iter = ?H:new_obj([
        {<<"next">>, ?H:fn(fun(_, _) ->
            St = ?H:state_get(StRef),
            case maps:get(closed, St) of
                true ->
                    ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]));
                false ->
                    case maps:get(ticks, St) of
                        N when N > 0 ->
                            ?H:state_put(StRef, St#{ticks => N - 1}),
                            ?H:resolved_promise(?H:new_obj([{<<"value">>, Val}, {<<"done">>, false}]));
                        0 ->
                            {P, Res, _Rej} = ?H:make_deferred(),
                            ?H:state_put(StRef, St#{waiters => maps:get(waiters, St) ++ [Res]}),
                            P
                    end
            end
        end, <<"next">>)},
        {<<"return">>, ?H:fn(fun(_, _) ->
            CloseFn(),
            ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
        end, <<"return">>)}
    ]),
    AsyncIterSym = sunbeam_builtins:well_known_symbol(async_iterator),
    ?H:set(Iter, AsyncIterSym, ?H:fn(fun(Self, _) -> Self end, <<"[Symbol.asyncIterator]">>)),
    Iter.
