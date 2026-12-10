%%%-------------------------------------------------------------------
%%% @doc TTL-aware concurrent ETS cache (`sunbeam/cache`), backed by an
%%% OTP `-behaviour(gen_server)` background sweeper and lock-free ETS
%%% reads + atomic hit/miss/eviction counters.
%%%-------------------------------------------------------------------
-module(sunbeam_std_cache).
-behaviour(gen_server).

-export([
    exports/0,
    module_exports/0,
    start_link_cache_child/1
]).

%% gen_server callbacks
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(H, sunbeam_std_helpers).
-define(STAT_HITS, 1).
-define(STAT_MISSES, 2).
-define(STAT_EVICTIONS, 3).
-define(STAT_WRITES, 4).

-record(cache_state, {
    id :: term(),
    name :: atom() | undefined,
    table :: ets:tid(),
    default_ttl :: pos_integer() | infinity,
    sweep_interval :: pos_integer(),
    stats :: atomics:atomics_ref()
}).

%%====================================================================
%% JS Module Construction
%%====================================================================

module_exports() ->
    C = exports(),
    ?H:wrap_module_default([{<<"Cache">>, C}], C).

exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"startLink">>, 0, fun(_, Args) ->
        js_cache_start(start_link, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"start">>, 0, fun(_, Args) ->
        js_cache_start(start, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"childSpec">>, 0, fun(_, Args) ->
        js_cache_child_spec(sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"get">>, 2, fun(_, Args) ->
        cache_get(resolve_handle(sunbeam_rt:arg_at(Args, 0)), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"set">>, 3, fun(_, Args) ->
        cache_set(
            resolve_handle(sunbeam_rt:arg_at(Args, 0)),
            sunbeam_rt:arg_at(Args, 1),
            sunbeam_rt:arg_at(Args, 2),
            sunbeam_rt:arg_at(Args, 3)
        )
    end),
    ?H:add_fn(Obj, <<"fetch">>, 3, fun(_, Args) ->
        cache_fetch(
            resolve_handle(sunbeam_rt:arg_at(Args, 0)),
            sunbeam_rt:arg_at(Args, 1),
            sunbeam_rt:arg_at(Args, 2),
            sunbeam_rt:arg_at(Args, 3)
        )
    end),
    ?H:add_fn(Obj, <<"has">>, 2, fun(_, Args) ->
        cache_has(resolve_handle(sunbeam_rt:arg_at(Args, 0)), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"delete">>, 2, fun(_, Args) ->
        cache_delete(resolve_handle(sunbeam_rt:arg_at(Args, 0)), sunbeam_rt:arg_at(Args, 1))
    end),
    ?H:add_fn(Obj, <<"clear">>, 1, fun(_, Args) ->
        cache_clear(resolve_handle(sunbeam_rt:arg_at(Args, 0)))
    end),
    ?H:add_fn(Obj, <<"size">>, 1, fun(_, Args) ->
        cache_size(resolve_handle(sunbeam_rt:arg_at(Args, 0)))
    end),
    ?H:add_fn(Obj, <<"stats">>, 1, fun(_, Args) ->
        cache_stats(resolve_handle(sunbeam_rt:arg_at(Args, 0)))
    end),
    ?H:add_fn(Obj, <<"stop">>, 1, fun(_, Args) ->
        cache_stop(sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1))
    end),
    Obj.

%%====================================================================
%% Start / ChildSpec / Ref
%%====================================================================

js_cache_start(Mode, Opts) ->
    {RegSpec, NameAtom, NameVal, DefaultTtl, SweepMs} = parse_cache_opts(Opts),
    Res = do_cache_start(Mode, RegSpec, {cache_init, NameAtom, DefaultTtl, SweepMs}),
    case Res of
        {ok, Pid} ->
            case ?H:opt_bool(Opts, <<"unref">>, false) of
                true -> ?H:unref_process(Pid);
                false -> ?H:track_process(Pid)
            end,
            make_cache_ref(Pid, NameVal);
        {error, Reason} ->
            ?H:throw_error(<<"Error">>,
                <<"Cache start failed: ", (?H:format_reason(Reason))/binary>>)
    end.

do_cache_start(start_link, unnamed, InitArg) ->
    gen_server:start_link(?MODULE, InitArg, []);
do_cache_start(start_link, RegSpec, InitArg) ->
    gen_server:start_link(RegSpec, ?MODULE, InitArg, []);
do_cache_start(start, unnamed, InitArg) ->
    gen_server:start(?MODULE, InitArg, []);
do_cache_start(start, RegSpec, InitArg) ->
    gen_server:start(RegSpec, ?MODULE, InitArg, []).

parse_cache_opts(Opts) ->
    NameBin = ?H:opt_bin(Opts, <<"name">>, undefined),
    {RegSpec, NameAtom, NameVal} = case NameBin of
        undefined -> {unnamed, undefined, null};
        _ ->
            Atom = ?H:to_atom(NameBin),
            {{local, Atom}, Atom, NameBin}
    end,
    DefaultTtl = parse_ttl(?H:opt(Opts, <<"ttlMs">>, undefined), infinity),
    DefaultSweep = case DefaultTtl of
        infinity -> 5000;
        T when T < 100 -> max(15, T);
        T -> min(5000, max(50, T div 2))
    end,
    SweepMs = max(10, ?H:opt_int(Opts, <<"sweepIntervalMs">>, DefaultSweep)),
    {RegSpec, NameAtom, NameVal, DefaultTtl, SweepMs}.

parse_ttl(undefined, Default) -> Default;
parse_ttl(null, Default) -> Default;
parse_ttl(<<"infinity">>, _Default) -> infinity;
parse_ttl({ts_num, inf}, _Default) -> infinity;
parse_ttl(N, _Default) when is_integer(N), N > 0 -> N;
parse_ttl(F, _Default) when is_float(F), F > 0 -> max(1, trunc(F));
parse_ttl(_, Default) -> Default.

js_cache_child_spec(Opts) ->
    SpecKey = erlang:unique_integer([positive]),
    ?H:put_meta({cache_child_spec, SpecKey}, Opts),
    Id = case ?H:opt_bin(Opts, <<"id">>, undefined) of
        undefined ->
            case ?H:opt_bin(Opts, <<"name">>, undefined) of
                undefined -> <<"cache_", (integer_to_binary(SpecKey))/binary>>;
                N -> N
            end;
        I -> I
    end,
    Restart = ?H:opt_bin(Opts, <<"restart">>, <<"permanent">>),
    StartFn = ?H:make_fn(fun(_, _) ->
        js_cache_start(start_link, Opts)
    end, <<"start">>, 0),
    SpecObj = sunbeam_js:new_object([
        {<<"id">>, Id},
        {<<"start">>, StartFn},
        {<<"restart">>, Restart},
        {<<"shutdown">>, 5000},
        {<<"type">>, <<"worker">>}
    ]),
    sunbeam_js:define_property(SpecObj, <<"__sunbeam_mfa_id">>, #{
        value => SpecKey, writable => false, enumerable => false, configurable => true
    }),
    ?H:put_meta({child_mfa, SpecKey}, {?MODULE, start_link_cache_child, [SpecKey]}),
    SpecObj.

start_link_cache_child(SpecKey) ->
    case ?H:get_meta({cache_child_spec, SpecKey}) of
        undefined ->
            {error, {missing_cache_spec, SpecKey}};
        Opts ->
            {RegSpec, NameAtom, _NameVal, DefaultTtl, SweepMs} = parse_cache_opts(Opts),
            case do_cache_start(start_link, RegSpec, {cache_init, NameAtom, DefaultTtl, SweepMs}) of
                {ok, Pid} = Ok ->
                    ?H:track_process(Pid),
                    Ok;
                Other ->
                    Other
            end
    end.

make_cache_ref(Pid, NameVal) ->
    Obj = sunbeam_js:new_object([
        {<<"pid">>, Pid},
        {<<"name">>, NameVal}
    ]),
    ?H:add_fn(Obj, <<"get">>, 1, fun(_, Args) ->
        cache_get(resolve_handle(Pid), sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"set">>, 2, fun(_, Args) ->
        cache_set(resolve_handle(Pid), sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1), sunbeam_rt:arg_at(Args, 2))
    end),
    ?H:add_fn(Obj, <<"put">>, 2, fun(_, Args) ->
        cache_set(resolve_handle(Pid), sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1), sunbeam_rt:arg_at(Args, 2))
    end),
    ?H:add_fn(Obj, <<"fetch">>, 2, fun(_, Args) ->
        cache_fetch(resolve_handle(Pid), sunbeam_rt:arg_at(Args, 0), sunbeam_rt:arg_at(Args, 1), sunbeam_rt:arg_at(Args, 2))
    end),
    ?H:add_fn(Obj, <<"has">>, 1, fun(_, Args) ->
        cache_has(resolve_handle(Pid), sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"delete">>, 1, fun(_, Args) ->
        cache_delete(resolve_handle(Pid), sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"clear">>, 0, fun(_, _) ->
        cache_clear(resolve_handle(Pid))
    end),
    ?H:add_fn(Obj, <<"size">>, 0, fun(_, _) ->
        cache_size(resolve_handle(Pid))
    end),
    ?H:add_fn(Obj, <<"stats">>, 0, fun(_, _) ->
        cache_stats(resolve_handle(Pid))
    end),
    ?H:add_fn(Obj, <<"stop">>, 0, fun(_, Args) ->
        cache_stop(Pid, sunbeam_rt:arg_at(Args, 0))
    end),
    ?H:add_fn(Obj, <<"alive">>, 0, fun(_, _) ->
        erlang:is_process_alive(Pid)
    end),
    ?H:add_fn(Obj, <<"ref">>, 0, fun(_, _) ->
        ?H:ref_process(Pid),
        Obj
    end),
    ?H:add_fn(Obj, <<"unref">>, 0, fun(_, _) ->
        ?H:unref_process(Pid),
        Obj
    end),
    Obj.

%%====================================================================
%% Lock-Free Cache Operations
%%====================================================================

resolve_handle(Target) ->
    Pid = case ?H:resolve_pid(Target) of
        P when is_pid(P) -> P;
        _ ->
            ?H:throw_error(<<"Error">>, <<"Cache process is not running">>)
    end,
    case ?H:get_meta({cache_handle, Pid}) of
        undefined ->
            ?H:throw_error(<<"Error">>, <<"Cache handle not found">>);
        Handle ->
            Handle
    end.

cache_get(#{table := Tab, stats := Stats}, Key) ->
    case ets:lookup(Tab, Key) of
        [{Key, Val, infinity}] ->
            atomics:add(Stats, ?STAT_HITS, 1),
            Val;
        [{Key, Val, Exp}] ->
            Now = erlang:monotonic_time(millisecond),
            case Now < Exp of
                true ->
                    atomics:add(Stats, ?STAT_HITS, 1),
                    Val;
                false ->
                    ets:delete(Tab, Key),
                    atomics:add(Stats, ?STAT_EVICTIONS, 1),
                    atomics:add(Stats, ?STAT_MISSES, 1),
                    undefined
            end;
        [] ->
            atomics:add(Stats, ?STAT_MISSES, 1),
            undefined
    end.

cache_set(#{table := Tab, default_ttl := DefaultTtl, stats := Stats}, Key, Val, OptTtl) ->
    Ttl = parse_ttl(OptTtl, DefaultTtl),
    Exp = case Ttl of
        infinity -> infinity;
        Ms -> erlang:monotonic_time(millisecond) + Ms
    end,
    ets:insert(Tab, {Key, Val, Exp}),
    atomics:add(Stats, ?STAT_WRITES, 1),
    undefined.

cache_fetch(#{table := Tab, default_ttl := DefaultTtl, stats := Stats} = Handle, Key, ComputeFn, OptTtl) ->
    case ets:lookup(Tab, Key) of
        [{Key, Val, infinity}] ->
            atomics:add(Stats, ?STAT_HITS, 1),
            Val;
        [{Key, Val, Exp}] ->
            Now = erlang:monotonic_time(millisecond),
            case Now < Exp of
                true ->
                    atomics:add(Stats, ?STAT_HITS, 1),
                    Val;
                false ->
                    ets:delete(Tab, Key),
                    atomics:add(Stats, ?STAT_EVICTIONS, 1),
                    compute_and_store(Handle, Key, ComputeFn, OptTtl, DefaultTtl, Stats)
            end;
        [] ->
            compute_and_store(Handle, Key, ComputeFn, OptTtl, DefaultTtl, Stats)
    end.

compute_and_store(Handle, Key, ComputeFn, OptTtl, _DefaultTtl, Stats) ->
    atomics:add(Stats, ?STAT_MISSES, 1),
    Val = sunbeam_rt:call(ComputeFn, undefined, []),
    cache_set(Handle, Key, Val, OptTtl),
    Val.

cache_has(#{table := Tab, stats := Stats}, Key) ->
    case ets:lookup(Tab, Key) of
        [{Key, _Val, infinity}] ->
            true;
        [{Key, _Val, Exp}] ->
            case erlang:monotonic_time(millisecond) < Exp of
                true ->
                    true;
                false ->
                    ets:delete(Tab, Key),
                    atomics:add(Stats, ?STAT_EVICTIONS, 1),
                    false
            end;
        [] ->
            false
    end.

cache_delete(#{table := Tab}, Key) ->
    case ets:take(Tab, Key) of
        [{Key, _Val, infinity}] ->
            true;
        [{Key, _Val, Exp}] ->
            erlang:monotonic_time(millisecond) < Exp;
        [] ->
            false
    end.

cache_clear(#{table := Tab}) ->
    ets:delete_all_objects(Tab),
    undefined.

cache_size(#{table := Tab, stats := Stats}) ->
    Now = erlang:monotonic_time(millisecond),
    {Live, Expired} = ets:foldl(
        fun({K, _V, Exp}, {L, E}) ->
            case Exp =:= infinity orelse Now < Exp of
                true -> {L + 1, E};
                false ->
                    ets:delete(Tab, K),
                    {L, E + 1}
            end
        end,
        {0, 0},
        Tab
    ),
    case Expired > 0 of
        true -> atomics:add(Stats, ?STAT_EVICTIONS, Expired);
        false -> ok
    end,
    Live.

cache_stats(#{stats := Stats} = Handle) ->
    Size = cache_size(Handle),
    Hits = atomics:get(Stats, ?STAT_HITS),
    Misses = atomics:get(Stats, ?STAT_MISSES),
    Evictions = atomics:get(Stats, ?STAT_EVICTIONS),
    Writes = atomics:get(Stats, ?STAT_WRITES),
    Total = Hits + Misses,
    HitRate = case Total of
        0 -> 0.0;
        _ -> Hits / Total
    end,
    sunbeam_js:new_object([
        {<<"size">>, Size},
        {<<"hits">>, Hits},
        {<<"misses">>, Misses},
        {<<"evictions">>, Evictions},
        {<<"writes">>, Writes},
        {<<"hitRate">>, HitRate}
    ]).

cache_stop(Target, ReasonArg) ->
    sunbeam_std_gen_server:stop_target(Target, ReasonArg, 5000).

%%====================================================================
%% OTP gen_server Callbacks (Table Owner + Background Sweeper)
%%====================================================================

init({cache_init, NameAtom, DefaultTtl, SweepMs}) ->
    Tab = ets:new(sunbeam_cache_entries, [
        set, public,
        {read_concurrency, true},
        {write_concurrency, auto}
    ]),
    Stats = atomics:new(4, [{signed, false}]),
    Handle = #{
        pid => self(),
        table => Tab,
        default_ttl => DefaultTtl,
        stats => Stats
    },
    ?H:put_meta({cache_handle, self()}, Handle),
    _ = erlang:send_after(SweepMs, self(), sweep),
    {ok, #cache_state{
        id = self(),
        name = NameAtom,
        table = Tab,
        default_ttl = DefaultTtl,
        sweep_interval = SweepMs,
        stats = Stats
    }}.

handle_call(_Req, _From, State) ->
    {reply, ok, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(sweep, State = #cache_state{table = Tab, sweep_interval = SweepMs, stats = Stats}) ->
    Now = erlang:monotonic_time(millisecond),
    Evicted = ets:foldl(
        fun({K, _V, Exp}, Acc) when Exp =/= infinity, Now >= Exp ->
                ets:delete(Tab, K),
                Acc + 1;
           (_, Acc) ->
                Acc
        end,
        0,
        Tab
    ),
    case Evicted > 0 of
        true -> atomics:add(Stats, ?STAT_EVICTIONS, Evicted);
        false -> ok
    end,
    _ = erlang:send_after(SweepMs, self(), sweep),
    {noreply, State};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #cache_state{table = Tab}) ->
    ?H:del_meta({cache_handle, self()}),
    ?H:untrack_process(self()),
    try ets:delete(Tab) catch _:_ -> ok end,
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.
