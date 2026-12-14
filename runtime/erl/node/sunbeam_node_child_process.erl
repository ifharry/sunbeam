%%%-------------------------------------------------------------------
%%% @doc Node.js `child_process` stdlib module backed by OTP `open_port`.
%%% Implements execSync, exec, spawnSync, spawn, execFileSync, execFile,
%%% and fork with cwd, env, encoding, input, shell, and timeout options.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_child_process).

-export([
    exports/0
]).

-define(H, sunbeam_node_helpers).
-define(EV, sunbeam_node_events).
-define(ST, sunbeam_node_stream).
-define(BUF, sunbeam_node_buffer).

%%====================================================================
%% Module Exports
%%====================================================================

exports() ->
    case ?H:state_get(mod_child_process) of
        undefined ->
            Mod = ?H:make_module([
                {<<"execSync">>, ?H:fn(fun(_, A) ->
                    do_exec_sync(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"execSync">>, 2)},
                {<<"exec">>, ?H:fn(fun(_, A) ->
                    do_exec(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2))
                end, <<"exec">>, 3)},
                {<<"spawnSync">>, ?H:fn(fun(_, A) ->
                    do_spawn_sync(A)
                end, <<"spawnSync">>, 3)},
                {<<"spawn">>, ?H:fn(fun(_, A) ->
                    do_spawn(A)
                end, <<"spawn">>, 3)},
                {<<"execFileSync">>, ?H:fn(fun(_, A) ->
                    do_exec_file_sync(A)
                end, <<"execFileSync">>, 3)},
                {<<"execFile">>, ?H:fn(fun(_, A) ->
                    do_exec_file(A)
                end, <<"execFile">>, 4)},
                {<<"fork">>, ?H:fn(fun(_, A) ->
                    do_fork(A)
                end, <<"fork">>, 3)}
            ]),
            ?H:state_put(mod_child_process, Mod),
            Mod;
        Cached ->
            Cached
    end.

%%====================================================================
%% execSync / execFileSync / spawnSync
%%====================================================================

do_exec_sync(CmdVal, OptsVal) ->
    CmdBin = assert_cmd_str(CmdVal),
    Opts = parse_opts(OptsVal, #{shell => true, encoding => undefined}),
    Res = run_sync_port(CmdBin, [], Opts),
    handle_sync_throw_or_stdout(CmdBin, Res, Opts).

do_exec_file_sync(Args) ->
    {CmdBin, CmdArgs, OptsVal} = parse_spawn_args(Args),
    Opts = parse_opts(OptsVal, #{shell => false, encoding => undefined}),
    Res = run_sync_port(CmdBin, CmdArgs, Opts),
    handle_sync_throw_or_stdout(CmdBin, Res, Opts).

do_spawn_sync(Args) ->
    {CmdBin, CmdArgs, OptsVal} = parse_spawn_args(Args),
    Opts = parse_opts(OptsVal, #{shell => false, encoding => undefined}),
    Res = run_sync_port(CmdBin, CmdArgs, Opts),
    build_spawn_sync_result(Res, Opts).

handle_sync_throw_or_stdout(CmdBin, Res, Opts) ->
    Enc = maps:get(encoding, Opts, undefined),
    case Res of
        #{error := Err} when Err =/= undefined ->
            StdoutVal = format_output(maps:get(stdout, Res, <<>>), Enc),
            StderrVal = format_output(maps:get(stderr, Res, <<>>), Enc),
            ?H:set(Err, <<"status">>, maps:get(status, Res, null)),
            ?H:set(Err, <<"signal">>, maps:get(signal, Res, null)),
            ?H:set(Err, <<"stdout">>, StdoutVal),
            ?H:set(Err, <<"stderr">>, StderrVal),
            ?H:set(Err, <<"output">>, ?H:list_to_arr([null, StdoutVal, StderrVal])),
            ?H:set(Err, <<"pid">>, maps:get(pid, Res, 0)),
            sunbeam_rt:throw_js(Err);
        #{status := 0, stdout := StdoutBin} ->
            format_output(StdoutBin, Enc);
        #{status := Status, signal := Signal, stdout := StdoutBin, stderr := StderrBin, pid := Pid} ->
            StdoutVal = format_output(StdoutBin, Enc),
            StderrVal = format_output(StderrBin, Enc),
            Msg = iolist_to_binary([<<"Command failed: ">>, CmdBin,
                case StderrBin of
                    <<>> -> <<>>;
                    _ -> <<"\n", StderrBin/binary>>
                end]),
            Err = ?H:make_error(<<"Error">>, Msg),
            ?H:set(Err, <<"status">>, Status),
            ?H:set(Err, <<"signal">>, Signal),
            ?H:set(Err, <<"stdout">>, StdoutVal),
            ?H:set(Err, <<"stderr">>, StderrVal),
            ?H:set(Err, <<"output">>, ?H:list_to_arr([null, StdoutVal, StderrVal])),
            ?H:set(Err, <<"pid">>, Pid),
            sunbeam_rt:throw_js(Err)
    end.

build_spawn_sync_result(Res, Opts) ->
    Enc = maps:get(encoding, Opts, undefined),
    Pid = maps:get(pid, Res, 0),
    Status = maps:get(status, Res, null),
    Signal = maps:get(signal, Res, null),
    Err = maps:get(error, Res, undefined),
    {StdoutVal, StderrVal} = case maps:get(spawn_failed, Res, false) of
        true -> {null, null};
        false ->
            {format_output(maps:get(stdout, Res, <<>>), Enc),
             format_output(maps:get(stderr, Res, <<>>), Enc)}
    end,
    Obj = ?H:new_obj([
        {<<"pid">>, Pid},
        {<<"output">>, ?H:list_to_arr([null, StdoutVal, StderrVal])},
        {<<"stdout">>, StdoutVal},
        {<<"stderr">>, StderrVal},
        {<<"status">>, Status},
        {<<"signal">>, Signal}
    ]),
    case Err of
        undefined -> ok;
        _ -> ?H:set(Obj, <<"error">>, Err)
    end,
    Obj.

%%====================================================================
%% exec / execFile / spawn / fork (Async)
%%====================================================================

do_exec(CmdVal, OptsOrCb, MaybeCb) ->
    CmdBin = assert_cmd_str(CmdVal),
    {OptsVal, Cb} = case ?H:is_callable(OptsOrCb) of
        true -> {undefined, OptsOrCb};
        false -> {OptsOrCb, MaybeCb}
    end,
    Opts = parse_opts(OptsVal, #{shell => true, encoding => <<"utf8">>}),
    spawn_with_callback(CmdBin, [], Opts, Cb).

do_exec_file(Args) ->
    {RestArgs, Cb} = split_trailing_cb(Args),
    {CmdBin, CmdArgs, OptsVal} = parse_spawn_args(RestArgs),
    Opts = parse_opts(OptsVal, #{shell => false, encoding => <<"utf8">>}),
    spawn_with_callback(CmdBin, CmdArgs, Opts, Cb).

spawn_with_callback(CmdBin, CmdArgs, Opts, Cb) ->
    Enc = maps:get(encoding, Opts, <<"utf8">>),
    Child = spawn_async_port(CmdBin, CmdArgs, Opts),
    OutRef = ?H:state_new({[], []}),
    StdoutStream = ?H:get(Child, <<"stdout">>),
    StderrStream = ?H:get(Child, <<"stderr">>),
    case Enc of
        undefined -> ok;
        _ ->
            case string:lowercase(Enc) of
                <<"buffer">> -> ok;
                _ ->
                    ?H:call_method(StdoutStream, <<"setEncoding">>, [Enc]),
                    ?H:call_method(StderrStream, <<"setEncoding">>, [Enc])
            end
    end,
    ?H:call_method(StdoutStream, <<"on">>, [<<"data">>, ?H:fn(fun(_, A) ->
        Chunk = ?H:to_bytes(?H:arg(A, 0)),
        {Outs, Errs} = ?H:state_get(OutRef),
        ?H:state_put(OutRef, {[Chunk | Outs], Errs}),
        undefined
    end, <<"execStdout">>)]),
    ?H:call_method(StderrStream, <<"on">>, [<<"data">>, ?H:fn(fun(_, A) ->
        Chunk = ?H:to_bytes(?H:arg(A, 0)),
        {Outs, Errs} = ?H:state_get(OutRef),
        ?H:state_put(OutRef, {Outs, [Chunk | Errs]}),
        undefined
    end, <<"execStderr">>)]),
    DoneRef = ?H:state_new(false),
    ?H:call_method(Child, <<"on">>, [<<"error">>, ?H:fn(fun(_, A) ->
        case ?H:state_get(DoneRef) of
            true -> undefined;
            false ->
                ?H:state_put(DoneRef, true),
                Err = ?H:arg(A, 0),
                {Outs, Errs} = ?H:state_get(OutRef),
                ?H:state_del(OutRef),
                StdoutVal = format_output(iolist_to_binary(lists:reverse(Outs)), Enc),
                StderrVal = format_output(iolist_to_binary(lists:reverse(Errs)), Enc),
                call_exec_cb(Cb, Err, StdoutVal, StderrVal),
                undefined
        end
    end, <<"execError">>)]),
    ?H:call_method(Child, <<"on">>, [<<"close">>, ?H:fn(fun(_, A) ->
        case ?H:state_get(DoneRef) of
            true -> undefined;
            false ->
                ?H:state_put(DoneRef, true),
                Code = ?H:arg(A, 0),
                Sig = ?H:arg(A, 1),
                {Outs, Errs} = ?H:state_get(OutRef),
                ?H:state_del(OutRef),
                StdoutBin = iolist_to_binary(lists:reverse(Outs)),
                StderrBin = iolist_to_binary(lists:reverse(Errs)),
                StdoutVal = format_output(StdoutBin, Enc),
                StderrVal = format_output(StderrBin, Enc),
                case Code =:= 0 andalso (Sig =:= null orelse Sig =:= undefined) of
                    true ->
                        call_exec_cb(Cb, null, StdoutVal, StderrVal);
                    false ->
                        Msg = iolist_to_binary([<<"Command failed: ">>, CmdBin,
                            case StderrBin of
                                <<>> -> <<>>;
                                _ -> <<"\n", StderrBin/binary>>
                            end]),
                        Err = ?H:make_error(<<"Error">>, Msg),
                        ?H:set(Err, <<"code">>, Code),
                        ?H:set(Err, <<"killed">>, ?H:get(Child, <<"killed">>, false)),
                        ?H:set(Err, <<"signal">>, Sig),
                        ?H:set(Err, <<"cmd">>, CmdBin),
                        ?H:set(Err, <<"stdout">>, StdoutVal),
                        ?H:set(Err, <<"stderr">>, StderrVal),
                        call_exec_cb(Cb, Err, StdoutVal, StderrVal)
                end,
                undefined
        end
    end, <<"execClose">>)]),
    Child.

call_exec_cb(Cb, Err, StdoutVal, StderrVal) ->
    case ?H:is_callable(Cb) of
        true -> ?H:call(Cb, undefined, [Err, StdoutVal, StderrVal]);
        false -> ok
    end.

do_spawn(Args) ->
    {CmdBin, CmdArgs, OptsVal} = parse_spawn_args(Args),
    Opts = parse_opts(OptsVal, #{shell => false, encoding => undefined}),
    spawn_async_port(CmdBin, CmdArgs, Opts).

do_fork(Args) ->
    ModPath = assert_cmd_str(?H:arg(Args, 0)),
    {ForkArgs, OptsVal} = case ?H:arg(Args, 1) of
        undefined -> {[], undefined};
        {ts_arr, _} = A1 -> {[?H:to_bin(X) || X <- ?H:arr_to_list(A1)], ?H:arg(Args, 2)};
        O1 -> {[], O1}
    end,
    ExecPath = case os:find_executable("sunbeam") of
        false ->
            case os:find_executable("node") of
                false -> <<"/bin/sh">>;
                N -> unicode:characters_to_binary(N, utf8)
            end;
        T -> unicode:characters_to_binary(T, utf8)
    end,
    Opts = parse_opts(OptsVal, #{shell => false, encoding => undefined}),
    Child = spawn_async_port(ExecPath, [ModPath | ForkArgs], Opts),
    ?H:set(Child, <<"connected">>, true),
    ?H:set(Child, <<"send">>, ?H:fn(fun(_, _) -> true end, <<"send">>, 1)),
    ?H:set(Child, <<"disconnect">>, ?H:fn(fun(This, _) ->
        ?H:set(This, <<"connected">>, false),
        ?EV:emit(This, <<"disconnect">>, []),
        undefined
    end, <<"disconnect">>, 0)),
    Child.

%%====================================================================
%% OTP open_port Execution Engine (Sync)
%%====================================================================

run_sync_port(CmdBin, CmdArgs, Opts) ->
    case validate_and_build_command(CmdBin, CmdArgs, Opts) of
        {error, Err} ->
            #{pid => 0, stdout => <<>>, stderr => <<>>, status => null, signal => null, error => Err, spawn_failed => true};
        {ok, ExecSpec, PortBaseOpts} ->
            ErrFile = make_temp_file("err"),
            InputOpt = maps:get(input, Opts, undefined),
            {InFile, ShArgs} = build_sh_wrapper(ExecSpec, ErrFile, InputOpt),
            PortOpts = [binary, exit_status, use_stdio, {args, ShArgs} | PortBaseOpts],
            Timeout = maps:get(timeout, Opts, infinity),
            try
                Port = open_port({spawn_executable, "/bin/sh"}, PortOpts),
                OsPid = case erlang:port_info(Port, os_pid) of
                    {os_pid, P} -> P;
                    _ -> 0
                end,
                Deadline = case Timeout of
                    infinity -> infinity;
                    Ms -> erlang:monotonic_time(millisecond) + Ms
                end,
                case collect_port_sync(Port, OsPid, Deadline, []) of
                    {ok, Status, StdoutBin} ->
                        StderrBin = read_file_silent(ErrFile),
                        #{pid => OsPid, stdout => StdoutBin, stderr => StderrBin, status => Status, signal => null, error => undefined};
                    {timeout, StdoutBin} ->
                        StderrBin = read_file_silent(ErrFile),
                        Err = ?H:make_sys_error(<<"ETIMEDOUT">>, <<"spawnSync">>, CmdBin, <<"operation timed out">>),
                        #{pid => OsPid, stdout => StdoutBin, stderr => StderrBin, status => null, signal => <<"SIGTERM">>, error => Err}
                end
            catch
                error:Reason ->
                    Err2 = ?H:make_sys_error(?H:posix_code(Reason), <<"spawnSync">>, CmdBin, ?H:posix_message(Reason)),
                    #{pid => 0, stdout => <<>>, stderr => <<>>, status => null, signal => null, error => Err2, spawn_failed => true}
            after
                _ = file:delete(ErrFile),
                case InFile of
                    undefined -> ok;
                    _ -> _ = file:delete(InFile)
                end
            end
    end.

collect_port_sync(Port, OsPid, Deadline, Acc) ->
    WaitMs = case Deadline of
        infinity -> infinity;
        D -> max(0, D - erlang:monotonic_time(millisecond))
    end,
    receive
        {Port, {data, Data}} ->
            collect_port_sync(Port, OsPid, Deadline, [Data | Acc]);
        {Port, {exit_status, Status}} ->
            {ok, Status, iolist_to_binary(lists:reverse(Acc))}
    after WaitMs ->
        kill_os_pid(OsPid, "KILL"),
        try port_close(Port) catch _:_ -> ok end,
        {timeout, iolist_to_binary(lists:reverse(Acc))}
    end.

%%====================================================================
%% OTP open_port Execution Engine (Async spawn)
%%====================================================================

spawn_async_port(CmdBin, CmdArgs, Opts) ->
    Child = ?H:new_obj(),
    ?EV:attach_emitter_methods(Child),
    StdoutStream = ?ST:new_readable(#{}),
    StderrStream = ?ST:new_readable(#{}),

    StateRef = ?H:state_new(#{
        port => undefined,
        os_pid => undefined,
        worker => undefined,
        exited => false,
        killed => false,
        ref_id => undefined,
        refed => true
    }),

    StdinStream = ?ST:new_writable(#{
        write => fun(Chunk, Enc, DoneCb) ->
            Bytes = ?H:to_bytes(Chunk, Enc),
            St = ?H:state_get(StateRef),
            case maps:get(worker, St, undefined) of
                W when is_pid(W) -> W ! {stdin_write, Bytes};
                _ -> ok
            end,
            ?H:call(DoneCb, undefined, [])
        end,
        final => fun(DoneCb) ->
            St = ?H:state_get(StateRef),
            case maps:get(worker, St, undefined) of
                W when is_pid(W) -> W ! stdin_end;
                _ -> ok
            end,
            ?H:call(DoneCb, undefined, [])
        end
    }),

    ?H:set(Child, <<"stdin">>, StdinStream),
    ?H:set(Child, <<"stdout">>, StdoutStream),
    ?H:set(Child, <<"stderr">>, StderrStream),
    ?H:set(Child, <<"stdio">>, ?H:list_to_arr([StdinStream, StdoutStream, StderrStream])),
    ?H:set(Child, <<"pid">>, undefined),
    ?H:set(Child, <<"killed">>, false),
    ?H:set(Child, <<"exitCode">>, null),
    ?H:set(Child, <<"signalCode">>, null),
    ?H:set(Child, <<"connected">>, false),
    ?H:set(Child, <<"spawnfile">>, CmdBin),
    ?H:set(Child, <<"spawnargs">>, ?H:list_to_arr([CmdBin | CmdArgs])),

    ?H:set(Child, <<"kill">>, ?H:fn(fun(This, A) ->
        SigArg = ?H:arg(A, 0, <<"SIGTERM">>),
        St = ?H:state_get(StateRef),
        case maps:get(exited, St, true) of
            true -> false;
            false ->
                ?H:state_put(StateRef, St#{killed => true}),
                ?H:set(This, <<"killed">>, true),
                case maps:get(worker, St, undefined) of
                    W when is_pid(W) -> W ! {kill, SigArg};
                    _ -> ok
                end,
                true
        end
    end, <<"kill">>, 1)),

    ?H:set(Child, <<"ref">>, ?H:fn(fun(This, _) ->
        St = ?H:state_get(StateRef),
        case maps:get(exited, St, true) orelse maps:get(refed, St, false) of
            true -> This;
            false ->
                case maps:get(ref_id, St, undefined) of
                    undefined -> ok;
                    RId -> ?H:event_loop_ref(RId)
                end,
                ?H:state_put(StateRef, St#{refed => true}),
                This
        end
    end, <<"ref">>, 0)),

    ?H:set(Child, <<"unref">>, ?H:fn(fun(This, _) ->
        St = ?H:state_get(StateRef),
        case maps:get(refed, St, false) of
            false -> This;
            true ->
                case maps:get(ref_id, St, undefined) of
                    undefined -> ok;
                    RId -> ?H:event_loop_unref(RId)
                end,
                ?H:state_put(StateRef, St#{refed => false}),
                This
        end
    end, <<"unref">>, 0)),

    RefId = erlang:unique_integer([positive]),
    ?H:event_loop_ref(RefId),
    St0 = ?H:state_get(StateRef),
    ?H:state_put(StateRef, St0#{ref_id => RefId}),

    case validate_and_build_command(CmdBin, CmdArgs, Opts) of
        {error, Err} ->
            ?H:post_callback(fun() ->
                StCur = ?H:state_get(StateRef),
                ?H:state_put(StateRef, StCur#{exited => true}),
                maybe_unref(StateRef),
                ?H:call_method(StdoutStream, <<"push">>, [null]),
                ?H:call_method(StderrStream, <<"push">>, [null]),
                ?EV:emit(Child, <<"error">>, [Err]),
                ?EV:emit(Child, <<"close">>, [null, null])
            end),
            Child;
        {ok, ExecSpec, PortBaseOpts} ->
            ErrFile = make_temp_file("err"),
            {undefined, ShArgs} = build_sh_wrapper(ExecSpec, ErrFile, undefined),
            PortOpts = [binary, exit_status, use_stdio, {args, ShArgs} | PortBaseOpts],
            Timeout = maps:get(timeout, Opts, infinity),
            ParentSelf = self(),
            sunbeam_rt:escape_req_arena(),
            Worker = spawn(fun() ->
                try
                    Port = open_port({spawn_executable, "/bin/sh"}, PortOpts),
                    OsPid = case erlang:port_info(Port, os_pid) of
                        {os_pid, P} -> P;
                        _ -> 0
                    end,
                    ParentSelf ! {cp_started, self(), Port, OsPid},
                    Deadline = case Timeout of
                        infinity -> infinity;
                        Ms -> erlang:monotonic_time(millisecond) + Ms
                    end,
                    async_port_loop(Port, OsPid, Deadline, ErrFile, 0, Child, StdoutStream, StderrStream, StateRef, null)
                catch
                    error:Reason ->
                        _ = file:delete(ErrFile),
                        ParentSelf ! {cp_failed, self(), Reason}
                end
            end),
            receive
                {cp_started, Worker, Port, OsPid} ->
                    St1 = ?H:state_get(StateRef),
                    ?H:state_put(StateRef, St1#{port => Port, os_pid => OsPid, worker => Worker}),
                    ?H:set(Child, <<"pid">>, OsPid),
                    ?H:post_callback(fun() -> ?EV:emit(Child, <<"spawn">>, []) end);
                {cp_failed, Worker, Reason} ->
                    Err = ?H:make_sys_error(?H:posix_code(Reason), <<"spawn">>, CmdBin, ?H:posix_message(Reason)),
                    ?H:post_callback(fun() ->
                        StCur = ?H:state_get(StateRef),
                        ?H:state_put(StateRef, StCur#{exited => true}),
                        maybe_unref(StateRef),
                        ?H:call_method(StdoutStream, <<"push">>, [null]),
                        ?H:call_method(StderrStream, <<"push">>, [null]),
                        ?EV:emit(Child, <<"error">>, [Err]),
                        ?EV:emit(Child, <<"close">>, [null, null])
                    end)
            end,
            Child
    end.

async_port_loop(Port, OsPid, Deadline, ErrFile, ErrOffset, Child, StdoutStream, StderrStream, StateRef, KillSig) ->
    WaitMs = case Deadline of
        infinity -> 50;
        D -> min(50, max(0, D - erlang:monotonic_time(millisecond)))
    end,
    receive
        {Port, {data, Chunk}} ->
            ?H:post_callback(fun() ->
                ?H:call_method(StdoutStream, <<"push">>, [?H:from_bytes(Chunk)])
            end),
            NewOff = pump_stderr_file(ErrFile, ErrOffset, StderrStream),
            async_port_loop(Port, OsPid, Deadline, ErrFile, NewOff, Child, StdoutStream, StderrStream, StateRef, KillSig);
        {stdin_write, Bytes} ->
            try port_command(Port, Bytes) catch _:_ -> ok end,
            async_port_loop(Port, OsPid, Deadline, ErrFile, ErrOffset, Child, StdoutStream, StderrStream, StateRef, KillSig);
        stdin_end ->
            %% Keep port open so stdout continues draining; no-op on half-close
            async_port_loop(Port, OsPid, Deadline, ErrFile, ErrOffset, Child, StdoutStream, StderrStream, StateRef, KillSig);
        {kill, SigArg} ->
            SigBin = normalize_sig_bin(SigArg),
            kill_os_pid(OsPid, sig_to_kill_arg(SigArg)),
            async_port_loop(Port, OsPid, Deadline, ErrFile, ErrOffset, Child, StdoutStream, StderrStream, StateRef, SigBin);
        {Port, {exit_status, Status}} ->
            _ = pump_stderr_file(ErrFile, ErrOffset, StderrStream),
            _ = file:delete(ErrFile),
            {ExitCode, SignalCode} = case KillSig of
                null -> {Status, null};
                _ -> {null, KillSig}
            end,
            ?H:post_callback(fun() ->
                StCur = ?H:state_get(StateRef),
                ?H:state_put(StateRef, StCur#{exited => true}),
                ?H:set(Child, <<"exitCode">>, ExitCode),
                ?H:set(Child, <<"signalCode">>, SignalCode),
                ?H:call_method(StdoutStream, <<"push">>, [null]),
                ?H:call_method(StderrStream, <<"push">>, [null]),
                ?EV:emit(Child, <<"exit">>, [ExitCode, SignalCode]),
                ?EV:emit(Child, <<"close">>, [ExitCode, SignalCode]),
                maybe_unref(StateRef)
            end)
    after WaitMs ->
        NewOff = pump_stderr_file(ErrFile, ErrOffset, StderrStream),
        case Deadline =/= infinity andalso erlang:monotonic_time(millisecond) >= Deadline of
            true ->
                kill_os_pid(OsPid, "KILL"),
                try port_close(Port) catch _:_ -> ok end,
                _ = pump_stderr_file(ErrFile, NewOff, StderrStream),
                _ = file:delete(ErrFile),
                ?H:post_callback(fun() ->
                    StCur = ?H:state_get(StateRef),
                    ?H:state_put(StateRef, StCur#{exited => true, killed => true}),
                    ?H:set(Child, <<"killed">>, true),
                    ?H:set(Child, <<"exitCode">>, null),
                    ?H:set(Child, <<"signalCode">>, <<"SIGTERM">>),
                    ?H:call_method(StdoutStream, <<"push">>, [null]),
                    ?H:call_method(StderrStream, <<"push">>, [null]),
                    ?EV:emit(Child, <<"exit">>, [null, <<"SIGTERM">>]),
                    ?EV:emit(Child, <<"close">>, [null, <<"SIGTERM">>]),
                    maybe_unref(StateRef)
                end);
            false ->
                async_port_loop(Port, OsPid, Deadline, ErrFile, NewOff, Child, StdoutStream, StderrStream, StateRef, KillSig)
        end
    end.

pump_stderr_file(ErrFile, Offset, StderrStream) ->
    case file:open(ErrFile, [read, raw, binary]) of
        {ok, Io} ->
            Res = case file:pread(Io, Offset, 65536) of
                {ok, Chunk} when byte_size(Chunk) > 0 ->
                    ?H:post_callback(fun() ->
                        ?H:call_method(StderrStream, <<"push">>, [?H:from_bytes(Chunk)])
                    end),
                    Offset + byte_size(Chunk);
                _ ->
                    Offset
            end,
            _ = file:close(Io),
            Res;
        _ ->
            Offset
    end.

maybe_unref(StateRef) ->
    St = ?H:state_get(StateRef),
    case maps:get(refed, St, false) of
        true ->
            case maps:get(ref_id, St, undefined) of
                undefined -> ok;
                RId -> ?H:event_loop_unref(RId)
            end,
            ?H:state_put(StateRef, St#{refed => false});
        false ->
            ok
    end.

%%====================================================================
%% Command Building, Env, Cwd & Option Helpers
%%====================================================================

validate_and_build_command(CmdBin, CmdArgs, Opts) ->
    %% 1. Validate cwd if specified
    CwdOptRes = case maps:get(cwd, Opts, undefined) of
        undefined -> {ok, []};
        CwdBin ->
            CwdStr = ?H:to_str(CwdBin),
            case file:read_file_info(CwdStr) of
                {ok, _} -> {ok, [{cd, CwdStr}]};
                {error, Reason} ->
                    {error, ?H:make_sys_error(?H:posix_code(Reason), <<"spawn">>, CwdBin, ?H:posix_message(Reason))}
            end
    end,
    case CwdOptRes of
        {error, Err} -> {error, Err};
        {ok, CdPortOpt} ->
            %% 2. Build env port option
            EnvPortOpt = build_env_port_opt(maps:get(env, Opts, undefined)),
            %% 3. Resolve executable or shell command
            case maps:get(shell, Opts, false) of
                false ->
                    CmdStr = ?H:to_str(CmdBin),
                    case resolve_executable(CmdStr, maps:get(env, Opts, undefined)) of
                        {ok, ExePath} ->
                            ArgStrs = [?H:to_str(A) || A <- CmdArgs],
                            {ok, {exec, ExePath, ArgStrs}, CdPortOpt ++ EnvPortOpt};
                        error ->
                            {error, ?H:make_sys_error(<<"ENOENT">>, <<"spawn ", CmdBin/binary>>, CmdBin, <<"no such file or directory">>)}
                    end;
                true ->
                    FullCmd = join_shell_cmd(CmdBin, CmdArgs),
                    {ok, {shell, "/bin/sh", ?H:to_str(FullCmd)}, CdPortOpt ++ EnvPortOpt};
                ShellBin when is_binary(ShellBin) ->
                    FullCmd = join_shell_cmd(CmdBin, CmdArgs),
                    {ok, {shell, ?H:to_str(ShellBin), ?H:to_str(FullCmd)}, CdPortOpt ++ EnvPortOpt}
            end
    end.

build_sh_wrapper({exec, ExePath, ArgStrs}, ErrFile, undefined) ->
    Script = "exec 2>\"$1\"; shift; exec \"$@\"",
    {undefined, ["-c", Script, "sunbeam_cp", ErrFile, ExePath | ArgStrs]};
build_sh_wrapper({exec, ExePath, ArgStrs}, ErrFile, InputBin) ->
    InFile = make_temp_file("in"),
    ok = file:write_file(InFile, InputBin),
    Script = "exec <\"$1\" 2>\"$2\"; shift 2; exec \"$@\"",
    {InFile, ["-c", Script, "sunbeam_cp", InFile, ErrFile, ExePath | ArgStrs]};
build_sh_wrapper({shell, ShellExe, CmdStr}, ErrFile, undefined) ->
    Script = "err=\"$1\"; sh=\"$2\"; cmd=\"$3\"; exec 2>\"$err\"; exec \"$sh\" -c \"$cmd\"",
    {undefined, ["-c", Script, "sunbeam_cp", ErrFile, ShellExe, CmdStr]};
build_sh_wrapper({shell, ShellExe, CmdStr}, ErrFile, InputBin) ->
    InFile = make_temp_file("in"),
    ok = file:write_file(InFile, InputBin),
    Script = "in=\"$1\"; err=\"$2\"; sh=\"$3\"; cmd=\"$4\"; exec <\"$in\" 2>\"$err\"; exec \"$sh\" -c \"$cmd\"",
    {InFile, ["-c", Script, "sunbeam_cp", InFile, ErrFile, ShellExe, CmdStr]}.

join_shell_cmd(CmdBin, []) ->
    CmdBin;
join_shell_cmd(CmdBin, CmdArgs) ->
    iolist_to_binary(lists:join(<<" ">>, [CmdBin | CmdArgs])).

resolve_executable(CmdStr, EnvOpt) ->
    case lists:member($/, CmdStr) of
        true ->
            case file:read_file_info(CmdStr) of
                {ok, _} -> {ok, CmdStr};
                _ -> error
            end;
        false ->
            CustomPath = case EnvOpt of
                undefined -> false;
                EnvObj ->
                    case ?H:get(EnvObj, <<"PATH">>) of
                        undefined -> false;
                        P -> ?H:to_str(P)
                    end
            end,
            Found = case CustomPath of
                false -> os:find_executable(CmdStr);
                PathStr -> os:find_executable(CmdStr, PathStr)
            end,
            case Found of
                false -> error;
                Exe -> {ok, Exe}
            end
    end.

build_env_port_opt(undefined) ->
    %% Inherit live process.env (including JS mutations)
    ProcEnv = sunbeam_node_process:get_env_list(),
    ProcKeys = maps:from_list([{K, true} || {K, _} <- ProcEnv]),
    Unsets = [{K, false} || {K, _} <- os:env(), not maps:is_key(K, ProcKeys)],
    [{env, ProcEnv ++ Unsets}];
build_env_port_opt(EnvObj) ->
    Keys = ?H:obj_keys(EnvObj),
    Pairs = lists:filtermap(
        fun(K) ->
            case ?H:get(EnvObj, K) of
                undefined -> false;
                V -> {true, {?H:to_str(K), ?H:to_str(V)}}
            end
        end,
        Keys
    ),
    PairKeys = maps:from_list([{K, true} || {K, _} <- Pairs]),
    Unsets = [{K, false} || {K, _} <- os:env(), not maps:is_key(K, PairKeys)],
    [{env, Pairs ++ Unsets}].

parse_spawn_args(Args) ->
    CmdBin = assert_cmd_str(?H:arg(Args, 0)),
    case ?H:arg(Args, 1) of
        undefined ->
            {CmdBin, [], ?H:arg(Args, 2)};
        null ->
            {CmdBin, [], ?H:arg(Args, 2)};
        {ts_arr, _} = Arr ->
            CmdArgs = [?H:to_bin(E) || E <- ?H:arr_to_list(Arr)],
            {CmdBin, CmdArgs, ?H:arg(Args, 2)};
        Other ->
            {CmdBin, [], Other}
    end.

split_trailing_cb(Args) when is_list(Args), length(Args) > 0 ->
    Last = lists:last(Args),
    case ?H:is_callable(Last) of
        true -> {lists:droplast(Args), Last};
        false -> {Args, undefined}
    end;
split_trailing_cb(Args) ->
    {Args, undefined}.

parse_opts(OptsVal, Defaults) ->
    case ?H:is_nullish(OptsVal) of
        true -> Defaults;
        false ->
            Cwd = case ?H:get(OptsVal, <<"cwd">>) of
                undefined -> undefined;
                null -> undefined;
                C -> ?H:to_bin(C)
            end,
            Env = case ?H:get(OptsVal, <<"env">>) of
                undefined -> undefined;
                null -> undefined;
                E -> E
            end,
            Encoding = case ?H:get(OptsVal, <<"encoding">>) of
                undefined -> maps:get(encoding, Defaults, undefined);
                null -> undefined;
                Enc -> ?H:to_bin(Enc)
            end,
            Input = case ?H:get(OptsVal, <<"input">>) of
                undefined -> undefined;
                null -> undefined;
                In -> ?H:to_bytes(In)
            end,
            Shell = case ?H:get(OptsVal, <<"shell">>) of
                undefined -> maps:get(shell, Defaults, false);
                true -> true;
                false -> false;
                S when is_binary(S), S =/= <<>> -> S;
                _ -> maps:get(shell, Defaults, false)
            end,
            Timeout = case ?H:get(OptsVal, <<"timeout">>) of
                T when is_integer(T), T > 0 -> T;
                T when is_float(T), T > 0 -> trunc(T);
                _ -> infinity
            end,
            #{
                cwd => Cwd,
                env => Env,
                encoding => Encoding,
                input => Input,
                shell => Shell,
                timeout => Timeout
            }
    end.

assert_cmd_str(B) when is_binary(B), B =/= <<>> -> B;
assert_cmd_str(_) ->
    ?H:throw_type_error(<<"The \"file\" argument must be of type non-empty string">>).

format_output(Bin, undefined) ->
    ?H:from_bytes(Bin);
format_output(Bin, Enc) ->
    case string:lowercase(Enc) of
        <<"buffer">> -> ?H:from_bytes(Bin);
        _ -> ?H:from_bytes(Bin, Enc)
    end.

make_temp_file(Kind) ->
    TmpDir = case os:getenv("TMPDIR") of
        false -> "/tmp";
        "" -> "/tmp";
        D -> D
    end,
    Uniq = erlang:unique_integer([positive]),
    PidStr = os:getpid(),
    lists:flatten(io_lib:format("~s/sunbeam_cp_~s_~s_~p.tmp", [TmpDir, Kind, PidStr, Uniq])).

read_file_silent(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> Bin;
        _ -> <<>>
    end.

kill_os_pid(OsPid, _Sig) when not is_integer(OsPid); OsPid =< 0 ->
    ok;
kill_os_pid(OsPid, SigStr) ->
    _ = os:cmd(lists:flatten(io_lib:format("kill -s ~s ~p 2>/dev/null", [SigStr, OsPid]))),
    ok.

normalize_sig_bin(N) when is_integer(N) ->
    case N of
        2 -> <<"SIGINT">>;
        9 -> <<"SIGKILL">>;
        15 -> <<"SIGTERM">>;
        _ -> <<"SIGTERM">>
    end;
normalize_sig_bin(<<"SIG", _/binary>> = B) -> B;
normalize_sig_bin(B) when is_binary(B) -> <<"SIG", B/binary>>;
normalize_sig_bin(_) -> <<"SIGTERM">>.

sig_to_kill_arg(N) when is_integer(N) -> integer_to_list(N);
sig_to_kill_arg(<<"SIG", Rest/binary>>) -> binary_to_list(Rest);
sig_to_kill_arg(B) when is_binary(B) -> binary_to_list(B);
sig_to_kill_arg(_) -> "TERM".
