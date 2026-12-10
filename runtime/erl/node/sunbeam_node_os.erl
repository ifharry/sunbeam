%%%-------------------------------------------------------------------
%%% @doc Node.js `os` stdlib module backed by Erlang/OTP and /proc.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_os).

-export([
    exports/0,
    platform_bin/0,
    arch_bin/0
]).

-define(H, sunbeam_node_helpers).

%%====================================================================
%% Module Exports
%%====================================================================

exports() ->
    case ?H:state_get(mod_os) of
        undefined ->
            Eol = case os:type() of
                {win32, _} -> <<"\r\n">>;
                _ -> <<"\n">>
            end,
            DevNull = case os:type() of
                {win32, _} -> <<"\\\\.\\nul">>;
                _ -> <<"/dev/null">>
            end,
            Mod = ?H:make_module([
                {<<"devNull">>, DevNull},
                {<<"constants">>, build_constants()},
                {<<"platform">>, prim_fn(fun platform_bin/0, <<"platform">>)},
                {<<"arch">>, prim_fn(fun arch_bin/0, <<"arch">>)},
                {<<"machine">>, prim_fn(fun machine_bin/0, <<"machine">>)},
                {<<"type">>, prim_fn(fun type_bin/0, <<"type">>)},
                {<<"release">>, prim_fn(fun release_bin/0, <<"release">>)},
                {<<"version">>, prim_fn(fun version_bin/0, <<"version">>)},
                {<<"hostname">>, prim_fn(fun hostname_bin/0, <<"hostname">>)},
                {<<"homedir">>, prim_fn(fun homedir_bin/0, <<"homedir">>)},
                {<<"tmpdir">>, prim_fn(fun tmpdir_bin/0, <<"tmpdir">>)},
                {<<"cpus">>, ?H:fn(fun(_, _) -> cpus_arr() end, <<"cpus">>, 0)},
                {<<"availableParallelism">>, prim_fn(fun logical_cpus/0, <<"availableParallelism">>)},
                {<<"totalmem">>, prim_fn(fun totalmem_int/0, <<"totalmem">>)},
                {<<"freemem">>, prim_fn(fun freemem_int/0, <<"freemem">>)},
                {<<"uptime">>, prim_fn(fun uptime_num/0, <<"uptime">>)},
                {<<"loadavg">>, ?H:fn(fun(_, _) -> ?H:list_to_arr(loadavg_list()) end, <<"loadavg">>, 0)},
                {<<"networkInterfaces">>, ?H:fn(fun(_, _) -> network_interfaces_obj() end, <<"networkInterfaces">>, 0)},
                {<<"userInfo">>, ?H:fn(fun(_, Args) -> user_info_obj(?H:arg(Args, 0)) end, <<"userInfo">>, 1)},
                {<<"endianness">>, prim_fn(fun endianness_bin/0, <<"endianness">>)},
                {<<"getPriority">>, ?H:fn(fun(_, Args) -> do_get_priority(Args) end, <<"getPriority">>, 1)},
                {<<"setPriority">>, ?H:fn(fun(_, Args) -> do_set_priority(Args) end, <<"setPriority">>, 2)}
            ]),
            sunbeam_js:define_property(Mod, <<"EOL">>, #{
                get => ?H:fn(fun(_, _) -> Eol end, <<"get EOL">>, 0),
                set => ?H:fn(fun(_, _) ->
                    ?H:throw_type_error(<<"Cannot assign to read only property 'EOL' of object '#<Object>'">>)
                end, <<"set EOL">>, 1),
                enumerable => true,
                configurable => true
            }),
            ?H:state_put(mod_os, Mod),
            Mod;
        Cached ->
            Cached
    end.

prim_fn(Fun0, Name) ->
    Fn = ?H:fn(fun(_, _) -> Fun0() end, Name, 0),
    ToPrimSym = sunbeam_builtins:well_known_symbol(to_primitive),
    sunbeam_js:define_property(Fn, ToPrimSym, #{
        value => Fn,
        writable => true,
        enumerable => false,
        configurable => true
    }),
    Fn.

norm_priority_pid(Pid) ->
    SelfPid = try list_to_integer(os:getpid()) catch _:_ -> 0 end,
    if
        Pid =:= 0; Pid =:= SelfPid -> 0;
        true -> Pid
    end.

do_get_priority(Args) ->
    Pid = case ?H:arg(Args, 0) of
        undefined -> 0;
        P -> ?H:to_int(P, 0)
    end,
    ?H:state_get({os_priority, norm_priority_pid(Pid)}, 0).

do_set_priority(Args) ->
    {Pid, Prio} = case Args of
        [P] -> {0, ?H:to_int(P, 0)};
        [PidArg, P | _] -> {?H:to_int(PidArg, 0), ?H:to_int(P, 0)};
        [] -> {0, 0}
    end,
    ?H:state_put({os_priority, norm_priority_pid(Pid)}, Prio),
    undefined.

%%====================================================================
%% System Info Helpers
%%====================================================================

platform_bin() ->
    case os:type() of
        {unix, linux} -> <<"linux">>;
        {unix, darwin} -> <<"darwin">>;
        {unix, freebsd} -> <<"freebsd">>;
        {unix, openbsd} -> <<"openbsd">>;
        {unix, netbsd} -> <<"netbsd">>;
        {unix, sunos} -> <<"sunos">>;
        {unix, aix} -> <<"aix">>;
        {unix, Other} -> atom_to_binary(Other, utf8);
        {win32, _} -> <<"win32">>
    end.

arch_bin() ->
    ArchStr = string:lowercase(erlang:system_info(system_architecture)),
    case find_any(ArchStr, ["x86_64", "amd64"]) of
        true -> <<"x64">>;
        false ->
            case find_any(ArchStr, ["aarch64", "arm64"]) of
                true -> <<"arm64">>;
                false ->
                    case find_any(ArchStr, ["riscv64"]) of
                        true -> <<"riscv64">>;
                        false ->
                            case find_any(ArchStr, ["ppc64le", "powerpc64le"]) of
                                true -> <<"ppc64">>;
                                false ->
                                    case find_any(ArchStr, ["s390x"]) of
                                        true -> <<"s390x">>;
                                        false ->
                                            case find_any(ArchStr, ["arm"]) of
                                                true -> <<"arm">>;
                                                false ->
                                                    case find_any(ArchStr, ["i386", "i486", "i586", "i686", "x86"]) of
                                                        true -> <<"ia32">>;
                                                        false -> <<"x64">>
                                                    end
                                            end
                                    end
                            end
                    end
            end
    end.

machine_bin() ->
    ArchStr = string:lowercase(erlang:system_info(system_architecture)),
    case string:split(ArchStr, "-") of
        [First | _] when First =/= "" ->
            unicode:characters_to_binary(First, utf8);
        _ ->
            case arch_bin() of
                <<"x64">> -> <<"x86_64">>;
                Other -> Other
            end
    end.

type_bin() ->
    case os:type() of
        {unix, linux} -> <<"Linux">>;
        {unix, darwin} -> <<"Darwin">>;
        {unix, freebsd} -> <<"FreeBSD">>;
        {unix, openbsd} -> <<"OpenBSD">>;
        {unix, netbsd} -> <<"NetBSD">>;
        {unix, sunos} -> <<"SunOS">>;
        {unix, aix} -> <<"AIX">>;
        {unix, Other} -> atom_to_binary(Other, utf8);
        {win32, _} -> <<"Windows_NT">>
    end.

release_bin() ->
    case read_trimmed_file("/proc/sys/kernel/osrelease") of
        {ok, Bin} when Bin =/= <<>> ->
            Bin;
        _ ->
            case os:version() of
                {Maj, Min, Rel} ->
                    iolist_to_binary(io_lib:format("~p.~p.~p", [Maj, Min, Rel]));
                Str when is_list(Str) ->
                    unicode:characters_to_binary(Str, utf8);
                _ ->
                    <<"0.0.0">>
            end
    end.

version_bin() ->
    case read_trimmed_file("/proc/sys/kernel/version") of
        {ok, Bin} when Bin =/= <<>> ->
            Bin;
        _ ->
            unicode:characters_to_binary(string:trim(erlang:system_info(system_version)), utf8)
    end.

hostname_bin() ->
    case inet:gethostname() of
        {ok, Host} -> unicode:characters_to_binary(Host, utf8);
        _ -> <<"localhost">>
    end.

homedir_bin() ->
    EnvKey = case os:type() of
        {win32, _} -> <<"USERPROFILE">>;
        _ -> <<"HOME">>
    end,
    case read_proc_env_bin(EnvKey) of
        {ok, Val} when Val =/= <<>> ->
            Val;
        _ ->
            case init:get_argument(home) of
                {ok, [[H | _] | _]} when is_list(H) -> unicode:characters_to_binary(H, utf8);
                {ok, [H | _]} when is_list(H) -> unicode:characters_to_binary(H, utf8);
                _ -> <<"/">>
            end
    end.

tmpdir_bin() ->
    Keys = case os:type() of
        {win32, _} -> [<<"TEMP">>, <<"TMP">>];
        _ -> [<<"TMPDIR">>, <<"TMP">>, <<"TEMP">>]
    end,
    case first_proc_env_bin(Keys) of
        {ok, Bin} ->
            strip_trailing_sep_nonroot(Bin);
        error ->
            case os:type() of
                {win32, _} ->
                    Root = case first_proc_env_bin([<<"SystemRoot">>, <<"windir">>]) of
                        {ok, R} -> R;
                        error -> <<"C:\\Windows">>
                    end,
                    <<Root/binary, "\\temp">>;
                _ -> <<"/tmp">>
            end
    end.

read_proc_env_bin(KeyBin) ->
    Proc = sunbeam_node_process:process_object(),
    EnvObj = ?H:get(Proc, <<"env">>),
    case ?H:get(EnvObj, KeyBin) of
        undefined -> error;
        null -> error;
        Val -> {ok, ?H:to_bin(Val)}
    end.

first_proc_env_bin([]) -> error;
first_proc_env_bin([K | Rest]) ->
    case read_proc_env_bin(K) of
        {ok, <<>>} -> first_proc_env_bin(Rest);
        {ok, Bin} -> {ok, Bin};
        error -> first_proc_env_bin(Rest)
    end.

endianness_bin() ->
    case <<1:16/native>> of
        <<1, 0>> -> <<"LE">>;
        <<0, 1>> -> <<"BE">>
    end.

logical_cpus() ->
    case erlang:system_info(logical_processors_available) of
        N when is_integer(N), N > 0 -> N;
        _ ->
            case erlang:system_info(schedulers_online) of
                S when is_integer(S), S > 0 -> S;
                _ -> 1
            end
    end.

cpus_arr() ->
    N = logical_cpus(),
    {Model, Speed} = read_cpu_model_speed(),
    {TotalRuntime, _} = erlang:statistics(runtime),
    {WallClock, _} = erlang:statistics(wall_clock),
    UserTime = TotalRuntime div max(1, N),
    IdleTime = max(0, WallClock - UserTime),
    Items = [
        ?H:new_obj([
            {<<"model">>, Model},
            {<<"speed">>, Speed},
            {<<"times">>, ?H:new_obj([
                {<<"user">>, UserTime},
                {<<"nice">>, 0},
                {<<"sys">>, 0},
                {<<"idle">>, IdleTime},
                {<<"irq">>, 0}
            ])}
        ])
        || _ <- lists:seq(1, N)
    ],
    ?H:list_to_arr(Items).

read_cpu_model_speed() ->
    case file:read_file("/proc/cpuinfo") of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            Model = find_cpuinfo_field(Lines, <<"model name">>, <<"BEAM Virtual CPU">>),
            SpeedBin = find_cpuinfo_field(Lines, <<"cpu MHz">>, <<"2400">>),
            Speed = case parse_float_or_int(SpeedBin) of
                {ok, Num} -> trunc(Num);
                error -> 2400
            end,
            {Model, Speed};
        _ ->
            {<<"BEAM Virtual CPU">>, 2400}
    end.

find_cpuinfo_field([], _Key, Default) ->
    Default;
find_cpuinfo_field([Line | Rest], Key, Default) ->
    case binary:split(Line, <<":">>) of
        [K, V] ->
            case string:trim(K) =:= Key of
                true -> string:trim(V);
                false -> find_cpuinfo_field(Rest, Key, Default)
            end;
        _ ->
            find_cpuinfo_field(Rest, Key, Default)
    end.

totalmem_int() ->
    case parse_proc_meminfo(<<"MemTotal:">>) of
        {ok, Bytes} -> Bytes;
        error -> 8 * 1024 * 1024 * 1024
    end.

freemem_int() ->
    case parse_proc_meminfo(<<"MemAvailable:">>) of
        {ok, Bytes} -> Bytes;
        error ->
            case parse_proc_meminfo(<<"MemFree:">>) of
                {ok, Bytes} -> Bytes;
                error -> totalmem_int() div 2
            end
    end.

parse_proc_meminfo(Prefix) ->
    case file:read_file("/proc/meminfo") of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            find_meminfo_kb(Lines, Prefix);
        _ ->
            error
    end.

find_meminfo_kb([], _Prefix) ->
    error;
find_meminfo_kb([Line | Rest], Prefix) ->
    PLen = byte_size(Prefix),
    case Line of
        <<Prefix:PLen/binary, Tail/binary>> ->
            Trimmed = string:trim(Tail),
            case binary:split(Trimmed, <<" ">>) of
                [NumBin | _] ->
                    case parse_int(NumBin) of
                        {ok, Kb} -> {ok, Kb * 1024};
                        error -> error
                    end;
                _ -> error
            end;
        _ ->
            find_meminfo_kb(Rest, Prefix)
    end.

uptime_num() ->
    case read_trimmed_file("/proc/uptime") of
        {ok, Bin} ->
            case binary:split(Bin, <<" ">>) of
                [SecBin | _] ->
                    case parse_float_or_int(SecBin) of
                        {ok, Sec} -> Sec;
                        error -> fallback_uptime()
                    end;
                _ -> fallback_uptime()
            end;
        _ ->
            fallback_uptime()
    end.

fallback_uptime() ->
    {WallMs, _} = erlang:statistics(wall_clock),
    WallMs / 1000.0.

loadavg_list() ->
    case read_trimmed_file("/proc/loadavg") of
        {ok, Bin} ->
            case binary:split(Bin, <<" ">>, [global, trim_all]) of
                [L1, L2, L3 | _] ->
                    [
                        to_float_default(L1, 0.0),
                        to_float_default(L2, 0.0),
                        to_float_default(L3, 0.0)
                    ];
                _ -> [0.0, 0.0, 0.0]
            end;
        _ ->
            [0.0, 0.0, 0.0]
    end.

%%====================================================================
%% Network Interfaces (inet:getifaddrs/0)
%%====================================================================

network_interfaces_obj() ->
    case inet:getifaddrs() of
        {ok, IfList} ->
            Pairs = lists:foldr(
                fun({IfName, Opts}, Acc) ->
                    IfBin = unicode:characters_to_binary(IfName, utf8),
                    Flags = proplists:get_value(flags, Opts, []),
                    Internal = lists:member(loopback, Flags),
                    HwAddr = proplists:get_value(hwaddr, Opts, [0, 0, 0, 0, 0, 0]),
                    MacBin = format_mac(HwAddr),
                    Entries = extract_if_addrs(Opts, Internal, MacBin, []),
                    case Entries of
                        [] -> Acc;
                        _ -> [{IfBin, ?H:list_to_arr(Entries)} | Acc]
                    end
                end,
                [],
                IfList
            ),
            ?H:new_obj(Pairs);
        _ ->
            ?H:new_obj()
    end.

extract_if_addrs([], _Internal, _Mac, Acc) ->
    lists:reverse(Acc);
extract_if_addrs([{addr, Addr} | Rest], Internal, Mac, Acc) ->
    Netmask = find_next_netmask(Rest),
    case make_addr_obj(Addr, Netmask, Internal, Mac) of
        {ok, Obj} -> extract_if_addrs(Rest, Internal, Mac, [Obj | Acc]);
        skip -> extract_if_addrs(Rest, Internal, Mac, Acc)
    end;
extract_if_addrs([_ | Rest], Internal, Mac, Acc) ->
    extract_if_addrs(Rest, Internal, Mac, Acc).

find_next_netmask([]) -> undefined;
find_next_netmask([{addr, _} | _]) -> undefined;
find_next_netmask([{netmask, Mask} | _]) -> Mask;
find_next_netmask([_ | Rest]) -> find_next_netmask(Rest).

make_addr_obj({A, B, C, D} = Addr, Netmask, Internal, Mac) ->
    AddrStr = unicode:characters_to_binary(inet:ntoa(Addr), utf8),
    MaskTuple = case Netmask of
        {_, _, _, _} -> Netmask;
        _ -> {255, 255, 255, 0}
    end,
    MaskStr = unicode:characters_to_binary(inet:ntoa(MaskTuple), utf8),
    PrefixLen = ipv4_prefix_len(MaskTuple),
    Cidr = iolist_to_binary([AddrStr, <<"/">>, integer_to_binary(PrefixLen)]),
    IsLoopback = Internal orelse (A =:= 127),
    Obj = ?H:new_obj([
        {<<"address">>, AddrStr},
        {<<"netmask">>, MaskStr},
        {<<"family">>, <<"IPv4">>},
        {<<"mac">>, Mac},
        {<<"internal">>, IsLoopback},
        {<<"cidr">>, Cidr}
    ]),
    _ = {B, C, D},
    {ok, Obj};
make_addr_obj({_, _, _, _, _, _, _, _} = Addr, Netmask, Internal, Mac) ->
    AddrStr = unicode:characters_to_binary(inet:ntoa(Addr), utf8),
    MaskTuple = case Netmask of
        {_, _, _, _, _, _, _, _} -> Netmask;
        _ -> {65535, 65535, 65535, 65535, 0, 0, 0, 0}
    end,
    MaskStr = unicode:characters_to_binary(inet:ntoa(MaskTuple), utf8),
    PrefixLen = ipv6_prefix_len(MaskTuple),
    Cidr = iolist_to_binary([AddrStr, <<"/">>, integer_to_binary(PrefixLen)]),
    IsLoopback = Internal orelse (Addr =:= {0, 0, 0, 0, 0, 0, 0, 1}),
    Obj = ?H:new_obj([
        {<<"address">>, AddrStr},
        {<<"netmask">>, MaskStr},
        {<<"family">>, <<"IPv6">>},
        {<<"mac">>, Mac},
        {<<"internal">>, IsLoopback},
        {<<"scopeid">>, 0},
        {<<"cidr">>, Cidr}
    ]),
    {ok, Obj};
make_addr_obj(_, _, _, _) ->
    skip.

format_mac(Bytes) when is_list(Bytes), length(Bytes) >= 6 ->
    Parts = [io_lib:format("~2.16.0b", [B band 16#ff]) || B <- lists:sublist(Bytes, 6)],
    iolist_to_binary(lists:join(":", Parts));
format_mac(_) ->
    <<"00:00:00:00:00:00">>.

ipv4_prefix_len({A, B, C, D}) ->
    popcount_byte(A) + popcount_byte(B) + popcount_byte(C) + popcount_byte(D).

ipv6_prefix_len(Tuple) ->
    lists:sum([popcount_u16(W) || W <- tuple_to_list(Tuple)]).

popcount_byte(N) ->
    popcount_loop(N band 16#ff, 0).

popcount_u16(N) ->
    popcount_loop(N band 16#ffff, 0).

popcount_loop(0, Acc) -> Acc;
popcount_loop(N, Acc) -> popcount_loop(N band (N - 1), Acc + 1).

%%====================================================================
%% userInfo
%%====================================================================

user_info_obj(Opts) ->
    Enc = case ?H:is_nullish(Opts) of
        true -> <<"utf8">>;
        false ->
            case ?H:get(Opts, <<"encoding">>) of
                undefined -> <<"utf8">>;
                E -> string:lowercase(?H:to_bin(E))
            end
    end,
    UsernameBin = case first_env(["USER", "LOGNAME", "USERNAME"]) of
        {ok, U} -> unicode:characters_to_binary(U, utf8);
        error -> <<"unknown">>
    end,
    HomedirBin = homedir_bin(),
    ShellVal = case os:type() of
        {win32, _} -> null;
        _ ->
            case os:getenv("SHELL") of
                false -> <<"/bin/sh">>;
                S -> unicode:characters_to_binary(S, utf8)
            end
    end,
    {Uid, Gid} = case os:type() of
        {win32, _} -> {-1, -1};
        _ -> {read_proc_status_id(<<"Uid:">>, 1000), read_proc_status_id(<<"Gid:">>, 1000)}
    end,
    Wrap = fun(V) ->
        case {Enc, V} of
            {<<"buffer">>, B} when is_binary(B) -> ?H:from_bytes(B);
            _ -> V
        end
    end,
    ?H:new_obj([
        {<<"uid">>, Uid},
        {<<"gid">>, Gid},
        {<<"username">>, Wrap(UsernameBin)},
        {<<"homedir">>, Wrap(HomedirBin)},
        {<<"shell">>, Wrap(ShellVal)}
    ]).

read_proc_status_id(Prefix, Default) ->
    case file:read_file("/proc/self/status") of
        {ok, Bin} ->
            Lines = binary:split(Bin, <<"\n">>, [global]),
            find_status_int(Lines, Prefix, Default);
        _ ->
            Default
    end.

find_status_int([], _Prefix, Default) ->
    Default;
find_status_int([Line | Rest], Prefix, Default) ->
    PLen = byte_size(Prefix),
    case Line of
        <<Prefix:PLen/binary, Tail/binary>> ->
            Trimmed = string:trim(Tail),
            case binary:split(Trimmed, [<<"\t">>, <<" ">>], [trim_all]) of
                [First | _] ->
                    case parse_int(First) of
                        {ok, N} -> N;
                        error -> Default
                    end;
                _ -> Default
            end;
        _ ->
            find_status_int(Rest, Prefix, Default)
    end.

%%====================================================================
%% Constants
%%====================================================================

build_constants() ->
    Signals = ?H:new_obj([
        {<<"SIGHUP">>, 1},
        {<<"SIGINT">>, 2},
        {<<"SIGQUIT">>, 3},
        {<<"SIGILL">>, 4},
        {<<"SIGTRAP">>, 5},
        {<<"SIGABRT">>, 6},
        {<<"SIGIOT">>, 6},
        {<<"SIGBUS">>, 7},
        {<<"SIGFPE">>, 8},
        {<<"SIGKILL">>, 9},
        {<<"SIGUSR1">>, 10},
        {<<"SIGSEGV">>, 11},
        {<<"SIGUSR2">>, 12},
        {<<"SIGPIPE">>, 13},
        {<<"SIGALRM">>, 14},
        {<<"SIGTERM">>, 15},
        {<<"SIGSTKFLT">>, 16},
        {<<"SIGCHLD">>, 17},
        {<<"SIGCONT">>, 18},
        {<<"SIGSTOP">>, 19},
        {<<"SIGTSTP">>, 20},
        {<<"SIGTTIN">>, 21},
        {<<"SIGTTOU">>, 22},
        {<<"SIGURG">>, 23},
        {<<"SIGXCPU">>, 24},
        {<<"SIGXFSZ">>, 25},
        {<<"SIGVTALRM">>, 26},
        {<<"SIGPROF">>, 27},
        {<<"SIGWINCH">>, 28},
        {<<"SIGIO">>, 29},
        {<<"SIGPOLL">>, 29},
        {<<"SIGPWR">>, 30},
        {<<"SIGSYS">>, 31}
    ]),
    Errno = ?H:new_obj([
        {<<"E2BIG">>, 7},
        {<<"EACCES">>, 13},
        {<<"EADDRINUSE">>, 98},
        {<<"EADDRNOTAVAIL">>, 99},
        {<<"EAFNOSUPPORT">>, 97},
        {<<"EAGAIN">>, 11},
        {<<"EALREADY">>, 114},
        {<<"EBADF">>, 9},
        {<<"EBADMSG">>, 74},
        {<<"EBUSY">>, 16},
        {<<"ECANCELED">>, 125},
        {<<"ECHILD">>, 10},
        {<<"ECONNABORTED">>, 103},
        {<<"ECONNREFUSED">>, 111},
        {<<"ECONNRESET">>, 104},
        {<<"EDEADLK">>, 35},
        {<<"EDESTADDRREQ">>, 89},
        {<<"EDOM">>, 33},
        {<<"EDQUOT">>, 122},
        {<<"EEXIST">>, 17},
        {<<"EFAULT">>, 14},
        {<<"EFBIG">>, 27},
        {<<"EHOSTUNREACH">>, 113},
        {<<"EIDRM">>, 43},
        {<<"EILSEQ">>, 84},
        {<<"EINPROGRESS">>, 115},
        {<<"EINTR">>, 4},
        {<<"EINVAL">>, 22},
        {<<"EIO">>, 5},
        {<<"EISCONN">>, 106},
        {<<"EISDIR">>, 21},
        {<<"ELOOP">>, 40},
        {<<"EMFILE">>, 24},
        {<<"EMLINK">>, 31},
        {<<"EMSGSIZE">>, 90},
        {<<"EMULTIHOP">>, 72},
        {<<"ENAMETOOLONG">>, 36},
        {<<"ENETDOWN">>, 100},
        {<<"ENETRESET">>, 102},
        {<<"ENETUNREACH">>, 101},
        {<<"ENFILE">>, 23},
        {<<"ENOBUFS">>, 105},
        {<<"ENODATA">>, 61},
        {<<"ENODEV">>, 19},
        {<<"ENOENT">>, 2},
        {<<"ENOEXEC">>, 8},
        {<<"ENOLCK">>, 37},
        {<<"ENOLINK">>, 67},
        {<<"ENOMEM">>, 12},
        {<<"ENOMSG">>, 42},
        {<<"ENOPROTOOPT">>, 92},
        {<<"ENOSPC">>, 28},
        {<<"ENOSR">>, 63},
        {<<"ENOSTR">>, 60},
        {<<"ENOSYS">>, 38},
        {<<"ENOTCONN">>, 107},
        {<<"ENOTDIR">>, 20},
        {<<"ENOTEMPTY">>, 39},
        {<<"ENOTSOCK">>, 88},
        {<<"ENOTSUP">>, 95},
        {<<"ENOTTY">>, 25},
        {<<"ENXIO">>, 6},
        {<<"EOPNOTSUPP">>, 95},
        {<<"EOVERFLOW">>, 75},
        {<<"EPERM">>, 1},
        {<<"EPIPE">>, 32},
        {<<"EPROTO">>, 71},
        {<<"EPROTONOSUPPORT">>, 93},
        {<<"EPROTOTYPE">>, 91},
        {<<"ERANGE">>, 34},
        {<<"EROFS">>, 30},
        {<<"ESPIPE">>, 29},
        {<<"ESRCH">>, 3},
        {<<"ESTALE">>, 116},
        {<<"ETIME">>, 62},
        {<<"ETIMEDOUT">>, 110},
        {<<"ETXTBSY">>, 26},
        {<<"EWOULDBLOCK">>, 11},
        {<<"EXDEV">>, 18}
    ]),
    Priority = ?H:new_obj([
        {<<"PRIORITY_LOW">>, 19},
        {<<"PRIORITY_BELOW_NORMAL">>, 10},
        {<<"PRIORITY_NORMAL">>, 0},
        {<<"PRIORITY_ABOVE_NORMAL">>, -7},
        {<<"PRIORITY_HIGH">>, -14},
        {<<"PRIORITY_HIGHEST">>, -20}
    ]),
    Dlopen = ?H:new_obj([
        {<<"RTLD_LAZY">>, 1},
        {<<"RTLD_NOW">>, 2},
        {<<"RTLD_GLOBAL">>, 256},
        {<<"RTLD_LOCAL">>, 0},
        {<<"RTLD_DEEPBIND">>, 8}
    ]),
    ?H:new_obj([
        {<<"UV_UDP_REUSEADDR">>, 4},
        {<<"dlopen">>, Dlopen},
        {<<"errno">>, Errno},
        {<<"signals">>, Signals},
        {<<"priority">>, Priority}
    ]).

%%====================================================================
%% Parsing Utilities
%%====================================================================

read_trimmed_file(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> {ok, string:trim(Bin)};
        Err -> Err
    end.

first_env([]) -> error;
first_env([K | Rest]) ->
    case os:getenv(K) of
        false -> first_env(Rest);
        "" -> first_env(Rest);
        V -> {ok, V}
    end.

strip_trailing_sep_nonroot(<<"/">>) -> <<"/">>;
strip_trailing_sep_nonroot(<<>>) -> <<"/tmp">>;
strip_trailing_sep_nonroot(Bin) ->
    case binary:last(Bin) of
        $/ -> strip_trailing_sep_nonroot(binary:part(Bin, 0, byte_size(Bin) - 1));
        _ -> Bin
    end.

find_any(_Haystack, []) -> false;
find_any(Haystack, [Needle | Rest]) ->
    case string:find(Haystack, Needle) of
        nomatch -> find_any(Haystack, Rest);
        _ -> true
    end.

parse_int(Bin) ->
    try {ok, binary_to_integer(string:trim(Bin))}
    catch _:_ -> error
    end.

parse_float_or_int(Bin) ->
    S = string:trim(Bin),
    try {ok, binary_to_float(S)}
    catch _:_ ->
        try {ok, float(binary_to_integer(S))}
        catch _:_ -> error
        end
    end.

to_float_default(Bin, Default) ->
    case parse_float_or_int(Bin) of
        {ok, F} -> F;
        error -> Default
    end.
