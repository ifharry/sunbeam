%%%-------------------------------------------------------------------
%%% @doc First-class `libcluster`-style Clustering (`sunbeam/cluster`),
%%% built on OTP `net_adm`, `net_kernel`, `global`, `pg`, `rpc`,
%%% `gen_udp`, `inet_res`, and `gen_server`.
%%%-------------------------------------------------------------------
-module(sunbeam_std_cluster).
-behaviour(gen_server).

%% Module exports
-export([
    exports/0,
    module_exports/0,
    start_link_cluster_child/1,
    ensure_pg_started/0,
    local_epmd_names/1
]).

%% gen_server callbacks (Cluster topology manager)
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(H, sunbeam_std_helpers).
-define(GOSSIP_PREFIX, <<"SUNBEAM_GOSSIP:">>).

-record(cluster_state, {
    topologies = [] :: [map()],
    gossip_sockets = #{} :: #{binary() => #{socket := gen_udp:socket(), config := map()}},
    timers = [] :: [reference()]
}).

%%====================================================================
%% JS Module Construction
%%====================================================================

module_exports() ->
    C = exports(),
    ?H:wrap_module_default([{<<"Cluster">>, C}], C).

exports() ->
    Obj = sunbeam_js:new_object([
        {<<"Strategy">>, build_strategy_factory()}
    ]),
    ?H:add_fn(Obj, <<"startLink">>, 1, fun(_, Args) ->
        js_cluster_start_link(sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"childSpec">>, 1, fun(_, Args) ->
        js_cluster_child_spec(sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"self">>, 0, fun(_, _) ->
        atom_to_binary(node(), utf8)
    end),
    ?H:add_fn(Obj, <<"nodes">>, 0, fun(_, _) ->
        sunbeam_js:new_array([atom_to_binary(N, utf8) || N <- nodes()])
    end),
    ?H:add_fn(Obj, <<"isDistributed">>, 0, fun(_, _) ->
        erlang:is_alive()
    end),
    ?H:add_fn(Obj, <<"connect">>, 1, fun(_, Args) ->
        NodeAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        case net_kernel:connect_node(NodeAtom) of
            true -> true;
            _ -> false
        end
    end),
    ?H:add_fn(Obj, <<"disconnect">>, 1, fun(_, Args) ->
        NodeAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        case erlang:disconnect_node(NodeAtom) of
            true -> true;
            _ -> false
        end
    end),
    ?H:add_fn(Obj, <<"onNodeUp">>, 1, fun(_, Args) ->
        subscribe_node_event(up, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"onNodeDown">>, 1, fun(_, Args) ->
        subscribe_node_event(down, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"callGlobal">>, 2, fun(_, Args) ->
        Name = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        Msg = sunbeam_rt:arg_at(Args, 1),
        Timeout = ?H:to_timeout(sunbeam_rt:arg_at(Args, 2), 5000),
        sunbeam_std_gen_server:call_target({global, Name}, Msg, Timeout)
    end),
    ?H:add_fn(Obj, <<"castGlobal">>, 2, fun(_, Args) ->
        Name = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        Msg = sunbeam_rt:arg_at(Args, 1),
        sunbeam_std_gen_server:cast_target({global, Name}, Msg)
    end),
    ?H:add_fn(Obj, <<"broadcastCall">>, 2, fun(_, Args) ->
        Name = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        Msg = sunbeam_rt:arg_at(Args, 1),
        Timeout = ?H:to_timeout(sunbeam_rt:arg_at(Args, 2), 5000),
        js_broadcast_call(Name, Msg, Timeout)
    end),
    ?H:add_fn(Obj, <<"pgJoin">>, 1, fun(_, Args) ->
        ensure_pg_started(),
        Group = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        Pid = resolve_pg_pid(sunbeam_rt:arg_at(Args, 1)),
        ok = pg:join(Group, Pid),
        undefined
    end),
    ?H:add_fn(Obj, <<"pgLeave">>, 1, fun(_, Args) ->
        ensure_pg_started(),
        Group = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        Pid = resolve_pg_pid(sunbeam_rt:arg_at(Args, 1)),
        ok = pg:leave(Group, Pid),
        undefined
    end),
    ?H:add_fn(Obj, <<"pgMembers">>, 1, fun(_, Args) ->
        ensure_pg_started(),
        Group = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        sunbeam_js:new_array(pg:get_members(Group))
    end),
    ?H:add_fn(Obj, <<"pgLocalMembers">>, 1, fun(_, Args) ->
        ensure_pg_started(),
        Group = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        sunbeam_js:new_array(pg:get_local_members(Group))
    end),
    ?H:add_fn(Obj, <<"pgBroadcast">>, 2, fun(_, Args) ->
        ensure_pg_started(),
        Group = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        Msg = sunbeam_rt:arg_at(Args, 1),
        Members = pg:get_members(Group),
        SelfNode = node(),
        WireMsg = lazy_wire_broadcast(Members, SelfNode, Msg),
        lists:foreach(
            fun(Pid) ->
                case node(Pid) =:= SelfNode of
                    true -> Pid ! {sunbeam_local, Msg};
                    false -> Pid ! {sunbeam_wire, WireMsg}
                end
            end,
            Members
        ),
        undefined
    end),
    ?H:add_fn(Obj, <<"rpc">>, 3, fun(_, Args) ->
        NodeAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 0)),
        ModAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 1)),
        FunAtom = ?H:to_atom(sunbeam_rt:arg_at(Args, 2)),
        JsArgs = case sunbeam_rt:arg_at(Args, 3) of
            undefined -> [];
            null -> [];
            {ts_arr, _} = Arr -> [?H:to_wire(E) || E <- sunbeam_js:array_to_list(Arr)];
            _ -> ?H:throw_error(<<"TypeError">>, <<"Cluster.rpc args must be an array">>)
        end,
        case rpc:call(NodeAtom, ModAtom, FunAtom, JsArgs) of
            {badrpc, Reason} ->
                ?H:throw_error(<<"Error">>,
                    <<"Cluster.rpc failed: ", (?H:format_reason(Reason))/binary>>);
            Res ->
                ?H:from_wire(Res)
        end
    end),
    Obj.

lazy_wire_broadcast(Members, SelfNode, Msg) ->
    case lists:any(fun(P) -> node(P) =/= SelfNode end, Members) of
        true -> ?H:to_wire(Msg);
        false -> undefined
    end.

js_broadcast_call(NameAtom, Msg, Timeout) ->
    AllNodes = [node() | nodes()],
    Caller = self(),
    Tag = make_ref(),
    SelfNode = node(),
    WireMsg = case nodes() of
        [] -> undefined;
        _ -> ?H:to_wire(Msg)
    end,
    sunbeam_rt:escape_req_arena(),
    lists:foreach(
        fun(TargetNode) ->
            spawn(fun() ->
                Res = case TargetNode =:= SelfNode of
                    true ->
                        try gen_server:call(NameAtom, {sunbeam_local, Msg}, Timeout) of
                            {sunbeam_local, R} -> {ok, R};
                            {sunbeam_wire, WR} -> {ok, ?H:from_wire(WR)};
                            RawR -> {ok, ?H:from_wire(RawR)}
                        catch
                            _:_ -> bad
                        end;
                    false ->
                        try gen_server:call({NameAtom, TargetNode}, {sunbeam_wire, WireMsg}, Timeout) of
                            {sunbeam_wire, WR} -> {ok, ?H:from_wire(WR)};
                            {sunbeam_local, R} -> {ok, R};
                            RawR -> {ok, ?H:from_wire(RawR)}
                        catch
                            _:_ -> bad
                        end
                end,
                Caller ! {sunbeam_bcast_call, Tag, TargetNode, Res}
            end)
        end,
        AllNodes
    ),
    Deadline = case Timeout of
        infinity -> infinity;
        Ms -> erlang:monotonic_time(millisecond) + Ms + 250
    end,
    {RepliesPairs, BadNodes} = collect_broadcast_calls(Tag, AllNodes, Deadline, [], []),
    sunbeam_js:new_object([
        {<<"replies">>, sunbeam_js:new_object(lists:reverse(RepliesPairs))},
        {<<"badNodes">>, sunbeam_js:new_array(lists:reverse(BadNodes))}
    ]).

collect_broadcast_calls(_Tag, [], _Deadline, Replies, Bad) ->
    {Replies, Bad};
collect_broadcast_calls(Tag, Remaining, Deadline, Replies, Bad) ->
    WaitMs = case Deadline of
        infinity -> infinity;
        D -> max(0, D - erlang:monotonic_time(millisecond))
    end,
    receive
        {sunbeam_bcast_call, Tag, NodeAtom, {ok, ReplyVal}} ->
            NodeBin = atom_to_binary(NodeAtom, utf8),
            collect_broadcast_calls(
                Tag, lists:delete(NodeAtom, Remaining), Deadline,
                [{NodeBin, ReplyVal} | Replies], Bad
            );
        {sunbeam_bcast_call, Tag, NodeAtom, bad} ->
            NodeBin = atom_to_binary(NodeAtom, utf8),
            collect_broadcast_calls(
                Tag, lists:delete(NodeAtom, Remaining), Deadline,
                Replies, [NodeBin | Bad]
            )
    after WaitMs ->
        TimedOut = [atom_to_binary(N, utf8) || N <- Remaining],
        {Replies, lists:reverse(TimedOut) ++ Bad}
    end.

resolve_pg_pid(undefined) -> self();
resolve_pg_pid(null) -> self();
resolve_pg_pid(Target) ->
    case ?H:resolve_pid(Target) of
        Pid when is_pid(Pid) -> Pid;
        _ -> ?H:throw_error(<<"TypeError">>, <<"Invalid Pid or ref for Cluster.pg operation">>)
    end.

ensure_pg_started() ->
    case whereis(pg) of
        undefined ->
            case pg:start(pg) of
                {ok, _Pid} -> ok;
                {error, {already_started, _Pid}} -> ok
            end;
        _Pid ->
            ok
    end.

%%====================================================================
%% Cluster.Strategy Factory
%%====================================================================

build_strategy_factory() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"Epmd">>, 1, fun(_, Args) ->
        Opts = sunbeam_rt:arg_at(Args, 0),
        Hosts = case ?H:opt(Opts, <<"hosts">>, undefined) of
            {ts_arr, _} = Arr -> sunbeam_js:new_array([?H:to_bin(H) || H <- sunbeam_js:array_to_list(Arr)]);
            _ -> sunbeam_js:new_array()
        end,
        Interval = max(50, ?H:opt_int(Opts, <<"pollingInterval">>, 1000)),
        make_strategy_config(<<"epmd">>, sunbeam_js:new_object([
            {<<"hosts">>, Hosts},
            {<<"pollingInterval">>, Interval}
        ]))
    end),
    ?H:add_fn(Obj, <<"LocalEpmd">>, 0, fun(_, Args) ->
        Opts = sunbeam_rt:arg_at(Args, 0),
        Prefix = ?H:opt_bin(Opts, <<"prefix">>, <<>>),
        Interval = max(50, ?H:opt_int(Opts, <<"pollingInterval">>, 500)),
        make_strategy_config(<<"local_epmd">>, sunbeam_js:new_object([
            {<<"prefix">>, Prefix},
            {<<"pollingInterval">>, Interval}
        ]))
    end),
    ?H:add_fn(Obj, <<"Gossip">>, 0, fun(_, Args) ->
        Opts = sunbeam_rt:arg_at(Args, 0),
        Port = ?H:opt_int(Opts, <<"port">>, 45892),
        MulticastAddr = ?H:opt_bin(Opts, <<"multicastAddr">>, <<"230.1.1.251">>),
        Secret = ?H:opt_bin(Opts, <<"secret">>, undefined),
        BroadcastOnly = ?H:opt_bool(Opts, <<"broadcastOnly">>, false),
        Interval = max(50, ?H:opt_int(Opts, <<"pollingInterval">>, 1000)),
        CfgPairs = [
            {<<"port">>, Port},
            {<<"multicastAddr">>, MulticastAddr},
            {<<"broadcastOnly">>, BroadcastOnly},
            {<<"pollingInterval">>, Interval}
        ] ++ case Secret of
            undefined -> [];
            S -> [{<<"secret">>, S}]
        end,
        make_strategy_config(<<"gossip">>, sunbeam_js:new_object(CfgPairs))
    end),
    ?H:add_fn(Obj, <<"Dns">>, 1, fun(_, Args) ->
        Opts = sunbeam_rt:arg_at(Args, 0),
        Query = ?H:opt_bin(Opts, <<"query">>, <<>>),
        NodeBasename = ?H:opt_bin(Opts, <<"nodeBasename">>, <<"app">>),
        Interval = max(100, ?H:opt_int(Opts, <<"pollingInterval">>, 5000)),
        make_strategy_config(<<"dns">>, sunbeam_js:new_object([
            {<<"query">>, Query},
            {<<"nodeBasename">>, NodeBasename},
            {<<"pollingInterval">>, Interval}
        ]))
    end),
    Obj.

make_strategy_config(StrategyBin, ConfigObj) ->
    sunbeam_js:new_object([
        {<<"strategy">>, StrategyBin},
        {<<"config">>, ConfigObj}
    ]).

%%====================================================================
%% Cluster.startLink & Cluster.childSpec
%%====================================================================

js_cluster_start_link(Opts) ->
    {RegSpec, NameVal, ParsedTopologies} = parse_cluster_opts(Opts),
    Res = case RegSpec of
        unnamed -> gen_server:start_link(?MODULE, {cluster_init, ParsedTopologies}, []);
        _ -> gen_server:start_link(RegSpec, ?MODULE, {cluster_init, ParsedTopologies}, [])
    end,
    case Res of
        {ok, Pid} ->
            case ?H:opt_bool(Opts, <<"unref">>, false) of
                true -> ?H:unref_process(Pid);
                false -> ?H:track_process(Pid)
            end,
            make_cluster_ref(Pid, NameVal);
        {error, Reason} ->
            ?H:throw_error(<<"Error">>,
                <<"Cluster.startLink failed: ", (?H:format_reason(Reason))/binary>>)
    end.

js_cluster_child_spec(Opts) ->
    SpecKey = erlang:unique_integer([positive]),
    ?H:put_meta({cluster_child_spec, SpecKey}, Opts),
    Id = case ?H:opt_bin(Opts, <<"id">>, undefined) of
        undefined ->
            case ?H:opt_bin(Opts, <<"name">>, undefined) of
                undefined -> <<"cluster_", (integer_to_binary(SpecKey))/binary>>;
                N -> N
            end;
        I -> I
    end,
    StartFn = ?H:make_fn(fun(_, _) ->
        js_cluster_start_link(Opts)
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
    ?H:put_meta({child_mfa, SpecKey}, {?MODULE, start_link_cluster_child, [SpecKey]}),
    SpecObj.

start_link_cluster_child(SpecKey) ->
    case ?H:get_meta({cluster_child_spec, SpecKey}) of
        undefined ->
            {error, {missing_cluster_spec, SpecKey}};
        Opts ->
            {RegSpec, _NameVal, ParsedTopologies} = parse_cluster_opts(Opts),
            Res = case RegSpec of
                unnamed -> gen_server:start_link(?MODULE, {cluster_init, ParsedTopologies}, []);
                _ -> gen_server:start_link(RegSpec, ?MODULE, {cluster_init, ParsedTopologies}, [])
            end,
            case Res of
                {ok, Pid} = Ok ->
                    ?H:track_process(Pid),
                    Ok;
                Other ->
                    Other
            end
    end.

parse_cluster_opts(Opts) ->
    NameBin = ?H:opt_bin(Opts, <<"name">>, undefined),
    RegSpec = case NameBin of
        undefined -> unnamed;
        _ -> {local, ?H:to_atom(NameBin)}
    end,
    ToposObj = ?H:opt(Opts, <<"topologies">>, undefined),
    Parsed = case sunbeam_js:is_object_like(ToposObj) of
        false ->
            [];
        true ->
            Keys = sunbeam_js:own_enumerable_keys(ToposObj),
            lists:filtermap(
                fun(TopoName) ->
                    Entry = sunbeam_js:get_prop(ToposObj, TopoName),
                    case parse_topology_entry(TopoName, Entry) of
                        {ok, T} -> {true, T};
                        error -> false
                    end
                end,
                Keys
            )
    end,
    {RegSpec, case NameBin of undefined -> null; _ -> NameBin end, Parsed}.

parse_topology_entry(TopoName, Entry) ->
    case sunbeam_js:is_object_like(Entry) of
        false ->
            error;
        true ->
            StrategyBin = ?H:opt_bin(Entry, <<"strategy">>, <<>>),
            CfgObj = ?H:opt(Entry, <<"config">>, Entry),
            case StrategyBin of
                <<"epmd">> ->
                    Hosts = case ?H:opt(CfgObj, <<"hosts">>, undefined) of
                        {ts_arr, _} = Arr -> [?H:to_atom(H) || H <- sunbeam_js:array_to_list(Arr)];
                        _ -> []
                    end,
                    Interval = max(50, ?H:opt_int(CfgObj, <<"pollingInterval">>, 1000)),
                    {ok, #{name => TopoName, strategy => epmd, hosts => Hosts, interval => Interval}};
                <<"local_epmd">> ->
                    Prefix = ?H:opt_bin(CfgObj, <<"prefix">>, <<>>),
                    Interval = max(50, ?H:opt_int(CfgObj, <<"pollingInterval">>, 500)),
                    {ok, #{name => TopoName, strategy => local_epmd, prefix => Prefix, interval => Interval}};
                <<"gossip">> ->
                    Port = ?H:opt_int(CfgObj, <<"port">>, 45892),
                    Mcast = ?H:opt_bin(CfgObj, <<"multicastAddr">>, <<"230.1.1.251">>),
                    Secret = ?H:opt_bin(CfgObj, <<"secret">>, undefined),
                    BroadcastOnly = ?H:opt_bool(CfgObj, <<"broadcastOnly">>, false),
                    Interval = max(50, ?H:opt_int(CfgObj, <<"pollingInterval">>, 1000)),
                    {ok, #{
                        name => TopoName,
                        strategy => gossip,
                        port => Port,
                        multicast_addr => Mcast,
                        secret => Secret,
                        broadcast_only => BroadcastOnly,
                        interval => Interval
                    }};
                <<"dns">> ->
                    Query = ?H:opt_bin(CfgObj, <<"query">>, <<>>),
                    Basename = ?H:opt_bin(CfgObj, <<"nodeBasename">>, <<"app">>),
                    Interval = max(100, ?H:opt_int(CfgObj, <<"pollingInterval">>, 5000)),
                    {ok, #{
                        name => TopoName,
                        strategy => dns,
                        query => Query,
                        basename => Basename,
                        interval => Interval
                    }};
                _ ->
                    error
            end
    end.

make_cluster_ref(Pid, NameVal) ->
    Obj = sunbeam_js:new_object([
        {<<"pid">>, Pid},
        {<<"name">>, NameVal}
    ]),
    ?H:add_fn(Obj, <<"stop">>, 0, fun(_, _) ->
        sunbeam_std_gen_server:stop_target(Pid, normal, 5000)
    end),
    ?H:add_fn(Obj, <<"alive">>, 0, fun(_, _) ->
        erlang:is_process_alive(Pid)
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

%%====================================================================
%% OTP gen_server Callbacks (Topology Discovery Engine)
%%====================================================================

init({cluster_init, Topologies}) ->
    ensure_pg_started(),
    {GossipSockets, Timers} = lists:foldl(
        fun(Topo = #{name := TName, strategy := Strat}, {SockAcc, TimerAcc}) ->
            SockAcc1 = case Strat of
                gossip ->
                    case open_gossip_socket(Topo) of
                        {ok, Sock} -> SockAcc#{TName => #{socket => Sock, config => Topo}};
                        error -> SockAcc
                    end;
                _ ->
                    SockAcc
            end,
            %% Run initial poll immediately (0ms) so tests & nodes connect promptly!
            TRef = erlang:send_after(0, self(), {poll_topology, Topo}),
            {SockAcc1, [TRef | TimerAcc]}
        end,
        {#{}, []},
        Topologies
    ),
    {ok, #cluster_state{
        topologies = Topologies,
        gossip_sockets = GossipSockets,
        timers = Timers
    }}.

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({poll_topology, Topo = #{interval := Interval}}, State = #cluster_state{gossip_sockets = Socks}) ->
    run_topology_poll(Topo, Socks),
    _TRef = erlang:send_after(Interval, self(), {poll_topology, Topo}),
    {noreply, State};
handle_info({udp, Sock, _Ip, _Port, Packet}, State = #cluster_state{gossip_sockets = Socks}) ->
    handle_gossip_packet(Sock, Packet, Socks),
    {noreply, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #cluster_state{gossip_sockets = Socks}) ->
    ?H:untrack_process(self()),
    maps:foreach(
        fun(_Name, #{socket := Sock}) ->
            try gen_udp:close(Sock) catch _:_ -> ok end
        end,
        Socks
    ),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%====================================================================
%% Strategy Poll Implementations
%%====================================================================

local_epmd_names(HostPart) when is_binary(HostPart) ->
    case net_adm:names(binary_to_list(HostPart)) of
        {ok, _} = Ok -> Ok;
        _ -> net_adm:names()
    end.

run_topology_poll(#{strategy := epmd, hosts := Hosts}, _Socks) ->
    Self = node(),
    lists:foreach(
        fun(Peer) when Peer =:= Self -> ok;
           (Peer) ->
               case lists:member(Peer, nodes()) of
                   true -> ok;
                   false -> _ = net_adm:ping(Peer), ok
               end
        end,
        Hosts
    );
run_topology_poll(#{strategy := local_epmd, prefix := Prefix}, _Socks) ->
    case erlang:is_alive() of
        false ->
            ok;
        true ->
            Self = node(),
            SelfBin = atom_to_binary(Self, utf8),
            HostPart = case binary:split(SelfBin, <<"@">>) of
                [_Name, H] -> H;
                _ -> <<"localhost">>
            end,
            case local_epmd_names(HostPart) of
                {ok, Names} ->
                    lists:foreach(
                        fun({NameStr, _Port}) ->
                            NameBin = unicode:characters_to_binary(NameStr),
                            MatchesPrefix = case Prefix of
                                <<>> -> true;
                                _ ->
                                    PreLen = byte_size(Prefix),
                                    byte_size(NameBin) >= PreLen andalso
                                        binary:part(NameBin, 0, PreLen) =:= Prefix
                            end,
                            case MatchesPrefix of
                                true ->
                                    Peer = binary_to_atom(<<NameBin/binary, "@", HostPart/binary>>, utf8),
                                    case Peer =:= Self orelse lists:member(Peer, nodes()) of
                                        true -> ok;
                                        false -> _ = net_adm:ping(Peer), ok
                                    end;
                                false ->
                                    ok
                            end
                        end,
                        Names
                    );
                {error, _} ->
                    ok
            end
    end;
run_topology_poll(#{strategy := gossip, name := TName, port := Port, multicast_addr := McastBin, secret := Secret, broadcast_only := BroadcastOnly}, Socks) ->
    case {erlang:is_alive(), maps:find(TName, Socks)} of
        {true, {ok, #{socket := Sock}}} ->
            Packet = encode_gossip_packet(atom_to_binary(node(), utf8), Secret),
            DestIp = case BroadcastOnly of
                true ->
                    {255, 255, 255, 255};
                false ->
                    case inet:parse_address(binary_to_list(McastBin)) of
                        {ok, Addr} -> Addr;
                        _ -> {255, 255, 255, 255}
                    end
            end,
            _ = gen_udp:send(Sock, DestIp, Port, Packet),
            %% Also send to loopback for single-host / CI environments where multicast may be filtered
            _ = gen_udp:send(Sock, {127, 0, 0, 1}, Port, Packet),
            ok;
        _ ->
            ok
    end;
run_topology_poll(#{strategy := dns, query := QueryBin, basename := BaseBin}, _Socks) ->
    case {erlang:is_alive(), QueryBin} of
        {true, <<>>} ->
            ok;
        {true, _} ->
            QueryStr = binary_to_list(QueryBin),
            AddrsA = safe_dns_lookup(QueryStr, a),
            AddrsAAAA = safe_dns_lookup(QueryStr, aaaa),
            Self = node(),
            lists:foreach(
                fun(Ip) ->
                    IpBin = list_to_binary(inet:ntoa(Ip)),
                    Peer = binary_to_atom(<<BaseBin/binary, "@", IpBin/binary>>, utf8),
                    case Peer =:= Self orelse lists:member(Peer, nodes()) of
                        true -> ok;
                        false -> _ = net_adm:ping(Peer), ok
                    end
                end,
                AddrsA ++ AddrsAAAA
            );
        _ ->
            ok
    end.

safe_dns_lookup(QueryStr, Type) ->
    try inet_res:lookup(QueryStr, in, Type, [], 2000) of
        L when is_list(L) -> L;
        _ -> []
    catch
        _:_ -> []
    end.

open_gossip_socket(#{port := Port, multicast_addr := McastBin, broadcast_only := BroadcastOnly}) ->
    BaseOpts = [binary, {active, true}, {reuseaddr, true}, {broadcast, true}],
    OptsWithMcast = case BroadcastOnly of
        true ->
            BaseOpts;
        false ->
            case inet:parse_address(binary_to_list(McastBin)) of
                {ok, {_, _, _, _} = McastIp} ->
                    BaseOpts ++ [{multicast_ttl, 1}, {multicast_loop, true}, {add_membership, {McastIp, {0, 0, 0, 0}}}];
                _ ->
                    BaseOpts
            end
    end,
    case gen_udp:open(Port, OptsWithMcast) of
        {ok, Sock} ->
            {ok, Sock};
        {error, _} ->
            %% Fallback without multicast membership (e.g. restricted container/CI network)
            case gen_udp:open(Port, BaseOpts) of
                {ok, Sock} -> {ok, Sock};
                {error, _} ->
                    %% Fallback to ephemeral port if port is busy
                    case gen_udp:open(0, BaseOpts) of
                        {ok, Sock} -> {ok, Sock};
                        {error, _} -> error
                    end
            end
    end.

encode_gossip_packet(NodeBin, undefined) ->
    <<?GOSSIP_PREFIX/binary, "0:", NodeBin/binary>>;
encode_gossip_packet(NodeBin, SecretBin) ->
    Sig = crypto:mac(hmac, sha256, SecretBin, NodeBin),
    <<?GOSSIP_PREFIX/binary, "1:", Sig:32/binary, NodeBin/binary>>.

handle_gossip_packet(Sock, Packet, Socks) ->
    Secret = find_gossip_secret(Sock, Socks),
    case decode_gossip_packet(Packet, Secret) of
        {ok, NodeBin} ->
            Peer = binary_to_atom(NodeBin, utf8),
            case Peer =:= node() orelse lists:member(Peer, nodes()) of
                true -> ok;
                false -> _ = net_adm:ping(Peer), ok
            end;
        error ->
            ok
    end.

find_gossip_secret(Sock, Socks) ->
    Found = maps:fold(
        fun(_Name, #{socket := S, config := #{secret := Sec}}, _Acc) when S =:= Sock -> Sec;
           (_, _, Acc) -> Acc
        end,
        undefined,
        Socks
    ),
    Found.

decode_gossip_packet(<<"SUNBEAM_GOSSIP:0:", NodeBin/binary>>, undefined) when byte_size(NodeBin) > 0 ->
    {ok, NodeBin};
decode_gossip_packet(<<"SUNBEAM_GOSSIP:1:", Sig:32/binary, NodeBin/binary>>, SecretBin)
        when is_binary(SecretBin), byte_size(NodeBin) > 0 ->
    Expected = crypto:mac(hmac, sha256, SecretBin, NodeBin),
    case crypto:hash_equals(Sig, Expected) of
        true -> {ok, NodeBin};
        false -> error
    end;
decode_gossip_packet(_, _) ->
    error.

%%====================================================================
%% Node Up / Down Event Subscriber Daemon
%%====================================================================

subscribe_node_event(Kind, CbFn) when is_tuple(CbFn), (element(1, CbFn) =:= ts_fn orelse element(1, CbFn) =:= ts_fast_fn) ->
    Pid = ensure_node_event_daemon(),
    SubId = erlang:unique_integer([positive]),
    Pid ! {subscribe, SubId, Kind, CbFn},
    ?H:make_fn(fun(_, _) ->
        Pid ! {unsubscribe, SubId},
        undefined
    end, <<"unsubscribe">>, 0);
subscribe_node_event(_, _) ->
    ?H:throw_error(<<"TypeError">>, <<"Cluster node event listener must be a function">>).

ensure_node_event_daemon() ->
    case whereis(sunbeam_cluster_events) of
        undefined ->
            Self = self(),
            Tag = make_ref(),
            Pid = spawn(fun() -> node_event_daemon_init(Self, Tag) end),
            receive
                {cluster_events_ready, Tag, ActualPid} -> ActualPid
            after 5000 ->
                Pid
            end;
        Pid ->
            Pid
    end.

node_event_daemon_init(Caller, Tag) ->
    try register(sunbeam_cluster_events, self()) of
        true ->
            _ = net_kernel:monitor_nodes(true),
            Caller ! {cluster_events_ready, Tag, self()},
            node_event_daemon_loop(#{})
    catch
        error:badarg ->
            Caller ! {cluster_events_ready, Tag, whereis(sunbeam_cluster_events)}
    end.

node_event_daemon_loop(Subs) ->
    sunbeam_gc:mark_quiescent(Subs),
    receive
        {subscribe, SubId, Kind, CbFn} ->
            sunbeam_gc:barrier(CbFn),
            node_event_daemon_loop(Subs#{SubId => {Kind, CbFn}});
        {unsubscribe, SubId} ->
            node_event_daemon_loop(maps:remove(SubId, Subs));
        {nodeup, Node} ->
            sunbeam_gc:mark_active(),
            dispatch_node_event(up, Node, Subs),
            node_event_daemon_loop(Subs);
        {nodedown, Node} ->
            sunbeam_gc:mark_active(),
            dispatch_node_event(down, Node, Subs),
            node_event_daemon_loop(Subs);
        _ ->
            node_event_daemon_loop(Subs)
    end.

dispatch_node_event(Kind, Node, Subs) ->
    NodeBin = atom_to_binary(Node, utf8),
    maps:foreach(
        fun(_SubId, {K, CbFn}) when K =:= Kind ->
                spawn(fun() ->
                    try sunbeam_rt:call(CbFn, undefined, [NodeBin])
                    catch _:_ -> ok
                    end
                end);
           (_, _) ->
                ok
        end,
        Subs
    ).
