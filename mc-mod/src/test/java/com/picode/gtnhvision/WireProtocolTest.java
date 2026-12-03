package com.picode.gtnhvision;

import static org.junit.Assert.*;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import org.junit.Test;

public class WireProtocolTest {

    @Test
    public void testEncodeHelloAtlasHeaderAndPayload() {
        byte[] fakePng = new byte[] { (byte) 0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4 };
        byte[] frame = WireProtocol.encodeHelloAtlas(2048, 2048, 32, 64, "GTNH 2.9.0", fakePng);

        ByteBuffer bb = ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_HELLO_ATLAS, bb.get());
        int payloadLen = bb.getInt();
        assertEquals(frame.length - 5, payloadLen);

        assertEquals(WireProtocol.PROTOCOL_VERSION, bb.getInt());
        assertEquals(2048, bb.getInt());
        assertEquals(2048, bb.getInt());
        assertEquals((short) 32, bb.getShort());
        assertEquals((short) 64, bb.getShort());

        int nameLen = bb.getInt();
        byte[] nameBytes = new byte[nameLen];
        bb.get(nameBytes);
        assertEquals("GTNH 2.9.0", new String(nameBytes, StandardCharsets.UTF_8));

        int pngLen = bb.getInt();
        assertEquals(fakePng.length, pngLen);
        byte[] outPng = new byte[pngLen];
        bb.get(outPng);
        assertArrayEquals(fakePng, outPng);
        assertEquals(0, bb.remaining());
    }

    @Test
    public void testEncodeNearSubchunkMeshV2Vertex36Layout() {
        float[] verts = new float[] {
            1.0f, 64.0f, -2.5f, 0.0f, 1.0f, 0.0f, 0.25f, 0.5f,
            2.0f, 64.0f, -2.5f, 0.0f, 1.0f, 0.0f, 0.50f, 0.5f,
            2.0f, 64.0f, -1.5f, 0.0f, 1.0f, 0.0f, 0.50f, 0.75f
        };
        int[] colors = new int[] { 0xFF336699, 0xFFFFFFFF, 0xFF112233 };
        int[] indices = new int[] { 0, 1, 2 };

        byte[] frame = WireProtocol.encodeNearSubchunkMesh(
                -1, -15, 4, 8, WireProtocol.LAYER_CUTOUT, verts, colors, 3, indices, 3);

        ByteBuffer bb = ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_NEAR_SUBCHUNK_MESH, bb.get());
        int payloadLen = bb.getInt();
        assertEquals(25 + 3 * 36 + 3 * 4, payloadLen);
        assertEquals(5 + payloadLen, frame.length);

        assertEquals(-1, bb.getInt()); // Nether dim
        assertEquals(-15, bb.getInt());
        assertEquals(4, bb.getInt());
        assertEquals(8, bb.getInt());
        assertEquals(WireProtocol.LAYER_CUTOUT, bb.get());
        assertEquals(3, bb.getInt());
        assertEquals(3, bb.getInt());

        // Vertex 0
        assertEquals(1.0f, bb.getFloat(), 1e-6f);
        assertEquals(64.0f, bb.getFloat(), 1e-6f);
        assertEquals(-2.5f, bb.getFloat(), 1e-6f);
        assertEquals(0.0f, bb.getFloat(), 1e-6f);
        assertEquals(1.0f, bb.getFloat(), 1e-6f);
        assertEquals(0.0f, bb.getFloat(), 1e-6f);
        assertEquals(0.25f, bb.getFloat(), 1e-6f);
        assertEquals(0.5f, bb.getFloat(), 1e-6f);
        assertEquals(0xFF336699, bb.getInt());
    }

    @Test
    public void testEncodeMeshUnloadAndPlayerBeacon() {
        byte[] unload = WireProtocol.encodeMeshUnload((byte) 0, -1, 10, 4, -20);
        ByteBuffer u = ByteBuffer.wrap(unload).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_MESH_UNLOAD, u.get());
        assertEquals(17, u.getInt());
        assertEquals((byte) 0, u.get());
        assertEquals(-1, u.getInt());
        assertEquals(10, u.getInt());
        assertEquals(4, u.getInt());
        assertEquals(-20, u.getInt());

        byte[] beacon = WireProtocol.encodePlayerBeacon(1, 12.5f, 70.0f, -44.25f, 135.0f);
        ByteBuffer b = ByteBuffer.wrap(beacon).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_ENTITY_BATCH, b.get());
        assertEquals(20, b.getInt());
        assertEquals(1, b.getInt());
        assertEquals(12.5f, b.getFloat(), 1e-6f);
        assertEquals(70.0f, b.getFloat(), 1e-6f);
        assertEquals(-44.25f, b.getFloat(), 1e-6f);
        assertEquals(135.0f, b.getFloat(), 1e-6f);
    }

    @Test
    public void testEncodeTelemetryJsonHasNoAutoLscFields() {
        String json = "{\"world\":\"GTNH\",\"mode\":\"client\",\"dim\":0,\"dimName\":\"Overworld\",\"tps\":19.8,\"mspt\":12.1,\"nearSubchunks\":10,\"dhTiles\":0,\"totalTriangles\":5000,\"originX\":0,\"originY\":64,\"originZ\":0}";
        byte[] frame = WireProtocol.encodeTelemetryJson(json);
        ByteBuffer bb = ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_TELEMETRY_TICK, bb.get());
        int len = bb.getInt();
        byte[] body = new byte[len];
        bb.get(body);
        String decoded = new String(body, StandardCharsets.UTF_8);
        assertEquals(json, decoded);
        assertFalse(decoded.contains("lscStored"));
        assertFalse(decoded.contains("lscCharge"));
    }
}
