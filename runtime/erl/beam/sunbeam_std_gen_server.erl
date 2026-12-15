%%%-------------------------------------------------------------------
%%% @doc First-class TypeScript OTP GenServer (`sunbeam/gen_server`),
%%% backed by genuine OTP `-behaviour(gen_server)` with zero `otp:interop`
%%% required:
%%%   - Accepts TS classes (`class X implements GenServer<...>`),
%%%     plain handler objects, or factory functions
%%%   - Ergonomic callback returns (`{ ok }`, `{ reply, state }`,
%%%     `[reply, state]`, `{ noreply }`, `{ stop, ... }`, bare state)
%%%   - Automatic disterl wire marshaling on cross-node calls/casts
%%%   - Live hot code upgrade via `code_change/3` + `sunbeam_gs_registry`
%%%-------------------------------------------------------------------
-module(sunbeam_std_gen_server).
-behaviour(gen_server).

%% Module exports
-export([
    exports/0,
    module_exports/0,
    define_server_fn/0,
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
    handle_continue/2,
    terminate/2,
    code_change/3
]).

-define(H, sunbeam_std_helpers).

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
    DefSrv = define_server_fn(),
    ?H:wrap_module_default([
        {<<"GenServer">>, GS},
        {<<"defineServer">>, DefSrv}
    ], GS).

define_server_fn() ->
    ?H:make_fn(fun(_, Args) ->
        js_define_server(sunbeam_rt:arg_at(Args, 0))
    end, <<"defineServer">>, 1).

exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"startLink">>, 1, fun(_, Args) ->
        js_start(start_link, Args)
    end),
    ?H:add_fn(Obj, <<"start">>, 1, fun(_, Args) ->
        js_start(start, Args)
    end),
    ?H:add_fn(Obj, <<"call">>, 2, fun(_, Args) ->
        Target = sunbeam_rt:arg_at(Args, 0),
        Msg = sunbeam_rt:arg_at(Args, 1),
        Timeout = ?H:to_timeout(sunbeam_rt:arg_at(Args, 2), 5000),
        call_target(Target, Msg, Timeout)
    end),
    ?H:add_fn(Obj, <<"cast">>, 2, fun(_, Args) ->
        Target = sunbeam_rt:arg_at(Args, 0),
        Msg = sunbeam_rt:arg_at(Args, 1),
        cast_target(Target, Msg)
    end),
    ?H:add_fn(Obj, <<"stop">>, 1, fun(_, Args) ->
        Target = sunbeam_rt:arg_at(Args, 0),
        Reason = sunbeam_rt:arg_at(Args, 1),
        Timeout = ?H:to_timeout(sunbeam_rt:arg_at(Args, 2), infinity),
        stop_target(Target, Reason, Timeout)
    end),
    ?H:add_fn(Obj, <<"whereis">>, 1, fun(_, Args) ->
        js_whereis(sunbeam_rt:arg_at(Args, 0))
    end),
    %% Polymorphic reply/2..3:
    %%   - GenServer.reply(from, value)             -> async OTP reply to caller
    %%   - GenServer.reply(replyVal, state, opts?)  -> { reply, state, ...opts } result helper
    ?H:add_fn(Obj, <<"reply">>, 2, fun(_, Args) ->
        Arg0 = sunbeam_rt:arg_at(Args, 0),
        Arg1 = sunbeam_rt:arg_at(Args, 1),
        Arg2 = sunbeam_rt:arg_at(Args, 2),
        case is_from_handle(Arg0) of
            true ->
                js_reply(Arg0, Arg1);
            false ->
                make_result_obj([{<<"reply">>, Arg0}, {<<"state">>, Arg1}], Arg2)
        end
    end),
    ?H:add_fn(Obj, <<"replyTo">>, 2, fun(_, Args) ->
        js_reply(sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"noreply">>, 1, fun(_, Args) ->
        State = sunbeam_rt:arg_at(Args, 0),
        Opts = sunbeam_rt:arg_at(Args, 1),
        make_result_obj([{<<"noreply">>, State}], Opts)
    end),
    ?H:add_fn(Obj, <<"stopResult">>, 2, fun(_, Args) ->
        Reason = sunbeam_rt:arg_at(Args, 0),
        State = sunbeam_rt:arg_at(Args, 1),
        case length(Args) >= 3 of
            true ->
                Reply = sunbeam_rt:arg_at(Args, 2),
                sunbeam_js:new_object([
                    {<<"stop">>, Reason},
                    {<<"reply">>, Reply},
                    {<<"state">>, State}
                ]);
            false ->
                sunbeam_js:new_object([
                    {<<"stop">>, Reason},
                    {<<"state">>, State}
                ])
        end
    end),
    ?H:add_fn(Obj, <<"childSpec">>, 1, fun(_, Args) ->
        js_child_spec(Args)
    end),
    ?H:add_fn(Obj, <<"define">>, 1, fun(_, Args) ->
        js_define_server(sunbeam_rt:arg_at(Args, 0))
    end),
    Obj.

is_from_handle({ts_obj, _} = Obj) ->
    sunbeam_js:has_own_prop(Obj, <<"__sunbeam_from_id">>);
is_from_handle({ts_otp_tuple, {Pid, _Tag}}) when is_pid(Pid) ->
    true;
is_from_handle(_) ->
    false.

make_result_obj(BasePairs, Opts) ->
    ExtraPairs = case sunbeam_js:is_object_like(Opts) of
        false ->
            [];
        true ->
            lists:filtermap(
                fun(K) ->
                    case sunbeam_js:has_own_prop(Opts, K) of
                        true -> {true, {K, sunbeam_js:get_prop(Opts, K)}};
                        false -> false
                    end
                end,
                [<<"timeout">>, <<"hibernate">>, <<"continue">>]
            )
    end,
    sunbeam_js:new_object(BasePairs ++ ExtraPairs).

%%====================================================================
%% Start / Stop / Call / Cast / Whereis / Reply / ChildSpec
%%====================================================================

js_start(StartMode, Args) ->
    RawHandler = sunbeam_rt:arg_at(Args, 0),
    InitArg = sunbeam_rt:arg_at(Args, 1),
    Opts = sunbeam_rt:arg_at(Args, 2),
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
            case get(sunbeam_reloading_module) of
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
    sunbeam_rt:escape_req_arena(),
    sunbeam_gc:barrier(Payload),
    gen_server:start_link(?MODULE, Payload, Opts);
do_gen_server_start(start_link, RegSpec, Payload, Opts) ->
    sunbeam_rt:escape_req_arena(),
    sunbeam_gc:barrier(Payload),
    gen_server:start_link(RegSpec, ?MODULE, Payload, Opts);
do_gen_server_start(start, unnamed, Payload, Opts) ->
    sunbeam_rt:escape_req_arena(),
    sunbeam_gc:barrier(Payload),
    gen_server:start(?MODULE, Payload, Opts);
do_gen_server_start(start, RegSpec, Payload, Opts) ->
    sunbeam_rt:escape_req_arena(),
    sunbeam_gc:barrier(Payload),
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
    Obj = sunbeam_js:new_object([
        {<<"pid">>, Pid},
        {<<"name">>, NameVal}
    ]),
    ?H:add_fn(Obj, <<"call">>, 1, fun(_, Args) ->
        Msg = sunbeam_rt:arg_at(Args, 0),
        Timeout = ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000),
        call_target(Pid, Msg, Timeout)
    end),
    ?H:add_fn(Obj, <<"cast">>, 1, fun(_, Args) ->
        Msg = sunbeam_rt:arg_at(Args, 0),
        cast_target(Pid, Msg)
    end),
    ?H:add_fn(Obj, <<"stop">>, 0, fun(_, Args) ->
        Reason = sunbeam_rt:arg_at(Args, 0),
        Timeout = ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), infinity),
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
    case sunbeam_js:get_prop(Obj, <<"pid">>) of
        Pid when is_pid(Pid) ->
            Pid;
        _ ->
            case sunbeam_js:get_prop(Obj, <<"global">>) of
                undefined ->
                    case sunbeam_js:get_prop(Obj, <<"name">>) of
                        undefined ->
                            ?H:throw_error(<<"TypeError">>, <<"Invalid GenServer target">>);
                        NameVal ->
                            NameAtom = ?H:to_atom(NameVal),
                            case sunbeam_js:get_prop(Obj, <<"node">>) of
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
        true -> {sunbeam_wire, ?H:to_wire(Msg)};
        false ->
            sunbeam_rt:maybe_escape_val(Msg),
            sunbeam_gc:barrier(Msg),
            {sunbeam_local, Msg}
    end,
    HadIsoTurn = erlang:get(sunbeam_has_iso_turn) =/= undefined,
    case HadIsoTurn of
        true -> sunbeam_rt:iso_turn_leave_if_held();
        false -> ok
    end,
    InAsync = erlang:get(sunbeam_in_async_proc) =:= true,
    case InAsync of
        true -> sunbeam_gc:mark_parked(Msg);
        false -> ok
    end,
    try gen_server:call(ErlTarget, Envelope, Timeout) of
        {sunbeam_local, JsReply} -> JsReply;
        {sunbeam_wire, WireReply} -> ?H:from_wire(WireReply);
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
            sunbeam_rt:throw_js(ErrVal);
        exit:{Reason, _} ->
            ?H:throw_error(<<"Error">>,
                <<"GenServer.call failed: ", (?H:format_reason(Reason))/binary>>);
        exit:Reason ->
            ?H:throw_error(<<"Error">>,
                <<"GenServer.call failed: ", (?H:format_reason(Reason))/binary>>)
    after
        case InAsync of
            true -> sunbeam_gc:mark_active();
            false -> ok
        end,
        case HadIsoTurn of
            true -> sunbeam_rt:iso_turn_enter_if_iso();
            false -> ok
        end
    end.

cast_target(Target, Msg) ->
    ErlTarget = resolve_target(Target),
    Envelope = case ?H:is_remote_target(ErlTarget) of
        true -> {sunbeam_wire, ?H:to_wire(Msg)};
        false ->
            sunbeam_rt:maybe_escape_val(Msg),
            sunbeam_gc:barrier(Msg),
            {sunbeam_local, Msg}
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
    case sunbeam_js:get_prop(Obj, <<"global">>) of
        undefined ->
            case sunbeam_js:get_prop(Obj, <<"name">>) of
                undefined -> null;
                null -> null;
                NameVal ->
                    NameBin = ?H:to_bin(NameVal),
                    case sunbeam_js:get_prop(Obj, <<"node">>) of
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
    case sunbeam_js:get_prop(FromObj, <<"__sunbeam_from_id">>) of
        Id when is_integer(Id) ->
            case ?H:get_meta({gs_from, Id}) of
                {From, EnvKind} ->
                    ?H:del_meta({gs_from, Id}),
                    sunbeam_rt:maybe_escape_val(ReplyVal),
                    sunbeam_gc:barrier(ReplyVal),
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
    sunbeam_rt:escape_req_arena(),
    RawHandler = sunbeam_rt:arg_at(Args, 0),
    InitArg = sunbeam_rt:arg_at(Args, 1),
    Opts = sunbeam_rt:arg_at(Args, 2),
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
    SpecObj = sunbeam_js:new_object([
        {<<"id">>, DefaultId},
        {<<"start">>, StartFn},
        {<<"restart">>, Restart},
        {<<"shutdown">>, Shutdown},
        {<<"type">>, <<"worker">>}
    ]),
    sunbeam_js:define_property(SpecObj, <<"__sunbeam_mfa_id">>, #{
        value => SpecKey, writable => false, enumerable => false, configurable => true
    }),
    ?H:put_meta({child_mfa, SpecKey}, {?MODULE, start_link_child, [SpecKey]}),
    SpecObj.

%%====================================================================
%% OTP gen_server Callbacks
%%====================================================================

init({RawHandler, InitArg, ExtraMeta}) ->
    sunbeam_gc:mark_active(),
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
                interpret_init(sunbeam_rt:call(InitFn, HandlerObj, [InitArg]))
            catch
                throw:{ts_throw, ErrVal} ->
                    ?H:untrack_process(self()),
                    {stop, {js_error, ErrVal}}
            end
    end,
    case InitRes of
        {ok, UserState} ->
            GS = #gs_state{
                handler = HandlerObj,
                raw_handler = RawHandler,
                user_state = UserState,
                handler_mod = ModAtom,
                export_key = ExportKey,
                hint_name = HintName
            },
            gc_quiesce_gs(GS),
            {ok, GS};
        {ok, UserState, Extra} ->
            GS = #gs_state{
                handler = HandlerObj,
                raw_handler = RawHandler,
                user_state = UserState,
                handler_mod = ModAtom,
                export_key = ExportKey,
                hint_name = HintName
            },
            gc_quiesce_gs(GS),
            {ok, GS, Extra};
        ignore ->
            ?H:untrack_process(self()),
            ignore;
        {stop, Reason} ->
            ?H:untrack_process(self()),
            {stop, Reason}
    end.

gc_quiesce_gs(#gs_state{handler = H, raw_handler = R, user_state = U}) ->
    sunbeam_gc:mark_quiescent({H, R, U}).

gc_quiesce_async_out({noreply, NextState}) ->
    gc_quiesce_gs(NextState);
gc_quiesce_async_out({noreply, NextState, _}) ->
    gc_quiesce_gs(NextState);
gc_quiesce_async_out({stop, _Reason, NextState}) ->
    gc_quiesce_gs(NextState);
gc_quiesce_async_out(_) ->
    ok.

handle_call(RawRequest, From, State = #gs_state{handler = HandlerObj, user_state = UserState}) ->
    sunbeam_gc:mark_active(),
    {EnvKind, JsMsg} = unwrap_envelope(RawRequest),
    case find_method(HandlerObj, [<<"handleCall">>, <<"handle_call">>]) of
        undefined ->
            gc_quiesce_gs(State),
            {reply, wrap_reply(EnvKind, From, sunbeam_js:new_object([{<<"error">>, <<"unhandled_call">>}])), State};
        CallFn ->
            {FromJs, FromId} = make_from_handle(From, EnvKind),
            Res = try
                sunbeam_rt:call(CallFn, HandlerObj, [JsMsg, FromJs, UserState])
            catch
                throw:{ts_throw, ErrVal} ->
                    ?H:del_meta({gs_from, FromId}),
                    exit({js_error, ErrVal})
            end,
            Out = interpret_call_result(Res, EnvKind, From, State),
            case Out of
                {reply, Reply, NextState} ->
                    ?H:del_meta({gs_from, FromId}),
                    sunbeam_gc:barrier(Reply),
                    gc_quiesce_gs(NextState),
                    Out;
                {reply, Reply, NextState, _} ->
                    ?H:del_meta({gs_from, FromId}),
                    sunbeam_gc:barrier(Reply),
                    gc_quiesce_gs(NextState),
                    Out;
                {noreply, NextState} ->
                    gc_quiesce_gs(NextState),
                    Out;
                {noreply, NextState, _} ->
                    gc_quiesce_gs(NextState),
                    Out;
                {stop, _, Reply, NextState} ->
                    ?H:del_meta({gs_from, FromId}),
                    sunbeam_gc:barrier(Reply),
                    gc_quiesce_gs(NextState),
                    Out;
                {stop, _, NextState} ->
                    ?H:del_meta({gs_from, FromId}),
                    gc_quiesce_gs(NextState),
                    Out
            end
    end.

handle_cast(RawMsg, State = #gs_state{handler = HandlerObj, user_state = UserState}) ->
    sunbeam_gc:mark_active(),
    {_EnvKind, JsMsg} = unwrap_envelope(RawMsg),
    case find_method(HandlerObj, [<<"handleCast">>, <<"handle_cast">>]) of
        undefined ->
            gc_quiesce_gs(State),
            {noreply, State};
        CastFn ->
            Res = try
                sunbeam_rt:call(CastFn, HandlerObj, [JsMsg, UserState])
            catch
                throw:{ts_throw, ErrVal} ->
                    exit({js_error, ErrVal})
            end,
            Out = interpret_async_result(Res, State),
            gc_quiesce_async_out(Out),
            Out
    end.

handle_info(RawInfo, State = #gs_state{handler = HandlerObj, user_state = UserState}) ->
    sunbeam_gc:mark_active(),
    {_EnvKind, JsInfo} = unwrap_envelope(RawInfo),
    case find_method(HandlerObj, [<<"handleInfo">>, <<"handle_info">>, <<"info">>]) of
        undefined ->
            gc_quiesce_gs(State),
            {noreply, State};
        InfoFn ->
            Res = try
                sunbeam_rt:call(InfoFn, HandlerObj, [JsInfo, UserState])
            catch
                throw:{ts_throw, ErrVal} ->
                    exit({js_error, ErrVal})
            end,
            Out = interpret_async_result(Res, State),
            gc_quiesce_async_out(Out),
            Out
    end.

handle_continue(ContinueArg, State = #gs_state{handler = HandlerObj, user_state = UserState}) ->
    sunbeam_gc:mark_active(),
    case find_method(HandlerObj, [<<"handleContinue">>, <<"handle_continue">>, <<"continue">>]) of
        undefined ->
            gc_quiesce_gs(State),
            {noreply, State};
        ContFn ->
            Res = try
                sunbeam_rt:call(ContFn, HandlerObj, [ContinueArg, UserState])
            catch
                throw:{ts_throw, ErrVal} ->
                    exit({js_error, ErrVal})
            end,
            Out = interpret_async_result(Res, State),
            gc_quiesce_async_out(Out),
            Out
    end.

terminate(Reason, #gs_state{handler = HandlerObj, user_state = UserState}) ->
    sunbeam_gc:mark_active(),
    ?H:untrack_process(self()),
    case find_method(HandlerObj, [<<"terminate">>]) of
        undefined ->
            ok;
        TermFn ->
            try
                _ = sunbeam_rt:call(TermFn, HandlerObj, [?H:from_wire(Reason), UserState]),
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
    sunbeam_gc:mark_active(),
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
            Res = sunbeam_rt:call(ChangeFn, NewHandler, [
                ?H:from_wire(OldVsn),
                UserState,
                ?H:from_wire(Extra)
            ]),
            interpret_code_change(Res, UserState)
    end,
    NextState = State#gs_state{
        handler = NewHandler,
        raw_handler = NewRaw,
        user_state = NewUserState
    },
    gc_quiesce_gs(NextState),
    {ok, NextState}.

%%====================================================================
%% Callback Return Value Interpreters
%%====================================================================

interpret_init({ts_obj, _} = Obj) ->
    StopVal = case sunbeam_js:has_own_prop(Obj, <<"stop">>) of
        true -> sunbeam_js:get_prop(Obj, <<"stop">>);
        false -> undefined
    end,
    IgnoreVal = case sunbeam_js:has_own_prop(Obj, <<"ignore">>) of
        true -> sunbeam_js:get_prop(Obj, <<"ignore">>);
        false -> false
    end,
    if
        StopVal =/= undefined, StopVal =/= false ->
            {stop, ?H:normalize_reason(StopVal)};
        IgnoreVal =:= true ->
            ignore;
        true ->
            case sunbeam_js:has_own_prop(Obj, <<"ok">>) of
                true ->
                    OkState = sunbeam_js:get_prop(Obj, <<"ok">>),
                    case extract_otp_action(Obj) of
                        none -> {ok, OkState};
                        Action -> {ok, OkState, Action}
                    end;
                false ->
                    {ok, Obj}
            end
    end;
interpret_init(BareState) ->
    {ok, BareState}.

extract_otp_action(Obj) ->
    case sunbeam_js:has_own_prop(Obj, <<"continue">>) of
        true ->
            {continue, sunbeam_js:get_prop(Obj, <<"continue">>)};
        false ->
            case sunbeam_js:has_own_prop(Obj, <<"hibernate">>) andalso
                 sunbeam_js:get_prop(Obj, <<"hibernate">>) =:= true of
                true ->
                    hibernate;
                false ->
                    case sunbeam_js:has_own_prop(Obj, <<"timeout">>) of
                        true ->
                            ?H:to_timeout(sunbeam_js:get_prop(Obj, <<"timeout">>), infinity);
                        false ->
                            none
                    end
            end
    end.

interpret_call_result({ts_arr, _} = Arr, EnvKind, From, State) ->
    case sunbeam_js:array_to_list(Arr) of
        [Reply, NewUserState] ->
            {reply, wrap_reply(EnvKind, From, Reply), State#gs_state{user_state = NewUserState}};
        _ ->
            {reply, wrap_reply(EnvKind, From, Arr), State}
    end;
interpret_call_result({ts_obj, _} = Obj, EnvKind, From, State = #gs_state{user_state = CurState}) ->
    HasStop = sunbeam_js:has_own_prop(Obj, <<"stop">>),
    StopVal = case HasStop of true -> sunbeam_js:get_prop(Obj, <<"stop">>); false -> undefined end,
    if
        HasStop, StopVal =/= undefined, StopVal =/= false ->
            Reason = ?H:normalize_reason(StopVal),
            NewUserState = case sunbeam_js:has_own_prop(Obj, <<"state">>) of
                true -> sunbeam_js:get_prop(Obj, <<"state">>);
                false -> CurState
            end,
            case sunbeam_js:has_own_prop(Obj, <<"reply">>) of
                true ->
                    Reply = sunbeam_js:get_prop(Obj, <<"reply">>),
                    {stop, Reason, wrap_reply(EnvKind, From, Reply), State#gs_state{user_state = NewUserState}};
                false ->
                    {stop, Reason, State#gs_state{user_state = NewUserState}}
            end;
        true ->
            case sunbeam_js:has_own_prop(Obj, <<"reply">>) of
                true ->
                    Reply = sunbeam_js:get_prop(Obj, <<"reply">>),
                    NewUserState = case sunbeam_js:has_own_prop(Obj, <<"state">>) of
                        true -> sunbeam_js:get_prop(Obj, <<"state">>);
                        false -> CurState
                    end,
                    NextState = State#gs_state{user_state = NewUserState},
                    WrappedReply = wrap_reply(EnvKind, From, Reply),
                    case extract_otp_action(Obj) of
                        none -> {reply, WrappedReply, NextState};
                        Action -> {reply, WrappedReply, NextState, Action}
                    end;
                false ->
                    case sunbeam_js:has_own_prop(Obj, <<"noreply">>) of
                        true ->
                            NoReplyVal = sunbeam_js:get_prop(Obj, <<"noreply">>),
                            NewUserState = case {NoReplyVal, sunbeam_js:has_own_prop(Obj, <<"state">>)} of
                                {true, true} -> sunbeam_js:get_prop(Obj, <<"state">>);
                                _ -> NoReplyVal
                            end,
                            NextState = State#gs_state{user_state = NewUserState},
                            case extract_otp_action(Obj) of
                                none -> {noreply, NextState};
                                Action -> {noreply, NextState, Action}
                            end;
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
    HasStop = sunbeam_js:has_own_prop(Obj, <<"stop">>),
    StopVal = case HasStop of true -> sunbeam_js:get_prop(Obj, <<"stop">>); false -> undefined end,
    if
        HasStop, StopVal =/= undefined, StopVal =/= false ->
            Reason = ?H:normalize_reason(StopVal),
            NewUserState = case sunbeam_js:has_own_prop(Obj, <<"state">>) of
                true -> sunbeam_js:get_prop(Obj, <<"state">>);
                false -> CurState
            end,
            {stop, Reason, State#gs_state{user_state = NewUserState}};
        true ->
            case sunbeam_js:has_own_prop(Obj, <<"noreply">>) of
                true ->
                    NoReplyVal = sunbeam_js:get_prop(Obj, <<"noreply">>),
                    NewUserState = case {NoReplyVal, sunbeam_js:has_own_prop(Obj, <<"state">>)} of
                        {true, true} -> sunbeam_js:get_prop(Obj, <<"state">>);
                        _ -> NoReplyVal
                    end,
                    NextState = State#gs_state{user_state = NewUserState},
                    case extract_otp_action(Obj) of
                        none -> {noreply, NextState};
                        Action -> {noreply, NextState, Action}
                    end;
                false ->
                    {noreply, State#gs_state{user_state = Obj}}
            end
    end;
interpret_async_result(BareNewState, State) ->
    {noreply, State#gs_state{user_state = BareNewState}}.

interpret_code_change(undefined, CurState) ->
    CurState;
interpret_code_change({ts_obj, _} = Obj, _CurState) ->
    case sunbeam_js:has_own_prop(Obj, <<"ok">>) of
        true -> sunbeam_js:get_prop(Obj, <<"ok">>);
        false -> Obj
    end;
interpret_code_change(NewState, _CurState) ->
    NewState.

%%====================================================================
%% Envelope & Reply Wrapping (Local zero-copy vs Cross-node wire)
%%====================================================================

unwrap_envelope({sunbeam_local, JsVal}) -> {local, JsVal};
unwrap_envelope({sunbeam_wire, WireVal}) -> {wire, ?H:from_wire(WireVal)};
unwrap_envelope(RawErl) -> {raw, ?H:from_wire(RawErl)}.

wrap_reply(local, {CallerPid, _}, JsReply) when node(CallerPid) =:= node() ->
    {sunbeam_local, JsReply};
wrap_reply(local, _From, JsReply) ->
    {sunbeam_wire, ?H:to_wire(JsReply)};
wrap_reply(wire, _From, JsReply) ->
    {sunbeam_wire, ?H:to_wire(JsReply)};
wrap_reply(raw, _From, JsReply) ->
    ?H:to_wire(JsReply).

make_from_handle({CallerPid, Tag} = From, EnvKind) ->
    Id = erlang:unique_integer([positive]),
    ?H:put_meta({gs_from, Id}, {From, EnvKind}),
    Obj = sunbeam_js:new_object([
        {<<"pid">>, CallerPid},
        {<<"tag">>, Tag}
    ]),
    sunbeam_js:define_property(Obj, <<"__sunbeam_from_id">>, #{
        value => Id, writable => false, enumerable => false, configurable => true
    }),
    {Obj, Id}.

%%====================================================================
%% Handler Instantiation & Hot-Reload Module Introspection
%%====================================================================

instantiate_handler({ts_fast_fn, _, _, _, _} = Fn) ->
    Res = sunbeam_rt:call(Fn, undefined, []),
    case sunbeam_js:is_object_like(Res) of
        true -> Res;
        false ->
            ?H:throw_error(<<"TypeError">>,
                <<"GenServer handler factory must return a handler object">>)
    end;
instantiate_handler({ts_fn, Ref} = Fn) ->
    case sunbeam_js:get_heap(Ref) of
        #{kind := class} ->
            sunbeam_rt:construct(Fn, []);
        _ ->
            case is_handler_ctor(Fn) of
                true ->
                    sunbeam_rt:construct(Fn, []);
                false ->
                    Res = sunbeam_rt:call(Fn, undefined, []),
                    case sunbeam_js:is_object_like(Res) of
                        true -> Res;
                        false ->
                            ?H:throw_error(<<"TypeError">>,
                                <<"GenServer handler factory must return a handler object">>)
                    end
            end
    end;
instantiate_handler(Obj) ->
    case sunbeam_js:is_object_like(Obj) of
        true ->
            Obj;
        false ->
            ?H:throw_error(<<"TypeError">>,
                <<"GenServer handler must be a class, handler object, or factory function">>)
    end.

is_handler_ctor(Fn) ->
    case sunbeam_rt:is_constructor(Fn) of
        false ->
            false;
        true ->
            case sunbeam_js:get_prop(Fn, <<"prototype">>) of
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
    case sunbeam_js:get_prop(Obj, Key) of
        Fn when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) -> Fn;
        _ -> find_method(Obj, Rest)
    end.

register_gs(_Pid, undefined, _ExportKey, _HintName) ->
    ok;
register_gs(Pid, ModAtom, ExportKey, HintName) ->
    ?H:ensure_tables(),
    ets:insert(sunbeam_gs_registry, {Pid, #{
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

extract_hint_name({ts_fast_fn, _, _, Name, _}) when is_binary(Name), byte_size(Name) > 0 ->
    Name;
extract_hint_name({ts_fast_fn, _, _, _, _}) ->
    undefined;
extract_hint_name({ts_fn, Ref}) ->
    case sunbeam_js:get_heap(Ref) of
        #{name := Name} when is_binary(Name), byte_size(Name) > 0 -> Name;
        _ -> undefined
    end;
extract_hint_name({ts_obj, _} = Obj) ->
    case sunbeam_js:get_prop(Obj, <<"constructor">>) of
        {ts_fn, CRef} ->
            case sunbeam_js:get_heap(CRef) of
                #{name := <<"Object">>} -> undefined;
                #{name := Name} when is_binary(Name), byte_size(Name) > 0 -> Name;
                _ -> undefined
            end;
        {ts_fast_fn, _, _, <<"Object">>, _} ->
            undefined;
        {ts_fast_fn, _, _, Name, _} when is_binary(Name), byte_size(Name) > 0 ->
            Name;
        _ ->
            undefined
    end;
extract_hint_name(_) ->
    undefined.

extract_mod_from_handler({ts_fast_fn, _, DirectFun, _, _}) when is_function(DirectFun) ->
    mod_if_sunbeam(erlang:fun_info(DirectFun, module));
extract_mod_from_handler({ts_fn, Ref} = Fn) ->
    case extract_mod_from_fn_ref(Ref) of
        undefined ->
            case sunbeam_js:get_prop(Fn, <<"prototype">>) of
                {ts_obj, _} = Proto -> extract_mod_from_obj_methods(Proto);
                _ -> undefined
            end;
        Mod ->
            Mod
    end;
extract_mod_from_handler({ts_obj, _} = Obj) ->
    case extract_mod_from_obj_methods(Obj) of
        undefined ->
            case sunbeam_js:get_prop(Obj, <<"constructor">>) of
                {ts_fn, CRef} -> extract_mod_from_fn_ref(CRef);
                {ts_fast_fn, _, DirectFun, _, _} when is_function(DirectFun) ->
                    mod_if_sunbeam(erlang:fun_info(DirectFun, module));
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
    case sunbeam_js:get_prop(Obj, K) of
        {ts_fn, Ref} ->
            case extract_mod_from_fn_ref(Ref) of
                undefined -> extract_mod_from_method_list(Obj, Rest);
                Mod -> Mod
            end;
        {ts_fast_fn, _, DirectFun, _, _} when is_function(DirectFun) ->
            case mod_if_sunbeam(erlang:fun_info(DirectFun, module)) of
                undefined -> extract_mod_from_method_list(Obj, Rest);
                Mod -> Mod
            end;
        _ ->
            extract_mod_from_method_list(Obj, Rest)
    end.

extract_mod_from_fn_ref(Ref) ->
    case sunbeam_rt:get_mod_atom_for_fn({ts_fn, Ref}) of
        {ok, Mod} ->
            mod_if_sunbeam({module, Mod});
        undefined ->
            undefined
    end.

mod_if_sunbeam({module, Mod}) when is_atom(Mod) ->
    case atom_to_binary(Mod, utf8) of
        <<"sunbeam$mod$", _/binary>> -> Mod;
        <<"sunbeam_std_tests", _/binary>> -> Mod;
        _ ->
            %% Allow any user/test module except runtime internals
            case lists:member(Mod, [
                sunbeam_rt, sunbeam_js, sunbeam_builtins, sunbeam_builtins_proto,
                sunbeam_otp, sunbeam_event_loop, sunbeam_std_gen_server,
                sunbeam_std_helpers, sunbeam_std_supervisor, sunbeam_std_hot_reload
            ]) of
                true -> undefined;
                false -> Mod
            end
    end;
mod_if_sunbeam(_) ->
    undefined.

find_export_key_in_module(ModAtom, RawHandler, HintName) ->
    case ets:lookup(sunbeam_modules, ModAtom) of
        [{ModAtom, _State, ExportsObj, ModuleObj}] ->
            LiveExports = case sunbeam_js:is_object_like(ModuleObj) of
                true -> sunbeam_js:get_prop(ModuleObj, <<"exports">>);
                false -> ExportsObj
            end,
            match_export_key(LiveExports, RawHandler, HintName);
        [] ->
            HintName
    end.

match_export_key(ExportsObj, RawHandler, HintName) ->
    case sunbeam_js:is_object_like(ExportsObj) of
        false ->
            HintName;
        true ->
            Keys = sunbeam_js:own_keys(ExportsObj),
            case find_exact_export(ExportsObj, Keys, RawHandler) of
                {ok, Key} ->
                    Key;
                error ->
                    case HintName of
                        undefined ->
                            case sunbeam_js:has_own_prop(ExportsObj, <<"default">>) of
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
    Val = sunbeam_js:get_prop(ExportsObj, K),
    case Val =:= Target of
        true ->
            {ok, K};
        false ->
            case Target of
                {ts_obj, _} ->
                    case sunbeam_js:get_prop(Target, <<"constructor">>) =:= Val of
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
    ExportsObj = case ets:lookup(sunbeam_modules, ModAtom) of
        [{ModAtom, _State, ExpObj, ModObj}] ->
            case sunbeam_js:is_object_like(ModObj) of
                true -> sunbeam_js:get_prop(ModObj, <<"exports">>);
                false -> ExpObj
            end;
        [] ->
            try sunbeam_rt:import_mod(ModAtom)
            catch _:_ -> undefined
            end
    end,
    case sunbeam_js:is_object_like(ExportsObj) of
        false ->
            error;
        true ->
            Candidates = lists:filter(fun(K) -> is_binary(K) end, [ExportKey, HintName, <<"default">>]),
            case lookup_first_handler(ExportsObj, Candidates) of
                {ok, Handler} ->
                    {ok, Handler};
                error ->
                    %% Fallback: scan exports for any GenServer class/object
                    scan_exports_for_handler(ExportsObj, sunbeam_js:own_keys(ExportsObj))
            end
    end.

lookup_first_handler(_ExportsObj, []) ->
    error;
lookup_first_handler(ExportsObj, [Key | Rest]) ->
    case sunbeam_js:has_own_prop(ExportsObj, Key) of
        true ->
            Val = unwrap_server_def(sunbeam_js:get_prop(ExportsObj, Key)),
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
    Val = unwrap_server_def(sunbeam_js:get_prop(ExportsObj, Key)),
    case is_valid_handler_candidate(Val) of
        true -> {ok, Val};
        false -> scan_exports_for_handler(ExportsObj, Rest)
    end;
scan_exports_for_handler(ExportsObj, [_ | Rest]) ->
    scan_exports_for_handler(ExportsObj, Rest).

unwrap_server_def({ts_obj, _} = Obj) ->
    case sunbeam_js:has_own_prop(Obj, <<"__sb_handler">>) of
        true -> sunbeam_js:get_prop(Obj, <<"__sb_handler">>);
        false -> Obj
    end;
unwrap_server_def(Other) ->
    Other.

is_valid_handler_candidate({ts_fn, Ref} = Fn) ->
    case sunbeam_js:get_heap(Ref) of
        #{kind := class} -> true;
        _ -> is_handler_ctor(Fn)
    end;
is_valid_handler_candidate({ts_obj, _} = Obj) ->
    has_any_gs_method(Obj);
is_valid_handler_candidate(_) ->
    false.

%%====================================================================
%% First-Class Typed `defineServer(spec)` Builder
%%====================================================================

js_define_server(Spec) ->
    case sunbeam_js:is_object_like(Spec) of
        false ->
            ?H:throw_error(<<"TypeError">>, <<"defineServer requires a server specification object">>);
        true ->
            ok
    end,
    CallsObj = case ?H:opt(Spec, <<"calls">>, undefined) of
        {ts_obj, _} = CO -> CO;
        _ -> sunbeam_js:new_object()
    end,
    CastsObj = case ?H:opt(Spec, <<"casts">>, undefined) of
        {ts_obj, _} = CaO -> CaO;
        _ -> sunbeam_js:new_object()
    end,
    CallKeys = sunbeam_js:own_enumerable_keys(CallsObj),
    CastKeys = sunbeam_js:own_enumerable_keys(CastsObj),
    HandlerObj = build_defined_handler(Spec, CallsObj, CastsObj),
    %% Detect originating TS module from any function in Spec so hot reload works!
    DetectedMod = extract_mod_from_spec(Spec, CallsObj, CastsObj, CallKeys, CastKeys),
    DefObj = sunbeam_js:new_object(),
    sunbeam_js:define_property(DefObj, <<"__sb_handler">>, #{
        value => HandlerObj, writable => false, enumerable => false, configurable => true
    }),
    StartFn = fun(Mode, Args) ->
        InitArg = sunbeam_rt:arg_at(Args, 0),
        Opts = maybe_inject_mod(sunbeam_rt:arg_at(Args, 1), DetectedMod),
        BaseRef = js_start(Mode, [HandlerObj, InitArg, Opts]),
        case BaseRef of
            null -> null;
            _ -> attach_typed_methods(BaseRef, sunbeam_js:get_prop(BaseRef, <<"pid">>), CallKeys, CastKeys)
        end
    end,
    ?H:add_fn(DefObj, <<"startLink">>, 0, fun(_, Args) ->
        StartFn(start_link, Args)
    end),
    ?H:add_fn(DefObj, <<"start">>, 0, fun(_, Args) ->
        StartFn(start, Args)
    end),
    ?H:add_fn(DefObj, <<"childSpec">>, 0, fun(_, Args) ->
        InitArg = sunbeam_rt:arg_at(Args, 0),
        Opts = maybe_inject_mod(sunbeam_rt:arg_at(Args, 1), DetectedMod),
        js_child_spec([HandlerObj, InitArg, Opts])
    end),
    ?H:add_fn(DefObj, <<"connect">>, 1, fun(_, Args) ->
        Target = sunbeam_rt:arg_at(Args, 0),
        make_typed_proxy(Target, CallKeys, CastKeys)
    end),
    ?H:add_fn(DefObj, <<"remote">>, 2, fun(_, Args) ->
        NameBin = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        NodeBin = ?H:to_bin(sunbeam_rt:arg_at(Args, 1)),
        TargetObj = sunbeam_js:new_object([{<<"name">>, NameBin}, {<<"node">>, NodeBin}]),
        make_typed_proxy(TargetObj, CallKeys, CastKeys)
    end),
    ?H:add_fn(DefObj, <<"global">>, 1, fun(_, Args) ->
        NameBin = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        TargetObj = sunbeam_js:new_object([{<<"global">>, NameBin}]),
        make_typed_proxy(TargetObj, CallKeys, CastKeys)
    end),
    ?H:add_fn(DefObj, <<"whereis">>, 1, fun(_, Args) ->
        case js_whereis(sunbeam_rt:arg_at(Args, 0)) of
            null -> null;
            BaseRef -> attach_typed_methods(BaseRef, sunbeam_js:get_prop(BaseRef, <<"pid">>), CallKeys, CastKeys)
        end
    end),
    DefObj.

build_defined_handler(Spec, CallsObj, CastsObj) ->
    H = sunbeam_js:new_object(),
    case sunbeam_js:get_prop(Spec, <<"init">>) of
        InitFn when is_tuple(InitFn), (element(1, InitFn) =:= ts_fn orelse element(1, InitFn) =:= ts_fast_fn) ->
            sunbeam_js:set_prop(H, <<"init">>, InitFn);
        _ -> ok
    end,
    ?H:add_fn(H, <<"handleCall">>, 3, fun(_, [Msg, From, State]) ->
        case sunbeam_js:is_object_like(Msg) andalso sunbeam_js:has_own_prop(Msg, <<"__sb_call">>) of
            true ->
                MethodName = ?H:to_bin(sunbeam_js:get_prop(Msg, <<"__sb_call">>)),
                ArgsList = case sunbeam_js:get_prop(Msg, <<"args">>) of
                    {ts_arr, _} = Arr -> sunbeam_js:array_to_list(Arr);
                    _ -> []
                end,
                case sunbeam_js:get_prop(CallsObj, MethodName) of
                    MethodFn when is_tuple(MethodFn), (element(1, MethodFn) =:= ts_fn orelse element(1, MethodFn) =:= ts_fast_fn) ->
                        sunbeam_rt:call(MethodFn, CallsObj, [State | ArgsList]);
                    _ ->
                        ?H:throw_error(<<"TypeError">>, <<"Unknown server call method: ", MethodName/binary>>)
                end;
            false ->
                case sunbeam_js:get_prop(Spec, <<"handleCall">>) of
                    RawCallFn when is_tuple(RawCallFn), (element(1, RawCallFn) =:= ts_fn orelse element(1, RawCallFn) =:= ts_fast_fn) ->
                        sunbeam_rt:call(RawCallFn, Spec, [Msg, From, State]);
                    _ ->
                        sunbeam_js:new_object([{<<"reply">>, sunbeam_js:new_object([{<<"error">>, <<"unhandled_call">>}])}, {<<"state">>, State}])
                end
        end
    end),
    ?H:add_fn(H, <<"handleCast">>, 2, fun(_, [Msg, State]) ->
        case sunbeam_js:is_object_like(Msg) andalso sunbeam_js:has_own_prop(Msg, <<"__sb_cast">>) of
            true ->
                MethodName = ?H:to_bin(sunbeam_js:get_prop(Msg, <<"__sb_cast">>)),
                ArgsList = case sunbeam_js:get_prop(Msg, <<"args">>) of
                    {ts_arr, _} = Arr -> sunbeam_js:array_to_list(Arr);
                    _ -> []
                end,
                case sunbeam_js:get_prop(CastsObj, MethodName) of
                    MethodFn when is_tuple(MethodFn), (element(1, MethodFn) =:= ts_fn orelse element(1, MethodFn) =:= ts_fast_fn) ->
                        sunbeam_rt:call(MethodFn, CastsObj, [State | ArgsList]);
                    _ ->
                        State
                end;
            false ->
                case sunbeam_js:get_prop(Spec, <<"handleCast">>) of
                    RawCastFn when is_tuple(RawCastFn), (element(1, RawCastFn) =:= ts_fn orelse element(1, RawCastFn) =:= ts_fast_fn) ->
                        sunbeam_rt:call(RawCastFn, Spec, [Msg, State]);
                    _ ->
                        State
                end
        end
    end),
    copy_optional_cb(Spec, H, [<<"info">>, <<"handleInfo">>, <<"handle_info">>], <<"handleInfo">>),
    copy_optional_cb(Spec, H, [<<"continue">>, <<"handleContinue">>, <<"handle_continue">>], <<"handleContinue">>),
    copy_optional_cb(Spec, H, [<<"codeChange">>, <<"code_change">>], <<"codeChange">>),
    copy_optional_cb(Spec, H, [<<"terminate">>], <<"terminate">>),
    H.

copy_optional_cb(_Spec, _Target, [], _DestKey) ->
    ok;
copy_optional_cb(Spec, Target, [SrcKey | Rest], DestKey) ->
    case sunbeam_js:get_prop(Spec, SrcKey) of
        Fn when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
            sunbeam_js:set_prop(Target, DestKey, Fn),
            ok;
        _ ->
            copy_optional_cb(Spec, Target, Rest, DestKey)
    end.

attach_typed_methods(RefObj, Target, CallKeys, CastKeys) ->
    lists:foreach(
        fun(Key) ->
            ?H:add_fn(RefObj, Key, 0, fun(_, Args) ->
                Msg = sunbeam_js:new_object([
                    {<<"__sb_call">>, Key},
                    {<<"args">>, sunbeam_js:new_array(Args)}
                ]),
                call_target(Target, Msg, 5000)
            end)
        end,
        CallKeys
    ),
    lists:foreach(
        fun(Key) ->
            ?H:add_fn(RefObj, Key, 0, fun(_, Args) ->
                Msg = sunbeam_js:new_object([
                    {<<"__sb_cast">>, Key},
                    {<<"args">>, sunbeam_js:new_array(Args)}
                ]),
                cast_target(Target, Msg)
            end)
        end,
        CastKeys
    ),
    RefObj.

make_typed_proxy(Target, CallKeys, CastKeys) ->
    {PidVal, NameVal} = case Target of
        P when is_pid(P) -> {P, null};
        B when is_binary(B) ->
            PVal = case whereis(binary_to_atom(B, utf8)) of
                Pid when is_pid(Pid) -> Pid;
                undefined -> null
            end,
            {PVal, B};
        {ts_obj, _} = TO ->
            case sunbeam_js:get_prop(TO, <<"pid">>) of
                Pid when is_pid(Pid) ->
                    {Pid, ?H:opt(TO, <<"name">>, null)};
                _ ->
                    Name = case ?H:opt(TO, <<"name">>, undefined) of
                        undefined -> ?H:opt(TO, <<"global">>, null);
                        N -> N
                    end,
                    {null, Name}
            end;
        _ ->
            {null, null}
    end,
    ProxyObj = sunbeam_js:new_object([
        {<<"pid">>, PidVal},
        {<<"name">>, NameVal}
    ]),
    ?H:add_fn(ProxyObj, <<"call">>, 1, fun(_, Args) ->
        call_target(Target, sunbeam_rt:arg_at(Args, 0), ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), 5000))
    end),
    ?H:add_fn(ProxyObj, <<"cast">>, 1, fun(_, Args) ->
        cast_target(Target, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(ProxyObj, <<"stop">>, 0, fun(_, Args) ->
        stop_target(Target, sunbeam_rt:arg_at(Args, 0), ?H:to_timeout(sunbeam_rt:arg_at(Args, 1), infinity))
    end),
    ?H:add_fn(ProxyObj, <<"alive">>, 0, fun(_, _) ->
        case ?H:resolve_pid(Target) of
            AlivePid when is_pid(AlivePid) -> is_pid_alive(AlivePid);
            _ -> false
        end
    end),
    attach_typed_methods(ProxyObj, Target, CallKeys, CastKeys).

maybe_inject_mod(Opts, undefined) ->
    Opts;
maybe_inject_mod(Opts, ModAtom) ->
    case sunbeam_js:is_object_like(Opts) of
        true ->
            case sunbeam_js:has_own_prop(Opts, <<"module">>) of
                true -> Opts;
                false ->
                    Copy = sunbeam_js:new_object(),
                    sunbeam_js:object_assign_spread(Copy, Opts),
                    sunbeam_js:set_prop(Copy, <<"module">>, atom_to_binary(ModAtom, utf8)),
                    Copy
            end;
        false ->
            sunbeam_js:new_object([{<<"module">>, atom_to_binary(ModAtom, utf8)}])
    end.

extract_mod_from_spec(Spec, CallsObj, CastsObj, CallKeys, CastKeys) ->
    SpecFns = [sunbeam_js:get_prop(Spec, K) || K <- [<<"init">>, <<"info">>, <<"continue">>, <<"codeChange">>, <<"terminate">>]],
    CallFns = [sunbeam_js:get_prop(CallsObj, K) || K <- CallKeys],
    CastFns = [sunbeam_js:get_prop(CastsObj, K) || K <- CastKeys],
    find_first_mod(SpecFns ++ CallFns ++ CastFns).

find_first_mod([]) ->
    undefined;
find_first_mod([{ts_fn, Ref} | Rest]) ->
    case extract_mod_from_fn_ref(Ref) of
        undefined -> find_first_mod(Rest);
        Mod -> Mod
    end;
find_first_mod([{ts_fast_fn, _, DirectFun, _, _} | Rest]) when is_function(DirectFun) ->
    case mod_if_sunbeam(erlang:fun_info(DirectFun, module)) of
        undefined -> find_first_mod(Rest);
        Mod -> Mod
    end;
find_first_mod([_ | Rest]) ->
    find_first_mod(Rest).
