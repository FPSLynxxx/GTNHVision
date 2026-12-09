package com.picode.gtnhvision.engine;

import static org.junit.Assert.*;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import org.junit.Test;

public class AtlasPackerMathTest {

    @Test
    public void testInitializeFromRawPixelsShelfAlignmentGutterExtrusionAndHelloEncode() {
        ActiveAtlasPacker packer = new ActiveAtlasPacker();
        assertFalse(packer.isInitialized());

        // Reject invalid inputs cleanly
        assertFalse(packer.initializeFromRawPixels(null, 0, 16, new int[0]));
        assertFalse(packer.initializeFromRawPixels(null, 16, 16, new int[10]));

        int[] src = new int[16 * 16];
        for (int i = 0; i < src.length; i++) src[i] = 0xFF336699;
        assertTrue(packer.initializeFromRawPixels(null, 16, 16, src));
        assertTrue(packer.isInitialized());
        // Preloads "__white__" fallback tile at slot 0
        assertEquals(1, packer.getAllocatedCount());

        // Allocate a 16x16 sprite upscaled 2x (inner 32x32 + 4px gutter each side = 40x40, 8px aligned!)
        int[] redTile = new int[16 * 16];
        for (int i = 0; i < redTile.length; i++) redTile[i] = 0xFFFF2200;
        ActiveAtlasPacker.AtlasSlot slot = packer.allocateCustomPixelsForTest(
                "test:red", redTile, 16, 16, 2, 0.25f, 0.50f, 0.0f, 0.25f, true);
        assertNotNull(slot);
        assertEquals(40, slot.cellW);
        assertEquals(40, slot.cellH);
        assertEquals(0, slot.cellW % 8);
        assertEquals(0, slot.cellH % 8);
        assertEquals(32, slot.innerW);
        assertEquals(32, slot.innerH);
        assertEquals(slot.cellX + 4, slot.innerX);
        assertEquals(slot.cellY + 4, slot.innerY);

        // Verify 4px extruded edge-clamp gutter matches edge pixel color
        assertEquals(0xFFFF2200, packer.getActivePixelForTest(slot.cellX, slot.cellY));
        assertEquals(0xFFFF2200, packer.getActivePixelForTest(slot.cellX + slot.cellW - 1, slot.cellY + slot.cellH - 1));

        // Verify remapUV maps source sub-rect cleanly into active atlas interior with V flipped for GL/RealityKit
        float[] outUV = new float[2];
        ActiveAtlasPacker.remapUV(slot, 0.25f, 0.0f, outUV);
        assertEquals(slot.dstMinU, outUV[0], 1e-6f);
        assertEquals(1.0f - slot.dstMinV, outUV[1], 1e-6f);

        ActiveAtlasPacker.remapUV(slot, 0.50f, 0.25f, outUV);
        assertEquals(slot.dstMaxU, outUV[0], 1e-6f);
        assertEquals(1.0f - slot.dstMaxV, outUV[1], 1e-6f);

        // Out-of-bounds UVs clamp safely inside [dstMin, dstMax] (zero neighbor bleed)
        ActiveAtlasPacker.remapUV(slot, -10.0f, 10.0f, outUV);
        assertEquals(slot.dstMinU, outUV[0], 1e-6f);
        assertEquals(1.0f - slot.dstMaxV, outUV[1], 1e-6f);

        // Null slot fallback clamps to [0, 1] and flips V
        ActiveAtlasPacker.remapUV(null, 1.5f, 0.2f, outUV);
        assertEquals(1.0f, outUV[0], 1e-6f);
        assertEquals(0.8f, outUV[1], 1e-6f);

        // Verify 0x0C ATLAS_TILE_PATCH drain frame
        byte[] patchFrame = packer.drainPendingPatchFrame();
        assertNotNull(patchFrame);
        ByteBuffer pb = ByteBuffer.wrap(patchFrame).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals((byte) 0x0C, pb.get());
        int payloadLen = pb.getInt();
        assertEquals(patchFrame.length - 5, payloadLen);
        assertEquals(1, pb.getShort() & 0xFFFF);
        assertEquals(slot.cellX, pb.getShort() & 0xFFFF);
        assertEquals(slot.cellY, pb.getShort() & 0xFFFF);
        assertEquals(40, pb.getShort() & 0xFFFF);
        assertEquals(40, pb.getShort() & 0xFFFF);
        int pngLen = pb.getInt();
        assertTrue(pngLen > 8);
        assertEquals((byte) 0x89, pb.get()); // PNG magic
        assertNull("Second drain should be empty", packer.drainPendingPatchFrame());

        // Verify full 0x01 HELLO_ATLAS encode clears atlasDirtyForNewClients
        byte[] hello = packer.encodeFullHelloAtlasFrame("GTNH Test");
        assertNotNull(hello);
        assertFalse(packer.isAtlasDirtyForNewClients());
        ByteBuffer hb = ByteBuffer.wrap(hello).order(ByteOrder.LITTLE_ENDIAN);
        assertEquals((byte) 0x01, hb.get());
        assertEquals(hello.length - 5, hb.getInt());
        assertEquals(2, hb.getInt());
        assertEquals(ActiveAtlasPacker.ATLAS_SIZE, hb.getInt());
        assertEquals(ActiveAtlasPacker.ATLAS_SIZE, hb.getInt());
        assertEquals(32, hb.getShort() & 0xFFFF);
        assertEquals(ActiveAtlasPacker.ATLAS_SIZE / 40, hb.getShort() & 0xFFFF);
        int nameLen = hb.getInt();
        byte[] nameBytes = new byte[nameLen];
        hb.get(nameBytes);
        assertEquals("GTNH Test", new String(nameBytes, StandardCharsets.UTF_8));

        // Reset clears all slots
        packer.reset();
        assertFalse(packer.isInitialized());
        assertEquals(0, packer.getAllocatedCount());
    }

    @Test
    public void testPatchDrainPaginationAt64AndPackCellBijection() {
        ActiveAtlasPacker packer = new ActiveAtlasPacker();
        int[] px = new int[4 * 4];
        for (int i = 0; i < px.length; i++) px[i] = 0xFF00FF00;
        assertTrue(packer.initializeFromRawPixels(null, 4, 4, px));

        // Queue 70 patches -> first drain emits 64, second emits remaining 6
        for (int i = 0; i < 70; i++) {
            packer.allocateCustomPixelsForTest("tile:" + i, px, 4, 4, 1, 0f, 1f, 0f, 1f, true);
        }
        byte[] batch1 = packer.drainPendingPatchFrame();
        assertNotNull(batch1);
        assertEquals(64, ByteBuffer.wrap(batch1).order(ByteOrder.LITTLE_ENDIAN).getShort(5) & 0xFFFF);

        byte[] batch2 = packer.drainPendingPatchFrame();
        assertNotNull(batch2);
        assertEquals(6, ByteBuffer.wrap(batch2).order(ByteOrder.LITTLE_ENDIAN).getShort(5) & 0xFFFF);
        assertNull(packer.drainPendingPatchFrame());

        // Negative & positive sprite grid keys stay distinct
        assertNotEquals(ActiveAtlasPacker.packCellForTest(-1, 0), ActiveAtlasPacker.packCellForTest(0, -1));
        assertNotEquals(ActiveAtlasPacker.packCellForTest(1, 2), ActiveAtlasPacker.packCellForTest(2, 1));
    }

    @Test
    public void testThreeBandMultiShelfPackingBoxDownsampleAndZeroRowWaste() {
        ActiveAtlasPacker packer = new ActiveAtlasPacker();
        int[] src16 = new int[16 * 16];
        java.util.Arrays.fill(src16, 0xFF888888);
        assertTrue(packer.initializeFromRawPixels(null, 16, 16, src16));

        int[] med72 = new int[72 * 72]; // 72 + 8px gutter = 80x80 cell -> Band B (y = 1280..1600)
        java.util.Arrays.fill(med72, 0xFF22AA44);

        int[] tesr256 = new int[256 * 256]; // 256x256 -> 2x box-downsampled to 128x128 -> 136x136 cell -> Band C (bottom-up from 2048!)
        for (int y = 0; y < 256; y++) {
            for (int x = 0; x < 256; x++) {
                // 2x2 checkerboard of 0xFF204060 and 0xFF6080A0 -> box average is 0xFF406080
                tesr256[y * 256 + x] = (((x + y) & 1) == 0) ? 0xFF204060 : 0xFF6080A0;
            }
        }

        java.util.List<ActiveAtlasPacker.AtlasSlot> allSlots = new java.util.ArrayList<>();

        // Interleave 1,500 standard 40x40 tiles with 24 medium 80x80 tiles and 20 large 256x256 TESR sheets!
        // Under the legacy single-shelf allocator, 20 interleaved tall TESRs wasted 20 * 224px > 4,480 vertical px (instant overflow!).
        for (int i = 0; i < 1500; i++) {
            ActiveAtlasPacker.AtlasSlot std = packer.allocateCustomPixelsForTest(
                    "std:" + i, src16, 16, 16, 2, 0f, 1f, 0f, 1f, false);
            assertNotNull(std);
            assertNotEquals("Standard 40x40 tile #" + i + " must NOT fall back to __white__!", "__white__", std.key);
            assertEquals(40, std.cellW);
            assertEquals(40, std.cellH);
            assertTrue("Standard 40x40 tiles must stay cleanly in Band A [0..1280)", std.cellY >= 0 && std.cellY + std.cellH <= 1280);
            allSlots.add(std);

            if (i % 65 == 0 && (i / 65) < 24) {
                int mIdx = i / 65;
                ActiveAtlasPacker.AtlasSlot med = packer.allocateCustomPixelsForTest(
                        "med:" + mIdx, med72, 72, 72, 1, 0f, 1f, 0f, 1f, false);
                assertNotNull(med);
                assertNotEquals("__white__", med.key);
                assertEquals(80, med.cellW);
                assertEquals(80, med.cellH);
                assertTrue("Medium 80x80 tiles must pack in Band B [1280..1600]", med.cellY >= 1280 && med.cellY + med.cellH <= 1600);
                allSlots.add(med);
            }

            if (i % 75 == 0 && (i / 75) < 20) {
                int tIdx = i / 75;
                ActiveAtlasPacker.AtlasSlot tesr = packer.allocateCustomPixelsForTest(
                        "tesr256:" + tIdx, tesr256, 256, 256, 1, 0f, 1f, 0f, 1f, false);
                assertNotNull(tesr);
                assertNotEquals("__white__", tesr.key);
                // Verify 256x256 -> 128x128 2x box-filter downsample + 4px gutter = 136x136 bottom-up Band C cell!
                assertEquals(128, tesr.innerW);
                assertEquals(128, tesr.innerH);
                assertEquals(136, tesr.cellW);
                assertEquals(136, tesr.cellH);
                if (tIdx == 0) {
                    assertEquals("First Band C TESR must allocate bottom-up at y = 2048 - 136 = 1912", 2048 - 136, tesr.cellY);
                    assertEquals(0xFF406080, packer.getActivePixelForTest(tesr.innerX + 10, tesr.innerY + 10));
                }
                assertTrue("Band C TESR must sit above Band B", tesr.cellY >= 1600 && tesr.cellY + tesr.cellH <= 2048);
                allSlots.add(tesr);
            }
        }

        // Verify ZERO pairwise overlap across all 1,544 allocated Band A + Band B + Band C rectangles
        for (int i = 0; i < allSlots.size(); i++) {
            ActiveAtlasPacker.AtlasSlot a = allSlots.get(i);
            for (int j = i + 1; j < allSlots.size(); j++) {
                ActiveAtlasPacker.AtlasSlot b = allSlots.get(j);
                boolean overlap = a.cellX < b.cellX + b.cellW
                        && a.cellX + a.cellW > b.cellX
                        && a.cellY < b.cellY + b.cellH
                        && a.cellY + a.cellH > b.cellY;
                if (overlap) {
                    fail("Detected overlapping atlas cells: " + a.key + " and " + b.key);
                }
            }
        }
    }

    @Test
    public void testFullOverflowKeyCachingAndIdleSourceAtlasTrim() {
        // 1. Initialize with a >= 4096x4096 source buffer and verify 1200-tick idle trim
        ActiveAtlasPacker packer = new ActiveAtlasPacker();
        int[] hugeSrc = new int[4096 * 4096];
        hugeSrc[0] = 0xFF112233;
        assertTrue(packer.initializeFromRawPixels(null, 4096, 4096, hugeSrc));
        assertTrue(packer.hasSourcePixelsForTest());

        // Not yet idle for 1200 ticks -> must NOT trim
        assertFalse(packer.trimSourceAtlasIfIdle(500));
        assertTrue(packer.hasSourcePixelsForTest());

        // Allocate a source UV grid tile at tick 500 -> refreshes lastSourceAllocTick to 500!
        ActiveAtlasPacker.AtlasSlot preTrimSlot = packer.ensureSlotForSourceUV(0.001f, 0.001f);
        assertNotNull(preTrimSlot);

        // Tick 1699 (1199 ticks since tick 500) -> still < 1200 idle ticks
        assertFalse(packer.trimSourceAtlasIfIdle(1699));
        assertTrue(packer.hasSourcePixelsForTest());

        // Tick 1700 (exact 1200 idle ticks) -> releases huge source buffer cleanly!
        assertTrue(packer.trimSourceAtlasIfIdle(1700));
        assertFalse(packer.hasSourcePixelsForTest());

        // Lookups after trim MUST NEVER NPE or break existing/new UV queries!
        assertSame(preTrimSlot, packer.ensureSlotForSourceUV(0.001f, 0.001f));
        ActiveAtlasPacker.AtlasSlot postTrimSlot = packer.ensureSlotForSourceUV(0.5f, 0.5f);
        assertNotNull(postTrimSlot);

        // 2. Fill remaining capacity with large 128x128 tiles until 100% full, then verify failed key is cached
        int[] big = new int[128 * 128];
        java.util.Arrays.fill(big, 0xFFABCDEF);
        String overflowKey = null;
        for (int i = 0; i < 400; i++) {
            String k = "fill128:" + i;
            ActiveAtlasPacker.AtlasSlot s = packer.allocateCustomPixelsForTest(k, big, 128, 128, 1, 0f, 1f, 0f, 1f, false);
            assertNotNull(s);
            if ("__white__".equals(s.key)) {
                overflowKey = k;
                break;
            }
        }
        assertNotNull("Expected atlas to eventually reach 100% capacity", overflowKey);
        assertTrue("Overflowed key must be cached to prevent repeated allocation attempts",
                packer.isKeyOverflowCachedForTest(overflowKey));
        int countBeforeRetry = packer.getAllocatedCount();
        ActiveAtlasPacker.AtlasSlot retry = packer.allocateCustomPixelsForTest(
                overflowKey, big, 128, 128, 1, 0f, 1f, 0f, 1f, true);
        assertEquals("__white__", retry.key);
        assertEquals(countBeforeRetry, packer.getAllocatedCount());
    }
}
