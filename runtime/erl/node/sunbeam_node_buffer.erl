%%%-------------------------------------------------------------------
%%% @doc Node.js `buffer` module: Buffer, SlowBuffer, Blob, File, kMaxLength.
%%% Backed by Erlang binaries and `sunbeam_builtins:buf_new/2`.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_buffer).

-export([
    exports/0,
    buffer_ctor/0,
    blob_ctor/0,
    file_ctor/0,
    atob_fn/0,
    btoa_fn/0,
    dom_exception_ctor/0,
    from_binary/1,
    get_bytes/1,
    get_mutbuf_view/1,
    set_bytes/2,
    is_buffer/1,
    buf_call0/2,
    buf_call1/3,
    buf_call2/4,
    buf_call3/5
]).

-define(H, sunbeam_node_helpers).
-define(K_MAX_LENGTH, 2147483647).
-define(K_STRING_MAX_LENGTH, 536870888).

%%====================================================================
%% Public Module Entrypoints
%%====================================================================

exports() ->
    case ?H:state_get(mod_buffer) of
        undefined ->
            BufCtor = buffer_ctor(),
            BlobCtor = blob_ctor(),
            FileCtor = file_ctor(),
            Constants = ?H:new_obj([
                {<<"MAX_LENGTH">>, ?K_MAX_LENGTH},
                {<<"MAX_STRING_LENGTH">>, ?K_STRING_MAX_LENGTH}
            ]),
            Mod = ?H:make_module([
                {<<"Buffer">>, BufCtor},
                {<<"SlowBuffer">>, BufCtor},
                {<<"Blob">>, BlobCtor},
                {<<"File">>, FileCtor},
                {<<"kMaxLength">>, ?K_MAX_LENGTH},
                {<<"kStringMaxLength">>, ?K_STRING_MAX_LENGTH},
                {<<"INSPECT_MAX_BYTES">>, 50},
                {<<"constants">>, Constants},
                {<<"atob">>, atob_fn()},
                {<<"btoa">>, btoa_fn()},
                {<<"isUtf8">>, ?H:fn(fun(_, Args) ->
                    Bytes = get_bytes(?H:arg(Args, 0, <<>>)),
                    is_binary(unicode:characters_to_binary(Bytes, utf8, utf8))
                end, <<"isUtf8">>, 1)},
                {<<"isAscii">>, ?H:fn(fun(_, Args) ->
                    Bytes = get_bytes(?H:arg(Args, 0, <<>>)),
                    is_ascii_bin(Bytes)
                end, <<"isAscii">>, 1)},
                {<<"transcode">>, ?H:fn(fun(_, Args) ->
                    Src = get_bytes(?H:arg(Args, 0, <<>>)),
                    FromEnc = ?H:to_bin(?H:arg(Args, 1, <<"utf8">>)),
                    ToEnc = ?H:to_bin(?H:arg(Args, 2, <<"utf8">>)),
                    Str = ?H:decode_bytes(Src, FromEnc),
                    from_binary(?H:encode_bytes(Str, ToEnc))
                end, <<"transcode">>, 3)}
            ]),
            ?H:state_put(mod_buffer, Mod),
            Mod;
        Cached ->
            Cached
    end.

%%====================================================================
%% Core Binary <-> Buffer Representation
%%====================================================================

make_mutbuf_node_buffer(Res, Off, Len) ->
    Ref = sunbeam_js:alloc_ref(),
    Proto = buffer_proto(),
    Entry = #{
        type => buf,
        kind => node_buffer,
        mutbuf => Res,
        byte_offset => Off,
        byte_length => Len,
        props => #{},
        order => [],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_buf, Ref}.

make_bin_node_buffer(Bin, Off, Len) ->
    Ref = sunbeam_js:alloc_ref(),
    Proto = buffer_proto(),
    Entry = #{
        type => buf,
        kind => node_buffer,
        bin => Bin,
        byte_offset => Off,
        byte_length => Len,
        props => #{},
        order => [],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_buf, Ref}.

make_mutbuf_array_buffer(Res) ->
    Len = sunbeam_nif:mutbuf_len(Res),
    Ref = sunbeam_js:alloc_ref(),
    Proto = sunbeam_rt:get_state({proto, array_buffer}, undefined),
    Entry = #{
        type => buf,
        kind => array_buffer,
        mutbuf => Res,
        byte_offset => 0,
        byte_length => Len,
        props => #{},
        order => [],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_buf, Ref}.

get_mutbuf_view({ts_buf, Ref}) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{mutbuf := Res, byte_offset := Off, byte_length := Len} -> {ok, Res, Off, Len};
        _ -> none
    end;
get_mutbuf_view({ts_typed_arr, Ref}) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{kind := uint8, buf_ref := BRef, byte_offset := Off, length := Len} ->
            case sunbeam_js:get_heap_raw(BRef) of
                #{mutbuf := Res, byte_offset := BOff} -> {ok, Res, BOff + Off, Len};
                _ -> none
            end;
        _ -> none
    end;
get_mutbuf_view(_) ->
    none.

%% Copy-on-write promotion: lazily materialize a C MutBufRes on first mutation
%% or shared ArrayBuffer/FastBuffer view while preserving 100% shared backing!
ensure_mutbuf_view({ts_buf, Ref}) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{mutbuf := Res, byte_offset := Off, byte_length := Len} ->
            {ok, Res, Off, Len};
        #{bin := Bin, byte_offset := Off, byte_length := Len} = Entry ->
            case ?H:nif_loaded() of
                true ->
                    Res = sunbeam_nif:mutbuf_from_bin(Bin),
                    NewEntry = maps:remove(bin, Entry),
                    sunbeam_js:put_heap(Ref, NewEntry#{mutbuf => Res}),
                    {ok, Res, Off, Len};
                false ->
                    none
            end;
        _ ->
            none
    end;
ensure_mutbuf_view({ts_typed_arr, Ref}) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{kind := uint8, buf_ref := BRef, byte_offset := Off, length := Len} ->
            case sunbeam_js:get_heap_raw(BRef) of
                #{mutbuf := Res, byte_offset := BOff} ->
                    {ok, Res, BOff + Off, Len};
                #{bin := Bin, byte_offset := BOff} = BEntry ->
                    case ?H:nif_loaded() of
                        true ->
                            Res = sunbeam_nif:mutbuf_from_bin(Bin),
                            NewBEntry = maps:remove(bin, BEntry),
                            sunbeam_js:put_heap(BRef, NewBEntry#{mutbuf => Res}),
                            {ok, Res, BOff + Off, Len};
                        false ->
                            none
                    end;
                _ ->
                    none
            end;
        _ ->
            none
    end;
ensure_mutbuf_view(_) ->
    none.

promote_ref_to_mutbuf(_Ref, #{mutbuf := Res}) ->
    {ok, Res};
promote_ref_to_mutbuf(Ref, #{bin := Bin} = Entry) ->
    case ?H:nif_loaded() of
        true ->
            Res = sunbeam_nif:mutbuf_from_bin(Bin),
            NewEntry = maps:remove(bin, Entry),
            sunbeam_js:put_heap(Ref, NewEntry#{mutbuf => Res}),
            {ok, Res};
        false ->
            none
    end;
promote_ref_to_mutbuf(_, _) ->
    none.

empty_mutbuf_res() ->
    case ?H:pt_get(empty_mutbuf_res) of
        undefined ->
            Res = sunbeam_nif:mutbuf_alloc(0),
            ?H:pt_put(empty_mutbuf_res, Res),
            Res;
        Cached ->
            Cached
    end.

%% Zero-copy binary-backed Buffer: avoids mutbuf_from_bin (C malloc + memcpy)
%% on creation from Erlang binaries / UTF-8 strings / socket chunks!
from_binary(Bin) when is_binary(Bin) ->
    make_bin_node_buffer(Bin, 0, byte_size(Bin));
from_binary(IoList) ->
    Bin = iolist_to_binary(IoList),
    make_bin_node_buffer(Bin, 0, byte_size(Bin)).

buffer_proto() ->
    case ?H:pt_get(proto_buffer) of
        undefined ->
            Ctor = buffer_ctor(),
            Proto = ?H:get(Ctor, <<"prototype">>),
            sunbeam_rt:put_state({proto, node_buffer}, Proto),
            ?H:pt_put(proto_buffer, Proto),
            Proto;
        Cached ->
            Cached
    end.

get_bytes(Bin) when is_binary(Bin) ->
    Bin;
get_bytes({ts_otp_bin, Bin}) when is_binary(Bin) ->
    Bin;
get_bytes({ts_buf, _} = Buf) ->
    sunbeam_builtins:buf_bytes(Buf);
get_bytes({ts_typed_arr, _} = TA) ->
    sunbeam_builtins:buf_bytes(TA);
get_bytes({ts_arr, _} = Arr) ->
    Elems = ?H:arr_to_list(Arr),
    <<<<(?H:to_int(E, 0) band 16#ff):8>> || E <- Elems>>;
get_bytes({ts_obj, _} = Obj) ->
    case ?H:obj_state_get(buf_bytes, Obj) of
        Bin when is_binary(Bin) -> Bin;
        _ ->
            case ?H:get(Obj, <<"buffer">>) of
                {ts_buf, _} = Inner ->
                    Full = sunbeam_builtins:buf_bytes(Inner),
                    Off = ?H:to_int(?H:get(Obj, <<"byteOffset">>), 0),
                    Len = ?H:to_int(?H:get(Obj, <<"byteLength">>), byte_size(Full) - Off),
                    slice_bin(Full, Off, Off + Len);
                _ ->
                    <<>>
            end
    end;
get_bytes(_) ->
    <<>>.

set_bytes({ts_buf, _} = Buf, NewBin) when is_binary(NewBin) ->
    sunbeam_builtins:buf_set_bytes(Buf, NewBin);
set_bytes({ts_typed_arr, Ref}, NewBin) when is_binary(NewBin) ->
    case sunbeam_js:get_heap(Ref) of
        #{buf_ref := BRef, byte_offset := Off, length := Len} ->
            PatchLen = min(Len, byte_size(NewBin)),
            Chunk = binary:part(NewBin, 0, PatchLen),
            case sunbeam_js:get_heap(BRef) of
                #{mutbuf := Res, byte_offset := BOff} ->
                    _ = sunbeam_nif:mutbuf_write_bytes(Res, BOff + Off, Chunk),
                    ok;
                #{bin := FullBin, byte_offset := BOff} = BEntry ->
                    sunbeam_js:put_heap(BRef, BEntry#{bin => patch_bin(FullBin, BOff + Off, Chunk)}),
                    ok;
                #{bin := FullBin} = BEntry ->
                    sunbeam_js:put_heap(BRef, BEntry#{bin => patch_bin(FullBin, Off, Chunk)}),
                    ok;
                _ -> ok
            end;
        _ -> ok
    end;
set_bytes({ts_obj, _} = Obj, NewBin) when is_binary(NewBin) ->
    ?H:obj_state_put(buf_bytes, Obj, NewBin);
set_bytes(_, _) ->
    ok.

is_buffer({ts_buf, Ref} = Buf) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{kind := node_buffer} -> true;
        _ ->
            case ?H:obj_state_get(is_node_buffer, Buf, false) of
                true -> true;
                false -> sunbeam_js:get_proto(Buf) =:= buffer_proto()
            end
    end;
is_buffer({ts_typed_arr, Ref} = TA) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{is_node_buffer := true} -> true;
        _ -> ?H:obj_state_get(is_node_buffer, TA, false) =:= true
    end;
is_buffer(_) ->
    false.

%%====================================================================
%% Buffer Constructor & Prototype
%%====================================================================

buffer_ctor() ->
    case ?H:pt_get(ctor_buffer) of
        undefined ->
            Ctor = ?H:ctor(<<"Buffer">>, fun(_This, Args) ->
                %% Legacy `new Buffer(...)` compatibility
                Arg0 = ?H:arg(Args, 0),
                if
                    is_integer(Arg0), Arg0 >= 0 ->
                        from_binary(<<0:(Arg0 * 8)>>);
                    is_float(Arg0), Arg0 >= 0 ->
                        N = trunc(Arg0),
                        from_binary(<<0:(N * 8)>>);
                    true ->
                        do_buffer_from(Args)
                end
            end, undefined),
            Proto = ?H:get(Ctor, <<"prototype">>),
            sunbeam_rt:put_state({proto, node_buffer}, Proto),
            ?H:pt_put(proto_buffer, Proto),
            ?H:pt_put(ctor_buffer, Ctor),
            install_buffer_statics(Ctor),
            install_buffer_methods(Ctor),
            Ctor;
        Cached ->
            Cached
    end.

install_buffer_statics(Ctor) ->
    ?H:direct_static_method(Ctor, <<"from">>, direct3, 3, fun(Val, A1, A2) ->
        do_buffer_from3(Val, A1, A2)
    end),
    ?H:static_method(Ctor, <<"of">>, fun(_This, Args) ->
        from_binary(<<<<(?H:to_int(E, 0) band 16#ff):8>> || E <- Args>>)
    end),
    ?H:direct_static_method(Ctor, <<"alloc">>, direct3, 3, fun(SizeRaw, Fill, Enc0) ->
        Size = if is_integer(SizeRaw), SizeRaw >= 0 -> SizeRaw; true -> max(0, ?H:to_int(SizeRaw, 0)) end,
        Enc = case Enc0 of undefined -> <<"utf8">>; _ -> Enc0 end,
        case ?H:nif_loaded() of
            true ->
                case Fill of
                    undefined ->
                        case Size of
                            0 -> make_mutbuf_node_buffer(empty_mutbuf_res(), 0, 0);
                            _ -> make_mutbuf_node_buffer(sunbeam_nif:mutbuf_alloc(Size), 0, Size)
                        end;
                    _ ->
                        Res = sunbeam_nif:mutbuf_alloc_unsafe(Size),
                        case Size > 0 of
                            true ->
                                Pat = fill_pattern_bytes(Fill, Enc),
                                _ = sunbeam_nif:mutbuf_fill(Res, 0, Size, Pat),
                                ok;
                            false -> ok
                        end,
                        make_mutbuf_node_buffer(Res, 0, Size)
                end;
            false ->
                Bin = case Fill of
                    undefined -> <<0:(Size * 8)>>;
                    _ -> fill_binary(<<0:(Size * 8)>>, Fill, 0, Size, Enc)
                end,
                from_binary(Bin)
        end
    end),
    ?H:direct_static_method(Ctor, <<"allocUnsafe">>, direct1, 1, fun(SizeRaw) ->
        Size = if is_integer(SizeRaw), SizeRaw >= 0 -> SizeRaw; true -> max(0, ?H:to_int(SizeRaw, 0)) end,
        case ?H:nif_loaded() of
            true ->
                case Size of
                    0 -> make_mutbuf_node_buffer(empty_mutbuf_res(), 0, 0);
                    _ -> make_mutbuf_node_buffer(sunbeam_nif:mutbuf_alloc_unsafe(Size), 0, Size)
                end;
            false -> from_binary(<<0:(Size * 8)>>)
        end
    end),
    ?H:direct_static_method(Ctor, <<"allocUnsafeSlow">>, direct1, 1, fun(SizeRaw) ->
        Size = if is_integer(SizeRaw), SizeRaw >= 0 -> SizeRaw; true -> max(0, ?H:to_int(SizeRaw, 0)) end,
        case ?H:nif_loaded() of
            true ->
                case Size of
                    0 -> make_mutbuf_node_buffer(empty_mutbuf_res(), 0, 0);
                    _ -> make_mutbuf_node_buffer(sunbeam_nif:mutbuf_alloc_unsafe(Size), 0, Size)
                end;
            false -> from_binary(<<0:(Size * 8)>>)
        end
    end),
    ?H:static_method(Ctor, <<"concat">>, fun(_This, Args) ->
        ListVal = ?H:arg(Args, 0),
        case ListVal of
            {ts_arr, _} -> ok;
            _ -> throw_invalid_arg_type(<<"list">>, <<"an instance of Array">>, ListVal)
        end,
        TotalOpt = ?H:arg(Args, 1),
        TotalLenOpt = validate_concat_length(TotalOpt),
        List = ?H:arr_to_list(ListVal),
        case List of
            [] ->
                from_binary(<<>>);
            _ ->
                Bins = validate_concat_items(List, 0, []),
                case TotalLenOpt of
                    undefined ->
                        case Bins of
                            [] -> from_binary(<<>>);
                            [SingleBin] -> from_binary(SingleBin);
                            _ ->
                                Joined = case ?H:nif_loaded() of
                                    true -> sunbeam_nif:buf_concat(Bins);
                                    false -> iolist_to_binary(Bins)
                                end,
                                from_binary(Joined)
                        end;
                    T ->
                        Joined = case Bins of
                            [] -> <<>>;
                            [SingleBin] -> SingleBin;
                            _ ->
                                case ?H:nif_loaded() of
                                    true -> sunbeam_nif:buf_concat(Bins);
                                    false -> iolist_to_binary(Bins)
                                end
                        end,
                        Final = if
                            byte_size(Joined) >= T -> binary:part(Joined, 0, T);
                            true ->
                                Pad = T - byte_size(Joined),
                                <<Joined/binary, 0:(Pad * 8)>>
                        end,
                        from_binary(Final)
                end
        end
    end),
    ?H:direct_static_method(Ctor, <<"isBuffer">>, direct1, 1, fun(Val) ->
        is_buffer(Val)
    end),
    ?H:direct_static_method(Ctor, <<"isEncoding">>, direct1, 1, fun(Enc) ->
        case Enc of
            B when is_binary(B) ->
                lists:member(string:lowercase(B), [
                    <<"utf8">>, <<"utf-8">>, <<"utf_8">>,
                    <<"ascii">>, <<"latin1">>, <<"binary">>,
                    <<"base64">>, <<"base64url">>, <<"hex">>,
                    <<"ucs2">>, <<"ucs-2">>, <<"utf16le">>, <<"utf-16le">>
                ]);
            _ -> false
        end
    end),
    ?H:direct_static_method(Ctor, <<"byteLength">>, direct2, 2, fun
        (B, undefined) when is_binary(B) -> byte_size(B);
        (B, <<"utf8">>) when is_binary(B) -> byte_size(B);
        (B, <<"utf-8">>) when is_binary(B) -> byte_size(B);
        (B, Enc) when is_binary(B) -> byte_size(?H:encode_bytes(B, Enc));
        ({ts_buf, Ref} = Val, _Enc) ->
            case sunbeam_js:get_heap_raw(Ref) of
                #{byte_length := BL} -> BL;
                _ -> byte_size(get_bytes(Val))
            end;
        ({ts_typed_arr, _} = Val, _Enc) -> byte_size(get_bytes(Val));
        (undefined, _Enc) -> 0;
        (Val, Enc0) ->
            Enc = case Enc0 of undefined -> <<"utf8">>; _ -> Enc0 end,
            byte_size(?H:to_bytes(Val, Enc))
    end),
    ?H:static_method(Ctor, <<"compare">>, fun(_This, Args) ->
        Arg0 = ?H:arg(Args, 0),
        Arg1 = ?H:arg(Args, 1),
        assert_buf_or_u8(<<"buf1">>, Arg0),
        assert_buf_or_u8(<<"buf2">>, Arg1),
        case {get_mutbuf_view(Arg0), get_mutbuf_view(Arg1)} of
            {{ok, R1, O1, L1}, {ok, R2, O2, L2}} ->
                sunbeam_nif:mutbuf_compare(R1, O1, L1, R2, O2, L2);
            _ ->
                compare_bins(get_bytes(Arg0), get_bytes(Arg1))
        end
    end),
    ?H:set(Ctor, <<"poolSize">>, 8192),
    SpeciesSym = sunbeam_builtins:well_known_symbol(species),
    sunbeam_js:define_getter(Ctor, SpeciesSym, ?H:fn(fun(Self, _) -> Self end, <<"get [Symbol.species]">>, 0)),
    ok.

do_buffer_from(Args) ->
    do_buffer_from3(?H:arg(Args, 0), ?H:arg(Args, 1), ?H:arg(Args, 2)).

do_buffer_from3(B, undefined, undefined) when is_binary(B) ->
    from_binary(B);
do_buffer_from3(B, <<"utf8">>, undefined) when is_binary(B) ->
    from_binary(B);
do_buffer_from3(B, <<"utf-8">>, undefined) when is_binary(B) ->
    from_binary(B);
do_buffer_from3(B, <<"hex">>, undefined) when is_binary(B) ->
    case ?H:nif_loaded() of
        true -> from_binary(sunbeam_nif:buf_hex_decode(B));
        false -> from_binary(?H:encode_bytes(B, <<"hex">>))
    end;
do_buffer_from3(B, <<"base64">>, undefined) when is_binary(B) ->
    case ?H:nif_loaded() of
        true -> from_binary(sunbeam_nif:buf_b64_decode(B, false));
        false -> from_binary(?H:encode_bytes(B, <<"base64">>))
    end;
do_buffer_from3(B, <<"base64url">>, undefined) when is_binary(B) ->
    case ?H:nif_loaded() of
        true -> from_binary(sunbeam_nif:buf_b64_decode(B, true));
        false -> from_binary(?H:encode_bytes(B, <<"base64url">>))
    end;
do_buffer_from3(Val, Arg1, Arg2) ->
    case Val of
        B when is_binary(B) ->
            Enc = case ?H:is_nullish(Arg1) of true -> <<"utf8">>; false -> ?H:to_bin(Arg1) end,
            from_binary(?H:encode_bytes(B, Enc));
        {ts_buf, Ref} ->
            case sunbeam_js:get_heap(Ref) of
                #{kind := array_buffer, mutbuf := Res, byte_offset := BaseOff, byte_length := BaseLen} ->
                    Off = case is_integer(Arg1) orelse is_float(Arg1) of
                        true -> max(0, min(BaseLen, ?H:to_int(Arg1, 0)));
                        false -> 0
                    end,
                    Len = case is_integer(Arg2) orelse is_float(Arg2) of
                        true -> max(0, min(BaseLen - Off, ?H:to_int(Arg2, BaseLen - Off)));
                        false -> max(0, BaseLen - Off)
                    end,
                    make_mutbuf_node_buffer(Res, BaseOff + Off, Len);
                #{kind := array_buffer, bin := _, byte_offset := BaseOff, byte_length := BaseLen} = Entry ->
                    Off = case is_integer(Arg1) orelse is_float(Arg1) of
                        true -> max(0, min(BaseLen, ?H:to_int(Arg1, 0)));
                        false -> 0
                    end,
                    Len = case is_integer(Arg2) orelse is_float(Arg2) of
                        true -> max(0, min(BaseLen - Off, ?H:to_int(Arg2, BaseLen - Off)));
                        false -> max(0, BaseLen - Off)
                    end,
                    case promote_ref_to_mutbuf(Ref, Entry) of
                        {ok, Res} -> make_mutbuf_node_buffer(Res, BaseOff + Off, Len);
                        none -> make_buf_view_on_ref(Ref, BaseOff + Off, Len)
                    end;
                #{mutbuf := Res} when is_integer(Arg1) orelse is_float(Arg1) ->
                    %% `new FastBuffer(buf.buffer, off, len)` where buf.buffer returned buf itself:
                    %% Arg1 is absolute offset into Res (which starts at 0)
                    FullLen = sunbeam_nif:mutbuf_len(Res),
                    Off = max(0, min(FullLen, ?H:to_int(Arg1, 0))),
                    Len = case is_integer(Arg2) orelse is_float(Arg2) of
                        true -> max(0, min(FullLen - Off, ?H:to_int(Arg2, FullLen - Off)));
                        false -> max(0, FullLen - Off)
                    end,
                    make_mutbuf_node_buffer(Res, Off, Len);
                #{bin := RawBin} = Entry when is_integer(Arg1) orelse is_float(Arg1) ->
                    FullLen = byte_size(RawBin),
                    Off = max(0, min(FullLen, ?H:to_int(Arg1, 0))),
                    Len = case is_integer(Arg2) orelse is_float(Arg2) of
                        true -> max(0, min(FullLen - Off, ?H:to_int(Arg2, FullLen - Off)));
                        false -> max(0, FullLen - Off)
                    end,
                    case promote_ref_to_mutbuf(Ref, Entry) of
                        {ok, Res} -> make_mutbuf_node_buffer(Res, Off, Len);
                        none -> make_buf_view_on_ref(Ref, Off, Len)
                    end;
                _ ->
                    %% Buffer.from(existingBuf): independent copy (zero-copy immutable bin!)
                    Raw = get_bytes(Val),
                    case is_integer(Arg1) orelse is_float(Arg1) of
                        true ->
                            Off = max(0, ?H:to_int(Arg1, 0)),
                            Len = ?H:to_int(Arg2, max(0, byte_size(Raw) - Off)),
                            from_binary(slice_bin(Raw, Off, Off + Len));
                        false ->
                            from_binary(Raw)
                    end
            end;
        {ts_typed_arr, _} ->
            from_binary(get_bytes(Val));
        {ts_arr, _} ->
            Elems = ?H:arr_to_list(Val),
            from_binary(<<<<(?H:to_int(E, 0) band 16#ff):8>> || E <- Elems>>);
        {ts_otp_bin, Raw} when is_binary(Raw) ->
            from_binary(Raw);
        {ts_obj, _} ->
            %% Support {type: 'Buffer', data: [...]} or object with valueOf
            case ?H:get(Val, <<"data">>) of
                {ts_arr, _} = DataArr ->
                    Elems = ?H:arr_to_list(DataArr),
                    from_binary(<<<<(?H:to_int(E, 0) band 16#ff):8>> || E <- Elems>>);
                _ ->
                    ?H:throw_type_error(<<"The first argument must be of type string or an instance of Buffer, ArrayBuffer, or Array">>)
            end;
        _ ->
            ?H:throw_type_error(<<"The first argument must be of type string or an instance of Buffer, ArrayBuffer, or Array">>)
    end.

%%====================================================================
%% Fast Zero-List-Alloc Arity Method Dispatch (for sunbeam_rt:call_method0..3)
%%====================================================================

get_clean_buf({ts_buf, Ref}) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{kind := node_buffer, mutbuf := Res, byte_offset := Off, byte_length := Len, props := Props} when map_size(Props) =:= 0 ->
            {mut, Res, Off, Len};
        #{kind := node_buffer, bin := Bin, byte_offset := Off, byte_length := Len, props := Props} when map_size(Props) =:= 0 ->
            {bin, Ref, Bin, Off, Len};
        _ ->
            none
    end;
get_clean_buf(_) ->
    none.

ensure_clean_mutbuf({ts_buf, Ref}) ->
    case sunbeam_js:get_heap_raw(Ref) of
        #{kind := node_buffer, mutbuf := Res, byte_offset := Off, byte_length := Len, props := Props} when map_size(Props) =:= 0 ->
            {ok, Res, Off, Len};
        #{kind := node_buffer, bin := Bin, byte_offset := Off, byte_length := Len, props := Props} = Entry when map_size(Props) =:= 0 ->
            case ?H:nif_loaded() of
                true ->
                    Res = sunbeam_nif:mutbuf_from_bin(Bin),
                    NewEntry = maps:remove(bin, Entry),
                    sunbeam_js:put_heap(Ref, NewEntry#{mutbuf => Res}),
                    {ok, Res, Off, Len};
                false ->
                    none
            end;
        _ ->
            none
    end;
ensure_clean_mutbuf(_) ->
    none.

bin_part_fast(Bin, 0, Len) when Len =:= byte_size(Bin) -> Bin;
bin_part_fast(Bin, Off, Len) -> binary:part(Bin, Off, Len).

decode_utf8_fast(Bin) ->
    case ?H:nif_loaded() of
        true -> sunbeam_nif:utf8_valid_replace(Bin);
        false -> ?H:decode_bytes(Bin, <<"utf8">>)
    end.

buf_call0(This, <<"toString">>) ->
    case get_clean_buf(This) of
        {mut, _Res, _Off, 0} -> {ok, <<>>};
        {mut, Res, Off, Len} -> {ok, sunbeam_nif:utf8_valid_replace(sunbeam_nif:mutbuf_to_bin(Res, Off, Len))};
        {bin, _Ref, _Bin, _Off, 0} -> {ok, <<>>};
        {bin, _Ref, Bin, Off, Len} -> {ok, decode_utf8_fast(bin_part_fast(Bin, Off, Len))};
        none -> fallback
    end;
buf_call0(This, <<"swap32">>) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, Off, Len} when (Len band 3) =:= 0 ->
            _ = sunbeam_nif:mutbuf_swap32(Res, Off, Len),
            {ok, This};
        {ok, _, _, _} ->
            ?H:throw_range_error(<<"Buffer size must be a multiple of 32-bits">>);
        none -> fallback
    end;
buf_call0(This, <<"swap16">>) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, Off, Len} when (Len band 1) =:= 0 ->
            _ = sunbeam_nif:mutbuf_swap16(Res, Off, Len),
            {ok, This};
        {ok, _, _, _} ->
            ?H:throw_range_error(<<"Buffer size must be a multiple of 16-bits">>);
        none -> fallback
    end;
buf_call0(This, <<"swap64">>) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, Off, Len} when (Len band 7) =:= 0 ->
            _ = sunbeam_nif:mutbuf_swap64(Res, Off, Len),
            {ok, This};
        {ok, _, _, _} ->
            ?H:throw_range_error(<<"Buffer size must be a multiple of 64-bits">>);
        none -> fallback
    end;
buf_call0(This, <<"readUInt8">>) -> buf_call1(This, <<"readUInt8">>, 0);
buf_call0(This, <<"readUint8">>) -> buf_call1(This, <<"readUInt8">>, 0);
buf_call0(This, <<"readUInt16BE">>) -> buf_call1(This, <<"readUInt16BE">>, 0);
buf_call0(This, <<"readUInt16LE">>) -> buf_call1(This, <<"readUInt16LE">>, 0);
buf_call0(This, <<"readUInt32BE">>) -> buf_call1(This, <<"readUInt32BE">>, 0);
buf_call0(This, <<"readUInt32LE">>) -> buf_call1(This, <<"readUInt32LE">>, 0);
buf_call0(This, <<"readInt32BE">>) -> buf_call1(This, <<"readInt32BE">>, 0);
buf_call0(This, <<"readInt32LE">>) -> buf_call1(This, <<"readInt32LE">>, 0);
buf_call0(_, _) ->
    fallback.

buf_call1(This, <<"toString">>, Enc) ->
    case get_clean_buf(This) of
        {mut, _Res, _Off, 0} -> {ok, <<>>};
        {mut, Res, Off, Len} ->
            case Enc of
                <<"hex">> -> {ok, sunbeam_nif:mutbuf_hex_encode(Res, Off, Len)};
                <<"base64">> -> {ok, sunbeam_nif:mutbuf_b64_encode(Res, Off, Len, false)};
                <<"base64url">> -> {ok, sunbeam_nif:mutbuf_b64_encode(Res, Off, Len, true)};
                <<"utf8">> -> {ok, sunbeam_nif:utf8_valid_replace(sunbeam_nif:mutbuf_to_bin(Res, Off, Len))};
                <<"utf-8">> -> {ok, sunbeam_nif:utf8_valid_replace(sunbeam_nif:mutbuf_to_bin(Res, Off, Len))};
                undefined -> {ok, sunbeam_nif:utf8_valid_replace(sunbeam_nif:mutbuf_to_bin(Res, Off, Len))};
                _ -> fallback
            end;
        {bin, _Ref, _Bin, _Off, 0} -> {ok, <<>>};
        {bin, _Ref, Bin, Off, Len} ->
            Sub = bin_part_fast(Bin, Off, Len),
            case Enc of
                <<"utf8">> -> {ok, decode_utf8_fast(Sub)};
                <<"utf-8">> -> {ok, decode_utf8_fast(Sub)};
                undefined -> {ok, decode_utf8_fast(Sub)};
                <<"hex">> -> {ok, ?H:decode_bytes(Sub, <<"hex">>)};
                <<"base64">> -> {ok, ?H:decode_bytes(Sub, <<"base64">>)};
                <<"base64url">> -> {ok, ?H:decode_bytes(Sub, <<"base64url">>)};
                _ -> fallback
            end;
        none -> fallback
    end;
buf_call1(This, <<"equals">>, Other) ->
    case {get_clean_buf(This), get_mutbuf_view(Other)} of
        {{mut, R1, O1, L1}, {ok, R2, O2, L2}} ->
            {ok, sunbeam_nif:mutbuf_equals(R1, O1, L1, R2, O2, L2)};
        {{bin, _Ref, Bin1, O1, L1}, none} ->
            case is_buf_or_u8(Other) of
                true -> {ok, bin_part_fast(Bin1, O1, L1) =:= get_bytes(Other)};
                false -> fallback
            end;
        _ -> fallback
    end;
buf_call1(This, <<"compare">>, Other) ->
    case {get_clean_buf(This), get_mutbuf_view(Other)} of
        {{mut, R1, O1, L1}, {ok, R2, O2, L2}} ->
            {ok, sunbeam_nif:mutbuf_compare(R1, O1, L1, R2, O2, L2)};
        {{bin, _Ref, Bin1, O1, L1}, none} ->
            case is_buf_or_u8(Other) of
                true -> {ok, compare_bins(bin_part_fast(Bin1, O1, L1), get_bytes(Other))};
                false -> fallback
            end;
        _ -> fallback
    end;
buf_call1(This, <<"indexOf">>, Needle) ->
    case get_clean_buf(This) of
        {mut, Res, Off, Len} ->
            case get_mutbuf_view(Needle) of
                {ok, NRes, NOff, NLen} ->
                    NeedleBin = sunbeam_nif:mutbuf_to_bin(NRes, NOff, NLen),
                    {ok, sunbeam_nif:mutbuf_index_of(Res, Off, Len, NeedleBin, 0)};
                none when is_binary(Needle) ->
                    {ok, sunbeam_nif:mutbuf_index_of(Res, Off, Len, Needle, 0)};
                none when is_integer(Needle) ->
                    {ok, sunbeam_nif:mutbuf_index_of(Res, Off, Len, <<(Needle band 255):8>>, 0)};
                _ -> fallback
            end;
        {bin, _Ref, Bin, Off, Len} ->
            Sub = bin_part_fast(Bin, Off, Len),
            NeedleBin = case Needle of
                B when is_binary(B) -> B;
                I when is_integer(I) -> <<(I band 255):8>>;
                {ts_buf, _} -> get_bytes(Needle);
                {ts_typed_arr, _} -> get_bytes(Needle);
                _ -> fallback
            end,
            case NeedleBin of
                fallback -> fallback;
                <<>> -> {ok, 0};
                _ ->
                    case binary:match(Sub, NeedleBin) of
                        {Pos, _} -> {ok, Pos};
                        nomatch -> {ok, -1}
                    end
            end;
        none -> fallback
    end;
buf_call1(This, <<"includes">>, Needle) ->
    case buf_call1(This, <<"indexOf">>, Needle) of
        {ok, Pos} -> {ok, Pos =/= -1};
        fallback -> fallback
    end;
buf_call1(This, <<"fill">>, Val) when is_integer(Val) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, Off, Len} when Len > 0 ->
            _ = sunbeam_nif:mutbuf_fill(Res, Off, Off + Len, <<(Val band 255):8>>),
            {ok, This};
        {ok, _, _, 0} ->
            {ok, This};
        none -> fallback
    end;
buf_call1(This, <<"readUInt8">>, Off) when is_integer(Off) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} when Off >= 0, Off < Len ->
            {ok, sunbeam_nif:mutbuf_get_u8(Res, BaseOff + Off)};
        {bin, _Ref, Bin, BaseOff, Len} when Off >= 0, Off < Len ->
            {ok, binary:at(Bin, BaseOff + Off)};
        none -> fallback;
        _ ->
            ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>)
    end;
buf_call1(This, <<"readUint8">>, Off) ->
    buf_call1(This, <<"readUInt8">>, Off);
buf_call1(This, <<"readUInt16BE">>, Off) when is_integer(Off) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} when Off >= 0, Off + 2 =< Len ->
            {ok, sunbeam_nif:mutbuf_read_u16_be(Res, BaseOff + Off)};
        {bin, _Ref, Bin, BaseOff, Len} when Off >= 0, Off + 2 =< Len ->
            <<Val:16/big-unsigned>> = binary:part(Bin, BaseOff + Off, 2),
            {ok, Val};
        none -> fallback;
        _ ->
            ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>)
    end;
buf_call1(This, <<"readUInt16LE">>, Off) when is_integer(Off) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} when Off >= 0, Off + 2 =< Len ->
            {ok, sunbeam_nif:mutbuf_read_u16_le(Res, BaseOff + Off)};
        {bin, _Ref, Bin, BaseOff, Len} when Off >= 0, Off + 2 =< Len ->
            <<Val:16/little-unsigned>> = binary:part(Bin, BaseOff + Off, 2),
            {ok, Val};
        none -> fallback;
        _ ->
            ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>)
    end;
buf_call1(This, <<"readUInt32BE">>, Off) when is_integer(Off) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
            {ok, sunbeam_nif:mutbuf_read_u32_be(Res, BaseOff + Off)};
        {bin, _Ref, Bin, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
            <<Val:32/big-unsigned>> = binary:part(Bin, BaseOff + Off, 4),
            {ok, Val};
        none -> fallback;
        _ ->
            ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>)
    end;
buf_call1(This, <<"readUint32BE">>, Off) ->
    buf_call1(This, <<"readUInt32BE">>, Off);
buf_call1(This, <<"readUInt32LE">>, Off) when is_integer(Off) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
            {ok, sunbeam_nif:mutbuf_read_u32_le(Res, BaseOff + Off)};
        {bin, _Ref, Bin, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
            <<Val:32/little-unsigned>> = binary:part(Bin, BaseOff + Off, 4),
            {ok, Val};
        none -> fallback;
        _ ->
            ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>)
    end;
buf_call1(This, <<"readUint32LE">>, Off) ->
    buf_call1(This, <<"readUInt32LE">>, Off);
buf_call1(This, <<"readInt32BE">>, Off) when is_integer(Off) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
            {ok, sunbeam_nif:mutbuf_read_i32_be(Res, BaseOff + Off)};
        {bin, _Ref, Bin, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
            <<Val:32/big-signed>> = binary:part(Bin, BaseOff + Off, 4),
            {ok, Val};
        none -> fallback;
        _ ->
            ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>)
    end;
buf_call1(This, <<"readInt32LE">>, Off) when is_integer(Off) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
            {ok, sunbeam_nif:mutbuf_read_i32_le(Res, BaseOff + Off)};
        {bin, _Ref, Bin, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
            <<Val:32/little-signed>> = binary:part(Bin, BaseOff + Off, 4),
            {ok, Val};
        none -> fallback;
        _ ->
            ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>)
    end;
buf_call1(This, <<"subarray">>, Start) when is_integer(Start) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} ->
            S = normalize_slice_idx(Start, 0, Len),
            {ok, make_mutbuf_node_buffer(Res, BaseOff + S, max(0, Len - S))};
        {bin, Ref, _Bin, BaseOff, Len} ->
            S = normalize_slice_idx(Start, 0, Len),
            {ok, make_buf_view_on_ref(Ref, BaseOff + S, max(0, Len - S))};
        none -> fallback
    end;
buf_call1(This, <<"slice">>, Start) when is_integer(Start) ->
    buf_call1(This, <<"subarray">>, Start);
buf_call1(_, _, _) ->
    fallback.

buf_call2(This, <<"writeUInt8">>, Val, Off) when is_integer(Val), is_integer(Off) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, BaseOff, Len} when Off >= 0, Off < Len, Val >= 0, Val =< 255 ->
            _ = sunbeam_nif:mutbuf_set_u8(Res, BaseOff + Off, Val),
            {ok, Off + 1};
        {ok, _, _, _} -> fallback;
        none -> fallback
    end;
buf_call2(This, <<"writeUint8">>, Val, Off) ->
    buf_call2(This, <<"writeUInt8">>, Val, Off);
buf_call2(This, <<"writeUInt16BE">>, Val, Off) when is_integer(Val), is_integer(Off) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, BaseOff, Len} when Off >= 0, Off + 2 =< Len, Val >= 0, Val =< 65535 ->
            _ = sunbeam_nif:mutbuf_write_u16_be(Res, BaseOff + Off, Val),
            {ok, Off + 2};
        {ok, _, _, _} -> fallback;
        none -> fallback
    end;
buf_call2(This, <<"writeUInt16LE">>, Val, Off) when is_integer(Val), is_integer(Off) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, BaseOff, Len} when Off >= 0, Off + 2 =< Len, Val >= 0, Val =< 65535 ->
            _ = sunbeam_nif:mutbuf_write_u16_le(Res, BaseOff + Off, Val),
            {ok, Off + 2};
        {ok, _, _, _} -> fallback;
        none -> fallback
    end;
buf_call2(This, <<"writeUInt32BE">>, Val, Off) when is_integer(Val), is_integer(Off) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len, Val >= 0, Val =< 4294967295 ->
            _ = sunbeam_nif:mutbuf_write_u32_be(Res, BaseOff + Off, Val),
            {ok, Off + 4};
        {ok, _, _, _} -> fallback;
        none -> fallback
    end;
buf_call2(This, <<"writeUint32BE">>, Val, Off) ->
    buf_call2(This, <<"writeUInt32BE">>, Val, Off);
buf_call2(This, <<"writeUInt32LE">>, Val, Off) when is_integer(Val), is_integer(Off) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len, Val >= 0, Val =< 4294967295 ->
            _ = sunbeam_nif:mutbuf_write_u32_le(Res, BaseOff + Off, Val),
            {ok, Off + 4};
        {ok, _, _, _} -> fallback;
        none -> fallback
    end;
buf_call2(This, <<"writeUint32LE">>, Val, Off) ->
    buf_call2(This, <<"writeUInt32LE">>, Val, Off);
buf_call2(This, <<"writeInt32BE">>, Val, Off) when is_integer(Val), is_integer(Off) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len, Val >= -2147483648, Val =< 2147483647 ->
            _ = sunbeam_nif:mutbuf_write_u32_be(Res, BaseOff + Off, Val band 16#ffffffff),
            {ok, Off + 4};
        {ok, _, _, _} -> fallback;
        none -> fallback
    end;
buf_call2(This, <<"writeInt32LE">>, Val, Off) when is_integer(Val), is_integer(Off) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len, Val >= -2147483648, Val =< 2147483647 ->
            _ = sunbeam_nif:mutbuf_write_u32_le(Res, BaseOff + Off, Val band 16#ffffffff),
            {ok, Off + 4};
        {ok, _, _, _} -> fallback;
        none -> fallback
    end;
buf_call2(This, <<"set">>, Src, Off) when is_integer(Off), Off >= 0 ->
    case ensure_clean_mutbuf(This) of
        {ok, DstRes, DstBase, DstLen} ->
            case get_mutbuf_view(Src) of
                {ok, SrcRes, SrcBase, SrcLen} when Off + SrcLen =< DstLen ->
                    if SrcLen > 0 -> _ = sunbeam_nif:mutbuf_copy(SrcRes, DstRes, DstBase + Off, SrcBase, SrcBase + SrcLen), ok; true -> ok end,
                    {ok, undefined};
                none when is_tuple(Src) andalso (element(1, Src) =:= ts_buf orelse element(1, Src) =:= ts_typed_arr) ->
                    SrcBin = get_bytes(Src),
                    SrcLen = byte_size(SrcBin),
                    case Off + SrcLen =< DstLen of
                        true ->
                            if SrcLen > 0 -> _ = sunbeam_nif:mutbuf_write_bytes(DstRes, DstBase + Off, SrcBin), ok; true -> ok end,
                            {ok, undefined};
                        false ->
                            fallback
                    end;
                _ ->
                    fallback
            end;
        none ->
            fallback
    end;
buf_call2(This, <<"subarray">>, Start, End) when is_integer(Start), is_integer(End) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} ->
            S = normalize_slice_idx(Start, 0, Len),
            E = normalize_slice_idx(End, Len, Len),
            {ok, make_mutbuf_node_buffer(Res, BaseOff + S, max(0, E - S))};
        {bin, Ref, _Bin, BaseOff, Len} ->
            S = normalize_slice_idx(Start, 0, Len),
            E = normalize_slice_idx(End, Len, Len),
            {ok, make_buf_view_on_ref(Ref, BaseOff + S, max(0, E - S))};
        none -> fallback
    end;
buf_call2(This, <<"slice">>, Start, End) when is_integer(Start), is_integer(End) ->
    buf_call2(This, <<"subarray">>, Start, End);
buf_call2(_, _, _, _) ->
    fallback.

buf_call3(This, <<"toString">>, Enc, Start, End) when is_integer(Start), is_integer(End) ->
    case get_clean_buf(This) of
        {mut, Res, BaseOff, Len} ->
            S = clamp_index(Start, Len),
            E = clamp_index(End, Len),
            SubLen = max(0, E - S),
            case SubLen of
                0 -> {ok, <<>>};
                _ ->
                    case Enc of
                        <<"hex">> -> {ok, sunbeam_nif:mutbuf_hex_encode(Res, BaseOff + S, SubLen)};
                        <<"base64">> -> {ok, sunbeam_nif:mutbuf_b64_encode(Res, BaseOff + S, SubLen, false)};
                        <<"base64url">> -> {ok, sunbeam_nif:mutbuf_b64_encode(Res, BaseOff + S, SubLen, true)};
                        <<"utf8">> -> {ok, sunbeam_nif:utf8_valid_replace(sunbeam_nif:mutbuf_to_bin(Res, BaseOff + S, SubLen))};
                        <<"utf-8">> -> {ok, sunbeam_nif:utf8_valid_replace(sunbeam_nif:mutbuf_to_bin(Res, BaseOff + S, SubLen))};
                        _ -> fallback
                    end
            end;
        {bin, _Ref, Bin, BaseOff, Len} ->
            S = clamp_index(Start, Len),
            E = clamp_index(End, Len),
            SubLen = max(0, E - S),
            case SubLen of
                0 -> {ok, <<>>};
                _ ->
                    Sub = binary:part(Bin, BaseOff + S, SubLen),
                    case Enc of
                        <<"utf8">> -> {ok, decode_utf8_fast(Sub)};
                        <<"utf-8">> -> {ok, decode_utf8_fast(Sub)};
                        <<"hex">> -> {ok, ?H:decode_bytes(Sub, <<"hex">>)};
                        <<"base64">> -> {ok, ?H:decode_bytes(Sub, <<"base64">>)};
                        <<"base64url">> -> {ok, ?H:decode_bytes(Sub, <<"base64url">>)};
                        _ -> fallback
                    end
            end;
        none -> fallback
    end;
buf_call3(This, <<"fill">>, Val, Start, End) when is_integer(Val), is_integer(Start), is_integer(End) ->
    case ensure_clean_mutbuf(This) of
        {ok, Res, BaseOff, Len} ->
            S = clamp_index(Start, Len),
            E = clamp_index(End, Len),
            if E > S -> _ = sunbeam_nif:mutbuf_fill(Res, BaseOff + S, BaseOff + E, <<(Val band 255):8>>), ok; true -> ok end,
            {ok, This};
        none -> fallback
    end;
buf_call3(_, _, _, _, _) ->
    fallback.

install_buffer_methods(Ctor) ->
    %% toString(encoding?, start?, end?)
    ?H:method(Ctor, <<"toString">>, fun(This, Args) ->
        EncRaw = ?H:arg(Args, 0),
        Enc = case ?H:is_nullish(EncRaw) of
            true -> <<"utf8">>;
            false -> ?H:to_bin(EncRaw)
        end,
        case get_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} ->
                Start = clamp_index(?H:to_int(?H:arg(Args, 1), 0), Len),
                End = clamp_index(?H:to_int(?H:arg(Args, 2), Len), Len),
                SubLen = max(0, End - Start),
                case SubLen of
                    0 -> <<>>;
                    _ ->
                        case Enc of
                            <<"hex">> -> sunbeam_nif:mutbuf_hex_encode(Res, BaseOff + Start, SubLen);
                            <<"base64">> -> sunbeam_nif:mutbuf_b64_encode(Res, BaseOff + Start, SubLen, false);
                            <<"base64url">> -> sunbeam_nif:mutbuf_b64_encode(Res, BaseOff + Start, SubLen, true);
                            <<"utf8">> -> sunbeam_nif:utf8_valid_replace(sunbeam_nif:mutbuf_to_bin(Res, BaseOff + Start, SubLen));
                            <<"utf-8">> -> sunbeam_nif:utf8_valid_replace(sunbeam_nif:mutbuf_to_bin(Res, BaseOff + Start, SubLen));
                            _ -> ?H:decode_bytes(sunbeam_nif:mutbuf_to_bin(Res, BaseOff + Start, SubLen), Enc)
                        end
                end;
            none ->
                Bin = get_bytes(This),
                Len = byte_size(Bin),
                Start = clamp_index(?H:to_int(?H:arg(Args, 1), 0), Len),
                End = clamp_index(?H:to_int(?H:arg(Args, 2), Len), Len),
                Sub = slice_bin(Bin, Start, End),
                ?H:decode_bytes(Sub, Enc)
        end
    end),
    %% slice / subarray (true zero-copy shared backing view!)
    SliceFn = fun(This, Args) ->
        case get_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} ->
                Start = normalize_slice_idx(?H:arg(Args, 0), 0, Len),
                End = normalize_slice_idx(?H:arg(Args, 1), Len, Len),
                SubLen = max(0, End - Start),
                make_mutbuf_node_buffer(Res, BaseOff + Start, SubLen);
            none ->
                Bin = get_bytes(This),
                Len = byte_size(Bin),
                Start = normalize_slice_idx(?H:arg(Args, 0), 0, Len),
                End = normalize_slice_idx(?H:arg(Args, 1), Len, Len),
                SubLen = max(0, End - Start),
                make_shared_slice_view(This, Start, SubLen)
        end
    end,
    ?H:method(Ctor, <<"slice">>, SliceFn),
    ?H:method(Ctor, <<"subarray">>, SliceFn),

    %% TypedArray getters: buffer, byteOffset
    ?H:class_getter(Ctor, <<"buffer">>, fun(This, _) ->
        case This of
            {ts_buf, Ref} ->
                case sunbeam_js:get_heap(Ref) of
                    #{mutbuf := Res} ->
                        make_mutbuf_array_buffer(Res);
                    #{bin := Bin} = Entry ->
                        case promote_ref_to_mutbuf(Ref, Entry) of
                            {ok, Res} -> make_mutbuf_array_buffer(Res);
                            none -> sunbeam_builtins:buf_new(Bin, array_buffer)
                        end;
                    _ ->
                        sunbeam_builtins:buf_new(get_bytes(This), array_buffer)
                end;
            _ ->
                sunbeam_builtins:buf_new(get_bytes(This), array_buffer)
        end
    end),
    ?H:class_getter(Ctor, <<"byteOffset">>, fun(This, _) ->
        case This of
            {ts_buf, Ref} ->
                case sunbeam_js:get_heap(Ref) of
                    #{byte_offset := Off} -> Off;
                    _ -> 0
                end;
            _ -> 0
        end
    end),
    %% TypedArray.prototype.set(source, offset?)
    ?H:method(Ctor, <<"set">>, fun(This, Args) ->
        Src = ?H:arg(Args, 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        case {ensure_mutbuf_view(This), get_mutbuf_view(Src)} of
            {{ok, DstRes, DstBase, DstLen}, {ok, SrcRes, SrcBase, SrcLen}} ->
                if
                    Off < 0 orelse Off + SrcLen > DstLen ->
                        ?H:throw_range_error(<<"offset is out of bounds">>);
                    SrcLen =:= 0 ->
                        undefined;
                    true ->
                        _ = sunbeam_nif:mutbuf_copy(SrcRes, DstRes, DstBase + Off, SrcBase, SrcBase + SrcLen),
                        undefined
                end;
            _ ->
                SrcBin = case Src of
                    {ts_arr, _} ->
                        <<<<(?H:to_int(E, 0) band 16#ff):8>> || E <- ?H:arr_to_list(Src)>>;
                    _ ->
                        get_bytes(Src)
                end,
                SrcLen = byte_size(SrcBin),
                case ensure_mutbuf_view(This) of
                    {ok, DstRes, DstBase, DstLen} ->
                        if
                            Off < 0 orelse Off + SrcLen > DstLen ->
                                ?H:throw_range_error(<<"offset is out of bounds">>);
                            SrcLen =:= 0 ->
                                undefined;
                            true ->
                                _ = sunbeam_nif:mutbuf_write_bytes(DstRes, DstBase + Off, SrcBin),
                                undefined
                        end;
                    none ->
                        DstBin = get_bytes(This),
                        DstLen = byte_size(DstBin),
                        if
                            Off < 0 orelse Off + SrcLen > DstLen ->
                                ?H:throw_range_error(<<"offset is out of bounds">>);
                            SrcLen =:= 0 ->
                                undefined;
                            true ->
                                Prefix = binary:part(DstBin, 0, Off),
                                Suffix = binary:part(DstBin, Off + SrcLen, DstLen - Off - SrcLen),
                                set_bytes(This, <<Prefix/binary, SrcBin/binary, Suffix/binary>>),
                                undefined
                        end
                end
        end
    end),
    %% copy(target, targetStart?, sourceStart?, sourceEnd?)
    ?H:method(Ctor, <<"copy">>, fun(This, Args) ->
        Target = ?H:arg(Args, 0),
        case {get_mutbuf_view(This), ensure_mutbuf_view(Target)} of
            {{ok, SrcRes, SrcBase, SrcLen}, {ok, DstRes, DstBase, TgtLen}} ->
                TgtStart = clamp_index(?H:to_int(?H:arg(Args, 1), 0), TgtLen),
                SrcStart = clamp_index(?H:to_int(?H:arg(Args, 2), 0), SrcLen),
                SrcEnd = clamp_index(?H:to_int(?H:arg(Args, 3), SrcLen), SrcLen),
                CopyLen = max(0, min(SrcEnd - SrcStart, TgtLen - TgtStart)),
                case CopyLen of
                    0 -> 0;
                    _ -> sunbeam_nif:mutbuf_copy(SrcRes, DstRes, DstBase + TgtStart, SrcBase + SrcStart, SrcBase + SrcStart + CopyLen)
                end;
            {none, {ok, DstRes, DstBase, TgtLen}} ->
                Src = get_bytes(This),
                SrcLen = byte_size(Src),
                TgtStart = clamp_index(?H:to_int(?H:arg(Args, 1), 0), TgtLen),
                SrcStart = clamp_index(?H:to_int(?H:arg(Args, 2), 0), SrcLen),
                SrcEnd = clamp_index(?H:to_int(?H:arg(Args, 3), SrcLen), SrcLen),
                CopyLen = max(0, min(SrcEnd - SrcStart, TgtLen - TgtStart)),
                case CopyLen of
                    0 -> 0;
                    _ ->
                        Chunk = binary:part(Src, SrcStart, CopyLen),
                        sunbeam_nif:mutbuf_write_bytes(DstRes, DstBase + TgtStart, Chunk)
                end;
            _ ->
                Src = get_bytes(This),
                TgtBin = get_bytes(Target),
                SrcLen = byte_size(Src),
                TgtLen = byte_size(TgtBin),
                TgtStart = clamp_index(?H:to_int(?H:arg(Args, 1), 0), TgtLen),
                SrcStart = clamp_index(?H:to_int(?H:arg(Args, 2), 0), SrcLen),
                SrcEnd = clamp_index(?H:to_int(?H:arg(Args, 3), SrcLen), SrcLen),
                CopyLen = max(0, min(SrcEnd - SrcStart, TgtLen - TgtStart)),
                case CopyLen of
                    0 -> 0;
                    _ ->
                        Chunk = binary:part(Src, SrcStart, CopyLen),
                        NewTgt = patch_bin(TgtBin, TgtStart, Chunk),
                        set_bytes(Target, NewTgt),
                        CopyLen
                end
        end
    end),

    %% write(string, offset?, length?, encoding?)
    ?H:method(Ctor, <<"write">>, fun(This, Args) ->
        Str = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, BinLen} ->
                {Offset, MaxLen, Enc} = parse_write_args(Args, BinLen),
                Encoded = ?H:encode_bytes(Str, Enc),
                Avail = max(0, min(MaxLen, BinLen - Offset)),
                WriteLen = min(byte_size(Encoded), Avail),
                case WriteLen of
                    0 -> 0;
                    _ ->
                        Chunk = if WriteLen =:= byte_size(Encoded) -> Encoded; true -> binary:part(Encoded, 0, WriteLen) end,
                        sunbeam_nif:mutbuf_write_bytes(Res, BaseOff + Offset, Chunk)
                end;
            none ->
                Bin = get_bytes(This),
                BinLen = byte_size(Bin),
                {Offset, MaxLen, Enc} = parse_write_args(Args, BinLen),
                Encoded = ?H:encode_bytes(Str, Enc),
                Avail = max(0, min(MaxLen, BinLen - Offset)),
                WriteLen = min(byte_size(Encoded), Avail),
                case WriteLen of
                    0 -> 0;
                    _ ->
                        Chunk = binary:part(Encoded, 0, WriteLen),
                        set_bytes(This, patch_bin(Bin, Offset, Chunk)),
                        WriteLen
                end
        end
    end),

    %% equals(other)
    ?H:method(Ctor, <<"equals">>, fun(This, Args) ->
        Other = ?H:arg(Args, 0),
        assert_buf_or_u8(<<"otherBuffer">>, Other),
        case {get_mutbuf_view(This), get_mutbuf_view(Other)} of
            {{ok, R1, O1, L1}, {ok, R2, O2, L2}} ->
                sunbeam_nif:mutbuf_equals(R1, O1, L1, R2, O2, L2);
            _ ->
                get_bytes(This) =:= get_bytes(Other)
        end
    end),

    %% compare(other, targetStart?, targetEnd?, sourceStart?, sourceEnd?)
    ?H:method(Ctor, <<"compare">>, fun(This, Args) ->
        Other = ?H:arg(Args, 0),
        assert_buf_or_u8(<<"target">>, Other),
        case {get_mutbuf_view(This), get_mutbuf_view(Other)} of
            {{ok, R1, O1, L1}, {ok, R2, O2, L2}} ->
                TgtStart = clamp_index(?H:to_int(?H:arg(Args, 1), 0), L2),
                TgtEnd = clamp_index(?H:to_int(?H:arg(Args, 2), L2), L2),
                SrcStart = clamp_index(?H:to_int(?H:arg(Args, 3), 0), L1),
                SrcEnd = clamp_index(?H:to_int(?H:arg(Args, 4), L1), L1),
                sunbeam_nif:mutbuf_compare(R1, O1 + SrcStart, max(0, SrcEnd - SrcStart), R2, O2 + TgtStart, max(0, TgtEnd - TgtStart));
            _ ->
                Src = get_bytes(This),
                Tgt = get_bytes(Other),
                TgtStart = clamp_index(?H:to_int(?H:arg(Args, 1), 0), byte_size(Tgt)),
                TgtEnd = clamp_index(?H:to_int(?H:arg(Args, 2), byte_size(Tgt)), byte_size(Tgt)),
                SrcStart = clamp_index(?H:to_int(?H:arg(Args, 3), 0), byte_size(Src)),
                SrcEnd = clamp_index(?H:to_int(?H:arg(Args, 4), byte_size(Src)), byte_size(Src)),
                compare_bins(slice_bin(Src, SrcStart, SrcEnd), slice_bin(Tgt, TgtStart, TgtEnd))
        end
    end),

    %% indexOf / lastIndexOf / includes
    ?H:method(Ctor, <<"indexOf">>, fun(This, Args) ->
        do_index_of_obj(This, Args, first)
    end),
    ?H:method(Ctor, <<"lastIndexOf">>, fun(This, Args) ->
        do_index_of(get_bytes(This), Args, last)
    end),
    ?H:method(Ctor, <<"includes">>, fun(This, Args) ->
        do_index_of_obj(This, Args, first) =/= -1
    end),

    %% fill(value, offset?, end?, encoding?)
    ?H:method(Ctor, <<"fill">>, fun(This, Args) ->
        Val = ?H:arg(Args, 0, 0),
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} ->
                {Off, End, Enc} = parse_fill_args(Args, Len),
                if
                    End > Off ->
                        Pat = fill_pattern_bytes(Val, Enc),
                        _ = sunbeam_nif:mutbuf_fill(Res, BaseOff + Off, BaseOff + End, Pat),
                        ok;
                    true -> ok
                end,
                This;
            none ->
                Bin = get_bytes(This),
                Len = byte_size(Bin),
                {Off, End, Enc} = parse_fill_args(Args, Len),
                NewBin = fill_binary(Bin, Val, Off, End, Enc),
                set_bytes(This, NewBin),
                This
        end
    end),

    %% swap16 / swap32 / swap64
    ?H:method(Ctor, <<"swap16">>, fun(This, _Args) ->
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} ->
                case Len rem 2 of
                    0 -> _ = sunbeam_nif:mutbuf_swap16(Res, BaseOff, Len), This;
                    _ -> ?H:throw_range_error(<<"Buffer size must be a multiple of 16-bits">>)
                end;
            none ->
                Bin = get_bytes(This),
                case byte_size(Bin) rem 2 of
                    0 ->
                        Swapped = case ?H:nif_loaded() of
                            true -> sunbeam_nif:buf_swap16(Bin);
                            false -> <<<<B, A>> || <<A:8, B:8>> <= Bin>>
                        end,
                        set_bytes(This, Swapped),
                        This;
                    _ ->
                        ?H:throw_range_error(<<"Buffer size must be a multiple of 16-bits">>)
                end
        end
    end),
    ?H:method(Ctor, <<"swap32">>, fun(This, _Args) ->
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} ->
                case Len rem 4 of
                    0 -> _ = sunbeam_nif:mutbuf_swap32(Res, BaseOff, Len), This;
                    _ -> ?H:throw_range_error(<<"Buffer size must be a multiple of 32-bits">>)
                end;
            none ->
                Bin = get_bytes(This),
                case byte_size(Bin) rem 4 of
                    0 ->
                        Swapped = case ?H:nif_loaded() of
                            true -> sunbeam_nif:buf_swap32(Bin);
                            false -> <<<<D, C, B, A>> || <<A:8, B:8, C:8, D:8>> <= Bin>>
                        end,
                        set_bytes(This, Swapped),
                        This;
                    _ ->
                        ?H:throw_range_error(<<"Buffer size must be a multiple of 32-bits">>)
                end
        end
    end),
    ?H:method(Ctor, <<"swap64">>, fun(This, _Args) ->
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} ->
                case Len rem 8 of
                    0 -> _ = sunbeam_nif:mutbuf_swap64(Res, BaseOff, Len), This;
                    _ -> ?H:throw_range_error(<<"Buffer size must be a multiple of 64-bits">>)
                end;
            none ->
                Bin = get_bytes(This),
                case byte_size(Bin) rem 8 of
                    0 ->
                        Swapped = case ?H:nif_loaded() of
                            true -> sunbeam_nif:buf_swap64(Bin);
                            false -> <<<<H, G, F, E, D, C, B, A>> || <<A:8, B:8, C:8, D:8, E:8, F:8, G:8, H:8>> <= Bin>>
                        end,
                        set_bytes(This, Swapped),
                        This;
                    _ ->
                        ?H:throw_range_error(<<"Buffer size must be a multiple of 64-bits">>)
                end
        end
    end),

    %% toJSON()
    ?H:method(Ctor, <<"toJSON">>, fun(This, _Args) ->
        Bin = get_bytes(This),
        ?H:new_obj([
            {<<"type">>, <<"Buffer">>},
            {<<"data">>, ?H:list_to_arr(binary_to_list(Bin))}
        ])
    end),

    %% Numeric readers
    install_numeric_readers(Ctor),
    %% Numeric writers
    install_numeric_writers(Ctor),

    %% Iteration helpers
    ?H:method(Ctor, <<"values">>, fun(This, _Args) ->
        ?H:list_to_arr(binary_to_list(get_bytes(This)))
    end),
    ?H:method(Ctor, <<"keys">>, fun(This, _Args) ->
        Len = byte_size(get_bytes(This)),
        case Len of
            0 -> ?H:list_to_arr([]);
            _ -> ?H:list_to_arr(lists:seq(0, Len - 1))
        end
    end),
    ?H:method(Ctor, <<"entries">>, fun(This, _Args) ->
        Bytes = binary_to_list(get_bytes(This)),
        {Pairs, _} = lists:mapfoldl(fun(B, I) -> {?H:list_to_arr([I, B]), I + 1} end, 0, Bytes),
        ?H:list_to_arr(Pairs)
    end),
    IterSym = sunbeam_builtins:well_known_symbol(iterator),
    ?H:method(Ctor, IterSym, fun(This, _Args) ->
        make_byte_iterator(binary_to_list(get_bytes(This)))
    end),
    ok.

make_byte_iterator(Bytes) ->
    Ref = ?H:state_new(Bytes),
    Iter = ?H:new_obj([]),
    ?H:set(Iter, <<"next">>, ?H:fn(fun(_, _) ->
        case ?H:state_get(Ref, []) of
            [H | T] ->
                ?H:state_put(Ref, T),
                ?H:new_obj([{<<"value">>, H}, {<<"done">>, false}]);
            [] ->
                ?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}])
        end
    end, <<"next">>, 0)),
    IterSym = sunbeam_builtins:well_known_symbol(iterator),
    ?H:set(Iter, IterSym, ?H:fn(fun(Self, _) -> Self end, <<"[Symbol.iterator]">>, 0)),
    Iter.

make_shared_slice_view({ts_buf, BRef}, Start, SubLen) ->
    make_buf_view_on_ref(BRef, Start, SubLen);
make_shared_slice_view({ts_typed_arr, TRef}, Start, SubLen) ->
    case sunbeam_js:get_heap(TRef) of
        #{buf_ref := BRef, byte_offset := BaseOff} ->
            make_buf_view_on_ref(BRef, BaseOff + Start, SubLen);
        _ ->
            from_binary(<<>>)
    end;
make_shared_slice_view(This, Start, SubLen) ->
    from_binary(slice_bin(get_bytes(This), Start, Start + SubLen)).

make_buf_view_on_ref(BRef, ByteOffset, Len) ->
    Ref = sunbeam_js:alloc_ref(),
    Proto = buffer_proto(),
    Entry = #{
        type => typed_arr,
        kind => uint8,
        buf_ref => BRef,
        byte_offset => ByteOffset,
        length => Len,
        is_node_buffer => true,
        props => #{},
        order => [],
        proto => Proto,
        extensible => true
    },
    sunbeam_js:put_heap_new(Ref, Entry),
    {ts_typed_arr, Ref}.

install_numeric_readers(Ctor) ->
    ReadU8 = fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        case get_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off < Len ->
                sunbeam_nif:mutbuf_get_u8(Res, BaseOff + Off);
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>);
            none ->
                <<Val:8/unsigned>> = read_slice(This, Off, 1),
                Val
        end
    end,
    ?H:method(Ctor, <<"readUInt8">>, ReadU8),
    ?H:method(Ctor, <<"readUint8">>, ReadU8),

    ?H:method(Ctor, <<"readInt8">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        <<Val:8/signed>> = read_slice(This, Off, 1),
        Val
    end),

    ReadU16BE = fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        case get_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 2 =< Len ->
                sunbeam_nif:mutbuf_read_u16_be(Res, BaseOff + Off);
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>);
            none ->
                <<Val:16/big-unsigned>> = read_slice(This, Off, 2),
                Val
        end
    end,
    ?H:method(Ctor, <<"readUInt16BE">>, ReadU16BE),
    ?H:method(Ctor, <<"readUint16BE">>, ReadU16BE),

    ReadU16LE = fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        case get_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 2 =< Len ->
                sunbeam_nif:mutbuf_read_u16_le(Res, BaseOff + Off);
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>);
            none ->
                <<Val:16/little-unsigned>> = read_slice(This, Off, 2),
                Val
        end
    end,
    ?H:method(Ctor, <<"readUInt16LE">>, ReadU16LE),
    ?H:method(Ctor, <<"readUint16LE">>, ReadU16LE),

    ?H:method(Ctor, <<"readInt16BE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        <<Val:16/big-signed>> = read_slice(This, Off, 2),
        Val
    end),
    ?H:method(Ctor, <<"readInt16LE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        <<Val:16/little-signed>> = read_slice(This, Off, 2),
        Val
    end),

    ReadU32BE = fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        case get_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
                sunbeam_nif:mutbuf_read_u32_be(Res, BaseOff + Off);
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>);
            none ->
                <<Val:32/big-unsigned>> = read_slice(This, Off, 4),
                Val
        end
    end,
    ?H:method(Ctor, <<"readUInt32BE">>, ReadU32BE),
    ?H:method(Ctor, <<"readUint32BE">>, ReadU32BE),

    ReadU32LE = fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        case get_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
                sunbeam_nif:mutbuf_read_u32_le(Res, BaseOff + Off);
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>);
            none ->
                <<Val:32/little-unsigned>> = read_slice(This, Off, 4),
                Val
        end
    end,
    ?H:method(Ctor, <<"readUInt32LE">>, ReadU32LE),
    ?H:method(Ctor, <<"readUint32LE">>, ReadU32LE),

    ?H:method(Ctor, <<"readInt32BE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        case get_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
                sunbeam_nif:mutbuf_read_i32_be(Res, BaseOff + Off);
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>);
            none ->
                <<Val:32/big-signed>> = read_slice(This, Off, 4),
                Val
        end
    end),
    ?H:method(Ctor, <<"readInt32LE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        case get_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
                sunbeam_nif:mutbuf_read_i32_le(Res, BaseOff + Off);
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>);
            none ->
                <<Val:32/little-signed>> = read_slice(This, Off, 4),
                Val
        end
    end),

    ReadUBE = fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        ByteLen = ?H:to_int(?H:arg(Args, 1), 1),
        Bits = ByteLen * 8,
        <<Val:Bits/big-unsigned>> = read_slice(This, Off, ByteLen),
        Val
    end,
    ?H:method(Ctor, <<"readUIntBE">>, ReadUBE),
    ?H:method(Ctor, <<"readUintBE">>, ReadUBE),

    ReadULE = fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        ByteLen = ?H:to_int(?H:arg(Args, 1), 1),
        Bits = ByteLen * 8,
        <<Val:Bits/little-unsigned>> = read_slice(This, Off, ByteLen),
        Val
    end,
    ?H:method(Ctor, <<"readUIntLE">>, ReadULE),
    ?H:method(Ctor, <<"readUintLE">>, ReadULE),

    ?H:method(Ctor, <<"readIntBE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        ByteLen = ?H:to_int(?H:arg(Args, 1), 1),
        Bits = ByteLen * 8,
        <<Val:Bits/big-signed>> = read_slice(This, Off, ByteLen),
        Val
    end),
    ?H:method(Ctor, <<"readIntLE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        ByteLen = ?H:to_int(?H:arg(Args, 1), 1),
        Bits = ByteLen * 8,
        <<Val:Bits/little-signed>> = read_slice(This, Off, ByteLen),
        Val
    end),

    ?H:method(Ctor, <<"readFloatBE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        decode_float32_be(read_slice(This, Off, 4))
    end),
    ?H:method(Ctor, <<"readFloatLE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        decode_float32_le(read_slice(This, Off, 4))
    end),
    ?H:method(Ctor, <<"readDoubleBE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        decode_float64_be(read_slice(This, Off, 8))
    end),
    ?H:method(Ctor, <<"readDoubleLE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        decode_float64_le(read_slice(This, Off, 8))
    end),

    ReadBU64BE = fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        <<Val:64/big-unsigned>> = read_slice(This, Off, 8),
        {ts_bigint, Val}
    end,
    ?H:method(Ctor, <<"readBigUInt64BE">>, ReadBU64BE),
    ?H:method(Ctor, <<"readBigUint64BE">>, ReadBU64BE),

    ReadBU64LE = fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        <<Val:64/little-unsigned>> = read_slice(This, Off, 8),
        {ts_bigint, Val}
    end,
    ?H:method(Ctor, <<"readBigUInt64LE">>, ReadBU64LE),
    ?H:method(Ctor, <<"readBigUint64LE">>, ReadBU64LE),

    ?H:method(Ctor, <<"readBigInt64BE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        <<Val:64/big-signed>> = read_slice(This, Off, 8),
        {ts_bigint, Val}
    end),
    ?H:method(Ctor, <<"readBigInt64LE">>, fun(This, Args) ->
        Off = ?H:to_int(?H:arg(Args, 0), 0),
        <<Val:64/little-signed>> = read_slice(This, Off, 8),
        {ts_bigint, Val}
    end),
    ok.

install_numeric_writers(Ctor) ->
    WriteU8 = fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off < Len ->
                _ = sunbeam_nif:mutbuf_set_u8(Res, BaseOff + Off, V band 16#ff),
                Off + 1;
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to write outside buffer bounds">>);
            none ->
                write_slice(This, Off, <<V:8/unsigned>>)
        end
    end,
    ?H:method(Ctor, <<"writeUInt8">>, WriteU8),
    ?H:method(Ctor, <<"writeUint8">>, WriteU8),

    ?H:method(Ctor, <<"writeInt8">>, fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, <<V:8/signed>>)
    end),

    WriteU16BE = fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 2 =< Len ->
                _ = sunbeam_nif:mutbuf_write_u16_be(Res, BaseOff + Off, V band 16#ffff),
                Off + 2;
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to write outside buffer bounds">>);
            none ->
                write_slice(This, Off, <<V:16/big-unsigned>>)
        end
    end,
    ?H:method(Ctor, <<"writeUInt16BE">>, WriteU16BE),
    ?H:method(Ctor, <<"writeUint16BE">>, WriteU16BE),

    WriteU16LE = fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 2 =< Len ->
                _ = sunbeam_nif:mutbuf_write_u16_le(Res, BaseOff + Off, V band 16#ffff),
                Off + 2;
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to write outside buffer bounds">>);
            none ->
                write_slice(This, Off, <<V:16/little-unsigned>>)
        end
    end,
    ?H:method(Ctor, <<"writeUInt16LE">>, WriteU16LE),
    ?H:method(Ctor, <<"writeUint16LE">>, WriteU16LE),

    ?H:method(Ctor, <<"writeInt16BE">>, fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, <<V:16/big-signed>>)
    end),
    ?H:method(Ctor, <<"writeInt16LE">>, fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, <<V:16/little-signed>>)
    end),

    WriteU32BE = fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
                _ = sunbeam_nif:mutbuf_write_u32_be(Res, BaseOff + Off, V band 16#ffffffff),
                Off + 4;
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to write outside buffer bounds">>);
            none ->
                write_slice(This, Off, <<V:32/big-unsigned>>)
        end
    end,
    ?H:method(Ctor, <<"writeUInt32BE">>, WriteU32BE),
    ?H:method(Ctor, <<"writeUint32BE">>, WriteU32BE),

    WriteU32LE = fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        case ensure_mutbuf_view(This) of
            {ok, Res, BaseOff, Len} when Off >= 0, Off + 4 =< Len ->
                _ = sunbeam_nif:mutbuf_write_u32_le(Res, BaseOff + Off, V band 16#ffffffff),
                Off + 4;
            {ok, _, _, _} ->
                ?H:throw_range_error(<<"Attempt to write outside buffer bounds">>);
            none ->
                write_slice(This, Off, <<V:32/little-unsigned>>)
        end
    end,
    ?H:method(Ctor, <<"writeUInt32LE">>, WriteU32LE),
    ?H:method(Ctor, <<"writeUint32LE">>, WriteU32LE),

    ?H:method(Ctor, <<"writeInt32BE">>, fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, <<V:32/big-signed>>)
    end),
    ?H:method(Ctor, <<"writeInt32LE">>, fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, <<V:32/little-signed>>)
    end),

    WriteUBE = fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        ByteLen = ?H:to_int(?H:arg(Args, 2), 1),
        Bits = ByteLen * 8,
        write_slice(This, Off, <<V:Bits/big-unsigned>>)
    end,
    ?H:method(Ctor, <<"writeUIntBE">>, WriteUBE),
    ?H:method(Ctor, <<"writeUintBE">>, WriteUBE),

    WriteULE = fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        ByteLen = ?H:to_int(?H:arg(Args, 2), 1),
        Bits = ByteLen * 8,
        write_slice(This, Off, <<V:Bits/little-unsigned>>)
    end,
    ?H:method(Ctor, <<"writeUIntLE">>, WriteULE),
    ?H:method(Ctor, <<"writeUintLE">>, WriteULE),

    ?H:method(Ctor, <<"writeIntBE">>, fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        ByteLen = ?H:to_int(?H:arg(Args, 2), 1),
        Bits = ByteLen * 8,
        write_slice(This, Off, <<V:Bits/big-signed>>)
    end),
    ?H:method(Ctor, <<"writeIntLE">>, fun(This, Args) ->
        V = ?H:to_int(?H:arg(Args, 0), 0),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        ByteLen = ?H:to_int(?H:arg(Args, 2), 1),
        Bits = ByteLen * 8,
        write_slice(This, Off, <<V:Bits/little-signed>>)
    end),

    ?H:method(Ctor, <<"writeFloatBE">>, fun(This, Args) ->
        V = float_arg(?H:arg(Args, 0)),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, encode_float32_be(V))
    end),
    ?H:method(Ctor, <<"writeFloatLE">>, fun(This, Args) ->
        V = float_arg(?H:arg(Args, 0)),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, encode_float32_le(V))
    end),
    ?H:method(Ctor, <<"writeDoubleBE">>, fun(This, Args) ->
        V = float_arg(?H:arg(Args, 0)),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, encode_float64_be(V))
    end),
    ?H:method(Ctor, <<"writeDoubleLE">>, fun(This, Args) ->
        V = float_arg(?H:arg(Args, 0)),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, encode_float64_le(V))
    end),

    WriteBU64BE = fun(This, Args) ->
        V = bigint_arg(?H:arg(Args, 0)),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, <<V:64/big-unsigned>>)
    end,
    ?H:method(Ctor, <<"writeBigUInt64BE">>, WriteBU64BE),
    ?H:method(Ctor, <<"writeBigUint64BE">>, WriteBU64BE),

    WriteBU64LE = fun(This, Args) ->
        V = bigint_arg(?H:arg(Args, 0)),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, <<V:64/little-unsigned>>)
    end,
    ?H:method(Ctor, <<"writeBigUInt64LE">>, WriteBU64LE),
    ?H:method(Ctor, <<"writeBigUint64LE">>, WriteBU64LE),

    ?H:method(Ctor, <<"writeBigInt64BE">>, fun(This, Args) ->
        V = bigint_arg(?H:arg(Args, 0)),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, <<V:64/big-signed>>)
    end),
    ?H:method(Ctor, <<"writeBigInt64LE">>, fun(This, Args) ->
        V = bigint_arg(?H:arg(Args, 0)),
        Off = ?H:to_int(?H:arg(Args, 1), 0),
        write_slice(This, Off, <<V:64/little-signed>>)
    end),
    ok.

%%====================================================================
%% Blob & File Web API Classes
%%====================================================================

blob_ctor() ->
    case ?H:state_get(ctor_blob) of
        undefined ->
            Ctor = ?H:ctor(<<"Blob">>, fun(This, Args) ->
                Sources = ?H:arr_to_list(?H:arg(Args, 0, [])),
                Opts = ?H:arg(Args, 1),
                Type = case ?H:is_nullish(Opts) of
                    true -> <<>>;
                    false -> string:lowercase(?H:to_bin(?H:get(Opts, <<"type">>, <<>>)))
                end,
                Bin = iolist_to_binary([blob_part_to_bin(P) || P <- Sources]),
                ?H:obj_state_put(blob_bytes, This, Bin),
                ?H:set(This, <<"size">>, byte_size(Bin)),
                ?H:set(This, <<"type">>, Type),
                This
            end, undefined),
            ?H:method(Ctor, <<"text">>, fun(This, _Args) ->
                Bin = ?H:obj_state_get(blob_bytes, This, <<>>),
                ?H:resolved_promise(?H:decode_bytes(Bin, <<"utf8">>))
            end),
            ?H:method(Ctor, <<"arrayBuffer">>, fun(This, _Args) ->
                Bin = ?H:obj_state_get(blob_bytes, This, <<>>),
                ?H:resolved_promise(sunbeam_builtins:buf_new(Bin, array_buffer))
            end),
            ?H:method(Ctor, <<"bytes">>, fun(This, _Args) ->
                Bin = ?H:obj_state_get(blob_bytes, This, <<>>),
                ?H:resolved_promise(sunbeam_builtins:typed_array_new(uint8, Bin))
            end),
            ?H:method(Ctor, <<"slice">>, fun(This, Args) ->
                Bin = ?H:obj_state_get(blob_bytes, This, <<>>),
                Len = byte_size(Bin),
                Start = normalize_slice_idx(?H:arg(Args, 0), 0, Len),
                End = normalize_slice_idx(?H:arg(Args, 1), Len, Len),
                CT = ?H:to_bin(?H:arg(Args, 2, <<>>)),
                Sub = slice_bin(Bin, Start, End),
                ?H:construct(Ctor, [?H:list_to_arr([from_binary(Sub)]), ?H:new_obj([{<<"type">>, CT}])])
            end),
            ?H:method(Ctor, <<"stream">>, fun(This, _Args) ->
                Bin = ?H:obj_state_get(blob_bytes, This, <<>>),
                sunbeam_node_stream:new_readable(#{chunks => [from_binary(Bin)]})
            end),
            ?H:state_put(ctor_blob, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

file_ctor() ->
    case ?H:state_get(ctor_file) of
        undefined ->
            BlobCtor = blob_ctor(),
            Ctor = ?H:ctor(<<"File">>, fun(This, Args) ->
                Sources = ?H:arr_to_list(?H:arg(Args, 0, [])),
                Name = ?H:to_bin(?H:arg(Args, 1, <<>>)),
                Opts = ?H:arg(Args, 2),
                Type = case ?H:is_nullish(Opts) of
                    true -> <<>>;
                    false -> string:lowercase(?H:to_bin(?H:get(Opts, <<"type">>, <<>>)))
                end,
                LastMod = case ?H:is_nullish(Opts) of
                    true -> erlang:system_time(millisecond);
                    false -> ?H:to_int(?H:get(Opts, <<"lastModified">>), erlang:system_time(millisecond))
                end,
                Bin = iolist_to_binary([blob_part_to_bin(P) || P <- Sources]),
                ?H:obj_state_put(blob_bytes, This, Bin),
                ?H:set(This, <<"size">>, byte_size(Bin)),
                ?H:set(This, <<"type">>, Type),
                ?H:set(This, <<"name">>, Name),
                ?H:set(This, <<"lastModified">>, LastMod),
                This
            end, BlobCtor),
            ?H:state_put(ctor_file, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

blob_part_to_bin(P) ->
    case ?H:obj_state_get(blob_bytes, P) of
        Bin when is_binary(Bin) -> Bin;
        _ -> ?H:to_bytes(P, <<"utf8">>)
    end.

%%====================================================================
%% Internal Helpers
%%====================================================================

read_slice(This, Off, Size) ->
    case get_mutbuf_view(This) of
        {ok, Res, BaseOff, Len} ->
            if
                Off < 0; Off + Size > Len ->
                    ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>);
                true ->
                    sunbeam_nif:mutbuf_to_bin(Res, BaseOff + Off, Size)
            end;
        none ->
            Bin = get_bytes(This),
            Len = byte_size(Bin),
            if
                Off < 0; Off + Size > Len ->
                    ?H:throw_range_error(<<"Attempt to access memory outside buffer bounds">>);
                true ->
                    binary:part(Bin, Off, Size)
            end
    end.

write_slice(This, Off, Chunk) ->
    Size = byte_size(Chunk),
    case ensure_mutbuf_view(This) of
        {ok, Res, BaseOff, Len} ->
            if
                Off < 0; Off + Size > Len ->
                    ?H:throw_range_error(<<"Attempt to write outside buffer bounds">>);
                true ->
                    _ = sunbeam_nif:mutbuf_write_bytes(Res, BaseOff + Off, Chunk),
                    Off + Size
            end;
        none ->
            Bin = get_bytes(This),
            Len = byte_size(Bin),
            if
                Off < 0; Off + Size > Len ->
                    ?H:throw_range_error(<<"Attempt to write outside buffer bounds">>);
                true ->
                    set_bytes(This, patch_bin(Bin, Off, Chunk)),
                    Off + Size
            end
    end.

patch_bin(Bin, Offset, Chunk) ->
    Before = binary:part(Bin, 0, Offset),
    AfterStart = Offset + byte_size(Chunk),
    AfterLen = byte_size(Bin) - AfterStart,
    After = if AfterLen > 0 -> binary:part(Bin, AfterStart, AfterLen); true -> <<>> end,
    <<Before/binary, Chunk/binary, After/binary>>.

slice_bin(Bin, Start, End) when End =< Start ->
    _ = Bin,
    <<>>;
slice_bin(Bin, Start, End) ->
    Len = byte_size(Bin),
    S = max(0, min(Start, Len)),
    E = max(S, min(End, Len)),
    binary:part(Bin, S, E - S).

clamp_index(Idx, _Len) when Idx < 0 -> 0;
clamp_index(Idx, Len) when Idx > Len -> Len;
clamp_index(Idx, _Len) -> Idx.

normalize_slice_idx(undefined, Default, _Len) -> Default;
normalize_slice_idx(null, Default, _Len) -> Default;
normalize_slice_idx(Val, _Default, Len) ->
    Idx = ?H:to_int(Val, 0),
    if
        Idx < 0 -> max(0, Len + Idx);
        Idx > Len -> Len;
        true -> Idx
    end.

compare_bins(A, B) ->
    case ?H:nif_loaded() of
        true -> sunbeam_nif:buf_compare(A, B);
        false ->
            if
                A =:= B -> 0;
                A < B -> -1;
                true -> 1
            end
    end.

parse_write_args(Args, BinLen) ->
    Arg1 = ?H:arg(Args, 1),
    Arg2 = ?H:arg(Args, 2),
    Arg3 = ?H:arg(Args, 3),
    if
        is_binary(Arg1) -> {0, BinLen, Arg1};
        is_binary(Arg2) ->
            Off = clamp_index(?H:to_int(Arg1, 0), BinLen),
            {Off, BinLen - Off, Arg2};
        true ->
            Off = clamp_index(?H:to_int(Arg1, 0), BinLen),
            MaxL = ?H:to_int(Arg2, BinLen - Off),
            Enc = case ?H:is_nullish(Arg3) of true -> <<"utf8">>; false -> ?H:to_bin(Arg3) end,
            {Off, max(0, MaxL), Enc}
    end.

parse_fill_args(Args, Len) ->
    Arg1 = ?H:arg(Args, 1),
    Arg2 = ?H:arg(Args, 2),
    Arg3 = ?H:arg(Args, 3),
    if
        is_binary(Arg1) -> {0, Len, Arg1};
        is_binary(Arg2) ->
            {clamp_index(?H:to_int(Arg1, 0), Len), Len, Arg2};
        true ->
            Off = clamp_index(?H:to_int(Arg1, 0), Len),
            End = clamp_index(?H:to_int(Arg2, Len), Len),
            Enc = case ?H:is_nullish(Arg3) of true -> <<"utf8">>; false -> ?H:to_bin(Arg3) end,
            {Off, End, Enc}
    end.

fill_pattern_bytes(Val, Enc) ->
    case Val of
        I when is_integer(I) -> <<(I band 16#ff):8>>;
        F when is_float(F) -> <<(trunc(F) band 16#ff):8>>;
        B when is_binary(B) -> ?H:encode_bytes(B, Enc);
        {ts_buf, _} -> get_bytes(Val);
        {ts_typed_arr, _} -> get_bytes(Val);
        _ -> <<0:8>>
    end.

fill_binary(Bin, _Val, Off, End, _Enc) when End =< Off ->
    Bin;
fill_binary(Bin, Val, Off, End, Enc) ->
    FillBytes = fill_pattern_bytes(Val, Enc),
    Span = End - Off,
    Chunk = case ?H:nif_loaded() of
        true -> sunbeam_nif:buf_fill(Span, FillBytes);
        false ->
            case byte_size(FillBytes) of
                0 -> <<0:(Span * 8)>>;
                FLen ->
                    Reps = (Span + FLen - 1) div FLen,
                    binary:part(binary:copy(FillBytes, Reps), 0, Span)
            end
    end,
    patch_bin(Bin, Off, Chunk).

do_index_of_obj(This, Args, first) ->
    case get_mutbuf_view(This) of
        {ok, Res, BaseOff, Len} ->
            Val = ?H:arg(Args, 0),
            Arg1 = ?H:arg(Args, 1),
            Arg2 = ?H:arg(Args, 2),
            {ByteOffOpt, Enc} = case is_binary(Arg1) of
                true -> {undefined, Arg1};
                false -> {Arg1, case ?H:is_nullish(Arg2) of true -> <<"utf8">>; false -> ?H:to_bin(Arg2) end}
            end,
            Needle = case Val of
                I when is_integer(I) -> <<(I band 16#ff):8>>;
                F when is_float(F) -> <<(trunc(F) band 16#ff):8>>;
                B when is_binary(B) -> ?H:encode_bytes(B, Enc);
                {ts_buf, _} -> get_bytes(Val);
                {ts_typed_arr, _} -> get_bytes(Val);
                _ -> <<>>
            end,
            Start = normalize_slice_idx(ByteOffOpt, 0, Len),
            case byte_size(Needle) of
                0 -> Start;
                NLen when Start + NLen > Len -> -1;
                _ -> sunbeam_nif:mutbuf_index_of(Res, BaseOff, Len, Needle, Start)
            end;
        none ->
            do_index_of(get_bytes(This), Args, first)
    end.

do_index_of(Bin, Args, Dir) ->
    Val = ?H:arg(Args, 0),
    Arg1 = ?H:arg(Args, 1),
    Arg2 = ?H:arg(Args, 2),
    {ByteOffOpt, Enc} = case is_binary(Arg1) of
        true -> {undefined, Arg1};
        false -> {Arg1, case ?H:is_nullish(Arg2) of true -> <<"utf8">>; false -> ?H:to_bin(Arg2) end}
    end,
    Needle = case Val of
        I when is_integer(I) -> <<(I band 16#ff):8>>;
        F when is_float(F) -> <<(trunc(F) band 16#ff):8>>;
        B when is_binary(B) -> ?H:encode_bytes(B, Enc);
        {ts_buf, _} -> get_bytes(Val);
        {ts_typed_arr, _} -> get_bytes(Val);
        _ -> <<>>
    end,
    Len = byte_size(Bin),
    NLen = byte_size(Needle),
    case {Dir, NLen} of
        {first, 0} ->
            Start = normalize_slice_idx(ByteOffOpt, 0, Len),
            Start;
        {last, 0} ->
            Start = normalize_slice_idx(ByteOffOpt, Len, Len),
            Start;
        {first, _} ->
            Start = normalize_slice_idx(ByteOffOpt, 0, Len),
            if
                Start + NLen > Len -> -1;
                true ->
                    case ?H:nif_loaded() of
                        true -> sunbeam_nif:buf_index_of(Bin, Needle, Start);
                        false ->
                            case binary:match(Bin, Needle, [{scope, {Start, Len - Start}}]) of
                                {Pos, _} -> Pos;
                                nomatch -> -1
                            end
                    end
            end;
        {last, _} ->
            StartOff = case ByteOffOpt of
                undefined -> Len - NLen;
                _ ->
                    Idx = ?H:to_int(ByteOffOpt, Len),
                    if Idx < 0 -> Len + Idx; true -> Idx end
            end,
            if
                StartOff < 0 orelse NLen > Len -> -1;
                true ->
                    case ?H:nif_loaded() of
                        true ->
                            sunbeam_nif:buf_last_index_of(Bin, Needle, StartOff);
                        false ->
                            EndIdx = min(Len, StartOff + NLen),
                            case binary:matches(Bin, Needle, [{scope, {0, EndIdx}}]) of
                                [] -> -1;
                                Matches ->
                                    {Pos, _} = lists:last(Matches),
                                    Pos
                            end
                    end
            end
    end.

float_arg({ts_num, nan}) -> nan;
float_arg({ts_num, inf}) -> inf;
float_arg({ts_num, neg_inf}) -> neg_inf;
float_arg(N) when is_integer(N) -> float(N);
float_arg(F) when is_float(F) -> F;
float_arg(V) ->
    case ?H:to_num(V) of
        {ts_num, S} -> S;
        N when is_number(N) -> float(N);
        _ -> 0.0
    end.

bigint_arg({ts_bigint, I}) -> I;
bigint_arg(I) when is_integer(I) -> I;
bigint_arg(F) when is_float(F) -> trunc(F);
bigint_arg(V) -> ?H:to_int(V, 0).

encode_float32_be(nan) -> <<16#7fc00000:32/big>>;
encode_float32_be(inf) -> <<16#7f800000:32/big>>;
encode_float32_be(neg_inf) -> <<16#ff800000:32/big>>;
encode_float32_be(F) -> <<F:32/big-float>>.

encode_float32_le(nan) -> <<16#7fc00000:32/little>>;
encode_float32_le(inf) -> <<16#7f800000:32/little>>;
encode_float32_le(neg_inf) -> <<16#ff800000:32/little>>;
encode_float32_le(F) -> <<F:32/little-float>>.

encode_float64_be(nan) -> <<16#7ff8000000000000:64/big>>;
encode_float64_be(inf) -> <<16#7ff0000000000000:64/big>>;
encode_float64_be(neg_inf) -> <<16#fff0000000000000:64/big>>;
encode_float64_be(F) -> <<F:64/big-float>>.

encode_float64_le(nan) -> <<16#7ff8000000000000:64/little>>;
encode_float64_le(inf) -> <<16#7ff0000000000000:64/little>>;
encode_float64_le(neg_inf) -> <<16#fff0000000000000:64/little>>;
encode_float64_le(F) -> <<F:64/little-float>>.

decode_float32_be(<<F:32/big-float>>) -> F;
decode_float32_be(<<0:1, 255:8, 0:23>>) -> {ts_num, inf};
decode_float32_be(<<1:1, 255:8, 0:23>>) -> {ts_num, neg_inf};
decode_float32_be(_) -> {ts_num, nan}.

decode_float32_le(<<A, B, C, D>>) -> decode_float32_be(<<D, C, B, A>>).

decode_float64_be(<<F:64/big-float>>) -> F;
decode_float64_be(<<0:1, 2047:11, 0:52>>) -> {ts_num, inf};
decode_float64_be(<<1:1, 2047:11, 0:52>>) -> {ts_num, neg_inf};
decode_float64_be(_) -> {ts_num, nan}.

decode_float64_le(<<A, B, C, D, E, F, G, H>>) -> decode_float64_be(<<H, G, F, E, D, C, B, A>>).

is_ascii_bin(<<>>) -> true;
is_ascii_bin(<<B:8, Rest/binary>>) when B < 128 -> is_ascii_bin(Rest);
is_ascii_bin(_) -> false.

%%====================================================================
%% WHATWG atob / btoa & DOMException
%%====================================================================

dom_exception_ctor() ->
    case ?H:state_get(ctor_dom_exception) of
        undefined ->
            ErrCtor = sunbeam_rt:get_global(<<"Error">>),
            Ctor = ?H:ctor(<<"DOMException">>, fun(This, Args) ->
                Msg = case ?H:arg(Args, 0) of
                    undefined -> <<>>;
                    M -> ?H:to_bin(M)
                end,
                Name = case ?H:arg(Args, 1) of
                    undefined -> <<"Error">>;
                    N -> ?H:to_bin(N)
                end,
                ?H:set(This, <<"message">>, Msg),
                ?H:set(This, <<"name">>, Name),
                ?H:set(This, <<"code">>, dom_exception_code(Name)),
                This
            end, ErrCtor),
            ?H:state_put(ctor_dom_exception, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

dom_exception_code(<<"IndexSizeError">>) -> 1;
dom_exception_code(<<"HierarchyRequestError">>) -> 3;
dom_exception_code(<<"WrongDocumentError">>) -> 4;
dom_exception_code(<<"InvalidCharacterError">>) -> 5;
dom_exception_code(<<"NoModificationAllowedError">>) -> 7;
dom_exception_code(<<"NotFoundError">>) -> 8;
dom_exception_code(<<"NotSupportedError">>) -> 9;
dom_exception_code(<<"InvalidStateError">>) -> 11;
dom_exception_code(<<"SyntaxError">>) -> 12;
dom_exception_code(<<"InvalidModificationError">>) -> 13;
dom_exception_code(<<"NamespaceError">>) -> 14;
dom_exception_code(<<"InvalidAccessError">>) -> 15;
dom_exception_code(<<"TypeMismatchError">>) -> 17;
dom_exception_code(<<"SecurityError">>) -> 18;
dom_exception_code(<<"NetworkError">>) -> 19;
dom_exception_code(<<"AbortError">>) -> 20;
dom_exception_code(<<"URLMismatchError">>) -> 21;
dom_exception_code(<<"QuotaExceededError">>) -> 22;
dom_exception_code(<<"TimeoutError">>) -> 23;
dom_exception_code(<<"InvalidNodeTypeError">>) -> 24;
dom_exception_code(<<"DataCloneError">>) -> 25;
dom_exception_code(_) -> 0.

throw_dom_invalid_char(Msg) ->
    DE = ?H:construct(dom_exception_ctor(), [Msg, <<"InvalidCharacterError">>]),
    sunbeam_rt:throw_js(DE).

atob_fn() ->
    case ?H:state_get(fn_buffer_atob) of
        undefined ->
            Fn = ?H:fn(fun(_, Args) ->
                case Args of
                    [] ->
                        Err = ?H:make_error(<<"TypeError">>, <<"The \"data\" argument must be of type string. Received undefined">>),
                        ?H:set(Err, <<"code">>, <<"ERR_MISSING_ARGS">>),
                        sunbeam_rt:throw_js(Err);
                    [Val | _] ->
                        case Val of
                            {ts_sym, _, _} -> ?H:throw_type_error(<<"Cannot convert a Symbol value to a string">>);
                            _ -> ok
                        end,
                        Str = ?H:to_bin(Val),
                        %% WHATWG forgiving-base64 decode
                        Clean = <<<<C>> || <<C>> <= Str,
                            C =/= $\t, C =/= $\n, C =/= $\f, C =/= $\r, C =/= $ >>,
                        Len = byte_size(Clean),
                        Stripped = case Len rem 4 of
                            0 -> strip_trailing_eq(Clean, 2);
                            _ -> Clean
                        end,
                        SLen = byte_size(Stripped),
                        case SLen rem 4 of
                            1 ->
                                throw_dom_invalid_char(<<"Invalid character">>);
                            Rem ->
                                case is_valid_b64_chars(Stripped) of
                                    false ->
                                        throw_dom_invalid_char(<<"Invalid character">>);
                                    true ->
                                        Pad = case Rem of
                                            0 -> <<>>;
                                            2 -> <<"==">>;
                                            3 -> <<"=">>
                                        end,
                                        Decoded = base64:decode(<<Stripped/binary, Pad/binary>>),
                                        unicode:characters_to_binary(binary_to_list(Decoded), latin1, utf8)
                                end
                        end
                end
            end, <<"atob">>, 1),
            ?H:state_put(fn_buffer_atob, Fn),
            Fn;
        Cached ->
            Cached
    end.

btoa_fn() ->
    case ?H:state_get(fn_buffer_btoa) of
        undefined ->
            Fn = ?H:fn(fun(_, Args) ->
                case Args of
                    [] ->
                        Err = ?H:make_error(<<"TypeError">>, <<"The \"data\" argument must be of type string. Received undefined">>),
                        ?H:set(Err, <<"code">>, <<"ERR_MISSING_ARGS">>),
                        sunbeam_rt:throw_js(Err);
                    [Val | _] ->
                        case Val of
                            {ts_sym, _, _} -> ?H:throw_type_error(<<"Cannot convert a Symbol value to a string">>);
                            _ -> ok
                        end,
                        Str = ?H:to_bin(Val),
                        Chars = unicode:characters_to_list(Str, utf8),
                        case lists:any(fun(C) -> C > 255 end, Chars) of
                            true ->
                                throw_dom_invalid_char(<<"Invalid character">>);
                            false ->
                                base64:encode(<<<<C:8>> || C <- Chars>>)
                        end
                end
            end, <<"btoa">>, 1),
            ?H:state_put(fn_buffer_btoa, Fn),
            Fn;
        Cached ->
            Cached
    end.

strip_trailing_eq(Bin, 0) -> Bin;
strip_trailing_eq(Bin, N) ->
    Len = byte_size(Bin),
    case Len > 0 andalso binary:at(Bin, Len - 1) =:= $= of
        true -> strip_trailing_eq(binary:part(Bin, 0, Len - 1), N - 1);
        false -> Bin
    end.

is_valid_b64_chars(<<>>) -> true;
is_valid_b64_chars(<<C, Rest/binary>>)
  when (C >= $A andalso C =< $Z);
       (C >= $a andalso C =< $z);
       (C >= $0 andalso C =< $9);
       C =:= $+; C =:= $/ ->
    is_valid_b64_chars(Rest);
is_valid_b64_chars(_) -> false.

%%====================================================================
%% Strict Node.js Buffer Argument Validation
%%====================================================================

is_buf_or_u8({ts_buf, _} = B) -> is_buffer(B);
is_buf_or_u8({ts_typed_arr, _}) -> true;
is_buf_or_u8(_) -> false.

assert_buf_or_u8(ArgName, Val) ->
    case is_buf_or_u8(Val) of
        true -> ok;
        false -> throw_invalid_arg_type(ArgName, <<"an instance of Buffer or Uint8Array">>, Val)
    end.

validate_concat_items([], _Idx, Acc) ->
    lists:reverse(Acc);
validate_concat_items([{ts_buf, Ref} = Item | Rest], Idx, Acc) ->
    case sunbeam_js:get_heap(Ref) of
        #{kind := node_buffer, byte_length := 0} ->
            validate_concat_items(Rest, Idx + 1, Acc);
        #{kind := node_buffer, mutbuf := Res, byte_offset := Off, byte_length := Len} ->
            Bin = sunbeam_nif:mutbuf_to_bin(Res, Off, Len),
            validate_concat_items(Rest, Idx + 1, [Bin | Acc]);
        #{kind := node_buffer, bin := Bin, byte_offset := Off, byte_length := Len} ->
            validate_concat_items(Rest, Idx + 1, [bin_part_fast(Bin, Off, Len) | Acc]);
        #{kind := node_buffer, bin := Bin} ->
            case byte_size(Bin) of
                0 -> validate_concat_items(Rest, Idx + 1, Acc);
                _ -> validate_concat_items(Rest, Idx + 1, [Bin | Acc])
            end;
        _ ->
            case is_buf_or_u8(Item) of
                true ->
                    B = get_bytes(Item),
                    Acc1 = case byte_size(B) of 0 -> Acc; _ -> [B | Acc] end,
                    validate_concat_items(Rest, Idx + 1, Acc1);
                false ->
                    Name = <<"list[", (integer_to_binary(Idx))/binary, "]">>,
                    throw_invalid_arg_type(Name, <<"an instance of Buffer or Uint8Array">>, Item)
            end
    end;
validate_concat_items([Item | Rest], Idx, Acc) ->
    case is_buf_or_u8(Item) of
        true ->
            B = get_bytes(Item),
            Acc1 = case byte_size(B) of 0 -> Acc; _ -> [B | Acc] end,
            validate_concat_items(Rest, Idx + 1, Acc1);
        false ->
            Name = <<"list[", (integer_to_binary(Idx))/binary, "]">>,
            throw_invalid_arg_type(Name, <<"an instance of Buffer or Uint8Array">>, Item)
    end.

validate_concat_length(undefined) -> undefined;
validate_concat_length(N) when is_integer(N), N >= 0, N =< ?K_MAX_LENGTH -> N;
validate_concat_length(N) when is_integer(N) ->
    Err = ?H:make_error(<<"RangeError">>,
        <<"The value of \"length\" is out of range. It must be >= 0 && <= ",
          (integer_to_binary(?K_MAX_LENGTH))/binary, ". Received ", (integer_to_binary(N))/binary>>),
    ?H:set(Err, <<"code">>, <<"ERR_OUT_OF_RANGE">>),
    sunbeam_rt:throw_js(Err);
validate_concat_length(F) when is_float(F) ->
    case trunc(F) == F of
        true -> validate_concat_length(trunc(F));
        false ->
            FStr = unicode:characters_to_binary(io_lib:format("~p", [F]), utf8),
            Err = ?H:make_error(<<"RangeError">>,
                <<"The value of \"length\" is out of range. It must be an integer. Received ", FStr/binary>>),
            ?H:set(Err, <<"code">>, <<"ERR_OUT_OF_RANGE">>),
            sunbeam_rt:throw_js(Err)
    end;
validate_concat_length(Other) ->
    throw_invalid_arg_type(<<"length">>, <<"of type number">>, Other).

throw_invalid_arg_type(ArgName, ExpectedBin, Val) ->
    Rec = format_received_arg(Val),
    Msg = <<"The \"", ArgName/binary, "\" argument must be ", ExpectedBin/binary, ".", Rec/binary>>,
    Err = ?H:make_error(<<"TypeError">>, Msg),
    ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_TYPE">>),
    sunbeam_rt:throw_js(Err).

format_received_arg(undefined) -> <<" Received undefined">>;
format_received_arg(null) -> <<" Received null">>;
format_received_arg(true) -> <<" Received type boolean (true)">>;
format_received_arg(false) -> <<" Received type boolean (false)">>;
format_received_arg(B) when is_binary(B) -> <<" Received type string ('", B/binary, "')">>;
format_received_arg(I) when is_integer(I) -> <<" Received type number (", (integer_to_binary(I))/binary, ")">>;
format_received_arg(F) when is_float(F) ->
    S = unicode:characters_to_binary(io_lib:format("~p", [F]), utf8),
    <<" Received type number (", S/binary, ")">>;
format_received_arg({ts_buf, _}) -> <<" Received an instance of Buffer">>;
format_received_arg({ts_arr, _}) -> <<" Received an instance of Array">>;
format_received_arg({ts_fn, _}) -> <<" Received function">>;
format_received_arg({ts_fast_fn, _, _, _, _}) -> <<" Received function">>;
format_received_arg(_) -> <<" Received an instance of Object">>.
