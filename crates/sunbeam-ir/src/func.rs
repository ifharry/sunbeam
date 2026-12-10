//! Function, parameter, local, and closure capture IR definitions.

use serde::{Deserialize, Serialize};

use crate::expr::IrExpr;
use crate::stmt::IrStmt;
use crate::types::{CaptureId, FuncId, LocalId, SpanInfo};

/// Kind of compiled JS function — directly maps to `KindAtom` in `docs/ABI.md`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum FunctionKind {
    Regular,
    Arrow,
    Async,
    Generator,
    AsyncGenerator,
    ClassConstructor,
    Method,
    ModuleInit,
}

impl FunctionKind {
    /// Erlang atom name passed to `sunbeam_rt:make_fn/4`.
    pub const fn abi_atom(self) -> &'static str {
        match self {
            FunctionKind::Regular => "regular",
            FunctionKind::Arrow => "arrow",
            FunctionKind::Async => "async",
            FunctionKind::Generator => "generator",
            FunctionKind::AsyncGenerator => "async_generator",
            FunctionKind::ClassConstructor => "class",
            FunctionKind::Method => "method",
            FunctionKind::ModuleInit => "regular",
        }
    }
}

/// Where a closure obtains one captured value from its immediately enclosing function.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum CaptureSource {
    /// Read parent's local slot (holding either `{ts_cell, Ref}` or an immutable value).
    ParentLocal(LocalId),
    /// Re-capture an entry from parent's `EnvTuple`.
    ParentCapture(CaptureId),
    /// Capture parent's `this` binding (for arrow functions).
    ParentThis,
}

/// Formal parameter descriptor for a function.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IrParam {
    pub local: LocalId,
    pub name: String,
    pub is_cell: bool,
    pub is_rest: bool,
    pub default: Option<IrExpr>,
}

/// Local variable slot descriptor.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IrLocal {
    pub id: LocalId,
    pub name: String,
    /// When `true`, this local holds a mutable `{ts_cell, Ref}` heap cell.
    pub is_cell: bool,
}

/// Captured variable slot inside this function's `EnvTuple`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IrCapture {
    pub id: CaptureId,
    pub name: String,
    pub source: CaptureSource,
    /// When `true`, the value in `EnvTuple[id]` is a `{ts_cell, Ref}` heap cell.
    pub is_cell: bool,
}

/// A compiled function (or module init body) within an `IrModule`.
///
/// Compiles to an Erlang function `beam_name(This, ArgsList, EnvTuple) -> JsVal`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IrFunction {
    pub id: FuncId,
    /// Erlang function atom name within the module (e.g. `"__fn_0"`).
    pub beam_name: String,
    /// JavaScript `.name` string property.
    pub js_name: String,
    /// JavaScript `.length` property (`fn.length`): formal parameter count before the first
    /// parameter with a default initializer or a `...rest` parameter (per ECMAScript spec).
    /// CRITICAL: Express relies on `fn.length === 4` to detect error-handling middleware
    /// `(err, req, res, next)`.
    pub arity: u32,
    pub kind: FunctionKind,
    pub is_strict: bool,
    pub params: Vec<IrParam>,
    pub locals: Vec<IrLocal>,
    pub captures: Vec<IrCapture>,
    pub uses_arguments: bool,
    pub uses_this: bool,
    pub body: Vec<IrStmt>,
    pub span: SpanInfo,
}
