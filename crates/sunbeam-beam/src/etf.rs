//! Erlang External Term Format (ETF version 131) encoder and zlib compression
//! helper for `LitT`, `Attr`, and `CInf` chunks.

use std::io::Write;

use flate2::Compression;
use flate2::write::ZlibEncoder;

use crate::error::BeamError;

pub const ETF_VERSION: u8 = 131;

const NEW_FLOAT_EXT: u8 = 70;
const SMALL_INTEGER_EXT: u8 = 97;
const INTEGER_EXT: u8 = 98;
const SMALL_TUPLE_EXT: u8 = 104;
const LARGE_TUPLE_EXT: u8 = 105;
const NIL_EXT: u8 = 106;
const STRING_EXT: u8 = 107;
const LIST_EXT: u8 = 108;
const BINARY_EXT: u8 = 109;
const SMALL_BIG_EXT: u8 = 110;
const LARGE_BIG_EXT: u8 = 111;
const MAP_EXT: u8 = 116;
const ATOM_UTF8_EXT: u8 = 118;
const SMALL_ATOM_UTF8_EXT: u8 = 119;

/// An Erlang term that can be serialized in External Term Format (version 131).
#[derive(Debug, Clone)]
pub enum EtfTerm {
    /// Erlang UTF-8 atom (e.g. `ok`, `undefined`, `'hello'`).
    Atom(String),
    /// Signed 64-bit integer.
    Integer(i64),
    /// Arbitrary-precision signed integer stored as little-endian magnitude bytes.
    BigInt { negative: bool, le_bytes: Vec<u8> },
    /// IEEE 754 double-precision float (`NEW_FLOAT_EXT`).
    Float(f64),
    /// Raw byte binary (`<<"...">>`). Also used for UTF-8 JS strings in `sunbeam`.
    Binary(Vec<u8>),
    /// Erlang byte-string (`STRING_EXT`, list of 0..=255 bytes — used for charlists like `CInf`).
    ByteList(Vec<u8>),
    /// Empty list `[]`.
    Nil,
    /// Proper list `[E1, E2, ...]`.
    List(Vec<EtfTerm>),
    /// Improper list `[E1, E2, ... | Tail]`.
    ImproperList {
        elements: Vec<EtfTerm>,
        tail: Box<EtfTerm>,
    },
    /// Erlang tuple `{E1, E2, ...}`.
    Tuple(Vec<EtfTerm>),
    /// Erlang map `#{K1 => V1, ...}`.
    Map(Vec<(EtfTerm, EtfTerm)>),
}

impl EtfTerm {
    /// Convenience constructor for a UTF-8 binary (JS string representation).
    pub fn utf8_binary(s: impl Into<String>) -> Self {
        EtfTerm::Binary(s.into().into_bytes())
    }

    /// Convenience constructor for an Erlang charlist (ASCII/Latin-1 string).
    pub fn charlist(s: impl AsRef<str>) -> Self {
        let s = s.as_ref();
        if s.is_empty() {
            return EtfTerm::Nil;
        }
        if s.chars().all(|c| (c as u32) <= 255) && s.len() <= u16::MAX as usize {
            EtfTerm::ByteList(s.chars().map(|c| c as u8).collect())
        } else {
            EtfTerm::List(s.chars().map(|c| EtfTerm::Integer(c as i64)).collect())
        }
    }

    /// Construct an `EtfTerm` from a signed 128-bit integer.
    pub fn from_i128(v: i128) -> Self {
        if let Ok(i) = i64::try_from(v) {
            return EtfTerm::Integer(i);
        }
        let negative = v < 0;
        let mag: u128 = v.unsigned_abs();
        let mut le_bytes = mag.to_le_bytes().to_vec();
        while le_bytes.last() == Some(&0) {
            le_bytes.pop();
        }
        EtfTerm::BigInt { negative, le_bytes }
    }

    /// Construct an `EtfTerm` from an unsigned 128-bit integer (e.g. MD5 `vsn`).
    pub fn from_u128(v: u128) -> Self {
        if let Ok(i) = i64::try_from(v) {
            return EtfTerm::Integer(i);
        }
        let mut le_bytes = v.to_le_bytes().to_vec();
        while le_bytes.last() == Some(&0) {
            le_bytes.pop();
        }
        EtfTerm::BigInt {
            negative: false,
            le_bytes,
        }
    }

    /// Parse an arbitrary-precision decimal, hex (`0x`), octal (`0o`), or binary (`0b`)
    /// integer string (with optional leading `+`/`-` and optional `_` separators).
    pub fn bigint_from_str(raw: &str) -> Result<Self, BeamError> {
        let s = raw.trim();
        let (negative, rest) = if let Some(r) = s.strip_prefix('-') {
            (true, r)
        } else if let Some(r) = s.strip_prefix('+') {
            (false, r)
        } else {
            (false, s)
        };
        let rest = rest.strip_suffix('n').unwrap_or(rest);
        let (radix, digits) = if let Some(r) = rest.strip_prefix("0x").or_else(|| rest.strip_prefix("0X")) {
            (16u32, r)
        } else if let Some(r) = rest.strip_prefix("0o").or_else(|| rest.strip_prefix("0O")) {
            (8u32, r)
        } else if let Some(r) = rest.strip_prefix("0b").or_else(|| rest.strip_prefix("0B")) {
            (2u32, r)
        } else {
            (10u32, rest)
        };

        let mut le_bytes: Vec<u8> = Vec::new();
        let mut saw_digit = false;
        for ch in digits.chars() {
            if ch == '_' {
                continue;
            }
            let d = ch
                .to_digit(radix)
                .ok_or_else(|| BeamError::InvalidBigInt(raw.to_string()))?;
            saw_digit = true;
            let mut carry = d;
            for byte in &mut le_bytes {
                let acc = (*byte as u32) * radix + carry;
                *byte = (acc & 0xff) as u8;
                carry = acc >> 8;
            }
            while carry > 0 {
                le_bytes.push((carry & 0xff) as u8);
                carry >>= 8;
            }
        }
        if !saw_digit {
            return Err(BeamError::InvalidBigInt(raw.to_string()));
        }
        while le_bytes.last() == Some(&0) {
            le_bytes.pop();
        }
        if le_bytes.is_empty() {
            return Ok(EtfTerm::Integer(0));
        }
        // Fit into Integer(i64) when possible for compact representation.
        if le_bytes.len() <= 8 {
            let mut buf = [0u8; 8];
            buf[..le_bytes.len()].copy_from_slice(&le_bytes);
            let mag = u64::from_le_bytes(buf);
            if !negative && mag <= i64::MAX as u64 {
                return Ok(EtfTerm::Integer(mag as i64));
            }
            if negative && mag <= (i64::MAX as u64) + 1 {
                let val = if mag == (i64::MAX as u64) + 1 {
                    i64::MIN
                } else {
                    -(mag as i64)
                };
                return Ok(EtfTerm::Integer(val));
            }
        }
        Ok(EtfTerm::BigInt { negative, le_bytes })
    }

    /// Encode this term in Erlang External Term Format (starting with version byte `131`).
    pub fn to_etf_bytes(&self) -> Result<Vec<u8>, BeamError> {
        let mut buf = Vec::with_capacity(32);
        buf.push(ETF_VERSION);
        self.encode_into(&mut buf)?;
        Ok(buf)
    }

    fn encode_into(&self, out: &mut Vec<u8>) -> Result<(), BeamError> {
        match self {
            EtfTerm::Atom(name) => {
                let bytes = name.as_bytes();
                if bytes.len() <= u8::MAX as usize {
                    out.push(SMALL_ATOM_UTF8_EXT);
                    out.push(bytes.len() as u8);
                    out.extend_from_slice(bytes);
                } else if bytes.len() <= u16::MAX as usize {
                    out.push(ATOM_UTF8_EXT);
                    out.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
                    out.extend_from_slice(bytes);
                } else {
                    return Err(BeamError::AtomTooLong(name.clone()));
                }
            }
            EtfTerm::Integer(n) => {
                let n = *n;
                if (0..=255).contains(&n) {
                    out.push(SMALL_INTEGER_EXT);
                    out.push(n as u8);
                } else if (i32::MIN as i64..=i32::MAX as i64).contains(&n) {
                    out.push(INTEGER_EXT);
                    out.extend_from_slice(&(n as i32).to_be_bytes());
                } else {
                    let negative = n < 0;
                    let mag = n.unsigned_abs();
                    let mut le = mag.to_le_bytes().to_vec();
                    while le.last() == Some(&0) {
                        le.pop();
                    }
                    encode_bigint(negative, &le, out);
                }
            }
            EtfTerm::BigInt { negative, le_bytes } => {
                let mut trimmed = le_bytes.as_slice();
                while trimmed.last() == Some(&0) {
                    trimmed = &trimmed[..trimmed.len() - 1];
                }
                if trimmed.is_empty() {
                    out.push(SMALL_INTEGER_EXT);
                    out.push(0);
                } else {
                    encode_bigint(*negative, trimmed, out);
                }
            }
            EtfTerm::Float(f) => {
                out.push(NEW_FLOAT_EXT);
                out.extend_from_slice(&f.to_bits().to_be_bytes());
            }
            EtfTerm::Binary(bytes) => {
                out.push(BINARY_EXT);
                out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
                out.extend_from_slice(bytes);
            }
            EtfTerm::ByteList(bytes) => {
                if bytes.is_empty() {
                    out.push(NIL_EXT);
                } else if bytes.len() <= u16::MAX as usize {
                    out.push(STRING_EXT);
                    out.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
                    out.extend_from_slice(bytes);
                } else {
                    out.push(LIST_EXT);
                    out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
                    for &b in bytes {
                        out.push(SMALL_INTEGER_EXT);
                        out.push(b);
                    }
                    out.push(NIL_EXT);
                }
            }
            EtfTerm::Nil => {
                out.push(NIL_EXT);
            }
            EtfTerm::List(elems) => {
                if elems.is_empty() {
                    out.push(NIL_EXT);
                } else {
                    out.push(LIST_EXT);
                    out.extend_from_slice(&(elems.len() as u32).to_be_bytes());
                    for el in elems {
                        el.encode_into(out)?;
                    }
                    out.push(NIL_EXT);
                }
            }
            EtfTerm::ImproperList { elements, tail } => {
                if elements.is_empty() {
                    tail.encode_into(out)?;
                } else {
                    out.push(LIST_EXT);
                    out.extend_from_slice(&(elements.len() as u32).to_be_bytes());
                    for el in elements {
                        el.encode_into(out)?;
                    }
                    tail.encode_into(out)?;
                }
            }
            EtfTerm::Tuple(elems) => {
                if elems.len() <= u8::MAX as usize {
                    out.push(SMALL_TUPLE_EXT);
                    out.push(elems.len() as u8);
                } else {
                    out.push(LARGE_TUPLE_EXT);
                    out.extend_from_slice(&(elems.len() as u32).to_be_bytes());
                }
                for el in elems {
                    el.encode_into(out)?;
                }
            }
            EtfTerm::Map(pairs) => {
                out.push(MAP_EXT);
                out.extend_from_slice(&(pairs.len() as u32).to_be_bytes());
                for (k, v) in pairs {
                    k.encode_into(out)?;
                    v.encode_into(out)?;
                }
            }
        }
        Ok(())
    }
}

fn encode_bigint(negative: bool, le_bytes: &[u8], out: &mut Vec<u8>) {
    if le_bytes.len() <= u8::MAX as usize {
        out.push(SMALL_BIG_EXT);
        out.push(le_bytes.len() as u8);
    } else {
        out.push(LARGE_BIG_EXT);
        out.extend_from_slice(&(le_bytes.len() as u32).to_be_bytes());
    }
    out.push(if negative { 1 } else { 0 });
    out.extend_from_slice(le_bytes);
}

/// Compress bytes using zlib (used for BEAM `LitT` chunk).
pub fn zlib_compress(data: &[u8]) -> Result<Vec<u8>, BeamError> {
    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder
        .write_all(data)
        .map_err(|e| BeamError::CompressionFailed(e.to_string()))?;
    encoder
        .finish()
        .map_err(|e| BeamError::CompressionFailed(e.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encode_primitives_and_containers() {
        assert_eq!(EtfTerm::Integer(0).to_etf_bytes().unwrap(), vec![131, 97, 0]);
        assert_eq!(
            EtfTerm::Integer(255).to_etf_bytes().unwrap(),
            vec![131, 97, 255]
        );
        assert_eq!(
            EtfTerm::Integer(256).to_etf_bytes().unwrap(),
            vec![131, 98, 0, 0, 1, 0]
        );
        assert_eq!(
            EtfTerm::Integer(-1).to_etf_bytes().unwrap(),
            vec![131, 98, 255, 255, 255, 255]
        );
        assert_eq!(
            EtfTerm::Integer(2147483648).to_etf_bytes().unwrap(),
            vec![131, 110, 4, 0, 0, 0, 0, 128]
        );
        assert_eq!(
            EtfTerm::Integer(-2147483649).to_etf_bytes().unwrap(),
            vec![131, 110, 4, 1, 1, 0, 0, 128]
        );
        assert_eq!(
            EtfTerm::bigint_from_str("123456789012345678901234567890")
                .unwrap()
                .to_etf_bytes()
                .unwrap(),
            vec![
                131, 110, 13, 0, 210, 10, 63, 78, 238, 224, 115, 195, 246, 15, 233, 142, 1
            ]
        );
        assert_eq!(
            EtfTerm::Float(3.14).to_etf_bytes().unwrap(),
            vec![131, 70, 64, 9, 30, 184, 81, 235, 133, 31]
        );
        assert_eq!(
            EtfTerm::Float(-0.0).to_etf_bytes().unwrap(),
            vec![131, 70, 128, 0, 0, 0, 0, 0, 0, 0]
        );
        assert_eq!(
            EtfTerm::Atom("ok".into()).to_etf_bytes().unwrap(),
            vec![131, 119, 2, b'o', b'k']
        );
        assert_eq!(EtfTerm::Nil.to_etf_bytes().unwrap(), vec![131, 106]);
        assert_eq!(
            EtfTerm::utf8_binary("hello").to_etf_bytes().unwrap(),
            vec![131, 109, 0, 0, 0, 5, b'h', b'e', b'l', b'l', b'o']
        );
        assert_eq!(
            EtfTerm::Tuple(vec![EtfTerm::Atom("a".into()), EtfTerm::Integer(1)])
                .to_etf_bytes()
                .unwrap(),
            vec![131, 104, 2, 119, 1, b'a', 97, 1]
        );
    }

    #[test]
    fn bigint_hex_bin_oct() {
        assert_eq!(
            EtfTerm::bigint_from_str("0xff").unwrap().to_etf_bytes().unwrap(),
            vec![131, 97, 255]
        );
        assert_eq!(
            EtfTerm::bigint_from_str("-0b1010").unwrap().to_etf_bytes().unwrap(),
            EtfTerm::Integer(-10).to_etf_bytes().unwrap()
        );
        assert_eq!(
            EtfTerm::bigint_from_str("0o77").unwrap().to_etf_bytes().unwrap(),
            vec![131, 97, 63]
        );
    }
}
