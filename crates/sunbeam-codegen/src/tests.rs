//! Comprehensive unit & OTP 29 `beam_validator` / execution tests for `sunbeam-codegen`.

use std::path::PathBuf;
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};

use sunbeam_ir::*;

use crate::compile_module;

static TEST_COUNTER: AtomicU64 = AtomicU64::new(0);

fn temp_dir(prefix: &str) -> PathBuf {
    let n = TEST_COUNTER.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "sunbeam_codegen_test_{prefix}_{}_{n}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn find_erl() -> PathBuf {
    if let Ok(path_var) = std::env::var("PATH") {
        for d in std::env::split_paths(&path_var) {
            let c = d.join("erl");
            if c.is_file() {
                return c;
            }
        }
    }
    PathBuf::from("/home/harry/.local/bin/erl")
}

fn find_erlc() -> PathBuf {
    if let Ok(path_var) = std::env::var("PATH") {
        for d in std::env::split_paths(&path_var) {
            let c = d.join("erlc");
            if c.is_file() {
                return c;
            }
        }
    }
    PathBuf::from("/home/harry/.local/bin/erlc")
}

/// Assert `bytes` is a genuine OTP 29 `.beam` file that passes BOTH `beam_disasm:file/1`
/// and `code:load_binary/3` (OTP 29 `beam_validator`!).
fn assert_valid_otp29_beam(mod_atom: &str, bytes: &[u8]) {
    assert!(bytes.len() > 16, "beam binary too small");
    assert_eq!(&bytes[0..4], b"FOR1", "missing FOR1 magic");
    assert_eq!(&bytes[8..12], b"BEAM", "missing BEAM magic");

    let dir = temp_dir("validate");
    let beam_path = dir.join(format!("{mod_atom}.beam"));
    std::fs::write(&beam_path, bytes).unwrap();

    let eval_code = r#"
[ModStr, BeamPath] = init:get_plain_arguments(),
Mod = list_to_atom(ModStr),
{beam_file, Mod, Exports, _, _, _} = beam_disasm:file(BeamPath),
ExpPairs = [{F, A} || {F, A, _} <- Exports],
true = lists:member({'__sunbeam_init', 0}, ExpPairs),
true = lists:member({'__sunbeam_exports', 0}, ExpPairs),
true = lists:member({'__sunbeam_main', 0}, ExpPairs),
true = lists:member({module_info, 0}, ExpPairs),
true = lists:member({module_info, 1}, ExpPairs),
{ok, Bin} = file:read_file(BeamPath),
case code:load_binary(Mod, BeamPath, Bin) of
    {module, Mod} ->
        io:format("VALID_OK~n"),
        halt(0);
    Err ->
        io:format(standard_error, "LOAD_FAILED: ~p~n", [Err]),
        halt(1)
end.
"#;

    let out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-eval")
        .arg(eval_code)
        .arg("-extra")
        .arg(mod_atom)
        .arg(&beam_path)
        .output()
        .expect("run erl");

    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    let _ = std::fs::remove_dir_all(&dir);

    assert!(
        out.status.success() && stdout.contains("VALID_OK"),
        "OTP 29 beam validation failed for `{mod_atom}`!\nstdout: {stdout}\nstderr: {stderr}"
    );
}

fn empty_fn(id: u32, beam_name: &str, kind: FunctionKind) -> IrFunction {
    IrFunction {
        id: FuncId(id),
        beam_name: beam_name.to_string(),
        js_name: beam_name.to_string(),
        arity: 0,
        kind,
        is_strict: true,
        params: vec![],
        locals: vec![],
        captures: vec![],
        uses_arguments: false,
        uses_this: false,
        body: vec![],
        span: SpanInfo::new(1, 1),
    }
}

fn e(kind: IrExprKind) -> IrExpr {
    IrExpr::new(kind, SpanInfo::new(1, 1))
}

fn s(kind: IrStmtKind) -> IrStmt {
    IrStmt::new(kind, SpanInfo::new(1, 1))
}

#[test]
fn test_literals_and_exports_validate_otp29() {
    let mod_atom = module_atom_name("test/literals.ts");
    let mut init = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    init.locals = vec![
        IrLocal {
            id: LocalId(0),
            name: "a".into(),
            is_cell: false,
        },
        IrLocal {
            id: LocalId(1),
            name: "b".into(),
            is_cell: true,
        },
    ];
    init.body = vec![
        s(IrStmtKind::VarDecl {
            local: LocalId(0),
            init: Some(e(IrExprKind::Int(42))),
            is_cell: false,
        }),
        s(IrStmtKind::VarDecl {
            local: LocalId(1),
            init: Some(e(IrExprKind::String("hello beam".into()))),
            is_cell: true,
        }),
        s(IrStmtKind::ExportNamed {
            name: "num".into(),
            value: e(IrExprKind::Float(3.14)),
        }),
        s(IrStmtKind::ExportNamed {
            name: "nan".into(),
            value: e(IrExprKind::Float(f64::NAN)),
        }),
        s(IrStmtKind::ExportNamed {
            name: "inf".into(),
            value: e(IrExprKind::Float(f64::INFINITY)),
        }),
        s(IrStmtKind::ExportNamed {
            name: "ninf".into(),
            value: e(IrExprKind::Float(f64::NEG_INFINITY)),
        }),
        s(IrStmtKind::ExportNamed {
            name: "big".into(),
            value: e(IrExprKind::BigInt("123456789012345678901234567890".into())),
        }),
        s(IrStmtKind::ExportNamed {
            name: "re".into(),
            value: e(IrExprKind::RegExp {
                pattern: "^[a-z]+$".into(),
                flags: "gi".into(),
            }),
        }),
        s(IrStmtKind::ExportDefault {
            value: e(IrExprKind::CellLocal(LocalId(1))),
        }),
    ];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "test/literals.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init],
    };

    let bytes = compile_module(&module).expect("compile_module");
    assert_valid_otp29_beam(&mod_atom, &bytes);
}

#[test]
fn test_closures_and_mutable_cells_validate_otp29() {
    let mod_atom = module_atom_name("test/closures.ts");

    // fn 0: init -> allocates mutable cell `count = 0`, builds closure fn 1 capturing it
    let mut init = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    init.locals = vec![
        IrLocal {
            id: LocalId(0),
            name: "count".into(),
            is_cell: true,
        },
        IrLocal {
            id: LocalId(1),
            name: "inc".into(),
            is_cell: false,
        },
    ];
    init.body = vec![
        s(IrStmtKind::VarDecl {
            local: LocalId(0),
            init: Some(e(IrExprKind::Int(0))),
            is_cell: true,
        }),
        s(IrStmtKind::VarDecl {
            local: LocalId(1),
            init: Some(e(IrExprKind::MakeClosure {
                func_id: FuncId(1),
                captures: vec![CaptureSource::ParentLocal(LocalId(0)), CaptureSource::ParentThis],
            })),
            is_cell: false,
        }),
        s(IrStmtKind::ExportNamed {
            name: "inc".into(),
            value: e(IrExprKind::Local(LocalId(1))),
        }),
    ];

    // fn 1: arrow closure capturing `count` (cell) and `this`, taking `(step = 1, ...rest)`
    let mut inc = empty_fn(1, "__fn_1_inc", FunctionKind::Arrow);
    inc.js_name = "inc".into();
    inc.arity = 1;
    inc.captures = vec![
        IrCapture {
            id: CaptureId(0),
            name: "count".into(),
            source: CaptureSource::ParentLocal(LocalId(0)),
            is_cell: true,
        },
        IrCapture {
            id: CaptureId(1),
            name: "this".into(),
            source: CaptureSource::ParentThis,
            is_cell: false,
        },
    ];
    inc.locals = vec![
        IrLocal {
            id: LocalId(0),
            name: "step".into(),
            is_cell: false,
        },
        IrLocal {
            id: LocalId(1),
            name: "rest".into(),
            is_cell: false,
        },
    ];
    inc.params = vec![
        IrParam {
            local: LocalId(0),
            name: "step".into(),
            is_cell: false,
            is_rest: false,
            default: Some(e(IrExprKind::Int(1))),
        },
        IrParam {
            local: LocalId(1),
            name: "rest".into(),
            is_cell: false,
            is_rest: true,
            default: None,
        },
    ];
    inc.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::CompoundAssign {
        op: BinaryOp::Add,
        target: IrAssignTarget::CellCapture(CaptureId(0)),
        value: Box::new(e(IrExprKind::Local(LocalId(0)))),
    }))))];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "test/closures.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init, inc],
    };

    let bytes = compile_module(&module).expect("compile closures");
    assert_valid_otp29_beam(&mod_atom, &bytes);
}

#[test]
fn test_all_control_flow_and_try_catch_finally_validate_otp29() {
    let mod_atom = module_atom_name("test/control_flow.ts");

    let mut init = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    init.locals = vec![
        IrLocal { id: LocalId(0), name: "i".into(), is_cell: false },
        IrLocal { id: LocalId(1), name: "sum".into(), is_cell: false },
        IrLocal { id: LocalId(2), name: "err".into(), is_cell: false },
        IrLocal { id: LocalId(3), name: "k".into(), is_cell: false },
    ];
    init.body = vec![
        // Labeled outer while + inner for with labeled break & continue
        s(IrStmtKind::Labeled {
            label: "outer".into(),
            body: Box::new(s(IrStmtKind::While {
                label: None,
                cond: e(IrExprKind::Binary {
                    op: BinaryOp::Lt,
                    left: Box::new(e(IrExprKind::Local(LocalId(0)))),
                    right: Box::new(e(IrExprKind::Int(5))),
                }),
                body: vec![
                    s(IrStmtKind::For {
                        label: None,
                        init: vec![],
                        cond: Some(e(IrExprKind::Bool(true))),
                        update: Some(e(IrExprKind::Update {
                            op: UpdateOp::Increment,
                            prefix: false,
                            target: IrAssignTarget::Local(LocalId(0)),
                        })),
                        body: vec![
                            s(IrStmtKind::If {
                                cond: e(IrExprKind::Binary {
                                    op: BinaryOp::StrictEq,
                                    left: Box::new(e(IrExprKind::Local(LocalId(0)))),
                                    right: Box::new(e(IrExprKind::Int(3))),
                                }),
                                then_branch: vec![s(IrStmtKind::Break(Some("outer".into())))],
                                else_branch: vec![s(IrStmtKind::Continue(Some("outer".into())))],
                            }),
                        ],
                    }),
                ],
            })),
        }),
        // Do-While
        s(IrStmtKind::DoWhile {
            label: None,
            body: vec![s(IrStmtKind::Expr(e(IrExprKind::Update {
                op: UpdateOp::Increment,
                prefix: true,
                target: IrAssignTarget::Local(LocalId(1)),
            })))],
            cond: e(IrExprKind::Bool(false)),
        }),
        // Switch with fallthrough & default
        s(IrStmtKind::Switch {
            label: None,
            discriminant: e(IrExprKind::Local(LocalId(1))),
            cases: vec![
                IrSwitchCase {
                    test: Some(e(IrExprKind::Int(1))),
                    consequent: vec![], // fallthrough!
                },
                IrSwitchCase {
                    test: Some(e(IrExprKind::Int(2))),
                    consequent: vec![s(IrStmtKind::Break(None))],
                },
                IrSwitchCase {
                    test: None,
                    consequent: vec![s(IrStmtKind::Expr(e(IrExprKind::Int(99))))],
                },
            ],
        }),
        // For-In & For-Of (including early break closing iterator)
        s(IrStmtKind::ForIn {
            label: None,
            target: IrAssignTarget::Local(LocalId(3)),
            object: e(IrExprKind::Object(vec![IrObjProp::KeyValue {
                key: e(IrExprKind::String("a".into())),
                value: e(IrExprKind::Int(1)),
            }])),
            body: vec![s(IrStmtKind::Empty)],
        }),
        s(IrStmtKind::ForOf {
            label: None,
            is_await: false,
            target: IrAssignTarget::Local(LocalId(3)),
            iterable: e(IrExprKind::Array(vec![
                IrArrayElem::Expr(e(IrExprKind::Int(1))),
                IrArrayElem::Spread(e(IrExprKind::Array(vec![]))),
                IrArrayElem::Hole,
            ])),
            body: vec![s(IrStmtKind::Break(None))],
        }),
        // Nested Try / Catch / Finally with throw, return, and break inside try!
        s(IrStmtKind::While {
            label: Some("loop_try".into()),
            cond: e(IrExprKind::Bool(true)),
            body: vec![s(IrStmtKind::Try {
                body: vec![
                    s(IrStmtKind::If {
                        cond: e(IrExprKind::Bool(true)),
                        then_branch: vec![s(IrStmtKind::Break(Some("loop_try".into())))],
                        else_branch: vec![s(IrStmtKind::Throw(e(IrExprKind::String("boom".into()))))],
                    }),
                    s(IrStmtKind::Return(Some(e(IrExprKind::Int(7))))),
                ],
                catch: Some(IrCatchClause {
                    binding: Some(LocalId(2)),
                    is_cell: false,
                    body: vec![s(IrStmtKind::Expr(e(IrExprKind::Local(LocalId(2)))))],
                }),
                finally: Some(vec![s(IrStmtKind::Expr(e(IrExprKind::String("cleanup".into()))))]),
            })],
        }),
    ];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "test/control_flow.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init],
    };

    let bytes = compile_module(&module).expect("compile control flow");
    assert_valid_otp29_beam(&mod_atom, &bytes);
}

#[test]
fn test_classes_optional_chaining_imports_async_gen_validate_otp29() {
    let mod_atom = module_atom_name("test/advanced.ts");

    let mut init = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    init.locals = vec![IrLocal {
        id: LocalId(0),
        name: "cls".into(),
        is_cell: false,
    }];
    init.body = vec![
        // Imports of all 5 categories
        s(IrStmtKind::Expr(e(IrExprKind::Import(
            ImportSource::NodeBuiltin {
                specifier: "fs".into(),
            },
        )))),
        s(IrStmtKind::Expr(e(IrExprKind::Import(
            ImportSource::SunbeamBuiltin("sunbeam/gen_server".into()),
        )))),
        s(IrStmtKind::Expr(e(IrExprKind::Import(
            ImportSource::OtpModule {
                module_atom: "lists".into(),
            },
        )))),
        s(IrStmtKind::Expr(e(IrExprKind::Import(
            ImportSource::ErlExtern {
                module_atom: "my_extern".into(),
                source_path: None,
            },
        )))),
        s(IrStmtKind::ExportAll {
            source: ImportSource::Relative {
                module_atom: module_atom_name("test/other.ts"),
                resolved_path: "test/other.ts".into(),
            },
        }),
        // Class with super, method, getter, setter, static_init
        s(IrStmtKind::VarDecl {
            local: LocalId(0),
            init: Some(e(IrExprKind::Class {
                name: "Dog".into(),
                super_class: Some(Box::new(e(IrExprKind::Global("Animal".into())))),
                ctor: FuncId(1),
                ctor_captures: vec![],
                members: vec![
                    IrClassMember {
                        key: e(IrExprKind::String("speak".into())),
                        kind: ClassMemberKind::Method,
                        is_static: false,
                        func: e(IrExprKind::MakeClosure {
                            func_id: FuncId(2),
                            captures: vec![],
                        }),
                    },
                    IrClassMember {
                        key: e(IrExprKind::String("kind".into())),
                        kind: ClassMemberKind::Getter,
                        is_static: true,
                        func: e(IrExprKind::MakeClosure {
                            func_id: FuncId(3),
                            captures: vec![],
                        }),
                    },
                ],
                static_init: Some(FuncId(3)),
                static_init_captures: vec![],
            })),
            is_cell: false,
        }),
        // Optional chaining + logical ops + ternary + tagged template + spread args
        s(IrStmtKind::Expr(e(IrExprKind::OptionalChain {
            base: Box::new(e(IrExprKind::Member {
                object: Box::new(e(IrExprKind::Local(LocalId(0)))),
                property: Box::new(e(IrExprKind::String("foo".into()))),
            })),
            chain: vec![
                IrOptionalOp::Call {
                    args: vec![
                        IrCallArg::Expr(e(IrExprKind::Int(1))),
                        IrCallArg::Spread(e(IrExprKind::Array(vec![]))),
                    ],
                    optional: true,
                },
                IrOptionalOp::Member {
                    property: e(IrExprKind::String("bar".into())),
                    optional: true,
                },
            ],
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::TaggedTemplate {
            tag: Box::new(e(IrExprKind::Global("tag".into()))),
            this_expr: None,
            cooked: vec![Some("hi ".into()), Some("!".into())],
            raw: vec!["hi ".into(), "!".into()],
            exprs: vec![e(IrExprKind::Int(42))],
        }))),
    ];

    let mut ctor = empty_fn(1, "__fn_1_ctor", FunctionKind::ClassConstructor);
    ctor.body = vec![
        s(IrStmtKind::Expr(e(IrExprKind::SuperCall {
            super_class: Box::new(e(IrExprKind::Global("Animal".into()))),
            args: vec![],
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::InitPrivate {
            object: Box::new(e(IrExprKind::This)),
            class_brand: "Dog#0".into(),
            field: "#age".into(),
            value: Box::new(e(IrExprKind::Int(3))),
        }))),
    ];

    let mut async_method = empty_fn(2, "__fn_2_speak", FunctionKind::Async);
    async_method.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Await(Box::new(
        e(IrExprKind::PrivateMember {
            object: Box::new(e(IrExprKind::This)),
            class_brand: "Dog#0".into(),
            field: "#age".into(),
        }),
    ))))))];

    let mut gen_fn = empty_fn(3, "__fn_3_gen", FunctionKind::Generator);
    gen_fn.body = vec![
        s(IrStmtKind::Expr(e(IrExprKind::Yield {
            value: Some(Box::new(e(IrExprKind::Int(10)))),
            delegate: false,
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::Yield {
            value: Some(Box::new(e(IrExprKind::Array(vec![])))),
            delegate: true,
        }))),
    ];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "test/advanced.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init, ctor, async_method, gen_fn],
    };

    let bytes = compile_module(&module).expect("compile advanced");
    assert_valid_otp29_beam(&mod_atom, &bytes);
}

#[test]
fn test_execute_compiled_closure_and_try_finally_on_otp29() {
    let dir = temp_dir("exec");

    // Minimal mock sunbeam_rt + sunbeam_js to execute our compiled `.beam` end-to-end on OTP 29!
    let mock_rt = r#"-module(sunbeam_rt).
-export([module_exports/1, module_object/1, finish_module/1, cjs_init/3, cjs_finish/1,
         cell_new/1, cell_get/1, cell_set/2, cell_pre_incr/2, cell_post_incr/2,
         make_fn/4, make_fn_direct/5, call/3, arg_at/2, rest_args/2, throw_js/1, catch_error/3, rethrow/3]).

ensure_ets() ->
    case ets:info(mock_heap) of
        undefined -> ets:new(mock_heap, [named_table, public]);
        _ -> ok
    end.

cjs_init(_Mod, _Path, _ReqMap) -> ensure_ets(), ok.
cjs_finish(Mod) -> finish_module(Mod).
module_exports(Mod) -> ensure_ets(), {exports, Mod}.
module_object(Mod) -> ensure_ets(), {module_obj, Mod}.
finish_module(Mod) ->
    ensure_ets(),
    maps:from_list([{K, V} || {{exp, M, K}, V} <- ets:tab2list(mock_heap), M =:= Mod]).

cell_new(V) ->
    ensure_ets(),
    Id = erlang:unique_integer([positive]),
    ets:insert(mock_heap, {{cell, Id}, V}),
    {ts_cell, Id}.

cell_get({ts_cell, Id}) ->
    [{_, V}] = ets:lookup(mock_heap, {cell, Id}),
    V.

cell_set({ts_cell, Id}, V) ->
    ets:insert(mock_heap, {{cell, Id}, V}),
    V.

cell_pre_incr({ts_cell, Id}, Delta) ->
    ets:update_counter(mock_heap, {cell, Id}, {2, Delta}).

cell_post_incr({ts_cell, Id}, Delta) ->
    ets:update_counter(mock_heap, {cell, Id}, {2, Delta}) - Delta.

make_fn(Fun2, _Name, _Arity, _Kind) -> {ts_fn, Fun2}.
make_fn_direct(Fun, Tag, _Name, _Arity, _Kind) -> {ts_fn_direct, Tag, Fun}.
call({ts_fn, Fun2}, This, Args) -> Fun2(This, Args);
call({ts_fn_direct, direct0, F}, _This, _Args) -> F();
call({ts_fn_direct, direct1, F}, _This, Args) -> F(arg_at(Args, 0));
call({ts_fn_direct, direct2, F}, _This, Args) -> F(arg_at(Args, 0), arg_at(Args, 1));
call({ts_fn_direct, direct3, F}, _This, Args) -> F(arg_at(Args, 0), arg_at(Args, 1), arg_at(Args, 2));
call({ts_fn_direct, direct_this0, F}, This, _Args) -> F(This);
call({ts_fn_direct, direct_this1, F}, This, Args) -> F(This, arg_at(Args, 0));
call({ts_fn_direct, direct_this2, F}, This, Args) -> F(This, arg_at(Args, 0), arg_at(Args, 1));
call({ts_fn_direct, direct_this3, F}, This, Args) -> F(This, arg_at(Args, 0), arg_at(Args, 1), arg_at(Args, 2)).

arg_at(Args, Idx) when Idx < length(Args) -> lists:nth(Idx + 1, Args);
arg_at(_, _) -> undefined.
rest_args(Args, Idx) when Idx < length(Args) -> lists:nthtail(Idx, Args);
rest_args(_, _) -> [].

throw_js(Val) -> erlang:throw({ts_throw, Val}).
catch_error(throw, {ts_throw, Val}, _Stack) -> Val;
catch_error(C, R, _Stack) -> {C, R}.
rethrow(C, R, S) -> erlang:raise(C, R, S).
"#;

    let mock_js = r#"-module(sunbeam_js).
-export([set_prop/3, add/2, sub/2, lt/2, to_bool/1, to_number/1]).

set_prop({exports, Mod}, Key, Val) ->
    ets:insert(mock_heap, {{exp, Mod, Key}, Val}),
    Val.

add(A, B) -> A + B.
sub(A, B) -> A - B.
lt(A, B) -> A < B.
to_bool(false) -> false;
to_bool(0) -> false;
to_bool(undefined) -> false;
to_bool(null) -> false;
to_bool(_) -> true.
to_number(N) when is_number(N) -> N.
"#;

    let rt_erl = dir.join("sunbeam_rt.erl");
    let js_erl = dir.join("sunbeam_js.erl");
    std::fs::write(&rt_erl, mock_rt).unwrap();
    std::fs::write(&js_erl, mock_js).unwrap();

    let erlc_status = Command::new(find_erlc())
        .arg("-o")
        .arg(&dir)
        .arg(&rt_erl)
        .arg(&js_erl)
        .status()
        .expect("erlc mock runtime");
    assert!(erlc_status.success());

    // Build a real IR module exporting:
    //   1. `makeCounter(start)`: returns closure `() => { count += 1; return count; }`
    //   2. `tryTest(shouldThrow)`: tests try/catch/finally updating a mutable cell `log`
    let mod_atom = module_atom_name("exec/counter_and_try.ts");

    // fn 0: init
    let mut init = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    init.body = vec![
        s(IrStmtKind::ExportNamed {
            name: "makeCounter".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(1),
                captures: vec![],
            }),
        }),
        s(IrStmtKind::ExportNamed {
            name: "tryFinallyRet".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(3),
                captures: vec![],
            }),
        }),
    ];

    // fn 1: makeCounter(start)
    let mut make_counter = empty_fn(1, "__fn_1_makeCounter", FunctionKind::Regular);
    make_counter.arity = 1;
    make_counter.locals = vec![IrLocal {
        id: LocalId(0),
        name: "count".into(),
        is_cell: true,
    }];
    make_counter.params = vec![IrParam {
        local: LocalId(0),
        name: "count".into(),
        is_cell: true,
        is_rest: false,
        default: Some(e(IrExprKind::Int(0))),
    }];
    make_counter.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::MakeClosure {
        func_id: FuncId(2),
        captures: vec![CaptureSource::ParentLocal(LocalId(0))],
    }))))];

    // fn 2: () => ++count
    let mut inc = empty_fn(2, "__fn_2_inc", FunctionKind::Arrow);
    inc.captures = vec![IrCapture {
        id: CaptureId(0),
        name: "count".into(),
        source: CaptureSource::ParentLocal(LocalId(0)),
        is_cell: true,
    }];
    inc.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Update {
        op: UpdateOp::Increment,
        prefix: true,
        target: IrAssignTarget::CellCapture(CaptureId(0)),
    }))))];

    // fn 3: tryFinallyRet(flag) {
    //   let x = 0;
    //   try {
    //     if (flag) { throw 100; }
    //     return 50;
    //   } catch (e) {
    //     x = e;
    //   } finally {
    //     x += 7;
    //   }
    //   return x;
    // }
    // When flag=true -> catches 100, finally adds 7 -> returns 107!
    // When flag=false -> returns 50 (finally runs x+=7, pending return 50 wins!) -> returns 50!
    let mut try_fn = empty_fn(3, "__fn_3_tryFinallyRet", FunctionKind::Regular);
    try_fn.arity = 1;
    try_fn.locals = vec![
        IrLocal { id: LocalId(0), name: "flag".into(), is_cell: false },
        IrLocal { id: LocalId(1), name: "x".into(), is_cell: false },
        IrLocal { id: LocalId(2), name: "e".into(), is_cell: false },
    ];
    try_fn.params = vec![IrParam {
        local: LocalId(0),
        name: "flag".into(),
        is_cell: false,
        is_rest: false,
        default: None,
    }];
    try_fn.body = vec![
        s(IrStmtKind::VarDecl {
            local: LocalId(1),
            init: Some(e(IrExprKind::Int(0))),
            is_cell: false,
        }),
        s(IrStmtKind::Try {
            body: vec![
                s(IrStmtKind::If {
                    cond: e(IrExprKind::Local(LocalId(0))),
                    then_branch: vec![s(IrStmtKind::Throw(e(IrExprKind::Int(100))))],
                    else_branch: vec![],
                }),
                s(IrStmtKind::Return(Some(e(IrExprKind::Int(50))))),
            ],
            catch: Some(IrCatchClause {
                binding: Some(LocalId(2)),
                is_cell: false,
                body: vec![s(IrStmtKind::Expr(e(IrExprKind::Assign {
                    target: IrAssignTarget::Local(LocalId(1)),
                    value: Box::new(e(IrExprKind::Local(LocalId(2)))),
                })))],
            }),
            finally: Some(vec![s(IrStmtKind::Expr(e(IrExprKind::CompoundAssign {
                op: BinaryOp::Add,
                target: IrAssignTarget::Local(LocalId(1)),
                value: Box::new(e(IrExprKind::Int(7))),
            })))]),
        }),
        s(IrStmtKind::Return(Some(e(IrExprKind::Local(LocalId(1)))))),
    ];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "exec/counter_and_try.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init, make_counter, inc, try_fn],
    };

    let beam_bytes = compile_module(&module).expect("compile exec module");
    std::fs::write(dir.join(format!("{mod_atom}.beam")), &beam_bytes).unwrap();

    let eval_code = format!(
        r#"
Exps = '{mod_atom}':'__sunbeam_init'(),
Mk = maps:get(<<"makeCounter">>, Exps),
C = sunbeam_rt:call(Mk, undefined, [10]),
11 = sunbeam_rt:call(C, undefined, []),
12 = sunbeam_rt:call(C, undefined, []),
13 = sunbeam_rt:call(C, undefined, []),
io:format("COUNTER_OK~n"),
TryFn = maps:get(<<"tryFinallyRet">>, Exps),
R1 = sunbeam_rt:call(TryFn, undefined, [true]),
io:format("TRY_TRUE=~p~n", [R1]),
107 = R1,
R2 = sunbeam_rt:call(TryFn, undefined, [false]),
io:format("TRY_FALSE=~p~n", [R2]),
50 = R2,
io:format("EXEC_OK~n"),
halt(0).
"#
    );

    let out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-pa")
        .arg(&dir)
        .arg("-eval")
        .arg(&eval_code)
        .output()
        .expect("run erl");

    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    let _ = std::fs::remove_dir_all(&dir);

    assert!(
        out.status.success() && stdout.contains("EXEC_OK"),
        "OTP 29 execution failed!\nstdout: {stdout}\nstderr: {stderr}"
    );
}

#[test]
fn test_cjs_require_map_large_json_and_formal_arity_validate_otp29() {
    let mod_atom = module_atom_name("node_modules/fake-express/index.js");

    // Generate a large >60KB JSON string (like mime-db/db.json) to prove JsonLiteral stays tiny & fast
    let mut big_json = String::from("{");
    for i in 0..1500 {
        if i > 0 {
            big_json.push(',');
        }
        big_json.push_str(&format!("\"application/x-type-{i}\":{{\"compressible\":true,\"extensions\":[\"e{i}\"]}}"));
    }
    big_json.push('}');
    assert!(big_json.len() > 60_000);

    let mut init = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    init.body = vec![
        s(IrStmtKind::Expr(e(IrExprKind::CjsFilename))),
        s(IrStmtKind::Expr(e(IrExprKind::CjsDirname))),
        s(IrStmtKind::Expr(e(IrExprKind::RequireFunction))),
        s(IrStmtKind::Expr(e(IrExprKind::Require(Box::new(e(
            IrExprKind::String("node:http".into()),
        )))))),
        s(IrStmtKind::Expr(e(IrExprKind::RequireResolve(Box::new(e(
            IrExprKind::String("./router".into()),
        )))))),
        s(IrStmtKind::ExportNamed {
            name: "db".into(),
            value: e(IrExprKind::JsonLiteral(big_json)),
        }),
        s(IrStmtKind::ExportNamed {
            name: "errHandler".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(1),
                captures: vec![],
            }),
        }),
    ];

    // 4-arg Express error middleware `(err, req, res, next)` with formal arity = 4
    let mut err_mw = empty_fn(1, "__fn_1_errHandler", FunctionKind::Regular);
    err_mw.js_name = "errHandler".into();
    err_mw.arity = 4;
    err_mw.locals = vec![
        IrLocal { id: LocalId(0), name: "err".into(), is_cell: false },
        IrLocal { id: LocalId(1), name: "req".into(), is_cell: false },
        IrLocal { id: LocalId(2), name: "res".into(), is_cell: false },
        IrLocal { id: LocalId(3), name: "next".into(), is_cell: false },
    ];
    err_mw.params = (0..4)
        .map(|i| IrParam {
            local: LocalId(i),
            name: format!("p{i}"),
            is_cell: false,
            is_rest: false,
            default: None,
        })
        .collect();
    err_mw.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Local(LocalId(0))))))];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "/tmp/node_modules/fake-express/index.js".into(),
        format: ModuleFormat::Cjs,
        is_strict: false,
        imports: vec![],
        require_map: vec![
            (
                "./router".into(),
                ImportSource::Relative {
                    module_atom: module_atom_name("node_modules/fake-express/router.js"),
                    resolved_path: "/tmp/node_modules/fake-express/router.js".into(),
                },
            ),
            (
                "node:http".into(),
                ImportSource::NodeBuiltin {
                    specifier: "http".into(),
                },
            ),
            (
                "sunbeam".into(),
                ImportSource::SunbeamBuiltin("sunbeam".into()),
            ),
            (
                "otp:lists".into(),
                ImportSource::OtpModule {
                    module_atom: "lists".into(),
                },
            ),
            (
                "./ext.erl".into(),
                ImportSource::ErlExtern {
                    module_atom: "ext".into(),
                    source_path: Some("/tmp/ext.erl".into()),
                },
            ),
        ],
        init_fn: FuncId(0),
        functions: vec![init, err_mw],
    };

    let bytes = compile_module(&module).expect("compile cjs + large json");
    // Compressed LitT keeps a >60KB JSON module compact (~5-15KB .beam)
    assert!(bytes.len() < 30_000, "expected compressed beam < 30KB, got {}", bytes.len());
    assert_valid_otp29_beam(&mod_atom, &bytes);
}

#[test]
fn test_atomic_cell_incr_emission_and_otp29_exec() {
    let dir = temp_dir("atomic_cell");
    let mod_atom = module_atom_name("exec/atomic_cell.ts");

    // fn 0: init -> exports `makeOps` and `localCellOps`
    let mut init = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    init.body = vec![
        s(IrStmtKind::ExportNamed {
            name: "makeOps".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(1),
                captures: vec![],
            }),
        }),
        s(IrStmtKind::ExportNamed {
            name: "localCellOps".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(6),
                captures: vec![],
            }),
        }),
    ];

    // fn 1: makeOps(start) -> returns [preInc, postInc, postDec, sub3, add5]
    let mut make_ops = empty_fn(1, "__fn_1_makeOps", FunctionKind::Regular);
    make_ops.arity = 1;
    make_ops.locals = vec![IrLocal {
        id: LocalId(0),
        name: "n".into(),
        is_cell: true,
    }];
    make_ops.params = vec![IrParam {
        local: LocalId(0),
        name: "n".into(),
        is_cell: true,
        is_rest: false,
        default: None,
    }];
    make_ops.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Array(vec![
        IrArrayElem::Expr(e(IrExprKind::MakeClosure {
            func_id: FuncId(2),
            captures: vec![CaptureSource::ParentLocal(LocalId(0))],
        })),
        IrArrayElem::Expr(e(IrExprKind::MakeClosure {
            func_id: FuncId(3),
            captures: vec![CaptureSource::ParentLocal(LocalId(0))],
        })),
        IrArrayElem::Expr(e(IrExprKind::MakeClosure {
            func_id: FuncId(4),
            captures: vec![CaptureSource::ParentLocal(LocalId(0))],
        })),
        IrArrayElem::Expr(e(IrExprKind::MakeClosure {
            func_id: FuncId(5),
            captures: vec![CaptureSource::ParentLocal(LocalId(0))],
        })),
        IrArrayElem::Expr(e(IrExprKind::MakeClosure {
            func_id: FuncId(7),
            captures: vec![CaptureSource::ParentLocal(LocalId(0))],
        })),
    ])))))];

    let cap_n = vec![IrCapture {
        id: CaptureId(0),
        name: "n".into(),
        source: CaptureSource::ParentLocal(LocalId(0)),
        is_cell: true,
    }];

    // fn 2: () => ++n
    let mut pre_inc = empty_fn(2, "__fn_2_preInc", FunctionKind::Arrow);
    pre_inc.captures = cap_n.clone();
    pre_inc.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Update {
        op: UpdateOp::Increment,
        prefix: true,
        target: IrAssignTarget::CellCapture(CaptureId(0)),
    }))))];

    // fn 3: () => n++
    let mut post_inc = empty_fn(3, "__fn_3_postInc", FunctionKind::Arrow);
    post_inc.captures = cap_n.clone();
    post_inc.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Update {
        op: UpdateOp::Increment,
        prefix: false,
        target: IrAssignTarget::CellCapture(CaptureId(0)),
    }))))];

    // fn 4: () => n--
    let mut post_dec = empty_fn(4, "__fn_4_postDec", FunctionKind::Arrow);
    post_dec.captures = cap_n.clone();
    post_dec.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Update {
        op: UpdateOp::Decrement,
        prefix: false,
        target: IrAssignTarget::CellCapture(CaptureId(0)),
    }))))];

    // fn 5: () => (n -= 3)
    let mut sub3 = empty_fn(5, "__fn_5_sub3", FunctionKind::Arrow);
    sub3.captures = cap_n.clone();
    sub3.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::CompoundAssign {
        op: BinaryOp::Sub,
        target: IrAssignTarget::CellCapture(CaptureId(0)),
        value: Box::new(e(IrExprKind::Int(3))),
    }))))];

    // fn 7: () => (n += 5)
    let mut add5 = empty_fn(7, "__fn_7_add5", FunctionKind::Arrow);
    add5.captures = cap_n;
    add5.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::CompoundAssign {
        op: BinaryOp::Add,
        target: IrAssignTarget::CellCapture(CaptureId(0)),
        value: Box::new(e(IrExprKind::Int(5))),
    }))))];

    // fn 6: localCellOps(start) -> tests CellLocal ++x, x++, --x, x -= 2
    let mut local_ops = empty_fn(6, "__fn_6_localCellOps", FunctionKind::Regular);
    local_ops.arity = 1;
    local_ops.locals = vec![IrLocal {
        id: LocalId(0),
        name: "x".into(),
        is_cell: true,
    }];
    local_ops.params = vec![IrParam {
        local: LocalId(0),
        name: "x".into(),
        is_cell: true,
        is_rest: false,
        default: None,
    }];
    local_ops.body = vec![
        s(IrStmtKind::Expr(e(IrExprKind::Update {
            op: UpdateOp::Increment,
            prefix: true,
            target: IrAssignTarget::CellLocal(LocalId(0)),
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::Update {
            op: UpdateOp::Increment,
            prefix: false,
            target: IrAssignTarget::CellLocal(LocalId(0)),
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::Update {
            op: UpdateOp::Decrement,
            prefix: true,
            target: IrAssignTarget::CellLocal(LocalId(0)),
        }))),
        s(IrStmtKind::Return(Some(e(IrExprKind::CompoundAssign {
            op: BinaryOp::Sub,
            target: IrAssignTarget::CellLocal(LocalId(0)),
            value: Box::new(e(IrExprKind::Int(2))),
        })))),
    ];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "exec/atomic_cell.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init, make_ops, pre_inc, post_inc, post_dec, sub3, local_ops, add5],
    };

    let beam_bytes = compile_module(&module).expect("compile atomic cell module");
    assert_valid_otp29_beam(&mod_atom, &beam_bytes);

    let beam_path = dir.join(format!("{mod_atom}.beam"));
    std::fs::write(&beam_path, &beam_bytes).unwrap();

    // Verify disassembly emits `sunbeam_rt:cell_pre_incr/2` and `sunbeam_rt:cell_post_incr/2`
    let dis_out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-eval")
        .arg(format!(
            "{{beam_file, _, _, _, _, Code}} = beam_disasm:file(\"{}\"), io:format(\"~p~n\", [Code]), halt(0).",
            beam_path.display()
        ))
        .output()
        .expect("beam_disasm atomic cell");
    assert!(dis_out.status.success());
    let dis_str = String::from_utf8_lossy(&dis_out.stdout);
    assert!(
        dis_str.contains("{extfunc,sunbeam_rt,cell_pre_incr,2}"),
        "expected cell_pre_incr/2 in beam_disasm:\n{dis_str}"
    );
    assert!(
        dis_str.contains("{extfunc,sunbeam_rt,cell_post_incr,2}"),
        "expected cell_post_incr/2 in beam_disasm:\n{dis_str}"
    );
    assert!(
        dis_str.contains("{extfunc,sunbeam_rt,cell_add_assign,2}"),
        "expected cell_add_assign/2 in beam_disasm:\n{dis_str}"
    );

    // Execute with a concurrent 16-process atomic ETS mock runtime on OTP 29!
    let mock_rt = r#"-module(sunbeam_rt).
-export([module_exports/1, module_object/1, finish_module/1, cjs_init/3, cjs_finish/1,
         cell_new/1, cell_get/1, cell_set/2, cell_pre_incr/2, cell_post_incr/2, cell_add_assign/2,
         make_fn/4, make_fn_direct/5, call/3, arg_at/2]).

ensure_ets() ->
    case ets:info(mock_atomic) of
        undefined -> ets:new(mock_atomic, [named_table, public, {write_concurrency, true}]);
        _ -> ok
    end.

cjs_init(_Mod, _Path, _ReqMap) -> ensure_ets(), ok.
cjs_finish(Mod) -> finish_module(Mod).
module_exports(Mod) -> ensure_ets(), {exports, Mod}.
module_object(Mod) -> ensure_ets(), {module_obj, Mod}.
finish_module(Mod) ->
    ensure_ets(),
    maps:from_list([{K, V} || {{exp, M, K}, V} <- ets:tab2list(mock_atomic), M =:= Mod]).

cell_new(V) ->
    ensure_ets(),
    Id = erlang:unique_integer([positive]),
    ets:insert(mock_atomic, {{cell, Id}, V}),
    {ts_cell, Id}.
cell_get({ts_cell, Id}) -> [{_, V}] = ets:lookup(mock_atomic, {cell, Id}), V.
cell_set({ts_cell, Id}, V) -> ets:insert(mock_atomic, {{cell, Id}, V}), V.
cell_pre_incr({ts_cell, Id}, Delta) -> ets:update_counter(mock_atomic, {cell, Id}, {2, Delta}).
cell_post_incr({ts_cell, Id}, Delta) -> ets:update_counter(mock_atomic, {cell, Id}, {2, Delta}) - Delta.
cell_add_assign({ts_cell, Id}, Val) -> ets:update_counter(mock_atomic, {cell, Id}, {2, Val}).

make_fn(Fun2, _Name, _Arity, _Kind) -> {ts_fn, Fun2}.
make_fn_direct(Fun, Tag, _Name, _Arity, _Kind) -> {ts_fn_direct, Tag, Fun}.
call({ts_fn, Fun2}, This, Args) -> Fun2(This, Args);
call({ts_fn_direct, direct0, F}, _This, _Args) -> F();
call({ts_fn_direct, direct1, F}, _This, Args) -> F(arg_at(Args, 0));
call({ts_fn_direct, direct2, F}, _This, Args) -> F(arg_at(Args, 0), arg_at(Args, 1));
call({ts_fn_direct, direct3, F}, _This, Args) -> F(arg_at(Args, 0), arg_at(Args, 1), arg_at(Args, 2));
call({ts_fn_direct, direct_this0, F}, This, _Args) -> F(This);
call({ts_fn_direct, direct_this1, F}, This, Args) -> F(This, arg_at(Args, 0));
call({ts_fn_direct, direct_this2, F}, This, Args) -> F(This, arg_at(Args, 0), arg_at(Args, 1));
call({ts_fn_direct, direct_this3, F}, This, Args) -> F(This, arg_at(Args, 0), arg_at(Args, 1), arg_at(Args, 2)).
arg_at(Args, Idx) when Idx < length(Args) -> lists:nth(Idx + 1, Args);
arg_at(_, _) -> undefined.
"#;
    let mock_js = r#"-module(sunbeam_js).
-export([set_prop/3, new_array/1]).
set_prop({exports, Mod}, Key, Val) -> ets:insert(mock_atomic, {{exp, Mod, Key}, Val}), Val.
new_array(List) -> List.
"#;
    let rt_erl = dir.join("sunbeam_rt.erl");
    let js_erl = dir.join("sunbeam_js.erl");
    std::fs::write(&rt_erl, mock_rt).unwrap();
    std::fs::write(&js_erl, mock_js).unwrap();
    assert!(
        Command::new(find_erlc())
            .arg("-o")
            .arg(&dir)
            .arg(&rt_erl)
            .arg(&js_erl)
            .status()
            .unwrap()
            .success()
    );

    let eval_code = format!(
        r#"
Exps = '{mod_atom}':'__sunbeam_init'(),
Mk = maps:get(<<"makeOps">>, Exps),
[PreInc, PostInc, PostDec, Sub3, Add5] = sunbeam_rt:call(Mk, undefined, [10]),
11 = sunbeam_rt:call(PreInc, undefined, []),
11 = sunbeam_rt:call(PostInc, undefined, []),
12 = sunbeam_rt:call(PostDec, undefined, []),
8 = sunbeam_rt:call(Sub3, undefined, []),
13 = sunbeam_rt:call(Add5, undefined, []),
LocalOps = maps:get(<<"localCellOps">>, Exps),
9 = sunbeam_rt:call(LocalOps, undefined, [10]),
[_, ConcPostInc, _, _, ConcAdd5] = sunbeam_rt:call(Mk, undefined, [0]),
Parent = self(),
Pids = [spawn(fun() ->
    lists:foreach(fun(_) -> sunbeam_rt:call(ConcPostInc, undefined, []) end, lists:seq(1, 100)),
    lists:foreach(fun(_) -> sunbeam_rt:call(ConcAdd5, undefined, []) end, lists:seq(1, 20)),
    Parent ! {{done, self()}}
end) || _ <- lists:seq(1, 16)],
lists:foreach(fun(P) -> receive {{done, P}} -> ok end end, Pids),
3200 = sunbeam_rt:call(ConcPostInc, undefined, []),
io:format("ATOMIC_CELL_OK~n"),
halt(0).
"#
    );

    let out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-pa")
        .arg(&dir)
        .arg("-eval")
        .arg(&eval_code)
        .output()
        .expect("run atomic cell exec on OTP 29");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success() && stdout.contains("ATOMIC_CELL_OK"),
        "atomic cell OTP 29 execution failed!\nstdout: {stdout}\nstderr: {stderr}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_arity_specialized_calls_and_str_len_validate_otp29() {
    let dir = temp_dir("arity_calls");
    let mod_atom = module_atom_name("exec/arity_calls.ts");

    let mut init = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    init.locals = vec![
        IrLocal { id: LocalId(0), name: "f".into(), is_cell: false },
        IrLocal { id: LocalId(1), name: "o".into(), is_cell: false },
        IrLocal { id: LocalId(2), name: "s".into(), is_cell: false },
    ];
    init.body = vec![
        // call0..3 (both simple and complex args)
        s(IrStmtKind::Expr(e(IrExprKind::Call {
            callee: Box::new(e(IrExprKind::Local(LocalId(0)))),
            args: vec![],
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::Call {
            callee: Box::new(e(IrExprKind::Local(LocalId(0)))),
            args: vec![IrCallArg::Expr(e(IrExprKind::Int(1)))],
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::Call {
            callee: Box::new(e(IrExprKind::Local(LocalId(0)))),
            args: vec![
                IrCallArg::Expr(e(IrExprKind::Int(1))),
                IrCallArg::Expr(e(IrExprKind::Global("x".into()))),
            ],
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::Call {
            callee: Box::new(e(IrExprKind::Global("fn3".into()))),
            args: vec![
                IrCallArg::Expr(e(IrExprKind::Int(1))),
                IrCallArg::Expr(e(IrExprKind::Int(2))),
                IrCallArg::Expr(e(IrExprKind::Int(3))),
            ],
        }))),
        // call_method0..3
        s(IrStmtKind::Expr(e(IrExprKind::MethodCall {
            object: Box::new(e(IrExprKind::Local(LocalId(1)))),
            property: Box::new(e(IrExprKind::String("m0".into()))),
            args: vec![],
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::MethodCall {
            object: Box::new(e(IrExprKind::Local(LocalId(1)))),
            property: Box::new(e(IrExprKind::String("push".into()))),
            args: vec![IrCallArg::Expr(e(IrExprKind::Int(42)))],
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::MethodCall {
            object: Box::new(e(IrExprKind::Global("arr".into()))),
            property: Box::new(e(IrExprKind::String("slice".into()))),
            args: vec![
                IrCallArg::Expr(e(IrExprKind::Int(0))),
                IrCallArg::Expr(e(IrExprKind::Int(5))),
            ],
        }))),
        s(IrStmtKind::Expr(e(IrExprKind::MethodCall {
            object: Box::new(e(IrExprKind::Local(LocalId(1)))),
            property: Box::new(e(IrExprKind::String("fill".into()))),
            args: vec![
                IrCallArg::Expr(e(IrExprKind::Int(0))),
                IrCallArg::Expr(e(IrExprKind::Int(1))),
                IrCallArg::Expr(e(IrExprKind::Global("end".into()))),
            ],
        }))),
        // .length fast path (`sunbeam_js:str_len/1`)
        s(IrStmtKind::Expr(e(IrExprKind::Member {
            object: Box::new(e(IrExprKind::Local(LocalId(2)))),
            property: Box::new(e(IrExprKind::String("length".into()))),
        }))),
    ];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "exec/arity_calls.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init],
    };

    let bytes = compile_module(&module).expect("compile arity calls");
    assert_valid_otp29_beam(&mod_atom, &bytes);

    let beam_path = dir.join(format!("{mod_atom}.beam"));
    std::fs::write(&beam_path, &bytes).unwrap();
    let dis_out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-eval")
        .arg(format!(
            "{{beam_file, _, _, _, _, Code}} = beam_disasm:file(\"{}\"), io:format(\"~p~n\", [Code]), halt(0).",
            beam_path.display()
        ))
        .output()
        .expect("beam_disasm arity calls");
    assert!(dis_out.status.success());
    let dis = String::from_utf8_lossy(&dis_out.stdout);
    for expected in [
        "{extfunc,sunbeam_rt,call0,2}",
        "{extfunc,sunbeam_rt,call1,3}",
        "{extfunc,sunbeam_rt,call2,4}",
        "{extfunc,sunbeam_rt,call3,5}",
        "{extfunc,sunbeam_rt,call_method0,2}",
        "{extfunc,sunbeam_rt,call_method1,3}",
        "{extfunc,sunbeam_rt,call_method2,4}",
        "{extfunc,sunbeam_rt,call_method3,5}",
        "{extfunc,sunbeam_js,str_len,1}",
    ] {
        assert!(dis.contains(expected), "missing {expected} in disasm:\n{dis}");
    }

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_direct_lexical_calls_and_trampolines_on_otp29() {
    let dir = temp_dir("direct_lexical");
    let mod_atom = module_atom_name("exec/direct_lexical.ts");

    // fn 0 (ModuleInit):
    //   const add = (a, b = 10) => a + b;
    //   const sumTo = (n) => n <= 0 ? 0 : add(n, sumTo(n - 1));
    //   export const directRes = sumTo(5); // 15
    //   export const defaultArgRes = add(7); // 17 (missing 2nd arg -> undefined -> default 10)
    //   export const addExport = add; // dynamic 3-arity trampoline check!
    let mut init = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    init.locals = vec![
        IrLocal { id: LocalId(0), name: "add".into(), is_cell: false },
        IrLocal { id: LocalId(1), name: "sumTo".into(), is_cell: false },
    ];
    init.body = vec![
        s(IrStmtKind::VarDecl {
            local: LocalId(0),
            init: Some(e(IrExprKind::MakeClosure {
                func_id: FuncId(1),
                captures: vec![],
            })),
            is_cell: false,
        }),
        s(IrStmtKind::VarDecl {
            local: LocalId(1),
            init: Some(e(IrExprKind::MakeClosure {
                func_id: FuncId(2),
                captures: vec![
                    CaptureSource::ParentLocal(LocalId(0)),
                    CaptureSource::ParentLocal(LocalId(1)),
                ],
            })),
            is_cell: false,
        }),
        s(IrStmtKind::ExportNamed {
            name: "directRes".into(),
            value: e(IrExprKind::Call {
                callee: Box::new(e(IrExprKind::Local(LocalId(1)))),
                args: vec![IrCallArg::Expr(e(IrExprKind::Int(5)))],
            }),
        }),
        s(IrStmtKind::ExportNamed {
            name: "defaultArgRes".into(),
            value: e(IrExprKind::Call {
                callee: Box::new(e(IrExprKind::Local(LocalId(0)))),
                args: vec![IrCallArg::Expr(e(IrExprKind::Int(7)))],
            }),
        }),
        s(IrStmtKind::ExportNamed {
            name: "addExport".into(),
            value: e(IrExprKind::Local(LocalId(0))),
        }),
        s(IrStmtKind::ExportNamed {
            name: "thisAddExport".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(3),
                captures: vec![],
            }),
        }),
    ];

    // fn 1: add(a, b = 10) => a + b  (qualifies for direct/2)
    let mut add_fn = empty_fn(1, "__fn_1_add", FunctionKind::Arrow);
    add_fn.arity = 1;
    add_fn.locals = vec![
        IrLocal { id: LocalId(0), name: "a".into(), is_cell: false },
        IrLocal { id: LocalId(1), name: "b".into(), is_cell: false },
    ];
    add_fn.params = vec![
        IrParam { local: LocalId(0), name: "a".into(), is_cell: false, is_rest: false, default: None },
        IrParam {
            local: LocalId(1),
            name: "b".into(),
            is_cell: false,
            is_rest: false,
            default: Some(e(IrExprKind::Int(10))),
        },
    ];
    add_fn.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Binary {
        op: BinaryOp::Add,
        left: Box::new(e(IrExprKind::Local(LocalId(0)))),
        right: Box::new(e(IrExprKind::Local(LocalId(1)))),
    }))))];

    // fn 2: sumTo(n) => n <= 0 ? 0 : add(n, sumTo(n - 1))  (qualifies for direct/2 with SelfEnv!)
    let mut sum_fn = empty_fn(2, "__fn_2_sumTo", FunctionKind::Arrow);
    sum_fn.arity = 1;
    sum_fn.locals = vec![IrLocal { id: LocalId(0), name: "n".into(), is_cell: false }];
    sum_fn.params = vec![IrParam {
        local: LocalId(0),
        name: "n".into(),
        is_cell: false,
        is_rest: false,
        default: None,
    }];
    sum_fn.captures = vec![
        IrCapture {
            id: CaptureId(0),
            name: "add".into(),
            source: CaptureSource::ParentLocal(LocalId(0)),
            is_cell: false,
        },
        IrCapture {
            id: CaptureId(1),
            name: "sumTo".into(),
            source: CaptureSource::ParentLocal(LocalId(1)),
            is_cell: false,
        },
    ];
    sum_fn.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Conditional {
        cond: Box::new(e(IrExprKind::Binary {
            op: BinaryOp::Lte,
            left: Box::new(e(IrExprKind::Local(LocalId(0)))),
            right: Box::new(e(IrExprKind::Int(0))),
        })),
        consequent: Box::new(e(IrExprKind::Int(0))),
        alternate: Box::new(e(IrExprKind::Call {
            callee: Box::new(e(IrExprKind::Capture(CaptureId(0)))),
            args: vec![
                IrCallArg::Expr(e(IrExprKind::Local(LocalId(0)))),
                IrCallArg::Expr(e(IrExprKind::Call {
                    callee: Box::new(e(IrExprKind::Capture(CaptureId(1)))),
                    args: vec![IrCallArg::Expr(e(IrExprKind::Binary {
                        op: BinaryOp::Sub,
                        left: Box::new(e(IrExprKind::Local(LocalId(0)))),
                        right: Box::new(e(IrExprKind::Int(1))),
                    }))],
                })),
            ],
        })),
    }))))];

    // fn 3: function thisAdd(delta) { return this + delta; }  (qualifies for direct_this1!)
    let mut this_add_fn = empty_fn(3, "__fn_3_thisAdd", FunctionKind::Regular);
    this_add_fn.arity = 1;
    this_add_fn.locals = vec![IrLocal { id: LocalId(0), name: "delta".into(), is_cell: false }];
    this_add_fn.params = vec![IrParam {
        local: LocalId(0),
        name: "delta".into(),
        is_cell: false,
        is_rest: false,
        default: None,
    }];
    this_add_fn.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Binary {
        op: BinaryOp::Add,
        left: Box::new(e(IrExprKind::This)),
        right: Box::new(e(IrExprKind::Local(LocalId(0)))),
    }))))];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "exec/direct_lexical.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init, add_fn, sum_fn, this_add_fn],
    };

    let bytes = compile_module(&module).expect("compile direct lexical");
    assert_valid_otp29_beam(&mod_atom, &bytes);

    let beam_path = dir.join(format!("{mod_atom}.beam"));
    std::fs::write(&beam_path, &bytes).unwrap();

    // Verify beam_disasm contains direct fast entries, local `call` instructions, AND make_fn_direct/5!
    let dis_out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-eval")
        .arg(format!(
            "{{beam_file, _, _, _, _, Code}} = beam_disasm:file(\"{}\"), io:format(\"~p~n\", [Code]), halt(0).",
            beam_path.display()
        ))
        .output()
        .expect("beam_disasm direct lexical");
    assert!(dis_out.status.success());
    let dis = String::from_utf8_lossy(&dis_out.stdout);
    assert!(dis.contains("'__fn_1_add$direct'"), "missing add$direct:\n{dis}");
    assert!(dis.contains("'__fn_2_sumTo$direct'"), "missing sumTo$direct:\n{dis}");
    assert!(dis.contains("'__fn_3_thisAdd$direct'"), "missing thisAdd$direct:\n{dis}");
    assert!(dis.contains("{call,2,"), "expected local BEAM call/2:\n{dis}");
    assert!(
        dis.contains("{extfunc,sunbeam_rt,make_fn_direct,5}"),
        "expected make_fn_direct/5 dynamic fixed-arity closure:\n{dis}"
    );

    // Execute on real OTP 29 BEAM verifying direct lexical calls AND dynamic make_fn_direct/5 calls!
    let mock_rt = r#"-module(sunbeam_rt).
-export([module_exports/1, module_object/1, finish_module/1, cjs_init/3, cjs_finish/1,
         make_fn/4, make_fn_direct/5, call/3, call1/3]).
ensure_ets() ->
    case ets:info(mock_direct) of
        undefined -> ets:new(mock_direct, [named_table, public]);
        _ -> ok
    end.
cjs_init(_Mod, _Path, _ReqMap) -> ensure_ets(), ok.
cjs_finish(Mod) -> finish_module(Mod).
module_exports(Mod) -> ensure_ets(), {exports, Mod}.
module_object(Mod) -> ensure_ets(), {module_obj, Mod}.
finish_module(Mod) ->
    ensure_ets(),
    maps:from_list([{K, V} || {{exp, M, K}, V} <- ets:tab2list(mock_direct), M =:= Mod]).
arg_at(Args, Idx) when Idx < length(Args) -> lists:nth(Idx + 1, Args);
arg_at(_, _) -> undefined.
make_fn(Fun2, _Name, _Arity, _Kind) -> {ts_fn, Fun2}.
make_fn_direct(Fun, Tag, _Name, _Arity, _Kind) -> {ts_fn_direct, Tag, Fun}.
call({ts_fn, Fun2}, This, Args) -> Fun2(This, Args);
call({ts_fn_direct, direct0, F}, _This, _Args) -> F();
call({ts_fn_direct, direct1, F}, _This, Args) -> F(arg_at(Args, 0));
call({ts_fn_direct, direct2, F}, _This, Args) -> F(arg_at(Args, 0), arg_at(Args, 1));
call({ts_fn_direct, direct3, F}, _This, Args) -> F(arg_at(Args, 0), arg_at(Args, 1), arg_at(Args, 2));
call({ts_fn_direct, direct_this0, F}, This, _Args) -> F(This);
call({ts_fn_direct, direct_this1, F}, This, Args) -> F(This, arg_at(Args, 0));
call({ts_fn_direct, direct_this2, F}, This, Args) -> F(This, arg_at(Args, 0), arg_at(Args, 1));
call({ts_fn_direct, direct_this3, F}, This, Args) -> F(This, arg_at(Args, 0), arg_at(Args, 1), arg_at(Args, 2)).
call1({ts_fn, Fun2}, This, A1) -> Fun2(This, [A1]);
call1({ts_fn_direct, direct1, F}, _This, A1) -> F(A1);
call1({ts_fn_direct, direct_this1, F}, This, A1) -> F(This, A1).
"#;
    let mock_js = r#"-module(sunbeam_js).
-export([set_prop/3, add/2, sub/2, lte/2]).
set_prop({exports, Mod}, Key, Val) -> ets:insert(mock_direct, {{exp, Mod, Key}, Val}), Val.
add(A, B) -> A + B.
sub(A, B) -> A - B.
lte(A, B) -> A =< B.
"#;
    let rt_erl = dir.join("sunbeam_rt.erl");
    let js_erl = dir.join("sunbeam_js.erl");
    std::fs::write(&rt_erl, mock_rt).unwrap();
    std::fs::write(&js_erl, mock_js).unwrap();
    assert!(
        Command::new(find_erlc())
            .arg("-o")
            .arg(&dir)
            .arg(&rt_erl)
            .arg(&js_erl)
            .status()
            .unwrap()
            .success()
    );

    let eval_code = format!(
        r#"
Exps = '{mod_atom}':'__sunbeam_init'(),
15 = maps:get(<<"directRes">>, Exps),
17 = maps:get(<<"defaultArgRes">>, Exps),
AddFn = maps:get(<<"addExport">>, Exps),
30 = sunbeam_rt:call(AddFn, undefined, [12, 18]),
19 = sunbeam_rt:call(AddFn, undefined, [9]),
ThisAddFn = maps:get(<<"thisAddExport">>, Exps),
107 = sunbeam_rt:call(ThisAddFn, 100, [7]),
io:format("DIRECT_LEXICAL_OK~n"),
halt(0).
"#
    );
    let out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-pa")
        .arg(&dir)
        .arg("-eval")
        .arg(&eval_code)
        .output()
        .expect("exec direct lexical on OTP 29");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success() && stdout.contains("DIRECT_LEXICAL_OK"),
        "direct lexical execution failed!\nstdout: {stdout}\nstderr: {stderr}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_zero_alloc_arguments_readonly_and_lazy_on_otp29() {
    let dir = temp_dir("zero_alloc_args");
    let mod_atom = "sunbeam$mod$zero_alloc_args".to_string();

    // fn 0: ModuleInit exports `readOnly` (fn 1) and `lazyAppGet` (fn 2)
    let mut init = empty_fn(0, "__sunbeam_init", FunctionKind::ModuleInit);
    init.body = vec![
        s(IrStmtKind::ExportNamed {
            name: "readOnly".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(1),
                captures: vec![],
            }),
        }),
        s(IrStmtKind::ExportNamed {
            name: "lazyAppGet".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(2),
                captures: vec![],
            }),
        }),
    ];

    // fn 1: function readOnly() { return arguments.length === 2 ? arguments[1] : arguments[0]; }
    // ReadOnly mode: ZERO `make_arguments/1` calls anywhere in bytecode!
    let mut ro_fn = empty_fn(1, "__fn_1_readOnly", FunctionKind::Regular);
    ro_fn.uses_arguments = true;
    ro_fn.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Conditional {
        cond: Box::new(e(IrExprKind::Binary {
            op: BinaryOp::StrictEq,
            left: Box::new(e(IrExprKind::Member {
                object: Box::new(e(IrExprKind::Arguments)),
                property: Box::new(e(IrExprKind::String("length".into()))),
            })),
            right: Box::new(e(IrExprKind::Int(2))),
        })),
        consequent: Box::new(e(IrExprKind::Member {
            object: Box::new(e(IrExprKind::Arguments)),
            property: Box::new(e(IrExprKind::Int(1))),
        })),
        alternate: Box::new(e(IrExprKind::Member {
            object: Box::new(e(IrExprKind::Arguments)),
            property: Box::new(e(IrExprKind::Int(0))),
        })),
    }))))];

    // fn 2: function lazyAppGet(k) { if (arguments.length === 1) return arguments[0]; return arguments; }
    // Lazy mode: 0 `make_arguments` on 1-arg hot path; materializes on 2-arg cold path!
    let mut lazy_fn = empty_fn(2, "__fn_2_lazyAppGet", FunctionKind::Regular);
    lazy_fn.uses_arguments = true;
    lazy_fn.arity = 1;
    lazy_fn.locals = vec![IrLocal {
        id: LocalId(0),
        name: "k".into(),
        is_cell: false,
    }];
    lazy_fn.params = vec![IrParam {
        local: LocalId(0),
        name: "k".into(),
        is_cell: false,
        is_rest: false,
        default: None,
    }];
    lazy_fn.body = vec![
        s(IrStmtKind::If {
            cond: e(IrExprKind::Binary {
                op: BinaryOp::StrictEq,
                left: Box::new(e(IrExprKind::Member {
                    object: Box::new(e(IrExprKind::Arguments)),
                    property: Box::new(e(IrExprKind::String("length".into()))),
                })),
                right: Box::new(e(IrExprKind::Int(1))),
            }),
            then_branch: vec![s(IrStmtKind::Return(Some(e(IrExprKind::Member {
                object: Box::new(e(IrExprKind::Arguments)),
                property: Box::new(e(IrExprKind::Int(0))),
            }))))],
            else_branch: vec![],
        }),
        s(IrStmtKind::Return(Some(e(IrExprKind::Arguments)))),
    ];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "exec/zero_alloc_args.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init, ro_fn, lazy_fn],
    };

    let bytes = compile_module(&module).expect("compile zero_alloc_args");
    assert_valid_otp29_beam(&mod_atom, &bytes);

    let beam_path = dir.join(format!("{mod_atom}.beam"));
    std::fs::write(&beam_path, &bytes).unwrap();

    // Verify beam_disasm: `readOnly` emits `gc_bif,length` + `arg_at` and ZERO `make_arguments`!
    let dis_out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-eval")
        .arg(format!(
            "{{beam_file, _, _, _, _, Code}} = beam_disasm:file(\"{}\"), io:format(\"~p~n\", [Code]), halt(0).",
            beam_path.display()
        ))
        .output()
        .expect("beam_disasm zero_alloc_args");
    assert!(dis_out.status.success());
    let dis = String::from_utf8_lossy(&dis_out.stdout);
    assert!(dis.contains("{gc_bif,length,"), "expected gc_bif length:\n{dis}");
    assert!(
        dis.contains("{extfunc,sunbeam_rt,arg_at,2}"),
        "expected arg_at/2:\n{dis}"
    );
    let ro_start = dis.find("'__fn_1_readOnly'").expect("readOnly fn in disasm");
    let lazy_start = dis.find("'__fn_2_lazyAppGet'").expect("lazyAppGet fn in disasm");
    let ro_slice = &dis[ro_start..lazy_start];
    assert!(
        !ro_slice.contains("make_arguments"),
        "readOnly should NEVER call make_arguments:\n{ro_slice}"
    );

    // Execute on OTP 29 tracking exact `make_arguments` call count!
    let mock_rt = r#"-module(sunbeam_rt).
-export([module_exports/1, module_object/1, finish_module/1, cjs_init/3, cjs_finish/1,
         make_fn/4, call/3, arg_at/2, make_arguments/1]).
ensure_ets() ->
    case ets:info(mock_args) of
        undefined -> ets:new(mock_args, [named_table, public]);
        _ -> ok
    end.
cjs_init(_Mod, _Path, _ReqMap) -> ensure_ets(), ok.
cjs_finish(Mod) -> finish_module(Mod).
module_exports(Mod) -> ensure_ets(), {exports, Mod}.
module_object(Mod) -> ensure_ets(), {module_obj, Mod}.
finish_module(Mod) ->
    ensure_ets(),
    maps:from_list([{K, V} || {{exp, M, K}, V} <- ets:tab2list(mock_args), M =:= Mod]).
make_fn(Fun2, _Name, _Arity, _Kind) -> {ts_fn, Fun2}.
call({ts_fn, Fun2}, This, Args) -> Fun2(This, Args).
arg_at([], _Idx) -> undefined;
arg_at([H | _], 0) -> H;
arg_at([_ | T], Idx) when Idx > 0 -> arg_at(T, Idx - 1);
arg_at(_, _) -> undefined.
make_arguments(Args) ->
    ensure_ets(),
    ets:update_counter(mock_args, make_args_count, {2, 1}, {make_args_count, 0}),
    {args_obj, Args}.
"#;
    let mock_js = r#"-module(sunbeam_js).
-export([set_prop/3, get_prop/2, strict_eq/2]).
set_prop({exports, Mod}, Key, Val) -> ets:insert(mock_args, {{exp, Mod, Key}, Val}), Val.
get_prop({args_obj, Args}, <<"length">>) -> length(Args);
get_prop({args_obj, Args}, Idx) when is_integer(Idx) -> sunbeam_rt:arg_at(Args, Idx).
strict_eq(A, B) -> A =:= B.
"#;
    let rt_erl = dir.join("sunbeam_rt.erl");
    let js_erl = dir.join("sunbeam_js.erl");
    std::fs::write(&rt_erl, mock_rt).unwrap();
    std::fs::write(&js_erl, mock_js).unwrap();
    assert!(
        Command::new(find_erlc())
            .arg("-o")
            .arg(&dir)
            .arg(&rt_erl)
            .arg(&js_erl)
            .status()
            .unwrap()
            .success()
    );

    let eval_code = format!(
        r#"
Exps = '{mod_atom}':'__sunbeam_init'(),
RoFn = maps:get(<<"readOnly">>, Exps),
LazyFn = maps:get(<<"lazyAppGet">>, Exps),
%% ReadOnly calls: ZERO make_arguments calls!
42 = sunbeam_rt:call(RoFn, undefined, [10, 42]),
99 = sunbeam_rt:call(RoFn, undefined, [99]),
%% Lazy hot path (1 arg): STILL ZERO make_arguments calls!
<<"etag">> = sunbeam_rt:call(LazyFn, undefined, [<<"etag">>]),
[] = ets:lookup(mock_args, make_args_count),
%% Lazy cold path (2 args): materializes ONCE!
{{args_obj, [<<"k">>, <<"v">>]}} = sunbeam_rt:call(LazyFn, undefined, [<<"k">>, <<"v">>]),
[{{make_args_count, 1}}] = ets:lookup(mock_args, make_args_count),
io:format("ZERO_ALLOC_ARGS_OK~n"),
halt(0).
"#
    );
    let out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-pa")
        .arg(&dir)
        .arg("-eval")
        .arg(&eval_code)
        .output()
        .expect("exec zero_alloc_args on OTP 29");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success() && stdout.contains("ZERO_ALLOC_ARGS_OK"),
        "zero_alloc_args execution failed!\nstdout: {stdout}\nstderr: {stderr}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_fast_fn_pure_in_memory_closures_on_otp29() {
    let dir = temp_dir("fast_fn_closures");
    let mod_atom = "sunbeam$mod$fast_fn_closures".to_string();

    // fn 0: ModuleInit exports `run(invoke, base)` (fn 1) and `makeFactory()` (fn 4)
    let mut init = empty_fn(0, "__sunbeam_init", FunctionKind::ModuleInit);
    init.body = vec![
        s(IrStmtKind::ExportNamed {
            name: "run".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(1),
                captures: vec![],
            }),
        }),
        s(IrStmtKind::ExportNamed {
            name: "makeFactory".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(4),
                captures: vec![],
            }),
        }),
    ];

    // fn 1: function run(invoke, base) {
    //   function localCb(x) { return x + base; }   // Pattern 2 -> ts_fast_fn!
    //   const a = invoke(localCb);
    //   const b = invoke((y) => y + base);         // Pattern 1 -> ts_fast_fn!
    //   return a + b;
    // }
    let mut run_fn = empty_fn(1, "__fn_1_run", FunctionKind::Regular);
    run_fn.arity = 2;
    run_fn.locals = vec![
        IrLocal { id: LocalId(0), name: "invoke".into(), is_cell: false },
        IrLocal { id: LocalId(1), name: "base".into(), is_cell: false },
        IrLocal { id: LocalId(2), name: "localCb".into(), is_cell: false },
        IrLocal { id: LocalId(3), name: "a".into(), is_cell: false },
        IrLocal { id: LocalId(4), name: "b".into(), is_cell: false },
    ];
    run_fn.params = vec![
        IrParam { local: LocalId(0), name: "invoke".into(), is_cell: false, is_rest: false, default: None },
        IrParam { local: LocalId(1), name: "base".into(), is_cell: false, is_rest: false, default: None },
    ];
    run_fn.body = vec![
        s(IrStmtKind::VarDecl {
            local: LocalId(2),
            init: Some(e(IrExprKind::MakeClosure {
                func_id: FuncId(2),
                captures: vec![CaptureSource::ParentLocal(LocalId(1))],
            })),
            is_cell: false,
        }),
        s(IrStmtKind::VarDecl {
            local: LocalId(3),
            init: Some(e(IrExprKind::Call {
                callee: Box::new(e(IrExprKind::Local(LocalId(0)))),
                args: vec![IrCallArg::Expr(e(IrExprKind::Local(LocalId(2))))],
            })),
            is_cell: false,
        }),
        s(IrStmtKind::VarDecl {
            local: LocalId(4),
            init: Some(e(IrExprKind::Call {
                callee: Box::new(e(IrExprKind::Local(LocalId(0)))),
                args: vec![IrCallArg::Expr(e(IrExprKind::MakeClosure {
                    func_id: FuncId(3),
                    captures: vec![CaptureSource::ParentLocal(LocalId(1))],
                }))],
            })),
            is_cell: false,
        }),
        s(IrStmtKind::Return(Some(e(IrExprKind::Binary {
            op: BinaryOp::Add,
            left: Box::new(e(IrExprKind::Local(LocalId(3)))),
            right: Box::new(e(IrExprKind::Local(LocalId(4)))),
        })))),
    ];

    // fn 2: localCb(x) -> x + base
    let mut local_cb = empty_fn(2, "__fn_2_localCb", FunctionKind::Regular);
    local_cb.js_name = "localCb".into();
    local_cb.arity = 1;
    local_cb.locals = vec![IrLocal { id: LocalId(0), name: "x".into(), is_cell: false }];
    local_cb.params = vec![IrParam { local: LocalId(0), name: "x".into(), is_cell: false, is_rest: false, default: None }];
    local_cb.captures = vec![IrCapture {
        id: CaptureId(0),
        name: "base".into(),
        source: CaptureSource::ParentLocal(LocalId(1)),
        is_cell: false,
    }];
    local_cb.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Binary {
        op: BinaryOp::Add,
        left: Box::new(e(IrExprKind::Local(LocalId(0)))),
        right: Box::new(e(IrExprKind::Capture(CaptureId(0)))),
    }))))];

    // fn 3: (y) => y + base
    let mut inline_cb = empty_fn(3, "__fn_3_inlineCb", FunctionKind::Arrow);
    inline_cb.js_name = "".into();
    inline_cb.arity = 1;
    inline_cb.locals = vec![IrLocal { id: LocalId(0), name: "y".into(), is_cell: false }];
    inline_cb.params = vec![IrParam { local: LocalId(0), name: "y".into(), is_cell: false, is_rest: false, default: None }];
    inline_cb.captures = vec![IrCapture {
        id: CaptureId(0),
        name: "base".into(),
        source: CaptureSource::ParentLocal(LocalId(1)),
        is_cell: false,
    }];
    inline_cb.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Binary {
        op: BinaryOp::Add,
        left: Box::new(e(IrExprKind::Local(LocalId(0)))),
        right: Box::new(e(IrExprKind::Capture(CaptureId(0)))),
    }))))];

    // fn 4: function makeFactory() { function f(v) { return v; } return f; }
    // Returned closure MUST stay `make_fn_direct/5` (NOT `ts_fast_fn`)!
    let mut make_factory = empty_fn(4, "__fn_4_makeFactory", FunctionKind::Regular);
    make_factory.locals = vec![IrLocal { id: LocalId(0), name: "f".into(), is_cell: false }];
    make_factory.body = vec![
        s(IrStmtKind::VarDecl {
            local: LocalId(0),
            init: Some(e(IrExprKind::MakeClosure {
                func_id: FuncId(5),
                captures: vec![],
            })),
            is_cell: false,
        }),
        s(IrStmtKind::Return(Some(e(IrExprKind::Local(LocalId(0)))))),
    ];

    let mut factory_inner = empty_fn(5, "__fn_5_f", FunctionKind::Regular);
    factory_inner.arity = 1;
    factory_inner.locals = vec![IrLocal { id: LocalId(0), name: "v".into(), is_cell: false }];
    factory_inner.params = vec![IrParam { local: LocalId(0), name: "v".into(), is_cell: false, is_rest: false, default: None }];
    factory_inner.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Local(LocalId(0))))))];

    let module = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "exec/fast_fn_closures.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init, run_fn, local_cb, inline_cb, make_factory, factory_inner],
    };

    let bytes = compile_module(&module).expect("compile fast_fn_closures");
    assert_valid_otp29_beam(&mod_atom, &bytes);

    let beam_path = dir.join(format!("{mod_atom}.beam"));
    std::fs::write(&beam_path, &bytes).unwrap();

    // Verify disassembly: `__fn_1_run$direct` emits `ts_fast_fn` tuples and ZERO `make_fn_direct/5`,
    // while `__fn_4_makeFactory$direct` STILL emits `make_fn_direct/5`!
    let dis_out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-eval")
        .arg(format!(
            "{{beam_file, _, _, _, _, Code}} = beam_disasm:file(\"{}\"), io:format(\"~p~n\", [Code]), halt(0).",
            beam_path.display()
        ))
        .output()
        .expect("beam_disasm fast_fn_closures");
    assert!(dis_out.status.success());
    let dis = String::from_utf8_lossy(&dis_out.stdout);
    let run_start = dis
        .find("{function,'__fn_1_run$direct'")
        .expect("run$direct in disasm");
    let cb_start = dis
        .find("{function,'__fn_2_localCb$direct'")
        .expect("localCb$direct in disasm");
    let run_slice = &dis[run_start..cb_start];
    assert!(
        run_slice.contains("{atom,ts_fast_fn}"),
        "expected pure in-memory ts_fast_fn in run$direct:\n{run_slice}"
    );
    assert!(
        !run_slice.contains("make_fn_direct"),
        "run$direct should emit ZERO make_fn_direct/5 calls:\n{run_slice}"
    );
    let fac_start = dis
        .find("{function,'__fn_4_makeFactory$direct'")
        .expect("makeFactory$direct in disasm");
    let fac_end = dis
        .find("{function,'__fn_5_f$direct'")
        .expect("f$direct in disasm");
    let fac_slice = &dis[fac_start..fac_end];
    assert!(
        fac_slice.contains("{extfunc,sunbeam_rt,make_fn_direct,5}"),
        "returned factory closure must stay make_fn_direct/5:\n{fac_slice}"
    );

    // Execute on OTP 29 verifying both `{ts_fast_fn, direct1, ...}` closures and factory closure!
    let mock_rt = r#"-module(sunbeam_rt).
-export([module_exports/1, module_object/1, finish_module/1, cjs_init/3, cjs_finish/1,
         make_fn_direct/5, call/3, call1/3]).
ensure_ets() ->
    case ets:info(mock_fast_fn) of
        undefined -> ets:new(mock_fast_fn, [named_table, public]);
        _ -> ok
    end.
cjs_init(_Mod, _Path, _ReqMap) -> ensure_ets(), ok.
cjs_finish(Mod) -> finish_module(Mod).
module_exports(Mod) -> ensure_ets(), {exports, Mod}.
module_object(Mod) -> ensure_ets(), {module_obj, Mod}.
finish_module(Mod) ->
    ensure_ets(),
    maps:from_list([{K, V} || {{exp, M, K}, V} <- ets:tab2list(mock_fast_fn), M =:= Mod]).
make_fn_direct(Fun, Tag, Name, Arity, _Kind) -> {ts_fn_direct, Tag, Fun, Name, Arity}.
call({ts_fn_direct, direct0, F, _, _}, _, _) -> F();
call({ts_fn_direct, direct1, F, _, _}, _, [A]) -> F(A);
call({ts_fn_direct, direct2, F, _, _}, _, [A, B]) -> F(A, B);
call({ts_fast_fn, direct1, F, _, _}, _, [A]) -> F(A).
call1({ts_fn_direct, direct1, F, _, _}, _, A) -> F(A);
call1({ts_fast_fn, direct1, F, _, _}, _, A) -> F(A).
"#;
    let mock_js = r#"-module(sunbeam_js).
-export([set_prop/3, add/2]).
set_prop({exports, Mod}, Key, Val) -> ets:insert(mock_fast_fn, {{exp, Mod, Key}, Val}), Val.
add(A, B) -> A + B.
"#;
    let rt_erl = dir.join("sunbeam_rt.erl");
    let js_erl = dir.join("sunbeam_js.erl");
    std::fs::write(&rt_erl, mock_rt).unwrap();
    std::fs::write(&js_erl, mock_js).unwrap();
    assert!(
        Command::new(find_erlc())
            .arg("-o")
            .arg(&dir)
            .arg(&rt_erl)
            .arg(&js_erl)
            .status()
            .unwrap()
            .success()
    );

    let eval_code = format!(
        r#"
Exps = '{mod_atom}':'__sunbeam_init'(),
RunFn = maps:get(<<"run">>, Exps),
Invoker = {{ts_fn_direct, direct1, fun(Cb) ->
    %% Verify Cb is a pure in-memory ts_fast_fn 5-tuple!
    {{ts_fast_fn, direct1, F, _Name, 1}} = Cb,
    F(5)
end, <<"invoke">>, 1}},
%% (5 + 100) + (5 + 100) = 210
210 = sunbeam_rt:call(RunFn, undefined, [Invoker, 100]),
FacFn = maps:get(<<"makeFactory">>, Exps),
Inner = sunbeam_rt:call(FacFn, undefined, []),
{{ts_fn_direct, direct1, _, _, 1}} = Inner,
77 = sunbeam_rt:call(Inner, undefined, [77]),
io:format("FAST_FN_OK~n"),
halt(0).
"#
    );
    let out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-pa")
        .arg(&dir)
        .arg("-eval")
        .arg(&eval_code)
        .output()
        .expect("exec fast_fn_closures on OTP 29");
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(
        out.status.success() && stdout.contains("FAST_FN_OK"),
        "fast_fn_closures execution failed!\nstdout: {stdout}\nstderr: {stderr}"
    );

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn test_inline_async_await_and_tail_async_codegen_validate_otp29() {
    let dir = temp_dir("inline_async");
    let mod_atom = "sunbeam$test_inline_async".to_string();

    let mut init_fn = empty_fn(0, "__fn_0_init", FunctionKind::ModuleInit);
    let mut leaf = empty_fn(1, "__fn_1_leaf", FunctionKind::Async);
    leaf.arity = 1;
    leaf.params = vec![IrParam {
        local: LocalId(0),
        name: "x".into(),
        is_cell: false,
        default: None,
        is_rest: false,
    }];
    leaf.locals = vec![IrLocal {
        id: LocalId(0),
        name: "x".into(),
        is_cell: false,
    }];
    leaf.body = vec![s(IrStmtKind::Return(Some(e(IrExprKind::Local(LocalId(0))))))];

    let mut caller = empty_fn(2, "__fn_2_caller", FunctionKind::Async);
    caller.arity = 2;
    caller.params = vec![
        IrParam {
            local: LocalId(0),
            name: "f".into(),
            is_cell: false,
            default: None,
            is_rest: false,
        },
        IrParam {
            local: LocalId(1),
            name: "obj".into(),
            is_cell: false,
            default: None,
            is_rest: false,
        },
    ];
    caller.locals = vec![
        IrLocal {
            id: LocalId(0),
            name: "f".into(),
            is_cell: false,
        },
        IrLocal {
            id: LocalId(1),
            name: "obj".into(),
            is_cell: false,
        },
    ];
    caller.body = vec![
        s(IrStmtKind::Expr(e(IrExprKind::Await(Box::new(e(
            IrExprKind::Call {
                callee: Box::new(e(IrExprKind::Local(LocalId(0)))),
                args: vec![IrCallArg::Expr(e(IrExprKind::Int(1)))],
            },
        )))))),
        s(IrStmtKind::Expr(e(IrExprKind::Await(Box::new(e(
            IrExprKind::MethodCall {
                object: Box::new(e(IrExprKind::Local(LocalId(1)))),
                property: Box::new(e(IrExprKind::String("m".into()))),
                args: vec![IrCallArg::Expr(e(IrExprKind::Int(2)))],
            },
        )))))),
        s(IrStmtKind::Return(Some(e(IrExprKind::Call {
            callee: Box::new(e(IrExprKind::Local(LocalId(0)))),
            args: vec![IrCallArg::Expr(e(IrExprKind::Int(3)))],
        })))),
    ];

    init_fn.body = vec![
        s(IrStmtKind::ExportNamed {
            name: "leaf".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(1),
                captures: vec![],
            }),
        }),
        s(IrStmtKind::ExportNamed {
            name: "caller".into(),
            value: e(IrExprKind::MakeClosure {
                func_id: FuncId(2),
                captures: vec![],
            }),
        }),
    ];

    let m = IrModule {
        module_atom: mod_atom.clone(),
        source_path: "inline_async.ts".into(),
        format: ModuleFormat::Esm,
        is_strict: true,
        imports: vec![],
        require_map: vec![],
        init_fn: FuncId(0),
        functions: vec![init_fn, leaf, caller],
    };
    let beam = compile_module(&m).expect("compile inline async module");
    assert_valid_otp29_beam(&mod_atom, &beam);

    let beam_path = dir.join(format!("{mod_atom}.beam"));
    std::fs::write(&beam_path, &beam).unwrap();
    let dis_out = Command::new(find_erl())
        .arg("-noshell")
        .arg("-eval")
        .arg(format!(
            "{{beam_file, _, _, _, _, Code}} = beam_disasm:file(\"{}\"), io:format(\"~p~n\", [Code]), halt(0).",
            beam_path.display()
        ))
        .output()
        .expect("beam_disasm inline_async");
    assert!(dis_out.status.success());
    let dis = String::from_utf8_lossy(&dis_out.stdout);

    assert!(
        dis.contains("{extfunc,sunbeam_rt,call_await1,3}"),
        "expected call_await1/3:\n{dis}"
    );
    assert!(
        dis.contains("{extfunc,sunbeam_rt,call_method_await1,3}"),
        "expected call_method_await1/3:\n{dis}"
    );
    assert!(
        dis.contains("{extfunc,sunbeam_rt,call_tail_async1,3}"),
        "expected call_tail_async1/3:\n{dis}"
    );
    assert!(
        dis.contains("{atom,async_sync}"),
        "expected zero-await async function tagged async_sync:\n{dis}"
    );
    assert!(
        dis.contains("__fn_1_leaf$direct"),
        "expected async function compiled to $direct entry:\n{dis}"
    );
    let _ = std::fs::remove_dir_all(&dir);
}
