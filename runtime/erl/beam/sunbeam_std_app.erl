%%%-------------------------------------------------------------------
%%% @doc First-class OTP `Application` launcher (`sunbeam/application`),
%%% wiring a root `Supervisor` with optional `Cluster` topologies and
%%% OTP application environment helpers.
%%%-------------------------------------------------------------------
-module(sunbeam_std_app).

-export([
    exports/0,
    module_exports/0
]).

-define(H, sunbeam_std_helpers).

module_exports() ->
    App = exports(),
    ?H:wrap_module_default([{<<"Application">>, App}], App).

exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"start">>, 1, fun(_, Args) ->
        js_app_start(sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"stop">>, 1, fun(_, Args) ->
        js_app_stop(sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"getEnv">>, 2, fun(_, Args) ->
        AppAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        KeyAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 1)),
        Default = sunbeam_rt:arg_at(Args, 2),
        case application:get_env(AppAtom, KeyAtom) of
            {ok, Val} -> ?H:from_wire(Val);
            undefined -> Default
        end
    end),
    ?H:add_fn(Obj, <<"putEnv">>, 3, fun(_, Args) ->
        AppAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        KeyAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 1)),
        Val = ?H:to_wire(sunbeam_rt:arg_at(Args, 2)),
        ok = application:set_env(AppAtom, KeyAtom, Val),
        undefined
    end),
    ?H:add_fn(Obj, <<"startedApplications">>, 0, fun(_, _) ->
        Apps = [
            sunbeam_js:new_object([
                {<<"name">>, atom_to_binary(App, utf8)},
                {<<"description">>, unicode:characters_to_binary(Desc)},
                {<<"version">>, unicode:characters_to_binary(Vsn)}
            ])
            || {App, Desc, Vsn} <- application:which_applications()
        ],
        sunbeam_js:new_array(Apps)
    end),
    ?H:add_fn(Obj, <<"loadedApplications">>, 0, fun(_, _) ->
        Apps = [
            sunbeam_js:new_object([
                {<<"name">>, atom_to_binary(App, utf8)},
                {<<"description">>, unicode:characters_to_binary(Desc)},
                {<<"version">>, unicode:characters_to_binary(Vsn)}
            ])
            || {App, Desc, Vsn} <- application:loaded_applications()
        ],
        sunbeam_js:new_array(Apps)
    end),
    Obj.

js_app_start(Opts) ->
    case sunbeam_js:is_object_like(Opts) of
        false ->
            ?H:throw_error(<<"TypeError">>, <<"Application.start requires an options object">>);
        true ->
            ok
    end,
    BaseChildren = case ?H:opt(Opts, <<"children">>, undefined) of
        {ts_arr, _} = Arr -> sunbeam_js:array_to_list(Arr);
        undefined -> [];
        null -> [];
        _ -> ?H:throw_error(<<"TypeError">>, <<"Application.start options.children must be an array">>)
    end,
    FinalChildren = case ?H:opt(Opts, <<"cluster">>, undefined) of
        undefined ->
            BaseChildren;
        null ->
            BaseChildren;
        false ->
            BaseChildren;
        ClusterOpt ->
            ClusterMod = sunbeam_std_cluster:exports(),
            ClusterSpecFn = sunbeam_js:get_prop(ClusterMod, <<"childSpec">>),
            ClusterOptsObj = normalize_cluster_opt(ClusterOpt),
            ClusterSpec = sunbeam_rt:call(ClusterSpecFn, ClusterMod, [ClusterOptsObj]),
            [ClusterSpec | BaseChildren]
    end,
    SupOptsPairs = [
        {<<"children">>, sunbeam_js:new_array(FinalChildren)},
        {<<"strategy">>, ?H:opt_bin(Opts, <<"strategy">>, <<"one_for_one">>)}
    ]
    ++ opt_pair(Opts, <<"name">>)
    ++ opt_pair(Opts, <<"maxRestarts">>)
    ++ opt_pair(Opts, <<"maxSeconds">>)
    ++ opt_pair(Opts, <<"unref">>),
    SupOpts = sunbeam_js:new_object(SupOptsPairs),
    SupMod = sunbeam_std_supervisor:supervisor_exports(),
    StartLinkFn = sunbeam_js:get_prop(SupMod, <<"startLink">>),
    SupRef = sunbeam_rt:call(StartLinkFn, SupMod, [SupOpts]),
    SupPid = sunbeam_js:get_prop(SupRef, <<"pid">>),
    NameVal = sunbeam_js:get_prop(SupRef, <<"name">>),
    AppRef = sunbeam_js:new_object([
        {<<"pid">>, SupPid},
        {<<"name">>, NameVal},
        {<<"supervisor">>, SupRef}
    ]),
    ?H:add_fn(AppRef, <<"stop">>, 0, fun(_, StopArgs) ->
        StopFn = sunbeam_js:get_prop(SupRef, <<"stop">>),
        sunbeam_rt:call(StopFn, SupRef, StopArgs)
    end),
    ?H:add_fn(AppRef, <<"alive">>, 0, fun(_, _) ->
        erlang:is_process_alive(SupPid)
    end),
    AppRef.

normalize_cluster_opt({ts_obj, _} = Obj) ->
    case sunbeam_js:has_own_prop(Obj, <<"topologies">>) of
        true ->
            Obj;
        false ->
            %% Allow passing `{ local: Cluster.Strategy.LocalEpmd() }` directly as `cluster:`!
            sunbeam_js:new_object([{<<"topologies">>, Obj}])
    end;
normalize_cluster_opt(Other) ->
    Other.

opt_pair(Opts, Key) ->
    case ?H:opt(Opts, Key, undefined) of
        undefined -> [];
        Val -> [{Key, Val}]
    end.

js_app_stop(Target, ReasonArg) ->
    case sunbeam_js:is_object_like(Target) of
        true ->
            case sunbeam_js:get_prop(Target, <<"stop">>) of
                StopFn when is_tuple(StopFn), (element(1, StopFn) =:= ts_fn orelse element(1, StopFn) =:= ts_fast_fn) ->
                    Args = case ReasonArg of
                        undefined -> [];
                        _ -> [ReasonArg]
                    end,
                    sunbeam_rt:call(StopFn, Target, Args);
                _ ->
                    undefined
            end;
        false ->
            NameAtom = ?H:to_atom(Target),
            case whereis(NameAtom) of
                Pid when is_pid(Pid) ->
                    sunbeam_std_gen_server:stop_target(Pid, ReasonArg, 5000);
                undefined ->
                    _ = application:stop(NameAtom),
                    undefined
            end
    end.
