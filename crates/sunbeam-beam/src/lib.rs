//! Pure-Rust Erlang/OTP 29 BEAM bytecode assembler and `.beam` binary emitter.
//!
//! Produces genuine OTP 29 `.beam` files (`FOR1`...`BEAM`) directly in Rust
//! without invoking `erlc`.

pub mod builder;
pub mod chunks;
pub mod compact;
pub mod error;
pub mod etf;
pub mod md5;
pub mod opcodes;
pub mod writer;

pub use builder::{BeamFuncBuilder, BeamModuleBuilder, FuncDecl};
pub use compact::AllocItem;
pub use error::BeamError;
pub use etf::{EtfTerm, zlib_compress};
pub use opcodes::{
    BEAM_FORMAT_NUMBER, CallFunTag, HeapNeed, Instruction, LineLocation, Mfa, Operand, Reg, op,
};
