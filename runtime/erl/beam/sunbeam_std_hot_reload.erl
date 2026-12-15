%%%-------------------------------------------------------------------
%%% @doc Zero-Downtime BEAM Hot Code Upgrades (`sunbeam/hot_reload`),
%%% supporting local `HotReload.upgradeModule` / `upgradeFromDir` AND
%%% remote distributed Erlang upgrades via `sunbeam reload` calling
%%% `sunbeam_std_hot_reload:apply_remote_upgrade/1`.
%%%
%%% Upgrade protocol (zero downtime, zero dropped state):
%%%   1. Find all live `sunbeam_std_gen_server` processes for target modules
%%%   2. `sys:suspend(Pid)`
%%%   3. `code:soft_purge(Mod)` / `code:purge(Mod)` + `code:load_binary`
%%%   4. Clear & re-evaluate upgraded JS module exports (`sunbeam_rt:reload_module`)
%%%   5. `sys:change_code(Pid, sunbeam_std_gen_server, OldVsn, Extra)`
%%%   6. `sys:resume(Pid)`
%%%-------------------------------------------------------------------
-module(sunbeam_std_hot_reload).

-export([
    exports/0,
    module_exports/0,
    upgrade_modules/2,
    apply_remote_upgrade/1,
    apply_remote_upgrade/2
]).

-define(H, sunbeam_std_helpers).

%%====================================================================
%% JS Module Construction
%%====================================================================

module_exports() ->
    HR = exports(),
    ?H:wrap_module_default([{<<"HotReload">>, HR}], HR).

exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"upgradeModule">>, 2, fun(_, Args) ->
        js_upgrade_module(
            sunbeam_rt:arg_at(Args, 0),
            sunbeam_rt:arg_at(Args, 1),
            sunbeam_rt:arg_at(Args, 2)
        )
    end),
    ?H:add_fn(Obj, <<"upgradeFromDir">>, 1, fun(_, Args) ->
        js_upgrade_from_dir(
            sunbeam_rt:arg_at(Args, 0),
            sunbeam_rt:arg_at(Args, 1)
        )
    end),
    ?H:add_fn(Obj, <<"instantiateIsolated">>, 1, fun(_, Args) ->
        ModAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        IsoLoop = sunbeam_rt:arg_at(Args, 1),
        sunbeam_rt:instantiate_isolated(ModAtom, IsoLoop)
    end),
    ?H:add_fn(Obj, <<"instantiateIsolatedAsync">>, 1, fun(_, Args) ->
        ModAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        IsoLoop = sunbeam_rt:arg_at(Args, 1),
        sunbeam_rt:instantiate_isolated_async(ModAtom, IsoLoop)
    end),
    ?H:add_fn(Obj, <<"createIsolateLoop">>, 0, fun(_, Args) ->
        IsoG = sunbeam_rt:arg_at(Args, 0) =:= true,
        sunbeam_rt:start_iso_loop(IsoG)
    end),
    ?H:add_fn(Obj, <<"stopIsolateLoop">>, 1, fun(_, Args) ->
        IsoLoop = sunbeam_rt:arg_at(Args, 0),
        sunbeam_rt:stop_iso_loop(IsoLoop),
        undefined
    end),
    ?H:add_fn(Obj, <<"withIsolatedTurn">>, 2, fun(_, Args) ->
        A0 = sunbeam_rt:arg_at(Args, 0),
        A1 = sunbeam_rt:arg_at(Args, 1),
        case A1 of
            undefined ->
                sunbeam_rt:with_deferred_escape(fun() ->
                    sunbeam_rt:call0(A0, undefined)
                end);
            Fn ->
                sunbeam_rt:with_iso_turn(A0, fun() ->
                    sunbeam_rt:call0(Fn, undefined)
                end)
        end
    end),
    Obj.

%%====================================================================
%% JS Entrypoints
%%====================================================================

js_upgrade_module(ModNameVal, BeamBytesVal, Opts) ->
    ModAtom = ?H:to_atom(ModNameVal),
    BeamBin = extract_beam_binary(BeamBytesVal),
    FileStr = case ?H:opt_bin(Opts, <<"file">>, undefined) of
        undefined -> atom_to_list(ModAtom) ++ ".beam";
        F -> binary_to_list(F)
    end,
    UpgradeOpts = parse_upgrade_opts(Opts),
    case upgrade_modules([{ModAtom, FileStr, BeamBin}], UpgradeOpts) of
        {ok, ResMap} ->
            format_js_result(ResMap);
        {error, Reason} ->
            ?H:throw_error(<<"Error">>,
                <<"HotReload.upgradeModule failed: ", (?H:format_reason(Reason))/binary>>)
    end.

js_upgrade_from_dir(DirVal, Opts) ->
    DirStr = binary_to_list(?H:to_bin(DirVal)),
    UpgradeOpts = parse_upgrade_opts(Opts),
    case read_beams_from_dir(DirStr) of
        {ok, Modules} ->
            case upgrade_modules(Modules, UpgradeOpts) of
                {ok, ResMap} ->
                    format_js_result(ResMap);
                {error, Reason} ->
                    ?H:throw_error(<<"Error">>,
                        <<"HotReload.upgradeFromDir failed: ", (?H:format_reason(Reason))/binary>>)
            end;
        {error, Reason} ->
            ?H:throw_error(<<"Error">>,
                <<"HotReload.upgradeFromDir failed to read directory: ", (?H:format_reason(Reason))/binary>>)
    end.

parse_upgrade_opts(Opts) ->
    #{
        old_vsn => ?H:to_wire(?H:opt(Opts, <<"oldVsn">>, undefined)),
        extra => ?H:to_wire(?H:opt(Opts, <<"extra">>, undefined))
    }.

extract_beam_binary(B) when is_binary(B) -> B;
extract_beam_binary({ts_otp_bin, B}) when is_binary(B) -> B;
extract_beam_binary({ts_buf, _} = Buf) -> sunbeam_builtins:buf_bytes(Buf);
extract_beam_binary({ts_typed_arr, _} = TA) -> sunbeam_builtins:buf_bytes(TA);
extract_beam_binary(_) ->
    ?H:throw_error(<<"TypeError">>, <<"HotReload.upgradeModule requires a Buffer or Uint8Array of .beam bytes">>).

format_js_result(#{upgraded_modules := Mods, upgraded_servers := Count}) ->
    sunbeam_js:new_object([
        {<<"upgradedModules">>, sunbeam_js:new_array([atom_to_binary(M, utf8) || M <- Mods])},
        {<<"upgradedServers">>, Count}
    ]).

read_beams_from_dir(DirStr) ->
    case file:list_dir(DirStr) of
        {ok, Files} ->
            BeamFiles = [F || F <- lists:sort(Files), filename:extension(F) =:= ".beam"],
            collect_beam_files(DirStr, BeamFiles, []);
        {error, Reason} ->
            {error, Reason}
    end.

collect_beam_files(_Dir, [], Acc) ->
    {ok, lists:reverse(Acc)};
collect_beam_files(Dir, [File | Rest], Acc) ->
    FullPath = filename:join(Dir, File),
    case file:read_file(FullPath) of
        {ok, Bin} ->
            ModAtom = list_to_atom(filename:rootname(File, ".beam")),
            collect_beam_files(Dir, Rest, [{ModAtom, FullPath, Bin} | Acc]);
        {error, Reason} ->
            {error, {read_failed, FullPath, Reason}}
    end.

%%====================================================================
%% Distributed RPC Entrypoint (called by `sunbeam reload`)
%%====================================================================

apply_remote_upgrade(ModulesBinList) ->
    apply_remote_upgrade(ModulesBinList, #{}).

apply_remote_upgrade(ModulesBinList, Opts) when is_list(ModulesBinList), is_map(Opts) ->
    upgrade_modules(ModulesBinList, Opts);
apply_remote_upgrade(_, _) ->
    {error, invalid_arguments}.

%%====================================================================
%% Core Atomic Hot Code Upgrade Pipeline
%%====================================================================

upgrade_modules(RawModules, Opts) when is_list(RawModules) ->
    ?H:ensure_tables(),
    Normalized = [normalize_mod_entry(E) || E <- RawModules],
    ModAtoms = [M || {M, _, _} <- Normalized],
    ModSet = maps:from_list([{M, true} || M <- ModAtoms]),
    OldVsn = maps:get(old_vsn, Opts, undefined),
    Extra = maps:get(extra, Opts, undefined),

    %% 1. Discover all live GenServer processes associated with any upgraded module
    LivePids = find_live_gen_servers(ModSet),
    LiveModSet = find_live_gen_server_mods(ModSet),

    %% 2. Suspend all affected GenServers cleanly
    SuspendedPids = suspend_pids(LivePids),
    try
        %% 3. Purge & load new .beam binaries
        LoadedMods = load_all_binaries(Normalized),

        %% 4. Refresh JS module exports for reloaded modules
        refresh_js_modules(LoadedMods, LiveModSet),

        %% 5. Execute OTP sys:change_code on every suspended GenServer
        UpgradedCount = change_code_pids(SuspendedPids, OldVsn, Extra),

        {ok, #{
            upgraded_modules => LoadedMods,
            upgraded_servers => UpgradedCount
        }}
    catch
        throw:{upgrade_error, Reason} ->
            {error, Reason};
        Class:Reason:Stack ->
            {error, {Class, Reason, Stack}}
    after
        %% 6. ALWAYS resume every suspended GenServer!
        resume_pids(SuspendedPids)
    end.

normalize_mod_entry({Mod, File, Bin}) when is_binary(Bin) ->
    ModAtom = ?H:to_atom(Mod),
    FileStr = case File of
        F when is_list(F) -> F;
        F when is_binary(F) -> binary_to_list(F);
        _ -> atom_to_list(ModAtom) ++ ".beam"
    end,
    {ModAtom, FileStr, Bin};
normalize_mod_entry({Mod, Bin}) when is_binary(Bin) ->
    ModAtom = ?H:to_atom(Mod),
    {ModAtom, atom_to_list(ModAtom) ++ ".beam", Bin}.

find_live_gen_servers(ModSet) ->
    ets:foldl(
        fun({Pid, #{mod := Mod}}, Acc) ->
            case maps:is_key(Mod, ModSet) of
                true ->
                    case erlang:is_process_alive(Pid) of
                        true -> [Pid | Acc];
                        false ->
                            ets:delete(sunbeam_gs_registry, Pid),
                            Acc
                    end;
                false ->
                    Acc
            end;
           (_, Acc) ->
            Acc
        end,
        [],
        sunbeam_gs_registry
    ).

find_live_gen_server_mods(ModSet) ->
    ets:foldl(
        fun({Pid, #{mod := Mod}}, Acc) ->
            case maps:is_key(Mod, ModSet) andalso erlang:is_process_alive(Pid) of
                true -> Acc#{Mod => true};
                false -> Acc
            end;
           (_, Acc) ->
            Acc
        end,
        #{},
        sunbeam_gs_registry
    ).

suspend_pids(Pids) ->
    lists:filtermap(
        fun(Pid) ->
            try
                ok = sys:suspend(Pid, 5000),
                {true, Pid}
            catch
                exit:noproc -> false;
                exit:{noproc, _} -> false
            end
        end,
        Pids
    ).

resume_pids(Pids) ->
    lists:foreach(
        fun(Pid) ->
            try sys:resume(Pid, 5000) catch _:_ -> ok end
        end,
        Pids
    ),
    ok.

load_all_binaries(Normalized) ->
    lists:map(
        fun({Mod, FileStr, BeamBin}) ->
            case code:soft_purge(Mod) of
                true -> ok;
                false -> _ = code:purge(Mod), ok
            end,
            case code:load_binary(Mod, FileStr, BeamBin) of
                {module, Mod} ->
                    Mod;
                {error, Reason} ->
                    throw({upgrade_error, {load_binary_failed, Mod, Reason}})
            end
        end,
        Normalized
    ).

refresh_js_modules(LoadedMods, LiveModSet) ->
    %% Identify which loaded modules are TS/JS modules that need exports refreshed
    ToRefresh = lists:filter(
        fun(Mod) ->
            case erlang:function_exported(Mod, '__sunbeam_init', 0) of
                false ->
                    %% Plain .erl extern module: clear otp_mod cache so updated exports are visible
                    try ets:delete(sunbeam_state, {otp_mod, Mod}) catch _:_ -> ok end,
                    false;
                true ->
                    should_refresh_ts_module(Mod, LiveModSet)
            end
        end,
        LoadedMods
    ),
    %% Clear all entries in this batch from sunbeam_modules FIRST so cross-module
    %% imports during reload pick up the freshly loaded sibling modules!
    HadExisting = lists:foldl(
        fun(Mod, Acc) ->
            case ets:take(sunbeam_modules, Mod) of
                [{Mod, _, OldExports, _}] ->
                    case OldExports of
                        {_, OldRef} -> sunbeam_rt:invalidate_promoted_static(OldRef);
                        _ -> ok
                    end,
                    true;
                _ ->
                    Acc
            end
        end,
        false,
        ToRefresh
    ),
    case HadExisting of
        true -> sunbeam_rt:clear_promoted_protos();
        false -> ok
    end,
    %% Re-initialize each module in the batch safely
    lists:foreach(
        fun(Mod) ->
            PrevFlag = put(sunbeam_reloading_module, Mod),
            try
                case ets:lookup(sunbeam_modules, Mod) of
                    [{Mod, loaded, _, _}] ->
                        %% Already refreshed transitively by an importer in this batch
                        ok;
                    _ ->
                        _ = sunbeam_rt:reload_module(Mod),
                        ok
                end
            catch
                _:_ ->
                    %% If top-level script threw after populating exports, finalize whatever was exported
                    try sunbeam_rt:cjs_finish(Mod) catch _:_ -> ok end,
                    ok
            after
                case PrevFlag of
                    undefined -> erase(sunbeam_reloading_module);
                    _ -> put(sunbeam_reloading_module, PrevFlag)
                end
            end
        end,
        ToRefresh
    ),
    ok.

should_refresh_ts_module(Mod, LiveModSet) ->
    case maps:is_key(Mod, LiveModSet) of
        true ->
            true;
        false ->
            case ets:lookup(sunbeam_modules, Mod) of
                [{Mod, _State, ExportsObj, ModuleObj}] ->
                    LiveExports = case sunbeam_js:is_object_like(ModuleObj) of
                        true -> sunbeam_js:get_prop(ModuleObj, <<"exports">>);
                        false -> ExportsObj
                    end,
                    case sunbeam_js:is_object_like(LiveExports) of
                        true ->
                            %% Refresh any library module that has exports; skip side-effect-only entrypoints
                            length(sunbeam_js:own_keys(LiveExports)) > 0;
                        false ->
                            true
                    end;
                [] ->
                    false
            end
    end.

change_code_pids(Pids, OldVsn, Extra) ->
    lists:foldl(
        fun(Pid, Count) ->
            case sys:change_code(Pid, sunbeam_std_gen_server, OldVsn, Extra, 5000) of
                ok ->
                    Count + 1;
                {error, Reason} ->
                    throw({upgrade_error, {change_code_failed, Pid, Reason}})
            end
        end,
        0,
        Pids
    ).
