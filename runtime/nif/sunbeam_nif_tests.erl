%%%-------------------------------------------------------------------
%%% @doc Comprehensive EUnit & microbenchmark suite for `sunbeam_nif`.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_nif_tests).

-include_lib("eunit/include/eunit.hrl").

-export([bench/0]).

%%====================================================================
%% 0. Module Loaded
%%====================================================================

loaded_test() ->
    ?assertEqual(true, sunbeam_nif:is_loaded()).

%%====================================================================
%% 1. Direct POSIX fs NIFs
%%====================================================================

fs_basic_test() ->
    TmpDir = <<"/tmp/sunbeam_nif_test_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    ok = file:make_dir(binary_to_list(TmpDir)),
    try
        File = <<TmpDir/binary, "/hello.txt">>,
        Link = <<TmpDir/binary, "/hello.link">>,
        BigFile = <<TmpDir/binary, "/big.bin">>,
        EmptyFile = <<TmpDir/binary, "/empty.bin">>,
        Missing = <<TmpDir/binary, "/does_not_exist">>,

        ?assertEqual(false, sunbeam_nif:fs_exists(File)),
        ?assertEqual({error, enoent}, sunbeam_nif:fs_read_file(Missing)),
        ?assertEqual({error, enoent}, sunbeam_nif:fs_stat(Missing)),
        ?assertEqual({error, enoent}, sunbeam_nif:fs_lstat(Missing)),

        %% Embedded NUL byte rejected
        ?assertEqual({error, einval}, sunbeam_nif:fs_read_file(<<"/tmp/a", 0, "b">>)),
        ?assertEqual(false, sunbeam_nif:fs_exists(<<"/tmp/a", 0, "b">>)),

        %% Write + read + append small file (inline fast path)
        ?assertEqual(ok, sunbeam_nif:fs_write_file(File, <<"hello">>)),
        ?assertEqual(true, sunbeam_nif:fs_exists(File)),
        ?assertEqual({ok, <<"hello">>}, sunbeam_nif:fs_read_file(File)),
        ?assertEqual(ok, sunbeam_nif:fs_append_file(File, <<" world">>)),
        ?assertEqual({ok, <<"hello world">>}, sunbeam_nif:fs_read_file(File)),

        %% Empty file
        ?assertEqual(ok, sunbeam_nif:fs_write_file(EmptyFile, <<>>)),
        ?assertEqual({ok, <<>>}, sunbeam_nif:fs_read_file(EmptyFile)),

        %% Large file crossing dirty-IO threshold (> 256KB)
        BigData = sunbeam_nif:buf_fill(512 * 1024, <<"0123456789abcdef">>),
        ?assertEqual(ok, sunbeam_nif:fs_write_file(BigFile, BigData)),
        ?assertEqual({ok, BigData}, sunbeam_nif:fs_read_file(BigFile)),

        %% Reading a directory yields {error, eisdir}
        ?assertEqual({error, eisdir}, sunbeam_nif:fs_read_file(TmpDir)),

        %% stat & stat_full on regular file and directory
        {ok, {regular, 11, Mode, _Uid, _Gid, Atime, Mtime, Ctime, Btime}} = sunbeam_nif:fs_stat(File),
        ?assert(Mode > 0),
        ?assert(is_float(Atime) andalso Atime > 1.0e12),
        ?assert(is_float(Mtime) andalso Mtime > 1.0e12),
        ?assert(is_float(Ctime) andalso Ctime > 1.0e12),
        ?assert(is_float(Btime) andalso Btime > 1.0e12),

        {ok, {regular, 11, _, _, _, _, _, _, _, _Dev, Ino, Nlink, _Rdev, Blksize, _Blocks}} =
            sunbeam_nif:fs_stat_full(File),
        ?assert(Ino > 0),
        ?assertEqual(1, Nlink),
        ?assert(Blksize > 0),

        {ok, {directory, _, _, _, _, _, _, _, _}} = sunbeam_nif:fs_stat(TmpDir),

        %% Symlink: lstat -> symlink, stat -> regular
        ok = file:make_symlink(binary_to_list(File), binary_to_list(Link)),
        {ok, {symlink, _, _, _, _, _, _, _, _}} = sunbeam_nif:fs_lstat(Link),
        {ok, {regular, 11, _, _, _, _, _, _, _}} = sunbeam_nif:fs_stat(Link),
        {ok, {symlink, _, _, _, _, _, _, _, _, _, _, _, _, _, _}} = sunbeam_nif:fs_lstat_full(Link),

        %% readdir
        {ok, Entries} = sunbeam_nif:fs_readdir(TmpDir),
        ?assertEqual(
            [<<"big.bin">>, <<"empty.bin">>, <<"hello.link">>, <<"hello.txt">>],
            lists:sort(Entries)
        ),

        %% Virtual 0-size /proc file if present on Linux
        case sunbeam_nif:fs_exists(<<"/proc/version">>) of
            true ->
                {ok, ProcVer} = sunbeam_nif:fs_read_file(<<"/proc/version">>),
                ?assert(byte_size(ProcVer) > 0);
            false ->
                ok
        end
    after
        _ = file:del_dir_r(binary_to_list(TmpDir))
    end.

%%====================================================================
%% 2. SIMD / Native Buffer NIFs
%%====================================================================

buf_hex_test() ->
    ?assertEqual(<<>>, sunbeam_nif:buf_hex_encode(<<>>)),
    ?assertEqual(<<"0001020a0f10feff">>, sunbeam_nif:buf_hex_encode(<<0,1,2,10,15,16,254,255>>)),
    ?assertEqual(<<"68656c6c6f">>, sunbeam_nif:buf_hex_encode(<<"hello">>)),

    ?assertEqual(<<>>, sunbeam_nif:buf_hex_decode(<<>>)),
    ?assertEqual(<<"hello">>, sunbeam_nif:buf_hex_decode(<<"68656c6c6f">>)),
    ?assertEqual(<<"hello">>, sunbeam_nif:buf_hex_decode(<<"68656C6C6F">>)),
    %% Node.js v24 exact semantics: stop at first invalid char or odd trailing char
    ?assertEqual(<<"ab">>, sunbeam_nif:buf_hex_decode(<<"6162zz6364">>)),
    ?assertEqual(<<"ab">>, sunbeam_nif:buf_hex_decode(<<"61626">>)),
    ?assertEqual(<<>>, sunbeam_nif:buf_hex_decode(<<"z6162">>)).

buf_b64_test() ->
    ?assertEqual(<<>>, sunbeam_nif:buf_b64_encode(<<>>, false)),
    ?assertEqual(<<>>, sunbeam_nif:buf_b64_encode(<<>>, true)),
    ?assertEqual(<<"Zg==">>, sunbeam_nif:buf_b64_encode(<<"f">>, false)),
    ?assertEqual(<<"Zm8=">>, sunbeam_nif:buf_b64_encode(<<"fo">>, false)),
    ?assertEqual(<<"Zm9v">>, sunbeam_nif:buf_b64_encode(<<"foo">>, false)),
    ?assertEqual(<<"Zg">>, sunbeam_nif:buf_b64_encode(<<"f">>, true)),
    ?assertEqual(<<"Zm8">>, sunbeam_nif:buf_b64_encode(<<"fo">>, true)),
    %% +/ -> -_ in base64url
    Raw = <<251, 255, 254>>,
    ?assertEqual(<<"+//+">>, sunbeam_nif:buf_b64_encode(Raw, false)),
    ?assertEqual(<<"-__-">>, sunbeam_nif:buf_b64_encode(Raw, true)),

    %% Roundtrip + lenient decode (whitespace, unpadded, base64url)
    ?assertEqual(<<"Hello">>, sunbeam_nif:buf_b64_decode(<<"SGVs bG8=">>, false)),
    ?assertEqual(<<"hello">>, sunbeam_nif:buf_b64_decode(<<"aGVsbG8">>, false)),
    ?assertEqual(Raw, sunbeam_nif:buf_b64_decode(<<"-__-">>, true)),
    ?assertEqual(<<16#48,16#65,16#6c,16#f9,16#b1,16#bc>>,
                 sunbeam_nif:buf_b64_decode(<<"SGVs-bG8_">>, true)),
    Big = crypto:strong_rand_bytes(10007),
    ?assertEqual(Big, sunbeam_nif:buf_b64_decode(sunbeam_nif:buf_b64_encode(Big, false), false)),
    ?assertEqual(Big, sunbeam_nif:buf_b64_decode(sunbeam_nif:buf_b64_encode(Big, true), true)).

buf_search_swap_fill_cmp_concat_test() ->
    %% indexOf / lastIndexOf
    ?assertEqual(6, sunbeam_nif:buf_index_of(<<"hello world world">>, <<"world">>, 0)),
    ?assertEqual(12, sunbeam_nif:buf_index_of(<<"hello world world">>, <<"world">>, 7)),
    ?assertEqual(-1, sunbeam_nif:buf_index_of(<<"hello world">>, <<"xyz">>, 0)),
    ?assertEqual(2, sunbeam_nif:buf_index_of(<<"hello">>, <<"l">>, 0)),
    ?assertEqual(3, sunbeam_nif:buf_index_of(<<"hello">>, <<"l">>, -2)),
    ?assertEqual(3, sunbeam_nif:buf_index_of(<<"hello">>, <<>>, 3)),
    ?assertEqual(5, sunbeam_nif:buf_index_of(<<"hello">>, <<>>, 99)),
    ?assertEqual(12, sunbeam_nif:buf_last_index_of(<<"hello world world">>, <<"world">>, 100)),
    ?assertEqual(6, sunbeam_nif:buf_last_index_of(<<"hello world world">>, <<"world">>, 11)),

    %% swap16 / swap32 / swap64
    ?assertEqual(<<2,1,4,3>>, sunbeam_nif:buf_swap16(<<1,2,3,4>>)),
    ?assertEqual(<<4,3,2,1,8,7,6,5>>, sunbeam_nif:buf_swap32(<<1,2,3,4,5,6,7,8>>)),
    ?assertEqual(<<8,7,6,5,4,3,2,1>>, sunbeam_nif:buf_swap64(<<1,2,3,4,5,6,7,8>>)),
    ?assertError(badarg, sunbeam_nif:buf_swap16(<<1,2,3>>)),
    ?assertError(badarg, sunbeam_nif:buf_swap32(<<1,2,3>>)),
    ?assertError(badarg, sunbeam_nif:buf_swap64(<<1,2,3,4>>)),

    %% fill
    ?assertEqual(<<>>, sunbeam_nif:buf_fill(0, <<"abc">>)),
    ?assertEqual(<<0,0,0,0>>, sunbeam_nif:buf_fill(4, <<>>)),
    ?assertEqual(<<"aaaaa">>, sunbeam_nif:buf_fill(5, <<"a">>)),
    ?assertEqual(<<"abcabcab">>, sunbeam_nif:buf_fill(8, <<"abc">>)),
    ?assertEqual(<<"ab">>, sunbeam_nif:buf_fill(2, <<"abcdef">>)),

    %% compare
    ?assertEqual(0, sunbeam_nif:buf_compare(<<"abc">>, <<"abc">>)),
    ?assertEqual(-1, sunbeam_nif:buf_compare(<<"abc">>, <<"abd">>)),
    ?assertEqual(1, sunbeam_nif:buf_compare(<<"abd">>, <<"abc">>)),
    ?assertEqual(-1, sunbeam_nif:buf_compare(<<"ab">>, <<"abc">>)),
    ?assertEqual(1, sunbeam_nif:buf_compare(<<"abc">>, <<"ab">>)),

    %% concat
    ?assertEqual(<<>>, sunbeam_nif:buf_concat([])),
    ?assertEqual(<<"only">>, sunbeam_nif:buf_concat([<<"only">>])),
    ?assertEqual(<<"abcdef">>, sunbeam_nif:buf_concat([<<"ab">>, <<>>, <<"cd">>, <<"ef">>])).

%%====================================================================
%% 3. Native path, querystring & url NIFs
%%====================================================================

path_posix_test() ->
    %% normalize
    ?assertEqual(<<".">>, sunbeam_nif:path_posix_normalize(<<>>)),
    ?assertEqual(<<".">>, sunbeam_nif:path_posix_normalize(<<".">>)),
    ?assertEqual(<<"./">>, sunbeam_nif:path_posix_normalize(<<"./">>)),
    ?assertEqual(<<"/">>, sunbeam_nif:path_posix_normalize(<<"/">>)),
    ?assertEqual(<<"/">>, sunbeam_nif:path_posix_normalize(<<"/..">>)),
    ?assertEqual(<<"/">>, sunbeam_nif:path_posix_normalize(<<"/../">>)),
    ?assertEqual(<<"/foo/bar/baz/asdf">>, sunbeam_nif:path_posix_normalize(<<"/foo/bar//baz/asdf/quux/..">>)),
    ?assertEqual(<<"/foo/bar/baz/asdf/">>, sunbeam_nif:path_posix_normalize(<<"/foo/bar//baz/asdf/quux/../">>)),
    ?assertEqual(<<"../../a">>, sunbeam_nif:path_posix_normalize(<<"../../a">>)),
    ?assertEqual(<<"..">>, sunbeam_nif:path_posix_normalize(<<"foo/../..">>)),

    %% join
    ?assertEqual(<<".">>, sunbeam_nif:path_posix_join([])),
    ?assertEqual(<<".">>, sunbeam_nif:path_posix_join([<<>>, <<>>])),
    ?assertEqual(<<"/foo/bar/baz/asdf">>, sunbeam_nif:path_posix_join([<<"/foo">>, <<"bar">>, <<"baz/asdf">>, <<"quux">>, <<"..">>])),
    ?assertEqual(<<"a/b">>, sunbeam_nif:path_posix_join([<<"a">>, <<>>, <<"b">>])),

    %% dirname
    ?assertEqual(<<".">>, sunbeam_nif:path_posix_dirname(<<>>)),
    ?assertEqual(<<"/">>, sunbeam_nif:path_posix_dirname(<<"/">>)),
    ?assertEqual(<<"/">>, sunbeam_nif:path_posix_dirname(<<"/a">>)),
    ?assertEqual(<<"//">>, sunbeam_nif:path_posix_dirname(<<"//foo">>)),
    ?assertEqual(<<"/a/b">>, sunbeam_nif:path_posix_dirname(<<"/a/b/c">>)),
    ?assertEqual(<<"/a/b">>, sunbeam_nif:path_posix_dirname(<<"/a/b/c/">>)),
    ?assertEqual(<<".">>, sunbeam_nif:path_posix_dirname(<<"foo">>)),

    %% basename (verified against Node v24.22.3)
    ?assertEqual(<<"bbb">>, sunbeam_nif:path_posix_basename(<<"/aaa/bbb">>, <<"bbb">>)),
    ?assertEqual(<<>>, sunbeam_nif:path_posix_basename(<<"bbb">>, <<"bbb">>)),
    ?assertEqual(<<"aaa">>, sunbeam_nif:path_posix_basename(<<"aaa/">>, <<"aaa">>)),
    ?assertEqual(<<"bbb">>, sunbeam_nif:path_posix_basename(<<"/aaa/bbb">>, <<"/bbb">>)),
    ?assertEqual(<<"bbb">>, sunbeam_nif:path_posix_basename(<<"/aaa/bbb.js">>, <<".js">>)),
    ?assertEqual(<<"bbb.js">>, sunbeam_nif:path_posix_basename(<<"/aaa/bbb.js">>, undefined)),
    ?assertEqual(<<>>, sunbeam_nif:path_posix_basename(<<"///">>, <<>>)),

    %% extname (verified against Node v24.22.3)
    ?assertEqual(<<>>, sunbeam_nif:path_posix_extname(<<".bashrc">>)),
    ?assertEqual(<<>>, sunbeam_nif:path_posix_extname(<<"..">>)),
    ?assertEqual(<<>>, sunbeam_nif:path_posix_extname(<<".">>)),
    ?assertEqual(<<".">>, sunbeam_nif:path_posix_extname(<<"index.">>)),
    ?assertEqual(<<".html">>, sunbeam_nif:path_posix_extname(<<"index.html">>)),
    ?assertEqual(<<".foo">>, sunbeam_nif:path_posix_extname(<<"..foo">>)),
    ?assertEqual(<<".">>, sunbeam_nif:path_posix_extname(<<".a.">>)),
    ?assertEqual(<<>>, sunbeam_nif:path_posix_extname(<<"a/b/..">>)).

querystring_test() ->
    ?assertEqual(<<"a%20b!~*()'-_.%2B%25%2F">>, sunbeam_nif:qs_escape(<<"a b!~*()'-_.+%/">>)),
    ?assertEqual(<<"plain_text-123.ok">>, sunbeam_nif:qs_escape(<<"plain_text-123.ok">>)),
    %% Lone surrogate -> error
    ?assertEqual(error, sunbeam_nif:qs_escape(<<16#ED, 16#A0, 16#80>>)),
    ?assertEqual(error, sunbeam_nif:qs_escape(<<16#ED, 16#B0, 16#80>>)),
    %% Valid WTF-8 surrogate pair U+D83D U+DE00 -> U+1F600 -> %F0%9F%98%80
    ?assertEqual(<<"%F0%9F%98%80">>, sunbeam_nif:qs_escape(<<16#ED, 16#A0, 16#BD, 16#ED, 16#B8, 16#80>>)),

    %% unescape/1 (Node qs.unescape keeps '+') vs unescape/2 (decodeSpaces=true)
    ?assertEqual(<<"a+b c%2G%2">>, sunbeam_nif:qs_unescape(<<"a+b%20c%2G%2">>)),
    ?assertEqual(<<"a b c%2G%2">>, sunbeam_nif:qs_unescape(<<"a+b%20c%2G%2">>, true)),

    %% parse
    ?assertEqual(
        [{<<"a">>, <<"1 2">>}, {<<"b">>, <<"hello world">>}, {<<"c">>, <<>>}, {<<"a">>, <<"3">>}],
        sunbeam_nif:qs_parse(<<"a=1+2&b=hello%20world&&c&a=3">>, <<"&">>, <<"=">>, 1000)
    ),
    %% maxKeys limit
    ?assertEqual(
        [{<<"a">>, <<"1">>}, {<<"b">>, <<"2">>}],
        sunbeam_nif:qs_parse(<<"a=1&b=2&c=3">>, <<"&">>, <<"=">>, 2)
    ),
    %% custom sep & eq
    ?assertEqual(
        [{<<"k1">>, <<"v1">>}, {<<"k2">>, <<"v2">>}],
        sunbeam_nif:qs_parse(<<"k1::v1;;k2::v2">>, <<";;">>, <<"::">>, 0)
    ).

url_parse_fast_test() ->
    M1 = sunbeam_nif:url_parse_fast(<<"https://user:pass@EXAMPLE.COM:443/a/b/../c?x=1&y=2#top">>),
    ?assertEqual(#{
        protocol => <<"https:">>,
        username => <<"user">>,
        password => <<"pass">>,
        hostname => <<"example.com">>,
        port => <<>>,
        host => <<"example.com">>,
        origin => <<"https://example.com">>,
        pathname => <<"/a/c">>,
        search => <<"?x=1&y=2">>,
        hash => <<"#top">>,
        href => <<"https://user:pass@example.com/a/c?x=1&y=2#top">>,
        has_authority => true
    }, M1),

    M2 = sunbeam_nif:url_parse_fast(<<"http://127.0.0.1:8080">>),
    ?assertEqual(#{
        protocol => <<"http:">>,
        username => <<>>,
        password => <<>>,
        hostname => <<"127.0.0.1">>,
        port => <<"8080">>,
        host => <<"127.0.0.1:8080">>,
        origin => <<"http://127.0.0.1:8080">>,
        pathname => <<"/">>,
        search => <<>>,
        hash => <<>>,
        href => <<"http://127.0.0.1:8080/">>,
        has_authority => true
    }, M2),

    M3 = sunbeam_nif:url_parse_fast(<<"file:///tmp/test.txt">>),
    ?assertEqual(<<"file:">>, maps:get(protocol, M3)),
    ?assertEqual(<<"null">>, maps:get(origin, M3)),
    ?assertEqual(<<"/tmp/test.txt">>, maps:get(pathname, M3)),

    %% Exotic inputs cleanly return `error` so Erlang WHATWG parser handles them
    ?assertEqual(error, sunbeam_nif:url_parse_fast(<<"http://[::1]:8080/">>)),
    ?assertEqual(error, sunbeam_nif:url_parse_fast(<<"https://example.com/café"/utf8>>)),
    ?assertEqual(error, sunbeam_nif:url_parse_fast(<<"custom:opaque">>)),
    ?assertEqual(error, sunbeam_nif:url_parse_fast(<<"not a url">>)),
    ?assertEqual(error, sunbeam_nif:url_parse_fast(<<"http://example.com:99999/">>)).

%%====================================================================
%% 4. Native Multi-Core crypto & zlib NIFs
%%====================================================================

crypto_test() ->
    %% SHA-256 small (inline) & large (dirty CPU)
    ?assertEqual(crypto:hash(sha256, <<>>), sunbeam_nif:crypto_sha256(<<>>)),
    ?assertEqual(crypto:hash(sha256, <<"hello world">>), sunbeam_nif:crypto_sha256(<<"hello world">>)),
    Big = sunbeam_nif:buf_fill(128 * 1024, <<"crypto-test-payload!">>),
    ?assertEqual(crypto:hash(sha256, Big), sunbeam_nif:crypto_sha256(Big)),

    %% General hash & HMAC
    ?assertEqual({ok, crypto:hash(sha512, <<"abc">>)}, sunbeam_nif:crypto_hash(sha512, <<"abc">>)),
    ?assertEqual({ok, crypto:mac(hmac, sha256, <<"key">>, <<"data">>)},
                 sunbeam_nif:crypto_hmac(sha256, <<"key">>, <<"data">>)),
    ?assertEqual({ok, crypto:mac(hmac, sha512, <<"key">>, Big)},
                 sunbeam_nif:crypto_hmac(sha512, <<"key">>, Big)),
    ?assertEqual({error, unsupported_algorithm}, sunbeam_nif:crypto_hmac(bogus, <<"k">>, <<"d">>)),

    %% PBKDF2 small (inline) & heavy (dirty CPU)
    ?assertEqual({ok, crypto:pbkdf2_hmac(sha256, <<"password">>, <<"salt">>, 10, 32)},
                 sunbeam_nif:crypto_pbkdf2(sha256, <<"password">>, <<"salt">>, 10, 32)),
    ?assertEqual({ok, crypto:pbkdf2_hmac(sha512, <<"password">>, <<"salt">>, 5000, 64)},
                 sunbeam_nif:crypto_pbkdf2(sha512, <<"password">>, <<"salt">>, 5000, 64)),

    %% AES-128/192/256-GCM encrypt & decrypt (inline & dirty CPU)
    lists:foreach(fun(KeySize) ->
        Key = crypto:strong_rand_bytes(KeySize),
        Iv = crypto:strong_rand_bytes(12),
        Aad = <<"auth-header">>,
        Plain = <<"secret message payload">>,
        {ok, Ct, Tag} = sunbeam_nif:crypto_aes_gcm_enc(Key, Iv, Plain, Aad, 16),
        ?assertEqual(byte_size(Plain), byte_size(Ct)),
        ?assertEqual(16, byte_size(Tag)),
        ?assertEqual({ok, Plain}, sunbeam_nif:crypto_aes_gcm_dec(Key, Iv, Ct, Aad, Tag, 16)),
        %% Tampered tag must fail auth
        <<FirstByte, RestTag/binary>> = Tag,
        BadTag = <<(FirstByte bxor 1), RestTag/binary>>,
        ?assertEqual({error, auth_failed}, sunbeam_nif:crypto_aes_gcm_dec(Key, Iv, Ct, Aad, BadTag, 16))
    end, [16, 24, 32]),

    %% Large AES-256-GCM (dirty CPU)
    Key32 = crypto:strong_rand_bytes(32),
    Iv12 = crypto:strong_rand_bytes(12),
    {ok, BigCt, BigTag} = sunbeam_nif:crypto_aes_gcm_enc(Key32, Iv12, Big, <<"aad">>, 16),
    ?assertEqual({ok, Big}, sunbeam_nif:crypto_aes_gcm_dec(Key32, Iv12, BigCt, <<"aad">>, BigTag, 16)).

zlib_test() ->
    Small = <<"Hello, sunbeam native zlib NIF! Hello, sunbeam native zlib NIF!">>,
    Large = sunbeam_nif:buf_fill(128 * 1024, <<"The quick brown fox jumps over the lazy dog.\n">>),

    lists:foreach(fun(Payload) ->
        %% gzip / gunzip / unzip
        {ok, Gz} = sunbeam_nif:zlib_gzip(Payload, -1),
        ?assertEqual({ok, Payload}, sunbeam_nif:zlib_gunzip(Gz)),
        ?assertEqual({ok, Payload}, sunbeam_nif:zlib_unzip(Gz)),
        %% Verify compatibility with OTP zlib:gunzip/1
        ?assertEqual(Payload, zlib:gunzip(Gz)),

        %% deflate / inflate / unzip
        {ok, Def} = sunbeam_nif:zlib_deflate(Payload, 6),
        ?assertEqual({ok, Payload}, sunbeam_nif:zlib_inflate(Def)),
        ?assertEqual({ok, Payload}, sunbeam_nif:zlib_unzip(Def)),
        ?assertEqual(Payload, zlib:uncompress(Def)),

        %% raw deflate / inflate
        {ok, Raw} = sunbeam_nif:zlib_deflate_raw(Payload, 6),
        ?assertEqual({ok, Payload}, sunbeam_nif:zlib_inflate_raw(Raw))
    end, [<<>>, Small, Large]),

    %% Concatenated gzip members
    {ok, Gz1} = sunbeam_nif:zlib_gzip(<<"part1-">>, 6),
    {ok, Gz2} = sunbeam_nif:zlib_gzip(<<"part2">>, 6),
    ?assertEqual({ok, <<"part1-part2">>}, sunbeam_nif:zlib_gunzip(<<Gz1/binary, Gz2/binary>>)),

    %% Invalid / corrupted data
    ?assertMatch({error, _}, sunbeam_nif:zlib_gunzip(<<"not gzip data">>)),
    ?assertMatch({error, _}, sunbeam_nif:zlib_inflate(<<"not zlib data">>)),
    ?assertEqual({error, invalid_level}, sunbeam_nif:zlib_gzip(<<"hi">>, 99)).

%%====================================================================
%% 5. Native util / text helpers
%%====================================================================

strip_vt_and_utf8_test() ->
    ?assertEqual(<<"plain text">>, sunbeam_nif:strip_vt(<<"plain text">>)),
    ?assertEqual(<<"hello">>, sunbeam_nif:strip_vt(<<"\e[31mhello\e[0m">>)),
    ?assertEqual(<<"world">>, sunbeam_nif:strip_vt(<<27, "]0;title", 7, "world">>)),
    ?assertEqual(<<"world">>, sunbeam_nif:strip_vt(<<"\e]0;title\e\\world">>)),
    ?assertEqual(<<"hi">>, sunbeam_nif:strip_vt(<<16#C2, 16#9B, "31mhi", 16#C2, 16#9B, "0m">>)),

    %% UTF-8 valid (zero-copy) & invalid replacement (maximal subpart U+FFFD)
    Valid = <<"Hello, 世界! 🚀"/utf8>>,
    ?assertEqual(Valid, sunbeam_nif:utf8_valid_replace(Valid)),
    Rep = <<16#EF, 16#BF, 16#BD>>,
    %% Invalid single byte
    ?assertEqual(<<"a", Rep/binary, "b">>, sunbeam_nif:utf8_valid_replace(<<"a", 16#FF, "b">>)),
    %% Overlong 2-byte NUL (C0 80) -> two U+FFFD
    ?assertEqual(<<Rep/binary, Rep/binary>>, sunbeam_nif:utf8_valid_replace(<<16#C0, 16#80>>)),
    %% Surrogate U+D800 (ED A0 80) -> three U+FFFD
    ?assertEqual(<<Rep/binary, Rep/binary, Rep/binary>>,
                 sunbeam_nif:utf8_valid_replace(<<16#ED, 16#A0, 16#80>>)),
    %% Truncated valid 3-byte prefix (E2 82) -> single U+FFFD (maximal subpart!)
    ?assertEqual(Rep, sunbeam_nif:utf8_valid_replace(<<16#E2, 16#82>>)),
    %% Truncated valid 3-byte prefix followed by ASCII 'x' -> single U+FFFD + 'x'
    ?assertEqual(<<Rep/binary, "x">>, sunbeam_nif:utf8_valid_replace(<<16#E2, 16#82, "x">>)).

utf16_and_ascii_test() ->
    %% is_ascii & utf16_len
    ?assertEqual(true, sunbeam_nif:is_ascii(<<"hello world 0123456789!@#$%^&*()">>)),
    ?assertEqual(false, sunbeam_nif:is_ascii(<<"hello 世界"/utf8>>)),
    ?assertEqual(0, sunbeam_nif:utf16_len(<<>>)),
    ?assertEqual(32, sunbeam_nif:utf16_len(<<"01234567890123456789012345678901">>)),
    %% "a" (1) + "世" (1) + "🚀" (2) + "b" (1) = 5 UTF-16 code units
    Uni = <<"a世🚀b"/utf8>>,
    ?assertEqual(5, sunbeam_nif:utf16_len(Uni)),
    %% Lone WTF-8 surrogate counts as 1 UTF-16 code unit
    ?assertEqual(2, sunbeam_nif:utf16_len(<<"a", 16#ED, 16#A0, 16#80>>)),

    %% ascii_lowercase
    ?assertEqual(<<"content-type">>, sunbeam_nif:ascii_lowercase(<<"Content-Type">>)),
    ?assertEqual(<<"already-lower-0123456789-abcdefghijklmnopqrstuvwxyz">>,
                 sunbeam_nif:ascii_lowercase(<<"already-lower-0123456789-abcdefghijklmnopqrstuvwxyz">>)),
    ?assertEqual(<<"x-custom-header-with-long-ascii-name-0123456789">>,
                 sunbeam_nif:ascii_lowercase(<<"X-CUSTOM-HEADER-WITH-LONG-ASCII-NAME-0123456789">>)),

    %% utf16_char_code_at
    ?assertEqual($a, sunbeam_nif:utf16_char_code_at(Uni, 0)),
    ?assertEqual(16#4E16, sunbeam_nif:utf16_char_code_at(Uni, 1)),
    ?assertEqual(16#D83D, sunbeam_nif:utf16_char_code_at(Uni, 2)),
    ?assertEqual(16#DE80, sunbeam_nif:utf16_char_code_at(Uni, 3)),
    ?assertEqual($b, sunbeam_nif:utf16_char_code_at(Uni, 4)),
    ?assertEqual(undefined, sunbeam_nif:utf16_char_code_at(Uni, 5)),
    ?assertEqual(undefined, sunbeam_nif:utf16_char_code_at(Uni, -1)),

    %% utf16_slice
    ?assertEqual(<<"llo">>, sunbeam_nif:utf16_slice(<<"hello world">>, 2, 5)),
    ?assertEqual(<<"世🚀"/utf8>>, sunbeam_nif:utf16_slice(Uni, 1, 4)),
    ?assertEqual(<<"🚀b"/utf8>>, sunbeam_nif:utf16_slice(Uni, 2, 10)).

sqlite_native_test() ->
    ?assertEqual(true, sunbeam_nif:sqlite_available()),
    {ok, Db} = sunbeam_nif:sqlite_open(<<":memory:">>),
    ok = sunbeam_nif:sqlite_exec(Db, <<
        "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, score REAL, raw BLOB, note TEXT);"
    >>),

    {ok, Ins} = sunbeam_nif:sqlite_prepare(Db, <<"INSERT INTO users (name, score, raw, note) VALUES (?, ?, ?, ?)">>),
    ?assertEqual({ok, 1, 1}, sunbeam_nif:sqlite_run(Ins, [<<"Alice">>, 95.5, {blob, <<1,2,3>>}, null])),
    ?assertEqual({ok, 1, 2}, sunbeam_nif:sqlite_run(Ins, [<<"Bob">>, 80, {blob, <<>>}, <<"ok">>])),

    {ok, GetByName} = sunbeam_nif:sqlite_prepare(Db, <<"SELECT id, name, score, raw, note FROM users WHERE name = ?">>),
    ?assertEqual(
        {ok, [{<<"id">>, 1}, {<<"name">>, <<"Alice">>}, {<<"score">>, 95.5}, {<<"raw">>, {blob, <<1,2,3>>}}, {<<"note">>, null}]},
        sunbeam_nif:sqlite_get(GetByName, [<<"Alice">>])
    ),
    ?assertEqual(
        {ok, #{<<"id">> => 1, <<"name">> => <<"Alice">>, <<"score">> => 95.5, <<"raw">> => {blob, <<1,2,3>>}, <<"note">> => null}},
        sunbeam_nif:sqlite_get_map(GetByName, [<<"Alice">>])
    ),
    ?assertEqual({ok, undefined}, sunbeam_nif:sqlite_get(GetByName, [<<"Nobody">>])),

    %% Named parameters (map + {named, Pairs}) with :, $, @ prefixes
    {ok, NamedIns} = sunbeam_nif:sqlite_prepare(Db, <<"INSERT INTO users (name, score) VALUES (:name, $score)">>),
    ?assertEqual({ok, 1, 3}, sunbeam_nif:sqlite_run(NamedIns, #{<<"name">> => <<"Carol">>, <<"score">> => 90})),
    ?assertEqual({ok, 1, 4}, sunbeam_nif:sqlite_run(NamedIns, {named, [{<<"name">>, <<"Dave">>}, {<<"$score">>, 85}]})),

    {ok, TopAll} = sunbeam_nif:sqlite_prepare(Db, <<"SELECT name, score FROM users ORDER BY score DESC LIMIT ?">>),
    {ok, Rows} = sunbeam_nif:sqlite_all(TopAll, [2]),
    ?assertEqual([
        [{<<"name">>, <<"Alice">>}, {<<"score">>, 95.5}],
        [{<<"name">>, <<"Carol">>}, {<<"score">>, 90.0}]
    ], Rows),
    {ok, Maps} = sunbeam_nif:sqlite_all_maps(TopAll, [2]),
    ?assertEqual([
        #{<<"name">> => <<"Alice">>, <<"score">> => 95.5},
        #{<<"name">> => <<"Carol">>, <<"score">> => 90.0}
    ], Maps),

    ok = sunbeam_nif:sqlite_finalize(Ins),
    ok = sunbeam_nif:sqlite_close(Db),
    %% Operations on closed DB return {error, MsgBin}
    ?assertMatch({error, _}, sunbeam_nif:sqlite_exec(Db, <<"SELECT 1">>)),

    %% File-backed persistence
    TmpDb = <<"/tmp/sunbeam_nif_test_db_", (integer_to_binary(erlang:unique_integer([positive])))/binary, ".sqlite">>,
    try
        {ok, D1} = sunbeam_nif:sqlite_open(TmpDb),
        ok = sunbeam_nif:sqlite_exec(D1, <<"CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT); INSERT INTO kv VALUES ('a', '1');">>),
        ok = sunbeam_nif:sqlite_close(D1),
        {ok, D2} = sunbeam_nif:sqlite_open(TmpDb, true),
        {ok, Sel} = sunbeam_nif:sqlite_prepare(D2, <<"SELECT v FROM kv WHERE k = :k">>),
        ?assertEqual({ok, #{<<"v">> => <<"1">>}}, sunbeam_nif:sqlite_get_map(Sel, #{<<"k">> => <<"a">>})),
        ok = sunbeam_nif:sqlite_close(D2)
    after
        _ = file:delete(binary_to_list(TmpDb))
    end.

mutbuf_test() ->
    R0 = sunbeam_nif:mutbuf_alloc(16),
    ?assertEqual(16, sunbeam_nif:mutbuf_len(R0)),
    ?assertEqual(<<0:128>>, sunbeam_nif:mutbuf_to_bin(R0)),

    %% O(1) u8 / u16 / u32 / i32 / f64 reads & writes
    ok = sunbeam_nif:mutbuf_set_u8(R0, 0, 16#AB),
    ?assertEqual(16#AB, sunbeam_nif:mutbuf_get_u8(R0, 0)),
    ok = sunbeam_nif:mutbuf_write_u16_be(R0, 0, 16#1234),
    ?assertEqual(16#1234, sunbeam_nif:mutbuf_read_u16_be(R0, 0)),
    ?assertEqual(16#3412, sunbeam_nif:mutbuf_read_u16_le(R0, 0)),
    ok = sunbeam_nif:mutbuf_write_u32_be(R0, 0, 16#DEADBEEF),
    ?assertEqual(16#DEADBEEF, sunbeam_nif:mutbuf_read_u32_be(R0, 0)),
    ?assertEqual(16#EFBEADDE, sunbeam_nif:mutbuf_read_u32_le(R0, 0)),
    ok = sunbeam_nif:mutbuf_write_u32_le(R0, 4, -1),
    ?assertEqual(-1, sunbeam_nif:mutbuf_read_i32_le(R0, 4)),
    ?assertEqual(-1, sunbeam_nif:mutbuf_read_i32_be(R0, 4)),
    ok = sunbeam_nif:mutbuf_write_f64_be(R0, 8, 3.14159),
    ?assertEqual(3.14159, sunbeam_nif:mutbuf_read_f64_be(R0, 8)),
    ok = sunbeam_nif:mutbuf_write_f64_le(R0, 8, -42.5),
    ?assertEqual(-42.5, sunbeam_nif:mutbuf_read_f64_le(R0, 8)),

    %% Bounds checking
    ?assertError(badarg, sunbeam_nif:mutbuf_get_u8(R0, 16)),
    ?assertError(badarg, sunbeam_nif:mutbuf_write_u32_be(R0, 13, 1)),

    %% fill / swap32 / write_bytes / copy (overlapping) / equals / compare / index_of / hex / b64
    ok = sunbeam_nif:mutbuf_fill(R0, 0, 16, <<"abcd">>),
    ?assertEqual(<<"abcdabcdabcdabcd">>, sunbeam_nif:mutbuf_to_bin(R0)),
    ?assertEqual(<<"bcda">>, sunbeam_nif:mutbuf_to_bin(R0, 1, 4)),
    ok = sunbeam_nif:mutbuf_swap32(R0, 0, 8),
    ?assertEqual(<<"dcbadcbaabcdabcd">>, sunbeam_nif:mutbuf_to_bin(R0)),
    ?assertEqual(8, sunbeam_nif:mutbuf_index_of(R0, 0, 16, <<"abcd">>, 0)),
    ?assertEqual(0, sunbeam_nif:mutbuf_index_of(R0, 8, 8, <<"abcd">>, 0)),

    R1 = sunbeam_nif:mutbuf_from_bin(<<"hello world">>),
    R2 = sunbeam_nif:mutbuf_from_bin(<<"hello world">>),
    ?assertEqual(true, sunbeam_nif:mutbuf_equals(R1, 0, 11, R2, 0, 11)),
    ?assertEqual(0, sunbeam_nif:mutbuf_compare(R1, 0, 11, R2, 0, 11)),
    ?assertEqual(5, sunbeam_nif:mutbuf_write_bytes(R2, 6, <<"BEAM!">>)),
    ?assertEqual(<<"hello BEAM!">>, sunbeam_nif:mutbuf_to_bin(R2)),
    ?assertEqual(false, sunbeam_nif:mutbuf_equals(R1, 0, 11, R2, 0, 11)),
    ?assertEqual(<<"68656c6c6f">>, sunbeam_nif:mutbuf_hex_encode(R1, 0, 5)),
    ?assertEqual(<<"aGVsbG8=">>, sunbeam_nif:mutbuf_b64_encode(R1, 0, 5, false)),
    ?assertEqual(<<"aGVsbG8">>, sunbeam_nif:mutbuf_b64_encode(R1, 0, 5, true)),
    %% Overlapping memmove copy
    ?assertEqual(5, sunbeam_nif:mutbuf_copy(R1, R1, 2, 0, 5)),
    ?assertEqual(<<"hehelloorld">>, sunbeam_nif:mutbuf_to_bin(R1)).

http_parse_test() ->
    Req = <<"POST /api/v1/items?x=1 HTTP/1.1\r\nHost: localhost:8080\r\nContent-Length: 5\r\nX-Empty:\r\n\r\nhello">>,
    ?assertEqual(
        {ok, <<"POST">>, <<"/api/v1/items?x=1">>, <<"1.1">>,
         [{<<"Host">>, <<"localhost:8080">>}, {<<"Content-Length">>, <<"5">>}, {<<"X-Empty">>, <<>>}],
         <<"hello">>},
        sunbeam_nif:http_parse_request(Req)
    ),
    ?assertEqual(incomplete, sunbeam_nif:http_parse_request(<<"GET / HTTP/1.1\r\nHost: a\r\n">>)),
    ?assertEqual(error, sunbeam_nif:http_parse_request(<<"BADLINE\r\n\r\n">>)),

    Resp = <<"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}">>,
    ?assertEqual(
        {ok, <<"1.1">>, 200, <<"OK">>,
         [{<<"Content-Type">>, <<"application/json">>}, {<<"Content-Length">>, <<"2">>}],
         <<"{}">>},
        sunbeam_nif:http_parse_response(Resp)
    ),
    ?assertEqual(incomplete, sunbeam_nif:http_parse_response(<<"HTTP/1.1 200 OK\r\n">>)),
    ?assertEqual(error, sunbeam_nif:http_parse_response(<<"NOTHTTP 200\r\n\r\n">>)).

wave10_fused_crypto_http_qs_sqlite_test() ->
    %% 1. Fused crypto *_hex + direct mutbuf crypto
    Msg = <<"hello sunbeam crypto wave 10">>,
    Big = sunbeam_nif:buf_fill(96 * 1024, <<"sunbeam-dirty-crypto!">>),
    ExpHex = sunbeam_nif:buf_hex_encode(crypto:hash(sha256, Msg)),
    ExpBigHex = sunbeam_nif:buf_hex_encode(crypto:hash(sha256, Big)),
    ?assertEqual(ExpHex, sunbeam_nif:crypto_sha256_hex(Msg)),
    ?assertEqual(ExpBigHex, sunbeam_nif:crypto_sha256_hex(Big)),
    ?assertEqual({ok, ExpHex}, sunbeam_nif:crypto_hash_hex(sha256, Msg)),
    ?assertEqual({ok, sunbeam_nif:buf_hex_encode(crypto:hash(sha512, Msg))},
                 sunbeam_nif:crypto_hash_hex(sha512, Msg)),
    ?assertEqual({error, unsupported_algorithm}, sunbeam_nif:crypto_hash_hex(bogus, Msg)),
    ExpHmacHex = sunbeam_nif:buf_hex_encode(crypto:mac(hmac, sha256, <<"secret">>, Msg)),
    ?assertEqual({ok, ExpHmacHex}, sunbeam_nif:crypto_hmac_hex(sha256, <<"secret">>, Msg)),
    ?assertEqual({ok, sunbeam_nif:buf_hex_encode(crypto:mac(hmac, sha256, <<"secret">>, Big))},
                 sunbeam_nif:crypto_hmac_hex(sha256, <<"secret">>, Big)),

    %% Direct mutbuf slice crypto (offset + len)
    Mb = sunbeam_nif:mutbuf_from_bin(<<"PREFIX", Msg/binary, "SUFFIX">>),
    ?assertEqual(crypto:hash(sha256, Msg), sunbeam_nif:crypto_sha256_mutbuf(Mb, 6, byte_size(Msg))),
    ?assertEqual(ExpHex, sunbeam_nif:crypto_sha256_mutbuf_hex(Mb, 6, byte_size(Msg))),
    ?assertEqual({ok, crypto:hash(sha512, Msg)}, sunbeam_nif:crypto_hash_mutbuf(sha512, Mb, 6, byte_size(Msg))),
    ?assertEqual({ok, sunbeam_nif:buf_hex_encode(crypto:hash(sha512, Msg))},
                 sunbeam_nif:crypto_hash_mutbuf_hex(sha512, Mb, 6, byte_size(Msg))),
    ?assertEqual({ok, crypto:mac(hmac, sha256, <<"secret">>, Msg)},
                 sunbeam_nif:crypto_hmac_mutbuf(sha256, <<"secret">>, Mb, 6, byte_size(Msg))),
    ?assertEqual({ok, ExpHmacHex},
                 sunbeam_nif:crypto_hmac_mutbuf_hex(sha256, <<"secret">>, Mb, 6, byte_size(Msg))),

    Key32 = crypto:strong_rand_bytes(32),
    Iv12 = crypto:strong_rand_bytes(12),
    {ok, Ct, Tag} = sunbeam_nif:crypto_aes_gcm_enc_mutbuf(Key32, Iv12, Mb, 6, byte_size(Msg), <<"aad">>, 16),
    CtMb = sunbeam_nif:mutbuf_from_bin(<<"XX", Ct/binary, "YY">>),
    ?assertEqual({ok, Msg}, sunbeam_nif:crypto_aes_gcm_dec_mutbuf(Key32, Iv12, CtMb, 2, byte_size(Ct), <<"aad">>, Tag, 16)),
    <<B0, RestTag/binary>> = Tag,
    ?assertEqual({error, auth_failed},
                 sunbeam_nif:crypto_aes_gcm_dec_mutbuf(Key32, Iv12, CtMb, 2, byte_size(Ct), <<"aad">>, <<(B0 bxor 1), RestTag/binary>>, 16)),

    %% 2. Zero-copy HTTP/1.1 response wire builder
    Wire200 = sunbeam_nif:http_build_response(
        200, <<"OK">>,
        [{<<"Content-Type">>, <<"application/json">>}, {<<"Connection">>, <<"keep-alive">>}],
        <<"{\"ok\":true}">>
    ),
    ?assertEqual(
        <<"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: keep-alive\r\nContent-Length: 11\r\n\r\n{\"ok\":true}">>,
        Wire200
    ),
    %% Respects explicit Content-Length & multi-value header lists & integer header values
    WireCustom = sunbeam_nif:http_build_response(
        200, <<>>,
        [{<<"Set-Cookie">>, [<<"a=1">>, <<"b=2">>]}, {<<"X-Count">>, 42}, {<<"Content-Length">>, 2}],
        <<"hi">>
    ),
    ?assertEqual(
        <<"HTTP/1.1 200 OK\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\nX-Count: 42\r\nContent-Length: 2\r\n\r\nhi">>,
        WireCustom
    ),
    %% 204 No Content omits Content-Length and body
    Wire204 = sunbeam_nif:http_build_response(204, <<"No Content">>, [{<<"Content-Length">>, 5}], <<"ignored">>),
    ?assertEqual(<<"HTTP/1.1 204 No Content\r\n\r\n">>, Wire204),

    %% 3. qs_stringify_pairs
    ?assertEqual(<<>>, sunbeam_nif:qs_stringify_pairs([], <<"&">>, <<"=">>)),
    ?assertEqual(
        <<"id=42&name=user%201&ok=true">>,
        sunbeam_nif:qs_stringify_pairs([{<<"id">>, <<"42">>}, {<<"name">>, <<"user 1">>}, {<<"ok">>, <<"true">>}], <<"&">>, <<"=">>)
    ),
    ?assertEqual(
        <<"a::1;;b::x%2Fy">>,
        sunbeam_nif:qs_stringify_pairs([{<<"a">>, <<"1">>}, {<<"b">>, <<"x/y">>}], <<";;">>, <<"::">>)
    ),
    %% Lone surrogate returns error
    ?assertEqual(error, sunbeam_nif:qs_stringify_pairs([{<<"k">>, <<16#ED, 16#A0, 16#80>>}], <<"&">>, <<"=">>)),

    %% 4. SQLite stmt_columns / run_vals / get_vals / all_vals / exec_batch
    {ok, Db} = sunbeam_nif:sqlite_open(<<":memory:">>),
    ok = sunbeam_nif:sqlite_exec(Db, <<"CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, k TEXT, v INTEGER);">>),
    {ok, Ins} = sunbeam_nif:sqlite_prepare(Db, <<"INSERT INTO t (k, v) VALUES (?, ?)">>),
    ?assertEqual({ok, 1, 1}, sunbeam_nif:sqlite_run_vals(Ins, [<<"a">>, 10])),
    ?assertEqual({ok, 2, 3}, sunbeam_nif:sqlite_exec_batch(Ins, [[<<"b">>, 20], [<<"c">>, 30]])),
    {ok, Sel} = sunbeam_nif:sqlite_prepare(Db, <<"SELECT id, k, v FROM t ORDER BY id ASC">>),
    ?assertEqual([<<"id">>, <<"k">>, <<"v">>], sunbeam_nif:sqlite_stmt_columns(Sel)),
    ?assertEqual({ok, [1, <<"a">>, 10]}, sunbeam_nif:sqlite_get_vals(Sel, [])),
    ?assertEqual({ok, [[1, <<"a">>, 10], [2, <<"b">>, 20], [3, <<"c">>, 30]]},
                 sunbeam_nif:sqlite_all_vals(Sel, [])),
    ok = sunbeam_nif:sqlite_close(Db).

tls13_memory_bio_test() ->
    %% Generate ephemeral self-signed ECDSA P-256 cert/key via openssl CLI
    Uid = integer_to_list(erlang:unique_integer([positive])),
    CertPath = "/tmp/sunbeam_nif_tls_cert_" ++ Uid ++ ".pem",
    KeyPath = "/tmp/sunbeam_nif_tls_key_" ++ Uid ++ ".pem",
    Cmd = "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=localhost -keyout "
          ++ KeyPath ++ " -out " ++ CertPath ++ " 2>/dev/null",
    _ = os:cmd(Cmd),
    try
        {ok, CertPem} = file:read_file(CertPath),
        {ok, KeyPem} = file:read_file(KeyPath),
        {ok, SrvCtx} = sunbeam_nif:tls_ctx_new(CertPem, KeyPem),
        {ok, CliCtx} = sunbeam_nif:tls_client_ctx_new(),
        {ok, SrvSsl} = sunbeam_nif:tls_new(SrvCtx),
        {ok, CliSsl} = sunbeam_nif:tls_new_client(CliCtx),

        %% Drive full in-memory TLS 1.3 handshake between CliSsl and SrvSsl
        tls_handshake_loop(CliSsl, SrvSsl, <<>>, false, false, 16),
        ?assertEqual(<<"TLSv1.3">>, sunbeam_nif:tls_version(SrvSsl)),
        ?assertEqual(<<"TLSv1.3">>, sunbeam_nif:tls_version(CliSsl)),

        %% Bidirectional HTTP/1.1 request + response over TLS 1.3
        Req = <<"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n">>,
        {ok, C1} = sunbeam_nif:tls_write(CliSsl, Req),
        {ok, SrvPt, SrvOut1, true} = sunbeam_nif:tls_feed_and_read(SrvSsl, C1),
        ?assertEqual(Req, SrvPt),
        case SrvOut1 of
            <<>> -> ok;
            _ -> {ok, _, _, true} = sunbeam_nif:tls_feed_and_read(CliSsl, SrvOut1)
        end,

        Resp = sunbeam_nif:http_build_response(200, <<"OK">>, [{<<"Content-Type">>, <<"text/plain">>}], <<"Hello World!">>),
        {ok, C2} = sunbeam_nif:tls_write(SrvSsl, Resp),
        {ok, CliPt, _, true} = sunbeam_nif:tls_feed_and_read(CliSsl, C2),
        ?assertEqual(Resp, CliPt),

        %% Large 96KB payload roundtrip
        Big = sunbeam_nif:buf_fill(96 * 1024, <<"TLS13-GCM-NI-DATA!">>),
        {ok, C3} = sunbeam_nif:tls_write(SrvSsl, Big),
        {ok, BigOut, _, true} = sunbeam_nif:tls_feed_and_read(CliSsl, C3),
        ?assertEqual(Big, BigOut),

        %% Graceful close_notify shutdown
        {ok, CloseNotify} = sunbeam_nif:tls_shutdown(CliSsl),
        ?assert(byte_size(CloseNotify) > 0),
        {closed, <<>>, _} = sunbeam_nif:tls_feed_and_read(SrvSsl, CloseNotify),

        %% Bad PEM returns {error, _}
        ?assertMatch({error, _}, sunbeam_nif:tls_ctx_new(<<"not a cert">>, <<"not a key">>))
    after
        _ = file:delete(CertPath),
        _ = file:delete(KeyPath)
    end.

tls_handshake_loop(_Cli, _Srv, _ToSrv, true, true, _Left) ->
    ok;
tls_handshake_loop(_Cli, _Srv, _ToSrv, _C, _S, 0) ->
    error(tls_handshake_did_not_converge);
tls_handshake_loop(Cli, Srv, ToSrv, CliDone0, SrvDone0, Left) ->
    {CliDone1, ToSrv1} = case CliDone0 of
        true -> {true, ToSrv};
        false ->
            {ok, <<>>, OutC, D} = sunbeam_nif:tls_feed_and_read(Cli, <<>>),
            {D, <<ToSrv/binary, OutC/binary>>}
    end,
    {SrvDone1, ToCli} = case ToSrv1 of
        <<>> when SrvDone0 -> {true, <<>>};
        _ ->
            {ok, <<>>, OutS, D2} = sunbeam_nif:tls_feed_and_read(Srv, ToSrv1),
            {D2, OutS}
    end,
    {CliDone2, ToSrv2} = case ToCli of
        <<>> -> {CliDone1, <<>>};
        _ ->
            {ok, <<>>, OutC2, D3} = sunbeam_nif:tls_feed_and_read(Cli, ToCli),
            {D3, OutC2}
    end,
    tls_handshake_loop(Cli, Srv, ToSrv2, CliDone2, SrvDone1, Left - 1).

ws_avx2_framing_test() ->
    Mask = <<16#37, 16#FA, 16#21, 16#3D>>,
    %% Small, medium (200B, 16-bit len), and large (70KB, 64-bit len) payloads
    Small = <<"Hello WebSocket!">>,
    Med = sunbeam_nif:buf_fill(200, <<"ws-medium-frame-">>),
    Large = sunbeam_nif:buf_fill(70000, <<"AVX2-WebSocket-Broadcast-Payload!">>),

    %% ws_unmask involution + mutbuf in-place unmask
    lists:foreach(fun(P) ->
        Masked = sunbeam_nif:ws_unmask(P, Mask),
        ?assertEqual(P, sunbeam_nif:ws_unmask(Masked, Mask)),
        Mb = sunbeam_nif:mutbuf_from_bin(Masked),
        ok = sunbeam_nif:ws_unmask_mutbuf(Mb, 0, byte_size(Masked), Mask),
        ?assertEqual(P, sunbeam_nif:mutbuf_to_bin(Mb))
    end, [<<>>, Small, Med, Large]),

    %% Unmasked server frame encode + parse
    F1 = sunbeam_nif:ws_frame_encode(1, Small),
    F2 = sunbeam_nif:ws_frame_encode(2, Med, false),
    F3 = sunbeam_nif:ws_frame_encode(2, Large, true),
    %% Manually construct a masked client frame for Small
    MaskedSmall = sunbeam_nif:ws_unmask(Small, Mask),
    ClientFrame = <<16#81, (16#80 bor byte_size(Small)), Mask/binary, MaskedSmall/binary>>,
    Partial = <<16#81, 10, "abc">>,

    Combined = <<F1/binary, F2/binary, ClientFrame/binary, F3/binary, Partial/binary>>,
    {Frames, Rest} = sunbeam_nif:ws_parse_frames(Combined),
    ?assertEqual([
        {true, 1, Small},
        {false, 2, Med},
        {true, 1, Small},
        {true, 2, Large}
    ], Frames),
    ?assertEqual(Partial, Rest).

wave13_http_ex_and_zerocopy_test() ->
    %% 1. http_parse_request_ex: normal POST with Content-Length + Connection: keep-alive + duplicate headers
    Req1 = <<"POST /api/items HTTP/1.1\r\nHost: localhost\r\nX-Dup: a\r\nContent-Length: 5\r\nX-Dup: b\r\nConnection: Keep-Alive\r\n\r\nhello">>,
    ?assertEqual(
        {ok, <<"POST">>, <<"/api/items">>, <<"1.1">>,
         [{<<"Host">>, <<"localhost">>},
          {<<"X-Dup">>, <<"a">>},
          {<<"Content-Length">>, <<"5">>},
          {<<"X-Dup">>, <<"b">>},
          {<<"Connection">>, <<"Keep-Alive">>}],
         {undefined, 5, false, keep_alive},
         <<"hello">>},
        sunbeam_nif:http_parse_request_ex(Req1)
    ),

    %% 2. WebSocket Upgrade + Connection: keep-alive, Upgrade
    ReqWs = <<"GET /chat HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive, Upgrade\r\nUpgrade: websocket\r\n\r\n">>,
    ?assertEqual(
        {ok, <<"GET">>, <<"/chat">>, <<"1.1">>,
         [{<<"Host">>, <<"localhost">>},
          {<<"Connection">>, <<"keep-alive, Upgrade">>},
          {<<"Upgrade">>, <<"websocket">>}],
         {<<"websocket">>, undefined, false, keep_alive},
         <<>>},
        sunbeam_nif:http_parse_request_ex(ReqWs)
    ),

    %% 3. Transfer-Encoding: gzip, Chunked + Connection: close
    ReqChunked = <<"POST /stream HTTP/1.1\r\nTransfer-Encoding: gzip, Chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n">>,
    ?assertEqual(
        {ok, <<"POST">>, <<"/stream">>, <<"1.1">>,
         [{<<"Transfer-Encoding">>, <<"gzip, Chunked">>},
          {<<"Connection">>, <<"close">>}],
         {undefined, undefined, true, close},
         <<"5\r\nhello\r\n0\r\n\r\n">>},
        sunbeam_nif:http_parse_request_ex(ReqChunked)
    ),

    %% 4. Default connection mode (no Connection header)
    ReqDef = <<"GET / HTTP/1.1\r\nHost: x\r\n\r\n">>,
    ?assertEqual(
        {ok, <<"GET">>, <<"/">>, <<"1.1">>,
         [{<<"Host">>, <<"x">>}],
         {undefined, undefined, false, default},
         <<>>},
        sunbeam_nif:http_parse_request_ex(ReqDef)
    ),
    ?assertEqual(incomplete, sunbeam_nif:http_parse_request_ex(<<"GET / HTTP/1.1\r\nHost: x\r\n">>)),
    ?assertEqual(error, sunbeam_nif:http_parse_request_ex(<<"BADLINE\r\n\r\n">>)),

    %% 5. Zero-copy http_build_headers/3, http_build_headers/4, http_build_response_iolist/4
    Body = <<"Hello World!">>,
    Hdrs = [{<<"Content-Type">>, <<"text/plain">>}, {<<"Connection">>, <<"keep-alive">>}],
    Head3 = sunbeam_nif:http_build_headers(200, <<"OK">>, Hdrs),
    ?assertEqual(
        <<"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: keep-alive\r\n\r\n">>,
        Head3
    ),
    Head4 = sunbeam_nif:http_build_headers(200, <<"OK">>, Hdrs, byte_size(Body)),
    ?assertEqual(
        <<"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: keep-alive\r\nContent-Length: 12\r\n\r\n">>,
        Head4
    ),
    [IoHead, IoBody] = sunbeam_nif:http_build_response_iolist(200, <<"OK">>, Hdrs, Body),
    ?assertEqual(Head4, IoHead),
    ?assertEqual(Body, IoBody),
    ?assertEqual(
        sunbeam_nif:http_build_response(200, <<"OK">>, Hdrs, Body),
        iolist_to_binary([IoHead, IoBody])
    ),
    %% 204 returns just HeadBin (no body, no Content-Length)
    ?assertEqual(
        <<"HTTP/1.1 204 No Content\r\n\r\n">>,
        sunbeam_nif:http_build_response_iolist(204, <<"No Content">>, [{<<"Content-Length">>, 12}], Body)
    ),
    %% Empty body returns HeadBin directly with Content-Length: 0
    ?assertEqual(
        <<"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n">>,
        sunbeam_nif:http_build_response_iolist(200, <<"OK">>, [], <<>>)
    ).

wave17_fused_tls_http_and_inline_mutbuf_test() ->
    %% 1. Fused TLS 1.3 + HTTP/1.1 roundtrip (tls_recv_and_parse_http + http_build_and_tls_write)
    Uid = integer_to_list(erlang:unique_integer([positive])),
    CertPath = "/tmp/sunbeam_nif_w17_cert_" ++ Uid ++ ".pem",
    KeyPath = "/tmp/sunbeam_nif_w17_key_" ++ Uid ++ ".pem",
    _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=localhost -keyout "
               ++ KeyPath ++ " -out " ++ CertPath ++ " 2>/dev/null"),
    try
        {ok, CertPem} = file:read_file(CertPath),
        {ok, KeyPem} = file:read_file(KeyPath),
        {ok, SrvCtx} = sunbeam_nif:tls_ctx_new(CertPem, KeyPem),
        {ok, CliCtx} = sunbeam_nif:tls_client_ctx_new(),
        {ok, SrvSsl} = sunbeam_nif:tls_new(SrvCtx),
        {ok, CliSsl} = sunbeam_nif:tls_new_client(CliCtx),

        tls_handshake_loop(CliSsl, SrvSsl, <<>>, false, false, 16),
        ?assertEqual(<<"TLSv1.3">>, sunbeam_nif:tls_version(SrvSsl)),

        %% Complete POST request with Content-Length + body in ONE fused C call
        Req1 = <<"POST /hello HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nworld">>,
        {ok, CReq1} = sunbeam_nif:tls_write(CliSsl, Req1),
        {ok, <<"POST">>, <<"/hello">>, <<"1.1">>,
         [{<<"Host">>, <<"localhost">>}, {<<"Content-Length">>, <<"5">>}, {<<"Connection">>, <<"keep-alive">>}],
         {undefined, 5, false, keep_alive},
         <<"world">>,
         HsOut1} = sunbeam_nif:tls_recv_and_parse_http(SrvSsl, CReq1),
        case HsOut1 of
            <<>> -> ok;
            _ -> {ok, _, _, true} = sunbeam_nif:tls_feed_and_read(CliSsl, HsOut1)
        end,

        %% Fused HTTP build + TLS 1.3 write (small stack path <= 8KB)
        Hdrs = [{<<"Content-Type">>, <<"text/plain">>}, {<<"Connection">>, <<"keep-alive">>}],
        {ok, CResp1} = sunbeam_nif:http_build_and_tls_write(SrvSsl, 200, <<"OK">>, Hdrs, <<"Hello World!">>),
        {ok, Resp1Pt, _, true} = sunbeam_nif:tls_feed_and_read(CliSsl, CResp1),
        ?assertEqual(
            <<"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: keep-alive\r\nContent-Length: 12\r\n\r\nHello World!">>,
            Resp1Pt
        ),

        %% Fused HTTP build + TLS 1.3 write (204 No Content)
        {ok, CResp204} = sunbeam_nif:http_build_and_tls_write(SrvSsl, 204, <<"No Content">>, [{<<"Content-Length">>, 99}], <<"ignored">>),
        {ok, Resp204Pt, _, true} = sunbeam_nif:tls_feed_and_read(CliSsl, CResp204),
        ?assertEqual(<<"HTTP/1.1 204 No Content\r\n\r\n">>, Resp204Pt),

        %% Fused HTTP build + TLS 1.3 write (large 16KB heap path > 8KB)
        BigBody = sunbeam_nif:buf_fill(16384, <<"SUNBEAM-TLS13-BIG!">>),
        {ok, CRespBig} = sunbeam_nif:http_build_and_tls_write(SrvSsl, 200, <<"OK">>, Hdrs, BigBody),
        {ok, RespBigPt, _, true} = sunbeam_nif:tls_feed_and_read(CliSsl, CRespBig),
        ?assertEqual(
            sunbeam_nif:http_build_response(200, <<"OK">>, Hdrs, BigBody),
            RespBigPt
        ),

        %% Incomplete HTTP request returns {raw, Partial, _}
        PartialReq = <<"GET /part HTTP/1.1\r\nHost: x\r\n">>,
        {ok, CPart} = sunbeam_nif:tls_write(CliSsl, PartialReq),
        ?assertMatch({raw, PartialReq, _}, sunbeam_nif:tls_recv_and_parse_http(SrvSsl, CPart)),

        %% >8KB decrypted payload returns {raw, Full16K, _}
        {ok, CBigIn} = sunbeam_nif:tls_write(CliSsl, BigBody),
        ?assertMatch({raw, BigBody, _}, sunbeam_nif:tls_recv_and_parse_http(SrvSsl, CBigIn)),

        %% Peer close_notify returns {eof, <<>>, _}
        {ok, CClose} = sunbeam_nif:tls_shutdown(CliSsl),
        ?assertMatch({eof, <<>>, _}, sunbeam_nif:tls_recv_and_parse_http(SrvSsl, CClose))
    after
        _ = file:delete(CertPath),
        _ = file:delete(KeyPath)
    end,

    %% 2. Inline small MutBuf storage (<= 64 bytes, zero secondary malloc/free) + boundary 65B heap + GC stress
    lists:foreach(fun(Len) ->
        R = sunbeam_nif:mutbuf_alloc(Len),
        ?assertEqual(Len, sunbeam_nif:mutbuf_len(R)),
        ?assertEqual(binary:copy(<<0>>, Len), sunbeam_nif:mutbuf_to_bin(R)),
        case Len >= 4 of
            true ->
                ok = sunbeam_nif:mutbuf_write_u32_be(R, 0, 16#CAFEBABE),
                ?assertEqual(16#CAFEBABE, sunbeam_nif:mutbuf_read_u32_be(R, 0)),
                ok = sunbeam_nif:mutbuf_set_u8(R, Len - 1, 16#7F),
                ?assertEqual(16#7F, sunbeam_nif:mutbuf_get_u8(R, Len - 1));
            false -> ok
        end,
        SrcBin = sunbeam_nif:buf_fill(Len, <<"AbCd">>),
        R2 = sunbeam_nif:mutbuf_from_bin(SrcBin),
        ?assertEqual(SrcBin, sunbeam_nif:mutbuf_to_bin(R2))
    end, [0, 1, 2, 14, 32, 64, 65, 128]),

    %% Allocate & GC 10,000 small inline MutBufs (e.g. ws frame headers)
    lists:foreach(fun(I) ->
        B = sunbeam_nif:mutbuf_alloc_unsafe(14),
        ok = sunbeam_nif:mutbuf_write_u32_be(B, 0, I),
        I = sunbeam_nif:mutbuf_read_u32_be(B, 0)
    end, lists:seq(1, 10000)),
    erlang:garbage_collect().

tcp_loopback_pair(ExtraOpts) ->
    Base = [binary, {active, false}, {packet, 0}, {reuseaddr, true}, {ip, {127, 0, 0, 1}} | ExtraOpts],
    {ok, Listen} = gen_tcp:listen(0, Base),
    {ok, Port} = inet:port(Listen),
    {ok, Cli} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}, {packet, 0} | ExtraOpts], 2000),
    {ok, Srv} = gen_tcp:accept(Listen, 2000),
    ok = gen_tcp:close(Listen),
    {Srv, Cli}.

recv_exact(_Sock, 0, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
recv_exact(Sock, Need, Acc) ->
    {ok, Chunk} = gen_tcp:recv(Sock, 0, 5000),
    Got = byte_size(Chunk),
    if
        Got =:= Need -> iolist_to_binary(lists:reverse([Chunk | Acc]));
        Got < Need -> recv_exact(Sock, Need - Got, [Chunk | Acc]);
        true -> error({over_read, Got, Need})
    end.

saturate_until_partial(Fd, Chunk, MaxIters, SentAcc) when MaxIters > 0 ->
    case sunbeam_nif:fast_fd_writev(Fd, Chunk) of
        {ok, N} when N =:= byte_size(Chunk) ->
            saturate_until_partial(Fd, Chunk, MaxIters - 1, [Chunk | SentAcc]);
        {partial, Rem} when is_binary(Rem), byte_size(Rem) > 0, byte_size(Rem) =< byte_size(Chunk) ->
            {ok, Rem, iolist_to_binary(lists:reverse([Chunk | SentAcc]))}
    end;
saturate_until_partial(_Fd, _Chunk, 0, _SentAcc) ->
    error(did_not_trigger_partial).

write_until_peer_err(_Fd, _Data, 0) ->
    error(did_not_trigger_peer_error);
write_until_peer_err(Fd, Data, Left) ->
    case sunbeam_nif:fast_fd_writev(Fd, Data) of
        {error, Reason} -> {error, Reason};
        _ ->
            timer:sleep(10),
            write_until_peer_err(Fd, Data, Left - 1)
    end.

wave19_direct_socket_send_test() ->
    %% 1. http_build_and_send/5 (small inline, 204, 8KB scatter-gather, >4KB headers heap)
    {Srv1, Cli1} = tcp_loopback_pair([{nodelay, true}]),
    try
        {ok, Fd1} = inet:getfd(Srv1),
        Hdrs = [{<<"Content-Type">>, <<"text/plain">>}, {<<"Connection">>, <<"keep-alive">>}],

        %% Small body (inline single send() fast path)
        BodySmall = <<"Hello Direct Socket!">>,
        ExpSmall = sunbeam_nif:http_build_response(200, <<"OK">>, Hdrs, BodySmall),
        ?assertEqual({ok, byte_size(ExpSmall)},
                     sunbeam_nif:http_build_and_send(Fd1, 200, <<"OK">>, Hdrs, BodySmall)),
        ?assertEqual(ExpSmall, recv_exact(Cli1, byte_size(ExpSmall), [])),

        %% 204 No Content
        Exp204 = <<"HTTP/1.1 204 No Content\r\n\r\n">>,
        ?assertEqual({ok, byte_size(Exp204)},
                     sunbeam_nif:http_build_and_send(Fd1, 204, <<"No Content">>, [{<<"Content-Length">>, 99}], <<"ignored">>)),
        ?assertEqual(Exp204, recv_exact(Cli1, byte_size(Exp204), [])),

        %% 8KB body (2-iovec zero-copy scatter-gather sendmsg)
        Body8K = sunbeam_nif:buf_fill(8192, <<"SUNBEAM-SCATTER!">>),
        Exp8K = sunbeam_nif:http_build_response(200, <<"OK">>, Hdrs, Body8K),
        ?assertEqual({ok, byte_size(Exp8K)},
                     sunbeam_nif:http_build_and_send(Fd1, 200, <<"OK">>, Hdrs, Body8K)),
        ?assertEqual(Exp8K, recv_exact(Cli1, byte_size(Exp8K), [])),

        %% >4KB headers (heap head_buf fallback)
        BigHdrVal = sunbeam_nif:buf_fill(5000, <<"X">>),
        BigHdrs = [{<<"X-Large">>, BigHdrVal}],
        ExpBigHdr = sunbeam_nif:http_build_response(200, <<"OK">>, BigHdrs, <<"ok">>),
        ?assertEqual({ok, byte_size(ExpBigHdr)},
                     sunbeam_nif:http_build_and_send(Fd1, 200, <<"OK">>, BigHdrs, <<"ok">>)),
        ?assertEqual(ExpBigHdr, recv_exact(Cli1, byte_size(ExpBigHdr), [])),

        %% 2. fast_fd_writev/2 (empty, single bin, nested iolist, improper list, >32 chunks, byte ints)
        ?assertEqual({ok, 0}, sunbeam_nif:fast_fd_writev(Fd1, <<>>)),
        ?assertEqual({ok, 0}, sunbeam_nif:fast_fd_writev(Fd1, [])),

        ?assertEqual({ok, 5}, sunbeam_nif:fast_fd_writev(Fd1, <<"hello">>)),
        ?assertEqual(<<"hello">>, recv_exact(Cli1, 5, [])),

        Nested = [<<"AA">>, [<<"BB">>, <<>>, <<"CC">>], <<"DD">>],
        ?assertEqual({ok, 8}, sunbeam_nif:fast_fd_writev(Fd1, Nested)),
        ?assertEqual(<<"AABBCCDD">>, recv_exact(Cli1, 8, [])),

        Improper = [<<"HEAD">> | <<"TAIL">>],
        ?assertEqual({ok, 8}, sunbeam_nif:fast_fd_writev(Fd1, Improper)),
        ?assertEqual(<<"HEADTAIL">>, recv_exact(Cli1, 8, [])),

        Many40 = [<<"z">> || _ <- lists:seq(1, 40)],
        ?assertEqual({ok, 40}, sunbeam_nif:fast_fd_writev(Fd1, Many40)),
        ?assertEqual(binary:copy(<<"z">>, 40), recv_exact(Cli1, 40, [])),

        ByteList = [65, <<"BC">>, 68],
        ?assertEqual({ok, 4}, sunbeam_nif:fast_fd_writev(Fd1, ByteList)),
        ?assertEqual(<<"ABCD">>, recv_exact(Cli1, 4, [])),

        %% Bad fd returns {error, ebadf}
        ?assertEqual({error, ebadf}, sunbeam_nif:fast_fd_writev(999999, <<"x">>))
    after
        _ = gen_tcp:close(Srv1),
        _ = gen_tcp:close(Cli1)
    end,

    %% 3. http_build_tls_and_send/6 over real loopback socket + TLS 1.3 handshake
    Uid = integer_to_list(erlang:unique_integer([positive])),
    CertPath = "/tmp/sunbeam_nif_w19_cert_" ++ Uid ++ ".pem",
    KeyPath = "/tmp/sunbeam_nif_w19_key_" ++ Uid ++ ".pem",
    _ = os:cmd("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=localhost -keyout "
               ++ KeyPath ++ " -out " ++ CertPath ++ " 2>/dev/null"),
    {Srv2, Cli2} = tcp_loopback_pair([{nodelay, true}]),
    try
        {ok, CertPem} = file:read_file(CertPath),
        {ok, KeyPem} = file:read_file(KeyPath),
        {ok, SrvCtx} = sunbeam_nif:tls_ctx_new(CertPem, KeyPem),
        {ok, CliCtx} = sunbeam_nif:tls_client_ctx_new(),
        {ok, SrvSsl} = sunbeam_nif:tls_new(SrvCtx),
        {ok, CliSsl} = sunbeam_nif:tls_new_client(CliCtx),
        tls_handshake_loop(CliSsl, SrvSsl, <<>>, false, false, 16),

        {ok, Fd2} = inet:getfd(Srv2),
        Hdrs2 = [{<<"Content-Type">>, <<"application/json">>}, {<<"Connection">>, <<"keep-alive">>}],

        %% Small TLS response
        BodyT1 = <<"{\"ok\":true}">>,
        ExpT1 = sunbeam_nif:http_build_response(200, <<"OK">>, Hdrs2, BodyT1),
        {ok, C1Len} = sunbeam_nif:http_build_tls_and_send(Fd2, SrvSsl, 200, <<"OK">>, Hdrs2, BodyT1),
        ?assert(C1Len > byte_size(ExpT1)),
        C1Wire = recv_exact(Cli2, C1Len, []),
        {ok, Pt1, _, true} = sunbeam_nif:tls_feed_and_read(CliSsl, C1Wire),
        ?assertEqual(ExpT1, Pt1),

        %% Large 18KB TLS response (exceeds both 8KB wire_stack and 16KB cipher_stack)
        BodyT2 = sunbeam_nif:buf_fill(18000, <<"TLS13-DIRECT-SEND!">>),
        ExpT2 = sunbeam_nif:http_build_response(200, <<"OK">>, Hdrs2, BodyT2),
        {ok, C2Len} = sunbeam_nif:http_build_tls_and_send(Fd2, SrvSsl, 200, <<"OK">>, Hdrs2, BodyT2),
        ?assert(C2Len > byte_size(ExpT2)),
        C2Wire = recv_exact(Cli2, C2Len, []),
        {ok, Pt2, _, true} = sunbeam_nif:tls_feed_and_read(CliSsl, C2Wire),
        ?assertEqual(ExpT2, Pt2)
    after
        _ = gen_tcp:close(Srv2),
        _ = gen_tcp:close(Cli2),
        _ = file:delete(CertPath),
        _ = file:delete(KeyPath)
    end,

    %% 4. EAGAIN / {partial, RemainingBin} saturation + lossless gen_tcp:send fallback
    {Srv3, Cli3} = tcp_loopback_pair([{sndbuf, 4096}, {recbuf, 4096}]),
    try
        {ok, Fd3} = inet:getfd(Srv3),
        Chunk64K = sunbeam_nif:buf_fill(65536, <<"PARTIAL-TEST-0123456789ABCDEF!">>),
        {ok, Rem, ExpectedAll} = saturate_until_partial(Fd3, Chunk64K, 512, []),
        Parent = self(),
        Reader = spawn_link(fun() ->
            Got = recv_exact(Cli3, byte_size(ExpectedAll), []),
            Parent ! {recv_done, Got}
        end),
        ok = gen_tcp:send(Srv3, Rem),
        receive
            {recv_done, GotAll} ->
                ?assertEqual(ExpectedAll, GotAll)
        after 5000 ->
            exit(Reader, kill),
            error(partial_drain_timeout)
        end
    after
        _ = gen_tcp:close(Srv3),
        _ = gen_tcp:close(Cli3)
    end,

    %% 5. Closed peer returns {error, epipe | econnreset} cleanly with NO SIGPIPE crash!
    {Srv4, Cli4} = tcp_loopback_pair([{nodelay, true}]),
    try
        {ok, Fd4} = inet:getfd(Srv4),
        ok = gen_tcp:close(Cli4),
        {error, PeerErr} = write_until_peer_err(Fd4, <<"ping-closed-peer">>, 50),
        ?assert(PeerErr =:= epipe orelse PeerErr =:= econnreset)
    after
        _ = gen_tcp:close(Srv4)
    end.

%%====================================================================
%% 6. 16-Core Parallel Concurrency Stress Test
%%====================================================================

parallel_16core_stress_test() ->
    Parent = self(),
    Workers = 32,
    Payload = sunbeam_nif:buf_fill(32 * 1024, <<"parallel-stress-data-">>),
    ExpectedHash = sunbeam_nif:crypto_sha256(Payload),
    Pids = [spawn_link(fun() ->
        {ok, Gz} = sunbeam_nif:zlib_gzip(Payload, 1),
        {ok, Raw} = sunbeam_nif:zlib_gunzip(Gz),
        true = (Raw =:= Payload),
        true = (sunbeam_nif:crypto_sha256(Raw) =:= ExpectedHash),
        {ok, DK} = sunbeam_nif:crypto_pbkdf2(sha256, <<"pass">>, <<"salt">>, 2000, 32),
        true = (byte_size(DK) =:= 32),
        B64 = sunbeam_nif:buf_b64_encode(Raw, true),
        true = (sunbeam_nif:buf_b64_decode(B64, true) =:= Payload),
        M = sunbeam_nif:url_parse_fast(<<"https://api.example.com:8443/v1/users?active=true#list">>),
        true = (maps:get(hostname, M) =:= <<"api.example.com">>),
        Parent ! {done, self()}
    end) || _ <- lists:seq(1, Workers)],
    lists:foreach(fun(Pid) ->
        receive {done, Pid} -> ok after 10000 -> error(timeout) end
    end, Pids).

%%====================================================================
%% Microbenchmarks (call via: erl -noshell -pa runtime/nif -s sunbeam_nif_tests bench -s init stop)
%%====================================================================

bench() ->
    io:format("=== sunbeam_nif Microbenchmarks (OTP ~s, ~p schedulers) ===~n",
              [erlang:system_info(otp_release), erlang:system_info(schedulers_online)]),

    %% 1. fs_read_file 16-core parallel (16000 reads of 4KB file)
    TmpFile = <<"/tmp/sunbeam_nif_bench_4k.bin">>,
    Data4K = sunbeam_nif:buf_fill(4096, <<"sunbeam-benchmark-line-0123456789\n">>),
    ok = sunbeam_nif:fs_write_file(TmpFile, Data4K),
    TmpStr = binary_to_list(TmpFile),

    T_fs_erl = time_parallel(16, 1000, fun() -> {ok, _} = file:read_file(TmpStr) end),
    T_fs_nif = time_parallel(16, 1000, fun() -> {ok, _} = sunbeam_nif:fs_read_file(TmpFile) end),
    io:format("fs_read_file (4KB x 16k, 16 cores):  file:read_file=~.2fms | nif=~.2fms (~.1fx)~n",
              [T_fs_erl, T_fs_nif, T_fs_erl / max(T_fs_nif, 0.001)]),

    T_st_erl = time_parallel(16, 1000, fun() -> {ok, _} = file:read_file_info(TmpStr) end),
    T_st_nif = time_parallel(16, 1000, fun() -> {ok, _} = sunbeam_nif:fs_stat(TmpFile) end),
    io:format("fs_stat (16k, 16 cores):             file_info=~.2fms      | nif=~.2fms (~.1fx)~n",
              [T_st_erl, T_st_nif, T_st_erl / max(T_st_nif, 0.001)]),

    %% 2. Buffer hex & base64 (64KB x 1000)
    Data64K = sunbeam_nif:buf_fill(65536, <<"0123456789abcdef">>),
    T_hex_erl = time_loop(1000, fun() -> string:lowercase(binary:encode_hex(Data64K)) end),
    T_hex_nif = time_loop(1000, fun() -> sunbeam_nif:buf_hex_encode(Data64K) end),
    io:format("buf_hex_encode (64KB x 1k):          erlang=~.2fms         | nif=~.2fms (~.1fx)~n",
              [T_hex_erl, T_hex_nif, T_hex_erl / max(T_hex_nif, 0.001)]),

    T_b64_erl = time_loop(1000, fun() -> base64:encode(Data64K) end),
    T_b64_nif = time_loop(1000, fun() -> sunbeam_nif:buf_b64_encode(Data64K, false) end),
    io:format("buf_b64_encode (64KB x 1k):          base64=~.2fms         | nif=~.2fms (~.1fx)~n",
              [T_b64_erl, T_b64_nif, T_b64_erl / max(T_b64_nif, 0.001)]),

    B64_64K = sunbeam_nif:buf_b64_encode(Data64K, false),
    T_b64d_erl = time_loop(1000, fun() -> base64:decode(B64_64K) end),
    T_b64d_nif = time_loop(1000, fun() -> sunbeam_nif:buf_b64_decode(B64_64K, false) end),
    io:format("buf_b64_decode (64KB x 1k):          base64=~.2fms         | nif=~.2fms (~.1fx)~n",
              [T_b64d_erl, T_b64d_nif, T_b64d_erl / max(T_b64d_nif, 0.001)]),

    %% 3. zlib gzip/gunzip (16KB x 500, 16-core parallel vs OTP zlib:gzip)
    Data16K = sunbeam_nif:buf_fill(16384, <<"The quick brown fox jumps over the lazy dog 1234567890.\n">>),
    T_gz_erl = time_parallel(16, 100, fun() -> zlib:gunzip(zlib:gzip(Data16K)) end),
    T_gz_nif = time_parallel(16, 100, fun() ->
        {ok, G} = sunbeam_nif:zlib_gzip(Data16K, -1),
        {ok, _} = sunbeam_nif:zlib_gunzip(G)
    end),
    io:format("zlib gzip+gunzip (16KB x 1.6k, 16c): otp_zlib=~.2fms       | nif=~.2fms (~.1fx)~n",
              [T_gz_erl, T_gz_nif, T_gz_erl / max(T_gz_nif, 0.001)]),

    %% 4. PBKDF2 16-core scaling (16 x 50000 iters)
    T_pb_1c = time_loop(16, fun() ->
        {ok, _} = sunbeam_nif:crypto_pbkdf2(sha256, <<"password">>, <<"salt">>, 50000, 32)
    end),
    T_pb_16c = time_parallel(16, 1, fun() ->
        {ok, _} = sunbeam_nif:crypto_pbkdf2(sha256, <<"password">>, <<"salt">>, 50000, 32)
    end),
    io:format("crypto_pbkdf2 (16 x 50k iters):      1-core=~.2fms         | 16-core=~.2fms (~.1fx scaling)~n",
              [T_pb_1c, T_pb_16c, T_pb_1c / max(T_pb_16c, 0.001)]),

    %% 5. path / qs / url (100k ops)
    T_path = time_loop(100000, fun() -> sunbeam_nif:path_posix_normalize(<<"/a/b/c/../d//e/./f">>) end),
    T_qs = time_loop(100000, fun() -> sunbeam_nif:qs_parse(<<"a=1&b=hello%20world&c=3&d=foo+bar">>, <<"&">>, <<"=">>, 1000) end),
    T_url = time_loop(100000, fun() -> sunbeam_nif:url_parse_fast(<<"https://api.example.com:8443/v1/items/42?sort=asc#top">>) end),
    io:format("path_posix_normalize (100k):         ~.2fms (~.1f ns/op)~n", [T_path, T_path * 10.0]),
    io:format("qs_parse (100k):                     ~.2fms (~.1f ns/op)~n", [T_qs, T_qs * 10.0]),
    io:format("url_parse_fast (100k):               ~.2fms (~.1f ns/op)~n", [T_url, T_url * 10.0]),

    %% 6. utf16_len & ascii_lowercase (100k ops)
    SampleStr = <<"Content-Type: application/json; charset=utf-8; X-Request-Id=12345">>,
    T_u16 = time_loop(100000, fun() -> sunbeam_nif:utf16_len(SampleStr) end),
    T_low = time_loop(100000, fun() -> sunbeam_nif:ascii_lowercase(SampleStr) end),
    io:format("utf16_len (100k):                    ~.2fms (~.1f ns/op)~n", [T_u16, T_u16 * 10.0]),
    io:format("ascii_lowercase (100k):              ~.2fms (~.1f ns/op)~n", [T_low, T_low * 10.0]),

    %% 7. Exact 13-sqlite workload (2000 INSERT + 2000 SELECT get + 200 UPDATE + 200 ORDER BY LIMIT all)
    T_sq0 = erlang:monotonic_time(microsecond),
    {ok, SqDb} = sunbeam_nif:sqlite_open(<<":memory:">>),
    ok = sunbeam_nif:sqlite_exec(SqDb, <<"CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT NOT NULL, category INTEGER NOT NULL, score INTEGER NOT NULL);">>),
    {ok, SqIns} = sunbeam_nif:sqlite_prepare(SqDb, <<"INSERT INTO items (code, category, score) VALUES (?, ?, ?)">>),
    {ok, SqGet} = sunbeam_nif:sqlite_prepare(SqDb, <<"SELECT id, code, score FROM items WHERE id = ?">>),
    {ok, SqUpd} = sunbeam_nif:sqlite_prepare(SqDb, <<"UPDATE items SET score = ? WHERE id = ?">>),
    {ok, SqTop} = sunbeam_nif:sqlite_prepare(SqDb, <<"SELECT id, score FROM items WHERE category = ? ORDER BY score DESC LIMIT ?">>),
    lists:foreach(fun(I) ->
        {ok, 1, _} = sunbeam_nif:sqlite_run(SqIns, [<<"item-", (integer_to_binary(I))/binary>>, I band 15, (I * 37) rem 10000])
    end, lists:seq(1, 2000)),
    lists:foreach(fun(I) ->
        {ok, #{<<"id">> := I}} = sunbeam_nif:sqlite_get_map(SqGet, [I])
    end, lists:seq(1, 2000)),
    lists:foreach(fun(I) ->
        Id = ((I * 7) rem 2000) + 1,
        {ok, 1, _} = sunbeam_nif:sqlite_run(SqUpd, [(I * 101) rem 10000, Id])
    end, lists:seq(1, 200)),
    lists:foreach(fun(I) ->
        {ok, _} = sunbeam_nif:sqlite_all_maps(SqTop, [I band 15, 5])
    end, lists:seq(0, 199)),
    ok = sunbeam_nif:sqlite_close(SqDb),
    T_sq1 = erlang:monotonic_time(microsecond),
    io:format("sqlite 13-sqlite workload (4400 ops):~.2fms (vs 7347ms pure-Erlang / 14.14ms Bun!)~n",
              [(T_sq1 - T_sq0) / 1000.0]),

    %% 8. mutbuf 524,288 writeUInt32BE on 64KB buffer (vs 7,900ms immutable binary copies!)
    Mb64 = sunbeam_nif:mutbuf_alloc(65536),
    T_mb = time_loop(524288, fun() -> sunbeam_nif:mutbuf_write_u32_be(Mb64, 16, 16#12345678) end),
    io:format("mutbuf_write_u32_be (524k on 64KB):  ~.2fms (~.1f ns/op vs 7900ms immutable!)~n",
              [T_mb, (T_mb * 1000000.0) / 524288.0]),

    SampleReq = <<"GET /api/v1/items/42 HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nConnection: keep-alive\r\nAccept: application/json\r\n\r\n">>,
    T_hp = time_loop(100000, fun() -> sunbeam_nif:http_parse_request(SampleReq) end),
    T_hpx = time_loop(100000, fun() -> sunbeam_nif:http_parse_request_ex(SampleReq) end),
    io:format("http_parse_request (100k):           ~.2fms (~.1f ns/op)~n", [T_hp, T_hp * 10.0]),
    io:format("http_parse_request_ex (100k):        ~.2fms (~.1f ns/op)~n", [T_hpx, T_hpx * 10.0]),

    T_hb = time_loop(100000, fun() ->
        sunbeam_nif:http_build_response(
            200, <<"OK">>,
            [{<<"Content-Type">>, <<"application/json">>}, {<<"Connection">>, <<"keep-alive">>}],
            <<"{\"id\":42,\"ok\":true}">>
        )
    end),
    T_hbi = time_loop(100000, fun() ->
        sunbeam_nif:http_build_response_iolist(
            200, <<"OK">>,
            [{<<"Content-Type">>, <<"application/json">>}, {<<"Connection">>, <<"keep-alive">>}],
            <<"{\"id\":42,\"ok\":true}">>
        )
    end),
    io:format("http_build_response (100k):          ~.2fms (~.1f ns/op)~n", [T_hb, T_hb * 10.0]),
    io:format("http_build_response_iolist (100k):   ~.2fms (~.1f ns/op)~n", [T_hbi, T_hbi * 10.0]),

    T_qss = time_loop(100000, fun() ->
        sunbeam_nif:qs_stringify_pairs([{<<"id">>, <<"123">>}, {<<"name">>, <<"user 7">>}, {<<"ok">>, <<"true">>}], <<"&">>, <<"=">>)
    end),
    io:format("qs_stringify_pairs (100k):           ~.2fms (~.1f ns/op)~n", [T_qss, T_qss * 10.0]),

    T_shx = time_loop(100000, fun() -> sunbeam_nif:crypto_sha256_hex(<<"payload-benchmark-message-123456">>) end),
    io:format("crypto_sha256_hex (100k):            ~.2fms (~.1f ns/op)~n", [T_shx, T_shx * 10.0]),

    %% 9. AVX2 WebSocket unmask (64KB x 1k) + frame parse/encode (100k)
    WsMask = <<16#AA, 16#BB, 16#CC, 16#DD>>,
    T_wsu = time_loop(1000, fun() -> sunbeam_nif:ws_unmask(Data64K, WsMask) end),
    io:format("ws_unmask (64KB x 1k, AVX2):         ~.2fms (~.1f GB/s)~n",
              [T_wsu, (64.0 * 1000.0) / max(T_wsu * 1024.0, 0.001)]),
    WsMsg = <<"{\"user\":\"alice\",\"msg\":\"hello broadcast world!\"}">>,
    WsFrm = sunbeam_nif:ws_frame_encode(1, WsMsg),
    T_wsf = time_loop(100000, fun() ->
        _ = sunbeam_nif:ws_frame_encode(1, WsMsg),
        _ = sunbeam_nif:ws_parse_frames(WsFrm)
    end),
    io:format("ws_frame_encode+parse (100k):        ~.2fms (~.1f ns/op)~n", [T_wsf, T_wsf * 10.0]),

    T_mbs = time_loop(100000, fun() -> sunbeam_nif:mutbuf_alloc_unsafe(14) end),
    io:format("mutbuf_alloc_unsafe(14B inline,100k):~.2fms (~.1f ns/op)~n", [T_mbs, T_mbs * 10.0]),

    _ = file:delete(TmpStr),
    ok.

time_loop(N, Fun) ->
    T0 = erlang:monotonic_time(microsecond),
    loop_n(N, Fun),
    T1 = erlang:monotonic_time(microsecond),
    (T1 - T0) / 1000.0.

loop_n(0, _Fun) -> ok;
loop_n(N, Fun) ->
    _ = Fun(),
    loop_n(N - 1, Fun).

time_parallel(Workers, PerWorker, Fun) ->
    Parent = self(),
    T0 = erlang:monotonic_time(microsecond),
    Pids = [spawn_link(fun() ->
        loop_n(PerWorker, Fun),
        Parent ! {bench_done, self()}
    end) || _ <- lists:seq(1, Workers)],
    lists:foreach(fun(P) ->
        receive {bench_done, P} -> ok end
    end, Pids),
    T1 = erlang:monotonic_time(microsecond),
    (T1 - T0) / 1000.0.
