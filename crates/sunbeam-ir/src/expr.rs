//! Expression and operator IR definitions for `sunbeam-ir`.

use serde::{Deserialize, Serialize};

use crate::func::CaptureSource;
use crate::stmt::IrStmt;
use crate::types::{CaptureId, FuncId, ImportSource, LocalId, SpanInfo};

/// Unary operators.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum UnaryOp {
    Neg,
    Pos,
    LogNot,
    BitNot,
    Typeof,
    Void,
}

/// Binary operators (non-short-circuiting).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum BinaryOp {
    Add,
    Sub,
    Mul,
    Div,
    Rem,
    Pow,
    BitAnd,
    BitOr,
    BitXor,
    Shl,
    Shr,
    Ushr,
    Eq,
    Neq,
    StrictEq,
    StrictNeq,
    Lt,
    Lte,
    Gt,
    Gte,
    In,
    Instanceof,
}

/// Short-circuiting logical operators.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum LogicalOp {
    And,
    Or,
    NullishCoalesce,
}

/// Prefix/postfix increment/decrement operators.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum UpdateOp {
    Increment,
    Decrement,
}

/// Target of an assignment, update (`++`/`--`), or `for-in`/`for-of` loop binding.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum IrAssignTarget {
    /// Non-captured local slot.
    Local(LocalId),
    /// Mutable heap-cell local slot (`sunbeam_rt:cell_set/2`).
    CellLocal(LocalId),
    /// Immutable capture slot in `EnvTuple`.
    Capture(CaptureId),
    /// Mutable heap-cell capture slot in `EnvTuple` (`sunbeam_rt:cell_set/2`).
    CellCapture(CaptureId),
    /// Global property (`sunbeam_rt:set_global/2`).
    Global(String),
    /// Object property (`obj[prop] = val`).
    Member {
        object: Box<IrExpr>,
        property: Box<IrExpr>,
    },
    /// Private class field (`obj.#field = val`).
    PrivateMember {
        object: Box<IrExpr>,
        class_brand: String,
        field: String,
    },
    /// Super property (`super[prop] = val`).
    SuperMember {
        super_class: Box<IrExpr>,
        property: Box<IrExpr>,
    },
    /// Discard value (e.g. skipped destructuring slot).
    Discard,
}

/// An element inside an array literal.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum IrArrayElem {
    Expr(IrExpr),
    Spread(IrExpr),
    Hole,
}

/// A property entry inside an object literal.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum IrObjProp {
    KeyValue { key: IrExpr, value: IrExpr },
    Getter { key: IrExpr, func: IrExpr },
    Setter { key: IrExpr, func: IrExpr },
    Spread(IrExpr),
}

/// An argument in a call or `new` expression.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum IrCallArg {
    Expr(IrExpr),
    Spread(IrExpr),
}

/// Kind of class member method/accessor.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum ClassMemberKind {
    Method,
    Getter,
    Setter,
}

/// A method or accessor attached to a class definition.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IrClassMember {
    pub key: IrExpr,
    pub kind: ClassMemberKind,
    pub is_static: bool,
    pub func: IrExpr,
}

/// A single link in an optional chaining expression (`a?.b`, `a?.[k]`, `a?.(args)`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum IrOptionalOp {
    Member {
        property: IrExpr,
        optional: bool,
    },
    Call {
        args: Vec<IrCallArg>,
        optional: bool,
    },
}

/// Expression node with source span.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IrExpr {
    pub kind: IrExprKind,
    pub span: SpanInfo,
}

impl IrExpr {
    pub fn new(kind: IrExprKind, span: SpanInfo) -> Self {
        Self { kind, span }
    }

    pub fn dummy(kind: IrExprKind) -> Self {
        Self {
            kind,
            span: SpanInfo::default(),
        }
    }
}

/// All JS/TS expression forms lowered into `sunbeam-ir`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum IrExprKind {
    // --- Literals ---
    Undefined,
    Null,
    Bool(bool),
    Int(i64),
    Float(f64),
    String(String),
    /// Arbitrary-precision BigInt stored as decimal string (optional leading `-`).
    BigInt(String),
    RegExp {
        pattern: String,
        flags: String,
    },
    /// Raw JSON source string (used for `.json` modules such as `package.json` or `mime-db/db.json`),
    /// lowered directly to a BEAM UTF-8 binary literal + `sunbeam_js:json_parse/1`.
    JsonLiteral(String),

    // --- Scope & special bindings ---
    This,
    NewTarget,
    Arguments,
    ImportMetaUrl,
    ModuleObject,
    ExportsObject,
    /// First-class CJS `require` function value (with `.resolve`, `.cache`, `.main`).
    RequireFunction,
    /// CJS `__filename` (canonical source file path).
    CjsFilename,
    /// CJS `__dirname` (directory of canonical source file path).
    CjsDirname,
    Local(LocalId),
    CellLocal(LocalId),
    Capture(CaptureId),
    CellCapture(CaptureId),
    Global(String),
    /// Safe `typeof ident` on an undeclared global (returns `"undefined"`, never throws).
    TypeofGlobal(String),

    // --- Module imports ---
    Import(ImportSource),
    DynamicImport(Box<IrExpr>),
    Require(Box<IrExpr>),
    /// CJS `require.resolve(expr)` -> calls `sunbeam_rt:cjs_resolve/2`.
    RequireResolve(Box<IrExpr>),

    // --- Closures & classes ---
    MakeClosure {
        func_id: FuncId,
        captures: Vec<CaptureSource>,
    },
    Class {
        name: String,
        super_class: Option<Box<IrExpr>>,
        ctor: FuncId,
        ctor_captures: Vec<CaptureSource>,
        members: Vec<IrClassMember>,
        /// Optional static initialization block / static field initializer function.
        static_init: Option<FuncId>,
        static_init_captures: Vec<CaptureSource>,
    },

    // --- Compound literals ---
    Array(Vec<IrArrayElem>),
    Object(Vec<IrObjProp>),
    TemplateLiteral {
        quasis: Vec<String>,
        exprs: Vec<IrExpr>,
    },
    TaggedTemplate {
        tag: Box<IrExpr>,
        /// Optional receiver `this` if `tag` was a member expression `obj.tag`...``.
        this_expr: Option<Box<IrExpr>>,
        cooked: Vec<Option<String>>,
        raw: Vec<String>,
        exprs: Vec<IrExpr>,
    },

    // --- Property access ---
    Member {
        object: Box<IrExpr>,
        property: Box<IrExpr>,
    },
    PrivateMember {
        object: Box<IrExpr>,
        class_brand: String,
        field: String,
    },
    InitPrivate {
        object: Box<IrExpr>,
        class_brand: String,
        field: String,
        value: Box<IrExpr>,
    },
    SuperMember {
        super_class: Box<IrExpr>,
        property: Box<IrExpr>,
    },

    // --- Calls & construction ---
    Call {
        callee: Box<IrExpr>,
        args: Vec<IrCallArg>,
    },
    MethodCall {
        object: Box<IrExpr>,
        property: Box<IrExpr>,
        args: Vec<IrCallArg>,
    },
    SuperCall {
        super_class: Box<IrExpr>,
        args: Vec<IrCallArg>,
    },
    SuperMethodCall {
        super_class: Box<IrExpr>,
        property: Box<IrExpr>,
        args: Vec<IrCallArg>,
    },
    New {
        callee: Box<IrExpr>,
        args: Vec<IrCallArg>,
    },

    // --- Optional chaining ---
    OptionalChain {
        base: Box<IrExpr>,
        chain: Vec<IrOptionalOp>,
    },

    // --- Operators ---
    Unary {
        op: UnaryOp,
        operand: Box<IrExpr>,
    },
    Delete {
        object: Box<IrExpr>,
        property: Box<IrExpr>,
    },
    Binary {
        op: BinaryOp,
        left: Box<IrExpr>,
        right: Box<IrExpr>,
    },
    Logical {
        op: LogicalOp,
        left: Box<IrExpr>,
        right: Box<IrExpr>,
    },
    Conditional {
        cond: Box<IrExpr>,
        consequent: Box<IrExpr>,
        alternate: Box<IrExpr>,
    },
    Assign {
        target: IrAssignTarget,
        value: Box<IrExpr>,
    },
    CompoundAssign {
        op: BinaryOp,
        target: IrAssignTarget,
        value: Box<IrExpr>,
    },
    LogicalAssign {
        op: LogicalOp,
        target: IrAssignTarget,
        value: Box<IrExpr>,
    },
    Update {
        op: UpdateOp,
        prefix: bool,
        target: IrAssignTarget,
    },
    Sequence(Vec<IrExpr>),

    // --- Async & generators ---
    Await(Box<IrExpr>),
    Yield {
        value: Option<Box<IrExpr>>,
        delegate: bool,
    },

    // --- Destructuring rest helpers ---
    ObjectRest {
        source: Box<IrExpr>,
        excluded_keys: Vec<IrExpr>,
    },
    ArrayRest {
        iterable: Box<IrExpr>,
        start_index: u32,
    },

    // --- Inline statement block producing a value ---
    BlockExpr {
        stmts: Vec<IrStmt>,
        result: Box<IrExpr>,
    },
}
