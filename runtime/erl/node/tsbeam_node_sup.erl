%%%-------------------------------------------------------------------
%%% @doc Automatic OTP Supervisor (`one_for_one`) for tsbeam Node.js
%%% stdlib servers (`http`, `https`, `net`, `tls`, `dgram`).
%%%
%%% Every `http.createServer().listen(...)`, `net.createServer().listen(...)`,
%%% and `dgram.createSocket().bind(...)` automatically runs under this real
%%% OTP `-behaviour(supervisor)` tree with multi-acceptor pools and atomic
%%% observability counters — zero OTP boilerplate required in user TypeScript!
%%% @end
%%%-------------------------------------------------------------------
-module(tsbeam_node_sup).
-behaviour(supervisor).

-export([
    ensure_started/0,
    start_link/0,
    init/1,
    acceptor_count/0,
    start_lsock_holder/1,
    start_acceptor_pool/3,
    stop_pool/1,
    start_worker/2,
    stop_child/1,
    %% Internal OTP MFA entry points
    start_proc_link/1,
    lsock_holder_loop/1,
    %% Atomic observability counters
    inc_requests_served/0,
    inc_crashes_isolated/0,
    inc_supervised_servers/0,
    dec_supervised_servers/0,
    inc_connections_served/0,
    stats/0,
    reset_stats/0
]).

-define(SUP_NAME, tsbeam_node_sup).
-define(STATS_PT_KEY, tsbeam_node_sup_stats_atomics).

%%====================================================================
%% Supervisor Lifecycle
%%====================================================================

ensure_started() ->
    _ = stats_atomics(),
    case whereis(?SUP_NAME) of
        Pid when is_pid(Pid) ->
            {ok, Pid};
        undefined ->
            %% Spawn an unlinked launcher so the supervisor survives even if
            %% the calling process is a short-lived worker or async_spawn task.
            Self = self(),
            Tag = make_ref(),
            spawn(fun() ->
                Res = case start_link() of
                    {ok, SupPid} ->
                        unlink(SupPid),
                        {ok, SupPid};
                    {error, {already_started, SupPid}} ->
                        {ok, SupPid};
                    Other ->
                        Other
                end,
                Self ! {Tag, Res}
            end),
            receive
                {Tag, Result} -> Result
            after 5000 ->
                {error, timeout}
            end
    end.

start_link() ->
    supervisor:start_link({local, ?SUP_NAME}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy => one_for_one,
        intensity => 200,
        period => 10
    },
    {ok, {SupFlags, []}}.

%%====================================================================
%% Supervised Acceptor Pools & Workers
%%====================================================================

acceptor_count() ->
    min(max(1, erlang:system_info(schedulers_online)), 32).

%% @doc Start a supervised holder process that owns the listen socket so
%% individual acceptor restarts never close the listening socket.
start_lsock_holder(CloseFun) ->
    {ok, _} = ensure_started(),
    ChildId = {lsock_holder, erlang:unique_integer([positive])},
    ChildSpec = #{
        id => ChildId,
        start => {?MODULE, start_proc_link, [fun() -> lsock_holder_loop(CloseFun) end]},
        restart => temporary,
        shutdown => 2000,
        type => worker,
        modules => [?MODULE]
    },
    case supervisor:start_child(?SUP_NAME, ChildSpec) of
        {ok, Pid} -> {ok, ChildId, Pid};
        {ok, Pid, _} -> {ok, ChildId, Pid};
        Err -> Err
    end.

lsock_holder_loop(CloseFun) ->
    receive
        close ->
            try CloseFun() catch _:_ -> ok end,
            ok;
        stop ->
            ok
    end.

%% @doc Start Count transient acceptors under tsbeam_node_sup.
%% If an acceptor crashes unexpectedly while the listen socket is open,
%% OTP's one_for_one supervisor automatically restarts it. When the listen
%% socket closes, the acceptor exits normally and is not restarted.
start_acceptor_pool(PoolTag, Count, AcceptFun) ->
    {ok, _} = ensure_started(),
    inc_supervised_servers(),
    PoolRef = erlang:unique_integer([positive]),
    lists:foldl(fun(Idx, Acc) ->
        ChildId = {acceptor, PoolTag, PoolRef, Idx},
        ChildSpec = #{
            id => ChildId,
            start => {?MODULE, start_proc_link, [AcceptFun]},
            restart => transient,
            shutdown => 2000,
            type => worker,
            modules => [?MODULE]
        },
        case supervisor:start_child(?SUP_NAME, ChildSpec) of
            {ok, _Pid} -> [ChildId | Acc];
            {ok, _Pid, _} -> [ChildId | Acc];
            _ -> Acc
        end
    end, [], lists:seq(1, max(1, Count))).

stop_pool(ChildIds) when is_list(ChildIds) ->
    dec_supervised_servers(),
    lists:foreach(fun stop_child/1, ChildIds),
    ok;
stop_pool(_) ->
    ok.

start_worker(WorkerTag, Fun) ->
    {ok, _} = ensure_started(),
    ChildId = {worker, WorkerTag, erlang:unique_integer([positive])},
    ChildSpec = #{
        id => ChildId,
        start => {?MODULE, start_proc_link, [Fun]},
        restart => temporary,
        shutdown => 2000,
        type => worker,
        modules => [?MODULE]
    },
    case supervisor:start_child(?SUP_NAME, ChildSpec) of
        {ok, Pid} -> {ok, ChildId, Pid};
        {ok, Pid, _} -> {ok, ChildId, Pid};
        Err -> Err
    end.

stop_child(undefined) ->
    ok;
stop_child(ChildId) ->
    case whereis(?SUP_NAME) of
        undefined ->
            ok;
        _ ->
            try supervisor:terminate_child(?SUP_NAME, ChildId) catch _:_ -> ok end,
            try supervisor:delete_child(?SUP_NAME, ChildId) catch _:_ -> ok end,
            ok
    end.

start_proc_link(Fun) ->
    Pid = spawn_link(Fun),
    {ok, Pid}.

%%====================================================================
%% Lock-Free Atomic Observability Counters
%%====================================================================

stats_atomics() ->
    case persistent_term:get(?STATS_PT_KEY, undefined) of
        undefined ->
            Ref = atomics:new(4, [{signed, false}]),
            persistent_term:put(?STATS_PT_KEY, Ref),
            Ref;
        Ref ->
            Ref
    end.

inc_requests_served() ->
    atomics:add(stats_atomics(), 1, 1).

inc_crashes_isolated() ->
    atomics:add(stats_atomics(), 2, 1).

inc_supervised_servers() ->
    atomics:add(stats_atomics(), 3, 1).

dec_supervised_servers() ->
    dec_supervised_servers_loop(stats_atomics()).

dec_supervised_servers_loop(Ref) ->
    case atomics:get(Ref, 3) of
        0 ->
            ok;
        N ->
            case atomics:compare_exchange(Ref, 3, N, N - 1) of
                ok -> ok;
                _ -> dec_supervised_servers_loop(Ref)
            end
    end.

inc_connections_served() ->
    atomics:add(stats_atomics(), 4, 1).

stats() ->
    Ref = stats_atomics(),
    #{
        requests_served => atomics:get(Ref, 1),
        crashes_isolated => atomics:get(Ref, 2),
        supervised_servers => atomics:get(Ref, 3),
        connections_served => atomics:get(Ref, 4)
    }.

reset_stats() ->
    Ref = stats_atomics(),
    atomics:put(Ref, 1, 0),
    atomics:put(Ref, 2, 0),
    atomics:put(Ref, 3, 0),
    atomics:put(Ref, 4, 0),
    ok.
