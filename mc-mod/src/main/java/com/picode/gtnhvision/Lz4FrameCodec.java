package com.picode.gtnhvision;

import java.util.Arrays;

/**
 * Zero-dependency, pure-Java Yann Collet Raw LZ4 Block & Wire-Frame Codec.
 * Lives in the parent mod package ({@code com.picode.gtnhvision}) so {@link LanWebSocketServer}
 * writer threads and {@link WireProtocol} can compress/decompress mesh frames without crossing
 * the child-first hot-reload classloader boundary.
 *
 * <p>Cross-language wire contract (matches Swift / Rust / JS bit-for-bit):
 * <ul>
 *   <li>{@code byte 0}: {@code (byte) (msgType | 0x80)} (e.g. {@code 0x82} for {@code 0x02}, {@code 0x83} for {@code 0x03})</li>
 *   <li>{@code bytes 1..4} ({@code u32 LE}): {@code outerPayloadLen = 4 + compressedBlockLen}</li>
 *   <li>{@code bytes 5..8} ({@code u32 LE}): {@code uncompressedPayloadLen}</li>
 *   <li>{@code bytes 9..}: Standard Raw LZ4 Block (no LZ4 frame magic, header, or checksum)</li>
 * </ul>
 */
public final class Lz4FrameCodec {

    public static final int MIN_COMPRESS_PAYLOAD_BYTES = 512;
    public static final int MAX_UNCOMPRESSED_PAYLOAD_BYTES = 64 * 1024 * 1024;
    public static final byte LZ4_FRAME_FLAG = (byte) 0x80;
    public static final int CAMERA_FOCUS_MODE_LZ4_BIT = 0x04;

    private static final int MIN_MATCH = 4;
    private static final int LAST_LITERALS = 5;
    private static final int MF_LIMIT = 12;
    private static final int MAX_DISTANCE = 65535;
    private static final int HASH_LOG = 12;
    private static final int HASH_SIZE = 1 << HASH_LOG;
    private static final int SKIP_STRENGTH = 6;

    private static final ThreadLocal<int[]> THREAD_HASH_TABLE =
            ThreadLocal.withInitial(() -> new int[HASH_SIZE]);

    private Lz4FrameCodec() {}

    /** Upper bound on compressed raw LZ4 block length for {@code srcLen} input bytes. */
    public static int maxCompressedLength(int srcLen) {
        if (srcLen < 0) {
            throw new IllegalArgumentException("Negative input length: " + srcLen);
        }
        return srcLen + (srcLen / 255) + 16;
    }

    /**
     * Compresses {@code src[srcOff .. srcOff + srcLen]} into a standard Yann Collet raw LZ4 block.
     */
    public static byte[] compressRawBlock(byte[] src, int srcOff, int srcLen) {
        validateSlice(src, srcOff, srcLen);
        if (srcLen == 0) {
            return new byte[0];
        }
        int maxLen = maxCompressedLength(srcLen);
        byte[] dst = new byte[maxLen];
        int written = compressRawBlock(src, srcOff, srcLen, dst, 0, maxLen);
        if (written < 0) {
            throw new IllegalStateException("LZ4 raw block exceeded theoretical maxCompressedLength");
        }
        return written == dst.length ? dst : Arrays.copyOf(dst, written);
    }

    public static byte[] compressRawBlock(byte[] src) {
        if (src == null) {
            throw new IllegalArgumentException("Null LZ4 input");
        }
        return compressRawBlock(src, 0, src.length);
    }

    /**
     * Compresses {@code src[srcOff .. srcOff + srcLen]} into {@code dst[dstOff .. dstOff + maxDstLen]}.
     * Returns the compressed byte length, or {@code -1} if compressed output would exceed {@code maxDstLen}.
     */
    public static int compressRawBlock(
            byte[] src, int srcOff, int srcLen, byte[] dst, int dstOff, int maxDstLen) {
        validateSlice(src, srcOff, srcLen);
        if (dst == null || dstOff < 0 || maxDstLen < 0 || dstOff > dst.length - maxDstLen) {
            throw new IllegalArgumentException("Invalid LZ4 destination slice");
        }
        if (srcLen == 0) {
            return 0;
        }

        final int srcEnd = srcOff + srcLen;
        final int matchLimit = srcEnd - LAST_LITERALS;
        final int mfLimit = srcEnd - MF_LIMIT;
        final int dstEnd = dstOff + maxDstLen;
        int anchor = srcOff;
        int op = dstOff;

        if (srcLen >= MF_LIMIT + 1) {
            final int[] hashTable = THREAD_HASH_TABLE.get();
            Arrays.fill(hashTable, -1);

            int ip = srcOff;
            hashTable[hash4(src, ip)] = ip;
            ip++;

            int step = 1;
            int searchMatchNb = 1 << SKIP_STRENGTH;

            while (ip <= mfLimit) {
                int h = hash4(src, ip);
                int ref = hashTable[h];
                hashTable[h] = ip;

                if (ref >= srcOff && (ip - ref) <= MAX_DISTANCE && equals4(src, ref, ip)) {
                    while (ip > anchor && ref > srcOff && src[ip - 1] == src[ref - 1]) {
                        ip--;
                        ref--;
                    }

                    int matchStart = ip;
                    ip += MIN_MATCH;
                    int refCur = ref + MIN_MATCH;
                    while (ip < matchLimit && src[ip] == src[refCur]) {
                        ip++;
                        refCur++;
                    }

                    int litLen = matchStart - anchor;
                    int matchLenMinus4 = (ip - matchStart) - MIN_MATCH;

                    if (op >= dstEnd) return -1;
                    dst[op++] = (byte) ((Math.min(litLen, 15) << 4) | Math.min(matchLenMinus4, 15));

                    if (litLen >= 15) {
                        int rem = litLen - 15;
                        while (rem >= 255) {
                            if (op >= dstEnd) return -1;
                            dst[op++] = (byte) 255;
                            rem -= 255;
                        }
                        if (op >= dstEnd) return -1;
                        dst[op++] = (byte) rem;
                    }

                    if (op + litLen + 2 > dstEnd) return -1;
                    System.arraycopy(src, anchor, dst, op, litLen);
                    op += litLen;

                    int offset = matchStart - ref;
                    dst[op++] = (byte) (offset & 0xFF);
                    dst[op++] = (byte) ((offset >>> 8) & 0xFF);

                    if (matchLenMinus4 >= 15) {
                        int rem = matchLenMinus4 - 15;
                        while (rem >= 255) {
                            if (op >= dstEnd) return -1;
                            dst[op++] = (byte) 255;
                            rem -= 255;
                        }
                        if (op >= dstEnd) return -1;
                        dst[op++] = (byte) rem;
                    }

                    anchor = ip;
                    if (ip > mfLimit) {
                        break;
                    }
                    hashTable[hash4(src, ip - 2)] = ip - 2;
                    step = 1;
                    searchMatchNb = 1 << SKIP_STRENGTH;
                } else {
                    ip += step;
                    step = (searchMatchNb++ >>> SKIP_STRENGTH);
                }
            }
        }

        // Trailing literal-only sequence (always >= 5 literals when srcLen >= 13)
        int lastLitLen = srcEnd - anchor;
        if (op >= dstEnd) return -1;
        dst[op++] = (byte) (Math.min(lastLitLen, 15) << 4);
        if (lastLitLen >= 15) {
            int rem = lastLitLen - 15;
            while (rem >= 255) {
                if (op >= dstEnd) return -1;
                dst[op++] = (byte) 255;
                rem -= 255;
            }
            if (op >= dstEnd) return -1;
            dst[op++] = (byte) rem;
        }
        if (op + lastLitLen > dstEnd) return -1;
        System.arraycopy(src, anchor, dst, op, lastLitLen);
        op += lastLitLen;
        return op - dstOff;
    }

    /**
     * Decompresses a standard Yann Collet raw LZ4 block of exact expected size {@code uncompressedLen}
     * with strict bounds and corruption checks.
     */
    public static byte[] decompressRawBlock(byte[] src, int srcOff, int srcLen, int uncompressedLen) {
        if (uncompressedLen < 0 || uncompressedLen > MAX_UNCOMPRESSED_PAYLOAD_BYTES) {
            throw new IllegalArgumentException("Invalid LZ4 uncompressed length: " + uncompressedLen);
        }
        byte[] dst = new byte[uncompressedLen];
        decompressRawBlock(src, srcOff, srcLen, dst, 0, uncompressedLen);
        return dst;
    }

    public static byte[] decompressRawBlock(byte[] src, int uncompressedLen) {
        if (src == null) {
            throw new IllegalArgumentException("Null LZ4 compressed block");
        }
        return decompressRawBlock(src, 0, src.length, uncompressedLen);
    }

    /**
     * Decompresses {@code src[srcOff .. srcOff + srcLen]} directly into {@code dst[dstOff .. dstOff + uncompressedLen]}.
     */
    public static void decompressRawBlock(
            byte[] src, int srcOff, int srcLen, byte[] dst, int dstOff, int uncompressedLen) {
        validateSlice(src, srcOff, srcLen);
        if (uncompressedLen < 0 || uncompressedLen > MAX_UNCOMPRESSED_PAYLOAD_BYTES) {
            throw new IllegalArgumentException("Invalid LZ4 uncompressed length: " + uncompressedLen);
        }
        if (dst == null || dstOff < 0 || dstOff > dst.length - uncompressedLen) {
            throw new IllegalArgumentException("Invalid LZ4 destination slice");
        }
        if (uncompressedLen == 0) {
            if (srcLen != 0) {
                throw new IllegalArgumentException("Non-empty LZ4 block for 0-byte uncompressed output");
            }
            return;
        }
        if (srcLen == 0) {
            throw new IllegalArgumentException("Empty LZ4 block for non-zero uncompressed length");
        }

        final int srcEnd = srcOff + srcLen;
        final int dstEnd = dstOff + uncompressedLen;
        int ip = srcOff;
        int op = dstOff;

        while (ip < srcEnd) {
            int token = src[ip++] & 0xFF;

            int litLen = token >>> 4;
            if (litLen == 15) {
                int s;
                do {
                    if (ip >= srcEnd) {
                        throw new IllegalArgumentException("Truncated LZ4 extended literal length");
                    }
                    s = src[ip++] & 0xFF;
                    if (litLen > uncompressedLen - s) {
                        throw new IllegalArgumentException("LZ4 literal length overflow");
                    }
                    litLen += s;
                } while (s == 255);
            }

            if (litLen > srcEnd - ip || litLen > dstEnd - op) {
                throw new IllegalArgumentException("LZ4 literal run out of bounds");
            }
            System.arraycopy(src, ip, dst, op, litLen);
            ip += litLen;
            op += litLen;

            if (ip == srcEnd) {
                break;
            }
            if (ip + 2 > srcEnd) {
                throw new IllegalArgumentException("Truncated LZ4 match offset");
            }
            int offset = (src[ip] & 0xFF) | ((src[ip + 1] & 0xFF) << 8);
            ip += 2;
            if (offset <= 0 || offset > (op - dstOff)) {
                throw new IllegalArgumentException("Invalid LZ4 match back-offset: " + offset);
            }

            int matchLen = token & 0x0F;
            if (matchLen == 15) {
                int s;
                do {
                    if (ip >= srcEnd) {
                        throw new IllegalArgumentException("Truncated LZ4 extended match length");
                    }
                    s = src[ip++] & 0xFF;
                    if (matchLen > uncompressedLen - MIN_MATCH - s) {
                        throw new IllegalArgumentException("LZ4 match length overflow");
                    }
                    matchLen += s;
                } while (s == 255);
            }
            matchLen += MIN_MATCH;

            if (matchLen > dstEnd - op) {
                throw new IllegalArgumentException("LZ4 match overruns uncompressed buffer");
            }

            int ref = op - offset;
            if (offset >= matchLen) {
                System.arraycopy(dst, ref, dst, op, matchLen);
                op += matchLen;
            } else {
                for (int i = 0; i < matchLen; i++) {
                    dst[op++] = dst[ref + i];
                }
            }
        }

        if (op != dstEnd) {
            throw new IllegalArgumentException(
                    "LZ4 decompressed length mismatch: got " + (op - dstOff) + ", expected " + uncompressedLen);
        }
    }

    /**
     * Compresses a standard GTNH Vision binary wire frame {@code [msgType][u32 payloadLen][payload...]}
     * into {@code [msgType | 0x80][u32 (4 + compLen)][u32 rawLen][rawLz4Block...]} ONLY when
     * {@code payloadLen >= 512} and {@code 4 + compLen < payloadLen}; otherwise returns {@code rawFrame} unchanged.
     */
    public static byte[] compressWireFrame(byte[] rawFrame) {
        if (rawFrame == null || rawFrame.length < 5 + MIN_COMPRESS_PAYLOAD_BYTES) {
            return rawFrame;
        }
        byte msgType = rawFrame[0];
        if ((msgType & LZ4_FRAME_FLAG) != 0) {
            return rawFrame;
        }
        int payloadLen = readLeInt(rawFrame, 1);
        if (payloadLen < MIN_COMPRESS_PAYLOAD_BYTES || rawFrame.length != 5 + payloadLen) {
            return rawFrame;
        }

        // Must strictly beat original payload size after adding 4-byte uncompressedPayloadLen prefix:
        // 4 + compressedLen < payloadLen  <=>  compressedLen <= payloadLen - 5
        int maxWinningBlockLen = payloadLen - 5;
        byte[] out = new byte[9 + maxWinningBlockLen];
        int compressedLen = compressRawBlock(rawFrame, 5, payloadLen, out, 9, maxWinningBlockLen);
        if (compressedLen < 0 || (4 + compressedLen) >= payloadLen) {
            return rawFrame;
        }

        int outerPayloadLen = 4 + compressedLen;
        out[0] = (byte) (msgType | LZ4_FRAME_FLAG);
        writeLeInt(out, 1, outerPayloadLen);
        writeLeInt(out, 5, payloadLen);
        return (9 + compressedLen == out.length) ? out : Arrays.copyOf(out, 9 + compressedLen);
    }

    /**
     * Decompresses an LZ4 wire frame {@code [msgType | 0x80][u32 outerLen][u32 rawLen][lz4Block...]}
     * back into {@code [msgType][u32 rawLen][payload...]}. Uncompressed frames are validated and returned unchanged.
     */
    public static byte[] decompressWireFrame(byte[] frame) {
        if (frame == null || frame.length < 5) {
            throw new IllegalArgumentException("Truncated wire frame header");
        }
        int outerLen = readLeInt(frame, 1);
        if (outerLen < 0 || outerLen > frame.length - 5) {
            throw new IllegalArgumentException("Wire frame payload length out of bounds: " + outerLen);
        }
        if ((frame[0] & LZ4_FRAME_FLAG) == 0) {
            return (frame.length == 5 + outerLen) ? frame : Arrays.copyOf(frame, 5 + outerLen);
        }
        if (outerLen < 4) {
            throw new IllegalArgumentException("Compressed LZ4 wire frame missing uncompressed length header");
        }
        int uncompressedLen = readLeInt(frame, 5);
        if (uncompressedLen < 0 || uncompressedLen > MAX_UNCOMPRESSED_PAYLOAD_BYTES) {
            throw new IllegalArgumentException("Invalid LZ4 wire frame uncompressed length: " + uncompressedLen);
        }
        int compressedBlockLen = outerLen - 4;
        byte[] raw = new byte[5 + uncompressedLen];
        raw[0] = (byte) (frame[0] & 0x7F);
        writeLeInt(raw, 1, uncompressedLen);
        decompressRawBlock(frame, 9, compressedBlockLen, raw, 5, uncompressedLen);
        return raw;
    }

    private static void validateSlice(byte[] buf, int off, int len) {
        if (buf == null || off < 0 || len < 0 || off > buf.length - len) {
            throw new IllegalArgumentException("Invalid buffer slice");
        }
    }

    private static int hash4(byte[] buf, int pos) {
        int v = readLeInt(buf, pos);
        return (v * -1640531535) >>> (32 - HASH_LOG);
    }

    private static boolean equals4(byte[] buf, int a, int b) {
        return buf[a] == buf[b]
                && buf[a + 1] == buf[b + 1]
                && buf[a + 2] == buf[b + 2]
                && buf[a + 3] == buf[b + 3];
    }

    static int readLeInt(byte[] p, int off) {
        return (p[off] & 0xFF)
                | ((p[off + 1] & 0xFF) << 8)
                | ((p[off + 2] & 0xFF) << 16)
                | ((p[off + 3] & 0xFF) << 24);
    }

    static void writeLeInt(byte[] p, int off, int val) {
        p[off] = (byte) (val & 0xFF);
        p[off + 1] = (byte) ((val >>> 8) & 0xFF);
        p[off + 2] = (byte) ((val >>> 16) & 0xFF);
        p[off + 3] = (byte) ((val >>> 24) & 0xFF);
    }
}
