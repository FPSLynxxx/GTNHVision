package com.picode.gtnhvision.engine;

import com.picode.gtnhvision.GTNHVisionMod;
import cpw.mods.fml.relauncher.Side;
import cpw.mods.fml.relauncher.SideOnly;
import io.netty.channel.Channel;
import io.netty.channel.ChannelHandler;
import io.netty.channel.ChannelHandlerContext;
import io.netty.channel.ChannelInboundHandlerAdapter;
import io.netty.channel.ChannelPipeline;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.Collections;
import java.util.EnumMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import net.minecraft.client.Minecraft;
import net.minecraft.nbt.NBTTagCompound;
import net.minecraft.tileentity.TileEntity;
import net.minecraft.util.MovingObjectPosition;
import net.minecraft.world.World;

/**
 * Server-safe, zero-crosshair-flicker headless WAILA NBT poller for Custom UI block widgets on dedicated multiplayer.
 *
 * Enforces all 5 server-safety invariants proven necessary by `Waila-1.19.34.jar` bytecode:
 * 1. Dimension & bounds guard (`0 <= y < 256`, active `world.provider.dimensionId` only)
 * 2. Loaded-chunk + TileEntity + 128-block distance guard (`world.blockExists` prevents server chunk force-loading!)
 * 3. Per-tick outbound rate limit (max 3 requests/tick) + per-block 1000 ms cooldown
 * 4. Wildcard `"*"` key set so fallback `te.writeToNBT` works for TEs without a dedicated WAILA NBT provider
 * 5. Netty inbound interceptor installed before WAILA's `"TENBTData"` handler: caches `tag.copy()` into a bounded
 *    256-entry map and swallows forwarding ONLY for widget-polled replies that match neither `mc.objectMouseOver`
 *    nor `WailaCaptureEngine`'s active/pinned capture target.
 */
@SideOnly(Side.CLIENT)
public final class WailaNbtPoller {

    private static final String HANDLER_NAME = "GTNHVisionWailaCache";
    private static final int MAX_CACHE_ENTRIES = 256;
    private static final long CACHE_TTL_MS = 30_000L;
    private static final long BLOCK_COOLDOWN_MS = 1_000L;
    private static final int MAX_REQUESTS_PER_TICK = 3;
    private static final double MAX_DIST_SQ = 128.0 * 128.0;
    private static final HashSet<String> WILDCARD_KEYS = new HashSet<>(Collections.singletonList("*"));

    private static final class CachedEntry {
        final int dim;
        final NBTTagCompound tag;
        final long storedAtMs;

        CachedEntry(int dim, NBTTagCompound tag, long storedAtMs) {
            this.dim = dim;
            this.tag = tag;
            this.storedAtMs = storedAtMs;
        }
    }

    private final ConcurrentHashMap<Long, CachedEntry> nbtCache = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<Long, Long> pendingWidgetPollKeys = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<Long, Long> lastRequestMs = new ConcurrentHashMap<>();
    private volatile int activeDim = Integer.MIN_VALUE;

    private volatile boolean initialized = false;
    private volatile boolean unavailable = false;
    private Object wailaWrapper;
    private Method mSendToServer;
    private Constructor<?> cTERequest;
    private Class<?> cTENBTData;
    private Field fTENBTDataTag;
    private Channel hookedChannel;
    private int requestsThisTick = 0;
    private volatile WailaCaptureEngine wailaEngine;

    public void attachWailaEngine(WailaCaptureEngine engine) {
        this.wailaEngine = engine;
    }

    public void onTickBegin() {
        requestsThisTick = 0;
    }

    public void clearCache() {
        activeDim = Integer.MIN_VALUE;
        nbtCache.clear();
        pendingWidgetPollKeys.clear();
        lastRequestMs.clear();
    }

    public void shutdown() {
        clearCache();
        Channel ch = hookedChannel;
        hookedChannel = null;
        if (ch != null) {
            try {
                ChannelPipeline p = ch.pipeline();
                if (p != null && p.get(HANDLER_NAME) != null) {
                    p.remove(HANDLER_NAME);
                }
            } catch (Throwable ignored) {}
        }
    }

    public NBTTagCompound getCached(int x, int y, int z) {
        int dim = activeDim;
        if (dim == Integer.MIN_VALUE) {
            Minecraft mc = Minecraft.getMinecraft();
            if (mc != null && mc.theWorld != null && mc.theWorld.provider != null) {
                dim = mc.theWorld.provider.dimensionId;
            }
        }
        return getCached(dim, x, y, z);
    }

    public NBTTagCompound getCached(int dim, int x, int y, int z) {
        long key = packPos(x, y, z);
        CachedEntry e = nbtCache.get(key);
        if (e == null) return null;
        if (e.dim != dim || System.currentTimeMillis() - e.storedAtMs > CACHE_TTL_MS) {
            nbtCache.remove(key, e);
            return null;
        }
        return e.tag;
    }

    /**
     * Requests fresh authoritative server NBT for `(x, y, z)` if all 5 server-safety invariants pass.
     */
    public void requestIfDue(World world, int x, int y, int z) {
        if (unavailable || world == null || world.provider == null || y < 0 || y >= 256) return;
        int dim = world.provider.dimensionId;
        if (activeDim != dim) {
            clearCache();
            activeDim = dim;
        }
        if (requestsThisTick >= MAX_REQUESTS_PER_TICK) return;
        Minecraft mc = Minecraft.getMinecraft();
        if (mc == null || mc.thePlayer == null || mc.theWorld != world) return;
        if (!world.blockExists(x, y, z)) return;
        double dx = (x + 0.5) - mc.thePlayer.posX;
        double dy = (y + 0.5) - mc.thePlayer.posY;
        double dz = (z + 0.5) - mc.thePlayer.posZ;
        if (dx * dx + dy * dy + dz * dz > MAX_DIST_SQ) return;

        TileEntity te = world.getTileEntity(x, y, z);
        if (te == null) return;

        long key = packPos(x, y, z);
        long now = System.currentTimeMillis();
        Long prev = lastRequestMs.get(key);
        if (prev != null && (now - prev.longValue()) < BLOCK_COOLDOWN_MS) return;

        if (!ensureInitialized()) return;

        try {
            Object msg = cTERequest.newInstance(te, new HashSet<String>(WILDCARD_KEYS));
            pendingWidgetPollKeys.put(key, now);
            lastRequestMs.put(key, now);
            requestsThisTick++;
            mSendToServer.invoke(wailaWrapper, msg);
            if (nbtCache.size() > MAX_CACHE_ENTRIES || lastRequestMs.size() > MAX_CACHE_ENTRIES) {
                pruneExpired(now);
            }
        } catch (Throwable ignored) {}
    }

    private boolean ensureInitialized() {
        if (initialized) return !unavailable;
        initialized = true;
        try {
            Class<?> pktHandlerCls = Class.forName("mcp.mobius.waila.network.WailaPacketHandler");
            Field instField = pktHandlerCls.getField("INSTANCE");
            wailaWrapper = instField.get(null);
            if (wailaWrapper == null) {
                unavailable = true;
                return false;
            }
            Class<?> iMsgCls = Class.forName("mcp.mobius.waila.network.IWailaMessage");
            mSendToServer = wailaWrapper.getClass().getMethod("sendToServer", iMsgCls);

            Class<?> reqCls = Class.forName("mcp.mobius.waila.network.Message0x01TERequest");
            cTERequest = reqCls.getConstructor(TileEntity.class, HashSet.class);

            cTENBTData = Class.forName("mcp.mobius.waila.network.Message0x02TENBTData");
            fTENBTDataTag = cTENBTData.getDeclaredField("tag");
            fTENBTDataTag.setAccessible(true);

            if (!installNettyInterceptor(wailaWrapper)) {
                unavailable = true;
                GTNHVisionMod.LOG.warn("WailaNbtPoller disabled (failed closed: Netty interceptor could not be installed)");
                return false;
            }
            return true;
        } catch (Throwable t) {
            unavailable = true;
            GTNHVisionMod.LOG.info("WailaNbtPoller disabled (WAILA network internals unavailable: {})", t.getMessage());
            return false;
        }
    }

    @SuppressWarnings("unchecked")
    private boolean installNettyInterceptor(Object wrapper) {
        try {
            Field channelsField = null;
            Class<?> cur = wrapper.getClass();
            while (cur != null && channelsField == null) {
                try {
                    channelsField = cur.getDeclaredField("channels");
                } catch (NoSuchFieldException ignored) {
                    cur = cur.getSuperclass();
                }
            }
            if (channelsField == null) return false;
            channelsField.setAccessible(true);
            Object mapObj = channelsField.get(wrapper);
            if (!(mapObj instanceof EnumMap)) return false;
            Object clientChannel = ((EnumMap<?, ?>) mapObj).get(Side.CLIENT);
            if (!(clientChannel instanceof Channel)) return false;

            Channel ch = (Channel) clientChannel;
            ChannelPipeline pipe = ch.pipeline();
            if (pipe == null) return false;
            if (pipe.get(HANDLER_NAME) != null) {
                pipe.remove(HANDLER_NAME);
            }

            // Locate WAILA's TENBTData handler (SimpleNetworkWrapper registers it as SimpleChannelHandlerWrapper)
            String targetName = null;
            for (String name : pipe.names()) {
                ChannelHandler h = pipe.get(name);
                if (name.contains("TENBTData") || (h != null && h.toString().contains("TENBTData"))) {
                    targetName = name;
                    break;
                }
            }

            ChannelInboundHandlerAdapter interceptor = new ChannelInboundHandlerAdapter() {
                @Override
                public void channelRead(ChannelHandlerContext ctx, Object msg) throws Exception {
                    if (msg != null && cTENBTData != null && cTENBTData.isInstance(msg)) {
                        try {
                            NBTTagCompound tag = (NBTTagCompound) fTENBTDataTag.get(msg);
                            if (tag != null && tag.hasKey("WailaX") && tag.hasKey("WailaY") && tag.hasKey("WailaZ")) {
                                int wx = tag.getInteger("WailaX");
                                int wy = tag.getInteger("WailaY");
                                int wz = tag.getInteger("WailaZ");
                                long key = packPos(wx, wy, wz);
                                long now = System.currentTimeMillis();
                                Minecraft mc = Minecraft.getMinecraft();
                                int pktDim = (mc != null && mc.theWorld != null && mc.theWorld.provider != null)
                                        ? mc.theWorld.provider.dimensionId
                                        : Integer.MIN_VALUE;
                                int expectedDim = activeDim;
                                if (pktDim != Integer.MIN_VALUE && (expectedDim == Integer.MIN_VALUE || pktDim == expectedDim)) {
                                    nbtCache.put(key, new CachedEntry(pktDim, (NBTTagCompound) tag.copy(), now));
                                    if (nbtCache.size() > MAX_CACHE_ENTRIES) {
                                        pruneExpired(now);
                                    }
                                }

                                Long polledAt = pendingWidgetPollKeys.get(key);
                                if (polledAt != null && (now - polledAt.longValue()) <= 5_000L) {
                                    pendingWidgetPollKeys.remove(key);
                                    if (!isActiveCrosshairOrWailaTarget(wx, wy, wz)) {
                                        // Swallow so widget polling never flickers the player's live in-game WAILA HUD!
                                        return;
                                    }
                                }
                            }
                        } catch (Throwable ignored) {}
                    }
                    super.channelRead(ctx, msg);
                }
            };

            if (targetName != null) {
                pipe.addBefore(targetName, HANDLER_NAME, interceptor);
            } else {
                // Insert right after codec so msg is already decoded as Message0x02TENBTData (never before codec!)
                String lastCodec = null;
                for (String name : pipe.names()) {
                    if (name.contains("Codec") || name.contains("IndexedCodec")) {
                        lastCodec = name;
                    }
                }
                if (lastCodec != null) {
                    pipe.addAfter(lastCodec, HANDLER_NAME, interceptor);
                } else {
                    return false;
                }
            }
            hookedChannel = ch;
            GTNHVisionMod.LOG.info("WailaNbtPoller Netty interceptor installed on WAILA client channel");
            return true;
        } catch (Throwable t) {
            GTNHVisionMod.LOG.warn("WailaNbtPoller Netty hook skipped: {}", t.getMessage());
            return false;
        }
    }

    private boolean isActiveCrosshairOrWailaTarget(int wx, int wy, int wz) {
        try {
            Minecraft mc = Minecraft.getMinecraft();
            if (mc != null) {
                MovingObjectPosition mop = mc.objectMouseOver;
                if (mop != null && mop.typeOfHit == MovingObjectPosition.MovingObjectType.BLOCK
                        && mop.blockX == wx && mop.blockY == wy && mop.blockZ == wz) {
                    return true;
                }
            }
            WailaCaptureEngine eng = this.wailaEngine;
            if (eng != null && eng.isTargetingBlock(wx, wy, wz)) {
                return true;
            }
        } catch (Throwable ignored) {}
        return false;
    }

    private void pruneExpired(long now) {
        Iterator<Map.Entry<Long, CachedEntry>> it = nbtCache.entrySet().iterator();
        while (it.hasNext()) {
            Map.Entry<Long, CachedEntry> e = it.next();
            if (now - e.getValue().storedAtMs > CACHE_TTL_MS || nbtCache.size() > MAX_CACHE_ENTRIES) {
                it.remove();
            }
        }
        Iterator<Map.Entry<Long, Long>> pit = pendingWidgetPollKeys.entrySet().iterator();
        while (pit.hasNext()) {
            if (now - pit.next().getValue().longValue() > 5_000L) {
                pit.remove();
            }
        }
        Iterator<Map.Entry<Long, Long>> lit = lastRequestMs.entrySet().iterator();
        while (lit.hasNext()) {
            if (now - lit.next().getValue().longValue() > CACHE_TTL_MS) {
                lit.remove();
            }
        }
    }

    private static long packPos(int x, int y, int z) {
        return (((long) (x & 0x3FFFFFF)) << 38) | (((long) (z & 0x3FFFFFF)) << 12) | (long) (y & 0xFFF);
    }
}
