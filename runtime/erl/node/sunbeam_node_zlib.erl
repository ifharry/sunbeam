%%%-------------------------------------------------------------------
%%% @doc Node.js `zlib` module backed by Erlang/OTP `zlib` and `zstd`
%%% plus pure-Erlang RFC 7932 Brotli framing.
%%% Supports sync, async callback, Transform stream constructors,
%%% `_processChunk`, gzip/gunzip, deflate/inflate, deflateRaw/inflateRaw,
%%% unzip, brotliCompress/brotliDecompress, and zstdCompress/zstdDecompress.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_zlib).

-export([
    exports/0
]).

-define(H, sunbeam_node_helpers).
-define(EV, sunbeam_node_events).
-define(CUSTOM_PROMISIFY_SYM, {ts_sym, {global, <<"nodejs.util.promisify.custom">>}, <<"nodejs.util.promisify.custom">>}).

%% Standard zlib numeric constants
-define(Z_NO_FLUSH, 0).
-define(Z_PARTIAL_FLUSH, 1).
-define(Z_SYNC_FLUSH, 2).
-define(Z_FULL_FLUSH, 3).
-define(Z_FINISH, 4).
-define(Z_BLOCK, 5).
-define(Z_TREES, 6).

-define(Z_OK, 0).
-define(Z_STREAM_END, 1).
-define(Z_NEED_DICT, 2).
-define(Z_ERRNO, -1).
-define(Z_STREAM_ERROR, -2).
-define(Z_DATA_ERROR, -3).
-define(Z_MEM_ERROR, -4).
-define(Z_BUF_ERROR, -5).
-define(Z_VERSION_ERROR, -6).

-define(Z_NO_COMPRESSION, 0).
-define(Z_BEST_SPEED, 1).
-define(Z_BEST_COMPRESSION, 9).
-define(Z_DEFAULT_COMPRESSION, -1).

-define(Z_FILTERED, 1).
-define(Z_HUFFMAN_ONLY, 2).
-define(Z_RLE, 3).
-define(Z_FIXED, 4).
-define(Z_DEFAULT_STRATEGY, 0).

-define(Z_DEFAULT_WINDOWBITS, 15).
-define(Z_DEFAULT_MEMLEVEL, 8).
-define(Z_DEFAULT_CHUNK, 16384).

-define(BROTLI_OPERATION_PROCESS, 0).
-define(BROTLI_OPERATION_FLUSH, 1).
-define(BROTLI_OPERATION_FINISH, 2).
-define(BROTLI_OPERATION_EMIT_METADATA, 3).

-define(ZSTD_e_continue, 0).
-define(ZSTD_e_flush, 1).
-define(ZSTD_e_end, 2).

%%====================================================================
%% Module Exports
%%====================================================================

exports() ->
    Consts = constants_obj(),
    GzipCtor = zlib_ctor(gzip, <<"Gzip">>),
    GunzipCtor = zlib_ctor(gunzip, <<"Gunzip">>),
    DeflateCtor = zlib_ctor(deflate, <<"Deflate">>),
    InflateCtor = zlib_ctor(inflate, <<"Inflate">>),
    DeflateRawCtor = zlib_ctor(deflate_raw, <<"DeflateRaw">>),
    InflateRawCtor = zlib_ctor(inflate_raw, <<"InflateRaw">>),
    UnzipCtor = zlib_ctor(unzip, <<"Unzip">>),
    BrotliCompressCtor = zlib_ctor(brotli_compress, <<"BrotliCompress">>),
    BrotliDecompressCtor = zlib_ctor(brotli_decompress, <<"BrotliDecompress">>),
    ZstdCompressCtor = zlib_ctor(zstd_compress, <<"ZstdCompress">>),
    ZstdDecompressCtor = zlib_ctor(zstd_decompress, <<"ZstdDecompress">>),
    ?H:make_module([
        %% Sync methods
        {<<"gzipSync">>, ?H:fn(fun(_, A) -> sync_op(gzip, A) end, <<"gzipSync">>, 2)},
        {<<"gunzipSync">>, ?H:fn(fun(_, A) -> sync_op(gunzip, A) end, <<"gunzipSync">>, 2)},
        {<<"deflateSync">>, ?H:fn(fun(_, A) -> sync_op(deflate, A) end, <<"deflateSync">>, 2)},
        {<<"inflateSync">>, ?H:fn(fun(_, A) -> sync_op(inflate, A) end, <<"inflateSync">>, 2)},
        {<<"deflateRawSync">>, ?H:fn(fun(_, A) -> sync_op(deflate_raw, A) end, <<"deflateRawSync">>, 2)},
        {<<"inflateRawSync">>, ?H:fn(fun(_, A) -> sync_op(inflate_raw, A) end, <<"inflateRawSync">>, 2)},
        {<<"unzipSync">>, ?H:fn(fun(_, A) -> sync_op(unzip, A) end, <<"unzipSync">>, 2)},
        {<<"brotliCompressSync">>, ?H:fn(fun(_, A) -> sync_op(brotli_compress, A) end, <<"brotliCompressSync">>, 2)},
        {<<"brotliDecompressSync">>, ?H:fn(fun(_, A) -> sync_op(brotli_decompress, A) end, <<"brotliDecompressSync">>, 2)},
        {<<"zstdCompressSync">>, ?H:fn(fun(_, A) -> sync_op(zstd_compress, A) end, <<"zstdCompressSync">>, 2)},
        {<<"zstdDecompressSync">>, ?H:fn(fun(_, A) -> sync_op(zstd_decompress, A) end, <<"zstdDecompressSync">>, 2)},

        %% Async callback methods (with direct 16-core [util.promisify.custom]!)
        {<<"gzip">>, make_async_zlib_fn(gzip, <<"gzip">>)},
        {<<"gunzip">>, make_async_zlib_fn(gunzip, <<"gunzip">>)},
        {<<"deflate">>, make_async_zlib_fn(deflate, <<"deflate">>)},
        {<<"inflate">>, make_async_zlib_fn(inflate, <<"inflate">>)},
        {<<"deflateRaw">>, make_async_zlib_fn(deflate_raw, <<"deflateRaw">>)},
        {<<"inflateRaw">>, make_async_zlib_fn(inflate_raw, <<"inflateRaw">>)},
        {<<"unzip">>, make_async_zlib_fn(unzip, <<"unzip">>)},
        {<<"brotliCompress">>, make_async_zlib_fn(brotli_compress, <<"brotliCompress">>)},
        {<<"brotliDecompress">>, make_async_zlib_fn(brotli_decompress, <<"brotliDecompress">>)},
        {<<"zstdCompress">>, make_async_zlib_fn(zstd_compress, <<"zstdCompress">>)},
        {<<"zstdDecompress">>, make_async_zlib_fn(zstd_decompress, <<"zstdDecompress">>)},

        %% Constructors
        {<<"Gzip">>, GzipCtor},
        {<<"Gunzip">>, GunzipCtor},
        {<<"Deflate">>, DeflateCtor},
        {<<"Inflate">>, InflateCtor},
        {<<"DeflateRaw">>, DeflateRawCtor},
        {<<"InflateRaw">>, InflateRawCtor},
        {<<"Unzip">>, UnzipCtor},
        {<<"BrotliCompress">>, BrotliCompressCtor},
        {<<"BrotliDecompress">>, BrotliDecompressCtor},
        {<<"ZstdCompress">>, ZstdCompressCtor},
        {<<"ZstdDecompress">>, ZstdDecompressCtor},

        %% Stream factories
        {<<"createGzip">>, ?H:fn(fun(_, A) -> ?H:construct(GzipCtor, A) end, <<"createGzip">>, 1)},
        {<<"createGunzip">>, ?H:fn(fun(_, A) -> ?H:construct(GunzipCtor, A) end, <<"createGunzip">>, 1)},
        {<<"createDeflate">>, ?H:fn(fun(_, A) -> ?H:construct(DeflateCtor, A) end, <<"createDeflate">>, 1)},
        {<<"createInflate">>, ?H:fn(fun(_, A) -> ?H:construct(InflateCtor, A) end, <<"createInflate">>, 1)},
        {<<"createDeflateRaw">>, ?H:fn(fun(_, A) -> ?H:construct(DeflateRawCtor, A) end, <<"createDeflateRaw">>, 1)},
        {<<"createInflateRaw">>, ?H:fn(fun(_, A) -> ?H:construct(InflateRawCtor, A) end, <<"createInflateRaw">>, 1)},
        {<<"createUnzip">>, ?H:fn(fun(_, A) -> ?H:construct(UnzipCtor, A) end, <<"createUnzip">>, 1)},
        {<<"createBrotliCompress">>, ?H:fn(fun(_, A) -> ?H:construct(BrotliCompressCtor, A) end, <<"createBrotliCompress">>, 1)},
        {<<"createBrotliDecompress">>, ?H:fn(fun(_, A) -> ?H:construct(BrotliDecompressCtor, A) end, <<"createBrotliDecompress">>, 1)},
        {<<"createZstdCompress">>, ?H:fn(fun(_, A) -> ?H:construct(ZstdCompressCtor, A) end, <<"createZstdCompress">>, 1)},
        {<<"createZstdDecompress">>, ?H:fn(fun(_, A) -> ?H:construct(ZstdDecompressCtor, A) end, <<"createZstdDecompress">>, 1)},

        %% Constants
        {<<"constants">>, Consts},
        {<<"Z_NO_FLUSH">>, ?Z_NO_FLUSH},
        {<<"Z_PARTIAL_FLUSH">>, ?Z_PARTIAL_FLUSH},
        {<<"Z_SYNC_FLUSH">>, ?Z_SYNC_FLUSH},
        {<<"Z_FULL_FLUSH">>, ?Z_FULL_FLUSH},
        {<<"Z_FINISH">>, ?Z_FINISH},
        {<<"Z_BLOCK">>, ?Z_BLOCK},
        {<<"Z_OK">>, ?Z_OK},
        {<<"Z_STREAM_END">>, ?Z_STREAM_END},
        {<<"Z_NEED_DICT">>, ?Z_NEED_DICT},
        {<<"Z_ERRNO">>, ?Z_ERRNO},
        {<<"Z_STREAM_ERROR">>, ?Z_STREAM_ERROR},
        {<<"Z_DATA_ERROR">>, ?Z_DATA_ERROR},
        {<<"Z_MEM_ERROR">>, ?Z_MEM_ERROR},
        {<<"Z_BUF_ERROR">>, ?Z_BUF_ERROR},
        {<<"Z_VERSION_ERROR">>, ?Z_VERSION_ERROR},
        {<<"Z_NO_COMPRESSION">>, ?Z_NO_COMPRESSION},
        {<<"Z_BEST_SPEED">>, ?Z_BEST_SPEED},
        {<<"Z_BEST_COMPRESSION">>, ?Z_BEST_COMPRESSION},
        {<<"Z_DEFAULT_COMPRESSION">>, ?Z_DEFAULT_COMPRESSION},
        {<<"Z_FILTERED">>, ?Z_FILTERED},
        {<<"Z_HUFFMAN_ONLY">>, ?Z_HUFFMAN_ONLY},
        {<<"Z_RLE">>, ?Z_RLE},
        {<<"Z_FIXED">>, ?Z_FIXED},
        {<<"Z_DEFAULT_STRATEGY">>, ?Z_DEFAULT_STRATEGY}
    ]).

constants_obj() ->
    ?H:new_obj([
        {<<"Z_NO_FLUSH">>, ?Z_NO_FLUSH},
        {<<"Z_PARTIAL_FLUSH">>, ?Z_PARTIAL_FLUSH},
        {<<"Z_SYNC_FLUSH">>, ?Z_SYNC_FLUSH},
        {<<"Z_FULL_FLUSH">>, ?Z_FULL_FLUSH},
        {<<"Z_FINISH">>, ?Z_FINISH},
        {<<"Z_BLOCK">>, ?Z_BLOCK},
        {<<"Z_TREES">>, ?Z_TREES},
        {<<"Z_OK">>, ?Z_OK},
        {<<"Z_STREAM_END">>, ?Z_STREAM_END},
        {<<"Z_NEED_DICT">>, ?Z_NEED_DICT},
        {<<"Z_ERRNO">>, ?Z_ERRNO},
        {<<"Z_STREAM_ERROR">>, ?Z_STREAM_ERROR},
        {<<"Z_DATA_ERROR">>, ?Z_DATA_ERROR},
        {<<"Z_MEM_ERROR">>, ?Z_MEM_ERROR},
        {<<"Z_BUF_ERROR">>, ?Z_BUF_ERROR},
        {<<"Z_VERSION_ERROR">>, ?Z_VERSION_ERROR},
        {<<"Z_NO_COMPRESSION">>, ?Z_NO_COMPRESSION},
        {<<"Z_BEST_SPEED">>, ?Z_BEST_SPEED},
        {<<"Z_BEST_COMPRESSION">>, ?Z_BEST_COMPRESSION},
        {<<"Z_DEFAULT_COMPRESSION">>, ?Z_DEFAULT_COMPRESSION},
        {<<"Z_DEFAULT_LEVEL">>, ?Z_DEFAULT_COMPRESSION},
        {<<"Z_FILTERED">>, ?Z_FILTERED},
        {<<"Z_HUFFMAN_ONLY">>, ?Z_HUFFMAN_ONLY},
        {<<"Z_RLE">>, ?Z_RLE},
        {<<"Z_FIXED">>, ?Z_FIXED},
        {<<"Z_DEFAULT_STRATEGY">>, ?Z_DEFAULT_STRATEGY},
        {<<"Z_DEFAULT_WINDOWBITS">>, ?Z_DEFAULT_WINDOWBITS},
        {<<"Z_DEFAULT_MEMLEVEL">>, ?Z_DEFAULT_MEMLEVEL},
        {<<"Z_DEFAULT_CHUNK">>, ?Z_DEFAULT_CHUNK},
        {<<"BROTLI_OPERATION_PROCESS">>, ?BROTLI_OPERATION_PROCESS},
        {<<"BROTLI_OPERATION_FLUSH">>, ?BROTLI_OPERATION_FLUSH},
        {<<"BROTLI_OPERATION_FINISH">>, ?BROTLI_OPERATION_FINISH},
        {<<"BROTLI_OPERATION_EMIT_METADATA">>, ?BROTLI_OPERATION_EMIT_METADATA},
        {<<"ZSTD_e_continue">>, ?ZSTD_e_continue},
        {<<"ZSTD_e_flush">>, ?ZSTD_e_flush},
        {<<"ZSTD_e_end">>, ?ZSTD_e_end}
    ]).

%%====================================================================
%% Sync & Async One-Shot Compression/Decompression
%%====================================================================

sync_op(Op, Args) ->
    InputBin = ?H:to_bytes(?H:arg(Args, 0, <<>>)),
    Opts = ?H:arg(Args, 1),
    OutBin = run_zlib_op(Op, InputBin, parse_opts(Opts)),
    ?H:from_bytes(OutBin).

make_async_zlib_fn(Op, Name) ->
    Fn = ?H:fn(fun(_, A) -> async_op(Op, A) end, Name, 3),
    ?H:set(Fn, ?CUSTOM_PROMISIFY_SYM, ?H:fn(fun(_, A) -> promise_op(Op, A) end, Name, 2)),
    Fn.

promise_op(Op, Args) ->
    InputBin = ?H:to_bytes(?H:arg(Args, 0, <<>>)),
    ParsedOpts = parse_opts(?H:arg(Args, 1)),
    Prom = sunbeam_builtins:promise_new(),
    sunbeam_rt:escape_req_arena(),
    sunbeam_event_loop:enter_active_proc(),
    spawn(fun() ->
        try
            OutBin = run_zlib_op(Op, InputBin, ParsedOpts),
            Buf = sunbeam_node_buffer:from_binary(OutBin),
            sunbeam_builtins:promise_resolve(Prom, Buf)
        catch
            throw:{ts_throw, JsErr} ->
                sunbeam_builtins:promise_reject(Prom, JsErr);
            _:Reason ->
                sunbeam_builtins:promise_reject(Prom, make_zlib_error(Reason))
        after
            sunbeam_event_loop:leave_active_proc()
        end
    end),
    Prom.

async_op(Op, Args) ->
    InputBin = ?H:to_bytes(?H:arg(Args, 0, <<>>)),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    {Opts, Cb} = case ?H:is_callable(A1) of
        true -> {undefined, A1};
        false -> {A1, A2}
    end,
    ParsedOpts = parse_opts(Opts),
    sunbeam_rt:escape_req_arena(),
    sunbeam_event_loop:enter_active_proc(),
    spawn(fun() ->
        Res = try
            OutBin = run_zlib_op(Op, InputBin, ParsedOpts),
            {ok, sunbeam_node_buffer:from_binary(OutBin)}
        catch
            throw:{ts_throw, JsErr} -> {err, JsErr};
            _:Reason -> {err, make_zlib_error(Reason)}
        end,
        try
            case {Res, ?H:is_callable(Cb)} of
                {{ok, Buf}, true} ->
                    ?H:call(Cb, undefined, [null, Buf]);
                {{err, Err}, true} ->
                    ?H:call(Cb, undefined, [Err]);
                _ ->
                    ok
            end
        catch
            throw:{ts_throw, CbErr} ->
                ?H:post_callback(fun() -> sunbeam_rt:throw_js(CbErr) end);
            Class:ErrReason:Stack ->
                JsE = sunbeam_rt:catch_error(Class, ErrReason, Stack),
                ?H:post_callback(fun() -> sunbeam_rt:throw_js(JsE) end)
        after
            sunbeam_event_loop:leave_active_proc()
        end
    end),
    undefined.

parse_opts(Opts) ->
    case ?H:is_nullish(Opts) of
        true ->
            #{level => default, mem_level => 8, strategy => default, window_bits => undefined};
        false ->
            Level = map_level(?H:to_int(?H:get(Opts, <<"level">>), -1)),
            MemLevel = clamp(?H:to_int(?H:get(Opts, <<"memLevel">>), 8), 1, 9),
            Strategy = map_strategy(?H:to_int(?H:get(Opts, <<"strategy">>), 0)),
            WBits = case ?H:get(Opts, <<"windowBits">>) of
                undefined -> undefined;
                W -> ?H:to_int(W, 15)
            end,
            #{level => Level, mem_level => MemLevel, strategy => Strategy, window_bits => WBits}
    end.

map_level(L) when L < 0 -> default;
map_level(0) -> none;
map_level(L) when L >= 1, L =< 9 -> L;
map_level(_) -> default.

map_strategy(1) -> filtered;
map_strategy(2) -> huffman_only;
map_strategy(3) -> rle;
map_strategy(_) -> default.

clamp(V, Min, _Max) when V < Min -> Min;
clamp(V, _Min, Max) when V > Max -> Max;
clamp(V, _Min, _Max) -> V.

run_zlib_op(gzip, Bin, #{mem_level := 8, strategy := default, window_bits := undefined, level := Lvl} = Opts) ->
    case ?H:nif_loaded() of
        true -> unwrap_nif_zlib(sunbeam_nif:zlib_gzip(Bin, nif_level(Lvl)));
        false -> do_deflate(Bin, 16 + default_wbits(Opts, 15), Opts)
    end;
run_zlib_op(gzip, Bin, Opts) ->
    do_deflate(Bin, 16 + default_wbits(Opts, 15), Opts);
run_zlib_op(deflate, Bin, #{mem_level := 8, strategy := default, window_bits := undefined, level := Lvl} = Opts) ->
    case ?H:nif_loaded() of
        true -> unwrap_nif_zlib(sunbeam_nif:zlib_deflate(Bin, nif_level(Lvl)));
        false -> do_deflate(Bin, default_wbits(Opts, 15), Opts)
    end;
run_zlib_op(deflate, Bin, Opts) ->
    do_deflate(Bin, default_wbits(Opts, 15), Opts);
run_zlib_op(deflate_raw, Bin, #{mem_level := 8, strategy := default, window_bits := undefined, level := Lvl} = Opts) ->
    case ?H:nif_loaded() of
        true -> unwrap_nif_zlib(sunbeam_nif:zlib_deflate_raw(Bin, nif_level(Lvl)));
        false -> do_deflate(Bin, -default_wbits(Opts, 15), Opts)
    end;
run_zlib_op(deflate_raw, Bin, Opts) ->
    do_deflate(Bin, -default_wbits(Opts, 15), Opts);
run_zlib_op(gunzip, <<>>, _Opts) ->
    <<>>;
run_zlib_op(gunzip, Bin, #{window_bits := undefined} = Opts) ->
    case ?H:nif_loaded() of
        true -> unwrap_nif_zlib(sunbeam_nif:zlib_gunzip(Bin));
        false -> do_inflate(Bin, 16 + default_wbits(Opts, 15))
    end;
run_zlib_op(gunzip, Bin, Opts) ->
    do_inflate(Bin, 16 + default_wbits(Opts, 15));
run_zlib_op(inflate, <<>>, _Opts) ->
    <<>>;
run_zlib_op(inflate, Bin, #{window_bits := undefined} = Opts) ->
    case ?H:nif_loaded() of
        true -> unwrap_nif_zlib(sunbeam_nif:zlib_inflate(Bin));
        false -> do_inflate(Bin, default_wbits(Opts, 15))
    end;
run_zlib_op(inflate, Bin, Opts) ->
    do_inflate(Bin, default_wbits(Opts, 15));
run_zlib_op(inflate_raw, <<>>, _Opts) ->
    <<>>;
run_zlib_op(inflate_raw, Bin, #{window_bits := undefined} = Opts) ->
    case ?H:nif_loaded() of
        true -> unwrap_nif_zlib(sunbeam_nif:zlib_inflate_raw(Bin));
        false -> do_inflate(Bin, -default_wbits(Opts, 15))
    end;
run_zlib_op(inflate_raw, Bin, Opts) ->
    do_inflate(Bin, -default_wbits(Opts, 15));
run_zlib_op(unzip, <<>>, _Opts) ->
    <<>>;
run_zlib_op(unzip, Bin, #{window_bits := undefined} = Opts) ->
    case ?H:nif_loaded() of
        true -> unwrap_nif_zlib(sunbeam_nif:zlib_unzip(Bin));
        false ->
            case Bin of
                <<16#1f, 16#8b, _/binary>> -> do_inflate(Bin, 16 + default_wbits(Opts, 15));
                _ ->
                    try do_inflate(Bin, default_wbits(Opts, 15))
                    catch _:_ -> do_inflate(Bin, 32 + 15)
                    end
            end
    end;
run_zlib_op(unzip, <<16#1f, 16#8b, _/binary>> = Bin, Opts) ->
    do_inflate(Bin, 16 + default_wbits(Opts, 15));
run_zlib_op(unzip, Bin, Opts) ->
    %% Try zlib header first, fallback to auto-detect
    try do_inflate(Bin, default_wbits(Opts, 15))
    catch _:_ -> do_inflate(Bin, 32 + 15)
    end;
run_zlib_op(brotli_compress, Bin, _Opts) ->
    brotli_compress_bin(Bin);
run_zlib_op(brotli_decompress, Bin, _Opts) ->
    brotli_decompress_bin(Bin);
run_zlib_op(zstd_compress, Bin, _Opts) ->
    try iolist_to_binary(zstd:compress(Bin))
    catch _:Reason -> sunbeam_rt:throw_js(make_zlib_error(Reason))
    end;
run_zlib_op(zstd_decompress, Bin, _Opts) ->
    try iolist_to_binary(zstd:decompress(Bin))
    catch _:Reason -> sunbeam_rt:throw_js(make_zlib_error(Reason))
    end.

nif_level(default) -> -1;
nif_level(none) -> 0;
nif_level(L) when is_integer(L) -> L.

unwrap_nif_zlib({ok, Bin}) -> Bin;
unwrap_nif_zlib({error, Reason}) -> sunbeam_rt:throw_js(make_zlib_error(Reason)).

default_wbits(#{window_bits := undefined}, Default) -> Default;
default_wbits(#{window_bits := W}, _Default) when W >= 8, W =< 15 -> W;
default_wbits(_, Default) -> Default.

do_deflate(Bin, WindowBits, #{level := Level, mem_level := MemLevel, strategy := Strategy}) ->
    Z = zlib:open(),
    try
        ok = zlib:deflateInit(Z, Level, deflated, WindowBits, MemLevel, Strategy),
        C1 = zlib:deflate(Z, Bin),
        C2 = zlib:deflate(Z, <<>>, finish),
        ok = zlib:deflateEnd(Z),
        iolist_to_binary([C1, C2])
    catch
        _:Reason ->
            sunbeam_rt:throw_js(make_zlib_error(Reason))
    after
        safe_close_z(Z)
    end.

do_inflate(<<>>, _WindowBits) ->
    <<>>;
do_inflate(Bin, WindowBits) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, WindowBits),
        Out = zlib:inflate(Z, Bin),
        ok = zlib:inflateEnd(Z),
        iolist_to_binary(Out)
    catch
        _:Reason ->
            sunbeam_rt:throw_js(make_zlib_error(Reason))
    after
        safe_close_z(Z)
    end.

%%====================================================================
%% Pure-Erlang RFC 7932 Brotli Framing (Empty & Uncompressed Blocks)
%%====================================================================

brotli_compress_bin(<<>>) ->
    %% Standard RFC 7932 1-byte empty Brotli stream (WBITS=22, ISLAST=1, ISLASTEMPTY=1)
    <<16#3b>>;
brotli_compress_bin(Bin) when is_binary(Bin) ->
    iolist_to_binary(brotli_encode_chunks(Bin, true, [])).

brotli_encode_chunks(<<>>, _First, Acc) ->
    lists:reverse([<<3>> | Acc]);
brotli_encode_chunks(Bin, First, Acc) ->
    ChunkLen = min(byte_size(Bin), 65536),
    <<Chunk:ChunkLen/binary, Rest/binary>> = Bin,
    M = ChunkLen - 1,
    HdrVal = case First of
        true ->
            %% bit 0: WBITS=16 (0), bit 1: ISLAST=0, bits 2..3: MNIBBLES=0,
            %% bits 4..19: M, bit 20: ISUNCOMPRESSED=1, bits 21..23: 0
            (M bsl 4) bor (1 bsl 20);
        false ->
            %% byte-aligned subsequent uncompressed meta-block
            (M bsl 3) bor (1 bsl 19)
    end,
    brotli_encode_chunks(Rest, false, [Chunk, <<HdrVal:24/little>> | Acc]).

brotli_decompress_bin(<<>>) ->
    <<>>;
brotli_decompress_bin(<<16#3b>>) ->
    <<>>;
brotli_decompress_bin(<<16#06>>) ->
    <<>>;
brotli_decompress_bin(<<HdrVal:24/little, Rest/binary>>) when (HdrVal band 16#0f) =:= 0, ((HdrVal bsr 20) band 1) =:= 1 ->
    Len = ((HdrVal bsr 4) band 16#ffff) + 1,
    case Rest of
        <<Chunk:Len/binary, Tail/binary>> ->
            brotli_decode_next(Tail, [Chunk]);
        _ ->
            sunbeam_rt:throw_js(make_zlib_error(invalid_brotli_data))
    end;
brotli_decompress_bin(_) ->
    sunbeam_rt:throw_js(make_zlib_error(invalid_brotli_data)).

brotli_decode_next(<<3>>, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
brotli_decode_next(<<>>, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
brotli_decode_next(<<HdrVal:24/little, Rest/binary>>, Acc) when (HdrVal band 16#07) =:= 0, ((HdrVal bsr 19) band 1) =:= 1 ->
    Len = ((HdrVal bsr 3) band 16#ffff) + 1,
    case Rest of
        <<Chunk:Len/binary, Tail/binary>> ->
            brotli_decode_next(Tail, [Chunk | Acc]);
        _ ->
            sunbeam_rt:throw_js(make_zlib_error(invalid_brotli_data))
    end;
brotli_decode_next(_, _) ->
    sunbeam_rt:throw_js(make_zlib_error(invalid_brotli_data)).

make_zlib_error(Reason) ->
    Msg = iolist_to_binary(io_lib:format("zlib error: ~p", [Reason])),
    Err = ?H:make_error(<<"Error">>, Msg),
    ?H:set(Err, <<"code">>, <<"Z_DATA_ERROR">>),
    ?H:set(Err, <<"errno">>, ?Z_DATA_ERROR),
    Err.

%%====================================================================
%% Transform Stream Constructors & `_processChunk`
%%====================================================================

zlib_ctor(Op, NameBin) ->
    Key = {ctor_zlib, Op},
    case ?H:state_get(Key) of
        undefined ->
            Transform = sunbeam_node_stream:transform_ctor(),
            Ctor = ?H:ctor(NameBin, fun(This, Args) ->
                case sunbeam_js:instanceof(This, zlib_ctor(Op, NameBin)) of
                    false ->
                        ?H:construct(zlib_ctor(Op, NameBin), Args);
                    true ->
                        init_zlib_stream(This, Op, ?H:arg(Args, 0))
                end
            end, Transform),
            attach_zlib_methods(Ctor),
            ?H:state_put(Key, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

init_zlib_stream(This, Op, OptsVal) ->
    Transform = sunbeam_node_stream:transform_ctor(),
    _ = ?H:call(Transform, This, [?H:new_obj([{<<"objectMode">>, false}])]),
    ParsedOpts = parse_opts(OptsVal),
    ?H:obj_state_put(zlib_stream, This, #{
        op => Op,
        opts => ParsedOpts,
        z => undefined,
        buf => [],
        closed => false
    }),
    ?H:set(This, <<"_transform">>, ?H:fn(fun(Self, TArgs) ->
        Chunk = ?H:arg(TArgs, 0),
        Callback = ?H:arg(TArgs, 2),
        ChunkBin = ?H:to_bytes(Chunk),
        St = ?H:obj_state_get(zlib_stream, Self),
        try
            {OutBin, St1} = stream_step(St, ChunkBin),
            ?H:obj_state_put(zlib_stream, Self, St1),
            case byte_size(OutBin) > 0 of
                true -> ?H:call_method(Self, <<"push">>, [?H:from_bytes(OutBin)]);
                false -> ok
            end,
            ?H:call(Callback, undefined, [])
        catch
            throw:{ts_throw, JsErr} ->
                ?H:call(Callback, undefined, [JsErr]);
            _:Reason ->
                ?H:call(Callback, undefined, [make_zlib_error(Reason)])
        end,
        undefined
    end, <<"_transform">>, 3)),
    ?H:set(This, <<"_flush">>, ?H:fn(fun(Self, FArgs) ->
        Callback = ?H:arg(FArgs, 0),
        St = ?H:obj_state_get(zlib_stream, Self),
        try
            {OutBin, St1} = stream_flush(St),
            ?H:obj_state_put(zlib_stream, Self, St1),
            case byte_size(OutBin) > 0 of
                true -> ?H:call_method(Self, <<"push">>, [?H:from_bytes(OutBin)]);
                false -> ok
            end,
            ?H:call(Callback, undefined, [])
        catch
            throw:{ts_throw, JsErr} ->
                ?H:call(Callback, undefined, [JsErr]);
            _:Reason ->
                ?H:call(Callback, undefined, [make_zlib_error(Reason)])
        end,
        undefined
    end, <<"_flush">>, 1)),
    This.

attach_zlib_methods(Ctor) ->
    ?H:method(Ctor, <<"_processChunk">>, fun(This, Args) ->
        ChunkArg = ?H:arg(Args, 0, <<>>),
        FlushFlag = ?H:to_int(?H:arg(Args, 1), ?Z_FINISH),
        ChunkBin = ?H:to_bytes(ChunkArg),
        St = ?H:obj_state_get(zlib_stream, This),
        {OutBin, St1} = process_chunk_sync(St, ChunkBin, FlushFlag),
        ?H:obj_state_put(zlib_stream, This, St1),
        ?H:from_bytes(OutBin)
    end),
    ?H:method(Ctor, <<"flush">>, fun(_Self, FArgs) ->
        Cb = case ?H:is_callable(?H:arg(FArgs, 0)) of
            true -> ?H:arg(FArgs, 0);
            false -> ?H:arg(FArgs, 1)
        end,
        case ?H:is_callable(Cb) of
            true -> ?H:next_tick(fun() -> ?H:call(Cb, undefined, []) end);
            false -> ok
        end,
        undefined
    end),
    ?H:method(Ctor, <<"close">>, fun(Self, CArgs) ->
        Cb = ?H:arg(CArgs, 0),
        St = ?H:obj_state_get(zlib_stream, Self),
        close_stream_z(St),
        ?H:obj_state_put(zlib_stream, Self, St#{z => undefined, closed => true}),
        ?H:next_tick(fun() ->
            case ?H:is_callable(Cb) of
                true -> ?H:call(Cb, Self, []);
                false -> ok
            end,
            ?EV:emit(Self, <<"close">>, [])
        end),
        undefined
    end),
    ok.

process_chunk_sync(St = #{closed := true}, _ChunkBin, _FlushFlag) ->
    {<<>>, St};
process_chunk_sync(St = #{op := Op, opts := Opts, buf := Buf}, ChunkBin, FlushFlag)
  when Op =:= brotli_compress; Op =:= brotli_decompress; Op =:= zstd_compress; Op =:= zstd_decompress ->
    IsFinish = case Op of
        brotli_compress -> FlushFlag =:= ?BROTLI_OPERATION_FINISH orelse FlushFlag =:= ?Z_FINISH;
        brotli_decompress -> FlushFlag =:= ?BROTLI_OPERATION_FINISH orelse FlushFlag =:= ?Z_FINISH;
        _ -> FlushFlag =:= ?ZSTD_e_end orelse FlushFlag =:= ?Z_FINISH
    end,
    Buf1 = [ChunkBin | Buf],
    case IsFinish of
        true ->
            All = iolist_to_binary(lists:reverse(Buf1)),
            Out = run_zlib_op(Op, All, Opts),
            {Out, St#{buf => [], closed => true}};
        false ->
            {<<>>, St#{buf => Buf1}}
    end;
process_chunk_sync(St, ChunkBin, FlushFlag) when FlushFlag =:= ?Z_FINISH ->
    try
        {Out1, St1} = stream_step(St, ChunkBin),
        {Out2, St2} = stream_flush(St1),
        {<<Out1/binary, Out2/binary>>, St2}
    catch
        throw:{ts_throw, _} = E ->
            throw(E);
        _:Reason ->
            sunbeam_rt:throw_js(make_zlib_error(Reason))
    end;
process_chunk_sync(St = #{op := Op, opts := Opts, z := undefined}, ChunkBin, FlushFlag) ->
    try
        {Kind, Z} = init_stream_z(Op, Opts, ChunkBin),
        process_chunk_sync(St#{z => {Kind, Z}}, ChunkBin, FlushFlag)
    catch
        _:Reason ->
            sunbeam_rt:throw_js(make_zlib_error(Reason))
    end;
process_chunk_sync(St = #{z := {deflate, Z}}, ChunkBin, FlushFlag) ->
    try
        FlushAtom = flush_flag_to_atom(FlushFlag),
        Out = iolist_to_binary(zlib:deflate(Z, ChunkBin, FlushAtom)),
        {Out, St}
    catch
        _:Reason ->
            sunbeam_rt:throw_js(make_zlib_error(Reason))
    end;
process_chunk_sync(St = #{z := {inflate, Z}}, ChunkBin, _FlushFlag) ->
    try
        Out = iolist_to_binary(zlib:inflate(Z, ChunkBin)),
        {Out, St}
    catch
        _:Reason ->
            sunbeam_rt:throw_js(make_zlib_error(Reason))
    end.

flush_flag_to_atom(?Z_NO_FLUSH) -> none;
flush_flag_to_atom(?Z_PARTIAL_FLUSH) -> sync;
flush_flag_to_atom(?Z_SYNC_FLUSH) -> sync;
flush_flag_to_atom(?Z_FULL_FLUSH) -> full;
flush_flag_to_atom(?Z_FINISH) -> finish;
flush_flag_to_atom(_) -> none.

stream_step(St = #{closed := true}, _Chunk) ->
    {<<>>, St};
stream_step(St = #{op := Op, buf := Buf}, Chunk)
  when Op =:= brotli_compress; Op =:= brotli_decompress; Op =:= zstd_compress; Op =:= zstd_decompress ->
    {<<>>, St#{buf => [Chunk | Buf]}};
stream_step(St = #{op := Op, opts := Opts, z := undefined}, Chunk) ->
    {Kind, Z} = init_stream_z(Op, Opts, Chunk),
    stream_step(St#{z => {Kind, Z}}, Chunk);
stream_step(St = #{z := {deflate, Z}}, Chunk) ->
    Out = iolist_to_binary(zlib:deflate(Z, Chunk)),
    {Out, St};
stream_step(St = #{z := {inflate, Z}}, Chunk) ->
    Out = iolist_to_binary(zlib:inflate(Z, Chunk)),
    {Out, St}.

stream_flush(St = #{closed := true}) ->
    {<<>>, St};
stream_flush(St = #{op := Op, opts := Opts, buf := Buf})
  when Op =:= brotli_compress; Op =:= brotli_decompress; Op =:= zstd_compress; Op =:= zstd_decompress ->
    All = iolist_to_binary(lists:reverse(Buf)),
    Out = run_zlib_op(Op, All, Opts),
    {Out, St#{buf => [], closed => true}};
stream_flush(St = #{op := Op, opts := Opts, z := undefined}) ->
    case is_deflate_op(Op) of
        true ->
            Out = run_zlib_op(Op, <<>>, Opts),
            {Out, St#{closed => true}};
        false ->
            {<<>>, St#{closed => true}}
    end;
stream_flush(St = #{z := {deflate, Z}}) ->
    Out = try
        C = zlib:deflate(Z, <<>>, finish),
        try zlib:deflateEnd(Z) catch _:_ -> ok end,
        iolist_to_binary(C)
    after
        safe_close_z(Z)
    end,
    {Out, St#{z => undefined, closed => true}};
stream_flush(St = #{z := {inflate, Z}}) ->
    try
        try zlib:inflateEnd(Z) catch _:_ -> ok end
    after
        safe_close_z(Z)
    end,
    {<<>>, St#{z => undefined, closed => true}}.

init_stream_z(gzip, Opts = #{level := L, mem_level := ML, strategy := S}, _Chunk) ->
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, L, deflated, 16 + default_wbits(Opts, 15), ML, S),
    {deflate, Z};
init_stream_z(deflate, Opts = #{level := L, mem_level := ML, strategy := S}, _Chunk) ->
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, L, deflated, default_wbits(Opts, 15), ML, S),
    {deflate, Z};
init_stream_z(deflate_raw, Opts = #{level := L, mem_level := ML, strategy := S}, _Chunk) ->
    Z = zlib:open(),
    ok = zlib:deflateInit(Z, L, deflated, -default_wbits(Opts, 15), ML, S),
    {deflate, Z};
init_stream_z(gunzip, Opts, _Chunk) ->
    Z = zlib:open(),
    ok = zlib:inflateInit(Z, 16 + default_wbits(Opts, 15)),
    {inflate, Z};
init_stream_z(inflate, Opts, _Chunk) ->
    Z = zlib:open(),
    ok = zlib:inflateInit(Z, default_wbits(Opts, 15)),
    {inflate, Z};
init_stream_z(inflate_raw, Opts, _Chunk) ->
    Z = zlib:open(),
    ok = zlib:inflateInit(Z, -default_wbits(Opts, 15)),
    {inflate, Z};
init_stream_z(unzip, Opts, <<16#1f, 16#8b, _/binary>>) ->
    Z = zlib:open(),
    ok = zlib:inflateInit(Z, 16 + default_wbits(Opts, 15)),
    {inflate, Z};
init_stream_z(unzip, Opts, _Chunk) ->
    Z = zlib:open(),
    ok = zlib:inflateInit(Z, 32 + default_wbits(Opts, 15)),
    {inflate, Z}.

is_deflate_op(gzip) -> true;
is_deflate_op(deflate) -> true;
is_deflate_op(deflate_raw) -> true;
is_deflate_op(_) -> false.

close_stream_z(#{z := {_, Z}}) ->
    safe_close_z(Z);
close_stream_z(_) ->
    ok.

safe_close_z(Z) ->
    try zlib:close(Z)
    catch _:_ -> ok
    end,
    ok.
