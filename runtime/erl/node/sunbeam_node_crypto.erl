%%%-------------------------------------------------------------------
%%% @doc Node.js `crypto` module + WebCrypto (`globalThis.crypto`)
%%% backed by real Erlang/OTP 29 `crypto` and `public_key`.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_crypto).

-export([
    exports/0,
    webcrypto_object/0
]).

-define(H, sunbeam_node_helpers).
-define(CUSTOM_PROMISIFY_SYM, {ts_sym, {global, <<"nodejs.util.promisify.custom">>}, <<"nodejs.util.promisify.custom">>}).

%%====================================================================
%% Module Exports
%%====================================================================

exports() ->
    WebCrypto = webcrypto_object(),
    Constants = crypto_constants(),
    Pbkdf2Fn = ?H:fn(fun pbkdf2_async/2, <<"pbkdf2">>, 6),
    ?H:set(Pbkdf2Fn, ?CUSTOM_PROMISIFY_SYM, ?H:fn(fun pbkdf2_promise/2, <<"pbkdf2">>, 5)),
    ScryptFn = ?H:fn(fun scrypt_async/2, <<"scrypt">>, 5),
    ?H:set(ScryptFn, ?CUSTOM_PROMISIFY_SYM, ?H:fn(fun scrypt_promise/2, <<"scrypt">>, 4)),
    ?H:make_module([
        {<<"createHash">>, ?H:fn(fun create_hash/2, <<"createHash">>, 1)},
        {<<"hash">>, ?H:fn(fun oneshot_hash/2, <<"hash">>, 3)},
        {<<"createHmac">>, ?H:fn(fun create_hmac/2, <<"createHmac">>, 2)},
        {<<"randomBytes">>, ?H:fn(fun random_bytes/2, <<"randomBytes">>, 2)},
        {<<"randomFillSync">>, ?H:fn(fun random_fill_sync/2, <<"randomFillSync">>, 3)},
        {<<"randomFill">>, ?H:fn(fun random_fill_async/2, <<"randomFill">>, 4)},
        {<<"randomUUID">>, ?H:fn(fun random_uuid/2, <<"randomUUID">>, 0)},
        {<<"randomInt">>, ?H:fn(fun random_int/2, <<"randomInt">>, 3)},
        {<<"getRandomValues">>, ?H:fn(fun get_random_values/2, <<"getRandomValues">>, 1)},
        {<<"createCipheriv">>, ?H:fn(fun create_cipheriv/2, <<"createCipheriv">>, 4)},
        {<<"createDecipheriv">>, ?H:fn(fun create_decipheriv/2, <<"createDecipheriv">>, 4)},
        {<<"pbkdf2Sync">>, ?H:fn(fun pbkdf2_sync/2, <<"pbkdf2Sync">>, 5)},
        {<<"pbkdf2">>, Pbkdf2Fn},
        {<<"scryptSync">>, ?H:fn(fun scrypt_sync/2, <<"scryptSync">>, 4)},
        {<<"scrypt">>, ScryptFn},
        {<<"generateKeyPairSync">>, ?H:fn(fun generate_key_pair_sync/2, <<"generateKeyPairSync">>, 2)},
        {<<"generateKeyPair">>, ?H:fn(fun generate_key_pair_async/2, <<"generateKeyPair">>, 3)},
        {<<"createPublicKey">>, ?H:fn(fun create_public_key/2, <<"createPublicKey">>, 1)},
        {<<"createPrivateKey">>, ?H:fn(fun create_private_key/2, <<"createPrivateKey">>, 1)},
        {<<"createSecretKey">>, ?H:fn(fun create_secret_key/2, <<"createSecretKey">>, 2)},
        {<<"sign">>, ?H:fn(fun crypto_sign/2, <<"sign">>, 3)},
        {<<"verify">>, ?H:fn(fun crypto_verify/2, <<"verify">>, 4)},
        {<<"createSign">>, ?H:fn(fun create_sign/2, <<"createSign">>, 1)},
        {<<"createVerify">>, ?H:fn(fun create_verify/2, <<"createVerify">>, 1)},
        {<<"timingSafeEqual">>, ?H:fn(fun timing_safe_equal/2, <<"timingSafeEqual">>, 2)},
        {<<"getHashes">>, ?H:fn(fun get_hashes/2, <<"getHashes">>, 0)},
        {<<"getCiphers">>, ?H:fn(fun get_ciphers/2, <<"getCiphers">>, 0)},
        {<<"constants">>, Constants},
        {<<"webcrypto">>, WebCrypto},
        {<<"subtle">>, ?H:get(WebCrypto, <<"subtle">>)}
    ]).

webcrypto_object() ->
    Subtle = ?H:new_obj([
        {<<"digest">>, ?H:fn(fun subtle_digest/2, <<"digest">>, 2)},
        {<<"generateKey">>, ?H:fn(fun subtle_generate_key/2, <<"generateKey">>, 3)},
        {<<"importKey">>, ?H:fn(fun subtle_import_key/2, <<"importKey">>, 5)},
        {<<"exportKey">>, ?H:fn(fun subtle_export_key/2, <<"exportKey">>, 2)},
        {<<"sign">>, ?H:fn(fun subtle_sign/2, <<"sign">>, 3)},
        {<<"verify">>, ?H:fn(fun subtle_verify/2, <<"verify">>, 4)},
        {<<"encrypt">>, ?H:fn(fun subtle_encrypt/2, <<"encrypt">>, 3)},
        {<<"decrypt">>, ?H:fn(fun subtle_decrypt/2, <<"decrypt">>, 3)},
        {<<"deriveBits">>, ?H:fn(fun subtle_derive_bits/2, <<"deriveBits">>, 3)},
        {<<"deriveKey">>, ?H:fn(fun subtle_derive_key/2, <<"deriveKey">>, 5)}
    ]),
    ?H:new_obj([
        {<<"subtle">>, Subtle},
        {<<"getRandomValues">>, ?H:fn(fun get_random_values/2, <<"getRandomValues">>, 1)},
        {<<"randomUUID">>, ?H:fn(fun random_uuid/2, <<"randomUUID">>, 0)}
    ]).

%%====================================================================
%% Hash & One-Shot Hash
%%====================================================================

create_hash(_This, Args) ->
    AlgVal = ?H:arg(Args, 0),
    AlgAtom = parse_hash_alg(AlgVal),
    make_hash_obj(AlgAtom, undefined, undefined).

ensure_hash_ctx(#{ctx := undefined, alg := Alg, buf := Buf} = State) ->
    Ctx0 = crypto:hash_init(Alg),
    Ctx1 = case Buf of
        undefined -> Ctx0;
        Bin -> crypto:hash_update(Ctx0, Bin)
    end,
    {Ctx1, State#{ctx => Ctx1, buf => undefined}};
ensure_hash_ctx(#{ctx := Ctx} = State) ->
    {Ctx, State}.

crypto_state_get(Kind, {_, {lref, _, _}} = Self) ->
    case ?H:obj_state_get(Kind, Self) of
        undefined -> #{finalized => true};
        St -> St
    end;
crypto_state_get(Kind, Self) ->
    case erlang:get({crypto_local, Kind, Self}) of
        undefined ->
            case ?H:obj_state_get(Kind, Self) of
                undefined -> #{finalized => true};
                St -> St
            end;
        St -> St
    end.

crypto_state_put(Kind, {_, {lref, _, _}} = Self, St) ->
    ?H:obj_state_put(Kind, Self, St);
crypto_state_put(Kind, Self, #{stream_init := true} = St) ->
    erlang:put({crypto_local, Kind, Self}, St),
    ?H:obj_state_put(Kind, Self, St);
crypto_state_put(Kind, Self, St) ->
    erlang:put({crypto_local, Kind, Self}, St),
    ok.

crypto_state_finalize(Kind, {_, {lref, _, _}} = Self, St) ->
    ?H:obj_state_put(Kind, Self, St#{finalized => true, buf => undefined, ctx => undefined});
crypto_state_finalize(Kind, Self, #{stream_init := true} = St) ->
    erlang:erase({crypto_local, Kind, Self}),
    ?H:obj_state_put(Kind, Self, St#{finalized => true, buf => undefined, ctx => undefined});
crypto_state_finalize(Kind, Self, _St) ->
    erlang:erase({crypto_local, Kind, Self}),
    ok.

ensure_crypto_stream(Kind, Self) ->
    State = crypto_state_get(Kind, Self),
    case maps:get(stream_init, State, false) of
        true -> ok;
        false ->
            sunbeam_node_stream:init_readable_state(Self, undefined),
            sunbeam_node_stream:init_writable_state(Self, undefined),
            NewSt = State#{stream_init => true},
            crypto_state_put(Kind, Self, NewSt),
            ok
    end.

install_lazy_stream_delegates(Kind, Ctor, TransformCtor) ->
    TProto = ?H:get(TransformCtor, <<"prototype">>),
    lists:foreach(fun(MName) ->
        Orig = ?H:get(TProto, MName),
        case ?H:is_callable(Orig) of
            true ->
                ?H:method(Ctor, MName, fun(Self, MArgs) ->
                    ensure_crypto_stream(Kind, Self),
                    ?H:call(Orig, Self, MArgs)
                end);
            false ->
                ok
        end
    end, [<<"on">>, <<"addListener">>, <<"once">>, <<"write">>, <<"end">>, <<"pipe">>, <<"read">>, <<"resume">>, <<"pause">>]).

hash_proto() ->
    case ?H:pt_get(proto_crypto_hash) of
        undefined ->
            TransformCtor = sunbeam_node_stream:transform_ctor(),
            Ctor = ?H:ctor(<<"Hash">>, fun(This, _Args) -> This end, TransformCtor),
            install_lazy_stream_delegates(crypto_hash, Ctor, TransformCtor),
            ?H:method(Ctor, <<"_transform">>, fun(Self, TArgs) ->
                Chunk = ?H:arg(TArgs, 0),
                Enc = ?H:arg(TArgs, 1, <<"utf8">>),
                Cb = ?H:arg(TArgs, 2),
                State = crypto_state_get(crypto_hash, Self),
                try
                    case maps:get(finalized, State) orelse maps:get(flushed_digest, State) =/= undefined of
                        true ->
                            ?H:throw_error(<<"Error">>, <<"Digest already called">>);
                        false ->
                            Bin = data_to_bytes(Chunk, Enc),
                            {Ctx, State1} = ensure_hash_ctx(State),
                            NewCtx = crypto:hash_update(Ctx, Bin),
                            crypto_state_put(crypto_hash, Self, State1#{ctx => NewCtx}),
                            ?H:call(Cb, undefined, [])
                    end
                catch
                    throw:{ts_throw, JsErr} ->
                        ?H:call(Cb, undefined, [JsErr]);
                    _:Reason ->
                        ?H:call(Cb, undefined, [?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason])))])
                end,
                undefined
            end),
            ?H:method(Ctor, <<"_flush">>, fun(Self, FArgs) ->
                Callback = ?H:arg(FArgs, 0),
                State = crypto_state_get(crypto_hash, Self),
                try
                    DigestBin = case maps:get(flushed_digest, State) of
                        B when is_binary(B) -> B;
                        undefined ->
                            case maps:get(finalized, State) of
                                true ->
                                    ?H:throw_error(<<"Error">>, <<"Digest already called">>);
                                false ->
                                    D = hash_compute_final(State),
                                    crypto_state_put(crypto_hash, Self, State#{flushed_digest => D}),
                                    D
                            end
                    end,
                    ?H:call_method(Self, <<"push">>, [?H:from_bytes(DigestBin)]),
                    ?H:call(Callback, undefined, [])
                catch
                    throw:{ts_throw, JsErr} ->
                        ?H:call(Callback, undefined, [JsErr]);
                    _:Reason ->
                        ?H:call(Callback, undefined, [?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason])))])
                end,
                undefined
            end),
            ?H:method(Ctor, <<"update">>, fun(Self, UArgs) ->
                {Data, Enc} = case UArgs of
                    [D] -> {D, <<"utf8">>};
                    [D, E | _] -> {D, E};
                    [] -> {undefined, <<"utf8">>}
                end,
                State = crypto_state_get(crypto_hash, Self),
                case maps:get(finalized, State) orelse maps:get(flushed_digest, State) =/= undefined of
                    true ->
                        ?H:throw_error(<<"Error">>, <<"Digest already called">>);
                    false ->
                        Bin = data_to_bytes(Data, Enc),
                        case State of
                            #{ctx := undefined, buf := undefined} ->
                                crypto_state_put(crypto_hash, Self, State#{buf => Bin});
                            _ ->
                                {Ctx, State1} = ensure_hash_ctx(State),
                                NewCtx = crypto:hash_update(Ctx, Bin),
                                crypto_state_put(crypto_hash, Self, State1#{ctx => NewCtx})
                        end,
                        Self
                end
            end),
            ?H:method(Ctor, <<"digest">>, fun(Self, DArgs) ->
                Enc = case DArgs of [] -> undefined; [E | _] -> E end,
                State = crypto_state_get(crypto_hash, Self),
                case maps:get(finalized, State) of
                    true ->
                        ?H:throw_error(<<"Error">>, <<"Digest already called">>);
                    false ->
                        case {maps:get(flushed_digest, State), Enc, State} of
                            {undefined, <<"hex">>, #{ctx := undefined, alg := Alg, buf := Buf}} ->
                                crypto_state_finalize(crypto_hash, Self, State),
                                Bin = case Buf of undefined -> <<>>; B -> B end,
                                fast_hash_hex(Alg, Bin);
                            {B, _, _} when is_binary(B) ->
                                crypto_state_finalize(crypto_hash, Self, State),
                                format_output(B, Enc);
                            {undefined, _, _} ->
                                DigestBin = hash_compute_final(State),
                                crypto_state_finalize(crypto_hash, Self, State),
                                format_output(DigestBin, Enc)
                        end
                end
            end),
            ?H:method(Ctor, <<"copy">>, fun(Self, _CArgs) ->
                State = crypto_state_get(crypto_hash, Self),
                case maps:get(finalized, State) orelse maps:get(flushed_digest, State) =/= undefined of
                    true ->
                        ?H:throw_error(<<"Error">>, <<"Digest already called">>);
                    false ->
                        make_hash_obj(maps:get(alg, State), maps:get(ctx, State), maps:get(buf, State))
                end
            end),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_crypto_hash, Proto),
            Proto;
        Cached ->
            Cached
    end.

hash_compute_final(#{ctx := undefined, alg := Alg, buf := undefined}) ->
    fast_hash_bin(Alg, <<>>);
hash_compute_final(#{ctx := undefined, alg := Alg, buf := Bin}) ->
    fast_hash_bin(Alg, Bin);
hash_compute_final(#{ctx := Ctx}) ->
    crypto:hash_final(Ctx).

make_hash_obj(AlgAtom, InitCtx, InitBuf) ->
    Obj = ?H:new_obj_proto(hash_proto(), []),
    crypto_state_put(crypto_hash, Obj, #{
        alg => AlgAtom,
        ctx => InitCtx,
        buf => InitBuf,
        finalized => false,
        flushed_digest => undefined,
        stream_init => false
    }),
    Obj.

oneshot_hash(_This, Args) ->
    AlgVal = ?H:arg(Args, 0),
    Data = ?H:arg(Args, 1),
    OutputEnc = ?H:arg(Args, 2, <<"hex">>),
    AlgAtom = parse_hash_alg(AlgVal),
    case {?H:nif_loaded(), Data, OutputEnc} of
        {true, {ts_buf, _}, <<"hex">>} ->
            case sunbeam_node_buffer:get_mutbuf_view(Data) of
                {ok, Res, Off, Len} -> fast_hash_mutbuf_hex(AlgAtom, Res, Off, Len);
                none -> fast_hash_hex(AlgAtom, data_to_bytes(Data, <<"utf8">>))
            end;
        {true, {ts_buf, _}, OutE} when OutE =:= undefined; OutE =:= null; OutE =:= <<"buffer">> ->
            case sunbeam_node_buffer:get_mutbuf_view(Data) of
                {ok, Res, Off, Len} -> sunbeam_node_buffer:from_binary(fast_hash_mutbuf_bin(AlgAtom, Res, Off, Len));
                none -> sunbeam_node_buffer:from_binary(fast_hash_bin(AlgAtom, data_to_bytes(Data, <<"utf8">>)))
            end;
        {true, Bin, <<"hex">>} when is_binary(Bin) ->
            fast_hash_hex(AlgAtom, Bin);
        _ ->
            Bin = data_to_bytes(Data, <<"utf8">>),
            case OutputEnc of
                <<"hex">> -> fast_hash_hex(AlgAtom, Bin);
                _ -> format_output(fast_hash_bin(AlgAtom, Bin), OutputEnc)
            end
    end.

fast_hash_bin(sha256, Bin) ->
    case ?H:nif_loaded() of
        true -> sunbeam_nif:crypto_sha256(Bin);
        false -> crypto:hash(sha256, Bin)
    end;
fast_hash_bin(AlgAtom, Bin) ->
    case ?H:nif_loaded() of
        true ->
            case sunbeam_nif:crypto_hash(AlgAtom, Bin) of
                {ok, D} -> D;
                {error, _} -> crypto:hash(AlgAtom, Bin)
            end;
        false ->
            crypto:hash(AlgAtom, Bin)
    end.

fast_hash_hex(sha256, Bin) ->
    case ?H:nif_loaded() of
        true -> sunbeam_nif:crypto_sha256_hex(Bin);
        false -> ?H:from_bytes(crypto:hash(sha256, Bin), <<"hex">>)
    end;
fast_hash_hex(AlgAtom, Bin) ->
    case ?H:nif_loaded() of
        true ->
            case sunbeam_nif:crypto_hash_hex(AlgAtom, Bin) of
                {ok, Hex} -> Hex;
                {error, _} -> ?H:from_bytes(crypto:hash(AlgAtom, Bin), <<"hex">>)
            end;
        false ->
            ?H:from_bytes(crypto:hash(AlgAtom, Bin), <<"hex">>)
    end.

fast_hash_mutbuf_bin(sha256, Res, Off, Len) ->
    sunbeam_nif:crypto_sha256_mutbuf(Res, Off, Len);
fast_hash_mutbuf_bin(AlgAtom, Res, Off, Len) ->
    case sunbeam_nif:crypto_hash_mutbuf(AlgAtom, Res, Off, Len) of
        {ok, D} -> D;
        {error, _} -> crypto:hash(AlgAtom, sunbeam_nif:mutbuf_to_bin(Res, Off, Len))
    end.

fast_hash_mutbuf_hex(sha256, Res, Off, Len) ->
    sunbeam_nif:crypto_sha256_mutbuf_hex(Res, Off, Len);
fast_hash_mutbuf_hex(AlgAtom, Res, Off, Len) ->
    case sunbeam_nif:crypto_hash_mutbuf_hex(AlgAtom, Res, Off, Len) of
        {ok, Hex} -> Hex;
        {error, _} -> ?H:from_bytes(crypto:hash(AlgAtom, sunbeam_nif:mutbuf_to_bin(Res, Off, Len)), <<"hex">>)
    end.

fast_hmac_hex(Alg, Key, Data) ->
    case ?H:nif_loaded() of
        true ->
            case sunbeam_nif:crypto_hmac_hex(Alg, Key, Data) of
                {ok, Hex} -> Hex;
                {error, _} -> ?H:from_bytes(crypto:mac(hmac, Alg, Key, Data), <<"hex">>)
            end;
        false ->
            ?H:from_bytes(crypto:mac(hmac, Alg, Key, Data), <<"hex">>)
    end.

%%====================================================================
%% HMAC
%%====================================================================

ensure_hmac_ctx(#{ctx := undefined, alg := Alg, key := Key, buf := Buf} = State) ->
    Ctx0 = crypto:mac_init(hmac, Alg, Key),
    Ctx1 = case Buf of
        undefined -> Ctx0;
        Bin -> crypto:mac_update(Ctx0, Bin)
    end,
    {Ctx1, State#{ctx => Ctx1, buf => undefined}};
ensure_hmac_ctx(#{ctx := Ctx} = State) ->
    {Ctx, State}.

hmac_compute_final(#{ctx := undefined, alg := Alg, key := Key, buf := Buf}) ->
    Data = case Buf of undefined -> <<>>; B -> B end,
    case ?H:nif_loaded() of
        true ->
            case sunbeam_nif:crypto_hmac(Alg, Key, Data) of
                {ok, Mac} -> Mac;
                {error, _} -> crypto:mac(hmac, Alg, Key, Data)
            end;
        false ->
            crypto:mac(hmac, Alg, Key, Data)
    end;
hmac_compute_final(#{ctx := Ctx}) ->
    crypto:mac_final(Ctx).

hmac_proto() ->
    case ?H:pt_get(proto_crypto_hmac) of
        undefined ->
            TransformCtor = sunbeam_node_stream:transform_ctor(),
            Ctor = ?H:ctor(<<"Hmac">>, fun(This, _Args) -> This end, TransformCtor),
            install_lazy_stream_delegates(crypto_hmac, Ctor, TransformCtor),
            ?H:method(Ctor, <<"_transform">>, fun(Self, TArgs) ->
                Chunk = ?H:arg(TArgs, 0),
                Enc = ?H:arg(TArgs, 1, <<"utf8">>),
                Cb = ?H:arg(TArgs, 2),
                State = crypto_state_get(crypto_hmac, Self),
                try
                    case maps:get(finalized, State) orelse maps:get(flushed_digest, State) =/= undefined of
                        true ->
                            ?H:throw_error(<<"Error">>, <<"Digest already called">>);
                        false ->
                            Bin = data_to_bytes(Chunk, Enc),
                            {Ctx, State1} = ensure_hmac_ctx(State),
                            NewCtx = crypto:mac_update(Ctx, Bin),
                            crypto_state_put(crypto_hmac, Self, State1#{ctx => NewCtx}),
                            ?H:call(Cb, undefined, [])
                    end
                catch
                    throw:{ts_throw, JsErr} ->
                        ?H:call(Cb, undefined, [JsErr]);
                    _:Reason ->
                        ?H:call(Cb, undefined, [?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason])))])
                end,
                undefined
            end),
            ?H:method(Ctor, <<"_flush">>, fun(Self, FArgs) ->
                Callback = ?H:arg(FArgs, 0),
                State = crypto_state_get(crypto_hmac, Self),
                try
                    MacBin = case maps:get(flushed_digest, State) of
                        B when is_binary(B) -> B;
                        undefined ->
                            case maps:get(finalized, State) of
                                true ->
                                    ?H:throw_error(<<"Error">>, <<"Digest already called">>);
                                false ->
                                    D = hmac_compute_final(State),
                                    crypto_state_put(crypto_hmac, Self, State#{flushed_digest => D}),
                                    D
                            end
                    end,
                    ?H:call_method(Self, <<"push">>, [?H:from_bytes(MacBin)]),
                    ?H:call(Callback, undefined, [])
                catch
                    throw:{ts_throw, JsErr} ->
                        ?H:call(Callback, undefined, [JsErr]);
                    _:Reason ->
                        ?H:call(Callback, undefined, [?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason])))])
                end,
                undefined
            end),
            ?H:method(Ctor, <<"update">>, fun(Self, UArgs) ->
                {Data, Enc} = case UArgs of
                    [D] -> {D, <<"utf8">>};
                    [D, E | _] -> {D, E};
                    [] -> {undefined, <<"utf8">>}
                end,
                State = crypto_state_get(crypto_hmac, Self),
                case maps:get(finalized, State) orelse maps:get(flushed_digest, State) =/= undefined of
                    true ->
                        ?H:throw_error(<<"Error">>, <<"Digest already called">>);
                    false ->
                        Bin = data_to_bytes(Data, Enc),
                        case State of
                            #{ctx := undefined, buf := undefined} ->
                                crypto_state_put(crypto_hmac, Self, State#{buf => Bin});
                            _ ->
                                {Ctx, State1} = ensure_hmac_ctx(State),
                                NewCtx = crypto:mac_update(Ctx, Bin),
                                crypto_state_put(crypto_hmac, Self, State1#{ctx => NewCtx})
                        end,
                        Self
                end
            end),
            ?H:method(Ctor, <<"digest">>, fun(Self, DArgs) ->
                Enc = case DArgs of [] -> undefined; [E | _] -> E end,
                State = crypto_state_get(crypto_hmac, Self),
                case maps:get(finalized, State) of
                    true ->
                        ?H:throw_error(<<"Error">>, <<"Digest already called">>);
                    false ->
                        case {maps:get(flushed_digest, State), Enc, State} of
                            {undefined, <<"hex">>, #{ctx := undefined, alg := Alg, key := Key, buf := Buf}} ->
                                crypto_state_finalize(crypto_hmac, Self, State),
                                Data = case Buf of undefined -> <<>>; B -> B end,
                                fast_hmac_hex(Alg, Key, Data);
                            {B, _, _} when is_binary(B) ->
                                crypto_state_finalize(crypto_hmac, Self, State),
                                format_output(B, Enc);
                            {undefined, _, _} ->
                                MacBin = hmac_compute_final(State),
                                crypto_state_finalize(crypto_hmac, Self, State),
                                format_output(MacBin, Enc)
                        end
                end
            end),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_crypto_hmac, Proto),
            Proto;
        Cached ->
            Cached
    end.

create_hmac(_This, Args) ->
    AlgVal = ?H:arg(Args, 0),
    KeyVal = ?H:arg(Args, 1),
    AlgAtom = parse_hash_alg(AlgVal),
    KeyBin = extract_secret_bytes(KeyVal),
    Obj = ?H:new_obj_proto(hmac_proto(), []),
    crypto_state_put(crypto_hmac, Obj, #{
        alg => AlgAtom,
        key => KeyBin,
        ctx => undefined,
        buf => undefined,
        finalized => false,
        flushed_digest => undefined,
        stream_init => false
    }),
    Obj.

%%====================================================================
%% Random
%%====================================================================

random_bytes(_This, Args) ->
    SizeVal = ?H:arg(Args, 0),
    Cb = ?H:arg(Args, 1),
    Size = ?H:to_int(SizeVal, -1),
    if
        Size < 0 ->
            ?H:throw_range_error(<<"The value of \"size\" is out of range. It must be >= 0">>);
        true ->
            Bin = crypto:strong_rand_bytes(Size),
            Buf = ?H:from_bytes(Bin),
            case ?H:is_callable(Cb) of
                true ->
                    ?H:post_callback(fun() ->
                        ?H:call(Cb, undefined, [null, Buf])
                    end),
                    undefined;
                false ->
                    Buf
            end
    end.

random_fill_sync(_This, Args) ->
    Buf = ?H:arg(Args, 0),
    OffsetArg = ?H:arg(Args, 1),
    SizeArg = ?H:arg(Args, 2),
    ByteLen = buffer_byte_length(Buf),
    Offset = case ?H:is_nullish(OffsetArg) of
        true -> 0;
        false -> ?H:to_int(OffsetArg, 0)
    end,
    Size = case ?H:is_nullish(SizeArg) of
        true -> max(0, ByteLen - Offset);
        false -> ?H:to_int(SizeArg, max(0, ByteLen - Offset))
    end,
    if
        Offset < 0 orelse Size < 0 orelse Offset + Size > ByteLen ->
            ?H:throw_range_error(<<"Offset/size out of range in randomFillSync">>);
        true ->
            RandBin = crypto:strong_rand_bytes(Size),
            write_bytes_into(Buf, Offset, RandBin),
            Buf
    end.

random_fill_async(_This, Args) ->
    Buf = ?H:arg(Args, 0),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    A3 = ?H:arg(Args, 3),
    {Offset, Size, Cb} =
        case ?H:is_callable(A1) of
            true -> {undefined, undefined, A1};
            false ->
                case ?H:is_callable(A2) of
                    true -> {A1, undefined, A2};
                    false -> {A1, A2, A3}
                end
        end,
    try
        Filled = random_fill_sync(undefined, [Buf, Offset, Size]),
        case ?H:is_callable(Cb) of
            true ->
                ?H:post_callback(fun() -> ?H:call(Cb, undefined, [null, Filled]) end),
                undefined;
            false ->
                Filled
        end
    catch
        throw:{ts_throw, Err} ->
            case ?H:is_callable(Cb) of
                true ->
                    ?H:post_callback(fun() -> ?H:call(Cb, undefined, [Err]) end),
                    undefined;
                false ->
                    sunbeam_rt:throw_js(Err)
            end
    end.

random_uuid(_This, Args) ->
    case ?H:arg(Args, 0) of
        undefined ->
            ok;
        {ts_obj, _} = Opts ->
            case ?H:get(Opts, <<"disableEntropyCache">>) of
                undefined -> ok;
                Flag when is_boolean(Flag) -> ok;
                _ ->
                    throw_invalid_arg_type(<<"The \"options.disableEntropyCache\" property must be of type boolean">>)
            end;
        {ts_proxy, _} = Opts ->
            case ?H:get(Opts, <<"disableEntropyCache">>) of
                undefined -> ok;
                Flag when is_boolean(Flag) -> ok;
                _ ->
                    throw_invalid_arg_type(<<"The \"options.disableEntropyCache\" property must be of type boolean">>)
            end;
        _ ->
            throw_invalid_arg_type(<<"The \"options\" argument must be of type object">>)
    end,
    <<A:32, B:16, _:4, C:12, _:2, D:14, E:48>> = crypto:strong_rand_bytes(16),
    iolist_to_binary(io_lib:format(
        "~8.16.0b-~4.16.0b-4~3.16.0b-~4.16.0b-~12.16.0b",
        [A, B, C, (2 bsl 14) bor D, E]
    )).

throw_invalid_arg_type(Msg) ->
    Err = ?H:make_error(<<"TypeError">>, Msg),
    ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_TYPE">>),
    sunbeam_rt:throw_js(Err).

random_int(_This, Args) ->
    A0 = ?H:arg(Args, 0),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    {Min, Max, Cb} =
        case ?H:is_nullish(A1) of
            true -> {0, ?H:to_int(A0, 0), undefined};
            false ->
                case ?H:is_callable(A1) of
                    true -> {0, ?H:to_int(A0, 0), A1};
                    false ->
                        case ?H:is_callable(A2) of
                            true -> {?H:to_int(A0, 0), ?H:to_int(A1, 0), A2};
                            false -> {?H:to_int(A0, 0), ?H:to_int(A1, 0), undefined}
                        end
                end
        end,
    if
        Max =< Min ->
            ?H:throw_range_error(<<"The value of \"max\" must be greater than \"min\"">>);
        true ->
            Val = uniform_random_int(Min, Max),
            case ?H:is_callable(Cb) of
                true ->
                    ?H:post_callback(fun() -> ?H:call(Cb, undefined, [null, Val]) end),
                    undefined;
                false ->
                    Val
            end
    end.

uniform_random_int(Min, Max) ->
    Range = Max - Min,
    Bits = bit_length(Range - 1, 1),
    ByteCount = max(1, (Bits + 7) div 8),
    Mask = (1 bsl Bits) - 1,
    Min + rejection_sample(Range, ByteCount, Mask).

bit_length(0, Acc) -> Acc;
bit_length(N, Acc) when N < 2 -> Acc;
bit_length(N, Acc) -> bit_length(N bsr 1, Acc + 1).

rejection_sample(Range, ByteCount, Mask) ->
    Bytes = crypto:strong_rand_bytes(ByteCount),
    Val = binary:decode_unsigned(Bytes, big) band Mask,
    if
        Val < Range -> Val;
        true -> rejection_sample(Range, ByteCount, Mask)
    end.

get_random_values(_This, Args) ->
    TypedArr = ?H:arg(Args, 0),
    case ?H:is_nullish(TypedArr) of
        true ->
            ?H:throw_type_error(<<"Failed to execute 'getRandomValues': argument must be a TypedArray">>);
        false ->
            Bpe = case ?H:get(TypedArr, <<"BYTES_PER_ELEMENT">>) of
                N when is_integer(N), N > 0 -> N;
                _ -> 1
            end,
            Len = case ?H:get(TypedArr, <<"length">>) of
                L when is_integer(L), L >= 0 -> L;
                _ -> buffer_byte_length(TypedArr)
            end,
            TotalBytes = Len * Bpe,
            if
                TotalBytes > 65536 ->
                    ?H:throw_error(<<"QuotaExceededError">>, <<"The ArrayBufferView's byte length exceeds 65536">>);
                true ->
                    RandBin = crypto:strong_rand_bytes(TotalBytes),
                    case Bpe of
                        1 ->
                            write_bytes_into(TypedArr, 0, RandBin);
                        _ ->
                            write_elements_into(TypedArr, 0, Bpe, RandBin)
                    end,
                    TypedArr
            end
    end.

%%====================================================================
%% Ciphers & Deciphers (CBC, CTR, GCM, ChaCha20-Poly1305, etc.)
%%====================================================================

create_cipheriv(_This, Args) ->
    make_cipher_obj(true, Args).

create_decipheriv(_This, Args) ->
    make_cipher_obj(false, Args).

cipher_proto() ->
    case ?H:pt_get(proto_crypto_cipher) of
        undefined ->
            Ctor = ?H:ctor(<<"Cipheriv">>, fun(This, _Args) -> This end, undefined),
            ?H:method(Ctor, <<"update">>, fun(Self, UArgs) ->
                {Data, InEnc, OutEnc} = case UArgs of
                    [D] -> {D, undefined, undefined};
                    [D, IE] -> {D, IE, undefined};
                    [D, IE, OE | _] -> {D, IE, OE};
                    [] -> {undefined, undefined, undefined}
                end,
                State = crypto_state_get(crypto_cipher, Self),
                case maps:get(finalized, State) of
                    true ->
                        ?H:throw_error(<<"Error">>, <<"Cipher already finalized">>);
                    false ->
                        case cipher_try_mutbuf_gcm(State, Data) of
                            {ok, OutBin, NewState} ->
                                crypto_state_put(crypto_cipher, Self, NewState),
                                format_output(OutBin, OutEnc);
                            fallback ->
                                InBin = case ?H:is_nullish(InEnc) of
                                    true -> data_to_bytes(Data, <<"utf8">>);
                                    false -> data_to_bytes(Data, InEnc)
                                end,
                                {OutBin, NewState} = cipher_do_update(State, InBin),
                                crypto_state_put(crypto_cipher, Self, NewState),
                                format_output(OutBin, OutEnc)
                        end
                end
            end),
            ?H:method(Ctor, <<"final">>, fun(Self, FArgs) ->
                OutEnc = case FArgs of [] -> undefined; [E | _] -> E end,
                State = crypto_state_get(crypto_cipher, Self),
                case maps:get(finalized, State) of
                    true ->
                        ?H:throw_error(<<"Error">>, <<"Cipher already finalized">>);
                    false ->
                        {OutBin, NewState} = cipher_do_final(State),
                        crypto_state_put(crypto_cipher, Self, NewState#{finalized => true}),
                        format_output(OutBin, OutEnc)
                end
            end),
            ?H:method(Ctor, <<"setAutoPadding">>, fun(Self, PArgs) ->
                Bool = ?H:to_bool(?H:arg(PArgs, 0, true)),
                State = crypto_state_get(crypto_cipher, Self),
                crypto_state_put(crypto_cipher, Self, State#{auto_padding => Bool}),
                Self
            end),
            ?H:method(Ctor, <<"setAAD">>, fun(Self, AArgs) ->
                AadBin = case ?H:arg(AArgs, 0) of
                    {ts_buf, _} = B -> sunbeam_node_buffer:get_bytes(B);
                    B when is_binary(B) -> B;
                    V -> ?H:to_bytes(V)
                end,
                State = crypto_state_get(crypto_cipher, Self),
                NewAad = case maps:get(aad, State) of
                    <<>> -> AadBin;
                    OldAad -> <<OldAad/binary, AadBin/binary>>
                end,
                crypto_state_put(crypto_cipher, Self, State#{aad => NewAad}),
                Self
            end),
            ?H:method(Ctor, <<"getAuthTag">>, fun(Self, _GArgs) ->
                State = crypto_state_get(crypto_cipher, Self),
                case {maps:get(is_aead, State), maps:get(encrypt, State), maps:get(tag, State)} of
                    {true, true, TagBin} when is_binary(TagBin) ->
                        sunbeam_node_buffer:from_binary(TagBin);
                    _ ->
                        ?H:throw_error(<<"Error">>, <<"Invalid state for getAuthTag">>)
                end
            end),
            ?H:method(Ctor, <<"setAuthTag">>, fun(Self, TArgs) ->
                TagVal = ?H:arg(TArgs, 0),
                TagBin = case TagVal of
                    {ts_buf, _} -> sunbeam_node_buffer:get_bytes(TagVal);
                    _ ->
                        Enc = ?H:arg(TArgs, 1),
                        case ?H:is_nullish(Enc) of
                            true -> data_to_bytes(TagVal, <<"utf8">>);
                            false -> data_to_bytes(TagVal, Enc)
                        end
                end,
                State = crypto_state_get(crypto_cipher, Self),
                crypto_state_put(crypto_cipher, Self, State#{tag => TagBin}),
                Self
            end),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_crypto_cipher, Proto),
            Proto;
        Cached ->
            Cached
    end.

make_cipher_obj(Encrypt, [AlgVal, KeyVal, IvVal]) ->
    make_cipher_obj_impl(Encrypt, AlgVal, KeyVal, IvVal, undefined);
make_cipher_obj(Encrypt, Args) ->
    make_cipher_obj_impl(Encrypt, ?H:arg(Args, 0), ?H:arg(Args, 1), ?H:arg(Args, 2), ?H:arg(Args, 3)).

make_cipher_obj_impl(Encrypt, AlgVal, KeyVal, IvVal, Opts) ->
    {CipherAtom, IsAead} = parse_cipher_alg(AlgVal),
    KeyBin = extract_secret_bytes(KeyVal),
    IvBin = case IvVal of
        {ts_buf, _} -> sunbeam_node_buffer:get_bytes(IvVal);
        B when is_binary(B) -> B;
        undefined -> <<>>;
        null -> <<>>;
        _ -> ?H:to_bytes(IvVal)
    end,
    AuthTagLen = case Opts of
        undefined -> 16;
        null -> 16;
        _ -> ?H:to_int(?H:get(Opts, <<"authTagLength">>), 16)
    end,
    %% Validate key/IV lengths early for clear errors
    validate_cipher_params(CipherAtom, KeyBin, IvBin),
    InitState = #{
        alg => CipherAtom,
        is_aead => IsAead,
        encrypt => Encrypt,
        key => KeyBin,
        iv => IvBin,
        auto_padding => true,
        ctx => undefined,
        ctr_ctx => undefined,
        aead_data => [],
        aad => <<>>,
        tag => undefined,
        tag_len => AuthTagLen,
        finalized => false
    },
    Obj = ?H:new_obj_proto(cipher_proto(), []),
    crypto_state_put(crypto_cipher, Obj, InitState),
    Obj.

cipher_try_mutbuf_gcm(
    State = #{is_aead := true, encrypt := true, alg := Alg, key := Key, iv := Iv, aad := Aad, tag_len := TagLen, aead_data := []},
    {ts_buf, _} = Data
) when byte_size(Iv) =:= 12 ->
    case ?H:nif_loaded() andalso is_aes_gcm(Alg) of
        true ->
            case sunbeam_node_buffer:get_mutbuf_view(Data) of
                {ok, Res, Off, Len} ->
                    case sunbeam_nif:crypto_aes_gcm_enc_mutbuf(Key, Iv, Res, Off, Len, Aad, TagLen) of
                        {ok, CtBin, TagBin} ->
                            {ok, CtBin, State#{aead_data => [{mutbuf_ref, Res, Off, Len}], tag => TagBin, gcm_single => true}};
                        {error, _} ->
                            fallback
                    end;
                none ->
                    fallback
            end;
        false ->
            fallback
    end;
cipher_try_mutbuf_gcm(
    State = #{is_aead := true, encrypt := false, alg := Alg, key := Key, iv := Iv, aad := Aad, tag := TagBin, aead_data := []},
    {ts_buf, _} = Data
) when byte_size(Iv) =:= 12, is_binary(TagBin) ->
    case ?H:nif_loaded() andalso is_aes_gcm(Alg) of
        true ->
            case sunbeam_node_buffer:get_mutbuf_view(Data) of
                {ok, Res, Off, Len} ->
                    case sunbeam_nif:crypto_aes_gcm_dec_mutbuf(Key, Iv, Res, Off, Len, Aad, TagBin, byte_size(TagBin)) of
                        {ok, PtBin} ->
                            {ok, PtBin, State#{aead_data => [{mutbuf_ref, Res, Off, Len}], gcm_auth_ok => true, gcm_single => true}};
                        {error, _} ->
                            fallback
                    end;
                none ->
                    fallback
            end;
        false ->
            fallback
    end;
cipher_try_mutbuf_gcm(_, _) ->
    fallback.

cipher_do_update(State = #{is_aead := false, ctx := undefined, alg := Alg, key := Key, iv := Iv, encrypt := Enc, auto_padding := AutoPad}, InBin) ->
    Opts = case is_block_cipher(Alg) of
        true ->
            PadOpt = case AutoPad of true -> pkcs_padding; false -> none end,
            [{encrypt, Enc}, {padding, PadOpt}];
        false ->
            [{encrypt, Enc}]
    end,
    Ctx = case Iv of
        <<>> -> crypto:crypto_init(Alg, Key, Opts);
        _ -> crypto:crypto_init(Alg, Key, Iv, Opts)
    end,
    Out = crypto:crypto_update(Ctx, InBin),
    {Out, State#{ctx => Ctx}};
cipher_do_update(State = #{is_aead := false, ctx := Ctx}, InBin) ->
    Out = crypto:crypto_update(Ctx, InBin),
    {Out, State};
cipher_do_update(State = #{is_aead := true, encrypt := true, alg := Alg, key := Key, iv := Iv, aad := Aad, tag_len := TagLen, aead_data := []}, InBin) when byte_size(Iv) =:= 12 ->
    case ?H:nif_loaded() andalso is_aes_gcm(Alg) of
        true ->
            case sunbeam_nif:crypto_aes_gcm_enc(Key, Iv, InBin, Aad, TagLen) of
                {ok, CtBin, TagBin} ->
                    {CtBin, State#{aead_data => [InBin], tag => TagBin, gcm_single => true}};
                {error, _} ->
                    cipher_do_update_aead_stream(State, InBin)
            end;
        false ->
            cipher_do_update_aead_stream(State, InBin)
    end;
cipher_do_update(State = #{is_aead := true, encrypt := false, alg := Alg, key := Key, iv := Iv, aad := Aad, tag := TagBin, aead_data := []}, InBin) when byte_size(Iv) =:= 12, is_binary(TagBin) ->
    case ?H:nif_loaded() andalso is_aes_gcm(Alg) of
        true ->
            case sunbeam_nif:crypto_aes_gcm_dec(Key, Iv, InBin, Aad, TagBin, byte_size(TagBin)) of
                {ok, PtBin} ->
                    {PtBin, State#{aead_data => [InBin], gcm_auth_ok => true, gcm_single => true}};
                {error, _} ->
                    cipher_do_update_aead_stream(State, InBin)
            end;
        false ->
            cipher_do_update_aead_stream(State, InBin)
    end;
cipher_do_update(State = #{is_aead := true, gcm_single := true, alg := Alg, key := Key, iv := Iv, encrypt := Enc, aead_data := [First0]}, InBin) ->
    %% Multi-chunk fallback after a fast single-chunk first update: advance CTR past FirstBin
    FirstBin = case First0 of
        {mutbuf_ref, Res, Off, Len} -> sunbeam_nif:mutbuf_to_bin(Res, Off, Len);
        B when is_binary(B) -> B
    end,
    NewAcc = [InBin, FirstBin],
    case aead_stream_ctr_spec(Alg, Iv) of
        {ok, CtrAlg, CtrIv} ->
            CtrCtx = crypto:crypto_init(CtrAlg, Key, CtrIv, Enc),
            _ = crypto:crypto_update(CtrCtx, FirstBin),
            Out = crypto:crypto_update(CtrCtx, InBin),
            {Out, State#{ctr_ctx => CtrCtx, aead_data => NewAcc, gcm_single => false, gcm_auth_ok => false, tag => case Enc of true -> undefined; false -> maps:get(tag, State) end}};
        none ->
            {<<>>, State#{aead_data => NewAcc, gcm_single => false, gcm_auth_ok => false}}
    end;
cipher_do_update(State = #{is_aead := true}, InBin) ->
    cipher_do_update_aead_stream(State, InBin).

cipher_do_update_aead_stream(State = #{alg := Alg, key := Key, iv := Iv, encrypt := Enc, ctr_ctx := CtrCtx0, aead_data := Acc}, InBin) ->
    NewAcc = [InBin | Acc],
    case aead_stream_ctr_spec(Alg, Iv) of
        {ok, CtrAlg, CtrIv} ->
            CtrCtx = case CtrCtx0 of
                undefined -> crypto:crypto_init(CtrAlg, Key, CtrIv, Enc);
                Existing -> Existing
            end,
            Out = crypto:crypto_update(CtrCtx, InBin),
            {Out, State#{ctr_ctx => CtrCtx, aead_data => NewAcc}};
        none ->
            %% Non-standard IV length for GCM/CCM: buffer until final()
            {<<>>, State#{aead_data => NewAcc}}
    end.

cipher_do_final(State = #{is_aead := false, ctx := undefined, alg := Alg, key := Key, iv := Iv, encrypt := Enc, auto_padding := AutoPad}) ->
    Opts = case is_block_cipher(Alg) of
        true ->
            PadOpt = case AutoPad of true -> pkcs_padding; false -> none end,
            [{encrypt, Enc}, {padding, PadOpt}];
        false ->
            [{encrypt, Enc}]
    end,
    Ctx = case Iv of
        <<>> -> crypto:crypto_init(Alg, Key, Opts);
        _ -> crypto:crypto_init(Alg, Key, Iv, Opts)
    end,
    Out = try crypto:crypto_final(Ctx)
          catch error:Reason -> ?H:throw_error(<<"Error">>, iolist_to_binary(io_lib:format("Cipher final error: ~p", [Reason])))
          end,
    {Out, State#{ctx => Ctx}};
cipher_do_final(State = #{is_aead := false, ctx := Ctx}) ->
    Out = try crypto:crypto_final(Ctx)
          catch error:Reason -> ?H:throw_error(<<"Error">>, iolist_to_binary(io_lib:format("Cipher final error: ~p", [Reason])))
          end,
    {Out, State};
cipher_do_final(State = #{is_aead := true, encrypt := true, gcm_single := true, tag := TagBin}) when is_binary(TagBin) ->
    %% Single-pass AES-GCM encrypt already computed ciphertext + auth tag in update()!
    {<<>>, State};
cipher_do_final(State = #{is_aead := true, encrypt := true, alg := Alg, key := Key, iv := Iv, aad := Aad, tag_len := TagLen, aead_data := Acc, ctr_ctx := CtrCtx}) ->
    AllPlain = iolist_to_binary(lists:reverse(Acc)),
    {FullCt, Tag} = case ?H:nif_loaded() andalso is_aes_gcm(Alg) of
        true ->
            case sunbeam_nif:crypto_aes_gcm_enc(Key, Iv, AllPlain, Aad, TagLen) of
                {ok, CtBin, TagBin} ->
                    {CtBin, TagBin};
                {error, Reason} ->
                    ?H:throw_error(<<"Error">>, iolist_to_binary(io_lib:format("AEAD encrypt error: ~p", [Reason])))
            end;
        false ->
            try
                crypto:crypto_one_time_aead(Alg, Key, Iv, AllPlain, Aad, TagLen, true)
            catch
                error:Reason ->
                    ?H:throw_error(<<"Error">>, iolist_to_binary(io_lib:format("AEAD encrypt error: ~p", [Reason])))
            end
    end,
    Out = case CtrCtx of
        undefined ->
            case aead_stream_ctr_spec(Alg, Iv) of
                {ok, _, _} -> <<>>;
                none -> FullCt
            end;
        _ ->
            <<>>
    end,
    {Out, State#{tag => Tag}};
cipher_do_final(State = #{is_aead := true, encrypt := false, gcm_single := true, gcm_auth_ok := true}) ->
    %% Single-pass AES-GCM decrypt already authenticated + decrypted in update()!
    {<<>>, State};
cipher_do_final(State = #{is_aead := true, encrypt := false, alg := Alg, key := Key, iv := Iv, aad := Aad, tag := Tag, aead_data := Acc, ctr_ctx := CtrCtx}) ->
    case Tag of
        undefined ->
            ?H:throw_error(<<"Error">>, <<"Unsupported state or unable to authenticate data">>);
        TagBin when is_binary(TagBin) ->
            AllCt = iolist_to_binary(lists:reverse(Acc)),
            DecRes = case ?H:nif_loaded() andalso is_aes_gcm(Alg) of
                true ->
                    case sunbeam_nif:crypto_aes_gcm_dec(Key, Iv, AllCt, Aad, TagBin, byte_size(TagBin)) of
                        {ok, PtBin} -> PtBin;
                        {error, _} -> error
                    end;
                false ->
                    crypto:crypto_one_time_aead(Alg, Key, Iv, AllCt, Aad, TagBin, false)
            end,
            case DecRes of
                error ->
                    ?H:throw_error(<<"Error">>, <<"Unsupported state or unable to authenticate data">>);
                FullPlain when is_binary(FullPlain) ->
                    Out = case CtrCtx of
                        undefined ->
                            case aead_stream_ctr_spec(Alg, Iv) of
                                {ok, _, _} -> <<>>;
                                none -> FullPlain
                            end;
                        _ ->
                            <<>>
                    end,
                    {Out, State}
            end
    end.

is_aes_gcm(aes_128_gcm) -> true;
is_aes_gcm(aes_192_gcm) -> true;
is_aes_gcm(aes_256_gcm) -> true;
is_aes_gcm(_) -> false.

aead_stream_ctr_spec(aes_128_gcm, Iv) when byte_size(Iv) =:= 12 ->
    {ok, aes_128_ctr, <<Iv/binary, 2:32/big>>};
aead_stream_ctr_spec(aes_192_gcm, Iv) when byte_size(Iv) =:= 12 ->
    {ok, aes_192_ctr, <<Iv/binary, 2:32/big>>};
aead_stream_ctr_spec(aes_256_gcm, Iv) when byte_size(Iv) =:= 12 ->
    {ok, aes_256_ctr, <<Iv/binary, 2:32/big>>};
aead_stream_ctr_spec(chacha20_poly1305, Iv) when byte_size(Iv) =:= 12 ->
    {ok, chacha20, <<1:32/little, Iv/binary>>};
aead_stream_ctr_spec(_, _) ->
    none.

is_block_cipher(aes_128_cbc) -> true;
is_block_cipher(aes_192_cbc) -> true;
is_block_cipher(aes_256_cbc) -> true;
is_block_cipher(aes_128_ecb) -> true;
is_block_cipher(aes_192_ecb) -> true;
is_block_cipher(aes_256_ecb) -> true;
is_block_cipher(des_cbc) -> true;
is_block_cipher(des_ecb) -> true;
is_block_cipher(des_ede3_cbc) -> true;
is_block_cipher(_) -> false.

validate_cipher_params(aes_256_gcm, KeyBin, IvBin) when byte_size(KeyBin) =:= 32, byte_size(IvBin) =:= 12 ->
    ok;
validate_cipher_params(aes_128_gcm, KeyBin, IvBin) when byte_size(KeyBin) =:= 16, byte_size(IvBin) =:= 12 ->
    ok;
validate_cipher_params(Alg, KeyBin, IvBin) ->
    ExpectedKey = cipher_key_len(Alg),
    if
        ExpectedKey > 0 andalso byte_size(KeyBin) =/= ExpectedKey ->
            ?H:throw_range_error(<<"Invalid key length">>);
        true -> ok
    end,
    case cipher_iv_check(Alg, byte_size(IvBin)) of
        ok -> ok;
        error -> ?H:throw_range_error(<<"Invalid initialization vector">>)
    end.

cipher_key_len(aes_128_cbc) -> 16;
cipher_key_len(aes_128_ctr) -> 16;
cipher_key_len(aes_128_gcm) -> 16;
cipher_key_len(aes_128_ccm) -> 16;
cipher_key_len(aes_128_ecb) -> 16;
cipher_key_len(aes_128_ofb) -> 16;
cipher_key_len(aes_128_cfb128) -> 16;
cipher_key_len(aes_192_cbc) -> 24;
cipher_key_len(aes_192_ctr) -> 24;
cipher_key_len(aes_192_gcm) -> 24;
cipher_key_len(aes_192_ccm) -> 24;
cipher_key_len(aes_192_ecb) -> 24;
cipher_key_len(aes_192_ofb) -> 24;
cipher_key_len(aes_192_cfb128) -> 24;
cipher_key_len(aes_256_cbc) -> 32;
cipher_key_len(aes_256_ctr) -> 32;
cipher_key_len(aes_256_gcm) -> 32;
cipher_key_len(aes_256_ccm) -> 32;
cipher_key_len(aes_256_ecb) -> 32;
cipher_key_len(aes_256_ofb) -> 32;
cipher_key_len(aes_256_cfb128) -> 32;
cipher_key_len(chacha20_poly1305) -> 32;
cipher_key_len(chacha20) -> 32;
cipher_key_len(_) -> 0.

cipher_iv_check(aes_128_ecb, 0) -> ok;
cipher_iv_check(aes_192_ecb, 0) -> ok;
cipher_iv_check(aes_256_ecb, 0) -> ok;
cipher_iv_check(aes_128_gcm, N) when N > 0 -> ok;
cipher_iv_check(aes_192_gcm, N) when N > 0 -> ok;
cipher_iv_check(aes_256_gcm, N) when N > 0 -> ok;
cipher_iv_check(chacha20_poly1305, 12) -> ok;
cipher_iv_check(aes_128_cbc, 16) -> ok;
cipher_iv_check(aes_192_cbc, 16) -> ok;
cipher_iv_check(aes_256_cbc, 16) -> ok;
cipher_iv_check(aes_128_ctr, 16) -> ok;
cipher_iv_check(aes_192_ctr, 16) -> ok;
cipher_iv_check(aes_256_ctr, 16) -> ok;
cipher_iv_check(_, N) when N >= 0 -> ok;
cipher_iv_check(_, _) -> error.

%%====================================================================
%% PBKDF2 & Scrypt
%%====================================================================

pbkdf2_sync(_This, Args) ->
    Pass = ?H:to_bytes(?H:arg(Args, 0)),
    Salt = ?H:to_bytes(?H:arg(Args, 1)),
    Iters = ?H:to_int(?H:arg(Args, 2), 0),
    KeyLen = ?H:to_int(?H:arg(Args, 3), 0),
    Digest = parse_hash_alg(?H:arg(Args, 4, <<"sha1">>)),
    if
        Iters < 1 -> ?H:throw_range_error(<<"iterations must be >= 1">>);
        KeyLen < 0 -> ?H:throw_range_error(<<"keylen must be >= 0">>);
        true ->
            DK = fast_pbkdf2(Digest, Pass, Salt, Iters, KeyLen),
            ?H:from_bytes(DK)
    end.

fast_pbkdf2(Digest, Pass, Salt, Iters, KeyLen) ->
    case ?H:nif_loaded() of
        true ->
            case sunbeam_nif:crypto_pbkdf2(Digest, Pass, Salt, Iters, KeyLen) of
                {ok, DK} -> DK;
                {error, _} -> crypto:pbkdf2_hmac(Digest, Pass, Salt, Iters, KeyLen)
            end;
        false ->
            crypto:pbkdf2_hmac(Digest, Pass, Salt, Iters, KeyLen)
    end.

pbkdf2_promise(_This, Args) ->
    Pass = ?H:to_bytes(?H:arg(Args, 0)),
    Salt = ?H:to_bytes(?H:arg(Args, 1)),
    Iters = ?H:to_int(?H:arg(Args, 2), 0),
    KeyLen = ?H:to_int(?H:arg(Args, 3), 0),
    DigestVal = ?H:arg(Args, 4, <<"sha1">>),
    Prom = sunbeam_builtins:promise_new(),
    sunbeam_rt:escape_req_arena(),
    sunbeam_event_loop:enter_active_proc(),
    spawn(fun() ->
        try
            Digest = parse_hash_alg(DigestVal),
            if
                Iters < 1 -> ?H:throw_range_error(<<"iterations must be >= 1">>);
                KeyLen < 0 -> ?H:throw_range_error(<<"keylen must be >= 0">>);
                true ->
                    DK = fast_pbkdf2(Digest, Pass, Salt, Iters, KeyLen),
                    Buf = sunbeam_node_buffer:from_binary(DK),
                    sunbeam_builtins:promise_resolve(Prom, Buf)
            end
        catch
            throw:{ts_throw, JsErr} ->
                sunbeam_builtins:promise_reject(Prom, JsErr);
            _:Reason ->
                sunbeam_builtins:promise_reject(Prom, ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason]))))
        after
            sunbeam_event_loop:leave_active_proc()
        end
    end),
    Prom.

pbkdf2_async(_This, Args) ->
    Pass = ?H:to_bytes(?H:arg(Args, 0)),
    Salt = ?H:to_bytes(?H:arg(Args, 1)),
    Iters = ?H:to_int(?H:arg(Args, 2), 0),
    KeyLen = ?H:to_int(?H:arg(Args, 3), 0),
    DigestVal = ?H:arg(Args, 4, <<"sha1">>),
    Cb = ?H:arg(Args, 5),
    sunbeam_rt:escape_req_arena(),
    sunbeam_event_loop:enter_active_proc(),
    spawn(fun() ->
        Res = try
            Digest = parse_hash_alg(DigestVal),
            DK = fast_pbkdf2(Digest, Pass, Salt, Iters, KeyLen),
            {ok, sunbeam_node_buffer:from_binary(DK)}
        catch
            throw:{ts_throw, JsErr} -> {err, JsErr};
            _:Reason -> {err, ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason])))}
        end,
        try
            case {Res, ?H:is_callable(Cb)} of
                {{ok, Buf}, true} -> ?H:call(Cb, undefined, [null, Buf]);
                {{err, E}, true} -> ?H:call(Cb, undefined, [E]);
                _ -> ok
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

scrypt_sync(_This, Args) ->
    Pass = ?H:to_bytes(?H:arg(Args, 0)),
    Salt = ?H:to_bytes(?H:arg(Args, 1)),
    KeyLen = ?H:to_int(?H:arg(Args, 2), 0),
    Opts = ?H:arg(Args, 3),
    {N, R, P} = parse_scrypt_opts(Opts),
    if
        KeyLen < 0 -> ?H:throw_range_error(<<"keylen must be >= 0">>);
        true ->
            DK = scrypt_derive(Pass, Salt, N, R, P, KeyLen),
            ?H:from_bytes(DK)
    end.

scrypt_promise(_This, Args) ->
    Pass = ?H:to_bytes(?H:arg(Args, 0)),
    Salt = ?H:to_bytes(?H:arg(Args, 1)),
    KeyLen = ?H:to_int(?H:arg(Args, 2), 0),
    Opts = ?H:arg(Args, 3),
    {N, R, P} = parse_scrypt_opts(Opts),
    Prom = sunbeam_builtins:promise_new(),
    sunbeam_rt:escape_req_arena(),
    sunbeam_event_loop:enter_active_proc(),
    spawn(fun() ->
        try
            if
                KeyLen < 0 -> ?H:throw_range_error(<<"keylen must be >= 0">>);
                true ->
                    DK = scrypt_derive(Pass, Salt, N, R, P, KeyLen),
                    Buf = sunbeam_node_buffer:from_binary(DK),
                    sunbeam_builtins:promise_resolve(Prom, Buf)
            end
        catch
            throw:{ts_throw, JsErr} ->
                sunbeam_builtins:promise_reject(Prom, JsErr);
            _:Reason ->
                sunbeam_builtins:promise_reject(Prom, ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason]))))
        after
            sunbeam_event_loop:leave_active_proc()
        end
    end),
    Prom.

scrypt_async(_This, Args) ->
    Pass = ?H:to_bytes(?H:arg(Args, 0)),
    Salt = ?H:to_bytes(?H:arg(Args, 1)),
    KeyLen = ?H:to_int(?H:arg(Args, 2), 0),
    A3 = ?H:arg(Args, 3),
    A4 = ?H:arg(Args, 4),
    {Opts, Cb} = case ?H:is_callable(A3) of
        true -> {undefined, A3};
        false -> {A3, A4}
    end,
    {N, R, P} = parse_scrypt_opts(Opts),
    sunbeam_rt:escape_req_arena(),
    sunbeam_event_loop:enter_active_proc(),
    spawn(fun() ->
        Res = try
            DK = scrypt_derive(Pass, Salt, N, R, P, KeyLen),
            {ok, sunbeam_node_buffer:from_binary(DK)}
        catch
            throw:{ts_throw, JsErr} -> {err, JsErr};
            _:Reason -> {err, ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [Reason])))}
        end,
        try
            case {Res, ?H:is_callable(Cb)} of
                {{ok, Buf}, true} -> ?H:call(Cb, undefined, [null, Buf]);
                {{err, E}, true} -> ?H:call(Cb, undefined, [E]);
                _ -> ok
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

parse_scrypt_opts(Opts) ->
    case ?H:is_nullish(Opts) of
        true -> {16384, 8, 1};
        false ->
            N0 = case ?H:get(Opts, <<"N">>) of
                undefined -> ?H:get(Opts, <<"cost">>, 16384);
                V -> V
            end,
            R0 = case ?H:get(Opts, <<"r">>) of
                undefined -> ?H:get(Opts, <<"blockSize">>, 8);
                V1 -> V1
            end,
            P0 = case ?H:get(Opts, <<"p">>) of
                undefined -> ?H:get(Opts, <<"parallelization">>, 1);
                V2 -> V2
            end,
            {?H:to_int(N0, 16384), ?H:to_int(R0, 8), ?H:to_int(P0, 1)}
    end.

%% RFC 7914 scrypt using OTP crypto:pbkdf2_hmac + Salsa20/8
scrypt_derive(Pass, Salt, N, R, P, DkLen) ->
    BlockSize = 128 * R,
    B0 = crypto:pbkdf2_hmac(sha256, Pass, Salt, 1, P * BlockSize),
    MixedBlocks = scrypt_mix_blocks(B0, BlockSize, N, R, []),
    MixedSalt = iolist_to_binary(MixedBlocks),
    crypto:pbkdf2_hmac(sha256, Pass, MixedSalt, 1, DkLen).

scrypt_mix_blocks(<<>>, _BlockSize, _N, _R, Acc) ->
    lists:reverse(Acc);
scrypt_mix_blocks(Bin, BlockSize, N, R, Acc) ->
    <<Block:BlockSize/binary, Rest/binary>> = Bin,
    Mixed = scrypt_romix(Block, N, R),
    scrypt_mix_blocks(Rest, BlockSize, N, R, [Mixed | Acc]).

scrypt_romix(Block, N, R) ->
    {X1, VMap} = romix_fill(0, N, R, Block, #{}),
    romix_lookup(0, N, R, X1, VMap).

romix_fill(I, N, _R, X, VMap) when I >= N ->
    {X, VMap};
romix_fill(I, N, R, X, VMap) ->
    XNext = scrypt_blockmix(X, R),
    romix_fill(I + 1, N, R, XNext, VMap#{I => X}).

romix_lookup(I, N, _R, X, _VMap) when I >= N ->
    X;
romix_lookup(I, N, R, X, VMap) ->
    J = integerify(X, R) band (N - 1),
    VJ = maps:get(J, VMap),
    Xored = crypto:exor(X, VJ),
    XNext = scrypt_blockmix(Xored, R),
    romix_lookup(I + 1, N, R, XNext, VMap).

integerify(X, R) ->
    Offset = (2 * R - 1) * 64,
    <<_:Offset/binary, J:64/little-unsigned-integer, _/binary>> = X,
    J.

scrypt_blockmix(B, R) ->
    LastOffset = (2 * R - 1) * 64,
    <<_:LastOffset/binary, X0:64/binary>> = B,
    blockmix_loop(B, 0, X0, [], []).

blockmix_loop(<<>>, _Idx, _X, Evens, Odds) ->
    iolist_to_binary([lists:reverse(Evens), lists:reverse(Odds)]);
blockmix_loop(<<Chunk:64/binary, Rest/binary>>, Idx, X, Evens, Odds) ->
    T = crypto:exor(X, Chunk),
    X1 = salsa20_8(T),
    case Idx band 1 of
        0 -> blockmix_loop(Rest, Idx + 1, X1, [X1 | Evens], Odds);
        1 -> blockmix_loop(Rest, Idx + 1, X1, Evens, [X1 | Odds])
    end.

-define(U32(X), ((X) band 16#ffffffff)).
-define(ROTL(V, N), (((V bsl N) bor (V bsr (32 - N))) band 16#ffffffff)).

salsa20_8(<<
    X0:32/little, X1:32/little, X2:32/little, X3:32/little,
    X4:32/little, X5:32/little, X6:32/little, X7:32/little,
    X8:32/little, X9:32/little, X10:32/little, X11:32/little,
    X12:32/little, X13:32/little, X14:32/little, X15:32/little
>>) ->
    {Y0, Y1, Y2, Y3, Y4, Y5, Y6, Y7, Y8, Y9, Y10, Y11, Y12, Y13, Y14, Y15} =
        salsa_rounds(4, X0, X1, X2, X3, X4, X5, X6, X7, X8, X9, X10, X11, X12, X13, X14, X15),
    <<
        ?U32(X0 + Y0):32/little, ?U32(X1 + Y1):32/little,
        ?U32(X2 + Y2):32/little, ?U32(X3 + Y3):32/little,
        ?U32(X4 + Y4):32/little, ?U32(X5 + Y5):32/little,
        ?U32(X6 + Y6):32/little, ?U32(X7 + Y7):32/little,
        ?U32(X8 + Y8):32/little, ?U32(X9 + Y9):32/little,
        ?U32(X10 + Y10):32/little, ?U32(X11 + Y11):32/little,
        ?U32(X12 + Y12):32/little, ?U32(X13 + Y13):32/little,
        ?U32(X14 + Y14):32/little, ?U32(X15 + Y15):32/little
    >>.

salsa_rounds(0, X0, X1, X2, X3, X4, X5, X6, X7, X8, X9, X10, X11, X12, X13, X14, X15) ->
    {X0, X1, X2, X3, X4, X5, X6, X7, X8, X9, X10, X11, X12, X13, X14, X15};
salsa_rounds(K, X0, X1, X2, X3, X4, X5, X6, X7, X8, X9, X10, X11, X12, X13, X14, X15) ->
    %% Column round
    A4 = X4 bxor ?ROTL(?U32(X0 + X12), 7),
    A8 = X8 bxor ?ROTL(?U32(A4 + X0), 9),
    A12 = X12 bxor ?ROTL(?U32(A8 + A4), 13),
    A0 = X0 bxor ?ROTL(?U32(A12 + A8), 18),

    A9 = X9 bxor ?ROTL(?U32(X5 + X1), 7),
    A13 = X13 bxor ?ROTL(?U32(A9 + X5), 9),
    A1 = X1 bxor ?ROTL(?U32(A13 + A9), 13),
    A5 = X5 bxor ?ROTL(?U32(A1 + A13), 18),

    A14 = X14 bxor ?ROTL(?U32(X10 + X6), 7),
    A2 = X2 bxor ?ROTL(?U32(A14 + X10), 9),
    A6 = X6 bxor ?ROTL(?U32(A2 + A14), 13),
    A10 = X10 bxor ?ROTL(?U32(A6 + A2), 18),

    A3 = X3 bxor ?ROTL(?U32(X15 + X11), 7),
    A7 = X7 bxor ?ROTL(?U32(A3 + X15), 9),
    A11 = X11 bxor ?ROTL(?U32(A7 + A3), 13),
    A15 = X15 bxor ?ROTL(?U32(A11 + A7), 18),

    %% Row round
    B1 = A1 bxor ?ROTL(?U32(A0 + A3), 7),
    B2 = A2 bxor ?ROTL(?U32(B1 + A0), 9),
    B3 = A3 bxor ?ROTL(?U32(B2 + B1), 13),
    B0 = A0 bxor ?ROTL(?U32(B3 + B2), 18),

    B6 = A6 bxor ?ROTL(?U32(A5 + A4), 7),
    B7 = A7 bxor ?ROTL(?U32(B6 + A5), 9),
    B4 = A4 bxor ?ROTL(?U32(B7 + B6), 13),
    B5 = A5 bxor ?ROTL(?U32(B4 + B7), 18),

    B11 = A11 bxor ?ROTL(?U32(A10 + A9), 7),
    B8 = A8 bxor ?ROTL(?U32(B11 + A10), 9),
    B9 = A9 bxor ?ROTL(?U32(B8 + B11), 13),
    B10 = A10 bxor ?ROTL(?U32(B9 + B8), 18),

    B12 = A12 bxor ?ROTL(?U32(A15 + A14), 7),
    B13 = A13 bxor ?ROTL(?U32(B12 + A15), 9),
    B14 = A14 bxor ?ROTL(?U32(B13 + B12), 13),
    B15 = A15 bxor ?ROTL(?U32(B14 + B13), 18),

    salsa_rounds(K - 1, B0, B1, B2, B3, B4, B5, B6, B7, B8, B9, B10, B11, B12, B13, B14, B15).

%%====================================================================
%% Key Pairs, KeyObjects, Sign & Verify
%%====================================================================

generate_key_pair_sync(_This, Args) ->
    TypeBin = string:lowercase(?H:to_bin(?H:arg(Args, 0))),
    Opts = ?H:arg(Args, 1),
    {PubKeyTerm, PrivKeyTerm, AsymType} = generate_raw_keypair(TypeBin, Opts),
    PubEnc = case ?H:is_nullish(Opts) of true -> undefined; false -> ?H:get(Opts, <<"publicKeyEncoding">>) end,
    PrivEnc = case ?H:is_nullish(Opts) of true -> undefined; false -> ?H:get(Opts, <<"privateKeyEncoding">>) end,
    PubOut = case ?H:is_nullish(PubEnc) of
        true -> make_key_object(<<"public">>, AsymType, PubKeyTerm);
        false -> export_key_term(<<"public">>, AsymType, PubKeyTerm, PubEnc)
    end,
    PrivOut = case ?H:is_nullish(PrivEnc) of
        true -> make_key_object(<<"private">>, AsymType, PrivKeyTerm);
        false -> export_key_term(<<"private">>, AsymType, PrivKeyTerm, PrivEnc)
    end,
    ?H:new_obj([
        {<<"publicKey">>, PubOut},
        {<<"privateKey">>, PrivOut}
    ]).

generate_key_pair_async(_This, Args) ->
    TypeArg = ?H:arg(Args, 0),
    A1 = ?H:arg(Args, 1),
    A2 = ?H:arg(Args, 2),
    {Opts, Cb} = case ?H:is_callable(A1) of
        true -> {undefined, A1};
        false -> {A1, A2}
    end,
    HandleId = {keygen, erlang:unique_integer([positive])},
    ?H:event_loop_ref(HandleId),
    sunbeam_rt:escape_req_arena(),
    spawn(fun() ->
        Res = try
            Pair = generate_key_pair_sync(undefined, [TypeArg, Opts]),
            {ok, ?H:get(Pair, <<"publicKey">>), ?H:get(Pair, <<"privateKey">>)}
        catch
            throw:{ts_throw, E} -> {err, E};
            _:R -> {err, ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [R])))}
        end,
        ?H:post_callback(fun() ->
            ?H:event_loop_unref(HandleId),
            case {Res, ?H:is_callable(Cb)} of
                {{ok, Pub, Priv}, true} -> ?H:call(Cb, undefined, [null, Pub, Priv]);
                {{err, Err}, true} -> ?H:call(Cb, undefined, [Err]);
                _ -> ok
            end
        end)
    end),
    undefined.

generate_raw_keypair(<<"rsa">>, Opts) ->
    ModLen = case ?H:is_nullish(Opts) of
        true -> 2048;
        false -> ?H:to_int(?H:get(Opts, <<"modulusLength">>), 2048)
    end,
    PubExp = case ?H:is_nullish(Opts) of
        true -> 65537;
        false -> ?H:to_int(?H:get(Opts, <<"publicExponent">>), 65537)
    end,
    Priv = public_key:generate_key({rsa, ModLen, PubExp}),
    Pub = {'RSAPublicKey', element(3, Priv), element(4, Priv)},
    {Pub, Priv, <<"rsa">>};
generate_raw_keypair(<<"ed25519">>, _Opts) ->
    Priv = public_key:generate_key({namedCurve, ed25519}),
    Pub = {{'ECPoint', element(5, Priv)}, element(4, Priv)},
    {Pub, Priv, <<"ed25519">>};
generate_raw_keypair(<<"ed448">>, _Opts) ->
    Priv = public_key:generate_key({namedCurve, ed448}),
    Pub = {{'ECPoint', element(5, Priv)}, element(4, Priv)},
    {Pub, Priv, <<"ed448">>};
generate_raw_keypair(<<"ec">>, Opts) ->
    CurveBin = case ?H:is_nullish(Opts) of
        true -> <<"prime256v1">>;
        false -> ?H:to_bin(?H:get(Opts, <<"namedCurve">>, <<"prime256v1">>))
    end,
    CurveAtom = parse_curve(CurveBin),
    Priv = public_key:generate_key({namedCurve, CurveAtom}),
    Pub = {{'ECPoint', element(5, Priv)}, element(4, Priv)},
    {Pub, Priv, <<"ec">>};
generate_raw_keypair(Other, _Opts) ->
    ?H:throw_error(<<"TypeError">>, <<"Unsupported key type: ", Other/binary>>).

parse_curve(Bin) ->
    case string:lowercase(Bin) of
        <<"p-256">> -> secp256r1;
        <<"prime256v1">> -> secp256r1;
        <<"secp256r1">> -> secp256r1;
        <<"p-384">> -> secp384r1;
        <<"secp384r1">> -> secp384r1;
        <<"p-521">> -> secp521r1;
        <<"secp521r1">> -> secp521r1;
        <<"secp256k1">> -> secp256k1;
        <<"ed25519">> -> ed25519;
        <<"ed448">> -> ed448;
        Other ->
            try binary_to_existing_atom(Other, utf8)
            catch _:_ -> ?H:throw_error(<<"Error">>, <<"Unsupported namedCurve: ", Bin/binary>>)
            end
    end.

make_key_object(KeyType, AsymType, RawTerm) ->
    Obj = ?H:new_obj([
        {<<"type">>, KeyType},
        {<<"asymmetricKeyType">>, AsymType}
    ]),
    ?H:obj_state_put(crypto_key, Obj, {KeyType, AsymType, RawTerm}),
    ?H:set(Obj, <<"export">>, ?H:fn(fun(_Self, EArgs) ->
        Opts = ?H:arg(EArgs, 0),
        case KeyType of
            <<"secret">> ->
                ?H:from_bytes(RawTerm);
            _ ->
                export_key_term(KeyType, AsymType, RawTerm, Opts)
        end
    end, <<"export">>, 1)),
    Obj.

export_key_term(KeyType, AsymType, RawTerm, Opts) ->
    Format = case ?H:is_nullish(Opts) of
        true -> <<"pem">>;
        false -> string:lowercase(?H:to_bin(?H:get(Opts, <<"format">>, <<"pem">>)))
    end,
    DefaultType = case KeyType of
        <<"public">> -> <<"spki">>;
        <<"private">> -> <<"pkcs8">>
    end,
    EncType = case ?H:is_nullish(Opts) of
        true -> DefaultType;
        false -> string:lowercase(?H:to_bin(?H:get(Opts, <<"type">>, DefaultType)))
    end,
    Asn1Type = asn1_entry_type(KeyType, AsymType, EncType),
    PemEntry = public_key:pem_entry_encode(Asn1Type, RawTerm),
    case Format of
        <<"der">> ->
            {_TypeTag, DerBin, _CipherInfo} = PemEntry,
            ?H:from_bytes(DerBin);
        _ ->
            public_key:pem_encode([PemEntry])
    end.

asn1_entry_type(<<"public">>, <<"rsa">>, <<"pkcs1">>) -> 'RSAPublicKey';
asn1_entry_type(<<"public">>, _, _) -> 'SubjectPublicKeyInfo';
asn1_entry_type(<<"private">>, <<"rsa">>, <<"pkcs1">>) -> 'RSAPrivateKey';
asn1_entry_type(<<"private">>, <<"ec">>, <<"sec1">>) -> 'ECPrivateKey';
asn1_entry_type(<<"private">>, _, _) -> 'PrivateKeyInfo'.

create_public_key(_This, Args) ->
    KeyVal = ?H:arg(Args, 0),
    RawTerm = decode_key_input(KeyVal, public),
    AsymType = infer_asym_type(RawTerm),
    make_key_object(<<"public">>, AsymType, RawTerm).

create_private_key(_This, Args) ->
    KeyVal = ?H:arg(Args, 0),
    RawTerm = decode_key_input(KeyVal, private),
    AsymType = infer_asym_type(RawTerm),
    make_key_object(<<"private">>, AsymType, RawTerm).

create_secret_key(_This, Args) ->
    KeyVal = ?H:arg(Args, 0),
    Enc = ?H:arg(Args, 1),
    Bin = case ?H:is_nullish(Enc) of
        true -> ?H:to_bytes(KeyVal);
        false -> data_to_bytes(KeyVal, Enc)
    end,
    make_key_object(<<"secret">>, undefined, Bin).

infer_asym_type({'RSAPublicKey', _, _}) -> <<"rsa">>;
infer_asym_type(T) when is_tuple(T), element(1, T) =:= 'RSAPrivateKey' -> <<"rsa">>;
infer_asym_type({{'ECPoint', _}, {namedCurve, {1, 3, 101, 112}}}) -> <<"ed25519">>;
infer_asym_type({{'ECPoint', _}, {namedCurve, {1, 3, 101, 113}}}) -> <<"ed448">>;
infer_asym_type({{'ECPoint', _}, _}) -> <<"ec">>;
infer_asym_type(T) when is_tuple(T), element(1, T) =:= 'ECPrivateKey' ->
    case element(4, T) of
        {namedCurve, {1, 3, 101, 112}} -> <<"ed25519">>;
        {namedCurve, {1, 3, 101, 113}} -> <<"ed448">>;
        _ -> <<"ec">>
    end;
infer_asym_type(_) -> <<"unknown">>.

decode_key_input(KeyVal, Role) ->
    case ?H:obj_state_get(crypto_key, KeyVal) of
        {_, _, RawTerm} ->
            maybe_extract_pub(RawTerm, Role);
        undefined ->
            case KeyVal of
                {ts_obj, _} ->
                    case ?H:is_buffer(KeyVal) of
                        true -> decode_pem_or_der(?H:to_bytes(KeyVal), Role);
                        false ->
                            Inner = ?H:get(KeyVal, <<"key">>),
                            decode_key_input(Inner, Role)
                    end;
                _ ->
                    decode_pem_or_der(?H:to_bytes(KeyVal), Role)
            end
    end.

decode_pem_or_der(Bin, Role) when is_binary(Bin) ->
    case public_key:pem_decode(Bin) of
        [Entry | _] ->
            Term = public_key:pem_entry_decode(Entry),
            maybe_extract_pub(Term, Role);
        [] ->
            ?H:throw_error(<<"Error">>, <<"Unable to decode PEM key">>)
    end.

maybe_extract_pub(T, public) when is_tuple(T), element(1, T) =:= 'RSAPrivateKey' ->
    {'RSAPublicKey', element(3, T), element(4, T)};
maybe_extract_pub(T, public) when is_tuple(T), element(1, T) =:= 'ECPrivateKey' ->
    {{'ECPoint', element(5, T)}, element(4, T)};
maybe_extract_pub(T, _Role) ->
    T.

crypto_sign(_This, Args) ->
    AlgVal = ?H:arg(Args, 0),
    Data = ?H:to_bytes(?H:arg(Args, 1)),
    KeyVal = ?H:arg(Args, 2),
    KeyTerm = decode_key_input(KeyVal, private),
    DigestAtom = case ?H:is_nullish(AlgVal) of
        true -> none;
        false -> parse_sign_digest(AlgVal)
    end,
    SigBin = try
        public_key:sign(Data, DigestAtom, KeyTerm)
    catch
        error:Reason ->
            ?H:throw_error(<<"Error">>, iolist_to_binary(io_lib:format("Sign failed: ~p", [Reason])))
    end,
    ?H:from_bytes(SigBin).

crypto_verify(_This, Args) ->
    AlgVal = ?H:arg(Args, 0),
    Data = ?H:to_bytes(?H:arg(Args, 1)),
    KeyVal = ?H:arg(Args, 2),
    SigBin = ?H:to_bytes(?H:arg(Args, 3)),
    KeyTerm = decode_key_input(KeyVal, public),
    DigestAtom = case ?H:is_nullish(AlgVal) of
        true -> none;
        false -> parse_sign_digest(AlgVal)
    end,
    try
        public_key:verify(Data, DigestAtom, SigBin, KeyTerm)
    catch
        _:_ -> false
    end.

create_sign(_This, Args) ->
    AlgVal = ?H:arg(Args, 0),
    Ref = ?H:state_new(#{alg => AlgVal, chunks => []}),
    Obj = ?H:new_obj([]),
    ?H:set(Obj, <<"update">>, ?H:fn(fun(Self, UArgs) ->
        Data = data_to_bytes(?H:arg(UArgs, 0), ?H:arg(UArgs, 1, <<"utf8">>)),
        St = ?H:state_get(Ref),
        ?H:state_put(Ref, St#{chunks => [Data | maps:get(chunks, St)]}),
        Self
    end, <<"update">>, 2)),
    ?H:set(Obj, <<"sign">>, ?H:fn(fun(_Self, SArgs) ->
        KeyVal = ?H:arg(SArgs, 0),
        OutEnc = ?H:arg(SArgs, 1),
        St = ?H:state_get(Ref),
        AllData = iolist_to_binary(lists:reverse(maps:get(chunks, St))),
        SigBuf = crypto_sign(undefined, [maps:get(alg, St), ?H:from_bytes(AllData), KeyVal]),
        case ?H:is_nullish(OutEnc) of
            true -> SigBuf;
            false -> format_output(?H:to_bytes(SigBuf), OutEnc)
        end
    end, <<"sign">>, 2)),
    Obj.

create_verify(_This, Args) ->
    AlgVal = ?H:arg(Args, 0),
    Ref = ?H:state_new(#{alg => AlgVal, chunks => []}),
    Obj = ?H:new_obj([]),
    ?H:set(Obj, <<"update">>, ?H:fn(fun(Self, UArgs) ->
        Data = data_to_bytes(?H:arg(UArgs, 0), ?H:arg(UArgs, 1, <<"utf8">>)),
        St = ?H:state_get(Ref),
        ?H:state_put(Ref, St#{chunks => [Data | maps:get(chunks, St)]}),
        Self
    end, <<"update">>, 2)),
    ?H:set(Obj, <<"verify">>, ?H:fn(fun(_Self, VArgs) ->
        KeyVal = ?H:arg(VArgs, 0),
        SigVal = ?H:arg(VArgs, 1),
        SigEnc = ?H:arg(VArgs, 2),
        SigBin = case ?H:is_nullish(SigEnc) of
            true -> ?H:to_bytes(SigVal);
            false -> data_to_bytes(SigVal, SigEnc)
        end,
        St = ?H:state_get(Ref),
        AllData = iolist_to_binary(lists:reverse(maps:get(chunks, St))),
        crypto_verify(undefined, [maps:get(alg, St), ?H:from_bytes(AllData), KeyVal, ?H:from_bytes(SigBin)])
    end, <<"verify">>, 3)),
    Obj.

parse_sign_digest(AlgVal) ->
    Lower = string:lowercase(?H:to_bin(AlgVal)),
    case Lower of
        <<"rsa-sha256">> -> sha256;
        <<"rsa-sha512">> -> sha512;
        <<"rsa-sha384">> -> sha384;
        <<"rsa-sha1">> -> sha;
        <<"rsa-md5">> -> md5;
        <<"ecdsa-with-sha256">> -> sha256;
        <<"ecdsa-with-sha384">> -> sha384;
        <<"ecdsa-with-sha512">> -> sha512;
        <<"none">> -> none;
        _ -> parse_hash_alg(Lower)
    end.

%%====================================================================
%% Timing-Safe Equal, Introspection & Constants
%%====================================================================

timing_safe_equal(_This, Args) ->
    A = ?H:to_bytes(?H:arg(Args, 0)),
    B = ?H:to_bytes(?H:arg(Args, 1)),
    if
        byte_size(A) =/= byte_size(B) ->
            ?H:throw_range_error(<<"Input buffers must have the same byte length">>);
        true ->
            crypto:hash_equals(A, B)
    end.

get_hashes(_This, _Args) ->
    ?H:list_to_arr([
        <<"sha256">>, <<"sha512">>, <<"sha384">>, <<"sha224">>, <<"sha1">>,
        <<"md5">>, <<"sha3-256">>, <<"sha3-512">>, <<"sha3-384">>, <<"sha3-224">>,
        <<"blake2b512">>, <<"blake2s256">>, <<"ripemd160">>,
        <<"sha512-256">>, <<"sha512-224">>
    ]).

get_ciphers(_This, _Args) ->
    ?H:list_to_arr([
        <<"aes-128-cbc">>, <<"aes-192-cbc">>, <<"aes-256-cbc">>,
        <<"aes-128-ctr">>, <<"aes-192-ctr">>, <<"aes-256-ctr">>,
        <<"aes-128-gcm">>, <<"aes-192-gcm">>, <<"aes-256-gcm">>,
        <<"aes-128-ccm">>, <<"aes-192-ccm">>, <<"aes-256-ccm">>,
        <<"aes-128-ecb">>, <<"aes-192-ecb">>, <<"aes-256-ecb">>,
        <<"aes-128-ofb">>, <<"aes-192-ofb">>, <<"aes-256-ofb">>,
        <<"aes-128-cfb">>, <<"aes-192-cfb">>, <<"aes-256-cfb">>,
        <<"chacha20-poly1305">>, <<"chacha20">>
    ]).

crypto_constants() ->
    ?H:new_obj([
        {<<"RSA_PKCS1_PADDING">>, 1},
        {<<"RSA_NO_PADDING">>, 3},
        {<<"RSA_PKCS1_OAEP_PADDING">>, 4},
        {<<"RSA_PKCS1_PSS_PADDING">>, 6},
        {<<"RSA_PSS_SALTLEN_DIGEST">>, -1},
        {<<"RSA_PSS_SALTLEN_MAX_SIGN">>, -2},
        {<<"RSA_PSS_SALTLEN_AUTO">>, -2},
        {<<"POINT_CONVERSION_COMPRESSED">>, 2},
        {<<"POINT_CONVERSION_UNCOMPRESSED">>, 4},
        {<<"POINT_CONVERSION_HYBRID">>, 6},
        {<<"TLS1_VERSION">>, 769},
        {<<"TLS1_1_VERSION">>, 770},
        {<<"TLS1_2_VERSION">>, 771},
        {<<"TLS1_3_VERSION">>, 772}
    ]).

%%====================================================================
%% WebCrypto Subtle API
%%====================================================================

subtle_digest(_This, Args) ->
    AlgArg = ?H:arg(Args, 0),
    DataArg = ?H:arg(Args, 1),
    try
        AlgName = case is_binary(AlgArg) of
            true -> AlgArg;
            false -> ?H:to_bin(?H:get(AlgArg, <<"name">>))
        end,
        AlgAtom = parse_hash_alg(AlgName),
        Bin = ?H:to_bytes(DataArg),
        DigestBin = crypto:hash(AlgAtom, Bin),
        ?H:resolved_promise(binary_to_array_buffer(DigestBin))
    catch
        throw:{ts_throw, E} -> ?H:rejected_promise(E);
        _:R -> ?H:rejected_promise(?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

subtle_alg_name(Alg) when is_binary(Alg) ->
    string:uppercase(Alg);
subtle_alg_name(Alg) ->
    string:uppercase(?H:to_bin(?H:get(Alg, <<"name">>, <<>>))).

make_crypto_key(TypeBin, Extractable, AlgObj, Usages, InternalMap) ->
    KeyObj = ?H:new_obj([
        {<<"type">>, TypeBin},
        {<<"extractable">>, Extractable},
        {<<"algorithm">>, AlgObj},
        {<<"usages">>, Usages}
    ]),
    ?H:obj_state_put(subtle_key, KeyObj, InternalMap),
    KeyObj.

subtle_b64url_encode(Bin) ->
    B64 = base64:encode(Bin),
    B1 = binary:replace(B64, <<"+">>, <<"-">>, [global]),
    B2 = binary:replace(B1, <<"/">>, <<"_">>, [global]),
    binary:replace(B2, <<"=">>, <<>>, [global]).

subtle_b64url_decode(Str) ->
    B1 = binary:replace(?H:to_bin(Str), <<"-">>, <<"+">>, [global]),
    B2 = binary:replace(B1, <<"_">>, <<"/">>, [global]),
    Pad = case byte_size(B2) rem 4 of
        0 -> <<>>;
        2 -> <<"==">>;
        3 -> <<"=">>;
        _ -> <<>>
    end,
    base64:decode(<<B2/binary, Pad/binary>>).

subtle_int_to_b64url(Int) when is_integer(Int), Int >= 0 ->
    Bin = binary:encode_unsigned(Int, big),
    subtle_b64url_encode(Bin).

subtle_b64url_to_int(Str) ->
    binary:decode_unsigned(subtle_b64url_decode(Str), big).

subtle_pad_bin(Bin, Len) when byte_size(Bin) =:= Len -> Bin;
subtle_pad_bin(Bin, Len) when byte_size(Bin) < Len ->
    PadBits = (Len - byte_size(Bin)) * 8,
    <<0:PadBits, Bin/binary>>;
subtle_pad_bin(Bin, Len) ->
    binary:part(Bin, byte_size(Bin) - Len, Len).

subtle_ec_curve(<<"P-256">>) -> {secp256r1, 32, <<"P-256">>};
subtle_ec_curve(<<"p-256">>) -> {secp256r1, 32, <<"P-256">>};
subtle_ec_curve(<<"P-384">>) -> {secp384r1, 48, <<"P-384">>};
subtle_ec_curve(<<"p-384">>) -> {secp384r1, 48, <<"P-384">>};
subtle_ec_curve(<<"P-521">>) -> {secp521r1, 66, <<"P-521">>};
subtle_ec_curve(<<"p-521">>) -> {secp521r1, 66, <<"P-521">>};
subtle_ec_curve(Other) -> ?H:throw_error(<<"NotSupportedError">>, <<"Unsupported EC curve: ", Other/binary>>).

subtle_aes_gcm_cipher(16) -> aes_128_gcm;
subtle_aes_gcm_cipher(24) -> aes_192_gcm;
subtle_aes_gcm_cipher(32) -> aes_256_gcm;
subtle_aes_gcm_cipher(_) -> ?H:throw_error(<<"OperationError">>, <<"Invalid AES-GCM key length">>).

subtle_aes_cbc_cipher(16) -> aes_128_cbc;
subtle_aes_cbc_cipher(24) -> aes_192_cbc;
subtle_aes_cbc_cipher(32) -> aes_256_cbc;
subtle_aes_cbc_cipher(_) -> ?H:throw_error(<<"OperationError">>, <<"Invalid AES-CBC key length">>).

subtle_hash_size(sha) -> 20;
subtle_hash_size(sha256) -> 32;
subtle_hash_size(sha384) -> 48;
subtle_hash_size(sha512) -> 64;
subtle_hash_size(_) -> 32.

subtle_hash_jwk_alg(<<"HMAC">>, sha256) -> <<"HS256">>;
subtle_hash_jwk_alg(<<"HMAC">>, sha384) -> <<"HS384">>;
subtle_hash_jwk_alg(<<"HMAC">>, sha512) -> <<"HS512">>;
subtle_hash_jwk_alg(<<"HMAC">>, sha) -> <<"HS1">>;
subtle_hash_jwk_alg(<<"RSASSA-PKCS1-V1_5">>, sha256) -> <<"RS256">>;
subtle_hash_jwk_alg(<<"RSASSA-PKCS1-V1_5">>, sha384) -> <<"RS384">>;
subtle_hash_jwk_alg(<<"RSASSA-PKCS1-V1_5">>, sha512) -> <<"RS512">>;
subtle_hash_jwk_alg(<<"RSA-PSS">>, sha256) -> <<"PS256">>;
subtle_hash_jwk_alg(<<"RSA-PSS">>, sha384) -> <<"PS384">>;
subtle_hash_jwk_alg(<<"RSA-PSS">>, sha512) -> <<"PS512">>;
subtle_hash_jwk_alg(_, _) -> undefined.

%% Convert ASN.1 DER ECDSA signature to WebCrypto IEEE P1363 raw r||s
ecdsa_der_to_raw(DerSig, CoordLen) ->
    {'ECDSA-Sig-Value', R, S} = public_key:der_decode('ECDSA-Sig-Value', DerSig),
    RBin = subtle_pad_bin(binary:encode_unsigned(R, big), CoordLen),
    SBin = subtle_pad_bin(binary:encode_unsigned(S, big), CoordLen),
    <<RBin/binary, SBin/binary>>.

%% Convert WebCrypto IEEE P1363 raw r||s signature to ASN.1 DER
ecdsa_raw_to_der(RawSig, CoordLen) when byte_size(RawSig) =:= CoordLen * 2 ->
    <<RBin:CoordLen/binary, SBin:CoordLen/binary>> = RawSig,
    R = binary:decode_unsigned(RBin, big),
    S = binary:decode_unsigned(SBin, big),
    public_key:der_encode('ECDSA-Sig-Value', {'ECDSA-Sig-Value', R, S});
ecdsa_raw_to_der(Sig, _) ->
    Sig.

subtle_generate_key(_This, Args) ->
    Algorithm = ?H:arg(Args, 0),
    Extractable = ?H:to_bool(?H:arg(Args, 1, false)),
    Usages = ?H:arg(Args, 2),
    try
        AlgName = subtle_alg_name(Algorithm),
        Result = case AlgName of
            <<"HMAC">> ->
                HashAlg = extract_subtle_hash(Algorithm),
                LenBits = case ?H:is_nullish(?H:get(Algorithm, <<"length">>)) of
                    true -> subtle_hash_size(HashAlg) * 8;
                    false -> ?H:to_int(?H:get(Algorithm, <<"length">>), subtle_hash_size(HashAlg) * 8)
                end,
                KeyBin = crypto:strong_rand_bytes(max(1, LenBits div 8)),
                make_crypto_key(<<"secret">>, Extractable, Algorithm, Usages, #{
                    kind => hmac, raw => KeyBin, hash => HashAlg, alg => Algorithm
                });
            A when A =:= <<"AES-GCM">>; A =:= <<"AES-CBC">>; A =:= <<"AES-CTR">> ->
                LenBits = ?H:to_int(?H:get(Algorithm, <<"length">>), 256),
                KeyBin = crypto:strong_rand_bytes(LenBits div 8),
                Kind = case A of
                    <<"AES-GCM">> -> aes_gcm;
                    <<"AES-CBC">> -> aes_cbc;
                    _ -> aes_ctr
                end,
                make_crypto_key(<<"secret">>, Extractable, Algorithm, Usages, #{
                    kind => Kind, raw => KeyBin, alg => Algorithm
                });
            <<"ECDSA">> ->
                CurveName = ?H:to_bin(?H:get(Algorithm, <<"namedCurve">>, <<"P-256">>)),
                {ErlCurve, CoordLen, NormCurve} = subtle_ec_curve(CurveName),
                {PubBin, PrivBin} = crypto:generate_key(ecdh, ErlCurve),
                PubKey = make_crypto_key(<<"public">>, true, Algorithm, ?H:list_to_arr([<<"verify">>]), #{
                    kind => ecdsa_pub, pub => PubBin, curve => ErlCurve, curve_name => NormCurve, coord_len => CoordLen, alg => Algorithm
                }),
                PrivKey = make_crypto_key(<<"private">>, Extractable, Algorithm, ?H:list_to_arr([<<"sign">>]), #{
                    kind => ecdsa_priv, pub => PubBin, priv => PrivBin, curve => ErlCurve, curve_name => NormCurve, coord_len => CoordLen, alg => Algorithm
                }),
                ?H:new_obj([{<<"publicKey">>, PubKey}, {<<"privateKey">>, PrivKey}]);
            A when A =:= <<"RSASSA-PKCS1-V1_5">>; A =:= <<"RSA-PSS">> ->
                ModLen = ?H:to_int(?H:get(Algorithm, <<"modulusLength">>), 2048),
                Exp = case ?H:get(Algorithm, <<"publicExponent">>) of
                    undefined -> 65537;
                    ExpVal ->
                        ExpBytes = ?H:to_bytes(ExpVal),
                        case byte_size(ExpBytes) of
                            0 -> 65537;
                            _ -> binary:decode_unsigned(ExpBytes, big)
                        end
                end,
                HashAlg = extract_subtle_hash(Algorithm),
                RsaPriv = public_key:generate_key({rsa, ModLen, Exp}),
                N = element(3, RsaPriv),
                E = element(4, RsaPriv),
                RsaPub = {'RSAPublicKey', N, E},
                RsaMode = case A of <<"RSA-PSS">> -> rsa_pss; _ -> rsa_pkcs1 end,
                PubKey = make_crypto_key(<<"public">>, true, Algorithm, ?H:list_to_arr([<<"verify">>]), #{
                    kind => rsa_pub, rsa_mode => RsaMode, key => RsaPub, hash => HashAlg, alg => Algorithm
                }),
                PrivKey = make_crypto_key(<<"private">>, Extractable, Algorithm, ?H:list_to_arr([<<"sign">>]), #{
                    kind => rsa_priv, rsa_mode => RsaMode, key => RsaPriv, pub => RsaPub, hash => HashAlg, alg => Algorithm
                }),
                ?H:new_obj([{<<"publicKey">>, PubKey}, {<<"privateKey">>, PrivKey}]);
            <<"ED25519">> ->
                {PubBin, PrivBin} = crypto:generate_key(eddsa, ed25519),
                AlgObj = case is_binary(Algorithm) of true -> ?H:new_obj([{<<"name">>, <<"Ed25519">>}]); false -> Algorithm end,
                PubKey = make_crypto_key(<<"public">>, true, AlgObj, ?H:list_to_arr([<<"verify">>]), #{
                    kind => ed25519_pub, pub => PubBin, alg => AlgObj
                }),
                PrivKey = make_crypto_key(<<"private">>, Extractable, AlgObj, ?H:list_to_arr([<<"sign">>]), #{
                    kind => ed25519_priv, pub => PubBin, priv => PrivBin, alg => AlgObj
                }),
                ?H:new_obj([{<<"publicKey">>, PubKey}, {<<"privateKey">>, PrivKey}]);
            Other ->
                ?H:throw_error(<<"NotSupportedError">>, <<"generateKey unsupported algorithm: ", Other/binary>>)
        end,
        ?H:resolved_promise(Result)
    catch
        throw:{ts_throw, Err} -> ?H:rejected_promise(Err);
        _:R -> ?H:rejected_promise(?H:make_error(<<"OperationError">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

subtle_import_key(_This, Args) ->
    Format = string:lowercase(?H:to_bin(?H:arg(Args, 0))),
    KeyData = ?H:arg(Args, 1),
    Algorithm = ?H:arg(Args, 2),
    Extractable = ?H:to_bool(?H:arg(Args, 3, false)),
    Usages = ?H:arg(Args, 4),
    try
        AlgName = subtle_alg_name(Algorithm),
        AlgObj = case is_binary(Algorithm) of true -> ?H:new_obj([{<<"name">>, Algorithm}]); false -> Algorithm end,
        KeyObj = case {Format, AlgName} of
            {<<"raw">>, <<"HMAC">>} ->
                HashAlg = extract_subtle_hash(Algorithm),
                make_crypto_key(<<"secret">>, Extractable, AlgObj, Usages, #{
                    kind => hmac, raw => ?H:to_bytes(KeyData), hash => HashAlg, alg => AlgObj
                });
            {<<"jwk">>, <<"HMAC">>} ->
                HashAlg = extract_subtle_hash(Algorithm),
                KeyBin = subtle_b64url_decode(?H:get(KeyData, <<"k">>)),
                make_crypto_key(<<"secret">>, Extractable, AlgObj, Usages, #{
                    kind => hmac, raw => KeyBin, hash => HashAlg, alg => AlgObj
                });
            {<<"raw">>, A} when A =:= <<"AES-GCM">>; A =:= <<"AES-CBC">>; A =:= <<"AES-CTR">> ->
                Kind = case A of <<"AES-GCM">> -> aes_gcm; <<"AES-CBC">> -> aes_cbc; _ -> aes_ctr end,
                make_crypto_key(<<"secret">>, Extractable, AlgObj, Usages, #{
                    kind => Kind, raw => ?H:to_bytes(KeyData), alg => AlgObj
                });
            {<<"jwk">>, A} when A =:= <<"AES-GCM">>; A =:= <<"AES-CBC">>; A =:= <<"AES-CTR">> ->
                Kind = case A of <<"AES-GCM">> -> aes_gcm; <<"AES-CBC">> -> aes_cbc; _ -> aes_ctr end,
                KeyBin = subtle_b64url_decode(?H:get(KeyData, <<"k">>)),
                make_crypto_key(<<"secret">>, Extractable, AlgObj, Usages, #{
                    kind => Kind, raw => KeyBin, alg => AlgObj
                });
            {<<"raw">>, <<"PBKDF2">>} ->
                make_crypto_key(<<"secret">>, false, AlgObj, Usages, #{
                    kind => pbkdf2, raw => ?H:to_bytes(KeyData), alg => AlgObj
                });
            {<<"raw">>, <<"HKDF">>} ->
                make_crypto_key(<<"secret">>, false, AlgObj, Usages, #{
                    kind => hkdf, raw => ?H:to_bytes(KeyData), alg => AlgObj
                });
            {<<"jwk">>, <<"ECDSA">>} ->
                CurveName = case ?H:get(KeyData, <<"crv">>) of
                    undefined -> ?H:to_bin(?H:get(AlgObj, <<"namedCurve">>, <<"P-256">>));
                    C -> ?H:to_bin(C)
                end,
                {ErlCurve, CoordLen, NormCurve} = subtle_ec_curve(CurveName),
                XBin = subtle_pad_bin(subtle_b64url_decode(?H:get(KeyData, <<"x">>)), CoordLen),
                YBin = subtle_pad_bin(subtle_b64url_decode(?H:get(KeyData, <<"y">>)), CoordLen),
                PubBin = <<4, XBin/binary, YBin/binary>>,
                case ?H:get(KeyData, <<"d">>) of
                    undefined ->
                        make_crypto_key(<<"public">>, Extractable, AlgObj, Usages, #{
                            kind => ecdsa_pub, pub => PubBin, curve => ErlCurve, curve_name => NormCurve, coord_len => CoordLen, alg => AlgObj
                        });
                    DVal ->
                        DBin = subtle_pad_bin(subtle_b64url_decode(DVal), CoordLen),
                        make_crypto_key(<<"private">>, Extractable, AlgObj, Usages, #{
                            kind => ecdsa_priv, pub => PubBin, priv => DBin, curve => ErlCurve, curve_name => NormCurve, coord_len => CoordLen, alg => AlgObj
                        })
                end;
            {<<"jwk">>, A} when A =:= <<"RSASSA-PKCS1-V1_5">>; A =:= <<"RSA-PSS">> ->
                HashAlg = extract_subtle_hash(Algorithm),
                RsaMode = case A of <<"RSA-PSS">> -> rsa_pss; _ -> rsa_pkcs1 end,
                N = subtle_b64url_to_int(?H:get(KeyData, <<"n">>)),
                E = subtle_b64url_to_int(?H:get(KeyData, <<"e">>)),
                RsaPub = {'RSAPublicKey', N, E},
                case ?H:get(KeyData, <<"d">>) of
                    undefined ->
                        make_crypto_key(<<"public">>, Extractable, AlgObj, Usages, #{
                            kind => rsa_pub, rsa_mode => RsaMode, key => RsaPub, hash => HashAlg, alg => AlgObj
                        });
                    DVal ->
                        D = subtle_b64url_to_int(DVal),
                        P = subtle_b64url_to_int(?H:get(KeyData, <<"p">>)),
                        Q = subtle_b64url_to_int(?H:get(KeyData, <<"q">>)),
                        DP = subtle_b64url_to_int(?H:get(KeyData, <<"dp">>)),
                        DQ = subtle_b64url_to_int(?H:get(KeyData, <<"dq">>)),
                        QI = subtle_b64url_to_int(?H:get(KeyData, <<"qi">>)),
                        RsaPriv = {'RSAPrivateKey', 'two-prime', N, E, D, P, Q, DP, DQ, QI, asn1_NOVALUE},
                        make_crypto_key(<<"private">>, Extractable, AlgObj, Usages, #{
                            kind => rsa_priv, rsa_mode => RsaMode, key => RsaPriv, pub => RsaPub, hash => HashAlg, alg => AlgObj
                        })
                end;
            {<<"raw">>, <<"ED25519">>} ->
                make_crypto_key(<<"public">>, Extractable, AlgObj, Usages, #{
                    kind => ed25519_pub, pub => ?H:to_bytes(KeyData), alg => AlgObj
                });
            {<<"jwk">>, <<"ED25519">>} ->
                PubBin = subtle_b64url_decode(?H:get(KeyData, <<"x">>)),
                case ?H:get(KeyData, <<"d">>) of
                    undefined ->
                        make_crypto_key(<<"public">>, Extractable, AlgObj, Usages, #{
                            kind => ed25519_pub, pub => PubBin, alg => AlgObj
                        });
                    DVal ->
                        PrivBin = subtle_b64url_decode(DVal),
                        make_crypto_key(<<"private">>, Extractable, AlgObj, Usages, #{
                            kind => ed25519_priv, pub => PubBin, priv => PrivBin, alg => AlgObj
                        })
                end;
            {<<"spki">>, A} when A =:= <<"RSASSA-PKCS1-V1_5">>; A =:= <<"RSA-PSS">> ->
                DerBin = ?H:to_bytes(KeyData),
                {'SubjectPublicKeyInfo', _, PubBitStr} = public_key:der_decode('SubjectPublicKeyInfo', DerBin),
                RsaPub = public_key:der_decode('RSAPublicKey', PubBitStr),
                HashAlg = extract_subtle_hash(Algorithm),
                RsaMode = case A of <<"RSA-PSS">> -> rsa_pss; _ -> rsa_pkcs1 end,
                make_crypto_key(<<"public">>, Extractable, AlgObj, Usages, #{
                    kind => rsa_pub, rsa_mode => RsaMode, key => RsaPub, hash => HashAlg, alg => AlgObj
                });
            {<<"pkcs8">>, A} when A =:= <<"RSASSA-PKCS1-V1_5">>; A =:= <<"RSA-PSS">> ->
                DerBin = ?H:to_bytes(KeyData),
                PrivInfo = public_key:der_decode('PrivateKeyInfo', DerBin),
                RsaPriv = public_key:der_decode('RSAPrivateKey', element(4, PrivInfo)),
                RsaPub = {'RSAPublicKey', element(3, RsaPriv), element(4, RsaPriv)},
                HashAlg = extract_subtle_hash(Algorithm),
                RsaMode = case A of <<"RSA-PSS">> -> rsa_pss; _ -> rsa_pkcs1 end,
                make_crypto_key(<<"private">>, Extractable, AlgObj, Usages, #{
                    kind => rsa_priv, rsa_mode => RsaMode, key => RsaPriv, pub => RsaPub, hash => HashAlg, alg => AlgObj
                });
            _ ->
                %% Fallback raw HMAC/secret import
                make_crypto_key(<<"secret">>, Extractable, AlgObj, Usages, #{
                    kind => hmac, raw => ?H:to_bytes(KeyData), hash => extract_subtle_hash(Algorithm), alg => AlgObj
                })
        end,
        ?H:resolved_promise(KeyObj)
    catch
        throw:{ts_throw, Err} -> ?H:rejected_promise(Err);
        _:R -> ?H:rejected_promise(?H:make_error(<<"DataError">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

subtle_export_key(_This, Args) ->
    Format = string:lowercase(?H:to_bin(?H:arg(Args, 0))),
    KeyObj = ?H:arg(Args, 1),
    try
        St = ?H:obj_state_get(subtle_key, KeyObj),
        Out = case {Format, maps:get(kind, St, hmac)} of
            {<<"raw">>, K} when K =:= hmac; K =:= aes_gcm; K =:= aes_cbc; K =:= aes_ctr ->
                binary_to_array_buffer(maps:get(raw, St));
            {<<"raw">>, ed25519_pub} ->
                binary_to_array_buffer(maps:get(pub, St));
            {<<"raw">>, ecdsa_pub} ->
                binary_to_array_buffer(maps:get(pub, St));
            {<<"jwk">>, hmac} ->
                Raw = maps:get(raw, St),
                Hash = maps:get(hash, St, sha256),
                Base = [{<<"kty">>, <<"oct">>}, {<<"k">>, subtle_b64url_encode(Raw)}, {<<"ext">>, true}],
                Pairs = case subtle_hash_jwk_alg(<<"HMAC">>, Hash) of
                    undefined -> Base;
                    JAlg -> [{<<"alg">>, JAlg} | Base]
                end,
                ?H:new_obj(Pairs);
            {<<"jwk">>, K} when K =:= aes_gcm; K =:= aes_cbc; K =:= aes_ctr ->
                Raw = maps:get(raw, St),
                ?H:new_obj([{<<"kty">>, <<"oct">>}, {<<"k">>, subtle_b64url_encode(Raw)}, {<<"ext">>, true}]);
            {<<"jwk">>, ecdsa_pub} ->
                CoordLen = maps:get(coord_len, St),
                <<4, X:CoordLen/binary, Y:CoordLen/binary>> = maps:get(pub, St),
                ?H:new_obj([
                    {<<"kty">>, <<"EC">>},
                    {<<"crv">>, maps:get(curve_name, St)},
                    {<<"x">>, subtle_b64url_encode(X)},
                    {<<"y">>, subtle_b64url_encode(Y)},
                    {<<"ext">>, true}
                ]);
            {<<"jwk">>, ecdsa_priv} ->
                CoordLen = maps:get(coord_len, St),
                <<4, X:CoordLen/binary, Y:CoordLen/binary>> = maps:get(pub, St),
                D = maps:get(priv, St),
                ?H:new_obj([
                    {<<"kty">>, <<"EC">>},
                    {<<"crv">>, maps:get(curve_name, St)},
                    {<<"x">>, subtle_b64url_encode(X)},
                    {<<"y">>, subtle_b64url_encode(Y)},
                    {<<"d">>, subtle_b64url_encode(D)},
                    {<<"ext">>, true}
                ]);
            {<<"jwk">>, rsa_pub} ->
                {'RSAPublicKey', N, E} = maps:get(key, St),
                ?H:new_obj([
                    {<<"kty">>, <<"RSA">>},
                    {<<"n">>, subtle_int_to_b64url(N)},
                    {<<"e">>, subtle_int_to_b64url(E)},
                    {<<"ext">>, true}
                ]);
            {<<"jwk">>, rsa_priv} ->
                RsaPriv = maps:get(key, St),
                ?H:new_obj([
                    {<<"kty">>, <<"RSA">>},
                    {<<"n">>, subtle_int_to_b64url(element(3, RsaPriv))},
                    {<<"e">>, subtle_int_to_b64url(element(4, RsaPriv))},
                    {<<"d">>, subtle_int_to_b64url(element(5, RsaPriv))},
                    {<<"p">>, subtle_int_to_b64url(element(6, RsaPriv))},
                    {<<"q">>, subtle_int_to_b64url(element(7, RsaPriv))},
                    {<<"dp">>, subtle_int_to_b64url(element(8, RsaPriv))},
                    {<<"dq">>, subtle_int_to_b64url(element(9, RsaPriv))},
                    {<<"qi">>, subtle_int_to_b64url(element(10, RsaPriv))},
                    {<<"ext">>, true}
                ]);
            {<<"jwk">>, ed25519_pub} ->
                ?H:new_obj([
                    {<<"kty">>, <<"OKP">>},
                    {<<"crv">>, <<"Ed25519">>},
                    {<<"x">>, subtle_b64url_encode(maps:get(pub, St))},
                    {<<"ext">>, true}
                ]);
            {<<"jwk">>, ed25519_priv} ->
                ?H:new_obj([
                    {<<"kty">>, <<"OKP">>},
                    {<<"crv">>, <<"Ed25519">>},
                    {<<"x">>, subtle_b64url_encode(maps:get(pub, St))},
                    {<<"d">>, subtle_b64url_encode(maps:get(priv, St))},
                    {<<"ext">>, true}
                ]);
            _ ->
                ?H:throw_error(<<"NotSupportedError">>, <<"exportKey unsupported format: ", Format/binary>>)
        end,
        ?H:resolved_promise(Out)
    catch
        throw:{ts_throw, Err} -> ?H:rejected_promise(Err);
        _:R -> ?H:rejected_promise(?H:make_error(<<"OperationError">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

subtle_sign(_This, Args) ->
    AlgArg = ?H:arg(Args, 0),
    KeyObj = ?H:arg(Args, 1),
    Data = ?H:to_bytes(?H:arg(Args, 2)),
    try
        St = ?H:obj_state_get(subtle_key, KeyObj),
        Sig = case maps:get(kind, St, hmac) of
            hmac ->
                HashAlg = maps:get(hash, St, extract_subtle_hash(maps:get(alg, St))),
                crypto:mac(hmac, HashAlg, maps:get(raw, St), Data);
            ecdsa_priv ->
                HashAlg = extract_subtle_hash(AlgArg),
                DerSig = crypto:sign(ecdsa, HashAlg, Data, [maps:get(priv, St), maps:get(curve, St)]),
                ecdsa_der_to_raw(DerSig, maps:get(coord_len, St));
            rsa_priv ->
                HashAlg = maps:get(hash, St, sha256),
                RsaPriv = maps:get(key, St),
                case maps:get(rsa_mode, St, rsa_pkcs1) of
                    rsa_pss ->
                        SaltLen = case is_binary(AlgArg) of
                            true -> subtle_hash_size(HashAlg);
                            false -> ?H:to_int(?H:get(AlgArg, <<"saltLength">>), subtle_hash_size(HashAlg))
                        end,
                        public_key:sign(Data, HashAlg, RsaPriv, [
                            {rsa_padding, rsa_pkcs1_pss_padding},
                            {rsa_pss_saltlen, SaltLen},
                            {rsa_mgf1_md, HashAlg}
                        ]);
                    rsa_pkcs1 ->
                        public_key:sign(Data, HashAlg, RsaPriv)
                end;
            ed25519_priv ->
                crypto:sign(eddsa, none, Data, [maps:get(priv, St), ed25519]);
            _ ->
                ?H:throw_error(<<"InvalidAccessError">>, <<"Key does not support sign">>)
        end,
        ?H:resolved_promise(binary_to_array_buffer(Sig))
    catch
        throw:{ts_throw, E} -> ?H:rejected_promise(E);
        _:R -> ?H:rejected_promise(?H:make_error(<<"OperationError">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

subtle_verify(_This, Args) ->
    AlgArg = ?H:arg(Args, 0),
    KeyObj = ?H:arg(Args, 1),
    Sig = ?H:to_bytes(?H:arg(Args, 2)),
    Data = ?H:to_bytes(?H:arg(Args, 3)),
    try
        St = ?H:obj_state_get(subtle_key, KeyObj),
        Ok = case maps:get(kind, St, hmac) of
            hmac ->
                HashAlg = maps:get(hash, St, extract_subtle_hash(maps:get(alg, St))),
                Expected = crypto:mac(hmac, HashAlg, maps:get(raw, St), Data),
                byte_size(Sig) =:= byte_size(Expected) andalso crypto:hash_equals(Sig, Expected);
            ecdsa_pub ->
                HashAlg = extract_subtle_hash(AlgArg),
                DerSig = ecdsa_raw_to_der(Sig, maps:get(coord_len, St)),
                crypto:verify(ecdsa, HashAlg, Data, DerSig, [maps:get(pub, St), maps:get(curve, St)]);
            rsa_pub ->
                HashAlg = maps:get(hash, St, sha256),
                RsaPub = maps:get(key, St),
                case maps:get(rsa_mode, St, rsa_pkcs1) of
                    rsa_pss ->
                        SaltLen = case is_binary(AlgArg) of
                            true -> subtle_hash_size(HashAlg);
                            false -> ?H:to_int(?H:get(AlgArg, <<"saltLength">>), subtle_hash_size(HashAlg))
                        end,
                        public_key:verify(Data, HashAlg, Sig, RsaPub, [
                            {rsa_padding, rsa_pkcs1_pss_padding},
                            {rsa_pss_saltlen, SaltLen},
                            {rsa_mgf1_md, HashAlg}
                        ]);
                    rsa_pkcs1 ->
                        public_key:verify(Data, HashAlg, Sig, RsaPub)
                end;
            ed25519_pub ->
                crypto:verify(eddsa, none, Data, Sig, [maps:get(pub, St), ed25519]);
            _ ->
                ?H:throw_error(<<"InvalidAccessError">>, <<"Key does not support verify">>)
        end,
        ?H:resolved_promise(Ok)
    catch
        throw:{ts_throw, E} -> ?H:rejected_promise(E);
        _:R -> ?H:rejected_promise(?H:make_error(<<"OperationError">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

subtle_encrypt(_This, Args) ->
    AlgArg = ?H:arg(Args, 0),
    KeyObj = ?H:arg(Args, 1),
    Plain = ?H:to_bytes(?H:arg(Args, 2)),
    try
        St = ?H:obj_state_get(subtle_key, KeyObj),
        KeyBin = maps:get(raw, St),
        AlgName = subtle_alg_name(AlgArg),
        Out = case AlgName of
            <<"AES-GCM">> ->
                IV = ?H:to_bytes(?H:get(AlgArg, <<"iv">>)),
                AAD = case ?H:is_nullish(?H:get(AlgArg, <<"additionalData">>)) of
                    true -> <<>>;
                    false -> ?H:to_bytes(?H:get(AlgArg, <<"additionalData">>))
                end,
                TagBits = case ?H:is_nullish(?H:get(AlgArg, <<"tagLength">>)) of
                    true -> 128;
                    false -> ?H:to_int(?H:get(AlgArg, <<"tagLength">>), 128)
                end,
                TagLen = TagBits div 8,
                Cipher = subtle_aes_gcm_cipher(byte_size(KeyBin)),
                {CipherText, Tag} = crypto:crypto_one_time_aead(Cipher, KeyBin, IV, Plain, AAD, TagLen, true),
                <<CipherText/binary, Tag/binary>>;
            <<"AES-CBC">> ->
                IV = ?H:to_bytes(?H:get(AlgArg, <<"iv">>)),
                Cipher = subtle_aes_cbc_cipher(byte_size(KeyBin)),
                crypto:crypto_one_time(Cipher, KeyBin, IV, Plain, [{encrypt, true}, {padding, pkcs_padding}]);
            _ ->
                ?H:throw_error(<<"NotSupportedError">>, <<"encrypt unsupported algorithm: ", AlgName/binary>>)
        end,
        ?H:resolved_promise(binary_to_array_buffer(Out))
    catch
        throw:{ts_throw, E} -> ?H:rejected_promise(E);
        _:R -> ?H:rejected_promise(?H:make_error(<<"OperationError">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

subtle_decrypt(_This, Args) ->
    AlgArg = ?H:arg(Args, 0),
    KeyObj = ?H:arg(Args, 1),
    CipherAll = ?H:to_bytes(?H:arg(Args, 2)),
    try
        St = ?H:obj_state_get(subtle_key, KeyObj),
        KeyBin = maps:get(raw, St),
        AlgName = subtle_alg_name(AlgArg),
        Out = case AlgName of
            <<"AES-GCM">> ->
                IV = ?H:to_bytes(?H:get(AlgArg, <<"iv">>)),
                AAD = case ?H:is_nullish(?H:get(AlgArg, <<"additionalData">>)) of
                    true -> <<>>;
                    false -> ?H:to_bytes(?H:get(AlgArg, <<"additionalData">>))
                end,
                TagBits = case ?H:is_nullish(?H:get(AlgArg, <<"tagLength">>)) of
                    true -> 128;
                    false -> ?H:to_int(?H:get(AlgArg, <<"tagLength">>), 128)
                end,
                TagLen = TagBits div 8,
                CTLen = byte_size(CipherAll) - TagLen,
                <<CT:CTLen/binary, Tag:TagLen/binary>> = CipherAll,
                Cipher = subtle_aes_gcm_cipher(byte_size(KeyBin)),
                case crypto:crypto_one_time_aead(Cipher, KeyBin, IV, CT, AAD, Tag, false) of
                    error -> ?H:throw_error(<<"OperationError">>, <<"AES-GCM authentication failed">>);
                    Plain -> Plain
                end;
            <<"AES-CBC">> ->
                IV = ?H:to_bytes(?H:get(AlgArg, <<"iv">>)),
                Cipher = subtle_aes_cbc_cipher(byte_size(KeyBin)),
                crypto:crypto_one_time(Cipher, KeyBin, IV, CipherAll, [{encrypt, false}, {padding, pkcs_padding}]);
            _ ->
                ?H:throw_error(<<"NotSupportedError">>, <<"decrypt unsupported algorithm: ", AlgName/binary>>)
        end,
        ?H:resolved_promise(binary_to_array_buffer(Out))
    catch
        throw:{ts_throw, E} -> ?H:rejected_promise(E);
        _:R -> ?H:rejected_promise(?H:make_error(<<"OperationError">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

do_subtle_derive_raw(AlgArg, KeyObj, LengthBits) ->
    St = ?H:obj_state_get(subtle_key, KeyObj),
    BaseKey = maps:get(raw, St),
    ByteLen = LengthBits div 8,
    AlgName = subtle_alg_name(AlgArg),
    case AlgName of
        <<"PBKDF2">> ->
            Salt = ?H:to_bytes(?H:get(AlgArg, <<"salt">>)),
            Iter = ?H:to_int(?H:get(AlgArg, <<"iterations">>), 100000),
            HashAlg = extract_subtle_hash(AlgArg),
            crypto:pbkdf2_hmac(HashAlg, BaseKey, Salt, Iter, ByteLen);
        <<"HKDF">> ->
            HashAlg = extract_subtle_hash(AlgArg),
            Salt0 = case ?H:is_nullish(?H:get(AlgArg, <<"salt">>)) of
                true -> <<>>;
                false -> ?H:to_bytes(?H:get(AlgArg, <<"salt">>))
            end,
            Salt = case byte_size(Salt0) of
                0 -> binary:copy(<<0>>, subtle_hash_size(HashAlg));
                _ -> Salt0
            end,
            Info = case ?H:is_nullish(?H:get(AlgArg, <<"info">>)) of
                true -> <<>>;
                false -> ?H:to_bytes(?H:get(AlgArg, <<"info">>))
            end,
            PRK = crypto:mac(hmac, HashAlg, Salt, BaseKey),
            hkdf_expand_subtle(HashAlg, PRK, Info, ByteLen, 1, <<>>, <<>>);
        _ ->
            ?H:throw_error(<<"NotSupportedError">>, <<"deriveBits unsupported algorithm: ", AlgName/binary>>)
    end.

hkdf_expand_subtle(_Hash, _PRK, _Info, TargetLen, _Counter, _Prev, Acc) when byte_size(Acc) >= TargetLen ->
    binary:part(Acc, 0, TargetLen);
hkdf_expand_subtle(Hash, PRK, Info, TargetLen, Counter, Prev, Acc) ->
    Next = crypto:mac(hmac, Hash, PRK, <<Prev/binary, Info/binary, Counter:8>>),
    hkdf_expand_subtle(Hash, PRK, Info, TargetLen, Counter + 1, Next, <<Acc/binary, Next/binary>>).

subtle_derive_bits(_This, Args) ->
    AlgArg = ?H:arg(Args, 0),
    KeyObj = ?H:arg(Args, 1),
    LengthBits = ?H:to_int(?H:arg(Args, 2), 256),
    try
        Derived = do_subtle_derive_raw(AlgArg, KeyObj, LengthBits),
        ?H:resolved_promise(binary_to_array_buffer(Derived))
    catch
        throw:{ts_throw, E} -> ?H:rejected_promise(E);
        _:R -> ?H:rejected_promise(?H:make_error(<<"OperationError">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

subtle_derive_key(_This, Args) ->
    AlgArg = ?H:arg(Args, 0),
    BaseKey = ?H:arg(Args, 1),
    DerivedKeyType = ?H:arg(Args, 2),
    Extractable = ?H:to_bool(?H:arg(Args, 3, false)),
    Usages = ?H:arg(Args, 4),
    try
        DName = subtle_alg_name(DerivedKeyType),
        LenBits = case DName of
            <<"HMAC">> ->
                HashAlg = extract_subtle_hash(DerivedKeyType),
                case ?H:is_nullish(?H:get(DerivedKeyType, <<"length">>)) of
                    true -> subtle_hash_size(HashAlg) * 8;
                    false -> ?H:to_int(?H:get(DerivedKeyType, <<"length">>), subtle_hash_size(HashAlg) * 8)
                end;
            _ ->
                ?H:to_int(?H:get(DerivedKeyType, <<"length">>), 256)
        end,
        DerivedBin = do_subtle_derive_raw(AlgArg, BaseKey, LenBits),
        subtle_import_key(undefined, [<<"raw">>, binary_to_array_buffer(DerivedBin), DerivedKeyType, Extractable, Usages])
    catch
        throw:{ts_throw, E} -> ?H:rejected_promise(E);
        _:R -> ?H:rejected_promise(?H:make_error(<<"OperationError">>, iolist_to_binary(io_lib:format("~p", [R]))))
    end.

extract_subtle_hash(AlgObj) ->
    HashField = case is_binary(AlgObj) of
        true -> <<"sha256">>;
        false ->
            H = ?H:get(AlgObj, <<"hash">>),
            case is_binary(H) of
                true -> H;
                false -> ?H:get(H, <<"name">>, <<"sha256">>)
            end
    end,
    parse_hash_alg(HashField).

%%====================================================================
%% Algorithm Parsing & Buffer Utilities
%%====================================================================

parse_hash_alg(<<"sha256">>) -> sha256;
parse_hash_alg(<<"sha512">>) -> sha512;
parse_hash_alg(<<"sha1">>) -> sha;
parse_hash_alg(<<"md5">>) -> md5;
parse_hash_alg(<<"sha384">>) -> sha384;
parse_hash_alg(<<"sha-256">>) -> sha256;
parse_hash_alg(AlgVal) ->
    Lower = string:lowercase(?H:to_bin(AlgVal)),
    case Lower of
        <<"sha256">> -> sha256;
        <<"sha-256">> -> sha256;
        <<"sha512">> -> sha512;
        <<"sha-512">> -> sha512;
        <<"sha384">> -> sha384;
        <<"sha-384">> -> sha384;
        <<"sha224">> -> sha224;
        <<"sha-224">> -> sha224;
        <<"sha1">> -> sha;
        <<"sha-1">> -> sha;
        <<"sha">> -> sha;
        <<"md5">> -> md5;
        <<"md4">> -> md4;
        <<"ripemd160">> -> ripemd160;
        <<"sha3-256">> -> sha3_256;
        <<"sha3_256">> -> sha3_256;
        <<"sha3-512">> -> sha3_512;
        <<"sha3_512">> -> sha3_512;
        <<"sha3-384">> -> sha3_384;
        <<"sha3_384">> -> sha3_384;
        <<"sha3-224">> -> sha3_224;
        <<"sha3_224">> -> sha3_224;
        <<"blake2b512">> -> blake2b;
        <<"blake2b">> -> blake2b;
        <<"blake2s256">> -> blake2s;
        <<"blake2s">> -> blake2s;
        <<"sha512-256">> -> sha512_256;
        <<"sha512-224">> -> sha512_224;
        Other ->
            ?H:throw_error(<<"Error">>, <<"Digest method not supported: ", Other/binary>>)
    end.

parse_cipher_alg(<<"aes-256-gcm">>) -> {aes_256_gcm, true};
parse_cipher_alg(<<"aes-128-gcm">>) -> {aes_128_gcm, true};
parse_cipher_alg(<<"aes-192-gcm">>) -> {aes_192_gcm, true};
parse_cipher_alg(<<"aes-256-cbc">>) -> {aes_256_cbc, false};
parse_cipher_alg(<<"aes-128-cbc">>) -> {aes_128_cbc, false};
parse_cipher_alg(<<"aes-256-ctr">>) -> {aes_256_ctr, false};
parse_cipher_alg(<<"chacha20-poly1305">>) -> {chacha20_poly1305, true};
parse_cipher_alg(AlgVal) ->
    Lower = string:lowercase(?H:to_bin(AlgVal)),
    case Lower of
        <<"aes-128-gcm">> -> {aes_128_gcm, true};
        <<"aes-192-gcm">> -> {aes_192_gcm, true};
        <<"aes-256-gcm">> -> {aes_256_gcm, true};
        <<"aes-128-ccm">> -> {aes_128_ccm, true};
        <<"aes-192-ccm">> -> {aes_192_ccm, true};
        <<"aes-256-ccm">> -> {aes_256_ccm, true};
        <<"chacha20-poly1305">> -> {chacha20_poly1305, true};
        <<"aes-128-cbc">> -> {aes_128_cbc, false};
        <<"aes-192-cbc">> -> {aes_192_cbc, false};
        <<"aes-256-cbc">> -> {aes_256_cbc, false};
        <<"aes-128-ctr">> -> {aes_128_ctr, false};
        <<"aes-192-ctr">> -> {aes_192_ctr, false};
        <<"aes-256-ctr">> -> {aes_256_ctr, false};
        <<"aes-128-ecb">> -> {aes_128_ecb, false};
        <<"aes-192-ecb">> -> {aes_192_ecb, false};
        <<"aes-256-ecb">> -> {aes_256_ecb, false};
        <<"aes-128-ofb">> -> {aes_128_ofb, false};
        <<"aes-192-ofb">> -> {aes_192_ofb, false};
        <<"aes-256-ofb">> -> {aes_256_ofb, false};
        <<"aes-128-cfb">> -> {aes_128_cfb128, false};
        <<"aes-192-cfb">> -> {aes_192_cfb128, false};
        <<"aes-256-cfb">> -> {aes_256_cfb128, false};
        <<"chacha20">> -> {chacha20, false};
        <<"des-ede3-cbc">> -> {des_ede3_cbc, false};
        Other ->
            ?H:throw_error(<<"Error">>, <<"Unknown cipher: ", Other/binary>>)
    end.

data_to_bytes({ts_buf, _} = Buf, _Enc) ->
    sunbeam_node_buffer:get_bytes(Buf);
data_to_bytes(Data, <<"utf8">>) when is_binary(Data) ->
    Data;
data_to_bytes(Data, undefined) when is_binary(Data) ->
    Data;
data_to_bytes(Data, Enc) when is_binary(Data) ->
    ?H:encode_bytes(Data, Enc);
data_to_bytes(Data, Enc) ->
    ?H:to_bytes(Data, Enc).

extract_secret_bytes({ts_buf, _} = Buf) ->
    sunbeam_node_buffer:get_bytes(Buf);
extract_secret_bytes(Bin) when is_binary(Bin) ->
    Bin;
extract_secret_bytes(KeyVal) ->
    case ?H:obj_state_get(crypto_key, KeyVal) of
        {<<"secret">>, _, Bin} when is_binary(Bin) -> Bin;
        _ -> ?H:to_bytes(KeyVal)
    end.

format_output(Bin, undefined) ->
    sunbeam_node_buffer:from_binary(Bin);
format_output(Bin, null) ->
    sunbeam_node_buffer:from_binary(Bin);
format_output(Bin, Enc) ->
    ?H:from_bytes(Bin, Enc).

buffer_byte_length(Buf) ->
    case ?H:get(Buf, <<"byteLength">>) of
        N when is_integer(N), N >= 0 -> N;
        _ ->
            case ?H:get(Buf, <<"length">>) of
                L when is_integer(L), L >= 0 -> L;
                _ -> byte_size(?H:to_bytes(Buf))
            end
    end.

write_bytes_into(_Buf, _Offset, <<>>) ->
    ok;
write_bytes_into({ts_buf, _} = Buf, Offset, NewBin) ->
    Orig = sunbeam_node_buffer:get_bytes(Buf),
    Len = byte_size(NewBin),
    Prefix = binary:part(Orig, 0, Offset),
    SuffixStart = Offset + Len,
    Suffix = binary:part(Orig, SuffixStart, byte_size(Orig) - SuffixStart),
    sunbeam_node_buffer:set_bytes(Buf, <<Prefix/binary, NewBin/binary, Suffix/binary>>);
write_bytes_into(Buf, Offset, <<B:8, Rest/binary>>) ->
    ?H:set(Buf, Offset, B),
    write_bytes_into(Buf, Offset + 1, Rest).

write_elements_into(_Arr, _Idx, _Bpe, <<>>) ->
    ok;
write_elements_into(Arr, Idx, Bpe, Bin) ->
    Bits = Bpe * 8,
    <<Val:Bits/little-unsigned-integer, Rest/binary>> = Bin,
    ?H:set(Arr, Idx, Val),
    write_elements_into(Arr, Idx + 1, Bpe, Rest).

binary_to_array_buffer(Bin) when is_binary(Bin) ->
    Uint8Ctor = sunbeam_rt:get_global(<<"Uint8Array">>),
    case ?H:is_nullish(Uint8Ctor) of
        false ->
            TA = ?H:construct(Uint8Ctor, [byte_size(Bin)]),
            write_bytes_into(TA, 0, Bin),
            case ?H:get(TA, <<"buffer">>) of
                undefined -> TA;
                AB -> AB
            end;
        true ->
            Buf = ?H:from_bytes(Bin),
            case ?H:get(Buf, <<"buffer">>) of
                undefined -> Buf;
                AB -> AB
            end
    end.
