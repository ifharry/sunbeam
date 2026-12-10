//! Statement and control-flow IR definitions for `sunbeam-ir`.

use serde::{Deserialize, Serialize};

use crate::expr::{IrAssignTarget, IrExpr};
use crate::types::{ImportSource, LocalId, SpanInfo};

/// A `case` or `default` arm in a `switch` statement.
///
/// Semantics follow JS fallthrough: cases execute sequentially until a `break`, `return`, `throw`,
/// or end of `switch`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IrSwitchCase {
    /// `Some(expr)` for `case expr:`, `None` for `default:`.
    pub test: Option<IrExpr>,
    pub consequent: Vec<IrStmt>,
}

/// Catch clause of a `try` statement.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IrCatchClause {
    /// Optional local binding for `catch (err)`.
    pub binding: Option<LocalId>,
    /// Whether `binding` is stored in a mutable cell (`sunbeam_rt:cell_new/1`).
    pub is_cell: bool,
    pub body: Vec<IrStmt>,
}

/// Statement node with source span.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IrStmt {
    pub kind: IrStmtKind,
    pub span: SpanInfo,
}

impl IrStmt {
    pub fn new(kind: IrStmtKind, span: SpanInfo) -> Self {
        Self { kind, span }
    }

    pub fn dummy(kind: IrStmtKind) -> Self {
        Self {
            kind,
            span: SpanInfo::default(),
        }
    }
}

/// All structured statements supported by `sunbeam-ir`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum IrStmtKind {
    Empty,
    Expr(IrExpr),
    Block(Vec<IrStmt>),

    /// Declare/initialize a local slot (or allocate/initialize a mutable cell if `is_cell`).
    VarDecl {
        local: LocalId,
        init: Option<IrExpr>,
        is_cell: bool,
    },

    Return(Option<IrExpr>),
    Throw(IrExpr),

    If {
        cond: IrExpr,
        then_branch: Vec<IrStmt>,
        else_branch: Vec<IrStmt>,
    },

    While {
        label: Option<String>,
        cond: IrExpr,
        body: Vec<IrStmt>,
    },

    DoWhile {
        label: Option<String>,
        body: Vec<IrStmt>,
        cond: IrExpr,
    },

    For {
        label: Option<String>,
        init: Vec<IrStmt>,
        cond: Option<IrExpr>,
        update: Option<IrExpr>,
        body: Vec<IrStmt>,
    },

    ForIn {
        label: Option<String>,
        target: IrAssignTarget,
        object: IrExpr,
        body: Vec<IrStmt>,
    },

    ForOf {
        label: Option<String>,
        is_await: bool,
        target: IrAssignTarget,
        iterable: IrExpr,
        body: Vec<IrStmt>,
    },

    Switch {
        label: Option<String>,
        discriminant: IrExpr,
        cases: Vec<IrSwitchCase>,
    },

    Labeled {
        label: String,
        body: Box<IrStmt>,
    },

    Break(Option<String>),
    Continue(Option<String>),

    Try {
        body: Vec<IrStmt>,
        catch: Option<IrCatchClause>,
        finally: Option<Vec<IrStmt>>,
    },

    /// Bind an ESM named export (`exports[name] = value`).
    ExportNamed {
        name: String,
        value: IrExpr,
    },

    /// Bind an ESM default export (`exports["default"] = value`).
    ExportDefault {
        value: IrExpr,
    },

    /// Re-export all non-default enumerable bindings (`export * from "..."`).
    ExportAll {
        source: ImportSource,
    },

    Debugger,
}
