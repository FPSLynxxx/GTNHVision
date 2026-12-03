package com.picode.gtnhvision.engine;

import com.picode.gtnhvision.GTNHVisionMod;
import com.picode.gtnhvision.LanWebSocketServer;
import java.awt.Color;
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
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import net.minecraft.world.World;

/**
 * Phase 3 Distant Horizons (DH) Multi-Ring Regional LOD Engine:
 * - Zero compile-time dependency on Distant Horizons (pure cached Java reflection on `DhApi.Delayed`)
 * - Zero OpenGL/LWJGL calls & zero tick-thread blocking (dedicated low-priority background daemon thread)
 * - Streams concentric Tier 1 (64x64), Tier 2 (128x128), and Tier 3 (256x256) vertex-colored regional meshes (`0x03`)
 *   ONLY when Vision Pro is in 1:1 ImmersiveSpace with `dhEnabled = true`
 * - Enforces strict Near-Chunk Occupancy Bitmask & inner-ring seam culling so Tier 0 <-> Tier 1..3 NEVER Z-fight!
 */
public final class DistantHorizonsLodEngine {

    public static final byte MSG_DH_LOD_TILE_MESH = 0x03;
    public static final byte MSG_MESH_UNLOAD = 0x04;

    private static final int GRID_RES = 16; // 16x16 cells per regional tile -> ~450 tris/tile (8x lighter on Vision Pro M2!)
    private static final int TIER1_RADIUS = 2; // 5x5 tiles of 64x64 = 320x320 blocks (~10 chunks radius)
    private static final int TIER2_RADIUS = 3; // 7x7 tiles of 128x128 = 896x896 blocks (~28 chunks radius)
    private static final int TIER3_RADIUS = 3; // 7x7 tiles of 256x256 = 1792x1792 blocks (~56 chunks radius / 112 chunks across!)

    private final ExecutorService worker = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "GTNHVision-DH-LOD");
        t.setDaemon(true);
        t.setPriority(Thread.MIN_PRIORITY + 1);
        return t;
    });

    private final AtomicBoolean workerBusy = new AtomicBoolean(false);
    private final AtomicBoolean shutdownFlag = new AtomicBoolean(false);
    private final AtomicInteger activeTileCount = new AtomicInteger(0);

    private volatile boolean dhEnabled = false;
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

    private Object softCache = null;
    private final Map<String, Integer> colorCache = new ConcurrentHashMap<>();
    private final Map<Long, Integer> emittedTileHashes = new HashMap<>();
    private final Map<Long, Integer> emittedTileOccVersions = new HashMap<>();
    private final Map<Long, int[]> emittedTileCoords = new HashMap<>(); // key -> {dim, tier, rx, rz}

    private long lastWorkerTriggerMs = 0L;
    private int lastNearOccupancyHash = 0;

    public int getActiveTileCount() {
        return activeTileCount.get();
    }

    public boolean isDhEnabled() {
        return dhEnabled;
    }

    public void setDhEnabled(boolean enabled, LanWebSocketServer wsServer) {
        if (this.dhEnabled == enabled) return;
        this.dhEnabled = enabled;
        if (!enabled && wsServer != null) {
            worker.execute(() -> unloadAllTiles(wsServer));
        }
    }

    public void onDimensionChanged(LanWebSocketServer wsServer) {
        if (wsServer != null) {
            worker.execute(() -> unloadAllTiles(wsServer));
        }
    }

    /**
     * Lightweight tick-thread notification (< 0.05 ms): snapshots active near-chunk occupancy and
     * wakes the background DH LOD worker at most once every 250 ms when in 1:1 Immersive mode.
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
            if (!emittedTileCoords.isEmpty() && workerBusy.compareAndSet(false, true)) {
                worker.execute(() -> {
                    try {
                        unloadAllTiles(wsServer);
                    } finally {
                        workerBusy.set(false);
                    }
                });
            }
            return;
        }

        long nowMs = System.currentTimeMillis();
        if (nowMs - lastWorkerTriggerMs < 250L) return;

        // Build compact chunk-column occupancy set from loadedSubchunks (20-bit signed cx @ bits 24..43, cz @ bits 4..23)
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

        this.currentDim = dim;
        this.centerBlockX = playerX;
        this.centerBlockZ = playerZ;
        this.nearChunkRadius = chunkRadius;

        if (workerBusy.compareAndSet(false, true)) {
            lastWorkerTriggerMs = nowMs;
            final World worldRef = world;
            worker.execute(() -> {
                try {
                    processStep(worldRef, wsServer);
                } catch (Throwable t) {
                    GTNHVisionMod.LOG.debug("DH LOD worker step skipped: {}", t.toString());
                } finally {
                    workerBusy.set(false);
                }
            });
        }
    }

    public void shutdown() {
        shutdownFlag.set(true);
        dhEnabled = false;
        worker.shutdownNow();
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
            GTNHVisionMod.LOG.info("Phase 3 DistantHorizonsLodEngine attached to live DhApi.Delayed!");
        } catch (Throwable t) {
            apiAvailable = false;
            GTNHVisionMod.LOG.info("Distant Horizons API not present (Phase 3 DH LODs inactive): {}", t.getClass().getSimpleName());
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

    private void processStep(World mcWorld, LanWebSocketServer wsServer) throws Exception {
        if (!dhEnabled || shutdownFlag.get() || !wsServer.hasClients()) {
            if (!dhEnabled) unloadAllTiles(wsServer);
            return;
        }
        ensureApiResolved();
        if (!apiAvailable) return;

        Object worldProxy = fWorldProxy.get(null);
        Object terrainRepo = fTerrainRepo.get(null);
        if (worldProxy == null || terrainRepo == null) return;

        Object level = resolveLevelWrapper(worldProxy, mcWorld, currentDim);
        if (level == null) return;
        if (softCache == null) {
            softCache = mCreateSoftCache.invoke(terrainRepo);
        }

        final int dim = currentDim;
        final int px = centerBlockX;
        final int pz = centerBlockZ;
        final Set<Long> nearOcc = nearChunkOccupancy;
        final int occVer = nearOccupancyVersion;

        // Compute desired concentric ring tiles around player (Tier 1 -> Tier 2 -> Tier 3)
        int t1Cx = Math.floorDiv(px, 64);
        int t1Cz = Math.floorDiv(pz, 64);
        int t2Cx = Math.floorDiv(px, 128);
        int t2Cz = Math.floorDiv(pz, 128);
        int t3Cx = Math.floorDiv(px, 256);
        int t3Cz = Math.floorDiv(pz, 256);

        int t1MinX = (t1Cx - TIER1_RADIUS) * 64;
        int t1MaxX = (t1Cx + TIER1_RADIUS + 1) * 64;
        int t1MinZ = (t1Cz - TIER1_RADIUS) * 64;
        int t1MaxZ = (t1Cz + TIER1_RADIUS + 1) * 64;

        int t2MinX = (t2Cx - TIER2_RADIUS) * 128;
        int t2MaxX = (t2Cx + TIER2_RADIUS + 1) * 128;
        int t2MinZ = (t2Cz - TIER2_RADIUS) * 128;
        int t2MaxZ = (t2Cz + TIER2_RADIUS + 1) * 128;

        Set<Long> desiredKeys = new HashSet<>(192);
        List<int[]> pendingWork = new ArrayList<>(192);

        collectRingTiles(dim, 1, t1Cx, t1Cz, TIER1_RADIUS, desiredKeys, pendingWork, occVer);
        collectRingTiles(dim, 2, t2Cx, t2Cz, TIER2_RADIUS, desiredKeys, pendingWork, occVer);
        collectRingTiles(dim, 3, t3Cx, t3Cz, TIER3_RADIUS, desiredKeys, pendingWork, occVer);

        // Evict out-of-range or old-dimension tiles immediately (`0x04` kind=1)
        Iterator<Map.Entry<Long, int[]>> it = emittedTileCoords.entrySet().iterator();
        while (it.hasNext()) {
            Map.Entry<Long, int[]> e = it.next();
            if (!desiredKeys.contains(e.getKey())) {
                int[] c = e.getValue();
                wsServer.broadcast(encodeMeshUnload(1, c[0], c[2], c[1], c[3]));
                emittedTileHashes.remove(e.getKey());
                emittedTileOccVersions.remove(e.getKey());
                it.remove();
            }
        }
        activeTileCount.set(emittedTileCoords.size());

        if (pendingWork.isEmpty()) return;

        // Sort strictly concentric outward: Tier 1 nearest first, then Tier 2, then Tier 3
        pendingWork.sort(Comparator
                .comparingInt((int[] a) -> a[0])
                .thenComparingInt(a -> a[3]));

        // Build at most 3 tiles per 250 ms step (~12 tiles/sec) to keep MC + Vision Pro buttery smooth!
        int built = 0;
        for (int[] job : pendingWork) {
            if (!dhEnabled || shutdownFlag.get() || !wsServer.hasClients() || dim != currentDim) break;
            int tier = job[0];
            int rx = job[1];
            int rz = job[2];
            long key = packTileKey(dim, tier, rx, rz);

            int innerMinX = (tier == 2) ? t1MinX : (tier == 3 ? t2MinX : Integer.MAX_VALUE);
            int innerMaxX = (tier == 2) ? t1MaxX : (tier == 3 ? t2MaxX : Integer.MIN_VALUE);
            int innerMinZ = (tier == 2) ? t1MinZ : (tier == 3 ? t2MinZ : Integer.MAX_VALUE);
            int innerMaxZ = (tier == 2) ? t1MaxZ : (tier == 3 ? t2MaxZ : Integer.MIN_VALUE);

            byte[] frame = buildRegionalTileMesh(
                    terrainRepo, level, dim, tier, rx, rz, nearOcc,
                    innerMinX, innerMaxX, innerMinZ, innerMaxZ);

            emittedTileOccVersions.put(key, occVer);
            if (frame != null) {
                int h = java.util.Arrays.hashCode(frame);
                Integer prevH = emittedTileHashes.get(key);
                if (prevH == null || prevH.intValue() != h) {
                    emittedTileHashes.put(key, h);
                    emittedTileCoords.put(key, new int[] {dim, tier, rx, rz});
                    wsServer.broadcast(frame);
                }
            } else if (emittedTileCoords.containsKey(key)) {
                emittedTileCoords.remove(key);
                emittedTileHashes.remove(key);
                wsServer.broadcast(encodeMeshUnload(1, dim, rx, tier, rz));
            }
            activeTileCount.set(emittedTileCoords.size());
            built++;
            if (built >= 3) break;
        }
    }

    private void collectRingTiles(
            int dim,
            int tier,
            int centerRx,
            int centerRz,
            int radius,
            Set<Long> desiredKeys,
            List<int[]> pendingWork,
            int occVer) {
        int maxDistSq = radius * radius + 2;
        for (int drx = -radius; drx <= radius; drx++) {
            for (int drz = -radius; drz <= radius; drz++) {
                int d2 = drx * drx + drz * drz;
                if (d2 > maxDistSq) continue;
                int rx = centerRx + drx;
                int rz = centerRz + drz;
                long key = packTileKey(dim, tier, rx, rz);
                desiredKeys.add(key);

                boolean neverBuilt = !emittedTileOccVersions.containsKey(key);
                // Re-evaluate inner Tier 1 seam tiles whenever near-chunk occupancy changes
                boolean seamStale = (tier == 1 && d2 <= 4 && emittedTileOccVersions.getOrDefault(key, -1) != occVer);
                if (neverBuilt || seamStale) {
                    pendingWork.add(new int[] {tier, rx, rz, d2});
                }
            }
        }
    }

    private void unloadAllTiles(LanWebSocketServer wsServer) {
        if (emittedTileCoords.isEmpty()) return;
        for (int[] c : emittedTileCoords.values()) {
            wsServer.broadcast(encodeMeshUnload(1, c[0], c[2], c[1], c[3]));
        }
        emittedTileCoords.clear();
        emittedTileHashes.clear();
        emittedTileOccVersions.clear();
        activeTileCount.set(0);
    }

    /**
     * Samples a 32x32 grid across the regional tile (`64x64`, `128x128`, or `256x256` blocks),
     * enforces strict Near-Chunk Occupancy Bitmask & inner-ring seam culling, and greedy-meshes
     * flat top surfaces + cliff skirts into a compact `0x03 DH_LOD_TILE_MESH` binary frame.
     */
    private byte[] buildRegionalTileMesh(
            Object terrainRepo,
            Object level,
            int dim,
            int tier,
            int rx,
            int rz,
            Set<Long> nearOcc,
            int innerMinX,
            int innerMaxX,
            int innerMinZ,
            int innerMaxZ) throws Exception {
        final int tileBlocks = 64 << (tier - 1);
        final int cell = tileBlocks / GRID_RES; // 2 (T1), 4 (T2), 8 (T3)
        final int baseX = rx * tileBlocks;
        final int baseZ = rz * tileBlocks;

        int[] topY = new int[GRID_RES * GRID_RES];
        int[] bottomY = new int[GRID_RES * GRID_RES];
        int[] rgbGrid = new int[GRID_RES * GRID_RES];
        boolean[] valid = new boolean[GRID_RES * GRID_RES];
        int validCount = 0;

        for (int gz = 0; gz < GRID_RES; gz++) {
            int wz0 = baseZ + gz * cell;
            int wz1 = wz0 + cell - 1;
            int wz = wz0 + (cell >> 1);
            int cz0 = wz0 >> 4;
            int cz1 = wz1 >> 4;
            for (int gx = 0; gx < GRID_RES; gx++) {
                int wx0 = baseX + gx * cell;
                int wx1 = wx0 + cell - 1;
                int wx = wx0 + (cell >> 1);
                // 1. Inner-ring seam cull (Tier 2 culls Tier 1 interior; Tier 3 culls Tier 2 interior)
                if (wx >= innerMinX && wx < innerMaxX && wz >= innerMinZ && wz < innerMaxZ) {
                    continue;
                }
                // 2. Strict 4-corner Tier-0 Near-Chunk Occupancy Bitmask + safety margin cull (ZERO stereo Z-fighting!)
                int cx0 = wx0 >> 4;
                int cx1 = wx1 >> 4;
                if (tier == 1) {
                    if (nearOcc.contains(packChunkCol(cx0, cz0)) || nearOcc.contains(packChunkCol(cx1, cz0))
                            || nearOcc.contains(packChunkCol(cx0, cz1)) || nearOcc.contains(packChunkCol(cx1, cz1))
                            || isChunkInsideNearRadius(cx0, cz0) || isChunkInsideNearRadius(cx1, cz0)
                            || isChunkInsideNearRadius(cx0, cz1) || isChunkInsideNearRadius(cx1, cz1)) {
                        continue;
                    }
                }

                Object res = mGetColumnDataAtBlockPos.invoke(terrainRepo, level, wx, wz, softCache);
                if (res == null || !Boolean.TRUE.equals(fResultSuccess.get(res))) continue;
                Object[] pts = (Object[]) fResultPayload.get(res);
                if (pts == null || pts.length == 0) continue;

                // Pick highest non-air surface column point
                Object topPt = null;
                int bestY = Integer.MIN_VALUE;
                for (Object pt : pts) {
                    if (pt == null) continue;
                    Object bs = fPtBlockState.get(pt);
                    if (bs == null || Boolean.TRUE.equals(mBsIsAir.invoke(bs))) continue;
                    int ty = fPtTopY.getInt(pt);
                    if (ty > bestY) {
                        bestY = ty;
                        topPt = pt;
                    }
                }
                if (topPt == null) continue;

                int idx = gz * GRID_RES + gx;
                int ty = fPtTopY.getInt(topPt);
                int by = fPtBottomY.getInt(topPt);
                int skyL = Math.max(0, Math.min(15, fPtSkyLight.getInt(topPt)));
                int blkL = Math.max(0, Math.min(15, fPtBlockLight.getInt(topPt)));
                int rawRgb = resolveColumnColor(level, fPtBlockState.get(topPt), fPtBiome.get(topPt), wx, ty, wz);

                // Bake subtle Minecraft light attenuation & quantize RGB slightly for higher greedy merge ratio
                float light = 0.55f + 0.45f * (Math.max(skyL, blkL) / 15.0f);
                int r = clampByte(Math.round(((rawRgb >> 16) & 0xFF) * light)) & 0xF8;
                int g = clampByte(Math.round(((rawRgb >> 8) & 0xFF) * light)) & 0xF8;
                int b = clampByte(Math.round((rawRgb & 0xFF) * light)) & 0xF8;

                topY[idx] = ty;
                bottomY[idx] = Math.min(by, ty - 1);
                rgbGrid[idx] = (r << 16) | (g << 8) | b;
                valid[idx] = true;
                validCount++;
            }
        }

        if (validCount == 0) return null;

        MeshBuilder mb = new MeshBuilder(validCount * 4);
        boolean[] visited = new boolean[GRID_RES * GRID_RES];

        // 1. 2D Greedy Top-Face Meshing (merges adjacent same-height, same-color cells!)
        for (int gz = 0; gz < GRID_RES; gz++) {
            for (int gx = 0; gx < GRID_RES; gx++) {
                int idx = gz * GRID_RES + gx;
                if (!valid[idx] || visited[idx]) continue;
                int y = topY[idx];
                int rgb = rgbGrid[idx];

                int w = 1;
                while (gx + w < GRID_RES) {
                    int n = gz * GRID_RES + (gx + w);
                    if (!valid[n] || visited[n] || topY[n] != y || rgbGrid[n] != rgb) break;
                    w++;
                }
                int h = 1;
                outerH:
                while (gz + h < GRID_RES) {
                    for (int k = 0; k < w; k++) {
                        int n = (gz + h) * GRID_RES + (gx + k);
                        if (!valid[n] || visited[n] || topY[n] != y || rgbGrid[n] != rgb) break outerH;
                    }
                    h++;
                }
                for (int dz = 0; dz < h; dz++) {
                    for (int dx = 0; dx < w; dx++) {
                        visited[(gz + dz) * GRID_RES + (gx + dx)] = true;
                    }
                }

                float x0 = gx * cell;
                float x1 = (gx + w) * cell;
                float z0 = gz * cell;
                float z1 = (gz + h) * cell;
                int rgbaTop = packRgba(rgb, 1.0f);
                // CCW winding looking from +Y (normal = +Y)
                mb.addQuad(
                        x0, y, z0,
                        x0, y, z1,
                        x1, y, z1,
                        x1, y, z0,
                        0f, 1f, 0f,
                        rgbaTop);
            }
        }

        // 2. Cliff Skirt Quads (emitted ONLY where neighbor drops in Y or at culled borders)
        int maxSkirt = (tier == 1) ? 16 : (tier == 2 ? 24 : 32);
        for (int gz = 0; gz < GRID_RES; gz++) {
            for (int gx = 0; gx < GRID_RES; gx++) {
                int idx = gz * GRID_RES + gx;
                if (!valid[idx]) continue;
                int y = topY[idx];
                int rgb = rgbGrid[idx];
                float x0 = gx * cell;
                float x1 = x0 + cell;
                float z0 = gz * cell;
                float z1 = z0 + cell;

                int rgbaEW = packRgba(rgb, 0.68f);
                int rgbaNS = packRgba(rgb, 0.82f);

                // +X face
                int nyPX = (gx + 1 < GRID_RES && valid[idx + 1]) ? topY[idx + 1] : Math.max(bottomY[idx], y - maxSkirt);
                if (y > nyPX) {
                    int yb = Math.max(nyPX, y - maxSkirt);
                    mb.addQuad(x1, y, z1, x1, yb, z1, x1, yb, z0, x1, y, z0, 1f, 0f, 0f, rgbaEW);
                }
                // -X face
                int nyNX = (gx - 1 >= 0 && valid[idx - 1]) ? topY[idx - 1] : Math.max(bottomY[idx], y - maxSkirt);
                if (y > nyNX) {
                    int yb = Math.max(nyNX, y - maxSkirt);
                    mb.addQuad(x0, y, z0, x0, yb, z0, x0, yb, z1, x0, y, z1, -1f, 0f, 0f, rgbaEW);
                }
                // +Z face
                int nyPZ = (gz + 1 < GRID_RES && valid[idx + GRID_RES]) ? topY[idx + GRID_RES] : Math.max(bottomY[idx], y - maxSkirt);
                if (y > nyPZ) {
                    int yb = Math.max(nyPZ, y - maxSkirt);
                    mb.addQuad(x0, y, z1, x0, yb, z1, x1, yb, z1, x1, y, z1, 0f, 0f, 1f, rgbaNS);
                }
                // -Z face
                int nyNZ = (gz - 1 >= 0 && valid[idx - GRID_RES]) ? topY[idx - GRID_RES] : Math.max(bottomY[idx], y - maxSkirt);
                if (y > nyNZ) {
                    int yb = Math.max(nyNZ, y - maxSkirt);
                    mb.addQuad(x1, y, z0, x1, yb, z0, x0, yb, z0, x0, y, z0, 0f, 0f, -1f, rgbaNS);
                }
            }
        }

        if (mb.indexCount == 0) return null;
        return encodeDhLodTileMesh(dim, tier, rx, rz, mb.posNorm, mb.colors, mb.vertexCount, mb.indices, mb.indexCount);
    }

    private boolean isChunkInsideNearRadius(int cx, int cz) {
        int pcx = centerBlockX >> 4;
        int pcz = centerBlockZ >> 4;
        int dx = cx - pcx;
        int dz = cz - pcz;
        // +1 chunk radial margin guarantees DH Tier 1 never overlaps or Z-clips outer Tier 0 base walls!
        int r = Math.max(1, nearChunkRadius) + 1;
        return (dx * dx + dz * dz) <= (r * r + 1);
    }

    private int resolveColumnColor(Object level, Object blockState, Object biome, int wx, int wy, int wz) {
        String bsStr = "";
        String biomeStr = "";
        try {
            Object s = mBsSerial.invoke(blockState);
            if (s != null) bsStr = s.toString();
        } catch (Throwable ignored) {}
        try {
            if (biome != null) {
                Object b = mBiomeSerial.invoke(biome);
                if (b != null) biomeStr = b.toString();
            }
        } catch (Throwable ignored) {}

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
