package com.picode.gtnhvision;

import static org.junit.Assert.*;

import com.picode.gtnhvision.engine.Lz4BlockCodec;
import java.io.DataInputStream;
import java.io.OutputStream;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Random;
import org.junit.Test;

public class Lz4FrameCodecTest {

    @Test
    public void testEmptyAndShortLiteralBlocksRoundTrip() {
        byte[] empty = new byte[0];
        byte[] compEmpty = Lz4FrameCodec.compressRawBlock(empty);
        assertEquals(0, compEmpty.length);
        assertArrayEquals(empty, Lz4FrameCodec.decompressRawBlock(compEmpty, 0));
        assertArrayEquals(empty, Lz4BlockCodec.decompressRawBlock(compEmpty, 0));

        // Lengths 1..32 covering < 13 MF_LIMIT, exact 15 extended-literal boundary, and 16..32
        for (int len = 1; len <= 32; len++) {
            byte[] src = new byte[len];
            for (int i = 0; i < len; i++) {
                src[i] = (byte) (i * 37 + 11);
            }
            byte[] c1 = Lz4FrameCodec.compressRawBlock(src);
            byte[] c2 = Lz4BlockCodec.compressRawBlock(src);
            assertArrayEquals(c1, c2);
            assertArrayEquals(src, Lz4FrameCodec.decompressRawBlock(c1, len));
            assertArrayEquals(src, Lz4BlockCodec.decompressRawBlock(c1, len));
        }

        // Exact 270-byte literal run (15 + 255 + 0 extended literal length boundary)
        Random rng = new Random(0x5EED1234L);
        byte[] lit270 = new byte[270];
        rng.nextBytes(lit270);
        byte[] comp270 = Lz4FrameCodec.compressRawBlock(lit270);
        assertArrayEquals(lit270, Lz4FrameCodec.decompressRawBlock(comp270, 270));
    }

    @Test
    public void testOverlappingRleAndExtendedMatchLengths() {
        // 4096 identical bytes (offset=1 overlapping RLE + multi-255 extended match length)
        byte[] rle1 = new byte[4096];
        Arrays.fill(rle1, (byte) 0x7A);
        byte[] compRle1 = Lz4FrameCodec.compressRawBlock(rle1);
        assertTrue("Expected >50x compression on 4KB RLE", compRle1.length < 64);
        assertArrayEquals(rle1, Lz4FrameCodec.decompressRawBlock(compRle1, rle1.length));

        // 4-byte repeating RGBA8 pattern (offset=4 overlapping match)
        byte[] rle4 = new byte[2048];
        for (int i = 0; i < rle4.length; i += 4) {
            rle4[i] = (byte) 0xB4;
            rle4[i + 1] = (byte) 0xB4;
            rle4[i + 2] = (byte) 0xB4;
            rle4[i + 3] = (byte) 0xFF;
        }
        byte[] compRle4 = Lz4BlockCodec.compressRawBlock(rle4);
        assertTrue(compRle4.length < 50);
        assertArrayEquals(rle4, Lz4FrameCodec.decompressRawBlock(compRle4, rle4.length));
    }

    @Test
    public void testSub512AndIncompressibleWireFramesReturnUnchanged() {
        // 1. Small frame (< 512 payload bytes) must NOT be compressed
        byte[] smallBeacon = WireProtocol.encodePlayerBeacon(0, -240.5f, 65.0f, 138.25f, 90.0f);
        assertSame(smallBeacon, Lz4FrameCodec.compressWireFrame(smallBeacon));
        assertSame(smallBeacon, Lz4BlockCodec.compressWireFrame(smallBeacon));

        // Exact 511-byte payload -> still below 512 threshold
        byte[] p511 = new byte[5 + 511];
        p511[0] = WireProtocol.MSG_NEAR_SUBCHUNK_MESH;
        ByteBuffer.wrap(p511).order(ByteOrder.LITTLE_ENDIAN).putInt(1, 511);
        assertSame(p511, Lz4FrameCodec.compressWireFrame(p511));

        // 2. High-entropy incompressible 2048-byte payload -> 4 + compLen >= payloadLen -> returns rawFrame unchanged!
        Random rng = new Random(0xCAFEBABEL);
        byte[] randomPayload = new byte[2048];
        rng.nextBytes(randomPayload);
        ByteBuffer raw = ByteBuffer.allocate(5 + randomPayload.length).order(ByteOrder.LITTLE_ENDIAN);
        raw.put(WireProtocol.MSG_NEAR_SUBCHUNK_MESH);
        raw.putInt(randomPayload.length);
        raw.put(randomPayload);
        byte[] rawArr = raw.array();

        byte[] maybeComp = Lz4FrameCodec.compressWireFrame(rawArr);
        assertSame("Incompressible frame must return original byte[] unchanged", rawArr, maybeComp);
        assertArrayEquals(rawArr, Lz4FrameCodec.decompressWireFrame(maybeComp));
    }

    @Test
    public void testVertex36AndCompactQuadWireFrameExactHeaderLayoutAndRoundTrip() {
        // Realistic 64-quad (256 vertices, 384 indices) 0x02 NEAR_SUBCHUNK_MESH Vertex36 frame
        int quadCount = 64;
        int vertCount = quadCount * 4;
        int idxCount = quadCount * 6;
        float[] verts = new float[vertCount * 8];
        int[] colors = new int[vertCount];
        int[] indices = new int[idxCount];
        for (int q = 0; q < quadCount; q++) {
            float x = (q & 7);
            float z = (q >>> 3);
            for (int corner = 0; corner < 4; corner++) {
                int vi = q * 4 + corner;
                int o = vi * 8;
                verts[o] = x + ((corner == 1 || corner == 2) ? 1f : 0f);
                verts[o + 1] = 64.0f;
                verts[o + 2] = z + ((corner >= 2) ? 1f : 0f);
                verts[o + 3] = 0.0f;
                verts[o + 4] = 1.0f;
                verts[o + 5] = 0.0f;
                verts[o + 6] = (corner == 1 || corner == 2) ? 0.03125f : 0.0078125f;
                verts[o + 7] = (corner >= 2) ? 0.9921875f : 0.96875f;
                colors[vi] = 0xFFD8D8D8;
            }
            int ii = q * 6;
            int b = q * 4;
            indices[ii] = b;
            indices[ii + 1] = b + 1;
            indices[ii + 2] = b + 2;
            indices[ii + 3] = b;
            indices[ii + 4] = b + 2;
            indices[ii + 5] = b + 3;
        }

        byte[] raw02 = WireProtocol.encodeNearSubchunkMesh(
                0, -16, 4, 8, WireProtocol.LAYER_OPAQUE, verts, colors, vertCount, indices, idxCount);
        int raw02PayloadLen = raw02.length - 5;
        assertTrue(raw02PayloadLen > 10_000);

        byte[] comp02 = WireProtocol.compressWireFrame(raw02);
        assertNotSame(raw02, comp02);
        assertTrue("Expected dramatic LZ4 savings on Vertex36 mesh", comp02.length < raw02.length / 2);

        // Verify exact cross-language header layout: [0x82][u32 outerLen = 4 + blockLen][u32 rawPayloadLen][rawLz4Block]
        ByteBuffer hdr = ByteBuffer.wrap(comp02).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals((byte) 0x82, hdr.get(0));
        int outerLen = hdr.getInt(1);
        int uncompressedLen = hdr.getInt(5);
        assertEquals(comp02.length - 5, outerLen);
        assertEquals(raw02PayloadLen, uncompressedLen);

        // Verify raw block at bytes 9.. decodes directly to raw02[5..]
        byte[] rawPayloadOnly = Lz4FrameCodec.decompressRawBlock(comp02, 9, outerLen - 4, uncompressedLen);
        assertArrayEquals(Arrays.copyOfRange(raw02, 5, raw02.length), rawPayloadOnly);

        // Verify full wire-frame round-trip across both parent & engine codecs
        assertArrayEquals(raw02, WireProtocol.decompressWireFrame(comp02));
        assertArrayEquals(raw02, Lz4BlockCodec.decompressWireFrame(comp02));
        // Compressing an already-compressed 0x82 frame is a safe idempotent no-op
        assertSame(comp02, Lz4FrameCodec.compressWireFrame(comp02));

        // Also verify 0x03 DH CompactQuad stream -> 0x83
        int dhQuads = 128;
        ByteBuffer dhRaw = ByteBuffer.allocate(5 + 21 + dhQuads * 4 * 12).order(ByteOrder.LITTLE_ENDIAN);
        dhRaw.put(WireProtocol.MSG_DH_LOD_TILE_MESH);
        dhRaw.putInt(21 + dhQuads * 4 * 12);
        dhRaw.putInt(0);
        dhRaw.put((byte) 2);
        dhRaw.putInt(-3);
        dhRaw.putInt(5);
        dhRaw.putInt(dhQuads * 4);
        dhRaw.putInt(0x80000000 | dhQuads);
        for (int i = 0; i < dhQuads * 4; i++) {
            dhRaw.putShort((short) ((i & 31) * 4));
            dhRaw.putShort((short) 68);
            dhRaw.putShort((short) ((i >>> 5) * 4));
            dhRaw.put((byte) 0x4A);
            dhRaw.put((byte) 0x8C);
            dhRaw.put((byte) 0x3E);
            dhRaw.put((byte) 0xF0);
            dhRaw.put((byte) 12);
            dhRaw.put((byte) 1);
        }
        byte[] raw03 = dhRaw.array();
        byte[] comp03 = Lz4BlockCodec.compressWireFrame(raw03);
        assertEquals((byte) 0x83, comp03[0]);
        assertTrue(comp03.length < raw03.length / 2);
        assertArrayEquals(raw03, Lz4FrameCodec.decompressWireFrame(comp03));
    }

    @Test
    public void testCorruptionAndBoundsRejection() {
        // 1. Truncated wire headers
        assertThrows(IllegalArgumentException.class, () -> Lz4FrameCodec.decompressWireFrame(null));
        assertThrows(IllegalArgumentException.class, () -> Lz4FrameCodec.decompressWireFrame(new byte[] { (byte) 0x82, 1, 0 }));

        // 2. Compressed frame claiming outerLen < 4 (missing uncompressedPayloadLen)
        byte[] shortOuter = new byte[] { (byte) 0x82, 2, 0, 0, 0, 1, 2 };
        assertThrows(IllegalArgumentException.class, () -> Lz4FrameCodec.decompressWireFrame(shortOuter));

        // 3. Outer length exceeds buffer
        byte[] badOuter = new byte[] { (byte) 0x82, 50, 0, 0, 0, 10, 0, 0, 0 };
        assertThrows(IllegalArgumentException.class, () -> Lz4FrameCodec.decompressWireFrame(badOuter));

        // 4. Zero back-offset (offset == 0 is illegal in LZ4)
        byte[] zeroOffsetBlock = new byte[] {
            0x40, 'A', 'B', 'C', 'D', 0x00, 0x00 // 4 literals + match with illegal offset 0
        };
        assertThrows(IllegalArgumentException.class, () -> Lz4FrameCodec.decompressRawBlock(zeroOffsetBlock, 8));

        // 5. Out-of-bounds back-offset (offset > current output cursor)
        byte[] hugeOffsetBlock = new byte[] {
            0x20, 'A', 'B', 0x10, 0x00 // only 2 bytes written, claims back-offset 16!
        };
        assertThrows(IllegalArgumentException.class, () -> Lz4FrameCodec.decompressRawBlock(hugeOffsetBlock, 6));

        // 6. Match overruns declared uncompressedLen
        byte[] overrunBlock = new byte[] {
            0x4F, 'A', 'B', 'C', 'D', 0x04, 0x00, 0x10 // 4 literals + match length (15 + 4 + 16 = 35) > expected 10!
        };
        assertThrows(IllegalArgumentException.class, () -> Lz4FrameCodec.decompressRawBlock(overrunBlock, 10));

        // 7. Decompressed output shorter than declared uncompressedLen
        byte[] underflowBlock = new byte[] { 0x30, 'X', 'Y', 'Z' };
        assertThrows(IllegalArgumentException.class, () -> Lz4FrameCodec.decompressRawBlock(underflowBlock, 10));
    }

    @Test
    public void testLiveWebSocketPerSessionLz4AndMultiClientMaxDhIsolation() throws Exception {
        LanWebSocketServer server = new LanWebSocketServer(0);
        server.start();
        try {
            int port = -1;
            for (int i = 0; i < 40 && port <= 0; i++) {
                port = server.getBoundPort();
                if (port <= 0) Thread.sleep(25L);
            }
            assertTrue("Expected bound ephemeral port", port > 0);

            try (MiniWsClient avp = MiniWsClient.connect(port);
                    MiniWsClient preview = MiniWsClient.connect(port)) {
                // Wait briefly for both sessions to register
                for (int i = 0; i < 40 && !server.hasClients(); i++) {
                    Thread.sleep(20L);
                }

                // Client 1 (AVP in 1:1 Immersive): supportsLz4=true (0x04), immersive=true (0x01), dhRange=4, dhQuality=2
                avp.sendBinary(buildCameraFocusFrame(0, -240f, 65f, 138f, 0x01 | 0x04, 4, (2 << 4) | 4));
                // Client 2 (preview.html in Tabletop): supportsLz4=false (0x00), immersive=false, dhRange=0, dhQuality=0
                preview.sendBinary(buildCameraFocusFrame(0, -240f, 65f, 138f, 0x00, 3, 0));

                // Poll until server processes both 0x07 frames
                for (int i = 0; i < 50 && server.getMaxClientDhRange() != 4; i++) {
                    Thread.sleep(20L);
                }
                assertEquals("Tabletop client must NEVER wipe AVP 1:1 DH range!", 4, server.getMaxClientDhRange());
                assertEquals("AVP DH quality must stay 2", 2, server.getMaxClientDhQuality());

                // Broadcast a compressible >= 517-byte 0x02 subchunk mesh
                int vCount = 32;
                float[] verts = new float[vCount * 8];
                int[] cols = new int[vCount];
                int[] idxs = new int[48];
                Arrays.fill(cols, 0xFFC0C0C0);
                for (int i = 0; i < vCount; i++) {
                    verts[i * 8 + 4] = 1.0f;
                }
                byte[] meshFrame = WireProtocol.encodeNearSubchunkMesh(
                        0, 1, 4, 2, WireProtocol.LAYER_OPAQUE, verts, cols, vCount, idxs, idxs.length);
                assertTrue(meshFrame.length >= 517);
                server.broadcast(meshFrame);

                byte[] avpRecv = avp.readNextBinaryFrame();
                byte[] previewRecv = preview.readNextBinaryFrame();

                assertEquals("LZ4-capable AVP session must receive 0x82 compressed mesh", (byte) 0x82, avpRecv[0]);
                assertTrue(avpRecv.length < meshFrame.length);
                assertArrayEquals(meshFrame, Lz4FrameCodec.decompressWireFrame(avpRecv));

                assertEquals("Legacy session without 0x04 flag must receive raw 0x02 mesh", (byte) 0x02, previewRecv[0]);
                assertArrayEquals(meshFrame, previewRecv);
            }
        } finally {
            server.stop();
        }
    }

    private static byte[] buildCameraFocusFrame(
            int dim, float x, float y, float z, int mode, int nearRadius, int dhFlags) {
        ByteBuffer bb = ByteBuffer.allocate(24).order(ByteOrder.LITTLE_ENDIAN);
        bb.put(WireProtocol.MSG_CAMERA_FOCUS);
        bb.putInt(19);
        bb.putInt(dim);
        bb.putFloat(x);
        bb.putFloat(y);
        bb.putFloat(z);
        bb.put((byte) mode);
        bb.put((byte) nearRadius);
        bb.put((byte) dhFlags);
        return bb.array();
    }

    private static void assertThrows(Class<? extends Throwable> expected, Runnable action) {
        try {
            action.run();
        } catch (Throwable t) {
            if (expected.isInstance(t)) {
                return;
            }
            throw new AssertionError("Expected " + expected.getName() + " but got " + t, t);
        }
        fail("Expected " + expected.getName() + " to be thrown");
    }

    /** Minimal RFC 6455 loopback client for testing LanWebSocketServer sessions directly in JUnit. */
    private static final class MiniWsClient implements AutoCloseable {
        private final Socket sock;
        private final DataInputStream in;
        private final OutputStream out;

        private MiniWsClient(Socket sock, DataInputStream in, OutputStream out) {
            this.sock = sock;
            this.in = in;
            this.out = out;
        }

        static MiniWsClient connect(int port) throws Exception {
            Socket s = new Socket("127.0.0.1", port);
            s.setSoTimeout(4000);
            s.setTcpNoDelay(true);
            OutputStream os = s.getOutputStream();
            DataInputStream is = new DataInputStream(s.getInputStream());
            String req = "GET /ws HTTP/1.1\r\n"
                    + "Host: 127.0.0.1:" + port + "\r\n"
                    + "Upgrade: websocket\r\n"
                    + "Connection: Upgrade\r\n"
                    + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
                    + "Sec-WebSocket-Version: 13\r\n\r\n";
            os.write(req.getBytes(StandardCharsets.US_ASCII));
            os.flush();
            // Drain HTTP 101 response headers until blank line
            int state = 0;
            while (state < 4) {
                int c = is.read();
                if (c < 0) throw new IllegalStateException("Premature EOF during WS handshake");
                if ((state == 0 || state == 2) && c == '\r') state++;
                else if ((state == 1 || state == 3) && c == '\n') state++;
                else state = 0;
            }
            return new MiniWsClient(s, is, os);
        }

        void sendBinary(byte[] payload) throws Exception {
            byte[] mask = new byte[] { 0x12, 0x34, 0x56, 0x78 };
            out.write(0x82); // FIN + binary
            if (payload.length < 126) {
                out.write(0x80 | payload.length);
            } else {
                out.write(0x80 | 126);
                out.write((payload.length >>> 8) & 0xFF);
                out.write(payload.length & 0xFF);
            }
            out.write(mask);
            byte[] masked = new byte[payload.length];
            for (int i = 0; i < payload.length; i++) {
                masked[i] = (byte) (payload[i] ^ mask[i & 3]);
            }
            out.write(masked);
            out.flush();
        }

        byte[] readNextBinaryFrame() throws Exception {
            while (true) {
                int b0 = in.readUnsignedByte();
                int b1 = in.readUnsignedByte();
                int opcode = b0 & 0x0F;
                int len = b1 & 0x7F;
                if (len == 126) {
                    len = in.readUnsignedShort();
                } else if (len == 127) {
                    len = (int) in.readLong();
                }
                byte[] body = new byte[len];
                in.readFully(body);
                if (opcode == 0x02) {
                    return body;
                }
            }
        }

        @Override
        public void close() {
            try { sock.close(); } catch (Exception ignored) {}
        }
    }

    @Test
    public void testCrossLanguageGoldenV2FramesAndRustLz4Interop() throws Exception {
        java.nio.file.Path goldenPath = java.nio.file.Paths.get("..", "protocol", "golden-v2-frames.json");
        assertTrue("Expected canonical ../protocol/golden-v2-frames.json fixture", java.nio.file.Files.exists(goldenPath));
        String json = new String(java.nio.file.Files.readAllBytes(goldenPath), StandardCharsets.UTF_8);
        java.util.regex.Matcher m = java.util.regex.Pattern
                .compile("\"lz4CompressedNearSubchunk\"\\s*:\\s*\"([0-9a-fA-F]+)\"")
                .matcher(json);
        assertTrue("Expected lz4CompressedNearSubchunk hex in golden-v2-frames.json", m.find());
        String hex = m.group(1);
        byte[] rustLz4Frame = new byte[hex.length() / 2];
        for (int i = 0; i < rustLz4Frame.length; i++) {
            rustLz4Frame[i] = (byte) Integer.parseInt(hex.substring(i * 2, i * 2 + 2), 16);
        }
        assertEquals((byte) 0x82, rustLz4Frame[0]);

        // Both parent Lz4FrameCodec and hot-reloadable engine.Lz4BlockCodec MUST decode Rust's LZ4 frame bit-for-bit!
        byte[] unpacked1 = Lz4FrameCodec.decompressWireFrame(rustLz4Frame);
        byte[] unpacked2 = Lz4BlockCodec.decompressWireFrame(rustLz4Frame);
        assertArrayEquals(unpacked1, unpacked2);
        assertEquals(WireProtocol.MSG_NEAR_SUBCHUNK_MESH, unpacked1[0]);
        ByteBuffer bb = ByteBuffer.wrap(unpacked1).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(697, bb.getInt(1));
        assertEquals(0, bb.getInt(5));   // dim
        assertEquals(1, bb.getInt(9));   // cx
        assertEquals(5, bb.getInt(13));  // cy
        assertEquals(-3, bb.getInt(17)); // cz
        assertEquals((byte) 0, unpacked1[21]); // layer 0
        assertEquals(16, bb.getInt(22)); // vertexCount
        assertEquals(24, bb.getInt(26)); // indexCount
    }
}
