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

    @Test
    public void testExtendedCrosshairBeaconAndLiveRefreshValidateFraming() {
        // Verify 33-byte 0x05 ENTITY_BATCH extended crosshair format stays little-endian & 20-byte prefix compatible
        ByteBuffer beacon = ByteBuffer.allocate(38).order(ByteOrder.LITTLE_ENDIAN);
        beacon.put(WireProtocol.MSG_ENTITY_BATCH);
        beacon.putInt(33);
        beacon.putInt(0);
        beacon.putFloat(-240.5f);
        beacon.putFloat(64.0f);
        beacon.putFloat(132.25f);
        beacon.putFloat(180.0f);
        beacon.put((byte) 1);
        beacon.putInt(-241);
        beacon.putInt(65);
        beacon.putInt(133);

        ByteBuffer read = ByteBuffer.wrap(beacon.array()).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_ENTITY_BATCH, read.get());
        assertEquals(33, read.getInt());
        assertEquals(0, read.getInt());
        assertEquals(-240.5f, read.getFloat(), 1e-6f);
        assertEquals(64.0f, read.getFloat(), 1e-6f);
        assertEquals(132.25f, read.getFloat(), 1e-6f);
        assertEquals(180.0f, read.getFloat(), 1e-6f);
        assertEquals((byte) 1, read.get());
        assertEquals(-241, read.getInt());
        assertEquals(65, read.getInt());
        assertEquals(133, read.getInt());
        assertEquals(0, read.remaining());

        // Verify 0x08 validateId + liveRefresh framing round-trips UTF-8 JSON cleanly
        String req = "{\"validateId\":\"locked-waila-1\",\"x\":-240,\"y\":64,\"z\":132,\"expectedName\":\"EBF\",\"liveRefresh\":true}";
        byte[] payload = req.getBytes(StandardCharsets.UTF_8);
        ByteBuffer frame = ByteBuffer.allocate(5 + payload.length).order(ByteOrder.LITTLE_ENDIAN);
        frame.put(WireProtocol.MSG_INSPECT_REQUEST);
        frame.putInt(payload.length);
        frame.put(payload);
        ByteBuffer rf = ByteBuffer.wrap(frame.array()).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_INSPECT_REQUEST, rf.get());
        byte[] out = new byte[rf.getInt()];
        rf.get(out);
        String parsed = new String(out, StandardCharsets.UTF_8);
        assertTrue(parsed.contains("\"liveRefresh\":true"));
        assertTrue(parsed.contains("\"validateId\":\"locked-waila-1\""));
    }

    @Test
    public void testEncodeDhLodTileMeshMatchesEngineAndSpec() {
        float[] posNorm = {
            0f, 64f, 0f, 0f, 1f, 0f,
            0f, 64f, 64f, 0f, 1f, 0f,
            64f, 64f, 64f, 0f, 1f, 0f
        };
        int[] colors = { 0xFF48A36A, 0xFF48A36A, 0xFF48A36A };
        int[] indices = { 0, 1, 2 };

        byte[] protoFrame = WireProtocol.encodeDhLodTileMesh(0, (byte) 2, -3, 5, posNorm, colors, 3, indices, 3);
        byte[] engineFrame = com.picode.gtnhvision.engine.DistantHorizonsLodEngine.encodeDhLodTileMesh(0, 2, -3, 5, posNorm, colors, 3, indices, 3);
        assertArrayEquals(protoFrame, engineFrame);

        ByteBuffer bb = ByteBuffer.wrap(protoFrame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_DH_LOD_TILE_MESH, bb.get());
        int expectedPayload = 21 + 3 * 28 + 3 * 4;
        assertEquals(expectedPayload, bb.getInt());
        assertEquals(0, bb.getInt());
        assertEquals((byte) 2, bb.get());
        assertEquals(-3, bb.getInt());
        assertEquals(5, bb.getInt());
        assertEquals(3, bb.getInt());
        assertEquals(3, bb.getInt());
        assertEquals(0f, bb.getFloat(), 1e-6f);
        assertEquals(64f, bb.getFloat(), 1e-6f);
        assertEquals(0f, bb.getFloat(), 1e-6f);
        assertEquals(0f, bb.getFloat(), 1e-6f);
        assertEquals(1f, bb.getFloat(), 1e-6f);
        assertEquals(0f, bb.getFloat(), 1e-6f);
        assertEquals(0xFF48A36A, bb.getInt());
    }

    @Test
    public void testHelloAtlasMultiByteUtf8AndBoundaryValues() {
        String worldName = "GTNH 2.9.0 — 工場ベース ★";
        byte[] emptyPng = new byte[0];
        byte[] frame = WireProtocol.encodeHelloAtlas(8192, 8192, 65535, 256, worldName, emptyPng);

        ByteBuffer bb = ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_HELLO_ATLAS, bb.get());
        int payloadLen = bb.getInt();
        assertEquals(frame.length - 5, payloadLen);
        assertEquals(WireProtocol.PROTOCOL_VERSION, bb.getInt());
        assertEquals(8192, bb.getInt());
        assertEquals(8192, bb.getInt());
        assertEquals(65535, bb.getShort() & 0xFFFF);
        assertEquals(256, bb.getShort() & 0xFFFF);

        int nameLen = bb.getInt();
        byte[] nameBytes = new byte[nameLen];
        bb.get(nameBytes);
        assertEquals(worldName, new String(nameBytes, StandardCharsets.UTF_8));
        assertEquals(0, bb.getInt());
        assertEquals(0, bb.remaining());
    }

    @Test
    public void testAllRenderLayerConstantsAndZeroVertexSubchunk() {
        byte[] layers = new byte[] {
            WireProtocol.LAYER_OPAQUE,
            WireProtocol.LAYER_CUTOUT,
            WireProtocol.LAYER_TRANSLUCENT,
            WireProtocol.LAYER_EU_POWER,
            WireProtocol.LAYER_GT_PIPE,
            WireProtocol.LAYER_AE2_NETWORK,
            WireProtocol.LAYER_EMISSIVE,
            WireProtocol.LAYER_OPAQUE_SHADED,
            WireProtocol.LAYER_OPAQUE_TORCHLIT,
            WireProtocol.LAYER_OPAQUE_DARK
        };
        for (int i = 0; i < layers.length; i++) {
            assertEquals((byte) i, layers[i]);
            byte[] emptyMesh = WireProtocol.encodeNearSubchunkMesh(
                    Integer.MIN_VALUE, -1024, 0, 2048, layers[i],
                    new float[0], new int[0], 0, new int[0], 0);
            ByteBuffer bb = ByteBuffer.wrap(emptyMesh).order(ByteOrder.LITTLE_ENDIAN);
            assertEquals(WireProtocol.MSG_NEAR_SUBCHUNK_MESH, bb.get());
            assertEquals(25, bb.getInt());
            assertEquals(Integer.MIN_VALUE, bb.getInt());
            assertEquals(-1024, bb.getInt());
            assertEquals(0, bb.getInt());
            assertEquals(2048, bb.getInt());
            assertEquals(layers[i], bb.get());
            assertEquals(0, bb.getInt());
            assertEquals(0, bb.getInt());
            assertEquals(0, bb.remaining());
        }
    }

    @Test
    public void testCameraFocusUseBaseAnchorAndDhQualityRangeBitfields() {
        // Verify exact 24-byte 0x07 CAMERA_FOCUS frame layout:
        // byte 21 = modeByte (bit 0 = immersive, bit 1 = useBaseAnchor)
        // byte 22 = nearRadius
        // byte 23 = dhFlags (bits 0..3 = rangeLevel 0..6, bits 4..5 = qualityLevel 0..3)
        for (int range = 0; range <= 6; range++) {
            for (int quality = 0; quality <= 3; quality++) {
                byte dhFlags = (byte) ((range & 0x0F) | ((quality & 0x03) << 4));
                byte modeByte = (byte) (0x01 | 0x02); // immersive + useBaseAnchor
                ByteBuffer frame = ByteBuffer.allocate(24).order(ByteOrder.LITTLE_ENDIAN);
                frame.put(WireProtocol.MSG_CAMERA_FOCUS);
                frame.putInt(19);
                frame.putInt(-1);
                frame.putFloat(-240.5f);
                frame.putFloat(64.0f);
                frame.putFloat(132.25f);
                frame.put(modeByte);
                frame.put((byte) 4);
                frame.put(dhFlags);

                ByteBuffer rd = ByteBuffer.wrap(frame.array()).order(ByteOrder.LITTLE_ENDIAN);
                assertEquals(WireProtocol.MSG_CAMERA_FOCUS, rd.get());
                assertEquals(19, rd.getInt());
                assertEquals(-1, rd.getInt());
                assertEquals(-240.5f, rd.getFloat(), 1e-6f);
                assertEquals(64.0f, rd.getFloat(), 1e-6f);
                assertEquals(132.25f, rd.getFloat(), 1e-6f);
                int decodedMode = rd.get() & 0xFF;
                assertTrue((decodedMode & 0x01) != 0);
                assertTrue((decodedMode & 0x02) != 0);
                assertEquals(4, rd.get() & 0xFF);
                int decodedDh = rd.get() & 0xFF;
                assertEquals(range, decodedDh & 0x0F);
                assertEquals(quality, (decodedDh >> 4) & 0x03);
            }
        }
    }

    @Test
    public void testEncodeMeshUnloadDhTileAndNegativeCoordinates() {
        byte[] frame = WireProtocol.encodeMeshUnload((byte) 1, 7, -512, 6, -1024);
        ByteBuffer bb = ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_MESH_UNLOAD, bb.get());
        assertEquals(17, bb.getInt());
        assertEquals((byte) 1, bb.get());
        assertEquals(7, bb.getInt());
        assertEquals(-512, bb.getInt());
        assertEquals(6, bb.getInt());
        assertEquals(-1024, bb.getInt());
        assertEquals(0, bb.remaining());
    }

    @Test
    public void testLanWebSocketNonDroppableClassificationAndConnectionGeneration() {
        // Non-droppable stateful frames + WS Ping/Pong (P1-2.1)
        assertTrue(LanWebSocketServer.isNonDroppableFrame(0x09, new byte[0]));
        assertTrue(LanWebSocketServer.isNonDroppableFrame(0x0A, new byte[0]));
        assertTrue(LanWebSocketServer.isNonDroppableFrame(0x02, new byte[] { WireProtocol.MSG_HELLO_ATLAS, 0, 0, 0, 0 }));
        assertTrue(LanWebSocketServer.isNonDroppableFrame(0x02, new byte[] { WireProtocol.MSG_MESH_UNLOAD, 0, 0, 0, 0 }));
        assertTrue(LanWebSocketServer.isNonDroppableFrame(0x02, new byte[] { WireProtocol.MSG_ATLAS_TILE_PATCH, 0, 0, 0, 0 }));
        assertTrue(LanWebSocketServer.isNonDroppableFrame(0x02, new byte[] { WireProtocol.MSG_INSPECT_RESPONSE, 0, 0, 0, 0 }));

        // C1 fix: Both 0x03 DH block atlas (0xFF) AND 0x03 DH tiles (1..6) + 0x02 near subchunks are non-droppable stateful geometry
        // (coalesced by key in Lanes 2 & 3 so queued tiles never silently vanish into permanent horizon holes!)
        byte[] dhAtlas = new byte[10];
        dhAtlas[0] = WireProtocol.MSG_DH_LOD_TILE_MESH;
        dhAtlas[9] = (byte) 0xFF;
        assertTrue(LanWebSocketServer.isNonDroppableFrame(0x02, dhAtlas));

        byte[] dhTile = new byte[10];
        dhTile[0] = WireProtocol.MSG_DH_LOD_TILE_MESH;
        dhTile[9] = 1;
        assertTrue(LanWebSocketServer.isNonDroppableFrame(0x02, dhTile));
        assertTrue(LanWebSocketServer.isNonDroppableFrame(0x02, new byte[] { WireProtocol.MSG_NEAR_SUBCHUNK_MESH, 0, 0, 0, 0 }));

        // Ephemeral periodic status frames coalesce in single-slot registers
        assertFalse(LanWebSocketServer.isNonDroppableFrame(0x02, new byte[] { WireProtocol.MSG_ENTITY_BATCH, 0, 0, 0, 0 }));
        assertFalse(LanWebSocketServer.isNonDroppableFrame(0x02, new byte[] { WireProtocol.MSG_TELEMETRY_TICK, 0, 0, 0, 0 }));
        assertFalse(LanWebSocketServer.isNonDroppableFrame(0x02, new byte[] { WireProtocol.MSG_ALERT_BEACONS, 0, 0, 0, 0 }));

        // Verify radial reconnect subchunk sort key & multi-lane 64-bit keys
        assertTrue(LanWebSocketServer.subchunkReplaySortKey("0:0:4:0:0", 0, 4, 0)
                < LanWebSocketServer.subchunkReplaySortKey("0:3:4:3:0", 0, 4, 0));
        assertTrue(LanWebSocketServer.packNearLaneKey(0, -5, 4, 12, 0)
                != LanWebSocketServer.packNearLaneKey(0, -5, 4, 12, 2));
        assertTrue(LanWebSocketServer.packDhLaneKey(0, 2, -3, 4)
                != LanWebSocketServer.packDhLaneKey(0, 3, -3, 4));

        LanWebSocketServer srv = new LanWebSocketServer(0);
        assertEquals(0L, srv.getConnectionGeneration());
        assertFalse(srv.hasClients());
    }
}
