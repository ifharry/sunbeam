//! BEAM compact term encoding matching OTP 29 `beam_asm:encode/2`.

/// Compact term tags (from OTP 29 `beam_opcodes.hrl`).
pub const TAG_U: u8 = 0; // Unsigned literal (arity, import idx, lambda idx, line idx, etc.)
pub const TAG_I: u8 = 1; // Signed integer
pub const TAG_A: u8 = 2; // Atom index (0 = nil)
pub const TAG_X: u8 = 3; // X register
pub const TAG_Y: u8 = 4; // Y register
pub const TAG_F: u8 = 5; // Label (0 = fail/throw)
#[allow(dead_code)]
pub const TAG_H: u8 = 6; // Character (legacy)
pub const TAG_Z: u8 = 7; // Extended tag

/// Extended sub-tags (encoded with `TAG_Z`).
pub const EXT_LIST: u32 = 1;
pub const EXT_FLOAT_REG: u32 = 2;
pub const EXT_ALLOC_LIST: u32 = 3;
pub const EXT_LITERAL: u32 = 4;
#[allow(dead_code)]
pub const EXT_TYPED_REG: u32 = 5;

/// Encode a non-negative integer with the given 3-bit BEAM tag.
pub fn encode_unsigned(tag: u8, n: u64, out: &mut Vec<u8>) {
    debug_assert!(tag <= 7);
    if n < 16 {
        out.push(((n as u8) << 4) | tag);
    } else if n < 0x800 {
        let hi = (((n >> 3) as u8) & 0b1110_0000) | tag | 0b0000_1000;
        let lo = (n & 0xff) as u8;
        out.push(hi);
        out.push(lo);
    } else {
        let bytes = positive_to_twos_complement_bytes(n as u128);
        encode_bytes(tag, &bytes, out);
    }
}

/// Encode a signed integer (`i64`) with the given 3-bit BEAM tag.
pub fn encode_signed(tag: u8, n: i64, out: &mut Vec<u8>) {
    encode_signed_i128(tag, n as i128, out);
}

/// Encode a signed 128-bit integer with the given 3-bit BEAM tag, matching
/// OTP 29 `beam_asm:encode/2` exactly.
pub fn encode_signed_i128(tag: u8, n: i128, out: &mut Vec<u8>) {
    debug_assert!(tag <= 7);
    if n < 0 {
        let bytes = negative_to_twos_complement_bytes(n);
        encode_bytes(tag, &bytes, out);
    } else if n < 16 {
        out.push(((n as u8) << 4) | tag);
    } else if n < 0x800 {
        let hi = (((n >> 3) as u8) & 0b1110_0000) | tag | 0b0000_1000;
        let lo = (n & 0xff) as u8;
        out.push(hi);
        out.push(lo);
    } else {
        let bytes = positive_to_twos_complement_bytes(n as u128);
        encode_bytes(tag, &bytes, out);
    }
}

/// Encode a multi-byte payload (length >= 2) with tag `tag`.
fn encode_bytes(tag: u8, bytes: &[u8], out: &mut Vec<u8>) {
    let num = bytes.len();
    debug_assert!(num >= 2);
    if num <= 8 {
        out.push((((num - 2) as u8) << 5) | 0b0001_1000 | tag);
        out.extend_from_slice(bytes);
    } else {
        out.push(0b1111_1000 | tag);
        encode_unsigned(TAG_U, (num - 9) as u64, out);
        out.extend_from_slice(bytes);
    }
}

/// Convert a positive integer (>= 0x800) to minimal big-endian signed two's
/// complement bytes (prepending `0x00` if the top bit is set).
fn positive_to_twos_complement_bytes(n: u128) -> Vec<u8> {
    let be = n.to_be_bytes();
    let first_nonzero = be.iter().position(|&b| b != 0).unwrap_or(be.len() - 1);
    let slice = &be[first_nonzero..];
    if slice[0] & 0x80 != 0 {
        let mut v = Vec::with_capacity(slice.len() + 1);
        v.push(0x00);
        v.extend_from_slice(slice);
        v
    } else {
        slice.to_vec()
    }
}

/// Convert a negative integer to minimal big-endian two's complement bytes
/// (always at least 2 bytes, matching `beam_asm:negative_to_bytes/1`).
fn negative_to_twos_complement_bytes(n: i128) -> Vec<u8> {
    debug_assert!(n < 0);
    if n >= -0x8000 {
        return (n as i16).to_be_bytes().to_vec();
    }
    let be = n.to_be_bytes();
    // Strip redundant leading 0xff bytes while keeping the top bit of the
    // remaining first byte equal to 1 and maintaining at least 2 bytes.
    let mut start = 0;
    while start + 2 < be.len() && be[start] == 0xff && (be[start + 1] & 0x80) != 0 {
        start += 1;
    }
    be[start..].to_vec()
}

/// Encode `TAG_U` unsigned literal.
pub fn encode_u(n: u64, out: &mut Vec<u8>) {
    encode_unsigned(TAG_U, n, out);
}

/// Encode `TAG_I` signed integer.
pub fn encode_i(n: i64, out: &mut Vec<u8>) {
    encode_signed(TAG_I, n, out);
}

/// Encode `TAG_A` atom index (0 = `nil`).
pub fn encode_a(idx: u32, out: &mut Vec<u8>) {
    encode_unsigned(TAG_A, idx as u64, out);
}

/// Encode `TAG_X` register.
pub fn encode_x(reg: u32, out: &mut Vec<u8>) {
    encode_unsigned(TAG_X, reg as u64, out);
}

/// Encode `TAG_Y` register.
pub fn encode_y(reg: u32, out: &mut Vec<u8>) {
    encode_unsigned(TAG_Y, reg as u64, out);
}

/// Encode `TAG_F` label (0 = fail/throw).
pub fn encode_f(label: u32, out: &mut Vec<u8>) {
    encode_unsigned(TAG_F, label as u64, out);
}

/// Encode an extended sub-tag (`TAG_Z`).
pub fn encode_z(subtag: u32, out: &mut Vec<u8>) {
    encode_unsigned(TAG_Z, subtag as u64, out);
}

/// Encode an extended literal pool reference (`{z, 4}, {u, index}`).
pub fn encode_ext_literal(index: u32, out: &mut Vec<u8>) {
    encode_z(EXT_LITERAL, out);
    encode_u(index as u64, out);
}

/// Encode an extended float register (`{z, 2}, {u, fr}`).
pub fn encode_ext_float_reg(fr: u32, out: &mut Vec<u8>) {
    encode_z(EXT_FLOAT_REG, out);
    encode_u(fr as u64, out);
}

/// Encode an extended list header (`{z, 1}, {u, len}`). Caller encodes `len` elements next.
pub fn encode_ext_list_header(len: usize, out: &mut Vec<u8>) {
    encode_z(EXT_LIST, out);
    encode_u(len as u64, out);
}

/// An allocation item inside an extended `alloc_list` operand.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AllocItem {
    /// Heap words (type tag 0).
    Words(u32),
    /// Float words (type tag 1).
    Floats(u32),
    /// Fun / closure entries (type tag 2).
    Funs(u32),
}

/// Encode an extended `alloc_list` operand (`{z, 3}, {u, len}, (type, val)*`).
pub fn encode_ext_alloc_list(items: &[AllocItem], out: &mut Vec<u8>) {
    encode_z(EXT_ALLOC_LIST, out);
    encode_u(items.len() as u64, out);
    for item in items {
        match *item {
            AllocItem::Words(w) => {
                encode_u(0, out);
                encode_u(w as u64, out);
            }
            AllocItem::Floats(f) => {
                encode_u(1, out);
                encode_u(f as u64, out);
            }
            AllocItem::Funs(n) => {
                encode_u(2, out);
                encode_u(n as u64, out);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn enc_i(n: i64) -> Vec<u8> {
        let mut v = Vec::new();
        encode_i(n, &mut v);
        v
    }

    fn enc_u(n: u64) -> Vec<u8> {
        let mut v = Vec::new();
        encode_u(n, &mut v);
        v
    }

    #[test]
    fn small_and_medium_unsigned() {
        assert_eq!(enc_u(0), vec![0x00]);
        assert_eq!(enc_u(1), vec![0x10]);
        assert_eq!(enc_u(15), vec![0xf0]);
        assert_eq!(enc_u(16), vec![0x08, 0x10]);
        assert_eq!(enc_u(42), vec![0x08, 0x2a]);
        assert_eq!(enc_u(2047), vec![0xe8, 0xff]);
        assert_eq!(enc_u(2048), vec![0x18, 0x08, 0x00]);
        assert_eq!(enc_u(32767), vec![0x18, 0x7f, 0xff]);
        assert_eq!(enc_u(32768), vec![0x38, 0x00, 0x80, 0x00]);
    }

    #[test]
    fn negative_integers() {
        assert_eq!(enc_i(-1), vec![0x19, 0xff, 0xff]);
        assert_eq!(enc_i(-128), vec![0x19, 0xff, 0x80]);
        assert_eq!(enc_i(-32768), vec![0x19, 0x80, 0x00]);
        assert_eq!(enc_i(-32769), vec![0x39, 0xff, 0x7f, 0xff]);
        assert_eq!(enc_i(0), vec![0x01]);
        assert_eq!(enc_i(42), vec![0x09, 0x2a]);
    }

    #[test]
    fn large_128bit_boundary() {
        let mut v = Vec::new();
        encode_signed_i128(TAG_I, i64::MAX as i128, &mut v);
        assert_eq!(v, vec![0xd9, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]);

        v.clear();
        encode_signed_i128(TAG_I, i64::MIN as i128, &mut v);
        assert_eq!(v, vec![0xd9, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);

        // 9-byte positive integer (needs extended length header 0xf8 | tag, u(0))
        v.clear();
        encode_signed_i128(TAG_I, (i64::MAX as i128) + 1, &mut v);
        assert_eq!(
            v,
            vec![0xf9, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        );
    }

    #[test]
    fn tags_and_extended() {
        let mut v = Vec::new();
        encode_x(0, &mut v);
        encode_y(0, &mut v);
        encode_a(0, &mut v);
        encode_f(1, &mut v);
        encode_ext_literal(0, &mut v);
        assert_eq!(v, vec![0x03, 0x04, 0x02, 0x15, 0x47, 0x00]);
    }
}
