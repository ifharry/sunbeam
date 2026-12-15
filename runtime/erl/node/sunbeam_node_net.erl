%%%-------------------------------------------------------------------
%%% @doc Node.js `net`, `dgram`, `dns`, `dns/promises`, and `tls`
%%% modules backed by real Erlang/OTP `gen_tcp`, `gen_udp`, `inet`,
%%% `inet_res`, and `ssl`.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_net).

-export([
    net_exports/0,
    dgram_exports/0,
    dns_exports/0,
    dns_promises_exports/0,
    tls_exports/0,
    wrap_upgraded_socket/4,
    wrap_upgraded_send_lock/1,
    run_upgraded_socket_loop/4,
    start_upgrade_dispatcher/0
]).

-define(H, sunbeam_node_helpers).
-define(EV, sunbeam_node_events).

%%====================================================================
%% 1. `net` Module (gen_tcp)
%%====================================================================

net_exports() ->
    ServerCtor = net_server_ctor(),
    SocketCtor = net_socket_ctor(),
    CreateServerFn = ?H:fn(fun(_This, Args) ->
        ?H:construct(ServerCtor, Args)
    end, <<"createServer">>, 2),
    ConnectFn = ?H:fn(fun(_This, Args) ->
        Sock = ?H:construct(SocketCtor, []),
        ?H:call_method(Sock, <<"connect">>, Args),
        Sock
    end, <<"connect">>, 3),
    ?H:make_module([
        {<<"Server">>, ServerCtor},
        {<<"Socket">>, SocketCtor},
        {<<"createServer">>, CreateServerFn},
        {<<"createConnection">>, ConnectFn},
        {<<"connect">>, ConnectFn},
        {<<"isIP">>, ?H:fn(fun net_is_ip/2, <<"isIP">>, 1)},
        {<<"isIPv4">>, ?H:fn(fun net_is_ipv4/2, <<"isIPv4">>, 1)},
        {<<"isIPv6">>, ?H:fn(fun net_is_ipv6/2, <<"isIPv6">>, 1)},
        {<<"getDefaultAutoSelectFamily">>, ?H:fn(fun(_, _) ->
            ?H:state_get(net_auto_select_family, true)
        end, <<"getDefaultAutoSelectFamily">>, 0)},
        {<<"setDefaultAutoSelectFamily">>, ?H:fn(fun(_, Args) ->
            Val = ?H:arg(Args, 0),
            case is_boolean(Val) of
                true ->
                    ?H:state_put(net_auto_select_family, Val),
                    undefined;
                false ->
                    Err = ?H:make_error(<<"TypeError">>, <<"The \"value\" argument must be of type boolean">>),
                    ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_TYPE">>),
                    sunbeam_rt:throw_js(Err)
            end
        end, <<"setDefaultAutoSelectFamily">>, 1)},
        {<<"getDefaultAutoSelectFamilyAttemptTimeout">>, ?H:fn(fun(_, _) ->
            ?H:state_get(net_auto_select_family_timeout, 250)
        end, <<"getDefaultAutoSelectFamilyAttemptTimeout">>, 0)},
        {<<"setDefaultAutoSelectFamilyAttemptTimeout">>, ?H:fn(fun(_, Args) ->
            Val = ?H:arg(Args, 0),
            if
                (is_integer(Val) orelse is_float(Val)) andalso Val > 0 ->
                    Clamped = max(10, trunc(Val)),
                    ?H:state_put(net_auto_select_family_timeout, Clamped),
                    undefined;
                is_integer(Val) orelse is_float(Val) ->
                    Err = ?H:make_error(<<"RangeError">>, <<"The value of \"value\" is out of range. It must be >= 1.">>),
                    ?H:set(Err, <<"code">>, <<"ERR_OUT_OF_RANGE">>),
                    sunbeam_rt:throw_js(Err);
                true ->
                    Err = ?H:make_error(<<"TypeError">>, <<"The \"value\" argument must be of type number">>),
                    ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_TYPE">>),
                    sunbeam_rt:throw_js(Err)
            end
        end, <<"setDefaultAutoSelectFamilyAttemptTimeout">>, 1)},
        {<<"__wsSendFrame">>, ?H:fn(fun(_, Args) ->
            SockObj = ?H:arg(Args, 0),
            Op = trunc(?H:to_int(?H:arg(Args, 1, 1), 1)),
            Payload = ?H:arg(Args, 2, <<>>),
            Bin = if is_binary(Payload) -> Payload; true -> sunbeam_node_buffer:get_bytes(Payload) end,
            Frame = sunbeam_nif:ws_frame_encode(Op, Bin),
            case erlang:get({net_sock_fast, SockObj}) of
                {WriterPid, _} when is_pid(WriterPid) ->
                    WriterPid ! {sock_send, Frame},
                    true;
                _ ->
                    case ?H:obj_state_get(net_socket, SockObj) of
                        #{writer := WriterPid} when is_pid(WriterPid) ->
                            erlang:put({net_sock_fast, SockObj}, {WriterPid, undefined}),
                            WriterPid ! {sock_send, Frame},
                            true;
                        _ ->
                            net_socket_write(SockObj, [sunbeam_node_buffer:from_binary(Frame)])
                    end
            end
        end, <<"__wsSendFrame">>, 3)},
        {<<"__wsParseFrames">>, ?H:fn(fun(_, Args) ->
            Pend = ?H:arg(Args, 0, <<>>),
            Chunk = ?H:arg(Args, 1, <<>>),
            CBin = if is_binary(Chunk) -> Chunk; true -> sunbeam_node_buffer:get_bytes(Chunk) end,
            Raw = case Pend of
                <<>> -> CBin;
                undefined -> CBin;
                P when is_binary(P) -> <<P/binary, CBin/binary>>;
                P -> <<(sunbeam_node_buffer:get_bytes(P))/binary, CBin/binary>>
            end,
            {Frames, Rest} = sunbeam_nif:ws_parse_frames(Raw),
            JsFrames = [
                begin
                    PayVal = case Op of
                        1 -> PayBin;
                        _ -> sunbeam_node_buffer:from_binary(PayBin)
                    end,
                    sunbeam_js:new_array([Op, PayVal])
                end
                || {_Fin, Op, PayBin} <- Frames
            ],
            sunbeam_js:new_array([sunbeam_js:new_array(JsFrames), Rest])
        end, <<"__wsParseFrames">>, 2)}
    ]).

net_is_ip(_This, Args) ->
    Val = ?H:arg(Args, 0),
    case Val of
        undefined -> 0;
        null -> 0;
        B when is_boolean(B) -> 0;
        N when is_integer(N); is_float(N) -> 0;
        _ ->
            Bin = case is_binary(Val) of
                true -> Val;
                false -> ?H:to_bin(Val)
            end,
            case is_ascii_bin(Bin) of
                false -> 0;
                true ->
                    Str = binary_to_list(Bin),
                    case inet:parse_ipv4strict_address(Str) of
                        {ok, _} -> 4;
                        {error, _} ->
                            case is_strict_ipv6(Bin) of
                                true -> 6;
                                false -> 0
                            end
                    end
            end
    end.

is_ascii_bin(<<>>) -> true;
is_ascii_bin(<<C, Rest/binary>>) when C < 128 -> is_ascii_bin(Rest);
is_ascii_bin(_) -> false.

is_strict_ipv6(Bin) ->
    case binary:split(Bin, <<"%">>) of
        [AddrPart, ZonePart] ->
            byte_size(ZonePart) > 0 andalso
            is_valid_ipv6_zone(ZonePart) andalso
            case inet:parse_ipv6strict_address(binary_to_list(AddrPart)) of
                {ok, _} -> true;
                {error, _} -> false
            end;
        [AddrPart] ->
            case inet:parse_ipv6strict_address(binary_to_list(AddrPart)) of
                {ok, _} -> true;
                {error, _} -> false
            end
    end.

is_valid_ipv6_zone(<<>>) -> true;
is_valid_ipv6_zone(<<C, Rest/binary>>)
  when (C >= $0 andalso C =< $9);
       (C >= $a andalso C =< $z);
       (C >= $A andalso C =< $Z);
       C =:= $.; C =:= $_; C =:= $~; C =:= $- ->
    is_valid_ipv6_zone(Rest);
is_valid_ipv6_zone(_) ->
    false.

net_is_ipv4(This, Args) ->
    net_is_ip(This, Args) =:= 4.

net_is_ipv6(This, Args) ->
    net_is_ip(This, Args) =:= 6.

%%--------------------------------------------------------------------
%% net.Server
%%--------------------------------------------------------------------

net_server_ctor() ->
    case ?H:state_get(ctor_net_server) of
        undefined ->
            EE = ?EV:event_emitter_ctor(),
            Ctor = ?H:ctor(<<"Server">>, fun(This, Args) ->
                case sunbeam_js:instanceof(This, net_server_ctor()) of
                    false ->
                        ?H:construct(net_server_ctor(), Args);
                    true ->
                        ?EV:init_emitter(This),
                        A0 = ?H:arg(Args, 0),
                        A1 = ?H:arg(Args, 1),
                        {OptsArg, ConnListener} = case ?H:is_callable(A0) of
                            true -> {undefined, A0};
                            false ->
                                L = case ?H:is_callable(A1) of
                                    true -> A1;
                                    false -> undefined
                                end,
                                {A0, L}
                        end,
                        AllowHalfOpen = case ?H:is_nullish(OptsArg) of
                            true -> false;
                            false -> ?H:to_bool(?H:get(OptsArg, <<"allowHalfOpen">>, false))
                        end,
                        HandleId = {net_server, erlang:unique_integer([positive])},
                        ?H:obj_state_put(net_server, This, #{
                            handle_id => HandleId,
                            lsock => undefined,
                            acceptor => undefined,
                            holder_child => undefined,
                            holder_pid => undefined,
                            acceptor_children => undefined,
                            listening => false,
                            refed => false,
                            wants_ref => true,
                            allow_half_open => AllowHalfOpen,
                            address => null,
                            conn_counter => atomics:new(1, [{signed, true}])
                        }),
                        ?H:set(This, <<"listening">>, false),
                        case ConnListener of
                            undefined -> ok;
                            Fn -> ?EV:add_listener(This, <<"connection">>, Fn)
                        end,
                        This
                end
            end, EE),
            ?H:method(Ctor, <<"listen">>, fun net_server_listen/2),
            ?H:method(Ctor, <<"close">>, fun net_server_close/2),
            ?H:method(Ctor, <<"address">>, fun net_server_address/2),
            ?H:method(Ctor, <<"ref">>, fun net_server_ref/2),
            ?H:method(Ctor, <<"unref">>, fun net_server_unref/2),
            ?H:method(Ctor, <<"getConnections">>, fun(This, Args) ->
                Cb = ?H:arg(Args, 0),
                St = ?H:obj_state_get(net_server, This, #{}),
                Cnt = case maps:get(conn_counter, St, undefined) of
                    undefined -> maps:get(connections, St, 0);
                    Counter -> max(0, atomics:get(Counter, 1))
                end,
                case ?H:is_callable(Cb) of
                    true -> ?H:next_tick(fun() -> ?H:call(Cb, undefined, [null, Cnt]) end);
                    false -> ok
                end,
                This
            end),
            ?H:state_put(ctor_net_server, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

net_server_listen(This, Args) ->
    {Port, Host, Backlog, Cb} = parse_listen_args(Args),
    case ?H:is_callable(Cb) of
        true -> ?H:call_method(This, <<"once">>, [<<"listening">>, Cb]);
        false -> ok
    end,
    St = ?H:obj_state_get(net_server, This),
    HandleId = maps:get(handle_id, St),
    BaseOpts = [binary, {packet, raw}, {active, false}, {reuseaddr, true}, {nodelay, true}, {exit_on_close, false}, {backlog, Backlog}],
    ListenOpts = case parse_bind_ip(Host) of
        undefined -> BaseOpts;
        {ipv4, Ip} -> [{ip, Ip}, inet | BaseOpts];
        {ipv6, Ip} -> [{ip, Ip}, inet6 | BaseOpts]
    end,
    case gen_tcp:listen(Port, ListenOpts) of
        {ok, LSock} ->
            {ok, {BoundIp, BoundPort}} = inet:sockname(LSock),
            AddrObj = make_address_obj(BoundIp, BoundPort),
            _ = net_socket_ctor(),
            _ = sunbeam_node_buffer:buffer_ctor(),
            sunbeam_rt:mark_server_started(),
            {ok, HolderChildId, HolderPid} = sunbeam_node_sup:start_lsock_holder(fun() -> gen_tcp:close(LSock) end),
            _ = gen_tcp:controlling_process(LSock, HolderPid),
            AcceptorChildren = sunbeam_node_sup:start_acceptor_pool(
                net,
                sunbeam_node_sup:acceptor_count(),
                fun() -> tcp_accept_loop(LSock, This, false) end
            ),
            ShouldRef = maps:get(wants_ref, St, true),
            case ShouldRef of
                true -> ?H:event_loop_ref(HandleId);
                false -> ok
            end,
            ?H:obj_state_put(net_server, This, St#{
                lsock => LSock,
                acceptor => HolderPid,
                holder_child => HolderChildId,
                holder_pid => HolderPid,
                acceptor_children => AcceptorChildren,
                listening => true,
                refed => ShouldRef,
                address => AddrObj
            }),
            ?H:set(This, <<"listening">>, true),
            _ = sunbeam_event_loop:set_timeout(fun() ->
                ?EV:emit(This, <<"listening">>, [])
            end, 1),
            This;
        {error, Reason} ->
            Err = ?H:make_sys_error(?H:posix_code(Reason), <<"listen">>, undefined, ?H:posix_message(Reason)),
            ?H:post_callback(fun() ->
                ?EV:emit(This, <<"error">>, [Err])
            end),
            This
    end.

net_server_close(This, Args) ->
    Cb = ?H:arg(Args, 0),
    case ?H:is_callable(Cb) of
        true -> ?H:call_method(This, <<"once">>, [<<"close">>, Cb]);
        false -> ok
    end,
    St = ?H:obj_state_get(net_server, This, #{}),
    IsTls = maps:get(is_tls, St, false),
    case maps:get(lsock, St, undefined) of
        undefined -> ok;
        LSock ->
            try
                case IsTls of
                    true -> ssl:close(LSock);
                    false -> gen_tcp:close(LSock)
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
    ?H:obj_state_put(net_server, This, St#{
        lsock => undefined,
        holder_child => undefined,
        holder_pid => undefined,
        acceptor_children => undefined,
        listening => false,
        refed => false,
        address => null
    }),
    ?H:set(This, <<"listening">>, false),
    ?H:post_callback(fun() ->
        ?EV:emit(This, <<"close">>, [])
    end),
    This.

net_server_address(This, _Args) ->
    St = ?H:obj_state_get(net_server, This, #{}),
    maps:get(address, St, null).

net_server_ref(This, _Args) ->
    St = ?H:obj_state_get(net_server, This, #{}),
    case {maps:get(listening, St, false), maps:get(refed, St, false)} of
        {true, false} ->
            ?H:event_loop_ref(maps:get(handle_id, St)),
            ?H:obj_state_put(net_server, This, St#{refed => true, wants_ref => true});
        _ ->
            ?H:obj_state_put(net_server, This, St#{wants_ref => true})
    end,
    This.

net_server_unref(This, _Args) ->
    St = ?H:obj_state_get(net_server, This, #{}),
    case maps:get(refed, St, false) of
        true ->
            ?H:event_loop_unref(maps:get(handle_id, St)),
            ?H:obj_state_put(net_server, This, St#{refed => false, wants_ref => false});
        false ->
            ?H:obj_state_put(net_server, This, St#{wants_ref => false})
    end,
    This.

tcp_accept_loop(LSock, ServerObj, IsTls) ->
    case gen_tcp:accept(LSock) of
        {ok, CSock} ->
            ReaderPid = spawn_opt(fun() ->
                receive
                    go -> run_accepted_tcp_conn(CSock, gen_tcp, ServerObj);
                    stop -> ok
                end
            end, [{min_heap_size, 4096}]),
            case gen_tcp:controlling_process(CSock, ReaderPid) of
                ok ->
                    ReaderPid ! go;
                {error, _} ->
                    ReaderPid ! stop,
                    try gen_tcp:close(CSock) catch _:_ -> ok end
            end,
            tcp_accept_loop(LSock, ServerObj, IsTls);
        {error, closed} ->
            ok;
        {error, _Reason} ->
            ok
    end.

run_accepted_tcp_conn(CSock, Transport, ServerObj) ->
    sunbeam_node_sup:inc_connections_served(),
    sunbeam_event_loop:enter_active_proc(),
    SockObj = wrap_accepted_socket(CSock, Transport, self(), ServerObj),
    ConnOk = try
        ?EV:emit(ServerObj, <<"connection">>, [SockObj]),
        true
    catch
        Class:Reason:Stack ->
            isolate_tcp_crash(SockObj, Transport, CSock, Class, Reason, Stack),
            false
    after
        sunbeam_event_loop:leave_active_proc()
    end,
    case ConnOk of
        false ->
            ok;
        true ->
            St = ?H:obj_state_get(net_socket, SockObj, #{}),
            case maps:get(destroyed, St, false) of
                true ->
                    ok;
                false ->
                    Paused = maps:get(paused, St, false),
                    case Paused of
                        false -> set_sock_active_n(Transport, CSock);
                        true -> ok
                    end,
                    tcp_reader_loop(CSock, Transport, SockObj, Paused, infinity, true)
            end
    end.

isolate_tcp_crash(SockObj, Transport, Sock, Class, Reason, _Stack) ->
    sunbeam_node_sup:inc_crashes_isolated(),
    Msg = try
        case {Class, Reason} of
            {throw, {ts_throw, Err}} ->
                format_safe_js_err(Err);
            _ ->
                iolist_to_binary(io_lib:format("~p:~p", [Class, Reason]))
        end
    catch
        _:_ ->
            iolist_to_binary(io_lib:format("~p:~p", [Class, Reason]))
    end,
    try io:format(standard_error, "[sunbeam:sup] isolated TCP connection crash: ~ts~n", [Msg])
    catch _:_ -> ok
    end,
    try close_over_transport(Transport, Sock) catch _:_ -> ok end,
    try
        St = ?H:obj_state_get(net_socket, SockObj, #{}),
        stop_writer_pid(maps:get(writer, St, undefined)),
        case maps:get(destroyed, St, false) of
            true -> ok;
            false ->
                maybe_unref_socket(SockObj, St#{destroyed => true, sock => undefined}),
                ?H:set(SockObj, <<"readyState">>, <<"closed">>),
                ?H:set(SockObj, <<"destroyed">>, true)
        end
    catch
        _:_ -> ok
    end.

format_safe_js_err({ts_obj, _} = Err) ->
    try
        case ?H:get(Err, <<"message">>) of
            M when is_binary(M) -> M;
            _ -> ?H:to_bin(Err)
        end
    catch
        _:_ -> iolist_to_binary(io_lib:format("~p", [Err]))
    end;
format_safe_js_err({ts_err, _} = Err) ->
    try
        case ?H:get(Err, <<"message">>) of
            M when is_binary(M) -> M;
            _ -> ?H:to_bin(Err)
        end
    catch
        _:_ -> iolist_to_binary(io_lib:format("~p", [Err]))
    end;
format_safe_js_err(Err) ->
    try ?H:to_bin(Err)
    catch _:_ -> iolist_to_binary(io_lib:format("~p", [Err]))
    end.

%%--------------------------------------------------------------------
%% net.Socket
%%--------------------------------------------------------------------

net_socket_ctor() ->
    case ?H:state_get(ctor_net_socket) of
        undefined ->
            EE = ?EV:event_emitter_ctor(),
            Ctor = ?H:ctor(<<"Socket">>, fun(This, _Args) ->
                init_socket_obj(This, gen_tcp)
            end, EE),
            attach_socket_methods(Ctor),
            ?H:state_put(ctor_net_socket, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

init_socket_obj(This, Transport) ->
    ?EV:init_emitter(This),
    HandleId = {net_socket, erlang:unique_integer([positive])},
    Counters = counters:new(2, [write_concurrency]),
    ?H:obj_state_put(net_socket, This, #{
        handle_id => HandleId,
        transport => Transport,
        sock => undefined,
        reader => undefined,
        encoding => undefined,
        pending_writes => [],
        pending_end => false,
        pending_end_cb => undefined,
        refed => false,
        destroyed => false,
        paused => false,
        counters => Counters,
        server => undefined
    }),
    ReadableState = ?H:new_obj([
        {<<"endEmitted">>, false},
        {<<"length">>, 0},
        {<<"objectMode">>, false}
    ]),
    WritableState = ?H:new_obj([
        {<<"finished">>, false},
        {<<"errorEmitted">>, false},
        {<<"length">>, 0},
        {<<"needDrain">>, false},
        {<<"objectMode">>, false}
    ]),
    ?H:set_props(This, [
        {<<"readyState">>, <<"closed">>},
        {<<"connecting">>, false},
        {<<"destroyed">>, false},
        {<<"readable">>, true},
        {<<"writable">>, true},
        {<<"writableEnded">>, false},
        {<<"readableEnded">>, false},
        {<<"writableNeedDrain">>, false},
        {<<"writableLength">>, 0},
        {<<"_readableState">>, ReadableState},
        {<<"_writableState">>, WritableState},
        {<<"remoteAddress">>, undefined},
        {<<"remotePort">>, undefined},
        {<<"remoteFamily">>, undefined},
        {<<"localAddress">>, undefined},
        {<<"localPort">>, undefined}
    ]),
    This.

attach_socket_methods(Ctor) ->
    ?H:class_getter(Ctor, <<"bytesRead">>, fun(This, _) ->
        case ?H:obj_state_get(net_socket, This) of
            #{counters := C} -> counters:get(C, 1);
            _ -> 0
        end
    end),
    ?H:class_getter(Ctor, <<"bytesWritten">>, fun(This, _) ->
        case ?H:obj_state_get(net_socket, This) of
            #{counters := C} -> counters:get(C, 2);
            _ -> 0
        end
    end),
    ?H:method(Ctor, <<"connect">>, fun net_socket_connect/2),
    ?H:method(Ctor, <<"write">>, fun net_socket_write/2),
    ?H:method(Ctor, <<"end">>, fun net_socket_end/2),
    ?H:method(Ctor, <<"destroy">>, fun net_socket_destroy/2),
    ?H:method(Ctor, <<"cork">>, fun(This, _Args) ->
        case erlang:get({net_cork, This}) of
            undefined -> erlang:put({net_cork, This}, {1, [], []});
            {Depth, Chunks, Cbs} -> erlang:put({net_cork, This}, {Depth + 1, Chunks, Cbs})
        end,
        undefined
    end),
    ?H:method(Ctor, <<"uncork">>, fun(This, _Args) ->
        case erlang:get({net_cork, This}) of
            undefined ->
                undefined;
            {1, [], []} ->
                erlang:erase({net_cork, This}),
                undefined;
            {1, [B2, B1], []} ->
                erlang:erase({net_cork, This}),
                flush_corked_writes(This, [B1, B2], []),
                undefined;
            {1, [B1], []} ->
                erlang:erase({net_cork, This}),
                flush_corked_writes(This, B1, []),
                undefined;
            {1, RevChunks, RevCbs} ->
                erlang:erase({net_cork, This}),
                flush_corked_writes(This, lists:reverse(RevChunks), lists:reverse(RevCbs)),
                undefined;
            {Depth, Chunks, Cbs} when Depth > 1 ->
                erlang:put({net_cork, This}, {Depth - 1, Chunks, Cbs}),
                undefined
        end
    end),
    ?H:method(Ctor, <<"unshift">>, fun(This, Args) ->
        Chunk = ?H:arg(Args, 0),
        case Chunk of
            undefined -> ok;
            null -> ok;
            _ ->
                Bin = case is_binary(Chunk) of
                    true -> Chunk;
                    false -> ?H:to_bytes(Chunk)
                end,
                case byte_size(Bin) of
                    0 -> ok;
                    _ ->
                        St = ?H:obj_state_get(net_socket, This, #{}),
                        case maps:get(reader, St, undefined) of
                            Pid when is_pid(Pid) -> Pid ! {unshift_data, Bin};
                            _ -> ?H:next_tick(fun() -> ?EV:emit1(This, <<"data">>, sunbeam_node_buffer:from_binary(Bin)) end)
                        end
                end
        end,
        undefined
    end),
    ?H:method(Ctor, <<"setEncoding">>, fun(This, Args) ->
        Enc = ?H:arg(Args, 0),
        St = ?H:obj_state_get(net_socket, This),
        EncVal = case ?H:is_nullish(Enc) of true -> undefined; false -> ?H:to_bin(Enc) end,
        ?H:obj_state_put(net_socket, This, St#{encoding => EncVal}),
        This
    end),
    ?H:method(Ctor, <<"pause">>, fun(This, _Args) ->
        St = ?H:obj_state_get(net_socket, This),
        ?H:obj_state_put(net_socket, This, St#{paused => true}),
        case maps:get(reader, St, undefined) of
            Pid when is_pid(Pid) -> Pid ! pause;
            _ -> ok
        end,
        This
    end),
    ?H:method(Ctor, <<"resume">>, fun(This, _Args) ->
        St = ?H:obj_state_get(net_socket, This),
        ?H:obj_state_put(net_socket, This, St#{paused => false}),
        case maps:get(reader, St, undefined) of
            Pid when is_pid(Pid) -> Pid ! resume;
            _ -> ok
        end,
        This
    end),
    ?H:method(Ctor, <<"setNoDelay">>, fun(This, Args) ->
        NoDelay = ?H:to_bool(?H:arg(Args, 0, true)),
        St = ?H:obj_state_get(net_socket, This, #{}),
        set_sock_opt(maps:get(transport, St, gen_tcp), maps:get(sock, St, undefined), {nodelay, NoDelay}),
        This
    end),
    ?H:method(Ctor, <<"setKeepAlive">>, fun(This, Args) ->
        Enable = ?H:to_bool(?H:arg(Args, 0, false)),
        St = ?H:obj_state_get(net_socket, This, #{}),
        set_sock_opt(maps:get(transport, St, gen_tcp), maps:get(sock, St, undefined), {keepalive, Enable}),
        This
    end),
    ?H:method(Ctor, <<"setTimeout">>, fun(This, Args) ->
        Ms = ?H:to_int(?H:arg(Args, 0), 0),
        Cb = ?H:arg(Args, 1),
        case ?H:is_callable(Cb) of
            true -> ?H:call_method(This, <<"once">>, [<<"timeout">>, Cb]);
            false -> ok
        end,
        St = ?H:obj_state_get(net_socket, This, #{}),
        case maps:get(reader, St, undefined) of
            Pid when is_pid(Pid) -> Pid ! {set_timeout, Ms};
            _ -> ok
        end,
        This
    end),
    ?H:method(Ctor, <<"ref">>, fun(This, _Args) ->
        St = ?H:obj_state_get(net_socket, This, #{}),
        case {maps:get(destroyed, St, false), maps:get(refed, St, false)} of
            {false, false} ->
                ?H:event_loop_ref(maps:get(handle_id, St)),
                ?H:obj_state_put(net_socket, This, St#{refed => true});
            _ -> ok
        end,
        This
    end),
    ?H:method(Ctor, <<"unref">>, fun(This, _Args) ->
        St = ?H:obj_state_get(net_socket, This, #{}),
        case maps:get(refed, St, false) of
            true ->
                ?H:event_loop_unref(maps:get(handle_id, St)),
                ?H:obj_state_put(net_socket, This, St#{refed => false});
            false -> ok
        end,
        This
    end),
    ?H:method(Ctor, <<"address">>, fun(This, _Args) ->
        St = ?H:obj_state_get(net_socket, This, #{}),
        case get_sockname(maps:get(transport, St, gen_tcp), maps:get(sock, St, undefined)) of
            {ok, {Ip, Port}} -> make_address_obj(Ip, Port);
            _ -> ?H:new_obj([])
        end
    end),
    ?H:method(Ctor, <<"pipe">>, fun(This, Args) ->
        Dest = ?H:arg(Args, 0),
        ?EV:add_listener(This, <<"data">>, ?H:fn(fun(_, A) ->
            ?H:call_method(Dest, <<"write">>, [?H:arg(A, 0)]),
            undefined
        end, <<"pipeData">>, 1)),
        ?EV:add_listener(This, <<"end">>, ?H:fn(fun(_, _) ->
            ?H:call_method(Dest, <<"end">>, []),
            undefined
        end, <<"pipeEnd">>, 0)),
        Dest
    end),
    ok.

start_upgrade_dispatcher() ->
    spawn(fun() -> upgrade_dispatcher_loop() end).

upgrade_dispatcher_loop() ->
    receive
        {run_sync, From, Ref, Fun} ->
            sunbeam_event_loop:enter_active_proc(),
            Res = try
                {ok, Fun()}
            catch
                Class:Reason:Stack ->
                    {err, Class, Reason, Stack}
            after
                sunbeam_event_loop:leave_active_proc()
            end,
            From ! {run_sync_res, Ref, Res},
            upgrade_dispatcher_loop();
        {dispatch_end, SockObj, Transport, Sock, HadErr, Reason, ReaderPid} ->
            Res = deliver_socket_end_direct(SockObj, Transport, Sock, HadErr, Reason, true),
            ReaderPid ! {end_done, Res},
            upgrade_dispatcher_loop();
        stop ->
            ok
    end.

wrap_upgraded_socket(CSock, Transport, ReaderPid, DispPid) ->
    SockObj = wrap_accepted_socket(CSock, Transport, ReaderPid, undefined),
    St = ?H:obj_state_get(net_socket, SockObj),
    Counters = maps:get(counters, St, undefined),
    WriterPid = spawn_opt(fun() ->
        erlang:put({net_sock_fast, SockObj}, {self(), Counters}),
        upgraded_writer_loop(CSock, Transport, SockObj, ReaderPid)
    end, [{min_heap_size, 4096}]),
    ?H:obj_state_put(net_socket, SockObj, St#{
        upgraded => true,
        disp_pid => DispPid,
        writer => WriterPid
    }),
    SockObj.

-define(WS_COALESCE_BYTES, 16384).
-define(WS_COALESCE_MAX_MSGS, 256).

%% Dedicated per-socket BEAM writer actor:
%% - Owns serialized outbound framing for THIS destination socket (100% race-free!)
%% - Runs unmodified protocol Sender.send() inside its own reusable Request Arena
%% - Greedy strictly-FIFO mailbox drain coalescing up to 8KB (or 1ms tail flush),
%%   flushing immediately before any control/sync/callback/stop message in strict FIFO!
upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid) ->
    Fd = case Transport =:= gen_tcp andalso ?H:nif_loaded() of
        true ->
            case (try inet:getfd(Sock) catch _:_ -> error end) of
                {ok, F} when is_integer(F), F >= 0 -> F;
                _ -> undefined
            end;
        false ->
            undefined
    end,
    erlang:put(sunbeam_ws_writer_fd, Fd),
    upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0).

upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, PendingRev, PendingBytes) ->
    sunbeam_gc:mark_quiescent(SockObj),
    EffTimeout = case PendingBytes > 0 of
        true -> 1;
        false -> infinity
    end,
    receive
        {ws_send_fast, Data, FlagsInt} ->
            sunbeam_gc:mark_active(),
            case erlang:get(sunbeam_ws_sender) of
                {OrigInv, SenderObj} ->
                    process_ws_send_fast(OrigInv, SenderObj, Data, FlagsInt,
                                         Sock, Transport, SockObj, ReaderPid, PendingRev, PendingBytes);
                _ ->
                    upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, PendingRev, PendingBytes)
            end;
        {ws_bind_sender, OrigInv, SenderObj} ->
            erlang:put(sunbeam_ws_sender, {OrigInv, SenderObj}),
            upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, PendingRev, PendingBytes);
        {sock_send, IoData} ->
            Sz0 = PendingBytes + fast_chunks_size(IoData),
            {Rev1, _Bytes1, NextCtrl} = drain_raw_sock_fifo([IoData | PendingRev], Sz0, ?WS_COALESCE_MAX_MSGS - 1),
            flush_writer_sends(Transport, Sock, ReaderPid, Rev1),
            case NextCtrl of
                none ->
                    upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0);
                Ctrl ->
                    handle_writer_next(Ctrl, Sock, Transport, SockObj, ReaderPid)
            end;
        Other ->
            flush_writer_sends(Transport, Sock, ReaderPid, PendingRev),
            handle_writer_next({msg, Other}, Sock, Transport, SockObj, ReaderPid)
    after EffTimeout ->
        flush_writer_sends(Transport, Sock, ReaderPid, PendingRev),
        upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0)
    end.

process_ws_send_fast(OrigInv, SenderObj, Data, FlagsInt,
                     Sock, Transport, SockObj, ReaderPid, PendingRev, PendingBytes) ->
    OptsObj = get_cached_ws_opts_flags(FlagsInt),
    sunbeam_rt:begin_req_arena(),
    erlang:put(sunbeam_ws_writer_buf, PendingRev),
    erlang:put(sunbeam_ws_writer_bytes, PendingBytes),
    NextCtrl = try
        ?EV:invoke_fast3(OrigInv, SenderObj, Data, OptsObj, undefined),
        drain_writer_fifo(OrigInv, SenderObj, ?WS_COALESCE_MAX_MSGS - 1)
    catch
        _:_ -> none
    after
        ?H:clear_arena_node_state(),
        sunbeam_rt:end_req_arena(false)
    end,
    Rev1 = erlang:erase(sunbeam_ws_writer_buf),
    _Bytes1 = erlang:erase(sunbeam_ws_writer_bytes),
    flush_writer_sends(Transport, Sock, ReaderPid, Rev1),
    case NextCtrl of
        none ->
            upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0);
        Ctrl ->
            handle_writer_next(Ctrl, Sock, Transport, SockObj, ReaderPid)
    end.

handle_writer_next(none, Sock, Transport, SockObj, ReaderPid) ->
    upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0);
handle_writer_next({msg, {ws_send_fast, Data, FlagsInt}}, Sock, Transport, SockObj, ReaderPid) ->
    case erlang:get(sunbeam_ws_sender) of
        {OrigInv, SenderObj} ->
            process_ws_send_fast(OrigInv, SenderObj, Data, FlagsInt,
                                 Sock, Transport, SockObj, ReaderPid, [], 0);
        _ ->
            upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0)
    end;
handle_writer_next({msg, {ws_bind_sender, OrigInv, SenderObj}}, Sock, Transport, SockObj, ReaderPid) ->
    erlang:put(sunbeam_ws_sender, {OrigInv, SenderObj}),
    upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0);
handle_writer_next({msg, {ws_call_sync, From, Ref, OrigInv, SenderObj, Args}}, Sock, Transport, SockObj, ReaderPid) ->
    erlang:put(sunbeam_ws_writer_buf, []),
    erlang:put(sunbeam_ws_writer_bytes, 0),
    Res = try
        {ok, ?EV:invoke_fast(OrigInv, SenderObj, Args)}
    catch
        Class:Reason:Stack -> {err, Class, Reason, Stack}
    end,
    sunbeam_rt:maybe_escape_for_target(global, Res),
    Rev1 = erlang:erase(sunbeam_ws_writer_buf),
    _Bytes1 = erlang:erase(sunbeam_ws_writer_bytes),
    flush_writer_sends(Transport, Sock, ReaderPid, Rev1),
    From ! {ws_call_sync_res, Ref, Res},
    upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0);
handle_writer_next({msg, {sock_send_cb, IoData, Cb}}, Sock, Transport, SockObj, ReaderPid) ->
    SendRes = send_from_writer(Transport, Sock, ReaderPid, IoData),
    notify_write_cb(SockObj, SendRes, Cb),
    upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0);
handle_writer_next({msg, stop}, _Sock, _Transport, _SockObj, _ReaderPid) ->
    sunbeam_rt:destroy_req_arena(),
    ok;
handle_writer_next({msg, _Unknown}, Sock, Transport, SockObj, ReaderPid) ->
    upgraded_writer_loop(Sock, Transport, SockObj, ReaderPid, [], 0).

get_cached_ws_opts_flags(FlagsInt) ->
    case erlang:get({ws_opts_f, FlagsInt}) of
        undefined ->
            SharedKey = {ws_opts_shared_f, FlagsInt},
            OptsObj = case ?H:pt_get(SharedKey) of
                undefined ->
                    Bin = (FlagsInt band 8) =/= 0,
                    Mask = (FlagsInt band 4) =/= 0,
                    Comp = (FlagsInt band 2) =/= 0,
                    Fin = (FlagsInt band 1) =/= 0,
                    O = sunbeam_js:new_object_from_map(
                        #{
                            <<"binary">> => {v, Bin},
                            <<"mask">> => {v, Mask},
                            <<"compress">> => {v, Comp},
                            <<"fin">> => {v, Fin}
                        },
                        [<<"binary">>, <<"mask">>, <<"compress">>, <<"fin">>]
                    ),
                    ?H:pt_put(SharedKey, O),
                    O;
                Shared ->
                    Shared
            end,
            erlang:put({ws_opts_f, FlagsInt}, OptsObj),
            OptsObj;
        Cached ->
            Cached
    end.

%% Strictly FIFO greedy drain inside an active arena batch:
%% never skips past control/sync/stop messages!
drain_writer_fifo(_OrigInv, _SenderObj, 0) ->
    none;
drain_writer_fifo(OrigInv, SenderObj, Left) ->
    case erlang:get(sunbeam_ws_writer_bytes) >= ?WS_COALESCE_BYTES of
        true ->
            none;
        false ->
            receive
                {ws_send_fast, Data, FlagsInt} ->
                    OptsObj = case erlang:get({ws_opts_f, FlagsInt}) of
                        undefined ->
                            sunbeam_rt:end_req_arena(false),
                            O = get_cached_ws_opts_flags(FlagsInt),
                            sunbeam_rt:begin_req_arena(),
                            O;
                        Cached ->
                            Cached
                    end,
                    ?EV:invoke_fast3(OrigInv, SenderObj, Data, OptsObj, undefined),
                    drain_writer_fifo(OrigInv, SenderObj, Left - 1);
                {sock_send, IoData} ->
                    Sz = fast_chunks_size(IoData),
                    erlang:put(sunbeam_ws_writer_buf, [IoData | erlang:get(sunbeam_ws_writer_buf)]),
                    erlang:put(sunbeam_ws_writer_bytes, erlang:get(sunbeam_ws_writer_bytes) + Sz),
                    drain_writer_fifo(OrigInv, SenderObj, Left - 1);
                CtrlMsg ->
                    {msg, CtrlMsg}
            after 0 ->
                none
            end
    end.

drain_raw_sock_fifo(RevAcc, BytesAcc, 0) ->
    {RevAcc, BytesAcc, none};
drain_raw_sock_fifo(RevAcc, BytesAcc, _Left) when BytesAcc >= ?WS_COALESCE_BYTES ->
    {RevAcc, BytesAcc, none};
drain_raw_sock_fifo(RevAcc, BytesAcc, Left) ->
    receive
        {sock_send, More} ->
            drain_raw_sock_fifo([More | RevAcc], BytesAcc + fast_chunks_size(More), Left - 1);
        NextMsg ->
            %% Strict FIFO: carry any non-sock_send message (including ws_send_fast,
            %% ws_call_sync, sock_send_cb, stop) directly into the next step after
            %% flushing earlier buffered bytes — NEVER self-requeue!
            {RevAcc, BytesAcc, {msg, NextMsg}}
    after 0 ->
        {RevAcc, BytesAcc, none}
    end.

fast_chunks_size([B1, B2]) when is_binary(B1), is_binary(B2) ->
    byte_size(B1) + byte_size(B2);
fast_chunks_size(B) when is_binary(B) ->
    byte_size(B);
fast_chunks_size(Io) ->
    iolist_size(Io).

flush_writer_sends(_Transport, _Sock, _ReaderPid, []) ->
    ok;
flush_writer_sends(Transport, Sock, ReaderPid, [Single]) ->
    _ = send_from_writer(Transport, Sock, ReaderPid, Single),
    ok;
flush_writer_sends(Transport, Sock, ReaderPid, PendingRev) ->
    _ = send_from_writer(Transport, Sock, ReaderPid, lists:reverse(PendingRev)),
    ok.

send_from_writer({nif_tls, _}, _Sock, ReaderPid, IoData) ->
    %% TLS 1.3 OpenSSL SSL* is owned exclusively by ReaderPid
    ReaderPid ! {tls_send, IoData},
    ok;
send_from_writer(gen_tcp, Sock, _ReaderPid, IoData) ->
    case erlang:get(sunbeam_ws_writer_fd) of
        Fd when is_integer(Fd) ->
            case sunbeam_nif:fast_fd_writev(Fd, IoData) of
                {ok, _} -> ok;
                {partial, RemBin} -> gen_tcp:send(Sock, RemBin);
                {error, Reason} -> {error, Reason}
            end;
        _ ->
            gen_tcp:send(Sock, IoData)
    end;
send_from_writer(Transport, Sock, _ReaderPid, IoData) ->
    send_direct_raw(Transport, Sock, IoData).

%% Route any attached protocol outbound framer (e.g., ws _sender.{send,ping,pong,close})
%% through this socket's dedicated BEAM WriterPid actor so all connection ReaderPids
%% and all destination WriterPids execute in full multi-core parallel with zero races!
wrap_upgraded_send_lock({ts_obj, Ref} = SockObj) ->
    WriterPid = case ?H:obj_state_get(net_socket, SockObj) of
        #{writer := WP} when is_pid(WP) -> WP;
        _ -> undefined
    end,
    case {WriterPid, sunbeam_js:get_heap_raw(Ref)} of
        {WPid, #{props := Props}} when is_pid(WPid) ->
            Bound = maps:fold(fun(_K, Entry, Acc) ->
                Val = case Entry of
                    {v, V} -> V;
                    #{value := V} -> V;
                    _ -> undefined
                end,
                maybe_bind_attached_sender(Val, WPid) orelse Acc
            end, false, Props),
            case Bound of
                true ->
                    St = ?H:obj_state_get(net_socket, SockObj, #{}),
                    ?H:obj_state_put(net_socket, SockObj, St#{has_msg_arena => true});
                false ->
                    ok
            end,
            ok;
        _ ->
            ok
    end;
wrap_upgraded_send_lock(_) ->
    ok.

maybe_bind_attached_sender({ts_obj, _} = ConnObj, WriterPid) ->
    case ?H:get(ConnObj, <<"_sender">>) of
        {ts_obj, _} = SenderObj ->
            case ?H:is_callable(?H:get(SenderObj, <<"send">>)) of
                true ->
                    bind_sender_send_actor(SenderObj, WriterPid),
                    lists:foreach(fun(MName) ->
                        bind_sender_sync_actor(SenderObj, MName, WriterPid)
                    end, [<<"ping">>, <<"pong">>, <<"close">>]),
                    bind_conn_message_arena(ConnObj),
                    true;
                false ->
                    false
            end;
        _ ->
            false
    end;
maybe_bind_attached_sender(_, _) ->
    false.

bind_conn_message_arena(ConnObj) ->
    EmitFn = ?H:fn(fun(This, Args) ->
        case Args of
            [] -> false;
            [<<"message">> | Rest] ->
                StartArena = erlang:get(sunbeam_arena_active) =:= undefined,
                case StartArena of true -> sunbeam_rt:begin_req_arena(); false -> ok end,
                try
                    ?EV:emit(This, <<"message">>, Rest)
                after
                    case StartArena of
                        true ->
                            ?H:clear_arena_node_state(),
                            sunbeam_rt:end_req_arena(false);
                        false -> ok
                    end
                end;
            [Ev | Rest] ->
                ?EV:emit(This, Ev, Rest)
        end
    end, <<"emit">>, 1),
    ?H:set(ConnObj, <<"emit">>, EmitFn),
    ok.

bind_sender_send_actor(SenderObj, WriterPid) ->
    Orig = ?H:get(SenderObj, <<"send">>),
    case ?H:is_callable(Orig) of
        false -> ok;
        true ->
            OrigInv = ?EV:resolve_invoker(Orig),
            WriterPid ! {ws_bind_sender, OrigInv, SenderObj},
            Wrapped = sunbeam_rt:make_fn_direct(fun(This, Data, Opts, Cb) ->
                case self() =:= WriterPid of
                    true ->
                        ?EV:invoke_fast3(OrigInv, This, Data, Opts, Cb);
                    false ->
                        case This =:= SenderObj andalso Cb =:= undefined andalso is_binary(Data) of
                            true ->
                                case Opts of
                                    {ts_obj, OptsRef} ->
                                        case extract_fast_send_flags(OptsRef) of
                                            FlagsInt when is_integer(FlagsInt) ->
                                                WriterPid ! {ws_send_fast, Data, FlagsInt},
                                                undefined;
                                            slow ->
                                                call_writer_sync(WriterPid, OrigInv, This, [Data, Opts, Cb])
                                        end;
                                    _ ->
                                        call_writer_sync(WriterPid, OrigInv, This, [Data, Opts, Cb])
                                end;
                            false ->
                                call_writer_sync(WriterPid, OrigInv, This, [Data, Opts, Cb])
                        end
                end
            end, direct_this3, <<"send">>, 3, method),
            ?H:set(SenderObj, <<"send">>, Wrapped),
            ok
    end.

bind_sender_sync_actor(SenderObj, MName, WriterPid) ->
    Orig = ?H:get(SenderObj, MName),
    case ?H:is_callable(Orig) of
        false -> ok;
        true ->
            OrigInv = ?EV:resolve_invoker(Orig),
            Wrapped = ?H:fn(fun(This, Args) ->
                case self() =:= WriterPid of
                    true ->
                        ?EV:invoke_fast(OrigInv, This, Args);
                    false ->
                        call_writer_sync(WriterPid, OrigInv, This, Args)
                end
            end, MName, 3),
            ?H:set(SenderObj, MName, Wrapped),
            ok
    end.

extract_fast_send_flags({lref, Tab, Id} = OptsRef) ->
    Entry = case erlang:get(sunbeam_arena_pdict) of
        Tab -> erlang:get(-Id);
        _ -> sunbeam_js:get_heap_raw(OptsRef)
    end,
    extract_fast_send_flags_entry(Entry);
extract_fast_send_flags(OptsRef) ->
    extract_fast_send_flags_entry(sunbeam_js:get_heap_raw(OptsRef)).

extract_fast_send_flags_entry(#{props := #{
        <<"binary">> := {v, Bin},
        <<"mask">> := {v, Mask},
        <<"compress">> := {v, Comp},
        <<"fin">> := {v, Fin}
    } = Props}) when map_size(Props) =:= 4,
                     is_boolean(Bin), is_boolean(Mask), is_boolean(Comp), is_boolean(Fin) ->
    B3 = if Bin -> 8; true -> 0 end,
    B2 = if Mask -> 4; true -> 0 end,
    B1 = if Comp -> 2; true -> 0 end,
    B0 = if Fin -> 1; true -> 0 end,
    B3 bor B2 bor B1 bor B0;
extract_fast_send_flags_entry(_) ->
    slow.

call_writer_sync(WriterPid, OrigInv, This, Args) ->
    %% Escape any arena-local refs in Args/This before crossing into WriterPid!
    sunbeam_rt:maybe_escape_for_target(global, Args),
    sunbeam_rt:maybe_escape_for_target(global, This),
    Ref = make_ref(),
    MonRef = monitor(process, WriterPid),
    WriterPid ! {ws_call_sync, self(), Ref, OrigInv, This, Args},
    receive
        {ws_call_sync_res, Ref, {ok, Val}} ->
            demonitor(MonRef, [flush]),
            Val;
        {ws_call_sync_res, Ref, {err, Class, Reason, Stack}} ->
            demonitor(MonRef, [flush]),
            erlang:raise(Class, Reason, Stack);
        {'DOWN', MonRef, process, WriterPid, _} ->
            undefined
    end.

run_upgraded_socket_loop(CSock, Transport, SockObj, DispPid) ->
    St = ?H:obj_state_get(net_socket, SockObj, #{}),
    WriterPid = maps:get(writer, St, undefined),
    UseRecvArena = not maps:get(has_msg_arena, St, false),
    case maps:get(destroyed, St, false) of
        true ->
            case is_pid(WriterPid) of true -> WriterPid ! stop; false -> ok end,
            ok;
        false ->
            Paused = maps:get(paused, St, false),
            case Paused of
                false -> set_sock_active_n(Transport, CSock);
                true -> ok
            end,
            upgraded_reader_loop(CSock, Transport, SockObj, DispPid, WriterPid, Paused, infinity, UseRecvArena)
    end.

stop_writer_pid(WPid) when is_pid(WPid), WPid =/= self() ->
    %% Synchronously await WriterPid exit before closing Sock so its cached raw
    %% Fd can never be closed/reused while fast_fd_writev is in flight!
    MRef = monitor(process, WPid),
    WPid ! stop,
    receive
        {'DOWN', MRef, process, WPid, _} -> ok
    after 2000 ->
        demonitor(MRef, [flush]),
        ok
    end;
stop_writer_pid(WPid) when is_pid(WPid) ->
    WPid ! stop,
    ok;
stop_writer_pid(_) ->
    ok.

deliver_upgraded_data(SockObj, Transport, Sock, Data, false) ->
    deliver_socket_data_direct(SockObj, Transport, Sock, Data, true);
deliver_upgraded_data(SockObj, Transport, Sock, Data, true) ->
    sunbeam_rt:begin_req_arena(),
    try
        deliver_socket_data_direct(SockObj, Transport, Sock, Data, true)
    after
        ?H:clear_arena_node_state(),
        sunbeam_rt:end_req_arena(false)
    end.

upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, Timeout, UseRecvArena) ->
    sunbeam_gc:mark_quiescent(SockObj),
    receive
        {tls_send, IoData} ->
            _ = send_direct_raw(Transport, Sock, IoData),
            upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, Timeout, UseRecvArena);
        {unshift_data, Bin} ->
            sunbeam_gc:mark_active(),
            case deliver_upgraded_data(SockObj, Transport, Sock, Bin, UseRecvArena) of
                ok -> upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, Timeout, UseRecvArena);
                crashed -> stop_writer_pid(WriterPid), sunbeam_rt:destroy_req_arena(), ok
            end;
        {tcp, Sock, Data} ->
            sunbeam_gc:mark_active(),
            case Transport of
                {nif_tls, SslRes} ->
                    case sunbeam_nif:tls_feed_and_read(SslRes, Data) of
                        {ok, Plain, CipherOut, _Done} ->
                            case CipherOut of <<>> -> ok; _ -> _ = gen_tcp:send(Sock, CipherOut) end,
                            case Plain of
                                <<>> -> upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, Timeout, UseRecvArena);
                                _ ->
                                    case deliver_upgraded_data(SockObj, Transport, Sock, Plain, UseRecvArena) of
                                        ok -> upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, Timeout, UseRecvArena);
                                        crashed -> stop_writer_pid(WriterPid), sunbeam_rt:destroy_req_arena(), ok
                                    end
                            end;
                        {closed, Plain, CipherOut} ->
                            case CipherOut of <<>> -> ok; _ -> _ = gen_tcp:send(Sock, CipherOut) end,
                            case Plain of
                                <<>> -> ok;
                                _ -> _ = deliver_upgraded_data(SockObj, Transport, Sock, Plain, UseRecvArena)
                            end,
                            stop_writer_pid(WriterPid),
                            sunbeam_rt:destroy_req_arena(),
                            DispPid ! {dispatch_end, SockObj, Transport, Sock, false, undefined, self()},
                            receive {end_done, _} -> ok after 10000 -> ok end;
                        {error, Reason} ->
                            stop_writer_pid(WriterPid),
                            sunbeam_rt:destroy_req_arena(),
                            DispPid ! {dispatch_end, SockObj, Transport, Sock, true, Reason, self()},
                            receive {end_done, _} -> ok after 10000 -> ok end
                    end;
                _ ->
                    case deliver_upgraded_data(SockObj, Transport, Sock, Data, UseRecvArena) of
                        ok -> upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, Timeout, UseRecvArena);
                        crashed -> stop_writer_pid(WriterPid), sunbeam_rt:destroy_req_arena(), ok
                    end
            end;
        {tcp_passive, Sock} ->
            case Paused of
                false -> set_sock_active_n(Transport, Sock);
                true -> ok
            end,
            upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, Timeout, UseRecvArena);
        {ssl, Sock, Data} ->
            case deliver_upgraded_data(SockObj, Transport, Sock, Data, UseRecvArena) of
                ok ->
                    case Paused of false -> set_sock_active_once(Transport, Sock); true -> ok end,
                    upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, Timeout, UseRecvArena);
                crashed ->
                    stop_writer_pid(WriterPid),
                    sunbeam_rt:destroy_req_arena(),
                    ok
            end;
        {tcp_closed, Sock} ->
            stop_writer_pid(WriterPid),
            sunbeam_rt:destroy_req_arena(),
            DispPid ! {dispatch_end, SockObj, Transport, Sock, false, undefined, self()},
            receive {end_done, _} -> ok after 10000 -> ok end;
        {ssl_closed, Sock} ->
            stop_writer_pid(WriterPid),
            sunbeam_rt:destroy_req_arena(),
            DispPid ! {dispatch_end, SockObj, Transport, Sock, false, undefined, self()},
            receive {end_done, _} -> ok after 10000 -> ok end;
        {tcp_error, Sock, Reason} ->
            stop_writer_pid(WriterPid),
            sunbeam_rt:destroy_req_arena(),
            DispPid ! {dispatch_end, SockObj, Transport, Sock, true, Reason, self()},
            receive {end_done, _} -> ok after 10000 -> ok end;
        {ssl_error, Sock, Reason} ->
            stop_writer_pid(WriterPid),
            sunbeam_rt:destroy_req_arena(),
            DispPid ! {dispatch_end, SockObj, Transport, Sock, true, Reason, self()},
            receive {end_done, _} -> ok after 10000 -> ok end;
        pause ->
            upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, true, Timeout, UseRecvArena);
        resume ->
            set_sock_active_n(Transport, Sock),
            upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, false, Timeout, UseRecvArena);
        {set_timeout, Ms} ->
            NewT = case Ms > 0 of true -> Ms; false -> infinity end,
            upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, NewT, UseRecvArena);
        stop ->
            stop_writer_pid(WriterPid),
            sunbeam_rt:destroy_req_arena(),
            ok
    after Timeout ->
        ?H:post_callback(fun() -> ?EV:emit(SockObj, <<"timeout">>, []) end),
        upgraded_reader_loop(Sock, Transport, SockObj, DispPid, WriterPid, Paused, Timeout, UseRecvArena)
    end.

send_direct_raw(gen_tcp, Sock, IoData) ->
    gen_tcp:send(Sock, IoData);
send_direct_raw(ssl, Sock, IoData) ->
    ssl:send(Sock, IoData);
send_direct_raw({nif_tls, SslRes}, Sock, IoData) ->
    case sunbeam_nif:tls_write(SslRes, IoData) of
        {ok, <<>>} -> ok;
        {ok, CipherOut} -> gen_tcp:send(Sock, CipherOut);
        {error, Reason} -> {error, Reason}
    end.

notify_write_cb(_This, ok, undefined) -> ok;
notify_write_cb(This, ok, Cb) ->
    case ?H:is_callable(Cb) of
        true -> ?H:next_tick(fun() -> ?H:call(Cb, This, []) end);
        false -> ok
    end;
notify_write_cb(This, {error, Reason}, Cb) ->
    Err = ?H:make_sys_error(?H:posix_code(Reason), <<"write">>, undefined, ?H:posix_message(Reason)),
    ?H:post_callback(fun() ->
        case ?H:is_callable(Cb) of
            true -> ?H:call(Cb, This, [Err]);
            false -> ok
        end,
        ?EV:emit(This, <<"error">>, [Err])
    end).

wrap_accepted_socket(CSock, Transport, ReaderPid, ServerObj) ->
    Ctor = case Transport of
        ssl -> tls_socket_ctor();
        {nif_tls, _} -> tls_socket_ctor();
        _ -> net_socket_ctor()
    end,
    SockObj = ?H:construct(Ctor, []),
    St = ?H:obj_state_get(net_socket, SockObj),
    HandleId = maps:get(handle_id, St),
    ?H:event_loop_ref(HandleId),
    AllowHalf = case ServerObj of
        undefined -> false;
        _ -> maps:get(allow_half_open, ?H:obj_state_get(net_server, ServerObj, #{}), false)
    end,
    ?H:obj_state_put(net_socket, SockObj, St#{
        transport => Transport,
        sock => CSock,
        reader => ReaderPid,
        refed => true,
        allow_half_open => AllowHalf,
        peer_closed => false,
        server => ServerObj
    }),
    update_socket_addresses(SockObj, Transport, CSock),
    ?H:set_props(SockObj, [
        {<<"readyState">>, <<"open">>},
        {<<"connecting">>, false},
        {<<"readable">>, true},
        {<<"writable">>, true}
    ]),
    case ServerObj of
        undefined -> ok;
        _ ->
            SrvSt = ?H:obj_state_get(net_server, ServerObj, #{}),
            case maps:get(conn_counter, SrvSt, undefined) of
                undefined ->
                    ?H:obj_state_put(net_server, ServerObj, SrvSt#{
                        connections => maps:get(connections, SrvSt, 0) + 1
                    });
                Counter ->
                    atomics:add(Counter, 1, 1)
            end
    end,
    SockObj.

net_socket_connect(This, Args) ->
    sunbeam_rt:escape_req_arena(),
    {Port, Host, Cb} = parse_connect_args(Args),
    case ?H:is_callable(Cb) of
        true -> ?H:call_method(This, <<"once">>, [<<"connect">>, Cb]);
        false -> ok
    end,
    St = ?H:obj_state_get(net_socket, This),
    HandleId = maps:get(handle_id, St),
    ?H:event_loop_ref(HandleId),
    ?H:obj_state_put(net_socket, This, St#{refed => true}),
    ?H:set(This, <<"readyState">>, <<"opening">>),
    ?H:set(This, <<"connecting">>, true),
    HostStr = ?H:to_str(Host),
    spawn(fun() ->
        case gen_tcp:connect(HostStr, Port, [binary, {packet, raw}, {active, false}, {nodelay, true}, {exit_on_close, false}], 10000) of
            {ok, Sock} ->
                ReaderPid = self(),
                ?H:post_callback(fun() ->
                    CurSt = ?H:obj_state_get(net_socket, This),
                    case maps:get(destroyed, CurSt, false) of
                        true ->
                            try gen_tcp:close(Sock) catch _:_ -> ok end,
                            ReaderPid ! stop;
                        false ->
                            ?H:obj_state_put(net_socket, This, CurSt#{
                                sock => Sock,
                                reader => ReaderPid
                            }),
                            update_socket_addresses(This, gen_tcp, Sock),
                            ?H:set(This, <<"readyState">>, <<"open">>),
                            ?H:set(This, <<"connecting">>, false),
                            flush_pending_writes(This),
                            ?EV:emit(This, <<"connect">>, []),
                            ?EV:emit(This, <<"ready">>, []),
                            ReaderPid ! {start_reading, This}
                    end
                end),
                tcp_reader_wait_start(Sock, gen_tcp, false);
            {error, Reason} ->
                Err = ?H:make_sys_error(?H:posix_code(Reason), <<"connect">>, undefined, ?H:posix_message(Reason)),
                ?H:post_callback(fun() ->
                    CurSt = ?H:obj_state_get(net_socket, This),
                    maybe_unref_socket(This, CurSt),
                    ?H:set(This, <<"readyState">>, <<"closed">>),
                    ?H:set(This, <<"connecting">>, false),
                    ?EV:emit(This, <<"error">>, [Err]),
                    ?EV:emit(This, <<"close">>, [true])
                end)
        end
    end),
    This.

net_socket_write(This, Args) ->
    {Data, Enc, Cb} = case Args of
        [D] -> {D, <<"utf8">>, undefined};
        [D, A1] ->
            case ?H:is_callable(A1) of
                true -> {D, <<"utf8">>, A1};
                false ->
                    E = case ?H:is_nullish(A1) of true -> <<"utf8">>; false -> ?H:to_bin(A1) end,
                    {D, E, undefined}
            end;
        [D, A1, A2 | _] ->
            case ?H:is_callable(A1) of
                true -> {D, <<"utf8">>, A1};
                false ->
                    E = case ?H:is_nullish(A1) of true -> <<"utf8">>; false -> ?H:to_bin(A1) end,
                    {D, E, A2}
            end;
        [] -> {<<>>, <<"utf8">>, undefined}
    end,
    Bin = case Data of
        B when is_binary(B), (Enc =:= <<"utf8">> orelse Enc =:= <<"utf-8">>) -> B;
        {ts_buf, _} -> sunbeam_node_buffer:get_bytes(Data);
        B when is_binary(B) -> ?H:encode_bytes(B, Enc);
        _ -> ?H:to_bytes(Data, Enc)
    end,
    case erlang:get({net_cork, This}) of
        {Depth, Chunks, Cbs} ->
            NewCbs = case ?H:is_callable(Cb) of true -> [Cb | Cbs]; false -> Cbs end,
            erlang:put({net_cork, This}, {Depth, [Bin | Chunks], NewCbs}),
            true;
        undefined ->
            case erlang:get({net_sock_fast, This}) of
                {WPid, Counters} ->
                    Sz = byte_size(Bin),
                    case Counters of
                        undefined -> ok;
                        C -> counters:add(C, 2, Sz)
                    end,
                    case {WPid =:= self(), ?H:is_callable(Cb)} of
                        {true, false} ->
                            case erlang:get(sunbeam_ws_writer_buf) of
                                undefined -> WPid ! {sock_send, Bin};
                                RevBuf ->
                                    erlang:put(sunbeam_ws_writer_buf, [Bin | RevBuf]),
                                    erlang:put(sunbeam_ws_writer_bytes, erlang:get(sunbeam_ws_writer_bytes) + Sz)
                            end;
                        {_, false} ->
                            WPid ! {sock_send, Bin};
                        {_, true} ->
                            sunbeam_rt:maybe_escape_for_target(global, Cb),
                            WPid ! {sock_send_cb, Bin, Cb}
                    end,
                    true;
                undefined ->
                    St = ?H:obj_state_get(net_socket, This),
                    case maps:get(destroyed, St, false) of
                        true ->
                            false;
                        false ->
                            case maps:get(sock, St, undefined) of
                                undefined ->
                                    %% Still connecting: buffer writes
                                    PW = maps:get(pending_writes, St, []),
                                    ?H:obj_state_put(net_socket, This, St#{pending_writes => PW ++ [{Bin, Cb}]}),
                                    true;
                                Sock ->
                                    do_sock_send(This, St, maps:get(transport, St, gen_tcp), Sock, Bin, Cb)
                            end
                    end
            end
    end.

flush_corked_writes(This, Chunks, Cbs) ->
    case erlang:get({net_sock_fast, This}) of
        {WPid, Counters} ->
            Sz = fast_chunks_size(Chunks),
            case Counters of
                undefined -> ok;
                C -> counters:add(C, 2, Sz)
            end,
            dispatch_upgraded_send(WPid, Chunks, Sz, Cbs);
        undefined ->
            St = ?H:obj_state_get(net_socket, This),
            case maps:get(destroyed, St, false) of
                true ->
                    false;
                false ->
                    case maps:get(sock, St, undefined) of
                        undefined ->
                            Bin = iolist_to_binary(Chunks),
                            PW = maps:get(pending_writes, St, []),
                            Entries = case Cbs of
                                [] -> [{Bin, undefined}];
                                [OneCb] -> [{Bin, OneCb}];
                                Many ->
                                    [{Bin, ?H:fn(fun(Self, A) ->
                                        lists:foreach(fun(F) -> ?H:call(F, Self, A) end, Many),
                                        undefined
                                    end, <<"corkCbs">>)}]
                            end,
                            ?H:obj_state_put(net_socket, This, St#{pending_writes => PW ++ Entries}),
                            true;
                        Sock ->
                            Transport = maps:get(transport, St, gen_tcp),
                            case {maps:get(upgraded, St, false), maps:get(writer, St, maps:get(reader, St, undefined))} of
                                {true, WPid} when is_pid(WPid) ->
                                    Counters = maps:get(counters, St, undefined),
                                    erlang:put({net_sock_fast, This}, {WPid, Counters}),
                                    Sz = iolist_size(Chunks),
                                    case Counters of
                                        undefined -> ok;
                                        C -> counters:add(C, 2, Sz)
                                    end,
                                    dispatch_upgraded_send(WPid, Chunks, Sz, Cbs);
                                _ ->
                                    SendRes = send_over_transport(Transport, Sock, St, Chunks),
                                    case SendRes of
                                        ok ->
                                            case maps:get(counters, St, undefined) of
                                                undefined -> ok;
                                                C -> counters:add(C, 2, iolist_size(Chunks))
                                            end,
                                            case Cbs of
                                                [] -> ok;
                                                _ -> ?H:next_tick(fun() -> lists:foreach(fun(F) -> ?H:call(F, This, []) end, Cbs) end)
                                            end,
                                            true;
                                        {error, Reason} ->
                                            Err = ?H:make_sys_error(?H:posix_code(Reason), <<"write">>, undefined, ?H:posix_message(Reason)),
                                            ?H:post_callback(fun() ->
                                                lists:foreach(fun(F) -> ?H:call(F, This, [Err]) end, Cbs),
                                                ?EV:emit(This, <<"error">>, [Err])
                                            end),
                                            false
                                    end
                            end
                    end
            end
    end.

dispatch_upgraded_send(WPid, Chunks, Sz, []) when WPid =:= self() ->
    case erlang:get(sunbeam_ws_writer_buf) of
        undefined ->
            WPid ! {sock_send, Chunks};
        RevBuf ->
            erlang:put(sunbeam_ws_writer_buf, [Chunks | RevBuf]),
            erlang:put(sunbeam_ws_writer_bytes, erlang:get(sunbeam_ws_writer_bytes) + Sz)
    end,
    true;
dispatch_upgraded_send(WPid, Chunks, _Sz, []) ->
    WPid ! {sock_send, Chunks},
    true;
dispatch_upgraded_send(WPid, Chunks, _Sz, [OneCb]) ->
    sunbeam_rt:maybe_escape_for_target(global, OneCb),
    WPid ! {sock_send_cb, Chunks, OneCb},
    true;
dispatch_upgraded_send(WPid, Chunks, _Sz, Many) ->
    sunbeam_rt:maybe_escape_for_target(global, Many),
    CombinedCb = ?H:fn(fun(Self, A) ->
        lists:foreach(fun(F) -> ?H:call(F, Self, A) end, Many),
        undefined
    end, <<"corkCbs">>),
    sunbeam_rt:maybe_escape_for_target(global, CombinedCb),
    WPid ! {sock_send_cb, Chunks, CombinedCb},
    true.

net_socket_end(This, Args) ->
    erlang:erase({net_sock_fast, This}),
    {DataOpt, Enc, Cb} = parse_end_args(Args),
    case DataOpt of
        undefined -> ok;
        Data -> _ = net_socket_write(This, [Data, Enc])
    end,
    ?H:set(This, <<"writableEnded">>, true),
    St = ?H:obj_state_get(net_socket, This),
    case maps:get(sock, St, undefined) of
        undefined ->
            ?H:obj_state_put(net_socket, This, St#{pending_end => true, pending_end_cb => Cb});
        Sock ->
            Transport = maps:get(transport, St, gen_tcp),
            try Transport:shutdown(Sock, write) catch _:_ -> ok end,
            PeerClosed = maps:get(peer_closed, St, false),
            case PeerClosed of
                true ->
                    try Transport:close(Sock) catch _:_ -> ok end,
                    case maps:get(reader, St, undefined) of
                        RPid when is_pid(RPid) -> RPid ! stop;
                        _ -> ok
                    end,
                    maybe_unref_socket(This, St#{destroyed => true, sock => undefined}),
                    ?H:set(This, <<"readyState">>, <<"closed">>),
                    ?H:set(This, <<"destroyed">>, true),
                    ?H:post_callback(fun() ->
                        ?EV:emit(This, <<"finish">>, []),
                        case ?H:is_callable(Cb) of
                            true -> ?H:call(Cb, This, []);
                            false -> ok
                        end,
                        ?EV:emit(This, <<"close">>, [false])
                    end);
                false ->
                    ?H:post_callback(fun() ->
                        ?EV:emit(This, <<"finish">>, []),
                        case ?H:is_callable(Cb) of
                            true -> ?H:call(Cb, This, []);
                            false -> ok
                        end
                    end)
            end
    end,
    This.

net_socket_destroy(This, Args) ->
    erlang:erase({net_sock_fast, This}),
    Err = ?H:arg(Args, 0),
    St = ?H:obj_state_get(net_socket, This, #{}),
    case maps:get(destroyed, St, false) of
        true ->
            This;
        false ->
            Transport = maps:get(transport, St, gen_tcp),
            case maps:get(sock, St, undefined) of
                undefined -> ok;
                Sock -> close_over_transport(Transport, Sock)
            end,
            case maps:get(reader, St, undefined) of
                Pid when is_pid(Pid) -> Pid ! stop;
                _ -> ok
            end,
            stop_writer_pid(maps:get(writer, St, undefined)),
            maybe_unref_socket(This, St#{destroyed => true, sock => undefined}),
            ?H:set(This, <<"destroyed">>, true),
            ?H:set(This, <<"readyState">>, <<"closed">>),
            ?H:set(This, <<"connecting">>, false),
            HasErr = not ?H:is_nullish(Err),
            ?H:post_callback(fun() ->
                case HasErr of
                    true -> ?EV:emit(This, <<"error">>, [Err]);
                    false -> ok
                end,
                ?EV:emit(This, <<"close">>, [HasErr])
            end),
            This
    end.

flush_pending_writes(This) ->
    St = ?H:obj_state_get(net_socket, This),
    Transport = maps:get(transport, St, gen_tcp),
    Sock = maps:get(sock, St),
    PW = maps:get(pending_writes, St, []),
    PEnd = maps:get(pending_end, St, false),
    PEndCb = maps:get(pending_end_cb, St, undefined),
    ?H:obj_state_put(net_socket, This, St#{pending_writes => [], pending_end => false, pending_end_cb => undefined}),
    lists:foreach(fun({Bin, Cb}) ->
        do_sock_send(This, St, Transport, Sock, Bin, Cb)
    end, PW),
    case PEnd of
        true ->
            try Transport:shutdown(Sock, write) catch _:_ -> ok end,
            ?EV:emit(This, <<"finish">>, []),
            case ?H:is_callable(PEndCb) of
                true -> ?H:call(PEndCb, This, []);
                false -> ok
            end;
        false ->
            ok
    end.

send_over_transport(gen_tcp, Sock, _St, IoData) ->
    gen_tcp:send(Sock, IoData);
send_over_transport(ssl, Sock, _St, IoData) ->
    ssl:send(Sock, IoData);
send_over_transport({nif_tls, SslRes}, Sock, St, IoData) ->
    case maps:get(reader, St, undefined) of
        Pid when is_pid(Pid), Pid =/= self() ->
            Pid ! {tls_send, IoData},
            ok;
        _ ->
            case sunbeam_nif:tls_write(SslRes, IoData) of
                {ok, <<>>} -> ok;
                {ok, CipherOut} -> gen_tcp:send(Sock, CipherOut);
                {error, Reason} -> {error, Reason}
            end
    end.

close_over_transport(gen_tcp, Sock) ->
    try gen_tcp:close(Sock) catch _:_ -> ok end;
close_over_transport(ssl, Sock) ->
    try ssl:close(Sock) catch _:_ -> ok end;
close_over_transport({nif_tls, SslRes}, Sock) ->
    try
        case sunbeam_nif:tls_shutdown(SslRes) of
            {ok, <<>>} -> ok;
            {ok, CipherOut} -> _ = gen_tcp:send(Sock, CipherOut);
            _ -> ok
        end
    catch _:_ -> ok
    end,
    try gen_tcp:close(Sock) catch _:_ -> ok end.

do_sock_send(This, St, Transport, Sock, Bin, Cb) ->
    case {maps:get(upgraded, St, false), maps:get(writer, St, maps:get(reader, St, undefined))} of
        {true, WPid} when is_pid(WPid) ->
            Counters = maps:get(counters, St, undefined),
            erlang:put({net_sock_fast, This}, {WPid, Counters}),
            case Counters of
                undefined -> ok;
                C -> counters:add(C, 2, byte_size(Bin))
            end,
            case ?H:is_callable(Cb) of
                false ->
                    case WPid =:= self() of
                        true ->
                            case erlang:get(sunbeam_ws_writer_buf) of
                                undefined -> WPid ! {sock_send, Bin};
                                RevBuf ->
                                    erlang:put(sunbeam_ws_writer_buf, [Bin | RevBuf]),
                                    erlang:put(sunbeam_ws_writer_bytes, erlang:get(sunbeam_ws_writer_bytes) + byte_size(Bin))
                            end;
                        false ->
                            WPid ! {sock_send, Bin}
                    end;
                true ->
                    sunbeam_rt:maybe_escape_for_target(global, Cb),
                    WPid ! {sock_send_cb, Bin, Cb}
            end,
            true;
        _ ->
            case send_over_transport(Transport, Sock, St, Bin) of
                ok ->
                    case maps:get(counters, St, undefined) of
                        undefined -> ok;
                        C -> counters:add(C, 2, byte_size(Bin))
                    end,
                    case ?H:is_callable(Cb) of
                        true -> ?H:next_tick(fun() -> ?H:call(Cb, This, []) end);
                        false -> ok
                    end,
                    true;
                {error, Reason} ->
                    Err = ?H:make_sys_error(?H:posix_code(Reason), <<"write">>, undefined, ?H:posix_message(Reason)),
                    ?H:post_callback(fun() ->
                        case ?H:is_callable(Cb) of
                            true -> ?H:call(Cb, This, [Err]);
                            false -> ok
                        end,
                        ?EV:emit(This, <<"error">>, [Err])
                    end),
                    false
            end
    end.

tcp_reader_wait_start(Sock, Transport, IsServerConn) ->
    receive
        {start_reading, SockObj} ->
            set_sock_active_n(Transport, Sock),
            tcp_reader_loop(Sock, Transport, SockObj, false, infinity, IsServerConn);
        stop ->
            ok
    end.

tcp_reader_loop(Sock, {nif_tls, SslRes} = Transport, SockObj, Paused, Timeout, IsServerConn) ->
    receive
        {unshift_data, Bin} ->
            case deliver_socket_data_direct(SockObj, Transport, Sock, Bin, IsServerConn) of
                ok -> tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn);
                crashed -> ok
            end;
        {tls_send, IoData} ->
            case sunbeam_nif:tls_write(SslRes, IoData) of
                {ok, <<>>} -> ok;
                {ok, CipherOut} -> _ = gen_tcp:send(Sock, CipherOut);
                _ -> ok
            end,
            tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn);
        {tcp, Sock, CipherIn} ->
            case sunbeam_nif:tls_feed_and_read(SslRes, CipherIn) of
                {ok, Plain, CipherOut, _Done} ->
                    case CipherOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, CipherOut)
                    end,
                    NextOk = case Plain of
                        <<>> -> ok;
                        _ -> deliver_socket_data_direct(SockObj, Transport, Sock, Plain, IsServerConn)
                    end,
                    case NextOk of
                        ok -> tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn);
                        crashed -> ok
                    end;
                {closed, Plain, CipherOut} ->
                    case CipherOut of
                        <<>> -> ok;
                        _ -> _ = gen_tcp:send(Sock, CipherOut)
                    end,
                    case Plain of
                        <<>> -> ok;
                        _ -> _ = deliver_socket_data_direct(SockObj, Transport, Sock, Plain, IsServerConn)
                    end,
                    _ = deliver_socket_end_direct(SockObj, Transport, Sock, false, undefined, IsServerConn),
                    ok;
                {error, Reason} ->
                    _ = deliver_socket_end_direct(SockObj, Transport, Sock, true, Reason, IsServerConn),
                    ok
            end;
        {tcp_passive, Sock} ->
            case Paused of
                false -> set_sock_active_n(Transport, Sock);
                true -> ok
            end,
            tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn);
        {tcp_closed, Sock} ->
            case deliver_socket_end_direct(SockObj, Transport, Sock, false, undefined, IsServerConn) of
                half_open -> wait_half_open_stop(SockObj);
                closed -> ok
            end;
        {tcp_error, Sock, Reason} ->
            _ = deliver_socket_end_direct(SockObj, Transport, Sock, true, Reason, IsServerConn),
            ok;
        pause ->
            tcp_reader_loop(Sock, Transport, SockObj, true, Timeout, IsServerConn);
        resume ->
            set_sock_active_n(Transport, Sock),
            tcp_reader_loop(Sock, Transport, SockObj, false, Timeout, IsServerConn);
        {set_timeout, Ms} ->
            NewT = case Ms > 0 of true -> Ms; false -> infinity end,
            tcp_reader_loop(Sock, Transport, SockObj, Paused, NewT, IsServerConn);
        stop ->
            ok
    after Timeout ->
        ?H:post_callback(fun() ->
            ?EV:emit(SockObj, <<"timeout">>, [])
        end),
        tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn)
    end;
tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn) ->
    receive
        {unshift_data, Bin} ->
            case deliver_socket_data_direct(SockObj, Transport, Sock, Bin, IsServerConn) of
                ok -> tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn);
                crashed -> ok
            end;
        {tcp, Sock, Data} ->
            case deliver_socket_data_direct(SockObj, Transport, Sock, Data, IsServerConn) of
                ok ->
                    tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn);
                crashed ->
                    ok
            end;
        {tcp_passive, Sock} ->
            case Paused of
                false -> set_sock_active_n(Transport, Sock);
                true -> ok
            end,
            tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn);
        {ssl, Sock, Data} ->
            case deliver_socket_data_direct(SockObj, Transport, Sock, Data, IsServerConn) of
                ok ->
                    case Paused of
                        false -> set_sock_active_once(Transport, Sock);
                        true -> ok
                    end,
                    tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn);
                crashed ->
                    ok
            end;
        {tcp_closed, Sock} ->
            case deliver_socket_end_direct(SockObj, Transport, Sock, false, undefined, IsServerConn) of
                half_open -> wait_half_open_stop(SockObj);
                closed -> ok
            end;
        {ssl_closed, Sock} ->
            case deliver_socket_end_direct(SockObj, Transport, Sock, false, undefined, IsServerConn) of
                half_open -> wait_half_open_stop(SockObj);
                closed -> ok
            end;
        {tcp_error, Sock, Reason} ->
            _ = deliver_socket_end_direct(SockObj, Transport, Sock, true, Reason, IsServerConn),
            ok;
        {ssl_error, Sock, Reason} ->
            _ = deliver_socket_end_direct(SockObj, Transport, Sock, true, Reason, IsServerConn),
            ok;
        pause ->
            tcp_reader_loop(Sock, Transport, SockObj, true, Timeout, IsServerConn);
        resume ->
            set_sock_active_n(Transport, Sock),
            tcp_reader_loop(Sock, Transport, SockObj, false, Timeout, IsServerConn);
        {set_timeout, Ms} ->
            NewT = case Ms > 0 of true -> Ms; false -> infinity end,
            tcp_reader_loop(Sock, Transport, SockObj, Paused, NewT, IsServerConn);
        stop ->
            ok
    after Timeout ->
        ?H:post_callback(fun() ->
            ?EV:emit(SockObj, <<"timeout">>, [])
        end),
        tcp_reader_loop(Sock, Transport, SockObj, Paused, Timeout, IsServerConn)
    end.

wait_half_open_stop(_SockObj) ->
    receive
        stop -> ok
    after 60000 ->
        ok
    end.

deliver_socket_data_direct(SockObj, Transport, Sock, Data, IsServerConn) ->
    sunbeam_event_loop:enter_active_proc(),
    try
        St = ?H:obj_state_get(net_socket, SockObj, #{}),
        case maps:get(destroyed, St, false) of
            true -> ok;
            false ->
                case maps:get(counters, St, undefined) of
                    undefined -> ok;
                    C -> counters:add(C, 1, byte_size(Data))
                end,
                Payload = case maps:get(encoding, St, undefined) of
                    undefined -> sunbeam_node_buffer:from_binary(Data);
                    Enc -> ?H:decode_bytes(Data, Enc)
                end,
                ?EV:emit1(SockObj, <<"data">>, Payload),
                ok
        end
    catch
        Class:Reason:Stack ->
            case IsServerConn of
                true ->
                    isolate_tcp_crash(SockObj, Transport, Sock, Class, Reason, Stack),
                    crashed;
                false ->
                    JsErr = case {Class, Reason} of
                        {throw, {ts_throw, E}} -> E;
                        _ -> sunbeam_rt:catch_error(Class, Reason, Stack)
                    end,
                    ?H:post_callback(fun() -> sunbeam_rt:throw_js(JsErr) end),
                    crashed
            end
    after
        sunbeam_event_loop:leave_active_proc()
    end.

deliver_socket_end_direct(SockObj, Transport, Sock, HadErr, Reason, IsServerConn) ->
    sunbeam_event_loop:enter_active_proc(),
    try
        St = ?H:obj_state_get(net_socket, SockObj, #{}),
        case maps:get(destroyed, St, false) of
            true -> closed;
            false ->
                AllowHalf = maps:get(allow_half_open, St, false),
                WritableEnded = ?H:get(SockObj, <<"writableEnded">>) =:= true,
                case (not HadErr) andalso AllowHalf andalso (not WritableEnded) of
                    true ->
                        ?H:obj_state_put(net_socket, SockObj, St#{peer_closed => true}),
                        ?H:set(SockObj, <<"readableEnded">>, true),
                        case ?H:get(SockObj, <<"_readableState">>) of
                            {ts_obj, _} = RS0 -> ?H:set(RS0, <<"endEmitted">>, true);
                            _ -> ok
                        end,
                        ?H:set(SockObj, <<"readyState">>, <<"writeOnly">>),
                        ?EV:emit(SockObj, <<"end">>, []),
                        half_open;
                    false ->
                        ?H:obj_state_put(net_socket, SockObj, St#{peer_closed => true}),
                        ?H:set(SockObj, <<"readableEnded">>, true),
                        case ?H:get(SockObj, <<"_readableState">>) of
                            {ts_obj, _} = RS1 -> ?H:set(RS1, <<"endEmitted">>, true);
                            _ -> ok
                        end,
                        case HadErr of
                            true ->
                                Err = ?H:make_sys_error(?H:posix_code(Reason), <<"read">>, undefined, ?H:posix_message(Reason)),
                                ?EV:emit(SockObj, <<"error">>, [Err]);
                            false ->
                                ?EV:emit(SockObj, <<"end">>, [])
                        end,
                        St2 = ?H:obj_state_get(net_socket, SockObj, #{}),
                        case maps:get(destroyed, St2, false) of
                            true ->
                                closed;
                            false ->
                                T2 = maps:get(transport, St2, Transport),
                                case maps:get(sock, St2, undefined) of
                                    undefined -> ok;
                                    S -> close_over_transport(T2, S)
                                end,
                                maybe_unref_socket(SockObj, St2#{destroyed => true, sock => undefined}),
                                ?H:set(SockObj, <<"readyState">>, <<"closed">>),
                                ?H:set(SockObj, <<"destroyed">>, true),
                                ?EV:emit(SockObj, <<"close">>, [HadErr]),
                                closed
                        end
                end
        end
    catch
        Class:ErrReason:Stack ->
            case IsServerConn of
                true ->
                    isolate_tcp_crash(SockObj, Transport, Sock, Class, ErrReason, Stack),
                    closed;
                false ->
                    JsErr = case {Class, ErrReason} of
                        {throw, {ts_throw, E}} -> E;
                        _ -> sunbeam_rt:catch_error(Class, ErrReason, Stack)
                    end,
                    ?H:post_callback(fun() -> sunbeam_rt:throw_js(JsErr) end),
                    closed
            end
    after
        sunbeam_event_loop:leave_active_proc()
    end.

maybe_unref_socket(SockObj, St) ->
    case maps:get(refed, St, false) of
        true -> ?H:event_loop_unref(maps:get(handle_id, St));
        false -> ok
    end,
    case maps:get(server, St, undefined) of
        undefined -> ok;
        ServerObj ->
            SrvSt = ?H:obj_state_get(net_server, ServerObj, #{}),
            case maps:get(conn_counter, SrvSt, undefined) of
                undefined ->
                    C = max(0, maps:get(connections, SrvSt, 1) - 1),
                    ?H:obj_state_put(net_server, ServerObj, SrvSt#{connections => C});
                Counter ->
                    atomics:sub(Counter, 1, 1)
            end
    end,
    ?H:obj_state_put(net_socket, SockObj, St#{refed => false, server => undefined}).

set_sock_active_n(gen_tcp, Sock) ->
    try inet:setopts(Sock, [{active, 32}]) catch _:_ -> ok end;
set_sock_active_n({nif_tls, _}, Sock) ->
    try inet:setopts(Sock, [{active, 32}]) catch _:_ -> ok end;
set_sock_active_n(ssl, Sock) ->
    try ssl:setopts(Sock, [{active, once}]) catch _:_ -> ok end.

set_sock_active_once(gen_tcp, Sock) ->
    try inet:setopts(Sock, [{active, once}]) catch _:_ -> ok end;
set_sock_active_once({nif_tls, _}, Sock) ->
    try inet:setopts(Sock, [{active, once}]) catch _:_ -> ok end;
set_sock_active_once(ssl, Sock) ->
    try ssl:setopts(Sock, [{active, once}]) catch _:_ -> ok end.

set_sock_opt(_, undefined, _) -> ok;
set_sock_opt(gen_tcp, Sock, Opt) ->
    try inet:setopts(Sock, [Opt]) catch _:_ -> ok end;
set_sock_opt({nif_tls, _}, Sock, Opt) ->
    try inet:setopts(Sock, [Opt]) catch _:_ -> ok end;
set_sock_opt(ssl, Sock, Opt) ->
    try ssl:setopts(Sock, [Opt]) catch _:_ -> ok end.

get_sockname(_, undefined) -> {error, closed};
get_sockname(gen_tcp, Sock) -> inet:sockname(Sock);
get_sockname({nif_tls, _}, Sock) -> inet:sockname(Sock);
get_sockname(ssl, Sock) -> ssl:sockname(Sock).

get_peername(_, undefined) -> {error, closed};
get_peername(gen_tcp, Sock) -> inet:peername(Sock);
get_peername({nif_tls, _}, Sock) -> inet:peername(Sock);
get_peername(ssl, Sock) -> ssl:peername(Sock).

update_socket_addresses(SockObj, Transport, Sock) ->
    case get_peername(Transport, Sock) of
        {ok, {PeerIp, PeerPort}} ->
            ?H:set(SockObj, <<"remoteAddress">>, format_ip(PeerIp)),
            ?H:set(SockObj, <<"remotePort">>, PeerPort),
            ?H:set(SockObj, <<"remoteFamily">>, ip_family(PeerIp));
        _ -> ok
    end,
    case get_sockname(Transport, Sock) of
        {ok, {LocIp, LocPort}} ->
            ?H:set(SockObj, <<"localAddress">>, format_ip(LocIp)),
            ?H:set(SockObj, <<"localPort">>, LocPort);
        _ -> ok
    end.

%%====================================================================
%% 2. `dgram` Module (gen_udp)
%%====================================================================

dgram_exports() ->
    UdpCtor = dgram_socket_ctor(),
    CreateSocketFn = ?H:fn(fun(_This, Args) ->
        ?H:construct(UdpCtor, Args)
    end, <<"createSocket">>, 2),
    ?H:make_module([
        {<<"Socket">>, UdpCtor},
        {<<"createSocket">>, CreateSocketFn}
    ]).

dgram_socket_ctor() ->
    case ?H:state_get(ctor_dgram_socket) of
        undefined ->
            EE = ?EV:event_emitter_ctor(),
            Ctor = ?H:ctor(<<"Socket">>, fun(This, Args) ->
                ?EV:init_emitter(This),
                A0 = ?H:arg(Args, 0, <<"udp4">>),
                Cb = ?H:arg(Args, 1),
                {Family, ReuseAddr, Signal} = case is_binary(A0) of
                    true -> {parse_udp_family(A0), false, undefined};
                    false ->
                        T = ?H:get(A0, <<"type">>, <<"udp4">>),
                        R = ?H:to_bool(?H:get(A0, <<"reuseAddr">>, false)),
                        Sig = ?H:get(A0, <<"signal">>),
                        {parse_udp_family(T), R, Sig}
                end,
                HandleId = {dgram_socket, erlang:unique_integer([positive])},
                ?H:obj_state_put(dgram_socket, This, #{
                    handle_id => HandleId,
                    family => Family,
                    reuse_addr => ReuseAddr,
                    sock => undefined,
                    receiver => undefined,
                    bound => false,
                    refed => false,
                    wants_ref => true,
                    closed => false,
                    signal => undefined,
                    abort_fn => undefined
                }),
                case ?H:is_nullish(Signal) of
                    true -> ok;
                    false ->
                        case ?H:to_bool(?H:get(Signal, <<"aborted">>, false)) of
                            true ->
                                ?H:next_tick(fun() ->
                                    StNow = ?H:obj_state_get(dgram_socket, This, #{}),
                                    case maps:get(closed, StNow, false) of
                                        true -> ok;
                                        false -> _ = dgram_close(This, [])
                                    end
                                end);
                            false ->
                                AbortFn = ?H:fn(fun(_, _) ->
                                    StNow = ?H:obj_state_get(dgram_socket, This, #{}),
                                    case maps:get(closed, StNow, false) of
                                        true -> ok;
                                        false -> _ = dgram_close(This, [])
                                    end,
                                    undefined
                                end, <<"dgramOnAbort">>, 0),
                                St0 = ?H:obj_state_get(dgram_socket, This),
                                ?H:obj_state_put(dgram_socket, This, St0#{signal => Signal, abort_fn => AbortFn}),
                                case ?H:is_callable(?H:get(Signal, <<"addEventListener">>)) of
                                    true ->
                                        ?H:call_method(Signal, <<"addEventListener">>, [<<"abort">>, AbortFn, ?H:new_obj([{<<"once">>, true}])]);
                                    false ->
                                        case ?H:is_callable(?H:get(Signal, <<"once">>)) of
                                            true -> ?H:call_method(Signal, <<"once">>, [<<"abort">>, AbortFn]);
                                            false -> ok
                                        end
                                end
                        end
                end,
                case ?H:is_callable(Cb) of
                    true -> ?EV:add_listener(This, <<"message">>, Cb);
                    false -> ok
                end,
                This
            end, EE),
            ?H:method(Ctor, <<"bind">>, fun dgram_bind/2),
            ?H:method(Ctor, <<"send">>, fun dgram_send/2),
            ?H:method(Ctor, <<"close">>, fun dgram_close/2),
            ?H:method(Ctor, <<"address">>, fun dgram_address/2),
            ?H:method(Ctor, <<"setBroadcast">>, fun(This, Args) ->
                Flag = ?H:to_bool(?H:arg(Args, 0, false)),
                St = ?H:obj_state_get(dgram_socket, This, #{}),
                case maps:get(sock, St, undefined) of
                    undefined -> ok;
                    S -> try inet:setopts(S, [{broadcast, Flag}]) catch _:_ -> ok end
                end,
                undefined
            end),
            ?H:method(Ctor, <<"ref">>, fun(This, _Args) ->
                St = ?H:obj_state_get(dgram_socket, This, #{}),
                case {maps:get(bound, St, false), maps:get(refed, St, false)} of
                    {true, false} ->
                        ?H:event_loop_ref(maps:get(handle_id, St)),
                        ?H:obj_state_put(dgram_socket, This, St#{refed => true});
                    _ -> ok
                end,
                This
            end),
            ?H:method(Ctor, <<"unref">>, fun(This, _Args) ->
                St = ?H:obj_state_get(dgram_socket, This, #{}),
                case maps:get(refed, St, false) of
                    true ->
                        ?H:event_loop_unref(maps:get(handle_id, St)),
                        ?H:obj_state_put(dgram_socket, This, St#{refed => false});
                    false -> ok
                end,
                This
            end),
            ?H:state_put(ctor_dgram_socket, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

parse_udp_family(<<"udp6">>) -> inet6;
parse_udp_family(_) -> inet.

dgram_bind(This, Args) ->
    {Port, Host, _Backlog, Cb} = parse_listen_args(Args),
    case ?H:is_callable(Cb) of
        true -> ?H:call_method(This, <<"once">>, [<<"listening">>, Cb]);
        false -> ok
    end,
    open_udp_socket(This, Port, Host, true),
    This.

open_udp_socket(This, Port, Host, EmitListening) ->
    St = ?H:obj_state_get(dgram_socket, This),
    Family = maps:get(family, St, inet),
    Reuse = maps:get(reuse_addr, St, false),
    BaseOpts = [binary, {active, true}, Family] ++ case Reuse of true -> [{reuseaddr, true}]; false -> [] end,
    Opts = case parse_bind_ip(Host) of
        undefined -> BaseOpts;
        {_, Ip} -> [{ip, Ip} | BaseOpts]
    end,
    Parent = self(),
    Ref = make_ref(),
    {ok, SupChildId, ReceiverPid} = sunbeam_node_sup:start_worker(dgram, fun() ->
        case gen_udp:open(Port, Opts) of
            {ok, Sock} ->
                Parent ! {Ref, {ok, Sock}},
                udp_recv_loop(Sock, This);
            {error, Reason} ->
                Parent ! {Ref, {error, Reason}}
        end
    end),
    receive
        {Ref, {ok, Sock}} ->
            HandleId = maps:get(handle_id, St),
            ?H:event_loop_ref(HandleId),
            ?H:obj_state_put(dgram_socket, This, St#{
                sock => Sock,
                receiver => ReceiverPid,
                sup_child => SupChildId,
                bound => true,
                refed => true
            }),
            case EmitListening of
                true ->
                    _ = sunbeam_event_loop:set_timeout(fun() ->
                        ?EV:emit(This, <<"listening">>, [])
                    end, 1);
                false ->
                    ok
            end,
            {ok, Sock};
        {Ref, {error, Reason}} ->
            Err = ?H:make_sys_error(?H:posix_code(Reason), <<"bind">>, undefined, ?H:posix_message(Reason)),
            ?H:post_callback(fun() ->
                ?EV:emit(This, <<"error">>, [Err])
            end),
            {error, Reason}
    end.

udp_recv_loop(Sock, UdpObj) ->
    receive
        {udp, Sock, Ip, InPort, Bin} ->
            ?H:post_callback(fun() ->
                MsgBuf = ?H:from_bytes(Bin),
                RInfo = ?H:new_obj([
                    {<<"address">>, format_ip(Ip)},
                    {<<"family">>, ip_family(Ip)},
                    {<<"port">>, InPort},
                    {<<"size">>, byte_size(Bin)}
                ]),
                ?EV:emit(UdpObj, <<"message">>, [MsgBuf, RInfo])
            end),
            udp_recv_loop(Sock, UdpObj);
        stop ->
            try gen_udp:close(Sock) catch _:_ -> ok end,
            ok
    end.

dgram_send(This, Args) ->
    {PayloadBin, Port, AddrBin, Cb} = parse_udp_send_args(Args),
    St = ?H:obj_state_get(dgram_socket, This),
    SockRes = case maps:get(sock, St, undefined) of
        undefined -> open_udp_socket(This, 0, undefined, false);
        S -> {ok, S}
    end,
    case SockRes of
        {ok, Sock} ->
            Target = resolve_udp_target(AddrBin, maps:get(family, St, inet)),
            case gen_udp:send(Sock, Target, Port, PayloadBin) of
                ok ->
                    case ?H:is_callable(Cb) of
                        true ->
                            ?H:post_callback(fun() ->
                                ?H:call(Cb, undefined, [null, byte_size(PayloadBin)])
                            end);
                        false -> ok
                    end;
                {error, Reason} ->
                    Err = ?H:make_sys_error(?H:posix_code(Reason), <<"send">>, undefined, ?H:posix_message(Reason)),
                    ?H:post_callback(fun() ->
                        case ?H:is_callable(Cb) of
                            true -> ?H:call(Cb, undefined, [Err]);
                            false -> ?EV:emit(This, <<"error">>, [Err])
                        end
                    end)
            end;
        {error, _} ->
            ok
    end,
    undefined.

dgram_close(This, Args) ->
    Cb = ?H:arg(Args, 0),
    St = ?H:obj_state_get(dgram_socket, This, #{}),
    case maps:get(closed, St, false) of
        true ->
            This;
        false ->
            case ?H:is_callable(Cb) of
                true -> ?H:call_method(This, <<"once">>, [<<"close">>, Cb]);
                false -> ok
            end,
            case {maps:get(signal, St, undefined), maps:get(abort_fn, St, undefined)} of
                {Sig, AFn} when Sig =/= undefined, AFn =/= undefined ->
                    case ?H:is_callable(?H:get(Sig, <<"removeEventListener">>)) of
                        true -> try ?H:call_method(Sig, <<"removeEventListener">>, [<<"abort">>, AFn]) catch _:_ -> ok end;
                        false ->
                            case ?H:is_callable(?H:get(Sig, <<"off">>)) of
                                true -> try ?H:call_method(Sig, <<"off">>, [<<"abort">>, AFn]) catch _:_ -> ok end;
                                false -> ok
                            end
                    end;
                _ -> ok
            end,
            case maps:get(receiver, St, undefined) of
                Pid when is_pid(Pid) -> Pid ! stop;
                _ ->
                    case maps:get(sock, St, undefined) of
                        undefined -> ok;
                        S -> try gen_udp:close(S) catch _:_ -> ok end
                    end
            end,
            sunbeam_node_sup:stop_child(maps:get(sup_child, St, undefined)),
            case maps:get(refed, St, false) of
                true -> ?H:event_loop_unref(maps:get(handle_id, St));
                false -> ok
            end,
            ?H:obj_state_put(dgram_socket, This, St#{
                sock => undefined,
                receiver => undefined,
                bound => false,
                refed => false,
                closed => true,
                signal => undefined,
                abort_fn => undefined
            }),
            ?H:post_callback(fun() ->
                ?EV:emit(This, <<"close">>, [])
            end),
            This
    end.

dgram_address(This, _Args) ->
    St = ?H:obj_state_get(dgram_socket, This, #{}),
    case maps:get(sock, St, undefined) of
        undefined ->
            ?H:throw_error(<<"Error">>, <<"Not running">>);
        Sock ->
            {ok, {Ip, Port}} = inet:sockname(Sock),
            make_address_obj(Ip, Port)
    end.

parse_udp_send_args(Args) ->
    Msg = ?H:arg(Args, 0, <<>>),
    RawBin = case Msg of
        {ts_arr, _} ->
            iolist_to_binary([?H:to_bytes(Item) || Item <- ?H:arr_to_list(Msg)]);
        _ ->
            ?H:to_bytes(Msg)
    end,
    %% Distinguish:
    %%   send(msg, port, [addr], [cb])
    %%   send(msg, offset, length, port, [addr], [cb])
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    A3 = ?H:arg(Args, 3),
    A4 = ?H:arg(Args, 4),
    A5 = ?H:arg(Args, 5),
    case is_number(A1) andalso is_number(A2) andalso is_number(A3) of
        true ->
            Off = ?H:to_int(A1, 0),
            Len = ?H:to_int(A2, byte_size(RawBin) - Off),
            Port = ?H:to_int(A3, 0),
            {Addr, Cb} = case ?H:is_callable(A4) of
                true -> {<<"127.0.0.1">>, A4};
                false ->
                    Ad = case ?H:is_nullish(A4) of true -> <<"127.0.0.1">>; false -> ?H:to_bin(A4) end,
                    {Ad, A5}
            end,
            Slice = binary:part(RawBin, Off, min(Len, max(0, byte_size(RawBin) - Off))),
            {Slice, Port, Addr, Cb};
        false ->
            Port = ?H:to_int(A1, 0),
            {Addr, Cb} = case ?H:is_callable(A2) of
                true -> {<<"127.0.0.1">>, A2};
                false ->
                    Ad = case ?H:is_nullish(A2) of true -> <<"127.0.0.1">>; false -> ?H:to_bin(A2) end,
                    {Ad, A3}
            end,
            {RawBin, Port, Addr, Cb}
    end.

resolve_udp_target(AddrBin, Family) ->
    Str = binary_to_list(AddrBin),
    case inet:parse_address(Str) of
        {ok, Ip} -> Ip;
        {error, _} ->
            case inet:getaddr(Str, Family) of
                {ok, Ip} -> Ip;
                _ -> Str
            end
    end.

%%====================================================================
%% 3. `dns` & `dns/promises` Modules (inet / inet_res)
%%====================================================================

dns_error_constants() ->
    [
        {<<"NODATA">>, <<"ENODATA">>},
        {<<"FORMERR">>, <<"EFORMERR">>},
        {<<"SERVFAIL">>, <<"ESERVFAIL">>},
        {<<"NOTFOUND">>, <<"ENOTFOUND">>},
        {<<"NOTIMP">>, <<"ENOTIMP">>},
        {<<"REFUSED">>, <<"EREFUSED">>},
        {<<"BADQUERY">>, <<"EBADQUERY">>},
        {<<"BADNAME">>, <<"EBADNAME">>},
        {<<"BADFAMILY">>, <<"EBADFAMILY">>},
        {<<"BADRESP">>, <<"EBADRESP">>},
        {<<"CONNREFUSED">>, <<"ECONNREFUSED">>},
        {<<"TIMEOUT">>, <<"ETIMEOUT">>},
        {<<"EOF">>, <<"EOF">>},
        {<<"FILE">>, <<"EFILE">>},
        {<<"NOMEM">>, <<"ENOMEM">>},
        {<<"DESTRUCTION">>, <<"EDESTRUCTION">>},
        {<<"BADSTR">>, <<"EBADSTR">>},
        {<<"BADFLAGS">>, <<"EBADFLAGS">>},
        {<<"NONAME">>, <<"ENONAME">>},
        {<<"BADHINTS">>, <<"EBADHINTS">>},
        {<<"NOTINITIALIZED">>, <<"ENOTINITIALIZED">>},
        {<<"LOADIPHLPAPI">>, <<"ELOADIPHLPAPI">>},
        {<<"ADDRGETNETWORKPARAMS">>, <<"EADDRGETNETWORKPARAMS">>},
        {<<"CANCELLED">>, <<"ECANCELLED">>}
    ].

dns_exports() ->
    case ?H:state_get(mod_dns) of
        undefined ->
            Proms = dns_promises_exports(),
            ResolverCtor = dns_resolver_ctor(false),
            Mod = ?H:make_module([
                {<<"lookup">>, ?H:fn(fun dns_lookup_cb/2, <<"lookup">>, 3)},
                {<<"lookupService">>, ?H:fn(fun dns_lookup_service_cb/2, <<"lookupService">>, 3)},
                {<<"resolve">>, ?H:fn(fun dns_resolve_cb/2, <<"resolve">>, 3)},
                {<<"resolve4">>, ?H:fn(fun dns_resolve4_cb/2, <<"resolve4">>, 3)},
                {<<"resolve6">>, ?H:fn(fun dns_resolve6_cb/2, <<"resolve6">>, 3)},
                {<<"resolveTxt">>, ?H:fn(fun dns_resolve_txt_cb/2, <<"resolveTxt">>, 2)},
                {<<"resolveMx">>, ?H:fn(fun dns_resolve_mx_cb/2, <<"resolveMx">>, 2)},
                {<<"resolveCname">>, ?H:fn(fun dns_resolve_cname_cb/2, <<"resolveCname">>, 2)},
                {<<"resolveNs">>, ?H:fn(fun dns_resolve_ns_cb/2, <<"resolveNs">>, 2)},
                {<<"reverse">>, ?H:fn(fun dns_reverse_cb/2, <<"reverse">>, 2)},
                {<<"getServers">>, ?H:fn(fun dns_get_servers/2, <<"getServers">>, 0)},
                {<<"setServers">>, ?H:fn(fun dns_set_servers/2, <<"setServers">>, 1)},
                {<<"Resolver">>, ResolverCtor},
                {<<"promises">>, Proms},
                {<<"ADDRCONFIG">>, 32},
                {<<"V4MAPPED">>, 8},
                {<<"ALL">>, 16}
            ] ++ dns_error_constants()),
            ?H:state_put(mod_dns, Mod),
            Mod;
        Cached ->
            Cached
    end.

dns_promises_exports() ->
    case ?H:state_get(mod_dns_promises) of
        undefined ->
            PromResolverCtor = dns_resolver_ctor(true),
            Mod = ?H:make_module([
                {<<"lookup">>, ?H:fn(fun dns_lookup_promise/2, <<"lookup">>, 2)},
                {<<"lookupService">>, ?H:fn(fun dns_lookup_service_promise/2, <<"lookupService">>, 2)},
                {<<"resolve">>, ?H:fn(fun dns_resolve_promise/2, <<"resolve">>, 2)},
                {<<"resolve4">>, ?H:fn(fun dns_resolve4_promise/2, <<"resolve4">>, 2)},
                {<<"resolve6">>, ?H:fn(fun dns_resolve6_promise/2, <<"resolve6">>, 2)},
                {<<"resolveTxt">>, ?H:fn(fun dns_resolve_txt_promise/2, <<"resolveTxt">>, 1)},
                {<<"resolveMx">>, ?H:fn(fun dns_resolve_mx_promise/2, <<"resolveMx">>, 1)},
                {<<"resolveCname">>, ?H:fn(fun dns_resolve_cname_promise/2, <<"resolveCname">>, 1)},
                {<<"resolveNs">>, ?H:fn(fun dns_resolve_ns_promise/2, <<"resolveNs">>, 1)},
                {<<"reverse">>, ?H:fn(fun dns_reverse_promise/2, <<"reverse">>, 1)},
                {<<"getServers">>, ?H:fn(fun dns_get_servers/2, <<"getServers">>, 0)},
                {<<"setServers">>, ?H:fn(fun dns_set_servers/2, <<"setServers">>, 1)},
                {<<"Resolver">>, PromResolverCtor}
            ] ++ dns_error_constants()),
            ?H:state_put(mod_dns_promises, Mod),
            Mod;
        Cached ->
            Cached
    end.

dns_resolver_ctor(IsPromise) ->
    Key = case IsPromise of true -> ctor_dns_promises_resolver; false -> ctor_dns_resolver end,
    case ?H:state_get(Key) of
        undefined ->
            Ctor = ?H:ctor(<<"Resolver">>, fun(This, _Args) ->
                ServersRef = ?H:state_new(default_dns_servers()),
                Handle = ?H:new_obj([
                    {<<"getServers">>, ?H:fn(fun(_, _) ->
                        ?H:list_to_arr(?H:state_get(ServersRef, []))
                    end, <<"getServers">>, 0)},
                    {<<"setServers">>, ?H:fn(fun(_, SArgs) ->
                        Arr = ?H:arg(SArgs, 0),
                        List = case Arr of
                            {ts_arr, _} -> [?H:to_bin(S) || S <- ?H:arr_to_list(Arr)];
                            _ -> []
                        end,
                        ?H:state_put(ServersRef, List),
                        undefined
                    end, <<"setServers">>, 1)},
                    {<<"cancel">>, ?H:fn(fun(_, _) -> undefined end, <<"cancel">>, 0)}
                ]),
                ?H:set(This, <<"_handle">>, Handle),
                This
            end, undefined),
            ?H:method(Ctor, <<"getServers">>, fun(This, _Args) ->
                Handle = ?H:get(This, <<"_handle">>),
                case ?H:is_nullish(Handle) of
                    true ->
                        ?H:list_to_arr([]);
                    false ->
                        Res = ?H:call_method(Handle, <<"getServers">>, []),
                        case Res of
                            {ts_arr, _} -> ?H:list_to_arr(?H:arr_to_list(Res));
                            _ -> ?H:list_to_arr([])
                        end
                end
            end),
            ?H:method(Ctor, <<"setServers">>, fun(This, Args) ->
                Handle = ?H:get(This, <<"_handle">>),
                case ?H:is_nullish(Handle) of
                    true -> undefined;
                    false -> ?H:call_method(Handle, <<"setServers">>, Args)
                end
            end),
            ?H:method(Ctor, <<"cancel">>, fun(This, _Args) ->
                Handle = ?H:get(This, <<"_handle">>),
                case ?H:is_nullish(Handle) of
                    true -> undefined;
                    false -> ?H:call_method(Handle, <<"cancel">>, [])
                end
            end),
            case IsPromise of
                false ->
                    ?H:method(Ctor, <<"resolve">>, fun dns_resolve_cb/2),
                    ?H:method(Ctor, <<"resolve4">>, fun dns_resolve4_cb/2),
                    ?H:method(Ctor, <<"resolve6">>, fun dns_resolve6_cb/2),
                    ?H:method(Ctor, <<"resolveTxt">>, fun dns_resolve_txt_cb/2),
                    ?H:method(Ctor, <<"resolveMx">>, fun dns_resolve_mx_cb/2),
                    ?H:method(Ctor, <<"resolveCname">>, fun dns_resolve_cname_cb/2),
                    ?H:method(Ctor, <<"resolveNs">>, fun dns_resolve_ns_cb/2),
                    ?H:method(Ctor, <<"reverse">>, fun dns_reverse_cb/2);
                true ->
                    ?H:method(Ctor, <<"resolve">>, fun dns_resolve_promise/2),
                    ?H:method(Ctor, <<"resolve4">>, fun dns_resolve4_promise/2),
                    ?H:method(Ctor, <<"resolve6">>, fun dns_resolve6_promise/2),
                    ?H:method(Ctor, <<"resolveTxt">>, fun dns_resolve_txt_promise/2),
                    ?H:method(Ctor, <<"resolveMx">>, fun dns_resolve_mx_promise/2),
                    ?H:method(Ctor, <<"resolveCname">>, fun dns_resolve_cname_promise/2),
                    ?H:method(Ctor, <<"resolveNs">>, fun dns_resolve_ns_promise/2),
                    ?H:method(Ctor, <<"reverse">>, fun dns_reverse_promise/2)
            end,
            ?H:state_put(Key, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

dns_get_servers(_This, _Args) ->
    Servers = case ?H:state_get(dns_default_servers) of
        undefined -> default_dns_servers();
        List -> List
    end,
    ?H:list_to_arr(Servers).

dns_set_servers(_This, Args) ->
    Arr = ?H:arg(Args, 0),
    List = case Arr of
        {ts_arr, _} -> [?H:to_bin(S) || S <- ?H:arr_to_list(Arr)];
        _ -> []
    end,
    ?H:state_put(dns_default_servers, List),
    undefined.

default_dns_servers() ->
    FromDb = try
        [format_ip(Ip) || {Ip, _Port} <- inet_db:res_option(nameserver)]
    catch _:_ -> []
    end,
    case FromDb of
        [_ | _] -> FromDb;
        [] ->
            FromResolv = parse_resolv_conf_servers(),
            case FromResolv of
                [_ | _] -> FromResolv;
                [] -> [<<"127.0.0.53">>]
            end
    end.

parse_resolv_conf_servers() ->
    case file:read_file("/etc/resolv.conf") of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            lists:filtermap(fun(Line0) ->
                Line = string:trim(Line0),
                case Line of
                    <<"nameserver ", Rest/binary>> ->
                        Addr = hd(binary:split(string:trim(Rest), [<<" ">>, <<"\t">>, <<"#">>])),
                        case byte_size(Addr) > 0 of
                            true -> {true, Addr};
                            false -> false
                        end;
                    <<"nameserver\t", Rest/binary>> ->
                        Addr = hd(binary:split(string:trim(Rest), [<<" ">>, <<"\t">>, <<"#">>])),
                        case byte_size(Addr) > 0 of
                            true -> {true, Addr};
                            false -> false
                        end;
                    _ ->
                        false
                end
            end, Lines);
        _ ->
            []
    end.

dns_lookup_service_cb(_This, Args) ->
    AddrBin = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Port = ?H:to_int(?H:arg(Args, 1), -1),
    Cb = ?H:arg(Args, 2),
    run_dns_async(fun() -> do_dns_lookup_service(AddrBin, Port) end, fun(Res) ->
        case {Res, ?H:is_callable(Cb)} of
            {{ok, Hostname, Service}, true} ->
                ?H:call(Cb, undefined, [null, Hostname, Service]);
            {{error, Err}, true} ->
                ?H:call(Cb, undefined, [Err]);
            _ -> ok
        end
    end),
    undefined.

dns_lookup_service_promise(_This, Args) ->
    AddrBin = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Port = ?H:to_int(?H:arg(Args, 1), -1),
    {Prom, Resolve, Reject} = ?H:make_deferred(),
    run_dns_async(fun() -> do_dns_lookup_service(AddrBin, Port) end, fun(Res) ->
        case Res of
            {ok, Hostname, Service} ->
                Resolve(?H:new_obj([
                    {<<"hostname">>, Hostname},
                    {<<"service">>, Service}
                ]));
            {error, Err} ->
                Reject(Err)
        end
    end),
    Prom.

do_dns_lookup_service(AddrBin, Port) ->
    if
        Port < 0 orelse Port > 65535 ->
            Err = ?H:make_error(<<"RangeError">>, <<"Port should be >= 0 and < 65536">>),
            ?H:set(Err, <<"code">>, <<"ERR_SOCKET_BAD_PORT">>),
            {error, Err};
        true ->
            case inet:parse_address(binary_to_list(AddrBin)) of
                {ok, IpTuple} ->
                    case inet:gethostbyaddr(IpTuple) of
                        {ok, {hostent, Name, _Aliases, _, _, _}} ->
                            Hostname = unicode:characters_to_binary(Name, utf8),
                            Service = lookup_port_service(Port),
                            {ok, Hostname, Service};
                        {error, _} ->
                            {error, ?H:make_sys_error(<<"ENOTFOUND">>, <<"getnameinfo">>, AddrBin, <<"getnameinfo ENOTFOUND">>)}
                    end;
                {error, _} ->
                    Err = ?H:make_error(<<"TypeError">>, <<"The \"address\" argument is not a valid IP address">>),
                    ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_VALUE">>),
                    {error, Err}
            end
    end.

lookup_port_service(Port) ->
    SvcMap = get_etc_services_map(),
    case maps:find(Port, SvcMap) of
        {ok, Name} -> Name;
        error -> default_port_service(Port)
    end.

get_etc_services_map() ->
    case ?H:state_get(etc_services_map) of
        undefined ->
            Map = parse_etc_services(),
            ?H:state_put(etc_services_map, Map),
            Map;
        Cached ->
            Cached
    end.

parse_etc_services() ->
    case file:read_file("/etc/services") of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            lists:foldl(fun(Line0, Acc) ->
                Line1 = case binary:split(Line0, <<"#">>) of
                    [Before | _] -> string:trim(Before);
                    _ -> <<>>
                end,
                case Line1 of
                    <<>> -> Acc;
                    _ ->
                        Parts = [P || P <- binary:split(Line1, [<<" ">>, <<"\t">>], [global]), P =/= <<>>],
                        case Parts of
                            [SvcName, PortProto | _] ->
                                case binary:split(PortProto, <<"/">>) of
                                    [PortBin, Proto] ->
                                        try binary_to_integer(PortBin) of
                                            P ->
                                                case {maps:is_key(P, Acc), Proto} of
                                                    {false, _} -> Acc#{P => SvcName};
                                                    {true, <<"tcp">>} -> Acc#{P => SvcName};
                                                    _ -> Acc
                                                end
                                        catch _:_ -> Acc
                                        end;
                                    _ -> Acc
                                end;
                            _ -> Acc
                        end
                end
            end, #{}, Lines);
        _ ->
            #{}
    end.

default_port_service(21) -> <<"ftp">>;
default_port_service(22) -> <<"ssh">>;
default_port_service(25) -> <<"smtp">>;
default_port_service(53) -> <<"domain">>;
default_port_service(80) -> <<"http">>;
default_port_service(443) -> <<"https">>;
default_port_service(Port) -> integer_to_binary(Port).

dns_lookup_cb(_This, Args) ->
    Host = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    {Opts, Cb} = case ?H:is_callable(A1) of
        true -> {undefined, A1};
        false -> {A1, A2}
    end,
    {Family, All} = parse_dns_lookup_opts(Opts),
    run_dns_async(fun() -> do_dns_lookup(Host, Family, All) end, fun(Res) ->
        case {Res, ?H:is_callable(Cb)} of
            {{ok, {all, Items}}, true} ->
                ?H:call(Cb, undefined, [null, items_to_lookup_arr(Items)]);
            {{ok, {one, Addr, Fam}}, true} ->
                ?H:call(Cb, undefined, [null, Addr, Fam]);
            {{error, Err}, true} ->
                ?H:call(Cb, undefined, [Err]);
            _ -> ok
        end
    end),
    undefined.

dns_lookup_promise(_This, Args) ->
    Host = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Opts = ?H:arg(Args, 1),
    {Family, All} = parse_dns_lookup_opts(Opts),
    {Prom, Resolve, Reject} = ?H:make_deferred(),
    run_dns_async(fun() -> do_dns_lookup(Host, Family, All) end, fun(Res) ->
        case Res of
            {ok, {all, Items}} -> Resolve(items_to_lookup_arr(Items));
            {ok, {one, Addr, Fam}} -> Resolve(?H:new_obj([{<<"address">>, Addr}, {<<"family">>, Fam}]));
            {error, Err} -> Reject(Err)
        end
    end),
    Prom.

dns_resolve_cb(_This, Args) ->
    Host = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    {RrType, Cb} = case ?H:is_callable(A1) of
        true -> {<<"A">>, A1};
        false -> {string:uppercase(?H:to_bin(A1)), A2}
    end,
    dns_dispatch_cb(Host, RrType, Cb).

dns_resolve_promise(_This, Args) ->
    Host = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    RrType = string:uppercase(?H:to_bin(?H:arg(Args, 1, <<"A">>))),
    dns_dispatch_promise(Host, RrType).

dns_resolve4_cb(_This, Args) ->
    Host = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Cb = case ?H:is_callable(?H:arg(Args, 1)) of true -> ?H:arg(Args, 1); false -> ?H:arg(Args, 2) end,
    dns_dispatch_cb(Host, <<"A">>, Cb).

dns_resolve4_promise(_This, Args) ->
    dns_dispatch_promise(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"A">>).

dns_resolve6_cb(_This, Args) ->
    Host = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Cb = case ?H:is_callable(?H:arg(Args, 1)) of true -> ?H:arg(Args, 1); false -> ?H:arg(Args, 2) end,
    dns_dispatch_cb(Host, <<"AAAA">>, Cb).

dns_resolve6_promise(_This, Args) ->
    dns_dispatch_promise(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"AAAA">>).

dns_resolve_txt_cb(_This, Args) ->
    dns_dispatch_cb(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"TXT">>, ?H:arg(Args, 1)).

dns_resolve_txt_promise(_This, Args) ->
    dns_dispatch_promise(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"TXT">>).

dns_resolve_mx_cb(_This, Args) ->
    dns_dispatch_cb(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"MX">>, ?H:arg(Args, 1)).

dns_resolve_mx_promise(_This, Args) ->
    dns_dispatch_promise(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"MX">>).

dns_resolve_cname_cb(_This, Args) ->
    dns_dispatch_cb(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"CNAME">>, ?H:arg(Args, 1)).

dns_resolve_cname_promise(_This, Args) ->
    dns_dispatch_promise(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"CNAME">>).

dns_resolve_ns_cb(_This, Args) ->
    dns_dispatch_cb(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"NS">>, ?H:arg(Args, 1)).

dns_resolve_ns_promise(_This, Args) ->
    dns_dispatch_promise(?H:to_bin(?H:arg(Args, 0, <<>>)), <<"NS">>).

dns_reverse_cb(_This, Args) ->
    IpBin = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Cb = ?H:arg(Args, 1),
    run_dns_async(fun() -> do_dns_reverse(IpBin) end, fun(Res) ->
        case {Res, ?H:is_callable(Cb)} of
            {{ok, Names}, true} -> ?H:call(Cb, undefined, [null, ?H:list_to_arr(Names)]);
            {{error, Err}, true} -> ?H:call(Cb, undefined, [Err]);
            _ -> ok
        end
    end),
    undefined.

dns_reverse_promise(_This, Args) ->
    IpBin = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    {Prom, Resolve, Reject} = ?H:make_deferred(),
    run_dns_async(fun() -> do_dns_reverse(IpBin) end, fun(Res) ->
        case Res of
            {ok, Names} -> Resolve(?H:list_to_arr(Names));
            {error, Err} -> Reject(Err)
        end
    end),
    Prom.

dns_dispatch_cb(Host, RrType, Cb) ->
    run_dns_async(fun() -> do_dns_resolve(Host, RrType) end, fun(Res) ->
        case {Res, ?H:is_callable(Cb)} of
            {{ok, JsVal}, true} -> ?H:call(Cb, undefined, [null, JsVal]);
            {{error, Err}, true} -> ?H:call(Cb, undefined, [Err]);
            _ -> ok
        end
    end),
    undefined.

dns_dispatch_promise(Host, RrType) ->
    {Prom, Resolve, Reject} = ?H:make_deferred(),
    run_dns_async(fun() -> do_dns_resolve(Host, RrType) end, fun(Res) ->
        case Res of
            {ok, JsVal} -> Resolve(JsVal);
            {error, Err} -> Reject(Err)
        end
    end),
    Prom.

run_dns_async(WorkFun, OnDone) ->
    sunbeam_rt:escape_req_arena(),
    HandleId = {dns_op, erlang:unique_integer([positive])},
    ?H:event_loop_ref(HandleId),
    spawn(fun() ->
        Res = try WorkFun()
              catch _:R -> {error, ?H:make_sys_error(<<"ENOTFOUND">>, <<"getaddrinfo">>, undefined, ?H:posix_message(R))}
              end,
        ?H:post_callback(fun() ->
            ?H:event_loop_unref(HandleId),
            OnDone(Res)
        end)
    end).

parse_dns_lookup_opts(Opts) ->
    case ?H:is_nullish(Opts) of
        true -> {0, false};
        false when is_integer(Opts) -> {Opts, false};
        false when is_float(Opts) -> {trunc(Opts), false};
        false ->
            Fam = ?H:to_int(?H:get(Opts, <<"family">>), 0),
            All = ?H:to_bool(?H:get(Opts, <<"all">>, false)),
            {Fam, All}
    end.

items_to_lookup_arr(Items) ->
    ?H:list_to_arr([?H:new_obj([{<<"address">>, A}, {<<"family">>, F}]) || {A, F} <- Items]).

do_dns_lookup(HostBin, Family, All) ->
    HostStr = binary_to_list(HostBin),
    Results = case Family of
        4 ->
            case inet:getaddrs(HostStr, inet) of
                {ok, Ips} -> [{format_ip(Ip), 4} || Ip <- Ips];
                {error, _} -> []
            end;
        6 ->
            case inet:getaddrs(HostStr, inet6) of
                {ok, Ips} -> [{format_ip(Ip), 6} || Ip <- Ips];
                {error, _} -> []
            end;
        _ ->
            V4 = case inet:getaddrs(HostStr, inet) of
                {ok, Ips4} -> [{format_ip(Ip), 4} || Ip <- Ips4];
                {error, _} -> []
            end,
            case {V4, All} of
                {[_ | _], false} ->
                    V4;
                _ ->
                    V6 = case inet:getaddrs(HostStr, inet6) of
                        {ok, Ips6} -> [{format_ip(Ip), 6} || Ip <- Ips6];
                        {error, _} -> []
                    end,
                    V4 ++ V6
            end
    end,
    case Results of
        [] ->
            {error, ?H:make_sys_error(<<"ENOTFOUND">>, <<"getaddrinfo">>, HostBin, <<"host not found">>)};
        [{Addr, Fam} | _] when All =:= false ->
            {ok, {one, Addr, Fam}};
        _ ->
            {ok, {all, Results}}
    end.

do_dns_resolve(HostBin, <<"A">>) ->
    HostStr = binary_to_list(HostBin),
    case inet_res:lookup(HostStr, in, a) of
        [] ->
            case inet:getaddrs(HostStr, inet) of
                {ok, Ips} -> {ok, ?H:list_to_arr([format_ip(Ip) || Ip <- Ips])};
                {error, _} -> {error, dns_not_found(<<"queryA">>, HostBin)}
            end;
        Ips ->
            {ok, ?H:list_to_arr([format_ip(Ip) || Ip <- Ips])}
    end;
do_dns_resolve(HostBin, <<"AAAA">>) ->
    HostStr = binary_to_list(HostBin),
    case inet_res:lookup(HostStr, in, aaaa) of
        [] ->
            case inet:getaddrs(HostStr, inet6) of
                {ok, Ips} -> {ok, ?H:list_to_arr([format_ip(Ip) || Ip <- Ips])};
                {error, _} -> {error, dns_not_found(<<"queryAaaa">>, HostBin)}
            end;
        Ips ->
            {ok, ?H:list_to_arr([format_ip(Ip) || Ip <- Ips])}
    end;
do_dns_resolve(HostBin, <<"TXT">>) ->
    case inet_res:lookup(binary_to_list(HostBin), in, txt) of
        [] -> {error, dns_not_found(<<"queryTxt">>, HostBin)};
        Records ->
            JsRecs = [?H:list_to_arr([unicode:characters_to_binary(S, utf8) || S <- Chunks]) || Chunks <- Records],
            {ok, ?H:list_to_arr(JsRecs)}
    end;
do_dns_resolve(HostBin, <<"MX">>) ->
    case inet_res:lookup(binary_to_list(HostBin), in, mx) of
        [] -> {error, dns_not_found(<<"queryMx">>, HostBin)};
        Records ->
            JsRecs = [?H:new_obj([
                {<<"priority">>, Prio},
                {<<"exchange">>, unicode:characters_to_binary(Exch, utf8)}
            ]) || {Prio, Exch} <- Records],
            {ok, ?H:list_to_arr(JsRecs)}
    end;
do_dns_resolve(HostBin, <<"CNAME">>) ->
    case inet_res:lookup(binary_to_list(HostBin), in, cname) of
        [] -> {error, dns_not_found(<<"queryCname">>, HostBin)};
        Records ->
            {ok, ?H:list_to_arr([unicode:characters_to_binary(R, utf8) || R <- Records])}
    end;
do_dns_resolve(HostBin, <<"NS">>) ->
    case inet_res:lookup(binary_to_list(HostBin), in, ns) of
        [] -> {error, dns_not_found(<<"queryNs">>, HostBin)};
        Records ->
            {ok, ?H:list_to_arr([unicode:characters_to_binary(R, utf8) || R <- Records])}
    end;
do_dns_resolve(HostBin, <<"PTR">>) ->
    case inet_res:lookup(binary_to_list(HostBin), in, ptr) of
        [] -> {error, dns_not_found(<<"queryPtr">>, HostBin)};
        Records ->
            {ok, ?H:list_to_arr([unicode:characters_to_binary(R, utf8) || R <- Records])}
    end;
do_dns_resolve(HostBin, Other) ->
    {error, ?H:make_sys_error(<<"ENOTIMP">>, <<"query", Other/binary>>, HostBin, <<"unsupported rrtype">>)}.

do_dns_reverse(IpBin) ->
    case inet:parse_address(binary_to_list(IpBin)) of
        {ok, IpTuple} ->
            case inet:gethostbyaddr(IpTuple) of
                {ok, {hostent, Name, Aliases, _, _, _}} ->
                    Names = [unicode:characters_to_binary(N, utf8) || N <- [Name | Aliases]],
                    {ok, Names};
                {error, _} ->
                    {error, dns_not_found(<<"getHostByAddr">>, IpBin)}
            end;
        {error, _} ->
            {error, ?H:make_sys_error(<<"EINVAL">>, <<"getHostByAddr">>, IpBin, <<"invalid IP address">>)}
    end.

dns_not_found(Syscall, HostBin) ->
    ?H:make_sys_error(<<"ENOTFOUND">>, Syscall, HostBin, <<"query failed">>).

%%====================================================================
%% 4. `tls` Module (OTP ssl)
%%====================================================================

tls_exports() ->
    _ = application:ensure_all_started(ssl),
    TlsSockCtor = tls_socket_ctor(),
    TlsSrvCtor = tls_server_ctor(),
    ?H:make_module([
        {<<"TLSSocket">>, TlsSockCtor},
        {<<"Server">>, TlsSrvCtor},
        {<<"connect">>, ?H:fn(fun tls_connect/2, <<"connect">>, 4)},
        {<<"createServer">>, ?H:fn(fun(_This, Args) ->
            ?H:construct(TlsSrvCtor, Args)
        end, <<"createServer">>, 2)},
        {<<"DEFAULT_MIN_VERSION">>, <<"TLSv1.2">>},
        {<<"DEFAULT_MAX_VERSION">>, <<"TLSv1.3">>},
        {<<"DEFAULT_ECDH_CURVE">>, <<"auto">>}
    ]).

tls_socket_ctor() ->
    case ?H:state_get(ctor_tls_socket) of
        undefined ->
            EE = ?EV:event_emitter_ctor(),
            Ctor = ?H:ctor(<<"TLSSocket">>, fun(This, _Args) ->
                init_socket_obj(This, ssl),
                ?H:set(This, <<"encrypted">>, true),
                ?H:set(This, <<"authorized">>, true),
                This
            end, EE),
            attach_socket_methods(Ctor),
            ?H:method(Ctor, <<"getProtocol">>, fun(This, _Args) ->
                St = ?H:obj_state_get(net_socket, This, #{}),
                case maps:get(sock, St, undefined) of
                    undefined -> null;
                    Sock ->
                        case ssl:connection_information(Sock, [protocol]) of
                            {ok, [{protocol, 'tlsv1.3'}]} -> <<"TLSv1.3">>;
                            {ok, [{protocol, 'tlsv1.2'}]} -> <<"TLSv1.2">>;
                            {ok, [{protocol, P}]} -> atom_to_binary(P, utf8);
                            _ -> <<"TLSv1.3">>
                        end
                end
            end),
            ?H:method(Ctor, <<"getPeerCertificate">>, fun(This, _Args) ->
                St = ?H:obj_state_get(net_socket, This, #{}),
                case maps:get(sock, St, undefined) of
                    undefined -> ?H:new_obj([]);
                    Sock ->
                        case ssl:peercert(Sock) of
                            {ok, DerCert} ->
                                ?H:new_obj([{<<"raw">>, ?H:from_bytes(DerCert)}]);
                            _ ->
                                ?H:new_obj([])
                        end
                end
            end),
            ?H:state_put(ctor_tls_socket, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

tls_connect(_This, Args) ->
    _ = application:ensure_all_started(ssl),
    {Port, Host, Opts, Cb} = parse_tls_connect_args(Args),
    SockObj = ?H:construct(tls_socket_ctor(), []),
    case ?H:is_callable(Cb) of
        true -> ?H:call_method(SockObj, <<"once">>, [<<"secureConnect">>, Cb]);
        false -> ok
    end,
    St = ?H:obj_state_get(net_socket, SockObj),
    HandleId = maps:get(handle_id, St),
    ?H:event_loop_ref(HandleId),
    ?H:obj_state_put(net_socket, SockObj, St#{refed => true}),
    ?H:set(SockObj, <<"readyState">>, <<"opening">>),
    ?H:set(SockObj, <<"connecting">>, true),
    HostStr = ?H:to_str(Host),
    SslOpts = build_tls_client_opts(HostStr, Opts),
    sunbeam_rt:escape_req_arena(),
    spawn(fun() ->
        case ssl:connect(HostStr, Port, SslOpts, 15000) of
            {ok, SslSock} ->
                ReaderPid = self(),
                ?H:post_callback(fun() ->
                    CurSt = ?H:obj_state_get(net_socket, SockObj),
                    case maps:get(destroyed, CurSt, false) of
                        true ->
                            try ssl:close(SslSock) catch _:_ -> ok end,
                            ReaderPid ! stop;
                        false ->
                            ?H:obj_state_put(net_socket, SockObj, CurSt#{
                                sock => SslSock,
                                reader => ReaderPid
                            }),
                            update_socket_addresses(SockObj, ssl, SslSock),
                            ?H:set(SockObj, <<"readyState">>, <<"open">>),
                            ?H:set(SockObj, <<"connecting">>, false),
                            flush_pending_writes(SockObj),
                            ?EV:emit(SockObj, <<"connect">>, []),
                            ?EV:emit(SockObj, <<"secureConnect">>, []),
                            ReaderPid ! {start_reading, SockObj}
                    end
                end),
                tcp_reader_wait_start(SslSock, ssl, false);
            {error, Reason} ->
                Err = ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("TLS connect error: ~p", [Reason]))),
                ?H:post_callback(fun() ->
                    CurSt = ?H:obj_state_get(net_socket, SockObj),
                    maybe_unref_socket(SockObj, CurSt),
                    ?H:set(SockObj, <<"readyState">>, <<"closed">>),
                    ?H:set(SockObj, <<"connecting">>, false),
                    ?EV:emit(SockObj, <<"error">>, [Err]),
                    ?EV:emit(SockObj, <<"close">>, [true])
                end)
        end
    end),
    SockObj.

tls_server_ctor() ->
    case ?H:state_get(ctor_tls_server) of
        undefined ->
            EE = ?EV:event_emitter_ctor(),
            Ctor = ?H:ctor(<<"Server">>, fun(This, Args) ->
                ?EV:init_emitter(This),
                A0 = ?H:arg(Args, 0),
                A1 = ?H:arg(Args, 1),
                {Opts, Listener} = case ?H:is_callable(A0) of
                    true -> {undefined, A0};
                    false -> {A0, A1}
                end,
                HandleId = {tls_server, erlang:unique_integer([positive])},
                ?H:obj_state_put(net_server, This, #{
                    handle_id => HandleId,
                    is_tls => true,
                    lsock => undefined,
                    listening => false,
                    refed => false,
                    wants_ref => true,
                    address => null,
                    connections => 0,
                    tls_opts => Opts
                }),
                ?H:set(This, <<"listening">>, false),
                case ?H:is_callable(Listener) of
                    true -> ?EV:add_listener(This, <<"secureConnection">>, Listener);
                    false -> ok
                end,
                This
            end, EE),
            ?H:method(Ctor, <<"listen">>, fun tls_server_listen/2),
            ?H:method(Ctor, <<"close">>, fun net_server_close/2),
            ?H:method(Ctor, <<"address">>, fun net_server_address/2),
            ?H:method(Ctor, <<"ref">>, fun net_server_ref/2),
            ?H:method(Ctor, <<"unref">>, fun net_server_unref/2),
            ?H:state_put(ctor_tls_server, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

tls_server_listen(This, Args) ->
    _ = application:ensure_all_started(ssl),
    {Port, Host, Backlog, Cb} = parse_listen_args(Args),
    case ?H:is_callable(Cb) of
        true -> ?H:call_method(This, <<"once">>, [<<"listening">>, Cb]);
        false -> ok
    end,
    St = ?H:obj_state_get(net_server, This),
    HandleId = maps:get(handle_id, St),
    TlsOpts = build_tls_server_opts(maps:get(tls_opts, St, undefined)),
    BaseOpts = [binary, {packet, raw}, {active, false}, {reuseaddr, true}, {backlog, Backlog}] ++ TlsOpts,
    ListenOpts = case parse_bind_ip(Host) of
        undefined -> BaseOpts;
        {ipv4, Ip} -> [{ip, Ip}, inet | BaseOpts];
        {ipv6, Ip} -> [{ip, Ip}, inet6 | BaseOpts]
    end,
    case ssl:listen(Port, ListenOpts) of
        {ok, LSock} ->
            {ok, {BoundIp, BoundPort}} = ssl:sockname(LSock),
            AddrObj = make_address_obj(BoundIp, BoundPort),
            _ = tls_socket_ctor(),
            _ = sunbeam_node_buffer:buffer_ctor(),
            sunbeam_rt:mark_server_started(),
            {ok, HolderChildId, HolderPid} = sunbeam_node_sup:start_lsock_holder(fun() -> ssl:close(LSock) end),
            _ = ssl:controlling_process(LSock, HolderPid),
            AcceptorChildren = sunbeam_node_sup:start_acceptor_pool(
                tls,
                min(sunbeam_node_sup:acceptor_count(), 4),
                fun() -> tls_accept_loop(LSock, This) end
            ),
            ShouldRef = maps:get(wants_ref, St, true),
            case ShouldRef of
                true -> ?H:event_loop_ref(HandleId);
                false -> ok
            end,
            ?H:obj_state_put(net_server, This, St#{
                lsock => LSock,
                holder_child => HolderChildId,
                holder_pid => HolderPid,
                acceptor_children => AcceptorChildren,
                listening => true,
                refed => ShouldRef,
                address => AddrObj
            }),
            ?H:set(This, <<"listening">>, true),
            _ = sunbeam_event_loop:set_timeout(fun() -> ?EV:emit(This, <<"listening">>, []) end, 1),
            This;
        {error, Reason} ->
            Err = ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("TLS listen error: ~p", [Reason]))),
            ?H:post_callback(fun() -> ?EV:emit(This, <<"error">>, [Err]) end),
            This
    end.

tls_accept_loop(LSock, ServerObj) ->
    case ssl:transport_accept(LSock) of
        {ok, TLSSock} ->
            spawn(fun() ->
                case ssl:handshake(TLSSock, 10000) of
                    {ok, ReadySock} ->
                        ReaderPid = self(),
                        ?H:post_callback(fun() ->
                            SockObj = wrap_accepted_socket(ReadySock, ssl, ReaderPid, ServerObj),
                            ?EV:emit(ServerObj, <<"secureConnection">>, [SockObj]),
                            ?EV:emit(ServerObj, <<"connection">>, [SockObj]),
                            ReaderPid ! {start_reading, SockObj}
                        end),
                        tcp_reader_wait_start(ReadySock, ssl, true);
                    {error, Reason} ->
                        try ssl:close(TLSSock) catch _:_ -> ok end,
                        Err = ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("TLS handshake error: ~p", [Reason]))),
                        ?H:post_callback(fun() -> ?EV:emit(ServerObj, <<"tlsClientError">>, [Err]) end)
                end
            end),
            tls_accept_loop(LSock, ServerObj);
        {error, closed} ->
            ok;
        {error, _} ->
            ok
    end.

build_tls_client_opts(HostStr, Opts) ->
    RejectUnauth = case ?H:is_nullish(Opts) of
        true -> true;
        false -> ?H:to_bool(?H:get(Opts, <<"rejectUnauthorized">>, true))
    end,
    ServerName = case ?H:is_nullish(Opts) of
        true -> HostStr;
        false ->
            case ?H:get(Opts, <<"servername">>) of
                undefined -> HostStr;
                SN -> ?H:to_str(SN)
            end
    end,
    VerifyOpts = case RejectUnauth of
        false ->
            [{verify, verify_none}];
        true ->
            CaOpts = try
                [{cacerts, public_key:cacerts_get()}]
            catch
                _:_ -> []
            end,
            case CaOpts of
                [] -> [{verify, verify_none}];
                _ -> [{verify, verify_peer} | CaOpts]
            end
    end,
    SniOpt = case inet:parse_address(ServerName) of
        {ok, _} -> [{server_name_indication, disable}];
        {error, _} -> [{server_name_indication, ServerName}]
    end,
    [binary, {packet, raw}, {active, false}] ++ VerifyOpts ++ SniOpt.

build_tls_server_opts(Opts) ->
    case ?H:is_nullish(Opts) of
        true -> [];
        false ->
            CertOpt = case ?H:get(Opts, <<"cert">>) of
                undefined -> [];
                CertVal ->
                    CertBin = ?H:to_bytes(CertVal),
                    case [Der || {'Certificate', Der, _} <- public_key:pem_decode(CertBin)] of
                        [First] -> [{cert, First}];
                        [First | _] = Chain -> [{cert, First}, {cacerts, Chain}];
                        [] -> []
                    end
            end,
            KeyOpt = case ?H:get(Opts, <<"key">>) of
                undefined -> [];
                KeyVal ->
                    KeyBin = ?H:to_bytes(KeyVal),
                    case public_key:pem_decode(KeyBin) of
                        [{KeyType, Der, _} | _] -> [{key, {KeyType, Der}}];
                        [] -> []
                    end
            end,
            CertOpt ++ KeyOpt
    end.

%%====================================================================
%% Shared Parsing & Formatting Helpers
%%====================================================================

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
                            {Host, Backlog, Cb} = case is_binary(A1) of
                                true ->
                                    case ?H:is_callable(A2) of
                                        true -> {A1, 511, A2};
                                        false ->
                                            BL = ?H:to_int(A2, 511),
                                            {A1, BL, A3}
                                    end;
                                false ->
                                    BL = ?H:to_int(A1, 511),
                                    C = case ?H:is_callable(A2) of true -> A2; false -> A3 end,
                                    {undefined, BL, C}
                            end,
                            {Port, Host, Backlog, Cb}
                    end;
                false ->
                    %% Options object
                    Port = ?H:to_int(?H:get(A0, <<"port">>), 0),
                    Host = case ?H:get(A0, <<"host">>) of
                        undefined ->
                            case ?H:get(A0, <<"address">>) of
                                undefined -> undefined;
                                Ad -> ?H:to_bin(Ad)
                            end;
                        H -> ?H:to_bin(H)
                    end,
                    Backlog = ?H:to_int(?H:get(A0, <<"backlog">>), 511),
                    Cb = case ?H:is_callable(A1) of true -> A1; false -> undefined end,
                    {Port, Host, Backlog, Cb}
            end
    end.

parse_connect_args(Args) ->
    A0 = ?H:arg(Args, 0),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    case is_integer(A0) orelse is_float(A0) of
        true ->
            Port = ?H:to_int(A0, 0),
            case ?H:is_callable(A1) of
                true -> {Port, <<"127.0.0.1">>, A1};
                false ->
                    Host = case ?H:is_nullish(A1) of true -> <<"127.0.0.1">>; false -> ?H:to_bin(A1) end,
                    {Port, Host, A2}
            end;
        false ->
            Port = ?H:to_int(?H:get(A0, <<"port">>), 0),
            Host = case ?H:get(A0, <<"host">>) of
                undefined -> <<"127.0.0.1">>;
                H -> ?H:to_bin(H)
            end,
            Cb = case ?H:is_callable(A1) of true -> A1; false -> A2 end,
            {Port, Host, Cb}
    end.

parse_tls_connect_args(Args) ->
    A0 = ?H:arg(Args, 0),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    A3 = ?H:arg(Args, 3),
    case is_integer(A0) orelse is_float(A0) of
        true ->
            Port = ?H:to_int(A0, 443),
            case is_binary(A1) of
                true ->
                    case ?H:is_callable(A2) of
                        true -> {Port, A1, undefined, A2};
                        false -> {Port, A1, A2, A3}
                    end;
                false ->
                    case ?H:is_callable(A1) of
                        true -> {Port, <<"localhost">>, undefined, A1};
                        false -> {Port, <<"localhost">>, A1, A2}
                    end
            end;
        false ->
            Port = ?H:to_int(?H:get(A0, <<"port">>), 443),
            Host = ?H:to_bin(?H:get(A0, <<"host">>, <<"localhost">>)),
            Cb = case ?H:is_callable(A1) of true -> A1; false -> A2 end,
            {Port, Host, A0, Cb}
    end.

parse_end_args(Args) ->
    A0 = ?H:arg(Args, 0),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    case ?H:is_nullish(A0) of
        true ->
            Cb = case ?H:is_callable(A1) of
                true -> A1;
                false -> case ?H:is_callable(A2) of true -> A2; false -> undefined end
            end,
            {undefined, <<"utf8">>, Cb};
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
                {error, _} ->
                    case inet:getaddr(Str, inet) of
                        {ok, Ip4} -> {ipv4, Ip4};
                        _ -> undefined
                    end
            end
    end.

make_address_obj(Ip, Port) ->
    ?H:new_obj([
        {<<"port">>, Port},
        {<<"family">>, ip_family(Ip)},
        {<<"address">>, format_ip(Ip)}
    ]).

format_ip(Ip) ->
    unicode:characters_to_binary(inet:ntoa(Ip), utf8).

ip_family(Ip) when tuple_size(Ip) =:= 4 -> <<"IPv4">>;
ip_family(Ip) when tuple_size(Ip) =:= 8 -> <<"IPv6">>;
ip_family(_) -> <<"IPv4">>.
