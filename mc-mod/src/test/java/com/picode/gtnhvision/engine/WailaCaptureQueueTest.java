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

    @Test
    public void testInvalidatePinnedHashAndLruCapAt256() {
        WailaCaptureEngine engine = new WailaCaptureEngine();
        try {
            engine.putPinnedHashForTest("card-1", 12345);
            engine.putPinnedHashForTest("card-2", 67890);
            assertTrue(engine.hasPinnedHashForTest("card-1"));
            assertTrue(engine.hasPinnedHashForTest("card-2"));

            // invalidatePinnedHash removes only the requested card (P1-1.1)
            engine.invalidatePinnedHash("card-1");
            assertFalse(engine.hasPinnedHashForTest("card-1"));
            assertTrue(engine.hasPinnedHashForTest("card-2"));

            // LRU map caps strictly at 256 entries, evicting oldest entries
            for (int i = 0; i < 300; i++) {
                engine.putPinnedHashForTest("lru-" + i, i);
            }
            assertEquals(256, engine.getPinnedHashCountForTest());
            assertFalse("Oldest entry should have been evicted by 256-entry LRU cap", engine.hasPinnedHashForTest("lru-0"));
            assertTrue("Newest entry should remain cached", engine.hasPinnedHashForTest("lru-299"));
        } finally {
            engine.shutdown();
        }
    }
}
