//! Intermediate Representation (IR) for the `tsbeam` TypeScript-to-BEAM compiler.
//!
//! `tsbeam-frontend` lowers parsed OXC ASTs into `IrProject` / `IrModule`, and
//! `tsbeam-codegen` translates each `IrModule` into genuine Erlang/OTP 29 `.beam`
//! bytecode conforming to `docs/ABI.md`.

pub mod expr;
pub mod func;
pub mod module;
pub mod stmt;
pub mod types;

pub use expr::{
    BinaryOp, ClassMemberKind, IrArrayElem, IrAssignTarget, IrCallArg, IrClassMember, IrExpr,
    IrExprKind, IrObjProp, IrOptionalOp, LogicalOp, UnaryOp, UpdateOp,
};
pub use func::{CaptureSource, FunctionKind, IrCapture, IrFunction, IrLocal, IrParam};
pub use module::{IrImport, IrModule, IrProject};
pub use stmt::{IrCatchClause, IrStmt, IrStmtKind, IrSwitchCase};
pub use types::{
    CaptureId, ErlExternFile, FuncId, ImportSource, LocalId, ModuleFormat, SUNBEAM_BUILTINS,
    SpanInfo, TSBEAM_BUILTINS, is_sunbeam_builtin, is_tsbeam_builtin, module_atom_name,
    normalize_sunbeam_builtin,
};

use thiserror::Error;

/// Structural validation errors for an `IrModule`.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum IrValidationError {
    #[error("module atom name is empty")]
    EmptyModuleAtom,
    #[error("module atom name '{0}' exceeds Erlang's 255-byte atom limit")]
    ModuleAtomTooLong(String),
    #[error("init_fn {0:?} is out of bounds for module with {1} functions")]
    InvalidInitFn(FuncId, usize),
    #[error("function {idx} has mismatched id {id:?}")]
    MismatchedFuncId { idx: usize, id: FuncId },
    #[error("function {func_id:?} has duplicate beam_name '{name}'")]
    DuplicateBeamName { func_id: FuncId, name: String },
    #[error("function {func_id:?} has mismatched local id {id:?} at index {idx}")]
    MismatchedLocalId {
        func_id: FuncId,
        idx: usize,
        id: LocalId,
    },
    #[error("function {func_id:?} has mismatched capture id {id:?} at index {idx}")]
    MismatchedCaptureId {
        func_id: FuncId,
        idx: usize,
        id: CaptureId,
    },
}

/// Validate structural invariants of an `IrModule` before codegen.
pub fn validate_module(module: &IrModule) -> Result<(), IrValidationError> {
    if module.module_atom.is_empty() {
        return Err(IrValidationError::EmptyModuleAtom);
    }
    if module.module_atom.len() > 255 {
        return Err(IrValidationError::ModuleAtomTooLong(
            module.module_atom.clone(),
        ));
    }
    if (module.init_fn.0 as usize) >= module.functions.len() {
        return Err(IrValidationError::InvalidInitFn(
            module.init_fn,
            module.functions.len(),
        ));
    }

    let mut seen_names = std::collections::HashSet::new();
    for (idx, func) in module.functions.iter().enumerate() {
        if func.id.0 as usize != idx {
            return Err(IrValidationError::MismatchedFuncId { idx, id: func.id });
        }
        if !seen_names.insert(func.beam_name.as_str()) {
            return Err(IrValidationError::DuplicateBeamName {
                func_id: func.id,
                name: func.beam_name.clone(),
            });
        }
        for (lidx, local) in func.locals.iter().enumerate() {
            if local.id.0 as usize != lidx {
                return Err(IrValidationError::MismatchedLocalId {
                    func_id: func.id,
                    idx: lidx,
                    id: local.id,
                });
            }
        }
        for (cidx, cap) in func.captures.iter().enumerate() {
            if cap.id.0 as usize != cidx {
                return Err(IrValidationError::MismatchedCaptureId {
                    func_id: func.id,
                    idx: cidx,
                    id: cap.id,
                });
            }
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_module_atom_name_deterministic_and_bounded() {
        let a = module_atom_name("./src/utils/math.ts");
        let b = module_atom_name("src\\utils\\math.ts");
        assert_eq!(a, b);
        assert!(a.starts_with("tsbeam$mod$src_utils_math_ts_"));
        assert!(a.len() <= 255);

        let long_path = format!("src/{}/file.ts", "a".repeat(300));
        let long_atom = module_atom_name(&long_path);
        assert!(long_atom.len() <= 110);

        // Different paths with same sanitized prefix must not collide
        let p1 = module_atom_name("src/a-b.ts");
        let p2 = module_atom_name("src/a_b.ts");
        assert_ne!(p1, p2);
    }

    #[test]
    fn test_validate_and_serde_roundtrip() {
        let module = IrModule {
            module_atom: module_atom_name("src/index.ts"),
            source_path: "src/index.ts".into(),
            format: ModuleFormat::Esm,
            is_strict: true,
            imports: vec![
                IrImport {
                    source: ImportSource::NodeBuiltin {
                        specifier: "fs".into(),
                    },
                    is_side_effect_only: false,
                },
                IrImport {
                    source: ImportSource::TsbeamBuiltin("tsbeam/gen_server".into()),
                    is_side_effect_only: false,
                },
                IrImport {
                    source: ImportSource::OtpModule {
                        module_atom: "lists".into(),
                    },
                    is_side_effect_only: false,
                },
                IrImport {
                    source: ImportSource::ErlExtern {
                        module_atom: "kv_server".into(),
                        source_path: Some("/tmp/kv_server.erl".into()),
                    },
                    is_side_effect_only: false,
                },
            ],
            require_map: vec![
                (
                    "./helper".into(),
                    ImportSource::Relative {
                        module_atom: module_atom_name("src/helper.ts"),
                        resolved_path: "src/helper.ts".into(),
                    },
                ),
                (
                    "fs".into(),
                    ImportSource::NodeBuiltin {
                        specifier: "fs".into(),
                    },
                ),
            ],
            init_fn: FuncId(0),
            functions: vec![IrFunction {
                id: FuncId(0),
                beam_name: "__fn_0_init".into(),
                js_name: "".into(),
                arity: 0,
                kind: FunctionKind::ModuleInit,
                is_strict: true,
                params: vec![],
                locals: vec![IrLocal {
                    id: LocalId(0),
                    name: "x".into(),
                    is_cell: false,
                }],
                captures: vec![],
                uses_arguments: false,
                uses_this: false,
                body: vec![
                    IrStmt::new(
                        IrStmtKind::VarDecl {
                            local: LocalId(0),
                            init: Some(IrExpr::new(IrExprKind::Int(42), SpanInfo::new(1, 1))),
                            is_cell: false,
                        },
                        SpanInfo::new(1, 1),
                    ),
                    IrStmt::new(
                        IrStmtKind::ExportNamed {
                            name: "answer".into(),
                            value: IrExpr::new(IrExprKind::Local(LocalId(0)), SpanInfo::new(2, 1)),
                        },
                        SpanInfo::new(2, 1),
                    ),
                ],
                span: SpanInfo::new(1, 1),
            }],
        };

        assert_eq!(validate_module(&module), Ok(()));

        let json = serde_json::to_string(&module).expect("serialize IR");
        let back: IrModule = serde_json::from_str(&json).expect("deserialize IR");
        assert_eq!(module, back);
    }

    #[test]
    fn test_function_kind_abi_atoms() {
        assert_eq!(FunctionKind::Regular.abi_atom(), "regular");
        assert_eq!(FunctionKind::Arrow.abi_atom(), "arrow");
        assert_eq!(FunctionKind::Async.abi_atom(), "async");
        assert_eq!(FunctionKind::Generator.abi_atom(), "generator");
        assert_eq!(FunctionKind::AsyncGenerator.abi_atom(), "async_generator");
        assert_eq!(FunctionKind::ClassConstructor.abi_atom(), "class");
        assert_eq!(FunctionKind::Method.abi_atom(), "method");
    }

    #[test]
    fn test_tsbeam_builtins_helper() {
        for spec in SUNBEAM_BUILTINS {
            assert!(is_sunbeam_builtin(spec));
            assert!(is_tsbeam_builtin(spec));
            assert_eq!(normalize_sunbeam_builtin(spec).as_deref(), Some(*spec));
        }
        for spec in TSBEAM_BUILTINS {
            assert!(is_sunbeam_builtin(spec));
            assert!(is_tsbeam_builtin(spec));
            let expected = if *spec == "tsbeam" {
                "sunbeam".to_string()
            } else {
                format!("sunbeam{}", &spec["tsbeam".len()..])
            };
            assert_eq!(normalize_sunbeam_builtin(spec), Some(expected));
        }
        assert!(is_sunbeam_builtin("sunbeam/pubsub"));
        assert!(is_sunbeam_builtin("sunbeam/cache"));
        assert!(is_sunbeam_builtin("sunbeam/application"));
        assert!(!is_sunbeam_builtin("sunbeam/nonexistent"));
        assert!(!is_tsbeam_builtin("tsbeam/nonexistent"));
        assert!(!is_tsbeam_builtin("node:fs"));
    }
}
