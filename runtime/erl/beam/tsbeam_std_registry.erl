%%%-------------------------------------------------------------------
%%% @doc Central registry for the first-class BEAM/OTP standard library
%%% (`"sunbeam"` / `"sunbeam/*"` AND backwards-compatible `"tsbeam"` /
%%% `"tsbeam/*"` aliases), exporting `import_tsbeam/1`, `builtin_modules/0`,
%%% and `is_builtin/1`.
%%%-------------------------------------------------------------------
-module(tsbeam_std_registry).

-export([
    import_tsbeam/1,
    builtin_modules/0,
    is_builtin/1,
    normalize_spec/1,
    application_exports/0
]).

-define(H, tsbeam_std_helpers).

%%====================================================================
%% Built-in Module List & Lookup (All 13 sunbeam + 13 tsbeam aliases)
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
    Aliases = [alias_to_tsbeam(M) || M <- Canon],
    Canon ++ Aliases.

alias_to_tsbeam(<<"sunbeam">>) -> <<"tsbeam">>;
alias_to_tsbeam(<<"sunbeam/", Rest/binary>>) -> <<"tsbeam/", Rest/binary>>.

normalize_spec(<<"tsbeam">>) -> <<"sunbeam">>;
normalize_spec(<<"tsbeam/", Rest/binary>>) -> <<"sunbeam/", Rest/binary>>;
normalize_spec(SpecBin) when is_binary(SpecBin) -> SpecBin;
normalize_spec(Other) -> normalize_spec(?H:to_bin(Other)).

is_builtin(Spec) ->
    lists:member(normalize_spec(Spec), canonical_modules()).

%%====================================================================
%% Module Loader (Memoized in `tsbeam_state`, reset with `tsbeam_rt:reset/0`)
%%====================================================================

import_tsbeam(SpecBin) when is_binary(SpecBin) ->
    ?H:ensure_tables(),
    Norm = normalize_spec(SpecBin),
    CacheKey = {tsbeam_std_mod, Norm},
    case tsbeam_rt:get_state(CacheKey) of
        {ok, Cached} ->
            Cached;
        undefined ->
            ModObj = load_module(Norm),
            tsbeam_rt:put_state(CacheKey, ModObj),
            ModObj
    end;
import_tsbeam(Other) ->
    import_tsbeam(?H:to_bin(Other)).

load_module(<<"sunbeam">>) ->
    GenServer = tsbeam_std_gen_server:exports(),
    DefineServer = tsbeam_std_gen_server:define_server_fn(),
    Supervisor = tsbeam_std_supervisor:supervisor_exports(),
    DynamicSupervisor = tsbeam_std_supervisor:dynamic_supervisor_exports(),
    Agent = tsbeam_std_agent_task:agent_exports(),
    Task = tsbeam_std_agent_task:task_exports(),
    ETS = tsbeam_std_ets_reg:ets_exports(),
    Registry = tsbeam_std_ets_reg:registry_exports(),
    Process = tsbeam_std_ets_reg:process_exports(),
    Cluster = tsbeam_std_cluster:exports(),
    HotReload = tsbeam_std_hot_reload:exports(),
    PubSub = tsbeam_std_pubsub:exports(),
    Cache = tsbeam_std_cache:exports(),
    Application = tsbeam_std_app:exports(),
    Barrel = tsbeam_js:new_object([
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
    tsbeam_js:define_property(Barrel, <<"default">>, #{
        value => Barrel,
        writable => true,
        enumerable => false,
        configurable => true
    }),
    Barrel;
load_module(<<"sunbeam/gen_server">>) ->
    tsbeam_std_gen_server:module_exports();
load_module(<<"sunbeam/supervisor">>) ->
    tsbeam_std_supervisor:module_exports();
load_module(<<"sunbeam/agent">>) ->
    tsbeam_std_agent_task:agent_module_exports();
load_module(<<"sunbeam/task">>) ->
    tsbeam_std_agent_task:task_module_exports();
load_module(<<"sunbeam/ets">>) ->
    tsbeam_std_ets_reg:ets_module_exports();
load_module(<<"sunbeam/registry">>) ->
    tsbeam_std_ets_reg:registry_module_exports();
load_module(<<"sunbeam/process">>) ->
    tsbeam_std_ets_reg:process_module_exports();
load_module(<<"sunbeam/cluster">>) ->
    tsbeam_std_cluster:module_exports();
load_module(<<"sunbeam/hot_reload">>) ->
    tsbeam_std_hot_reload:module_exports();
load_module(<<"sunbeam/pubsub">>) ->
    tsbeam_std_pubsub:module_exports();
load_module(<<"sunbeam/cache">>) ->
    tsbeam_std_cache:module_exports();
load_module(<<"sunbeam/application">>) ->
    tsbeam_std_app:module_exports();
load_module(Unknown) ->
    ?H:throw_error(<<"Error">>, <<"Unknown sunbeam built-in module: '", Unknown/binary, "'">>).

application_exports() ->
    tsbeam_std_app:exports().
