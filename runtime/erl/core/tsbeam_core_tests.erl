%%%-------------------------------------------------------------------
%%% @doc Comprehensive EUnit test suite for runtime/erl/core/*.erl.
%%% Verifies ABI contract exports, JS semantics, built-ins, classes,
%%% async/await, generators, event loop, and OTP/extern interop.
%%%-------------------------------------------------------------------
-module(tsbeam_core_tests).

-include_lib("eunit/include/eunit.hrl").

setup() ->
    tsbeam_rt:reset(),
    ok.

%%====================================================================
%% 1. Complete docs/ABI.md Section 7 Export Verification
%%====================================================================

abi_exports_test() ->
    setup(),
    {module, tsbeam_rt} = code:ensure_loaded(tsbeam_rt),
    {module, tsbeam_js} = code:ensure_loaded(tsbeam_js),
    {module, tsbeam_otp} = code:ensure_loaded(tsbeam_otp),
    {module, tsbeam_builtins} = code:ensure_loaded(tsbeam_builtins),
    {module, tsbeam_event_loop} = code:ensure_loaded(tsbeam_event_loop),
    RtExpected = [
        {init, 0}, {run_entry, 1},
        {module_exports, 1}, {module_object, 1}, {finish_module, 1},
        {cjs_init, 2}, {cjs_init, 3}, {cjs_require, 2}, {cjs_resolve, 2},
        {cjs_require_fn, 1}, {cjs_filename, 1}, {cjs_dirname, 1}, {cjs_finish, 1},
        {import_mod, 1}, {import_node, 1}, {import_tsbeam, 1}, {import_otp, 1}, {import_extern, 1},
        {reload_module, 1}, {get_mod_atom_for_fn, 1}, {get_mod_atom_for_handler, 1},
        {dynamic_import, 2}, {require, 2}, {reexport_all, 2}, {meta_url, 1},
        {global_this, 0}, {get_global, 1}, {set_global, 2}, {typeof_global, 1},
        {cell_new, 1}, {cell_get, 1}, {cell_set, 2},
        {make_fn, 4}, {make_fn, 5}, {make_fn_mfa, 6},
        {call, 3}, {call_method, 3}, {construct, 2}, {construct_super, 3},
        {call_super_method, 4}, {get_super_prop, 3}, {set_super_prop, 4},
        {make_arguments, 1}, {arg_at, 2}, {rest_args, 2}, {new_target, 0},
        {throw_js, 1}, {catch_error, 3}, {rethrow, 3}, {make_error, 2},
        {async_spawn, 1}, {await, 1}, {gen_create, 1}, {async_gen_create, 1},
        {gen_yield, 1}, {gen_yield_star, 1}
    ],
    lists:foreach(
        fun({F, A}) -> ?assert(erlang:function_exported(tsbeam_rt, F, A)) end,
        RtExpected
    ),

    JsExpected = [
        {new_object, 0}, {new_object, 1}, {new_array, 0}, {new_array, 1},
        {new_regexp, 2}, {new_bigint, 1}, {json_parse, 1},
        {define_getter, 3}, {define_setter, 3},
        {array_push, 2}, {array_push_spread, 2}, {array_push_hole, 1},
        {object_assign_spread, 2}, {object_rest, 2}, {array_rest, 2}, {spread_args, 1},
        {get_prop, 2}, {set_prop, 3}, {del_prop, 2}, {has_prop, 2},
        {get_private, 3}, {set_private, 4}, {init_private, 4},
        {create_class, 3}, {define_method, 4}, {define_accessor, 5},
        {add, 2}, {sub, 2}, {mul, 2}, {div_op, 2}, {rem_op, 2}, {pow, 2},
        {bit_and, 2}, {bit_or, 2}, {bit_xor, 2}, {bit_not, 1},
        {shl, 2}, {shr, 2}, {ushr, 2}, {neg, 1}, {pos, 1}, {log_not, 1},
        {eq, 2}, {neq, 2}, {strict_eq, 2}, {strict_neq, 2},
        {lt, 2}, {lte, 2}, {gt, 2}, {gte, 2},
        {typeof, 1}, {instanceof, 2}, {to_bool, 1}, {to_number, 1}, {to_string, 1},
        {is_nullish, 1}, {concat_template, 1}, {tagged_template, 5},
        {for_in_keys, 1}, {get_iterator, 1}, {iter_next, 1}, {iter_close, 1},
        {get_async_iterator, 1}, {async_iter_next, 1}, {iter_take_rest, 1}
    ],
    lists:foreach(
        fun({F, A}) -> ?assert(erlang:function_exported(tsbeam_js, F, A)) end,
        JsExpected
    ),

    OtpExpected = [
        {import_otp, 1}, {import_extern, 1}, {to_erlang, 1}, {from_erlang, 1}
    ],
    lists:foreach(
        fun({F, A}) -> ?assert(erlang:function_exported(tsbeam_otp, F, A)) end,
        OtpExpected
    ).

%%====================================================================
%% 2. Operators, Coercions, BigInt, Symbols, Cells
%%====================================================================

operators_and_coercions_test() ->
    setup(),
    %% Arithmetic
    ?assertEqual(7, tsbeam_js:add(3, 4)),
    ?assertEqual(<<"a42">>, tsbeam_js:add(<<"a">>, 42)),
    ?assertEqual(<<"42b">>, tsbeam_js:add(42, <<"b">>)),
    ?assertEqual(10, tsbeam_js:sub(<<"15">>, 5)),
    ?assertEqual(12, tsbeam_js:mul(3, 4)),
    ?assertEqual(2.5, tsbeam_js:div_op(5, 2)),
    ?assertEqual({ts_num, inf}, tsbeam_js:div_op(1, 0)),
    ?assertEqual({ts_num, neg_inf}, tsbeam_js:div_op(-1, 0)),
    ?assertEqual({ts_num, nan}, tsbeam_js:div_op(0, 0)),
    ?assertEqual(1, tsbeam_js:rem_op(7, 3)),
    ?assertEqual(8, tsbeam_js:pow(2, 3)),
    %% IEEE-754 >53-bit float64 rounding parity with JS/Node/Bun (e.g. FNV-1a)
    ?assertEqual(84696352, tsbeam_js:bit_or(tsbeam_js:mul(2166136261, 16777619), 0)),

    %% Bitwise
    ?assertEqual(1, tsbeam_js:bit_and(5, 3)),
    ?assertEqual(7, tsbeam_js:bit_or(5, 3)),
    ?assertEqual(6, tsbeam_js:bit_xor(5, 3)),
    ?assertEqual(-6, tsbeam_js:bit_not(5)),
    ?assertEqual(20, tsbeam_js:shl(5, 2)),
    ?assertEqual(-2, tsbeam_js:shr(-8, 2)),
    ?assertEqual(1073741823, tsbeam_js:ushr(-1, 2)),

    %% Equality & comparisons
    ?assertEqual(true, tsbeam_js:eq(null, undefined)),
    ?assertEqual(false, tsbeam_js:strict_eq(null, undefined)),
    ?assertEqual(true, tsbeam_js:eq(<<"42">>, 42)),
    ?assertEqual(false, tsbeam_js:strict_eq(<<"42">>, 42)),
    ?assertEqual(false, tsbeam_js:strict_eq({ts_num, nan}, {ts_num, nan})),
    ?assertEqual(true, tsbeam_js:lt(1, 2)),
    ?assertEqual(true, tsbeam_js:lt(<<"abc">>, <<"abd">>)),
    ?assertEqual(false, tsbeam_js:lt({ts_num, nan}, 5)),

    %% BigInt
    B1 = tsbeam_js:new_bigint(<<"9007199254740993">>),
    B2 = tsbeam_js:new_bigint(<<"7">>),
    ?assertEqual({ts_bigint, 9007199254741000}, tsbeam_js:add(B1, B2)),
    ?assertEqual(<<"bigint">>, tsbeam_js:typeof(B1)),

    %% Mutable cells
    C = tsbeam_rt:cell_new(10),
    ?assertEqual(10, tsbeam_rt:cell_get(C)),
    ?assertEqual(25, tsbeam_rt:cell_set(C, 25)),
    ?assertEqual(25, tsbeam_rt:cell_get(C)).

%%====================================================================
%% 3. Objects, Prototypes, Getters/Setters, Freeze/Seal, Private Fields
%%====================================================================

objects_and_descriptors_test() ->
    setup(),
    Obj = tsbeam_js:new_object([{<<"a">>, 1}, {<<"b">>, 2}]),
    ?assertEqual(1, tsbeam_js:get_prop(Obj, <<"a">>)),
    ?assertEqual(true, tsbeam_js:has_prop(<<"a">>, Obj)),
    ?assertEqual(true, tsbeam_js:del_prop(Obj, <<"a">>)),
    ?assertEqual(false, tsbeam_js:has_prop(<<"a">>, Obj)),

    %% Getter & setter
    Backing = tsbeam_rt:cell_new(100),
    Getter = tsbeam_rt:make_fn(fun(_This, _Args) -> tsbeam_rt:cell_get(Backing) end, <<"get x">>, 0, method),
    Setter = tsbeam_rt:make_fn(fun(_This, [V | _]) -> tsbeam_rt:cell_set(Backing, V * 2) end, <<"set x">>, 1, method),
    tsbeam_js:define_getter(Obj, <<"x">>, Getter),
    tsbeam_js:define_setter(Obj, <<"x">>, Setter),
    ?assertEqual(100, tsbeam_js:get_prop(Obj, <<"x">>)),
    tsbeam_js:set_prop(Obj, <<"x">>, 21),
    ?assertEqual(42, tsbeam_js:get_prop(Obj, <<"x">>)),

    %% Object.freeze
    Frozen = tsbeam_js:new_object([{<<"k">>, <<"orig">>}]),
    tsbeam_js:freeze(Frozen),
    ?assertEqual(true, tsbeam_js:is_frozen(Frozen)),
    tsbeam_js:set_prop(Frozen, <<"k">>, <<"changed">>),
    tsbeam_js:set_prop(Frozen, <<"extra">>, 1),
    ?assertEqual(<<"orig">>, tsbeam_js:get_prop(Frozen, <<"k">>)),
    ?assertEqual(undefined, tsbeam_js:get_prop(Frozen, <<"extra">>)),

    %% Private fields
    Inst = tsbeam_js:new_object(),
    tsbeam_js:init_private(Inst, <<"MyClass">>, <<"secret">>, 99),
    ?assertEqual(99, tsbeam_js:get_private(Inst, <<"MyClass">>, <<"secret">>)),
    tsbeam_js:set_private(Inst, <<"MyClass">>, <<"secret">>, 123),
    ?assertEqual(123, tsbeam_js:get_private(Inst, <<"MyClass">>, <<"secret">>)),
    ?assertThrow({ts_throw, {ts_err, _}}, tsbeam_js:get_private(Obj, <<"MyClass">>, <<"secret">>)).

%%====================================================================
%% 4. Classes, Inheritance, Super, instanceof
%%====================================================================

classes_and_inheritance_test() ->
    setup(),
    AnimalCtor = tsbeam_rt:make_fn(fun(This, [Name | _]) ->
        tsbeam_js:set_prop(This, <<"name">>, Name),
        undefined
    end, <<"Animal">>, 1, regular),
    Animal = tsbeam_js:create_class(<<"Animal">>, AnimalCtor, undefined),
    tsbeam_js:define_method(Animal, <<"speak">>, tsbeam_rt:make_fn(fun(This, _) ->
        <<(tsbeam_js:to_string(tsbeam_js:get_prop(This, <<"name">>)))/binary, " makes a sound">>
    end, <<"speak">>, 0, method), false),
    tsbeam_js:define_method(Animal, <<"kind">>, tsbeam_rt:make_fn(fun(_, _) -> <<"animal">> end, <<"kind">>, 0, method), true),

    DogCtor = tsbeam_rt:make_fn(fun(This, [Name, Breed | _]) ->
        _ = tsbeam_rt:construct_super(Animal, This, [Name]),
        tsbeam_js:set_prop(This, <<"breed">>, Breed),
        undefined
    end, <<"Dog">>, 2, regular),
    Dog = tsbeam_js:create_class(<<"Dog">>, DogCtor, Animal),
    tsbeam_js:define_method(Dog, <<"speak">>, tsbeam_rt:make_fn(fun(This, _) ->
        Base = tsbeam_rt:call_super_method(Animal, This, <<"speak">>, []),
        <<Base/binary, " (woof!)">>
    end, <<"speak">>, 0, method), false),

    Rex = tsbeam_rt:construct(Dog, [<<"Rex">>, <<"Lab">>]),
    ?assertEqual(true, tsbeam_js:instanceof(Rex, Dog)),
    ?assertEqual(true, tsbeam_js:instanceof(Rex, Animal)),
    ?assertEqual(<<"Rex makes a sound (woof!)">>, tsbeam_rt:call_method(Rex, <<"speak">>, [])),
    %% Static inheritance
    ?assertEqual(<<"animal">>, tsbeam_rt:call_method(Dog, <<"kind">>, [])).

%%====================================================================
%% 5. Arrays & Strings ES2024 Methods
%%====================================================================

arrays_and_strings_test() ->
    setup(),
    Arr = tsbeam_js:new_array([3, 1, 4, 1, 5]),
    ?assertEqual(5, tsbeam_js:get_prop(Arr, <<"length">>)),
    ?assertEqual(5, tsbeam_rt:call_method(Arr, <<"at">>, [-1])),

    %% map + filter + reduce
    DoubleFn = tsbeam_rt:make_fn(fun(_, [X | _]) -> X * 2 end, <<>>, 1, arrow),
    Doubled = tsbeam_rt:call_method(Arr, <<"map">>, [DoubleFn]),
    ?assertEqual([6, 2, 8, 2, 10], tsbeam_js:array_to_list(Doubled)),

    Gt4 = tsbeam_rt:make_fn(fun(_, [X | _]) -> X > 4 end, <<>>, 1, arrow),
    Filtered = tsbeam_rt:call_method(Doubled, <<"filter">>, [Gt4]),
    ?assertEqual([6, 8, 10], tsbeam_js:array_to_list(Filtered)),

    SumFn = tsbeam_rt:make_fn(fun(_, [Acc, X | _]) -> Acc + X end, <<>>, 2, arrow),
    ?assertEqual(24, tsbeam_rt:call_method(Filtered, <<"reduce">>, [SumFn, 0])),

    %% toSorted (non-mutating)
    NumCmp = tsbeam_rt:make_fn(fun(_, [A, B | _]) -> A - B end, <<>>, 2, arrow),
    Sorted = tsbeam_rt:call_method(Arr, <<"toSorted">>, [NumCmp]),
    ?assertEqual([1, 1, 3, 4, 5], tsbeam_js:array_to_list(Sorted)),
    ?assertEqual([3, 1, 4, 1, 5], tsbeam_js:array_to_list(Arr)),

    %% String methods
    S = <<"  Hello, tsbeam!  ">>,
    Trimmed = tsbeam_rt:call_method(S, <<"trim">>, []),
    ?assertEqual(<<"Hello, tsbeam!">>, Trimmed),
    ?assertEqual(<<"HELLO, TSBEAM!">>, tsbeam_rt:call_method(Trimmed, <<"toUpperCase">>, [])),
    ?assertEqual(true, tsbeam_rt:call_method(Trimmed, <<"startsWith">>, [<<"Hello">>])),
    ?assertEqual(true, tsbeam_rt:call_method(Trimmed, <<"endsWith">>, [<<"tsbeam!">>])),
    ?assertEqual(<<"00042">>, tsbeam_rt:call_method(<<"42">>, <<"padStart">>, [5, <<"0">>])),
    Parts = tsbeam_rt:call_method(<<"a,b,c">>, <<"split">>, [<<",">>]),
    ?assertEqual([<<"a">>, <<"b">>, <<"c">>], tsbeam_js:array_to_list(Parts)).

%%====================================================================
%% 6. JSON, RegExp, Date, Map, Set, TypedArrays, DataView, Proxy, Reflect
%%====================================================================

builtins_suite_test() ->
    setup(),
    %% JSON
    JsonObj = tsbeam_rt:get_global(<<"JSON">>),
    Parsed = tsbeam_rt:call_method(JsonObj, <<"parse">>, [<<"{\"x\":1,\"arr\":[2,3]}">>]),
    ?assertEqual(1, tsbeam_js:get_prop(Parsed, <<"x">>)),
    Str = tsbeam_rt:call_method(JsonObj, <<"stringify">>, [Parsed]),
    Reparsed = tsbeam_rt:call_method(JsonObj, <<"parse">>, [Str]),
    ?assertEqual(3, tsbeam_js:get_prop(tsbeam_js:get_prop(Reparsed, <<"arr">>), 1)),

    %% RegExp + String.replace with groups & callback
    Re = tsbeam_js:new_regexp(<<"(\\w+)=(\\d+)">>, <<"g">>),
    ?assertEqual(true, tsbeam_rt:call_method(Re, <<"test">>, [<<"a=1 b=2">>])),
    Replaced = tsbeam_rt:call_method(<<"a=1 b=2">>, <<"replace">>, [Re, <<"$1:$2">>]),
    ?assertEqual(<<"a:1 b:2">>, Replaced),

    %% Date
    DateCtor = tsbeam_rt:get_global(<<"Date">>),
    D = tsbeam_rt:construct(DateCtor, [<<"2026-06-15T12:30:45.123Z">>]),
    ?assertEqual(<<"2026-06-15T12:30:45.123Z">>, tsbeam_rt:call_method(D, <<"toISOString">>, [])),
    ?assertEqual(2026, tsbeam_rt:call_method(D, <<"getUTCFullYear">>, [])),

    %% Map & Set
    MapCtor = tsbeam_rt:get_global(<<"Map">>),
    M = tsbeam_rt:construct(MapCtor, []),
    tsbeam_rt:call_method(M, <<"set">>, [<<"k1">>, 10]),
    tsbeam_rt:call_method(M, <<"set">>, [{ts_num, nan}, <<"nan_val">>]),
    ?assertEqual(2, tsbeam_js:get_prop(M, <<"size">>)),
    ?assertEqual(<<"nan_val">>, tsbeam_rt:call_method(M, <<"get">>, [{ts_num, nan}])),

    SetCtor = tsbeam_rt:get_global(<<"Set">>),
    S = tsbeam_rt:construct(SetCtor, [tsbeam_js:new_array([1, 2, 2, 3])]),
    ?assertEqual(3, tsbeam_js:get_prop(S, <<"size">>)),
    ?assertEqual(true, tsbeam_rt:call_method(S, <<"has">>, [2])),

    %% ArrayBuffer + DataView + Uint8Array shared view
    ABCtor = tsbeam_rt:get_global(<<"ArrayBuffer">>),
    DVCtor = tsbeam_rt:get_global(<<"DataView">>),
    U8Ctor = tsbeam_rt:get_global(<<"Uint8Array">>),
    AB = tsbeam_rt:construct(ABCtor, [4]),
    DV = tsbeam_rt:construct(DVCtor, [AB]),
    U8 = tsbeam_rt:construct(U8Ctor, [AB]),
    tsbeam_rt:call_method(DV, <<"setUint16">>, [0, 16#1234, false]),
    ?assertEqual(16#12, tsbeam_js:get_prop(U8, 0)),
    ?assertEqual(16#34, tsbeam_js:get_prop(U8, 1)),

    %% Proxy + Reflect
    ProxyCtor = tsbeam_rt:get_global(<<"Proxy">>),
    Target = tsbeam_js:new_object([{<<"a">>, 10}]),
    Handler = tsbeam_js:new_object([{<<"get">>, tsbeam_rt:make_fn(fun(_, [T, K | _]) ->
        case tsbeam_js:has_prop(K, T) of
            true -> tsbeam_js:get_prop(T, K);
            false -> 404
        end
    end, <<"get">>, 2, method)}]),
    P = tsbeam_rt:construct(ProxyCtor, [Target, Handler]),
    ?assertEqual(10, tsbeam_js:get_prop(P, <<"a">>)),
    ?assertEqual(404, tsbeam_js:get_prop(P, <<"missing">>)).

%%====================================================================
%% 7. Async/Await, Promises, Event Loop Timers
%%====================================================================

async_await_and_timers_test() ->
    setup(),
    OrderCell = tsbeam_rt:cell_new([]),
    Push = fun(Tag) ->
        tsbeam_rt:cell_set(OrderCell, tsbeam_rt:cell_get(OrderCell) ++ [Tag])
    end,

    %% Verify JS sync-prefix ordering: code before first await runs synchronously!
    AsyncFn = tsbeam_rt:make_fn(fun(_, _) ->
        Push(before_await),
        P = tsbeam_builtins:promise_new(),
        tsbeam_event_loop:set_timeout(fun() ->
            Push(timer_fired),
            tsbeam_builtins:promise_resolve(P, 21)
        end, 15),
        V = tsbeam_rt:await(P),
        Push(after_await),
        V * 2
    end, <<"work">>, 0, async),

    Promise = tsbeam_rt:call(AsyncFn, undefined, []),
    %% Sync prefix MUST already have executed before call() returned!
    ?assertEqual([before_await], tsbeam_rt:cell_get(OrderCell)),

    ResCell = tsbeam_rt:cell_new(undefined),
    tsbeam_builtins:promise_then(
        Promise,
        tsbeam_rt:make_fn(fun(_, [V | _]) -> tsbeam_rt:cell_set(ResCell, V), undefined end, <<>>, 1, arrow),
        undefined
    ),
    tsbeam_event_loop:drain(),
    ?assertEqual(42, tsbeam_rt:cell_get(ResCell)),
    ?assertEqual([before_await, timer_fired, after_await], tsbeam_rt:cell_get(OrderCell)),

    %% Promise.all
    PromiseCtor = tsbeam_rt:get_global(<<"Promise">>),
    P1 = tsbeam_rt:call_method(PromiseCtor, <<"resolve">>, [10]),
    P2 = tsbeam_rt:call_method(PromiseCtor, <<"resolve">>, [20]),
    PAll = tsbeam_rt:call_method(PromiseCtor, <<"all">>, [tsbeam_js:new_array([P1, P2, 30])]),
    AllCell = tsbeam_rt:cell_new(undefined),
    tsbeam_builtins:promise_then(
        PAll,
        tsbeam_rt:make_fn(fun(_, [V | _]) -> tsbeam_rt:cell_set(AllCell, tsbeam_js:array_to_list(V)), undefined end, <<>>, 1, arrow),
        undefined
    ),
    tsbeam_event_loop:drain(),
    ?assertEqual([10, 20, 30], tsbeam_rt:cell_get(AllCell)),

    %% Top-level await on the main process (outside async_spawn) pumps event loop cleanly!
    PTimer = tsbeam_builtins:promise_new(),
    tsbeam_event_loop:set_timeout(fun() -> tsbeam_builtins:promise_resolve(PTimer, 777) end, 10),
    ?assertEqual(777, tsbeam_rt:await(PTimer)),
    ?assertEqual(888, tsbeam_rt:await(888)).

%%====================================================================
%% 8. Generators, yield*, .return() with try/finally
%%====================================================================

generators_test() ->
    setup(),
    FinallyRan = tsbeam_rt:cell_new(false),

    SubGenFn = tsbeam_rt:make_fn(fun(_, _) ->
        _ = tsbeam_rt:gen_yield(2),
        _ = tsbeam_rt:gen_yield(3),
        <<"sub_ret">>
    end, <<"sub">>, 0, generator),

    MainGenFn = tsbeam_rt:make_fn(fun(_, _) ->
        try
            A = tsbeam_rt:gen_yield(1),
            SubRet = tsbeam_rt:gen_yield_star(tsbeam_rt:call(SubGenFn, undefined, [])),
            _ = tsbeam_rt:gen_yield(tsbeam_js:add(SubRet, A)),
            <<"done_val">>
        after
            tsbeam_rt:cell_set(FinallyRan, true)
        end
    end, <<"main">>, 0, generator),

    Gen = tsbeam_rt:call(MainGenFn, undefined, []),
    R1 = tsbeam_rt:call_method(Gen, <<"next">>, []),
    ?assertEqual(1, tsbeam_js:get_prop(R1, <<"value">>)),
    ?assertEqual(false, tsbeam_js:get_prop(R1, <<"done">>)),

    R2 = tsbeam_rt:call_method(Gen, <<"next">>, [<<"!">>]),
    ?assertEqual(2, tsbeam_js:get_prop(R2, <<"value">>)),

    R3 = tsbeam_rt:call_method(Gen, <<"next">>, []),
    ?assertEqual(3, tsbeam_js:get_prop(R3, <<"value">>)),

    R4 = tsbeam_rt:call_method(Gen, <<"next">>, []),
    ?assertEqual(<<"sub_ret!">>, tsbeam_js:get_prop(R4, <<"value">>)),

    R5 = tsbeam_rt:call_method(Gen, <<"next">>, []),
    ?assertEqual(<<"done_val">>, tsbeam_js:get_prop(R5, <<"value">>)),
    ?assertEqual(true, tsbeam_js:get_prop(R5, <<"done">>)),
    ?assertEqual(true, tsbeam_rt:cell_get(FinallyRan)),

    %% Test early .return() triggers finally block cleanly
    EarlyFinally = tsbeam_rt:cell_new(false),
    EarlyGenFn = tsbeam_rt:make_fn(fun(_, _) ->
        try
            _ = tsbeam_rt:gen_yield(10),
            _ = tsbeam_rt:gen_yield(20)
        after
            tsbeam_rt:cell_set(EarlyFinally, true)
        end
    end, <<"early">>, 0, generator),
    G2 = tsbeam_rt:call(EarlyGenFn, undefined, []),
    _ = tsbeam_rt:call_method(G2, <<"next">>, []),
    RetObj = tsbeam_rt:call_method(G2, <<"return">>, [999]),
    ?assertEqual(999, tsbeam_js:get_prop(RetObj, <<"value">>)),
    ?assertEqual(true, tsbeam_js:get_prop(RetObj, <<"done">>)),
    ?assertEqual(true, tsbeam_rt:cell_get(EarlyFinally)).

%%====================================================================
%% 9. OTP Dynamic Bindings & JS Callbacks in OTP
%%====================================================================

otp_bindings_test() ->
    setup(),
    Lists = tsbeam_rt:import_otp(lists),
    Interop = tsbeam_rt:import_otp(interop),
    Ets = tsbeam_rt:import_otp(ets),
    Maps = tsbeam_rt:import_otp(maps),

    %% lists:reverse
    Rev = tsbeam_rt:call_method(Lists, <<"reverse">>, [tsbeam_js:new_array([1, 2, 3])]),
    ?assertEqual([3, 2, 1], tsbeam_js:array_to_list(Rev)),

    %% Pass a JS closure directly into OTP lists:map/2 & lists:foldl/3!
    SquareFn = tsbeam_rt:make_fn(fun(_, [X | _]) -> X * X end, <<"sq">>, 1, arrow),
    Squared = tsbeam_rt:call_method(Lists, <<"map">>, [SquareFn, tsbeam_js:new_array([2, 3, 4])]),
    ?assertEqual([4, 9, 16], tsbeam_js:array_to_list(Squared)),

    FoldFn = tsbeam_rt:make_fn(fun(_, [X, Acc | _]) -> X + Acc end, <<"add">>, 2, arrow),
    Sum = tsbeam_rt:call_method(Lists, <<"foldl">>, [FoldFn, 0, Squared]),
    ?assertEqual(29, Sum),

    %% OTP ETS from JS!
    Tbl = tsbeam_rt:call_method(Ets, <<"new">>, [
        tsbeam_rt:call_method(Interop, <<"atom">>, [<<"my_tbl">>]),
        tsbeam_js:new_array([tsbeam_rt:call_method(Interop, <<"atom">>, [<<"set">>])])
    ]),
    Row = tsbeam_rt:call_method(Interop, <<"tuple">>, [
        tsbeam_rt:call_method(Interop, <<"atom">>, [<<"answer">>]),
        42
    ]),
    ?assertEqual(true, tsbeam_rt:call_method(Ets, <<"insert">>, [Tbl, Row])),
    Found = tsbeam_rt:call_method(Ets, <<"lookup">>, [Tbl, tsbeam_rt:call_method(Interop, <<"atom">>, [<<"answer">>])]),
    FirstRow = tsbeam_js:get_prop(Found, 0),
    ?assertEqual(2, tsbeam_js:get_prop(FirstRow, <<"length">>)),
    %% Tuple destructuring / indexing + ergonomic atom === string!
    ?assertEqual(true, tsbeam_js:strict_eq(tsbeam_js:get_prop(FirstRow, 0), <<"answer">>)),
    ?assertEqual(42, tsbeam_js:get_prop(FirstRow, 1)),

    %% OTP maps:merge
    M1 = tsbeam_js:new_object([{<<"a">>, 1}]),
    M2 = tsbeam_js:new_object([{<<"b">>, 2}]),
    Merged = tsbeam_rt:call_method(Maps, <<"merge">>, [M1, M2]),
    ?assertEqual(1, tsbeam_js:get_prop(Merged, <<"a">>)),
    ?assertEqual(2, tsbeam_js:get_prop(Merged, <<"b">>)),

    %% BEAM spawn + send + receive via otp:interop!
    Me = tsbeam_rt:call_method(Interop, <<"self">>, []),
    ?assertEqual(true, tsbeam_rt:call_method(Interop, <<"isPid">>, [Me])),
    WorkerFn = tsbeam_rt:make_fn(fun(_, _) ->
        Msg = tsbeam_rt:call_method(Interop, <<"tuple">>, [
            tsbeam_rt:call_method(Interop, <<"atom">>, [<<"pong">>]),
            123
        ]),
        tsbeam_rt:call_method(Interop, <<"send">>, [Me, Msg])
    end, <<>>, 0, arrow),
    _Pid = tsbeam_rt:call_method(Interop, <<"spawn">>, [WorkerFn]),
    Got = tsbeam_rt:call_method(Interop, <<"receive">>, [2000]),
    ?assertEqual(true, tsbeam_rt:call_method(Interop, <<"isTuple">>, [Got])),
    ?assertEqual(true, tsbeam_js:strict_eq(tsbeam_js:get_prop(Got, 0), <<"pong">>)),
    ?assertEqual(123, tsbeam_js:get_prop(Got, 1)),

    %% listModules discovers hundreds of OTP 29 modules
    Mods = tsbeam_rt:call_method(Interop, <<"listModules">>, []),
    ?assert(tsbeam_js:array_len(Mods) > 200),

    %% OTP crypto + binary:encode_hex (non-UTF8 binary roundtrip!)
    Crypto = tsbeam_rt:import_otp(crypto),
    BinMod = tsbeam_rt:import_otp(binary),
    ShaAtom = tsbeam_rt:call_method(Interop, <<"atom">>, [<<"sha256">>]),
    Digest = tsbeam_rt:call_method(Crypto, <<"hash">>, [ShaAtom, <<"hello">>]),
    Hex = tsbeam_rt:call_method(BinMod, <<"encode_hex">>, [Digest]),
    ?assertEqual(<<"2CF24DBA5FB0A30E26E83B2AC5B9E29E1B161E5C1FA7425E73043362938B9824">>, Hex).

%%====================================================================
%% 10. Iteration, Spread, Templates, Errors, Async Rejection, Globals
%%====================================================================

iteration_and_misc_test() ->
    setup(),
    %% for-in keys
    Parent = tsbeam_js:new_object([{<<"p">>, 1}]),
    Child = tsbeam_js:new_object_with_proto(Parent),
    tsbeam_js:set_prop(Child, <<"c">>, 2),
    ?assertEqual([<<"c">>, <<"p">>], tsbeam_js:for_in_keys(Child)),

    %% Spread & rest
    A = tsbeam_js:new_array([1, 2]),
    tsbeam_js:array_push_spread(A, tsbeam_js:new_array([3, 4])),
    ?assertEqual([1, 2, 3, 4], tsbeam_js:array_to_list(A)),
    RestArr = tsbeam_js:array_rest(A, 2),
    ?assertEqual([3, 4], tsbeam_js:array_to_list(RestArr)),
    ?assertEqual([10, 1, 2, 3, 4, 20], tsbeam_js:spread_args([{val, 10}, {spread, A}, {val, 20}])),

    FullObj = tsbeam_js:new_object([{<<"a">>, 1}, {<<"b">>, 2}, {<<"c">>, 3}]),
    RestObj = tsbeam_js:object_rest(FullObj, [<<"b">>]),
    ?assertEqual(1, tsbeam_js:get_prop(RestObj, <<"a">>)),
    ?assertEqual(undefined, tsbeam_js:get_prop(RestObj, <<"b">>)),
    ?assertEqual(3, tsbeam_js:get_prop(RestObj, <<"c">>)),

    %% Tagged template
    TagFn = tsbeam_rt:make_fn(fun(_, [Strings, V1 | _]) ->
        S0 = tsbeam_js:get_prop(Strings, 0),
        S1 = tsbeam_js:get_prop(Strings, 1),
        tsbeam_js:concat_template([S0, <<"[">>, V1, <<"]">>, S1])
    end, <<"tag">>, 2, regular),
    ?assertEqual(<<"hi [42]!">>, tsbeam_js:tagged_template(TagFn, undefined, [<<"hi ">>, <<"!">>], [<<"hi ">>, <<"!">>], [42])),

    %% Error hierarchy & instanceof
    ErrCtor = tsbeam_rt:get_global(<<"Error">>),
    TypeErrCtor = tsbeam_rt:get_global(<<"TypeError">>),
    TE = tsbeam_rt:construct(TypeErrCtor, [<<"bad type">>]),
    ?assertEqual(true, tsbeam_js:instanceof(TE, TypeErrCtor)),
    ?assertEqual(true, tsbeam_js:instanceof(TE, ErrCtor)),
    ?assertEqual(<<"TypeError: bad type">>, tsbeam_rt:call_method(TE, <<"toString">>, [])),

    %% Rejected await caught by native try/catch
    CaughtCell = tsbeam_rt:cell_new(undefined),
    RejAsync = tsbeam_rt:make_fn(fun(_, _) ->
        P = tsbeam_builtins:promise_new(),
        tsbeam_builtins:promise_reject(P, <<"boom">>),
        try
            tsbeam_rt:await(P)
        catch
            C:R:S ->
                Err = tsbeam_rt:catch_error(C, R, S),
                tsbeam_rt:cell_set(CaughtCell, Err),
                <<"recovered">>
        end
    end, <<"rejTest">>, 0, async),
    PRes = tsbeam_rt:call(RejAsync, undefined, []),
    OutCell = tsbeam_rt:cell_new(undefined),
    tsbeam_builtins:promise_then(
        PRes,
        tsbeam_rt:make_fn(fun(_, [V | _]) -> tsbeam_rt:cell_set(OutCell, V), undefined end, <<>>, 1, arrow),
        undefined
    ),
    tsbeam_event_loop:drain(),
    ?assertEqual(<<"boom">>, tsbeam_rt:cell_get(CaughtCell)),
    ?assertEqual(<<"recovered">>, tsbeam_rt:cell_get(OutCell)),

    %% Global utils: encodeURIComponent, btoa/atob, parseInt, structuredClone, Symbol.for
    G = tsbeam_rt:global_this(),
    Enc = tsbeam_rt:call_method(G, <<"encodeURIComponent">>, [<<"hello world&a=1">>]),
    ?assertEqual(<<"hello%20world%26a%3D1">>, Enc),
    ?assertEqual(<<"hello world&a=1">>, tsbeam_rt:call_method(G, <<"decodeURIComponent">>, [Enc])),
    B64 = tsbeam_rt:call_method(G, <<"btoa">>, [<<"tsbeam">>]),
    ?assertEqual(<<"tsbeam">>, tsbeam_rt:call_method(G, <<"atob">>, [B64])),
    ?assertEqual(255, tsbeam_rt:call_method(G, <<"parseInt">>, [<<"0xff">>])),
    ?assertEqual(<<"undefined">>, tsbeam_rt:typeof_global(<<"__definitely_not_defined__">>)),

    SymCtor = tsbeam_rt:get_global(<<"Symbol">>),
    S1 = tsbeam_rt:call_method(SymCtor, <<"for">>, [<<"shared">>]),
    S2 = tsbeam_rt:call_method(SymCtor, <<"for">>, [<<"shared">>]),
    ?assertEqual(true, tsbeam_js:strict_eq(S1, S2)),
    ?assertEqual(<<"shared">>, tsbeam_rt:call_method(SymCtor, <<"keyFor">>, [S1])).

%%====================================================================
%% 11. AsyncLocalStorage Context Propagation Across Async/Timers/Then/Gen
%%====================================================================

als_propagation_test() ->
    setup(),
    Key = {tsbeam_als, test_als_id},
    tsbeam_rt:als_put(Key, <<"req-42">>),
    try
        AsyncRes = tsbeam_rt:cell_new(undefined),
        TimerRes = tsbeam_rt:cell_new(undefined),
        ThenRes = tsbeam_rt:cell_new(undefined),
        MicroRes = tsbeam_rt:cell_new(undefined),

        %% Inside async_spawn + await + timer
        AsyncFn = tsbeam_rt:make_fn(fun(_, _) ->
            P = tsbeam_builtins:promise_new(),
            tsbeam_event_loop:set_timeout(fun() ->
                tsbeam_rt:cell_set(TimerRes, tsbeam_rt:als_get(Key)),
                tsbeam_builtins:promise_resolve(P, ok)
            end, 5),
            _ = tsbeam_rt:await(P),
            tsbeam_rt:als_get(Key)
        end, <<"alsAsync">>, 0, async),
        P1 = tsbeam_rt:call(AsyncFn, undefined, []),
        tsbeam_builtins:promise_then(
            P1,
            tsbeam_rt:make_fn(fun(_, [V | _]) ->
                tsbeam_rt:cell_set(AsyncRes, V),
                tsbeam_rt:cell_set(ThenRes, tsbeam_rt:als_get(Key)),
                undefined
            end, <<>>, 1, arrow),
            undefined
        ),
        tsbeam_event_loop:queue_microtask(fun() ->
            tsbeam_rt:cell_set(MicroRes, tsbeam_rt:als_get(Key))
        end),

        %% Generator propagation
        GenFn = tsbeam_rt:make_fn(fun(_, _) -> tsbeam_rt:gen_yield(tsbeam_rt:als_get(Key)) end, <<"alsGen">>, 0, generator),
        G = tsbeam_rt:call(GenFn, undefined, []),
        GR = tsbeam_rt:call_method(G, <<"next">>, []),
        ?assertEqual(<<"req-42">>, tsbeam_js:get_prop(GR, <<"value">>)),

        %% Erase on caller before draining to prove context was captured, not leaked
        tsbeam_rt:als_erase(Key),
        tsbeam_event_loop:drain(),
        ?assertEqual(<<"req-42">>, tsbeam_rt:cell_get(AsyncRes)),
        ?assertEqual(<<"req-42">>, tsbeam_rt:cell_get(TimerRes)),
        ?assertEqual(<<"req-42">>, tsbeam_rt:cell_get(ThenRes)),
        ?assertEqual(<<"req-42">>, tsbeam_rt:cell_get(MicroRes)),
        ?assertEqual(undefined, tsbeam_rt:als_get(Key))
    after
        tsbeam_rt:als_erase(Key)
    end.

%%====================================================================
%% 12. Express JS Semantics: Function Objects, __proto__, Arguments, RegExp
%%====================================================================

express_js_semantics_test() ->
    setup(),
    %% Function as full mutable object with Object.setPrototypeOf (Express app pattern)
    App = tsbeam_rt:make_fn(fun(_, [Req, _Res | _]) -> <<"handled:", Req/binary>> end, <<"app">>, 2, regular),
    Proto = tsbeam_js:new_object([{<<"route">>, tsbeam_rt:make_fn(fun(This, [Path | _]) ->
        Prefix = tsbeam_js:get_prop(This, <<"mountpath">>),
        <<Prefix/binary, Path/binary>>
    end, <<"route">>, 1, method)}]),
    tsbeam_js:set_proto(App, Proto),
    tsbeam_js:set_prop(App, <<"mountpath">>, <<"/api">>),
    ?assertEqual(<<"handled:ok">>, tsbeam_rt:call(App, undefined, [<<"ok">>, undefined])),
    ?assertEqual(<<"/api/users">>, tsbeam_rt:call_method(App, <<"route">>, [<<"/users">>])),
    ?assertEqual(Proto, tsbeam_js:get_proto(App)),
    ?assert(lists:member(<<"route">>, tsbeam_js:for_in_keys(App))),

    %% Formal arity (fn.length === 4 for Express error middleware)
    ErrMw = tsbeam_rt:make_fn(fun(_, _Args) -> ok end, <<"errHandler">>, 4, regular),
    ?assertEqual(4, tsbeam_js:get_prop(ErrMw, <<"length">>)),

    %% Object.prototype.toString.call(arguments) === "[object Arguments]" & Array.prototype.slice.call
    ArgsObj = tsbeam_rt:make_arguments([<<"a">>, <<"b">>, <<"c">>]),
    ObjProto = tsbeam_js:get_prop(tsbeam_rt:get_global(<<"Object">>), <<"prototype">>),
    ToStr = tsbeam_js:get_prop(ObjProto, <<"toString">>),
    ?assertEqual(<<"[object Arguments]">>, tsbeam_rt:call(ToStr, ArgsObj, [])),
    ArrProto = tsbeam_js:get_prop(tsbeam_rt:get_global(<<"Array">>), <<"prototype">>),
    Slice = tsbeam_js:get_prop(ArrProto, <<"slice">>),
    Sliced = tsbeam_rt:call(Slice, ArgsObj, [1]),
    ?assertEqual([<<"b">>, <<"c">>], tsbeam_js:array_to_list(Sliced)),

    %% { __proto__: null } and __proto__ getter/setter
    NullProtoObj = tsbeam_js:new_object([{<<"__proto__">>, null}, {<<"x">>, 1}]),
    ?assertEqual(null, tsbeam_js:get_proto(NullProtoObj)),
    ?assertEqual(1, tsbeam_js:get_prop(NullProtoObj, <<"x">>)),

    %% new Function('fn', 'return function dep() { return fn.apply(this, arguments) }')
    FnCtor = tsbeam_rt:get_global(<<"Function">>),
    DepFactory = tsbeam_rt:construct(FnCtor, [<<"fn">>, <<"return function deprecated() { return fn.apply(this, arguments) }">>]),
    Orig = tsbeam_rt:make_fn(fun(_, [A, B | _]) -> A + B end, <<"sum">>, 2, regular),
    Wrapped = tsbeam_rt:call(DepFactory, undefined, [Orig]),
    ?assertEqual(7, tsbeam_rt:call(Wrapped, undefined, [3, 4])),
    ?assertEqual(2, tsbeam_js:get_prop(Wrapped, <<"length">>)),
    ?assertEqual(<<"deprecated">>, tsbeam_js:get_prop(Wrapped, <<"name">>)),

    %% RegExp JS syntax: \uXXXX, [^], [], named groups
    ReU = tsbeam_js:new_regexp(<<"^\\u0041[^]Z$">>, <<>>),
    ?assertEqual(true, tsbeam_rt:call_method(ReU, <<"test">>, [<<"A\nZ">>])),
    ReEmpty = tsbeam_js:new_regexp(<<"[]">>, <<>>),
    ?assertEqual(false, tsbeam_rt:call_method(ReEmpty, <<"test">>, [<<"a">>])),
    ReNamed = tsbeam_js:new_regexp(<<"^/items/(?<id>\\d+)$">>, <<>>),
    M = tsbeam_rt:call_method(ReNamed, <<"exec">>, [<<"/items/42">>]),
    ?assertEqual(<<"42">>, tsbeam_js:get_prop(tsbeam_js:get_prop(M, <<"groups">>), <<"id">>)),

    %% WTF-8 lone surrogates in String.fromCharCode + charCodeAt + length + surrogate-pair concat merge
    StrCtor = tsbeam_rt:get_global(<<"String">>),
    LoneSurr = tsbeam_rt:call_method(StrCtor, <<"fromCharCode">>, [16#D801]),
    ?assertEqual(<<16#ED, 16#A0, 16#81>>, LoneSurr),
    ?assertEqual(1, tsbeam_js:get_prop(LoneSurr, <<"length">>)),
    ?assertEqual(16#D801, tsbeam_rt:call_method(LoneSurr, <<"charCodeAt">>, [0])),
    HiSurr = tsbeam_rt:call_method(StrCtor, <<"fromCharCode">>, [16#D83D]),
    LoSurr = tsbeam_rt:call_method(StrCtor, <<"fromCharCode">>, [16#DC4D]),
    ?assertEqual(<<16#1F44D/utf8>>, tsbeam_js:add(HiSurr, LoSurr)),
    ?assertEqual(<<16#1F44D/utf8>>, tsbeam_js:concat_template([HiSurr, LoSurr])),

    %% Boxed primitives preserve internal primitive_value & prototypes
    BoolCtor = tsbeam_rt:get_global(<<"Boolean">>),
    NumCtor = tsbeam_rt:get_global(<<"Number">>),
    ObjCtor = tsbeam_rt:get_global(<<"Object">>),
    BB = tsbeam_rt:construct(BoolCtor, [true]),
    BN = tsbeam_rt:construct(NumCtor, [42]),
    BS = tsbeam_rt:construct(StrCtor, [<<"hi">>]),
    BSym = tsbeam_rt:call(ObjCtor, undefined, [{ts_sym, 1, <<"s">>}]),
    ?assertEqual(true, tsbeam_rt:call_method(BB, <<"valueOf">>, [])),
    ?assertEqual(42, tsbeam_rt:call_method(BN, <<"valueOf">>, [])),
    ?assertEqual(<<"hi">>, tsbeam_rt:call_method(BS, <<"valueOf">>, [])),
    ?assertEqual(<<"h">>, tsbeam_js:get_prop(BS, 0)),
    ?assertEqual(2, tsbeam_js:get_prop(BS, <<"length">>)),
    ?assertEqual(<<"[object Boolean]">>, tsbeam_rt:call(ToStr, BB, [])),
    ?assertEqual(<<"[object Symbol]">>, tsbeam_rt:call(ToStr, BSym, [])),
    %% Even after Object.setPrototypeOf(BB, String.prototype), primitive_value stays Boolean!
    tsbeam_js:set_proto(BB, tsbeam_js:get_prop(StrCtor, <<"prototype">>)),
    ?assertEqual(<<"[object Boolean]">>, tsbeam_rt:call(ToStr, BB, [])),
    #{primitive_value := true} = tsbeam_js:get_heap(element(2, BB)),

    %% Calling Boolean/Number/String without `new` inside another `new` constructor resets new.target!
    OuterCtor = tsbeam_rt:make_fn(fun(This, _) ->
        tsbeam_js:set_prop(This, <<"b">>, tsbeam_rt:call(BoolCtor, undefined, [1])),
        tsbeam_js:set_prop(This, <<"n">>, tsbeam_rt:call(NumCtor, undefined, [<<"7">>])),
        tsbeam_js:set_prop(This, <<"s">>, tsbeam_rt:call(StrCtor, undefined, [99])),
        This
    end, <<"Outer">>, 0, regular),
    OuterInst = tsbeam_rt:construct(OuterCtor, []),
    ?assertEqual(true, tsbeam_js:get_prop(OuterInst, <<"b">>)),
    ?assertEqual(7, tsbeam_js:get_prop(OuterInst, <<"n">>)),
    ?assertEqual(<<"99">>, tsbeam_js:get_prop(OuterInst, <<"s">>)).

%%====================================================================
%% 13. CJS Module Lifecycle & json_parse/1
%%====================================================================

cjs_lifecycle_test() ->
    setup(),
    Mod = 'tsbeam$mod$test_cjs_entry',
    ok = tsbeam_rt:cjs_init(Mod, <<"/app/src/index.cjs">>, [
        {<<"./helper">>, {mod, 'tsbeam$mod$test_cjs_helper', <<"/app/src/helper.cjs">>}},
        {<<"otp:lists">>, {otp, lists}}
    ]),
    ?assertEqual(<<"/app/src/index.cjs">>, tsbeam_rt:cjs_filename(Mod)),
    ?assertEqual(<<"/app/src">>, tsbeam_rt:cjs_dirname(Mod)),
    ?assertEqual(<<"/app/src/helper.cjs">>, tsbeam_rt:cjs_resolve(<<"./helper">>, Mod)),

    ReqFn = tsbeam_rt:cjs_require_fn(Mod),
    ?assertEqual(<<"/app/src/helper.cjs">>, tsbeam_rt:call_method(ReqFn, <<"resolve">>, [<<"./helper">>])),
    Lists = tsbeam_rt:call(ReqFn, undefined, [<<"otp:lists">>]),
    ?assertEqual([3, 2, 1], tsbeam_js:array_to_list(tsbeam_rt:call_method(Lists, <<"reverse">>, [tsbeam_js:new_array([1, 2, 3])]))),

    %% Missing optional require throws Error with code === "MODULE_NOT_FOUND"
    ErrCode = try
        tsbeam_rt:cjs_require(<<"nonexistent_optional_pkg">>, Mod),
        none
    catch
        throw:{ts_throw, Err} -> tsbeam_js:get_prop(Err, <<"code">>)
    end,
    ?assertEqual(<<"MODULE_NOT_FOUND">>, ErrCode),

    %% cjs_create_require(file://...) resolves relative specs via registered cjs_path_to_mod
    CreatedReq = tsbeam_rt:cjs_create_require(<<"file:///app/src/index.cjs">>),
    ?assertEqual(<<"/app/src/helper.cjs">>, tsbeam_rt:call_method(CreatedReq, <<"resolve">>, [<<"./helper">>])),
    ?assertEqual(<<"/app/src/helper.cjs">>, tsbeam_rt:call_method(CreatedReq, <<"resolve">>, [<<"./helper.cjs">>])),

    %% Non-constructable native methods reject `new` and `Reflect.construct`
    MethodFn = tsbeam_rt:make_native_fn(fun(_, _) -> undefined end, <<"log">>, 0),
    ?assertThrow({ts_throw, {ts_err, _}}, tsbeam_rt:construct(MethodFn, [])),
    Reflect = tsbeam_rt:get_global(<<"Reflect">>),
    ObjCtor = tsbeam_rt:get_global(<<"Object">>),
    ?assertThrow({ts_throw, {ts_err, _}}, tsbeam_rt:call_method(Reflect, <<"construct">>, [ObjCtor, tsbeam_js:new_array(), MethodFn])),
    ?assertThrow({ts_throw, {ts_err, _}}, tsbeam_rt:call_method(Reflect, <<"construct">>, [tsbeam_js:new_object(), tsbeam_js:new_array(), MethodFn])),

    %% json_parse/1
    Parsed = tsbeam_js:json_parse(<<"{\"mime\":\"application/json\",\"exts\":[\"json\"]}">>),
    ?assertEqual(<<"application/json">>, tsbeam_js:get_prop(Parsed, <<"mime">>)),

    _ = tsbeam_rt:cjs_finish(Mod),
    ?assertEqual(true, tsbeam_js:get_prop(tsbeam_rt:module_object(Mod), <<"loaded">>)).

%%====================================================================
%% 14. Distributed Erlang Marshaling, Handler Module Inspection & Hot Reload
%%====================================================================

tsbeam_disterl_and_reload_test() ->
    setup(),
    %% 1. Distributed Erlang wire marshaling (ZERO ETS refs on the wire!)
    MapCtor = tsbeam_rt:get_global(<<"Map">>),
    SetCtor = tsbeam_rt:get_global(<<"Set">>),
    M = tsbeam_rt:construct(MapCtor, []),
    tsbeam_rt:call_method(M, <<"set">>, [<<"k">>, 99]),
    S = tsbeam_rt:construct(SetCtor, []),
    tsbeam_rt:call_method(S, <<"add">>, [<<"tag1">>]),
    Payload = tsbeam_js:new_object([
        {<<"type">>, <<"inc">>},
        {<<"by">>, 5},
        {<<"items">>, tsbeam_js:new_array([1, <<"two">>, true, null])},
        {<<"nested">>, tsbeam_js:new_object([{<<"pid">>, self()}, {<<"big">>, {ts_bigint, 123456789012345678901234567890}}])},
        {<<"map">>, M},
        {<<"set">>, S},
        {<<"nan">>, {ts_num, nan}},
        {<<"ignoredFn">>, tsbeam_rt:make_fn(fun(_, _) -> 1 end, <<>>, 0, arrow)}
    ]),
    Wire = tsbeam_otp:to_erlang_disterl(Payload),
    %% Verify wire term is pure Erlang map with zero ts_obj / ts_arr / ts_map / ts_set / ts_fn tuples
    ?assert(is_map(Wire)),
    ?assertEqual(<<"inc">>, maps:get(<<"type">>, Wire)),
    ?assertEqual(5, maps:get(<<"by">>, Wire)),
    ?assertEqual([1, <<"two">>, true, null], maps:get(<<"items">>, Wire)),
    ?assertNot(maps:is_key(<<"ignoredFn">>, Wire)),
    %% Round-trip back to fresh JS objects on the receiving side
    Back = tsbeam_otp:from_erlang_disterl(Wire),
    ?assertEqual(<<"inc">>, tsbeam_js:get_prop(Back, <<"type">>)),
    ?assertEqual(5, tsbeam_js:get_prop(Back, <<"by">>)),
    ?assertEqual([1, <<"two">>, true, null], tsbeam_js:array_to_list(tsbeam_js:get_prop(Back, <<"items">>))),
    ?assertEqual(self(), tsbeam_js:get_prop(tsbeam_js:get_prop(Back, <<"nested">>), <<"pid">>)),
    ?assertEqual({ts_bigint, 123456789012345678901234567890}, tsbeam_js:get_prop(tsbeam_js:get_prop(Back, <<"nested">>), <<"big">>)),
    ?assertEqual(99, tsbeam_rt:call_method(tsbeam_js:get_prop(Back, <<"map">>), <<"get">>, [<<"k">>])),
    ?assertEqual(true, tsbeam_rt:call_method(tsbeam_js:get_prop(Back, <<"set">>), <<"has">>, [<<"tag1">>])),
    ?assertEqual({ts_num, nan}, tsbeam_js:get_prop(Back, <<"nan">>)),
    %% Native Erlang atoms & tuples arrive cleanly without otp:interop
    ?assertEqual(<<"ok">>, tsbeam_otp:from_erlang_disterl(ok)),
    TupArr = tsbeam_otp:from_erlang_disterl({reply, 42}),
    ?assertEqual([<<"reply">>, 42], tsbeam_js:array_to_list(TupArr)),

    %% 2. get_mod_atom_for_fn & get_mod_atom_for_handler
    TestFn = tsbeam_rt:make_fn(fun(_, _) -> 1 end, <<"f">>, 0, method),
    ?assertEqual({ok, tsbeam_core_tests}, tsbeam_rt:get_mod_atom_for_fn(TestFn)),
    MfaFn = tsbeam_rt:make_fn_mfa('tsbeam$mod$counter_ts_1234', handle_call, {}, <<"handleCall">>, 3, method),
    ?assertEqual({ok, 'tsbeam$mod$counter_ts_1234'}, tsbeam_rt:get_mod_atom_for_fn(MfaFn)),
    HandlerObj = tsbeam_js:new_object([{<<"handleCall">>, MfaFn}]),
    ?assertEqual({ok, 'tsbeam$mod$counter_ts_1234'}, tsbeam_rt:get_mod_atom_for_handler(HandlerObj)),
    ?assert(erlang:function_exported(tsbeam_rt, reload_module, 1)),
    ?assert(erlang:function_exported(tsbeam_rt, import_tsbeam, 1)).

%%====================================================================
%% 15. Wave 2 Perf Paths: Proto Cache Invalidation, Fast JSON, Fast String
%%====================================================================

wave2_perf_correctness_test() ->
    setup(),
    %% 1. Prototype cache invalidation across 2 levels (Grand -> Parent -> Child)
    Grand = tsbeam_js:new_object([{<<"val">>, 1}]),
    Parent = tsbeam_js:new_object_with_proto(Grand),
    Child = tsbeam_js:new_object_with_proto(Parent),
    %% Warm proto cache for Child -> Parent -> Grand
    ?assertEqual(1, tsbeam_js:get_prop(Child, <<"val">>)),
    ?assertEqual(undefined, tsbeam_js:get_prop(Child, <<"later">>)),
    %% Mutate Grand after caching
    tsbeam_js:set_prop(Grand, <<"val">>, 2),
    tsbeam_js:set_prop(Grand, <<"later">>, <<"added">>),
    ?assertEqual(2, tsbeam_js:get_prop(Child, <<"val">>)),
    ?assertEqual(<<"added">>, tsbeam_js:get_prop(Child, <<"later">>)),
    %% Shadow on Parent, then delete from Parent
    tsbeam_js:set_prop(Parent, <<"val">>, 3),
    ?assertEqual(3, tsbeam_js:get_prop(Child, <<"val">>)),
    tsbeam_js:del_prop(Parent, <<"val">>),
    ?assertEqual(2, tsbeam_js:get_prop(Child, <<"val">>)),
    %% Setter-only accessor on prototype must return undefined without crashing
    tsbeam_js:define_setter(Parent, <<"writeOnly">>, tsbeam_rt:make_fn(fun(_, _) -> undefined end, <<>>, 1, method)),
    ?assertEqual(undefined, tsbeam_js:get_prop(Child, <<"writeOnly">>)),

    %% 2. Fast JSON.parse & JSON.stringify edge cases
    Json = tsbeam_rt:get_global(<<"JSON">>),
    Parsed = tsbeam_rt:call_method(Json, <<"parse">>, [<<"{\"z\":1,\"a\":[10,true,null,\"hi\"],\"z\":2}">>]),
    ?assertEqual(2, tsbeam_js:get_prop(Parsed, <<"z">>)),
    ?assertEqual([<<"z">>, <<"a">>], tsbeam_js:own_enumerable_keys(Parsed)),
    Str = tsbeam_rt:call_method(Json, <<"stringify">>, [Parsed]),
    ?assertEqual(<<"{\"z\":2,\"a\":[10,true,null,\"hi\"]}">>, Str),
    %% Trailing garbage rejected
    ?assertThrow({ts_throw, {ts_err, _}}, tsbeam_rt:call_method(Json, <<"parse">>, [<<"123 extra">>])),
    %% Integer-index key sorting in fast JSON.stringify
    NumKeyObj = tsbeam_js:new_object([{<<"b">>, 1}, {<<"2">>, 2}, {<<"0">>, 0}, {<<"a">>, 3}]),
    ?assertEqual(<<"{\"0\":0,\"2\":2,\"b\":1,\"a\":3}">>, tsbeam_rt:call_method(Json, <<"stringify">>, [NumKeyObj])),
    %% Custom toJSON, getter, non-enumerable, setter-only
    CustomObj = tsbeam_js:new_object([{<<"keep">>, 1}, {<<"skip">>, undefined}]),
    tsbeam_js:define_property(CustomObj, <<"hidden">>, #{value => 99, enumerable => false, writable => true, configurable => true}),
    tsbeam_js:define_getter(CustomObj, <<"dyn">>, tsbeam_rt:make_fn(fun(_, _) -> 42 end, <<>>, 0, method)),
    tsbeam_js:define_setter(CustomObj, <<"setOnly">>, tsbeam_rt:make_fn(fun(_, _) -> undefined end, <<>>, 1, method)),
    ?assertEqual(<<"{\"keep\":1,\"dyn\":42}">>, tsbeam_rt:call_method(Json, <<"stringify">>, [CustomObj])),
    ToJsonObj = tsbeam_js:new_object([
        {<<"toJSON">>, tsbeam_rt:make_fn(fun(_, _) -> <<"custom">> end, <<"toJSON">>, 0, method)}
    ]),
    ?assertEqual(<<"\"custom\"">>, tsbeam_rt:call_method(Json, <<"stringify">>, [ToJsonObj])),

    %% 3. Fast String methods (ASCII + overlapping lastIndexOf + Unicode)
    ?assertEqual(1, tsbeam_rt:call_method(<<"aaa">>, <<"lastIndexOf">>, [<<"aa">>, 2])),
    ?assertEqual(0, tsbeam_rt:call_method(<<"aaa">>, <<"lastIndexOf">>, [<<"aa">>, 0])),
    ?assertEqual(true, tsbeam_rt:call_method(<<"hello/world">>, <<"startsWith">>, [<<"hello">>])),
    ?assertEqual(true, tsbeam_rt:call_method(<<"hello/world">>, <<"endsWith">>, [<<"world">>])),
    ?assertEqual(<<"hello">>, tsbeam_rt:call_method(<<"HELLO">>, <<"toLowerCase">>, [])),
    ?assertEqual(<<"café"/utf8>>, tsbeam_rt:call_method(<<"CAFÉ"/utf8>>, <<"toLowerCase">>, [])),
    ?assertEqual(97, tsbeam_rt:call_method(<<"abc">>, <<"charCodeAt">>, [0])),
    ?assertEqual({ts_num, nan}, tsbeam_rt:call_method(<<"abc">>, <<"charCodeAt">>, [5])),
    ?assertEqual(<<>>, tsbeam_rt:call_method(<<"abc">>, <<"charAt">>, [-1])),

    %% 4. RegExp negated surrogate class & DataView bounds checks
    ReNegSurr = tsbeam_js:new_regexp(<<"[^\\uD800-\\uDFFF]+">>, <<>>),
    ?assertEqual(true, tsbeam_rt:call_method(ReNegSurr, <<"test">>, [<<"hello">>])),
    ?assertEqual(true, tsbeam_rt:call_method(ReNegSurr, <<"test">>, [<<"123\n456">>])),
    ABCtor = tsbeam_rt:get_global(<<"ArrayBuffer">>),
    DVCtor = tsbeam_rt:get_global(<<"DataView">>),
    Ab = tsbeam_rt:construct(ABCtor, [4]),
    Dv = tsbeam_rt:construct(DVCtor, [Ab]),
    tsbeam_rt:call_method(Dv, <<"setUint32">>, [0, 16#01020304, false]),
    ?assertEqual(16#01020304, tsbeam_rt:call_method(Dv, <<"getUint32">>, [0, false])),
    ?assertThrow({ts_throw, {ts_err, _}}, tsbeam_rt:call_method(Dv, <<"getUint32">>, [1, false])),
    ?assertThrow({ts_throw, {ts_err, _}}, tsbeam_rt:call_method(Dv, <<"getUint8">>, [-1])),
    ?assertThrow({ts_throw, {ts_err, _}}, tsbeam_rt:call_method(Dv, <<"setUint32">>, [2, 0, false])).

%%====================================================================
%% 16. 16-Core Concurrency Stress Tests (Atomic Cells, Array.push, Isolation)
%%====================================================================

concurrency_16core_test() ->
    setup(),
    Parent = self(),
    Workers = 16,
    Iters = 1000,

    %% 1. 16 parallel processes x 1,000 atomic cell_post_incr -> exact 16,000 unique values 0..15999
    PostCell = tsbeam_rt:cell_new(0),
    PreCell = tsbeam_rt:cell_new(0),
    AddCell = tsbeam_rt:cell_new(0),
    lists:foreach(
        fun(W) ->
            spawn_link(fun() ->
                Seen = [
                    begin
                        Old = tsbeam_rt:cell_post_incr(PostCell, 1),
                        _ = tsbeam_rt:cell_pre_incr(PreCell, 1),
                        _ = tsbeam_rt:cell_add_assign(AddCell, 3),
                        Old
                    end || _ <- lists:seq(1, Iters)
                ],
                Parent ! {cell_done, W, Seen}
            end)
        end,
        lists:seq(1, Workers)
    ),
    AllOlds = lists:flatmap(
        fun(_) ->
            receive {cell_done, _, S} -> S after 5000 -> error(cell_stress_timeout) end
        end,
        lists:seq(1, Workers)
    ),
    ?assertEqual(Workers * Iters, tsbeam_rt:cell_get(PostCell)),
    ?assertEqual(Workers * Iters, tsbeam_rt:cell_get(PreCell)),
    ?assertEqual(Workers * Iters * 3, tsbeam_rt:cell_get(AddCell)),
    ?assertEqual(lists:seq(0, Workers * Iters - 1), lists:sort(AllOlds)),

    %% Non-integer & IEEE-754 boundary semantics for atomic cell helpers
    StrCell = tsbeam_rt:cell_new(<<"a">>),
    ?assertEqual(<<"a1">>, tsbeam_rt:cell_add_assign(StrCell, 1)),
    NumStrCell = tsbeam_rt:cell_new(<<"5">>),
    ?assertEqual(5, tsbeam_rt:cell_post_incr(NumStrCell, 1)),
    ?assertEqual(6, tsbeam_rt:cell_get(NumStrCell)),
    FltCell = tsbeam_rt:cell_new(1.5),
    ?assertEqual(1.5, tsbeam_rt:cell_post_incr(FltCell, 1)),
    ?assertEqual(2.5, tsbeam_rt:cell_get(FltCell)),
    BigCell = tsbeam_rt:cell_new({ts_bigint, 10}),
    ?assertEqual({ts_bigint, 10}, tsbeam_rt:cell_post_incr(BigCell, 1)),
    ?assertEqual({ts_bigint, 12}, tsbeam_rt:cell_pre_incr(BigCell, 1)),
    MaxSafeCell = tsbeam_rt:cell_new(9007199254740991),
    Rolled = tsbeam_rt:cell_pre_incr(MaxSafeCell, 1),
    ?assert(is_float(Rolled)),

    %% 2. 16 parallel processes x 1,000 atomic Array.prototype.push -> exact 16,000 elements, 0 lost slots
    Arr = tsbeam_js:new_array(),
    lists:foreach(
        fun(W) ->
            spawn_link(fun() ->
                Base = (W - 1) * Iters,
                lists:foreach(
                    fun(I) ->
                        _ = tsbeam_rt:call_method(Arr, <<"push">>, [Base + I])
                    end,
                    lists:seq(0, Iters - 1)
                ),
                Parent ! {arr_done, W}
            end)
        end,
        lists:seq(1, Workers)
    ),
    lists:foreach(
        fun(_) ->
            receive {arr_done, _} -> ok after 5000 -> error(arr_stress_timeout) end
        end,
        lists:seq(1, Workers)
    ),
    ?assertEqual(Workers * Iters, tsbeam_js:array_len(Arr)),
    ArrList = tsbeam_js:array_to_list(Arr),
    ?assertEqual(lists:seq(0, Workers * Iters - 1), lists:sort(ArrList)),

    %% Multi-arg atomic push across 16 parallel processes (500 x 2-elem pushes each = 16,000)
    Arr2 = tsbeam_js:new_array(),
    lists:foreach(
        fun(W) ->
            spawn_link(fun() ->
                Base = (W - 1) * Iters,
                lists:foreach(
                    fun(K) ->
                        Idx = Base + K * 2,
                        _ = tsbeam_rt:call_method(Arr2, <<"push">>, [Idx, Idx + 1])
                    end,
                    lists:seq(0, (Iters div 2) - 1)
                ),
                Parent ! {arr2_done, W}
            end)
        end,
        lists:seq(1, Workers)
    ),
    lists:foreach(
        fun(_) ->
            receive {arr2_done, _} -> ok after 5000 -> error(arr2_stress_timeout) end
        end,
        lists:seq(1, Workers)
    ),
    ?assertEqual(Workers * Iters, tsbeam_js:array_len(Arr2)),
    ?assertEqual(lists:seq(0, Workers * Iters - 1), lists:sort(tsbeam_js:array_to_list(Arr2))),

    %% 3. run_isolated/1 & run_isolated/2 fault isolation (sync throw, Erlang error, async rejection)
    ?assertEqual({ok, 42}, tsbeam_rt:run_isolated(fun() -> 42 end)),
    {error, SyncErr} = tsbeam_rt:run_isolated(fun() ->
        tsbeam_rt:throw_js(tsbeam_rt:make_error(<<"Error">>, <<"boom_sync">>))
    end),
    ?assertEqual(<<"boom_sync">>, tsbeam_js:get_prop(SyncErr, <<"message">>)),
    {error, ErlErr} = tsbeam_rt:run_isolated(fun() -> erlang:error(bad_stuff) end),
    ?assert(tsbeam_js:is_object_like(ErlErr)),

    AsyncErrCell = tsbeam_rt:cell_new(undefined),
    {ok, _P} = tsbeam_rt:run_isolated(
        fun() ->
            tsbeam_rt:async_spawn(fun() ->
                tsbeam_rt:throw_js(tsbeam_rt:make_error(<<"Error">>, <<"boom_async">>))
            end)
        end,
        fun(Err) -> tsbeam_rt:cell_set(AsyncErrCell, tsbeam_js:get_prop(Err, <<"message">>)) end
    ),
    tsbeam_event_loop:drain(),
    ?assertEqual(<<"boom_async">>, tsbeam_rt:cell_get(AsyncErrCell)),

    %% 4. Parallel worker processes resolving Promises directly (no post_callback hop!)
    SumCell = tsbeam_rt:cell_new(0),
    Tasks = [
        tsbeam_rt:async_spawn(fun() ->
            P = tsbeam_builtins:promise_new(),
            spawn(fun() -> tsbeam_builtins:promise_resolve(P, I) end),
            V = tsbeam_rt:await(P),
            tsbeam_rt:cell_add_assign(SumCell, V)
        end) || I <- lists:seq(1, 64)
    ],
    AllP = tsbeam_rt:call_method(tsbeam_rt:get_global(<<"Promise">>), <<"all">>, [tsbeam_js:new_array(Tasks)]),
    DoneCell = tsbeam_rt:cell_new(false),
    tsbeam_builtins:promise_attach_erl(AllP, fun(fulfilled, _) -> tsbeam_rt:cell_set(DoneCell, true) end),
    tsbeam_event_loop:drain(),
    ?assertEqual(true, tsbeam_rt:cell_get(DoneCell)),
    ?assertEqual(2080, tsbeam_rt:cell_get(SumCell)).

%%====================================================================
%% 17. Zero-List-Alloc call0..3 / call_method0..3 & str_len Fast Paths
%%====================================================================

arity_fast_dispatch_test() ->
    setup(),
    %% 1. call0..3
    F0 = tsbeam_rt:make_fn(fun(_, []) -> 7 end, <<"f0">>, 0, arrow),
    F1 = tsbeam_rt:make_fn(fun(_, [A]) -> A * 2 end, <<"f1">>, 1, arrow),
    F2 = tsbeam_rt:make_fn(fun(_, [A, B]) -> A + B end, <<"f2">>, 2, arrow),
    F3 = tsbeam_rt:make_fn(fun(_, [A, B, C]) -> A + B + C end, <<"f3">>, 3, arrow),
    ?assertEqual(7, tsbeam_rt:call0(F0, undefined)),
    ?assertEqual(10, tsbeam_rt:call1(F1, undefined, 5)),
    ?assertEqual(9, tsbeam_rt:call2(F2, undefined, 4, 5)),
    ?assertEqual(15, tsbeam_rt:call3(F3, undefined, 4, 5, 6)),

    %% 2. Array call_method0..3 fast paths
    Arr = tsbeam_js:new_array([10]),
    ?assertEqual(2, tsbeam_rt:call_method1(Arr, <<"push">>, 20)),
    ?assertEqual(4, tsbeam_rt:call_method2(Arr, <<"push">>, 30, 40)),
    ?assertEqual(7, tsbeam_rt:call_method3(Arr, <<"push">>, 50, 60, 70)),
    ?assertEqual(70, tsbeam_rt:call_method0(Arr, <<"pop">>)),
    ?assertEqual(<<"10,20,30,40,50,60">>, tsbeam_rt:call_method0(Arr, <<"join">>)),
    ?assertEqual(<<"10-20-30-40-50-60">>, tsbeam_rt:call_method1(Arr, <<"join">>, <<"-">>)),
    ?assertEqual(true, tsbeam_rt:call_method1(Arr, <<"includes">>, 30)),
    ?assertEqual(false, tsbeam_rt:call_method1(Arr, <<"includes">>, 999)),
    ?assertEqual(2, tsbeam_rt:call_method1(Arr, <<"indexOf">>, 30)),
    ?assertEqual([20, 30], tsbeam_js:array_to_list(tsbeam_rt:call_method2(Arr, <<"slice">>, 1, 3))),
    ?assertEqual([50, 60], tsbeam_js:array_to_list(tsbeam_rt:call_method1(Arr, <<"slice">>, 4))),

    %% 3. String call_method0..2 & str_len / get_prop(Bin, <<"length">>)
    ?assertEqual(5, tsbeam_js:str_len(<<"hello">>)),
    ?assertEqual(5, tsbeam_js:get_prop(<<"hello">>, <<"length">>)),
    ?assertEqual(<<"hello">>, tsbeam_rt:call_method0(<<"HELLO">>, <<"toLowerCase">>)),
    ?assertEqual(<<"HELLO">>, tsbeam_rt:call_method0(<<"hello">>, <<"toUpperCase">>)),
    ?assertEqual(<<"hi">>, tsbeam_rt:call_method0(<<"  hi \t\n">>, <<"trim">>)),
    ?assertEqual(<<"hi  ">>, tsbeam_rt:call_method0(<<"  hi  ">>, <<"trimStart">>)),
    ?assertEqual(<<"  hi">>, tsbeam_rt:call_method0(<<"  hi  ">>, <<"trimEnd">>)),
    ?assertEqual(101, tsbeam_rt:call_method1(<<"hello">>, <<"charCodeAt">>, 1)),
    ?assertEqual(<<"e">>, tsbeam_rt:call_method1(<<"hello">>, <<"charAt">>, 1)),
    ?assertEqual(<<"ell">>, tsbeam_rt:call_method2(<<"hello">>, <<"slice">>, 1, 4)),
    ?assertEqual(<<"llo">>, tsbeam_rt:call_method1(<<"hello">>, <<"slice">>, 2)),
    ?assertEqual(2, tsbeam_rt:call_method1(<<"hello">>, <<"indexOf">>, <<"ll">>)),
    ?assertEqual(3, tsbeam_rt:call_method2(<<"banana">>, <<"indexOf">>, <<"an">>, 2)),
    ?assertEqual(true, tsbeam_rt:call_method1(<<"hello">>, <<"includes">>, <<"ell">>)),
    ?assertEqual(true, tsbeam_rt:call_method1(<<"hello">>, <<"startsWith">>, <<"he">>)),
    ?assertEqual(true, tsbeam_rt:call_method1(<<"hello">>, <<"endsWith">>, <<"lo">>)),
    ?assertEqual([<<"a">>, <<"b">>, <<"c">>], tsbeam_js:array_to_list(tsbeam_rt:call_method1(<<"a/b/c">>, <<"split">>, <<"/">>))),
    ?assertEqual([<<"a">>, <<"b">>], tsbeam_js:array_to_list(tsbeam_rt:call_method2(<<"a/b/c">>, <<"split">>, <<"/">>, 2))),

    %% 4. Monkey-patching Array.prototype / String.prototype invalidates fast paths cleanly
    StrProto = tsbeam_rt:get_state({proto, string}, undefined),
    tsbeam_js:set_prop(StrProto, <<"trim">>, tsbeam_rt:make_fn(fun(_, _) -> <<"patched">> end, <<"trim">>, 0, method)),
    ?assertEqual(<<"patched">>, tsbeam_rt:call_method0(<<"  hi  ">>, <<"trim">>)).

wave11_express_ws_fixes_test() ->
    tsbeam_rt:reset(),

    %% 1. ws@8.21.3 blocker (#272): generic Object.defineProperty({enumerable: true})
    %%    on an existing accessor MUST preserve its getter/setter (ECMAScript 10.1.6.3)
    FooCtor = tsbeam_rt:make_fn(fun(This, _) -> This end, <<"Foo">>, 0, regular),
    FooCls = tsbeam_js:create_class(<<"Foo">>, FooCtor, undefined),
    FooProto = tsbeam_js:get_prop(FooCls, <<"prototype">>),
    Getter = tsbeam_rt:make_fn(fun(This, _) -> tsbeam_js:get_prop(This, <<"_rs">>) end, <<"get readyState">>, 0, method),
    tsbeam_js:define_accessor(FooCls, <<"readyState">>, get, Getter, false),
    tsbeam_js:define_property(FooProto, <<"readyState">>, #{enumerable => true}),
    Inst = tsbeam_rt:construct(FooCls, []),
    tsbeam_js:set_prop(Inst, <<"_rs">>, 1),
    ?assertEqual(1, tsbeam_js:get_prop(Inst, <<"readyState">>)),
    Desc = tsbeam_js:get_own_property_descriptor(FooProto, <<"readyState">>),
    ?assertEqual(true, tsbeam_js:get_prop(Desc, <<"enumerable">>)),
    ?assertEqual(Getter, tsbeam_js:get_prop(Desc, <<"get">>)),
    %% Generic descriptor on existing data property preserves value/writable
    DataObj = tsbeam_js:new_object([{<<"x">>, 42}]),
    tsbeam_js:define_property(DataObj, <<"x">>, #{enumerable => false}),
    ?assertEqual(42, tsbeam_js:get_prop(DataObj, <<"x">>)),
    DataDesc = tsbeam_js:get_own_property_descriptor(DataObj, <<"x">>),
    ?assertEqual(false, tsbeam_js:get_prop(DataDesc, <<"enumerable">>)),
    ?assertEqual(true, tsbeam_js:get_prop(DataDesc, <<"writable">>)),
    %% Converting configurable accessor -> data descriptor replaces cleanly
    tsbeam_js:define_property(FooProto, <<"readyState">>, #{value => 99}),
    ?assertEqual(99, tsbeam_js:get_prop(Inst, <<"readyState">>)),

    %% 2. express@5.2.1 blocker (#267): 32 concurrent BEAM procs sharing one global /g RegExp
    %%    must have isolated per-process lastIndex with 0 race errors!
    ParamRe = tsbeam_js:new_regexp(<<";\\s*([a-z]+)=([a-z0-9]+)">>, <<"g">>),
    Header = <<"text/plain; charset=utf8; boundary=abc">>,
    Self = self(),
    Workers = [spawn_link(fun() ->
        Ok = lists:all(fun(_) ->
            tsbeam_js:set_prop(ParamRe, <<"lastIndex">>, 10),
            M1 = tsbeam_rt:call_method1(ParamRe, <<"exec">>, Header),
            M2 = tsbeam_rt:call_method1(ParamRe, <<"exec">>, Header),
            M3 = tsbeam_rt:call_method1(ParamRe, <<"exec">>, Header),
            M1 =/= null andalso
            tsbeam_js:get_prop(M1, <<"index">>) =:= 10 andalso
            tsbeam_js:get_prop(M1, 1) =:= <<"charset">> andalso
            tsbeam_js:get_prop(M1, 2) =:= <<"utf8">> andalso
            M2 =/= null andalso
            tsbeam_js:get_prop(M2, <<"index">>) =:= 24 andalso
            tsbeam_js:get_prop(M2, 1) =:= <<"boundary">> andalso
            tsbeam_js:get_prop(M2, 2) =:= <<"abc">> andalso
            M3 =:= null andalso
            tsbeam_js:get_prop(ParamRe, <<"lastIndex">>) =:= 0
        end, lists:seq(1, 100)),
        Self ! {re_done, self(), Ok}
    end) || _ <- lists:seq(1, 16)],
    Results = [receive {re_done, P, Ok} -> Ok end || P <- Workers],
    ?assert(lists:all(fun(X) -> X =:= true end, Results)),

    %% RegExp.lastIndex edge cases + fast regexp_test + named groups + Unicode + monkey-patch
    tsbeam_js:set_prop(ParamRe, <<"lastIndex">>, undefined),
    ?assertEqual(undefined, tsbeam_js:get_prop(ParamRe, <<"lastIndex">>)),
    tsbeam_js:set_prop(ParamRe, <<"lastIndex">>, 0),
    ?assertEqual(true, tsbeam_rt:call_method1(ParamRe, <<"test">>, Header)),
    ?assertEqual(24, tsbeam_js:get_prop(ParamRe, <<"lastIndex">>)),
    ?assertEqual(true, tsbeam_rt:call_method1(ParamRe, <<"test">>, Header)),
    ?assertEqual(38, tsbeam_js:get_prop(ParamRe, <<"lastIndex">>)),
    ?assertEqual(false, tsbeam_rt:call_method1(ParamRe, <<"test">>, Header)),
    ?assertEqual(0, tsbeam_js:get_prop(ParamRe, <<"lastIndex">>)),
    NonGlobal = tsbeam_js:new_regexp(<<"foo">>, <<>>),
    ?assertEqual(true, tsbeam_rt:call_method1(NonGlobal, <<"test">>, <<"bar foo baz">>)),
    ?assertEqual(false, tsbeam_rt:call_method1(NonGlobal, <<"test">>, <<"bar baz">>)),
    NamedRe = tsbeam_js:new_regexp(<<"(?<k>[a-z]+)=(?<v>[0-9]+)">>, <<"g">>),
    NM = tsbeam_rt:call_method1(NamedRe, <<"exec">>, <<"a=1 b=22">>),
    NG = tsbeam_js:get_prop(NM, <<"groups">>),
    ?assertEqual(<<"a">>, tsbeam_js:get_prop(NG, <<"k">>)),
    ?assertEqual(<<"1">>, tsbeam_js:get_prop(NG, <<"v">>)),
    UniRe = tsbeam_js:new_regexp(<<"world">>, <<"g">>),
    UM = tsbeam_rt:call_method1(UniRe, <<"exec">>, <<"héllo world"/utf8>>),
    ?assertEqual(6, tsbeam_js:get_prop(UM, <<"index">>)),
    ?assertEqual(11, tsbeam_js:get_prop(UniRe, <<"lastIndex">>)),

    %% 3. O(1) capture_als fast mode + als_put/als_get/als_erase
    tsbeam_rt:als_enable_fast_mode(),
    ?assertEqual([], tsbeam_rt:capture_als()),
    tsbeam_rt:als_put({tsbeam_als, k1}, <<"v1">>),
    ?assertEqual(<<"v1">>, tsbeam_rt:als_get({tsbeam_als, k1})),
    ?assertEqual([{{tsbeam_als, k1}, <<"v1">>}], tsbeam_rt:capture_als()),
    ?assertEqual(<<"v2">>, tsbeam_rt:with_als([{{tsbeam_als, k1}, <<"v2">>}], fun() ->
        tsbeam_rt:als_get({tsbeam_als, k1})
    end)),
    ?assertEqual(<<"v1">>, tsbeam_rt:als_get({tsbeam_als, k1})),
    ?assertEqual(<<"v1">>, tsbeam_rt:als_erase({tsbeam_als, k1})),
    ?assertEqual([], tsbeam_rt:capture_als()),

    %% 4. fn_lite + lazy clean arrays + resolve_fn_call/1
    {ts_fn, FRef} = LiteFn = tsbeam_rt:make_fn(fun(This, [A, B]) ->
        Base = case This of undefined -> 0; N when is_integer(N) -> N; _ -> 0 end,
        Base + A + B
    end, <<"adder">>, 2, regular),
    ?assertEqual(2, tsbeam_js:get_prop(LiteFn, <<"length">>)),
    ?assertEqual(<<"adder">>, tsbeam_js:get_prop(LiteFn, <<"name">>)),
    ?assertMatch({ok, regular, {fun2, _}}, tsbeam_rt:resolve_fn_call(FRef)),
    ?assertEqual(15, tsbeam_rt:call_method(LiteFn, <<"call">>, [10, 2, 3])),
    tsbeam_js:set_prop(LiteFn, <<"tag">>, <<"ok">>),
    ?assertEqual(<<"ok">>, tsbeam_js:get_prop(LiteFn, <<"tag">>)),
    ?assertMatch({ok, regular, {fun2, _}}, tsbeam_rt:resolve_fn_call(FRef)),
    CleanArr = tsbeam_js:new_array([1, 2]),
    ?assertEqual(tsbeam_rt:get_state({proto, array}, undefined), tsbeam_js:get_proto(CleanArr)),
    ?assertEqual([<<"0">>, <<"1">>, <<"length">>], tsbeam_js:own_keys(CleanArr)),
    ?assertEqual([], tsbeam_js:own_symbol_keys(CleanArr)),

    %% RegExp.prototype.exec monkey-patch invalidates re_proto fast path cleanly
    ReProto = tsbeam_rt:get_state({proto, regexp}, undefined),
    tsbeam_js:set_prop(ReProto, <<"exec">>, tsbeam_rt:make_fn(fun(_, _) -> <<"patched_re">> end, <<"exec">>, 1, method)),
    ?assertEqual(<<"patched_re">>, tsbeam_rt:call_method1(NonGlobal, <<"exec">>, <<"foo">>)).

req_arena_test() ->
    tsbeam_rt:reset(),

    %% 1. Zero-leak synchronous arena reuse (including primitive writes to global cell!)
    GlobalCounter = tsbeam_rt:cell_new(0),
    GlobalCache = tsbeam_js:new_object([{<<"hits">>, 0}]),
    HeapBefore = ets:info(tsbeam_heap, size),
    ArrBefore = ets:info(tsbeam_arr_len, size),
    lists:foreach(
        fun(N) ->
            ok = tsbeam_rt:begin_req_arena(),
            try
                Obj = tsbeam_js:new_object([{<<"n">>, N}]),
                ?assert(tsbeam_rt:is_local_ref(Obj)),
                tsbeam_js:set_prop(Obj, <<"tag">>, <<"ok">>),
                ?assertEqual(<<"ok">>, tsbeam_js:get_prop(Obj, <<"tag">>)),
                Arr = tsbeam_js:new_array([1, 2, 3]),
                ?assertEqual(4, tsbeam_rt:call_method1(Arr, <<"push">>, 4)),
                ?assertEqual(<<"1,2,3,4">>, tsbeam_rt:call_method0(Arr, <<"join">>)),
                Fn = tsbeam_rt:make_fn(fun(_, [X]) -> X * 2 end, <<"dbl">>, 1, arrow),
                ?assertEqual(1, tsbeam_js:get_prop(Fn, <<"length">>)),
                ?assertEqual(N * 2, tsbeam_rt:call1(Fn, undefined, N)),
                LocalCell = tsbeam_rt:cell_new(10),
                ?assertEqual(11, tsbeam_rt:cell_pre_incr(LocalCell, 1)),
                Parsed = tsbeam_builtins:json_parse(<<"{\"a\":[1,2]}">>, undefined),
                ?assertEqual(<<"{\"a\":[1,2]}">>, tsbeam_builtins:json_stringify(Parsed, undefined, undefined)),
                %% Primitive writes to global cell/obj MUST NOT taint the arena!
                _ = tsbeam_rt:cell_post_incr(GlobalCounter, 1),
                tsbeam_js:set_prop(GlobalCache, <<"hits">>, N)
            after
                tsbeam_rt:end_req_arena(false)
            end
        end,
        lists:seq(1, 200)
    ),
    ?assertEqual(200, tsbeam_rt:cell_get(GlobalCounter)),
    ?assertEqual(200, tsbeam_js:get_prop(GlobalCache, <<"hits">>)),
    ?assertEqual(HeapBefore, ets:info(tsbeam_heap, size)),
    ?assertEqual(ArrBefore, ets:info(tsbeam_arr_len, size)),

    %% 2. Escape safety: local obj/fn written to global object survives worker process exit!
    Self = self(),
    EscWorker = spawn(fun() ->
        ok = tsbeam_rt:begin_req_arena(),
        Child = tsbeam_js:new_object([{<<"v">>, 777}]),
        Parent = tsbeam_js:new_object([{<<"child">>, Child}]),
        Fn = tsbeam_rt:make_fn(fun(_, [X]) -> X + 1 end, <<"inc">>, 1, arrow),
        tsbeam_js:set_prop(GlobalCache, <<"saved">>, Parent),
        tsbeam_js:set_prop(GlobalCache, <<"fn">>, Fn),
        ok = tsbeam_rt:end_req_arena(false),
        Self ! esc_done
    end),
    MRef1 = erlang:monitor(process, EscWorker),
    receive esc_done -> ok end,
    receive {'DOWN', MRef1, process, EscWorker, _} -> ok end,
    SavedParent = tsbeam_js:get_prop(GlobalCache, <<"saved">>),
    SavedChild = tsbeam_js:get_prop(SavedParent, <<"child">>),
    ?assertEqual(777, tsbeam_js:get_prop(SavedChild, <<"v">>)),
    ?assertEqual(42, tsbeam_rt:call1(tsbeam_js:get_prop(GlobalCache, <<"fn">>), undefined, 41)),

    %% 3. Escape safety: KeepAlive=true (SSE) & setTimeout survive worker process exit!
    TimerOut = tsbeam_rt:cell_new(undefined),
    SseWorker = spawn(fun() ->
        ok = tsbeam_rt:begin_req_arena(),
        SseObj = tsbeam_js:new_object([{<<"msg">>, <<"sse-ok">>}]),
        ok = tsbeam_rt:end_req_arena(true),
        Self ! {sse_obj, SseObj}
    end),
    MRef2 = erlang:monitor(process, SseWorker),
    SseObj = receive {sse_obj, O} -> O end,
    receive {'DOWN', MRef2, process, SseWorker, _} -> ok end,
    ?assertEqual(<<"sse-ok">>, tsbeam_js:get_prop(SseObj, <<"msg">>)),

    TimerWorker = spawn(fun() ->
        ok = tsbeam_rt:begin_req_arena(),
        TObj = tsbeam_js:new_object([{<<"k">>, <<"timer-ok">>}]),
        tsbeam_event_loop:set_timeout(fun() ->
            tsbeam_rt:cell_set(TimerOut, tsbeam_js:get_prop(TObj, <<"k">>))
        end, 5),
        ok = tsbeam_rt:end_req_arena(false),
        Self ! timer_worker_done
    end),
    MRef3 = erlang:monitor(process, TimerWorker),
    receive timer_worker_done -> ok end,
    receive {'DOWN', MRef3, process, TimerWorker, _} -> ok end,
    tsbeam_event_loop:drain(),
    ?assertEqual(<<"timer-ok">>, tsbeam_rt:cell_get(TimerOut)),

    %% 4. 16-core concurrent arena stress: 16 procs x 100 requests = 0 global heap growth!
    ParCounter = tsbeam_rt:cell_new(0),
    HeapBeforePar = ets:info(tsbeam_heap, size),
    Pids = [spawn_link(fun() ->
        lists:foreach(fun(K) ->
            ok = tsbeam_rt:begin_req_arena(),
            ObjK = tsbeam_js:new_object([{<<"k">>, K}]),
            A = tsbeam_js:new_array([K, K + 1]),
            F = tsbeam_rt:make_fn(fun(_, [X]) -> X + 1 end, <<"f">>, 1, arrow),
            ?assertEqual(K + 1, tsbeam_rt:call1(F, undefined, tsbeam_js:get_prop(ObjK, <<"k">>))),
            ?assertEqual(2, tsbeam_js:get_prop(A, <<"length">>)),
            _ = tsbeam_rt:cell_pre_incr(ParCounter, 1),
            ok = tsbeam_rt:end_req_arena(false)
        end, lists:seq(1, 100)),
        Self ! {par_arena_done, self()}
    end) || _ <- lists:seq(1, 16)],
    [receive {par_arena_done, P} -> ok end || P <- Pids],
    ?assertEqual(1600, tsbeam_rt:cell_get(ParCounter)),
    ?assertEqual(HeapBeforePar, ets:info(tsbeam_heap, size)),

    %% 5. Zero-copy persistent_term promotion of read-only global objects (mime-db pattern)
    %%    Built outside arena with read+write loop (must NOT blacklist!), promoted inside arena,
    %%    and immediately invalidated + blacklisted if later mutated.
    {ts_obj, MimeRef} = MimeDb = tsbeam_js:new_object(),
    lists:foreach(fun(K) ->
        KB = <<"k_", (integer_to_binary(K))/binary>>,
        case tsbeam_js:get_prop(MimeDb, KB) of
            undefined -> tsbeam_js:set_prop(MimeDb, KB, K * 10);
            _ -> ok
        end
    end, lists:seq(1, 50)),
    ?assertEqual(undefined, persistent_term:get({tsbeam_pt, {ro_obj, MimeRef}}, undefined)),
    ok = tsbeam_rt:begin_req_arena(),
    ?assertEqual(420, tsbeam_js:get_prop(MimeDb, <<"k_42">>)),
    ?assertEqual(true, tsbeam_js:has_own_prop(MimeDb, <<"k_42">>)),
    ?assertNotEqual(undefined, persistent_term:get({tsbeam_pt, {ro_obj, MimeRef}}, undefined)),
    ok = tsbeam_rt:end_req_arena(false),
    %% Mutating invalidates & permanently blacklists from re-promotion
    tsbeam_js:set_prop(MimeDb, <<"k_42">>, 999),
    ?assertEqual(undefined, persistent_term:get({tsbeam_pt, {ro_obj, MimeRef}}, undefined)),
    ?assertEqual(999, tsbeam_js:get_prop(MimeDb, <<"k_42">>)),
    ok = tsbeam_rt:begin_req_arena(),
    ?assertEqual(999, tsbeam_js:get_prop(MimeDb, <<"k_42">>)),
    ?assertEqual(undefined, persistent_term:get({tsbeam_pt, {ro_obj, MimeRef}}, undefined)),
    ok = tsbeam_rt:end_req_arena(false).
