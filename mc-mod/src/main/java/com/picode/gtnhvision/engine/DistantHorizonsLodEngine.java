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

    private static final int GRID_RES_FAST = 16; // 16x16 cells/tile -> ~450 tris/tile (fastest load)
    private static final int GRID_RES_HIGH = 32; // 32x32 cells/tile -> 4x surface detail (2/4/8/16 blk/cell)
    private static final int TIER1_RADIUS = 2; // 5x5 tiles of 64x64 = 320x320 blocks (~10 chunks radius)
    private static final int TIER2_RADIUS = 3; // 7x7 tiles of 128x128 = 896x896 blocks (~28 chunks radius)
    private static final int TIER3_RADIUS = 3; // 7x7 tiles of 256x256 = 1792x1792 blocks (~56 chunks radius)
    private static final int TIER4_RADIUS_FAR = 3;   // 7x7 rounded tiles of 512x512 = 3584x3584 (~112 ch radius)
    private static final int TIER4_RADIUS_ULTRA = 4; // 9x9 rounded tiles of 512x512 = 4608x4608 (~144 ch radius)
    private static final int PARALLEL_WORKERS = Math.max(4, Math.min(8, Runtime.getRuntime().availableProcessors() / 2));
    private static final int IN_FLIGHT_WINDOW = PARALLEL_WORKERS * 3; // Streaming CompletionService window (zero wave blocking!)
    private static final long EMPTY_TILE_RETRY_MS = 6000L;

    private final ExecutorService coordinator = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "GTNHVision-DH-Coord");
        t.setDaemon(true);
        t.setPriority(Thread.NORM_PRIORITY - 1);
        return t;
    });

    private final AtomicInteger poolIdx = new AtomicInteger(1);
    private final ExecutorService tilePool = Executors.newFixedThreadPool(PARALLEL_WORKERS, r -> {
        Thread t = new Thread(r, "GTNHVision-DH-LOD-" + poolIdx.getAndIncrement());
        t.setDaemon(true);
        t.setPriority(Thread.NORM_PRIORITY - 1);
        return t;
    });

    private final AtomicBoolean coordinatorBusy = new AtomicBoolean(false);
    private final AtomicBoolean shutdownFlag = new AtomicBoolean(false);
    private final AtomicInteger activeTileCount = new AtomicInteger(0);

    private volatile boolean dhEnabled = false;
    /// 0 = Off, 1 = Near (T1-2 ~448m), 2 = Med (T1-3 ~896m), 3 = Far (T1-4 ~1792m), 4 = Ultra (T1-4 Wide ~2304m)
    private volatile int dhRangeLevel = 2;
    /// false = 16x16 Fast, true = 32x32 High Detail (4x denser surface grid)
    private volatile boolean dhHighQuality = false;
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
    private Method mCrsHasTexIds;
    private Method mCrsGetTexSetId;
    // Rank #7: DH BlockTextureRegistry ratio-encoded 16x16 block texture atlas
    private volatile boolean blockTexRegistryAvailable = false;
    private Object blockTexRegistryInstance;
    private Field fTexRegPixels;
    private Method mTexRegGetFaceTileIds;
    private final DhBlockAtlasPacker dhAtlasPacker = new DhBlockAtlasPacker();
    private volatile byte[] lastDhAtlasFrame = null;
    private volatile int lastDhAtlasVersion = 0;
    // Rank #6: Cross-tile border height cache eliminates buried interior tile-edge skirt curtains (~35% fewer skirts!)
    private final Map<Long, TileBorderHeights> tileBorderCache = new ConcurrentHashMap<>();
    private long lastPrewarmTriggerMs = 0L;
    private int lastPrewarmX = Integer.MIN_VALUE;
    private int lastPrewarmZ = Integer.MIN_VALUE;

    // Per-worker-thread DH softCache (zero lock contention across 4 parallel worker threads!)
    private final ThreadLocal<Object> workerSoftCache = new ThreadLocal<>();

    // Fast canonical caches to eliminate repetitive Java reflection across 256 samples/tile
    private final Map<Object, Boolean> airCache = new ConcurrentHashMap<>();
    private final Map<Object, String> bsSerialCache = new ConcurrentHashMap<>();
    private final Map<Object, String> biomeSerialCache = new ConcurrentHashMap<>();
    private final Map<String, Integer> colorCache = new ConcurrentHashMap<>();

    // Coordinator-owned tile state + persistent encoded frame cache for instant warm/reconnect replay
    private final Map<Long, byte[]> cachedTileFrames = new ConcurrentHashMap<>();
    private final Map<Long, Integer> emittedTileHashes = new HashMap<>();
    private final Map<Long, Integer> emittedTileOccVersions = new HashMap<>();
    private final Map<Long, Long> emptyRetryAfterMs = new HashMap<>();
    private final Map<Long, int[]> emittedTileCoords = new HashMap<>(); // key -> {dim, tier, rx, rz}
    private final Set<Long> clientVisibleTiles = new HashSet<>();

    private long lastWorkerTriggerMs = 0L;
    private int lastNearOccupancyHash = 0;
    private volatile boolean pendingReplay = false;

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
        return dhHighQuality;
    }

    public void setDhEnabled(boolean enabled, LanWebSocketServer wsServer) {
        setDhConfig(enabled ? Math.max(1, this.dhRangeLevel) : 0, this.dhHighQuality, wsServer);
    }

    /**
     * Live configuration from `0x07 CAMERA_FOCUS` byte 23:
     * - `rangeLevel`: 0=Off, 1=Near (T1-2), 2=Med (T1-3), 3=Far (T1-4), 4=Ultra (T1-4 Wide)
     * - `highQuality`: false=16x16 Fast, true=32x32 High Detail
     */
    public void setDhConfig(int rangeLevel, boolean highQuality, LanWebSocketServer wsServer) {
        int clampedRange = Math.max(0, Math.min(4, rangeLevel));
        boolean enabled = clampedRange > 0;
        boolean wasEnabled = this.dhEnabled;
        boolean qualityChanged = (this.dhHighQuality != highQuality);
        boolean rangeChanged = (enabled && this.dhRangeLevel != clampedRange);

        this.dhEnabled = enabled;
        if (enabled) {
            this.dhRangeLevel = clampedRange;
        }
        this.dhHighQuality = highQuality;

        if (!enabled) {
            if (wsServer != null) {
                coordinator.execute(() -> hideAllTilesOnClient(wsServer));
            }
            return;
        }

        if (qualityChanged && wsServer != null) {
            // Re-mesh all active tiles in-place at the new grid resolution (zero blank-out flash!)
            coordinator.execute(() -> {
                cachedTileFrames.clear();
                emittedTileHashes.clear();
                emittedTileOccVersions.clear();
                emptyRetryAfterMs.clear();
            });
            pendingReplay = true;
            lastWorkerTriggerMs = 0L;
            return;
        }

        if (rangeChanged || !wasEnabled) {
            pendingReplay = true;
            lastWorkerTriggerMs = 0L;
            if (wsServer != null && !wasEnabled && !cachedTileFrames.isEmpty()) {
                replayCachedTiles(wsServer);
            }
        } else if (wsServer != null && !cachedTileFrames.isEmpty()) {
            // Client explicitly re-asserted enabled (e.g., reconnect into Immersive) -> replay cached tiles
            replayCachedTiles(wsServer);
        }
    }

    /**
     * Instantly replays all cached `0x03` tiles in concentric Tier 1 -> Tier 2 -> Tier 3 order
     * whenever Vision Pro connects/reconnects or re-enters 1:1 Immersive Space (< 30 ms!).
     */
    public void replayCachedTiles(LanWebSocketServer wsServer) {
        if (shutdownFlag.get() || wsServer == null || !wsServer.hasClients()) return;
        coordinator.execute(() -> {
            if (!dhEnabled || shutdownFlag.get() || !wsServer.hasClients()) return;
            replayCachedTilesInternal(wsServer);
        });
    }

    public void onDimensionChanged(LanWebSocketServer wsServer) {
        if (wsServer != null) {
            coordinator.execute(() -> clearAllCachedTiles(wsServer));
        }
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
            coordinator.execute(() -> {
                try {
                    processAllPendingWaves(worldRef, null, true);
                } catch (Throwable ignored) {
                } finally {
                    coordinatorBusy.set(false);
                }
            });
        }
    }

    private void snapshotNearOccupancy(Set<Long> loadedSubchunks) {
        Set<Long> occ = new HashSet<>(Math.max(16, loadedSubchunks.size() / 4));
        int occHash = 1;
        for (Long subKey : loadedSubchunks) {
            long k = subKey.longValue();
            int rawCx = (int) ((k >>> 24) & 0xFFFFFL);
            int cx = (rawCx & 0x80000) != 0 ? (rawCx | 0xFFF00000) : rawCx;
            int rawCz = (int) ((k >>> 4) & 0xFFFFFL);
            int cz = (rawCz & 0x80000) != 0 ? (rawCz | 0xFFF00000) : rawCz;
            long col = packChunkCol(cx, cz);
            if (occ.add(col)) {
                occHash = 31 * occHash + (int) (col ^ (col >>> 32));
            }
        }
        if (occHash != lastNearOccupancyHash) {
            lastNearOccupancyHash = occHash;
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
            if (!clientVisibleTiles.isEmpty() && coordinatorBusy.compareAndSet(false, true)) {
                coordinator.execute(() -> {
                    try {
                        hideAllTilesOnClient(wsServer);
                    } finally {
                        coordinatorBusy.set(false);
                    }
                });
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
            coordinator.execute(() -> {
                try {
                    processAllPendingWaves(worldRef, wsServer, false);
                } catch (Throwable t) {
                    GTNHVisionMod.LOG.debug("DH LOD coordinator skipped: {}", t.toString());
                } finally {
                    coordinatorBusy.set(false);
                }
            });
        }
    }

    public void shutdown() {
        shutdownFlag.set(true);
        dhEnabled = false;
        coordinator.shutdownNow();
        tilePool.shutdownNow();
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
                } catch (Throwable ignored) {
                    mCrsHasTexIds = null;
                    mCrsGetTexSetId = null;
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
        Object fallback = null;
        String dimTag = "@@" + dim;
        for (Object lvl : levels) {
            if (lvl == null) continue;
            if (fallback == null) fallback = lvl;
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
        return fallback;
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

        // First push any already-cached tiles not yet visible on the connected client (instant warm restore!)
        if (!prewarmOnly && !cachedTileFrames.isEmpty() && clientVisibleTiles.size() < cachedTileFrames.size()) {
            replayCachedTilesInternal(wsServer);
        }

        final int dim = currentDim;
        final int px = centerBlockX;
        final int pz = centerBlockZ;
        final int rangeLevel = prewarmOnly ? Math.max(2, dhRangeLevel) : dhRangeLevel;
        final int gridRes = dhHighQuality ? GRID_RES_HIGH : GRID_RES_FAST;
        final Set<Long> nearOcc = nearChunkOccupancy;
        final int occVer = nearOccupancyVersion;
        final long nowMs = System.currentTimeMillis();

        // Compute desired concentric ring tiles around player (Tier 1 -> Tier 2 -> Tier 3 -> Tier 4)
        int t1Cx = Math.floorDiv(px, 64);
        int t1Cz = Math.floorDiv(pz, 64);
        int t2Cx = Math.floorDiv(px, 128);
        int t2Cz = Math.floorDiv(pz, 128);
        int t3Cx = Math.floorDiv(px, 256);
        int t3Cz = Math.floorDiv(pz, 256);
        int t4Cx = Math.floorDiv(px, 512);
        int t4Cz = Math.floorDiv(pz, 512);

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

        Set<Long> desiredKeys = new HashSet<>(256);
        List<int[]> pendingWork = new ArrayList<>(256);

        // Keep every INTERIOR ring strictly rectangular (flush seams, zero corner holes); round only the OUTERMOST ring!
        collectRingTiles(dim, 1, t1Cx, t1Cz, TIER1_RADIUS, false, desiredKeys, pendingWork, occVer, nowMs);
        collectRingTiles(dim, 2, t2Cx, t2Cz, TIER2_RADIUS, rangeLevel == 1, desiredKeys, pendingWork, occVer, nowMs);
        if (rangeLevel >= 2) {
            collectRingTiles(dim, 3, t3Cx, t3Cz, TIER3_RADIUS, rangeLevel == 2, desiredKeys, pendingWork, occVer, nowMs);
        }
        if (rangeLevel >= 3) {
            int t4Rad = (rangeLevel >= 4) ? TIER4_RADIUS_ULTRA : TIER4_RADIUS_FAR;
            collectRingTiles(dim, 4, t4Cx, t4Cz, t4Rad, true, desiredKeys, pendingWork, occVer, nowMs);
        }

        // Evict out-of-range or old-dimension tiles immediately (`0x04` kind=1)
        Iterator<Map.Entry<Long, int[]>> it = emittedTileCoords.entrySet().iterator();
        while (it.hasNext()) {
            Map.Entry<Long, int[]> e = it.next();
            if (!desiredKeys.contains(e.getKey())) {
                int[] c = e.getValue();
                if (clientVisibleTiles.remove(e.getKey()) && wsServer != null) {
                    wsServer.broadcast(encodeMeshUnload(1, c[0], c[2], c[1], c[3]));
                }
                cachedTileFrames.remove(e.getKey());
                emittedTileHashes.remove(e.getKey());
                emittedTileOccVersions.remove(e.getKey());
                emptyRetryAfterMs.remove(e.getKey());
                it.remove();
            }
        }
        activeTileCount.set(clientVisibleTiles.size());

        if (pendingWork.isEmpty()) return;

        // Sort strictly concentric outward: Tier 1 nearest first, then Tier 2, Tier 3, Tier 4
        pendingWork.sort(Comparator
                .comparingInt((int[] a) -> a[0])
                .thenComparingInt(a -> a[3]));

        // Stream tiles as each finishes via CompletionService (zero head-of-line wave blocking!)
        CompletionService<TileBuildResult> ecs = new ExecutorCompletionService<>(tilePool);
        int nextSubmit = 0;
        int inFlight = 0;
        final int totalJobs = pendingWork.size();

        while ((nextSubmit < totalJobs || inFlight > 0) && !shutdownFlag.get() && dim == currentDim) {
            boolean liveActive = !prewarmOnly
                    && dhEnabled
                    && wsServer != null
                    && wsServer.hasClients()
                    && dhRangeLevel == rangeLevel
                    && (dhHighQuality ? GRID_RES_HIGH : GRID_RES_FAST) == gridRes;
            boolean prewarmActive = prewarmOnly && !dhEnabled;
            if (!liveActive && !prewarmActive) {
                break;
            }

            while (nextSubmit < totalJobs && inFlight < IN_FLIGHT_WINDOW) {
                final int[] job = pendingWork.get(nextSubmit++);
                final int tier = job[0];
                final int rx = job[1];
                final int rz = job[2];
                final long key = packTileKey(dim, tier, rx, rz);
                final int innerMinX = (tier == 2) ? t1MinX : (tier == 3 ? t2MinX : (tier == 4 ? t3MinX : Integer.MAX_VALUE));
                final int innerMaxX = (tier == 2) ? t1MaxX : (tier == 3 ? t2MaxX : (tier == 4 ? t3MaxX : Integer.MIN_VALUE));
                final int innerMinZ = (tier == 2) ? t1MinZ : (tier == 3 ? t2MinZ : (tier == 4 ? t3MinZ : Integer.MAX_VALUE));
                final int innerMaxZ = (tier == 2) ? t1MaxZ : (tier == 3 ? t2MaxZ : (tier == 4 ? t3MaxZ : Integer.MIN_VALUE));

                ecs.submit(() -> {
                    if (shutdownFlag.get() || dim != currentDim || (prewarmOnly && dhEnabled) || (!prewarmOnly && !dhEnabled)) {
                        return new TileBuildResult(key, dim, tier, rx, rz, null, true);
                    }
                    Object cache = workerSoftCache.get();
                    if (cache == null) {
                        cache = mCreateSoftCache.invoke(terrainRepo);
                        workerSoftCache.set(cache);
                    }
                    int tileGridRes = resolveGridRes(tier, gridRes == GRID_RES_HIGH);
                    return buildRegionalTileMesh(
                            terrainRepo, fullDataProvider, level, cache, minHeight, dim, tier, rx, rz, tileGridRes, nearOcc,
                            innerMinX, innerMaxX, innerMinZ, innerMaxZ);
                });
                inFlight++;
            }

            Future<TileBuildResult> completed = ecs.take();
            inFlight--;
            TileBuildResult res;
            try {
                res = completed.get();
            } catch (Throwable ignored) {
                continue;
            }
            if (res == null) continue;

            if (res.frame != null) {
                emittedTileOccVersions.put(res.key, occVer);
                emptyRetryAfterMs.remove(res.key);
                int h = java.util.Arrays.hashCode(res.frame);
                Integer prevH = emittedTileHashes.get(res.key);
                cachedTileFrames.put(res.key, res.frame);
                emittedTileCoords.put(res.key, new int[] {res.dim, res.tier, res.rx, res.rz});
                if (!prewarmOnly && dhEnabled && wsServer != null && wsServer.hasClients()) {
                    flushDhBlockAtlasIfDirty(wsServer);
                    if (prevH == null || prevH.intValue() != h || !clientVisibleTiles.contains(res.key)) {
                        emittedTileHashes.put(res.key, h);
                        clientVisibleTiles.add(res.key);
                        wsServer.broadcast(res.frame);
                    }
                }
            } else {
                if (res.fullyCulled) {
                    emittedTileOccVersions.put(res.key, occVer);
                    emptyRetryAfterMs.remove(res.key);
                } else {
                    emptyRetryAfterMs.put(res.key, System.currentTimeMillis() + EMPTY_TILE_RETRY_MS);
                }
                cachedTileFrames.remove(res.key);
                emittedTileHashes.remove(res.key);
                if (clientVisibleTiles.remove(res.key) && wsServer != null) {
                    wsServer.broadcast(encodeMeshUnload(1, res.dim, res.rx, res.tier, res.rz));
                }
                emittedTileCoords.remove(res.key);
            }
            activeTileCount.set(clientVisibleTiles.size());
        }
        if (!prewarmOnly && dhEnabled && wsServer != null && wsServer.hasClients()) {
            flushDhBlockAtlasIfDirty(wsServer);
        }
    }

    private void collectRingTiles(
            int dim,
            int tier,
            int centerRx,
            int centerRz,
            int radius,
            boolean roundOuterCorners,
            Set<Long> desiredKeys,
            List<int[]> pendingWork,
            int occVer,
            long nowMs) {
        int maxDistSq = radius * radius + 2;
        for (int drx = -radius; drx <= radius; drx++) {
            for (int drz = -radius; drz <= radius; drz++) {
                int d2 = drx * drx + drz * drz;
                // Keep inner rings (Tier 1 & Tier 2) strictly rectangular so they tile 100% flush with Tier 2 & 3 inner boxes
                if (roundOuterCorners && d2 > maxDistSq) continue;
                int rx = centerRx + drx;
                int rz = centerRz + drz;
                long key = packTileKey(dim, tier, rx, rz);
                desiredKeys.add(key);

                Long retryAt = emptyRetryAfterMs.get(key);
                if (retryAt != null) {
                    if (nowMs >= retryAt.longValue()) {
                        pendingWork.add(new int[] {tier, rx, rz, d2});
                    }
                    continue;
                }

                boolean neverBuilt = !emittedTileOccVersions.containsKey(key);
                // Re-evaluate inner Tier 1 seam tiles whenever near-chunk occupancy changes
                boolean seamStale = (tier == 1 && d2 <= 4 && emittedTileOccVersions.getOrDefault(key, -1) != occVer);
                if (neverBuilt || seamStale) {
                    pendingWork.add(new int[] {tier, rx, rz, d2});
                }
            }
        }
    }

    /**
     * Hides DH tiles on the client (`0x04`) while preserving `cachedTileFrames` in RAM so
     * re-entering 1:1 Immersive Space restores the entire horizon in < 30 ms!
     */
    private void hideAllTilesOnClient(LanWebSocketServer wsServer) {
        if (clientVisibleTiles.isEmpty()) return;
        for (Long key : new ArrayList<>(clientVisibleTiles)) {
            int[] c = emittedTileCoords.get(key);
            if (c != null) {
                wsServer.broadcast(encodeMeshUnload(1, c[0], c[2], c[1], c[3]));
            }
        }
        clientVisibleTiles.clear();
        activeTileCount.set(0);
    }

    private void flushDhBlockAtlasIfDirty(LanWebSocketServer wsServer) {
        if (wsServer == null || !wsServer.hasClients()) return;
        int ver = dhAtlasPacker.getVersion();
        if (ver <= 0 || ver == lastDhAtlasVersion) return;
        byte[] png = dhAtlasPacker.encodePng();
        if (png == null || png.length == 0) return;
        byte[] frame = encodeDhBlockAtlasFrame(png);
        lastDhAtlasFrame = frame;
        lastDhAtlasVersion = ver;
        wsServer.broadcast(frame);
        GTNHVisionMod.LOG.info(
                "Streamed DH ratio-encoded block texture atlas ({} tiles, {} bytes PNG, v{})",
                dhAtlasPacker.getSlotCount(),
                png.length,
                ver);
    }

    private void replayCachedTilesInternal(LanWebSocketServer wsServer) {
        if (cachedTileFrames.isEmpty()) return;
        // Replay DH ratio-encoded block texture atlas first so reconnecting Vision Pro has textures before tiles render
        flushDhBlockAtlasIfDirty(wsServer);
        byte[] atlasFrame = lastDhAtlasFrame;
        if (atlasFrame != null) {
            wsServer.broadcast(atlasFrame);
        }
        List<Map.Entry<Long, int[]>> sorted = new ArrayList<>(emittedTileCoords.entrySet());
        sorted.sort(Comparator.comparingInt(e -> e.getValue()[1])); // Tier 1 -> Tier 2 -> Tier 3
        int sentInBurst = 0;
        for (Map.Entry<Long, int[]> e : sorted) {
            if (!dhEnabled || shutdownFlag.get() || !wsServer.hasClients()) break;
            if (e.getValue()[0] != currentDim) continue;
            byte[] frame = cachedTileFrames.get(e.getKey());
            if (frame != null) {
                clientVisibleTiles.add(e.getKey());
                wsServer.broadcast(frame);
                // Gently pace 16-tile bursts (~15 ms pause) so connect replay never overflows a 512-frame WS queue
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
        hideAllTilesOnClient(wsServer);
        cachedTileFrames.clear();
        tileBorderCache.clear();
        emittedTileCoords.clear();
        emittedTileHashes.clear();
        emittedTileOccVersions.clear();
        emptyRetryAfterMs.clear();
        activeTileCount.set(0);
    }

    private static final class TileBuildResult {
        final long key;
        final int dim, tier, rx, rz;
        final byte[] frame;
        final boolean fullyCulled;

        TileBuildResult(long key, int dim, int tier, int rx, int rz, byte[] frame, boolean fullyCulled) {
            this.key = key;
            this.dim = dim;
            this.tier = tier;
            this.rx = rx;
            this.rz = rz;
            this.frame = frame;
            this.fullyCulled = fullyCulled;
        }
    }

    /**
     * Samples a `gridRes x gridRes` (`16x16` Fast or `32x32` High) grid across the regional tile
     * (`64x64`, `128x128`, `256x256`, or `512x512` blocks), preferring a single direct `FullDataSourceV2`
     * section fetch (10x-25x faster!) with automatic fallback to `getColumnDataAtBlockPos`.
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
            int innerMaxZ) throws Exception {
        final long tileKey = packTileKey(dim, tier, rx, rz);
        final int tileBlocks = 64 << (tier - 1);
        final int cell = tileBlocks / gridRes; // Fast: 4/8/16/32; High: 2/4/8/16
        final int baseX = rx * tileBlocks;
        final int baseZ = rz * tileBlocks;
        final int gridCells = gridRes * gridRes;

        int[] topY = new int[gridCells];
        int[] bottomY = new int[gridCells];
        int[] rgbGrid = new int[gridCells];
        byte[] skyGrid = new byte[gridCells];
        byte[] blkGrid = new byte[gridCells];
        byte[] topTexGrid = new byte[gridCells];
        byte[] sideTexGrid = new byte[gridCells];
        boolean[] waterGrid = new boolean[gridCells];
        boolean[] valid = new boolean[gridCells];

        // Multi-slice Layer 1 (trees over grass, bridges, overhangs, Nether ceiling + floor)
        int[] subTopY = new int[gridCells];
        int[] subRgb = new int[gridCells];
        byte[] subSky = new byte[gridCells];
        byte[] subBlk = new byte[gridCells];
        byte[] subTopTex = new byte[gridCells];
        boolean[] subValid = new boolean[gridCells];

        int validCount = 0;
        int queriedCells = 0;

        // PRIORITY 1 (#1 + #5 + #7): Direct FullDataToRenderDataTransformer -> ColumnRenderSource
        if (fullDataProvider != null && renderSourceAvailable) {
            int[] crsCounts = trySampleColumnRenderSource(
                    fullDataProvider, level, tier, rx, rz, gridRes, cell, baseX, baseZ,
                    nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ,
                    topY, bottomY, rgbGrid, skyGrid, blkGrid, topTexGrid, sideTexGrid, waterGrid, valid,
                    subTopY, subRgb, subSky, subBlk, subTopTex, subValid);
            if (crsCounts != null) {
                validCount = crsCounts[0];
                queriedCells = crsCounts[1];
                if (queriedCells == 0) {
                    return new TileBuildResult(tileKey, dim, tier, rx, rz, null, true);
                }
            }
        }

        // PRIORITY 2: Direct FullDataSourceV2 section read (fallback if ColumnRenderSource unavailable)
        if (validCount == 0 && fullDataProvider != null) {
            int[] v2Counts = trySampleFullDataSourceV2(
                    fullDataProvider, level, minHeight, tier, rx, rz, gridRes, tileBlocks, cell, baseX, baseZ,
                    nearOcc, innerMinX, innerMaxX, innerMinZ, innerMaxZ,
                    topY, bottomY, rgbGrid, skyGrid, blkGrid, waterGrid, valid);
            if (v2Counts != null) {
                validCount = v2Counts[0];
                queriedCells = v2Counts[1];
                if (queriedCells == 0) {
                    return new TileBuildResult(tileKey, dim, tier, rx, rz, null, true);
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
                    if (tier == 1 && (nearOcc.contains(packChunkCol(cx, cz)) || isChunkInsideNearRadius(cx, cz))) {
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
                    int rawRgb = resolveColumnColor(level, fPtBlockState.get(topPt), fPtBiome.get(topPt), wx, ty, wz);

                    int r = ((rawRgb >> 16) & 0xFF) & 0xFC;
                    int g = ((rawRgb >> 8) & 0xFF) & 0xFC;
                    int b = (rawRgb & 0xFF) & 0xFC;

                    topY[idx] = ty;
                    bottomY[idx] = Math.min(by, ty - 1);
                    rgbGrid[idx] = (r << 16) | (g << 8) | b;
                    skyGrid[idx] = (byte) skyL;
                    blkGrid[idx] = (byte) blkL;
                    valid[idx] = true;
                    validCount++;
                }
            }
        }

        if (validCount == 0) {
            return new TileBuildResult(tileKey, dim, tier, rx, rz, null, queriedCells == 0);
        }

        // #6: Publish this tile's 4 outer border height strips & query already-built same-tier neighbors
        TileBorderHeights myBorders = TileBorderHeights.fromGrid(gridRes, topY, valid);
        tileBorderCache.put(tileKey, myBorders);
        TileBorderHeights northNbr = tileBorderCache.get(packTileKey(dim, tier, rx, rz - 1));
        TileBorderHeights southNbr = tileBorderCache.get(packTileKey(dim, tier, rx, rz + 1));
        TileBorderHeights westNbr = tileBorderCache.get(packTileKey(dim, tier, rx - 1, rz));
        TileBorderHeights eastNbr = tileBorderCache.get(packTileKey(dim, tier, rx + 1, rz));

        CompactQuadBuilder qb = new CompactQuadBuilder(validCount * 2);
        boolean[] visited = new boolean[gridCells];

        // 1. Layer 0: 2D Greedy Top-Face Meshing (with #6 0.01m outer-edge micro-offset flags!)
        for (int gz = 0; gz < gridRes; gz++) {
            for (int gx = 0; gx < gridRes; gx++) {
                int idx = gz * gridRes + gx;
                if (!valid[idx] || visited[idx]) continue;
                int y = topY[idx];
                int rgb = rgbGrid[idx];
                byte sky = skyGrid[idx];
                byte blk = blkGrid[idx];
                byte tex = topTexGrid[idx];
                boolean isW = waterGrid[idx];

                int w = 1;
                while (gx + w < gridRes) {
                    int n = gz * gridRes + (gx + w);
                    if (!valid[n] || visited[n] || topY[n] != y || rgbGrid[n] != rgb
                            || skyGrid[n] != sky || blkGrid[n] != blk || topTexGrid[n] != tex || waterGrid[n] != isW) {
                        break;
                    }
                    w++;
                }
                int h = 1;
                outerH:
                while (gz + h < gridRes) {
                    for (int k = 0; k < w; k++) {
                        int n = (gz + h) * gridRes + (gx + k);
                        if (!valid[n] || visited[n] || topY[n] != y || rgbGrid[n] != rgb
                                || skyGrid[n] != sky || blkGrid[n] != blk || topTexGrid[n] != tex || waterGrid[n] != isW) {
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
                int waterBit = isW ? 0x80 : 0;
                // Micro-offset outer tile edges outward by +/-0.01m to seal stereo-VR seam cracks (#6)
                int mx0 = (gx == 0) ? 2 : 0;           // -0.01m on tile min-X
                int mx1 = (gx + w == gridRes) ? 1 : 0; // +0.01m on tile max-X
                int mz0 = (gz == 0) ? 2 : 0;           // -0.01m on tile min-Z
                int mz1 = (gz + h == gridRes) ? 1 : 0; // +0.01m on tile max-Z
                int f0 = (0) | (mx0 << 3) | (mz0 << 5) | waterBit;
                int f1 = (0) | (mx0 << 3) | (mz1 << 5) | waterBit;
                int f2 = (0) | (mx1 << 3) | (mz1 << 5) | waterBit;
                int f3 = (0) | (mx1 << 3) | (mz0 << 5) | waterBit;

                qb.addQuad(
                        x0, y, z0, f0,
                        x0, y, z1, f1,
                        x1, y, z1, f2,
                        x1, y, z0, f3,
                        rgb, tex & 0xFF, packedLight);
            }
        }

        // 1b. Layer 1 (#1 Multi-Slice): 2D Greedy Sub-Surface Quads (ground under trees/overhangs/Nether ceilings)
        java.util.Arrays.fill(visited, false);
        for (int gz = 0; gz < gridRes; gz++) {
            for (int gx = 0; gx < gridRes; gx++) {
                int idx = gz * gridRes + gx;
                if (!subValid[idx] || visited[idx]) continue;
                int y = subTopY[idx];
                int rgb = subRgb[idx];
                byte sky = subSky[idx];
                byte blk = subBlk[idx];
                byte tex = subTopTex[idx];

                int w = 1;
                while (gx + w < gridRes) {
                    int n = gz * gridRes + (gx + w);
                    if (!subValid[n] || visited[n] || subTopY[n] != y || subRgb[n] != rgb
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
                        if (!subValid[n] || visited[n] || subTopY[n] != y || subRgb[n] != rgb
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

        // 2. 1D Greedy Cliff-Skirt Merging with Cross-Tile Border Height Cache (#6)
        int maxSkirt = (tier == 1) ? 12 : (tier == 2 ? 16 : (tier == 3 ? 20 : 24));
        int minStep = (tier >= 3) ? 2 : 1; // skip invisible 1-block micro-skirts at 500-2300m distance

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
                int ny = resolveSouthNeighborY(gx, gz, gridRes, topY, bottomY, valid, southNbr, y, maxSkirt);
                if (y - ny < minStep) { gx++; continue; }
                int yb = Math.max(ny, y - maxSkirt);
                int rgb = rgbGrid[idx];
                byte sky = skyGrid[idx];
                byte blk = blkGrid[idx];
                byte tex = sideTexGrid[idx];
                int run = 1;
                while (gx + run < gridRes) {
                    int nIdx = gz * gridRes + (gx + run);
                    if (!valid[nIdx] || topY[nIdx] != y || rgbGrid[nIdx] != rgb
                            || skyGrid[nIdx] != sky || blkGrid[nIdx] != blk || sideTexGrid[nIdx] != tex) break;
                    int nNy = resolveSouthNeighborY(gx + run, gz, gridRes, topY, bottomY, valid, southNbr, y, maxSkirt);
                    if (y - nNy < minStep || Math.max(nNy, y - maxSkirt) != yb) break;
                    run++;
                }
                int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                int x0 = gx * cell;
                int x1 = (gx + run) * cell;
                qb.addQuad(x0, y, z1, 2, x0, yb, z1, 2, x1, yb, z1, 2, x1, y, z1, 2, rgb, tex & 0xFF, packedLight);
                gx += run;
            }
            // -Z face
            gx = 0;
            while (gx < gridRes) {
                int idx = gz * gridRes + gx;
                if (!valid[idx]) { gx++; continue; }
                int y = topY[idx];
                int ny = resolveNorthNeighborY(gx, gz, gridRes, topY, bottomY, valid, northNbr, y, maxSkirt);
                if (y - ny < minStep) { gx++; continue; }
                int yb = Math.max(ny, y - maxSkirt);
                int rgb = rgbGrid[idx];
                byte sky = skyGrid[idx];
                byte blk = blkGrid[idx];
                byte tex = sideTexGrid[idx];
                int run = 1;
                while (gx + run < gridRes) {
                    int nIdx = gz * gridRes + (gx + run);
                    if (!valid[nIdx] || topY[nIdx] != y || rgbGrid[nIdx] != rgb
                            || skyGrid[nIdx] != sky || blkGrid[nIdx] != blk || sideTexGrid[nIdx] != tex) break;
                    int nNy = resolveNorthNeighborY(gx + run, gz, gridRes, topY, bottomY, valid, northNbr, y, maxSkirt);
                    if (y - nNy < minStep || Math.max(nNy, y - maxSkirt) != yb) break;
                    run++;
                }
                int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                int x0 = gx * cell;
                int x1 = (gx + run) * cell;
                qb.addQuad(x1, y, z0, 3, x1, yb, z0, 3, x0, yb, z0, 3, x0, y, z0, 3, rgb, tex & 0xFF, packedLight);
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
                int ny = resolveEastNeighborY(gx, gz, gridRes, topY, bottomY, valid, eastNbr, y, maxSkirt);
                if (y - ny < minStep) { gz++; continue; }
                int yb = Math.max(ny, y - maxSkirt);
                int rgb = rgbGrid[idx];
                byte sky = skyGrid[idx];
                byte blk = blkGrid[idx];
                byte tex = sideTexGrid[idx];
                int run = 1;
                while (gz + run < gridRes) {
                    int nIdx = (gz + run) * gridRes + gx;
                    if (!valid[nIdx] || topY[nIdx] != y || rgbGrid[nIdx] != rgb
                            || skyGrid[nIdx] != sky || blkGrid[nIdx] != blk || sideTexGrid[nIdx] != tex) break;
                    int nNy = resolveEastNeighborY(gx, gz + run, gridRes, topY, bottomY, valid, eastNbr, y, maxSkirt);
                    if (y - nNy < minStep || Math.max(nNy, y - maxSkirt) != yb) break;
                    run++;
                }
                int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                int z0 = gz * cell;
                int z1 = (gz + run) * cell;
                qb.addQuad(x1, y, z1, 4, x1, yb, z1, 4, x1, yb, z0, 4, x1, y, z0, 4, rgb, tex & 0xFF, packedLight);
                gz += run;
            }
            // -X face
            gz = 0;
            while (gz < gridRes) {
                int idx = gz * gridRes + gx;
                if (!valid[idx]) { gz++; continue; }
                int y = topY[idx];
                int ny = resolveWestNeighborY(gx, gz, gridRes, topY, bottomY, valid, westNbr, y, maxSkirt);
                if (y - ny < minStep) { gz++; continue; }
                int yb = Math.max(ny, y - maxSkirt);
                int rgb = rgbGrid[idx];
                byte sky = skyGrid[idx];
                byte blk = blkGrid[idx];
                byte tex = sideTexGrid[idx];
                int run = 1;
                while (gz + run < gridRes) {
                    int nIdx = (gz + run) * gridRes + gx;
                    if (!valid[nIdx] || topY[nIdx] != y || rgbGrid[nIdx] != rgb
                            || skyGrid[nIdx] != sky || blkGrid[nIdx] != blk || sideTexGrid[nIdx] != tex) break;
                    int nNy = resolveWestNeighborY(gx, gz + run, gridRes, topY, bottomY, valid, westNbr, y, maxSkirt);
                    if (y - nNy < minStep || Math.max(nNy, y - maxSkirt) != yb) break;
                    run++;
                }
                int packedLight = ((sky & 0xF) << 4) | (blk & 0xF);
                int z0 = gz * cell;
                int z1 = (gz + run) * cell;
                qb.addQuad(x0, y, z0, 5, x0, yb, z0, 5, x0, yb, z1, 5, x0, y, z1, 5, rgb, tex & 0xFF, packedLight);
                gz += run;
            }
        }

        if (qb.quadCount == 0) {
            return new TileBuildResult(tileKey, dim, tier, rx, rz, null, true);
        }
        byte[] frame = encodeDhLodCompactQuads(dim, tier, rx, rz, qb.rawBytes, qb.quadCount);
        return new TileBuildResult(tileKey, dim, tier, rx, rz, frame, false);
    }

    private static int resolveSouthNeighborY(
            int gx, int gz, int gridRes, int[] topY, int[] bottomY, boolean[] valid,
            TileBorderHeights southNbr, int y, int maxSkirt) {
        int idx = gz * gridRes + gx;
        if (gz + 1 < gridRes) {
            return valid[idx + gridRes] ? topY[idx + gridRes] : Math.max(bottomY[idx], y - maxSkirt);
        }
        if (southNbr != null) {
            int nY = southNbr.sampleNorth(gx, gridRes);
            if (nY != Integer.MIN_VALUE) return nY;
        }
        return Math.max(bottomY[idx], y - maxSkirt);
    }

    private static int resolveNorthNeighborY(
            int gx, int gz, int gridRes, int[] topY, int[] bottomY, boolean[] valid,
            TileBorderHeights northNbr, int y, int maxSkirt) {
        int idx = gz * gridRes + gx;
        if (gz - 1 >= 0) {
            return valid[idx - gridRes] ? topY[idx - gridRes] : Math.max(bottomY[idx], y - maxSkirt);
        }
        if (northNbr != null) {
            int nY = northNbr.sampleSouth(gx, gridRes);
            if (nY != Integer.MIN_VALUE) return nY;
        }
        return Math.max(bottomY[idx], y - maxSkirt);
    }

    private static int resolveEastNeighborY(
            int gx, int gz, int gridRes, int[] topY, int[] bottomY, boolean[] valid,
            TileBorderHeights eastNbr, int y, int maxSkirt) {
        int idx = gz * gridRes + gx;
        if (gx + 1 < gridRes) {
            return valid[idx + 1] ? topY[idx + 1] : Math.max(bottomY[idx], y - maxSkirt);
        }
        if (eastNbr != null) {
            int nY = eastNbr.sampleWest(gz, gridRes);
            if (nY != Integer.MIN_VALUE) return nY;
        }
        return Math.max(bottomY[idx], y - maxSkirt);
    }

    private static int resolveWestNeighborY(
            int gx, int gz, int gridRes, int[] topY, int[] bottomY, boolean[] valid,
            TileBorderHeights westNbr, int y, int maxSkirt) {
        int idx = gz * gridRes + gx;
        if (gx - 1 >= 0) {
            return valid[idx - 1] ? topY[idx - 1] : Math.max(bottomY[idx], y - maxSkirt);
        }
        if (westNbr != null) {
            int nY = westNbr.sampleEast(gz, gridRes);
            if (nY != Integer.MIN_VALUE) return nY;
        }
        return Math.max(bottomY[idx], y - maxSkirt);
    }

    /**
     * Rank #1 + #5 + #7: Direct DH `FullDataToRenderDataTransformer -> ColumnRenderSource` sampler.
     * - Gives DH's exact linear-sRGB texture-averaged biome colors, snow/foliage cleanup & cave culling.
     * - Computes Beer-Lambert depth-tinted water (`1 - exp(-depth * 0.22)`) over underlying seabed slices (#5).
     * - Captures multi-slice Layer 1 surfaces (trees over grass, bridges, overhangs, Nether ceiling + floor) (#1).
     * - Resolves DH `BlockTextureRegistry` face tile IDs into our 256x256 ratio-encoded atlas (#7).
     */
    private int[] trySampleColumnRenderSource(
            Object fullDataProvider,
            Object level,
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
        Object ds = null;
        Object crs = null;
        try {
            long secPos = ((Long) mDhSectionPosEncode.invoke(null, (byte) (5 + tier), rx, rz)).longValue();
            ds = mFullDataProviderGet.invoke(fullDataProvider, secPos);
            if (ds == null) return null;

            crs = mTransformToRenderSource.invoke(null, ds, level);
            if (crs == null) return null;

            int maxSlices = fCrsMaxSlices.getInt(crs);
            int yOffset = fCrsYOffset.getInt(crs);
            Object renderList = fCrsRenderData.get(crs);
            if (maxSlices <= 0 || renderList == null) return null;
            int listSize = ((Integer) mLongListSize.invoke(renderList)).intValue();
            long[] arr = (long[]) mLongListElements.invoke(renderList);
            if (arr == null || listSize < 4096 * maxSlices) return null;

            boolean hasTex = false;
            if (mCrsHasTexIds != null && mCrsGetTexSetId != null && blockTexRegistryAvailable) {
                try {
                    hasTex = Boolean.TRUE.equals(mCrsHasTexIds.invoke(crs));
                } catch (Throwable ignored) {}
            }

            final int dsStep = 64 / gridRes;
            final int dsHalf = dsStep >> 1;
            int validCount = 0;
            int queriedCells = 0;

            for (int gz = 0; gz < gridRes; gz++) {
                int wz = baseZ + gz * cell + (cell >> 1);
                int cz = wz >> 4;
                int relZ = gz * dsStep + dsHalf;
                for (int gx = 0; gx < gridRes; gx++) {
                    int wx = baseX + gx * cell + (cell >> 1);
                    if (wx >= innerMinX && wx < innerMaxX && wz >= innerMinZ && wz < innerMaxZ) {
                        continue;
                    }
                    int cx = wx >> 4;
                    if (tier == 1 && (nearOcc.contains(packChunkCol(cx, cz)) || isChunkInsideNearRadius(cx, cz))) {
                        continue;
                    }
                    queriedCells++;

                    int relX = gx * dsStep + dsHalf;
                    int colBase = ((relX * 64) + relZ) * maxSlices;

                    // Scan slices: find highest slice (opaque or translucent water), highest seabed below water, and Layer 1 sub-surface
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
                        int rgb = (r << 16) | (g << 8) | b;
                        if (maxY > bestMaxY) {
                            // Demote previous opaque top to seabed candidate if a translucent slice sits above it
                            if (bestAlpha == 15 && bestMaxY > seabedMaxY) {
                                seabedMaxY = bestMaxY;
                                seabedRgb = bestRgb;
                            }
                            bestMaxY = maxY;
                            bestMinY = minY;
                            bestRgb = rgb;
                            bestAlpha = a4;
                            bestSky = (int) (dp & 0xFL);
                            bestBlk = (int) ((dp >>> 4) & 0xFL);
                            bestSlice = s;
                        } else if (a4 == 15 && maxY > seabedMaxY) {
                            seabedMaxY = maxY;
                            seabedRgb = rgb;
                        }
                    }

                    if (bestSlice < 0) continue;

                    int idx = gz * gridRes + gx;
                    boolean isWater = (bestAlpha > 0 && bestAlpha < 15);
                    int finalRgb = bestRgb;
                    if (isWater && seabedMaxY != Integer.MIN_VALUE && seabedMaxY < bestMaxY) {
                        // Rank #5: Beer-Lambert exponential water depth absorption over seabed!
                        int waterDepth = Math.max(1, bestMaxY - seabedMaxY);
                        float t = 1.0f - (float) Math.exp(-waterDepth * 0.22);
                        int wr = (bestRgb >> 16) & 0xFF;
                        int wg = (bestRgb >> 8) & 0xFF;
                        int wb = bestRgb & 0xFF;
                        int sr = (seabedRgb >> 16) & 0xFF;
                        int sg = (seabedRgb >> 8) & 0xFF;
                        int sb = seabedRgb & 0xFF;
                        // Shallow: 55% seabed + 45% water tint; Deep: rich deep-ocean water absorption
                        float shallowR = sr * 0.52f + wr * 0.48f;
                        float shallowG = sg * 0.52f + wg * 0.48f;
                        float shallowB = sb * 0.50f + wb * 0.50f;
                        float deepR = wr * 0.44f;
                        float deepG = wg * 0.62f;
                        float deepB = Math.min(255.0f, wb * 0.90f);
                        int fr = clampByte(Math.round(shallowR + (deepR - shallowR) * t));
                        int fg = clampByte(Math.round(shallowG + (deepG - shallowG) * t));
                        int fb = clampByte(Math.round(shallowB + (deepB - shallowB) * t));
                        finalRgb = (fr << 16) | (fg << 8) | fb;
                    }

                    int qr = ((finalRgb >> 16) & 0xFF) & 0xFC;
                    int qg = ((finalRgb >> 8) & 0xFF) & 0xFC;
                    int qb2 = (finalRgb & 0xFF) & 0xFC;

                    topY[idx] = bestMaxY;
                    bottomY[idx] = Math.min(bestMinY, bestMaxY - 1);
                    rgbGrid[idx] = (qr << 16) | (qg << 8) | qb2;
                    skyGrid[idx] = (byte) bestSky;
                    blkGrid[idx] = (byte) bestBlk;
                    waterGrid[idx] = isWater;
                    valid[idx] = true;
                    validCount++;

                    if (hasTex && !isWater) {
                        resolveSliceAtlasSlots(crs, relX, relZ, bestSlice, topTexGrid, sideTexGrid, idx);
                    }

                    // Rank #1 Multi-Slice Layer 1: capture opaque sub-surface beneath trees/bridges/Nether ceiling (gap >= 3)
                    if (!isWater && maxSlices > 1) {
                        int bestSubMaxY = Integer.MIN_VALUE;
                        int bestSubRgb = 0;
                        int bestSubSky = 15;
                        int bestSubBlk = 0;
                        int bestSubSlice = -1;
                        for (int s = 0; s < maxSlices; s++) {
                            if (s == bestSlice) continue;
                            long dp = arr[colBase + s];
                            if (dp == 0L) continue;
                            int a4 = (int) ((dp >>> 56) & 0xFL);
                            if (a4 < 15) continue;
                            int sMaxY = (int) ((dp >>> 20) & 0xFFFL) + yOffset;
                            int sMinY = (int) ((dp >>> 8) & 0xFFFL) + yOffset;
                            if (sMaxY <= sMinY) continue;
                            if (bestMinY - sMaxY < 3) continue;
                            if (sMaxY > bestSubMaxY) {
                                bestSubMaxY = sMaxY;
                                int r = (int) ((dp >>> 48) & 0xFFL);
                                int g = (int) ((dp >>> 40) & 0xFFL);
                                int b = (int) ((dp >>> 32) & 0xFFL);
                                bestSubRgb = ((r & 0xFC) << 16) | ((g & 0xFC) << 8) | (b & 0xFC);
                                bestSubSky = (int) (dp & 0xFL);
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
                            if (hasTex) {
                                resolveSliceAtlasSlots(crs, relX, relZ, bestSubSlice, subTopTex, null, idx);
                            }
                        }
                    }
                }
            }
            return new int[] {validCount, queriedCells};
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

    private void resolveSliceAtlasSlots(
            Object crs, int relX, int relZ, int slice, byte[] topOut, byte[] sideOut, int idx) {
        try {
            int setId = ((Number) mCrsGetTexSetId.invoke(crs, relX, relZ, slice)).intValue();
            if (setId <= 0) return;
            short[] faceIds = (short[]) mTexRegGetFaceTileIds.invoke(blockTexRegistryInstance, setId);
            if (faceIds == null || faceIds.length < 3) return;
            // EDhDirection.faceIndex: 0=DOWN, 1=UP, 2=NORTH, 3=SOUTH, 4=WEST, 5=EAST
            int upDhId = faceIds[1] & 0xFFFF;
            if (topOut != null && upDhId > 0) {
                topOut[idx] = (byte) dhAtlasPacker.registerDhTile(upDhId, blockTexRegistryInstance, fTexRegPixels);
            }
            if (sideOut != null) {
                int sideDhId = faceIds[2] & 0xFFFF;
                if (sideDhId <= 0) sideDhId = upDhId;
                if (sideDhId > 0) {
                    sideOut[idx] = (byte) dhAtlasPacker.registerDhTile(sideDhId, blockTexRegistryInstance, fTexRegPixels);
                }
            }
        } catch (Throwable ignored) {}
    }

    /**
     * Adaptive per-tier grid resolution (every value divides 64 cleanly for FullDataSourceV2):
     * - High: Tier 1 gets 32x32 (2-block sharp close horizon!), Tiers 2-4 stay 16x16 (avoids 450k sub-pixel far tris!)
     * - Fast: Tiers 1-3 get 16x16, Tier 4 (1-2.3 km away) gets 8x8 for maximum Vision Pro 90 fps headroom!
     */
    private static int resolveGridRes(int tier, boolean highQuality) {
        if (highQuality) {
            return (tier == 1) ? GRID_RES_HIGH : GRID_RES_FAST;
        }
        return (tier >= 4) ? 8 : GRID_RES_FAST;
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

            final int dsStep = 64 / gridRes; // 4 for 16x16, 2 for 32x32
            final int dsHalf = dsStep >> 1;
            int validCount = 0;
            int queriedCells = 0;

            for (int gz = 0; gz < gridRes; gz++) {
                int wz = baseZ + gz * cell + (cell >> 1);
                int cz = wz >> 4;
                int relZ = gz * dsStep + dsHalf;
                for (int gx = 0; gx < gridRes; gx++) {
                    int wx = baseX + gx * cell + (cell >> 1);
                    if (wx >= innerMinX && wx < innerMaxX && wz >= innerMinZ && wz < innerMaxZ) {
                        continue;
                    }
                    int cx = wx >> 4;
                    if (tier == 1 && (nearOcc.contains(packChunkCol(cx, cz)) || isChunkInsideNearRadius(cx, cz))) {
                        continue;
                    }
                    queriedCells++;

                    int relX = gx * dsStep + dsHalf;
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
                            boolean isLiq = false;
                            try {
                                isLiq = Boolean.TRUE.equals(mBsIsLiquid.invoke(bs));
                            } catch (Throwable ignored) {}
                            idKind[id] = (byte) (isLiq ? 3 : 2);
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

    private boolean isChunkInsideNearRadius(int cx, int cz) {
        int pcx = centerBlockX >> 4;
        int pcz = centerBlockZ >> 4;
        int dx = cx - pcx;
        int dz = cz - pcz;
        // Exact match to ClientCaptureEngine's circular near-chunk mask (no +1 chunk black moat!)
        int r = Math.max(1, nearChunkRadius);
        return (dx * dx + dz * dz) <= (r * r + 1);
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

        TileBorderHeights(int gridRes, int[] north, int[] south, int[] west, int[] east) {
            this.gridRes = gridRes;
            this.north = north;
            this.south = south;
            this.west = west;
            this.east = east;
        }

        static TileBorderHeights fromGrid(int gridRes, int[] topY, boolean[] valid) {
            int[] n = new int[gridRes];
            int[] s = new int[gridRes];
            int[] w = new int[gridRes];
            int[] e = new int[gridRes];
            for (int i = 0; i < gridRes; i++) {
                int nIdx = i;
                int sIdx = (gridRes - 1) * gridRes + i;
                int wIdx = i * gridRes;
                int eIdx = i * gridRes + (gridRes - 1);
                n[i] = valid[nIdx] ? topY[nIdx] : Integer.MIN_VALUE;
                s[i] = valid[sIdx] ? topY[sIdx] : Integer.MIN_VALUE;
                w[i] = valid[wIdx] ? topY[wIdx] : Integer.MIN_VALUE;
                e[i] = valid[eIdx] ? topY[eIdx] : Integer.MIN_VALUE;
            }
            return new TileBorderHeights(gridRes, n, s, w, e);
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

        private void putVert(int x, int y, int z, byte r, byte g, byte b, byte t, byte pl, byte flags) {
            byte[] dst = this.rawBytes;
            int p = this.bytePos;
            dst[p] = (byte) (x & 0xFF);
            dst[p + 1] = (byte) ((x >> 8) & 0xFF);
            dst[p + 2] = (byte) (y & 0xFF);
            dst[p + 3] = (byte) ((y >> 8) & 0xFF);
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
     * Rank #7: Packs up to 255 unique DH `BlockTextureRegistry` 16x16 ratio-encoded tiles into a 256x256 RGBA8 PNG.
     * Slot 0 is prefilled with neutral `(128, 128, 128, 255)` (= 1.0x multiplier in `StockDhLod`).
     */
    private static final class DhBlockAtlasPacker {
        private final BufferedImage atlasImage = new BufferedImage(256, 256, BufferedImage.TYPE_INT_ARGB);
        private final Map<Integer, Integer> dhTileToSlot = new ConcurrentHashMap<>();
        private final AtomicInteger version = new AtomicInteger(0);
        private int nextSlot = 1;

        DhBlockAtlasPacker() {
            // Prefill entire 256x256 image with neutral (128, 128, 128, 255) so slot 0 and unused slots are 1.0x identity
            int neutralArgb = (0xFF << 24) | (128 << 16) | (128 << 8) | 128;
            for (int y = 0; y < 256; y++) {
                for (int x = 0; x < 256; x++) {
                    atlasImage.setRGB(x, y, neutralArgb);
                }
            }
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
                        int a = tileBytes[off + 3] & 0xFF;
                        int argb = (a << 24) | (r << 16) | (g << 8) | b;
                        atlasImage.setRGB(tileX + tx, tileY + ty, argb);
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

    private static long packTileKey(int dim, int tier, int rx, int rz) {
        long h = 1469598103934665603L;
        h = (h ^ dim) * 1099511628211L;
        h = (h ^ tier) * 1099511628211L;
        h = (h ^ rx) * 1099511628211L;
        h = (h ^ rz) * 1099511628211L;
        return h;
    }

    private static final class MeshBuilder {
        float[] posNorm;
        int[] colors;
        int[] indices;
        int vertexCount = 0;
        int indexCount = 0;

        MeshBuilder(int initialVerts) {
            int cap = Math.max(64, initialVerts);
            this.posNorm = new float[cap * 6];
            this.colors = new int[cap];
            this.indices = new int[(cap / 4) * 6 + 24];
        }

        void addQuad(
                float x0, float y0, float z0,
                float x1, float y1, float z1,
                float x2, float y2, float z2,
                float x3, float y3, float z3,
                float nx, float ny, float nz,
                int rgba) {
            ensureVerts(vertexCount + 4);
            ensureIndices(indexCount + 6);
            int base = vertexCount;
            putVert(x0, y0, z0, nx, ny, nz, rgba);
            putVert(x1, y1, z1, nx, ny, nz, rgba);
            putVert(x2, y2, z2, nx, ny, nz, rgba);
            putVert(x3, y3, z3, nx, ny, nz, rgba);
            indices[indexCount++] = base;
            indices[indexCount++] = base + 1;
            indices[indexCount++] = base + 2;
            indices[indexCount++] = base;
            indices[indexCount++] = base + 2;
            indices[indexCount++] = base + 3;
        }

        private void putVert(float x, float y, float z, float nx, float ny, float nz, int rgba) {
            int o = vertexCount * 6;
            posNorm[o] = x;
            posNorm[o + 1] = y;
            posNorm[o + 2] = z;
            posNorm[o + 3] = nx;
            posNorm[o + 4] = ny;
            posNorm[o + 5] = nz;
            colors[vertexCount] = rgba;
            vertexCount++;
        }

        private void ensureVerts(int needed) {
            if (needed <= colors.length) return;
            int next = Math.max(needed, colors.length * 2);
            posNorm = java.util.Arrays.copyOf(posNorm, next * 6);
            colors = java.util.Arrays.copyOf(colors, next);
        }

        private void ensureIndices(int needed) {
            if (needed <= indices.length) return;
            int next = Math.max(needed, indices.length * 2);
            indices = java.util.Arrays.copyOf(indices, next);
        }
    }
}
