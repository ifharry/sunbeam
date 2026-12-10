%%%-------------------------------------------------------------------
%%% @doc Node.js `console` module & global console object for sunbeam.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_console).

-export([
    exports/0,
    console_object/0
]).

-define(H, sunbeam_node_helpers).

exports() ->
    console_object().

console_object() ->
    ConsoleCtor = make_console_ctor(),
    Obj = make_console_instance(standard_io, standard_error),
    ?H:set(Obj, <<"Console">>, ConsoleCtor),
    ?H:set(Obj, <<"default">>, Obj),
    Obj.

make_console_ctor() ->
    ?H:ctor(<<"Console">>, fun(This, Args) ->
        {OutTarget, ErrTarget} = case Args of
            [OptObj] when element(1, OptObj) =:= ts_obj ->
                case ?H:is_callable(?H:get(OptObj, <<"write">>)) of
                    true ->
                        {OptObj, OptObj};
                    false ->
                        Stdout = ?H:get(OptObj, <<"stdout">>, standard_io),
                        Stderr = ?H:get(OptObj, <<"stderr">>, Stdout),
                        {Stdout, Stderr}
                end;
            [Stdout] ->
                {Stdout, Stdout};
            [Stdout, Stderr | _] ->
                Err = case ?H:is_nullish(Stderr) of
                    true -> Stdout;
                    false -> Stderr
                end,
                {Stdout, Err};
            _ ->
                {standard_io, standard_error}
        end,
        attach_console_methods(This, OutTarget, ErrTarget),
        This
    end, undefined).

make_console_instance(OutTarget, ErrTarget) ->
    Obj = ?H:new_obj(),
    attach_console_methods(Obj, OutTarget, ErrTarget),
    Obj.

console_fn(Fun2, NameBin, Arity) ->
    sunbeam_rt:make_fn(Fun2, NameBin, Arity, method).

label_to_bin(undefined) ->
    <<"default">>;
label_to_bin({ts_sym, _, _}) ->
    ?H:throw_type_error(<<"Cannot convert a Symbol value to a string">>);
label_to_bin(Val) ->
    ?H:to_bin(Val).

attach_console_methods(Obj, OutTarget, ErrTarget) ->
    StateRef = ?H:state_new(#{
        timers => #{},
        counts => #{},
        indent => 0,
        out => OutTarget,
        err => ErrTarget
    }),
    LogFn = console_fn(fun(_, Args) ->
        Line = sunbeam_node_util:format_args(Args),
        write_line(StateRef, out, Line),
        undefined
    end, <<"log">>, 0),
    ErrFn = console_fn(fun(_, Args) ->
        Line = sunbeam_node_util:format_args(Args),
        write_line(StateRef, err, Line),
        undefined
    end, <<"warn">>, 0),
    TraceFn = console_fn(fun(_, Args) ->
        Msg = sunbeam_node_util:format_args(Args),
        Line = case Msg of
            <<>> -> <<"Trace">>;
            _ -> <<"Trace: ", Msg/binary>>
        end,
        write_line(StateRef, err, Line),
        undefined
    end, <<"trace">>, 0),
    DirFn = console_fn(fun(_, Args) ->
        Val = ?H:arg(Args, 0),
        Opts = ?H:arg(Args, 1),
        Line = case ?H:is_nullish(Opts) of
            true -> sunbeam_node_util:inspect_val(Val);
            false ->
                UtilMod = sunbeam_node_util:exports(),
                ?H:call_method(UtilMod, <<"inspect">>, [Val, Opts])
        end,
        write_line(StateRef, out, Line),
        undefined
    end, <<"dir">>, 2),
    TableFn = console_fn(fun(_, Args) ->
        Data = ?H:arg(Args, 0),
        ColsArg = ?H:arg(Args, 1),
        Text = format_table(Data, ColsArg),
        write_line(StateRef, out, Text),
        undefined
    end, <<"table">>, 2),
    TimeFn = console_fn(fun(_, Args) ->
        Label = label_to_bin(?H:arg(Args, 0)),
        St = ?H:state_get(StateRef),
        Timers = maps:get(timers, St),
        case maps:is_key(Label, Timers) of
            true ->
                write_line(StateRef, err, <<"Warning: Label '", Label/binary, "' already exists for console.time()">>);
            false ->
                Now = erlang:monotonic_time(nanosecond),
                ?H:state_put(StateRef, St#{timers => Timers#{Label => Now}})
        end,
        undefined
    end, <<"time">>, 1),
    TimeEndFn = console_fn(fun(_, Args) ->
        Label = label_to_bin(?H:arg(Args, 0)),
        St = ?H:state_get(StateRef),
        Timers = maps:get(timers, St),
        case maps:take(Label, Timers) of
            {StartNs, Timers2} ->
                ?H:state_put(StateRef, St#{timers => Timers2}),
                ElapsedMs = (erlang:monotonic_time(nanosecond) - StartNs) / 1.0e6,
                TimeStr = format_duration(ElapsedMs),
                write_line(StateRef, out, <<Label/binary, ": ", TimeStr/binary>>);
            error ->
                write_line(StateRef, err, <<"Warning: No such label '", Label/binary, "' for console.timeEnd()">>)
        end,
        undefined
    end, <<"timeEnd">>, 1),
    TimeLogFn = console_fn(fun(_, Args) ->
        Label = label_to_bin(?H:arg(Args, 0)),
        Extra = case Args of
            [_ | Rest] -> Rest;
            [] -> []
        end,
        St = ?H:state_get(StateRef),
        Timers = maps:get(timers, St),
        case maps:find(Label, Timers) of
            {ok, StartNs} ->
                ElapsedMs = (erlang:monotonic_time(nanosecond) - StartNs) / 1.0e6,
                TimeStr = format_duration(ElapsedMs),
                Suffix = case Extra of
                    [] -> <<>>;
                    _ -> <<" ", (sunbeam_node_util:format_args(Extra))/binary>>
                end,
                write_line(StateRef, out, <<Label/binary, ": ", TimeStr/binary, Suffix/binary>>);
            error ->
                write_line(StateRef, err, <<"Warning: No such label '", Label/binary, "' for console.timeLog()">>)
        end,
        undefined
    end, <<"timeLog">>, 1),
    AssertFn = console_fn(fun(_, Args) ->
        Cond = ?H:arg(Args, 0),
        case ?H:to_bool(Cond) of
            true -> ok;
            false ->
                Rest = case Args of
                    [_ | R] -> R;
                    [] -> []
                end,
                Line = case Rest of
                    [] -> <<"Assertion failed">>;
                    _ -> <<"Assertion failed: ", (sunbeam_node_util:format_args(Rest))/binary>>
                end,
                write_line(StateRef, err, Line)
        end,
        undefined
    end, <<"assert">>, 1),
    CountFn = console_fn(fun(_, Args) ->
        Label = label_to_bin(?H:arg(Args, 0)),
        St = ?H:state_get(StateRef),
        Counts = maps:get(counts, St),
        Next = maps:get(Label, Counts, 0) + 1,
        ?H:state_put(StateRef, St#{counts => Counts#{Label => Next}}),
        write_line(StateRef, out, <<Label/binary, ": ", (integer_to_binary(Next))/binary>>),
        undefined
    end, <<"count">>, 1),
    CountResetFn = console_fn(fun(_, Args) ->
        Label = label_to_bin(?H:arg(Args, 0)),
        St = ?H:state_get(StateRef),
        Counts = maps:get(counts, St),
        case maps:is_key(Label, Counts) of
            true ->
                ?H:state_put(StateRef, St#{counts => maps:remove(Label, Counts)});
            false ->
                write_line(StateRef, err, <<"Warning: Count for '", Label/binary, "' does not exist">>)
        end,
        undefined
    end, <<"countReset">>, 1),
    GroupFn = console_fn(fun(_, Args) ->
        case Args of
            [] -> ok;
            _ -> write_line(StateRef, out, sunbeam_node_util:format_args(Args))
        end,
        St = ?H:state_get(StateRef),
        ?H:state_put(StateRef, St#{indent => maps:get(indent, St) + 2}),
        undefined
    end, <<"group">>, 0),
    GroupEndFn = console_fn(fun(_, _Args) ->
        St = ?H:state_get(StateRef),
        Indent = max(0, maps:get(indent, St) - 2),
        ?H:state_put(StateRef, St#{indent => Indent}),
        undefined
    end, <<"groupEnd">>, 0),
    ClearFn = console_fn(fun(_, _Args) ->
        St = ?H:state_get(StateRef),
        OutStream = resolve_stream(maps:get(out, St)),
        IsTty = case OutStream of
            {ts_obj, _} -> ?H:to_bool(?H:get(OutStream, <<"isTTY">>, false));
            _ -> false
        end,
        Term = sunbeam_node_process:get_env(<<"TERM">>),
        case IsTty andalso Term =/= <<"dumb">> of
            true -> write_raw(StateRef, out, <<27, "[1;1H", 27, "[0J">>);
            false -> ok
        end,
        undefined
    end, <<"clear">>, 0),

    Props = [
        {<<"log">>, LogFn},
        {<<"info">>, LogFn},
        {<<"debug">>, LogFn},
        {<<"warn">>, ErrFn},
        {<<"error">>, ErrFn},
        {<<"trace">>, TraceFn},
        {<<"dir">>, DirFn},
        {<<"dirxml">>, LogFn},
        {<<"table">>, TableFn},
        {<<"time">>, TimeFn},
        {<<"timeEnd">>, TimeEndFn},
        {<<"timeLog">>, TimeLogFn},
        {<<"assert">>, AssertFn},
        {<<"count">>, CountFn},
        {<<"countReset">>, CountResetFn},
        {<<"group">>, GroupFn},
        {<<"groupCollapsed">>, GroupFn},
        {<<"groupEnd">>, GroupEndFn},
        {<<"clear">>, ClearFn}
    ],
    lists:foreach(fun({K, V}) -> ?H:set(Obj, K, V) end, Props),
    ok.

write_line(StateRef, Which, LineBin) ->
    St = ?H:state_get(StateRef),
    Indent = maps:get(indent, St, 0),
    Prefix = binary:copy(<<" ">>, Indent),
    Indented = case Indent of
        0 -> <<LineBin/binary, "\n">>;
        _ ->
            Lines = binary:split(LineBin, <<"\n">>, [global]),
            iolist_to_binary([[Prefix, L, <<"\n">>] || L <- Lines])
    end,
    write_raw(StateRef, Which, Indented).

resolve_stream(standard_io) ->
    try
        Proc = sunbeam_node_process:process_object(),
        ?H:get(Proc, <<"stdout">>)
    catch
        _:_ -> standard_io
    end;
resolve_stream(standard_error) ->
    try
        Proc = sunbeam_node_process:process_object(),
        ?H:get(Proc, <<"stderr">>)
    catch
        _:_ -> standard_error
    end;
resolve_stream(Other) ->
    Other.

write_raw(StateRef, Which, Bin) ->
    St = ?H:state_get(StateRef),
    Target = maps:get(Which, St),
    Resolved = resolve_stream(Target),
    case Resolved of
        standard_io ->
            io:put_chars(standard_io, Bin);
        standard_error ->
            io:put_chars(standard_error, Bin);
        StreamObj ->
            case ?H:is_callable(?H:get(StreamObj, <<"write">>)) of
                true -> ?H:call_method(StreamObj, <<"write">>, [Bin]);
                false ->
                    Fallback = case Target of
                        standard_error -> standard_error;
                        _ -> standard_io
                    end,
                    io:put_chars(Fallback, Bin)
            end
    end.

format_duration(Ms) when Ms < 1000.0 ->
    iolist_to_binary(io_lib:format("~.3fms", [Ms]));
format_duration(Ms) ->
    iolist_to_binary(io_lib:format("~.3fs", [Ms / 1000.0])).

format_table({ts_arr, _} = Arr, ColsArg) ->
    Items = ?H:arr_to_list(Arr),
    Indexed = lists:zip(lists:seq(0, length(Items) - 1), Items),
    format_table_rows(Indexed, ColsArg);
format_table({ts_obj, _} = Obj, ColsArg) ->
    Keys = ?H:obj_keys(Obj),
    Indexed = [{K, ?H:get(Obj, K)} || K <- Keys],
    format_table_rows(Indexed, ColsArg);
format_table(Other, _ColsArg) ->
    sunbeam_node_util:inspect_val(Other).

format_table_rows([], _ColsArg) ->
    <<"(empty table)">>;
format_table_rows(Rows, ColsArg) ->
    WantedCols = case ColsArg of
        {ts_arr, _} -> [?H:to_bin(C) || C <- ?H:arr_to_list(ColsArg)];
        _ -> discover_columns(Rows)
    end,
    Headers = [<<"(index)">> | WantedCols],
    DataRows = lists:map(fun({Idx, Val}) ->
        IdxStr = ?H:to_bin(Idx),
        Cells = case Val of
            {ts_obj, _} ->
                [format_cell(?H:get(Val, C)) || C <- WantedCols];
            _ ->
                case WantedCols of
                    [<<"Values">>] -> [format_cell(Val)];
                    _ -> [format_cell(Val) | [<<>> || _ <- tl(WantedCols)]]
                end
        end,
        [IdxStr | Cells]
    end, Rows),
    AllRows = [Headers | DataRows],
    Widths = calc_widths(AllRows),
    Sep = make_sep_row(Widths),
    HeaderLine = make_data_row(Headers, Widths),
    BodyLines = [make_data_row(R, Widths) || R <- DataRows],
    iolist_to_binary(lists:join(<<"\n">>, [Sep, HeaderLine, Sep] ++ BodyLines ++ [Sep])).

discover_columns(Rows) ->
    {Cols, HasPrim} = lists:foldl(fun({_Idx, Val}, {CAcc, PAcc}) ->
        case Val of
            {ts_obj, _} ->
                Ks = ?H:obj_keys(Val),
                NewAcc = lists:foldl(fun(K, A) ->
                    case lists:member(K, A) of
                        true -> A;
                        false -> A ++ [K]
                    end
                end, CAcc, Ks),
                {NewAcc, PAcc};
            _ ->
                {CAcc, true}
        end
    end, {[], false}, Rows),
    case {Cols, HasPrim} of
        {[], true} -> [<<"Values">>];
        {_, true} -> Cols ++ [<<"Values">>];
        {_, false} -> Cols
    end.

format_cell(undefined) -> <<>>;
format_cell(V) -> sunbeam_node_util:inspect_val(V).

calc_widths([First | Rest]) ->
    Init = [byte_size(C) || C <- First],
    lists:foldl(fun(Row, Acc) ->
        [max(A, byte_size(C)) || {A, C} <- lists:zip(Acc, Row)]
    end, Init, Rest).

make_sep_row(Widths) ->
    Segs = [binary:copy(<<"-">>, W + 2) || W <- Widths],
    iolist_to_binary([<<"+">>, lists:join(<<"+">>, Segs), <<"+">>]).

make_data_row(Row, Widths) ->
    Cells = [
        [<<" ">>, C, binary:copy(<<" ">>, max(0, W - byte_size(C))), <<" ">>]
        || {C, W} <- lists:zip(Row, Widths)
    ],
    iolist_to_binary([<<"|">>, lists:join(<<"|">>, Cells), <<"|">>]).
