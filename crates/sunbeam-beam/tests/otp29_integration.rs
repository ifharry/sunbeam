//! End-to-end integration tests verifying genuine `.beam` binaries emitted by
//! `sunbeam-beam` against the real locally installed Erlang/OTP 29 VM (`erl`).

use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

use sunbeam_beam::compact::{TAG_I, encode_signed_i128};
use sunbeam_beam::{AllocItem, BeamModuleBuilder, CallFunTag, EtfTerm, Operand, Reg};

static COUNTER: AtomicU64 = AtomicU64::new(0);

fn erl_bin() -> String {
    if let Ok(path) = std::env::var("SUNBEAM_ERL") {
        return path;
    }
    let local = PathBuf::from("/home/harry/.local/bin/erl");
    if local.exists() {
        return local.to_string_lossy().into_owned();
    }
    "erl".to_string()
}

fn temp_beam_path(mod_name: &str) -> (PathBuf, PathBuf) {
    let id = COUNTER.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let dir = std::env::temp_dir().join(format!("sunbeam_beam_test_{pid}_{id}"));
    std::fs::create_dir_all(&dir).expect("create temp dir");
    let path = dir.join(format!("{mod_name}.beam"));
    (dir, path)
}

/// Write `beam_bytes` to a temp file, verify `FOR1`/`BEAM` magic, run
/// `beam_disasm:file/1`, verify `beam_lib:md5/1` matches `vsn`, load via
/// `code:load_binary/3` (which invokes OTP 29's `beam_validator`), and run
/// `erl_expr` expecting stdout to contain `"PASS"`.
fn verify_and_run_in_otp(mod_name: &str, beam_bytes: &[u8], erl_expr: &str) {
    assert_eq!(&beam_bytes[0..4], b"FOR1", "missing FOR1 header");
    assert_eq!(&beam_bytes[8..12], b"BEAM", "missing BEAM form id");

    let (dir, beam_path) = temp_beam_path(mod_name);
    std::fs::write(&beam_path, beam_bytes).expect("write beam file");

    let path_str = beam_path.to_string_lossy();
    let eval = format!(
        r#"
        Path = "{path_str}",
        {{ok, Bin}} = file:read_file(Path),
        Disasm = beam_disasm:file(Bin),
        case Disasm of
            {{beam_file, '{mod_name}', _, _, _, _}} -> ok;
            Other -> error({{disasm_failed, Other}})
        end,
        {{ok, {{'{mod_name}', Md5}}}} = beam_lib:md5(Bin),
        {{ok, {{'{mod_name}', [{{attributes, Attrs}}]}}}} = beam_lib:chunks(Bin, [attributes]),
        <<ExpectedVsn:128>> = Md5,
        [ExpectedVsn] = proplists:get_value(vsn, Attrs),
        case code:load_binary('{mod_name}', Path, Bin) of
            {{module, '{mod_name}'}} -> ok;
            LoadErr ->
                io:format("LOAD_ERR: ~p~nDISASM: ~p~n", [LoadErr, Disasm]),
                timer:sleep(50),
                error({{load_failed, LoadErr}})
        end,
        {erl_expr},
        io:format("PASS~n"),
        init:stop().
        "#
    );

    let output = Command::new(erl_bin())
        .env("ERL_CRASH_DUMP", "/dev/null")
        .args(["-noshell", "-eval", &eval])
        .output()
        .expect("spawn erl");

    let _ = std::fs::remove_dir_all(&dir);

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success() && stdout.contains("PASS"),
        "OTP 29 verification failed for module `{mod_name}`!\nstatus: {:?}\nstdout:\n{stdout}\nstderr:\n{stderr}",
        output.status
    );
}

#[test]
fn otp29_arithmetic_bifs_and_module_info() {
    let mut m = BeamModuleBuilder::new("tsb_arith_test").with_source_file("src/arith.ts");

    // add(A, B) -> A + B
    {
        let mut f = m.begin_function_at_line("add", 2, true, 1);
        f.line(2)
            .gc_bif2(0, 2, "+", Operand::X(0), Operand::X(1), Reg::X(0))
            .ret();
        f.finish();
    }

    // self_pid() -> self()
    {
        let mut f = m.begin_function_at_line("self_pid", 0, true, 5);
        f.bif0("self", Reg::X(0)).ret();
        f.finish();
    }

    // abs_diff(A, B) -> abs(A - B)
    {
        let mut f = m.begin_function_at_line("abs_diff", 2, true, 8);
        f.gc_bif2(0, 2, "-", Operand::X(0), Operand::X(1), Reg::X(0))
            .gc_bif1(0, 1, "abs", Operand::X(0), Reg::X(0))
            .ret();
        f.finish();
    }

    let beam = m.build().expect("build beam");
    verify_and_run_in_otp(
        "tsb_arith_test",
        &beam,
        r#"
        42 = tsb_arith_test:add(19, 23),
        -5 = tsb_arith_test:add(-10, 5),
        true = is_pid(tsb_arith_test:self_pid()),
        true = (tsb_arith_test:self_pid() =:= self()),
        17 = tsb_arith_test:abs_diff(3, 20),
        17 = tsb_arith_test:abs_diff(20, 3),
        tsb_arith_test = tsb_arith_test:module_info(module),
        Exports = tsb_arith_test:module_info(exports),
        true = lists:member({add, 2}, Exports)
        "#,
    );
}

#[test]
fn otp29_recursion_yregs_and_call_ext() {
    let mut m = BeamModuleBuilder::new("tsb_rec_test").with_source_file("src/rec.ts");

    // Pre-declare factorial/1 so it can call itself.
    let fact_decl = m.declare_function("fact", 1, true);
    {
        let mut f = m.define_function_at_line(&fact_decl, 1);
        let l_rec = f.new_label();
        f.is_eq_exact(l_rec, Operand::X(0), Operand::int(0))
            .move_op(Operand::int(1), Reg::X(0))
            .ret()
            .label(l_rec)
            .allocate(2, 1)
            .init_yregs(&[1])
            .move_op(Operand::X(0), Reg::Y(0))
            .gc_bif2(0, 1, "-", Operand::X(0), Operand::int(1), Reg::X(0))
            .call(1, fact_decl.entry_label)
            .gc_bif2(0, 1, "*", Operand::Y(0), Operand::X(0), Reg::X(0))
            .deallocate(2)
            .ret();
        f.finish();
    }

    // rev_and_len(List) -> {length(List), lists:reverse(List)}
    {
        let mut f = m.begin_function_at_line("rev_and_len", 1, true, 12);
        f.allocate(1, 1)
            .move_op(Operand::X(0), Reg::Y(0))
            .call_ext("lists", "reverse", 1)
            .move_op(Operand::X(0), Reg::X(1))
            .gc_bif1(0, 2, "length", Operand::Y(0), Reg::X(0))
            .test_heap(3, 2)
            .put_tuple2(Reg::X(0), vec![Operand::X(0), Operand::X(1)])
            .deallocate(1)
            .ret();
        f.finish();
    }

    // tail_sum(N, Acc) -> N == 0 ? Acc : tail_sum(N - 1, Acc + N)
    let sum_decl = m.declare_function("tail_sum", 2, true);
    {
        let mut f = m.define_function(&sum_decl);
        let l_loop = f.new_label();
        f.is_eq_exact(l_loop, Operand::X(0), Operand::int(0))
            .move_op(Operand::X(1), Reg::X(0))
            .ret()
            .label(l_loop)
            .gc_bif2(0, 2, "+", Operand::X(1), Operand::X(0), Reg::X(1))
            .gc_bif2(0, 2, "-", Operand::X(0), Operand::int(1), Reg::X(0))
            .call_only(2, sum_decl.entry_label);
        f.finish();
    }

    let beam = m.build().expect("build beam");
    verify_and_run_in_otp(
        "tsb_rec_test",
        &beam,
        r#"
        1 = tsb_rec_test:fact(0),
        120 = tsb_rec_test:fact(5),
        3628800 = tsb_rec_test:fact(10),
        {3, [c, b, a]} = tsb_rec_test:rev_and_len([a, b, c]),
        5050 = tsb_rec_test:tail_sum(100, 0)
        "#,
    );
}

#[test]
fn otp29_tuples_lists_maps_and_select_val() {
    let mut m = BeamModuleBuilder::new("tsb_data_test").with_source_file("src/data.ts");

    // make_pair_list(A, B) -> [{tag, A, B}, B | A]
    {
        let mut f = m.begin_function("make_pair_list", 2, true);
        // Tuple of 3 = 4 words, 2 cons cells = 4 words => 8 words total
        f.test_heap(8, 2)
            .put_tuple2(Reg::X(2), vec![Operand::atom("tag"), Operand::X(0), Operand::X(1)])
            .put_list(Operand::X(1), Operand::X(0), Reg::X(0))
            .put_list(Operand::X(2), Operand::X(0), Reg::X(0))
            .ret();
        f.finish();
    }

    // unwrap_tag({tag, V}) -> {ok, V}; unwrap_tag(_) -> error
    {
        let mut f = m.begin_function("unwrap_tag", 1, true);
        let l_err = f.new_label();
        f.is_tagged_tuple(l_err, Operand::X(0), 2, "tag")
            .get_tuple_element(Operand::X(0), 1, Reg::X(1))
            .test_heap(3, 2)
            .put_tuple2(Reg::X(0), vec![Operand::atom("ok"), Operand::X(1)])
            .ret()
            .label(l_err)
            .move_op(Operand::atom("error"), Reg::X(0))
            .ret();
        f.finish();
    }

    // classify(1) -> one; classify(2) -> two; classify(3) -> three; classify(_) -> other
    {
        let mut f = m.begin_function("classify", 1, true);
        let l1 = f.new_label();
        let l2 = f.new_label();
        let l3 = f.new_label();
        let l_def = f.new_label();
        f.select_val(
            Operand::X(0),
            l_def,
            vec![
                (Operand::int(1), l1),
                (Operand::int(2), l2),
                (Operand::int(3), l3),
            ],
        )
        .label(l1)
        .move_op(Operand::atom("one"), Reg::X(0))
        .ret()
        .label(l2)
        .move_op(Operand::atom("two"), Reg::X(0))
        .ret()
        .label(l3)
        .move_op(Operand::atom("three"), Reg::X(0))
        .ret()
        .label(l_def)
        .move_op(Operand::atom("other"), Reg::X(0))
        .ret();
        f.finish();
    }

    // map_roundtrip(K, V) -> M = #{K => V, fixed => 99}, #{fixed := F} = M, {F, M}
    {
        let mut f = m.begin_function("map_roundtrip", 2, true);
        let l_fail = f.new_label();
        f.put_map_assoc(
            0,
            Operand::Literal(EtfTerm::Map(vec![])),
            Reg::X(2),
            2,
            vec![(Operand::atom("fixed"), Operand::int(99))],
        )
        .put_map_assoc(
            0,
            Operand::X(2),
            Reg::X(2),
            3,
            vec![(Operand::X(0), Operand::X(1))],
        )
        .get_map_elements(l_fail, Operand::X(2), vec![(Operand::atom("fixed"), Reg::X(0))])
        .test_heap(3, 3)
        .put_tuple2(Reg::X(0), vec![Operand::X(0), Operand::X(2)])
        .ret()
        .label(l_fail)
        .move_op(Operand::atom("missing"), Reg::X(0))
        .ret();
        f.finish();
    }

    let beam = m.build().expect("build beam");
    verify_and_run_in_otp(
        "tsb_data_test",
        &beam,
        r#"
        [{tag, 1, 2}, 2 | 1] = tsb_data_test:make_pair_list(1, 2),
        {ok, 77} = tsb_data_test:unwrap_tag({tag, 77}),
        error = tsb_data_test:unwrap_tag({other, 77}),
        error = tsb_data_test:unwrap_tag(not_a_tuple),
        one = tsb_data_test:classify(1),
        two = tsb_data_test:classify(2),
        three = tsb_data_test:classify(3),
        other = tsb_data_test:classify(42),
        {99, #{hello := world, fixed := 99}} = tsb_data_test:map_roundtrip(hello, world)
        "#,
    );
}

#[test]
fn otp29_closures_make_fun3_and_call_fun2() {
    let mut m = BeamModuleBuilder::new("tsb_closure_test").with_source_file("src/closures.ts");

    // Pre-declare the local implementation function matching sunbeam's ABI:
    // '__fn_0'(This, ArgsList, EnvTuple) -> {This, ArgsList, EnvTuple}
    // Total arity = 3, num_free = 1 => produces a 2-arity BEAM closure fun(This, ArgsList)!
    let fn0 = m.declare_function("__fn_0", 3, false);

    // make_js_closure(EnvTuple) -> fun(This, ArgsList)
    {
        let mut f = m.begin_function("make_js_closure", 1, true);
        f.test_heap_alloc(vec![AllocItem::Words(1), AllocItem::Funs(1)], 1)
            .make_fun3(fn0.entry_label, Reg::X(0), vec![Operand::X(0)])
            .ret();
        f.finish();
    }

    // invoke_via_call_fun2(Fn2, This, Args) -> Fn2(This, Args)
    {
        let mut f = m.begin_function("invoke_via_call_fun2", 3, true);
        f.allocate(1, 3)
            .move_op(Operand::X(0), Reg::Y(0))
            .move_op(Operand::X(1), Reg::X(0))
            .move_op(Operand::X(2), Reg::X(1))
            .call_fun2(CallFunTag::Unsafe, 2, Reg::Y(0))
            .deallocate(1)
            .ret();
        f.finish();
    }

    // invoke_via_call_fun(Fn2, This, Args) -> Fn2(This, Args)
    {
        let mut f = m.begin_function("invoke_via_call_fun", 3, true);
        f.allocate(0, 3)
            // call_fun(2) expects arg0 in x0, arg1 in x1, fun in x2
            .move_op(Operand::X(0), Reg::X(3))
            .move_op(Operand::X(1), Reg::X(0))
            .move_op(Operand::X(2), Reg::X(1))
            .move_op(Operand::X(3), Reg::X(2))
            .call_fun(2)
            .deallocate(0)
            .ret();
        f.finish();
    }

    // Define '__fn_0'/3 AFTER make_fun3 to prove forward FunT resolution!
    {
        let mut f = m.define_function(&fn0);
        f.test_heap(4, 3)
            .put_tuple2(Reg::X(0), vec![Operand::X(0), Operand::X(1), Operand::X(2)])
            .ret();
        f.finish();
    }

    let beam = m.build().expect("build beam");
    verify_and_run_in_otp(
        "tsb_closure_test",
        &beam,
        r#"
        F = tsb_closure_test:make_js_closure({captured, 42}),
        true = is_function(F, 2),
        {this_val, [1, 2], {captured, 42}} = F(this_val, [1, 2]),
        {this_val, [3, 4], {captured, 42}} = tsb_closure_test:invoke_via_call_fun2(F, this_val, [3, 4]),
        {this_val, [5, 6], {captured, 42}} = tsb_closure_test:invoke_via_call_fun(F, this_val, [5, 6])
        "#,
    );
}

#[test]
fn otp29_try_catch_and_stacktrace_lines() {
    let mut m = BeamModuleBuilder::new("tsb_try_test").with_source_file("src/try_demo.ts");

    // safe_call(Fn0) -> try Fn0() of V -> {ok, V} catch Class:Reason:Stack -> {caught, Class, Reason, Stack} end
    {
        let mut f = m.begin_function_at_line("safe_call", 1, true, 10);
        let l_catch = f.new_label();
        f.allocate(2, 1)
            .init_yregs(&[0])
            .try_begin(1, l_catch)
            .line(12)
            .call_fun(0)
            .try_end(1)
            .test_heap(3, 1)
            .put_tuple2(Reg::X(0), vec![Operand::atom("ok"), Operand::X(0)])
            .deallocate(2)
            .ret()
            .label(l_catch)
            .try_case(1)
            .move_op(Operand::X(0), Reg::Y(0))
            .move_op(Operand::X(1), Reg::Y(1))
            .move_op(Operand::X(2), Reg::X(0))
            .build_stacktrace()
            .test_heap(5, 1)
            .put_tuple2(
                Reg::X(0),
                vec![
                    Operand::atom("caught"),
                    Operand::Y(0),
                    Operand::Y(1),
                    Operand::X(0),
                ],
            )
            .deallocate(2)
            .ret();
        f.finish();
    }

    // boom() -> erlang:error(kaboom) at line 42 in "src/try_demo.ts"
    {
        let mut f = m.begin_function_at_line("boom", 0, true, 40);
        f.line(42)
            .move_op(Operand::atom("kaboom"), Reg::X(0))
            .call_ext_only("erlang", "error", 1);
        f.finish();
    }

    let beam = m.build().expect("build beam");
    verify_and_run_in_otp(
        "tsb_try_test",
        &beam,
        r#"
        {ok, 123} = tsb_try_test:safe_call(fun() -> 123 end),
        {caught, throw, {ts_throw, <<"oops">>}, _} =
            tsb_try_test:safe_call(fun() -> throw({ts_throw, <<"oops">>}) end),
        {caught, error, kaboom, Stack} =
            tsb_try_test:safe_call(fun() -> tsb_try_test:boom() end),
        [{tsb_try_test, boom, 0, Loc} | _] = Stack,
        "src/try_demo.ts" = proplists:get_value(file, Loc),
        42 = proplists:get_value(line, Loc)
        "#,
    );
}

#[test]
fn otp29_literals_compressed_and_uncompressed() {
    for compress in [true, false] {
        let mod_name = if compress {
            "tsb_lit_zlib_test"
        } else {
            "tsb_lit_raw_test"
        };
        let mut m = BeamModuleBuilder::new(mod_name)
            .with_source_file("src/literals.ts")
            .with_compress_literals(compress);

        let big_pos = EtfTerm::bigint_from_str("123456789012345678901234567890").unwrap();
        let big_neg = EtfTerm::bigint_from_str("-987654321098765432109876543210").unwrap();

        let complex_lit = EtfTerm::Tuple(vec![
            EtfTerm::utf8_binary("héllo 🚀"),
            EtfTerm::Float(3.14159),
            EtfTerm::Float(0.0),
            EtfTerm::Float(-0.0),
            big_pos,
            big_neg,
            EtfTerm::List(vec![
                EtfTerm::Integer(1),
                EtfTerm::Integer(2),
                EtfTerm::Integer(3),
            ]),
            EtfTerm::Map(vec![
                (EtfTerm::utf8_binary("key"), EtfTerm::Atom("val".into())),
                (EtfTerm::Atom("num".into()), EtfTerm::Integer(-99999)),
            ]),
        ]);

        {
            let mut f = m.begin_function("get_all", 0, true);
            f.move_op(Operand::Literal(complex_lit), Reg::X(0)).ret();
            f.finish();
        }

        // Also test separate +0.0 vs -0.0 literal deduplication!
        {
            let mut f = m.begin_function("zeros", 0, true);
            f.test_heap(3, 0)
                .put_tuple2(Reg::X(0), vec![Operand::float(0.0), Operand::float(-0.0)])
                .ret();
            f.finish();
        }

        let beam = m.build().expect("build beam");
        verify_and_run_in_otp(
            mod_name,
            &beam,
            &format!(
                r#"
                {{Str, F, Pz, Nz, BigP, BigN, Lst, Map}} = '{mod_name}':get_all(),
                <<"héllo 🚀"/utf8>> = Str,
                true = abs(F - 3.14159) < 1.0e-9,
                <<0:1, _:63>> = <<Pz/float>>,
                <<1:1, _:63>> = <<Nz/float>>,
                123456789012345678901234567890 = BigP,
                -987654321098765432109876543210 = BigN,
                [1, 2, 3] = Lst,
                val = maps:get(<<"key">>, Map),
                -99999 = maps:get(num, Map),
                {{Z1, Z2}} = '{mod_name}':zeros(),
                <<0:1, _:63>> = <<Z1/float>>,
                <<1:1, _:63>> = <<Z2/float>>
                "#
            ),
        );
    }
}

#[test]
fn otp29_sunbeam_dollar_module_atom_name() {
    let mod_name = "sunbeam$mod$src_utils_math_ts_3a9f1c2e";
    let mut m = BeamModuleBuilder::new(mod_name).with_source_file("src/utils/math.ts");
    {
        let mut f = m.begin_function("__sunbeam_init", 0, true);
        f.move_op(Operand::atom("ok"), Reg::X(0)).ret();
        f.finish();
    }
    let beam = m.build().expect("build beam");
    verify_and_run_in_otp(
        mod_name,
        &beam,
        &format!("ok = '{mod_name}':'__sunbeam_init'()"),
    );
}

#[test]
fn otp29_compact_encoding_matches_beam_asm_byte_for_byte() {
    let cases: &[i128] = &[
        0,
        1,
        15,
        16,
        127,
        128,
        255,
        256,
        2047,
        2048,
        32767,
        32768,
        65535,
        65536,
        i32::MAX as i128,
        i32::MIN as i128,
        i64::MAX as i128,
        i64::MIN as i128,
        (i64::MAX as i128) + 1,
        (i64::MIN as i128) - 1,
        -1,
        -15,
        -16,
        -128,
        -129,
        -32768,
        -32769,
        -65536,
        -1000000,
    ];

    let mut checks = Vec::new();
    for &n in cases {
        let mut encoded = Vec::new();
        encode_signed_i128(TAG_I, n, &mut encoded);
        let bytes_erl: Vec<String> = encoded.iter().map(|b| b.to_string()).collect();
        checks.push(format!(
            "Expected_{idx} = <<{bytes}>>, Got_{idx} = iolist_to_binary([beam_asm:encode(1, {n})]), case Got_{idx} =:= Expected_{idx} of true -> ok; false -> error({{mismatch, {n}, Expected_{idx}, Got_{idx}}}) end",
            idx = checks.len(),
            bytes = bytes_erl.join(","),
        ));
    }

    let eval = format!("{}, io:format(\"PASS~n\"), init:stop().", checks.join(", "));
    let output = Command::new(erl_bin())
        .env("ERL_CRASH_DUMP", "/dev/null")
        .args(["-noshell", "-eval", &eval])
        .output()
        .expect("spawn erl");

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success() && stdout.contains("PASS"),
        "compact encoding mismatch!\nstdout:\n{stdout}\nstderr:\n{stderr}"
    );
}

#[test]
fn otp29_list_deconstruction_swap_trim_and_catch() {
    let mut m = BeamModuleBuilder::new("tsb_misc_test").with_source_file("src/misc.ts");

    // sum_list([]) -> 0; sum_list([H|T]) -> H + sum_list(T)
    let sum_list = m.declare_function("sum_list", 1, true);
    {
        let mut f = m.define_function(&sum_list);
        let l_nil = f.new_label();
        let l_bad = f.new_label();
        f.is_nonempty_list(l_nil, Operand::X(0))
            .allocate(2, 1)
            .get_list(Operand::X(0), Reg::Y(0), Reg::X(0))
            .move_op(Operand::int(0), Reg::Y(1))
            .trim(0, 2)
            .call(1, sum_list.entry_label)
            .gc_bif2(0, 1, "+", Operand::Y(0), Operand::X(0), Reg::X(0))
            .deallocate(2)
            .ret()
            .label(l_nil)
            .is_nil(l_bad, Operand::X(0))
            .move_op(Operand::int(0), Reg::X(0))
            .ret()
            .label(l_bad)
            .badmatch(Operand::X(0));
        f.finish();
    }

    // swap_pair(A, B) -> {B, A}
    {
        let mut f = m.begin_function("swap_pair", 2, true);
        f.swap(Reg::X(0), Reg::X(1))
            .test_heap(3, 2)
            .put_tuple2(Reg::X(0), vec![Operand::X(0), Operand::X(1)])
            .ret();
        f.finish();
    }

    // catch_wrap(Fn0) -> catch Fn0()
    {
        let mut f = m.begin_function("catch_wrap", 1, true);
        let l_end = f.new_label();
        f.allocate(1, 1)
            .catch_begin(0, l_end)
            .call_fun(0)
            .label(l_end)
            .catch_end(0)
            .deallocate(1)
            .ret();
        f.finish();
    }

    // head_tail([H|T]) -> {H, T} using get_hd + get_tl
    {
        let mut f = m.begin_function("head_tail", 1, true);
        let l_fail = f.new_label();
        f.is_nonempty_list(l_fail, Operand::X(0))
            .get_hd(Operand::X(0), Reg::X(1))
            .get_tl(Operand::X(0), Reg::X(2))
            .test_heap(3, 3)
            .put_tuple2(Reg::X(0), vec![Operand::X(1), Operand::X(2)])
            .ret()
            .label(l_fail)
            .move_op(Operand::atom("not_list"), Reg::X(0))
            .ret();
        f.finish();
    }

    // multi-file line numbers
    {
        let mut f = m.begin_function("multi_file_boom", 0, true);
        f.line_in_file("src/other.ts", 99)
            .move_op(Operand::atom("other_err"), Reg::X(0))
            .call_ext_only("erlang", "error", 1);
        f.finish();
    }

    let beam = m.build().expect("build beam");
    verify_and_run_in_otp(
        "tsb_misc_test",
        &beam,
        r#"
        15 = tsb_misc_test:sum_list([1, 2, 3, 4, 5]),
        0 = tsb_misc_test:sum_list([]),
        {b, a} = tsb_misc_test:swap_pair(a, b),
        99 = tsb_misc_test:catch_wrap(fun() -> 99 end),
        thrown_val = tsb_misc_test:catch_wrap(fun() -> throw(thrown_val) end),
        {'EXIT', {boom, _}} = tsb_misc_test:catch_wrap(fun() -> error(boom) end),
        {10, [20, 30]} = tsb_misc_test:head_tail([10, 20, 30]),
        not_list = tsb_misc_test:head_tail([]),
        try tsb_misc_test:multi_file_boom() of
            _ -> error(should_have_failed)
        catch
            error:other_err:Stk ->
                [{tsb_misc_test, multi_file_boom, 0, Loc} | _] = Stk,
                "src/other.ts" = proplists:get_value(file, Loc),
                99 = proplists:get_value(line, Loc)
        end
        "#,
    );
}

#[test]
fn builder_error_checks() {
    // Duplicate function error
    let mut m = BeamModuleBuilder::new("dup_mod");
    {
        let mut f = m.begin_function("foo", 0, true);
        f.move_op(Operand::int(1), Reg::X(0)).ret();
        f.finish();
    }
    {
        let mut f = m.begin_function("foo", 0, true);
        f.move_op(Operand::int(2), Reg::X(0)).ret();
        f.finish();
    }
    assert!(m.build().is_err());

    // Unknown lambda target error
    let mut m2 = BeamModuleBuilder::new("bad_lam");
    {
        let mut f = m2.begin_function("mk", 0, true);
        f.test_heap_alloc(vec![AllocItem::Funs(1)], 0)
            .make_fun3(999, Reg::X(0), vec![])
            .ret();
        f.finish();
    }
    assert!(m2.build().is_err());
}
