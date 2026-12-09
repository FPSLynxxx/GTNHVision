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

    private static final int GRID_RES_COARSE = 16; // Ultra-far horizon ring (4-9 km) & smooth adaptive fallback
    private static final int GRID_RES_FAST = 32;  // Fast / mid-distance ring resolution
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
    /// 0 = Fast (32x32 T1-6), 1 = Ultra (64x64 T1 / 32x32 T2-6),
    /// 2 = Max (64x64 T1-6 native DH resolution across ~8 km), 3 = Extreme <=8x8 (64 T1 / 128 T2-5 / 256 T6)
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
    private final Map<Long, Integer> emittedTileTris = new HashMap<>();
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
                emittedTileTris.clear();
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
            final int px = centerBlockX;
            final int pz = centerBlockZ;
            List<Map.Entry<Long, int[]>> sorted = new ArrayList<>(emittedTileCoords.entrySet());
            sorted.sort(Comparator
                    .comparingInt((Map.Entry<Long, int[]> e) -> e.getValue()[1]) // Tier 1 -> Tier 6
                    .thenComparingLong(e -> tileWorldDistSqToCenter(e.getValue(), px, pz))); // Closest to player/base first!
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
                    do {
                        pendingReplay = false;
                        processAllPendingWaves(worldRef, wsServer, false);
                    } while (pendingReplay && !shutdownFlag.get() && dhEnabled && wsServer.hasClients());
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
        final int waveOccVer = nearOccupancyVersion;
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
                emittedTileTris.remove(e.getKey());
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

        // Stream tiles strictly ring-by-ring (Tier 1 -> Tier 6, closest-first within each ring) so dense inner tiles
        // are NEVER starved by fast outer ocean tiles, and outer tiers smoothly adapt LOD resolution to inner tri count!
        final int waveEpoch = configEpoch.get();
        final int waveDimEpoch = dimEpoch.get();
        CompletionService<TileBuildResult> ecs = new ExecutorCompletionService<>(tilePool);
        Set<Future<TileBuildResult>> activeFutures = new HashSet<>(IN_FLIGHT_WINDOW * 2);
        final int perTierInFlightCap = Math.min(IN_FLIGHT_WINDOW, PARALLEL_WORKERS * 2);
        int nextSubmit = 0;
        int inFlight = 0;
        int activeWavePass = -1;
        int activeWaveTier = -1;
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

                // C3 preemption: once Tier 1 finishes (`activeWaveTier >= 2`), if new Tier 0 near chunks loaded
                // (`nearOccupancyVersion != waveOccVer`) or the viewer moved >= 64 blocks, preempt outer Tier 3-6 work
                // immediately so Tier 1 seam tiles re-cut in <15ms (eliminating 10-25s Tier 0 <-> Tier 1 Z-fighting!).
                if (!prewarmOnly && (
                        (activeWaveTier >= 2 && nearOccupancyVersion != waveOccVer)
                        || Math.abs(centerBlockX - px) >= 64
                        || Math.abs(centerBlockZ - pz) >= 64)) {
                    pendingReplay = true;
                    break;
                }

                while (nextSubmit < totalJobs && inFlight < perTierInFlightCap) {
                    final long[] peek = pendingWork.get(nextSubmit);
                    final int nextTier = (int) peek[0];
                    final int nextPass = (int) peek[5];
                    // Tier fence: drain the current inner ring completely before launching the next outer ring!
                    if (inFlight > 0 && (nextPass != activeWavePass || nextTier != activeWaveTier)) {
                        break;
                    }
                    activeWavePass = nextPass;
                    activeWaveTier = nextTier;
                    nextSubmit++;

                    final int tier = nextTier;
                    final int rx = (int) peek[1];
                    final int rz = (int) peek[2];
                    final long cutSig = peek[4];
                    final int tileGridRes = (int) peek[6];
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
                    emittedTileTris.put(res.key, res.triCount);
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
                    emittedTileTris.remove(res.key);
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
                    emittedTileTris.remove(key);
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
     * - Tier 1: exact 16-bit chunk occupancy mask for this tile's 4x4 chunk footprint
     * - Tier 2: inner-ring box clip XOR exact 64-bit 8x8 chunk occupancy mask (prevents Tier 0 <-> Tier 2 overlap at chunkRadius >= 8!)
     * - Tiers 3-6: exact clipped intersection with the inner ring's `[innerMinX..MaxX) x [innerMinZ..MaxZ)` exclusion box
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
        long boxSig;
        if (cMinX >= cMaxX || cMinZ >= cMaxZ) {
            boxSig = 0x200000000L; // disjoint from inner ring
        } else {
            long lx0 = (cMinX - baseX) & 0xFFFFL;
            long lx1 = (cMaxX - baseX) & 0xFFFFL;
            long lz0 = (cMinZ - baseZ) & 0xFFFFL;
            long lz1 = (cMaxZ - baseZ) & 0xFFFFL;
            boxSig = 0x3000000000000000L | (lx0) | (lx1 << 14) | (lz0 << 28) | (lz1 << 42);
        }
        if (tier == 2 && !nearOcc.isEmpty()) {
            int baseCx = rx * 8;
            int baseCz = rz * 8;
            long nearMask64 = 0L;
            for (int dz = 0; dz < 8; dz++) {
                for (int dx = 0; dx < 8; dx++) {
                    if (nearOcc.contains(packChunkCol(baseCx + dx, baseCz + dz))) {
                        nearMask64 |= (1L << ((dz << 3) | dx));
                    }
                }
            }
            if (nearMask64 != 0L) {
                boxSig ^= Long.rotateLeft(nearMask64, 13) ^ 0x55AA000000000000L;
            }
        }
        return boxSig;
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
        final int px = centerBlockX;
        final int pz = centerBlockZ;
        List<Map.Entry<Long, int[]>> sorted = new ArrayList<>(emittedTileCoords.entrySet());
        sorted.sort(Comparator
                .comparingInt((Map.Entry<Long, int[]> e) -> e.getValue()[1]) // Tier 1 -> Tier 6
                .thenComparingLong(e -> tileWorldDistSqToCenter(e.getValue(), px, pz))); // Closest to player/base first!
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
        emittedTileTris.clear();
        emittedTileCutSig.clear();
        partialRetriedTiles.clear();
        emptyRetryAfterMs.clear();
        // H4 + H6 fix: reset DH ratio texture atlas, palette caches & reflection wrapper caches on dimension/world change
        // so old-dimension DH block/biome wrappers are never pinned across disconnects or frozen at 4,096 entries!
        dhAtlasPacker.reset();
        setIdToSlotsCache.clear();
        airCache.clear();
        bsSerialCache.clear();
        biomeSerialCache.clear();
        colorCache.clear();
        for (Object sc : trackedSoftCaches) {
            if (sc instanceof AutoCloseable) {
                try {
                    ((AutoCloseable) sc).close();
                } catch (Throwable ignored) {}
            }
        }
        trackedSoftCaches.clear();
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
        int triCount = 0;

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

        // Distance-scaled Multi-Body, Stratified 3D Voxel Column Mesher:
        // - Tier 1 (64-192m): Full 3 stacked bodies + 4 material strata + all overhangs/tree trunks/cliffs
        // - Tier 2 (192-448m): 2 stacked bodies + 2 material strata + major >=4-block overhangs (cuts micro-strips!)
        // - Tiers 3-6 (448m-8km): Clean single-body surface + stronger color-merge greedy collapsing (zero sub-pixel overhangs!)
        final int minAirGap = minAirGapForTier(tier, cell);
        final int maxBodiesForTile = maxBodiesForTier(tier);
        final int maxStrataForTile = maxStrataForTier(tier);
        final int rgbMergeMask = (tier <= 2) ? 0xF8F8F8 : ((tier == 3) ? 0xF0F0F0 : 0xE0E0E0);
        final int skyMask = (tier <= 1) ? 0x0F : 0x0C;
        final ColumnBodyGrid grid = new ColumnBodyGrid(gridRes, tier <= 2, maxBodiesForTile, maxStrataForTile);

        int validCount = 0;
        int queriedCells = 0;
        boolean v2SectionReadByCrs = false;

        // PRIORITY 1: Direct FullDataToRenderDataTransformer -> ColumnRenderSource (zero-reflection palette + 2x2 downsample)
        if (fullDataProvider != null && renderSourceAvailable) {
            int[] crsCounts = trySampleColumnRenderSource(
                    fullDataProvider, level, dim, tier, rx, rz, gridRes, cell, minAirGap, rgbMergeMask, baseX, baseZ,
                    nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ, grid);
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
                    fullDataProvider, level, minHeight, tier, rx, rz, gridRes, tileBlocks, cell, minAirGap, rgbMergeMask, baseX, baseZ,
                    nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ, grid);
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
            int[] slMinY = new int[32];
            int[] slMaxY = new int[32];
            int[] slRgb = new int[32];
            byte[] slAlpha = new byte[32];
            byte[] slSky = new byte[32];
            byte[] slBlk = new byte[32];
            byte[] slTopTex = new byte[32];
            byte[] slSideTex = new byte[32];
            boolean[] slWater = new boolean[32];
            for (int gz = 0; gz < gridRes; gz++) {
                int wz = baseZ + gz * cell + (cell >> 1);
                int cz = wz >> 4;
                for (int gx = 0; gx < gridRes; gx++) {
                    int wx = baseX + gx * cell + (cell >> 1);
                    if (wx >= innerMinX && wx < innerMaxX && wz >= innerMinZ && wz < innerMaxZ) {
                        continue;
                    }
                    int cx = wx >> 4;
                    if (tier <= 2 && !nearOcc.isEmpty() && nearOcc.contains(packChunkCol(cx, cz))) {
                        continue;
                    }
                    queriedCells++;

                    Object res = mGetColumnDataAtBlockPos.invoke(terrainRepo, level, wx, wz, localSoftCache);
                    if (res == null || !Boolean.TRUE.equals(fResultSuccess.get(res))) continue;
                    Object[] pts = (Object[]) fResultPayload.get(res);
                    if (pts == null || pts.length == 0) continue;

                    int sc = 0;
                    for (Object pt : pts) {
                        if (pt == null) continue;
                        Object bs = fPtBlockState.get(pt);
                        if (bs == null || isBlockStateAir(bs)) continue;
                        int ty = fPtTopY.getInt(pt);
                        int by = fPtBottomY.getInt(pt);
                        if (ty <= by) continue;
                        if (sc >= slMinY.length) {
                            int nextLen = slMinY.length * 2;
                            slMinY = java.util.Arrays.copyOf(slMinY, nextLen);
                            slMaxY = java.util.Arrays.copyOf(slMaxY, nextLen);
                            slRgb = java.util.Arrays.copyOf(slRgb, nextLen);
                            slAlpha = java.util.Arrays.copyOf(slAlpha, nextLen);
                            slSky = java.util.Arrays.copyOf(slSky, nextLen);
                            slBlk = java.util.Arrays.copyOf(slBlk, nextLen);
                            slTopTex = java.util.Arrays.copyOf(slTopTex, nextLen);
                            slSideTex = java.util.Arrays.copyOf(slSideTex, nextLen);
                            slWater = java.util.Arrays.copyOf(slWater, nextLen);
                        }
                        boolean isW = isWaterBlockState(bs);
                        slMinY[sc] = by;
                        slMaxY[sc] = ty;
                        slRgb[sc] = resolveColumnColor(level, bs, fPtBiome.get(pt), wx, ty, wz) & 0xFFFFFF;
                        slAlpha[sc] = (byte) (isW ? 10 : 15);
                        slSky[sc] = (byte) Math.max(0, Math.min(15, fPtSkyLight.getInt(pt)));
                        slBlk[sc] = (byte) Math.max(0, Math.min(15, fPtBlockLight.getInt(pt)));
                        slTopTex[sc] = 0;
                        slSideTex[sc] = 0;
                        slWater[sc] = isW;
                        sc++;
                    }
                    if (sc == 0) continue;
                    int idx = gz * gridRes + gx;
                    if (grid.populateColumnFromSlices(
                            idx, sc, slMinY, slMaxY, slRgb, slAlpha, slSky, slBlk, slTopTex, slSideTex, slWater,
                            minAirGap, rgbMergeMask)) {
                        validCount++;
                    }
                }
            }
        }

        if (validCount == 0) {
            return new TileBuildResult(tileKey, dim, tier, rx, rz, null, queriedCells == 0, false, false, cutSig);
        }

        // Bounded horizontal open-air connectivity filter: keeps all tree canopies, cliff overhangs, arches, bridges &
        // floating islands hollow while welding sealed subterranean caves cleanly so buried mountain caves cost 0 tris!
        grid.filterBuriedCaveGaps(dim, tier, cell, minHeight, minAirGap);

        // Watertight round-to-nearest height quantization on far tiers (T3=2, T4=4, T5=4, T6=8; skip water so sea level stays exact,
        // and floor-quantize cells touching the inner-ring cutout border so outer rings NEVER poke +1..+4 blocks above inner rings!)
        if (tier >= 3) {
            grid.quantizeFarTierHeights(dim, tier, minHeight, minAirGap, baseX, baseZ, cell, innerMinX, innerMaxX, innerMinZ, innerMaxZ);
        }

        boolean partialCoverage = (queriedCells >= 16) && (validCount * 100 < queriedCells * 85);

        // #6: Publish this tile's 4 outer multi-body border strips and query same-tier neighbors
        TileBorderHeights myBorders = TileBorderHeights.fromBodyGrid(grid);
        if (waveEpoch == configEpoch.get() && dim == currentDim && !shutdownFlag.get()) {
            tileBorderCache.put(tileKey, myBorders);
        }
        TileBorderHeights northNbr = tileBorderCache.get(packTileKey(dim, tier, rx, rz - 1));
        TileBorderHeights southNbr = tileBorderCache.get(packTileKey(dim, tier, rx, rz + 1));
        TileBorderHeights westNbr = tileBorderCache.get(packTileKey(dim, tier, rx - 1, rz));
        TileBorderHeights eastNbr = tileBorderCache.get(packTileKey(dim, tier, rx + 1, rz));

        // Cap initial scratch allocation to 4096 quads (192 KB; grows dynamically if needed) — eliminates 6.3 MB G1GC humongous churn on T6!
        CompactQuadBuilder qb = new CompactQuadBuilder(Math.min(validCount * 2, 4096));
        meshColumnBodyGrid(grid, tier, cell, rgbMergeMask, skyMask, northNbr, southNbr, westNbr, eastNbr, qb);

        if (qb.quadCount == 0) {
            return new TileBuildResult(tileKey, dim, tier, rx, rz, null, true, false, false, cutSig);
        }
        byte[] frame = encodeDhLodCompactQuads(dim, tier, rx, rz, qb.rawBytes, qb.quadCount);
        TileBuildResult out = new TileBuildResult(tileKey, dim, tier, rx, rz, frame, false, false, partialCoverage, cutSig);
        out.triCount = qb.quadCount * 2;
        return out;
    }

    static final int MAX_BODIES = 3;
    static final int MAX_STRATA = 4;

    static int maxBodiesForTier(int tier) {
        if (tier <= 1) return MAX_BODIES;
        if (tier == 2) return 2;
        return 1;
    }

    static int maxStrataForTier(int tier) {
        if (tier <= 1) return MAX_STRATA;
        if (tier == 2) return 2;
        return 1;
    }

    /**
     * Compact, allocation-free 3D multi-body + multi-strata voxel column grid for Distant Horizons LOD tiles.
     * Each `(gx, gz)` column holds up to `maxBodies` air-separated solid/water bodies sorted top-to-bottom,
     * and each body on Tier 1..2 preserves up to `maxStrata` vertical material strata (e.g., grass -> dirt -> stone,
     * or leaves -> wood trunk) so near/mid overhangs stay hollow while far tiers (T3-T6) collapse aggressively.
     */
    static final class ColumnBodyGrid {
        final int gridRes;
        final int gridCells;
        final boolean storeStrata;
        final int maxBodies;
        final int maxStrata;
        final byte[] bodyCount;
        final int[] bTopY;
        final int[] bBotY;
        final int[] bTopRgb;
        final int[] bBotRgb;
        final byte[] bTopSky;
        final byte[] bTopBlk;
        final byte[] bTopTex;
        final byte[] bBotTex;
        final boolean[] bWater;
        final boolean[] bExteriorBottom;
        final byte[] sCount;
        final int[] sTopY;
        final int[] sBotY;
        final int[] sRgb;
        final byte[] sSideTex;

        ColumnBodyGrid(int gridRes, boolean storeStrata) {
            this(gridRes, storeStrata, MAX_BODIES, MAX_STRATA);
        }

        ColumnBodyGrid(int gridRes, boolean storeStrata, int maxBodies) {
            this(gridRes, storeStrata, maxBodies, MAX_STRATA);
        }

        ColumnBodyGrid(int gridRes, boolean storeStrata, int maxBodies, int maxStrata) {
            this.gridRes = gridRes;
            this.gridCells = gridRes * gridRes;
            this.storeStrata = storeStrata;
            this.maxBodies = Math.max(1, Math.min(MAX_BODIES, maxBodies));
            this.maxStrata = Math.max(1, Math.min(MAX_STRATA, maxStrata));
            int totalBodies = gridCells * MAX_BODIES;
            this.bodyCount = new byte[gridCells];
            this.bTopY = new int[totalBodies];
            this.bBotY = new int[totalBodies];
            this.bTopRgb = new int[totalBodies];
            this.bBotRgb = new int[totalBodies];
            this.bTopSky = new byte[totalBodies];
            this.bTopBlk = new byte[totalBodies];
            this.bTopTex = new byte[totalBodies];
            this.bBotTex = new byte[totalBodies];
            this.bWater = new boolean[totalBodies];
            this.bExteriorBottom = new boolean[totalBodies];
            if (storeStrata) {
                int totalStrata = totalBodies * MAX_STRATA;
                this.sCount = new byte[totalBodies];
                this.sTopY = new int[totalStrata];
                this.sBotY = new int[totalStrata];
                this.sRgb = new int[totalStrata];
                this.sSideTex = new byte[totalStrata];
            } else {
                this.sCount = null;
                this.sTopY = null;
                this.sBotY = null;
                this.sRgb = null;
                this.sSideTex = null;
            }
        }

        /**
         * Sorts raw slices top-to-bottom (`maxY` descending), merges strictly contiguous opaque slices (`sMaxY >= curBotY`)
         * into multi-strata bodies without EVER bridging real air gaps, and applies Beer-Lambert depth tinting to water.
         */
        boolean populateColumnFromSlices(
                int idx,
                int sliceCount,
                int[] minY,
                int[] maxY,
                int[] rgb,
                byte[] alpha4,
                byte[] sky,
                byte[] blk,
                byte[] topTex,
                byte[] sideTex,
                boolean[] isWater,
                int minAirGap,
                int rgbMergeMask) {
            if (sliceCount <= 0) return false;
            // Tiny in-place insertion sort by maxY descending (usually already sorted -> O(n)!)
            for (int i = 1; i < sliceCount; i++) {
                int keyMax = maxY[i];
                if (keyMax <= maxY[i - 1]) continue;
                int keyMin = minY[i];
                int keyRgb = rgb[i];
                byte keyA = alpha4[i];
                byte keySky = sky[i];
                byte keyBlk = blk[i];
                byte keyTopT = topTex[i];
                byte keySideT = sideTex[i];
                boolean keyW = isWater[i];
                int j = i - 1;
                while (j >= 0 && maxY[j] < keyMax) {
                    maxY[j + 1] = maxY[j];
                    minY[j + 1] = minY[j];
                    rgb[j + 1] = rgb[j];
                    alpha4[j + 1] = alpha4[j];
                    sky[j + 1] = sky[j];
                    blk[j + 1] = blk[j];
                    topTex[j + 1] = topTex[j];
                    sideTex[j + 1] = sideTex[j];
                    isWater[j + 1] = isWater[j];
                    j--;
                }
                int dst = j + 1;
                maxY[dst] = keyMax;
                minY[dst] = keyMin;
                rgb[dst] = keyRgb;
                alpha4[dst] = keyA;
                sky[dst] = keySky;
                blk[dst] = keyBlk;
                topTex[dst] = keyTopT;
                sideTex[dst] = keySideT;
                isWater[dst] = keyW;
            }

            final int baseBody = idx * MAX_BODIES;
            int bc = 0;

            for (int i = 0; i < sliceCount; i++) {
                int sMax = maxY[i];
                int sMin = minY[i];
                int a4 = alpha4[i] & 0xFF;
                if (sMax <= sMin || a4 == 0) continue;
                boolean w = isWater[i];
                if (a4 < 15 && !w) continue; // skip non-water glass/cobweb fragments

                int sColor = rgb[i] & 0xFFFFFF;
                if (w) {
                    // Find highest opaque seabed below this water slice for Beer-Lambert depth tint
                    int seabedMaxY = Integer.MIN_VALUE;
                    int seabedRgb = 0;
                    int seabedMinY = sMin;
                    for (int j = i + 1; j < sliceCount; j++) {
                        if ((alpha4[j] & 0xFF) == 15 && maxY[j] > minY[j] && maxY[j] <= sMax) {
                            seabedMaxY = maxY[j];
                            seabedRgb = rgb[j] & 0xFFFFFF;
                            seabedMinY = minY[j];
                            break;
                        }
                    }
                    if (seabedMaxY != Integer.MIN_VALUE && seabedMaxY < sMax) {
                        int waterDepth = Math.max(1, sMax - seabedMaxY);
                        float trans = 0.28f * (float) Math.exp(-waterDepth * 0.45);
                        int wr = (sColor >> 16) & 0xFF;
                        int wg = (sColor >> 8) & 0xFF;
                        int wb = sColor & 0xFF;
                        int sr = (seabedRgb >> 16) & 0xFF;
                        int sg = (seabedRgb >> 8) & 0xFF;
                        int sb = seabedRgb & 0xFF;
                        sColor = (clampByte(Math.round(wr * (1.0f - trans) + sr * trans)) << 16)
                                | (clampByte(Math.round(wg * (1.0f - trans) + sg * trans)) << 8)
                                | clampByte(Math.round(wb * (1.0f - trans) + sb * trans));
                    }
                    // If already inside a water body, absorb; otherwise start water body and stop scanning underwater caves
                    if (bc > 0 && bWater[baseBody + bc - 1]) {
                        int prevB = baseBody + bc - 1;
                        bBotY[prevB] = Math.min(bBotY[prevB], Math.min(sMin, seabedMinY));
                        continue;
                    }
                    if (bc >= maxBodies) break;
                    // Check air gap from previous opaque body above
                    if (bc > 0) {
                        int prevB = baseBody + bc - 1;
                        int gap = bBotY[prevB] - sMax;
                        if (gap < minAirGap) continue;
                    }
                    int curB = baseBody + bc;
                    bTopY[curB] = sMax;
                    bBotY[curB] = Math.min(sMin, Math.min(seabedMinY, sMax - 1));
                    bTopRgb[curB] = sColor;
                    bBotRgb[curB] = sColor;
                    bTopSky[curB] = sky[i];
                    bTopBlk[curB] = blk[i];
                    bTopTex[curB] = 0;
                    bBotTex[curB] = 0;
                    bWater[curB] = true;
                    if (storeStrata) {
                        sCount[curB] = 1;
                        int st0 = curB * MAX_STRATA;
                        sTopY[st0] = sMax;
                        sBotY[st0] = bBotY[curB];
                        sRgb[st0] = sColor;
                        sSideTex[st0] = 0;
                    }
                    bc++;
                    // Stop below water surface (seabed & underwater rock are occluded beneath water!)
                    break;
                }

                // Opaque solid slice
                if (bc > 0) {
                    int prevB = baseBody + bc - 1;
                    if (bWater[prevB]) break;
                    int prevBot = bBotY[prevB];
                    int gap = prevBot - sMax;
                    if (gap <= 0 || gap < minAirGap) {
                        // Strictly contiguous (gap <= 0) OR sub-threshold far-tier gap -> extend current solid body & record material stratum
                        if (sMin < prevBot) {
                            int clipTop = Math.min(sMax, prevBot);
                            bBotY[prevB] = sMin;
                            bBotRgb[prevB] = sColor;
                            bBotTex[prevB] = sideTex[i];
                            if (storeStrata) {
                                appendStratum(prevB, clipTop, sMin, sColor, sideTex[i], rgbMergeMask);
                            }
                        }
                        continue;
                    }
                    if (bc >= maxBodies) {
                        // Already at maxBodies: do not merge across a real air gap into the last body!
                        break;
                    }
                }

                int curB = baseBody + bc;
                bTopY[curB] = sMax;
                bBotY[curB] = Math.min(sMin, sMax - 1);
                bTopRgb[curB] = sColor;
                bBotRgb[curB] = sColor;
                bTopSky[curB] = sky[i];
                bTopBlk[curB] = blk[i];
                bTopTex[curB] = topTex[i];
                bBotTex[curB] = sideTex[i];
                bWater[curB] = false;
                if (storeStrata) {
                    sCount[curB] = 1;
                    int st0 = curB * MAX_STRATA;
                    sTopY[st0] = sMax;
                    sBotY[st0] = bBotY[curB];
                    sRgb[st0] = sColor;
                    sSideTex[st0] = sideTex[i];
                }
                bc++;
            }

            bodyCount[idx] = (byte) bc;
            return bc > 0;
        }

        private void appendStratum(int bIdx, int topY, int botY, int rgb, byte sideTex, int rgbMergeMask) {
            int cnt = sCount[bIdx] & 0xFF;
            int baseSt = bIdx * MAX_STRATA;
            if (cnt > 0) {
                int last = baseSt + cnt - 1;
                if ((sSideTex[last] == sideTex && roundRgbMask(sRgb[last], rgbMergeMask) == roundRgbMask(rgb, rgbMergeMask))
                        || cnt >= maxStrata) {
                    if (botY < sBotY[last]) sBotY[last] = botY;
                    return;
                }
                // Keep strata gap-free if welding a tiny sub-threshold gap on T3
                if (topY < sBotY[last]) sBotY[last] = topY;
            }
            int st = baseSt + cnt;
            sTopY[st] = topY;
            sBotY[st] = botY;
            sRgb[st] = rgb;
            sSideTex[st] = sideTex;
            sCount[bIdx] = (byte) (cnt + 1);
        }

        /**
         * Bounded Horizontal Open-Air Connectivity Filter:
         * - Keeps every air gap between body[k] and body[k+1] that is:
         *   (a) in a cavern dimension (`dim == -1` Nether), OR
         *   (b) directly skylit (`lower.bTopSky > 0`), OR
         *   (c) horizontally open to an adjacent lower open-sky column (`neighborTopY < gapTop`), OR
         *   (d) connected horizontally through overlapping air pockets within `maxSteps = clamp(24 / cell, 3, 24)` steps of a seed!
         * - Welds any remaining sealed subterranean cave gap cleanly into a single solid body (0 wasted cave triangles!).
         * - Marks `bExteriorBottom` on every body sitting above open air OR floating over void (`botY > minHeight + max(4, minAirGap)`).
         */
        void filterBuriedCaveGaps(int dim, int cell, int minHeight, int minAirGap) {
            filterBuriedCaveGaps(dim, 1, cell, minHeight, minAirGap);
        }

        void filterBuriedCaveGaps(int dim, int tier, int cell, int minHeight, int minAirGap) {
            final int maxGaps = MAX_BODIES - 1;
            final int totalGapSlots = gridCells * maxGaps;
            if (dim == -1) {
                for (int i = 0; i < gridCells; i++) {
                    int bc = bodyCount[i] & 0xFF;
                    if (bc <= 0) continue;
                    int baseB = i * MAX_BODIES;
                    for (int k = 0; k < bc - 1; k++) {
                        bExteriorBottom[baseB + k] = !bWater[baseB + k];
                    }
                    int lastB = baseB + bc - 1;
                    bExteriorBottom[lastB] = !bWater[lastB] && (bBotY[lastB] > minHeight + Math.max(4, minAirGap));
                }
                return;
            }

            // Skylight already bounces ~14 blocks horizontally in Minecraft; +8 dark steps = ~44-block-wide dark arch
            // stays 100% hollow while stopping subterranean mountain cave flooding (~90% fewer cave tris for 90 fps!).
            final int maxSteps = (tier <= 2)
                    ? Math.max(3, Math.min(8, 8 / Math.max(1, cell)))
                    : Math.max(2, Math.min(4, 8 / Math.max(1, cell)));
            byte[] gapDist = new byte[totalGapSlots]; // 0 = unvisited/sealed, 1..maxSteps+1 = open air at dist (d-1)
            int[] queue = new int[totalGapSlots];
            int head = 0;
            int tail = 0;

            for (int gz = 0; gz < gridRes; gz++) {
                for (int gx = 0; gx < gridRes; gx++) {
                    int i = gz * gridRes + gx;
                    int bc = bodyCount[i] & 0xFF;
                    if (bc <= 1) continue;
                    int baseB = i * MAX_BODIES;
                    for (int k = 0; k < bc - 1; k++) {
                        int gapTop = bBotY[baseB + k];
                        int gapBot = bTopY[baseB + k + 1];
                        boolean open = (bTopSky[baseB + k + 1] & 0xFF) > 0;
                        if (!open && (gapTop - gapBot) >= 2) {
                            if (gx > 0 && isNeighborSkyBelow(i - 1, gapTop)) open = true;
                            else if (gx + 1 < gridRes && isNeighborSkyBelow(i + 1, gapTop)) open = true;
                            else if (gz > 0 && isNeighborSkyBelow(i - gridRes, gapTop)) open = true;
                            else if (gz + 1 < gridRes && isNeighborSkyBelow(i + gridRes, gapTop)) open = true;
                        }
                        if (open) {
                            int slot = i * maxGaps + k;
                            gapDist[slot] = 1;
                            queue[tail++] = slot;
                        }
                    }
                }
            }

            while (head < tail) {
                int slot = queue[head++];
                int d = gapDist[slot] & 0xFF;
                if (d > maxSteps) continue;
                int i = slot / maxGaps;
                int k = slot % maxGaps;
                int gx = i % gridRes;
                int gz = i / gridRes;
                int baseB = i * MAX_BODIES;
                int gTop = bBotY[baseB + k];
                int gBot = bTopY[baseB + k + 1];
                if ((gTop - gBot) < 2) continue;
                byte nextD = (byte) (d + 1);

                if (gx > 0) tail = tryPropagateGap(i - 1, gBot, gTop, nextD, maxGaps, gapDist, queue, tail);
                if (gx + 1 < gridRes) tail = tryPropagateGap(i + 1, gBot, gTop, nextD, maxGaps, gapDist, queue, tail);
                if (gz > 0) tail = tryPropagateGap(i - gridRes, gBot, gTop, nextD, maxGaps, gapDist, queue, tail);
                if (gz + 1 < gridRes) tail = tryPropagateGap(i + gridRes, gBot, gTop, nextD, maxGaps, gapDist, queue, tail);
            }

            // Weld any unreached (buried subterranean cave) gap cleanly & mark exterior bottoms
            final int voidThreshold = minHeight + Math.max(4, minAirGap);
            for (int i = 0; i < gridCells; i++) {
                int bc = bodyCount[i] & 0xFF;
                if (bc <= 0) continue;
                int baseB = i * MAX_BODIES;
                int write = 0;
                for (int k = 0; k < bc; k++) {
                    if (k == 0) {
                        write = 0;
                        continue;
                    }
                    boolean gapOpen = gapDist[i * maxGaps + (k - 1)] != 0;
                    if (!gapOpen) {
                        // Weld body k into body write (sealed subterranean cave!)
                        int dstB = baseB + write;
                        int srcB = baseB + k;
                        bBotY[dstB] = Math.min(bBotY[dstB], bBotY[srcB]);
                        bBotRgb[dstB] = bBotRgb[srcB];
                        bBotTex[dstB] = bBotTex[srcB];
                        if (storeStrata) {
                            int dstCnt = sCount[dstB] & 0xFF;
                            if (dstCnt > 0) {
                                int lastSt = dstB * MAX_STRATA + dstCnt - 1;
                                sBotY[lastSt] = Math.min(sBotY[lastSt], bBotY[dstB]);
                            }
                        }
                    } else {
                        write++;
                        if (write != k) {
                            copyBody(baseB + k, baseB + write);
                        }
                    }
                }
                int finalBc = write + 1;
                bodyCount[i] = (byte) finalBc;
                final int minCeilingGap = (tier <= 1) ? 1 : 4;
                for (int k = 0; k < finalBc - 1; k++) {
                    int b = baseB + k;
                    int below = baseB + k + 1;
                    bExteriorBottom[b] = (tier <= 2) && !bWater[b] && (bBotY[b] - bTopY[below] >= minCeilingGap);
                }
                int lastB = baseB + finalBc - 1;
                bExteriorBottom[lastB] = (tier <= 2 || dim == 1) && !bWater[lastB] && (bBotY[lastB] > voidThreshold);
            }
        }

        private boolean isNeighborSkyBelow(int nIdx, int gapTopY) {
            if (bodyCount[nIdx] == 0) return false;
            return bTopY[nIdx * MAX_BODIES] < gapTopY;
        }

        private int tryPropagateGap(
                int nIdx, int gBot, int gTop, byte nextD, int maxGaps, byte[] gapDist, int[] queue, int tail) {
            int nBc = bodyCount[nIdx] & 0xFF;
            if (nBc <= 1) return tail;
            int nBase = nIdx * MAX_BODIES;
            for (int nk = 0; nk < nBc - 1; nk++) {
                int nSlot = nIdx * maxGaps + nk;
                if (gapDist[nSlot] != 0) continue;
                int nTop = bBotY[nBase + nk];
                int nBot = bTopY[nBase + nk + 1];
                if (Math.min(gTop, nTop) > Math.max(gBot, nBot)) {
                    gapDist[nSlot] = nextD;
                    queue[tail++] = nSlot;
                }
            }
            return tail;
        }

        private void copyBody(int srcB, int dstB) {
            bTopY[dstB] = bTopY[srcB];
            bBotY[dstB] = bBotY[srcB];
            bTopRgb[dstB] = bTopRgb[srcB];
            bBotRgb[dstB] = bBotRgb[srcB];
            bTopSky[dstB] = bTopSky[srcB];
            bTopBlk[dstB] = bTopBlk[srcB];
            bTopTex[dstB] = bTopTex[srcB];
            bBotTex[dstB] = bBotTex[srcB];
            bWater[dstB] = bWater[srcB];
            bExteriorBottom[dstB] = bExteriorBottom[srcB];
            if (storeStrata) {
                int cnt = sCount[srcB] & 0xFF;
                sCount[dstB] = (byte) cnt;
                int srcSt = srcB * MAX_STRATA;
                int dstSt = dstB * MAX_STRATA;
                for (int s = 0; s < cnt; s++) {
                    sTopY[dstSt + s] = sTopY[srcSt + s];
                    sBotY[dstSt + s] = sBotY[srcSt + s];
                    sRgb[dstSt + s] = sRgb[srcSt + s];
                    sSideTex[dstSt + s] = sSideTex[srcSt + s];
                }
            }
        }

        void quantizeFarTierHeights(int tier, int minHeight, int minAirGap) {
            quantizeFarTierHeights(0, tier, minHeight, minAirGap);
        }

        void quantizeFarTierHeights(int dim, int tier, int minHeight, int minAirGap) {
            quantizeFarTierHeights(dim, tier, minHeight, minAirGap, 0, 0, 1,
                    Integer.MAX_VALUE, Integer.MIN_VALUE, Integer.MAX_VALUE, Integer.MIN_VALUE);
        }

        void quantizeFarTierHeights(
                int dim, int tier, int minHeight, int minAirGap,
                int baseX, int baseZ, int cell,
                int innerMinX, int innerMaxX, int innerMinZ, int innerMaxZ) {
            final int half = (tier <= 3) ? 1 : ((tier <= 5) ? 2 : 4);
            final int yMask = (tier <= 3) ? ~1 : ((tier <= 5) ? ~3 : ~7);
            final int voidThreshold = minHeight + Math.max(4, minAirGap);
            final boolean hasInnerBox = (innerMinX < innerMaxX && innerMinZ < innerMaxZ);
            final int seamMinX = hasInnerBox ? (innerMinX - cell) : Integer.MAX_VALUE;
            final int seamMaxX = hasInnerBox ? (innerMaxX + cell) : Integer.MIN_VALUE;
            final int seamMinZ = hasInnerBox ? (innerMinZ - cell) : Integer.MAX_VALUE;
            final int seamMaxZ = hasInnerBox ? (innerMaxZ + cell) : Integer.MIN_VALUE;
            for (int i = 0; i < gridCells; i++) {
                int bc = bodyCount[i] & 0xFF;
                if (bc <= 0) continue;
                int localHalf = half;
                if (hasInnerBox) {
                    int gx = i % gridRes;
                    int gz = i / gridRes;
                    int wx = baseX + gx * cell;
                    int wz = baseZ + gz * cell;
                    if (wx + cell > seamMinX && wx < seamMaxX && wz + cell > seamMinZ && wz < seamMaxZ) {
                        // Floor-quantize along inner ring seam so outer tier tucks cleanly under inner tier (zero upward poke-through!)
                        localHalf = 0;
                    }
                }
                int baseB = i * MAX_BODIES;
                for (int k = 0; k < bc; k++) {
                    int b = baseB + k;
                    if (!bWater[b]) {
                        int qTop = (bTopY[b] + localHalf) & yMask;
                        int qBot = Math.min(qTop - 1, (bBotY[b] + localHalf) & yMask);
                        bTopY[b] = qTop;
                        bBotY[b] = qBot;
                    }
                }
                int write = 0;
                for (int k = 1; k < bc; k++) {
                    int dstB = baseB + write;
                    int srcB = baseB + k;
                    if (bBotY[dstB] <= bTopY[srcB]) {
                        bBotY[dstB] = Math.min(bBotY[dstB], bBotY[srcB]);
                        bBotRgb[dstB] = bBotRgb[srcB];
                        bBotTex[dstB] = bBotTex[srcB];
                    } else {
                        write++;
                        if (write != k) copyBody(srcB, baseB + write);
                    }
                }
                int finalBc = write + 1;
                bodyCount[i] = (byte) finalBc;
                final int minCeilingGap = (tier <= 1) ? 1 : 4;
                for (int k = 0; k < finalBc - 1; k++) {
                    int b = baseB + k;
                    int below = baseB + k + 1;
                    bExteriorBottom[b] = (tier <= 2) && !bWater[b] && (bBotY[b] - bTopY[below] >= minCeilingGap);
                }
                int lastB = baseB + finalBc - 1;
                bExteriorBottom[lastB] = (tier <= 2 || dim == 1) && !bWater[lastB] && (bBotY[lastB] > voidThreshold);
            }
        }
    }

    /**
     * Exact 1D interval subtraction: computes `[y0 .. y1] \ union(neighbor[0..nCount-1])`.
     * - When `curIsExteriorBot` (tree canopy / cliff overhang / floating island), strictly stays within `[y0 .. y1]`.
     * - When neighbor is missing/culled (`nCount < 0`), water emits 0 intervals (no blue curtains!) while solid ground
     *   emits `[max(y0, y1 - borderSkirt) .. y1]` to cleanly seal ring boundaries.
     * - Land bordering water lowers the water occluder by `-1` block so coastal banks stay sealed under `-1/9m` water.
     */
    static int subtractNeighborIntervals(
            int y0,
            int y1,
            boolean curIsWater,
            boolean curIsExteriorBot,
            int borderSkirt,
            int maxInteriorDrop,
            int nCount,
            int[] nBot,
            int[] nTop,
            boolean[] nWater,
            int[] outY0,
            int[] outY1) {
        if (y1 <= y0) return 0;
        int effY0;
        if (nCount < 0) {
            if (curIsWater) return 0;
            effY0 = curIsExteriorBot ? y0 : Math.max(y0, y1 - borderSkirt);
            if (y1 <= effY0) return 0;
            outY0[0] = effY0;
            outY1[0] = y1;
            return 1;
        }
        effY0 = curIsExteriorBot ? y0 : Math.max(y0, y1 - maxInteriorDrop);
        if (y1 <= effY0) return 0;

        outY0[0] = effY0;
        outY1[0] = y1;
        int cnt = 1;

        for (int j = 0; j < nCount && cnt > 0; j++) {
            int occBot = nBot[j];
            int occTop = (!curIsWater && nWater[j]) ? (nTop[j] - 1) : nTop[j];
            if (occTop <= occBot) continue;

            int nextCnt = 0;
            int maxOut = outY0.length;
            int[] tmpY0 = new int[maxOut];
            int[] tmpY1 = new int[maxOut];
            for (int a = 0; a < cnt; a++) {
                int a0 = outY0[a];
                int a1 = outY1[a];
                if (occTop <= a0 || occBot >= a1) {
                    if (nextCnt < maxOut) {
                        tmpY0[nextCnt] = a0;
                        tmpY1[nextCnt] = a1;
                        nextCnt++;
                    }
                } else {
                    if (occBot > a0 && nextCnt < maxOut) {
                        tmpY0[nextCnt] = a0;
                        tmpY1[nextCnt] = occBot;
                        nextCnt++;
                    }
                    if (occTop < a1 && nextCnt < maxOut) {
                        tmpY0[nextCnt] = occTop;
                        tmpY1[nextCnt] = a1;
                        nextCnt++;
                    }
                }
            }
            for (int a = 0; a < nextCnt; a++) {
                outY0[a] = tmpY0[a];
                outY1[a] = tmpY1[a];
            }
            cnt = nextCnt;
        }
        return cnt;
    }

    static void meshColumnBodyGrid(
            ColumnBodyGrid grid,
            int tier,
            int cell,
            int rgbMergeMask,
            int skyMask,
            TileBorderHeights northNbr,
            TileBorderHeights southNbr,
            TileBorderHeights westNbr,
            TileBorderHeights eastNbr,
            CompactQuadBuilder qb) {
        final int gridRes = grid.gridRes;
        final int gridCells = grid.gridCells;
        final boolean[] visited = new boolean[gridCells];

        // 1. Precompute B10 valley crease AO for top surface (Body 0)
        final int[] top0RgbAo = new int[gridCells];
        final int[] top0MergeKey = new int[gridCells];
        for (int gz = 0; gz < gridRes; gz++) {
            for (int gx = 0; gx < gridRes; gx++) {
                int idx = gz * gridRes + gx;
                if (grid.bodyCount[idx] == 0) continue;
                int b0 = idx * MAX_BODIES;
                int y = grid.bTopY[b0];
                int raw = grid.bTopRgb[b0];
                if (!grid.bWater[b0]) {
                    int higher = 0;
                    if (gz > 0 && grid.bodyCount[idx - gridRes] > 0 && grid.bTopY[(idx - gridRes) * MAX_BODIES] >= y + 2) higher++;
                    if (gz + 1 < gridRes && grid.bodyCount[idx + gridRes] > 0 && grid.bTopY[(idx + gridRes) * MAX_BODIES] >= y + 2) higher++;
                    if (gx > 0 && grid.bodyCount[idx - 1] > 0 && grid.bTopY[(idx - 1) * MAX_BODIES] >= y + 2) higher++;
                    if (gx + 1 < gridRes && grid.bodyCount[idx + 1] > 0 && grid.bTopY[(idx + 1) * MAX_BODIES] >= y + 2) higher++;
                    if (higher > 0) {
                        float ao = (higher >= 3) ? 0.86f : 0.94f;
                        raw = (clampByte(Math.round(((raw >> 16) & 0xFF) * ao)) << 16)
                                | (clampByte(Math.round(((raw >> 8) & 0xFF) * ao)) << 8)
                                | clampByte(Math.round((raw & 0xFF) * ao));
                    }
                }
                top0RgbAo[idx] = raw;
                top0MergeKey[idx] = roundRgbMask(raw, rgbMergeMask);
            }
        }

        // 2. 2D Greedy Top (+Y) & Underside (-Y, normalIdx=1) Quads across ALL body layers (0..MAX_BODIES-1)
        for (int layer = 0; layer < MAX_BODIES; layer++) {
            boolean anyTop = false;
            boolean anyBot = false;
            for (int i = 0; i < gridCells; i++) {
                if ((grid.bodyCount[i] & 0xFF) > layer) {
                    anyTop = true;
                    if (grid.bExteriorBottom[i * MAX_BODIES + layer]) anyBot = true;
                }
            }
            if (!anyTop) break;

            // 2a. Top (+Y) 2D greedy merge
            java.util.Arrays.fill(visited, false);
            for (int gz = 0; gz < gridRes; gz++) {
                for (int gx = 0; gx < gridRes; gx++) {
                    int idx = gz * gridRes + gx;
                    if (visited[idx] || (grid.bodyCount[idx] & 0xFF) <= layer) continue;
                    int b = idx * MAX_BODIES + layer;
                    int y = grid.bTopY[b];
                    int rgb = (layer == 0) ? top0RgbAo[idx] : grid.bTopRgb[b];
                    int mk = (layer == 0) ? top0MergeKey[idx] : roundRgbMask(rgb, rgbMergeMask);
                    int sky = grid.bTopSky[b] & skyMask;
                    int blk = quantizeBlockLightForTier(grid.bTopBlk[b], tier);
                    boolean isW = grid.bWater[b];
                    byte tex = (tier >= 4 || isW) ? 0 : grid.bTopTex[b];

                    int w = 1;
                    while (gx + w < gridRes) {
                        int n = gz * gridRes + (gx + w);
                        if (visited[n] || (grid.bodyCount[n] & 0xFF) <= layer) break;
                        int nb = n * MAX_BODIES + layer;
                        int nMk = (layer == 0) ? top0MergeKey[n] : roundRgbMask(grid.bTopRgb[nb], rgbMergeMask);
                        if (grid.bTopY[nb] != y || nMk != mk
                                || (grid.bTopSky[nb] & skyMask) != sky
                                || quantizeBlockLightForTier(grid.bTopBlk[nb], tier) != blk
                                || grid.bWater[nb] != isW
                                || ((tier >= 4 || grid.bWater[nb]) ? 0 : grid.bTopTex[nb]) != tex) break;
                        w++;
                    }
                    int h = 1;
                    outerTopH:
                    while (gz + h < gridRes) {
                        for (int k = 0; k < w; k++) {
                            int n = (gz + h) * gridRes + (gx + k);
                            if (visited[n] || (grid.bodyCount[n] & 0xFF) <= layer) break outerTopH;
                            int nb = n * MAX_BODIES + layer;
                            int nMk = (layer == 0) ? top0MergeKey[n] : roundRgbMask(grid.bTopRgb[nb], rgbMergeMask);
                            if (grid.bTopY[nb] != y || nMk != mk
                                    || (grid.bTopSky[nb] & skyMask) != sky
                                    || quantizeBlockLightForTier(grid.bTopBlk[nb], tier) != blk
                                    || grid.bWater[nb] != isW
                                    || ((tier >= 4 || grid.bWater[nb]) ? 0 : grid.bTopTex[nb]) != tex) break outerTopH;
                        }
                        h++;
                    }
                    for (int dz = 0; dz < h; dz++) {
                        for (int dx = 0; dx < w; dx++) {
                            visited[(gz + dz) * gridRes + (gx + dx)] = true;
                        }
                    }
                    int x0 = gx * cell, x1 = (gx + w) * cell;
                    int z0 = gz * cell, z1 = (gz + h) * cell;
                    int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                    int fTop = isW ? 0x80 : 0;
                    qb.addQuad(x0, y, z0, fTop, x0, y, z1, fTop, x1, y, z1, fTop, x1, y, z0, fTop, rgb, tex & 0xFF, packedLight);
                }
            }

            // 2b. Underside (-Y, normalIdx=1) 2D greedy merge (back-face culled from above -> 0 sky overdraw!)
            if (anyBot) {
                java.util.Arrays.fill(visited, false);
                for (int gz = 0; gz < gridRes; gz++) {
                    for (int gx = 0; gx < gridRes; gx++) {
                        int idx = gz * gridRes + gx;
                        if (visited[idx] || (grid.bodyCount[idx] & 0xFF) <= layer) continue;
                        int b = idx * MAX_BODIES + layer;
                        if (!grid.bExteriorBottom[b]) continue;
                        int yb = grid.bBotY[b];
                        int rgb = grid.bBotRgb[b];
                        int mk = roundRgbMask(rgb, rgbMergeMask);
                        boolean hasLower = (grid.bodyCount[idx] & 0xFF) > (layer + 1);
                        int sky = (hasLower ? (grid.bTopSky[b + 1] & 0xF) : Math.max(4, (grid.bTopSky[b] & 0xF) - 3)) & skyMask;
                        int blk = quantizeBlockLightForTier(hasLower ? grid.bTopBlk[b + 1] : grid.bTopBlk[b], tier);
                        byte tex = (tier >= 4) ? 0 : grid.bBotTex[b];

                        int w = 1;
                        while (gx + w < gridRes) {
                            int n = gz * gridRes + (gx + w);
                            int nBc = grid.bodyCount[n] & 0xFF;
                            if (visited[n] || nBc <= layer) break;
                            int nb = n * MAX_BODIES + layer;
                            if (!grid.bExteriorBottom[nb] || grid.bBotY[nb] != yb
                                    || roundRgbMask(grid.bBotRgb[nb], rgbMergeMask) != mk
                                    || ((tier >= 4) ? 0 : grid.bBotTex[nb]) != tex) break;
                            boolean nHasLower = nBc > (layer + 1);
                            int nSky = (nHasLower ? (grid.bTopSky[nb + 1] & 0xF) : Math.max(4, (grid.bTopSky[nb] & 0xF) - 3)) & skyMask;
                            int nBlk = quantizeBlockLightForTier(nHasLower ? grid.bTopBlk[nb + 1] : grid.bTopBlk[nb], tier);
                            if (nSky != sky || nBlk != blk) break;
                            w++;
                        }
                        int h = 1;
                        outerBotH:
                        while (gz + h < gridRes) {
                            for (int k = 0; k < w; k++) {
                                int n = (gz + h) * gridRes + (gx + k);
                                int nBc = grid.bodyCount[n] & 0xFF;
                                if (visited[n] || nBc <= layer) break outerBotH;
                                int nb = n * MAX_BODIES + layer;
                                if (!grid.bExteriorBottom[nb] || grid.bBotY[nb] != yb
                                        || roundRgbMask(grid.bBotRgb[nb], rgbMergeMask) != mk
                                        || ((tier >= 4) ? 0 : grid.bBotTex[nb]) != tex) break outerBotH;
                                boolean nHasLower = nBc > (layer + 1);
                                int nSky = (nHasLower ? (grid.bTopSky[nb + 1] & 0xF) : Math.max(4, (grid.bTopSky[nb] & 0xF) - 3)) & skyMask;
                                int nBlk = quantizeBlockLightForTier(nHasLower ? grid.bTopBlk[nb + 1] : grid.bTopBlk[nb], tier);
                                if (nSky != sky || nBlk != blk) break outerBotH;
                            }
                            h++;
                        }
                        for (int dz = 0; dz < h; dz++) {
                            for (int dx = 0; dx < w; dx++) {
                                visited[(gz + dz) * gridRes + (gx + dx)] = true;
                            }
                        }
                        int x0 = gx * cell, x1 = (gx + w) * cell;
                        int z0 = gz * cell, z1 = (gz + h) * cell;
                        int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                        qb.addQuad(x0, yb, z0, 1, x1, yb, z0, 1, x1, yb, z1, 1, x0, yb, z1, 1, rgb, tex & 0xFF, packedLight);
                    }
                }
            }
        }

        // 3. Exact 1D Greedy-Merged Stratified Side Faces (+Z=2, -Z=3, +X=4, -X=5)
        final int borderSkirt = (tier == 1) ? 28 : (tier == 2 ? 32 : (tier == 3 ? 36 : (tier == 4 ? 42 : 48)));
        final int maxInteriorDrop = 96;
        final SideStripMerger merger = new SideStripMerger();
        for (int gz = 0; gz < gridRes; gz++) {
            emitStratifiedSideRow(grid, tier, cell, rgbMergeMask, skyMask, borderSkirt, maxInteriorDrop, 2, gz, southNbr, merger, qb);
            emitStratifiedSideRow(grid, tier, cell, rgbMergeMask, skyMask, borderSkirt, maxInteriorDrop, 3, gz, northNbr, merger, qb);
        }
        for (int gx = 0; gx < gridRes; gx++) {
            emitStratifiedSideRow(grid, tier, cell, rgbMergeMask, skyMask, borderSkirt, maxInteriorDrop, 4, gx, eastNbr, merger, qb);
            emitStratifiedSideRow(grid, tier, cell, rgbMergeMask, skyMask, borderSkirt, maxInteriorDrop, 5, gx, westNbr, merger, qb);
        }
    }

    private static final class SideStripMerger {
        static final int MAX_ACTIVE = 24;
        int prevCount = 0;
        final int[] pStart = new int[MAX_ACTIVE];
        final int[] pY0 = new int[MAX_ACTIVE];
        final int[] pY1 = new int[MAX_ACTIVE];
        final int[] pRgb = new int[MAX_ACTIVE];
        final int[] pMk = new int[MAX_ACTIVE];
        final int[] pTex = new int[MAX_ACTIVE];
        final int[] pPl = new int[MAX_ACTIVE];
        final boolean[] pWater = new boolean[MAX_ACTIVE];
        final boolean[] pAo = new boolean[MAX_ACTIVE];
        final boolean[] pUsed = new boolean[MAX_ACTIVE];

        int nextCount = 0;
        final int[] nStart = new int[MAX_ACTIVE];
        final int[] nY0 = new int[MAX_ACTIVE];
        final int[] nY1 = new int[MAX_ACTIVE];
        final int[] nRgb = new int[MAX_ACTIVE];
        final int[] nMk = new int[MAX_ACTIVE];
        final int[] nTex = new int[MAX_ACTIVE];
        final int[] nPl = new int[MAX_ACTIVE];
        final boolean[] nWater = new boolean[MAX_ACTIVE];
        final boolean[] nAo = new boolean[MAX_ACTIVE];

        final int[] nbrBot = new int[MAX_BODIES];
        final int[] nbrTop = new int[MAX_BODIES];
        final boolean[] nbrWater = new boolean[MAX_BODIES];
        final int[] expY0 = new int[8];
        final int[] expY1 = new int[8];

        void resetRow() {
            prevCount = 0;
            nextCount = 0;
        }

        void beginCell() {
            nextCount = 0;
            for (int i = 0; i < prevCount; i++) pUsed[i] = false;
        }

        void pushStrip(
                int colPos, int y0, int y1, int rgb, int mk, int tex, int pl, boolean isWater, boolean bottomAo,
                int faceIdx, int fixedCoord, int cell, CompactQuadBuilder qb) {
            for (int i = 0; i < prevCount; i++) {
                if (!pUsed[i] && pY0[i] == y0 && pY1[i] == y1 && pMk[i] == mk
                        && pTex[i] == tex && pPl[i] == pl && pWater[i] == isWater && pAo[i] == bottomAo) {
                    pUsed[i] = true;
                    if (nextCount < MAX_ACTIVE) {
                        nStart[nextCount] = pStart[i];
                        nY0[nextCount] = y0;
                        nY1[nextCount] = y1;
                        nRgb[nextCount] = pRgb[i];
                        nMk[nextCount] = mk;
                        nTex[nextCount] = tex;
                        nPl[nextCount] = pl;
                        nWater[nextCount] = isWater;
                        nAo[nextCount] = bottomAo;
                        nextCount++;
                    } else {
                        emitSideQuad(faceIdx, fixedCoord, pStart[i], colPos + 1, cell, y0, y1, pRgb[i], tex, pl, isWater, bottomAo, qb);
                    }
                    return;
                }
            }
            if (nextCount < MAX_ACTIVE) {
                nStart[nextCount] = colPos;
                nY0[nextCount] = y0;
                nY1[nextCount] = y1;
                nRgb[nextCount] = rgb;
                nMk[nextCount] = mk;
                nTex[nextCount] = tex;
                nPl[nextCount] = pl;
                nWater[nextCount] = isWater;
                nAo[nextCount] = bottomAo;
                nextCount++;
            } else {
                emitSideQuad(faceIdx, fixedCoord, colPos, colPos + 1, cell, y0, y1, rgb, tex, pl, isWater, bottomAo, qb);
            }
        }

        void endCell(int colPos, int faceIdx, int fixedCoord, int cell, CompactQuadBuilder qb) {
            for (int i = 0; i < prevCount; i++) {
                if (!pUsed[i]) {
                    emitSideQuad(faceIdx, fixedCoord, pStart[i], colPos, cell, pY0[i], pY1[i], pRgb[i], pTex[i], pPl[i], pWater[i], pAo[i], qb);
                }
            }
            prevCount = nextCount;
            for (int i = 0; i < nextCount; i++) {
                pStart[i] = nStart[i];
                pY0[i] = nY0[i];
                pY1[i] = nY1[i];
                pRgb[i] = nRgb[i];
                pMk[i] = nMk[i];
                pTex[i] = nTex[i];
                pPl[i] = nPl[i];
                pWater[i] = nWater[i];
                pAo[i] = nAo[i];
            }
        }

        void flushRow(int endPos, int faceIdx, int fixedCoord, int cell, CompactQuadBuilder qb) {
            for (int i = 0; i < prevCount; i++) {
                emitSideQuad(faceIdx, fixedCoord, pStart[i], endPos, cell, pY0[i], pY1[i], pRgb[i], pTex[i], pPl[i], pWater[i], pAo[i], qb);
            }
            prevCount = 0;
            nextCount = 0;
        }
    }

    private static void emitSideQuad(
            int faceIdx, int fixedCoord, int runStart, int runEnd, int cell,
            int yb, int yt, int rgb, int tex, int pl, boolean isWater, boolean bottomAo, CompactQuadBuilder qb) {
        int flags = encodeSkirtFaceFlags(faceIdx, isWater);
        if (faceIdx == 2) { // +Z
            int z1 = (fixedCoord + 1) * cell;
            int x0 = runStart * cell, x1 = runEnd * cell;
            if (bottomAo) qb.addSkirtQuad(x0, yt, z1, x0, yb, z1, x1, yb, z1, x1, yt, z1, flags, rgb, tex, pl);
            else qb.addQuad(x0, yt, z1, flags, x0, yb, z1, flags, x1, yb, z1, flags, x1, yt, z1, flags, rgb, tex, pl);
        } else if (faceIdx == 3) { // -Z
            int z0 = fixedCoord * cell;
            int x0 = runStart * cell, x1 = runEnd * cell;
            if (bottomAo) qb.addSkirtQuad(x1, yt, z0, x1, yb, z0, x0, yb, z0, x0, yt, z0, flags, rgb, tex, pl);
            else qb.addQuad(x1, yt, z0, flags, x1, yb, z0, flags, x0, yb, z0, flags, x0, yt, z0, flags, rgb, tex, pl);
        } else if (faceIdx == 4) { // +X
            int x1 = (fixedCoord + 1) * cell;
            int z0 = runStart * cell, z1 = runEnd * cell;
            if (bottomAo) qb.addSkirtQuad(x1, yt, z1, x1, yb, z1, x1, yb, z0, x1, yt, z0, flags, rgb, tex, pl);
            else qb.addQuad(x1, yt, z1, flags, x1, yb, z1, flags, x1, yb, z0, flags, x1, yt, z0, flags, rgb, tex, pl);
        } else { // -X (5)
            int x0 = fixedCoord * cell;
            int z0 = runStart * cell, z1 = runEnd * cell;
            if (bottomAo) qb.addSkirtQuad(x0, yt, z0, x0, yb, z0, x0, yb, z1, x0, yt, z1, flags, rgb, tex, pl);
            else qb.addQuad(x0, yt, z0, flags, x0, yb, z0, flags, x0, yb, z1, flags, x0, yt, z1, flags, rgb, tex, pl);
        }
    }

    private static void emitStratifiedSideRow(
            ColumnBodyGrid grid,
            int tier,
            int cell,
            int rgbMergeMask,
            int skyMask,
            int borderSkirt,
            int maxInteriorDrop,
            int faceIdx,
            int fixedCoord,
            TileBorderHeights nbrBorder,
            SideStripMerger m,
            CompactQuadBuilder qb) {
        final int gridRes = grid.gridRes;
        m.resetRow();
        for (int c = 0; c < gridRes; c++) {
            m.beginCell();
            int gx = (faceIdx <= 3) ? c : fixedCoord;
            int gz = (faceIdx <= 3) ? fixedCoord : c;
            int idx = gz * gridRes + gx;
            int bc = grid.bodyCount[idx] & 0xFF;
            if (bc > 0) {
                int ngx = gx + (faceIdx == 4 ? 1 : (faceIdx == 5 ? -1 : 0));
                int ngz = gz + (faceIdx == 2 ? 1 : (faceIdx == 3 ? -1 : 0));
                int nCount;
                if (ngx >= 0 && ngx < gridRes && ngz >= 0 && ngz < gridRes) {
                    int nIdx = ngz * gridRes + ngx;
                    int nbc = grid.bodyCount[nIdx] & 0xFF;
                    if (nbc == 0) {
                        nCount = -1;
                    } else {
                        nCount = nbc;
                        int nBase = nIdx * MAX_BODIES;
                        for (int j = 0; j < nbc; j++) {
                            m.nbrBot[j] = grid.bBotY[nBase + j];
                            m.nbrTop[j] = grid.bTopY[nBase + j];
                            m.nbrWater[j] = grid.bWater[nBase + j];
                        }
                    }
                } else if (nbrBorder != null) {
                    // faceIdx 2 (+Z) queries southNbr's north edge (0); 3 (-Z) -> northNbr's south (1);
                    // 4 (+X) -> eastNbr's west (2); 5 (-X) -> westNbr's east (3)
                    nCount = nbrBorder.copyEdgeBodies(faceIdx - 2, c, gridRes, m.nbrBot, m.nbrTop, m.nbrWater);
                } else {
                    nCount = -1;
                }

                int baseB = idx * MAX_BODIES;
                for (int k = 0; k < bc; k++) {
                    int b = baseB + k;
                    boolean isW = grid.bWater[b];
                    int expCount = subtractNeighborIntervals(
                            grid.bBotY[b], grid.bTopY[b], isW, grid.bExteriorBottom[b],
                            borderSkirt, maxInteriorDrop, nCount, m.nbrBot, m.nbrTop, m.nbrWater, m.expY0, m.expY1);
                    if (expCount <= 0) continue;

                    int sky = grid.bTopSky[b] & skyMask;
                    int blk = quantizeBlockLightForTier(grid.bTopBlk[b], tier);
                    int pl = ((sky & 0xF) << 4) | (blk & 0xF);

                    for (int ei = 0; ei < expCount; ei++) {
                        int ey0 = m.expY0[ei];
                        int ey1 = m.expY1[ei];
                        if (ey1 <= ey0) continue;
                        if (grid.storeStrata && !isW) {
                            int sc = grid.sCount[b] & 0xFF;
                            int stBase = b * MAX_STRATA;
                            for (int s = 0; s < sc; s++) {
                                int sy0 = Math.max(ey0, grid.sBotY[stBase + s]);
                                int sy1 = Math.min(ey1, grid.sTopY[stBase + s]);
                                if (sy1 <= sy0) continue;
                                int sRgb = grid.sRgb[stBase + s];
                                int sMk = roundRgbMask(sRgb, rgbMergeMask);
                                int sTex = (tier >= 4) ? 0 : (grid.sSideTex[stBase + s] & 0xFF);
                                m.pushStrip(c, sy0, sy1, sRgb, sMk, sTex, pl, false, sy0 == ey0, faceIdx, fixedCoord, cell, qb);
                            }
                        } else {
                            int rgb = grid.bTopRgb[b];
                            int mk = roundRgbMask(rgb, rgbMergeMask);
                            int tex = (tier >= 4 || isW) ? 0 : (grid.bBotTex[b] & 0xFF);
                            m.pushStrip(c, ey0, ey1, rgb, mk, tex, pl, isW, true, faceIdx, fixedCoord, cell, qb);
                        }
                    }
                }
            }
            m.endCell(c, faceIdx, fixedCoord, cell, qb);
        }
        m.flushRow(gridRes, faceIdx, fixedCoord, cell, qb);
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

    static int minAirGapForTier(int tier, int cell) {
        if (tier <= 1) return 1;
        if (tier == 2) return 2;
        if (tier == 3) return 3;
        if (tier == 4) return 6;
        return 10;
    }

    /**
     * Legacy 2-layer open-air connectivity test helper retained for compatibility with unit tests.
     */
    static void resolveExteriorOverhangs(
            int dim,
            int gridRes,
            int[] topY,
            int[] bottomY,
            boolean[] valid,
            boolean[] waterGrid,
            boolean[] voidOverhang,
            int[] subTopY,
            byte[] subSky,
            boolean[] candSubValid,
            boolean[] subValid,
            boolean[] overhangGrid) {
        final int n = gridRes * gridRes;
        if (dim == -1) {
            for (int i = 0; i < n; i++) {
                subValid[i] = candSubValid[i];
                overhangGrid[i] = valid[i] && (waterGrid == null || !waterGrid[i])
                        && (subValid[i] || (voidOverhang != null && voidOverhang[i]));
            }
            return;
        }

        int[] queue = new int[n];
        int head = 0;
        int tail = 0;

        for (int gz = 0; gz < gridRes; gz++) {
            for (int gx = 0; gx < gridRes; gx++) {
                int i = gz * gridRes + gx;
                if (!valid[i] || !candSubValid[i]) continue;
                boolean exterior = (subSky[i] & 0xFF) > 0;
                if (!exterior) {
                    int bot = bottomY[i];
                    if (gx > 0 && valid[i - 1] && topY[i - 1] < bot) exterior = true;
                    else if (gx + 1 < gridRes && valid[i + 1] && topY[i + 1] < bot) exterior = true;
                    else if (gz > 0 && valid[i - gridRes] && topY[i - gridRes] < bot) exterior = true;
                    else if (gz + 1 < gridRes && valid[i + gridRes] && topY[i + gridRes] < bot) exterior = true;
                }
                if (exterior) {
                    subValid[i] = true;
                    queue[tail++] = i;
                }
            }
        }

        while (head < tail) {
            int cur = queue[head++];
            int cx = cur % gridRes;
            int cz = cur / gridRes;
            int curBot = bottomY[cur];
            int curSub = subTopY[cur];
            if (cx > 0) tail = tryPropagateOverhangAir(cur - 1, curSub, curBot, bottomY, subTopY, candSubValid, subValid, queue, tail);
            if (cx + 1 < gridRes) tail = tryPropagateOverhangAir(cur + 1, curSub, curBot, bottomY, subTopY, candSubValid, subValid, queue, tail);
            if (cz > 0) tail = tryPropagateOverhangAir(cur - gridRes, curSub, curBot, bottomY, subTopY, candSubValid, subValid, queue, tail);
            if (cz + 1 < gridRes) tail = tryPropagateOverhangAir(cur + gridRes, curSub, curBot, bottomY, subTopY, candSubValid, subValid, queue, tail);
        }

        for (int i = 0; i < n; i++) {
            overhangGrid[i] = valid[i]
                    && (waterGrid == null || !waterGrid[i])
                    && (subValid[i] || (voidOverhang != null && voidOverhang[i]));
        }
    }

    private static int tryPropagateOverhangAir(
            int nb, int curSub, int curBot, int[] bottomY, int[] subTopY,
            boolean[] candSubValid, boolean[] subValid, int[] queue, int tail) {
        if (candSubValid[nb] && !subValid[nb]) {
            if (Math.min(curBot, bottomY[nb]) > Math.max(curSub, subTopY[nb])) {
                subValid[nb] = true;
                queue[tail++] = nb;
            }
        }
        return tail;
    }

    private static int clampSkirtForOverhang(int idx, int ny, int y, int borderSkirt, int[] bottomY, boolean[] overhangMask) {
        if (overhangMask != null && overhangMask[idx]) {
            return Math.max(ny, bottomY[idx]);
        }
        return ny;
    }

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
            int minAirGap,
            int rgbMergeMask,
            int baseX,
            int baseZ,
            Set<Long> nearOcc,
            int innerMinX,
            int innerMaxX,
            int innerMinZ,
            int innerMaxZ,
            ColumnBodyGrid grid) {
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
                                gridRes, cell, minAirGap, rgbMergeMask, baseX, baseZ, gxOff, gzOff, 64, 64, 0, 0, 64,
                                nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ, grid);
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
                                            gridRes, cell, minAirGap, rgbMergeMask, baseX, baseZ, subX * 64, subZ * 64, 64, 64,
                                            subX * parentSubSpan, subZ * parentSubSpan, parentSubSpan,
                                            nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ, grid);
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
                gridRes, cell, minAirGap, rgbMergeMask, baseX, baseZ, 0, 0, gridRes, gridRes, 0, 0, 64,
                nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ, grid);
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
            int minAirGap,
            int rgbMergeMask,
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
            ColumnBodyGrid grid) {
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
                    gridRes, cell, minAirGap, rgbMergeMask, baseX, baseZ, gxOffset, gzOffset, spanX, spanZ,
                    srcOffsetX, srcOffsetZ, srcSpan,
                    nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ, grid);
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

    private static boolean isWaterColorAlpha(int alpha4, int rgb) {
        if (alpha4 <= 0 || alpha4 >= 15) return false;
        int wr = (rgb >> 16) & 0xFF;
        int wg = (rgb >> 8) & 0xFF;
        int wb = rgb & 0xFF;
        return (wb > wr + 10 && wb >= wg - 5) || (wr < 130 && wg < 155 && wb >= wr && wb >= wg - 14);
    }

    private int[] sampleFromLoadedCrs(
            Object crs,
            int dim,
            int tier,
            int gridRes,
            int cell,
            int minAirGap,
            int rgbMergeMask,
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
            ColumnBodyGrid grid) {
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
            int[] tapRgb = new int[4];
            int[] tapSky = new int[4];
            int[] tapColBase = new int[4];
            boolean[] tapWater = new boolean[4];

            int[] slMinY = new int[maxSlices];
            int[] slMaxY = new int[maxSlices];
            int[] slRgb = new int[maxSlices];
            byte[] slAlpha = new byte[maxSlices];
            byte[] slSky = new byte[maxSlices];
            byte[] slBlk = new byte[maxSlices];
            byte[] slTopTex = new byte[maxSlices];
            byte[] slSideTex = new byte[maxSlices];
            boolean[] slWater = new boolean[maxSlices];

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
                    if (tier <= 2 && !nearOcc.isEmpty() && nearOcc.contains(packChunkCol(cx, cz))) {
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
                            int rgb = (r << 16) | (g << 8) | b;
                            if (a4 < 15 && !isWaterColorAlpha(a4, rgb)) continue;
                            int blk = (int) ((dp >>> 4) & 0xFL);
                            if (maxY > bestMaxY) {
                                if (bestAlpha == 15 && bestMaxY > seabedMaxY) {
                                    seabedMaxY = bestMaxY;
                                    seabedRgb = bestRgb;
                                }
                                bestMaxY = maxY;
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
                        if (bestBlk > maxFootprintBlk) maxFootprintBlk = bestBlk;

                        boolean isWater = isWaterColorAlpha(bestAlpha, bestRgb);
                        int finalRgb = bestRgb;
                        if (isWater && seabedMaxY != Integer.MIN_VALUE && seabedMaxY < bestMaxY) {
                            int waterDepth = Math.max(1, bestMaxY - seabedMaxY);
                            float trans = 0.28f * (float) Math.exp(-waterDepth * 0.45);
                            int wr = (bestRgb >> 16) & 0xFF;
                            int wg = (bestRgb >> 8) & 0xFF;
                            int wb = bestRgb & 0xFF;
                            int sr = (seabedRgb >> 16) & 0xFF;
                            int sg = (seabedRgb >> 8) & 0xFF;
                            int sb = seabedRgb & 0xFF;
                            finalRgb = (clampByte(Math.round(wr * (1.0f - trans) + sr * trans)) << 16)
                                    | (clampByte(Math.round(wg * (1.0f - trans) + sg * trans)) << 8)
                                    | clampByte(Math.round(wb * (1.0f - trans) + sb * trans));
                        }

                        tapY[tapCount] = bestMaxY;
                        tapRgb[tapCount] = finalRgb;
                        tapSky[tapCount] = bestSky;
                        tapColBase[tapCount] = colBase;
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

                    // Extract ALL real vertical slices of the representative column (preserving exact air gaps & material strata!)
                    int repColBase = tapColBase[rep];
                    int sc = 0;
                    for (int s = 0; s < maxSlices; s++) {
                        long dp = arr[repColBase + s];
                        if (dp == 0L) continue;
                        int a4 = (int) ((dp >>> 56) & 0xFL);
                        if (a4 == 0) continue;
                        int maxY = (int) ((dp >>> 20) & 0xFFFL) + yOffset;
                        int minY = (int) ((dp >>> 8) & 0xFFFL) + yOffset;
                        if (maxY <= minY) continue;
                        int r = (int) ((dp >>> 48) & 0xFFL);
                        int g = (int) ((dp >>> 40) & 0xFFL);
                        int b = (int) ((dp >>> 32) & 0xFFL);
                        int rgb = (r << 16) | (g << 8) | b;
                        boolean isW = isWaterColorAlpha(a4, rgb);
                        if (a4 < 15 && !isW) continue;
                        slMinY[sc] = minY;
                        slMaxY[sc] = maxY;
                        slRgb[sc] = rgb;
                        slAlpha[sc] = (byte) a4;
                        slSky[sc] = (byte) (dp & 0xFL);
                        slBlk[sc] = (byte) ((dp >>> 4) & 0xFL);
                        slWater[sc] = isW;
                        if (texIdxArr != null && !isW) {
                            int palIdx = texIdxArr[repColBase + s] & 0xFF;
                            if (palIdx < palTopSlots.length) {
                                slTopTex[sc] = palTopSlots[palIdx];
                                slSideTex[sc] = palSideSlots[palIdx];
                            } else {
                                slTopTex[sc] = 0;
                                slSideTex[sc] = 0;
                            }
                        } else {
                            slTopTex[sc] = 0;
                            slSideTex[sc] = 0;
                        }
                        sc++;
                    }
                    if (sc == 0) continue;

                    int idx = gz * gridRes + gx;
                    if (!grid.populateColumnFromSlices(
                            idx, sc, slMinY, slMaxY, slRgb, slAlpha, slSky, slBlk, slTopTex, slSideTex, slWater,
                            minAirGap, rgbMergeMask)) {
                        continue;
                    }
                    validCount++;

                    // Apply 2x2 anti-aliased top-surface color & footprint max(blockLight) on Body 0
                    int b0 = idx * MAX_BODIES;
                    if (tapCount > 1) {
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
                        if (sameClassCount > 0) {
                            int avgRgb = ((sumR / sameClassCount) << 16) | ((sumG / sameClassCount) << 8) | (sumB / sameClassCount);
                            grid.bTopRgb[b0] = avgRgb;
                            grid.bTopSky[b0] = (byte) (sumSky / sameClassCount);
                            if (grid.storeStrata && (grid.sCount[b0] & 0xFF) > 0) {
                                grid.sRgb[b0 * MAX_STRATA] = avgRgb;
                            }
                        }
                    }
                    if (maxFootprintBlk > (grid.bTopBlk[b0] & 0xF)) {
                        grid.bTopBlk[b0] = (byte) maxFootprintBlk;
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
     * Per-tier grid resolution across all 4 DH LOD quality modes (ZERO distance-based throttling — Vision Pro's
     * 3D head-pose FoV frustum culler handles GPU budget by culling everything behind/outside the user's FoV!):
     * - `0` Fast:           T1-6 = 32x32 (2/4/8/16/32/64 blk)
     * - `1` Ultra (90fps):  T1 = 64x64 (1 blk), T2-6 = 32x32 (4/8/16/32/64 blk)
     * - `2` Max:            T1-6 = 64x64 (1/2/4/8/16/32 blk — full native DH resolution across all ~8 km!)
     * - `3` Extreme <=8x8:  Uncapped warning tier! T1 = 64, T2-5 = 128, T6 = 256 (<= 8x8 blocks even at 9.2 km!)
     */
    private static int resolveGridRes(int tier, int qualityLevel) {
        if (qualityLevel >= 3) {
            if (tier >= 6) return GRID_RES_MAX;
            if (tier >= 2) return GRID_RES_ULTRA;
            return GRID_RES_HIGH;
        }
        if (qualityLevel == 2) {
            return GRID_RES_HIGH;
        }
        if (qualityLevel == 1) {
            return (tier <= 1) ? GRID_RES_HIGH : GRID_RES_FAST;
        }
        return GRID_RES_FAST;
    }

    /** World-space squared horizontal distance from a DH tile's center to `(px, pz)` for true radial nearest-first replay. */
    static long tileWorldDistSqToCenter(int[] coords, int px, int pz) {
        int tier = coords[1];
        long tileBlocks = 64L << Math.max(0, tier - 1);
        long cx = coords[2] * tileBlocks + (tileBlocks >> 1);
        long cz = coords[3] * tileBlocks + (tileBlocks >> 1);
        long dx = cx - px;
        long dz = cz - pz;
        return dx * dx + dz * dz;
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
            int minAirGap,
            int rgbMergeMask,
            int baseX,
            int baseZ,
            Set<Long> nearOcc,
            int innerMinX,
            int innerMaxX,
            int innerMinZ,
            int innerMaxZ,
            ColumnBodyGrid grid) {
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
            int[] slMinY = new int[32];
            int[] slMaxY = new int[32];
            int[] slRgb = new int[32];
            byte[] slAlpha = new byte[32];
            byte[] slSky = new byte[32];
            byte[] slBlk = new byte[32];
            byte[] slTopTex = new byte[32];
            byte[] slSideTex = new byte[32];
            boolean[] slWater = new boolean[32];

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
                    if (tier <= 2 && !nearOcc.isEmpty() && nearOcc.contains(packChunkCol(cx, cz))) {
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

                    int sc = 0;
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
                        if (sc >= slMinY.length) {
                            int nextLen = slMinY.length * 2;
                            slMinY = java.util.Arrays.copyOf(slMinY, nextLen);
                            slMaxY = java.util.Arrays.copyOf(slMaxY, nextLen);
                            slRgb = java.util.Arrays.copyOf(slRgb, nextLen);
                            slAlpha = java.util.Arrays.copyOf(slAlpha, nextLen);
                            slSky = java.util.Arrays.copyOf(slSky, nextLen);
                            slBlk = java.util.Arrays.copyOf(slBlk, nextLen);
                            slTopTex = java.util.Arrays.copyOf(slTopTex, nextLen);
                            slSideTex = java.util.Arrays.copyOf(slSideTex, nextLen);
                            slWater = java.util.Arrays.copyOf(slWater, nextLen);
                        }
                        int rawRgb = idRgb[id];
                        boolean isW = (kind == 3);
                        slMinY[sc] = by;
                        slMaxY[sc] = ty;
                        slRgb[sc] = ((((rawRgb >> 16) & 0xFF) & 0xFC) << 16)
                                | ((((rawRgb >> 8) & 0xFF) & 0xFC) << 8)
                                | ((rawRgb & 0xFF) & 0xFC);
                        slAlpha[sc] = (byte) (isW ? 10 : 15);
                        slSky[sc] = (byte) ((dp >>> 56) & 0xFL);
                        slBlk[sc] = (byte) ((dp >>> 60) & 0xFL);
                        slTopTex[sc] = 0;
                        slSideTex[sc] = 0;
                        slWater[sc] = isW;
                        sc++;
                    }
                    if (sc == 0) continue;

                    int idx = gz * gridRes + gx;
                    if (grid.populateColumnFromSlices(
                            idx, sc, slMinY, slMaxY, slRgb, slAlpha, slSky, slBlk, slTopTex, slSideTex, slWater,
                            minAirGap, rgbMergeMask)) {
                        validCount++;
                    }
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

    static final class TileBorderHeights {
        final int gridRes;
        // Edge indexing: 0 = North (gz==0), 1 = South (gz==gridRes-1), 2 = West (gx==0), 3 = East (gx==gridRes-1)
        final byte[][] edgeCount;
        final int[][] edgeTop;
        final int[][] edgeBot;
        final boolean[][] edgeWater;

        // Legacy single-height views retained for unit-test compatibility
        final int[] north, south, west, east;
        final int[] northTop, southTop, westTop, eastTop;
        final int[] northBot, southBot, westBot, eastBot;
        final boolean[] northWater, southWater, westWater, eastWater;

        private TileBorderHeights(
                int gridRes,
                byte[][] edgeCount, int[][] edgeTop, int[][] edgeBot, boolean[][] edgeWater,
                int[] north, int[] south, int[] west, int[] east,
                int[] northTop, int[] southTop, int[] westTop, int[] eastTop,
                int[] northBot, int[] southBot, int[] westBot, int[] eastBot,
                boolean[] northWater, boolean[] southWater, boolean[] westWater, boolean[] eastWater) {
            this.gridRes = gridRes;
            this.edgeCount = edgeCount;
            this.edgeTop = edgeTop;
            this.edgeBot = edgeBot;
            this.edgeWater = edgeWater;
            this.north = north;
            this.south = south;
            this.west = west;
            this.east = east;
            this.northTop = northTop;
            this.southTop = southTop;
            this.westTop = westTop;
            this.eastTop = eastTop;
            this.northBot = northBot;
            this.southBot = southBot;
            this.westBot = westBot;
            this.eastBot = eastBot;
            this.northWater = northWater;
            this.southWater = southWater;
            this.westWater = westWater;
            this.eastWater = eastWater;
        }

        static TileBorderHeights fromBodyGrid(ColumnBodyGrid grid) {
            final int res = grid.gridRes;
            byte[][] ec = new byte[4][res];
            int[][] et = new int[4][res * MAX_BODIES];
            int[][] eb = new int[4][res * MAX_BODIES];
            boolean[][] ew = new boolean[4][res * MAX_BODIES];
            for (int i = 0; i < res; i++) {
                copyGridCellToEdge(grid, i, 0, i, ec, et, eb, ew);                       // North (gz=0)
                copyGridCellToEdge(grid, (res - 1) * res + i, 1, i, ec, et, eb, ew);     // South (gz=res-1)
                copyGridCellToEdge(grid, i * res, 2, i, ec, et, eb, ew);                 // West  (gx=0)
                copyGridCellToEdge(grid, i * res + (res - 1), 3, i, ec, et, eb, ew);     // East  (gx=res-1)
            }
            return new TileBorderHeights(
                    res, ec, et, eb, ew,
                    null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null);
        }

        private static void copyGridCellToEdge(
                ColumnBodyGrid grid, int cellIdx, int edge, int pos,
                byte[][] ec, int[][] et, int[][] eb, boolean[][] ew) {
            int bc = grid.bodyCount[cellIdx] & 0xFF;
            ec[edge][pos] = (byte) bc;
            int srcBase = cellIdx * MAX_BODIES;
            int dstBase = pos * MAX_BODIES;
            for (int k = 0; k < bc; k++) {
                et[edge][dstBase + k] = grid.bTopY[srcBase + k];
                eb[edge][dstBase + k] = grid.bBotY[srcBase + k];
                ew[edge][dstBase + k] = grid.bWater[srcBase + k];
            }
        }

        int copyEdgeBodies(int edge, int i, int callerRes, int[] outBot, int[] outTop, boolean[] outWater) {
            if (edgeCount == null) return -1;
            int mapped = Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes));
            int bc = edgeCount[edge][mapped] & 0xFF;
            if (bc <= 0) return -1;
            int base = mapped * MAX_BODIES;
            for (int k = 0; k < bc; k++) {
                outBot[k] = edgeBot[edge][base + k];
                outTop[k] = edgeTop[edge][base + k];
                outWater[k] = edgeWater[edge][base + k];
            }
            return bc;
        }

        static TileBorderHeights fromGrid(
                int gridRes, int[] topY, int[] subTopY, boolean[] valid, boolean[] subValid, boolean[] waterGrid) {
            return fromGrid(gridRes, topY, null, subTopY, valid, subValid, subValid, waterGrid);
        }

        static TileBorderHeights fromGrid(
                int gridRes,
                int[] topY,
                int[] bottomY,
                int[] subTopY,
                boolean[] valid,
                boolean[] subValid,
                boolean[] overhangGrid,
                boolean[] waterGrid) {
            int[] n = new int[gridRes], s = new int[gridRes], w = new int[gridRes], e = new int[gridRes];
            int[] nt = new int[gridRes], st = new int[gridRes], wt = new int[gridRes], et = new int[gridRes];
            int[] nb = new int[gridRes], sb = new int[gridRes], wb = new int[gridRes], eb = new int[gridRes];
            boolean[] nw = new boolean[gridRes], sw = new boolean[gridRes], ww = new boolean[gridRes], ew = new boolean[gridRes];
            for (int i = 0; i < gridRes; i++) {
                int nIdx = i;
                int sIdx = (gridRes - 1) * gridRes + i;
                int wIdx = i * gridRes;
                int eIdx = i * gridRes + (gridRes - 1);
                n[i] = borderFloor(nIdx, topY, subTopY, valid, subValid, overhangGrid);
                s[i] = borderFloor(sIdx, topY, subTopY, valid, subValid, overhangGrid);
                w[i] = borderFloor(wIdx, topY, subTopY, valid, subValid, overhangGrid);
                e[i] = borderFloor(eIdx, topY, subTopY, valid, subValid, overhangGrid);
                nt[i] = valid[nIdx] ? topY[nIdx] : Integer.MIN_VALUE;
                st[i] = valid[sIdx] ? topY[sIdx] : Integer.MIN_VALUE;
                wt[i] = valid[wIdx] ? topY[wIdx] : Integer.MIN_VALUE;
                et[i] = valid[eIdx] ? topY[eIdx] : Integer.MIN_VALUE;
                nb[i] = (overhangGrid != null && overhangGrid[nIdx] && bottomY != null) ? bottomY[nIdx] : Integer.MIN_VALUE;
                sb[i] = (overhangGrid != null && overhangGrid[sIdx] && bottomY != null) ? bottomY[sIdx] : Integer.MIN_VALUE;
                wb[i] = (overhangGrid != null && overhangGrid[wIdx] && bottomY != null) ? bottomY[wIdx] : Integer.MIN_VALUE;
                eb[i] = (overhangGrid != null && overhangGrid[eIdx] && bottomY != null) ? bottomY[eIdx] : Integer.MIN_VALUE;
                if (waterGrid != null) {
                    nw[i] = waterGrid[nIdx];
                    sw[i] = waterGrid[sIdx];
                    ww[i] = waterGrid[wIdx];
                    ew[i] = waterGrid[eIdx];
                }
            }
            return new TileBorderHeights(gridRes, null, null, null, null, n, s, w, e, nt, st, wt, et, nb, sb, wb, eb, nw, sw, ww, ew);
        }

        private static int borderFloor(
                int idx, int[] topY, int[] subTopY, boolean[] valid, boolean[] subValid, boolean[] overhangGrid) {
            if (!valid[idx]) return Integer.MIN_VALUE;
            if (subValid != null && subValid[idx] && subTopY != null) {
                return Math.min(topY[idx], subTopY[idx]);
            }
            if (overhangGrid != null && overhangGrid[idx]) {
                return Integer.MIN_VALUE;
            }
            return topY[idx];
        }

        int sampleNorth(int i, int callerRes) { return north[Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes))]; }
        int sampleSouth(int i, int callerRes) { return south[Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes))]; }
        int sampleWest(int i, int callerRes) { return west[Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes))]; }
        int sampleEast(int i, int callerRes) { return east[Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes))]; }
        int sampleNorthTop(int i, int callerRes) { return northTop[Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes))]; }
        int sampleNorthBot(int i, int callerRes) { return northBot[Math.min(gridRes - 1, Math.max(0, (i * gridRes) / callerRes))]; }
    }

    static final class CompactQuadBuilder {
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

    static int[] sampleTileBorderOverhangForTest(
            int gridRes,
            int[] topY,
            int[] bottomY,
            int[] subTopY,
            boolean[] valid,
            boolean[] subValid,
            boolean[] overhangGrid,
            int sampleIdx,
            int callerRes) {
        TileBorderHeights b = TileBorderHeights.fromGrid(
                gridRes, topY, bottomY, subTopY, valid, subValid, overhangGrid, null);
        return new int[] {
            b.sampleNorth(sampleIdx, callerRes),
            b.sampleNorthTop(sampleIdx, callerRes),
            b.sampleNorthBot(sampleIdx, callerRes)
        };
    }
}
