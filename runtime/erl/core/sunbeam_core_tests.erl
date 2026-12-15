%%%-------------------------------------------------------------------
%%% @doc Comprehensive EUnit test suite for runtime/erl/core/*.erl.
%%% Verifies ABI contract exports, JS semantics, built-ins, classes,
%%% async/await, generators, event loop, and OTP/extern interop.
%%%-------------------------------------------------------------------
-module(sunbeam_core_tests).

-include_lib("eunit/include/eunit.hrl").

setup() ->
    sunbeam_rt:reset(),
    ok.

%%====================================================================
%% 1. Complete docs/ABI.md Section 7 Export Verification
%%====================================================================

abi_exports_test() ->
    setup(),
    {module, sunbeam_rt} = code:ensure_loaded(sunbeam_rt),
    {module, sunbeam_js} = code:ensure_loaded(sunbeam_js),
    {module, sunbeam_otp} = code:ensure_loaded(sunbeam_otp),
    {module, sunbeam_builtins} = code:ensure_loaded(sunbeam_builtins),
    {module, sunbeam_event_loop} = code:ensure_loaded(sunbeam_event_loop),
    RtExpected = [
        {init, 0}, {run_entry, 1},
        {module_exports, 1}, {module_object, 1}, {finish_module, 1},
        {cjs_init, 2}, {cjs_init, 3}, {cjs_require, 2}, {cjs_resolve, 2},
        {cjs_require_fn, 1}, {cjs_filename, 1}, {cjs_dirname, 1}, {cjs_finish, 1},
        {import_mod, 1}, {import_node, 1}, {import_sunbeam, 1}, {import_otp, 1}, {import_extern, 1},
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
        fun({F, A}) -> ?assert(erlang:function_exported(sunbeam_rt, F, A)) end,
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
        fun({F, A}) -> ?assert(erlang:function_exported(sunbeam_js, F, A)) end,
        JsExpected
    ),

    OtpExpected = [
        {import_otp, 1}, {import_extern, 1}, {to_erlang, 1}, {from_erlang, 1}
    ],
    lists:foreach(
        fun({F, A}) -> ?assert(erlang:function_exported(sunbeam_otp, F, A)) end,
        OtpExpected
    ).

%%====================================================================
%% 2. Operators, Coercions, BigInt, Symbols, Cells
%%====================================================================

operators_and_coercions_test() ->
    setup(),
    %% Arithmetic
    ?assertEqual(7, sunbeam_js:add(3, 4)),
    ?assertEqual(<<"a42">>, sunbeam_js:add(<<"a">>, 42)),
    ?assertEqual(<<"42b">>, sunbeam_js:add(42, <<"b">>)),
    ?assertEqual(10, sunbeam_js:sub(<<"15">>, 5)),
    ?assertEqual(12, sunbeam_js:mul(3, 4)),
    ?assertEqual(2.5, sunbeam_js:div_op(5, 2)),
    ?assertEqual({ts_num, inf}, sunbeam_js:div_op(1, 0)),
    ?assertEqual({ts_num, neg_inf}, sunbeam_js:div_op(-1, 0)),
    ?assertEqual({ts_num, nan}, sunbeam_js:div_op(0, 0)),
    ?assertEqual(1, sunbeam_js:rem_op(7, 3)),
    ?assertEqual(8, sunbeam_js:pow(2, 3)),
    %% IEEE-754 >53-bit float64 rounding parity with JS/Node/Bun (e.g. FNV-1a)
    ?assertEqual(84696352, sunbeam_js:bit_or(sunbeam_js:mul(2166136261, 16777619), 0)),

    %% Bitwise
    ?assertEqual(1, sunbeam_js:bit_and(5, 3)),
    ?assertEqual(7, sunbeam_js:bit_or(5, 3)),
    ?assertEqual(6, sunbeam_js:bit_xor(5, 3)),
    ?assertEqual(-6, sunbeam_js:bit_not(5)),
    ?assertEqual(20, sunbeam_js:shl(5, 2)),
    ?assertEqual(-2, sunbeam_js:shr(-8, 2)),
    ?assertEqual(1073741823, sunbeam_js:ushr(-1, 2)),

    %% Equality & comparisons
    ?assertEqual(true, sunbeam_js:eq(null, undefined)),
    ?assertEqual(false, sunbeam_js:strict_eq(null, undefined)),
    ?assertEqual(true, sunbeam_js:eq(<<"42">>, 42)),
    ?assertEqual(false, sunbeam_js:strict_eq(<<"42">>, 42)),
    ?assertEqual(false, sunbeam_js:strict_eq({ts_num, nan}, {ts_num, nan})),
    ?assertEqual(true, sunbeam_js:lt(1, 2)),
    ?assertEqual(true, sunbeam_js:lt(<<"abc">>, <<"abd">>)),
    ?assertEqual(false, sunbeam_js:lt({ts_num, nan}, 5)),

    %% BigInt
    B1 = sunbeam_js:new_bigint(<<"9007199254740993">>),
    B2 = sunbeam_js:new_bigint(<<"7">>),
    ?assertEqual({ts_bigint, 9007199254741000}, sunbeam_js:add(B1, B2)),
    ?assertEqual(<<"bigint">>, sunbeam_js:typeof(B1)),

    %% Mutable cells
    C = sunbeam_rt:cell_new(10),
    ?assertEqual(10, sunbeam_rt:cell_get(C)),
    ?assertEqual(25, sunbeam_rt:cell_set(C, 25)),
    ?assertEqual(25, sunbeam_rt:cell_get(C)).

%%====================================================================
%% 3. Objects, Prototypes, Getters/Setters, Freeze/Seal, Private Fields
%%====================================================================

objects_and_descriptors_test() ->
    setup(),
    Obj = sunbeam_js:new_object([{<<"a">>, 1}, {<<"b">>, 2}]),
    ?assertEqual(1, sunbeam_js:get_prop(Obj, <<"a">>)),
    ?assertEqual(true, sunbeam_js:has_prop(<<"a">>, Obj)),
    ?assertEqual(true, sunbeam_js:del_prop(Obj, <<"a">>)),
    ?assertEqual(false, sunbeam_js:has_prop(<<"a">>, Obj)),

    %% Getter & setter
    Backing = sunbeam_rt:cell_new(100),
    Getter = sunbeam_rt:make_fn(fun(_This, _Args) -> sunbeam_rt:cell_get(Backing) end, <<"get x">>, 0, method),
    Setter = sunbeam_rt:make_fn(fun(_This, [V | _]) -> sunbeam_rt:cell_set(Backing, V * 2) end, <<"set x">>, 1, method),
    sunbeam_js:define_getter(Obj, <<"x">>, Getter),
    sunbeam_js:define_setter(Obj, <<"x">>, Setter),
    ?assertEqual(100, sunbeam_js:get_prop(Obj, <<"x">>)),
    sunbeam_js:set_prop(Obj, <<"x">>, 21),
    ?assertEqual(42, sunbeam_js:get_prop(Obj, <<"x">>)),

    %% Object.freeze
    Frozen = sunbeam_js:new_object([{<<"k">>, <<"orig">>}]),
    sunbeam_js:freeze(Frozen),
    ?assertEqual(true, sunbeam_js:is_frozen(Frozen)),
    sunbeam_js:set_prop(Frozen, <<"k">>, <<"changed">>),
    sunbeam_js:set_prop(Frozen, <<"extra">>, 1),
    ?assertEqual(<<"orig">>, sunbeam_js:get_prop(Frozen, <<"k">>)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Frozen, <<"extra">>)),

    %% Private fields
    Inst = sunbeam_js:new_object(),
    sunbeam_js:init_private(Inst, <<"MyClass">>, <<"secret">>, 99),
    ?assertEqual(99, sunbeam_js:get_private(Inst, <<"MyClass">>, <<"secret">>)),
    sunbeam_js:set_private(Inst, <<"MyClass">>, <<"secret">>, 123),
    ?assertEqual(123, sunbeam_js:get_private(Inst, <<"MyClass">>, <<"secret">>)),
    ?assertThrow({ts_throw, {ts_err, _}}, sunbeam_js:get_private(Obj, <<"MyClass">>, <<"secret">>)).

%%====================================================================
%% 4. Classes, Inheritance, Super, instanceof
%%====================================================================

classes_and_inheritance_test() ->
    setup(),
    AnimalCtor = sunbeam_rt:make_fn(fun(This, [Name | _]) ->
        sunbeam_js:set_prop(This, <<"name">>, Name),
        undefined
    end, <<"Animal">>, 1, regular),
    Animal = sunbeam_js:create_class(<<"Animal">>, AnimalCtor, undefined),
    sunbeam_js:define_method(Animal, <<"speak">>, sunbeam_rt:make_fn(fun(This, _) ->
        <<(sunbeam_js:to_string(sunbeam_js:get_prop(This, <<"name">>)))/binary, " makes a sound">>
    end, <<"speak">>, 0, method), false),
    sunbeam_js:define_method(Animal, <<"kind">>, sunbeam_rt:make_fn(fun(_, _) -> <<"animal">> end, <<"kind">>, 0, method), true),

    DogCtor = sunbeam_rt:make_fn(fun(This, [Name, Breed | _]) ->
        _ = sunbeam_rt:construct_super(Animal, This, [Name]),
        sunbeam_js:set_prop(This, <<"breed">>, Breed),
        undefined
    end, <<"Dog">>, 2, regular),
    Dog = sunbeam_js:create_class(<<"Dog">>, DogCtor, Animal),
    sunbeam_js:define_method(Dog, <<"speak">>, sunbeam_rt:make_fn(fun(This, _) ->
        Base = sunbeam_rt:call_super_method(Animal, This, <<"speak">>, []),
        <<Base/binary, " (woof!)">>
    end, <<"speak">>, 0, method), false),

    Rex = sunbeam_rt:construct(Dog, [<<"Rex">>, <<"Lab">>]),
    ?assertEqual(true, sunbeam_js:instanceof(Rex, Dog)),
    ?assertEqual(true, sunbeam_js:instanceof(Rex, Animal)),
    ?assertEqual(<<"Rex makes a sound (woof!)">>, sunbeam_rt:call_method(Rex, <<"speak">>, [])),
    %% Static inheritance
    ?assertEqual(<<"animal">>, sunbeam_rt:call_method(Dog, <<"kind">>, [])).

%%====================================================================
%% 5. Arrays & Strings ES2024 Methods
%%====================================================================

arrays_and_strings_test() ->
    setup(),
    Arr = sunbeam_js:new_array([3, 1, 4, 1, 5]),
    ?assertEqual(5, sunbeam_js:get_prop(Arr, <<"length">>)),
    ?assertEqual(5, sunbeam_rt:call_method(Arr, <<"at">>, [-1])),

    %% map + filter + reduce
    DoubleFn = sunbeam_rt:make_fn(fun(_, [X | _]) -> X * 2 end, <<>>, 1, arrow),
    Doubled = sunbeam_rt:call_method(Arr, <<"map">>, [DoubleFn]),
    ?assertEqual([6, 2, 8, 2, 10], sunbeam_js:array_to_list(Doubled)),

    Gt4 = sunbeam_rt:make_fn(fun(_, [X | _]) -> X > 4 end, <<>>, 1, arrow),
    Filtered = sunbeam_rt:call_method(Doubled, <<"filter">>, [Gt4]),
    ?assertEqual([6, 8, 10], sunbeam_js:array_to_list(Filtered)),

    SumFn = sunbeam_rt:make_fn(fun(_, [Acc, X | _]) -> Acc + X end, <<>>, 2, arrow),
    ?assertEqual(24, sunbeam_rt:call_method(Filtered, <<"reduce">>, [SumFn, 0])),

    %% toSorted (non-mutating)
    NumCmp = sunbeam_rt:make_fn(fun(_, [A, B | _]) -> A - B end, <<>>, 2, arrow),
    Sorted = sunbeam_rt:call_method(Arr, <<"toSorted">>, [NumCmp]),
    ?assertEqual([1, 1, 3, 4, 5], sunbeam_js:array_to_list(Sorted)),
    ?assertEqual([3, 1, 4, 1, 5], sunbeam_js:array_to_list(Arr)),

    %% String methods
    S = <<"  Hello, sunbeam!  ">>,
    Trimmed = sunbeam_rt:call_method(S, <<"trim">>, []),
    ?assertEqual(<<"Hello, sunbeam!">>, Trimmed),
    ?assertEqual(<<"HELLO, SUNBEAM!">>, sunbeam_rt:call_method(Trimmed, <<"toUpperCase">>, [])),
    ?assertEqual(true, sunbeam_rt:call_method(Trimmed, <<"startsWith">>, [<<"Hello">>])),
    ?assertEqual(true, sunbeam_rt:call_method(Trimmed, <<"endsWith">>, [<<"sunbeam!">>])),
    ?assertEqual(<<"00042">>, sunbeam_rt:call_method(<<"42">>, <<"padStart">>, [5, <<"0">>])),
    Parts = sunbeam_rt:call_method(<<"a,b,c">>, <<"split">>, [<<",">>]),
    ?assertEqual([<<"a">>, <<"b">>, <<"c">>], sunbeam_js:array_to_list(Parts)).

%%====================================================================
%% 6. JSON, RegExp, Date, Map, Set, TypedArrays, DataView, Proxy, Reflect
%%====================================================================

builtins_suite_test() ->
    setup(),
    %% JSON
    JsonObj = sunbeam_rt:get_global(<<"JSON">>),
    Parsed = sunbeam_rt:call_method(JsonObj, <<"parse">>, [<<"{\"x\":1,\"arr\":[2,3]}">>]),
    ?assertEqual(1, sunbeam_js:get_prop(Parsed, <<"x">>)),
    Str = sunbeam_rt:call_method(JsonObj, <<"stringify">>, [Parsed]),
    Reparsed = sunbeam_rt:call_method(JsonObj, <<"parse">>, [Str]),
    ?assertEqual(3, sunbeam_js:get_prop(sunbeam_js:get_prop(Reparsed, <<"arr">>), 1)),

    %% RegExp + String.replace with groups & callback
    Re = sunbeam_js:new_regexp(<<"(\\w+)=(\\d+)">>, <<"g">>),
    ?assertEqual(true, sunbeam_rt:call_method(Re, <<"test">>, [<<"a=1 b=2">>])),
    Replaced = sunbeam_rt:call_method(<<"a=1 b=2">>, <<"replace">>, [Re, <<"$1:$2">>]),
    ?assertEqual(<<"a:1 b:2">>, Replaced),

    %% Date
    DateCtor = sunbeam_rt:get_global(<<"Date">>),
    D = sunbeam_rt:construct(DateCtor, [<<"2026-06-15T12:30:45.123Z">>]),
    ?assertEqual(<<"2026-06-15T12:30:45.123Z">>, sunbeam_rt:call_method(D, <<"toISOString">>, [])),
    ?assertEqual(2026, sunbeam_rt:call_method(D, <<"getUTCFullYear">>, [])),

    %% Map & Set
    MapCtor = sunbeam_rt:get_global(<<"Map">>),
    M = sunbeam_rt:construct(MapCtor, []),
    sunbeam_rt:call_method(M, <<"set">>, [<<"k1">>, 10]),
    sunbeam_rt:call_method(M, <<"set">>, [{ts_num, nan}, <<"nan_val">>]),
    ?assertEqual(2, sunbeam_js:get_prop(M, <<"size">>)),
    ?assertEqual(<<"nan_val">>, sunbeam_rt:call_method(M, <<"get">>, [{ts_num, nan}])),

    SetCtor = sunbeam_rt:get_global(<<"Set">>),
    S = sunbeam_rt:construct(SetCtor, [sunbeam_js:new_array([1, 2, 2, 3])]),
    ?assertEqual(3, sunbeam_js:get_prop(S, <<"size">>)),
    ?assertEqual(true, sunbeam_rt:call_method(S, <<"has">>, [2])),

    %% ArrayBuffer + DataView + Uint8Array shared view
    ABCtor = sunbeam_rt:get_global(<<"ArrayBuffer">>),
    DVCtor = sunbeam_rt:get_global(<<"DataView">>),
    U8Ctor = sunbeam_rt:get_global(<<"Uint8Array">>),
    AB = sunbeam_rt:construct(ABCtor, [4]),
    DV = sunbeam_rt:construct(DVCtor, [AB]),
    U8 = sunbeam_rt:construct(U8Ctor, [AB]),
    sunbeam_rt:call_method(DV, <<"setUint16">>, [0, 16#1234, false]),
    ?assertEqual(16#12, sunbeam_js:get_prop(U8, 0)),
    ?assertEqual(16#34, sunbeam_js:get_prop(U8, 1)),

    %% Proxy + Reflect
    ProxyCtor = sunbeam_rt:get_global(<<"Proxy">>),
    Target = sunbeam_js:new_object([{<<"a">>, 10}]),
    Handler = sunbeam_js:new_object([{<<"get">>, sunbeam_rt:make_fn(fun(_, [T, K | _]) ->
        case sunbeam_js:has_prop(K, T) of
            true -> sunbeam_js:get_prop(T, K);
            false -> 404
        end
    end, <<"get">>, 2, method)}]),
    P = sunbeam_rt:construct(ProxyCtor, [Target, Handler]),
    ?assertEqual(10, sunbeam_js:get_prop(P, <<"a">>)),
    ?assertEqual(404, sunbeam_js:get_prop(P, <<"missing">>)).

%%====================================================================
%% 7. Async/Await, Promises, Event Loop Timers
%%====================================================================

async_await_and_timers_test() ->
    setup(),
    OrderCell = sunbeam_rt:cell_new([]),
    Push = fun(Tag) ->
        sunbeam_rt:cell_set(OrderCell, sunbeam_rt:cell_get(OrderCell) ++ [Tag])
    end,

    %% Verify JS sync-prefix ordering: code before first await runs synchronously!
    AsyncFn = sunbeam_rt:make_fn(fun(_, _) ->
        Push(before_await),
        P = sunbeam_builtins:promise_new(),
        sunbeam_event_loop:set_timeout(fun() ->
            Push(timer_fired),
            sunbeam_builtins:promise_resolve(P, 21)
        end, 15),
        V = sunbeam_rt:await(P),
        Push(after_await),
        V * 2
    end, <<"work">>, 0, async),

    Promise = sunbeam_rt:call(AsyncFn, undefined, []),
    %% Sync prefix MUST already have executed before call() returned!
    ?assertEqual([before_await], sunbeam_rt:cell_get(OrderCell)),

    ResCell = sunbeam_rt:cell_new(undefined),
    sunbeam_builtins:promise_then(
        Promise,
        sunbeam_rt:make_fn(fun(_, [V | _]) -> sunbeam_rt:cell_set(ResCell, V), undefined end, <<>>, 1, arrow),
        undefined
    ),
    sunbeam_event_loop:drain(),
    ?assertEqual(42, sunbeam_rt:cell_get(ResCell)),
    ?assertEqual([before_await, timer_fired, after_await], sunbeam_rt:cell_get(OrderCell)),

    %% Promise.all
    PromiseCtor = sunbeam_rt:get_global(<<"Promise">>),
    P1 = sunbeam_rt:call_method(PromiseCtor, <<"resolve">>, [10]),
    P2 = sunbeam_rt:call_method(PromiseCtor, <<"resolve">>, [20]),
    PAll = sunbeam_rt:call_method(PromiseCtor, <<"all">>, [sunbeam_js:new_array([P1, P2, 30])]),
    AllCell = sunbeam_rt:cell_new(undefined),
    sunbeam_builtins:promise_then(
        PAll,
        sunbeam_rt:make_fn(fun(_, [V | _]) -> sunbeam_rt:cell_set(AllCell, sunbeam_js:array_to_list(V)), undefined end, <<>>, 1, arrow),
        undefined
    ),
    sunbeam_event_loop:drain(),
    ?assertEqual([10, 20, 30], sunbeam_rt:cell_get(AllCell)),

    %% Top-level await on the main process (outside async_spawn) pumps event loop cleanly!
    PTimer = sunbeam_builtins:promise_new(),
    sunbeam_event_loop:set_timeout(fun() -> sunbeam_builtins:promise_resolve(PTimer, 777) end, 10),
    ?assertEqual(777, sunbeam_rt:await(PTimer)),
    ?assertEqual(888, sunbeam_rt:await(888)).

%%====================================================================
%% 8. Generators, yield*, .return() with try/finally
%%====================================================================

generators_test() ->
    setup(),
    FinallyRan = sunbeam_rt:cell_new(false),

    SubGenFn = sunbeam_rt:make_fn(fun(_, _) ->
        _ = sunbeam_rt:gen_yield(2),
        _ = sunbeam_rt:gen_yield(3),
        <<"sub_ret">>
    end, <<"sub">>, 0, generator),

    MainGenFn = sunbeam_rt:make_fn(fun(_, _) ->
        try
            A = sunbeam_rt:gen_yield(1),
            SubRet = sunbeam_rt:gen_yield_star(sunbeam_rt:call(SubGenFn, undefined, [])),
            _ = sunbeam_rt:gen_yield(sunbeam_js:add(SubRet, A)),
            <<"done_val">>
        after
            sunbeam_rt:cell_set(FinallyRan, true)
        end
    end, <<"main">>, 0, generator),

    Gen = sunbeam_rt:call(MainGenFn, undefined, []),
    R1 = sunbeam_rt:call_method(Gen, <<"next">>, []),
    ?assertEqual(1, sunbeam_js:get_prop(R1, <<"value">>)),
    ?assertEqual(false, sunbeam_js:get_prop(R1, <<"done">>)),

    R2 = sunbeam_rt:call_method(Gen, <<"next">>, [<<"!">>]),
    ?assertEqual(2, sunbeam_js:get_prop(R2, <<"value">>)),

    R3 = sunbeam_rt:call_method(Gen, <<"next">>, []),
    ?assertEqual(3, sunbeam_js:get_prop(R3, <<"value">>)),

    R4 = sunbeam_rt:call_method(Gen, <<"next">>, []),
    ?assertEqual(<<"sub_ret!">>, sunbeam_js:get_prop(R4, <<"value">>)),

    R5 = sunbeam_rt:call_method(Gen, <<"next">>, []),
    ?assertEqual(<<"done_val">>, sunbeam_js:get_prop(R5, <<"value">>)),
    ?assertEqual(true, sunbeam_js:get_prop(R5, <<"done">>)),
    ?assertEqual(true, sunbeam_rt:cell_get(FinallyRan)),

    %% Test early .return() triggers finally block cleanly
    EarlyFinally = sunbeam_rt:cell_new(false),
    EarlyGenFn = sunbeam_rt:make_fn(fun(_, _) ->
        try
            _ = sunbeam_rt:gen_yield(10),
            _ = sunbeam_rt:gen_yield(20)
        after
            sunbeam_rt:cell_set(EarlyFinally, true)
        end
    end, <<"early">>, 0, generator),
    G2 = sunbeam_rt:call(EarlyGenFn, undefined, []),
    _ = sunbeam_rt:call_method(G2, <<"next">>, []),
    RetObj = sunbeam_rt:call_method(G2, <<"return">>, [999]),
    ?assertEqual(999, sunbeam_js:get_prop(RetObj, <<"value">>)),
    ?assertEqual(true, sunbeam_js:get_prop(RetObj, <<"done">>)),
    ?assertEqual(true, sunbeam_rt:cell_get(EarlyFinally)).

%%====================================================================
%% 9. OTP Dynamic Bindings & JS Callbacks in OTP
%%====================================================================

otp_bindings_test() ->
    setup(),
    Lists = sunbeam_rt:import_otp(lists),
    Interop = sunbeam_rt:import_otp(interop),
    Ets = sunbeam_rt:import_otp(ets),
    Maps = sunbeam_rt:import_otp(maps),

    %% lists:reverse
    Rev = sunbeam_rt:call_method(Lists, <<"reverse">>, [sunbeam_js:new_array([1, 2, 3])]),
    ?assertEqual([3, 2, 1], sunbeam_js:array_to_list(Rev)),

    %% Pass a JS closure directly into OTP lists:map/2 & lists:foldl/3!
    SquareFn = sunbeam_rt:make_fn(fun(_, [X | _]) -> X * X end, <<"sq">>, 1, arrow),
    Squared = sunbeam_rt:call_method(Lists, <<"map">>, [SquareFn, sunbeam_js:new_array([2, 3, 4])]),
    ?assertEqual([4, 9, 16], sunbeam_js:array_to_list(Squared)),

    FoldFn = sunbeam_rt:make_fn(fun(_, [X, Acc | _]) -> X + Acc end, <<"add">>, 2, arrow),
    Sum = sunbeam_rt:call_method(Lists, <<"foldl">>, [FoldFn, 0, Squared]),
    ?assertEqual(29, Sum),

    %% OTP ETS from JS!
    Tbl = sunbeam_rt:call_method(Ets, <<"new">>, [
        sunbeam_rt:call_method(Interop, <<"atom">>, [<<"my_tbl">>]),
        sunbeam_js:new_array([sunbeam_rt:call_method(Interop, <<"atom">>, [<<"set">>])])
    ]),
    Row = sunbeam_rt:call_method(Interop, <<"tuple">>, [
        sunbeam_rt:call_method(Interop, <<"atom">>, [<<"answer">>]),
        42
    ]),
    ?assertEqual(true, sunbeam_rt:call_method(Ets, <<"insert">>, [Tbl, Row])),
    Found = sunbeam_rt:call_method(Ets, <<"lookup">>, [Tbl, sunbeam_rt:call_method(Interop, <<"atom">>, [<<"answer">>])]),
    FirstRow = sunbeam_js:get_prop(Found, 0),
    ?assertEqual(2, sunbeam_js:get_prop(FirstRow, <<"length">>)),
    %% Tuple destructuring / indexing + ergonomic atom === string!
    ?assertEqual(true, sunbeam_js:strict_eq(sunbeam_js:get_prop(FirstRow, 0), <<"answer">>)),
    ?assertEqual(42, sunbeam_js:get_prop(FirstRow, 1)),

    %% OTP maps:merge
    M1 = sunbeam_js:new_object([{<<"a">>, 1}]),
    M2 = sunbeam_js:new_object([{<<"b">>, 2}]),
    Merged = sunbeam_rt:call_method(Maps, <<"merge">>, [M1, M2]),
    ?assertEqual(1, sunbeam_js:get_prop(Merged, <<"a">>)),
    ?assertEqual(2, sunbeam_js:get_prop(Merged, <<"b">>)),

    %% BEAM spawn + send + receive via otp:interop!
    Me = sunbeam_rt:call_method(Interop, <<"self">>, []),
    ?assertEqual(true, sunbeam_rt:call_method(Interop, <<"isPid">>, [Me])),
    WorkerFn = sunbeam_rt:make_fn(fun(_, _) ->
        Msg = sunbeam_rt:call_method(Interop, <<"tuple">>, [
            sunbeam_rt:call_method(Interop, <<"atom">>, [<<"pong">>]),
            123
        ]),
        sunbeam_rt:call_method(Interop, <<"send">>, [Me, Msg])
    end, <<>>, 0, arrow),
    _Pid = sunbeam_rt:call_method(Interop, <<"spawn">>, [WorkerFn]),
    Got = sunbeam_rt:call_method(Interop, <<"receive">>, [2000]),
    ?assertEqual(true, sunbeam_rt:call_method(Interop, <<"isTuple">>, [Got])),
    ?assertEqual(true, sunbeam_js:strict_eq(sunbeam_js:get_prop(Got, 0), <<"pong">>)),
    ?assertEqual(123, sunbeam_js:get_prop(Got, 1)),

    %% listModules discovers hundreds of OTP 29 modules
    Mods = sunbeam_rt:call_method(Interop, <<"listModules">>, []),
    ?assert(sunbeam_js:array_len(Mods) > 200),

    %% OTP crypto + binary:encode_hex (non-UTF8 binary roundtrip!)
    Crypto = sunbeam_rt:import_otp(crypto),
    BinMod = sunbeam_rt:import_otp(binary),
    ShaAtom = sunbeam_rt:call_method(Interop, <<"atom">>, [<<"sha256">>]),
    Digest = sunbeam_rt:call_method(Crypto, <<"hash">>, [ShaAtom, <<"hello">>]),
    Hex = sunbeam_rt:call_method(BinMod, <<"encode_hex">>, [Digest]),
    ?assertEqual(<<"2CF24DBA5FB0A30E26E83B2AC5B9E29E1B161E5C1FA7425E73043362938B9824">>, Hex).

%%====================================================================
%% 10. Iteration, Spread, Templates, Errors, Async Rejection, Globals
%%====================================================================

iteration_and_misc_test() ->
    setup(),
    %% for-in keys
    Parent = sunbeam_js:new_object([{<<"p">>, 1}]),
    Child = sunbeam_js:new_object_with_proto(Parent),
    sunbeam_js:set_prop(Child, <<"c">>, 2),
    ?assertEqual([<<"c">>, <<"p">>], sunbeam_js:for_in_keys(Child)),

    %% Spread & rest
    A = sunbeam_js:new_array([1, 2]),
    sunbeam_js:array_push_spread(A, sunbeam_js:new_array([3, 4])),
    ?assertEqual([1, 2, 3, 4], sunbeam_js:array_to_list(A)),
    RestArr = sunbeam_js:array_rest(A, 2),
    ?assertEqual([3, 4], sunbeam_js:array_to_list(RestArr)),
    ?assertEqual([10, 1, 2, 3, 4, 20], sunbeam_js:spread_args([{val, 10}, {spread, A}, {val, 20}])),

    FullObj = sunbeam_js:new_object([{<<"a">>, 1}, {<<"b">>, 2}, {<<"c">>, 3}]),
    RestObj = sunbeam_js:object_rest(FullObj, [<<"b">>]),
    ?assertEqual(1, sunbeam_js:get_prop(RestObj, <<"a">>)),
    ?assertEqual(undefined, sunbeam_js:get_prop(RestObj, <<"b">>)),
    ?assertEqual(3, sunbeam_js:get_prop(RestObj, <<"c">>)),

    %% Tagged template
    TagFn = sunbeam_rt:make_fn(fun(_, [Strings, V1 | _]) ->
        S0 = sunbeam_js:get_prop(Strings, 0),
        S1 = sunbeam_js:get_prop(Strings, 1),
        sunbeam_js:concat_template([S0, <<"[">>, V1, <<"]">>, S1])
    end, <<"tag">>, 2, regular),
    ?assertEqual(<<"hi [42]!">>, sunbeam_js:tagged_template(TagFn, undefined, [<<"hi ">>, <<"!">>], [<<"hi ">>, <<"!">>], [42])),

    %% Error hierarchy & instanceof
    ErrCtor = sunbeam_rt:get_global(<<"Error">>),
    TypeErrCtor = sunbeam_rt:get_global(<<"TypeError">>),
    TE = sunbeam_rt:construct(TypeErrCtor, [<<"bad type">>]),
    ?assertEqual(true, sunbeam_js:instanceof(TE, TypeErrCtor)),
    ?assertEqual(true, sunbeam_js:instanceof(TE, ErrCtor)),
    ?assertEqual(<<"TypeError: bad type">>, sunbeam_rt:call_method(TE, <<"toString">>, [])),

    %% Rejected await caught by native try/catch
    CaughtCell = sunbeam_rt:cell_new(undefined),
    RejAsync = sunbeam_rt:make_fn(fun(_, _) ->
        P = sunbeam_builtins:promise_new(),
        sunbeam_builtins:promise_reject(P, <<"boom">>),
        try
            sunbeam_rt:await(P)
        catch
            C:R:S ->
                Err = sunbeam_rt:catch_error(C, R, S),
                sunbeam_rt:cell_set(CaughtCell, Err),
                <<"recovered">>
        end
    end, <<"rejTest">>, 0, async),
    PRes = sunbeam_rt:call(RejAsync, undefined, []),
    OutCell = sunbeam_rt:cell_new(undefined),
    sunbeam_builtins:promise_then(
        PRes,
        sunbeam_rt:make_fn(fun(_, [V | _]) -> sunbeam_rt:cell_set(OutCell, V), undefined end, <<>>, 1, arrow),
        undefined
    ),
    sunbeam_event_loop:drain(),
    ?assertEqual(<<"boom">>, sunbeam_rt:cell_get(CaughtCell)),
    ?assertEqual(<<"recovered">>, sunbeam_rt:cell_get(OutCell)),

    %% Global utils: encodeURIComponent, btoa/atob, parseInt, structuredClone, Symbol.for
    G = sunbeam_rt:global_this(),
    Enc = sunbeam_rt:call_method(G, <<"encodeURIComponent">>, [<<"hello world&a=1">>]),
    ?assertEqual(<<"hello%20world%26a%3D1">>, Enc),
    ?assertEqual(<<"hello world&a=1">>, sunbeam_rt:call_method(G, <<"decodeURIComponent">>, [Enc])),
    B64 = sunbeam_rt:call_method(G, <<"btoa">>, [<<"sunbeam">>]),
    ?assertEqual(<<"sunbeam">>, sunbeam_rt:call_method(G, <<"atob">>, [B64])),
    ?assertEqual(255, sunbeam_rt:call_method(G, <<"parseInt">>, [<<"0xff">>])),
    ?assertEqual(<<"undefined">>, sunbeam_rt:typeof_global(<<"__definitely_not_defined__">>)),

    SymCtor = sunbeam_rt:get_global(<<"Symbol">>),
    S1 = sunbeam_rt:call_method(SymCtor, <<"for">>, [<<"shared">>]),
    S2 = sunbeam_rt:call_method(SymCtor, <<"for">>, [<<"shared">>]),
    ?assertEqual(true, sunbeam_js:strict_eq(S1, S2)),
    ?assertEqual(<<"shared">>, sunbeam_rt:call_method(SymCtor, <<"keyFor">>, [S1])).

%%====================================================================
%% 11. AsyncLocalStorage Context Propagation Across Async/Timers/Then/Gen
%%====================================================================

als_propagation_test() ->
    setup(),
    Key = {sunbeam_als, test_als_id},
    sunbeam_rt:als_put(Key, <<"req-42">>),
    try
        AsyncRes = sunbeam_rt:cell_new(undefined),
        TimerRes = sunbeam_rt:cell_new(undefined),
        ThenRes = sunbeam_rt:cell_new(undefined),
        MicroRes = sunbeam_rt:cell_new(undefined),

        %% Inside async_spawn + await + timer
        AsyncFn = sunbeam_rt:make_fn(fun(_, _) ->
            P = sunbeam_builtins:promise_new(),
            sunbeam_event_loop:set_timeout(fun() ->
                sunbeam_rt:cell_set(TimerRes, sunbeam_rt:als_get(Key)),
                sunbeam_builtins:promise_resolve(P, ok)
            end, 5),
            _ = sunbeam_rt:await(P),
            sunbeam_rt:als_get(Key)
        end, <<"alsAsync">>, 0, async),
        P1 = sunbeam_rt:call(AsyncFn, undefined, []),
        sunbeam_builtins:promise_then(
            P1,
            sunbeam_rt:make_fn(fun(_, [V | _]) ->
                sunbeam_rt:cell_set(AsyncRes, V),
                sunbeam_rt:cell_set(ThenRes, sunbeam_rt:als_get(Key)),
                undefined
            end, <<>>, 1, arrow),
            undefined
        ),
        sunbeam_event_loop:queue_microtask(fun() ->
            sunbeam_rt:cell_set(MicroRes, sunbeam_rt:als_get(Key))
        end),

        %% Generator propagation
        GenFn = sunbeam_rt:make_fn(fun(_, _) -> sunbeam_rt:gen_yield(sunbeam_rt:als_get(Key)) end, <<"alsGen">>, 0, generator),
        G = sunbeam_rt:call(GenFn, undefined, []),
        GR = sunbeam_rt:call_method(G, <<"next">>, []),
        ?assertEqual(<<"req-42">>, sunbeam_js:get_prop(GR, <<"value">>)),

        %% Erase on caller before draining to prove context was captured, not leaked
        sunbeam_rt:als_erase(Key),
        sunbeam_event_loop:drain(),
        ?assertEqual(<<"req-42">>, sunbeam_rt:cell_get(AsyncRes)),
        ?assertEqual(<<"req-42">>, sunbeam_rt:cell_get(TimerRes)),
        ?assertEqual(<<"req-42">>, sunbeam_rt:cell_get(ThenRes)),
        ?assertEqual(<<"req-42">>, sunbeam_rt:cell_get(MicroRes)),
        ?assertEqual(undefined, sunbeam_rt:als_get(Key))
    after
        sunbeam_rt:als_erase(Key)
    end.

%%====================================================================
%% 12. Express JS Semantics: Function Objects, __proto__, Arguments, RegExp
%%====================================================================

express_js_semantics_test() ->
    setup(),
    %% Function as full mutable object with Object.setPrototypeOf (Express app pattern)
    App = sunbeam_rt:make_fn(fun(_, [Req, _Res | _]) -> <<"handled:", Req/binary>> end, <<"app">>, 2, regular),
    Proto = sunbeam_js:new_object([{<<"route">>, sunbeam_rt:make_fn(fun(This, [Path | _]) ->
        Prefix = sunbeam_js:get_prop(This, <<"mountpath">>),
        <<Prefix/binary, Path/binary>>
    end, <<"route">>, 1, method)}]),
    sunbeam_js:set_proto(App, Proto),
    sunbeam_js:set_prop(App, <<"mountpath">>, <<"/api">>),
    ?assertEqual(<<"handled:ok">>, sunbeam_rt:call(App, undefined, [<<"ok">>, undefined])),
    ?assertEqual(<<"/api/users">>, sunbeam_rt:call_method(App, <<"route">>, [<<"/users">>])),
    ?assertEqual(Proto, sunbeam_js:get_proto(App)),
    ?assert(lists:member(<<"route">>, sunbeam_js:for_in_keys(App))),

    %% Formal arity (fn.length === 4 for Express error middleware)
    ErrMw = sunbeam_rt:make_fn(fun(_, _Args) -> ok end, <<"errHandler">>, 4, regular),
    ?assertEqual(4, sunbeam_js:get_prop(ErrMw, <<"length">>)),

    %% Object.prototype.toString.call(arguments) === "[object Arguments]" & Array.prototype.slice.call
    ArgsObj = sunbeam_rt:make_arguments([<<"a">>, <<"b">>, <<"c">>]),
    ObjProto = sunbeam_js:get_prop(sunbeam_rt:get_global(<<"Object">>), <<"prototype">>),
    ToStr = sunbeam_js:get_prop(ObjProto, <<"toString">>),
    ?assertEqual(<<"[object Arguments]">>, sunbeam_rt:call(ToStr, ArgsObj, [])),
    ArrProto = sunbeam_js:get_prop(sunbeam_rt:get_global(<<"Array">>), <<"prototype">>),
    Slice = sunbeam_js:get_prop(ArrProto, <<"slice">>),
    Sliced = sunbeam_rt:call(Slice, ArgsObj, [1]),
    ?assertEqual([<<"b">>, <<"c">>], sunbeam_js:array_to_list(Sliced)),

    %% { __proto__: null } and __proto__ getter/setter
    NullProtoObj = sunbeam_js:new_object([{<<"__proto__">>, null}, {<<"x">>, 1}]),
    ?assertEqual(null, sunbeam_js:get_proto(NullProtoObj)),
    ?assertEqual(1, sunbeam_js:get_prop(NullProtoObj, <<"x">>)),

    %% new Function('fn', 'return function dep() { return fn.apply(this, arguments) }')
    FnCtor = sunbeam_rt:get_global(<<"Function">>),
    DepFactory = sunbeam_rt:construct(FnCtor, [<<"fn">>, <<"return function deprecated() { return fn.apply(this, arguments) }">>]),
    Orig = sunbeam_rt:make_fn(fun(_, [A, B | _]) -> A + B end, <<"sum">>, 2, regular),
    Wrapped = sunbeam_rt:call(DepFactory, undefined, [Orig]),
    ?assertEqual(7, sunbeam_rt:call(Wrapped, undefined, [3, 4])),
    ?assertEqual(2, sunbeam_js:get_prop(Wrapped, <<"length">>)),
    ?assertEqual(<<"deprecated">>, sunbeam_js:get_prop(Wrapped, <<"name">>)),

    %% RegExp JS syntax: \uXXXX, [^], [], named groups
    ReU = sunbeam_js:new_regexp(<<"^\\u0041[^]Z$">>, <<>>),
    ?assertEqual(true, sunbeam_rt:call_method(ReU, <<"test">>, [<<"A\nZ">>])),
    ReEmpty = sunbeam_js:new_regexp(<<"[]">>, <<>>),
    ?assertEqual(false, sunbeam_rt:call_method(ReEmpty, <<"test">>, [<<"a">>])),
    ReNamed = sunbeam_js:new_regexp(<<"^/items/(?<id>\\d+)$">>, <<>>),
    M = sunbeam_rt:call_method(ReNamed, <<"exec">>, [<<"/items/42">>]),
    ?assertEqual(<<"42">>, sunbeam_js:get_prop(sunbeam_js:get_prop(M, <<"groups">>), <<"id">>)),

    %% WTF-8 lone surrogates in String.fromCharCode + charCodeAt + length + surrogate-pair concat merge
    StrCtor = sunbeam_rt:get_global(<<"String">>),
    LoneSurr = sunbeam_rt:call_method(StrCtor, <<"fromCharCode">>, [16#D801]),
    ?assertEqual(<<16#ED, 16#A0, 16#81>>, LoneSurr),
    ?assertEqual(1, sunbeam_js:get_prop(LoneSurr, <<"length">>)),
    ?assertEqual(16#D801, sunbeam_rt:call_method(LoneSurr, <<"charCodeAt">>, [0])),
    HiSurr = sunbeam_rt:call_method(StrCtor, <<"fromCharCode">>, [16#D83D]),
    LoSurr = sunbeam_rt:call_method(StrCtor, <<"fromCharCode">>, [16#DC4D]),
    ?assertEqual(<<16#1F44D/utf8>>, sunbeam_js:add(HiSurr, LoSurr)),
    ?assertEqual(<<16#1F44D/utf8>>, sunbeam_js:concat_template([HiSurr, LoSurr])),

    %% Boxed primitives preserve internal primitive_value & prototypes
    BoolCtor = sunbeam_rt:get_global(<<"Boolean">>),
    NumCtor = sunbeam_rt:get_global(<<"Number">>),
    ObjCtor = sunbeam_rt:get_global(<<"Object">>),
    BB = sunbeam_rt:construct(BoolCtor, [true]),
    BN = sunbeam_rt:construct(NumCtor, [42]),
    BS = sunbeam_rt:construct(StrCtor, [<<"hi">>]),
    BSym = sunbeam_rt:call(ObjCtor, undefined, [{ts_sym, 1, <<"s">>}]),
    ?assertEqual(true, sunbeam_rt:call_method(BB, <<"valueOf">>, [])),
    ?assertEqual(42, sunbeam_rt:call_method(BN, <<"valueOf">>, [])),
    ?assertEqual(<<"hi">>, sunbeam_rt:call_method(BS, <<"valueOf">>, [])),
    ?assertEqual(<<"h">>, sunbeam_js:get_prop(BS, 0)),
    ?assertEqual(2, sunbeam_js:get_prop(BS, <<"length">>)),
    ?assertEqual(<<"[object Boolean]">>, sunbeam_rt:call(ToStr, BB, [])),
    ?assertEqual(<<"[object Symbol]">>, sunbeam_rt:call(ToStr, BSym, [])),
    %% Even after Object.setPrototypeOf(BB, String.prototype), primitive_value stays Boolean!
    sunbeam_js:set_proto(BB, sunbeam_js:get_prop(StrCtor, <<"prototype">>)),
    ?assertEqual(<<"[object Boolean]">>, sunbeam_rt:call(ToStr, BB, [])),
    #{primitive_value := true} = sunbeam_js:get_heap(element(2, BB)),

    %% Calling Boolean/Number/String without `new` inside another `new` constructor resets new.target!
    OuterCtor = sunbeam_rt:make_fn(fun(This, _) ->
        sunbeam_js:set_prop(This, <<"b">>, sunbeam_rt:call(BoolCtor, undefined, [1])),
        sunbeam_js:set_prop(This, <<"n">>, sunbeam_rt:call(NumCtor, undefined, [<<"7">>])),
        sunbeam_js:set_prop(This, <<"s">>, sunbeam_rt:call(StrCtor, undefined, [99])),
        This
    end, <<"Outer">>, 0, regular),
    OuterInst = sunbeam_rt:construct(OuterCtor, []),
    ?assertEqual(true, sunbeam_js:get_prop(OuterInst, <<"b">>)),
    ?assertEqual(7, sunbeam_js:get_prop(OuterInst, <<"n">>)),
    ?assertEqual(<<"99">>, sunbeam_js:get_prop(OuterInst, <<"s">>)).

%%====================================================================
%% 13. CJS Module Lifecycle & json_parse/1
%%====================================================================

cjs_lifecycle_test() ->
    setup(),
    Mod = 'sunbeam$mod$test_cjs_entry',
    ok = sunbeam_rt:cjs_init(Mod, <<"/app/src/index.cjs">>, [
        {<<"./helper">>, {mod, 'sunbeam$mod$test_cjs_helper', <<"/app/src/helper.cjs">>}},
        {<<"otp:lists">>, {otp, lists}}
    ]),
    ?assertEqual(<<"/app/src/index.cjs">>, sunbeam_rt:cjs_filename(Mod)),
    ?assertEqual(<<"/app/src">>, sunbeam_rt:cjs_dirname(Mod)),
    ?assertEqual(<<"/app/src/helper.cjs">>, sunbeam_rt:cjs_resolve(<<"./helper">>, Mod)),

    ReqFn = sunbeam_rt:cjs_require_fn(Mod),
    ?assertEqual(<<"/app/src/helper.cjs">>, sunbeam_rt:call_method(ReqFn, <<"resolve">>, [<<"./helper">>])),
    Lists = sunbeam_rt:call(ReqFn, undefined, [<<"otp:lists">>]),
    ?assertEqual([3, 2, 1], sunbeam_js:array_to_list(sunbeam_rt:call_method(Lists, <<"reverse">>, [sunbeam_js:new_array([1, 2, 3])]))),

    %% Missing optional require throws Error with code === "MODULE_NOT_FOUND"
    ErrCode = try
        sunbeam_rt:cjs_require(<<"nonexistent_optional_pkg">>, Mod),
        none
    catch
        throw:{ts_throw, Err} -> sunbeam_js:get_prop(Err, <<"code">>)
    end,
    ?assertEqual(<<"MODULE_NOT_FOUND">>, ErrCode),

    %% cjs_create_require(file://...) resolves relative specs via registered cjs_path_to_mod
    CreatedReq = sunbeam_rt:cjs_create_require(<<"file:///app/src/index.cjs">>),
    ?assertEqual(<<"/app/src/helper.cjs">>, sunbeam_rt:call_method(CreatedReq, <<"resolve">>, [<<"./helper">>])),
    ?assertEqual(<<"/app/src/helper.cjs">>, sunbeam_rt:call_method(CreatedReq, <<"resolve">>, [<<"./helper.cjs">>])),

    %% Non-constructable native methods reject `new` and `Reflect.construct`
    MethodFn = sunbeam_rt:make_native_fn(fun(_, _) -> undefined end, <<"log">>, 0),
    ?assertThrow({ts_throw, {ts_err, _}}, sunbeam_rt:construct(MethodFn, [])),
    Reflect = sunbeam_rt:get_global(<<"Reflect">>),
    ObjCtor = sunbeam_rt:get_global(<<"Object">>),
    ?assertThrow({ts_throw, {ts_err, _}}, sunbeam_rt:call_method(Reflect, <<"construct">>, [ObjCtor, sunbeam_js:new_array(), MethodFn])),
    ?assertThrow({ts_throw, {ts_err, _}}, sunbeam_rt:call_method(Reflect, <<"construct">>, [sunbeam_js:new_object(), sunbeam_js:new_array(), MethodFn])),

    %% json_parse/1
    Parsed = sunbeam_js:json_parse(<<"{\"mime\":\"application/json\",\"exts\":[\"json\"]}">>),
    ?assertEqual(<<"application/json">>, sunbeam_js:get_prop(Parsed, <<"mime">>)),

    _ = sunbeam_rt:cjs_finish(Mod),
    ?assertEqual(true, sunbeam_js:get_prop(sunbeam_rt:module_object(Mod), <<"loaded">>)).

%%====================================================================
%% 14. Distributed Erlang Marshaling, Handler Module Inspection & Hot Reload
%%====================================================================

sunbeam_disterl_and_reload_test() ->
    setup(),
    %% 1. Distributed Erlang wire marshaling (ZERO ETS refs on the wire!)
    MapCtor = sunbeam_rt:get_global(<<"Map">>),
    SetCtor = sunbeam_rt:get_global(<<"Set">>),
    M = sunbeam_rt:construct(MapCtor, []),
    sunbeam_rt:call_method(M, <<"set">>, [<<"k">>, 99]),
    S = sunbeam_rt:construct(SetCtor, []),
    sunbeam_rt:call_method(S, <<"add">>, [<<"tag1">>]),
    Payload = sunbeam_js:new_object([
        {<<"type">>, <<"inc">>},
        {<<"by">>, 5},
        {<<"items">>, sunbeam_js:new_array([1, <<"two">>, true, null])},
        {<<"nested">>, sunbeam_js:new_object([{<<"pid">>, self()}, {<<"big">>, {ts_bigint, 123456789012345678901234567890}}])},
        {<<"map">>, M},
        {<<"set">>, S},
        {<<"nan">>, {ts_num, nan}},
        {<<"ignoredFn">>, sunbeam_rt:make_fn(fun(_, _) -> 1 end, <<>>, 0, arrow)}
    ]),
    Wire = sunbeam_otp:to_erlang_disterl(Payload),
    %% Verify wire term is pure Erlang map with zero ts_obj / ts_arr / ts_map / ts_set / ts_fn tuples
    ?assert(is_map(Wire)),
    ?assertEqual(<<"inc">>, maps:get(<<"type">>, Wire)),
    ?assertEqual(5, maps:get(<<"by">>, Wire)),
    ?assertEqual([1, <<"two">>, true, null], maps:get(<<"items">>, Wire)),
    ?assertNot(maps:is_key(<<"ignoredFn">>, Wire)),
    %% Round-trip back to fresh JS objects on the receiving side
    Back = sunbeam_otp:from_erlang_disterl(Wire),
    ?assertEqual(<<"inc">>, sunbeam_js:get_prop(Back, <<"type">>)),
    ?assertEqual(5, sunbeam_js:get_prop(Back, <<"by">>)),
    ?assertEqual([1, <<"two">>, true, null], sunbeam_js:array_to_list(sunbeam_js:get_prop(Back, <<"items">>))),
    ?assertEqual(self(), sunbeam_js:get_prop(sunbeam_js:get_prop(Back, <<"nested">>), <<"pid">>)),
    ?assertEqual({ts_bigint, 123456789012345678901234567890}, sunbeam_js:get_prop(sunbeam_js:get_prop(Back, <<"nested">>), <<"big">>)),
    ?assertEqual(99, sunbeam_rt:call_method(sunbeam_js:get_prop(Back, <<"map">>), <<"get">>, [<<"k">>])),
    ?assertEqual(true, sunbeam_rt:call_method(sunbeam_js:get_prop(Back, <<"set">>), <<"has">>, [<<"tag1">>])),
    ?assertEqual({ts_num, nan}, sunbeam_js:get_prop(Back, <<"nan">>)),
    %% Native Erlang atoms & tuples arrive cleanly without otp:interop
    ?assertEqual(<<"ok">>, sunbeam_otp:from_erlang_disterl(ok)),
    TupArr = sunbeam_otp:from_erlang_disterl({reply, 42}),
    ?assertEqual([<<"reply">>, 42], sunbeam_js:array_to_list(TupArr)),

    %% 2. get_mod_atom_for_fn & get_mod_atom_for_handler
    TestFn = sunbeam_rt:make_fn(fun(_, _) -> 1 end, <<"f">>, 0, method),
    ?assertEqual({ok, sunbeam_core_tests}, sunbeam_rt:get_mod_atom_for_fn(TestFn)),
    MfaFn = sunbeam_rt:make_fn_mfa('sunbeam$mod$counter_ts_1234', handle_call, {}, <<"handleCall">>, 3, method),
    ?assertEqual({ok, 'sunbeam$mod$counter_ts_1234'}, sunbeam_rt:get_mod_atom_for_fn(MfaFn)),
    HandlerObj = sunbeam_js:new_object([{<<"handleCall">>, MfaFn}]),
    ?assertEqual({ok, 'sunbeam$mod$counter_ts_1234'}, sunbeam_rt:get_mod_atom_for_handler(HandlerObj)),
    ?assert(erlang:function_exported(sunbeam_rt, reload_module, 1)),
    ?assert(erlang:function_exported(sunbeam_rt, import_sunbeam, 1)).

%%====================================================================
%% 15. Wave 2 Perf Paths: Proto Cache Invalidation, Fast JSON, Fast String
%%====================================================================

wave2_perf_correctness_test() ->
    setup(),
    %% 1. Prototype cache invalidation across 2 levels (Grand -> Parent -> Child)
    Grand = sunbeam_js:new_object([{<<"val">>, 1}]),
    Parent = sunbeam_js:new_object_with_proto(Grand),
    Child = sunbeam_js:new_object_with_proto(Parent),
    %% Warm proto cache for Child -> Parent -> Grand
    ?assertEqual(1, sunbeam_js:get_prop(Child, <<"val">>)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Child, <<"later">>)),
    %% Mutate Grand after caching
    sunbeam_js:set_prop(Grand, <<"val">>, 2),
    sunbeam_js:set_prop(Grand, <<"later">>, <<"added">>),
    ?assertEqual(2, sunbeam_js:get_prop(Child, <<"val">>)),
    ?assertEqual(<<"added">>, sunbeam_js:get_prop(Child, <<"later">>)),
    %% Shadow on Parent, then delete from Parent
    sunbeam_js:set_prop(Parent, <<"val">>, 3),
    ?assertEqual(3, sunbeam_js:get_prop(Child, <<"val">>)),
    sunbeam_js:del_prop(Parent, <<"val">>),
    ?assertEqual(2, sunbeam_js:get_prop(Child, <<"val">>)),
    %% Setter-only accessor on prototype must return undefined without crashing
    sunbeam_js:define_setter(Parent, <<"writeOnly">>, sunbeam_rt:make_fn(fun(_, _) -> undefined end, <<>>, 1, method)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Child, <<"writeOnly">>)),

    %% 2. Fast JSON.parse & JSON.stringify edge cases
    Json = sunbeam_rt:get_global(<<"JSON">>),
    Parsed = sunbeam_rt:call_method(Json, <<"parse">>, [<<"{\"z\":1,\"a\":[10,true,null,\"hi\"],\"z\":2}">>]),
    ?assertEqual(2, sunbeam_js:get_prop(Parsed, <<"z">>)),
    ?assertEqual([<<"z">>, <<"a">>], sunbeam_js:own_enumerable_keys(Parsed)),
    Str = sunbeam_rt:call_method(Json, <<"stringify">>, [Parsed]),
    ?assertEqual(<<"{\"z\":2,\"a\":[10,true,null,\"hi\"]}">>, Str),
    %% Trailing garbage rejected
    ?assertThrow({ts_throw, {ts_err, _}}, sunbeam_rt:call_method(Json, <<"parse">>, [<<"123 extra">>])),
    %% Integer-index key sorting in fast JSON.stringify
    NumKeyObj = sunbeam_js:new_object([{<<"b">>, 1}, {<<"2">>, 2}, {<<"0">>, 0}, {<<"a">>, 3}]),
    ?assertEqual(<<"{\"0\":0,\"2\":2,\"b\":1,\"a\":3}">>, sunbeam_rt:call_method(Json, <<"stringify">>, [NumKeyObj])),
    %% Custom toJSON, getter, non-enumerable, setter-only
    CustomObj = sunbeam_js:new_object([{<<"keep">>, 1}, {<<"skip">>, undefined}]),
    sunbeam_js:define_property(CustomObj, <<"hidden">>, #{value => 99, enumerable => false, writable => true, configurable => true}),
    sunbeam_js:define_getter(CustomObj, <<"dyn">>, sunbeam_rt:make_fn(fun(_, _) -> 42 end, <<>>, 0, method)),
    sunbeam_js:define_setter(CustomObj, <<"setOnly">>, sunbeam_rt:make_fn(fun(_, _) -> undefined end, <<>>, 1, method)),
    ?assertEqual(<<"{\"keep\":1,\"dyn\":42}">>, sunbeam_rt:call_method(Json, <<"stringify">>, [CustomObj])),
    ToJsonObj = sunbeam_js:new_object([
        {<<"toJSON">>, sunbeam_rt:make_fn(fun(_, _) -> <<"custom">> end, <<"toJSON">>, 0, method)}
    ]),
    ?assertEqual(<<"\"custom\"">>, sunbeam_rt:call_method(Json, <<"stringify">>, [ToJsonObj])),

    %% 3. Fast String methods (ASCII + overlapping lastIndexOf + Unicode)
    ?assertEqual(1, sunbeam_rt:call_method(<<"aaa">>, <<"lastIndexOf">>, [<<"aa">>, 2])),
    ?assertEqual(0, sunbeam_rt:call_method(<<"aaa">>, <<"lastIndexOf">>, [<<"aa">>, 0])),
    ?assertEqual(true, sunbeam_rt:call_method(<<"hello/world">>, <<"startsWith">>, [<<"hello">>])),
    ?assertEqual(true, sunbeam_rt:call_method(<<"hello/world">>, <<"endsWith">>, [<<"world">>])),
    ?assertEqual(<<"hello">>, sunbeam_rt:call_method(<<"HELLO">>, <<"toLowerCase">>, [])),
    ?assertEqual(<<"café"/utf8>>, sunbeam_rt:call_method(<<"CAFÉ"/utf8>>, <<"toLowerCase">>, [])),
    ?assertEqual(97, sunbeam_rt:call_method(<<"abc">>, <<"charCodeAt">>, [0])),
    ?assertEqual({ts_num, nan}, sunbeam_rt:call_method(<<"abc">>, <<"charCodeAt">>, [5])),
    ?assertEqual(<<>>, sunbeam_rt:call_method(<<"abc">>, <<"charAt">>, [-1])),

    %% 4. RegExp negated surrogate class & DataView bounds checks
    ReNegSurr = sunbeam_js:new_regexp(<<"[^\\uD800-\\uDFFF]+">>, <<>>),
    ?assertEqual(true, sunbeam_rt:call_method(ReNegSurr, <<"test">>, [<<"hello">>])),
    ?assertEqual(true, sunbeam_rt:call_method(ReNegSurr, <<"test">>, [<<"123\n456">>])),
    ABCtor = sunbeam_rt:get_global(<<"ArrayBuffer">>),
    DVCtor = sunbeam_rt:get_global(<<"DataView">>),
    Ab = sunbeam_rt:construct(ABCtor, [4]),
    Dv = sunbeam_rt:construct(DVCtor, [Ab]),
    sunbeam_rt:call_method(Dv, <<"setUint32">>, [0, 16#01020304, false]),
    ?assertEqual(16#01020304, sunbeam_rt:call_method(Dv, <<"getUint32">>, [0, false])),
    ?assertThrow({ts_throw, {ts_err, _}}, sunbeam_rt:call_method(Dv, <<"getUint32">>, [1, false])),
    ?assertThrow({ts_throw, {ts_err, _}}, sunbeam_rt:call_method(Dv, <<"getUint8">>, [-1])),
    ?assertThrow({ts_throw, {ts_err, _}}, sunbeam_rt:call_method(Dv, <<"setUint32">>, [2, 0, false])).

%%====================================================================
%% 16. 16-Core Concurrency Stress Tests (Atomic Cells, Array.push, Isolation)
%%====================================================================

concurrency_16core_test() ->
    setup(),
    Parent = self(),
    Workers = 16,
    Iters = 1000,

    %% 1. 16 parallel processes x 1,000 atomic cell_post_incr -> exact 16,000 unique values 0..15999
    PostCell = sunbeam_rt:cell_new(0),
    PreCell = sunbeam_rt:cell_new(0),
    AddCell = sunbeam_rt:cell_new(0),
    lists:foreach(
        fun(W) ->
            spawn_link(fun() ->
                Seen = [
                    begin
                        Old = sunbeam_rt:cell_post_incr(PostCell, 1),
                        _ = sunbeam_rt:cell_pre_incr(PreCell, 1),
                        _ = sunbeam_rt:cell_add_assign(AddCell, 3),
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
    ?assertEqual(Workers * Iters, sunbeam_rt:cell_get(PostCell)),
    ?assertEqual(Workers * Iters, sunbeam_rt:cell_get(PreCell)),
    ?assertEqual(Workers * Iters * 3, sunbeam_rt:cell_get(AddCell)),
    ?assertEqual(lists:seq(0, Workers * Iters - 1), lists:sort(AllOlds)),

    %% Non-integer & IEEE-754 boundary semantics for atomic cell helpers
    StrCell = sunbeam_rt:cell_new(<<"a">>),
    ?assertEqual(<<"a1">>, sunbeam_rt:cell_add_assign(StrCell, 1)),
    NumStrCell = sunbeam_rt:cell_new(<<"5">>),
    ?assertEqual(5, sunbeam_rt:cell_post_incr(NumStrCell, 1)),
    ?assertEqual(6, sunbeam_rt:cell_get(NumStrCell)),
    FltCell = sunbeam_rt:cell_new(1.5),
    ?assertEqual(1.5, sunbeam_rt:cell_post_incr(FltCell, 1)),
    ?assertEqual(2.5, sunbeam_rt:cell_get(FltCell)),
    BigCell = sunbeam_rt:cell_new({ts_bigint, 10}),
    ?assertEqual({ts_bigint, 10}, sunbeam_rt:cell_post_incr(BigCell, 1)),
    ?assertEqual({ts_bigint, 12}, sunbeam_rt:cell_pre_incr(BigCell, 1)),
    MaxSafeCell = sunbeam_rt:cell_new(9007199254740991),
    Rolled = sunbeam_rt:cell_pre_incr(MaxSafeCell, 1),
    ?assert(is_float(Rolled)),

    %% 2. 16 parallel processes x 1,000 atomic Array.prototype.push -> exact 16,000 elements, 0 lost slots
    Arr = sunbeam_js:new_array(),
    lists:foreach(
        fun(W) ->
            spawn_link(fun() ->
                Base = (W - 1) * Iters,
                lists:foreach(
                    fun(I) ->
                        _ = sunbeam_rt:call_method(Arr, <<"push">>, [Base + I])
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
    ?assertEqual(Workers * Iters, sunbeam_js:array_len(Arr)),
    ArrList = sunbeam_js:array_to_list(Arr),
    ?assertEqual(lists:seq(0, Workers * Iters - 1), lists:sort(ArrList)),

    %% Multi-arg atomic push across 16 parallel processes (500 x 2-elem pushes each = 16,000)
    Arr2 = sunbeam_js:new_array(),
    lists:foreach(
        fun(W) ->
            spawn_link(fun() ->
                Base = (W - 1) * Iters,
                lists:foreach(
                    fun(K) ->
                        Idx = Base + K * 2,
                        _ = sunbeam_rt:call_method(Arr2, <<"push">>, [Idx, Idx + 1])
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
    ?assertEqual(Workers * Iters, sunbeam_js:array_len(Arr2)),
    ?assertEqual(lists:seq(0, Workers * Iters - 1), lists:sort(sunbeam_js:array_to_list(Arr2))),

    %% 3. run_isolated/1 & run_isolated/2 fault isolation (sync throw, Erlang error, async rejection)
    ?assertEqual({ok, 42}, sunbeam_rt:run_isolated(fun() -> 42 end)),
    {error, SyncErr} = sunbeam_rt:run_isolated(fun() ->
        sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"Error">>, <<"boom_sync">>))
    end),
    ?assertEqual(<<"boom_sync">>, sunbeam_js:get_prop(SyncErr, <<"message">>)),
    {error, ErlErr} = sunbeam_rt:run_isolated(fun() -> erlang:error(bad_stuff) end),
    ?assert(sunbeam_js:is_object_like(ErlErr)),

    AsyncErrCell = sunbeam_rt:cell_new(undefined),
    {ok, _P} = sunbeam_rt:run_isolated(
        fun() ->
            sunbeam_rt:async_spawn(fun() ->
                sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"Error">>, <<"boom_async">>))
            end)
        end,
        fun(Err) -> sunbeam_rt:cell_set(AsyncErrCell, sunbeam_js:get_prop(Err, <<"message">>)) end
    ),
    sunbeam_event_loop:drain(),
    ?assertEqual(<<"boom_async">>, sunbeam_rt:cell_get(AsyncErrCell)),

    %% 4. Parallel worker processes resolving Promises directly (no post_callback hop!)
    SumCell = sunbeam_rt:cell_new(0),
    Tasks = [
        sunbeam_rt:async_spawn(fun() ->
            P = sunbeam_builtins:promise_new(),
            spawn(fun() -> sunbeam_builtins:promise_resolve(P, I) end),
            V = sunbeam_rt:await(P),
            sunbeam_rt:cell_add_assign(SumCell, V)
        end) || I <- lists:seq(1, 64)
    ],
    AllP = sunbeam_rt:call_method(sunbeam_rt:get_global(<<"Promise">>), <<"all">>, [sunbeam_js:new_array(Tasks)]),
    DoneCell = sunbeam_rt:cell_new(false),
    sunbeam_builtins:promise_attach_erl(AllP, fun(fulfilled, _) -> sunbeam_rt:cell_set(DoneCell, true) end),
    sunbeam_event_loop:drain(),
    ?assertEqual(true, sunbeam_rt:cell_get(DoneCell)),
    ?assertEqual(2080, sunbeam_rt:cell_get(SumCell)).

%%====================================================================
%% 17. Zero-List-Alloc call0..3 / call_method0..3 & str_len Fast Paths
%%====================================================================

arity_fast_dispatch_test() ->
    setup(),
    %% 1. call0..3
    F0 = sunbeam_rt:make_fn(fun(_, []) -> 7 end, <<"f0">>, 0, arrow),
    F1 = sunbeam_rt:make_fn(fun(_, [A]) -> A * 2 end, <<"f1">>, 1, arrow),
    F2 = sunbeam_rt:make_fn(fun(_, [A, B]) -> A + B end, <<"f2">>, 2, arrow),
    F3 = sunbeam_rt:make_fn(fun(_, [A, B, C]) -> A + B + C end, <<"f3">>, 3, arrow),
    ?assertEqual(7, sunbeam_rt:call0(F0, undefined)),
    ?assertEqual(10, sunbeam_rt:call1(F1, undefined, 5)),
    ?assertEqual(9, sunbeam_rt:call2(F2, undefined, 4, 5)),
    ?assertEqual(15, sunbeam_rt:call3(F3, undefined, 4, 5, 6)),

    %% 2. Array call_method0..3 fast paths
    Arr = sunbeam_js:new_array([10]),
    ?assertEqual(2, sunbeam_rt:call_method1(Arr, <<"push">>, 20)),
    ?assertEqual(4, sunbeam_rt:call_method2(Arr, <<"push">>, 30, 40)),
    ?assertEqual(7, sunbeam_rt:call_method3(Arr, <<"push">>, 50, 60, 70)),
    ?assertEqual(70, sunbeam_rt:call_method0(Arr, <<"pop">>)),
    ?assertEqual(<<"10,20,30,40,50,60">>, sunbeam_rt:call_method0(Arr, <<"join">>)),
    ?assertEqual(<<"10-20-30-40-50-60">>, sunbeam_rt:call_method1(Arr, <<"join">>, <<"-">>)),
    ?assertEqual(true, sunbeam_rt:call_method1(Arr, <<"includes">>, 30)),
    ?assertEqual(false, sunbeam_rt:call_method1(Arr, <<"includes">>, 999)),
    ?assertEqual(2, sunbeam_rt:call_method1(Arr, <<"indexOf">>, 30)),
    ?assertEqual([20, 30], sunbeam_js:array_to_list(sunbeam_rt:call_method2(Arr, <<"slice">>, 1, 3))),
    ?assertEqual([50, 60], sunbeam_js:array_to_list(sunbeam_rt:call_method1(Arr, <<"slice">>, 4))),

    %% 3. String call_method0..2 & str_len / get_prop(Bin, <<"length">>)
    ?assertEqual(5, sunbeam_js:str_len(<<"hello">>)),
    ?assertEqual(5, sunbeam_js:get_prop(<<"hello">>, <<"length">>)),
    ?assertEqual(<<"hello">>, sunbeam_rt:call_method0(<<"HELLO">>, <<"toLowerCase">>)),
    ?assertEqual(<<"HELLO">>, sunbeam_rt:call_method0(<<"hello">>, <<"toUpperCase">>)),
    ?assertEqual(<<"hi">>, sunbeam_rt:call_method0(<<"  hi \t\n">>, <<"trim">>)),
    ?assertEqual(<<"hi  ">>, sunbeam_rt:call_method0(<<"  hi  ">>, <<"trimStart">>)),
    ?assertEqual(<<"  hi">>, sunbeam_rt:call_method0(<<"  hi  ">>, <<"trimEnd">>)),
    ?assertEqual(101, sunbeam_rt:call_method1(<<"hello">>, <<"charCodeAt">>, 1)),
    ?assertEqual(<<"e">>, sunbeam_rt:call_method1(<<"hello">>, <<"charAt">>, 1)),
    ?assertEqual(<<"ell">>, sunbeam_rt:call_method2(<<"hello">>, <<"slice">>, 1, 4)),
    ?assertEqual(<<"llo">>, sunbeam_rt:call_method1(<<"hello">>, <<"slice">>, 2)),
    ?assertEqual(2, sunbeam_rt:call_method1(<<"hello">>, <<"indexOf">>, <<"ll">>)),
    ?assertEqual(3, sunbeam_rt:call_method2(<<"banana">>, <<"indexOf">>, <<"an">>, 2)),
    ?assertEqual(true, sunbeam_rt:call_method1(<<"hello">>, <<"includes">>, <<"ell">>)),
    ?assertEqual(true, sunbeam_rt:call_method1(<<"hello">>, <<"startsWith">>, <<"he">>)),
    ?assertEqual(true, sunbeam_rt:call_method1(<<"hello">>, <<"endsWith">>, <<"lo">>)),
    ?assertEqual([<<"a">>, <<"b">>, <<"c">>], sunbeam_js:array_to_list(sunbeam_rt:call_method1(<<"a/b/c">>, <<"split">>, <<"/">>))),
    ?assertEqual([<<"a">>, <<"b">>], sunbeam_js:array_to_list(sunbeam_rt:call_method2(<<"a/b/c">>, <<"split">>, <<"/">>, 2))),

    %% 4. Monkey-patching Array.prototype / String.prototype invalidates fast paths cleanly
    StrProto = sunbeam_rt:get_state({proto, string}, undefined),
    sunbeam_js:set_prop(StrProto, <<"trim">>, sunbeam_rt:make_fn(fun(_, _) -> <<"patched">> end, <<"trim">>, 0, method)),
    ?assertEqual(<<"patched">>, sunbeam_rt:call_method0(<<"  hi  ">>, <<"trim">>)).

wave11_express_ws_fixes_test() ->
    sunbeam_rt:reset(),

    %% 1. ws@8.21.3 blocker (#272): generic Object.defineProperty({enumerable: true})
    %%    on an existing accessor MUST preserve its getter/setter (ECMAScript 10.1.6.3)
    FooCtor = sunbeam_rt:make_fn(fun(This, _) -> This end, <<"Foo">>, 0, regular),
    FooCls = sunbeam_js:create_class(<<"Foo">>, FooCtor, undefined),
    FooProto = sunbeam_js:get_prop(FooCls, <<"prototype">>),
    Getter = sunbeam_rt:make_fn(fun(This, _) -> sunbeam_js:get_prop(This, <<"_rs">>) end, <<"get readyState">>, 0, method),
    sunbeam_js:define_accessor(FooCls, <<"readyState">>, get, Getter, false),
    sunbeam_js:define_property(FooProto, <<"readyState">>, #{enumerable => true}),
    Inst = sunbeam_rt:construct(FooCls, []),
    sunbeam_js:set_prop(Inst, <<"_rs">>, 1),
    ?assertEqual(1, sunbeam_js:get_prop(Inst, <<"readyState">>)),
    Desc = sunbeam_js:get_own_property_descriptor(FooProto, <<"readyState">>),
    ?assertEqual(true, sunbeam_js:get_prop(Desc, <<"enumerable">>)),
    ?assertEqual(Getter, sunbeam_js:get_prop(Desc, <<"get">>)),
    %% Generic descriptor on existing data property preserves value/writable
    DataObj = sunbeam_js:new_object([{<<"x">>, 42}]),
    sunbeam_js:define_property(DataObj, <<"x">>, #{enumerable => false}),
    ?assertEqual(42, sunbeam_js:get_prop(DataObj, <<"x">>)),
    DataDesc = sunbeam_js:get_own_property_descriptor(DataObj, <<"x">>),
    ?assertEqual(false, sunbeam_js:get_prop(DataDesc, <<"enumerable">>)),
    ?assertEqual(true, sunbeam_js:get_prop(DataDesc, <<"writable">>)),
    %% Converting configurable accessor -> data descriptor replaces cleanly
    sunbeam_js:define_property(FooProto, <<"readyState">>, #{value => 99}),
    ?assertEqual(99, sunbeam_js:get_prop(Inst, <<"readyState">>)),

    %% 2. express@5.2.1 blocker (#267): 32 concurrent BEAM procs sharing one global /g RegExp
    %%    must have isolated per-process lastIndex with 0 race errors!
    ParamRe = sunbeam_js:new_regexp(<<";\\s*([a-z]+)=([a-z0-9]+)">>, <<"g">>),
    Header = <<"text/plain; charset=utf8; boundary=abc">>,
    Self = self(),
    Workers = [spawn_link(fun() ->
        Ok = lists:all(fun(_) ->
            sunbeam_js:set_prop(ParamRe, <<"lastIndex">>, 10),
            M1 = sunbeam_rt:call_method1(ParamRe, <<"exec">>, Header),
            M2 = sunbeam_rt:call_method1(ParamRe, <<"exec">>, Header),
            M3 = sunbeam_rt:call_method1(ParamRe, <<"exec">>, Header),
            M1 =/= null andalso
            sunbeam_js:get_prop(M1, <<"index">>) =:= 10 andalso
            sunbeam_js:get_prop(M1, 1) =:= <<"charset">> andalso
            sunbeam_js:get_prop(M1, 2) =:= <<"utf8">> andalso
            M2 =/= null andalso
            sunbeam_js:get_prop(M2, <<"index">>) =:= 24 andalso
            sunbeam_js:get_prop(M2, 1) =:= <<"boundary">> andalso
            sunbeam_js:get_prop(M2, 2) =:= <<"abc">> andalso
            M3 =:= null andalso
            sunbeam_js:get_prop(ParamRe, <<"lastIndex">>) =:= 0
        end, lists:seq(1, 100)),
        Self ! {re_done, self(), Ok}
    end) || _ <- lists:seq(1, 16)],
    Results = [receive {re_done, P, Ok} -> Ok end || P <- Workers],
    ?assert(lists:all(fun(X) -> X =:= true end, Results)),

    %% RegExp.lastIndex edge cases + fast regexp_test + named groups + Unicode + monkey-patch
    sunbeam_js:set_prop(ParamRe, <<"lastIndex">>, undefined),
    ?assertEqual(undefined, sunbeam_js:get_prop(ParamRe, <<"lastIndex">>)),
    sunbeam_js:set_prop(ParamRe, <<"lastIndex">>, 0),
    ?assertEqual(true, sunbeam_rt:call_method1(ParamRe, <<"test">>, Header)),
    ?assertEqual(24, sunbeam_js:get_prop(ParamRe, <<"lastIndex">>)),
    ?assertEqual(true, sunbeam_rt:call_method1(ParamRe, <<"test">>, Header)),
    ?assertEqual(38, sunbeam_js:get_prop(ParamRe, <<"lastIndex">>)),
    ?assertEqual(false, sunbeam_rt:call_method1(ParamRe, <<"test">>, Header)),
    ?assertEqual(0, sunbeam_js:get_prop(ParamRe, <<"lastIndex">>)),
    NonGlobal = sunbeam_js:new_regexp(<<"foo">>, <<>>),
    ?assertEqual(true, sunbeam_rt:call_method1(NonGlobal, <<"test">>, <<"bar foo baz">>)),
    ?assertEqual(false, sunbeam_rt:call_method1(NonGlobal, <<"test">>, <<"bar baz">>)),
    NamedRe = sunbeam_js:new_regexp(<<"(?<k>[a-z]+)=(?<v>[0-9]+)">>, <<"g">>),
    NM = sunbeam_rt:call_method1(NamedRe, <<"exec">>, <<"a=1 b=22">>),
    NG = sunbeam_js:get_prop(NM, <<"groups">>),
    ?assertEqual(<<"a">>, sunbeam_js:get_prop(NG, <<"k">>)),
    ?assertEqual(<<"1">>, sunbeam_js:get_prop(NG, <<"v">>)),
    UniRe = sunbeam_js:new_regexp(<<"world">>, <<"g">>),
    UM = sunbeam_rt:call_method1(UniRe, <<"exec">>, <<"héllo world"/utf8>>),
    ?assertEqual(6, sunbeam_js:get_prop(UM, <<"index">>)),
    ?assertEqual(11, sunbeam_js:get_prop(UniRe, <<"lastIndex">>)),

    %% 3. O(1) capture_als fast mode + als_put/als_get/als_erase
    sunbeam_rt:als_enable_fast_mode(),
    ?assertEqual([], sunbeam_rt:capture_als()),
    sunbeam_rt:als_put({sunbeam_als, k1}, <<"v1">>),
    ?assertEqual(<<"v1">>, sunbeam_rt:als_get({sunbeam_als, k1})),
    ?assertEqual([{{sunbeam_als, k1}, <<"v1">>}], sunbeam_rt:capture_als()),
    ?assertEqual(<<"v2">>, sunbeam_rt:with_als([{{sunbeam_als, k1}, <<"v2">>}], fun() ->
        sunbeam_rt:als_get({sunbeam_als, k1})
    end)),
    ?assertEqual(<<"v1">>, sunbeam_rt:als_get({sunbeam_als, k1})),
    ?assertEqual(<<"v1">>, sunbeam_rt:als_erase({sunbeam_als, k1})),
    ?assertEqual([], sunbeam_rt:capture_als()),

    %% 4. fn_lite + lazy clean arrays + resolve_fn_call/1
    {ts_fn, FRef} = LiteFn = sunbeam_rt:make_fn(fun(This, [A, B]) ->
        Base = case This of undefined -> 0; N when is_integer(N) -> N; _ -> 0 end,
        Base + A + B
    end, <<"adder">>, 2, regular),
    ?assertEqual(2, sunbeam_js:get_prop(LiteFn, <<"length">>)),
    ?assertEqual(<<"adder">>, sunbeam_js:get_prop(LiteFn, <<"name">>)),
    ?assertMatch({ok, regular, {fun2, _}}, sunbeam_rt:resolve_fn_call(FRef)),
    ?assertEqual(15, sunbeam_rt:call_method(LiteFn, <<"call">>, [10, 2, 3])),
    sunbeam_js:set_prop(LiteFn, <<"tag">>, <<"ok">>),
    ?assertEqual(<<"ok">>, sunbeam_js:get_prop(LiteFn, <<"tag">>)),
    ?assertMatch({ok, regular, {fun2, _}}, sunbeam_rt:resolve_fn_call(FRef)),
    CleanArr = sunbeam_js:new_array([1, 2]),
    ?assertEqual(sunbeam_rt:get_state({proto, array}, undefined), sunbeam_js:get_proto(CleanArr)),
    ?assertEqual([<<"0">>, <<"1">>, <<"length">>], sunbeam_js:own_keys(CleanArr)),
    ?assertEqual([], sunbeam_js:own_symbol_keys(CleanArr)),

    %% RegExp.prototype.exec monkey-patch invalidates re_proto fast path cleanly
    ReProto = sunbeam_rt:get_state({proto, regexp}, undefined),
    sunbeam_js:set_prop(ReProto, <<"exec">>, sunbeam_rt:make_fn(fun(_, _) -> <<"patched_re">> end, <<"exec">>, 1, method)),
    ?assertEqual(<<"patched_re">>, sunbeam_rt:call_method1(NonGlobal, <<"exec">>, <<"foo">>)).

req_arena_test() ->
    sunbeam_rt:reset(),

    %% 1. Zero-leak synchronous arena reuse (including primitive writes to global cell!)
    GlobalCounter = sunbeam_rt:cell_new(0),
    GlobalCache = sunbeam_js:new_object([{<<"hits">>, 0}]),
    HeapBefore = ets:info(sunbeam_heap, size),
    ArrBefore = ets:info(sunbeam_arr_len, size),
    lists:foreach(
        fun(N) ->
            ok = sunbeam_rt:begin_req_arena(),
            try
                Obj = sunbeam_js:new_object([{<<"n">>, N}]),
                ?assert(sunbeam_rt:is_local_ref(Obj)),
                sunbeam_js:set_prop(Obj, <<"tag">>, <<"ok">>),
                ?assertEqual(<<"ok">>, sunbeam_js:get_prop(Obj, <<"tag">>)),
                Arr = sunbeam_js:new_array([1, 2, 3]),
                ?assertEqual(4, sunbeam_rt:call_method1(Arr, <<"push">>, 4)),
                ?assertEqual(<<"1,2,3,4">>, sunbeam_rt:call_method0(Arr, <<"join">>)),
                Fn = sunbeam_rt:make_fn(fun(_, [X]) -> X * 2 end, <<"dbl">>, 1, arrow),
                ?assertEqual(1, sunbeam_js:get_prop(Fn, <<"length">>)),
                ?assertEqual(N * 2, sunbeam_rt:call1(Fn, undefined, N)),
                LocalCell = sunbeam_rt:cell_new(10),
                ?assertEqual(11, sunbeam_rt:cell_pre_incr(LocalCell, 1)),
                Parsed = sunbeam_builtins:json_parse(<<"{\"a\":[1,2]}">>, undefined),
                ?assertEqual(<<"{\"a\":[1,2]}">>, sunbeam_builtins:json_stringify(Parsed, undefined, undefined)),
                %% Primitive writes to global cell/obj MUST NOT taint the arena!
                _ = sunbeam_rt:cell_post_incr(GlobalCounter, 1),
                sunbeam_js:set_prop(GlobalCache, <<"hits">>, N)
            after
                sunbeam_rt:end_req_arena(false)
            end
        end,
        lists:seq(1, 200)
    ),
    ?assertEqual(200, sunbeam_rt:cell_get(GlobalCounter)),
    ?assertEqual(200, sunbeam_js:get_prop(GlobalCache, <<"hits">>)),
    ?assertEqual(HeapBefore, ets:info(sunbeam_heap, size)),
    ?assertEqual(ArrBefore, ets:info(sunbeam_arr_len, size)),

    %% 2. Escape safety: local obj/fn written to global object survives worker process exit!
    Self = self(),
    EscWorker = spawn(fun() ->
        ok = sunbeam_rt:begin_req_arena(),
        Child = sunbeam_js:new_object([{<<"v">>, 777}]),
        Parent = sunbeam_js:new_object([{<<"child">>, Child}]),
        Fn = sunbeam_rt:make_fn(fun(_, [X]) -> X + 1 end, <<"inc">>, 1, arrow),
        sunbeam_js:set_prop(GlobalCache, <<"saved">>, Parent),
        sunbeam_js:set_prop(GlobalCache, <<"fn">>, Fn),
        ok = sunbeam_rt:end_req_arena(false),
        Self ! esc_done
    end),
    MRef1 = erlang:monitor(process, EscWorker),
    receive esc_done -> ok end,
    receive {'DOWN', MRef1, process, EscWorker, _} -> ok end,
    SavedParent = sunbeam_js:get_prop(GlobalCache, <<"saved">>),
    SavedChild = sunbeam_js:get_prop(SavedParent, <<"child">>),
    ?assertEqual(777, sunbeam_js:get_prop(SavedChild, <<"v">>)),
    ?assertEqual(42, sunbeam_rt:call1(sunbeam_js:get_prop(GlobalCache, <<"fn">>), undefined, 41)),

    %% 3. Escape safety: KeepAlive=true (SSE) & setTimeout survive worker process exit!
    TimerOut = sunbeam_rt:cell_new(undefined),
    SseWorker = spawn(fun() ->
        ok = sunbeam_rt:begin_req_arena(),
        SseObj = sunbeam_js:new_object([{<<"msg">>, <<"sse-ok">>}]),
        ok = sunbeam_rt:end_req_arena(true),
        Self ! {sse_obj, SseObj}
    end),
    MRef2 = erlang:monitor(process, SseWorker),
    SseObj = receive {sse_obj, O} -> O end,
    receive {'DOWN', MRef2, process, SseWorker, _} -> ok end,
    ?assertEqual(<<"sse-ok">>, sunbeam_js:get_prop(SseObj, <<"msg">>)),

    TimerWorker = spawn(fun() ->
        ok = sunbeam_rt:begin_req_arena(),
        TObj = sunbeam_js:new_object([{<<"k">>, <<"timer-ok">>}]),
        sunbeam_event_loop:set_timeout(fun() ->
            sunbeam_rt:cell_set(TimerOut, sunbeam_js:get_prop(TObj, <<"k">>))
        end, 5),
        ok = sunbeam_rt:end_req_arena(false),
        Self ! timer_worker_done
    end),
    MRef3 = erlang:monitor(process, TimerWorker),
    receive timer_worker_done -> ok end,
    receive {'DOWN', MRef3, process, TimerWorker, _} -> ok end,
    sunbeam_event_loop:drain(),
    ?assertEqual(<<"timer-ok">>, sunbeam_rt:cell_get(TimerOut)),

    %% 4. 16-core concurrent arena stress: 16 procs x 100 requests = 0 global heap growth!
    ParCounter = sunbeam_rt:cell_new(0),
    HeapBeforePar = ets:info(sunbeam_heap, size),
    Pids = [spawn_link(fun() ->
        lists:foreach(fun(K) ->
            ok = sunbeam_rt:begin_req_arena(),
            ObjK = sunbeam_js:new_object([{<<"k">>, K}]),
            A = sunbeam_js:new_array([K, K + 1]),
            F = sunbeam_rt:make_fn(fun(_, [X]) -> X + 1 end, <<"f">>, 1, arrow),
            ?assertEqual(K + 1, sunbeam_rt:call1(F, undefined, sunbeam_js:get_prop(ObjK, <<"k">>))),
            ?assertEqual(2, sunbeam_js:get_prop(A, <<"length">>)),
            _ = sunbeam_rt:cell_pre_incr(ParCounter, 1),
            ok = sunbeam_rt:end_req_arena(false)
        end, lists:seq(1, 100)),
        Self ! {par_arena_done, self()}
    end) || _ <- lists:seq(1, 16)],
    [receive {par_arena_done, P} -> ok end || P <- Pids],
    ?assertEqual(1600, sunbeam_rt:cell_get(ParCounter)),
    ?assertEqual(HeapBeforePar, ets:info(sunbeam_heap, size)),

    %% 5. Zero-copy persistent_term promotion of read-only global objects (mime-db pattern)
    %%    Built outside arena with read+write loop (must NOT blacklist!), promoted inside arena,
    %%    and immediately invalidated + blacklisted if later mutated.
    {ts_obj, MimeRef} = MimeDb = sunbeam_js:new_object(),
    lists:foreach(fun(K) ->
        KB = <<"k_", (integer_to_binary(K))/binary>>,
        case sunbeam_js:get_prop(MimeDb, KB) of
            undefined -> sunbeam_js:set_prop(MimeDb, KB, K * 10);
            _ -> ok
        end
    end, lists:seq(1, 50)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, MimeRef}, undefined)),
    ok = sunbeam_rt:begin_req_arena(),
    ?assertEqual(420, sunbeam_js:get_prop(MimeDb, <<"k_42">>)),
    ?assertEqual(true, sunbeam_js:has_own_prop(MimeDb, <<"k_42">>)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ro, MimeRef}, undefined)),
    ok = sunbeam_rt:end_req_arena(false),
    %% Mutating invalidates & permanently blacklists from re-promotion
    sunbeam_js:set_prop(MimeDb, <<"k_42">>, 999),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, MimeRef}, undefined)),
    ?assertEqual(999, sunbeam_js:get_prop(MimeDb, <<"k_42">>)),
    ok = sunbeam_rt:begin_req_arena(),
    ?assertEqual(999, sunbeam_js:get_prop(MimeDb, <<"k_42">>)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, MimeRef}, undefined)),
    ok = sunbeam_rt:end_req_arena(false).

flattened_proto_cache_test() ->
    sunbeam_rt:reset(),
    ObjProto = sunbeam_rt:get_state({proto, object}, null),

    %% Build a 6-level Express-style prototype chain:
    %% appReq -> incoming -> readable -> stream -> emitter -> Object.prototype
    Emitter = sunbeam_js:new_object_with_proto(ObjProto),
    sunbeam_js:set_prop(Emitter, <<"on">>, sunbeam_rt:make_fn(fun(_, [Ev]) -> <<"emit:", Ev/binary>> end, <<"on">>, 1, method)),
    sunbeam_js:set_prop(Emitter, <<"shared">>, <<"from_emitter">>),
    sunbeam_js:set_prop(Emitter, <<"ancestorVal">>, 100),

    Stream = sunbeam_js:new_object_with_proto(Emitter),
    sunbeam_js:set_prop(Stream, <<"pipe">>, sunbeam_rt:make_fn(fun(_, _) -> <<"piped">> end, <<"pipe">>, 0, method)),

    Readable = sunbeam_js:new_object_with_proto(Stream),
    sunbeam_js:set_prop(Readable, <<"read">>, sunbeam_rt:make_fn(fun(_, _) -> <<"chunk">> end, <<"read">>, 0, method)),

    Incoming = sunbeam_js:new_object_with_proto(Readable),
    sunbeam_js:set_prop(Incoming, <<"shared">>, <<"from_incoming">>),
    sunbeam_js:define_property(Incoming, <<"constProp">>, #{
        value => <<"locked">>, writable => false, enumerable => true, configurable => true
    }),
    sunbeam_js:define_property(Incoming, <<"readOnlyGet">>, #{
        get => sunbeam_rt:make_fn(fun(_, _) -> <<"ro_get">> end, <<"get">>, 0, method),
        set => undefined, enumerable => true, configurable => true
    }),
    sunbeam_js:define_property(Incoming, <<"status">>, #{
        get => sunbeam_rt:make_fn(fun(This, _) -> sunbeam_js:get_prop(This, <<"_status">>) end, <<"get status">>, 0, method),
        set => sunbeam_rt:make_fn(fun(This, [V]) -> sunbeam_js:set_prop(This, <<"_status">>, V) end, <<"set status">>, 1, method),
        enumerable => true, configurable => true
    }),

    {ts_obj, AppReqRef} = AppReq = sunbeam_js:new_object_with_proto(Incoming),
    sunbeam_js:set_prop(AppReq, <<"get">>, sunbeam_rt:make_fn(fun(_, [H]) -> <<"hdr:", H/binary>> end, <<"get">>, 1, method)),
    sunbeam_js:set_prop(AppReq, <<"shared">>, <<"from_app">>),

    %% 1. Request-local arena object with 6-level prototype flattens into {pc, AppReqRef}
    ok = sunbeam_rt:begin_req_arena(),
    try
        Req = sunbeam_js:new_object_with_proto(AppReq),
        ?assertEqual(<<"hdr:host">>, sunbeam_rt:call_method1(Req, <<"get">>, <<"host">>)),
        ?assertNotEqual(undefined, persistent_term:get({sunbeam_pc, AppReqRef}, undefined)),
        %% Child shadowing parent works accurately
        ?assertEqual(<<"from_app">>, sunbeam_js:get_prop(Req, <<"shared">>)),
        %% Level 5 method & value work in 1 BIF
        ?assertEqual(<<"emit:data">>, sunbeam_rt:call_method1(Req, <<"on">>, <<"data">>)),
        ?assertEqual(100, sunbeam_js:get_prop(Req, <<"ancestorVal">>)),
        %% has_prop ('in' operator) hits flattened cache
        ?assertEqual(true, sunbeam_js:has_prop(<<"on">>, Req)),
        ?assertEqual(true, sunbeam_js:has_prop(<<"pipe">>, Req)),
        ?assertEqual(false, sunbeam_js:has_prop(<<"nonexistent">>, Req)),
        %% set_prop on fresh own property:
        %% - writable proto prop ('shared') -> creates own property on Req without touching proto
        sunbeam_js:set_prop(Req, <<"shared">>, <<"own_val">>),
        ?assertEqual(<<"own_val">>, sunbeam_js:get_prop(Req, <<"shared">>)),
        ?assertEqual(<<"from_app">>, sunbeam_js:get_prop(AppReq, <<"shared">>)),
        %% - proto setter ('status') -> invokes setter accurately!
        sunbeam_js:set_prop(Req, <<"status">>, 201),
        ?assertEqual(201, sunbeam_js:get_prop(Req, <<"_status">>)),
        ?assertEqual(201, sunbeam_js:get_prop(Req, <<"status">>)),
        %% - proto getter-only ('readOnlyGet') -> ignores write
        sunbeam_js:set_prop(Req, <<"readOnlyGet">>, <<"hacked">>),
        ?assertEqual(<<"ro_get">>, sunbeam_js:get_prop(Req, <<"readOnlyGet">>)),
        %% - proto non-writable ('constProp') -> ignores write
        sunbeam_js:set_prop(Req, <<"constProp">>, <<"hacked">>),
        ?assertEqual(<<"locked">>, sunbeam_js:get_prop(Req, <<"constProp">>))
    after
        sunbeam_rt:end_req_arena(false)
    end,

    %% 2. Selective ancestor invalidation: mutating level 5 (Emitter) evicts {pc, AppReqRef}
    %%    WITHOUT nuking unrelated Array.prototype / String.prototype shortcuts!
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_pt, str_proto_pc}, undefined)),
    sunbeam_js:set_prop(Emitter, <<"ancestorVal">>, 200),
    sunbeam_js:set_prop(Emitter, <<"addedLate">>, <<"yes">>),
    ?assertEqual(undefined, persistent_term:get({sunbeam_pc, AppReqRef}, undefined)),
    %% Unrelated built-in shortcuts MUST remain intact!
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_pt, str_proto_pc}, undefined)),

    %% Next access sees updated ancestor values AND cleanly re-flattens {pc, AppReqRef}!
    Req2 = sunbeam_js:new_object_with_proto(AppReq),
    ?assertEqual(200, sunbeam_js:get_prop(Req2, <<"ancestorVal">>)),
    ?assertEqual(<<"yes">>, sunbeam_js:get_prop(Req2, <<"addedLate">>)),
    ?assertEqual(true, sunbeam_js:has_prop(<<"addedLate">>, Req2)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_pc, AppReqRef}, undefined)),

    %% 3. Repeated mutation (>= 4 evictions) blacklists ONLY this prototype cleanly
    lists:foreach(fun(K) ->
        sunbeam_js:set_prop(Emitter, <<"ancestorVal">>, 300 + K),
        ?assertEqual(300 + K, sunbeam_js:get_prop(Req2, <<"ancestorVal">>))
    end, lists:seq(1, 5)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_pc, AppReqRef}, undefined)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_pt, arr_proto_pc}, undefined)).

wave14_perf_correctness_test() ->
    sunbeam_rt:reset(),

    %% 1. Fix #1: Mutable global object stamps mutable => true and NEVER retries promote_ro_obj
    {ts_obj, WsRef} = WsObj = sunbeam_js:new_object([{<<"state">>, 0}]),
    ok = sunbeam_rt:begin_req_arena(),
    sunbeam_js:set_prop(WsObj, <<"state">>, 1),
    [{WsRef, WsEntry1}] = ets:lookup(sunbeam_heap, WsRef),
    ?assertEqual(true, maps:get(mutable, WsEntry1, false)),
    ?assertEqual(false, ets:member(sunbeam_promoted_protos, {ro, WsRef})),
    %% Reading repeatedly never promotes and never inserts into sunbeam_promoted_protos
    lists:foreach(fun(_) -> ?assertEqual(1, sunbeam_js:get_prop(WsObj, <<"state">>)) end, lists:seq(1, 20)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, WsRef}, undefined)),
    ?assertEqual(false, ets:member(sunbeam_promoted_protos, {ro, WsRef})),
    ok = sunbeam_rt:end_req_arena(false),

    %% Promoted ro_obj -> mutated -> evicted, watched/ro_promoted stripped, mutable => true set
    {ts_obj, RoRef} = RoObj = sunbeam_js:new_object([{<<"k">>, <<"v1">>}]),
    ok = sunbeam_rt:begin_req_arena(),
    ?assertEqual(<<"v1">>, sunbeam_js:get_prop(RoObj, <<"k">>)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ro, RoRef}, undefined)),
    sunbeam_js:set_prop(RoObj, <<"k">>, <<"v2">>),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, RoRef}, undefined)),
    [{RoRef, RoEntryAfter}] = ets:lookup(sunbeam_heap, RoRef),
    ?assertEqual(true, maps:get(mutable, RoEntryAfter, false)),
    ?assertEqual(false, maps:is_key(watched, RoEntryAfter)),
    ?assertEqual(false, maps:is_key(ro_promoted, RoEntryAfter)),
    ?assertEqual(<<"v2">>, sunbeam_js:get_prop(RoObj, <<"k">>)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% 2. Fix #2: High-Water-Mark zero-erase arena + arr_clean slot safety + tail trim + destroy
    ok = sunbeam_rt:begin_req_arena(),
    %% Req 1: allocate 10 objects with prop <<"stale">> at Ids 1..10
    _ = [sunbeam_js:new_object([{<<"stale">>, I}]) || I <- lists:seq(1, 10)],
    ok = sunbeam_rt:reset_req_arena(),
    %% Req 2: allocate 10 CLEAN arrays at the exact same Ids 1..10 — MUST NOT see <<"stale">>
    Arrs = [sunbeam_js:new_array([I, I * 10]) || I <- lists:seq(1, 10)],
    lists:foreach(fun(A) ->
        ?assertEqual(undefined, sunbeam_js:get_prop(A, <<"stale">>)),
        ?assertEqual(2, sunbeam_js:get_prop(A, <<"length">>)),
        ?assertEqual(3, sunbeam_rt:call_method1(A, <<"push">>, 99))
    end, Arrs),
    ok = sunbeam_rt:reset_req_arena(),
    %% Req 3: spike to 150 allocations -> HWM = 150
    _ = [sunbeam_js:new_object([{<<"big">>, I}]) || I <- lists:seq(1, 150)],
    ok = sunbeam_rt:reset_req_arena(),
    ?assertEqual(150, erlang:get(sunbeam_arena_hwm)),
    %% Req 4: small request (10 allocs) -> HWM > 10 + 64 trims tail -11..-150!
    _ = [sunbeam_js:new_object([{<<"small">>, I}]) || I <- lists:seq(1, 10)],
    ok = sunbeam_rt:reset_req_arena(),
    ?assertEqual(10, erlang:get(sunbeam_arena_hwm)),
    ?assertEqual(undefined, erlang:get(-150)),
    ?assertEqual(undefined, erlang:get(-11)),
    %% Req 5: escape after small alloc (3 objects) MUST erase stale tail -4..-10 and NOT flush them
    Self = self(),
    EscPid = spawn(fun() ->
        ok = sunbeam_rt:begin_req_arena(),
        _ = [sunbeam_js:new_object([{<<"old">>, I}]) || I <- lists:seq(1, 20)],
        ok = sunbeam_rt:reset_req_arena(),
        LiveObj = sunbeam_js:new_object([{<<"live">>, <<"yes">>}]),
        {ts_obj, {lref, Tab, _}} = LiveObj,
        ok = sunbeam_rt:escape_req_arena(),
        TailClean = (erlang:get(-20) =:= undefined andalso erlang:get(-5) =:= undefined),
        EtsHasOld = (ets:lookup(Tab, 15) =/= []),
        Self ! {esc_res, LiveObj, TailClean, EtsHasOld}
    end),
    MRef = erlang:monitor(process, EscPid),
    {LiveObj, TailClean, EtsHasOld} = receive {esc_res, LO, TC, HO} -> {LO, TC, HO} end,
    receive {'DOWN', MRef, process, EscPid, _} -> ok end,
    ?assertEqual(true, TailClean),
    ?assertEqual(false, EtsHasOld),
    ?assertEqual(<<"yes">>, sunbeam_js:get_prop(LiveObj, <<"live">>)),
    %% destroy_req_arena cleans up all pdict slots and ETS table
    ok = sunbeam_rt:destroy_req_arena(),
    ?assertEqual(undefined, erlang:get(sunbeam_arena_tab)),
    ?assertEqual(undefined, erlang:get(sunbeam_arena_hwm)),
    ?assertEqual(undefined, erlang:get(-1)),

    %% 3. Fix #3: Read-only global CJS cell promotion (including undefined sentinel & eviction)
    %% Module-load pattern: cell_new(undefined) then cell_set outside arena stays clean!
    {ts_cell, ModCellRef} = ModCell = sunbeam_rt:cell_new(undefined),
    sunbeam_rt:cell_set(ModCell, <<"parseurl">>),
    {ts_cell, UndefCellRef} = UndefCell = sunbeam_rt:cell_new(undefined),
    {ts_cell, CntCellRef} = CntCell = sunbeam_rt:cell_new(10),
    ?assertEqual('$miss', persistent_term:get({sunbeam_rc, ModCellRef}, '$miss')),
    ok = sunbeam_rt:begin_req_arena(),
    ?assertEqual(<<"parseurl">>, sunbeam_rt:cell_get(ModCell)),
    ?assertEqual(<<"parseurl">>, persistent_term:get({sunbeam_rc, ModCellRef}, '$miss')),
    %% Undefined-valued cell promotes and returns undefined accurately!
    ?assertEqual(undefined, sunbeam_rt:cell_get(UndefCell)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_rc, UndefCellRef}, '$miss')),
    ?assertEqual(undefined, sunbeam_rt:cell_get(UndefCell)),
    %% Mutating promoted cell via cell_set evicts immediately and stamps mutable
    sunbeam_rt:cell_set(ModCell, <<"updated">>),
    ?assertEqual('$miss', persistent_term:get({sunbeam_rc, ModCellRef}, '$miss')),
    ?assertEqual(<<"updated">>, sunbeam_rt:cell_get(ModCell)),
    ?assertEqual('$miss', persistent_term:get({sunbeam_rc, ModCellRef}, '$miss')),
    %% Counter cell promoted on first read, then mutated by post_incr/pre_incr/add_assign evicts cleanly
    ?assertEqual(10, sunbeam_rt:cell_get(CntCell)),
    ?assertEqual(10, persistent_term:get({sunbeam_rc, CntCellRef}, '$miss')),
    ?assertEqual(10, sunbeam_rt:cell_post_incr(CntCell, 1)),
    ?assertEqual('$miss', persistent_term:get({sunbeam_rc, CntCellRef}, '$miss')),
    ?assertEqual(11, sunbeam_rt:cell_get(CntCell)),
    ?assertEqual(12, sunbeam_rt:cell_pre_incr(CntCell, 1)),
    ?assertEqual(17, sunbeam_rt:cell_add_assign(CntCell, 5)),
    ?assertEqual(17, sunbeam_rt:cell_get(CntCell)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% 4. Fix #4: make_fn_direct/5 (all 8 tags, call0..3, call_method0..3, proto chain, construct, bind, apply)
    D0 = sunbeam_rt:make_fn_direct(fun() -> 42 end, direct0, <<"d0">>, 0, arrow),
    D1 = sunbeam_rt:make_fn_direct(fun(A) -> {d1, A} end, direct1, <<"d1">>, 1, regular),
    D2 = sunbeam_rt:make_fn_direct(fun(A, B) -> {d2, A, B} end, direct2, <<"d2">>, 2, arrow),
    D3 = sunbeam_rt:make_fn_direct(fun(A, B, C) -> {d3, A, B, C} end, direct3, <<"d3">>, 3, regular),
    DT0 = sunbeam_rt:make_fn_direct(fun(T) -> {dt0, T} end, direct_this0, <<"dt0">>, 0, method),
    DT1 = sunbeam_rt:make_fn_direct(fun(T, A) -> {dt1, T, A} end, direct_this1, <<"dt1">>, 1, method),
    DT2 = sunbeam_rt:make_fn_direct(fun(T, A, B) -> {dt2, T, A, B} end, direct_this2, <<"dt2">>, 2, regular),
    DT3 = sunbeam_rt:make_fn_direct(fun(T, A, B, C) -> {dt3, T, A, B, C} end, direct_this3, <<"dt3">>, 3, method),

    %% get_mod_atom_for_fn works on direct fns
    ?assertEqual({ok, sunbeam_core_tests}, sunbeam_rt:get_mod_atom_for_fn(D1)),
    ?assertEqual({ok, sunbeam_core_tests}, sunbeam_rt:get_mod_atom_for_fn(DT2)),

    %% Exact arity, missing-arg undefined padding, extra-arg truncation across call0..3 & call/3
    ?assertEqual(42, sunbeam_rt:call0(D0, undefined)),
    ?assertEqual(42, sunbeam_rt:call3(D0, undefined, 1, 2, 3)),
    ?assertEqual({d1, undefined}, sunbeam_rt:call0(D1, undefined)),
    ?assertEqual({d1, 7}, sunbeam_rt:call1(D1, undefined, 7)),
    ?assertEqual({d1, 7}, sunbeam_rt:call3(D1, undefined, 7, 8, 9)),
    ?assertEqual({d2, 1, undefined}, sunbeam_rt:call1(D2, undefined, 1)),
    ?assertEqual({d2, 1, 2}, sunbeam_rt:call2(D2, undefined, 1, 2)),
    ?assertEqual({d3, 1, 2, undefined}, sunbeam_rt:call2(D3, undefined, 1, 2)),
    ?assertEqual({d3, 1, 2, 3}, sunbeam_rt:call3(D3, undefined, 1, 2, 3)),
    ?assertEqual({d3, 1, 2, 3}, sunbeam_rt:call(D3, undefined, [1, 2, 3, 4])),

    %% Method dispatch via call_method0..3 on prototype chain + arena {lref} objects
    Proto = sunbeam_js:new_object([
        {<<"m0">>, DT0},
        {<<"m1">>, DT1},
        {<<"m2">>, DT2},
        {<<"m3">>, DT3}
    ]),
    ok = sunbeam_rt:begin_req_arena(),
    Inst = sunbeam_js:new_object_with_proto(Proto),
    ?assertEqual({dt0, Inst}, sunbeam_rt:call_method0(Inst, <<"m0">>)),
    ?assertEqual({dt1, Inst, <<"x">>}, sunbeam_rt:call_method1(Inst, <<"m1">>, <<"x">>)),
    ?assertEqual({dt1, Inst, undefined}, sunbeam_rt:call_method0(Inst, <<"m1">>)),
    ?assertEqual({dt2, Inst, 1, 2}, sunbeam_rt:call_method2(Inst, <<"m2">>, 1, 2)),
    ?assertEqual({dt3, Inst, 1, 2, 3}, sunbeam_rt:call_method3(Inst, <<"m3">>, 1, 2, 3)),
    ?assertEqual({dt3, Inst, 1, 2, undefined}, sunbeam_rt:call_method2(Inst, <<"m3">>, 1, 2)),

    %% Arena-local direct closure (like Express next()) + local prototype + local RegExp
    LocalNext = sunbeam_rt:make_fn_direct(fun(Err) -> {next, Err} end, direct1, <<"next">>, 1, regular),
    ?assertEqual({next, undefined}, sunbeam_rt:call0(LocalNext, undefined)),
    ?assertEqual({next, <<"err">>}, sunbeam_rt:call1(LocalNext, undefined, <<"err">>)),
    LocalProto = sunbeam_js:new_object([{<<"lp">>, <<"ok">>}]),
    LocalChild = sunbeam_js:new_object_with_proto(LocalProto),
    ?assertEqual(<<"ok">>, sunbeam_js:get_prop(LocalChild, <<"lp">>)),
    LocalRe = sunbeam_js:new_regexp(<<"abc">>, <<>>),
    ?assertEqual(true, sunbeam_rt:call_method1(LocalRe, <<"test">>, <<"xxabcyy">>)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% bind, apply, construct with make_fn_direct
    Bound = sunbeam_rt:bind(DT2, <<"myThis">>, [10]),
    ?assertEqual({dt2, <<"myThis">>, 10, 20}, sunbeam_rt:call1(Bound, ignored, 20)),
    ?assertEqual({dt2, <<"aThis">>, 3, 4}, sunbeam_rt:apply_fn(DT2, <<"aThis">>, [3, 4])),
    CtorDirect = sunbeam_rt:make_fn_direct(
        fun(This, X) ->
            sunbeam_js:set_prop(This, <<"x">>, X),
            undefined
        end,
        direct_this1,
        <<"Box">>,
        1,
        regular
    ),
    Box = sunbeam_rt:construct(CtorDirect, [99]),
    ?assertEqual(99, sunbeam_js:get_prop(Box, <<"x">>)).

wave15_split_props_and_packed_arena_test() ->
    sunbeam_rt:reset(),

    %% 1. sunbeam_props per-property ETS fast path on mutable global objects
    Proto = sunbeam_js:new_object([
        {<<"ping">>, sunbeam_rt:make_fn_direct(
            fun(This, Tag) ->
                Cnt = sunbeam_js:get_prop(This, <<"count">>),
                {pong, Tag, Cnt}
            end,
            direct_this1, <<"ping">>, 1, method
        )}
    ]),
    {ts_obj, WsRef} = Ws = sunbeam_js:new_object_with_proto(Proto),
    sunbeam_js:set_prop(Ws, <<"count">>, 0),
    sunbeam_js:set_prop(Ws, <<"name">>, <<"sock1">>),
    {ts_obj, FrzRef} = Frz = sunbeam_js:new_object([{<<"a">>, 1}, {<<"b">>, 2}]),
    {ts_obj, SpPRef} = SpProto = sunbeam_js:new_object([{<<"v">>, 1}]),

    %% Mutate inside an active request arena -> stamps mutable + split_props + populates sunbeam_props!
    ok = sunbeam_rt:begin_req_arena(),
    sunbeam_js:set_prop(Ws, <<"count">>, 1),
    ?assertEqual(1, ets:lookup_element(sunbeam_props, {WsRef, <<"count">>}, 2, miss)),
    ?assertEqual(<<"sock1">>, ets:lookup_element(sunbeam_props, {WsRef, <<"name">>}, 2, miss)),
    ?assertEqual(Proto, ets:lookup_element(sunbeam_props, {WsRef, '$proto'}, 2, miss)),

    %% Zero-copy updates (including undefined value!) and new-property additions stay consistent
    sunbeam_js:set_prop(Ws, <<"count">>, 42),
    sunbeam_js:set_prop(Ws, <<"opt">>, undefined),
    ?assertEqual(42, sunbeam_js:get_prop(Ws, <<"count">>)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Ws, <<"opt">>)),
    ?assertEqual(true, sunbeam_js:has_prop(<<"opt">>, Ws)),
    ?assertEqual(true, sunbeam_js:has_prop(<<"ping">>, Ws)),
    ?assertEqual(false, sunbeam_js:has_prop(<<"nope">>, Ws)),
    %% Prototype method via {Ref, '$proto'} + missing prop lookup
    ?assertEqual({pong, <<"hi">>, 42}, sunbeam_rt:call_method1(Ws, <<"ping">>, <<"hi">>)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Ws, <<"missing">>)),

    %% Object.keys / values / entries / getOwnPropertyDescriptor / JSON.stringify see latest values!
    ObjCtor = sunbeam_rt:get_global(<<"Object">>),
    Keys = sunbeam_js:array_to_list(sunbeam_rt:call_method1(ObjCtor, <<"keys">>, Ws)),
    ?assertEqual([<<"count">>, <<"name">>, <<"opt">>], Keys),
    Vals = sunbeam_js:array_to_list(sunbeam_rt:call_method1(ObjCtor, <<"values">>, Ws)),
    ?assertEqual([42, <<"sock1">>, undefined], Vals),
    Desc = sunbeam_js:get_own_property_descriptor(Ws, <<"count">>),
    ?assertEqual(42, sunbeam_js:get_prop(Desc, <<"value">>)),
    Json = sunbeam_builtins:json_stringify(Ws, undefined, undefined),
    ?assertEqual(<<"{\"count\":42,\"name\":\"sock1\"}">>, Json),

    %% delete removes from sunbeam_props AND sunbeam_heap
    ?assertEqual(true, sunbeam_js:del_prop(Ws, <<"opt">>)),
    ?assertEqual(miss, ets:lookup_element(sunbeam_props, {WsRef, <<"opt">>}, 2, miss)),
    ?assertEqual(false, sunbeam_js:has_prop(<<"opt">>, Ws)),

    %% Generic Object.defineProperty({enumerable: false}) preserves latest split value!
    sunbeam_js:set_prop(Ws, <<"count">>, 77),
    sunbeam_js:define_property(Ws, <<"count">>, #{enumerable => false}),
    ?assertEqual({'$sunbeam_val_desc', 77}, ets:lookup_element(sunbeam_props, {WsRef, <<"count">>}, 2, miss)),
    ?assertNotEqual(miss, ets:lookup_element(sunbeam_props, {WsRef, '$proto'}, 2, miss)),
    ?assertEqual(77, sunbeam_js:get_prop(Ws, <<"count">>)),
    ?assertEqual([<<"name">>], sunbeam_js:array_to_list(sunbeam_rt:call_method1(ObjCtor, <<"keys">>, Ws))),

    %% Converting a split prop to a getter invokes the getter instead of returning stale data
    sunbeam_js:define_property(Ws, <<"name">>, #{
        get => sunbeam_rt:make_fn_direct(fun() -> <<"computed">> end, direct0, <<"get">>, 0, method),
        enumerable => true, configurable => true
    }),
    ?assertEqual(<<"computed">>, sunbeam_js:get_prop(Ws, <<"name">>)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% Object.freeze hydrates latest split_props and evicts all rows from sunbeam_props
    ok = sunbeam_rt:begin_req_arena(),
    sunbeam_js:set_prop(Frz, <<"a">>, 10),
    ?assertEqual(10, ets:lookup_element(sunbeam_props, {FrzRef, <<"a">>}, 2, miss)),
    sunbeam_js:freeze(Frz),
    ?assertEqual(miss, ets:lookup_element(sunbeam_props, {FrzRef, <<"a">>}, 2, miss)),
    ?assertEqual(miss, ets:lookup_element(sunbeam_props, {FrzRef, '$proto'}, 2, miss)),
    sunbeam_js:set_prop(Frz, <<"a">>, 999),
    ?assertEqual(10, sunbeam_js:get_prop(Frz, <<"a">>)),

    %% Split mutable object used as a prototype evicts split_props on mark_watched & invalidates {sunbeam_pc, ...}
    sunbeam_js:set_prop(SpProto, <<"v">>, 2),
    ?assertEqual(2, ets:lookup_element(sunbeam_props, {SpPRef, <<"v">>}, 2, miss)),
    Child = sunbeam_js:new_object_with_proto(SpProto),
    ?assertEqual(2, sunbeam_js:get_prop(Child, <<"v">>)),
    ?assertEqual(miss, ets:lookup_element(sunbeam_props, {SpPRef, <<"v">>}, 2, miss)),
    sunbeam_js:set_prop(SpProto, <<"v">>, 3),
    ?assertEqual(3, sunbeam_js:get_prop(Child, <<"v">>)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% 2. Packed 1-slot arena arrays + escape/flush + zero sunbeam_arena_arrs
    Self = self(),
    ArrWorker = spawn(fun() ->
        ok = sunbeam_rt:begin_req_arena(),
        ?assertEqual(undefined, erlang:get(sunbeam_arena_arrs)),
        A1 = sunbeam_js:new_array([10, 20]),
        ?assertEqual(3, sunbeam_rt:call_method1(A1, <<"push">>, 30)),
        ?assertEqual(30, sunbeam_rt:call_method0(A1, <<"pop">>)),
        ?assertEqual([10, 20], sunbeam_js:array_to_list(A1)),
        %% Slow array (custom property) + match array both survive escape/flush!
        A2 = sunbeam_js:new_array([1, 2, 3]),
        sunbeam_js:set_prop(A2, <<"tag">>, <<"slow_arr">>),
        ?assertEqual(<<"slow_arr">>, sunbeam_js:get_prop(A2, <<"tag">>)),
        ?assertEqual([1, 2, 3], sunbeam_js:array_to_list(A2)),
        M = sunbeam_js:new_match_array([<<"ab">>, <<"b">>], 4, <<"xxxxab">>, undefined),
        ok = sunbeam_rt:escape_req_arena(),
        Self ! {packed_arrs, A1, A2, M}
    end),
    MRef = erlang:monitor(process, ArrWorker),
    {EscA1, EscA2, EscM} = receive {packed_arrs, X1, X2, X3} -> {X1, X2, X3} end,
    receive {'DOWN', MRef, process, ArrWorker, _} -> ok end,
    ?assertEqual([10, 20], sunbeam_js:array_to_list(EscA1)),
    ?assertEqual([1, 2, 3], sunbeam_js:array_to_list(EscA2)),
    ?assertEqual(<<"slow_arr">>, sunbeam_js:get_prop(EscA2, <<"tag">>)),
    ?assertEqual([<<"ab">>, <<"b">>], sunbeam_js:array_to_list(EscM)),
    ?assertEqual(4, sunbeam_js:get_prop(EscM, <<"index">>)),

    %% 3. put_heap_noscan single-value escape: primitive write keeps arena; local ref escapes safely
    GlobalHolder = sunbeam_js:new_object([{<<"p">>, 0}]),
    ok = sunbeam_rt:begin_req_arena(),
    sunbeam_js:set_prop(GlobalHolder, <<"p">>, 123),
    ?assertNotEqual(undefined, erlang:get(sunbeam_arena_pdict)),
    LocalVal = sunbeam_js:new_object([{<<"inner">>, <<"escaped_ok">>}]),
    sunbeam_js:set_prop(GlobalHolder, <<"obj">>, LocalVal),
    ?assertEqual(undefined, erlang:get(sunbeam_arena_pdict)),
    ?assertEqual(<<"escaped_ok">>, sunbeam_js:get_prop(sunbeam_js:get_prop(GlobalHolder, <<"obj">>), <<"inner">>)),
    ok = sunbeam_rt:destroy_req_arena().

wave16_ro_fn_regexp_arr_promotion_test() ->
    sunbeam_rt:reset(),

    %% 1. Read-only global fn_lite promotion + lazy .prototype / expando mutation eviction
    {ts_fn, MwRef} = MwFn = sunbeam_rt:make_fn_direct(
        fun(Req, _Res, Next) -> {mw, Req, Next} end,
        direct3, <<"mw">>, 3, regular
    ),
    {ts_fn, CtorRef} = CtorFn = sunbeam_rt:make_fn_direct(
        fun(This, V) -> sunbeam_js:set_prop(This, <<"v">>, V), undefined end,
        direct_this1, <<"Item">>, 1, regular
    ),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, MwRef}, undefined)),
    ok = sunbeam_rt:begin_req_arena(),
    %% Reading .length on fn_lite promotes {fn_lite, ...} into {sunbeam_ro, MwRef}!
    ?assertEqual(3, sunbeam_js:get_prop(MwFn, <<"length">>)),
    ?assertEqual(<<"mw">>, sunbeam_js:get_prop(MwFn, <<"name">>)),
    ?assertMatch({fn_lite, regular, {direct3, _}, <<"mw">>, 3}, persistent_term:get({sunbeam_ro, MwRef}, undefined)),
    ?assertMatch([{MwRef, fn_lite, regular, _, <<"mw">>, 3}], sunbeam_rt:heap_lookup(MwRef)),
    %% Calling fn.call(...) hits {sunbeam_ro, MwRef} cleanly
    ?assertEqual({mw, <<"r">>, <<"n">>}, sunbeam_rt:call_method(MwFn, <<"call">>, [undefined, <<"r">>, <<"res">>, <<"n">>])),
    %% Attaching an expando property evicts {sunbeam_ro, MwRef} and stamps mutable
    sunbeam_js:set_prop(MwFn, <<"route">>, <<"/api">>),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, MwRef}, undefined)),
    ?assertEqual(<<"/api">>, sunbeam_js:get_prop(MwFn, <<"route">>)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, MwRef}, undefined)),
    %% Lazy .prototype creation on a promoted fn_lite evicts cleanly and constructs instances
    ?assertEqual(1, sunbeam_js:get_prop(CtorFn, <<"length">>)),
    ?assertMatch({fn_lite, regular, _, <<"Item">>, 1}, persistent_term:get({sunbeam_ro, CtorRef}, undefined)),
    CtorProto = sunbeam_js:get_prop(CtorFn, <<"prototype">>),
    ?assert(sunbeam_js:is_object_like(CtorProto)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, CtorRef}, undefined)),
    Item = sunbeam_rt:construct(CtorFn, [55]),
    ?assertEqual(55, sunbeam_js:get_prop(Item, <<"v">>)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% 2. Immutable global RegExp promotion (per-process lastIndex does NOT evict!)
    {ts_regexp, ReRef} = Re = sunbeam_js:new_regexp(<<"([a-z]+)=([0-9]+)">>, <<"g">>),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, ReRef}, undefined)),
    ok = sunbeam_rt:begin_req_arena(),
    ?assertEqual(true, sunbeam_rt:call_method1(Re, <<"test">>, <<"a=1 b=2">>)),
    ?assertMatch({ro, #{type := regexp}}, persistent_term:get({sunbeam_ro, ReRef}, undefined)),
    ?assertEqual(3, sunbeam_js:get_prop(Re, <<"lastIndex">>)),
    ?assertEqual(true, sunbeam_rt:call_method1(Re, <<"test">>, <<"a=1 b=2">>)),
    ?assertEqual(7, sunbeam_js:get_prop(Re, <<"lastIndex">>)),
    ?assertEqual(false, sunbeam_rt:call_method1(Re, <<"test">>, <<"a=1 b=2">>)),
    ?assertEqual(0, sunbeam_js:get_prop(Re, <<"lastIndex">>)),
    %% Still promoted after all lastIndex updates!
    ?assertMatch({ro, #{type := regexp}}, persistent_term:get({sunbeam_ro, ReRef}, undefined)),
    %% Attaching an expando property evicts {sunbeam_ro, ReRef}
    sunbeam_js:set_prop(Re, <<"tag">>, <<"custom">>),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, ReRef}, undefined)),
    ?assertEqual(<<"custom">>, sunbeam_js:get_prop(Re, <<"tag">>)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% 3. Read-only global array promotion (dense + sparse + mutation eviction & zero re-promotion)
    %% Module-load registration (outside arena) keeps array clean
    {ts_arr, StackRef} = Stack = sunbeam_js:new_array(),
    _ = sunbeam_rt:call_method1(Stack, <<"push">>, <<"layer0">>),
    _ = sunbeam_rt:call_method1(Stack, <<"push">>, <<"layer1">>),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ra, StackRef}, undefined)),

    %% Sparse global array built outside arena
    {ts_arr, SparseRef} = Sparse = sunbeam_js:new_array(),
    sunbeam_js:set_prop(Sparse, 2, <<"two">>),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ra, SparseRef}, undefined)),

    ok = sunbeam_rt:begin_req_arena(),
    %% Reading Stack.length promotes dense tuple snapshot into {sunbeam_ra, StackRef}
    ?assertEqual(2, sunbeam_js:get_prop(Stack, <<"length">>)),
    ?assertEqual({dense, 2, {<<"layer0">>, <<"layer1">>}}, persistent_term:get({sunbeam_ra, StackRef}, undefined)),
    ?assertEqual(<<"layer0">>, sunbeam_js:get_prop(Stack, 0)),
    ?assertEqual(<<"layer1">>, sunbeam_js:get_prop(Stack, 1)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Stack, 5)),
    ?assertEqual([<<"layer0">>, <<"layer1">>], sunbeam_js:array_to_list(Stack)),
    ?assertEqual(true, sunbeam_rt:call_method1(Stack, <<"includes">>, <<"layer1">>)),

    %% Sparse array promotes as {sparse, 3, #{2 => <<"two">>}} preserving holes
    ?assertEqual(3, sunbeam_js:get_prop(Sparse, <<"length">>)),
    ?assertEqual({sparse, 3, #{2 => <<"two">>}}, persistent_term:get({sunbeam_ra, SparseRef}, undefined)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Sparse, 0)),
    ?assertEqual(<<"two">>, sunbeam_js:get_prop(Sparse, 2)),
    ?assertEqual(false, sunbeam_js:has_prop(0, Sparse)),
    ?assertEqual(true, sunbeam_js:has_prop(2, Sparse)),

    %% Mutating promoted Stack evicts {sunbeam_ra, StackRef} & marks mutable (never re-promotes!)
    ?assertEqual(3, sunbeam_rt:call_method1(Stack, <<"push">>, <<"layer2">>)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ra, StackRef}, undefined)),
    ?assertEqual(3, sunbeam_js:get_prop(Stack, <<"length">>)),
    ?assertEqual(<<"layer2">>, sunbeam_js:get_prop(Stack, 2)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ra, StackRef}, undefined)),

    %% Adding a custom prop to Sparse triggers mark_arr_slow -> evicts {sunbeam_ra, SparseRef}
    sunbeam_js:set_prop(Sparse, <<"extra">>, 99),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ra, SparseRef}, undefined)),
    ?assertEqual(99, sunbeam_js:get_prop(Sparse, <<"extra">>)),
    ok = sunbeam_rt:destroy_req_arena().

wave17_atomics_maxro_fastfn_test() ->
    sunbeam_rt:reset(),

    %% 1. Win 1: Lock-free OTP atomics for global numeric cells + overflow + non-int retirement
    {ts_cell, CRef} = Counter = sunbeam_rt:cell_new(0),
    ?assertEqual(0, sunbeam_rt:cell_post_incr(Counter, 1)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ac, CRef}, undefined)),
    ?assertEqual(1, sunbeam_rt:cell_get(Counter)),
    ?assertEqual(2, sunbeam_rt:cell_pre_incr(Counter, 1)),
    ?assertEqual(12, sunbeam_rt:cell_add_assign(Counter, 10)),
    ?assertEqual(12, sunbeam_rt:cell_get(Counter)),
    %% Integer cell_set keeps it atomic!
    ?assertEqual(0, sunbeam_rt:cell_set(Counter, 0)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ac, CRef}, undefined)),

    %% 16-core parallel stress on promoted atomic cell: exact 0..7999 unique values!
    Self = self(),
    Pids = [spawn_link(fun() ->
        Vals = [sunbeam_rt:cell_post_incr(Counter, 1) || _ <- lists:seq(1, 500)],
        Self ! {ac_done, self(), Vals}
    end) || _ <- lists:seq(1, 16)],
    AllVals = lists:flatmap(fun(P) -> receive {ac_done, P, Vs} -> Vs after 5000 -> error(ac_timeout) end end, Pids),
    ?assertEqual(8000, sunbeam_rt:cell_get(Counter)),
    ?assertEqual(lists:seq(0, 7999), lists:sort(AllVals)),

    %% Non-integer cell_set cleanly retires {sunbeam_ac, CRef} back to ETS & never re-promotes
    ?assertEqual(<<"str">>, sunbeam_rt:cell_set(Counter, <<"str">>)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ac, CRef}, undefined)),
    ?assertEqual(<<"str">>, sunbeam_rt:cell_get(Counter)),
    ?assertEqual(<<"str1">>, sunbeam_rt:cell_add_assign(Counter, 1)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ac, CRef}, undefined)),

    %% Float delta & MAX_SAFE_INTEGER overflow retire cleanly back to ETS
    {ts_cell, FRef} = FltCell = sunbeam_rt:cell_new(10),
    ?assertEqual(11, sunbeam_rt:cell_pre_incr(FltCell, 1)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ac, FRef}, undefined)),
    ?assertEqual(12.5, sunbeam_rt:cell_add_assign(FltCell, 1.5)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ac, FRef}, undefined)),
    ?assertEqual(12.5, sunbeam_rt:cell_get(FltCell)),

    {ts_cell, OvRef} = OvCell = sunbeam_rt:cell_new(0),
    ?assertEqual(1, sunbeam_rt:cell_pre_incr(OvCell, 1)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ac, OvRef}, undefined)),
    ?assertEqual(9007199254740991, sunbeam_rt:cell_set(OvCell, 9007199254740991)),
    Rolled = sunbeam_rt:cell_pre_incr(OvCell, 1),
    ?assert(is_float(Rolled)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ac, OvRef}, undefined)),

    %% 2. Win 2: Pre-server-start global RO objects promote; mutable objects stay out of PT
    {ts_obj, PostMutRef} = PostMut = sunbeam_js:new_object([{<<"x">>, 1}]),
    {ts_obj, PostRoRef} = PostRo = sunbeam_js:new_object([{<<"y">>, 99}]),
    ?assert(PostRoRef > PostMutRef),
    ok = sunbeam_rt:begin_req_arena(),
    sunbeam_js:set_prop(PostMut, <<"x">>, 2),
    ?assertEqual(2, sunbeam_js:get_prop(PostMut, <<"x">>)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, PostMutRef}, undefined)),
    ?assertEqual(99, sunbeam_js:get_prop(PostRo, <<"y">>)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ro, PostRoRef}, undefined)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% 3. Win 3: Pure in-memory zero-ref {ts_fast_fn, Tag, DirectFun, NameBin, JsArity}
    FF0 = {ts_fast_fn, direct0, fun() -> 7 end, <<"f0">>, 0},
    FF1 = {ts_fast_fn, direct1, fun(A) -> A * 3 end, <<"f1">>, 1},
    FF2 = {ts_fast_fn, direct2, fun(A, B) -> A + B end, <<"f2">>, 2},
    FF3 = {ts_fast_fn, direct3, fun(A, B, C) -> {A, B, C} end, <<"f3">>, 3},
    FFT1 = {ts_fast_fn, direct_this1, fun(This, X) -> {This, X} end, <<"ft1">>, 1},
    FFT2 = {ts_fast_fn, direct_this2, fun(This, A, B) -> {This, A, B} end, <<"ft2">>, 2},

    ?assertEqual(<<"function">>, sunbeam_js:typeof(FF1)),
    ?assertEqual(true, sunbeam_js:to_bool(FF1)),
    ?assertEqual(1, sunbeam_js:get_prop(FF1, <<"length">>)),
    ?assertEqual(<<"f1">>, sunbeam_js:get_prop(FF1, <<"name">>)),
    ?assertEqual(true, sunbeam_js:has_own_prop(FF1, <<"length">>)),
    ?assertEqual([<<"length">>, <<"name">>], sunbeam_js:own_keys(FF1)),
    ?assertEqual(<<"function f1() { [native code] }">>, sunbeam_js:to_string(FF1)),
    ObjProtoToStr = sunbeam_js:get_prop(sunbeam_rt:get_state({proto, object}, undefined), <<"toString">>),
    ?assertEqual(<<"[object Function]">>, sunbeam_rt:call0(ObjProtoToStr, FF1)),
    ?assertEqual({ok, sunbeam_core_tests}, sunbeam_rt:get_mod_atom_for_fn(FF1)),
    ?assertEqual(false, sunbeam_rt:is_constructor(FF1)),

    %% Zero-list call0..3, call/3, .call, .apply, .bind
    ?assertEqual(7, sunbeam_rt:call0(FF0, undefined)),
    ?assertEqual(15, sunbeam_rt:call1(FF1, undefined, 5)),
    ?assertEqual(9, sunbeam_rt:call2(FF2, undefined, 4, 5)),
    ?assertEqual({1, 2, undefined}, sunbeam_rt:call2(FF3, undefined, 1, 2)),
    ?assertEqual({1, 2, 3}, sunbeam_rt:call3(FF3, undefined, 1, 2, 3)),
    ?assertEqual({<<"T">>, 99}, sunbeam_rt:call_method2(FFT1, <<"call">>, <<"T">>, 99)),
    ?assertEqual({<<"T">>, 1, 2}, sunbeam_rt:call_method3(FFT2, <<"call">>, <<"T">>, 1, 2)),
    ?assertEqual({<<"T">>, 1, 2}, sunbeam_rt:call_method2(FFT2, <<"apply">>, <<"T">>, sunbeam_js:new_array([1, 2]))),
    BoundFF = sunbeam_rt:call_method2(FFT2, <<"bind">>, <<"BT">>, 10),
    ?assertEqual({<<"BT">>, 10, 20}, sunbeam_rt:call1(BoundFF, ignored, 20)),

    %% Interop with Array.map, String.replace, JSON.stringify, Promise.then, OTP lists:map
    Mapped = sunbeam_rt:call_method1(sunbeam_js:new_array([2, 3, 4]), <<"map">>, FF1),
    ?assertEqual([6, 9, 12], sunbeam_js:array_to_list(Mapped)),
    RepFn = {ts_fast_fn, direct1, fun(M) -> <<"[", M/binary, "]">> end, <<"rep">>, 1},
    ?assertEqual(<<"a[b]c">>, sunbeam_rt:call_method2(<<"abc">>, <<"replace">>, <<"b">>, RepFn)),
    ?assertEqual(<<"{\"a\":1}">>, sunbeam_builtins:json_stringify(sunbeam_js:new_object([{<<"a">>, 1}, {<<"fn">>, FF1}]), undefined, undefined)),
    P1 = sunbeam_rt:call_method1(sunbeam_rt:get_global(<<"Promise">>), <<"resolve">>, 10),
    P2 = sunbeam_rt:call_method1(P1, <<"then">>, FF1),
    ResCell = sunbeam_rt:cell_new(undefined),
    sunbeam_builtins:promise_attach_erl(P2, fun(fulfilled, V) -> sunbeam_rt:cell_set(ResCell, V) end),
    sunbeam_event_loop:drain(),
    ?assertEqual(30, sunbeam_rt:cell_get(ResCell)),
    OtpLists = sunbeam_rt:import_otp(lists),
    OtpMapped = sunbeam_rt:call_method2(OtpLists, <<"map">>, FF1, sunbeam_js:new_array([1, 2, 3])),
    ?assertEqual([3, 6, 9], sunbeam_js:array_to_list(OtpMapped)),

    %% Escape safety: 0-capture ts_fast_fn does NOT escape arena; lref-capturing ts_fast_fn DOES escape!
    GlobalSink = sunbeam_js:new_object(),
    EscWorker = spawn(fun() ->
        ok = sunbeam_rt:begin_req_arena(),
        %% 0-capture fast fn stored in global keeps arena intact
        ZeroCap = {ts_fast_fn, direct0, fun() -> 123 end, <<"zc">>, 0},
        sunbeam_js:set_prop(GlobalSink, <<"zc">>, ZeroCap),
        StayedLocal = (erlang:get(sunbeam_arena_pdict) =/= undefined),
        %% lref-capturing fast fn stored in global escapes arena safely!
        LocalObj = sunbeam_js:new_object([{<<"secret">>, <<"ok42">>}]),
        CapFn = {ts_fast_fn, direct0, fun() -> sunbeam_js:get_prop(LocalObj, <<"secret">>) end, <<"cap">>, 0},
        sunbeam_js:set_prop(GlobalSink, <<"cap">>, CapFn),
        EscapedNow = (erlang:get(sunbeam_arena_pdict) =:= undefined),
        ok = sunbeam_rt:destroy_req_arena(),
        Self ! {ff_esc, StayedLocal, EscapedNow}
    end),
    MRef = erlang:monitor(process, EscWorker),
    {StayedLocal, EscapedNow} = receive {ff_esc, SL, EN} -> {SL, EN} end,
    receive {'DOWN', MRef, process, EscWorker, _} -> ok end,
    ?assertEqual(true, StayedLocal),
    ?assertEqual(true, EscapedNow),
    ?assertEqual(123, sunbeam_rt:call0(sunbeam_js:get_prop(GlobalSink, <<"zc">>), undefined)),
    ?assertEqual(<<"ok42">>, sunbeam_rt:call0(sunbeam_js:get_prop(GlobalSink, <<"cap">>), undefined)).

wave18_post_init_rorder_set_props_fast_test() ->
    sunbeam_rt:reset(),
    PostBase = 1099511627776,

    %% 1. Win 1: Compile-time ?POST_INIT_REF_BASE guard via mark_server_started/0
    {ts_obj, PreObjRef} = PreObj = sunbeam_js:new_object([{<<"k">>, <<"pre">>}]),
    {ts_arr, PreArrRef} = PreArr = sunbeam_js:new_array([10, 20]),
    {ts_fn, PreFnRef} = PreFn = sunbeam_rt:make_fn_direct(fun(X) -> X + 1 end, direct1, <<"preFn">>, 1, regular),
    {ts_cell, PreCellRef} = PreCell = sunbeam_rt:cell_new(0),
    ?assert(PreObjRef < PostBase),
    ?assert(PreArrRef < PostBase),
    ?assert(PreFnRef < PostBase),
    ?assert(PreCellRef < PostBase),

    ok = sunbeam_rt:mark_server_started(),
    %% Idempotent second call
    ok = sunbeam_rt:mark_server_started(),

    %% All post-init global allocations get Ref >= POST_INIT_REF_BASE and skip PT promotion
    {ts_obj, PostObjRef} = PostObj = sunbeam_js:new_object([{<<"a">>, 1}]),
    {ts_obj, PostDescRef} = PostDescObj = sunbeam_js:new_object([{<<"plain">>, <<"ok">>}]),
    GetterCnt = sunbeam_rt:cell_new(0),
    sunbeam_js:define_getter(PostDescObj, <<"dyn">>, sunbeam_rt:make_native_fn(fun(_, _) -> sunbeam_rt:cell_pre_incr(GetterCnt, 1) end, <<"get">>, 0)),
    {ts_arr, PostArrRef} = PostArr = sunbeam_js:new_array([1, 2, 3]),
    {ts_fn, PostFnRef} = PostFn = sunbeam_rt:make_fn_direct(fun(X) -> X * 2 end, direct1, <<"postFn">>, 1, regular),
    {ts_cell, PostCellRef} = PostCell = sunbeam_rt:cell_new(5),
    {ts_promise, PostPromRef} = sunbeam_builtins:promise_new(),
    {ts_regexp, PostReRef} = sunbeam_js:new_regexp(<<"abc">>, <<"">>),
    ?assert(PostObjRef >= PostBase),
    ?assert(PostArrRef >= PostBase),
    ?assert(PostFnRef >= PostBase),
    ?assert(PostCellRef >= PostBase),
    ?assert(PostPromRef >= PostBase),
    ?assert(PostReRef >= PostBase),

    ok = sunbeam_rt:begin_req_arena(),
    %% Pre-init objects STILL promote to PT
    ?assertEqual(<<"pre">>, sunbeam_js:get_prop(PreObj, <<"k">>)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ro, PreObjRef}, undefined)),
    ?assertEqual(2, sunbeam_js:get_prop(PreArr, <<"length">>)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ra, PreArrRef}, undefined)),
    ?assertEqual(0, sunbeam_rt:cell_post_incr(PreCell, 1)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ac, PreCellRef}, undefined)),
    ?assertEqual(42, sunbeam_rt:call1(PreFn, undefined, 41)),
    %% Post-init objects work identically WITHOUT creating any PT entries, AND auto-seed sunbeam_props on first read!
    ?assertEqual(1, sunbeam_js:get_prop(PostObj, <<"a">>)),
    ?assertEqual(1, ets:lookup_element(sunbeam_props, {PostObjRef, <<"a">>}, 2)),
    ?assertNotEqual(miss, ets:lookup_element(sunbeam_props, {PostObjRef, '$proto'}, 2, miss)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, PostObjRef}, undefined)),
    %% Post-init object with own getter descriptor seeds '$sunbeam_desc' AND '$proto'
    ?assert(PostDescRef >= PostBase),
    ?assertEqual(<<"ok">>, sunbeam_js:get_prop(PostDescObj, <<"plain">>)),
    ?assertEqual(<<"ok">>, ets:lookup_element(sunbeam_props, {PostDescRef, <<"plain">>}, 2)),
    ?assertEqual('$sunbeam_desc', ets:lookup_element(sunbeam_props, {PostDescRef, <<"dyn">>}, 2)),
    ?assertNotEqual(miss, ets:lookup_element(sunbeam_props, {PostDescRef, '$proto'}, 2, miss)),
    ?assertEqual(1, sunbeam_js:get_prop(PostDescObj, <<"dyn">>)),
    ?assertEqual(2, sunbeam_js:get_prop(PostDescObj, <<"dyn">>)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, PostDescRef}, undefined)),
    %% Subsequent write updates sunbeam_props in place
    sunbeam_js:set_prop(PostObj, <<"b">>, 2),
    ?assertEqual(2, sunbeam_js:get_prop(PostObj, <<"b">>)),
    ?assertEqual(2, ets:lookup_element(sunbeam_props, {PostObjRef, <<"b">>}, 2)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, PostObjRef}, undefined)),
    ?assertEqual(3, sunbeam_js:get_prop(PostArr, <<"length">>)),
    ?assertEqual(2, sunbeam_js:get_prop(PostArr, 1)),
    ?assertEqual([1, 2, 3], sunbeam_js:array_to_list(PostArr)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ra, PostArrRef}, undefined)),
    ?assertEqual(14, sunbeam_rt:call1(PostFn, undefined, 7)),
    ?assertEqual(<<"postFn">>, sunbeam_js:get_prop(PostFn, <<"name">>)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, PostFnRef}, undefined)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_fc, PostFnRef}, undefined)),
    ?assertEqual(5, sunbeam_rt:cell_get(PostCell)),
    ?assertEqual(5, sunbeam_rt:cell_post_incr(PostCell, 1)),
    ?assertEqual(7, sunbeam_rt:cell_pre_incr(PostCell, 1)),
    ?assertEqual(17, sunbeam_rt:cell_add_assign(PostCell, 10)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_rc, PostCellRef}, undefined)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ac, PostCellRef}, undefined)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% 2. Win 2: Reversed rorder preserves exact ECMAScript key insertion order
    SymCtor = sunbeam_rt:get_global(<<"Symbol">>),
    Sym1 = sunbeam_rt:call1(SymCtor, undefined, <<"s1">>),
    Sym2 = sunbeam_rt:call1(SymCtor, undefined, <<"s2">>),
    OrdObj = sunbeam_js:new_object([{<<"first">>, 1}, {<<"second">>, 2}]),
    sunbeam_js:set_prop(OrdObj, <<"third">>, 3),
    sunbeam_js:set_prop(OrdObj, <<"2">>, <<"idx2">>),
    sunbeam_js:set_prop(OrdObj, <<"0">>, <<"idx0">>),
    sunbeam_js:set_prop(OrdObj, Sym1, <<"sym1">>),
    sunbeam_js:define_property(OrdObj, <<"fourth">>, #{value => 4, writable => true, enumerable => true, configurable => true}),
    sunbeam_js:define_getter(OrdObj, <<"fifth">>, sunbeam_rt:make_native_fn(fun(_, _) -> 5 end, <<"get">>, 0)),
    sunbeam_js:set_prop(OrdObj, Sym2, <<"sym2">>),
    %% Updating an existing property does NOT change its insertion order
    sunbeam_js:set_prop(OrdObj, <<"first">>, 100),
    ?assertEqual(
        [<<"0">>, <<"2">>, <<"first">>, <<"second">>, <<"third">>, <<"fourth">>, <<"fifth">>, Sym1, Sym2],
        sunbeam_js:own_keys(OrdObj)
    ),
    %% Delete + re-add moves the re-added key to the END of string keys!
    ?assertEqual(true, sunbeam_js:del_prop(OrdObj, <<"second">>)),
    sunbeam_js:set_prop(OrdObj, <<"second">>, 200),
    ?assertEqual(
        [<<"0">>, <<"2">>, <<"first">>, <<"third">>, <<"fourth">>, <<"fifth">>, <<"second">>],
        sunbeam_js:own_enumerable_keys(OrdObj)
    ),
    ?assertEqual(<<"{\"0\":\"idx0\",\"2\":\"idx2\",\"first\":100,\"third\":3,\"fourth\":4,\"fifth\":5,\"second\":200}">>,
                 sunbeam_builtins:json_stringify(OrdObj, undefined, undefined)),
    %% JSON.parse -> JSON.stringify round-trip preserves exact key order
    Parsed = sunbeam_builtins:json_parse(<<"{\"z\":1,\"a\":2,\"m\":3}">>, undefined),
    ?assertEqual([<<"z">>, <<"a">>, <<"m">>], sunbeam_js:own_keys(Parsed)),
    ?assertEqual(<<"{\"z\":1,\"a\":2,\"m\":3}">>, sunbeam_builtins:json_stringify(Parsed, undefined, undefined)),
    %% Legacy forward-order object (like sunbeam_node_helpers/querystring) works identically
    LegacyObj = sunbeam_js:new_object_from_map(
        #{<<"alpha">> => {v, 1}, <<"beta">> => {v, 2}},
        [<<"alpha">>, <<"beta">>]
    ),
    ?assertEqual([<<"alpha">>, <<"beta">>], sunbeam_js:own_keys(LegacyObj)),
    sunbeam_js:set_prop(LegacyObj, <<"gamma">>, 3),
    ?assertEqual([<<"alpha">>, <<"beta">>, <<"gamma">>], sunbeam_js:own_keys(LegacyObj)),
    ?assertEqual(<<"{\"alpha\":1,\"beta\":2,\"gamma\":3}">>,
                 sunbeam_builtins:json_stringify(LegacyObj, undefined, undefined)),

    %% 3. Win 3: sunbeam_js:set_props_fast/2 (arena rorder, arena legacy order, global, frozen, setter fallback)
    ok = sunbeam_rt:begin_req_arena(),
    ArenaRes = sunbeam_js:new_object([{<<"statusCode">>, 200}, {<<"headersSent">>, false}]),
    ok = sunbeam_js:set_props_fast(ArenaRes, #{
        <<"statusCode">> => 201,
        <<"headersSent">> => true,
        <<"writableEnded">> => true,
        <<"writableFinished">> => true
    }),
    ?assertEqual(201, sunbeam_js:get_prop(ArenaRes, <<"statusCode">>)),
    ?assertEqual(true, sunbeam_js:get_prop(ArenaRes, <<"headersSent">>)),
    ?assertEqual(true, sunbeam_js:get_prop(ArenaRes, <<"writableEnded">>)),
    ?assertEqual(true, sunbeam_js:get_prop(ArenaRes, <<"writableFinished">>)),
    ArenaKeys = sunbeam_js:own_keys(ArenaRes),
    ?assertEqual([<<"statusCode">>, <<"headersSent">>], lists:sublist(ArenaKeys, 2)),
    ?assertEqual(4, length(ArenaKeys)),

    %% Arena object with legacy forward `order` (updating existing keys only keeps order intact)
    ArenaLegacy = sunbeam_js:new_object_from_map(
        #{<<"statusCode">> => {v, 200}, <<"headersSent">> => {v, false}},
        [<<"statusCode">>, <<"headersSent">>]
    ),
    ok = sunbeam_js:set_props_fast(ArenaLegacy, #{<<"statusCode">> => 404, <<"headersSent">> => true}),
    ?assertEqual(404, sunbeam_js:get_prop(ArenaLegacy, <<"statusCode">>)),
    ?assertEqual(true, sunbeam_js:get_prop(ArenaLegacy, <<"headersSent">>)),
    ?assertEqual([<<"statusCode">>, <<"headersSent">>], sunbeam_js:own_keys(ArenaLegacy)),
    %% Adding new key onto legacy arena object migrates cleanly to rorder
    ok = sunbeam_js:set_props_fast(ArenaLegacy, #{<<"extra">> => <<"ok">>}),
    ?assertEqual([<<"statusCode">>, <<"headersSent">>, <<"extra">>], sunbeam_js:own_keys(ArenaLegacy)),

    %% Fallback on own setter descriptor & frozen object
    SetterHit = sunbeam_rt:cell_new(0),
    SetObj = sunbeam_js:new_object([{<<"a">>, 1}]),
    sunbeam_js:define_setter(SetObj, <<"x">>, sunbeam_rt:make_native_fn(fun(_, [V]) -> sunbeam_rt:cell_set(SetterHit, V) end, <<"set">>, 1)),
    ok = sunbeam_js:set_props_fast(SetObj, #{<<"a">> => 2, <<"x">> => 77}),
    ?assertEqual(2, sunbeam_js:get_prop(SetObj, <<"a">>)),
    ?assertEqual(77, sunbeam_rt:cell_get(SetterHit)),

    FrozenObj = sunbeam_js:new_object([{<<"locked">>, 1}]),
    sunbeam_js:freeze(FrozenObj),
    ok = sunbeam_js:set_props_fast(FrozenObj, #{<<"locked">> => 999, <<"newKey">> => 1}),
    ?assertEqual(1, sunbeam_js:get_prop(FrozenObj, <<"locked">>)),
    ?assertEqual(undefined, sunbeam_js:get_prop(FrozenObj, <<"newKey">>)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% Global object fallback
    GlobObj = sunbeam_js:new_object([{<<"g">>, 1}]),
    ok = sunbeam_js:set_props_fast(GlobObj, #{<<"g">> => 2, <<"h">> => 3}),
    ?assertEqual(2, sunbeam_js:get_prop(GlobObj, <<"g">>)),
    ?assertEqual(3, sunbeam_js:get_prop(GlobObj, <<"h">>)),

    %% reset/0 resets sunbeam_ref_base back to 0 so startup refs are < POST_INIT_REF_BASE again!
    sunbeam_rt:reset(),
    {ts_obj, ResetRef} = sunbeam_js:new_object(),
    ?assert(ResetRef < PostBase).

wave20_const_cache_and_fast_re_test() ->
    sunbeam_rt:reset(),
    ?assertEqual(false, sunbeam_const:compiled()),

    %% 1. Win 1: JIT-compiled sunbeam_const jump tables + invalidation + reset/0
    {ts_obj, RoRef} = RoObj = sunbeam_js:new_object([{<<"mime">>, <<"text/html">>}]),
    {ts_cell, CellRef} = Cell = sunbeam_rt:cell_new(<<"cjs_mod">>),
    {ts_arr, ArrRef} = Arr = sunbeam_js:new_array([<<"a">>, <<"b">>]),
    {ts_obj, ProtoRef} = CustomProto = sunbeam_js:new_object([{<<"tag">>, <<"proto_v1">>}]),
    Child = sunbeam_js:new_object_with_proto(CustomProto),

    ok = sunbeam_rt:begin_req_arena(),
    %% Trigger PT promotions
    ?assertEqual(<<"text/html">>, sunbeam_js:get_prop(RoObj, <<"mime">>)),
    ?assertEqual(<<"cjs_mod">>, sunbeam_rt:cell_get(Cell)),
    ?assertEqual(2, sunbeam_js:get_prop(Arr, <<"length">>)),
    ?assertEqual(<<"proto_v1">>, sunbeam_js:get_prop(Child, <<"tag">>)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% Compile sunbeam_const and verify direct BeamAsm hits!
    ok = sunbeam_rt:compile_const_cache(),
    ?assertEqual(true, sunbeam_const:compiled()),
    ?assertMatch({ro, _}, sunbeam_const:ro(RoRef)),
    ?assertEqual(<<"cjs_mod">>, sunbeam_const:rc(CellRef)),
    ?assertEqual({dense, 2, {<<"a">>, <<"b">>}}, sunbeam_const:ra(ArrRef)),
    ?assertNotEqual(undefined, sunbeam_const:pc(ProtoRef)),
    ?assertNotEqual(undefined, sunbeam_const:proto(object)),
    ?assertNotEqual(undefined, sunbeam_const:ctor(object)),

    %% Reads via normal runtime API hit sunbeam_const identically
    ?assertEqual(<<"text/html">>, sunbeam_js:get_prop(RoObj, <<"mime">>)),
    ?assertEqual(<<"cjs_mod">>, sunbeam_rt:cell_get(Cell)),
    ?assertEqual(<<"b">>, sunbeam_js:get_prop(Arr, 1)),
    ?assertEqual(<<"proto_v1">>, sunbeam_js:get_prop(Child, <<"tag">>)),

    %% Mutating a compiled RO object invalidates sunbeam_const immediately -> ZERO stale reads!
    sunbeam_js:set_prop(RoObj, <<"mime">>, <<"application/json">>),
    ?assertEqual(false, sunbeam_const:compiled()),
    ?assertEqual(undefined, sunbeam_const:ro(RoRef)),
    ?assertEqual(<<"application/json">>, sunbeam_js:get_prop(RoObj, <<"mime">>)),

    %% Re-compile and verify cell invalidation
    ok = sunbeam_rt:compile_const_cache(),
    ?assertEqual(true, sunbeam_const:compiled()),
    ?assertEqual(<<"cjs_mod">>, sunbeam_const:rc(CellRef)),
    sunbeam_rt:cell_set(Cell, <<"updated_cjs">>),
    ?assertEqual(false, sunbeam_const:compiled()),
    ?assertEqual(<<"updated_cjs">>, sunbeam_rt:cell_get(Cell)),

    %% Re-compile and verify reset/0 restores stub
    ok = sunbeam_rt:compile_const_cache(),
    ?assertEqual(true, sunbeam_const:compiled()),
    sunbeam_rt:reset(),
    ?assertEqual(false, sunbeam_const:compiled()),

    %% 2. Win 2: Zero-PCRE fast_re differential equivalence vs PCRE re:run
    Patterns = [
        {<<"^hello$">>, <<>>, [<<>>, <<"hello">>, <<"Hello">>, <<"hello!">>, <<"xhello">>]},
        {<<"^hello$">>, <<"i">>, [<<>>, <<"hello">>, <<"HeLLo">>, <<"hello!">>, <<"café"/utf8>>]},
        {<<"^/api">>, <<>>, [<<>>, <<"/api">>, <<"/api/v1">>, <<"/API/v1">>, <<"x/api">>]},
        {<<"charset=">>, <<"i">>, [<<"text/plain">>, <<"text/html; CHARSET=utf-8">>, <<"charset=">>, <<"café charset=utf-8"/utf8>>]},
        {<<"^\\/?$">>, <<>>, [<<>>, <<"/">>, <<"//">>, <<"/a">>, <<"a">>]},
        {<<"^\\/?(?=\\/|$)">>, <<>>, [<<>>, <<"/">>, <<"//">>, <<"/a">>, <<"/api/x">>, <<"a">>]},
        {<<"^\\/api\\/?$">>, <<"i">>, [<<>>, <<"/api">>, <<"/api/">>, <<"/API/">>, <<"/api//">>, <<"/api/x">>, <<"/apix">>]},
        {<<"^\\/api\\/?(?=\\/|$)">>, <<"i">>, [<<>>, <<"/api">>, <<"/api/">>, <<"/api//">>, <<"/api/users">>, <<"/API/Users">>, <<"/apix">>]},
        {<<"[;, \\t]">>, <<>>, [<<"abc">>, <<"a;b">>, <<"a,b">>, <<"a b">>, <<"a\tb">>, <<"café;x"/utf8>>]},
        {<<"[^a-z]">>, <<>>, [<<"abc">>, <<"ab1c">>, <<"A">>, <<>>]},
        {<<"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$">>, <<>>, [<<>>, <<"utf-8">>, <<"charset">>, <<"bad space">>, <<"a/b">>]},
        {<<"^[\\u000b\\u0020-\\u007e\\u0080-\\u00ff]+$">>, <<>>, [<<>>, <<"hello world">>, <<"bad\nline">>, <<"café"/utf8>>]},
        {<<"^[!#$%&'*+.^_`|~0-9A-Za-z-]+\\/[!#$%&'*+.^_`|~0-9A-Za-z-]+$">>, <<>>,
            [<<>>, <<"text/html">>, <<"application/json">>, <<"text/">>, <<"/html">>, <<"a/b/c">>, <<"text/html; charset=utf-8">>]}
    ],
    lists:foreach(
        fun({Pat, Flags, Inputs}) ->
            {ts_regexp, ReRef} = ReObj = sunbeam_js:new_regexp(Pat, Flags),
            Entry = sunbeam_js:get_heap_raw(ReRef),
            ?assertNotEqual(none, maps:get(fast_re, Entry)),
            PcreOnlyEntry = Entry#{fast_re => none},
            lists:foreach(
                fun(In) ->
                    FastT = sunbeam_rt:call_method1(ReObj, <<"test">>, In),
                    PcreT = sunbeam_builtins:regexp_test_entry(ReRef, PcreOnlyEntry, In),
                    ?assertEqual({Pat, Flags, In, PcreT}, {Pat, Flags, In, FastT}),
                    FastE = sunbeam_rt:call_method1(ReObj, <<"exec">>, In),
                    PcreE = sunbeam_builtins:regexp_exec_entry(ReRef, PcreOnlyEntry, In),
                    case {PcreE, FastE} of
                        {null, null} -> ok;
                        {{ts_arr, _}, {ts_arr, _}} ->
                            ?assertEqual(sunbeam_js:array_to_list(PcreE), sunbeam_js:array_to_list(FastE)),
                            ?assertEqual(sunbeam_js:get_prop(PcreE, <<"index">>), sunbeam_js:get_prop(FastE, <<"index">>)),
                            ?assertEqual(sunbeam_js:get_prop(PcreE, <<"input">>), sunbeam_js:get_prop(FastE, <<"input">>));
                        Other ->
                            ?assertEqual({Pat, Flags, In, match_eq}, Other)
                    end
                end,
                Inputs
            )
        end,
        Patterns
    ).

fast_fn_side_table_test() ->
    sunbeam_rt:reset(),
    ?assertEqual(false, persistent_term:get({sunbeam_pt, has_fast_fn_side}, false)),

    Fn = {ts_fast_fn, direct1, fun(X) -> X + 1 end, <<"inc">>, 1},
    ?assertEqual(<<"inc">>, sunbeam_js:get_prop(Fn, <<"name">>)),
    ?assertEqual(1, sunbeam_js:get_prop(Fn, <<"length">>)),
    ?assertEqual([<<"length">>, <<"name">>], sunbeam_js:own_keys(Fn)),
    ?assertEqual([], sunbeam_js:own_enumerable_keys(Fn)),
    ?assertEqual([], sunbeam_js:own_symbol_keys(Fn)),
    ?assertEqual(false, persistent_term:get({sunbeam_pt, has_fast_fn_side}, false)),

    %% Dynamic own property + method call + enumerable/symbol keys + delete
    Sym = {ts_sym, erlang:unique_integer([positive]), <<"tag">>},
    sunbeam_js:set_prop(Fn, <<"meta">>, <<"v1">>),
    sunbeam_js:set_prop(Fn, Sym, 99),
    sunbeam_js:set_prop(Fn, <<"greet">>, {ts_fast_fn, direct1, fun(Who) -> <<"hi ", Who/binary>> end, <<"greet">>, 1}),
    ?assertEqual(true, persistent_term:get({sunbeam_pt, has_fast_fn_side}, false)),
    ?assertEqual(<<"v1">>, sunbeam_js:get_prop(Fn, <<"meta">>)),
    ?assertEqual(99, sunbeam_js:get_prop(Fn, Sym)),
    ?assertEqual(true, sunbeam_js:has_own_prop(Fn, <<"meta">>)),
    ?assertEqual(true, sunbeam_js:has_own_prop(Fn, Sym)),
    ?assertEqual(<<"hi world">>, sunbeam_rt:call_method1(Fn, <<"greet">>, <<"world">>)),
    ?assert(lists:member(<<"meta">>, sunbeam_js:own_enumerable_keys(Fn))),
    ?assertEqual([Sym], sunbeam_js:own_symbol_keys(Fn)),
    Copied = sunbeam_js:new_object([]),
    _ = sunbeam_js:object_assign_spread(Copied, Fn),
    ?assertEqual(<<"v1">>, sunbeam_js:get_prop(Copied, <<"meta">>)),
    ?assertEqual(99, sunbeam_js:get_prop(Copied, Sym)),
    ?assertEqual(true, sunbeam_js:del_prop(Fn, <<"meta">>)),
    ?assertEqual(false, sunbeam_js:has_own_prop(Fn, <<"meta">>)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Fn, <<"meta">>)),

    %% define_property: non-writable + non-configurable + getter/setter
    sunbeam_js:define_property(Fn, <<"locked">>, #{value => 7, writable => false, enumerable => false, configurable => false}),
    sunbeam_js:set_prop(Fn, <<"locked">>, 8),
    ?assertEqual(7, sunbeam_js:get_prop(Fn, <<"locked">>)),
    ?assertEqual(false, sunbeam_js:del_prop(Fn, <<"locked">>)),
    ?assertNot(lists:member(<<"locked">>, sunbeam_js:own_enumerable_keys(Fn))),
    Desc = sunbeam_js:get_own_property_descriptor(Fn, <<"locked">>),
    ?assertEqual(7, sunbeam_js:get_prop(Desc, <<"value">>)),
    ?assertEqual(false, sunbeam_js:get_prop(Desc, <<"writable">>)),

    Cell = sunbeam_rt:cell_new(10),
    Getter = {ts_fast_fn, direct0, fun() -> sunbeam_rt:cell_get(Cell) end, <<"get">>, 0},
    Setter = {ts_fast_fn, direct1, fun(V) -> sunbeam_rt:cell_set(Cell, V) end, <<"set">>, 1},
    sunbeam_js:define_property(Fn, <<"acc">>, #{get => Getter, set => Setter, enumerable => true, configurable => true}),
    ?assertEqual(10, sunbeam_js:get_prop(Fn, <<"acc">>)),
    sunbeam_js:set_prop(Fn, <<"acc">>, 42),
    ?assertEqual(42, sunbeam_js:get_prop(Fn, <<"acc">>)),

    %% Custom prototype + call_method0
    CustomProto = sunbeam_js:new_object([
        {<<"ping">>, {ts_fast_fn, direct0, fun() -> <<"pong">> end, <<"ping">>, 0}}
    ]),
    sunbeam_js:set_proto(Fn, CustomProto),
    ?assertEqual(CustomProto, sunbeam_js:get_proto(Fn)),
    ?assertEqual(<<"pong">>, sunbeam_rt:call_method0(Fn, <<"ping">>)),

    %% Arena escape safety: arena-local object attached to ts_fast_fn survives worker exit!
    Self = self(),
    Worker = spawn(fun() ->
        ok = sunbeam_rt:begin_req_arena(),
        LocalObj = sunbeam_js:new_object([{<<"alive">>, <<"yes">>}]),
        sunbeam_js:set_prop(Fn, <<"arenaObj">>, LocalObj),
        ok = sunbeam_rt:end_req_arena(false),
        Self ! arena_done
    end),
    MRef = erlang:monitor(process, Worker),
    receive arena_done -> ok end,
    receive {'DOWN', MRef, process, Worker, _} -> ok end,
    EscObj = sunbeam_js:get_prop(Fn, <<"arenaObj">>),
    ?assertEqual(<<"yes">>, sunbeam_js:get_prop(EscObj, <<"alive">>)),

    %% reset/0 clears the persistent_term flag and ETS side-table
    sunbeam_rt:reset(),
    ?assertEqual(false, persistent_term:get({sunbeam_pt, has_fast_fn_side}, false)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Fn, <<"locked">>)).

weak_ref_and_escaped_weak_map_test() ->
    sunbeam_rt:reset(),
    WeakRefCtor = sunbeam_rt:get_global(<<"WeakRef">>),
    FinRegCtor = sunbeam_rt:get_global(<<"FinalizationRegistry">>),
    WeakMapCtor = sunbeam_rt:get_global(<<"WeakMap">>),
    WeakSetCtor = sunbeam_rt:get_global(<<"WeakSet">>),

    Target = sunbeam_js:new_object([{<<"id">>, 42}]),
    WR = sunbeam_rt:construct(WeakRefCtor, [Target]),
    ?assertEqual(Target, sunbeam_rt:call_method0(WR, <<"deref">>)),

    Cb = sunbeam_rt:make_native_fn(fun(_, _) -> undefined end, <<"cb">>, 1),
    FR = sunbeam_rt:construct(FinRegCtor, [Cb]),
    Tok = sunbeam_js:new_object([]),
    ?assertEqual(undefined, sunbeam_rt:call_method(FR, <<"register">>, [Target, <<"held">>, Tok])),
    ?assertEqual(true, sunbeam_rt:call_method1(FR, <<"unregister">>, Tok)),
    ?assertEqual(false, sunbeam_rt:call_method1(FR, <<"unregister">>, Tok)),

    %% Arena-local WeakMap / WeakSet keys MUST remain readable via has()/get() after escape_req_arena/0!
    WM = sunbeam_rt:construct(WeakMapCtor, []),
    WS = sunbeam_rt:construct(WeakSetCtor, []),
    Self = self(),
    Worker = spawn(fun() ->
        ok = sunbeam_rt:begin_req_arena(),
        LocalKey = sunbeam_js:new_object([{<<"k">>, 1}]),
        _ = sunbeam_rt:call_method2(WM, <<"set">>, LocalKey, <<"priv_val">>),
        _ = sunbeam_rt:call_method1(WS, <<"add">>, LocalKey),
        ok = sunbeam_rt:escape_req_arena(),
        Self ! {escaped, LocalKey}
    end),
    MRef = erlang:monitor(process, Worker),
    EscKey = receive {escaped, K} -> K end,
    receive {'DOWN', MRef, process, Worker, _} -> ok end,
    ?assertEqual(true, sunbeam_rt:call_method1(WM, <<"has">>, EscKey)),
    ?assertEqual(<<"priv_val">>, sunbeam_rt:call_method1(WM, <<"get">>, EscKey)),
    ?assertEqual(true, sunbeam_rt:call_method1(WS, <<"has">>, EscKey)).

%%====================================================================
%% ETS Garbage Collector (sunbeam_gc) Reclamation & Zero-UAF Tests
%%====================================================================

gc_reclaims_dead_heap_props_arrays_and_esc_test() ->
    sunbeam_rt:reset(),
    sunbeam_rt:mark_server_started(),
    sunbeam_gc:set_enabled(false),

    %% Allocate a live root graph anchored in globalThis
    LiveChild = sunbeam_js:new_object([{<<"tag">>, <<"alive_child">>}]),
    LiveArr = sunbeam_js:new_array([LiveChild, 99]),
    LiveRoot = sunbeam_js:new_object([{<<"child">>, LiveChild}, {<<"arr">>, LiveArr}]),
    sunbeam_rt:set_global(<<"__gc_live_root">>, LiveRoot),

    %% Allocate a TypedArray (bare buf_ref) anchored in LiveRoot
    TA = sunbeam_builtins:typed_array_new(uint8, <<10, 20, 30, 40>>),
    sunbeam_js:set_prop(LiveRoot, <<"ta">>, TA),

    %% Allocate 500 dead post-init objects (with split props), arrays, functions, cells
    lists:foreach(
        fun(I) ->
            Obj = sunbeam_js:new_object([{<<"a">>, I}, {<<"b">>, <<"dead">>}]),
            _ = sunbeam_js:get_prop(Obj, <<"a">>), %% triggers split_props into sunbeam_props
            _ = sunbeam_js:new_array([Obj, I, I + 1]),
            _ = sunbeam_rt:cell_new(Obj),
            _ = sunbeam_rt:make_native_fn(fun(_, _) -> Obj end, <<"deadFn">>, 0)
        end,
        lists:seq(1, 500)
    ),

    %% Also allocate & escape an async arena whose objects become dead
    ok = sunbeam_rt:begin_async_arena(),
    _DeadEscObj = sunbeam_js:new_object([{<<"esc">>, <<"dead">>}]),
    _DeadEscArr = sunbeam_js:new_array([1, 2, 3]),
    ok = sunbeam_rt:escape_req_arena(),
    ok = sunbeam_rt:destroy_req_arena(),

    HeapBefore = ets:info(sunbeam_heap, size),
    PropsBefore = ets:info(sunbeam_props, size),
    ArrLenBefore = ets:info(sunbeam_arr_len, size),
    ArrElemsBefore = ets:info(sunbeam_arr_elems, size),

    Res = sunbeam_gc:collect(),
    ?assertEqual(true, maps:get(ok, Res)),
    ?assert(maps:get(freed_heap, Res) >= 1500),
    ?assert(maps:get(freed_props, Res) >= 500),
    ?assert(maps:get(freed_arr_len, Res) >= 500),
    ?assert(maps:get(freed_arr_elems, Res) >= 1500),
    ?assert(maps:get(freed_esc, Res) >= 2),

    ?assert(ets:info(sunbeam_heap, size) =< HeapBefore - 1500),
    ?assert(ets:info(sunbeam_props, size) =< PropsBefore - 500),
    ?assert(ets:info(sunbeam_arr_len, size) =< ArrLenBefore - 500),
    ?assert(ets:info(sunbeam_arr_elems, size) =< ArrElemsBefore - 1500),

    %% Live root graph & TypedArray underlying ArrayBuffer MUST remain 100% intact!
    FetchedRoot = sunbeam_rt:get_global(<<"__gc_live_root">>),
    FetchedChild = sunbeam_js:get_prop(FetchedRoot, <<"child">>),
    ?assertEqual(<<"alive_child">>, sunbeam_js:get_prop(FetchedChild, <<"tag">>)),
    FetchedArr = sunbeam_js:get_prop(FetchedRoot, <<"arr">>),
    ?assertEqual(99, sunbeam_js:get_prop(FetchedArr, 1)),
    FetchedTA = sunbeam_js:get_prop(FetchedRoot, <<"ta">>),
    ?assertEqual(30, sunbeam_js:get_prop(FetchedTA, 2)),
    sunbeam_gc:set_enabled(true).

gc_preserves_closures_modules_promises_and_timers_test() ->
    sunbeam_rt:reset(),
    sunbeam_rt:mark_server_started(),
    sunbeam_gc:set_enabled(false),

    %% 1. Closure capturing a post-init mutable cell + object, anchored in a module export
    Cell = sunbeam_rt:cell_new(sunbeam_js:new_object([{<<"count">>, 7}])),
    IncrFn = sunbeam_rt:make_native_fn(fun(_, _) ->
        Cur = sunbeam_rt:cell_get(Cell),
        N = sunbeam_js:get_prop(Cur, <<"count">>) + 1,
        sunbeam_js:set_prop(Cur, <<"count">>, N),
        N
    end, <<"incr">>, 0),
    ModExp = sunbeam_rt:module_exports(gc_test_mod),
    sunbeam_js:set_prop(ModExp, <<"incr">>, IncrFn),

    %% 2. Pending Promise with .then() reaction holding a post-init payload
    P = sunbeam_builtins:promise_new(),
    Payload = sunbeam_js:new_object([{<<"secret">>, <<"ok_promise">>}]),
    sunbeam_rt:set_global(<<"__gc_payload">>, Payload),
    ResCell = sunbeam_rt:cell_new(undefined),
    sunbeam_rt:set_global(<<"__gc_res_cell">>, ResCell),
    OnFulfill = sunbeam_rt:make_native_fn(fun(_, Args) ->
        Val = sunbeam_rt:arg_at(Args, 0),
        sunbeam_rt:cell_set(ResCell, sunbeam_js:get_prop(Val, <<"secret">>)),
        undefined
    end, <<"onF">>, 1),
    _ChildP = sunbeam_builtins:promise_then(P, OnFulfill, undefined),
    sunbeam_rt:set_global(<<"__gc_pending_p">>, P),

    %% 3. Pending setTimeout timer holding a post-init object
    TimerObj = sunbeam_js:new_object([{<<"msg">>, <<"timer_alive">>}]),
    TimerCell = sunbeam_rt:cell_new(undefined),
    sunbeam_rt:set_global(<<"__gc_timer_cell">>, TimerCell),
    _TId = sunbeam_event_loop:set_timeout(fun() ->
        sunbeam_rt:cell_set(TimerCell, sunbeam_js:get_prop(TimerObj, <<"msg">>))
    end, 25),

    %% Force GC while closure, pending Promise, and pending timer are all live!
    Res = sunbeam_gc:collect(),
    ?assertEqual(true, maps:get(ok, Res)),

    %% Verify module closure still works
    ?assertEqual(8, sunbeam_rt:call0(sunbeam_js:get_prop(ModExp, <<"incr">>), undefined)),
    ?assertEqual(9, sunbeam_rt:call0(sunbeam_js:get_prop(ModExp, <<"incr">>), undefined)),

    %% Settle Promise & drain event loop -> verify both Promise reaction & Timer survived GC!
    sunbeam_builtins:promise_resolve(P, Payload),
    sunbeam_event_loop:drain(),
    ?assertEqual(<<"ok_promise">>, sunbeam_rt:cell_get(ResCell)),
    ?assertEqual(<<"timer_alive">>, sunbeam_rt:cell_get(TimerCell)),
    sunbeam_gc:set_enabled(true).

gc_ephemeron_weakmap_weakset_weakref_cleanup_test() ->
    sunbeam_rt:reset(),
    sunbeam_rt:mark_server_started(),
    sunbeam_gc:set_enabled(false),

    WeakMapCtor = sunbeam_rt:get_global(<<"WeakMap">>),
    WeakSetCtor = sunbeam_rt:get_global(<<"WeakSet">>),
    WeakRefCtor = sunbeam_rt:get_global(<<"WeakRef">>),

    WM = sunbeam_rt:construct(WeakMapCtor, []),
    WS = sunbeam_rt:construct(WeakSetCtor, []),
    sunbeam_rt:set_global(<<"__gc_wm">>, WM),
    sunbeam_rt:set_global(<<"__gc_ws">>, WS),

    %% Live key -> value MUST survive (ephemeron semantics)
    LiveKey = sunbeam_js:new_object([{<<"k">>, <<"live">>}]),
    LiveVal = sunbeam_js:new_object([{<<"v">>, <<"kept_by_ephemeron">>}]),
    sunbeam_rt:set_global(<<"__gc_live_wk">>, LiveKey),
    _ = sunbeam_rt:call_method2(WM, <<"set">>, LiveKey, LiveVal),
    _ = sunbeam_rt:call_method1(WS, <<"add">>, LiveKey),
    LiveWR = sunbeam_rt:construct(WeakRefCtor, [LiveKey]),
    sunbeam_rt:set_global(<<"__gc_live_wr">>, LiveWR),

    %% Dead keys -> keys, values, and WeakRef target MUST be collected and cleaned!
    DeadTarget = sunbeam_js:new_object([{<<"k">>, <<"dead_wr">>}]),
    DeadWR = sunbeam_rt:construct(WeakRefCtor, [DeadTarget]),
    sunbeam_rt:set_global(<<"__gc_dead_wr">>, DeadWR),
    lists:foreach(
        fun(I) ->
            DK = sunbeam_js:new_object([{<<"dk">>, I}]),
            DV = sunbeam_js:new_object([{<<"dv">>, I}]),
            _ = sunbeam_rt:call_method2(WM, <<"set">>, DK, DV),
            _ = sunbeam_rt:call_method1(WS, <<"add">>, DK)
        end,
        lists:seq(1, 50)
    ),

    Res = sunbeam_gc:collect(),
    ?assertEqual(true, maps:get(ok, Res)),
    ?assert(maps:get(cleaned_weak, Res) >= 101), %% 50 WM + 50 WS + 1 WeakRef

    %% Live WeakMap/WeakSet/WeakRef intact!
    ?assertEqual(true, sunbeam_rt:call_method1(WM, <<"has">>, LiveKey)),
    GotVal = sunbeam_rt:call_method1(WM, <<"get">>, LiveKey),
    ?assertEqual(<<"kept_by_ephemeron">>, sunbeam_js:get_prop(GotVal, <<"v">>)),
    ?assertEqual(true, sunbeam_rt:call_method1(WS, <<"has">>, LiveKey)),
    ?assertEqual(LiveKey, sunbeam_rt:call_method0(LiveWR, <<"deref">>)),

    %% Dead WeakRef deref() now returns undefined!
    ?assertEqual(undefined, sunbeam_rt:call_method0(DeadWR, <<"deref">>)),

    %% WeakMap ETS entry actually shrank down to 1 live item!
    {ts_map, WMRef} = WM,
    #{items := WMItems} = sunbeam_js:get_heap(WMRef),
    ?assertEqual(1, map_size(WMItems)),
    sunbeam_gc:set_enabled(true).

gc_preserves_suspended_generator_stack_and_reclaims_after_done_test() ->
    sunbeam_rt:reset(),
    sunbeam_rt:mark_server_started(),
    sunbeam_gc:set_enabled(false),

    %% Post-init generator holding a local JS object ONLY on its Erlang stack across yield!
    Gen = sunbeam_rt:gen_create(fun() ->
        LocalObj = sunbeam_js:new_object([{<<"secret">>, 12345}]),
        _ = sunbeam_rt:gen_yield(<<"step1">>),
        sunbeam_js:get_prop(LocalObj, <<"secret">>)
    end),
    sunbeam_rt:set_global(<<"__gc_gen">>, Gen),

    Step1 = sunbeam_rt:gen_next(Gen, undefined),
    ?assertEqual(<<"step1">>, sunbeam_js:get_prop(Step1, <<"value">>)),
    ?assertEqual(false, sunbeam_js:get_prop(Step1, <<"done">>)),

    %% Allocate dead garbage & run GC while generator is suspended at yield!
    lists:foreach(fun(I) -> _ = sunbeam_js:new_object([{<<"g">>, I}]) end, lists:seq(1, 200)),
    Res1 = sunbeam_gc:collect(),
    ?assertEqual(true, maps:get(ok, Res1)),
    ?assert(maps:get(freed_heap, Res1) >= 150),

    %% Resume generator -> LocalObj on its stack MUST still be intact!
    Step2 = sunbeam_rt:gen_next(Gen, undefined),
    ?assertEqual(12345, sunbeam_js:get_prop(Step2, <<"value">>)),
    ?assertEqual(true, sunbeam_js:get_prop(Step2, <<"done">>)),
    sunbeam_gc:set_enabled(true).

gc_concurrent_satb_stress_zero_uaf_test() ->
    sunbeam_rt:reset(),
    sunbeam_rt:mark_server_started(),
    sunbeam_gc:set_enabled(false),

    %% Shared container mutated concurrently while GC runs repeatedly
    Shared = sunbeam_js:new_object([{<<"slot">>, undefined}]),
    sunbeam_rt:set_global(<<"__gc_shared_stress">>, Shared),

    Self = self(),
    Workers = [spawn_link(fun() ->
        lists:foreach(
            fun(I) ->
                P = sunbeam_rt:async_spawn(fun() ->
                    Tmp = sunbeam_js:new_object([{<<"w">>, W}, {<<"i">>, I}]),
                    _ = sunbeam_js:new_array([Tmp, I]),
                    sunbeam_js:set_prop(Shared, <<"slot">>, Tmp),
                    %% Brief microtask yield
                    _ = sunbeam_rt:await(Tmp),
                    sunbeam_js:get_prop(Tmp, <<"i">>)
                end),
                Val = sunbeam_rt:await(P),
                ?assertEqual(I, Val)
            end,
            lists:seq(1, 40)
        ),
        Self ! {worker_done, W}
    end) || W <- lists:seq(1, 4)],
    _ = Workers,

    %% Trigger 5 concurrent GC cycles while all 4 worker processes run!
    lists:foreach(
        fun(_) ->
            timer:sleep(3),
            _ = sunbeam_gc:collect()
        end,
        lists:seq(1, 5)
    ),

    lists:foreach(fun(W) -> receive {worker_done, W} -> ok after 10000 -> error(timeout) end end, lists:seq(1, 4)),

    %% Final GC reclaims all temporary objects while preserving Shared.slot!
    FinalRes = sunbeam_gc:collect(),
    ?assertEqual(true, maps:get(ok, FinalRes)),
    LastSlot = sunbeam_js:get_prop(Shared, <<"slot">>),
    ?assert(is_integer(sunbeam_js:get_prop(LastSlot, <<"i">>))),
    sunbeam_rt:reset().

%%====================================================================
%% Task 2: In-Process async/await Fast Path EUnit Tests
%%====================================================================

inline_async_await_return_throw_nested_and_zero_escape_test() ->
    sunbeam_rt:reset(),
    sunbeam_rt:mark_server_started(),
    sunbeam_gc:set_enabled(false),

    %% 1. Inner async function verifies SAME BEAM process (no erlang:spawn!) and zero arena escape!
    InnerSync = sunbeam_rt:make_fn_direct(
        fun(X) ->
            Tmp = sunbeam_js:new_object([{<<"v">>, X * 2}]),
            {self(), sunbeam_js:get_prop(Tmp, <<"v">>)}
        end,
        direct1, <<"innerSync">>, 1, async_sync
    ),
    InnerThrow = sunbeam_rt:make_fn_direct(
        fun(Msg) -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"Error">>, Msg)) end,
        direct1, <<"innerThrow">>, 1, async
    ),
    InnerReturnsPromise = sunbeam_rt:make_fn_direct(
        fun(X) -> sunbeam_builtins:promise_new_settled(fulfilled, X + 100) end,
        direct1, <<"innerProm">>, 1, async_sync
    ),
    InnerRealAsync = sunbeam_rt:make_fn_direct(
        fun(X) ->
            P = sunbeam_builtins:promise_new(),
            _ = sunbeam_event_loop:set_timeout(fun() ->
                sunbeam_builtins:promise_resolve(P, X + 7)
            end, 5),
            sunbeam_rt:await(P)
        end,
        direct1, <<"innerReal">>, 1, async
    ),
    MidNested = sunbeam_rt:make_fn_direct(
        fun(X) ->
            Y = sunbeam_rt:call_await1(InnerRealAsync, undefined, X),
            Y * 3
        end,
        direct1, <<"midNested">>, 1, async
    ),

    Outer = sunbeam_rt:make_fn_direct(
        fun() ->
            MyPid = self(),
            %% Allocate a local object BEFORE inline await to prove arena is NOT escaped!
            LocalBefore = sunbeam_js:new_object([{<<"k">>, 99}]),
            {InnerPid, V1} = sunbeam_rt:call_await1(InnerSync, undefined, 21),
            ?assertEqual(MyPid, InnerPid),
            ?assertEqual(42, V1),
            ?assertEqual(false, erlang:get(sunbeam_arena_escaped)),
            ?assertEqual(99, sunbeam_js:get_prop(LocalBefore, <<"k">>)),

            %% Exception propagation into caller try/catch
            CaughtMsg = try
                _ = sunbeam_rt:call_await1(InnerThrow, undefined, <<"inline_boom">>),
                <<"missed">>
            catch
                throw:{ts_throw, Err} ->
                    sunbeam_js:get_prop(Err, <<"message">>)
            end,
            ?assertEqual(<<"inline_boom">>, CaughtMsg),
            ?assertEqual(false, erlang:get(sunbeam_arena_escaped)),

            %% Unwrapping a returned Promise from an inline async function
            V2 = sunbeam_rt:call_await1(InnerReturnsPromise, undefined, 5),
            ?assertEqual(105, V2),

            %% Nested inline await -> real setTimeout suspension -> resume in SAME process!
            V3 = sunbeam_rt:call_await1(MidNested, undefined, 10),
            ?assertEqual(MyPid, self()),
            ?assertEqual(51, V3),
            V1 + V2 + V3
        end,
        direct0, <<"outer">>, 0, async
    ),

    Res = sunbeam_rt:await(sunbeam_rt:call0(Outer, undefined)),
    ?assertEqual(198, Res),
    sunbeam_gc:set_enabled(true),
    sunbeam_rt:reset().

inline_async_await_prologue_and_interleaved_microtask_ordering_test() ->
    sunbeam_rt:reset(),
    sunbeam_rt:mark_server_started(),

    %% 1. JS spec B, A, D, C ordering on return AND on throw!
    LogArr = sunbeam_js:new_array(),
    Push = fun(S) -> sunbeam_js:array_push(LogArr, S) end,

    InnerOk = sunbeam_rt:make_fn_direct(fun() -> Push(<<"A">>), 1 end, direct0, <<"innerOk">>, 0, async_sync),
    OuterOk = sunbeam_rt:make_fn_direct(fun() ->
        Push(<<"B">>),
        X = sunbeam_rt:call_await0(InnerOk, undefined),
        Push(<<"C">>),
        X
    end, direct0, <<"outerOk">>, 0, async),

    P1 = sunbeam_rt:call0(OuterOk, undefined),
    Push(<<"D">>),
    ?assertEqual(1, sunbeam_rt:await(P1)),
    ?assertEqual([<<"B">>, <<"A">>, <<"D">>, <<"C">>],
        [sunbeam_js:get_prop(LogArr, I) || I <- lists:seq(0, 3)]),

    %% Same B, A, D, C ordering when inner throws!
    LogThrow = sunbeam_js:new_array(),
    PushT = fun(S) -> sunbeam_js:array_push(LogThrow, S) end,
    InnerErr = sunbeam_rt:make_fn_direct(fun() ->
        PushT(<<"A">>),
        sunbeam_rt:throw_js(<<"err">>)
    end, direct0, <<"innerErr">>, 0, async_sync),
    OuterErr = sunbeam_rt:make_fn_direct(fun() ->
        PushT(<<"B">>),
        try sunbeam_rt:call_await0(InnerErr, undefined)
        catch throw:{ts_throw, <<"err">>} -> PushT(<<"C">>)
        end,
        ok
    end, direct0, <<"outerErr">>, 0, async),
    P2 = sunbeam_rt:call0(OuterErr, undefined),
    PushT(<<"D">>),
    _ = sunbeam_rt:await(P2),
    ?assertEqual([<<"B">>, <<"A">>, <<"D">>, <<"C">>],
        [sunbeam_js:get_prop(LogThrow, I) || I <- lists:seq(0, 3)]),

    %% 2. Interleaved 2-await tasks via Promise.all([a(), c()]) in BOTH standalone AND IsoLoop!
    CheckInterleave = fun(UseIso) ->
        Ord = sunbeam_js:new_array(),
        Noop = sunbeam_rt:make_fn_direct(fun() -> 1 end, direct0, <<"noop">>, 0, async_sync),
        MakeTask = fun(Tag) ->
            sunbeam_rt:make_fn_direct(fun() ->
                sunbeam_js:array_push(Ord, <<Tag/binary, "1">>),
                _ = sunbeam_rt:call_await0(Noop, undefined),
                sunbeam_js:array_push(Ord, <<Tag/binary, "2">>),
                _ = sunbeam_rt:call_await0(Noop, undefined),
                sunbeam_js:array_push(Ord, <<Tag/binary, "3">>),
                Tag
            end, direct0, Tag, 0, async)
        end,
        TaskA = MakeTask(<<"a">>),
        TaskC = MakeTask(<<"c">>),
        RunBoth = fun() ->
            PA = sunbeam_rt:call0(TaskA, undefined),
            PC = sunbeam_rt:call0(TaskC, undefined),
            PromiseCtor = sunbeam_rt:get_global(<<"Promise">>),
            sunbeam_rt:call_method1(PromiseCtor, <<"all">>, sunbeam_js:new_array([PA, PC]))
        end,
        AllP = case UseIso of
            true ->
                IsoLoop = sunbeam_rt:start_iso_loop(false),
                sunbeam_rt:with_iso_turn(IsoLoop, RunBoth);
            false ->
                RunBoth()
        end,
        _ = sunbeam_rt:await(AllP),
        [sunbeam_js:get_prop(Ord, I) || I <- lists:seq(0, 5)]
    end,
    %% Standalone multi-process mode runs TaskA & TaskC concurrently across BEAM schedulers:
    %% synchronous prologues [a1, c1] run first and each task preserves its own causal order.
    StandaloneOrd = CheckInterleave(false),
    ?assertEqual([<<"a1">>, <<"c1">>], lists:sublist(StandaloneOrd, 2)),
    ?assertEqual([<<"a1">>, <<"a2">>, <<"a3">>], [X || X <- StandaloneOrd, binary:first(X) =:= $a]),
    ?assertEqual([<<"c1">>, <<"c2">>, <<"c3">>], [X || X <- StandaloneOrd, binary:first(X) =:= $c]),
    %% IsoLoop mode enforces strict single-threaded V8-equivalent FIFO microtask interleaving!
    ?assertEqual([<<"a1">>, <<"c1">>, <<"a2">>, <<"c2">>, <<"a3">>, <<"c3">>], CheckInterleave(true)),

    %% 3. Promise.all([slow1(), slow2()]) genuine concurrency (two 25ms timers run in parallel)
    SlowFn = sunbeam_rt:make_fn_direct(fun(V) ->
        P = sunbeam_builtins:promise_new(),
        _ = sunbeam_event_loop:set_timeout(fun() -> sunbeam_builtins:promise_resolve(P, V) end, 25),
        sunbeam_rt:await(P)
    end, direct1, <<"slow">>, 1, async),
    T0 = erlang:monotonic_time(millisecond),
    S1 = sunbeam_rt:call1(SlowFn, undefined, 10),
    S2 = sunbeam_rt:call1(SlowFn, undefined, 20),
    PromiseCtor2 = sunbeam_rt:get_global(<<"Promise">>),
    SAll = sunbeam_rt:call_method1(PromiseCtor2, <<"all">>, sunbeam_js:new_array([S1, S2])),
    ResArr = sunbeam_rt:await(SAll),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    ?assertEqual(10, sunbeam_js:get_prop(ResArr, 0)),
    ?assertEqual(20, sunbeam_js:get_prop(ResArr, 1)),
    ?assert(Elapsed < 150),
    sunbeam_rt:reset().

inline_async_await_proxy_bind_sync_thenable_als_and_tail_test() ->
    sunbeam_rt:reset(),
    sunbeam_rt:mark_server_started(),
    sunbeam_gc:set_enabled(false),

    %% 1. Proxy apply trap + .bind() + sync-fn-returning-Promise fallback + method await
    BaseAsync = sunbeam_rt:make_fn_direct(fun(This, A) ->
        Base = case This of undefined -> 0; _ -> sunbeam_js:get_prop(This, <<"base">>) end,
        Base + A
    end, direct_this1, <<"baseAsync">>, 1, async),

    ProxyCtor = sunbeam_rt:get_global(<<"Proxy">>),
    Handler = sunbeam_js:new_object([{<<"apply">>, sunbeam_rt:make_fn(
        fun(_This, [Target, ThisArg, ArgsArr]) ->
            A0 = sunbeam_js:get_prop(ArgsArr, 0),
            sunbeam_rt:call1(Target, ThisArg, A0 * 10)
        end, <<"applyTrap">>, 3, method)}]),
    ProxiedFn = sunbeam_rt:construct(ProxyCtor, [BaseAsync, Handler]),

    Obj = sunbeam_js:new_object([{<<"base">>, 100}, {<<"add">>, BaseAsync}]),
    BoundFn = sunbeam_rt:bind(BaseAsync, Obj, [7]),
    SyncRetProm = sunbeam_rt:make_fn_direct(
        fun(X) -> sunbeam_builtins:promise_new_settled(fulfilled, X + 1) end,
        direct1, <<"syncRetProm">>, 1, regular
    ),

    %% 2. Synchronous thenable fast path (Svelte 5 RenderResult.then pattern) -> ZERO arena escape!
    SyncThenable = sunbeam_js:new_object([{<<"then">>, sunbeam_rt:make_fn(
        fun(_This, [Resolve, _Reject]) ->
            Rendered = sunbeam_js:new_object([{<<"html">>, <<"<h1>ok</h1>">>}]),
            sunbeam_rt:call1(Resolve, undefined, Rendered),
            undefined
        end, <<"then">>, 2, method)}]),

    %% 3. Async thenable (deferred via setTimeout -> triggers upgrade_sync_thenable_cells cleanly!)
    AsyncThenable = sunbeam_js:new_object([{<<"then">>, sunbeam_rt:make_fn(
        fun(_This, [Resolve, _Reject]) ->
            _ = sunbeam_event_loop:set_timeout(fun() ->
                sunbeam_rt:call1(Resolve, undefined, <<"async_thenable_ok">>)
            end, 5),
            undefined
        end, <<"then">>, 2, method)}]),

    %% 4. Tail-call async inside async_sync called unawaited MUST NOT block caller!
    SlowInner = sunbeam_rt:make_fn_direct(fun() ->
        P = sunbeam_builtins:promise_new(),
        _ = sunbeam_event_loop:set_timeout(fun() -> sunbeam_builtins:promise_resolve(P, 777) end, 10),
        sunbeam_rt:await(P)
    end, direct0, <<"slowInner">>, 0, async),
    ZeroAwaitWrapper = sunbeam_rt:make_fn_direct(fun() ->
        sunbeam_rt:call_tail_async0(SlowInner, undefined)
    end, direct0, <<"zeroAwaitWrapper">>, 0, async_sync),

    %% 5. AsyncLocalStorage preservation across inline await
    AlsKey = {test_als, make_ref()},
    AlsInner = sunbeam_rt:make_fn_direct(fun() -> sunbeam_rt:als_get(AlsKey) end, direct0, <<"alsInner">>, 0, async),

    Driver = sunbeam_rt:make_fn_direct(fun() ->
        %% Sync thenable keeps arena unescaped!
        RenderOut = sunbeam_rt:await(SyncThenable),
        ?assertEqual(<<"<h1>ok</h1>">>, sunbeam_js:get_prop(RenderOut, <<"html">>)),
        ?assertEqual(false, erlang:get(sunbeam_arena_escaped)),

        %% Bound & method inline await
        ?assertEqual(107, sunbeam_rt:call_await0(BoundFn, undefined)),
        ?assertEqual(123, sunbeam_rt:call_method_await1(Obj, <<"add">>, 23)),

        %% Sync fn returning Promise & Proxy apply trap fallback
        ?assertEqual(51, sunbeam_rt:call_await1(SyncRetProm, undefined, 50)),
        ?assertEqual(30, sunbeam_rt:call_await1(ProxiedFn, undefined, 3)),

        %% ALS preserved across inline await
        AlsGot = sunbeam_rt:with_als([{AlsKey, <<"req-42">>}], fun() ->
            sunbeam_rt:call_await0(AlsInner, undefined)
        end),
        ?assertEqual(<<"req-42">>, AlsGot),

        %% Unawaited async_sync tail-calling a real async fn returns a pending Promise immediately!
        UnawaitedP = sunbeam_rt:call0(ZeroAwaitWrapper, undefined),
        {ts_promise, _} = UnawaitedP,
        ?assertEqual(777, sunbeam_rt:await(UnawaitedP)),

        %% Async thenable upgrades cell cleanly on escape_req_arena and resolves!
        ?assertEqual(<<"async_thenable_ok">>, sunbeam_rt:await(AsyncThenable)),
        ok
    end, direct0, <<"driver">>, 0, async),

    ?assertEqual(ok, sunbeam_rt:await(sunbeam_rt:call0(Driver, undefined))),
    sunbeam_gc:set_enabled(true),
    sunbeam_rt:reset().

bounded_const_cache_5000_entries_under_50ms_test() ->
    sunbeam_rt:reset(),
    %% Populate 5,000+ persistent_term entries (including giant blobs that MUST be skipped)
    BigBin = binary:copy(<<$x>>, 32768),
    lists:foreach(
        fun(I) ->
            persistent_term:put({sunbeam_fc, 500000 + I}, {regular, {direct1, fun lists:reverse/1}})
        end,
        lists:seq(1, 3500)
    ),
    lists:foreach(
        fun(I) ->
            Props = #{<<"k">> => {v, I}, <<"tag">> => {v, <<"ro_item">>}},
            persistent_term:put({sunbeam_ro, 600000 + I}, {ro, #{type => obj, props => Props, rorder => [], proto => null}})
        end,
        lists:seq(1, 1200)
    ),
    lists:foreach(
        fun(I) ->
            Chain = #{<<"m1">> => {fn, {ts_fn, I}, regular, {direct1, fun lists:reverse/1}},
                      <<"m2">> => {v, I}},
            persistent_term:put({sunbeam_pc, 700000 + I}, Chain)
        end,
        lists:seq(1, 400)
    ),
    %% Add an oversized RO blob (> 8192 bytes) — MUST be excluded from sunbeam_const literal pool
    BigRoRef = 699999,
    persistent_term:put({sunbeam_ro, BigRoRef}, {ro, #{type => obj, props => #{<<"blob">> => {v, BigBin}}, rorder => [], proto => null}}),

    {ElapsedUs, ok} = timer:tc(fun() -> sunbeam_rt:compile_const_cache() end),
    ?assertEqual(true, sunbeam_const:compiled()),
    %% module_info/0,1 MUST exist for OTP tprof & introspection
    ?assert(is_list(sunbeam_const:module_info(functions))),
    %% Bounded Core Erlang compile + load MUST complete well under 50ms (allow generous 150ms for slow CI, verify <50ms locally)
    ?assert(ElapsedUs < 150000),
    Info = sunbeam_rt:const_cache_info(),
    ?assertEqual(true, maps:get(compiled, Info)),
    ?assert(maps:get(last_compile_us, Info) < 150000),
    %% Oversized blob skipped in sunbeam_const, still accessible in persistent_term
    ?assertEqual(undefined, sunbeam_const:ro(BigRoRef)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ro, BigRoRef}, undefined)),
    %% Highest (deployed-app) AND lowest (boot) refs are both compiled!
    ?assertNotEqual(undefined, sunbeam_const:ro(600001)),
    ?assertNotEqual(undefined, sunbeam_const:ro(601200)),
    ?assertNotEqual(undefined, sunbeam_const:pc(700001)),
    ?assertNotEqual(undefined, sunbeam_const:pc(700400)),
    ?assertNotEqual(undefined, sunbeam_const:fc(500001)),
    ?assertNotEqual(undefined, sunbeam_const:fc(503500)),
    sunbeam_rt:reset().

bounded_const_cache_subset_pt_fallback_and_post_init_guard_test() ->
    sunbeam_rt:reset(),
    %% Create 700 pre-init RO objects (exceeds CONST_CAP_RO = 512)
    Objs = [sunbeam_js:new_object([{<<"idx">>, I}]) || I <- lists:seq(1, 700)],
    ok = sunbeam_rt:begin_req_arena(),
    lists:foreach(
        fun({Obj, I}) -> ?assertEqual(I, sunbeam_js:get_prop(Obj, <<"idx">>)) end,
        lists:zip(Objs, lists:seq(1, 700))
    ),
    ok = sunbeam_rt:destroy_req_arena(),

    %% Insert a synthetic post-init ref (>= 2^40) into persistent_term — MUST NEVER be compiled!
    PostInitRef = 1099511627776 + 42,
    persistent_term:put({sunbeam_ro, PostInitRef}, {ro, #{type => obj, props => #{<<"p">> => {v, 1}}, rorder => [], proto => null}}),

    ok = sunbeam_rt:compile_const_cache(),
    ?assertEqual(true, sunbeam_const:compiled()),
    ?assertEqual(undefined, sunbeam_const:ro(PostInitRef)),

    %% Verify subset includes boot + latest AND middle (non-compiled) refs fall back to persistent_term cleanly!
    {ts_obj, FirstRef} = lists:nth(1, Objs),
    {ts_obj, MidRef} = lists:nth(350, Objs),
    {ts_obj, LastRef} = lists:nth(700, Objs),
    ?assertNotEqual(undefined, sunbeam_const:ro(FirstRef)),
    ?assertNotEqual(undefined, sunbeam_const:ro(LastRef)),
    ?assertEqual(undefined, sunbeam_const:ro(MidRef)),
    ?assertNotEqual(undefined, persistent_term:get({sunbeam_ro, MidRef}, undefined)),
    %% All 700 objects still read their exact value via get_prop!
    lists:foreach(
        fun({Obj, I}) -> ?assertEqual(I, sunbeam_js:get_prop(Obj, <<"idx">>)) end,
        lists:zip(Objs, lists:seq(1, 700))
    ),
    sunbeam_rt:reset().

bounded_const_cache_post_invalidation_autorecompile_and_cap_test() ->
    sunbeam_rt:reset(),
    {ts_obj, RoRef1} = RoObj1 = sunbeam_js:new_object([{<<"v">>, <<"init1">>}]),
    {ts_obj, RoRef2} = RoObj2 = sunbeam_js:new_object([{<<"v">>, <<"init2">>}]),
    sunbeam_rt:mark_server_started(),
    ok = sunbeam_rt:begin_req_arena(),
    ?assertEqual(<<"init1">>, sunbeam_js:get_prop(RoObj1, <<"v">>)),
    ?assertEqual(<<"init2">>, sunbeam_js:get_prop(RoObj2, <<"v">>)),
    ok = sunbeam_rt:destroy_req_arena(),

    %% Wait for initial automatic compile (~200ms settle + ~10ms compile)
    wait_until_const_compiled(true, 1500),
    ?assertNotEqual(undefined, sunbeam_const:ro(RoRef1)),
    ?assertNotEqual(undefined, sunbeam_const:ro(RoRef2)),

    %% Mutate RoObj1 -> IMMEDIATE invalidation (zero stale reads!)
    sunbeam_js:set_prop(RoObj1, <<"v">>, <<"mutated1">>),
    ?assertEqual(false, sunbeam_const:compiled()),
    ?assertEqual(undefined, sunbeam_const:ro(RoRef1)),
    ?assertEqual(<<"mutated1">>, sunbeam_js:get_prop(RoObj1, <<"v">>)),

    %% Post-invalidation automatic recompile after 500ms backoff!
    wait_until_const_compiled(true, 2000),
    %% RoObj1 is NOT re-compiled (stays mutated), RoObj2 IS back in sunbeam_const!
    ?assertEqual(undefined, sunbeam_const:ro(RoRef1)),
    ?assertNotEqual(undefined, sunbeam_const:ro(RoRef2)),
    ?assertEqual(<<"mutated1">>, sunbeam_js:get_prop(RoObj1, <<"v">>)),

    %% clear_promoted_protos/0 (hot-reload path) also invalidates cleanly and allows recompile
    sunbeam_rt:clear_promoted_protos(),
    ?assertEqual(false, sunbeam_const:compiled()),
    ok = sunbeam_rt:compile_const_cache(),
    ?assertEqual(true, sunbeam_const:compiled()),

    %% Exhaust invalidation cap (> 8 post-compile invalidations) -> state locks to 3 (no thrashing!)
    lists:foreach(
        fun(I) ->
            ok = sunbeam_rt:compile_const_cache(),
            ?assertEqual(true, sunbeam_const:compiled()),
            sunbeam_rt:put_state({proto, list_to_atom("cap_test_" ++ integer_to_list(I))}, {ts_obj, 1}),
            ?assertEqual(false, sunbeam_const:compiled())
        end,
        lists:seq(1, 9)
    ),
    ?assertEqual(3, maps:get(state, sunbeam_rt:const_cache_info())),
    %% Explicit compile_const_cache/0 still works synchronously after cap
    ok = sunbeam_rt:compile_const_cache(),
    ?assertEqual(true, sunbeam_const:compiled()),
    sunbeam_rt:reset().

bounded_const_cache_concurrent_mutation_zero_stale_reads_test() ->
    sunbeam_rt:reset(),
    %% Create 40 promoted pre-init RO objects
    Objs = [sunbeam_js:new_object([{<<"val">>, <<"v0">>}]) || _ <- lists:seq(1, 40)],
    ok = sunbeam_rt:begin_req_arena(),
    lists:foreach(fun(O) -> ?assertEqual(<<"v0">>, sunbeam_js:get_prop(O, <<"val">>)) end, Objs),
    ok = sunbeam_rt:destroy_req_arena(),
    ok = sunbeam_rt:compile_const_cache(),

    Self = self(),
    %% Background compiler repeatedly compiling sunbeam_const while main process mutates & reads!
    CompilerPid = spawn_link(fun() ->
        lists:foreach(
            fun(_) ->
                _ = sunbeam_rt:compile_const_cache(),
                erlang:yield()
            end,
            lists:seq(1, 15)
        ),
        Self ! compiler_done
    end),

    %% Mutate each object and immediately verify ZERO stale reads (both right away and after yields!)
    lists:foreach(
        fun({Obj, I}) ->
            NewV = iolist_to_binary([<<"v_new_">>, integer_to_binary(I)]),
            sunbeam_js:set_prop(Obj, <<"val">>, NewV),
            ?assertEqual(NewV, sunbeam_js:get_prop(Obj, <<"val">>)),
            erlang:yield(),
            ?assertEqual(NewV, sunbeam_js:get_prop(Obj, <<"val">>))
        end,
        lists:zip(Objs, lists:seq(1, 40))
    ),
    receive compiler_done -> ok after 10000 -> error(compiler_timeout) end,
    _ = CompilerPid,
    %% Final pass: every single object MUST still read its mutated value (never reverted by a stale bin!)
    lists:foreach(
        fun({Obj, I}) ->
            Expected = iolist_to_binary([<<"v_new_">>, integer_to_binary(I)]),
            ?assertEqual(Expected, sunbeam_js:get_prop(Obj, <<"val">>))
        end,
        lists:zip(Objs, lists:seq(1, 40))
    ),
    sunbeam_rt:reset().

wait_until_const_compiled(Expected, TimeoutMs) when TimeoutMs =< 0 ->
    ?assertEqual(Expected, sunbeam_const:compiled());
wait_until_const_compiled(Expected, TimeoutMs) ->
    case sunbeam_const:compiled() of
        Expected -> ok;
        _ ->
            timer:sleep(25),
            wait_until_const_compiled(Expected, TimeoutMs - 25)
    end.

%%====================================================================
%% Task 4: Deferred Overlay, Post-Init Proto Cache + GC, Split Fn Props,
%% Single-Pass Keys/Assign, RO Set/Map, Arena RegExp Cache
%%====================================================================

process_local_overlay_zod_desc_concurrent_and_flush_test() ->
    sunbeam_rt:reset(),
    ok = sunbeam_rt:mark_server_started(),
    ObjCtor = sunbeam_rt:get_global(<<"Object">>),

    %% 1. Shared global scratch descriptor (Zod v4 `_zodDesc` pattern) + global cell (Svelte ssr_context)
    ZodDesc = sunbeam_js:new_object([
        {<<"value">>, undefined},
        {<<"enumerable">>, true},
        {<<"writable">>, true},
        {<<"configurable">>, true}
    ]),
    ScratchCell = sunbeam_rt:cell_new(null),

    %% Run 8 concurrent processes hammering the SAME shared ZodDesc + ScratchCell without escaping!
    Self = self(),
    Pids = [spawn_link(fun() ->
        ok = sunbeam_rt:begin_async_arena(),
        Results = lists:map(
            fun(J) ->
                Tag = iolist_to_binary([<<"w">>, integer_to_binary(W), <<"_">>, integer_to_binary(J)]),
                ZodObj = sunbeam_js:new_object([{<<"tag">>, Tag}]),
                Inst = sunbeam_js:new_object(),
                sunbeam_js:set_prop(ZodDesc, <<"value">>, ZodObj),
                sunbeam_rt:cell_set(ScratchCell, ZodObj),
                ?assertEqual(Tag, sunbeam_js:get_prop(sunbeam_rt:cell_get(ScratchCell), <<"tag">>)),
                _ = sunbeam_rt:call_method3(ObjCtor, <<"defineProperty">>, Inst, <<"_zod">>, ZodDesc),
                sunbeam_js:set_prop(ZodDesc, <<"value">>, undefined),
                sunbeam_rt:cell_set(ScratchCell, null),
                Got = sunbeam_js:get_prop(sunbeam_js:get_prop(Inst, <<"_zod">>), <<"tag">>),
                Got =:= Tag
            end,
            lists:seq(1, 25)
        ),
        Escaped = erlang:get(sunbeam_arena_escaped),
        OverlayLeft = erlang:get(sunbeam_overlay),
        ok = sunbeam_rt:destroy_req_arena(),
        Self ! {worker_done, W, lists:all(fun(B) -> B end, Results), Escaped, OverlayLeft}
    end) || W <- lists:seq(1, 8)],
    _ = Pids,
    lists:foreach(
        fun(W) ->
            receive
                {worker_done, W, AllOk, Esc, Ov} ->
                    ?assertEqual(true, AllOk),
                    ?assertEqual(false, Esc),
                    ?assertEqual(undefined, Ov)
            after 5000 ->
                error({overlay_worker_timeout, W})
            end
        end,
        lists:seq(1, 8)
    ),
    ?assertEqual(undefined, sunbeam_js:get_prop(ZodDesc, <<"value">>)),
    ?assertEqual(null, sunbeam_rt:cell_get(ScratchCell)),

    %% 2. Persistent mutation left in overlay MUST flush & survive process exit!
    PersistHolder = sunbeam_js:new_object([{<<"saved">>, null}]),
    PersistCell = sunbeam_rt:cell_new(null),
    Writer = spawn_link(fun() ->
        ok = sunbeam_rt:begin_async_arena(),
        LocalPayload = sunbeam_js:new_object([{<<"k">>, <<"persisted_ok">>}]),
        sunbeam_js:set_prop(PersistHolder, <<"saved">>, LocalPayload),
        sunbeam_rt:cell_set(PersistCell, LocalPayload),
        ok = sunbeam_rt:destroy_req_arena(),
        Self ! writer_done
    end),
    _ = Writer,
    receive writer_done -> ok after 5000 -> error(writer_timeout) end,
    ?assertEqual(<<"persisted_ok">>, sunbeam_js:get_prop(sunbeam_js:get_prop(PersistHolder, <<"saved">>), <<"k">>)),
    ?assertEqual(<<"persisted_ok">>, sunbeam_js:get_prop(sunbeam_rt:cell_get(PersistCell), <<"k">>)),
    sunbeam_rt:reset().

post_init_proto_cache_invalidation_and_gc_sweep_test() ->
    sunbeam_rt:reset(),
    ok = sunbeam_rt:mark_server_started(),

    %% Build a 2-level post-init prototype chain (Ref >= POST_INIT_REF_BASE)
    BaseProto = sunbeam_js:new_object([
        {<<"baseVal">>, 100},
        {<<"double">>, sunbeam_rt:make_fn_direct(fun(X) -> X * 2 end, direct1, <<"double">>, 1, method)}
    ]),
    sunbeam_js:define_property(BaseProto, <<"roProp">>, #{
        value => <<"locked">>, writable => false, enumerable => true, configurable => true
    }),
    SubProto = sunbeam_js:new_object_with_proto(BaseProto),
    sunbeam_js:set_prop(SubProto, <<"subVal">>, 42),
    {ts_obj, SubRef} = SubProto,
    ?assert(SubRef >= 1099511627776),

    Inst = sunbeam_js:new_object_with_proto(SubProto),
    %% Populate sunbeam_proto_cache across get_prop, call_method1, and find_proto_desc (set_prop)
    ?assertEqual(100, sunbeam_js:get_prop(Inst, <<"baseVal">>)),
    ?assertEqual(42, sunbeam_js:get_prop(Inst, <<"subVal">>)),
    ?assertEqual(14, sunbeam_rt:call_method1(Inst, <<"double">>, 7)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Inst, <<"missing">>)),
    %% Non-writable prototype prop prevents sloppy shadowing write via find_proto_desc_cache!
    sunbeam_js:set_prop(Inst, <<"roProp">>, <<"shadow_attempt">>),
    ?assertEqual(<<"locked">>, sunbeam_js:get_prop(Inst, <<"roProp">>)),
    %% Normal new property write succeeds and caches miss!
    sunbeam_js:set_prop(Inst, <<"own">>, <<"ok">>),
    ?assertEqual(<<"ok">>, sunbeam_js:get_prop(Inst, <<"own">>)),
    ?assert(ets:member(sunbeam_proto_cache, {SubRef, <<"double">>})),
    ?assert(ets:member(sunbeam_proto_cache, {SubRef, <<"roProp">>})),
    ?assert(ets:member(sunbeam_proto_cache, {SubRef, <<"own">>})),

    %% Mutating ancestor prototype immediately invalidates sunbeam_proto_cache!
    sunbeam_js:set_prop(BaseProto, <<"baseVal">>, 200),
    ?assertEqual(200, sunbeam_js:get_prop(Inst, <<"baseVal">>)),

    %% Object.setPrototypeOf invalidates sunbeam_proto_cache too!
    AltProto = sunbeam_js:new_object([{<<"baseVal">>, 999}]),
    _ = sunbeam_js:set_proto(SubProto, AltProto),
    ?assertEqual(999, sunbeam_js:get_prop(Inst, <<"baseVal">>)),

    %% Unreachable post-init prototypes are cleanly swept from sunbeam_proto_cache & sunbeam_cached_protos by sunbeam_gc!
    DeadWorker = spawn(fun() ->
        DeadP = sunbeam_js:new_object([{<<"x">>, 1}]),
        DeadInst = sunbeam_js:new_object_with_proto(DeadP),
        ?assertEqual(1, sunbeam_js:get_prop(DeadInst, <<"x">>)),
        {ts_obj, DeadPRef} = DeadP,
        ?assert(ets:member(sunbeam_proto_cache, {DeadPRef, <<"x">>}))
    end),
    Mon = erlang:monitor(process, DeadWorker),
    receive {'DOWN', Mon, process, DeadWorker, _} -> ok after 5000 -> error(dead_worker_timeout) end,
    GcRes = sunbeam_gc:collect(#{wait_ms => 500}),
    ?assertEqual(true, maps:get(ok, GcRes)),
    ?assert(maps:get(freed_proto_cache, GcRes, 0) > 0),
    sunbeam_rt:reset().

split_fn_val_desc_single_pass_keys_and_assign_test() ->
    sunbeam_rt:reset(),
    %% 1. Mutable pre-init fn splits into sunbeam_props with {'$sunbeam_val_desc', Proto} & Symbol.hasInstance!
    Ctor = sunbeam_rt:make_fn_direct(fun() -> undefined end, direct0, <<"MyCtor">>, 0, regular),
    {ts_fn, CtorRef} = Ctor,
    Proto1 = sunbeam_js:get_prop(Ctor, <<"prototype">>),
    HasInstSym = sunbeam_builtins:well_known_symbol(has_instance),
    CustomHasInst = sunbeam_rt:make_fn_direct(fun(_X) -> true end, direct1, <<"hasInst">>, 1, method),
    sunbeam_js:define_property(Ctor, HasInstSym, #{
        value => CustomHasInst, writable => false, enumerable => false, configurable => true
    }),
    ok = sunbeam_rt:mark_server_started(),
    ok = sunbeam_rt:begin_req_arena(),
    %% Mutate Ctor post-init -> triggers split_props for fn!
    sunbeam_js:set_prop(Ctor, <<"init">>, sunbeam_rt:make_fn_direct(fun(X) -> X + 1 end, direct1, <<"init">>, 1, method)),
    ?assertEqual(Proto1, sunbeam_js:get_prop(Ctor, <<"prototype">>)),
    ?assertEqual(CustomHasInst, sunbeam_js:get_prop(Ctor, HasInstSym)),
    ?assertEqual(true, sunbeam_js:instanceof(sunbeam_js:new_object(), Ctor)),
    ?assertEqual(11, sunbeam_rt:call_method1(Ctor, <<"init">>, 10)),
    %% Reassigning writable descriptor `.prototype` updates sunbeam_props cleanly (no stale proto!)
    Proto2 = sunbeam_js:new_object([{<<"v">>, 2}]),
    sunbeam_js:set_prop(Ctor, <<"prototype">>, Proto2),
    ?assertEqual(Proto2, sunbeam_js:get_prop(Ctor, <<"prototype">>)),
    %% Non-writable descriptor `[Symbol.hasInstance]` ignores sloppy write!
    sunbeam_js:set_prop(Ctor, HasInstSym, 123),
    ?assertEqual(CustomHasInst, sunbeam_js:get_prop(Ctor, HasInstSym)),

    %% 2. Single-pass own_enumerable_keys + batch object_assign_spread (indices + insertion order + symbols + non-enum)
    Sym = sunbeam_rt:call1(sunbeam_rt:get_global(<<"Symbol">>), undefined, <<"s">>),
    Src = sunbeam_js:new_object([{<<"b">>, 1}, {<<"2">>, 20}, {<<"a">>, 2}, {<<"0">>, 10}]),
    sunbeam_js:define_property(Src, <<"hidden">>, #{value => 99, enumerable => false, writable => true, configurable => true}),
    sunbeam_js:set_prop(Src, Sym, <<"sym_v">>),
    ?assertEqual([<<"0">>, <<"2">>, <<"b">>, <<"a">>], sunbeam_js:own_enumerable_keys(Src)),
    Target = sunbeam_js:new_object([{<<"z">>, 0}]),
    _ = sunbeam_js:object_assign_spread(Target, Src),
    ?assertEqual([<<"0">>, <<"2">>, <<"z">>, <<"b">>, <<"a">>], sunbeam_js:own_enumerable_keys(Target)),
    ?assertEqual(<<"sym_v">>, sunbeam_js:get_prop(Target, Sym)),
    ?assertEqual(undefined, sunbeam_js:get_prop(Target, <<"hidden">>)),
    %% Non-index fast path preserves insertion order without sorting overhead
    Plain = sunbeam_js:new_object([{<<"first">>, 1}, {<<"second">>, 2}, {<<"third">>, 3}]),
    ?assertEqual([<<"first">>, <<"second">>, <<"third">>], sunbeam_js:own_enumerable_keys(Plain)),
    ok = sunbeam_rt:destroy_req_arena(),
    ?assert(is_integer(CtorRef)),
    sunbeam_rt:reset().

ro_set_map_and_arena_regexp_cache_test() ->
    sunbeam_rt:reset(),
    SetCtor = sunbeam_rt:get_global(<<"Set">>),
    MapCtor = sunbeam_rt:get_global(<<"Map">>),
    PreSet = sunbeam_rt:construct(SetCtor, [sunbeam_js:new_array([<<"a">>, <<"b">>])]),
    PreMap = sunbeam_rt:construct(MapCtor, [sunbeam_js:new_array([
        sunbeam_js:new_array([<<"k1">>, 101]),
        sunbeam_js:new_array([<<"k2">>, 202])
    ])]),
    ok = sunbeam_rt:mark_server_started(),
    ok = sunbeam_rt:begin_req_arena(),

    %% Pre-init Set & Map promote to persistent_term on read and invalidate cleanly on mutation!
    ?assertEqual(true, sunbeam_rt:call_method1(PreSet, <<"has">>, <<"a">>)),
    ?assertEqual(false, sunbeam_rt:call_method1(PreSet, <<"has">>, <<"c">>)),
    ?assertEqual(101, sunbeam_rt:call_method1(PreMap, <<"get">>, <<"k1">>)),
    ?assertEqual(true, sunbeam_rt:call_method1(PreMap, <<"has">>, <<"k2">>)),
    ?assertEqual(false, sunbeam_rt:call_method1(PreMap, <<"has">>, <<"k3">>)),
    _ = sunbeam_rt:call_method1(PreSet, <<"add">>, <<"c">>),
    ?assertEqual(true, sunbeam_rt:call_method1(PreSet, <<"has">>, <<"c">>)),
    _ = sunbeam_rt:call_method2(PreMap, <<"set">>, <<"k3">>, 303),
    ?assertEqual(303, sunbeam_rt:call_method1(PreMap, <<"get">>, <<"k3">>)),

    %% Arena-local RegExp allocates in pdict (zero global heap growth!), caches compilation, resets lastIndex on reuse!
    HeapBefore = ets:info(sunbeam_heap, size),
    {ts_regexp, ReRef1} = Re1 = sunbeam_js:new_regexp(<<"^\\d{5}$">>, <<"g">>),
    ?assertMatch({lref, _, _}, ReRef1),
    ?assertEqual(HeapBefore, ets:info(sunbeam_heap, size)),
    ?assert(ets:member(sunbeam_re_cache, {<<"^\\d{5}$">>, <<"g">>})),
    ?assertEqual(true, sunbeam_rt:call_method1(Re1, <<"test">>, <<"94107">>)),
    ?assertEqual(5, sunbeam_js:get_prop(Re1, <<"lastIndex">>)),
    ok = sunbeam_rt:reset_req_arena(),
    %% Reused arena ID MUST start with lastIndex = 0!
    {ts_regexp, ReRef2} = Re2 = sunbeam_js:new_regexp(<<"^\\d{5}$">>, <<"g">>),
    ?assertEqual(ReRef1, ReRef2),
    ?assertEqual(0, sunbeam_js:get_prop(Re2, <<"lastIndex">>)),
    ?assertEqual(true, sunbeam_rt:call_method1(Re2, <<"test">>, <<"12345">>)),
    ok = sunbeam_rt:destroy_req_arena(),
    sunbeam_rt:reset().

instantiate_isolated_async_and_stop_iso_loop_test() ->
    sunbeam_rt:reset(),
    ok = sunbeam_rt:mark_server_started(),

    %% Dynamically compile a tiny Sunbeam JS module with per-isolate counter + globalThis write
    ModAtom = 'sunbeam_test_iso_async_mod',
    Forms = [
        {attribute, 1, module, ModAtom},
        {attribute, 2, export, [{'__sunbeam_init', 0}]},
        {function, 3, '__sunbeam_init', 0, [
            {clause, 3, [], [], [
                {match, 4, {var, 4, 'Cell'},
                    {call, 4, {remote, 4, {atom, 4, sunbeam_rt}, {atom, 4, cell_new}}, [{integer, 4, 0}]}},
                {call, 5, {remote, 5, {atom, 5, sunbeam_rt}, {atom, 5, set_global}},
                    [{bin, 5, [{bin_element, 5, {string, 5, "__iso_async_marker"}, default, default}]},
                     {var, 5, 'Cell'}]},
                {match, 6, {var, 6, 'IncFn'},
                    {call, 6, {remote, 6, {atom, 6, sunbeam_rt}, {atom, 6, make_fn}}, [
                        {'fun', 6, {clauses, [{clause, 6, [{var, 6, '_'}, {var, 6, '_'}], [], [
                            {call, 6, {remote, 6, {atom, 6, sunbeam_rt}, {atom, 6, cell_pre_incr}},
                                [{var, 6, 'Cell'}, {integer, 6, 1}]}
                        ]}]}},
                        {bin, 6, [{bin_element, 6, {string, 6, "inc"}, default, default}]}
                    ]}},
                {match, 7, {var, 7, 'Exp'},
                    {call, 7, {remote, 7, {atom, 7, sunbeam_rt}, {atom, 7, module_exports}}, [{atom, 7, ModAtom}]}},
                {call, 8, {remote, 8, {atom, 8, sunbeam_js}, {atom, 8, set_prop}},
                    [{var, 8, 'Exp'},
                     {bin, 8, [{bin_element, 8, {string, 8, "inc"}, default, default}]},
                     {var, 8, 'IncFn'}]},
                {var, 9, 'Exp'}
            ]}
        ]}
    ],
    {ok, ModAtom, Bin} = compile:forms(Forms),
    {module, ModAtom} = code:load_binary(ModAtom, "sunbeam_test_iso_async_mod.beam", Bin),

    %% 1. Instantiate two independent isolates asynchronously via Promise
    Loop1 = sunbeam_rt:start_iso_loop(true),
    Loop2 = sunbeam_rt:start_iso_loop(true),
    P1 = sunbeam_rt:instantiate_isolated_async(ModAtom, Loop1),
    P2 = sunbeam_rt:instantiate_isolated_async(ModAtom, Loop2),
    Exp1 = sunbeam_builtins:promise_await(P1),
    Exp2 = sunbeam_builtins:promise_await(P2),

    %% Independent state across isolates
    ?assertEqual(1, sunbeam_rt:with_iso_turn(Loop1, fun() -> sunbeam_rt:call_method(Exp1, <<"inc">>, []) end)),
    ?assertEqual(2, sunbeam_rt:with_iso_turn(Loop1, fun() -> sunbeam_rt:call_method(Exp1, <<"inc">>, []) end)),
    ?assertEqual(1, sunbeam_rt:with_iso_turn(Loop2, fun() -> sunbeam_rt:call_method(Exp2, <<"inc">>, []) end)),

    %% 2. Stopping an idle IsoLoop deletes its IsoTab & sunbeam_state entries and terminates cleanly
    [{_, IsoTab1}] = ets:lookup(sunbeam_state, {iso_mod_tab, Loop1}),
    ?assertNotEqual(undefined, ets:info(IsoTab1)),
    Mon1 = erlang:monitor(process, Loop1),
    ok = sunbeam_rt:stop_iso_loop(Loop1),
    receive {'DOWN', Mon1, process, Loop1, normal} -> ok after 2000 -> ?assert(false) end,
    ?assertEqual(undefined, ets:info(IsoTab1)),
    ?assertEqual([], ets:lookup(sunbeam_state, {iso_pending, Loop1})),
    ?assertEqual([], ets:lookup(sunbeam_state, {iso_mod_tab, Loop1})),
    ?assertEqual([], ets:lookup(sunbeam_state, {iso_g_enabled, Loop1})),
    ?assertEqual([], ets:match_object(sunbeam_state, {{iso_g, Loop1, '_'}, '_'})),

    %% 3. Stopping a BUSY IsoLoop waits for the in-flight turn + microtask to finish before cleanup!
    [{_, IsoTab2}] = ets:lookup(sunbeam_state, {iso_mod_tab, Loop2}),
    Mon2 = erlang:monitor(process, Loop2),
    Self = self(),
    Res = sunbeam_rt:with_iso_turn(Loop2, fun() ->
        sunbeam_rt:iso_enqueue_microtask(Loop2, fun() -> Self ! micro_ran end),
        ok = sunbeam_rt:stop_iso_loop(Loop2),
        ?assert(is_process_alive(Loop2)),
        sunbeam_rt:call_method(Exp2, <<"inc">>, [])
    end),
    ?assertEqual(2, Res),
    receive micro_ran -> ok after 2000 -> ?assert(false) end,
    receive {'DOWN', Mon2, process, Loop2, normal} -> ok after 2000 -> ?assert(false) end,
    ?assertEqual(undefined, ets:info(IsoTab2)),
    ?assertEqual([], ets:lookup(sunbeam_state, {iso_pending, Loop2})),

    code:purge(ModAtom),
    code:delete(ModAtom),
    sunbeam_rt:reset().

get_heap_for_write_no_ro_promotion_test() ->
    sunbeam_rt:reset(),
    %% Create fresh pre-init fn_lite, plain object, and empty Map before server start
    {ts_fn, FnRef} = Fn = sunbeam_rt:make_fn_direct(fun(X) -> X end, direct1, <<"lazyFn">>, 1, regular),
    {ts_obj, ObjRef} = Obj = sunbeam_js:new_object([{<<"a">>, 1}]),
    {ts_obj, EmptyRef} = EmptyObj = sunbeam_js:new_object(),
    MapCtor = sunbeam_rt:get_global(<<"Map">>),
    {ts_map, MapRef} = EmptyMap = sunbeam_rt:construct(MapCtor, []),
    ok = sunbeam_rt:mark_server_started(),
    ok = sunbeam_rt:begin_req_arena(),

    %% Reading an empty object or empty Map must NOT prematurely promote to persistent_term!
    ?assertEqual(undefined, sunbeam_js:get_prop(EmptyObj, <<"missing">>)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, EmptyRef}, undefined)),
    ?assertEqual(undefined, sunbeam_rt:call_method1(EmptyMap, <<"get">>, <<"k">>)),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, MapRef}, undefined)),

    %% Mutating an unpromoted fn_lite / obj / Map via write paths must NOT promote-then-erase!
    sunbeam_js:define_property(Fn, <<"tag">>, #{value => <<"v1">>, writable => true, enumerable => true, configurable => true}),
    ?assertEqual(false, ets:member(sunbeam_promoted_refs, {ro_obj, FnRef})),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, FnRef}, undefined)),
    ?assertEqual(<<"v1">>, sunbeam_js:get_prop(Fn, <<"tag">>)),

    sunbeam_js:set_prop(Obj, <<"b">>, 2),
    ?assertEqual(false, ets:member(sunbeam_promoted_refs, {ro_obj, ObjRef})),
    ?assertEqual(undefined, persistent_term:get({sunbeam_ro, ObjRef}, undefined)),
    ?assertEqual(2, sunbeam_js:get_prop(Obj, <<"b">>)),

    _ = sunbeam_rt:call_method2(EmptyMap, <<"set">>, <<"k">>, 42),
    ?assertEqual(false, ets:member(sunbeam_promoted_refs, {ro_obj, MapRef})),
    ?assertEqual(42, sunbeam_rt:call_method1(EmptyMap, <<"get">>, <<"k">>)),

    ok = sunbeam_rt:destroy_req_arena(),
    sunbeam_rt:reset().

post_init_mut_no_eager_split_outside_arena_test() ->
    sunbeam_rt:reset(),
    {ts_obj, PreRef} = PreObj = sunbeam_js:new_object([{<<"x">>, 1}]),
    ok = sunbeam_rt:mark_server_started(),
    %% Outside any request arena (e.g. post-escape IsoLoop SSR turn):
    %% 1. Transient post-init object writes must NOT eagerly split into sunbeam_props!
    {ts_obj, PostRef} = PostObj = sunbeam_js:new_object([{<<"a">>, 1}]),
    ?assert(PostRef >= 1099511627776),
    sunbeam_js:set_prop(PostObj, <<"a">>, 2),
    sunbeam_js:set_prop(PostObj, <<"b">>, 3),
    ?assertEqual(false, ets:member(sunbeam_props, {PostRef, '$proto'})),
    %% 2. Pre-init global object mutated outside arena STILL splits & marks mutable!
    sunbeam_js:set_prop(PreObj, <<"x">>, 99),
    ?assertEqual(true, ets:member(sunbeam_props, {PreRef, '$proto'})),
    ?assertEqual(99, sunbeam_js:get_prop(PreObj, <<"x">>)),
    sunbeam_rt:reset().
