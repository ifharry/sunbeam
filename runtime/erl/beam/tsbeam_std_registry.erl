%%%-------------------------------------------------------------------
%%% @doc Central registry for the first-class BEAM/OTP standard library
%%% (`"tsbeam"` and `"tsbeam/*"`), exporting `import_tsbeam/1`,
%%% `builtin_modules/0`, `is_builtin/1`, and the `Application` helper.
%%%-------------------------------------------------------------------
-module(tsbeam_std_registry).

-export([
    import_tsbeam/1,
    builtin_modules/0,
    is_builtin/1,
    application_exports/0
]).

-define(H, tsbeam_std_helpers).

%%====================================================================
%% Built-in Module List & Lookup
%%====================================================================

builtin_modules() ->
    [
        <<"tsbeam">>,
        <<"tsbeam/gen_server">>,
        <<"tsbeam/supervisor">>,
        <<"tsbeam/agent">>,
        <<"tsbeam/task">>,
        <<"tsbeam/ets">>,
        <<"tsbeam/registry">>,
        <<"tsbeam/process">>,
        <<"tsbeam/cluster">>,
        <<"tsbeam/hot_reload">>
    ].

is_builtin(SpecBin) when is_binary(SpecBin) ->
    lists:member(SpecBin, builtin_modules());
is_builtin(Other) ->
    is_builtin(?H:to_bin(Other)).

%%====================================================================
%% Module Loader (Memoized in `tsbeam_state`, reset with `tsbeam_rt:reset/0`)
%%====================================================================

import_tsbeam(SpecBin) when is_binary(SpecBin) ->
    ?H:ensure_tables(),
    CacheKey = {tsbeam_std_mod, SpecBin},
    case tsbeam_rt:get_state(CacheKey) of
        {ok, Cached} ->
            Cached;
        undefined ->
            ModObj = load_module(SpecBin),
            tsbeam_rt:put_state(CacheKey, ModObj),
            ModObj
    end;
import_tsbeam(Other) ->
    import_tsbeam(?H:to_bin(Other)).

load_module(<<"tsbeam">>) ->
    GenServer = tsbeam_std_gen_server:exports(),
    Supervisor = tsbeam_std_supervisor:supervisor_exports(),
    DynamicSupervisor = tsbeam_std_supervisor:dynamic_supervisor_exports(),
    Agent = tsbeam_std_agent_task:agent_exports(),
    Task = tsbeam_std_agent_task:task_exports(),
    ETS = tsbeam_std_ets_reg:ets_exports(),
    Registry = tsbeam_std_ets_reg:registry_exports(),
    Process = tsbeam_std_ets_reg:process_exports(),
    Cluster = tsbeam_std_cluster:exports(),
    HotReload = tsbeam_std_hot_reload:exports(),
    Application = application_exports(),
    Barrel = tsbeam_js:new_object([
        {<<"GenServer">>, GenServer},
        {<<"Supervisor">>, Supervisor},
        {<<"DynamicSupervisor">>, DynamicSupervisor},
        {<<"Agent">>, Agent},
        {<<"Task">>, Task},
        {<<"ETS">>, ETS},
        {<<"Registry">>, Registry},
        {<<"Process">>, Process},
        {<<"Cluster">>, Cluster},
        {<<"HotReload">>, HotReload},
        {<<"Application">>, Application}
    ]),
    tsbeam_js:define_property(Barrel, <<"default">>, #{
        value => Barrel,
        writable => true,
        enumerable => false,
        configurable => true
    }),
    Barrel;
load_module(<<"tsbeam/gen_server">>) ->
    tsbeam_std_gen_server:module_exports();
load_module(<<"tsbeam/supervisor">>) ->
    tsbeam_std_supervisor:module_exports();
load_module(<<"tsbeam/agent">>) ->
    tsbeam_std_agent_task:agent_module_exports();
load_module(<<"tsbeam/task">>) ->
    tsbeam_std_agent_task:task_module_exports();
load_module(<<"tsbeam/ets">>) ->
    tsbeam_std_ets_reg:ets_module_exports();
load_module(<<"tsbeam/registry">>) ->
    tsbeam_std_ets_reg:registry_module_exports();
load_module(<<"tsbeam/process">>) ->
    tsbeam_std_ets_reg:process_module_exports();
load_module(<<"tsbeam/cluster">>) ->
    tsbeam_std_cluster:module_exports();
load_module(<<"tsbeam/hot_reload">>) ->
    tsbeam_std_hot_reload:module_exports();
load_module(Unknown) ->
    ?H:throw_error(<<"Error">>, <<"Unknown tsbeam built-in module: '", Unknown/binary, "'">>).

%%====================================================================
%% Ergonomic `Application` Helper
%%====================================================================

application_exports() ->
    Obj = tsbeam_js:new_object(),
    ?H:add_fn(Obj, <<"start">>, 1, fun(_, Args) ->
        Opts = tsbeam_rt:arg_at(Args, 0),
        SupMod = tsbeam_std_supervisor:supervisor_exports(),
        StartLinkFn = tsbeam_js:get_prop(SupMod, <<"startLink">>),
        SupRef = tsbeam_rt:call(StartLinkFn, SupMod, [Opts]),
        SupPid = tsbeam_js:get_prop(SupRef, <<"pid">>),
        AppRef = tsbeam_js:new_object([
            {<<"pid">>, SupPid},
            {<<"supervisor">>, SupRef}
        ]),
        ?H:add_fn(AppRef, <<"stop">>, 0, fun(_, StopArgs) ->
            StopFn = tsbeam_js:get_prop(SupRef, <<"stop">>),
            tsbeam_rt:call(StopFn, SupRef, StopArgs)
        end),
        AppRef
    end),
    ?H:add_fn(Obj, <<"stop">>, 1, fun(_, Args) ->
        Target = tsbeam_rt:arg_at(Args, 0),
        case tsbeam_js:is_object_like(Target) of
            true ->
                case tsbeam_js:get_prop(Target, <<"stop">>) of
                    {ts_fn, _} = StopFn -> tsbeam_rt:call(StopFn, Target, []);
                    _ -> undefined
                end;
            false ->
                AppAtom = ?H:to_atom(Target),
                _ = application:stop(AppAtom),
                undefined
        end
    end),
    ?H:add_fn(Obj, <<"getEnv">>, 2, fun(_, Args) ->
        AppAtom = ?H:to_atom(tsbeam_rt:arg_at(Args, 0)),
        KeyAtom = ?H:to_atom(tsbeam_rt:arg_at(Args, 1)),
        Default = tsbeam_rt:arg_at(Args, 2),
        case application:get_env(AppAtom, KeyAtom) of
            {ok, Val} -> ?H:from_wire(Val);
            undefined -> Default
        end
    end),
    ?H:add_fn(Obj, <<"putEnv">>, 3, fun(_, Args) ->
        AppAtom = ?H:to_atom(tsbeam_rt:arg_at(Args, 0)),
        KeyAtom = ?H:to_atom(tsbeam_rt:arg_at(Args, 1)),
        Val = ?H:to_wire(tsbeam_rt:arg_at(Args, 2)),
        ok = application:set_env(AppAtom, KeyAtom, Val),
        undefined
    end),
    ?H:add_fn(Obj, <<"startedApplications">>, 0, fun(_, _) ->
        Apps = [
            tsbeam_js:new_object([
                {<<"name">>, atom_to_binary(App, utf8)},
                {<<"description">>, unicode:characters_to_binary(Desc)},
                {<<"version">>, unicode:characters_to_binary(Vsn)}
            ])
            || {App, Desc, Vsn} <- application:which_applications()
        ],
        tsbeam_js:new_array(Apps)
    end),
    ?H:add_fn(Obj, <<"loadedApplications">>, 0, fun(_, _) ->
        Apps = [
            tsbeam_js:new_object([
                {<<"name">>, atom_to_binary(App, utf8)},
                {<<"description">>, unicode:characters_to_binary(Desc)},
                {<<"version">>, unicode:characters_to_binary(Vsn)}
            ])
            || {App, Desc, Vsn} <- application:loaded_applications()
        ],
        tsbeam_js:new_array(Apps)
    end),
    Obj.
