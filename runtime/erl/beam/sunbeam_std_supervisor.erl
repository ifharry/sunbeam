%%%-------------------------------------------------------------------
%%% @doc First-class TypeScript OTP Supervisor & DynamicSupervisor
%%% (`sunbeam/supervisor`), backed by genuine OTP `-behaviour(supervisor)`.
%%%-------------------------------------------------------------------
-module(sunbeam_std_supervisor).
-behaviour(supervisor).

%% Module exports
-export([
    supervisor_exports/0,
    dynamic_supervisor_exports/0,
    module_exports/0,
    start_link_child/1,
    start_dynamic_child/1,
    start_js_child/1,
    to_otp_child_spec/2
]).

%% supervisor callback
-export([
    init/1
]).

-define(H, sunbeam_std_helpers).

%%====================================================================
%% JS Module Construction
%%====================================================================

module_exports() ->
    Sup = supervisor_exports(),
    DynSup = dynamic_supervisor_exports(),
    ?H:wrap_module_default([
        {<<"Supervisor">>, Sup},
        {<<"DynamicSupervisor">>, DynSup}
    ], Sup).

supervisor_exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"startLink">>, 1, fun(_, Args) ->
        js_start_supervisor(start_link, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"start">>, 1, fun(_, Args) ->
        js_start_supervisor(start, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"childSpec">>, 1, fun(_, Args) ->
        js_supervisor_child_spec(static, sunbeam_rt:arg_at(Args, 0))
    end),
    Obj.

dynamic_supervisor_exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"startLink">>, 0, fun(_, Args) ->
        js_start_dynamic_supervisor(start_link, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"start">>, 0, fun(_, Args) ->
        js_start_dynamic_supervisor(start, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"childSpec">>, 0, fun(_, Args) ->
        js_supervisor_child_spec(dynamic, sunbeam_rt:arg_at(Args, 0))
    end),
    Obj.

%%====================================================================
%% Supervisor Start & Reference
%%====================================================================

js_start_supervisor(Mode, Opts) ->
    {RegSpec, NameBin, SupFlags, ChildSpecs, RestartMap} = parse_supervisor_opts(Opts),
    Res = do_sup_start(Mode, RegSpec, {static, SupFlags, ChildSpecs}),
    case Res of
        {ok, Pid} ->
            store_child_restarts(Pid, RestartMap),
            case ?H:opt_bool(Opts, <<"unref">>, false) of
                true -> ?H:unref_process(Pid);
                false -> ?H:track_process(Pid)
            end,
            make_supervisor_ref(Pid, NameBin);
        ignore ->
            null;
        {error, {already_started, ExistingPid}} ->
            case get(sunbeam_reloading_module) of
                undefined ->
                    ?H:throw_error(<<"Error">>,
                        <<"Supervisor start failed: ", (?H:format_reason({already_started, ExistingPid}))/binary>>);
                _ ->
                    make_supervisor_ref(ExistingPid, NameBin)
            end;
        {error, Reason} ->
            ?H:throw_error(<<"Error">>,
                <<"Supervisor start failed: ", (?H:format_reason(Reason))/binary>>)
    end.

js_start_dynamic_supervisor(Mode, Opts) ->
    NameBin = ?H:opt_bin(Opts, <<"name">>, undefined),
    RegSpec = case NameBin of
        undefined -> unnamed;
        _ -> {local, ?H:to_atom(NameBin)}
    end,
    Intensity = ?H:opt_int(Opts, <<"maxRestarts">>, 3),
    Period = ?H:opt_int(Opts, <<"maxSeconds">>, 5),
    MaxChildren = case ?H:opt(Opts, <<"maxChildren">>, undefined) of
        undefined -> infinity;
        null -> infinity;
        <<"infinity">> -> infinity;
        N when is_integer(N), N >= 0 -> N;
        F when is_float(F), F >= 0 -> trunc(F);
        _ -> infinity
    end,
    SupFlags = #{
        strategy => one_for_one,
        intensity => max(0, Intensity),
        period => max(1, Period)
    },
    Res = do_sup_start(Mode, RegSpec, {dynamic, SupFlags}),
    case Res of
        {ok, Pid} ->
            ?H:put_meta({dyn_sup_max, Pid}, MaxChildren),
            case ?H:opt_bool(Opts, <<"unref">>, false) of
                true -> ?H:unref_process(Pid);
                false -> ?H:track_process(Pid)
            end,
            make_dynamic_supervisor_ref(Pid, case NameBin of undefined -> null; _ -> NameBin end);
        ignore ->
            null;
        {error, {already_started, ExistingPid}} ->
            case get(sunbeam_reloading_module) of
                undefined ->
                    ?H:throw_error(<<"Error">>,
                        <<"DynamicSupervisor start failed: ", (?H:format_reason({already_started, ExistingPid}))/binary>>);
                _ ->
                    make_dynamic_supervisor_ref(ExistingPid, case NameBin of undefined -> null; _ -> NameBin end)
            end;
        {error, Reason} ->
            ?H:throw_error(<<"Error">>,
                <<"DynamicSupervisor start failed: ", (?H:format_reason(Reason))/binary>>)
    end.

do_sup_start(start_link, unnamed, InitArg) ->
    sunbeam_rt:escape_req_arena(),
    supervisor:start_link(?MODULE, InitArg);
do_sup_start(start_link, RegSpec, InitArg) ->
    sunbeam_rt:escape_req_arena(),
    supervisor:start_link(RegSpec, ?MODULE, InitArg);
do_sup_start(start, RegSpec, InitArg) ->
    sunbeam_rt:escape_req_arena(),
    Self = self(),
    Tag = make_ref(),
    spawn(fun() ->
        Res = case RegSpec of
            unnamed -> supervisor:start_link(?MODULE, InitArg);
            _ -> supervisor:start_link(RegSpec, ?MODULE, InitArg)
        end,
        case Res of
            {ok, SupPid} -> unlink(SupPid);
            _ -> ok
        end,
        Self ! {sup_start_res, Tag, Res}
    end),
    receive
        {sup_start_res, Tag, Res} -> Res
    after 15000 ->
        {error, timeout}
    end.

parse_supervisor_opts(Opts) ->
    case sunbeam_js:is_object_like(Opts) of
        false ->
            ?H:throw_error(<<"TypeError">>, <<"Supervisor options must be an object">>);
        true ->
            ok
    end,
    NameBin = ?H:opt_bin(Opts, <<"name">>, undefined),
    RegSpec = case NameBin of
        undefined -> unnamed;
        _ -> {local, ?H:to_atom(NameBin)}
    end,
    Strategy = parse_strategy(?H:opt_bin(Opts, <<"strategy">>, <<"one_for_one">>)),
    Intensity = ?H:opt_int(Opts, <<"maxRestarts">>, 3),
    Period = ?H:opt_int(Opts, <<"maxSeconds">>, 5),
    SupFlags = #{
        strategy => Strategy,
        intensity => max(0, Intensity),
        period => max(1, Period)
    },
    RawChildren = case ?H:opt(Opts, <<"children">>, undefined) of
        {ts_arr, _} = Arr -> sunbeam_js:array_to_list(Arr);
        undefined -> [];
        null -> [];
        _ -> ?H:throw_error(<<"TypeError">>, <<"Supervisor options.children must be an array">>)
    end,
    {ChildSpecs, RestartPairs} = lists:unzip([
        begin
            {Spec, RestartBin} = to_otp_child_spec(ChildObj, false),
            {Spec, {maps:get(id, Spec), RestartBin}}
        end
        || ChildObj <- RawChildren
    ]),
    NameVal = case NameBin of undefined -> null; _ -> NameBin end,
    {RegSpec, NameVal, SupFlags, ChildSpecs, maps:from_list(RestartPairs)}.

parse_strategy(<<"one_for_one">>) -> one_for_one;
parse_strategy(<<"one_for_all">>) -> one_for_all;
parse_strategy(<<"rest_for_one">>) -> rest_for_one;
parse_strategy(Other) ->
    ?H:throw_error(<<"TypeError">>, <<"Unknown Supervisor strategy: ", Other/binary>>).

%%====================================================================
%% OTP supervisor Callback
%%====================================================================

init({static, SupFlags, ChildSpecs}) ->
    {ok, {SupFlags, ChildSpecs}};
init({dynamic, SupFlags}) ->
    {ok, {SupFlags, []}}.

%%====================================================================
%% Nested Supervisor Child Specs & MFA Starters
%%====================================================================

js_supervisor_child_spec(Kind, Opts) ->
    SpecKey = erlang:unique_integer([positive]),
    ?H:put_meta({sup_child_spec, SpecKey}, {Kind, Opts}),
    DefaultId = case ?H:opt_bin(Opts, <<"id">>, undefined) of
        undefined ->
            case ?H:opt_bin(Opts, <<"name">>, undefined) of
                undefined ->
                    Prefix = case Kind of
                        static -> <<"supervisor_">>;
                        dynamic -> <<"dynamic_supervisor_">>
                    end,
                    <<Prefix/binary, (integer_to_binary(SpecKey))/binary>>;
                N -> N
            end;
        I -> I
    end,
    Restart = ?H:opt_bin(Opts, <<"restart">>, <<"permanent">>),
    StartModFun = case Kind of
        static -> {?MODULE, start_link_child, [SpecKey]};
        dynamic -> {?MODULE, start_dynamic_child, [SpecKey]}
    end,
    StartFn = ?H:make_fn(fun(_, _) ->
        case Kind of
            static -> js_start_supervisor(start_link, Opts);
            dynamic -> js_start_dynamic_supervisor(start_link, Opts)
        end
    end, <<"start">>, 0),
    SpecObj = sunbeam_js:new_object([
        {<<"id">>, DefaultId},
        {<<"start">>, StartFn},
        {<<"restart">>, Restart},
        {<<"shutdown">>, <<"infinity">>},
        {<<"type">>, <<"supervisor">>}
    ]),
    sunbeam_js:define_property(SpecObj, <<"__sunbeam_mfa_id">>, #{
        value => SpecKey, writable => false, enumerable => false, configurable => true
    }),
    ?H:put_meta({child_mfa, SpecKey}, StartModFun),
    SpecObj.

start_link_child(SpecKey) ->
    case ?H:get_meta({sup_child_spec, SpecKey}) of
        {static, Opts} ->
            {RegSpec, _NameBin, SupFlags, ChildSpecs, RestartMap} = parse_supervisor_opts(Opts),
            case do_sup_start(start_link, RegSpec, {static, SupFlags, ChildSpecs}) of
                {ok, Pid} = Ok ->
                    store_child_restarts(Pid, RestartMap),
                    ?H:track_process(Pid),
                    Ok;
                Other ->
                    Other
            end;
        _ ->
            {error, {missing_sup_spec, SpecKey}}
    end.

start_dynamic_child(SpecKey) ->
    case ?H:get_meta({sup_child_spec, SpecKey}) of
        {dynamic, Opts} ->
            NameBin = ?H:opt_bin(Opts, <<"name">>, undefined),
            RegSpec = case NameBin of
                undefined -> unnamed;
                _ -> {local, ?H:to_atom(NameBin)}
            end,
            Intensity = ?H:opt_int(Opts, <<"maxRestarts">>, 3),
            Period = ?H:opt_int(Opts, <<"maxSeconds">>, 5),
            SupFlags = #{
                strategy => one_for_one,
                intensity => max(0, Intensity),
                period => max(1, Period)
            },
            case do_sup_start(start_link, RegSpec, {dynamic, SupFlags}) of
                {ok, Pid} = Ok ->
                    ?H:track_process(Pid),
                    Ok;
                Other ->
                    Other
            end;
        _ ->
            {error, {missing_sup_spec, SpecKey}}
    end.

start_js_child(FnKey) ->
    case ?H:get_meta({js_child_start, FnKey}) of
        StartFn when is_tuple(StartFn), (element(1, StartFn) =:= ts_fn orelse element(1, StartFn) =:= ts_fast_fn) ->
            try
                Res = sunbeam_rt:call(StartFn, undefined, []),
                case ?H:extract_pid(Res) of
                    {ok, Pid} ->
                        {ok, Pid};
                    error ->
                        case Res of
                            null -> ignore;
                            undefined -> ignore;
                            _ -> {error, {invalid_child_start_return, Res}}
                        end
                end
            catch
                throw:{ts_throw, ErrVal} ->
                    {error, {js_error, ErrVal}}
            end;
        _ ->
            {error, {missing_js_child_start, FnKey}}
    end.

%%====================================================================
%% Convert JS ChildSpec Object -> OTP supervisor:child_spec() Map
%%====================================================================

to_otp_child_spec(ChildObj, EnsureUniqueId) ->
    case sunbeam_js:is_object_like(ChildObj) of
        false ->
            ?H:throw_error(<<"TypeError">>, <<"Supervisor childSpec must be an object">>);
        true ->
            ok
    end,
    BaseId = case ?H:opt_bin(ChildObj, <<"id">>, undefined) of
        undefined ->
            <<"child_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>;
        IdB ->
            IdB
    end,
    Id = case EnsureUniqueId of
        true ->
            <<BaseId/binary, "#", (integer_to_binary(erlang:unique_integer([positive])))/binary>>;
        false ->
            BaseId
    end,
    StartMFA = case sunbeam_js:get_prop(ChildObj, <<"__sunbeam_mfa_id">>) of
        MfaId when is_integer(MfaId) ->
            case ?H:get_meta({child_mfa, MfaId}) of
                {M, F, A} -> {M, F, A};
                undefined -> wrap_js_start_fn(ChildObj)
            end;
        _ ->
            wrap_js_start_fn(ChildObj)
    end,
    RestartBin = ?H:opt_bin(ChildObj, <<"restart">>, <<"permanent">>),
    Restart = case RestartBin of
        <<"permanent">> -> permanent;
        <<"transient">> -> transient;
        <<"temporary">> -> temporary;
        OtherR -> ?H:throw_error(<<"TypeError">>, <<"Invalid child restart strategy: ", OtherR/binary>>)
    end,
    TypeBin = ?H:opt_bin(ChildObj, <<"type">>, <<"worker">>),
    Type = case TypeBin of
        <<"worker">> -> worker;
        <<"supervisor">> -> supervisor;
        OtherT -> ?H:throw_error(<<"TypeError">>, <<"Invalid child type: ", OtherT/binary>>)
    end,
    DefaultShutdown = case Type of
        supervisor -> infinity;
        worker -> 5000
    end,
    Shutdown = case ?H:opt(ChildObj, <<"shutdown">>, undefined) of
        undefined -> DefaultShutdown;
        null -> DefaultShutdown;
        <<"brutal_kill">> -> brutal_kill;
        <<"infinity">> -> infinity;
        N when is_integer(N), N >= 0 -> N;
        FloatMs when is_float(FloatMs), FloatMs >= 0 -> trunc(FloatMs);
        _ -> DefaultShutdown
    end,
    {StartMod, _, _} = StartMFA,
    Spec = #{
        id => Id,
        start => StartMFA,
        restart => Restart,
        shutdown => Shutdown,
        type => Type,
        modules => [StartMod]
    },
    {Spec, RestartBin}.

wrap_js_start_fn(ChildObj) ->
    case sunbeam_js:get_prop(ChildObj, <<"start">>) of
        StartFn when is_tuple(StartFn), (element(1, StartFn) =:= ts_fn orelse element(1, StartFn) =:= ts_fast_fn) ->
            FnKey = erlang:unique_integer([positive]),
            ?H:put_meta({js_child_start, FnKey}, StartFn),
            {?MODULE, start_js_child, [FnKey]};
        _ ->
            ?H:throw_error(<<"TypeError">>, <<"ChildSpec must define a 'start' function">>)
    end.

%%====================================================================
%% SupervisorRef & DynamicSupervisorRef JS Objects
%%====================================================================

make_supervisor_ref(SupPid, NameVal) ->
    Obj = sunbeam_js:new_object([
        {<<"pid">>, SupPid},
        {<<"name">>, NameVal}
    ]),
    ?H:add_fn(Obj, <<"whichChildren">>, 0, fun(_, _) ->
        js_which_children(SupPid)
    end),
    ?H:add_fn(Obj, <<"countChildren">>, 0, fun(_, _) ->
        js_count_children(SupPid)
    end),
    ?H:add_fn(Obj, <<"startChild">>, 1, fun(_, Args) ->
        ChildObj = sunbeam_rt:arg_at(Args, 0),
        {Spec, RestartBin} = to_otp_child_spec(ChildObj, false),
        case supervisor:start_child(SupPid, Spec) of
            {ok, Pid} ->
                store_child_restart(SupPid, maps:get(id, Spec), RestartBin),
                Pid;
            {ok, Pid, _Info} ->
                store_child_restart(SupPid, maps:get(id, Spec), RestartBin),
                Pid;
            {error, Reason} ->
                ?H:throw_error(<<"Error">>,
                    <<"Supervisor.startChild failed: ", (?H:format_reason(Reason))/binary>>)
        end
    end),
    ?H:add_fn(Obj, <<"terminateChild">>, 1, fun(_, Args) ->
        Id = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        case supervisor:terminate_child(SupPid, Id) of
            ok -> undefined;
            {error, Reason} ->
                ?H:throw_error(<<"Error">>,
                    <<"Supervisor.terminateChild failed: ", (?H:format_reason(Reason))/binary>>)
        end
    end),
    ?H:add_fn(Obj, <<"restartChild">>, 1, fun(_, Args) ->
        Id = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        case supervisor:restart_child(SupPid, Id) of
            {ok, Pid} -> Pid;
            {ok, Pid, _Info} -> Pid;
            {error, Reason} ->
                ?H:throw_error(<<"Error">>,
                    <<"Supervisor.restartChild failed: ", (?H:format_reason(Reason))/binary>>)
        end
    end),
    ?H:add_fn(Obj, <<"deleteChild">>, 1, fun(_, Args) ->
        Id = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        case supervisor:delete_child(SupPid, Id) of
            ok -> undefined;
            {error, Reason} ->
                ?H:throw_error(<<"Error">>,
                    <<"Supervisor.deleteChild failed: ", (?H:format_reason(Reason))/binary>>)
        end
    end),
    ?H:add_fn(Obj, <<"stop">>, 0, fun(_, Args) ->
        stop_supervisor(SupPid, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"alive">>, 0, fun(_, _) ->
        erlang:is_process_alive(SupPid)
    end),
    ?H:add_fn(Obj, <<"ref">>, 0, fun(_, _) ->
        ?H:ref_process(SupPid),
        Obj
    end),
    ?H:add_fn(Obj, <<"unref">>, 0, fun(_, _) ->
        ?H:unref_process(SupPid),
        Obj
    end),
    Obj.

make_dynamic_supervisor_ref(SupPid, NameVal) ->
    Obj = sunbeam_js:new_object([
        {<<"pid">>, SupPid},
        {<<"name">>, NameVal}
    ]),
    ?H:add_fn(Obj, <<"startChild">>, 1, fun(_, Args) ->
        ChildObj = sunbeam_rt:arg_at(Args, 0),
        check_max_children(SupPid),
        {Spec, RestartBin} = to_otp_child_spec(ChildObj, true),
        case supervisor:start_child(SupPid, Spec) of
            {ok, Pid} ->
                store_child_restart(SupPid, maps:get(id, Spec), RestartBin),
                Pid;
            {ok, Pid, _Info} ->
                store_child_restart(SupPid, maps:get(id, Spec), RestartBin),
                Pid;
            {error, Reason} ->
                ?H:throw_error(<<"Error">>,
                    <<"DynamicSupervisor.startChild failed: ", (?H:format_reason(Reason))/binary>>)
        end
    end),
    ?H:add_fn(Obj, <<"terminateChild">>, 1, fun(_, Args) ->
        Target = sunbeam_rt:arg_at(Args, 0),
        terminate_dynamic_child(SupPid, Target)
    end),
    ?H:add_fn(Obj, <<"whichChildren">>, 0, fun(_, _) ->
        js_which_children(SupPid)
    end),
    ?H:add_fn(Obj, <<"countChildren">>, 0, fun(_, _) ->
        js_count_children(SupPid)
    end),
    ?H:add_fn(Obj, <<"stop">>, 0, fun(_, Args) ->
        stop_supervisor(SupPid, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"alive">>, 0, fun(_, _) ->
        erlang:is_process_alive(SupPid)
    end),
    ?H:add_fn(Obj, <<"ref">>, 0, fun(_, _) ->
        ?H:ref_process(SupPid),
        Obj
    end),
    ?H:add_fn(Obj, <<"unref">>, 0, fun(_, _) ->
        ?H:unref_process(SupPid),
        Obj
    end),
    Obj.

check_max_children(SupPid) ->
    case ?H:get_meta({dyn_sup_max, SupPid}, infinity) of
        infinity ->
            ok;
        Max when is_integer(Max) ->
            Counts = maps:from_list(supervisor:count_children(SupPid)),
            Active = maps:get(active, Counts, 0),
            case Active >= Max of
                true ->
                    ?H:throw_error(<<"Error">>, <<"DynamicSupervisor maxChildren limit reached">>);
                false ->
                    ok
            end
    end.

terminate_dynamic_child(SupPid, Target) ->
    Children = supervisor:which_children(SupPid),
    TargetId = case ?H:extract_pid(Target) of
        {ok, Pid} ->
            find_child_id_by_pid(Children, Pid);
        error ->
            TargetBin = ?H:to_bin(Target),
            case lists:keyfind(TargetBin, 1, Children) of
                {TargetBin, _, _, _} -> TargetBin;
                false -> undefined
            end
    end,
    case TargetId of
        undefined ->
            ?H:throw_error(<<"Error">>, <<"DynamicSupervisor.terminateChild: child not found">>);
        Id ->
            _ = supervisor:terminate_child(SupPid, Id),
            _ = supervisor:delete_child(SupPid, Id),
            undefined
    end.

find_child_id_by_pid([], _Pid) -> undefined;
find_child_id_by_pid([{Id, Pid, _, _} | _], Pid) -> Id;
find_child_id_by_pid([_ | Rest], Pid) -> find_child_id_by_pid(Rest, Pid).

js_which_children(SupPid) ->
    Children = supervisor:which_children(SupPid),
    Items = [
        begin
            IdBin = ?H:to_bin(Id),
            PidVal = case Child of
                P when is_pid(P) -> P;
                _ -> null
            end,
            TypeBin = case Type of
                supervisor -> <<"supervisor">>;
                _ -> <<"worker">>
            end,
            RestartBin = ?H:get_meta({sup_child_restart, SupPid, Id}, <<"permanent">>),
            sunbeam_js:new_object([
                {<<"id">>, IdBin},
                {<<"pid">>, PidVal},
                {<<"type">>, TypeBin},
                {<<"restart">>, RestartBin}
            ])
        end
        || {Id, Child, Type, _Mods} <- Children
    ],
    sunbeam_js:new_array(Items).

js_count_children(SupPid) ->
    Counts = maps:from_list(supervisor:count_children(SupPid)),
    sunbeam_js:new_object([
        {<<"specs">>, maps:get(specs, Counts, 0)},
        {<<"active">>, maps:get(active, Counts, 0)},
        {<<"supervisors">>, maps:get(supervisors, Counts, 0)},
        {<<"workers">>, maps:get(workers, Counts, 0)}
    ]).

stop_supervisor(SupPid, ReasonArg) ->
    Reason = ?H:normalize_reason(ReasonArg),
    try
        ok = gen_server:stop(SupPid, Reason, 5000),
        ?H:untrack_process(SupPid),
        undefined
    catch
        exit:noproc ->
            ?H:untrack_process(SupPid),
            undefined;
        exit:{noproc, _} ->
            ?H:untrack_process(SupPid),
            undefined;
        exit:normal ->
            ?H:untrack_process(SupPid),
            undefined;
        exit:Other ->
            ?H:throw_error(<<"Error">>,
                <<"Supervisor.stop failed: ", (?H:format_reason(Other))/binary>>)
    end.

store_child_restarts(SupPid, RestartMap) ->
    maps:foreach(
        fun(Id, RestartBin) -> store_child_restart(SupPid, Id, RestartBin) end,
        RestartMap
    ).

store_child_restart(SupPid, Id, RestartBin) ->
    ?H:put_meta({sup_child_restart, SupPid, Id}, RestartBin).
