%%%-------------------------------------------------------------------
%%% @doc Node.js `stream`, `stream/promises`, `stream/web`, `stream/consumers`.
%%% Implements Readable, Writable, Duplex, Transform, PassThrough,
%%% pipeline, finished, Web Streams, and stream consumers.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_stream).

-export([
    exports/0,
    promises_exports/0,
    web_exports/0,
    consumers_exports/0,
    stream_base_ctor/0,
    readable_ctor/0,
    writable_ctor/0,
    duplex_ctor/0,
    transform_ctor/0,
    passthrough_ctor/0,
    readable_stream_ctor/0,
    writable_stream_ctor/0,
    transform_stream_ctor/0,
    init_readable_state/2,
    init_writable_state/2,
    readable_push/3,
    new_push_readable_stream/1,
    new_bytes_readable_stream/1,
    new_readable/1,
    new_writable/1,
    new_transform/1
]).

-define(H, sunbeam_node_helpers).
-define(EV, sunbeam_node_events).

%%====================================================================
%% Module Entrypoints
%%====================================================================

exports() ->
    case ?H:state_get(mod_stream) of
        undefined ->
            Stream = stream_base_ctor(),
            Readable = readable_ctor(),
            Writable = writable_ctor(),
            Duplex = duplex_ctor(),
            Transform = transform_ctor(),
            PassThrough = passthrough_ctor(),
            Proms = promises_exports(),
            Cons = consumers_exports(),
            ?H:set(Stream, <<"Stream">>, Stream),
            ?H:set(Stream, <<"Readable">>, Readable),
            ?H:set(Stream, <<"Writable">>, Writable),
            ?H:set(Stream, <<"Duplex">>, Duplex),
            ?H:set(Stream, <<"Transform">>, Transform),
            ?H:set(Stream, <<"PassThrough">>, PassThrough),
            ?H:set(Stream, <<"pipeline">>, pipeline_cb_fn()),
            ?H:set(Stream, <<"finished">>, finished_cb_fn()),
            ?H:set(Stream, <<"addAbortSignal">>, add_abort_signal_fn()),
            ?H:set(Stream, <<"promises">>, Proms),
            ?H:set(Stream, <<"consumers">>, Cons),
            ?H:set(Stream, <<"default">>, Stream),
            ?H:state_put(mod_stream, Stream),
            Stream;
        Cached ->
            Cached
    end.

promises_exports() ->
    case ?H:state_get(mod_stream_promises) of
        undefined ->
            Mod = ?H:make_module([
                {<<"pipeline">>, pipeline_promise_fn()},
                {<<"finished">>, finished_promise_fn()}
            ]),
            ?H:state_put(mod_stream_promises, Mod),
            Mod;
        Cached ->
            Cached
    end.

web_exports() ->
    case ?H:state_get(mod_stream_web) of
        undefined ->
            RS = readable_stream_ctor(),
            WS = writable_stream_ctor(),
            TS = transform_stream_ctor(),
            RSDefReader = ?H:ctor(<<"ReadableStreamDefaultReader">>, fun(This, Args) ->
                Stream = ?H:arg(Args, 0),
                case ?H:is_callable(?H:get(Stream, <<"getReader">>)) of
                    true -> ?H:call_method(Stream, <<"getReader">>, []);
                    false -> This
                end
            end, undefined),
            RSByobReader = ?H:ctor(<<"ReadableStreamBYOBReader">>, fun(This, _Args) -> This end, undefined),
            RSByobReq = ?H:ctor(<<"ReadableStreamBYOBRequest">>, fun(This, _Args) -> This end, undefined),
            RByteCtrl = ?H:ctor(<<"ReadableByteStreamController">>, fun(This, _Args) -> This end, undefined),
            RSDefCtrl = ?H:ctor(<<"ReadableStreamDefaultController">>, fun(This, _Args) -> This end, undefined),
            TSDefCtrl = ?H:ctor(<<"TransformStreamDefaultController">>, fun(This, _Args) -> This end, undefined),
            WSDefWriter = ?H:ctor(<<"WritableStreamDefaultWriter">>, fun(This, Args) ->
                Stream = ?H:arg(Args, 0),
                case ?H:is_callable(?H:get(Stream, <<"getWriter">>)) of
                    true -> ?H:call_method(Stream, <<"getWriter">>, []);
                    false -> This
                end
            end, undefined),
            WSDefCtrl = ?H:ctor(<<"WritableStreamDefaultController">>, fun(This, _Args) -> This end, undefined),
            BLQ = ?H:ctor(<<"ByteLengthQueuingStrategy">>, fun(This, Args) ->
                Opts = ?H:arg(Args, 0),
                ?H:set(This, <<"highWaterMark">>, ?H:get(Opts, <<"highWaterMark">>, 0)),
                ?H:set(This, <<"size">>, ?H:fn(fun(_, A) ->
                    ?H:get(?H:arg(A, 0), <<"byteLength">>, 0)
                end, <<"size">>, 1)),
                This
            end, undefined),
            CQ = ?H:ctor(<<"CountQueuingStrategy">>, fun(This, Args) ->
                Opts = ?H:arg(Args, 0),
                ?H:set(This, <<"highWaterMark">>, ?H:get(Opts, <<"highWaterMark">>, 0)),
                ?H:set(This, <<"size">>, ?H:fn(fun(_, _) -> 1 end, <<"size">>, 1)),
                This
            end, undefined),
            TextEncStream = ?H:ctor(<<"TextEncoderStream">>, fun(_This, _Args) ->
                ?H:construct(TS, [?H:new_obj([
                    {<<"transform">>, ?H:fn(fun(_, A) ->
                        Chunk = ?H:to_bin(?H:arg(A, 0, <<>>)),
                        Ctrl = ?H:arg(A, 1),
                        ?H:call_method(Ctrl, <<"enqueue">>, [sunbeam_builtins:typed_array_new(uint8, Chunk)]),
                        undefined
                    end, <<"transform">>, 2)}
                ])])
            end, undefined),
            TextDecStream = ?H:ctor(<<"TextDecoderStream">>, fun(_This, Args) ->
                Enc = ?H:to_bin(?H:arg(Args, 0, <<"utf8">>)),
                ?H:construct(TS, [?H:new_obj([
                    {<<"transform">>, ?H:fn(fun(_, A) ->
                        Bytes = ?H:to_bytes(?H:arg(A, 0, <<>>)),
                        Ctrl = ?H:arg(A, 1),
                        ?H:call_method(Ctrl, <<"enqueue">>, [?H:decode_bytes(Bytes, Enc)]),
                        undefined
                    end, <<"transform">>, 2)}
                ])])
            end, undefined),
            CompStream = ?H:ctor(<<"CompressionStream">>, fun(_This, Args) ->
                Fmt = string:lowercase(?H:to_bin(?H:arg(Args, 0, <<"gzip">>))),
                WBits = case Fmt of
                    <<"gzip">> -> 31;
                    <<"deflate">> -> 15;
                    <<"deflate-raw">> -> -15;
                    _ -> ?H:throw_type_error(<<"Unsupported compression format: ", Fmt/binary>>)
                end,
                BufRef = ?H:state_new([]),
                ?H:construct(TS, [?H:new_obj([
                    {<<"transform">>, ?H:fn(fun(_, A) ->
                        Bytes = ?H:to_bytes(?H:arg(A, 0, <<>>)),
                        ?H:state_put(BufRef, [Bytes | ?H:state_get(BufRef, [])]),
                        undefined
                    end, <<"transform">>, 2)},
                    {<<"flush">>, ?H:fn(fun(_, A) ->
                        Ctrl = ?H:arg(A, 0),
                        AllIn = iolist_to_binary(lists:reverse(?H:state_get(BufRef, []))),
                        ?H:state_del(BufRef),
                        Z = zlib:open(),
                        Out = try
                            ok = zlib:deflateInit(Z, default, deflated, WBits, 8, default),
                            iolist_to_binary(zlib:deflate(Z, AllIn, finish))
                        after
                            _ = (try zlib:deflateEnd(Z) catch _:_ -> ok end),
                            _ = (try zlib:close(Z) catch _:_ -> ok end)
                        end,
                        case byte_size(Out) > 0 of
                            true -> ?H:call_method(Ctrl, <<"enqueue">>, [sunbeam_builtins:typed_array_new(uint8, Out)]);
                            false -> ok
                        end,
                        undefined
                    end, <<"flush">>, 1)}
                ])])
            end, undefined),
            DecompStream = ?H:ctor(<<"DecompressionStream">>, fun(_This, Args) ->
                Fmt = string:lowercase(?H:to_bin(?H:arg(Args, 0, <<"gzip">>))),
                WBits = case Fmt of
                    <<"gzip">> -> 31;
                    <<"deflate">> -> 15;
                    <<"deflate-raw">> -> -15;
                    _ -> ?H:throw_type_error(<<"Unsupported compression format: ", Fmt/binary>>)
                end,
                BufRef = ?H:state_new([]),
                ?H:construct(TS, [?H:new_obj([
                    {<<"transform">>, ?H:fn(fun(_, A) ->
                        Bytes = ?H:to_bytes(?H:arg(A, 0, <<>>)),
                        ?H:state_put(BufRef, [Bytes | ?H:state_get(BufRef, [])]),
                        undefined
                    end, <<"transform">>, 2)},
                    {<<"flush">>, ?H:fn(fun(_, A) ->
                        Ctrl = ?H:arg(A, 0),
                        AllIn = iolist_to_binary(lists:reverse(?H:state_get(BufRef, []))),
                        ?H:state_del(BufRef),
                        Z = zlib:open(),
                        Out = try
                            ok = zlib:inflateInit(Z, WBits),
                            iolist_to_binary(zlib:inflate(Z, AllIn))
                        after
                            _ = (try zlib:inflateEnd(Z) catch _:_ -> ok end),
                            _ = (try zlib:close(Z) catch _:_ -> ok end)
                        end,
                        case byte_size(Out) > 0 of
                            true -> ?H:call_method(Ctrl, <<"enqueue">>, [sunbeam_builtins:typed_array_new(uint8, Out)]);
                            false -> ok
                        end,
                        undefined
                    end, <<"flush">>, 1)}
                ])])
            end, undefined),
            Mod = ?H:make_module([
                {<<"ReadableStream">>, RS},
                {<<"ReadableStreamDefaultReader">>, RSDefReader},
                {<<"ReadableStreamBYOBReader">>, RSByobReader},
                {<<"ReadableStreamBYOBRequest">>, RSByobReq},
                {<<"ReadableByteStreamController">>, RByteCtrl},
                {<<"ReadableStreamDefaultController">>, RSDefCtrl},
                {<<"TransformStream">>, TS},
                {<<"TransformStreamDefaultController">>, TSDefCtrl},
                {<<"WritableStream">>, WS},
                {<<"WritableStreamDefaultWriter">>, WSDefWriter},
                {<<"WritableStreamDefaultController">>, WSDefCtrl},
                {<<"ByteLengthQueuingStrategy">>, BLQ},
                {<<"CountQueuingStrategy">>, CQ},
                {<<"TextEncoderStream">>, TextEncStream},
                {<<"TextDecoderStream">>, TextDecStream},
                {<<"CompressionStream">>, CompStream},
                {<<"DecompressionStream">>, DecompStream}
            ]),
            ?H:state_put(mod_stream_web, Mod),
            Mod;
        Cached ->
            Cached
    end.

consumers_exports() ->
    case ?H:state_get(mod_stream_consumers) of
        undefined ->
            Mod = ?H:make_module([
                {<<"text">>, consumer_text_fn()},
                {<<"json">>, consumer_json_fn()},
                {<<"buffer">>, consumer_buffer_fn()},
                {<<"arrayBuffer">>, consumer_array_buffer_fn()},
                {<<"blob">>, consumer_blob_fn()}
            ]),
            ?H:state_put(mod_stream_consumers, Mod),
            Mod;
        Cached ->
            Cached
    end.

%%====================================================================
%% Stream Base Class
%%====================================================================

stream_base_ctor() ->
    case ?H:state_get(ctor_stream_base) of
        undefined ->
            EE = ?EV:event_emitter_ctor(),
            Ctor = ?H:ctor(<<"Stream">>, fun(This, _Args) ->
                ?EV:init_emitter(This)
            end, EE),
            ?H:method(Ctor, <<"pipe">>, fun(This, Args) ->
                pipe_impl(This, ?H:arg(Args, 0), ?H:arg(Args, 1))
            end),
            ?H:state_put(ctor_stream_base, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

pipe_impl(Src, Dest, Opts) ->
    EndOnEnd = case ?H:is_nullish(Opts) of
        true -> true;
        false -> ?H:to_bool(?H:get(Opts, <<"end">>, true))
    end,
    OnData = ?H:fn(fun(_, A) ->
        Chunk = case A of [C | _] -> C; [] -> undefined end,
        sunbeam_rt:call_method1(Dest, <<"write">>, Chunk),
        undefined
    end, <<"pipeOnData">>),
    OnEnd = ?H:fn(fun(_, _) ->
        case EndOnEnd of
            true -> sunbeam_rt:call_method0(Dest, <<"end">>);
            false -> ok
        end,
        undefined
    end, <<"pipeOnEnd">>),
    OnErr = ?H:fn(fun(_, A) ->
        ?EV:emit(Dest, <<"error">>, [?H:arg(A, 0)]),
        undefined
    end, <<"pipeOnError">>),
    ?H:call_method(Src, <<"on">>, [<<"data">>, OnData]),
    ?H:call_method(Src, <<"once">>, [<<"end">>, OnEnd]),
    ?H:call_method(Src, <<"once">>, [<<"error">>, OnErr]),
    ?EV:emit(Dest, <<"pipe">>, [Src]),
    Dest.

%%====================================================================
%% Readable Stream
%%====================================================================

init_readable_state(Obj, Opts) ->
    ?EV:init_emitter(Obj),
    ObjectMode = case ?H:is_nullish(Opts) of
        true -> false;
        false -> ?H:to_bool(?H:get(Opts, <<"objectMode">>, false))
    end,
    Encoding = case ?H:is_nullish(Opts) of
        true -> undefined;
        false ->
            case ?H:get(Opts, <<"encoding">>) of
                undefined -> undefined;
                null -> undefined;
                E -> ?H:to_bin(E)
            end
    end,
    ?H:obj_state_put(readable_state, Obj, #{
        buffer => [],
        buffer_back => [],
        ended => false,
        end_emitted => false,
        flowing => false,
        paused => false,
        destroyed => false,
        encoding => Encoding,
        object_mode => ObjectMode,
        reading => false
    }),
    ?H:set_props(Obj, [
        {<<"readable">>, true},
        {<<"readableEnded">>, false},
        {<<"readableFlowing">>, null},
        {<<"readableObjectMode">>, ObjectMode},
        {<<"readableAborted">>, false},
        {<<"destroyed">>, false},
        {<<"_readableState">>, ?H:new_obj([
            {<<"endEmitted">>, false},
            {<<"length">>, 0},
            {<<"objectMode">>, ObjectMode}
        ])}
    ]),
    case ?H:is_nullish(Opts) of
        false ->
            case ?H:get(Opts, <<"read">>) of
                ReadFn when element(1, ReadFn) =:= ts_fn; element(1, ReadFn) =:= ts_fast_fn ->
                    ?H:set(Obj, <<"_read">>, ReadFn);
                _ -> ok
            end;
        true -> ok
    end,
    Obj.

readable_ctor() ->
    case ?H:state_get(ctor_readable) of
        undefined ->
            Base = stream_base_ctor(),
            Ctor = ?H:ctor(<<"Readable">>, fun(This, Args) ->
                init_readable_state(This, ?H:arg(Args, 0))
            end, Base),
            install_readable_methods(Ctor),
            %% Static Readable.from(iterable, opts?)
            ?H:static_method(Ctor, <<"from">>, fun(_This, Args) ->
                Iterable = ?H:arg(Args, 0),
                Opts = ?H:arg(Args, 1),
                ObjMode = case ?H:is_nullish(Opts) of
                    true -> true;
                    false -> ?H:to_bool(?H:get(Opts, <<"objectMode">>, true))
                end,
                Stream = ?H:construct(Ctor, [?H:new_obj([{<<"objectMode">>, ObjMode}])]),
                Items = collect_iterable_items(Iterable),
                lists:foreach(fun(Item) ->
                    readable_push(Stream, Item, undefined)
                end, Items),
                readable_push(Stream, null, undefined),
                Stream
            end),
            ?H:state_put(ctor_readable, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

collect_iterable_items(Bin) when is_binary(Bin) ->
    [Bin];
collect_iterable_items({ts_arr, _} = Arr) ->
    ?H:arr_to_list(Arr);
collect_iterable_items(Iterable) ->
    try
        Iter = sunbeam_js:get_iterator(Iterable),
        collect_sync_iter(Iter, [])
    catch
        _:_ ->
            ?H:arr_to_list(Iterable)
    end.

collect_sync_iter(Iter, Acc) ->
    case sunbeam_js:iter_next(Iter) of
        {more, V} -> collect_sync_iter(Iter, [V | Acc]);
        done -> lists:reverse(Acc)
    end.

install_readable_methods(Ctor) ->
    OnFn = fun(This, Args) ->
        Ev = ?H:arg(Args, 0),
        Fn = ?H:arg(Args, 1),
        Res = ?EV:add_listener(This, Ev, Fn),
        case Ev of
            <<"data">> ->
                ?H:next_tick(fun() -> readable_resume(This) end);
            _ -> ok
        end,
        Res
    end,
    ?H:method(Ctor, <<"on">>, OnFn),
    ?H:method(Ctor, <<"addListener">>, OnFn),
    ?H:method(Ctor, <<"once">>, fun(This, Args) ->
        Ev = ?H:arg(Args, 0),
        Fn = ?H:arg(Args, 1),
        Res = ?EV:add_once_listener(This, Ev, Fn),
        case Ev of
            <<"data">> ->
                ?H:next_tick(fun() -> readable_resume(This) end);
            _ -> ok
        end,
        Res
    end),
    ?H:method(Ctor, <<"push">>, fun(This, Args) ->
        readable_push(This, ?H:arg(Args, 0), ?H:arg(Args, 1))
    end),
    ?H:method(Ctor, <<"unshift">>, fun(This, Args) ->
        Chunk = ?H:arg(Args, 0),
        case Chunk of
            null -> ok;
            undefined -> ok;
            _ ->
                St = ?H:obj_state_get(readable_state, This, #{}),
                Buf = maps:get(buffer, St, []),
                ?H:obj_state_put(readable_state, This, St#{buffer => [Chunk | Buf]})
        end,
        undefined
    end),
    ?H:method(Ctor, <<"read">>, fun(This, Args) ->
        readable_read(This, ?H:arg(Args, 0))
    end),
    ?H:method(Ctor, <<"resume">>, fun(This, _Args) ->
        readable_resume(This),
        This
    end),
    ?H:method(Ctor, <<"pause">>, fun(This, _Args) ->
        St = ?H:obj_state_get(readable_state, This, #{}),
        ?H:obj_state_put(readable_state, This, St#{flowing => false, paused => true}),
        ?H:set(This, <<"readableFlowing">>, false),
        ?EV:emit(This, <<"pause">>, []),
        This
    end),
    ?H:method(Ctor, <<"isPaused">>, fun(This, _Args) ->
        St = ?H:obj_state_get(readable_state, This, #{}),
        maps:get(paused, St, false) orelse (not maps:get(flowing, St, false))
    end),
    ?H:method(Ctor, <<"setEncoding">>, fun(This, Args) ->
        Enc = ?H:to_bin(?H:arg(Args, 0, <<"utf8">>)),
        St = ?H:obj_state_get(readable_state, This, #{}),
        ?H:obj_state_put(readable_state, This, St#{encoding => Enc}),
        This
    end),
    ?H:method(Ctor, <<"destroy">>, fun(This, Args) ->
        Err = ?H:arg(Args, 0),
        St = ?H:obj_state_get(readable_state, This, #{}),
        ?H:obj_state_put(readable_state, This, St#{destroyed => true, ended => true}),
        ?H:set(This, <<"destroyed">>, true),
        ?H:set(This, <<"readable">>, false),
        case ?H:is_nullish(Err) of
            false -> ?EV:emit(This, <<"error">>, [Err]);
            true -> ok
        end,
        ?EV:emit(This, <<"close">>, []),
        This
    end),
    ?H:class_getter(Ctor, <<"readableLength">>, fun(This, _Args) ->
        St = ?H:obj_state_get(readable_state, This, #{}),
        ObjMode = maps:get(object_mode, St, false),
        Front = maps:get(buffer, St, []),
        Back = maps:get(buffer_back, St, []),
        case ObjMode of
            true -> length(Front) + length(Back);
            false ->
                SumF = fun(C, Acc) ->
                    if
                        is_binary(C) -> Acc + byte_size(C);
                        true -> Acc + byte_size(sunbeam_node_buffer:get_bytes(C))
                    end
                end,
                lists:foldl(SumF, lists:foldl(SumF, 0, Front), Back)
        end
    end),
    ?H:method(Ctor, <<"unpipe">>, fun(This, _Args) -> This end),
    AsyncIterSym = sunbeam_builtins:well_known_symbol(async_iterator),
    ?H:method(Ctor, AsyncIterSym, fun(This, _Args) ->
        make_stream_async_iterator(This)
    end),
    ok.

readable_push(Obj, null, _Enc) ->
    St = ?H:obj_state_get(readable_state, Obj, #{}),
    ?H:obj_state_put(readable_state, Obj, St#{ended => true}),
    case maps:get(reading, St, false) of
        true ->
            ok;
        false ->
            case maps:get(flowing, St, false) of
                true -> drain_readable(Obj);
                false -> ok
            end
    end,
    false;
readable_push(Obj, Chunk0, EncOpt) ->
    St = ?H:obj_state_get(readable_state, Obj, #{}),
    ObjMode = maps:get(object_mode, St, false),
    Enc = maps:get(encoding, St, undefined),
    Chunk = format_readable_chunk(Chunk0, ObjMode, Enc, EncOpt),
    Front = maps:get(buffer, St, []),
    Back = maps:get(buffer_back, St, []),
    case {maps:get(reading, St, false), maps:get(flowing, St, false), Front, Back} of
        {false, true, [], []} ->
            Out = encode_output_chunk(Chunk, St),
            ?EV:emit1(Obj, <<"data">>, Out),
            true;
        {Reading, Flowing, [], []} ->
            ?H:obj_state_put(readable_state, Obj, St#{buffer => [Chunk], buffer_back => []}),
            case Reading of
                true -> ok;
                false ->
                    case Flowing of
                        true -> drain_readable(Obj);
                        false -> ?EV:emit0(Obj, <<"readable">>)
                    end
            end,
            true;
        {Reading, Flowing, _, _} ->
            ?H:obj_state_put(readable_state, Obj, St#{buffer_back => [Chunk | Back]}),
            case Reading of
                true -> ok;
                false ->
                    case Flowing of
                        true -> drain_readable(Obj);
                        false -> ?EV:emit0(Obj, <<"readable">>)
                    end
            end,
            true
    end.

encode_output_chunk(Chunk, #{object_mode := true}) ->
    Chunk;
encode_output_chunk(Chunk, #{encoding := undefined}) ->
    Chunk;
encode_output_chunk(Chunk, #{encoding := Enc}) when is_binary(Enc) ->
    case Chunk of
        B when is_binary(B) -> B;
        _ -> ?H:decode_bytes(sunbeam_node_buffer:get_bytes(Chunk), Enc)
    end;
encode_output_chunk(Chunk, _) ->
    Chunk.

format_readable_chunk(Chunk, true, _StreamEnc, _ChunkEnc) ->
    Chunk;
format_readable_chunk(Chunk, false, undefined, ChunkEnc) when is_binary(Chunk) ->
    Enc = case ?H:is_nullish(ChunkEnc) of true -> <<"utf8">>; false -> ?H:to_bin(ChunkEnc) end,
    sunbeam_node_buffer:from_binary(?H:encode_bytes(Chunk, Enc));
format_readable_chunk(Chunk, false, undefined, _ChunkEnc) ->
    Chunk;
format_readable_chunk(Chunk, false, StreamEnc, _ChunkEnc) when is_binary(Chunk) ->
    case StreamEnc of
        <<"utf8">> -> Chunk;
        <<"utf-8">> -> Chunk;
        _ -> ?H:decode_bytes(Chunk, StreamEnc)
    end;
format_readable_chunk(Chunk, false, StreamEnc, _ChunkEnc) ->
    ?H:decode_bytes(sunbeam_node_buffer:get_bytes(Chunk), StreamEnc).

readable_pop_buf(St) ->
    case maps:get(buffer, St, []) of
        [H | T] ->
            {ok, H, St#{buffer => T}};
        [] ->
            case maps:get(buffer_back, St, []) of
                [] -> empty;
                Back ->
                    [H | T] = lists:reverse(Back),
                    {ok, H, St#{buffer => T, buffer_back => []}}
            end
    end.

readable_buf_empty(St) ->
    maps:get(buffer, St, []) =:= [] andalso maps:get(buffer_back, St, []) =:= [].

readable_read(Obj, _Size) ->
    maybe_trigger_read(Obj),
    St = ?H:obj_state_get(readable_state, Obj, #{}),
    case readable_pop_buf(St) of
        {ok, H, St2} ->
            ?H:obj_state_put(readable_state, Obj, St2),
            Out = encode_output_chunk(H, St2),
            case readable_buf_empty(St2) andalso maps:get(ended, St2, false) of
                true -> maybe_emit_end(Obj);
                false -> ok
            end,
            Out;
        empty ->
            maybe_emit_drain(Obj),
            case maps:get(ended, St, false) of
                true -> maybe_emit_end(Obj);
                false -> ok
            end,
            null
    end.

maybe_emit_drain(Obj) ->
    case ?H:obj_state_get(writable_state, Obj) of
        WSt = #{need_drain := true} ->
            ?H:obj_state_put(writable_state, Obj, WSt#{need_drain => false}),
            ?H:next_tick(fun() -> ?EV:emit(Obj, <<"drain">>, []) end);
        _ ->
            ok
    end.

readable_resume(Obj) ->
    St = ?H:obj_state_get(readable_state, Obj, #{}),
    ?H:obj_state_put(readable_state, Obj, St#{flowing => true, paused => false}),
    ?H:set(Obj, <<"readableFlowing">>, true),
    drain_readable(Obj).

drain_readable(Obj) ->
    maybe_trigger_read(Obj),
    St = ?H:obj_state_get(readable_state, Obj, #{}),
    case maps:get(flowing, St, false) of
        false -> ok;
        true ->
            case readable_pop_buf(St) of
                {ok, H, St2} ->
                    ?H:obj_state_put(readable_state, Obj, St2),
                    Out = encode_output_chunk(H, St2),
                    ?EV:emit1(Obj, <<"data">>, Out),
                    drain_readable(Obj);
                empty ->
                    case maps:get(ended, St, false) of
                        true -> maybe_emit_end(Obj);
                        false -> ok
                    end
            end
    end.

maybe_trigger_read(Obj) ->
    St = ?H:obj_state_get(readable_state, Obj, #{}),
    case maps:get(ended, St, false) orelse maps:get(reading, St, false) orelse (not readable_buf_empty(St)) of
        true -> ok;
        false ->
            case ?H:get(Obj, <<"_read">>) of
                ReadFn when element(1, ReadFn) =:= ts_fn; element(1, ReadFn) =:= ts_fast_fn ->
                    ?H:obj_state_put(readable_state, Obj, St#{reading => true}),
                    try
                        sunbeam_rt:call1(ReadFn, Obj, 16384)
                    after
                        St2 = ?H:obj_state_get(readable_state, Obj, #{}),
                        ?H:obj_state_put(readable_state, Obj, St2#{reading => false})
                    end;
                _ -> ok
            end
    end.

maybe_emit_end(Obj) ->
    St = ?H:obj_state_get(readable_state, Obj, #{}),
    case maps:get(end_emitted, St, false) of
        true -> ok;
        false ->
            ?H:obj_state_put(readable_state, Obj, St#{end_emitted => true}),
            ?H:set(Obj, <<"readableEnded">>, true),
            ?H:set(Obj, <<"readable">>, false),
            ?EV:emit(Obj, <<"end">>, []),
            ?EV:emit(Obj, <<"close">>, []),
            ok
    end.

make_stream_async_iterator(Stream) ->
    sunbeam_rt:escape_req_arena(),
    ActorPid = spawn(fun() ->
        stream_iter_actor_loop(queue:new(), queue:new(), false, none)
    end),
    OnData = ?H:fn(fun(_, A) ->
        Chunk = ?H:arg(A, 0),
        sunbeam_rt:maybe_escape_val(Chunk),
        sunbeam_gc:barrier(Chunk),
        ActorPid ! {data, Chunk},
        undefined
    end, <<"iterOnData">>),
    OnEnd = ?H:fn(fun(_, _) ->
        ActorPid ! ended,
        undefined
    end, <<"iterOnEnd">>),
    OnErr = ?H:fn(fun(_, A) ->
        Err = ?H:arg(A, 0),
        sunbeam_rt:maybe_escape_val(Err),
        sunbeam_gc:barrier(Err),
        ActorPid ! {err, Err},
        undefined
    end, <<"iterOnErr">>),
    ?H:call_method(Stream, <<"on">>, [<<"data">>, OnData]),
    ?H:call_method(Stream, <<"once">>, [<<"end">>, OnEnd]),
    ?H:call_method(Stream, <<"once">>, [<<"error">>, OnErr]),
    Iter = ?H:new_obj([
        {<<"next">>, ?H:fn(fun(_, _) ->
            case erlang:is_process_alive(ActorPid) of
                true ->
                    Prom = sunbeam_builtins:promise_new(),
                    sunbeam_gc:barrier(Prom),
                    ActorPid ! {next, Prom},
                    Prom;
                false ->
                    ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
            end
        end, <<"next">>)},
        {<<"return">>, ?H:fn(fun(_, _) ->
            ActorPid ! ended,
            ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
        end, <<"return">>)}
    ]),
    AsyncIterSym = sunbeam_builtins:well_known_symbol(async_iterator),
    ?H:set(Iter, AsyncIterSym, ?H:fn(fun(Self, _) -> Self end, <<"[Symbol.asyncIterator]">>)),
    Iter.

stream_iter_actor_loop(ChunksQ, WaitersQ, Ended, ErrState) ->
    sunbeam_gc:mark_quiescent({ChunksQ, WaitersQ, ErrState}),
    Timeout = case (Ended orelse ErrState =/= none) andalso queue:is_empty(ChunksQ) andalso queue:is_empty(WaitersQ) of
        true -> 500;
        false -> 300000
    end,
    receive
        {data, Chunk} ->
            case Ended orelse ErrState =/= none of
                true ->
                    stream_iter_actor_loop(ChunksQ, WaitersQ, Ended, ErrState);
                false ->
                    case queue:out(WaitersQ) of
                        {{value, Prom}, WaitersQ2} ->
                            Step = ?H:new_obj([{<<"value">>, Chunk}, {<<"done">>, false}]),
                            sunbeam_builtins:promise_resolve(Prom, Step),
                            stream_iter_actor_loop(ChunksQ, WaitersQ2, Ended, ErrState);
                        {empty, _} ->
                            stream_iter_actor_loop(queue:in(Chunk, ChunksQ), WaitersQ, Ended, ErrState)
                    end
            end;
        ended ->
            case ErrState of
                none ->
                    drain_waiters_done(WaitersQ),
                    stream_iter_actor_loop(ChunksQ, queue:new(), true, none);
                _ ->
                    stream_iter_actor_loop(ChunksQ, WaitersQ, true, ErrState)
            end;
        {err, Err} ->
            case Ended orelse ErrState =/= none of
                true ->
                    stream_iter_actor_loop(ChunksQ, WaitersQ, Ended, ErrState);
                false ->
                    drain_waiters_err(WaitersQ, Err),
                    stream_iter_actor_loop(ChunksQ, queue:new(), true, {error, Err})
            end;
        {next, Prom} ->
            case queue:out(ChunksQ) of
                {{value, Chunk}, ChunksQ2} ->
                    Step = ?H:new_obj([{<<"value">>, Chunk}, {<<"done">>, false}]),
                    sunbeam_builtins:promise_resolve(Prom, Step),
                    stream_iter_actor_loop(ChunksQ2, WaitersQ, Ended, ErrState);
                {empty, _} ->
                    case ErrState of
                        {error, E} ->
                            sunbeam_builtins:promise_reject(Prom, E),
                            stream_iter_actor_loop(ChunksQ, WaitersQ, true, none);
                        none ->
                            case Ended of
                                true ->
                                    Step = ?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]),
                                    sunbeam_builtins:promise_resolve(Prom, Step),
                                    stream_iter_actor_loop(ChunksQ, WaitersQ, true, none);
                                false ->
                                    stream_iter_actor_loop(ChunksQ, queue:in(Prom, WaitersQ), false, none)
                            end
                    end
            end
    after Timeout ->
        drain_waiters_done(WaitersQ),
        ok
    end.

%%====================================================================
%% Writable Stream
%%====================================================================

init_writable_state(Obj, Opts) ->
    ?EV:init_emitter(Obj),
    ObjectMode = case ?H:is_nullish(Opts) of
        true -> false;
        false -> ?H:to_bool(?H:get(Opts, <<"objectMode">>, false))
    end,
    Hwm = case ?H:is_nullish(Opts) of
        true -> 16384;
        false ->
            case ?H:get(Opts, <<"writableHighWaterMark">>) of
                undefined -> ?H:to_int(?H:get(Opts, <<"highWaterMark">>), 16384);
                WH -> ?H:to_int(WH, 16384)
            end
    end,
    ?H:obj_state_put(writable_state, Obj, #{
        ended => false,
        finished => false,
        destroyed => false,
        object_mode => ObjectMode,
        encoding => <<"utf8">>,
        hwm => Hwm,
        need_drain => false
    }),
    ?H:set_props(Obj, [
        {<<"writable">>, true},
        {<<"writableEnded">>, false},
        {<<"writableFinished">>, false},
        {<<"destroyed">>, false},
        {<<"_writableState">>, ?H:new_obj([
            {<<"finished">>, false},
            {<<"errorEmitted">>, false},
            {<<"length">>, 0},
            {<<"needDrain">>, false},
            {<<"objectMode">>, ObjectMode}
        ])}
    ]),
    case ?H:is_nullish(Opts) of
        false ->
            case ?H:get(Opts, <<"write">>) of
                WFn when element(1, WFn) =:= ts_fn; element(1, WFn) =:= ts_fast_fn -> ?H:set(Obj, <<"_write">>, WFn);
                _ -> ok
            end,
            case ?H:get(Opts, <<"final">>) of
                FFn when element(1, FFn) =:= ts_fn; element(1, FFn) =:= ts_fast_fn -> ?H:set(Obj, <<"_final">>, FFn);
                _ -> ok
            end;
        true -> ok
    end,
    Obj.

writable_ctor() ->
    case ?H:state_get(ctor_writable) of
        undefined ->
            Base = stream_base_ctor(),
            Ctor = ?H:ctor(<<"Writable">>, fun(This, Args) ->
                init_writable_state(This, ?H:arg(Args, 0))
            end, Base),
            install_writable_methods(Ctor),
            ?H:state_put(ctor_writable, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

install_writable_methods(Ctor) ->
    ?H:method(Ctor, <<"write">>, fun(This, Args) ->
        writable_write(This, Args)
    end),
    ?H:method(Ctor, <<"end">>, fun(This, Args) ->
        writable_end(This, Args)
    end),
    ?H:method(Ctor, <<"cork">>, fun(_This, _Args) -> undefined end),
    ?H:method(Ctor, <<"uncork">>, fun(_This, _Args) -> undefined end),
    ?H:method(Ctor, <<"setDefaultEncoding">>, fun(This, Args) ->
        St = ?H:obj_state_get(writable_state, This, #{}),
        ?H:obj_state_put(writable_state, This, St#{encoding => ?H:to_bin(?H:arg(Args, 0, <<"utf8">>))}),
        This
    end),
    ?H:method(Ctor, <<"destroy">>, fun(This, Args) ->
        Err = ?H:arg(Args, 0),
        St = ?H:obj_state_get(writable_state, This, #{}),
        ?H:obj_state_put(writable_state, This, St#{destroyed => true, ended => true}),
        ?H:set(This, <<"destroyed">>, true),
        ?H:set(This, <<"writable">>, false),
        case ?H:is_nullish(Err) of
            false -> ?EV:emit(This, <<"error">>, [Err]);
            true -> ok
        end,
        ?EV:emit(This, <<"close">>, []),
        This
    end),
    ok.

writable_write(Obj, Args) ->
    {Chunk0, Enc, Cb} = case Args of
        [C0] -> {C0, <<"utf8">>, undefined};
        [C0, A1] ->
            case ?H:is_callable(A1) of
                true -> {C0, <<"utf8">>, A1};
                false ->
                    E = case ?H:is_nullish(A1) of true -> <<"utf8">>; false -> ?H:to_bin(A1) end,
                    {C0, E, undefined}
            end;
        [C0, A1, A2 | _] ->
            case ?H:is_callable(A1) of
                true -> {C0, <<"utf8">>, A1};
                false ->
                    E = case ?H:is_nullish(A1) of true -> <<"utf8">>; false -> ?H:to_bin(A1) end,
                    {C0, E, A2}
            end;
        [] -> {undefined, <<"utf8">>, undefined}
    end,
    St = ?H:obj_state_get(writable_state, Obj, #{}),
    ObjMode = maps:get(object_mode, St, false),
    Chunk = case ObjMode of
        true -> Chunk0;
        false ->
            case is_binary(Chunk0) of
                true -> sunbeam_node_buffer:from_binary(?H:encode_bytes(Chunk0, Enc));
                false -> Chunk0
            end
    end,
    DoneCb = case ?H:is_callable(Cb) of
        false ->
            get_cached_write_done(Obj);
        true ->
            ?H:fn(fun(_, CbArgs) ->
                Err = ?H:arg(CbArgs, 0),
                case ?H:is_nullish(Err) of
                    false -> ?EV:emit1(Obj, <<"error">>, Err);
                    true -> ok
                end,
                ?H:call(Cb, Obj, CbArgs),
                undefined
            end, <<"writeDone">>)
    end,
    case ?H:get(Obj, <<"_write">>) of
        WFn when element(1, WFn) =:= ts_fn; element(1, WFn) =:= ts_fast_fn ->
            sunbeam_rt:call3(WFn, Obj, Chunk, Enc, DoneCb);
        _ ->
            sunbeam_rt:call1(DoneCb, Obj, null)
    end,
    Hwm = maps:get(hwm, St, 16384),
    case Hwm =< 0 of
        true ->
            StAfter = ?H:obj_state_get(writable_state, Obj, St),
            ?H:obj_state_put(writable_state, Obj, StAfter#{need_drain => true}),
            false;
        false ->
            true
    end.

get_cached_write_done({_, {lref, _, _}} = Obj) ->
    make_write_done_fn(Obj);
get_cached_write_done(Obj) ->
    case erlang:get({stream_write_done, Obj}) of
        undefined ->
            Fn = make_write_done_fn(Obj),
            case Fn of
                {ts_fn, {lref, _, _}} -> Fn;
                _ ->
                    erlang:put({stream_write_done, Obj}, Fn),
                    Fn
            end;
        Cached ->
            Cached
    end.

make_write_done_fn(Obj) ->
    ?H:fn(fun(_, CbArgs) ->
        case CbArgs of
            [] -> ok;
            [null | _] -> ok;
            [undefined | _] -> ok;
            [Err | _] -> ?EV:emit1(Obj, <<"error">>, Err)
        end,
        undefined
    end, <<"writeDone">>).

get_cached_transform_done({_, {lref, _, _}} = Obj) ->
    make_transform_done_fn(Obj);
get_cached_transform_done(Obj) ->
    case erlang:get({stream_xform_done, Obj}) of
        undefined ->
            Fn = make_transform_done_fn(Obj),
            case Fn of
                {ts_fn, {lref, _, _}} -> Fn;
                _ ->
                    erlang:put({stream_xform_done, Obj}, Fn),
                    Fn
            end;
        Cached ->
            Cached
    end.

make_transform_done_fn(Obj) ->
    ?H:fn(fun(_, DArgs) ->
        case DArgs of
            [] -> ok;
            [Err] ->
                case ?H:is_nullish(Err) of
                    false -> ?EV:emit1(Obj, <<"error">>, Err);
                    true -> ok
                end;
            [Err, Data | _] ->
                case Data of
                    undefined -> ok;
                    _ -> readable_push(Obj, Data, undefined)
                end,
                case ?H:is_nullish(Err) of
                    false -> ?EV:emit1(Obj, <<"error">>, Err);
                    true -> ok
                end
        end,
        undefined
    end, <<"transformDone">>).

writable_end(Obj, Args) ->
    {Chunk, Enc, Cb} = case Args of
        [] -> {undefined, <<"utf8">>, undefined};
        [A0] ->
            case ?H:is_callable(A0) of
                true -> {undefined, <<"utf8">>, A0};
                false -> {A0, <<"utf8">>, undefined}
            end;
        [A0, A1] ->
            case ?H:is_callable(A1) of
                true -> {A0, <<"utf8">>, A1};
                false -> {A0, ?H:to_bin(A1), undefined}
            end;
        [A0, A1, A2 | _] ->
            {A0, ?H:to_bin(A1), A2}
    end,
    case Chunk of
        undefined -> ok;
        null -> ok;
        _ -> writable_write(Obj, [Chunk, Enc])
    end,
    St = ?H:obj_state_get(writable_state, Obj, #{}),
    ?H:obj_state_put(writable_state, Obj, St#{ended => true}),
    ?H:set(Obj, <<"writableEnded">>, true),
    Finish = fun() ->
        St2 = ?H:obj_state_get(writable_state, Obj, #{}),
        ?H:obj_state_put(writable_state, Obj, St2#{finished => true}),
        ?H:set(Obj, <<"writableFinished">>, true),
        ?H:set(Obj, <<"writable">>, false),
        case ?H:get(Obj, <<"_writableState">>) of
            {ts_obj, _} = WS -> ?H:set(WS, <<"finished">>, true);
            _ -> ok
        end,
        case ?H:is_callable(Cb) of
            true -> ?H:call(Cb, Obj, []);
            false -> ok
        end,
        ?EV:emit(Obj, <<"finish">>, []),
        ?EV:emit(Obj, <<"close">>, [])
    end,
    case ?H:get(Obj, <<"_final">>) of
        FFn when element(1, FFn) =:= ts_fn; element(1, FFn) =:= ts_fast_fn ->
            ?H:call(FFn, Obj, [?H:fn(fun(_, A) ->
                Err = ?H:arg(A, 0),
                case ?H:is_nullish(Err) of
                    false -> ?EV:emit(Obj, <<"error">>, [Err]);
                    true -> Finish()
                end,
                undefined
            end, <<"finalDone">>)]);
        _ ->
            Finish()
    end,
    Obj.

%%====================================================================
%% Duplex, Transform, PassThrough
%%====================================================================

duplex_ctor() ->
    case ?H:state_get(ctor_duplex) of
        undefined ->
            Readable = readable_ctor(),
            Ctor = ?H:ctor(<<"Duplex">>, fun(This, Args) ->
                Opts = ?H:arg(Args, 0),
                init_readable_state(This, Opts),
                init_writable_state(This, Opts),
                This
            end, Readable),
            install_writable_methods(Ctor),
            ?H:state_put(ctor_duplex, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

transform_ctor() ->
    case ?H:state_get(ctor_transform) of
        undefined ->
            Duplex = duplex_ctor(),
            Ctor = ?H:ctor(<<"Transform">>, fun(This, Args) ->
                Opts = ?H:arg(Args, 0),
                init_readable_state(This, Opts),
                init_writable_state(This, Opts),
                case ?H:is_nullish(Opts) of
                    false ->
                        case ?H:get(Opts, <<"transform">>) of
                            TFn when element(1, TFn) =:= ts_fn; element(1, TFn) =:= ts_fast_fn -> ?H:set(This, <<"_transform">>, TFn);
                            _ -> ok
                        end,
                        case ?H:get(Opts, <<"flush">>) of
                            FlFn when element(1, FlFn) =:= ts_fn; element(1, FlFn) =:= ts_fast_fn -> ?H:set(This, <<"_flush">>, FlFn);
                            _ -> ok
                        end;
                    true -> ok
                end,
                This
            end, Duplex),
            ?H:method(Ctor, <<"_write">>, fun(Self, WArgs) ->
                {Chunk, Enc, Cb} = case WArgs of
                    [C, E, K | _] -> {C, E, K};
                    [C, E] -> {C, E, undefined};
                    [C] -> {C, <<"utf8">>, undefined};
                    [] -> {undefined, <<"utf8">>, undefined}
                end,
                DefaultDone = erlang:get({stream_write_done, Self}),
                Done = case Cb =:= DefaultDone orelse not ?H:is_callable(Cb) of
                    true ->
                        get_cached_transform_done(Self);
                    false ->
                        ?H:fn(fun(_, DArgs) ->
                            Err = ?H:arg(DArgs, 0),
                            Data = ?H:arg(DArgs, 1),
                            case Data of
                                undefined -> ok;
                                _ -> readable_push(Self, Data, undefined)
                            end,
                            sunbeam_rt:call1(Cb, Self, Err),
                            undefined
                        end, <<"transformDone">>)
                end,
                case ?H:get(Self, <<"_transform">>) of
                    TFn2 when element(1, TFn2) =:= ts_fn; element(1, TFn2) =:= ts_fast_fn ->
                        sunbeam_rt:call3(TFn2, Self, Chunk, Enc, Done);
                    _ ->
                        sunbeam_rt:call2(Done, Self, null, Chunk)
                end,
                undefined
            end),
            ?H:method(Ctor, <<"_final">>, fun(Self, FArgs) ->
                Cb = ?H:arg(FArgs, 0),
                FlushDone = ?H:fn(fun(_, DArgs) ->
                    Err = ?H:arg(DArgs, 0),
                    Data = ?H:arg(DArgs, 1),
                    case Data of
                        undefined -> ok;
                        _ -> readable_push(Self, Data, undefined)
                    end,
                    readable_push(Self, null, undefined),
                    case ?H:is_callable(Cb) of
                        true -> ?H:call(Cb, Self, [Err]);
                        false -> ok
                    end,
                    undefined
                end, <<"flushDone">>),
                case ?H:get(Self, <<"_flush">>) of
                    FlFn2 when element(1, FlFn2) =:= ts_fn; element(1, FlFn2) =:= ts_fast_fn ->
                        ?H:call(FlFn2, Self, [FlushDone]);
                    _ ->
                        ?H:call(FlushDone, Self, [null])
                end,
                undefined
            end),
            ?H:state_put(ctor_transform, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

passthrough_ctor() ->
    case ?H:state_get(ctor_passthrough) of
        undefined ->
            Transform = transform_ctor(),
            Ctor = ?H:ctor(<<"PassThrough">>, fun(This, Args) ->
                Opts = ?H:arg(Args, 0),
                init_readable_state(This, Opts),
                init_writable_state(This, Opts),
                This
            end, Transform),
            ?H:method(Ctor, <<"_write">>, fun(Self, WArgs) ->
                {Chunk, Cb} = case WArgs of
                    [C, _E, K | _] -> {C, K};
                    [C | _] -> {C, undefined};
                    [] -> {undefined, undefined}
                end,
                readable_push(Self, Chunk, undefined),
                DefaultDone = erlang:get({stream_write_done, Self}),
                case Cb =:= DefaultDone orelse not ?H:is_callable(Cb) of
                    true -> ok;
                    false -> sunbeam_rt:call1(Cb, Self, null)
                end,
                undefined
            end),
            ?H:method(Ctor, <<"_transform">>, fun(_Self, A) ->
                Chunk = ?H:arg(A, 0),
                Cb = ?H:arg(A, 2),
                sunbeam_rt:call2(Cb, undefined, null, Chunk),
                undefined
            end),
            ?H:state_put(ctor_passthrough, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

%%====================================================================
%% Erlang Factory Helpers (used by fs, zlib, http, child_process, process)
%%====================================================================

new_readable(OptsMap) when is_map(OptsMap) ->
    ObjMode = maps:get(object_mode, OptsMap, false),
    OptsObj = ?H:new_obj([{<<"objectMode">>, ObjMode}]),
    Stream = ?H:construct(readable_ctor(), [OptsObj]),
    case maps:get(read, OptsMap, undefined) of
        ReadFun when is_function(ReadFun, 1) ->
            ?H:set(Stream, <<"_read">>, ?H:fn(fun(Self, _) -> ReadFun(Self), undefined end, <<"_read">>));
        _ -> ok
    end,
    case maps:get(chunks, OptsMap, undefined) of
        Chunks when is_list(Chunks) ->
            lists:foreach(fun(C) -> readable_push(Stream, C, undefined) end, Chunks),
            readable_push(Stream, null, undefined);
        _ -> ok
    end,
    Stream.

new_writable(OptsMap) when is_map(OptsMap) ->
    ObjMode = maps:get(object_mode, OptsMap, false),
    OptsObj = ?H:new_obj([{<<"objectMode">>, ObjMode}]),
    Stream = ?H:construct(writable_ctor(), [OptsObj]),
    case maps:get(write, OptsMap, undefined) of
        WriteFun when is_function(WriteFun, 3) ->
            ?H:set(Stream, <<"_write">>, ?H:fn(fun(_Self, A) ->
                WriteFun(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2)),
                undefined
            end, <<"_write">>, 3));
        _ -> ok
    end,
    case maps:get(final, OptsMap, undefined) of
        FinalFun when is_function(FinalFun, 1) ->
            ?H:set(Stream, <<"_final">>, ?H:fn(fun(_Self, A) ->
                FinalFun(?H:arg(A, 0)),
                undefined
            end, <<"_final">>, 1));
        _ -> ok
    end,
    Stream.

new_transform(OptsMap) when is_map(OptsMap) ->
    ObjMode = maps:get(object_mode, OptsMap, false),
    OptsObj = ?H:new_obj([{<<"objectMode">>, ObjMode}]),
    Stream = ?H:construct(transform_ctor(), [OptsObj]),
    case maps:get(transform, OptsMap, undefined) of
        TransFun when is_function(TransFun, 3) ->
            ?H:set(Stream, <<"_transform">>, ?H:fn(fun(Self, A) ->
                TransFun(Self, ?H:arg(A, 0), ?H:arg(A, 2)),
                undefined
            end, <<"_transform">>, 3));
        _ -> ok
    end,
    case maps:get(flush, OptsMap, undefined) of
        FlushFun when is_function(FlushFun, 2) ->
            ?H:set(Stream, <<"_flush">>, ?H:fn(fun(Self, A) ->
                FlushFun(Self, ?H:arg(A, 0)),
                undefined
            end, <<"_flush">>, 1));
        _ -> ok
    end,
    Stream.

%%====================================================================
%% pipeline, finished, addAbortSignal
%%====================================================================

pipeline_cb_fn() ->
    ?H:fn(fun(_This, Args) ->
        case lists:reverse(Args) of
            [Cb | RevStreams] when element(1, Cb) =:= ts_fn; element(1, Cb) =:= ts_fast_fn ->
                Streams = flatten_stream_args(lists:reverse(RevStreams)),
                run_pipeline(Streams, fun(Err) ->
                    ?H:call(Cb, undefined, [Err])
                end);
            _ ->
                Streams = flatten_stream_args(Args),
                run_pipeline(Streams, fun(_) -> ok end)
        end
    end, <<"pipeline">>, 2).

pipeline_promise_fn() ->
    ?H:fn(fun(_This, Args) ->
        Streams = flatten_stream_args(Args),
        {Prom, Resolve, Reject} = ?H:make_deferred(),
        run_pipeline(Streams, fun(Err) ->
            case ?H:is_nullish(Err) of
                true -> Resolve(undefined);
                false -> Reject(Err)
            end
        end),
        Prom
    end, <<"pipeline">>, 2).

flatten_stream_args([{ts_arr, _} = Arr]) -> ?H:arr_to_list(Arr);
flatten_stream_args(List) -> List.

run_pipeline([], DoneFun) ->
    DoneFun(null),
    undefined;
run_pipeline([Single], DoneFun) ->
    watch_finished(Single, DoneFun),
    Single;
run_pipeline([First | Rest], DoneFun) ->
    SettledRef = ?H:state_new(false),
    All = [First | Rest],
    Finish = fun(Err) ->
        case ?H:state_get(SettledRef, false) of
            true -> ok;
            false ->
                ?H:state_put(SettledRef, true),
                FinalErr = case ?H:is_nullish(Err) of
                    false -> Err;
                    true ->
                        %% Check for premature close: any stream in pipeline still readable & not ended
                        HasUnended = lists:any(fun(S) ->
                            ?H:get(S, <<"readable">>) =:= true andalso ?H:get(S, <<"readableEnded">>) =/= true
                        end, All),
                        case HasUnended of
                            true ->
                                E = ?H:make_error(<<"Error">>, <<"Premature close">>),
                                ?H:set(E, <<"code">>, <<"ERR_STREAM_PREMATURE_CLOSE">>),
                                E;
                            false ->
                                null
                        end
                end,
                case ?H:is_nullish(FinalErr) of
                    false ->
                        lists:foreach(fun(S) ->
                            case ?H:is_callable(?H:get(S, <<"destroy">>)) andalso ?H:get(S, <<"destroyed">>) =/= true of
                                true -> ?H:call_method(S, <<"destroy">>, []);
                                false -> ok
                            end
                        end, All);
                    true -> ok
                end,
                DoneFun(FinalErr)
        end
    end,
    lists:foreach(fun(S) ->
        ?H:call_method(S, <<"once">>, [<<"error">>, ?H:fn(fun(_, A) ->
            Finish(?H:arg(A, 0)),
            undefined
        end, <<"pipeErr">>)])
    end, All),
    Last = pipe_chain(First, Rest),
    watch_finished(Last, Finish),
    Last.

pipe_chain(Src, []) -> Src;
pipe_chain(Src, [Next | Rest]) ->
    Last = pipe_chain(Next, Rest),
    ?H:call_method(Src, <<"pipe">>, [Next]),
    Last.

assert_valid_stream(Stream) ->
    Valid = (not ?H:is_nullish(Stream)) andalso (
        ?H:is_callable(?H:get(Stream, <<"on">>)) orelse
        ?H:is_callable(?H:get(Stream, <<"pipe">>)) orelse
        ?H:is_callable(?H:get(Stream, <<"getReader">>)) orelse
        ?H:is_callable(?H:get(Stream, <<"getWriter">>)) orelse
        is_boolean(?H:get(Stream, <<"readable">>)) orelse
        is_boolean(?H:get(Stream, <<"writable">>))
    ),
    case Valid of
        true -> ok;
        false ->
            Err = ?H:make_error(<<"TypeError">>, <<"The \"stream\" argument must be an instance of Stream or ReadableStream or WritableStream.">>),
            ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_TYPE">>),
            sunbeam_rt:throw_js(Err)
    end.

finished_cb_fn() ->
    ?H:fn(fun(_This, Args) ->
        Stream = ?H:arg(Args, 0),
        assert_valid_stream(Stream),
        Cb = case ?H:is_callable(?H:arg(Args, 1)) of
            true -> ?H:arg(Args, 1);
            false -> ?H:arg(Args, 2)
        end,
        watch_finished(Stream, fun(Err) ->
            case ?H:is_callable(Cb) of
                true -> ?H:call(Cb, undefined, [Err]);
                false -> ok
            end
        end),
        ?H:fn(fun(_, _) -> undefined end, <<"cleanup">>)
    end, <<"finished">>, 2).

finished_promise_fn() ->
    ?H:fn(fun(_This, Args) ->
        Stream = ?H:arg(Args, 0),
        assert_valid_stream(Stream),
        {Prom, Resolve, Reject} = ?H:make_deferred(),
        watch_finished(Stream, fun(Err) ->
            case ?H:is_nullish(Err) of
                true -> Resolve(undefined);
                false -> Reject(Err)
            end
        end),
        Prom
    end, <<"finished">>, 1).

watch_finished(Stream, DoneFun) ->
    AlreadyEnded = (?H:get(Stream, <<"writableFinished">>) =:= true)
        orelse (?H:get(Stream, <<"readableEnded">>) =:= true),
    case AlreadyEnded of
        true ->
            ?H:next_tick(fun() -> DoneFun(null) end);
        false ->
            SettledRef = ?H:state_new(false),
            Fire = fun(Err) ->
                case ?H:state_get(SettledRef, false) of
                    true -> ok;
                    false ->
                        ?H:state_put(SettledRef, true),
                        DoneFun(Err)
                end
            end,
            ?H:call_method(Stream, <<"once">>, [<<"finish">>, ?H:fn(fun(_, _) -> Fire(null), undefined end, <<"onFin">>)]),
            ?H:call_method(Stream, <<"once">>, [<<"end">>, ?H:fn(fun(_, _) -> Fire(null), undefined end, <<"onEnd">>)]),
            ?H:call_method(Stream, <<"once">>, [<<"close">>, ?H:fn(fun(_, _) -> Fire(null), undefined end, <<"onClose">>)]),
            ?H:call_method(Stream, <<"once">>, [<<"error">>, ?H:fn(fun(_, A) -> Fire(?H:arg(A, 0)), undefined end, <<"onErr">>)])
    end.

add_abort_signal_fn() ->
    ?H:fn(fun(_This, Args) ->
        Signal = ?H:arg(Args, 0),
        Stream = ?H:arg(Args, 1),
        OnAbort = fun() ->
            Reason = ?H:get(Signal, <<"reason">>, ?H:make_error(<<"AbortError">>, <<"The operation was aborted">>)),
            case ?H:is_callable(?H:get(Stream, <<"destroy">>)) of
                true -> ?H:call_method(Stream, <<"destroy">>, [Reason]);
                false -> ok
            end
        end,
        case ?H:get(Signal, <<"aborted">>) of
            true -> OnAbort();
            _ ->
                ?H:call_method(Signal, <<"addEventListener">>, [
                    <<"abort">>,
                    ?H:fn(fun(_, _) -> OnAbort(), undefined end, <<"onAbort">>)
                ])
        end,
        Stream
    end, <<"addAbortSignal">>, 2).

%%====================================================================
%% stream/consumers
%%====================================================================

collect_stream_bytes(Stream) ->
    {Prom, Resolve, Reject} = ?H:make_deferred(),
    ChunksRef = ?H:state_new([]),
    case ?H:is_callable(?H:get(Stream, <<"on">>)) of
        true ->
            ?H:call_method(Stream, <<"on">>, [<<"data">>, ?H:fn(fun(_, A) ->
                Bin = ?H:to_bytes(?H:arg(A, 0)),
                ?H:state_put(ChunksRef, [Bin | ?H:state_get(ChunksRef, [])]),
                undefined
            end, <<"consData">>)]),
            ?H:call_method(Stream, <<"once">>, [<<"end">>, ?H:fn(fun(_, _) ->
                All = iolist_to_binary(lists:reverse(?H:state_get(ChunksRef, []))),
                ?H:state_del(ChunksRef),
                Resolve(All),
                undefined
            end, <<"consEnd">>)]),
            ?H:call_method(Stream, <<"once">>, [<<"error">>, ?H:fn(fun(_, A) ->
                ?H:state_del(ChunksRef),
                Reject(?H:arg(A, 0)),
                undefined
            end, <<"consErr">>)]);
        false ->
            %% Web ReadableStream
            case ?H:is_callable(?H:get(Stream, <<"getReader">>)) of
                true ->
                    Reader = ?H:call_method(Stream, <<"getReader">>, []),
                    sunbeam_rt:async_spawn(fun() ->
                        try
                            Bin = read_web_stream_all(Reader, []),
                            Resolve(Bin)
                        catch
                            throw:{ts_throw, E} -> Reject(E)
                        end
                    end);
                false ->
                    Resolve(?H:to_bytes(Stream))
            end
    end,
    Prom.

read_web_stream_all(Reader, Acc) ->
    Step = sunbeam_rt:await(?H:call_method(Reader, <<"read">>, [])),
    case ?H:get(Step, <<"done">>) of
        true -> iolist_to_binary(lists:reverse(Acc));
        _ ->
            Val = ?H:get(Step, <<"value">>),
            read_web_stream_all(Reader, [?H:to_bytes(Val) | Acc])
    end.

consumer_buffer_fn() ->
    ?H:async_fn(fun(_, Args) ->
        Bin = sunbeam_rt:await(collect_stream_bytes(?H:arg(Args, 0))),
        sunbeam_node_buffer:from_binary(Bin)
    end, <<"buffer">>, 1).

consumer_text_fn() ->
    ?H:async_fn(fun(_, Args) ->
        Bin = sunbeam_rt:await(collect_stream_bytes(?H:arg(Args, 0))),
        ?H:decode_bytes(Bin, <<"utf8">>)
    end, <<"text">>, 1).

consumer_json_fn() ->
    ?H:async_fn(fun(_, Args) ->
        Bin = sunbeam_rt:await(collect_stream_bytes(?H:arg(Args, 0))),
        Str = ?H:decode_bytes(Bin, <<"utf8">>),
        JSON = sunbeam_rt:get_global(<<"JSON">>),
        ?H:call_method(JSON, <<"parse">>, [Str])
    end, <<"json">>, 1).

consumer_array_buffer_fn() ->
    ?H:async_fn(fun(_, Args) ->
        Bin = sunbeam_rt:await(collect_stream_bytes(?H:arg(Args, 0))),
        sunbeam_builtins:buf_new(Bin, array_buffer)
    end, <<"arrayBuffer">>, 1).

consumer_blob_fn() ->
    ?H:async_fn(fun(_, Args) ->
        Bin = sunbeam_rt:await(collect_stream_bytes(?H:arg(Args, 0))),
        ?H:construct(sunbeam_node_buffer:blob_ctor(), [?H:list_to_arr([sunbeam_node_buffer:from_binary(Bin)])])
    end, <<"blob">>, 1).

%%====================================================================
%% Web Streams: ReadableStream, WritableStream, TransformStream
%%====================================================================

readable_stream_ctor() ->
    case ?H:state_get(ctor_web_readable_stream) of
        undefined ->
            Ctor = ?H:ctor(<<"ReadableStream">>, fun(This, Args) ->
                Src = ?H:arg(Args, 0),
                HasPull = not ?H:is_nullish(Src) andalso ?H:is_callable(?H:get(Src, <<"pull">>)),
                ActorPid = case HasPull of
                    true ->
                        ?H:flush_arena_node_state(),
                        sunbeam_rt:maybe_escape_val(Src),
                        sunbeam_gc:barrier(Src),
                        spawn(fun() ->
                            rs_actor_loop(queue:new(), queue:new(), false, none, Src, undefined)
                        end);
                    false ->
                        spawn(fun() ->
                            rs_actor_loop(queue:new(), queue:new(), false, none, undefined, undefined)
                        end)
                end,
                ?H:obj_state_put(ws_read_ref, This, ActorPid),
                ?H:set(This, <<"locked">>, false),
                Controller = make_rs_controller(ActorPid),
                case HasPull of
                    true ->
                        sunbeam_rt:maybe_escape_val(Controller),
                        sunbeam_gc:barrier(Controller),
                        ActorPid ! {set_ctrl, Controller};
                    false ->
                        ok
                end,
                case ?H:is_nullish(Src) of
                    false ->
                        case ?H:get(Src, <<"start">>) of
                            StartFn when element(1, StartFn) =:= ts_fn; element(1, StartFn) =:= ts_fast_fn ->
                                ?H:call(StartFn, Src, [Controller]);
                            _ -> ok
                        end;
                    true -> ok
                end,
                This
            end, undefined),
            ?H:method(Ctor, <<"getReader">>, fun(This, _Args) ->
                ActorPid = ?H:obj_state_get(ws_read_ref, This),
                ?H:set(This, <<"locked">>, true),
                ?H:new_obj([
                    {<<"read">>, ?H:fn(fun(_, _) -> rs_actor_read(ActorPid) end, <<"read">>)},
                    {<<"releaseLock">>, ?H:fn(fun(_, _) ->
                        ?H:set(This, <<"locked">>, false),
                        undefined
                    end, <<"releaseLock">>)},
                    {<<"cancel">>, ?H:fn(fun(_, _) ->
                        ActorPid ! close,
                        ?H:resolved_promise(undefined)
                    end, <<"cancel">>)}
                ])
            end),
            ?H:method(Ctor, <<"cancel">>, fun(This, _Args) ->
                ActorPid = ?H:obj_state_get(ws_read_ref, This),
                ActorPid ! close,
                ?H:resolved_promise(undefined)
            end),
            ?H:method(Ctor, <<"pipeTo">>, fun(This, Args) ->
                Dest = ?H:arg(Args, 0),
                sunbeam_rt:async_spawn(fun() ->
                    Reader = ?H:call_method(This, <<"getReader">>, []),
                    Writer = ?H:call_method(Dest, <<"getWriter">>, []),
                    pipe_web_loop(Reader, Writer),
                    sunbeam_rt:await(?H:call_method(Writer, <<"close">>, [])),
                    undefined
                end)
            end),
            ?H:method(Ctor, <<"pipeThrough">>, fun(This, Args) ->
                Trans = ?H:arg(Args, 0),
                W = ?H:get(Trans, <<"writable">>),
                R = ?H:get(Trans, <<"readable">>),
                _ = ?H:call_method(This, <<"pipeTo">>, [W]),
                R
            end),
            ?H:method(Ctor, <<"tee">>, fun(This, _Args) ->
                tee_readable_stream(This)
            end),
            ?H:static_method(Ctor, <<"from">>, fun(_Self, Args) ->
                readable_stream_from(?H:arg(Args, 0))
            end),
            AsyncIterSym = sunbeam_builtins:well_known_symbol(async_iterator),
            ?H:method(Ctor, AsyncIterSym, fun(This, _Args) ->
                Reader = ?H:call_method(This, <<"getReader">>, []),
                Iter = ?H:new_obj([
                    {<<"next">>, ?H:fn(fun(_, _) ->
                        ?H:call_method(Reader, <<"read">>, [])
                    end, <<"next">>, 0)},
                    {<<"return">>, ?H:fn(fun(_, _) ->
                        _ = ?H:call_method(Reader, <<"cancel">>, []),
                        ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
                    end, <<"return">>, 0)}
                ]),
                ?H:set(Iter, AsyncIterSym, ?H:fn(fun(Self, _) -> Self end, <<"[Symbol.asyncIterator]">>, 0)),
                Iter
            end),
            ?H:state_put(ctor_web_readable_stream, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

%% Actor-backed concurrent-safe live ReadableStream for streaming fetch() / SSE.
%% Returns {StreamObj, PushFun, CloseFun, ErrorFun}.
new_push_readable_stream(OnCancelFun) ->
    Ctor = readable_stream_ctor(),
    Proto = ?H:get(Ctor, <<"prototype">>),
    StreamObj = ?H:new_obj_proto(Proto, [{<<"locked">>, false}]),
    sunbeam_gc:barrier(OnCancelFun),
    ActorPid = spawn(fun() ->
        push_rs_actor_loop(queue:new(), queue:new(), false, undefined, OnCancelFun)
    end),
    ?H:set(StreamObj, <<"getReader">>, ?H:fn(fun(This, _Args) ->
        ?H:set(This, <<"locked">>, true),
        ?H:new_obj([
            {<<"read">>, ?H:fn(fun(_, _) ->
                case erlang:is_process_alive(ActorPid) of
                    true ->
                        Prom = sunbeam_builtins:promise_new(),
                        sunbeam_gc:barrier(Prom),
                        ActorPid ! {read, Prom},
                        Prom;
                    false ->
                        ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
                end
            end, <<"read">>, 0)},
            {<<"releaseLock">>, ?H:fn(fun(_, _) ->
                ?H:set(This, <<"locked">>, false),
                undefined
            end, <<"releaseLock">>, 0)},
            {<<"cancel">>, ?H:fn(fun(_, _) ->
                ActorPid ! cancel,
                ?H:resolved_promise(undefined)
            end, <<"cancel">>, 0)}
        ])
    end, <<"getReader">>, 0)),
    ?H:set(StreamObj, <<"cancel">>, ?H:fn(fun(_, _) ->
        ActorPid ! cancel,
        ?H:resolved_promise(undefined)
    end, <<"cancel">>, 0)),
    PushFun = fun(Chunk) -> sunbeam_rt:maybe_escape_val(Chunk), sunbeam_gc:barrier(Chunk), ActorPid ! {enqueue, Chunk}, ok end,
    CloseFun = fun() -> ActorPid ! close, ok end,
    ErrorFun = fun(Err) -> sunbeam_rt:maybe_escape_val(Err), sunbeam_gc:barrier(Err), ActorPid ! {err, Err}, ok end,
    {StreamObj, PushFun, CloseFun, ErrorFun}.

push_rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrVal, OnCancelFun) ->
    Drained = (Closed orelse ErrVal =/= undefined) andalso queue:is_empty(ChunksQ) andalso queue:is_empty(WaitersQ),
    EffCancel = case Drained of true -> undefined; false -> OnCancelFun end,
    sunbeam_gc:mark_quiescent({ChunksQ, WaitersQ, ErrVal, EffCancel}),
    Timeout = case Drained of true -> 500; false -> 300000 end,
    receive
        {enqueue, Chunk} ->
            case Closed orelse ErrVal =/= undefined of
                true ->
                    push_rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrVal, EffCancel);
                false ->
                    case queue:out(WaitersQ) of
                        {{value, Prom}, WaitersQ2} ->
                            Step = ?H:new_obj([{<<"value">>, Chunk}, {<<"done">>, false}]),
                            sunbeam_builtins:promise_resolve(Prom, Step),
                            push_rs_actor_loop(ChunksQ, WaitersQ2, Closed, ErrVal, EffCancel);
                        {empty, _} ->
                            push_rs_actor_loop(queue:in(Chunk, ChunksQ), WaitersQ, Closed, ErrVal, EffCancel)
                    end
            end;
        close ->
            drain_waiters_done(WaitersQ),
            push_rs_actor_loop(ChunksQ, queue:new(), true, ErrVal, EffCancel);
        {err, Err} ->
            drain_waiters_err(WaitersQ, Err),
            push_rs_actor_loop(ChunksQ, queue:new(), true, Err, EffCancel);
        cancel ->
            case is_function(EffCancel, 0) of
                true -> try EffCancel() catch _:_ -> ok end;
                false -> ok
            end,
            drain_waiters_done(WaitersQ),
            ok;
        {read, Prom} ->
            case queue:out(ChunksQ) of
                {{value, Chunk}, ChunksQ2} ->
                    Step = ?H:new_obj([{<<"value">>, Chunk}, {<<"done">>, false}]),
                    sunbeam_builtins:promise_resolve(Prom, Step),
                    push_rs_actor_loop(ChunksQ2, WaitersQ, Closed, ErrVal, EffCancel);
                {empty, _} ->
                    case ErrVal of
                        undefined ->
                            case Closed of
                                true ->
                                    Step = ?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]),
                                    sunbeam_builtins:promise_resolve(Prom, Step),
                                    push_rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrVal, EffCancel);
                                false ->
                                    push_rs_actor_loop(ChunksQ, queue:in(Prom, WaitersQ), Closed, ErrVal, EffCancel)
                            end;
                        E ->
                            sunbeam_builtins:promise_reject(Prom, E),
                            push_rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrVal, EffCancel)
                    end
            end
    after Timeout ->
        drain_waiters_done(WaitersQ),
        ok
    end.

drain_waiters_done(WaitersQ) ->
    lists:foreach(fun(Prom) ->
        Step = ?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]),
        sunbeam_builtins:promise_resolve(Prom, Step)
    end, queue:to_list(WaitersQ)).

drain_waiters_err(WaitersQ, Err) ->
    lists:foreach(fun(Prom) ->
        sunbeam_builtins:promise_reject(Prom, Err)
    end, queue:to_list(WaitersQ)).

pipe_web_loop(Reader, Writer) ->
    Step = sunbeam_rt:await(?H:call_method(Reader, <<"read">>, [])),
    case ?H:get(Step, <<"done">>) of
        true -> ok;
        _ ->
            sunbeam_rt:await(?H:call_method(Writer, <<"write">>, [?H:get(Step, <<"value">>)])),
            pipe_web_loop(Reader, Writer)
    end.

make_rs_controller(ActorPid) ->
    ?H:new_obj([
        {<<"enqueue">>, ?H:fn(fun(_, A) ->
            Chunk0 = ?H:arg(A, 0),
            Chunk = sunbeam_rt:promote_async_return_val(Chunk0),
            sunbeam_rt:maybe_escape_val(Chunk),
            sunbeam_gc:barrier(Chunk),
            ActorPid ! {enqueue, Chunk},
            undefined
        end, <<"enqueue">>, 1)},
        {<<"close">>, ?H:fn(fun(_, _) ->
            ActorPid ! close,
            undefined
        end, <<"close">>)},
        {<<"error">>, ?H:fn(fun(_, A) ->
            Err = ?H:arg(A, 0),
            sunbeam_rt:maybe_escape_val(Err),
            sunbeam_gc:barrier(Err),
            ActorPid ! {error, Err},
            undefined
        end, <<"error">>, 1)}
    ]).

rs_actor_read(ActorPid) ->
    case erlang:is_process_alive(ActorPid) of
        true ->
            Prom = sunbeam_builtins:promise_new(),
            sunbeam_gc:barrier(Prom),
            ActorPid ! {read, Prom},
            Prom;
        false ->
            ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
    end.

%% Lock-free per-stream BEAM actor: guarantees atomic queue/waiter/close state transitions
%% with O(1) queue ops and zero lost wakeups across concurrent BEAM schedulers.
rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrState, Src, Ctrl) ->
    Drained = (Closed orelse ErrState =/= none) andalso queue:is_empty(ChunksQ) andalso queue:is_empty(WaitersQ),
    {EffSrc, EffCtrl} = case Drained of
        true -> {undefined, undefined};
        false -> {Src, Ctrl}
    end,
    sunbeam_gc:mark_quiescent({ChunksQ, WaitersQ, ErrState, EffSrc, EffCtrl}),
    Timeout = case Drained of
        true -> 500;
        false -> 300000
    end,
    receive
        {set_ctrl, NewCtrl} ->
            rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrState, EffSrc, NewCtrl);
        {enqueue, Chunk} ->
            case Closed orelse ErrState =/= none of
                true ->
                    rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrState, EffSrc, EffCtrl);
                false ->
                    case queue:out(WaitersQ) of
                        {{value, Prom}, WaitersQ2} ->
                            Step = ?H:new_obj([{<<"value">>, Chunk}, {<<"done">>, false}]),
                            sunbeam_builtins:promise_resolve(Prom, Step),
                            rs_actor_loop(ChunksQ, WaitersQ2, Closed, ErrState, EffSrc, EffCtrl);
                        {empty, _} ->
                            rs_actor_loop(queue:in(Chunk, ChunksQ), WaitersQ, Closed, ErrState, EffSrc, EffCtrl)
                    end
            end;
        close ->
            case ErrState of
                none ->
                    drain_waiters_done(WaitersQ),
                    rs_actor_loop(ChunksQ, queue:new(), true, none, EffSrc, EffCtrl);
                _ ->
                    rs_actor_loop(ChunksQ, WaitersQ, true, ErrState, EffSrc, EffCtrl)
            end;
        {error, Err} ->
            case Closed orelse ErrState =/= none of
                true ->
                    rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrState, EffSrc, EffCtrl);
                false ->
                    drain_waiters_err(WaitersQ, Err),
                    rs_actor_loop(ChunksQ, queue:new(), true, {error, Err}, EffSrc, EffCtrl)
            end;
        {read, Prom} ->
            case queue:out(ChunksQ) of
                {{value, Chunk}, ChunksQ2} ->
                    Step = ?H:new_obj([{<<"value">>, Chunk}, {<<"done">>, false}]),
                    sunbeam_builtins:promise_resolve(Prom, Step),
                    rs_actor_loop(ChunksQ2, WaitersQ, Closed, ErrState, EffSrc, EffCtrl);
                {empty, _} ->
                    case ErrState of
                        none ->
                            case Closed of
                                true ->
                                    Step = ?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]),
                                    sunbeam_builtins:promise_resolve(Prom, Step),
                                    rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrState, EffSrc, EffCtrl);
                                false ->
                                    case not ?H:is_nullish(EffSrc) andalso ?H:is_callable(?H:get(EffSrc, <<"pull">>)) of
                                        true ->
                                            PullFn = ?H:get(EffSrc, <<"pull">>),
                                            sunbeam_event_loop:set_immediate(fun() ->
                                                try
                                                    _ = ?H:call(PullFn, EffSrc, [EffCtrl]),
                                                    ok
                                                catch
                                                    throw:{ts_throw, Err} ->
                                                        ?H:call_method(EffCtrl, <<"error">>, [Err]);
                                                    _:Reason ->
                                                        ?H:call_method(EffCtrl, <<"error">>, [?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason])))])
                                                end
                                            end);
                                        false ->
                                            ok
                                    end,
                                    rs_actor_loop(ChunksQ, queue:in(Prom, WaitersQ), Closed, ErrState, EffSrc, EffCtrl)
                            end;
                        {error, E} ->
                            sunbeam_builtins:promise_reject(Prom, E),
                            rs_actor_loop(ChunksQ, WaitersQ, Closed, ErrState, EffSrc, EffCtrl)
                    end
            end
    after Timeout ->
        drain_waiters_done(WaitersQ),
        ok
    end.

new_bytes_readable_stream(Bin) when is_binary(Bin) ->
    ?H:construct(readable_stream_ctor(), [?H:new_obj([
        {<<"start">>, ?H:fn(fun(_, A) ->
            Ctrl = ?H:arg(A, 0),
            case byte_size(Bin) > 0 of
                true -> ?H:call_method(Ctrl, <<"enqueue">>, [?H:from_bytes(Bin)]);
                false -> ok
            end,
            ?H:call_method(Ctrl, <<"close">>, []),
            undefined
        end, <<"start">>, 1)}
    ])]).

tee_readable_stream(Stream) ->
    Reader = ?H:call_method(Stream, <<"getReader">>, []),
    {B1, Push1, Close1, Err1} = new_push_readable_stream(fun() -> ok end),
    {B2, Push2, Close2, Err2} = new_push_readable_stream(fun() -> ok end),
    _ = sunbeam_rt:async_spawn(fun() ->
        try
            tee_pump_loop(Reader, Push1, Push2),
            Close1(),
            Close2(),
            undefined
        catch
            throw:{ts_throw, Err} ->
                Err1(Err),
                Err2(Err),
                undefined;
            _:Reason ->
                E = ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason]))),
                Err1(E),
                Err2(E),
                undefined
        end
    end),
    ?H:list_to_arr([B1, B2]).

tee_pump_loop(Reader, Push1, Push2) ->
    Step = sunbeam_rt:await(?H:call_method(Reader, <<"read">>, [])),
    case ?H:get(Step, <<"done">>) of
        true -> ok;
        _ ->
            Val = ?H:get(Step, <<"value">>),
            Push1(Val),
            Push2(Val),
            tee_pump_loop(Reader, Push1, Push2)
    end.

readable_stream_from(Source) ->
    case not ?H:is_nullish(Source) andalso ?H:is_callable(?H:get(Source, <<"getReader">>)) of
        true ->
            Source;
        false ->
            {Stream, Push, Close, ErrFn} = new_push_readable_stream(fun() -> ok end),
            _ = sunbeam_rt:async_spawn(fun() ->
                try
                    AsyncSym = sunbeam_builtins:well_known_symbol(async_iterator),
                    SyncSym = sunbeam_builtins:well_known_symbol(iterator),
                    case not ?H:is_nullish(Source) andalso ?H:is_callable(?H:get(Source, AsyncSym)) of
                        true ->
                            Iter = ?H:call(?H:get(Source, AsyncSym), Source, []),
                            rs_from_async_iter(Iter, Push),
                            Close();
                        false ->
                            case not ?H:is_nullish(Source) andalso ?H:is_callable(?H:get(Source, SyncSym)) of
                                true ->
                                    Iter = ?H:call(?H:get(Source, SyncSym), Source, []),
                                    rs_from_sync_iter(Iter, Push),
                                    Close();
                                false ->
                                    case ?H:is_nullish(Source) of
                                        true -> Close();
                                        false ->
                                            Push(Source),
                                            Close()
                                    end
                            end
                    end,
                    undefined
                catch
                    throw:{ts_throw, Err} ->
                        ErrFn(Err),
                        undefined;
                    _:Reason ->
                        ErrFn(?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason])))),
                        undefined
                end
            end),
            Stream
    end.

rs_from_async_iter(Iter, Push) ->
    Step = sunbeam_rt:await(?H:call_method(Iter, <<"next">>, [])),
    case ?H:get(Step, <<"done">>) of
        true -> ok;
        _ ->
            Push(?H:get(Step, <<"value">>)),
            rs_from_async_iter(Iter, Push)
    end.

rs_from_sync_iter(Iter, Push) ->
    Step = ?H:call_method(Iter, <<"next">>, []),
    case ?H:get(Step, <<"done">>) of
        true -> ok;
        _ ->
            Push(?H:get(Step, <<"value">>)),
            rs_from_sync_iter(Iter, Push)
    end.

writable_stream_ctor() ->
    case ?H:state_get(ctor_web_writable_stream) of
        undefined ->
            Ctor = ?H:ctor(<<"WritableStream">>, fun(This, Args) ->
                Sink = ?H:arg(Args, 0),
                ?H:obj_state_put(ws_sink, This, Sink),
                ?H:set(This, <<"locked">>, false),
                This
            end, undefined),
            ?H:method(Ctor, <<"getWriter">>, fun(This, _Args) ->
                Sink = ?H:obj_state_get(ws_sink, This),
                ?H:set(This, <<"locked">>, true),
                ?H:new_obj([
                    {<<"write">>, ?H:fn(fun(_, A) ->
                        Chunk = ?H:arg(A, 0),
                        case not ?H:is_nullish(Sink) andalso ?H:is_callable(?H:get(Sink, <<"write">>)) of
                            true -> ?H:resolved_promise(?H:call(?H:get(Sink, <<"write">>), Sink, [Chunk]));
                            false -> ?H:resolved_promise(undefined)
                        end
                    end, <<"write">>, 1)},
                    {<<"close">>, ?H:fn(fun(_, _) ->
                        case not ?H:is_nullish(Sink) andalso ?H:is_callable(?H:get(Sink, <<"close">>)) of
                            true -> ?H:resolved_promise(?H:call(?H:get(Sink, <<"close">>), Sink, []));
                            false -> ?H:resolved_promise(undefined)
                        end
                    end, <<"close">>)},
                    {<<"abort">>, ?H:fn(fun(_, A) ->
                        case not ?H:is_nullish(Sink) andalso ?H:is_callable(?H:get(Sink, <<"abort">>)) of
                            true -> ?H:resolved_promise(?H:call(?H:get(Sink, <<"abort">>), Sink, [?H:arg(A, 0)]));
                            false -> ?H:resolved_promise(undefined)
                        end
                    end, <<"abort">>, 1)},
                    {<<"releaseLock">>, ?H:fn(fun(_, _) ->
                        ?H:set(This, <<"locked">>, false),
                        undefined
                    end, <<"releaseLock">>)}
                ])
            end),
            ?H:state_put(ctor_web_writable_stream, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

transform_stream_ctor() ->
    case ?H:state_get(ctor_web_transform_stream) of
        undefined ->
            Ctor = ?H:ctor(<<"TransformStream">>, fun(This, Args) ->
                Transformer = ?H:arg(Args, 0),
                CtrlRef = sunbeam_rt:cell_new(undefined),
                ChainRef = sunbeam_rt:cell_new(?H:resolved_promise(undefined)),
                R = ?H:construct(readable_stream_ctor(), [?H:new_obj([
                    {<<"start">>, ?H:fn(fun(_, A) ->
                        Ctrl = ?H:arg(A, 0),
                        ?H:set(Ctrl, <<"terminate">>, ?H:fn(fun(_, _) ->
                            ?H:call_method(Ctrl, <<"close">>, []),
                            undefined
                        end, <<"terminate">>, 0)),
                        sunbeam_rt:cell_set(CtrlRef, Ctrl),
                        case not ?H:is_nullish(Transformer) andalso ?H:is_callable(?H:get(Transformer, <<"start">>)) of
                            true ->
                                StartP = sunbeam_rt:async_spawn(fun() ->
                                    Res = ?H:call(?H:get(Transformer, <<"start">>), Transformer, [Ctrl]),
                                    sunbeam_rt:await(Res),
                                    undefined
                                end),
                                sunbeam_rt:cell_set(ChainRef, StartP);
                            false ->
                                ok
                        end,
                        undefined
                    end, <<"start">>, 1)}
                ])]),
                W = ?H:construct(writable_stream_ctor(), [?H:new_obj([
                    {<<"write">>, ?H:fn(fun(_, A) ->
                        Chunk = ?H:arg(A, 0),
                        Prev = sunbeam_rt:cell_get(ChainRef),
                        Next = sunbeam_rt:async_spawn(fun() ->
                            sunbeam_rt:await(Prev),
                            Ctrl = sunbeam_rt:cell_get(CtrlRef),
                            try
                                case not ?H:is_nullish(Transformer) andalso ?H:is_callable(?H:get(Transformer, <<"transform">>)) of
                                    true ->
                                        Res = ?H:call(?H:get(Transformer, <<"transform">>), Transformer, [Chunk, Ctrl]),
                                        sunbeam_rt:await(Res);
                                    false ->
                                        ?H:call_method(Ctrl, <<"enqueue">>, [Chunk])
                                end,
                                undefined
                            catch
                                throw:{ts_throw, Err} ->
                                    ?H:call_method(Ctrl, <<"error">>, [Err]),
                                    sunbeam_rt:throw_js(Err);
                                Class:Reason:Stack ->
                                    Err2 = sunbeam_rt:catch_error(Class, Reason, Stack),
                                    ?H:call_method(Ctrl, <<"error">>, [Err2]),
                                    sunbeam_rt:throw_js(Err2)
                            end
                        end),
                        sunbeam_rt:cell_set(ChainRef, Next),
                        Next
                    end, <<"write">>, 1)},
                    {<<"close">>, ?H:fn(fun(_, _) ->
                        Prev = sunbeam_rt:cell_get(ChainRef),
                        Next = sunbeam_rt:async_spawn(fun() ->
                            Ctrl = sunbeam_rt:cell_get(CtrlRef),
                            try
                                sunbeam_rt:await(Prev),
                                case not ?H:is_nullish(Transformer) andalso ?H:is_callable(?H:get(Transformer, <<"flush">>)) of
                                    true ->
                                        Res = ?H:call(?H:get(Transformer, <<"flush">>), Transformer, [Ctrl]),
                                        sunbeam_rt:await(Res);
                                    false ->
                                        ok
                                end,
                                ?H:call_method(Ctrl, <<"close">>, []),
                                undefined
                            catch
                                throw:{ts_throw, Err} ->
                                    ?H:call_method(Ctrl, <<"error">>, [Err]),
                                    sunbeam_rt:throw_js(Err);
                                Class:Reason:Stack ->
                                    Err2 = sunbeam_rt:catch_error(Class, Reason, Stack),
                                    ?H:call_method(Ctrl, <<"error">>, [Err2]),
                                    sunbeam_rt:throw_js(Err2)
                            end
                        end),
                        sunbeam_rt:cell_set(ChainRef, Next),
                        Next
                    end, <<"close">>)},
                    {<<"abort">>, ?H:fn(fun(_, A) ->
                        Ctrl = sunbeam_rt:cell_get(CtrlRef),
                        ?H:call_method(Ctrl, <<"error">>, [?H:arg(A, 0)]),
                        undefined
                    end, <<"abort">>, 1)}
                ])]),
                ?H:set(This, <<"readable">>, R),
                ?H:set(This, <<"writable">>, W),
                This
            end, undefined),
            ?H:state_put(ctor_web_transform_stream, Ctor),
            Ctor;
        Cached ->
            Cached
    end.
