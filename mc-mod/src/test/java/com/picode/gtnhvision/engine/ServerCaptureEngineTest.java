package com.picode.gtnhvision.engine;

import static org.junit.Assert.*;

import com.picode.gtnhvision.WireProtocol;
import java.awt.image.BufferedImage;
import java.io.ByteArrayInputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import javax.imageio.ImageIO;
import org.junit.Test;

public class ServerCaptureEngineTest {

    @Test
    public void testBakeProceduralHelloAtlasHeaderAndCrispPixelArtTiles() throws Exception {
        byte[] frame = ServerCaptureEngine.bakeProceduralHelloAtlas("GTNH 2.9.0 Headless");
        assertNotNull(frame);

        ByteBuffer bb = ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(WireProtocol.MSG_HELLO_ATLAS, bb.get());
        int payloadLen = bb.getInt();
        assertEquals(frame.length - 5, payloadLen);
        assertEquals(WireProtocol.PROTOCOL_VERSION, bb.getInt());
        assertEquals(ServerCaptureEngine.SERVER_ATLAS_SIZE, bb.getInt());
        assertEquals(ServerCaptureEngine.SERVER_ATLAS_SIZE, bb.getInt());
        assertEquals(ServerCaptureEngine.SERVER_TILE_INNER_PX, bb.getShort() & 0xFFFF);
        assertEquals(ServerCaptureEngine.SERVER_TILES_PER_ROW, bb.getShort() & 0xFFFF);

        int nameLen = bb.getInt();
        byte[] nameBytes = new byte[nameLen];
        bb.get(nameBytes);
        assertEquals("GTNH 2.9.0 Headless", new String(nameBytes, StandardCharsets.UTF_8));

        int pngLen = bb.getInt();
        assertTrue(pngLen > 256);
        byte[] pngBytes = new byte[pngLen];
        bb.get(pngBytes);
        assertEquals(0, bb.remaining());

        BufferedImage decoded = ImageIO.read(new ByteArrayInputStream(pngBytes));
        assertNotNull(decoded);
        assertEquals(512, decoded.getWidth());
        assertEquals(512, decoded.getHeight());

        // Verify stone (tile 1) & active GT machine (tile 28) are fully opaque while water (tile 19) is translucent
        int stoneCenter = sampleTileCenterArgb(decoded, ServerCaptureEngine.TILE_STONE);
        assertEquals(0xFF, (stoneCenter >>> 24) & 0xFF);

        int gtActiveCenter = sampleTileCenterArgb(decoded, ServerCaptureEngine.TILE_GT_MACHINE_ACTIVE);
        assertEquals(0xFF, (gtActiveCenter >>> 24) & 0xFF);
        assertNotEquals(stoneCenter, gtActiveCenter);

        int waterCenter = sampleTileCenterArgb(decoded, ServerCaptureEngine.TILE_WATER);
        int waterAlpha = (waterCenter >>> 24) & 0xFF;
        assertTrue("Water tile must be translucent (0 < alpha < 255)", waterAlpha > 64 && waterAlpha < 245);
    }

    @Test
    public void testSolid3x3x3ClusterFaceCullingAndInteriorBuriedSkip() {
        short[] blockIds = new short[4096];
        long[] haloOpaque = new long[92];
        Map<Integer, Integer> profiles = new HashMap<>();
        int stoneId = 1;
        profiles.put(Integer.valueOf(stoneId), Integer.valueOf(ServerCaptureEngine.packBlockProfile(
                ServerCaptureEngine.SHAPE_FULL_CUBE,
                WireProtocol.LAYER_OPAQUE,
                ServerCaptureEngine.TILE_STONE,
                ServerCaptureEngine.TILE_STONE,
                ServerCaptureEngine.TILE_STONE,
                true, false, false)));

        // Build a solid 3x3x3 stone cube at local (4..6, 4..6, 4..6)
        for (int ly = 4; ly <= 6; ly++) {
            for (int lz = 4; lz <= 6; lz++) {
                for (int lx = 4; lx <= 6; lx++) {
                    blockIds[(ly << 8) | (lz << 4) | lx] = (short) stoneId;
                    ServerCaptureEngine.setHaloBit(haloOpaque, lx + 1, ly + 1, lz + 1);
                }
            }
        }

        ServerCaptureEngine.SubchunkSnapshot snap = new ServerCaptureEngine.SubchunkSnapshot(
                0, 0, 4, 0, 0L,
                blockIds, null, null, null, 15,
                haloOpaque, new long[92], new long[92],
                profiles, null);

        Map<Byte, ServerCaptureEngine.LayerMeshData> layers = ServerCaptureEngine.meshSnapshot(snap);
        assertEquals(1, layers.size());
        ServerCaptureEngine.LayerMeshData opaque = layers.get(Byte.valueOf(WireProtocol.LAYER_OPAQUE));
        assertNotNull(opaque);

        // 27 cubes have 27 * 6 = 162 raw faces, but ONLY the 6 * 9 = 54 outer surface faces should be emitted!
        int expectedQuads = 54;
        assertEquals(expectedQuads * 4, opaque.vertexCount);
        assertEquals(expectedQuads * 6, opaque.indexCount);

        // Verify wire encoding + LZ4 compression round-trip cleanly
        byte[] rawWire = WireProtocol.encodeNearSubchunkMesh(
                0, 0, 4, 0, WireProtocol.LAYER_OPAQUE,
                opaque.vertices, opaque.colors, opaque.vertexCount, opaque.indices, opaque.indexCount);
        byte[] compressed = Lz4BlockCodec.compressWireFrame(rawWire);
        assertEquals((byte) 0x82, compressed[0]);
        assertTrue(compressed.length < rawWire.length);
        assertArrayEquals(rawWire, Lz4BlockCodec.decompressWireFrame(compressed));
    }

    @Test
    public void testFourCornerSmoothAmbientOcclusionDarkensConcaveCorner() {
        short[] blockIds = new short[4096];
        long[] haloOpaque = new long[92];
        Map<Integer, Integer> profiles = new HashMap<>();
        profiles.put(Integer.valueOf(1), Integer.valueOf(ServerCaptureEngine.packBlockProfile(
                ServerCaptureEngine.SHAPE_FULL_CUBE,
                WireProtocol.LAYER_OPAQUE,
                ServerCaptureEngine.TILE_STONE,
                ServerCaptureEngine.TILE_STONE,
                ServerCaptureEngine.TILE_STONE,
                true, false, false)));

        // Floor block at (5, 5, 5) with two raised walls at (4, 6, 5) and (5, 6, 4) forming a concave corner at (-X, -Z) of +Y face!
        int[][] coords = { {5, 5, 5}, {4, 6, 5}, {5, 6, 4} };
        for (int[] c : coords) {
            blockIds[(c[1] << 8) | (c[2] << 4) | c[0]] = 1;
            ServerCaptureEngine.setHaloBit(haloOpaque, c[0] + 1, c[1] + 1, c[2] + 1);
        }

        ServerCaptureEngine.SubchunkSnapshot snap = new ServerCaptureEngine.SubchunkSnapshot(
                0, 0, 4, 0, 0L,
                blockIds, null, null, null, 15,
                haloOpaque, new long[92], new long[92],
                profiles, null);

        ServerCaptureEngine.LayerMeshData opaque =
                ServerCaptureEngine.meshSnapshot(snap).get(Byte.valueOf(WireProtocol.LAYER_OPAQUE));
        assertNotNull(opaque);

        // Locate the +Y top face of floor block (5, 5, 5) -> y == 6.0f, normal == (0, 1, 0), x in [5..6], z in [5..6]
        int openCornerLuma = -1;     // at (x=6, y=6, z=6) -> unoccluded (+X, +Z)
        int occludedCornerLuma = -1; // at (x=5, y=6, z=5) -> pinched between walls (-X, -Z) -> aoLevel == 0!
        for (int vi = 0; vi < opaque.vertexCount; vi++) {
            int o = vi * 8;
            float px = opaque.vertices[o];
            float py = opaque.vertices[o + 1];
            float pz = opaque.vertices[o + 2];
            float ny = opaque.vertices[o + 4];
            if (ny > 0.9f && Math.abs(py - 6.0f) < 1e-4f && px >= 4.99f && px <= 6.01f && pz >= 4.99f && pz <= 6.01f) {
                int r = opaque.colors[vi] & 0xFF;
                if (Math.abs(px - 6.0f) < 1e-4f && Math.abs(pz - 6.0f) < 1e-4f) {
                    openCornerLuma = r;
                } else if (Math.abs(px - 5.0f) < 1e-4f && Math.abs(pz - 5.0f) < 1e-4f) {
                    occludedCornerLuma = r;
                }
            }
        }
        assertTrue("Expected to find both corners on +Y floor quad", openCornerLuma > 0 && occludedCornerLuma > 0);
        assertTrue("Occluded AO corner (" + occludedCornerLuma + ") must be noticeably darker than open corner (" + openCornerLuma + ")",
                occludedCornerLuma + 40 < openCornerLuma);
    }

    @Test
    public void testModdedLayerRoutingActiveGtMachineConduitsWaterAndEndlessIds() {
        short[] blockIds = new short[4096];
        long[] haloOpaque = new long[92];
        long[] haloTrans = new long[92];
        Map<Integer, Integer> profiles = new HashMap<>();

        // Use high 16-bit EndlessIDs (> 4095, e.g. 28500..28505!)
        int gtMachineId = 28500;
        int euCableId = 28501;
        int gtPipeId = 28502;
        int ae2CableId = 28503;
        int waterId = 28504;
        int cropId = 28505;

        profiles.put(Integer.valueOf(gtMachineId), Integer.valueOf(ServerCaptureEngine.packBlockProfile(
                ServerCaptureEngine.SHAPE_FULL_CUBE, WireProtocol.LAYER_EU_POWER,
                ServerCaptureEngine.TILE_GT_CASING, ServerCaptureEngine.TILE_GT_CASING, ServerCaptureEngine.TILE_GT_CASING,
                true, false, false)));
        profiles.put(Integer.valueOf(euCableId), Integer.valueOf(ServerCaptureEngine.packBlockProfile(
                ServerCaptureEngine.SHAPE_CONDUIT_EU, WireProtocol.LAYER_EU_POWER,
                ServerCaptureEngine.TILE_EU_CABLE, ServerCaptureEngine.TILE_EU_CABLE, ServerCaptureEngine.TILE_EU_CABLE,
                false, false, false)));
        profiles.put(Integer.valueOf(gtPipeId), Integer.valueOf(ServerCaptureEngine.packBlockProfile(
                ServerCaptureEngine.SHAPE_CONDUIT_PIPE, WireProtocol.LAYER_GT_PIPE,
                ServerCaptureEngine.TILE_GT_PIPE, ServerCaptureEngine.TILE_GT_PIPE, ServerCaptureEngine.TILE_GT_PIPE,
                false, false, false)));
        profiles.put(Integer.valueOf(ae2CableId), Integer.valueOf(ServerCaptureEngine.packBlockProfile(
                ServerCaptureEngine.SHAPE_CONDUIT_AE2, WireProtocol.LAYER_AE2_NETWORK,
                ServerCaptureEngine.TILE_AE2_CABLE, ServerCaptureEngine.TILE_AE2_CABLE, ServerCaptureEngine.TILE_AE2_CABLE,
                false, false, false)));
        profiles.put(Integer.valueOf(waterId), Integer.valueOf(ServerCaptureEngine.packBlockProfile(
                ServerCaptureEngine.SHAPE_LIQUID, WireProtocol.LAYER_TRANSLUCENT,
                ServerCaptureEngine.TILE_WATER, ServerCaptureEngine.TILE_WATER, ServerCaptureEngine.TILE_WATER,
                false, true, false)));
        profiles.put(Integer.valueOf(cropId), Integer.valueOf(ServerCaptureEngine.packBlockProfile(
                ServerCaptureEngine.SHAPE_CROP_CROSS, WireProtocol.LAYER_CUTOUT,
                ServerCaptureEngine.TILE_CROP, ServerCaptureEngine.TILE_CROP, ServerCaptureEngine.TILE_CROP,
                false, false, false)));

        // Place active GT EBF at (2, 2, 2), EU cable connected -X/+X at (3, 2, 2), GT pipe at (5, 2, 2),
        // AE2 cable at (7, 2, 2), 2 adjacent water blocks at (9, 2, 2) & (10, 2, 2), and crop at (12, 2, 2)
        int idxMachine = (2 << 8) | (2 << 4) | 2;
        int idxCable = (2 << 8) | (2 << 4) | 3;
        int idxPipe = (2 << 8) | (2 << 4) | 5;
        int idxAe2 = (2 << 8) | (2 << 4) | 7;
        int idxWater1 = (2 << 8) | (2 << 4) | 9;
        int idxWater2 = (2 << 8) | (2 << 4) | 10;
        int idxCrop = (2 << 8) | (2 << 4) | 12;

        blockIds[idxMachine] = (short) gtMachineId;
        ServerCaptureEngine.setHaloBit(haloOpaque, 2 + 1, 2 + 1, 2 + 1);
        blockIds[idxCable] = (short) euCableId;
        blockIds[idxPipe] = (short) gtPipeId;
        blockIds[idxAe2] = (short) ae2CableId;
        blockIds[idxWater1] = (short) waterId;
        blockIds[idxWater2] = (short) waterId;
        ServerCaptureEngine.setHaloBit(haloTrans, 9 + 1, 2 + 1, 2 + 1);
        ServerCaptureEngine.setHaloBit(haloTrans, 10 + 1, 2 + 1, 2 + 1);
        blockIds[idxCrop] = (short) cropId;

        ServerCaptureEngine.TeVisualOverride[] overrides = new ServerCaptureEngine.TeVisualOverride[] {
            new ServerCaptureEngine.TeVisualOverride(
                    idxMachine, ServerCaptureEngine.SHAPE_FULL_CUBE, WireProtocol.LAYER_EU_POWER, 3, true, 0, 0xFFFFFF),
            new ServerCaptureEngine.TeVisualOverride(
                    idxCable, ServerCaptureEngine.SHAPE_CONDUIT_EU, WireProtocol.LAYER_EU_POWER, 3, false, 16 | 32, 0xFFFFFF),
            new ServerCaptureEngine.TeVisualOverride(
                    idxPipe, ServerCaptureEngine.SHAPE_CONDUIT_PIPE, WireProtocol.LAYER_GT_PIPE, 3, false, 1 | 2, 0xFFFFFF),
            new ServerCaptureEngine.TeVisualOverride(
                    idxAe2, ServerCaptureEngine.SHAPE_CONDUIT_AE2, WireProtocol.LAYER_AE2_NETWORK, 3, false, 4 | 8, 0xFFFFFF)
        };

        ServerCaptureEngine.SubchunkSnapshot snap = new ServerCaptureEngine.SubchunkSnapshot(
                0, -5, 4, 3, 1L,
                blockIds, null, null, null, 15,
                haloOpaque, haloTrans, new long[92],
                profiles, overrides);

        Map<Byte, ServerCaptureEngine.LayerMeshData> out = ServerCaptureEngine.meshSnapshot(snap);

        // 1. Active GT machine + EU cable (core + 2 arms = 3 boxes = 18 quads; + 6 machine quads = 24 quads on LAYER_EU_POWER)
        ServerCaptureEngine.LayerMeshData euLayer = out.get(Byte.valueOf(WireProtocol.LAYER_EU_POWER));
        assertNotNull(euLayer);
        assertEquals(24 * 6, euLayer.indexCount);

        // 2. Active GT machine emits glowing front-face highlight on LAYER_EMISSIVE!
        ServerCaptureEngine.LayerMeshData emissiveLayer = out.get(Byte.valueOf(WireProtocol.LAYER_EMISSIVE));
        assertNotNull(emissiveLayer);
        assertEquals(6, emissiveLayer.indexCount);

        // 3. GT pipe (core + 2 vertical arms = 18 quads) on LAYER_GT_PIPE
        ServerCaptureEngine.LayerMeshData pipeLayer = out.get(Byte.valueOf(WireProtocol.LAYER_GT_PIPE));
        assertNotNull(pipeLayer);
        assertEquals(18 * 6, pipeLayer.indexCount);

        // 4. AE2 cable (core + 2 Z arms = 18 quads) on LAYER_AE2_NETWORK
        ServerCaptureEngine.LayerMeshData ae2Layer = out.get(Byte.valueOf(WireProtocol.LAYER_AE2_NETWORK));
        assertNotNull(ae2Layer);
        assertEquals(18 * 6, ae2Layer.indexCount);

        // 5. Two touching water blocks cull their shared internal seam (2 * 6 - 2 = 10 quads on LAYER_TRANSLUCENT!)
        ServerCaptureEngine.LayerMeshData waterLayer = out.get(Byte.valueOf(WireProtocol.LAYER_TRANSLUCENT));
        assertNotNull(waterLayer);
        assertEquals(10 * 6, waterLayer.indexCount);

        // 6. Crop crossed plant emits 2 single-sided diagonal quads (zero coplanar VR Z-fighting) on LAYER_CUTOUT
        ServerCaptureEngine.LayerMeshData cutoutLayer = out.get(Byte.valueOf(WireProtocol.LAYER_CUTOUT));
        assertNotNull(cutoutLayer);
        assertEquals(2 * 6, cutoutLayer.indexCount);
    }

    private static int sampleTileCenterArgb(BufferedImage img, int tileId) {
        int col = tileId % ServerCaptureEngine.SERVER_TILES_PER_ROW;
        int row = tileId / ServerCaptureEngine.SERVER_TILES_PER_ROW;
        int cx = col * ServerCaptureEngine.SERVER_TILE_CELL_PX + ServerCaptureEngine.SERVER_TILE_GUTTER_PX + 16;
        int cy = row * ServerCaptureEngine.SERVER_TILE_CELL_PX + ServerCaptureEngine.SERVER_TILE_GUTTER_PX + 16;
        return img.getRGB(cx, cy);
    }
}
