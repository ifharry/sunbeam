%%%-------------------------------------------------------------------
%%% @doc First-class TypeScript `ETS` (`sunbeam/ets`), `Registry`
%%% (`sunbeam/registry`, backed by ETS + OTP gen_server + process monitors),
%%% and `Process` (`sunbeam/process`) for `sunbeam`.
%%%-------------------------------------------------------------------
-module(sunbeam_std_ets_reg).
-behaviour(gen_server).

%% Module exports
-export([
    ets_exports/0,
    ets_module_exports/0,
    registry_exports/0,
    registry_module_exports/0,
    process_exports/0,
    process_module_exports/0,
    start_link_registry_child/1
]).

%% gen_server callbacks (backing Registry)
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(H, sunbeam_std_helpers).

-record(reg_state, {
    name :: atom(),
    name_bin :: binary(),
    keys_mode :: unique | duplicate,
    table :: ets:tid(),
    pid_table :: ets:tid(),
    monitors = #{} :: #{pid() => reference()}
}).

%%====================================================================
%% 1. ETS (`sunbeam/ets`)
%%====================================================================

ets_module_exports() ->
    E = ets_exports(),
    ?H:wrap_module_default([{<<"ETS">>, E}], E).

ets_exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"new">>, 0, fun(_, Args) ->
        js_ets_new(Args)
    end),
    ?H:add_fn(Obj, <<"create">>, 0, fun(_, Args) ->
        js_ets_new(Args)
    end),
    ?H:add_fn(Obj, <<"open">>, 1, fun(_, Args) ->
        js_ets_open(sunbeam_rt:arg_at(Args, 0))
    end),
    Obj.

js_ets_new(Args) ->
    {NameOpt, Opts} = parse_ets_args(Args),
    TypeBin = ?H:opt_bin(Opts, <<"type">>, <<"set">>),
    Type = case TypeBin of
        <<"set">> -> set;
        <<"ordered_set">> -> ordered_set;
        <<"bag">> -> bag;
        <<"duplicate_bag">> -> duplicate_bag;
        OtherT -> ?H:throw_error(<<"TypeError">>, <<"Invalid ETS table type: ", OtherT/binary>>)
    end,
    AccessBin = ?H:opt_bin(Opts, <<"access">>, <<"public">>),
    Access = case AccessBin of
        <<"public">> -> public;
        <<"protected">> -> protected;
        <<"private">> -> private;
        OtherA -> ?H:throw_error(<<"TypeError">>, <<"Invalid ETS access mode: ", OtherA/binary>>)
    end,
    Named = case NameOpt of
        undefined -> false;
        _ -> ?H:opt_bool(Opts, <<"named">>, true)
    end,
    TableNameAtom = case NameOpt of
        undefined -> sunbeam_ets_anon;
        N -> ?H:to_atom(N)
    end,
    ReadConc = ?H:opt_bool(Opts, <<"readConcurrency">>, true),
    WriteConcOpt = case ?H:opt(Opts, <<"writeConcurrency">>, undefined) of
        undefined -> [{write_concurrency, auto}];
        null -> [{write_concurrency, auto}];
        true -> [{write_concurrency, true}];
        false -> [{write_concurrency, false}];
        <<"auto">> -> [{write_concurrency, auto}];
        _ -> [{write_concurrency, auto}]
    end,
    NamedOpt = case Named of
        true -> [named_table];
        false -> []
    end,
    EtsOpts = [Type, Access, {read_concurrency, ReadConc}] ++ WriteConcOpt ++ NamedOpt,
    try
        Tid = ets:new(TableNameAtom, EtsOpts),
        NameVal = case Named of
            true -> NameOpt;
            false -> null
        end,
        make_ets_table_obj(Tid, Type, NameVal)
    catch
        error:badarg ->
            ?H:throw_error(<<"Error">>,
                <<"ETS.new failed (table name may already exist): ", (?H:to_bin(TableNameAtom))/binary>>)
    end.

parse_ets_args([]) ->
    {undefined, undefined};
parse_ets_args([First]) ->
    case First of
        undefined -> {undefined, undefined};
        null -> {undefined, undefined};
        B when is_binary(B) -> {B, undefined};
        {ts_otp_atom, A} -> {atom_to_binary(A, utf8), undefined};
        Obj ->
            case sunbeam_js:is_object_like(Obj) of
                true -> {?H:opt_bin(Obj, <<"name">>, undefined), Obj};
                false -> {?H:to_bin(Obj), undefined}
            end
    end;
parse_ets_args([First, Second | _]) ->
    case First of
        B when is_binary(B) -> {B, Second};
        {ts_otp_atom, A} -> {atom_to_binary(A, utf8), Second};
        undefined -> {?H:opt_bin(Second, <<"name">>, undefined), Second};
        null -> {?H:opt_bin(Second, <<"name">>, undefined), Second};
        Obj ->
            case sunbeam_js:is_object_like(Obj) of
                true -> {?H:opt_bin(Obj, <<"name">>, undefined), Obj};
                false -> {?H:to_bin(Obj), Second}
            end
    end.

js_ets_open(NameVal) ->
    NameBin = ?H:to_bin(NameVal),
    NameAtom = ?H:to_atom(NameBin),
    case ets:whereis(NameAtom) of
        undefined ->
            null;
        Tid ->
            Type = ets:info(Tid, type),
            make_ets_table_obj(Tid, Type, NameBin)
    end.

make_ets_table_obj(Tid, Type, NameVal) ->
    Obj = sunbeam_js:new_object([
        {<<"name">>, NameVal}
    ]),
    sunbeam_js:define_getter(Obj, <<"size">>, ?H:make_fn(fun(_, _) ->
        case ets:info(Tid, size) of
            undefined -> 0;
            N -> N
        end
    end, <<"get size">>, 0)),
    ?H:add_fn(Obj, <<"set">>, 2, fun(_, Args) ->
        K = sunbeam_rt:arg_at(Args, 0),
        V = sunbeam_rt:arg_at(Args, 1),
        sunbeam_rt:maybe_escape_val(K),
        sunbeam_rt:maybe_escape_val(V),
        ets:insert(Tid, {K, V}),
        undefined
    end),
    ?H:add_fn(Obj, <<"insertNew">>, 2, fun(_, Args) ->
        K = sunbeam_rt:arg_at(Args, 0),
        V = sunbeam_rt:arg_at(Args, 1),
        sunbeam_rt:maybe_escape_val(K),
        sunbeam_rt:maybe_escape_val(V),
        ets:insert_new(Tid, {K, V})
    end),
    ?H:add_fn(Obj, <<"put">>, 2, fun(_, Args) ->
        K = sunbeam_rt:arg_at(Args, 0),
        V = sunbeam_rt:arg_at(Args, 1),
        sunbeam_rt:maybe_escape_val(K),
        sunbeam_rt:maybe_escape_val(V),
        ets:insert(Tid, {K, V}),
        undefined
    end),
    ?H:add_fn(Obj, <<"get">>, 1, fun(_, Args) ->
        K = sunbeam_rt:arg_at(Args, 0),
        case Type of
            T when T =:= bag; T =:= duplicate_bag ->
                sunbeam_js:new_array([V || {_, V} <- ets:lookup(Tid, K)]);
            _ ->
                case ets:lookup(Tid, K) of
                    [{_, V}] -> V;
                    [] -> undefined
                end
        end
    end),
    ?H:add_fn(Obj, <<"take">>, 1, fun(_, Args) ->
        K = sunbeam_rt:arg_at(Args, 0),
        case ets:take(Tid, K) of
            [{_, V}] ->
                sunbeam_gc:barrier(V),
                V;
            [] ->
                undefined;
            Rows ->
                Vals = [V || {_, V} <- Rows],
                sunbeam_gc:barrier(Vals),
                sunbeam_js:new_array(Vals)
        end
    end),
    ?H:add_fn(Obj, <<"has">>, 1, fun(_, Args) ->
        ets:member(Tid, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"delete">>, 1, fun(_, Args) ->
        K = sunbeam_rt:arg_at(Args, 0),
        Existed = ets:member(Tid, K),
        ets:delete(Tid, K),
        Existed
    end),
    ?H:add_fn(Obj, <<"keys">>, 0, fun(_, _) ->
        sunbeam_js:new_array([K || {K, _} <- ets:tab2list(Tid)])
    end),
    ?H:add_fn(Obj, <<"values">>, 0, fun(_, _) ->
        sunbeam_js:new_array([V || {_, V} <- ets:tab2list(Tid)])
    end),
    ?H:add_fn(Obj, <<"entries">>, 0, fun(_, _) ->
        sunbeam_js:new_array([sunbeam_js:new_array([K, V]) || {K, V} <- ets:tab2list(Tid)])
    end),
    ?H:add_fn(Obj, <<"clear">>, 0, fun(_, _) ->
        ets:delete_all_objects(Tid),
        undefined
    end),
    ?H:add_fn(Obj, <<"drop">>, 0, fun(_, _) ->
        case ets:info(Tid) of
            undefined -> ok;
            _ -> ets:delete(Tid)
        end,
        undefined
    end),
    ?H:add_fn(Obj, <<"updateCounter">>, 2, fun(_, Args) ->
        K = sunbeam_rt:arg_at(Args, 0),
        Incr = trunc(sunbeam_js:to_number_raw(sunbeam_rt:arg_at(Args, 1))),
        Default = case sunbeam_rt:arg_at(Args, 2) of
            undefined -> 0;
            null -> 0;
            D -> trunc(sunbeam_js:to_number_raw(D))
        end,
        try
            ets:update_counter(Tid, K, {2, Incr}, {K, Default})
        catch
            error:badarg ->
                ?H:throw_error(<<"TypeError">>,
                    <<"ETS.updateCounter requires an integer value on a set/ordered_set table">>)
        end
    end),
    Obj.

%%====================================================================
%% 2. Registry (`sunbeam/registry`)
%%====================================================================

registry_module_exports() ->
    Reg = registry_exports(),
    ?H:wrap_module_default([{<<"Registry">>, Reg}], Reg).

registry_exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"startLink">>, 1, fun(_, Args) ->
        js_registry_start_link(sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"childSpec">>, 1, fun(_, Args) ->
        js_registry_child_spec(sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"register">>, 2, fun(_, Args) ->
        reg_register(
            sunbeam_rt:arg_at(Args, 0),
            sunbeam_rt:arg_at(Args, 1),
            sunbeam_rt:arg_at(Args, 2)
        )
    end),
    ?H:add_fn(Obj, <<"unregister">>, 2, fun(_, Args) ->
        reg_unregister(sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"lookup">>, 2, fun(_, Args) ->
        reg_lookup(sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"keys">>, 1, fun(_, Args) ->
        Pid = case sunbeam_rt:arg_at(Args, 1) of
            undefined -> self();
            null -> self();
            P -> resolve_pid_or_throw(P, <<"Registry.keys">>)
        end,
        reg_keys(sunbeam_rt:arg_at(Args, 0), Pid)
    end),
    ?H:add_fn(Obj, <<"dispatch">>, 3, fun(_, Args) ->
        reg_dispatch(
            sunbeam_rt:arg_at(Args, 0),
            sunbeam_rt:arg_at(Args, 1),
            sunbeam_rt:arg_at(Args, 2)
        )
    end),
    ?H:add_fn(Obj, <<"count">>, 1, fun(_, Args) ->
        reg_count(sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"stop">>, 1, fun(_, Args) ->
        reg_stop(sunbeam_rt:arg_at(Args, 0))
    end),
    Obj.

js_registry_start_link(Opts) ->
    NameBin = case ?H:opt_bin(Opts, <<"name">>, undefined) of
        undefined -> ?H:throw_error(<<"TypeError">>, <<"Registry.startLink requires opts.name">>);
        N -> N
    end,
    KeysMode = parse_keys_mode(?H:opt_bin(Opts, <<"keys">>, <<"unique">>)),
    NameAtom = ?H:to_atom(NameBin),
    case gen_server:start_link({local, NameAtom}, ?MODULE, {registry_init, NameAtom, NameBin, KeysMode}, []) of
        {ok, Pid} ->
            ?H:track_process(Pid),
            make_registry_ref(Pid, NameBin);
        {error, Reason} ->
            ?H:throw_error(<<"Error">>,
                <<"Registry.startLink failed: ", (?H:format_reason(Reason))/binary>>)
    end.

parse_keys_mode(<<"unique">>) -> unique;
parse_keys_mode(<<"duplicate">>) -> duplicate;
parse_keys_mode(Other) ->
    ?H:throw_error(<<"TypeError">>, <<"Registry keys must be 'unique' or 'duplicate', got: ", Other/binary>>).

js_registry_child_spec(Opts) ->
    NameBin = case ?H:opt_bin(Opts, <<"name">>, undefined) of
        undefined -> ?H:throw_error(<<"TypeError">>, <<"Registry.childSpec requires opts.name">>);
        N -> N
    end,
    SpecKey = erlang:unique_integer([positive]),
    ?H:put_meta({reg_child_spec, SpecKey}, Opts),
    Id = ?H:opt_bin(Opts, <<"id">>, NameBin),
    StartFn = ?H:make_fn(fun(_, _) ->
        js_registry_start_link(Opts)
    end, <<"start">>, 0),
    SpecObj = sunbeam_js:new_object([
        {<<"id">>, Id},
        {<<"start">>, StartFn},
        {<<"restart">>, <<"permanent">>},
        {<<"shutdown">>, 5000},
        {<<"type">>, <<"worker">>}
    ]),
    sunbeam_js:define_property(SpecObj, <<"__sunbeam_mfa_id">>, #{
        value => SpecKey, writable => false, enumerable => false, configurable => true
    }),
    ?H:put_meta({child_mfa, SpecKey}, {?MODULE, start_link_registry_child, [SpecKey]}),
    SpecObj.

start_link_registry_child(SpecKey) ->
    case ?H:get_meta({reg_child_spec, SpecKey}) of
        undefined ->
            {error, {missing_registry_spec, SpecKey}};
        Opts ->
            NameBin = ?H:opt_bin(Opts, <<"name">>, <<"registry">>),
            KeysMode = parse_keys_mode(?H:opt_bin(Opts, <<"keys">>, <<"unique">>)),
            NameAtom = ?H:to_atom(NameBin),
            case gen_server:start_link({local, NameAtom}, ?MODULE, {registry_init, NameAtom, NameBin, KeysMode}, []) of
                {ok, Pid} = Ok ->
                    ?H:track_process(Pid),
                    Ok;
                Other ->
                    Other
            end
    end.

make_registry_ref(Pid, NameBin) ->
    Obj = sunbeam_js:new_object([
        {<<"pid">>, Pid},
        {<<"name">>, NameBin}
    ]),
    ?H:add_fn(Obj, <<"register">>, 1, fun(_, Args) ->
        reg_register(NameBin, sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"unregister">>, 1, fun(_, Args) ->
        reg_unregister(NameBin, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"lookup">>, 1, fun(_, Args) ->
        reg_lookup(NameBin, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"keys">>, 0, fun(_, Args) ->
        TargetPid = case sunbeam_rt:arg_at(Args, 0) of
            undefined -> self();
            null -> self();
            P -> resolve_pid_or_throw(P, <<"Registry.keys">>)
        end,
        reg_keys(NameBin, TargetPid)
    end),
    ?H:add_fn(Obj, <<"dispatch">>, 2, fun(_, Args) ->
        reg_dispatch(NameBin, sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"count">>, 0, fun(_, _) ->
        reg_count(NameBin)
    end),
    ?H:add_fn(Obj, <<"stop">>, 0, fun(_, _) ->
        reg_stop(NameBin)
    end),
    Obj.

resolve_reg_name({ts_obj, _} = Obj) ->
    ?H:to_atom(?H:opt_bin(Obj, <<"name">>, <<>>));
resolve_reg_name(Name) ->
    ?H:to_atom(Name).

lookup_reg_tables(RegTarget) ->
    ?H:ensure_tables(),
    NameAtom = resolve_reg_name(RegTarget),
    case ets:lookup(sunbeam_reg_meta, NameAtom) of
        [{NameAtom, #{table := Tab, pid_table := PidTab, pid := Pid}}] ->
            {ok, Pid, Tab, PidTab};
        [] ->
            ?H:throw_error(<<"Error">>,
                <<"Registry not found: ", (atom_to_binary(NameAtom, utf8))/binary>>)
    end.

reg_register(RegTarget, Key, Value) ->
    {ok, RegPid, _Tab, _PidTab} = lookup_reg_tables(RegTarget),
    case gen_server:call(RegPid, {reg_register, self(), Key, Value}, 5000) of
        ok ->
            undefined;
        {error, already_registered} ->
            ?H:throw_error(<<"Error">>, <<"Registry key is already registered">>)
    end.

reg_unregister(RegTarget, Key) ->
    {ok, RegPid, _Tab, _PidTab} = lookup_reg_tables(RegTarget),
    ok = gen_server:call(RegPid, {reg_unregister, self(), Key}, 5000),
    undefined.

reg_lookup(RegTarget, Key) ->
    {ok, _RegPid, Tab, _PidTab} = lookup_reg_tables(RegTarget),
    Entries = [
        sunbeam_js:new_object([{<<"pid">>, Pid}, {<<"value">>, Val}])
        || {_K, Pid, Val} <- ets:lookup(Tab, Key), erlang:is_process_alive(Pid)
    ],
    sunbeam_js:new_array(Entries).

reg_keys(RegTarget, Pid) ->
    {ok, _RegPid, _Tab, PidTab} = lookup_reg_tables(RegTarget),
    Keys = [K || {_P, K} <- ets:lookup(PidTab, Pid)],
    sunbeam_js:new_array(lists:usort(Keys)).

reg_dispatch(RegTarget, Key, Fn) ->
    EntriesArr = reg_lookup(RegTarget, Key),
    _ = sunbeam_rt:call(Fn, undefined, [EntriesArr]),
    undefined.

reg_count(RegTarget) ->
    {ok, _RegPid, Tab, _PidTab} = lookup_reg_tables(RegTarget),
    case ets:info(Tab, size) of
        undefined -> 0;
        N -> N
    end.

reg_stop(RegTarget) ->
    ?H:ensure_tables(),
    NameAtom = resolve_reg_name(RegTarget),
    case ets:lookup(sunbeam_reg_meta, NameAtom) of
        [{NameAtom, #{pid := RegPid}}] ->
            sunbeam_std_gen_server:stop_target(RegPid, normal, 5000);
        [] ->
            undefined
    end.

%%====================================================================
%% OTP gen_server Callbacks for Registry
%%====================================================================

init({registry_init, NameAtom, NameBin, KeysMode}) ->
    ?H:ensure_tables(),
    EtsType = case KeysMode of
        unique -> set;
        duplicate -> duplicate_bag
    end,
    Tab = ets:new(sunbeam_registry_entries, [EtsType, public, {read_concurrency, true}]),
    PidTab = ets:new(sunbeam_registry_pids, [duplicate_bag, public, {read_concurrency, true}]),
    ets:insert(sunbeam_reg_meta, {NameAtom, #{
        name => NameAtom,
        name_bin => NameBin,
        keys_mode => KeysMode,
        table => Tab,
        pid_table => PidTab,
        pid => self()
    }}),
    {ok, #reg_state{
        name = NameAtom,
        name_bin = NameBin,
        keys_mode = KeysMode,
        table = Tab,
        pid_table = PidTab,
        monitors = #{}
    }}.

handle_call({reg_register, Pid, Key, Val}, _From, State = #reg_state{
    keys_mode = KeysMode,
    table = Tab,
    pid_table = PidTab,
    monitors = Mons
}) ->
    CanInsert = case KeysMode of
        duplicate ->
            true;
        unique ->
            case ets:lookup(Tab, Key) of
                [] -> true;
                [{Key, OwnerPid, _}] ->
                    not erlang:is_process_alive(OwnerPid)
            end
    end,
    case CanInsert of
        false ->
            {reply, {error, already_registered}, State};
        true ->
            ets:insert(Tab, {Key, Pid, Val}),
            ets:insert(PidTab, {Pid, Key}),
            Mons1 = case maps:is_key(Pid, Mons) of
                true -> Mons;
                false -> Mons#{Pid => erlang:monitor(process, Pid)}
            end,
            {reply, ok, State#reg_state{monitors = Mons1}}
    end;
handle_call({reg_unregister, Pid, Key}, _From, State = #reg_state{
    table = Tab,
    pid_table = PidTab
}) ->
    ets:match_delete(Tab, {Key, Pid, '_'}),
    ets:match_delete(PidTab, {Pid, Key}),
    {reply, ok, State};
handle_call(_Other, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', _MRef, process, Pid, _Reason}, State = #reg_state{
    table = Tab,
    pid_table = PidTab,
    monitors = Mons
}) ->
    Keys = [K || {_P, K} <- ets:take(PidTab, Pid)],
    lists:foreach(
        fun(K) -> ets:match_delete(Tab, {K, Pid, '_'}) end,
        lists:usort(Keys)
    ),
    {noreply, State#reg_state{monitors = maps:remove(Pid, Mons)}};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #reg_state{name = NameAtom, table = Tab, pid_table = PidTab}) ->
    ?H:untrack_process(self()),
    ets:delete(sunbeam_reg_meta, NameAtom),
    try ets:delete(Tab) catch _:_ -> ok end,
    try ets:delete(PidTab) catch _:_ -> ok end,
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%====================================================================
%% 3. Process (`sunbeam/process`)
%%====================================================================

process_module_exports() ->
    P = process_exports(),
    ?H:wrap_module_default([{<<"Process">>, P}], P).

process_exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"self">>, 0, fun(_, _) ->
        self()
    end),
    ?H:add_fn(Obj, <<"spawn">>, 1, fun(_, Args) ->
        sunbeam_rt:escape_req_arena(),
        Fn = sunbeam_rt:arg_at(Args, 0),
        sunbeam_gc:barrier(Fn),
        Als = sunbeam_rt:capture_als(),
        IsPostInit = persistent_term:get(sunbeam_ref_base, 0) =:= 1099511627776,
        spawn(fun() ->
            sunbeam_gc:mark_active(),
            erlang:put(sunbeam_gc_root, Fn),
            case IsPostInit of true -> erlang:put(sunbeam_gc_post_init, true); false -> ok end,
            sunbeam_rt:install_als(Als),
            sunbeam_rt:call(Fn, undefined, [])
        end)
    end),
    ?H:add_fn(Obj, <<"spawnLink">>, 1, fun(_, Args) ->
        sunbeam_rt:escape_req_arena(),
        Fn = sunbeam_rt:arg_at(Args, 0),
        sunbeam_gc:barrier(Fn),
        Als = sunbeam_rt:capture_als(),
        IsPostInit = persistent_term:get(sunbeam_ref_base, 0) =:= 1099511627776,
        spawn_link(fun() ->
            sunbeam_gc:mark_active(),
            erlang:put(sunbeam_gc_root, Fn),
            case IsPostInit of true -> erlang:put(sunbeam_gc_post_init, true); false -> ok end,
            sunbeam_rt:install_als(Als),
            sunbeam_rt:call(Fn, undefined, [])
        end)
    end),
    ?H:add_fn(Obj, <<"send">>, 2, fun(_, Args) ->
        js_process_send(sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"receive">>, 0, fun(_, Args) ->
        js_process_receive(sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"monitor">>, 1, fun(_, Args) ->
        Pid = resolve_pid_or_throw(sunbeam_rt:arg_at(Args, 0), <<"Process.monitor">>),
        erlang:monitor(process, Pid)
    end),
    ?H:add_fn(Obj, <<"demonitor">>, 1, fun(_, Args) ->
        Ref = sunbeam_rt:arg_at(Args, 0),
        case is_reference(Ref) of
            true ->
                erlang:demonitor(Ref, [flush]),
                undefined;
            false ->
                ?H:throw_error(<<"TypeError">>, <<"Process.demonitor requires a MonitorRef">>)
        end
    end),
    ?H:add_fn(Obj, <<"link">>, 1, fun(_, Args) ->
        Pid = resolve_pid_or_throw(sunbeam_rt:arg_at(Args, 0), <<"Process.link">>),
        erlang:link(Pid),
        undefined
    end),
    ?H:add_fn(Obj, <<"unlink">>, 1, fun(_, Args) ->
        Pid = resolve_pid_or_throw(sunbeam_rt:arg_at(Args, 0), <<"Process.unlink">>),
        erlang:unlink(Pid),
        undefined
    end),
    ?H:add_fn(Obj, <<"register">>, 1, fun(_, Args) ->
        NameAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        Pid = case sunbeam_rt:arg_at(Args, 1) of
            undefined -> self();
            null -> self();
            P -> resolve_pid_or_throw(P, <<"Process.register">>)
        end,
        try
            erlang:register(NameAtom, Pid),
            undefined
        catch
            error:badarg ->
                ?H:throw_error(<<"Error">>,
                    <<"Process.register failed for '", (atom_to_binary(NameAtom, utf8))/binary, "'">>)
        end
    end),
    ?H:add_fn(Obj, <<"unregister">>, 1, fun(_, Args) ->
        NameAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        try erlang:unregister(NameAtom) catch _:_ -> ok end,
        undefined
    end),
    ?H:add_fn(Obj, <<"whereis">>, 1, fun(_, Args) ->
        NameAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        case whereis(NameAtom) of
            Pid when is_pid(Pid) -> Pid;
            undefined -> null
        end
    end),
    ?H:add_fn(Obj, <<"alive">>, 1, fun(_, Args) ->
        case ?H:resolve_pid(sunbeam_rt:arg_at(Args, 0)) of
            Pid when is_pid(Pid) ->
                case node(Pid) =:= node() of
                    true -> erlang:is_process_alive(Pid);
                    false ->
                        case rpc:call(node(Pid), erlang, is_process_alive, [Pid]) of
                            true -> true;
                            _ -> false
                        end
                end;
            _ ->
                false
        end
    end),
    ?H:add_fn(Obj, <<"exit">>, 1, fun(_, Args) ->
        Pid = resolve_pid_or_throw(sunbeam_rt:arg_at(Args, 0), <<"Process.exit">>),
        Reason = ?H:normalize_reason(sunbeam_rt:arg_at(Args, 1)),
        erlang:exit(Pid, Reason),
        undefined
    end),
    ?H:add_fn(Obj, <<"sleep">>, 1, fun(_, Args) ->
        Ms = max(0, trunc(sunbeam_js:to_number_raw(sunbeam_rt:arg_at(Args, 0)))),
        timer:sleep(Ms),
        undefined
    end),
    ?H:add_fn(Obj, <<"flag">>, 2, fun(_, Args) ->
        FlagAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        Val = ?H:to_wire(sunbeam_rt:arg_at(Args, 1)),
        ?H:from_wire(erlang:process_flag(FlagAtom, Val))
    end),
    ?H:add_fn(Obj, <<"info">>, 0, fun(_, Args) ->
        Pid = case sunbeam_rt:arg_at(Args, 0) of
            undefined -> self();
            null -> self();
            P -> resolve_pid_or_throw(P, <<"Process.info">>)
        end,
        js_process_info(Pid)
    end),
    Obj.

resolve_pid_or_throw(Val, FnName) ->
    case ?H:resolve_pid(Val) of
        Pid when is_pid(Pid) -> Pid;
        _ -> ?H:throw_error(<<"TypeError">>, <<FnName/binary, " requires a valid Pid or process ref">>)
    end.

js_process_send(Target, Msg) ->
    case resolve_send_dest(Target) of
        {local_pid, Pid} ->
            sunbeam_rt:maybe_escape_val(Msg),
            sunbeam_gc:barrier(Msg),
            Pid ! {sunbeam_local, Msg},
            undefined;
        {local_name, NameAtom} ->
            case whereis(NameAtom) of
                undefined ->
                    ?H:throw_error(<<"Error">>,
                        <<"Process.send: no process registered as '", (atom_to_binary(NameAtom, utf8))/binary, "'">>);
                Pid ->
                    sunbeam_rt:maybe_escape_val(Msg),
                    sunbeam_gc:barrier(Msg),
                    Pid ! {sunbeam_local, Msg},
                    undefined
            end;
        {remote, Dest} ->
            Dest ! {sunbeam_wire, ?H:to_wire(Msg)},
            undefined
    end.

resolve_send_dest(Pid) when is_pid(Pid) ->
    case node(Pid) =:= node() of
        true -> {local_pid, Pid};
        false -> {remote, Pid}
    end;
resolve_send_dest(Name) when is_binary(Name) ->
    {local_name, binary_to_atom(Name, utf8)};
resolve_send_dest({ts_otp_atom, A}) ->
    {local_name, A};
resolve_send_dest({ts_obj, _} = Obj) ->
    case sunbeam_js:get_prop(Obj, <<"pid">>) of
        Pid when is_pid(Pid) ->
            resolve_send_dest(Pid);
        _ ->
            case sunbeam_js:get_prop(Obj, <<"name">>) of
                undefined ->
                    ?H:throw_error(<<"TypeError">>, <<"Process.send: invalid target">>);
                NameVal ->
                    NameAtom = ?H:to_atom(NameVal),
                    case sunbeam_js:get_prop(Obj, <<"node">>) of
                        undefined -> {local_name, NameAtom};
                        null -> {local_name, NameAtom};
                        NodeVal ->
                            NodeAtom = ?H:to_atom(NodeVal),
                            case NodeAtom =:= node() of
                                true -> {local_name, NameAtom};
                                false -> {remote, {NameAtom, NodeAtom}}
                            end
                    end
            end
    end;
resolve_send_dest(_) ->
    ?H:throw_error(<<"TypeError">>, <<"Process.send: invalid target">>).

js_process_receive(undefined) ->
    case erlang:get(sunbeam_gc_post_init) of
        true -> sunbeam_gc:mark_parked(undefined);
        _ -> sunbeam_gc:mark_quiescent(erlang:get(sunbeam_gc_root))
    end,
    receive
        Msg ->
            sunbeam_gc:mark_active(),
            unwrap_received_msg(Msg)
    end;
js_process_receive(null) ->
    js_process_receive(undefined);
js_process_receive(TimeoutVal) ->
    Timeout = ?H:to_timeout(TimeoutVal, 0),
    case erlang:get(sunbeam_gc_post_init) of
        true -> sunbeam_gc:mark_parked(undefined);
        _ -> sunbeam_gc:mark_quiescent(erlang:get(sunbeam_gc_root))
    end,
    receive
        Msg ->
            sunbeam_gc:mark_active(),
            unwrap_received_msg(Msg)
    after Timeout ->
        sunbeam_gc:mark_active(),
        undefined
    end.

unwrap_received_msg({sunbeam_local, JsVal}) -> JsVal;
unwrap_received_msg({sunbeam_wire, WireVal}) -> ?H:from_wire(WireVal);
unwrap_received_msg(Raw) -> ?H:from_wire(Raw).

js_process_info(Pid) ->
    case erlang:process_info(Pid) of
        undefined ->
            null;
        InfoList ->
            Pairs = [
                {atom_to_binary(K, utf8), format_pinfo_val(V)}
                || {K, V} <- InfoList,
                   lists:member(K, [
                       status, registered_name, message_queue_len,
                       heap_size, total_heap_size, stack_size,
                       reductions, memory, trap_exit, priority,
                       links, monitors, monitored_by
                   ])
            ],
            sunbeam_js:new_object(Pairs)
    end.

format_pinfo_val(V) ->
    ?H:from_wire(V).
