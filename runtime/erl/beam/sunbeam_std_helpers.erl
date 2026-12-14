%%%-------------------------------------------------------------------
%%% @doc Shared internal helpers for the first-class BEAM/OTP standard
%%% library (`runtime/erl/beam/`): ETS metadata store, disterl-safe
%%% JS <-> Erlang wire marshaling, target resolution, and event-loop
%%% lifecycle tracking.
%%%-------------------------------------------------------------------
-module(sunbeam_std_helpers).

-export([
    ensure_tables/0,
    reset_tables/0,
    put_meta/2,
    get_meta/1,
    get_meta/2,
    del_meta/1,
    to_atom/1,
    to_bin/1,
    to_timeout/2,
    normalize_reason/1,
    format_reason/1,
    throw_error/2,
    add_fn/4,
    make_fn/3,
    wrap_module_default/2,
    opt/3,
    opt_bin/3,
    opt_int/3,
    opt_bool/3,
    to_wire/1,
    from_wire/1,
    is_fn/1,
    is_remote_target/1,
    resolve_pid/1,
    extract_pid/1,
    track_process/1,
    untrack_process/1,
    ref_process/1,
    unref_process/1
]).

%%====================================================================
%% Internal ETS Tables (Owned by persistent beam_ets_owner process)
%%====================================================================

ensure_tables() ->
    case whereis(sunbeam_beam_ets_owner) of
        undefined ->
            Self = self(),
            Tag = make_ref(),
            _Pid = spawn(fun() -> ets_owner_loop(Self, Tag) end),
            receive
                {beam_ets_ready, Tag} -> ok
            after 5000 ->
                error(sunbeam_beam_ets_init_timeout)
            end;
        _ ->
            ok
    end.

reset_tables() ->
    ensure_tables(),
    ets:delete_all_objects(sunbeam_std_cache),
    ets:delete_all_objects(sunbeam_std_meta),
    ets:delete_all_objects(sunbeam_gs_registry),
    ets:delete_all_objects(sunbeam_reg_meta),
    ok.

ets_owner_loop(Caller, Tag) ->
    try register(sunbeam_beam_ets_owner, self()) of
        true ->
            Opts = [
                named_table, public, set,
                {read_concurrency, true},
                {write_concurrency, auto}
            ],
            _ = ets:new(sunbeam_std_cache, Opts),
            _ = ets:new(sunbeam_std_meta, Opts),
            _ = ets:new(sunbeam_gs_registry, Opts),
            _ = ets:new(sunbeam_reg_meta, Opts),
            Caller ! {beam_ets_ready, Tag},
            ets_owner_wait()
    catch
        error:badarg ->
            wait_for_tables(50),
            Caller ! {beam_ets_ready, Tag}
    end.

wait_for_tables(0) -> ok;
wait_for_tables(N) ->
    case ets:info(sunbeam_std_meta) of
        undefined ->
            timer:sleep(1),
            wait_for_tables(N - 1);
        _ ->
            ok
    end.

ets_owner_wait() ->
    receive
        stop -> ok;
        _ -> ets_owner_wait()
    end.

put_meta(Key, Val) ->
    ensure_tables(),
    sunbeam_rt:escape_req_arena(),
    ets:insert(sunbeam_std_meta, {Key, Val}),
    ok.

get_meta(Key) ->
    get_meta(Key, undefined).

get_meta(Key, Default) ->
    ensure_tables(),
    case ets:lookup(sunbeam_std_meta, Key) of
        [{Key, Val}] -> Val;
        [] -> Default
    end.

del_meta(Key) ->
    ensure_tables(),
    ets:delete(sunbeam_std_meta, Key),
    ok.

%%====================================================================
%% Coercions & Error Helpers
%%====================================================================

to_atom(A) when is_atom(A) -> A;
to_atom({ts_otp_atom, A}) when is_atom(A) -> A;
to_atom(B) when is_binary(B) -> binary_to_atom(B, utf8);
to_atom(L) when is_list(L) -> list_to_atom(L);
to_atom(Other) -> binary_to_atom(sunbeam_js:to_string(Other), utf8).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin({ts_otp_atom, A}) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(Other) -> sunbeam_js:to_string(Other).

to_timeout(undefined, Default) -> Default;
to_timeout(null, Default) -> Default;
to_timeout(<<"infinity">>, _Default) -> infinity;
to_timeout({ts_otp_atom, infinity}, _Default) -> infinity;
to_timeout(infinity, _Default) -> infinity;
to_timeout({ts_num, inf}, _Default) -> infinity;
to_timeout(N, _Default) when is_integer(N), N >= 0 -> N;
to_timeout(F, _Default) when is_float(F), F >= 0 -> trunc(F);
to_timeout(Other, Default) ->
    case sunbeam_js:to_number(Other) of
        {ts_num, inf} -> infinity;
        {ts_num, _} -> Default;
        N when is_number(N), N >= 0 -> trunc(N);
        _ -> Default
    end.

normalize_reason(undefined) -> normal;
normalize_reason(null) -> normal;
normalize_reason(<<"normal">>) -> normal;
normalize_reason(<<"shutdown">>) -> shutdown;
normalize_reason(<<"kill">>) -> kill;
normalize_reason(<<"brutal_kill">>) -> brutal_kill;
normalize_reason({ts_otp_atom, A}) -> A;
normalize_reason(A) when is_atom(A) -> A;
normalize_reason(B) when is_binary(B) -> binary_to_atom(B, utf8);
normalize_reason(Other) -> to_wire(Other).

format_reason({js_error, ErrVal}) ->
    sunbeam_rt:format_exception(ErrVal);
format_reason({ts_throw, ErrVal}) ->
    sunbeam_rt:format_exception(ErrVal);
format_reason(noproc) ->
    <<"Process does not exist (noproc)">>;
format_reason(timeout) ->
    <<"Operation timed out">>;
format_reason(normal) ->
    <<"normal">>;
format_reason(shutdown) ->
    <<"shutdown">>;
format_reason({already_started, Pid}) ->
    iolist_to_binary(io_lib:format("Process already started (~p)", [Pid]));
format_reason(Reason) when is_binary(Reason) ->
    Reason;
format_reason(Reason) when is_atom(Reason) ->
    atom_to_binary(Reason, utf8);
format_reason(Reason) ->
    iolist_to_binary(io_lib:format("~p", [Reason])).

throw_error(TypeBin, Msg) when is_binary(TypeBin) ->
    MsgBin = to_bin(Msg),
    sunbeam_rt:throw_js(sunbeam_rt:make_error(TypeBin, MsgBin)).

make_fn(Fun, NameBin, Arity) ->
    sunbeam_rt:make_native_fn(Fun, NameBin, Arity).

add_fn(Obj, NameBin, Arity, Fun) ->
    Fn = sunbeam_rt:make_native_fn(Fun, NameBin, Arity),
    sunbeam_js:set_prop(Obj, NameBin, Fn),
    Fn.

wrap_module_default(ExportPairs, DefaultVal) ->
    ModObj = sunbeam_js:new_object(ExportPairs),
    sunbeam_js:define_property(ModObj, <<"default">>, #{
        value => DefaultVal,
        writable => true,
        enumerable => false,
        configurable => true
    }),
    ModObj.

%%====================================================================
%% Options Object Readers
%%====================================================================

opt(undefined, _Key, Default) -> Default;
opt(null, _Key, Default) -> Default;
opt(Opts, Key, Default) ->
    case sunbeam_js:is_object_like(Opts) of
        true ->
            case sunbeam_js:get_prop(Opts, Key) of
                undefined -> Default;
                Val -> Val
            end;
        false ->
            Default
    end.

opt_bin(Opts, Key, Default) ->
    case opt(Opts, Key, undefined) of
        undefined -> Default;
        null -> Default;
        Val -> to_bin(Val)
    end.

opt_int(Opts, Key, Default) ->
    case opt(Opts, Key, undefined) of
        undefined -> Default;
        null -> Default;
        N when is_integer(N) -> N;
        F when is_float(F) -> trunc(F);
        Val ->
            case sunbeam_js:to_number(Val) of
                N when is_number(N) -> trunc(N);
                _ -> Default
            end
    end.

opt_bool(Opts, Key, Default) ->
    case opt(Opts, Key, undefined) of
        undefined -> Default;
        null -> Default;
        Val -> sunbeam_js:to_bool(Val)
    end.

%%====================================================================
%% Disterl-Safe Wire Marshaling (ZERO local ETS refs across nodes!)
%%====================================================================

to_wire(Val) ->
    sunbeam_otp:to_erlang_disterl(Val).

is_fn({ts_fn, _}) -> true;
is_fn({ts_fast_fn, _, _, _, _}) -> true;
is_fn(_) -> false.

from_wire({ts_obj, _} = Obj) -> Obj;
from_wire({ts_arr, _} = Arr) -> Arr;
from_wire({ts_fn, _} = Fn) -> Fn;
from_wire({ts_fast_fn, _, _, _, _} = Fn) -> Fn;
from_wire({ts_buf, _} = Buf) -> Buf;
from_wire({ts_typed_arr, _} = TA) -> TA;
from_wire({ts_map, _} = M) -> M;
from_wire({ts_set, _} = S) -> S;
from_wire({ts_err, _} = E) -> E;
from_wire({ts_date, _} = D) -> D;
from_wire({ts_regexp, _} = Re) -> Re;
from_wire({ts_promise, _} = Pr) -> Pr;
from_wire(Val) ->
    sunbeam_otp:from_erlang_disterl(Val).

%%====================================================================
%% Process Target & Event-Loop Ref Helpers
%%====================================================================

is_remote_target(Pid) when is_pid(Pid) ->
    node(Pid) =/= node();
is_remote_target({_Name, Node}) when is_atom(Node) ->
    Node =/= node();
is_remote_target({global, Name}) ->
    case global:whereis_name(Name) of
        Pid when is_pid(Pid) -> node(Pid) =/= node();
        undefined -> true
    end;
is_remote_target(_) ->
    false.

extract_pid(Pid) when is_pid(Pid) ->
    {ok, Pid};
extract_pid({ts_obj, _} = Obj) ->
    case sunbeam_js:get_prop(Obj, <<"pid">>) of
        Pid when is_pid(Pid) -> {ok, Pid};
        _ -> error
    end;
extract_pid(_) ->
    error.

resolve_pid(Pid) when is_pid(Pid) ->
    Pid;
resolve_pid(Name) when is_binary(Name) ->
    whereis(binary_to_atom(Name, utf8));
resolve_pid(Name) when is_atom(Name), Name =/= undefined, Name =/= null ->
    whereis(Name);
resolve_pid({ts_obj, _} = Obj) ->
    case sunbeam_js:get_prop(Obj, <<"pid">>) of
        Pid when is_pid(Pid) -> Pid;
        _ ->
            case sunbeam_js:get_prop(Obj, <<"global">>) of
                undefined ->
                    case sunbeam_js:get_prop(Obj, <<"name">>) of
                        undefined -> undefined;
                        N -> whereis(to_atom(N))
                    end;
                G ->
                    global:whereis_name(to_atom(G))
            end
    end;
resolve_pid(_) ->
    undefined.

track_process(Pid) when is_pid(Pid) ->
    ref_process(Pid),
    spawn(fun() ->
        MRef = erlang:monitor(process, Pid),
        receive
            {'DOWN', MRef, process, Pid, _Reason} ->
                untrack_process(Pid)
        end
    end),
    ok;
track_process(_) ->
    ok.

untrack_process(Pid) when is_pid(Pid) ->
    sunbeam_event_loop:remove_ref({sunbeam_std_proc, Pid}),
    ensure_tables(),
    ets:delete(sunbeam_gs_registry, Pid),
    ok;
untrack_process(_) ->
    ok.

ref_process(Pid) when is_pid(Pid) ->
    sunbeam_event_loop:add_ref({sunbeam_std_proc, Pid}),
    ok;
ref_process(_) ->
    ok.

unref_process(Pid) when is_pid(Pid) ->
    sunbeam_event_loop:remove_ref({sunbeam_std_proc, Pid}),
    ok;
unref_process(_) ->
    ok.
