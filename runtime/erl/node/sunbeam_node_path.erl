%%%-------------------------------------------------------------------
%%% @doc Node.js `path`, `path/posix`, and `path/win32` stdlib module.
%%% Pure Erlang implementation matching Node.js POSIX & Win32 semantics.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_path).

-export([
    exports/0,
    posix_exports/0,
    win32_exports/0,
    %% Internal Erlang helpers reusable by fs / other modules
    posix_normalize/1,
    posix_join/1,
    posix_resolve/1,
    posix_dirname/1,
    posix_basename/1
]).

-define(H, sunbeam_node_helpers).

%%====================================================================
%% Module Exports
%%====================================================================

exports() ->
    case ?H:state_get(mod_path) of
        undefined ->
            Posix = posix_exports(),
            Win32 = win32_exports(),
            Mod = case os:type() of
                {win32, _} -> Win32;
                _ -> Posix
            end,
            ?H:state_put(mod_path, Mod),
            Mod;
        Cached ->
            Cached
    end.

posix_exports() ->
    case ?H:state_get(mod_path_posix) of
        undefined ->
            Mod = build_path_module(posix),
            ?H:state_put(mod_path_posix, Mod),
            Win32 = case ?H:state_get(mod_path_win32) of
                undefined ->
                    W = build_path_module(win32),
                    ?H:state_put(mod_path_win32, W),
                    W;
                W -> W
            end,
            ?H:set(Mod, <<"posix">>, Mod),
            ?H:set(Mod, <<"win32">>, Win32),
            ?H:set(Win32, <<"posix">>, Mod),
            ?H:set(Win32, <<"win32">>, Win32),
            Mod;
        Cached ->
            Cached
    end.

win32_exports() ->
    case ?H:state_get(mod_path_win32) of
        undefined ->
            _ = posix_exports(),
            ?H:state_get(mod_path_win32);
        Cached ->
            Cached
    end.

build_path_module(Style) ->
    Sep = case Style of posix -> <<"/">>; win32 -> <<"\\">> end,
    Delim = case Style of posix -> <<":">>; win32 -> <<";">> end,
    ?H:make_module([
        {<<"sep">>, Sep},
        {<<"delimiter">>, Delim},
        {<<"resolve">>, ?H:fn(fun(_, Args) ->
            Bins = [assert_path_str(A) || A <- Args],
            case Style of
                posix -> posix_resolve(Bins);
                win32 -> win32_resolve(Bins)
            end
        end, <<"resolve">>, 0)},
        {<<"normalize">>, ?H:fn(fun(_, Args) ->
            P = assert_path_str(?H:arg(Args, 0)),
            case Style of
                posix -> posix_normalize(P);
                win32 -> win32_normalize(P)
            end
        end, <<"normalize">>, 1)},
        {<<"isAbsolute">>, ?H:fn(fun(_, Args) ->
            P = assert_path_str(?H:arg(Args, 0)),
            case Style of
                posix -> posix_is_absolute(P);
                win32 -> win32_is_absolute(P)
            end
        end, <<"isAbsolute">>, 1)},
        {<<"join">>, ?H:fn(fun(_, Args) ->
            Bins = [assert_path_str(A) || A <- Args],
            case Style of
                posix -> posix_join(Bins);
                win32 -> win32_join(Bins)
            end
        end, <<"join">>, 0)},
        {<<"relative">>, ?H:fn(fun(_, Args) ->
            From = assert_path_str(?H:arg(Args, 0)),
            To = assert_path_str(?H:arg(Args, 1)),
            case Style of
                posix -> posix_relative(From, To);
                win32 -> win32_relative(From, To)
            end
        end, <<"relative">>, 2)},
        {<<"dirname">>, ?H:fn(fun(_, Args) ->
            P = assert_path_str(?H:arg(Args, 0)),
            case Style of
                posix -> posix_dirname(P);
                win32 -> win32_dirname(P)
            end
        end, <<"dirname">>, 1)},
        {<<"basename">>, ?H:fn(fun(_, Args) ->
            P = assert_path_str(?H:arg(Args, 0)),
            ExtArg = ?H:arg(Args, 1, undefined),
            Ext = case ExtArg of
                undefined -> undefined;
                _ -> assert_path_str(ExtArg)
            end,
            case Style of
                posix -> posix_basename(P, Ext);
                win32 -> win32_basename(P, Ext)
            end
        end, <<"basename">>, 2)},
        {<<"extname">>, ?H:fn(fun(_, Args) ->
            P = assert_path_str(?H:arg(Args, 0)),
            case Style of
                posix -> posix_extname(P);
                win32 -> win32_extname(P)
            end
        end, <<"extname">>, 1)},
        {<<"parse">>, ?H:fn(fun(_, Args) ->
            P = assert_path_str(case Args of [A0 | _] -> A0; [] -> undefined end),
            Map = case Style of
                posix -> posix_parse(P);
                win32 -> win32_parse(P)
            end,
            sunbeam_js:new_object_from_map(
                #{
                    <<"root">> => {v, maps:get(root, Map)},
                    <<"dir">> => {v, maps:get(dir, Map)},
                    <<"base">> => {v, maps:get(base, Map)},
                    <<"ext">> => {v, maps:get(ext, Map)},
                    <<"name">> => {v, maps:get(name, Map)}
                },
                [<<"root">>, <<"dir">>, <<"base">>, <<"ext">>, <<"name">>]
            )
        end, <<"parse">>, 1)},
        {<<"format">>, ?H:fn(fun(_, Args) ->
            Obj = ?H:arg(Args, 0),
            case ?H:is_nullish(Obj) of
                true -> ?H:throw_type_error(<<"The \"pathObject\" argument must be of type object">>);
                false -> ok
            end,
            format_path(Sep, Obj)
        end, <<"format">>, 1)},
        {<<"toNamespacedPath">>, ?H:fn(fun(_, Args) ->
            Val = ?H:arg(Args, 0),
            case Style of
                posix -> Val;
                win32 -> win32_to_namespaced(Val)
            end
        end, <<"toNamespacedPath">>, 1)}
    ]).

assert_path_str(B) when is_binary(B) ->
    B;
assert_path_str(_) ->
    ?H:throw_type_error(<<"The \"path\" argument must be of type string">>).

%%====================================================================
%% POSIX Path Implementation
%%====================================================================

posix_is_absolute(<<"/", _/binary>>) -> true;
posix_is_absolute(_) -> false.

posix_normalize(<<>>) ->
    <<".">>;
posix_normalize(Path) ->
    case ?H:nif_loaded() of
        true ->
            sunbeam_nif:path_posix_normalize(Path);
        false ->
            IsAbs = posix_is_absolute(Path),
            HasTrailing = byte_size(Path) > 0 andalso binary:last(Path) =:= $/,
            Parts = binary:split(Path, <<"/">>, [global]),
            Resolved = resolve_segments(Parts, not IsAbs, []),
            Joined = join_bins(Resolved, <<"/">>),
            case {IsAbs, Joined, HasTrailing} of
                {true, <<>>, _} -> <<"/">>;
                {true, _, true} -> <<"/", Joined/binary, "/">>;
                {true, _, false} -> <<"/", Joined/binary>>;
                {false, <<>>, true} -> <<"./">>;
                {false, <<>>, false} -> <<".">>;
                {false, _, true} -> <<Joined/binary, "/">>;
                {false, _, false} -> Joined
            end
    end.

posix_join([]) ->
    <<".">>;
posix_join(Parts) ->
    case ?H:nif_loaded() of
        true ->
            sunbeam_nif:path_posix_join(Parts);
        false ->
            NonEmpty = [P || P <- Parts, P =/= <<>>],
            case NonEmpty of
                [] -> <<".">>;
                _ -> posix_normalize(join_bins(NonEmpty, <<"/">>))
            end
    end.

posix_resolve(Parts) ->
    {ResolvedPath, IsAbs} = posix_resolve_rtl(lists:reverse(Parts), <<>>, false),
    Full = case IsAbs of
        true -> ResolvedPath;
        false ->
            Cwd = get_cwd_bin(),
            case ResolvedPath of
                <<>> -> Cwd;
                _ -> <<Cwd/binary, "/", ResolvedPath/binary>>
            end
    end,
    Norm = posix_normalize(Full),
    strip_trailing_slash_keep_root(Norm).

posix_resolve_rtl([], Acc, IsAbs) ->
    {Acc, IsAbs};
posix_resolve_rtl(_, Acc, true) ->
    {Acc, true};
posix_resolve_rtl([<<>> | Rest], Acc, false) ->
    posix_resolve_rtl(Rest, Acc, false);
posix_resolve_rtl([Seg | Rest], Acc, false) ->
    NewAcc = case Acc of
        <<>> -> Seg;
        _ -> <<Seg/binary, "/", Acc/binary>>
    end,
    NewAbs = posix_is_absolute(Seg),
    posix_resolve_rtl(Rest, NewAcc, NewAbs).

posix_relative(From, To) ->
    case From =:= To of
        true -> <<>>;
        false ->
            FromAbs = posix_resolve([From]),
            ToAbs = posix_resolve([To]),
            case FromAbs =:= ToAbs of
                true -> <<>>;
                false ->
                    FromSegs = [S || S <- binary:split(FromAbs, <<"/">>, [global]), S =/= <<>>],
                    ToSegs = [S || S <- binary:split(ToAbs, <<"/">>, [global]), S =/= <<>>],
                    {RemFrom, RemTo} = drop_common_prefix(FromSegs, ToSegs),
                    Ups = lists:duplicate(length(RemFrom), <<"..">>),
                    join_bins(Ups ++ RemTo, <<"/">>)
            end
    end.

posix_dirname(<<>>) ->
    <<".">>;
posix_dirname(Path) ->
    case ?H:nif_loaded() of
        true ->
            sunbeam_nif:path_posix_dirname(Path);
        false ->
            HasRoot = binary:at(Path, 0) =:= $/,
            End = find_dirname_end_posix(Path, byte_size(Path) - 1, true),
            if
                End =:= -1 ->
                    case HasRoot of
                        true -> <<"/">>;
                        false -> <<".">>
                    end;
                HasRoot andalso End =:= 1 ->
                    <<"//">>;
                true ->
                    binary:part(Path, 0, End)
            end
    end.

find_dirname_end_posix(_Path, Idx, _MatchedSlash) when Idx < 1 ->
    -1;
find_dirname_end_posix(Path, Idx, MatchedSlash) ->
    case binary:at(Path, Idx) of
        $/ ->
            case MatchedSlash of
                false -> Idx;
                true -> find_dirname_end_posix(Path, Idx - 1, true)
            end;
        _ ->
            find_dirname_end_posix(Path, Idx - 1, false)
    end.

posix_basename(Path) ->
    posix_basename(Path, undefined).

posix_basename(<<>>, _Ext) ->
    <<>>;
posix_basename(Path, Ext) when is_binary(Ext), byte_size(Ext) > 0, Ext =:= Path ->
    <<>>;
posix_basename(Path, Ext) ->
    case ?H:nif_loaded() of
        true ->
            sunbeam_nif:path_posix_basename(Path, Ext);
        false ->
            Trimmed = strip_trailing_slashes(Path),
            Base = case Trimmed of
                <<>> -> <<>>;
                _ ->
                    case last_index_of(Trimmed, $/) of
                        nomatch -> Trimmed;
                        Idx ->
                            Start = Idx + 1,
                            binary:part(Trimmed, Start, byte_size(Trimmed) - Start)
                    end
            end,
            strip_ext(Base, Ext)
    end.

posix_extname(Path) ->
    case ?H:nif_loaded() of
        true ->
            sunbeam_nif:path_posix_extname(Path);
        false ->
            Base = posix_basename(Path, undefined),
            extract_extname(Base)
    end.

posix_parse(<<>>) ->
    #{root => <<>>, dir => <<>>, base => <<>>, ext => <<>>, name => <<>>};
posix_parse(Path) ->
    Root = case posix_is_absolute(Path) of
        true -> <<"/">>;
        false -> <<>>
    end,
    Trimmed = strip_trailing_slashes(Path),
    case Trimmed of
        <<>> ->
            #{root => <<"/">>, dir => <<"/">>, base => <<>>, ext => <<>>, name => <<>>};
        _ ->
            {Dir, Base} = case last_index_of(Trimmed, $/) of
                nomatch -> {<<>>, Trimmed};
                0 -> {<<"/">>, binary:part(Trimmed, 1, byte_size(Trimmed) - 1)};
                Idx ->
                    Prefix = strip_trailing_slashes(binary:part(Trimmed, 0, Idx)),
                    D = case Prefix of <<>> -> <<"/">>; _ -> Prefix end,
                    B = binary:part(Trimmed, Idx + 1, byte_size(Trimmed) - Idx - 1),
                    {D, B}
            end,
            Ext = extract_extname(Base),
            Name = binary:part(Base, 0, byte_size(Base) - byte_size(Ext)),
            #{root => Root, dir => Dir, base => Base, ext => Ext, name => Name}
    end.

%%====================================================================
%% Win32 Path Implementation
%%====================================================================

win32_is_absolute(<<>>) ->
    false;
win32_is_absolute(<<"/", _/binary>>) ->
    true;
win32_is_absolute(<<"\\", _/binary>>) ->
    true;
win32_is_absolute(<<Drive:8, $:, Sep:8, _/binary>>)
  when ((Drive >= $A andalso Drive =< $Z) orelse (Drive >= $a andalso Drive =< $z)),
       (Sep =:= $/ orelse Sep =:= $\\) ->
    true;
win32_is_absolute(_) ->
    false.

win32_split_device(Path) ->
    %% Returns {Device, IsAbs, Tail}
    %% Device includes drive ("C:") or UNC ("\\server\share")
    case Path of
        <<S1:8, S2:8, C3:8, _/binary>>
          when (S1 =:= $/ orelse S1 =:= $\\),
               (S2 =:= $/ orelse S2 =:= $\\),
               (C3 =/= $/ andalso C3 =/= $\\) ->
            %% Potential UNC path (exact two leading separators followed by non-sep)
            Rest = binary:part(Path, 2, byte_size(Path) - 2),
            case split_first_win_sep_strict(Rest) of
                {Server, AfterServer} when Server =/= <<>> ->
                    AfterServerClean = strip_leading_win_seps(AfterServer),
                    case split_first_win_sep(AfterServerClean) of
                        {Share, Tail} when Share =/= <<>> ->
                            Dev = <<"\\\\", Server/binary, "\\", Share/binary>>,
                            {Dev, true, Tail};
                        _ ->
                            {<<>>, true, Rest}
                    end;
                nomatch ->
                    {<<>>, true, Rest}
            end;
        <<S1:8, Rest/binary>> when S1 =:= $/ orelse S1 =:= $\\ ->
            {<<>>, true, strip_leading_win_seps(Rest)};
        <<Drive:8, $:, S:8, Rest/binary>>
          when ((Drive >= $A andalso Drive =< $Z) orelse (Drive >= $a andalso Drive =< $z)),
               (S =:= $/ orelse S =:= $\\) ->
            {<<Drive:8, $:>>, true, Rest};
        <<Drive:8, $:, Rest/binary>>
          when (Drive >= $A andalso Drive =< $Z) orelse (Drive >= $a andalso Drive =< $z) ->
            {<<Drive:8, $:>>, false, Rest};
        _ ->
            {<<>>, false, Path}
    end.

win32_normalize(<<>>) ->
    <<".">>;
win32_normalize(Path) ->
    HasTrailing = byte_size(Path) > 0 andalso is_win_sep(binary:last(Path)),
    {Device, IsAbs, Tail} = win32_split_device(Path),
    NormTail = binary:replace(Tail, <<"/">>, <<"\\">>, [global]),
    Parts = binary:split(NormTail, <<"\\">>, [global]),
    AllowAboveRoot = not IsAbs,
    Resolved = resolve_segments(Parts, AllowAboveRoot, []),
    Joined0 = join_bins(Resolved, <<"\\">>),
    Root = case {Device, IsAbs} of
        {<<>>, true} -> <<"\\">>;
        {<<>>, false} -> <<>>;
        {D, true} -> <<D/binary, "\\">>;
        {D, false} -> D
    end,
    Joined = case Root of
        <<>> ->
            case needs_dot_prefix_win32(Joined0) of
                true -> <<".\\", Joined0/binary>>;
                false -> Joined0
            end;
        _ ->
            Joined0
    end,
    case {Root, Joined, HasTrailing} of
        {<<>>, <<>>, true} -> <<".\\">>;
        {<<>>, <<>>, false} -> <<".">>;
        {R, <<>>, true} when not IsAbs -> <<R/binary, ".\\">>;
        {R, <<>>, false} when not IsAbs -> <<R/binary, ".">>;
        {R, <<>>, _} -> R;
        {R, J, true} -> <<R/binary, J/binary, "\\">>;
        {R, J, false} -> <<R/binary, J/binary>>
    end.

needs_dot_prefix_win32(<<Drive:8, $:, _/binary>>)
  when (Drive >= $A andalso Drive =< $Z) orelse (Drive >= $a andalso Drive =< $z) ->
    true;
needs_dot_prefix_win32(<<"??\\", Drive:8, $:, _/binary>>)
  when (Drive >= $A andalso Drive =< $Z) orelse (Drive >= $a andalso Drive =< $z) ->
    true;
needs_dot_prefix_win32(_) ->
    false.

win32_join([]) ->
    <<".">>;
win32_join(Parts) ->
    NonEmpty = [P || P <- Parts, P =/= <<>>],
    case NonEmpty of
        [] -> <<".">>;
        [FirstPart | _] ->
            Joined0 = join_bins(NonEmpty, <<"\\">>),
            NeedsReplace = case FirstPart of
                <<S1:8, S2:8, C3:8, _/binary>>
                  when (S1 =:= $/ orelse S1 =:= $\\),
                       (S2 =:= $/ orelse S2 =:= $\\),
                       (C3 =/= $/ andalso C3 =/= $\\) ->
                    false;
                _ ->
                    true
            end,
            Joined = case NeedsReplace of
                false -> Joined0;
                true ->
                    SlashCount = count_leading_win_seps(Joined0, 0),
                    case SlashCount >= 2 of
                        true ->
                            Rest = binary:part(Joined0, SlashCount, byte_size(Joined0) - SlashCount),
                            <<"\\", Rest/binary>>;
                        false ->
                            Joined0
                    end
            end,
            case has_win32_reserved_device(NonEmpty) of
                true -> Joined;
                false -> win32_normalize(Joined)
            end
    end.

has_win32_reserved_device(Parts) ->
    lists:any(fun(Part) ->
        Segs = binary:split(binary:replace(Part, <<"/">>, <<"\\">>, [global]), <<"\\">>, [global]),
        lists:any(fun is_win32_reserved_device_seg/1, Segs)
    end, Parts).

is_win32_reserved_device_seg(Seg) ->
    case binary:split(Seg, <<":">>) of
        [Name, _After] ->
            Upper = string:uppercase(Name),
            is_win32_reserved_name(Upper);
        _ ->
            false
    end.

is_win32_reserved_name(<<"CON">>) -> true;
is_win32_reserved_name(<<"PRN">>) -> true;
is_win32_reserved_name(<<"AUX">>) -> true;
is_win32_reserved_name(<<"NUL">>) -> true;
is_win32_reserved_name(<<"COM", D:8>>) when D >= $1, D =< $9 -> true;
is_win32_reserved_name(<<"LPT", D:8>>) when D >= $1, D =< $9 -> true;
is_win32_reserved_name(_) -> false.

count_leading_win_seps(<<C:8, Rest/binary>>, N) when C =:= $/ orelse C =:= $\\ ->
    count_leading_win_seps(Rest, N + 1);
count_leading_win_seps(_, N) ->
    N.

win32_resolve(Parts) ->
    {Device, Tail, IsAbs} = win32_resolve_rtl(lists:reverse(Parts), <<>>, <<>>, false),
    {FinalDev, FinalTail} = case IsAbs of
        true ->
            Dev2 = case Device of
                <<>> ->
                    {CwdDev, _, _} = win32_split_device(get_cwd_win32()),
                    CwdDev;
                _ -> Device
            end,
            {Dev2, Tail};
        false ->
            Cwd = get_cwd_win32(),
            {CwdDev, _, CwdTail} = win32_split_device(Cwd),
            UseDev = case Device of <<>> -> CwdDev; _ -> Device end,
            Combined = case Tail of
                <<>> -> CwdTail;
                _ -> <<CwdTail/binary, "\\", Tail/binary>>
            end,
            {UseDev, Combined}
    end,
    Norm = win32_normalize(<<FinalDev/binary, "\\", FinalTail/binary>>),
    win32_strip_trailing_sep_keep_root(Norm).

win32_resolve_rtl([], Dev, Tail, IsAbs) ->
    {Dev, Tail, IsAbs};
win32_resolve_rtl(_, Dev, Tail, true) when Dev =/= <<>> ->
    {Dev, Tail, true};
win32_resolve_rtl([<<>> | Rest], Dev, Tail, IsAbs) ->
    win32_resolve_rtl(Rest, Dev, Tail, IsAbs);
win32_resolve_rtl([Seg | Rest], Dev, Tail, IsAbs) ->
    {SegDev, SegAbs, SegTail} = win32_split_device(Seg),
    case {Dev =/= <<>>, SegDev =/= <<>>, string:lowercase(Dev) =/= string:lowercase(SegDev)} of
        {true, true, true} ->
            %% Different drive; ignore earlier segments on other drives
            win32_resolve_rtl(Rest, Dev, Tail, IsAbs);
        _ ->
            NewDev = case Dev of <<>> -> SegDev; _ -> Dev end,
            case IsAbs of
                true ->
                    win32_resolve_rtl(Rest, NewDev, Tail, true);
                false ->
                    NewTail = case {SegTail, Tail} of
                        {<<>>, _} -> Tail;
                        {_, <<>>} -> SegTail;
                        _ -> <<SegTail/binary, "\\", Tail/binary>>
                    end,
                    win32_resolve_rtl(Rest, NewDev, NewTail, SegAbs)
            end
    end.

win32_relative(From, To) ->
    case From =:= To of
        true -> <<>>;
        false ->
            FromAbs = win32_resolve([From]),
            ToAbs = win32_resolve([To]),
            case string:lowercase(FromAbs) =:= string:lowercase(ToAbs) of
                true -> <<>>;
                false ->
                    case {FromAbs, ToAbs} of
                        {<<FD:8, $:, $\\, FTail/binary>>, <<TD:8, $:, $\\, TTail/binary>>} ->
                            case string:lowercase(<<FD:8>>) =:= string:lowercase(<<TD:8>>) of
                                false -> ToAbs;
                                true ->
                                    FSegs = [S || S <- binary:split(FTail, <<"\\">>, [global]), S =/= <<>>],
                                    TSegs = [S || S <- binary:split(TTail, <<"\\">>, [global]), S =/= <<>>],
                                    {RemF, RemT} = drop_common_prefix_ci(FSegs, TSegs),
                                    Ups = lists:duplicate(length(RemF), <<"..">>),
                                    join_bins(Ups ++ RemT, <<"\\">>)
                            end;
                        {<<"\\\\", FRest/binary>>, <<"\\\\", TRest/binary>>} ->
                            FSegsAll = [S || S <- binary:split(FRest, <<"\\">>, [global]), S =/= <<>>],
                            TSegsAll = [S || S <- binary:split(TRest, <<"\\">>, [global]), S =/= <<>>],
                            case {FSegsAll, TSegsAll} of
                                {[FHost | FRestSegs], [THost | TRestSegs]} ->
                                    case string:lowercase(FHost) =:= string:lowercase(THost) of
                                        false -> ToAbs;
                                        true ->
                                            {RemF, RemT} = drop_common_prefix_ci(FRestSegs, TRestSegs),
                                            Ups = lists:duplicate(length(RemF), <<"..">>),
                                            join_bins(Ups ++ RemT, <<"\\">>)
                                    end;
                                _ ->
                                    ToAbs
                            end;
                        _ ->
                            ToAbs
                    end
            end
    end.

win32_dirname(<<>>) ->
    <<".">>;
win32_dirname(Path) ->
    Len = byte_size(Path),
    Code0 = binary:at(Path, 0),
    case win32_dirname_root(Path, Len, Code0) of
        {exact, Exact} ->
            Exact;
        {RootEnd, Offset} ->
            End = find_dirname_end_win32(Path, Len - 1, Offset, true),
            if
                End =:= -1 ->
                    if
                        RootEnd =:= -1 -> <<".">>;
                        true -> binary:part(Path, 0, RootEnd)
                    end;
                true ->
                    binary:part(Path, 0, End)
            end
    end.

win32_dirname_root(Path, Len, Code0) ->
    case is_win_sep(Code0) of
        true ->
            if
                Len > 1 ->
                    case is_win_sep(binary:at(Path, 1)) of
                        true ->
                            %% Scan hostname after \\
                            J1 = skip_win_non_seps(Path, 2, Len),
                            if
                                J1 > 2 andalso J1 < Len ->
                                    J2 = skip_win_seps(Path, J1, Len),
                                    J3 = skip_win_non_seps(Path, J2, Len),
                                    if
                                        J3 =:= Len -> {exact, Path};
                                        J3 > J2 -> {J3 + 1, J3 + 1};
                                        true -> {1, 1}
                                    end;
                                true ->
                                    {1, 1}
                            end;
                        false ->
                            {1, 1}
                    end;
                true ->
                    {1, 1}
            end;
        false ->
            if
                Len >= 2 andalso
                ((Code0 >= $A andalso Code0 =< $Z) orelse (Code0 >= $a andalso Code0 =< $z)) ->
                    case binary:at(Path, 1) of
                        $: ->
                            if
                                Len > 2 ->
                                    case is_win_sep(binary:at(Path, 2)) of
                                        true -> {3, 3};
                                        false -> {2, 2}
                                    end;
                                true ->
                                    {2, 2}
                            end;
                        _ ->
                            {-1, 0}
                    end;
                true ->
                    {-1, 0}
            end
    end.

skip_win_non_seps(Path, Idx, Len) when Idx < Len ->
    case is_win_sep(binary:at(Path, Idx)) of
        true -> Idx;
        false -> skip_win_non_seps(Path, Idx + 1, Len)
    end;
skip_win_non_seps(_Path, Idx, _Len) ->
    Idx.

skip_win_seps(Path, Idx, Len) when Idx < Len ->
    case is_win_sep(binary:at(Path, Idx)) of
        true -> skip_win_seps(Path, Idx + 1, Len);
        false -> Idx
    end;
skip_win_seps(_Path, Idx, _Len) ->
    Idx.

find_dirname_end_win32(_Path, Idx, Offset, _MatchedSlash) when Idx < Offset ->
    -1;
find_dirname_end_win32(Path, Idx, Offset, MatchedSlash) ->
    case is_win_sep(binary:at(Path, Idx)) of
        true ->
            case MatchedSlash of
                false -> Idx;
                true -> find_dirname_end_win32(Path, Idx - 1, Offset, true)
            end;
        false ->
            find_dirname_end_win32(Path, Idx - 1, Offset, false)
    end.

win32_basename(<<>>, _Ext) ->
    <<>>;
win32_basename(Path, Ext) when is_binary(Ext), byte_size(Ext) > 0, Ext =:= Path ->
    <<>>;
win32_basename(Path, Ext) ->
    Tail = case Path of
        <<Drive:8, $:, Rest/binary>>
          when (Drive >= $A andalso Drive =< $Z) orelse (Drive >= $a andalso Drive =< $z) ->
            Rest;
        _ ->
            Path
    end,
    Trimmed = strip_trailing_win_seps(Tail),
    Base = case Trimmed of
        <<>> -> <<>>;
        _ ->
            case last_win_sep_idx(Trimmed) of
                nomatch -> Trimmed;
                Idx ->
                    Start = Idx + 1,
                    binary:part(Trimmed, Start, byte_size(Trimmed) - Start)
            end
    end,
    strip_ext(Base, Ext).

win32_extname(Path) ->
    Base = win32_basename(Path, undefined),
    extract_extname(Base).

win32_parse(<<>>) ->
    #{root => <<>>, dir => <<>>, base => <<>>, ext => <<>>, name => <<>>};
win32_parse(Path) ->
    {Device, IsAbs, Tail} = win32_split_device(Path),
    Root = case {Device, IsAbs} of
        {<<>>, true} ->
            case Path of
                <<"/", _/binary>> -> <<"/">>;
                _ -> <<"\\">>
            end;
        {<<>>, false} -> <<>>;
        {D, true} ->
            case byte_size(Path) > byte_size(D) of
                true ->
                    SepByte = binary:at(Path, byte_size(D)),
                    <<D/binary, SepByte:8>>;
                false ->
                    <<D/binary, "\\">>
            end;
        {D, false} -> D
    end,
    TrimmedTail = strip_trailing_win_seps(Tail),
    {Dir, Base} = case TrimmedTail of
        <<>> ->
            {Root, <<>>};
        _ ->
            case last_win_sep_idx(TrimmedTail) of
                nomatch ->
                    {Root, TrimmedTail};
                Idx ->
                    Prefix = strip_trailing_win_seps(binary:part(TrimmedTail, 0, Idx)),
                    DirOut = case Prefix of
                        <<>> -> Root;
                        _ -> <<Root/binary, Prefix/binary>>
                    end,
                    B = binary:part(TrimmedTail, Idx + 1, byte_size(TrimmedTail) - Idx - 1),
                    {DirOut, B}
            end
    end,
    Ext = extract_extname(Base),
    Name = binary:part(Base, 0, byte_size(Base) - byte_size(Ext)),
    #{root => Root, dir => Dir, base => Base, ext => Ext, name => Name}.

win32_to_namespaced(Path) when not is_binary(Path) ->
    Path;
win32_to_namespaced(<<>>) ->
    <<>>;
win32_to_namespaced(Path) ->
    Resolved = win32_resolve([Path]),
    case Resolved of
        <<"\\\\?\\", _/binary>> -> Resolved;
        <<"\\\\.\\", _/binary>> -> Resolved;
        <<"\\\\", Rest/binary>> -> <<"\\\\?\\UNC\\", Rest/binary>>;
        <<Drive:8, $:, $\\, _/binary>> when (Drive >= $A andalso Drive =< $Z) orelse (Drive >= $a andalso Drive =< $z) ->
            <<"\\\\?\\", Resolved/binary>>;
        _ ->
            Path
    end.

%%====================================================================
%% Shared Path Utilities
%%====================================================================

format_path(Sep, Obj) ->
    Dir0 = opt_str(?H:get(Obj, <<"dir">>)),
    Root = opt_str(?H:get(Obj, <<"root">>)),
    Dir = case Dir0 of <<>> -> Root; _ -> Dir0 end,
    Base0 = opt_str(?H:get(Obj, <<"base">>)),
    Base = case Base0 of
        <<>> ->
            Name = opt_str(?H:get(Obj, <<"name">>)),
            Ext = opt_str(?H:get(Obj, <<"ext">>)),
            <<Name/binary, Ext/binary>>;
        _ ->
            Base0
    end,
    case Dir of
        <<>> -> Base;
        _ when Dir =:= Root -> <<Dir/binary, Base/binary>>;
        _ -> <<Dir/binary, Sep/binary, Base/binary>>
    end.

opt_str(Val) ->
    case ?H:is_nullish(Val) of
        true -> <<>>;
        false -> ?H:to_bin(Val)
    end.

resolve_segments([], _AllowAboveRoot, Acc) ->
    lists:reverse(Acc);
resolve_segments([<<>> | Rest], AllowAboveRoot, Acc) ->
    resolve_segments(Rest, AllowAboveRoot, Acc);
resolve_segments([<<".">> | Rest], AllowAboveRoot, Acc) ->
    resolve_segments(Rest, AllowAboveRoot, Acc);
resolve_segments([<<"..">> | Rest], AllowAboveRoot, Acc) ->
    case Acc of
        [<<"..">> | _] ->
            resolve_segments(Rest, AllowAboveRoot, [<<"..">> | Acc]);
        [_ | Tail] ->
            resolve_segments(Rest, AllowAboveRoot, Tail);
        [] when AllowAboveRoot ->
            resolve_segments(Rest, AllowAboveRoot, [<<"..">>]);
        [] ->
            resolve_segments(Rest, AllowAboveRoot, [])
    end;
resolve_segments([Seg | Rest], AllowAboveRoot, Acc) ->
    resolve_segments(Rest, AllowAboveRoot, [Seg | Acc]).

extract_extname(<<>>) -> <<>>;
extract_extname(<<".">>) -> <<>>;
extract_extname(<<"..">>) -> <<>>;
extract_extname(Base) ->
    case last_index_of(Base, $.) of
        nomatch -> <<>>;
        0 -> <<>>;
        Idx -> binary:part(Base, Idx, byte_size(Base) - Idx)
    end.

strip_ext(Base, undefined) -> Base;
strip_ext(Base, <<>>) -> Base;
strip_ext(Base, Ext) ->
    BLen = byte_size(Base),
    ELen = byte_size(Ext),
    case BLen > ELen of
        true ->
            Tail = binary:part(Base, BLen - ELen, ELen),
            case Tail =:= Ext of
                true -> binary:part(Base, 0, BLen - ELen);
                false -> Base
            end;
        false ->
            Base
    end.

drop_common_prefix([H | T1], [H | T2]) ->
    drop_common_prefix(T1, T2);
drop_common_prefix(L1, L2) ->
    {L1, L2}.

drop_common_prefix_ci([H1 | T1], [H2 | T2]) ->
    case string:lowercase(H1) =:= string:lowercase(H2) of
        true -> drop_common_prefix_ci(T1, T2);
        false -> {[H1 | T1], [H2 | T2]}
    end;
drop_common_prefix_ci(L1, L2) ->
    {L1, L2}.

join_bins([], _Sep) -> <<>>;
join_bins([One], _Sep) -> One;
join_bins([H | T], Sep) ->
    iolist_to_binary([H | [[Sep, E] || E <- T]]).

strip_trailing_slashes(<<>>) -> <<>>;
strip_trailing_slashes(Bin) ->
    case binary:last(Bin) of
        $/ -> strip_trailing_slashes(binary:part(Bin, 0, byte_size(Bin) - 1));
        _ -> Bin
    end.

strip_trailing_slash_keep_root(<<"/">>) -> <<"/">>;
strip_trailing_slash_keep_root(Bin) ->
    case strip_trailing_slashes(Bin) of
        <<>> -> <<"/">>;
        Clean -> Clean
    end.

is_win_sep($/) -> true;
is_win_sep($\\) -> true;
is_win_sep(_) -> false.

strip_leading_win_seps(<<C:8, Rest/binary>>) when C =:= $/ orelse C =:= $\\ ->
    strip_leading_win_seps(Rest);
strip_leading_win_seps(Bin) ->
    Bin.

strip_trailing_win_seps(<<>>) -> <<>>;
strip_trailing_win_seps(Bin) ->
    case is_win_sep(binary:last(Bin)) of
        true -> strip_trailing_win_seps(binary:part(Bin, 0, byte_size(Bin) - 1));
        false -> Bin
    end.

win32_strip_trailing_sep_keep_root(Bin) ->
    {Dev, IsAbs, Tail} = win32_split_device(Bin),
    CleanTail = strip_trailing_win_seps(Tail),
    case {Dev, IsAbs, CleanTail} of
        {<<>>, true, <<>>} -> <<"\\">>;
        {D, true, <<>>} -> <<D/binary, "\\">>;
        {D, true, T} -> <<D/binary, "\\", T/binary>>;
        {D, false, <<>>} -> D;
        {D, false, T} -> <<D/binary, T/binary>>
    end.

split_first_win_sep(Bin) ->
    split_first_win_sep(Bin, 0, byte_size(Bin)).

split_first_win_sep(Bin, Idx, Len) when Idx >= Len ->
    {Bin, <<>>};
split_first_win_sep(Bin, Idx, Len) ->
    case is_win_sep(binary:at(Bin, Idx)) of
        true ->
            {binary:part(Bin, 0, Idx), binary:part(Bin, Idx + 1, Len - Idx - 1)};
        false ->
            split_first_win_sep(Bin, Idx + 1, Len)
    end.

split_first_win_sep_strict(Bin) ->
    split_first_win_sep_strict(Bin, 0, byte_size(Bin)).

split_first_win_sep_strict(_Bin, Idx, Len) when Idx >= Len ->
    nomatch;
split_first_win_sep_strict(Bin, Idx, Len) ->
    case is_win_sep(binary:at(Bin, Idx)) of
        true ->
            {binary:part(Bin, 0, Idx), binary:part(Bin, Idx + 1, Len - Idx - 1)};
        false ->
            split_first_win_sep_strict(Bin, Idx + 1, Len)
    end.

last_index_of(Bin, Byte) ->
    last_index_of(Bin, Byte, byte_size(Bin) - 1).

last_index_of(_Bin, _Byte, Idx) when Idx < 0 ->
    nomatch;
last_index_of(Bin, Byte, Idx) ->
    case binary:at(Bin, Idx) of
        Byte -> Idx;
        _ -> last_index_of(Bin, Byte, Idx - 1)
    end.

last_win_sep_idx(Bin) ->
    last_win_sep_idx(Bin, byte_size(Bin) - 1).

last_win_sep_idx(_Bin, Idx) when Idx < 0 ->
    nomatch;
last_win_sep_idx(Bin, Idx) ->
    case is_win_sep(binary:at(Bin, Idx)) of
        true -> Idx;
        false -> last_win_sep_idx(Bin, Idx - 1)
    end.

get_cwd_bin() ->
    case file:get_cwd() of
        {ok, Dir} -> unicode:characters_to_binary(Dir, utf8);
        _ -> <<"/">>
    end.

get_cwd_win32() ->
    Cwd = get_cwd_bin(),
    binary:replace(Cwd, <<"/">>, <<"\\">>, [global]).
