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
        // Quality 0 (Fast): 32 across T1-6
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(1, 0));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(2, 0));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(3, 0));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(4, 0));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(6, 0));

        // Quality 1 (Ultra): 64 on T1 (1x1 blk), 32 on T2-6
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(1, 1));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(2, 1));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(3, 1));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(4, 1));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(5, 1));
        assertEquals(32, DistantHorizonsLodEngine.resolveGridResForTest(6, 1));

        // Quality 2 (Max): full native 64x64 across ALL tiers T1-6 (zero distance degradation; FoV culling handles budget!)
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(1, 2));
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(2, 2));
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(3, 2));
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(4, 2));
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(5, 2));
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(6, 2));

        // Quality 3 (Extreme <=8x8): 64 T1, 128 T2-5, 256 T6
        assertEquals(64, DistantHorizonsLodEngine.resolveGridResForTest(1, 3));
        assertEquals(128, DistantHorizonsLodEngine.resolveGridResForTest(5, 3));
        assertEquals(256, DistantHorizonsLodEngine.resolveGridResForTest(6, 3));
    }

    @Test
    public void testRadialTileDistanceSorting() {
        // Radial distance helper ranks tiles closest to player/base center ahead of corner tiles
        long nearD2 = DistantHorizonsLodEngine.tileWorldDistSqToCenter(new int[] {0, 1, 0, 0}, 20, 20);
        long farCornerD2 = DistantHorizonsLodEngine.tileWorldDistSqToCenter(new int[] {0, 1, -2, -2}, 20, 20);
        assertTrue("Center Tier-1 tile must sort closer than (-2,-2) northwest corner", nearD2 < farCornerD2);
    }

    @Test
    public void testInnerSeamFloorQuantizationPreventsOuterTierPokeThrough() {
        // 2x1 Tier-6 grid (`cell = 64`, `yMask = ~7`, `half = 4`):
        // Cell 0 (x=0..64) touches inner cutout box [64..128) -> MUST floor-quantize 67 -> 64 (never poke up to 72!)
        // Cell 1 (x=192..256 -> simulate at gridRes=4, gx=3 -> x=192..256) far from inner box -> rounds 69 -> 72 normally
        DistantHorizonsLodEngine.ColumnBodyGrid g = new DistantHorizonsLodEngine.ColumnBodyGrid(4, false, 1, 1);
        for (int gx = 0; gx < 4; gx++) {
            g.populateColumnFromSlices(
                    gx, 1, new int[] { 0 }, new int[] { 69 }, new int[] { 0x4D633D },
                    new byte[] { 15 }, new byte[] { 15 }, new byte[] { 0 }, new byte[] { 0 }, new byte[] { 0 },
                    new boolean[] { false }, 6, 0xF0F0F0);
        }
        // Inner box at [64..128) x [0..64): gx=0 (0..64) and gx=2 (128..192) border it; gx=3 (192..256) is away from seam
        g.quantizeFarTierHeights(0, 6, 0, 4, 0, 0, 64, 64, 128, 0, 64);
        assertEquals("Seam-adjacent cell must floor-quantize 69 -> 64 so T6 never pokes above T5!", 64, g.bTopY[0]);
        assertEquals("Far interior cell away from seam still rounds-to-nearest 69 -> 72", 72, g.bTopY[3 * DistantHorizonsLodEngine.MAX_BODIES]);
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

    @Test
    public void testHighOverhangAndWideDarkCoreBfsPropagation() {
        // 5x5 grid: outer ring is open valley ground at y=64; inner 3x3 is a tall overhang [112..120] (gap=48 > old 24 cap!)
        // with completely dark underside (subSky=0 everywhere) to verify rim-seeded open-air BFS floods the entire core.
        final int res = 5;
        final int n = res * res;
        int[] topY = new int[n];
        int[] bottomY = new int[n];
        int[] subTopY = new int[n];
        byte[] subSky = new byte[n];
        boolean[] valid = new boolean[n];
        boolean[] water = new boolean[n];
        boolean[] voidOh = new boolean[n];
        boolean[] candSub = new boolean[n];
        boolean[] subValid = new boolean[n];
        boolean[] overhangGrid = new boolean[n];

        for (int gz = 0; gz < res; gz++) {
            for (int gx = 0; gx < res; gx++) {
                int i = gz * res + gx;
                valid[i] = true;
                boolean inner = (gx >= 1 && gx <= 3 && gz >= 1 && gz <= 3);
                if (inner) {
                    topY[i] = 120;
                    bottomY[i] = 112;
                    subTopY[i] = 64;
                    subSky[i] = 0; // pitch-black overhang core
                    candSub[i] = true;
                } else {
                    topY[i] = 64;
                    bottomY[i] = 0;
                }
            }
        }

        DistantHorizonsLodEngine.resolveExteriorOverhangs(
                0, res, topY, bottomY, valid, water, voidOh, subTopY, subSky, candSub, subValid, overhangGrid);

        for (int gz = 0; gz < res; gz++) {
            for (int gx = 0; gx < res; gx++) {
                int i = gz * res + gx;
                boolean inner = (gx >= 1 && gx <= 3 && gz >= 1 && gz <= 3);
                assertEquals("subValid mismatch at (" + gx + "," + gz + ")", inner, subValid[i]);
                assertEquals("overhangGrid mismatch at (" + gx + "," + gz + ")", inner, overhangGrid[i]);
                if (inner) {
                    // Skirt must clamp strictly at overhang bottomY=112, NEVER extruding solid wall down to ground y=64!
                    assertEquals(112, DistantHorizonsLodEngine.clampSkirtForOverhangForTest(
                            i, 64, topY[i], 32, bottomY, overhangGrid));
                }
            }
        }
    }

    @Test
    public void testSealedSubterraneanCaveStaysCulledEvenUnderMountain() {
        // 5x5 mountain (topY=98): inner 3x3 has a sealed subterranean cave [subTopY=20 .. bottomY=30] with subSky=0
        final int res = 5;
        final int n = res * res;
        int[] topY = new int[n];
        int[] bottomY = new int[n];
        int[] subTopY = new int[n];
        byte[] subSky = new byte[n];
        boolean[] valid = new boolean[n];
        boolean[] water = new boolean[n];
        boolean[] voidOh = new boolean[n];
        boolean[] candSub = new boolean[n];
        boolean[] subValid = new boolean[n];
        boolean[] overhangGrid = new boolean[n];

        for (int gz = 0; gz < res; gz++) {
            for (int gx = 0; gx < res; gx++) {
                int i = gz * res + gx;
                valid[i] = true;
                topY[i] = 98;
                boolean inner = (gx >= 1 && gx <= 3 && gz >= 1 && gz <= 3);
                if (inner) {
                    bottomY[i] = 30;
                    subTopY[i] = 20;
                    subSky[i] = 0;
                    candSub[i] = true;
                } else {
                    bottomY[i] = 0;
                }
            }
        }

        DistantHorizonsLodEngine.resolveExteriorOverhangs(
                0, res, topY, bottomY, valid, water, voidOh, subTopY, subSky, candSub, subValid, overhangGrid);

        for (int i = 0; i < n; i++) {
            assertFalse("Sealed underground cave must remain culled at idx=" + i, subValid[i]);
            assertFalse("Mountain roof above sealed cave must not mark overhang at idx=" + i, overhangGrid[i]);
        }
    }

    @Test
    public void testVoidFloatingIslandCrossTileOverhangBordersAndTierMinAirGap() {
        assertEquals(1, DistantHorizonsLodEngine.minAirGapForTier(1, 1));
        assertEquals(2, DistantHorizonsLodEngine.minAirGapForTier(2, 2));
        assertEquals(3, DistantHorizonsLodEngine.minAirGapForTier(3, 8));
        assertEquals(6, DistantHorizonsLodEngine.minAirGapForTier(4, 16));
        assertEquals(10, DistantHorizonsLodEngine.minAirGapForTier(6, 32));

        // 2x2 tile: cell 0 = overhang over ground (104..96 over 64), cell 1 = floating void island (104..96 over void)
        int[] topY = { 104, 104, 64, 64 };
        int[] bottomY = { 96, 96, 0, 0 };
        int[] subTopY = { 64, 0, 0, 0 };
        byte[] subSky = { 12, 0, 0, 0 };
        boolean[] valid = { true, true, true, true };
        boolean[] water = { false, false, false, false };
        boolean[] voidOh = { false, true, false, false };
        boolean[] candSub = { true, false, false, false };
        boolean[] subValid = new boolean[4];
        boolean[] overhangGrid = new boolean[4];

        DistantHorizonsLodEngine.resolveExteriorOverhangs(
                0, 2, topY, bottomY, valid, water, voidOh, subTopY, subSky, candSub, subValid, overhangGrid);

        assertTrue(subValid[0]);
        assertTrue(overhangGrid[0]);
        assertFalse(subValid[1]);
        assertTrue("Floating void island must resolve as true 3D overhang", overhangGrid[1]);
        assertEquals(96, DistantHorizonsLodEngine.clampSkirtForOverhangForTest(1, 56, 104, 48, bottomY, overhangGrid));

        int[] landOhBorder = DistantHorizonsLodEngine.sampleTileBorderOverhangForTest(
                2, topY, bottomY, subTopY, valid, subValid, overhangGrid, 0, 2);
        assertEquals(64, landOhBorder[0]);  // floor = subTopY (64)
        assertEquals(104, landOhBorder[1]); // top   = topY (104)
        assertEquals(96, landOhBorder[2]);  // bot   = bottomY (96)

        int[] voidOhBorder = DistantHorizonsLodEngine.sampleTileBorderOverhangForTest(
                2, topY, bottomY, subTopY, valid, subValid, overhangGrid, 1, 2);
        assertEquals(Integer.MIN_VALUE, voidOhBorder[0]); // void floor -> adjacent solid cliffs still drop full border skirt
        assertEquals(104, voidOhBorder[1]);               // top = 104 -> adjacent overhang suppresses seam wall
        assertEquals(96, voidOhBorder[2]);                // bot = 96
    }

    @Test
    public void testMultiBodyLowSpruceTreeTrunkAndCanopyStayHollowWithBrownWoodTrunk() {
        final int LEAF = 0x344A24;
        final int WOOD = 0x7A5C3E;
        final int GRASS = 0x4D633D;
        final int STONE = 0x7E7E7E;

        DistantHorizonsLodEngine.ColumnBodyGrid grid = new DistantHorizonsLodEngine.ColumnBodyGrid(3, true);
        for (int gz = 0; gz < 3; gz++) {
            for (int gx = 0; gx < 3; gx++) {
                int idx = gz * 3 + gx;
                if (gx == 1 && gz == 1) {
                    // Tree trunk: Leaves [72..82] sitting directly on Wood [64..72] sitting on Stone [0..64]
                    grid.populateColumnFromSlices(
                            idx, 3,
                            new int[] { 72, 64, 0 },
                            new int[] { 82, 72, 64 },
                            new int[] { LEAF, WOOD, STONE },
                            new byte[] { 15, 15, 15 },
                            new byte[] { 15, 0, 0 },
                            new byte[] { 0, 0, 0 },
                            new byte[] { 1, 2, 3 },
                            new byte[] { 1, 2, 3 },
                            new boolean[] { false, false, false },
                            1, 0xFCFCFC);
                } else if (gx == 1 && gz == 0) {
                    // Low spruce canopy: Leaves [66..78], ONLY 2-block air gap [64..66] above Grass [63..64] + Stone [0..63]
                    grid.populateColumnFromSlices(
                            idx, 3,
                            new int[] { 66, 63, 0 },
                            new int[] { 78, 64, 63 },
                            new int[] { LEAF, GRASS, STONE },
                            new byte[] { 15, 15, 15 },
                            new byte[] { 15, 11, 0 },
                            new byte[] { 0, 0, 0 },
                            new byte[] { 1, 4, 3 },
                            new byte[] { 1, 4, 3 },
                            new boolean[] { false, false, false },
                            1, 0xFCFCFC);
                } else {
                    // Open grass plain [0..64]
                    grid.populateColumnFromSlices(
                            idx, 2,
                            new int[] { 63, 0 },
                            new int[] { 64, 63 },
                            new int[] { GRASS, STONE },
                            new byte[] { 15, 15 },
                            new byte[] { 15, 0 },
                            new byte[] { 0, 0 },
                            new byte[] { 4, 3 },
                            new byte[] { 4, 3 },
                            new boolean[] { false, false },
                            1, 0xFCFCFC);
                }
            }
        }

        grid.filterBuriedCaveGaps(0, 1, 0, 1);

        // Low spruce canopy MUST remain 2 disjoint bodies (Leaves [66..78] + Ground [0..64]), NOT bridged to bottomY=0!
        int canopyIdx = 1; // (gx=1, gz=0)
        assertEquals(2, grid.bodyCount[canopyIdx]);
        assertEquals(78, grid.bTopY[canopyIdx * DistantHorizonsLodEngine.MAX_BODIES]);
        assertEquals(66, grid.bBotY[canopyIdx * DistantHorizonsLodEngine.MAX_BODIES]);
        assertTrue(grid.bExteriorBottom[canopyIdx * DistantHorizonsLodEngine.MAX_BODIES]);
        assertEquals(64, grid.bTopY[canopyIdx * DistantHorizonsLodEngine.MAX_BODIES + 1]);

        DistantHorizonsLodEngine.CompactQuadBuilder qb = new DistantHorizonsLodEngine.CompactQuadBuilder(64);
        DistantHorizonsLodEngine.meshColumnBodyGrid(grid, 1, 1, 0xFCFCFC, 0x0F, null, null, null, null, qb);

        boolean sawCanopyUndersideAt66 = false;
        boolean sawBrownWoodTrunkSide = false;
        boolean sawLeafExtrusionBelow66 = false;
        for (int q = 0; q < qb.quadCount; q++) {
            int base = q * 48;
            int flags = qb.rawBytes[base + 11] & 0x07;
            int r = qb.rawBytes[base + 6] & 0xFF;
            int g = qb.rawBytes[base + 7] & 0xFF;
            int b = qb.rawBytes[base + 8] & 0xFF;
            int rgb = (r << 16) | (g << 8) | b;
            int minY = Integer.MAX_VALUE, maxY = Integer.MIN_VALUE;
            for (int v = 0; v < 4; v++) {
                int vo = base + v * 12;
                int y = (short) ((qb.rawBytes[vo + 2] & 0xFF) | ((qb.rawBytes[vo + 3] & 0xFF) << 8));
                if (y < minY) minY = y;
                if (y > maxY) maxY = y;
            }
            if (flags == 1 && minY == 66 && maxY == 66) sawCanopyUndersideAt66 = true;
            if (flags >= 2 && flags <= 5 && rgb == WOOD && minY == 64 && maxY == 72) sawBrownWoodTrunkSide = true;
            if (flags >= 2 && flags <= 5 && rgb == LEAF && minY < 66) sawLeafExtrusionBelow66 = true;
        }
        assertTrue("Expected shaded -Y underside quad under low spruce canopy at y=66", sawCanopyUndersideAt66);
        assertTrue("Expected brown wood trunk side quad [64..72] under tree canopy", sawBrownWoodTrunkSide);
        assertFalse("Leaf canopy must NEVER extrude solid green wall below y=66 into the 2-block air gap!", sawLeafExtrusionBelow66);
    }

    @Test
    public void testTreeOnCliffOverhangPreservesBothAirGapsAndMaterialStrata() {
        final int LEAF = 0x344A24;
        final int GRASS = 0x4D633D;
        final int DIRT = 0x8A6346;
        final int STONE = 0x7E7E7E;

        DistantHorizonsLodEngine.ColumnBodyGrid grid = new DistantHorizonsLodEngine.ColumnBodyGrid(3, true);
        for (int gz = 0; gz < 3; gz++) {
            for (int gx = 0; gx < 3; gx++) {
                int idx = gz * 3 + gx;
                if (gx == 1 && gz == 1) {
                    // 3 stacked bodies: Tree Canopy [98..104] -> Cliff Overhang (Grass 89..90, Dirt 85..89, Stone 78..85) -> Valley [0..64]
                    grid.populateColumnFromSlices(
                            idx, 5,
                            new int[] { 98, 89, 85, 78, 0 },
                            new int[] { 104, 90, 89, 85, 64 },
                            new int[] { LEAF, GRASS, DIRT, STONE, GRASS },
                            new byte[] { 15, 15, 15, 15, 15 },
                            new byte[] { 15, 12, 0, 0, 10 },
                            new byte[] { 0, 0, 0, 0, 0 },
                            new byte[] { 1, 2, 3, 4, 2 },
                            new byte[] { 1, 2, 3, 4, 2 },
                            new boolean[] { false, false, false, false, false },
                            2, 0xF8F8F8);
                } else {
                    grid.populateColumnFromSlices(
                            idx, 1,
                            new int[] { 0 },
                            new int[] { 64 },
                            new int[] { GRASS },
                            new byte[] { 15 },
                            new byte[] { 15 },
                            new byte[] { 0 },
                            new byte[] { 2 },
                            new byte[] { 2 },
                            new boolean[] { false },
                            2, 0xF8F8F8);
                }
            }
        }

        grid.filterBuriedCaveGaps(0, 2, 0, 2);
        int mid = 4; // (1,1)
        assertEquals("Tree + cliff overhang + valley ground must stay 3 distinct bodies!", 3, grid.bodyCount[mid]);
        assertTrue(grid.bExteriorBottom[mid * DistantHorizonsLodEngine.MAX_BODIES]);
        assertTrue(grid.bExteriorBottom[mid * DistantHorizonsLodEngine.MAX_BODIES + 1]);

        DistantHorizonsLodEngine.CompactQuadBuilder qb = new DistantHorizonsLodEngine.CompactQuadBuilder(64);
        DistantHorizonsLodEngine.meshColumnBodyGrid(grid, 3, 2, 0xF8F8F8, 0x0C, null, null, null, null, qb);

        boolean sawLeafUnderside98 = false;
        boolean sawStoneUnderside78 = false;
        boolean sawDirtStratum = false;
        boolean sawStoneStratum = false;
        boolean sawWallInAirGap = false;
        for (int q = 0; q < qb.quadCount; q++) {
            int base = q * 48;
            int flags = qb.rawBytes[base + 11] & 0x07;
            int r = qb.rawBytes[base + 6] & 0xFF;
            int g = qb.rawBytes[base + 7] & 0xFF;
            int b = qb.rawBytes[base + 8] & 0xFF;
            int rgb = (r << 16) | (g << 8) | b;
            int minY = Integer.MAX_VALUE, maxY = Integer.MIN_VALUE;
            for (int v = 0; v < 4; v++) {
                int vo = base + v * 12;
                int y = (short) ((qb.rawBytes[vo + 2] & 0xFF) | ((qb.rawBytes[vo + 3] & 0xFF) << 8));
                if (y < minY) minY = y;
                if (y > maxY) maxY = y;
            }
            if (flags == 1 && minY == 98 && maxY == 98) sawLeafUnderside98 = true;
            if (flags == 1 && minY == 78 && maxY == 78 && rgb == STONE) sawStoneUnderside78 = true;
            if (flags >= 2 && flags <= 5) {
                if (rgb == DIRT && minY == 85 && maxY == 89) sawDirtStratum = true;
                if (rgb == STONE && minY == 78 && maxY == 85) sawStoneStratum = true;
                // Must NEVER span the air gap [64..78] under the cliff overhang OR [90..98] under the tree!
                if (minY < 78 && maxY > 64) sawWallInAirGap = true;
                if (minY < 98 && maxY > 90) sawWallInAirGap = true;
            }
        }
        assertTrue("Expected tree canopy -Y underside at y=98", sawLeafUnderside98);
        assertTrue("Expected stone cliff overhang -Y underside at y=78", sawStoneUnderside78);
        assertTrue("Expected brown dirt stratum [85..89] on cliff face", sawDirtStratum);
        assertTrue("Expected grey stone stratum [78..85] on cliff face", sawStoneStratum);
        assertFalse("Side wall must NEVER extrude across cliff overhang [64..78] or tree [90..98] air gap!", sawWallInAirGap);
    }

    @Test
    public void testBoundedCaveFilterStopsDeepMountainSubterraneanFlood() {
        // 40x1 strip: x=0 is open valley (y=64); x=1..39 is mountain (y=95) with dark cave [60..70] (sky=0)
        // Bounded 24-block reach keeps the cliff tunnel entrance hollow (x=1..25) and welds deep buried cave (x=27..39)!
        DistantHorizonsLodEngine.ColumnBodyGrid grid = new DistantHorizonsLodEngine.ColumnBodyGrid(40, false);
        for (int gx = 0; gx < 40; gx++) {
            if (gx == 0) {
                grid.populateColumnFromSlices(
                        gx, 1, new int[] { 0 }, new int[] { 64 }, new int[] { 0x4D633D },
                        new byte[] { 15 }, new byte[] { 15 }, new byte[] { 0 }, new byte[] { 0 }, new byte[] { 0 },
                        new boolean[] { false }, 1, 0xFCFCFC);
            } else {
                grid.populateColumnFromSlices(
                        gx, 2, new int[] { 70, 0 }, new int[] { 95, 60 }, new int[] { 0x7E7E7E, 0x59595B },
                        new byte[] { 15, 15 }, new byte[] { 15, 0 }, new byte[] { 0, 0 }, new byte[] { 0, 0 }, new byte[] { 0, 0 },
                        new boolean[] { false, false }, 1, 0xFCFCFC);
            }
        }
        grid.filterBuriedCaveGaps(0, 1, 0, 1);

        assertEquals("Tunnel mouth at x=1 must stay hollow", 2, grid.bodyCount[1]);
        assertEquals("Dark overhang 6 blocks inward must stay hollow", 2, grid.bodyCount[6]);
        assertEquals("Deep subterranean cave > 10 blocks inside mountain must be welded solid", 1, grid.bodyCount[15]);
    }

    @Test
    public void testDistanceScaledOverhangComplexityAcrossTiers() {
        // Tier 1 keeps full 3 bodies + 4 strata; Tier 2 caps at 2 bodies + 2 strata; Tiers 3-6 collapse to 1 body / 1 stratum
        assertEquals(3, DistantHorizonsLodEngine.maxBodiesForTier(1));
        assertEquals(2, DistantHorizonsLodEngine.maxBodiesForTier(2));
        assertEquals(1, DistantHorizonsLodEngine.maxBodiesForTier(3));
        assertEquals(1, DistantHorizonsLodEngine.maxBodiesForTier(6));

        assertEquals(4, DistantHorizonsLodEngine.maxStrataForTier(1));
        assertEquals(2, DistantHorizonsLodEngine.maxStrataForTier(2));
        assertEquals(1, DistantHorizonsLodEngine.maxStrataForTier(3));

        // Tier 2 keeps major >=4-block cliff overhang underside ceilings while skipping tiny 2-block leaf-bottom ceilings
        DistantHorizonsLodEngine.ColumnBodyGrid t2 = new DistantHorizonsLodEngine.ColumnBodyGrid(
                2, true, DistantHorizonsLodEngine.maxBodiesForTier(2), DistantHorizonsLodEngine.maxStrataForTier(2));
        // Cell 0: tiny 2-block gap (bot=66, groundTop=64) -> body kept hollow, underside ceiling skipped on T2
        t2.populateColumnFromSlices(
                0, 2, new int[] { 66, 0 }, new int[] { 72, 64 }, new int[] { 0x3A6B29, 0x4D633D },
                new byte[] { 15, 15 }, new byte[] { 15, 10 }, new byte[] { 0, 0 }, new byte[] { 0, 0 }, new byte[] { 0, 0 },
                new boolean[] { false, false }, 2, 0xF8F8F8);
        // Cell 1: major 8-block cliff gap (bot=76, groundTop=68) -> underside ceiling preserved on T2
        t2.populateColumnFromSlices(
                1, 2, new int[] { 76, 0 }, new int[] { 86, 68 }, new int[] { 0x7E7E7E, 0x4D633D },
                new byte[] { 15, 15 }, new byte[] { 15, 10 }, new byte[] { 0, 0 }, new byte[] { 0, 0 }, new byte[] { 0, 0 },
                new boolean[] { false, false }, 2, 0xF8F8F8);
        t2.filterBuriedCaveGaps(0, 2, 2, 0, 2);

        assertFalse("Tier 2 must skip tiny 2-block underside ceiling to save distant tris",
                t2.bExteriorBottom[0 * DistantHorizonsLodEngine.MAX_BODIES]);
        assertTrue("Tier 2 must preserve major >=4-block cliff overhang underside ceiling",
                t2.bExteriorBottom[1 * DistantHorizonsLodEngine.MAX_BODIES]);

        // Tier 3 collapses to single-body surface with zero strata / zero underside ceilings
        DistantHorizonsLodEngine.ColumnBodyGrid t3 = new DistantHorizonsLodEngine.ColumnBodyGrid(
                1, false, DistantHorizonsLodEngine.maxBodiesForTier(3), DistantHorizonsLodEngine.maxStrataForTier(3));
        t3.populateColumnFromSlices(
                0, 2, new int[] { 76, 0 }, new int[] { 86, 68 }, new int[] { 0x7E7E7E, 0x4D633D },
                new byte[] { 15, 15 }, new byte[] { 15, 10 }, new byte[] { 0, 0 }, new byte[] { 0, 0 }, new byte[] { 0, 0 },
                new boolean[] { false, false }, 3, 0xF0F0F0);
        t3.filterBuriedCaveGaps(0, 3, 8, 0, 3);
        assertEquals("Tier 3 must cap at 1 body", 1, t3.bodyCount[0]);
        assertFalse("Tier 3 must not emit Overworld underside ceilings", t3.bExteriorBottom[0]);
    }
}
