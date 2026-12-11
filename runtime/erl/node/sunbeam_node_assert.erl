%%%-------------------------------------------------------------------
%%% @doc Node.js `assert` and `assert/strict` implementation for sunbeam.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_assert).

-export([
    exports/0,
    strict_exports/0
]).

-define(H, sunbeam_node_helpers).

exports() ->
    case ?H:state_get(mod_assert) of
        undefined ->
            AssertionError = make_assertion_error_ctor(),
            StrictFn = strict_exports(),
            LegacyFn = build_assert_fn(false, AssertionError),
            ?H:set(LegacyFn, <<"strict">>, StrictFn),
            ?H:state_put(mod_assert, LegacyFn),
            LegacyFn;
        Cached ->
            Cached
    end.

strict_exports() ->
    case ?H:state_get(mod_assert_strict) of
        undefined ->
            AssertionError = make_assertion_error_ctor(),
            StrictFn = build_assert_fn(true, AssertionError),
            ?H:set(StrictFn, <<"strict">>, StrictFn),
            ?H:state_put(mod_assert_strict, StrictFn),
            StrictFn;
        Cached ->
            Cached
    end.

build_assert_fn(IsStrict, AssertionError) ->
    OkFn = ?H:fn(fun(_, Args) -> do_ok(Args, AssertionError) end, <<"ok">>, 2),
    StrictEqFn = ?H:fn(fun(_, Args) -> do_strict_equal(Args, AssertionError) end, <<"strictEqual">>, 3),
    NotStrictEqFn = ?H:fn(fun(_, Args) -> do_not_strict_equal(Args, AssertionError) end, <<"notStrictEqual">>, 3),
    DeepStrictEqFn = ?H:fn(fun(_, Args) -> do_deep_strict_equal(Args, AssertionError) end, <<"deepStrictEqual">>, 3),
    NotDeepStrictEqFn = ?H:fn(fun(_, Args) -> do_not_deep_strict_equal(Args, AssertionError) end, <<"notDeepStrictEqual">>, 3),

    EqFn = case IsStrict of
        true -> StrictEqFn;
        false -> ?H:fn(fun(_, Args) -> do_equal(Args, AssertionError) end, <<"equal">>, 3)
    end,
    NotEqFn = case IsStrict of
        true -> NotStrictEqFn;
        false -> ?H:fn(fun(_, Args) -> do_not_equal(Args, AssertionError) end, <<"notEqual">>, 3)
    end,
    DeepEqFn = case IsStrict of
        true -> DeepStrictEqFn;
        false -> ?H:fn(fun(_, Args) -> do_deep_equal(Args, AssertionError) end, <<"deepEqual">>, 3)
    end,
    NotDeepEqFn = case IsStrict of
        true -> NotDeepStrictEqFn;
        false -> ?H:fn(fun(_, Args) -> do_not_deep_equal(Args, AssertionError) end, <<"notDeepEqual">>, 3)
    end,

    AssertFn = ?H:fn(fun(_, Args) -> do_ok(Args, AssertionError) end, <<"assert">>, 2),
    Props = [
        {<<"ok">>, OkFn},
        {<<"equal">>, EqFn},
        {<<"notEqual">>, NotEqFn},
        {<<"strictEqual">>, StrictEqFn},
        {<<"notStrictEqual">>, NotStrictEqFn},
        {<<"deepEqual">>, DeepEqFn},
        {<<"notDeepEqual">>, NotDeepEqFn},
        {<<"deepStrictEqual">>, DeepStrictEqFn},
        {<<"notDeepStrictEqual">>, NotDeepStrictEqFn},
        {<<"throws">>, ?H:fn(fun(_, Args) -> do_throws(Args, AssertionError) end, <<"throws">>, 3)},
        {<<"doesNotThrow">>, ?H:fn(fun(_, Args) -> do_does_not_throw(Args, AssertionError) end, <<"doesNotThrow">>, 3)},
        {<<"rejects">>, ?H:fn(fun(_, Args) -> do_rejects(Args, AssertionError) end, <<"rejects">>, 3)},
        {<<"doesNotReject">>, ?H:fn(fun(_, Args) -> do_does_not_reject(Args, AssertionError) end, <<"doesNotReject">>, 3)},
        {<<"match">>, ?H:fn(fun(_, Args) -> do_match(Args, AssertionError) end, <<"match">>, 3)},
        {<<"doesNotMatch">>, ?H:fn(fun(_, Args) -> do_does_not_match(Args, AssertionError) end, <<"doesNotMatch">>, 3)},
        {<<"fail">>, ?H:fn(fun(_, Args) -> do_fail(Args, AssertionError) end, <<"fail">>, 1)},
        {<<"ifError">>, ?H:fn(fun(_, Args) -> do_if_error(Args, AssertionError) end, <<"ifError">>, 1)},
        {<<"AssertionError">>, AssertionError},
        {<<"default">>, AssertFn}
    ],
    lists:foreach(fun({K, V}) -> ?H:set(AssertFn, K, V) end, Props),
    AssertFn.

%%====================================================================
%% AssertionError Class
%%====================================================================

make_assertion_error_ctor() ->
    ErrorCtor = sunbeam_rt:get_global(<<"Error">>),
    Super = case ?H:is_nullish(ErrorCtor) of
        true -> undefined;
        false -> ErrorCtor
    end,
    ?H:ctor(<<"AssertionError">>, fun(This, Args) ->
        Opts = ?H:arg(Args, 0, ?H:new_obj()),
        Actual = ?H:get(Opts, <<"actual">>),
        Expected = ?H:get(Opts, <<"expected">>),
        Operator = ?H:to_bin(?H:get(Opts, <<"operator">>, <<"strictEqual">>)),
        RawMsg = ?H:get(Opts, <<"message">>),
        {Msg, Generated} = case ?H:is_nullish(RawMsg) of
            true ->
                {format_assertion_message(Actual, Expected, Operator), true};
            false ->
                {?H:to_bin(RawMsg), false}
        end,
        ?H:set(This, <<"name">>, <<"AssertionError">>),
        ?H:set(This, <<"message">>, Msg),
        ?H:set(This, <<"actual">>, Actual),
        ?H:set(This, <<"expected">>, Expected),
        ?H:set(This, <<"operator">>, Operator),
        ?H:set(This, <<"code">>, <<"ERR_ASSERTION">>),
        ?H:set(This, <<"generatedMessage">>, Generated),
        ?H:set(This, <<"stack">>, <<"AssertionError [ERR_ASSERTION]: ", Msg/binary>>),
        This
    end, Super).

make_assertion_error(Ctor, Actual, Expected, Operator, CustomMsg) ->
    case CustomMsg of
        {ts_err, _} ->
            CustomMsg;
        _ ->
            Opts = ?H:new_obj([
                {<<"actual">>, Actual},
                {<<"expected">>, Expected},
                {<<"operator">>, Operator}
            ]),
            case ?H:is_nullish(CustomMsg) of
                true -> ok;
                false -> ?H:set(Opts, <<"message">>, ?H:to_bin(CustomMsg))
            end,
            ?H:construct(Ctor, [Opts])
    end.

throw_assertion(Ctor, Actual, Expected, Operator, CustomMsg) ->
    Err = make_assertion_error(Ctor, Actual, Expected, Operator, CustomMsg),
    sunbeam_rt:throw_js(Err).

format_assertion_message(Actual, Expected, Operator) ->
    A = sunbeam_node_util:inspect_val(Actual),
    E = sunbeam_node_util:inspect_val(Expected),
    <<"Assertion failed (", Operator/binary, "): ", A/binary, " ", Operator/binary, " ", E/binary>>.

%%====================================================================
%% Core Assertion Operations
%%====================================================================

do_ok([], Ctor) ->
    throw_assertion(Ctor, undefined, true, <<"==">>, <<"No value argument passed to `assert.ok()`">>);
do_ok(Args, Ctor) ->
    Val = ?H:arg(Args, 0),
    Msg = ?H:arg(Args, 1),
    case ?H:to_bool(Val) of
        true -> undefined;
        false ->
            ActualMsg = case ?H:is_nullish(Msg) of
                true -> <<"The expression evaluated to a falsy value">>;
                false -> Msg
            end,
            throw_assertion(Ctor, Val, true, <<"==">>, ActualMsg)
    end.

do_equal(Args, Ctor) ->
    A = ?H:arg(Args, 0),
    B = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case sunbeam_js:eq(A, B) of
        true -> undefined;
        false -> throw_assertion(Ctor, A, B, <<"==">>, Msg)
    end.

do_not_equal(Args, Ctor) ->
    A = ?H:arg(Args, 0),
    B = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case sunbeam_js:eq(A, B) of
        false -> undefined;
        true -> throw_assertion(Ctor, A, B, <<"!=">>, Msg)
    end.

do_strict_equal(Args, Ctor) ->
    A = ?H:arg(Args, 0),
    B = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case object_is(A, B) of
        true -> undefined;
        false -> throw_assertion(Ctor, A, B, <<"strictEqual">>, Msg)
    end.

do_not_strict_equal(Args, Ctor) ->
    A = ?H:arg(Args, 0),
    B = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case object_is(A, B) of
        false -> undefined;
        true -> throw_assertion(Ctor, A, B, <<"notStrictEqual">>, Msg)
    end.

do_deep_strict_equal(Args, Ctor) ->
    A = ?H:arg(Args, 0),
    B = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case sunbeam_node_util:is_deep_strict_equal(A, B) of
        true -> undefined;
        false -> throw_assertion(Ctor, A, B, <<"deepStrictEqual">>, Msg)
    end.

do_not_deep_strict_equal(Args, Ctor) ->
    A = ?H:arg(Args, 0),
    B = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case sunbeam_node_util:is_deep_strict_equal(A, B) of
        false -> undefined;
        true -> throw_assertion(Ctor, A, B, <<"notDeepStrictEqual">>, Msg)
    end.

do_deep_equal(Args, Ctor) ->
    A = ?H:arg(Args, 0),
    B = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case is_deep_loose_equal(A, B, #{}) of
        true -> undefined;
        false -> throw_assertion(Ctor, A, B, <<"deepEqual">>, Msg)
    end.

do_not_deep_equal(Args, Ctor) ->
    A = ?H:arg(Args, 0),
    B = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case is_deep_loose_equal(A, B, #{}) of
        false -> undefined;
        true -> throw_assertion(Ctor, A, B, <<"notDeepEqual">>, Msg)
    end.

do_fail(Args, Ctor) ->
    case Args of
        [] ->
            throw_assertion(Ctor, undefined, undefined, <<"fail">>, <<"Failed">>);
        [Msg] ->
            throw_assertion(Ctor, undefined, undefined, <<"fail">>, Msg);
        [Actual, Expected | Rest] ->
            Msg = ?H:arg(Rest, 0),
            Op = ?H:to_bin(?H:arg(Rest, 1, <<"!=">>)),
            throw_assertion(Ctor, Actual, Expected, Op, Msg)
    end.

do_if_error(Args, Ctor) ->
    Val = ?H:arg(Args, 0),
    case ?H:is_nullish(Val) of
        true -> undefined;
        false ->
            case Val of
                {ts_err, _} -> sunbeam_rt:throw_js(Val);
                _ ->
                    Msg = <<"ifError got unwanted exception: ", (sunbeam_node_util:inspect_val(Val))/binary>>,
                    throw_assertion(Ctor, Val, null, <<"ifError">>, Msg)
            end
    end.

%%====================================================================
%% throws / doesNotThrow / rejects / doesNotReject
%%====================================================================

do_throws(Args, Ctor) ->
    Fn = ?H:arg(Args, 0),
    case ?H:is_callable(Fn) of
        false -> ?H:throw_type_error(<<"The \"fn\" argument must be of type function">>);
        true ->
            {Expected, Msg} = parse_error_args(Args),
            Result = try
                _ = ?H:call(Fn, undefined, []),
                no_throw
            catch
                throw:{ts_throw, Err} -> {threw, Err};
                Class:Reason:Stack -> {threw, sunbeam_rt:catch_error(Class, Reason, Stack)}
            end,
            case Result of
                no_throw ->
                    FailMsg = case ?H:is_nullish(Msg) of
                        true -> <<"Missing expected exception.">>;
                        false -> Msg
                    end,
                    throw_assertion(Ctor, undefined, Expected, <<"throws">>, FailMsg);
                {threw, ActualErr} ->
                    case matches_expected_error(ActualErr, Expected) of
                        true -> undefined;
                        false ->
                            FailMsg = case ?H:is_nullish(Msg) of
                                true -> <<"The error did not match expected criteria">>;
                                false -> Msg
                            end,
                            throw_assertion(Ctor, ActualErr, Expected, <<"throws">>, FailMsg)
                    end
            end
    end.

do_does_not_throw(Args, Ctor) ->
    Fn = ?H:arg(Args, 0),
    case ?H:is_callable(Fn) of
        false -> ?H:throw_type_error(<<"The \"fn\" argument must be of type function">>);
        true ->
            {Expected, Msg} = parse_error_args(Args),
            Result = try
                _ = ?H:call(Fn, undefined, []),
                no_throw
            catch
                throw:{ts_throw, Err} -> {threw, Err};
                Class:Reason:Stack -> {threw, sunbeam_rt:catch_error(Class, Reason, Stack)}
            end,
            case Result of
                no_throw -> undefined;
                {threw, ActualErr} ->
                    case ?H:is_nullish(Expected) orelse matches_expected_error(ActualErr, Expected) of
                        true ->
                            FailMsg = case ?H:is_nullish(Msg) of
                                true -> <<"Got unwanted exception.">>;
                                false -> Msg
                            end,
                            throw_assertion(Ctor, ActualErr, undefined, <<"doesNotThrow">>, FailMsg);
                        false ->
                            sunbeam_rt:throw_js(ActualErr)
                    end
            end
    end.

do_rejects(Args, Ctor) ->
    AsyncFnOrProm = ?H:arg(Args, 0),
    {Expected, Msg} = parse_error_args(Args),
    {OutProm, Resolve, Reject} = ?H:make_deferred(),
    PromRes = case ?H:is_callable(AsyncFnOrProm) of
        true ->
            try
                {ok, ?H:call(AsyncFnOrProm, undefined, [])}
            catch
                throw:{ts_throw, E} -> {threw, E};
                Class:Reason:Stack -> {threw, sunbeam_rt:catch_error(Class, Reason, Stack)}
            end;
        false ->
            {ok, AsyncFnOrProm}
    end,
    case PromRes of
        {threw, SyncErr} ->
            case matches_expected_error(SyncErr, Expected) of
                true -> Resolve(undefined);
                false ->
                    FailMsg = case ?H:is_nullish(Msg) of
                        true -> <<"The rejection did not match expected criteria">>;
                        false -> Msg
                    end,
                    Reject(make_assertion_error(Ctor, SyncErr, Expected, <<"rejects">>, FailMsg))
            end;
        {ok, Prom} ->
            case ?H:is_callable(?H:get(Prom, <<"then">>)) of
                false ->
                    Reject(make_assertion_error(Ctor, Prom, Expected, <<"rejects">>, <<"Expected a Promise">>));
                true ->
                    OnFulfilled = ?H:fn(fun(_, _) ->
                        FailMsg = case ?H:is_nullish(Msg) of
                            true -> <<"Missing expected rejection.">>;
                            false -> Msg
                        end,
                        Reject(make_assertion_error(Ctor, undefined, Expected, <<"rejects">>, FailMsg)),
                        undefined
                    end, <<"onFulfilled">>, 1),
                    OnRejected = ?H:fn(fun(_, A) ->
                        ActualErr = ?H:arg(A, 0),
                        case matches_expected_error(ActualErr, Expected) of
                            true -> Resolve(undefined);
                            false ->
                                FailMsg = case ?H:is_nullish(Msg) of
                                    true -> <<"The rejection did not match expected criteria">>;
                                    false -> Msg
                                end,
                                Reject(make_assertion_error(Ctor, ActualErr, Expected, <<"rejects">>, FailMsg))
                        end,
                        undefined
                    end, <<"onRejected">>, 1),
                    ?H:call_method(Prom, <<"then">>, [OnFulfilled, OnRejected])
            end
    end,
    OutProm.

do_does_not_reject(Args, Ctor) ->
    AsyncFnOrProm = ?H:arg(Args, 0),
    {Expected, Msg} = parse_error_args(Args),
    {OutProm, Resolve, Reject} = ?H:make_deferred(),
    PromRes = case ?H:is_callable(AsyncFnOrProm) of
        true ->
            try
                {ok, ?H:call(AsyncFnOrProm, undefined, [])}
            catch
                throw:{ts_throw, E} -> {threw, E};
                Class:Reason:Stack -> {threw, sunbeam_rt:catch_error(Class, Reason, Stack)}
            end;
        false ->
            {ok, AsyncFnOrProm}
    end,
    case PromRes of
        {threw, SyncErr} ->
            FailMsg = case ?H:is_nullish(Msg) of
                true -> <<"Got unwanted rejection.">>;
                false -> Msg
            end,
            Reject(make_assertion_error(Ctor, SyncErr, undefined, <<"doesNotReject">>, FailMsg));
        {ok, Prom} ->
            case ?H:is_callable(?H:get(Prom, <<"then">>)) of
                false ->
                    Resolve(undefined);
                true ->
                    OnFulfilled = ?H:fn(fun(_, _) ->
                        Resolve(undefined),
                        undefined
                    end, <<"onFulfilled">>, 1),
                    OnRejected = ?H:fn(fun(_, A) ->
                        ActualErr = ?H:arg(A, 0),
                        case ?H:is_nullish(Expected) orelse matches_expected_error(ActualErr, Expected) of
                            true ->
                                FailMsg = case ?H:is_nullish(Msg) of
                                    true -> <<"Got unwanted rejection.">>;
                                    false -> Msg
                                end,
                                Reject(make_assertion_error(Ctor, ActualErr, undefined, <<"doesNotReject">>, FailMsg));
                            false ->
                                Reject(ActualErr)
                        end,
                        undefined
                    end, <<"onRejected">>, 1),
                    ?H:call_method(Prom, <<"then">>, [OnFulfilled, OnRejected])
            end
    end,
    OutProm.

parse_error_args(Args) ->
    Arg1 = ?H:arg(Args, 1),
    Arg2 = ?H:arg(Args, 2),
    case is_binary(Arg1) of
        true -> {undefined, Arg1};
        false -> {Arg1, Arg2}
    end.

matches_expected_error(_Err, undefined) -> true;
matches_expected_error(_Err, null) -> true;
matches_expected_error(Err, {ts_regexp, _} = Re) ->
    Str = case Err of
        {ts_err, _} ->
            Name = ?H:to_bin(?H:get(Err, <<"name">>, <<"Error">>)),
            Msg = ?H:to_bin(?H:get(Err, <<"message">>, <<>>)),
            <<Name/binary, ": ", Msg/binary>>;
        _ ->
            ?H:to_bin(Err)
    end,
    ?H:to_bool(?H:call_method(Re, <<"test">>, [Str])) orelse
        (?H:is_nullish(?H:get(Err, <<"message">>)) =:= false andalso
         ?H:to_bool(?H:call_method(Re, <<"test">>, [?H:to_bin(?H:get(Err, <<"message">>))])));
matches_expected_error(Err, {ts_fn, _} = Fn) ->
    matches_expected_error_fn(Err, Fn);
matches_expected_error(Err, {ts_fast_fn, _, _, _, _} = Fn) ->
    matches_expected_error_fn(Err, Fn);
matches_expected_error(Err, {ts_obj, _} = ExpectedObj) ->
    Keys = ?H:obj_keys(ExpectedObj),
    lists:all(fun(K) ->
        ExpVal = ?H:get(ExpectedObj, K),
        ActVal = ?H:get(Err, K),
        case ExpVal of
            {ts_regexp, _} = Re ->
                ?H:to_bool(?H:call_method(Re, <<"test">>, [?H:to_bin(ActVal)]));
            _ ->
                sunbeam_node_util:is_deep_strict_equal(ActVal, ExpVal)
        end
    end, Keys);
matches_expected_error(Err, Expected) ->
    sunbeam_node_util:is_deep_strict_equal(Err, Expected).

matches_expected_error_fn(Err, Fn) ->
    %% Could be a constructor (instanceof) or a validator function
    IsInst = try sunbeam_js:instanceof(Err, Fn) catch _:_ -> false end,
    case IsInst of
        true -> true;
        false ->
            %% Check prototype match or invoke validator
            case ?H:get(Fn, <<"prototype">>) =/= undefined andalso
                 ?H:get(Err, <<"name">>) =:= ?H:get(Fn, <<"name">>) of
                true -> true;
                false ->
                    try
                        ?H:to_bool(?H:call(Fn, undefined, [Err]))
                    catch
                        _:_ -> false
                    end
            end
    end.

%%====================================================================
%% match / doesNotMatch
%%====================================================================

do_match(Args, Ctor) ->
    Str = ?H:arg(Args, 0),
    Re = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case {is_binary(Str), Re} of
        {false, _} ->
            throw_assertion(Ctor, Str, Re, <<"match">>, <<"The \"string\" argument must be of type string">>);
        {true, {ts_regexp, _}} ->
            case ?H:to_bool(?H:call_method(Re, <<"test">>, [Str])) of
                true -> undefined;
                false -> throw_assertion(Ctor, Str, Re, <<"match">>, Msg)
            end;
        _ ->
            ?H:throw_type_error(<<"The \"regexp\" argument must be an instance of RegExp">>)
    end.

do_does_not_match(Args, Ctor) ->
    Str = ?H:arg(Args, 0),
    Re = ?H:arg(Args, 1),
    Msg = ?H:arg(Args, 2),
    case {is_binary(Str), Re} of
        {false, _} ->
            throw_assertion(Ctor, Str, Re, <<"doesNotMatch">>, <<"The \"string\" argument must be of type string">>);
        {true, {ts_regexp, _}} ->
            case ?H:to_bool(?H:call_method(Re, <<"test">>, [Str])) of
                false -> undefined;
                true -> throw_assertion(Ctor, Str, Re, <<"doesNotMatch">>, Msg)
            end;
        _ ->
            ?H:throw_type_error(<<"The \"regexp\" argument must be an instance of RegExp">>)
    end.

%%====================================================================
%% Equality Helpers
%%====================================================================

object_is({ts_num, nan}, {ts_num, nan}) -> true;
object_is(A, B) when is_float(A), is_float(B) ->
    case {<<A/float>>, <<B/float>>} of
        {<<0:64>>, <<1:1, 0:63>>} -> false;
        {<<1:1, 0:63>>, <<0:64>>} -> false;
        _ -> A == B
    end;
object_is(A, B) when is_integer(A), is_float(B) ->
    case <<B/float>> of
        <<1:1, 0:63>> when A =:= 0 -> false;
        _ -> A == B
    end;
object_is(A, B) when is_float(A), is_integer(B) ->
    case <<A/float>> of
        <<1:1, 0:63>> when B =:= 0 -> false;
        _ -> A == B
    end;
object_is(A, B) ->
    sunbeam_js:strict_eq(A, B).

is_deep_loose_equal({ts_arr, R1} = A1, {ts_arr, R2} = A2, Seen) ->
    Pair = {R1, R2},
    case maps:is_key(Pair, Seen) of
        true -> true;
        false ->
            L1 = ?H:arr_to_list(A1),
            L2 = ?H:arr_to_list(A2),
            length(L1) =:= length(L2) andalso
                loose_eq_lists(L1, L2, Seen#{Pair => true})
    end;
is_deep_loose_equal({ts_obj, R1} = O1, {ts_obj, R2} = O2, Seen) ->
    case {?H:is_buffer(O1), ?H:is_buffer(O2)} of
        {true, true} ->
            sunbeam_node_buffer:get_bytes(O1) =:= sunbeam_node_buffer:get_bytes(O2);
        {false, false} ->
            Pair = {R1, R2},
            case maps:is_key(Pair, Seen) of
                true -> true;
                false ->
                    K1 = lists:sort(?H:obj_keys(O1)),
                    K2 = lists:sort(?H:obj_keys(O2)),
                    K1 =:= K2 andalso lists:all(fun(K) ->
                        is_deep_loose_equal(?H:get(O1, K), ?H:get(O2, K), Seen#{Pair => true})
                    end, K1)
            end;
        _ -> false
    end;
is_deep_loose_equal(A, B, _Seen) ->
    case sunbeam_node_util:is_deep_strict_equal(A, B) of
        true -> true;
        false -> sunbeam_js:eq(A, B)
    end.

loose_eq_lists([], [], _Seen) -> true;
loose_eq_lists([H1 | T1], [H2 | T2], Seen) ->
    is_deep_loose_equal(H1, H2, Seen) andalso loose_eq_lists(T1, T2, Seen);
loose_eq_lists(_, _, _) -> false.
