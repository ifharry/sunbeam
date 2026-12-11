//! Comprehensive unit tests for `sunbeam-frontend`.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use sunbeam_ir::{
    BinaryOp, CaptureSource, ClassMemberKind, FunctionKind, ImportSource, IrArrayElem,
    IrAssignTarget, IrExpr, IrExprKind, IrFunction, IrObjProp, IrOptionalOp, IrStmt, IrStmtKind,
    LogicalOp, ModuleFormat, UnaryOp, UpdateOp, validate_module,
};

use crate::{
    FrontendOptions, NODE_BUILTINS, TsConfig, compile_project, compile_source,
    compile_source_with_options, extract_erl_module_name, is_node_builtin,
    normalize_node_specifier, strip_jsonc,
};

static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(prefix: &str) -> Self {
        let id = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "sunbeam_frontend_test_{prefix}_{}_{id}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).expect("create temp dir");
        Self { path }
    }

    fn write(&self, rel: &str, content: &str) -> PathBuf {
        let full = self.path.join(rel);
        if let Some(parent) = full.parent() {
            fs::create_dir_all(parent).expect("create parent dir");
        }
        fs::write(&full, content).expect("write file");
        full
    }

    #[allow(dead_code)]
    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn contains_expr(stmts: &[IrStmt], pred: &dyn Fn(&IrExprKind) -> bool) -> bool {
    stmts.iter().any(|s| stmt_contains_expr(s, pred))
}

fn stmt_contains_expr(stmt: &IrStmt, pred: &dyn Fn(&IrExprKind) -> bool) -> bool {
    match &stmt.kind {
        IrStmtKind::Expr(e)
        | IrStmtKind::Throw(e)
        | IrStmtKind::ExportDefault { value: e }
        | IrStmtKind::ExportNamed { value: e, .. } => expr_contains(e, pred),
        IrStmtKind::VarDecl { init: Some(e), .. } | IrStmtKind::Return(Some(e)) => {
            expr_contains(e, pred)
        }
        IrStmtKind::Block(ss) => contains_expr(ss, pred),
        IrStmtKind::If {
            cond,
            then_branch,
            else_branch,
        } => {
            expr_contains(cond, pred)
                || contains_expr(then_branch, pred)
                || contains_expr(else_branch, pred)
        }
        IrStmtKind::While { cond, body, .. } | IrStmtKind::DoWhile { cond, body, .. } => {
            expr_contains(cond, pred) || contains_expr(body, pred)
        }
        IrStmtKind::For {
            init,
            cond,
            update,
            body,
            ..
        } => {
            contains_expr(init, pred)
                || cond.as_ref().is_some_and(|e| expr_contains(e, pred))
                || update.as_ref().is_some_and(|e| expr_contains(e, pred))
                || contains_expr(body, pred)
        }
        IrStmtKind::ForIn { object, body, .. } => {
            expr_contains(object, pred) || contains_expr(body, pred)
        }
        IrStmtKind::ForOf { iterable, body, .. } => {
            expr_contains(iterable, pred) || contains_expr(body, pred)
        }
        IrStmtKind::Switch {
            discriminant,
            cases,
            ..
        } => {
            expr_contains(discriminant, pred)
                || cases.iter().any(|c| {
                    c.test.as_ref().is_some_and(|e| expr_contains(e, pred))
                        || contains_expr(&c.consequent, pred)
                })
        }
        IrStmtKind::Labeled { body, .. } => stmt_contains_expr(body, pred),
        IrStmtKind::Try {
            body,
            catch,
            finally,
        } => {
            contains_expr(body, pred)
                || catch
                    .as_ref()
                    .is_some_and(|c| contains_expr(&c.body, pred))
                || finally.as_ref().is_some_and(|f| contains_expr(f, pred))
        }
        _ => false,
    }
}

fn expr_contains(expr: &IrExpr, pred: &dyn Fn(&IrExprKind) -> bool) -> bool {
    if pred(&expr.kind) {
        return true;
    }
    match &expr.kind {
        IrExprKind::DynamicImport(e)
        | IrExprKind::Require(e)
        | IrExprKind::Await(e)
        | IrExprKind::Unary { operand: e, .. }
        | IrExprKind::ArrayRest { iterable: e, .. }
        | IrExprKind::PrivateMember { object: e, .. } => expr_contains(e, pred),
        IrExprKind::Yield { value, .. } => value.as_ref().is_some_and(|e| expr_contains(e, pred)),
        IrExprKind::InitPrivate { object, value, .. } => {
            expr_contains(object, pred) || expr_contains(value, pred)
        }
        IrExprKind::Member { object, property } | IrExprKind::Delete { object, property } => {
            expr_contains(object, pred) || expr_contains(property, pred)
        }
        IrExprKind::SuperMember {
            super_class,
            property,
        } => expr_contains(super_class, pred) || expr_contains(property, pred),
        IrExprKind::Call { callee, args } | IrExprKind::New { callee, args } => {
            expr_contains(callee, pred)
                || args.iter().any(|a| match a {
                    sunbeam_ir::IrCallArg::Expr(e) | sunbeam_ir::IrCallArg::Spread(e) => {
                        expr_contains(e, pred)
                    }
                })
        }
        IrExprKind::MethodCall {
            object,
            property,
            args,
        } => {
            expr_contains(object, pred)
                || expr_contains(property, pred)
                || args.iter().any(|a| match a {
                    sunbeam_ir::IrCallArg::Expr(e) | sunbeam_ir::IrCallArg::Spread(e) => {
                        expr_contains(e, pred)
                    }
                })
        }
        IrExprKind::SuperCall { super_class, args } => {
            expr_contains(super_class, pred)
                || args.iter().any(|a| match a {
                    sunbeam_ir::IrCallArg::Expr(e) | sunbeam_ir::IrCallArg::Spread(e) => {
                        expr_contains(e, pred)
                    }
                })
        }
        IrExprKind::SuperMethodCall {
            super_class,
            property,
            args,
        } => {
            expr_contains(super_class, pred)
                || expr_contains(property, pred)
                || args.iter().any(|a| match a {
                    sunbeam_ir::IrCallArg::Expr(e) | sunbeam_ir::IrCallArg::Spread(e) => {
                        expr_contains(e, pred)
                    }
                })
        }
        IrExprKind::OptionalChain { base, chain } => {
            expr_contains(base, pred)
                || chain.iter().any(|op| match op {
                    IrOptionalOp::Member { property, .. } => expr_contains(property, pred),
                    IrOptionalOp::Call { args, .. } => args.iter().any(|a| match a {
                        sunbeam_ir::IrCallArg::Expr(e) | sunbeam_ir::IrCallArg::Spread(e) => {
                            expr_contains(e, pred)
                        }
                    }),
                })
        }
        IrExprKind::Binary { left, right, .. } | IrExprKind::Logical { left, right, .. } => {
            expr_contains(left, pred) || expr_contains(right, pred)
        }
        IrExprKind::Conditional {
            cond,
            consequent,
            alternate,
        } => {
            expr_contains(cond, pred)
                || expr_contains(consequent, pred)
                || expr_contains(alternate, pred)
        }
        IrExprKind::Assign { target, value }
        | IrExprKind::CompoundAssign { target, value, .. }
        | IrExprKind::LogicalAssign { target, value, .. } => {
            target_contains(target, pred) || expr_contains(value, pred)
        }
        IrExprKind::Update { target, .. } => target_contains(target, pred),
        IrExprKind::Sequence(list) | IrExprKind::TemplateLiteral { exprs: list, .. } => {
            list.iter().any(|e| expr_contains(e, pred))
        }
        IrExprKind::TaggedTemplate {
            tag,
            this_expr,
            exprs,
            ..
        } => {
            expr_contains(tag, pred)
                || this_expr.as_ref().is_some_and(|e| expr_contains(e, pred))
                || exprs.iter().any(|e| expr_contains(e, pred))
        }
        IrExprKind::Array(elems) => elems.iter().any(|el| match el {
            IrArrayElem::Expr(e) | IrArrayElem::Spread(e) => expr_contains(e, pred),
            IrArrayElem::Hole => false,
        }),
        IrExprKind::Object(props) => props.iter().any(|p| match p {
            IrObjProp::KeyValue { key, value } => {
                expr_contains(key, pred) || expr_contains(value, pred)
            }
            IrObjProp::Getter { key, func } | IrObjProp::Setter { key, func } => {
                expr_contains(key, pred) || expr_contains(func, pred)
            }
            IrObjProp::Spread(e) => expr_contains(e, pred),
        }),
        IrExprKind::Class {
            super_class,
            members,
            ..
        } => {
            super_class.as_ref().is_some_and(|e| expr_contains(e, pred))
                || members
                    .iter()
                    .any(|m| expr_contains(&m.key, pred) || expr_contains(&m.func, pred))
        }
        IrExprKind::ObjectRest {
            source,
            excluded_keys,
        } => expr_contains(source, pred) || excluded_keys.iter().any(|e| expr_contains(e, pred)),
        IrExprKind::BlockExpr { stmts, result } => {
            contains_expr(stmts, pred) || expr_contains(result, pred)
        }
        _ => false,
    }
}

fn target_contains(target: &IrAssignTarget, pred: &dyn Fn(&IrExprKind) -> bool) -> bool {
    match target {
        IrAssignTarget::Member { object, property } => {
            expr_contains(object, pred) || expr_contains(property, pred)
        }
        IrAssignTarget::PrivateMember { object, .. } => expr_contains(object, pred),
        IrAssignTarget::SuperMember {
            super_class,
            property,
        } => expr_contains(super_class, pred) || expr_contains(property, pred),
        _ => false,
    }
}

fn find_fn<'a>(module: &'a sunbeam_ir::IrModule, name: &str) -> &'a IrFunction {
    module
        .functions
        .iter()
        .find(|f| f.js_name == name)
        .unwrap_or_else(|| {
            panic!(
                "function '{name}' not found; available: {:?}",
                module
                    .functions
                    .iter()
                    .map(|f| (&f.beam_name, &f.js_name, f.kind))
                    .collect::<Vec<_>>()
            )
        })
}

// ============================================================================
// 1. tsconfig.json & JSONC tests
// ============================================================================

#[test]
fn test_strip_jsonc_and_tsconfig_extends() {
    let jsonc = r#"{
        // single line comment
        "compilerOptions": {
            "baseUrl": ".", /* block comment */
            "paths": {
                "@/*": ["src/*"], // trailing comma inside array & object
                "url-with-slashes": ["https://example.com/*"],
            },
            "jsx": "react",
            "jsxFactory": "h",
        },
        "include": ["src/**/*",],
    }"#;
    let stripped = strip_jsonc(jsonc);
    let parsed: serde_json::Value = serde_json::from_str(&stripped).expect("valid json");
    assert_eq!(
        parsed["compilerOptions"]["paths"]["url-with-slashes"][0],
        "https://example.com/*"
    );

    let tmp = TempDir::new("tsconfig_extends");
    tmp.write(
        "tsconfig.base.json",
        r#"{
            // base config
            "compilerOptions": {
                "strict": true,
                "jsx": "react",
                "jsxFactory": "createElement",
                "baseUrl": ".",
                "paths": {
                    "@shared/*": ["shared/*"]
                }
            }
        }"#,
    );
    let leaf = tmp.write(
        "tsconfig.json",
        r#"{
            "extends": "./tsconfig.base.json",
            "compilerOptions": {
                "outDir": "dist",
                "paths": {
                    "@app/*": ["src/*"]
                }
            },
            "include": ["src"],
            "exclude": ["node_modules"]
        }"#,
    );

    let cfg = TsConfig::load(&leaf).expect("load tsconfig");
    assert_eq!(cfg.compiler_options.strict, Some(true));
    assert_eq!(cfg.compiler_options.jsx.as_deref(), Some("react"));
    assert_eq!(
        cfg.compiler_options.jsx_factory.as_deref(),
        Some("createElement")
    );
    assert_eq!(cfg.compiler_options.out_dir.as_deref(), Some("dist"));
    assert!(cfg.compiler_options.paths.contains_key("@shared/*"));
    assert!(cfg.compiler_options.paths.contains_key("@app/*"));

    let resolved = cfg.resolve_path_alias("@app/utils/math");
    assert_eq!(resolved.len(), 1);
    assert!(resolved[0].ends_with("src/utils/math"));
}

// ============================================================================
// 2. Resolver tests: Node builtins, OTP, .erl externs, ESM .js->.ts, circular
// ============================================================================

#[test]
fn test_node_builtins_classification() {
    for &name in NODE_BUILTINS {
        assert!(is_node_builtin(name), "bare {name} must be builtin");
        let prefixed = format!("node:{name}");
        assert!(is_node_builtin(&prefixed), "{prefixed} must be builtin");
        assert_eq!(normalize_node_specifier(name), Some(name.to_string()));
        assert_eq!(normalize_node_specifier(&prefixed), Some(name.to_string()));
    }
    assert!(is_node_builtin("node:sqlite"));
    assert!(is_node_builtin("sqlite"));
    assert!(is_node_builtin("fs/promises"));
    assert!(is_node_builtin("node:fs/promises"));
    assert!(is_node_builtin("assert/strict"));
    assert!(is_node_builtin("timers/promises"));
    assert!(is_node_builtin("readline/promises"));
    assert!(!is_node_builtin("./fs"));
    assert!(!is_node_builtin("lodash"));
}

#[test]
fn test_extract_erl_module_name() {
    let src1 = "% comment -module(fake).\n-module(kv_server).\n-export([start/0]).\n";
    assert_eq!(
        extract_erl_module_name(src1, Path::new("other.erl")),
        "kv_server"
    );

    let src2 = "  - module ( 'my_quoted_mod' ) .\n";
    assert_eq!(
        extract_erl_module_name(src2, Path::new("other.erl")),
        "my_quoted_mod"
    );

    let src3 = "% no module attribute here\n";
    assert_eq!(
        extract_erl_module_name(src3, Path::new("/a/b/fallback_math.erl")),
        "fallback_math"
    );
}

#[test]
fn test_project_resolution_all_four_categories_and_circular_imports() {
    let tmp = TempDir::new("full_graph");
    tmp.write(
        "tsconfig.json",
        r#"{
            "compilerOptions": {
                "baseUrl": ".",
                "paths": {
                    "@lib/*": ["src/lib/*"]
                }
            }
        }"#,
    );
    tmp.write(
        "package.json",
        r#"{ "name": "demo", "type": "module" }"#,
    );
    tmp.write(
        "src/erl/math_extern.erl",
        "% Math helper\n-module(custom_math_ext).\n-export([add/2]).\nadd(A, B) -> A + B.\n",
    );
    tmp.write(
        "src/lib/b.ts",
        r#"
        import { fromA } from "../a.js"; // TS ESM .js -> .ts remapping + circular!
        export function fromB(x: number): number { return x > 0 ? fromA(x - 1) : 0; }
        "#,
    );
    tmp.write(
        "src/a.ts",
        r#"
        import { fromB } from "@lib/b";
        export function fromA(x: number): number { return x > 0 ? fromB(x - 1) : 1; }
        "#,
    );
    tmp.write(
        "node_modules/mini-pkg/package.json",
        r#"{ "name": "mini-pkg", "exports": { ".": "./index.mjs" } }"#,
    );
    tmp.write(
        "node_modules/mini-pkg/index.mjs",
        r#"export const VERSION = "1.0.0";"#,
    );
    tmp.write("src/data.json", r#"{ "hello": "beam", "n": 7 }"#);

    let entry = tmp.write(
        "src/index.ts",
        r#"
        import fs from "node:fs";
        import * as path from "path";
        import * as lists from "otp:lists";
        import * as ets from "otp:ets";
        import * as mathExt from "./erl/math_extern.erl";
        import * as kv from "erl:kv_server";
        import { fromA } from "./a.js";
        import { VERSION } from "mini-pkg";
        import data from "./data.json";
        import type { NonExistentTypeOnly } from "./does-not-exist-type-only";

        export const out = [fs, path, lists, ets, mathExt, kv, fromA(4), VERSION, data];
        "#,
    );

    let project = compile_project(&entry, &FrontendOptions::default()).expect("compile project");

    // Entry + a.ts + b.ts + mini-pkg/index.mjs + data.json = 5 compiled modules
    assert_eq!(project.modules.len(), 5, "modules: {:?}", project.modules.iter().map(|m| &m.source_path).collect::<Vec<_>>());
    for m in &project.modules {
        assert_eq!(validate_module(m), Ok(()));
    }

    // `.erl` extern file discovered and `-module(custom_math_ext).` extracted!
    assert_eq!(project.erl_externs.len(), 1);
    assert_eq!(project.erl_externs[0].module_atom, "custom_math_ext");
    assert!(project.erl_externs[0].source_path.ends_with("math_extern.erl"));

    // Verify all 4 import categories present on entry module
    let entry_mod = project
        .modules
        .iter()
        .find(|m| m.module_atom == project.entry_module)
        .expect("entry module");

    assert!(entry_mod.imports.iter().any(|i| matches!(
        &i.source,
        ImportSource::NodeBuiltin { specifier } if specifier == "fs"
    )));
    assert!(entry_mod.imports.iter().any(|i| matches!(
        &i.source,
        ImportSource::NodeBuiltin { specifier } if specifier == "path"
    )));
    assert!(entry_mod.imports.iter().any(|i| matches!(
        &i.source,
        ImportSource::OtpModule { module_atom } if module_atom == "lists"
    )));
    assert!(entry_mod.imports.iter().any(|i| matches!(
        &i.source,
        ImportSource::OtpModule { module_atom } if module_atom == "ets"
    )));
    assert!(entry_mod.imports.iter().any(|i| matches!(
        &i.source,
        ImportSource::ErlExtern { module_atom, source_path: Some(_) } if module_atom == "custom_math_ext"
    )));
    assert!(entry_mod.imports.iter().any(|i| matches!(
        &i.source,
        ImportSource::ErlExtern { module_atom, source_path: None } if module_atom == "kv_server"
    )));
}

// ============================================================================
// 3. TypeScript syntax stripping, enums, namespaces, parameter properties, JSX
// ============================================================================

#[test]
fn test_typescript_stripping_enums_namespaces_param_props() {
    let src = r#"
        interface Greeter {
            greet(name: string): string;
        }
        type Id<T> = T;
        declare const ambientVal: number;

        function overload(x: number): number;
        function overload(x: string): string;
        function overload(x: number | string): number | string {
            return x;
        }

        export enum Direction {
            Up = 1,
            Down,
            Left,
            Right,
        }

        export enum Color {
            Red = "RED",
            Blue = "BLUE",
        }

        export const enum Flags {
            Read = 1,
            Write = 2,
        }

        export namespace MathNS {
            export function square(n: number): number {
                return n * n;
            }
        }
        export namespace MathNS {
            export const PI: number = 3.14159;
        }

        abstract class Base {
            abstract label(): string;
        }

        export class User extends Base implements Greeter {
            override label(): string {
                return this.name;
            }
            constructor(public name: string, private readonly age: number) {
                super();
            }
            greet(who: string): string {
                const n = (this.age as number) satisfies number;
                const forced = who!;
                return `${this.name} (${n}) greets ${forced}`;
            }
        }

        export const testVal: Id<number> = overload(Direction.Down + Flags.Write) as number;
    "#;

    let module = compile_source(src, "src/ts_features.ts").expect("compile TS features");
    assert_eq!(validate_module(&module), Ok(()));

    let init = &module.functions[module.init_fn.0 as usize];
    // Verify exports for Direction, Color, Flags, MathNS, User, testVal
    let export_names: Vec<&str> = init
        .body
        .iter()
        .filter_map(|s| match &s.kind {
            IrStmtKind::ExportNamed { name, .. } => Some(name.as_str()),
            _ => None,
        })
        .collect();
    for expected in ["Direction", "Color", "Flags", "MathNS", "User", "testVal"] {
        assert!(
            export_names.contains(&expected),
            "missing export {expected} in {export_names:?}"
        );
    }

    // Verify User constructor initializes parameter properties `this.name = name`, `this.age = age`
    let ctor = module
        .functions
        .iter()
        .find(|f| f.kind == FunctionKind::ClassConstructor && f.js_name == "User")
        .expect("User constructor");
    assert!(contains_expr(&ctor.body, &|k| matches!(
        k,
        IrExprKind::Assign {
            target: IrAssignTarget::Member { property, .. },
            ..
        } if matches!(&property.kind, IrExprKind::String(s) if s == "name")
    )));
    assert!(contains_expr(&ctor.body, &|k| matches!(
        k,
        IrExprKind::SuperCall { .. }
    )));
}

#[test]
fn test_tsx_classic_and_custom_factory() {
    let src = r#"
        function h(tag: any, props: any, ...children: any[]) {
            return { tag, props, children };
        }
        const Frag = Symbol("Frag");

        interface Props { title: string; count: number; }
        function Card({ title, count }: Props) {
            return (
                <>
                    <div className="card" data-n={count}>
                        <h1>{title}</h1>
                    </div>
                </>
            );
        }
        export const el = <Card title="hi" count={3} />;
    "#;

    let mut cfg = TsConfig::default();
    cfg.compiler_options.jsx = Some("react".into());
    cfg.compiler_options.jsx_factory = Some("h".into());
    cfg.compiler_options.jsx_fragment_factory = Some("Frag".into());

    let module = compile_source_with_options(
        src,
        "src/App.tsx",
        &FrontendOptions {
            tsconfig: Some(cfg),
            ..Default::default()
        },
    )
    .expect("compile TSX");
    assert_eq!(validate_module(&module), Ok(()));

    let card = find_fn(&module, "Card");
    // `h` should be called (captured from module scope) with "div" and "h1"
    assert!(contains_expr(&card.body, &|k| matches!(
        k,
        IrExprKind::String(s) if s == "div"
    )));
    assert!(contains_expr(&card.body, &|k| matches!(
        k,
        IrExprKind::String(s) if s == "h1"
    )));
}

#[test]
fn test_parse_error_reports_file_line_column() {
    let err = compile_source("const x = 1;\nconst y = (;\n", "src/broken.ts")
        .expect_err("should fail parse");
    let msg = err.to_string();
    assert!(msg.contains("src/broken.ts"), "msg: {msg}");
    assert!(msg.contains(":2:"), "expected line 2 in msg: {msg}");
}

// ============================================================================
// 4. Closures, mutable cells, hoisting, `this`, `arguments`, `for (let)`
// ============================================================================

#[test]
fn test_closure_mutable_cell_and_multi_level_capture() {
    let src = r#"
        export function makeCounter(start: number) {
            let count = start;
            return () => {
                return () => ++count;
            };
        }
    "#;

    let module = compile_source(src, "counter.ts").expect("compile");
    let outer = find_fn(&module, "makeCounter");
    // `count` must be promoted to a mutable cell!
    let count_local = outer
        .locals
        .iter()
        .find(|l| l.name == "count")
        .expect("count local");
    assert!(count_local.is_cell, "captured `count` must have is_cell=true");

    // Inner-most arrow must capture `count` as CellCapture and update it via CellCapture!
    let innermost = module
        .functions
        .iter()
        .find(|f| {
            f.kind == FunctionKind::Arrow
                && contains_expr(&f.body, &|k| {
                    matches!(
                        k,
                        IrExprKind::Update {
                            op: UpdateOp::Increment,
                            prefix: true,
                            target: IrAssignTarget::CellCapture(_)
                        }
                    )
                })
        })
        .expect("innermost arrow updating CellCapture");
    assert_eq!(innermost.captures.len(), 1);
    assert!(innermost.captures[0].is_cell);
    assert!(matches!(
        innermost.captures[0].source,
        CaptureSource::ParentCapture(_)
    ));
}

#[test]
fn test_for_let_per_iteration_capture() {
    let src = r#"
        export function makeFns() {
            const fns: Array<() => number> = [];
            for (let i = 0; i < 3; i++) {
                fns.push(() => i);
            }
            return fns;
        }
    "#;

    let module = compile_source(src, "for_let.ts").expect("compile");
    let f = find_fn(&module, "makeFns");
    let i_local = f.locals.iter().find(|l| l.name == "i").expect("i local");
    assert!(i_local.is_cell);

    // Must have lowered to a While loop with a per-iteration VarDecl re-allocating the cell!
    let has_per_iter_while = f.body.iter().any(|s| match &s.kind {
        IrStmtKind::Block(stmts) => stmts.iter().any(|inner| {
            matches!(&inner.kind, IrStmtKind::While { body, .. } if body.iter().any(|bs| {
                matches!(&bs.kind, IrStmtKind::If { then_branch, .. } if then_branch.iter().any(|ts| {
                    matches!(&ts.kind, IrStmtKind::VarDecl { local, is_cell: true, .. } if *local == i_local.id)
                }))
            }))
        }),
        _ => false,
    });
    assert!(
        has_per_iter_while,
        "expected per-iteration fresh cell re-binding in for(let) loop"
    );
}

#[test]
fn test_lexical_this_in_sync_and_async_arrows_and_arguments() {
    let src = r#"
        export function outer() {
            const syncArrow = () => this.x + arguments.length;
            const asyncArrow = async () => await Promise.resolve(this.y);
            return [syncArrow, asyncArrow];
        }
    "#;

    let module = compile_source(src, "this_args.ts").expect("compile");
    let outer = find_fn(&module, "outer");
    assert!(outer.uses_this);
    assert!(outer.uses_arguments);

    // Sync arrow captures ParentThis
    let sync_arrow = module
        .functions
        .iter()
        .find(|f| f.kind == FunctionKind::Arrow)
        .expect("sync arrow");
    assert!(sync_arrow
        .captures
        .iter()
        .any(|c| c.source == CaptureSource::ParentThis && !c.is_cell));

    // Async arrow has kind=Async AND ALSO captures ParentThis!
    let async_arrow = module
        .functions
        .iter()
        .find(|f| f.kind == FunctionKind::Async)
        .expect("async arrow");
    assert!(async_arrow
        .captures
        .iter()
        .any(|c| c.source == CaptureSource::ParentThis && !c.is_cell));
}

#[test]
fn test_hoisting_var_and_functions() {
    let src = r#"
        export function run() {
            const early = helper(3);
            var hoisted = 10;
            function helper(n: number) {
                return n + (hoisted || 1);
            }
            return early + hoisted;
        }
    "#;

    let module = compile_source(src, "hoist.ts").expect("compile");
    let run = find_fn(&module, "run");
    // `function helper` must be assigned BEFORE `helper(3)` is called!
    let closure_pos = run
        .body
        .iter()
        .position(|s| stmt_contains_expr(s, &|k| matches!(k, IrExprKind::MakeClosure { .. })))
        .expect("hoisted MakeClosure");
    let call_pos = run
        .body
        .iter()
        .position(|s| stmt_contains_expr(s, &|k| matches!(k, IrExprKind::Call { .. })))
        .expect("call to helper(3)");
    assert!(closure_pos < call_pos, "function helper must hoist above call");
}

#[test]
fn test_recursive_hoisted_function_single_cell() {
    let src = r#"
        export const Fragment = "__frag__";
        export function render(node: any): string {
            if (typeof node === "string") return node;
            if (node.tag === Fragment) return node.children.map(render).join("");
            return render(node.child);
        }
        export function mutualA(n: number): number { return n <= 0 ? 0 : mutualB(n - 1); }
        export function mutualB(n: number): number { return n <= 0 ? 1 : mutualA(n - 1); }
    "#;
    let module = compile_source(src, "recursive.ts").expect("compile recursive");
    assert_eq!(validate_module(&module), Ok(()));

    let init = &module.functions[module.init_fn.0 as usize];
    // Fragment, render (self-recursive), and mutualB (forward-captured by mutualA) MUST be
    // single prologue-allocated cells initialized via Assign(CellLocal), with NO VarDecl at root.
    // mutualA is already initialized before mutualB captures it and never reassigned, so it is
    // unboxed (`is_cell = false`)!
    for name in ["Fragment", "render", "mutualB"] {
        let loc = init
            .locals
            .iter()
            .find(|l| l.name == name)
            .unwrap_or_else(|| panic!("missing local {name}"));
        assert!(loc.is_cell, "{name} must have is_cell=true");
        let has_vardecl = init
            .body
            .iter()
            .any(|s| matches!(s.kind, IrStmtKind::VarDecl { local, .. } if local == loc.id));
        assert!(
            !has_vardecl,
            "{name} must not emit VarDecl at root (prologue already allocates cell)"
        );
        let has_cell_assign = init.body.iter().any(|s| {
            stmt_contains_expr(s, &|k| {
                matches!(
                    k,
                    IrExprKind::Assign {
                        target: IrAssignTarget::CellLocal(id),
                        ..
                    } if *id == loc.id
                )
            })
        });
        assert!(
            has_cell_assign,
            "{name} must initialize its prologue cell via Assign(CellLocal)"
        );
    }
    let mutual_a = init
        .locals
        .iter()
        .find(|l| l.name == "mutualA")
        .expect("mutualA local");
    assert!(
        !mutual_a.is_cell,
        "mutualA is initialized before mutualB captures it and never mutated, so it stays unboxed"
    );
}

#[test]
fn test_forward_class_and_mutual_recursion_cell_capture() {
    let src = r#"
        export function makeWidget() {
            return new Widget(7);
        }
        class Widget {
            constructor(public val: number) {}
        }
        export const isEven = (n: number): boolean => (n === 0 ? true : isOdd(n - 1));
        export const isOdd = (n: number): boolean => (n === 0 ? false : isEven(n - 1));
    "#;
    let module = compile_source(src, "mutual.ts").expect("compile mutual");
    assert_eq!(validate_module(&module), Ok(()));

    let init = &module.functions[module.init_fn.0 as usize];
    // Widget and isOdd are captured BEFORE their initializers run -> must be prologue-allocated cells!
    for name in ["Widget", "isOdd"] {
        let loc = init
            .locals
            .iter()
            .find(|l| l.name == name)
            .unwrap_or_else(|| panic!("missing local {name}"));
        assert!(loc.is_cell, "{name} must be promoted to cell");
        assert!(
            !init
                .body
                .iter()
                .any(|s| matches!(s.kind, IrStmtKind::VarDecl { local, .. } if local == loc.id)),
            "{name} must not emit duplicate VarDecl at module root"
        );
        assert!(init.body.iter().any(|s| {
            stmt_contains_expr(s, &|k| {
                matches!(
                    k,
                    IrExprKind::Assign {
                        target: IrAssignTarget::CellLocal(id),
                        ..
                    } if *id == loc.id
                )
            })
        }));
    }
    // isEven is initialized BEFORE isOdd captures it and never mutated -> unboxed (is_cell = false)!
    let is_even = init
        .locals
        .iter()
        .find(|l| l.name == "isEven")
        .expect("isEven local");
    assert!(!is_even.is_cell);
}

#[test]
fn test_unboxed_immutable_captures_and_sibling_mutation_reconciliation() {
    let src = r#"
        export function unboxedBench(workerId: number, port: any) {
            const ROUND_TRIPS = 20000;
            let neverMutated = workerId + 1;
            const reader = () => ROUND_TRIPS + neverMutated + port.id;
            return reader;
        }

        export function siblingMutated() {
            let count = 0;
            const get = () => () => count;
            const inc = () => ++count;
            return [get, inc];
        }

        export function mutatedAfterCapture() {
            let x = 1;
            const read = () => x;
            x = 2;
            return read;
        }

        export function varInsideLoop() {
            const fns: Array<() => number> = [];
            for (let i = 0; i < 3; i++) {
                var y = i;
                fns.push(() => y);
            }
            return fns;
        }
    "#;
    let module = compile_source(src, "unboxed_captures.ts").expect("compile unboxed");
    assert_eq!(validate_module(&module), Ok(()));

    // 1. All immutable captures in `unboxedBench` MUST have is_cell == false!
    let bench = find_fn(&module, "unboxedBench");
    for name in ["workerId", "port", "ROUND_TRIPS", "neverMutated"] {
        let loc = bench
            .locals
            .iter()
            .find(|l| l.name == name)
            .unwrap_or_else(|| panic!("missing {name}"));
        assert!(!loc.is_cell, "immutable {name} must NOT be boxed in a cell");
    }
    let reader_arrow = module
        .functions
        .iter()
        .find(|f| f.kind == FunctionKind::Arrow && f.captures.len() == 3)
        .expect("reader arrow capturing ROUND_TRIPS, neverMutated, port");
    assert!(
        reader_arrow.captures.iter().all(|c| !c.is_cell),
        "all captures of reader arrow must be unboxed"
    );
    assert!(
        !contains_expr(&reader_arrow.body, &|k| matches!(k, IrExprKind::CellCapture(_))),
        "reader arrow must use Capture, never CellCapture"
    );

    // 2. Sibling 2-level read closure `get = () => () => count` reconciled to CellCapture!
    let sib = find_fn(&module, "siblingMutated");
    assert!(sib.locals.iter().any(|l| l.name == "count" && l.is_cell));
    let inner_get = module
        .functions
        .iter()
        .find(|f| {
            f.kind == FunctionKind::Arrow
                && f.captures.len() == 1
                && f.captures[0].name == "count"
                && matches!(f.captures[0].source, CaptureSource::ParentCapture(_))
        })
        .expect("inner get arrow");
    assert!(inner_get.captures[0].is_cell);
    assert!(contains_expr(&inner_get.body, &|k| matches!(
        k,
        IrExprKind::CellCapture(_)
    )));

    // 3. `let x = 1; const read = () => x; x = 2;` reconciled to CellCapture!
    let mut_after = find_fn(&module, "mutatedAfterCapture");
    assert!(mut_after.locals.iter().any(|l| l.name == "x" && l.is_cell));
    let read_fn = module
        .functions
        .iter()
        .find(|f| f.kind == FunctionKind::Arrow && f.captures.len() == 1 && f.captures[0].name == "x")
        .expect("read arrow");
    assert!(read_fn.captures[0].is_cell);
    assert!(contains_expr(&read_fn.body, &|k| matches!(
        k,
        IrExprKind::CellCapture(_)
    )));

    // 4. Function-scoped `var y = i` inside a loop MUST remain a mutable cell!
    let var_loop = find_fn(&module, "varInsideLoop");
    assert!(
        var_loop.locals.iter().any(|l| l.name == "y" && l.is_cell),
        "var y assigned inside a loop must be a cell"
    );
}

#[test]
fn test_block_shadowing_and_named_fn_expr_and_dynamic_import() {
    let src = r#"
        export async function testAll(dynPath: string) {
            let x = 1;
            {
                let x = 2;
                x += 10;
            }
            const fact = function f(n: number): number {
                return n <= 1 ? 1 : n * f(n - 1);
            };
            const m1 = await import("otp:lists");
            const m2 = await import(dynPath);
            return [x, fact(5), m1, m2];
        }
    "#;
    let module = compile_source(src, "shadow_dyn.ts").expect("compile");
    assert_eq!(validate_module(&module), Ok(()));
    assert!(module.imports.iter().any(|i| matches!(
        &i.source,
        ImportSource::OtpModule { module_atom } if module_atom == "lists"
    )));
    let f = find_fn(&module, "testAll");
    // Two distinct locals named "x"
    let x_count = f.locals.iter().filter(|l| l.name == "x").count();
    assert_eq!(x_count, 2, "expected 2 distinct locals for shadowed x");
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::DynamicImport(_))));
}

#[test]
fn test_for_of_destructuring_capture_and_private_in() {
    let src = r#"
        export class Box {
            #val: number;
            constructor(v: number) { this.#val = v; }
            static hasVal(obj: any) { return #val in obj; }
            static maybeVal(obj: any) { return obj?.#val; }
        }
        export function captureEntries(entries: [string, number][]) {
            const fns: Array<() => any> = [];
            for (const [k, v] of entries) {
                fns.push(() => `${k}=${v}`);
            }
            for (let [a, b] of entries) {
                fns.push(() => `${a}=${++b}`);
            }
            return fns;
        }
    "#;
    let module = compile_source(src, "forof_priv.ts").expect("compile");
    assert_eq!(validate_module(&module), Ok(()));
    let cap = find_fn(&module, "captureEntries");
    // Immutable `const [k, v]` and never-mutated `a` stay unboxed (per-iteration copy in EnvTuple),
    // while mutated `b` (`++b`) is promoted to a per-iteration mutable cell!
    assert!(cap.locals.iter().any(|l| l.name == "k" && !l.is_cell));
    assert!(cap.locals.iter().any(|l| l.name == "v" && !l.is_cell));
    assert!(cap.locals.iter().any(|l| l.name == "a" && !l.is_cell));
    assert!(cap.locals.iter().any(|l| l.name == "b" && l.is_cell));
}

#[test]
fn test_dts_file_compiles_cleanly() {
    let src = r#"
        export interface Foo { bar: string; }
        export declare function baz(x: number): void;
        export type Qux = Foo | number;
    "#;
    let module = compile_source(src, "types.d.ts").expect("compile .d.ts");
    assert_eq!(validate_module(&module), Ok(()));
}

// ============================================================================
// 7. CJS require_map, optional requires, require.resolve, JSON literals,
//    fn.length formal arity, dual exports, and real npm Express compilation
// ============================================================================

#[test]
fn test_cjs_optional_require_require_resolve_and_first_class_require() {
    let tmp = TempDir::new("cjs_optional");
    tmp.write("helper.js", "module.exports = { ok: true };");
    let entry = tmp.write(
        "index.cjs",
        r#"
        const helper = require("./helper");
        const resolved = require.resolve("./helper");
        let opt = null;
        try {
            opt = require("nonexistent-optional-native-dep");
        } catch (e) {
            opt = e;
        }
        const tReq = typeof require;
        const tMod = typeof module;
        const tExp = typeof exports;
        const tFile = typeof __filename;
        const tDir = typeof __dirname;
        const isMain = require.main === module;
        const cache = require.cache;
        module.exports = { helper, resolved, opt, tReq, tMod, tExp, tFile, tDir, isMain, cache };
        "#,
    );

    let project = compile_project(&entry, &FrontendOptions::default()).expect("compile CJS");
    assert_eq!(project.modules.len(), 2);
    let idx = project
        .modules
        .iter()
        .find(|m| m.module_atom == project.entry_module)
        .expect("entry module");
    assert_eq!(idx.format, ModuleFormat::Cjs);
    // `./helper` is in require_map; unresolved optional dep is omitted (runtime throws MODULE_NOT_FOUND)
    assert!(idx.require_map.iter().any(|(s, _)| s == "./helper"));
    assert!(!idx
        .require_map
        .iter()
        .any(|(s, _)| s == "nonexistent-optional-native-dep"));

    let init = &idx.functions[idx.init_fn.0 as usize];
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::RequireResolve(_))));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::RequireFunction)));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::CjsFilename)));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::CjsDirname)));
    // typeof require/module/exports/__filename/__dirname must NOT be TypeofGlobal in CJS!
    assert!(!contains_expr(&init.body, &|k| matches!(k, IrExprKind::TypeofGlobal(_))));
}

#[test]
fn test_strict_mjs_esm_has_no_cjs_globals_and_supports_import_meta() {
    let src = r#"
        export const tReq = typeof require;
        export const tMod = typeof module;
        export const url = import.meta.url;
        export const file = import.meta.filename;
        export const dir = import.meta.dirname;
    "#;
    let module = compile_source(src, "strict.mjs").expect("compile mjs");
    assert_eq!(module.format, ModuleFormat::Esm);
    let init = &module.functions[module.init_fn.0 as usize];
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::TypeofGlobal(n) if n == "require")));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::TypeofGlobal(n) if n == "module")));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::ImportMetaUrl)));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::CjsFilename)));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::CjsDirname)));
}

#[test]
fn test_json_module_lowers_to_json_literal() {
    let raw = r#"{"application/json":{"extensions":["json"],"compressible":true}}"#;
    let module = compile_source(raw, "db.json").expect("compile json");
    assert_eq!(validate_module(&module), Ok(()));
    let init = &module.functions[module.init_fn.0 as usize];
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::JsonLiteral(s) if s == raw)));
}

#[test]
fn test_formal_arity_fn_length_es_spec() {
    let src = r#"
        export function zero() {}
        export function middleware3(req: any, res: any, next: any) { return [req, res, next]; }
        export function errorMiddleware4(err: any, req: any, res: any, next: any) { return [err, req, res, next]; }
        export function withDefault(a: number, b: number = 1, c?: number) { return a + b + (c ?? 0); }
        export function withRest(a: number, b: number, ...rest: number[]) { return a + b + rest.length; }
        export function withDestructure({ a }: any, [b]: any, c = 3) { return a + b + c; }
        export function withThisParam(this: any, x: number, y?: string) { return [this, x, y]; }
    "#;
    let module = compile_source(src, "arity.ts").expect("compile arity");
    assert_eq!(find_fn(&module, "zero").arity, 0);
    assert_eq!(find_fn(&module, "middleware3").arity, 3);
    assert_eq!(find_fn(&module, "errorMiddleware4").arity, 4);
    assert_eq!(find_fn(&module, "withDefault").arity, 1);
    assert_eq!(find_fn(&module, "withRest").arity, 2);
    assert_eq!(find_fn(&module, "withDestructure").arity, 2);
    assert_eq!(find_fn(&module, "withThisParam").arity, 2);
}

#[test]
fn test_dual_esm_cjs_exports_and_scoped_package_resolution() {
    let tmp = TempDir::new("dual_exports");
    tmp.write(
        "node_modules/@acme/dual/package.json",
        r#"{
            "name": "@acme/dual",
            "exports": {
                ".": {
                    "import": "./esm.mjs",
                    "require": "./cjs.cjs"
                }
            }
        }"#,
    );
    tmp.write("node_modules/@acme/dual/esm.mjs", "export const kind = 'esm';");
    tmp.write("node_modules/@acme/dual/cjs.cjs", "module.exports = { kind: 'cjs' };");
    tmp.write("cjs_user.cjs", "module.exports = require('@acme/dual');");
    let entry = tmp.write(
        "entry.mjs",
        r#"
        import { kind } from "@acme/dual";
        import cjsUser from "./cjs_user.cjs";
        export const both = [kind, cjsUser];
        "#,
    );

    let project = compile_project(&entry, &FrontendOptions::default()).expect("compile dual");
    assert_eq!(project.modules.len(), 4, "entry.mjs + esm.mjs + cjs_user.cjs + cjs.cjs");
    assert!(project.modules.iter().any(|m| m.source_path.ends_with("esm.mjs")));
    assert!(project.modules.iter().any(|m| m.source_path.ends_with("cjs.cjs")));
}

#[test]
fn test_cjs_reassigned_exports_binding_debug_idiom() {
    let src = r#"
        function createDebug() {}
        exports = module.exports = createDebug;
        exports.formatters = {};
        function getFormatters() {
            return exports.formatters;
        }
        exports.getFormatters = getFormatters;
    "#;
    let module = compile_source(src, "debug.js").expect("compile debug.js idiom");
    assert_eq!(module.format, ModuleFormat::Cjs);
    assert_eq!(validate_module(&module), Ok(()));

    let init = &module.functions[module.init_fn.0 as usize];
    // `exports` must be a local variable (promoted to cell because `getFormatters` captures it),
    // NOT a global assignment!
    let exp_local = init
        .locals
        .iter()
        .find(|l| l.name == "exports")
        .expect("exports local");
    assert!(exp_local.is_cell, "captured exports must be a mutable cell");
    assert!(!contains_expr(&init.body, &|k| matches!(
        k,
        IrExprKind::Assign {
            target: IrAssignTarget::Global(g),
            ..
        } if g == "exports"
    )));
    // Subsequent `exports.formatters = {}` must read CellLocal(exports), NOT ExportsObject!
    assert!(contains_expr(&init.body, &|k| matches!(
        k,
        IrExprKind::Assign {
            target: IrAssignTarget::Member { object, property },
            ..
        } if matches!(object.kind, IrExprKind::CellLocal(id) if id == exp_local.id)
            && matches!(&property.kind, IrExprKind::String(s) if s == "formatters")
    )));
}

#[test]
fn test_esm_create_require_discovers_cjs_dependencies() {
    let tmp = TempDir::new("esm_create_require");
    tmp.write("common/sub.js", "module.exports = { v: 42 };");
    tmp.write(
        "common/index.js",
        "const sub = require('./sub.js'); module.exports = { sub };",
    );
    tmp.write(
        "common/index.mjs",
        r#"
        import { createRequire } from 'module';
        const require = createRequire(import.meta.url);
        const common = require('./index.js');
        export { common };
        "#,
    );
    tmp.write("common/direct.cjs", "module.exports = { direct: true };");
    let entry = tmp.write(
        "test-esm.mjs",
        r#"
        import { common } from './common/index.mjs';
        import { createRequire } from 'node:module';
        const req = createRequire(import.meta.url);
        const d = req('./common/direct.cjs');
        export const out = [common, d];
        "#,
    );

    let project = compile_project(&entry, &FrontendOptions::default()).expect("compile esm createRequire");
    // Must discover: test-esm.mjs + common/index.mjs + common/index.js + common/sub.js + common/direct.cjs = 5 modules!
    assert_eq!(
        project.modules.len(),
        5,
        "modules: {:?}",
        project.modules.iter().map(|m| &m.source_path).collect::<Vec<_>>()
    );
    let idx_mjs = project
        .modules
        .iter()
        .find(|m| m.source_path.ends_with("common/index.mjs"))
        .expect("common/index.mjs");
    assert!(idx_mjs.require_map.iter().any(|(s, _)| s == "./index.js"));
    let entry_mod = project
        .modules
        .iter()
        .find(|m| m.module_atom == project.entry_module)
        .expect("entry module");
    assert!(entry_mod
        .require_map
        .iter()
        .any(|(s, _)| s == "./common/direct.cjs"));
}

#[test]
fn test_lone_surrogate_string_and_template_literals() {
    let src = r#"
        export const lone = '\uD83D';
        export const lonePlusAscii = '\uD83Da';
        export const validPair = '\uD83D\uDC4D';
        export function tpl(x: string) {
            return `\uD83D${x}`;
        }
    "#;
    let module = compile_source(src, "surrogates.ts").expect("compile surrogates");
    assert_eq!(validate_module(&module), Ok(()));

    let init = &module.functions[module.init_fn.0 as usize];
    // `'\uD83D'` must lower to `String.fromCharCode(0xD83D)` (NOT the 6-char escape "\\ud83d"!)
    assert!(contains_expr(&init.body, &|k| matches!(
        k,
        IrExprKind::MethodCall { object, property, args }
            if matches!(&object.kind, IrExprKind::Global(g) if g == "String")
            && matches!(&property.kind, IrExprKind::String(p) if p == "fromCharCode")
            && args.len() == 1
            && matches!(&args[0], sunbeam_ir::IrCallArg::Expr(IrExpr { kind: IrExprKind::Int(0xD83D), .. }))
    )));
    // `'\uD83Da'` must lower to `String.fromCharCode(0xD83D, 0x61)`
    assert!(contains_expr(&init.body, &|k| matches!(
        k,
        IrExprKind::MethodCall { object, property, args }
            if matches!(&object.kind, IrExprKind::Global(g) if g == "String")
            && matches!(&property.kind, IrExprKind::String(p) if p == "fromCharCode")
            && args.len() == 2
            && matches!(&args[0], sunbeam_ir::IrCallArg::Expr(IrExpr { kind: IrExprKind::Int(0xD83D), .. }))
            && matches!(&args[1], sunbeam_ir::IrCallArg::Expr(IrExpr { kind: IrExprKind::Int(0x61), .. }))
    )));
    // Valid surrogate pair `'\uD83D\uDC4D'` lowers directly to UTF-8 string "👍"
    assert!(contains_expr(&init.body, &|k| matches!(
        k,
        IrExprKind::String(s) if s == "👍"
    )));
    // Template literal with lone surrogate lowers via String.fromCharCode(0xD83D)
    let tpl_fn = find_fn(&module, "tpl");
    assert!(contains_expr(&tpl_fn.body, &|k| matches!(
        k,
        IrExprKind::MethodCall { property, .. }
            if matches!(&property.kind, IrExprKind::String(p) if p == "fromCharCode")
    )));
}

#[test]
fn test_sunbeam_builtin_imports_esm_and_cjs() {
    // Legacy "sunbeam" and "sunbeam/*" aliases normalize cleanly to canonical "sunbeam" / "sunbeam/*"
    let esm_src = r#"
        import { GenServer, Supervisor, Cluster, HotReload } from "sunbeam";
        import * as gs from "sunbeam/gen_server";
        import * as sup from "sunbeam/supervisor";
        import * as agent from "sunbeam/agent";
        import * as task from "sunbeam/task";
        import * as ets from "sunbeam/ets";
        import * as reg from "sunbeam/registry";
        import * as proc from "sunbeam/process";
        import * as cluster from "sunbeam/cluster";
        import * as hot from "sunbeam/hot_reload";
        import * as pubsub from "sunbeam/pubsub";
        import * as cache from "sunbeam/cache";
        import * as app from "sunbeam/application";

        export const all = [GenServer, Supervisor, Cluster, HotReload, gs, sup, agent, task, ets, reg, proc, cluster, hot, pubsub, cache, app];
    "#;
    let esm_mod = compile_source(esm_src, "src/beam_app.ts").expect("compile sunbeam ESM imports");
    assert_eq!(validate_module(&esm_mod), Ok(()));
    for &spec in crate::SUNBEAM_BUILTINS {
        assert!(
            esm_mod
                .imports
                .iter()
                .any(|i| matches!(&i.source, ImportSource::SunbeamBuiltin(s) if s == spec)),
            "missing normalized SunbeamBuiltin({spec})"
        );
    }

    // Also verify CJS `require("sunbeam/*")` populates `imports` and `require_map`!
    let cjs_src = r#"
        const sunbeam = require("sunbeam");
        const gs = require("sunbeam/gen_server");
        const cl = require("sunbeam/cluster");
        const ps = require("sunbeam/pubsub");
        module.exports = { sunbeam, gs, cl, ps };
    "#;
    let cjs_mod = compile_source(cjs_src, "src/beam_cjs.cjs").expect("compile sunbeam CJS requires");
    assert_eq!(validate_module(&cjs_mod), Ok(()));
    for (raw, norm) in [
        ("sunbeam", "sunbeam"),
        ("sunbeam/gen_server", "sunbeam/gen_server"),
        ("sunbeam/cluster", "sunbeam/cluster"),
        ("sunbeam/pubsub", "sunbeam/pubsub"),
    ] {
        assert!(
            cjs_mod
                .require_map
                .iter()
                .any(|(k, v)| k == raw && matches!(v, ImportSource::SunbeamBuiltin(s) if s == norm)),
            "missing CJS require_map entry for {raw} -> {norm}"
        );
    }

    // Unknown `sunbeam/*` and `sunbeam/*` subpaths fail resolution cleanly in ESM
    let bad_ts = compile_source(r#"import * as x from "sunbeam/unknown_mod"; export { x };"#, "bad.ts");
    assert!(bad_ts.is_err(), "unknown sunbeam/* subpath should fail resolution");
    let bad_sb = compile_source(r#"import * as x from "sunbeam/unknown_mod"; export { x };"#, "bad2.ts");
    assert!(bad_sb.is_err(), "unknown sunbeam/* subpath should fail resolution");
}

#[test]
fn test_sunbeam_builtin_imports_define_server_pubsub_cache_application() {
    let esm_src = r#"
        import { defineServer, GenServer, Supervisor, PubSub, Cache, Application, Task, Cluster } from "sunbeam";
        import * as gs from "sunbeam/gen_server";
        import * as sup from "sunbeam/supervisor";
        import * as agent from "sunbeam/agent";
        import * as task from "sunbeam/task";
        import * as ets from "sunbeam/ets";
        import * as reg from "sunbeam/registry";
        import * as proc from "sunbeam/process";
        import * as cluster from "sunbeam/cluster";
        import * as hot from "sunbeam/hot_reload";
        import * as pubsub from "sunbeam/pubsub";
        import * as cache from "sunbeam/cache";
        import * as app from "sunbeam/application";

        export const Counter = defineServer({
            init: (start: number) => start,
            calls: {
                get: (state: number) => [state, state],
                inc: (state: number, by: number) => [state + by, state + by],
            },
            casts: {
                reset: () => 0,
            },
        });

        export const started = Application.start({
            name: "demo_app",
            children: [
                Counter.childSpec(10, { name: "counter" }),
                Cache.childSpec({ name: "cache", ttlMs: 5000 }),
            ],
        });

        export const refs = [GenServer, Supervisor, PubSub, Task, Cluster, gs, sup, agent, task, ets, reg, proc, cluster, hot, pubsub, cache, app];
    "#;
    let esm_mod = compile_source(esm_src, "src/sunbeam_app.ts").expect("compile sunbeam ESM");
    assert_eq!(validate_module(&esm_mod), Ok(()));
    for &spec in crate::SUNBEAM_BUILTINS {
        assert!(
            esm_mod
                .imports
                .iter()
                .any(|i| matches!(&i.source, ImportSource::SunbeamBuiltin(s) if s == spec)),
            "missing ESM SunbeamBuiltin({spec})"
        );
    }

    // CJS `require("sunbeam")` and `require("sunbeam/*")`
    let cjs_src = r#"
        const sb = require("sunbeam");
        const ps = require("sunbeam/pubsub");
        const cache = require("sunbeam/cache");
        const app = require("sunbeam/application");
        module.exports = { sb, ps, cache, app };
    "#;
    let cjs_mod = compile_source(cjs_src, "src/sunbeam_cjs.cjs").expect("compile sunbeam CJS");
    assert_eq!(validate_module(&cjs_mod), Ok(()));
    for spec in ["sunbeam", "sunbeam/pubsub", "sunbeam/cache", "sunbeam/application"] {
        assert!(
            cjs_mod
                .require_map
                .iter()
                .any(|(k, v)| k == spec && matches!(v, ImportSource::SunbeamBuiltin(s) if s == spec)),
            "missing CJS require_map entry for {spec}"
        );
    }
}

#[test]
fn test_gen_server_implements_const_and_satisfies_patterns() {
    let src = r#"
        import { GenServer, Supervisor } from "sunbeam";

        interface CounterState { count: number; }
        type CallMsg = { type: "get" } | { type: "inc"; by: number };
        type CastMsg = { type: "reset" };

        export class CounterServer implements GenServer<CounterState, CallMsg, CastMsg> {
            init(initial: number) {
                return { ok: { count: initial } };
            }
            handleCall(msg: CallMsg, _from: any, state: CounterState) {
                if (msg.type === "get") {
                    return { reply: state.count, state };
                }
                const next = { count: state.count + msg.by };
                return { reply: next.count, state: next };
            }
            handleCast(_msg: CastMsg, _state: CounterState) {
                return { noreply: { count: 0 } };
            }
            codeChange(_oldVsn: any, state: CounterState) {
                return { ok: state };
            }
        }

        export const ObjectServer: GenServer<CounterState, CallMsg, CastMsg> = {
            init() { return { ok: { count: 0 } }; },
            handleCall(_msg, _from, state) { return { reply: state.count, state }; },
        };

        export const SatisfiesServer = {
            init() { return { ok: { count: 1 } }; },
            handleCall(_msg: CallMsg, _from: any, state: CounterState) {
                return { reply: state.count, state };
            },
        } satisfies GenServer<CounterState, CallMsg, CastMsg>;

        export function start() {
            const spec = GenServer.childSpec("counter", new CounterServer(), 0);
            return Supervisor.startLink({ strategy: "one_for_one", children: [spec, ObjectServer, SatisfiesServer] });
        }
    "#;
    let module = compile_source(src, "src/counter.ts").expect("compile GenServer patterns");
    assert_eq!(validate_module(&module), Ok(()));
    assert!(module
        .imports
        .iter()
        .any(|i| matches!(&i.source, ImportSource::SunbeamBuiltin(s) if s == "sunbeam")));

    // Type-only `implements GenServer<...>` cleanly strips the import
    let pure_type_src = r#"
        import { GenServer } from "sunbeam";
        export class PureCounter implements GenServer<number> {
            init() { return { ok: 0 }; }
        }
    "#;
    let pure_mod = compile_source(pure_type_src, "src/pure.ts").expect("compile pure implements");
    assert_eq!(validate_module(&pure_mod), Ok(()));
    assert!(pure_mod.imports.is_empty());
}

#[test]
fn test_hot_reload_produces_identical_deterministic_module_atoms() {
    let tmp = TempDir::new("hot_reload_atoms");
    tmp.write("package.json", r#"{ "name": "reload-app", "type": "module" }"#);
    tmp.write(
        "src/server.ts",
        r#"
        import { GenServer } from "sunbeam";
        export class Srv implements GenServer<number> {
            init() { return { ok: 0 }; }
            version() { return "v1"; }
        }
        "#,
    );
    let entry = tmp.write(
        "src/index.ts",
        r#"
        import { GenServer } from "sunbeam";
        import { Srv } from "./server.ts";
        export const started = GenServer.startLink(new Srv());
        "#,
    );

    let proj_v1 = compile_project(&entry, &FrontendOptions::default()).expect("compile v1");
    let atoms_v1: Vec<(String, String)> = proj_v1
        .modules
        .iter()
        .map(|m| (m.source_path.clone(), m.module_atom.clone()))
        .collect();

    // Modify `src/server.ts` to v2 logic (different length & content!) and recompile
    tmp.write(
        "src/server.ts",
        r#"
        import { GenServer } from "sunbeam";
        export class Srv implements GenServer<number> {
            init() { return { ok: 100 }; }
            version() { return "v2-hot-upgraded"; }
            codeChange(_oldVsn: any, state: number) { return { ok: state + 1 }; }
        }
        "#,
    );

    let proj_v2 = compile_project(&entry, &FrontendOptions::default()).expect("compile v2");
    let atoms_v2: Vec<(String, String)> = proj_v2
        .modules
        .iter()
        .map(|m| (m.source_path.clone(), m.module_atom.clone()))
        .collect();

    assert_eq!(proj_v1.entry_module, proj_v2.entry_module);
    assert_eq!(atoms_v1, atoms_v2, "hot reload must preserve exact BEAM module atoms");
}

#[test]
fn test_real_express_api_project_compiles_cleanly_if_installed() {
    let express_entry =
        PathBuf::from("/home/harry/development/sunbeam/examples/express-api/src/index.ts");
    let express_nm =
        PathBuf::from("/home/harry/development/sunbeam/examples/express-api/node_modules/express");
    if !express_entry.is_file() || !express_nm.is_dir() {
        return;
    }

    let project = compile_project(&express_entry, &FrontendOptions::default())
        .expect("compile real express-api");
    assert!(
        project.modules.len() >= 100,
        "expected >=100 modules in real express graph, got {}",
        project.modules.len()
    );
    for m in &project.modules {
        assert_eq!(validate_module(m), Ok(()));
    }

    // Verify `mime-db/db.json` lowered via JsonLiteral
    let mime_db = project
        .modules
        .iter()
        .find(|m| m.source_path.ends_with("mime-db/db.json"))
        .expect("mime-db/db.json in express graph");
    let mime_init = &mime_db.functions[mime_db.init_fn.0 as usize];
    assert!(contains_expr(&mime_init.body, &|k| matches!(k, IrExprKind::JsonLiteral(_))));

    // Verify 4-argument Express error middleware in src/index.ts has arity == 4
    let entry_mod = project
        .modules
        .iter()
        .find(|m| m.module_atom == project.entry_module)
        .expect("entry module");
    assert!(
        entry_mod.functions.iter().any(|f| f.arity == 4),
        "expected 4-arg error middleware function with arity == 4"
    );
}

// ============================================================================
// 5. Classes: fields, #private, getters/setters, static blocks, super, decorators
// ============================================================================

#[test]
fn test_classes_private_fields_super_static_and_decorators() {
    let src = r#"
        function sealed(cls: any) { return cls; }

        class Animal {
            kind = "animal";
            constructor(public name: string) {}
            speak() { return this.name; }
        }

        @sealed
        export class Dog extends Animal {
            #secret = 42;
            static count = 0;
            static {
                this.count += 1;
            }
            #doubleSecret() {
                return this.#secret * 2;
            }
            constructor(name: string) {
                super(name);
            }
            get info() {
                return `${super.speak()}:${this.#doubleSecret()}`;
            }
            set secret(v: number) {
                this.#secret = v;
            }
        }
    "#;

    let module = compile_source(src, "classes.ts").expect("compile");
    assert_eq!(validate_module(&module), Ok(()));

    let init = &module.functions[module.init_fn.0 as usize];
    // Find Dog class expression
    let found_dog = contains_expr(&init.body, &|k| {
        if let IrExprKind::Class {
            name,
            super_class,
            members,
            static_init,
            ..
        } = k
            && name == "Dog"
        {
            assert!(super_class.is_some());
            assert!(static_init.is_some());
            assert!(members
                .iter()
                .any(|m| m.kind == ClassMemberKind::Getter));
            assert!(members
                .iter()
                .any(|m| m.kind == ClassMemberKind::Setter));
            return true;
        }
        false
    });
    assert!(found_dog, "Dog class IR not found");

    // Verify Dog constructor initializes #secret AFTER super(name)
    let dog_ctor = module
        .functions
        .iter()
        .find(|f| f.kind == FunctionKind::ClassConstructor && f.js_name == "Dog")
        .expect("Dog ctor");
    let super_pos = dog_ctor
        .body
        .iter()
        .position(|s| stmt_contains_expr(s, &|k| matches!(k, IrExprKind::SuperCall { .. })))
        .expect("super() in Dog ctor");
    let priv_pos = dog_ctor
        .body
        .iter()
        .position(|s| {
            stmt_contains_expr(s, &|k| {
                matches!(k, IrExprKind::InitPrivate { field, .. } if field == "secret")
            })
        })
        .expect("InitPrivate #secret in Dog ctor");
    assert!(
        priv_pos > super_pos,
        "#secret must initialize after super()"
    );

    // Verify getter uses SuperMethodCall and PrivateMember
    let info_fn = find_fn(&module, "info");
    assert!(contains_expr(&info_fn.body, &|k| matches!(
        k,
        IrExprKind::SuperMethodCall { .. }
    )));
    assert!(contains_expr(&info_fn.body, &|k| matches!(
        k,
        IrExprKind::PrivateMember { field, .. } if field == "doubleSecret"
    )));
}

// ============================================================================
// 6. All expressions, operators, destructuring, control flow, async, generators
// ============================================================================

#[test]
fn test_all_expressions_and_operators() {
    let src = r#"
        export function exprs(obj: any, arr: any[], tag: any) {
            const negZero = -0;
            const pi = 3.14159;
            const big = 123456789012345678901234567890n;
            const re = /foo\d+/gi;
            const tpl = `a=${1 + 2}`;
            const tagged = tag`raw\n${42}`;
            const methodTagged = obj.tag`x${1}`;
            const holes = [1, , ...arr, 4];
            const o = { a: 1, [tpl]: 2, ...obj, get g() { return 1; }, set g(v) {} };
            const opt = obj?.a?.b?.[0]?.(1, ...arr);
            const coal = opt ?? "fallback";
            const tUndef = typeof neverDeclaredAnywhere;
            const tVal = typeof obj;
            const has = "a" in o;
            const inst = o instanceof Object;
            const del = delete o.a;
            const delOpt = delete obj?.b;
            const v = void 0;
            let x = 1;
            x += 2;
            x &&= 3;
            x ||= 4;
            x ??= 5;
            const seq = (x++, x--, ++x, --x, x ? 1 : 2);
            const nt = new.target;
            const url = import.meta.url;
            return [negZero, pi, big, re, tpl, tagged, methodTagged, holes, o, coal, tUndef, tVal, has, inst, del, delOpt, v, seq, nt, url];
        }
    "#;

    let module = compile_source(src, "exprs.ts").expect("compile exprs");
    assert_eq!(validate_module(&module), Ok(()));
    let f = find_fn(&module, "exprs");

    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::Unary { op: UnaryOp::Neg, operand } if matches!(operand.kind, IrExprKind::Int(0)))));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::Float(v) if (*v - 3.14159).abs() < 1e-6)));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::BigInt(s) if s == "123456789012345678901234567890")));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::RegExp { pattern, flags } if pattern == r"foo\d+" && flags == "gi")));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::TemplateLiteral { .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::TaggedTemplate { this_expr: None, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::TaggedTemplate { this_expr: Some(_), .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::OptionalChain { chain, .. } if chain.len() == 4)));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::Logical { op: LogicalOp::NullishCoalesce, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::TypeofGlobal(n) if n == "neverDeclaredAnywhere")));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::Unary { op: UnaryOp::Typeof, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::Binary { op: BinaryOp::In, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::Binary { op: BinaryOp::Instanceof, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::Delete { .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::Unary { op: UnaryOp::Void, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::CompoundAssign { op: BinaryOp::Add, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::LogicalAssign { op: LogicalOp::And, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::LogicalAssign { op: LogicalOp::Or, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::LogicalAssign { op: LogicalOp::NullishCoalesce, .. })));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::Sequence(_))));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::NewTarget)));
    assert!(contains_expr(&f.body, &|k| matches!(k, IrExprKind::ImportMetaUrl)));
}

#[test]
fn test_destructuring_params_statements_async_and_generators() {
    let src = r#"
        export async function processAll(
            { a, b: [c, , d = 10, ...restArr], ...restObj }: any,
            scale: number = 2,
            ...extras: number[]
        ) {
            let x = 0, y = 0;
            [x, y = 5] = [1, undefined];
            ({ a: x, ...restObj } = { a: 9, z: 1 });

            outer: for (let i = 0; i < 5; i++) {
                for (const k in restObj) {
                    if (k === "skip") continue outer;
                }
                for await (const chunk of extras as any) {
                    switch (chunk) {
                        case 1:
                        case 2:
                            x += chunk;
                            break;
                        default:
                            break outer;
                    }
                }
            }

            let n = 0;
            while (n < 2) { n++; }
            do { n--; } while (n > 0);

            try {
                if (x < 0) throw new Error("neg");
                return await Promise.resolve(a + c + d + scale + restArr.length + y);
            } catch ({ message }: any) {
                return message;
            } finally {
                debugger;
            }
        }

        export function* gen(xs: number[]) {
            yield 1;
            yield* xs;
            return "done";
        }

        export async function* asyncGen(xs: Promise<number>[]) {
            for (const p of xs) {
                yield await p;
            }
        }
    "#;

    let module = compile_source(src, "control_async_gen.ts").expect("compile");
    assert_eq!(validate_module(&module), Ok(()));

    let proc_fn = find_fn(&module, "processAll");
    assert_eq!(proc_fn.kind, FunctionKind::Async);
    assert_eq!(proc_fn.arity, 1); // 1 param before `scale = 2`
    assert_eq!(proc_fn.params.len(), 3);
    assert!(proc_fn.params[2].is_rest);
    assert!(contains_expr(&proc_fn.body, &|k| matches!(k, IrExprKind::Await(_))));
    assert!(contains_expr(&proc_fn.body, &|k| matches!(k, IrExprKind::ObjectRest { .. })));
    assert!(contains_expr(&proc_fn.body, &|k| matches!(k, IrExprKind::ArrayRest { .. })));

    let gen_fn = find_fn(&module, "gen");
    assert_eq!(gen_fn.kind, FunctionKind::Generator);
    assert!(contains_expr(&gen_fn.body, &|k| matches!(k, IrExprKind::Yield { delegate: false, .. })));
    assert!(contains_expr(&gen_fn.body, &|k| matches!(k, IrExprKind::Yield { delegate: true, .. })));

    let agen_fn = find_fn(&module, "asyncGen");
    assert_eq!(agen_fn.kind, FunctionKind::AsyncGenerator);
    assert!(contains_expr(&agen_fn.body, &|k| matches!(k, IrExprKind::Await(_))));
    assert!(contains_expr(&agen_fn.body, &|k| matches!(k, IrExprKind::Yield { .. })));
}

#[test]
fn test_commonjs_require_module_exports_and_live_esm_exports() {
    let cjs_src = r#"
        const fs = require("node:fs");
        const lists = require("otp:lists");
        function dyn(name) { return require(name); }
        exports.foo = 1;
        module.exports = { fs, lists, dyn, file: __filename, dir: __dirname };
    "#;
    let cjs_mod = compile_source(cjs_src, "src/legacy.cjs").expect("compile CJS");
    assert_eq!(cjs_mod.format, ModuleFormat::Cjs);
    assert!(cjs_mod.imports.iter().any(|i| matches!(
        &i.source,
        ImportSource::NodeBuiltin { specifier } if specifier == "fs"
    )));
    assert!(cjs_mod.imports.iter().any(|i| matches!(
        &i.source,
        ImportSource::OtpModule { module_atom } if module_atom == "lists"
    )));
    let dyn_fn = find_fn(&cjs_mod, "dyn");
    assert!(contains_expr(&dyn_fn.body, &|k| matches!(k, IrExprKind::Require(_))));
    let init = &cjs_mod.functions[cjs_mod.init_fn.0 as usize];
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::ModuleObject)));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::ExportsObject)));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::CjsFilename)));
    assert!(contains_expr(&init.body, &|k| matches!(k, IrExprKind::CjsDirname)));
    assert!(cjs_mod.require_map.iter().any(|(spec, src)| spec == "node:fs"
        && matches!(src, ImportSource::NodeBuiltin { specifier } if specifier == "fs")));
    assert!(cjs_mod.require_map.iter().any(|(spec, src)| spec == "otp:lists"
        && matches!(src, ImportSource::OtpModule { module_atom } if module_atom == "lists")));

    // Live ESM export mutation syncing: `export let count = 0; export function inc() { count++; }`
    let esm_src = r#"
        export let count = 0;
        export function inc() {
            count++;
            return count;
        }
        export { count as total };
    "#;
    let esm_mod = compile_source(esm_src, "src/live.ts").expect("compile live ESM");
    let inc_fn = find_fn(&esm_mod, "inc");
    // `inc` must emit ExportNamed syncing both "count" and "total" when mutating `count`!
    let has_sync_count = inc_fn.body.iter().any(|s| {
        stmt_contains_expr(s, &|k| {
            matches!(k, IrExprKind::BlockExpr { stmts, .. } if stmts.iter().any(|bs| {
                matches!(&bs.kind, IrStmtKind::ExportNamed { name, .. } if name == "count")
            }) && stmts.iter().any(|bs| {
                matches!(&bs.kind, IrStmtKind::ExportNamed { name, .. } if name == "total")
            }))
        })
    });
    assert!(has_sync_count, "expected live export sync in inc()");
}

#[test]
fn test_reexports_and_barrel_modules() {
    let tmp = TempDir::new("barrel");
    tmp.write("src/leaf.ts", "export const a = 1; export const b = 2; export default 99;");
    tmp.write(
        "src/barrel.ts",
        r#"
        export { a, b as beta, default as defVal } from "./leaf";
        export * from "./leaf";
        export * as ns from "./leaf";
        "#,
    );
    let entry = tmp.write(
        "src/main.ts",
        r#"
        import { a, beta, defVal, ns } from "./barrel";
        export const sum = a + beta + defVal + ns.a;
        "#,
    );

    let project = compile_project(&entry, &FrontendOptions::default()).expect("compile barrel");
    assert_eq!(project.modules.len(), 3);
    let barrel = project
        .modules
        .iter()
        .find(|m| m.source_path.ends_with("barrel.ts"))
        .expect("barrel module");
    let init = &barrel.functions[barrel.init_fn.0 as usize];
    assert!(init.body.iter().any(|s| matches!(s.kind, IrStmtKind::ExportAll { .. })));
    // Re-exported `beta` is defined as a live getter on ExportsObject via Object.defineProperty
    assert!(contains_expr(&init.body, &|k| matches!(
        k,
        IrExprKind::MethodCall { object, property, args }
            if matches!(&object.kind, IrExprKind::Global(g) if g == "Object")
            && matches!(&property.kind, IrExprKind::String(p) if p == "defineProperty")
            && args.len() == 3
            && matches!(&args[1], sunbeam_ir::IrCallArg::Expr(IrExpr { kind: IrExprKind::String(n), .. }) if n == "beta")
    )));
    assert!(init.body.iter().any(|s| matches!(&s.kind, IrStmtKind::ExportNamed { name, .. } if name == "ns")));
}

#[test]
fn test_duplicate_esm_import_namespace_and_default_in_closure() {
    let tmp = TempDir::new("dup_esm_closure");
    tmp.write(
        "named.mjs",
        "export default function(x) { return x * 2; }\nexport const greeting = 'hi';\n",
    );
    let entry = tmp.write(
        "main.mjs",
        r#"
        import defaultFn, { greeting } from './named.mjs';
        import * as ns from './named.mjs';
        export function run() {
            return [defaultFn(5), greeting, ns.default(10)];
        }
        "#,
    );

    let project = compile_project(&entry, &FrontendOptions::default()).expect("compile dup esm");
    let main_mod = project
        .modules
        .iter()
        .find(|m| m.module_atom == project.entry_module)
        .expect("entry module");
    let run_fn = find_fn(main_mod, "run");
    // `ns` and `defaultFn`/`greeting` share one non-cell capture (`Capture(0)`) with ZERO mismatch!
    assert_eq!(run_fn.captures.len(), 1);
    assert!(!run_fn.captures[0].is_cell);
    assert!(!contains_expr(&run_fn.body, &|k| matches!(
        k,
        IrExprKind::CellCapture(_)
    )));
}

#[test]
fn test_named_function_expression_shadowing() {
    // Exact express@5.2.1 router/index.js:439-450 pattern: NFE `function route(path)`
    // shadowed by `const route = ...` captured by hoisted inner `function handle(a)`.
    let src = r#"
        const obj = {};
        obj.route = function route(path) {
            const route = { dispatch(a) { return "OK:" + a; } };
            const fn = handle;
            function handle(a) { return route.dispatch(a); }
            return fn(path);
        };

        const shadowedVar = function foo() {
            var foo = { val: 42 };
            function get() { return foo.val; }
            return get();
        };

        const shadowedParam = function bar(bar) {
            return bar;
        };

        const recursiveNfe = function fact(n) {
            return n <= 1 ? 1 : n * fact(n - 1);
        };

        const capturedNfe = function recur(n) {
            return step(n);
            function step(k) { return k <= 1 ? 1 : k * recur(k - 1); }
        };

        export { obj, shadowedVar, shadowedParam, recursiveNfe, capturedNfe };
    "#;
    let module = compile_source(src, "src/nfe_shadow.js").expect("compile nfe shadowing");
    assert_eq!(validate_module(&module), Ok(()));

    // 1. Express `function route(path)` must allocate TWO distinct `route` locals:
    //    one for the NFE self-binding (index 0, unused -> no self-closure emitted!) and one
    //    for `const route` (initialized before hoisted `handle` is referenced -> Wave 18 unboxed!).
    let route_fn = find_fn(&module, "route");
    let route_locals: Vec<_> = route_fn
        .locals
        .iter()
        .filter(|l| l.name == "route")
        .collect();
    assert_eq!(
        route_locals.len(),
        2,
        "expected distinct locals for NFE `route` and `const route`, got {:?}",
        route_fn.locals
    );
    let nfe_route_lid = route_locals[0].id;
    let const_route_lid = route_locals[1].id;
    assert_ne!(nfe_route_lid, const_route_lid);
    assert!(!route_locals[0].is_cell, "unused NFE self-binding should not be a cell");
    assert!(
        !route_locals[1].is_cell,
        "Wave 18: `const route` initialized before hoisted `handle` is used should be unboxed!"
    );
    assert!(
        !contains_expr(&route_fn.body, &|k| matches!(
            k,
            IrExprKind::MakeClosure { func_id, .. } if *func_id == route_fn.id
        )),
        "Wave 18: unused NFE self-binding must not emit a dead self-closure!"
    );

    let handle_fn = find_fn(&module, "handle");
    assert_eq!(handle_fn.captures.len(), 1);
    assert_eq!(
        handle_fn.captures[0].source,
        sunbeam_ir::CaptureSource::ParentLocal(const_route_lid),
        "`handle` must capture `const route`, NOT the NFE self-binding!"
    );
    assert!(!handle_fn.captures[0].is_cell);

    // 2. NFE `function foo()` shadowed by `var foo`: `get` must capture `var foo`, not NFE `foo`.
    let foo_fn = find_fn(&module, "foo");
    let foo_locals: Vec<_> = foo_fn.locals.iter().filter(|l| l.name == "foo").collect();
    assert_eq!(foo_locals.len(), 2);
    let get_fn = find_fn(&module, "get");
    assert_eq!(
        get_fn.captures[0].source,
        sunbeam_ir::CaptureSource::ParentLocal(foo_locals[1].id)
    );
    assert!(!get_fn.captures[0].is_cell);

    // 3. NFE `function bar(bar)` shadowed by parameter: `return bar` must read the param local.
    let bar_fn = find_fn(&module, "bar");
    assert_eq!(bar_fn.params.len(), 1);
    let param_bar_lid = bar_fn.params[0].local;
    assert!(contains_expr(&bar_fn.body, &|k| matches!(
        k,
        IrExprKind::Local(lid) if *lid == param_bar_lid
    )));

    // 4. Non-shadowed recursive NFE `fact`: calls its own NFE local.
    let fact_fn = find_fn(&module, "fact");
    let fact_lid = fact_fn
        .locals
        .iter()
        .find(|l| l.name == "fact")
        .expect("NFE fact local")
        .id;
    assert!(contains_expr(&fact_fn.body, &|k| matches!(
        k,
        IrExprKind::Call { callee, .. }
            if matches!(callee.kind, IrExprKind::Local(lid) if lid == fact_lid)
    )));

    // 5. Non-shadowed NFE `recur` captured by hoisted `step`: captures NFE local.
    let recur_fn = find_fn(&module, "recur");
    let recur_lid = recur_fn
        .locals
        .iter()
        .find(|l| l.name == "recur")
        .expect("NFE recur local")
        .id;
    let step_fn = find_fn(&module, "step");
    assert_eq!(
        step_fn.captures[0].source,
        sunbeam_ir::CaptureSource::ParentLocal(recur_lid)
    );
}
