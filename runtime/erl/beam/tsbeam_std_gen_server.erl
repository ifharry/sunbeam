%%%-------------------------------------------------------------------
%%% @doc First-class TypeScript OTP GenServer (`tsbeam/gen_server`),
%%% backed by genuine OTP `-behaviour(gen_server)` with zero `otp:interop`
%%% required:
%%%   - Accepts TS classes (`class X implements GenServer<...>`),
%%%     plain handler objects, or factory functions
%%%   - Ergonomic callback returns (`{ ok }`, `{ reply, state }`,
%%%     `[reply, state]`, `{ noreply }`, `{ stop, ... }`, bare state)
%%%   - Automatic disterl wire marshaling on cross-node calls/casts
%%%   - Live hot code upgrade via `code_change/3` + `tsbeam_gs_registry`
%%%-------------------------------------------------------------------
-module(tsbeam_std_gen_server).
-behaviour(gen_server).

%% Module exports
-export([
    exports/0,
    module_exports/0,
    make_ref/2,
    start_link_child/1,
    resolve_target/1,
    call_target/3,
    cast_target/2,
    stop_target/3,
    instantiate_handler/1,
    extract_handler_info/1,
    resolve_reloaded_handler/3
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

-define(H, tsbeam_std_helpers).

-record(gs_state, {
    handler :: term(),
    raw_handler :: term(),
    user_state :: term(),
    handler_mod :: atom() | undefined,
    export_key :: binary() | undefined,
    hint_name :: binary() | undefined
}).

%%====================================================================
%% JS Module Construction
%%====================================================================

module_exports() ->
    GS = exports(),
    ?H:wrap_module_default([{<<"GenServer">>, GS}], GS).

exports() ->
    Obj = tsbeam_js:new_object(),
    ?H:add_fn(Obj, <<"startLink">>, 1, fun(_, Args) ->
        js_start(start_link, Args)
    end),
    ?H:add_fn(Obj, <<"start">>, 1, fun(_, Args) ->
        js_start(start, Args)
    end),
    ?H:add_fn(Obj, <<"call">>, 2, fun(_, Args) ->
        Target = tsbeam_rt:arg_at(Args, 0),
        Msg = tsbeam_rt:arg_at(Args, 1),
        Timeout = ?H:to_timeout(tsbeam_rt:arg_at(Args, 2), 5000),
        call_target(Target, Msg, Timeout)
    end),
    ?H:add_fn(Obj, <<"cast">>, 2, fun(_, Args) ->
        Target = tsbeam_rt:arg_at(Args, 0),
        Msg = tsbeam_rt:arg_at(Args, 1),
        cast_target(Target, Msg)
    end),
    ?H:add_fn(Obj, <<"stop">>, 1, fun(_, Args) ->
        Target = tsbeam_rt:arg_at(Args, 0),
        Reason = tsbeam_rt:arg_at(Args, 1),
        Timeout = ?H:to_timeout(tsbeam_rt:arg_at(Args, 2), infinity),
        stop_target(Target, Reason, Timeout)
    end),
    ?H:add_fn(Obj, <<"whereis">>, 1, fun(_, Args) ->
        js_whereis(tsbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"reply">>, 2, fun(_, Args) ->
        FromObj = tsbeam_rt:arg_at(Args, 0),
        ReplyVal = tsbeam_rt:arg_at(Args, 1),
        js_reply(FromObj, ReplyVal)
    end),
    ?H:add_fn(Obj, <<"childSpec">>, 1, fun(_, Args) ->
        js_child_spec(Args)
    end),
    Obj.

%%====================================================================
%% Start / Stop / Call / Cast / Whereis / Reply / ChildSpec
%%====================================================================

js_start(StartMode, Args) ->
    RawHandler = tsbeam_rt:arg_at(Args, 0),
    InitArg = tsbeam_rt:arg_at(Args, 1),
    Opts = tsbeam_rt:arg_at(Args, 2),
    {RegSpec, NameBin, StartOpts, ExtraMeta} = parse_start_opts(RawHandler, Opts),
    InitPayload = {RawHandler, InitArg, ExtraMeta},
    Res = do_gen_server_start(StartMode, RegSpec, InitPayload, StartOpts),
    case Res of
        {ok, Pid} ->
            case ?H:opt_bool(Opts, <<"unref">>, false) of
                true -> ?H:unref_process(Pid);
                false -> ?H:track_process(Pid)
            end,
            make_ref(Pid, NameBin);
        ignore ->
            null;
        {error, {already_started, ExistingPid}} ->
            case get(tsbeam_reloading_module) of
                undefined ->
                    ?H:throw_error(<<"Error">>,
                        <<"GenServer start failed: ", (?H:format_reason({already_started, ExistingPid}))/binary>>);
                _ ->
                    make_ref(ExistingPid, NameBin)
            end;
        {error, Reason} ->
            ?H:throw_error(<<"Error">>,
                <<"GenServer start failed: ", (?H:format_reason(Reason))/binary>>)
    end.

do_gen_server_start(start_link, unnamed, Payload, Opts) ->
    gen_server:start_link(?MODULE, Payload, Opts);
do_gen_server_start(start_link, RegSpec, Payload, Opts) ->
    gen_server:start_link(RegSpec, ?MODULE, Payload, Opts);
do_gen_server_start(start, unnamed, Payload, Opts) ->
    gen_server:start(?MODULE, Payload, Opts);
do_gen_server_start(start, RegSpec, Payload, Opts) ->
    gen_server:start(RegSpec, ?MODULE, Payload, Opts).

parse_start_opts(RawHandler, Opts) ->
    LocalName = ?H:opt_bin(Opts, <<"name">>, undefined),
    GlobalName = ?H:opt_bin(Opts, <<"global">>, undefined),
    {RegSpec, NameBin} = case {LocalName, GlobalName} of
        {undefined, undefined} ->
            {unnamed, null};
        {undefined, GName} ->
            {{global, ?H:to_atom(GName)}, GName};
        {LName, _} ->
            {{local, ?H:to_atom(LName)}, LName}
    end,
    StartOpts = case ?H:opt(Opts, <<"timeout">>, undefined) of
        undefined -> [];
        null -> [];
        TVal -> [{timeout, ?H:to_timeout(TVal, 5000)}]
    end,
    {DetectedMod, DetectedKey, DetectedHint} = extract_handler_info(RawHandler),
    OptMod = case ?H:opt(Opts, <<"module">>, undefined) of
        undefined -> DetectedMod;
        null -> DetectedMod;
        M -> ?H:to_atom(M)
    end,
    OptKey = case ?H:opt_bin(Opts, <<"exportName">>, undefined) of
        undefined -> DetectedKey;
        K -> K
    end,
    ExtraMeta = #{
        mod => OptMod,
        export_key => OptKey,
        hint_name => DetectedHint
    },
    {RegSpec, NameBin, StartOpts, ExtraMeta}.

%% Called directly by OTP `supervisor` when starting or restarting a child!
start_link_child(SpecKey) ->
    case ?H:get_meta({gs_child_spec, SpecKey}) of
        {RawHandler, InitArg, Opts} ->
            {RegSpec, _NameBin, StartOpts, ExtraMeta} = parse_start_opts(RawHandler, Opts),
            %% If the module was hot-reloaded since childSpec creation, pick up the latest handler!
            EffHandler = maybe_latest_handler(RawHandler, ExtraMeta),
            InitPayload = {EffHandler, InitArg, ExtraMeta},
            case do_gen_server_start(start_link, RegSpec, InitPayload, StartOpts) of
                {ok, Pid} = Ok ->
                    ?H:track_process(Pid),
                    Ok;
                Other ->
                    Other
            end;
        undefined ->
            {error, {missing_child_spec, SpecKey}}
    end.

maybe_latest_handler(RawHandler, #{mod := Mod, export_key := Key, hint_name := Hint}) when Mod =/= undefined ->
    case resolve_reloaded_handler(Mod, Key, Hint) of
        {ok, Latest} -> Latest;
        error -> RawHandler
    end;
maybe_latest_handler(RawHandler, _) ->
    RawHandler.

make_ref(Pid, NameBin) when is_pid(Pid) ->
    NameVal = case NameBin of
        undefined -> null;
        null -> null;
        B when is_binary(B) -> B;
        A when is_atom(A) -> atom_to_binary(A, utf8)
    end,
    Obj = tsbeam_js:new_object([
        {<<"pid">>, Pid},
        {<<"name">>, NameVal}
    ]),
    ?H:add_fn(Obj, <<"call">>, 1, fun(_, Args) ->
        Msg = tsbeam_rt:arg_at(Args, 0),
        Timeout = ?H:to_timeout(tsbeam_rt:arg_at(Args, 1), 5000),
        call_target(Pid, Msg, Timeout)
    end),
    ?H:add_fn(Obj, <<"cast">>, 1, fun(_, Args) ->
        Msg = tsbeam_rt:arg_at(Args, 0),
        cast_target(Pid, Msg)
    end),
    ?H:add_fn(Obj, <<"stop">>, 0, fun(_, Args) ->
        Reason = tsbeam_rt:arg_at(Args, 0),
        Timeout = ?H:to_timeout(tsbeam_rt:arg_at(Args, 1), infinity),
        stop_target(Pid, Reason, Timeout)
    end),
    ?H:add_fn(Obj, <<"alive">>, 0, fun(_, _) ->
        is_pid_alive(Pid)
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

is_pid_alive(Pid) when is_pid(Pid) ->
    case node(Pid) =:= node() of
        true ->
            erlang:is_process_alive(Pid);
        false ->
            case rpc:call(node(Pid), erlang, is_process_alive, [Pid]) of
                true -> true;
                _ -> false
            end
    end.

resolve_target(Pid) when is_pid(Pid) ->
    Pid;
resolve_target(Name) when is_binary(Name) ->
    binary_to_atom(Name, utf8);
resolve_target({ts_otp_atom, A}) when is_atom(A) ->
    A;
resolve_target(Name) when is_atom(Name), Name =/= undefined, Name =/= null ->
    Name;
resolve_target({ts_obj, _} = Obj) ->
    case tsbeam_js:get_prop(Obj, <<"pid">>) of
        Pid when is_pid(Pid) ->
            Pid;
        _ ->
            case tsbeam_js:get_prop(Obj, <<"global">>) of
                undefined ->
                    case tsbeam_js:get_prop(Obj, <<"name">>) of
                        undefined ->
                            ?H:throw_error(<<"TypeError">>, <<"Invalid GenServer target">>);
                        NameVal ->
                            NameAtom = ?H:to_atom(NameVal),
                            case tsbeam_js:get_prop(Obj, <<"node">>) of
                                undefined -> NameAtom;
                                null -> NameAtom;
                                NodeVal -> {NameAtom, ?H:to_atom(NodeVal)}
                            end
                    end;
                null ->
                    ?H:throw_error(<<"TypeError">>, <<"Invalid GenServer target">>);
                GlobalVal ->
                    {global, ?H:to_atom(GlobalVal)}
            end
    end;
resolve_target({global, Name}) ->
    {global, ?H:to_atom(Name)};
resolve_target({Name, Node}) ->
    {?H:to_atom(Name), ?H:to_atom(Node)};
resolve_target(_) ->
    ?H:throw_error(<<"TypeError">>, <<"Invalid GenServer target">>).

call_target(Target, Msg, Timeout) ->
    ErlTarget = resolve_target(Target),
    Envelope = case ?H:is_remote_target(ErlTarget) of
        true -> {tsbeam_wire, ?H:to_wire(Msg)};
        false -> {tsbeam_local, Msg}
    end,
    try gen_server:call(ErlTarget, Envelope, Timeout) of
        {tsbeam_local, JsReply} -> JsReply;
        {tsbeam_wire, WireReply} -> ?H:from_wire(WireReply);
        RawReply -> ?H:from_wire(RawReply)
    catch
        exit:{timeout, _} ->
            ?H:throw_error(<<"Error">>, <<"GenServer.call timed out">>);
        exit:{noproc, _} ->
            ?H:throw_error(<<"Error">>, <<"GenServer process is not running (noproc)">>);
        exit:{{nodedown, Node}, _} ->
            ?H:throw_error(<<"Error">>,
                <<"GenServer.call failed: remote node down (", (atom_to_binary(Node, utf8))/binary, ")">>);
        exit:{{js_error, ErrVal}, _} ->
            tsbeam_rt:throw_js(ErrVal);
        exit:{Reason, _} ->
            ?H:throw_error(<<"Error">>,
                <<"GenServer.call failed: ", (?H:format_reason(Reason))/binary>>);
        exit:Reason ->
            ?H:throw_error(<<"Error">>,
                <<"GenServer.call failed: ", (?H:format_reason(Reason))/binary>>)
    end.

cast_target(Target, Msg) ->
    ErlTarget = resolve_target(Target),
    Envelope = case ?H:is_remote_target(ErlTarget) of
        true -> {tsbeam_wire, ?H:to_wire(Msg)};
        false -> {tsbeam_local, Msg}
    end,
    ok = gen_server:cast(ErlTarget, Envelope),
    undefined.

stop_target(Target, Reason, Timeout) ->
    ErlTarget = resolve_target(Target),
    ErlReason = ?H:normalize_reason(Reason),
    try
        ok = gen_server:stop(ErlTarget, ErlReason, Timeout),
        undefined
    catch
        exit:noproc ->
            undefined;
        exit:{noproc, _} ->
            undefined;
        exit:normal ->
            undefined;
        exit:ReasonExit ->
            ?H:throw_error(<<"Error">>,
                <<"GenServer.stop failed: ", (?H:format_reason(ReasonExit))/binary>>)
    end.

js_whereis(Spec) when is_binary(Spec) ->
    case whereis(binary_to_atom(Spec, utf8)) of
        Pid when is_pid(Pid) -> make_ref(Pid, Spec);
        undefined -> null
    end;
js_whereis({ts_otp_atom, A}) ->
    js_whereis(atom_to_binary(A, utf8));
js_whereis({ts_obj, _} = Obj) ->
    case tsbeam_js:get_prop(Obj, <<"global">>) of
        undefined ->
            case tsbeam_js:get_prop(Obj, <<"name">>) of
                undefined -> null;
                null -> null;
                NameVal ->
                    NameBin = ?H:to_bin(NameVal),
                    case tsbeam_js:get_prop(Obj, <<"node">>) of
                        undefined ->
                            js_whereis(NameBin);
                        null ->
                            js_whereis(NameBin);
                        NodeVal ->
                            NodeAtom = ?H:to_atom(NodeVal),
                            NameAtom = ?H:to_atom(NameBin),
                            case rpc:call(NodeAtom, erlang, whereis, [NameAtom]) of
                                Pid when is_pid(Pid) -> make_ref(Pid, NameBin);
                                _ -> null
                            end
                    end
            end;
        null ->
            null;
        GVal ->
            GBin = ?H:to_bin(GVal),
            case global:whereis_name(?H:to_atom(GBin)) of
                Pid when is_pid(Pid) -> make_ref(Pid, GBin);
                undefined -> null
            end
    end;
js_whereis(_) ->
    null.

js_reply({ts_obj, _} = FromObj, ReplyVal) ->
    case tsbeam_js:get_prop(FromObj, <<"__tsbeam_from_id">>) of
        Id when is_integer(Id) ->
            case ?H:get_meta({gs_from, Id}) of
                {From, EnvKind} ->
                    ?H:del_meta({gs_from, Id}),
                    gen_server:reply(From, wrap_reply(EnvKind, From, ReplyVal)),
                    undefined;
                undefined ->
                    ?H:throw_error(<<"Error">>, <<"GenServer.reply: invalid or already-replied 'from' handle">>)
            end;
        _ ->
            ?H:throw_error(<<"TypeError">>, <<"GenServer.reply: invalid 'from' handle">>)
    end;
js_reply({ts_otp_tuple, From}, ReplyVal) ->
    gen_server:reply(From, ?H:to_wire(ReplyVal)),
    undefined;
js_reply(_, _) ->
    ?H:throw_error(<<"TypeError">>, <<"GenServer.reply: invalid 'from' handle">>).

js_child_spec(Args) ->
    RawHandler = tsbeam_rt:arg_at(Args, 0),
    InitArg = tsbeam_rt:arg_at(Args, 1),
    Opts = tsbeam_rt:arg_at(Args, 2),
    SpecKey = erlang:unique_integer([positive]),
    ?H:put_meta({gs_child_spec, SpecKey}, {RawHandler, InitArg, Opts}),
    DefaultId = case ?H:opt_bin(Opts, <<"id">>, undefined) of
        undefined ->
            case ?H:opt_bin(Opts, <<"name">>, undefined) of
                undefined ->
                    case ?H:opt_bin(Opts, <<"global">>, undefined) of
                        undefined ->
                            {_M, _K, Hint} = extract_handler_info(RawHandler),
                            case Hint of
                                undefined ->
                                    <<"gen_server_", (integer_to_binary(SpecKey))/binary>>;
                                H ->
                                    H
                            end;
                        G -> G
                    end;
                N -> N
            end;
        I -> I
    end,
    Restart = ?H:opt_bin(Opts, <<"restart">>, <<"permanent">>),
    Shutdown = case ?H:opt(Opts, <<"shutdown">>, undefined) of
        undefined -> 5000;
        null -> 5000;
        S -> S
    end,
    StartFn = ?H:make_fn(fun(_, _) ->
        case start_link_child(SpecKey) of
            {ok, Pid} ->
                NameBin = ?H:opt_bin(Opts, <<"name">>, ?H:opt_bin(Opts, <<"global">>, null)),
                make_ref(Pid, NameBin);
            ignore ->
                null;
            {error, Reason} ->
                ?H:throw_error(<<"Error">>,
                    <<"Child start failed: ", (?H:format_reason(Reason))/binary>>)
        end
    end, <<"start">>, 0),
    SpecObj = tsbeam_js:new_object([
        {<<"id">>, DefaultId},
        {<<"start">>, StartFn},
        {<<"restart">>, Restart},
        {<<"shutdown">>, Shutdown},
        {<<"type">>, <<"worker">>}
    ]),
    tsbeam_js:define_property(SpecObj, <<"__tsbeam_mfa_id">>, #{
        value => SpecKey, writable => false, enumerable => false, configurable => true
    }),
    ?H:put_meta({child_mfa, SpecKey}, {?MODULE, start_link_child, [SpecKey]}),
    SpecObj.

%%====================================================================
%% OTP gen_server Callbacks
%%====================================================================

init({RawHandler, InitArg, ExtraMeta}) ->
    ?H:ensure_tables(),
    HandlerObj = instantiate_handler(RawHandler),
    ModAtom = maps:get(mod, ExtraMeta, undefined),
    ExportKey = maps:get(export_key, ExtraMeta, undefined),
    HintName = maps:get(hint_name, ExtraMeta, undefined),
    register_gs(self(), ModAtom, ExportKey, HintName),
    InitRes = case find_method(HandlerObj, [<<"init">>]) of
        undefined ->
            {ok, InitArg};
        InitFn ->
            try
                interpret_init(tsbeam_rt:call(InitFn, HandlerObj, [InitArg]))
            catch
                throw:{ts_throw, ErrVal} ->
                    ?H:untrack_process(self()),
                    {stop, {js_error, ErrVal}}
            end
    end,
    case InitRes of
        {ok, UserState} ->
            {ok, #gs_state{
                handler = HandlerObj,
                raw_handler = RawHandler,
                user_state = UserState,
                handler_mod = ModAtom,
                export_key = ExportKey,
                hint_name = HintName
            }};
        {ok, UserState, Extra} ->
            {ok, #gs_state{
                handler = HandlerObj,
                raw_handler = RawHandler,
                user_state = UserState,
                handler_mod = ModAtom,
                export_key = ExportKey,
                hint_name = HintName
            }, Extra};
        ignore ->
            ?H:untrack_process(self()),
            ignore;
        {stop, Reason} ->
            ?H:untrack_process(self()),
            {stop, Reason}
    end.

handle_call(RawRequest, From, State = #gs_state{handler = HandlerObj, user_state = UserState}) ->
    {EnvKind, JsMsg} = unwrap_envelope(RawRequest),
    case find_method(HandlerObj, [<<"handleCall">>, <<"handle_call">>]) of
        undefined ->
            {reply, wrap_reply(EnvKind, From, tsbeam_js:new_object([{<<"error">>, <<"unhandled_call">>}])), State};
        CallFn ->
            FromJs = make_from_handle(From, EnvKind),
            Res = try
                tsbeam_rt:call(CallFn, HandlerObj, [JsMsg, FromJs, UserState])
            catch
                throw:{ts_throw, ErrVal} ->
                    exit({js_error, ErrVal})
            end,
            interpret_call_result(Res, EnvKind, From, State)
    end.

handle_cast(RawMsg, State = #gs_state{handler = HandlerObj, user_state = UserState}) ->
    {_EnvKind, JsMsg} = unwrap_envelope(RawMsg),
    case find_method(HandlerObj, [<<"handleCast">>, <<"handle_cast">>]) of
        undefined ->
            {noreply, State};
        CastFn ->
            Res = try
                tsbeam_rt:call(CastFn, HandlerObj, [JsMsg, UserState])
            catch
                throw:{ts_throw, ErrVal} ->
                    exit({js_error, ErrVal})
            end,
            interpret_async_result(Res, State)
    end.

handle_info(RawInfo, State = #gs_state{handler = HandlerObj, user_state = UserState}) ->
    {_EnvKind, JsInfo} = unwrap_envelope(RawInfo),
    case find_method(HandlerObj, [<<"handleInfo">>, <<"handle_info">>]) of
        undefined ->
            {noreply, State};
        InfoFn ->
            Res = try
                tsbeam_rt:call(InfoFn, HandlerObj, [JsInfo, UserState])
            catch
                throw:{ts_throw, ErrVal} ->
                    exit({js_error, ErrVal})
            end,
            interpret_async_result(Res, State)
    end.

terminate(Reason, #gs_state{handler = HandlerObj, user_state = UserState}) ->
    ?H:untrack_process(self()),
    case find_method(HandlerObj, [<<"terminate">>]) of
        undefined ->
            ok;
        TermFn ->
            try
                _ = tsbeam_rt:call(TermFn, HandlerObj, [?H:from_wire(Reason), UserState]),
                ok
            catch
                _:_ -> ok
            end
    end.

code_change(OldVsn, State = #gs_state{
    handler = OldHandler,
    raw_handler = OldRaw,
    user_state = UserState,
    handler_mod = ModAtom,
    export_key = ExportKey,
    hint_name = HintName
}, Extra) ->
    {NewRaw, NewHandler} = case ModAtom of
        undefined ->
            {OldRaw, OldHandler};
        _ ->
            case resolve_reloaded_handler(ModAtom, ExportKey, HintName) of
                {ok, FreshRaw} ->
                    {FreshRaw, instantiate_handler(FreshRaw)};
                error ->
                    {OldRaw, OldHandler}
            end
    end,
    NewUserState = case find_method(NewHandler, [<<"codeChange">>, <<"code_change">>]) of
        undefined ->
            UserState;
        ChangeFn ->
            Res = tsbeam_rt:call(ChangeFn, NewHandler, [
                ?H:from_wire(OldVsn),
                UserState,
                ?H:from_wire(Extra)
            ]),
            interpret_code_change(Res, UserState)
    end,
    {ok, State#gs_state{
        handler = NewHandler,
        raw_handler = NewRaw,
        user_state = NewUserState
    }}.

%%====================================================================
%% Callback Return Value Interpreters
%%====================================================================

interpret_init({ts_obj, _} = Obj) ->
    StopVal = case tsbeam_js:has_own_prop(Obj, <<"stop">>) of
        true -> tsbeam_js:get_prop(Obj, <<"stop">>);
        false -> undefined
    end,
    IgnoreVal = case tsbeam_js:has_own_prop(Obj, <<"ignore">>) of
        true -> tsbeam_js:get_prop(Obj, <<"ignore">>);
        false -> false
    end,
    if
        StopVal =/= undefined, StopVal =/= false ->
            {stop, ?H:normalize_reason(StopVal)};
        IgnoreVal =:= true ->
            ignore;
        true ->
            case tsbeam_js:has_own_prop(Obj, <<"ok">>) of
                true ->
                    OkState = tsbeam_js:get_prop(Obj, <<"ok">>),
                    case tsbeam_js:has_own_prop(Obj, <<"timeout">>) of
                        true ->
                            {ok, OkState, ?H:to_timeout(tsbeam_js:get_prop(Obj, <<"timeout">>), infinity)};
                        false ->
                            {ok, OkState}
                    end;
                false ->
                    {ok, Obj}
            end
    end;
interpret_init(BareState) ->
    {ok, BareState}.

interpret_call_result({ts_arr, _} = Arr, EnvKind, From, State) ->
    case tsbeam_js:array_to_list(Arr) of
        [Reply, NewUserState] ->
            {reply, wrap_reply(EnvKind, From, Reply), State#gs_state{user_state = NewUserState}};
        _ ->
            {reply, wrap_reply(EnvKind, From, Arr), State}
    end;
interpret_call_result({ts_obj, _} = Obj, EnvKind, From, State = #gs_state{user_state = CurState}) ->
    HasStop = tsbeam_js:has_own_prop(Obj, <<"stop">>),
    StopVal = case HasStop of true -> tsbeam_js:get_prop(Obj, <<"stop">>); false -> undefined end,
    if
        HasStop, StopVal =/= undefined, StopVal =/= false ->
            Reason = ?H:normalize_reason(StopVal),
            NewUserState = case tsbeam_js:has_own_prop(Obj, <<"state">>) of
                true -> tsbeam_js:get_prop(Obj, <<"state">>);
                false -> CurState
            end,
            case tsbeam_js:has_own_prop(Obj, <<"reply">>) of
                true ->
                    Reply = tsbeam_js:get_prop(Obj, <<"reply">>),
                    {stop, Reason, wrap_reply(EnvKind, From, Reply), State#gs_state{user_state = NewUserState}};
                false ->
                    {stop, Reason, State#gs_state{user_state = NewUserState}}
            end;
        true ->
            case tsbeam_js:has_own_prop(Obj, <<"reply">>) of
                true ->
                    Reply = tsbeam_js:get_prop(Obj, <<"reply">>),
                    NewUserState = case tsbeam_js:has_own_prop(Obj, <<"state">>) of
                        true -> tsbeam_js:get_prop(Obj, <<"state">>);
                        false -> CurState
                    end,
                    {reply, wrap_reply(EnvKind, From, Reply), State#gs_state{user_state = NewUserState}};
                false ->
                    case tsbeam_js:has_own_prop(Obj, <<"noreply">>) of
                        true ->
                            NoReplyVal = tsbeam_js:get_prop(Obj, <<"noreply">>),
                            NewUserState = case {NoReplyVal, tsbeam_js:has_own_prop(Obj, <<"state">>)} of
                                {true, true} -> tsbeam_js:get_prop(Obj, <<"state">>);
                                _ -> NoReplyVal
                            end,
                            {noreply, State#gs_state{user_state = NewUserState}};
                        false ->
                            {reply, wrap_reply(EnvKind, From, Obj), State}
                    end
            end
    end;
interpret_call_result(Other, EnvKind, From, State) ->
    {reply, wrap_reply(EnvKind, From, Other), State}.

interpret_async_result(undefined, State) ->
    {noreply, State};
interpret_async_result({ts_obj, _} = Obj, State = #gs_state{user_state = CurState}) ->
    HasStop = tsbeam_js:has_own_prop(Obj, <<"stop">>),
    StopVal = case HasStop of true -> tsbeam_js:get_prop(Obj, <<"stop">>); false -> undefined end,
    if
        HasStop, StopVal =/= undefined, StopVal =/= false ->
            Reason = ?H:normalize_reason(StopVal),
            NewUserState = case tsbeam_js:has_own_prop(Obj, <<"state">>) of
                true -> tsbeam_js:get_prop(Obj, <<"state">>);
                false -> CurState
            end,
            {stop, Reason, State#gs_state{user_state = NewUserState}};
        true ->
            case tsbeam_js:has_own_prop(Obj, <<"noreply">>) of
                true ->
                    NoReplyVal = tsbeam_js:get_prop(Obj, <<"noreply">>),
                    NewUserState = case {NoReplyVal, tsbeam_js:has_own_prop(Obj, <<"state">>)} of
                        {true, true} -> tsbeam_js:get_prop(Obj, <<"state">>);
                        _ -> NoReplyVal
                    end,
                    {noreply, State#gs_state{user_state = NewUserState}};
                false ->
                    {noreply, State#gs_state{user_state = Obj}}
            end
    end;
interpret_async_result(BareNewState, State) ->
    {noreply, State#gs_state{user_state = BareNewState}}.

interpret_code_change(undefined, CurState) ->
    CurState;
interpret_code_change({ts_obj, _} = Obj, _CurState) ->
    case tsbeam_js:has_own_prop(Obj, <<"ok">>) of
        true -> tsbeam_js:get_prop(Obj, <<"ok">>);
        false -> Obj
    end;
interpret_code_change(NewState, _CurState) ->
    NewState.

%%====================================================================
%% Envelope & Reply Wrapping (Local zero-copy vs Cross-node wire)
%%====================================================================

unwrap_envelope({tsbeam_local, JsVal}) -> {local, JsVal};
unwrap_envelope({tsbeam_wire, WireVal}) -> {wire, ?H:from_wire(WireVal)};
unwrap_envelope(RawErl) -> {raw, ?H:from_wire(RawErl)}.

wrap_reply(local, {CallerPid, _}, JsReply) when node(CallerPid) =:= node() ->
    {tsbeam_local, JsReply};
wrap_reply(local, _From, JsReply) ->
    {tsbeam_wire, ?H:to_wire(JsReply)};
wrap_reply(wire, _From, JsReply) ->
    {tsbeam_wire, ?H:to_wire(JsReply)};
wrap_reply(raw, _From, JsReply) ->
    ?H:to_wire(JsReply).

make_from_handle({CallerPid, Tag} = From, EnvKind) ->
    Id = erlang:unique_integer([positive]),
    ?H:put_meta({gs_from, Id}, {From, EnvKind}),
    Obj = tsbeam_js:new_object([
        {<<"pid">>, CallerPid},
        {<<"tag">>, Tag}
    ]),
    tsbeam_js:define_property(Obj, <<"__tsbeam_from_id">>, #{
        value => Id, writable => false, enumerable => false, configurable => true
    }),
    Obj.

%%====================================================================
%% Handler Instantiation & Hot-Reload Module Introspection
%%====================================================================

instantiate_handler({ts_fn, Ref} = Fn) ->
    case tsbeam_js:get_heap(Ref) of
        #{kind := class} ->
            tsbeam_rt:construct(Fn, []);
        _ ->
            case is_handler_ctor(Fn) of
                true ->
                    tsbeam_rt:construct(Fn, []);
                false ->
                    Res = tsbeam_rt:call(Fn, undefined, []),
                    case tsbeam_js:is_object_like(Res) of
                        true -> Res;
                        false ->
                            ?H:throw_error(<<"TypeError">>,
                                <<"GenServer handler factory must return a handler object">>)
                    end
            end
    end;
instantiate_handler(Obj) ->
    case tsbeam_js:is_object_like(Obj) of
        true ->
            Obj;
        false ->
            ?H:throw_error(<<"TypeError">>,
                <<"GenServer handler must be a class, handler object, or factory function">>)
    end.

is_handler_ctor(Fn) ->
    case tsbeam_rt:is_constructor(Fn) of
        false ->
            false;
        true ->
            case tsbeam_js:get_prop(Fn, <<"prototype">>) of
                {ts_obj, _} = Proto ->
                    has_any_gs_method(Proto);
                _ ->
                    false
            end
    end.

has_any_gs_method(Obj) ->
    find_method(Obj, [
        <<"init">>,
        <<"handleCall">>, <<"handle_call">>,
        <<"handleCast">>, <<"handle_cast">>,
        <<"handleInfo">>, <<"handle_info">>,
        <<"codeChange">>, <<"code_change">>,
        <<"terminate">>
    ]) =/= undefined.

find_method(_Obj, []) ->
    undefined;
find_method(Obj, [Key | Rest]) ->
    case tsbeam_js:get_prop(Obj, Key) of
        {ts_fn, _} = Fn -> Fn;
        _ -> find_method(Obj, Rest)
    end.

register_gs(_Pid, undefined, _ExportKey, _HintName) ->
    ok;
register_gs(Pid, ModAtom, ExportKey, HintName) ->
    ?H:ensure_tables(),
    ets:insert(tsbeam_gs_registry, {Pid, #{
        mod => ModAtom,
        export_key => ExportKey,
        hint_name => HintName
    }}),
    ok.

extract_handler_info(RawHandler) ->
    ModAtom = extract_mod_from_handler(RawHandler),
    HintName = extract_hint_name(RawHandler),
    ExportKey = case ModAtom of
        undefined -> undefined;
        _ -> find_export_key_in_module(ModAtom, RawHandler, HintName)
    end,
    {ModAtom, ExportKey, HintName}.

extract_hint_name({ts_fn, Ref}) ->
    case tsbeam_js:get_heap(Ref) of
        #{name := Name} when is_binary(Name), byte_size(Name) > 0 -> Name;
        _ -> undefined
    end;
extract_hint_name({ts_obj, _} = Obj) ->
    case tsbeam_js:get_prop(Obj, <<"constructor">>) of
        {ts_fn, CRef} ->
            case tsbeam_js:get_heap(CRef) of
                #{name := <<"Object">>} -> undefined;
                #{name := Name} when is_binary(Name), byte_size(Name) > 0 -> Name;
                _ -> undefined
            end;
        _ ->
            undefined
    end;
extract_hint_name(_) ->
    undefined.

extract_mod_from_handler({ts_fn, Ref} = Fn) ->
    case extract_mod_from_fn_ref(Ref) of
        undefined ->
            case tsbeam_js:get_prop(Fn, <<"prototype">>) of
                {ts_obj, _} = Proto -> extract_mod_from_obj_methods(Proto);
                _ -> undefined
            end;
        Mod ->
            Mod
    end;
extract_mod_from_handler({ts_obj, _} = Obj) ->
    case extract_mod_from_obj_methods(Obj) of
        undefined ->
            case tsbeam_js:get_prop(Obj, <<"constructor">>) of
                {ts_fn, CRef} -> extract_mod_from_fn_ref(CRef);
                _ -> undefined
            end;
        Mod ->
            Mod
    end;
extract_mod_from_handler(_) ->
    undefined.

extract_mod_from_obj_methods(Obj) ->
    Methods = [
        <<"handleCall">>, <<"handle_call">>,
        <<"init">>,
        <<"handleCast">>, <<"handle_cast">>,
        <<"handleInfo">>, <<"handle_info">>,
        <<"codeChange">>, <<"code_change">>,
        <<"terminate">>
    ],
    extract_mod_from_method_list(Obj, Methods).

extract_mod_from_method_list(_Obj, []) ->
    undefined;
extract_mod_from_method_list(Obj, [K | Rest]) ->
    case tsbeam_js:get_prop(Obj, K) of
        {ts_fn, Ref} ->
            case extract_mod_from_fn_ref(Ref) of
                undefined -> extract_mod_from_method_list(Obj, Rest);
                Mod -> Mod
            end;
        _ ->
            extract_mod_from_method_list(Obj, Rest)
    end.

extract_mod_from_fn_ref(Ref) ->
    case tsbeam_js:get_heap(Ref) of
        #{call := {fun2, BeamFun}} when is_function(BeamFun) ->
            mod_if_tsbeam(erlang:fun_info(BeamFun, module));
        #{call := {mfa, Mod, _Fun, _Env}} ->
            mod_if_tsbeam({module, Mod});
        #{call := {class, {ts_fn, CtorRef}, _Super}} ->
            extract_mod_from_fn_ref(CtorRef);
        #{call := {bound, {ts_fn, TargetRef}, _, _}} ->
            extract_mod_from_fn_ref(TargetRef);
        _ ->
            undefined
    end.

mod_if_tsbeam({module, Mod}) when is_atom(Mod) ->
    case atom_to_binary(Mod, utf8) of
        <<"tsbeam$mod$", _/binary>> -> Mod;
        <<"tsbeam_std_tests", _/binary>> -> Mod;
        _ ->
            %% Allow any user/test module except runtime internals
            case lists:member(Mod, [
                tsbeam_rt, tsbeam_js, tsbeam_builtins, tsbeam_builtins_proto,
                tsbeam_otp, tsbeam_event_loop, tsbeam_std_gen_server,
                tsbeam_std_helpers, tsbeam_std_supervisor, tsbeam_std_hot_reload
            ]) of
                true -> undefined;
                false -> Mod
            end
    end;
mod_if_tsbeam(_) ->
    undefined.

find_export_key_in_module(ModAtom, RawHandler, HintName) ->
    case ets:lookup(tsbeam_modules, ModAtom) of
        [{ModAtom, _State, ExportsObj, ModuleObj}] ->
            LiveExports = case tsbeam_js:is_object_like(ModuleObj) of
                true -> tsbeam_js:get_prop(ModuleObj, <<"exports">>);
                false -> ExportsObj
            end,
            match_export_key(LiveExports, RawHandler, HintName);
        [] ->
            HintName
    end.

match_export_key(ExportsObj, RawHandler, HintName) ->
    case tsbeam_js:is_object_like(ExportsObj) of
        false ->
            HintName;
        true ->
            Keys = tsbeam_js:own_keys(ExportsObj),
            case find_exact_export(ExportsObj, Keys, RawHandler) of
                {ok, Key} ->
                    Key;
                error ->
                    case HintName of
                        undefined ->
                            case tsbeam_js:has_own_prop(ExportsObj, <<"default">>) of
                                true -> <<"default">>;
                                false -> undefined
                            end;
                        _ ->
                            HintName
                    end
            end
    end.

find_exact_export(_ExportsObj, [], _Target) ->
    error;
find_exact_export(ExportsObj, [K | Rest], Target) when is_binary(K) ->
    Val = tsbeam_js:get_prop(ExportsObj, K),
    case Val =:= Target of
        true ->
            {ok, K};
        false ->
            case Target of
                {ts_obj, _} ->
                    case tsbeam_js:get_prop(Target, <<"constructor">>) =:= Val of
                        true -> {ok, K};
                        false -> find_exact_export(ExportsObj, Rest, Target)
                    end;
                _ ->
                    find_exact_export(ExportsObj, Rest, Target)
            end
    end;
find_exact_export(ExportsObj, [_ | Rest], Target) ->
    find_exact_export(ExportsObj, Rest, Target).

resolve_reloaded_handler(ModAtom, ExportKey, HintName) ->
    ExportsObj = case ets:lookup(tsbeam_modules, ModAtom) of
        [{ModAtom, _State, ExpObj, ModObj}] ->
            case tsbeam_js:is_object_like(ModObj) of
                true -> tsbeam_js:get_prop(ModObj, <<"exports">>);
                false -> ExpObj
            end;
        [] ->
            try tsbeam_rt:import_mod(ModAtom)
            catch _:_ -> undefined
            end
    end,
    case tsbeam_js:is_object_like(ExportsObj) of
        false ->
            error;
        true ->
            Candidates = lists:filter(fun(K) -> is_binary(K) end, [ExportKey, HintName, <<"default">>]),
            case lookup_first_handler(ExportsObj, Candidates) of
                {ok, Handler} ->
                    {ok, Handler};
                error ->
                    %% Fallback: scan exports for any GenServer class/object
                    scan_exports_for_handler(ExportsObj, tsbeam_js:own_keys(ExportsObj))
            end
    end.

lookup_first_handler(_ExportsObj, []) ->
    error;
lookup_first_handler(ExportsObj, [Key | Rest]) ->
    case tsbeam_js:has_own_prop(ExportsObj, Key) of
        true ->
            Val = tsbeam_js:get_prop(ExportsObj, Key),
            case is_valid_handler_candidate(Val) of
                true -> {ok, Val};
                false -> lookup_first_handler(ExportsObj, Rest)
            end;
        false ->
            lookup_first_handler(ExportsObj, Rest)
    end.

scan_exports_for_handler(_ExportsObj, []) ->
    error;
scan_exports_for_handler(ExportsObj, [Key | Rest]) when is_binary(Key) ->
    Val = tsbeam_js:get_prop(ExportsObj, Key),
    case is_valid_handler_candidate(Val) of
        true -> {ok, Val};
        false -> scan_exports_for_handler(ExportsObj, Rest)
    end;
scan_exports_for_handler(ExportsObj, [_ | Rest]) ->
    scan_exports_for_handler(ExportsObj, Rest).

is_valid_handler_candidate({ts_fn, Ref} = Fn) ->
    case tsbeam_js:get_heap(Ref) of
        #{kind := class} -> true;
        _ -> is_handler_ctor(Fn)
    end;
is_valid_handler_candidate({ts_obj, _} = Obj) ->
    has_any_gs_method(Obj);
is_valid_handler_candidate(_) ->
    false.
