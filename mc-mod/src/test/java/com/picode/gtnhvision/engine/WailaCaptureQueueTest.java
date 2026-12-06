package com.picode.gtnhvision.engine;

import static org.junit.Assert.*;

import org.junit.Test;

public class WailaCaptureQueueTest {

    @Test
    public void testCancelPrimaryPreservesPinnedQueueAndActivePinned() {
        WailaCaptureEngine engine = new WailaCaptureEngine();
        try {
            engine.request(null, 10, 64, 20, "{}", null);
            assertTrue(engine.hasActivePrimaryForTest());
            assertTrue(engine.isTargetingBlock(10, 64, 20));

            assertTrue(engine.offerPinnedForTest(-240, 65, 132, "pin-1", false));
            assertTrue(engine.offerPinnedForTest(-241, 65, 132, "pin-2", false));
            engine.promoteNextPinnedForTest();

            assertTrue(engine.hasActivePinnedForTest());
            assertEquals(1, engine.getPinnedQueueSizeForTest());
            assertTrue(engine.isTargetingBlock(-240, 65, 132));

            // cancelPrimary() MUST clear only primary active request, leaving activePinned & pinnedQueue untouched!
            engine.cancelPrimary();
            assertFalse(engine.hasActivePrimaryForTest());
            assertFalse(engine.isTargetingBlock(10, 64, 20));
            assertTrue(engine.hasActivePinnedForTest());
            assertTrue(engine.isTargetingBlock(-240, 65, 132));
            assertEquals(1, engine.getPinnedQueueSizeForTest());

            // Full cancel() clears primary, activePinned, and pinnedQueue
            engine.cancel();
            assertFalse(engine.hasActivePrimaryForTest());
            assertFalse(engine.hasActivePinnedForTest());
            assertEquals(0, engine.getPinnedQueueSizeForTest());
            assertFalse(engine.isTargetingBlock(-240, 65, 132));
        } finally {
            engine.shutdown();
        }
    }

    @Test
    public void testPinnedQueueDeduplicatesByCacheKeyAndEnforcesCapOf32() {
        WailaCaptureEngine engine = new WailaCaptureEngine();
        try {
            // Same cacheKey in pending queue is deduplicated
            assertTrue(engine.offerPinnedForTest(1, 64, 1, "card-a", false));
            assertFalse(engine.offerPinnedForTest(1, 64, 1, "card-a", false));
            assertEquals(1, engine.getPinnedQueueSizeForTest());

            // Same cacheKey as currently activePinned is also deduplicated
            engine.promoteNextPinnedForTest();
            assertTrue(engine.hasActivePinnedForTest());
            assertEquals(0, engine.getPinnedQueueSizeForTest());
            assertFalse(engine.offerPinnedForTest(1, 64, 1, "card-a", false));

            // Null cacheKeys are allowed without dedup, capped strictly at 32 entries
            for (int i = 0; i < 32; i++) {
                assertTrue("Expected slot " + i + " to enqueue", engine.offerPinnedForTest(i, 64, 0, null, true));
            }
            assertEquals(32, engine.getPinnedQueueSizeForTest());
            assertFalse("33rd pinned request must be rejected by 32-entry cap", engine.offerPinnedForTest(99, 64, 0, "overflow", true));
        } finally {
            engine.shutdown();
        }
    }
}
