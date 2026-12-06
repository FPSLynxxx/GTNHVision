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
}
