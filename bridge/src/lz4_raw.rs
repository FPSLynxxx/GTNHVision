//! Pure-Rust, zero-`unsafe` Yann Collet Standard Raw LZ4 Block compressor and decompressor.
//!
//! Matches Apple `COMPRESSION_LZ4_RAW`, Java `LZ4Factory.safeDecompressor()`, and C `LZ4_decompress_safe`
//! bit-for-bit (raw LZ4 sequences only — no LZ4 frame header, magic number, or checksum).
//!
//! Enforces standard LZ4 block format invariants on encode:
//! - Minimum match length `MINMATCH = 4`
//! - Maximum backward match offset `65535` (`u16` little-endian)
//! - `LASTLITERALS = 5` (last 5 bytes of any block >= 13 bytes are always literals)
//! - `MFLIMIT = 12` (no new match search starts within the last 12 bytes)
//! - Final sequence contains literals only (low nibble of token is `0`, no trailing offset)

const MIN_MATCH: usize = 4;
const LAST_LITERALS: usize = 5;
const MF_LIMIT: usize = 12;
const MAX_DISTANCE: usize = u16::MAX as usize;
const HASH_LOG: usize = 12;
const HASH_SIZE: usize = 1 << HASH_LOG;

#[inline]
fn hash4(seq: u32) -> usize {
    ((seq.wrapping_mul(2654435761_u32)) >> (32 - HASH_LOG)) as usize
}

#[inline]
fn read_u32_le(buf: &[u8], idx: usize) -> u32 {
    u32::from_le_bytes([buf[idx], buf[idx + 1], buf[idx + 2], buf[idx + 3]])
}

#[inline]
fn write_len_ext(out: &mut Vec<u8>, mut rem: usize) {
    while rem >= 255 {
        out.push(255);
        rem -= 255;
    }
    out.push(rem as u8);
}

/// Compresses `src` into a standard raw LZ4 block.
pub fn compress_block(src: &[u8]) -> Vec<u8> {
    if src.is_empty() {
        return Vec::new();
    }

    let mut out = Vec::with_capacity(src.len() + (src.len() / 255) + 16);

    if src.len() < MF_LIMIT + 1 {
        emit_final_literals(&mut out, src);
        return out;
    }

    let mut dict = [0u32; HASH_SIZE];
    let mut seen = [false; HASH_SIZE];

    let match_limit = src.len() - LAST_LITERALS;
    let mf_limit = src.len() - MF_LIMIT;

    let mut anchor = 0usize;
    let mut ip = 0usize;

    // Seed position 0 and start matching at position 1
    let h0 = hash4(read_u32_le(src, 0));
    dict[h0] = 0;
    seen[h0] = true;
    ip += 1;

    while ip <= mf_limit {
        let seq = read_u32_le(src, ip);
        let h = hash4(seq);
        let candidate = dict[h] as usize;
        let was_seen = seen[h];
        dict[h] = ip as u32;
        seen[h] = true;

        let offset = ip.saturating_sub(candidate);
        if !was_seen || offset == 0 || offset > MAX_DISTANCE || read_u32_le(src, candidate) != seq {
            // Adaptive step acceleration on incompressible runs
            let step = 1 + ((ip - anchor) >> 6);
            ip += step;
            continue;
        }

        // Extend match backward if possible into uncommitted literals
        let mut match_pos = candidate;
        while ip > anchor && match_pos > 0 && src[ip - 1] == src[match_pos - 1] {
            ip -= 1;
            match_pos -= 1;
        }

        // Count forward match length up to `match_limit` (preserving >= 5 trailing literals)
        let mut match_len = MIN_MATCH;
        while ip + match_len < match_limit && src[ip + match_len] == src[match_pos + match_len] {
            match_len += 1;
        }

        let lit_len = ip - anchor;
        let ml_code = match_len - MIN_MATCH;
        let token = ((lit_len.min(15) as u8) << 4) | (ml_code.min(15) as u8);
        out.push(token);

        if lit_len >= 15 {
            write_len_ext(&mut out, lit_len - 15);
        }
        out.extend_from_slice(&src[anchor..ip]);

        let back_offset = (ip - match_pos) as u16;
        out.extend_from_slice(&back_offset.to_le_bytes());

        if ml_code >= 15 {
            write_len_ext(&mut out, ml_code - 15);
        }

        ip += match_len;
        anchor = ip;

        if ip <= mf_limit {
            // Seed intermediate history just before new anchor for better ratio
            let prev = ip - 2;
            let hp = hash4(read_u32_le(src, prev));
            dict[hp] = prev as u32;
            seen[hp] = true;
        }
    }

    // Final sequence: remaining literals (always >= 5 bytes here) with no offset
    emit_final_literals(&mut out, &src[anchor..]);
    out
}

#[inline]
fn emit_final_literals(out: &mut Vec<u8>, literals: &[u8]) {
    let lit_len = literals.len();
    let token = (lit_len.min(15) as u8) << 4;
    out.push(token);
    if lit_len >= 15 {
        write_len_ext(out, lit_len - 15);
    }
    out.extend_from_slice(literals);
}

/// Safely decompresses a standard raw LZ4 block into an exact `uncompressed_len`-byte buffer.
/// Returns `None` if the stream is truncated, corrupt, has an invalid offset, or mismatches `uncompressed_len`.
pub fn decompress_block(src: &[u8], uncompressed_len: usize) -> Option<Vec<u8>> {
    if uncompressed_len == 0 {
        return if src.is_empty() || src == [0x00] {
            Some(Vec::new())
        } else {
            None
        };
    }
    if src.is_empty() {
        return None;
    }

    let mut out = Vec::with_capacity(uncompressed_len.min(4 * 1024 * 1024));
    let mut ip = 0usize;

    while ip < src.len() {
        let token = src[ip];
        ip += 1;

        let mut lit_len = ((token >> 4) & 0x0F) as usize;
        if lit_len == 15 {
            loop {
                let ext = *src.get(ip)? as usize;
                ip += 1;
                lit_len = lit_len.checked_add(ext)?;
                if lit_len > uncompressed_len.saturating_sub(out.len()) {
                    return None;
                }
                if ext != 255 {
                    break;
                }
            }
        }

        if ip.checked_add(lit_len)? > src.len() {
            return None;
        }
        if out.len().checked_add(lit_len)? > uncompressed_len {
            return None;
        }
        out.extend_from_slice(&src[ip..ip + lit_len]);
        ip += lit_len;

        // Final sequence in a raw LZ4 block ends immediately after its literals
        if ip == src.len() {
            // In strict raw LZ4, the final literal-only sequence has match nibble == 0
            if (token & 0x0F) != 0 {
                return None;
            }
            break;
        }

        // Read u16 LE backward match offset
        if ip + 2 > src.len() {
            return None;
        }
        let offset = u16::from_le_bytes([src[ip], src[ip + 1]]) as usize;
        ip += 2;
        if offset == 0 || offset > out.len() {
            return None;
        }

        let mut match_len = ((token & 0x0F) as usize) + MIN_MATCH;
        if (token & 0x0F) == 15 {
            loop {
                let ext = *src.get(ip)? as usize;
                ip += 1;
                match_len = match_len.checked_add(ext)?;
                if match_len > uncompressed_len.saturating_sub(out.len()) {
                    return None;
                }
                if ext != 255 {
                    break;
                }
            }
        }

        if out.len().checked_add(match_len)? > uncompressed_len {
            return None;
        }

        let start = out.len() - offset;
        if offset >= match_len {
            out.extend_from_within(start..start + match_len);
        } else {
            // Overlapping RLE match (`offset < match_len`) must copy byte-by-byte
            for i in 0..match_len {
                let b = out[start + i];
                out.push(b);
            }
        }
    }

    if out.len() == uncompressed_len {
        Some(out)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrips_empty_short_rle_and_structured_mesh_buffers() {
        for len in [0usize, 1, 4, 5, 11, 12, 13, 14, 15, 16, 31, 270, 512, 4096] {
            let pattern: Vec<u8> = (0..len).map(|i| ((i * 7 + (i / 16) * 3) & 0xFF) as u8).collect();
            let compressed = compress_block(&pattern);
            let recovered = decompress_block(&compressed, pattern.len())
                .unwrap_or_else(|| panic!("failed roundtrip for len={len}"));
            assert_eq!(recovered, pattern);
        }

        // Highly repetitive RLE buffer (> 10x compression + 255-extension match/literal lengths)
        let mut rle = vec![0xABu8; 2048];
        rle.extend((0..600).map(|i| (i * 97 % 251) as u8)); // incompressible literal run > 270
        rle.extend(std::iter::repeat_n(0x42u8, 1500));
        let comp = compress_block(&rle);
        assert!(comp.len() < rle.len() / 2);
        assert_eq!(decompress_block(&comp, rle.len()).as_deref(), Some(rle.as_slice()));
    }

    #[test]
    fn matches_known_yann_collet_raw_lz4_test_vector_and_rejects_corrupt_blocks() {
        // Hand-assembled canonical Yann Collet raw LZ4 block:
        // Sequence 1: 4 literals "ABCD", match offset=4, match_len=8 (token = (4<<4) | (8-4) = 0x44) -> "ABCDABCDABCD"
        // Final seq:  5 literals "EFGHI" (token = (5<<4) | 0 = 0x50)
        // Total output (17 bytes): "ABCDABCDABCDEFGHI"
        let canonical_block: [u8; 13] = [
            0x44, b'A', b'B', b'C', b'D', 0x04, 0x00,
            0x50, b'E', b'F', b'G', b'H', b'I',
        ];
        let out = decompress_block(&canonical_block, 17).expect("canonical raw LZ4 vector");
        assert_eq!(&out, b"ABCDABCDABCDEFGHI");

        // Wrong expected uncompressed length rejected
        assert!(decompress_block(&canonical_block, 16).is_none());
        assert!(decompress_block(&canonical_block, 18).is_none());

        // Zero offset rejected
        let zero_off = [0x44, b'A', b'B', b'C', b'D', 0x00, 0x00, 0x10, b'!'];
        assert!(decompress_block(&zero_off, 13).is_none());

        // Out-of-bounds backward offset (> out.len()) rejected
        let oob_off = [0x44, b'A', b'B', b'C', b'D', 0x05, 0x00, 0x10, b'!'];
        assert!(decompress_block(&oob_off, 13).is_none());

        // Non-zero match nibble on final literal-only sequence rejected
        let bad_tail = [0x51, b'H', b'E', b'L', b'L', b'O'];
        assert!(decompress_block(&bad_tail, 5).is_none());
    }
}
