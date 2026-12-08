%%%-------------------------------------------------------------------
%%% @doc Comprehensive EUnit & microbenchmark suite for `tsbeam_nif`.
%%% @end
%%%-------------------------------------------------------------------
-module(tsbeam_nif_tests).

-include_lib("eunit/include/eunit.hrl").

-export([bench/0]).

%%====================================================================
%% 0. Module Loaded
%%====================================================================

loaded_test() ->
    ?assertEqual(true, tsbeam_nif:is_loaded()).

%%====================================================================
%% 1. Direct POSIX fs NIFs
%%====================================================================

fs_basic_test() ->
    TmpDir = <<"/tmp/tsbeam_nif_test_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    ok = file:make_dir(binary_to_list(TmpDir)),
    try
        File = <<TmpDir/binary, "/hello.txt">>,
        Link = <<TmpDir/binary, "/hello.link">>,
        BigFile = <<TmpDir/binary, "/big.bin">>,
        EmptyFile = <<TmpDir/binary, "/empty.bin">>,
        Missing = <<TmpDir/binary, "/does_not_exist">>,

        ?assertEqual(false, tsbeam_nif:fs_exists(File)),
        ?assertEqual({error, enoent}, tsbeam_nif:fs_read_file(Missing)),
        ?assertEqual({error, enoent}, tsbeam_nif:fs_stat(Missing)),
        ?assertEqual({error, enoent}, tsbeam_nif:fs_lstat(Missing)),

        %% Embedded NUL byte rejected
        ?assertEqual({error, einval}, tsbeam_nif:fs_read_file(<<"/tmp/a", 0, "b">>)),
        ?assertEqual(false, tsbeam_nif:fs_exists(<<"/tmp/a", 0, "b">>)),

        %% Write + read + append small file (inline fast path)
        ?assertEqual(ok, tsbeam_nif:fs_write_file(File, <<"hello">>)),
        ?assertEqual(true, tsbeam_nif:fs_exists(File)),
        ?assertEqual({ok, <<"hello">>}, tsbeam_nif:fs_read_file(File)),
        ?assertEqual(ok, tsbeam_nif:fs_append_file(File, <<" world">>)),
        ?assertEqual({ok, <<"hello world">>}, tsbeam_nif:fs_read_file(File)),

        %% Empty file
        ?assertEqual(ok, tsbeam_nif:fs_write_file(EmptyFile, <<>>)),
        ?assertEqual({ok, <<>>}, tsbeam_nif:fs_read_file(EmptyFile)),

        %% Large file crossing dirty-IO threshold (> 256KB)
        BigData = tsbeam_nif:buf_fill(512 * 1024, <<"0123456789abcdef">>),
        ?assertEqual(ok, tsbeam_nif:fs_write_file(BigFile, BigData)),
        ?assertEqual({ok, BigData}, tsbeam_nif:fs_read_file(BigFile)),

        %% Reading a directory yields {error, eisdir}
        ?assertEqual({error, eisdir}, tsbeam_nif:fs_read_file(TmpDir)),

        %% stat & stat_full on regular file and directory
        {ok, {regular, 11, Mode, _Uid, _Gid, Atime, Mtime, Ctime, Btime}} = tsbeam_nif:fs_stat(File),
        ?assert(Mode > 0),
        ?assert(is_float(Atime) andalso Atime > 1.0e12),
        ?assert(is_float(Mtime) andalso Mtime > 1.0e12),
        ?assert(is_float(Ctime) andalso Ctime > 1.0e12),
        ?assert(is_float(Btime) andalso Btime > 1.0e12),

        {ok, {regular, 11, _, _, _, _, _, _, _, _Dev, Ino, Nlink, _Rdev, Blksize, _Blocks}} =
            tsbeam_nif:fs_stat_full(File),
        ?assert(Ino > 0),
        ?assertEqual(1, Nlink),
        ?assert(Blksize > 0),

        {ok, {directory, _, _, _, _, _, _, _, _}} = tsbeam_nif:fs_stat(TmpDir),

        %% Symlink: lstat -> symlink, stat -> regular
        ok = file:make_symlink(binary_to_list(File), binary_to_list(Link)),
        {ok, {symlink, _, _, _, _, _, _, _, _}} = tsbeam_nif:fs_lstat(Link),
        {ok, {regular, 11, _, _, _, _, _, _, _}} = tsbeam_nif:fs_stat(Link),
        {ok, {symlink, _, _, _, _, _, _, _, _, _, _, _, _, _, _}} = tsbeam_nif:fs_lstat_full(Link),

        %% readdir
        {ok, Entries} = tsbeam_nif:fs_readdir(TmpDir),
        ?assertEqual(
            [<<"big.bin">>, <<"empty.bin">>, <<"hello.link">>, <<"hello.txt">>],
            lists:sort(Entries)
        ),

        %% Virtual 0-size /proc file if present on Linux
        case tsbeam_nif:fs_exists(<<"/proc/version">>) of
            true ->
                {ok, ProcVer} = tsbeam_nif:fs_read_file(<<"/proc/version">>),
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
    ?assertEqual(<<>>, tsbeam_nif:buf_hex_encode(<<>>)),
    ?assertEqual(<<"0001020a0f10feff">>, tsbeam_nif:buf_hex_encode(<<0,1,2,10,15,16,254,255>>)),
    ?assertEqual(<<"68656c6c6f">>, tsbeam_nif:buf_hex_encode(<<"hello">>)),

    ?assertEqual(<<>>, tsbeam_nif:buf_hex_decode(<<>>)),
    ?assertEqual(<<"hello">>, tsbeam_nif:buf_hex_decode(<<"68656c6c6f">>)),
    ?assertEqual(<<"hello">>, tsbeam_nif:buf_hex_decode(<<"68656C6C6F">>)),
    %% Node.js v24 exact semantics: stop at first invalid char or odd trailing char
    ?assertEqual(<<"ab">>, tsbeam_nif:buf_hex_decode(<<"6162zz6364">>)),
    ?assertEqual(<<"ab">>, tsbeam_nif:buf_hex_decode(<<"61626">>)),
    ?assertEqual(<<>>, tsbeam_nif:buf_hex_decode(<<"z6162">>)).

buf_b64_test() ->
    ?assertEqual(<<>>, tsbeam_nif:buf_b64_encode(<<>>, false)),
    ?assertEqual(<<>>, tsbeam_nif:buf_b64_encode(<<>>, true)),
    ?assertEqual(<<"Zg==">>, tsbeam_nif:buf_b64_encode(<<"f">>, false)),
    ?assertEqual(<<"Zm8=">>, tsbeam_nif:buf_b64_encode(<<"fo">>, false)),
    ?assertEqual(<<"Zm9v">>, tsbeam_nif:buf_b64_encode(<<"foo">>, false)),
    ?assertEqual(<<"Zg">>, tsbeam_nif:buf_b64_encode(<<"f">>, true)),
    ?assertEqual(<<"Zm8">>, tsbeam_nif:buf_b64_encode(<<"fo">>, true)),
    %% +/ -> -_ in base64url
    Raw = <<251, 255, 254>>,
    ?assertEqual(<<"+//+">>, tsbeam_nif:buf_b64_encode(Raw, false)),
    ?assertEqual(<<"-__-">>, tsbeam_nif:buf_b64_encode(Raw, true)),

    %% Roundtrip + lenient decode (whitespace, unpadded, base64url)
    ?assertEqual(<<"Hello">>, tsbeam_nif:buf_b64_decode(<<"SGVs bG8=">>, false)),
    ?assertEqual(<<"hello">>, tsbeam_nif:buf_b64_decode(<<"aGVsbG8">>, false)),
    ?assertEqual(Raw, tsbeam_nif:buf_b64_decode(<<"-__-">>, true)),
    ?assertEqual(<<16#48,16#65,16#6c,16#f9,16#b1,16#bc>>,
                 tsbeam_nif:buf_b64_decode(<<"SGVs-bG8_">>, true)),
    Big = crypto:strong_rand_bytes(10007),
    ?assertEqual(Big, tsbeam_nif:buf_b64_decode(tsbeam_nif:buf_b64_encode(Big, false), false)),
    ?assertEqual(Big, tsbeam_nif:buf_b64_decode(tsbeam_nif:buf_b64_encode(Big, true), true)).

buf_search_swap_fill_cmp_concat_test() ->
    %% indexOf / lastIndexOf
    ?assertEqual(6, tsbeam_nif:buf_index_of(<<"hello world world">>, <<"world">>, 0)),
    ?assertEqual(12, tsbeam_nif:buf_index_of(<<"hello world world">>, <<"world">>, 7)),
    ?assertEqual(-1, tsbeam_nif:buf_index_of(<<"hello world">>, <<"xyz">>, 0)),
    ?assertEqual(2, tsbeam_nif:buf_index_of(<<"hello">>, <<"l">>, 0)),
    ?assertEqual(3, tsbeam_nif:buf_index_of(<<"hello">>, <<"l">>, -2)),
    ?assertEqual(3, tsbeam_nif:buf_index_of(<<"hello">>, <<>>, 3)),
    ?assertEqual(5, tsbeam_nif:buf_index_of(<<"hello">>, <<>>, 99)),
    ?assertEqual(12, tsbeam_nif:buf_last_index_of(<<"hello world world">>, <<"world">>, 100)),
    ?assertEqual(6, tsbeam_nif:buf_last_index_of(<<"hello world world">>, <<"world">>, 11)),

    %% swap16 / swap32 / swap64
    ?assertEqual(<<2,1,4,3>>, tsbeam_nif:buf_swap16(<<1,2,3,4>>)),
    ?assertEqual(<<4,3,2,1,8,7,6,5>>, tsbeam_nif:buf_swap32(<<1,2,3,4,5,6,7,8>>)),
    ?assertEqual(<<8,7,6,5,4,3,2,1>>, tsbeam_nif:buf_swap64(<<1,2,3,4,5,6,7,8>>)),
    ?assertError(badarg, tsbeam_nif:buf_swap16(<<1,2,3>>)),
    ?assertError(badarg, tsbeam_nif:buf_swap32(<<1,2,3>>)),
    ?assertError(badarg, tsbeam_nif:buf_swap64(<<1,2,3,4>>)),

    %% fill
    ?assertEqual(<<>>, tsbeam_nif:buf_fill(0, <<"abc">>)),
    ?assertEqual(<<0,0,0,0>>, tsbeam_nif:buf_fill(4, <<>>)),
    ?assertEqual(<<"aaaaa">>, tsbeam_nif:buf_fill(5, <<"a">>)),
    ?assertEqual(<<"abcabcab">>, tsbeam_nif:buf_fill(8, <<"abc">>)),
    ?assertEqual(<<"ab">>, tsbeam_nif:buf_fill(2, <<"abcdef">>)),

    %% compare
    ?assertEqual(0, tsbeam_nif:buf_compare(<<"abc">>, <<"abc">>)),
    ?assertEqual(-1, tsbeam_nif:buf_compare(<<"abc">>, <<"abd">>)),
    ?assertEqual(1, tsbeam_nif:buf_compare(<<"abd">>, <<"abc">>)),
    ?assertEqual(-1, tsbeam_nif:buf_compare(<<"ab">>, <<"abc">>)),
    ?assertEqual(1, tsbeam_nif:buf_compare(<<"abc">>, <<"ab">>)),

    %% concat
    ?assertEqual(<<>>, tsbeam_nif:buf_concat([])),
    ?assertEqual(<<"only">>, tsbeam_nif:buf_concat([<<"only">>])),
    ?assertEqual(<<"abcdef">>, tsbeam_nif:buf_concat([<<"ab">>, <<>>, <<"cd">>, <<"ef">>])).

%%====================================================================
%% 3. Native path, querystring & url NIFs
%%====================================================================

path_posix_test() ->
    %% normalize
    ?assertEqual(<<".">>, tsbeam_nif:path_posix_normalize(<<>>)),
    ?assertEqual(<<".">>, tsbeam_nif:path_posix_normalize(<<".">>)),
    ?assertEqual(<<"./">>, tsbeam_nif:path_posix_normalize(<<"./">>)),
    ?assertEqual(<<"/">>, tsbeam_nif:path_posix_normalize(<<"/">>)),
    ?assertEqual(<<"/">>, tsbeam_nif:path_posix_normalize(<<"/..">>)),
    ?assertEqual(<<"/">>, tsbeam_nif:path_posix_normalize(<<"/../">>)),
    ?assertEqual(<<"/foo/bar/baz/asdf">>, tsbeam_nif:path_posix_normalize(<<"/foo/bar//baz/asdf/quux/..">>)),
    ?assertEqual(<<"/foo/bar/baz/asdf/">>, tsbeam_nif:path_posix_normalize(<<"/foo/bar//baz/asdf/quux/../">>)),
    ?assertEqual(<<"../../a">>, tsbeam_nif:path_posix_normalize(<<"../../a">>)),
    ?assertEqual(<<"..">>, tsbeam_nif:path_posix_normalize(<<"foo/../..">>)),

    %% join
    ?assertEqual(<<".">>, tsbeam_nif:path_posix_join([])),
    ?assertEqual(<<".">>, tsbeam_nif:path_posix_join([<<>>, <<>>])),
    ?assertEqual(<<"/foo/bar/baz/asdf">>, tsbeam_nif:path_posix_join([<<"/foo">>, <<"bar">>, <<"baz/asdf">>, <<"quux">>, <<"..">>])),
    ?assertEqual(<<"a/b">>, tsbeam_nif:path_posix_join([<<"a">>, <<>>, <<"b">>])),

    %% dirname
    ?assertEqual(<<".">>, tsbeam_nif:path_posix_dirname(<<>>)),
    ?assertEqual(<<"/">>, tsbeam_nif:path_posix_dirname(<<"/">>)),
    ?assertEqual(<<"/">>, tsbeam_nif:path_posix_dirname(<<"/a">>)),
    ?assertEqual(<<"//">>, tsbeam_nif:path_posix_dirname(<<"//foo">>)),
    ?assertEqual(<<"/a/b">>, tsbeam_nif:path_posix_dirname(<<"/a/b/c">>)),
    ?assertEqual(<<"/a/b">>, tsbeam_nif:path_posix_dirname(<<"/a/b/c/">>)),
    ?assertEqual(<<".">>, tsbeam_nif:path_posix_dirname(<<"foo">>)),

    %% basename (verified against Node v24.22.3)
    ?assertEqual(<<"bbb">>, tsbeam_nif:path_posix_basename(<<"/aaa/bbb">>, <<"bbb">>)),
    ?assertEqual(<<>>, tsbeam_nif:path_posix_basename(<<"bbb">>, <<"bbb">>)),
    ?assertEqual(<<"aaa">>, tsbeam_nif:path_posix_basename(<<"aaa/">>, <<"aaa">>)),
    ?assertEqual(<<"bbb">>, tsbeam_nif:path_posix_basename(<<"/aaa/bbb">>, <<"/bbb">>)),
    ?assertEqual(<<"bbb">>, tsbeam_nif:path_posix_basename(<<"/aaa/bbb.js">>, <<".js">>)),
    ?assertEqual(<<"bbb.js">>, tsbeam_nif:path_posix_basename(<<"/aaa/bbb.js">>, undefined)),
    ?assertEqual(<<>>, tsbeam_nif:path_posix_basename(<<"///">>, <<>>)),

    %% extname (verified against Node v24.22.3)
    ?assertEqual(<<>>, tsbeam_nif:path_posix_extname(<<".bashrc">>)),
    ?assertEqual(<<>>, tsbeam_nif:path_posix_extname(<<"..">>)),
    ?assertEqual(<<>>, tsbeam_nif:path_posix_extname(<<".">>)),
    ?assertEqual(<<".">>, tsbeam_nif:path_posix_extname(<<"index.">>)),
    ?assertEqual(<<".html">>, tsbeam_nif:path_posix_extname(<<"index.html">>)),
    ?assertEqual(<<".foo">>, tsbeam_nif:path_posix_extname(<<"..foo">>)),
    ?assertEqual(<<".">>, tsbeam_nif:path_posix_extname(<<".a.">>)),
    ?assertEqual(<<>>, tsbeam_nif:path_posix_extname(<<"a/b/..">>)).

querystring_test() ->
    ?assertEqual(<<"a%20b!~*()'-_.%2B%25%2F">>, tsbeam_nif:qs_escape(<<"a b!~*()'-_.+%/">>)),
    ?assertEqual(<<"plain_text-123.ok">>, tsbeam_nif:qs_escape(<<"plain_text-123.ok">>)),
    %% Lone surrogate -> error
    ?assertEqual(error, tsbeam_nif:qs_escape(<<16#ED, 16#A0, 16#80>>)),
    ?assertEqual(error, tsbeam_nif:qs_escape(<<16#ED, 16#B0, 16#80>>)),
    %% Valid WTF-8 surrogate pair U+D83D U+DE00 -> U+1F600 -> %F0%9F%98%80
    ?assertEqual(<<"%F0%9F%98%80">>, tsbeam_nif:qs_escape(<<16#ED, 16#A0, 16#BD, 16#ED, 16#B8, 16#80>>)),

    %% unescape/1 (Node qs.unescape keeps '+') vs unescape/2 (decodeSpaces=true)
    ?assertEqual(<<"a+b c%2G%2">>, tsbeam_nif:qs_unescape(<<"a+b%20c%2G%2">>)),
    ?assertEqual(<<"a b c%2G%2">>, tsbeam_nif:qs_unescape(<<"a+b%20c%2G%2">>, true)),

    %% parse
    ?assertEqual(
        [{<<"a">>, <<"1 2">>}, {<<"b">>, <<"hello world">>}, {<<"c">>, <<>>}, {<<"a">>, <<"3">>}],
        tsbeam_nif:qs_parse(<<"a=1+2&b=hello%20world&&c&a=3">>, <<"&">>, <<"=">>, 1000)
    ),
    %% maxKeys limit
    ?assertEqual(
        [{<<"a">>, <<"1">>}, {<<"b">>, <<"2">>}],
        tsbeam_nif:qs_parse(<<"a=1&b=2&c=3">>, <<"&">>, <<"=">>, 2)
    ),
    %% custom sep & eq
    ?assertEqual(
        [{<<"k1">>, <<"v1">>}, {<<"k2">>, <<"v2">>}],
        tsbeam_nif:qs_parse(<<"k1::v1;;k2::v2">>, <<";;">>, <<"::">>, 0)
    ).

url_parse_fast_test() ->
    M1 = tsbeam_nif:url_parse_fast(<<"https://user:pass@EXAMPLE.COM:443/a/b/../c?x=1&y=2#top">>),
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

    M2 = tsbeam_nif:url_parse_fast(<<"http://127.0.0.1:8080">>),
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

    M3 = tsbeam_nif:url_parse_fast(<<"file:///tmp/test.txt">>),
    ?assertEqual(<<"file:">>, maps:get(protocol, M3)),
    ?assertEqual(<<"null">>, maps:get(origin, M3)),
    ?assertEqual(<<"/tmp/test.txt">>, maps:get(pathname, M3)),

    %% Exotic inputs cleanly return `error` so Erlang WHATWG parser handles them
    ?assertEqual(error, tsbeam_nif:url_parse_fast(<<"http://[::1]:8080/">>)),
    ?assertEqual(error, tsbeam_nif:url_parse_fast(<<"https://example.com/café"/utf8>>)),
    ?assertEqual(error, tsbeam_nif:url_parse_fast(<<"custom:opaque">>)),
    ?assertEqual(error, tsbeam_nif:url_parse_fast(<<"not a url">>)),
    ?assertEqual(error, tsbeam_nif:url_parse_fast(<<"http://example.com:99999/">>)).

%%====================================================================
%% 4. Native Multi-Core crypto & zlib NIFs
%%====================================================================

crypto_test() ->
    %% SHA-256 small (inline) & large (dirty CPU)
    ?assertEqual(crypto:hash(sha256, <<>>), tsbeam_nif:crypto_sha256(<<>>)),
    ?assertEqual(crypto:hash(sha256, <<"hello world">>), tsbeam_nif:crypto_sha256(<<"hello world">>)),
    Big = tsbeam_nif:buf_fill(128 * 1024, <<"crypto-test-payload!">>),
    ?assertEqual(crypto:hash(sha256, Big), tsbeam_nif:crypto_sha256(Big)),

    %% General hash & HMAC
    ?assertEqual({ok, crypto:hash(sha512, <<"abc">>)}, tsbeam_nif:crypto_hash(sha512, <<"abc">>)),
    ?assertEqual({ok, crypto:mac(hmac, sha256, <<"key">>, <<"data">>)},
                 tsbeam_nif:crypto_hmac(sha256, <<"key">>, <<"data">>)),
    ?assertEqual({ok, crypto:mac(hmac, sha512, <<"key">>, Big)},
                 tsbeam_nif:crypto_hmac(sha512, <<"key">>, Big)),
    ?assertEqual({error, unsupported_algorithm}, tsbeam_nif:crypto_hmac(bogus, <<"k">>, <<"d">>)),

    %% PBKDF2 small (inline) & heavy (dirty CPU)
    ?assertEqual({ok, crypto:pbkdf2_hmac(sha256, <<"password">>, <<"salt">>, 10, 32)},
                 tsbeam_nif:crypto_pbkdf2(sha256, <<"password">>, <<"salt">>, 10, 32)),
    ?assertEqual({ok, crypto:pbkdf2_hmac(sha512, <<"password">>, <<"salt">>, 5000, 64)},
                 tsbeam_nif:crypto_pbkdf2(sha512, <<"password">>, <<"salt">>, 5000, 64)),

    %% AES-128/192/256-GCM encrypt & decrypt (inline & dirty CPU)
    lists:foreach(fun(KeySize) ->
        Key = crypto:strong_rand_bytes(KeySize),
        Iv = crypto:strong_rand_bytes(12),
        Aad = <<"auth-header">>,
        Plain = <<"secret message payload">>,
        {ok, Ct, Tag} = tsbeam_nif:crypto_aes_gcm_enc(Key, Iv, Plain, Aad, 16),
        ?assertEqual(byte_size(Plain), byte_size(Ct)),
        ?assertEqual(16, byte_size(Tag)),
        ?assertEqual({ok, Plain}, tsbeam_nif:crypto_aes_gcm_dec(Key, Iv, Ct, Aad, Tag, 16)),
        %% Tampered tag must fail auth
        <<FirstByte, RestTag/binary>> = Tag,
        BadTag = <<(FirstByte bxor 1), RestTag/binary>>,
        ?assertEqual({error, auth_failed}, tsbeam_nif:crypto_aes_gcm_dec(Key, Iv, Ct, Aad, BadTag, 16))
    end, [16, 24, 32]),

    %% Large AES-256-GCM (dirty CPU)
    Key32 = crypto:strong_rand_bytes(32),
    Iv12 = crypto:strong_rand_bytes(12),
    {ok, BigCt, BigTag} = tsbeam_nif:crypto_aes_gcm_enc(Key32, Iv12, Big, <<"aad">>, 16),
    ?assertEqual({ok, Big}, tsbeam_nif:crypto_aes_gcm_dec(Key32, Iv12, BigCt, <<"aad">>, BigTag, 16)).

zlib_test() ->
    Small = <<"Hello, tsbeam native zlib NIF! Hello, tsbeam native zlib NIF!">>,
    Large = tsbeam_nif:buf_fill(128 * 1024, <<"The quick brown fox jumps over the lazy dog.\n">>),

    lists:foreach(fun(Payload) ->
        %% gzip / gunzip / unzip
        {ok, Gz} = tsbeam_nif:zlib_gzip(Payload, -1),
        ?assertEqual({ok, Payload}, tsbeam_nif:zlib_gunzip(Gz)),
        ?assertEqual({ok, Payload}, tsbeam_nif:zlib_unzip(Gz)),
        %% Verify compatibility with OTP zlib:gunzip/1
        ?assertEqual(Payload, zlib:gunzip(Gz)),

        %% deflate / inflate / unzip
        {ok, Def} = tsbeam_nif:zlib_deflate(Payload, 6),
        ?assertEqual({ok, Payload}, tsbeam_nif:zlib_inflate(Def)),
        ?assertEqual({ok, Payload}, tsbeam_nif:zlib_unzip(Def)),
        ?assertEqual(Payload, zlib:uncompress(Def)),

        %% raw deflate / inflate
        {ok, Raw} = tsbeam_nif:zlib_deflate_raw(Payload, 6),
        ?assertEqual({ok, Payload}, tsbeam_nif:zlib_inflate_raw(Raw))
    end, [<<>>, Small, Large]),

    %% Concatenated gzip members
    {ok, Gz1} = tsbeam_nif:zlib_gzip(<<"part1-">>, 6),
    {ok, Gz2} = tsbeam_nif:zlib_gzip(<<"part2">>, 6),
    ?assertEqual({ok, <<"part1-part2">>}, tsbeam_nif:zlib_gunzip(<<Gz1/binary, Gz2/binary>>)),

    %% Invalid / corrupted data
    ?assertMatch({error, _}, tsbeam_nif:zlib_gunzip(<<"not gzip data">>)),
    ?assertMatch({error, _}, tsbeam_nif:zlib_inflate(<<"not zlib data">>)),
    ?assertEqual({error, invalid_level}, tsbeam_nif:zlib_gzip(<<"hi">>, 99)).

%%====================================================================
%% 5. Native util / text helpers
%%====================================================================

strip_vt_and_utf8_test() ->
    ?assertEqual(<<"plain text">>, tsbeam_nif:strip_vt(<<"plain text">>)),
    ?assertEqual(<<"hello">>, tsbeam_nif:strip_vt(<<"\e[31mhello\e[0m">>)),
    ?assertEqual(<<"world">>, tsbeam_nif:strip_vt(<<27, "]0;title", 7, "world">>)),
    ?assertEqual(<<"world">>, tsbeam_nif:strip_vt(<<"\e]0;title\e\\world">>)),
    ?assertEqual(<<"hi">>, tsbeam_nif:strip_vt(<<16#C2, 16#9B, "31mhi", 16#C2, 16#9B, "0m">>)),

    %% UTF-8 valid (zero-copy) & invalid replacement (maximal subpart U+FFFD)
    Valid = <<"Hello, 世界! 🚀"/utf8>>,
    ?assertEqual(Valid, tsbeam_nif:utf8_valid_replace(Valid)),
    Rep = <<16#EF, 16#BF, 16#BD>>,
    %% Invalid single byte
    ?assertEqual(<<"a", Rep/binary, "b">>, tsbeam_nif:utf8_valid_replace(<<"a", 16#FF, "b">>)),
    %% Overlong 2-byte NUL (C0 80) -> two U+FFFD
    ?assertEqual(<<Rep/binary, Rep/binary>>, tsbeam_nif:utf8_valid_replace(<<16#C0, 16#80>>)),
    %% Surrogate U+D800 (ED A0 80) -> three U+FFFD
    ?assertEqual(<<Rep/binary, Rep/binary, Rep/binary>>,
                 tsbeam_nif:utf8_valid_replace(<<16#ED, 16#A0, 16#80>>)),
    %% Truncated valid 3-byte prefix (E2 82) -> single U+FFFD (maximal subpart!)
    ?assertEqual(Rep, tsbeam_nif:utf8_valid_replace(<<16#E2, 16#82>>)),
    %% Truncated valid 3-byte prefix followed by ASCII 'x' -> single U+FFFD + 'x'
    ?assertEqual(<<Rep/binary, "x">>, tsbeam_nif:utf8_valid_replace(<<16#E2, 16#82, "x">>)).

%%====================================================================
%% 6. 16-Core Parallel Concurrency Stress Test
%%====================================================================

parallel_16core_stress_test() ->
    Parent = self(),
    Workers = 32,
    Payload = tsbeam_nif:buf_fill(32 * 1024, <<"parallel-stress-data-">>),
    ExpectedHash = tsbeam_nif:crypto_sha256(Payload),
    Pids = [spawn_link(fun() ->
        {ok, Gz} = tsbeam_nif:zlib_gzip(Payload, 1),
        {ok, Raw} = tsbeam_nif:zlib_gunzip(Gz),
        true = (Raw =:= Payload),
        true = (tsbeam_nif:crypto_sha256(Raw) =:= ExpectedHash),
        {ok, DK} = tsbeam_nif:crypto_pbkdf2(sha256, <<"pass">>, <<"salt">>, 2000, 32),
        true = (byte_size(DK) =:= 32),
        B64 = tsbeam_nif:buf_b64_encode(Raw, true),
        true = (tsbeam_nif:buf_b64_decode(B64, true) =:= Payload),
        M = tsbeam_nif:url_parse_fast(<<"https://api.example.com:8443/v1/users?active=true#list">>),
        true = (maps:get(hostname, M) =:= <<"api.example.com">>),
        Parent ! {done, self()}
    end) || _ <- lists:seq(1, Workers)],
    lists:foreach(fun(Pid) ->
        receive {done, Pid} -> ok after 10000 -> error(timeout) end
    end, Pids).

%%====================================================================
%% Microbenchmarks (call via: erl -noshell -pa runtime/nif -s tsbeam_nif_tests bench -s init stop)
%%====================================================================

bench() ->
    io:format("=== tsbeam_nif Microbenchmarks (OTP ~s, ~p schedulers) ===~n",
              [erlang:system_info(otp_release), erlang:system_info(schedulers_online)]),

    %% 1. fs_read_file 16-core parallel (16000 reads of 4KB file)
    TmpFile = <<"/tmp/tsbeam_nif_bench_4k.bin">>,
    Data4K = tsbeam_nif:buf_fill(4096, <<"tsbeam-benchmark-line-0123456789\n">>),
    ok = tsbeam_nif:fs_write_file(TmpFile, Data4K),
    TmpStr = binary_to_list(TmpFile),

    T_fs_erl = time_parallel(16, 1000, fun() -> {ok, _} = file:read_file(TmpStr) end),
    T_fs_nif = time_parallel(16, 1000, fun() -> {ok, _} = tsbeam_nif:fs_read_file(TmpFile) end),
    io:format("fs_read_file (4KB x 16k, 16 cores):  file:read_file=~.2fms | nif=~.2fms (~.1fx)~n",
              [T_fs_erl, T_fs_nif, T_fs_erl / max(T_fs_nif, 0.001)]),

    T_st_erl = time_parallel(16, 1000, fun() -> {ok, _} = file:read_file_info(TmpStr) end),
    T_st_nif = time_parallel(16, 1000, fun() -> {ok, _} = tsbeam_nif:fs_stat(TmpFile) end),
    io:format("fs_stat (16k, 16 cores):             file_info=~.2fms      | nif=~.2fms (~.1fx)~n",
              [T_st_erl, T_st_nif, T_st_erl / max(T_st_nif, 0.001)]),

    %% 2. Buffer hex & base64 (64KB x 1000)
    Data64K = tsbeam_nif:buf_fill(65536, <<"0123456789abcdef">>),
    T_hex_erl = time_loop(1000, fun() -> string:lowercase(binary:encode_hex(Data64K)) end),
    T_hex_nif = time_loop(1000, fun() -> tsbeam_nif:buf_hex_encode(Data64K) end),
    io:format("buf_hex_encode (64KB x 1k):          erlang=~.2fms         | nif=~.2fms (~.1fx)~n",
              [T_hex_erl, T_hex_nif, T_hex_erl / max(T_hex_nif, 0.001)]),

    T_b64_erl = time_loop(1000, fun() -> base64:encode(Data64K) end),
    T_b64_nif = time_loop(1000, fun() -> tsbeam_nif:buf_b64_encode(Data64K, false) end),
    io:format("buf_b64_encode (64KB x 1k):          base64=~.2fms         | nif=~.2fms (~.1fx)~n",
              [T_b64_erl, T_b64_nif, T_b64_erl / max(T_b64_nif, 0.001)]),

    B64_64K = tsbeam_nif:buf_b64_encode(Data64K, false),
    T_b64d_erl = time_loop(1000, fun() -> base64:decode(B64_64K) end),
    T_b64d_nif = time_loop(1000, fun() -> tsbeam_nif:buf_b64_decode(B64_64K, false) end),
    io:format("buf_b64_decode (64KB x 1k):          base64=~.2fms         | nif=~.2fms (~.1fx)~n",
              [T_b64d_erl, T_b64d_nif, T_b64d_erl / max(T_b64d_nif, 0.001)]),

    %% 3. zlib gzip/gunzip (16KB x 500, 16-core parallel vs OTP zlib:gzip)
    Data16K = tsbeam_nif:buf_fill(16384, <<"The quick brown fox jumps over the lazy dog 1234567890.\n">>),
    T_gz_erl = time_parallel(16, 100, fun() -> zlib:gunzip(zlib:gzip(Data16K)) end),
    T_gz_nif = time_parallel(16, 100, fun() ->
        {ok, G} = tsbeam_nif:zlib_gzip(Data16K, -1),
        {ok, _} = tsbeam_nif:zlib_gunzip(G)
    end),
    io:format("zlib gzip+gunzip (16KB x 1.6k, 16c): otp_zlib=~.2fms       | nif=~.2fms (~.1fx)~n",
              [T_gz_erl, T_gz_nif, T_gz_erl / max(T_gz_nif, 0.001)]),

    %% 4. PBKDF2 16-core scaling (16 x 50000 iters)
    T_pb_1c = time_loop(16, fun() ->
        {ok, _} = tsbeam_nif:crypto_pbkdf2(sha256, <<"password">>, <<"salt">>, 50000, 32)
    end),
    T_pb_16c = time_parallel(16, 1, fun() ->
        {ok, _} = tsbeam_nif:crypto_pbkdf2(sha256, <<"password">>, <<"salt">>, 50000, 32)
    end),
    io:format("crypto_pbkdf2 (16 x 50k iters):      1-core=~.2fms         | 16-core=~.2fms (~.1fx scaling)~n",
              [T_pb_1c, T_pb_16c, T_pb_1c / max(T_pb_16c, 0.001)]),

    %% 5. path / qs / url (100k ops)
    T_path = time_loop(100000, fun() -> tsbeam_nif:path_posix_normalize(<<"/a/b/c/../d//e/./f">>) end),
    T_qs = time_loop(100000, fun() -> tsbeam_nif:qs_parse(<<"a=1&b=hello%20world&c=3&d=foo+bar">>, <<"&">>, <<"=">>, 1000) end),
    T_url = time_loop(100000, fun() -> tsbeam_nif:url_parse_fast(<<"https://api.example.com:8443/v1/items/42?sort=asc#top">>) end),
    io:format("path_posix_normalize (100k):         ~.2fms (~.1f ns/op)~n", [T_path, T_path * 10.0]),
    io:format("qs_parse (100k):                     ~.2fms (~.1f ns/op)~n", [T_qs, T_qs * 10.0]),
    io:format("url_parse_fast (100k):               ~.2fms (~.1f ns/op)~n", [T_url, T_url * 10.0]),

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
