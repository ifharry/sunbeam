//! Exact Erlang/OTP 29 BEAM opcodes, operand types, and typed `Instruction` enum.

use crate::compact::AllocItem;
use crate::etf::EtfTerm;

/// OTP 29 BEAM bytecode format number (`beam_opcodes:format_number()`).
pub const BEAM_FORMAT_NUMBER: u32 = 0;

/// Exact OTP 29 BEAM opcode numbers (verified against `beam_opcodes:opname/1`).
pub mod op {
    pub const LABEL: u8 = 1;
    pub const FUNC_INFO: u8 = 2;
    pub const INT_CODE_END: u8 = 3;
    pub const CALL: u8 = 4;
    pub const CALL_LAST: u8 = 5;
    pub const CALL_ONLY: u8 = 6;
    pub const CALL_EXT: u8 = 7;
    pub const CALL_EXT_LAST: u8 = 8;
    pub const BIF0: u8 = 9;
    pub const BIF1: u8 = 10;
    pub const BIF2: u8 = 11;
    pub const ALLOCATE: u8 = 12;
    pub const ALLOCATE_HEAP: u8 = 13;
    pub const TEST_HEAP: u8 = 16;
    pub const DEALLOCATE: u8 = 18;
    pub const RETURN: u8 = 19;
    pub const SEND: u8 = 20;
    pub const REMOVE_MESSAGE: u8 = 21;
    pub const TIMEOUT: u8 = 22;
    pub const LOOP_REC: u8 = 23;
    pub const LOOP_REC_END: u8 = 24;
    pub const WAIT: u8 = 25;
    pub const WAIT_TIMEOUT: u8 = 26;
    pub const IS_LT: u8 = 39;
    pub const IS_GE: u8 = 40;
    pub const IS_EQ: u8 = 41;
    pub const IS_NE: u8 = 42;
    pub const IS_EQ_EXACT: u8 = 43;
    pub const IS_NE_EXACT: u8 = 44;
    pub const IS_INTEGER: u8 = 45;
    pub const IS_FLOAT: u8 = 46;
    pub const IS_NUMBER: u8 = 47;
    pub const IS_ATOM: u8 = 48;
    pub const IS_PID: u8 = 49;
    pub const IS_REFERENCE: u8 = 50;
    pub const IS_PORT: u8 = 51;
    pub const IS_NIL: u8 = 52;
    pub const IS_BINARY: u8 = 53;
    pub const IS_LIST: u8 = 55;
    pub const IS_NONEMPTY_LIST: u8 = 56;
    pub const IS_TUPLE: u8 = 57;
    pub const TEST_ARITY: u8 = 58;
    pub const SELECT_VAL: u8 = 59;
    pub const SELECT_TUPLE_ARITY: u8 = 60;
    pub const JUMP: u8 = 61;
    pub const CATCH: u8 = 62;
    pub const CATCH_END: u8 = 63;
    pub const MOVE: u8 = 64;
    pub const GET_LIST: u8 = 65;
    pub const GET_TUPLE_ELEMENT: u8 = 66;
    pub const PUT_LIST: u8 = 69;
    pub const BADMATCH: u8 = 72;
    pub const IF_END: u8 = 73;
    pub const CASE_END: u8 = 74;
    pub const CALL_FUN: u8 = 75;
    pub const IS_FUNCTION: u8 = 77;
    pub const CALL_EXT_ONLY: u8 = 78;
    pub const TRY: u8 = 104;
    pub const TRY_END: u8 = 105;
    pub const TRY_CASE: u8 = 106;
    pub const TRY_CASE_END: u8 = 107;
    pub const RAISE: u8 = 108;
    pub const APPLY: u8 = 112;
    pub const APPLY_LAST: u8 = 113;
    pub const IS_BOOLEAN: u8 = 114;
    pub const IS_FUNCTION2: u8 = 115;
    pub const GC_BIF1: u8 = 124;
    pub const GC_BIF2: u8 = 125;
    pub const IS_BITSTR: u8 = 129;
    pub const TRIM: u8 = 136;
    pub const ON_LOAD: u8 = 149;
    pub const GC_BIF3: u8 = 152;
    pub const LINE: u8 = 153;
    pub const PUT_MAP_ASSOC: u8 = 154;
    pub const PUT_MAP_EXACT: u8 = 155;
    pub const IS_MAP: u8 = 156;
    pub const HAS_MAP_FIELDS: u8 = 157;
    pub const GET_MAP_ELEMENTS: u8 = 158;
    pub const IS_TAGGED_TUPLE: u8 = 159;
    pub const BUILD_STACKTRACE: u8 = 160;
    pub const RAW_RAISE: u8 = 161;
    pub const GET_HD: u8 = 162;
    pub const GET_TL: u8 = 163;
    pub const PUT_TUPLE2: u8 = 164;
    pub const SWAP: u8 = 169;
    pub const MAKE_FUN3: u8 = 171;
    pub const INIT_YREGS: u8 = 172;
    pub const RECV_MARKER_BIND: u8 = 173;
    pub const RECV_MARKER_CLEAR: u8 = 174;
    pub const RECV_MARKER_RESERVE: u8 = 175;
    pub const RECV_MARKER_USE: u8 = 176;
    pub const CALL_FUN2: u8 = 178;
    pub const BIF3: u8 = 185;
}

/// A BEAM register (either an argument/scratch `X` register or a stack `Y` register).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Reg {
    X(u32),
    Y(u32),
}

impl Reg {
    pub const fn x(n: u32) -> Self {
        Reg::X(n)
    }

    pub const fn y(n: u32) -> Self {
        Reg::Y(n)
    }
}

/// Heap space requirement for `test_heap` and `allocate_heap`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HeapNeed {
    /// Simple word count (encoded as `TAG_U`).
    Words(u32),
    /// Extended allocation list (e.g., words + floats + funs for `make_fun3`).
    AllocList(Vec<AllocItem>),
}

impl From<u32> for HeapNeed {
    fn from(words: u32) -> Self {
        HeapNeed::Words(words)
    }
}

/// External `{Module, Function, Arity}` reference (auto-interned into `ImpT`).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Mfa {
    pub module: String,
    pub function: String,
    pub arity: u32,
}

impl Mfa {
    pub fn new(module: impl Into<String>, function: impl Into<String>, arity: u32) -> Self {
        Self {
            module: module.into(),
            function: function.into(),
            arity,
        }
    }
}

/// First operand tag for `call_fun2/3`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CallFunTag {
    /// `{atom, unsafe}` — runtime checks that `func` is a fun of the right arity.
    Unsafe,
    /// `{atom, safe}` — caller guarantees `func` is a fun of the right arity.
    Safe,
    /// Direct call to a known local lambda entry label (auto-interns its `FunT` entry).
    LocalEntry { entry_label: u32, num_free: u32 },
}

/// A typed BEAM instruction operand.
#[derive(Debug, Clone)]
pub enum Operand {
    /// `X` register (`{x, n}`).
    X(u32),
    /// `Y` register (`{y, n}`).
    Y(u32),
    /// Atom literal (auto-interned into `AtU8`).
    Atom(String),
    /// Empty list `[]` (`TAG_A`, 0).
    Nil,
    /// Inline signed integer (`TAG_I`).
    Int(i64),
    /// IEEE 754 float (automatically stored in `LitT`).
    Float(f64),
    /// Raw binary (automatically stored in `LitT`).
    Binary(Vec<u8>),
    /// Arbitrary constant term (stored in `LitT`, or lowered to `Nil`/`Atom`/`Int`).
    Literal(EtfTerm),
    /// Jump / fail label (`{f, label}`; `0` = raise exception on failure).
    Label(u32),
    /// Unsigned integer literal (`TAG_U`).
    Unsigned(u32),
    /// Floating-point register (`{fr, n}`).
    FloatReg(u32),
}

impl Operand {
    pub const fn x(n: u32) -> Self {
        Operand::X(n)
    }

    pub const fn y(n: u32) -> Self {
        Operand::Y(n)
    }

    pub fn atom(name: impl Into<String>) -> Self {
        Operand::Atom(name.into())
    }

    pub fn string(s: impl Into<String>) -> Self {
        Operand::Binary(s.into().into_bytes())
    }

    pub const fn int(n: i64) -> Self {
        Operand::Int(n)
    }

    pub const fn float(f: f64) -> Self {
        Operand::Float(f)
    }

    pub const fn nil() -> Self {
        Operand::Nil
    }
}

impl From<Reg> for Operand {
    fn from(r: Reg) -> Self {
        match r {
            Reg::X(n) => Operand::X(n),
            Reg::Y(n) => Operand::Y(n),
        }
    }
}

/// Source location attached to a `line/1` instruction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LineLocation {
    /// Source filename (if `None`, uses the module's default filename).
    pub file: Option<String>,
    /// 1-based line number.
    pub line: u32,
}

/// Typed OTP 29 BEAM instruction.
#[derive(Debug, Clone)]
pub enum Instruction {
    /// `label(L)` — defines jump/entry label `L` (1-based).
    Label(u32),
    /// `func_info(Mod, Fun, Arity)` — function header immediately before entry label.
    FuncInfo {
        module: String,
        function: String,
        arity: u32,
    },
    /// `int_code_end` — end of module code marker.
    IntCodeEnd,
    /// `line(Loc)` — source line annotation (`None` emits `line(0)`).
    Line(Option<LineLocation>),

    // --- Calls ---
    /// Local body call: `call(Arity, EntryLabel)`.
    Call { arity: u32, label: u32 },
    /// Local tail call with deallocate: `call_last(Arity, EntryLabel, Deallocate)`.
    CallLast {
        arity: u32,
        label: u32,
        deallocate: u32,
    },
    /// Local tail call without stack frame: `call_only(Arity, EntryLabel)`.
    CallOnly { arity: u32, label: u32 },
    /// External body call: `call_ext(Arity, {extfunc, M, F, A})`.
    CallExt { arity: u32, mfa: Mfa },
    /// External tail call with deallocate: `call_ext_last(Arity, {extfunc, M, F, A}, Deallocate)`.
    CallExtLast {
        arity: u32,
        mfa: Mfa,
        deallocate: u32,
    },
    /// External tail call without stack frame: `call_ext_only(Arity, {extfunc, M, F, A})`.
    CallExtOnly { arity: u32, mfa: Mfa },
    /// Dynamic `apply(Arity)` (args in `x0..x(arity-1)`, Mod in `x(arity)`, Fun in `x(arity+1)`).
    Apply(u32),
    /// Tail dynamic `apply_last(Arity, Deallocate)`.
    ApplyLast { arity: u32, deallocate: u32 },

    // --- BIFs (module is always `erlang`) ---
    Bif0 { bif: String, dst: Reg },
    Bif1 {
        fail: u32,
        bif: String,
        arg: Operand,
        dst: Reg,
    },
    Bif2 {
        fail: u32,
        bif: String,
        arg1: Operand,
        arg2: Operand,
        dst: Reg,
    },
    Bif3 {
        fail: u32,
        bif: String,
        arg1: Operand,
        arg2: Operand,
        arg3: Operand,
        dst: Reg,
    },
    GcBif1 {
        fail: u32,
        live: u32,
        bif: String,
        arg: Operand,
        dst: Reg,
    },
    GcBif2 {
        fail: u32,
        live: u32,
        bif: String,
        arg1: Operand,
        arg2: Operand,
        dst: Reg,
    },
    GcBif3 {
        fail: u32,
        live: u32,
        bif: String,
        arg1: Operand,
        arg2: Operand,
        arg3: Operand,
        dst: Reg,
    },

    // --- Stack & Heap Management ---
    Allocate { stack_need: u32, live: u32 },
    AllocateHeap {
        stack_need: u32,
        heap_need: HeapNeed,
        live: u32,
    },
    TestHeap { heap_need: HeapNeed, live: u32 },
    InitYregs(Vec<u32>),
    Trim { n: u32, remaining: u32 },
    Deallocate(u32),
    Return,

    // --- Data Movement & Messaging ---
    Move { src: Operand, dst: Reg },
    Swap { a: Reg, b: Reg },
    Send,

    // --- Comparisons & Type Guards ---
    IsLt { fail: u32, a: Operand, b: Operand },
    IsGe { fail: u32, a: Operand, b: Operand },
    IsEq { fail: u32, a: Operand, b: Operand },
    IsNe { fail: u32, a: Operand, b: Operand },
    IsEqExact { fail: u32, a: Operand, b: Operand },
    IsNeExact { fail: u32, a: Operand, b: Operand },
    IsInteger { fail: u32, src: Operand },
    IsFloat { fail: u32, src: Operand },
    IsNumber { fail: u32, src: Operand },
    IsAtom { fail: u32, src: Operand },
    IsPid { fail: u32, src: Operand },
    IsReference { fail: u32, src: Operand },
    IsPort { fail: u32, src: Operand },
    IsNil { fail: u32, src: Operand },
    IsBinary { fail: u32, src: Operand },
    IsBitstr { fail: u32, src: Operand },
    IsList { fail: u32, src: Operand },
    IsNonemptyList { fail: u32, src: Operand },
    IsTuple { fail: u32, src: Operand },
    IsBoolean { fail: u32, src: Operand },
    IsFunction { fail: u32, src: Operand },
    IsFunction2 {
        fail: u32,
        src: Operand,
        arity: Operand,
    },
    IsMap { fail: u32, src: Operand },
    TestArity { fail: u32, src: Operand, arity: u32 },
    IsTaggedTuple {
        fail: u32,
        src: Operand,
        arity: u32,
        tag: String,
    },

    // --- Control Flow ---
    Jump(u32),
    SelectVal {
        src: Operand,
        fail: u32,
        pairs: Vec<(Operand, u32)>,
    },
    SelectTupleArity {
        src: Operand,
        fail: u32,
        pairs: Vec<(u32, u32)>,
    },

    // --- Tuples & Lists ---
    PutTuple2 { dst: Reg, elements: Vec<Operand> },
    GetTupleElement { src: Operand, index: u32, dst: Reg },
    PutList {
        head: Operand,
        tail: Operand,
        dst: Reg,
    },
    GetList { src: Operand, head: Reg, tail: Reg },
    GetHd { src: Operand, dst: Reg },
    GetTl { src: Operand, dst: Reg },

    // --- Maps ---
    PutMapAssoc {
        fail: u32,
        src: Operand,
        dst: Reg,
        live: u32,
        pairs: Vec<(Operand, Operand)>,
    },
    PutMapExact {
        fail: u32,
        src: Operand,
        dst: Reg,
        live: u32,
        pairs: Vec<(Operand, Operand)>,
    },
    GetMapElements {
        fail: u32,
        src: Operand,
        pairs: Vec<(Operand, Reg)>,
    },
    HasMapFields {
        fail: u32,
        src: Operand,
        keys: Vec<Operand>,
    },

    // --- Closures / Funs ---
    /// `make_fun3(FunIdx, Dst, {list, Env})`.
    /// `entry_label` is the entry label of the implementing local function in this module.
    /// The `FunT` entry is automatically created/reused with `num_free = env.len()`.
    MakeFun3 {
        entry_label: u32,
        dst: Reg,
        env: Vec<Operand>,
    },
    /// `call_fun(Arity)` — args in `x0..x(arity-1)`, fun in `x(arity)`.
    CallFun { arity: u32 },
    /// `call_fun2(Tag, Arity, Func)` — args in `x0..x(arity-1)`, fun in `func`.
    CallFun2 {
        tag: CallFunTag,
        arity: u32,
        func: Reg,
    },

    // --- Exceptions ---
    Try { y_reg: u32, fail: u32 },
    TryEnd { y_reg: u32 },
    TryCase { y_reg: u32 },
    TryCaseEnd { src: Operand },
    Raise {
        stacktrace: Operand,
        reason: Operand,
    },
    BuildStacktrace,
    RawRaise,
    Catch { y_reg: u32, fail: u32 },
    CatchEnd { y_reg: u32 },
    Badmatch(Operand),
    IfEnd,
    CaseEnd(Operand),

    // --- Process Receive ---
    LoopRec { fail: u32, dst: Reg },
    LoopRecEnd(u32),
    Wait(u32),
    WaitTimeout { fail: u32, timeout: Operand },
    RemoveMessage,
    Timeout,
    RecvMarkerReserve(Reg),
    RecvMarkerBind { marker: Reg, reference: Reg },
    RecvMarkerClear(Reg),
    RecvMarkerUse(Reg),

    // --- Module Hooks ---
    OnLoad,
}
