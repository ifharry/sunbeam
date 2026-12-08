%%%-------------------------------------------------------------------
%%% @doc Node.js `querystring` module implementation for tsbeam.
%%% @end
%%%-------------------------------------------------------------------
-module(tsbeam_node_querystring).

-export([
    exports/0,
    escape_bin/1,
    unescape_bin/1,
    parse_qs/4,
    stringify_qs/4
]).

-define(H, tsbeam_node_helpers).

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
    escape_bin(?H:to_bin(?H:arg(Args, 0, <<>>))).

qs_unescape(_This, Args) ->
    unescape_bin(?H:to_bin(?H:arg(Args, 0, <<>>))).

%%====================================================================
%% Core Parse & Stringify
%%====================================================================

parse_qs(<<>>, _Sep, _Eq, _Opts) ->
    ?H:new_obj();
parse_qs(Str, Sep, Eq, Opts) ->
    MaxKeys = case ?H:is_nullish(Opts) of
        true -> 1000;
        false -> ?H:to_int(?H:get(Opts, <<"maxKeys">>, 1000), 1000)
    end,
    DecodeFn = case ?H:is_nullish(Opts) of
        true -> undefined;
        false ->
            F = ?H:get(Opts, <<"decodeURIComponent">>),
            case ?H:is_callable(F) of
                true -> F;
                false -> undefined
            end
    end,
    RawParts = binary:split(Str, Sep, [global]),
    Parts = case MaxKeys of
        N when is_integer(N), N > 0 -> lists:sublist(RawParts, N);
        _ -> RawParts
    end,
    ResObj = ?H:new_obj(),
    lists:foldl(fun
        (<<>>, Acc) ->
            Acc;
        (Part, Acc) ->
            {RawK, RawV} = case binary:split(Part, Eq) of
                [K0, V0] -> {K0, V0};
                [K0] -> {K0, <<>>}
            end,
            K = apply_decode(RawK, DecodeFn),
            V = apply_decode(RawV, DecodeFn),
            case maps:find(K, Acc) of
                error ->
                    ?H:set(ResObj, K, V),
                    Acc#{K => {single, V}};
                {ok, {single, First}} ->
                    Arr = ?H:list_to_arr([First, V]),
                    ?H:set(ResObj, K, Arr),
                    Acc#{K => {multi, Arr}};
                {ok, {multi, Arr}} ->
                    tsbeam_js:array_push(Arr, V),
                    Acc
            end
    end, #{}, Parts),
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
            iolist_to_binary(lists:join(Sep, Pairs))
    end.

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
    escape_loop(Bin, <<>>).

escape_loop(<<>>, Acc) -> Acc;
escape_loop(<<C, Rest/binary>>, Acc) when
    (C >= $A andalso C =< $Z);
    (C >= $a andalso C =< $z);
    (C >= $0 andalso C =< $9);
    C =:= $-; C =:= $_; C =:= $.; C =:= $!; C =:= $~;
    C =:= $*; C =:= $'; C =:= $(; C =:= $) ->
    escape_loop(Rest, <<Acc/binary, C>>);
escape_loop(<<C, Rest/binary>>, Acc) ->
    Hex = hex_byte(C),
    escape_loop(Rest, <<Acc/binary, $%, Hex/binary>>).

hex_byte(B) ->
    Hi = hex_nibble((B bsr 4) band 16#0F),
    Lo = hex_nibble(B band 16#0F),
    <<Hi, Lo>>.

hex_nibble(N) when N < 10 -> $0 + N;
hex_nibble(N) -> $A + N - 10.

unescape_bin(Bin) when is_binary(Bin) ->
    Decoded = unescape_loop(Bin, <<>>),
    case unicode:characters_to_binary(Decoded, utf8, utf8) of
        Valid when is_binary(Valid) -> Valid;
        _ -> Decoded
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
