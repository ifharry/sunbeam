%%%-------------------------------------------------------------------
%%% @doc Central registry for the first-class BEAM/OTP standard library
%%% (`"sunbeam"` / `"sunbeam/*"` AND backwards-compatible `"sunbeam"` /
%%% `"sunbeam/*"` aliases), exporting `import_sunbeam/1`, `builtin_modules/0`,
%%% and `is_builtin/1`.
%%%-------------------------------------------------------------------
-module(sunbeam_std_registry).

-export([
    import_sunbeam/1,
    builtin_modules/0,
    is_builtin/1,
    normalize_spec/1,
    application_exports/0
]).

-define(H, sunbeam_std_helpers).

%%====================================================================
%% Built-in Module List & Lookup (All 13 sunbeam + 13 sunbeam aliases)
%%====================================================================

canonical_modules() ->
    [
        <<"sunbeam">>,
        <<"sunbeam/gen_server">>,
        <<"sunbeam/supervisor">>,
        <<"sunbeam/agent">>,
        <<"sunbeam/task">>,
        <<"sunbeam/ets">>,
        <<"sunbeam/registry">>,
        <<"sunbeam/process">>,
        <<"sunbeam/cluster">>,
        <<"sunbeam/hot_reload">>,
        <<"sunbeam/pubsub">>,
        <<"sunbeam/cache">>,
        <<"sunbeam/application">>
    ].

builtin_modules() ->
    Canon = canonical_modules(),
    Aliases = [alias_to_sunbeam(M) || M <- Canon],
    Canon ++ Aliases.

alias_to_sunbeam(<<"sunbeam">>) -> <<"sunbeam">>;
alias_to_sunbeam(<<"sunbeam/", Rest/binary>>) -> <<"sunbeam/", Rest/binary>>.

normalize_spec(<<"sunbeam">>) -> <<"sunbeam">>;
normalize_spec(<<"sunbeam/", Rest/binary>>) -> <<"sunbeam/", Rest/binary>>;
normalize_spec(SpecBin) when is_binary(SpecBin) -> SpecBin;
normalize_spec(Other) -> normalize_spec(?H:to_bin(Other)).

is_builtin(Spec) ->
    lists:member(normalize_spec(Spec), canonical_modules()).

%%====================================================================
%% Module Loader (Memoized in `sunbeam_state`, reset with `sunbeam_rt:reset/0`)
%%====================================================================

import_sunbeam(SpecBin) when is_binary(SpecBin) ->
    ?H:ensure_tables(),
    Norm = normalize_spec(SpecBin),
    CacheKey = {sunbeam_std_mod, Norm},
    case sunbeam_rt:get_state(CacheKey) of
        {ok, Cached} ->
            Cached;
        undefined ->
            ModObj = load_module(Norm),
            sunbeam_rt:put_state(CacheKey, ModObj),
            ModObj
    end;
import_sunbeam(Other) ->
    import_sunbeam(?H:to_bin(Other)).

load_module(<<"sunbeam">>) ->
    GenServer = sunbeam_std_gen_server:exports(),
    DefineServer = sunbeam_std_gen_server:define_server_fn(),
    Supervisor = sunbeam_std_supervisor:supervisor_exports(),
    DynamicSupervisor = sunbeam_std_supervisor:dynamic_supervisor_exports(),
    Agent = sunbeam_std_agent_task:agent_exports(),
    Task = sunbeam_std_agent_task:task_exports(),
    ETS = sunbeam_std_ets_reg:ets_exports(),
    Registry = sunbeam_std_ets_reg:registry_exports(),
    Process = sunbeam_std_ets_reg:process_exports(),
    Cluster = sunbeam_std_cluster:exports(),
    HotReload = sunbeam_std_hot_reload:exports(),
    PubSub = sunbeam_std_pubsub:exports(),
    Cache = sunbeam_std_cache:exports(),
    Application = sunbeam_std_app:exports(),
    Barrel = sunbeam_js:new_object([
        {<<"GenServer">>, GenServer},
        {<<"defineServer">>, DefineServer},
        {<<"Supervisor">>, Supervisor},
        {<<"DynamicSupervisor">>, DynamicSupervisor},
        {<<"Agent">>, Agent},
        {<<"Task">>, Task},
        {<<"ETS">>, ETS},
        {<<"Registry">>, Registry},
        {<<"Process">>, Process},
        {<<"Cluster">>, Cluster},
        {<<"HotReload">>, HotReload},
        {<<"PubSub">>, PubSub},
        {<<"Cache">>, Cache},
        {<<"Application">>, Application}
    ]),
    sunbeam_js:define_property(Barrel, <<"default">>, #{
        value => Barrel,
        writable => true,
        enumerable => false,
        configurable => true
    }),
    Barrel;
load_module(<<"sunbeam/gen_server">>) ->
    sunbeam_std_gen_server:module_exports();
load_module(<<"sunbeam/supervisor">>) ->
    sunbeam_std_supervisor:module_exports();
load_module(<<"sunbeam/agent">>) ->
    sunbeam_std_agent_task:agent_module_exports();
load_module(<<"sunbeam/task">>) ->
    sunbeam_std_agent_task:task_module_exports();
load_module(<<"sunbeam/ets">>) ->
    sunbeam_std_ets_reg:ets_module_exports();
load_module(<<"sunbeam/registry">>) ->
    sunbeam_std_ets_reg:registry_module_exports();
load_module(<<"sunbeam/process">>) ->
    sunbeam_std_ets_reg:process_module_exports();
load_module(<<"sunbeam/cluster">>) ->
    sunbeam_std_cluster:module_exports();
load_module(<<"sunbeam/hot_reload">>) ->
    sunbeam_std_hot_reload:module_exports();
load_module(<<"sunbeam/pubsub">>) ->
    sunbeam_std_pubsub:module_exports();
load_module(<<"sunbeam/cache">>) ->
    sunbeam_std_cache:module_exports();
load_module(<<"sunbeam/application">>) ->
    sunbeam_std_app:module_exports();
load_module(Unknown) ->
    ?H:throw_error(<<"Error">>, <<"Unknown sunbeam built-in module: '", Unknown/binary, "'">>).

application_exports() ->
    sunbeam_std_app:exports().
