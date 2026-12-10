%%%-------------------------------------------------------------------
%%% @doc Node.js `querystring` module implementation for sunbeam.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_querystring).

-export([
    exports/0,
    escape_bin/1,
    unescape_bin/1,
    parse_qs/4,
    stringify_qs/4
]).

-define(H, sunbeam_node_helpers).

exports() ->
    ParseFn = ?H:fn(fun qs_parse/2, <<"parse">>, 4),
    StringifyFn = ?H:fn(fun qs_stringify/2, <<"stringify">>, 4),
    EscapeFn = ?H:fn(fun qs_escape/2, <<"escape">>, 1),
    UnescapeFn = ?H:fn(fun qs_unescape/2, <<"unescape">>, 1),
    ?H:make_module([
        {<<"parse">>, ParseFn},
        {<<"decode">>, ParseFn},
        {<<"stringify">>, StringifyFn},
        {<<"encode">>, StringifyFn},
        {<<"escape">>, EscapeFn},
        {<<"unescape">>, UnescapeFn}
    ]).

%%====================================================================
%% JS API Functions
%%====================================================================

qs_parse(_This, Args) ->
    Str = case ?H:arg(Args, 0) of
        S when is_binary(S) -> S;
        _ -> <<>>
    end,
    Sep = case ?H:arg(Args, 1) of
        undefined -> <<"&">>;
        null -> <<"&">>;
        <<>> -> <<"&">>;
        Sp -> ?H:to_bin(Sp)
    end,
    Eq = case ?H:arg(Args, 2) of
        undefined -> <<"=">>;
        null -> <<"=">>;
        <<>> -> <<"=">>;
        E -> ?H:to_bin(E)
    end,
    Opts = ?H:arg(Args, 3),
    parse_qs(Str, Sep, Eq, Opts).

qs_stringify(_This, Args) ->
    Obj = ?H:arg(Args, 0),
    Sep = case ?H:arg(Args, 1) of
        undefined -> <<"&">>;
        null -> <<"&">>;
        Sp -> ?H:to_bin(Sp)
    end,
    Eq = case ?H:arg(Args, 2) of
        undefined -> <<"=">>;
        null -> <<"=">>;
        E -> ?H:to_bin(E)
    end,
    Opts = ?H:arg(Args, 3),
    stringify_qs(Obj, Sep, Eq, Opts).

qs_escape(_This, Args) ->
    escape_bin(?H:to_bin(?H:arg(Args, 0))).

qs_unescape(_This, Args) ->
    unescape_bin(?H:to_bin(?H:arg(Args, 0, <<>>))).

%%====================================================================
%% Core Parse & Stringify
%%====================================================================

new_null_proto_obj() ->
    sunbeam_js:new_object_with_proto(null).

parse_qs(<<>>, _Sep, _Eq, _Opts) ->
    new_null_proto_obj();
parse_qs(Str, Sep, Eq, Opts) ->
    MaxKeys = case ?H:is_nullish(Opts) of
        true -> 1000;
        false ->
            case ?H:get(Opts, <<"maxKeys">>) of
                {ts_num, inf} -> unlimited;
                {ts_num, neg_inf} -> unlimited;
                {ts_num, nan} -> unlimited;
                N when is_integer(N), N > 0 -> N;
                N when is_integer(N) -> unlimited;
                F when is_float(F), F >= 1.0 -> trunc(F);
                F when is_float(F) -> unlimited;
                _ -> 1000
            end
    end,
    DecodeFn = case ?H:is_nullish(Opts) of
        true -> undefined;
        false ->
            F0 = ?H:get(Opts, <<"decodeURIComponent">>),
            case ?H:is_callable(F0) of
                true -> F0;
                false -> undefined
            end
    end,
    ResObj = new_null_proto_obj(),
    {ValMap, RevOrder} = case DecodeFn =:= undefined andalso ?H:nif_loaded() of
        true ->
            MaxKeysInt = case MaxKeys of
                N2 when is_integer(N2), N2 > 0 -> N2;
                _ -> 0
            end,
            NifPairs = sunbeam_nif:qs_parse(Str, Sep, Eq, MaxKeysInt),
            lists:foldl(fun({K, V}, {MapAcc, OrdAcc}) ->
                case maps:find(K, MapAcc) of
                    error ->
                        {MapAcc#{K => {single, V}}, [K | OrdAcc]};
                    {ok, {single, First}} ->
                        {MapAcc#{K => {multi, [V, First]}}, OrdAcc};
                    {ok, {multi, RevVals}} ->
                        {MapAcc#{K => {multi, [V | RevVals]}}, OrdAcc}
                end
            end, {#{}, []}, NifPairs);
        false ->
            RawParts = binary:split(Str, Sep, [global]),
            Parts = case MaxKeys of
                N2 when is_integer(N2), N2 > 0 -> lists:sublist(RawParts, N2);
                unlimited -> RawParts;
                _ -> RawParts
            end,
            lists:foldl(fun
                (<<>>, Acc) ->
                    Acc;
                (Part, {MapAcc, OrdAcc}) ->
                    {RawK, RawV} = case binary:split(Part, Eq) of
                        [K0, V0] -> {K0, V0};
                        [K0] -> {K0, <<>>}
                    end,
                    K = apply_decode(RawK, DecodeFn),
                    V = apply_decode(RawV, DecodeFn),
                    case maps:find(K, MapAcc) of
                        error ->
                            {MapAcc#{K => {single, V}}, [K | OrdAcc]};
                        {ok, {single, First}} ->
                            {MapAcc#{K => {multi, [V, First]}}, OrdAcc};
                        {ok, {multi, RevVals}} ->
                            {MapAcc#{K => {multi, [V | RevVals]}}, OrdAcc}
                    end
            end, {#{}, []}, Parts)
    end,
    Order = lists:reverse(RevOrder),
    Props = maps:map(fun
        (_K, {single, V}) -> {v, V};
        (_K, {multi, RevVals}) -> {v, ?H:list_to_arr(lists:reverse(RevVals))}
    end, ValMap),
    {ts_obj, Ref} = ResObj,
    Entry = sunbeam_js:get_heap(Ref),
    sunbeam_js:put_heap(Ref, Entry#{props => Props, order => Order}),
    ResObj.

stringify_qs(Obj, Sep, Eq, Opts) ->
    case ?H:is_nullish(Obj) of
        true -> <<>>;
        false ->
            EncodeFn = case ?H:is_nullish(Opts) of
                true -> undefined;
                false ->
                    F = ?H:get(Opts, <<"encodeURIComponent">>),
                    case ?H:is_callable(F) of
                        true -> F;
                        false -> undefined
                    end
            end,
            case EncodeFn =:= undefined andalso ?H:nif_loaded() of
                true ->
                    RawPairs = collect_qs_raw_pairs(Obj),
                    case sunbeam_nif:qs_stringify_pairs(RawPairs, Sep, Eq) of
                        Bin when is_binary(Bin) -> Bin;
                        error -> stringify_qs_erlang(Obj, Sep, Eq, undefined)
                    end;
                false ->
                    stringify_qs_erlang(Obj, Sep, Eq, EncodeFn)
            end
    end.

collect_qs_raw_pairs({ts_obj, Ref} = Obj) ->
    case sunbeam_js:get_heap(Ref) of
        #{props := Props, order := Order} ->
            collect_qs_from_props(Order, Props, Obj, []);
        _ ->
            collect_qs_generic(Obj)
    end;
collect_qs_raw_pairs(Obj) ->
    collect_qs_generic(Obj).

collect_qs_from_props([], _Props, _Obj, Acc) ->
    lists:reverse(Acc);
collect_qs_from_props([K | Rest], Props, Obj, Acc) when is_binary(K) ->
    case maps:find(K, Props) of
        {ok, {v, {ts_arr, _} = Arr}} ->
            Elems = ?H:arr_to_list(Arr),
            Acc2 = lists:foldl(fun(E, A) -> [{K, stringify_prim(E)} | A] end, Acc, Elems),
            collect_qs_from_props(Rest, Props, Obj, Acc2);
        {ok, {v, Val}} ->
            collect_qs_from_props(Rest, Props, Obj, [{K, stringify_prim(Val)} | Acc]);
        {ok, #{enumerable := false}} ->
            collect_qs_from_props(Rest, Props, Obj, Acc);
        {ok, _Desc} ->
            Val = ?H:get(Obj, K),
            case Val of
                {ts_arr, _} ->
                    Elems = ?H:arr_to_list(Val),
                    Acc2 = lists:foldl(fun(E, A) -> [{K, stringify_prim(E)} | A] end, Acc, Elems),
                    collect_qs_from_props(Rest, Props, Obj, Acc2);
                _ ->
                    collect_qs_from_props(Rest, Props, Obj, [{K, stringify_prim(Val)} | Acc])
            end;
        error ->
            collect_qs_from_props(Rest, Props, Obj, Acc)
    end;
collect_qs_from_props([_NonBinKey | Rest], Props, Obj, Acc) ->
    collect_qs_from_props(Rest, Props, Obj, Acc).

collect_qs_generic(Obj) ->
    Keys = ?H:obj_keys(Obj),
    lists:flatmap(fun(K) ->
        Val = ?H:get(Obj, K),
        case Val of
            {ts_arr, _} ->
                [{K, stringify_prim(E)} || E <- ?H:arr_to_list(Val)];
            _ ->
                [{K, stringify_prim(Val)}]
        end
    end, Keys).

stringify_qs_erlang(Obj, Sep, Eq, EncodeFn) ->
    Keys = ?H:obj_keys(Obj),
    Pairs = lists:flatmap(fun(K) ->
        EK = apply_encode(K, EncodeFn),
        Val = ?H:get(Obj, K),
        case Val of
            {ts_arr, _} ->
                Elems = ?H:arr_to_list(Val),
                [<<EK/binary, Eq/binary, (apply_encode(stringify_prim(E), EncodeFn))/binary>> || E <- Elems];
            _ ->
                [<<EK/binary, Eq/binary, (apply_encode(stringify_prim(Val), EncodeFn))/binary>>]
        end
    end, Keys),
    iolist_to_binary(lists:join(Sep, Pairs)).

stringify_prim(B) when is_binary(B) -> B;
stringify_prim(true) -> <<"true">>;
stringify_prim(false) -> <<"false">>;
stringify_prim(I) when is_integer(I) -> integer_to_binary(I);
stringify_prim(F) when is_float(F) ->
    case F == trunc(F) andalso abs(F) < 1.0e15 of
        true -> integer_to_binary(trunc(F));
        false -> float_to_binary(F, [short])
    end;
stringify_prim({ts_bigint, I}) -> integer_to_binary(I);
stringify_prim(_) -> <<>>.

apply_decode(Bin, undefined) ->
    unescape_bin(Bin);
apply_decode(Bin, Fn) ->
    PlusSpaced = binary:replace(Bin, <<"+">>, <<" ">>, [global]),
    ?H:to_bin(?H:call(Fn, undefined, [PlusSpaced])).

apply_encode(Bin, undefined) ->
    escape_bin(Bin);
apply_encode(Bin, Fn) ->
    ?H:to_bin(?H:call(Fn, undefined, [Bin])).

%%====================================================================
%% Percent Encoding / Decoding (RFC 3986 / encodeURIComponent style)
%%====================================================================

escape_bin(Bin) when is_binary(Bin) ->
    case ?H:nif_loaded() of
        true ->
            case sunbeam_nif:qs_escape(Bin) of
                Out when is_binary(Out) -> Out;
                error -> escape_loop(Bin, <<>>)
            end;
        false ->
            escape_loop(Bin, <<>>)
    end.

escape_loop(<<>>, Acc) -> Acc;
escape_loop(<<C, Rest/binary>>, Acc) when
    (C >= $A andalso C =< $Z);
    (C >= $a andalso C =< $z);
    (C >= $0 andalso C =< $9);
    C =:= $-; C =:= $_; C =:= $.; C =:= $!; C =:= $~;
    C =:= $*; C =:= $'; C =:= $(; C =:= $) ->
    escape_loop(Rest, <<Acc/binary, C>>);
escape_loop(<<16#ED, B2, B3, Rest/binary>>, Acc)
  when B2 >= 16#A0, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF ->
    %% WTF-8 encoded lone UTF-16 surrogate (0xD800..0xDFFF)
    U = 16#D800 + ((B2 - 16#A0) bsl 6) + (B3 - 16#80),
    if
        U >= 16#DC00 ->
            throw_uri_malformed();
        true ->
            %% High surrogate: pair with next UTF-16 code unit (matching Node.js querystring.escape)
            case next_utf16_unit(Rest) of
                eof ->
                    throw_uri_malformed();
                {ok, C2, Rest2} ->
                    CP = 16#10000 + ((U band 16#3FF) bsl 10) + (C2 band 16#3FF),
                    Utf8 = <<CP/utf8>>,
                    escape_loop(Rest2, pct_encode_bytes(Utf8, Acc))
            end
    end;
escape_loop(<<C, Rest/binary>>, Acc) ->
    Hex = hex_byte(C),
    escape_loop(Rest, <<Acc/binary, $%, Hex/binary>>).

next_utf16_unit(<<>>) ->
    eof;
next_utf16_unit(<<16#ED, B2, B3, Rest/binary>>)
  when B2 >= 16#A0, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF ->
    U = 16#D800 + ((B2 - 16#A0) bsl 6) + (B3 - 16#80),
    {ok, U, Rest};
next_utf16_unit(<<CP/utf8, Rest/binary>>) when CP =< 16#FFFF ->
    {ok, CP, Rest};
next_utf16_unit(<<CP/utf8, Rest/binary>>) ->
    %% Supplementary plane char (> 0xFFFF): its first UTF-16 code unit is its high surrogate,
    %% and the low surrogate remains as a WTF-8 unit in front of Rest.
    Off = CP - 16#10000,
    Hi = 16#D800 + (Off bsr 10),
    Lo = 16#DC00 + (Off band 16#3FF),
    LoB2 = 16#A0 + ((Lo - 16#D800) bsr 6),
    LoB3 = 16#80 + (Lo band 16#3F),
    {ok, Hi, <<16#ED, LoB2, LoB3, Rest/binary>>};
next_utf16_unit(<<B:8, Rest/binary>>) ->
    {ok, B, Rest}.

pct_encode_bytes(<<>>, Acc) -> Acc;
pct_encode_bytes(<<B:8, Rest/binary>>, Acc) ->
    Hex = hex_byte(B),
    pct_encode_bytes(Rest, <<Acc/binary, $%, Hex/binary>>).

throw_uri_malformed() ->
    Err = ?H:make_error(<<"URIError">>, <<"URI malformed">>),
    ?H:set(Err, <<"code">>, <<"ERR_INVALID_URI">>),
    sunbeam_rt:throw_js(Err).

hex_byte(B) ->
    Hi = hex_nibble((B bsr 4) band 16#0F),
    Lo = hex_nibble(B band 16#0F),
    <<Hi, Lo>>.

hex_nibble(N) when N < 10 -> $0 + N;
hex_nibble(N) -> $A + N - 10.

unescape_bin(Bin) when is_binary(Bin) ->
    case ?H:nif_loaded() of
        true ->
            sunbeam_nif:qs_unescape(Bin, true);
        false ->
            Decoded = unescape_loop(Bin, <<>>),
            case unicode:characters_to_binary(Decoded, utf8, utf8) of
                Valid when is_binary(Valid) -> Valid;
                _ -> Decoded
            end
    end.

unescape_loop(<<>>, Acc) -> Acc;
unescape_loop(<<$+, Rest/binary>>, Acc) ->
    unescape_loop(Rest, <<Acc/binary, $\s>>);
unescape_loop(<<$%, H1, H2, Rest/binary>>, Acc) ->
    case {from_hex(H1), from_hex(H2)} of
        {{ok, V1}, {ok, V2}} ->
            Byte = (V1 bsl 4) bor V2,
            unescape_loop(Rest, <<Acc/binary, Byte>>);
        _ ->
            unescape_loop(<<H1, H2, Rest/binary>>, <<Acc/binary, $%>>)
    end;
unescape_loop(<<C, Rest/binary>>, Acc) ->
    unescape_loop(Rest, <<Acc/binary, C>>).

from_hex(C) when C >= $0, C =< $9 -> {ok, C - $0};
from_hex(C) when C >= $a, C =< $f -> {ok, C - $a + 10};
from_hex(C) when C >= $A, C =< $F -> {ok, C - $A + 10};
from_hex(_) -> error.
