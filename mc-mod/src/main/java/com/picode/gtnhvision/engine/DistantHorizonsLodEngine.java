package com.picode.gtnhvision.engine;

import com.picode.gtnhvision.GTNHVisionMod;
import com.picode.gtnhvision.LanWebSocketServer;
import java.awt.Color;
import java.awt.image.BufferedImage;
import java.io.ByteArrayOutputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletionService;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorCompletionService;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import javax.imageio.ImageIO;
import net.minecraft.world.World;

/**
 * Phase 3 Distant Horizons (DH) Multi-Ring Regional LOD Engine:
 * - Zero compile-time dependency on Distant Horizons (pure cached Java reflection on `DhApi.Delayed`)
 * - Zero OpenGL/LWJGL calls & zero tick-thread blocking (coordinator + 4-thread parallel background pool)
 * - Persistent in-memory tile frame cache (`cachedTileFrames`) so reconnecting or toggling Immersive replays
 *   the entire 3-ring horizon in < 30 ms without re-querying Distant Horizons!
 * - Enforces strict Near-Chunk Occupancy Bitmask & inner-ring seam culling so Tier 0 <-> Tier 1..3 NEVER Z-fight!
 */
public final class DistantHorizonsLodEngine {

    public static final byte MSG_DH_LOD_TILE_MESH = 0x03;
    public static final byte MSG_MESH_UNLOAD = 0x04;
    /// Compact v2 index-less quad stream marker stored in `indexCount` high bit (`0x80000000 | quadCount`)
    public static final int DH_COMPACT_QUAD_FLAG = 0x80000000;
    /// Reserved `tier = 0xFF` on `0x03` streams the 256x256 ratio-encoded DH Block Texture Atlas PNG (zero new opcodes!)
    public static final int DH_ATLAS_TIER_MARKER = 0xFF;

    private static final int GRID_RES_FAST = 32;  // Fast mode: 64x64 T1-2 / 32x32 T3-6
    private static final int GRID_RES_HIGH = 64;  // Native 64x64 DH section resolution
    private static final int GRID_RES_ULTRA = 128; // 2x2 stitched child DH sections (1/1/2/4/8 blk/cell)
    private static final int GRID_RES_MAX = 256;   // 4x4 stitched child DH sections on T6 (caps at 8x8 blocks even at 9.2 km!)
    private static final int TIER1_RADIUS = 2; // 5x5 tiles of 64x64 = 320x320 blocks (~10 chunks radius)
    private static final int TIER2_RADIUS = 3; // 7x7 tiles of 128x128 = 896x896 blocks (~28 chunks radius)
    private static final int TIER3_RADIUS = 3; // 7x7 tiles of 256x256 = 1792x1792 blocks (~56 chunks radius)
    private static final int TIER4_RADIUS_FAR = 3;   // 7x7 tiles of 512x512 = 3584x3584 (~112 ch radius)
    private static final int TIER4_RADIUS_ULTRA = 4; // 9x9 rounded tiles of 512x512 = 4608x4608 (~144 ch radius)
    private static final int TIER5_RADIUS_FLUSH = 3; // 7x7 flush interior tiles of 1024x1024 = 7168x7168 (for Tier 6)
    private static final int TIER5_RADIUS_512CH = 4; // 9x9 rounded tiles of 1024x1024 = 9216x9216 (~288 ch radius / 576ch across!)
    private static final int TIER6_RADIUS_8KM = 4;   // 9x9 rounded tiles of 2048x2048 = 18432x18432 (~576 ch radius / 1152ch across!)
    private static final int PARALLEL_WORKERS = Math.max(2, Math.min(4, Runtime.getRuntime().availableProcessors() / 4));
    private static final int IN_FLIGHT_WINDOW = PARALLEL_WORKERS * 3; // Streaming CompletionService window (zero wave blocking!)
    private static final long EMPTY_TILE_RETRY_MS = 6000L;

    private final ExecutorService coordinator = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "GTNHVision-DH-Coord");
        t.setDaemon(true);
        t.setPriority(Thread.MIN_PRIORITY + 1);
        return t;
    });

    private final AtomicInteger poolIdx = new AtomicInteger(1);
    private final ExecutorService tilePool = Executors.newFixedThreadPool(PARALLEL_WORKERS, r -> {
        Thread t = new Thread(r, "GTNHVision-DH-LOD-" + poolIdx.getAndIncrement());
        t.setDaemon(true);
        t.setPriority(Thread.MIN_PRIORITY + 1);
        return t;
    });

    private final AtomicBoolean coordinatorBusy = new AtomicBoolean(false);
    private final AtomicBoolean shutdownFlag = new AtomicBoolean(false);
    private final AtomicInteger activeTileCount = new AtomicInteger(0);

    private volatile boolean dhEnabled = false;
    /// 0 = Off, 1 = Near (T1-2 ~448m), 2 = Med (T1-3 ~896m), 3 = Far (T1-4 ~1.8km), 4 = Ultra (T1-4 ~2.3km),
    /// 5 = 512ch (T1-5 ~4.6km / 576ch across), 6 = 8km (T1-6 ~9.2km / 512ch+ radius / 1152ch across)
    private volatile int dhRangeLevel = 2;
    /// 0 = Fast (64x64 T1-2 / 32x32 T3-6), 1 = Ultra (128x128 T2-3 / 64x64 T1,T4-6),
    /// 2 = Max (128x128 T2-6 — 80-90 fps safe cap), 3 = Extreme <=8x8 (256x256 T6 — uncapped warning tier!)
    private volatile int dhQualityLevel = 1;
    private volatile int currentDim = Integer.MIN_VALUE;
    private volatile int centerBlockX = 0;
    private volatile int centerBlockZ = 0;
    private volatile int nearChunkRadius = 3;
    private volatile Set<Long> nearChunkOccupancy = java.util.Collections.emptySet();
    private volatile int nearOccupancyVersion = 0;

    // Reflection state (resolved once lazily)
    private volatile boolean apiChecked = false;
    private volatile boolean apiAvailable = false;
    private Field fWorldProxy;
    private Field fTerrainRepo;
    private Method mWorldLoaded;
    private Method mGetAllLoadedLevels;
    private Method mGetWrappedMcObject;
    private Method mGetDimensionName;
    private Method mGetDhIdentifier;
    private Method mGetBlockColorPreApi;
    private Method mCreateSoftCache;
    private Method mGetColumnDataAtBlockPos;
    private Field fResultSuccess;
    private Field fResultPayload;
    private Field fPtTopY;
    private Field fPtBottomY;
    private Field fPtSkyLight;
    private Field fPtBlockLight;
    private Field fPtBlockState;
    private Field fPtBiome;
    private Method mBsIsAir;
    private Method mBsIsLiquid;
    private Method mBsSerial;
    private Method mBiomeSerial;

    // Ultra-fast direct FullDataSourceV2 section reader (10x-25x faster than per-column getColumnDataAtBlockPos!)
    private volatile boolean fastV2Available = false;
    private Method mSharedApiGetWorld;
    private Method mDhWorldGetLevel;
    private Method mDhLevelGetFullDataProvider;
    private Method mDhSectionPosEncode;
    private Method mFullDataProviderGet;
    private Field fFullDsMapping;
    private Field fFullDsDataPoints;
    private Method mIdMapSize;
    private Method mIdMapGetBlockState;
    private Method mIdMapGetBiome;
    private Method mLongListElements;
    private Method mLongListSize;
    private Method mLevelGetMinHeight;
    // Rank #1: Direct DH FullDataToRenderDataTransformer -> ColumnRenderSource (exact linear-sRGB biome colors + multi-slice 3D!)
    private volatile boolean renderSourceAvailable = false;
    private Method mTransformToRenderSource;
    private Field fCrsMaxSlices;
    private Field fCrsYOffset;
    private Field fCrsRenderData;
    private Field fCrsTexPaletteIndices;
    private Field fCrsTexPalette;
    private Method mCrsHasTexIds;
    private Method mCrsGetTexSetId;
    private Method mByteListElements;
    private Method mByteListSize;
    private Method mShortListElements;
    private Method mShortListSize;
    // Rank #7: DH BlockTextureRegistry ratio-encoded 16x16 block texture atlas
    private volatile boolean blockTexRegistryAvailable = false;
    private Object blockTexRegistryInstance;
    private Field fTexRegPixels;
    private Method mTexRegGetFaceTileIds;
    private final DhBlockAtlasPacker dhAtlasPacker = new DhBlockAtlasPacker();
    private final Map<Integer, Integer> setIdToSlotsCache = new ConcurrentHashMap<>();
    private volatile byte[] lastDhAtlasFrame = null;
    private volatile int lastDhAtlasVersion = 0;
    private volatile long lastDhAtlasFlushMs = 0L;
    private final AtomicInteger configEpoch = new AtomicInteger(0);
    private final AtomicInteger dimEpoch = new AtomicInteger(0);
    // Rank #6: Cross-tile border height cache eliminates buried interior tile-edge skirt curtains (~35% fewer skirts!)
    private final Map<Long, TileBorderHeights> tileBorderCache = new ConcurrentHashMap<>();
    private long lastPrewarmTriggerMs = 0L;
    private int lastPrewarmX = Integer.MIN_VALUE;
    private int lastPrewarmZ = Integer.MIN_VALUE;

    // Per-worker-thread DH softCache with epoch & leak-free AutoCloseable tracking
    private final ThreadLocal<WorkerSoftCacheSlot> workerSoftCache = new ThreadLocal<>();
    private final Set<Object> trackedSoftCaches = ConcurrentHashMap.newKeySet();

    // Fast canonical caches to eliminate repetitive Java reflection across samples/tile
    private final Map<Object, Boolean> airCache = new ConcurrentHashMap<>();
    private final Map<Object, String> bsSerialCache = new ConcurrentHashMap<>();
    private final Map<Object, String> biomeSerialCache = new ConcurrentHashMap<>();
    private final Map<String, Integer> colorCache = new ConcurrentHashMap<>();

    // Coordinator-owned tile state + persistent encoded frame cache for instant warm/reconnect replay
    private final Map<Long, byte[]> cachedTileFrames = new ConcurrentHashMap<>();
    private final Map<Long, Integer> emittedTileHashes = new HashMap<>();
    private final Map<Long, Integer> emittedTileGridRes = new HashMap<>();
    private final Map<Long, Long> emittedTileCutSig = new HashMap<>();
    private final Set<Long> partialRetriedTiles = new HashSet<>();
    private final Map<Long, Long> emptyRetryAfterMs = new HashMap<>();
    private final Map<Long, int[]> emittedTileCoords = new HashMap<>(); // key -> {dim, tier, rx, rz}
    private final Set<Long> clientVisibleTiles = new HashSet<>();

    private volatile long lastWorkerTriggerMs = 0L;
    private long lastNearOccupancyHash = 0L;
    private volatile boolean pendingReplay = false;

    // Hot-reload ABI-safe cached reflection for LanWebSocketServer.sendToNewClients(byte[], long)
    private static volatile Method mWsSendToNewClients;
    private static volatile boolean wsSendToNewClientsResolved = false;

    private boolean submitCoordinator(Runnable task) {
        if (shutdownFlag.get()) return false;
        try {
            coordinator.execute(task);
            return true;
        } catch (RejectedExecutionException ignored) {
            return false;
        }
    }

    private static void sendFrameToNewClients(LanWebSocketServer wsServer, byte[] frame, long sinceSessionId) {
        if (wsServer == null || frame == null) return;
        if (sinceSessionId <= 0L) {
            wsServer.broadcast(frame);
            return;
        }
        if (!wsSendToNewClientsResolved) {
            wsSendToNewClientsResolved = true;
            try {
                mWsSendToNewClients = wsServer.getClass().getMethod("sendToNewClients", byte[].class, long.class);
            } catch (Throwable ignored) {}
        }
        Method m = mWsSendToNewClients;
        if (m != null) {
            try {
                m.invoke(wsServer, frame, sinceSessionId);
                return;
            } catch (Throwable ignored) {}
        }
        wsServer.broadcast(frame);
    }

    private static final class WorkerSoftCacheSlot {
        int epoch;
        Object cache;
    }

    public int getActiveTileCount() {
        return activeTileCount.get();
    }

    public boolean isDhEnabled() {
        return dhEnabled;
    }

    public int getDhRangeLevel() {
        return dhEnabled ? dhRangeLevel : 0;
    }

    public boolean isDhHighQuality() {
        return dhQualityLevel >= 1;
    }

    public int getDhQualityLevel() {
        return dhQualityLevel;
    }

    public void setDhEnabled(boolean enabled, LanWebSocketServer wsServer) {
        setDhConfig(enabled ? Math.max(1, this.dhRangeLevel) : 0, this.dhQualityLevel, wsServer);
    }

    public synchronized void setDhConfig(int rangeLevel, boolean highQuality, LanWebSocketServer wsServer) {
        setDhConfig(rangeLevel, highQuality ? 1 : 0, wsServer);
    }

    /**
     * Live configuration from `0x07 CAMERA_FOCUS` byte 23:
     * - `rangeLevel` (bits 0..3): 0=Off, 1=Near, 2=Med, 3=Far, 4=Ultra, 5=512ch, 6=8km
     * - `qualityLevel` (bits 4..5): 0=Fast, 1=Ultra, 2=Max (128x128 T2-6), 3=Extreme <=8x8 (uncapped 256x256 T6!)
     */
    public synchronized void setDhConfig(int rangeLevel, int qualityLevel, LanWebSocketServer wsServer) {
        int clampedRange = Math.max(0, Math.min(6, rangeLevel));
        int clampedQuality = Math.max(0, Math.min(3, qualityLevel));
        boolean enabled = clampedRange > 0;
        boolean wasEnabled = this.dhEnabled;
        // H2 fix: NEVER clobber dhQualityLevel when DH is disabled (preserves warm cache across Immersive exit!)
        boolean qualityChanged = enabled && (this.dhQualityLevel != clampedQuality);
        boolean rangeChanged = enabled && (this.dhRangeLevel != clampedRange);

        this.dhEnabled = enabled;
        if (enabled) {
            this.dhRangeLevel = clampedRange;
            this.dhQualityLevel = clampedQuality;
        }

        if (!enabled) {
            if (wsServer != null) {
                submitCoordinator(() -> hideAllTilesOnClient(wsServer));
            }
            return;
        }

        if (qualityChanged) {
            // H3 fix: bump epoch and run atomic clear on coordinator before next wave runs
            final int targetEpoch = configEpoch.incrementAndGet();
            submitCoordinator(() -> {
                if (configEpoch.get() != targetEpoch) return;
                cachedTileFrames.clear();
                tileBorderCache.clear();
                emittedTileHashes.clear();
                emittedTileGridRes.clear();
                emittedTileCutSig.clear();
                partialRetriedTiles.clear();
                emptyRetryAfterMs.clear();
            });
            pendingReplay = true;
            lastWorkerTriggerMs = 0L;
            return;
        }

        if (rangeChanged || !wasEnabled) {
            pendingReplay = true;
            lastWorkerTriggerMs = 0L;
            if (wsServer != null && !wasEnabled) {
                if (!cachedTileFrames.isEmpty()) {
                    replayCachedTiles(wsServer);
                } else {
                    sendBlockAtlasIfPresent(wsServer);
                }
            }
        }
        // Note: unchanged 0x07 CAMERA_FOCUS (e.g. changing nearChunkRadius or Base Anchor) no longer blasts a redundant 20MB replay!
    }

    /**
     * M3 fix: When all Vision Pro clients disconnect, reset client visibility & disable active streaming
     * while preserving warm `cachedTileFrames` so reconnecting in Tabletop never blasts unwanted DH tiles!
     */
    public synchronized void onAllClientsDisconnected() {
        this.dhEnabled = false;
        submitCoordinator(() -> {
            clientVisibleTiles.clear();
            activeTileCount.set(0);
        });
    }

    /**
     * H4 fix: Guarantees a reconnecting Vision Pro always receives the 256x256 DH ratio-encoded block texture atlas
     * even when `cachedTileFrames` is currently empty.
     */
    public void sendBlockAtlasIfPresent(LanWebSocketServer wsServer) {
        if (shutdownFlag.get() || wsServer == null || !wsServer.hasClients()) return;
        submitCoordinator(() -> {
            if (shutdownFlag.get() || !wsServer.hasClients()) return;
            boolean flushed = flushDhBlockAtlasIfDirty(wsServer, true);
            if (!flushed) {
                byte[] atlasFrame = lastDhAtlasFrame;
                if (atlasFrame != null) {
                    wsServer.broadcast(atlasFrame);
                }
            }
        });
    }

    /**
     * Unicasts the cached DH block texture atlas (if present) ONLY to newly joined clients (`sessionId > sinceSessionId`).
     */
    public void sendBlockAtlasToNewClients(LanWebSocketServer wsServer, long sinceSessionId) {
        if (shutdownFlag.get() || wsServer == null || !wsServer.hasClients()) return;
        submitCoordinator(() -> {
            if (shutdownFlag.get() || !wsServer.hasClients()) return;
            boolean flushed = flushDhBlockAtlasIfDirty(wsServer, true);
            if (!flushed) {
                byte[] atlasFrame = lastDhAtlasFrame;
                if (atlasFrame != null) {
                    sendFrameToNewClients(wsServer, atlasFrame, sinceSessionId);
                }
            }
        });
    }

    /**
     * Instantly replays all cached `0x03` tiles in concentric Tier 1 -> Tier 2 -> Tier 3 order
     * whenever Vision Pro connects/reconnects or re-enters 1:1 Immersive Space (< 30 ms!).
     */
    public void replayCachedTiles(LanWebSocketServer wsServer) {
        if (shutdownFlag.get() || wsServer == null || !wsServer.hasClients()) return;
        submitCoordinator(() -> {
            if (!dhEnabled || shutdownFlag.get() || !wsServer.hasClients()) return;
            replayCachedTilesInternal(wsServer);
        });
    }

    /**
     * Replays the DH block texture atlas and all cached `0x03` tiles ONLY to newly joined clients
     * (`sessionId > sinceSessionId`), bypassing `clientVisibleTiles` so 2nd clients and Wi-Fi reconnects
     * get the full horizon without re-blasting existing healthy sessions.
     */
    public void replayCachedTilesToNewClients(LanWebSocketServer wsServer, long sinceSessionId) {
        if (shutdownFlag.get() || wsServer == null || !wsServer.hasClients()) return;
        submitCoordinator(() -> {
            if (shutdownFlag.get() || !wsServer.hasClients()) return;
            boolean flushed = flushDhBlockAtlasIfDirty(wsServer, true);
            if (!flushed) {
                byte[] atlasFrame = lastDhAtlasFrame;
                if (atlasFrame != null) {
                    sendFrameToNewClients(wsServer, atlasFrame, sinceSessionId);
                }
            }
            if (!dhEnabled || cachedTileFrames.isEmpty()) return;
            int maxTier = maxTierForRangeLevel(dhRangeLevel);
            List<Map.Entry<Long, int[]>> sorted = new ArrayList<>(emittedTileCoords.entrySet());
            sorted.sort(Comparator.comparingInt(e -> e.getValue()[1])); // Tier 1 -> Tier 6
            int sentInBurst = 0;
            for (Map.Entry<Long, int[]> e : sorted) {
                if (!dhEnabled || shutdownFlag.get() || !wsServer.hasClients()) break;
                int[] c = e.getValue();
                if (c[0] != currentDim || c[1] > maxTier) continue;
                byte[] frame = cachedTileFrames.get(e.getKey());
                if (frame != null) {
                    clientVisibleTiles.add(e.getKey());
                    sendFrameToNewClients(wsServer, frame, sinceSessionId);
                    if (++sentInBurst >= 16) {
                        sentInBurst = 0;
                        try {
                            Thread.sleep(15L);
                        } catch (InterruptedException ie) {
                            Thread.currentThread().interrupt();
                            break;
                        }
                    }
                }
            }
            activeTileCount.set(clientVisibleTiles.size());
        });
    }

    public void onDimensionChanged(LanWebSocketServer wsServer) {
        // Synchronously invalidate in-flight workers BEFORE queuing async cache teardown
        configEpoch.incrementAndGet();
        dimEpoch.incrementAndGet();
        currentDim = Integer.MIN_VALUE;
        submitCoordinator(() -> clearAllCachedTiles(wsServer));
    }

    /**
     * Background world-join pre-warming: silently populates `cachedTileFrames` before Vision Pro even
     * connects or enters 1:1 Immersive Space so entering 1:1 replays the entire horizon in < 150 ms!
     */
    public void prewarmOnWorldJoin(
            World world,
            int dim,
            int playerX,
            int playerZ,
            int chunkRadius,
            Set<Long> loadedSubchunks) {
        if (shutdownFlag.get() || dhEnabled) return;
        long nowMs = System.currentTimeMillis();
        boolean movedFar = (lastPrewarmX == Integer.MIN_VALUE)
                || Math.abs(playerX - lastPrewarmX) >= 48
                || Math.abs(playerZ - lastPrewarmZ) >= 48;
        if (!movedFar && !cachedTileFrames.isEmpty()) return;
        if (nowMs - lastPrewarmTriggerMs < 3000L) return;

        snapshotNearOccupancy(loadedSubchunks);
        this.currentDim = dim;
        this.centerBlockX = playerX;
        this.centerBlockZ = playerZ;
        this.nearChunkRadius = chunkRadius;

        if (coordinatorBusy.compareAndSet(false, true)) {
            lastPrewarmTriggerMs = nowMs;
            lastPrewarmX = playerX;
            lastPrewarmZ = playerZ;
            final World worldRef = world;
            if (!submitCoordinator(() -> {
                try {
                    processAllPendingWaves(worldRef, null, true);
                } catch (Throwable ignored) {
                } finally {
                    coordinatorBusy.set(false);
                }
            })) {
                coordinatorBusy.set(false);
            }
        }
    }

    private void snapshotNearOccupancy(Set<Long> loadedSubchunks) {
        Set<Long> occ = new HashSet<>(Math.max(16, loadedSubchunks.size() / 4));
        // L1 fix: commutative order-independent hash prevents spurious HashSet-rehash Tier 1 rebuilds!
        long occXor = 0L;
        long occSum = 0L;
        for (Long subKey : loadedSubchunks) {
            long k = subKey.longValue();
            int rawCx = (int) ((k >>> 24) & 0xFFFFFL);
            int cx = (rawCx & 0x80000) != 0 ? (rawCx | 0xFFF00000) : rawCx;
            int rawCz = (int) ((k >>> 4) & 0xFFFFFL);
            int cz = (rawCz & 0x80000) != 0 ? (rawCz | 0xFFF00000) : rawCz;
            long col = packChunkCol(cx, cz);
            if (occ.add(col)) {
                long mix = (col ^ (col >>> 33)) * 0xff51afd7ed558ccdL;
                occXor ^= mix;
                occSum += col;
            }
        }
        long combined = occXor ^ Long.rotateLeft(occSum, 17) ^ (((long) occ.size()) << 48);
        if (combined != lastNearOccupancyHash) {
            lastNearOccupancyHash = combined;
            nearChunkOccupancy = occ;
            nearOccupancyVersion++;
        }
    }

    /**
     * Lightweight tick-thread notification (< 0.05 ms): snapshots active near-chunk occupancy and
     * wakes the background DH LOD coordinator when in 1:1 Immersive mode.
     */
    public void onClientTick(
            World world,
            int dim,
            int playerX,
            int playerZ,
            int chunkRadius,
            Set<Long> loadedSubchunks,
            LanWebSocketServer wsServer) {
        if (shutdownFlag.get() || wsServer == null || !wsServer.hasClients()) return;
        if (!dhEnabled) {
            // H3 fix: read AtomicInteger activeTileCount instead of unsynchronized HashSet clientVisibleTiles on MC thread!
            if (activeTileCount.get() > 0 && coordinatorBusy.compareAndSet(false, true)) {
                if (!submitCoordinator(() -> {
                    try {
                        hideAllTilesOnClient(wsServer);
                    } finally {
                        coordinatorBusy.set(false);
                    }
                })) {
                    coordinatorBusy.set(false);
                }
            }
            return;
        }

        long nowMs = System.currentTimeMillis();
        if (!pendingReplay && nowMs - lastWorkerTriggerMs < 250L) return;

        snapshotNearOccupancy(loadedSubchunks);

        this.currentDim = dim;
        this.centerBlockX = playerX;
        this.centerBlockZ = playerZ;
        this.nearChunkRadius = chunkRadius;

        if (coordinatorBusy.compareAndSet(false, true)) {
            lastWorkerTriggerMs = nowMs;
            pendingReplay = false;
            final World worldRef = world;
            if (!submitCoordinator(() -> {
                try {
                    processAllPendingWaves(worldRef, wsServer, false);
                } catch (Throwable t) {
                    GTNHVisionMod.LOG.debug("DH LOD coordinator skipped: {}", t.toString());
                } finally {
                    coordinatorBusy.set(false);
                }
            })) {
                coordinatorBusy.set(false);
            }
        }
    }

    public void shutdown() {
        shutdownFlag.set(true);
        dhEnabled = false;
        configEpoch.incrementAndGet();
        coordinator.shutdownNow();
        tilePool.shutdownNow();
        try {
            coordinator.awaitTermination(1500L, TimeUnit.MILLISECONDS);
        } catch (InterruptedException ignored) {
            Thread.currentThread().interrupt();
        }
        try {
            tilePool.awaitTermination(1500L, TimeUnit.MILLISECONDS);
        } catch (InterruptedException ignored) {
            Thread.currentThread().interrupt();
        }
        // M2 fix: close all tracked IDhApiTerrainDataCache instances & clear strong wrapper references on hot-reload!
        for (Object cache : trackedSoftCaches) {
            if (cache instanceof AutoCloseable) {
                try {
                    ((AutoCloseable) cache).close();
                } catch (Throwable ignored) {}
            }
        }
        trackedSoftCaches.clear();
        airCache.clear();
        bsSerialCache.clear();
        biomeSerialCache.clear();
        colorCache.clear();
        setIdToSlotsCache.clear();
        tileBorderCache.clear();
    }

    private void ensureApiResolved() {
        if (apiChecked) return;
        apiChecked = true;
        try {
            Class<?> delayed = Class.forName("com.seibel.distanthorizons.api.DhApi$Delayed");
            fWorldProxy = delayed.getField("worldProxy");
            fTerrainRepo = delayed.getField("terrainRepo");

            Class<?> cWorldProxy = Class.forName("com.seibel.distanthorizons.api.interfaces.world.IDhApiWorldProxy");
            mWorldLoaded = cWorldProxy.getMethod("worldLoaded");
            mGetAllLoadedLevels = cWorldProxy.getMethod("getAllLoadedLevelWrappers");

            Class<?> cLevel = Class.forName("com.seibel.distanthorizons.api.interfaces.world.IDhApiLevelWrapper");
            mGetWrappedMcObject = cLevel.getMethod("getWrappedMcObject");
            mGetDimensionName = cLevel.getMethod("getDimensionName");
            mGetDhIdentifier = cLevel.getMethod("getDhIdentifier");
            Class<?> cBs = Class.forName("com.seibel.distanthorizons.api.interfaces.block.IDhApiBlockStateWrapper");
            Class<?> cBiome = Class.forName("com.seibel.distanthorizons.api.interfaces.block.IDhApiBiomeWrapper");
            Class<?> cFullDs = Class.forName("com.seibel.distanthorizons.api.objects.data.IDhApiFullDataSource");
            try {
                mGetBlockColorPreApi = cLevel.getMethod("getBlockColorPreApi", cBs, cBiome, int.class, int.class, int.class, cFullDs);
            } catch (NoSuchMethodException ignored) {
                mGetBlockColorPreApi = null;
            }

            Class<?> cRepo = Class.forName("com.seibel.distanthorizons.api.interfaces.data.IDhApiTerrainDataRepo");
            Class<?> cCache = Class.forName("com.seibel.distanthorizons.api.interfaces.data.IDhApiTerrainDataCache");
            mCreateSoftCache = cRepo.getMethod("createSoftCache");
            mGetColumnDataAtBlockPos = cRepo.getMethod("getColumnDataAtBlockPos", cLevel, int.class, int.class, cCache);

            Class<?> cResult = Class.forName("com.seibel.distanthorizons.api.objects.DhApiResult");
            fResultSuccess = cResult.getField("success");
            fResultPayload = cResult.getField("payload");

            Class<?> cPt = Class.forName("com.seibel.distanthorizons.api.objects.data.DhApiTerrainDataPoint");
            fPtTopY = cPt.getField("topYBlockPos");
            fPtBottomY = cPt.getField("bottomYBlockPos");
            fPtSkyLight = cPt.getField("skyLightLevel");
            fPtBlockLight = cPt.getField("blockLightLevel");
            fPtBlockState = cPt.getField("blockStateWrapper");
            fPtBiome = cPt.getField("biomeWrapper");

            mBsIsAir = cBs.getMethod("isAir");
            mBsIsLiquid = cBs.getMethod("isLiquid");
            mBsSerial = cBs.getMethod("getSerialString");
            mBiomeSerial = cBiome.getMethod("getSerialString");

            apiAvailable = true;
            tryResolveFastV2Api();
            GTNHVisionMod.LOG.info(
                    "Phase 3 DistantHorizonsLodEngine attached to live DhApi.Delayed ({} workers, fastV2={}, columnRenderSource={}, blockTexAtlas={})!",
                    PARALLEL_WORKERS,
                    fastV2Available,
                    renderSourceAvailable,
                    blockTexRegistryAvailable);
        } catch (Throwable t) {
            apiAvailable = false;
            GTNHVisionMod.LOG.info("Distant Horizons API not present (Phase 3 DH LODs inactive): {}", t.getClass().getSimpleName());
        }
    }

    private void tryResolveFastV2Api() {
        try {
            Class<?> cSharedApi = Class.forName("com.seibel.distanthorizons.core.api.internal.SharedApi");
            mSharedApiGetWorld = cSharedApi.getMethod("getAbstractDhWorld");
            Class<?> cDhWorld = Class.forName("com.seibel.distanthorizons.core.world.IDhWorld");
            Class<?> cCoreLevelWrapper = Class.forName("com.seibel.distanthorizons.core.wrapperInterfaces.world.ILevelWrapper");
            mDhWorldGetLevel = cDhWorld.getMethod("getLevel", cCoreLevelWrapper);
            try {
                mLevelGetMinHeight = cCoreLevelWrapper.getMethod("getMinHeight");
            } catch (NoSuchMethodException ignored) {
                mLevelGetMinHeight = null;
            }
            Class<?> cDhLevel = Class.forName("com.seibel.distanthorizons.core.level.IDhLevel");
            mDhLevelGetFullDataProvider = cDhLevel.getMethod("getFullDataProvider");
            Class<?> cSecPos = Class.forName("com.seibel.distanthorizons.core.pos.DhSectionPos");
            mDhSectionPosEncode = cSecPos.getMethod("encode", byte.class, int.class, int.class);
            Class<?> cProvider = Class.forName("com.seibel.distanthorizons.core.file.fullDatafile.V2.FullDataSourceProviderV2");
            mFullDataProviderGet = cProvider.getMethod("get", long.class);
            Class<?> cFullDs = Class.forName("com.seibel.distanthorizons.core.dataObjects.fullData.sources.FullDataSourceV2");
            fFullDsMapping = cFullDs.getField("mapping");
            fFullDsDataPoints = cFullDs.getField("dataPoints");
            Class<?> cIdMap = Class.forName("com.seibel.distanthorizons.core.dataObjects.fullData.FullDataPointIdMap");
            mIdMapSize = cIdMap.getMethod("size");
            mIdMapGetBlockState = cIdMap.getMethod("getBlockStateWrapper", int.class);
            mIdMapGetBiome = cIdMap.getMethod("getBiomeWrapper", int.class);
            Class<?> cLongList = Class.forName("DistantHorizons.libraries.unimi.dsi.fastutil.longs.LongArrayList");
            mLongListElements = cLongList.getMethod("elements");
            mLongListSize = cLongList.getMethod("size");
            fastV2Available = true;

            // Rank #1: FullDataToRenderDataTransformer -> ColumnRenderSource (exact biome colors, cave culling, multi-slice!)
            try {
                Class<?> cClientLevelWrapper = Class.forName("com.seibel.distanthorizons.core.wrapperInterfaces.world.IClientLevelWrapper");
                Class<?> cTransformer = Class.forName("com.seibel.distanthorizons.core.dataObjects.transformers.FullDataToRenderDataTransformer");
                mTransformToRenderSource = cTransformer.getMethod("transformFullDataToRenderSource", cFullDs, cClientLevelWrapper);
                Class<?> cCrs = Class.forName("com.seibel.distanthorizons.core.dataObjects.render.ColumnRenderSource");
                fCrsMaxSlices = cCrs.getField("maxVerticalSliceCount");
                fCrsYOffset = cCrs.getField("yOffset");
                fCrsRenderData = cCrs.getField("renderDataContainer");
                try {
                    mCrsHasTexIds = cCrs.getMethod("hasTextureSetIds");
                    mCrsGetTexSetId = cCrs.getMethod("getTextureSetId", int.class, int.class, int.class);
                    fCrsTexPaletteIndices = cCrs.getField("textureSetPaletteIndices");
                    fCrsTexPalette = cCrs.getField("texturePalette");
                    Class<?> cByteList = Class.forName("DistantHorizons.libraries.unimi.dsi.fastutil.bytes.ByteArrayList");
                    mByteListElements = cByteList.getMethod("elements");
                    mByteListSize = cByteList.getMethod("size");
                    Class<?> cShortList = Class.forName("DistantHorizons.libraries.unimi.dsi.fastutil.shorts.ShortArrayList");
                    mShortListElements = cShortList.getMethod("elements");
                    mShortListSize = cShortList.getMethod("size");
                } catch (Throwable ignored) {
                    fCrsTexPaletteIndices = null;
                    fCrsTexPalette = null;
                }
                renderSourceAvailable = true;
            } catch (Throwable ignored) {
                renderSourceAvailable = false;
            }

            // Rank #7: DH BlockTextureRegistry ratio-encoded 16x16 block texture atlas
            try {
                Class<?> cTexReg = Class.forName("com.seibel.distanthorizons.core.dataObjects.render.textures.BlockTextureRegistry");
                blockTexRegistryInstance = cTexReg.getField("INSTANCE").get(null);
                fTexRegPixels = cTexReg.getDeclaredField("tilePixelsById");
                fTexRegPixels.setAccessible(true);
                mTexRegGetFaceTileIds = cTexReg.getMethod("getFaceTileIds", int.class);
                blockTexRegistryAvailable = (blockTexRegistryInstance != null);
            } catch (Throwable ignored) {
                blockTexRegistryAvailable = false;
            }
        } catch (Throwable ignored) {
            fastV2Available = false;
        }
    }

    private Object resolveFullDataProvider(Object levelWrapper) {
        if (!fastV2Available || levelWrapper == null) return null;
        try {
            Object dhWorld = mSharedApiGetWorld.invoke(null);
            if (dhWorld == null) return null;
            Object dhLevel = mDhWorldGetLevel.invoke(dhWorld, levelWrapper);
            if (dhLevel == null) return null;
            return mDhLevelGetFullDataProvider.invoke(dhLevel);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private Object resolveLevelWrapper(Object worldProxy, World mcWorld, int dim) throws Exception {
        if (!Boolean.TRUE.equals(mWorldLoaded.invoke(worldProxy))) return null;
        Iterable<?> levels = (Iterable<?>) mGetAllLoadedLevels.invoke(worldProxy);
        if (levels == null) return null;
        String dimTag = "@@" + dim;
        for (Object lvl : levels) {
            if (lvl == null) continue;
            try {
                if (mcWorld != null && mGetWrappedMcObject.invoke(lvl) == mcWorld) {
                    return lvl;
                }
            } catch (Throwable ignored) {}
            try {
                String id = String.valueOf(mGetDhIdentifier.invoke(lvl));
                if (id.endsWith(dimTag) || (dim == 0 && id.toLowerCase(Locale.ROOT).contains("overworld"))
                        || (dim == -1 && id.toLowerCase(Locale.ROOT).contains("nether"))
                        || (dim == 1 && id.toLowerCase(Locale.ROOT).contains("end"))) {
                    return lvl;
                }
            } catch (Throwable ignored) {}
        }
        // H6 fix: NEVER fall back to Overworld for an unloaded modded dimension (retry cleanly on next tick!)
        return null;
    }

    private void processAllPendingWaves(World mcWorld, LanWebSocketServer wsServer, boolean prewarmOnly) throws Exception {
        if (shutdownFlag.get()) return;
        if (!prewarmOnly && (!dhEnabled || wsServer == null || !wsServer.hasClients())) {
            if (!dhEnabled && wsServer != null) hideAllTilesOnClient(wsServer);
            return;
        }
        ensureApiResolved();
        if (!apiAvailable) return;

        Object worldProxy = fWorldProxy.get(null);
        Object terrainRepo = fTerrainRepo.get(null);
        if (worldProxy == null || terrainRepo == null) return;

        Object level = resolveLevelWrapper(worldProxy, mcWorld, currentDim);
        if (level == null) return;

        final Object fullDataProvider = resolveFullDataProvider(level);
        int resolvedMinHeight = 0;
        if (mLevelGetMinHeight != null) {
            try {
                resolvedMinHeight = ((Number) mLevelGetMinHeight.invoke(level)).intValue();
            } catch (Throwable ignored) {}
        }
        final int minHeight = resolvedMinHeight;

        // First push any already-cached tiles for this dimension/range that aren't yet visible on the client (instant warm restore!)
        if (!prewarmOnly && !cachedTileFrames.isEmpty()) {
            replayCachedTilesInternal(wsServer);
        }

        final int dim = currentDim;
        final int px = centerBlockX;
        final int pz = centerBlockZ;
        final int rangeLevel = prewarmOnly ? Math.max(2, dhRangeLevel) : dhRangeLevel;
        final int qualityLevel = dhQualityLevel;
        final Set<Long> nearOcc = nearChunkOccupancy;
        final long nowMs = System.currentTimeMillis();

        // Compute desired concentric ring tiles around player (Tier 1 -> Tier 6, up to ~9.2 km / 1152ch across!)
        int t1Cx = Math.floorDiv(px, 64);
        int t1Cz = Math.floorDiv(pz, 64);
        int t2Cx = Math.floorDiv(px, 128);
        int t2Cz = Math.floorDiv(pz, 128);
        int t3Cx = Math.floorDiv(px, 256);
        int t3Cz = Math.floorDiv(pz, 256);
        int t4Cx = Math.floorDiv(px, 512);
        int t4Cz = Math.floorDiv(pz, 512);
        int t5Cx = Math.floorDiv(px, 1024);
        int t5Cz = Math.floorDiv(pz, 1024);
        int t6Cx = Math.floorDiv(px, 2048);
        int t6Cz = Math.floorDiv(pz, 2048);

        int t1MinX = (t1Cx - TIER1_RADIUS) * 64;
        int t1MaxX = (t1Cx + TIER1_RADIUS + 1) * 64;
        int t1MinZ = (t1Cz - TIER1_RADIUS) * 64;
        int t1MaxZ = (t1Cz + TIER1_RADIUS + 1) * 64;

        int t2MinX = (t2Cx - TIER2_RADIUS) * 128;
        int t2MaxX = (t2Cx + TIER2_RADIUS + 1) * 128;
        int t2MinZ = (t2Cz - TIER2_RADIUS) * 128;
        int t2MaxZ = (t2Cz + TIER2_RADIUS + 1) * 128;

        int t3MinX = (t3Cx - TIER3_RADIUS) * 256;
        int t3MaxX = (t3Cx + TIER3_RADIUS + 1) * 256;
        int t3MinZ = (t3Cz - TIER3_RADIUS) * 256;
        int t3MaxZ = (t3Cz + TIER3_RADIUS + 1) * 256;

        int t4MinX = (t4Cx - TIER4_RADIUS_FAR) * 512;
        int t4MaxX = (t4Cx + TIER4_RADIUS_FAR + 1) * 512;
        int t4MinZ = (t4Cz - TIER4_RADIUS_FAR) * 512;
        int t4MaxZ = (t4Cz + TIER4_RADIUS_FAR + 1) * 512;

        int t5MinX = (t5Cx - TIER5_RADIUS_FLUSH) * 1024;
        int t5MaxX = (t5Cx + TIER5_RADIUS_FLUSH + 1) * 1024;
        int t5MinZ = (t5Cz - TIER5_RADIUS_FLUSH) * 1024;
        int t5MaxZ = (t5Cz + TIER5_RADIUS_FLUSH + 1) * 1024;

        Set<Long> desiredKeys = new HashSet<>(384);
        List<long[]> pendingWork = new ArrayList<>(512); // {tier, rx, rz, d2, cutSig, pass, gridRes}

        // Keep every INTERIOR ring strictly rectangular (flush seams, zero corner holes); round only the OUTERMOST ring!
        // S1 + P5 + #8 2-Pass Progressive Streaming: T1-2 full-res + T3-6 fast 32x32 preview stream first, then refine T3-6!
        collectRingTiles(dim, 1, t1Cx, t1Cz, TIER1_RADIUS, false, nearOcc, Integer.MAX_VALUE, Integer.MIN_VALUE, Integer.MAX_VALUE, Integer.MIN_VALUE, qualityLevel, prewarmOnly, desiredKeys, pendingWork, nowMs, wsServer);
        collectRingTiles(dim, 2, t2Cx, t2Cz, TIER2_RADIUS, rangeLevel == 1, nearOcc, t1MinX, t1MaxX, t1MinZ, t1MaxZ, qualityLevel, prewarmOnly, desiredKeys, pendingWork, nowMs, wsServer);
        if (rangeLevel >= 2) {
            collectRingTiles(dim, 3, t3Cx, t3Cz, TIER3_RADIUS, rangeLevel == 2, nearOcc, t2MinX, t2MaxX, t2MinZ, t2MaxZ, qualityLevel, prewarmOnly, desiredKeys, pendingWork, nowMs, wsServer);
        }
        if (rangeLevel >= 3) {
            int t4Rad = (rangeLevel == 4) ? TIER4_RADIUS_ULTRA : TIER4_RADIUS_FAR;
            boolean t4Outer = (rangeLevel == 3 || rangeLevel == 4);
            collectRingTiles(dim, 4, t4Cx, t4Cz, t4Rad, t4Outer, nearOcc, t3MinX, t3MaxX, t3MinZ, t3MaxZ, qualityLevel, prewarmOnly, desiredKeys, pendingWork, nowMs, wsServer);
        }
        if (rangeLevel >= 5) {
            int t5Rad = (rangeLevel == 5) ? TIER5_RADIUS_512CH : TIER5_RADIUS_FLUSH;
            collectRingTiles(dim, 5, t5Cx, t5Cz, t5Rad, rangeLevel == 5, nearOcc, t4MinX, t4MaxX, t4MinZ, t4MaxZ, qualityLevel, prewarmOnly, desiredKeys, pendingWork, nowMs, wsServer);
        }
        if (rangeLevel >= 6) {
            collectRingTiles(dim, 6, t6Cx, t6Cz, TIER6_RADIUS_8KM, true, nearOcc, t5MinX, t5MaxX, t5MinZ, t5MaxZ, qualityLevel, prewarmOnly, desiredKeys, pendingWork, nowMs, wsServer);
        }

        // Evict out-of-range or old-dimension tiles immediately (`0x04` kind=1) + clean tileBorderCache (M1 fix!)
        Iterator<Map.Entry<Long, int[]>> it = emittedTileCoords.entrySet().iterator();
        while (it.hasNext()) {
            Map.Entry<Long, int[]> e = it.next();
            if (!desiredKeys.contains(e.getKey())) {
                int[] c = e.getValue();
                if (clientVisibleTiles.remove(e.getKey()) && wsServer != null) {
                    wsServer.broadcast(encodeMeshUnload(1, c[0], c[2], c[1], c[3]));
                }
                cachedTileFrames.remove(e.getKey());
                tileBorderCache.remove(e.getKey());
                emittedTileHashes.remove(e.getKey());
                emittedTileGridRes.remove(e.getKey());
                emittedTileCutSig.remove(e.getKey());
                partialRetriedTiles.remove(e.getKey());
                emptyRetryAfterMs.remove(e.getKey());
                it.remove();
            }
        }
        activeTileCount.set(clientVisibleTiles.size());

        if (pendingWork.isEmpty()) return;

        // 2-Pass Progressive order: Pass 0 (T1-2 full + T3-6 instant 32x32 horizon) FIRST, then Pass 1 (Ultra/Max refinement) outward!
        pendingWork.sort(Comparator
                .comparingLong((long[] a) -> a[5])
                .thenComparingLong(a -> a[0])
                .thenComparingLong(a -> a[3]));

        // Stream tiles as each finishes via CompletionService (zero head-of-line wave blocking!)
        final int waveEpoch = configEpoch.get();
        final int waveDimEpoch = dimEpoch.get();
        CompletionService<TileBuildResult> ecs = new ExecutorCompletionService<>(tilePool);
        Set<Future<TileBuildResult>> activeFutures = new HashSet<>(IN_FLIGHT_WINDOW * 2);
        int nextSubmit = 0;
        int inFlight = 0;
        int liveBurstCount = 0;
        final int totalJobs = pendingWork.size();

        try {
            while ((nextSubmit < totalJobs || inFlight > 0)
                    && !shutdownFlag.get()
                    && dim == currentDim
                    && waveEpoch == configEpoch.get()) {
                boolean liveActive = !prewarmOnly
                        && dhEnabled
                        && wsServer != null
                        && wsServer.hasClients()
                        && dhRangeLevel == rangeLevel
                        && dhQualityLevel == qualityLevel;
                boolean prewarmActive = prewarmOnly && !dhEnabled;
                if (!liveActive && !prewarmActive) {
                    break;
                }

                while (nextSubmit < totalJobs && inFlight < IN_FLIGHT_WINDOW) {
                    final long[] job = pendingWork.get(nextSubmit++);
                    final int tier = (int) job[0];
                    final int rx = (int) job[1];
                    final int rz = (int) job[2];
                    final long cutSig = job[4];
                    final int tileGridRes = (int) job[6];
                    final long key = packTileKey(dim, tier, rx, rz);
                    final int innerMinX = (tier == 2) ? t1MinX : (tier == 3 ? t2MinX : (tier == 4 ? t3MinX : (tier == 5 ? t4MinX : (tier == 6 ? t5MinX : Integer.MAX_VALUE))));
                    final int innerMaxX = (tier == 2) ? t1MaxX : (tier == 3 ? t2MaxX : (tier == 4 ? t3MaxX : (tier == 5 ? t4MaxX : (tier == 6 ? t5MaxX : Integer.MIN_VALUE))));
                    final int innerMinZ = (tier == 2) ? t1MinZ : (tier == 3 ? t2MinZ : (tier == 4 ? t3MinZ : (tier == 5 ? t4MinZ : (tier == 6 ? t5MinZ : Integer.MAX_VALUE))));
                    final int innerMaxZ = (tier == 2) ? t1MaxZ : (tier == 3 ? t2MaxZ : (tier == 4 ? t3MaxZ : (tier == 5 ? t4MaxZ : (tier == 6 ? t5MaxZ : Integer.MIN_VALUE))));

                    Future<TileBuildResult> fut = ecs.submit(() -> {
                        if (shutdownFlag.get() || dim != currentDim || waveEpoch != configEpoch.get()
                                || (prewarmOnly && dhEnabled) || (!prewarmOnly && !dhEnabled)) {
                            // S2 fix: explicit cancelled=true so aborted workers NEVER poison emittedTileCutSig!
                            return TileBuildResult.cancelled(key, dim, tier, rx, rz);
                        }
                        Object cache = getOrRefreshWorkerSoftCache(terrainRepo, waveDimEpoch);
                        TileBuildResult built = buildRegionalTileMesh(
                                terrainRepo, fullDataProvider, level, cache, minHeight, dim, tier, rx, rz, tileGridRes,
                                nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ, cutSig, waveEpoch);
                        built.gridRes = tileGridRes;
                        return built;
                    });
                    activeFutures.add(fut);
                    inFlight++;
                }

                Future<TileBuildResult> completed = ecs.take();
                activeFutures.remove(completed);
                inFlight--;
                if (waveEpoch != configEpoch.get()) {
                    break;
                }
                TileBuildResult res;
                try {
                    res = completed.get();
                } catch (Throwable ignored) {
                    continue;
                }
                if (res == null || res.cancelled) continue;

                if (res.frame != null) {
                    // Progressive guard: never let a late fast Pass-0 preview overwrite an already-built higher-res tile!
                    Integer curRes = emittedTileGridRes.get(res.key);
                    Long curSig = emittedTileCutSig.get(res.key);
                    if (curRes != null && curSig != null && curSig.longValue() == res.cutSig && curRes.intValue() > res.gridRes) {
                        continue;
                    }
                    emittedTileCutSig.put(res.key, res.cutSig);
                    emittedTileGridRes.put(res.key, res.gridRes);
                    // H6 fix: if freshly fetched tile had <85% coverage (DH still generating), allow one 12s re-check!
                    if (res.partialCoverage && partialRetriedTiles.add(res.key)) {
                        emptyRetryAfterMs.put(res.key, System.currentTimeMillis() + 12000L);
                    } else {
                        emptyRetryAfterMs.remove(res.key);
                    }
                    int h = java.util.Arrays.hashCode(res.frame);
                    Integer prevH = emittedTileHashes.get(res.key);
                    cachedTileFrames.put(res.key, res.frame);
                    emittedTileCoords.put(res.key, new int[] {res.dim, res.tier, res.rx, res.rz});
                    if (!prewarmOnly && dhEnabled && wsServer != null && wsServer.hasClients()) {
                        flushDhBlockAtlasIfDirty(wsServer, false);
                        if (prevH == null || prevH.intValue() != h || !clientVisibleTiles.contains(res.key)) {
                            emittedTileHashes.put(res.key, h);
                            clientVisibleTiles.add(res.key);
                            wsServer.broadcast(res.frame);
                            // S5 fix: gentle burst pacing (10 ms every 24 tiles) prevents WebSocket head-of-queue drops!
                            if (++liveBurstCount >= 24) {
                                liveBurstCount = 0;
                                try {
                                    Thread.sleep(10L);
                                } catch (InterruptedException ie) {
                                    Thread.currentThread().interrupt();
                                    break;
                                }
                            }
                        }
                    }
                } else {
                    if (res.fullyCulled) {
                        emittedTileCutSig.put(res.key, res.cutSig);
                        emptyRetryAfterMs.remove(res.key);
                    } else {
                        emptyRetryAfterMs.put(res.key, System.currentTimeMillis() + EMPTY_TILE_RETRY_MS);
                    }
                    cachedTileFrames.remove(res.key);
                    emittedTileHashes.remove(res.key);
                    emittedTileGridRes.remove(res.key);
                    if (clientVisibleTiles.remove(res.key) && wsServer != null) {
                        wsServer.broadcast(encodeMeshUnload(1, res.dim, res.rx, res.tier, res.rz));
                    }
                    emittedTileCoords.remove(res.key);
                }
                activeTileCount.set(clientVisibleTiles.size());
            }
        } finally {
            // S2 fix: cancel any leftover queued futures on early exit so stale workers stop mutating caches!
            for (Future<TileBuildResult> f : activeFutures) {
                f.cancel(false);
            }
            activeFutures.clear();
        }
        if (!prewarmOnly && dhEnabled && wsServer != null && wsServer.hasClients()) {
            flushDhBlockAtlasIfDirty(wsServer, true);
        }
    }

    private Object getOrRefreshWorkerSoftCache(Object terrainRepo, int expectedDimEpoch) throws Exception {
        WorkerSoftCacheSlot slot = workerSoftCache.get();
        if (slot == null) {
            slot = new WorkerSoftCacheSlot();
            slot.epoch = -1;
            workerSoftCache.set(slot);
        }
        if (slot.cache == null || slot.epoch != expectedDimEpoch) {
            if (slot.cache != null) {
                trackedSoftCaches.remove(slot.cache);
                if (slot.cache instanceof AutoCloseable) {
                    try {
                        ((AutoCloseable) slot.cache).close();
                    } catch (Throwable ignored) {}
                }
            }
            slot.cache = mCreateSoftCache.invoke(terrainRepo);
            slot.epoch = expectedDimEpoch;
            if (slot.cache != null) {
                trackedSoftCaches.add(slot.cache);
            }
        }
        return slot.cache;
    }

    private void collectRingTiles(
            int dim,
            int tier,
            int centerRx,
            int centerRz,
            int radius,
            boolean roundOuterCorners,
            Set<Long> nearOcc,
            int innerMinX,
            int innerMaxX,
            int innerMinZ,
            int innerMaxZ,
            int qualityLevel,
            boolean prewarmOnly,
            Set<Long> desiredKeys,
            List<long[]> pendingWork,
            long nowMs,
            LanWebSocketServer wsServer) {
        int maxDistSq = radius * radius + 2;
        int tileBlocks = 64 << (tier - 1);
        int targetRes = resolveGridRes(tier, qualityLevel);
        for (int drx = -radius; drx <= radius; drx++) {
            for (int drz = -radius; drz <= radius; drz++) {
                int d2 = drx * drx + drz * drz;
                if (roundOuterCorners && d2 > maxDistSq) continue;
                int rx = centerRx + drx;
                int rz = centerRz + drz;
                int baseX = rx * tileBlocks;
                int baseZ = rz * tileBlocks;
                long key = packTileKey(dim, tier, rx, rz);
                desiredKeys.add(key);

                // P5 fix: early AABB skip for interior tiles 100% covered by inner ring (zero wasted SQLite+transform jobs!)
                if (tier >= 2 && baseX >= innerMinX && (baseX + tileBlocks) <= innerMaxX
                        && baseZ >= innerMinZ && (baseZ + tileBlocks) <= innerMaxZ) {
                    long fullCutSig = computeTileCutSignature(tier, rx, rz, tileBlocks, nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ);
                    emittedTileCutSig.put(key, fullCutSig);
                    emittedTileGridRes.remove(key);
                    emptyRetryAfterMs.remove(key);
                    cachedTileFrames.remove(key);
                    emittedTileHashes.remove(key);
                    if (clientVisibleTiles.remove(key) && wsServer != null) {
                        wsServer.broadcast(encodeMeshUnload(1, dim, rx, tier, rz));
                    }
                    emittedTileCoords.remove(key);
                    continue;
                }

                long cutSig = computeTileCutSignature(tier, rx, rz, tileBlocks, nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ);

                Long prevSig = emittedTileCutSig.get(key);
                Integer prevRes = emittedTileGridRes.get(key);
                boolean cutChanged = (prevSig == null || prevSig.longValue() != cutSig);
                if (cutChanged) {
                    emptyRetryAfterMs.remove(key);
                    // #8 2-Pass Progressive LOD: only emit an instant 32x32 Pass-0 preview when upgrading to stitched 128x128 / 256x256
                    // (skips redundant Pass-0 on 64x64 Ultra T4-6, cutting SQLite+transform CPU 50% and eliminating rebuild pops!)
                    if (!prewarmOnly && qualityLevel >= 1 && tier >= 3 && prevRes == null && targetRes >= GRID_RES_ULTRA) {
                        pendingWork.add(new long[] {tier, rx, rz, d2, cutSig, 0, GRID_RES_FAST});
                        pendingWork.add(new long[] {tier, rx, rz, d2, cutSig, 1, targetRes});
                    } else {
                        pendingWork.add(new long[] {tier, rx, rz, d2, cutSig, (tier <= 2 ? 0 : 1), targetRes});
                    }
                    continue;
                }

                // Finish Pass-1 refinement if an earlier wave only completed Pass-0 preview
                if (prevRes != null && prevRes.intValue() < targetRes) {
                    pendingWork.add(new long[] {tier, rx, rz, d2, cutSig, 1, targetRes});
                    continue;
                }

                Long retryAt = emptyRetryAfterMs.get(key);
                if (retryAt != null && nowMs >= retryAt.longValue()) {
                    pendingWork.add(new long[] {tier, rx, rz, d2, cutSig, 1, targetRes});
                }
            }
        }
    }

    /**
     * S1 + P5: Computes an exact, deterministic cut-mask signature for a tile:
     * - Tier 1: exact 16-bit chunk occupancy mask for this tile's 4x4 chunk footprint (checks ALL 25 T1 tiles, rebuilds ONLY changed tiles!)
     * - Tiers 2-6: exact clipped intersection with the inner ring's `[innerMinX..MaxX) x [innerMinZ..MaxZ)` exclusion box!
     */
    private static long computeTileCutSignature(
            int tier, int rx, int rz, int tileBlocks, Set<Long> nearOcc,
            int innerMinX, int innerMaxX, int innerMinZ, int innerMaxZ) {
        if (tier == 1) {
            int baseCx = rx * 4;
            int baseCz = rz * 4;
            int mask = 0;
            for (int dz = 0; dz < 4; dz++) {
                for (int dx = 0; dx < 4; dx++) {
                    if (nearOcc.contains(packChunkCol(baseCx + dx, baseCz + dz))) {
                        mask |= (1 << ((dz << 2) | dx));
                    }
                }
            }
            return 0x100000000L | (mask & 0xFFFFL);
        }
        int baseX = rx * tileBlocks;
        int baseZ = rz * tileBlocks;
        int endX = baseX + tileBlocks;
        int endZ = baseZ + tileBlocks;
        int cMinX = Math.max(baseX, innerMinX);
        int cMaxX = Math.min(endX, innerMaxX);
        int cMinZ = Math.max(baseZ, innerMinZ);
        int cMaxZ = Math.min(endZ, innerMaxZ);
        if (cMinX >= cMaxX || cMinZ >= cMaxZ) {
            return 0x200000000L; // disjoint from inner ring
        }
        long lx0 = (cMinX - baseX) & 0xFFFFL;
        long lx1 = (cMaxX - baseX) & 0xFFFFL;
        long lz0 = (cMinZ - baseZ) & 0xFFFFL;
        long lz1 = (cMaxZ - baseZ) & 0xFFFFL;
        return 0x3000000000000000L | (lx0) | (lx1 << 14) | (lz0 << 28) | (lz1 << 42);
    }

    /**
     * Hides DH tiles on the client (`0x04`) while preserving `cachedTileFrames` in RAM so
     * re-entering 1:1 Immersive Space restores the entire horizon in < 30 ms!
     */
    private void hideAllTilesOnClient(LanWebSocketServer wsServer) {
        if (clientVisibleTiles.isEmpty()) return;
        if (wsServer != null) {
            for (Long key : new ArrayList<>(clientVisibleTiles)) {
                int[] c = emittedTileCoords.get(key);
                if (c != null) {
                    wsServer.broadcast(encodeMeshUnload(1, c[0], c[2], c[1], c[3]));
                }
            }
        }
        clientVisibleTiles.clear();
        activeTileCount.set(0);
    }

    private boolean flushDhBlockAtlasIfDirty(LanWebSocketServer wsServer, boolean force) {
        if (wsServer == null || !wsServer.hasClients()) return false;
        int ver = dhAtlasPacker.getVersion();
        if (ver <= 0 || ver == lastDhAtlasVersion) return false;
        long nowMs = System.currentTimeMillis();
        // Fast initial flush (~250ms so Tier 1 gets textures immediately), then 1200ms mid-wave coalesce + wave-end force!
        long minInterval = (lastDhAtlasFrame == null) ? 250L : 1200L;
        if (!force && (nowMs - lastDhAtlasFlushMs) < minInterval) return false;
        byte[] png = dhAtlasPacker.encodePng();
        if (png == null || png.length == 0) return false;
        byte[] frame = encodeDhBlockAtlasFrame(png);
        lastDhAtlasFrame = frame;
        lastDhAtlasVersion = ver;
        lastDhAtlasFlushMs = nowMs;
        wsServer.broadcast(frame);
        GTNHVisionMod.LOG.info(
                "Streamed DH ratio-encoded block texture atlas ({} tiles, {} bytes PNG, v{})",
                dhAtlasPacker.getSlotCount(),
                png.length,
                ver);
        return true;
    }

    private static int maxTierForRangeLevel(int rangeLevel) {
        if (rangeLevel <= 1) return 2;
        if (rangeLevel == 2) return 3;
        if (rangeLevel <= 4) return 4;
        return Math.min(6, rangeLevel);
    }

    private void replayCachedTilesInternal(LanWebSocketServer wsServer) {
        // H4 fix: send DH block atlas ONCE (no double broadcast!) even if cachedTileFrames is empty
        boolean sentAtlas = flushDhBlockAtlasIfDirty(wsServer, true);
        if (!sentAtlas && clientVisibleTiles.isEmpty()) {
            byte[] atlasFrame = lastDhAtlasFrame;
            if (atlasFrame != null) {
                wsServer.broadcast(atlasFrame);
            }
        }
        if (cachedTileFrames.isEmpty()) return;
        int maxTier = maxTierForRangeLevel(dhRangeLevel);
        List<Map.Entry<Long, int[]>> sorted = new ArrayList<>(emittedTileCoords.entrySet());
        sorted.sort(Comparator.comparingInt(e -> e.getValue()[1])); // Tier 1 -> Tier 6
        int sentInBurst = 0;
        for (Map.Entry<Long, int[]> e : sorted) {
            if (!dhEnabled || shutdownFlag.get() || !wsServer.hasClients()) break;
            if (clientVisibleTiles.contains(e.getKey())) continue;
            int[] c = e.getValue();
            if (c[0] != currentDim || c[1] > maxTier) continue;
            byte[] frame = cachedTileFrames.get(e.getKey());
            if (frame != null) {
                clientVisibleTiles.add(e.getKey());
                wsServer.broadcast(frame);
                if (++sentInBurst >= 16) {
                    sentInBurst = 0;
                    try {
                        Thread.sleep(15L);
                    } catch (InterruptedException ie) {
                        Thread.currentThread().interrupt();
                        break;
                    }
                }
            }
        }
        activeTileCount.set(clientVisibleTiles.size());
    }

    private void clearAllCachedTiles(LanWebSocketServer wsServer) {
        configEpoch.incrementAndGet();
        dimEpoch.incrementAndGet();
        hideAllTilesOnClient(wsServer);
        cachedTileFrames.clear();
        tileBorderCache.clear();
        emittedTileCoords.clear();
        emittedTileHashes.clear();
        emittedTileGridRes.clear();
        emittedTileCutSig.clear();
        partialRetriedTiles.clear();
        emptyRetryAfterMs.clear();
        // H4 fix: reset DH ratio texture atlas & palette cache on dimension/world change so modded dims never starve!
        dhAtlasPacker.reset();
        setIdToSlotsCache.clear();
        lastDhAtlasVersion = 0;
        lastDhAtlasFrame = null;
        lastDhAtlasFlushMs = 0L;
        activeTileCount.set(0);
    }

    private static final class TileBuildResult {
        final long key;
        final int dim, tier, rx, rz;
        final byte[] frame;
        final boolean fullyCulled;
        final boolean cancelled;
        final boolean partialCoverage;
        final long cutSig;
        int gridRes = 0;

        TileBuildResult(long key, int dim, int tier, int rx, int rz, byte[] frame, boolean fullyCulled, boolean cancelled, boolean partialCoverage, long cutSig) {
            this.key = key;
            this.dim = dim;
            this.tier = tier;
            this.rx = rx;
            this.rz = rz;
            this.frame = frame;
            this.fullyCulled = fullyCulled;
            this.cancelled = cancelled;
            this.partialCoverage = partialCoverage;
            this.cutSig = cutSig;
        }

        static TileBuildResult cancelled(long key, int dim, int tier, int rx, int rz) {
            return new TileBuildResult(key, dim, tier, rx, rz, null, false, true, false, 0L);
        }
    }

    /**
     * Samples a `gridRes x gridRes` grid across the regional tile (`64`..`2048` blocks), preferring
     * `FullDataToRenderDataTransformer -> ColumnRenderSource` with zero-reflection palette lookup,
     * 2x2 anti-aliased downsampling, Beer-Lambert water, free cliff/crease AO, and fixed ring border skirts.
     */
    private TileBuildResult buildRegionalTileMesh(
            Object terrainRepo,
            Object fullDataProvider,
            Object level,
            Object localSoftCache,
            int minHeight,
            int dim,
            int tier,
            int rx,
            int rz,
            int gridRes,
            Set<Long> nearOcc,
            int innerMinX,
            int innerMaxX,
            int innerMinZ,
            int innerMaxZ,
            long cutSig,
            int waveEpoch) throws Exception {
        final long tileKey = packTileKey(dim, tier, rx, rz);
        final int tileBlocks = 64 << (tier - 1);
        final int cell = tileBlocks / gridRes;
        final int baseX = rx * tileBlocks;
        final int baseZ = rz * tileBlocks;
        final int gridCells = gridRes * gridRes;

        // P5 defense-in-depth early AABB skip before any DH SQLite read or transform
        if (tier >= 2 && baseX >= innerMinX && (baseX + tileBlocks) <= innerMaxX
                && baseZ >= innerMinZ && (baseZ + tileBlocks) <= innerMaxZ) {
            return new TileBuildResult(tileKey, dim, tier, rx, rz, null, true, false, false, cutSig);
        }

        int[] topY = new int[gridCells];
        int[] bottomY = new int[gridCells];
        int[] rgbGrid = new int[gridCells];
        byte[] skyGrid = new byte[gridCells];
        byte[] blkGrid = new byte[gridCells];
        byte[] topTexGrid = new byte[gridCells];
        byte[] sideTexGrid = new byte[gridCells];
        boolean[] waterGrid = new boolean[gridCells];
        boolean[] valid = new boolean[gridCells];

        // Multi-slice Layer 1 (trees over grass, overhangs, Nether floor): T1 Overworld (cuts ~400k invisible T2 tris!), T1-2 Nether
        final boolean wantSubLayer = (tier == 1) || (dim == -1 && tier <= 2);
        int[] subTopY = wantSubLayer ? new int[gridCells] : null;
        int[] subRgb = wantSubLayer ? new int[gridCells] : null;
        byte[] subSky = wantSubLayer ? new byte[gridCells] : null;
        byte[] subBlk = wantSubLayer ? new byte[gridCells] : null;
        byte[] subTopTex = wantSubLayer ? new byte[gridCells] : null;
        boolean[] subValid = wantSubLayer ? new boolean[gridCells] : null;

        int validCount = 0;
        int queriedCells = 0;
        boolean v2SectionReadByCrs = false;

        // PRIORITY 1: Direct FullDataToRenderDataTransformer -> ColumnRenderSource (zero-reflection palette + 2x2 downsample)
        if (fullDataProvider != null && renderSourceAvailable) {
            int[] crsCounts = trySampleColumnRenderSource(
                    fullDataProvider, level, dim, tier, rx, rz, gridRes, cell, baseX, baseZ,
                    nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ,
                    topY, bottomY, rgbGrid, skyGrid, blkGrid, topTexGrid, sideTexGrid, waterGrid, valid,
                    subTopY, subRgb, subSky, subBlk, subTopTex, subValid);
            if (crsCounts != null) {
                validCount = crsCounts[0];
                queriedCells = crsCounts[1];
                v2SectionReadByCrs = (crsCounts[2] != 0);
                if (queriedCells == 0) {
                    return new TileBuildResult(tileKey, dim, tier, rx, rz, null, true, false, false, cutSig);
                }
            }
        }

        // PRIORITY 2: Direct FullDataSourceV2 fallback (skip redundant DB lookup if Priority 1 already read same section!)
        if (validCount == 0 && !v2SectionReadByCrs && fullDataProvider != null) {
            int[] v2Counts = trySampleFullDataSourceV2(
                    fullDataProvider, level, minHeight, tier, rx, rz, gridRes, tileBlocks, cell, baseX, baseZ,
                    nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ,
                    topY, bottomY, rgbGrid, skyGrid, blkGrid, waterGrid, valid);
            if (v2Counts != null) {
                validCount = v2Counts[0];
                queriedCells = v2Counts[1];
                if (queriedCells == 0) {
                    return new TileBuildResult(tileKey, dim, tier, rx, rz, null, true, false, false, cutSig);
                }
            }
        }

        // PRIORITY 3: Per-column DhApiTerrainDataRepo (handles partially-downsampled quadtree levels)
        if (validCount == 0) {
            queriedCells = 0;
            for (int gz = 0; gz < gridRes; gz++) {
                int wz = baseZ + gz * cell + (cell >> 1);
                int cz = wz >> 4;
                for (int gx = 0; gx < gridRes; gx++) {
                    int wx = baseX + gx * cell + (cell >> 1);
                    if (wx >= innerMinX && wx < innerMaxX && wz >= innerMinZ && wz < innerMaxZ) {
                        continue;
                    }
                    int cx = wx >> 4;
                    // S4 fix: cull Tier 1 strictly by actual captured Tier 0 chunks (never punch void holes!)
                    if (tier == 1 && nearOcc.contains(packChunkCol(cx, cz))) {
                        continue;
                    }
                    queriedCells++;

                    Object res = mGetColumnDataAtBlockPos.invoke(terrainRepo, level, wx, wz, localSoftCache);
                    if (res == null || !Boolean.TRUE.equals(fResultSuccess.get(res))) continue;
                    Object[] pts = (Object[]) fResultPayload.get(res);
                    if (pts == null || pts.length == 0) continue;

                    Object topPt = null;
                    int bestY = Integer.MIN_VALUE;
                    for (Object pt : pts) {
                        if (pt == null) continue;
                        Object bs = fPtBlockState.get(pt);
                        if (bs == null || isBlockStateAir(bs)) continue;
                        int ty = fPtTopY.getInt(pt);
                        if (ty > bestY) {
                            bestY = ty;
                            topPt = pt;
                        }
                    }
                    if (topPt == null) continue;

                    int idx = gz * gridRes + gx;
                    int ty = fPtTopY.getInt(topPt);
                    int by = fPtBottomY.getInt(topPt);
                    int skyL = Math.max(0, Math.min(15, fPtSkyLight.getInt(topPt)));
                    int blkL = Math.max(0, Math.min(15, fPtBlockLight.getInt(topPt)));
                    Object topBs = fPtBlockState.get(topPt);
                    int rawRgb = resolveColumnColor(level, topBs, fPtBiome.get(topPt), wx, ty, wz);

                    topY[idx] = ty;
                    bottomY[idx] = Math.min(by, ty - 1);
                    rgbGrid[idx] = rawRgb & 0xFFFFFF;
                    skyGrid[idx] = (byte) skyL;
                    blkGrid[idx] = (byte) blkL;
                    waterGrid[idx] = isWaterBlockState(topBs);
                    valid[idx] = true;
                    validCount++;
                }
            }
        }

        if (validCount == 0) {
            return new TileBuildResult(tileKey, dim, tier, rx, rz, null, queriedCells == 0, false, false, cutSig);
        }

        // Watertight round-to-nearest height quantization on far tiers (T4=2, T5=4, T6=8; skip water so sea level stays exact!)
        // Round-to-nearest keeps sea-level beaches (y=63 -> 64) above water while merging top quads & cliff skirts ~60-70%!
        if (tier >= 4) {
            final int half = (tier == 4) ? 1 : ((tier == 5) ? 2 : 4);
            final int yMask = (tier == 4) ? ~1 : ((tier == 5) ? ~3 : ~7);
            for (int i = 0; i < gridCells; i++) {
                if (valid[i] && !waterGrid[i]) {
                    topY[i] = (topY[i] + half) & yMask;
                    if (bottomY[i] >= topY[i]) bottomY[i] = topY[i] - 1;
                }
            }
        }

        boolean partialCoverage = (queriedCells >= 16) && (validCount * 100 < queriedCells * 85);

        // #6: Publish this tile's 4 outer border ground height & water strips and query already-built same-tier neighbors
        TileBorderHeights myBorders = TileBorderHeights.fromGrid(gridRes, topY, subTopY, valid, subValid, waterGrid);
        if (waveEpoch == configEpoch.get() && dim == currentDim && !shutdownFlag.get()) {
            tileBorderCache.put(tileKey, myBorders);
        }
        TileBorderHeights northNbr = tileBorderCache.get(packTileKey(dim, tier, rx, rz - 1));
        TileBorderHeights southNbr = tileBorderCache.get(packTileKey(dim, tier, rx, rz + 1));
        TileBorderHeights westNbr = tileBorderCache.get(packTileKey(dim, tier, rx - 1, rz));
        TileBorderHeights eastNbr = tileBorderCache.get(packTileKey(dim, tier, rx + 1, rz));

        // B10: Bake 3-level discrete valley crease AO into top-face merge RGB (zero extra tris/wire/shader cost!)
        // P4: Per-tier relaxed color/light quantization ONLY in merge keys preserves exact 24-bit output RGB while cutting T2-T6 tris 35-50%!
        final int rgbMergeMask = (tier <= 1) ? 0xFCFCFC : ((tier <= 3) ? 0xF8F8F8 : 0xF0F0F0);
        final int skyMask = (tier <= 1) ? 0x0F : 0x0C;
        int[] topRgbAo = new int[gridCells];
        int[] topMergeKey = new int[gridCells];
        for (int gz = 0; gz < gridRes; gz++) {
            for (int gx = 0; gx < gridRes; gx++) {
                int idx = gz * gridRes + gx;
                if (!valid[idx]) continue;
                int y = topY[idx];
                int raw = rgbGrid[idx];
                if (!waterGrid[idx]) {
                    int higher = 0;
                    if (gz > 0 && valid[idx - gridRes] && topY[idx - gridRes] >= y + 2) higher++;
                    if (gz + 1 < gridRes && valid[idx + gridRes] && topY[idx + gridRes] >= y + 2) higher++;
                    if (gx > 0 && valid[idx - 1] && topY[idx - 1] >= y + 2) higher++;
                    if (gx + 1 < gridRes && valid[idx + 1] && topY[idx + 1] >= y + 2) higher++;
                    if (higher > 0) {
                        float ao = (higher >= 3) ? 0.86f : 0.94f;
                        int ar = clampByte(Math.round(((raw >> 16) & 0xFF) * ao));
                        int ag = clampByte(Math.round(((raw >> 8) & 0xFF) * ao));
                        int ab = clampByte(Math.round((raw & 0xFF) * ao));
                        raw = (ar << 16) | (ag << 8) | ab;
                    }
                }
                topRgbAo[idx] = raw;
                topMergeKey[idx] = roundRgbMask(raw, rgbMergeMask);
            }
        }

        CompactQuadBuilder qb = new CompactQuadBuilder(validCount * 2);
        boolean[] visited = new boolean[gridCells];

        // 1. Layer 0: 2D Greedy Top-Face Meshing (coplanar +-0.01m overlap removed now that border skirts seal seams!)
        for (int gz = 0; gz < gridRes; gz++) {
            for (int gx = 0; gx < gridRes; gx++) {
                int idx = gz * gridRes + gx;
                if (!valid[idx] || visited[idx]) continue;
                int y = topY[idx];
                int mk = topMergeKey[idx];
                int rgb = topRgbAo[idx];
                int sky = skyGrid[idx] & skyMask;
                int blk = quantizeBlockLightForTier(blkGrid[idx], tier);
                byte tex = (tier >= 4) ? 0 : topTexGrid[idx];
                boolean isW = waterGrid[idx];

                int w = 1;
                while (gx + w < gridRes) {
                    int n = gz * gridRes + (gx + w);
                    if (!valid[n] || visited[n] || topY[n] != y || topMergeKey[n] != mk
                            || (skyGrid[n] & skyMask) != sky
                            || quantizeBlockLightForTier(blkGrid[n], tier) != blk
                            || ((tier >= 4) ? 0 : topTexGrid[n]) != tex
                            || waterGrid[n] != isW) {
                        break;
                    }
                    w++;
                }
                int h = 1;
                outerH:
                while (gz + h < gridRes) {
                    for (int k = 0; k < w; k++) {
                        int n = (gz + h) * gridRes + (gx + k);
                        if (!valid[n] || visited[n] || topY[n] != y || topMergeKey[n] != mk
                                || (skyGrid[n] & skyMask) != sky
                                || quantizeBlockLightForTier(blkGrid[n], tier) != blk
                                || ((tier >= 4) ? 0 : topTexGrid[n]) != tex
                                || waterGrid[n] != isW) {
                            break outerH;
                        }
                    }
                    h++;
                }
                for (int dz = 0; dz < h; dz++) {
                    for (int dx = 0; dx < w; dx++) {
                        visited[(gz + dz) * gridRes + (gx + dx)] = true;
                    }
                }

                int x0 = gx * cell;
                int x1 = (gx + w) * cell;
                int z0 = gz * cell;
                int z1 = (gz + h) * cell;
                int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                int fTop = isW ? 0x80 : 0;

                qb.addQuad(
                        x0, y, z0, fTop,
                        x0, y, z1, fTop,
                        x1, y, z1, fTop,
                        x1, y, z0, fTop,
                        rgb, tex & 0xFF, packedLight);
            }
        }

        // 1b. Layer 1 (#1 Multi-Slice): 2D Greedy Sub-Surface Quads (T1-2 Overworld, T1-3 Nether + Nether floor skirts!)
        if (wantSubLayer) {
            java.util.Arrays.fill(visited, false);
            for (int gz = 0; gz < gridRes; gz++) {
                for (int gx = 0; gx < gridRes; gx++) {
                    int idx = gz * gridRes + gx;
                    if (!subValid[idx] || visited[idx]) continue;
                    int y = subTopY[idx];
                    int rgb = subRgb[idx];
                    int mk = roundRgbMask(rgb, rgbMergeMask);
                    byte sky = subSky[idx];
                    byte blk = subBlk[idx];
                    byte tex = subTopTex[idx];

                    int w = 1;
                    while (gx + w < gridRes) {
                        int n = gz * gridRes + (gx + w);
                        if (!subValid[n] || visited[n] || subTopY[n] != y || roundRgbMask(subRgb[n], rgbMergeMask) != mk
                                || subSky[n] != sky || subBlk[n] != blk || subTopTex[n] != tex) {
                            break;
                        }
                        w++;
                    }
                    int h = 1;
                    outerSubH:
                    while (gz + h < gridRes) {
                        for (int k = 0; k < w; k++) {
                            int n = (gz + h) * gridRes + (gx + k);
                            if (!subValid[n] || visited[n] || subTopY[n] != y || roundRgbMask(subRgb[n], rgbMergeMask) != mk
                                    || subSky[n] != sky || subBlk[n] != blk || subTopTex[n] != tex) {
                                break outerSubH;
                            }
                        }
                        h++;
                    }
                    for (int dz = 0; dz < h; dz++) {
                        for (int dx = 0; dx < w; dx++) {
                            visited[(gz + dz) * gridRes + (gx + dx)] = true;
                        }
                    }
                    int x0 = gx * cell;
                    int x1 = (gx + w) * cell;
                    int z0 = gz * cell;
                    int z1 = (gz + h) * cell;
                    int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                    qb.addQuad(
                            x0, y, z0, 0,
                            x0, y, z1, 0,
                            x1, y, z1, 0,
                            x1, y, z0, 0,
                            rgb, tex & 0xFF, packedLight);
                }
            }
            // 1D greedy-merged downward side skirts on Layer 1 (sub-surface floor under trees/overhangs & Nether caverns)
            // in ALL dimensions so sloped forest floors stay 100% solid without per-cell quad bloat!
            int subMaxDrop = 48;
            int subBorderSkirt = 24;
            // +Z and -Z Layer 1 skirts (merge runs along gx)
            for (int gz = 0; gz < gridRes; gz++) {
                int z0 = gz * cell, z1 = z0 + cell;
                int gx = 0;
                while (gx < gridRes) {
                    int idx = gz * gridRes + gx;
                    if (!subValid[idx]) { gx++; continue; }
                    int y = subTopY[idx];
                    int sNy = resolveSubNeighborY(gx, gz + 1, gridRes, topY, subTopY, valid, subValid, southNbr, y, subBorderSkirt, 0);
                    if (y - sNy < 1) { gx++; continue; }
                    int yb = Math.max(sNy, y - subMaxDrop);
                    int rgb = subRgb[idx];
                    int mk = roundRgbMask(rgb, rgbMergeMask);
                    int pl = ((subSky[idx] & 0xF) << 4) | (subBlk[idx] & 0xF);
                    int tex = (tier >= 4) ? 0 : (subTopTex[idx] & 0xFF);
                    int run = 1;
                    while (gx + run < gridRes) {
                        int nIdx = gz * gridRes + (gx + run);
                        if (!subValid[nIdx] || subTopY[nIdx] != y || roundRgbMask(subRgb[nIdx], rgbMergeMask) != mk
                                || (((subSky[nIdx] & 0xF) << 4) | (subBlk[nIdx] & 0xF)) != pl
                                || ((tier >= 4) ? 0 : (subTopTex[nIdx] & 0xFF)) != tex) break;
                        int nNy = resolveSubNeighborY(gx + run, gz + 1, gridRes, topY, subTopY, valid, subValid, southNbr, y, subBorderSkirt, 0);
                        if (y - nNy < 1 || Math.max(nNy, y - subMaxDrop) != yb) break;
                        run++;
                    }
                    qb.addSkirtQuad(gx * cell, y, z1, gx * cell, yb, z1, (gx + run) * cell, yb, z1, (gx + run) * cell, y, z1, 2, rgb, tex, pl);
                    gx += run;
                }
                gx = 0;
                while (gx < gridRes) {
                    int idx = gz * gridRes + gx;
                    if (!subValid[idx]) { gx++; continue; }
                    int y = subTopY[idx];
                    int nNy0 = resolveSubNeighborY(gx, gz - 1, gridRes, topY, subTopY, valid, subValid, northNbr, y, subBorderSkirt, 1);
                    if (y - nNy0 < 1) { gx++; continue; }
                    int yb = Math.max(nNy0, y - subMaxDrop);
                    int rgb = subRgb[idx];
                    int mk = roundRgbMask(rgb, rgbMergeMask);
                    int pl = ((subSky[idx] & 0xF) << 4) | (subBlk[idx] & 0xF);
                    int tex = (tier >= 4) ? 0 : (subTopTex[idx] & 0xFF);
                    int run = 1;
                    while (gx + run < gridRes) {
                        int nIdx = gz * gridRes + (gx + run);
                        if (!subValid[nIdx] || subTopY[nIdx] != y || roundRgbMask(subRgb[nIdx], rgbMergeMask) != mk
                                || (((subSky[nIdx] & 0xF) << 4) | (subBlk[nIdx] & 0xF)) != pl
                                || ((tier >= 4) ? 0 : (subTopTex[nIdx] & 0xFF)) != tex) break;
                        int nNy = resolveSubNeighborY(gx + run, gz - 1, gridRes, topY, subTopY, valid, subValid, northNbr, y, subBorderSkirt, 1);
                        if (y - nNy < 1 || Math.max(nNy, y - subMaxDrop) != yb) break;
                        run++;
                    }
                    qb.addSkirtQuad((gx + run) * cell, y, z0, (gx + run) * cell, yb, z0, gx * cell, yb, z0, gx * cell, y, z0, 3, rgb, tex, pl);
                    gx += run;
                }
            }
            // +X and -X Layer 1 skirts (merge runs along gz)
            for (int gx = 0; gx < gridRes; gx++) {
                int x0 = gx * cell, x1 = x0 + cell;
                int gz = 0;
                while (gz < gridRes) {
                    int idx = gz * gridRes + gx;
                    if (!subValid[idx]) { gz++; continue; }
                    int y = subTopY[idx];
                    int eNy0 = resolveSubNeighborY(gx + 1, gz, gridRes, topY, subTopY, valid, subValid, eastNbr, y, subBorderSkirt, 2);
                    if (y - eNy0 < 1) { gz++; continue; }
                    int yb = Math.max(eNy0, y - subMaxDrop);
                    int rgb = subRgb[idx];
                    int mk = roundRgbMask(rgb, rgbMergeMask);
                    int pl = ((subSky[idx] & 0xF) << 4) | (subBlk[idx] & 0xF);
                    int tex = (tier >= 4) ? 0 : (subTopTex[idx] & 0xFF);
                    int run = 1;
                    while (gz + run < gridRes) {
                        int nIdx = (gz + run) * gridRes + gx;
                        if (!subValid[nIdx] || subTopY[nIdx] != y || roundRgbMask(subRgb[nIdx], rgbMergeMask) != mk
                                || (((subSky[nIdx] & 0xF) << 4) | (subBlk[nIdx] & 0xF)) != pl
                                || ((tier >= 4) ? 0 : (subTopTex[nIdx] & 0xFF)) != tex) break;
                        int nNy = resolveSubNeighborY(gx + 1, gz + run, gridRes, topY, subTopY, valid, subValid, eastNbr, y, subBorderSkirt, 2);
                        if (y - nNy < 1 || Math.max(nNy, y - subMaxDrop) != yb) break;
                        run++;
                    }
                    qb.addSkirtQuad(x1, y, (gz + run) * cell, x1, yb, (gz + run) * cell, x1, yb, gz * cell, x1, y, gz * cell, 4, rgb, tex, pl);
                    gz += run;
                }
                gz = 0;
                while (gz < gridRes) {
                    int idx = gz * gridRes + gx;
                    if (!subValid[idx]) { gz++; continue; }
                    int y = subTopY[idx];
                    int wNy0 = resolveSubNeighborY(gx - 1, gz, gridRes, topY, subTopY, valid, subValid, westNbr, y, subBorderSkirt, 3);
                    if (y - wNy0 < 1) { gz++; continue; }
                    int yb = Math.max(wNy0, y - subMaxDrop);
                    int rgb = subRgb[idx];
                    int mk = roundRgbMask(rgb, rgbMergeMask);
                    int pl = ((subSky[idx] & 0xF) << 4) | (subBlk[idx] & 0xF);
                    int tex = (tier >= 4) ? 0 : (subTopTex[idx] & 0xFF);
                    int run = 1;
                    while (gz + run < gridRes) {
                        int nIdx = (gz + run) * gridRes + gx;
                        if (!subValid[nIdx] || subTopY[nIdx] != y || roundRgbMask(subRgb[nIdx], rgbMergeMask) != mk
                                || (((subSky[nIdx] & 0xF) << 4) | (subBlk[nIdx] & 0xF)) != pl
                                || ((tier >= 4) ? 0 : (subTopTex[nIdx] & 0xFF)) != tex) break;
                        int nNy = resolveSubNeighborY(gx - 1, gz + run, gridRes, topY, subTopY, valid, subValid, westNbr, y, subBorderSkirt, 3);
                        if (y - nNy < 1 || Math.max(nNy, y - subMaxDrop) != yb) break;
                        run++;
                    }
                    qb.addSkirtQuad(x0, y, gz * cell, x0, yb, gz * cell, x0, yb, (gz + run) * cell, x0, y, (gz + run) * cell, 5, rgb, tex, pl);
                    gz += run;
                }
            }
        }

        // 2. 1D Greedy Cliff-Skirt Merging: full vertical side walls on EVERY >=1 block step across all tiers
        //    (eliminates see-through sky slits on slopes, cliffs, tree-to-ground transitions & tile borders!)
        int borderSkirt = (tier == 1) ? 28 : (tier == 2 ? 32 : (tier == 3 ? 36 : (tier == 4 ? 42 : 48)));
        int maxInteriorDrop = 96;
        int minStep = 1;

        // +Z (normalIdx=2) and -Z (normalIdx=3) faces (merge runs along gx)
        for (int gz = 0; gz < gridRes; gz++) {
            int z0 = gz * cell;
            int z1 = z0 + cell;
            // +Z face
            int gx = 0;
            while (gx < gridRes) {
                int idx = gz * gridRes + gx;
                if (!valid[idx]) { gx++; continue; }
                int y = topY[idx];
                int ny = resolveSouthNeighborY(gx, gz, gridRes, topY, bottomY, subTopY, valid, subValid, waterGrid, southNbr, y, borderSkirt);
                if (y - ny < minStep) { gx++; continue; }
                int yb = Math.max(ny, y - maxInteriorDrop);
                int rgb = rgbGrid[idx];
                int mk = roundRgbMask(rgb, rgbMergeMask);
                int sky = skyGrid[idx] & skyMask;
                int blk = quantizeBlockLightForTier(blkGrid[idx], tier);
                byte tex = (tier >= 4) ? 0 : sideTexGrid[idx];
                boolean isW = waterGrid[idx];
                int run = 1;
                while (gx + run < gridRes) {
                    int nIdx = gz * gridRes + (gx + run);
                    if (!valid[nIdx] || topY[nIdx] != y || roundRgbMask(rgbGrid[nIdx], rgbMergeMask) != mk
                            || (skyGrid[nIdx] & skyMask) != sky
                            || quantizeBlockLightForTier(blkGrid[nIdx], tier) != blk
                            || ((tier >= 4) ? 0 : sideTexGrid[nIdx]) != tex
                            || waterGrid[nIdx] != isW) break;
                    int nNy = resolveSouthNeighborY(gx + run, gz, gridRes, topY, bottomY, subTopY, valid, subValid, waterGrid, southNbr, y, borderSkirt);
                    if (y - nNy < minStep || Math.max(nNy, y - maxInteriorDrop) != yb) break;
                    run++;
                }
                int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                int x0 = gx * cell;
                int x1 = (gx + run) * cell;
                qb.addSkirtQuad(x0, y, z1, x0, yb, z1, x1, yb, z1, x1, y, z1, encodeSkirtFaceFlags(2, isW), rgb, tex & 0xFF, packedLight);
                gx += run;
            }
            // -Z face
            gx = 0;
            while (gx < gridRes) {
                int idx = gz * gridRes + gx;
                if (!valid[idx]) { gx++; continue; }
                int y = topY[idx];
                int ny = resolveNorthNeighborY(gx, gz, gridRes, topY, bottomY, subTopY, valid, subValid, waterGrid, northNbr, y, borderSkirt);
                if (y - ny < minStep) { gx++; continue; }
                int yb = Math.max(ny, y - maxInteriorDrop);
                int rgb = rgbGrid[idx];
                int mk = roundRgbMask(rgb, rgbMergeMask);
                int sky = skyGrid[idx] & skyMask;
                int blk = quantizeBlockLightForTier(blkGrid[idx], tier);
                byte tex = (tier >= 4) ? 0 : sideTexGrid[idx];
                boolean isW = waterGrid[idx];
                int run = 1;
                while (gx + run < gridRes) {
                    int nIdx = gz * gridRes + (gx + run);
                    if (!valid[nIdx] || topY[nIdx] != y || roundRgbMask(rgbGrid[nIdx], rgbMergeMask) != mk
                            || (skyGrid[nIdx] & skyMask) != sky
                            || quantizeBlockLightForTier(blkGrid[nIdx], tier) != blk
                            || ((tier >= 4) ? 0 : sideTexGrid[nIdx]) != tex
                            || waterGrid[nIdx] != isW) break;
                    int nNy = resolveNorthNeighborY(gx + run, gz, gridRes, topY, bottomY, subTopY, valid, subValid, waterGrid, northNbr, y, borderSkirt);
                    if (y - nNy < minStep || Math.max(nNy, y - maxInteriorDrop) != yb) break;
                    run++;
                }
                int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                int x0 = gx * cell;
                int x1 = (gx + run) * cell;
                qb.addSkirtQuad(x1, y, z0, x1, yb, z0, x0, yb, z0, x0, y, z0, encodeSkirtFaceFlags(3, isW), rgb, tex & 0xFF, packedLight);
                gx += run;
            }
        }

        // +X (normalIdx=4) and -X (normalIdx=5) faces (merge runs along gz)
        for (int gx = 0; gx < gridRes; gx++) {
            int x0 = gx * cell;
            int x1 = x0 + cell;
            // +X face
            int gz = 0;
            while (gz < gridRes) {
                int idx = gz * gridRes + gx;
                if (!valid[idx]) { gz++; continue; }
                int y = topY[idx];
                int ny = resolveEastNeighborY(gx, gz, gridRes, topY, bottomY, subTopY, valid, subValid, waterGrid, eastNbr, y, borderSkirt);
                if (y - ny < minStep) { gz++; continue; }
                int yb = Math.max(ny, y - maxInteriorDrop);
                int rgb = rgbGrid[idx];
                int mk = roundRgbMask(rgb, rgbMergeMask);
                int sky = skyGrid[idx] & skyMask;
                int blk = quantizeBlockLightForTier(blkGrid[idx], tier);
                byte tex = (tier >= 4) ? 0 : sideTexGrid[idx];
                boolean isW = waterGrid[idx];
                int run = 1;
                while (gz + run < gridRes) {
                    int nIdx = (gz + run) * gridRes + gx;
                    if (!valid[nIdx] || topY[nIdx] != y || roundRgbMask(rgbGrid[nIdx], rgbMergeMask) != mk
                            || (skyGrid[nIdx] & skyMask) != sky
                            || quantizeBlockLightForTier(blkGrid[nIdx], tier) != blk
                            || ((tier >= 4) ? 0 : sideTexGrid[nIdx]) != tex
                            || waterGrid[nIdx] != isW) break;
                    int nNy = resolveEastNeighborY(gx, gz + run, gridRes, topY, bottomY, subTopY, valid, subValid, waterGrid, eastNbr, y, borderSkirt);
                    if (y - nNy < minStep || Math.max(nNy, y - maxInteriorDrop) != yb) break;
                    run++;
                }
                int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                int z0 = gz * cell;
                int z1 = (gz + run) * cell;
                qb.addSkirtQuad(x1, y, z1, x1, yb, z1, x1, yb, z0, x1, y, z0, encodeSkirtFaceFlags(4, isW), rgb, tex & 0xFF, packedLight);
                gz += run;
            }
            // -X face
            gz = 0;
            while (gz < gridRes) {
                int idx = gz * gridRes + gx;
                if (!valid[idx]) { gz++; continue; }
                int y = topY[idx];
                int ny = resolveWestNeighborY(gx, gz, gridRes, topY, bottomY, subTopY, valid, subValid, waterGrid, westNbr, y, borderSkirt);
                if (y - ny < minStep) { gz++; continue; }
                int yb = Math.max(ny, y - maxInteriorDrop);
                int rgb = rgbGrid[idx];
                int mk = roundRgbMask(rgb, rgbMergeMask);
                int sky = skyGrid[idx] & skyMask;
                int blk = quantizeBlockLightForTier(blkGrid[idx], tier);
                byte tex = (tier >= 4) ? 0 : sideTexGrid[idx];
                boolean isW = waterGrid[idx];
                int run = 1;
                while (gz + run < gridRes) {
                    int nIdx = (gz + run) * gridRes + gx;
                    if (!valid[nIdx] || topY[nIdx] != y || roundRgbMask(rgbGrid[nIdx], rgbMergeMask) != mk
                            || (skyGrid[nIdx] & skyMask) != sky
                            || quantizeBlockLightForTier(blkGrid[nIdx], tier) != blk
                            || ((tier >= 4) ? 0 : sideTexGrid[nIdx]) != tex
                            || waterGrid[nIdx] != isW) break;
                    int nNy = resolveWestNeighborY(gx, gz + run, gridRes, topY, bottomY, subTopY, valid, subValid, waterGrid, westNbr, y, borderSkirt);
                    if (y - nNy < minStep || Math.max(nNy, y - maxInteriorDrop) != yb) break;
                    run++;
                }
                int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                int z0 = gz * cell;
                int z1 = (gz + run) * cell;
                qb.addSkirtQuad(x0, y, z0, x0, yb, z0, x0, yb, z1, x0, y, z1, encodeSkirtFaceFlags(5, isW), rgb, tex & 0xFF, packedLight);
                gz += run;
            }
        }

        if (qb.quadCount == 0) {
            return new TileBuildResult(tileKey, dim, tier, rx, rz, null, true, false, false, cutSig);
        }
        byte[] frame = encodeDhLodCompactQuads(dim, tier, rx, rz, qb.rawBytes, qb.quadCount);
        return new TileBuildResult(tileKey, dim, tier, rx, rz, frame, false, false, partialCoverage, cutSig);
    }

    private static int quantizeBlockLightForTier(byte rawBlk, int tier) {
        int b = rawBlk & 0x0F;
        if (tier <= 1) return b;
        return (b < 4) ? 0 : (b & 0x0C);
    }

    private static int roundRgbMask(int rgb, int mask) {
        int step = (~mask) & 0xFF;
        int half = (step + 1) >> 1;
        int r = Math.min(255, ((rgb >> 16) & 0xFF) + half) & (mask >>> 16);
        int g = Math.min(255, ((rgb >> 8) & 0xFF) + half) & ((mask >>> 8) & 0xFF);
        int b = Math.min(255, (rgb & 0xFF) + half) & (mask & 0xFF);
        return (r << 16) | (g << 8) | b;
    }

    // B4 fix: on missing/ring-edge neighbors drop full (y - borderSkirt) to seal ring seams cleanly;
    // only clamp by bottomY when subValid[idx] is true (actual overhang/tree with air underneath!).
    private static int clampSkirtForOverhang(int idx, int ny, int y, int borderSkirt, int[] bottomY, boolean[] subValid) {
        if (subValid != null && subValid[idx]) {
            return Math.max(ny, bottomY[idx]);
        }
        return ny;
    }

    /// Returns the solid ground elevation of neighbor `nIdx`:
    /// - Open ground bordering a tree canopy (`subValid[nIdx]`) drops down to the forest floor (`subTopY[nIdx]`).
    /// - Land bordering same-Y water drops 1 block (`topY[nIdx] - 1`) to seal coastal banks under lowered `-1/9m` water!
    /// - Water bordering a missing `nearOcc`/tile-edge neighbor never drops a 28-48 block solid blue curtain!
    private static int effectiveNeighborGroundY(
            int idx, int nIdx, int[] topY, int[] subTopY, boolean[] valid, boolean[] subValid, boolean[] waterGrid, int fallbackY) {
        if (!valid[nIdx]) {
            return (waterGrid != null && waterGrid[idx]) ? topY[idx] : fallbackY;
        }
        boolean curIsOverhang = (subValid != null && subValid[idx]);
        if (!curIsOverhang && subValid != null && subValid[nIdx] && subTopY != null) {
            return Math.min(topY[nIdx], subTopY[nIdx]);
        }
        if (waterGrid != null && !waterGrid[idx] && waterGrid[nIdx]) {
            return topY[nIdx] - 1;
        }
        return topY[nIdx];
    }

    private static int resolveSubNeighborY(
            int ngx, int ngz, int gridRes, int[] topY, int[] subTopY, boolean[] valid, boolean[] subValid,
            TileBorderHeights nbrBorder, int y, int borderSkirt, int dir) {
        if (ngx >= 0 && ngx < gridRes && ngz >= 0 && ngz < gridRes) {
            int nIdx = ngz * gridRes + ngx;
            if (subValid != null && subValid[nIdx]) return subTopY[nIdx];
            if (valid[nIdx]) return topY[nIdx];
            return y - borderSkirt;
        }
        if (nbrBorder != null) {
            int nY;
            if (dir == 0) nY = nbrBorder.sampleNorth(ngx, gridRes);
            else if (dir == 1) nY = nbrBorder.sampleSouth(ngx, gridRes);
            else if (dir == 2) nY = nbrBorder.sampleWest(ngz, gridRes);
            else nY = nbrBorder.sampleEast(ngz, gridRes);
            if (nY != Integer.MIN_VALUE) return nY;
        }
        return y - borderSkirt;
    }

    private static int resolveSouthNeighborY(
            int gx, int gz, int gridRes, int[] topY, int[] bottomY, int[] subTopY, boolean[] valid, boolean[] subValid,
            boolean[] waterGrid, TileBorderHeights southNbr, int y, int borderSkirt) {
        int idx = gz * gridRes + gx;
        if (gz + 1 < gridRes) {
            int raw = effectiveNeighborGroundY(idx, idx + gridRes, topY, subTopY, valid, subValid, waterGrid, y - borderSkirt);
            return clampSkirtForOverhang(idx, raw, y, borderSkirt, bottomY, subValid);
        }
        if (southNbr != null) {
            int nY = southNbr.sampleNorth(gx, gridRes);
            if (nY != Integer.MIN_VALUE) {
                if (waterGrid != null && !waterGrid[idx] && southNbr.sampleNorthWater(gx, gridRes)) nY -= 1;
                return clampSkirtForOverhang(idx, nY, y, borderSkirt, bottomY, subValid);
            }
        }
        if (waterGrid != null && waterGrid[idx]) return y;
        return clampSkirtForOverhang(idx, y - borderSkirt, y, borderSkirt, bottomY, subValid);
    }

    private static int resolveNorthNeighborY(
            int gx, int gz, int gridRes, int[] topY, int[] bottomY, int[] subTopY, boolean[] valid, boolean[] subValid,
            boolean[] waterGrid, TileBorderHeights northNbr, int y, int borderSkirt) {
        int idx = gz * gridRes + gx;
        if (gz - 1 >= 0) {
            int raw = effectiveNeighborGroundY(idx, idx - gridRes, topY, subTopY, valid, subValid, waterGrid, y - borderSkirt);
            return clampSkirtForOverhang(idx, raw, y, borderSkirt, bottomY, subValid);
        }
        if (northNbr != null) {
            int nY = northNbr.sampleSouth(gx, gridRes);
            if (nY != Integer.MIN_VALUE) {
                if (waterGrid != null && !waterGrid[idx] && northNbr.sampleSouthWater(gx, gridRes)) nY -= 1;
                return clampSkirtForOverhang(idx, nY, y, borderSkirt, bottomY, subValid);
            }
        }
        if (waterGrid != null && waterGrid[idx]) return y;
        return clampSkirtForOverhang(idx, y - borderSkirt, y, borderSkirt, bottomY, subValid);
    }

    private static int resolveEastNeighborY(
            int gx, int gz, int gridRes, int[] topY, int[] bottomY, int[] subTopY, boolean[] valid, boolean[] subValid,
            boolean[] waterGrid, TileBorderHeights eastNbr, int y, int borderSkirt) {
        int idx = gz * gridRes + gx;
        if (gx + 1 < gridRes) {
            int raw = effectiveNeighborGroundY(idx, idx + 1, topY, subTopY, valid, subValid, waterGrid, y - borderSkirt);
            return clampSkirtForOverhang(idx, raw, y, borderSkirt, bottomY, subValid);
        }
        if (eastNbr != null) {
            int nY = eastNbr.sampleWest(gz, gridRes);
            if (nY != Integer.MIN_VALUE) {
                if (waterGrid != null && !waterGrid[idx] && eastNbr.sampleWestWater(gz, gridRes)) nY -= 1;
                return clampSkirtForOverhang(idx, nY, y, borderSkirt, bottomY, subValid);
            }
        }
        if (waterGrid != null && waterGrid[idx]) return y;
        return clampSkirtForOverhang(idx, y - borderSkirt, y, borderSkirt, bottomY, subValid);
    }

    private static int resolveWestNeighborY(
            int gx, int gz, int gridRes, int[] topY, int[] bottomY, int[] subTopY, boolean[] valid, boolean[] subValid,
            boolean[] waterGrid, TileBorderHeights westNbr, int y, int borderSkirt) {
        int idx = gz * gridRes + gx;
        if (gx - 1 >= 0) {
            int raw = effectiveNeighborGroundY(idx, idx - 1, topY, subTopY, valid, subValid, waterGrid, y - borderSkirt);
            return clampSkirtForOverhang(idx, raw, y, borderSkirt, bottomY, subValid);
        }
        if (westNbr != null) {
            int nY = westNbr.sampleEast(gz, gridRes);
            if (nY != Integer.MIN_VALUE) {
                if (waterGrid != null && !waterGrid[idx] && westNbr.sampleEastWater(gz, gridRes)) nY -= 1;
                return clampSkirtForOverhang(idx, nY, y, borderSkirt, bottomY, subValid);
            }
        }
        if (waterGrid != null && waterGrid[idx]) return y;
        return clampSkirtForOverhang(idx, y - borderSkirt, y, borderSkirt, bottomY, subValid);
    }

    /**
     * Rank #1 + #5 + #7 + P3 + B7 + B9:
     * - Zero-reflection raw `textureSetPaletteIndices` + `texturePalette` + global `setIdToSlotsCache` (eliminates 8-thread global lock storm!)
     * - 2x2 stratified downsampling (median height, class-separated land/water RGB averaging, footprint max(blockLight) for night glow!)
     * - Blue-dominant water guard so ice/glaciers/GTNH glass roofs never get crushed by Beer-Lambert navy absorption!
     */
    private int[] trySampleColumnRenderSource(
            Object fullDataProvider,
            Object level,
            int dim,
            int tier,
            int rx,
            int rz,
            int gridRes,
            int cell,
            int baseX,
            int baseZ,
            Set<Long> nearOcc,
            int innerMinX,
            int innerMaxX,
            int innerMinZ,
            int innerMaxZ,
            int[] topY,
            int[] bottomY,
            int[] rgbGrid,
            byte[] skyGrid,
            byte[] blkGrid,
            byte[] topTexGrid,
            byte[] sideTexGrid,
            boolean[] waterGrid,
            boolean[] valid,
            int[] subTopY,
            int[] subRgb,
            byte[] subSky,
            byte[] subBlk,
            byte[] subTopTex,
            boolean[] subValid) {
        // Ultra (128x128 = 2x2 child sections) & Max <=8x8 (256x256 = 4x4 child sections on T6):
        // Stitch `subDiv x subDiv` child DH sections, seamlessly falling back per-subtile to parent `5 + tier`!
        if (gridRes > GRID_RES_HIGH && tier >= 2) {
            final int subDiv = gridRes / 64; // 2 for 128x128, 4 for 256x256
            final int detailDelta = (subDiv == 4) ? 2 : 1;
            if (5 + tier - detailDelta >= 6) {
                int totalValid = 0;
                int totalQueried = 0;
                boolean anyRead = false;
                boolean anyMissing = false;
                int missingSubMask = 0;
                final byte childDetail = (byte) (5 + tier - detailDelta);
                final int parentSubSpan = 64 / subDiv; // 32 for 2x2, 16 for 4x4
                for (int subZ = 0; subZ < subDiv; subZ++) {
                    for (int subX = 0; subX < subDiv; subX++) {
                        int gxOff = subX * 64;
                        int gzOff = subZ * 64;
                        int qMinX = baseX + gxOff * cell;
                        int qMaxX = qMinX + 64 * cell;
                        int qMinZ = baseZ + gzOff * cell;
                        int qMaxZ = qMinZ + 64 * cell;
                        if (qMinX >= innerMinX && qMaxX <= innerMaxX && qMinZ >= innerMinZ && qMaxZ <= innerMaxZ) {
                            continue;
                        }
                        int[] qRes = sampleSingleCrsSection(
                                fullDataProvider, level, dim, tier, childDetail, rx * subDiv + subX, rz * subDiv + subZ,
                                gridRes, cell, baseX, baseZ, gxOff, gzOff, 64, 64, 0, 0, 64,
                                nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ,
                                topY, bottomY, rgbGrid, skyGrid, blkGrid, topTexGrid, sideTexGrid, waterGrid, valid,
                                subTopY, subRgb, subSky, subBlk, subTopTex, subValid);
                        if (qRes == null) {
                            missingSubMask |= (1 << (subZ * subDiv + subX));
                        } else {
                            totalValid += qRes[0];
                            totalQueried += qRes[1];
                            if (qRes[2] != 0) anyRead = true;
                        }
                    }
                }
                if (missingSubMask != 0) {
                    // P1-1.7: Fetch & transform parent `(5 + tier, rx, rz)` ONCE outside the missing-subtile loop!
                    Object parentDs = null;
                    Object parentCrs = null;
                    int unresolvedMissingSubs = 0;
                    try {
                        long parentSecPos = ((Long) mDhSectionPosEncode.invoke(null, (byte) (5 + tier), rx, rz)).longValue();
                        parentDs = mFullDataProviderGet.invoke(fullDataProvider, parentSecPos);
                        if (parentDs != null) {
                            parentCrs = mTransformToRenderSource.invoke(null, parentDs, level);
                        }
                        if (parentCrs == null) {
                            anyMissing = true;
                            unresolvedMissingSubs += Integer.bitCount(missingSubMask);
                        } else {
                            for (int subZ = 0; subZ < subDiv; subZ++) {
                                for (int subX = 0; subX < subDiv; subX++) {
                                    if ((missingSubMask & (1 << (subZ * subDiv + subX))) == 0) continue;
                                    int[] fRes = sampleFromLoadedCrs(
                                            parentCrs, dim, tier,
                                            gridRes, cell, baseX, baseZ, subX * 64, subZ * 64, 64, 64,
                                            subX * parentSubSpan, subZ * parentSubSpan, parentSubSpan,
                                            nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ,
                                            topY, bottomY, rgbGrid, skyGrid, blkGrid, topTexGrid, sideTexGrid, waterGrid, valid,
                                            subTopY, subRgb, subSky, subBlk, subTopTex, subValid);
                                    if (fRes == null) {
                                        anyMissing = true;
                                        unresolvedMissingSubs++;
                                    } else {
                                        totalValid += fRes[0];
                                        totalQueried += fRes[1];
                                        if (fRes[2] != 0) anyRead = true;
                                    }
                                }
                            }
                        }
                    } catch (Throwable ignored) {
                        anyMissing = true;
                        unresolvedMissingSubs += Integer.bitCount(missingSubMask);
                    } finally {
                        if (parentCrs instanceof AutoCloseable) {
                            try { ((AutoCloseable) parentCrs).close(); } catch (Throwable ignored) {}
                        }
                        if (parentDs instanceof AutoCloseable) {
                            try { ((AutoCloseable) parentDs).close(); } catch (Throwable ignored) {}
                        }
                    }
                    totalQueried += unresolvedMissingSubs * 4096;
                }
                if (anyMissing && totalValid == 0) {
                    return null;
                }
                return anyRead ? new int[] {totalValid, totalQueried, 1} : null;
            }
        }

        return sampleSingleCrsSection(
                fullDataProvider, level, dim, tier, (byte) (5 + tier), rx, rz,
                gridRes, cell, baseX, baseZ, 0, 0, gridRes, gridRes, 0, 0, 64,
                nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ,
                topY, bottomY, rgbGrid, skyGrid, blkGrid, topTexGrid, sideTexGrid, waterGrid, valid,
                subTopY, subRgb, subSky, subBlk, subTopTex, subValid);
    }

    private int[] sampleSingleCrsSection(
            Object fullDataProvider,
            Object level,
            int dim,
            int tier,
            byte detailLevel,
            int secRx,
            int secRz,
            int gridRes,
            int cell,
            int baseX,
            int baseZ,
            int gxOffset,
            int gzOffset,
            int spanX,
            int spanZ,
            int srcOffsetX,
            int srcOffsetZ,
            int srcSpan,
            Set<Long> nearOcc,
            int innerMinX,
            int innerMaxX,
            int innerMinZ,
            int innerMaxZ,
            int[] topY,
            int[] bottomY,
            int[] rgbGrid,
            byte[] skyGrid,
            byte[] blkGrid,
            byte[] topTexGrid,
            byte[] sideTexGrid,
            boolean[] waterGrid,
            boolean[] valid,
            int[] subTopY,
            int[] subRgb,
            byte[] subSky,
            byte[] subBlk,
            byte[] subTopTex,
            boolean[] subValid) {
        Object ds = null;
        Object crs = null;
        try {
            long secPos = ((Long) mDhSectionPosEncode.invoke(null, detailLevel, secRx, secRz)).longValue();
            ds = mFullDataProviderGet.invoke(fullDataProvider, secPos);
            if (ds == null) return null;

            crs = mTransformToRenderSource.invoke(null, ds, level);
            if (crs == null) return null;

            return sampleFromLoadedCrs(
                    crs, dim, tier,
                    gridRes, cell, baseX, baseZ, gxOffset, gzOffset, spanX, spanZ,
                    srcOffsetX, srcOffsetZ, srcSpan,
                    nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ,
                    topY, bottomY, rgbGrid, skyGrid, blkGrid, topTexGrid, sideTexGrid, waterGrid, valid,
                    subTopY, subRgb, subSky, subBlk, subTopTex, subValid);
        } catch (Throwable ignored) {
            return null;
        } finally {
            if (crs instanceof AutoCloseable) {
                try {
                    ((AutoCloseable) crs).close();
                } catch (Throwable ignored) {}
            }
            if (ds instanceof AutoCloseable) {
                try {
                    ((AutoCloseable) ds).close();
                } catch (Throwable ignored) {}
            }
        }
    }

    private int[] sampleFromLoadedCrs(
            Object crs,
            int dim,
            int tier,
            int gridRes,
            int cell,
            int baseX,
            int baseZ,
            int gxOffset,
            int gzOffset,
            int spanX,
            int spanZ,
            int srcOffsetX,
            int srcOffsetZ,
            int srcSpan,
            Set<Long> nearOcc,
            int innerMinX,
            int innerMaxX,
            int innerMinZ,
            int innerMaxZ,
            int[] topY,
            int[] bottomY,
            int[] rgbGrid,
            byte[] skyGrid,
            byte[] blkGrid,
            byte[] topTexGrid,
            byte[] sideTexGrid,
            boolean[] waterGrid,
            boolean[] valid,
            int[] subTopY,
            int[] subRgb,
            byte[] subSky,
            byte[] subBlk,
            byte[] subTopTex,
            boolean[] subValid) {
        try {
            int maxSlices = fCrsMaxSlices.getInt(crs);
            int yOffset = fCrsYOffset.getInt(crs);
            Object renderList = fCrsRenderData.get(crs);
            if (maxSlices <= 0 || renderList == null) return null;
            int listSize = ((Integer) mLongListSize.invoke(renderList)).intValue();
            long[] arr = (long[]) mLongListElements.invoke(renderList);
            if (arr == null || listSize < 4096 * maxSlices) return null;

            // P3: Skip textures completely on T4-T6 (far beyond texDropoff!) & pre-map palette with ZERO per-cell reflection!
            byte[] texIdxArr = null;
            byte[] palTopSlots = null;
            byte[] palSideSlots = null;
            if (tier <= 3 && blockTexRegistryAvailable && mCrsHasTexIds != null) {
                try {
                    if (Boolean.TRUE.equals(mCrsHasTexIds.invoke(crs))
                            && fCrsTexPaletteIndices != null && fCrsTexPalette != null) {
                        Object idxList = fCrsTexPaletteIndices.get(crs);
                        Object palList = fCrsTexPalette.get(crs);
                        if (idxList != null && palList != null) {
                            int idxLen = ((Integer) mByteListSize.invoke(idxList)).intValue();
                            int palLen = ((Integer) mShortListSize.invoke(palList)).intValue();
                            if (idxLen >= 4096 * maxSlices && palLen > 0) {
                                texIdxArr = (byte[]) mByteListElements.invoke(idxList);
                                short[] palSetIds = (short[]) mShortListElements.invoke(palList);
                                palTopSlots = new byte[palLen];
                                palSideSlots = new byte[palLen];
                                for (int p = 0; p < palLen; p++) {
                                    int packed = resolveSetIdSlotsCached(palSetIds[p] & 0xFFFF);
                                    palTopSlots[p] = (byte) (packed & 0xFF);
                                    palSideSlots[p] = (byte) ((packed >>> 8) & 0xFF);
                                }
                            }
                        }
                    }
                } catch (Throwable ignored) {
                    texIdxArr = null;
                }
            }

            final int dsStep = srcSpan / spanX; // 0 when upsampling parent fallback (srcSpan=32, spanX=64), 1 for 1:1, 2/4 for downsampling
            final int q0 = dsStep >> 2;
            final int q1 = (dsStep >= 2) ? Math.min(dsStep - 1, Math.max(q0, dsStep - 1 - q0)) : 0;
            final boolean use2x2 = (dsStep >= 2 && q1 > q0);
            int validCount = 0;
            int queriedCells = 0;

            int[] tapY = new int[4];
            int[] tapMinY = new int[4];
            int[] tapRgb = new int[4];
            int[] tapSky = new int[4];
            int[] tapBlk = new int[4];
            int[] tapColBase = new int[4];
            int[] tapSlice = new int[4];
            boolean[] tapWater = new boolean[4];

            for (int lz = 0; lz < spanZ; lz++) {
                int gz = gzOffset + lz;
                int wz = baseZ + gz * cell + (cell >> 1);
                int cz = wz >> 4;
                int baseRelZ = srcOffsetZ + ((dsStep > 0) ? (lz * dsStep) : ((lz * srcSpan) / spanZ));
                for (int lx = 0; lx < spanX; lx++) {
                    int gx = gxOffset + lx;
                    int wx = baseX + gx * cell + (cell >> 1);
                    if (wx >= innerMinX && wx < innerMaxX && wz >= innerMinZ && wz < innerMaxZ) {
                        continue;
                    }
                    int cx = wx >> 4;
                    if (tier == 1 && nearOcc.contains(packChunkCol(cx, cz))) {
                        continue;
                    }
                    queriedCells++;

                    int baseRelX = srcOffsetX + ((dsStep > 0) ? (lx * dsStep) : ((lx * srcSpan) / spanX));
                    int tapCount = 0;
                    int maxFootprintBlk = 0;
                    int taps = use2x2 ? 4 : 1;

                    for (int t = 0; t < taps; t++) {
                        int relX = Math.min(63, baseRelX + (use2x2 ? ((t & 1) == 0 ? q0 : q1) : (dsStep >> 1)));
                        int relZ = Math.min(63, baseRelZ + (use2x2 ? ((t & 2) == 0 ? q0 : q1) : (dsStep >> 1)));
                        int colBase = ((relX * 64) + relZ) * maxSlices;

                        int bestMaxY = Integer.MIN_VALUE;
                        int bestMinY = 0;
                        int bestRgb = 0;
                        int bestAlpha = 0;
                        int bestSky = 15;
                        int bestBlk = 0;
                        int bestSlice = -1;
                        int seabedMaxY = Integer.MIN_VALUE;
                        int seabedRgb = 0;

                        for (int s = 0; s < maxSlices; s++) {
                            long dp = arr[colBase + s];
                            if (dp == 0L) continue;
                            int a4 = (int) ((dp >>> 56) & 0xFL);
                            if (a4 == 0) continue;
                            int maxY = (int) ((dp >>> 20) & 0xFFFL) + yOffset;
                            int minY = (int) ((dp >>> 8) & 0xFFFL) + yOffset;
                            if (maxY <= minY) continue;
                            int r = (int) ((dp >>> 48) & 0xFFL);
                            int g = (int) ((dp >>> 40) & 0xFFL);
                            int b = (int) ((dp >>> 32) & 0xFFL);
                            int blk = (int) ((dp >>> 4) & 0xFL);
                            int rgb = (r << 16) | (g << 8) | b;
                            if (maxY > bestMaxY) {
                                if (bestAlpha == 15 && bestMaxY > seabedMaxY) {
                                    seabedMaxY = bestMaxY;
                                    seabedRgb = bestRgb;
                                }
                                bestMaxY = maxY;
                                bestMinY = minY;
                                bestRgb = rgb;
                                bestAlpha = a4;
                                bestSky = (int) (dp & 0xFL);
                                bestBlk = blk;
                                bestSlice = s;
                            } else if (a4 == 15 && maxY > seabedMaxY) {
                                seabedMaxY = maxY;
                                seabedRgb = rgb;
                            }
                        }
                        if (bestSlice < 0) continue;
                        // Only take blockLight from the top visible surface slice (never bleed underground lava through hills!)
                        if (bestBlk > maxFootprintBlk) maxFootprintBlk = bestBlk;

                        int wr = (bestRgb >> 16) & 0xFF;
                        int wg = (bestRgb >> 8) & 0xFF;
                        int wb = bestRgb & 0xFF;
                        // B9 fix: water guard matches normal & swamp/biome-tinted water while excluding white glass/ice roofs!
                        boolean isWater = (bestAlpha > 0 && bestAlpha < 15
                                && ((wb > wr + 10 && wb >= wg - 5) || (wr < 130 && wg < 155 && wb >= wr && wb >= wg - 14)));
                        // Match Tier 0 StockTranslucent (opacity 0.72 over seabed -> <=28% seabed transmission) with zero arbitrary deep darkening!
                        int finalRgb = bestRgb;
                        if (isWater) {
                            if (seabedMaxY != Integer.MIN_VALUE && seabedMaxY < bestMaxY) {
                                int waterDepth = Math.max(1, bestMaxY - seabedMaxY);
                                float trans = 0.28f * (float) Math.exp(-waterDepth * 0.45);
                                int sr = (seabedRgb >> 16) & 0xFF;
                                int sg = (seabedRgb >> 8) & 0xFF;
                                int sb = seabedRgb & 0xFF;
                                float fr = wr * (1.0f - trans) + sr * trans;
                                float fg = wg * (1.0f - trans) + sg * trans;
                                float fb = wb * (1.0f - trans) + sb * trans;
                                finalRgb = (clampByte(Math.round(fr)) << 16)
                                        | (clampByte(Math.round(fg)) << 8)
                                        | clampByte(Math.round(fb));
                            }
                        }

                        tapY[tapCount] = bestMaxY;
                        tapMinY[tapCount] = bestMinY;
                        tapRgb[tapCount] = finalRgb;
                        tapSky[tapCount] = bestSky;
                        tapBlk[tapCount] = bestBlk;
                        tapColBase[tapCount] = colBase;
                        tapSlice[tapCount] = bestSlice;
                        tapWater[tapCount] = isWater;
                        tapCount++;
                    }

                    if (tapCount == 0) continue;

                    // Pick median-height representative tap (kills 1-block spikes while preserving hills & rivers!)
                    int rep = 0;
                    if (tapCount >= 3) {
                        int bestRankDiff = Integer.MAX_VALUE;
                        int targetRank = tapCount / 2;
                        for (int a = 0; a < tapCount; a++) {
                            int less = 0;
                            for (int b = 0; b < tapCount; b++) {
                                if (tapY[b] < tapY[a] || (tapY[b] == tapY[a] && b < a)) less++;
                            }
                            int diff = Math.abs(less - targetRank);
                            if (diff < bestRankDiff) {
                                bestRankDiff = diff;
                                rep = a;
                            }
                        }
                    }

                    boolean repWater = tapWater[rep];
                    int sumR = 0, sumG = 0, sumB = 0, sumSky = 0, sameClassCount = 0;
                    for (int a = 0; a < tapCount; a++) {
                        if (tapWater[a] == repWater) {
                            int c = tapRgb[a];
                            sumR += (c >> 16) & 0xFF;
                            sumG += (c >> 8) & 0xFF;
                            sumB += c & 0xFF;
                            sumSky += tapSky[a];
                            sameClassCount++;
                        }
                    }
                    int avgR = sumR / sameClassCount;
                    int avgG = sumG / sameClassCount;
                    int avgB = sumB / sameClassCount;
                    int avgSky = sumSky / sameClassCount;

                    int idx = gz * gridRes + gx;
                    topY[idx] = tapY[rep];
                    bottomY[idx] = Math.min(tapMinY[rep], tapY[rep] - 1);
                    rgbGrid[idx] = (avgR << 16) | (avgG << 8) | avgB;
                    skyGrid[idx] = (byte) avgSky;
                    blkGrid[idx] = (byte) maxFootprintBlk;
                    waterGrid[idx] = repWater;
                    valid[idx] = true;
                    validCount++;

                    if (texIdxArr != null && !repWater) {
                        int palIdx = texIdxArr[tapColBase[rep] + tapSlice[rep]] & 0xFF;
                        if (palIdx < palTopSlots.length) {
                            topTexGrid[idx] = palTopSlots[palIdx];
                            sideTexGrid[idx] = palSideSlots[palIdx];
                        }
                    }

                    // Rank #1 Multi-Slice Layer 1 (T1 Overworld with sky-lit overhang guard, T1-2 Nether full floor)
                    if (subValid != null && !repWater && maxSlices > 1) {
                        int repColBase = tapColBase[rep];
                        int repSlice = tapSlice[rep];
                        int repMinY = tapMinY[rep];
                        int bestSubMaxY = Integer.MIN_VALUE;
                        int bestSubRgb = 0;
                        int bestSubSky = 15;
                        int bestSubBlk = 0;
                        int bestSubSlice = -1;
                        for (int s = 0; s < maxSlices; s++) {
                            if (s == repSlice) continue;
                            long dp = arr[repColBase + s];
                            if (dp == 0L) continue;
                            int a4 = (int) ((dp >>> 56) & 0xFL);
                            if (a4 < 15) continue;
                            int sMaxY = (int) ((dp >>> 20) & 0xFFFL) + yOffset;
                            int sMinY = (int) ((dp >>> 8) & 0xFFFL) + yOffset;
                            if (sMaxY <= sMinY) continue;
                            int gap = repMinY - sMaxY;
                            if (gap < 3) continue;
                            int sSky = (int) (dp & 0xFL);
                            // Overworld cave filter (Nether has skyLight==0 everywhere!): skip deep unlit underground caves!
                            if (dim != -1 && (sSky <= 0 || gap > 24)) continue;
                            if (sMaxY > bestSubMaxY) {
                                bestSubMaxY = sMaxY;
                                int r = (int) ((dp >>> 48) & 0xFFL);
                                int g = (int) ((dp >>> 40) & 0xFFL);
                                int b = (int) ((dp >>> 32) & 0xFFL);
                                bestSubRgb = (r << 16) | (g << 8) | b;
                                bestSubSky = sSky;
                                bestSubBlk = (int) ((dp >>> 4) & 0xFL);
                                bestSubSlice = s;
                            }
                        }
                        if (bestSubSlice >= 0) {
                            subTopY[idx] = bestSubMaxY;
                            subRgb[idx] = bestSubRgb;
                            subSky[idx] = (byte) bestSubSky;
                            subBlk[idx] = (byte) bestSubBlk;
                            subValid[idx] = true;
                            if (texIdxArr != null) {
                                int palIdx = texIdxArr[repColBase + bestSubSlice] & 0xFF;
                                if (palIdx < palTopSlots.length) {
                                    subTopTex[idx] = palTopSlots[palIdx];
                                }
                            }
                        }
                    }
                }
            }
            return new int[] {validCount, queriedCells, 1};
        } catch (Throwable ignored) {
            return null;
        }
    }

    /**
     * P3 fix: Lock-free cached lookup mapping DH `textureSetId` -> `(topAtlasSlot | (sideAtlasSlot << 8))`.
     * Invokes synchronized `BlockTextureRegistry.getFaceTileIds` at most ONCE per unique block type per dimension!
     */
    private int resolveSetIdSlotsCached(int setId) {
        if (setId <= 0 || !blockTexRegistryAvailable) return 0;
        Integer cached = setIdToSlotsCache.get(setId);
        if (cached != null) return cached.intValue();
        int topSlot = 0;
        int sideSlot = 0;
        try {
            short[] faceIds = (short[]) mTexRegGetFaceTileIds.invoke(blockTexRegistryInstance, setId);
            if (faceIds != null && faceIds.length >= 3) {
                int upDhId = faceIds[1] & 0xFFFF;
                if (upDhId > 0) {
                    topSlot = dhAtlasPacker.registerDhTile(upDhId, blockTexRegistryInstance, fTexRegPixels);
                }
                int sideDhId = faceIds[2] & 0xFFFF;
                if (sideDhId <= 0) sideDhId = upDhId;
                if (sideDhId > 0) {
                    sideSlot = dhAtlasPacker.registerDhTile(sideDhId, blockTexRegistryInstance, fTexRegPixels);
                }
            }
        } catch (Throwable ignored) {}
        int packed = (topSlot & 0xFF) | ((sideSlot & 0xFF) << 8);
        setIdToSlotsCache.put(setId, packed);
        return packed;
    }

    /**
     * Per-tier grid resolution across all 4 DH LOD quality modes:
     * - `0` Fast:           T1-2 = 64x64 (1/2 blk), T3-6 = 32x32 (8/16/32/64 blk)
     * - `1` Ultra:          T1 = 64x64 (1 blk), T2-3 = 128x128 (1/2 blk), T4-6 = 64x64 (8/16/32 blk)
     * - `2` Max (90fps):    T1 = 64x64 (1 blk), T2-6 = 128x128 (1/2/4/8/16 blk — capped T6 for M2 90 fps!)
     * - `3` Extreme <=8x8:  Uncapped warning tier! T6 = 256x256 (8x8 blocks even at 9.2 km — heavy thermal/VRAM!)
     */
    private static int resolveGridRes(int tier, int qualityLevel) {
        if (qualityLevel >= 3) {
            if (tier >= 6) return GRID_RES_MAX;
            if (tier >= 2) return GRID_RES_ULTRA;
            return GRID_RES_HIGH;
        }
        if (qualityLevel == 2) {
            if (tier >= 2) return GRID_RES_ULTRA;
            return GRID_RES_HIGH;
        }
        if (qualityLevel == 1) {
            if (tier == 2 || tier == 3) return GRID_RES_ULTRA;
            return GRID_RES_HIGH;
        }
        return (tier <= 2) ? GRID_RES_HIGH : GRID_RES_FAST;
    }

    /**
     * Direct `FullDataSourceV2` bulk section sampler:
     * Fetches a single 64x64 DH section matching exact `detailLevel = 5 + tier` (`64/128/256/512` blocks),
     * decodes packed 64-bit `FullDataPointUtil` longs in pure primitive math, and lazily resolves only
     * unique surface `(blockState, biome)` IDs (~5-20 per tile instead of 256-1024 API calls).
     */
    private int[] trySampleFullDataSourceV2(
            Object fullDataProvider,
            Object level,
            int minHeight,
            int tier,
            int rx,
            int rz,
            int gridRes,
            int tileBlocks,
            int cell,
            int baseX,
            int baseZ,
            Set<Long> nearOcc,
            int innerMinX,
            int innerMaxX,
            int innerMinZ,
            int innerMaxZ,
            int[] topY,
            int[] bottomY,
            int[] rgbGrid,
            byte[] skyGrid,
            byte[] blkGrid,
            boolean[] waterGrid,
            boolean[] valid) {
        Object ds = null;
        try {
            long secPos = ((Long) mDhSectionPosEncode.invoke(null, (byte) (5 + tier), rx, rz)).longValue();
            ds = mFullDataProviderGet.invoke(fullDataProvider, secPos);
            if (ds == null) return null;

            Object mapping = fFullDsMapping.get(ds);
            Object[] dataPoints = (Object[]) fFullDsDataPoints.get(ds);
            if (mapping == null || dataPoints == null || dataPoints.length < 4096) return null;

            int mapSize = ((Integer) mIdMapSize.invoke(mapping)).intValue();
            if (mapSize <= 0) return null;

            // Lazy per-section ID cache: 0 = unresolved, 1 = air, 2 = solid, 3 = water
            byte[] idKind = new byte[mapSize];
            int[] idRgb = new int[mapSize];

            int validCount = 0;
            int queriedCells = 0;

            for (int gz = 0; gz < gridRes; gz++) {
                int wz = baseZ + gz * cell + (cell >> 1);
                int cz = wz >> 4;
                int relZ = Math.min(63, (gz * 64 + 32) / gridRes);
                for (int gx = 0; gx < gridRes; gx++) {
                    int wx = baseX + gx * cell + (cell >> 1);
                    if (wx >= innerMinX && wx < innerMaxX && wz >= innerMinZ && wz < innerMaxZ) {
                        continue;
                    }
                    int cx = wx >> 4;
                    if (tier == 1 && nearOcc.contains(packChunkCol(cx, cz))) {
                        continue;
                    }
                    queriedCells++;

                    int relX = Math.min(63, (gx * 64 + 32) / gridRes);
                    Object col = dataPoints[(relX << 6) | relZ];
                    if (col == null) continue;
                    int n = ((Integer) mLongListSize.invoke(col)).intValue();
                    if (n <= 0) continue;
                    long[] arr = (long[]) mLongListElements.invoke(col);
                    if (arr == null || arr.length < n) continue;

                    int bestTopY = Integer.MIN_VALUE;
                    int bestBotY = 0;
                    int bestId = -1;
                    int bestSky = 15;
                    int bestBlk = 0;

                    for (int i = 0; i < n; i++) {
                        long dp = arr[i];
                        if (dp == 0L) continue;
                        int id = (int) (dp & 0x7FFFFFFFL);
                        if (id < 0 || id >= mapSize) continue;

                        byte kind = idKind[id];
                        if (kind == 0) {
                            Object bs = mIdMapGetBlockState.invoke(mapping, id);
                            if (bs == null || isBlockStateAir(bs)) {
                                idKind[id] = 1;
                                continue;
                            }
                            Object biome = mIdMapGetBiome.invoke(mapping, id);
                            idRgb[id] = resolveColumnColor(level, bs, biome, wx, minHeight + 64, wz);
                            idKind[id] = (byte) (isWaterBlockState(bs) ? 3 : 2);
                            kind = idKind[id];
                        }
                        if (kind == 1) continue;

                        int h = (int) ((dp >>> 32) & 0xFFFL);
                        if (h <= 0) continue;
                        int by = (int) ((dp >>> 44) & 0xFFFL) + minHeight;
                        int ty = by + h;
                        if (ty > bestTopY) {
                            bestTopY = ty;
                            bestBotY = by;
                            bestId = id;
                            bestSky = (int) ((dp >>> 56) & 0xFL);
                            bestBlk = (int) ((dp >>> 60) & 0xFL);
                        }
                    }

                    if (bestId < 0) continue;
                    int rawRgb = idRgb[bestId];
                    int r = ((rawRgb >> 16) & 0xFF) & 0xFC;
                    int g = ((rawRgb >> 8) & 0xFF) & 0xFC;
                    int b = (rawRgb & 0xFF) & 0xFC;

                    int idx = gz * gridRes + gx;
                    topY[idx] = bestTopY;
                    bottomY[idx] = Math.min(bestBotY, bestTopY - 1);
                    rgbGrid[idx] = (r << 16) | (g << 8) | b;
                    skyGrid[idx] = (byte) bestSky;
                    blkGrid[idx] = (byte) bestBlk;
                    waterGrid[idx] = (idKind[bestId] == 3);
                    valid[idx] = true;
                    validCount++;
                }
            }
            return new int[] {validCount, queriedCells};
        } catch (Throwable ignored) {
            return null;
        } finally {
            if (ds instanceof AutoCloseable) {
                try {
                    ((AutoCloseable) ds).close();
                } catch (Throwable ignored) {}
            }
        }
    }

    private boolean isBlockStateAir(Object bs) {
        Boolean cached = airCache.get(bs);
        if (cached != null) return cached.booleanValue();
        boolean isAir = false;
        try {
            isAir = Boolean.TRUE.equals(mBsIsAir.invoke(bs));
        } catch (Throwable ignored) {}
        if (airCache.size() < 4096) {
            airCache.put(bs, isAir);
        }
        return isAir;
    }

    private boolean isWaterBlockState(Object bs) {
        if (bs == null) return false;
        boolean isLiq = false;
        try {
            isLiq = Boolean.TRUE.equals(mBsIsLiquid.invoke(bs));
        } catch (Throwable ignored) {}
        if (!isLiq) return false;
        String bsStr = bsSerialCache.get(bs);
        if (bsStr == null) {
            bsStr = "";
            try {
                Object s = mBsSerial.invoke(bs);
                if (s != null) bsStr = s.toString();
            } catch (Throwable ignored) {}
            if (bsSerialCache.size() < 4096) {
                bsSerialCache.put(bs, bsStr);
            }
        }
        return bsStr.toLowerCase(Locale.ROOT).contains("water");
    }

    static int encodeSkirtFaceFlags(int faceIdx, boolean isWater) {
        return isWater ? (faceIdx | 0x80) : faceIdx;
    }

    private int resolveColumnColor(Object level, Object blockState, Object biome, int wx, int wy, int wz) {
        String bsStr = bsSerialCache.get(blockState);
        if (bsStr == null) {
            bsStr = "";
            try {
                Object s = mBsSerial.invoke(blockState);
                if (s != null) bsStr = s.toString();
            } catch (Throwable ignored) {}
            if (bsSerialCache.size() < 4096) {
                bsSerialCache.put(blockState, bsStr);
            }
        }
        String biomeStr = "";
        if (biome != null) {
            biomeStr = biomeSerialCache.get(biome);
            if (biomeStr == null) {
                biomeStr = "";
                try {
                    Object b = mBiomeSerial.invoke(biome);
                    if (b != null) biomeStr = b.toString();
                } catch (Throwable ignored) {}
                if (biomeSerialCache.size() < 1024) {
                    biomeSerialCache.put(biome, biomeStr);
                }
            }
        }

        String cacheKey = bsStr + "|" + biomeStr;
        Integer cached = colorCache.get(cacheKey);
        if (cached != null) return cached;

        int rgb = -1;
        if (mGetBlockColorPreApi != null) {
            try {
                Object res = mGetBlockColorPreApi.invoke(level, blockState, biome, wx, wy, wz, null);
                if (res != null && Boolean.TRUE.equals(fResultSuccess.get(res))) {
                    Object payload = fResultPayload.get(res);
                    if (payload instanceof Color) {
                        Color c = (Color) payload;
                        rgb = ((c.getRed() & 0xFF) << 16) | ((c.getGreen() & 0xFF) << 8) | (c.getBlue() & 0xFF);
                    }
                }
            } catch (Throwable ignored) {}
        }
        if (rgb < 0 || rgb == 0) {
            rgb = fallbackBlockColor(bsStr.toLowerCase(Locale.ROOT), biomeStr.toLowerCase(Locale.ROOT), blockState);
        }
        if (colorCache.size() < 4096) {
            colorCache.put(cacheKey, rgb);
        }
        return rgb;
    }

    private int fallbackBlockColor(String bs, String biome, Object blockState) {
        try {
            if (Boolean.TRUE.equals(mBsIsLiquid.invoke(blockState))) {
                return bs.contains("lava") ? 0xE85A19 : 0x2F66B5;
            }
        } catch (Throwable ignored) {}
        if (bs.contains("water")) return 0x2F66B5;
        if (bs.contains("lava")) return 0xE85A19;
        if (bs.contains("snow") || bs.contains("ice")) return 0xDCE8F2;
        if (bs.contains("grass") || bs.contains("turf")) {
            if (biome.contains("desert") || biome.contains("savanna")) return 0x9CA84E;
            if (biome.contains("taiga") || biome.contains("spruce")) return 0x5A8258;
            if (biome.contains("swamp")) return 0x546B40;
            return 0x6AA348;
        }
        if (bs.contains("leaves") || bs.contains("foliage")) return 0x457A34;
        if (bs.contains("sand")) return bs.contains("red") ? 0xB8622E : 0xD6CA8D;
        if (bs.contains("dirt") || bs.contains("podzol") || bs.contains("farmland")) return 0x825E3F;
        if (bs.contains("log") || bs.contains("wood") || bs.contains("plank")) return 0x7A5C3E;
        if (bs.contains("netherrack") || bs.contains("nether")) return 0x6E2B2B;
        if (bs.contains("end_stone") || bs.contains("whitestone")) return 0xD9D49A;
        if (bs.contains("terracotta") || bs.contains("clay")) return 0xA86B55;
        if (bs.contains("brick") || bs.contains("concrete")) return 0x989A9E;
        return 0x7D8085; // default stone/rock
    }

    /**
     * Self-contained `0x03 DH_LOD_TILE_MESH` encoder (`SPEC.md` exact Vertex28 layout)
     * so hot-reload works seamlessly without requiring a Minecraft client restart.
     */
    public static byte[] encodeDhLodTileMesh(
            int dim,
            int tier,
            int rx,
            int rz,
            float[] posNorm,
            int[] colorsRgba,
            int vertexCount,
            int[] indices,
            int indexCount) {
        int payloadLen = 21 + vertexCount * 28 + indexCount * 4;
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_DH_LOD_TILE_MESH);
        buf.putInt(payloadLen);
        buf.putInt(dim);
        buf.put((byte) tier);
        buf.putInt(rx);
        buf.putInt(rz);
        buf.putInt(vertexCount);
        buf.putInt(indexCount);
        for (int i = 0; i < vertexCount; i++) {
            int o = i * 6;
            buf.putFloat(posNorm[o]);
            buf.putFloat(posNorm[o + 1]);
            buf.putFloat(posNorm[o + 2]);
            buf.putFloat(posNorm[o + 3]);
            buf.putFloat(posNorm[o + 4]);
            buf.putFloat(posNorm[o + 5]);
            buf.putInt(colorsRgba[i]);
        }
        for (int i = 0; i < indexCount; i++) {
            buf.putInt(indices[i]);
        }
        return buf.array();
    }

    /**
     * Rank #3: 12-byte/vertex Index-Less Compact Quad Stream on `0x03 DH_LOD_TILE_MESH`.
     * - 48 bytes/quad vs 136 bytes/quad (65% smaller LAN payloads, zero wire indices!).
     * - `indexCount` carries `DH_COMPACT_QUAD_FLAG | quadCount` so Vision Pro decodes both v2 and legacy v1 seamlessly.
     */
    public static byte[] encodeDhLodCompactQuads(
            int dim, int tier, int rx, int rz, byte[] rawVertexBytes, int quadCount) {
        int vertexCount = quadCount * 4;
        int vertByteLen = vertexCount * 12;
        int payloadLen = 21 + vertByteLen;
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_DH_LOD_TILE_MESH);
        buf.putInt(payloadLen);
        buf.putInt(dim);
        buf.put((byte) tier);
        buf.putInt(rx);
        buf.putInt(rz);
        buf.putInt(vertexCount);
        buf.putInt(DH_COMPACT_QUAD_FLAG | quadCount);
        buf.put(rawVertexBytes, 0, vertByteLen);
        return buf.array();
    }

    /**
     * Rank #7: Streams the 256x256 ratio-encoded DH Block Texture Atlas PNG over `0x03` with reserved `tier = 0xFF`.
     * Zero new wire opcodes! Vision Pro checks `tier == 0xFF` and installs the PNG onto `StockDhLod.dhAtlasTex`.
     */
    public static byte[] encodeDhBlockAtlasFrame(byte[] pngBytes) {
        int payloadLen = 21 + pngBytes.length;
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_DH_LOD_TILE_MESH);
        buf.putInt(payloadLen);
        buf.putInt(0);                        // dim = 0 (global)
        buf.put((byte) DH_ATLAS_TIER_MARKER); // tier = 0xFF marker
        buf.putInt(256);                      // width
        buf.putInt(256);                      // height
        buf.putInt(pngBytes.length);          // png byte length
        buf.putInt(0);                        // indexCount = 0
        buf.put(pngBytes);
        return buf.array();
    }

    private static final class TileBorderHeights {
        final int gridRes;
        final int[] north; // gz == 0
        final int[] south; // gz == gridRes - 1
        final int[] west;  // gx == 0
        final int[] east;  // gx == gridRes - 1
        final boolean[] northWater;
        final boolean[] southWater;
        final boolean[] westWater;
        final boolean[] eastWater;

        TileBorderHeights(int gridRes, int[] north, int[] south, int[] west, int[] east,
                          boolean[] northWater, boolean[] southWater, boolean[] westWater, boolean[] eastWater) {
            this.gridRes = gridRes;
            this.north = north;
            this.south = south;
            this.west = west;
            this.east = east;
            this.northWater = northWater;
            this.southWater = southWater;
            this.westWater = westWater;
            this.eastWater = eastWater;
        }

        static TileBorderHeights fromGrid(int gridRes, int[] topY, int[] subTopY, boolean[] valid, boolean[] subValid, boolean[] waterGrid) {
            int[] n = new int[gridRes];
            int[] s = new int[gridRes];
            int[] w = new int[gridRes];
            int[] e = new int[gridRes];
            boolean[] nw = new boolean[gridRes];
            boolean[] sw = new boolean[gridRes];
            boolean[] ww = new boolean[gridRes];
            boolean[] ew = new boolean[gridRes];
            for (int i = 0; i < gridRes; i++) {
                int nIdx = i;
                int sIdx = (gridRes - 1) * gridRes + i;
                int wIdx = i * gridRes;
                int eIdx = i * gridRes + (gridRes - 1);
                n[i] = borderFloor(nIdx, topY, subTopY, valid, subValid);
                s[i] = borderFloor(sIdx, topY, subTopY, valid, subValid);
                w[i] = borderFloor(wIdx, topY, subTopY, valid, subValid);
                e[i] = borderFloor(eIdx, topY, subTopY, valid, subValid);
                if (waterGrid != null) {
                    nw[i] = waterGrid[nIdx];
                    sw[i] = waterGrid[sIdx];
                    ww[i] = waterGrid[wIdx];
                    ew[i] = waterGrid[eIdx];
                }
            }
            return new TileBorderHeights(gridRes, n, s, w, e, nw, sw, ww, ew);
        }

        private static int borderFloor(int idx, int[] topY, int[] subTopY, boolean[] valid, boolean[] subValid) {
            if (!valid[idx]) return Integer.MIN_VALUE;
            if (subValid != null && subValid[idx] && subTopY != null) {
                return Math.min(topY[idx], subTopY[idx]);
            }
            return topY[idx];
        }

        int sampleNorth(int i, int callerRes) {
            int mapped = Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes));
            return north[mapped];
        }

        int sampleSouth(int i, int callerRes) {
            int mapped = Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes));
            return south[mapped];
        }

        int sampleWest(int i, int callerRes) {
            int mapped = Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes));
            return west[mapped];
        }

        int sampleEast(int i, int callerRes) {
            int mapped = Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes));
            return east[mapped];
        }

        boolean sampleNorthWater(int i, int callerRes) {
            int mapped = Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes));
            return northWater[mapped];
        }

        boolean sampleSouthWater(int i, int callerRes) {
            int mapped = Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes));
            return southWater[mapped];
        }

        boolean sampleWestWater(int i, int callerRes) {
            int mapped = Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes));
            return westWater[mapped];
        }

        boolean sampleEastWater(int i, int callerRes) {
            int mapped = Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes));
            return eastWater[mapped];
        }
    }

    private static final class CompactQuadBuilder {
        byte[] rawBytes;
        int bytePos = 0;
        int quadCount = 0;

        CompactQuadBuilder(int initialQuads) {
            this.rawBytes = new byte[Math.max(32, initialQuads) * 48];
        }

        void addQuad(
                int x0, int y0, int z0, int f0,
                int x1, int y1, int z1, int f1,
                int x2, int y2, int z2, int f2,
                int x3, int y3, int z3, int f3,
                int rgb, int texTileId, int packedLight) {
            ensureBytes(bytePos + 48);
            byte r = (byte) ((rgb >> 16) & 0xFF);
            byte g = (byte) ((rgb >> 8) & 0xFF);
            byte b = (byte) (rgb & 0xFF);
            byte t = (byte) (texTileId & 0xFF);
            byte pl = (byte) (packedLight & 0xFF);
            putVert(x0, y0, z0, r, g, b, t, pl, (byte) f0);
            putVert(x1, y1, z1, r, g, b, t, pl, (byte) f1);
            putVert(x2, y2, z2, r, g, b, t, pl, (byte) f2);
            putVert(x3, y3, z3, r, g, b, t, pl, (byte) f3);
            quadCount++;
        }

        /**
         * B10: Emits a cliff skirt quad with free Gouraud contact AO (0.80x on bottom vertices v1 & v2).
         * Zero extra wire bytes, zero extra triangles, zero shader cost!
         */
        void addSkirtQuad(
                int x0, int y0, int z0,
                int x1, int y1, int z1,
                int x2, int y2, int z2,
                int x3, int y3, int z3,
                int flags, int rgb, int texTileId, int packedLight) {
            ensureBytes(bytePos + 48);
            int ir = (rgb >> 16) & 0xFF;
            int ig = (rgb >> 8) & 0xFF;
            int ib = rgb & 0xFF;
            byte rTop = (byte) ir;
            byte gTop = (byte) ig;
            byte bTop = (byte) ib;
            byte rBot = (byte) ((ir * 4) / 5);
            byte gBot = (byte) ((ig * 4) / 5);
            byte bBot = (byte) ((ib * 4) / 5);
            byte t = (byte) (texTileId & 0xFF);
            byte pl = (byte) (packedLight & 0xFF);
            byte fl = (byte) flags;
            putVert(x0, y0, z0, rTop, gTop, bTop, t, pl, fl);
            putVert(x1, y1, z1, rBot, gBot, bBot, t, pl, fl);
            putVert(x2, y2, z2, rBot, gBot, bBot, t, pl, fl);
            putVert(x3, y3, z3, rTop, gTop, bTop, t, pl, fl);
            quadCount++;
        }

        private void putVert(int x, int y, int z, byte r, byte g, byte b, byte t, byte pl, byte flags) {
            int cy = y < -32768 ? -32768 : (y > 32767 ? 32767 : y);
            byte[] dst = this.rawBytes;
            int p = this.bytePos;
            dst[p] = (byte) (x & 0xFF);
            dst[p + 1] = (byte) ((x >> 8) & 0xFF);
            dst[p + 2] = (byte) (cy & 0xFF);
            dst[p + 3] = (byte) ((cy >> 8) & 0xFF);
            dst[p + 4] = (byte) (z & 0xFF);
            dst[p + 5] = (byte) ((z >> 8) & 0xFF);
            dst[p + 6] = r;
            dst[p + 7] = g;
            dst[p + 8] = b;
            dst[p + 9] = t;
            dst[p + 10] = pl;
            dst[p + 11] = flags;
            this.bytePos = p + 12;
        }

        private void ensureBytes(int needed) {
            if (needed <= rawBytes.length) return;
            rawBytes = java.util.Arrays.copyOf(rawBytes, Math.max(needed, rawBytes.length * 2));
        }
    }

    /**
     * Rank #7 + P11 + H4: Packs up to 255 unique DH `BlockTextureRegistry` 16x16 ratio-encoded tiles into a 256x256 RGB24 PNG.
     * - `TYPE_INT_RGB` drops unused alpha (-25% raw data, faster PNG encode)
     * - Skips near-flat low-variance tiles (saving precious slots for high-contrast modded blocks!)
     * - Resets cleanly on dimension change (`reset()`) so Nether/End/Space never starve!
     */
    private static final class DhBlockAtlasPacker {
        private final BufferedImage atlasImage = new BufferedImage(256, 256, BufferedImage.TYPE_INT_RGB);
        private final Map<Integer, Integer> dhTileToSlot = new ConcurrentHashMap<>();
        private final AtomicInteger version = new AtomicInteger(0);
        private volatile int nextSlot = 1;

        DhBlockAtlasPacker() {
            fillNeutral();
        }

        private void fillNeutral() {
            int neutralRgb = (128 << 16) | (128 << 8) | 128;
            for (int y = 0; y < 256; y++) {
                for (int x = 0; x < 256; x++) {
                    atlasImage.setRGB(x, y, neutralRgb);
                }
            }
        }

        synchronized void reset() {
            dhTileToSlot.clear();
            nextSlot = 1;
            version.set(0);
            fillNeutral();
        }

        int getVersion() {
            return version.get();
        }

        int getSlotCount() {
            return nextSlot;
        }

        int registerDhTile(int dhTileId, Object texRegInstance, Field fTilePixels) {
            if (dhTileId <= 0 || texRegInstance == null || fTilePixels == null) return 0;
            Integer existing = dhTileToSlot.get(dhTileId);
            if (existing != null) return existing.intValue();

            byte[] tileBytes = null;
            try {
                synchronized (texRegInstance) {
                    @SuppressWarnings("unchecked")
                    List<byte[]> pixelsList = (List<byte[]>) fTilePixels.get(texRegInstance);
                    if (pixelsList != null && dhTileId < pixelsList.size()) {
                        tileBytes = pixelsList.get(dhTileId);
                    }
                }
            } catch (Throwable ignored) {
                return 0;
            }
            if (tileBytes == null || tileBytes.length < 1024) return 0;

            // Skip near-flat ratio tiles (all pixels within +-4 of neutral 128) so GTNH modded blocks keep atlas slots!
            int maxDev = 0;
            for (int off = 0; off < 1024; off += 4) {
                int dr = Math.abs((tileBytes[off] & 0xFF) - 128);
                int dg = Math.abs((tileBytes[off + 1] & 0xFF) - 128);
                int db = Math.abs((tileBytes[off + 2] & 0xFF) - 128);
                int d = Math.max(dr, Math.max(dg, db));
                if (d > maxDev) {
                    maxDev = d;
                    if (maxDev >= 5) break;
                }
            }
            if (maxDev < 5) {
                dhTileToSlot.put(dhTileId, 0);
                return 0;
            }

            synchronized (this) {
                existing = dhTileToSlot.get(dhTileId);
                if (existing != null) return existing.intValue();
                if (nextSlot >= 256) return 0;
                int slot = nextSlot++;
                int tileX = (slot & 15) * 16;
                int tileY = (slot >>> 4) * 16;
                for (int ty = 0; ty < 16; ty++) {
                    for (int tx = 0; tx < 16; tx++) {
                        int off = ((ty * 16) + tx) * 4;
                        int r = tileBytes[off] & 0xFF;
                        int g = tileBytes[off + 1] & 0xFF;
                        int b = tileBytes[off + 2] & 0xFF;
                        int rgb = (r << 16) | (g << 8) | b;
                        atlasImage.setRGB(tileX + tx, tileY + ty, rgb);
                    }
                }
                dhTileToSlot.put(dhTileId, slot);
                version.incrementAndGet();
                return slot;
            }
        }

        synchronized byte[] encodePng() {
            try {
                ByteArrayOutputStream baos = new ByteArrayOutputStream(32768);
                ImageIO.write(atlasImage, "png", baos);
                return baos.toByteArray();
            } catch (Throwable ignored) {
                return null;
            }
        }
    }

    private static byte[] encodeMeshUnload(int kind, int dim, int x, int yOrTier, int z) {
        ByteBuffer buf = ByteBuffer.allocate(5 + 17).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_MESH_UNLOAD);
        buf.putInt(17);
        buf.put((byte) kind);
        buf.putInt(dim);
        buf.putInt(x);
        buf.putInt(yOrTier);
        buf.putInt(z);
        return buf.array();
    }

    private static int packRgba(int rgb, float shade) {
        int r = clampByte(Math.round(((rgb >> 16) & 0xFF) * shade));
        int g = clampByte(Math.round(((rgb >> 8) & 0xFF) * shade));
        int b = clampByte(Math.round((rgb & 0xFF) * shade));
        return (r & 0xFF) | ((g & 0xFF) << 8) | ((b & 0xFF) << 16) | (0xFF << 24);
    }

    private static int clampByte(int v) {
        return v < 0 ? 0 : (v > 255 ? 255 : v);
    }

    private static long packChunkCol(int cx, int cz) {
        return (((long) cx) << 32) | (cz & 0xFFFFFFFFL);
    }

    /**
     * Exact collision-free 64-bit bijection: 4b tier (0..15) | 16b dim | 22b rx | 22b rz.
     * Avoids FNV-1a algebraic collisions (e.g. sign-extended -2 == negation on odd states causing (-2,0)==(0,-2)!).
     */
    private static long packTileKey(int dim, int tier, int rx, int rz) {
        return (((long) (tier & 0xF)) << 60)
                | (((long) (dim & 0xFFFF)) << 44)
                | (((long) (rx & 0x3FFFFF)) << 22)
                | ((long) (rz & 0x3FFFFF));
    }

    // Package-private pure math test seams (keeps production private signatures intact)
    static int resolveGridResForTest(int tier, int qualityLevel) {
        return resolveGridRes(tier, qualityLevel);
    }

    static int maxTierForRangeLevelForTest(int rangeLevel) {
        return maxTierForRangeLevel(rangeLevel);
    }

    static long packTileKeyForTest(int dim, int tier, int rx, int rz) {
        return packTileKey(dim, tier, rx, rz);
    }

    static int quantizeBlockLightForTest(byte rawBlk, int tier) {
        return quantizeBlockLightForTier(rawBlk, tier);
    }

    static int roundRgbMaskForTest(int rgb, int mask) {
        return roundRgbMask(rgb, mask);
    }

    static int packRgbaForTest(int rgb, float shade) {
        return packRgba(rgb, shade);
    }

    static int clampSkirtForOverhangForTest(int idx, int ny, int y, int borderSkirt, int[] bottomY, boolean[] subValid) {
        return clampSkirtForOverhang(idx, ny, y, borderSkirt, bottomY, subValid);
    }

    static int effectiveNeighborGroundYForTest(
            int idx, int nIdx, int[] topY, int[] subTopY, boolean[] valid, boolean[] subValid, boolean[] waterGrid, int fallbackY) {
        return effectiveNeighborGroundY(idx, nIdx, topY, subTopY, valid, subValid, waterGrid, fallbackY);
    }

    static int[] sampleTileBorderForTest(
            int gridRes, int[] topY, int[] subTopY, boolean[] valid, boolean[] subValid, int sampleIdx, int callerRes) {
        TileBorderHeights b = TileBorderHeights.fromGrid(gridRes, topY, subTopY, valid, subValid, null);
        return new int[] {
            b.sampleNorth(sampleIdx, callerRes),
            b.sampleSouth(sampleIdx, callerRes),
            b.sampleWest(sampleIdx, callerRes),
            b.sampleEast(sampleIdx, callerRes)
        };
    }
}
