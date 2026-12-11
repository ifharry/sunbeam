%%%-------------------------------------------------------------------
%%% @doc Node.js `process` singleton object and `node:process` module.
%%% Backed by Erlang/OTP VM primitives, EventEmitter, and Streams.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_process).

-export([
    exports/0,
    process_object/0,
    get_env/1,
    set_env/2,
    get_env_list/0
]).

-define(H, sunbeam_node_helpers).
-define(EV, sunbeam_node_events).
-define(ST, sunbeam_node_stream).

%%====================================================================
%% Module & Singleton Entrypoints
%%====================================================================

exports() ->
    Proc = process_object(),
    ?H:set_default(Proc, Proc),
    Proc.

process_object() ->
    case ?H:state_get(process_singleton) of
        undefined ->
            Proc = build_process_object(),
            ?H:state_put(process_singleton, Proc),
            Proc;
        Cached ->
            Cached
    end.

%%====================================================================
%% Environment Helpers
%%====================================================================

get_env(KeyBin) ->
    KeyStr = ?H:to_str(KeyBin),
    Proc = process_object(),
    EnvObj = ?H:get(Proc, <<"env">>),
    case ?H:get(EnvObj, ?H:to_bin(KeyBin)) of
        undefined ->
            case os:getenv(KeyStr) of
                false -> undefined;
                Val -> unicode:characters_to_binary(Val, utf8)
            end;
        Val ->
            Val
    end.

set_env(KeyBin, Val) ->
    Key = ?H:to_bin(KeyBin),
    KeyStr = ?H:to_str(Key),
    Proc = process_object(),
    EnvObj = ?H:get(Proc, <<"env">>),
    case Val of
        undefined ->
            ?H:del(EnvObj, Key),
            os:unsetenv(KeyStr),
            undefined;
        _ ->
            ValBin = ?H:to_bin(Val),
            ?H:set(EnvObj, Key, ValBin),
            os:putenv(KeyStr, ?H:to_str(ValBin)),
            ValBin
    end.

%% Returns current process.env as [{KeyStr, ValStr}] for child_process
get_env_list() ->
    case ?H:state_get(process_singleton) of
        undefined ->
            os:env();
        Proc ->
            EnvObj = ?H:get(Proc, <<"env">>),
            Keys = ?H:obj_keys(EnvObj),
            lists:filtermap(
                fun(K) ->
                    case ?H:get(EnvObj, K) of
                        undefined -> false;
                        V -> {true, {?H:to_str(K), ?H:to_str(V)}}
                    end
                end,
                Keys
            )
    end.

%%====================================================================
%% Process Object Construction
%%====================================================================

build_process_object() ->
    StartNs = erlang:monotonic_time(nanosecond),
    ?H:state_put(process_start_ns, StartNs),
    ?H:state_put(process_umask, 8#0022),

    EE = ?EV:event_emitter_ctor(),
    ProcessCtor = ?H:ctor(<<"process">>, fun(This, _Args) -> This end, EE),
    ProcessProto = ?H:get(ProcessCtor, <<"prototype">>),
    Proc = sunbeam_js:new_object_with_proto(ProcessProto),
    ?EV:init_emitter(Proc),

    %% argv / argv0 / execPath / execArgv
    ExecPath = find_exec_path(),
    PlainArgs = collect_argv(ExecPath),
    Argv0 = case PlainArgs of
        [First | _] -> First;
        [] -> <<"sunbeam">>
    end,
    ?H:set(Proc, <<"argv">>, ?H:list_to_arr(PlainArgs)),
    ?H:set(Proc, <<"argv0">>, Argv0),
    ?H:set(Proc, <<"execPath">>, ExecPath),
    ?H:set(Proc, <<"execArgv">>, ?H:list_to_arr([])),

    %% env object populated from os:env()
    EnvObj = build_env_object(),
    ?H:set(Proc, <<"env">>, EnvObj),

    %% Identifiers & system metadata
    Pid = try list_to_integer(os:getpid()) catch _:_ -> 0 end,
    Ppid = read_ppid(),
    OtpRel = unicode:characters_to_binary(erlang:system_info(otp_release), utf8),
    ErtsVsn = unicode:characters_to_binary(erlang:system_info(version), utf8),
    Versions = ?H:new_obj([
        {<<"node">>, <<"22.0.0">>},
        {<<"v8">>, <<"12.4.254.20">>},
        {<<"beam">>, ErtsVsn},
        {<<"otp">>, OtpRel},
        {<<"sunbeam">>, <<"0.1.0">>},
        {<<"uv">>, <<"1.48.0">>},
        {<<"zlib">>, <<"1.3.0">>},
        {<<"openssl">>, <<"3.0.0">>}
    ]),
    Release = ?H:new_obj([
        {<<"name">>, <<"node">>}
    ]),

    ?H:set(Proc, <<"pid">>, Pid),
    ?H:set(Proc, <<"ppid">>, Ppid),
    ?H:set(Proc, <<"platform">>, sunbeam_node_os:platform_bin()),
    ?H:set(Proc, <<"arch">>, sunbeam_node_os:arch_bin()),
    ?H:set(Proc, <<"version">>, <<"v22.0.0">>),
    ?H:set(Proc, <<"versions">>, Versions),
    ?H:set(Proc, <<"release">>, Release),
    ?H:set(Proc, <<"title">>, <<"sunbeam">>),
    ?H:set(Proc, <<"exitCode">>, undefined),
    ?H:set(Proc, <<"config">>, ?H:new_obj([{<<"variables">>, ?H:new_obj([
        {<<"node_module_version">>, 137}
    ])}])),
    ?H:set(Proc, <<"features">>, ?H:new_obj([
        {<<"inspector">>, false},
        {<<"debug">>, false},
        {<<"uv">>, false},
        {<<"ipv6">>, true},
        {<<"tls_alpn">>, true},
        {<<"tls_sni">>, true},
        {<<"tls_ocsp">>, false},
        {<<"tls">>, true}
    ])),

    %% cwd() / chdir(dir)
    ?H:set(Proc, <<"cwd">>, ?H:fn(fun(_, _) ->
        case file:get_cwd() of
            {ok, Dir} -> unicode:characters_to_binary(Dir, utf8);
            {error, Reason} -> ?H:throw_posix(Reason, <<"uv_cwd">>, undefined)
        end
    end, <<"cwd">>, 0)),

    ?H:set(Proc, <<"chdir">>, ?H:fn(fun(_, Args) ->
        DirVal = ?H:arg(Args, 0),
        case is_binary(DirVal) of
            false -> ?H:throw_type_error(<<"The \"directory\" argument must be of type string">>);
            true -> ok
        end,
        case file:set_cwd(?H:to_str(DirVal)) of
            ok -> undefined;
            {error, Reason} -> ?H:throw_posix(Reason, <<"chdir">>, DirVal)
        end
    end, <<"chdir">>, 1)),

    %% exit(code?)
    ?H:set(Proc, <<"exit">>, ?H:fn(fun(This, Args) ->
        Code = case ?H:arg(Args, 0) of
            undefined ->
                case ?H:get(This, <<"exitCode">>) of
                    undefined -> 0;
                    EC -> ?H:to_int(EC, 0)
                end;
            ArgCode ->
                ?H:to_int(ArgCode, 0)
        end,
        ?H:set(This, <<"exitCode">>, Code),
        try ?EV:emit(This, <<"exit">>, [Code]) catch _:_ -> ok end,
        halt(Code)
    end, <<"exit">>, 1)),

    ?H:set(Proc, <<"abort">>, ?H:fn(fun(_, _) ->
        halt(134)
    end, <<"abort">>, 0)),

    %% getBuiltinModule(id) — Node.js 22+ & Cloudflare Workers standard API
    ?H:set(Proc, <<"getBuiltinModule">>, ?H:fn(fun(_, Args) ->
        Id = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        case sunbeam_node_registry:is_builtin(Id) of
            true -> sunbeam_node_registry:import_node(Id);
            false -> undefined
        end
    end, <<"getBuiltinModule">>, 1)),

    %% hrtime(prev?) & hrtime.bigint()
    HrtimeFn = ?H:fn(fun(_, Args) ->
        NowNs = erlang:monotonic_time(nanosecond) - ?H:state_get(process_start_ns, 0),
        BaseNs = case ?H:arg(Args, 0) of
            undefined ->
                NowNs;
            Prev ->
                PrevSec = ?H:to_int(?H:get(Prev, 0), 0),
                PrevNs = ?H:to_int(?H:get(Prev, 1), 0),
                NowNs - (PrevSec * 1000000000 + PrevNs)
        end,
        Sec = BaseNs div 1000000000,
        RemNs = BaseNs rem 1000000000,
        ?H:list_to_arr([Sec, RemNs])
    end, <<"hrtime">>, 1),
    ?H:set(HrtimeFn, <<"bigint">>, ?H:fn(fun(_, _) ->
        Ns = erlang:monotonic_time(nanosecond) - ?H:state_get(process_start_ns, 0),
        {ts_bigint, Ns}
    end, <<"bigint">>, 0)),
    ?H:set(Proc, <<"hrtime">>, HrtimeFn),

    %% uptime()
    ?H:set(Proc, <<"uptime">>, ?H:fn(fun(_, _) ->
        NowNs = erlang:monotonic_time(nanosecond),
        Start = ?H:state_get(process_start_ns, NowNs),
        (NowNs - Start) / 1000000000.0
    end, <<"uptime">>, 0)),

    %% memoryUsage() & memoryUsage.rss()
    MemUsageFn = ?H:fn(fun(_, _) ->
        Mem = erlang:memory(),
        Total = proplists:get_value(total, Mem, 0),
        Procs = proplists:get_value(processes, Mem, 0),
        ProcsUsed = proplists:get_value(processes_used, Mem, 0),
        Bin = proplists:get_value(binary, Mem, 0),
        Ets = proplists:get_value(ets, Mem, 0),
        ?H:new_obj([
            {<<"rss">>, Total},
            {<<"heapTotal">>, Procs + Ets},
            {<<"heapUsed">>, ProcsUsed + Ets},
            {<<"external">>, Bin},
            {<<"arrayBuffers">>, Bin}
        ])
    end, <<"memoryUsage">>, 0),
    ?H:set(MemUsageFn, <<"rss">>, ?H:fn(fun(_, _) ->
        erlang:memory(total)
    end, <<"rss">>, 0)),
    ?H:set(Proc, <<"memoryUsage">>, MemUsageFn),

    %% cpuUsage(previousValue?)
    ?H:set(Proc, <<"cpuUsage">>, ?H:fn(fun(_, Args) ->
        {RuntimeMs, _} = erlang:statistics(runtime),
        UserUs = RuntimeMs * 1000,
        SysUs = 0,
        case ?H:arg(Args, 0) of
            undefined ->
                ?H:new_obj([{<<"user">>, UserUs}, {<<"system">>, SysUs}]);
            Prev ->
                PrevUser = ?H:to_int(?H:get(Prev, <<"user">>), 0),
                PrevSys = ?H:to_int(?H:get(Prev, <<"system">>), 0),
                ?H:new_obj([
                    {<<"user">>, max(0, UserUs - PrevUser)},
                    {<<"system">>, max(0, SysUs - PrevSys)}
                ])
        end
    end, <<"cpuUsage">>, 1)),

    %% nextTick(cb, ...args)
    ?H:set(Proc, <<"nextTick">>, ?H:fn(fun(_, Args) ->
        Cb = ?H:arg(Args, 0),
        case ?H:is_callable(Cb) of
            false -> ?H:throw_type_error(<<"Callback must be a function">>);
            true -> ok
        end,
        CbArgs = case Args of
            [_ | Rest] -> Rest;
            [] -> []
        end,
        ?H:next_tick(fun() ->
            ?H:call(Cb, undefined, CbArgs)
        end),
        undefined
    end, <<"nextTick">>, 1)),

    %% kill(pid, signal?)
    ?H:set(Proc, <<"kill">>, ?H:fn(fun(_, Args) ->
        TargetPid = ?H:to_int(?H:arg(Args, 0), -1),
        SigArg = ?H:arg(Args, 1, <<"SIGTERM">>),
        do_kill(TargetPid, SigArg)
    end, <<"kill">>, 2)),

    %% umask(mask?)
    ?H:set(Proc, <<"umask">>, ?H:fn(fun(_, Args) ->
        OldMask = ?H:state_get(process_umask, 8#0022),
        case ?H:arg(Args, 0) of
            undefined -> OldMask;
            NewVal ->
                NewMask = parse_umask(NewVal, OldMask),
                ?H:state_put(process_umask, NewMask),
                OldMask
        end
    end, <<"umask">>, 1)),

    %% emitWarning(warning, type?, code?)
    ?H:set(Proc, <<"emitWarning">>, ?H:fn(fun(This, Args) ->
        WarnVal = ?H:arg(Args, 0, <<"Warning">>),
        TypeVal = ?H:arg(Args, 1, <<"Warning">>),
        CodeVal = ?H:arg(Args, 2, undefined),
        {ErrObj, TypeBin, MsgBin} = case WarnVal of
            {ts_err, _} ->
                T = ?H:to_bin(?H:get(WarnVal, <<"name">>, <<"Warning">>)),
                M = ?H:to_bin(?H:get(WarnVal, <<"message">>, <<>>)),
                {WarnVal, T, M};
            _ ->
                M = ?H:to_bin(WarnVal),
                T = case ?H:is_nullish(TypeVal) of
                    true -> <<"Warning">>;
                    false ->
                        case is_binary(TypeVal) of
                            true -> TypeVal;
                            false -> ?H:to_bin(?H:get(TypeVal, <<"type">>, <<"Warning">>))
                        end
                end,
                E = ?H:make_error(T, M),
                case ?H:is_nullish(CodeVal) of
                    false -> ?H:set(E, <<"code">>, ?H:to_bin(CodeVal));
                    true -> ok
                end,
                {E, T, M}
        end,
        write_io_bytes(standard_error, <<"(sunbeam:", (integer_to_binary(Pid))/binary, ") ", TypeBin/binary, ": ", MsgBin/binary, "\n">>),
        ?EV:emit(This, <<"warning">>, [ErrObj]),
        undefined
    end, <<"emitWarning">>, 3)),

    %% get_env / set_env helpers (convenience + live os:putenv sync)
    ?H:set(Proc, <<"get_env">>, ?H:fn(fun(_, Args) ->
        get_env(?H:arg(Args, 0, <<>>))
    end, <<"get_env">>, 1)),
    ?H:set(Proc, <<"set_env">>, ?H:fn(fun(_, Args) ->
        set_env(?H:arg(Args, 0, <<>>), ?H:arg(Args, 1))
    end, <<"set_env">>, 2)),

    %% stdio streams
    ?H:set(Proc, <<"stdout">>, make_std_writable(standard_io, 1)),
    ?H:set(Proc, <<"stderr">>, make_std_writable(standard_error, 2)),
    ?H:set(Proc, <<"stdin">>, make_stdin_readable()),

    Proc.

%%====================================================================
%% Stdio Streams
%%====================================================================

make_std_writable(IoDev, Fd) ->
    Stream = ?ST:new_writable(#{
        write => fun(Chunk, Enc, DoneCb) ->
            Bytes = ?H:to_bytes(Chunk, Enc),
            write_io_bytes(IoDev, Bytes),
            ?H:call(DoneCb, undefined, [])
        end,
        final => fun(DoneCb) ->
            ?H:call(DoneCb, undefined, [])
        end
    }),
    ?H:set(Stream, <<"fd">>, Fd),
    ?H:set(Stream, <<"isTTY">>, is_tty()),
    ?H:set(Stream, <<"columns">>, get_tty_columns()),
    ?H:set(Stream, <<"rows">>, get_tty_rows()),
    ?H:set(Stream, <<"getColorDepth">>, ?H:fn(fun(_, _) -> 8 end, <<"getColorDepth">>, 0)),
    ?H:set(Stream, <<"hasColors">>, ?H:fn(fun(_, _) -> is_tty() end, <<"hasColors">>, 0)),
    ?H:set(Stream, <<"clearLine">>, ?H:fn(fun(_, _) -> true end, <<"clearLine">>, 1)),
    ?H:set(Stream, <<"cursorTo">>, ?H:fn(fun(_, _) -> true end, <<"cursorTo">>, 2)),
    Stream.

make_stdin_readable() ->
    Stream = ?ST:new_readable(#{
        read => fun(Self) ->
            case io:get_chars(standard_io, "", 4096) of
                eof ->
                    ?H:call_method(Self, <<"push">>, [null]);
                {error, _} ->
                    ?H:call_method(Self, <<"push">>, [null]);
                Data when is_list(Data) ->
                    ?H:call_method(Self, <<"push">>, [?H:from_bytes(unicode:characters_to_binary(Data, utf8))]);
                Data when is_binary(Data) ->
                    ?H:call_method(Self, <<"push">>, [?H:from_bytes(Data)])
            end
        end
    }),
    ?H:set(Stream, <<"fd">>, 0),
    ?H:set(Stream, <<"isTTY">>, is_tty()),
    ?H:set(Stream, <<"setRawMode">>, ?H:fn(fun(This, _Args) -> This end, <<"setRawMode">>, 1)),
    Stream.

write_io_bytes(IoDev, Bytes) when is_binary(Bytes) ->
    try
        io:put_chars(IoDev, Bytes)
    catch
        _:_ ->
            try io:put_chars(IoDev, binary_to_list(Bytes))
            catch _:_ -> ok
            end
    end.

is_tty() ->
    case io:columns() of
        {ok, _} -> true;
        _ -> false
    end.

get_tty_columns() ->
    case io:columns() of
        {ok, C} -> C;
        _ -> 80
    end.

get_tty_rows() ->
    case io:rows() of
        {ok, R} -> R;
        _ -> 24
    end.

%%====================================================================
%% Helpers
%%====================================================================

build_env_object() ->
    Pairs = lists:map(
        fun({K, V}) ->
            {unicode:characters_to_binary(K, utf8), unicode:characters_to_binary(V, utf8)}
        end,
        os:env()
    ),
    ?H:new_obj(Pairs).

find_exec_path() ->
    case os:find_executable("erl") of
        false -> <<"sunbeam">>;
        Path -> unicode:characters_to_binary(Path, utf8)
    end.

collect_argv(ExecPath) ->
    case application:get_env(sunbeam, argv) of
        {ok, ArgList} when is_list(ArgList) ->
            [?H:to_bin(A) || A <- ArgList];
        _ ->
            Plain = [unicode:characters_to_binary(A, utf8) || A <- init:get_plain_arguments()],
            case Plain of
                [] -> [ExecPath, <<"sunbeam">>];
                _ -> [ExecPath | Plain]
            end
    end.

read_ppid() ->
    case file:read_file("/proc/self/status") of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            find_ppid(Lines);
        _ ->
            0
    end.

find_ppid([]) -> 0;
find_ppid([<<"PPid:", Rest/binary>> | _]) ->
    try binary_to_integer(string:trim(Rest))
    catch _:_ -> 0
    end;
find_ppid([_ | Rest]) ->
    find_ppid(Rest).

parse_umask(Val, _Default) when is_integer(Val) ->
    Val band 8#777;
parse_umask(Val, Default) when is_binary(Val) ->
    try list_to_integer(binary_to_list(string:trim(Val)), 8) band 8#777
    catch _:_ -> Default
    end;
parse_umask(_, Default) ->
    Default.

do_kill(TargetPid, _SigArg) when TargetPid =< 0 ->
    ?H:throw_posix(esrch, <<"kill">>, undefined);
do_kill(TargetPid, SigArg) ->
    SelfPid = try list_to_integer(os:getpid()) catch _:_ -> -1 end,
    SigStr = format_signal(SigArg),
    case {TargetPid =:= SelfPid, SigStr} of
        {true, "0"} ->
            true;
        {true, S} when S =:= "KILL"; S =:= "9"; S =:= "TERM"; S =:= "15"; S =:= "INT"; S =:= "2" ->
            halt(128 + signal_num(S));
        _ ->
            Cmd = lists:flatten(io_lib:format("kill -s ~s ~p 2>/dev/null; echo $?", [SigStr, TargetPid])),
            Out = string:trim(os:cmd(Cmd)),
            case Out of
                "0" -> true;
                _ -> ?H:throw_posix(esrch, <<"kill">>, undefined)
            end
    end.

format_signal(0) -> "0";
format_signal(N) when is_integer(N) -> integer_to_list(N);
format_signal(<<"SIG", Rest/binary>>) -> binary_to_list(Rest);
format_signal(Bin) when is_binary(Bin) -> binary_to_list(Bin);
format_signal(_) -> "TERM".

signal_num("INT") -> 2;
signal_num("2") -> 2;
signal_num("KILL") -> 9;
signal_num("9") -> 9;
signal_num("TERM") -> 15;
signal_num("15") -> 15;
signal_num(_) -> 15.
