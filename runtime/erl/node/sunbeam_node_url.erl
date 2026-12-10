%%%-------------------------------------------------------------------
%%% @doc Node.js `url` module (WHATWG URL, URLSearchParams & legacy API)
%%% implementation for sunbeam.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_url).

-export([
    exports/0,
    url_ctor/0,
    url_search_params_ctor/0,
    parse_url_map/1
]).

-define(H, sunbeam_node_helpers).
-define(SYM_ITERATOR, {ts_sym, iterator, <<"Symbol.iterator">>}).

exports() ->
    SearchParamsCtor = url_search_params_ctor(),
    UrlCtor = url_ctor(),
    LegacyUrlCtor = legacy_url_ctor(),
    ?H:make_module([
        {<<"URL">>, UrlCtor},
        {<<"Url">>, LegacyUrlCtor},
        {<<"URLSearchParams">>, SearchParamsCtor},
        {<<"fileURLToPath">>, ?H:fn(fun fn_file_url_to_path/2, <<"fileURLToPath">>, 1)},
        {<<"pathToFileURL">>, ?H:fn(fun(_, Args) -> fn_path_to_file_url(Args, UrlCtor) end, <<"pathToFileURL">>, 1)},
        {<<"parse">>, ?H:fn(fun(T, A) -> fn_legacy_parse(T, A, LegacyUrlCtor) end, <<"parse">>, 3)},
        {<<"format">>, ?H:fn(fun fn_legacy_format/2, <<"format">>, 1)},
        {<<"resolve">>, ?H:fn(fun fn_legacy_resolve/2, <<"resolve">>, 2)},
        {<<"domainToASCII">>, ?H:fn(fun fn_domain_to_ascii/2, <<"domainToASCII">>, 1)},
        {<<"domainToUnicode">>, ?H:fn(fun fn_domain_to_unicode/2, <<"domainToUnicode">>, 1)},
        {<<"urlToHttpOptions">>, ?H:fn(fun fn_url_to_http_options/2, <<"urlToHttpOptions">>, 1)}
    ]).

url_ctor() ->
    case ?H:pt_get(ctor_url) of
        undefined ->
            Ctor = build_url_ctor(url_search_params_ctor()),
            ?H:pt_put(ctor_url, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

legacy_url_ctor() ->
    case ?H:state_get(ctor_legacy_url) of
        undefined ->
            Cls = ?H:ctor(<<"Url">>, fun(This, _Args) ->
                ?H:set(This, <<"protocol">>, null),
                ?H:set(This, <<"slashes">>, null),
                ?H:set(This, <<"auth">>, null),
                ?H:set(This, <<"host">>, null),
                ?H:set(This, <<"port">>, null),
                ?H:set(This, <<"hostname">>, null),
                ?H:set(This, <<"hash">>, null),
                ?H:set(This, <<"search">>, null),
                ?H:set(This, <<"query">>, null),
                ?H:set(This, <<"pathname">>, null),
                ?H:set(This, <<"path">>, null),
                ?H:set(This, <<"href">>, null),
                This
            end, undefined),
            ?H:method(Cls, <<"format">>, fun(This, _Args) ->
                format_url_object(This)
            end),
            ?H:state_put(ctor_legacy_url, Cls),
            Cls;
        Cached ->
            Cached
    end.

%%====================================================================
%% WHATWG URL Class
%%====================================================================

build_url_ctor(SearchParamsCtor) ->
    Cls = ?H:ctor(<<"URL">>, fun(This, Args) ->
        case Args of
            [InputBin] when is_binary(InputBin) ->
                case parse_url_map_safe(InputBin) of
                    {ok, M} ->
                        put_url_state(This, M),
                        This;
                    error ->
                        throw_invalid_url(InputBin)
                end;
            _ ->
                Input = ?H:arg(Args, 0),
                Base = ?H:arg(Args, 1),
                case Input of
                    undefined ->
                        throw_invalid_url(<<"undefined">>);
                    _ ->
                        InputBin = ?H:to_bin(Input),
                        Map = case Base of
                            undefined ->
                                case parse_url_map_safe(InputBin) of
                                    {ok, M} -> M;
                                    error -> throw_invalid_url(InputBin)
                                end;
                            _ ->
                                BaseBin = ?H:to_bin(Base),
                                case resolve_url_map_safe(InputBin, BaseBin) of
                                    {ok, M} -> M;
                                    error -> throw_invalid_url(InputBin)
                                end
                        end,
                        put_url_state(This, Map),
                        This
                end
        end
    end, undefined),

    ?H:class_getter(Cls, <<"href">>, fun(This, _) ->
        maps:get(href, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"href">>, fun(This, Args) ->
        Val = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        case parse_url_map_safe(Val) of
            {ok, M} ->
                put_url_state(This, M),
                sync_sp_from_url(This, maps:get(search, M)),
                Val;
            error ->
                throw_invalid_url(Val)
        end
    end),

    ?H:class_getter(Cls, <<"origin">>, fun(This, _) ->
        maps:get(origin, get_url_state(This))
    end),

    ?H:class_getter(Cls, <<"protocol">>, fun(This, _) ->
        maps:get(protocol, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"protocol">>, fun(This, Args) ->
        Raw = string:lowercase(?H:to_bin(?H:arg(Args, 0, <<>>))),
        Proto = case binary:split(Raw, <<":">>) of
            [P | _] when byte_size(P) > 0 -> <<P/binary, ":">>;
            _ -> Raw
        end,
        case is_valid_scheme_with_colon(Proto) of
            true ->
                St = get_url_state(This),
                update_url_state(This, St#{protocol => Proto});
            false -> ok
        end,
        Proto
    end),

    ?H:class_getter(Cls, <<"username">>, fun(This, _) ->
        maps:get(username, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"username">>, fun(This, Args) ->
        Val = pct_encode_userinfo(?H:to_bin(?H:arg(Args, 0, <<>>))),
        St = get_url_state(This),
        update_url_state(This, St#{username => Val}),
        Val
    end),

    ?H:class_getter(Cls, <<"password">>, fun(This, _) ->
        maps:get(password, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"password">>, fun(This, Args) ->
        Val = pct_encode_userinfo(?H:to_bin(?H:arg(Args, 0, <<>>))),
        St = get_url_state(This),
        update_url_state(This, St#{password => Val}),
        Val
    end),

    ?H:class_getter(Cls, <<"host">>, fun(This, _) ->
        maps:get(host, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"host">>, fun(This, Args) ->
        Val = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        St = get_url_state(This),
        {HN, Port} = split_host_port(Val),
        update_url_state(This, St#{hostname => string:lowercase(HN), port => Port}),
        Val
    end),

    ?H:class_getter(Cls, <<"hostname">>, fun(This, _) ->
        maps:get(hostname, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"hostname">>, fun(This, Args) ->
        Val = string:lowercase(?H:to_bin(?H:arg(Args, 0, <<>>))),
        St = get_url_state(This),
        update_url_state(This, St#{hostname => Val}),
        Val
    end),

    ?H:class_getter(Cls, <<"port">>, fun(This, _) ->
        maps:get(port, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"port">>, fun(This, Args) ->
        Val = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        St = get_url_state(This),
        case normalize_port(Val) of
            {ok, P} -> update_url_state(This, St#{port => P});
            error -> ok
        end,
        Val
    end),

    ?H:class_getter(Cls, <<"pathname">>, fun(This, _) ->
        maps:get(pathname, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"pathname">>, fun(This, Args) ->
        Val = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        St = get_url_state(This),
        Proto = maps:get(protocol, St),
        Norm = case is_special_scheme(Proto) of
            true ->
                case Val of
                    <<"/", _/binary>> -> Val;
                    _ -> <<"/", Val/binary>>
                end;
            false -> Val
        end,
        update_url_state(This, St#{pathname => Norm}),
        Norm
    end),

    ?H:class_getter(Cls, <<"search">>, fun(This, _) ->
        maps:get(search, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"search">>, fun(This, Args) ->
        Val = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        Norm = case Val of
            <<>> -> <<>>;
            <<"?">> -> <<>>;
            <<"?", _/binary>> -> Val;
            _ -> <<"?", Val/binary>>
        end,
        St = get_url_state(This),
        update_url_state(This, St#{search => Norm}),
        sync_sp_from_url(This, Norm),
        Norm
    end),

    ?H:class_getter(Cls, <<"searchParams">>, fun(This, _) ->
        case ?H:obj_state_get(url_sp, This) of
            undefined ->
                Map = get_url_state(This),
                SP = ?H:construct(SearchParamsCtor, [maps:get(search, Map)]),
                case sunbeam_rt:is_local_ref(SP) of
                    true -> ok;
                    false -> erlang:put({usp_owner_local, SP}, This)
                end,
                ?H:obj_state_put(usp_owner_url, SP, This),
                ?H:obj_state_put(url_sp, This, SP),
                SP;
            Existing ->
                Existing
        end
    end),

    ?H:class_getter(Cls, <<"hash">>, fun(This, _) ->
        maps:get(hash, get_url_state(This))
    end),
    ?H:class_setter(Cls, <<"hash">>, fun(This, Args) ->
        Val = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        Norm = case Val of
            <<>> -> <<>>;
            <<"#">> -> <<>>;
            <<"#", _/binary>> -> Val;
            _ -> <<"#", Val/binary>>
        end,
        St = get_url_state(This),
        update_url_state(This, St#{hash => Norm}),
        Norm
    end),

    ?H:method(Cls, <<"toString">>, fun(This, _) ->
        maps:get(href, get_url_state(This))
    end),
    ?H:method(Cls, <<"toJSON">>, fun(This, _) ->
        maps:get(href, get_url_state(This))
    end),

    ?H:static_method(Cls, <<"canParse">>, fun(_This, Args) ->
        Input = ?H:arg(Args, 0),
        Base = ?H:arg(Args, 1),
        case Input of
            undefined -> false;
            _ ->
                InputBin = ?H:to_bin(Input),
                Res = case Base of
                    undefined -> parse_url_map_safe(InputBin);
                    _ -> resolve_url_map_safe(InputBin, ?H:to_bin(Base))
                end,
                case Res of
                    {ok, _} -> true;
                    error -> false
                end
        end
    end),

    ?H:static_method(Cls, <<"parse">>, fun(_This, Args) ->
        try
            ?H:construct(Cls, Args)
        catch
            _:_ -> null
        end
    end),

    Cls.

get_url_state({_, {lref, _, _}} = UrlObj) ->
    ?H:obj_state_get(url_state, UrlObj, empty_url_map());
get_url_state(UrlObj) ->
    case erlang:get({url_local, UrlObj}) of
        undefined ->
            ?H:obj_state_get(url_state, UrlObj, empty_url_map());
        Map ->
            Map
    end.

put_url_state({_, {lref, _, _}} = UrlObj, Map) ->
    ?H:obj_state_put(url_state, UrlObj, Map),
    ok;
put_url_state(UrlObj, Map) ->
    erlang:put({url_local, UrlObj}, Map),
    ?H:obj_state_put(url_state, UrlObj, Map),
    ok.

update_url_state(UrlObj, Map0) ->
    Map = rebuild_url_map(Map0),
    put_url_state(UrlObj, Map),
    Map.

sync_sp_from_url(UrlObj, SearchBin) ->
    case ?H:obj_state_get(url_sp, UrlObj) of
        undefined -> ok;
        SP ->
            Entries = parse_usp_string(SearchBin),
            put_usp_entries(SP, Entries)
    end.

sync_url_from_sp({_, {lref, _, _}} = SP, Entries) ->
    case ?H:obj_state_get(usp_owner_url, SP) of
        undefined -> ok;
        UrlObj -> do_sync_url_from_sp(UrlObj, Entries)
    end;
sync_url_from_sp(SP, Entries) ->
    case erlang:get({usp_owner_local, SP}) of
        none -> ok;
        undefined ->
            case ?H:obj_state_get(usp_owner_url, SP) of
                undefined ->
                    erlang:put({usp_owner_local, SP}, none),
                    ok;
                UrlObj ->
                    erlang:put({usp_owner_local, SP}, UrlObj),
                    do_sync_url_from_sp(UrlObj, Entries)
            end;
        UrlObj ->
            do_sync_url_from_sp(UrlObj, Entries)
    end.

do_sync_url_from_sp(UrlObj, Entries) ->
    Ser = serialize_usp(Entries),
    Search = case Ser of
        <<>> -> <<>>;
        _ -> <<"?", Ser/binary>>
    end,
    St = get_url_state(UrlObj),
    update_url_state(UrlObj, St#{search => Search}).

put_usp_entries({_, {lref, _, _}} = SP, Entries) ->
    ?H:obj_state_put(usp_entries, SP, Entries),
    ok;
put_usp_entries(SP, Entries) ->
    erlang:put({usp_local, SP}, Entries),
    ?H:obj_state_put(usp_entries, SP, Entries),
    ok.

throw_invalid_url(InputBin) ->
    Err = ?H:make_error(<<"TypeError">>, <<"Invalid URL: ", InputBin/binary>>),
    ?H:set(Err, <<"code">>, <<"ERR_INVALID_URL">>),
    ?H:set(Err, <<"input">>, InputBin),
    sunbeam_rt:throw_js(Err).

%%====================================================================
%% WHATWG URLSearchParams Class
%%====================================================================

url_search_params_ctor() ->
    case ?H:pt_get(ctor_url_search_params) of
        undefined ->
            Ctor = build_url_search_params_ctor(),
            ?H:pt_put(ctor_url_search_params, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

build_url_search_params_ctor() ->
    Cls = ?H:ctor(<<"URLSearchParams">>, fun(This, Args) ->
        Init = case Args of [] -> undefined; [A0 | _] -> A0 end,
        Entries = init_usp_entries(Init),
        put_usp_entries(This, Entries),
        case sunbeam_rt:is_local_ref(This) of
            true -> ok;
            false -> erlang:put({usp_owner_local, This}, none)
        end,
        This
    end, undefined),

    ?H:class_getter(Cls, <<"size">>, fun(This, _) ->
        length(assert_usp_this(This))
    end),

    ?H:method(Cls, <<"append">>, fun(This, Args) ->
        Entries0 = assert_usp_this(This),
        case Args of
            [K0, V0 | _] ->
                K = if is_binary(K0) -> K0; true -> ?H:to_bin(K0) end,
                V = if is_binary(V0) -> V0; true -> ?H:to_bin(V0) end,
                Entries = Entries0 ++ [{K, V}],
                put_usp_entries(This, Entries),
                sync_url_from_sp(This, Entries),
                undefined;
            _ ->
                assert_min_args(Args, 2, [<<"name">>, <<"value">>])
        end
    end),

    ?H:method(Cls, <<"delete">>, fun(This, Args) ->
        Entries0 = assert_usp_this(This),
        assert_min_args(Args, 1, [<<"name">>]),
        K = ?H:to_bin(lists:nth(1, Args)),
        HasVal = length(Args) >= 2 andalso lists:nth(2, Args) =/= undefined,
        ValFilter = case HasVal of
            true -> ?H:to_bin(lists:nth(2, Args));
            false -> undefined
        end,
        Entries = lists:filter(fun({EK, EV}) ->
            case HasVal of
                true -> not (EK =:= K andalso EV =:= ValFilter);
                false -> EK =/= K
            end
        end, Entries0),
        put_usp_entries(This, Entries),
        sync_url_from_sp(This, Entries),
        undefined
    end),

    ?H:method(Cls, <<"get">>, fun(This, Args) ->
        Entries = assert_usp_this(This),
        case Args of
            [K0 | _] ->
                K = if is_binary(K0) -> K0; true -> ?H:to_bin(K0) end,
                case lists:keyfind(K, 1, Entries) of
                    {_, V} -> V;
                    false -> null
                end;
            [] ->
                assert_min_args(Args, 1, [<<"name">>])
        end
    end),

    ?H:method(Cls, <<"getAll">>, fun(This, Args) ->
        Entries = assert_usp_this(This),
        assert_min_args(Args, 1, [<<"name">>]),
        K = ?H:to_bin(lists:nth(1, Args)),
        ?H:list_to_arr([V || {EK, V} <- Entries, EK =:= K])
    end),

    ?H:method(Cls, <<"has">>, fun(This, Args) ->
        Entries = assert_usp_this(This),
        assert_min_args(Args, 1, [<<"name">>]),
        K = ?H:to_bin(lists:nth(1, Args)),
        HasVal = length(Args) >= 2 andalso lists:nth(2, Args) =/= undefined,
        case HasVal of
            true ->
                V = ?H:to_bin(lists:nth(2, Args)),
                lists:any(fun({EK, EV}) -> EK =:= K andalso EV =:= V end, Entries);
            false ->
                lists:keymember(K, 1, Entries)
        end
    end),

    ?H:method(Cls, <<"set">>, fun(This, Args) ->
        Entries0 = assert_usp_this(This),
        assert_min_args(Args, 2, [<<"name">>, <<"value">>]),
        K = ?H:to_bin(lists:nth(1, Args)),
        V = ?H:to_bin(lists:nth(2, Args)),
        Entries = usp_set_entry(Entries0, K, V, false, []),
        put_usp_entries(This, Entries),
        sync_url_from_sp(This, Entries),
        undefined
    end),

    ?H:method(Cls, <<"sort">>, fun(This, _Args) ->
        Entries0 = assert_usp_this(This),
        %% Stable sort by key
        Indexed = lists:zip(Entries0, lists:seq(1, length(Entries0))),
        Sorted = lists:sort(fun({{K1, _}, I1}, {{K2, _}, I2}) ->
            case K1 =:= K2 of
                true -> I1 =< I2;
                false -> K1 < K2
            end
        end, Indexed),
        Entries = [E || {E, _} <- Sorted],
        put_usp_entries(This, Entries),
        sync_url_from_sp(This, Entries),
        undefined
    end),

    ?H:method(Cls, <<"toString">>, fun(This, _Args) ->
        serialize_usp(assert_usp_this(This))
    end),

    EntriesFn = fun(This, _Args) ->
        Entries = assert_usp_this(This),
        Items = [?H:list_to_arr([K, V]) || {K, V} <- Entries],
        make_js_iterator(Items)
    end,
    ?H:method(Cls, <<"entries">>, EntriesFn),
    ?H:method(Cls, ?SYM_ITERATOR, EntriesFn),

    ?H:method(Cls, <<"keys">>, fun(This, _Args) ->
        Entries = assert_usp_this(This),
        make_js_iterator([K || {K, _} <- Entries])
    end),

    ?H:method(Cls, <<"values">>, fun(This, _Args) ->
        Entries = assert_usp_this(This),
        make_js_iterator([V || {_, V} <- Entries])
    end),

    ?H:method(Cls, <<"forEach">>, fun(This, Args) ->
        Entries = assert_usp_this(This),
        Cb = ?H:arg(Args, 0),
        ThisArg = ?H:arg(Args, 1),
        lists:foreach(fun({K, V}) ->
            ?H:call(Cb, ThisArg, [V, K, This])
        end, Entries),
        undefined
    end),

    Cls.

assert_usp_this({_, {lref, _, _}} = This) ->
    case ?H:obj_state_get(usp_entries, This) of
        Entries when is_list(Entries) -> Entries;
        _ -> ?H:throw_type_error(<<"The \"this\" argument must be an instance of URLSearchParams">>)
    end;
assert_usp_this(This) ->
    case erlang:get({usp_local, This}) of
        Entries when is_list(Entries) ->
            Entries;
        _ ->
            case ?H:obj_state_get(usp_entries, This) of
                Entries when is_list(Entries) ->
                    Entries;
                _ ->
                    throw_invalid_this(<<"URLSearchParams">>)
            end
    end.

throw_invalid_this(TypeName) ->
    Err = ?H:make_error(<<"TypeError">>, <<"Value of \"this\" must be of type ", TypeName/binary>>),
    ?H:set(Err, <<"code">>, <<"ERR_INVALID_THIS">>),
    sunbeam_rt:throw_js(Err).

assert_min_args(Args, Min, _Names) when is_list(Args), length(Args) >= Min ->
    ok;
assert_min_args(_Args, _Min, [Name1]) ->
    Err = ?H:make_error(<<"TypeError">>, <<"The \"", Name1/binary, "\" argument must be specified">>),
    ?H:set(Err, <<"code">>, <<"ERR_MISSING_ARGS">>),
    sunbeam_rt:throw_js(Err);
assert_min_args(_Args, _Min, [Name1, Name2]) ->
    Err = ?H:make_error(<<"TypeError">>, <<"The \"", Name1/binary, "\" and \"", Name2/binary, "\" arguments must be specified">>),
    ?H:set(Err, <<"code">>, <<"ERR_MISSING_ARGS">>),
    sunbeam_rt:throw_js(Err).

usp_set_entry([], K, V, false, Acc) ->
    lists:reverse([{K, V} | Acc]);
usp_set_entry([], _K, _V, true, Acc) ->
    lists:reverse(Acc);
usp_set_entry([{K, _} | Rest], K, V, false, Acc) ->
    usp_set_entry(Rest, K, V, true, [{K, V} | Acc]);
usp_set_entry([{K, _} | Rest], K, V, true, Acc) ->
    usp_set_entry(Rest, K, V, true, Acc);
usp_set_entry([Other | Rest], K, V, Replaced, Acc) ->
    usp_set_entry(Rest, K, V, Replaced, [Other | Acc]).

init_usp_entries(undefined) -> [];
init_usp_entries(null) -> [];
init_usp_entries(Bin) when is_binary(Bin) ->
    parse_usp_string(Bin);
init_usp_entries({ts_arr, _} = Arr) ->
    Elems = ?H:arr_to_list(Arr),
    lists:map(fun(Pair) ->
        PList = ?H:arr_to_list(Pair),
        case PList of
            [K, V] -> {?H:to_bin(K), ?H:to_bin(V)};
            _ -> ?H:throw_type_error(<<"URLSearchParams tuple must have exactly two elements">>)
        end
    end, Elems);
init_usp_entries({ts_obj, _} = Obj) ->
    case ?H:obj_state_get(usp_entries, Obj) of
        Entries when is_list(Entries) ->
            Entries;
        undefined ->
            [{K, ?H:to_bin(?H:get(Obj, K))} || K <- ?H:obj_keys(Obj)]
    end;
init_usp_entries(Other) ->
    parse_usp_string(?H:to_bin(Other)).

parse_usp_string(<<>>) -> [];
parse_usp_string(<<"?", Rest/binary>>) -> parse_usp_string(Rest);
parse_usp_string(Str) ->
    case ?H:nif_loaded() of
        true ->
            sunbeam_nif:qs_parse(Str, <<"&">>, <<"=">>, 0);
        false ->
            Parts = binary:split(Str, <<"&">>, [global]),
            lists:filtermap(fun
                (<<>>) -> false;
                (Part) ->
                    {RawK, RawV} = case binary:split(Part, <<"=">>) of
                        [K, V] -> {K, V};
                        [K] -> {K, <<>>}
                    end,
                    {true, {sunbeam_node_querystring:unescape_bin(RawK),
                            sunbeam_node_querystring:unescape_bin(RawV)}}
            end, Parts)
    end.

serialize_usp(Entries) ->
    Parts = [<<(form_encode(K))/binary, "=", (form_encode(V))/binary>> || {K, V} <- Entries],
    iolist_to_binary(lists:join(<<"&">>, Parts)).

form_encode(Bin) ->
    form_encode_loop(Bin, <<>>).

form_encode_loop(<<>>, Acc) -> Acc;
form_encode_loop(<<$\s, Rest/binary>>, Acc) ->
    form_encode_loop(Rest, <<Acc/binary, $+>>);
form_encode_loop(<<C, Rest/binary>>, Acc) when
    (C >= $A andalso C =< $Z);
    (C >= $a andalso C =< $z);
    (C >= $0 andalso C =< $9);
    C =:= $-; C =:= $_; C =:= $.; C =:= $* ->
    form_encode_loop(Rest, <<Acc/binary, C>>);
form_encode_loop(<<C, Rest/binary>>, Acc) ->
    Hex = hex_byte(C),
    form_encode_loop(Rest, <<Acc/binary, $%, Hex/binary>>).

make_js_iterator(Items) ->
    IterObj = ?H:new_obj(),
    ?H:obj_state_put(usp_iter_state, IterObj, Items),
    NextFn = ?H:fn(fun(This, _) ->
        case ?H:obj_state_get(usp_iter_state, This) of
            [H | T] ->
                ?H:obj_state_put(usp_iter_state, This, T),
                ?H:new_obj([{<<"value">>, H}, {<<"done">>, false}]);
            [] ->
                ?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]);
            _ ->
                throw_invalid_this(<<"URLSearchParamsIterator">>)
        end
    end, <<"next">>, 0),
    ?H:set(IterObj, <<"next">>, NextFn),
    ?H:set(IterObj, ?SYM_ITERATOR, ?H:fn(fun(Self, _) -> Self end, <<"[Symbol.iterator]">>, 0)),
    IterObj.

%%====================================================================
%% Core URL Parser & Base Resolver
%%====================================================================

parse_url_map(UrlBin) when is_binary(UrlBin) ->
    case parse_url_map_safe(UrlBin) of
        {ok, Map} -> Map;
        error -> throw_invalid_url(UrlBin)
    end;
parse_url_map(Other) ->
    parse_url_map(?H:to_bin(Other)).

parse_url_map_safe(RawBin) ->
    case ?H:nif_loaded() of
        true ->
            case sunbeam_nif:url_parse_fast(RawBin) of
                Map when is_map(Map) ->
                    {ok, Map};
                error ->
                    parse_url_map_safe_erl(RawBin)
            end;
        false ->
            parse_url_map_safe_erl(RawBin)
    end.

parse_url_map_safe_erl(RawBin) ->
    Trimmed = strip_ctrl_and_trim(RawBin),
    case extract_scheme(Trimmed) of
        {ok, SchemeLower, AfterScheme} ->
            Proto = <<SchemeLower/binary, ":">>,
            parse_with_scheme(Proto, AfterScheme);
        none ->
            error
    end.

resolve_url_map_safe(InputBin, BaseBin) ->
    case parse_url_map_safe(BaseBin) of
        error -> error;
        {ok, BaseMap} ->
            Trimmed = strip_ctrl_and_trim(InputBin),
            case Trimmed of
                <<>> -> {ok, BaseMap};
                _ ->
                    case extract_scheme(Trimmed) of
                        {ok, SchemeLower, AfterScheme} ->
                            Proto = <<SchemeLower/binary, ":">>,
                            %% Same special scheme without // is relative to base
                            case is_special_scheme(Proto) andalso
                                 Proto =:= maps:get(protocol, BaseMap) andalso
                                 not has_double_slash(AfterScheme) of
                                true ->
                                    resolve_relative_path(AfterScheme, BaseMap);
                                false ->
                                    parse_with_scheme(Proto, AfterScheme)
                            end;
                        none ->
                            resolve_relative_path(Trimmed, BaseMap)
                    end
            end
    end.

resolve_relative_path(<<"//", Rest/binary>>, BaseMap) ->
    Proto = maps:get(protocol, BaseMap),
    parse_authority_and_rest(Proto, Rest);
resolve_relative_path(<<"#", _/binary>> = Hash, BaseMap) ->
    {ok, rebuild_url_map(BaseMap#{hash => Hash})};
resolve_relative_path(<<"?", _/binary>> = QAndHash, BaseMap) ->
    {Search, Hash} = split_search_hash(QAndHash),
    {ok, rebuild_url_map(BaseMap#{search => Search, hash => Hash})};
resolve_relative_path(<<"/", _/binary>> = PathQHash, BaseMap) ->
    {RawPath, Search, Hash} = split_path_search_hash(PathQHash),
    NormPath = normalize_dot_segments(RawPath),
    {ok, rebuild_url_map(BaseMap#{pathname => NormPath, search => Search, hash => Hash})};
resolve_relative_path(RelPathQHash, BaseMap) ->
    {RelPath, Search, Hash} = split_path_search_hash(RelPathQHash),
    BasePath = maps:get(pathname, BaseMap),
    Merged = merge_paths(BasePath, RelPath),
    NormPath = normalize_dot_segments(Merged),
    {ok, rebuild_url_map(BaseMap#{pathname => NormPath, search => Search, hash => Hash})}.

parse_with_scheme(Proto, <<"//", Rest/binary>>) ->
    parse_authority_and_rest(Proto, Rest);
parse_with_scheme(Proto, Rest) ->
    case is_special_scheme(Proto) of
        true ->
            %% Tolerate single/no slash for file: or special schemes
            Cleaned = strip_leading_slashes(Rest),
            case Proto of
                <<"file:">> ->
                    {RawPath, Search, Hash} = split_path_search_hash(<<"/", Cleaned/binary>>),
                    NormPath = normalize_dot_segments(RawPath),
                    {ok, rebuild_url_map(#{
                        protocol => Proto,
                        username => <<>>,
                        password => <<>>,
                        hostname => <<>>,
                        port => <<>>,
                        pathname => NormPath,
                        search => Search,
                        hash => Hash,
                        has_authority => true
                    })};
                _ ->
                    parse_authority_and_rest(Proto, Cleaned)
            end;
        false ->
            %% Opaque path URL (mailto:, data:, urn:, etc.)
            {Path, Search, Hash} = split_path_search_hash(Rest),
            {ok, rebuild_url_map(#{
                protocol => Proto,
                username => <<>>,
                password => <<>>,
                hostname => <<>>,
                port => <<>>,
                pathname => Path,
                search => Search,
                hash => Hash,
                has_authority => false
            })}
    end.

parse_authority_and_rest(Proto, Rest) ->
    {AuthBin, PathQHash} = split_authority(Rest),
    {User, Pass, HostPort} = split_userinfo(AuthBin),
    {RawHost, RawPort} = split_host_port(HostPort),
    HostLower = string:lowercase(RawHost),
    case is_special_scheme(Proto) andalso Proto =/= <<"file:">> andalso HostLower =:= <<>> of
        true -> error;
        false ->
            case normalize_port(RawPort) of
                error -> error;
                {ok, Port} ->
                    {RawPath0, Search, Hash} = split_path_search_hash(PathQHash),
                    RawPath = case {RawPath0, is_special_scheme(Proto)} of
                        {<<>>, true} -> <<"/">>;
                        _ -> RawPath0
                    end,
                    NormPath = case RawPath of
                        <<>> -> <<>>;
                        _ -> normalize_dot_segments(RawPath)
                    end,
                    {ok, rebuild_url_map(#{
                        protocol => Proto,
                        username => pct_encode_userinfo(User),
                        password => pct_encode_userinfo(Pass),
                        hostname => HostLower,
                        port => Port,
                        pathname => NormPath,
                        search => Search,
                        hash => Hash,
                        has_authority => true
                    })}
            end
    end.

rebuild_url_map(Map) ->
    Proto = maps:get(protocol, Map, <<>>),
    User = maps:get(username, Map, <<>>),
    Pass = maps:get(password, Map, <<>>),
    Hostname = maps:get(hostname, Map, <<>>),
    RawPort = maps:get(port, Map, <<>>),
    Port = strip_default_port(Proto, RawPort),
    Host = case Port of
        <<>> -> Hostname;
        _ -> <<Hostname/binary, ":", Port/binary>>
    end,
    Origin = case Proto of
        <<"http:">> -> <<Proto/binary, "//", Host/binary>>;
        <<"https:">> -> <<Proto/binary, "//", Host/binary>>;
        <<"ws:">> -> <<Proto/binary, "//", Host/binary>>;
        <<"wss:">> -> <<Proto/binary, "//", Host/binary>>;
        <<"ftp:">> -> <<Proto/binary, "//", Host/binary>>;
        _ -> <<"null">>
    end,
    Pathname = maps:get(pathname, Map, <<>>),
    Search = maps:get(search, Map, <<>>),
    Hash = maps:get(hash, Map, <<>>),
    HasAuth = maps:get(has_authority, Map, is_special_scheme(Proto) orelse Host =/= <<>>),
    UserInfo = case {User, Pass} of
        {<<>>, <<>>} -> <<>>;
        {U, <<>>} -> <<U/binary, "@">>;
        {U, P} -> <<U/binary, ":", P/binary, "@">>
    end,
    AuthPart = case HasAuth of
        true -> <<"//", UserInfo/binary, Host/binary>>;
        false -> <<>>
    end,
    Href = <<Proto/binary, AuthPart/binary, Pathname/binary, Search/binary, Hash/binary>>,
    #{
        protocol => Proto,
        username => User,
        password => Pass,
        hostname => Hostname,
        port => Port,
        host => Host,
        origin => Origin,
        pathname => Pathname,
        search => Search,
        hash => Hash,
        href => Href,
        has_authority => HasAuth
    }.

empty_url_map() ->
    #{
        protocol => <<>>,
        username => <<>>,
        password => <<>>,
        hostname => <<>>,
        port => <<>>,
        host => <<>>,
        origin => <<"null">>,
        pathname => <<>>,
        search => <<>>,
        hash => <<>>,
        href => <<>>,
        has_authority => false
    }.

%%====================================================================
%% URL Parsing Helpers
%%====================================================================

strip_ctrl_and_trim(Bin) ->
    Clean = <<<<C>> || <<C>> <= Bin, C =/= $\t, C =/= $\r, C =/= $\n>>,
    string:trim(Clean).

extract_scheme(<<C, Rest/binary>>) when (C >= $a andalso C =< $z); (C >= $A andalso C =< $Z) ->
    extract_scheme_loop(Rest, <<C>>);
extract_scheme(_) ->
    none.

extract_scheme_loop(<<$:, Rest/binary>>, Acc) ->
    {ok, string:lowercase(Acc), Rest};
extract_scheme_loop(<<C, Rest/binary>>, Acc) when
    (C >= $a andalso C =< $z);
    (C >= $A andalso C =< $Z);
    (C >= $0 andalso C =< $9);
    C =:= $+; C =:= $-; C =:= $. ->
    extract_scheme_loop(Rest, <<Acc/binary, C>>);
extract_scheme_loop(_, _) ->
    none.

is_valid_scheme_with_colon(Bin) ->
    case extract_scheme(Bin) of
        {ok, _, <<>>} -> true;
        _ -> false
    end.

is_special_scheme(<<"http:">>) -> true;
is_special_scheme(<<"https:">>) -> true;
is_special_scheme(<<"ws:">>) -> true;
is_special_scheme(<<"wss:">>) -> true;
is_special_scheme(<<"ftp:">>) -> true;
is_special_scheme(<<"file:">>) -> true;
is_special_scheme(_) -> false.

has_double_slash(<<"//", _/binary>>) -> true;
has_double_slash(_) -> false.

strip_leading_slashes(<<"/", Rest/binary>>) -> strip_leading_slashes(Rest);
strip_leading_slashes(Bin) -> Bin.

split_authority(Bin) ->
    split_authority_loop(Bin, 0).

split_authority_loop(Bin, Pos) when Pos >= byte_size(Bin) ->
    {Bin, <<>>};
split_authority_loop(Bin, Pos) ->
    C = binary:at(Bin, Pos),
    case C of
        $/ -> {binary:part(Bin, 0, Pos), binary:part(Bin, Pos, byte_size(Bin) - Pos)};
        $? -> {binary:part(Bin, 0, Pos), binary:part(Bin, Pos, byte_size(Bin) - Pos)};
        $# -> {binary:part(Bin, 0, Pos), binary:part(Bin, Pos, byte_size(Bin) - Pos)};
        _ -> split_authority_loop(Bin, Pos + 1)
    end.

split_userinfo(AuthBin) ->
    %% Find last '@'
    case last_index_of(AuthBin, $@) of
        none -> {<<>>, <<>>, AuthBin};
        Idx ->
            UI = binary:part(AuthBin, 0, Idx),
            HostPort = binary:part(AuthBin, Idx + 1, byte_size(AuthBin) - Idx - 1),
            case binary:split(UI, <<":">>) of
                [U, P] -> {U, P, HostPort};
                [U] -> {U, <<>>, HostPort}
            end
    end.

split_host_port(<<"[", _/binary>> = Bin) ->
    case binary:match(Bin, <<"]">>) of
        {Pos, 1} ->
            Host = binary:part(Bin, 0, Pos + 1),
            Rest = binary:part(Bin, Pos + 1, byte_size(Bin) - Pos - 1),
            case Rest of
                <<":", Port/binary>> -> {Host, Port};
                _ -> {Host, <<>>}
            end;
        nomatch ->
            {Bin, <<>>}
    end;
split_host_port(Bin) ->
    case binary:split(Bin, <<":">>) of
        [H, P] -> {H, P};
        [H] -> {H, <<>>}
    end.

normalize_port(<<>>) -> {ok, <<>>};
normalize_port(Bin) ->
    case all_digits(Bin) of
        false -> error;
        true ->
            N = binary_to_integer(Bin),
            if
                N >= 0, N =< 65535 -> {ok, integer_to_binary(N)};
                true -> error
            end
    end.

all_digits(<<>>) -> true;
all_digits(<<C, Rest/binary>>) when C >= $0, C =< $9 -> all_digits(Rest);
all_digits(_) -> false.

strip_default_port(<<"http:">>, <<"80">>) -> <<>>;
strip_default_port(<<"https:">>, <<"443">>) -> <<>>;
strip_default_port(<<"ws:">>, <<"80">>) -> <<>>;
strip_default_port(<<"wss:">>, <<"443">>) -> <<>>;
strip_default_port(<<"ftp:">>, <<"21">>) -> <<>>;
strip_default_port(_, Port) -> Port.

split_path_search_hash(Bin) ->
    {BeforeHash, Hash} = case binary:split(Bin, <<"#">>) of
        [BH, H] -> {BH, <<"#", H/binary>>};
        [BH] -> {BH, <<>>}
    end,
    {Path, Search} = case binary:split(BeforeHash, <<"?">>) of
        [P, <<>>] -> {P, <<>>};
        [P, Q] -> {P, <<"?", Q/binary>>};
        [P] -> {P, <<>>}
    end,
    {Path, Search, Hash}.

split_search_hash(Bin) ->
    case binary:split(Bin, <<"#">>) of
        [<<"?">>, H] -> {<<>>, <<"#", H/binary>>};
        [S, H] -> {S, <<"#", H/binary>>};
        [<<"?">>] -> {<<>>, <<>>};
        [S] -> {S, <<>>}
    end.

merge_paths(BasePath, RelPath) ->
    case last_index_of(BasePath, $/) of
        none -> <<"/", RelPath/binary>>;
        Idx ->
            Prefix = binary:part(BasePath, 0, Idx + 1),
            <<Prefix/binary, RelPath/binary>>
    end.

normalize_dot_segments(Path) ->
    HasLeadSlash = case Path of <<"/", _/binary>> -> true; _ -> false end,
    Segs = binary:split(Path, <<"/">>, [global]),
    Out = norm_segs(Segs, []),
    Joined = iolist_to_binary(lists:join(<<"/">>, Out)),
    case {HasLeadSlash, Joined} of
        {true, <<"/", _/binary>>} -> Joined;
        {true, _} -> <<"/", Joined/binary>>;
        {false, _} -> Joined
    end.

norm_segs([], Acc) ->
    lists:reverse(Acc);
norm_segs([<<".">>], Acc) ->
    lists:reverse([<<>> | Acc]);
norm_segs([<<".">> | Rest], Acc) ->
    norm_segs(Rest, Acc);
norm_segs([<<"..">>], Acc) ->
    Acc2 = pop_seg(Acc),
    lists:reverse([<<>> | Acc2]);
norm_segs([<<"..">> | Rest], Acc) ->
    norm_segs(Rest, pop_seg(Acc));
norm_segs([<<>> | Rest], []) ->
    norm_segs(Rest, []);
norm_segs([Seg | Rest], Acc) ->
    norm_segs(Rest, [Seg | Acc]).

pop_seg([]) -> [];
pop_seg([_ | T]) -> T.

last_index_of(Bin, Byte) ->
    last_index_of(Bin, Byte, byte_size(Bin) - 1).

last_index_of(_Bin, _Byte, Pos) when Pos < 0 -> none;
last_index_of(Bin, Byte, Pos) ->
    case binary:at(Bin, Pos) of
        Byte -> Pos;
        _ -> last_index_of(Bin, Byte, Pos - 1)
    end.

pct_encode_userinfo(Bin) ->
    pct_encode_userinfo_loop(Bin, <<>>).

pct_encode_userinfo_loop(<<>>, Acc) -> Acc;
pct_encode_userinfo_loop(<<C, Rest/binary>>, Acc) when
    C =:= $ ; C =:= $"; C =:= $#; C =:= $<; C =:= $>; C =:= $?;
    C =:= $`; C =:= ${; C =:= $}; C =:= $/; C =:= $:; C =:= $;;
    C =:= $=; C =:= $@; C =:= $[; C =:= $\\; C =:= $]; C =:= $^; C =:= $|;
    C < 32; C > 126 ->
    Hex = hex_byte(C),
    pct_encode_userinfo_loop(Rest, <<Acc/binary, $%, Hex/binary>>);
pct_encode_userinfo_loop(<<C, Rest/binary>>, Acc) ->
    pct_encode_userinfo_loop(Rest, <<Acc/binary, C>>).

pct_encode_path(Bin) ->
    pct_encode_path_loop(Bin, <<>>).

pct_encode_path_loop(<<>>, Acc) -> Acc;
pct_encode_path_loop(<<C, Rest/binary>>, Acc) when
    C =:= $ ; C =:= $#; C =:= $?; C =:= $%; C =:= $\t; C =:= $\n; C =:= $\r; C > 126 ->
    Hex = hex_byte(C),
    pct_encode_path_loop(Rest, <<Acc/binary, $%, Hex/binary>>);
pct_encode_path_loop(<<C, Rest/binary>>, Acc) ->
    pct_encode_path_loop(Rest, <<Acc/binary, C>>).

pct_decode(Bin) ->
    pct_decode_loop(Bin, <<>>).

pct_decode_loop(<<>>, Acc) -> Acc;
pct_decode_loop(<<$%, H1, H2, Rest/binary>>, Acc) ->
    case {from_hex(H1), from_hex(H2)} of
        {{ok, V1}, {ok, V2}} ->
            pct_decode_loop(Rest, <<Acc/binary, ((V1 bsl 4) bor V2)>>);
        _ ->
            pct_decode_loop(<<H1, H2, Rest/binary>>, <<Acc/binary, $%>>)
    end;
pct_decode_loop(<<C, Rest/binary>>, Acc) ->
    pct_decode_loop(Rest, <<Acc/binary, C>>).

hex_byte(B) ->
    <<(hex_nibble((B bsr 4) band 16#0F)), (hex_nibble(B band 16#0F))>>.

hex_nibble(N) when N < 10 -> $0 + N;
hex_nibble(N) -> $A + N - 10.

from_hex(C) when C >= $0, C =< $9 -> {ok, C - $0};
from_hex(C) when C >= $a, C =< $f -> {ok, C - $a + 10};
from_hex(C) when C >= $A, C =< $F -> {ok, C - $A + 10};
from_hex(_) -> error.

%%====================================================================
%% fileURLToPath, pathToFileURL, Legacy parse/format/resolve, Domain, HttpOptions
%%====================================================================

fn_file_url_to_path(_This, Args) ->
    Input = ?H:arg(Args, 0),
    UrlBin = case Input of
        B when is_binary(B) -> B;
        {ts_obj, _} -> ?H:to_bin(?H:get(Input, <<"href">>, <<>>));
        _ -> ?H:throw_type_error(<<"The \"path\" argument must be of type string or an instance of URL">>)
    end,
    Map = parse_url_map(UrlBin),
    case maps:get(protocol, Map) of
        <<"file:">> ->
            pct_decode(maps:get(pathname, Map));
        _ ->
            ?H:throw_type_error(<<"The URL must be of scheme file">>)
    end.

fn_path_to_file_url(Args, UrlCtor) ->
    PathBin = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    AbsPath = case PathBin of
        <<"/", _/binary>> -> PathBin;
        _ ->
            {ok, Cwd} = file:get_cwd(),
            CwdBin = unicode:characters_to_binary(Cwd, utf8),
            normalize_dot_segments(<<CwdBin/binary, "/", PathBin/binary>>)
    end,
    Encoded = pct_encode_path(AbsPath),
    ?H:construct(UrlCtor, [<<"file://", Encoded/binary>>]).

fn_legacy_parse(_This, Args, LegacyUrlCtor) ->
    UrlStr = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    ParseQuery = ?H:to_bool(?H:arg(Args, 1, false)),
    Map = case parse_url_map_safe(UrlStr) of
        {ok, M} -> M;
        error ->
            %% Relative / partial URL fallback
            {Path0, Search0, Hash0} = split_path_search_hash(UrlStr),
            #{
                protocol => null,
                username => <<>>,
                password => <<>>,
                hostname => null,
                port => null,
                host => null,
                pathname => Path0,
                search => Search0,
                hash => Hash0,
                href => UrlStr,
                has_authority => false
            }
    end,
    Proto = maps:get(protocol, Map),
    Search = maps:get(search, Map),
    Hash = maps:get(hash, Map),
    Pathname = maps:get(pathname, Map),
    Path = case Search of
        <<>> -> Pathname;
        _ -> <<Pathname/binary, Search/binary>>
    end,
    RawQuery = case Search of
        <<"?", Q/binary>> -> Q;
        _ -> <<>>
    end,
    Query = case ParseQuery of
        true -> sunbeam_node_querystring:parse_qs(RawQuery, <<"&">>, <<"=">>, undefined);
        false ->
            case Search of
                <<>> -> null;
                _ -> RawQuery
            end
    end,
    Auth = case {maps:get(username, Map), maps:get(password, Map)} of
        {<<>>, <<>>} -> null;
        {U, <<>>} -> U;
        {U, P} -> <<U/binary, ":", P/binary>>
    end,
    PortVal = case maps:get(port, Map) of
        <<>> -> null;
        P0 -> P0
    end,
    SearchVal = case Search of <<>> -> null; S0 -> S0 end,
    HashVal = case Hash of <<>> -> null; H0 -> H0 end,
    SlashesVal = case maps:get(has_authority, Map, false) of
        true -> true;
        false -> null
    end,
    Obj = ?H:construct(LegacyUrlCtor, []),
    ?H:set(Obj, <<"protocol">>, Proto),
    ?H:set(Obj, <<"slashes">>, SlashesVal),
    ?H:set(Obj, <<"auth">>, Auth),
    ?H:set(Obj, <<"host">>, maps:get(host, Map)),
    ?H:set(Obj, <<"port">>, PortVal),
    ?H:set(Obj, <<"hostname">>, maps:get(hostname, Map)),
    ?H:set(Obj, <<"hash">>, HashVal),
    ?H:set(Obj, <<"search">>, SearchVal),
    ?H:set(Obj, <<"query">>, Query),
    ?H:set(Obj, <<"pathname">>, Pathname),
    ?H:set(Obj, <<"path">>, Path),
    ?H:set(Obj, <<"href">>, maps:get(href, Map)),
    Obj.

fn_legacy_format(_This, Args) ->
    Arg = ?H:arg(Args, 0),
    case Arg of
        B when is_binary(B) -> B;
        {ts_obj, _} ->
            case ?H:obj_state_get(url_state, Arg) of
                Map when is_map(Map) ->
                    maps:get(href, Map);
                undefined ->
                    format_url_object(Arg)
            end;
        _ -> <<>>
    end.

format_url_object(Obj) ->
    Proto0 = opt_bin(?H:get(Obj, <<"protocol">>)),
    Proto = case Proto0 of
        <<>> -> <<>>;
        _ ->
            case binary:last(Proto0) of
                $: -> Proto0;
                _ -> <<Proto0/binary, ":">>
            end
    end,
    Slashes = ?H:to_bool(?H:get(Obj, <<"slashes">>, false)) orelse is_special_scheme(Proto),
    Auth = opt_bin(?H:get(Obj, <<"auth">>)),
    Host0 = opt_bin(?H:get(Obj, <<"host">>)),
    Host = case Host0 of
        <<>> ->
            HN = opt_bin(?H:get(Obj, <<"hostname">>)),
            Port = opt_bin(?H:get(Obj, <<"port">>)),
            case {HN, Port} of
                {<<>>, _} -> <<>>;
                {_, <<>>} -> HN;
                _ -> <<HN/binary, ":", Port/binary>>
            end;
        _ -> Host0
    end,
    Pathname = opt_bin(?H:get(Obj, <<"pathname">>)),
    Search0 = opt_bin(?H:get(Obj, <<"search">>)),
    Search = case Search0 of
        <<>> ->
            case ?H:get(Obj, <<"query">>) of
                Q when is_binary(Q), byte_size(Q) > 0 -> <<"?", Q/binary>>;
                {ts_obj, _} = QObj ->
                    QS = sunbeam_node_querystring:stringify_qs(QObj, <<"&">>, <<"=">>, undefined),
                    case QS of <<>> -> <<>>; _ -> <<"?", QS/binary>> end;
                _ -> <<>>
            end;
        <<"?", _/binary>> -> Search0;
        _ -> <<"?", Search0/binary>>
    end,
    Hash0 = opt_bin(?H:get(Obj, <<"hash">>)),
    Hash = case Hash0 of
        <<>> -> <<>>;
        <<"#", _/binary>> -> Hash0;
        _ -> <<"#", Hash0/binary>>
    end,
    AuthPart = case Slashes orelse Host =/= <<>> of
        true ->
            UPrefix = case Auth of <<>> -> <<>>; _ -> <<Auth/binary, "@">> end,
            <<"//", UPrefix/binary, Host/binary>>;
        false -> <<>>
    end,
    <<Proto/binary, AuthPart/binary, Pathname/binary, Search/binary, Hash/binary>>.

opt_bin(undefined) -> <<>>;
opt_bin(null) -> <<>>;
opt_bin(V) -> ?H:to_bin(V).

fn_legacy_resolve(_This, Args) ->
    From = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    To = ?H:to_bin(?H:arg(Args, 1, <<>>)),
    case resolve_url_map_safe(To, From) of
        {ok, Map} -> maps:get(href, Map);
        error ->
            %% Fallback relative path resolution
            normalize_dot_segments(merge_paths(From, To))
    end.

fn_domain_to_ascii(_This, Args) ->
    Domain = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Labels = binary:split(Domain, <<".">>, [global]),
    Out = [label_to_ascii(L) || L <- Labels],
    iolist_to_binary(lists:join(<<".">>, Out)).

fn_domain_to_unicode(_This, Args) ->
    Domain = ?H:to_bin(?H:arg(Args, 0, <<>>)),
    Labels = binary:split(Domain, <<".">>, [global]),
    Out = [label_to_unicode(L) || L <- Labels],
    iolist_to_binary(lists:join(<<".">>, Out)).

label_to_ascii(Label) ->
    case is_all_ascii(Label) of
        true -> string:lowercase(Label);
        false ->
            Lower = string:lowercase(Label),
            Encoded = punycode_encode(Lower),
            <<"xn--", Encoded/binary>>
    end.

label_to_unicode(<<"xn--", Encoded/binary>>) ->
    punycode_decode(Encoded);
label_to_unicode(<<"XN--", Encoded/binary>>) ->
    punycode_decode(string:lowercase(Encoded));
label_to_unicode(Label) ->
    Label.

is_all_ascii(<<>>) -> true;
is_all_ascii(<<C, Rest/binary>>) when C < 128 -> is_all_ascii(Rest);
is_all_ascii(_) -> false.

%% Minimal RFC 3492 Punycode encode/decode for IDNA
punycode_encode(Bin) ->
    CPs = unicode:characters_to_list(Bin, utf8),
    Basic = [C || C <- CPs, C < 128],
    B = length(Basic),
    Out0 = case B of
        0 -> [];
        _ -> Basic ++ [$-]
    end,
    Out = puny_enc_loop(CPs, length(CPs), B, 128, 0, 72, Out0),
    list_to_binary(Out).

puny_enc_loop(_CPs, Total, H, _N, _Delta, _Bias, Acc) when H >= Total ->
    Acc;
puny_enc_loop(CPs, Total, H, N, Delta0, Bias, Acc) ->
    M = lists:min([C || C <- CPs, C >= N]),
    Delta1 = Delta0 + (M - N) * (H + 1),
    {H2, Delta2, Bias2, Acc2} = lists:foldl(fun(C, {HA, DA, BA, OutA}) ->
        if
            C < M -> {HA, DA + 1, BA, OutA};
            C =:= M ->
                Digits = encode_varint(DA, BA, 36, []),
                NewBias = adapt_bias(DA, HA + 1, HA =:= length([X || X <- CPs, X < 128])),
                {HA + 1, 0, NewBias, OutA ++ Digits};
            true -> {HA, DA, BA, OutA}
        end
    end, {H, Delta1, Bias, Acc}, CPs),
    puny_enc_loop(CPs, Total, H2, M + 1, Delta2 + 1, Bias2, Acc2).

encode_varint(Q, Bias, K, Acc) ->
    T = clamp_threshold(K - Bias),
    if
        Q < T -> lists:reverse([puny_digit(Q) | Acc]);
        true ->
            D = T + ((Q - T) rem (36 - T)),
            NextQ = (Q - T) div (36 - T),
            encode_varint(NextQ, Bias, K + 36, [puny_digit(D) | Acc])
    end.

punycode_decode(Bin) ->
    Str = binary_to_list(Bin),
    {Basic, Rest} = case string:split(Str, "-", trailing) of
        [B, R] -> {B, R};
        [R] -> {[], R}
    end,
    CPs = puny_dec_loop(Rest, Basic, 128, 0, 72),
    case unicode:characters_to_binary(CPs, utf8) of
        Res when is_binary(Res) -> Res;
        _ -> Bin
    end.

puny_dec_loop([], Out, _N, _I, _Bias) -> Out;
puny_dec_loop(Input, Out, N, I0, Bias) ->
    {Delta, Rest} = decode_varint(Input, 1, 36, Bias, 0),
    I1 = I0 + Delta,
    Len = length(Out) + 1,
    NewBias = adapt_bias(I1 - I0, Len, I0 =:= 0),
    N2 = N + (I1 div Len),
    Pos = I1 rem Len,
    {Left, Right} = lists:split(Pos, Out),
    puny_dec_loop(Rest, Left ++ [N2 | Right], N2, Pos + 1, NewBias).

decode_varint([], _W, _K, _Bias, Acc) -> {Acc, []};
decode_varint([C | Rest], W, K, Bias, Acc) ->
    Digit = puny_val(C),
    Acc2 = Acc + Digit * W,
    T = clamp_threshold(K - Bias),
    if
        Digit < T -> {Acc2, Rest};
        true -> decode_varint(Rest, W * (36 - T), K + 36, Bias, Acc2)
    end.

clamp_threshold(X) when X < 1 -> 1;
clamp_threshold(X) when X > 26 -> 26;
clamp_threshold(X) -> X.

puny_digit(D) when D < 26 -> $a + D;
puny_digit(D) -> $0 + (D - 26).

puny_val(C) when C >= $a, C =< $z -> C - $a;
puny_val(C) when C >= $A, C =< $Z -> C - $A;
puny_val(C) when C >= $0, C =< $9 -> C - $0 + 26;
puny_val(_) -> 0.

adapt_bias(Delta0, NumPoints, FirstTime) ->
    D1 = case FirstTime of true -> Delta0 div 700; false -> Delta0 div 2 end,
    D2 = D1 + (D1 div NumPoints),
    adapt_loop(D2, 0).

adapt_loop(D, K) when D > 455 ->
    adapt_loop(D div 35, K + 36);
adapt_loop(D, K) ->
    K + ((36 * D) div (D + 38)).

fn_url_to_http_options(_This, Args) ->
    UrlObj = ?H:arg(Args, 0),
    case UrlObj =/= null andalso sunbeam_js:typeof(UrlObj) =:= <<"object">> of
        false ->
            Received = format_invalid_arg_received(UrlObj),
            Err = ?H:make_error(<<"TypeError">>, <<"The \"url\" argument must be of type object. Received ", Received/binary>>),
            ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_TYPE">>),
            sunbeam_rt:throw_js(Err);
        true ->
            Protocol = ?H:get(UrlObj, <<"protocol">>),
            Hostname0 = ?H:get(UrlObj, <<"hostname">>),
            Hostname = case Hostname0 of
                <<"[", Rest/binary>> when byte_size(Rest) > 0 ->
                    case binary:last(Rest) of
                        $] -> binary:part(Rest, 0, byte_size(Rest) - 1);
                        _ -> Hostname0
                    end;
                _ -> Hostname0
            end,
            Hash = ?H:get(UrlObj, <<"hash">>),
            Search = ?H:get(UrlObj, <<"search">>),
            Pathname = ?H:get(UrlObj, <<"pathname">>),
            Href = ?H:get(UrlObj, <<"href">>),
            PathnameBin = case ?H:to_bool(Pathname) of
                true -> ?H:to_bin(Pathname);
                false -> <<>>
            end,
            SearchBin = case ?H:to_bool(Search) of
                true -> ?H:to_bin(Search);
                false -> <<>>
            end,
            Path = <<PathnameBin/binary, SearchBin/binary>>,
            Opts = ?H:new_obj([
                {<<"protocol">>, Protocol},
                {<<"hostname">>, Hostname},
                {<<"hash">>, Hash},
                {<<"search">>, Search},
                {<<"pathname">>, Pathname},
                {<<"path">>, Path},
                {<<"href">>, Href}
            ]),
            Port = ?H:get(UrlObj, <<"port">>),
            case Port of
                <<>> -> ok;
                _ -> ?H:set(Opts, <<"port">>, sunbeam_js:to_number(Port))
            end,
            Username = ?H:get(UrlObj, <<"username">>),
            Password = ?H:get(UrlObj, <<"password">>),
            case ?H:to_bool(Username) orelse ?H:to_bool(Password) of
                false -> ok;
                true ->
                    UBin = case ?H:is_nullish(Username) of true -> <<>>; false -> pct_decode(?H:to_bin(Username)) end,
                    PBin = case ?H:is_nullish(Password) of true -> <<>>; false -> pct_decode(?H:to_bin(Password)) end,
                    ?H:set(Opts, <<"auth">>, <<UBin/binary, ":", PBin/binary>>)
            end,
            Opts
    end.

format_invalid_arg_received(undefined) -> <<"undefined">>;
format_invalid_arg_received(null) -> <<"null">>;
format_invalid_arg_received(B) when is_binary(B) -> <<"type string ('", B/binary, "')">>;
format_invalid_arg_received(Val) ->
    T = sunbeam_js:typeof(Val),
    <<"type ", T/binary>>.
