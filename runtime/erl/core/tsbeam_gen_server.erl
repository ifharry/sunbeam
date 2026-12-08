%%%-------------------------------------------------------------------
%%% @doc Real OTP gen_server behaviour wrapper for TypeScript modules
%%% ("otp:tsbeam_gen_server"), supporting local & global registration,
%%% ergonomic JS object or OTP tuple returns, distributed Erlang
%%% (disterl) cross-node calls/casts, and event-loop handle refcounting.
%%%-------------------------------------------------------------------
-module(tsbeam_gen_server).
-behaviour(gen_server).

%% Public API (both snake_case and camelCase for TS ergonomics)
-export([
    start_link/2,
    start_link/3,
    start_link/4,
    startLink/2,
    startLink/3,
    startLink/4,
    start/2,
    start/3,
    start/4,
    call/2,
    call/3,
    cast/2,
    stop/1,
    stop/2,
    stop/3,
    reply/2,
    ref/1,
    unref/1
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

-record(gs_state, {
    mode = erl :: js | erl,
    callbacks :: term(),
    user_state :: term()
}).

%%====================================================================
%% Public API
%%====================================================================

startLink(Callbacks, InitArg) -> start_link(Callbacks, InitArg).
startLink(NameSpec, Callbacks, InitArg) -> start_link(NameSpec, Callbacks, InitArg).
startLink(NameSpec, Callbacks, InitArg, Opts) -> start_link(NameSpec, Callbacks, InitArg, Opts).

start_link(Callbacks, InitArg) ->
    start_link(undefined, Callbacks, InitArg, []).

start_link(NameSpec, Callbacks, InitArg) ->
    start_link(NameSpec, Callbacks, InitArg, []).

start_link(NameSpec, Callbacks, InitArg, Opts) ->
    Res = case normalize_name_spec(NameSpec) of
        unnamed ->
            gen_server:start_link(?MODULE, {Callbacks, InitArg}, normalize_opts(Opts));
        RegName ->
            gen_server:start_link(RegName, ?MODULE, {Callbacks, InitArg}, normalize_opts(Opts))
    end,
    track_started(Res).

start(Callbacks, InitArg) ->
    start(undefined, Callbacks, InitArg, []).

start(NameSpec, Callbacks, InitArg) ->
    start(NameSpec, Callbacks, InitArg, []).

start(NameSpec, Callbacks, InitArg, Opts) ->
    Res = case normalize_name_spec(NameSpec) of
        unnamed ->
            gen_server:start(?MODULE, {Callbacks, InitArg}, normalize_opts(Opts));
        RegName ->
            gen_server:start(RegName, ?MODULE, {Callbacks, InitArg}, normalize_opts(Opts))
    end,
    track_started(Res).

call(ServerRef, Request) ->
    gen_server:call(normalize_server_ref(ServerRef), Request).

call(ServerRef, Request, Timeout) ->
    gen_server:call(normalize_server_ref(ServerRef), Request, Timeout).

cast(ServerRef, Msg) ->
    gen_server:cast(normalize_server_ref(ServerRef), Msg).

stop(ServerRef) ->
    gen_server:stop(normalize_server_ref(ServerRef)).

stop(ServerRef, Reason) ->
    gen_server:stop(normalize_server_ref(ServerRef), normalize_stop_reason(Reason), infinity).

stop(ServerRef, Reason, Timeout) ->
    gen_server:stop(normalize_server_ref(ServerRef), normalize_stop_reason(Reason), Timeout).

reply(From, Reply) ->
    gen_server:reply(From, Reply).

ref(Pid) when is_pid(Pid) ->
    tsbeam_event_loop:add_ref({tsbeam_gen_server, Pid}),
    ok;
ref(_) ->
    ok.

unref(Pid) when is_pid(Pid) ->
    tsbeam_event_loop:remove_ref({tsbeam_gen_server, Pid}),
    ok;
unref(_) ->
    ok.

%%====================================================================
%% gen_server Callbacks
%%====================================================================

init({RawCallbacks, RawInitArg}) ->
    {Mode, Callbacks} = case tsbeam_js:is_object_like(RawCallbacks) of
        true -> {js, RawCallbacks};
        false -> {erl, normalize_callbacks(RawCallbacks)}
    end,
    InitArg = case {Mode, RawInitArg} of
        {js, {js_init_arg, JsVal}} -> JsVal;
        {js, ErlVal} -> tsbeam_otp:from_erlang(ErlVal);
        {erl, {js_init_arg, JsVal}} -> tsbeam_otp:to_erlang(JsVal);
        {erl, ErlVal} -> ErlVal
    end,
    tsbeam_event_loop:add_ref({tsbeam_gen_server, self()}),
    case find_cb(Mode, Callbacks, [<<"init">>, init]) of
        undefined ->
            {ok, #gs_state{mode = Mode, callbacks = Callbacks, user_state = InitArg}};
        InitFun ->
            Res = invoke_cb(Mode, Callbacks, InitFun, [InitArg]),
            interpret_init_result(Mode, Callbacks, Res)
    end.

handle_call(Request, From, State = #gs_state{mode = Mode, callbacks = Callbacks, user_state = UserState}) ->
    case find_cb(Mode, Callbacks, [<<"handleCall">>, <<"handle_call">>, handleCall, handle_call]) of
        undefined ->
            {reply, {error, unhandled_call}, State};
        CallFun ->
            Args = case Mode of
                js -> [tsbeam_otp:from_erlang(Request), tsbeam_otp:from_erlang(From), UserState];
                erl -> [Request, From, UserState]
            end,
            Res = invoke_cb(Mode, Callbacks, CallFun, Args),
            interpret_call_result(Mode, Res, State)
    end.

handle_cast(Msg, State = #gs_state{mode = Mode, callbacks = Callbacks, user_state = UserState}) ->
    case find_cb(Mode, Callbacks, [<<"handleCast">>, <<"handle_cast">>, handleCast, handle_cast]) of
        undefined ->
            {noreply, State};
        CastFun ->
            Args = case Mode of
                js -> [tsbeam_otp:from_erlang(Msg), UserState];
                erl -> [Msg, UserState]
            end,
            Res = invoke_cb(Mode, Callbacks, CastFun, Args),
            interpret_async_result(Mode, Res, State)
    end.

handle_info(Info, State = #gs_state{mode = Mode, callbacks = Callbacks, user_state = UserState}) ->
    case find_cb(Mode, Callbacks, [<<"handleInfo">>, <<"handle_info">>, handleInfo, handle_info]) of
        undefined ->
            {noreply, State};
        InfoFun ->
            Args = case Mode of
                js -> [tsbeam_otp:from_erlang(Info), UserState];
                erl -> [Info, UserState]
            end,
            Res = invoke_cb(Mode, Callbacks, InfoFun, Args),
            interpret_async_result(Mode, Res, State)
    end.

terminate(Reason, #gs_state{mode = Mode, callbacks = Callbacks, user_state = UserState}) ->
    tsbeam_event_loop:remove_ref({tsbeam_gen_server, self()}),
    case find_cb(Mode, Callbacks, [<<"terminate">>, terminate]) of
        undefined ->
            ok;
        TermFun ->
            Args = case Mode of
                js -> [tsbeam_otp:from_erlang(Reason), UserState];
                erl -> [Reason, UserState]
            end,
            _ = invoke_cb(Mode, Callbacks, TermFun, Args),
            ok
    end.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%====================================================================
%% Internal Helpers
%%====================================================================

track_started({ok, Pid} = Res) when is_pid(Pid) ->
    tsbeam_event_loop:add_ref({tsbeam_gen_server, Pid}),
    spawn(fun() ->
        MRef = erlang:monitor(process, Pid),
        receive
            {'DOWN', MRef, process, Pid, _Reason} ->
                tsbeam_event_loop:remove_ref({tsbeam_gen_server, Pid})
        end
    end),
    Res;
track_started(Other) ->
    Other.

normalize_name_spec(undefined) -> unnamed;
normalize_name_spec(null) -> unnamed;
normalize_name_spec({local, Name}) -> {local, to_atom(Name)};
normalize_name_spec({global, Name}) -> {global, to_atom(Name)};
normalize_name_spec({via, Mod, Term}) -> {via, to_atom(Mod), Term};
normalize_name_spec(#{<<"local">> := Name}) -> {local, to_atom(Name)};
normalize_name_spec(#{<<"global">> := Name}) -> {global, to_atom(Name)};
normalize_name_spec(Name) when is_atom(Name) -> {local, Name};
normalize_name_spec(Name) when is_binary(Name) -> {local, binary_to_atom(Name, utf8)}.

normalize_server_ref(Pid) when is_pid(Pid) -> Pid;
normalize_server_ref({global, Name}) -> {global, to_atom(Name)};
normalize_server_ref({via, Mod, Term}) -> {via, to_atom(Mod), Term};
normalize_server_ref({Name, Node}) -> {to_atom(Name), to_atom(Node)};
normalize_server_ref(Name) when is_atom(Name) -> Name;
normalize_server_ref(Name) when is_binary(Name) -> binary_to_atom(Name, utf8);
normalize_server_ref(Other) -> Other.

normalize_opts(L) when is_list(L) -> L;
normalize_opts(_) -> [].

normalize_stop_reason(true) -> normal;
normalize_stop_reason(undefined) -> normal;
normalize_stop_reason(<<"normal">>) -> normal;
normalize_stop_reason(<<"shutdown">>) -> shutdown;
normalize_stop_reason(R) -> R.

to_atom(A) when is_atom(A) -> A;
to_atom(B) when is_binary(B) -> binary_to_atom(B, utf8);
to_atom(L) when is_list(L) -> list_to_atom(L).

normalize_callbacks(M) when is_map(M) ->
    M;
normalize_callbacks({ts_obj, _} = Obj) ->
    Keys = tsbeam_js:own_enumerable_keys(Obj),
    lists:foldl(
        fun(K, Acc) ->
            Acc#{K => tsbeam_js:get_prop(Obj, K)}
        end,
        #{},
        Keys
    );
normalize_callbacks(_) ->
    #{}.

find_cb(_Mode, _Cbs, []) -> undefined;
find_cb(js, CbObj, [K | Rest]) when is_binary(K) ->
    case tsbeam_js:get_prop(CbObj, K) of
        {ts_fn, _} = Fn -> Fn;
        _ -> find_cb(js, CbObj, Rest)
    end;
find_cb(js, CbObj, [_AtomK | Rest]) ->
    find_cb(js, CbObj, Rest);
find_cb(erl, Map, [K | Rest]) ->
    case maps:find(K, Map) of
        {ok, Val} when Val =/= undefined, Val =/= null -> Val;
        _ -> find_cb(erl, Map, Rest)
    end.

invoke_cb(js, CbObj, {ts_fn, _} = JsFn, JsArgs) ->
    tsbeam_rt:call(JsFn, CbObj, JsArgs);
invoke_cb(erl, _Map, {ts_fn, _} = JsFn, ErlArgs) ->
    JsArgs = [tsbeam_otp:from_erlang(A) || A <- ErlArgs],
    tsbeam_otp:to_erlang(tsbeam_rt:call(JsFn, undefined, JsArgs));
invoke_cb(erl, _Map, Fun, ErlArgs) when is_function(Fun) ->
    {arity, FunArity} = erlang:fun_info(Fun, arity),
    Adjusted = adjust_args(ErlArgs, FunArity),
    erlang:apply(Fun, Adjusted).

adjust_args(Args, TargetArity) ->
    Len = length(Args),
    if
        Len =:= TargetArity -> Args;
        Len > TargetArity -> lists:sublist(Args, TargetArity);
        true -> Args ++ lists:duplicate(TargetArity - Len, undefined)
    end.

%% Interpret init/1 return value
interpret_init_result(js, Callbacks, {ts_otp_tuple, {ok, ErlState}}) ->
    {ok, #gs_state{mode = js, callbacks = Callbacks, user_state = tsbeam_otp:from_erlang(ErlState)}};
interpret_init_result(js, Callbacks, {ts_otp_tuple, {ok, ErlState, Extra}}) ->
    {ok, #gs_state{mode = js, callbacks = Callbacks, user_state = tsbeam_otp:from_erlang(ErlState)}, Extra};
interpret_init_result(js, _Callbacks, {ts_otp_tuple, {stop, Reason}}) ->
    tsbeam_event_loop:remove_ref({tsbeam_gen_server, self()}),
    {stop, normalize_stop_reason(Reason)};
interpret_init_result(js, _Callbacks, {ts_otp_atom, ignore}) ->
    tsbeam_event_loop:remove_ref({tsbeam_gen_server, self()}),
    ignore;
interpret_init_result(js, Callbacks, {ts_obj, _} = Obj) ->
    StopVal = tsbeam_js:get_prop(Obj, <<"stop">>),
    IgnoreVal = tsbeam_js:get_prop(Obj, <<"ignore">>),
    if
        StopVal =/= undefined, StopVal =/= false ->
            tsbeam_event_loop:remove_ref({tsbeam_gen_server, self()}),
            {stop, normalize_stop_reason(tsbeam_otp:to_erlang(StopVal))};
        IgnoreVal =:= true ->
            tsbeam_event_loop:remove_ref({tsbeam_gen_server, self()}),
            ignore;
        true ->
            case tsbeam_js:has_own_prop(Obj, <<"ok">>) of
                true ->
                    {ok, #gs_state{mode = js, callbacks = Callbacks, user_state = tsbeam_js:get_prop(Obj, <<"ok">>)}};
                false ->
                    case tsbeam_js:has_own_prop(Obj, <<"state">>) of
                        true ->
                            {ok, #gs_state{mode = js, callbacks = Callbacks, user_state = tsbeam_js:get_prop(Obj, <<"state">>)}};
                        false ->
                            {ok, #gs_state{mode = js, callbacks = Callbacks, user_state = Obj}}
                    end
            end
    end;
interpret_init_result(js, Callbacks, JsState) ->
    {ok, #gs_state{mode = js, callbacks = Callbacks, user_state = JsState}};
interpret_init_result(erl, Callbacks, {ok, UserState}) ->
    {ok, #gs_state{mode = erl, callbacks = Callbacks, user_state = UserState}};
interpret_init_result(erl, Callbacks, {ok, UserState, Extra}) ->
    {ok, #gs_state{mode = erl, callbacks = Callbacks, user_state = UserState}, Extra};
interpret_init_result(erl, _Callbacks, {stop, Reason}) ->
    tsbeam_event_loop:remove_ref({tsbeam_gen_server, self()}),
    {stop, normalize_stop_reason(Reason)};
interpret_init_result(erl, _Callbacks, ignore) ->
    tsbeam_event_loop:remove_ref({tsbeam_gen_server, self()}),
    ignore;
interpret_init_result(erl, _Callbacks, #{<<"stop">> := Reason}) when Reason =/= false, Reason =/= undefined ->
    tsbeam_event_loop:remove_ref({tsbeam_gen_server, self()}),
    {stop, normalize_stop_reason(Reason)};
interpret_init_result(erl, _Callbacks, #{<<"ignore">> := true}) ->
    tsbeam_event_loop:remove_ref({tsbeam_gen_server, self()}),
    ignore;
interpret_init_result(erl, Callbacks, #{<<"ok">> := UserState}) ->
    {ok, #gs_state{mode = erl, callbacks = Callbacks, user_state = UserState}};
interpret_init_result(erl, Callbacks, #{<<"state">> := UserState}) ->
    {ok, #gs_state{mode = erl, callbacks = Callbacks, user_state = UserState}};
interpret_init_result(erl, Callbacks, UserState) ->
    {ok, #gs_state{mode = erl, callbacks = Callbacks, user_state = UserState}}.

%% Interpret handle_call/3 return value (ALWAYS marshals Reply to pure Erlang term for disterl!)
interpret_call_result(js, {ts_otp_tuple, {reply, ErlReply, ErlState}}, State) ->
    {reply, ErlReply, State#gs_state{user_state = tsbeam_otp:from_erlang(ErlState)}};
interpret_call_result(js, {ts_otp_tuple, {reply, ErlReply, ErlState, Extra}}, State) ->
    {reply, ErlReply, State#gs_state{user_state = tsbeam_otp:from_erlang(ErlState)}, Extra};
interpret_call_result(js, {ts_otp_tuple, {noreply, ErlState}}, State) ->
    {noreply, State#gs_state{user_state = tsbeam_otp:from_erlang(ErlState)}};
interpret_call_result(js, {ts_otp_tuple, {stop, Reason, ErlReply, ErlState}}, State) ->
    {stop, normalize_stop_reason(Reason), ErlReply, State#gs_state{user_state = tsbeam_otp:from_erlang(ErlState)}};
interpret_call_result(js, {ts_otp_tuple, {stop, Reason, ErlState}}, State) ->
    {stop, normalize_stop_reason(Reason), State#gs_state{user_state = tsbeam_otp:from_erlang(ErlState)}};
interpret_call_result(js, {ts_obj, _} = Obj, State = #gs_state{user_state = Old}) ->
    StopVal = tsbeam_js:get_prop(Obj, <<"stop">>),
    HasReply = tsbeam_js:has_own_prop(Obj, <<"reply">>),
    HasState = tsbeam_js:has_own_prop(Obj, <<"state">>),
    NewState = case HasState of true -> tsbeam_js:get_prop(Obj, <<"state">>); false -> Old end,
    if
        StopVal =/= undefined, StopVal =/= false ->
            ReasonRaw = case tsbeam_js:has_own_prop(Obj, <<"reason">>) of
                true -> tsbeam_otp:to_erlang(tsbeam_js:get_prop(Obj, <<"reason">>));
                false -> tsbeam_otp:to_erlang(StopVal)
            end,
            Reason = normalize_stop_reason(ReasonRaw),
            case HasReply of
                true ->
                    Reply = tsbeam_otp:to_erlang(tsbeam_js:get_prop(Obj, <<"reply">>)),
                    {stop, Reason, Reply, State#gs_state{user_state = NewState}};
                false ->
                    {stop, Reason, State#gs_state{user_state = NewState}}
            end;
        HasReply ->
            Reply = tsbeam_otp:to_erlang(tsbeam_js:get_prop(Obj, <<"reply">>)),
            {reply, Reply, State#gs_state{user_state = NewState}};
        true ->
            case tsbeam_js:has_own_prop(Obj, <<"noreply">>) of
                true ->
                    NR = tsbeam_js:get_prop(Obj, <<"noreply">>),
                    S1 = case {NR, HasState} of
                        {true, true} -> NewState;
                        _ -> NR
                    end,
                    {noreply, State#gs_state{user_state = S1}};
                false ->
                    case HasState of
                        true -> {noreply, State#gs_state{user_state = NewState}};
                        false -> {reply, tsbeam_otp:to_erlang(Obj), State}
                    end
            end
    end;
interpret_call_result(js, Other, State) ->
    {reply, tsbeam_otp:to_erlang(Other), State};
interpret_call_result(erl, {reply, Reply, NewState}, State) ->
    {reply, Reply, State#gs_state{user_state = NewState}};
interpret_call_result(erl, {reply, Reply, NewState, Extra}, State) ->
    {reply, Reply, State#gs_state{user_state = NewState}, Extra};
interpret_call_result(erl, {noreply, NewState}, State) ->
    {noreply, State#gs_state{user_state = NewState}};
interpret_call_result(erl, {noreply, NewState, Extra}, State) ->
    {noreply, State#gs_state{user_state = NewState}, Extra};
interpret_call_result(erl, {stop, Reason, Reply, NewState}, State) ->
    {stop, normalize_stop_reason(Reason), Reply, State#gs_state{user_state = NewState}};
interpret_call_result(erl, {stop, Reason, NewState}, State) ->
    {stop, normalize_stop_reason(Reason), State#gs_state{user_state = NewState}};
interpret_call_result(erl, #{<<"stop">> := StopVal, <<"reply">> := Reply} = M, State = #gs_state{user_state = Old}) when StopVal =/= false, StopVal =/= undefined ->
    Reason = case maps:find(<<"reason">>, M) of
        {ok, R} -> normalize_stop_reason(R);
        error -> normalize_stop_reason(StopVal)
    end,
    NewState = maps:get(<<"state">>, M, Old),
    {stop, Reason, Reply, State#gs_state{user_state = NewState}};
interpret_call_result(erl, #{<<"stop">> := StopVal} = M, State = #gs_state{user_state = Old}) when StopVal =/= false, StopVal =/= undefined ->
    Reason = case maps:find(<<"reason">>, M) of
        {ok, R} -> normalize_stop_reason(R);
        error -> normalize_stop_reason(StopVal)
    end,
    NewState = maps:get(<<"state">>, M, Old),
    {stop, Reason, State#gs_state{user_state = NewState}};
interpret_call_result(erl, #{<<"reply">> := Reply} = M, State = #gs_state{user_state = Old}) ->
    NewState = maps:get(<<"state">>, M, Old),
    {reply, Reply, State#gs_state{user_state = NewState}};
interpret_call_result(erl, #{<<"noreply">> := true, <<"state">> := NewState}, State) ->
    {noreply, State#gs_state{user_state = NewState}};
interpret_call_result(erl, #{<<"noreply">> := NewState}, State) ->
    {noreply, State#gs_state{user_state = NewState}};
interpret_call_result(erl, #{<<"state">> := NewState}, State) ->
    {noreply, State#gs_state{user_state = NewState}};
interpret_call_result(erl, Other, State) ->
    {reply, Other, State}.

%% Interpret handle_cast/2 and handle_info/2 return values
interpret_async_result(js, {ts_otp_tuple, {noreply, ErlState}}, State) ->
    {noreply, State#gs_state{user_state = tsbeam_otp:from_erlang(ErlState)}};
interpret_async_result(js, {ts_otp_tuple, {stop, Reason, ErlState}}, State) ->
    {stop, normalize_stop_reason(Reason), State#gs_state{user_state = tsbeam_otp:from_erlang(ErlState)}};
interpret_async_result(js, {ts_obj, _} = Obj, State = #gs_state{user_state = Old}) ->
    StopVal = tsbeam_js:get_prop(Obj, <<"stop">>),
    HasState = tsbeam_js:has_own_prop(Obj, <<"state">>),
    NewState = case HasState of true -> tsbeam_js:get_prop(Obj, <<"state">>); false -> Old end,
    if
        StopVal =/= undefined, StopVal =/= false ->
            ReasonRaw = case tsbeam_js:has_own_prop(Obj, <<"reason">>) of
                true -> tsbeam_otp:to_erlang(tsbeam_js:get_prop(Obj, <<"reason">>));
                false -> tsbeam_otp:to_erlang(StopVal)
            end,
            {stop, normalize_stop_reason(ReasonRaw), State#gs_state{user_state = NewState}};
        true ->
            case tsbeam_js:has_own_prop(Obj, <<"noreply">>) of
                true ->
                    NR = tsbeam_js:get_prop(Obj, <<"noreply">>),
                    S1 = case {NR, HasState} of
                        {true, true} -> NewState;
                        _ -> NR
                    end,
                    {noreply, State#gs_state{user_state = S1}};
                false ->
                    case HasState of
                        true -> {noreply, State#gs_state{user_state = NewState}};
                        false -> {noreply, State#gs_state{user_state = Obj}}
                    end
            end
    end;
interpret_async_result(js, undefined, State) ->
    {noreply, State};
interpret_async_result(js, {ts_otp_atom, ok}, State) ->
    {noreply, State};
interpret_async_result(js, JsState, State) ->
    {noreply, State#gs_state{user_state = JsState}};
interpret_async_result(erl, {noreply, NewState}, State) ->
    {noreply, State#gs_state{user_state = NewState}};
interpret_async_result(erl, {noreply, NewState, Extra}, State) ->
    {noreply, State#gs_state{user_state = NewState}, Extra};
interpret_async_result(erl, {stop, Reason, NewState}, State) ->
    {stop, normalize_stop_reason(Reason), State#gs_state{user_state = NewState}};
interpret_async_result(erl, #{<<"stop">> := StopVal} = M, State = #gs_state{user_state = Old}) when StopVal =/= false, StopVal =/= undefined ->
    Reason = case maps:find(<<"reason">>, M) of
        {ok, R} -> normalize_stop_reason(R);
        error -> normalize_stop_reason(StopVal)
    end,
    NewState = maps:get(<<"state">>, M, Old),
    {stop, Reason, State#gs_state{user_state = NewState}};
interpret_async_result(erl, #{<<"noreply">> := true, <<"state">> := NewState}, State) ->
    {noreply, State#gs_state{user_state = NewState}};
interpret_async_result(erl, #{<<"noreply">> := NewState}, State) ->
    {noreply, State#gs_state{user_state = NewState}};
interpret_async_result(erl, #{<<"state">> := NewState}, State) ->
    {noreply, State#gs_state{user_state = NewState}};
interpret_async_result(erl, undefined, State) ->
    {noreply, State};
interpret_async_result(erl, ok, State) ->
    {noreply, State};
interpret_async_result(erl, NewState, State) ->
    {noreply, State#gs_state{user_state = NewState}}.
