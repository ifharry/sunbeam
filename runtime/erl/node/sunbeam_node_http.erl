%%%-------------------------------------------------------------------
%%% @doc Node.js `http`, `https`, `http2`, and global Web Fetch API
%%% (`Headers`, `Request`, `Response`, `FormData`, `fetch`) backed by
%%% real Erlang/OTP `gen_tcp` and `ssl`.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_http).

-export([
    http_exports/0,
    https_exports/0,
    http2_exports/0,
    headers_ctor/0,
    request_ctor/0,
    response_ctor/0,
    form_data_ctor/0,
    fetch_fn/0
]).

-define(H, sunbeam_node_helpers).
-define(EV, sunbeam_node_events).
-define(MAX_REDIRECTS, 20).

%%====================================================================
%% 1. Module Exports (`http`, `https`, `http2`)
%%====================================================================

http_exports() ->
    ServerCtor = http_server_ctor(false),
    InMsgCtor = incoming_message_ctor(),
    SrvResCtor = server_response_ctor(),
    CliReqCtor = client_request_ctor(),
    AgentCtor = agent_ctor(),
    GlobalAgent = ?H:construct(AgentCtor, []),
    ?H:make_module([
        {<<"Server">>, ServerCtor},
        {<<"IncomingMessage">>, InMsgCtor},
        {<<"ServerResponse">>, SrvResCtor},
        {<<"ClientRequest">>, CliReqCtor},
        {<<"Agent">>, AgentCtor},
        {<<"globalAgent">>, GlobalAgent},
        {<<"STATUS_CODES">>, status_codes_obj()},
        {<<"METHODS">>, methods_arr()},
        {<<"createServer">>, ?H:fn(fun(_This, Args) ->
            ?H:construct(ServerCtor, Args)
        end, <<"createServer">>, 2)},
        {<<"request">>, ?H:fn(fun(_This, Args) ->
            do_http_request(false, Args)
        end, <<"request">>, 3)},
        {<<"get">>, ?H:fn(fun(_This, Args) ->
            do_http_get(false, Args)
        end, <<"get">>, 3)},
        {<<"sendWebResponse">>, ?H:fn(fun(_This, Args) ->
            do_send_web_response(?H:arg(Args, 0), ?H:arg(Args, 1), ?H:arg(Args, 2))
        end, <<"sendWebResponse">>, 3)},
        {<<"maxHeaderSize">>, 16384}
    ]).

https_exports() ->
    _ = application:ensure_all_started(ssl),
    ServerCtor = http_server_ctor(true),
    AgentCtor = agent_ctor(),
    GlobalAgent = ?H:construct(AgentCtor, []),
    ?H:make_module([
        {<<"Server">>, ServerCtor},
        {<<"Agent">>, AgentCtor},
        {<<"globalAgent">>, GlobalAgent},
        {<<"createServer">>, ?H:fn(fun(_This, Args) ->
            ?H:construct(ServerCtor, Args)
        end, <<"createServer">>, 2)},
        {<<"request">>, ?H:fn(fun(_This, Args) ->
            do_http_request(true, Args)
        end, <<"request">>, 3)},
        {<<"get">>, ?H:fn(fun(_This, Args) ->
            do_http_get(true, Args)
        end, <<"get">>, 3)}
    ]).

http2_exports() ->
    Consts = ?H:new_obj([
        {<<"HTTP2_HEADER_STATUS">>, <<":status">>},
        {<<"HTTP2_HEADER_METHOD">>, <<":method">>},
        {<<"HTTP2_HEADER_AUTHORITY">>, <<":authority">>},
        {<<"HTTP2_HEADER_SCHEME">>, <<":scheme">>},
        {<<"HTTP2_HEADER_PATH">>, <<":path">>},
        {<<"HTTP2_HEADER_CONTENT_TYPE">>, <<"content-type">>},
        {<<"HTTP2_HEADER_CONTENT_LENGTH">>, <<"content-length">>},
        {<<"HTTP_STATUS_OK">>, 200},
        {<<"HTTP_STATUS_CREATED">>, 201},
        {<<"HTTP_STATUS_NO_CONTENT">>, 204},
        {<<"HTTP_STATUS_BAD_REQUEST">>, 400},
        {<<"HTTP_STATUS_NOT_FOUND">>, 404},
        {<<"HTTP_STATUS_INTERNAL_SERVER_ERROR">>, 500},
        {<<"NGHTTP2_NO_ERROR">>, 0},
        {<<"NGHTTP2_PROTOCOL_ERROR">>, 1},
        {<<"NGHTTP2_INTERNAL_ERROR">>, 2},
        {<<"NGHTTP2_CANCEL">>, 8}
    ]),
    ?H:make_module([
        {<<"constants">>, Consts},
        {<<"createServer">>, ?H:fn(fun(_This, Args) ->
            ?H:construct(http_server_ctor(false), Args)
        end, <<"createServer">>, 2)},
        {<<"createSecureServer">>, ?H:fn(fun(_This, Args) ->
            ?H:construct(http_server_ctor(true), Args)
        end, <<"createSecureServer">>, 2)},
        {<<"connect">>, ?H:fn(fun(_This, Args) ->
            Authority = ?H:to_bin(?H:arg(Args, 0, <<"http://localhost">>)),
            Sess = ?H:new_obj([{<<"destroyed">>, false}, {<<"closed">>, false}]),
            ?EV:attach_emitter_methods(Sess),
            ?H:set(Sess, <<"request">>, ?H:fn(fun(_S, RArgs) ->
                Hdrs = ?H:arg(RArgs, 0),
                Path = case ?H:is_nullish(Hdrs) of
                    true -> <<"/">>;
                    false -> ?H:to_bin(?H:get(Hdrs, <<":path">>, <<"/">>))
                end,
                Method = case ?H:is_nullish(Hdrs) of
                    true -> <<"GET">>;
                    false -> ?H:to_bin(?H:get(Hdrs, <<":method">>, <<"GET">>))
                end,
                Url = <<Authority/binary, Path/binary>>,
                Opts = ?H:new_obj([{<<"method">>, Method}]),
                do_http_request(false, [Url, Opts])
            end, <<"request">>, 2)),
            ?H:set(Sess, <<"close">>, ?H:fn(fun(S, CArgs) ->
                ?H:set(S, <<"closed">>, true),
                Cb = ?H:arg(CArgs, 0),
                case ?H:is_callable(Cb) of
                    true -> ?H:next_tick(fun() -> ?H:call(Cb, S, []) end);
                    false -> ok
                end,
                ?EV:emit(S, <<"close">>, []),
                undefined
            end, <<"close">>, 1)),
            ?H:set(Sess, <<"destroy">>, ?H:fn(fun(S, _) ->
                ?H:set(S, <<"destroyed">>, true),
                ?H:set(S, <<"closed">>, true),
                ?EV:emit(S, <<"close">>, []),
                undefined
            end, <<"destroy">>, 1)),
            ?H:next_tick(fun() -> ?EV:emit(Sess, <<"connect">>, [Sess]) end),
            Sess
        end, <<"connect">>, 3)},
        {<<"getDefaultSettings">>, ?H:fn(fun(_, _) ->
            ?H:new_obj([
                {<<"headerTableSize">>, 4096},
                {<<"enablePush">>, true},
                {<<"initialWindowSize">>, 65535},
                {<<"maxFrameSize">>, 16384},
                {<<"maxConcurrentStreams">>, 100}
            ])
        end, <<"getDefaultSettings">>, 0)}
    ]).

agent_ctor() ->
    case ?H:state_get(ctor_http_agent) of
        undefined ->
            Ctor = ?H:ctor(<<"Agent">>, fun(This, Args) ->
                case sunbeam_js:instanceof(This, agent_ctor()) of
                    false ->
                        ?H:construct(agent_ctor(), Args);
                    true ->
                        Opts = ?H:arg(Args, 0),
                        KeepAlive = case ?H:is_nullish(Opts) of
                            true -> false;
                            false -> ?H:to_bool(?H:get(Opts, <<"keepAlive">>, false))
                        end,
                        MaxSockets = case ?H:is_nullish(Opts) of
                            true -> 256;
                            false -> ?H:to_int(?H:get(Opts, <<"maxSockets">>), 256)
                        end,
                        ?H:set(This, <<"keepAlive">>, KeepAlive),
                        ?H:set(This, <<"maxSockets">>, MaxSockets),
                        ?H:set(This, <<"sockets">>, ?H:new_obj([])),
                        ?H:set(This, <<"freeSockets">>, ?H:new_obj([])),
                        ?H:set(This, <<"requests">>, ?H:new_obj([])),
                        This
                end
            end, undefined),
            ?H:method(Ctor, <<"destroy">>, fun(_This, _Args) -> undefined end),
            ?H:state_put(ctor_http_agent, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

%%====================================================================
%% 2. HTTP / HTTPS Server
%%====================================================================

http_server_ctor(IsTls) ->
    Key = case IsTls of true -> ctor_https_server; false -> ctor_http_server end,
    case ?H:state_get(Key) of
        undefined ->
            EE = ?EV:event_emitter_ctor(),
            Ctor = ?H:ctor(<<"Server">>, fun(This, Args) ->
                case sunbeam_js:instanceof(This, http_server_ctor(IsTls)) of
                    false ->
                        ?H:construct(http_server_ctor(IsTls), Args);
                    true ->
                        ?EV:init_emitter(This),
                        A0 = ?H:arg(Args, 0),
                        A1 = ?H:arg(Args, 1),
                        {Opts, ReqListener} = case ?H:is_callable(A0) of
                            true -> {undefined, A0};
                            false ->
                                L = case ?H:is_callable(A1) of true -> A1; false -> undefined end,
                                {A0, L}
                        end,
                        HandleId = {http_server, erlang:unique_integer([positive])},
                        ?H:obj_state_put(http_server, This, #{
                            handle_id => HandleId,
                            is_tls => IsTls,
                            tls_opts => Opts,
                            lsock => undefined,
                            listening => false,
                            refed => false,
                            wants_ref => true,
                            address => null
                        }),
                        ?H:set(This, <<"listening">>, false),
                        ?H:set(This, <<"timeout">>, 0),
                        ?H:set(This, <<"keepAliveTimeout">>, 5000),
                        case ReqListener of
                            undefined -> ok;
                            Fn -> ?EV:add_listener(This, <<"request">>, Fn)
                        end,
                        This
                end
            end, EE),
            ?H:method(Ctor, <<"listen">>, fun http_server_listen/2),
            ?H:method(Ctor, <<"close">>, fun http_server_close/2),
            ?H:method(Ctor, <<"closeAllConnections">>, fun(_This, _Args) -> undefined end),
            ?H:method(Ctor, <<"address">>, fun(This, _Args) ->
                St = ?H:obj_state_get(http_server, This, #{}),
                maps:get(address, St, null)
            end),
            ?H:method(Ctor, <<"ref">>, fun(This, _Args) ->
                St = ?H:obj_state_get(http_server, This, #{}),
                case {maps:get(listening, St, false), maps:get(refed, St, false)} of
                    {true, false} ->
                        ?H:event_loop_ref(maps:get(handle_id, St)),
                        case maps:get(address, St, null) of
        {ts_obj, _} = AddrObj ->
            case ?H:get(AddrObj, <<"port">>) of
                BoundPort when is_integer(BoundPort) ->
                    http_pool_close_port(BoundPort);
                _ -> ok
            end;
        _ -> ok
    end,
    ?H:obj_state_put(http_server, This, St#{refed => true, wants_ref => true});
                    _ ->
                        case maps:get(address, St, null) of
        {ts_obj, _} = AddrObj ->
            case ?H:get(AddrObj, <<"port">>) of
                BoundPort when is_integer(BoundPort) ->
                    http_pool_close_port(BoundPort);
                _ -> ok
            end;
        _ -> ok
    end,
    ?H:obj_state_put(http_server, This, St#{wants_ref => true})
                end,
                This
            end),
            ?H:method(Ctor, <<"unref">>, fun(This, _Args) ->
                St = ?H:obj_state_get(http_server, This, #{}),
                case maps:get(active_guard, St, undefined) of
                    undefined -> ok;
                    AG -> atomics:put(AG, 1, 1)
                end,
                case maps:get(refed, St, false) of
                    true ->
                        ?H:event_loop_unref(maps:get(handle_id, St)),
                        case maps:get(address, St, null) of
        {ts_obj, _} = AddrObj ->
            case ?H:get(AddrObj, <<"port">>) of
                BoundPort when is_integer(BoundPort) ->
                    http_pool_close_port(BoundPort);
                _ -> ok
            end;
        _ -> ok
    end,
    ?H:obj_state_put(http_server, This, St#{refed => false, wants_ref => false});
                    false ->
                        case maps:get(address, St, null) of
        {ts_obj, _} = AddrObj ->
            case ?H:get(AddrObj, <<"port">>) of
                BoundPort when is_integer(BoundPort) ->
                    http_pool_close_port(BoundPort);
                _ -> ok
            end;
        _ -> ok
    end,
    ?H:obj_state_put(http_server, This, St#{wants_ref => false})
                end,
                This
            end),
            ?H:method(Ctor, <<"setTimeout">>, fun(This, Args) ->
                Ms = ?H:to_int(?H:arg(Args, 0), 0),
                Cb = ?H:arg(Args, 1),
                ?H:set(This, <<"timeout">>, Ms),
                case ?H:is_callable(Cb) of
                    true -> ?EV:add_listener(This, <<"timeout">>, Cb);
                    false -> ok
                end,
                This
            end),
            ?H:state_put(Key, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

http_server_listen(This, Args) ->
    {Port, Host, Backlog, Cb} = parse_listen_args(Args),
    case ?H:is_callable(Cb) of
        true -> ?H:call_method(This, <<"once">>, [<<"listening">>, Cb]);
        false -> ok
    end,
    St = ?H:obj_state_get(http_server, This),
    IsTls = maps:get(is_tls, St, false),
    HandleId = maps:get(handle_id, St),
    BaseOpts = [binary, {packet, raw}, {active, false}, {reuseaddr, true}, {nodelay, true}, {exit_on_close, false}, {backlog, max(Backlog, 1024)}],
    IpOpts0 = case parse_bind_ip(Host) of
        undefined -> BaseOpts;
        {ipv4, Ip} -> [{ip, Ip}, inet | BaseOpts];
        {ipv6, Ip} -> [{ip, Ip}, inet6 | BaseOpts]
    end,
    IpOpts = case os:getenv("SUNBEAM_INET_BACKEND") of
        "socket" -> [{inet_backend, socket} | IpOpts0];
        _ -> IpOpts0
    end,
    {ListenRes, TlsMode} = case IsTls of
        false ->
            {gen_tcp:listen(Port, IpOpts), plain};
        true ->
            case try_build_nif_tls_ctx(maps:get(tls_opts, St, undefined)) of
                {ok, TlsCtx} ->
                    {gen_tcp:listen(Port, IpOpts), {nif_tls, TlsCtx}};
                fallback ->
                    _ = application:ensure_all_started(ssl),
                    TlsOpts = build_tls_server_opts(maps:get(tls_opts, St, undefined)),
                    {ssl:listen(Port, IpOpts ++ TlsOpts), erl_ssl}
            end
    end,
    case ListenRes of
        {ok, LSock} ->
            {ok, {BoundIp, BoundPort}} = case TlsMode of
                erl_ssl -> ssl:sockname(LSock);
                _ -> inet:sockname(LSock)
            end,
            AddrObj = make_address_obj(BoundIp, BoundPort),
            %% Pre-warm shared HTTP/Buffer prototypes BEFORE marking server started
            %% so they stay < POST_INIT_REF_BASE and remain eligible for PT promotion!
            _ = incoming_message_proto(),
            _ = server_response_proto(),
            _ = http_socket_proto(),
            _ = sunbeam_node_buffer:buffer_ctor(),
            sunbeam_rt:mark_server_started(),
            CloseFun = case TlsMode of
                erl_ssl -> fun() -> ssl:close(LSock) end;
                _ -> fun() -> gen_tcp:close(LSock) end
            end,
            {ok, HolderChildId, HolderPid} = sunbeam_node_sup:start_lsock_holder(CloseFun),
            case TlsMode of
                erl_ssl -> _ = ssl:controlling_process(LSock, HolderPid);
                _ -> _ = gen_tcp:controlling_process(LSock, HolderPid)
            end,
            AcceptorCnt = case TlsMode of
                erl_ssl -> min(sunbeam_node_sup:acceptor_count(), 4);
                _ -> sunbeam_node_sup:acceptor_count()
            end,
            ActiveGuard = atomics:new(1, [{signed, false}]),
            ShouldRef = maps:get(wants_ref, St, true),
            case ShouldRef of
                true -> ?H:event_loop_ref(HandleId);
                false -> atomics:put(ActiveGuard, 1, 1)
            end,
            AcceptorChildren = sunbeam_node_sup:start_acceptor_pool(
                http,
                AcceptorCnt,
                fun() -> http_accept_loop(LSock, This, TlsMode, ActiveGuard) end
            ),
            case maps:get(address, St, null) of
                {ts_obj, _} = OldAddrObj ->
                    case ?H:get(OldAddrObj, <<"port">>) of
                        OldPort when is_integer(OldPort) ->
                            http_pool_close_port(OldPort);
                        _ -> ok
                    end;
                _ -> ok
            end,
            case maps:get(upgrade_disp_pid, St, undefined) of
                DPid when is_pid(DPid) -> DPid ! stop;
                _ -> ok
            end,
            ?H:obj_state_put(http_server, This, St#{
                lsock => LSock,
                tls_mode => TlsMode,
                holder_child => HolderChildId,
                holder_pid => HolderPid,
                acceptor_children => AcceptorChildren,
                active_guard => ActiveGuard,
                upgrade_disp_pid => sunbeam_node_net:start_upgrade_dispatcher(),
                listening => true,
                refed => ShouldRef,
                address => AddrObj
            }),
            ?H:set(This, <<"listening">>, true),
            %% Defer 'listening' by 1ms so async callers (`const s = app.listen(..., () => resolve(s))`)
            %% finish unwinding and binding `s` before the callback runs on the event loop.
            _ = sunbeam_event_loop:set_timeout(fun() -> ?EV:emit(This, <<"listening">>, []) end, 1),
            This;
        {error, Reason} ->
            Err = ?H:make_sys_error(?H:posix_code(Reason), <<"listen">>, undefined, ?H:posix_message(Reason)),
            ?H:post_callback(fun() -> ?EV:emit(This, <<"error">>, [Err]) end),
            This
    end.

http_server_close(This, Args) ->
    Cb = ?H:arg(Args, 0),
    case ?H:is_callable(Cb) of
        true -> ?H:call_method(This, <<"once">>, [<<"close">>, Cb]);
        false -> ok
    end,
    St = ?H:obj_state_get(http_server, This, #{}),
    case maps:get(active_guard, St, undefined) of
        undefined -> ok;
        AG -> atomics:put(AG, 1, 1)
    end,
    case erlang:get(sunbeam_http_req_active) of
        false ->
            sunbeam_event_loop:enter_active_proc(),
            erlang:put(sunbeam_http_req_active, true);
        _ -> ok
    end,
    TlsMode = maps:get(tls_mode, St, plain),
    case maps:get(lsock, St, undefined) of
        undefined -> ok;
        LSock ->
            try
                case TlsMode of
                    erl_ssl -> ssl:close(LSock);
                    _ -> gen_tcp:close(LSock)
                end
            catch _:_ -> ok
            end
    end,
    case maps:get(holder_pid, St, undefined) of
        HPid when is_pid(HPid) -> HPid ! stop;
        _ -> ok
    end,
    sunbeam_node_sup:stop_child(maps:get(holder_child, St, undefined)),
    case maps:get(acceptor_children, St, undefined) of
        Children when is_list(Children) -> sunbeam_node_sup:stop_pool(Children);
        _ -> ok
    end,
    case maps:get(refed, St, false) of
        true -> ?H:event_loop_unref(maps:get(handle_id, St));
        false -> ok
    end,
    case maps:get(address, St, null) of
        {ts_obj, _} = AddrObj ->
            case ?H:get(AddrObj, <<"port">>) of
                BoundPort when is_integer(BoundPort) ->
                    http_pool_close_port(BoundPort);
                _ -> ok
            end;
        _ -> ok
    end,
    case maps:get(upgrade_disp_pid, St, undefined) of
        DPid when is_pid(DPid) -> DPid ! stop;
        _ -> ok
    end,
    ?H:obj_state_put(http_server, This, St#{
        lsock => undefined,
        holder_child => undefined,
        holder_pid => undefined,
        acceptor_children => undefined,
        upgrade_disp_pid => undefined,
        listening => false,
        refed => false,
        address => null
    }),
    ?H:set(This, <<"listening">>, false),
    ?H:post_callback(fun() -> ?EV:emit(This, <<"close">>, []) end),
    This.

http_accept_loop(LSock, ServerObj, plain, ActiveGuard) ->
    case gen_tcp:accept(LSock) of
        {ok, CSock} ->
            Worker = spawn_opt(fun() ->
                receive go -> handle_http_conn(CSock, gen_tcp, ServerObj, ActiveGuard) end
            end, [{min_heap_size, 4096}]),
            case gen_tcp:controlling_process(CSock, Worker) of
                ok -> Worker ! go;
                {error, _} -> try gen_tcp:close(CSock) catch _:_ -> ok end
            end,
            http_accept_loop(LSock, ServerObj, plain, ActiveGuard);
        {error, _} ->
            ok
    end;
http_accept_loop(LSock, ServerObj, {nif_tls, TlsCtx} = Mode, ActiveGuard) ->
    case gen_tcp:accept(LSock) of
        {ok, CSock} ->
            Worker = spawn_opt(fun() ->
                receive
                    go ->
                        case sunbeam_nif:tls_new(TlsCtx) of
                            {ok, SslRes} ->
                                handle_http_conn(CSock, {nif_tls, SslRes}, ServerObj, ActiveGuard);
                            {error, _} ->
                                try gen_tcp:close(CSock) catch _:_ -> ok end
                        end
                end
            end, [{min_heap_size, 4096}]),
            case gen_tcp:controlling_process(CSock, Worker) of
                ok -> Worker ! go;
                {error, _} -> try gen_tcp:close(CSock) catch _:_ -> ok end
            end,
            http_accept_loop(LSock, ServerObj, Mode, ActiveGuard);
        {error, _} ->
            ok
    end;
http_accept_loop(LSock, ServerObj, erl_ssl, ActiveGuard) ->
    case ssl:transport_accept(LSock) of
        {ok, CSock} ->
            Worker = spawn_opt(fun() ->
                receive
                    go ->
                        case ssl:handshake(CSock, 10000) of
                            {ok, ReadySock} ->
                                handle_http_conn(ReadySock, ssl, ServerObj, ActiveGuard);
                            {error, _} ->
                                try ssl:close(CSock) catch _:_ -> ok end
                        end
                end
            end, [{min_heap_size, 4096}]),
            case ssl:controlling_process(CSock, Worker) of
                ok -> Worker ! go;
                {error, _} -> try ssl:close(CSock) catch _:_ -> ok end
            end,
            http_accept_loop(LSock, ServerObj, erl_ssl, ActiveGuard);
        {error, _} ->
            ok
    end.

handle_http_conn(Sock, Transport, ServerObj, ActiveGuard) ->
    SockInfo = make_http_socket_info(Sock, Transport, self()),
    ConnFd = case ?H:nif_loaded() of
        true when Transport =:= gen_tcp ->
            case (try inet:getfd(Sock) catch _:_ -> error end) of
                {ok, F} when is_integer(F), F >= 0 -> F;
                _ -> undefined
            end;
        true when is_tuple(Transport), element(1, Transport) =:= nif_tls ->
            case (try inet:getfd(Sock) catch _:_ -> error end) of
                {ok, F} when is_integer(F), F >= 0 -> F;
                _ -> undefined
            end;
        _ ->
            undefined
    end,
    erlang:put(sunbeam_http_conn_fd, ConnFd),
    erlang:put(sunbeam_http_req_active, false),
    erlang:put(sunbeam_http_local_ticks, []),
    arm_http_active(Transport, Sock),
    handle_http_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, <<>>, 30000, false).

arm_http_active(gen_tcp, Sock) ->
    try inet:setopts(Sock, [{active, 100}]) catch _:_ -> ok end;
arm_http_active({nif_tls, _}, Sock) ->
    try inet:setopts(Sock, [{active, 100}]) catch _:_ -> ok end;
arm_http_active(ssl, _Sock) ->
    ok.

disarm_and_drain_upgrade(_Sock, ssl, HeadBin) ->
    HeadBin;
disarm_and_drain_upgrade(Sock, Transport, HeadBin) ->
    try inet:setopts(Sock, [{active, false}]) catch _:_ -> ok end,
    drain_upgrade_mailbox(Sock, Transport, HeadBin).

drain_upgrade_mailbox(Sock, Transport, Acc) ->
    receive
        {tcp, Sock, Extra} ->
            Acc1 = case Transport of
                {nif_tls, SslRes} ->
                    case sunbeam_nif:tls_feed_and_read(SslRes, Extra) of
                        {ok, Plain, CipherOut, _} ->
                            case CipherOut of <<>> -> ok; _ -> _ = gen_tcp:send(Sock, CipherOut) end,
                            <<Acc/binary, Plain/binary>>;
                        {closed, Plain, CipherOut} ->
                            case CipherOut of <<>> -> ok; _ -> _ = gen_tcp:send(Sock, CipherOut) end,
                            <<Acc/binary, Plain/binary>>;
                        _ ->
                            Acc
                    end;
                _ ->
                    <<Acc/binary, Extra/binary>>
            end,
            drain_upgrade_mailbox(Sock, Transport, Acc1);
        {tcp_passive, Sock} ->
            drain_upgrade_mailbox(Sock, Transport, Acc)
    after 0 ->
        Acc
    end.

handle_http_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, InitBuf, RecvTimeout, ArenaWarm) ->
    sunbeam_gc:mark_quiescent(ServerObj),
    case read_http_request_or_upgrade(Sock, Transport, InitBuf, RecvTimeout) of
        {upgrade, #{method := Method, url := Url, version := Ver, headers := HdrPairs, head := HeadBin0, conn_mode := ConnMode}} ->
            sunbeam_gc:mark_active(),
            case ?EV:get_listeners(ServerObj, <<"upgrade">>) of
                [] ->
                    %% No 'upgrade' listener registered: handle as normal HTTP request
                    case ArenaWarm of true -> ok; false -> sunbeam_rt:begin_async_arena() end,
                    ReqObj = make_incoming_message_req(Method, Url, Ver, HdrPairs, SockInfo, <<>>),
                    dispatch_http_request_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Method, Ver, ConnMode, ReqObj, HeadBin0);
                [_ | _] ->
                    erlang:erase(sunbeam_http_conn_fd),
                    erlang:erase(sunbeam_http_req_active),
                    erlang:erase(sunbeam_http_local_ticks),
                    case ArenaWarm of true -> sunbeam_rt:destroy_req_arena(); false -> ok end,
                    HeadBin = disarm_and_drain_upgrade(Sock, Transport, HeadBin0),
                    DispPid = case ?H:obj_state_get(http_server, ServerObj, #{}) of
                        #{upgrade_disp_pid := P} when is_pid(P) -> P;
                        _ -> sunbeam_node_net:start_upgrade_dispatcher()
                    end,
                    UpgradeSockObj = sunbeam_node_net:wrap_upgraded_socket(Sock, Transport, self(), DispPid),
                    ReqObj = make_incoming_message_req(Method, Url, Ver, HdrPairs, UpgradeSockObj, <<>>),
                    erlang:erase({ee_volatile, ReqObj}),
                    HeadBuf = sunbeam_node_buffer:from_binary(HeadBin),
                    sunbeam_node_sup:inc_connections_served(),
                    SyncRef = make_ref(),
                    DispPid ! {run_sync, self(), SyncRef, fun() ->
                        R = ?EV:emit(ServerObj, <<"upgrade">>, [ReqObj, UpgradeSockObj, HeadBuf]),
                        sunbeam_node_net:wrap_upgraded_send_lock(UpgradeSockObj),
                        R
                    end},
                    UpgradeOk = receive
                        {run_sync_res, SyncRef, {ok, _}} ->
                            true;
                        {run_sync_res, SyncRef, {err, Class, Reason, _Stack}} ->
                            sunbeam_node_sup:inc_crashes_isolated(),
                            Msg = format_http_crash_msg(Class, Reason),
                            io:format(standard_error, "[sunbeam:sup] isolated HTTP upgrade crash: ~ts~n", [Msg]),
                            transport_close(Transport, Sock),
                            false
                    after 30000 ->
                        transport_close(Transport, Sock),
                        false
                    end,
                    case UpgradeOk of
                        true ->
                            sunbeam_node_net:run_upgraded_socket_loop(Sock, Transport, UpgradeSockObj, DispPid);
                        false ->
                            ok
                    end
            end;
        {ok, Method, Url, Ver, HdrPairs, BodyBin, Trailing, ConnMode} ->
            sunbeam_gc:mark_active(),
            case ArenaWarm of true -> ok; false -> sunbeam_rt:begin_async_arena() end,
            ReqObj = make_incoming_message_req(Method, Url, Ver, HdrPairs, SockInfo, BodyBin),
            dispatch_http_request_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Method, Ver, ConnMode, ReqObj, Trailing);
        {error, invalid_request_line} ->
            case ArenaWarm of true -> sunbeam_rt:destroy_req_arena(); false -> ok end,
            _ = (try transport_send(Transport, Sock, <<"HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: 11\r\nConnection: close\r\n\r\nBad Request">>) catch _:_ -> ok end),
            transport_close(Transport, Sock);
        {error, header_too_large} ->
            case ArenaWarm of true -> sunbeam_rt:destroy_req_arena(); false -> ok end,
            _ = (try transport_send(Transport, Sock, <<"HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Type: text/plain\r\nContent-Length: 31\r\nConnection: close\r\n\r\nRequest Header Fields Too Large">>) catch _:_ -> ok end),
            transport_close(Transport, Sock);
        {error, _} ->
            case ArenaWarm of true -> sunbeam_rt:destroy_req_arena(); false -> ok end,
            transport_close(Transport, Sock)
    end.

dispatch_http_request_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Method, Ver, ConnMode, ReqObj, Trailing) ->
    ReqKeepAlive = case Ver of
        <<"1.1">> -> ConnMode =/= close;
        _ -> ConnMode =:= keep_alive
    end,
    ConnPid = self(),
    sunbeam_node_sup:inc_requests_served(),
    %% Skip global atomic enter_active_proc/leave_active_proc while ServerObj
    %% holds a live event-loop ref (eliminates 400k+/sec cross-NUMA RMWs on 96c!).
    case atomics:get(ActiveGuard, 1) of
        0 -> ok;
        _ ->
            sunbeam_event_loop:enter_active_proc(),
            erlang:put(sunbeam_http_req_active, true)
    end,
    %% Execute request handler DIRECTLY inside this connection's BEAM process
    %% across all schedulers with automatic "Let It Crash" fault isolation!
    ResObj = make_server_response(Sock, Transport, ConnPid, ReqObj, SockInfo, ReqKeepAlive, Method =:= <<"HEAD">>),
    try
        emit_http_request_fast(ServerObj, ReqObj, ResObj),
        drain_http_local_ticks()
    catch
        Class:Reason:Stack ->
            handle_isolated_http_crash(ResObj, Class, Reason, Stack)
    end,
    MustLeave = case erlang:get(sunbeam_http_req_active) of
        true ->
            erlang:put(sunbeam_http_req_active, false),
            true;
        _ ->
            false
    end,
    case erlang:erase(sunbeam_http_inline_resp) of
        {sent_ok, true} when ReqKeepAlive =:= true ->
            cleanup_http_req_res_keepalive(ReqObj, ResObj),
            sunbeam_rt:reset_req_arena(),
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            handle_http_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing, 60000, true);
        {sent_ok, _} ->
            cleanup_http_req_res(ReqObj, ResObj),
            sunbeam_rt:destroy_req_arena(),
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            transport_close(Transport, Sock);
        {send_raw_tcp, CipherBin, true} when ReqKeepAlive =:= true ->
            cleanup_http_req_res_keepalive(ReqObj, ResObj),
            sunbeam_rt:reset_req_arena(),
            SendRes = case CipherBin of
                <<>> -> ok;
                _ -> try gen_tcp:send(Sock, CipherBin) catch _:_ -> {error, closed} end
            end,
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            case SendRes of
                ok ->
                    handle_http_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing, 60000, true);
                {error, _} ->
                    sunbeam_rt:destroy_req_arena(),
                    transport_close(Transport, Sock)
            end;
        {send_raw_tcp, CipherBin, _} ->
            cleanup_http_req_res(ReqObj, ResObj),
            sunbeam_rt:destroy_req_arena(),
            case CipherBin of
                <<>> -> ok;
                _ -> _ = (try gen_tcp:send(Sock, CipherBin) catch _:_ -> ok end)
            end,
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            transport_close(Transport, Sock);
        {send_raw_tcp_err, _} ->
            cleanup_http_req_res(ReqObj, ResObj),
            sunbeam_rt:destroy_req_arena(),
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            transport_close(Transport, Sock);
        {send_resp, RawResp, true} when ReqKeepAlive =:= true ->
            cleanup_http_req_res_keepalive(ReqObj, ResObj),
            sunbeam_rt:reset_req_arena(),
            SendRes = try transport_send(Transport, Sock, RawResp) catch _:_ -> {error, closed} end,
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            case SendRes of
                ok ->
                    handle_http_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing, 60000, true);
                {error, _} ->
                    sunbeam_rt:destroy_req_arena(),
                    transport_close(Transport, Sock)
            end;
        {send_resp, RawResp, _} ->
            cleanup_http_req_res(ReqObj, ResObj),
            sunbeam_rt:destroy_req_arena(),
            _ = (try transport_send(Transport, Sock, RawResp) catch _:_ -> ok end),
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            transport_close(Transport, Sock);
        {stream_end, FinalBytes, true} when ReqKeepAlive =:= true ->
            cleanup_http_req_res_keepalive(ReqObj, ResObj),
            sunbeam_rt:reset_req_arena(),
            SendOk = case iolist_size(FinalBytes) of
                0 -> ok;
                _ -> try transport_send(Transport, Sock, FinalBytes) catch _:_ -> {error, closed} end
            end,
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            case SendOk of
                ok ->
                    handle_http_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing, 60000, true);
                {error, _} ->
                    sunbeam_rt:destroy_req_arena(),
                    transport_close(Transport, Sock)
            end;
        {stream_end, FinalBytes, _} ->
            cleanup_http_req_res(ReqObj, ResObj),
            sunbeam_rt:destroy_req_arena(),
            case iolist_size(FinalBytes) of
                0 -> ok;
                _ -> _ = (try transport_send(Transport, Sock, FinalBytes) catch _:_ -> ok end)
            end,
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            transport_close(Transport, Sock);
        {send_and_close, RawResp} ->
            cleanup_http_req_res(ReqObj, ResObj),
            sunbeam_rt:destroy_req_arena(),
            _ = (try transport_send(Transport, Sock, RawResp) catch _:_ -> ok end),
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            transport_close(Transport, Sock);
        undefined ->
            %% Async or streaming SSE handler: flush pdict node state & hand arena to sunbeam_ets_owner
            %% so async/SSE req/res/closures remain alive safely!
            erlang:erase(sunbeam_http_req_active),
            erlang:erase(sunbeam_http_local_ticks),
            ?H:flush_arena_node_state(),
            erlang:erase(sunbeam_node_tab_dirty),
            erlang:erase({ee_volatile, ReqObj}),
            erlang:erase({ee_volatile, ResObj}),
            sunbeam_rt:end_req_arena(true),
            case MustLeave of true -> sunbeam_event_loop:leave_active_proc(); false -> ok end,
            set_http_sock_active_once_reset(Transport, Sock),
            http_stream_wait_loop(Sock, Transport, ServerObj, ActiveGuard, SockInfo, ReqObj, ResObj, ReqKeepAlive, Trailing)
    end.

http_stream_wait_loop(Sock, Transport, ServerObj, ActiveGuard, SockInfo, ReqObj, ResObj, ReqKeepAlive, Trailing) ->
    sunbeam_gc:mark_quiescent({ServerObj, ReqObj, ResObj}),
    receive
        {stream_write, Bytes} ->
            case (try transport_send(Transport, Sock, Bytes) catch _:_ -> {error, closed} end) of
                ok ->
                    http_stream_wait_loop(Sock, Transport, ServerObj, ActiveGuard, SockInfo, ReqObj, ResObj, ReqKeepAlive, Trailing);
                {error, _} ->
                    fire_http_client_disconnect(Sock, Transport, ReqObj, ResObj)
            end;
        {stream_end, FinalBytes, true} when ReqKeepAlive =:= true ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            SendOk = case iolist_size(FinalBytes) of
                0 -> ok;
                _ -> try transport_send(Transport, Sock, FinalBytes) catch _:_ -> {error, closed} end
            end,
            case SendOk of
                ok ->
                    rearm_http_conn_after_async(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing);
                {error, _} ->
                    transport_close(Transport, Sock)
            end;
        {stream_end, FinalBytes, _} ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            case iolist_size(FinalBytes) of
                0 -> ok;
                _ -> _ = (try transport_send(Transport, Sock, FinalBytes) catch _:_ -> ok end)
            end,
            transport_close(Transport, Sock);
        {send_http_fused, StatusCode, StatusMsg, HdrList2, WireBody, true} when ReqKeepAlive =:= true ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            SendRes = send_http_fused_on_conn(Sock, StatusCode, StatusMsg, HdrList2, WireBody),
            case SendRes of
                ok ->
                    rearm_http_conn_after_async(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing);
                {error, _} ->
                    transport_close(Transport, Sock)
            end;
        {send_http_fused, StatusCode, StatusMsg, HdrList2, WireBody, _} ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            _ = send_http_fused_on_conn(Sock, StatusCode, StatusMsg, HdrList2, WireBody),
            transport_close(Transport, Sock);
        {send_tls_fused, StatusCode, StatusMsg, HdrList2, WireBody, true} when ReqKeepAlive =:= true ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            {nif_tls, SslRes} = Transport,
            SendRes = send_tls_fused_on_conn(Sock, SslRes, StatusCode, StatusMsg, HdrList2, WireBody),
            case SendRes of
                ok ->
                    rearm_http_conn_after_async(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing);
                {error, _} ->
                    transport_close(Transport, Sock)
            end;
        {send_tls_fused, StatusCode, StatusMsg, HdrList2, WireBody, _} ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            {nif_tls, SslRes} = Transport,
            _ = send_tls_fused_on_conn(Sock, SslRes, StatusCode, StatusMsg, HdrList2, WireBody),
            transport_close(Transport, Sock);
        {send_resp, RawResp, true} when ReqKeepAlive =:= true ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            case (try transport_send(Transport, Sock, RawResp) catch _:_ -> {error, closed} end) of
                ok ->
                    rearm_http_conn_after_async(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing);
                {error, _} ->
                    transport_close(Transport, Sock)
            end;
        {send_resp, RawResp, _} ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            _ = (try transport_send(Transport, Sock, RawResp) catch _:_ -> ok end),
            transport_close(Transport, Sock);
        {send_and_close, RawResp} ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            _ = (try transport_send(Transport, Sock, RawResp) catch _:_ -> ok end),
            transport_close(Transport, Sock);
        close_conn ->
            set_http_sock_active(Transport, Sock, false),
            cleanup_http_req_res_ets(ReqObj, ResObj),
            transport_close(Transport, Sock);
        {tcp_passive, Sock} ->
            http_stream_wait_loop(Sock, Transport, ServerObj, ActiveGuard, SockInfo, ReqObj, ResObj, ReqKeepAlive, Trailing);
        {tcp_closed, Sock} ->
            fire_http_client_disconnect(Sock, Transport, ReqObj, ResObj);
        {ssl_closed, Sock} ->
            fire_http_client_disconnect(Sock, Transport, ReqObj, ResObj);
        {tcp_error, Sock, _} ->
            fire_http_client_disconnect(Sock, Transport, ReqObj, ResObj);
        {ssl_error, Sock, _} ->
            fire_http_client_disconnect(Sock, Transport, ReqObj, ResObj);
        {tcp, Sock, CipherOrData} ->
            case Transport of
                {nif_tls, SslRes} ->
                    case sunbeam_nif:tls_feed_and_read(SslRes, CipherOrData) of
                        {closed, _, _} ->
                            fire_http_client_disconnect(Sock, Transport, ReqObj, ResObj);
                        {error, _} ->
                            fire_http_client_disconnect(Sock, Transport, ReqObj, ResObj);
                        {ok, Plain, CipherOut, _} ->
                            case CipherOut of <<>> -> ok; _ -> _ = gen_tcp:send(Sock, CipherOut) end,
                            set_http_sock_active(Transport, Sock, once),
                            http_stream_wait_loop(Sock, Transport, ServerObj, ActiveGuard, SockInfo, ReqObj, ResObj, ReqKeepAlive, <<Trailing/binary, Plain/binary>>)
                    end;
                _ ->
                    set_http_sock_active(Transport, Sock, once),
                    http_stream_wait_loop(Sock, Transport, ServerObj, ActiveGuard, SockInfo, ReqObj, ResObj, ReqKeepAlive, <<Trailing/binary, CipherOrData/binary>>)
            end;
        {ssl, Sock, More} ->
            set_http_sock_active(Transport, Sock, once),
            http_stream_wait_loop(Sock, Transport, ServerObj, ActiveGuard, SockInfo, ReqObj, ResObj, ReqKeepAlive, <<Trailing/binary, More/binary>>)
    after 300000 ->
        set_http_sock_active(Transport, Sock, false),
        transport_close(Transport, Sock)
    end.

rearm_http_conn_after_async(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing) ->
    erlang:put(sunbeam_http_req_active, false),
    erlang:put(sunbeam_http_local_ticks, []),
    arm_http_active(Transport, Sock),
    handle_http_conn(Sock, Transport, ServerObj, ActiveGuard, SockInfo, Trailing, 60000, false).

send_http_fused_on_conn(Sock, StatusCode, StatusMsg, HdrList2, WireBody) ->
    case erlang:get(sunbeam_http_conn_fd) of
        Fd when is_integer(Fd) ->
            case sunbeam_nif:http_build_and_send(Fd, StatusCode, StatusMsg, HdrList2, WireBody) of
                {ok, _} -> ok;
                {partial, RemBin} -> try gen_tcp:send(Sock, RemBin) catch _:_ -> {error, closed} end;
                {error, Reason} -> {error, Reason}
            end;
        _ ->
            WireOut = sunbeam_nif:http_build_response_iolist(StatusCode, StatusMsg, HdrList2, WireBody),
            try gen_tcp:send(Sock, WireOut) catch _:_ -> {error, closed} end
    end.

send_tls_fused_on_conn(Sock, SslRes, StatusCode, StatusMsg, HdrList2, WireBody) ->
    case erlang:get(sunbeam_http_conn_fd) of
        Fd when is_integer(Fd) ->
            case sunbeam_nif:http_build_tls_and_send(Fd, SslRes, StatusCode, StatusMsg, HdrList2, WireBody) of
                {ok, _} -> ok;
                {partial, RemCipherBin} -> try gen_tcp:send(Sock, RemCipherBin) catch _:_ -> {error, closed} end;
                {error, Reason} -> {error, Reason}
            end;
        _ ->
            case sunbeam_nif:http_build_and_tls_write(SslRes, StatusCode, StatusMsg, HdrList2, WireBody) of
                {ok, <<>>} -> ok;
                {ok, CipherBin} -> try gen_tcp:send(Sock, CipherBin) catch _:_ -> {error, closed} end;
                {error, Reason} -> {error, Reason}
            end
    end.

set_http_sock_active_once_reset(gen_tcp, Sock) ->
    try
        _ = inet:setopts(Sock, [{active, false}]),
        inet:setopts(Sock, [{active, once}])
    catch _:_ -> ok end;
set_http_sock_active_once_reset({nif_tls, _}, Sock) ->
    try
        _ = inet:setopts(Sock, [{active, false}]),
        inet:setopts(Sock, [{active, once}])
    catch _:_ -> ok end;
set_http_sock_active_once_reset(ssl, Sock) ->
    try ssl:setopts(Sock, [{active, once}]) catch _:_ -> ok end.

set_http_sock_active(gen_tcp, Sock, Mode) ->
    try inet:setopts(Sock, [{active, Mode}]) catch _:_ -> ok end;
set_http_sock_active({nif_tls, _}, Sock, Mode) ->
    try inet:setopts(Sock, [{active, Mode}]) catch _:_ -> ok end;
set_http_sock_active(ssl, Sock, Mode) ->
    try ssl:setopts(Sock, [{active, Mode}]) catch _:_ -> ok end.

fire_http_client_disconnect(Sock, Transport, ReqObj, ResObj) ->
    transport_close(Transport, Sock),
    St0 = get_server_res_state(ResObj),
    case maps:get(ended, St0, false) of
        true ->
            ok;
        false ->
            put_server_res_state(ResObj, St0#{ended => true, chunks => []}),
            sunbeam_js:set_props_fast(ResObj, #{
                <<"writable">> => false,
                <<"destroyed">> => true
            }),
            sunbeam_js:set_props_fast(ReqObj, #{
                <<"aborted">> => true,
                <<"destroyed">> => true
            }),
            ?H:post_callback(fun() ->
                ?EV:emit(ReqObj, <<"aborted">>, []),
                ?EV:emit(ReqObj, <<"close">>, []),
                ?EV:emit(ResObj, <<"close">>, [])
            end),
            ok
    end.

emit_http_request_fast(ServerObj, ReqObj, ResObj) ->
    Ver = ?EV:mut_version(),
    case erlang:get({http_req_inv, ServerObj}) of
        {Ver, Inv} ->
            Res = ?EV:invoke_fast2(Inv, ServerObj, ReqObj, ResObj),
            maybe_attach_async_crash_guard(Res, ResObj);
        _ ->
            case ?EV:get_listeners(ServerObj, <<"request">>) of
                [{Fn, false}] ->
                    Inv = ?EV:resolve_invoker(Fn),
                    erlang:put({http_req_inv, ServerObj}, {Ver, Inv}),
                    Res = ?EV:invoke_fast2(Inv, ServerObj, ReqObj, ResObj),
                    maybe_attach_async_crash_guard(Res, ResObj);
                _ ->
                    ?EV:emit2(ServerObj, <<"request">>, ReqObj, ResObj)
            end
    end.

maybe_attach_async_crash_guard({ts_promise, PRef} = Prom, ResObj) ->
    ?H:flush_arena_node_state(),
    case sunbeam_js:get_heap_raw(PRef) of
        #{state := rejected, value := Err} ->
            handle_isolated_http_crash(ResObj, throw, {ts_throw, Err}, []);
        #{state := fulfilled} ->
            ok;
        _ ->
            sunbeam_builtins:promise_attach_erl(Prom, fun
                (rejected, Err) ->
                    handle_isolated_http_crash(ResObj, throw, {ts_throw, Err}, []);
                (fulfilled, _) ->
                    ok
            end)
    end,
    ok;
maybe_attach_async_crash_guard(_, _ResObj) ->
    ok.

handle_isolated_http_crash(ResObj, Class, Reason, _Stack) ->
    sunbeam_node_sup:inc_crashes_isolated(),
    Msg = format_http_crash_msg(Class, Reason),
    io:format(standard_error, "[sunbeam:sup] isolated HTTP request crash: ~ts~n", [Msg]),
    St0 = get_server_res_state(ResObj),
    case maps:get(ended, St0, false) of
        true ->
            ok;
        false ->
            put_server_res_state(ResObj, St0#{ended => true, chunks => []}),
            sunbeam_js:set_props_fast(ResObj, #{
                <<"statusCode">> => 500,
                <<"statusMessage">> => <<"Internal Server Error">>,
                <<"headersSent">> => true,
                <<"writable">> => false,
                <<"writableEnded">> => true,
                <<"writableFinished">> => true,
                <<"finished">> => true
            }),
            Raw500 = <<"HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 21\r\nConnection: close\r\n\r\nInternal Server Error">>,
            case maps:get(conn_pid, St0, undefined) of
                Pid when is_pid(Pid), Pid =:= self() ->
                    erlang:put(sunbeam_http_inline_resp, {send_and_close, Raw500});
                Pid when is_pid(Pid) ->
                    Pid ! {send_and_close, Raw500};
                _ -> ok
            end
    end.

format_http_crash_msg(throw, {ts_throw, Err}) ->
    try
        case Err of
            {ts_obj, _} ->
                case ?H:get(Err, <<"message">>) of
                    M when is_binary(M) -> M;
                    _ -> ?H:to_bin(Err)
                end;
            {ts_err, _} ->
                case ?H:get(Err, <<"message">>) of
                    M when is_binary(M) -> M;
                    _ -> ?H:to_bin(Err)
                end;
            _ ->
                ?H:to_bin(Err)
        end
    catch
        _:_ ->
            iolist_to_binary(io_lib:format("~p", [Err]))
    end;
format_http_crash_msg(Class, Reason) ->
    iolist_to_binary(io_lib:format("~p:~p", [Class, Reason])).

schedule_http_tick(Fun) ->
    case erlang:get(sunbeam_http_local_ticks) of
        List when is_list(List) ->
            erlang:put(sunbeam_http_local_ticks, [Fun | List]),
            ok;
        undefined ->
            ?H:next_tick(Fun)
    end.

drain_http_local_ticks() ->
    case erlang:get(sunbeam_http_local_ticks) of
        [] -> ok;
        undefined -> ok;
        RevList ->
            erlang:put(sunbeam_http_local_ticks, []),
            lists:foreach(fun(F) -> F() end, lists:reverse(RevList)),
            drain_http_local_ticks()
    end.

%%====================================================================
%% 3. IncomingMessage & ServerResponse
%%====================================================================

incoming_message_proto() ->
    case ?H:pt_get(proto_incoming_message) of
        undefined ->
            Ctor = incoming_message_ctor(),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_incoming_message, Proto),
            Proto;
        Cached ->
            Cached
    end.

incoming_message_ctor() ->
    case ?H:pt_get(ctor_incoming_message) of
        undefined ->
            Readable = sunbeam_node_stream:readable_ctor(),
            Ctor = ?H:ctor(<<"IncomingMessage">>, fun(This, _Args) ->
                sunbeam_node_stream:init_readable_state(This, undefined),
                ?H:set(This, <<"httpVersion">>, <<"1.1">>),
                ?H:set(This, <<"httpVersionMajor">>, 1),
                ?H:set(This, <<"httpVersionMinor">>, 1),
                ?H:set(This, <<"complete">>, false),
                ?H:set(This, <<"aborted">>, false),
                ?H:set(This, <<"headers">>, ?H:new_obj([])),
                ?H:set(This, <<"rawHeaders">>, ?H:list_to_arr([])),
                ?H:set(This, <<"trailers">>, ?H:new_obj([])),
                ?H:set(This, <<"rawTrailers">>, ?H:list_to_arr([])),
                ?H:set(This, <<"url">>, <<>>),
                ?H:set(This, <<"method">>, null),
                ?H:set(This, <<"statusCode">>, null),
                ?H:set(This, <<"statusMessage">>, null),
                ?H:set(This, <<"socket">>, null),
                ?H:set(This, <<"connection">>, null),
                %% Mark complete=true when 'end' fires (shared cached fn — zero per-request alloc!)
                ?EV:add_listener(This, <<"end">>, im_on_end_fn()),
                %% If body is empty and caller only attaches 'end', trigger drain (shared cached fn!)
                ?EV:add_listener(This, <<"newListener">>, im_new_listener_fn()),
                This
            end, Readable),
            ?H:class_getter(Ctor, <<"headers">>, fun(Self, _) ->
                Pairs = case get_im_meta(Self) of
                    {P, _, _} -> P;
                    _ -> ?H:obj_state_get(im_raw_headers, Self, [])
                end,
                HdrObj = build_node_headers_obj(Pairs),
                ?H:set_props(Self, [{<<"headers">>, HdrObj}]),
                HdrObj
            end),
            ?H:class_setter(Ctor, <<"headers">>, fun(Self, Args) ->
                Val = ?H:arg(Args, 0),
                ?H:set_props(Self, [{<<"headers">>, Val}]),
                Val
            end),
            ?H:class_getter(Ctor, <<"trailers">>, fun(Self, _) ->
                Obj = ?H:new_obj([]),
                ?H:set_props(Self, [{<<"trailers">>, Obj}]),
                Obj
            end),
            ?H:class_getter(Ctor, <<"rawTrailers">>, fun(Self, _) ->
                Arr = ?H:list_to_arr([]),
                ?H:set_props(Self, [{<<"rawTrailers">>, Arr}]),
                Arr
            end),
            ?H:class_getter(Ctor, <<"rawHeaders">>, fun(Self, _) ->
                Pairs = case get_im_meta(Self) of
                    {P, _, _} -> P;
                    _ -> ?H:obj_state_get(im_raw_headers, Self, [])
                end,
                RawList = lists:flatmap(fun({K, V}) -> [K, V] end, Pairs),
                Arr = ?H:list_to_arr(RawList),
                ?H:set_props(Self, [{<<"rawHeaders">>, Arr}]),
                Arr
            end),
            %% Fast direct on/addListener/once for IncomingMessage (avoids newListener & Readable init!)
            ImOnFn = fun(Self, Args) ->
                Ev = ?H:arg(Args, 0),
                Fn = ?H:arg(Args, 1),
                Res = ?EV:add_listener(Self, Ev, Fn),
                im_maybe_schedule_drain(Self, Ev),
                Res
            end,
            ?H:method(Ctor, <<"on">>, ImOnFn),
            ?H:method(Ctor, <<"addListener">>, ImOnFn),
            ?H:method(Ctor, <<"once">>, fun(Self, Args) ->
                Ev = ?H:arg(Args, 0),
                Fn = ?H:arg(Args, 1),
                Res = ?EV:add_once_listener(Self, Ev, Fn),
                im_maybe_schedule_drain(Self, Ev),
                Res
            end),
            %% Lazy Readable stream method wrappers: materialize readable_state only if called
            RProto = ?H:get(Readable, <<"prototype">>),
            lists:foreach(fun(MName) ->
                Orig = ?H:get(RProto, MName),
                case ?H:is_callable(Orig) of
                    true ->
                        ?H:method(Ctor, MName, fun(Self, MArgs) ->
                            ensure_im_readable_state(Self),
                            case MName of
                                <<"destroy">> -> close_im_client_sock(Self);
                                _ -> ok
                            end,
                            ?H:call(Orig, Self, MArgs)
                        end);
                    false -> ok
                end
            end, [<<"read">>, <<"resume">>, <<"pause">>, <<"pipe">>, <<"unpipe">>, <<"setEncoding">>, <<"unshift">>, <<"destroy">>]),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:set_props(Proto, [
                {<<"readable">>, true},
                {<<"readableEnded">>, false},
                {<<"readableFlowing">>, null},
                {<<"readableObjectMode">>, false},
                {<<"readableAborted">>, false},
                {<<"destroyed">>, false},
                {<<"httpVersion">>, <<"1.1">>},
                {<<"httpVersionMajor">>, 1},
                {<<"httpVersionMinor">>, 1},
                {<<"complete">>, false},
                {<<"aborted">>, false},
                {<<"url">>, <<>>},
                {<<"method">>, null},
                {<<"statusCode">>, null},
                {<<"statusMessage">>, null},
                {<<"socket">>, null},
                {<<"connection">>, null}
            ]),
            ?H:pt_put(proto_incoming_message, Proto),
            ?H:pt_put(ctor_incoming_message, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

im_on_end_fn() ->
    case ?H:pt_get(fn_im_on_end) of
        undefined ->
            Fn = ?H:fn(fun(Self, _) ->
                ?H:set(Self, <<"complete">>, true),
                undefined
            end, <<"imOnEnd">>, 0),
            ?H:pt_put(fn_im_on_end, Fn),
            Fn;
        Cached -> Cached
    end.

im_new_listener_fn() ->
    case ?H:pt_get(fn_im_new_listener) of
        undefined ->
            Fn = ?H:fn(fun(Self, A) ->
                case ?H:arg(A, 0) of
                    <<"data">> ->
                        ?H:next_tick(fun() -> ?H:call_method(Self, <<"resume">>, []) end);
                    <<"end">> ->
                        St = ?H:obj_state_get(readable_state, Self, #{}),
                        case maps:get(ended, St, false) andalso maps:get(buffer, St, []) =:= [] andalso not maps:get(end_emitted, St, false) of
                            true ->
                                ?H:next_tick(fun() ->
                                    ?H:call_method(Self, <<"resume">>, [])
                                end);
                            false -> ok
                        end;
                    _ -> ok
                end,
                undefined
            end, <<"imNewListener">>, 2),
            ?H:pt_put(fn_im_new_listener, Fn),
            Fn;
        Cached -> Cached
    end.

http_socket_proto() ->
    case ?H:pt_get(proto_http_socket) of
        undefined ->
            EE = ?EV:event_emitter_ctor(),
            Ctor = ?H:ctor(<<"HttpSocket">>, fun(This, _Args) -> This end, EE),
            ?H:method(Ctor, <<"destroy">>, fun(Self, _) ->
                ?H:set(Self, <<"destroyed">>, true),
                ?H:set(Self, <<"writable">>, false),
                ?H:set(Self, <<"readable">>, false),
                case ?H:obj_state_get(http_sock_conn_pid, Self) of
                    Pid when is_pid(Pid) -> Pid ! close_conn;
                    _ -> ok
                end,
                ?EV:emit(Self, <<"close">>, [false]),
                Self
            end),
            ?H:method(Ctor, <<"setTimeout">>, fun(Self, _) -> Self end),
            ?H:method(Ctor, <<"setNoDelay">>, fun(Self, _) -> Self end),
            ?H:method(Ctor, <<"setKeepAlive">>, fun(Self, _) -> Self end),
            ?H:method(Ctor, <<"ref">>, fun(Self, _) -> Self end),
            ?H:method(Ctor, <<"unref">>, fun(Self, _) -> Self end),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_http_socket, Proto),
            Proto;
        Cached ->
            Cached
    end.

parse_http_version(<<"1.1">>) -> {1, 1};
parse_http_version(<<"1.0">>) -> {1, 0};
parse_http_version(Ver) when is_binary(Ver) ->
    case binary:split(Ver, <<".">>) of
        [Maj, Min] -> {parse_int_safe(Maj, 1), parse_int_safe(Min, 1)};
        _ -> {1, 1}
    end;
parse_http_version(_) -> {1, 1}.

make_http_socket_info(Sock, Transport, ConnPid) ->
    PeerRes = try
        case Transport of
            gen_tcp -> inet:peername(Sock);
            {nif_tls, _} -> inet:peername(Sock);
            ssl -> ssl:peername(Sock)
        end
    catch _:_ -> error
    end,
    SockRes = try
        case Transport of
            gen_tcp -> inet:sockname(Sock);
            {nif_tls, _} -> inet:sockname(Sock);
            ssl -> ssl:sockname(Sock)
        end
    catch _:_ -> error
    end,
    {RemoteAddr, RemotePort} = case PeerRes of
        {ok, {PIp, PPort}} -> {format_ip(PIp), PPort};
        _ -> {<<"127.0.0.1">>, 0}
    end,
    {LocalAddr, LocalPort} = case SockRes of
        {ok, {LIp, LPort}} -> {format_ip(LIp), LPort};
        _ -> {<<"127.0.0.1">>, 0}
    end,
    IsEncrypted = case Transport of
        ssl -> true;
        {nif_tls, _} -> true;
        _ -> false
    end,
    SockObj = ?H:new_obj_proto(http_socket_proto(), [
        {<<"remoteAddress">>, RemoteAddr},
        {<<"remotePort">>, RemotePort},
        {<<"localAddress">>, LocalAddr},
        {<<"localPort">>, LocalPort},
        {<<"encrypted">>, IsEncrypted},
        {<<"writable">>, true},
        {<<"readable">>, true},
        {<<"destroyed">>, false}
    ]),
    ?H:obj_state_put(http_sock_conn_pid, SockObj, ConnPid),
    SockObj.

get_im_meta(Obj) ->
    ?H:obj_state_get(im_meta, Obj).

put_im_meta(Obj, Val) ->
    ?H:obj_state_put(im_meta, Obj, Val).

cleanup_http_req_res_keepalive({_, {lref, _, _}}, {_, {lref, _, _}}) ->
    %% Keep-alive fast path: IDs 1..2 stay ReqObj/ResObj (mark_volatile overwrites
    %% {ee_volatile, Obj} on next request), so skip 2 erlang:erase/1 calls per req!
    ?H:clear_arena_node_state(),
    ok;
cleanup_http_req_res_keepalive(ReqObj, ResObj) ->
    cleanup_http_req_res(ReqObj, ResObj).

cleanup_http_req_res({_, {lref, _, _}} = ReqObj, {_, {lref, _, _}} = ResObj) ->
    %% Clear any {node_st, Tag, Id} rows from Tab before zero-erase reset_req_arena
    %% reuses IDs 1..Seq on the next keep-alive request!
    ?H:clear_arena_node_state(),
    erlang:erase({ee_volatile, ReqObj}),
    erlang:erase({ee_volatile, ResObj}),
    ok;
cleanup_http_req_res(ReqObj, ResObj) ->
    ?H:clear_arena_node_state(),
    ?H:obj_state_del(im_meta, ReqObj),
    ?H:obj_state_del(server_res, ResObj),
    ?EV:cleanup_volatile(ReqObj),
    ?EV:cleanup_volatile(ResObj),
    ok.

cleanup_http_req_res_ets(ReqObj, ResObj) ->
    ?H:obj_state_del(im_meta, ReqObj),
    ?H:obj_state_del(server_res, ResObj),
    ok.

im_maybe_schedule_drain(Self, <<"data">>) ->
    case get_im_meta(Self) of
        {Pairs, Body, false} ->
            put_im_meta(Self, {Pairs, Body, scheduled}),
            schedule_http_tick(fun() -> im_drain_fast(Self) end);
        {_, _, stream_init} ->
            schedule_http_tick(fun() -> ?H:call_method(Self, <<"resume">>, []) end);
        _ -> ok
    end;
im_maybe_schedule_drain(Self, <<"end">>) ->
    case get_im_meta(Self) of
        {Pairs, <<>>, false} ->
            put_im_meta(Self, {Pairs, <<>>, scheduled}),
            schedule_http_tick(fun() -> im_drain_fast(Self) end);
        {_, _, stream_init} ->
            St = ?H:obj_state_get(readable_state, Self, #{}),
            case maps:get(ended, St, false) andalso maps:get(buffer, St, []) =:= [] andalso not maps:get(end_emitted, St, false) of
                true -> schedule_http_tick(fun() -> ?H:call_method(Self, <<"resume">>, []) end);
                false -> ok
            end;
        _ -> ok
    end;
im_maybe_schedule_drain(_, _) ->
    ok.

im_drain_fast(Self) ->
    case get_im_meta(Self) of
        {Pairs, Body, scheduled} ->
            put_im_meta(Self, {Pairs, <<>>, drained}),
            case Body of
                {ts_buf, _} = PreBuf ->
                    ?EV:emit(Self, <<"data">>, [PreBuf]);
                BodyBin when is_binary(BodyBin), byte_size(BodyBin) > 0 ->
                    ?EV:emit(Self, <<"data">>, [sunbeam_node_buffer:from_binary(BodyBin)]);
                _ ->
                    ok
            end,
            sunbeam_js:set_props_fast(Self, #{
                <<"complete">> => true,
                <<"readableEnded">> => true,
                <<"readableFlowing">> => true
            }),
            ?EV:emit(Self, <<"end">>, []),
            ok;
        {_, _, stream_init} ->
            ?H:call_method(Self, <<"resume">>, []),
            ok;
        _ ->
            ok
    end.

ensure_im_readable_state(Self) ->
    case get_im_meta(Self) of
        {Pairs, Body, State} when State =:= false; State =:= scheduled ->
            put_im_meta(Self, {Pairs, <<>>, stream_init}),
            BufList = case Body of
                {ts_buf, _} = PreBuf -> [PreBuf];
                BodyBin when is_binary(BodyBin), byte_size(BodyBin) > 0 -> [sunbeam_node_buffer:from_binary(BodyBin)];
                _ -> []
            end,
            ?H:obj_state_put(readable_state, Self, #{
                buffer => BufList,
                ended => true,
                end_emitted => false,
                flowing => false,
                paused => false,
                destroyed => false,
                encoding => undefined,
                object_mode => false,
                reading => false
            }),
            ?EV:add_listener(Self, <<"end">>, im_on_end_fn()),
            ok;
        {Pairs, _, drained} ->
            put_im_meta(Self, {Pairs, <<>>, stream_init}),
            ?H:obj_state_put(readable_state, Self, #{
                buffer => [],
                ended => true,
                end_emitted => true,
                flowing => true,
                paused => false,
                destroyed => false,
                encoding => undefined,
                object_mode => false,
                reading => false
            });
        _ ->
            ok
    end.

make_incoming_message_req(Method, Url, <<"1.1">>, HdrPairs, SockInfo, BodyBin) ->
    Req = ?H:new_obj_proto_rmap(incoming_message_proto(), #{
        <<"url">> => {v, Url},
        <<"method">> => {v, Method},
        <<"socket">> => {v, SockInfo},
        <<"connection">> => {v, SockInfo}
    }, [<<"connection">>, <<"socket">>, <<"method">>, <<"url">>]),
    ?H:obj_state_put(im_meta, Req, {HdrPairs, BodyBin, false}),
    ?EV:mark_volatile(Req),
    Req;
make_incoming_message_req(Method, Url, Ver, HdrPairs, SockInfo, BodyBin) ->
    {Maj, Min} = parse_http_version(Ver),
    Req = ?H:new_obj_proto_rmap(incoming_message_proto(), #{
        <<"httpVersion">> => {v, Ver},
        <<"httpVersionMajor">> => {v, Maj},
        <<"httpVersionMinor">> => {v, Min},
        <<"url">> => {v, Url},
        <<"method">> => {v, Method},
        <<"socket">> => {v, SockInfo},
        <<"connection">> => {v, SockInfo}
    }, [<<"connection">>, <<"socket">>, <<"method">>, <<"url">>, <<"httpVersionMinor">>, <<"httpVersionMajor">>, <<"httpVersion">>]),
    ?H:obj_state_put(im_meta, Req, {HdrPairs, BodyBin, false}),
    ?EV:mark_volatile(Req),
    Req.

close_im_client_sock(Self) ->
    case ?H:obj_state_get(im_client_sock, Self) of
        {Transport, Sock} ->
            ?H:obj_state_put(im_client_sock, Self, closed),
            transport_close(Transport, Sock);
        _ ->
            ok
    end.

make_incoming_message_res(StatusCode, StatusMsg, <<"1.1">>, HdrPairs, BodyBin) ->
    Res = ?H:new_obj_proto(incoming_message_proto(), [
        {<<"statusCode">>, StatusCode},
        {<<"statusMessage">>, StatusMsg}
    ]),
    ?H:obj_state_put(im_meta, Res, {HdrPairs, BodyBin, false}),
    Res;
make_incoming_message_res(StatusCode, StatusMsg, Ver, HdrPairs, BodyBin) ->
    {Maj, Min} = parse_http_version(Ver),
    Res = ?H:new_obj_proto(incoming_message_proto(), [
        {<<"httpVersion">>, Ver},
        {<<"httpVersionMajor">>, Maj},
        {<<"httpVersionMinor">>, Min},
        {<<"statusCode">>, StatusCode},
        {<<"statusMessage">>, StatusMsg}
    ]),
    ?H:obj_state_put(im_meta, Res, {HdrPairs, BodyBin, false}),
    Res.

get_server_res_state(This) ->
    case ?H:obj_state_get(server_res, This) of
        undefined ->
            St = #{
                sock => undefined,
                transport => gen_tcp,
                conn_pid => undefined,
                headers => #{},
                chunks => [],
                ended => false
            },
            ?H:obj_state_put(server_res, This, St),
            St;
        St ->
            St
    end.

put_server_res_state(This, St) ->
    ?H:obj_state_put(server_res, This, St).

server_response_proto() ->
    case ?H:pt_get(proto_server_response) of
        undefined ->
            Ctor = server_response_ctor(),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_server_response, Proto),
            Proto;
        Cached ->
            Cached
    end.

server_response_ctor() ->
    case ?H:pt_get(ctor_server_response) of
        undefined ->
            StreamBase = sunbeam_node_stream:stream_base_ctor(),
            Ctor = ?H:ctor(<<"ServerResponse">>, fun(This, Args) ->
                ?EV:init_emitter(This),
                ReqArg = ?H:arg(Args, 0, null),
                ?H:set(This, <<"req">>, ReqArg),
                ?H:set(This, <<"socket">>, null),
                ?H:set(This, <<"connection">>, null),
                ?H:set(This, <<"statusCode">>, 200),
                ?H:set(This, <<"statusMessage">>, undefined),
                ?H:set(This, <<"headersSent">>, false),
                ?H:set(This, <<"writable">>, true),
                ?H:set(This, <<"writableEnded">>, false),
                ?H:set(This, <<"writableFinished">>, false),
                ?H:set(This, <<"finished">>, false),
                ?H:set(This, <<"destroyed">>, false),
                ?H:set(This, <<"sendDate">>, true),
                ?H:obj_state_put(server_res, This, #{
                    sock => undefined,
                    transport => gen_tcp,
                    conn_pid => undefined,
                    headers => #{},
                    chunks => [],
                    ended => false
                }),
                This
            end, StreamBase),
            ?H:direct_method(Ctor, <<"setHeader">>, direct_this2, 2, fun(This, NameRaw, Val) ->
                Name = case NameRaw of
                    B when is_binary(B) -> B;
                    undefined -> <<>>;
                    _ -> ?H:to_bin(NameRaw)
                end,
                Lower = fast_lower_hdr(Name),
                St = get_server_res_state(This),
                Hdrs = maps:get(headers, St),
                put_server_res_state(This, St#{headers => Hdrs#{Lower => {Name, Val}}}),
                This
            end),
            ?H:direct_method(Ctor, <<"appendHeader">>, direct_this2, 2, fun(This, NameRaw, Val) ->
                Name = case NameRaw of
                    B when is_binary(B) -> B;
                    undefined -> <<>>;
                    _ -> ?H:to_bin(NameRaw)
                end,
                Lower = fast_lower_hdr(Name),
                St = get_server_res_state(This),
                Hdrs = maps:get(headers, St),
                NewVal = case maps:find(Lower, Hdrs) of
                    error -> Val;
                    {ok, {_, {ts_arr, _} = ExistingArr}} ->
                        Extra = case Val of
                            {ts_arr, _} -> ?H:arr_to_list(Val);
                            _ -> [Val]
                        end,
                        ?H:list_to_arr(?H:arr_to_list(ExistingArr) ++ Extra);
                    {ok, {_, Existing}} ->
                        Extra = case Val of
                            {ts_arr, _} -> ?H:arr_to_list(Val);
                            _ -> [Val]
                        end,
                        ?H:list_to_arr([Existing | Extra])
                end,
                put_server_res_state(This, St#{headers => Hdrs#{Lower => {Name, NewVal}}}),
                This
            end),
            ?H:direct_method(Ctor, <<"getHeader">>, direct_this1, 1, fun(This, NameRaw) ->
                Name = case NameRaw of
                    B when is_binary(B) -> B;
                    undefined -> <<>>;
                    _ -> ?H:to_bin(NameRaw)
                end,
                Lower = fast_lower_hdr(Name),
                St = get_server_res_state(This),
                case maps:find(Lower, maps:get(headers, St)) of
                    {ok, {_, Val}} -> Val;
                    error -> undefined
                end
            end),
            ?H:method(Ctor, <<"getHeaders">>, fun(This, _Args) ->
                St = get_server_res_state(This),
                Pairs = [{K, V} || {K, {_, V}} <- maps:to_list(maps:get(headers, St))],
                ?H:new_obj(Pairs)
            end),
            ?H:method(Ctor, <<"getHeaderNames">>, fun(This, _Args) ->
                St = get_server_res_state(This),
                ?H:list_to_arr(maps:keys(maps:get(headers, St)))
            end),
            ?H:direct_method(Ctor, <<"hasHeader">>, direct_this1, 1, fun(This, NameRaw) ->
                Name = case NameRaw of
                    B when is_binary(B) -> B;
                    undefined -> <<>>;
                    _ -> ?H:to_bin(NameRaw)
                end,
                Lower = fast_lower_hdr(Name),
                St = get_server_res_state(This),
                maps:is_key(Lower, maps:get(headers, St))
            end),
            ?H:direct_method(Ctor, <<"removeHeader">>, direct_this1, 1, fun(This, NameRaw) ->
                Name = case NameRaw of
                    B when is_binary(B) -> B;
                    undefined -> <<>>;
                    _ -> ?H:to_bin(NameRaw)
                end,
                Lower = fast_lower_hdr(Name),
                St = get_server_res_state(This),
                Hdrs = maps:remove(Lower, maps:get(headers, St)),
                put_server_res_state(This, St#{headers => Hdrs}),
                undefined
            end),
            ?H:direct_method(Ctor, <<"writeHead">>, direct_this3, 3, fun(This, StatusRaw, A1, A2) ->
                Status = if is_integer(StatusRaw) -> StatusRaw; true -> ?H:to_int(StatusRaw, 200) end,
                {StatusMsg, HdrsArg} = case is_binary(A1) of
                    true -> {A1, A2};
                    false -> {status_text_for(Status), A1}
                end,
                sunbeam_js:set_props_fast(This, #{
                    <<"statusCode">> => Status,
                    <<"statusMessage">> => StatusMsg,
                    <<"headersSent">> => true
                }),
                case ?H:is_nullish(HdrsArg) of
                    true -> ok;
                    false ->
                        St = get_server_res_state(This),
                        Hdrs0 = maps:get(headers, St),
                        Hdrs1 = merge_headers_arg(HdrsArg, Hdrs0),
                        put_server_res_state(This, St#{headers => Hdrs1})
                end,
                This
            end),
            ?H:direct_method(Ctor, <<"write">>, direct_this3, 3, fun(This, A0, A1, A2) ->
                {ChunkBin, Cb} = parse_write_args3(A0, A1, A2),
                St0 = get_server_res_state(This),
                case maps:get(ended, St0, false) of
                    true -> false;
                    false ->
                        case maps:get(conn_pid, St0, undefined) of
                            undefined ->
                                %% Detached/mock response: buffer chunks until end()
                                put_server_res_state(This, St0#{chunks => [ChunkBin | maps:get(chunks, St0)]}),
                                ?H:set(This, <<"headersSent">>, true);
                            ConnPid ->
                                St1 = case maps:get(headers_sent, St0, false) of
                                    true -> St0;
                                    false -> flush_response_headers(This, St0)
                                end,
                                IsHead = maps:get(is_head, St1, false),
                                NoBody = maps:get(no_body_status, St1, false),
                                case (not IsHead) andalso (not NoBody) andalso byte_size(ChunkBin) > 0 of
                                    true ->
                                        WireChunk = case maps:get(streaming_chunked, St1, false) of
                                            true ->
                                                HexLen = string:lowercase(integer_to_binary(byte_size(ChunkBin), 16)),
                                                [HexLen, <<"\r\n">>, ChunkBin, <<"\r\n">>];
                                            false ->
                                                ChunkBin
                                        end,
                                        send_stream_bytes(ConnPid, St1, WireChunk);
                                    false ->
                                        ok
                                end
                        end,
                        case ?H:is_callable(Cb) of
                            true -> schedule_http_tick(fun() -> ?H:call(Cb, This, []) end);
                            false -> ok
                        end,
                        true
                end
            end),
            ?H:direct_method(Ctor, <<"end">>, direct_this3, 3, fun(This, A0, A1, A2) ->
                {DataOpt, Enc, Cb} = parse_end_args3(A0, A1, A2),
                St0 = get_server_res_state(This),
                case maps:get(ended, St0, false) of
                    true ->
                        case ?H:is_callable(Cb) of
                            true -> schedule_http_tick(fun() -> ?H:call(Cb, This, []) end);
                            false -> ok
                        end,
                        This;
                    false ->
                        case maps:get(headers_sent, St0, false) of
                            true ->
                                %% Streaming SSE / chunked completion path
                                TailBin = case DataOpt of
                                    undefined -> <<>>;
                                    D when is_binary(D) -> ?H:encode_bytes(D, Enc);
                                    D -> ?H:to_bytes(D, Enc)
                                end,
                                IsHead = maps:get(is_head, St0, false),
                                NoBody = maps:get(no_body_status, St0, false),
                                UseChunked = maps:get(streaming_chunked, St0, false),
                                FinalBytes = case IsHead orelse NoBody of
                                    true -> <<>>;
                                    false ->
                                        case {UseChunked, byte_size(TailBin)} of
                                            {true, 0} -> <<"0\r\n\r\n">>;
                                            {true, N} ->
                                                HexLen = string:lowercase(integer_to_binary(N, 16)),
                                                [HexLen, <<"\r\n">>, TailBin, <<"\r\n0\r\n\r\n">>];
                                            {false, _} -> TailBin
                                        end
                                end,
                                UseKeepAlive = maps:get(stream_keep_alive, St0, false),
                                ConnPid = maps:get(conn_pid, St0, undefined),
                                case ConnPid of
                                    Pid when is_pid(Pid), Pid =:= self() ->
                                        erlang:put(sunbeam_http_inline_resp, {stream_end, FinalBytes, UseKeepAlive});
                                    Pid when is_pid(Pid) ->
                                        Pid ! {stream_end, FinalBytes, UseKeepAlive};
                                    _ ->
                                        ok
                                end;
                            false ->
                                %% Fast single-shot buffered response path (zero overhead for Express/raw HTTP & fused TLS!)
                                Chunks0 = maps:get(chunks, St0),
                                BodyBin = case {Chunks0, DataOpt, Enc} of
                                    {[], undefined, _} -> <<>>;
                                    {[], D, undefined} when is_binary(D) -> D;
                                    {[], D, <<"utf8">>} when is_binary(D) -> D;
                                    {[], D, <<"utf-8">>} when is_binary(D) -> D;
                                    _ ->
                                        Chunks1 = case DataOpt of
                                            undefined -> Chunks0;
                                            D ->
                                                B = case is_binary(D) of
                                                    true -> ?H:encode_bytes(D, Enc);
                                                    false -> ?H:to_bytes(D, Enc)
                                                end,
                                                [B | Chunks0]
                                        end,
                                        iolist_to_binary(lists:reverse(Chunks1))
                                end,
                                {StatusCode, StatusMsg} = read_res_status(This),
                                IsHead = case maps:find(is_head, St0) of
                                    {ok, IH} -> IH;
                                    error ->
                                        case ?H:get(This, <<"req">>) of
                                            ReqObj when is_tuple(ReqObj) -> ?H:get(ReqObj, <<"method">>) =:= <<"HEAD">>;
                                            _ -> false
                                        end
                                end,
                                HdrsMap = maps:get(headers, St0),
                                ReqKeepAlive = maps:get(keep_alive, St0, false),
                                Transport = maps:get(transport, St0, gen_tcp),
                                ConnPid = maps:get(conn_pid, St0, undefined),
                                dispatch_buffered_http_response(StatusCode, StatusMsg, HdrsMap, BodyBin, IsHead, ReqKeepAlive, Transport, ConnPid, St0)
                        end,
                        put_server_res_state(This, St0#{ended => true, chunks => []}),
                        sunbeam_js:set_props_fast(This, #{
                            <<"headersSent">> => true,
                            <<"writable">> => false,
                            <<"writableEnded">> => true,
                            <<"writableFinished">> => true,
                            <<"finished">> => true
                        }),
                        HasCb = ?H:is_callable(Cb),
                        HasListeners = ?EV:has_any_listeners(This),
                        case HasCb orelse HasListeners of
                            true ->
                                schedule_http_tick(fun() ->
                                    case HasCb of
                                        true -> ?H:call(Cb, This, []);
                                        false -> ok
                                    end,
                                    ?EV:emit(This, <<"finish">>, []),
                                    ?EV:emit(This, <<"close">>, []),
                                    erlang:erase({ee_fast, This, <<"finish">>}),
                                    erlang:erase({ee_fast, This, <<"close">>})
                                end);
                            false ->
                                ok
                        end,
                        This
                end
            end),
            ?H:method(Ctor, <<"flushHeaders">>, fun(This, _Args) ->
                St0 = get_server_res_state(This),
                case maps:get(ended, St0, false) orelse maps:get(headers_sent, St0, false) of
                    true ->
                        ?H:set(This, <<"headersSent">>, true);
                    false ->
                        case maps:get(conn_pid, St0, undefined) of
                            undefined ->
                                ?H:set(This, <<"headersSent">>, true);
                            _ ->
                                _ = flush_response_headers(This, St0),
                                ok
                        end
                end,
                undefined
            end),
            ?H:method(Ctor, <<"writeContinue">>, fun(_This, _Args) -> undefined end),
            ?H:method(Ctor, <<"setTimeout">>, fun(This, _Args) -> This end),
            ?H:method(Ctor, <<"cork">>, fun(_This, _Args) -> undefined end),
            ?H:method(Ctor, <<"uncork">>, fun(_This, _Args) -> undefined end),
            ?H:method(Ctor, <<"destroy">>, fun(This, Args) ->
                Err = ?H:arg(Args, 0),
                St0 = get_server_res_state(This),
                put_server_res_state(This, St0#{ended => true}),
                ?H:set(This, <<"destroyed">>, true),
                ?H:set(This, <<"writable">>, false),
                case maps:get(conn_pid, St0, undefined) of
                    Pid when is_pid(Pid) -> Pid ! close_conn;
                    _ -> ok
                end,
                case ?H:is_nullish(Err) of
                    false -> ?EV:emit(This, <<"error">>, [Err]);
                    true -> ok
                end,
                ?EV:emit(This, <<"close">>, []),
                This
            end),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:set_props(Proto, [
                {<<"statusCode">>, 200},
                {<<"statusMessage">>, undefined},
                {<<"headersSent">>, false},
                {<<"writable">>, true},
                {<<"writableEnded">>, false},
                {<<"writableFinished">>, false},
                {<<"finished">>, false},
                {<<"destroyed">>, false},
                {<<"sendDate">>, true}
            ]),
            ?H:pt_put(proto_server_response, Proto),
            ?H:pt_put(ctor_server_response, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

merge_headers_arg({ts_obj, HRef} = HdrsArg, Hdrs0) ->
    case sunbeam_js:get_heap_raw(HRef) of
        #{props := #{<<"Content-Type">> := {v, CT}, <<"Content-Length">> := {v, CL}} = Props} = Entry
          when map_size(Props) =:= 2, map_size(Hdrs0) =:= 0, not is_map_key(split_props, Entry) ->
            #{
                <<"content-type">> => {<<"Content-Type">>, CT},
                <<"content-length">> => {<<"Content-Length">>, CL}
            };
        #{props := #{<<"content-type">> := {v, CT}, <<"content-length">> := {v, CL}} = Props} = Entry
          when map_size(Props) =:= 2, map_size(Hdrs0) =:= 0, not is_map_key(split_props, Entry) ->
            #{
                <<"content-type">> => {<<"content-type">>, CT},
                <<"content-length">> => {<<"content-length">>, CL}
            };
        #{props := Props} = Entry when not is_map_key(split_props, Entry) ->
            maps:fold(fun
                (K, {v, V}, Acc) -> Acc#{fast_lower_hdr(K) => {K, V}};
                (K, _, Acc) -> Acc#{fast_lower_hdr(K) => {K, ?H:get(HdrsArg, K)}}
            end, Hdrs0, Props);
        _ ->
            lists:foldl(fun({K, V}, Acc) ->
                KB = ?H:to_bin(K),
                Acc#{fast_lower_hdr(KB) => {KB, V}}
            end, Hdrs0, ?H:obj_pairs(HdrsArg))
    end;
merge_headers_arg({ts_arr, _} = HdrsArg, Hdrs0) ->
    lists:foldl(fun({K, V}, Acc) ->
        KB = ?H:to_bin(K),
        Acc#{fast_lower_hdr(KB) => {KB, V}}
    end, Hdrs0, flat_header_pairs(?H:arr_to_list(HdrsArg)));
merge_headers_arg(HdrsArg, Hdrs0) ->
    lists:foldl(fun({K, V}, Acc) ->
        KB = ?H:to_bin(K),
        Acc#{fast_lower_hdr(KB) => {KB, V}}
    end, Hdrs0, ?H:obj_pairs(HdrsArg)).

read_res_status({ts_obj, Ref} = This) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{props := Props} ->
            SC = case maps:find(<<"statusCode">>, Props) of
                {ok, {v, N}} when is_integer(N) -> N;
                {ok, {v, V}} -> ?H:to_int(V, 200);
                {ok, _} -> ?H:to_int(?H:get(This, <<"statusCode">>), 200);
                error -> 200
            end,
            SM = case maps:find(<<"statusMessage">>, Props) of
                {ok, {v, M}} when is_binary(M), byte_size(M) > 0 -> M;
                {ok, {v, _}} -> status_text_for(SC);
                {ok, _} ->
                    M0 = ?H:get(This, <<"statusMessage">>),
                    case is_binary(M0) andalso byte_size(M0) > 0 of true -> M0; false -> status_text_for(SC) end;
                error -> status_text_for(SC)
            end,
            {SC, SM};
        _ ->
            SC = ?H:to_int(?H:get(This, <<"statusCode">>), 200),
            M0 = ?H:get(This, <<"statusMessage">>),
            SM = case is_binary(M0) andalso byte_size(M0) > 0 of true -> M0; false -> status_text_for(SC) end,
            {SC, SM}
    end;
read_res_status(This) ->
    SC = ?H:to_int(?H:get(This, <<"statusCode">>), 200),
    M0 = ?H:get(This, <<"statusMessage">>),
    SM = case is_binary(M0) andalso byte_size(M0) > 0 of true -> M0; false -> status_text_for(SC) end,
    {SC, SM}.

flat_header_pairs([K, V | Rest]) -> [{K, V} | flat_header_pairs(Rest)];
flat_header_pairs(_) -> [].

make_server_response(Sock, Transport, ConnPid, ReqObj, SockInfo, ReqKeepAlive, IsHead) ->
    Res = ?H:new_obj_proto_rmap(server_response_proto(), #{
        <<"req">> => {v, ReqObj},
        <<"socket">> => {v, SockInfo},
        <<"connection">> => {v, SockInfo}
    }, [<<"connection">>, <<"socket">>, <<"req">>]),
    ?H:obj_state_put(server_res, Res, #{
        sock => Sock,
        transport => Transport,
        conn_pid => ConnPid,
        keep_alive => ReqKeepAlive,
        is_head => IsHead,
        headers => #{},
        chunks => [],
        headers_sent => false,
        streaming_chunked => false,
        stream_keep_alive => ReqKeepAlive,
        no_body_status => false,
        ended => false
    }),
    case ConnPid =:= self() of
        true -> ?EV:mark_volatile(Res);
        false -> ok
    end,
    Res.

flush_response_headers(This, St0) ->
    {StatusCode, StatusMsg} = read_res_status(This),
    NoBodyStatus = (StatusCode =:= 204) orelse (StatusCode =:= 304) orelse (StatusCode >= 100 andalso StatusCode < 200),
    HdrsMap0 = maps:get(headers, St0),
    HdrsMap = case NoBodyStatus of
        true -> maps:remove(<<"content-length">>, HdrsMap0);
        false -> HdrsMap0
    end,
    HasCL = maps:is_key(<<"content-length">>, HdrsMap),
    HasTE = maps:is_key(<<"transfer-encoding">>, HdrsMap),
    ExplicitChunked = case maps:find(<<"transfer-encoding">>, HdrsMap) of
        {ok, {_, TEV}} -> binary:match(fast_lower(?H:to_bin(TEV)), <<"chunked">>) =/= nomatch;
        error -> false
    end,
    AddTEHeader = (not NoBodyStatus) andalso (not HasCL) andalso (not HasTE),
    UseChunked = (not NoBodyStatus) andalso (ExplicitChunked orelse AddTEHeader),
    ReqKeepAlive = maps:get(keep_alive, St0, false),
    ExplicitConn = case maps:find(<<"connection">>, HdrsMap) of
        {ok, {_, CV}} -> fast_lower_hdr(?H:to_bin(CV));
        error -> undefined
    end,
    UseKeepAlive = ReqKeepAlive andalso (ExplicitConn =/= <<"close">>),
    StatusLine = status_line_bin(StatusCode, StatusMsg),
    HdrLines = maps:fold(fun(_Lower, {OrigName, Val}, Acc) ->
        [format_header_lines(OrigName, Val) | Acc]
    end, [], HdrsMap),
    TEHeader = case AddTEHeader of
        true -> <<"Transfer-Encoding: chunked\r\n">>;
        false -> []
    end,
    ConnHeader = case ExplicitConn of
        undefined ->
            case UseKeepAlive of
                true -> <<"Connection: keep-alive\r\n">>;
                false -> <<"Connection: close\r\n">>
            end;
        _ ->
            []
    end,
    HeadData = [StatusLine, HdrLines, TEHeader, ConnHeader, <<"\r\n">>],
    ConnPid = maps:get(conn_pid, St0, undefined),
    St1 = St0#{
        headers_sent => true,
        streaming_chunked => UseChunked,
        stream_keep_alive => UseKeepAlive,
        no_body_status => NoBodyStatus
    },
    put_server_res_state(This, St1),
    ?H:flush_arena_node_state(),
    ?H:set(This, <<"headersSent">>, true),
    send_stream_bytes(ConnPid, St1, HeadData),
    St1.

send_stream_bytes(ConnPid, St, Bytes) when is_pid(ConnPid), ConnPid =:= self() ->
    Sock = maps:get(sock, St),
    Transport = maps:get(transport, St),
    _ = (try transport_send(Transport, Sock, Bytes) catch _:_ -> ok end),
    ok;
send_stream_bytes(ConnPid, _St, Bytes) when is_pid(ConnPid) ->
    ConnPid ! {stream_write, Bytes},
    ok;
send_stream_bytes(_, _, _) ->
    ok.

status_line_bin(200, <<"OK">>) -> <<"HTTP/1.1 200 OK\r\n">>;
status_line_bin(201, <<"Created">>) -> <<"HTTP/1.1 201 Created\r\n">>;
status_line_bin(204, <<"No Content">>) -> <<"HTTP/1.1 204 No Content\r\n">>;
status_line_bin(304, <<"Not Modified">>) -> <<"HTTP/1.1 304 Not Modified\r\n">>;
status_line_bin(400, <<"Bad Request">>) -> <<"HTTP/1.1 400 Bad Request\r\n">>;
status_line_bin(404, <<"Not Found">>) -> <<"HTTP/1.1 404 Not Found\r\n">>;
status_line_bin(500, <<"Internal Server Error">>) -> <<"HTTP/1.1 500 Internal Server Error\r\n">>;
status_line_bin(Code, Msg) -> [<<"HTTP/1.1 ">>, integer_to_binary(Code), <<" ">>, Msg, <<"\r\n">>].

dispatch_buffered_http_response(StatusCode, StatusMsg, HdrsMap0, BodyBin, IsHead, ReqKeepAlive, Transport, ConnPid, St0) ->
    NoBodyStatus = (StatusCode =:= 204) orelse (StatusCode =:= 304) orelse (StatusCode >= 100 andalso StatusCode < 200),
    HdrsMap = case NoBodyStatus of
        true -> maps:remove(<<"content-length">>, HdrsMap0);
        false -> HdrsMap0
    end,
    ExplicitConn = case maps:find(<<"connection">>, HdrsMap) of
        {ok, {_, CV}} -> fast_lower_hdr(?H:to_bin(CV));
        error -> undefined
    end,
    UseKeepAlive = ReqKeepAlive andalso (ExplicitConn =/= <<"close">>),
    IsChunked = case maps:find(<<"transfer-encoding">>, HdrsMap) of
        {ok, {_, TEVal}} ->
            binary:match(fast_lower(?H:to_bin(TEVal)), <<"chunked">>) =/= nomatch;
        error -> false
    end,
    WireBody = case NoBodyStatus orelse IsHead of
        true -> <<>>;
        false ->
            case IsChunked of
                true -> encode_chunked_body(BodyBin);
                false -> BodyBin
            end
    end,
    case ?H:nif_loaded() of
        true when StatusCode >= 100, StatusCode =< 999 ->
            HdrList0 = hdrs_map_to_nif_list(HdrsMap),
            HdrList1 = case ExplicitConn of
                undefined ->
                    ConnVal = case UseKeepAlive of
                        true -> <<"keep-alive">>;
                        false -> <<"close">>
                    end,
                    [{<<"Connection">>, ConnVal} | HdrList0];
                _ ->
                    HdrList0
            end,
            HdrList2 = case IsHead andalso (not NoBodyStatus) andalso (not IsChunked) andalso (not maps:is_key(<<"content-length">>, HdrsMap)) of
                true -> [{<<"Content-Length">>, byte_size(BodyBin)} | HdrList1];
                false -> HdrList1
            end,
            case Transport of
                {nif_tls, SslRes} when is_pid(ConnPid), ConnPid =:= self() ->
                    %% Direct non-blocking fused HTTP format + TLS 1.3 encrypt + send (0 ErlNifBinary, 0 port_command!)
                    case erlang:get(sunbeam_http_conn_fd) of
                        Fd when is_integer(Fd) ->
                            case sunbeam_nif:http_build_tls_and_send(Fd, SslRes, StatusCode, StatusMsg, HdrList2, WireBody) of
                                {ok, _} ->
                                    erlang:put(sunbeam_http_inline_resp, {sent_ok, UseKeepAlive});
                                {partial, RemCipherBin} ->
                                    erlang:put(sunbeam_http_inline_resp, {send_raw_tcp, RemCipherBin, UseKeepAlive});
                                {error, Reason} ->
                                    erlang:put(sunbeam_http_inline_resp, {send_raw_tcp_err, Reason})
                            end;
                        _ ->
                            case sunbeam_nif:http_build_and_tls_write(SslRes, StatusCode, StatusMsg, HdrList2, WireBody) of
                                {ok, CipherBin} ->
                                    erlang:put(sunbeam_http_inline_resp, {send_raw_tcp, CipherBin, UseKeepAlive});
                                {error, Reason} ->
                                    erlang:put(sunbeam_http_inline_resp, {send_raw_tcp_err, Reason})
                            end
                    end;
                {nif_tls, _SslRes} when is_pid(ConnPid) ->
                    %% Async HTTPS handler: let ConnPid run fused NIF sequentially on its own loop
                    ConnPid ! {send_tls_fused, StatusCode, StatusMsg, HdrList2, WireBody, UseKeepAlive};
                gen_tcp when is_pid(ConnPid), ConnPid =:= self() ->
                    %% Direct non-blocking fused HTTP format + sendmsg/send (0 ErlNifBinary, 0 port_command!)
                    case erlang:get(sunbeam_http_conn_fd) of
                        Fd when is_integer(Fd) ->
                            case sunbeam_nif:http_build_and_send(Fd, StatusCode, StatusMsg, HdrList2, WireBody) of
                                {ok, _} ->
                                    erlang:put(sunbeam_http_inline_resp, {sent_ok, UseKeepAlive});
                                {partial, RemBin} ->
                                    erlang:put(sunbeam_http_inline_resp, {send_raw_tcp, RemBin, UseKeepAlive});
                                {error, Reason} ->
                                    erlang:put(sunbeam_http_inline_resp, {send_raw_tcp_err, Reason})
                            end;
                        _ ->
                            WireOut = sunbeam_nif:http_build_response_iolist(StatusCode, StatusMsg, HdrList2, WireBody),
                            erlang:put(sunbeam_http_inline_resp, {send_resp, WireOut, UseKeepAlive})
                    end;
                gen_tcp when is_pid(ConnPid) ->
                    %% Async HTTP handler: let ConnPid run fused NIF sequentially on its own loop
                    ConnPid ! {send_http_fused, StatusCode, StatusMsg, HdrList2, WireBody, UseKeepAlive};
                gen_tcp ->
                    WireOut = sunbeam_nif:http_build_response_iolist(StatusCode, StatusMsg, HdrList2, WireBody),
                    deliver_raw_http_response(ConnPid, St0, WireOut, UseKeepAlive);
                _ ->
                    WireOut = sunbeam_nif:http_build_response(StatusCode, StatusMsg, HdrList2, WireBody),
                    deliver_raw_http_response(ConnPid, St0, WireOut, UseKeepAlive)
            end;
        _ ->
            StatusLine = status_line_bin(StatusCode, StatusMsg),
            HdrLines0 = maps:fold(fun(_Lower, {OrigName, Val}, Acc) ->
                [format_header_lines(OrigName, Val) | Acc]
            end, [], HdrsMap),
            CLHeader = case NoBodyStatus orelse maps:is_key(<<"content-length">>, HdrsMap) orelse maps:is_key(<<"transfer-encoding">>, HdrsMap) of
                true -> [];
                false -> [<<"Content-Length: ">>, integer_to_binary(byte_size(BodyBin)), <<"\r\n">>]
            end,
            ConnHeader = case ExplicitConn of
                undefined ->
                    case UseKeepAlive of
                        true -> <<"Connection: keep-alive\r\n">>;
                        false -> <<"Connection: close\r\n">>
                    end;
                _ ->
                    []
            end,
            RawResp = [StatusLine, HdrLines0, CLHeader, ConnHeader, <<"\r\n">>, WireBody],
            deliver_raw_http_response(ConnPid, St0, RawResp, UseKeepAlive)
    end.

deliver_raw_http_response(Pid, _St0, RawResp, UseKeepAlive) when is_pid(Pid), Pid =:= self() ->
    erlang:put(sunbeam_http_inline_resp, {send_resp, RawResp, UseKeepAlive});
deliver_raw_http_response(Pid, _St0, RawResp, UseKeepAlive) when is_pid(Pid) ->
    Pid ! {send_resp, RawResp, UseKeepAlive};
deliver_raw_http_response(_, St0, RawResp, _UseKeepAlive) ->
    Sock = maps:get(sock, St0),
    Transport = maps:get(transport, St0),
    case Sock of
        undefined -> ok;
        _ ->
            _ = (try transport_send(Transport, Sock, RawResp) catch _:_ -> ok end),
            transport_close(Transport, Sock)
    end.

hdrs_map_to_nif_list(M) when map_size(M) =:= 0 ->
    [];
hdrs_map_to_nif_list(#{<<"content-type">> := {N1, V1}, <<"content-length">> := {N2, V2}} = M) when map_size(M) =:= 2 ->
    [{N1, normalize_nif_hdr_val(V1)}, {N2, normalize_nif_hdr_val(V2)}];
hdrs_map_to_nif_list(HdrsMap) ->
    maps:fold(fun(_Lower, {OrigName, Val}, Acc) ->
        [{OrigName, normalize_nif_hdr_val(Val)} | Acc]
    end, [], HdrsMap).

normalize_nif_hdr_val(V) when is_binary(V) -> V;
normalize_nif_hdr_val(V) when is_integer(V) -> V;
normalize_nif_hdr_val(V) when is_list(V) -> V;
normalize_nif_hdr_val({ts_arr, _} = Arr) -> [?H:to_bin(E) || E <- ?H:arr_to_list(Arr)];
normalize_nif_hdr_val(V) -> ?H:to_bin(V).

encode_chunked_body(<<>>) ->
    <<"0\r\n\r\n">>;
encode_chunked_body(Bin) ->
    HexLen = string:lowercase(integer_to_binary(byte_size(Bin), 16)),
    <<HexLen/binary, "\r\n", Bin/binary, "\r\n0\r\n\r\n">>.

format_header_lines(Name, {ts_arr, _} = Arr) ->
    [[Name, <<": ">>, ?H:to_bin(V), <<"\r\n">>] || V <- ?H:arr_to_list(Arr)];
format_header_lines(Name, Val) when is_list(Val) ->
    [[Name, <<": ">>, ?H:to_bin(V), <<"\r\n">>] || V <- Val];
format_header_lines(Name, Val) when is_binary(Val) ->
    [Name, <<": ">>, Val, <<"\r\n">>];
format_header_lines(Name, Val) when is_integer(Val) ->
    [Name, <<": ">>, integer_to_binary(Val), <<"\r\n">>];
format_header_lines(Name, Val) ->
    [Name, <<": ">>, ?H:to_bin(Val), <<"\r\n">>].

%%====================================================================
%% 4. HTTP / HTTPS Client (`ClientRequest`, `http.request`, `http.get`)
%%====================================================================

client_request_proto() ->
    case ?H:pt_get(proto_client_request) of
        undefined ->
            Ctor = client_request_ctor(),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_client_request, Proto),
            Proto;
        Cached ->
            Cached
    end.

client_request_ctor() ->
    case ?H:pt_get(ctor_client_request) of
        undefined ->
            EE = ?EV:event_emitter_ctor(),
            Ctor = ?H:ctor(<<"ClientRequest">>, fun(This, _Args) ->
                ?EV:init_emitter(This),
                ?H:set(This, <<"writableEnded">>, false),
                ?H:set(This, <<"aborted">>, false),
                ?H:set(This, <<"destroyed">>, false),
                This
            end, EE),
            ?H:method(Ctor, <<"setHeader">>, fun(This, Args) ->
                Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Val = ?H:arg(Args, 1),
                St = ?H:obj_state_get(client_req, This),
                Hdrs = maps:get(headers, St),
                ?H:obj_state_put(client_req, This, St#{headers => Hdrs#{string:lowercase(Name) => {Name, Val}}}),
                This
            end),
            ?H:method(Ctor, <<"getHeader">>, fun(This, Args) ->
                Lower = string:lowercase(?H:to_bin(?H:arg(Args, 0, <<>>))),
                St = ?H:obj_state_get(client_req, This),
                case maps:find(Lower, maps:get(headers, St)) of
                    {ok, {_, V}} -> V;
                    error -> undefined
                end
            end),
            ?H:method(Ctor, <<"removeHeader">>, fun(This, Args) ->
                Lower = string:lowercase(?H:to_bin(?H:arg(Args, 0, <<>>))),
                St = ?H:obj_state_get(client_req, This),
                ?H:obj_state_put(client_req, This, St#{headers => maps:remove(Lower, maps:get(headers, St))}),
                undefined
            end),
            ?H:method(Ctor, <<"write">>, fun(This, Args) ->
                {ChunkBin, Cb} = parse_write_args(Args),
                St = ?H:obj_state_get(client_req, This),
                ?H:obj_state_put(client_req, This, St#{chunks => [ChunkBin | maps:get(chunks, St)]}),
                case ?H:is_callable(Cb) of
                    true -> ?H:next_tick(fun() -> ?H:call(Cb, This, []) end);
                    false -> ok
                end,
                true
            end),
            ?H:method(Ctor, <<"end">>, fun(This, Args) ->
                {DataOpt, Enc, Cb} = parse_end_args(Args),
                St0 = ?H:obj_state_get(client_req, This),
                case maps:get(sent, St0, false) of
                    true ->
                        This;
                    false ->
                        Chunks0 = maps:get(chunks, St0),
                        Chunks1 = case DataOpt of
                            undefined -> Chunks0;
                            D ->
                                B = case is_binary(D) of
                                    true -> ?H:encode_bytes(D, Enc);
                                    false -> ?H:to_bytes(D, Enc)
                                end,
                                [B | Chunks0]
                        end,
                        BodyBin = iolist_to_binary(lists:reverse(Chunks1)),
                        ?H:obj_state_put(client_req, This, St0#{sent => true, chunks => []}),
                        ?H:set(This, <<"writableEnded">>, true),
                        case ?H:is_callable(Cb) of
                            true -> schedule_http_tick(fun() -> ?H:call(Cb, This, []) end);
                            false -> ok
                        end,
                        execute_client_request(This, St0, BodyBin),
                        This
                end
            end),
            ?H:method(Ctor, <<"abort">>, fun(This, _Args) ->
                close_client_req_sock(This),
                ?H:set(This, <<"aborted">>, true),
                ?H:set(This, <<"destroyed">>, true),
                ?EV:emit(This, <<"abort">>, []),
                ?EV:emit(This, <<"close">>, []),
                undefined
            end),
            ?H:method(Ctor, <<"destroy">>, fun(This, Args) ->
                Err = ?H:arg(Args, 0),
                close_client_req_sock(This),
                ?H:set(This, <<"destroyed">>, true),
                case ?H:is_nullish(Err) of
                    false -> ?EV:emit(This, <<"error">>, [Err]);
                    true -> ok
                end,
                ?EV:emit(This, <<"close">>, []),
                This
            end),
            ?H:method(Ctor, <<"setTimeout">>, fun(This, Args) ->
                Ms = ?H:to_int(?H:arg(Args, 0), 30000),
                Cb = ?H:arg(Args, 1),
                St = ?H:obj_state_get(client_req, This),
                ?H:obj_state_put(client_req, This, St#{timeout => Ms}),
                case ?H:is_callable(Cb) of
                    true -> ?H:call_method(This, <<"once">>, [<<"timeout">>, Cb]);
                    false -> ok
                end,
                This
            end),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:set_props(Proto, [
                {<<"writableEnded">>, false},
                {<<"aborted">>, false},
                {<<"destroyed">>, false}
            ]),
            ?H:pt_put(proto_client_request, Proto),
            ?H:pt_put(ctor_client_request, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

do_http_request(DefaultTls, Args) ->
    {ReqSpec, Cb} = parse_request_args(DefaultTls, Args),
    ReqObj = ?H:new_obj_proto(client_request_proto(), []),
    ?H:obj_state_put(client_req, ReqObj, ReqSpec#{
        chunks => [],
        sent => false
    }),
    case ?H:is_callable(Cb) of
        true ->
            ?H:obj_state_put(ee_state, ReqObj, #{
                listeners => #{<<"response">> => [{Cb, true}]},
                order => [<<"response">>],
                max_listeners => 10
            });
        false -> ok
    end,
    ReqObj.

do_http_get(DefaultTls, Args) ->
    {ReqSpec, Cb} = parse_request_args(DefaultTls, Args),
    ReqObj = ?H:new_obj_proto(client_request_proto(), [
        {<<"writableEnded">>, true}
    ]),
    ?H:obj_state_put(client_req, ReqObj, ReqSpec#{
        chunks => [],
        sent => true
    }),
    case ?H:is_callable(Cb) of
        true ->
            ?H:obj_state_put(ee_state, ReqObj, #{
                listeners => #{<<"response">> => [{Cb, true}]},
                order => [<<"response">>],
                max_listeners => 10
            });
        false -> ok
    end,
    execute_client_request(ReqObj, ReqSpec, <<>>),
    ReqObj.

close_client_req_sock(ReqObj) ->
    case ?H:obj_state_get(client_req_sock, ReqObj) of
        {Transport, Sock} ->
            ?H:obj_state_put(client_req_sock, ReqObj, closed),
            transport_close(Transport, Sock);
        _ ->
            ok
    end.

is_streaming_response(HdrPairs, IsHead, StatusCode) ->
    NoBody = IsHead orelse StatusCode =:= 204 orelse StatusCode =:= 304 orelse (StatusCode >= 100 andalso StatusCode < 200),
    case NoBody of
        true ->
            false;
        false ->
            IsChunked = case find_header_ci(<<"transfer-encoding">>, HdrPairs) of
                undefined -> false;
                TE -> binary:match(fast_lower(TE), <<"chunked">>) =/= nomatch
            end,
            IsEventStream = case find_header_ci(<<"content-type">>, HdrPairs) of
                undefined -> false;
                CT -> binary:match(fast_lower(CT), <<"text/event-stream">>) =/= nomatch
            end,
            HasCL = find_header_ci(<<"content-length">>, HdrPairs) =/= undefined,
            IsChunked orelse IsEventStream orelse (not HasCL)
    end.

make_streaming_incoming_message(StatusCode, StatusMsg, Ver, HdrPairs, Transport, Sock) ->
    Res = case Ver of
        <<"1.1">> ->
            ?H:new_obj_proto(incoming_message_proto(), [
                {<<"statusCode">>, StatusCode},
                {<<"statusMessage">>, StatusMsg}
            ]);
        _ ->
            {Maj, Min} = parse_http_version(Ver),
            ?H:new_obj_proto(incoming_message_proto(), [
                {<<"httpVersion">>, Ver},
                {<<"httpVersionMajor">>, Maj},
                {<<"httpVersionMinor">>, Min},
                {<<"statusCode">>, StatusCode},
                {<<"statusMessage">>, StatusMsg}
            ])
    end,
    ?H:obj_state_put(im_meta, Res, {HdrPairs, <<>>, stream_init}),
    ?H:obj_state_put(im_client_sock, Res, {Transport, Sock}),
    ?H:obj_state_put(readable_state, Res, #{
        buffer => [],
        buffer_back => [],
        ended => false,
        end_emitted => false,
        flowing => false,
        paused => false,
        destroyed => false,
        encoding => undefined,
        object_mode => false,
        reading => false
    }),
    ?EV:add_listener(Res, <<"end">>, im_on_end_fn()),
    Res.

execute_client_request(ReqObj, ReqSpec, BodyBin) ->
    sunbeam_rt:escape_req_arena(),
    sunbeam_event_loop:enter_active_proc(),
    HasRespAtStart = ?EV:get_listeners(ReqObj, <<"response">>) =/= [],
    spawn(fun() ->
        case perform_raw_http_request_head(ReqSpec#{body => BodyBin}) of
            {ok, #{status := Status, status_text := StatusText, version := Ver, headers := HdrPairs,
                   rest_bin := RestBin, sock := Sock, transport := Transport, is_head := IsHead,
                   want_keep_alive := WantKeepAlive, host := Host, port := Port, timeout := Timeout,
                   from_pool := FromPool}} ->
                case is_streaming_response(HdrPairs, IsHead, Status) of
                    true ->
                        ?H:obj_state_put(client_req_sock, ReqObj, {Transport, Sock}),
                        ResMsg = make_streaming_incoming_message(Status, StatusText, Ver, HdrPairs, Transport, Sock),
                        %% Emit 'response' FIRST and wait until JS attaches res.on('data')/'end' before pumping chunks!
                        Self = self(),
                        AckRef = make_ref(),
                        ?H:post_callback(fun() ->
                            case ?H:get(ReqObj, <<"destroyed">>, false) of
                                true -> ok;
                                false -> ?EV:emit(ReqObj, <<"response">>, [ResMsg])
                            end,
                            Self ! {resp_emitted, AckRef}
                        end),
                        receive {resp_emitted, AckRef} -> ok after 10000 -> ok end,
                        IsChunked = case find_header_ci(<<"transfer-encoding">>, HdrPairs) of
                            undefined -> false;
                            TE -> binary:match(fast_lower(TE), <<"chunked">>) =/= nomatch
                        end,
                        PushChunk = fun(ChunkBin) ->
                            case ?H:get(ReqObj, <<"destroyed">>, false) orelse ?H:get(ResMsg, <<"destroyed">>, false) of
                                true -> stop;
                                false ->
                                    Buf = sunbeam_node_buffer:from_binary(ChunkBin),
                                    ?H:post_callback(fun() ->
                                        case ?H:get(ResMsg, <<"destroyed">>, false) of
                                            true -> ok;
                                            false -> _ = sunbeam_node_stream:readable_push(ResMsg, Buf, undefined)
                                        end
                                    end),
                                    ok
                            end
                        end,
                        pump_streaming_http_body(Sock, Transport, RestBin, IsChunked, Timeout, PushChunk),
                        transport_close(Transport, Sock),
                        ?H:post_callback(fun() ->
                            case ?H:get(ResMsg, <<"destroyed">>, false) of
                                true -> ok;
                                false -> _ = sunbeam_node_stream:readable_push(ResMsg, null, undefined)
                            end
                        end),
                        sunbeam_event_loop:leave_active_proc();
                    false ->
                        %% Fast buffered Content-Length / NoBody path with HTTP keep-alive connection pooling!
                        NoBody = IsHead orelse Status =:= 204 orelse Status =:= 304 orelse (Status >= 100 andalso Status < 200),
                        BodyRes = read_http_body(Sock, Transport, HdrPairs, RestBin, NoBody, false, Timeout),
                        Prepared = case BodyRes of
                            {ok, RespBody, Trailing, BodyReusable} ->
                                RespConn = find_header_ci(<<"connection">>, HdrPairs),
                                CanReuse = BodyReusable andalso
                                    (Trailing =:= <<>>) andalso
                                    (Ver =:= <<"1.1">>) andalso
                                    (RespConn =:= undefined orelse fast_lower(RespConn) =/= <<"close">>),
                                case {CanReuse, WantKeepAlive, Transport} of
                                    {true, true, gen_tcp} ->
                                        case FromPool of
                                            true -> http_pool_checkin_pooled(Host, Port, Sock);
                                            false -> http_pool_checkin(Host, Port, Sock)
                                        end;
                                    _ ->
                                        transport_close(Transport, Sock)
                                end,
                                PreBody = case byte_size(RespBody) > 0 of
                                    true -> sunbeam_node_buffer:from_binary(RespBody);
                                    false -> <<>>
                                end,
                                {ok, make_incoming_message_res(Status, StatusText, Ver, HdrPairs, PreBody)};
                            {error, Reason} ->
                                transport_close(Transport, Sock),
                                {error, Reason}
                        end,
                        deliver_buffered_client_response(ReqObj, Prepared, HasRespAtStart)
                end;
            {error, Reason} ->
                deliver_buffered_client_response(ReqObj, {error, Reason}, HasRespAtStart)
        end
    end).

deliver_buffered_client_response(ReqObj, Prepared, HasRespAtStart) ->
    case {Prepared, HasRespAtStart} of
        {{ok, ResMsg}, true} ->
            %% Execute client response + body drain directly on this BEAM core
            %% (16-core parallel client delivery, zero single-thread funnel!)
            erlang:put(sunbeam_http_local_ticks, []),
            try
                case ?H:get(ReqObj, <<"destroyed">>, false) of
                    true -> ok;
                    false ->
                        ?EV:emit(ReqObj, <<"response">>, [ResMsg]),
                        drain_http_local_ticks()
                end
            catch
                throw:{ts_throw, CbErr} ->
                    ?H:post_callback(fun() -> sunbeam_rt:throw_js(CbErr) end);
                Class:ErrReason:Stack ->
                    JsE = sunbeam_rt:catch_error(Class, ErrReason, Stack),
                    ?H:post_callback(fun() -> sunbeam_rt:throw_js(JsE) end)
            after
                erlang:erase(sunbeam_http_local_ticks),
                sunbeam_event_loop:leave_active_proc()
            end;
        _ ->
            ?H:post_callback(fun() ->
                sunbeam_event_loop:leave_active_proc(),
                case ?H:get(ReqObj, <<"destroyed">>, false) of
                    true -> ok;
                    false ->
                        case Prepared of
                            {ok, ResMsg2} ->
                                ?EV:emit(ReqObj, <<"response">>, [ResMsg2]);
                            {error, Reason2} ->
                                Err = ?H:make_sys_error(?H:posix_code(Reason2), <<"connect">>, undefined, ?H:posix_message(Reason2)),
                                ?EV:emit(ReqObj, <<"error">>, [Err]),
                                ?EV:emit(ReqObj, <<"close">>, [])
                        end
                end
            end)
    end.

pump_streaming_http_body(Sock, Transport, InitBuf, true, Timeout, PushChunk) ->
    pump_chunked_stream(Sock, Transport, InitBuf, Timeout, PushChunk);
pump_streaming_http_body(Sock, Transport, InitBuf, false, Timeout, PushChunk) ->
    Cont = case byte_size(InitBuf) > 0 of
        true -> PushChunk(InitBuf);
        false -> ok
    end,
    case Cont of
        stop -> ok;
        ok -> pump_raw_stream(Sock, Transport, Timeout, PushChunk)
    end.

pump_raw_stream(Sock, Transport, Timeout, PushChunk) ->
    case transport_recv(Transport, Sock, Timeout) of
        {ok, Chunk} when byte_size(Chunk) > 0 ->
            case PushChunk(Chunk) of
                ok -> pump_raw_stream(Sock, Transport, Timeout, PushChunk);
                stop -> ok
            end;
        {ok, <<>>} ->
            pump_raw_stream(Sock, Transport, Timeout, PushChunk);
        {error, _} ->
            ok
    end.

pump_chunked_stream(Sock, Transport, Buf, Timeout, PushChunk) ->
    case binary:match(Buf, <<"\r\n">>) of
        {Pos, 2} ->
            SizeLine = binary:part(Buf, 0, Pos),
            AfterLine = binary:part(Buf, Pos + 2, byte_size(Buf) - Pos - 2),
            HexPart = case binary:split(SizeLine, <<";">>) of
                [H | _] -> string:trim(H);
                _ -> string:trim(SizeLine)
            end,
            ChunkLen = try binary_to_integer(HexPart, 16) catch _:_ -> 0 end,
            case ChunkLen of
                0 ->
                    ok;
                N ->
                    Need = N + 2,
                    case read_at_least(Sock, Transport, AfterLine, Need, Timeout) of
                        {ok, FullBuf} ->
                            ChunkData = binary:part(FullBuf, 0, N),
                            Remaining = binary:part(FullBuf, Need, byte_size(FullBuf) - Need),
                            case PushChunk(ChunkData) of
                                ok -> pump_chunked_stream(Sock, Transport, Remaining, Timeout, PushChunk);
                                stop -> ok
                            end;
                        {error, _} ->
                            ok
                    end
            end;
        nomatch ->
            case transport_recv(Transport, Sock, Timeout) of
                {ok, More} ->
                    pump_chunked_stream(Sock, Transport, <<Buf/binary, More/binary>>, Timeout, PushChunk);
                {error, _} ->
                    ok
            end
    end.

perform_raw_http_request_head(Spec) ->
    IsTls = maps:get(is_tls, Spec, false),
    Host = maps:get(hostname, Spec, <<"127.0.0.1">>),
    Port = maps:get(port, Spec, case IsTls of true -> 443; false -> 80 end),
    Path = maps:get(path, Spec, <<"/">>),
    Method = fast_upper_method(maps:get(method, Spec, <<"GET">>)),
    HdrsMap = maps:get(headers, Spec, #{}),
    BodyBin = maps:get(body, Spec, <<>>),
    Timeout = maps:get(timeout, Spec, 30000),
    RejectUnauth = maps:get(reject_unauth, Spec, true),
    IsHead = Method =:= <<"HEAD">>,
    WantKeepAlive = (not IsTls) andalso (case maps:find(<<"connection">>, HdrsMap) of
        {ok, {_, CV}} -> fast_lower(?H:to_bin(CV)) =/= <<"close">>;
        error -> true
    end),
    RawReq = encode_http_request(Method, Path, Host, Port, IsTls, HdrsMap, BodyBin, WantKeepAlive),
    case WantKeepAlive of
        true ->
            case http_pool_checkout(Host, Port) of
                {ok, PooledSock} ->
                    case send_and_recv_http_head(PooledSock, gen_tcp, RawReq, Timeout) of
                        {ok, Ver, StatusCode, StatusText, HdrPairs, RestBin} ->
                            {ok, #{
                                version => Ver, status => StatusCode, status_text => StatusText,
                                headers => HdrPairs, rest_bin => RestBin,
                                sock => PooledSock, transport => gen_tcp, is_head => IsHead,
                                want_keep_alive => true, host => Host, port => Port,
                                timeout => Timeout, from_pool => true
                            }};
                        {error, _} ->
                            try gen_tcp:close(PooledSock) catch _:_ -> ok end,
                            perform_fresh_http_head(Host, Port, IsTls, RejectUnauth, RawReq, IsHead, Timeout, true)
                    end;
                none ->
                    perform_fresh_http_head(Host, Port, IsTls, RejectUnauth, RawReq, IsHead, Timeout, true)
            end;
        false ->
            perform_fresh_http_head(Host, Port, IsTls, RejectUnauth, RawReq, IsHead, Timeout, false)
    end.

perform_fresh_http_head(Host, Port, IsTls, RejectUnauth, RawReq, IsHead, Timeout, WantKeepAlive) ->
    HostStr = binary_to_list(Host),
    ConnRes = case IsTls of
        false ->
            gen_tcp:connect(HostStr, Port, [binary, {packet, raw}, {active, false}, {nodelay, true}, {exit_on_close, false}], Timeout);
        true ->
            _ = application:ensure_all_started(ssl),
            SslOpts = build_tls_client_opts(HostStr, RejectUnauth),
            ssl:connect(HostStr, Port, SslOpts, Timeout)
    end,
    case ConnRes of
        {ok, Sock} ->
            Transport = case IsTls of true -> ssl; false -> gen_tcp end,
            case send_and_recv_http_head(Sock, Transport, RawReq, Timeout) of
                {ok, Ver, StatusCode, StatusText, HdrPairs, RestBin} ->
                    {ok, #{
                        version => Ver, status => StatusCode, status_text => StatusText,
                        headers => HdrPairs, rest_bin => RestBin,
                        sock => Sock, transport => Transport, is_head => IsHead,
                        want_keep_alive => WantKeepAlive, host => Host, port => Port,
                        timeout => Timeout, from_pool => false
                    }};
                {error, Reason} ->
                    transport_close(Transport, Sock),
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

send_and_recv_http_head(Sock, Transport, RawReq, Timeout) ->
    case transport_send(Transport, Sock, RawReq) of
        ok ->
            HeadRes = case ?H:nif_loaded() of
                true -> read_http_response_nif(Sock, Transport, <<>>, Timeout);
                false ->
                    case read_until_header_end(Sock, Transport, <<>>, Timeout) of
                        {ok, HeaderBin, RestBin} ->
                            case parse_response_head(HeaderBin) of
                                {ok, V, SC, ST, H} -> {ok, V, SC, ST, H, RestBin};
                                {error, R} -> {error, R}
                            end;
                        {error, R} -> {error, R}
                    end
            end,
            case HeadRes of
                {ok, Ver, StatusCode, StatusText0, HdrPairs, RestBin1} ->
                    StatusText = case StatusText0 of
                        <<>> -> status_text_for(StatusCode);
                        _ -> StatusText0
                    end,
                    {ok, Ver, StatusCode, StatusText, HdrPairs, RestBin1};
                {error, R1} ->
                    {error, R1}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

-define(HTTP_POOL_TAB, sunbeam_http_pool).

ensure_http_pool() ->
    case persistent_term:get(sunbeam_http_pool_owner, undefined) of
        OwnerPid when is_pid(OwnerPid) ->
            OwnerPid;
        undefined ->
            case ets:whereis(?HTTP_POOL_TAB) of
                undefined ->
                    Self = self(),
                    Tag = make_ref(),
                    Owner = spawn(fun() ->
                        try
                            ets:new(?HTTP_POOL_TAB, [
                                named_table,
                                public,
                                ordered_set,
                                {read_concurrency, true},
                                {write_concurrency, auto}
                            ]),
                            Self ! {Tag, ok},
                            sunbeam_gc:mark_quiescent(undefined),
                            receive stop -> ok end
                        catch
                            error:badarg -> Self ! {Tag, existing}
                        end
                    end),
                    receive
                        {Tag, ok} ->
                            persistent_term:put(sunbeam_http_pool_owner, Owner),
                            Owner;
                        {Tag, existing} ->
                            ExistingOwner = ets:info(?HTTP_POOL_TAB, owner),
                            if is_pid(ExistingOwner) -> persistent_term:put(sunbeam_http_pool_owner, ExistingOwner); true -> ok end,
                            ExistingOwner
                    end;
                _ ->
                    ExistingOwner = ets:info(?HTTP_POOL_TAB, owner),
                    if is_pid(ExistingOwner) -> persistent_term:put(sunbeam_http_pool_owner, ExistingOwner); true -> ok end,
                    ExistingOwner
            end
    end.

http_pool_checkout(Host, Port) ->
    _ = ensure_http_pool(),
    http_pool_take_next(Host, Port, {Host, Port, 0}).

http_pool_take_next(Host, Port, Cursor) ->
    try ets:next(?HTTP_POOL_TAB, Cursor) of
        {Host, Port, _Seq} = Key ->
            case ets:take(?HTTP_POOL_TAB, Key) of
                [{_, Sock}] ->
                    {ok, Sock};
                [] ->
                    http_pool_take_next(Host, Port, Key)
            end;
        _ ->
            none
    catch
        error:badarg -> none
    end.

http_pool_checkin_pooled(Host, Port, Sock) ->
    Seq = erlang:unique_integer([monotonic, positive]),
    try ets:insert(?HTTP_POOL_TAB, {{Host, Port, Seq}, Sock})
    catch error:badarg -> try gen_tcp:close(Sock) catch _:_ -> ok end
    end.

http_pool_checkin(Host, Port, Sock) ->
    OwnerPid = ensure_http_pool(),
    case OwnerPid of
        Pid when is_pid(Pid) ->
            case gen_tcp:controlling_process(Sock, Pid) of
                ok ->
                    Seq = erlang:unique_integer([monotonic, positive]),
                    try ets:insert(?HTTP_POOL_TAB, {{Host, Port, Seq}, Sock})
                    catch error:badarg -> try gen_tcp:close(Sock) catch _:_ -> ok end
                    end;
                _ ->
                    try gen_tcp:close(Sock) catch _:_ -> ok end
            end;
        _ ->
            try gen_tcp:close(Sock) catch _:_ -> ok end
    end.

http_pool_close_port(Port) ->
    case ets:whereis(?HTTP_POOL_TAB) of
        undefined -> ok;
        _ ->
            try
                Matches = ets:match_object(?HTTP_POOL_TAB, {{'_', Port, '_'}, '_'}),
                lists:foreach(fun({Key, Sock}) ->
                    ets:delete(?HTTP_POOL_TAB, Key),
                    try gen_tcp:close(Sock) catch _:_ -> ok end
                end, Matches)
            catch
                _:_ -> ok
            end
    end.

encode_http_request(<<"GET">>, Path, Host, Port, false, HdrsMap, <<>>, true) when map_size(HdrsMap) =:= 0 ->
    HostVal = case Port of
        80 -> Host;
        _ -> [Host, <<":">>, integer_to_binary(Port)]
    end,
    [<<"GET ">>, Path, <<" HTTP/1.1\r\nHost: ">>, HostVal, <<"\r\nConnection: keep-alive\r\n\r\n">>];
encode_http_request(Method, Path, Host, Port, IsTls, HdrsMap, BodyBin, WantKeepAlive) ->
    ReqLine = [Method, <<" ">>, Path, <<" HTTP/1.1\r\n">>],
    HostHdr = case maps:is_key(<<"host">>, HdrsMap) of
        true -> [];
        false ->
            DefaultPort = case IsTls of true -> 443; false -> 80 end,
            HostVal = case Port =:= DefaultPort of
                true -> Host;
                false -> [Host, <<":">>, integer_to_binary(Port)]
            end,
            [<<"Host: ">>, HostVal, <<"\r\n">>]
    end,
    ConnHdr = case maps:is_key(<<"connection">>, HdrsMap) of
        true -> [];
        false ->
            case WantKeepAlive of
                true -> <<"Connection: keep-alive\r\n">>;
                false -> <<"Connection: close\r\n">>
            end
    end,
    CLHdr = case maps:is_key(<<"content-length">>, HdrsMap) orelse maps:is_key(<<"transfer-encoding">>, HdrsMap) of
        true -> [];
        false ->
            case byte_size(BodyBin) > 0 orelse lists:member(Method, [<<"POST">>, <<"PUT">>, <<"PATCH">>]) of
                true -> [<<"Content-Length: ">>, integer_to_binary(byte_size(BodyBin)), <<"\r\n">>];
                false -> []
            end
    end,
    CustomHdrs = maps:fold(fun(_Lower, {OrigName, Val}, Acc) ->
        [format_header_lines(OrigName, Val) | Acc]
    end, [], HdrsMap),
    [ReqLine, HostHdr, ConnHdr, CLHdr, CustomHdrs, <<"\r\n">>, BodyBin].

%%====================================================================
%% 5. HTTP/1.1 Wire Parser (Requests, Responses, Chunked Encoding)
%%====================================================================

pat_crlf2() ->
    case persistent_term:get(sunbeam_http_pat_crlf2, undefined) of
        undefined ->
            P = binary:compile_pattern(<<"\r\n\r\n">>),
            persistent_term:put(sunbeam_http_pat_crlf2, P),
            P;
        P -> P
    end.

pat_crlf() ->
    case persistent_term:get(sunbeam_http_pat_crlf, undefined) of
        undefined ->
            P = binary:compile_pattern(<<"\r\n">>),
            persistent_term:put(sunbeam_http_pat_crlf, P),
            P;
        P -> P
    end.

pat_colon() ->
    case persistent_term:get(sunbeam_http_pat_colon, undefined) of
        undefined ->
            P = binary:compile_pattern(<<":">>),
            persistent_term:put(sunbeam_http_pat_colon, P),
            P;
        P -> P
    end.

pat_space() ->
    case persistent_term:get(sunbeam_http_pat_space, undefined) of
        undefined ->
            P = binary:compile_pattern(<<" ">>),
            persistent_term:put(sunbeam_http_pat_space, P),
            P;
        P -> P
    end.

fast_lower_hdr(<<"Content-Type">>) -> <<"content-type">>;
fast_lower_hdr(<<"content-type">>) -> <<"content-type">>;
fast_lower_hdr(<<"Content-Length">>) -> <<"content-length">>;
fast_lower_hdr(<<"content-length">>) -> <<"content-length">>;
fast_lower_hdr(<<"Connection">>) -> <<"connection">>;
fast_lower_hdr(<<"connection">>) -> <<"connection">>;
fast_lower_hdr(<<"Host">>) -> <<"host">>;
fast_lower_hdr(<<"host">>) -> <<"host">>;
fast_lower_hdr(<<"Accept">>) -> <<"accept">>;
fast_lower_hdr(<<"User-Agent">>) -> <<"user-agent">>;
fast_lower_hdr(<<"Transfer-Encoding">>) -> <<"transfer-encoding">>;
fast_lower_hdr(<<"transfer-encoding">>) -> <<"transfer-encoding">>;
fast_lower_hdr(<<"Keep-Alive">>) -> <<"keep-alive">>;
fast_lower_hdr(<<"keep-alive">>) -> <<"keep-alive">>;
fast_lower_hdr(<<"close">>) -> <<"close">>;
fast_lower_hdr(<<"Close">>) -> <<"close">>;
fast_lower_hdr(Bin) -> fast_lower(Bin).

fast_lower(Bin) when is_binary(Bin) ->
    case ?H:nif_loaded() of
        true -> sunbeam_nif:ascii_lowercase(Bin);
        false -> <<<<(if C >= $A, C =< $Z -> C + 32; true -> C end)>> || <<C>> <= Bin>>
    end.

transport_recv({srv, gen_tcp}, Sock, Timeout) ->
    http_srv_recv_raw_tcp(Sock, Timeout);
transport_recv({srv, {nif_tls, SslRes}}, Sock, Timeout) ->
    nif_tls_srv_recv(Sock, SslRes, Timeout);
transport_recv({srv, ssl}, Sock, Timeout) ->
    ssl:recv(Sock, 0, Timeout);
transport_recv(gen_tcp, Sock, Timeout) ->
    gen_tcp:recv(Sock, 0, Timeout);
transport_recv(ssl, Sock, Timeout) ->
    ssl:recv(Sock, 0, Timeout);
transport_recv({nif_tls, SslRes}, Sock, Timeout) ->
    nif_tls_recv(Sock, SslRes, Timeout).

http_srv_recv_raw_tcp(Sock, Timeout) ->
    receive
        {tcp, Sock, Chunk} ->
            {ok, Chunk};
        {tcp_passive, Sock} ->
            case inet:setopts(Sock, [{active, 100}]) of
                ok -> http_srv_recv_raw_tcp(Sock, Timeout);
                {error, Reason} -> {error, Reason}
            end;
        {tcp_closed, Sock} ->
            {error, closed};
        {tcp_error, Sock, Reason} ->
            {error, Reason}
    after Timeout ->
        {error, timeout}
    end.

nif_tls_srv_recv(Sock, SslRes, Timeout) ->
    case http_srv_recv_raw_tcp(Sock, Timeout) of
        {ok, CipherIn} ->
            case sunbeam_nif:tls_feed_and_read(SslRes, CipherIn) of
                {ok, Plain, CipherOut, _Done} ->
                    case CipherOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, CipherOut)
                    end,
                    case Plain of
                        <<>> -> nif_tls_srv_recv(Sock, SslRes, Timeout);
                        _ -> {ok, Plain}
                    end;
                {closed, Plain, CipherOut} ->
                    case CipherOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, CipherOut)
                    end,
                    case Plain of
                        <<>> -> {error, closed};
                        _ -> {ok, Plain}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

nif_tls_recv(Sock, SslRes, Timeout) ->
    case gen_tcp:recv(Sock, 0, Timeout) of
        {ok, CipherIn} ->
            case sunbeam_nif:tls_feed_and_read(SslRes, CipherIn) of
                {ok, Plain, CipherOut, _Done} ->
                    case CipherOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, CipherOut)
                    end,
                    case Plain of
                        <<>> -> nif_tls_recv(Sock, SslRes, Timeout);
                        _ -> {ok, Plain}
                    end;
                {closed, Plain, CipherOut} ->
                    case CipherOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, CipherOut)
                    end,
                    case Plain of
                        <<>> -> {error, closed};
                        _ -> {ok, Plain}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

transport_send(gen_tcp, Sock, Data) ->
    gen_tcp:send(Sock, Data);
transport_send(ssl, Sock, Data) ->
    ssl:send(Sock, Data);
transport_send({nif_tls, SslRes}, Sock, Data) ->
    case sunbeam_nif:tls_write(SslRes, Data) of
        {ok, <<>>} -> ok;
        {ok, CipherOut} -> gen_tcp:send(Sock, CipherOut);
        {error, Reason} -> {error, Reason}
    end.

transport_close(gen_tcp, Sock) ->
    try gen_tcp:close(Sock) catch _:_ -> ok end;
transport_close(ssl, Sock) ->
    try ssl:close(Sock) catch _:_ -> ok end;
transport_close({nif_tls, SslRes}, Sock) ->
    try
        case sunbeam_nif:tls_shutdown(SslRes) of
            {ok, <<>>} -> ok;
            {ok, CipherOut} -> _ = gen_tcp:send(Sock, CipherOut);
            _ -> ok
        end
    catch _:_ -> ok
    end,
    try gen_tcp:close(Sock) catch _:_ -> ok end.

read_http_request_or_upgrade(Sock, Transport, InitBuf, Timeout) ->
    SrvTransport = {srv, Transport},
    HeadRes = case ?H:nif_loaded() of
        true -> read_http_request_nif(Sock, SrvTransport, InitBuf, Timeout);
        false ->
            case read_until_header_end(Sock, SrvTransport, InitBuf, Timeout) of
                {ok, HeaderBin, RestBin} ->
                    case parse_request_head(HeaderBin) of
                        {ok, M, U, V, H} -> {ok, M, U, V, H, extract_req_framing(H), RestBin};
                        {error, R} -> {error, R}
                    end;
                {error, R} -> {error, R}
            end
    end,
    case HeadRes of
        {ok, Method, Url, Ver, HdrPairs, {UpgradeVal, CLVal, IsChunked, ConnMode}, RestBin1} ->
            case UpgradeVal of
                undefined ->
                    BodyRes = case IsChunked of
                        true ->
                            case read_chunked_body(Sock, SrvTransport, RestBin1, [], Timeout) of
                                {ok, BodyBin} -> {ok, BodyBin, <<>>};
                                {error, R2} -> {error, R2}
                            end;
                        false ->
                            case CLVal of
                                undefined -> {ok, <<>>, RestBin1};
                                0 -> {ok, <<>>, RestBin1};
                                Len when is_integer(Len) ->
                                    read_exact_len(Sock, SrvTransport, RestBin1, Len, Timeout);
                                CLBin when is_binary(CLBin) ->
                                    Len = parse_int_safe(trim_ascii_ws(CLBin), 0),
                                    read_exact_len(Sock, SrvTransport, RestBin1, Len, Timeout)
                            end
                    end,
                    case BodyRes of
                        {ok, BodyBin1, Trailing} ->
                            {ok, Method, Url, Ver, HdrPairs, BodyBin1, Trailing, ConnMode};
                        {error, R3} -> {error, R3}
                    end;
                _ ->
                    {upgrade, #{
                        method => Method,
                        url => Url,
                        version => Ver,
                        headers => HdrPairs,
                        head => RestBin1,
                        conn_mode => ConnMode
                    }}
            end;
        {error, R1} -> {error, R1}
    end.

%% Single-pass fallback header framing extraction (used when NIF is unavailable
%% or before http_parse_request_ex/1 is loaded).
extract_req_framing(HdrPairs) ->
    extract_req_framing(HdrPairs, undefined, undefined, false, default).

extract_req_framing([], Up, CL, Chunked, Conn) ->
    {Up, CL, Chunked, Conn};
extract_req_framing([{K, V} | Rest], Up, CL, Chunked, Conn) ->
    case fast_lower_hdr(K) of
        <<"upgrade">> when Up =:= undefined ->
            extract_req_framing(Rest, V, CL, Chunked, Conn);
        <<"content-length">> when CL =:= undefined ->
            extract_req_framing(Rest, Up, V, Chunked, Conn);
        <<"transfer-encoding">> when Chunked =:= false ->
            IsCh = binary:match(fast_lower(V), <<"chunked">>) =/= nomatch,
            extract_req_framing(Rest, Up, CL, IsCh, Conn);
        <<"connection">> when Conn =:= default ->
            CMode = case fast_lower_hdr(V) of
                <<"close">> -> close;
                <<"keep-alive">> -> keep_alive;
                _ -> default
            end,
            extract_req_framing(Rest, Up, CL, Chunked, CMode);
        _ ->
            extract_req_framing(Rest, Up, CL, Chunked, Conn)
    end.

read_http_request_nif(Sock, {srv, {nif_tls, SslRes}} = Transport, <<>>, Timeout) ->
    read_http_request_nif_tls(Sock, SslRes, Transport, Timeout);
read_http_request_nif(Sock, Transport, <<>>, Timeout) ->
    case transport_recv(Transport, Sock, Timeout) of
        {ok, Chunk} -> read_http_request_nif(Sock, Transport, Chunk, Timeout);
        {error, Reason} -> {error, Reason}
    end;
read_http_request_nif(Sock, Transport, Acc, Timeout) ->
    case sunbeam_nif:http_parse_request_ex(Acc) of
        {ok, Method, Target, Ver, Hdrs, FramingMeta, RestBin} ->
            case byte_size(Acc) - byte_size(RestBin) > 65536 of
                true -> {error, header_too_large};
                false -> {ok, Method, Target, Ver, Hdrs, FramingMeta, RestBin}
            end;
        incomplete ->
            case byte_size(Acc) > 65536 of
                true ->
                    {error, header_too_large};
                false ->
                    case transport_recv(Transport, Sock, Timeout) of
                        {ok, Chunk} -> read_http_request_nif(Sock, Transport, <<Acc/binary, Chunk/binary>>, Timeout);
                        {error, Reason} -> {error, Reason}
                    end
            end;
        error ->
            {error, invalid_request_line}
    end.

%% Fused 1-NIF-call TLS 1.3 decrypt + HTTP/1.1 request head parse (0 intermediate plaintext binary alloc!)
read_http_request_nif_tls(Sock, SslRes, Transport, Timeout) ->
    case http_srv_recv_raw_tcp(Sock, Timeout) of
        {ok, CipherIn} ->
            case sunbeam_nif:tls_recv_and_parse_http(SslRes, CipherIn) of
                {ok, Method, Target, Ver, Hdrs, FramingMeta, RestPlain, HandshakeOut} ->
                    case HandshakeOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, HandshakeOut)
                    end,
                    {ok, Method, Target, Ver, Hdrs, FramingMeta, RestPlain};
                {raw, <<>>, HandshakeOut} ->
                    case HandshakeOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, HandshakeOut)
                    end,
                    read_http_request_nif_tls(Sock, SslRes, Transport, Timeout);
                {raw, PlainBin, HandshakeOut} ->
                    case HandshakeOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, HandshakeOut)
                    end,
                    read_http_request_nif(Sock, Transport, PlainBin, Timeout);
                {eof, <<>>, HandshakeOut} ->
                    case HandshakeOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, HandshakeOut)
                    end,
                    {error, closed};
                {eof, PlainBin, HandshakeOut} ->
                    case HandshakeOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, HandshakeOut)
                    end,
                    case sunbeam_nif:http_parse_request_ex(PlainBin) of
                        {ok, Method, Target, Ver, Hdrs, FramingMeta, RestBin} ->
                            {ok, Method, Target, Ver, Hdrs, FramingMeta, RestBin};
                        _ ->
                            {error, closed}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

read_http_response_nif(Sock, Transport, <<>>, Timeout) ->
    case transport_recv(Transport, Sock, Timeout) of
        {ok, Chunk} -> read_http_response_nif(Sock, Transport, Chunk, Timeout);
        {error, Reason} -> {error, Reason}
    end;
read_http_response_nif(Sock, Transport, Acc, Timeout) ->
    case sunbeam_nif:http_parse_response(Acc) of
        {ok, Ver, StatusCode, StatusText, Hdrs, RestBin} ->
            {ok, Ver, StatusCode, StatusText, Hdrs, RestBin};
        incomplete ->
            case transport_recv(Transport, Sock, Timeout) of
                {ok, Chunk} -> read_http_response_nif(Sock, Transport, <<Acc/binary, Chunk/binary>>, Timeout);
                {error, Reason} -> {error, Reason}
            end;
        error ->
            {error, invalid_status_line}
    end.

read_until_header_end(Sock, Transport, Acc, Timeout) ->
    case binary:match(Acc, pat_crlf2()) of
        {Pos, 4} ->
            HeaderPart = binary:part(Acc, 0, Pos),
            RestPart = binary:part(Acc, Pos + 4, byte_size(Acc) - Pos - 4),
            {ok, HeaderPart, RestPart};
        nomatch ->
            case transport_recv(Transport, Sock, Timeout) of
                {ok, Chunk} ->
                    NextAcc = case Acc of
                        <<>> -> Chunk;
                        _ -> <<Acc/binary, Chunk/binary>>
                    end,
                    read_until_header_end(Sock, Transport, NextAcc, Timeout);
                {error, Reason} ->
                    {error, Reason}
            end
    end.

parse_request_head(HeaderBin) ->
    case binary:split(HeaderBin, pat_crlf(), [global]) of
        [ReqLine | HdrLines] ->
            case binary:split(ReqLine, pat_space(), [global]) of
                [Method, Target, <<"HTTP/", Ver/binary>>] ->
                    {ok, Method, Target, Ver, parse_header_lines(HdrLines)};
                [Method, Target | _] ->
                    {ok, Method, Target, <<"1.1">>, parse_header_lines(HdrLines)};
                _ ->
                    {error, invalid_request_line}
            end;
        _ ->
            {error, empty_request}
    end.

parse_response_head(HeaderBin) ->
    case binary:split(HeaderBin, pat_crlf(), [global]) of
        [StatusLine | HdrLines] ->
            case binary:split(StatusLine, pat_space()) of
                [<<"HTTP/", Ver/binary>>, Rest] ->
                    {StatusCode, StatusText} = case binary:split(Rest, pat_space()) of
                        [CodeBin, TextBin] -> {parse_int_safe(CodeBin, 200), TextBin};
                        [CodeBin] ->
                            C = parse_int_safe(CodeBin, 200),
                            {C, status_text_for(C)}
                    end,
                    {ok, Ver, StatusCode, StatusText, parse_header_lines(HdrLines)};
                _ ->
                    {error, invalid_status_line}
            end;
        _ ->
            {error, empty_response}
    end.

parse_header_lines(Lines) ->
    PatColon = pat_colon(),
    lists:filtermap(fun(Line) ->
        case binary:split(Line, PatColon) of
            [Name, Val] ->
                {true, {trim_ascii_ws(Name), trim_ascii_ws(Val)}};
            _ ->
                false
        end
    end, Lines).

trim_ascii_ws(<<C, Rest/binary>>) when C =:= $\s; C =:= $\t ->
    trim_ascii_ws(Rest);
trim_ascii_ws(Bin) ->
    trim_ascii_ws_end(Bin, byte_size(Bin)).

trim_ascii_ws_end(_Bin, 0) -> <<>>;
trim_ascii_ws_end(Bin, N) ->
    case binary:at(Bin, N - 1) of
        C when C =:= $\s; C =:= $\t -> trim_ascii_ws_end(Bin, N - 1);
        _ ->
            case N =:= byte_size(Bin) of
                true -> Bin;
                false -> binary:part(Bin, 0, N)
            end
    end.

read_http_body(_Sock, _Transport, _HdrPairs, RestBin, true, _IsReq, _Timeout) ->
    {ok, <<>>, RestBin, true};
read_http_body(Sock, Transport, HdrPairs, RestBin, false, IsReq, Timeout) ->
    TE = find_header_ci(<<"transfer-encoding">>, HdrPairs),
    CL = find_header_ci(<<"content-length">>, HdrPairs),
    case TE =/= undefined andalso binary:match(fast_lower(TE), <<"chunked">>) =/= nomatch of
        true ->
            case read_chunked_body(Sock, Transport, RestBin, [], Timeout) of
                {ok, BodyBin} -> {ok, BodyBin, <<>>, false};
                {error, R} -> {error, R}
            end;
        false ->
            case CL of
                undefined ->
                    case IsReq of
                        true -> {ok, <<>>, RestBin, true};
                        false ->
                            case read_until_eof(Sock, Transport, [RestBin], Timeout) of
                                {ok, BodyBin} -> {ok, BodyBin, <<>>, false};
                                {error, R} -> {error, R}
                            end
                    end;
                CLBin ->
                    Len = parse_int_safe(trim_ascii_ws(CLBin), 0),
                    case read_exact_len(Sock, Transport, RestBin, Len, Timeout) of
                        {ok, BodyBin, Trailing} -> {ok, BodyBin, Trailing, true};
                        {error, R} -> {error, R}
                    end
            end
    end.

read_exact_len(_Sock, _Transport, Buf, 0, _Timeout) ->
    {ok, <<>>, Buf};
read_exact_len(_Sock, _Transport, Buf, Len, _Timeout) when byte_size(Buf) =:= Len ->
    {ok, Buf, <<>>};
read_exact_len(_Sock, _Transport, Buf, Len, _Timeout) when byte_size(Buf) > Len ->
    {ok, binary:part(Buf, 0, Len), binary:part(Buf, Len, byte_size(Buf) - Len)};
read_exact_len(Sock, Transport, Buf, Len, Timeout) ->
    case transport_recv(Transport, Sock, Timeout) of
        {ok, Chunk} ->
            read_exact_len(Sock, Transport, <<Buf/binary, Chunk/binary>>, Len, Timeout);
        {error, closed} ->
            {ok, Buf, <<>>};
        {error, Reason} ->
            {error, Reason}
    end.

read_until_eof(Sock, Transport, Acc, Timeout) ->
    case transport_recv(Transport, Sock, Timeout) of
        {ok, Chunk} ->
            read_until_eof(Sock, Transport, [Chunk | Acc], Timeout);
        {error, closed} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {error, Reason} ->
            {error, Reason}
    end.

read_chunked_body(Sock, Transport, Buf, Acc, Timeout) ->
    case binary:match(Buf, <<"\r\n">>) of
        {Pos, 2} ->
            SizeLine = binary:part(Buf, 0, Pos),
            AfterLine = binary:part(Buf, Pos + 2, byte_size(Buf) - Pos - 2),
            HexPart = case binary:split(SizeLine, <<";">>) of
                [H | _] -> string:trim(H);
                _ -> string:trim(SizeLine)
            end,
            ChunkLen = try binary_to_integer(HexPart, 16) catch _:_ -> 0 end,
            case ChunkLen of
                0 ->
                    {ok, iolist_to_binary(lists:reverse(Acc))};
                N ->
                    Need = N + 2,
                    case read_at_least(Sock, Transport, AfterLine, Need, Timeout) of
                        {ok, FullBuf} ->
                            ChunkData = binary:part(FullBuf, 0, N),
                            Remaining = binary:part(FullBuf, Need, byte_size(FullBuf) - Need),
                            read_chunked_body(Sock, Transport, Remaining, [ChunkData | Acc], Timeout);
                        {error, R} ->
                            {error, R}
                    end
            end;
        nomatch ->
            case transport_recv(Transport, Sock, Timeout) of
                {ok, More} ->
                    read_chunked_body(Sock, Transport, <<Buf/binary, More/binary>>, Acc, Timeout);
                {error, closed} ->
                    {ok, iolist_to_binary(lists:reverse(Acc))};
                {error, R} ->
                    {error, R}
            end
    end.

read_at_least(_Sock, _Transport, Buf, Need, _Timeout) when byte_size(Buf) >= Need ->
    {ok, Buf};
read_at_least(Sock, Transport, Buf, Need, Timeout) ->
    case transport_recv(Transport, Sock, Timeout) of
        {ok, More} ->
            read_at_least(Sock, Transport, <<Buf/binary, More/binary>>, Need, Timeout);
        {error, R} ->
            {error, R}
    end.

find_header_ci(_LowerName, []) ->
    undefined;
find_header_ci(LowerName, [{K, V} | Rest]) ->
    case fast_lower(K) =:= LowerName of
        true -> V;
        false -> find_header_ci(LowerName, Rest)
    end.

fast_upper_method(<<"GET">>) -> <<"GET">>;
fast_upper_method(<<"POST">>) -> <<"POST">>;
fast_upper_method(<<"PUT">>) -> <<"PUT">>;
fast_upper_method(<<"DELETE">>) -> <<"DELETE">>;
fast_upper_method(<<"HEAD">>) -> <<"HEAD">>;
fast_upper_method(<<"PATCH">>) -> <<"PATCH">>;
fast_upper_method(<<"OPTIONS">>) -> <<"OPTIONS">>;
fast_upper_method(M) -> string:uppercase(M).

build_node_headers_obj(HdrPairs) ->
    build_node_headers_fast(HdrPairs, #{}, []).

build_node_headers_fast([], Props, RevOrder) ->
    sunbeam_js:new_object_from_map(Props, lists:reverse(RevOrder));
build_node_headers_fast([{K, V} | Rest], Props, RevOrder) ->
    LK = fast_lower_hdr(K),
    case maps:find(LK, Props) of
        error ->
            case LK of
                <<"set-cookie">> ->
                    build_node_headers_slow(Rest, Props#{LK => [V]}, [LK | RevOrder]);
                _ ->
                    build_node_headers_fast(Rest, Props#{LK => {v, V}}, [LK | RevOrder])
            end;
        {ok, {v, Existing}} ->
            Merged = <<Existing/binary, ", ", V/binary>>,
            build_node_headers_fast(Rest, Props#{LK => {v, Merged}}, RevOrder)
    end.

build_node_headers_slow([], Props0, RevOrder) ->
    Props = maps:map(fun
        (<<"set-cookie">>, List) when is_list(List) -> {v, ?H:list_to_arr(List)};
        (_, Val) -> Val
    end, Props0),
    sunbeam_js:new_object_from_map(Props, lists:reverse(RevOrder));
build_node_headers_slow([{K, V} | Rest], Props, RevOrder) ->
    LK = fast_lower_hdr(K),
    case maps:find(LK, Props) of
        error ->
            case LK of
                <<"set-cookie">> ->
                    build_node_headers_slow(Rest, Props#{LK => [V]}, [LK | RevOrder]);
                _ ->
                    build_node_headers_slow(Rest, Props#{LK => {v, V}}, [LK | RevOrder])
            end;
        {ok, ExistingList} when is_list(ExistingList) ->
            build_node_headers_slow(Rest, Props#{LK => ExistingList ++ [V]}, RevOrder);
        {ok, {v, Existing}} ->
            Merged = <<Existing/binary, ", ", V/binary>>,
            build_node_headers_slow(Rest, Props#{LK => {v, Merged}}, RevOrder)
    end.

%%====================================================================
%% 6. Web Fetch API: Headers, FormData, Request, Response, fetch
%%====================================================================

fast_trim_bin(<<>>) -> <<>>;
fast_trim_bin(Bin) when is_binary(Bin) ->
    Sz = byte_size(Bin),
    First = binary:first(Bin),
    Last = binary:last(Bin),
    case (First =:= $\s orelse First =:= $\t orelse First =:= $\r orelse First =:= $\n orelse
          Last =:= $\s orelse Last =:= $\t orelse Last =:= $\r orelse Last =:= $\n) of
        false -> Bin;
        true -> fast_trim_left(Bin, 0, Sz)
    end.

fast_trim_left(_Bin, I, Sz) when I >= Sz -> <<>>;
fast_trim_left(Bin, I, Sz) ->
    case binary:at(Bin, I) of
        C when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n -> fast_trim_left(Bin, I + 1, Sz);
        _ -> fast_trim_right(Bin, I, Sz - 1)
    end.

fast_trim_right(_Bin, Start, End) when End < Start -> <<>>;
fast_trim_right(Bin, Start, End) ->
    case binary:at(Bin, End) of
        C when C =:= $\s; C =:= $\t; C =:= $\r; C =:= $\n -> fast_trim_right(Bin, Start, End - 1);
        _ -> binary:part(Bin, Start, End - Start + 1)
    end.

headers_proto_fast() ->
    case persistent_term:get({sunbeam_pt, proto_web_headers}, undefined) of
        undefined ->
            Ctor = headers_ctor(),
            Proto = ?H:get(Ctor, <<"prototype">>),
            persistent_term:put({sunbeam_pt, proto_web_headers}, Proto),
            Proto;
        Proto ->
            Proto
    end.

make_headers_obj_fast(Init) ->
    Obj = sunbeam_js:new_object_with_proto(headers_proto_fast()),
    case Init of
        undefined -> ?H:obj_state_put(web_headers, Obj, []);
        null -> ?H:obj_state_put(web_headers, Obj, []);
        _ -> init_headers_from(Obj, Init)
    end,
    Obj.

do_send_web_response(ResObj, WebResp, ExtraHdrsArg) ->
    case ?H:obj_state_get(web_body, WebResp) of
        null_body ->
            do_send_web_response_bin(ResObj, WebResp, <<>>, ExtraHdrsArg);
        BodyBin when is_binary(BodyBin) ->
            do_send_web_response_bin(ResObj, WebResp, BodyBin, ExtraHdrsArg);
        _ ->
            false
    end.

do_send_web_response_bin(ResObj, WebResp, BodyBin, ExtraHdrsArg) ->
    St0 = get_server_res_state(ResObj),
    case maps:get(ended, St0, false) of
        true ->
            true;
        false ->
            StatusRaw = ?H:get(WebResp, <<"status">>, 200),
            StatusCode = if is_integer(StatusRaw) -> StatusRaw; true -> ?H:to_int(StatusRaw, 200) end,
            StatusMsg = case ?H:get(WebResp, <<"statusText">>) of
                ST when is_binary(ST), byte_size(ST) > 0 -> ST;
                _ -> status_text_for(StatusCode)
            end,
            HdrsObj = ?H:get(WebResp, <<"headers">>),
            Entries = case HdrsObj of
                {ts_obj, _} -> ?H:obj_state_get(web_headers, HdrsObj, []);
                _ -> []
            end,
            HdrsMap0 = build_srv_hdrs_from_web(Entries, maps:get(headers, St0, #{})),
            HdrsMap1 = case ?H:is_nullish(ExtraHdrsArg) of
                true -> HdrsMap0;
                false -> merge_headers_arg(ExtraHdrsArg, HdrsMap0)
            end,
            IsHead = maps:get(is_head, St0, false),
            ReqKeepAlive = maps:get(keep_alive, St0, false),
            Transport = maps:get(transport, St0, gen_tcp),
            ConnPid = maps:get(conn_pid, St0, undefined),
            dispatch_buffered_http_response(StatusCode, StatusMsg, HdrsMap1, BodyBin, IsHead, ReqKeepAlive, Transport, ConnPid, St0),
            put_server_res_state(ResObj, St0#{ended => true, chunks => [], headers => HdrsMap1}),
            sunbeam_js:set_props_fast(ResObj, #{
                <<"statusCode">> => StatusCode,
                <<"statusMessage">> => StatusMsg,
                <<"headersSent">> => true,
                <<"writable">> => false,
                <<"writableEnded">> => true,
                <<"writableFinished">> => true,
                <<"finished">> => true
            }),
            true
    end.

build_srv_hdrs_from_web([], Acc) ->
    Acc;
build_srv_hdrs_from_web([{K, V} | Rest], Acc) ->
    case K of
        <<"transfer-encoding">> -> build_srv_hdrs_from_web(Rest, Acc);
        <<"connection">> -> build_srv_hdrs_from_web(Rest, Acc);
        <<"keep-alive">> -> build_srv_hdrs_from_web(Rest, Acc);
        <<"set-cookie">> ->
            Acc1 = case maps:find(<<"set-cookie">>, Acc) of
                {ok, {_, Prev}} when is_list(Prev) -> Acc#{<<"set-cookie">> => {<<"set-cookie">>, Prev ++ [V]}};
                {ok, {_, Prev}} -> Acc#{<<"set-cookie">> => {<<"set-cookie">>, [Prev, V]}};
                error -> Acc#{<<"set-cookie">> => {<<"set-cookie">>, [V]}}
            end,
            build_srv_hdrs_from_web(Rest, Acc1);
        _ ->
            Acc1 = case maps:find(K, Acc) of
                {ok, {_, Prev}} when is_binary(Prev) -> Acc#{K => {K, <<Prev/binary, ", ", V/binary>>}};
                _ -> Acc#{K => {K, V}}
            end,
            build_srv_hdrs_from_web(Rest, Acc1)
    end.

headers_ctor() ->
    case ?H:state_get(ctor_web_headers) of
        undefined ->
            Ctor = ?H:ctor(<<"Headers">>, fun(This, Args) ->
                Init = ?H:arg(Args, 0),
                case Init of
                    undefined -> ?H:obj_state_put(web_headers, This, []);
                    null -> ?H:obj_state_put(web_headers, This, []);
                    _ ->
                        ?H:obj_state_put(web_headers, This, []),
                        init_headers_from(This, Init)
                end,
                This
            end, undefined),
            ?H:method(Ctor, <<"append">>, fun(This, Args) ->
                Name = fast_lower_hdr(?H:to_bin(?H:arg(Args, 0, <<>>))),
                Val = fast_trim_bin(?H:to_bin(?H:arg(Args, 1, <<>>))),
                Entries = ?H:obj_state_get(web_headers, This, []),
                ?H:obj_state_put(web_headers, This, Entries ++ [{Name, Val}]),
                undefined
            end),
            ?H:method(Ctor, <<"set">>, fun(This, Args) ->
                Name = fast_lower_hdr(?H:to_bin(?H:arg(Args, 0, <<>>))),
                Val = fast_trim_bin(?H:to_bin(?H:arg(Args, 1, <<>>))),
                Entries = ?H:obj_state_get(web_headers, This, []),
                Filtered = [E || {K, _} = E <- Entries, K =/= Name],
                ?H:obj_state_put(web_headers, This, Filtered ++ [{Name, Val}]),
                undefined
            end),
            ?H:method(Ctor, <<"delete">>, fun(This, Args) ->
                Name = fast_lower_hdr(?H:to_bin(?H:arg(Args, 0, <<>>))),
                Entries = ?H:obj_state_get(web_headers, This, []),
                ?H:obj_state_put(web_headers, This, [E || {K, _} = E <- Entries, K =/= Name]),
                undefined
            end),
            ?H:method(Ctor, <<"get">>, fun(This, Args) ->
                Name = fast_lower_hdr(?H:to_bin(?H:arg(Args, 0, <<>>))),
                Entries = ?H:obj_state_get(web_headers, This, []),
                case [V || {K, V} <- Entries, K =:= Name] of
                    [] -> null;
                    [Single] -> Single;
                    Vals -> join_bins(Vals, <<", ">>)
                end
            end),
            ?H:method(Ctor, <<"getSetCookie">>, fun(This, _Args) ->
                Entries = ?H:obj_state_get(web_headers, This, []),
                ?H:list_to_arr([V || {<<"set-cookie">>, V} <- Entries])
            end),
            ?H:method(Ctor, <<"has">>, fun(This, Args) ->
                Name = fast_lower_hdr(?H:to_bin(?H:arg(Args, 0, <<>>))),
                Entries = ?H:obj_state_get(web_headers, This, []),
                lists:any(fun({K, _}) -> K =:= Name end, Entries)
            end),
            ?H:method(Ctor, <<"forEach">>, fun(This, Args) ->
                Cb = ?H:arg(Args, 0),
                ThisArg = ?H:arg(Args, 1, This),
                lists:foreach(fun({K, V}) ->
                    ?H:call(Cb, ThisArg, [V, K, This])
                end, combined_header_entries(This)),
                undefined
            end),
            EntriesFn = fun(This, _Args) ->
                List = [?H:list_to_arr([K, V]) || {K, V} <- combined_header_entries(This)],
                make_js_iterator(List)
            end,
            ?H:method(Ctor, <<"entries">>, EntriesFn),
            ?H:method(Ctor, {ts_sym, iterator, <<"Symbol.iterator">>}, EntriesFn),
            ?H:method(Ctor, <<"keys">>, fun(This, _Args) ->
                List = [K || {K, _} <- combined_header_entries(This)],
                make_js_iterator(List)
            end),
            ?H:method(Ctor, <<"values">>, fun(This, _Args) ->
                List = [V || {_, V} <- combined_header_entries(This)],
                make_js_iterator(List)
            end),
            ?H:state_put(ctor_web_headers, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

init_headers_from(_HdrsObj, undefined) -> ok;
init_headers_from(_HdrsObj, null) -> ok;
init_headers_from(HdrsObj, Init) ->
    case ?H:obj_state_get(web_headers, Init) of
        Entries when is_list(Entries) ->
            ?H:obj_state_put(web_headers, HdrsObj, Entries);
        undefined ->
            case Init of
                {ts_arr, _} ->
                    Pairs = lists:filtermap(fun(Pair) ->
                        case ?H:arr_to_list(Pair) of
                            [K, V | _] -> {true, {fast_lower_hdr(?H:to_bin(K)), fast_trim_bin(?H:to_bin(V))}};
                            _ -> false
                        end
                    end, ?H:arr_to_list(Init)),
                    ?H:obj_state_put(web_headers, HdrsObj, Pairs);
                _ ->
                    Pairs = lists:flatmap(fun({K, V}) ->
                        LK = fast_lower_hdr(K),
                        case V of
                            {ts_arr, _} -> [{LK, fast_trim_bin(?H:to_bin(Item))} || Item <- ?H:arr_to_list(V)];
                            undefined -> [];
                            B when is_binary(B) -> [{LK, fast_trim_bin(B)}];
                            _ -> [{LK, fast_trim_bin(?H:to_bin(V))}]
                        end
                    end, ?H:obj_pairs(Init)),
                    ?H:obj_state_put(web_headers, HdrsObj, Pairs)
            end
    end.

combined_header_entries(HdrsObj) ->
    case ?H:obj_state_get(web_headers, HdrsObj, []) of
        [] -> [];
        [{_, _}] = Single -> Single;
        Entries ->
            {Order, Map} = lists:foldl(fun({K, V}, {Ord, M}) ->
                case maps:find(K, M) of
                    error -> {[K | Ord], M#{K => [V]}};
                    {ok, Vs} -> {Ord, M#{K => Vs ++ [V]}}
                end
            end, {[], #{}}, Entries),
            lists:sort([{K, join_bins(maps:get(K, Map), <<", ">>)} || K <- Order])
    end.

%%--------------------------------------------------------------------
%% FormData
%%--------------------------------------------------------------------

form_data_ctor() ->
    case ?H:state_get(ctor_web_form_data) of
        undefined ->
            Ctor = ?H:ctor(<<"FormData">>, fun(This, _Args) ->
                ?H:obj_state_put(web_form_data, This, []),
                This
            end, undefined),
            ?H:method(Ctor, <<"append">>, fun(This, Args) ->
                Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Val = ?H:arg(Args, 1, <<>>),
                NormVal = normalize_form_val(Val),
                Entries = ?H:obj_state_get(web_form_data, This, []),
                ?H:obj_state_put(web_form_data, This, Entries ++ [{Name, NormVal}]),
                undefined
            end),
            ?H:method(Ctor, <<"set">>, fun(This, Args) ->
                Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Val = normalize_form_val(?H:arg(Args, 1, <<>>)),
                Entries = ?H:obj_state_get(web_form_data, This, []),
                Filtered = [E || {K, _} = E <- Entries, K =/= Name],
                ?H:obj_state_put(web_form_data, This, Filtered ++ [{Name, Val}]),
                undefined
            end),
            ?H:method(Ctor, <<"delete">>, fun(This, Args) ->
                Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Entries = ?H:obj_state_get(web_form_data, This, []),
                ?H:obj_state_put(web_form_data, This, [E || {K, _} = E <- Entries, K =/= Name]),
                undefined
            end),
            ?H:method(Ctor, <<"get">>, fun(This, Args) ->
                Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Entries = ?H:obj_state_get(web_form_data, This, []),
                case [V || {K, V} <- Entries, K =:= Name] of
                    [First | _] -> First;
                    [] -> null
                end
            end),
            ?H:method(Ctor, <<"getAll">>, fun(This, Args) ->
                Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Entries = ?H:obj_state_get(web_form_data, This, []),
                ?H:list_to_arr([V || {K, V} <- Entries, K =:= Name])
            end),
            ?H:method(Ctor, <<"has">>, fun(This, Args) ->
                Name = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Entries = ?H:obj_state_get(web_form_data, This, []),
                lists:any(fun({K, _}) -> K =:= Name end, Entries)
            end),
            ?H:method(Ctor, <<"forEach">>, fun(This, Args) ->
                Cb = ?H:arg(Args, 0),
                ThisArg = ?H:arg(Args, 1, This),
                Entries = ?H:obj_state_get(web_form_data, This, []),
                lists:foreach(fun({K, V}) ->
                    ?H:call(Cb, ThisArg, [V, K, This])
                end, Entries),
                undefined
            end),
            EntriesFn = fun(This, _Args) ->
                Entries = ?H:obj_state_get(web_form_data, This, []),
                make_js_iterator([?H:list_to_arr([K, V]) || {K, V} <- Entries])
            end,
            ?H:method(Ctor, <<"entries">>, EntriesFn),
            ?H:method(Ctor, {ts_sym, iterator, <<"Symbol.iterator">>}, EntriesFn),
            ?H:method(Ctor, <<"keys">>, fun(This, _Args) ->
                Entries = ?H:obj_state_get(web_form_data, This, []),
                make_js_iterator([K || {K, _} <- Entries])
            end),
            ?H:method(Ctor, <<"values">>, fun(This, _Args) ->
                Entries = ?H:obj_state_get(web_form_data, This, []),
                make_js_iterator([V || {_, V} <- Entries])
            end),
            ?H:state_put(ctor_web_form_data, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

normalize_form_val({ts_obj, _} = Obj) ->
    %% Keep Blob/File objects intact; stringify others
    case ?H:is_callable(?H:get(Obj, <<"arrayBuffer">>)) of
        true -> Obj;
        false -> ?H:to_bin(Obj)
    end;
normalize_form_val(Val) ->
    ?H:to_bin(Val).

%%--------------------------------------------------------------------
%% Request
%%--------------------------------------------------------------------

request_ctor() ->
    case ?H:state_get(ctor_web_request) of
        undefined ->
            Ctor = ?H:ctor(<<"Request">>, fun(This, Args) ->
                Input = ?H:arg(Args, 0),
                Init = ?H:arg(Args, 1),
                {BaseUrl, BaseMethod, BaseHdrs, BaseBody, BaseRedir, BaseSig} = extract_request_base(Input),
                Method = case ?H:is_nullish(Init) of
                    true -> BaseMethod;
                    false ->
                        case ?H:get(Init, <<"method">>) of
                            undefined -> BaseMethod;
                            M when is_binary(M) -> fast_upper_method(M);
                            M -> fast_upper_method(?H:to_bin(M))
                        end
                end,
                HdrsObj = case ?H:is_nullish(Init) of
                    true -> make_headers_obj_fast(BaseHdrs);
                    false ->
                        case ?H:get(Init, <<"headers">>) of
                            undefined -> make_headers_obj_fast(BaseHdrs);
                            HInit -> make_headers_obj_fast(HInit)
                        end
                end,
                BodyVal = case ?H:is_nullish(Init) of
                    true -> BaseBody;
                    false ->
                        case ?H:get(Init, <<"body">>) of
                            undefined -> BaseBody;
                            B -> B
                        end
                end,
                IsStreamBody = not ?H:is_nullish(BodyVal) andalso ?H:is_callable(?H:get(BodyVal, <<"getReader">>)),
                {BodyBin, AutoCT} = case IsStreamBody of
                    true -> {<<>>, undefined};
                    false -> encode_fetch_body(BodyVal)
                end,
                case AutoCT of
                    undefined -> ok;
                    CT ->
                        case ?H:call_method(HdrsObj, <<"has">>, [<<"content-type">>]) of
                            false -> ?H:call_method(HdrsObj, <<"set">>, [<<"content-type">>, CT]);
                            true -> ok
                        end
                end,
                Redirect = case ?H:is_nullish(Init) of
                    true -> BaseRedir;
                    false -> ?H:to_bin(?H:get(Init, <<"redirect">>, BaseRedir))
                end,
                RawSignal = case ?H:is_nullish(Init) of
                    true -> BaseSig;
                    false -> ?H:get(Init, <<"signal">>, BaseSig)
                end,
                BaseProps0 = #{
                    <<"url">> => BaseUrl,
                    <<"method">> => Method,
                    <<"headers">> => HdrsObj,
                    <<"bodyUsed">> => false,
                    <<"redirect">> => Redirect
                },
                BaseProps1 = case IsStreamBody of
                    true ->
                        ?H:obj_state_put(web_body, This, {streaming_body, BodyVal, []}),
                        BaseProps0#{<<"body">> => BodyVal};
                    false ->
                        ?H:obj_state_put(web_body, This, BodyBin),
                        case BodyBin of
                            <<>> -> BaseProps0#{<<"body">> => null};
                            _ -> BaseProps0
                        end
                end,
                BaseProps2 = case ?H:is_nullish(RawSignal) of
                    true -> BaseProps1;
                    false -> BaseProps1#{<<"signal">> => RawSignal}
                end,
                sunbeam_js:set_props_fast(This, BaseProps2),
                This
            end, undefined),
            ReqProto = ?H:get(Ctor, <<"prototype">>),
            sunbeam_js:define_property(ReqProto, <<"body">>, #{
                get => ?H:fn(fun(This, _) ->
                    case ?H:obj_state_get(web_body, This, <<>>) of
                        {streaming_body, StreamObj, _} -> StreamObj;
                        <<>> -> null;
                        BodyBin when is_binary(BodyBin) ->
                            Stream = sunbeam_rt:promote_async_return_val(
                                sunbeam_node_stream:new_bytes_readable_stream(BodyBin)
                            ),
                            sunbeam_js:define_property(This, <<"body">>, #{value => Stream, writable => true, enumerable => true, configurable => true}),
                            Stream;
                        _ -> null
                    end
                end, <<"get body">>, 0),
                enumerable => true,
                configurable => true
            }),
            sunbeam_js:define_property(ReqProto, <<"signal">>, #{
                get => ?H:fn(fun(This, _) ->
                    Sig = sunbeam_rt:promote_async_return_val(
                        ?H:construct(sunbeam_node_events:abort_signal_ctor(), [])
                    ),
                    sunbeam_js:define_property(This, <<"signal">>, #{value => Sig, writable => true, enumerable => true, configurable => true}),
                    Sig
                end, <<"get signal">>, 0),
                enumerable => true,
                configurable => true
            }),
            attach_body_mixin_methods(Ctor),
            ?H:method(Ctor, <<"clone">>, fun(This, _Args) ->
                CloneBody = case ?H:obj_state_get(web_body, This, <<>>) of
                    {streaming_body, StreamObj, HdrPairs} ->
                        TeeArr = ?H:call_method(StreamObj, <<"tee">>, []),
                        S1 = ?H:get(TeeArr, 0),
                        S2 = ?H:get(TeeArr, 1),
                        ?H:set(This, <<"body">>, S1),
                        ?H:obj_state_put(web_body, This, {streaming_body, S1, HdrPairs}),
                        S2;
                    <<>> ->
                        undefined;
                    BodyBin ->
                        ?H:from_bytes(BodyBin)
                end,
                CloneInit = ?H:new_obj([
                    {<<"method">>, ?H:get(This, <<"method">>)},
                    {<<"headers">>, ?H:get(This, <<"headers">>)},
                    {<<"body">>, CloneBody},
                    {<<"redirect">>, ?H:get(This, <<"redirect">>)},
                    {<<"signal">>, ?H:get(This, <<"signal">>)}
                ]),
                ?H:construct(Ctor, [?H:get(This, <<"url">>), CloneInit])
            end),
            ?H:state_put(ctor_web_request, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

extract_request_base(UrlBin) when is_binary(UrlBin) ->
    {UrlBin, <<"GET">>, undefined, undefined, <<"follow">>, undefined};
extract_request_base(Input) ->
    case ?H:obj_state_get(web_body, Input) of
        BodyBin when is_binary(BodyBin) ->
            {
                ?H:to_bin(?H:get(Input, <<"url">>, <<>>)),
                ?H:to_bin(?H:get(Input, <<"method">>, <<"GET">>)),
                ?H:get(Input, <<"headers">>),
                case BodyBin of <<>> -> undefined; _ -> ?H:from_bytes(BodyBin) end,
                ?H:to_bin(?H:get(Input, <<"redirect">>, <<"follow">>)),
                ?H:get(Input, <<"signal">>, undefined)
            };
        undefined ->
            UrlBin = case Input of
                {ts_obj, _} ->
                    case ?H:get(Input, <<"href">>) of
                        undefined ->
                            case ?H:get(Input, <<"url">>) of
                                undefined -> ?H:to_bin(Input);
                                U -> ?H:to_bin(U)
                            end;
                        Href -> ?H:to_bin(Href)
                    end;
                _ ->
                    ?H:to_bin(Input)
            end,
            {UrlBin, <<"GET">>, undefined, undefined, <<"follow">>, undefined}
    end.

%%--------------------------------------------------------------------
%% Response
%%--------------------------------------------------------------------

response_ctor() ->
    case ?H:state_get(ctor_web_response) of
        undefined ->
            Ctor = ?H:ctor(<<"Response">>, fun(This, Args) ->
                BodyArg = ?H:arg(Args, 0),
                Init = ?H:arg(Args, 1),
                Status = case ?H:is_nullish(Init) of
                    true -> 200;
                    false -> ?H:to_int(?H:get(Init, <<"status">>), 200)
                end,
                StatusText = case ?H:is_nullish(Init) of
                    true -> status_text_for(Status);
                    false ->
                        case ?H:get(Init, <<"statusText">>) of
                            undefined -> status_text_for(Status);
                            ST -> ?H:to_bin(ST)
                        end
                end,
                HdrsInit = case ?H:is_nullish(Init) of
                    true -> undefined;
                    false -> ?H:get(Init, <<"headers">>)
                end,
                HdrsObj = make_headers_obj_fast(HdrsInit),
                IsStreamBody = not ?H:is_nullish(BodyArg) andalso ?H:is_callable(?H:get(BodyArg, <<"getReader">>)),
                {BodyBin, AutoCT} = case IsStreamBody of
                    true -> {<<>>, undefined};
                    false -> encode_fetch_body(BodyArg)
                end,
                case AutoCT of
                    undefined -> ok;
                    CT ->
                        case ?H:call_method(HdrsObj, <<"has">>, [<<"content-type">>]) of
                            false -> ?H:call_method(HdrsObj, <<"set">>, [<<"content-type">>, CT]);
                            true -> ok
                        end
                end,
                RespProps0 = #{
                    <<"status">> => Status,
                    <<"statusText">> => StatusText,
                    <<"ok">> => Status >= 200 andalso Status < 300,
                    <<"headers">> => HdrsObj,
                    <<"url">> => <<>>,
                    <<"redirected">> => false,
                    <<"type">> => <<"default">>,
                    <<"bodyUsed">> => false
                },
                RespProps1 = case IsStreamBody of
                    true ->
                        ?H:obj_state_put(web_body, This, {streaming_body, BodyArg, []}),
                        RespProps0#{<<"body">> => BodyArg};
                    false ->
                        case ?H:is_nullish(BodyArg) of
                            true ->
                                ?H:obj_state_put(web_body, This, null_body),
                                RespProps0#{<<"body">> => null};
                            false ->
                                ?H:obj_state_put(web_body, This, BodyBin),
                                RespProps0
                        end
                end,
                sunbeam_js:set_props_fast(This, RespProps1),
                This
            end, undefined),
            RespProto = ?H:get(Ctor, <<"prototype">>),
            sunbeam_js:define_property(RespProto, <<"body">>, #{
                get => ?H:fn(fun(This, _) ->
                    case ?H:obj_state_get(web_body, This, null_body) of
                        {streaming_body, StreamObj, _} -> StreamObj;
                        null_body -> null;
                        BodyBin when is_binary(BodyBin) ->
                            Stream = sunbeam_rt:promote_async_return_val(
                                sunbeam_node_stream:new_bytes_readable_stream(BodyBin)
                            ),
                            sunbeam_js:define_property(This, <<"body">>, #{value => Stream, writable => true, enumerable => true, configurable => true}),
                            Stream;
                        _ -> null
                    end
                end, <<"get body">>, 0),
                enumerable => true,
                configurable => true
            }),
            attach_body_mixin_methods(Ctor),
            ?H:method(Ctor, <<"clone">>, fun(This, _Args) ->
                CloneBody = case ?H:obj_state_get(web_body, This, null_body) of
                    {streaming_body, StreamObj, HdrPairs} ->
                        TeeArr = ?H:call_method(StreamObj, <<"tee">>, []),
                        S1 = ?H:get(TeeArr, 0),
                        S2 = ?H:get(TeeArr, 1),
                        ?H:set(This, <<"body">>, S1),
                        ?H:obj_state_put(web_body, This, {streaming_body, S1, HdrPairs}),
                        S2;
                    null_body ->
                        null;
                    BodyBin ->
                        ?H:from_bytes(BodyBin)
                end,
                Init = ?H:new_obj([
                    {<<"status">>, ?H:get(This, <<"status">>)},
                    {<<"statusText">>, ?H:get(This, <<"statusText">>)},
                    {<<"headers">>, ?H:get(This, <<"headers">>)}
                ]),
                Cloned = ?H:construct(Ctor, [CloneBody, Init]),
                ?H:set(Cloned, <<"url">>, ?H:get(This, <<"url">>)),
                ?H:set(Cloned, <<"redirected">>, ?H:get(This, <<"redirected">>)),
                Cloned
            end),
            ?H:static_method(Ctor, <<"json">>, fun(_Self, Args) ->
                Data = ?H:arg(Args, 0),
                Init = ?H:arg(Args, 1),
                JsonObj = sunbeam_rt:get_global(<<"JSON">>),
                JsonStr = ?H:call_method(JsonObj, <<"stringify">>, [Data]),
                JsonBin = if is_binary(JsonStr) -> JsonStr; true -> ?H:to_bin(JsonStr) end,
                Status = case ?H:is_nullish(Init) of true -> 200; false -> ?H:to_int(?H:get(Init, <<"status">>), 200) end,
                StatusText = case ?H:is_nullish(Init) of true -> status_text_for(Status); false -> ?H:to_bin(?H:get(Init, <<"statusText">>, status_text_for(Status))) end,
                Hdrs = make_headers_obj_fast(case ?H:is_nullish(Init) of true -> undefined; false -> ?H:get(Init, <<"headers">>) end),
                Entries0 = ?H:obj_state_get(web_headers, Hdrs, []),
                case lists:keymember(<<"content-type">>, 1, Entries0) of
                    false -> ?H:obj_state_put(web_headers, Hdrs, Entries0 ++ [{<<"content-type">>, <<"application/json">>}]);
                    true -> ok
                end,
                RespObj = sunbeam_js:new_object_with_proto(RespProto),
                ?H:obj_state_put(web_body, RespObj, JsonBin),
                sunbeam_js:set_props_fast(RespObj, #{
                    <<"status">> => Status,
                    <<"statusText">> => StatusText,
                    <<"ok">> => Status >= 200 andalso Status < 300,
                    <<"headers">> => Hdrs,
                    <<"url">> => <<>>,
                    <<"redirected">> => false,
                    <<"type">> => <<"default">>,
                    <<"bodyUsed">> => false
                }),
                RespObj
            end),
            ?H:static_method(Ctor, <<"redirect">>, fun(_Self, Args) ->
                Url = ?H:to_bin(?H:arg(Args, 0, <<>>)),
                Status = ?H:to_int(?H:arg(Args, 1), 302),
                Hdrs = ?H:construct(headers_ctor(), [?H:new_obj([{<<"location">>, Url}])]),
                ?H:construct(Ctor, [null, ?H:new_obj([{<<"status">>, Status}, {<<"headers">>, Hdrs}])])
            end),
            ?H:static_method(Ctor, <<"error">>, fun(_Self, _Args) ->
                R = ?H:construct(Ctor, [null, ?H:new_obj([{<<"status">>, 0}, {<<"statusText">>, <<>>}])]),
                ?H:set(R, <<"type">>, <<"error">>),
                ?H:set(R, <<"ok">>, false),
                R
            end),
            ?H:state_put(ctor_web_response, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

attach_body_mixin_methods(Ctor) ->
    ?H:method(Ctor, <<"text">>, fun(This, _Args) ->
        consume_web_body_async(This, fun(BodyBin) -> ?H:decode_bytes(BodyBin, <<"utf8">>) end)
    end),
    ?H:method(Ctor, <<"json">>, fun(This, _Args) ->
        consume_web_body_async(This, fun(BodyBin) ->
            Str = ?H:decode_bytes(BodyBin, <<"utf8">>),
            JsonObj = sunbeam_rt:get_global(<<"JSON">>),
            ?H:call_method(JsonObj, <<"parse">>, [Str])
        end)
    end),
    ?H:method(Ctor, <<"arrayBuffer">>, fun(This, _Args) ->
        consume_web_body_async(This, fun(BodyBin) -> binary_to_array_buffer(BodyBin) end)
    end),
    ?H:method(Ctor, <<"bytes">>, fun(This, _Args) ->
        consume_web_body_async(This, fun(BodyBin) -> binary_to_uint8array(BodyBin) end)
    end),
    ?H:method(Ctor, <<"blob">>, fun(This, _Args) ->
        consume_web_body_async(This, fun(BodyBin) ->
            Hdrs = ?H:get(This, <<"headers">>),
            CT = case ?H:is_nullish(Hdrs) of
                true -> <<>>;
                false ->
                    case ?H:call_method(Hdrs, <<"get">>, [<<"content-type">>]) of
                        null -> <<>>;
                        V -> ?H:to_bin(V)
                    end
            end,
            BlobCtor = sunbeam_node_buffer:blob_ctor(),
            ?H:construct(BlobCtor, [?H:list_to_arr([?H:from_bytes(BodyBin)]), ?H:new_obj([{<<"type">>, CT}])])
        end)
    end),
    ?H:method(Ctor, <<"formData">>, fun(This, _Args) ->
        consume_web_body_async(This, fun(BodyBin) ->
            Hdrs = ?H:get(This, <<"headers">>),
            CT = case ?H:is_nullish(Hdrs) of
                true -> <<>>;
                false ->
                    case ?H:call_method(Hdrs, <<"get">>, [<<"content-type">>]) of
                        null -> <<>>;
                        V -> ?H:to_bin(V)
                    end
            end,
            parse_body_to_form_data(CT, BodyBin)
        end)
    end),
    ok.

parse_body_to_form_data(CT, BodyBin) ->
    Fd = ?H:construct(form_data_ctor(), []),
    LowerCT = string:lowercase(CT),
    case binary:match(LowerCT, <<"multipart/form-data">>) of
        {_, _} ->
            case extract_multipart_boundary(CT) of
                undefined ->
                    ?H:throw_type_error(<<"Missing multipart/form-data boundary">>);
                Boundary ->
                    parse_multipart_parts(Fd, Boundary, BodyBin),
                    Fd
            end;
        nomatch ->
            case binary:match(LowerCT, <<"application/x-www-form-urlencoded">>) of
                {_, _} ->
                    parse_urlencoded_to_form_data(Fd, BodyBin),
                    Fd;
                nomatch when byte_size(CT) =:= 0 ->
                    parse_urlencoded_to_form_data(Fd, BodyBin),
                    Fd;
                nomatch ->
                    ?H:throw_type_error(<<"Unsupported Content-Type for formData(): ", CT/binary>>)
            end
    end.

extract_multipart_boundary(CT) ->
    Parts = binary:split(CT, <<";">>, [global]),
    find_boundary_param(Parts).

find_boundary_param([]) -> undefined;
find_boundary_param([Part | Rest]) ->
    Trimmed = fast_trim_bin(Part),
    case binary:split(Trimmed, <<"=">>) of
        [K, V] ->
            case string:lowercase(fast_trim_bin(K)) of
                <<"boundary">> ->
                    V1 = fast_trim_bin(V),
                    Sz = byte_size(V1),
                    case Sz >= 2 andalso binary:first(V1) =:= $" andalso binary:last(V1) =:= $" of
                        true -> binary:part(V1, 1, Sz - 2);
                        false -> V1
                    end;
                _ -> find_boundary_param(Rest)
            end;
        _ -> find_boundary_param(Rest)
    end.

parse_multipart_parts(Fd, Boundary, BodyBin) ->
    Delim = <<"--", Boundary/binary>>,
    Chunks = binary:split(BodyBin, Delim, [global]),
    lists:foreach(fun(RawPart) ->
        case RawPart of
            <<"--", _/binary>> -> ok;
            <<>> -> ok;
            _ ->
                Part0 = case RawPart of
                    <<"\r\n", R/binary>> -> R;
                    <<"\n", R/binary>> -> R;
                    _ -> RawPart
                end,
                case binary:split(Part0, <<"\r\n\r\n">>) of
                    [HdrsBin, ValRaw] ->
                        ValBin = strip_trailing_crlf(ValRaw),
                        case extract_cd_name_filename(HdrsBin) of
                            {Name, undefined} when is_binary(Name) ->
                                ?H:call_method(Fd, <<"append">>, [Name, ValBin]);
                            {Name, FileName} when is_binary(Name), is_binary(FileName) ->
                                PartCT = extract_part_content_type(HdrsBin),
                                FileCtor = sunbeam_node_buffer:file_ctor(),
                                FileObj = ?H:construct(FileCtor, [?H:list_to_arr([?H:from_bytes(ValBin)]), FileName, ?H:new_obj([{<<"type">>, PartCT}])]),
                                ?H:call_method(Fd, <<"append">>, [Name, FileObj]);
                            _ -> ok
                        end;
                    _ -> ok
                end
        end
    end, Chunks).

strip_trailing_crlf(Bin) ->
    Sz = byte_size(Bin),
    case Sz >= 2 andalso binary:part(Bin, Sz - 2, 2) =:= <<"\r\n">> of
        true -> binary:part(Bin, 0, Sz - 2);
        false ->
            case Sz >= 1 andalso binary:last(Bin) =:= $\n of
                true -> binary:part(Bin, 0, Sz - 1);
                false -> Bin
            end
    end.

extract_cd_name_filename(HdrsBin) ->
    Lines = binary:split(HdrsBin, <<"\r\n">>, [global]),
    find_cd_line(Lines).

find_cd_line([]) -> none;
find_cd_line([Line | Rest]) ->
    case binary:split(Line, <<":">>) of
        [K, V] ->
            case fast_lower_hdr(fast_trim_bin(K)) of
                <<"content-disposition">> ->
                    {extract_quoted_param(V, <<"name">>), extract_quoted_param(V, <<"filename">>)};
                _ -> find_cd_line(Rest)
            end;
        _ -> find_cd_line(Rest)
    end.

extract_part_content_type(HdrsBin) ->
    Lines = binary:split(HdrsBin, <<"\r\n">>, [global]),
    find_part_ct(Lines).

find_part_ct([]) -> <<"application/octet-stream">>;
find_part_ct([Line | Rest]) ->
    case binary:split(Line, <<":">>) of
        [K, V] ->
            case fast_lower_hdr(fast_trim_bin(K)) of
                <<"content-type">> -> fast_trim_bin(V);
                _ -> find_part_ct(Rest)
            end;
        _ -> find_part_ct(Rest)
    end.

extract_quoted_param(HeaderVal, ParamName) ->
    Needle = <<ParamName/binary, "=\"">>,
    case binary:match(HeaderVal, Needle) of
        {Pos, Len} ->
            Start = Pos + Len,
            Rest = binary:part(HeaderVal, Start, byte_size(HeaderVal) - Start),
            case binary:match(Rest, <<"\"">>) of
                {End, _} -> binary:part(Rest, 0, End);
                nomatch -> Rest
            end;
        nomatch -> undefined
    end.

parse_urlencoded_to_form_data(Fd, BodyBin) ->
    UspCtor = sunbeam_node_url:url_search_params_ctor(),
    Usp = ?H:construct(UspCtor, [BodyBin]),
    ?H:call_method(Usp, <<"forEach">>, [?H:fn(fun(_, A) ->
        Val = ?H:arg(A, 0, <<>>),
        Key = ?H:arg(A, 1, <<>>),
        ?H:call_method(Fd, <<"append">>, [Key, Val]),
        undefined
    end, <<"forEach">>, 2)]),
    ok.

consume_web_body_async(This, TransformFun) ->
    ?H:set(This, <<"bodyUsed">>, true),
    case ?H:obj_state_get(web_body, This, <<>>) of
        null_body ->
            try
                ?H:resolved_promise(TransformFun(<<>>))
            catch
                throw:{ts_throw, E} -> ?H:rejected_promise(E);
                _:R -> ?H:rejected_promise(?H:make_error(<<"SyntaxError">>, iolist_to_binary(io_lib:format("~p", [R]))))
            end;
        {streaming_body, BodyStream, HdrPairs} ->
            sunbeam_rt:async_spawn(fun() ->
                Reader = ?H:call_method(BodyStream, <<"getReader">>, []),
                RawBin = drain_web_reader_all(Reader, []),
                Decoded = maybe_decompress_body(HdrPairs, RawBin),
                TransformFun(Decoded)
            end);
        BodyBin when is_binary(BodyBin) ->
            try
                ?H:resolved_promise(TransformFun(BodyBin))
            catch
                throw:{ts_throw, E} -> ?H:rejected_promise(E);
                _:R -> ?H:rejected_promise(?H:make_error(<<"SyntaxError">>, iolist_to_binary(io_lib:format("~p", [R]))))
            end
    end.

drain_web_reader_all(Reader, Acc) ->
    Step = sunbeam_rt:await(?H:call_method(Reader, <<"read">>, [])),
    case ?H:get(Step, <<"done">>) of
        true ->
            iolist_to_binary(lists:reverse(Acc));
        _ ->
            Val = ?H:get(Step, <<"value">>),
            drain_web_reader_all(Reader, [?H:to_bytes(Val) | Acc])
    end.

%%--------------------------------------------------------------------
%% fetch(input, init?)
%%--------------------------------------------------------------------

fetch_fn() ->
    ?H:fn(fun(_This, Args) ->
        Input = ?H:arg(Args, 0),
        Init = ?H:arg(Args, 1),
        Prom = sunbeam_builtins:promise_new(),
        try
            ReqObj = ?H:construct(request_ctor(), [Input, Init]),
            Signal = ?H:get(ReqObj, <<"signal">>),
            case is_signal_aborted(Signal) of
                true ->
                    sunbeam_builtins:promise_reject(Prom, make_abort_error(Signal));
                false ->
                    Url = ?H:to_bin(?H:get(ReqObj, <<"url">>)),
                    Method = ?H:to_bin(?H:get(ReqObj, <<"method">>)),
                    HdrsObj = ?H:get(ReqObj, <<"headers">>),
                    HdrsMap = headers_obj_to_req_map(HdrsObj),
                    BodyBin = ?H:obj_state_get(web_body, ReqObj, <<>>),
                    RedirectMode = ?H:to_bin(?H:get(ReqObj, <<"redirect">>, <<"follow">>)),
                    sunbeam_rt:escape_req_arena(),
                    sunbeam_event_loop:enter_active_proc(),
                    spawn(fun() ->
                        try
                            Res = try do_fetch_with_redirects(Url, Method, HdrsMap, BodyBin, RedirectMode, 0, false)
                                  catch
                                      throw:{ts_throw, E} -> {error, E};
                                      _:R -> {error, R}
                                  end,
                            case is_signal_aborted(Signal) of
                                true ->
                                    sunbeam_builtins:promise_reject(Prom, make_abort_error(Signal));
                                false ->
                                    case Res of
                                        {stream, #{status := Status, status_text := StatusText, headers := HdrPairs,
                                                   rest_bin := RestBin, sock := Sock, transport := Transport,
                                                   timeout := Timeout, url := FinalUrl, redirected := Redirected}} ->
                                            {BodyStream, PushFun, CloseFun, _ErrFun} =
                                                sunbeam_node_stream:new_push_readable_stream(fun() -> transport_close(Transport, Sock) end),
                                            RespHdrs = ?H:construct(headers_ctor(), []),
                                            ?H:obj_state_put(web_headers, RespHdrs, [{string:lowercase(K), V} || {K, V} <- HdrPairs]),
                                            RespInit = ?H:new_obj([
                                                {<<"status">>, Status},
                                                {<<"statusText">>, StatusText},
                                                {<<"headers">>, RespHdrs}
                                            ]),
                                            RespObj = ?H:construct(response_ctor(), [null, RespInit]),
                                            ?H:set(RespObj, <<"body">>, BodyStream),
                                            ?H:set(RespObj, <<"url">>, FinalUrl),
                                            ?H:set(RespObj, <<"redirected">>, Redirected),
                                            ?H:set(RespObj, <<"type">>, <<"basic">>),
                                            ?H:obj_state_put(web_body, RespObj, {streaming_body, BodyStream, HdrPairs}),
                                            %% Resolve fetch() IMMEDIATELY on response headers so reader.read() receives SSE chunks live!
                                            sunbeam_builtins:promise_resolve(Prom, RespObj),
                                            IsChunked = case find_header_ci(<<"transfer-encoding">>, HdrPairs) of
                                                undefined -> false;
                                                TE -> binary:match(fast_lower(TE), <<"chunked">>) =/= nomatch
                                            end,
                                            PushChunk = fun(ChunkBin) ->
                                                case is_signal_aborted(Signal) of
                                                    true -> stop;
                                                    false ->
                                                        PushFun(sunbeam_builtins:typed_array_new(uint8, ChunkBin)),
                                                        ok
                                                end
                                            end,
                                            pump_streaming_http_body(Sock, Transport, RestBin, IsChunked, Timeout, PushChunk),
                                            transport_close(Transport, Sock),
                                            CloseFun();
                                        {ok, #{status := Status, status_text := StatusText, headers := HdrPairs, body := RespBody, url := FinalUrl, redirected := Redirected}} ->
                                            DecodedBody = maybe_decompress_body(HdrPairs, RespBody),
                                            RespHdrs = ?H:construct(headers_ctor(), []),
                                            ?H:obj_state_put(web_headers, RespHdrs, [{string:lowercase(K), V} || {K, V} <- HdrPairs]),
                                            RespInit = ?H:new_obj([
                                                {<<"status">>, Status},
                                                {<<"statusText">>, StatusText},
                                                {<<"headers">>, RespHdrs}
                                            ]),
                                            RespObj = ?H:construct(response_ctor(), [sunbeam_node_buffer:from_binary(DecodedBody), RespInit]),
                                            {BodyStream, PushFun, CloseFun, _ErrFun} = sunbeam_node_stream:new_push_readable_stream(undefined),
                                            case byte_size(DecodedBody) > 0 of
                                                true -> PushFun(sunbeam_builtins:typed_array_new(uint8, DecodedBody));
                                                false -> ok
                                            end,
                                            CloseFun(),
                                            ?H:set(RespObj, <<"body">>, BodyStream),
                                            ?H:set(RespObj, <<"url">>, FinalUrl),
                                            ?H:set(RespObj, <<"redirected">>, Redirected),
                                            ?H:set(RespObj, <<"type">>, <<"basic">>),
                                            sunbeam_builtins:promise_resolve(Prom, RespObj);
                                        {error, JsErr = {ts_err, _}} ->
                                            sunbeam_builtins:promise_reject(Prom, JsErr);
                                        {error, Reason} ->
                                            Msg = iolist_to_binary(io_lib:format("fetch failed: ~p", [Reason])),
                                            sunbeam_builtins:promise_reject(Prom, ?H:make_error(<<"TypeError">>, Msg))
                                    end
                            end
                        catch
                            throw:{ts_throw, FE} ->
                                sunbeam_builtins:promise_reject(Prom, FE);
                            _:FR ->
                                sunbeam_builtins:promise_reject(Prom, ?H:make_error(<<"TypeError">>, iolist_to_binary(io_lib:format("fetch failed: ~p", [FR]))))
                        after
                            sunbeam_event_loop:leave_active_proc()
                        end
                    end)
            end
        catch
            throw:{ts_throw, Err} -> sunbeam_builtins:promise_reject(Prom, Err);
            _:R -> sunbeam_builtins:promise_reject(Prom, ?H:make_error(<<"TypeError">>, iolist_to_binary(io_lib:format("fetch failed: ~p", [R]))))
        end,
        Prom
    end, <<"fetch">>, 2).

do_fetch_with_redirects(_Url, _Method, _Hdrs, _Body, _Mode, Count, _Redir) when Count > ?MAX_REDIRECTS ->
    {error, ?H:make_error(<<"TypeError">>, <<"fetch failed: redirect count exceeded">>)};
do_fetch_with_redirects(Url, Method, HdrsMap, BodyBin, RedirectMode, Count, Redirected) ->
    UrlMap = sunbeam_node_url:parse_url_map(Url),
    Proto = maps:get(protocol, UrlMap, <<"http:">>),
    IsTls = Proto =:= <<"https:">>,
    Hostname = strip_brackets(maps:get(hostname, UrlMap, <<"127.0.0.1">>)),
    Port = case maps:get(port, UrlMap, <<>>) of
        <<>> -> case IsTls of true -> 443; false -> 80 end;
        PBin -> binary_to_integer(PBin)
    end,
    Pathname = case maps:get(pathname, UrlMap, <<"/">>) of
        <<>> -> <<"/">>;
        P -> P
    end,
    Search = maps:get(search, UrlMap, <<>>),
    Path = <<Pathname/binary, Search/binary>>,
    Spec = #{
        is_tls => IsTls,
        hostname => Hostname,
        port => Port,
        path => Path,
        method => Method,
        headers => HdrsMap,
        body => BodyBin,
        timeout => 30000,
        reject_unauth => true
    },
    case perform_raw_http_request_head(Spec) of
        {ok, Head = #{status := Status, status_text := StatusText, version := Ver, headers := HdrPairs,
                      rest_bin := RestBin, sock := Sock, transport := Transport, is_head := IsHead,
                      want_keep_alive := WantKeepAlive, host := Host, port := ReqPort,
                      timeout := Timeout, from_pool := FromPool}} ->
            IsRedirect = lists:member(Status, [301, 302, 303, 307, 308]),
            Loc = find_header_ci(<<"location">>, HdrPairs),
            case {IsRedirect, Loc, RedirectMode} of
                {true, LocBin, <<"error">>} when is_binary(LocBin) ->
                    transport_close(Transport, Sock),
                    {error, ?H:make_error(<<"TypeError">>, <<"fetch failed: unexpected redirect">>)};
                {true, LocBin, <<"follow">>} when is_binary(LocBin) ->
                    transport_close(Transport, Sock),
                    NextUrl = resolve_redirect_url(UrlMap, LocBin),
                    {NextMethod, NextBody, NextHdrs} = case Status of
                        S when S =:= 303 orelse ((S =:= 301 orelse S =:= 302) andalso Method =:= <<"POST">>) ->
                            {<<"GET">>, <<>>, maps:remove(<<"content-length">>, maps:remove(<<"content-type">>, HdrsMap))};
                        _ ->
                            {Method, BodyBin, HdrsMap}
                    end,
                    do_fetch_with_redirects(NextUrl, NextMethod, maps:remove(<<"host">>, NextHdrs), NextBody, RedirectMode, Count + 1, true);
                _ ->
                    case is_streaming_response(HdrPairs, IsHead, Status) of
                        true ->
                            {stream, Head#{url => Url, redirected => Redirected}};
                        false ->
                            NoBody = IsHead orelse Status =:= 204 orelse Status =:= 304 orelse (Status >= 100 andalso Status < 200),
                            case read_http_body(Sock, Transport, HdrPairs, RestBin, NoBody, false, Timeout) of
                                {ok, RespBody, Trailing, BodyReusable} ->
                                    RespConn = find_header_ci(<<"connection">>, HdrPairs),
                                    CanReuse = BodyReusable andalso
                                        (Trailing =:= <<>>) andalso
                                        (Ver =:= <<"1.1">>) andalso
                                        (RespConn =:= undefined orelse fast_lower(RespConn) =/= <<"close">>),
                                    case {CanReuse, WantKeepAlive, Transport} of
                                        {true, true, gen_tcp} ->
                                            case FromPool of
                                                true -> http_pool_checkin_pooled(Host, ReqPort, Sock);
                                                false -> http_pool_checkin(Host, ReqPort, Sock)
                                            end;
                                        _ ->
                                            transport_close(Transport, Sock)
                                    end,
                                    {ok, #{
                                        version => Ver,
                                        status => Status,
                                        status_text => StatusText,
                                        headers => HdrPairs,
                                        body => RespBody,
                                        url => Url,
                                        redirected => Redirected
                                    }};
                                {error, Reason} ->
                                    transport_close(Transport, Sock),
                                    {error, Reason}
                            end
                    end
            end;
        {error, Reason} ->
            {error, Reason}
    end.

resolve_redirect_url(BaseMap, LocBin) ->
    case binary:match(LocBin, <<"://">>) of
        {_, _} ->
            LocBin;
        nomatch ->
            Proto = maps:get(protocol, BaseMap, <<"http:">>),
            Host = maps:get(host, BaseMap, maps:get(hostname, BaseMap, <<"localhost">>)),
            case LocBin of
                <<"//", _/binary>> ->
                    <<Proto/binary, LocBin/binary>>;
                <<"/", _/binary>> ->
                    <<Proto/binary, "//", Host/binary, LocBin/binary>>;
                _ ->
                    <<Proto/binary, "//", Host/binary, "/", LocBin/binary>>
            end
    end.

maybe_decompress_body(HdrPairs, BodyBin) ->
    case find_header_ci(<<"content-encoding">>, HdrPairs) of
        undefined ->
            BodyBin;
        Enc ->
            case string:lowercase(string:trim(Enc)) of
                <<"gzip">> ->
                    try zlib:gunzip(BodyBin) catch _:_ -> BodyBin end;
                <<"deflate">> ->
                    try zlib:uncompress(BodyBin) catch _:_ -> BodyBin end;
                _ ->
                    BodyBin
            end
    end.

is_signal_aborted(Signal) ->
    case ?H:is_nullish(Signal) of
        true -> false;
        false -> ?H:to_bool(?H:get(Signal, <<"aborted">>, false))
    end.

make_abort_error(Signal) ->
    case ?H:get(Signal, <<"reason">>) of
        undefined -> ?H:make_error(<<"AbortError">>, <<"The operation was aborted">>);
        Reason -> Reason
    end.

encode_fetch_body(undefined) -> {<<>>, undefined};
encode_fetch_body(null) -> {<<>>, undefined};
encode_fetch_body(Bin) when is_binary(Bin) -> {Bin, <<"text/plain;charset=UTF-8">>};
encode_fetch_body(Val) ->
    case ?H:obj_state_get(web_form_data, Val) of
        Entries when is_list(Entries) ->
            Boundary = <<"----sunbeamFormBoundary", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
            Parts = lists:map(fun({K, V}) ->
                VBin = ?H:to_bytes(V),
                [<<"--">>, Boundary, <<"\r\nContent-Disposition: form-data; name=\"">>, K, <<"\"\r\n\r\n">>, VBin, <<"\r\n">>]
            end, Entries),
            Body = iolist_to_binary([Parts, <<"--">>, Boundary, <<"--\r\n">>]),
            {Body, <<"multipart/form-data; boundary=", Boundary/binary>>};
        undefined ->
            case ?H:obj_state_get(url_search_params, Val) of
                undefined ->
                    %% Also check URLSearchParams via toString / constructor name
                    case is_url_search_params(Val) of
                        true ->
                            Str = ?H:to_bin(?H:call_method(Val, <<"toString">>, [])),
                            {Str, <<"application/x-www-form-urlencoded;charset=UTF-8">>};
                        false ->
                            {?H:to_bytes(Val), undefined}
                    end;
                _ ->
                    Str = ?H:to_bin(?H:call_method(Val, <<"toString">>, [])),
                    {Str, <<"application/x-www-form-urlencoded;charset=UTF-8">>}
            end
    end.

is_url_search_params({ts_obj, _} = Obj) ->
    case ?H:get(Obj, <<"constructor">>) of
        undefined -> false;
        Ctor -> ?H:get(Ctor, <<"name">>) =:= <<"URLSearchParams">>
    end;
is_url_search_params(_) ->
    false.

headers_obj_to_req_map(HdrsObj) ->
    lists:foldl(fun({K, V}, Acc) ->
        Acc#{string:lowercase(K) => {K, V}}
    end, #{}, combined_header_entries(HdrsObj)).

%%====================================================================
%% 7. Argument Parsers & Shared Helpers
%%====================================================================

parse_request_args(DefaultTls, Args) ->
    A0 = ?H:arg(Args, 0),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    case A0 of
        {ts_obj, A0Ref} ->
            case sunbeam_js:get_heap(A0Ref) of
                #{props := #{<<"href">> := {v, Href}}} when is_binary(Href) ->
                    {OptsObj, Cb} = case ?H:is_callable(A1) of
                        true -> {undefined, A1};
                        false -> {A1, A2}
                    end,
                    parse_request_url_and_opts(DefaultTls, Href, OptsObj, Cb);
                #{props := Props} ->
                    case maps:is_key(<<"href">>, Props) of
                        true ->
                            case ?H:get(A0, <<"href">>) of
                                Href when is_binary(Href) ->
                                    {OptsObj, Cb} = case ?H:is_callable(A1) of
                                        true -> {undefined, A1};
                                        false -> {A1, A2}
                                    end,
                                    parse_request_url_and_opts(DefaultTls, Href, OptsObj, Cb);
                                _ ->
                                    Cb = case ?H:is_callable(A1) of true -> A1; false -> A2 end,
                                    {merge_req_opts_props(default_req_base(DefaultTls), Props, A0), Cb}
                            end;
                        false ->
                            Cb = case ?H:is_callable(A1) of true -> A1; false -> A2 end,
                            {merge_req_opts_props(default_req_base(DefaultTls), Props, A0), Cb}
                    end;
                _ ->
                    parse_request_args_slow(DefaultTls, A0, A1, A2)
            end;
        _ ->
            parse_request_args_slow(DefaultTls, A0, A1, A2)
    end.

default_req_base(DefaultTls) ->
    #{
        is_tls => DefaultTls,
        hostname => <<"localhost">>,
        port => case DefaultTls of true -> 443; false -> 80 end,
        path => <<"/">>,
        method => <<"GET">>,
        headers => #{},
        timeout => 30000,
        reject_unauth => true
    }.

parse_request_url_and_opts(DefaultTls, UrlBin, OptsObj, Cb) ->
    U = sunbeam_node_url:parse_url_map(UrlBin),
    Proto = maps:get(protocol, U, case DefaultTls of true -> <<"https:">>; false -> <<"http:">> end),
    IsTls = Proto =:= <<"https:">>,
    Host = strip_brackets(maps:get(hostname, U, <<"localhost">>)),
    Port = case maps:get(port, U, <<>>) of
        <<>> -> case IsTls of true -> 443; false -> 80 end;
        PBin -> binary_to_integer(PBin)
    end,
    PName = case maps:get(pathname, U, <<"/">>) of <<>> -> <<"/">>; P -> P end,
    Srch = maps:get(search, U, <<>>),
    Base = #{
        is_tls => IsTls,
        hostname => Host,
        port => Port,
        path => <<PName/binary, Srch/binary>>,
        method => <<"GET">>,
        headers => #{},
        timeout => 30000,
        reject_unauth => true
    },
    {merge_req_opts(Base, OptsObj), Cb}.

parse_request_args_slow(DefaultTls, A0, A1, A2) ->
    {UrlOpt, OptsObj, Cb} = case is_binary(A0) of
        true ->
            case ?H:is_callable(A1) of
                true -> {A0, undefined, A1};
                false -> {A0, A1, A2}
            end;
        false ->
            case ?H:is_nullish(A0) of
                true -> {undefined, undefined, A1};
                false ->
                    case ?H:get(A0, <<"href">>) of
                        Href when is_binary(Href) ->
                            case ?H:is_callable(A1) of
                                true -> {Href, undefined, A1};
                                false -> {Href, A1, A2}
                            end;
                        _ ->
                            {undefined, A0, case ?H:is_callable(A1) of true -> A1; false -> A2 end}
                    end
            end
    end,
    case UrlOpt of
        undefined -> {merge_req_opts(default_req_base(DefaultTls), OptsObj), Cb};
        UrlBin -> parse_request_url_and_opts(DefaultTls, UrlBin, OptsObj, Cb)
    end.

merge_req_opts(Base, undefined) -> Base;
merge_req_opts(Base, null) -> Base;
merge_req_opts(Base, {ts_obj, OptsRef} = Opts) ->
    case sunbeam_js:get_heap(OptsRef) of
        #{props := Props} ->
            merge_req_opts_props(Base, Props, Opts);
        _ ->
            merge_req_opts_slow(Base, Opts)
    end;
merge_req_opts(Base, Opts) ->
    merge_req_opts_slow(Base, Opts).

merge_req_opts_props(Base, Props, Opts) ->
    ProtoVal = opt_prop(Props, <<"protocol">>, Opts),
    IsTls = case ProtoVal of
        undefined -> maps:get(is_tls, Base);
        Proto -> fast_lower(?H:to_bin(Proto)) =:= <<"https:">>
    end,
    Hostname = case opt_prop(Props, <<"hostname">>, Opts) of
        undefined ->
            case opt_prop(Props, <<"host">>, Opts) of
                undefined -> maps:get(hostname, Base);
                H ->
                    HBin = ?H:to_bin(H),
                    case binary:split(HBin, pat_colon()) of
                        [HPart, _] -> HPart;
                        _ -> HBin
                    end
            end;
        HN -> ?H:to_bin(HN)
    end,
    Port = case opt_prop(Props, <<"port">>, Opts) of
        undefined ->
            case ProtoVal of
                undefined -> maps:get(port, Base);
                _ -> case IsTls of true -> 443; false -> 80 end
            end;
        PVal -> ?H:to_int(PVal, maps:get(port, Base))
    end,
    Path = case opt_prop(Props, <<"path">>, Opts) of
        undefined -> maps:get(path, Base);
        Pa -> ?H:to_bin(Pa)
    end,
    Method = case opt_prop(Props, <<"method">>, Opts) of
        undefined -> maps:get(method, Base);
        M -> fast_upper_method(?H:to_bin(M))
    end,
    Timeout = case opt_prop(Props, <<"timeout">>, Opts) of
        undefined -> maps:get(timeout, Base);
        T -> ?H:to_int(T, 30000)
    end,
    RejectUnauth = case opt_prop(Props, <<"rejectUnauthorized">>, Opts) of
        undefined -> maps:get(reject_unauth, Base);
        RU -> ?H:to_bool(RU)
    end,
    Hdrs0 = maps:get(headers, Base),
    Hdrs1 = case opt_prop(Props, <<"headers">>, Opts) of
        undefined -> Hdrs0;
        HArg -> merge_headers_arg(HArg, Hdrs0)
    end,
    Base#{
        is_tls => IsTls,
        hostname => Hostname,
        port => Port,
        path => Path,
        method => Method,
        headers => Hdrs1,
        timeout => Timeout,
        reject_unauth => RejectUnauth
    }.

opt_prop(Props, Key, Obj) ->
    case maps:find(Key, Props) of
        {ok, {v, V}} -> V;
        {ok, _} -> ?H:get(Obj, Key);
        error -> undefined
    end.

merge_req_opts_slow(Base, Opts) ->
    case ?H:is_nullish(Opts) of
        true -> Base;
        false ->
            IsTls = case ?H:get(Opts, <<"protocol">>) of
                undefined -> maps:get(is_tls, Base);
                Proto -> fast_lower(?H:to_bin(Proto)) =:= <<"https:">>
            end,
            Hostname = case ?H:get(Opts, <<"hostname">>) of
                undefined ->
                    case ?H:get(Opts, <<"host">>) of
                        undefined -> maps:get(hostname, Base);
                        H ->
                            case binary:split(?H:to_bin(H), pat_colon()) of
                                [HPart, _] -> HPart;
                                _ -> ?H:to_bin(H)
                            end
                    end;
                HN -> ?H:to_bin(HN)
            end,
            Port = case ?H:get(Opts, <<"port">>) of
                undefined ->
                    case ?H:get(Opts, <<"protocol">>) of
                        undefined -> maps:get(port, Base);
                        _ -> case IsTls of true -> 443; false -> 80 end
                    end;
                PVal -> ?H:to_int(PVal, maps:get(port, Base))
            end,
            Path = case ?H:get(Opts, <<"path">>) of
                undefined -> maps:get(path, Base);
                Pa -> ?H:to_bin(Pa)
            end,
            Method = case ?H:get(Opts, <<"method">>) of
                undefined -> maps:get(method, Base);
                M -> fast_upper_method(?H:to_bin(M))
            end,
            Timeout = case ?H:get(Opts, <<"timeout">>) of
                undefined -> maps:get(timeout, Base);
                T -> ?H:to_int(T, 30000)
            end,
            RejectUnauth = case ?H:get(Opts, <<"rejectUnauthorized">>) of
                undefined -> maps:get(reject_unauth, Base);
                RU -> ?H:to_bool(RU)
            end,
            Hdrs0 = maps:get(headers, Base),
            Hdrs1 = case ?H:get(Opts, <<"headers">>) of
                undefined -> Hdrs0;
                HArg ->
                    lists:foldl(fun({K, V}, Acc) ->
                        Acc#{fast_lower(K) => {K, V}}
                    end, Hdrs0, ?H:obj_pairs(HArg))
            end,
            Base#{
                is_tls => IsTls,
                hostname => Hostname,
                port => Port,
                path => Path,
                method => Method,
                headers => Hdrs1,
                timeout => Timeout,
                reject_unauth => RejectUnauth
            }
    end.

parse_listen_args(Args) ->
    A0 = ?H:arg(Args, 0),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    A3 = ?H:arg(Args, 3),
    case ?H:is_nullish(A0) of
        true -> {0, undefined, 511, undefined};
        false ->
            case ?H:is_callable(A0) of
                true -> {0, undefined, 511, A0};
                false when is_integer(A0); is_float(A0) ->
                    Port = ?H:to_int(A0, 0),
                    case ?H:is_callable(A1) of
                        true -> {Port, undefined, 511, A1};
                        false ->
                            case is_binary(A1) of
                                true ->
                                    case ?H:is_callable(A2) of
                                        true -> {Port, A1, 511, A2};
                                        false -> {Port, A1, ?H:to_int(A2, 511), A3}
                                    end;
                                false ->
                                    {Port, undefined, ?H:to_int(A1, 511), case ?H:is_callable(A2) of true -> A2; false -> A3 end}
                            end
                    end;
                false ->
                    Port = ?H:to_int(?H:get(A0, <<"port">>), 0),
                    Host = case ?H:get(A0, <<"host">>) of
                        undefined -> undefined;
                        H -> ?H:to_bin(H)
                    end,
                    Backlog = ?H:to_int(?H:get(A0, <<"backlog">>), 511),
                    Cb = case ?H:is_callable(A1) of true -> A1; false -> undefined end,
                    {Port, Host, Backlog, Cb}
            end
    end.

parse_write_args(Args) ->
    parse_write_args3(?H:arg(Args, 0, <<>>), ?H:arg(Args, 1), ?H:arg(Args, 2)).

parse_write_args3(Data, undefined, undefined) when is_binary(Data) ->
    {Data, undefined};
parse_write_args3(Data0, A1, A2) ->
    Data = case Data0 of undefined -> <<>>; _ -> Data0 end,
    {Enc, Cb} = case ?H:is_callable(A1) of
        true -> {<<"utf8">>, A1};
        false ->
            E = case ?H:is_nullish(A1) of true -> <<"utf8">>; false -> ?H:to_bin(A1) end,
            {E, A2}
    end,
    Bin = case is_binary(Data) of
        true -> ?H:encode_bytes(Data, Enc);
        false -> ?H:to_bytes(Data, Enc)
    end,
    {Bin, Cb}.

parse_end_args(Args) ->
    parse_end_args3(?H:arg(Args, 0), ?H:arg(Args, 1), ?H:arg(Args, 2)).

parse_end_args3(undefined, undefined, undefined) ->
    {undefined, <<"utf8">>, undefined};
parse_end_args3(A0, undefined, undefined) when is_binary(A0) ->
    {A0, <<"utf8">>, undefined};
parse_end_args3(A0, A1, A2) ->
    case ?H:is_nullish(A0) of
        true -> {undefined, <<"utf8">>, undefined};
        false ->
            case ?H:is_callable(A0) of
                true -> {undefined, <<"utf8">>, A0};
                false ->
                    case ?H:is_callable(A1) of
                        true -> {A0, <<"utf8">>, A1};
                        false ->
                            Enc = case ?H:is_nullish(A1) of true -> <<"utf8">>; false -> ?H:to_bin(A1) end,
                            {A0, Enc, A2}
                    end
            end
    end.

parse_bind_ip(undefined) -> undefined;
parse_bind_ip(<<>>) -> undefined;
parse_bind_ip(<<"localhost">>) -> {ipv4, {127, 0, 0, 1}};
parse_bind_ip(<<"0.0.0.0">>) -> {ipv4, {0, 0, 0, 0}};
parse_bind_ip(<<"::">>) -> {ipv6, {0, 0, 0, 0, 0, 0, 0, 0}};
parse_bind_ip(HostBin) when is_binary(HostBin) ->
    Str = binary_to_list(HostBin),
    case inet:parse_ipv4strict_address(Str) of
        {ok, Ip4} -> {ipv4, Ip4};
        {error, _} ->
            case inet:parse_ipv6strict_address(Str) of
                {ok, Ip6} -> {ipv6, Ip6};
                {error, _} -> undefined
            end
    end.

build_tls_client_opts(HostStr, RejectUnauth) ->
    VerifyOpts = case RejectUnauth of
        false -> [{verify, verify_none}];
        true ->
            try [{verify, verify_peer}, {cacerts, public_key:cacerts_get()}]
            catch _:_ -> [{verify, verify_none}]
            end
    end,
    SniOpt = case inet:parse_address(HostStr) of
        {ok, _} -> [{server_name_indication, disable}];
        {error, _} -> [{server_name_indication, HostStr}]
    end,
    [binary, {packet, raw}, {active, false}] ++ VerifyOpts ++ SniOpt.

try_build_nif_tls_ctx(Opts) ->
    case ?H:nif_loaded() andalso not ?H:is_nullish(Opts) of
        false ->
            fallback;
        true ->
            %% Fall back to Erlang ssl only if mTLS / PFX / custom ALPN options are requested
            HasExotic =
                ?H:get(Opts, <<"requestCert">>) =:= true orelse
                not ?H:is_nullish(?H:get(Opts, <<"pfx">>)) orelse
                not ?H:is_nullish(?H:get(Opts, <<"ALPNProtocols">>)),
            case HasExotic of
                true ->
                    fallback;
                false ->
                    CertVal = ?H:get(Opts, <<"cert">>),
                    KeyVal = ?H:get(Opts, <<"key">>),
                    case {?H:is_nullish(CertVal), ?H:is_nullish(KeyVal)} of
                        {false, false} ->
                            CertBin = ?H:to_bytes(CertVal),
                            KeyBin = ?H:to_bytes(KeyVal),
                            try sunbeam_nif:tls_ctx_new(CertBin, KeyBin) of
                                {ok, CtxRes} -> {ok, CtxRes};
                                _ -> fallback
                            catch
                                _:_ -> fallback
                            end;
                        _ ->
                            fallback
                    end
            end
    end.

build_tls_server_opts(Opts) ->
    case ?H:is_nullish(Opts) of
        true -> [];
        false ->
            CertOpt = case ?H:get(Opts, <<"cert">>) of
                undefined -> [];
                CertVal ->
                    case [Der || {'Certificate', Der, _} <- public_key:pem_decode(?H:to_bytes(CertVal))] of
                        [First] -> [{cert, First}];
                        [First | _] = Chain -> [{cert, First}, {cacerts, Chain}];
                        [] -> []
                    end
            end,
            KeyOpt = case ?H:get(Opts, <<"key">>) of
                undefined -> [];
                KeyVal ->
                    case public_key:pem_decode(?H:to_bytes(KeyVal)) of
                        [{KeyType, Der, _} | _] -> [{key, {KeyType, Der}}];
                        [] -> []
                    end
            end,
            CertOpt ++ KeyOpt
    end.

make_js_iterator(List) ->
    Cell = sunbeam_rt:cell_new(List),
    Iter = ?H:new_obj([]),
    ?H:set(Iter, <<"next">>, ?H:fn(fun(_, _) ->
        case sunbeam_rt:cell_get(Cell) of
            [H | T] ->
                sunbeam_rt:cell_set(Cell, T),
                ?H:new_obj([{<<"value">>, H}, {<<"done">>, false}]);
            [] ->
                ?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}])
        end
    end, <<"next">>, 0)),
    ?H:set(Iter, {ts_sym, iterator, <<"Symbol.iterator">>}, ?H:fn(fun(Self, _) -> Self end, <<"iterator">>, 0)),
    Iter.

binary_to_uint8array(Bin) when is_binary(Bin) ->
    Uint8Ctor = sunbeam_rt:get_global(<<"Uint8Array">>),
    case ?H:is_nullish(Uint8Ctor) of
        false ->
            TA = ?H:construct(Uint8Ctor, [byte_size(Bin)]),
            write_bin_to_ta(TA, 0, Bin),
            TA;
        true ->
            ?H:from_bytes(Bin)
    end.

binary_to_array_buffer(Bin) when is_binary(Bin) ->
    TA = binary_to_uint8array(Bin),
    case ?H:get(TA, <<"buffer">>) of
        undefined -> TA;
        AB -> AB
    end.

write_bin_to_ta(_TA, _Idx, <<>>) -> ok;
write_bin_to_ta(TA, Idx, <<B:8, Rest/binary>>) ->
    ?H:set(TA, Idx, B),
    write_bin_to_ta(TA, Idx + 1, Rest).

make_address_obj(Ip, Port) ->
    ?H:new_obj([
        {<<"port">>, Port},
        {<<"family">>, case tuple_size(Ip) of 8 -> <<"IPv6">>; _ -> <<"IPv4">> end},
        {<<"address">>, format_ip(Ip)}
    ]).

format_ip(Ip) ->
    unicode:characters_to_binary(inet:ntoa(Ip), utf8).

strip_brackets(<<"[", Rest/binary>> = Orig) ->
    case byte_size(Rest) > 0 andalso binary:last(Rest) =:= $] of
        true -> binary:part(Rest, 0, byte_size(Rest) - 1);
        false -> Orig
    end;
strip_brackets(Bin) ->
    Bin.

join_bins([], _Sep) -> <<>>;
join_bins([Single], _Sep) -> Single;
join_bins([H | T], Sep) ->
    iolist_to_binary([H | [[Sep, X] || X <- T]]).

parse_int_safe(Bin, Default) when is_binary(Bin) ->
    try binary_to_integer(Bin)
    catch _:_ ->
        try binary_to_integer(trim_ascii_ws(Bin))
        catch _:_ -> Default
        end
    end;
parse_int_safe(Bin, Default) ->
    try binary_to_integer(string:trim(Bin))
    catch _:_ -> Default
    end.

%%====================================================================
%% 8. Standard HTTP Constants (METHODS & STATUS_CODES)
%%====================================================================

methods_arr() ->
    ?H:list_to_arr([
        <<"ACL">>, <<"BIND">>, <<"CHECKOUT">>, <<"CONNECT">>, <<"COPY">>,
        <<"DELETE">>, <<"GET">>, <<"HEAD">>, <<"LINK">>, <<"LOCK">>,
        <<"M-SEARCH">>, <<"MERGE">>, <<"MKACTIVITY">>, <<"MKCALENDAR">>,
        <<"MKCOL">>, <<"MOVE">>, <<"NOTIFY">>, <<"OPTIONS">>, <<"PATCH">>,
        <<"POST">>, <<"PROPFIND">>, <<"PROPPATCH">>, <<"PURGE">>, <<"PUT">>,
        <<"REBIND">>, <<"REPORT">>, <<"SEARCH">>, <<"SOURCE">>, <<"SUBSCRIBE">>,
        <<"TRACE">>, <<"UNBIND">>, <<"UNLINK">>, <<"UNLOCK">>, <<"UNSUBSCRIBE">>
    ]).

status_codes_obj() ->
    ?H:new_obj([
        {<<"100">>, <<"Continue">>},
        {<<"101">>, <<"Switching Protocols">>},
        {<<"102">>, <<"Processing">>},
        {<<"103">>, <<"Early Hints">>},
        {<<"200">>, <<"OK">>},
        {<<"201">>, <<"Created">>},
        {<<"202">>, <<"Accepted">>},
        {<<"203">>, <<"Non-Authoritative Information">>},
        {<<"204">>, <<"No Content">>},
        {<<"205">>, <<"Reset Content">>},
        {<<"206">>, <<"Partial Content">>},
        {<<"300">>, <<"Multiple Choices">>},
        {<<"301">>, <<"Moved Permanently">>},
        {<<"302">>, <<"Found">>},
        {<<"303">>, <<"See Other">>},
        {<<"304">>, <<"Not Modified">>},
        {<<"307">>, <<"Temporary Redirect">>},
        {<<"308">>, <<"Permanent Redirect">>},
        {<<"400">>, <<"Bad Request">>},
        {<<"401">>, <<"Unauthorized">>},
        {<<"402">>, <<"Payment Required">>},
        {<<"403">>, <<"Forbidden">>},
        {<<"404">>, <<"Not Found">>},
        {<<"405">>, <<"Method Not Allowed">>},
        {<<"406">>, <<"Not Acceptable">>},
        {<<"408">>, <<"Request Timeout">>},
        {<<"409">>, <<"Conflict">>},
        {<<"410">>, <<"Gone">>},
        {<<"411">>, <<"Length Required">>},
        {<<"412">>, <<"Precondition Failed">>},
        {<<"413">>, <<"Payload Too Large">>},
        {<<"414">>, <<"URI Too Long">>},
        {<<"415">>, <<"Unsupported Media Type">>},
        {<<"416">>, <<"Range Not Satisfiable">>},
        {<<"418">>, <<"I'm a Teapot">>},
        {<<"422">>, <<"Unprocessable Entity">>},
        {<<"426">>, <<"Upgrade Required">>},
        {<<"429">>, <<"Too Many Requests">>},
        {<<"431">>, <<"Request Header Fields Too Large">>},
        {<<"451">>, <<"Unavailable For Legal Reasons">>},
        {<<"500">>, <<"Internal Server Error">>},
        {<<"501">>, <<"Not Implemented">>},
        {<<"502">>, <<"Bad Gateway">>},
        {<<"503">>, <<"Service Unavailable">>},
        {<<"504">>, <<"Gateway Timeout">>},
        {<<"505">>, <<"HTTP Version Not Supported">>}
    ]).

status_text_for(100) -> <<"Continue">>;
status_text_for(101) -> <<"Switching Protocols">>;
status_text_for(200) -> <<"OK">>;
status_text_for(201) -> <<"Created">>;
status_text_for(202) -> <<"Accepted">>;
status_text_for(204) -> <<"No Content">>;
status_text_for(206) -> <<"Partial Content">>;
status_text_for(301) -> <<"Moved Permanently">>;
status_text_for(302) -> <<"Found">>;
status_text_for(303) -> <<"See Other">>;
status_text_for(304) -> <<"Not Modified">>;
status_text_for(307) -> <<"Temporary Redirect">>;
status_text_for(308) -> <<"Permanent Redirect">>;
status_text_for(400) -> <<"Bad Request">>;
status_text_for(401) -> <<"Unauthorized">>;
status_text_for(403) -> <<"Forbidden">>;
status_text_for(404) -> <<"Not Found">>;
status_text_for(405) -> <<"Method Not Allowed">>;
status_text_for(408) -> <<"Request Timeout">>;
status_text_for(409) -> <<"Conflict">>;
status_text_for(410) -> <<"Gone">>;
status_text_for(413) -> <<"Payload Too Large">>;
status_text_for(415) -> <<"Unsupported Media Type">>;
status_text_for(422) -> <<"Unprocessable Entity">>;
status_text_for(429) -> <<"Too Many Requests">>;
status_text_for(500) -> <<"Internal Server Error">>;
status_text_for(501) -> <<"Not Implemented">>;
status_text_for(502) -> <<"Bad Gateway">>;
status_text_for(503) -> <<"Service Unavailable">>;
status_text_for(504) -> <<"Gateway Timeout">>;
status_text_for(_) -> <<"Unknown">>.
