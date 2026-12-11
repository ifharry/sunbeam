%%%-------------------------------------------------------------------
%%% @doc Node.js `events` module + Web EventTarget / Event / CustomEvent /
%%% AbortController / AbortSignal.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_events).

-export([
    exports/0,
    event_emitter_ctor/0,
    event_target_ctor/0,
    event_ctor/0,
    custom_event_ctor/0,
    abort_controller_ctor/0,
    abort_signal_ctor/0,
    init_emitter/1,
    attach_emitter_methods/1,
    emit/3,
    emit0/2,
    emit1/3,
    emit2/4,
    mut_version/0,
    resolve_invoker/1,
    invoke_fast/3,
    invoke_fast1/3,
    invoke_fast2/4,
    invoke_fast3/5,
    add_listener/3,
    add_once_listener/3,
    get_listeners/2,
    mark_volatile/1,
    cleanup_volatile/1,
    delete_emitter/1,
    has_any_listeners/1
]).

-define(H, sunbeam_node_helpers).
-define(DEFAULT_MAX_LISTENERS, 10).
-define(EE_VER_PT_KEY, sunbeam_ee_mut_version_atomics).

%%====================================================================
%% Module Exports
%%====================================================================

exports() ->
    case ?H:state_get(mod_events) of
        undefined ->
            EE = event_emitter_ctor(),
            ET = event_target_ctor(),
            Ev = event_ctor(),
            CEv = custom_event_ctor(),
            AC = abort_controller_ctor(),
            AS = abort_signal_ctor(),
            OnceFn = static_once_fn(),
            OnFn = static_on_fn(),
            GetListenersFn = static_get_listeners_fn(),
            SetMaxFn = static_set_max_listeners_fn(),
            AddAbortFn = static_add_abort_listener_fn(),
            ?H:set(EE, <<"EventEmitter">>, EE),
            ?H:set(EE, <<"EventTarget">>, ET),
            ?H:set(EE, <<"Event">>, Ev),
            ?H:set(EE, <<"CustomEvent">>, CEv),
            ?H:set(EE, <<"AbortController">>, AC),
            ?H:set(EE, <<"AbortSignal">>, AS),
            ?H:set(EE, <<"once">>, OnceFn),
            ?H:set(EE, <<"on">>, OnFn),
            ?H:set(EE, <<"getEventListeners">>, GetListenersFn),
            ?H:set(EE, <<"setMaxListeners">>, SetMaxFn),
            ?H:set(EE, <<"addAbortListener">>, AddAbortFn),
            ?H:set(EE, <<"defaultMaxListeners">>, ?DEFAULT_MAX_LISTENERS),
            ?H:set(EE, <<"default">>, EE),
            ?H:state_put(mod_events, EE),
            EE;
        Cached ->
            Cached
    end.

%%====================================================================
%% EventEmitter State & Operations
%%====================================================================

%% Internal emitter state stored in ETS under {ee_state, Obj}:
%% #{listeners => #{EventKey => [{ListenerFn, OnceBool}]},
%%   order => [EventKey],
%%   max_listeners => integer()}

init_emitter(Obj) ->
    %% Lazy initialization: ee_state is allocated in ETS only when the first
    %% listener or maxListeners setting is attached!
    Obj.

%% Mark a short-lived per-request emitter (e.g. HTTP req/res) as volatile:
%% its listeners live in ETS (so async/spawned handlers always see them
%% without races), NEVER cache in ee_fast, and NEVER bump global ee_mut_version
%% (avoiding cross-core cache invalidation across all 16-64 schedulers!).
mark_volatile(Obj) ->
    erlang:put({ee_volatile, Obj}, untouched),
    ok.

cleanup_volatile(Obj) ->
    case erlang:erase({ee_volatile, Obj}) of
        touched -> ?H:obj_state_del(ee_state, Obj);
        _ -> ok
    end,
    ok.

delete_emitter(Obj) ->
    erlang:erase({ee_volatile, Obj}),
    ?H:obj_state_del(ee_state, Obj),
    ok.

get_ee_state_raw(Obj) ->
    ?H:obj_state_get(ee_state, Obj).

get_ee_state(Obj) ->
    case ?H:obj_state_get(ee_state, Obj) of
        undefined ->
            #{listeners => #{}, order => [], max_listeners => ?DEFAULT_MAX_LISTENERS};
        St ->
            St
    end.

ee_ver_atomics() ->
    case persistent_term:get(?EE_VER_PT_KEY, undefined) of
        undefined ->
            Ref = atomics:new(1, [{signed, false}]),
            persistent_term:put(?EE_VER_PT_KEY, Ref),
            Ref;
        Ref ->
            Ref
    end.

mut_version() ->
    atomics:get(ee_ver_atomics(), 1).

bump_ee_version() ->
    atomics:add(ee_ver_atomics(), 1, 1),
    ok.

put_ee_state({_, {lref, _, _}} = Obj, St) ->
    case erlang:get({ee_volatile, Obj}) of
        undefined -> ok;
        _ -> erlang:put({ee_volatile, Obj}, touched)
    end,
    ?H:obj_state_put(ee_state, Obj, St#{volatile => true}),
    ok;
put_ee_state(Obj, St) ->
    case erlang:get({ee_volatile, Obj}) of
        undefined ->
            case maps:get(volatile, St, false) of
                true ->
                    ?H:obj_state_put(ee_state, Obj, St),
                    ok;
                false ->
                    ?H:obj_state_put(ee_state, Obj, St),
                    bump_ee_version()
            end;
        _ ->
            erlang:put({ee_volatile, Obj}, touched),
            ?H:obj_state_put(ee_state, Obj, St#{volatile => true}),
            ok
    end.

norm_event_key(Key) when is_binary(Key) -> Key;
norm_event_key({ts_sym, _, _} = Sym) -> Sym;
norm_event_key(Key) -> ?H:to_bin(Key).

add_listener(Obj, EventKey, ListenerFn) ->
    do_add_listener(Obj, EventKey, ListenerFn, false, append).

add_once_listener(Obj, EventKey, ListenerFn) ->
    do_add_listener(Obj, EventKey, ListenerFn, true, append).

do_add_listener(Obj, EventKey0, ListenerFn, Once, Mode) ->
    case ?H:is_callable(ListenerFn) of
        false -> ?H:throw_type_error(<<"The \"listener\" argument must be of type function">>);
        true -> ok
    end,
    sunbeam_rt:maybe_escape_for_target(Obj, ListenerFn),
    Key = norm_event_key(EventKey0),
    OnceTag = case Once of
        false -> false;
        true -> atomics:new(1, [{signed, false}])
    end,
    Entry = {ListenerFn, OnceTag},
    case get_ee_state_raw(Obj) of
        undefined ->
            put_ee_state(Obj, #{
                listeners => #{Key => [Entry]},
                order => [Key],
                max_listeners => ?DEFAULT_MAX_LISTENERS
            }),
            Obj;
        St ->
            ListenersMap = maps:get(listeners, St),
            HasNewListener = Key =/= <<"newListener">> andalso
                case maps:find(<<"newListener">>, ListenersMap) of
                    {ok, [_ | _]} -> true;
                    _ -> false
                end,
            case HasNewListener of
                false ->
                    {Updated, NewOrder} = case maps:find(Key, ListenersMap) of
                        error ->
                            {[Entry], maps:get(order, St) ++ [Key]};
                        {ok, []} ->
                            {[Entry], case lists:member(Key, maps:get(order, St)) of true -> maps:get(order, St); false -> maps:get(order, St) ++ [Key] end};
                        {ok, Existing} ->
                            Up = case Mode of
                                append -> Existing ++ [Entry];
                                prepend -> [Entry | Existing]
                            end,
                            {Up, maps:get(order, St)}
                    end,
                    put_ee_state(Obj, St#{
                        listeners => ListenersMap#{Key => Updated},
                        order => NewOrder
                    }),
                    Obj;
                true ->
                    emit(Obj, <<"newListener">>, [Key, ListenerFn]),
                    St2 = get_ee_state(Obj),
                    LMap2 = maps:get(listeners, St2),
                    Ord2 = maps:get(order, St2),
                    Existing2 = maps:get(Key, LMap2, []),
                    Updated2 = case Mode of
                        append -> Existing2 ++ [Entry];
                        prepend -> [Entry | Existing2]
                    end,
                    NewOrder2 = case lists:member(Key, Ord2) of
                        true -> Ord2;
                        false -> Ord2 ++ [Key]
                    end,
                    put_ee_state(Obj, St2#{
                        listeners => LMap2#{Key => Updated2},
                        order => NewOrder2
                    }),
                    Obj
            end
    end.

do_remove_listener(Obj, EventKey0, ListenerFn) ->
    Key = norm_event_key(EventKey0),
    St = get_ee_state(Obj),
    ListenersMap = maps:get(listeners, St),
    case maps:get(Key, ListenersMap, []) of
        [] ->
            Obj;
        Existing ->
            %% Remove last matching listener (Node.js semantics)
            {NewList, Removed} = remove_last_matching(Existing, ListenerFn),
            case Removed of
                false ->
                    Obj;
                true ->
                    {NewMap, NewOrder} = case NewList of
                        [] ->
                            {maps:remove(Key, ListenersMap), lists:delete(Key, maps:get(order, St))};
                        _ ->
                            {ListenersMap#{Key => NewList}, maps:get(order, St)}
                    end,
                    put_ee_state(Obj, St#{listeners => NewMap, order => NewOrder}),
                    case Key =/= <<"removeListener">> andalso maps:get(<<"removeListener">>, NewMap, []) =/= [] of
                        true -> emit(Obj, <<"removeListener">>, [Key, ListenerFn]);
                        false -> ok
                    end,
                    Obj
            end
    end.

remove_last_matching(List, Target) ->
    case remove_first_matching(lists:reverse(List), Target, []) of
        {RevRest, true} -> {lists:reverse(RevRest), true};
        {_, false} -> {List, false}
    end.

remove_first_matching([], _Target, Acc) ->
    {lists:reverse(Acc), false};
remove_first_matching([{Fn, _} | T], Target, Acc) when Fn =:= Target ->
    {lists:reverse(Acc) ++ T, true};
remove_first_matching([H | T], Target, Acc) ->
    remove_first_matching(T, Target, [H | Acc]).

do_remove_all_listeners(Obj, undefined) ->
    St = get_ee_state(Obj),
    put_ee_state(Obj, St#{listeners => #{}, order => []}),
    Obj;
do_remove_all_listeners(Obj, EventKey0) ->
    Key = norm_event_key(EventKey0),
    St = get_ee_state(Obj),
    LMap = maps:remove(Key, maps:get(listeners, St)),
    Ord = lists:delete(Key, maps:get(order, St)),
    put_ee_state(Obj, St#{listeners => LMap, order => Ord}),
    Obj.

resolve_invoker({ts_fast_fn, Tag, F, _Name, _Arity}) ->
    case Tag of
        direct0 -> {rd0, F};
        direct1 -> {rd1, F};
        direct2 -> {rd2, F};
        direct3 -> {rd3, F};
        direct_this0 -> {rdt0, F};
        direct_this1 -> {rdt1, F};
        direct_this2 -> {rdt2, F};
        direct_this3 -> {rdt3, F}
    end;
resolve_invoker({ts_fn, Ref} = Fn) ->
    case sunbeam_rt:resolve_fn_call(Ref) of
        {ok, arrow, {fun2, F}} -> {afun2, F};
        {ok, arrow, {mfa, M, F, Env}} -> {amfa, M, F, Env};
        {ok, arrow, {native, F}} -> {afun2, F};
        {ok, arrow, {direct0, F}} -> {ad0, F};
        {ok, arrow, {direct1, F}} -> {ad1, F};
        {ok, arrow, {direct2, F}} -> {ad2, F};
        {ok, arrow, {direct3, F}} -> {ad3, F};
        {ok, arrow, {direct_this0, F}} -> {adt0, F};
        {ok, arrow, {direct_this1, F}} -> {adt1, F};
        {ok, arrow, {direct_this2, F}} -> {adt2, F};
        {ok, arrow, {direct_this3, F}} -> {adt3, F};
        {ok, regular, {fun2, F}} -> {rfun2, F};
        {ok, method, {fun2, F}} -> {rfun2, F};
        {ok, regular, {mfa, M, F, Env}} -> {rmfa, M, F, Env};
        {ok, method, {mfa, M, F, Env}} -> {rmfa, M, F, Env};
        {ok, regular, {native, F}} -> {rfun2, F};
        {ok, method, {native, F}} -> {rfun2, F};
        {ok, regular, {direct0, F}} -> {rd0, F};
        {ok, method, {direct0, F}} -> {rd0, F};
        {ok, regular, {direct1, F}} -> {rd1, F};
        {ok, method, {direct1, F}} -> {rd1, F};
        {ok, regular, {direct2, F}} -> {rd2, F};
        {ok, method, {direct2, F}} -> {rd2, F};
        {ok, regular, {direct3, F}} -> {rd3, F};
        {ok, method, {direct3, F}} -> {rd3, F};
        {ok, regular, {direct_this0, F}} -> {rdt0, F};
        {ok, method, {direct_this0, F}} -> {rdt0, F};
        {ok, regular, {direct_this1, F}} -> {rdt1, F};
        {ok, method, {direct_this1, F}} -> {rdt1, F};
        {ok, regular, {direct_this2, F}} -> {rdt2, F};
        {ok, method, {direct_this2, F}} -> {rdt2, F};
        {ok, regular, {direct_this3, F}} -> {rdt3, F};
        {ok, method, {direct_this3, F}} -> {rdt3, F};
        _ -> {generic, Fn}
    end;
resolve_invoker(Fn) ->
    {generic, Fn}.

invoke_fast({afun2, F}, Obj, ArgsList) ->
    F(Obj, ArgsList);
invoke_fast({amfa, M, F, Env}, Obj, ArgsList) ->
    M:F(Obj, ArgsList, Env);
invoke_fast({ad0, F}, _Obj, _ArgsList) ->
    F();
invoke_fast({ad1, F}, _Obj, []) -> F(undefined);
invoke_fast({ad1, F}, _Obj, [A0 | _]) -> F(A0);
invoke_fast({ad2, F}, _Obj, []) -> F(undefined, undefined);
invoke_fast({ad2, F}, _Obj, [A0]) -> F(A0, undefined);
invoke_fast({ad2, F}, _Obj, [A0, A1 | _]) -> F(A0, A1);
invoke_fast({ad3, F}, _Obj, []) -> F(undefined, undefined, undefined);
invoke_fast({ad3, F}, _Obj, [A0]) -> F(A0, undefined, undefined);
invoke_fast({ad3, F}, _Obj, [A0, A1]) -> F(A0, A1, undefined);
invoke_fast({ad3, F}, _Obj, [A0, A1, A2 | _]) -> F(A0, A1, A2);
invoke_fast({adt0, F}, Obj, _ArgsList) ->
    F(Obj);
invoke_fast({adt1, F}, Obj, []) -> F(Obj, undefined);
invoke_fast({adt1, F}, Obj, [A0 | _]) -> F(Obj, A0);
invoke_fast({adt2, F}, Obj, []) -> F(Obj, undefined, undefined);
invoke_fast({adt2, F}, Obj, [A0]) -> F(Obj, A0, undefined);
invoke_fast({adt2, F}, Obj, [A0, A1 | _]) -> F(Obj, A0, A1);
invoke_fast({adt3, F}, Obj, []) -> F(Obj, undefined, undefined, undefined);
invoke_fast({adt3, F}, Obj, [A0]) -> F(Obj, A0, undefined, undefined);
invoke_fast({adt3, F}, Obj, [A0, A1]) -> F(Obj, A0, A1, undefined);
invoke_fast({adt3, F}, Obj, [A0, A1, A2 | _]) -> F(Obj, A0, A1, A2);
invoke_fast({rd0, F}, _Obj, _ArgsList) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F();
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F() after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast({rd1, F}, _Obj, Args) ->
    A0 = case Args of [X0 | _] -> X0; [] -> undefined end,
    case erlang:get(sunbeam_new_target) of
        undefined -> F(A0);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(A0) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast({rd2, F}, _Obj, Args) ->
    {A0, A1} = case Args of [X0, X1 | _] -> {X0, X1}; [X0] -> {X0, undefined}; [] -> {undefined, undefined} end,
    case erlang:get(sunbeam_new_target) of
        undefined -> F(A0, A1);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(A0, A1) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast({rd3, F}, _Obj, Args) ->
    {A0, A1, A2} = case Args of
        [X0, X1, X2 | _] -> {X0, X1, X2};
        [X0, X1] -> {X0, X1, undefined};
        [X0] -> {X0, undefined, undefined};
        [] -> {undefined, undefined, undefined}
    end,
    case erlang:get(sunbeam_new_target) of
        undefined -> F(A0, A1, A2);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(A0, A1, A2) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast({rdt0, F}, Obj, _ArgsList) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(Obj);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(Obj) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast({rdt1, F}, Obj, Args) ->
    A0 = case Args of [X0 | _] -> X0; [] -> undefined end,
    case erlang:get(sunbeam_new_target) of
        undefined -> F(Obj, A0);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(Obj, A0) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast({rdt2, F}, Obj, Args) ->
    {A0, A1} = case Args of [X0, X1 | _] -> {X0, X1}; [X0] -> {X0, undefined}; [] -> {undefined, undefined} end,
    case erlang:get(sunbeam_new_target) of
        undefined -> F(Obj, A0, A1);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(Obj, A0, A1) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast({rdt3, F}, Obj, Args) ->
    {A0, A1, A2} = case Args of
        [X0, X1, X2 | _] -> {X0, X1, X2};
        [X0, X1] -> {X0, X1, undefined};
        [X0] -> {X0, undefined, undefined};
        [] -> {undefined, undefined, undefined}
    end,
    case erlang:get(sunbeam_new_target) of
        undefined -> F(Obj, A0, A1, A2);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(Obj, A0, A1, A2) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast({rfun2, F}, Obj, ArgsList) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(Obj, ArgsList);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(Obj, ArgsList)
            after erlang:put(sunbeam_new_target, PrevNT)
            end
    end;
invoke_fast({rmfa, M, F, Env}, Obj, ArgsList) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> M:F(Obj, ArgsList, Env);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try M:F(Obj, ArgsList, Env)
            after erlang:put(sunbeam_new_target, PrevNT)
            end
    end;
invoke_fast({generic, Fn}, Obj, ArgsList) ->
    ?H:call(Fn, Obj, ArgsList).

invoke_fast1({ad1, F}, _Obj, A0) -> F(A0);
invoke_fast1({ad0, F}, _Obj, _A0) -> F();
invoke_fast1({ad2, F}, _Obj, A0) -> F(A0, undefined);
invoke_fast1({ad3, F}, _Obj, A0) -> F(A0, undefined, undefined);
invoke_fast1({adt1, F}, Obj, A0) -> F(Obj, A0);
invoke_fast1({adt0, F}, Obj, _A0) -> F(Obj);
invoke_fast1({adt2, F}, Obj, A0) -> F(Obj, A0, undefined);
invoke_fast1({adt3, F}, Obj, A0) -> F(Obj, A0, undefined, undefined);
invoke_fast1({rd1, F}, _Obj, A0) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(A0);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(A0) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast1({rdt1, F}, Obj, A0) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(Obj, A0);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(Obj, A0) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast1(Inv, Obj, A0) ->
    invoke_fast(Inv, Obj, [A0]).

invoke_fast2({ad2, F}, _Obj, A0, A1) -> F(A0, A1);
invoke_fast2({ad3, F}, _Obj, A0, A1) -> F(A0, A1, undefined);
invoke_fast2({ad1, F}, _Obj, A0, _A1) -> F(A0);
invoke_fast2({ad0, F}, _Obj, _A0, _A1) -> F();
invoke_fast2({adt2, F}, Obj, A0, A1) -> F(Obj, A0, A1);
invoke_fast2({adt3, F}, Obj, A0, A1) -> F(Obj, A0, A1, undefined);
invoke_fast2({adt1, F}, Obj, A0, _A1) -> F(Obj, A0);
invoke_fast2({adt0, F}, Obj, _A0, _A1) -> F(Obj);
invoke_fast2({rd2, F}, _Obj, A0, A1) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(A0, A1);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(A0, A1) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast2({rd3, F}, _Obj, A0, A1) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(A0, A1, undefined);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(A0, A1, undefined) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast2({rdt2, F}, Obj, A0, A1) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(Obj, A0, A1);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(Obj, A0, A1) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast2({rdt3, F}, Obj, A0, A1) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(Obj, A0, A1, undefined);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(Obj, A0, A1, undefined) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast2(Inv, Obj, A0, A1) ->
    invoke_fast(Inv, Obj, [A0, A1]).

invoke_fast3({ad3, F}, _Obj, A0, A1, A2) -> F(A0, A1, A2);
invoke_fast3({ad2, F}, _Obj, A0, A1, _A2) -> F(A0, A1);
invoke_fast3({ad1, F}, _Obj, A0, _A1, _A2) -> F(A0);
invoke_fast3({ad0, F}, _Obj, _A0, _A1, _A2) -> F();
invoke_fast3({adt3, F}, Obj, A0, A1, A2) -> F(Obj, A0, A1, A2);
invoke_fast3({adt2, F}, Obj, A0, A1, _A2) -> F(Obj, A0, A1);
invoke_fast3({adt1, F}, Obj, A0, _A1, _A2) -> F(Obj, A0);
invoke_fast3({adt0, F}, Obj, _A0, _A1, _A2) -> F(Obj);
invoke_fast3({rd3, F}, _Obj, A0, A1, A2) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(A0, A1, A2);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(A0, A1, A2) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast3({rdt3, F}, Obj, A0, A1, A2) ->
    case erlang:get(sunbeam_new_target) of
        undefined -> F(Obj, A0, A1, A2);
        PrevNT ->
            erlang:erase(sunbeam_new_target),
            try F(Obj, A0, A1, A2) after erlang:put(sunbeam_new_target, PrevNT) end
    end;
invoke_fast3(Inv, Obj, A0, A1, A2) ->
    invoke_fast(Inv, Obj, [A0, A1, A2]).

invoke_fast_list([], _Obj, _ArgsList) -> ok;
invoke_fast_list([Inv | Rest], Obj, ArgsList) ->
    invoke_fast(Inv, Obj, ArgsList),
    invoke_fast_list(Rest, Obj, ArgsList).

emit({_, {lref, _, _}} = Obj, EventKey0, ArgsList) ->
    Key = norm_event_key(EventKey0),
    case erlang:get({ee_volatile, Obj}) of
        untouched ->
            emit_no_listeners(Key, ArgsList);
        _ ->
            emit_uncached(Obj, Key, ArgsList, 0)
    end;
emit(Obj, EventKey0, ArgsList) ->
    Key = norm_event_key(EventKey0),
    case erlang:get({ee_volatile, Obj}) of
        untouched ->
            emit_no_listeners(Key, ArgsList);
        touched ->
            emit_uncached(Obj, Key, ArgsList, 0);
        undefined ->
            Ver = mut_version(),
            case erlang:get({ee_fast, Obj, Key}) of
                {Ver, Inv1} ->
                    invoke_fast(Inv1, Obj, ArgsList),
                    true;
                {Ver, Inv1, Inv2} ->
                    invoke_fast(Inv1, Obj, ArgsList),
                    invoke_fast(Inv2, Obj, ArgsList),
                    true;
                {Ver, list, InvList} ->
                    invoke_fast_list(InvList, Obj, ArgsList),
                    true;
                _ ->
                    emit_uncached(Obj, Key, ArgsList, Ver)
            end
    end.

emit0(Obj, EventKey0) ->
    emit(Obj, EventKey0, []).

emit1({_, {lref, _, _}} = Obj, EventKey0, A1) ->
    emit(Obj, EventKey0, [A1]);
emit1(Obj, EventKey0, A1) ->
    Key = norm_event_key(EventKey0),
    case erlang:get({ee_volatile, Obj}) of
        untouched ->
            emit_no_listeners(Key, [A1]);
        touched ->
            emit_uncached(Obj, Key, [A1], 0);
        undefined ->
            Ver = mut_version(),
            case erlang:get({ee_fast, Obj, Key}) of
                {Ver, Inv1} ->
                    invoke_fast1(Inv1, Obj, A1),
                    true;
                {Ver, Inv1, Inv2} ->
                    invoke_fast1(Inv1, Obj, A1),
                    invoke_fast1(Inv2, Obj, A1),
                    true;
                {Ver, list, InvList} ->
                    invoke_fast_list(InvList, Obj, [A1]),
                    true;
                _ ->
                    emit_uncached(Obj, Key, [A1], Ver)
            end
    end.

emit2({_, {lref, _, _}} = Obj, EventKey0, A1, A2) ->
    emit(Obj, EventKey0, [A1, A2]);
emit2(Obj, EventKey0, A1, A2) ->
    Key = norm_event_key(EventKey0),
    case erlang:get({ee_volatile, Obj}) of
        untouched ->
            emit_no_listeners(Key, [A1, A2]);
        touched ->
            emit_uncached(Obj, Key, [A1, A2], 0);
        undefined ->
            Ver = mut_version(),
            case erlang:get({ee_fast, Obj, Key}) of
                {Ver, Inv1} ->
                    invoke_fast2(Inv1, Obj, A1, A2),
                    true;
                {Ver, Inv1, Inv2} ->
                    invoke_fast2(Inv1, Obj, A1, A2),
                    invoke_fast2(Inv2, Obj, A1, A2),
                    true;
                {Ver, list, InvList} ->
                    invoke_fast_list(InvList, Obj, [A1, A2]),
                    true;
                _ ->
                    emit_uncached(Obj, Key, [A1, A2], Ver)
            end
    end.

emit_uncached(Obj, Key, ArgsList, Ver) ->
    case ?H:obj_state_get(ee_state, Obj) of
        undefined ->
            emit_no_listeners(Key, ArgsList);
        St ->
            IsVolatile = maps:get(volatile, St, false) orelse sunbeam_rt:is_local_ref(Obj),
            ListenersMap = maps:get(listeners, St),
            case maps:find(Key, ListenersMap) of
                error ->
                    emit_no_listeners(Key, ArgsList);
                {ok, []} ->
                    emit_no_listeners(Key, ArgsList);
                {ok, [{Fn, false}]} ->
                    case IsVolatile of
                        true ->
                            ?H:call(Fn, Obj, ArgsList);
                        false ->
                            Inv1 = resolve_invoker(Fn),
                            erlang:put({ee_fast, Obj, Key}, {Ver, Inv1}),
                            invoke_fast(Inv1, Obj, ArgsList)
                    end,
                    true;
                {ok, [{Fn1, false}, {Fn2, false}]} ->
                    case IsVolatile of
                        true ->
                            ?H:call(Fn1, Obj, ArgsList),
                            ?H:call(Fn2, Obj, ArgsList);
                        false ->
                            Inv1 = resolve_invoker(Fn1),
                            Inv2 = resolve_invoker(Fn2),
                            erlang:put({ee_fast, Obj, Key}, {Ver, Inv1, Inv2}),
                            invoke_fast(Inv1, Obj, ArgsList),
                            invoke_fast(Inv2, Obj, ArgsList)
                    end,
                    true;
                {ok, [{Fn, OnceRef}]} ->
                    NewMap = maps:remove(Key, ListenersMap),
                    NewOrder = lists:delete(Key, maps:get(order, St)),
                    put_ee_state(Obj, St#{listeners => NewMap, order => NewOrder}),
                    call_entry_safe(Fn, OnceRef, Obj, ArgsList),
                    true;
                {ok, Entries} ->
                    case has_once_listener(Entries) of
                        false ->
                            case IsVolatile of
                                true ->
                                    call_entries(Entries, Obj, ArgsList);
                                false ->
                                    InvList = [resolve_invoker(F) || {F, false} <- Entries],
                                    erlang:put({ee_fast, Obj, Key}, {Ver, list, InvList}),
                                    invoke_fast_list(InvList, Obj, ArgsList)
                            end,
                            true;
                        true ->
                            Remaining = [E || {_Fn, OnceTag} = E <- Entries, OnceTag =:= false],
                            {NewMap, NewOrder} = case Remaining of
                                [] ->
                                    {maps:remove(Key, ListenersMap), lists:delete(Key, maps:get(order, St))};
                                _ ->
                                    {ListenersMap#{Key => Remaining}, maps:get(order, St)}
                            end,
                            put_ee_state(Obj, St#{listeners => NewMap, order => NewOrder}),
                            call_entries(Entries, Obj, ArgsList),
                            true
                    end
            end
    end.

get_listeners(Obj, EventKey0) ->
    Key = norm_event_key(EventKey0),
    case get_ee_state_raw(Obj) of
        undefined -> [];
        St -> maps:get(Key, maps:get(listeners, St), [])
    end.

has_any_listeners(Obj) ->
    case get_ee_state_raw(Obj) of
        #{listeners := LMap} when map_size(LMap) > 0 -> true;
        _ -> false
    end.

emit_no_listeners(<<"error">>, ArgsList) ->
    Err = case ArgsList of
        [E | _] -> E;
        [] -> ?H:make_error(<<"Error">>, <<"Unhandled error.">>)
    end,
    sunbeam_rt:throw_js(Err);
emit_no_listeners(_, _) ->
    false.

has_once_listener([]) -> false;
has_once_listener([{_, false} | T]) -> has_once_listener(T);
has_once_listener([_ | _]) -> true.

call_entry_safe(Fn, false, Obj, Args) ->
    ?H:call(Fn, Obj, Args);
call_entry_safe(Fn, true, Obj, Args) ->
    ?H:call(Fn, Obj, Args);
call_entry_safe(Fn, OnceRef, Obj, Args) ->
    case atomics:compare_exchange(OnceRef, 1, 0, 1) of
        ok -> ?H:call(Fn, Obj, Args);
        _ -> undefined
    end.

call_entries([], _Obj, _Args) -> ok;
call_entries([{Fn, OnceTag} | T], Obj, Args) ->
    call_entry_safe(Fn, OnceTag, Obj, Args),
    call_entries(T, Obj, Args).

%%====================================================================
%% EventEmitter Constructor & Prototype
%%====================================================================

event_emitter_ctor() ->
    case ?H:pt_get(ctor_event_emitter) of
        undefined ->
            Ctor = ?H:ctor(<<"EventEmitter">>, fun(This, _Args) ->
                init_emitter(This)
            end, undefined),
            install_ee_methods_on_class(Ctor),
            ?H:pt_put(ctor_event_emitter, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

install_ee_methods_on_class(Ctor) ->
    OnFn = fun(This, Args) ->
        do_add_listener(This, ?H:arg(Args, 0), ?H:arg(Args, 1), false, append)
    end,
    ?H:method(Ctor, <<"on">>, OnFn),
    ?H:method(Ctor, <<"addListener">>, OnFn),
    ?H:method(Ctor, <<"once">>, fun(This, Args) ->
        do_add_listener(This, ?H:arg(Args, 0), ?H:arg(Args, 1), true, append)
    end),
    ?H:method(Ctor, <<"prependListener">>, fun(This, Args) ->
        do_add_listener(This, ?H:arg(Args, 0), ?H:arg(Args, 1), false, prepend)
    end),
    ?H:method(Ctor, <<"prependOnceListener">>, fun(This, Args) ->
        do_add_listener(This, ?H:arg(Args, 0), ?H:arg(Args, 1), true, prepend)
    end),
    OffFn = fun(This, Args) ->
        do_remove_listener(This, ?H:arg(Args, 0), ?H:arg(Args, 1))
    end,
    ?H:method(Ctor, <<"off">>, OffFn),
    ?H:method(Ctor, <<"removeListener">>, OffFn),
    ?H:method(Ctor, <<"removeAllListeners">>, fun(This, Args) ->
        do_remove_all_listeners(This, ?H:arg(Args, 0))
    end),
    ?H:method(Ctor, <<"emit">>, fun(This, Args) ->
        case Args of
            [] -> false;
            [Ev | Rest] -> emit(This, Ev, Rest)
        end
    end),
    ?H:method(Ctor, <<"listeners">>, fun(This, Args) ->
        Key = norm_event_key(?H:arg(Args, 0)),
        St = get_ee_state(This),
        Entries = maps:get(Key, maps:get(listeners, St), []),
        ?H:list_to_arr([Fn || {Fn, _} <- Entries])
    end),
    ?H:method(Ctor, <<"rawListeners">>, fun(This, Args) ->
        Key = norm_event_key(?H:arg(Args, 0)),
        St = get_ee_state(This),
        Entries = maps:get(Key, maps:get(listeners, St), []),
        ?H:list_to_arr([Fn || {Fn, _} <- Entries])
    end),
    ?H:method(Ctor, <<"listenerCount">>, fun(This, Args) ->
        Key = norm_event_key(?H:arg(Args, 0)),
        St = get_ee_state(This),
        length(maps:get(Key, maps:get(listeners, St), []))
    end),
    ?H:method(Ctor, <<"eventNames">>, fun(This, _Args) ->
        St = get_ee_state(This),
        ?H:list_to_arr(maps:get(order, St))
    end),
    ?H:method(Ctor, <<"setMaxListeners">>, fun(This, Args) ->
        N = ?H:to_int(?H:arg(Args, 0), ?DEFAULT_MAX_LISTENERS),
        if
            N < 0 -> ?H:throw_range_error(<<"The value of \"n\" is out of range">>);
            true ->
                St = get_ee_state(This),
                put_ee_state(This, St#{max_listeners => N}),
                This
        end
    end),
    ?H:method(Ctor, <<"getMaxListeners">>, fun(This, _Args) ->
        St = get_ee_state(This),
        maps:get(max_listeners, St, ?DEFAULT_MAX_LISTENERS)
    end),
    ?H:static_method(Ctor, <<"listenerCount">>, fun(_This, Args) ->
        Emitter = ?H:arg(Args, 0),
        EvName = ?H:arg(Args, 1),
        Key = norm_event_key(EvName),
        St = get_ee_state(Emitter),
        length(maps:get(Key, maps:get(listeners, St), []))
    end),
    ok.

attach_emitter_methods(Obj) ->
    init_emitter(Obj),
    EE = event_emitter_ctor(),
    EEProto = ?H:get(EE, <<"prototype">>),
    case ?H:is_nullish(EEProto) of
        true -> ok;
        false ->
            CurProto = sunbeam_js:get_proto(Obj),
            ObjProto = ?H:get(sunbeam_rt:get_global(<<"Object">>), <<"prototype">>),
            if
                CurProto =:= EEProto ->
                    ok;
                CurProto =:= null; CurProto =:= undefined; CurProto =:= ObjProto ->
                    sunbeam_js:set_proto(Obj, EEProto);
                true ->
                    %% Preserve Obj's class prototype (e.g. MessagePort.prototype)
                    %% and inherit EventEmitter.prototype beneath it if not already chained
                    case ?H:is_callable(?H:get(CurProto, <<"emit">>)) of
                        true -> ok;
                        false -> sunbeam_js:set_proto(CurProto, EEProto)
                    end
            end
    end,
    Obj.

%%====================================================================
%% Static events.once / events.on / getEventListeners / setMaxListeners
%%====================================================================

static_once_fn() ->
    ?H:fn(fun(_This, Args) ->
        Emitter = ?H:arg(Args, 0),
        EventName = ?H:arg(Args, 1),
        Opts = ?H:arg(Args, 2),
        {Prom, Resolve, Reject} = ?H:make_deferred(),
        SettledRef = ?H:state_new(false),
        OnEvent = ?H:fn(fun(_, EvArgs) ->
            case ?H:state_get(SettledRef, false) of
                true -> undefined;
                false ->
                    ?H:state_put(SettledRef, true),
                    Resolve(?H:list_to_arr(EvArgs)),
                    undefined
            end
        end, <<"onEvent">>),
        OnError = ?H:fn(fun(_, ErrArgs) ->
            case ?H:state_get(SettledRef, false) of
                true -> undefined;
                false ->
                    ?H:state_put(SettledRef, true),
                    Reject(?H:arg(ErrArgs, 0)),
                    undefined
            end
        end, <<"onError">>),
        %% Check AbortSignal option
        Signal = case ?H:is_nullish(Opts) of
            true -> undefined;
            false -> ?H:get(Opts, <<"signal">>)
        end,
        case ?H:is_nullish(Signal) of
            false ->
                case ?H:get(Signal, <<"aborted">>) of
                    true ->
                        ?H:state_put(SettledRef, true),
                        Reject(?H:get(Signal, <<"reason">>, ?H:make_error(<<"AbortError">>, <<"The operation was aborted">>)));
                    _ ->
                        ?H:call_method(Signal, <<"addEventListener">>, [
                            <<"abort">>,
                            ?H:fn(fun(_, _) ->
                                case ?H:state_get(SettledRef, false) of
                                    true -> undefined;
                                    false ->
                                        ?H:state_put(SettledRef, true),
                                        Reject(?H:get(Signal, <<"reason">>, ?H:make_error(<<"AbortError">>, <<"The operation was aborted">>))),
                                        undefined
                                end
                            end, <<"onAbort">>)
                        ])
                end;
            true -> ok
        end,
        case ?H:state_get(SettledRef, false) of
            true ->
                Prom;
            false ->
                case ?H:is_callable(?H:get(Emitter, <<"once">>)) of
                    true ->
                        ?H:call_method(Emitter, <<"once">>, [EventName, OnEvent]),
                        case norm_event_key(EventName) =/= <<"error">> of
                            true -> ?H:call_method(Emitter, <<"once">>, [<<"error">>, OnError]);
                            false -> ok
                        end;
                    false ->
                        %% EventTarget fallback
                        ?H:call_method(Emitter, <<"addEventListener">>, [
                            EventName,
                            OnEvent,
                            ?H:new_obj([{<<"once">>, true}])
                        ])
                end,
                Prom
        end
    end, <<"once">>, 2).

static_on_fn() ->
    ?H:fn(fun(_This, Args) ->
        Emitter = ?H:arg(Args, 0),
        EventName = ?H:arg(Args, 1),
        QRef = ?H:state_new(#{queue => [], waiters => [], done => false, error => undefined}),
        Listener = ?H:fn(fun(_, EvArgs) ->
            St = ?H:state_get(QRef),
            Val = ?H:list_to_arr(EvArgs),
            case maps:get(waiters, St) of
                [{Resolve, _Reject} | Rest] ->
                    ?H:state_put(QRef, St#{waiters => Rest}),
                    Resolve(?H:new_obj([{<<"value">>, Val}, {<<"done">>, false}]));
                [] ->
                    ?H:state_put(QRef, St#{queue => maps:get(queue, St) ++ [Val]})
            end,
            undefined
        end, <<"onEvent">>),
        ?H:call_method(Emitter, <<"on">>, [EventName, Listener]),
        Iter = ?H:new_obj([
            {<<"next">>, ?H:fn(fun(_, _) ->
                St = ?H:state_get(QRef),
                case maps:get(queue, St) of
                    [H | T] ->
                        ?H:state_put(QRef, St#{queue => T}),
                        ?H:resolved_promise(?H:new_obj([{<<"value">>, H}, {<<"done">>, false}]));
                    [] ->
                        case maps:get(done, St) of
                            true ->
                                ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]));
                            false ->
                                {P, Res, Rej} = ?H:make_deferred(),
                                ?H:state_put(QRef, St#{waiters => maps:get(waiters, St) ++ [{Res, Rej}]}),
                                P
                        end
                end
            end, <<"next">>)},
            {<<"return">>, ?H:fn(fun(_, _) ->
                St = ?H:state_get(QRef),
                ?H:state_put(QRef, St#{done => true, waiters => []}),
                ?H:call_method(Emitter, <<"off">>, [EventName, Listener]),
                lists:foreach(fun({Res, _}) ->
                    Res(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
                end, maps:get(waiters, St)),
                ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
            end, <<"return">>)}
        ]),
        AsyncIterSym = sunbeam_builtins:well_known_symbol(async_iterator),
        ?H:set(Iter, AsyncIterSym, ?H:fn(fun(Self, _) -> Self end, <<"[Symbol.asyncIterator]">>)),
        Iter
    end, <<"on">>, 2).

static_get_listeners_fn() ->
    ?H:fn(fun(_This, Args) ->
        Target = ?H:arg(Args, 0),
        EventName = ?H:arg(Args, 1),
        case ?H:obj_state_get(ee_state, Target) of
            undefined ->
                case ?H:obj_state_get(et_state, Target) of
                    undefined -> ?H:list_to_arr([]);
                    ETMap ->
                        Key = ?H:to_bin(EventName),
                        Entries = maps:get(Key, ETMap, []),
                        ?H:list_to_arr([Fn || {Fn, _} <- Entries])
                end;
            St ->
                Key = norm_event_key(EventName),
                Entries = maps:get(Key, maps:get(listeners, St), []),
                ?H:list_to_arr([Fn || {Fn, _} <- Entries])
        end
    end, <<"getEventListeners">>, 2).

static_set_max_listeners_fn() ->
    ?H:fn(fun(_This, Args) ->
        N = ?H:to_int(?H:arg(Args, 0), ?DEFAULT_MAX_LISTENERS),
        Targets = case Args of
            [_ | Rest] -> Rest;
            [] -> []
        end,
        lists:foreach(fun(T) ->
            case ?H:is_callable(?H:get(T, <<"setMaxListeners">>)) of
                true -> ?H:call_method(T, <<"setMaxListeners">>, [N]);
                false -> ok
            end
        end, Targets),
        undefined
    end, <<"setMaxListeners">>, 1).

static_add_abort_listener_fn() ->
    ?H:fn(fun(_This, Args) ->
        Signal = ?H:arg(Args, 0),
        Fn = ?H:arg(Args, 1),
        case ?H:get(Signal, <<"aborted">>) of
            true ->
                ?H:next_tick(fun() -> ?H:call(Fn, undefined, []) end);
            _ ->
                ?H:call_method(Signal, <<"addEventListener">>, [<<"abort">>, Fn, ?H:new_obj([{<<"once">>, true}])])
        end,
        DisposeSym = sunbeam_builtins:well_known_symbol(dispose),
        Obj = ?H:new_obj([]),
        ?H:set(Obj, DisposeSym, ?H:fn(fun(_, _) ->
            ?H:call_method(Signal, <<"removeEventListener">>, [<<"abort">>, Fn]),
            undefined
        end, <<"[Symbol.dispose]">>)),
        Obj
    end, <<"addAbortListener">>, 2).

%%====================================================================
%% Web Standard: Event, CustomEvent, EventTarget
%%====================================================================

event_ctor() ->
    case ?H:state_get(ctor_event) of
        undefined ->
            Ctor = ?H:ctor(<<"Event">>, fun(This, Args) ->
                Type = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Init = ?H:arg(Args, 1),
                Bubbles = ?H:to_bool(?H:get(Init, <<"bubbles">>, false)),
                Cancelable = ?H:to_bool(?H:get(Init, <<"cancelable">>, false)),
                Composed = ?H:to_bool(?H:get(Init, <<"composed">>, false)),
                ?H:set(This, <<"type">>, Type),
                ?H:set(This, <<"bubbles">>, Bubbles),
                ?H:set(This, <<"cancelable">>, Cancelable),
                ?H:set(This, <<"composed">>, Composed),
                ?H:set(This, <<"defaultPrevented">>, false),
                ?H:set(This, <<"cancelBubble">>, false),
                ?H:set(This, <<"returnValue">>, true),
                ?H:set(This, <<"target">>, null),
                ?H:set(This, <<"currentTarget">>, null),
                ?H:set(This, <<"srcElement">>, null),
                ?H:set(This, <<"eventPhase">>, 0),
                ?H:set(This, <<"isTrusted">>, false),
                ?H:set(This, <<"timeStamp">>, float(erlang:monotonic_time(microsecond)) / 1000.0),
                ?H:obj_state_put(ev_stop_imm, This, false),
                This
            end, undefined),
            ?H:method(Ctor, <<"preventDefault">>, fun(This, _Args) ->
                case ?H:get(This, <<"cancelable">>) of
                    true ->
                        ?H:set(This, <<"defaultPrevented">>, true),
                        ?H:set(This, <<"returnValue">>, false);
                    _ -> ok
                end,
                undefined
            end),
            ?H:method(Ctor, <<"stopPropagation">>, fun(This, _Args) ->
                ?H:set(This, <<"cancelBubble">>, true),
                undefined
            end),
            ?H:method(Ctor, <<"stopImmediatePropagation">>, fun(This, _Args) ->
                ?H:set(This, <<"cancelBubble">>, true),
                ?H:obj_state_put(ev_stop_imm, This, true),
                undefined
            end),
            ?H:method(Ctor, <<"composedPath">>, fun(This, _Args) ->
                case ?H:get(This, <<"currentTarget">>) of
                    null -> ?H:list_to_arr([]);
                    undefined -> ?H:list_to_arr([]);
                    T -> ?H:list_to_arr([T])
                end
            end),
            Proto = ?H:get(Ctor, <<"prototype">>),
            PhaseConsts = [
                {<<"NONE">>, 0},
                {<<"CAPTURING_PHASE">>, 1},
                {<<"AT_TARGET">>, 2},
                {<<"BUBBLING_PHASE">>, 3}
            ],
            lists:foreach(fun({Name, Val}) ->
                Desc = #{value => Val, writable => false, enumerable => true, configurable => false},
                sunbeam_js:define_property(Ctor, Name, Desc),
                case ?H:is_nullish(Proto) of
                    false -> sunbeam_js:define_property(Proto, Name, Desc);
                    true -> ok
                end
            end, PhaseConsts),
            ?H:state_put(ctor_event, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

custom_event_ctor() ->
    case ?H:state_get(ctor_custom_event) of
        undefined ->
            EvCtor = event_ctor(),
            Ctor = ?H:ctor(<<"CustomEvent">>, fun(This, Args) ->
                Type = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Init = ?H:arg(Args, 1),
                ?H:set(This, <<"type">>, Type),
                ?H:set(This, <<"bubbles">>, ?H:to_bool(?H:get(Init, <<"bubbles">>, false))),
                ?H:set(This, <<"cancelable">>, ?H:to_bool(?H:get(Init, <<"cancelable">>, false))),
                ?H:set(This, <<"composed">>, ?H:to_bool(?H:get(Init, <<"composed">>, false))),
                ?H:set(This, <<"defaultPrevented">>, false),
                ?H:set(This, <<"target">>, null),
                ?H:set(This, <<"currentTarget">>, null),
                ?H:set(This, <<"detail">>, ?H:get(Init, <<"detail">>, null)),
                ?H:set(This, <<"timeStamp">>, float(erlang:monotonic_time(microsecond)) / 1000.0),
                This
            end, EvCtor),
            ?H:state_put(ctor_custom_event, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

event_target_ctor() ->
    case ?H:state_get(ctor_event_target) of
        undefined ->
            Ctor = ?H:ctor(<<"EventTarget">>, fun(This, _Args) ->
                ?H:obj_state_put(et_state, This, #{}),
                This
            end, undefined),
            ?H:method(Ctor, <<"addEventListener">>, fun(This, Args) ->
                Type = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Listener = ?H:arg(Args, 1),
                Opts = ?H:arg(Args, 2),
                case ?H:is_nullish(Listener) of
                    true -> undefined;
                    false ->
                        Once = case is_boolean(Opts) of
                            true -> false;
                            false -> ?H:to_bool(?H:get(Opts, <<"once">>, false))
                        end,
                        Map = ?H:obj_state_get(et_state, This, #{}),
                        Existing = maps:get(Type, Map, []),
                        Already = lists:any(fun({Fn, _}) -> Fn =:= Listener end, Existing),
                        case Already of
                            true -> ok;
                            false ->
                                ?H:obj_state_put(et_state, This, Map#{Type => Existing ++ [{Listener, Once}]})
                        end,
                        undefined
                end
            end),
            ?H:method(Ctor, <<"removeEventListener">>, fun(This, Args) ->
                Type = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Listener = ?H:arg(Args, 1),
                Map = ?H:obj_state_get(et_state, This, #{}),
                Existing = maps:get(Type, Map, []),
                Filtered = [E || {Fn, _} = E <- Existing, Fn =/= Listener],
                ?H:obj_state_put(et_state, This, Map#{Type => Filtered}),
                undefined
            end),
            ?H:method(Ctor, <<"dispatchEvent">>, fun(This, Args) ->
                Ev = ?H:arg(Args, 0),
                Type = ?H:to_bin(?H:get(Ev, <<"type">>, <<>>)),
                ?H:set(Ev, <<"target">>, This),
                ?H:set(Ev, <<"currentTarget">>, This),
                ?H:set(Ev, <<"eventPhase">>, 2),
                Map = ?H:obj_state_get(et_state, This, #{}),
                Entries = maps:get(Type, Map, []),
                Remaining = [E || {_, Once} = E <- Entries, Once =:= false],
                ?H:obj_state_put(et_state, This, Map#{Type => Remaining}),
                %% Invoke on<type> handler if present
                OnProp = <<"on", Type/binary>>,
                case ?H:get(This, OnProp) of
                    OnFn when element(1, OnFn) =:= ts_fn; element(1, OnFn) =:= ts_fast_fn ->
                        ?H:call(OnFn, This, [Ev]);
                    _ -> ok
                end,
                dispatch_et_entries(This, Ev, Entries),
                not ?H:to_bool(?H:get(Ev, <<"defaultPrevented">>, false))
            end),
            ?H:state_put(ctor_event_target, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

dispatch_et_entries(_This, _Ev, []) -> ok;
dispatch_et_entries(This, Ev, [{Listener, _Once} | Rest]) ->
    case ?H:obj_state_get(ev_stop_imm, Ev, false) of
        true -> ok;
        false ->
            case ?H:is_callable(Listener) of
                true -> ?H:call(Listener, This, [Ev]);
                false ->
                    case ?H:get(Listener, <<"handleEvent">>) of
                        HF when element(1, HF) =:= ts_fn; element(1, HF) =:= ts_fast_fn ->
                            ?H:call(HF, Listener, [Ev]);
                        _ -> ok
                    end
            end,
            dispatch_et_entries(This, Ev, Rest)
    end.

%%====================================================================
%% AbortSignal & AbortController
%%====================================================================

abort_signal_ctor() ->
    case ?H:state_get(ctor_abort_signal) of
        undefined ->
            ET = event_target_ctor(),
            Ctor = ?H:ctor(<<"AbortSignal">>, fun(This, _Args) ->
                ?H:obj_state_put(et_state, This, #{}),
                ?H:set(This, <<"aborted">>, false),
                ?H:set(This, <<"reason">>, undefined),
                ?H:set(This, <<"onabort">>, null),
                This
            end, ET),
            ?H:method(Ctor, <<"throwIfAborted">>, fun(This, _Args) ->
                case ?H:get(This, <<"aborted">>) of
                    true ->
                        sunbeam_rt:throw_js(?H:get(This, <<"reason">>));
                    _ ->
                        undefined
                end
            end),
            ?H:static_method(Ctor, <<"abort">>, fun(_This, Args) ->
                Sig = ?H:construct(Ctor, []),
                Reason = case ?H:arg(Args, 0) of
                    undefined ->
                        E = ?H:make_error(<<"AbortError">>, <<"This operation was aborted">>),
                        ?H:set(E, <<"code">>, 20),
                        E;
                    R -> R
                end,
                trigger_abort(Sig, Reason),
                Sig
            end),
            ?H:static_method(Ctor, <<"timeout">>, fun(_This, Args) ->
                Ms = max(0, ?H:to_int(?H:arg(Args, 0), 0)),
                Sig = ?H:construct(Ctor, []),
                sunbeam_event_loop:ensure_started(),
                TimerId = sunbeam_event_loop:set_timeout(fun() ->
                    E = ?H:make_error(<<"TimeoutError">>, <<"The operation was aborted due to timeout">>),
                    ?H:set(E, <<"code">>, 23),
                    trigger_abort(Sig, E)
                end, Ms),
                sunbeam_event_loop:unref_timer(TimerId),
                Sig
            end),
            ?H:static_method(Ctor, <<"any">>, fun(_This, Args) ->
                Signals = ?H:arr_to_list(?H:arg(Args, 0, [])),
                OutSig = ?H:construct(Ctor, []),
                lists:foreach(fun(S) ->
                    case ?H:get(OutSig, <<"aborted">>) of
                        true -> ok;
                        _ ->
                            case ?H:get(S, <<"aborted">>) of
                                true ->
                                    trigger_abort(OutSig, ?H:get(S, <<"reason">>));
                                _ ->
                                    ?H:call_method(S, <<"addEventListener">>, [
                                        <<"abort">>,
                                        ?H:fn(fun(_, _) ->
                                            trigger_abort(OutSig, ?H:get(S, <<"reason">>)),
                                            undefined
                                        end, <<"onAnyAbort">>)
                                    ])
                            end
                    end
                end, Signals),
                OutSig
            end),
            ?H:state_put(ctor_abort_signal, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

trigger_abort(Sig, Reason) ->
    case ?H:get(Sig, <<"aborted">>) of
        true -> ok;
        _ ->
            ?H:set(Sig, <<"aborted">>, true),
            ?H:set(Sig, <<"reason">>, Reason),
            Ev = ?H:construct(event_ctor(), [<<"abort">>]),
            ?H:call_method(Sig, <<"dispatchEvent">>, [Ev]),
            ok
    end.

abort_controller_ctor() ->
    case ?H:state_get(ctor_abort_controller) of
        undefined ->
            Ctor = ?H:ctor(<<"AbortController">>, fun(This, _Args) ->
                Sig = ?H:construct(abort_signal_ctor(), []),
                ?H:set(This, <<"signal">>, Sig),
                This
            end, undefined),
            ?H:method(Ctor, <<"abort">>, fun(This, Args) ->
                Sig = ?H:get(This, <<"signal">>),
                Reason = case ?H:arg(Args, 0) of
                    undefined ->
                        E = ?H:make_error(<<"AbortError">>, <<"This operation was aborted">>),
                        ?H:set(E, <<"code">>, 20),
                        E;
                    R -> R
                end,
                trigger_abort(Sig, Reason),
                undefined
            end),
            ?H:state_put(ctor_abort_controller, Ctor),
            Ctor;
        Cached ->
            Cached
    end.
