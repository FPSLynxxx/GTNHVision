package com.picode.gtnhvision.engine;

import com.google.gson.JsonArray;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.picode.gtnhvision.GTNHVisionConfig;
import com.picode.gtnhvision.GTNHVisionMod;
import com.picode.gtnhvision.IGtnhVisionEngine;
import com.picode.gtnhvision.LanWebSocketServer;
import com.picode.gtnhvision.WireProtocol;
import cpw.mods.fml.common.registry.GameRegistry;
import java.awt.image.BufferedImage;
import java.awt.image.DataBufferInt;
import java.io.ByteArrayOutputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.math.RoundingMode;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.PriorityQueue;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Supplier;
import javax.imageio.ImageIO;
import net.minecraft.block.Block;
import net.minecraft.block.material.Material;
import net.minecraft.entity.Entity;
import net.minecraft.entity.player.EntityPlayer;
import net.minecraft.entity.player.EntityPlayerMP;
import net.minecraft.inventory.IInventory;
import net.minecraft.item.ItemStack;
import net.minecraft.server.MinecraftServer;
import net.minecraft.tileentity.TileEntity;
import net.minecraft.util.MathHelper;
import net.minecraft.util.MovingObjectPosition;
import net.minecraft.util.Vec3;
import net.minecraft.world.EnumSkyBlock;
import net.minecraft.world.IWorldAccess;
import net.minecraft.world.World;
import net.minecraft.world.WorldServer;
import net.minecraft.world.biome.BiomeGenBase;
import net.minecraft.world.chunk.Chunk;
import net.minecraft.world.chunk.NibbleArray;
import net.minecraft.world.chunk.storage.ExtendedBlockStorage;
import net.minecraftforge.common.DimensionManager;
import net.minecraftforge.common.util.ForgeDirection;
import net.minecraftforge.fluids.FluidTankInfo;
import net.minecraftforge.fluids.IFluidHandler;

/**
 * Pure Server-Side Headless Capture &amp; Async Off-Tick Meshing Engine (Phase 4 Architecture).
 *
 * <ul>
 *   <li>Zero client imports, zero native graphics context, 100% dedicated-server compatible.</li>
 *   <li>Bakes a crisp procedural {@code 512x512} pixel-art {@code 0x01 HELLO_ATLAS} ({@code PROTOCOL_VERSION = 2},
 *       {@code 16x16} sprites upscaled {@code 2x} into {@code 40x40} 4px-guttered cells) at startup.</li>
 *   <li>Copies immutable {@code 16x16x16} {@link SubchunkSnapshot} buffers ({@code EndlessIDs} 16-bit block IDs,
 *       nibble metadata/light, 1-voxel neighbor opacity halo, and compact TileEntity conduit/machine state)
 *       in {@code < 0.8 ms} on {@link #onServerTick()}, handing all {@code Vertex36} AO meshing and serialization
 *       off to the daemon {@code GTNHVision-Server-Mesher} thread.</li>
 *   <li>Handles {@code 0x07 CAMERA_FOCUS} and {@code 0x08 INSPECT_REQUEST} ({@code Start}, {@code Cancel},
 *       {@code Validate}, {@code pollBlocks} up to 64 blocks) emitting {@code 0x09} JSON with
 *       {@code "headlessNative": true}.</li>
 * </ul>
 */
public class ServerCaptureEngine implements IGtnhVisionEngine {

    public static final int SERVER_ATLAS_SIZE = 512;
    public static final int SERVER_TILE_INNER_PX = 32;
    public static final int SERVER_TILE_GUTTER_PX = 4;
    public static final int SERVER_TILE_CELL_PX = 40;
    public static final int SERVER_TILES_PER_ROW = 12; // 12 * 40 = 480 <= 512 (144 distinct tile slots)

    // Procedural pixel-art tile IDs inside the 512x512 server atlas
    public static final int TILE_WHITE = 0;
    public static final int TILE_STONE = 1;
    public static final int TILE_COBBLESTONE = 2;
    public static final int TILE_DIRT = 3;
    public static final int TILE_GRASS_TOP = 4;
    public static final int TILE_GRASS_SIDE = 5;
    public static final int TILE_SAND = 6;
    public static final int TILE_GRAVEL = 7;
    public static final int TILE_WOOD_LOG_SIDE = 8;
    public static final int TILE_WOOD_LOG_TOP = 9;
    public static final int TILE_WOOD_PLANKS = 10;
    public static final int TILE_LEAVES = 11;
    public static final int TILE_ORE_COAL = 12;
    public static final int TILE_ORE_IRON = 13;
    public static final int TILE_ORE_COPPER = 14;
    public static final int TILE_ORE_GOLD = 15;
    public static final int TILE_ORE_DIAMOND = 16;
    public static final int TILE_ORE_REDSTONE = 17;
    public static final int TILE_GLASS = 18;
    public static final int TILE_WATER = 19;
    public static final int TILE_LAVA = 20;
    public static final int TILE_BRICKS = 21;
    public static final int TILE_NETHERRACK = 22;
    public static final int TILE_END_STONE = 23;
    public static final int TILE_TORCH_GLOW = 24;
    public static final int TILE_METAL_BLOCK = 25;
    public static final int TILE_GT_CASING = 26;
    public static final int TILE_GT_MACHINE_IDLE = 27;
    public static final int TILE_GT_MACHINE_ACTIVE = 28;
    public static final int TILE_EU_CABLE = 29;
    public static final int TILE_GT_PIPE = 30;
    public static final int TILE_AE2_CABLE = 31;
    public static final int TILE_AE2_CONTROLLER = 32;
    public static final int TILE_CHEST_TOP = 33;
    public static final int TILE_CHEST_SIDE = 34;
    public static final int TILE_CHEST_FRONT = 35;
    public static final int TILE_DRAWER_FRONT = 36;
    public static final int TILE_CROP = 37;

    // Visual geometry kinds stored in packed 32-bit block profile ints
    public static final int SHAPE_AIR = 0;
    public static final int SHAPE_FULL_CUBE = 1;
    public static final int SHAPE_CUTOUT_CUBE = 2;
    public static final int SHAPE_TRANSLUCENT_CUBE = 3;
    public static final int SHAPE_LIQUID = 4;
    public static final int SHAPE_CONDUIT_EU = 5;
    public static final int SHAPE_CONDUIT_PIPE = 6;
    public static final int SHAPE_CONDUIT_AE2 = 7;
    public static final int SHAPE_CHEST = 8;
    public static final int SHAPE_CROP_CROSS = 9;
    public static final int SHAPE_SLAB_HALF = 10;

    private static final long TICK_SNAPSHOT_BUDGET_NS = 550_000L; // < 0.55 ms cap (strictly inside 0.8 ms budget)
    private static final int MAX_SNAPSHOTS_PER_TICK = 4;
    private static final int MAX_WORKER_QUEUE = 512;

    private static final class FocusState {
        final boolean hasClientFocus;
        final boolean pinBaseAnchor;
        final int dim;
        final int x;
        final int y;
        final int z;
        final int nearRadius;
        final int dhFlags;

        FocusState(
                boolean hasClientFocus,
                boolean pinBaseAnchor,
                int dim,
                int x,
                int y,
                int z,
                int nearRadius,
                int dhFlags) {
            this.hasClientFocus = hasClientFocus;
            this.pinBaseAnchor = pinBaseAnchor;
            this.dim = dim;
            this.x = x;
            this.y = y;
            this.z = z;
            this.nearRadius = nearRadius;
            this.dhFlags = dhFlags;
        }
    }

    /** Compact immutable TileEntity visual override for a single voxel inside a {@link SubchunkSnapshot}. */
    public static final class TeVisualOverride {
        public final int localIndex; // (ly << 8) | (lz << 4) | lx
        public final int shapeKind;
        public final byte layer;
        public final int frontSide; // 0..5 (2..5 horizontal)
        public final boolean active;
        public final int connectionMask; // bits 0..5 = -Y, +Y, -Z, +Z, -X, +X
        public final int tintRgb; // 0xRRGGBB

        public TeVisualOverride(
                int localIndex,
                int shapeKind,
                byte layer,
                int frontSide,
                boolean active,
                int connectionMask,
                int tintRgb) {
            this.localIndex = localIndex;
            this.shapeKind = shapeKind;
            this.layer = layer;
            this.frontSide = frontSide;
            this.active = active;
            this.connectionMask = connectionMask & 0x3F;
            this.tintRgb = tintRgb & 0xFFFFFF;
        }
    }

    /**
     * Thread-safe, self-contained immutable {@code 16x16x16} subchunk snapshot + 1-voxel {@code 18x18x18}
     * neighbor halo so the background mesher thread never touches {@code WorldServer} or {@code Block} instances.
     */
    public static final class SubchunkSnapshot {
        public final int dim;
        public final int cx;
        public final int cy;
        public final int cz;
        public final long radialDistSq;
        public final short[] blockIds;     // 4096 unsigned 16-bit EndlessIDs ((ly << 8) | (lz << 4) | lx)
        public final byte[] metaNibbles;   // 2048 packed 4-bit metadata nibbles (or null -> all 0)
        public final byte[] skyNibbles;    // 2048 packed 4-bit sky light nibbles (or null -> defaultSkyLight)
        public final byte[] blockNibbles;  // 2048 packed 4-bit block light nibbles (or null -> all 0)
        public final int defaultSkyLight;  // 15 in Overworld with sky, 0 in Nether/End
        public final long[] haloOpaqueBits;      // 18x18x18 (5,832 bits = 92 longs) solid opaque neighbor mask
        public final long[] haloTranslucentBits; // 18x18x18 water/glass/ice seam-cull mask
        public final long[] haloLeavesBits;      // 18x18x18 leaf-to-leaf seam-cull mask
        public final Map<Integer, Integer> profileByBlockId; // blockId (0..65535) -> packed 32-bit visual profile
        public final TeVisualOverride[] teOverrides;

        public SubchunkSnapshot(
                int dim,
                int cx,
                int cy,
                int cz,
                long radialDistSq,
                short[] blockIds,
                byte[] metaNibbles,
                byte[] skyNibbles,
                byte[] blockNibbles,
                int defaultSkyLight,
                long[] haloOpaqueBits,
                long[] haloTranslucentBits,
                long[] haloLeavesBits,
                Map<Integer, Integer> profileByBlockId,
                TeVisualOverride[] teOverrides) {
            this.dim = dim;
            this.cx = cx;
            this.cy = cy;
            this.cz = cz;
            this.radialDistSq = radialDistSq;
            this.blockIds = blockIds;
            this.metaNibbles = metaNibbles;
            this.skyNibbles = skyNibbles;
            this.blockNibbles = blockNibbles;
            this.defaultSkyLight = defaultSkyLight;
            this.haloOpaqueBits = haloOpaqueBits;
            this.haloTranslucentBits = haloTranslucentBits;
            this.haloLeavesBits = haloLeavesBits;
            this.profileByBlockId = profileByBlockId != null ? profileByBlockId : Collections.emptyMap();
            this.teOverrides = teOverrides;
        }
    }

    /** Compiled per-layer {@code Vertex36} mesh buffers returned by {@link #meshSnapshot(SubchunkSnapshot)}. */
    public static final class LayerMeshData {
        public final byte layer;
        public final float[] vertices; // vertexCount * 8 floats (px, py, pz, nx, ny, nz, u, v)
        public final int[] colors;     // vertexCount little-endian RGBA8 ints
        public final int vertexCount;
        public final int[] indices;
        public final int indexCount;

        LayerMeshData(byte layer, float[] vertices, int[] colors, int vertexCount, int[] indices, int indexCount) {
            this.layer = layer;
            this.vertices = vertices;
            this.colors = colors;
            this.vertexCount = vertexCount;
            this.indices = indices;
            this.indexCount = indexCount;
        }
    }

    private volatile LanWebSocketServer wsServer;
    private final AtomicBoolean running = new AtomicBoolean(false);
    private volatile Thread mesherThread;
    private final Object mesherQueueLock = new Object();
    private final PriorityQueue<SubchunkSnapshot> mesherQueue =
            new PriorityQueue<>(128, (a, b) -> Long.compare(a.radialDistSq, b.radialDistSq));
    private final Set<Long> inWorkerFlight = ConcurrentHashMap.newKeySet();

    // Tick-thread & cross-thread state
    private volatile FocusState focusState = new FocusState(
            false,
            false,
            0,
            GTNHVisionConfig.serverOriginX,
            GTNHVisionConfig.serverOriginY,
            GTNHVisionConfig.serverOriginZ,
            3,
            0);
    private volatile boolean pendingFocusRefresh = false;
    private volatile boolean pendingRadiusShrink = false;
    private int tickCounter = 0;
    private int activeStreamDim = Integer.MIN_VALUE;
    private boolean hadClients = false;
    private long lastConnectionGen = 0L;
    private int lastDiscoveryAx = Integer.MIN_VALUE;
    private int lastDiscoveryAz = Integer.MIN_VALUE;
    private int lastAlertHash = 0;
    private boolean hasEmittedAlerts = false;

    private WorldServer hookedWorld = null;
    private IWorldAccess worldAccessHook = null;

    private final PriorityQueue<long[]> pendingSnapshotCoords =
            new PriorityQueue<>(256, (a, b) -> Long.compare(a[4], b[4]));
    private final Set<Long> queuedSnapshotKeys = new HashSet<>();
    private final Set<Long> dirtyPriorityKeys = ConcurrentHashMap.newKeySet();
    private final Set<Long> streamedSubchunks = ConcurrentHashMap.newKeySet();

    // Worker-owned emission tracking (guarded by emitLock so dimension resets & worker commits never race)
    private final Object emitLock = new Object();
    private final Map<Long, Set<Byte>> emittedLayersBySubchunk = new HashMap<>();
    private final Map<String, Integer> layerFrameHashes = new HashMap<>();
    private final Map<String, Integer> layerTriCounts = new HashMap<>();
    private final AtomicInteger totalTriangles = new AtomicInteger(0);

    // Lazy 64K EndlessIDs block profile cache (resolved on server tick thread only; -1 = unresolved)
    private final int[] blockProfileCache = new int[65536];

    // Bounded incoming 0x08 queues drained on server tick thread
    private final ConcurrentLinkedQueue<double[]> pendingInspectRequests = new ConcurrentLinkedQueue<>();
    private final ConcurrentLinkedQueue<String[]> pendingValidateRequests = new ConcurrentLinkedQueue<>();
    private final ConcurrentLinkedQueue<int[][]> pendingPollRequests = new ConcurrentLinkedQueue<>();

    // Cached reflection handles (zero compile-time mod dependencies)
    private static volatile boolean ebsReflectResolved = false;
    private static volatile Method ebsGet16BArrayMethod = null;
    private static final Map<Class<?>, Method> MTE_GETTER_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> LOCAL_NAME_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> ERROR_ID_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> WAS_SHUTDOWN_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> SHUTDOWN_REASON_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> IS_ACTIVE_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> FRONT_FACING_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> META_ID_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Field> PIPE_CONNECTIONS_FIELD_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> PIPE_CONNECTED_SIDE_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_REAL_CAP_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> LSC_STORED_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> LSC_CAP_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Field> LSC_IN_FIELD_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Field> LSC_OUT_FIELD_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_BAT_ENERGY_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_DIG_ITEMS_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_DIG_MAX_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_STORED_EU_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_CAP_EU_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_AVG_IN_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_AVG_OUT_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_PROG_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> GT_MAX_PROG_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> RC_TANK_MGR_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> RC_GET_TANK_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> JABBA_STORED_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> SD_COUNT_M_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> SD_GET_DRAWER_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> SD_ENABLED_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> SD_EMPTY_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> SD_PROTO_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> SD_ITEM_CNT_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Method> SD_MAX_CAP_CACHE = new ConcurrentHashMap<>();

    public ServerCaptureEngine() {
        Arrays.fill(blockProfileCache, -1);
        blockProfileCache[0] = packBlockProfile(SHAPE_AIR, WireProtocol.LAYER_OPAQUE, TILE_WHITE, TILE_WHITE, TILE_WHITE, false, false, false);
    }

    @Override
    public void start(
            int port,
            int chunkRadius,
            int subchunksPerFrame,
            int rescanIntervalTicks,
            Supplier<byte[]> atlasFrameSupplier) {
        int clampedRadius = Math.max(1, Math.min(5, chunkRadius));
        this.focusState = new FocusState(
                false,
                false,
                0,
                GTNHVisionConfig.serverOriginX,
                GTNHVisionConfig.serverOriginY,
                GTNHVisionConfig.serverOriginZ,
                clampedRadius,
                0);
        this.running.set(true);

        LanWebSocketServer ws = new LanWebSocketServer(port);
        ws.setIncomingBinaryHandler(this::onIncomingBinary);
        byte[] helloFrame = bakeProceduralHelloAtlas("GTNH 2.9.0 (Headless Server)");
        if (helloFrame != null) {
            ws.setHelloAtlas(helloFrame);
        }
        ws.start();
        this.wsServer = ws;

        Thread worker = new Thread(this::mesherWorkerLoop, "GTNHVision-Server-Mesher");
        worker.setDaemon(true);
        this.mesherThread = worker;
        worker.start();

        GTNHVisionMod.LOG.info(
                "ServerCaptureEngine started (headless pure-server mode, port={}, radius={}, procedural {}x{} atlas)",
                port,
                clampedRadius,
                SERVER_ATLAS_SIZE,
                SERVER_ATLAS_SIZE);
    }

    @Override
    public void stop() {
        running.set(false);
        LanWebSocketServer ws = this.wsServer;
        this.wsServer = null;
        if (ws != null) {
            ws.stop();
        }
        synchronized (mesherQueueLock) {
            mesherQueue.clear();
            inWorkerFlight.clear();
            mesherQueueLock.notifyAll();
        }
        Thread worker = this.mesherThread;
        this.mesherThread = null;
        if (worker != null && worker != Thread.currentThread()) {
            worker.interrupt();
            try {
                worker.join(1000L);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
        detachWorldAccess();
        resetStreamTracking();
    }

    @Override
    public void onClientTick() {}

    @Override
    public void onRenderWorldLast() {}

    @Override
    public void onServerTick() {
        LanWebSocketServer ws = this.wsServer;
        if (ws == null || !running.get()) {
            return;
        }
        MinecraftServer srv = MinecraftServer.getServer();
        if (srv == null) {
            return;
        }
        if (!ws.hasClients()) {
            if (hadClients) {
                hadClients = false;
                lastConnectionGen = ws.getConnectionGeneration();
                synchronized (mesherQueueLock) {
                    mesherQueue.clear();
                    inWorkerFlight.clear();
                }
                pendingSnapshotCoords.clear();
                queuedSnapshotKeys.clear();
                dirtyPriorityKeys.clear();
            }
            return;
        }

        tickCounter++;
        long connGen = ws.getConnectionGeneration();
        boolean justConnected = !hadClients;
        boolean newClientJoined = justConnected || (connGen > lastConnectionGen);
        hadClients = true;
        if (connGen > lastConnectionGen) {
            lastConnectionGen = connGen;
        }

        FocusState fs = this.focusState;
        EntityPlayerMP primaryPlayer = findPrimaryPlayer(srv, fs.hasClientFocus ? fs.dim : Integer.MIN_VALUE);
        int targetDim = fs.hasClientFocus
                ? fs.dim
                : (primaryPlayer != null ? primaryPlayer.dimension : 0);
        WorldServer world = resolveWorldServer(srv, targetDim);
        if (world == null) {
            return;
        }
        int actualDim = (world.provider != null) ? world.provider.dimensionId : 0;
        if (primaryPlayer == null || primaryPlayer.dimension != actualDim) {
            primaryPlayer = findPrimaryPlayer(srv, actualDim);
        }

        boolean dimChanged = false;
        if (actualDim != activeStreamDim || world != hookedWorld) {
            detachWorldAccess();
            if (activeStreamDim != Integer.MIN_VALUE) {
                dimChanged = (actualDim != activeStreamDim);
                unloadAllStreamedSubchunks(ws, activeStreamDim);
            }
            activeStreamDim = actualDim;
            ws.clearCache();
            resetStreamTracking();
            attachWorldAccess(world);
        }

        int px = primaryPlayer != null ? MathHelper.floor_double(primaryPlayer.posX) : GTNHVisionConfig.serverOriginX;
        int py = primaryPlayer != null ? MathHelper.floor_double(primaryPlayer.posY) : GTNHVisionConfig.serverOriginY;
        int pz = primaryPlayer != null ? MathHelper.floor_double(primaryPlayer.posZ) : GTNHVisionConfig.serverOriginZ;

        int ax = (fs.pinBaseAnchor && fs.dim == actualDim) ? fs.x : (fs.hasClientFocus && primaryPlayer == null ? fs.x : px);
        int ay = (fs.pinBaseAnchor && fs.dim == actualDim) ? fs.y : (fs.hasClientFocus && primaryPlayer == null ? fs.y : py);
        int az = (fs.pinBaseAnchor && fs.dim == actualDim) ? fs.z : (fs.hasClientFocus && primaryPlayer == null ? fs.z : pz);
        ws.setFocusSubchunk(ax >> 4, Math.max(0, Math.min(15, ay >> 4)), az >> 4);

        // 1. 10 Hz 33-byte 0x05 ENTITY_BATCH (player transform + server-raycasted crosshair block)
        if (newClientJoined || dimChanged || tickCounter % 2 == 0) {
            broadcastEntityBeacon(ws, world, actualDim, primaryPlayer, ax, ay, az);
        }

        // 2. Discovery + far eviction + 1 Hz 0x06 TELEMETRY_TICK
        boolean focusRefreshNow = pendingFocusRefresh;
        if (focusRefreshNow) {
            pendingFocusRefresh = false;
        }
        long dAx = (long) ax - (long) lastDiscoveryAx;
        long dAz = (long) az - (long) lastDiscoveryAz;
        boolean movedFar = (lastDiscoveryAx == Integer.MIN_VALUE) || (dAx * dAx + dAz * dAz > 1024L);
        if (newClientJoined || dimChanged || focusRefreshNow || movedFar || tickCounter % 20 == 0) {
            lastDiscoveryAx = ax;
            lastDiscoveryAz = az;
            discoverNearbySubchunks(world, actualDim, ax, ay, az, fs.nearRadius);
            evictOutOfRangeSubchunks(ws, actualDim, ax >> 4, az >> 4, fs.nearRadius);
            broadcastTelemetryTick(ws, srv, world, actualDim, px, py, pz);
        }

        // 3. 0.5 Hz 0x0B ALERT_BEACONS
        if (newClientJoined || dimChanged || tickCounter % 40 == 0) {
            scanAndBroadcastAlertBeacons(ws, world, newClientJoined || dimChanged);
        }

        // 4. Bounded 0x08 INSPECT_REQUEST / VALIDATE / pollBlocks queues
        drainInspectAndPollQueues(ws, world, actualDim);

        // 5. Fast immutable SubchunkSnapshot copy (< 0.55 ms budget) -> background worker thread
        pumpSnapshotsToWorker(world, actualDim, ax, ay, az, fs.nearRadius);
    }

    // ==================== Incoming 0x07 / 0x08 Binary Protocol Handling ====================

    void onIncomingBinary(byte[] data) {
        if (data == null || data.length < 5) {
            return;
        }
        byte msgType = data[0];
        if (msgType == WireProtocol.MSG_CAMERA_FOCUS && data.length >= 24) {
            int payloadLen = readLeInt(data, 1);
            if (payloadLen < 19 || payloadLen > data.length - 5) {
                return;
            }
            int focusDim = readLeInt(data, 5);
            float fx = Float.intBitsToFloat(readLeInt(data, 9));
            float fy = Float.intBitsToFloat(readLeInt(data, 13));
            float fz = Float.intBitsToFloat(readLeInt(data, 17));
            int modeFlags = data[21] & 0xFF;
            int rawRadius = data[22] & 0xFF;
            int dhFlags = data[23] & 0xFF;

            FocusState prev = this.focusState;
            int nextRadius = (rawRadius >= 1 && rawRadius <= 5) ? rawRadius : prev.nearRadius;
            if (nextRadius < prev.nearRadius) {
                pendingRadiusShrink = true;
            }
            boolean finiteCoords = Float.isFinite(fx) && Float.isFinite(fy) && Float.isFinite(fz);
            boolean pinBase = (modeFlags & WireProtocol.MODE_BASE_ANCHOR) != 0 && finiteCoords;
            int ix = finiteCoords ? MathHelper.floor_float(fx) : prev.x;
            int iy = finiteCoords ? MathHelper.floor_float(fy) : prev.y;
            int iz = finiteCoords ? MathHelper.floor_float(fz) : prev.z;

            this.focusState = new FocusState(true, pinBase, focusDim, ix, iy, iz, nextRadius, dhFlags);
            this.pendingFocusRefresh = true;
        } else if (msgType == WireProtocol.MSG_INSPECT_REQUEST) {
            int len = readLeInt(data, 1);
            if (len <= 0 || len > data.length - 5) {
                return;
            }
            try {
                JsonObject json = new JsonParser()
                        .parse(new String(data, 5, len, StandardCharsets.UTF_8))
                        .getAsJsonObject();
                if (json.has("pollBlocks") && json.get("pollBlocks").isJsonArray()) {
                    JsonArray arr = json.getAsJsonArray("pollBlocks");
                    int n = Math.min(arr.size(), 64);
                    int[][] coords = new int[n][4];
                    for (int i = 0; i < n; i++) {
                        JsonArray pt = arr.get(i).getAsJsonArray();
                        coords[i][0] = pt.get(0).getAsInt();
                        coords[i][1] = pt.get(1).getAsInt();
                        coords[i][2] = pt.get(2).getAsInt();
                        coords[i][3] = pt.size() >= 4 ? pt.get(3).getAsInt() : Integer.MIN_VALUE;
                    }
                    if (pendingPollRequests.size() < 16) {
                        pendingPollRequests.offer(coords);
                    }
                } else if (json.has("validateId")) {
                    String vid = json.get("validateId").getAsString();
                    int bx = json.get("x").getAsInt();
                    int by = json.get("y").getAsInt();
                    int bz = json.get("z").getAsInt();
                    String expected = (json.has("expectedName") && !json.get("expectedName").isJsonNull())
                            ? json.get("expectedName").getAsString()
                            : "";
                    String dimStr = (json.has("dim") && !json.get("dim").isJsonNull())
                            ? Integer.toString(json.get("dim").getAsInt())
                            : "";
                    if (pendingValidateRequests.size() < 64) {
                        pendingValidateRequests.offer(new String[] {
                            vid, Integer.toString(bx), Integer.toString(by), Integer.toString(bz), expected, dimStr
                        });
                    }
                } else if (json.has("cancel") && json.get("cancel").getAsBoolean()) {
                    pendingInspectRequests.offer(new double[0]);
                } else if (json.has("fx") && json.has("fy") && json.has("fz")) {
                    double fx = json.get("fx").getAsDouble();
                    double fy = json.get("fy").getAsDouble();
                    double fz = json.get("fz").getAsDouble();
                    if (Double.isFinite(fx) && Double.isFinite(fy) && Double.isFinite(fz)
                            && pendingInspectRequests.size() < 32) {
                        if (json.has("dim") && !json.get("dim").isJsonNull()) {
                            pendingInspectRequests.offer(new double[] { fx, fy, fz, json.get("dim").getAsInt() });
                        } else {
                            pendingInspectRequests.offer(new double[] { fx, fy, fz });
                        }
                    }
                }
            } catch (RuntimeException ignored) {
                GTNHVisionMod.LOG.warn("ServerCaptureEngine ignoring malformed 0x08 request");
            }
        }
    }

    // ==================== Subchunk Discovery, Dirty Hook & <0.55ms Snapshot Copy ====================

    private void attachWorldAccess(WorldServer world) {
        hookedWorld = world;
        worldAccessHook = new IWorldAccess() {
            @Override
            public void markBlockForUpdate(int x, int y, int z) {
                onServerBlockDirty(world, x, y, z);
            }

            @Override
            public void markBlockForRenderUpdate(int x, int y, int z) {
                onServerBlockDirty(world, x, y, z);
            }

            @Override
            public void markBlockRangeForRenderUpdate(int x0, int y0, int z0, int x1, int y1, int z1) {
                int cxa = x0 >> 4, cxb = x1 >> 4;
                int cya = Math.max(0, y0 >> 4), cyb = Math.min(15, y1 >> 4);
                int cza = z0 >> 4, czb = z1 >> 4;
                for (int cx = cxa; cx <= cxb; cx++) {
                    for (int cz = cza; cz <= czb; cz++) {
                        for (int cy = cya; cy <= cyb; cy++) {
                            markSubchunkDirty(cx, cy, cz);
                        }
                    }
                }
            }

            @Override public void playSound(String s, double x, double y, double z, float v, float p) {}
            @Override public void playSoundToNearExcept(EntityPlayer pl, String s, double x, double y, double z, float v, float p) {}
            @Override public void spawnParticle(String s, double x, double y, double z, double vx, double vy, double vz) {}
            @Override public void onEntityCreate(Entity e) {}
            @Override public void onEntityDestroy(Entity e) {}
            @Override public void playRecord(String s, int x, int y, int z) {}
            @Override public void broadcastSound(int id, int x, int y, int z, int data) {}
            @Override public void playAuxSFX(EntityPlayer p, int type, int x, int y, int z, int data) {}
            @Override public void destroyBlockPartially(int id, int x, int y, int z, int stage) {}
            @Override public void onStaticEntitiesChanged() {}
        };
        world.addWorldAccess(worldAccessHook);
    }

    private void detachWorldAccess() {
        if (hookedWorld != null && worldAccessHook != null) {
            try {
                hookedWorld.removeWorldAccess(worldAccessHook);
            } catch (Throwable ignored) {}
        }
        hookedWorld = null;
        worldAccessHook = null;
    }

    private void onServerBlockDirty(WorldServer world, int x, int y, int z) {
        if (y < 0 || y > 255 || wsServer == null || !wsServer.hasClients()) return;
        int cx = x >> 4, cy = y >> 4, cz = z >> 4;
        markSubchunkDirty(cx, cy, cz);
        int lx = x & 15, ly = y & 15, lz = z & 15;
        if (lx == 0) markSubchunkDirty(cx - 1, cy, cz);
        else if (lx == 15) markSubchunkDirty(cx + 1, cy, cz);
        if (ly == 0 && cy > 0) markSubchunkDirty(cx, cy - 1, cz);
        else if (ly == 15 && cy < 15) markSubchunkDirty(cx, cy + 1, cz);
        if (lz == 0) markSubchunkDirty(cx, cy, cz - 1);
        else if (lz == 15) markSubchunkDirty(cx, cy, cz + 1);
    }

    private void markSubchunkDirty(int cx, int cy, int cz) {
        if (cy < 0 || cy > 15) return;
        FocusState fs = this.focusState;
        int dx = cx - (lastDiscoveryAx == Integer.MIN_VALUE ? (fs.x >> 4) : (lastDiscoveryAx >> 4));
        int dz = cz - (lastDiscoveryAz == Integer.MIN_VALUE ? (fs.z >> 4) : (lastDiscoveryAz >> 4));
        int r = fs.nearRadius;
        if (dx * dx + dz * dz <= (r + 1) * (r + 1) + 2) {
            dirtyPriorityKeys.add(Long.valueOf(packSubchunkKey(cx, cy, cz)));
        }
    }

    private void resetStreamTracking() {
        pendingSnapshotCoords.clear();
        queuedSnapshotKeys.clear();
        dirtyPriorityKeys.clear();
        streamedSubchunks.clear();
        pendingInspectRequests.clear();
        pendingValidateRequests.clear();
        pendingPollRequests.clear();
        lastDiscoveryAx = Integer.MIN_VALUE;
        lastDiscoveryAz = Integer.MIN_VALUE;
        synchronized (mesherQueueLock) {
            mesherQueue.clear();
            inWorkerFlight.clear();
        }
        synchronized (emitLock) {
            emittedLayersBySubchunk.clear();
            layerFrameHashes.clear();
            layerTriCounts.clear();
            totalTriangles.set(0);
        }
    }

    private void unloadAllStreamedSubchunks(LanWebSocketServer ws, int unloadDim) {
        for (Long keyObj : streamedSubchunks) {
            long k = keyObj.longValue();
            ws.broadcast(WireProtocol.encodeMeshUnload((byte) 0, unloadDim, unpackCx(k), unpackCy(k), unpackCz(k)));
        }
    }

    private void discoverNearbySubchunks(WorldServer world, int dim, int ax, int ay, int az, int radius) {
        int pcx = ax >> 4;
        int pcy = Math.max(0, Math.min(15, ay >> 4));
        int pcz = az >> 4;
        int maxRadSq = radius * radius + 1;

        for (int dz = -radius; dz <= radius; dz++) {
            for (int dx = -radius; dx <= radius; dx++) {
                if (dx * dx + dz * dz > maxRadSq) continue;
                int cx = pcx + dx;
                int cz = pcz + dz;
                // Strictly non-generating chunk existence check (never force-generates chunks on tick thread!)
                if (!world.getChunkProvider().chunkExists(cx, cz)) continue;
                Chunk ch = world.getChunkFromChunkCoords(cx, cz);
                if (ch == null || ch.isEmpty()) continue;
                ExtendedBlockStorage[] storage = ch.getBlockStorageArray();
                if (storage == null) continue;
                for (int cy = 0; cy < Math.min(16, storage.length); cy++) {
                    ExtendedBlockStorage ebs = storage[cy];
                    if (ebs == null || ebs.isEmpty()) continue;
                    long key = packSubchunkKey(cx, cy, cz);
                    Long keyBox = Long.valueOf(key);
                    if (!streamedSubchunks.contains(keyBox) && queuedSnapshotKeys.add(keyBox)) {
                        int dy = cy - pcy;
                        long distSq = (long) dx * dx + (long) dy * dy + (long) dz * dz;
                        pendingSnapshotCoords.offer(new long[] { dim, cx, cy, cz, distSq });
                    }
                }
            }
        }
    }

    private void evictOutOfRangeSubchunks(LanWebSocketServer ws, int dim, int pcx, int pcz, int radius) {
        boolean tight = pendingRadiusShrink;
        if (tight) pendingRadiusShrink = false;
        int maxDistSq = tight ? (radius * radius + 1) : ((radius + 1) * (radius + 1) + 2);
        Iterator<Long> it = streamedSubchunks.iterator();
        while (it.hasNext()) {
            Long keyObj = it.next();
            long k = keyObj.longValue();
            int cx = unpackCx(k);
            int cy = unpackCy(k);
            int cz = unpackCz(k);
            int dx = cx - pcx;
            int dz = cz - pcz;
            if (dx * dx + dz * dz > maxDistSq) {
                it.remove();
                dirtyPriorityKeys.remove(keyObj);
                synchronized (emitLock) {
                    Set<Byte> layers = emittedLayersBySubchunk.remove(keyObj);
                    if (layers != null) {
                        for (Byte layer : layers) {
                            String cacheKey = dim + ":" + cx + ":" + cy + ":" + cz + ":" + layer.byteValue();
                            Integer oldTris = layerTriCounts.remove(cacheKey);
                            if (oldTris != null) {
                                totalTriangles.updateAndGet(cur -> Math.max(0, cur - oldTris.intValue()));
                            }
                            layerFrameHashes.remove(cacheKey);
                            ws.removeAndBroadcastSubchunk(cacheKey, null);
                        }
                    }
                }
                ws.broadcast(WireProtocol.encodeMeshUnload((byte) 0, dim, cx, cy, cz));
            }
        }
    }

    private void pumpSnapshotsToWorker(WorldServer world, int dim, int ax, int ay, int az, int radius) {
        if (dirtyPriorityKeys.isEmpty() && pendingSnapshotCoords.isEmpty()) {
            return;
        }
        synchronized (mesherQueueLock) {
            if (mesherQueue.size() >= MAX_WORKER_QUEUE) {
                return;
            }
        }

        long startNs = System.nanoTime();
        int pcx = ax >> 4;
        int pcy = Math.max(0, Math.min(15, ay >> 4));
        int pcz = az >> 4;
        int maxDistSq = (radius + 1) * (radius + 1) + 2;
        int copied = 0;
        List<SubchunkSnapshot> batch = null;

        // 1. Drain interactive / live block-delta subchunks FIRST (< 50ms latency!)
        if (!dirtyPriorityKeys.isEmpty()) {
            Iterator<Long> dit = dirtyPriorityKeys.iterator();
            while (copied < MAX_SNAPSHOTS_PER_TICK && dit.hasNext()) {
                Long keyObj = dit.next();
                dit.remove();
                if (inWorkerFlight.contains(keyObj)) {
                    continue;
                }
                long k = keyObj.longValue();
                int cx = unpackCx(k);
                int cy = unpackCy(k);
                int cz = unpackCz(k);
                int dx = cx - pcx;
                int dz = cz - pcz;
                if (dx * dx + dz * dz > maxDistSq) continue;
                SubchunkSnapshot snap = copySubchunkSnapshot(world, dim, cx, cy, cz, 0L);
                if (snap != null) {
                    if (batch == null) batch = new ArrayList<>(MAX_SNAPSHOTS_PER_TICK);
                    batch.add(snap);
                    inWorkerFlight.add(keyObj);
                    streamedSubchunks.add(keyObj);
                    copied++;
                }
                if (System.nanoTime() - startNs >= TICK_SNAPSHOT_BUDGET_NS) {
                    break;
                }
            }
        }

        // 2. Drain radially sorted discovery subchunks within remaining < 0.55 ms tick budget
        while (copied < MAX_SNAPSHOTS_PER_TICK
                && !pendingSnapshotCoords.isEmpty()
                && (System.nanoTime() - startNs) < TICK_SNAPSHOT_BUDGET_NS) {
            long[] item = pendingSnapshotCoords.poll();
            if (item == null) break;
            int cx = (int) item[1];
            int cy = (int) item[2];
            int cz = (int) item[3];
            Long keyObj = Long.valueOf(packSubchunkKey(cx, cy, cz));
            queuedSnapshotKeys.remove(keyObj);
            if (((int) item[0]) != dim || inWorkerFlight.contains(keyObj)) {
                continue;
            }
            int dx = cx - pcx;
            int dz = cz - pcz;
            if (dx * dx + dz * dz > maxDistSq) {
                continue;
            }
            int dy = cy - pcy;
            long distSq = (long) dx * dx + (long) dy * dy + (long) dz * dz;
            SubchunkSnapshot snap = copySubchunkSnapshot(world, dim, cx, cy, cz, distSq);
            if (snap != null) {
                if (batch == null) batch = new ArrayList<>(MAX_SNAPSHOTS_PER_TICK);
                batch.add(snap);
                inWorkerFlight.add(keyObj);
                streamedSubchunks.add(keyObj);
                copied++;
            }
        }

        if (batch != null && !batch.isEmpty()) {
            synchronized (mesherQueueLock) {
                for (int i = 0; i < batch.size(); i++) {
                    mesherQueue.offer(batch.get(i));
                }
                mesherQueueLock.notifyAll();
            }
        }
    }

    private SubchunkSnapshot copySubchunkSnapshot(
            WorldServer world, int dim, int cx, int cy, int cz, long radialDistSq) {
        if (!world.getChunkProvider().chunkExists(cx, cz)) {
            return null;
        }
        Chunk ch = world.getChunkFromChunkCoords(cx, cz);
        if (ch == null) return null;
        ExtendedBlockStorage[] storageArr = ch.getBlockStorageArray();
        ExtendedBlockStorage ebs = (storageArr != null && cy >= 0 && cy < storageArr.length) ? storageArr[cy] : null;
        if (ebs == null || ebs.isEmpty()) {
            // Return an empty air snapshot so previously populated subchunks emit 0-vertex clears cleanly
            return new SubchunkSnapshot(
                    dim, cx, cy, cz, radialDistSq,
                    new short[4096], null, null, null,
                    (world.provider != null && world.provider.hasNoSky) ? 0 : 15,
                    new long[92], new long[92], new long[92],
                    Collections.emptyMap(), null);
        }

        short[] blockIds = extractExtendedBlockIds(ebs);
        byte[] metaClone = cloneNibbleData(ebs.getMetadataArray());
        byte[] skyClone = cloneNibbleData(ebs.getSkylightArray());
        byte[] blkClone = cloneNibbleData(ebs.getBlocklightArray());
        int defSky = (world.provider != null && world.provider.hasNoSky) ? 0 : 15;

        long[] haloOpaque = new long[92];
        long[] haloTrans = new long[92];
        long[] haloLeaves = new long[92];
        Map<Integer, Integer> localProfiles = new HashMap<>(24);

        for (int idx = 0; idx < 4096; idx++) {
            int id = blockIds[idx] & 0xFFFF;
            if (id == 0) continue;
            int prof = resolveBlockProfileOnTickThread(id);
            Integer idKey = Integer.valueOf(id);
            if (!localProfiles.containsKey(idKey)) {
                localProfiles.put(idKey, Integer.valueOf(prof));
            }
            int lx = idx & 15;
            int lz = (idx >>> 4) & 15;
            int ly = (idx >>> 8) & 15;
            setHaloFlagsFromProfile(lx + 1, ly + 1, lz + 1, prof, haloOpaque, haloTrans, haloLeaves);
        }

        // Populate 6 boundary neighbor faces (1,536 halo cells) from already-loaded neighbor ExtendedBlockStorages
        populateNeighborHaloFaceY(ch, cy - 1, 15, 0, haloOpaque, haloTrans, haloLeaves);
        populateNeighborHaloFaceY(ch, cy + 1, 0, 17, haloOpaque, haloTrans, haloLeaves);
        populateNeighborHaloFaceX(world, cx - 1, cy, cz, 15, 0, haloOpaque, haloTrans, haloLeaves);
        populateNeighborHaloFaceX(world, cx + 1, cy, cz, 0, 17, haloOpaque, haloTrans, haloLeaves);
        populateNeighborHaloFaceZ(world, cx, cy, cz - 1, 15, 0, haloOpaque, haloTrans, haloLeaves);
        populateNeighborHaloFaceZ(world, cx, cy, cz + 1, 0, 17, haloOpaque, haloTrans, haloLeaves);

        // Extract compact TileEntity visual overrides ONLY for TileEntities inside this 16x16x16 subchunk
        List<TeVisualOverride> overrides = null;
        if (ch.chunkTileEntityMap != null && !ch.chunkTileEntityMap.isEmpty()) {
            for (Object obj : ch.chunkTileEntityMap.values()) {
                if (!(obj instanceof TileEntity)) continue;
                TileEntity te = (TileEntity) obj;
                if (te.isInvalid() || (te.yCoord >> 4) != cy) continue;
                TeVisualOverride ov = inspectTileVisualOverrideOnTick(world, te);
                if (ov != null) {
                    if (overrides == null) overrides = new ArrayList<>(16);
                    overrides.add(ov);
                }
            }
        }
        TeVisualOverride[] ovArr = (overrides != null && !overrides.isEmpty())
                ? overrides.toArray(new TeVisualOverride[0])
                : null;

        return new SubchunkSnapshot(
                dim, cx, cy, cz, radialDistSq,
                blockIds, metaClone, skyClone, blkClone, defSky,
                haloOpaque, haloTrans, haloLeaves,
                localProfiles, ovArr);
    }

    private static short[] extractExtendedBlockIds(ExtendedBlockStorage ebs) {
        if (!ebsReflectResolved) {
            ebsReflectResolved = true;
            try {
                Method m = ExtendedBlockStorage.class.getMethod("getBlock16BArray");
                if (m.getReturnType() == short[].class) {
                    ebsGet16BArrayMethod = m;
                }
            } catch (Throwable ignored) {}
        }
        Method m16 = ebsGet16BArrayMethod;
        if (m16 != null) {
            try {
                Object res = m16.invoke(ebs);
                if (res instanceof short[] && ((short[]) res).length >= 4096) {
                    return Arrays.copyOf((short[]) res, 4096);
                }
            } catch (Throwable ignored) {}
        }
        short[] out = new short[4096];
        byte[] lsb = ebs.getBlockLSBArray();
        NibbleArray msbArr = ebs.getBlockMSBArray();
        byte[] msb = (msbArr != null) ? msbArr.data : null;
        if (lsb != null) {
            int n = Math.min(4096, lsb.length);
            if (msb == null) {
                for (int i = 0; i < n; i++) {
                    out[i] = (short) (lsb[i] & 0xFF);
                }
            } else {
                for (int i = 0; i < n; i++) {
                    int hi = ((i & 1) == 0) ? (msb[i >> 1] & 0x0F) : ((msb[i >> 1] >>> 4) & 0x0F);
                    out[i] = (short) ((lsb[i] & 0xFF) | (hi << 8));
                }
            }
        }
        return out;
    }

    private static byte[] cloneNibbleData(NibbleArray nib) {
        if (nib == null || nib.data == null) return null;
        return Arrays.copyOf(nib.data, nib.data.length);
    }

    private void populateNeighborHaloFaceY(
            Chunk ch, int ncy, int srcLy, int dstHy, long[] haloOp, long[] haloTr, long[] haloLv) {
        if (ncy < 0 || ncy >= 16) return;
        ExtendedBlockStorage[] arr = ch.getBlockStorageArray();
        ExtendedBlockStorage ebs = (arr != null && ncy < arr.length) ? arr[ncy] : null;
        if (ebs == null || ebs.isEmpty()) return;
        for (int lz = 0; lz < 16; lz++) {
            for (int lx = 0; lx < 16; lx++) {
                int id = readSingleEbsBlockId(ebs, lx, srcLy, lz);
                if (id != 0) {
                    setHaloFlagsFromProfile(lx + 1, dstHy, lz + 1, resolveBlockProfileOnTickThread(id), haloOp, haloTr, haloLv);
                }
            }
        }
    }

    private void populateNeighborHaloFaceX(
            WorldServer world, int ncx, int cy, int cz, int srcLx, int dstHx, long[] haloOp, long[] haloTr, long[] haloLv) {
        if (!world.getChunkProvider().chunkExists(ncx, cz)) return;
        Chunk ch = world.getChunkFromChunkCoords(ncx, cz);
        if (ch == null) return;
        ExtendedBlockStorage[] arr = ch.getBlockStorageArray();
        ExtendedBlockStorage ebs = (arr != null && cy >= 0 && cy < arr.length) ? arr[cy] : null;
        if (ebs == null || ebs.isEmpty()) return;
        for (int ly = 0; ly < 16; ly++) {
            for (int lz = 0; lz < 16; lz++) {
                int id = readSingleEbsBlockId(ebs, srcLx, ly, lz);
                if (id != 0) {
                    setHaloFlagsFromProfile(dstHx, ly + 1, lz + 1, resolveBlockProfileOnTickThread(id), haloOp, haloTr, haloLv);
                }
            }
        }
    }

    private void populateNeighborHaloFaceZ(
            WorldServer world, int cx, int cy, int ncz, int srcLz, int dstHz, long[] haloOp, long[] haloTr, long[] haloLv) {
        if (!world.getChunkProvider().chunkExists(cx, ncz)) return;
        Chunk ch = world.getChunkFromChunkCoords(cx, ncz);
        if (ch == null) return;
        ExtendedBlockStorage[] arr = ch.getBlockStorageArray();
        ExtendedBlockStorage ebs = (arr != null && cy >= 0 && cy < arr.length) ? arr[cy] : null;
        if (ebs == null || ebs.isEmpty()) return;
        for (int ly = 0; ly < 16; ly++) {
            for (int lx = 0; lx < 16; lx++) {
                int id = readSingleEbsBlockId(ebs, lx, ly, srcLz);
                if (id != 0) {
                    setHaloFlagsFromProfile(lx + 1, ly + 1, dstHz, resolveBlockProfileOnTickThread(id), haloOp, haloTr, haloLv);
                }
            }
        }
    }

    private static int readSingleEbsBlockId(ExtendedBlockStorage ebs, int lx, int ly, int lz) {
        try {
            Block b = ebs.getBlockByExtId(lx, ly, lz);
            return b != null ? (Block.getIdFromBlock(b) & 0xFFFF) : 0;
        } catch (Throwable ignored) {
            return 0;
        }
    }

    private static void setHaloFlagsFromProfile(
            int hx, int hy, int hz, int prof, long[] haloOp, long[] haloTr, long[] haloLv) {
        if (isProfileOpaque(prof)) setHaloBit(haloOp, hx, hy, hz);
        if (isProfileTranslucent(prof)) setHaloBit(haloTr, hx, hy, hz);
        if (isProfileLeaves(prof)) setHaloBit(haloLv, hx, hy, hz);
    }

    // ==================== Packed 32-Bit Block Visual Profile ====================
    // Bits  0..3 : shapeKind (0..15)
    // Bits  4..7 : renderLayer (0..9)
    // Bits  8..13: topTile (0..63)
    // Bits 14..19: bottomTile (0..63)
    // Bits 20..25: sideTile (0..63)
    // Bit  26    : isOpaque
    // Bit  27    : isTranslucentSeam
    // Bit  28    : isLeaves

    public static int packBlockProfile(
            int shapeKind,
            byte layer,
            int topTile,
            int bottomTile,
            int sideTile,
            boolean isOpaque,
            boolean isTranslucentSeam,
            boolean isLeaves) {
        return (shapeKind & 0xF)
                | ((layer & 0xF) << 4)
                | ((topTile & 0x3F) << 8)
                | ((bottomTile & 0x3F) << 14)
                | ((sideTile & 0x3F) << 20)
                | (isOpaque ? (1 << 26) : 0)
                | (isTranslucentSeam ? (1 << 27) : 0)
                | (isLeaves ? (1 << 28) : 0);
    }

    private static int profileShape(int p) { return p & 0xF; }
    private static byte profileLayer(int p) { return (byte) ((p >>> 4) & 0xF); }
    private static int profileTopTile(int p) { return (p >>> 8) & 0x3F; }
    private static int profileBottomTile(int p) { return (p >>> 14) & 0x3F; }
    private static int profileSideTile(int p) { return (p >>> 20) & 0x3F; }
    private static boolean isProfileOpaque(int p) { return (p & (1 << 26)) != 0; }
    private static boolean isProfileTranslucent(int p) { return (p & (1 << 27)) != 0; }
    private static boolean isProfileLeaves(int p) { return (p & (1 << 28)) != 0; }

    private int resolveBlockProfileOnTickThread(int blockId) {
        int id = blockId & 0xFFFF;
        int cached = blockProfileCache[id];
        if (cached != -1) {
            return cached;
        }
        int computed = computeBlockProfileReadOnly(Block.getBlockById(id));
        blockProfileCache[id] = computed;
        return computed;
    }

    private static int computeBlockProfileReadOnly(Block b) {
        if (b == null || b.getMaterial() == Material.air) {
            return packBlockProfile(SHAPE_AIR, WireProtocol.LAYER_OPAQUE, TILE_WHITE, TILE_WHITE, TILE_WHITE, false, false, false);
        }
        Material mat = b.getMaterial();
        boolean opaque = false;
        int lightVal = 0;
        try { opaque = b.isOpaqueCube(); } catch (Throwable ignored) {}
        try { lightVal = b.getLightValue(); } catch (Throwable ignored) {}

        String unloc = "";
        try {
            String u = b.getUnlocalizedName();
            if (u != null) unloc = u.toLowerCase(Locale.US);
        } catch (Throwable ignored) {}

        String modId = "minecraft";
        String regName = unloc;
        try {
            GameRegistry.UniqueIdentifier uid = GameRegistry.findUniqueIdentifierFor(b);
            if (uid != null) {
                if (uid.modId != null) modId = uid.modId.toLowerCase(Locale.US);
                if (uid.name != null) regName = uid.name.toLowerCase(Locale.US);
            }
        } catch (Throwable ignored) {}
        String key = modId + ":" + regName + ":" + unloc;

        // Liquids (water / lava / modded fluids)
        if (mat == Material.lava || key.contains("lava")) {
            return packBlockProfile(SHAPE_LIQUID, WireProtocol.LAYER_EMISSIVE, TILE_LAVA, TILE_LAVA, TILE_LAVA, false, false, false);
        }
        if (mat == Material.water || mat.isLiquid()) {
            return packBlockProfile(SHAPE_LIQUID, WireProtocol.LAYER_TRANSLUCENT, TILE_WATER, TILE_WATER, TILE_WATER, false, true, false);
        }

        // Leaves & Crops / Plants
        if (mat == Material.leaves || key.contains("leaves")) {
            return packBlockProfile(SHAPE_CUTOUT_CUBE, WireProtocol.LAYER_CUTOUT, TILE_LEAVES, TILE_LEAVES, TILE_LEAVES, false, false, true);
        }
        if (mat == Material.plants || mat == Material.vine || key.contains("crop") || key.contains("sapling")
                || key.contains("flower") || key.contains("tallgrass") || key.contains("wheat")) {
            return packBlockProfile(SHAPE_CROP_CROSS, WireProtocol.LAYER_CUTOUT, TILE_CROP, TILE_CROP, TILE_CROP, false, false, false);
        }

        // Glass / Ice
        if (mat == Material.glass || mat == Material.ice || key.contains("glass")) {
            return packBlockProfile(SHAPE_TRANSLUCENT_CUBE, WireProtocol.LAYER_TRANSLUCENT, TILE_GLASS, TILE_GLASS, TILE_GLASS, false, true, false);
        }

        // Applied Energistics 2
        if (modId.contains("appliedenergistics") || modId.startsWith("ae2") || modId.equals("extracells")) {
            if (!opaque || key.contains("cable")) {
                return packBlockProfile(SHAPE_CONDUIT_AE2, WireProtocol.LAYER_AE2_NETWORK, TILE_AE2_CABLE, TILE_AE2_CABLE, TILE_AE2_CABLE, false, false, false);
            }
            return packBlockProfile(SHAPE_FULL_CUBE, WireProtocol.LAYER_AE2_NETWORK, TILE_AE2_CONTROLLER, TILE_AE2_CONTROLLER, TILE_AE2_CONTROLLER, true, false, false);
        }

        // GregTech casings / machines / ores / cables / pipes
        if (modId.equals("gregtech") || key.contains("gt.block")) {
            if (key.contains("ore")) {
                return packBlockProfile(SHAPE_FULL_CUBE, WireProtocol.LAYER_OPAQUE, TILE_ORE_IRON, TILE_ORE_IRON, TILE_ORE_IRON, opaque, false, false);
            }
            if (!opaque && (key.contains("pipe") || key.contains("conduit"))) {
                return packBlockProfile(SHAPE_CONDUIT_PIPE, WireProtocol.LAYER_GT_PIPE, TILE_GT_PIPE, TILE_GT_PIPE, TILE_GT_PIPE, false, false, false);
            }
            if (!opaque && (key.contains("cable") || key.contains("wire"))) {
                return packBlockProfile(SHAPE_CONDUIT_EU, WireProtocol.LAYER_EU_POWER, TILE_EU_CABLE, TILE_EU_CABLE, TILE_EU_CABLE, false, false, false);
            }
            byte gtLayer = key.contains("machines") || key.contains("blockcasings5")
                    ? WireProtocol.LAYER_EU_POWER
                    : WireProtocol.LAYER_OPAQUE;
            return packBlockProfile(SHAPE_FULL_CUBE, gtLayer, TILE_GT_CASING, TILE_GT_CASING, TILE_GT_CASING, opaque, false, false);
        }

        // Conduits / Pipes from EnderIO, BuildCraft, Thermal, ExtraUtilities
        if (!opaque && (key.contains("conduit") || key.contains("pipe") || key.contains("duct"))) {
            return packBlockProfile(SHAPE_CONDUIT_PIPE, WireProtocol.LAYER_GT_PIPE, TILE_GT_PIPE, TILE_GT_PIPE, TILE_GT_PIPE, false, false, false);
        }

        // Storage Drawers & Chests
        if (key.contains("storagedrawers") || key.contains("drawer")) {
            return packBlockProfile(SHAPE_FULL_CUBE, WireProtocol.LAYER_OPAQUE, TILE_WOOD_PLANKS, TILE_WOOD_PLANKS, TILE_DRAWER_FRONT, opaque, false, false);
        }
        if (key.contains("chest")) {
            return packBlockProfile(SHAPE_CHEST, WireProtocol.LAYER_OPAQUE, TILE_CHEST_TOP, TILE_CHEST_TOP, TILE_CHEST_FRONT, false, false, false);
        }

        // Emissive lamps / torches / glowstone
        if (lightVal >= 12 || key.contains("glowstone") || key.contains("torch") || key.contains("lamp")) {
            int shape = opaque ? SHAPE_FULL_CUBE : SHAPE_CUTOUT_CUBE;
            return packBlockProfile(shape, WireProtocol.LAYER_EMISSIVE, TILE_TORCH_GLOW, TILE_TORCH_GLOW, TILE_TORCH_GLOW, opaque, false, false);
        }

        // Slabs
        if (!opaque && key.contains("slab")) {
            return packBlockProfile(SHAPE_SLAB_HALF, WireProtocol.LAYER_OPAQUE, TILE_STONE, TILE_STONE, TILE_STONE, false, false, false);
        }

        // Standard terrain & building blocks
        int top = TILE_STONE, bot = TILE_STONE, side = TILE_STONE;
        if (key.contains("grass")) {
            top = TILE_GRASS_TOP; bot = TILE_DIRT; side = TILE_GRASS_SIDE;
        } else if (key.contains("dirt") || key.contains("farmland") || mat == Material.ground) {
            top = bot = side = TILE_DIRT;
        } else if (key.contains("cobble")) {
            top = bot = side = TILE_COBBLESTONE;
        } else if (key.contains("sand")) {
            top = bot = side = TILE_SAND;
        } else if (key.contains("gravel")) {
            top = bot = side = TILE_GRAVEL;
        } else if (key.contains("log") || key.contains("wood") && !key.contains("plank")) {
            top = bot = TILE_WOOD_LOG_TOP; side = TILE_WOOD_LOG_SIDE;
        } else if (mat == Material.wood || key.contains("plank")) {
            top = bot = side = TILE_WOOD_PLANKS;
        } else if (key.contains("brick")) {
            top = bot = side = TILE_BRICKS;
        } else if (key.contains("netherrack") || key.contains("nether")) {
            top = bot = side = TILE_NETHERRACK;
        } else if (key.contains("white_stone") || key.contains("end_stone") || key.contains("endstone")) {
            top = bot = side = TILE_END_STONE;
        } else if (key.contains("ore")) {
            if (key.contains("coal")) top = bot = side = TILE_ORE_COAL;
            else if (key.contains("gold")) top = bot = side = TILE_ORE_GOLD;
            else if (key.contains("diamond")) top = bot = side = TILE_ORE_DIAMOND;
            else if (key.contains("redstone")) top = bot = side = TILE_ORE_REDSTONE;
            else if (key.contains("copper")) top = bot = side = TILE_ORE_COPPER;
            else top = bot = side = TILE_ORE_IRON;
        } else if (mat == Material.iron || key.contains("steel") || key.contains("metal")) {
            top = bot = side = TILE_METAL_BLOCK;
        }

        byte layer = opaque ? WireProtocol.LAYER_OPAQUE : WireProtocol.LAYER_CUTOUT;
        int shape = opaque ? SHAPE_FULL_CUBE : SHAPE_CUTOUT_CUBE;
        return packBlockProfile(shape, layer, top, bot, side, opaque, false, false);
    }

    private TeVisualOverride inspectTileVisualOverrideOnTick(WorldServer world, TileEntity te) {
        Class<?> cls = te.getClass();
        String clsName = cls.getName();
        int lx = te.xCoord & 15;
        int ly = te.yCoord & 15;
        int lz = te.zCoord & 15;
        int localIdx = (ly << 8) | (lz << 4) | lx;

        // 1. GregTech Pipes, Wires & Frames (BaseMetaPipeEntity)
        if (clsName.contains("BaseMetaPipeEntity")) {
            int mid = readGtMetaTileId(te);
            if (mid >= 4096 && mid <= 5095) {
                return new TeVisualOverride(localIdx, SHAPE_CUTOUT_CUBE, WireProtocol.LAYER_CUTOUT, 3, false, 0, 0xD8E0E8);
            }
            boolean isCable = (mid >= 1200 && mid <= 2999)
                    || (mid >= 11400 && mid <= 11999)
                    || (mid >= 15300 && mid <= 15499);
            int connMask = readGtPipeConnectionsMask(te);
            return new TeVisualOverride(
                    localIdx,
                    isCable ? SHAPE_CONDUIT_EU : SHAPE_CONDUIT_PIPE,
                    isCable ? WireProtocol.LAYER_EU_POWER : WireProtocol.LAYER_GT_PIPE,
                    3,
                    false,
                    connMask,
                    0xFFFFFF);
        }

        // 2. GregTech Machines & Multiblock Controllers (BaseMetaTileEntity)
        if (clsName.contains("BaseMetaTileEntity")) {
            boolean active = invokeCachedBool(IS_ACTIVE_CACHE, te, "isActive", false);
            int front = readGtFrontFacing(te);
            return new TeVisualOverride(
                    localIdx,
                    SHAPE_FULL_CUBE,
                    WireProtocol.LAYER_EU_POWER,
                    front,
                    active,
                    0,
                    0xFFFFFF);
        }

        // 3. Applied Energistics 2 Cable Bus
        if (clsName.contains("TileCableBus")) {
            int connMask = computeNeighborTileConnMask(world, te.xCoord, te.yCoord, te.zCoord, "appeng");
            return new TeVisualOverride(
                    localIdx,
                    SHAPE_CONDUIT_AE2,
                    WireProtocol.LAYER_AE2_NETWORK,
                    3,
                    false,
                    connMask,
                    0xFFFFFF);
        }

        // 4. CropsNH / IC2 Crop Sticks
        if (clsName.contains("CropStick") || clsName.contains("TileEntityCrop")) {
            return new TeVisualOverride(localIdx, SHAPE_CROP_CROSS, WireProtocol.LAYER_CUTOUT, 3, false, 0, 0xFFFFFF);
        }

        // 5. Chests
        if (clsName.toLowerCase(Locale.US).contains("chest") && !clsName.contains("DigitalChest")) {
            int meta = 3;
            try { meta = world.getBlockMetadata(te.xCoord, te.yCoord, te.zCoord); } catch (Throwable ignored) {}
            int front = (meta >= 2 && meta <= 5) ? meta : 3;
            return new TeVisualOverride(localIdx, SHAPE_CHEST, WireProtocol.LAYER_OPAQUE, front, false, 0, 0xFFFFFF);
        }

        return null;
    }

    private static int readGtMetaTileId(TileEntity te) {
        Method m = findNoArgMethodCached(META_ID_CACHE, te.getClass(), "getMetaTileID");
        if (m != null) {
            try {
                Object r = m.invoke(te);
                if (r instanceof Number) return ((Number) r).intValue();
            } catch (Throwable ignored) {}
        }
        return 0;
    }

    private static int readGtFrontFacing(TileEntity te) {
        Method m = findNoArgMethodCached(FRONT_FACING_CACHE, te.getClass(), "getFrontFacing");
        if (m != null) {
            try {
                Object r = m.invoke(te);
                if (r instanceof Number) {
                    int f = ((Number) r).intValue();
                    return (f >= 0 && f <= 5) ? f : 3;
                }
                if (r instanceof ForgeDirection) {
                    int ord = ((ForgeDirection) r).ordinal();
                    return (ord >= 0 && ord <= 5) ? ord : 3;
                }
            } catch (Throwable ignored) {}
        }
        return 3;
    }

    private static int readGtPipeConnectionsMask(TileEntity te) {
        Field f = PIPE_CONNECTIONS_FIELD_CACHE.computeIfAbsent(te.getClass(), cls -> findFieldHierarchy(cls, "mConnections"));
        if (f != null) {
            try {
                return f.getByte(te) & 0x3F;
            } catch (Throwable ignored) {
                try {
                    Object v = f.get(te);
                    if (v instanceof Number) return ((Number) v).intValue() & 0x3F;
                } catch (Throwable ignored2) {}
            }
        }
        Method m = PIPE_CONNECTED_SIDE_CACHE.computeIfAbsent(te.getClass(), cls -> {
            try {
                Method cm = cls.getMethod("isConnectedAtSide", byte.class);
                cm.setAccessible(true);
                return cm;
            } catch (Throwable ignored) {
                try {
                    Method cm = cls.getMethod("isConnectedAtSide", ForgeDirection.class);
                    cm.setAccessible(true);
                    return cm;
                } catch (Throwable ignored2) {
                    return null;
                }
            }
        });
        if (m != null) {
            int mask = 0;
            boolean usesDir = m.getParameterTypes()[0] == ForgeDirection.class;
            for (int s = 0; s < 6; s++) {
                try {
                    Object arg = usesDir ? ForgeDirection.getOrientation(s) : Byte.valueOf((byte) s);
                    if (Boolean.TRUE.equals(m.invoke(te, arg))) {
                        mask |= (1 << s);
                    }
                } catch (Throwable ignored) {}
            }
            return mask;
        }
        return 0;
    }

    private static int computeNeighborTileConnMask(WorldServer world, int wx, int wy, int wz, String pkgToken) {
        int mask = 0;
        for (int s = 0; s < 6; s++) {
            ForgeDirection d = ForgeDirection.getOrientation(s);
            int nx = wx + d.offsetX, ny = wy + d.offsetY, nz = wz + d.offsetZ;
            if (ny < 0 || ny > 255 || !world.getChunkProvider().chunkExists(nx >> 4, nz >> 4)) continue;
            try {
                TileEntity nte = world.getTileEntity(nx, ny, nz);
                if (nte != null && (nte.getClass().getName().contains(pkgToken) || nte instanceof IInventory)) {
                    mask |= (1 << s);
                }
            } catch (Throwable ignored) {}
        }
        return mask;
    }

    // ==================== Off-Tick Background Worker & Pure Vertex36 Mesher ====================

    private void mesherWorkerLoop() {
        while (running.get()) {
            SubchunkSnapshot snap;
            synchronized (mesherQueueLock) {
                while (running.get() && mesherQueue.isEmpty()) {
                    try {
                        mesherQueueLock.wait(500L);
                    } catch (InterruptedException ie) {
                        if (!running.get()) return;
                    }
                }
                if (!running.get()) return;
                snap = mesherQueue.poll();
            }
            if (snap == null) continue;

            Long subKey = Long.valueOf(packSubchunkKey(snap.cx, snap.cy, snap.cz));
            try {
                LanWebSocketServer ws = this.wsServer;
                if (ws == null || snap.dim != activeStreamDim) {
                    continue;
                }
                Map<Byte, LayerMeshData> compiled = meshSnapshot(snap);
                commitCompiledSubchunk(ws, snap, subKey, compiled);
            } catch (Throwable t) {
                GTNHVisionMod.LOG.warn("ServerCaptureEngine off-tick mesher error at ({},{},{}): {}",
                        snap.cx, snap.cy, snap.cz, t.toString());
            } finally {
                inWorkerFlight.remove(subKey);
            }
        }
    }

    private void commitCompiledSubchunk(
            LanWebSocketServer ws,
            SubchunkSnapshot snap,
            Long subKey,
            Map<Byte, LayerMeshData> compiled) {
        synchronized (emitLock) {
            if (snap.dim != activeStreamDim || !streamedSubchunks.contains(subKey)) {
                return;
            }
            Set<Byte> prevLayers = emittedLayersBySubchunk.getOrDefault(subKey, Collections.emptySet());
            Set<Byte> nextLayers = new HashSet<>(compiled.size());

            for (Map.Entry<Byte, LayerMeshData> entry : compiled.entrySet()) {
                byte layer = entry.getKey().byteValue();
                LayerMeshData mesh = entry.getValue();
                if (mesh.indexCount <= 0) continue;
                nextLayers.add(Byte.valueOf(layer));

                byte[] frame = WireProtocol.encodeNearSubchunkMesh(
                        snap.dim,
                        snap.cx,
                        snap.cy,
                        snap.cz,
                        layer,
                        mesh.vertices,
                        mesh.colors,
                        mesh.vertexCount,
                        mesh.indices,
                        mesh.indexCount);
                String cacheKey = snap.dim + ":" + snap.cx + ":" + snap.cy + ":" + snap.cz + ":" + layer;
                int hash = fnv1aHash(frame);
                Integer prevHash = layerFrameHashes.put(cacheKey, Integer.valueOf(hash));
                if (prevHash == null || prevHash.intValue() != hash) {
                    ws.putAndBroadcastSubchunk(cacheKey, frame);
                }
                int tris = mesh.indexCount / 3;
                Integer oldTris = layerTriCounts.put(cacheKey, Integer.valueOf(tris));
                int delta = tris - (oldTris != null ? oldTris.intValue() : 0);
                if (delta != 0) {
                    totalTriangles.updateAndGet(cur -> Math.max(0, cur + delta));
                }
            }

            // Emit 0-vertex clear frames for emptied layers so broken blocks never leave ghosts
            for (Byte oldLayerObj : prevLayers) {
                if (!nextLayers.contains(oldLayerObj)) {
                    byte oldLayer = oldLayerObj.byteValue();
                    String cacheKey = snap.dim + ":" + snap.cx + ":" + snap.cy + ":" + snap.cz + ":" + oldLayer;
                    Integer oldTris = layerTriCounts.remove(cacheKey);
                    if (oldTris != null) {
                        totalTriangles.updateAndGet(cur -> Math.max(0, cur - oldTris.intValue()));
                    }
                    layerFrameHashes.remove(cacheKey);
                    byte[] clearFrame = WireProtocol.encodeNearSubchunkMesh(
                            snap.dim, snap.cx, snap.cy, snap.cz, oldLayer,
                            new float[0], new int[0], 0, new int[0], 0);
                    ws.removeAndBroadcastSubchunk(cacheKey, clearFrame);
                }
            }
            emittedLayersBySubchunk.put(subKey, nextLayers);
        }
    }

    /**
     * Pure, deterministic off-tick {@code Vertex36} subchunk mesher (zero {@code WorldServer} / OpenGL access).
     * Performs 6-face neighbor opacity/seam culling, 4-corner smooth Ambient Occlusion + warm torchlight shading,
     * thin 3D core+arm conduit generation for EU cables / GT pipes / AE2 networks, and active GT machine overlays.
     */
    public static Map<Byte, LayerMeshData> meshSnapshot(SubchunkSnapshot snap) {
        if (snap == null || snap.blockIds == null || snap.blockIds.length < 4096) {
            return Collections.emptyMap();
        }
        TeVisualOverride[] ovByVoxel = null;
        if (snap.teOverrides != null && snap.teOverrides.length > 0) {
            ovByVoxel = new TeVisualOverride[4096];
            for (TeVisualOverride ov : snap.teOverrides) {
                if (ov != null && ov.localIndex >= 0 && ov.localIndex < 4096) {
                    ovByVoxel[ov.localIndex] = ov;
                }
            }
        }

        Map<Byte, ServerMeshBuilder> builders = new HashMap<>(6);
        int defaultProfile = packBlockProfile(
                SHAPE_FULL_CUBE, WireProtocol.LAYER_OPAQUE, TILE_STONE, TILE_STONE, TILE_STONE, true, false, false);

        for (int ly = 0; ly < 16; ly++) {
            for (int lz = 0; lz < 16; lz++) {
                for (int lx = 0; lx < 16; lx++) {
                    int idx = (ly << 8) | (lz << 4) | lx;
                    int id = snap.blockIds[idx] & 0xFFFF;
                    if (id == 0) continue;

                    Integer mappedProf = snap.profileByBlockId.get(Integer.valueOf(id));
                    int prof = (mappedProf != null) ? mappedProf.intValue() : defaultProfile;
                    TeVisualOverride ov = (ovByVoxel != null) ? ovByVoxel[idx] : null;

                    int shape = (ov != null) ? ov.shapeKind : profileShape(prof);
                    if (shape == SHAPE_AIR) continue;

                    byte layer = (ov != null) ? ov.layer : profileLayer(prof);
                    int hx = lx + 1, hy = ly + 1, hz = lz + 1;

                    // Fast 6-neighbor solid occlusion skip for opaque cubes without active emissive machine front
                    if (shape == SHAPE_FULL_CUBE
                            && (ov == null || !ov.active)
                            && getHaloBit(snap.haloOpaqueBits, hx + 1, hy, hz)
                            && getHaloBit(snap.haloOpaqueBits, hx - 1, hy, hz)
                            && getHaloBit(snap.haloOpaqueBits, hx, hy + 1, hz)
                            && getHaloBit(snap.haloOpaqueBits, hx, hy - 1, hz)
                            && getHaloBit(snap.haloOpaqueBits, hx, hy, hz + 1)
                            && getHaloBit(snap.haloOpaqueBits, hx, hy, hz - 1)) {
                        continue;
                    }

                    ServerMeshBuilder mb = builders.computeIfAbsent(Byte.valueOf(layer), k -> new ServerMeshBuilder());
                    boolean isEmissive = (layer == WireProtocol.LAYER_EMISSIVE);
                    int skyL = readNibble(snap.skyNibbles, idx, snap.defaultSkyLight);
                    int blkL = readNibble(snap.blockNibbles, idx, 0);

                    if (shape == SHAPE_CONDUIT_EU || shape == SHAPE_CONDUIT_PIPE || shape == SHAPE_CONDUIT_AE2) {
                        int tile = shape == SHAPE_CONDUIT_EU ? TILE_EU_CABLE
                                : (shape == SHAPE_CONDUIT_AE2 ? TILE_AE2_CABLE : TILE_GT_PIPE);
                        int mask = (ov != null && ov.connectionMask != 0)
                                ? ov.connectionMask
                                : inferLocalConduitMask(snap, ovByVoxel, lx, ly, lz, shape);
                        float radius = (shape == SHAPE_CONDUIT_AE2) ? 0.16f : 0.19f;
                        emitConduitGeometry(mb, lx, ly, lz, radius, mask, tile, skyL, blkL);
                    } else if (shape == SHAPE_CHEST) {
                        int front = (ov != null) ? ov.frontSide : 3;
                        emitBoxWithFaces(
                                mb,
                                lx + 0.0625f, ly, lz + 0.0625f,
                                lx + 0.9375f, ly + 0.875f, lz + 0.9375f,
                                TILE_CHEST_TOP, TILE_CHEST_TOP, TILE_CHEST_SIDE, TILE_CHEST_FRONT,
                                front, skyL, blkL, false);
                    } else if (shape == SHAPE_CROP_CROSS) {
                        int meta = readNibble(snap.metaNibbles, idx, 7);
                        float h = 0.35f + 0.60f * Math.min(1.0f, (meta & 0x7) / 7.0f);
                        emitCrossedPlantQuads(mb, lx, ly, lz, h, TILE_CROP, skyL, blkL);
                    } else if (shape == SHAPE_SLAB_HALF) {
                        int meta = readNibble(snap.metaNibbles, idx, 0);
                        boolean upper = (meta & 0x8) != 0;
                        float y0 = upper ? (ly + 0.5f) : ly;
                        float y1 = upper ? (ly + 1.0f) : (ly + 0.5f);
                        emitBoxWithFaces(
                                mb, lx, y0, lz, lx + 1.0f, y1, lz + 1.0f,
                                profileTopTile(prof), profileBottomTile(prof), profileSideTile(prof), profileSideTile(prof),
                                -1, skyL, blkL, isEmissive);
                    } else {
                        emitCulledCubeFaces(
                                snap, builders, mb, prof, ov,
                                lx, ly, lz, hx, hy, hz,
                                shape, isEmissive, skyL, blkL);
                    }
                }
            }
        }

        if (builders.isEmpty()) {
            return Collections.emptyMap();
        }
        Map<Byte, LayerMeshData> out = new HashMap<>(builders.size());
        for (Map.Entry<Byte, ServerMeshBuilder> e : builders.entrySet()) {
            ServerMeshBuilder b = e.getValue();
            if (b.indexCount > 0) {
                out.put(e.getKey(), b.build(e.getKey().byteValue()));
            }
        }
        return out;
    }

    private static void emitCulledCubeFaces(
            SubchunkSnapshot snap,
            Map<Byte, ServerMeshBuilder> allBuilders,
            ServerMeshBuilder mb,
            int prof,
            TeVisualOverride ov,
            int lx, int ly, int lz,
            int hx, int hy, int hz,
            int shape,
            boolean isEmissive,
            int baseSkyL,
            int baseBlkL) {
        int topTile = (ov != null && ov.layer == WireProtocol.LAYER_EU_POWER) ? TILE_GT_CASING : profileTopTile(prof);
        int botTile = (ov != null && ov.layer == WireProtocol.LAYER_EU_POWER) ? TILE_GT_CASING : profileBottomTile(prof);
        int sideTile = (ov != null && ov.layer == WireProtocol.LAYER_EU_POWER) ? TILE_GT_CASING : profileSideTile(prof);
        int frontSide = (ov != null) ? ov.frontSide : -1;
        int frontTile = (ov != null)
                ? (ov.active ? TILE_GT_MACHINE_ACTIVE : TILE_GT_MACHINE_IDLE)
                : sideTile;
        boolean isTranslucent = (shape == SHAPE_TRANSLUCENT_CUBE || shape == SHAPE_LIQUID);
        boolean isLeaves = isProfileLeaves(prof);
        float topY = (shape == SHAPE_LIQUID && !getHaloBit(snap.haloTranslucentBits, hx, hy + 1, hz))
                ? (ly + 0.88f)
                : (ly + 1.0f);

        // 6 faces: 0=-Y, 1=+Y, 2=-Z, 3=+Z, 4=-X, 5=+X
        for (int face = 0; face < 6; face++) {
            int nhx = hx + FACE_DX[face];
            int nhy = hy + FACE_DY[face];
            int nhz = hz + FACE_DZ[face];

            if (getHaloBit(snap.haloOpaqueBits, nhx, nhy, nhz)) {
                continue;
            }
            if (isTranslucent && getHaloBit(snap.haloTranslucentBits, nhx, nhy, nhz)) {
                continue;
            }
            if (isLeaves && getHaloBit(snap.haloLeavesBits, nhx, nhy, nhz)) {
                continue;
            }

            int tile = (face == 1) ? topTile : (face == 0 ? botTile : (face == frontSide ? frontTile : sideTile));
            int nSky = sampleNeighborLight(snap.skyNibbles, lx + FACE_DX[face], ly + FACE_DY[face], lz + FACE_DZ[face], baseSkyL, snap.defaultSkyLight);
            int nBlk = sampleNeighborLight(snap.blockNibbles, lx + FACE_DX[face], ly + FACE_DY[face], lz + FACE_DZ[face], baseBlkL, 0);

            int[] cornerColors = computeFaceAoColors(snap.haloOpaqueBits, hx, hy, hz, face, nSky, nBlk, isEmissive);
            emitSingleBlockFace(mb, face, lx, ly, lz, topY, tile, cornerColors, 0.0f);

            // Subtle emissive highlight overlay on active GT machines (EBFs, AssLines, Fusion, Singleblocks!)
            if (ov != null && ov.active && face == frontSide) {
                ServerMeshBuilder emMb = allBuilders.computeIfAbsent(
                        Byte.valueOf(WireProtocol.LAYER_EMISSIVE), k -> new ServerMeshBuilder());
                int glow = 0xFFFFFFFF;
                int[] glowCols = new int[] { glow, glow, glow, glow };
                emitSingleBlockFace(emMb, face, lx, ly, lz, topY, TILE_GT_MACHINE_ACTIVE, glowCols, 0.002f);
            }
        }
    }

    private static final int[] FACE_DX = { 0, 0, 0, 0, -1, 1 };
    private static final int[] FACE_DY = { -1, 1, 0, 0, 0, 0 };
    private static final int[] FACE_DZ = { 0, 0, -1, 1, 0, 0 };
    private static final float[] FACE_DIR_SHADE = { 0.54f, 1.00f, 0.82f, 0.82f, 0.66f, 0.66f };
    private static final float[] AO_CURVE = { 0.52f, 0.68f, 0.84f, 1.00f };

    private static int[] computeFaceAoColors(
            long[] haloOp, int hx, int hy, int hz, int face, int skyL, int blkL, boolean isEmissive) {
        if (isEmissive) {
            return new int[] { 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF };
        }
        int nx = hx + FACE_DX[face];
        int ny = hy + FACE_DY[face];
        int nz = hz + FACE_DZ[face];
        float dirShade = FACE_DIR_SHADE[face];

        // 4 corners matching emitSingleBlockFace vertex winding (v0, v1, v2, v3)
        int[] aoLevels = new int[4];
        switch (face) {
            case 1: // +Y: (x0,z1), (x1,z1), (x1,z0), (x0,z0)
                aoLevels[0] = vertexAo(haloOp, nx, ny, nz, -1, 0, 0, 0, 0, 1);
                aoLevels[1] = vertexAo(haloOp, nx, ny, nz, 1, 0, 0, 0, 0, 1);
                aoLevels[2] = vertexAo(haloOp, nx, ny, nz, 1, 0, 0, 0, 0, -1);
                aoLevels[3] = vertexAo(haloOp, nx, ny, nz, -1, 0, 0, 0, 0, -1);
                break;
            case 0: // -Y: (x0,z0), (x1,z0), (x1,z1), (x0,z1)
                aoLevels[0] = vertexAo(haloOp, nx, ny, nz, -1, 0, 0, 0, 0, -1);
                aoLevels[1] = vertexAo(haloOp, nx, ny, nz, 1, 0, 0, 0, 0, -1);
                aoLevels[2] = vertexAo(haloOp, nx, ny, nz, 1, 0, 0, 0, 0, 1);
                aoLevels[3] = vertexAo(haloOp, nx, ny, nz, -1, 0, 0, 0, 0, 1);
                break;
            case 3: // +Z: (x0,y0), (x1,y0), (x1,y1), (x0,y1)
                aoLevels[0] = vertexAo(haloOp, nx, ny, nz, -1, 0, 0, 0, -1, 0);
                aoLevels[1] = vertexAo(haloOp, nx, ny, nz, 1, 0, 0, 0, -1, 0);
                aoLevels[2] = vertexAo(haloOp, nx, ny, nz, 1, 0, 0, 0, 1, 0);
                aoLevels[3] = vertexAo(haloOp, nx, ny, nz, -1, 0, 0, 0, 1, 0);
                break;
            case 2: // -Z: (x1,y0), (x0,y0), (x0,y1), (x1,y1)
                aoLevels[0] = vertexAo(haloOp, nx, ny, nz, 1, 0, 0, 0, -1, 0);
                aoLevels[1] = vertexAo(haloOp, nx, ny, nz, -1, 0, 0, 0, -1, 0);
                aoLevels[2] = vertexAo(haloOp, nx, ny, nz, -1, 0, 0, 0, 1, 0);
                aoLevels[3] = vertexAo(haloOp, nx, ny, nz, 1, 0, 0, 0, 1, 0);
                break;
            case 5: // +X: (z1,y0), (z0,y0), (z0,y1), (z1,y1)
                aoLevels[0] = vertexAo(haloOp, nx, ny, nz, 0, 0, 1, 0, -1, 0);
                aoLevels[1] = vertexAo(haloOp, nx, ny, nz, 0, 0, -1, 0, -1, 0);
                aoLevels[2] = vertexAo(haloOp, nx, ny, nz, 0, 0, -1, 0, 1, 0);
                aoLevels[3] = vertexAo(haloOp, nx, ny, nz, 0, 0, 1, 0, 1, 0);
                break;
            default: // -X: (z0,y0), (z1,y0), (z1,y1), (z0,y1)
                aoLevels[0] = vertexAo(haloOp, nx, ny, nz, 0, 0, -1, 0, -1, 0);
                aoLevels[1] = vertexAo(haloOp, nx, ny, nz, 0, 0, 1, 0, -1, 0);
                aoLevels[2] = vertexAo(haloOp, nx, ny, nz, 0, 0, 1, 0, 1, 0);
                aoLevels[3] = vertexAo(haloOp, nx, ny, nz, 0, 0, -1, 0, 1, 0);
                break;
        }

        int[] out = new int[4];
        for (int i = 0; i < 4; i++) {
            out[i] = bakeLitVertexColor(dirShade * AO_CURVE[aoLevels[i]], skyL, blkL);
        }
        return out;
    }

    private static int vertexAo(
            long[] haloOp, int nx, int ny, int nz,
            int s1x, int s1y, int s1z,
            int s2x, int s2y, int s2z) {
        boolean side1 = getHaloBit(haloOp, nx + s1x, ny + s1y, nz + s1z);
        boolean side2 = getHaloBit(haloOp, nx + s2x, ny + s2y, nz + s2z);
        if (side1 && side2) {
            return 0;
        }
        boolean corner = getHaloBit(haloOp, nx + s1x + s2x, ny + s1y + s2y, nz + s1z + s2z);
        return 3 - (side1 ? 1 : 0) - (side2 ? 1 : 0) - (corner ? 1 : 0);
    }

    private static int bakeLitVertexColor(float shade, int skyL, int blkL) {
        int effL = Math.max(skyL, blkL);
        float t = Math.max(0.0f, Math.min(1.0f, effL / 15.0f));
        float lightMul = 0.54f + 0.46f * (t * (0.70f + 0.30f * t));
        float lr = lightMul, lg = lightMul, lb = lightMul;
        if (blkL > skyL && blkL >= 6) {
            float warm = (blkL - skyL) / 15.0f;
            lr = Math.min(1.0f, lightMul * (1.0f + 0.04f * warm));
            lg = lightMul * (1.0f - 0.01f * warm);
            lb = lightMul * (1.0f - 0.08f * warm);
        }
        float r = Math.max(0.30f, Math.min(1.0f, shade * lr));
        float g = Math.max(0.30f, Math.min(1.0f, shade * lg));
        float b = Math.max(0.30f, Math.min(1.0f, shade * lb));
        int ri = Math.min(255, Math.round(r * 255.0f));
        int gi = Math.min(255, Math.round(g * 255.0f));
        int bi = Math.min(255, Math.round(b * 255.0f));
        return 0xFF000000 | (bi << 16) | (gi << 8) | ri;
    }

    private static void emitSingleBlockFace(
            ServerMeshBuilder mb, int face, int lx, int ly, int lz, float topY, int tileId, int[] c, float outBias) {
        float u0 = tileMinU(tileId);
        float u1 = tileMaxU(tileId);
        float vTop = tileGlTopV(tileId);
        float vBot = tileGlBotV(tileId);
        float x0 = lx, x1 = lx + 1.0f;
        float y0 = ly, y1 = topY;
        float z0 = lz, z1 = lz + 1.0f;

        switch (face) {
            case 1: // +Y
                mb.addQuad(
                        x0, y1 + outBias, z1, u0, vBot, c[0],
                        x1, y1 + outBias, z1, u1, vBot, c[1],
                        x1, y1 + outBias, z0, u1, vTop, c[2],
                        x0, y1 + outBias, z0, u0, vTop, c[3],
                        0, 1, 0);
                break;
            case 0: // -Y
                mb.addQuad(
                        x0, y0 - outBias, z0, u0, vBot, c[0],
                        x1, y0 - outBias, z0, u1, vBot, c[1],
                        x1, y0 - outBias, z1, u1, vTop, c[2],
                        x0, y0 - outBias, z1, u0, vTop, c[3],
                        0, -1, 0);
                break;
            case 3: // +Z
                mb.addQuad(
                        x0, y0, z1 + outBias, u0, vBot, c[0],
                        x1, y0, z1 + outBias, u1, vBot, c[1],
                        x1, y1, z1 + outBias, u1, vTop, c[2],
                        x0, y1, z1 + outBias, u0, vTop, c[3],
                        0, 0, 1);
                break;
            case 2: // -Z
                mb.addQuad(
                        x1, y0, z0 - outBias, u0, vBot, c[0],
                        x0, y0, z0 - outBias, u1, vBot, c[1],
                        x0, y1, z0 - outBias, u1, vTop, c[2],
                        x1, y1, z0 - outBias, u0, vTop, c[3],
                        0, 0, -1);
                break;
            case 5: // +X
                mb.addQuad(
                        x1 + outBias, y0, z1, u0, vBot, c[0],
                        x1 + outBias, y0, z0, u1, vBot, c[1],
                        x1 + outBias, y1, z0, u1, vTop, c[2],
                        x1 + outBias, y1, z1, u0, vTop, c[3],
                        1, 0, 0);
                break;
            default: // -X
                mb.addQuad(
                        x0 - outBias, y0, z0, u0, vBot, c[0],
                        x0 - outBias, y0, z1, u1, vBot, c[1],
                        x0 - outBias, y1, z1, u1, vTop, c[2],
                        x0 - outBias, y1, z0, u0, vTop, c[3],
                        -1, 0, 0);
                break;
        }
    }

    private static int inferLocalConduitMask(
            SubchunkSnapshot snap, TeVisualOverride[] ovByVoxel, int lx, int ly, int lz, int conduitShape) {
        int mask = 0;
        for (int s = 0; s < 6; s++) {
            int nx = lx + FACE_DX[s], ny = ly + FACE_DY[s], nz = lz + FACE_DZ[s];
            if (nx < 0 || nx >= 16 || ny < 0 || ny >= 16 || nz < 0 || nz >= 16) continue;
            int nIdx = (ny << 8) | (nz << 4) | nx;
            int nid = snap.blockIds[nIdx] & 0xFFFF;
            if (nid == 0) continue;
            TeVisualOverride nov = (ovByVoxel != null) ? ovByVoxel[nIdx] : null;
            if (nov != null) {
                if (nov.shapeKind == conduitShape
                        || (conduitShape == SHAPE_CONDUIT_EU && nov.layer == WireProtocol.LAYER_EU_POWER)
                        || (conduitShape == SHAPE_CONDUIT_AE2 && nov.layer == WireProtocol.LAYER_AE2_NETWORK)
                        || (conduitShape == SHAPE_CONDUIT_PIPE && nov.shapeKind == SHAPE_FULL_CUBE)) {
                    mask |= (1 << s);
                    continue;
                }
            }
            Integer np = snap.profileByBlockId.get(Integer.valueOf(nid));
            if (np != null && profileShape(np.intValue()) == conduitShape) {
                mask |= (1 << s);
            }
        }
        return mask;
    }

    private static void emitConduitGeometry(
            ServerMeshBuilder mb, int lx, int ly, int lz, float radius, int connMask, int tileId, int skyL, int blkL) {
        float cx = lx + 0.5f, cy = ly + 0.5f, cz = lz + 0.5f;
        // Central junction hub
        emitBoxWithFaces(
                mb,
                cx - radius, cy - radius, cz - radius,
                cx + radius, cy + radius, cz + radius,
                tileId, tileId, tileId, tileId, -1, skyL, blkL, false);

        float armR = radius * 0.85f;
        if ((connMask & 1) != 0) { // -Y
            emitBoxWithFaces(mb, cx - armR, ly, cz - armR, cx + armR, cy - radius, cz + armR,
                    tileId, tileId, tileId, tileId, -1, skyL, blkL, false);
        }
        if ((connMask & 2) != 0) { // +Y
            emitBoxWithFaces(mb, cx - armR, cy + radius, cz - armR, cx + armR, ly + 1.0f, cz + armR,
                    tileId, tileId, tileId, tileId, -1, skyL, blkL, false);
        }
        if ((connMask & 4) != 0) { // -Z
            emitBoxWithFaces(mb, cx - armR, cy - armR, lz, cx + armR, cy + armR, cz - radius,
                    tileId, tileId, tileId, tileId, -1, skyL, blkL, false);
        }
        if ((connMask & 8) != 0) { // +Z
            emitBoxWithFaces(mb, cx - armR, cy - armR, cz + radius, cx + armR, cy + armR, lz + 1.0f,
                    tileId, tileId, tileId, tileId, -1, skyL, blkL, false);
        }
        if ((connMask & 16) != 0) { // -X
            emitBoxWithFaces(mb, lx, cy - armR, cz - armR, cx - radius, cy + armR, cz + armR,
                    tileId, tileId, tileId, tileId, -1, skyL, blkL, false);
        }
        if ((connMask & 32) != 0) { // +X
            emitBoxWithFaces(mb, cx + radius, cy - armR, cz - armR, lx + 1.0f, cy + armR, cz + armR,
                    tileId, tileId, tileId, tileId, -1, skyL, blkL, false);
        }
    }

    private static void emitBoxWithFaces(
            ServerMeshBuilder mb,
            float x0, float y0, float z0, float x1, float y1, float z1,
            int topTile, int botTile, int sideTile, int frontTile,
            int frontSide, int skyL, int blkL, boolean isEmissive) {
        int cTop = isEmissive ? 0xFFFFFFFF : bakeLitVertexColor(1.00f, skyL, blkL);
        int cBot = isEmissive ? 0xFFFFFFFF : bakeLitVertexColor(0.54f, skyL, blkL);
        int cNS  = isEmissive ? 0xFFFFFFFF : bakeLitVertexColor(0.82f, skyL, blkL);
        int cEW  = isEmissive ? 0xFFFFFFFF : bakeLitVertexColor(0.66f, skyL, blkL);

        addTiledQuad(mb, topTile, cTop, x0, y1, z1, x1, y1, z1, x1, y1, z0, x0, y1, z0, 0, 1, 0);
        addTiledQuad(mb, botTile, cBot, x0, y0, z0, x1, y0, z0, x1, y0, z1, x0, y0, z1, 0, -1, 0);
        addTiledQuad(mb, frontSide == 3 ? frontTile : sideTile, cNS, x0, y0, z1, x1, y0, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1);
        addTiledQuad(mb, frontSide == 2 ? frontTile : sideTile, cNS, x1, y0, z0, x0, y0, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1);
        addTiledQuad(mb, frontSide == 5 ? frontTile : sideTile, cEW, x1, y0, z1, x1, y0, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0);
        addTiledQuad(mb, frontSide == 4 ? frontTile : sideTile, cEW, x0, y0, z0, x0, y0, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0);
    }

    private static void emitCrossedPlantQuads(
            ServerMeshBuilder mb, int lx, int ly, int lz, float height, int tileId, int skyL, int blkL) {
        int col = bakeLitVertexColor(0.92f, skyL, blkL);
        float x0 = lx + 0.12f, x1 = lx + 0.88f;
        float z0 = lz + 0.12f, z1 = lz + 0.88f;
        float y0 = ly, y1 = ly + height;
        // Single-sided pair (StockCutout uses faceCulling = .none so 1 quad per diagonal = zero VR Z-flicker!)
        addTiledQuad(mb, tileId, col, x0, y0, z0, x1, y0, z1, x1, y1, z1, x0, y1, z0, 0.707f, 0, -0.707f);
        addTiledQuad(mb, tileId, col, x0, y0, z1, x1, y0, z0, x1, y1, z0, x0, y1, z1, 0.707f, 0, 0.707f);
    }

    private static void addTiledQuad(
            ServerMeshBuilder mb, int tileId, int col,
            float x0, float y0, float z0,
            float x1, float y1, float z1,
            float x2, float y2, float z2,
            float x3, float y3, float z3,
            float nx, float ny, float nz) {
        float u0 = tileMinU(tileId);
        float u1 = tileMaxU(tileId);
        float vTop = tileGlTopV(tileId);
        float vBot = tileGlBotV(tileId);
        mb.addQuad(
                x0, y0, z0, u0, vBot, col,
                x1, y1, z1, u1, vBot, col,
                x2, y2, z2, u1, vTop, col,
                x3, y3, z3, u0, vTop, col,
                nx, ny, nz);
    }

    private static float tileMinU(int tileId) {
        int col = tileId % SERVER_TILES_PER_ROW;
        return (col * SERVER_TILE_CELL_PX + SERVER_TILE_GUTTER_PX) / (float) SERVER_ATLAS_SIZE;
    }

    private static float tileMaxU(int tileId) {
        int col = tileId % SERVER_TILES_PER_ROW;
        return (col * SERVER_TILE_CELL_PX + SERVER_TILE_GUTTER_PX + SERVER_TILE_INNER_PX) / (float) SERVER_ATLAS_SIZE;
    }

    private static float tileGlTopV(int tileId) {
        int row = tileId / SERVER_TILES_PER_ROW;
        float dstMinV = (row * SERVER_TILE_CELL_PX + SERVER_TILE_GUTTER_PX) / (float) SERVER_ATLAS_SIZE;
        return 1.0f - dstMinV;
    }

    private static float tileGlBotV(int tileId) {
        int row = tileId / SERVER_TILES_PER_ROW;
        float dstMaxV = (row * SERVER_TILE_CELL_PX + SERVER_TILE_GUTTER_PX + SERVER_TILE_INNER_PX) / (float) SERVER_ATLAS_SIZE;
        return 1.0f - dstMaxV;
    }

    // ==================== Procedural 512x512 Server Pixel-Art Atlas Baker ====================

    public static byte[] bakeProceduralHelloAtlas(String worldName) {
        try {
            BufferedImage img = bakeProceduralAtlasImage();
            ByteArrayOutputStream baos = new ByteArrayOutputStream(64 * 1024);
            ImageIO.write(img, "PNG", baos);
            return WireProtocol.encodeHelloAtlas(
                    SERVER_ATLAS_SIZE,
                    SERVER_ATLAS_SIZE,
                    SERVER_TILE_INNER_PX,
                    SERVER_TILES_PER_ROW,
                    worldName != null ? worldName : "GTNH Server",
                    baos.toByteArray());
        } catch (Throwable t) {
            GTNHVisionMod.LOG.error("Failed to bake procedural server atlas", t);
            return null;
        }
    }

    static BufferedImage bakeProceduralAtlasImage() {
        BufferedImage img = new BufferedImage(SERVER_ATLAS_SIZE, SERVER_ATLAS_SIZE, BufferedImage.TYPE_INT_ARGB);
        int[] dst = ((DataBufferInt) img.getRaster().getDataBuffer()).getData();
        Arrays.fill(dst, 0x00000000);

        for (int tileId = 0; tileId <= TILE_CROP; tileId++) {
            int[] sprite16 = generateProceduralTile16(tileId);
            blitGuttered2x(dst, tileId, sprite16);
        }
        return img;
    }

    private static void blitGuttered2x(int[] atlasPx, int tileId, int[] src16) {
        int cellX = (tileId % SERVER_TILES_PER_ROW) * SERVER_TILE_CELL_PX;
        int cellY = (tileId / SERVER_TILES_PER_ROW) * SERVER_TILE_CELL_PX;
        for (int dy = 0; dy < SERVER_TILE_CELL_PX; dy++) {
            int sy = Math.max(0, Math.min(15, (dy - SERVER_TILE_GUTTER_PX) >> 1));
            int rowOff = (cellY + dy) * SERVER_ATLAS_SIZE + cellX;
            for (int dx = 0; dx < SERVER_TILE_CELL_PX; dx++) {
                int sx = Math.max(0, Math.min(15, (dx - SERVER_TILE_GUTTER_PX) >> 1));
                atlasPx[rowOff + dx] = src16[(sy << 4) | sx];
            }
        }
    }

    private static int[] generateProceduralTile16(int tileId) {
        int[] px = new int[256];
        switch (tileId) {
            case TILE_WHITE:
                Arrays.fill(px, 0xFFFFFFFF);
                break;
            case TILE_STONE:
                fillNoise16(px, 0xFF7D7D7D, 14, tileId);
                for (int y = 3; y < 15; y += 5) {
                    for (int x = 1; x < 14; x++) {
                        if (((x + y) & 3) != 0) px[y * 16 + x] = 0xFF686868;
                    }
                }
                break;
            case TILE_COBBLESTONE:
                fillNoise16(px, 0xFF747474, 18, tileId);
                for (int y = 0; y < 16; y++) {
                    for (int x = 0; x < 16; x++) {
                        if ((y % 4 == 0) || ((x + (y / 4) * 2) % 5 == 0)) px[y * 16 + x] = 0xFF505050;
                    }
                }
                break;
            case TILE_DIRT:
                fillNoise16(px, 0xFF866043, 16, tileId);
                break;
            case TILE_GRASS_TOP:
                fillNoise16(px, 0xFF5E9D34, 16, tileId);
                break;
            case TILE_GRASS_SIDE:
                fillNoise16(px, 0xFF866043, 15, tileId);
                for (int x = 0; x < 16; x++) {
                    int drop = 2 + ((x * 7) & 3);
                    for (int y = 0; y < drop; y++) {
                        px[y * 16 + x] = (y == drop - 1) ? 0xFF4C8329 : 0xFF5E9D34;
                    }
                }
                break;
            case TILE_SAND:
                fillNoise16(px, 0xFFDBD3A0, 12, tileId);
                break;
            case TILE_GRAVEL:
                fillNoise16(px, 0xFF857F7E, 22, tileId);
                break;
            case TILE_WOOD_LOG_SIDE:
                for (int y = 0; y < 16; y++) {
                    for (int x = 0; x < 16; x++) {
                        int stripe = ((x * 3 + (y >> 2)) & 3);
                        px[y * 16 + x] = stripe == 0 ? 0xFF4C3D26 : (stripe == 1 ? 0xFF6B5435 : 0xFF5C472C);
                    }
                }
                break;
            case TILE_WOOD_LOG_TOP:
                for (int y = 0; y < 16; y++) {
                    for (int x = 0; x < 16; x++) {
                        int d = Math.max(Math.abs(x - 7), Math.abs(y - 7));
                        px[y * 16 + x] = (d >= 7) ? 0xFF4C3D26 : (((d & 1) == 0) ? 0xFFA58453 : 0xFF8E7044);
                    }
                }
                break;
            case TILE_WOOD_PLANKS:
                fillNoise16(px, 0xFFA2824E, 10, tileId);
                for (int y = 0; y < 16; y++) {
                    for (int x = 0; x < 16; x++) {
                        if ((y & 3) == 3 || (x == (((y >> 2) * 7) & 15))) px[y * 16 + x] = 0xFF775D35;
                    }
                }
                break;
            case TILE_LEAVES:
                for (int i = 0; i < 256; i++) {
                    int h = hashPixel(i, tileId);
                    px[i] = ((h & 7) == 0) ? 0x00000000 : (((h & 1) == 0) ? 0xFF3A7A24 : 0xFF4B9230);
                }
                break;
            case TILE_ORE_COAL:
                paintOre16(px, 0xFF262626, tileId);
                break;
            case TILE_ORE_IRON:
                paintOre16(px, 0xFFD8AF93, tileId);
                break;
            case TILE_ORE_COPPER:
                paintOre16(px, 0xFFE07C3E, tileId);
                break;
            case TILE_ORE_GOLD:
                paintOre16(px, 0xFFFCEE4B, tileId);
                break;
            case TILE_ORE_DIAMOND:
                paintOre16(px, 0xFF5DECF5, tileId);
                break;
            case TILE_ORE_REDSTONE:
                paintOre16(px, 0xFFDF1F1F, tileId);
                break;
            case TILE_GLASS:
                Arrays.fill(px, 0x26BCEEFF);
                for (int i = 0; i < 16; i++) {
                    px[i] = 0xFFD8F6FF;
                    px[15 * 16 + i] = 0xFFA8D8EA;
                    px[i * 16] = 0xFFD8F6FF;
                    px[i * 16 + 15] = 0xFFA8D8EA;
                }
                px[3 * 16 + 3] = 0xFFEFFFFF;
                px[4 * 16 + 4] = 0xFFEFFFFF;
                px[11 * 16 + 12] = 0xFFD8F6FF;
                break;
            case TILE_WATER:
                for (int y = 0; y < 16; y++) {
                    for (int x = 0; x < 16; x++) {
                        boolean crest = ((x + y * 2) % 7) <= 1;
                        px[y * 16 + x] = crest ? 0xC83A7CE8 : 0xB82558C4;
                    }
                }
                break;
            case TILE_LAVA:
                for (int y = 0; y < 16; y++) {
                    for (int x = 0; x < 16; x++) {
                        int w = (x * 5 + y * 3) & 7;
                        px[y * 16 + x] = (w <= 1) ? 0xFFFFE048 : (w <= 4 ? 0xFFFF7A18 : 0xFFD63B08);
                    }
                }
                break;
            case TILE_BRICKS:
                fillNoise16(px, 0xFF965143, 10, tileId);
                for (int y = 0; y < 16; y++) {
                    for (int x = 0; x < 16; x++) {
                        if ((y & 3) == 0 || ((x + ((y >> 2) & 1) * 4) & 7) == 0) px[y * 16 + x] = 0xFFB5B0A8;
                    }
                }
                break;
            case TILE_NETHERRACK:
                fillNoise16(px, 0xFF6F3634, 20, tileId);
                break;
            case TILE_END_STONE:
                fillNoise16(px, 0xFFDDDFA5, 14, tileId);
                break;
            case TILE_TORCH_GLOW:
                fillNoise16(px, 0xFFFFD86B, 18, tileId);
                drawBorder16(px, 0xFFB88428);
                break;
            case TILE_METAL_BLOCK:
                fillNoise16(px, 0xFFC8D0D8, 8, tileId);
                drawBorder16(px, 0xFF8E98A2);
                break;
            case TILE_GT_CASING:
                fillNoise16(px, 0xFFB8C0C8, 7, tileId);
                drawBorder16(px, 0xFF7E8790);
                px[2 * 16 + 2] = 0xFF555D66;
                px[2 * 16 + 13] = 0xFF555D66;
                px[13 * 16 + 2] = 0xFF555D66;
                px[13 * 16 + 13] = 0xFF555D66;
                break;
            case TILE_GT_MACHINE_IDLE:
            case TILE_GT_MACHINE_ACTIVE: {
                fillNoise16(px, 0xFFB4BCC6, 6, tileId);
                drawBorder16(px, 0xFF6C7580);
                int core = (tileId == TILE_GT_MACHINE_ACTIVE) ? 0xFF36F2FF : 0xFF343C44;
                int inner = (tileId == TILE_GT_MACHINE_ACTIVE) ? 0xFFFFB83C : 0xFF232930;
                for (int y = 4; y <= 11; y++) {
                    for (int x = 4; x <= 11; x++) {
                        boolean rim = (x == 4 || x == 11 || y == 4 || y == 11);
                        px[y * 16 + x] = rim ? 0xFF424A54 : (((x + y) & 1) == 0 ? core : inner);
                    }
                }
                break;
            }
            case TILE_EU_CABLE:
                fillNoise16(px, 0xFF2B2E34, 8, tileId);
                for (int y = 0; y < 16; y++) {
                    for (int x = 6; x <= 9; x++) px[y * 16 + x] = 0xFFE68A3E;
                }
                break;
            case TILE_GT_PIPE:
                fillNoise16(px, 0xFFC5934B, 10, tileId);
                drawBorder16(px, 0xFF8A622B);
                break;
            case TILE_AE2_CABLE:
                fillNoise16(px, 0xFF343846, 6, tileId);
                for (int i = 0; i < 16; i++) {
                    px[i * 16 + 7] = 0xFF4CE8FF;
                    px[i * 16 + 8] = 0xFFA26BFF;
                }
                break;
            case TILE_AE2_CONTROLLER:
                fillNoise16(px, 0xFF252834, 8, tileId);
                drawBorder16(px, 0xFF171922);
                for (int y = 4; y <= 11; y++) {
                    for (int x = 4; x <= 11; x++) {
                        px[y * 16 + x] = ((x ^ y) & 1) == 0 ? 0xFF44EEFF : 0xFFB25CFF;
                    }
                }
                break;
            case TILE_CHEST_TOP:
            case TILE_CHEST_SIDE:
            case TILE_CHEST_FRONT:
                fillNoise16(px, 0xFFA47434, 10, tileId);
                drawBorder16(px, 0xFF563B18);
                if (tileId != TILE_CHEST_TOP) {
                    for (int x = 1; x < 15; x++) px[5 * 16 + x] = 0xFF3D2910;
                }
                if (tileId == TILE_CHEST_FRONT) {
                    for (int y = 4; y <= 7; y++) {
                        px[y * 16 + 7] = 0xFFE6C855;
                        px[y * 16 + 8] = 0xFFE6C855;
                    }
                }
                break;
            case TILE_DRAWER_FRONT:
                fillNoise16(px, 0xFF8C683A, 8, tileId);
                drawBorder16(px, 0xFF563E20);
                for (int y = 3; y <= 6; y++) for (int x = 3; x <= 12; x++) px[y * 16 + x] = 0xFF6B4E2A;
                for (int y = 9; y <= 12; y++) for (int x = 3; x <= 12; x++) px[y * 16 + x] = 0xFF6B4E2A;
                break;
            case TILE_CROP:
                Arrays.fill(px, 0x00000000);
                for (int y = 2; y < 16; y++) {
                    px[y * 16 + 2] = 0xFF7B5A32;
                    px[y * 16 + 13] = 0xFF7B5A32;
                }
                for (int x = 4; x <= 11; x += 2) {
                    for (int y = 3; y < 16; y++) {
                        px[y * 16 + x] = (y <= 5) ? 0xFFDDC84C : 0xFF4CA832;
                    }
                }
                break;
            default:
                Arrays.fill(px, 0xFFFFFFFF);
                break;
        }
        return px;
    }

    private static void paintOre16(int[] px, int oreColor, int seed) {
        fillNoise16(px, 0xFF7D7D7D, 13, seed);
        int[] spots = { 3 * 16 + 4, 3 * 16 + 5, 6 * 16 + 10, 7 * 16 + 11, 10 * 16 + 5, 11 * 16 + 4, 12 * 16 + 10 };
        for (int idx : spots) {
            px[idx] = oreColor;
            if ((idx + 1) < 256) px[idx + 1] = oreColor;
        }
    }

    private static void drawBorder16(int[] px, int borderArgb) {
        for (int i = 0; i < 16; i++) {
            px[i] = borderArgb;
            px[15 * 16 + i] = borderArgb;
            px[i * 16] = borderArgb;
            px[i * 16 + 15] = borderArgb;
        }
    }

    private static void fillNoise16(int[] px, int baseArgb, int jitter, int seed) {
        int a = (baseArgb >>> 24) & 0xFF;
        int br = (baseArgb >>> 16) & 0xFF;
        int bg = (baseArgb >>> 8) & 0xFF;
        int bb = baseArgb & 0xFF;
        int span = Math.max(1, jitter * 2 + 1);
        for (int i = 0; i < 256; i++) {
            int delta = (hashPixel(i, seed) % span) - jitter;
            int r = Math.max(0, Math.min(255, br + delta));
            int g = Math.max(0, Math.min(255, bg + delta));
            int b = Math.max(0, Math.min(255, bb + delta));
            px[i] = (a << 24) | (r << 16) | (g << 8) | b;
        }
    }

    private static int hashPixel(int idx, int seed) {
        int h = idx * 374761393 + seed * 668265263;
        h = (h ^ (h >>> 13)) * 1274126177;
        return (h ^ (h >>> 16)) & 0x7FFFFFFF;
    }

    // ==================== 0x05, 0x06, 0x0B & 0x08->0x09 Headless Server Broadcasts ====================

    private static EntityPlayerMP findPrimaryPlayer(MinecraftServer srv, int preferredDim) {
        if (srv.getConfigurationManager() == null || srv.getConfigurationManager().playerEntityList == null) {
            return null;
        }
        EntityPlayerMP fallback = null;
        for (Object obj : srv.getConfigurationManager().playerEntityList) {
            if (obj instanceof EntityPlayerMP) {
                EntityPlayerMP p = (EntityPlayerMP) obj;
                if (preferredDim == Integer.MIN_VALUE || p.dimension == preferredDim) {
                    return p;
                }
                if (fallback == null) fallback = p;
            }
        }
        return fallback;
    }

    private static WorldServer resolveWorldServer(MinecraftServer srv, int targetDim) {
        try {
            WorldServer ws = DimensionManager.getWorld(targetDim);
            if (ws != null) return ws;
        } catch (Throwable ignored) {}
        try {
            WorldServer overworld = DimensionManager.getWorld(0);
            if (overworld != null) return overworld;
        } catch (Throwable ignored) {}
        if (srv.worldServers != null && srv.worldServers.length > 0) {
            return srv.worldServers[0];
        }
        return null;
    }

    private static void broadcastEntityBeacon(
            LanWebSocketServer ws, WorldServer world, int dim, EntityPlayerMP player, int ax, int ay, int az) {
        float x = player != null ? (float) player.posX : ax + 0.5f;
        float y = player != null ? (float) player.posY : ay;
        float z = player != null ? (float) player.posZ : az + 0.5f;
        float yaw = player != null ? player.rotationYaw : 0.0f;

        boolean hasLook = false;
        int lx = 0, ly = 0, lz = 0;
        if (player != null) {
            try {
                double eyeY = player.posY + player.getEyeHeight();
                Vec3 start = Vec3.createVectorHelper(player.posX, eyeY, player.posZ);
                float yawRad = -player.rotationYaw * 0.017453292f - (float) Math.PI;
                float pitchRad = -player.rotationPitch * 0.017453292f;
                float cosPitch = -MathHelper.cos(pitchRad);
                double dx = MathHelper.sin(yawRad) * cosPitch;
                double dy = MathHelper.sin(pitchRad);
                double dz = MathHelper.cos(yawRad) * cosPitch;
                Vec3 end = start.addVector(dx * 5.0, dy * 5.0, dz * 5.0);
                MovingObjectPosition mop = world.rayTraceBlocks(start, end);
                if (mop != null && mop.typeOfHit == MovingObjectPosition.MovingObjectType.BLOCK) {
                    hasLook = true;
                    lx = mop.blockX;
                    ly = mop.blockY;
                    lz = mop.blockZ;
                }
            } catch (Throwable ignored) {}
        }

        ByteBuffer buf = ByteBuffer.allocate(38).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(WireProtocol.MSG_ENTITY_BATCH);
        buf.putInt(33);
        buf.putInt(dim);
        buf.putFloat(x);
        buf.putFloat(y);
        buf.putFloat(z);
        buf.putFloat(yaw);
        buf.put((byte) (hasLook ? 1 : 0));
        buf.putInt(lx);
        buf.putInt(ly);
        buf.putInt(lz);
        ws.broadcast(buf.array());
    }

    private void broadcastTelemetryTick(
            LanWebSocketServer ws, MinecraftServer srv, WorldServer world, int dim, int px, int py, int pz) {
        long[] times = srv.tickTimeArray;
        double meanTickMs = 12.0;
        if (times != null && times.length > 0) {
            long sum = 0L;
            int nonZero = 0;
            for (long v : times) {
                if (v > 0L) {
                    sum += v;
                    nonZero++;
                }
            }
            if (nonZero > 0) {
                meanTickMs = ((double) sum / nonZero) * 1.0e-6;
            }
        }
        double tps = Math.min(20.0, 1000.0 / Math.max(meanTickMs, 50.0));
        String folder = escapeJson(srv.getFolderName() == null ? "GTNH" : srv.getFolderName());
        String dimName = resolveDimensionName(world, dim);
        String envJson = sampleEnvironmentJson(world, px, py, pz);
        String json = String.format(
                Locale.US,
                "{\"world\":\"%s\",\"mode\":\"server\",\"headlessNative\":true,\"dim\":%d,\"dimName\":\"%s\",\"tps\":%.1f,\"mspt\":%.1f,\"nearSubchunks\":%d,\"dhTiles\":0,\"totalTriangles\":%d,\"originX\":%d,\"originY\":%d,\"originZ\":%d%s}",
                folder,
                dim,
                escapeJson(dimName),
                tps,
                meanTickMs,
                streamedSubchunks.size(),
                totalTriangles.get(),
                px,
                py,
                pz,
                envJson);
        ws.broadcast(WireProtocol.encodeTelemetryJson(json));
    }

    private static String resolveDimensionName(World world, int dim) {
        try {
            if (world != null && world.provider != null) {
                String n = world.provider.getDimensionName();
                if (n != null && !n.trim().isEmpty()) return n.trim();
            }
        } catch (Throwable ignored) {}
        if (dim == 0) return "Overworld";
        if (dim == -1) return "Nether";
        if (dim == 1) return "The End";
        return "Dimension " + dim;
    }

    private static String sampleEnvironmentJson(World world, int px, int py, int pz) {
        if (world == null) return "";
        try {
            long rawTime = world.getWorldTime();
            long dayTicks = ((rawTime % 24000L) + 24000L) % 24000L;
            int dayCount = (int) Math.max(0L, rawTime / 24000L) + 1;
            int moonPhase = (int) (((rawTime / 24000L) % 8L + 8L) % 8L);
            float rain = Math.max(0.0f, Math.min(1.0f, world.getRainStrength(1.0f)));
            float thunder = world.isThundering() ? Math.max(0.5f, rain) : 0.0f;

            String biomeName = "Plains";
            float temp = 0.8f;
            float humidity = 0.4f;
            boolean canSnow = false;
            try {
                if (world.getChunkProvider().chunkExists(px >> 4, pz >> 4)) {
                    BiomeGenBase bg = world.getBiomeGenForCoords(px, pz);
                    if (bg != null) {
                        if (bg.biomeName != null && !bg.biomeName.isEmpty()) biomeName = bg.biomeName;
                        temp = Float.isFinite(bg.temperature) ? bg.temperature : 0.8f;
                        humidity = Float.isFinite(bg.rainfall) ? bg.rainfall : 0.4f;
                        canSnow = bg.getEnableSnow() || temp <= 0.15f;
                    }
                }
            } catch (Throwable ignored) {}

            int cy = Math.max(1, Math.min(254, py));
            int skyLight = 15, blockLight = 0;
            try {
                if (world.getChunkProvider().chunkExists(px >> 4, pz >> 4)) {
                    skyLight = world.getSavedLightValue(EnumSkyBlock.Sky, px, cy, pz);
                    blockLight = world.getSavedLightValue(EnumSkyBlock.Block, px, cy, pz);
                }
            } catch (Throwable ignored) {}

            return String.format(
                    Locale.US,
                    ",\"worldTime\":%d,\"dayCount\":%d,\"moonPhase\":%d,\"rainStrength\":%.2f,\"thunderStrength\":%.2f,\"biome\":\"%s\",\"biomeTemp\":%.2f,\"biomeHumidity\":%.2f,\"canSnow\":%s,\"skyLight\":%d,\"blockLight\":%d,\"pollution\":-1",
                    dayTicks, dayCount, moonPhase, rain, thunder,
                    escapeJson(biomeName), temp, humidity, canSnow ? "true" : "false", skyLight, blockLight);
        } catch (Throwable ignored) {
            return "";
        }
    }

    private void scanAndBroadcastAlertBeacons(LanWebSocketServer ws, WorldServer world, boolean forceSend) {
        if (world == null || world.loadedTileEntityList == null) return;
        StringBuilder sb = new StringBuilder(256);
        sb.append("{\"alerts\":[");
        int count = 0;
        try {
            List<?> tileList = new ArrayList<>(world.loadedTileEntityList);
            for (Object obj : tileList) {
                if (count >= 64) break;
                if (!(obj instanceof TileEntity)) continue;
                TileEntity te = (TileEntity) obj;
                if (te.isInvalid()) continue;
                Class<?> teClass = te.getClass();
                String clsName = teClass.getName();
                if (clsName.contains("BaseMetaPipeEntity")) continue;
                if (!clsName.contains("BaseMetaTileEntity") && !clsName.contains("gregtech")) continue;

                Method mteM = findNoArgMethodCached(MTE_GETTER_CACHE, teClass, "getMetaTileEntity");
                if (mteM == null) continue;
                Object mte = mteM.invoke(te);
                if (mte == null) continue;

                int errorId = invokeCachedInt(ERROR_ID_CACHE, te, "getErrorDisplayID", 0);
                boolean wasShutdown = invokeCachedBool(WAS_SHUTDOWN_CACHE, te, "wasShutdown", false);
                if (errorId == 0 && !wasShutdown) continue;

                String severity;
                String kind;
                String detail;
                if (wasShutdown && errorId == 0) {
                    severity = "fault";
                    kind = "powerfail";
                    detail = readShutdownReason(te);
                } else if ((errorId & 64) != 0) {
                    severity = "fault";
                    kind = "structure";
                    detail = "Incomplete Structure";
                } else if ((errorId & 128) != 0) {
                    severity = "fault";
                    kind = "muffler";
                    detail = "Muffler Obstructed";
                } else {
                    severity = "maintenance";
                    kind = "maintenance";
                    List<String> tools = new ArrayList<>(4);
                    if ((errorId & 1) != 0) tools.add("Wrench");
                    if ((errorId & 2) != 0) tools.add("Screwdriver");
                    if ((errorId & 4) != 0) tools.add("Soft Mallet");
                    if ((errorId & 8) != 0) tools.add("Hard Hammer");
                    if ((errorId & 16) != 0) tools.add("Soldering Iron");
                    if ((errorId & 32) != 0) tools.add("Crowbar");
                    detail = tools.isEmpty() ? "Maintenance Needed" : String.join(", ", tools);
                }

                if (count > 0) sb.append(',');
                sb.append("{\"x\":").append(te.xCoord)
                  .append(",\"y\":").append(te.yCoord)
                  .append(",\"z\":").append(te.zCoord)
                  .append(",\"severity\":\"").append(escapeJson(severity))
                  .append("\",\"kind\":\"").append(escapeJson(kind))
                  .append("\",\"label\":\"").append(escapeJson(resolveMachineName(mte)))
                  .append("\",\"detail\":\"").append(escapeJson(detail))
                  .append("\"}");
                count++;
            }
        } catch (Throwable ignored) {}
        sb.append("]}");
        String json = sb.toString();
        int h = json.hashCode();
        if (forceSend || !hasEmittedAlerts || h != lastAlertHash) {
            lastAlertHash = h;
            hasEmittedAlerts = true;
            ws.broadcast(encodeJsonFrame(WireProtocol.MSG_ALERT_BEACONS, json));
        }
    }

    private void drainInspectAndPollQueues(LanWebSocketServer ws, WorldServer world, int currentDim) {
        int iBudget = 6;
        double[] ireq;
        while (iBudget-- > 0 && (ireq = pendingInspectRequests.poll()) != null) {
            if (ireq.length == 0) {
                continue; // Cancel request acknowledged cleanly
            }
            if (ireq.length >= 4 && ((int) ireq[3]) != currentDim) {
                WorldServer reqWorld = resolveWorldServer(MinecraftServer.getServer(), (int) ireq[3]);
                if (reqWorld != null) {
                    handleServerInspectRequest(ws, reqWorld, ireq[0], ireq[1], ireq[2]);
                }
            } else {
                handleServerInspectRequest(ws, world, ireq[0], ireq[1], ireq[2]);
            }
        }

        int vBudget = 6;
        String[] vreq;
        while (vBudget-- > 0 && (vreq = pendingValidateRequests.poll()) != null) {
            handleServerValidateRequest(ws, world, currentDim, vreq);
        }

        int pBudget = 4;
        int[][] pollBatch;
        while (pBudget-- > 0 && (pollBatch = pendingPollRequests.poll()) != null) {
            handleServerPollBatch(ws, world, currentDim, pollBatch);
        }
    }

    private void handleServerValidateRequest(LanWebSocketServer ws, WorldServer world, int currentDim, String[] req) {
        if (req.length < 5) return;
        String validateId = req[0];
        int bx = Integer.parseInt(req[1]);
        int by = Integer.parseInt(req[2]);
        int bz = Integer.parseInt(req[3]);
        String expectedName = req[4];
        WorldServer targetWorld = world;
        if (req.length >= 6 && req[5] != null && !req[5].isEmpty()) {
            try {
                int reqDim = Integer.parseInt(req[5]);
                if (reqDim != currentDim) {
                    WorldServer other = DimensionManager.getWorld(reqDim);
                    if (other != null) {
                        targetWorld = other;
                    }
                }
            } catch (Throwable ignored) {}
        }

        boolean loaded = targetWorld != null
                && by >= 0 && by <= 255
                && targetWorld.getChunkProvider().chunkExists(bx >> 4, bz >> 4);
        Block block = loaded ? targetWorld.getBlock(bx, by, bz) : null;
        boolean valid = loaded && block != null && block.getMaterial() != Material.air;
        String actualName = valid ? block.getLocalizedName() : "Air";
        if (valid) {
            TileEntity te = targetWorld.getTileEntity(bx, by, bz);
            if (te != null && te.getClass().getName().contains("BaseMetaTileEntity")) {
                Object mte = getGtMetaTile(te);
                if (mte != null) actualName = resolveMachineName(mte);
            }
        }
        String errMsg = null;
        if (!loaded) {
            valid = false;
            errMsg = "Chunk unloaded at (" + bx + ", " + by + ", " + bz + ")";
        } else if (!valid) {
            errMsg = "Block was removed at (" + bx + ", " + by + ", " + bz + ")";
        } else if (expectedName != null && !expectedName.isEmpty()
                && !expectedName.equalsIgnoreCase(actualName)
                && !actualName.toLowerCase(Locale.US).contains(expectedName.toLowerCase(Locale.US))
                && !expectedName.toLowerCase(Locale.US).contains(actualName.toLowerCase(Locale.US))) {
            valid = false;
            errMsg = "Block changed: expected " + expectedName + ", found " + actualName;
        }

        StringBuilder sb = new StringBuilder(256);
        sb.append("{\"x\":").append(bx)
          .append(",\"y\":").append(by)
          .append(",\"z\":").append(bz)
          .append(",\"meta\":0")
          .append(",\"headlessNative\":true")
          .append(",\"name\":\"").append(escapeJson(actualName)).append("\"")
          .append(",\"mod\":\"minecraft\",\"category\":\"validate\"")
          .append(",\"status\":\"").append(valid ? "Valid" : "Invalid").append("\"")
          .append(",\"statusColor\":\"").append(valid ? "green" : "red").append("\"")
          .append(",\"progress\":-1,\"progressText\":\"\",\"euText\":\"\",\"lines\":[],\"items\":[]")
          .append(",\"validateId\":\"").append(escapeJson(validateId)).append("\"")
          .append(",\"isValid\":").append(valid);
        if (errMsg != null) {
            sb.append(",\"wailaError\":\"").append(escapeJson(errMsg)).append("\"");
        }
        sb.append('}');
        ws.broadcast(encodeJsonFrame(WireProtocol.MSG_INSPECT_RESPONSE, sb.toString()));
    }

    private void handleServerPollBatch(LanWebSocketServer ws, WorldServer defaultWorld, int defaultDim, int[][] coords) {
        if (coords == null || coords.length == 0) return;
        StringBuilder sb = new StringBuilder(256);
        sb.append("{\"widgetPoll\":true,\"headlessNative\":true,\"blocks\":[");
        int limit = Math.min(coords.length, 64);
        int emitted = 0;
        for (int i = 0; i < limit; i++) {
            int[] c = coords[i];
            if (c == null || c.length < 3) continue;
            int bx = c[0], by = c[1], bz = c[2];
            int targetDim = (c.length >= 4) ? c[3] : Integer.MIN_VALUE;
            if (emitted > 0) sb.append(',');
            WorldServer w = defaultWorld;
            if (targetDim != Integer.MIN_VALUE && targetDim != defaultDim) {
                try {
                    w = DimensionManager.getWorld(targetDim);
                } catch (Throwable ignored) {
                    w = null;
                }
            }
            if (w == null) {
                sb.append(String.format(Locale.US,
                        "{\"x\":%d,\"y\":%d,\"z\":%d,\"headlessNative\":true,\"name\":\"Other Dim\",\"status\":\"Unloaded Dim\"}",
                        bx, by, bz));
            } else {
                sb.append(readServerBlockMetricsJson(w, bx, by, bz));
            }
            emitted++;
        }
        sb.append("]}");
        ws.broadcast(encodeJsonFrame(WireProtocol.MSG_INSPECT_RESPONSE, sb.toString()));
    }

    private String readServerBlockMetricsJson(WorldServer world, int x, int y, int z) {
        if (y < 0 || y > 255 || !world.getChunkProvider().chunkExists(x >> 4, z >> 4)) {
            return String.format(Locale.US,
                    "{\"x\":%d,\"y\":%d,\"z\":%d,\"headlessNative\":true,\"name\":\"Unloaded\",\"status\":\"Unloaded\"}",
                    x, y, z);
        }
        String name = "Unknown";
        String status = "Idle";
        float progress = 0f;
        String progressText = "";
        String euStored = "";
        String euCapacity = "";
        double euStoredNum = -1.0;
        double euCapacityNum = -1.0;
        double euPercent = -1.0;
        String euRate = "";
        double euRateNum = 0.0;
        boolean hasEuRate = false;
        String fluidName = "";
        long fluidStored = 0L;
        long fluidCap = 0L;
        double fluidPercent = -1.0;
        long itemCount = -1L;
        long itemCap = -1L;
        String itemName = "";
        String modKind = "";
        String extraLabel = "";
        double customStoredNum = -1.0;
        double customCapacityNum = -1.0;
        StringBuilder drawerSlotsJson = null;

        int blockMeta = 0;
        try {
            Block blk = world.getBlock(x, y, z);
            blockMeta = world.getBlockMetadata(x, y, z);
            if (blk != null && blk.getMaterial() != Material.air) {
                name = blk.getLocalizedName();
            }
        } catch (Throwable ignored) {}

        TileEntity te = null;
        try {
            te = world.getTileEntity(x, y, z);
        } catch (Throwable ignored) {}

        if (te != null) {
            String teCls = te.getClass().getName();
            boolean isGtBaseTile = teCls.contains("BaseMetaTileEntity");
            long gtRealTankCap = -1L;

            // 1. Authoritative Server-Side GregTech BaseMetaTileEntity
            if (isGtBaseTile) {
                Object mte = getGtMetaTile(te);
                if (mte != null) {
                    name = resolveMachineName(mte);
                    Method realCapM = findNoArgMethodCached(GT_REAL_CAP_CACHE, mte.getClass(), "getRealCapacity");
                    if (realCapM != null) {
                        try {
                            Object rc = realCapM.invoke(mte);
                            if (rc instanceof Number && ((Number) rc).longValue() > 0L) {
                                gtRealTankCap = ((Number) rc).longValue();
                            }
                        } catch (Throwable ignored) {}
                    }
                    if (mte.getClass().getName().contains("LapotronicSuperCapacitor")) {
                        try {
                            Method gsM = findNoArgMethodCached(LSC_STORED_CACHE, mte.getClass(), "getStored");
                            Method gcM = findNoArgMethodCached(LSC_CAP_CACHE, mte.getClass(), "getEnergyCapacity");
                            Object sObj = gsM != null ? gsM.invoke(mte) : null;
                            Object cObj = gcM != null ? gcM.invoke(mte) : null;
                            if (sObj instanceof BigInteger && cObj instanceof BigInteger && ((BigInteger) cObj).signum() > 0) {
                                BigInteger st = (BigInteger) sObj, cap = (BigInteger) cObj;
                                euStored = formatBigEu(st);
                                euCapacity = formatBigEu(cap);
                                euStoredNum = Double.isFinite(st.doubleValue()) ? st.doubleValue() : -1.0;
                                euCapacityNum = Double.isFinite(cap.doubleValue()) ? cap.doubleValue() : -1.0;
                                double pct = new BigDecimal(st).multiply(BigDecimal.valueOf(100.0))
                                        .divide(new BigDecimal(cap), 2, RoundingMode.HALF_UP).doubleValue();
                                euPercent = Double.isFinite(pct) ? Math.max(0.0, Math.min(100.0, pct)) : -1.0;
                                Field inF = LSC_IN_FIELD_CACHE.computeIfAbsent(mte.getClass(), c -> findFieldHierarchy(c, "inputLastTick"));
                                Field outF = LSC_OUT_FIELD_CACHE.computeIfAbsent(mte.getClass(), c -> findFieldHierarchy(c, "outputLastTick"));
                                long net = (inF != null ? inF.getLong(mte) : 0L) - (outF != null ? outF.getLong(mte) : 0L);
                                euRateNum = (double) net;
                                euRate = formatSignedEuRate(net);
                                hasEuRate = true;
                            }
                        } catch (Throwable ignored) {}
                    }
                    if (euPercent < 0.0) {
                        try {
                            Method batM = findNoArgMethodCached(GT_BAT_ENERGY_CACHE, mte.getClass(), "getStoredEnergy");
                            if (batM != null) {
                                Object arrObj = batM.invoke(mte);
                                if (arrObj instanceof long[] && ((long[]) arrObj).length >= 2 && ((long[]) arrObj)[1] > 0L) {
                                    long st = Math.max(0L, ((long[]) arrObj)[0]);
                                    long cap = ((long[]) arrObj)[1];
                                    euStored = formatBigEu(BigInteger.valueOf(st));
                                    euCapacity = formatBigEu(BigInteger.valueOf(cap));
                                    euStoredNum = (double) st;
                                    euCapacityNum = (double) cap;
                                    euPercent = Math.max(0.0, Math.min(100.0, (st * 100.0) / (double) cap));
                                }
                            }
                        } catch (Throwable ignored) {}
                    }
                    if (itemCount < 0L) {
                        try {
                            Method digItemsM = findNoArgMethodCached(GT_DIG_ITEMS_CACHE, mte.getClass(), "getStoredItemData");
                            Method digMaxM = findNoArgMethodCached(GT_DIG_MAX_CACHE, mte.getClass(), "getMaxItemCount");
                            if (digItemsM != null && digMaxM != null) {
                                Object maxObj = digMaxM.invoke(mte);
                                long maxCnt = (maxObj instanceof Number) ? ((Number) maxObj).longValue() : 0L;
                                if (maxCnt > 0L) {
                                    itemCap = maxCnt;
                                    Object itemsObj = digItemsM.invoke(mte);
                                    if (itemsObj instanceof ItemStack[] && ((ItemStack[]) itemsObj).length > 0 && ((ItemStack[]) itemsObj)[0] != null) {
                                        ItemStack s0 = ((ItemStack[]) itemsObj)[0];
                                        itemName = s0.getDisplayName();
                                        itemCount = Math.max(0L, (long) s0.stackSize);
                                    }
                                    if (itemCount < 0L) itemCount = 0L;
                                    status = itemCount + " / " + itemCap;
                                }
                            }
                        } catch (Throwable ignored) {}
                    }
                }

                if (euPercent < 0.0) {
                    long cap = invokeCachedLong(GT_CAP_EU_CACHE, te, "getEUCapacity", 0L);
                    if (cap > 0L) {
                        long st = Math.max(0L, invokeCachedLong(GT_STORED_EU_CACHE, te, "getStoredEU", 0L));
                        euStored = formatBigEu(BigInteger.valueOf(st));
                        euCapacity = formatBigEu(BigInteger.valueOf(cap));
                        euStoredNum = (double) st;
                        euCapacityNum = (double) cap;
                        euPercent = Math.max(0.0, Math.min(100.0, (st * 100.0) / (double) cap));
                    }
                }
                if (!hasEuRate) {
                    long avgIn = invokeCachedLong(GT_AVG_IN_CACHE, te, "getAverageElectricInput", 0L);
                    long avgOut = invokeCachedLong(GT_AVG_OUT_CACHE, te, "getAverageElectricOutput", 0L);
                    if (euPercent >= 0.0 || avgIn != 0L || avgOut != 0L) {
                        long net = avgIn - avgOut;
                        euRateNum = (double) net;
                        euRate = formatSignedEuRate(net);
                        hasEuRate = true;
                    }
                }
                int errId = invokeCachedInt(ERROR_ID_CACHE, te, "getErrorDisplayID", 0);
                boolean active = invokeCachedBool(IS_ACTIVE_CACHE, te, "isActive", false);
                if (errId != 0) {
                    status = (errId & 64) != 0 ? "Incomplete" : ((errId & 128) != 0 ? "Muffler Blocked" : "Maintenance");
                } else if (itemCount < 0L) {
                    status = active ? "Running" : "Idle";
                }
                int pr = invokeCachedInt(GT_PROG_CACHE, te, "getProgress", 0);
                int mp = invokeCachedInt(GT_MAX_PROG_CACHE, te, "getMaxProgress", 0);
                if (mp > 0) {
                    progress = Math.max(0f, Math.min(1f, (float) pr / (float) mp));
                    progressText = String.format(Locale.US, "%.1fs / %.1fs", pr / 20.0f, mp / 20.0f);
                }
            }

            // 2. Fluid Tanks (Railcraft + IFluidHandler)
            try {
                FluidTankInfo[] tanks = readTileFluidTanks(te);
                if (tanks != null) {
                    long bestEmptyCap = 0L;
                    for (FluidTankInfo t : tanks) {
                        if (t == null) continue;
                        long effCap = (gtRealTankCap > 0L) ? gtRealTankCap : (long) t.capacity;
                        if (t.fluid != null && t.fluid.amount > 0) {
                            fluidCap = effCap > 0L ? effCap : Math.max(1L, (long) t.fluid.amount);
                            fluidStored = t.fluid.amount;
                            fluidName = t.fluid.getLocalizedName();
                            fluidPercent = Math.max(0.0, Math.min(100.0, (fluidStored * 100.0) / (double) fluidCap));
                            break;
                        } else if (effCap > bestEmptyCap) {
                            bestEmptyCap = effCap;
                        }
                    }
                    if (fluidPercent < 0.0 && bestEmptyCap > 0L) {
                        fluidCap = bestEmptyCap;
                        fluidPercent = 0.0;
                    }
                }
            } catch (Throwable ignored) {}

            // 3. JABBA, Storage Drawers, Wave 3 ModMetricAdapters & Generic IInventory
            try {
                if (teCls.equals("mcp.mobius.betterbarrels.common.blocks.TileEntityBarrel")) {
                    Method sm = findNoArgMethodCached(JABBA_STORED_CACHE, te.getClass(), "getStoredItemType");
                    ItemStack st = sm != null ? (ItemStack) sm.invoke(te) : null;
                    itemCap = invokeSimpleInt(te, "getMaxStoredCount", 0);
                    if (st != null) {
                        itemName = st.getDisplayName();
                        itemCount = Math.max(0L, (long) st.stackSize);
                        status = itemCap > 0 ? (itemCount + " / " + itemCap) : Long.toString(itemCount);
                    } else {
                        itemCount = 0L;
                        status = itemCap > 0 ? ("0 / " + itemCap) : "Empty";
                    }
                } else if (teCls.contains("storagedrawers")) {
                    Method cntM = findNoArgMethodCached(SD_COUNT_M_CACHE, te.getClass(), "getDrawerCount");
                    Method getM = SD_GET_DRAWER_CACHE.computeIfAbsent(te.getClass(), c -> {
                        try { return c.getMethod("getDrawer", int.class); } catch (Throwable t) { return null; }
                    });
                    Method enM = SD_ENABLED_CACHE.computeIfAbsent(te.getClass(), c -> {
                        try { return c.getMethod("isDrawerEnabled", int.class); } catch (Throwable t) { return null; }
                    });
                    if (cntM != null && getM != null) {
                        int dCount = Math.min(8, Math.max(0, ((Number) cntM.invoke(te)).intValue()));
                        long firstKnownCap = -1L;
                        String firstLockedName = "";
                        for (int s = 0; s < dCount; s++) {
                            boolean enabled = (enM == null) || Boolean.TRUE.equals(enM.invoke(te, Integer.valueOf(s)));
                            Object drawer = enabled ? getM.invoke(te, Integer.valueOf(s)) : null;
                            String sName = "";
                            long sc = 0L, cap = 0L;
                            ItemStack proto = null;
                            if (drawer != null) {
                                Method emptyM = findNoArgMethodCached(SD_EMPTY_CACHE, drawer.getClass(), "isEmpty");
                                Method protoM = findNoArgMethodCached(SD_PROTO_CACHE, drawer.getClass(), "getStoredItemPrototype");
                                Method scM = findNoArgMethodCached(SD_ITEM_CNT_CACHE, drawer.getClass(), "getStoredItemCount");
                                Method capM = findNoArgMethodCached(SD_MAX_CAP_CACHE, drawer.getClass(), "getMaxCapacity");
                                boolean isEmpty = emptyM != null && Boolean.TRUE.equals(emptyM.invoke(drawer));
                                proto = protoM != null ? (ItemStack) protoM.invoke(drawer) : null;
                                sc = (!isEmpty && scM != null) ? Math.max(0L, ((Number) scM.invoke(drawer)).longValue()) : 0L;
                                cap = capM != null ? Math.max(0L, ((Number) capM.invoke(drawer)).longValue()) : 0L;
                                sName = (proto != null && proto.getItem() != null) ? proto.getDisplayName() : "";
                                if (firstKnownCap < 0L && cap > 0L) firstKnownCap = cap;
                                if (firstLockedName.isEmpty() && !sName.isEmpty()) firstLockedName = sName;
                            }
                            if (drawerSlotsJson == null) drawerSlotsJson = new StringBuilder("[");
                            else drawerSlotsJson.append(',');
                            drawerSlotsJson.append("{\"slot\":").append(s)
                                    .append(",\"itemName\":\"").append(escapeJson(sName)).append("\"")
                                    .append(",\"itemCount\":").append(sc)
                                    .append(",\"itemCapacity\":").append(cap).append('}');
                            if (itemCount < 0L && sc > 0L && proto != null) {
                                itemName = sName;
                                itemCount = sc;
                                itemCap = cap;
                                status = cap > 0L ? (sc + " / " + cap) : Long.toString(sc);
                            }
                        }
                        if (drawerSlotsJson != null) drawerSlotsJson.append(']');
                        if (itemCount < 0L && dCount > 0) {
                            itemCount = 0L;
                            itemCap = Math.max(0L, firstKnownCap);
                            if (!firstLockedName.isEmpty()) itemName = firstLockedName;
                            status = itemCap > 0L ? ("0 / " + itemCap) : "Empty";
                        }
                    }
                } else {
                    ModMetricAdapters.AdaptedMetrics adapted = ModMetricAdapters.extract(te, blockMeta);
                    if (adapted != null) {
                        modKind = adapted.modKind;
                        extraLabel = adapted.extraLabel;
                        customStoredNum = adapted.customStoredNum;
                        customCapacityNum = adapted.customCapacityNum;
                        if (adapted.displayNameOverride != null && !adapted.displayNameOverride.isEmpty()) {
                            name = adapted.displayNameOverride;
                        }
                        status = adapted.status;
                        progress = adapted.progress;
                        progressText = adapted.progressText;
                        if (adapted.hasFluid) {
                            fluidName = adapted.fluidName;
                            fluidStored = adapted.fluidStored;
                            fluidCap = adapted.fluidCapacity;
                            fluidPercent = adapted.fluidPercent;
                        }
                        if (adapted.hasItem) {
                            itemName = adapted.itemName;
                            itemCount = adapted.itemCount;
                            itemCap = adapted.itemCapacity;
                        }
                    } else if (itemCount < 0L && !isGtBaseTile && euPercent < 0.0 && fluidPercent < 0.0 && te instanceof IInventory) {
                        IInventory inv = (IInventory) te;
                        int sz = inv.getSizeInventory();
                        if (sz > 0) {
                            long totalItems = 0L, totalCap = 0L;
                            int defLim = Math.max(1, inv.getInventoryStackLimit());
                            String topName = "";
                            int topStack = -1;
                            for (int i = 0; i < Math.min(sz, 540); i++) {
                                ItemStack st = inv.getStackInSlot(i);
                                if (st != null && st.getItem() != null && st.stackSize > 0) {
                                    totalItems += st.stackSize;
                                    totalCap += Math.min(defLim, Math.max(1, st.getMaxStackSize()));
                                    if (st.stackSize > topStack) {
                                        topStack = st.stackSize;
                                        topName = st.getDisplayName();
                                    }
                                } else {
                                    totalCap += defLim;
                                }
                            }
                            itemCount = totalItems;
                            itemCap = totalCap;
                            itemName = topName;
                            if ("Idle".equals(status)) {
                                status = totalCap > 0L ? (totalItems + " / " + totalCap) : Long.toString(totalItems);
                            }
                        }
                    }
                }
            } catch (Throwable ignored) {}
        }

        if (!Float.isFinite(progress)) progress = 0f;
        if (!Double.isFinite(euPercent)) euPercent = -1.0;
        if (!Double.isFinite(euStoredNum)) euStoredNum = -1.0;
        if (!Double.isFinite(euCapacityNum)) euCapacityNum = -1.0;
        if (!Double.isFinite(euRateNum)) euRateNum = 0.0;
        if (!Double.isFinite(fluidPercent)) fluidPercent = -1.0;
        if (!Double.isFinite(customStoredNum)) customStoredNum = -1.0;
        if (!Double.isFinite(customCapacityNum)) customCapacityNum = -1.0;

        StringBuilder jb = new StringBuilder(256);
        jb.append("{\"x\":").append(x).append(",\"y\":").append(y).append(",\"z\":").append(z)
          .append(",\"headlessNative\":true")
          .append(",\"name\":\"").append(escapeJson(name)).append("\"")
          .append(",\"status\":\"").append(escapeJson(status)).append("\"")
          .append(",\"progress\":").append(String.format(Locale.US, "%.4f", progress))
          .append(",\"progressText\":\"").append(escapeJson(progressText)).append("\"");
        if (!modKind.isEmpty()) jb.append(",\"modKind\":\"").append(escapeJson(modKind)).append("\"");
        if (!extraLabel.isEmpty()) jb.append(",\"extraLabel\":\"").append(escapeJson(extraLabel)).append("\"");
        if (customStoredNum >= 0.0) jb.append(",\"customStoredNum\":").append(String.format(Locale.US, "%.2f", customStoredNum));
        if (customCapacityNum > 0.0) jb.append(",\"customCapacityNum\":").append(String.format(Locale.US, "%.2f", customCapacityNum));
        if (euPercent >= 0.0) {
            jb.append(",\"euStored\":\"").append(escapeJson(euStored)).append("\"")
              .append(",\"euCapacity\":\"").append(escapeJson(euCapacity)).append("\"")
              .append(",\"euPercent\":").append(String.format(Locale.US, "%.1f", euPercent));
            if (euStoredNum >= 0.0 && euCapacityNum >= 0.0) {
                jb.append(",\"euStoredNum\":").append(String.format(Locale.US, "%.1f", euStoredNum))
                  .append(",\"euCapacityNum\":").append(String.format(Locale.US, "%.1f", euCapacityNum));
            }
        }
        if (euPercent >= 0.0 || hasEuRate) {
            jb.append(",\"euRate\":\"").append(escapeJson(euRate)).append("\"")
              .append(",\"euRateNum\":").append(String.format(Locale.US, "%.1f", euRateNum));
        }
        if (fluidPercent >= 0.0) {
            jb.append(",\"fluidName\":\"").append(escapeJson(fluidName)).append("\"")
              .append(",\"fluidStored\":").append(fluidStored)
              .append(",\"fluidCapacity\":").append(fluidCap)
              .append(",\"fluidPercent\":").append(String.format(Locale.US, "%.1f", fluidPercent));
        }
        if (itemCount >= 0L) {
            jb.append(",\"itemName\":\"").append(escapeJson(itemName)).append("\"")
              .append(",\"itemCount\":").append(itemCount)
              .append(",\"itemCapacity\":").append(itemCap);
        }
        if (drawerSlotsJson != null) {
            jb.append(",\"drawerSlots\":").append(drawerSlotsJson);
        }
        jb.append('}');
        return jb.toString();
    }

    private void handleServerInspectRequest(LanWebSocketServer ws, WorldServer world, double fx, double fy, double fz) {
        int bx = MathHelper.floor_double(fx);
        int by = MathHelper.floor_double(fy);
        int bz = MathHelper.floor_double(fz);
        if (by < 0 || by > 255 || !world.getChunkProvider().chunkExists(bx >> 4, bz >> 4)) {
            return;
        }
        Block block = world.getBlock(bx, by, bz);
        if (block == null || block.getMaterial() == Material.air) {
            int bestX = bx, bestY = by, bestZ = bz;
            Block bestBlock = null;
            double bestScore = Double.MAX_VALUE;
            for (int dy = -1; dy <= 1; dy++) {
                int py = by + dy;
                if (py < 0 || py > 255) continue;
                for (int dz = -1; dz <= 1; dz++) {
                    for (int dx = -1; dx <= 1; dx++) {
                        int px = bx + dx, pz = bz + dz;
                        if (!world.getChunkProvider().chunkExists(px >> 4, pz >> 4)) continue;
                        Block b = world.getBlock(px, py, pz);
                        if (b != null && b.getMaterial() != Material.air) {
                            double d2 = (px + 0.5 - fx) * (px + 0.5 - fx)
                                    + (py + 0.5 - fy) * (py + 0.5 - fy)
                                    + (pz + 0.5 - fz) * (pz + 0.5 - fz);
                            double score = (world.getTileEntity(px, py, pz) != null) ? d2 * 0.75 : d2;
                            if (score < bestScore) {
                                bestScore = score;
                                bestBlock = b;
                                bestX = px; bestY = py; bestZ = pz;
                            }
                        }
                    }
                }
            }
            if (bestBlock != null) {
                bx = bestX; by = bestY; bz = bestZ;
                block = bestBlock;
            }
        }

        if (block == null || block.getMaterial() == Material.air) {
            String airJson = String.format(
                    Locale.US,
                    "{\"x\":%d,\"y\":%d,\"z\":%d,\"meta\":0,\"headlessNative\":true,\"name\":\"Air\",\"mod\":\"minecraft\",\"category\":\"block\",\"status\":\"Empty\",\"statusColor\":\"cyan\",\"progress\":-1,\"progressText\":\"\",\"euText\":\"\",\"lines\":[\"Pos: %d, %d, %d\"],\"items\":[]}",
                    bx, by, bz, bx, by, bz);
            ws.broadcast(encodeJsonFrame(WireProtocol.MSG_INSPECT_RESPONSE, airJson));
            return;
        }

        int meta = world.getBlockMetadata(bx, by, bz);
        TileEntity te = world.getTileEntity(bx, by, bz);
        String name = block.getLocalizedName();
        String modId = "minecraft";
        try {
            GameRegistry.UniqueIdentifier uid = GameRegistry.findUniqueIdentifierFor(block);
            if (uid != null && uid.modId != null) modId = uid.modId;
        } catch (Throwable ignored) {}

        String category = "block";
        String status = "Block";
        String statusColor = "cyan";
        float progress = -1.0f;
        String progressText = "";
        String euText = "";
        List<String> lines = new ArrayList<>(6);
        List<String> items = new ArrayList<>(5);

        if (te != null && (te.getClass().getName().contains("BaseMetaTileEntity") || te.getClass().getName().contains("gregtech"))) {
            category = "gt_machine";
            Object mte = getGtMetaTile(te);
            if (mte != null) {
                name = resolveMachineName(mte);
                modId = "gregtech";
            }
            boolean active = invokeCachedBool(IS_ACTIVE_CACHE, te, "isActive", false);
            int prog = invokeCachedInt(GT_PROG_CACHE, te, "getProgress", 0);
            int maxProg = invokeCachedInt(GT_MAX_PROG_CACHE, te, "getMaxProgress", 0);
            int errId = invokeCachedInt(ERROR_ID_CACHE, te, "getErrorDisplayID", 0);
            if (errId != 0) {
                status = (errId & 64) != 0 ? "Incomplete Structure"
                        : ((errId & 128) != 0 ? "Muffler Obstructed" : "Maintenance Needed");
                statusColor = (errId & 192) != 0 ? "red" : "orange";
            } else if (active || maxProg > 0) {
                status = "Active";
                statusColor = "green";
            } else {
                status = "Idle";
                statusColor = "cyan";
            }
            if (maxProg > 0) {
                progress = Math.max(0f, Math.min(1f, (float) prog / (float) maxProg));
                progressText = String.format(Locale.US, "%d%% (%.1fs left)",
                        Math.round(progress * 100f), Math.max(0f, (maxProg - prog) / 20.0f));
            }
            long storedEu = invokeCachedLong(GT_STORED_EU_CACHE, te, "getStoredEU", 0L);
            long maxEu = invokeCachedLong(GT_CAP_EU_CACHE, te, "getEUCapacity", 0L);
            long avgIn = invokeCachedLong(GT_AVG_IN_CACHE, te, "getAverageElectricInput", 0L);
            long avgOut = invokeCachedLong(GT_AVG_OUT_CACHE, te, "getAverageElectricOutput", 0L);
            if (maxEu > 0L || avgIn > 0L || avgOut > 0L) {
                String rate = avgIn > 0L ? ("+" + ModMetricAdapters.formatCompact(avgIn) + " EU/t")
                        : (avgOut > 0L ? ("-" + ModMetricAdapters.formatCompact(avgOut) + " EU/t") : "0 EU/t");
                euText = maxEu > 0L
                        ? (rate + " · " + ModMetricAdapters.formatCompact(storedEu) + " / " + ModMetricAdapters.formatCompact(maxEu) + " EU")
                        : rate;
            }
        }

        if (te != null) {
            FluidTankInfo[] tanks = readTileFluidTanks(te);
            if (tanks != null) {
                for (FluidTankInfo tank : tanks) {
                    if (tank != null && tank.fluid != null && tank.fluid.amount > 0) {
                        lines.add(String.format(Locale.US, "Fluid: %s (%s / %s L)",
                                tank.fluid.getLocalizedName(),
                                ModMetricAdapters.formatCompact(tank.fluid.amount),
                                ModMetricAdapters.formatCompact(tank.capacity)));
                        if (lines.size() >= 3) break;
                    }
                }
            }
        }

        if (te instanceof IInventory) {
            try {
                IInventory inv = (IInventory) te;
                if ("block".equals(category)) {
                    category = "storage";
                    status = "Storage";
                }
                int sz = inv.getSizeInventory();
                int used = 0;
                Map<String, Long> counts = new HashMap<>();
                for (int i = 0; i < Math.min(sz, 540); i++) {
                    ItemStack st = inv.getStackInSlot(i);
                    if (st != null && st.getItem() != null && st.stackSize > 0) {
                        used++;
                        String in = st.getDisplayName();
                        counts.put(in, Long.valueOf(counts.getOrDefault(in, Long.valueOf(0L)).longValue() + st.stackSize));
                    }
                }
                if (sz > 0) lines.add("Slots: " + used + " / " + sz + " used");
                List<Map.Entry<String, Long>> sorted = new ArrayList<>(counts.entrySet());
                sorted.sort((a, b) -> Long.compare(b.getValue().longValue(), a.getValue().longValue()));
                for (int i = 0; i < Math.min(5, sorted.size()); i++) {
                    items.add(sorted.get(i).getKey() + " ×" + sorted.get(i).getValue());
                }
            } catch (Throwable ignored) {}
        }

        ModMetricAdapters.AdaptedMetrics adapted = (te != null) ? ModMetricAdapters.extract(te, meta) : null;
        if (adapted != null) {
            category = adapted.modKind;
            if (adapted.displayNameOverride != null && !adapted.displayNameOverride.isEmpty()) {
                name = adapted.displayNameOverride;
            }
            status = adapted.status;
            statusColor = adapted.statusColor;
            progress = adapted.progress;
            progressText = adapted.progressText;
            lines.addAll(adapted.inspectLines);
            if (adapted.hasItem && adapted.itemCount > 0L && !adapted.itemName.isEmpty()) {
                items.add(adapted.itemName + " ×" + adapted.itemCount);
            }
        }

        int skyL = world.getSavedLightValue(EnumSkyBlock.Sky, bx, Math.min(255, by + 1), bz);
        int blkL = world.getSavedLightValue(EnumSkyBlock.Block, bx, Math.min(255, by + 1), bz);
        lines.add(String.format(Locale.US, "Pos: %d, %d, %d · Light %d/%d", bx, by, bz, skyL, blkL));

        StringBuilder sb = new StringBuilder(512);
        sb.append("{\"x\":").append(bx)
          .append(",\"y\":").append(by)
          .append(",\"z\":").append(bz)
          .append(",\"meta\":").append(meta)
          .append(",\"headlessNative\":true")
          .append(",\"name\":\"").append(escapeJson(name))
          .append("\",\"mod\":\"").append(escapeJson(modId))
          .append("\",\"category\":\"").append(escapeJson(category))
          .append("\",\"status\":\"").append(escapeJson(status))
          .append("\",\"statusColor\":\"").append(escapeJson(statusColor))
          .append("\",\"progress\":").append(String.format(Locale.US, "%.3f", progress))
          .append(",\"progressText\":\"").append(escapeJson(progressText))
          .append("\",\"euText\":\"").append(escapeJson(euText)).append("\"");
        if (adapted != null) {
            sb.append(",\"modKind\":\"").append(escapeJson(adapted.modKind)).append("\"")
              .append(",\"extraLabel\":\"").append(escapeJson(adapted.extraLabel)).append("\"");
        }
        sb.append(",\"lines\":[");
        for (int i = 0; i < lines.size(); i++) {
            if (i > 0) sb.append(',');
            sb.append('"').append(escapeJson(lines.get(i))).append('"');
        }
        sb.append("],\"items\":[");
        for (int i = 0; i < items.size(); i++) {
            if (i > 0) sb.append(',');
            sb.append('"').append(escapeJson(items.get(i))).append('"');
        }
        sb.append("]}");
        ws.broadcast(encodeJsonFrame(WireProtocol.MSG_INSPECT_RESPONSE, sb.toString()));
    }

    // ==================== Internal Bitset, MeshBuilder & Reflection Utilities ====================

    public static void setHaloBit(long[] bits, int hx, int hy, int hz) {
        if (hx < 0 || hx >= 18 || hy < 0 || hy >= 18 || hz < 0 || hz >= 18) return;
        int idx = (hy * 18 + hz) * 18 + hx;
        bits[idx >>> 6] |= (1L << (idx & 63));
    }

    public static boolean getHaloBit(long[] bits, int hx, int hy, int hz) {
        if (bits == null || hx < 0 || hx >= 18 || hy < 0 || hy >= 18 || hz < 0 || hz >= 18) return false;
        int idx = (hy * 18 + hz) * 18 + hx;
        return (bits[idx >>> 6] & (1L << (idx & 63))) != 0L;
    }

    private static int readNibble(byte[] nib, int voxelIdx, int def) {
        if (nib == null || (voxelIdx >> 1) >= nib.length) return def;
        int b = nib[voxelIdx >> 1] & 0xFF;
        return ((voxelIdx & 1) == 0) ? (b & 0x0F) : ((b >>> 4) & 0x0F);
    }

    private static int sampleNeighborLight(byte[] nib, int lx, int ly, int lz, int fallback, int oobDef) {
        if (lx < 0 || lx >= 16 || ly < 0 || ly >= 16 || lz < 0 || lz >= 16) {
            return Math.max(fallback, oobDef);
        }
        return readNibble(nib, (ly << 8) | (lz << 4) | lx, fallback);
    }

    private static final class ServerMeshBuilder {
        float[] verts = new float[512];
        int[] colors = new int[64];
        int vertexCount = 0;
        int[] indices = new int[256];
        int indexCount = 0;

        void addQuad(
                float x0, float y0, float z0, float u0, float v0, int c0,
                float x1, float y1, float z1, float u1, float v1, int c1,
                float x2, float y2, float z2, float u2, float v2, int c2,
                float x3, float y3, float z3, float u3, float v3, int c3,
                float nx, float ny, float nz) {
            int base = vertexCount;
            pushVert(x0, y0, z0, nx, ny, nz, u0, v0, c0);
            pushVert(x1, y1, z1, nx, ny, nz, u1, v1, c1);
            pushVert(x2, y2, z2, nx, ny, nz, u2, v2, c2);
            pushVert(x3, y3, z3, nx, ny, nz, u3, v3, c3);
            ensureIndices(6);
            indices[indexCount++] = base;
            indices[indexCount++] = base + 1;
            indices[indexCount++] = base + 2;
            indices[indexCount++] = base;
            indices[indexCount++] = base + 2;
            indices[indexCount++] = base + 3;
        }

        private void pushVert(float px, float py, float pz, float nx, float ny, float nz, float u, float v, int rgba) {
            int off = vertexCount * 8;
            if (off + 8 > verts.length) {
                verts = Arrays.copyOf(verts, verts.length * 2);
            }
            if (vertexCount + 1 > colors.length) {
                colors = Arrays.copyOf(colors, colors.length * 2);
            }
            verts[off] = px;
            verts[off + 1] = py;
            verts[off + 2] = pz;
            verts[off + 3] = nx;
            verts[off + 4] = ny;
            verts[off + 5] = nz;
            verts[off + 6] = u;
            verts[off + 7] = v;
            colors[vertexCount++] = rgba;
        }

        private void ensureIndices(int add) {
            if (indexCount + add > indices.length) {
                indices = Arrays.copyOf(indices, Math.max(indices.length * 2, indexCount + add));
            }
        }

        LayerMeshData build(byte layer) {
            return new LayerMeshData(layer, verts, colors, vertexCount, indices, indexCount);
        }
    }

    private static Object getGtMetaTile(TileEntity te) {
        Method m = findNoArgMethodCached(MTE_GETTER_CACHE, te.getClass(), "getMetaTileEntity");
        if (m == null) return null;
        try {
            return m.invoke(te);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static String resolveMachineName(Object mte) {
        if (mte == null) return "GregTech Machine";
        Method m = findNoArgMethodCached(LOCAL_NAME_CACHE, mte.getClass(), "getLocalName");
        if (m != null) {
            try {
                Object r = m.invoke(mte);
                if (r instanceof String && !((String) r).isEmpty()) return (String) r;
            } catch (Throwable ignored) {}
        }
        return mte.getClass().getSimpleName()
                .replace("GT_MetaTileEntity_", "")
                .replace("MTE", "")
                .replace('_', ' ')
                .trim();
    }

    private static String readShutdownReason(TileEntity te) {
        Method m = findNoArgMethodCached(SHUTDOWN_REASON_CACHE, te.getClass(), "getLastShutDownReason");
        if (m != null) {
            try {
                Object reason = m.invoke(te);
                if (reason != null) {
                    Object disp = reason.getClass().getMethod("getDisplayString").invoke(reason);
                    if (disp instanceof String && !((String) disp).isEmpty()) return (String) disp;
                }
            } catch (Throwable ignored) {}
        }
        return "Power Fail / Critical Shutdown";
    }

    private static FluidTankInfo[] readTileFluidTanks(TileEntity te) {
        String clsName = te.getClass().getName();
        if (clsName.contains("railcraft") && clsName.contains("Tank")) {
            try {
                Method mgrM = findNoArgMethodCached(RC_TANK_MGR_CACHE, te.getClass(), "getTankManager");
                Object mgr = mgrM != null ? mgrM.invoke(te) : null;
                if (mgr instanceof IFluidHandler) {
                    FluidTankInfo[] info = ((IFluidHandler) mgr).getTankInfo(ForgeDirection.UNKNOWN);
                    if (info != null && info.length > 0) return info;
                }
                Method tankM = findNoArgMethodCached(RC_GET_TANK_CACHE, te.getClass(), "getTank");
                Object tank = tankM != null ? tankM.invoke(te) : null;
                if (tank instanceof net.minecraftforge.fluids.IFluidTank) {
                    FluidTankInfo fi = ((net.minecraftforge.fluids.IFluidTank) tank).getInfo();
                    if (fi != null) return new FluidTankInfo[] { fi };
                }
            } catch (Throwable ignored) {}
        }
        if (te instanceof IFluidHandler) {
            IFluidHandler fh = (IFluidHandler) te;
            FluidTankInfo[] t = fh.getTankInfo(ForgeDirection.UNKNOWN);
            if (t != null && t.length > 0) return t;
            for (ForgeDirection dir : ForgeDirection.VALID_DIRECTIONS) {
                FluidTankInfo[] dt = fh.getTankInfo(dir);
                if (dt != null && dt.length > 0) return dt;
            }
        }
        return null;
    }

    private static Method findNoArgMethodCached(Map<Class<?>, Method> cache, Class<?> cls, String name) {
        Method m = cache.get(cls);
        if (m != null) return m;
        try {
            Method found = cls.getMethod(name);
            found.setAccessible(true);
            cache.put(cls, found);
            return found;
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static Field findFieldHierarchy(Class<?> cls, String name) {
        Class<?> c = cls;
        while (c != null && c != Object.class) {
            try {
                Field f = c.getDeclaredField(name);
                f.setAccessible(true);
                return f;
            } catch (NoSuchFieldException ignored) {
                c = c.getSuperclass();
            }
        }
        return null;
    }

    private static boolean invokeCachedBool(Map<Class<?>, Method> cache, Object obj, String name, boolean def) {
        Method m = findNoArgMethodCached(cache, obj.getClass(), name);
        if (m == null) return def;
        try {
            Object r = m.invoke(obj);
            return (r instanceof Boolean) ? ((Boolean) r).booleanValue() : def;
        } catch (Throwable ignored) {
            return def;
        }
    }

    private static int invokeCachedInt(Map<Class<?>, Method> cache, Object obj, String name, int def) {
        Method m = findNoArgMethodCached(cache, obj.getClass(), name);
        if (m == null) return def;
        try {
            Object r = m.invoke(obj);
            return (r instanceof Number) ? ((Number) r).intValue() : def;
        } catch (Throwable ignored) {
            return def;
        }
    }

    private static long invokeCachedLong(Map<Class<?>, Method> cache, Object obj, String name, long def) {
        Method m = findNoArgMethodCached(cache, obj.getClass(), name);
        if (m == null) return def;
        try {
            Object r = m.invoke(obj);
            return (r instanceof Number) ? ((Number) r).longValue() : def;
        } catch (Throwable ignored) {
            return def;
        }
    }

    private static int invokeSimpleInt(Object obj, String name, int def) {
        try {
            Object r = obj.getClass().getMethod(name).invoke(obj);
            return (r instanceof Number) ? ((Number) r).intValue() : def;
        } catch (Throwable ignored) {
            return def;
        }
    }

    private static byte[] encodeJsonFrame(byte msgType, String json) {
        byte[] payload = json.getBytes(StandardCharsets.UTF_8);
        ByteBuffer buf = ByteBuffer.allocate(5 + payload.length).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(msgType);
        buf.putInt(payload.length);
        buf.put(payload);
        return buf.array();
    }

    private static String formatBigEu(BigInteger val) {
        if (val == null) return "0 EU";
        double d = val.doubleValue();
        if (!Double.isFinite(d)) {
            BigDecimal scaled = new BigDecimal(val).divide(new BigDecimal("1000000000000000000"), 2, RoundingMode.HALF_UP);
            return scaled.toPlainString() + "E EU";
        }
        double abs = Math.abs(d);
        if (abs >= 1e18) return String.format(Locale.US, "%.2fE EU", d / 1e18);
        if (abs >= 1e15) return String.format(Locale.US, "%.2fP EU", d / 1e15);
        if (abs >= 1e12) return String.format(Locale.US, "%.2fT EU", d / 1e12);
        if (abs >= 1e9) return String.format(Locale.US, "%.2fG EU", d / 1e9);
        if (abs >= 1e6) return String.format(Locale.US, "%.2fM EU", d / 1e6);
        if (abs >= 1e3) return String.format(Locale.US, "%.1fk EU", d / 1e3);
        return String.format(Locale.US, "%.0f EU", d);
    }

    private static String formatSignedEuRate(long rate) {
        String sign = rate > 0 ? "+" : (rate < 0 ? "-" : "");
        double abs = Math.abs((double) rate);
        if (abs >= 1e9) return String.format(Locale.US, "%s%.2fG EU/t", sign, abs / 1e9);
        if (abs >= 1e6) return String.format(Locale.US, "%s%.2fM EU/t", sign, abs / 1e6);
        if (abs >= 1e3) return String.format(Locale.US, "%s%.1fk EU/t", sign, abs / 1e3);
        return String.format(Locale.US, "%s%d EU/t", sign, Math.abs(rate));
    }

    private static long packSubchunkKey(int cx, int cy, int cz) {
        return (((long) (cx & 0xFFFFF)) << 24) | (((long) (cz & 0xFFFFF)) << 4) | ((long) (cy & 0xF));
    }

    private static int unpackCx(long k) {
        int v = (int) ((k >>> 24) & 0xFFFFFL);
        return (v & 0x80000) != 0 ? (v | 0xFFF00000) : v;
    }

    private static int unpackCz(long k) {
        int v = (int) ((k >>> 4) & 0xFFFFFL);
        return (v & 0x80000) != 0 ? (v | 0xFFF00000) : v;
    }

    private static int unpackCy(long k) {
        return (int) (k & 0xFL);
    }

    private static int readLeInt(byte[] p, int off) {
        return (p[off] & 0xFF)
                | ((p[off + 1] & 0xFF) << 8)
                | ((p[off + 2] & 0xFF) << 16)
                | ((p[off + 3] & 0xFF) << 24);
    }

    private static int fnv1aHash(byte[] data) {
        int h = 0x811C9DC5;
        for (int i = 0; i < data.length; i++) {
            h ^= (data[i] & 0xFF);
            h *= 0x01000193;
        }
        return h;
    }

    private static String escapeJson(String s) {
        if (s == null) return "";
        StringBuilder sb = new StringBuilder(s.length() + 8);
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '\\': sb.append("\\\\"); break;
                case '"': sb.append("\\\""); break;
                case '\n': sb.append("\\n"); break;
                case '\r': sb.append("\\r"); break;
                case '\t': sb.append("\\t"); break;
                case '\b': sb.append("\\b"); break;
                case '\f': sb.append("\\f"); break;
                default:
                    if (c < 0x20) {
                        sb.append(String.format(Locale.US, "\\u%04x", (int) c));
                    } else {
                        sb.append(c);
                    }
            }
        }
        return sb.toString();
    }
}
