%%%-------------------------------------------------------------------
%%% @doc Comprehensive EUnit test suite for the sunbeam Node.js stdlib
%%% (`runtime/erl/node/*.erl`) running on real Erlang/OTP 29.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_tests).

-include_lib("eunit/include/eunit.hrl").

-define(H, sunbeam_node_helpers).

setup_rt() ->
    sunbeam_rt:init(),
    sunbeam_event_loop:reset(),
    ok.

resolve_promise(P) ->
    ResCell = sunbeam_rt:cell_new(pending),
    sunbeam_builtins:promise_then(
        P,
        ?H:fn(fun(_, A) -> sunbeam_rt:cell_set(ResCell, {ok, ?H:arg(A, 0)}), undefined end, <<"ok">>),
        ?H:fn(fun(_, A) -> sunbeam_rt:cell_set(ResCell, {err, ?H:arg(A, 0)}), undefined end, <<"err">>)
    ),
    sunbeam_event_loop:drain(),
    case sunbeam_rt:cell_get(ResCell) of
        {ok, Val} -> Val;
        {err, E} -> error({promise_rejected, E});
        pending -> error(promise_still_pending)
    end.

%%====================================================================
%% 1. Registry & Globals
%%====================================================================

registry_and_globals_test() ->
    setup_rt(),
    Mods = sunbeam_node_registry:builtin_modules(),
    ?assert(length(Mods) >= 50),
    ?assert(sunbeam_node_registry:is_builtin(<<"fs">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"node:fs">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"node:fs/promises">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"path/posix">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"path/win32">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"stream/promises">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"stream/web">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"stream/consumers">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"timers/promises">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"assert/strict">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"dns/promises">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"readline/promises">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"util/types">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"node:test">>)),
    ?assert(sunbeam_node_registry:is_builtin(<<"node:sqlite">>)),
    ?assertNot(sunbeam_node_registry:is_builtin(<<"nonexistent_pkg">>)),

    %% Verify all key globals are installed
    Globals = [
        <<"process">>, <<"Buffer">>, <<"console">>,
        <<"setTimeout">>, <<"clearTimeout">>, <<"setInterval">>, <<"clearInterval">>,
        <<"setImmediate">>, <<"clearImmediate">>,
        <<"URL">>, <<"URLSearchParams">>, <<"TextEncoder">>, <<"TextDecoder">>,
        <<"AbortController">>, <<"AbortSignal">>,
        <<"Event">>, <<"EventTarget">>,
        <<"Headers">>, <<"Request">>, <<"Response">>, <<"fetch">>, <<"FormData">>,
        <<"Blob">>, <<"File">>,
        <<"ReadableStream">>, <<"WritableStream">>, <<"TransformStream">>,
        <<"crypto">>, <<"performance">>, <<"MessageChannel">>, <<"MessagePort">>
    ],
    lists:foreach(fun(G) ->
        Val = sunbeam_rt:get_global(G),
        ?assertNotEqual(undefined, Val)
    end, Globals).

%%====================================================================
%% 2. Buffer, Blob, File
%%====================================================================

buffer_test() ->
    setup_rt(),
    BufMod = sunbeam_node_registry:import_node(<<"node:buffer">>),
    Buffer = ?H:get(BufMod, <<"Buffer">>),

    B1 = ?H:call_method(Buffer, <<"from">>, [<<"hello world">>, <<"utf8">>]),
    ?assertEqual(true, ?H:call_method(Buffer, <<"isBuffer">>, [B1])),
    ?assertEqual(<<"hello world">>, ?H:call_method(B1, <<"toString">>, [<<"utf8">>])),
    ?assertEqual(<<"68656c6c6f20776f726c64">>, ?H:call_method(B1, <<"toString">>, [<<"hex">>])),
    B64 = ?H:call_method(B1, <<"toString">>, [<<"base64">>]),
    B2 = ?H:call_method(Buffer, <<"from">>, [B64, <<"base64">>]),
    ?assertEqual(true, ?H:call_method(B1, <<"equals">>, [B2])),
    ?assertEqual(0, ?H:call_method(Buffer, <<"compare">>, [B1, B2])),
    ?assertEqual(6, ?H:call_method(B1, <<"indexOf">>, [<<"world">>])),
    ?assertEqual(true, ?H:call_method(B1, <<"includes">>, [<<"world">>])),

    %% Alloc, write numeric, read numeric
    BNum = ?H:call_method(Buffer, <<"alloc">>, [16]),
    ?H:call_method(BNum, <<"writeUInt32BE">>, [16#12345678, 0]),
    ?assertEqual(16#12345678, ?H:call_method(BNum, <<"readUInt32BE">>, [0])),
    ?H:call_method(BNum, <<"writeDoubleBE">>, [3.14159, 4]),
    DVal = ?H:call_method(BNum, <<"readDoubleBE">>, [4]),
    ?assert(abs(DVal - 3.14159) < 0.00001),
    ?H:call_method(BNum, <<"writeBigInt64BE">>, [{ts_bigint, 9007199254740993}, 8]),
    ?assertEqual({ts_bigint, 9007199254740993}, ?H:call_method(BNum, <<"readBigInt64BE">>, [8])),

    %% Concat & slice
    BA = ?H:call_method(Buffer, <<"from">>, [<<"foo">>]),
    BB = ?H:call_method(Buffer, <<"from">>, [<<"bar">>]),
    BC = ?H:call_method(Buffer, <<"concat">>, [?H:list_to_arr([BA, BB])]),
    ?assertEqual(<<"foobar">>, ?H:call_method(BC, <<"toString">>, [])),
    Sub = ?H:call_method(BC, <<"slice">>, [1, 4]),
    ?assertEqual(<<"oob">>, ?H:call_method(Sub, <<"toString">>, [])),

    %% Blob & File
    BlobCtor = ?H:get(BufMod, <<"Blob">>),
    Blob = ?H:construct(BlobCtor, [?H:list_to_arr([<<"hi ">>, <<"beam">>]), ?H:new_obj([{<<"type">>, <<"text/plain">>}])]),
    ?assertEqual(7, ?H:get(Blob, <<"size">>)),
    ?assertEqual(<<"text/plain">>, ?H:get(Blob, <<"type">>)),
    ?assertEqual(<<"hi beam">>, resolve_promise(?H:call_method(Blob, <<"text">>, []))).

%%====================================================================
%% 3. Events, EventTarget, AbortController
%%====================================================================

events_test() ->
    setup_rt(),
    EvMod = sunbeam_node_registry:import_node(<<"node:events">>),
    EE = ?H:get(EvMod, <<"EventEmitter">>),
    Em = ?H:construct(EE, []),

    AccRef = ?H:state_new([]),
    L1 = ?H:fn(fun(_, A) ->
        ?H:state_put(AccRef, [?H:arg(A, 0) | ?H:state_get(AccRef)]),
        undefined
    end, <<"l1">>),
    L2 = ?H:fn(fun(_, A) ->
        ?H:state_put(AccRef, [{once, ?H:arg(A, 0)} | ?H:state_get(AccRef)]),
        undefined
    end, <<"l2">>),

    ?H:call_method(Em, <<"on">>, [<<"ping">>, L1]),
    ?H:call_method(Em, <<"once">>, [<<"ping">>, L2]),
    ?assertEqual(2, ?H:call_method(Em, <<"listenerCount">>, [<<"ping">>])),
    ?H:call_method(Em, <<"emit">>, [<<"ping">>, 1]),
    ?H:call_method(Em, <<"emit">>, [<<"ping">>, 2]),
    ?assertEqual(1, ?H:call_method(Em, <<"listenerCount">>, [<<"ping">>])),
    ?assertEqual([1, {once, 1}, 2], lists:reverse(?H:state_get(AccRef))),
    ?H:call_method(Em, <<"off">>, [<<"ping">>, L1]),
    ?assertEqual(0, ?H:call_method(Em, <<"listenerCount">>, [<<"ping">>])),
    ?H:state_del(AccRef),

    %% AbortController
    ACCtor = sunbeam_rt:get_global(<<"AbortController">>),
    AC = ?H:construct(ACCtor, []),
    Sig = ?H:get(AC, <<"signal">>),
    ?assertEqual(false, ?H:get(Sig, <<"aborted">>)),
    ?H:call_method(AC, <<"abort">>, [<<"cancelled">>]),
    ?assertEqual(true, ?H:get(Sig, <<"aborted">>)),
    ?assertEqual(<<"cancelled">>, ?H:get(Sig, <<"reason">>)).

%%====================================================================
%% 4. Stream & Stream Consumers
%%====================================================================

stream_test() ->
    setup_rt(),
    StreamMod = sunbeam_node_registry:import_node(<<"node:stream">>),
    ConsMod = sunbeam_node_registry:import_node(<<"node:stream/consumers">>),
    Readable = ?H:get(StreamMod, <<"Readable">>),
    Transform = ?H:get(StreamMod, <<"Transform">>),
    PassThrough = ?H:get(StreamMod, <<"PassThrough">>),

    Src = ?H:call_method(Readable, <<"from">>, [?H:list_to_arr([<<"hello ">>, <<"streams">>])]),
    Upper = ?H:construct(Transform, [?H:new_obj([
        {<<"transform">>, ?H:fn(fun(_, A) ->
            Chunk = ?H:to_bin(?H:arg(A, 0)),
            Cb = ?H:arg(A, 2),
            ?H:call(Cb, undefined, [null, string:uppercase(Chunk)]),
            undefined
        end, <<"t">>)}
    ])]),
    PT = ?H:construct(PassThrough, []),
    ?H:call_method(Src, <<"pipe">>, [Upper]),
    ?H:call_method(Upper, <<"pipe">>, [PT]),
    Txt = resolve_promise(?H:call_method(ConsMod, <<"text">>, [PT])),
    ?assertEqual(<<"HELLO STREAMS">>, Txt).

%%====================================================================
%% 5. Path
%%====================================================================

path_test() ->
    setup_rt(),
    Path = sunbeam_node_registry:import_node(<<"node:path">>),
    Posix = sunbeam_node_registry:import_node(<<"node:path/posix">>),
    Win32 = sunbeam_node_registry:import_node(<<"node:path/win32">>),

    ?assertEqual(<<"/a/c/d.txt">>, ?H:call_method(Posix, <<"join">>, [<<"/a">>, <<"b">>, <<"..">>, <<"c">>, <<"d.txt">>])),
    ?assertEqual(<<"/a/c">>, ?H:call_method(Posix, <<"dirname">>, [<<"/a/c/d.txt">>])),
    ?assertEqual(<<"d.txt">>, ?H:call_method(Posix, <<"basename">>, [<<"/a/c/d.txt">>])),
    ?assertEqual(<<"d">>, ?H:call_method(Posix, <<"basename">>, [<<"/a/c/d.txt">>, <<".txt">>])),
    ?assertEqual(<<".txt">>, ?H:call_method(Posix, <<"extname">>, [<<"/a/c/d.txt">>])),
    ?assertEqual(<<>>, ?H:call_method(Posix, <<"extname">>, [<<".bashrc">>])),
    ?assertEqual(true, ?H:call_method(Posix, <<"isAbsolute">>, [<<"/foo/bar">>])),
    ?assertEqual(false, ?H:call_method(Posix, <<"isAbsolute">>, [<<"foo/bar">>])),
    ?assertEqual(<<"../c/d">>, ?H:call_method(Posix, <<"relative">>, [<<"/a/b">>, <<"/a/c/d">>])),
    Parsed = ?H:call_method(Posix, <<"parse">>, [<<"/home/user/file.ts">>]),
    ?assertEqual(<<"/home/user/file.ts">>, ?H:call_method(Posix, <<"format">>, [Parsed])),
    ?assertEqual(<<"\\">>, ?H:get(Win32, <<"sep">>)),
    ?assertEqual(<<"/">>, ?H:get(Path, <<"sep">>)).

%%====================================================================
%% 6. FS & FS/Promises
%%====================================================================

fs_test() ->
    setup_rt(),
    Fs = sunbeam_node_registry:import_node(<<"node:fs">>),
    FsP = sunbeam_node_registry:import_node(<<"node:fs/promises">>),

    TmpDir = ?H:call_method(Fs, <<"mkdtempSync">>, [<<"/tmp/sunbeam_fs_test_">>]),
    try
        ?assertEqual(true, ?H:call_method(Fs, <<"existsSync">>, [TmpDir])),
        SubDir = <<TmpDir/binary, "/nested/dir">>,
        ?H:call_method(Fs, <<"mkdirSync">>, [SubDir, ?H:new_obj([{<<"recursive">>, true}])]),
        FilePath = <<SubDir/binary, "/hello.txt">>,
        ?H:call_method(Fs, <<"writeFileSync">>, [FilePath, <<"hello">>]),
        ?H:call_method(Fs, <<"appendFileSync">>, [FilePath, <<" beam">>]),
        Content = ?H:call_method(Fs, <<"readFileSync">>, [FilePath, <<"utf8">>]),
        ?assertEqual(<<"hello beam">>, Content),

        St = ?H:call_method(Fs, <<"statSync">>, [FilePath]),
        ?assertEqual(true, ?H:call_method(St, <<"isFile">>, [])),
        ?assertEqual(false, ?H:call_method(St, <<"isDirectory">>, [])),
        ?assertEqual(10, ?H:get(St, <<"size">>)),

        Entries = ?H:arr_to_list(?H:call_method(Fs, <<"readdirSync">>, [SubDir])),
        ?assertEqual([<<"hello.txt">>], Entries),

        %% fs/promises
        PFile = <<TmpDir/binary, "/async.txt">>,
        resolve_promise(?H:call_method(FsP, <<"writeFile">>, [PFile, <<"async ok">>])),
        PData = resolve_promise(?H:call_method(FsP, <<"readFile">>, [PFile, <<"utf8">>])),
        ?assertEqual(<<"async ok">>, PData)
    after
        ?H:call_method(Fs, <<"rmSync">>, [TmpDir, ?H:new_obj([{<<"recursive">>, true}, {<<"force">>, true}])])
    end,
    ?assertEqual(false, ?H:call_method(Fs, <<"existsSync">>, [TmpDir])).

%%====================================================================
%% 7. OS & Process
%%====================================================================

os_and_process_test() ->
    setup_rt(),
    Os = sunbeam_node_registry:import_node(<<"node:os">>),
    Proc = sunbeam_node_registry:import_node(<<"node:process">>),

    ?assert(is_binary(?H:call_method(Os, <<"platform">>, []))),
    ?assert(is_binary(?H:call_method(Os, <<"arch">>, []))),
    ?assert(is_binary(?H:call_method(Os, <<"hostname">>, []))),
    ?assert(is_binary(?H:call_method(Os, <<"tmpdir">>, []))),
    ?assert(?H:call_method(Os, <<"availableParallelism">>, []) >= 1),
    ?assert(?H:call_method(Os, <<"totalmem">>, []) > 0),

    ?assert(is_integer(?H:get(Proc, <<"pid">>))),
    ?assert(is_binary(?H:call_method(Proc, <<"cwd">>, []))),
    Hr = ?H:get(Proc, <<"hrtime">>),
    {ts_bigint, Ns} = ?H:call_method(Hr, <<"bigint">>, []),
    ?assert(is_integer(Ns)),
    Mem = ?H:call_method(Proc, <<"memoryUsage">>, []),
    ?assert(?H:get(Mem, <<"rss">>) > 0).

%%====================================================================
%% 8. Util, URL, Querystring, Assert
%%====================================================================

util_url_qs_assert_test() ->
    setup_rt(),
    Util = sunbeam_node_registry:import_node(<<"node:util">>),
    Types = sunbeam_node_registry:import_node(<<"node:util/types">>),
    UrlMod = sunbeam_node_registry:import_node(<<"node:url">>),
    Qs = sunbeam_node_registry:import_node(<<"node:querystring">>),
    Assert = sunbeam_node_registry:import_node(<<"node:assert/strict">>),

    ?assertEqual(<<"hi Alice 42">>, ?H:call_method(Util, <<"format">>, [<<"hi %s %d">>, <<"Alice">>, 42])),
    A1 = ?H:new_obj([{<<"a">>, 1}, {<<"b">>, ?H:list_to_arr([2, 3])}]),
    A2 = ?H:new_obj([{<<"a">>, 1}, {<<"b">>, ?H:list_to_arr([2, 3])}]),
    ?assertEqual(true, ?H:call_method(Util, <<"isDeepStrictEqual">>, [A1, A2])),
    ?assertEqual(true, ?H:call_method(Types, <<"isNativeError">>, [?H:make_error(<<"Error">>, <<"boom">>)])),

    %% TextEncoder / TextDecoder
    TE = ?H:construct(?H:get(Util, <<"TextEncoder">>), []),
    TD = ?H:construct(?H:get(Util, <<"TextDecoder">>), []),
    Enc = ?H:call_method(TE, <<"encode">>, [<<"hello λ"/utf8>>]),
    ?assertEqual(<<"hello λ"/utf8>>, ?H:call_method(TD, <<"decode">>, [Enc])),

    %% URL & URLSearchParams
    UrlCtor = ?H:get(UrlMod, <<"URL">>),
    U = ?H:construct(UrlCtor, [<<"https://example.com:8080/foo/bar?a=1&b=two#top">>]),
    ?assertEqual(<<"https:">>, ?H:get(U, <<"protocol">>)),
    ?assertEqual(<<"example.com">>, ?H:get(U, <<"hostname">>)),
    ?assertEqual(<<"8080">>, ?H:get(U, <<"port">>)),
    ?assertEqual(<<"/foo/bar">>, ?H:get(U, <<"pathname">>)),
    SP = ?H:get(U, <<"searchParams">>),
    ?assertEqual(<<"two">>, ?H:call_method(SP, <<"get">>, [<<"b">>])),

    %% Querystring
    ParsedQs = ?H:call_method(Qs, <<"parse">>, [<<"x=1&y=hello%20world">>]),
    ?assertEqual(<<"1">>, ?H:get(ParsedQs, <<"x">>)),
    ?assertEqual(<<"hello world">>, ?H:get(ParsedQs, <<"y">>)),

    %% Assert
    ?H:call_method(Assert, <<"strictEqual">>, [1, 1]),
    ?H:call_method(Assert, <<"deepStrictEqual">>, [A1, A2]),
    ?assertThrow({ts_throw, _}, ?H:call_method(Assert, <<"strictEqual">>, [1, 2])).

%%====================================================================
%% 9. Crypto & Zlib
%%====================================================================

crypto_and_zlib_test() ->
    setup_rt(),
    Crypto = sunbeam_node_registry:import_node(<<"node:crypto">>),
    Zlib = sunbeam_node_registry:import_node(<<"node:zlib">>),

    %% SHA-256
    Hash = ?H:call_method(Crypto, <<"createHash">>, [<<"sha256">>]),
    ?H:call_method(Hash, <<"update">>, [<<"hello">>]),
    Digest = ?H:call_method(Hash, <<"digest">>, [<<"hex">>]),
    ?assertEqual(<<"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824">>, Digest),

    %% HMAC-SHA256
    Hmac = ?H:call_method(Crypto, <<"createHmac">>, [<<"sha256">>, <<"secret">>]),
    ?H:call_method(Hmac, <<"update">>, [<<"message">>]),
    MacHex = ?H:call_method(Hmac, <<"digest">>, [<<"hex">>]),
    ?assertEqual(64, byte_size(MacHex)),

    %% AES-256-GCM encrypt + decrypt
    Key = ?H:call_method(Crypto, <<"randomBytes">>, [32]),
    Iv = ?H:call_method(Crypto, <<"randomBytes">>, [12]),
    Cipher = ?H:call_method(Crypto, <<"createCipheriv">>, [<<"aes-256-gcm">>, Key, Iv]),
    C1 = ?H:call_method(Cipher, <<"update">>, [<<"top secret beam payload">>, <<"utf8">>, <<"hex">>]),
    C2 = ?H:call_method(Cipher, <<"final">>, [<<"hex">>]),
    Tag = ?H:call_method(Cipher, <<"getAuthTag">>, []),
    Decipher = ?H:call_method(Crypto, <<"createDecipheriv">>, [<<"aes-256-gcm">>, Key, Iv]),
    ?H:call_method(Decipher, <<"setAuthTag">>, [Tag]),
    P1 = ?H:call_method(Decipher, <<"update">>, [<<C1/binary, C2/binary>>, <<"hex">>, <<"utf8">>]),
    P2 = ?H:call_method(Decipher, <<"final">>, [<<"utf8">>]),
    ?assertEqual(<<"top secret beam payload">>, <<P1/binary, P2/binary>>),

    %% UUID & PBKDF2
    Uuid = ?H:call_method(Crypto, <<"randomUUID">>, []),
    ?assertEqual(36, byte_size(Uuid)),
    DK = ?H:call_method(Crypto, <<"pbkdf2Sync">>, [<<"pass">>, <<"salt">>, 1000, 32, <<"sha256">>]),
    ?assertEqual(32, byte_size(sunbeam_node_buffer:get_bytes(DK))),

    %% Zlib gzip/gunzip + deflate/inflate
    Orig = binary:copy(<<"sunbeam compression test! ">>, 20),
    Gz = ?H:call_method(Zlib, <<"gzipSync">>, [Orig]),
    ?assert(byte_size(sunbeam_node_buffer:get_bytes(Gz)) < byte_size(Orig)),
    UnGz = ?H:call_method(Zlib, <<"gunzipSync">>, [Gz]),
    ?assertEqual(Orig, sunbeam_node_buffer:get_bytes(UnGz)),

    Def = ?H:call_method(Zlib, <<"deflateSync">>, [Orig]),
    Inf = ?H:call_method(Zlib, <<"inflateSync">>, [Def]),
    ?assertEqual(Orig, sunbeam_node_buffer:get_bytes(Inf)).

%%====================================================================
%% 10. Timers & Timers/Promises
%%====================================================================

timers_test() ->
    setup_rt(),
    Timers = sunbeam_node_registry:import_node(<<"node:timers">>),
    TimersP = sunbeam_node_registry:import_node(<<"node:timers/promises">>),
    LogCell = sunbeam_rt:cell_new([]),
    T1 = ?H:call_method(Timers, <<"setTimeout">>, [
        ?H:fn(fun(_, _) -> sunbeam_rt:cell_set(LogCell, [timeout | sunbeam_rt:cell_get(LogCell)]), undefined end, <<"t1">>),
        10
    ]),
    T2 = ?H:call_method(Timers, <<"setTimeout">>, [
        ?H:fn(fun(_, _) -> sunbeam_rt:cell_set(LogCell, [cancelled | sunbeam_rt:cell_get(LogCell)]), undefined end, <<"t2">>),
        5
    ]),
    ?H:call_method(Timers, <<"clearTimeout">>, [T2]),
    ?H:call_method(Timers, <<"setImmediate">>, [
        ?H:fn(fun(_, _) -> sunbeam_rt:cell_set(LogCell, [immediate | sunbeam_rt:cell_get(LogCell)]), undefined end, <<"imm">>)
    ]),
    _ = T1,
    PVal = resolve_promise(?H:call_method(TimersP, <<"setTimeout">>, [15, <<"done-timer">>])),
    ?assertEqual(<<"done-timer">>, PVal),
    Log = lists:reverse(sunbeam_rt:cell_get(LogCell)),
    ?assert(lists:member(immediate, Log)),
    ?assert(lists:member(timeout, Log)),
    ?assertNot(lists:member(cancelled, Log)).

%%====================================================================
%% 11. Child Process
%%====================================================================

child_process_test() ->
    setup_rt(),
    CP = sunbeam_node_registry:import_node(<<"node:child_process">>),
    Out = ?H:call_method(CP, <<"execSync">>, [<<"echo hello-beam">>, ?H:new_obj([{<<"encoding">>, <<"utf8">>}])]),
    ?assertEqual(<<"hello-beam">>, string:trim(Out)),
    Res = ?H:call_method(CP, <<"spawnSync">>, [<<"echo">>, ?H:list_to_arr([<<"spawn-ok">>]), ?H:new_obj([{<<"encoding">>, <<"utf8">>}])]),
    ?assertEqual(0, ?H:get(Res, <<"status">>)),
    ?assertEqual(<<"spawn-ok">>, string:trim(?H:get(Res, <<"stdout">>))).

%%====================================================================
%% 12. Net (TCP), Dgram (UDP), DNS, HTTP & Fetch
%%====================================================================

net_and_http_test() ->
    setup_rt(),
    Net = sunbeam_node_registry:import_node(<<"node:net">>),
    Dgram = sunbeam_node_registry:import_node(<<"node:dgram">>),
    DnsP = sunbeam_node_registry:import_node(<<"node:dns/promises">>),
    Http = sunbeam_node_registry:import_node(<<"node:http">>),

    ?assertEqual(4, ?H:call_method(Net, <<"isIP">>, [<<"127.0.0.1">>])),
    ?assertEqual(6, ?H:call_method(Net, <<"isIP">>, [<<"::1">>])),
    ?assertEqual(0, ?H:call_method(Net, <<"isIP">>, [<<"not-an-ip">>])),

    %% DNS lookup
    DnsRes = resolve_promise(?H:call_method(DnsP, <<"lookup">>, [<<"localhost">>])),
    ?assert(is_binary(?H:get(DnsRes, <<"address">>))),

    %% Real TCP Echo Server + Client inside async task so event loop drains cleanly
    TcpEcho = resolve_promise(sunbeam_rt:async_spawn(fun() ->
        TcpSrv = ?H:call_method(Net, <<"createServer">>, [?H:fn(fun(_, A) ->
            Sock = ?H:arg(A, 0),
            ?H:call_method(Sock, <<"on">>, [<<"data">>, ?H:fn(fun(_, DA) ->
                Chunk = ?H:arg(DA, 0),
                ?H:call_method(Sock, <<"end">>, [<<"echo:", (sunbeam_node_buffer:get_bytes(Chunk))/binary>>]),
                undefined
            end, <<"onData">>)]),
            undefined
        end, <<"onConn">>)]),
        {LP, ResL, _} = ?H:make_deferred(),
        ?H:call_method(TcpSrv, <<"listen">>, [0, <<"127.0.0.1">>, ?H:fn(fun(_, _) -> ResL(ok), undefined end, <<"l">>)]),
        ok = sunbeam_rt:await(LP),
        TcpPort = ?H:get(?H:call_method(TcpSrv, <<"address">>, []), <<"port">>),
        {EchoP, ResEcho, _} = ?H:make_deferred(),
        Client = ?H:call_method(Net, <<"createConnection">>, [?H:new_obj([{<<"port">>, TcpPort}, {<<"host">>, <<"127.0.0.1">>}])]),
        ?H:call_method(Client, <<"on">>, [<<"data">>, ?H:fn(fun(_, DA) ->
            ResEcho(sunbeam_node_buffer:get_bytes(?H:arg(DA, 0))),
            undefined
        end, <<"cData">>)]),
        ?H:call_method(Client, <<"write">>, [<<"ping">>]),
        Got = sunbeam_rt:await(EchoP),
        ?H:call_method(Client, <<"destroy">>, []),
        ?H:call_method(TcpSrv, <<"close">>, []),
        Got
    end)),
    ?assertEqual(<<"echo:ping">>, TcpEcho),

    %% Real UDP Socket send/receive
    UdpMsg = resolve_promise(sunbeam_rt:async_spawn(fun() ->
        S1 = ?H:call_method(Dgram, <<"createSocket">>, [<<"udp4">>]),
        S2 = ?H:call_method(Dgram, <<"createSocket">>, [<<"udp4">>]),
        {BindP, ResBind, _} = ?H:make_deferred(),
        {MsgP, ResMsg, _} = ?H:make_deferred(),
        ?H:call_method(S1, <<"on">>, [<<"message">>, ?H:fn(fun(_, MA) ->
            ResMsg(sunbeam_node_buffer:get_bytes(?H:arg(MA, 0))),
            undefined
        end, <<"uMsg">>)]),
        ?H:call_method(S1, <<"bind">>, [0, <<"127.0.0.1">>, ?H:fn(fun(_, _) -> ResBind(ok), undefined end, <<"b">>)]),
        ok = sunbeam_rt:await(BindP),
        UPort = ?H:get(?H:call_method(S1, <<"address">>, []), <<"port">>),
        ?H:call_method(S2, <<"send">>, [<<"udp-hello">>, UPort, <<"127.0.0.1">>]),
        Got = sunbeam_rt:await(MsgP),
        ?H:call_method(S1, <<"close">>, []),
        ?H:call_method(S2, <<"close">>, []),
        Got
    end)),
    ?assertEqual(<<"udp-hello">>, UdpMsg),

    %% Real HTTP server + fetch()
    HttpJson = resolve_promise(sunbeam_rt:async_spawn(fun() ->
        Handler = ?H:fn(fun(_, A) ->
            Req = ?H:arg(A, 0),
            Res = ?H:arg(A, 1),
            Url = ?H:get(Req, <<"url">>),
            ?H:call_method(Res, <<"writeHead">>, [200, ?H:new_obj([{<<"content-type">>, <<"application/json">>}])]),
            Body = <<"{\"path\":\"", Url/binary, "\",\"ok\":true}">>,
            ?H:call_method(Res, <<"end">>, [Body]),
            undefined
        end, <<"handler">>),
        Server = ?H:call_method(Http, <<"createServer">>, [Handler]),
        {ListenProm, ResolveListen, _} = ?H:make_deferred(),
        ?H:call_method(Server, <<"listen">>, [0, <<"127.0.0.1">>, ?H:fn(fun(_, _) -> ResolveListen(ok), undefined end, <<"onListen">>)]),
        ok = sunbeam_rt:await(ListenProm),
        Addr = ?H:call_method(Server, <<"address">>, []),
        Port = ?H:get(Addr, <<"port">>),
        try
            FetchFn = sunbeam_rt:get_global(<<"fetch">>),
            PortBin = integer_to_binary(Port),
            Resp = sunbeam_rt:await(?H:call(FetchFn, undefined, [<<"http://127.0.0.1:", PortBin/binary, "/hello">>])),
            ?assertEqual(200, ?H:get(Resp, <<"status">>)),
            ?assertEqual(true, ?H:get(Resp, <<"ok">>)),
            sunbeam_rt:await(?H:call_method(Resp, <<"json">>, []))
        after
            ?H:call_method(Server, <<"close">>, [])
        end
    end)),
    ?assertEqual(<<"/hello">>, ?H:get(HttpJson, <<"path">>)),
    ?assertEqual(true, ?H:get(HttpJson, <<"ok">>)).

%%====================================================================
%% 12. Concurrency & Runtime Mods (AsyncLocalStorage, Perf, SQLite, StringDecoder)
%%====================================================================

concurrency_and_runtime_mods_test() ->
    setup_rt(),
    AsyncHooks = sunbeam_node_registry:import_node(<<"node:async_hooks">>),
    PerfHooks = sunbeam_node_registry:import_node(<<"node:perf_hooks">>),
    Diag = sunbeam_node_registry:import_node(<<"node:diagnostics_channel">>),
    SDMod = sunbeam_node_registry:import_node(<<"node:string_decoder">>),
    V8 = sunbeam_node_registry:import_node(<<"node:v8">>),
    Sqlite = sunbeam_node_registry:import_node(<<"node:sqlite">>),
    WT = sunbeam_node_registry:import_node(<<"node:worker_threads">>),

    %% AsyncLocalStorage
    ALS = ?H:construct(?H:get(AsyncHooks, <<"AsyncLocalStorage">>), []),
    ?assertEqual(undefined, ?H:call_method(ALS, <<"getStore">>, [])),
    Inside = ?H:call_method(ALS, <<"run">>, [<<"ctx-42">>, ?H:fn(fun(_, _) ->
        ?H:call_method(ALS, <<"getStore">>, [])
    end, <<"inAls">>)]),
    ?assertEqual(<<"ctx-42">>, Inside),
    ?assertEqual(undefined, ?H:call_method(ALS, <<"getStore">>, [])),

    %% Performance
    Perf = ?H:get(PerfHooks, <<"performance">>),
    T0 = ?H:call_method(Perf, <<"now">>, []),
    ?assert(is_number(T0) andalso T0 >= 0),

    %% Diagnostics channel
    Ch = ?H:call_method(Diag, <<"channel">>, [<<"sunbeam:test">>]),
    SeenRef = ?H:state_new(undefined),
    ?H:call_method(Ch, <<"subscribe">>, [?H:fn(fun(_, A) -> ?H:state_put(SeenRef, ?H:arg(A, 0)), undefined end, <<"sub">>)]),
    ?H:call_method(Ch, <<"publish">>, [<<"hello-diag">>]),
    ?assertEqual(<<"hello-diag">>, ?H:state_get(SeenRef)),
    ?H:state_del(SeenRef),

    %% MessageChannel
    MC = ?H:construct(?H:get(WT, <<"MessageChannel">>), []),
    P1 = ?H:get(MC, <<"port1">>),
    P2 = ?H:get(MC, <<"port2">>),
    {MsgProm, ResMsg, _} = ?H:make_deferred(),
    ?H:call_method(P2, <<"on">>, [<<"message">>, ?H:fn(fun(_, A) -> ResMsg(?H:arg(A, 0)), undefined end, <<"onMsg">>)]),
    ?H:call_method(P1, <<"postMessage">>, [<<"hello-port">>]),
    ?assertEqual(<<"hello-port">>, resolve_promise(MsgProm)),

    %% StringDecoder multi-byte UTF-8 split (€ = 0xE2 0x82 0xAC)
    SD = ?H:construct(?H:get(SDMod, <<"StringDecoder">>), [<<"utf8">>]),
    Part1 = ?H:call_method(SD, <<"write">>, [sunbeam_node_buffer:from_binary(<<16#e2, 16#82>>)]),
    Part2 = ?H:call_method(SD, <<"write">>, [sunbeam_node_buffer:from_binary(<<16#ac>>)]),
    ?assertEqual(<<>>, Part1),
    ?assertEqual(<<"€"/utf8>>, Part2),

    %% V8 serialize / deserialize
    Ser = ?H:call_method(V8, <<"serialize">>, [<<"roundtrip">>]),
    ?assertEqual(<<"roundtrip">>, ?H:call_method(V8, <<"deserialize">>, [Ser])),

    %% SQLite DatabaseSync
    DB = ?H:construct(?H:get(Sqlite, <<"DatabaseSync">>), [<<":memory:">>]),
    ?H:call_method(DB, <<"exec">>, [<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)">>]),
    Ins = ?H:call_method(DB, <<"prepare">>, [<<"INSERT INTO users (id, name) VALUES (?, ?)">>]),
    ?H:call_method(Ins, <<"run">>, [1, <<"Alice">>]),
    ?H:call_method(Ins, <<"run">>, [2, <<"Bob">>]),
    Sel = ?H:call_method(DB, <<"prepare">>, [<<"SELECT * FROM users WHERE id = ?">>]),
    Row = ?H:call_method(Sel, <<"get">>, [2]),
    ?assertEqual(<<"Bob">>, ?H:get(Row, <<"name">>)),
    AllStmt = ?H:call_method(DB, <<"prepare">>, [<<"SELECT * FROM users">>]),
    Rows = ?H:arr_to_list(?H:call_method(AllStmt, <<"all">>, [])),
    ?assertEqual(2, length(Rows)),
    ?H:call_method(DB, <<"close">>, []).

%%====================================================================
%% 13. All Built-in Specifiers Load & Extended APIs (node:test, vm, http.get)
%%====================================================================

all_builtins_and_extended_test() ->
    setup_rt(),
    Mods = sunbeam_node_registry:builtin_modules(),
    lists:foreach(fun(Spec) ->
        M1 = sunbeam_node_registry:import_node(Spec),
        M2 = sunbeam_node_registry:import_node(<<"node:", Spec/binary>>),
        ?assertNotEqual(undefined, M1),
        ?assertEqual(M1, M2)
    end, Mods),

    %% node:vm
    Vm = sunbeam_node_registry:import_node(<<"node:vm">>),
    Ctx = ?H:call_method(Vm, <<"createContext">>, [?H:new_obj([{<<"x">>, 20}])]),
    ?assertEqual(true, ?H:call_method(Vm, <<"isContext">>, [Ctx])),
    ?assertEqual(42, ?H:call_method(Vm, <<"runInContext">>, [<<"x * 2 + 2">>, Ctx])),

    %% node:test + mock
    TestMod = sunbeam_node_registry:import_node(<<"node:test">>),
    Mock = ?H:get(TestMod, <<"mock">>),
    Spy = ?H:call_method(Mock, <<"fn">>, [?H:fn(fun(_, A) -> ?H:arg(A, 0) * 3 end, <<"triple">>)]),
    ?assertEqual(21, ?H:call(Spy, undefined, [7])),
    MockInfo = ?H:get(Spy, <<"mock">>),
    ?assertEqual(1, ?H:call_method(MockInfo, <<"callCount">>, [])),

    %% node:module
    ModMod = sunbeam_node_registry:import_node(<<"node:module">>),
    ?assertEqual(true, ?H:call_method(ModMod, <<"isBuiltin">>, [<<"node:fs/promises">>])),
    ?assertEqual(false, ?H:call_method(ModMod, <<"isBuiltin">>, [<<"left-pad">>])),
    ?assert(length(?H:arr_to_list(?H:get(ModMod, <<"builtinModules">>))) >= 55),

    %% Headers & FormData
    HeadersCtor = sunbeam_rt:get_global(<<"Headers">>),
    Hdrs = ?H:construct(HeadersCtor, [?H:new_obj([{<<"X-Custom">>, <<"hello">>}])]),
    ?assertEqual(<<"hello">>, ?H:call_method(Hdrs, <<"get">>, [<<"x-custom">>])),
    ?assertEqual(true, ?H:call_method(Hdrs, <<"has">>, [<<"X-CUSTOM">>])),

    FDCtor = sunbeam_rt:get_global(<<"FormData">>),
    FD = ?H:construct(FDCtor, []),
    ?H:call_method(FD, <<"append">>, [<<"field">>, <<"val1">>]),
    ?assertEqual(<<"val1">>, ?H:call_method(FD, <<"get">>, [<<"field">>])).

%%====================================================================
%% 14. Express.js HTTP / Stream / EventEmitter Patterns
%%====================================================================

express_patterns_test() ->
    setup_rt(),
    Http = sunbeam_node_registry:import_node(<<"node:http">>),
    Fs = sunbeam_node_registry:import_node(<<"node:fs">>),
    Events = sunbeam_node_registry:import_node(<<"node:events">>),
    Timers = sunbeam_node_registry:import_node(<<"node:timers">>),
    ObjGlobal = sunbeam_rt:get_global(<<"Object">>),

    %% 1. Function with EventEmitter.prototype mixed in via Object.setPrototypeOf
    AppFn = ?H:fn(fun(_, _) -> <<"app-called">> end, <<"app">>, 3),
    EEProto = ?H:get(?H:get(Events, <<"EventEmitter">>), <<"prototype">>),
    ?H:call_method(ObjGlobal, <<"setPrototypeOf">>, [AppFn, EEProto]),
    FiredCell = sunbeam_rt:cell_new(false),
    ?H:call_method(AppFn, <<"on">>, [<<"mount">>, ?H:fn(fun(_, A) ->
        sunbeam_rt:cell_set(FiredCell, ?H:arg(A, 0)),
        undefined
    end, <<"onMount">>)]),
    ?H:call_method(AppFn, <<"emit">>, [<<"mount">>, <<"parent">>]),
    ?assertEqual(<<"parent">>, sunbeam_rt:cell_get(FiredCell)),

    %% 2. Custom req/res prototypes + delayed async body read + fs.createReadStream.pipe(res) + finish event
    TmpFile = <<"/tmp/sunbeam_express_static_test.txt">>,
    ?H:call_method(Fs, <<"writeFileSync">>, [TmpFile, <<"static-file-from-beam">>]),
    FinishCell = sunbeam_rt:cell_new(false),
    InMsgProto = ?H:get(?H:get(Http, <<"IncomingMessage">>), <<"prototype">>),
    SrvResProto = ?H:get(?H:get(Http, <<"ServerResponse">>), <<"prototype">>),
    AppReqProto = ?H:call_method(ObjGlobal, <<"create">>, [InMsgProto]),
    AppResProto = ?H:call_method(ObjGlobal, <<"create">>, [SrvResProto]),
    ?H:set(AppReqProto, <<"customReqHelper">>, ?H:fn(fun(Self, _) -> ?H:get(Self, <<"method">>) end, <<"h">>)),
    ?H:set(AppResProto, <<"customResHelper">>, ?H:fn(fun(Self, A) ->
        ?H:call_method(Self, <<"setHeader">>, [<<"X-Helper">>, <<"yes">>]),
        ?H:call_method(Self, <<"end">>, [?H:arg(A, 0)])
    end, <<"r">>)),

    try
        Result = resolve_promise(sunbeam_rt:async_spawn(fun() ->
            Handler = ?H:fn(fun(_, A) ->
                Req = ?H:arg(A, 0),
                Res = ?H:arg(A, 1),
                %% Express-style prototype override
                ?H:call_method(ObjGlobal, <<"setPrototypeOf">>, [Req, AppReqProto]),
                ?H:call_method(ObjGlobal, <<"setPrototypeOf">>, [Res, AppResProto]),
                ?assertEqual(Req, ?H:get(Res, <<"req">>)),
                ?assertNotEqual(null, ?H:get(Req, <<"socket">>)),
                ?assertEqual(?H:get(Req, <<"socket">>), ?H:get(Req, <<"connection">>)),
                ?H:call_method(Res, <<"on">>, [<<"finish">>, ?H:fn(fun(_, _) ->
                    sunbeam_rt:cell_set(FinishCell, true),
                    undefined
                end, <<"onFin">>)]),
                Url = ?H:get(Req, <<"url">>),
                case Url of
                    <<"/echo">> ->
                        %% Simulate async middleware delay BEFORE body-parser reads req body!
                        ?H:call_method(Timers, <<"setTimeout">>, [?H:fn(fun(_, _) ->
                            BufCell = sunbeam_rt:cell_new(<<>>),
                            ?H:call_method(Req, <<"setEncoding">>, [<<"utf8">>]),
                            ?H:call_method(Req, <<"on">>, [<<"data">>, ?H:fn(fun(_, DA) ->
                                Prev = sunbeam_rt:cell_get(BufCell),
                                sunbeam_rt:cell_set(BufCell, <<Prev/binary, (?H:to_bin(?H:arg(DA, 0)))/binary>>),
                                undefined
                            end, <<"d">>)]),
                            ?H:call_method(Req, <<"on">>, [<<"end">>, ?H:fn(fun(_, _) ->
                                M = ?H:call_method(Req, <<"customReqHelper">>, []),
                                Body = sunbeam_rt:cell_get(BufCell),
                                ?H:call_method(Res, <<"appendHeader">>, [<<"X-Tag">>, <<"a">>]),
                                ?H:call_method(Res, <<"appendHeader">>, [<<"X-Tag">>, <<"b">>]),
                                ?H:call_method(Res, <<"customResHelper">>, [<<M/binary, ":", Body/binary>>]),
                                undefined
                            end, <<"e">>)]),
                            undefined
                        end, <<"delay">>), 10]);
                    <<"/static">> ->
                        RS = ?H:call_method(Fs, <<"createReadStream">>, [TmpFile]),
                        ?H:call_method(RS, <<"pipe">>, [Res]);
                    <<"/empty">> ->
                        ?H:set(Res, <<"statusCode">>, 204),
                        ?H:call_method(Res, <<"end">>, [])
                end,
                undefined
            end, <<"expressSim">>),
            Srv = ?H:call_method(Http, <<"createServer">>, [Handler]),
            {LP, ResL, _} = ?H:make_deferred(),
            ?H:call_method(Srv, <<"listen">>, [0, <<"127.0.0.1">>, ?H:fn(fun(_, _) -> ResL(ok), undefined end, <<"l">>)]),
            ok = sunbeam_rt:await(LP),
            PortBin = integer_to_binary(?H:get(?H:call_method(Srv, <<"address">>, []), <<"port">>)),
            Fetch = sunbeam_rt:get_global(<<"fetch">>),
            try
                R1 = sunbeam_rt:await(?H:call(Fetch, undefined, [
                    <<"http://127.0.0.1:", PortBin/binary, "/echo">>,
                    ?H:new_obj([{<<"method">>, <<"POST">>}, {<<"body">>, <<"{\"hello\":\"express\"}">>}])
                ])),
                T1 = sunbeam_rt:await(?H:call_method(R1, <<"text">>, [])),
                H1 = ?H:call_method(?H:get(R1, <<"headers">>), <<"get">>, [<<"x-helper">>]),

                R2 = sunbeam_rt:await(?H:call(Fetch, undefined, [<<"http://127.0.0.1:", PortBin/binary, "/static">>])),
                T2 = sunbeam_rt:await(?H:call_method(R2, <<"text">>, [])),

                R3 = sunbeam_rt:await(?H:call(Fetch, undefined, [<<"http://127.0.0.1:", PortBin/binary, "/empty">>])),
                S3 = ?H:get(R3, <<"status">>),
                {T1, H1, T2, S3}
            after
                ?H:call_method(Srv, <<"close">>, [])
            end
        end)),
        ?assertEqual({<<"POST:{\"hello\":\"express\"}">>, <<"yes">>, <<"static-file-from-beam">>, 204}, Result),
        ?assertEqual(true, sunbeam_rt:cell_get(FinishCell))
    after
        ?H:call_method(Fs, <<"rmSync">>, [TmpFile, ?H:new_obj([{<<"force">>, true}])])
    end.

beam_supervision_and_isolation_test() ->
    setup_rt(),
    sunbeam_node_sup:reset_stats(),
    Http = sunbeam_node_registry:import_node(<<"node:http">>),
    Net = sunbeam_node_registry:import_node(<<"node:net">>),
    Util = sunbeam_node_registry:import_node(<<"node:util">>),
    Crypto = sunbeam_node_registry:import_node(<<"node:crypto">>),
    Zlib = sunbeam_node_registry:import_node(<<"node:zlib">>),

    %% 1. HTTP server auto-supervision + sync/async "Let It Crash" fault isolation + 16-core parallel counter
    ReqCounter = sunbeam_rt:cell_new(0),
    HttpHandler = ?H:fn(fun(_, A) ->
        Req = ?H:arg(A, 0),
        Res = ?H:arg(A, 1),
        _ = sunbeam_rt:cell_post_incr(ReqCounter, 1),
        case ?H:get(Req, <<"url">>) of
            <<"/crash-sync">> ->
                sunbeam_rt:throw_js(?H:make_error(<<"Error">>, <<"sync boom">>));
            <<"/crash-async">> ->
                ?H:rejected_promise(?H:make_error(<<"Error">>, <<"async boom">>));
            <<"/ok">> ->
                ?H:call_method(Res, <<"writeHead">>, [200, ?H:new_obj([{<<"Content-Type">>, <<"text/plain">>}])]),
                ?H:call_method(Res, <<"end">>, [<<"alive">>]),
                undefined;
            _ ->
                ?H:call_method(Res, <<"writeHead">>, [404]),
                ?H:call_method(Res, <<"end">>, [<<"nope">>]),
                undefined
        end
    end, <<"httpIsolationHandler">>, 2),
    Server = ?H:call_method(Http, <<"createServer">>, [HttpHandler]),
    ?H:call_method(Server, <<"listen">>, [0, <<"127.0.0.1">>]),
    ?assert(is_pid(whereis(sunbeam_node_sup))),
    ?assert(length(supervisor:which_children(sunbeam_node_sup)) >= 2),
    #{supervised_servers := SupCnt} = sunbeam_node_sup:stats(),
    ?assert(SupCnt >= 1),

    Port = ?H:get(?H:call_method(Server, <<"address">>, []), <<"port">>),
    FetchCode = fun(Path) ->
        {ok, S} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 3000),
        ok = gen_tcp:send(S, <<"GET ", Path/binary, " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n">>),
        {ok, Raw} = recv_all_http(S, <<>>),
        gen_tcp:close(S),
        Raw
    end,

    SyncCrashResp = FetchCode(<<"/crash-sync">>),
    ?assertNotEqual(nomatch, binary:match(SyncCrashResp, <<"HTTP/1.1 500 Internal Server Error">>)),

    AsyncCrashResp = FetchCode(<<"/crash-async">>),
    ?assertNotEqual(nomatch, binary:match(AsyncCrashResp, <<"HTTP/1.1 500 Internal Server Error">>)),

    %% Server must still be 100% alive after both crashes — fire 16 concurrent /ok requests!
    Self = self(),
    lists:foreach(fun(I) ->
        spawn(fun() ->
            R = FetchCode(<<"/ok">>),
            Self ! {ok_req, I, binary:match(R, <<"alive">>) =/= nomatch}
        end)
    end, lists:seq(1, 16)),
    OkResults = [receive {ok_req, I, Ok} -> Ok after 5000 -> false end || I <- lists:seq(1, 16)],
    ?assertEqual(lists:duplicate(16, true), OkResults),
    ?assertEqual(18, sunbeam_rt:cell_get(ReqCounter)),
    #{requests_served := ReqsServed, crashes_isolated := CrashesIso} = sunbeam_node_sup:stats(),
    ?assert(ReqsServed >= 18),
    ?assert(CrashesIso >= 2),
    ?H:call_method(Server, <<"close">>, []),

    %% 2. TCP server auto-supervision + per-connection crash isolation
    TcpHandler = ?H:fn(fun(_, A) ->
        Sock = ?H:arg(A, 0),
        ?H:call_method(Sock, <<"on">>, [<<"data">>, ?H:fn(fun(_, DA) ->
            Chunk = sunbeam_node_buffer:get_bytes(?H:arg(DA, 0)),
            case Chunk of
                <<"CRASH">> ->
                    sunbeam_rt:throw_js(?H:make_error(<<"Error">>, <<"tcp boom">>));
                _ ->
                    ?H:call_method(Sock, <<"write">>, [<<"ECHO:", Chunk/binary>>]),
                    undefined
            end
        end, <<"onData">>, 1)]),
        undefined
    end, <<"tcpIsolationHandler">>, 1),
    TcpServer = ?H:call_method(Net, <<"createServer">>, [TcpHandler]),
    ?H:call_method(TcpServer, <<"listen">>, [0, <<"127.0.0.1">>]),
    TcpPort = ?H:get(?H:call_method(TcpServer, <<"address">>, []), <<"port">>),

    %% Client 1 crashes its handler -> its socket closes cleanly
    {ok, C1} = gen_tcp:connect("127.0.0.1", TcpPort, [binary, {active, false}], 3000),
    ok = gen_tcp:send(C1, <<"CRASH">>),
    ?assertEqual({error, closed}, gen_tcp:recv(C1, 0, 3000)),
    gen_tcp:close(C1),

    %% Client 2 connects to the SAME server and echoes cleanly!
    {ok, C2} = gen_tcp:connect("127.0.0.1", TcpPort, [binary, {active, false}], 3000),
    ok = gen_tcp:send(C2, <<"hello">>),
    ?assertEqual({ok, <<"ECHO:hello">>}, gen_tcp:recv(C2, 0, 3000)),
    gen_tcp:close(C2),
    #{crashes_isolated := CrashesIso2} = sunbeam_node_sup:stats(),
    ?assert(CrashesIso2 >= 3),
    ?H:call_method(TcpServer, <<"close">>, []),

    %% 3. Direct 16-core [util.promisify.custom] for crypto.pbkdf2 & zlib.gzip
    Pbkdf2Async = ?H:call_method(Util, <<"promisify">>, [?H:get(Crypto, <<"pbkdf2">>)]),
    GzipAsync = ?H:call_method(Util, <<"promisify">>, [?H:get(Zlib, <<"gzip">>)]),
    P1 = ?H:call(Pbkdf2Async, undefined, [<<"pass">>, <<"salt">>, 100, 16, <<"sha256">>]),
    DkBuf = sunbeam_rt:await(P1),
    ?assertEqual(16, byte_size(sunbeam_node_buffer:get_bytes(DkBuf))),
    P2 = ?H:call(GzipAsync, undefined, [<<"beam-parallel-gzip">>]),
    GzBuf = sunbeam_rt:await(P2),
    ?assertEqual(<<"beam-parallel-gzip">>, sunbeam_node_buffer:get_bytes(?H:call_method(Zlib, <<"gunzipSync">>, [GzBuf]))),
    ok.

recv_all_http(Sock, Acc) ->
    case gen_tcp:recv(Sock, 0, 3000) of
        {ok, Chunk} -> recv_all_http(Sock, <<Acc/binary, Chunk/binary>>);
        {error, closed} -> {ok, Acc};
        Err -> Err
    end.

streaming_sse_and_upgrade_test() ->
    setup_rt(),
    Http = sunbeam_node_registry:import_node(<<"node:http">>),

    %% 1. Streaming SSE: Event #1 arrives strictly before Event #2 is sent,
    %%    and early client disconnect triggers server req 'close'.
    Event2SentCell = sunbeam_rt:cell_new(0),
    {CloseProm, ResolveClose, _} = ?H:make_deferred(),
    SseHandler = ?H:fn(fun(_, A) ->
        Req = ?H:arg(A, 0),
        Res = ?H:arg(A, 1),
        case ?H:get(Req, <<"url">>) of
            <<"/sse">> ->
                ?H:call_method(Res, <<"writeHead">>, [200, ?H:new_obj([
                    {<<"Content-Type">>, <<"text/event-stream">>},
                    {<<"Cache-Control">>, <<"no-cache">>}
                ])]),
                ?H:call_method(Res, <<"flushHeaders">>, []),
                ?H:call_method(Res, <<"write">>, [<<"data: one\n\n">>]),
                spawn(fun() ->
                    timer:sleep(60),
                    sunbeam_rt:cell_set(Event2SentCell, erlang:system_time(millisecond)),
                    ?H:call_method(Res, <<"write">>, [<<"data: two\n\n">>]),
                    ?H:call_method(Res, <<"end">>, [])
                end),
                undefined;
            <<"/abort">> ->
                ?H:call_method(Res, <<"writeHead">>, [200, ?H:new_obj([
                    {<<"Content-Type">>, <<"text/event-stream">>}
                ])]),
                ?H:call_method(Res, <<"flushHeaders">>, []),
                ?H:call_method(Res, <<"write">>, [<<"data: hi\n\n">>]),
                ?H:call_method(Req, <<"on">>, [<<"close">>, ?H:fn(fun(_, _) ->
                    ResolveClose(true),
                    undefined
                end, <<"onClose">>, 0)]),
                undefined;
            _ ->
                ?H:call_method(Res, <<"writeHead">>, [404]),
                ?H:call_method(Res, <<"end">>, [<<"not found">>]),
                undefined
        end
    end, <<"sseHandler">>, 2),
    Server = ?H:call_method(Http, <<"createServer">>, [SseHandler]),
    %% Attach an 'upgrade' listener to test raw net.Socket handoff (ws@8.21.3 style)
    ?H:call_method(Server, <<"on">>, [<<"upgrade">>, ?H:fn(fun(_, A) ->
        _Req = ?H:arg(A, 0),
        Sock = ?H:arg(A, 1),
        ?assertEqual(true, ?H:get(Sock, <<"readable">>)),
        ?assertEqual(true, ?H:get(Sock, <<"writable">>)),
        ?H:call_method(Sock, <<"cork">>, []),
        ?H:call_method(Sock, <<"write">>, [<<"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n">>]),
        ?H:call_method(Sock, <<"uncork">>, []),
        ?H:call_method(Sock, <<"on">>, [<<"data">>, ?H:fn(fun(_, DA) ->
            B = sunbeam_node_buffer:get_bytes(?H:arg(DA, 0)),
            ?H:call_method(Sock, <<"write">>, [<<"UP:", B/binary>>]),
            undefined
        end, <<"upData">>, 1)]),
        undefined
    end, <<"onUpgrade">>, 3)]),
    ?H:call_method(Server, <<"listen">>, [0, <<"127.0.0.1">>]),
    Port = ?H:get(?H:call_method(Server, <<"address">>, []), <<"port">>),

    %% Verify SSE incremental arrival strictly BEFORE Event #2 is sent
    {ok, S1} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 3000),
    ok = gen_tcp:send(S1, <<"GET /sse HTTP/1.1\r\nHost: localhost\r\n\r\n">>),
    FirstData = recv_until_substr(S1, <<"data: one\n\n">>, <<>>),
    FirstArrival = erlang:system_time(millisecond),
    ?assertNotEqual(nomatch, binary:match(FirstData, <<"Transfer-Encoding: chunked">>)),
    %% Event #2 must not have been sent yet when Event #1 arrived!
    ?assertEqual(0, sunbeam_rt:cell_get(Event2SentCell)),
    RestData = recv_until_substr(S1, <<"0\r\n\r\n">>, FirstData),
    Event2Sent = sunbeam_rt:cell_get(Event2SentCell),
    ?assert(Event2Sent > 0),
    ?assert(FirstArrival < Event2Sent),
    ?assertNotEqual(nomatch, binary:match(RestData, <<"data: two\n\n">>)),
    gen_tcp:close(S1),

    %% Verify early client disconnect fires req.on('close') on the server
    {ok, S2} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 3000),
    ok = gen_tcp:send(S2, <<"GET /abort HTTP/1.1\r\nHost: localhost\r\n\r\n">>),
    _ = recv_until_substr(S2, <<"data: hi\n\n">>, <<>>),
    gen_tcp:close(S2),
    ?assertEqual(true, sunbeam_rt:await(CloseProm)),

    %% Verify HTTP 'upgrade' handoff to raw net.Socket
    {ok, S3} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}], 3000),
    ok = gen_tcp:send(S3, <<"GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n">>),
    UpResp = recv_until_substr(S3, <<"\r\n\r\n">>, <<>>),
    ?assertNotEqual(nomatch, binary:match(UpResp, <<"101 Switching Protocols">>)),
    ok = gen_tcp:send(S3, <<"ping">>),
    {ok, <<"UP:ping">>} = gen_tcp:recv(S3, 7, 3000),
    gen_tcp:close(S3),

    ?H:call_method(Server, <<"close">>, []),
    ok.

recv_until_substr(Sock, Needle, Acc) ->
    recv_until_substr(Sock, Needle, Acc, 150).

recv_until_substr(_Sock, _Needle, _Acc, 0) ->
    error(recv_until_substr_timeout);
recv_until_substr(Sock, Needle, Acc, Retries) ->
    case binary:match(Acc, Needle) of
        {_, _} -> Acc;
        nomatch ->
            case gen_tcp:recv(Sock, 0, 20) of
                {ok, Chunk} ->
                    recv_until_substr(Sock, Needle, <<Acc/binary, Chunk/binary>>, Retries);
                {error, timeout} ->
                    recv_until_substr(Sock, Needle, Acc, Retries - 1)
            end
    end.

wave17_cow_buffer_fast_fn_arena_test() ->
    setup_rt(),
    BufferMod = sunbeam_node_registry:import_node(<<"node:buffer">>),
    Buffer = ?H:get(BufferMod, <<"Buffer">>),
    EventsMod = sunbeam_node_registry:import_node(<<"node:events">>),
    EE = ?H:get(EventsMod, <<"EventEmitter">>),
    Util = sunbeam_node_registry:import_node(<<"node:util">>),

    %% 1. Zero-copy binary-backed Buffer.from + direct reads + shared subarray + COW promotion
    B1 = sunbeam_node_buffer:from_binary(<<"hello world">>),
    {ts_buf, Ref1} = B1,
    ?assert(maps:is_key(bin, sunbeam_js:get_heap(Ref1))),
    ?assertEqual(<<"hello world">>, ?H:call_method(B1, <<"toString">>, [])),
    ?assertEqual(11, ?H:call_method(Buffer, <<"byteLength">>, [<<"hello world">>])),
    ?assertEqual($h, ?H:call_method(B1, <<"readUInt8">>, [0])),
    ?assertEqual(6, ?H:call_method(B1, <<"indexOf">>, [<<"world">>])),
    ?assertEqual(true, ?H:call_method(B1, <<"includes">>, [<<"world">>])),
    ?assertEqual(true, ?H:call_method(B1, <<"equals">>, [sunbeam_node_buffer:from_binary(<<"hello world">>)])),
    %% Shared subarray before mutation
    Sub1 = ?H:call_method(B1, <<"subarray">>, [0, 5]),
    Sub2 = ?H:call_method(B1, <<"subarray">>, [2, 7]),
    ?assertEqual(true, ?H:call_method(Buffer, <<"isBuffer">>, [Sub1])),
    ?assertEqual(<<"hello">>, ?H:call_method(Sub1, <<"toString">>, [])),
    ?assertEqual(<<"llo w">>, ?H:call_method(Sub2, <<"toString">>, [])),
    %% Mutate Sub1 via writeUInt8 -> COW promotes shared backing & reflects in BOTH B1 and Sub2!
    ?assertEqual(3, ?H:call_method(Sub1, <<"writeUInt8">>, [$X, 2])),
    ?assertEqual(<<"heXlo world">>, ?H:call_method(B1, <<"toString">>, [])),
    ?assertEqual(<<"Xlo w">>, ?H:call_method(Sub2, <<"toString">>, [])),
    %% Buffer.from(existingBuf) must be an independent copy
    Copy1 = ?H:call_method(Buffer, <<"from">>, [B1]),
    ?H:call_method(Copy1, <<"writeUInt8">>, [$Z, 0]),
    ?assertEqual(<<"ZeXlo world">>, ?H:call_method(Copy1, <<"toString">>, [])),
    ?assertEqual(<<"heXlo world">>, ?H:call_method(B1, <<"toString">>, [])),
    %% FastBuffer-style slice chaining: new Buffer(buf.buffer, off, len)
    FB0 = sunbeam_node_buffer:from_binary(<<"ABCDEFGH">>),
    FB1 = ?H:construct(Buffer, [?H:get(FB0, <<"buffer">>), 2, 6]),
    ?assertEqual(<<"CDEFGH">>, ?H:call_method(FB1, <<"toString">>, [])),
    FB2 = ?H:construct(Buffer, [?H:get(FB1, <<"buffer">>), ?H:get(FB1, <<"byteOffset">>) + 2, 4]),
    ?assertEqual(<<"EFGH">>, ?H:call_method(FB2, <<"toString">>, [])),

    %% 2. {ts_fast_fn, ...} in EventEmitter, is_callable, util.inspect
    FastCell = sunbeam_rt:cell_new(0),
    FastFn = {ts_fast_fn, direct2, fun(A, B) ->
        sunbeam_rt:cell_set(FastCell, A + B),
        A + B
    end, <<"addFast">>, 2},
    ?assertEqual(true, ?H:is_callable(FastFn)),
    ?assertEqual(<<"[Function: addFast]">>, ?H:call_method(Util, <<"inspect">>, [FastFn])),
    Emitter = ?H:construct(EE, []),
    ?H:call_method(Emitter, <<"on">>, [<<"sum">>, FastFn]),
    ?assertEqual(true, sunbeam_node_events:emit2(Emitter, <<"sum">>, 19, 23)),
    ?assertEqual(42, sunbeam_rt:cell_get(FastCell)),

    %% 3. Arena pdict obj_state sync + escape flush
    sunbeam_rt:begin_req_arena(),
    LocalObj = ?H:new_obj([]),
    ?H:obj_state_put(test_tag, LocalObj, {hello, 123}),
    ?assertEqual({hello, 123}, ?H:obj_state_get(test_tag, LocalObj)),
    ?H:flush_arena_node_state(),
    sunbeam_rt:end_req_arena(true),
    %% After arena handoff, reading from Tab still finds the flushed state!
    ?assertEqual({hello, 123}, ?H:obj_state_get(test_tag, LocalObj)),
    ok.
