package com.picode.gtnhvision.engine;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.picode.gtnhvision.GTNHVisionMod;
import com.picode.gtnhvision.IGtnhVisionEngine;
import com.picode.gtnhvision.LanWebSocketServer;
import com.picode.gtnhvision.WireProtocol;
import cpw.mods.fml.common.registry.GameRegistry;
import cpw.mods.fml.relauncher.Side;
import cpw.mods.fml.relauncher.SideOnly;
import java.awt.Graphics2D;
import java.awt.image.BufferedImage;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.math.RoundingMode;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Deque;
import java.util.HashMap;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.Iterator;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.function.Consumer;
import java.util.function.Supplier;
import javax.imageio.ImageIO;
import net.minecraft.block.Block;
import net.minecraft.block.BlockChest;
import net.minecraft.block.material.Material;
import net.minecraft.init.Blocks;
import net.minecraft.inventory.IInventory;
import net.minecraft.item.Item;
import net.minecraft.item.ItemBlock;
import net.minecraft.item.ItemStack;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.GuiScreen;
import net.minecraft.client.renderer.RenderBlocks;
import net.minecraft.client.renderer.Tessellator;
import net.minecraft.client.renderer.tileentity.TileEntityRendererDispatcher;
import net.minecraft.entity.Entity;
import net.minecraft.entity.player.EntityPlayer;
import net.minecraft.nbt.NBTTagCompound;
import net.minecraft.tileentity.TileEntity;
import net.minecraft.util.IIcon;
import net.minecraft.util.MathHelper;
import net.minecraft.util.MovingObjectPosition;
import net.minecraft.util.ResourceLocation;
import net.minecraft.world.EnumSkyBlock;
import net.minecraft.world.IWorldAccess;
import net.minecraft.world.World;
import net.minecraft.world.chunk.Chunk;
import net.minecraft.world.chunk.storage.ExtendedBlockStorage;
import net.minecraftforge.client.ForgeHooksClient;
import net.minecraftforge.common.util.ForgeDirection;
import net.minecraftforge.fluids.Fluid;
import net.minecraftforge.fluids.FluidStack;
import net.minecraftforge.fluids.FluidTankInfo;
import net.minecraftforge.fluids.IFluidHandler;

/**
 * Hot-reloadable Client Capture Engine (Path A):
 * - Exports real GPU-stitched TextureMap atlas (via LaunchClassLoader callback)
 * - Captures exact RenderBlocks/ISBRH Tessellator quads + per-vertex RGB tints (GT pipes/wires/ores, biome grass/leaves)
 * - Hooks IWorldAccess for instant (<30ms) dirty-subchunk deltas
 * - Emits 0-vertex clear frames when a layer empties and 0x04 MESH_UNLOAD for far subchunks
 * - Streams 10 Hz live player beacon (0x05 ENTITY_BATCH)
 */
@SideOnly(Side.CLIENT)
public class ClientCaptureEngine implements IGtnhVisionEngine {

    private static final class BaseAnchor {
        static final BaseAnchor NONE = new BaseAnchor(false, 0, 0, 64, 0);

        final boolean pinBaseAnchor;
        final int dim;
        final int x;
        final int y;
        final int z;

        BaseAnchor(boolean pinBaseAnchor, int dim, int x, int y, int z) {
            this.pinBaseAnchor = pinBaseAnchor;
            this.dim = dim;
            this.x = x;
            this.y = y;
            this.z = z;
        }
    }

    private volatile LanWebSocketServer wsServer;
    private Supplier<byte[]> atlasFrameSupplier;
    private volatile int chunkRadius = 3;
    private volatile boolean pendingRadiusChange = false;
    private volatile boolean pendingRadiusShrinkEvict = false;
    // Immutable Pinned Base Anchor (mode bit 0x02 on 0x07 CAMERA_FOCUS): locks HD sphere & DH rings atomically
    private volatile BaseAnchor pinnedAnchor = BaseAnchor.NONE;
    private int subchunksPerFrame = 2;

    private boolean atlasExported = false;
    private final ActiveAtlasPacker atlasPacker = new ActiveAtlasPacker();
    private final ActiveAtlasPacker.AtlasSlot[] chestSlots = new ActiveAtlasPacker.AtlasSlot[12];
    private final ActiveAtlasPacker.AtlasSlot[] compartmentSlots = new ActiveAtlasPacker.AtlasSlot[6];
    private ActiveAtlasPacker.AtlasSlot doubleChestSlot = null;
    private static final String[] CHEST_SKIN_LOCATIONS = {
        "minecraft:textures/entity/chest/normal.png",       // 0
        "ironchest:textures/model/ironchest.png",           // 1
        "ironchest:textures/model/goldchest.png",           // 2
        "ironchest:textures/model/diamondchest.png",        // 3
        "ironchest:textures/model/copperchest.png",         // 4
        "ironchest:textures/model/silverchest.png",         // 5
        "minecraft:textures/entity/chest/ender.png",        // 6
        "ironchest:textures/model/crystalchest.png",        // 7
        "ironchest:textures/model/obsidianchest.png",       // 8
        "ironchest:textures/model/dirtchest.png",           // 9
        "ironchest:textures/model/darksteelchest.png",      // 10
        "ironchest:textures/model/netheritechest.png"       // 11
    };
    private static final String[] COMPARTMENT_SKIN_LOCATIONS = {
        "binniecore:textures/tile/Compartment.png",         // 0 wood
        "binniecore:textures/tile/CompartmentCopper.png",   // 1 copper
        "binniecore:textures/tile/CompartmentBronze.png",   // 2 bronze
        "binniecore:textures/tile/CompartmentIron.png",     // 3 iron
        "binniecore:textures/tile/CompartmentGold.png",     // 4 gold
        "binniecore:textures/tile/CompartmentDiamond.png"   // 5 diamond
    };
    private final Map<Long, Integer> lastFluidHashes = new HashMap<>();
    private final Map<Long, Integer> lastCropHashes = new HashMap<>();
    private final Map<Long, Integer> lastDisplayHashes = new HashMap<>();
    private final Set<Long> seenCropKeysScratch = new HashSet<>();
    private final Map<Long, Integer> lastSubchunkCaptureTick = new HashMap<>();
    private final Map<Long, long[]> deferredDirtySubchunks = new HashMap<>();
    private final Map<Long, Integer> recentBlockStates = new java.util.LinkedHashMap<Long, Integer>(640, 0.75f, true) {
        @Override
        protected boolean removeEldestEntry(Map.Entry<Long, Integer> eldest) {
            return size() > 512;
        }
    };
    private final Map<Long, int[]> subchunkBurstTracker = new HashMap<>();
    private final Map<String, Integer> lastLayerFrameHash = new HashMap<>();
    private final TesrModelExtractor tesrExtractor = new TesrModelExtractor();
    private final float[] uvScratch = new float[2];
    private final Map<Integer, Integer> blockPlaneLayersScratch = new HashMap<>(16);
    private final Set<Long> blockDoubleSidedSeenScratch = new HashSet<>(32);
    private int lastDim = Integer.MIN_VALUE;
    private int lastDiscoveryAx = Integer.MIN_VALUE;
    private int lastDiscoveryAz = Integer.MIN_VALUE;
    private int lastAlertPayloadHash = 0;
    private boolean hasEmittedAlerts = false;
    private World hookedWorld = null;
    private IWorldAccess worldAccessHook = null;
    private int tickCounter = 0;
    private long lastRenderWorldLastMs = 0L;
    private int totalTriangles = 0;
    private boolean hadClients = false;
    private long lastSeenConnectionGen = 0L;

    // Hot-reload ABI-safe cached reflection for new LanWebSocketServer methods in LaunchClassLoader
    private static volatile Method mWsGetConnGen;
    private static volatile Method mWsSendHelloToNewClients;
    private static volatile Method mWsSetFocusSubchunk;
    private static volatile Method mWsGetMaxDhRange;
    private static volatile Method mWsGetMaxDhQuality;
    private static volatile boolean wsReflectResolved = false;

    private static void ensureWsReflection(LanWebSocketServer ws) {
        if (wsReflectResolved || ws == null) return;
        wsReflectResolved = true;
        try {
            mWsGetConnGen = ws.getClass().getMethod("getConnectionGeneration");
        } catch (Throwable ignored) {}
        try {
            mWsSendHelloToNewClients = ws.getClass().getMethod("sendHelloToNewClients", byte[].class, long.class);
        } catch (Throwable ignored) {}
        try {
            mWsSetFocusSubchunk = ws.getClass().getMethod("setFocusSubchunk", int.class, int.class, int.class);
        } catch (Throwable ignored) {}
        try {
            mWsGetMaxDhRange = ws.getClass().getMethod("getMaxClientDhRange");
        } catch (Throwable ignored) {}
        try {
            mWsGetMaxDhQuality = ws.getClass().getMethod("getMaxClientDhQuality");
        } catch (Throwable ignored) {}
    }

    private int getWsMaxClientDhRange(LanWebSocketServer ws, int fallbackRange) {
        if (ws == null || !ws.hasClients()) return fallbackRange;
        ensureWsReflection(ws);
        Method m = mWsGetMaxDhRange;
        if (m != null) {
            try {
                Object r = m.invoke(ws);
                if (r instanceof Number) {
                    return Math.max(fallbackRange, ((Number) r).intValue());
                }
            } catch (Throwable ignored) {}
        }
        return fallbackRange;
    }

    private int getWsMaxClientDhQuality(LanWebSocketServer ws, int fallbackQuality) {
        if (ws == null || !ws.hasClients()) return fallbackQuality;
        ensureWsReflection(ws);
        Method m = mWsGetMaxDhQuality;
        if (m != null) {
            try {
                Object r = m.invoke(ws);
                if (r instanceof Number) {
                    return ((Number) r).intValue();
                }
            } catch (Throwable ignored) {}
        }
        return fallbackQuality;
    }

    private void updateWsFocusSubchunk(LanWebSocketServer ws, int cx, int cy, int cz) {
        if (ws == null) return;
        ensureWsReflection(ws);
        Method m = mWsSetFocusSubchunk;
        if (m != null) {
            try {
                m.invoke(ws, cx, cy, cz);
            } catch (Throwable ignored) {}
        }
    }

    private long getWsConnectionGeneration(LanWebSocketServer ws) {
        if (ws == null) return 0L;
        ensureWsReflection(ws);
        Method m = mWsGetConnGen;
        if (m != null) {
            try {
                Object r = m.invoke(ws);
                if (r instanceof Number) return ((Number) r).longValue();
            } catch (Throwable ignored) {}
        }
        return ws.hasClients() ? (hadClients ? lastSeenConnectionGen : lastSeenConnectionGen + 1L) : lastSeenConnectionGen;
    }

    private void sendHelloAtlasToNewClients(LanWebSocketServer ws, byte[] frame, long sinceSessionId) {
        if (ws == null || frame == null) return;
        ensureWsReflection(ws);
        Method m = mWsSendHelloToNewClients;
        if (m != null && sinceSessionId > 0L) {
            try {
                m.invoke(ws, frame, sinceSessionId);
                return;
            } catch (Throwable ignored) {}
        }
        ws.setHelloAtlas(frame);
    }

    // Rolling real-time server TPS/MSPT tracker (5-second window on multiplayer; exact tickTimeArray in integrated server)
    private static final int TPS_WINDOW = 20;
    private final long[] tpsWorldTicks = new long[TPS_WINDOW];
    private final long[] tpsWallNanos = new long[TPS_WINDOW];
    private int tpsSampleCount = 0;
    private int tpsSampleCursor = 0;
    private long lastObservedWorldTime = Long.MIN_VALUE;
    private float measuredTps = 20.0f;
    private float measuredMspt = 12.0f;

    // Cached reflection handles used ONLY for explicitly user-assigned Custom GUI block polls (`pollBlocks`)
    private static final Map<Class<?>, Method> GT_STORED_EU_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_CAP_EU_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_AVG_IN_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_AVG_OUT_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_PROG_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_MAX_PROG_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_ACTIVE_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> LSC_GET_STORED_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> LSC_GET_CAP_CACHE = new HashMap<>();
    private static final Map<Class<?>, Field> LSC_IN_LAST_CACHE = new HashMap<>();
    private static final Map<Class<?>, Field> LSC_OUT_LAST_CACHE = new HashMap<>();
    private final ConcurrentLinkedQueue<int[][]> pendingWidgetPollRequests = new ConcurrentLinkedQueue<>();

    private final Deque<long[]> captureQueue = new ArrayDeque<>();
    private final Set<Long> queuedKeys = new HashSet<>();
    private final Set<Long> loadedSubchunks = new HashSet<>();
    // Tracks which RenderLayers were emitted for each packed (cx, cy, cz) so empty layers get cleared
    private final Map<Long, Set<Byte>> emittedLayers = new HashMap<>();
    private final Map<String, Integer> layerTriCounts = new HashMap<>();
    private final Map<Block, Byte> blockModLayerCache = new IdentityHashMap<>();
    private static final Map<Class<?>, Method> META_ID_GETTER_CACHE = new HashMap<>();
    private final ConcurrentLinkedQueue<double[]> pendingInspectRequests = new ConcurrentLinkedQueue<>();
    private final ConcurrentLinkedQueue<String[]> pendingValidateRequests = new ConcurrentLinkedQueue<>();
    private static final Map<Class<?>, Method> RC_TANK_MGR_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> RC_GET_TANK_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_REAL_CAP_CACHE = new HashMap<>();
    private final WailaCaptureEngine waila = new WailaCaptureEngine();
    private final WailaNbtPoller wailaNbtPoller = new WailaNbtPoller();
    private final DistantHorizonsLodEngine dhLodEngine = new DistantHorizonsLodEngine();

    @Override
    public void start(
            int port,
            int chunkRadius,
            int subchunksPerFrame,
            int rescanIntervalTicks,
            Supplier<byte[]> atlasFrameSupplier) {
        // Default to radius 3 (7x7 circular render sphere = 37 chunks) honoring gtnhvision.cfg up to 4; expandable up to 5 via 0x07 CAMERA_FOCUS
        this.chunkRadius = Math.max(1, Math.min(4, chunkRadius));
        this.subchunksPerFrame = subchunksPerFrame;
        this.atlasFrameSupplier = atlasFrameSupplier;
        this.lastSeenConnectionGen = 0L;
        this.hadClients = false;
        this.wailaNbtPoller.attachWailaEngine(this.waila);
        this.wsServer = new LanWebSocketServer(port);
        try {
            Method m = LanWebSocketServer.class.getMethod("setIncomingBinaryHandler", Consumer.class);
            m.invoke(this.wsServer, (Consumer<byte[]>) this::onIncomingClientBinary);
        } catch (Throwable ignored) {}
        this.wsServer.start();
        GTNHVisionMod.LOG.info(
                "ClientCaptureEngine v2 started (port={}, radius={}, vertexColors+IWorldAccess+Unload+Beacon+Inspect)",
                port,
                this.chunkRadius);
    }

    @Override
    public void stop() {
        // P1-1.5: Stop WebSocket server FIRST so no incoming WS thread invokes engine/DH methods during teardown
        LanWebSocketServer ws = this.wsServer;
        this.wsServer = null;
        if (ws != null) {
            ws.stop();
        }
        wailaNbtPoller.shutdown();
        waila.shutdown();
        dhLodEngine.shutdown();
        detachWorldAccess();
        clearWorldTrackingMaps();
        lastDim = Integer.MIN_VALUE;
        hadClients = false;
        lastSeenConnectionGen = 0L;
        atlasExported = false;
    }

    private void unloadAllLoadedSubchunks(int unloadDim) {
        if (unloadDim == Integer.MIN_VALUE || loadedSubchunks.isEmpty()) return;
        LanWebSocketServer ws = this.wsServer;
        if (ws == null) return;
        for (Long kObj : loadedSubchunks) {
            long k = kObj.longValue();
            ws.broadcast(encodeMeshUnloadLocal((byte) 0, unloadDim, unpackCx(k), unpackCy(k), unpackCz(k)));
        }
    }

    private void clearWorldTrackingMaps() {
        captureQueue.clear();
        queuedKeys.clear();
        loadedSubchunks.clear();
        emittedLayers.clear();
        layerTriCounts.clear();
        lastFluidHashes.clear();
        lastCropHashes.clear();
        lastDisplayHashes.clear();
        lastSubchunkCaptureTick.clear();
        deferredDirtySubchunks.clear();
        recentBlockStates.clear();
        subchunkBurstTracker.clear();
        lastLayerFrameHash.clear();
        pendingInspectRequests.clear();
        pendingValidateRequests.clear();
        pendingWidgetPollRequests.clear();
        tpsSampleCount = 0;
        tpsSampleCursor = 0;
        lastObservedWorldTime = Long.MIN_VALUE;
        totalTriangles = 0;
    }

    @Override
    public void onServerTick() {}

    @Override
    public void onClientTick() {
        LanWebSocketServer ws = this.wsServer;
        if (ws == null) return;
        Minecraft mc = Minecraft.getMinecraft();
        if (mc == null || mc.theWorld == null || mc.thePlayer == null) {
            if (hookedWorld != null || lastDim != Integer.MIN_VALUE || atlasExported || !loadedSubchunks.isEmpty()) {
                detachWorldAccess();
                waila.cancel();
                wailaNbtPoller.clearCache();
                dhLodEngine.onDimensionChanged(ws);
                unloadAllLoadedSubchunks(lastDim);
                ws.clearCache();
                clearWorldTrackingMaps();
                lastDim = Integer.MIN_VALUE;
                if (atlasExported) {
                    atlasExported = false;
                    atlasPacker.reset();
                }
            }
            return;
        }
        tickCounter++;

        int dim = mc.theWorld.provider.dimensionId;
        boolean dimChanged = false;
        if (dim != lastDim || mc.theWorld != hookedWorld) {
            boolean sameDimNewWorld = (mc.theWorld != hookedWorld && dim == lastDim && !loadedSubchunks.isEmpty());
            detachWorldAccess();
            waila.cancel();
            wailaNbtPoller.clearCache();
            dhLodEngine.onDimensionChanged(ws);
            if (sameDimNewWorld) {
                unloadAllLoadedSubchunks(lastDim);
            }
            dimChanged = (lastDim != Integer.MIN_VALUE && dim != lastDim);
            lastDim = dim;
            ws.clearCache();
            clearWorldTrackingMaps();
            attachWorldAccess(mc.theWorld);
        }

        // Sample live server tick rate every 5 ticks (~250ms) so TPS/MSPT tracks real server load smoothly
        if (tickCounter % 5 == 0) {
            updateLiveServerTps(mc.theWorld);
        }
        if (atlasExported && tickCounter % 20 == 0) {
            atlasPacker.trimSourceAtlasIfIdle(tickCounter);
        }

        if (!ws.hasClients()) {
            if (hadClients) {
                hadClients = false;
                lastSeenConnectionGen = getWsConnectionGeneration(ws);
                dhLodEngine.onAllClientsDisconnected();
            }
            waila.cancel();
            // Background pre-warm DH LOD cache while playing so entering 1:1 on Vision Pro is instant (<150ms)!
            if (tickCounter % 40 == 0) {
                int pwx = MathHelper.floor_double(mc.thePlayer.posX);
                int pwz = MathHelper.floor_double(mc.thePlayer.posZ);
                BaseAnchor anchor = this.pinnedAnchor;
                boolean useBase = anchor.pinBaseAnchor && dim == anchor.dim;
                dhLodEngine.prewarmOnWorldJoin(
                        mc.theWorld,
                        dim,
                        useBase ? anchor.x : pwx,
                        useBase ? anchor.z : pwz,
                        chunkRadius,
                        loadedSubchunks);
            }
            return;
        }
        long currentConnGen = getWsConnectionGeneration(ws);
        long prevConnGen = lastSeenConnectionGen;
        boolean justConnected = !hadClients;
        boolean newClientJoined = justConnected || (currentConnGen > prevConnGen);
        hadClients = true;
        if (currentConnGen > lastSeenConnectionGen) {
            lastSeenConnectionGen = currentConnGen;
        }

        int px = MathHelper.floor_double(mc.thePlayer.posX);
        int py = MathHelper.floor_double(mc.thePlayer.posY);
        int pz = MathHelper.floor_double(mc.thePlayer.posZ);
        BaseAnchor anchor = this.pinnedAnchor;
        boolean basePinnedNow = anchor.pinBaseAnchor && dim == anchor.dim;
        int ax = basePinnedNow ? anchor.x : px;
        int ay = basePinnedNow ? anchor.y : py;
        int az = basePinnedNow ? anchor.z : pz;
        updateWsFocusSubchunk(ws, ax >> 4, Math.max(0, Math.min(15, ay >> 4)), az >> 4);

        // 1. Live Player Beacon + Crosshair Target Block at 10 Hz (every 2 ticks) — encoded locally for 100% hot-reload safety
        if (newClientJoined || dimChanged || tickCounter % 2 == 0) {
            MovingObjectPosition mop = mc.objectMouseOver;
            boolean hasLook = mop != null && mop.typeOfHit == MovingObjectPosition.MovingObjectType.BLOCK;
            int lx = hasLook ? mop.blockX : 0;
            int ly = hasLook ? mop.blockY : 0;
            int lz = hasLook ? mop.blockZ : 0;
            ws.broadcast(encodePlayerBeaconLocal(
                    dim,
                    (float) mc.thePlayer.posX,
                    (float) mc.thePlayer.posY,
                    (float) mc.thePlayer.posZ,
                    mc.thePlayer.rotationYaw,
                    hasLook, lx, ly, lz));
        }

        // 2. Discover newly entered chunks & evict far chunks immediately on connect/dim-change/radius-change/teleport (>32 blk), then every 20 ticks (1s)
        boolean radiusChangedNow = pendingRadiusChange;
        if (radiusChangedNow) pendingRadiusChange = false;
        long dAx = (long) ax - (long) lastDiscoveryAx;
        long dAz = (long) az - (long) lastDiscoveryAz;
        boolean teleportedSameDim = (lastDiscoveryAx == Integer.MIN_VALUE) || (dAx * dAx + dAz * dAz > 1024L);
        if (newClientJoined || dimChanged || radiusChangedNow || teleportedSameDim || tickCounter % 20 == 0) {
            lastDiscoveryAx = ax;
            lastDiscoveryAz = az;
            // ONLY stream a fresh 0x01 HELLO_ATLAS to newly joined client(s) when tiles grew;
            // NEVER re-broadcast 0x01 to healthy existing sessions (0x0C already patches them without stalling GPU!).
            if (newClientJoined && atlasExported && atlasPacker.isAtlasDirtyForNewClients()) {
                byte[] freshHello = atlasPacker.encodeFullHelloAtlasFrame("GTNH 2.9.0 (Live Client)");
                if (freshHello != null) {
                    sendHelloAtlasToNewClients(ws, freshHello, prevConnGen);
                }
            }
            enqueueNewNearbySubchunks(mc.theWorld, ax, ay, az);
            evictFarSubchunks(dim, ax >> 4, az >> 4);
            scanFluidChanges(mc.theWorld, ax >> 4, az >> 4);
            scanDisplayTileChanges(mc.theWorld, ax >> 4, az >> 4);

            String dimName = resolveDimensionName(mc.theWorld, dim);
            String envFields = sampleEnvironmentFieldsJson(mc.theWorld, px, py, pz);
            String json = String.format(
                    Locale.US,
                    "{\"world\":\"GTNH 2.9.0 (Live Client)\",\"mode\":\"client-v3-active-atlas\",\"dim\":%d,\"dimName\":\"%s\",\"tps\":%.1f,\"mspt\":%.1f,\"nearSubchunks\":%d,\"dhTiles\":%d,\"totalTriangles\":%d,\"originX\":%d,\"originY\":%d,\"originZ\":%d%s}",
                    dim,
                    escapeJson(dimName),
                    measuredTps,
                    measuredMspt,
                    loadedSubchunks.size(),
                    dhLodEngine.getActiveTileCount(),
                    totalTriangles,
                    px,
                    py,
                    pz,
                    envFields);
            ws.broadcast(WireProtocol.encodeTelemetryJson(json));
        }

        // 2a. Drain deferred dirty subchunks EVERY tick (zero 250ms polling stall!) respecting per-entry readyTick
        if (!deferredDirtySubchunks.isEmpty()) {
            Iterator<Map.Entry<Long, long[]>> dit = deferredDirtySubchunks.entrySet().iterator();
            while (dit.hasNext()) {
                Map.Entry<Long, long[]> de = dit.next();
                long[] c = de.getValue();
                long readyTick = c.length > 4 ? c[4] : 0L;
                if (tickCounter >= readyTick) {
                    dit.remove();
                    if (queuedKeys.add(de.getKey())) {
                        captureQueue.addFirst(new long[] {c[0], c[1], c[2], c[3]});
                    }
                }
            }
        }

        // 2b. Fast 5 Hz CropsNH state watcher: TileEntityCropsNH.onDataPacket calls
        // RenderGlobal.markBlockForRenderUpdate directly (bypassing World/IWorldAccess!),
        // so polling TileEntityCropSticks every 4 ticks (~200ms) guarantees live updates on
        // seed place, seed break/harvest, cross-crop toggle, sickness, and every growth stage!
        if (tickCounter % 4 == 0) {
            scanCropChanges(mc.theWorld, ax >> 4, az >> 4);
        }

        // 2c. Live animated textures (water, lava, flowing pipe fluids, active GTNH machines, conduits) at ~2.5 Hz
        // (eliminates GPU full-atlas blit contention on Vision Pro while keeping water/lava/machines lively!)
        if (atlasExported && tickCounter % 8 == 0) {
            atlasPacker.tickAnimations();
            byte[] animPatch = atlasPacker.drainPendingPatchFrame();
            if (animPatch != null) {
                wsServer.broadcast(animPatch);
            }
        }

        // 3. Scan loaded GregTech machines & multiblocks for maintenance / fault beacons on connect & every 40 ticks (2s)
        if (newClientJoined || dimChanged || tickCounter % 40 == 0) {
            scanAndBroadcastAlertBeacons(mc.theWorld, newClientJoined || dimChanged);
        }

        // 4. Process VR Tap-to-Inspect / validate / widget-poll queues with strict per-tick cap (zero DoS freeze!)
        int budget = 8;
        double[] req;
        while (budget-- > 0 && (req = pendingInspectRequests.poll()) != null) {
            if (req.length == 0) {
                waila.cancelPrimary();
            } else if (req.length >= 4 && ((int) req[3]) != dim) {
                // P1-1.9: Drop stale inspect request targeting another dimension
            } else {
                handleInspectRequest(mc.theWorld, req[0], req[1], req[2]);
            }
        }
        waila.pollRemoteNbt();

        // 4b. Process persisted locked-element validity checks without disturbing the primary WAILA stream
        int vBudget = 8;
        String[] vReq;
        while (vBudget-- > 0 && (vReq = pendingValidateRequests.poll()) != null) {
            handleValidateRequest(mc.theWorld, vReq);
        }

        // 4c. Process explicit user-assigned Custom GUI block metric polls (Railcraft/IFluidHandler + server-safe WAILA NBT)
        wailaNbtPoller.onTickBegin();
        int pBudget = 4;
        int[][] pollBatch;
        while (pBudget-- > 0 && (pollBatch = pendingWidgetPollRequests.poll()) != null) {
            handleWidgetPollBatch(mc.theWorld, pollBatch);
        }

        // 5. Phase 3 Distant Horizons multi-ring LOD streaming (strictly off-tick; active ONLY in 1:1 Immersive mode!)
        if (newClientJoined) {
            if (justConnected) {
                dhLodEngine.sendBlockAtlasIfPresent(ws);
                if (dhLodEngine.isDhEnabled()) {
                    dhLodEngine.replayCachedTiles(ws);
                }
            } else {
                // 2nd client or Wi-Fi reconnect while stale session is still open: unicast ONLY to new session(s)!
                if (dhLodEngine.isDhEnabled()) {
                    dhLodEngine.replayCachedTilesToNewClients(ws, prevConnGen);
                } else {
                    dhLodEngine.sendBlockAtlasToNewClients(ws, prevConnGen);
                }
            }
        }
        dhLodEngine.onClientTick(mc.theWorld, dim, ax, az, chunkRadius, loadedSubchunks, ws);
        if (!dhLodEngine.isDhEnabled() && tickCounter % 40 == 0) {
            dhLodEngine.prewarmOnWorldJoin(mc.theWorld, dim, ax, az, chunkRadius, loadedSubchunks);
        }

        // 6. Minimized / unfocused window fallback: if Minecraft's render loop is throttled (< ~8 FPS) while the user
        //    is wearing Vision Pro, keep draining near subchunks directly on the 20 Hz Client tick thread (zero GL calls!).
        if (atlasExported && !captureQueue.isEmpty() && (System.currentTimeMillis() - lastRenderWorldLastMs) > 120L) {
            drainCaptureQueue(mc);
        }
    }

    @Override
    public void onRenderTick() {
        waila.onRender();
    }

    @Override
    public void onRenderWorldLast() {
        if (wsServer == null || !wsServer.hasClients()) return;
        Minecraft mc = Minecraft.getMinecraft();
        if (mc == null || mc.theWorld == null || mc.thePlayer == null) return;

        if (!atlasExported) {
            boolean initOk = tryInitAtlasFromRawPixels(mc);
            if (!initOk) {
                byte[] rawAtlasFrame = atlasFrameSupplier != null ? atlasFrameSupplier.get() : null;
                initOk = rawAtlasFrame != null && atlasPacker.initializeFromHelloFrame(mc, rawAtlasFrame);
            }
            if (initOk) {
                // Capture the stitched item TextureMap once on the render thread so Storage Drawers,
                // JABBA Barrels, Draconic PlacedItems, AE2 Monitors & Tinkers racks render authentic item icons!
                atlasPacker.initializeItemAtlas(mc);
                for (int slot = 0; slot < CHEST_SKIN_LOCATIONS.length; slot++) {
                    chestSlots[slot] = atlasPacker.ensureResourceTexture(mc, CHEST_SKIN_LOCATIONS[slot]);
                }
                for (int slot = 0; slot < COMPARTMENT_SKIN_LOCATIONS.length; slot++) {
                    compartmentSlots[slot] = atlasPacker.ensureResourceTexture(mc, COMPARTMENT_SKIN_LOCATIONS[slot]);
                }
                doubleChestSlot = atlasPacker.ensureResourceTexture(mc, "minecraft:textures/entity/chest/normal_double.png");
                // Drain initial patches already baked into the full HELLO_ATLAS PNG so we don't send them twice
                while (atlasPacker.drainPendingPatchFrame() != null) {}
                byte[] compactHello = atlasPacker.encodeFullHelloAtlasFrame("GTNH 2.9.0 (Live Client)");
                if (compactHello != null) {
                    wsServer.setHelloAtlas(compactHello);
                    atlasExported = true;
                }
            } else {
                return;
            }
        }

        lastRenderWorldLastMs = System.currentTimeMillis();
        drainCaptureQueue(mc);
    }

    private void drainCaptureQueue(Minecraft mc) {
        if (captureQueue.isEmpty() || mc == null || mc.theWorld == null || mc.thePlayer == null) return;
        int curDim = mc.theWorld.provider.dimensionId;
        BaseAnchor anchor = this.pinnedAnchor;
        boolean basePinnedNow = anchor.pinBaseAnchor && curDim == anchor.dim;
        int pcx = (basePinnedNow ? anchor.x : MathHelper.floor_double(mc.thePlayer.posX)) >> 4;
        int pcz = (basePinnedNow ? anchor.z : MathHelper.floor_double(mc.thePlayer.posZ)) >> 4;
        int r = chunkRadius;
        int maxDistSq = (r + 1) * (r + 1) + 2;

        // Adaptive burst budget: 6.5 ms / up to 14 subchunks during initial load or radius expansion (>12 queued),
        // dropping back to 2.5 ms / 6 subchunks for steady-state block edits so Minecraft FPS stays silky!
        boolean burstMode = captureQueue.size() > 12;
        long startNs = System.nanoTime();
        long budgetNs = burstMode ? 6_500_000L : 2_500_000L;
        int maxCount = Math.max(burstMode ? 14 : 6, subchunksPerFrame);
        int done = 0;
        while (done < maxCount && !captureQueue.isEmpty()) {
            long[] coords = captureQueue.pollFirst();
            if (coords == null) break;
            int dim = (int) coords[0];
            int cx = (int) coords[1];
            int cy = (int) coords[2];
            int cz = (int) coords[3];
            queuedKeys.remove(packKey(cx, cy, cz));
            int dx = cx - pcx;
            int dz = cz - pcz;
            if (dim == curDim && (dx * dx + dz * dz <= maxDistSq)) {
                captureSubchunk(mc.theWorld, dim, cx, cy, cz);
                done++;
            }
            if (System.nanoTime() - startNs >= budgetNs) {
                break;
            }
        }
        // Broadcast any newly allocated active atlas tiles IMMEDIATELY before/alongside the new meshes!
        LanWebSocketServer ws = this.wsServer;
        byte[] patch;
        while (ws != null && (patch = atlasPacker.drainPendingPatchFrame()) != null) {
            ws.broadcast(patch);
        }
    }

    private void attachWorldAccess(World world) {
        hookedWorld = world;
        worldAccessHook = new IWorldAccess() {
            @Override
            public void markBlockForUpdate(int x, int y, int z) {
                onWorldBlockNotify(world, x, y, z);
            }

            @Override
            public void markBlockForRenderUpdate(int x, int y, int z) {
                onWorldBlockNotify(world, x, y, z);
            }

            @Override
            public void markBlockRangeForRenderUpdate(int x0, int y0, int z0, int x1, int y1, int z1) {
                int dim = world.provider.dimensionId;
                int cxa = x0 >> 4, cxb = x1 >> 4;
                int cya = Math.max(0, y0 >> 4), cyb = Math.min(15, y1 >> 4);
                int cza = z0 >> 4, czb = z1 >> 4;
                boolean singleBlock = (x1 - x0 <= 2 && y1 - y0 <= 2 && z1 - z0 <= 2);
                for (int cx = cxa; cx <= cxb; cx++) {
                    for (int cz = cza; cz <= czb; cz++) {
                        for (int cy = cya; cy <= cyb; cy++) {
                            markDirtyPriority(dim, cx, cy, cz, singleBlock);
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

    /**
     * Distinguishes real player block place/break/meta changes (~50 ms interactive fast-path!)
     * from noisy background TileEntity ticks (auto-throttled per subchunk so machines never lag).
     * Also marks touching neighbor subchunks when an edit lands on a 0/15 subchunk edge.
     */
    private void onWorldBlockNotify(World world, int x, int y, int z) {
        if (world == null || y < 0 || y > 255 || wsServer == null || !wsServer.hasClients()) return;
        int dim = world.provider.dimensionId;
        int cx = x >> 4, cy = y >> 4, cz = z >> 4;

        boolean interactive = false;
        try {
            Block b = world.getBlock(x, y, z);
            int meta = world.getBlockMetadata(x, y, z);
            int state = (Block.getIdFromBlock(b) << 4) | (meta & 0xF);
            long posKey = (((long) (x & 0x3FFFFFF)) << 38)
                    | (((long) (z & 0x3FFFFFF)) << 12)
                    | (y & 0xFFFL);
            Integer prevState = recentBlockStates.put(posKey, state);
            if (prevState == null || prevState != state) {
                interactive = true;
            }
            Minecraft mc = Minecraft.getMinecraft();
            if (!interactive && mc != null && mc.thePlayer != null && mc.thePlayer.isSwingInProgress) {
                double dx = mc.thePlayer.posX - (x + 0.5);
                double dy = mc.thePlayer.posY - (y + 0.5);
                double dz = mc.thePlayer.posZ - (z + 0.5);
                if (dx * dx + dy * dy + dz * dz <= 64.0) {
                    interactive = true;
                }
            }
        } catch (Throwable ignored) {}

        markDirtyPriority(dim, cx, cy, cz, interactive);

        // If a real block change occurred on a subchunk boundary, mark the touching neighbor subchunk too
        // so newly exposed / occluded faces across the 16-block border update instantly!
        if (interactive) {
            int lx = x & 15, ly = y & 15, lz = z & 15;
            if (lx == 0) markDirtyPriority(dim, cx - 1, cy, cz, true);
            else if (lx == 15) markDirtyPriority(dim, cx + 1, cy, cz, true);
            if (ly == 0 && cy > 0) markDirtyPriority(dim, cx, cy - 1, cz, true);
            else if (ly == 15 && cy < 15) markDirtyPriority(dim, cx, cy + 1, cz, true);
            if (lz == 0) markDirtyPriority(dim, cx, cy, cz - 1, true);
            else if (lz == 15) markDirtyPriority(dim, cx, cy, cz + 1, true);
        }
    }

    private void markDirtyPriority(int dim, int cx, int cy, int cz) {
        markDirtyPriority(dim, cx, cy, cz, false);
    }

    private void markDirtyPriority(int dim, int cx, int cy, int cz, boolean interactive) {
        if (cy < 0 || cy > 15 || wsServer == null || !wsServer.hasClients()) return;
        Minecraft mc = Minecraft.getMinecraft();
        if (mc == null || mc.thePlayer == null) return;
        BaseAnchor anchor = this.pinnedAnchor;
        boolean basePinnedNow = anchor.pinBaseAnchor && dim == anchor.dim;
        int pcx = (basePinnedNow ? anchor.x : MathHelper.floor_double(mc.thePlayer.posX)) >> 4;
        int pcz = (basePinnedNow ? anchor.z : MathHelper.floor_double(mc.thePlayer.posZ)) >> 4;
        int r = chunkRadius;
        int ddx = cx - pcx;
        int ddz = cz - pcz;
        if (ddx * ddx + ddz * ddz > r * r + 1) {
            return;
        }
        long k = packKey(cx, cy, cz);
        int lastTick = lastSubchunkCaptureTick.getOrDefault(k, -1000);
        int cooldown;
        if (interactive) {
            // Real block place/break: 1-tick (50ms) fast-path! Never blocked by background machine spam!
            cooldown = 1;
        } else {
            // Adaptive anti-spam for background TE updates: crisp 3 ticks (150ms) normally,
            // auto-backing off to 14 ticks (700ms) ONLY if this exact subchunk is spamming 4+ times in 2s!
            int[] burst = subchunkBurstTracker.get(k);
            if (burst == null || tickCounter - burst[0] > 40) {
                burst = new int[] {tickCounter, 1};
                subchunkBurstTracker.put(k, burst);
                cooldown = 3;
            } else {
                burst[1]++;
                cooldown = (burst[1] >= 4) ? 14 : 3;
            }
        }

        if (tickCounter - lastTick < cooldown) {
            long readyTick = (long) lastTick + cooldown;
            long[] existing = deferredDirtySubchunks.get(k);
            // If an interactive edit arrives while a slow background defer is pending, pull readyTick forward!
            if (existing == null || readyTick < existing[4]) {
                deferredDirtySubchunks.put(k, new long[] {dim, cx, cy, cz, readyTick});
            }
            return;
        }
        deferredDirtySubchunks.remove(k);
        if (queuedKeys.add(k)) {
            captureQueue.addFirst(new long[] {dim, cx, cy, cz});
        }
    }

    private void enqueueNewNearbySubchunks(World world, int px, int py, int pz) {
        int pcx = px >> 4;
        int pcy = Math.max(0, Math.min(15, py >> 4));
        int pcz = pz >> 4;
        int dim = world.provider.dimensionId;
        int r = chunkRadius;
        int maxRadiusSq = r * r + 1;
        List<long[]> candidates = new ArrayList<>();
        for (int dz = -r; dz <= r; dz++) {
            for (int dx = -r; dx <= r; dx++) {
                // Smooth circular/spherical chunk silhouette around the player (cuts jagged square corners ~25% for locked 90 fps)
                if (dx * dx + dz * dz > maxRadiusSq) continue;
                int cx = pcx + dx;
                int cz = pcz + dz;
                // Wait until this chunk AND its 4 cardinal neighbors exist so newly streamed multiplayer chunks
                // never capture with pitch-black unlit borders, missing face culling, or half-synced TileEntities!
                if (!world.blockExists(cx << 4, 64, cz << 4)
                        || !world.blockExists((cx + 1) << 4, 64, cz << 4)
                        || !world.blockExists((cx - 1) << 4, 64, cz << 4)
                        || !world.blockExists(cx << 4, 64, (cz + 1) << 4)
                        || !world.blockExists(cx << 4, 64, (cz - 1) << 4)) {
                    continue;
                }
                Chunk chunk = world.getChunkFromChunkCoords(cx, cz);
                if (chunk == null || chunk.isEmpty()) continue;
                ExtendedBlockStorage[] storage = chunk.getBlockStorageArray();
                if (storage == null) continue;
                // C4 fix: Capture the FULL vertical column (0..15) sorted closest-first by 3D distSq so:
                // 1) Immediate room/machines around the player STILL stream first in <0.3s,
                // 2) Flying >32 blocks above ground over a skybridge/canopy NEVER punches 16x16 ground void holes via 2D nearChunkOccupancy,
                // 3) Tabletop Diorama Y-slicer gets 100% basement-to-tower vertical fidelity (solid buried stone skips in <0.15ms / 0 verts!).
                int minCy = 0;
                int maxCy = storage.length - 1;
                for (int cy = minCy; cy <= maxCy; cy++) {
                    if (storage[cy] != null && !storage[cy].isEmpty()) {
                        long k = packKey(cx, cy, cz);
                        if (!loadedSubchunks.contains(k) && queuedKeys.add(k)) {
                            int dy = cy - pcy;
                            long distSq = (long) dx * dx + (long) dz * dz + (long) dy * dy;
                            candidates.add(new long[] {dim, cx, cy, cz, distSq});
                        }
                    }
                }
            }
        }
        // Sort closest-first so the room & machines right around you appear first in < 0.5s
        candidates.sort((a, b) -> Long.compare(a[4], b[4]));
        for (long[] c : candidates) {
            captureQueue.addLast(new long[] {c[0], c[1], c[2], c[3]});
        }
    }

    private void evictFarSubchunks(int dim, int pcx, int pcz) {
        int r = chunkRadius;
        boolean tightEvict = pendingRadiusShrinkEvict;
        if (tightEvict) pendingRadiusShrinkEvict = false;
        // Exact circular boundary when the user shrinks render radius; +1 chunk hysteresis buffer while walking
        int maxDistSq = tightEvict ? (r * r + 1) : ((r + 1) * (r + 1) + 2);
        Iterator<Long> it = loadedSubchunks.iterator();
        while (it.hasNext()) {
            long k = it.next();
            int cx = unpackCx(k);
            int cy = unpackCy(k);
            int cz = unpackCz(k);
            int dx = cx - pcx;
            int dz = cz - pcz;
            if (dx * dx + dz * dz > maxDistSq) {
                it.remove();
                lastSubchunkCaptureTick.remove(k);
                subchunkBurstTracker.remove(k);
                deferredDirtySubchunks.remove(k);
                Set<Byte> layers = emittedLayers.remove(k);
                byte[] unloadFrame = encodeMeshUnloadLocal((byte) 0, dim, cx, cy, cz);
                if (layers != null && !layers.isEmpty()) {
                    for (byte l : layers) {
                        String key = dim + ":" + cx + ":" + cy + ":" + cz + ":" + l;
                        Integer old = layerTriCounts.remove(key);
                        if (old != null) totalTriangles = Math.max(0, totalTriangles - old);
                        lastLayerFrameHash.remove(key);
                        // Remove cached layer key without spamming duplicate 0x04 frames per layer
                        wsServer.removeAndBroadcastSubchunk(key, null);
                    }
                }
                wsServer.broadcast(unloadFrame);
            }
        }
    }

    private void captureSubchunk(World world, int dim, int cx, int cy, int cz) {
        Tessellator tess = Tessellator.instance;
        if (tess.isDrawing) {
            return;
        }

        RenderBlocks rb = new RenderBlocks(world);
        int baseX = cx << 4;
        int baseY = cy << 4;
        int baseZ = cz << 4;

        Map<Byte, MeshBuilder> builders = new HashMap<>();

        for (int ly = 0; ly < 16; ly++) {
            int wy = baseY + ly;
            for (int lz = 0; lz < 16; lz++) {
                int wz = baseZ + lz;
                for (int lx = 0; lx < 16; lx++) {
                    int wx = baseX + lx;
                    Block block = world.getBlock(wx, wy, wz);
                    if (block == null || block.getMaterial() == Material.air) {
                        continue;
                    }
                    // Fast 6-neighbor occlusion skip: completely buried opaque blocks (or interior Fancy leaves) emit 0 visible faces
                    if (block.isOpaqueCube()
                            && world.getBlock(wx + 1, wy, wz).isOpaqueCube()
                            && world.getBlock(wx - 1, wy, wz).isOpaqueCube()
                            && world.getBlock(wx, wy + 1, wz).isOpaqueCube()
                            && world.getBlock(wx, wy - 1, wz).isOpaqueCube()
                            && world.getBlock(wx, wy, wz + 1).isOpaqueCube()
                            && world.getBlock(wx, wy, wz - 1).isOpaqueCube()) {
                        continue;
                    }
                    if (block.getMaterial() == Material.leaves
                            && isOpaqueOrLeaves(world.getBlock(wx + 1, wy, wz))
                            && isOpaqueOrLeaves(world.getBlock(wx - 1, wy, wz))
                            && isOpaqueOrLeaves(world.getBlock(wx, wy + 1, wz))
                            && isOpaqueOrLeaves(world.getBlock(wx, wy - 1, wz))
                            && isOpaqueOrLeaves(world.getBlock(wx, wy, wz + 1))
                            && isOpaqueOrLeaves(world.getBlock(wx, wy, wz - 1))) {
                        continue;
                    }

                    int blockMeta = world.getBlockMetadata(wx, wy, wz);
                    TileEntity te = block.hasTileEntity(blockMeta) ? world.getTileEntity(wx, wy, wz) : null;
                    // Draconic Evolution PlacedItem returns a dummy glass break-particle icon and has no ISBRH geometry:
                    // intercept BEFORE ISBRH/fallback so it ALWAYS renders the actual placed item/block, never a glass pane!
                    if (te != null && te.getClass().getName().endsWith(".TilePlacedItem")) {
                        emitDraconicPlacedItem(Minecraft.getMinecraft(), world, te, wx, wy, wz, baseX, baseY, baseZ, builders);
                        continue;
                    }

                    byte layer = classifyBlockLayer(world, block, te, wx, wy, wz);
                    MeshBuilder mb = builders.computeIfAbsent(layer, k -> new MeshBuilder());
                    boolean isEmissiveLayer = (layer == WireProtocol.LAYER_EMISSIVE);
                    boolean isDoubleSidedLayer = (layer == WireProtocol.LAYER_CUTOUT
                            || layer == WireProtocol.LAYER_EMISSIVE
                            || layer == WireProtocol.LAYER_EU_POWER
                            || layer == WireProtocol.LAYER_GT_PIPE
                            || layer == WireProtocol.LAYER_AE2_NETWORK);

                    // Reuse per-block scratch collections across Pass 0 & Pass 1 (zero per-block HashMap/HashSet GC churn!)
                    blockPlaneLayersScratch.clear();
                    blockDoubleSidedSeenScratch.clear();
                    Set<Long> blockDoubleSidedSeen = isDoubleSidedLayer ? blockDoubleSidedSeenScratch : null;
                    boolean anyPassEmitted = false;
                    boolean renderThrew = false;
                    for (int pass = 0; pass <= 1; pass++) {
                        if (!block.canRenderInPass(pass)) {
                            continue;
                        }
                        // Pass 1 is ALWAYS translucent (Ender IO fluid conduit glass shells, BuildCraft pipes,
                        // glass tanks, stained glass, AE2 glass cables) so internal fluids stay clearly visible!
                        MeshBuilder passMb = (pass == 1 && !isEmissiveLayer)
                                ? builders.computeIfAbsent(WireProtocol.LAYER_TRANSLUCENT, k -> new MeshBuilder())
                                : mb;
                        boolean passIsTranslucent = (passMb == builders.get(WireProtocol.LAYER_TRANSLUCENT));
                        int passBeforeIdx = passMb.indexCount;
                        try {
                            ForgeHooksClient.setRenderPass(pass);
                            tess.startDrawingQuads();
                            tess.setTranslation(-baseX, -baseY, -baseZ);
                            rb.renderBlockByRenderType(block, wx, wy, wz);
                            if (tess.vertexCount > 0) {
                                anyPassEmitted = true;
                            }
                            extractTessellatorQuads(
                                    world, block, wx, wy, wz, lx, ly, lz,
                                    tess, passMb, isEmissiveLayer, pass == 1,
                                    passIsTranslucent || block.getMaterial() == Material.glass || block.getMaterial() == Material.leaves,
                                    blockPlaneLayersScratch,
                                    passIsTranslucent ? null : blockDoubleSidedSeen);
                            if (passMb.indexCount > passBeforeIdx) {
                                anyPassEmitted = true;
                            }
                        } catch (Throwable ignored) {
                            renderThrew = true;
                        } finally {
                            safeResetTessellator(tess);
                            ForgeHooksClient.setRenderPass(-1);
                        }
                    }

                    // P0-1.2: Never emit fallback cubes for submerged water or culled interior glass/ice!
                    if (!anyPassEmitted && ((renderThrew && !block.getMaterial().isLiquid()) || isTesrCandidate(block, te))) {
                        emitTesrFallbackBox(world, block, te, wx, wy, wz, baseX, baseY, baseZ, builders, mb);
                    }
                    // Enchanting Table floating book is a TESR skipped by RenderBlocks: emit a crisp miniature book above it!
                    if (block == Blocks.enchanting_table) {
                        emitEnchantingTableBook(world, block, wx, wy, wz, baseX, baseY, baseZ,
                                builders.computeIfAbsent(WireProtocol.LAYER_OPAQUE, k -> new MeshBuilder()));
                    }
                    // Render internal fluid inside non-opaque IFluidHandler tanks/pipes (excluding Ender IO ConduitBundle
                    // which already renders its internal fluid geometry directly in LiquidConduitRenderer!)
                    if (te instanceof IFluidHandler && !block.isOpaqueCube()) {
                        String teCls = te.getClass().getName().toLowerCase(Locale.US);
                        if (!teCls.contains("conduitbundle")) {
                            emitInternalTankFluid(world, block, te, wx, wy, wz, baseX, baseY, baseZ, builders);
                        }
                    }
                    // Render CropsNH planted seeds/crops when ConfigurationHandler.renderCropPlantsAsTESR skips them in ISBRH!
                    if (te != null && te.getClass().getName().equals("com.gtnewhorizon.cropsnh.tileentity.TileEntityCropSticks")) {
                        emitCropsNHPlant(world, te, wx, wy, wz, baseX, baseY, baseZ, rb, tess,
                                builders.computeIfAbsent(WireProtocol.LAYER_CUTOUT, k -> new MeshBuilder()));
                    }
                    // Render TESR item icons on Storage Drawers, JABBA Barrels (+ Sticker sides),
                    // AE2 Storage/Conversion Monitors, Tinkers' Drying Racks / Casting Tables / Basins & Thaumcraft Pedestals!
                    if (te != null) {
                        emitStorageAndDisplayIcons(Minecraft.getMinecraft(), world, block, te, wx, wy, wz, baseX, baseY, baseZ, builders);
                    }
                }
            }
        }

        // Flush any newly allocated active atlas tiles BEFORE broadcasting the subchunk meshes that reference them
        byte[] patchFrame;
        while ((patchFrame = atlasPacker.drainPendingPatchFrame()) != null) {
            wsServer.broadcast(patchFrame);
        }

        long packed = packKey(cx, cy, cz);
        lastSubchunkCaptureTick.put(packed, tickCounter);
        loadedSubchunks.add(packed);
        Set<Byte> prevLayers = emittedLayers.getOrDefault(packed, new HashSet<>());
        Set<Byte> nextLayers = new HashSet<>();

        for (Map.Entry<Byte, MeshBuilder> e : builders.entrySet()) {
            byte layer = e.getKey();
            MeshBuilder mb = e.getValue();
            if (mb.indexCount == 0) continue;
            nextLayers.add(layer);
            byte[] frame = encodeNearSubchunkV2Local(
                    dim, cx, cy, cz, layer, mb.verts, mb.colors, mb.vertexCount, mb.indices, mb.indexCount);
            String key = dim + ":" + cx + ":" + cy + ":" + cz + ":" + layer;
            int hash = fnv1aHash(frame);
            Integer prevHash = lastLayerFrameHash.put(key, hash);
            // Skip re-broadcasting unchanged layers (cuts Wi-Fi + Vision Pro LowLevelMesh/BVH rebuild load 60-85%!)
            if (prevHash == null || prevHash != hash) {
                wsServer.putAndBroadcastSubchunk(key, frame);
            }
            int newTris = mb.indexCount / 3;
            Integer prevTris = layerTriCounts.put(key, newTris);
            totalTriangles = Math.max(0, totalTriangles - (prevTris != null ? prevTris : 0) + newTris);
        }

        // Send 0-vertex clear frames for any layer that previously existed but is now empty (prevents ghost blocks!)
        for (byte oldLayer : prevLayers) {
            if (!nextLayers.contains(oldLayer)) {
                String key = dim + ":" + cx + ":" + cy + ":" + cz + ":" + oldLayer;
                Integer prevTris = layerTriCounts.remove(key);
                if (prevTris != null) totalTriangles = Math.max(0, totalTriangles - prevTris);
                lastLayerFrameHash.remove(key);
                byte[] emptyFrame = encodeNearSubchunkV2Local(
                        dim, cx, cy, cz, oldLayer, new float[0], new int[0], 0, new int[0], 0);
                wsServer.removeAndBroadcastSubchunk(key, emptyFrame);
            }
        }
        emittedLayers.put(packed, nextLayers);
    }

    private static boolean isOpaqueOrLeaves(Block b) {
        return b != null && (b.isOpaqueCube() || b.getMaterial() == Material.leaves);
    }

    private static boolean isTesrCandidate(Block block, TileEntity te) {
        if (te == null) return false;
        int rt = block.getRenderType();
        if (rt == -1 || rt == 22) return true;
        try {
            return TileEntityRendererDispatcher.instance.getSpecialRenderer(te) != null;
        } catch (Throwable ignored) {
            return false;
        }
    }

    /**
     * Reads FluidTankInfo[] from ANY 1.7.10 tank TileEntity:
     * 1. Railcraft `TileTankBase` walls/gauges/valves (client-synced `getTankManager()` / `getTank()`, zero server packets!)
     * 2. Standard `IFluidHandler`: probes `ForgeDirection.UNKNOWN` first, then falls back to `VALID_DIRECTIONS`.
     */
    private static FluidTankInfo[] readTileFluidTanks(TileEntity te) {
        if (te == null) return null;
        String clsName = te.getClass().getName();
        if (clsName.contains("railcraft") && clsName.contains("Tank")) {
            try {
                Method mgrM = findNoArgMethodCached(RC_TANK_MGR_CACHE, te.getClass(), "getTankManager");
                Object mgr = mgrM != null ? mgrM.invoke(te) : null;
                if (mgr instanceof IFluidHandler) {
                    FluidTankInfo[] info = ((IFluidHandler) mgr).getTankInfo(ForgeDirection.UNKNOWN);
                    if (hasUsableTankInfo(info)) return info;
                }
                Method tankM = findNoArgMethodCached(RC_GET_TANK_CACHE, te.getClass(), "getTank");
                Object tank = tankM != null ? tankM.invoke(te) : null;
                if (tank instanceof net.minecraftforge.fluids.IFluidTank) {
                    FluidTankInfo infoObj = ((net.minecraftforge.fluids.IFluidTank) tank).getInfo();
                    if (infoObj != null && (infoObj.capacity > 0 || infoObj.fluid != null)) {
                        return new FluidTankInfo[] { infoObj };
                    }
                } else if (tank != null) {
                    Method infoM = tank.getClass().getMethod("getInfo");
                    infoM.setAccessible(true);
                    Object infoObj = infoM.invoke(tank);
                    if (infoObj instanceof FluidTankInfo) {
                        FluidTankInfo fti = (FluidTankInfo) infoObj;
                        if (fti.capacity > 0 || fti.fluid != null) {
                            return new FluidTankInfo[] { fti };
                        }
                    }
                }
            } catch (Throwable ignored) {}
        }
        if (te instanceof IFluidHandler) {
            IFluidHandler fh = (IFluidHandler) te;
            FluidTankInfo[] tanks = fh.getTankInfo(ForgeDirection.UNKNOWN);
            if (hasUsableTankInfo(tanks)) return tanks;
            for (ForgeDirection dir : ForgeDirection.VALID_DIRECTIONS) {
                FluidTankInfo[] dirTanks = fh.getTankInfo(dir);
                if (hasUsableTankInfo(dirTanks)) return dirTanks;
            }
            if (tanks != null && tanks.length > 0) return tanks;
        }
        return null;
    }

    private static boolean hasUsableTankInfo(FluidTankInfo[] tanks) {
        if (tanks == null || tanks.length == 0) return false;
        for (FluidTankInfo t : tanks) {
            if (t != null && (t.capacity > 0 || (t.fluid != null && t.fluid.amount > 0))) return true;
        }
        return false;
    }

    private boolean tryInitAtlasFromRawPixels(Minecraft mc) {
        try {
            Class<?> proxyCls = Class.forName("com.picode.gtnhvision.ClientProxy");
            Method m = proxyCls.getMethod("captureStitchedBlockAtlasPixels");
            Object raw = m.invoke(null);
            if (raw == null) return false;
            Class<?> rc = raw.getClass();
            int w = rc.getField("width").getInt(raw);
            int h = rc.getField("height").getInt(raw);
            int[] argb = (int[]) rc.getField("argb").get(raw);
            return atlasPacker.initializeFromRawPixels(mc, w, h, argb);
        } catch (Throwable ignored) {
            return false;
        }
    }

    private byte classifyBlockLayer(World world, Block block, TileEntity te, int wx, int wy, int wz) {
        if (block.getLightValue(world, wx, wy, wz) >= 12) {
            return WireProtocol.LAYER_EMISSIVE;
        }
        if (block.getRenderBlockPass() == 1 || block.getMaterial() == Material.water || block.getMaterial() == Material.ice) {
            return WireProtocol.LAYER_TRANSLUCENT;
        }
        if (te != null) {
            String cls = te.getClass().getName().toLowerCase(Locale.US);
            if (cls.contains("appliedenergistics") || cls.contains("ae2")) {
                return WireProtocol.LAYER_AE2_NETWORK;
            }
            if (cls.contains("basemetapipeentity")) {
                int mid = readMetaTileIdFast(te);
                if (mid >= 4096 && mid <= 5095) {
                    return WireProtocol.LAYER_OPAQUE;
                }
                boolean isCable = (mid >= 1200 && mid <= 2999)
                        || (mid >= 11400 && mid <= 11999)
                        || (mid >= 15300 && mid <= 15499);
                return isCable ? WireProtocol.LAYER_EU_POWER : WireProtocol.LAYER_GT_PIPE;
            }
            if (cls.contains("basemetatileentity")) {
                return WireProtocol.LAYER_EU_POWER;
            }
            if (cls.contains("conduitbundle")) {
                return WireProtocol.LAYER_GT_PIPE;
            }
        }

        Byte cachedModLayer = blockModLayerCache.get(block);
        if (cachedModLayer == null) {
            byte resolved = -1;
            GameRegistry.UniqueIdentifier uid = GameRegistry.findUniqueIdentifierFor(block);
            if (uid != null) {
                String mod = uid.modId.toLowerCase(Locale.US);
                if (mod.equals("appliedenergistics2") || mod.equals("ae2fc") || mod.equals("ae2stuff") || mod.equals("extracells")) {
                    resolved = WireProtocol.LAYER_AE2_NETWORK;
                } else if (mod.equals("gregtech") && uid.name.toLowerCase(Locale.US).contains("blockcasings5")) {
                    resolved = WireProtocol.LAYER_EU_POWER;
                }
            }
            cachedModLayer = resolved;
            blockModLayerCache.put(block, cachedModLayer);
        }
        if (cachedModLayer >= 0) {
            return cachedModLayer;
        }

        // Non-opaque cutout blocks (IC2 crops/seeds, plants, grass, leaves, fences, ladders, thin plates)
        // use LAYER_CUTOUT so RealityKit renders them double-sided (faceCulling = .none) with alpha cutout!
        if (!block.isOpaqueCube()) {
            return WireProtocol.LAYER_CUTOUT;
        }
        // Per-vertex smooth sky + warm torchlight is baked directly into Vertex36 RGB in extractTessellatorQuads,
        // collapsing 4 coarse lighting sub-layers into 1 single LAYER_OPAQUE draw call per subchunk (~2.5x fewer draws!).
        return WireProtocol.LAYER_OPAQUE;
    }

    private static int readMetaTileIdFast(TileEntity te) {
        try {
            Method m = findNoArgMethodCached(META_ID_GETTER_CACHE, te.getClass(), "getMetaTileID");
            if (m != null) {
                Object res = m.invoke(te);
                if (res instanceof Number) {
                    return ((Number) res).intValue();
                }
            }
        } catch (Throwable ignored) {}
        try {
            NBTTagCompound tag = new NBTTagCompound();
            te.writeToNBT(tag);
            return tag.getShort("mID");
        } catch (Throwable ignored) {
            return 0;
        }
    }

    private static Field tessHasColorField = null;
    private static Field tessHasBrightnessField = null;
    private static boolean tessFieldsResolved = false;

    private static void ensureTessFields() {
        if (tessFieldsResolved) return;
        tessFieldsResolved = true;
        tessHasColorField = findFieldOnClass(Tessellator.class, "hasColor", "field_78399_n");
        tessHasBrightnessField = findFieldOnClass(Tessellator.class, "hasBrightness", "field_78414_p");
    }

    private static Field findFieldOnClass(Class<?> cls, String... names) {
        for (String name : names) {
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
        }
        return null;
    }

    private void extractTessellatorQuads(
            World world, Block block, int wx, int wy, int wz, int lx, int ly, int lz,
            Tessellator tess, MeshBuilder mb, boolean isEmissive, boolean isPass1,
            boolean cullGlassSeams, Map<Integer, Integer> planeLayers,
            Set<Long> doubleSidedDedup) {
        int vCount = tess.vertexCount;
        if (vCount < 4) return;
        int[] raw = tess.rawBuffer;
        if (raw == null) return;

        ensureTessFields();
        boolean hasColor = true;
        boolean hasBrightness = true;
        try {
            if (tessHasColorField != null) hasColor = tessHasColorField.getBoolean(tess);
            if (tessHasBrightnessField != null) hasBrightness = tessHasBrightnessField.getBoolean(tess);
        } catch (Throwable ignored) {}

        int quadCount = vCount / 4;
        for (int q = 0; q < quadCount; q++) {
            int base = q * 32;
            if (base + 31 >= raw.length) break;

            float x0 = Float.intBitsToFloat(raw[base]);
            float y0 = Float.intBitsToFloat(raw[base + 1]);
            float z0 = Float.intBitsToFloat(raw[base + 2]);
            float u0 = Float.intBitsToFloat(raw[base + 3]);
            float vMc0 = Float.intBitsToFloat(raw[base + 4]);
            int c0 = applySmoothLight(hasColor ? sanitizeColor(raw[base + 5]) : 0xFFFFFFFF, hasBrightness ? raw[base + 7] : -1, isEmissive);

            float x1 = Float.intBitsToFloat(raw[base + 8]);
            float y1 = Float.intBitsToFloat(raw[base + 9]);
            float z1 = Float.intBitsToFloat(raw[base + 10]);
            float u1 = Float.intBitsToFloat(raw[base + 11]);
            float vMc1 = Float.intBitsToFloat(raw[base + 12]);
            int c1 = applySmoothLight(hasColor ? sanitizeColor(raw[base + 13]) : 0xFFFFFFFF, hasBrightness ? raw[base + 15] : -1, isEmissive);

            float x2 = Float.intBitsToFloat(raw[base + 16]);
            float y2 = Float.intBitsToFloat(raw[base + 17]);
            float z2 = Float.intBitsToFloat(raw[base + 18]);
            float u2 = Float.intBitsToFloat(raw[base + 19]);
            float vMc2 = Float.intBitsToFloat(raw[base + 20]);
            int c2 = applySmoothLight(hasColor ? sanitizeColor(raw[base + 21]) : 0xFFFFFFFF, hasBrightness ? raw[base + 23] : -1, isEmissive);

            float x3 = Float.intBitsToFloat(raw[base + 24]);
            float y3 = Float.intBitsToFloat(raw[base + 25]);
            float z3 = Float.intBitsToFloat(raw[base + 26]);
            float u3 = Float.intBitsToFloat(raw[base + 27]);
            float vMc3 = Float.intBitsToFloat(raw[base + 28]);
            int c3 = applySmoothLight(hasColor ? sanitizeColor(raw[base + 29]) : 0xFFFFFFFF, hasBrightness ? raw[base + 31] : -1, isEmissive);

            if (!inSubchunkBounds(x0, y0, z0) || !inSubchunkBounds(x1, y1, z1)
                    || !inSubchunkBounds(x2, y2, z2) || !inSubchunkBounds(x3, y3, z3)
                    || !Float.isFinite(u0) || !Float.isFinite(vMc0)
                    || !Float.isFinite(u1) || !Float.isFinite(vMc1)
                    || !Float.isFinite(u2) || !Float.isFinite(vMc2)
                    || !Float.isFinite(u3) || !Float.isFinite(vMc3)) {
                continue;
            }

            // Remap UV from source 8192x8192 stitched atlas into compact guttered 2048x2048 Active Atlas
            ActiveAtlasPacker.AtlasSlot slot = atlasPacker.ensureSlotForQuadUVs(u0, vMc0, u1, vMc1, u2, vMc2, u3, vMc3);
            ActiveAtlasPacker.remapUV(slot, u0, vMc0, uvScratch);
            float ru0 = uvScratch[0], rv0 = uvScratch[1];
            ActiveAtlasPacker.remapUV(slot, u1, vMc1, uvScratch);
            float ru1 = uvScratch[0], rv1 = uvScratch[1];
            ActiveAtlasPacker.remapUV(slot, u2, vMc2, uvScratch);
            float ru2 = uvScratch[0], rv2 = uvScratch[1];
            ActiveAtlasPacker.remapUV(slot, u3, vMc3, uvScratch);
            float ru3 = uvScratch[0], rv3 = uvScratch[1];

            float e1x = x1 - x0, e1y = y1 - y0, e1z = z1 - z0;
            float e2x = x2 - x0, e2y = y2 - y0, e2z = z2 - z0;
            float nx = e1y * e2z - e1z * e2y;
            float ny = e1z * e2x - e1x * e2z;
            float nz = e1x * e2y - e1y * e2x;
            float len = (float) Math.sqrt(nx * nx + ny * ny + nz * nz);
            if (len > 1e-5f) {
                nx /= len;
                ny /= len;
                nz /= len;
            } else {
                nx = 0;
                ny = 1;
                nz = 0;
            }

            // Deduplicate coplanar back-to-back quads on double-sided layers (StockCutout / StockEmissive use faceCulling=.none):
            // RenderBlocks.drawCrossedSquares & CropsNH X/Hash/Flower plant renderers emit BOTH front & reversed back quads
            // on the identical plane for vanilla GL_CULL_FACE -> culling the redundant back-face twin eliminates 100% of
            // stereo VR Z-flickering on crops/plants/flowers/grass AND halves crop/plant triangle count!
            if (doubleSidedDedup != null) {
                float qcx = (x0 + x1 + x2 + x3) * 0.25f - lx;
                float qcy = (y0 + y1 + y2 + y3) * 0.25f - ly;
                float qcz = (z0 + z1 + z2 + z3) * 0.25f - lz;
                float minQX = Math.min(Math.min(x0, x1), Math.min(x2, x3));
                float maxQX = Math.max(Math.max(x0, x1), Math.max(x2, x3));
                float minQY = Math.min(Math.min(y0, y1), Math.min(y2, y3));
                float maxQY = Math.max(Math.max(y0, y1), Math.max(y2, y3));
                float minQZ = Math.min(Math.min(z0, z1), Math.min(z2, z3));
                float maxQZ = Math.max(Math.max(z0, z1), Math.max(z2, z3));
                long oppKey = packCoplanarQuadKey(qcx, qcy, qcz, maxQX - minQX, maxQY - minQY, maxQZ - minQZ, -nx, -ny, -nz);
                if (doubleSidedDedup.contains(oppKey)) {
                    continue;
                }
                long selfKey = packCoplanarQuadKey(qcx, qcy, qcz, maxQX - minQX, maxQY - minQY, maxQZ - minQZ, nx, ny, nz);
                doubleSidedDedup.add(selfKey);
            }

            // Cull buried & internal glass/translucent seam faces flush against solid or adjacent glass/water blocks!
            if (cullGlassSeams && world != null) {
                int ox = 0, oy = 0, oz = 0;
                boolean onBoundary = false;
                if (nx > 0.9f && Math.abs(x0 - (lx + 1.0f)) < 0.01f) { ox = 1; onBoundary = true; }
                else if (nx < -0.9f && Math.abs(x0 - lx) < 0.01f) { ox = -1; onBoundary = true; }
                else if (ny > 0.9f && Math.abs(y0 - (ly + 1.0f)) < 0.01f) { oy = 1; onBoundary = true; }
                else if (ny < -0.9f && Math.abs(y0 - ly) < 0.01f) { oy = -1; onBoundary = true; }
                else if (nz > 0.9f && Math.abs(z0 - (lz + 1.0f)) < 0.01f) { oz = 1; onBoundary = true; }
                else if (nz < -0.9f && Math.abs(z0 - lz) < 0.01f) { oz = -1; onBoundary = true; }
                if (onBoundary) {
                    Block nb = world.getBlock(wx + ox, wy + oy, wz + oz);
                    if (nb != null && nb.getMaterial() != Material.air) {
                        if (nb.isOpaqueCube()) {
                            continue; // Buried flush against a solid wall -> eliminates glass-on-solid Z-clipping!
                        }
                        Material nm = nb.getMaterial();
                        if (block != null && block.getMaterial() == Material.leaves) {
                            if (nm == Material.leaves) {
                                continue; // Cull interior Fancy leaf-to-leaf faces (-60-80% forest tris & cutout overdraw!)
                            }
                        } else if (nb == block || nm == Material.glass || nm == Material.water || nm == Material.ice || nb.getRenderBlockPass() == 1) {
                            continue; // Shared internal seam between touching glass/water blocks -> eliminates glass-on-glass clipping!
                        }
                    }
                }
            }

            float bias = (isPass1 && block != null && block.getMaterial() != Material.glass && block.getMaterial() != Material.water)
                    ? -0.0012f
                    : 0.0f;
            int fIdx = -1;
            float planeCoord = 0.0f;
            if (nx > 0.9f) { fIdx = 0; planeCoord = x0; }
            else if (nx < -0.9f) { fIdx = 1; planeCoord = x0; }
            else if (ny > 0.9f) { fIdx = 2; planeCoord = y0; }
            else if (ny < -0.9f) { fIdx = 3; planeCoord = y0; }
            else if (nz > 0.9f) { fIdx = 4; planeCoord = z0; }
            else if (nz < -0.9f) { fIdx = 5; planeCoord = z0; }
            if (fIdx >= 0 && planeLayers != null) {
                int planeKey = (fIdx << 20) | (Math.round(planeCoord * 500.0f) & 0xFFFFF);
                Integer prev = planeLayers.get(planeKey);
                int layerIdx = prev == null ? 0 : prev;
                planeLayers.put(planeKey, layerIdx + 1);
                if (layerIdx > 0) {
                    // Subtle 1.8mm separation stops stereo VR Z-fighting between GT casings/overlays without creating corner gaps!
                    bias = 0.0018f * Math.min(layerIdx, 4);
                }
            }

            float bx = nx * bias, by = ny * bias, bz = nz * bias;
            mb.addQuad(
                    x0 + bx, y0 + by, z0 + bz, ru0, rv0, c0,
                    x1 + bx, y1 + by, z1 + bz, ru1, rv1, c1,
                    x2 + bx, y2 + by, z2 + bz, ru2, rv2, c2,
                    x3 + bx, y3 + by, z3 + bz, ru3, rv3, c3,
                    nx, ny, nz);
        }
    }

    /**
     * Applies Minecraft 1.7.10's true smooth 16-level per-vertex lightmap curve while preserving
     * `RenderBlocks`'s genuine 4-corner smooth Ambient Occlusion and face-direction shading!
     * Now that RealityKit renders via our pure unlit StockMinecraftMaterials shader + LowLevelMesh
     * per-vertex `.color`, there is ZERO PBR double-shading and ZERO bucket-quantization staircase!
     */
    private static int applySmoothLight(int rgba, int brightness, boolean isEmissive) {
        float r = (rgba & 0xFF) / 255.0f;
        float g = ((rgba >>> 8) & 0xFF) / 255.0f;
        float b = ((rgba >>> 16) & 0xFF) / 255.0f;

        if (!isEmissive && brightness >= 0) {
            int skyL = (brightness >>> 20) & 0xF;
            int blkL = (brightness >>> 4) & 0xF;
            int effL = Math.max(skyL, blkL);
            // Smooth continuous stock 1.7.10 lightmap curve (0.54..1.00) so indoor multiblocks & shaded walls stay crisp & readable
            float t = effL / 15.0f;
            float lightMul = 0.54f + 0.46f * (t * (0.70f + 0.30f * t));
            // Subtle natural warm torch glow when block light dominates (zero quantization drift now that LowLevelMesh is 24-bit!)
            float lr = lightMul;
            float lg = lightMul;
            float lb = lightMul;
            if (blkL > skyL && blkL >= 6) {
                float warm = (blkL - skyL) / 15.0f;
                lr = Math.min(1.0f, lightMul * (1.0f + 0.04f * warm));
                lg = lightMul * (1.0f - 0.01f * warm);
                lb = lightMul * (1.0f - 0.08f * warm);
            }
            r = Math.min(1.0f, r * lr);
            g = Math.min(1.0f, g * lg);
            b = Math.min(1.0f, b * lb);
        }

        // Prevent pitch-black unreadability on deeply occluded underside faces & GT multiblock casings while preserving 4-corner AO contrast
        float maxC = Math.max(r, Math.max(g, b));
        if (maxC > 0.005f && maxC < 0.36f) {
            float gain = 0.36f / maxC;
            r = Math.min(1.0f, r * gain);
            g = Math.min(1.0f, g * gain);
            b = Math.min(1.0f, b * gain);
        }

        int ri = Math.min(255, Math.max(0, Math.round(r * 255.0f)));
        int gi = Math.min(255, Math.max(0, Math.round(g * 255.0f)));
        int bi = Math.min(255, Math.max(0, Math.round(b * 255.0f)));
        return 0xFF000000 | (bi << 16) | (gi << 8) | ri;
    }

    /**
     * Emits an inset, textured, tinted (and glowing if molten/lava) fluid volume inside non-opaque
     * IFluidHandler TileEntities (BuildCraft / Ender IO / OpenBlocks / Railcraft / GT glass tanks & pipes).
     */
    private void emitInternalTankFluid(
            World world, Block block, TileEntity te, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ, Map<Byte, MeshBuilder> builders) {
        try {
            FluidTankInfo[] tanks = ((IFluidHandler) te).getTankInfo(ForgeDirection.UNKNOWN);
            if (tanks == null) return;
            FluidStack fluidStack = null;
            int capacity = 0;
            for (FluidTankInfo t : tanks) {
                if (t != null && t.fluid != null && t.fluid.amount > 0 && t.capacity > 0) {
                    fluidStack = t.fluid;
                    capacity = t.capacity;
                    break;
                }
            }
            if (fluidStack == null) return;
            Fluid fluid = fluidStack.getFluid();
            if (fluid == null) return;
            IIcon icon = fluid.getStillIcon();
            if (icon == null) icon = fluid.getFlowingIcon();
            if (icon == null) return;

            try {
                block.setBlockBoundsBasedOnState(world, wx, wy, wz);
            } catch (Throwable ignored) {}
            float minX = (float) (wx - baseX + block.getBlockBoundsMinX());
            float minY = (float) (wy - baseY + block.getBlockBoundsMinY());
            float minZ = (float) (wz - baseZ + block.getBlockBoundsMinZ());
            float maxX = (float) (wx - baseX + block.getBlockBoundsMaxX());
            float maxY = (float) (wy - baseY + block.getBlockBoundsMaxY());
            float maxZ = (float) (wz - baseZ + block.getBlockBoundsMaxZ());
            float padX = Math.min(0.08f, (maxX - minX) * 0.18f);
            float padY = Math.min(0.06f, (maxY - minY) * 0.12f);
            float padZ = Math.min(0.08f, (maxZ - minZ) * 0.18f);
            float x0 = minX + padX, x1 = maxX - padX;
            float z0 = minZ + padZ, z1 = maxZ - padZ;
            float fill = Math.max(0.08f, Math.min(1.0f, (float) fluidStack.amount / (float) capacity));
            float y0 = minY + padY;
            float y1 = y0 + Math.max(0.04f, (maxY - minY - padY * 2.0f) * fill);
            if (x1 <= x0 || y1 <= y0 || z1 <= z0) return;

            int rgb = fluid.getColor(fluidStack);
            int r = (rgb >>> 16) & 0xFF;
            int g = (rgb >>> 8) & 0xFF;
            int b = rgb & 0xFF;
            int leColor = 0xFF000000 | (b << 16) | (g << 8) | r;

            byte targetLayer = fluid.getLuminosity(fluidStack) >= 10
                    ? WireProtocol.LAYER_EMISSIVE
                    : WireProtocol.LAYER_TRANSLUCENT;
            MeshBuilder fmb = builders.computeIfAbsent(targetLayer, k -> new MeshBuilder());
            addIconQuad(fmb, icon, leColor, x0, y1, z1, x1, y1, z1, x1, y1, z0, x0, y1, z0, 0, 1, 0);
            addIconQuad(fmb, icon, leColor, x0, y0, z0, x1, y0, z0, x1, y0, z1, x0, y0, z1, 0, -1, 0);
            addIconQuad(fmb, icon, leColor, x1, y0, z1, x1, y0, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0);
            addIconQuad(fmb, icon, leColor, x0, y0, z0, x0, y0, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0);
            addIconQuad(fmb, icon, leColor, x0, y0, z1, x1, y0, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1);
            addIconQuad(fmb, icon, leColor, x1, y0, z0, x0, y0, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1);
        } catch (Throwable ignored) {}
    }

    private static final Map<Class<?>, Method> CROPSNH_HAS_CROP_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> CROPSNH_IS_CROSS_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> CROPSNH_IS_SICK_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> CROPSNH_GET_GROWTH_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> CROPSNH_GET_SEED_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> CROPSNH_GET_CROP_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> CROPSNH_GET_NUMERIC_ID_CACHE = new HashMap<>();
    private static Method cropsNhCardRenderMethod = null;
    private static Method cropsNhGetSpriteIndexMethod = null;
    private static Field cropsNhRenderAsTesrField = null;
    private static Class<?> cropsNhTileClass = null;
    private static boolean cropsNhRenderResolved = false;
    private static boolean cropsNhErrorLogged = false;

    private static void ensureCropsNhReflection() {
        if (cropsNhRenderResolved) return;
        cropsNhRenderResolved = true;
        try {
            cropsNhTileClass = Class.forName("com.gtnewhorizon.cropsnh.tileentity.TileEntityCropSticks");
            Class<?> cardIface = Class.forName("com.gtnewhorizon.cropsnh.api.ICropCard");
            Class<?> stickIface = Class.forName("com.gtnewhorizon.cropsnh.api.ICropStickTile");
            cropsNhCardRenderMethod = cardIface.getMethod(
                    "render",
                    net.minecraft.world.IBlockAccess.class,
                    int.class, int.class, int.class,
                    stickIface,
                    RenderBlocks.class);
            cropsNhGetSpriteIndexMethod = cardIface.getMethod("getSpriteIndex", stickIface);
            Class<?> cfgClass = Class.forName("com.gtnewhorizon.cropsnh.handler.ConfigurationHandler");
            cropsNhRenderAsTesrField = cfgClass.getField("renderCropPlantsAsTESR");
        } catch (Throwable ignored) {}
    }

    /**
     * GTNH's CropsNH skips rendering planted seeds/crops during ISBRH when `renderCropPlantsAsTESR` is enabled.
     * Invoke `ICropCard.render(IBlockAccess, x, y, z, ICropStickTile, RenderBlocks)` directly into our Tessellator
     * so every planted seed, growth stage, flower/hash/X shape, and texture renders 1:1 on both AVP and preview.html!
     */
    private void emitCropsNHPlant(
            World world, TileEntity te, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ,
            RenderBlocks rb, Tessellator tess, MeshBuilder mb) {
        try {
            ensureCropsNhReflection();
            if (cropsNhCardRenderMethod == null) return;
            // Only emit manually when CropsNH skips plant rendering in ISBRH (avoids double-drawing if config is false)
            if (cropsNhRenderAsTesrField != null && !cropsNhRenderAsTesrField.getBoolean(null)) {
                return;
            }
            Method hasCropM = findNoArgMethodCached(CROPSNH_HAS_CROP_CACHE, te.getClass(), "hasCrop");
            if (hasCropM == null || !Boolean.TRUE.equals(hasCropM.invoke(te))) return;
            Method getSeedM = findNoArgMethodCached(CROPSNH_GET_SEED_CACHE, te.getClass(), "getSeed");
            Object seedData = getSeedM != null ? getSeedM.invoke(te) : null;
            if (seedData == null) return;
            Method getCropM = findNoArgMethodCached(CROPSNH_GET_CROP_CACHE, seedData.getClass(), "getCrop");
            Object cropCard = getCropM != null ? getCropM.invoke(seedData) : null;
            if (cropCard == null) return;

            try {
                tess.startDrawingQuads();
                tess.setTranslation(-baseX, -baseY, -baseZ);
                cropsNhCardRenderMethod.invoke(cropCard, world, wx, wy, wz, te, rb);
                extractTessellatorQuads(
                        world, null, wx, wy, wz, wx - baseX, wy - baseY, wz - baseZ,
                        tess, mb, false, false, false, null, new HashSet<>(16));
            } finally {
                safeResetTessellator(tess);
            }
        } catch (Throwable t) {
            if (!cropsNhErrorLogged) {
                cropsNhErrorLogged = true;
                GTNHVisionMod.LOG.warn("emitCropsNHPlant failed: {}", t.toString());
            }
        }
    }

    /**
     * Watches all nearby CropsNH `TileEntityCropSticks` instances at 5 Hz because `TileEntityCropsNH.onDataPacket`
     * calls `Minecraft.renderGlobal.markBlockForRenderUpdate(...)` directly, bypassing `World`/`IWorldAccess`.
     * Immediately marks the subchunk dirty whenever a seed is planted, broken/cleared, cross-cropped, turns sick,
     * grows a stage, or a crop-stick tile appears/disappears.
     */
    private void forEachNearbyTileEntity(World world, int pcx, int pcz, Consumer<TileEntity> visitor) {
        int rad = this.chunkRadius;
        for (int cx = pcx - rad; cx <= pcx + rad; cx++) {
            for (int cz = pcz - rad; cz <= pcz + rad; cz++) {
                if (!world.getChunkProvider().chunkExists(cx, cz)) continue;
                Chunk ch = world.getChunkFromChunkCoords(cx, cz);
                if (ch == null || ch.chunkTileEntityMap == null || ch.chunkTileEntityMap.isEmpty()) continue;
                for (Object obj : ch.chunkTileEntityMap.values()) {
                    if (obj instanceof TileEntity) {
                        TileEntity te = (TileEntity) obj;
                        if (!te.isInvalid()) {
                            visitor.accept(te);
                        }
                    }
                }
            }
        }
    }

    private void scanCropChanges(World world, int pcx, int pcz) {
        if (world == null) return;
        ensureCropsNhReflection();
        if (cropsNhTileClass == null) return;
        int dim = world.provider.dimensionId;
        seenCropKeysScratch.clear();
        try {
            forEachNearbyTileEntity(world, pcx, pcz, te -> {
                if (!cropsNhTileClass.isInstance(te)) return;
                try {
                    int cx = te.xCoord >> 4;
                    int cz = te.zCoord >> 4;
                    Method hasCropM = findNoArgMethodCached(CROPSNH_HAS_CROP_CACHE, te.getClass(), "hasCrop");
                    Method isCrossM = findNoArgMethodCached(CROPSNH_IS_CROSS_CACHE, te.getClass(), "isCrossCrop");
                    Method isSickM = findNoArgMethodCached(CROPSNH_IS_SICK_CACHE, te.getClass(), "isSick");
                    Method growthM = findNoArgMethodCached(CROPSNH_GET_GROWTH_CACHE, te.getClass(), "getGrowthProgress");

                    boolean hasCrop = hasCropM != null && Boolean.TRUE.equals(hasCropM.invoke(te));
                    boolean isCross = isCrossM != null && Boolean.TRUE.equals(isCrossM.invoke(te));
                    boolean isSick = isSickM != null && Boolean.TRUE.equals(isSickM.invoke(te));
                    Object growthRes = growthM != null ? growthM.invoke(te) : null;
                    int growth = (growthRes instanceof Number) ? ((Number) growthRes).intValue() : 0;

                    int hash = (hasCrop ? 1 : 0) | (isCross ? 2 : 0) | (isSick ? 4 : 0);
                    if (hasCrop) {
                        Method getSeedM = findNoArgMethodCached(CROPSNH_GET_SEED_CACHE, te.getClass(), "getSeed");
                        Object seedData = getSeedM != null ? getSeedM.invoke(te) : null;
                        if (seedData != null) {
                            Method getCropM = findNoArgMethodCached(CROPSNH_GET_CROP_CACHE, seedData.getClass(), "getCrop");
                            Object cropCard = getCropM != null ? getCropM.invoke(seedData) : null;
                            if (cropCard != null) {
                                Method numIdM = findNoArgMethodCached(CROPSNH_GET_NUMERIC_ID_CACHE, cropCard.getClass(), "getNumericId");
                                Object numRes = numIdM != null ? numIdM.invoke(cropCard) : null;
                                int numId = (numRes instanceof Number) ? ((Number) numRes).intValue() : cropCard.hashCode();
                                int spriteIdx = (cropsNhGetSpriteIndexMethod != null)
                                        ? ((Number) cropsNhGetSpriteIndexMethod.invoke(cropCard, te)).intValue()
                                        : growth;
                                hash = hash * 31 + numId;
                                hash = hash * 31 + spriteIdx;
                            }
                        }
                        hash = hash * 31 + (growth / 8);
                    }

                    long posKey = (((long) (te.xCoord & 0x3FFFFFF)) << 38)
                            | (((long) (te.zCoord & 0x3FFFFFF)) << 12)
                            | (te.yCoord & 0xFFFL);
                    seenCropKeysScratch.add(posKey);
                    Integer prev = lastCropHashes.put(posKey, hash);
                    int cy = te.yCoord >> 4;
                    if (prev == null) {
                        if (loadedSubchunks.contains(packKey(cx, cy, cz))) {
                            markDirtyPriority(dim, cx, cy, cz);
                        }
                    } else if (prev != hash) {
                        markDirtyPriority(dim, cx, cy, cz);
                    }
                } catch (Throwable ignored) {}
            });

            // Detect broken/removed crop sticks so their subchunk re-captures cleanly
            Iterator<Map.Entry<Long, Integer>> it = lastCropHashes.entrySet().iterator();
            while (it.hasNext()) {
                long posKey = it.next().getKey();
                if (!seenCropKeysScratch.contains(posKey)) {
                    it.remove();
                    int wx = (int) (posKey >> 38);
                    int wz = (int) ((posKey << 26) >> 38);
                    int wy = (int) (posKey & 0xFFFL);
                    int cx = wx >> 4;
                    int cy = wy >> 4;
                    int cz = wz >> 4;
                    if (Math.abs(cx - pcx) <= chunkRadius && Math.abs(cz - pcz) <= chunkRadius) {
                        markDirtyPriority(dim, cx, cy, cz);
                    }
                }
            }
        } catch (Throwable ignored) {}
    }

    /**
     * Detects fluid type or fill-level changes (>5%) in nearby loaded IFluidHandler tanks/pipes
     * and marks their subchunk dirty so internal fluids update live!
     */
    private void scanFluidChanges(World world, int pcx, int pcz) {
        if (world == null) return;
        int dim = world.provider.dimensionId;
        try {
            forEachNearbyTileEntity(world, pcx, pcz, te -> {
                if (!(te instanceof IFluidHandler)) return;
                try {
                    FluidTankInfo[] tanks = ((IFluidHandler) te).getTankInfo(ForgeDirection.UNKNOWN);
                    int hash = 0;
                    if (tanks != null) {
                        for (FluidTankInfo t : tanks) {
                            if (t != null && t.fluid != null && t.fluid.amount > 0 && t.capacity > 0) {
                                int bucket = (t.fluid.amount * 20) / t.capacity;
                                hash = hash * 31 + t.fluid.getFluidID() * 37 + bucket;
                            }
                        }
                    }
                    long posKey = (((long) (te.xCoord & 0x3FFFFFF)) << 38)
                            | (((long) (te.zCoord & 0x3FFFFFF)) << 12)
                            | (te.yCoord & 0xFFFL);
                    Integer prev = lastFluidHashes.put(posKey, hash);
                    if (prev != null && prev != hash) {
                        markDirtyPriority(dim, te.xCoord >> 4, te.yCoord >> 4, te.zCoord >> 4);
                    }
                } catch (Throwable ignored) {}
            });
            if (lastFluidHashes.size() > 2048) {
                lastFluidHashes.clear();
            }
        } catch (Throwable ignored) {}
    }

    private static boolean inSubchunkBounds(float x, float y, float z) {
        return Float.isFinite(x) && Float.isFinite(y) && Float.isFinite(z)
                && x >= -1.5f && x <= 17.5f
                && y >= -1.5f && y <= 17.5f
                && z >= -1.5f && z <= 17.5f;
    }

    /**
     * On little-endian x86, Minecraft's Tessellator packs RGBA bytes in `raw[base + 5]` as
     * R (bits 0..7), G (8..15), B (16..23), A (24..31). If unset (0), default to opaque white.
     */
    private static int sanitizeColor(int rawColor) {
        return rawColor == 0 ? 0xFFFFFFFF : (rawColor | 0xFF000000);
    }

    private void emitTesrFallbackBox(
            World world, Block block, TileEntity te, int wx, int wy, int wz, int baseX, int baseY, int baseZ,
            Map<Byte, MeshBuilder> builders, MeshBuilder defaultMb) {
        try {
            block.setBlockBoundsBasedOnState(world, wx, wy, wz);
        } catch (Throwable ignored) {}

        float x0 = (float) (wx - baseX + block.getBlockBoundsMinX());
        float y0 = (float) (wy - baseY + block.getBlockBoundsMinY());
        float z0 = (float) (wz - baseZ + block.getBlockBoundsMinZ());
        float x1 = (float) (wx - baseX + block.getBlockBoundsMaxX());
        float y1 = (float) (wy - baseY + block.getBlockBoundsMaxY());
        float z1 = (float) (wz - baseZ + block.getBlockBoundsMaxZ());
        if (x1 <= x0 || y1 <= y0 || z1 <= z0) return;

        String teName = te != null ? te.getClass().getName().toLowerCase(Locale.US) : "";
        String blkName = block.getUnlocalizedName() != null ? block.getUnlocalizedName().toLowerCase(Locale.US) : "";
        MeshBuilder opaqueMb = builders.computeIfAbsent(WireProtocol.LAYER_OPAQUE, k -> new MeshBuilder());

        // 1. Binnie's Mods Compartments (TESR blocks: Wood, Copper, Bronze, Iron, Gold, Diamond) -> SOLID OPAQUE!
        if (te != null && teName.contains("binnie.core.machines") && atlasPacker.isInitialized()) {
            int compSlot = resolveBinnieCompartmentSlot(te);
            if (compSlot >= 0 && compartmentSlots[compSlot] != null) {
                emitBinnieCompartment(wx - baseX, wy - baseY, wz - baseZ, compartmentSlots[compSlot], opaqueMb);
                return;
            }
        }

        // 2. Vanilla Chests, Double Chests, Trapped/Ender Chests & ALL 11 IronChest subtypes!
        //    Opaque chests ALWAYS emit into LAYER_OPAQUE (zero alpha-cutout seam gaps!). Crystal Chest (7) uses CUTOUT.
        boolean isChest = (block instanceof BlockChest) || teName.contains("chest") || blkName.contains("chest");
        if (isChest && atlasPacker.isInitialized()) {
            int slot = resolveChestSkinSlot(te, teName, blkName);
            if (chestSlots[slot] == null) slot = 0;
            if (chestSlots[slot] != null) {
                MeshBuilder chestMb = (slot == 7)
                        ? builders.computeIfAbsent(WireProtocol.LAYER_CUTOUT, k -> new MeshBuilder())
                        : opaqueMb;
                emitRealTexturedChest(world, block, te, wx, wy, wz, baseX, baseY, baseZ, x0, y0, z0, x1, y1, z1, slot, chestMb);
                return;
            }
        }

        // 3. Beacon (obsidian base + glowing core + glass shell)
        if (block == Blocks.beacon) {
            IIcon obsidian = Blocks.obsidian.getIcon(1, 0);
            IIcon core = Blocks.beacon.getIcon(1, 0);
            IIcon glass = Blocks.glass.getIcon(1, 0);
            float bx = wx - baseX, by = wy - baseY, bz = wz - baseZ;
            if (obsidian != null) emitIconBox(opaqueMb, obsidian, 0xFFFFFFFF, bx + 0.125f, by, bz + 0.125f, bx + 0.875f, by + 0.1875f, bz + 0.875f);
            if (core != null) emitIconBox(builders.computeIfAbsent(WireProtocol.LAYER_EMISSIVE, k -> new MeshBuilder()), core, 0xFFFFFFFF, bx + 0.1875f, by + 0.1875f, bz + 0.1875f, bx + 0.8125f, by + 0.8125f, bz + 0.8125f);
            if (glass != null) emitIconBox(builders.computeIfAbsent(WireProtocol.LAYER_TRANSLUCENT, k -> new MeshBuilder()), glass, 0xFFFFFFFF, bx, by, bz, bx + 1.0f, by + 1.0f, bz + 1.0f);
            return;
        }

        // 4. Vanilla Standing & Wall Signs (wooden signboard + post)
        if (block == Blocks.standing_sign || block == Blocks.wall_sign) {
            IIcon planks = Blocks.planks.getIcon(1, 0);
            if (planks != null) {
                float bx = wx - baseX, by = wy - baseY, bz = wz - baseZ;
                if (block == Blocks.standing_sign) {
                    emitIconBox(opaqueMb, planks, 0xFFFFFFFF, bx + 0.44f, by, bz + 0.44f, bx + 0.56f, by + 0.58f, bz + 0.56f);
                    emitIconBox(opaqueMb, planks, 0xFFFFFFFF, bx + 0.06f, by + 0.56f, bz + 0.44f, bx + 0.94f, by + 1.04f, bz + 0.56f);
                } else {
                    int m = world.getBlockMetadata(wx, wy, wz);
                    if (m == 2) emitIconBox(opaqueMb, planks, 0xFFFFFFFF, bx + 0.06f, by + 0.28f, bz + 0.88f, bx + 0.94f, by + 0.78f, bz + 1.0f);
                    else if (m == 3) emitIconBox(opaqueMb, planks, 0xFFFFFFFF, bx + 0.06f, by + 0.28f, bz, bx + 0.94f, by + 0.78f, bz + 0.12f);
                    else if (m == 4) emitIconBox(opaqueMb, planks, 0xFFFFFFFF, bx + 0.88f, by + 0.28f, bz + 0.06f, bx + 1.0f, by + 0.78f, bz + 0.94f);
                    else emitIconBox(opaqueMb, planks, 0xFFFFFFFF, bx, by + 0.28f, bz + 0.06f, bx + 0.12f, by + 0.78f, bz + 0.94f);
                }
                return;
            }
        }

        // 5. Vanilla Mob Heads / Skulls
        if (block == Blocks.skull) {
            IIcon bone = Blocks.quartz_block.getIcon(1, 0);
            if (bone != null) {
                float bx = wx - baseX, by = wy - baseY, bz = wz - baseZ;
                emitIconBox(opaqueMb, bone, 0xFFE5DFD5, bx + 0.25f, by, bz + 0.25f, bx + 0.75f, by + 0.50f, bz + 0.75f);
                return;
            }
        }

        // 6. Generic Read-Only TESR Model Extractor (ModelBase/ModelRenderer & Forge WavefrontObject .obj models
        //    across all 576 GTNH modded TESRs: Thaumcraft, Botania, Forestry, EnderIO, Draconic, BiblioCraft, etc.!)
        IIcon iconTop = safeGetIcon(world, block, wx, wy, wz, 1);
        if (te != null && tesrExtractor.tryEmitGenericTesr(
                Minecraft.getMinecraft(), world, block, te, wx, wy, wz, baseX, baseY, baseZ,
                atlasPacker, opaqueMb, builders.computeIfAbsent(WireProtocol.LAYER_EMISSIVE, k -> new MeshBuilder()),
                iconTop)) {
            return;
        }

        IIcon iconBot = safeGetIcon(world, block, wx, wy, wz, 0);
        IIcon iconN = safeGetIcon(world, block, wx, wy, wz, 2);
        IIcon iconS = safeGetIcon(world, block, wx, wy, wz, 3);
        IIcon iconW = safeGetIcon(world, block, wx, wy, wz, 4);
        IIcon iconE = safeGetIcon(world, block, wx, wy, wz, 5);
        if (iconTop == null) return;

        MeshBuilder targetMb = block.isOpaqueCube() ? opaqueMb : defaultMb;
        int bodyColor = 0xFFFFFFFF;
        addIconQuad(targetMb, iconTop, bodyColor, x0, y1, z1, x1, y1, z1, x1, y1, z0, x0, y1, z0, 0, 1, 0);
        addIconQuad(targetMb, iconBot != null ? iconBot : iconTop, bodyColor, x0, y0, z0, x1, y0, z0, x1, y0, z1, x0, y0, z1, 0, -1, 0);
        addIconQuad(targetMb, iconE != null ? iconE : iconTop, bodyColor, x1, y0, z1, x1, y0, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0);
        addIconQuad(targetMb, iconW != null ? iconW : iconTop, bodyColor, x0, y0, z0, x0, y0, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0);
        addIconQuad(targetMb, iconS != null ? iconS : iconTop, bodyColor, x0, y0, z1, x1, y0, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1);
        addIconQuad(targetMb, iconN != null ? iconN : iconTop, bodyColor, x1, y0, z0, x0, y0, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1);
    }

    // ==================== Draconic PlacedItem, Storage Drawers, JABBA, AE2 & Display Icons ====================

    private static final Map<Class<?>, Method> DRAWER_GET_DIR_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> DRAWER_GET_COUNT_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> DRAWER_IS_SHROUDED_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> DRAWER_GET_DRAWER_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> IDRAWER_IS_EMPTY_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> IDRAWER_GET_PROTO_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> JABBA_GET_STORED_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_BATTERY_STORED_ENERGY_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_DIGITAL_ITEMS_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> GT_DIGITAL_MAX_CACHE = new HashMap<>();
    private static final Map<Class<?>, Field> GT_DIGITAL_CLIENT_COUNT_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> SD_DRAWER_COUNT_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> SD_GET_DRAWER_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> SD_IS_ENABLED_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> SD_IS_EMPTY_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> SD_PROTO_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> SD_COUNT_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> SD_MAX_CAP_CACHE = new HashMap<>();
    private static final Map<Class<?>, Field> JABBA_ORIENT_FIELD_CACHE = new HashMap<>();
    private static final Map<Class<?>, Field> JABBA_SIDE_UPG_FIELD_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> AE2_GET_PART_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> AE2_GET_DISPLAYED_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> AE2_GET_ITEMSTACK_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> AE2_GET_STACKSIZE_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> PLACED_GET_STACK_CACHE = new HashMap<>();
    private static final Map<Class<?>, Field> PLACED_ROT_FIELD_CACHE = new HashMap<>();

    /**
     * Emits real 3D mini-blocks or flat textured multi-pass items for Draconic Evolution's `TilePlacedItem`
     * instead of its dummy glass break-particle fallback box.
     */
    private void emitDraconicPlacedItem(
            Minecraft mc, World world, TileEntity te, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ, Map<Byte, MeshBuilder> builders) {
        if (te == null || !atlasPacker.isInitialized()) return;
        try {
            Method getStackM = findNoArgMethodCached(PLACED_GET_STACK_CACHE, te.getClass(), "getStack");
            ItemStack stack = (getStackM != null) ? (ItemStack) getStackM.invoke(te) : null;
            if (stack == null || stack.getItem() == null) return;

            float rotationDeg = 0f;
            Field rotF = PLACED_ROT_FIELD_CACHE.computeIfAbsent(te.getClass(), c -> findFieldOnClass(c, "rotation"));
            if (rotF != null) {
                Object rv = rotF.get(te);
                if (rv instanceof Number) rotationDeg = ((Number) rv).floatValue();
            }

            int meta = world.getBlockMetadata(wx, wy, wz);
            int brightness = world.getLightBrightnessForSkyBlocks(wx, wy, wz, 0);
            float bx = wx - baseX;
            float by = wy - baseY;
            float bz = wz - baseZ;

            if (stack.getItem() instanceof ItemBlock) {
                Block placedBlk = Block.getBlockFromItem(stack.getItem());
                if (placedBlk != null) {
                    MeshBuilder targetMb = placedBlk.isOpaqueCube()
                            ? builders.computeIfAbsent(WireProtocol.LAYER_OPAQUE, k -> new MeshBuilder())
                            : builders.computeIfAbsent(WireProtocol.LAYER_CUTOUT, k -> new MeshBuilder());
                    emitRotatedMiniBlock(targetMb, placedBlk, stack, bx, by, bz, meta, rotationDeg, brightness);
                    return;
                }
            }

            MeshBuilder cutoutMb = builders.computeIfAbsent(WireProtocol.LAYER_CUTOUT, k -> new MeshBuilder());
            // Meta 0=ceiling (attached to top y=1), 1=floor (y=0), 2=north wall (z=1), 3=south wall (z=0), 4=west wall (x=1), 5=east wall (x=0)
            int faceSide;
            float cx = bx + 0.5f, cy = by + 0.5f, cz = bz + 0.5f;
            switch (meta) {
                case 0: faceSide = 0; cy = by + 0.965f; break;
                case 2: faceSide = 2; cz = bz + 0.965f; break;
                case 3: faceSide = 3; cz = bz + 0.035f; break;
                case 4: faceSide = 4; cx = bx + 0.965f; break;
                case 5: faceSide = 5; cx = bx + 0.035f; break;
                default: faceSide = 1; cy = by + 0.035f; break;
            }
            emitItemStackQuad(mc, cutoutMb, stack, cx, cy, cz, faceSide, 0.27f, rotationDeg, brightness);
        } catch (Throwable ignored) {}
    }

    /**
     * Emits TESR-drawn item icons for GTNH storage & display TileEntities whose block shells come from ISBRH:
     *  - Storage Drawers (1/2/3-Compacting/4-slot, full & half-depth, all 6 facings, respects Concealment Key)
     *  - JABBA Better Barrels (front orientation + any Sticker-upgraded side!)
     *  - Applied Energistics 2 Storage Monitors & Conversion Monitors (on `TileCableBus`)
     *  - Tinkers' Construct Drying Racks, Casting Tables & Casting Basins
     *  - Thaumcraft Arcane Pedestals
     */
    private void emitStorageAndDisplayIcons(
            Minecraft mc, World world, Block block, TileEntity te, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ, Map<Byte, MeshBuilder> builders) {
        if (te == null || !atlasPacker.isInitialized()) return;
        String cls = te.getClass().getName();

        if (cls.startsWith("com.jaquadro.minecraft.storagedrawers.")) {
            emitStorageDrawerIcons(mc, world, block, te, wx, wy, wz, baseX, baseY, baseZ, builders);
        } else if (cls.equals("mcp.mobius.betterbarrels.common.blocks.TileEntityBarrel")) {
            emitJabbaBarrelIcons(mc, world, te, wx, wy, wz, baseX, baseY, baseZ, builders);
        } else if (cls.equals("appeng.tile.networking.TileCableBus")) {
            emitAe2MonitorIcons(mc, world, te, wx, wy, wz, baseX, baseY, baseZ, builders);
        } else if (cls.equals("tconstruct.blocks.logic.DryingRackLogic")
                || cls.equals("tconstruct.smeltery.logic.CastingTableLogic")
                || cls.equals("tconstruct.smeltery.logic.CastingBasinLogic")) {
            emitTConstructDisplayIcon(mc, world, te, cls, wx, wy, wz, baseX, baseY, baseZ, builders);
        } else if (cls.equals("thaumcraft.common.tiles.TilePedestal")) {
            emitThaumcraftPedestalIcon(mc, world, te, wx, wy, wz, baseX, baseY, baseZ, builders);
        }
    }

    private void emitStorageDrawerIcons(
            Minecraft mc, World world, Block block, TileEntity te, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ, Map<Byte, MeshBuilder> builders) {
        try {
            Method shroudedM = findNoArgMethodCached(DRAWER_IS_SHROUDED_CACHE, te.getClass(), "isShrouded");
            if (shroudedM != null && Boolean.TRUE.equals(shroudedM.invoke(te))) return;

            Method dirM = findNoArgMethodCached(DRAWER_GET_DIR_CACHE, te.getClass(), "getDirection");
            Method countM = findNoArgMethodCached(DRAWER_GET_COUNT_CACHE, te.getClass(), "getDrawerCount");
            Method getDrawerM = DRAWER_GET_DRAWER_CACHE.computeIfAbsent(te.getClass(), c -> {
                try { return c.getMethod("getDrawer", int.class); } catch (Throwable t) { return null; }
            });
            if (dirM == null || countM == null || getDrawerM == null) return;

            int dir = ((Number) dirM.invoke(te)).intValue();
            int count = ((Number) countM.invoke(te)).intValue();
            if (count <= 0 || count > 4 || dir < 0 || dir > 5) return;

            try { block.setBlockBoundsBasedOnState(world, wx, wy, wz); } catch (Throwable ignored) {}
            float minX = (float) block.getBlockBoundsMinX();
            float minY = (float) block.getBlockBoundsMinY();
            float minZ = (float) block.getBlockBoundsMinZ();
            float maxX = (float) block.getBlockBoundsMaxX();
            float maxY = (float) block.getBlockBoundsMaxY();
            float maxZ = (float) block.getBlockBoundsMaxZ();

            int brightness = sampleFaceLight(world, wx, wy, wz, dir);
            float bx = wx - baseX, by = wy - baseY, bz = wz - baseZ;

            for (int slot = 0; slot < count; slot++) {
                Object drawer = getDrawerM.invoke(te, slot);
                if (drawer == null) continue;
                Method emptyM = findNoArgMethodCached(IDRAWER_IS_EMPTY_CACHE, drawer.getClass(), "isEmpty");
                if (emptyM != null && Boolean.TRUE.equals(emptyM.invoke(drawer))) continue;
                Method protoM = findNoArgMethodCached(IDRAWER_GET_PROTO_CACHE, drawer.getClass(), "getStoredItemPrototype");
                ItemStack stack = protoM != null ? (ItemStack) protoM.invoke(drawer) : null;
                if (stack == null || stack.getItem() == null) continue;

                float su, sv, half;
                if (count == 1) {
                    su = 0.50f; sv = 0.50f; half = 0.25f;
                } else if (count == 2) {
                    su = 0.50f; sv = (slot == 0) ? 0.72f : 0.28f; half = 0.165f;
                } else if (count == 3) {
                    // Compacting drawer: slot 0 top center, slot 1 bottom-left, slot 2 bottom-right
                    if (slot == 0) { su = 0.50f; sv = 0.73f; }
                    else if (slot == 1) { su = 0.27f; sv = 0.27f; }
                    else { su = 0.73f; sv = 0.27f; }
                    half = 0.155f;
                } else {
                    // 4-slot drawer: 0=top-left, 1=bottom-left, 2=top-right, 3=bottom-right
                    su = (slot < 2) ? 0.27f : 0.73f;
                    sv = ((slot & 1) == 0) ? 0.73f : 0.27f;
                    half = 0.155f;
                }

                emitStorageFaceIcon(mc, builders, stack, bx, by, bz, minX, minY, minZ, maxX, maxY, maxZ, dir, su, sv, half, brightness);
            }
        } catch (Throwable ignored) {}
    }

    private void emitJabbaBarrelIcons(
            Minecraft mc, World world, TileEntity te, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ, Map<Byte, MeshBuilder> builders) {
        try {
            Method storedM = findNoArgMethodCached(JABBA_GET_STORED_CACHE, te.getClass(), "getStoredItemType");
            ItemStack stack = storedM != null ? (ItemStack) storedM.invoke(te) : null;
            if (stack == null || stack.getItem() == null) return;

            Field orientF = JABBA_ORIENT_FIELD_CACHE.computeIfAbsent(te.getClass(), c -> findFieldOnClass(c, "orientation"));
            ForgeDirection front = (orientF != null && orientF.get(te) instanceof ForgeDirection)
                    ? (ForgeDirection) orientF.get(te)
                    : ForgeDirection.NORTH;
            int frontSide = front.ordinal();

            int[] sideUpgrades = null;
            Field upgF = JABBA_SIDE_UPG_FIELD_CACHE.computeIfAbsent(te.getClass(), c -> findFieldOnClass(c, "sideUpgrades"));
            if (upgF != null) {
                Object uv = upgF.get(te);
                if (uv instanceof int[]) sideUpgrades = (int[]) uv;
            }

            float bx = wx - baseX, by = wy - baseY, bz = wz - baseZ;
            for (int side = 0; side < 6; side++) {
                // Emit on primary front face AND any face with a JABBA Sticker upgrade (sideUpgrades[side] == 1)
                boolean hasSticker = (sideUpgrades != null && side < sideUpgrades.length && sideUpgrades[side] == 1);
                if (side != frontSide && !hasSticker) continue;
                int brightness = sampleFaceLight(world, wx, wy, wz, side);
                emitStorageFaceIcon(mc, builders, stack, bx, by, bz, 0f, 0f, 0f, 1f, 1f, 1f, side, 0.50f, 0.50f, 0.23f, brightness);
            }
        } catch (Throwable ignored) {}
    }

    private void emitAe2MonitorIcons(
            Minecraft mc, World world, TileEntity te, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ, Map<Byte, MeshBuilder> builders) {
        try {
            Method getPartM = AE2_GET_PART_CACHE.computeIfAbsent(te.getClass(), c -> {
                try { return c.getMethod("getPart", ForgeDirection.class); } catch (Throwable t) { return null; }
            });
            if (getPartM == null) return;

            float bx = wx - baseX, by = wy - baseY, bz = wz - baseZ;
            for (int side = 0; side < 6; side++) {
                ForgeDirection dir = ForgeDirection.getOrientation(side);
                Object part = getPartM.invoke(te, dir);
                if (part == null) continue;
                Method getDispM = findNoArgMethodCached(AE2_GET_DISPLAYED_CACHE, part.getClass(), "getDisplayed");
                if (getDispM == null) continue;
                Object aeStack = getDispM.invoke(part);
                if (aeStack == null) continue;
                Method toItemM = findNoArgMethodCached(AE2_GET_ITEMSTACK_CACHE, aeStack.getClass(), "getItemStack");
                if (toItemM == null) continue;
                Object isObj = toItemM.invoke(aeStack);
                if (!(isObj instanceof ItemStack)) continue;
                ItemStack stack = (ItemStack) isObj;
                if (stack.getItem() == null) continue;

                int brightness = 0x00F000F0; // AE2 monitors are backlit!
                emitStorageFaceIcon(mc, builders, stack, bx, by, bz, 0f, 0f, 0f, 1f, 1f, 1f, side, 0.50f, 0.54f, 0.21f, brightness);
            }
        } catch (Throwable ignored) {}
    }

    private void emitTConstructDisplayIcon(
            Minecraft mc, World world, TileEntity te, String cls, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ, Map<Byte, MeshBuilder> builders) {
        if (!(te instanceof IInventory)) return;
        try {
            IInventory inv = (IInventory) te;
            if (inv.getSizeInventory() <= 0) return;
            ItemStack stack = inv.getStackInSlot(0);
            if (stack == null || stack.getItem() == null) return;

            int brightness = world.getLightBrightnessForSkyBlocks(wx, wy, wz, 0);
            float bx = wx - baseX, by = wy - baseY, bz = wz - baseZ;
            MeshBuilder cutoutMb = builders.computeIfAbsent(WireProtocol.LAYER_CUTOUT, k -> new MeshBuilder());

            if (cls.endsWith("CastingTableLogic")) {
                emitItemStackQuad(mc, cutoutMb, stack, bx + 0.5f, by + 0.965f, bz + 0.5f, 1, 0.27f, 0f, brightness);
            } else if (cls.endsWith("CastingBasinLogic")) {
                if (stack.getItem() instanceof ItemBlock) {
                    Block pb = Block.getBlockFromItem(stack.getItem());
                    if (pb != null) {
                        emitRotatedMiniBlock(builders.computeIfAbsent(WireProtocol.LAYER_OPAQUE, k -> new MeshBuilder()),
                                pb, stack, bx, by + 0.14f, bz, 1, 0f, brightness);
                        return;
                    }
                }
                emitItemStackQuad(mc, cutoutMb, stack, bx + 0.5f, by + 0.62f, bz + 0.5f, 1, 0.28f, 0f, brightness);
            } else if (cls.endsWith("DryingRackLogic")) {
                int meta = world.getBlockMetadata(wx, wy, wz);
                int side = (meta >= 2 && meta <= 5) ? meta : 3;
                float cx = bx + 0.5f, cy = by + 0.52f, cz = bz + 0.5f;
                if (side == 2) cz = bz + 0.84f;
                else if (side == 3) cz = bz + 0.16f;
                else if (side == 4) cx = bx + 0.84f;
                else if (side == 5) cx = bx + 0.16f;
                emitItemStackQuad(mc, cutoutMb, stack, cx, cy, cz, side, 0.26f, 0f, brightness);
            }
        } catch (Throwable ignored) {}
    }

    private void emitThaumcraftPedestalIcon(
            Minecraft mc, World world, TileEntity te, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ, Map<Byte, MeshBuilder> builders) {
        if (!(te instanceof IInventory)) return;
        try {
            ItemStack stack = ((IInventory) te).getStackInSlot(0);
            if (stack == null || stack.getItem() == null) return;
            int brightness = world.getLightBrightnessForSkyBlocks(wx, wy + 1, wz, 0);
            float bx = wx - baseX, by = wy - baseY, bz = wz - baseZ;
            if (stack.getItem() instanceof ItemBlock) {
                Block pb = Block.getBlockFromItem(stack.getItem());
                if (pb != null) {
                    emitRotatedMiniBlock(builders.computeIfAbsent(WireProtocol.LAYER_OPAQUE, k -> new MeshBuilder()),
                            pb, stack, bx, by + 1.05f, bz, 1, 45f, brightness);
                    return;
                }
            }
            MeshBuilder cutoutMb = builders.computeIfAbsent(WireProtocol.LAYER_CUTOUT, k -> new MeshBuilder());
            // Crossed display quad hovering cleanly above the Arcane Pedestal
            emitItemStackQuad(mc, cutoutMb, stack, bx + 0.5f, by + 1.32f, bz + 0.5f, 3, 0.24f, 0f, brightness);
            emitItemStackQuad(mc, cutoutMb, stack, bx + 0.5f, by + 1.32f, bz + 0.5f, 5, 0.24f, 0f, brightness);
        } catch (Throwable ignored) {}
    }

    /**
     * Places an item icon (or a crisp 2.5D mini-block relief for `ItemBlock`) at `(su, sv)` on the given
     * face (`side = 0..5`) of a storage block with bounds `[minX..maxX, minY..maxY, minZ..maxZ]`.
     */
    private void emitStorageFaceIcon(
            Minecraft mc, Map<Byte, MeshBuilder> builders, ItemStack stack,
            float bx, float by, float bz,
            float minX, float minY, float minZ, float maxX, float maxY, float maxZ,
            int side, float su, float sv, float half, int brightness) {
        final float outBias = 0.016f;
        float cx, cy, cz;
        switch (side) {
            case 2: // North (-Z), looking at face from -Z: left is +X (su=0 -> x=1, su=1 -> x=0)
                cx = bx + (1.0f - su); cy = by + sv; cz = bz + minZ - outBias;
                break;
            case 3: // South (+Z), looking at face from +Z: left is -X (su=0 -> x=0, su=1 -> x=1)
                cx = bx + su; cy = by + sv; cz = bz + maxZ + outBias;
                break;
            case 4: // West (-X), looking at face from -X: left is -Z (su=0 -> z=0, su=1 -> z=1)
                cx = bx + minX - outBias; cy = by + sv; cz = bz + su;
                break;
            case 5: // East (+X), looking at face from +X: left is +Z (su=0 -> z=1, su=1 -> z=0)
                cx = bx + maxX + outBias; cy = by + sv; cz = bz + (1.0f - su);
                break;
            case 1: // Up (+Y)
                cx = bx + su; cy = by + maxY + outBias; cz = bz + sv;
                break;
            default: // Down (-Y)
                cx = bx + su; cy = by + minY - outBias; cz = bz + sv;
                break;
        }

        // For ItemBlock stored in drawers/barrels/monitors, emit a crisp shallow 2.5D textured block relief!
        if (stack.getItem() instanceof ItemBlock) {
            Block blk = Block.getBlockFromItem(stack.getItem());
            if (blk != null) {
                IIcon frontIc = safeItemBlockIcon(blk, 3, stack.getItemDamage());
                if (frontIc != null) {
                    IIcon topIc = safeItemBlockIcon(blk, 1, stack.getItemDamage());
                    IIcon sideIc = safeItemBlockIcon(blk, 4, stack.getItemDamage());
                    if (topIc == null) topIc = frontIc;
                    if (sideIc == null) sideIc = frontIc;
                    int rgb = resolveItemStackRgb(stack, 0, blk);
                    int frontCol = applySmoothLight(toLittleEndianRgb(rgb), brightness, false);
                    int topCol = applySmoothLight(toLittleEndianRgb(rgb), brightness, false);
                    int sideCol = applySmoothLight(scaleLittleEndianColor(toLittleEndianRgb(rgb), 0.78f), brightness, false);
                    MeshBuilder mb = builders.computeIfAbsent(
                            blk.isOpaqueCube() ? WireProtocol.LAYER_OPAQUE : WireProtocol.LAYER_CUTOUT,
                            k -> new MeshBuilder());
                    float d = 0.042f;
                    float h = half * 0.90f;
                    float x0, y0, z0, x1, y1, z1;
                    switch (side) {
                        case 2: x0 = cx - h; x1 = cx + h; y0 = cy - h; y1 = cy + h; z0 = cz - d; z1 = cz + 0.008f; break;
                        case 3: x0 = cx - h; x1 = cx + h; y0 = cy - h; y1 = cy + h; z0 = cz - 0.008f; z1 = cz + d; break;
                        case 4: x0 = cx - d; x1 = cx + 0.008f; y0 = cy - h; y1 = cy + h; z0 = cz - h; z1 = cz + h; break;
                        case 5: x0 = cx - 0.008f; x1 = cx + d; y0 = cy - h; y1 = cy + h; z0 = cz - h; z1 = cz + h; break;
                        case 1: x0 = cx - h; x1 = cx + h; y0 = cy - 0.008f; y1 = cy + d; z0 = cz - h; z1 = cz + h; break;
                        default: x0 = cx - h; x1 = cx + h; y0 = cy - d; y1 = cy + 0.008f; z0 = cz - h; z1 = cz + h; break;
                    }
                    addIconQuad(mb, topIc, topCol, x0, y1, z1, x1, y1, z1, x1, y1, z0, x0, y1, z0, 0, 1, 0);
                    addIconQuad(mb, topIc, sideCol, x0, y0, z0, x1, y0, z0, x1, y0, z1, x0, y0, z1, 0, -1, 0);
                    addIconQuad(mb, side == 5 ? frontIc : sideIc, side == 5 ? frontCol : sideCol, x1, y0, z1, x1, y0, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0);
                    addIconQuad(mb, side == 4 ? frontIc : sideIc, side == 4 ? frontCol : sideCol, x0, y0, z0, x0, y0, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0);
                    addIconQuad(mb, side == 3 ? frontIc : sideIc, side == 3 ? frontCol : sideCol, x0, y0, z1, x1, y0, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1);
                    addIconQuad(mb, side == 2 ? frontIc : sideIc, side == 2 ? frontCol : sideCol, x1, y0, z0, x0, y0, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1);
                    return;
                }
            }
        }

        MeshBuilder cutoutMb = builders.computeIfAbsent(WireProtocol.LAYER_CUTOUT, k -> new MeshBuilder());
        emitItemStackQuad(mc, cutoutMb, stack, cx, cy, cz, side, half, 0f, brightness);
    }

    /**
     * Emits all render passes of an `ItemStack` (including GregTech tinted dusts/ingots/plates/circuits/cells!)
     * as crisp alpha-cutout textured quads centered at `(cx, cy, cz)` facing `side` (`0..5`).
     */
    private void emitItemStackQuad(
            Minecraft mc, MeshBuilder mb, ItemStack stack,
            float cx, float cy, float cz, int side, float half, float rotDeg, int brightness) {
        Item item = stack.getItem();
        if (item == null) return;

        // Orthonormal basis (rx, ry, rz) = right, (ux, uy, uz) = up, (nx, ny, nz) = outward normal
        float nx = 0, ny = 0, nz = 0;
        float rx = 1, ry = 0, rz = 0;
        float ux = 0, uy = 1, uz = 0;
        switch (side) {
            case 0: nx = 0; ny = -1; nz = 0; rx = 1; ry = 0; rz = 0; ux = 0; uy = 0; uz = -1; break;
            case 1: nx = 0; ny = 1;  nz = 0; rx = 1; ry = 0; rz = 0; ux = 0; uy = 0; uz = 1;  break;
            case 2: nx = 0; ny = 0;  nz = -1; rx = -1; ry = 0; rz = 0; ux = 0; uy = 1; uz = 0; break;
            case 3: nx = 0; ny = 0;  nz = 1;  rx = 1;  ry = 0; rz = 0; ux = 0; uy = 1; uz = 0; break;
            case 4: nx = -1; ny = 0; nz = 0;  rx = 0;  ry = 0; rz = 1; ux = 0; uy = 1; uz = 0; break;
            case 5: nx = 1; ny = 0;  nz = 0;  rx = 0;  ry = 0; rz = -1; ux = 0; uy = 1; uz = 0; break;
        }

        if (Math.abs(rotDeg) > 0.1f) {
            float rad = (float) Math.toRadians(rotDeg);
            float c = (float) Math.cos(rad);
            float s = (float) Math.sin(rad);
            float nrx = rx * c + ux * s, nry = ry * c + uy * s, nrz = rz * c + uz * s;
            float nux = -rx * s + ux * c, nuy = -ry * s + uy * c, nuz = -rz * s + uz * c;
            rx = nrx; ry = nry; rz = nrz;
            ux = nux; uy = nuy; uz = nuz;
        }

        int passes = 1;
        try {
            if (item.requiresMultipleRenderPasses()) {
                passes = Math.max(1, Math.min(4, item.getRenderPasses(stack.getItemDamage())));
            }
        } catch (Throwable ignored) {}

        for (int p = 0; p < passes; p++) {
            ActiveAtlasPacker.AtlasSlot slot = atlasPacker.ensureItemStackPassIcon(mc, stack, p);
            if (slot == null) continue;

            int rgb = resolveItemStackRgb(stack, p, null);
            int color = applySmoothLight(toLittleEndianRgb(rgb), brightness, false);

            float off = p * 0.0025f;
            float px = cx + nx * off, py = cy + ny * off, pz = cz + nz * off;
            float x0 = px - rx * half - ux * half, y0 = py - ry * half - uy * half, z0 = pz - rz * half - uz * half;
            float x1 = px + rx * half - ux * half, y1 = py + ry * half - uy * half, z1 = pz + rz * half - uz * half;
            float x2 = px + rx * half + ux * half, y2 = py + ry * half + uy * half, z2 = pz + rz * half + uz * half;
            float x3 = px - rx * half + ux * half, y3 = py - ry * half + uy * half, z3 = pz - rz * half + uz * half;

            float u0 = slot.dstMinU;
            float u1 = slot.dstMaxU;
            float vTop = 1.0f - slot.dstMinV;
            float vBot = 1.0f - slot.dstMaxV;
            mb.addQuad(
                    x0, y0, z0, u0, vBot, color,
                    x1, y1, z1, u1, vBot, color,
                    x2, y2, z2, u1, vTop, color,
                    x3, y3, z3, u0, vTop, color,
                    nx, ny, nz);
        }
    }

    /**
     * Emits a miniature 3D rotated block (0.38 x 0.38 x 0.38) resting against surface `meta` (0..5)
     * for Draconic Evolution `TilePlacedItem` / Tinkers' Casting Basin / Thaumcraft Pedestal.
     */
    private void emitRotatedMiniBlock(
            MeshBuilder mb, Block blk, ItemStack stack,
            float bx, float by, float bz, int meta, float rotDeg, int brightness) {
        int dmg = stack.getItemDamage();
        IIcon top = safeItemBlockIcon(blk, 1, dmg);
        IIcon bot = safeItemBlockIcon(blk, 0, dmg);
        IIcon north = safeItemBlockIcon(blk, 2, dmg);
        IIcon south = safeItemBlockIcon(blk, 3, dmg);
        IIcon west = safeItemBlockIcon(blk, 4, dmg);
        IIcon east = safeItemBlockIcon(blk, 5, dmg);
        if (top == null) top = south != null ? south : north;
        if (top == null) return;
        if (bot == null) bot = top;
        if (north == null) north = top;
        if (south == null) south = top;
        if (west == null) west = top;
        if (east == null) east = top;

        float h = 0.19f;
        float cx = bx + 0.5f, cy = by + 0.5f, cz = bz + 0.5f;
        switch (meta) {
            case 0: cy = by + 1.0f - h; break;
            case 2: cz = bz + 1.0f - h; break;
            case 3: cz = bz + h; break;
            case 4: cx = bx + 1.0f - h; break;
            case 5: cx = bx + h; break;
            default: cy = by + h; break;
        }

        int rgb = resolveItemStackRgb(stack, 0, blk);
        int baseLe = toLittleEndianRgb(rgb);
        int cTop = applySmoothLight(baseLe, brightness, false);
        int cBot = applySmoothLight(scaleLittleEndianColor(baseLe, 0.55f), brightness, false);
        int cNS = applySmoothLight(scaleLittleEndianColor(baseLe, 0.82f), brightness, false);
        int cEW = applySmoothLight(scaleLittleEndianColor(baseLe, 0.65f), brightness, false);

        float rad = (float) Math.toRadians(rotDeg);
        float cos = (float) Math.cos(rad);
        float sin = (float) Math.sin(rad);
        // 8 corners of rotated mini-cube around Y axis
        float[] dx = {-h, h, h, -h};
        float[] dz = {h, h, -h, -h};
        float[] rx = new float[4];
        float[] rz = new float[4];
        for (int i = 0; i < 4; i++) {
            rx[i] = cx + dx[i] * cos - dz[i] * sin;
            rz[i] = cz + dx[i] * sin + dz[i] * cos;
        }
        float y0 = cy - h, y1 = cy + h;
        addIconQuad(mb, top, cTop, rx[0], y1, rz[0], rx[1], y1, rz[1], rx[2], y1, rz[2], rx[3], y1, rz[3], 0, 1, 0);
        addIconQuad(mb, bot, cBot, rx[3], y0, rz[3], rx[2], y0, rz[2], rx[1], y0, rz[1], rx[0], y0, rz[0], 0, -1, 0);
        addIconQuad(mb, south, cNS, rx[0], y0, rz[0], rx[1], y0, rz[1], rx[1], y1, rz[1], rx[0], y1, rz[0], sin, 0, cos);
        addIconQuad(mb, east, cEW, rx[1], y0, rz[1], rx[2], y0, rz[2], rx[2], y1, rz[2], rx[1], y1, rz[1], cos, 0, -sin);
        addIconQuad(mb, north, cNS, rx[2], y0, rz[2], rx[3], y0, rz[3], rx[3], y1, rz[3], rx[2], y1, rz[2], -sin, 0, -cos);
        addIconQuad(mb, west, cEW, rx[3], y0, rz[3], rx[0], y0, rz[0], rx[0], y1, rz[0], rx[3], y1, rz[3], -cos, 0, sin);
    }

    /**
     * Watches nearby Storage Drawers, JABBA Barrels, Draconic PlacedItems, AE2 Storage Monitors,
     * Tinkers' Drying Racks/Casting blocks, and Thaumcraft Pedestals at 1 Hz so item icon changes update live.
     */
    private void scanDisplayTileChanges(World world, int pcx, int pcz) {
        if (world == null) return;
        int dim = world.provider.dimensionId;
        try {
            forEachNearbyTileEntity(world, pcx, pcz, te -> {
                try {
                    String cls = te.getClass().getName();
                    int hash = 0;
                    boolean tracked = false;
                    if (cls.startsWith("com.jaquadro.minecraft.storagedrawers.")) {
                        tracked = true;
                        Method shroudedM = findNoArgMethodCached(DRAWER_IS_SHROUDED_CACHE, te.getClass(), "isShrouded");
                        if (shroudedM != null && Boolean.TRUE.equals(shroudedM.invoke(te))) {
                            hash = 1;
                        }
                        Method countM = findNoArgMethodCached(DRAWER_GET_COUNT_CACHE, te.getClass(), "getDrawerCount");
                        Method getDrawerM = DRAWER_GET_DRAWER_CACHE.computeIfAbsent(te.getClass(), c -> {
                            try { return c.getMethod("getDrawer", int.class); } catch (Throwable t) { return null; }
                        });
                        if (countM != null && getDrawerM != null) {
                            int count = ((Number) countM.invoke(te)).intValue();
                            for (int i = 0; i < Math.min(4, count); i++) {
                                Object d = getDrawerM.invoke(te, i);
                                if (d == null) continue;
                                Method em = findNoArgMethodCached(IDRAWER_IS_EMPTY_CACHE, d.getClass(), "isEmpty");
                                boolean empty = em != null && Boolean.TRUE.equals(em.invoke(d));
                                Method pm = findNoArgMethodCached(IDRAWER_GET_PROTO_CACHE, d.getClass(), "getStoredItemPrototype");
                                ItemStack st = pm != null ? (ItemStack) pm.invoke(d) : null;
                                hash = hash * 31 + (empty ? 1 : 2);
                                hash = hash * 31 + hashItemStackIdentity(st);
                            }
                        }
                    } else if (cls.equals("mcp.mobius.betterbarrels.common.blocks.TileEntityBarrel")) {
                        tracked = true;
                        Method sm = findNoArgMethodCached(JABBA_GET_STORED_CACHE, te.getClass(), "getStoredItemType");
                        hash = hashItemStackIdentity(sm != null ? (ItemStack) sm.invoke(te) : null);
                        Field orientF = JABBA_ORIENT_FIELD_CACHE.computeIfAbsent(te.getClass(), c -> findFieldOnClass(c, "orientation"));
                        if (orientF != null) {
                            Object ov = orientF.get(te);
                            if (ov instanceof ForgeDirection) {
                                hash = hash * 31 + ((ForgeDirection) ov).ordinal();
                            }
                        }
                        Field upgF = JABBA_SIDE_UPG_FIELD_CACHE.computeIfAbsent(te.getClass(), c -> findFieldOnClass(c, "sideUpgrades"));
                        if (upgF != null) {
                            Object uv = upgF.get(te);
                            if (uv instanceof int[]) {
                                for (int sideUpg : (int[]) uv) {
                                    hash = hash * 31 + sideUpg;
                                }
                            }
                        }
                    } else if (cls.equals("appeng.tile.networking.TileCableBus")) {
                        Method getPartM = AE2_GET_PART_CACHE.computeIfAbsent(te.getClass(), c -> {
                            try { return c.getMethod("getPart", ForgeDirection.class); } catch (Throwable t) { return null; }
                        });
                        if (getPartM != null) {
                            for (int side = 0; side < 6; side++) {
                                Object part = getPartM.invoke(te, ForgeDirection.getOrientation(side));
                                if (part == null) continue;
                                Method getDispM = findNoArgMethodCached(AE2_GET_DISPLAYED_CACHE, part.getClass(), "getDisplayed");
                                if (getDispM == null) continue;
                                tracked = true;
                                Object aeStack = getDispM.invoke(part);
                                if (aeStack == null) {
                                    hash = hash * 31 + (side + 1);
                                    continue;
                                }
                                Method toItemM = findNoArgMethodCached(AE2_GET_ITEMSTACK_CACHE, aeStack.getClass(), "getItemStack");
                                Object isObj = toItemM != null ? toItemM.invoke(aeStack) : null;
                                if (isObj instanceof ItemStack) {
                                    hash = hash * 31 + hashItemStackIdentity((ItemStack) isObj);
                                }
                                Method szM = findNoArgMethodCached(AE2_GET_STACKSIZE_CACHE, aeStack.getClass(), "getStackSize");
                                if (szM != null) {
                                    Object sz = szM.invoke(aeStack);
                                    if (sz instanceof Number) {
                                        long cnt = ((Number) sz).longValue();
                                        hash = hash * 31 + (int) (cnt ^ (cnt >>> 32));
                                    }
                                }
                            }
                        }
                    } else if (cls.endsWith(".TilePlacedItem")) {
                        tracked = true;
                        Method gm = findNoArgMethodCached(PLACED_GET_STACK_CACHE, te.getClass(), "getStack");
                        hash = hashItemStackIdentity(gm != null ? (ItemStack) gm.invoke(te) : null);
                    } else if (cls.equals("tconstruct.blocks.logic.DryingRackLogic")
                            || cls.equals("tconstruct.smeltery.logic.CastingTableLogic")
                            || cls.equals("tconstruct.smeltery.logic.CastingBasinLogic")
                            || cls.equals("thaumcraft.common.tiles.TilePedestal")) {
                        tracked = true;
                        if (te instanceof IInventory && ((IInventory) te).getSizeInventory() > 0) {
                            hash = hashItemStackIdentity(((IInventory) te).getStackInSlot(0));
                        }
                    }
                    if (!tracked) return;
                    long posKey = (((long) (te.xCoord & 0x3FFFFFF)) << 38)
                            | (((long) (te.zCoord & 0x3FFFFFF)) << 12)
                            | (te.yCoord & 0xFFFL);
                    Integer prev = lastDisplayHashes.put(posKey, hash);
                    if (prev != null && prev != hash) {
                        markDirtyPriority(dim, te.xCoord >> 4, te.yCoord >> 4, te.zCoord >> 4, true);
                    }
                } catch (Throwable ignored) {}
            });
            if (lastDisplayHashes.size() > 2048) {
                lastDisplayHashes.clear();
            }
        } catch (Throwable ignored) {}
    }

    private static int hashItemStackIdentity(ItemStack st) {
        if (st == null || st.getItem() == null) return 0;
        return Item.getIdFromItem(st.getItem()) * 37 + st.getItemDamage();
    }

    private static IIcon safeItemBlockIcon(Block blk, int side, int meta) {
        try {
            return blk.getIcon(side, meta);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static int resolveItemStackRgb(ItemStack stack, int pass, Block optBlock) {
        try {
            int c = stack.getItem().getColorFromItemStack(stack, pass);
            if ((c & 0xFFFFFF) != 0xFFFFFF && (c & 0xFFFFFF) != 0) return c & 0xFFFFFF;
        } catch (Throwable ignored) {}
        if (optBlock != null) {
            try {
                int bc = optBlock.getRenderColor(stack.getItemDamage());
                if ((bc & 0xFFFFFF) != 0) return bc & 0xFFFFFF;
            } catch (Throwable ignored) {}
        }
        return 0xFFFFFF;
    }

    private static int toLittleEndianRgb(int rgb) {
        int r = (rgb >>> 16) & 0xFF;
        int g = (rgb >>> 8) & 0xFF;
        int b = rgb & 0xFF;
        return 0xFF000000 | (b << 16) | (g << 8) | r;
    }

    private static int scaleLittleEndianColor(int leRgba, float mul) {
        int r = Math.min(255, Math.round((leRgba & 0xFF) * mul));
        int g = Math.min(255, Math.round(((leRgba >>> 8) & 0xFF) * mul));
        int b = Math.min(255, Math.round(((leRgba >>> 16) & 0xFF) * mul));
        return 0xFF000000 | (b << 16) | (g << 8) | r;
    }

    private static int sampleFaceLight(World world, int wx, int wy, int wz, int side) {
        int ox = 0, oy = 0, oz = 0;
        if (side == 0) oy = -1;
        else if (side == 1) oy = 1;
        else if (side == 2) oz = -1;
        else if (side == 3) oz = 1;
        else if (side == 4) ox = -1;
        else if (side == 5) ox = 1;
        try {
            return world.getLightBrightnessForSkyBlocks(wx + ox, wy + oy, wz + oz, 0);
        } catch (Throwable ignored) {
            return -1;
        }
    }

    private static long packCoplanarQuadKey(
            float cx, float cy, float cz, float ex, float ey, float ez, float nx, float ny, float nz) {
        long qx = Math.max(0, Math.min(511, Math.round((cx + 1.0f) * 128.0f)));
        long qy = Math.max(0, Math.min(511, Math.round((cy + 1.0f) * 128.0f)));
        long qz = Math.max(0, Math.min(511, Math.round((cz + 1.0f) * 128.0f)));
        long sx = Math.max(0, Math.min(63, Math.round(ex * 32.0f)));
        long sy = Math.max(0, Math.min(63, Math.round(ey * 32.0f)));
        long sz = Math.max(0, Math.min(63, Math.round(ez * 32.0f)));
        long qnx = Math.max(0, Math.min(15, symRound(nx * 4.0f) + 8));
        long qny = Math.max(0, Math.min(15, symRound(ny * 4.0f) + 8));
        long qnz = Math.max(0, Math.min(15, symRound(nz * 4.0f) + 8));
        return (qx << 55) ^ (qy << 46) ^ (qz << 37) ^ (sx << 31) ^ (sy << 25) ^ (sz << 19)
                ^ (qnx << 12) ^ (qny << 6) ^ qnz;
    }

    private static int symRound(float v) {
        return (int) (v >= 0f ? (v + 0.5f) : (v - 0.5f));
    }

    private static int fnv1aHash(byte[] data) {
        int h = 0x811C9DC5;
        for (int i = 0; i < data.length; i++) {
            h ^= (data[i] & 0xFF);
            h *= 0x01000193;
        }
        return h;
    }

    private void emitEnchantingTableBook(
            World world, Block block, int wx, int wy, int wz, int baseX, int baseY, int baseZ, MeshBuilder mb) {
        IIcon topIcon = safeGetIcon(world, block, wx, wy, wz, 1);
        if (topIcon == null) return;
        float bx = wx - baseX;
        float by = wy - baseY;
        float bz = wz - baseZ;
        // Hovering miniature crimson/gold book above the 0.75-tall enchanting table
        emitIconBox(mb, topIcon, 0xFF5533CC, bx + 0.34f, by + 0.88f, bz + 0.30f, bx + 0.66f, by + 0.95f, bz + 0.70f);
    }

    private void emitIconBox(
            MeshBuilder mb, IIcon icon, int color,
            float x0, float y0, float z0, float x1, float y1, float z1) {
        addIconQuad(mb, icon, color, x0, y1, z1, x1, y1, z1, x1, y1, z0, x0, y1, z0, 0, 1, 0);
        addIconQuad(mb, icon, color, x0, y0, z0, x1, y0, z0, x1, y0, z1, x0, y0, z1, 0, -1, 0);
        addIconQuad(mb, icon, color, x1, y0, z1, x1, y0, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0);
        addIconQuad(mb, icon, color, x0, y0, z0, x0, y0, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0);
        addIconQuad(mb, icon, color, x0, y0, z1, x1, y0, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1);
        addIconQuad(mb, icon, color, x1, y0, z0, x0, y0, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1);
    }

    private int resolveChestSkinSlot(TileEntity te, String teName, String blkName) {
        // Exact IronChest lookup via TileEntityIronChest.getType().getModelTexture()
        if (te != null && teName.contains("ironchest")) {
            try {
                Object type = te.getClass().getMethod("getType").invoke(te);
                if (type != null) {
                    String modelTex = String.valueOf(type.getClass().getMethod("getModelTexture").invoke(type)).toLowerCase(Locale.US);
                    if (modelTex.contains("netherite")) return 11;
                    if (modelTex.contains("darksteel")) return 10;
                    if (modelTex.contains("dirt")) return 9;
                    if (modelTex.contains("obsidian")) return 8;
                    if (modelTex.contains("crystal")) return 7;
                    if (modelTex.contains("silver")) return 5;
                    if (modelTex.contains("copper")) return 4;
                    if (modelTex.contains("diamond")) return 3;
                    if (modelTex.contains("gold")) return 2;
                    if (modelTex.contains("iron") || modelTex.contains("steel")) return 1;
                }
            } catch (Throwable ignored) {}
        }
        if (teName.contains("netherite") || blkName.contains("netherite")) return 11;
        if (teName.contains("darksteel") || blkName.contains("darksteel")) return 10;
        if (teName.contains("dirt") || blkName.contains("dirt")) return 9;
        if (teName.contains("obsidian") || blkName.contains("obsidian")) return 8;
        if (teName.contains("crystal") || blkName.contains("crystal")) return 7;
        if (teName.contains("ender") || blkName.contains("ender")) return 6;
        if (teName.contains("silver") || blkName.contains("silver")) return 5;
        if (teName.contains("copper") || blkName.contains("copper")) return 4;
        if (teName.contains("diamond") || blkName.contains("diamond")) return 3;
        if (teName.contains("gold") || blkName.contains("gold")) return 2;
        if (teName.contains("iron") || blkName.contains("iron")) return 1;
        return 0;
    }

    private int resolveBinnieCompartmentSlot(TileEntity te) {
        try {
            Object machine = te.getClass().getMethod("getMachine").invoke(te);
            if (machine == null) return -1;
            Object pkg = machine.getClass().getMethod("getPackage").invoke(machine);
            if (pkg == null) return -1;
            String pkgName = pkg.getClass().getName().toLowerCase(Locale.US);
            if (!pkgName.contains("compartment")) return -1;
            if (pkgName.contains("diamond")) return 5;
            if (pkgName.contains("gold")) return 4;
            if (pkgName.contains("iron")) return 3;
            if (pkgName.contains("bronze")) return 2;
            if (pkgName.contains("copper")) return 1;
            return 0;
        } catch (Throwable ignored) {
            return -1;
        }
    }

    /**
     * Emits an authentic multi-part Binnie's Mods `ModelCompartment` (4 dark wood/metal corner columns,
     * recessed drawer cabinet body, and warm top lid) sampled from the verified opaque UV regions of
     * `Compartment*.png` (128x128) on `LAYER_OPAQUE` — zero transparent corner clipping!
     */
    private void emitBinnieCompartment(
            float bx, float by, float bz,
            ActiveAtlasPacker.AtlasSlot slot, MeshBuilder mb) {
        int ox = slot.innerX;
        int oy = slot.innerY;
        float sx = slot.innerW / 128.0f;
        float sy = slot.innerH / 128.0f;
        float aw = (float) ActiveAtlasPacker.ATLAS_SIZE;
        float ah = (float) ActiveAtlasPacker.ATLAS_SIZE;
        int w = 0xFFFFFFFF;

        // 1. Main inner cabinet body (0.0625..0.9375, height 0.0..0.9375) using real lid (51,3,8,5) & drawer panel (4,27,8,10)
        float ix0 = bx + 0.0625f, ix1 = bx + 0.9375f;
        float iy0 = by, iy1 = by + 0.9375f;
        float iz0 = bz + 0.0625f, iz1 = bz + 0.9375f;
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 51, 3, 8, 5, w, ix0, iy1, iz1, ix1, iy1, iz1, ix1, iy1, iz0, ix0, iy1, iz0, 0, 1, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 24, 4, 16, 16, w, ix0, iy0, iz0, ix1, iy0, iz0, ix1, iy0, iz1, ix0, iy0, iz1, 0, -1, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 51, 3, 8, 5, w, ix1, iy0, iz1, ix1, iy0, iz0, ix1, iy1, iz0, ix1, iy1, iz1, 1, 0, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 51, 3, 8, 5, w, ix0, iy0, iz0, ix0, iy0, iz1, ix0, iy1, iz1, ix0, iy1, iz0, -1, 0, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 51, 3, 8, 5, w, ix0, iy0, iz1, ix1, iy0, iz1, ix1, iy1, iz1, ix0, iy1, iz1, 0, 0, 1);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 51, 3, 8, 5, w, ix1, iy0, iz0, ix0, iy0, iz0, ix0, iy1, iz0, ix1, iy1, iz0, 0, 0, -1);

        // 2. Four 4x16x4 corner frame columns (`column1..4`) sampled from opaque column texture (4,4,4,16)
        emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 4, 4, 4, 16, bx, by, bz, bx + 0.25f, by + 1.0f, bz + 0.25f);
        emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 4, 4, 4, 16, bx + 0.75f, by, bz, bx + 1.0f, by + 1.0f, bz + 0.25f);
        emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 4, 4, 4, 16, bx, by, bz + 0.75f, bx + 0.25f, by + 1.0f, bz + 1.0f);
        emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 4, 4, 4, 16, bx + 0.75f, by, bz + 0.75f, bx + 1.0f, by + 1.0f, bz + 1.0f);
    }

    /**
     * Emits a watertight Minecraft ModelChest (lower base + upper lid + protruding latch) mapped to the
     * exact 64x64 entity chest UV slot inside the compact Active Atlas.
     */
    private void emitRealTexturedChest(
            World world, Block block, TileEntity te, int wx, int wy, int wz,
            int baseX, int baseY, int baseZ,
            float x0, float y0, float z0, float x1, float y1, float z1,
            int slot, MeshBuilder mb) {
        int meta = world.getBlockMetadata(wx, wy, wz);
        int front = (meta >= 2 && meta <= 5) ? meta : 3;
        // IronChest stores facing in TileEntityIronChest.getFacing() (meta is chest type!)
        if (te != null && te.getClass().getName().toLowerCase(Locale.US).contains("ironchest")) {
            int teFacing = invokeInt(te, "getFacing", front);
            if (teFacing >= 2 && teFacing <= 5) {
                front = teFacing;
            }
        }

        // Exact single-chest ModelChest bounds (0.0625..0.9375, height 0..0.875)
        float bx = wx - baseX;
        float by = wy - baseY;
        float bz = wz - baseZ;

        // Check for Vanilla Double Chest (merge both halves cleanly using real 128x64 normal_double.png!)
        if (slot == 0 && doubleChestSlot != null && block instanceof BlockChest) {
            if (front == 2 || front == 3) {
                if (world.getBlock(wx - 1, wy, wz) == block) {
                    return; // Secondary half: already emitted as part of primary half at wx-1!
                }
                if (world.getBlock(wx + 1, wy, wz) == block) {
                    emitDoubleChest(bx + 0.0625f, by, bz + 0.0625f, bx + 1.9375f, by + 0.875f, bz + 0.9375f, front, mb);
                    return;
                }
            } else {
                if (world.getBlock(wx, wy, wz - 1) == block) {
                    return; // Secondary half: already emitted as part of primary half at wz-1!
                }
                if (world.getBlock(wx, wy, wz + 1) == block) {
                    emitDoubleChest(bx + 0.0625f, by, bz + 0.0625f, bx + 0.9375f, by + 0.875f, bz + 1.9375f, front, mb);
                    return;
                }
            }
        }

        x0 = bx + 0.0625f; x1 = bx + 0.9375f;
        y0 = by;           y1 = by + 0.875f;
        z0 = bz + 0.0625f; z1 = bz + 0.9375f;

        ActiveAtlasPacker.AtlasSlot chestSlot = chestSlots[slot];
        if (chestSlot == null) return;
        int ox = chestSlot.innerX;
        int oy = chestSlot.innerY;
        float sx = chestSlot.innerW / 64.0f;
        float sy = chestSlot.innerH / 64.0f;
        float aw = (float) ActiveAtlasPacker.ATLAS_SIZE;
        float ah = (float) ActiveAtlasPacker.ATLAS_SIZE;

        float yMid = y0 + (y1 - y0) * (10.0f / 14.0f);
        int white = 0xFFFFFFFF;

        // Top & bottom faces
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 14, 0, 14, 14, white, x0, y1, z1, x1, y1, z1, x1, y1, z0, x0, y1, z0, 0, 1, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 28, 19, 14, 14, white, x0, y0, z0, x1, y0, z0, x1, y0, z1, x0, y0, z1, 0, -1, 0);

        // South (+Z)
        int sU = (front == 3) ? 14 : (front == 2 ? 42 : 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, sU, 33, 14, 10, white, x0, y0, z1, x1, y0, z1, x1, yMid, z1, x0, yMid, z1, 0, 0, 1);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, sU, 14, 14, 5, white, x0, yMid, z1, x1, yMid, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1);

        // North (-Z)
        int nU = (front == 2) ? 14 : (front == 3 ? 42 : 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, nU, 33, 14, 10, white, x1, y0, z0, x0, y0, z0, x0, yMid, z0, x1, yMid, z0, 0, 0, -1);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, nU, 14, 14, 5, white, x1, yMid, z0, x0, yMid, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1);

        // East (+X)
        int eU = (front == 5) ? 14 : (front == 4 ? 42 : 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, eU, 33, 14, 10, white, x1, y0, z1, x1, y0, z0, x1, yMid, z0, x1, yMid, z1, 1, 0, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, eU, 14, 14, 5, white, x1, yMid, z1, x1, yMid, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0);

        // West (-X)
        int wU = (front == 4) ? 14 : (front == 5 ? 42 : 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, wU, 33, 14, 10, white, x0, y0, z0, x0, y0, z1, x0, yMid, z1, x0, yMid, z0, -1, 0, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, wU, 14, 14, 5, white, x0, yMid, z0, x0, yMid, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0);

        // Protruding 3D latch
        float cx = (x0 + x1) * 0.5f;
        float cz = (z0 + z1) * 0.5f;
        float ly0 = y0 + 0.44f, ly1 = y0 + 0.69f;
        float lx0 = cx - 0.0625f, lx1 = cx + 0.0625f;
        float lz0 = cz - 0.0625f, lz1 = cz + 0.0625f;
        if (front == 2) emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 1, 1, 2, 4, lx0, ly0, z0 - 0.0625f, lx1, ly1, z0);
        else if (front == 4) emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 1, 1, 2, 4, x0 - 0.0625f, ly0, lz0, x0, ly1, lz1);
        else if (front == 5) emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 1, 1, 2, 4, x1, ly0, lz0, x1 + 0.0625f, ly1, lz1);
        else emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 1, 1, 2, 4, lx0, ly0, z1, lx1, ly1, z1 + 0.0625f);
    }

    /**
     * Emits a seamless 2-block-wide Minecraft ModelLargeChest mapped to `normal_double.png` (128x64, HD-scaled).
     */
    private void emitDoubleChest(
            float x0, float y0, float z0, float x1, float y1, float z1, int front, MeshBuilder mb) {
        if (doubleChestSlot == null) return;
        int ox = doubleChestSlot.innerX;
        int oy = doubleChestSlot.innerY;
        float sx = doubleChestSlot.innerW / 128.0f;
        float sy = doubleChestSlot.innerH / 64.0f;
        float aw = (float) ActiveAtlasPacker.ATLAS_SIZE;
        float ah = (float) ActiveAtlasPacker.ATLAS_SIZE;
        float yMid = y0 + (y1 - y0) * (10.0f / 14.0f);
        int white = 0xFFFFFFFF;

        if (front == 2 || front == 3) {
            // Wide along X (30px wide front/back, 14px wide east/west sides)
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 14, 0, 30, 14, white, x0, y1, z1, x1, y1, z1, x1, y1, z0, x0, y1, z0, 0, 1, 0);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 44, 19, 30, 14, white, x0, y0, z0, x1, y0, z0, x1, y0, z1, x0, y0, z1, 0, -1, 0);

            int sU = (front == 3) ? 14 : 58;
            int nU = (front == 2) ? 14 : 58;
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, sU, 33, 30, 10, white, x0, y0, z1, x1, y0, z1, x1, yMid, z1, x0, yMid, z1, 0, 0, 1);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, sU, 14, 30, 5, white, x0, yMid, z1, x1, yMid, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, nU, 33, 30, 10, white, x1, y0, z0, x0, y0, z0, x0, yMid, z0, x1, yMid, z0, 0, 0, -1);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, nU, 14, 30, 5, white, x1, yMid, z0, x0, yMid, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1);

            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 0, 33, 14, 10, white, x1, y0, z1, x1, y0, z0, x1, yMid, z0, x1, yMid, z1, 1, 0, 0);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 0, 14, 14, 5, white, x1, yMid, z1, x1, yMid, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 44, 33, 14, 10, white, x0, y0, z0, x0, y0, z1, x0, yMid, z1, x0, yMid, z0, -1, 0, 0);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 44, 14, 14, 5, white, x0, yMid, z0, x0, yMid, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0);
        } else {
            // Wide along Z (30px wide east/west front/back, 14px wide north/south sides)
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 14, 0, 30, 14, white, x0, y1, z0, x0, y1, z1, x1, y1, z1, x1, y1, z0, 0, 1, 0);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 44, 19, 30, 14, white, x1, y0, z0, x1, y0, z1, x0, y0, z1, x0, y0, z0, 0, -1, 0);

            int eU = (front == 5) ? 14 : 58;
            int wU = (front == 4) ? 14 : 58;
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, eU, 33, 30, 10, white, x1, y0, z1, x1, y0, z0, x1, yMid, z0, x1, yMid, z1, 1, 0, 0);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, eU, 14, 30, 5, white, x1, yMid, z1, x1, yMid, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, wU, 33, 30, 10, white, x0, y0, z0, x0, y0, z1, x0, yMid, z1, x0, yMid, z0, -1, 0, 0);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, wU, 14, 30, 5, white, x0, yMid, z0, x0, yMid, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0);

            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 0, 33, 14, 10, white, x0, y0, z1, x1, y0, z1, x1, yMid, z1, x0, yMid, z1, 0, 0, 1);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 0, 14, 14, 5, white, x0, yMid, z1, x1, yMid, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 44, 33, 14, 10, white, x1, y0, z0, x0, y0, z0, x0, yMid, z0, x1, yMid, z0, 0, 0, -1);
            addSkinQuad(mb, ox, oy, sx, sy, aw, ah, 44, 14, 14, 5, white, x1, yMid, z0, x0, yMid, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1);
        }

        // Single centered 3D latch
        float cx = (x0 + x1) * 0.5f;
        float cz = (z0 + z1) * 0.5f;
        float ly0 = y0 + 0.44f, ly1 = y0 + 0.69f;
        float lx0 = cx - 0.0625f, lx1 = cx + 0.0625f;
        float lz0 = cz - 0.0625f, lz1 = cz + 0.0625f;
        if (front == 2) emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 1, 1, 2, 4, lx0, ly0, z0 - 0.0625f, lx1, ly1, z0);
        else if (front == 4) emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 1, 1, 2, 4, x0 - 0.0625f, ly0, lz0, x0, ly1, lz1);
        else if (front == 5) emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 1, 1, 2, 4, x1, ly0, lz0, x1 + 0.0625f, ly1, lz1);
        else emitSkinBox(mb, ox, oy, sx, sy, aw, ah, 1, 1, 2, 4, lx0, ly0, z1, lx1, ly1, z1 + 0.0625f);
    }

    private void addSkinQuad(
            MeshBuilder mb, int ox, int oy, float sx, float sy, float aw, float ah,
            int px, int py, int pw, int ph, int color,
            float x0, float y0, float z0, float x1, float y1, float z1,
            float x2, float y2, float z2, float x3, float y3, float z3,
            float nx, float ny, float nz) {
        // Scale ref-space skin coordinates by actual packed slot innerW/innerH (supports HD 32x/64x resource packs!)
        float spx = px * sx;
        float spy = py * sy;
        float spw = pw * sx;
        float sph = ph * sy;
        // Half-texel interior inset prevents RealityKit bilinear filtering from sampling adjacent transparent
        // margins in chest / compartment sheets (eliminates all chest lid/body seam gaps!).
        float padU = spw > 1.0f ? 0.5f : 0.0f;
        float padV = sph > 1.0f ? 0.5f : 0.0f;
        float u0 = (ox + spx + padU) / aw;
        float u1 = (ox + spx + spw - padU) / aw;
        float vTop = 1.0f - (oy + spy + padV) / ah;
        float vBot = 1.0f - (oy + spy + sph - padV) / ah;
        mb.addQuad(
                x0, y0, z0, u0, vBot, color,
                x1, y1, z1, u1, vBot, color,
                x2, y2, z2, u1, vTop, color,
                x3, y3, z3, u0, vTop, color,
                nx, ny, nz);
    }

    private void emitSkinBox(
            MeshBuilder mb, int ox, int oy, float sx, float sy, float aw, float ah,
            int px, int py, int pw, int ph,
            float x0, float y0, float z0, float x1, float y1, float z1) {
        int w = 0xFFFFFFFF;
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, px, py, pw, ph, w, x0, y1, z1, x1, y1, z1, x1, y1, z0, x0, y1, z0, 0, 1, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, px, py, pw, ph, w, x0, y0, z0, x1, y0, z0, x1, y0, z1, x0, y0, z1, 0, -1, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, px, py, pw, ph, w, x1, y0, z1, x1, y0, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, px, py, pw, ph, w, x0, y0, z0, x0, y0, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, px, py, pw, ph, w, x0, y0, z1, x1, y0, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1);
        addSkinQuad(mb, ox, oy, sx, sy, aw, ah, px, py, pw, ph, w, x1, y0, z0, x0, y0, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1);
    }

    private IIcon safeGetIcon(World world, Block block, int wx, int wy, int wz, int side) {
        try {
            IIcon ic = block.getIcon(world, wx, wy, wz, side);
            if (ic != null) return ic;
        } catch (Throwable ignored) {}
        try {
            return block.getIcon(side, world.getBlockMetadata(wx, wy, wz));
        } catch (Throwable ignored) {
            return null;
        }
    }

    private void addIconQuad(
            MeshBuilder mb, IIcon ic, int color,
            float x0, float y0, float z0,
            float x1, float y1, float z1,
            float x2, float y2, float z2,
            float x3, float y3, float z3,
            float nx, float ny, float nz) {
        ActiveAtlasPacker.AtlasSlot slot = atlasPacker.ensureIcon(ic);
        float u0, u1, vTop, vBot;
        if (slot != null) {
            u0 = slot.dstMinU;
            u1 = slot.dstMaxU;
            vTop = 1.0f - slot.dstMinV;
            vBot = 1.0f - slot.dstMaxV;
        } else {
            u0 = ic.getMinU();
            u1 = ic.getMaxU();
            vTop = 1.0f - ic.getMinV();
            vBot = 1.0f - ic.getMaxV();
        }
        mb.addQuad(
                x0, y0, z0, u0, vBot, color,
                x1, y1, z1, u1, vBot, color,
                x2, y2, z2, u1, vTop, color,
                x3, y3, z3, u0, vTop, color,
                nx, ny, nz);
    }

    private void safeResetTessellator(Tessellator tess) {
        tess.setTranslation(0, 0, 0);
        tess.vertexCount = 0;
        tess.rawBufferIndex = 0;
        tess.addedVertices = 0;
        tess.isDrawing = false;
        ensureTessFields();
        try {
            if (tessHasColorField != null) tessHasColorField.setBoolean(tess, false);
            if (tessHasBrightnessField != null) tessHasBrightnessField.setBoolean(tess, false);
        } catch (Throwable ignored) {}
    }

    private static byte[] encodeNearSubchunkV2Local(
            int dim, int cx, int cy, int cz, byte layer,
            float[] vertices, int[] colors, int vertexCount, int[] indices, int indexCount) {
        int payloadLen = 25 + vertexCount * 36 + indexCount * 4;
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put((byte) 0x02);
        buf.putInt(payloadLen);
        buf.putInt(dim);
        buf.putInt(cx);
        buf.putInt(cy);
        buf.putInt(cz);
        buf.put(layer);
        buf.putInt(vertexCount);
        buf.putInt(indexCount);
        for (int i = 0; i < vertexCount; i++) {
            int o = i * 8;
            buf.putFloat(vertices[o]);
            buf.putFloat(vertices[o + 1]);
            buf.putFloat(vertices[o + 2]);
            buf.putFloat(vertices[o + 3]);
            buf.putFloat(vertices[o + 4]);
            buf.putFloat(vertices[o + 5]);
            buf.putFloat(vertices[o + 6]);
            buf.putFloat(vertices[o + 7]);
            buf.putInt(colors[i]);
        }
        for (int i = 0; i < indexCount; i++) {
            buf.putInt(indices[i]);
        }
        return buf.array();
    }

    private static byte[] encodeMeshUnloadLocal(byte kind, int dim, int x, int yOrTier, int z) {
        ByteBuffer buf = ByteBuffer.allocate(22).order(ByteOrder.LITTLE_ENDIAN);
        buf.put((byte) 0x04);
        buf.putInt(17);
        buf.put(kind);
        buf.putInt(dim);
        buf.putInt(x);
        buf.putInt(yOrTier);
        buf.putInt(z);
        return buf.array();
    }

    private static byte[] encodePlayerBeaconLocal(
            int dim, float x, float y, float z, float yawDeg,
            boolean hasLook, int lookX, int lookY, int lookZ) {
        // 33-byte payload: 20-byte legacy prefix + optional 13-byte crosshair target block (100% backward compatible!)
        ByteBuffer buf = ByteBuffer.allocate(38).order(ByteOrder.LITTLE_ENDIAN);
        buf.put((byte) 0x05);
        buf.putInt(33);
        buf.putInt(dim);
        buf.putFloat(x);
        buf.putFloat(y);
        buf.putFloat(z);
        buf.putFloat(yawDeg);
        buf.put((byte) (hasLook ? 1 : 0));
        buf.putInt(lookX);
        buf.putInt(lookY);
        buf.putInt(lookZ);
        return buf.array();
    }

    private static long packKey(int cx, int cy, int cz) {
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

    // ==================== Live Server TPS / MSPT, LSC Power & Dimension Telemetry ====================

    /**
     * Measures real server TPS & MSPT:
     *  - Integrated/local server: reads exact `MinecraftServer.getServer().tickTimeArray` average.
     *  - Dedicated multiplayer server: computes rolling TPS over a 5-second sliding window from
     *    `World.getTotalWorldTime()` vs. monotonic wall-clock `System.nanoTime()` (zero extra packets!).
     */
    private void updateLiveServerTps(World world) {
        if (world == null) return;
        try {
            net.minecraft.server.MinecraftServer srv = net.minecraft.server.MinecraftServer.getServer();
            if (srv != null && srv.tickTimeArray != null && srv.tickTimeArray.length > 0) {
                long sumNs = 0L;
                int count = 0;
                for (long t : srv.tickTimeArray) {
                    if (t > 0L) {
                        sumNs += t;
                        count++;
                    }
                }
                if (count > 0) {
                    float ms = (float) ((sumNs / (double) count) * 1.0e-6);
                    measuredMspt = Math.max(0.1f, ms);
                    measuredTps = Math.min(20.0f, Math.max(0.1f, 1000.0f / Math.max(50.0f, ms)));
                    return;
                }
            }
        } catch (Throwable ignored) {}

        long wt = world.getTotalWorldTime();
        long now = System.nanoTime();
        if (wt == lastObservedWorldTime) return;
        lastObservedWorldTime = wt;

        tpsWorldTicks[tpsSampleCursor] = wt;
        tpsWallNanos[tpsSampleCursor] = now;
        tpsSampleCursor = (tpsSampleCursor + 1) % TPS_WINDOW;
        if (tpsSampleCount < TPS_WINDOW) tpsSampleCount++;

        if (tpsSampleCount >= 4) {
            int oldestIdx = (tpsSampleCount < TPS_WINDOW) ? 0 : tpsSampleCursor;
            int newestIdx = (tpsSampleCursor - 1 + TPS_WINDOW) % TPS_WINDOW;
            long dtTicks = tpsWorldTicks[newestIdx] - tpsWorldTicks[oldestIdx];
            long dtNanos = tpsWallNanos[newestIdx] - tpsWallNanos[oldestIdx];
            if (dtTicks > 0 && dtNanos > 250_000_000L) {
                double secs = dtNanos * 1.0e-9;
                float rawTps = (float) Math.min(20.0, Math.max(0.5, dtTicks / secs));
                // Smooth exponential filter so minor network jitter never causes flicker
                measuredTps = measuredTps * 0.65f + rawTps * 0.35f;
                measuredMspt = (measuredTps >= 19.9f) ? 50.0f * (20.0f / measuredTps) : (1000.0f / Math.max(0.5f, measuredTps));
            }
        }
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

    private static java.lang.reflect.Method gtPollutionGetMethod;
    private static boolean gtPollutionResolved = false;

    /**
     * Pure-Java read-only environment telemetry for real-time Day/Night cycle, Weather, Biome (CropsNH/Forestry),
     * local sky/block light, and GTNH chunk pollution (gibbl). Runs at 1 Hz with zero tick impact.
     */
    private static String sampleEnvironmentFieldsJson(World world, int px, int py, int pz) {
        if (world == null) return "";
        try {
            long rawTime = world.getWorldTime();
            long dayTicks = ((rawTime % 24000L) + 24000L) % 24000L;
            int dayCount = (int) Math.max(0L, rawTime / 24000L) + 1;
            int moonPhase = (int) (((rawTime / 24000L) % 8L + 8L) % 8L);
            float rain = Math.max(0.0f, Math.min(1.0f, world.getRainStrength(1.0f)));
            float thunder = world.isThundering() ? Math.max(0.5f, rain) : 0.0f;

            String biomeName = "Plains";
            float biomeTemp = 0.8f;
            float biomeHumidity = 0.4f;
            boolean canSnow = false;
            try {
                net.minecraft.world.biome.BiomeGenBase bg = world.getBiomeGenForCoords(px, pz);
                if (bg != null) {
                    if (bg.biomeName != null && !bg.biomeName.isEmpty()) biomeName = bg.biomeName;
                    biomeTemp = bg.temperature;
                    biomeHumidity = bg.rainfall;
                    canSnow = bg.getEnableSnow() || bg.temperature <= 0.15f;
                }
            } catch (Throwable ignored) {}

            int cy = Math.max(1, Math.min(254, py));
            int skyLight = 15;
            int blockLight = 0;
            try {
                skyLight = world.getSavedLightValue(net.minecraft.world.EnumSkyBlock.Sky, px, cy, pz);
                blockLight = world.getSavedLightValue(net.minecraft.world.EnumSkyBlock.Block, px, cy, pz);
            } catch (Throwable ignored) {}

            if (!Float.isFinite(biomeTemp)) biomeTemp = 0.8f;
            if (!Float.isFinite(biomeHumidity)) biomeHumidity = 0.4f;
            int pollution = readGtnhChunkPollution(world, px, pz);

            return String.format(
                    Locale.US,
                    ",\"worldTime\":%d,\"dayCount\":%d,\"moonPhase\":%d,\"rainStrength\":%.2f,\"thunderStrength\":%.2f,\"biome\":\"%s\",\"biomeTemp\":%.2f,\"biomeHumidity\":%.2f,\"canSnow\":%s,\"skyLight\":%d,\"blockLight\":%d,\"pollution\":%d",
                    dayTicks,
                    dayCount,
                    moonPhase,
                    rain,
                    thunder,
                    escapeJson(biomeName),
                    biomeTemp,
                    biomeHumidity,
                    canSnow ? "true" : "false",
                    skyLight,
                    blockLight,
                    pollution);
        } catch (Throwable ignored) {
            return "";
        }
    }

    private static int readGtnhChunkPollution(World world, int blockX, int blockZ) {
        try {
            if (!gtPollutionResolved) {
                gtPollutionResolved = true;
                // Check if GTNH Pollution is enabled in GregTech config before querying
                try {
                    Class<?> polCfg = Class.forName("gregtech.common.config.Pollution");
                    Field enF = polCfg.getField("pollution");
                    if (!enF.getBoolean(null)) {
                        return -1;
                    }
                } catch (Throwable ignored) {}
                String[] candidates = {
                    "gregtech.common.pollution.Pollution",
                    "gregtech.common.GT_Pollution"
                };
                for (String clsName : candidates) {
                    try {
                        Class<?> cls = Class.forName(clsName);
                        for (java.lang.reflect.Method m : cls.getMethods()) {
                            if (m.getName().equals("getPollution") && java.lang.reflect.Modifier.isStatic(m.getModifiers())) {
                                Class<?>[] p = m.getParameterTypes();
                                if (p.length == 1 && p[0].getName().contains("ChunkPosition")) {
                                    gtPollutionGetMethod = m;
                                    break;
                                }
                            }
                        }
                        if (gtPollutionGetMethod != null) break;
                    } catch (Throwable ignored) {}
                }
            }
            if (gtPollutionGetMethod != null) {
                Class<?> paramCls = gtPollutionGetMethod.getParameterTypes()[0];
                Object posArg = paramCls.getConstructor(int.class, int.class, int.class)
                        .newInstance(blockX, 0, blockZ);
                Object res = gtPollutionGetMethod.invoke(null, posArg);
                if (res instanceof Number) {
                    int v = ((Number) res).intValue();
                    return v >= 0 ? v : -1;
                }
            }
        } catch (Throwable ignored) {}
        return -1;
    }

    /**
     * Reads live structured metrics ONLY for the exact `(x, y, z)` blocks explicitly assigned by the user
     * inside their Custom Spatial GUIs (EU storage/rate on manually assigned LSC/buffers/machines,
     * Fluid tank fill/capacity on Super Tanks/Iron Tanks, machine progress/status, or Drawer/JABBA counts).
     * Never scans or guesses unassigned blocks automatically!
     */
    private void handleWidgetPollBatch(World world, int[][] coords) {
        if (world == null || coords == null || coords.length == 0 || wsServer == null) return;
        StringBuilder sb = new StringBuilder(256);
        sb.append("{\"widgetPoll\":true,\"blocks\":[");
        int emitted = 0;
        int limit = Math.min(coords.length, 64);
        for (int i = 0; i < limit; i++) {
            int[] c = coords[i];
            if (c == null || c.length < 3) continue;
            int bx = c[0], by = c[1], bz = c[2];
            int targetDim = (c.length >= 4) ? c[3] : Integer.MIN_VALUE;
            if (emitted > 0) sb.append(',');
            if (targetDim != Integer.MIN_VALUE && world.provider != null && targetDim != world.provider.dimensionId) {
                sb.append(String.format(Locale.US, "{\"x\":%d,\"y\":%d,\"z\":%d,\"name\":\"Other Dim\",\"status\":\"Other Dim\"}", bx, by, bz));
            } else {
                sb.append(readAssignedBlockMetricsJson(world, bx, by, bz));
            }
            emitted++;
        }
        sb.append("]}");
        byte[] payload = sb.toString().getBytes(StandardCharsets.UTF_8);
        ByteBuffer buf = ByteBuffer.allocate(5 + payload.length).order(ByteOrder.LITTLE_ENDIAN);
        buf.put((byte) 0x09);
        buf.putInt(payload.length);
        buf.put(payload);
        wsServer.broadcast(buf.array());
    }

    private String readAssignedBlockMetricsJson(World world, int x, int y, int z) {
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
        int blockMeta = 0;
        StringBuilder drawerSlotsJson = null;

        try {
            if (!world.blockExists(x, y, z)) {
                return String.format(Locale.US, "{\"x\":%d,\"y\":%d,\"z\":%d,\"name\":\"Unloaded\",\"status\":\"Unloaded\"}", x, y, z);
            }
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
            long gtRealTankCap = -1L;
            boolean isGtLsc = false;
            boolean isGtBaseTile = teCls.contains("BaseMetaTileEntity");
            boolean needsWailaFallback = false;

            // 1. GregTech BaseMetaTileEntity (LSC, Battery Buffers, Super Chests, Super Tanks, Machines & Hatches)
            if (isGtBaseTile) {
                Object mte = null;
                try {
                    Method mteM = findNoArgMethodCached(MTE_GETTER_CACHE, te.getClass(), "getMetaTileEntity");
                    mte = mteM != null ? mteM.invoke(te) : null;
                } catch (Throwable ignored) {}
                if (mte != null) {
                    try {
                        name = resolveMachineName(mte);
                    } catch (Throwable ignored) {}
                    // MTEDigitalTankBase Void Excess trap: getCapacity() returns Integer.MAX_VALUE; always prefer getRealCapacity()!
                    try {
                        Method realCapM = findNoArgMethodCached(GT_REAL_CAP_CACHE, mte.getClass(), "getRealCapacity");
                        if (realCapM != null) {
                            Object rcObj = realCapM.invoke(mte);
                            if (rcObj instanceof Number && ((Number) rcObj).longValue() > 0L) {
                                gtRealTankCap = ((Number) rcObj).longValue();
                            }
                        }
                    } catch (Throwable ignored) {}
                    if (mte.getClass().getName().contains("LapotronicSuperCapacitor")) {
                        isGtLsc = true;
                        try {
                            Method gsM = findNoArgMethodCached(LSC_GET_STORED_CACHE, mte.getClass(), "getStored");
                            Method gcM = findNoArgMethodCached(LSC_GET_CAP_CACHE, mte.getClass(), "getEnergyCapacity");
                            Object sObj = gsM != null ? gsM.invoke(mte) : null;
                            Object cObj = gcM != null ? gcM.invoke(mte) : null;
                            if (sObj instanceof BigInteger && cObj instanceof BigInteger && ((BigInteger) cObj).signum() > 0) {
                                BigInteger st = (BigInteger) sObj, cap = (BigInteger) cObj;
                                euStored = formatBigEu(st);
                                euCapacity = formatBigEu(cap);
                                double stD = st.doubleValue();
                                double capD = cap.doubleValue();
                                euStoredNum = Double.isFinite(stD) ? stD : -1.0;
                                euCapacityNum = Double.isFinite(capD) ? capD : -1.0;
                                double pct = new BigDecimal(st).multiply(BigDecimal.valueOf(100.0))
                                        .divide(new BigDecimal(cap), 2, RoundingMode.HALF_UP).doubleValue();
                                euPercent = Double.isFinite(pct) ? Math.max(0.0, Math.min(100.0, pct)) : -1.0;
                                Field inF = LSC_IN_LAST_CACHE.computeIfAbsent(mte.getClass(), cls -> findFieldOnClass(cls, "inputLastTick"));
                                Field outF = LSC_OUT_LAST_CACHE.computeIfAbsent(mte.getClass(), cls -> findFieldOnClass(cls, "outputLastTick"));
                                long net = (inF != null ? inF.getLong(mte) : 0L) - (outF != null ? outF.getLong(mte) : 0L);
                                euRateNum = (double) net;
                                euRate = formatSignedEuRate(net);
                                hasEuRate = true;
                            }
                        } catch (Throwable ignored) {}
                    }
                    // 1b. GregTech Battery Buffers (`MTEBasicBatteryBuffer.getStoredEnergy()`)
                    if (euPercent < 0.0) {
                        try {
                            Method batM = findNoArgMethodCached(GT_BATTERY_STORED_ENERGY_CACHE, mte.getClass(), "getStoredEnergy");
                            if (batM != null) {
                                Object arrObj = batM.invoke(mte);
                                if (arrObj instanceof long[]) {
                                    long[] pair = (long[]) arrObj;
                                    if (pair.length >= 2 && pair[1] > 0L) {
                                        long st = Math.max(0L, pair[0]);
                                        long cap = pair[1];
                                        euStored = formatBigEu(BigInteger.valueOf(st));
                                        euCapacity = formatBigEu(BigInteger.valueOf(cap));
                                        euStoredNum = (double) st;
                                        euCapacityNum = (double) cap;
                                        euPercent = Math.max(0.0, Math.min(100.0, (st * 100.0) / (double) cap));
                                    }
                                }
                            }
                        } catch (Throwable ignored) {}
                    }
                    // 1c. GregTech Super Chests & Quantum Chests (`MTEDigitalChestBase` / `IDigitalChest`)
                    if (itemCount < 0L) {
                        try {
                            Method digItemsM = findNoArgMethodCached(GT_DIGITAL_ITEMS_CACHE, mte.getClass(), "getStoredItemData");
                            Method digMaxM = findNoArgMethodCached(GT_DIGITAL_MAX_CACHE, mte.getClass(), "getMaxItemCount");
                            if (digItemsM != null && digMaxM != null) {
                                Object maxObj = digMaxM.invoke(mte);
                                long maxCnt = (maxObj instanceof Number) ? ((Number) maxObj).longValue() : 0L;
                                if (maxCnt > 0L) {
                                    itemCap = maxCnt;
                                    Object itemsObj = digItemsM.invoke(mte);
                                    if (itemsObj instanceof ItemStack[]) {
                                        ItemStack[] arr = (ItemStack[]) itemsObj;
                                        if (arr.length > 0 && arr[0] != null) {
                                            itemName = arr[0].getDisplayName();
                                            itemCount = Math.max(0L, (long) arr[0].stackSize);
                                        }
                                    }
                                    Field cliF = GT_DIGITAL_CLIENT_COUNT_CACHE.computeIfAbsent(mte.getClass(), cls -> findFieldOnClass(cls, "clientItemCount"));
                                    if (cliF != null) {
                                        long cliCnt = cliF.getInt(mte);
                                        if (cliCnt > itemCount) itemCount = cliCnt;
                                    }
                                    if (itemCount < 0L) itemCount = 0L;
                                    status = String.format(Locale.US, "%d / %d", itemCount, itemCap);
                                }
                            }
                        } catch (Throwable ignored) {}
                    }
                }
                if (euPercent < 0.0) {
                    try {
                        Method capM = findNoArgMethodCached(GT_CAP_EU_CACHE, te.getClass(), "getEUCapacity");
                        Method stM = findNoArgMethodCached(GT_STORED_EU_CACHE, te.getClass(), "getStoredEU");
                        if (capM != null && stM != null) {
                            long cap = ((Number) capM.invoke(te)).longValue();
                            if (cap > 0L) {
                                long st = Math.max(0L, ((Number) stM.invoke(te)).longValue());
                                euStored = formatBigEu(BigInteger.valueOf(st));
                                euCapacity = formatBigEu(BigInteger.valueOf(cap));
                                euStoredNum = (double) st;
                                euCapacityNum = (double) cap;
                                euPercent = Math.max(0.0, Math.min(100.0, (st * 100.0) / (double) cap));
                            }
                        }
                    } catch (Throwable ignored) {}
                }
                // P1-1.10: Read EU rate even when euCapacity == 0 (transformers, hatches, dynamos, machines)
                if (euRate.isEmpty()) {
                    try {
                        Method inM = findNoArgMethodCached(GT_AVG_IN_CACHE, te.getClass(), "getAverageElectricInput");
                        Method outM = findNoArgMethodCached(GT_AVG_OUT_CACHE, te.getClass(), "getAverageElectricOutput");
                        if (inM != null && outM != null) {
                            long avgIn = ((Number) inM.invoke(te)).longValue();
                            long avgOut = ((Number) outM.invoke(te)).longValue();
                            long net = avgIn - avgOut;
                            if (euPercent >= 0.0 || avgIn != 0L || avgOut != 0L) {
                                euRateNum = (double) net;
                                euRate = formatSignedEuRate(net);
                                hasEuRate = true;
                            }
                        }
                    } catch (Throwable ignored) {}
                }
                try {
                    Method actM = findNoArgMethodCached(GT_ACTIVE_CACHE, te.getClass(), "isActive");
                    boolean active = actM != null && Boolean.TRUE.equals(actM.invoke(te));
                    Method errM = findNoArgMethodCached(ERROR_ID_GETTER_CACHE, te.getClass(), "getErrorDisplayID");
                    int errId = (errM != null && errM.invoke(te) instanceof Number) ? ((Number) errM.invoke(te)).intValue() : 0;
                    if (errId != 0) {
                        status = (errId & 64) != 0 ? "Incomplete" : ((errId & 128) != 0 ? "Muffler Blocked" : "Maintenance");
                    } else if (itemCount < 0L) {
                        // Preserve Super/Quantum Chest storage readout instead of clobbering it with "Idle"!
                        status = active ? "Running" : "Idle";
                    }
                } catch (Throwable ignored) {}

                try {
                    Method prM = findNoArgMethodCached(GT_PROG_CACHE, te.getClass(), "getProgress");
                    Method mpM = findNoArgMethodCached(GT_MAX_PROG_CACHE, te.getClass(), "getMaxProgress");
                    if (prM != null && mpM != null) {
                        int pr = ((Number) prM.invoke(te)).intValue();
                        int mp = ((Number) mpM.invoke(te)).intValue();
                        if (mp > 0) {
                            progress = Math.max(0f, Math.min(1f, (float) pr / (float) mp));
                            progressText = String.format(Locale.US, "%.1fs / %.1fs", pr / 20.0f, mp / 20.0f);
                        }
                    }
                } catch (Throwable ignored) {}
                // GT5u dedicated MP never syncs fluid/EU/progress/itemCount to client TEs outside ModularUI!
                needsWailaFallback = true;
            }

            // 2. Fluid Tanks (Railcraft Iron/Steel Tank Wall/Gauge/Valve + GT Tanks + OpenBlocks/EnderIO/BuildCraft)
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
                        // Unsynced client TE often returns empty fluid with positive capacity -> poll WAILA NBT!
                        if (!(teCls.contains("railcraft") && teCls.contains("Tank"))) {
                            needsWailaFallback = true;
                        }
                    }
                } else if (te instanceof IFluidHandler || (teCls.contains("railcraft") && teCls.contains("Tank"))) {
                    needsWailaFallback = true;
                }
            } catch (Throwable ignored) {}

            // 2b. Authoritative Dedicated-MP WAILA NBT Enrichment (server-safe, rate-limited, zero crosshair flicker!)
            if (needsWailaFallback) {
                try {
                    wailaNbtPoller.requestIfDue(world, x, y, z);
                    int pollDim = (world.provider != null) ? world.provider.dimensionId : 0;
                    net.minecraft.nbt.NBTTagCompound wTag = wailaNbtPoller.getCached(pollDim, x, y, z);
                    if (wTag != null) {
                        // Fluid extraction: GT "mFluid" -> WAILAPlugins "fluidInfo" list -> Railcraft "tankFluid" -> generic "tank"
                        net.minecraftforge.fluids.FluidStack wFluid = null;
                        long wCap = (gtRealTankCap > 0L) ? gtRealTankCap : 0L;
                        if (wTag.hasKey("mFluid", 10)) {
                            wFluid = net.minecraftforge.fluids.FluidStack.loadFluidStackFromNBT(wTag.getCompoundTag("mFluid"));
                        }
                        if ((wFluid == null || wFluid.amount <= 0) && wTag.hasKey("fluidInfo", 9)) {
                            net.minecraft.nbt.NBTTagList flList = wTag.getTagList("fluidInfo", 10);
                            for (int fi = 0; fi < flList.tagCount(); fi++) {
                                net.minecraft.nbt.NBTTagCompound entry = flList.getCompoundTagAt(fi);
                                long cCap = entry.getInteger("capacity");
                                if (gtRealTankCap <= 0L && cCap > wCap && cCap < Integer.MAX_VALUE) wCap = cCap;
                                if (entry.hasKey("fluid", 10)) {
                                    net.minecraftforge.fluids.FluidStack fs = net.minecraftforge.fluids.FluidStack.loadFluidStackFromNBT(entry.getCompoundTag("fluid"));
                                    if (fs != null && fs.amount > 0) {
                                        wFluid = fs;
                                        if (gtRealTankCap <= 0L && cCap > 0L && cCap < Integer.MAX_VALUE) wCap = cCap;
                                        break;
                                    }
                                }
                            }
                        }
                        if ((wFluid == null || wFluid.amount <= 0) && wTag.hasKey("tankFluid", 10)) {
                            net.minecraft.nbt.NBTTagCompound tf = wTag.getCompoundTag("tankFluid");
                            if (tf.hasKey("fluid", 10)) {
                                wFluid = net.minecraftforge.fluids.FluidStack.loadFluidStackFromNBT(tf.getCompoundTag("fluid"));
                            }
                            if (wCap <= 0L && tf.hasKey("capacity")) wCap = tf.getInteger("capacity");
                        }
                        if ((wFluid == null || wFluid.amount <= 0) && wTag.hasKey("tank", 10)) {
                            net.minecraft.nbt.NBTTagCompound tk = wTag.getCompoundTag("tank");
                            wFluid = net.minecraftforge.fluids.FluidStack.loadFluidStackFromNBT(tk);
                            if (wCap <= 0L && tk.hasKey("Capacity")) wCap = tk.getInteger("Capacity");
                        }
                        if (wFluid != null && wFluid.amount > 0) {
                            long effCap = (wCap > 0L) ? wCap : (fluidCap > 0L ? fluidCap : (long) wFluid.amount);
                            fluidStored = wFluid.amount;
                            fluidCap = Math.max(effCap, fluidStored);
                            fluidName = wFluid.getLocalizedName();
                            fluidPercent = Math.max(0.0, Math.min(100.0, (fluidStored * 100.0) / (double) fluidCap));
                        } else if (wCap > 0L && fluidPercent < 0.0) {
                            fluidCap = wCap;
                            fluidStored = 0L;
                            fluidPercent = 0.0;
                        }

                        // GT Battery Buffer / Machine WAILA NBT ("mStored", "mMax", "AvgIn", "AvgOut")
                        if (wTag.hasKey("mMax")) {
                            long wMax = wTag.getLong("mMax");
                            if (wMax > 0L) {
                                long wSt = Math.max(0L, wTag.getLong("mStored"));
                                euStored = formatBigEu(BigInteger.valueOf(wSt));
                                euCapacity = formatBigEu(BigInteger.valueOf(wMax));
                                euStoredNum = (double) wSt;
                                euCapacityNum = (double) wMax;
                                euPercent = Math.max(0.0, Math.min(100.0, (wSt * 100.0) / (double) wMax));
                                long wNet = wTag.getLong("AvgIn") - wTag.getLong("AvgOut");
                                euRateNum = (double) wNet;
                                euRate = formatSignedEuRate(wNet);
                                hasEuRate = true;
                            }
                        }
                        if (!hasEuRate && (wTag.hasKey("AvgIn") || wTag.hasKey("AvgOut"))) {
                            long wNet = wTag.getLong("AvgIn") - wTag.getLong("AvgOut");
                            euRateNum = (double) wNet;
                            euRate = formatSignedEuRate(wNet);
                            hasEuRate = true;
                        }

                        // GT Multiblock ("progress"/"maxProgress") AND Singleblock ("progressSingleBlock"/"maxProgressSingleBlock")
                        int wPr = 0, wMp = 0;
                        if (wTag.hasKey("maxProgress") && wTag.getInteger("maxProgress") > 0) {
                            wPr = wTag.getInteger("progress");
                            wMp = wTag.getInteger("maxProgress");
                        } else if (wTag.hasKey("maxProgressSingleBlock") && wTag.getInteger("maxProgressSingleBlock") > 0) {
                            wPr = wTag.getInteger("progressSingleBlock");
                            wMp = wTag.getInteger("maxProgressSingleBlock");
                        }
                        if (wMp > 0) {
                            progress = Math.max(0f, Math.min(1f, (float) wPr / (float) wMp));
                            progressText = String.format(Locale.US, "%.1fs / %.1fs", wPr / 20.0f, wMp / 20.0f);
                            if ("Idle".equals(status)) status = "Running";
                        }
                        if (wTag.getBoolean("incompleteStructure")) status = "Incomplete";
                        else if (wTag.getBoolean("hasProblems")) status = "Maintenance";
                        else if (wTag.getBoolean("stutteringSingleBlock")) status = "Power Loss";

                        // GT Super/Quantum Chests ("itemCount" + "itemType")
                        if (wTag.hasKey("itemCount")) {
                            long wCnt = Math.max(0L, wTag.getLong("itemCount"));
                            itemCount = wCnt;
                            if (wTag.hasKey("itemType", 10)) {
                                ItemStack st = ItemStack.loadItemStackFromNBT(wTag.getCompoundTag("itemType"));
                                if (st != null && st.getItem() != null) itemName = st.getDisplayName();
                            }
                            status = (itemCap > 0L) ? String.format(Locale.US, "%d / %d", itemCount, itemCap) : String.valueOf(itemCount);
                        }
                    }
                    if (isGtLsc && euPercent < 0.0 && ("Idle".equals(status) || "Running".equals(status))) {
                        status = status + " (MP LSC EU: bind Battery Buffer)";
                    }
                } catch (Throwable ignored) {}
            }

            // 3. JABBA Barrels, Storage Drawers, AE2 TileCableBus Monitors & Generic IInventory fallback
            try {
                if (teCls.equals("mcp.mobius.betterbarrels.common.blocks.TileEntityBarrel")) {
                    Method sm = findNoArgMethodCached(JABBA_GET_STORED_CACHE, te.getClass(), "getStoredItemType");
                    ItemStack st = sm != null ? (ItemStack) sm.invoke(te) : null;
                    itemCap = invokeInt(te, "getMaxStoredCount", 0);
                    if (st != null) {
                        itemName = st.getDisplayName();
                        itemCount = Math.max(0L, (long) st.stackSize);
                        status = itemCap > 0 ? String.format(Locale.US, "%d / %d", itemCount, itemCap) : String.valueOf(itemCount);
                    } else {
                        // P1-1.10: Always emit itemCount=0 on empty JABBA barrels so < X% alarms fire!
                        itemCount = 0L;
                        status = itemCap > 0 ? String.format(Locale.US, "0 / %d", itemCap) : "Empty";
                    }
                } else if (teCls.contains("storagedrawers")) {
                    Method cntM = findNoArgMethodCached(SD_DRAWER_COUNT_CACHE, te.getClass(), "getDrawerCount");
                    Method getM = SD_GET_DRAWER_CACHE.computeIfAbsent(te.getClass(), cls -> {
                        try { return cls.getMethod("getDrawer", int.class); } catch (Throwable t) { return null; }
                    });
                    Method enM = SD_IS_ENABLED_CACHE.computeIfAbsent(te.getClass(), cls -> {
                        try { return cls.getMethod("isDrawerEnabled", int.class); } catch (Throwable t) { return null; }
                    });
                    if (cntM != null && getM != null) {
                        int dCount = Math.min(8, Math.max(0, ((Number) cntM.invoke(te)).intValue()));
                        long firstKnownCap = -1L;
                        String firstLockedName = "";
                        for (int s = 0; s < dCount; s++) {
                            boolean enabled = (enM == null) || Boolean.TRUE.equals(enM.invoke(te, s));
                            Object drawer = enabled ? getM.invoke(te, s) : null;
                            String sName = "";
                            long sc = 0L;
                            long cap = 0L;
                            ItemStack proto = null;
                            if (drawer != null) {
                                Method emptyM = findNoArgMethodCached(SD_IS_EMPTY_CACHE, drawer.getClass(), "isEmpty");
                                Method protoM = findNoArgMethodCached(SD_PROTO_CACHE, drawer.getClass(), "getStoredItemPrototype");
                                Method scM = findNoArgMethodCached(SD_COUNT_CACHE, drawer.getClass(), "getStoredItemCount");
                                Method capM = findNoArgMethodCached(SD_MAX_CAP_CACHE, drawer.getClass(), "getMaxCapacity");
                                boolean isEmpty = emptyM != null && Boolean.TRUE.equals(emptyM.invoke(drawer));
                                // Keep locked-empty prototype item name even when isEmpty == true!
                                proto = (protoM != null) ? (ItemStack) protoM.invoke(drawer) : null;
                                sc = (!isEmpty && scM != null) ? Math.max(0L, ((Number) scM.invoke(drawer)).longValue()) : 0L;
                                cap = (capM != null) ? Math.max(0L, ((Number) capM.invoke(drawer)).longValue()) : 0L;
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
                                status = cap > 0L ? String.format(Locale.US, "%d / %d", sc, cap) : String.valueOf(sc);
                            }
                        }
                        if (drawerSlotsJson != null) drawerSlotsJson.append(']');
                        if (itemCount < 0L && dCount > 0) {
                            itemCount = 0L;
                            itemCap = Math.max(0L, firstKnownCap);
                            if (!firstLockedName.isEmpty()) itemName = firstLockedName;
                            status = itemCap > 0L ? String.format(Locale.US, "0 / %d", itemCap) : "Empty";
                        }
                    }
                } else {
                    // Wave 3 Deep GTNH Mod Adapters (AE2 Monitors/Emitters, CropsNH, Nuclear Control, Thaumcraft Jars, Botania Mana Pools)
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
                            long totalItems = 0L;
                            long totalCap = 0L;
                            int defaultLimit = Math.max(1, inv.getInventoryStackLimit());
                            String topName = "";
                            int topStack = -1;
                            int scanLimit = Math.min(sz, 540);
                            for (int i = 0; i < scanLimit; i++) {
                                ItemStack st = inv.getStackInSlot(i);
                                if (st != null && st.getItem() != null && st.stackSize > 0) {
                                    totalItems += st.stackSize;
                                    totalCap += Math.min(defaultLimit, Math.max(1, st.getMaxStackSize()));
                                    if (st.stackSize > topStack) {
                                        topStack = st.stackSize;
                                        topName = st.getDisplayName();
                                    }
                                } else {
                                    totalCap += defaultLimit;
                                }
                            }
                            itemCount = totalItems;
                            itemCap = totalCap;
                            itemName = topName;
                            if ("Idle".equals(status)) {
                                status = totalCap > 0L ? String.format(Locale.US, "%d / %d", totalItems, totalCap) : String.valueOf(totalItems);
                            }
                        }
                    }
                }
            } catch (Throwable ignored) {}
        }

        // P1-1.10: Strict finite guards before JSON formatting so NaN/Infinity never corrupt wire JSON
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
          .append(",\"name\":\"").append(escapeJson(name)).append("\"")
          .append(",\"status\":\"").append(escapeJson(status)).append("\"")
          .append(",\"progress\":").append(String.format(Locale.US, "%.4f", progress))
          .append(",\"progressText\":\"").append(escapeJson(progressText)).append("\"");
        if (!modKind.isEmpty()) {
            jb.append(",\"modKind\":\"").append(escapeJson(modKind)).append("\"");
        }
        if (!extraLabel.isEmpty()) {
            jb.append(",\"extraLabel\":\"").append(escapeJson(extraLabel)).append("\"");
        }
        if (customStoredNum >= 0.0) {
            jb.append(",\"customStoredNum\":").append(String.format(Locale.US, "%.2f", customStoredNum));
        }
        if (customCapacityNum > 0.0) {
            jb.append(",\"customCapacityNum\":").append(String.format(Locale.US, "%.2f", customCapacityNum));
        }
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

    // ==================== GregTech Maintenance & Fault Beacons (0x0B) ====================

    private static final Map<Class<?>, Method> MTE_GETTER_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> ERROR_ID_GETTER_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> LOCAL_NAME_GETTER_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> WAS_SHUTDOWN_GETTER_CACHE = new HashMap<>();
    private static final Map<Class<?>, Method> SHUTDOWN_REASON_GETTER_CACHE = new HashMap<>();

    private void scanAndBroadcastAlertBeacons(World world) {
        scanAndBroadcastAlertBeacons(world, false);
    }

    private void scanAndBroadcastAlertBeacons(World world, boolean forceSend) {
        if (world == null || world.loadedTileEntityList == null || wsServer == null || !wsServer.hasClients()) return;
        StringBuilder sb = new StringBuilder(512);
        sb.append("{\"alerts\":[");
        int count = 0;
        Set<Long> emittedPowerfailCoords = new HashSet<>();

        // 1. Live server-synced GregTech Powerfail Tracker (`GTMod.clientProxy().powerfailRenderer.powerfails`)
        //    Captures BOTH singleblock and multiblock power fails across the entire current dimension!
        try {
            Class<?> gtModCls = Class.forName("gregtech.GTMod");
            Method clientProxyM = gtModCls.getMethod("clientProxy");
            Object clientProxy = clientProxyM.invoke(null);
            if (clientProxy != null) {
                Field pfRendF = clientProxy.getClass().getField("powerfailRenderer");
                Object pfRend = pfRendF.get(clientProxy);
                if (pfRend != null) {
                    Field pfMapF = pfRend.getClass().getField("powerfails");
                    Object dimMap = pfMapF.get(pfRend);
                    if (dimMap != null) {
                        int dimId = world.provider.dimensionId;
                        Method getDimM = dimMap.getClass().getMethod("get", int.class);
                        Object coordMap = getDimM.invoke(dimMap, dimId);
                        if (coordMap instanceof Map) {
                            for (Object pfObj : ((Map<?, ?>) coordMap).values()) {
                                if (pfObj == null) continue;
                                Class<?> pfCls = pfObj.getClass();
                                int x = pfCls.getField("x").getInt(pfObj);
                                int y = pfCls.getField("y").getInt(pfObj);
                                int z = pfCls.getField("z").getInt(pfObj);
                                int pfCount = pfCls.getField("count").getInt(pfObj);
                                String label = "GregTech Machine";
                                try {
                                    Object nameRes = pfCls.getMethod("getMTEName").invoke(pfObj);
                                    if (nameRes instanceof String && !((String) nameRes).isEmpty()) {
                                        label = (String) nameRes;
                                    }
                                } catch (Throwable ignored) {}
                                String detail = pfCount > 1 ? ("Power Fail (×" + pfCount + ")") : "Power Fail";
                                try {
                                    float secs = ((Number) pfCls.getMethod("getSecs").invoke(pfObj)).floatValue();
                                    if (secs >= 60f) {
                                        detail += String.format(Locale.US, " · %dm ago", Math.round(secs / 60f));
                                    } else if (secs >= 1f) {
                                        detail += String.format(Locale.US, " · %ds ago", Math.round(secs));
                                    }
                                } catch (Throwable ignored) {}

                                long posKey = (((long) (x & 0x3FFFFFF)) << 38)
                                        | (((long) (z & 0x3FFFFFF)) << 12)
                                        | (y & 0xFFFL);
                                emittedPowerfailCoords.add(posKey);
                                if (count > 0) sb.append(',');
                                sb.append("{\"x\":").append(x)
                                  .append(",\"y\":").append(y)
                                  .append(",\"z\":").append(z)
                                  .append(",\"severity\":\"fault\"")
                                  .append(",\"kind\":\"powerfail\"")
                                  .append(",\"label\":\"").append(escapeJson(label))
                                  .append("\",\"detail\":\"").append(escapeJson(detail))
                                  .append("\"}");
                                count++;
                                if (count >= 64) break;
                            }
                        }
                    }
                }
            }
        } catch (Throwable ignored) {}

        // 2. Loaded GregTech TileEntities: maintenance, structure, muffler, and critical shutdown/powerfail status
        try {
            List<?> tileList = new ArrayList<>(world.loadedTileEntityList);
            for (Object obj : tileList) {
                if (count >= 64) break;
                if (!(obj instanceof TileEntity)) continue;
                TileEntity te = (TileEntity) obj;
                if (te.isInvalid()) continue;

                Class<?> teClass = te.getClass();
                String clsName = teClass.getName();
                // H5 fix: skip passive GregTech cables/wires/pipes/frames (`BaseMetaPipeEntity`, 15k-50k TEs in mid/late bases!)
                if (clsName.contains("BaseMetaPipeEntity")) {
                    continue;
                }
                if (!clsName.contains("BaseMetaTileEntity") && !clsName.contains("gregtech")) {
                    continue;
                }

                Method mteGetter = findNoArgMethodCached(MTE_GETTER_CACHE, teClass, "getMetaTileEntity");
                if (mteGetter == null) continue;

                Object mte = mteGetter.invoke(te);
                if (mte == null) continue;

                int errorId = 0;
                Method errGetter = findNoArgMethodCached(ERROR_ID_GETTER_CACHE, teClass, "getErrorDisplayID");
                if (errGetter != null) {
                    Object res = errGetter.invoke(te);
                    if (res instanceof Number) {
                        errorId = ((Number) res).intValue();
                    }
                }

                // Also detect unexpected critical shutdown / power loss on loaded BaseMetaTileEntity
                boolean wasShutdown = false;
                String shutdownDetail = null;
                long posKey = (((long) (te.xCoord & 0x3FFFFFF)) << 38)
                        | (((long) (te.zCoord & 0x3FFFFFF)) << 12)
                        | (te.yCoord & 0xFFFL);
                if (!emittedPowerfailCoords.contains(posKey)) {
                    Method wsM = findNoArgMethodCached(WAS_SHUTDOWN_GETTER_CACHE, teClass, "wasShutdown");
                    if (wsM != null && Boolean.TRUE.equals(wsM.invoke(te))) {
                        wasShutdown = true;
                        Method reasonM = findNoArgMethodCached(SHUTDOWN_REASON_GETTER_CACHE, teClass, "getLastShutDownReason");
                        if (reasonM != null) {
                            Object reason = reasonM.invoke(te);
                            if (reason != null) {
                                try {
                                    Object disp = reason.getClass().getMethod("getDisplayString").invoke(reason);
                                    if (disp instanceof String && !((String) disp).isEmpty()) {
                                        shutdownDetail = (String) disp;
                                    }
                                } catch (Throwable ignored) {}
                            }
                        }
                    }
                }

                if (errorId == 0 && !wasShutdown) continue;

                String severity;
                String kind;
                String detail;
                if (wasShutdown && errorId == 0) {
                    severity = "fault";
                    kind = "powerfail";
                    detail = (shutdownDetail != null && !shutdownDetail.isEmpty())
                            ? shutdownDetail
                            : "Power Fail / Critical Shutdown";
                } else if ((errorId & 64) != 0) {
                    severity = "fault";
                    kind = "structure";
                    detail = "Incomplete Structure";
                } else if ((errorId & 128) != 0) {
                    severity = "fault";
                    kind = "muffler";
                    detail = "Muffler Obstructed";
                } else if ((errorId & 63) != 0) {
                    severity = "maintenance";
                    kind = "maintenance";
                    List<String> tools = new ArrayList<>();
                    if ((errorId & 1) != 0) tools.add("Wrench");
                    if ((errorId & 2) != 0) tools.add("Screwdriver");
                    if ((errorId & 4) != 0) tools.add("Soft Mallet");
                    if ((errorId & 8) != 0) tools.add("Hard Hammer");
                    if ((errorId & 16) != 0) tools.add("Soldering Iron");
                    if ((errorId & 32) != 0) tools.add("Crowbar");
                    detail = tools.isEmpty() ? "Maintenance Needed" : String.join(", ", tools);
                } else {
                    severity = "fault";
                    kind = "fault";
                    detail = "Fault #" + errorId;
                }

                String label = resolveMachineName(mte);
                if (count > 0) sb.append(',');
                sb.append("{\"x\":").append(te.xCoord)
                  .append(",\"y\":").append(te.yCoord)
                  .append(",\"z\":").append(te.zCoord)
                  .append(",\"severity\":\"").append(escapeJson(severity))
                  .append("\",\"kind\":\"").append(escapeJson(kind))
                  .append("\",\"label\":\"").append(escapeJson(label))
                  .append("\",\"detail\":\"").append(escapeJson(detail != null ? detail : ""))
                  .append("\"}");
                count++;
                if (count >= 64) break;
            }
        } catch (Throwable ignored) {
            // Never crash or lag client tick
        }

        sb.append("]}");
        String payloadJson = sb.toString();
        int h = payloadJson.hashCode();
        if (forceSend || !hasEmittedAlerts || h != lastAlertPayloadHash) {
            lastAlertPayloadHash = h;
            hasEmittedAlerts = true;
            wsServer.broadcast(encodeAlertBeaconsLocal(payloadJson));
        }
    }

    private static Method findNoArgMethodCached(Map<Class<?>, Method> cache, Class<?> cls, String name) {
        if (cache.containsKey(cls)) return cache.get(cls);
        Method found = null;
        try {
            found = cls.getMethod(name);
            found.setAccessible(true);
        } catch (Throwable ignored) {}
        cache.put(cls, found);
        return found;
    }

    private static Boolean readBooleanField(Object target, String fieldName) {
        Class<?> c = target.getClass();
        while (c != null && c != Object.class) {
            try {
                Field f = c.getDeclaredField(fieldName);
                f.setAccessible(true);
                if (f.getType() == boolean.class) {
                    return f.getBoolean(target);
                }
            } catch (NoSuchFieldException ignored) {
                c = c.getSuperclass();
            } catch (Throwable ignored) {
                return null;
            }
        }
        return null;
    }

    private static String resolveMachineName(Object mte) {
        try {
            Method m = findNoArgMethodCached(LOCAL_NAME_GETTER_CACHE, mte.getClass(), "getLocalName");
            if (m != null) {
                Object res = m.invoke(mte);
                if (res instanceof String && !((String) res).isEmpty()) {
                    return (String) res;
                }
            }
        } catch (Throwable ignored) {}
        String simple = mte.getClass().getSimpleName();
        return simple.replace("GT_MetaTileEntity_", "").replace("MTE", "").replace('_', ' ').trim();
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

    private static byte[] encodeAlertBeaconsLocal(String json) {
        byte[] payload = json.getBytes(StandardCharsets.UTF_8);
        ByteBuffer buf = ByteBuffer.allocate(5 + payload.length).order(ByteOrder.LITTLE_ENDIAN);
        buf.put((byte) 0x0B); // ALERT_BEACONS
        buf.putInt(payload.length);
        buf.put(payload);
        return buf.array();
    }

    // ==================== Spatial Tap-to-Inspect (0x08 -> 0x09) ====================

    private void onIncomingClientBinary(byte[] data) {
        if (data == null || data.length < 5) return;
        byte msgType = data[0];
        if (msgType == 0x07 && data.length >= 24) { // CAMERA_FOCUS: honor Base Anchor (mode bit 0x02), nearRadius (1..5), DH flags
            int payloadLen = (data[1] & 0xFF)
                    | ((data[2] & 0xFF) << 8)
                    | ((data[3] & 0xFF) << 16)
                    | ((data[4] & 0xFF) << 24);
            if (payloadLen < 19 || payloadLen > data.length - 5) return;
            int focusDim = (data[5] & 0xFF)
                    | ((data[6] & 0xFF) << 8)
                    | ((data[7] & 0xFF) << 16)
                    | ((data[8] & 0xFF) << 24);
            float fx = Float.intBitsToFloat((data[9] & 0xFF)
                    | ((data[10] & 0xFF) << 8)
                    | ((data[11] & 0xFF) << 16)
                    | ((data[12] & 0xFF) << 24));
            float fy = Float.intBitsToFloat((data[13] & 0xFF)
                    | ((data[14] & 0xFF) << 8)
                    | ((data[15] & 0xFF) << 16)
                    | ((data[16] & 0xFF) << 24));
            float fz = Float.intBitsToFloat((data[17] & 0xFF)
                    | ((data[18] & 0xFF) << 8)
                    | ((data[19] & 0xFF) << 16)
                    | ((data[20] & 0xFF) << 24));
            int modeFlags = data[21] & 0xFF;
            boolean wantBaseAnchor = (modeFlags & 0x02) != 0
                    && Float.isFinite(fx) && Float.isFinite(fy) && Float.isFinite(fz);
            int nextAx = MathHelper.floor_float(fx);
            int nextAy = MathHelper.floor_float(fy);
            int nextAz = MathHelper.floor_float(fz);
            BaseAnchor curAnchor = this.pinnedAnchor;
            if (wantBaseAnchor != curAnchor.pinBaseAnchor
                    || (wantBaseAnchor && (focusDim != curAnchor.dim
                            || nextAx != curAnchor.x || nextAy != curAnchor.y || nextAz != curAnchor.z))) {
                this.pinnedAnchor = wantBaseAnchor
                        ? new BaseAnchor(true, focusDim, nextAx, nextAy, nextAz)
                        : BaseAnchor.NONE;
                pendingRadiusShrinkEvict = true;
                pendingRadiusChange = true;
            }

            int requestedRadius = data[22] & 0xFF;
            if (requestedRadius >= 1 && requestedRadius <= 5) {
                int clamped = Math.min(5, requestedRadius);
                if (clamped != chunkRadius) {
                    if (clamped < chunkRadius) {
                        pendingRadiusShrinkEvict = true;
                    }
                    chunkRadius = clamped;
                    pendingRadiusChange = true;
                }
            }
            int dhFlags = data[23] & 0xFF;
            int packetDhRange = ((modeFlags & 0x01) != 0) ? (dhFlags & 0x0F) : 0; // 0=Off, 1=Near, 2=Med, 3=Far, 4=Ultra, 5=512ch, 6=8km
            int packetDhQuality = (dhFlags >>> 4) & 0x03; // bits 4..5: 0=Fast, 1=Ultra, 2=Max, 3=Extreme <=8x8
            int effectiveDhRange = getWsMaxClientDhRange(this.wsServer, packetDhRange);
            int effectiveDhQuality = (effectiveDhRange > 0 && packetDhRange == 0)
                    ? getWsMaxClientDhQuality(this.wsServer, packetDhQuality)
                    : Math.max(packetDhQuality, getWsMaxClientDhQuality(this.wsServer, packetDhQuality));
            dhLodEngine.setDhConfig(effectiveDhRange, effectiveDhQuality, this.wsServer);
        } else if (msgType == 0x08) { // INSPECT_REQUEST or persisted locked-element VALIDATE request
            int len = (data[1] & 0xFF)
                    | ((data[2] & 0xFF) << 8)
                    | ((data[3] & 0xFF) << 16)
                    | ((data[4] & 0xFF) << 24);
            if (len > 0 && len <= data.length - 5) {
                try {
                    JsonObject json = new JsonParser().parse(new String(data, 5, len, StandardCharsets.UTF_8)).getAsJsonObject();
                    if (json.has("pollBlocks") && json.get("pollBlocks").isJsonArray()) {
                        com.google.gson.JsonArray arr = json.getAsJsonArray("pollBlocks");
                        int n = Math.min(arr.size(), 64);
                        int[][] coords = new int[n][4];
                        for (int i = 0; i < n; i++) {
                            com.google.gson.JsonArray pt = arr.get(i).getAsJsonArray();
                            coords[i][0] = pt.get(0).getAsInt();
                            coords[i][1] = pt.get(1).getAsInt();
                            coords[i][2] = pt.get(2).getAsInt();
                            coords[i][3] = (pt.size() >= 4) ? pt.get(3).getAsInt() : Integer.MIN_VALUE;
                        }
                        if (pendingWidgetPollRequests.size() < 16) {
                            pendingWidgetPollRequests.offer(coords);
                        }
                    } else if (json.has("validateId")) {
                        String vid = json.get("validateId").getAsString();
                        int bx = json.get("x").getAsInt();
                        int by = json.get("y").getAsInt();
                        int bz = json.get("z").getAsInt();
                        String expected = json.has("expectedName") && !json.get("expectedName").isJsonNull()
                                ? json.get("expectedName").getAsString() : "";
                        String liveFlag = (json.has("liveRefresh") && !json.get("liveRefresh").isJsonNull() && json.get("liveRefresh").getAsBoolean()) ? "1" : "0";
                        String dimStr = (json.has("dim") && !json.get("dim").isJsonNull())
                                ? String.valueOf(json.get("dim").getAsInt()) : "";
                        if (pendingValidateRequests.size() < 64) {
                            pendingValidateRequests.offer(new String[] { vid, String.valueOf(bx), String.valueOf(by), String.valueOf(bz), expected, liveFlag, dimStr });
                        }
                    } else if (json.has("cancel") && json.get("cancel").getAsBoolean()) {
                        pendingInspectRequests.offer(new double[0]);
                    } else {
                        double fx = json.get("fx").getAsDouble();
                        double fy = json.get("fy").getAsDouble();
                        double fz = json.get("fz").getAsDouble();
                        if (Double.isFinite(fx) && Double.isFinite(fy) && Double.isFinite(fz) && pendingInspectRequests.size() < 32) {
                            if (json.has("dim") && !json.get("dim").isJsonNull()) {
                                pendingInspectRequests.offer(new double[] { fx, fy, fz, (double) json.get("dim").getAsInt() });
                            } else {
                                pendingInspectRequests.offer(new double[] { fx, fy, fz });
                            }
                        }
                    }
                } catch (RuntimeException malformed) {
                    GTNHVisionMod.LOG.warn("Ignoring malformed inspect request");
                }
            }
        }
    }

    /**
     * Validates a persisted duplicated/locked WAILA element's target `(x, y, z)` on reconnect/relaunch
     * without disturbing the user's active live WAILA capture stream!
     */
    private void handleValidateRequest(World world, String[] req) {
        LanWebSocketServer ws = this.wsServer;
        if (world == null || ws == null || req.length < 5) return;
        String validateId = req[0];
        int bx = Integer.parseInt(req[1]);
        int by = Integer.parseInt(req[2]);
        int bz = Integer.parseInt(req[3]);
        String expectedName = req[4];
        boolean liveRefresh = req.length >= 6 && "1".equals(req[5]);
        Integer requestedDim = null;
        if (req.length >= 7 && req[6] != null && !req[6].isEmpty()) {
            try {
                requestedDim = Integer.valueOf(Integer.parseInt(req[6]));
            } catch (NumberFormatException ignored) {}
        }

        // P1-1.9: Dimension guard — never validate/capture a locked card from another dimension!
        int currentDim = (world.provider != null) ? world.provider.dimensionId : 0;
        if (requestedDim != null && requestedDim.intValue() != currentDim) {
            waila.invalidatePinnedHash(validateId);
            if (liveRefresh) {
                return;
            }
            String displayName = (expectedName != null && !expectedName.isEmpty()) ? expectedName : "Other Dimension";
            String errMsg = "Block is in dimension " + requestedDim + " (currently in dim " + currentDim + ")";
            StringBuilder ob = new StringBuilder(256);
            ob.append("{\"x\":").append(bx)
              .append(",\"y\":").append(by)
              .append(",\"z\":").append(bz)
              .append(",\"meta\":0")
              .append(",\"name\":\"").append(escapeJson(displayName)).append("\"")
              .append(",\"mod\":\"minecraft\",\"category\":\"validate\"")
              .append(",\"status\":\"Other Dim\"")
              .append(",\"statusColor\":\"orange\"")
              .append(",\"progress\":-1,\"progressText\":\"\",\"euText\":\"\",\"lines\":[],\"items\":[]")
              .append(",\"validateId\":\"").append(escapeJson(validateId)).append("\"")
              .append(",\"isValid\":false")
              .append(",\"wailaError\":\"").append(escapeJson(errMsg)).append("\"}");
            byte[] payload = ob.toString().getBytes(StandardCharsets.UTF_8);
            ByteBuffer buf = ByteBuffer.allocate(5 + payload.length).order(ByteOrder.LITTLE_ENDIAN);
            buf.put((byte) 0x09);
            buf.putInt(payload.length);
            buf.put(payload);
            ws.broadcast(buf.array());
            return;
        }

        boolean loaded = world.blockExists(bx, by, bz);
        Block block = loaded ? safeGetBlock(world, bx, by, bz) : null;
        boolean valid = loaded && block != null && block.getMaterial() != Material.air;
        String actualName = valid ? block.getLocalizedName() : "Air";
        if (valid) {
            TileEntity te = world.getTileEntity(bx, by, bz);
            if (te != null && (te.getClass().getName().contains("BaseMetaTileEntity") || te.getClass().getName().contains("gregtech"))) {
                try {
                    Method mteGetter = findNoArgMethodCached(MTE_GETTER_CACHE, te.getClass(), "getMetaTileEntity");
                    Object mte = mteGetter != null ? mteGetter.invoke(te) : null;
                    if (mte != null) actualName = resolveMachineName(mte);
                } catch (Throwable ignored) {}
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

        if (!valid) {
            // P1-1.1: Clear cached pixel hash when target becomes invalid so recovery on chunk reload isn't suppressed!
            waila.invalidatePinnedHash(validateId);
        }

        StringBuilder sb = new StringBuilder(256);
        sb.append("{\"x\":").append(bx)
          .append(",\"y\":").append(by)
          .append(",\"z\":").append(bz)
          .append(",\"meta\":0")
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
        sb.append("}");
        String responseJson = sb.toString();
        if (valid && liveRefresh) {
            // Periodic round-robin live refresh: skip blank validation packet & only broadcast when PNG pixels change!
            waila.requestOneShot(world, bx, by, bz, responseJson, ws, validateId, false);
            return;
        }
        byte[] payload = responseJson.getBytes(StandardCharsets.UTF_8);
        ByteBuffer buf = ByteBuffer.allocate(5 + payload.length).order(ByteOrder.LITTLE_ENDIAN);
        buf.put((byte) 0x09);
        buf.putInt(payload.length);
        buf.put(payload);
        ws.broadcast(buf.array());
        if (valid) {
            // Initial connect/reconnect or manual refresh: force a fresh 1:1 WAILA PNG capture immediately!
            waila.requestOneShot(world, bx, by, bz, responseJson, ws, validateId, true);
        }
    }

    private void handleInspectRequest(World world, double fx, double fy, double fz) {
        if (world == null || wsServer == null) return;
        GTNHVisionMod.LOG.info("Inspect request: fx={}, fy={}, fz={}", fx, fy, fz);

        // VR face-boundary snap: check exact floor first, then nearest non-air block in a 3x3x3 neighborhood
        int bx = MathHelper.floor_double(fx);
        int by = MathHelper.floor_double(fy);
        int bz = MathHelper.floor_double(fz);
        if (by < 0 || by > 255 || !world.blockExists(bx, Math.max(0, Math.min(255, by)), bz)) {
            return;
        }

        Block block = safeGetBlock(world, bx, by, bz);
        if (block == null || block.getMaterial() == Material.air) {
            int bestX = bx, bestY = by, bestZ = bz;
            Block bestBlock = null;
            double bestDistSq = Double.MAX_VALUE;
            for (int dy = -1; dy <= 1; dy++) {
                for (int dz = -1; dz <= 1; dz++) {
                    for (int dx = -1; dx <= 1; dx++) {
                        int px = bx + dx;
                        int py = by + dy;
                        int pz = bz + dz;
                        Block b = safeGetBlock(world, px, py, pz);
                        if (b != null && b.getMaterial() != Material.air) {
                            double cx = px + 0.5 - fx;
                            double cy = py + 0.5 - fy;
                            double cz = pz + 0.5 - fz;
                            double d2 = cx * cx + cy * cy + cz * cz;
                            boolean isTE = world.getTileEntity(px, py, pz) != null;
                            double score = isTE ? d2 * 0.75 : d2;
                            if (score < bestDistSq) {
                                bestDistSq = score;
                                bestBlock = b;
                                bestX = px;
                                bestY = py;
                                bestZ = pz;
                            }
                        }
                    }
                }
            }
            if (bestBlock != null) {
                bx = bestX;
                by = bestY;
                bz = bestZ;
                block = bestBlock;
            }
        }

        if (block == null || block.getMaterial() == Material.air) {
            String airJson = String.format(
                    Locale.US,
                    "{\"x\":%d,\"y\":%d,\"z\":%d,\"meta\":0,\"name\":\"Air\",\"mod\":\"minecraft\",\"category\":\"block\",\"status\":\"Empty\",\"statusColor\":\"cyan\",\"progress\":-1,\"progressText\":\"\",\"euText\":\"\",\"lines\":[\"Pos: %d, %d, %d\"],\"items\":[]}",
                    bx, by, bz, bx, by, bz);
            waila.request(world, bx, by, bz, airJson, wsServer);
            return;
        }

        int meta = world.getBlockMetadata(bx, by, bz);
        TileEntity te = world.getTileEntity(bx, by, bz);

        String name = block.getLocalizedName();
        String modId = "minecraft";
        try {
            GameRegistry.UniqueIdentifier uid = GameRegistry.findUniqueIdentifierFor(block);
            if (uid != null && uid.modId != null) {
                modId = uid.modId;
            }
        } catch (Throwable ignored) {}

        String category = "block";
        String status = "Block";
        String statusColor = "cyan";
        float progress = -1.0f;
        String progressText = "";
        String euText = "";
        List<String> lines = new ArrayList<>();
        List<String> items = new ArrayList<>();

        // 1. GregTech Machine / Multiblock / Pipe Inspection
        if (te != null && (te.getClass().getName().contains("BaseMetaTileEntity") || te.getClass().getName().contains("gregtech"))) {
            category = "gt_machine";
            try {
                Method mteGetter = findNoArgMethodCached(MTE_GETTER_CACHE, te.getClass(), "getMetaTileEntity");
                Object mte = mteGetter != null ? mteGetter.invoke(te) : null;
                if (mte != null) {
                    name = resolveMachineName(mte);
                    modId = "gregtech";
                }

                // Active & Progress
                boolean active = invokeBool(te, "isActive", false);
                int prog = invokeInt(te, "getProgress", 0);
                int maxProg = invokeInt(te, "getMaxProgress", 0);
                int errId = invokeInt(te, "getErrorDisplayID", 0);

                if (errId != 0) {
                    status = (errId & 64) != 0 ? "Incomplete Structure"
                           : (errId & 128) != 0 ? "Muffler Obstructed"
                           : "Maintenance Needed";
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
                    float secLeft = Math.max(0f, (maxProg - prog) / 20.0f);
                    progressText = String.format(Locale.US, "%d%% (%.1fs left)", Math.round(progress * 100f), secLeft);
                }

                long storedEu = invokeLong(te, "getStoredEU", 0L);
                long maxEu = invokeLong(te, "getEUCapacity", 0L);
                long avgIn = invokeLong(te, "getAverageElectricInput", 0L);
                long avgOut = invokeLong(te, "getAverageElectricOutput", 0L);
                if (maxEu > 0 || avgIn > 0 || avgOut > 0) {
                    String rate = avgIn > 0 ? ("+" + formatCompact(avgIn) + " EU/t")
                                : avgOut > 0 ? ("-" + formatCompact(avgOut) + " EU/t")
                                : "0 EU/t";
                    euText = maxEu > 0
                            ? (rate + " · " + formatCompact(storedEu) + " / " + formatCompact(maxEu) + " EU")
                            : rate;
                }
            } catch (Throwable ignored) {}
        }

        // 2. Fluid Tank / Pipe Info (Railcraft + IFluidHandler across UNKNOWN & VALID_DIRECTIONS)
        if (te != null) {
            try {
                FluidTankInfo[] tanks = readTileFluidTanks(te);
                if (tanks != null) {
                    for (FluidTankInfo tank : tanks) {
                        if (tank != null && tank.fluid != null && tank.fluid.amount > 0) {
                            String fname = tank.fluid.getLocalizedName();
                            lines.add(String.format(Locale.US, "Fluid: %s (%s / %s L)",
                                    fname, formatCompact(tank.fluid.amount), formatCompact(tank.capacity)));
                            if (lines.size() >= 3) break;
                        }
                    }
                }
            } catch (Throwable ignored) {}
        }

        // 3. Chest / Machine Inventory Summary (IInventory)
        if (te instanceof IInventory) {
            try {
                IInventory inv = (IInventory) te;
                if ("block".equals(category)) {
                    category = "storage";
                    status = "Storage";
                    statusColor = "cyan";
                }
                int size = inv.getSizeInventory();
                int scanLimit = Math.min(size, 540);
                int usedSlots = 0;
                Map<String, Long> counts = new HashMap<>();
                for (int i = 0; i < scanLimit; i++) {
                    ItemStack st = inv.getStackInSlot(i);
                    if (st != null && st.stackSize > 0) {
                        usedSlots++;
                        String iname = st.getDisplayName();
                        counts.put(iname, Long.valueOf(counts.getOrDefault(iname, Long.valueOf(0L)).longValue() + (long) st.stackSize));
                    }
                }
                if (size > 0) {
                    lines.add(String.format(Locale.US, "Slots: %d / %d used%s", usedSlots, size, size > scanLimit ? " (sampled)" : ""));
                }
                List<Map.Entry<String, Long>> sorted = new ArrayList<>(counts.entrySet());
                sorted.sort((a, b) -> Long.compare(b.getValue().longValue(), a.getValue().longValue()));
                for (int i = 0; i < Math.min(5, sorted.size()); i++) {
                    items.add(sorted.get(i).getKey() + " ×" + sorted.get(i).getValue());
                }
            } catch (Throwable ignored) {}
        }

        // 3b. Wave 3 Deep GTNH Mod Adapters (AE2 Monitor/Emitter, CropsNH, Nuclear Control, Thaumcraft Jar, Botania Pool)
        ModMetricAdapters.AdaptedMetrics adaptedInspect = (te != null) ? ModMetricAdapters.extract(te, meta) : null;
        if (adaptedInspect != null) {
            category = adaptedInspect.modKind;
            if (adaptedInspect.displayNameOverride != null && !adaptedInspect.displayNameOverride.isEmpty()) {
                name = adaptedInspect.displayNameOverride;
            }
            status = adaptedInspect.status;
            statusColor = adaptedInspect.statusColor;
            progress = adaptedInspect.progress;
            progressText = adaptedInspect.progressText;
            for (String extraLine : adaptedInspect.inspectLines) {
                lines.add(extraLine);
            }
            if (adaptedInspect.hasItem && adaptedInspect.itemCount > 0L && !adaptedInspect.itemName.isEmpty()) {
                items.add(adaptedInspect.itemName + " ×" + adaptedInspect.itemCount);
            }
        }

        // Always include coordinates + light level
        int skyL = world.getSavedLightValue(EnumSkyBlock.Sky, bx, Math.min(255, by + 1), bz);
        int blkL = world.getSavedLightValue(EnumSkyBlock.Block, bx, Math.min(255, by + 1), bz);
        lines.add(String.format(Locale.US, "Pos: %d, %d, %d · Light %d/%d", bx, by, bz, skyL, blkL));

        // Build 0x09 INSPECT_RESPONSE JSON
        StringBuilder sb = new StringBuilder(512);
        sb.append("{\"x\":").append(bx)
          .append(",\"y\":").append(by)
          .append(",\"z\":").append(bz)
          .append(",\"meta\":").append(meta)
          .append(",\"name\":\"").append(escapeJson(name))
          .append("\",\"mod\":\"").append(escapeJson(modId))
          .append("\",\"category\":\"").append(escapeJson(category))
          .append("\",\"status\":\"").append(escapeJson(status))
          .append("\",\"statusColor\":\"").append(escapeJson(statusColor))
          .append("\",\"progress\":").append(String.format(Locale.US, "%.3f", progress))
          .append(",\"progressText\":\"").append(escapeJson(progressText))
          .append("\",\"euText\":\"").append(escapeJson(euText)).append("\"");
        if (adaptedInspect != null) {
            sb.append(",\"modKind\":\"").append(escapeJson(adaptedInspect.modKind)).append("\"")
              .append(",\"extraLabel\":\"").append(escapeJson(adaptedInspect.extraLabel)).append("\"");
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
        waila.request(world, bx, by, bz, sb.toString(), wsServer);
    }

    private static Block safeGetBlock(World world, int x, int y, int z) {
        if (y < 0 || y > 255) return null;
        try {
            return world.getBlock(x, y, z);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static boolean invokeBool(Object obj, String method, boolean def) {
        try {
            Method m = obj.getClass().getMethod(method);
            Object r = m.invoke(obj);
            return (r instanceof Boolean) ? (Boolean) r : def;
        } catch (Throwable ignored) {
            return def;
        }
    }

    private static int invokeInt(Object obj, String method, int def) {
        try {
            Method m = obj.getClass().getMethod(method);
            Object r = m.invoke(obj);
            return (r instanceof Number) ? ((Number) r).intValue() : def;
        } catch (Throwable ignored) {
            return def;
        }
    }

    private static long invokeLong(Object obj, String method, long def) {
        try {
            Method m = obj.getClass().getMethod(method);
            Object r = m.invoke(obj);
            return (r instanceof Number) ? ((Number) r).longValue() : def;
        } catch (Throwable ignored) {
            return def;
        }
    }

    private static String formatCompact(long v) {
        if (Math.abs(v) >= 1_000_000L) return String.format(Locale.US, "%.1fM", v / 1_000_000.0);
        if (Math.abs(v) >= 1_000L) return String.format(Locale.US, "%.1fk", v / 1_000.0);
        return Long.toString(v);
    }


    static final class MeshBuilder {
        float[] verts = new float[1024];
        int[] colors = new int[128];
        int vertexCount = 0;
        int[] indices = new int[512];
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
            pushIndex(base);
            pushIndex(base + 1);
            pushIndex(base + 2);
            pushIndex(base);
            pushIndex(base + 2);
            pushIndex(base + 3);
        }

        void addTriangle(
                float x0, float y0, float z0, float u0, float v0, int c0,
                float x1, float y1, float z1, float u1, float v1, int c1,
                float x2, float y2, float z2, float u2, float v2, int c2,
                float nx, float ny, float nz) {
            int base = vertexCount;
            pushVert(x0, y0, z0, nx, ny, nz, u0, v0, c0);
            pushVert(x1, y1, z1, nx, ny, nz, u1, v1, c1);
            pushVert(x2, y2, z2, nx, ny, nz, u2, v2, c2);
            pushIndex(base);
            pushIndex(base + 1);
            pushIndex(base + 2);
        }

        private void pushVert(float px, float py, float pz, float nx, float ny, float nz, float u, float v, int rgba) {
            int off = vertexCount * 8;
            if (off + 8 > verts.length) {
                float[] next = new float[verts.length * 2];
                System.arraycopy(verts, 0, next, 0, verts.length);
                verts = next;
            }
            if (vertexCount + 1 > colors.length) {
                int[] nextC = new int[colors.length * 2];
                System.arraycopy(colors, 0, nextC, 0, colors.length);
                colors = nextC;
            }
            verts[off] = px;
            verts[off + 1] = py;
            verts[off + 2] = pz;
            verts[off + 3] = nx;
            verts[off + 4] = ny;
            verts[off + 5] = nz;
            verts[off + 6] = u;
            verts[off + 7] = v;
            colors[vertexCount] = rgba;
            vertexCount++;
        }

        private void pushIndex(int idx) {
            if (indexCount + 1 > indices.length) {
                int[] next = new int[indices.length * 2];
                System.arraycopy(indices, 0, next, 0, indices.length);
                indices = next;
            }
            indices[indexCount++] = idx;
        }
    }
}
