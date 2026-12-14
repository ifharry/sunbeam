%%%-------------------------------------------------------------------
%%% @doc Native C NIF wrapper for `sunbeam` high-performance Node.js stdlib.
%%%
%%% Automatically loads `sunbeam_nif.so` on module load. If the shared
%%% library cannot be found or fails to load, `is_loaded/0` returns
%%% `false` so callers in `runtime/erl/node/*` can fall back cleanly to
%%% pure Erlang implementations without crashing.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_nif).

-on_load(init/0).

-export([
    is_loaded/0,

    %% 1. Direct POSIX fs NIFs
    fs_read_file/1,
    fs_write_file/2,
    fs_append_file/2,
    fs_stat/1,
    fs_lstat/1,
    fs_stat_full/1,
    fs_lstat_full/1,
    fs_exists/1,
    fs_readdir/1,

    %% 2. SIMD / Native Buffer NIFs
    buf_hex_encode/1,
    buf_hex_decode/1,
    buf_b64_encode/2,
    buf_b64_decode/2,
    buf_index_of/3,
    buf_last_index_of/3,
    buf_swap16/1,
    buf_swap32/1,
    buf_swap64/1,
    buf_fill/2,
    buf_compare/2,
    buf_concat/1,

    %% 3. Native path, querystring & url NIFs
    path_posix_normalize/1,
    path_posix_join/1,
    path_posix_dirname/1,
    path_posix_basename/2,
    path_posix_extname/1,
    qs_escape/1,
    qs_unescape/1,
    qs_unescape/2,
    qs_parse/4,
    qs_stringify_pairs/3,
    url_parse_fast/1,

    %% 4. Native Multi-Core crypto & zlib NIFs
    crypto_pbkdf2/5,
    crypto_sha256/1,
    crypto_sha256_hex/1,
    crypto_hash/2,
    crypto_hash_hex/2,
    crypto_hmac/3,
    crypto_hmac_hex/3,
    crypto_aes_gcm_enc/5,
    crypto_aes_gcm_dec/6,
    crypto_sha256_mutbuf/3,
    crypto_sha256_mutbuf_hex/3,
    crypto_hash_mutbuf/4,
    crypto_hash_mutbuf_hex/4,
    crypto_hmac_mutbuf/5,
    crypto_hmac_mutbuf_hex/5,
    crypto_aes_gcm_enc_mutbuf/7,
    crypto_aes_gcm_dec_mutbuf/8,
    zlib_gzip/2,
    zlib_gunzip/1,
    zlib_deflate/2,
    zlib_inflate/1,
    zlib_deflate_raw/2,
    zlib_inflate_raw/1,
    zlib_unzip/1,

    %% 5. Native util / text / SIMD string helpers
    strip_vt/1,
    utf8_valid_replace/1,
    is_ascii/1,
    utf16_len/1,
    ascii_lowercase/1,
    utf16_char_code_at/2,
    utf16_slice/3,

    %% 6. Native SQLite3 (dlopen libsqlite3.so.0)
    sqlite_available/0,
    sqlite_open/1,
    sqlite_open/2,
    sqlite_close/1,
    sqlite_exec/2,
    sqlite_prepare/2,
    sqlite_finalize/1,
    sqlite_run/2,
    sqlite_run_vals/2,
    sqlite_exec_batch/2,
    sqlite_exec_batch_tx/2,
    sqlite_stmt_columns/1,
    sqlite_get/2,
    sqlite_all/2,
    sqlite_get_map/2,
    sqlite_all_maps/2,
    sqlite_get_vals/2,
    sqlite_all_vals/2,
    sqlite_expanded_sql/1,

    %% 7. Mutable Native Byte Buffer Resource (O(1) zero-copy Buffer backing)
    mutbuf_alloc/1,
    mutbuf_alloc_unsafe/1,
    mutbuf_from_bin/1,
    mutbuf_len/1,
    mutbuf_to_bin/1,
    mutbuf_to_bin/3,
    mutbuf_get_u8/2,
    mutbuf_set_u8/3,
    mutbuf_read_u16_be/2,
    mutbuf_read_u16_le/2,
    mutbuf_write_u16_be/3,
    mutbuf_write_u16_le/3,
    mutbuf_read_u32_be/2,
    mutbuf_read_u32_le/2,
    mutbuf_read_i32_be/2,
    mutbuf_read_i32_le/2,
    mutbuf_write_u32_be/3,
    mutbuf_write_u32_le/3,
    mutbuf_write_i32_be/3,
    mutbuf_write_i32_le/3,
    mutbuf_read_f64_be/2,
    mutbuf_read_f64_le/2,
    mutbuf_write_f64_be/3,
    mutbuf_write_f64_le/3,
    mutbuf_fill/4,
    mutbuf_swap16/3,
    mutbuf_swap32/3,
    mutbuf_swap64/3,
    mutbuf_write_bytes/3,
    mutbuf_copy/5,
    mutbuf_equals/6,
    mutbuf_compare/6,
    mutbuf_index_of/5,
    mutbuf_hex_encode/3,
    mutbuf_b64_encode/4,

    %% 8. Zero-Copy HTTP/1.1 Head Parsers & Wire Builder
    http_parse_request/1,
    http_parse_request_ex/1,
    http_parse_response/1,
    http_build_response/4,
    http_build_headers/3,
    http_build_headers/4,
    http_build_response_iolist/4,

    %% 9. Native OpenSSL 3.5.5 TLS 1.3 Memory-BIO NIFs
    tls_ctx_new/2,
    tls_client_ctx_new/0,
    tls_new/1,
    tls_new_client/1,
    tls_feed_and_read/2,
    tls_write/2,
    tls_shutdown/1,
    tls_version/1,
    tls_recv_and_parse_http/2,
    http_build_and_tls_write/5,

    %% 9b. Direct Non-Blocking Socket Send NIFs (bypass inet_drv port lock)
    http_build_and_send/5,
    http_build_tls_and_send/6,
    fast_fd_writev/2,

    %% 10. AVX2 WebSocket RFC 6455 Unmasking & Framing NIFs
    ws_unmask/2,
    ws_unmask_mutbuf/4,
    ws_frame_encode/2,
    ws_frame_encode/3,
    ws_parse_frames/1
]).

%%====================================================================
%% NIF Loading
%%====================================================================

init() ->
    Candidates = nif_candidates(),
    _ = try_load_candidates(Candidates),
    %% Always return `ok` so the module stays usable with `is_loaded/0 -> false`
    %% if the shared library has not been built yet.
    ok.

nif_candidates() ->
    EnvList = case os:getenv("SUNBEAM_NIF_PATH") of
        false -> [];
        "" -> [];
        EnvPath -> [strip_so_ext(EnvPath)]
    end,
    BeamDirList = case code:which(?MODULE) of
        Path when is_list(Path) ->
            Dir = filename:dirname(Path),
            [
                filename:join(Dir, "sunbeam_nif"),
                filename:join([Dir, "..", "nif", "sunbeam_nif"]),
                filename:join([Dir, "..", "..", "runtime", "nif", "sunbeam_nif"])
            ];
        _ ->
            []
    end,
    PrivList = case code:priv_dir(sunbeam) of
        {error, _} -> [];
        PrivDir when is_list(PrivDir) -> [filename:join(PrivDir, "sunbeam_nif")]
    end,
    EnvList ++ BeamDirList ++ PrivList ++ ["runtime/nif/sunbeam_nif"].

strip_so_ext(Path) ->
    case lists:suffix(".so", Path) of
        true -> lists:sublist(Path, length(Path) - 3);
        false -> Path
    end.

try_load_candidates([]) ->
    {error, not_found};
try_load_candidates([Base | Rest]) ->
    case erlang:load_nif(Base, 0) of
        ok -> ok;
        {error, {reload, _}} -> ok;
        {error, _} -> try_load_candidates(Rest)
    end.

%%====================================================================
%% Erlang Stubs (replaced atomically by C NIFs when loaded)
%%====================================================================

is_loaded() -> false.

fs_read_file(_PathBin) -> erlang:nif_error(nif_not_loaded).
fs_write_file(_PathBin, _DataBin) -> erlang:nif_error(nif_not_loaded).
fs_append_file(_PathBin, _DataBin) -> erlang:nif_error(nif_not_loaded).
fs_stat(_PathBin) -> erlang:nif_error(nif_not_loaded).
fs_lstat(_PathBin) -> erlang:nif_error(nif_not_loaded).
fs_stat_full(_PathBin) -> erlang:nif_error(nif_not_loaded).
fs_lstat_full(_PathBin) -> erlang:nif_error(nif_not_loaded).
fs_exists(_PathBin) -> erlang:nif_error(nif_not_loaded).
fs_readdir(_PathBin) -> erlang:nif_error(nif_not_loaded).

buf_hex_encode(_Bin) -> erlang:nif_error(nif_not_loaded).
buf_hex_decode(_Bin) -> erlang:nif_error(nif_not_loaded).
buf_b64_encode(_Bin, _UrlSafeBool) -> erlang:nif_error(nif_not_loaded).
buf_b64_decode(_Bin, _UrlSafeBool) -> erlang:nif_error(nif_not_loaded).
buf_index_of(_Haystack, _Needle, _StartOffset) -> erlang:nif_error(nif_not_loaded).
buf_last_index_of(_Haystack, _Needle, _StartOffset) -> erlang:nif_error(nif_not_loaded).
buf_swap16(_Bin) -> erlang:nif_error(nif_not_loaded).
buf_swap32(_Bin) -> erlang:nif_error(nif_not_loaded).
buf_swap64(_Bin) -> erlang:nif_error(nif_not_loaded).
buf_fill(_Len, _PatternBin) -> erlang:nif_error(nif_not_loaded).
buf_compare(_A, _B) -> erlang:nif_error(nif_not_loaded).
buf_concat(_ListOfBins) -> erlang:nif_error(nif_not_loaded).

path_posix_normalize(_Bin) -> erlang:nif_error(nif_not_loaded).
path_posix_join(_ListOfBins) -> erlang:nif_error(nif_not_loaded).
path_posix_dirname(_Bin) -> erlang:nif_error(nif_not_loaded).
path_posix_basename(_Bin, _ExtBin) -> erlang:nif_error(nif_not_loaded).
path_posix_extname(_Bin) -> erlang:nif_error(nif_not_loaded).
qs_escape(_Bin) -> erlang:nif_error(nif_not_loaded).
qs_unescape(_Bin) -> erlang:nif_error(nif_not_loaded).
qs_unescape(_Bin, _DecodeSpacesBool) -> erlang:nif_error(nif_not_loaded).
qs_parse(_StrBin, _SepBin, _EqBin, _MaxKeysInt) -> erlang:nif_error(nif_not_loaded).
qs_stringify_pairs(_PairsList, _SepBin, _EqBin) -> erlang:nif_error(nif_not_loaded).
url_parse_fast(_UrlBin) -> erlang:nif_error(nif_not_loaded).

crypto_pbkdf2(_AlgAtom, _PassBin, _SaltBin, _Iters, _KeyLen) -> erlang:nif_error(nif_not_loaded).
crypto_sha256(_Bin) -> erlang:nif_error(nif_not_loaded).
crypto_sha256_hex(_Bin) -> erlang:nif_error(nif_not_loaded).
crypto_hash(_AlgAtom, _Bin) -> erlang:nif_error(nif_not_loaded).
crypto_hash_hex(_AlgAtom, _Bin) -> erlang:nif_error(nif_not_loaded).
crypto_hmac(_AlgAtom, _KeyBin, _DataBin) -> erlang:nif_error(nif_not_loaded).
crypto_hmac_hex(_AlgAtom, _KeyBin, _DataBin) -> erlang:nif_error(nif_not_loaded).
crypto_aes_gcm_enc(_KeyBin, _IvBin, _PlainBin, _AadBin, _TagLen) -> erlang:nif_error(nif_not_loaded).
crypto_aes_gcm_dec(_KeyBin, _IvBin, _CipherBin, _AadBin, _TagBin, _TagLen) -> erlang:nif_error(nif_not_loaded).
crypto_sha256_mutbuf(_Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
crypto_sha256_mutbuf_hex(_Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
crypto_hash_mutbuf(_AlgAtom, _Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
crypto_hash_mutbuf_hex(_AlgAtom, _Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
crypto_hmac_mutbuf(_AlgAtom, _KeyBin, _Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
crypto_hmac_mutbuf_hex(_AlgAtom, _KeyBin, _Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
crypto_aes_gcm_enc_mutbuf(_KeyBin, _IvBin, _PlainRes, _Off, _Len, _AadBin, _TagLen) -> erlang:nif_error(nif_not_loaded).
crypto_aes_gcm_dec_mutbuf(_KeyBin, _IvBin, _CipherRes, _Off, _Len, _AadBin, _TagBin, _TagLen) -> erlang:nif_error(nif_not_loaded).
zlib_gzip(_Bin, _Level) -> erlang:nif_error(nif_not_loaded).
zlib_gunzip(_Bin) -> erlang:nif_error(nif_not_loaded).
zlib_deflate(_Bin, _Level) -> erlang:nif_error(nif_not_loaded).
zlib_inflate(_Bin) -> erlang:nif_error(nif_not_loaded).
zlib_deflate_raw(_Bin, _Level) -> erlang:nif_error(nif_not_loaded).
zlib_inflate_raw(_Bin) -> erlang:nif_error(nif_not_loaded).
zlib_unzip(_Bin) -> erlang:nif_error(nif_not_loaded).

strip_vt(_Bin) -> erlang:nif_error(nif_not_loaded).
utf8_valid_replace(_Bin) -> erlang:nif_error(nif_not_loaded).
is_ascii(_Bin) -> erlang:nif_error(nif_not_loaded).
utf16_len(_Bin) -> erlang:nif_error(nif_not_loaded).
ascii_lowercase(_Bin) -> erlang:nif_error(nif_not_loaded).
utf16_char_code_at(_Bin, _Index) -> erlang:nif_error(nif_not_loaded).
utf16_slice(_Bin, _Start, _End) -> erlang:nif_error(nif_not_loaded).

sqlite_available() -> false.
sqlite_open(_LocationBin) -> erlang:nif_error(nif_not_loaded).
sqlite_open(_LocationBin, _ReadOnlyBool) -> erlang:nif_error(nif_not_loaded).
sqlite_close(_DbRef) -> erlang:nif_error(nif_not_loaded).
sqlite_exec(_DbRef, _SqlBin) -> erlang:nif_error(nif_not_loaded).
sqlite_prepare(_DbRef, _SqlBin) -> erlang:nif_error(nif_not_loaded).
sqlite_finalize(_StmtRef) -> erlang:nif_error(nif_not_loaded).
sqlite_run(_StmtRef, _Params) -> erlang:nif_error(nif_not_loaded).
sqlite_run_vals(_StmtRef, _Params) -> erlang:nif_error(nif_not_loaded).
sqlite_exec_batch(_StmtRef, _ParamsList) -> erlang:nif_error(nif_not_loaded).
sqlite_exec_batch_tx(_StmtRef, _ParamsList) -> erlang:nif_error(nif_not_loaded).
sqlite_stmt_columns(_StmtRef) -> erlang:nif_error(nif_not_loaded).
sqlite_get(_StmtRef, _Params) -> erlang:nif_error(nif_not_loaded).
sqlite_all(_StmtRef, _Params) -> erlang:nif_error(nif_not_loaded).
sqlite_get_map(_StmtRef, _Params) -> erlang:nif_error(nif_not_loaded).
sqlite_all_maps(_StmtRef, _Params) -> erlang:nif_error(nif_not_loaded).
sqlite_get_vals(_StmtRef, _Params) -> erlang:nif_error(nif_not_loaded).
sqlite_all_vals(_StmtRef, _Params) -> erlang:nif_error(nif_not_loaded).
sqlite_expanded_sql(_StmtRef) -> erlang:nif_error(nif_not_loaded).

mutbuf_alloc(_Len) -> erlang:nif_error(nif_not_loaded).
mutbuf_alloc_unsafe(_Len) -> erlang:nif_error(nif_not_loaded).
mutbuf_from_bin(_Bin) -> erlang:nif_error(nif_not_loaded).
mutbuf_len(_Res) -> erlang:nif_error(nif_not_loaded).
mutbuf_to_bin(_Res) -> erlang:nif_error(nif_not_loaded).
mutbuf_to_bin(_Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
mutbuf_get_u8(_Res, _Off) -> erlang:nif_error(nif_not_loaded).
mutbuf_set_u8(_Res, _Off, _Val) -> erlang:nif_error(nif_not_loaded).
mutbuf_read_u16_be(_Res, _Off) -> erlang:nif_error(nif_not_loaded).
mutbuf_read_u16_le(_Res, _Off) -> erlang:nif_error(nif_not_loaded).
mutbuf_write_u16_be(_Res, _Off, _Val) -> erlang:nif_error(nif_not_loaded).
mutbuf_write_u16_le(_Res, _Off, _Val) -> erlang:nif_error(nif_not_loaded).
mutbuf_read_u32_be(_Res, _Off) -> erlang:nif_error(nif_not_loaded).
mutbuf_read_u32_le(_Res, _Off) -> erlang:nif_error(nif_not_loaded).
mutbuf_read_i32_be(_Res, _Off) -> erlang:nif_error(nif_not_loaded).
mutbuf_read_i32_le(_Res, _Off) -> erlang:nif_error(nif_not_loaded).
mutbuf_write_u32_be(_Res, _Off, _Val) -> erlang:nif_error(nif_not_loaded).
mutbuf_write_u32_le(_Res, _Off, _Val) -> erlang:nif_error(nif_not_loaded).
mutbuf_write_i32_be(_Res, _Off, _Val) -> erlang:nif_error(nif_not_loaded).
mutbuf_write_i32_le(_Res, _Off, _Val) -> erlang:nif_error(nif_not_loaded).
mutbuf_read_f64_be(_Res, _Off) -> erlang:nif_error(nif_not_loaded).
mutbuf_read_f64_le(_Res, _Off) -> erlang:nif_error(nif_not_loaded).
mutbuf_write_f64_be(_Res, _Off, _Val) -> erlang:nif_error(nif_not_loaded).
mutbuf_write_f64_le(_Res, _Off, _Val) -> erlang:nif_error(nif_not_loaded).
mutbuf_fill(_Res, _Start, _End, _PatternBin) -> erlang:nif_error(nif_not_loaded).
mutbuf_swap16(_Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
mutbuf_swap32(_Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
mutbuf_swap64(_Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
mutbuf_write_bytes(_Res, _Off, _Bin) -> erlang:nif_error(nif_not_loaded).
mutbuf_copy(_SrcRes, _DstRes, _DstOff, _SrcStart, _SrcEnd) -> erlang:nif_error(nif_not_loaded).
mutbuf_equals(_ResA, _OffA, _LenA, _ResB, _OffB, _LenB) -> erlang:nif_error(nif_not_loaded).
mutbuf_compare(_ResA, _OffA, _LenA, _ResB, _OffB, _LenB) -> erlang:nif_error(nif_not_loaded).
mutbuf_index_of(_Res, _Off, _Len, _NeedleBin, _StartOff) -> erlang:nif_error(nif_not_loaded).
mutbuf_hex_encode(_Res, _Off, _Len) -> erlang:nif_error(nif_not_loaded).
mutbuf_b64_encode(_Res, _Off, _Len, _UrlSafeBool) -> erlang:nif_error(nif_not_loaded).

http_parse_request(_RawBin) -> erlang:nif_error(nif_not_loaded).
http_parse_request_ex(_RawBin) -> erlang:nif_error(nif_not_loaded).
http_parse_response(_RawBin) -> erlang:nif_error(nif_not_loaded).
http_build_response(_StatusCode, _StatusMsg, _HeadersList, _BodyBin) -> erlang:nif_error(nif_not_loaded).
http_build_headers(_StatusCode, _StatusMsg, _HeadersList) -> erlang:nif_error(nif_not_loaded).
http_build_headers(_StatusCode, _StatusMsg, _HeadersList, _BodyLen) -> erlang:nif_error(nif_not_loaded).
http_build_response_iolist(_StatusCode, _StatusMsg, _HeadersList, _BodyBin) -> erlang:nif_error(nif_not_loaded).

tls_ctx_new(_CertPemBin, _KeyPemBin) -> erlang:nif_error(nif_not_loaded).
tls_client_ctx_new() -> erlang:nif_error(nif_not_loaded).
tls_new(_CtxRes) -> erlang:nif_error(nif_not_loaded).
tls_new_client(_CtxRes) -> erlang:nif_error(nif_not_loaded).
tls_feed_and_read(_SslRes, _CiphertextInBin) -> erlang:nif_error(nif_not_loaded).
tls_write(_SslRes, _PlaintextIolist) -> erlang:nif_error(nif_not_loaded).
tls_shutdown(_SslRes) -> erlang:nif_error(nif_not_loaded).
tls_version(_SslRes) -> erlang:nif_error(nif_not_loaded).
tls_recv_and_parse_http(_SslRes, _CipherBin) -> erlang:nif_error(nif_not_loaded).
http_build_and_tls_write(_SslRes, _StatusCode, _StatusMsg, _HeadersList, _BodyBin) -> erlang:nif_error(nif_not_loaded).

http_build_and_send(_Fd, _StatusCode, _StatusMsg, _HeadersList, _BodyBin) -> erlang:nif_error(nif_not_loaded).
http_build_tls_and_send(_Fd, _SslRes, _StatusCode, _StatusMsg, _HeadersList, _BodyBin) -> erlang:nif_error(nif_not_loaded).
fast_fd_writev(_Fd, _IoList) -> erlang:nif_error(nif_not_loaded).

ws_unmask(_PayloadBin, _MaskKey4Bin) -> erlang:nif_error(nif_not_loaded).
ws_unmask_mutbuf(_Res, _Off, _Len, _MaskKey4Bin) -> erlang:nif_error(nif_not_loaded).
ws_frame_encode(_Opcode, _PayloadBin) -> erlang:nif_error(nif_not_loaded).
ws_frame_encode(_Opcode, _PayloadBin, _FinBool) -> erlang:nif_error(nif_not_loaded).
ws_parse_frames(_RawBin) -> erlang:nif_error(nif_not_loaded).
