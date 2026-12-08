%%%-------------------------------------------------------------------
%%% @doc Node.js `zlib` module backed by Erlang/OTP `zlib`.
%%% Supports sync, async callback, and Transform stream APIs for
%%% gzip/gunzip, deflate/inflate, deflateRaw/inflateRaw, and unzip.
%%% @end
%%%-------------------------------------------------------------------
-module(tsbeam_node_zlib).

-export([
    exports/0
]).

-define(H, tsbeam_node_helpers).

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

%%====================================================================
%% Module Exports
%%====================================================================

exports() ->
    Consts = constants_obj(),
    ?H:make_module([
        %% Sync methods
        {<<"gzipSync">>, ?H:fn(fun(_, A) -> sync_op(gzip, A) end, <<"gzipSync">>, 2)},
        {<<"gunzipSync">>, ?H:fn(fun(_, A) -> sync_op(gunzip, A) end, <<"gunzipSync">>, 2)},
        {<<"deflateSync">>, ?H:fn(fun(_, A) -> sync_op(deflate, A) end, <<"deflateSync">>, 2)},
        {<<"inflateSync">>, ?H:fn(fun(_, A) -> sync_op(inflate, A) end, <<"inflateSync">>, 2)},
        {<<"deflateRawSync">>, ?H:fn(fun(_, A) -> sync_op(deflate_raw, A) end, <<"deflateRawSync">>, 2)},
        {<<"inflateRawSync">>, ?H:fn(fun(_, A) -> sync_op(inflate_raw, A) end, <<"inflateRawSync">>, 2)},
        {<<"unzipSync">>, ?H:fn(fun(_, A) -> sync_op(unzip, A) end, <<"unzipSync">>, 2)},

        %% Async callback methods
        {<<"gzip">>, ?H:fn(fun(_, A) -> async_op(gzip, A) end, <<"gzip">>, 3)},
        {<<"gunzip">>, ?H:fn(fun(_, A) -> async_op(gunzip, A) end, <<"gunzip">>, 3)},
        {<<"deflate">>, ?H:fn(fun(_, A) -> async_op(deflate, A) end, <<"deflate">>, 3)},
        {<<"inflate">>, ?H:fn(fun(_, A) -> async_op(inflate, A) end, <<"inflate">>, 3)},
        {<<"deflateRaw">>, ?H:fn(fun(_, A) -> async_op(deflate_raw, A) end, <<"deflateRaw">>, 3)},
        {<<"inflateRaw">>, ?H:fn(fun(_, A) -> async_op(inflate_raw, A) end, <<"inflateRaw">>, 3)},
        {<<"unzip">>, ?H:fn(fun(_, A) -> async_op(unzip, A) end, <<"unzip">>, 3)},

        %% Stream factories
        {<<"createGzip">>, ?H:fn(fun(_, A) -> create_stream(gzip, ?H:arg(A, 0)) end, <<"createGzip">>, 1)},
        {<<"createGunzip">>, ?H:fn(fun(_, A) -> create_stream(gunzip, ?H:arg(A, 0)) end, <<"createGunzip">>, 1)},
        {<<"createDeflate">>, ?H:fn(fun(_, A) -> create_stream(deflate, ?H:arg(A, 0)) end, <<"createDeflate">>, 1)},
        {<<"createInflate">>, ?H:fn(fun(_, A) -> create_stream(inflate, ?H:arg(A, 0)) end, <<"createInflate">>, 1)},
        {<<"createDeflateRaw">>, ?H:fn(fun(_, A) -> create_stream(deflate_raw, ?H:arg(A, 0)) end, <<"createDeflateRaw">>, 1)},
        {<<"createInflateRaw">>, ?H:fn(fun(_, A) -> create_stream(inflate_raw, ?H:arg(A, 0)) end, <<"createInflateRaw">>, 1)},
        {<<"createUnzip">>, ?H:fn(fun(_, A) -> create_stream(unzip, ?H:arg(A, 0)) end, <<"createUnzip">>, 1)},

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
        {<<"Z_DEFAULT_CHUNK">>, ?Z_DEFAULT_CHUNK}
    ]).

%%====================================================================
%% Sync & Async One-Shot Compression/Decompression
%%====================================================================

sync_op(Op, Args) ->
    InputBin = ?H:to_bytes(?H:arg(Args, 0, <<>>)),
    Opts = ?H:arg(Args, 1),
    OutBin = run_zlib_op(Op, InputBin, parse_opts(Opts)),
    ?H:from_bytes(OutBin).

async_op(Op, Args) ->
    InputBin = ?H:to_bytes(?H:arg(Args, 0, <<>>)),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    {Opts, Cb} = case ?H:is_callable(A1) of
        true -> {undefined, A1};
        false -> {A1, A2}
    end,
    ParsedOpts = parse_opts(Opts),
    HandleId = {zlib_async, erlang:unique_integer([positive])},
    ?H:event_loop_ref(HandleId),
    spawn(fun() ->
        Res = try
            {ok, run_zlib_op(Op, InputBin, ParsedOpts)}
        catch
            throw:{ts_throw, JsErr} -> {err, JsErr};
            _:Reason -> {err, make_zlib_error(Reason)}
        end,
        ?H:post_callback(fun() ->
            ?H:event_loop_unref(HandleId),
            case {Res, ?H:is_callable(Cb)} of
                {{ok, OutBin}, true} ->
                    ?H:call(Cb, undefined, [null, ?H:from_bytes(OutBin)]);
                {{err, Err}, true} ->
                    ?H:call(Cb, undefined, [Err]);
                _ ->
                    ok
            end
        end)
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

run_zlib_op(gzip, Bin, Opts) ->
    do_deflate(Bin, 16 + default_wbits(Opts, 15), Opts);
run_zlib_op(deflate, Bin, Opts) ->
    do_deflate(Bin, default_wbits(Opts, 15), Opts);
run_zlib_op(deflate_raw, Bin, Opts) ->
    do_deflate(Bin, -default_wbits(Opts, 15), Opts);
run_zlib_op(gunzip, Bin, Opts) ->
    do_inflate(Bin, 16 + default_wbits(Opts, 15));
run_zlib_op(inflate, Bin, Opts) ->
    do_inflate(Bin, default_wbits(Opts, 15));
run_zlib_op(inflate_raw, Bin, Opts) ->
    do_inflate(Bin, -default_wbits(Opts, 15));
run_zlib_op(unzip, <<16#1f, 16#8b, _/binary>> = Bin, Opts) ->
    do_inflate(Bin, 16 + default_wbits(Opts, 15));
run_zlib_op(unzip, Bin, Opts) ->
    %% Try zlib header first, fallback to raw deflate or auto-detect
    try do_inflate(Bin, default_wbits(Opts, 15))
    catch _:_ -> do_inflate(Bin, 32 + 15)
    end.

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
            tsbeam_rt:throw_js(make_zlib_error(Reason))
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
            tsbeam_rt:throw_js(make_zlib_error(Reason))
    after
        safe_close_z(Z)
    end.

make_zlib_error(Reason) ->
    Msg = iolist_to_binary(io_lib:format("zlib error: ~p", [Reason])),
    Err = ?H:make_error(<<"Error">>, Msg),
    ?H:set(Err, <<"code">>, <<"Z_DATA_ERROR">>),
    ?H:set(Err, <<"errno">>, ?Z_DATA_ERROR),
    Err.

%%====================================================================
%% Transform Stream Factories
%%====================================================================

create_stream(Op, OptsVal) ->
    ParsedOpts = parse_opts(OptsVal),
    StateRef = ?H:state_new(#{op => Op, opts => ParsedOpts, z => undefined, closed => false}),
    TransformFun = fun(Self, Chunk, Callback) ->
        ChunkBin = ?H:to_bytes(Chunk),
        St = ?H:state_get(StateRef),
        try
            {OutBin, St1} = stream_step(St, ChunkBin),
            ?H:state_put(StateRef, St1),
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
        end
    end,
    FlushFun = fun(Self, Callback) ->
        St = ?H:state_get(StateRef),
        try
            {OutBin, St1} = stream_flush(St),
            ?H:state_put(StateRef, St1),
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
        end
    end,
    Stream = tsbeam_node_stream:new_transform(#{
        transform => TransformFun,
        flush => FlushFun
    }),
    ?H:set(Stream, <<"flush">>, ?H:fn(fun(_Self, FArgs) ->
        Cb = case ?H:is_callable(?H:arg(FArgs, 0)) of
            true -> ?H:arg(FArgs, 0);
            false -> ?H:arg(FArgs, 1)
        end,
        case ?H:is_callable(Cb) of
            true -> ?H:next_tick(fun() -> ?H:call(Cb, undefined, []) end);
            false -> ok
        end,
        undefined
    end, <<"flush">>, 2)),
    ?H:set(Stream, <<"close">>, ?H:fn(fun(_Self, CArgs) ->
        Cb = ?H:arg(CArgs, 0),
        St = ?H:state_get(StateRef),
        close_stream_z(St),
        ?H:state_put(StateRef, St#{z => undefined, closed => true}),
        case ?H:is_callable(Cb) of
            true -> ?H:next_tick(fun() -> ?H:call(Cb, undefined, []) end);
            false -> ok
        end,
        undefined
    end, <<"close">>, 1)),
    Stream.

stream_step(St = #{closed := true}, _Chunk) ->
    {<<>>, St};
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
