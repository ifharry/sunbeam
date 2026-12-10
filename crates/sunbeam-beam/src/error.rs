use thiserror::Error;

/// Errors that can occur while assembling or serializing a BEAM module.
#[derive(Debug, Error)]
pub enum BeamError {
    #[error("atom exceeds maximum length (65535 bytes): {0}")]
    AtomTooLong(String),

    #[error("invalid bigint string: {0}")]
    InvalidBigInt(String),

    #[error("filename exceeds maximum length (65535 bytes): {0}")]
    FilenameTooLong(String),

    #[error("unknown lambda target label {0}: no function in this module has entry label {0}")]
    UnknownLambdaTarget(u32),

    #[error("function '{name}/{arity}' defined more than once")]
    DuplicateFunction { name: String, arity: u32 },

    #[error("zlib compression failed: {0}")]
    CompressionFailed(String),

    #[error("invalid instruction operand: {0}")]
    InvalidOperand(String),

    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}
