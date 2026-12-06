package com.picode.gtnhvision.engine;

import static org.junit.Assert.*;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.HashSet;
import java.util.Set;
import org.junit.Test;

public class DistantHorizonsMathTest {

    @Test
    public void testResolveGridResAcrossAllFourQualityTiersAndSixLodTiers() {
        // Quality 0 (Fast): 64 for T1-2, 32 for T3-6
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(1, 0));
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(2, 0));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(3, 0));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(6, 0));

        // Quality 1 (Ultra): 64 T1, 128 T2-3, 64 T4-6
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(1, 1));
        assertEquals(128, DistantHorizonsLodEngine.resolveGridResForTest(2, 1));
        assertEquals(128, DistantHorizonsLodEngine.resolveGridResForTest(3, 1));
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(4, 1));
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(6, 1));

        // Quality 2 (Max Capped): 64 T1, 128 T2-6
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(1, 2));
        assertEquals(128, DistantHorizonsLodEngine.resolveGridResForTest(2, 2));
        assertEquals(128, DistantHorizonsLodEngine.resolveGridResForTest(6, 2));

        // Quality 3 (Extreme <=8x8): 64 T1, 128 T2-5, 256 T6
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(1, 3));
        assertEquals(128, DistantHorizonsLodEngine.resolveGridResForTest(5, 3));
        assertEquals(256, DistantHorizonsLodEngine.resolveGridResForTest(6, 3));
    }

    @Test
    public void testMaxTierForRangeLevelMapping() {
        assertEquals(2, DistantHorizonsLodEngine.maxTierForRangeLevelForTest(1));
        assertEquals(3, DistantHorizonsLodEngine.maxTierForRangeLevelForTest(2));
        assertEquals(4, DistantHorizonsLodEngine.maxTierForRangeLevelForTest(3));
        assertEquals(4, DistantHorizonsLodEngine.maxTierForRangeLevelForTest(4));
        assertEquals(5, DistantHorizonsLodEngine.maxTierForRangeLevelForTest(5));
        assertEquals(6, DistantHorizonsLodEngine.maxTierForRangeLevelForTest(6));
    }

    @Test
    public void testPackTileKeyCollisionFreeAcrossNegativeCoordsAndDims() {
        // Specifically guards against FNV-1a collisions like (-2, 0) vs (0, -2)
        long kA = DistantHorizonsLodEngine.packTileKeyForTest(0, 1, -2, 0);
        long kB = DistantHorizonsLodEngine.packTileKeyForTest(0, 1, 0, -2);
        assertNotEquals(kA, kB);

        Set<Long> seen = new HashSet<>();
        int[] dims = { -1, 0, 1, 7 };
        for (int dim : dims) {
            for (int tier = 1; tier <= 6; tier++) {
                for (int rx = -4; rx <= 4; rx++) {
                    for (int rz = -4; rz <= 4; rz++) {
                        long key = DistantHorizonsLodEngine.packTileKeyForTest(dim, tier, rx, rz);
                        assertTrue("Collision at dim=" + dim + " tier=" + tier + " rx=" + rx + " rz=" + rz, seen.add(key));
                    }
                }
            }
        }
        assertEquals(4 * 6 * 9 * 9, seen.size());
    }

    @Test
    public void testColorQuantizationBlockLightAndRgbaPacking() {
        // Tier 1 keeps full 4-bit block light; Tier 2+ drops <4 to 0 and quantizes to multiples of 4
        assertEquals(3, DistantHorizonsLodEngine.quantizeBlockLightForTest((byte) 3, 1));
        assertEquals(15, DistantHorizonsLodEngine.quantizeBlockLightForTest((byte) 15, 1));
        assertEquals(0, DistantHorizonsLodEngine.quantizeBlockLightForTest((byte) 3, 2));
        assertEquals(4, DistantHorizonsLodEngine.quantizeBlockLightForTest((byte) 6, 2));
        assertEquals(12, DistantHorizonsLodEngine.quantizeBlockLightForTest((byte) 15, 4));

        // RGB rounding mask clamps cleanly without channel overflow
        assertEquals(0xF8F8F8, DistantHorizonsLodEngine.roundRgbMaskForTest(0xFFFFFF, 0xF8F8F8));
        assertEquals(0x000000, DistantHorizonsLodEngine.roundRgbMaskForTest(0x000000, 0xF8F8F8));
        assertEquals(0x8040C0, DistantHorizonsLodEngine.roundRgbMaskForTest(0x8142BE, 0xF0F0F0));

        // packRgba stores little-endian RGBA with alpha=0xFF and clamps shade > 1.0
        int rgba = DistantHorizonsLodEngine.packRgbaForTest(0x804020, 0.5f);
        assertEquals(0x40, rgba & 0xFF);
        assertEquals(0x20, (rgba >> 8) & 0xFF);
        assertEquals(0x10, (rgba >> 16) & 0xFF);
        assertEquals(0xFF, (rgba >>> 24) & 0xFF);

        int clamped = DistantHorizonsLodEngine.packRgbaForTest(0xFFFFFF, 2.0f);
        assertEquals(0xFFFFFFFF, clamped);
    }

    @Test
    public void testCompactQuadsAndBlockAtlasBinaryFraming() {
        // 2 quads = 8 vertices * 12 bytes = 96 bytes
        byte[] verts = new byte[96];
        for (int i = 0; i < verts.length; i++) {
            verts[i] = (byte) (i & 0xFF);
        }
        byte[] frame = DistantHorizonsLodEngine.encodeDhLodCompactQuads(-1, 3, -4, 9, verts, 2);
        ByteBuffer bb = ByteBuffer.wrap(frame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(DistantHorizonsLodEngine.MSG_DH_LOD_TILE_MESH, bb.get());
        assertEquals(21 + 96, bb.getInt());
        assertEquals(-1, bb.getInt());
        assertEquals((byte) 3, bb.get());
        assertEquals(-4, bb.getInt());
        assertEquals(9, bb.getInt());
        assertEquals(8, bb.getInt());
        assertEquals(DistantHorizonsLodEngine.DH_COMPACT_QUAD_FLAG | 2, bb.getInt());
        byte[] readVerts = new byte[96];
        bb.get(readVerts);
        assertArrayEquals(verts, readVerts);
        assertEquals(0, bb.remaining());

        // Block Atlas 0xFF marker frame
        byte[] fakePng = new byte[] { (byte) 0x89, 0x50, 0x4E, 0x47, 7, 8, 9 };
        byte[] atlasFrame = DistantHorizonsLodEngine.encodeDhBlockAtlasFrame(fakePng);
        ByteBuffer ab = ByteBuffer.wrap(atlasFrame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals(DistantHorizonsLodEngine.MSG_DH_LOD_TILE_MESH, ab.get());
        assertEquals(21 + fakePng.length, ab.getInt());
        assertEquals(0, ab.getInt());
        assertEquals((byte) DistantHorizonsLodEngine.DH_ATLAS_TIER_MARKER, ab.get());
        assertEquals(256, ab.getInt());
        assertEquals(256, ab.getInt());
        assertEquals(fakePng.length, ab.getInt());
        assertEquals(0, ab.getInt());
        byte[] outPng = new byte[fakePng.length];
        ab.get(outPng);
        assertArrayEquals(fakePng, outPng);
        assertEquals(0, ab.remaining());
    }

    @Test
    public void testSkirtOverhangNeighborGroundAndBorderSampling() {
        int[] topY = { 70, 64, 62, 62 };
        int[] subTopY = { 63, 60, 0, 0 };
        int[] bottomY = { 66, 60, 50, 50 };
        boolean[] valid = { true, true, true, false };
        boolean[] subValid = { true, false, false, false };
        boolean[] water = { false, false, true, false };

        // Overhang clamps skirt at bottomY; normal column does not clamp
        assertEquals(66, DistantHorizonsLodEngine.clampSkirtForOverhangForTest(0, 50, 70, 20, bottomY, subValid));
        assertEquals(50, DistantHorizonsLodEngine.clampSkirtForOverhangForTest(1, 50, 64, 20, bottomY, subValid));

        // Land bordering water drops 1 block (62 -> 61) to seal coastal bank
        assertEquals(61, DistantHorizonsLodEngine.effectiveNeighborGroundYForTest(1, 2, topY, subTopY, valid, subValid, water, 40));
        // Water bordering missing neighbor does NOT drop a blue curtain (stays at water topY = 62)
        assertEquals(62, DistantHorizonsLodEngine.effectiveNeighborGroundYForTest(2, 3, topY, subTopY, valid, subValid, water, 40));
        // Land bordering missing neighbor drops to fallbackY
        assertEquals(40, DistantHorizonsLodEngine.effectiveNeighborGroundYForTest(1, 3, topY, subTopY, valid, subValid, water, 40));
        // Open land bordering tree overhang drops to forest floor subTopY (63)
        assertEquals(63, DistantHorizonsLodEngine.effectiveNeighborGroundYForTest(1, 0, topY, subTopY, valid, subValid, water, 40));

        // 2x2 grid border sampling (cell 0 has overhang subTopY=63, cell 3 is invalid -> MIN_VALUE)
        int[] sampled = DistantHorizonsLodEngine.sampleTileBorderForTest(2, topY, subTopY, valid, subValid, 0, 2);
        assertEquals(63, sampled[0]); // north[0] -> min(70, 63) = 63
        assertEquals(62, sampled[1]); // south[0] -> cell 2 = 62
        assertEquals(63, sampled[2]); // west[0]  -> cell 0 = 63
        assertEquals(64, sampled[3]); // east[0]  -> cell 1 = 64
    }

    @Test
    public void testSetDhConfigClampingPreservesQualityWhenDisabled() {
        DistantHorizonsLodEngine engine = new DistantHorizonsLodEngine();
        try {
            engine.setDhConfig(5, 2, null);
            assertTrue(engine.isDhEnabled());
            assertEquals(5, engine.getDhRangeLevel());
            assertEquals(2, engine.getDhQualityLevel());
            assertTrue(engine.isDhHighQuality());

            // Disabling DH (range=0) must NOT clobber cached dhQualityLevel (H2 fix)
            engine.setDhConfig(0, 0, null);
            assertFalse(engine.isDhEnabled());
            assertEquals(0, engine.getDhRangeLevel());
            assertEquals(2, engine.getDhQualityLevel());

            // Out-of-bounds range/quality clamp cleanly to [0..6] and [0..3]
            engine.setDhConfig(99, 99, null);
            assertEquals(6, engine.getDhRangeLevel());
            assertEquals(3, engine.getDhQualityLevel());

            engine.onAllClientsDisconnected();
            assertFalse(engine.isDhEnabled());
        } finally {
            engine.shutdown();
        }
    }

    @Test
    public void testWaterSkirtFaceFlagsAndPostShutdownSafety() {
        // P1-1.11: Water side skirts carry bit 0x80 for all 4 cardinal side faces (2, 3, 4, 5)
        for (int face = 2; face <= 5; face++) {
            assertEquals(face, DistantHorizonsLodEngine.encodeSkirtFaceFlags(face, false));
            assertEquals(face | 0x80, DistantHorizonsLodEngine.encodeSkirtFaceFlags(face, true));
        }

        // P1-1.5: Calls after shutdown() must never throw RejectedExecutionException
        DistantHorizonsLodEngine engine = new DistantHorizonsLodEngine();
        engine.shutdown();
        engine.setDhConfig(2, 1, null);
        engine.onDimensionChanged(null);
        engine.onAllClientsDisconnected();
        engine.replayCachedTilesToNewClients(null, 0L);
        engine.sendBlockAtlasToNewClients(null, 0L);
    }
}
