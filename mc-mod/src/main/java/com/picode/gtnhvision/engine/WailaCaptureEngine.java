package com.picode.gtnhvision.engine;

import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.picode.gtnhvision.GTNHVisionMod;
import com.picode.gtnhvision.LanWebSocketServer;
import com.picode.gtnhvision.OffscreenGlCaptureShim;
import cpw.mods.fml.relauncher.Side;
import cpw.mods.fml.relauncher.SideOnly;
import java.awt.Dimension;
import java.awt.Point;
import java.awt.image.BufferedImage;
import java.awt.image.DataBufferInt;
import java.io.ByteArrayOutputStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import javax.imageio.ImageIO;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.ScaledResolution;
import net.minecraft.entity.player.EntityPlayer;
import net.minecraft.item.ItemStack;
import net.minecraft.nbt.NBTTagCompound;
import net.minecraft.util.MovingObjectPosition;
import net.minecraft.util.Vec3;
import net.minecraft.world.World;

/**
 * 100% live hot-reloadable 1:1 WAILA + ChromaticTooltipsCompat capture engine.
 * Delegates ONLY raw FBO/GL state management to `OffscreenGlCaptureShim` (in LaunchClassLoader),
 * so all WAILA layout, ChromaticTooltips rendering, NBT polling, and PNG encoding can hot-swap live.
 */
@SideOnly(Side.CLIENT)
public final class WailaCaptureEngine {

    private static byte[] encodeResponse(String json) {
        byte[] payload = json.getBytes(StandardCharsets.UTF_8);
        return ByteBuffer.allocate(5 + payload.length).order(ByteOrder.LITTLE_ENDIAN)
                .put((byte) 0x09).putInt(payload.length).put(payload).array();
    }

    private static final int MAX_PINNED_PIXEL_HASHES = 256;

    private final ExecutorService encoder = Executors.newSingleThreadExecutor(r -> {
        Thread thread = new Thread(r, "GTNHVision-Waila-PNG");
        thread.setDaemon(true);
        return thread;
    });
    private final AtomicBoolean encoding = new AtomicBoolean();
    private final ConcurrentLinkedQueue<Request> pinnedQueue = new ConcurrentLinkedQueue<>();
    private final Map<String, Integer> pinnedPixelHashes = new LinkedHashMap<String, Integer>(64, 0.75f, true) {
        @Override
        protected boolean removeEldestEntry(Map.Entry<String, Integer> eldest) {
            return size() > MAX_PINNED_PIXEL_HASHES;
        }
    };
    private volatile Request active;
    private volatile Request activePinned;
    private long pinnedStartedNanos = 0;
    private Api api;
    private boolean apiInitFailed = false;
    private boolean hasAllocatedFbo = false;
    private int[] pixelScratch;
    private long nextCapture;

    public synchronized void request(World world, int x, int y, int z, String json, LanWebSocketServer server) {
        active = new Request(world, x, y, z, json, server, false, null, true);
        nextCapture = 0;
    }

    /** Enqueues a one-shot 1:1 WAILA capture for a persisted/pinned card without disturbing the primary live inspector. */
    public void requestOneShot(World world, int x, int y, int z, String json, LanWebSocketServer server) {
        requestOneShot(world, x, y, z, json, server, null, true);
    }

    /**
     * Enqueues a pinned WAILA capture with multiplayer NBT warmup and optional pixel-hash deduplication
     * (`forceSend == false` skips encoding/broadcasting when the rendered pixels haven't changed).
     */
    public void requestOneShot(
            World world, int x, int y, int z, String json, LanWebSocketServer server, String cacheKey, boolean forceSend) {
        if (world == null || server == null) return;
        offerPinnedRequest(new Request(world, x, y, z, json, server, true, cacheKey, forceSend));
    }

    /** Package-private queue/dedup/capacity helper shared by production `requestOneShot` and unit tests. */
    boolean offerPinnedRequest(Request req) {
        if (req == null || pinnedQueue.size() >= 32) return false;
        if (req.cacheKey != null) {
            // Avoid stacking duplicate pending refreshes for the exact same pinned card
            for (Request pending : pinnedQueue) {
                if (req.cacheKey.equals(pending.cacheKey)) return false;
            }
            Request cur = activePinned;
            if (cur != null && req.cacheKey.equals(cur.cacheKey)) return false;
        }
        return pinnedQueue.offer(req);
    }

    boolean offerPinnedForTest(int x, int y, int z, String cacheKey, boolean forceSend) {
        return offerPinnedRequest(new Request(null, x, y, z, "{}", null, true, cacheKey, forceSend));
    }

    void promoteNextPinnedForTest() {
        if (activePinned == null && !pinnedQueue.isEmpty()) {
            activePinned = pinnedQueue.poll();
        }
    }

    int getPinnedQueueSizeForTest() {
        return pinnedQueue.size();
    }

    boolean hasActivePrimaryForTest() {
        return active != null;
    }

    boolean hasActivePinnedForTest() {
        return activePinned != null;
    }

    /** Removes any cached pixel hash for a pinned card (e.g. when the block becomes invalid or changes dimension). */
    public synchronized void invalidatePinnedHash(String cacheKey) {
        if (cacheKey != null) {
            pinnedPixelHashes.remove(cacheKey);
        }
    }

    synchronized void putPinnedHashForTest(String cacheKey, int hash) {
        if (cacheKey != null) {
            pinnedPixelHashes.put(cacheKey, hash);
        }
    }

    synchronized boolean hasPinnedHashForTest(String cacheKey) {
        return cacheKey != null && pinnedPixelHashes.containsKey(cacheKey);
    }

    synchronized int getPinnedHashCountForTest() {
        return pinnedPixelHashes.size();
    }

    public boolean isTargetingBlock(int x, int y, int z) {
        Request a = active;
        if (a != null && a.x == x && a.y == y && a.z == z) return true;
        Request p = activePinned;
        if (p != null && p.x == x && p.y == y && p.z == z) return true;
        return false;
    }

    /** Cancels only the primary live crosshair/tap WAILA request without aborting pinned cards or dashboard thumbnails! */
    public synchronized void cancelPrimary() {
        active = null;
    }

    public synchronized void cancel() {
        active = null;
        activePinned = null;
        pinnedQueue.clear();
        pinnedPixelHashes.clear();
    }

    public void shutdown() {
        cancel();
        encoder.shutdownNow();
        try {
            encoder.awaitTermination(500, TimeUnit.MILLISECONDS);
        } catch (InterruptedException ignored) {
            Thread.currentThread().interrupt();
        }
        if (hasAllocatedFbo) {
            hasAllocatedFbo = false;
            try {
                OffscreenGlCaptureShim.release();
            } catch (Throwable ignored) {}
        }
    }

    public void pollRemoteNbt() {
        if (api == null) return;
        Request primary = active;
        Request pinned = activePinned;
        if (primary == null && pinned == null) return;
        try {
            Object originalAccessor = api.accessorInstance.get(null);
            if (originalAccessor == null) return;
            NBTTagCompound received = (NBTTagCompound) api.remoteNbt.get(originalAccessor);
            if (primary != null && matches(received, primary) && received != primary.lastRawRemoteNbt) {
                primary.lastRawRemoteNbt = received;
                boolean changed = !received.equals(primary.receivedNbt);
                primary.receivedNbt = (NBTTagCompound) received.copy();
                if (changed) nextCapture = 0;
            }
            if (pinned != null && matches(received, pinned) && received != pinned.lastRawRemoteNbt) {
                pinned.lastRawRemoteNbt = received;
                pinned.receivedNbt = (NBTTagCompound) received.copy();
                pinned.nbtArrived = true;
            }
        } catch (Throwable ignored) {}
    }

    /** Called on Minecraft's render thread (RenderTickEvent.Phase.END). */
    public void onRender() {
        Minecraft mc = Minecraft.getMinecraft();
        long now = System.nanoTime();
        if (activePinned == null && !pinnedQueue.isEmpty()) {
            activePinned = pinnedQueue.poll();
            pinnedStartedNanos = now;
        }

        // Prioritize activePinned pass 1 (triggers server NBT sync) or pass 2 (once fresh NBT arrives or 180ms elapses)
        Request request = null;
        boolean retiringPinned = false;
        Request pinned = activePinned;
        if (pinned != null) {
            if (mc == null || mc.thePlayer == null || mc.theWorld != pinned.world || !pinned.server.hasClients()) {
                activePinned = null;
            } else if (pinned.capturesDone == 0) {
                request = pinned;
            } else if (pinned.nbtArrived || (now - pinnedStartedNanos) >= 180_000_000L) {
                request = pinned;
                retiringPinned = true;
            }
        }
        if (request == null) {
            request = active;
        }
        if (request == null || mc == null || mc.thePlayer == null || mc.theWorld != request.world || !request.server.hasClients()) {
            if (request != null && !request.oneShot) {
                cancel();
            }
            if (active == null && activePinned == null && pinnedQueue.isEmpty() && hasAllocatedFbo) {
                hasAllocatedFbo = false;
                try {
                    OffscreenGlCaptureShim.release();
                } catch (Throwable ignored) {}
            }
            return;
        }
        if (!request.oneShot && now < nextCapture) return;
        if (!encoding.compareAndSet(false, true)) return;
        if (request.oneShot) {
            request.capturesDone++;
            if (retiringPinned) {
                activePinned = null;
            }
        } else {
            nextCapture = now + 250_000_000L;
        }
        try {
            if (api == null) {
                if (apiInitFailed) {
                    encoding.set(false);
                    if (request.oneShot && activePinned == request) {
                        activePinned = null;
                    }
                    return;
                }
                try {
                    api = new Api();
                } catch (Throwable initErr) {
                    apiInitFailed = true;
                    throw new IllegalStateException("WAILA API unavailable: " + initErr.getMessage(), initErr);
                }
            }
            // Pass 1 of liveRefresh (oneShot && !retiringPinned && !forceSend):
            // Run NBT warmup ONLY — skip FBO capture, PNG encode, broadcast, and pinnedPixelHashes write
            // so multiplayer liveRefresh never broadcasts a blank no-NBT frame or poisons the dedup hash!
            if (request.oneShot && !retiringPinned && !request.forceSend) {
                try {
                    warmupNbtOnly(request, mc);
                } finally {
                    encoding.set(false);
                }
                return;
            }
            if (!OffscreenGlCaptureShim.isFramebufferSupported()) {
                throw new IllegalStateException("Minecraft framebuffer support is disabled");
            }
            CapturedFrame frame = render(request, mc);
            hasAllocatedFbo = true;
            final Request captureReq = request;
            encoder.execute(() -> {
                try {
                    encode(captureReq, frame.width, frame.height, frame.black, frame.white);
                } catch (Exception e) {
                    sendError(captureReq, e);
                } finally {
                    encoding.set(false);
                }
            });
        } catch (Exception | LinkageError e) {
            encoding.set(false);
            if (request.oneShot && activePinned == request) {
                activePinned = null;
            }
            sendError(request, e);
        }
    }

    /**
     * Pass 1 NBT warmup for `liveRefresh`: invokes WAILA's metadata pipeline to trigger `Message0x01TERequest`
     * without allocating or reading back an FBO, encoding PNG, or broadcasting an un-warmed frame.
     */
    @SuppressWarnings("unchecked")
    private void warmupNbtOnly(Request request, Minecraft mc) throws Exception {
        if (!request.world.blockExists(request.x, request.y, request.z)) {
            throw new IllegalStateException("Inspected chunk is no longer loaded");
        }
        Object originalAccessor = api.accessorInstance.get(null);
        Object ray = api.rayInstance.invoke(null);
        Object originalTarget = api.rayTarget.get(ray);
        if (request.accessor == null) {
            request.accessor = api.accessorConstructor.newInstance();
            api.timeLastUpdate.setLong(request.accessor, 0L);
        }
        NBTTagCompound received = (NBTTagCompound) api.remoteNbt.get(originalAccessor);
        if (matches(received, request) && received != request.lastRawRemoteNbt) {
            request.lastRawRemoteNbt = received;
            request.receivedNbt = (NBTTagCompound) received.copy();
        }
        if (request.receivedNbt != null) {
            api.remoteNbt.set(request.accessor, request.receivedNbt);
        }
        MovingObjectPosition target = new MovingObjectPosition(request.x, request.y, request.z, 1,
                Vec3.createVectorHelper(request.x + 0.5, request.y + 1.0, request.z + 0.5), true);
        try {
            api.accessorSet.invoke(request.accessor, request.world, mc.thePlayer, target);
            api.accessorInstance.set(null, request.accessor);
            api.rayTarget.set(ray, target);
            ItemStack stack = (ItemStack) api.targetStack.invoke(ray);
            if (stack == null || stack.getItem() == null) {
                throw new IllegalStateException("WAILA has no tooltip for this block");
            }
            Object config = api.configInstance.invoke(null);
            if (!(Boolean) api.showTooltip.invoke(config)) {
                throw new IllegalStateException("WAILA tooltips are disabled in Minecraft");
            }
            for (Object layout : api.layouts) {
                List<String> section = (List<String>) api.tipConstructor.newInstance();
                api.blockText.invoke(api.metadata, stack, request.world, mc.thePlayer,
                        target, request.accessor, section, layout);
            }
        } finally {
            try {
                if (request.accessor != null && originalAccessor != null) {
                    NBTTagCompound duringCapture = (NBTTagCompound) api.remoteNbt.get(request.accessor);
                    if (duringCapture != null && duringCapture != request.receivedNbt) {
                        if (matches(duringCapture, request)) {
                            if (duringCapture != request.lastRawRemoteNbt) {
                                request.lastRawRemoteNbt = duringCapture;
                                request.receivedNbt = (NBTTagCompound) duringCapture.copy();
                                request.nbtArrived = true;
                            }
                        } else {
                            api.remoteNbt.set(originalAccessor, duringCapture);
                        }
                    }
                }
            } catch (Throwable ignored) {}
            try {
                if (ray != null) {
                    api.rayTarget.set(ray, originalTarget);
                }
            } catch (Throwable ignored) {}
            try {
                if (originalAccessor != null) {
                    api.accessorInstance.set(null, originalAccessor);
                }
            } catch (Throwable ignored) {}
        }
    }

    @SuppressWarnings("unchecked")
    private CapturedFrame render(Request request, Minecraft mc) throws Exception {
        if (!request.world.blockExists(request.x, request.y, request.z)) {
            throw new IllegalStateException("Inspected chunk is no longer loaded");
        }
        Object originalAccessor = api.accessorInstance.get(null);
        Object ray = api.rayInstance.invoke(null);
        Object originalTarget = api.rayTarget.get(ray);
        if (request.accessor == null) {
            request.accessor = api.accessorConstructor.newInstance();
            // Force MetaDataProvider.handleBlockTextData's isTimeElapsed(250L) check to fire Message0x01TERequest on frame 1!
            api.timeLastUpdate.setLong(request.accessor, 0L);
        }
        NBTTagCompound received = (NBTTagCompound) api.remoteNbt.get(originalAccessor);
        if (matches(received, request) && received != request.lastRawRemoteNbt) {
            request.lastRawRemoteNbt = received;
            request.receivedNbt = (NBTTagCompound) received.copy();
        }
        if (request.receivedNbt != null) {
            api.remoteNbt.set(request.accessor, request.receivedNbt);
        }
        MovingObjectPosition target = new MovingObjectPosition(request.x, request.y, request.z, 1,
                Vec3.createVectorHelper(request.x + 0.5, request.y + 1.0, request.z + 0.5), true);
        try {
            api.accessorSet.invoke(request.accessor, request.world, mc.thePlayer, target);
            api.accessorInstance.set(null, request.accessor);
            api.rayTarget.set(ray, target);
            ItemStack stack = (ItemStack) api.targetStack.invoke(ray);
            if (stack == null || stack.getItem() == null) throw new IllegalStateException("WAILA has no tooltip for this block");
            Object config = api.configInstance.invoke(null);
            if (!(Boolean) api.showTooltip.invoke(config)) throw new IllegalStateException("WAILA tooltips are disabled in Minecraft");
            List<String> lines = new ArrayList<>();
            for (Object layout : api.layouts) {
                List<String> section = (List<String>) api.tipConstructor.newInstance();
                section = (List<String>) api.blockText.invoke(api.metadata, stack, request.world, mc.thePlayer,
                        target, request.accessor, section, layout);
                if ("BODY".equals(layout.toString()) && !section.isEmpty() && !mc.thePlayer.isSneaking()
                        && (Boolean) api.configBoolean.invoke(config, "general", "waila.cfg.shiftblock", false)) {
                    section.clear();
                    section.add("\u00a7oPress shift for more data");
                }
                lines.addAll(section);
            }
            Object tooltip = api.tooltipConstructor.newInstance(lines, stack);
            api.tooltipX.setInt(tooltip, 0);
            api.tooltipY.setInt(tooltip, 0);
            float scale = api.scale.getFloat(null);
            int guiScale = new ScaledResolution(mc, mc.displayWidth, mc.displayHeight).getScaleFactor();

            Object chromaticContext = null;
            int pad = 0;
            int logicalW = api.tooltipWidth.getInt(tooltip) + 1;
            int logicalH = api.tooltipHeight.getInt(tooltip) + 1;
            if (api.chromatic != null) {
                Object ctRenderer = api.chromatic.getRendererFor.invoke(null, api.chromatic.wailaRequest);
                if (ctRenderer != null) {
                    Object ctx = api.chromatic.contextConstructor.newInstance(api.chromatic.wailaRequest, ctRenderer);
                    Object comp = api.chromatic.wailaComponentConstructor.newInstance(tooltip);
                    api.chromatic.addSection.invoke(ctx, "body", Collections.singletonList(comp));
                    api.chromatic.setScaleFactor.invoke(ctx, guiScale);
                    Dimension dim = (Dimension) api.chromatic.getTooltipSize.invoke(ctx);
                    if (dim != null && dim.width > 0 && dim.height > 0) {
                        chromaticContext = ctx;
                        pad = 6;
                        logicalW = dim.width + pad * 2;
                        logicalH = dim.height + pad * 2;
                    }
                }
            }
            int width = (int) Math.ceil(logicalW * (double) scale * guiScale);
            int height = (int) Math.ceil(logicalH * (double) scale * guiScale);
            int maximum = OffscreenGlCaptureShim.getMaxTextureSize();
            if (width < 1 || height < 1 || width > maximum || height > maximum || (long) width * height > 4_194_304) {
                throw new IllegalStateException("WAILA tooltip exceeds capture size limit");
            }

            final Object finalCtx = chromaticContext;
            final int finalPad = pad;
            // Notice: vanilla OverlayRenderer.doRenderOverlay applies OverlayConfig.scale internally,
            // whereas ChromaticTooltips TooltipContext.drawAt expects the caller to apply OverlayConfig.scale.
            float glScale = (finalCtx != null) ? scale : 1.0f;
            ByteBuffer[] mattes = OffscreenGlCaptureShim.captureDualMatte(width, height, guiScale, glScale, () -> {
                if (finalCtx != null && api.chromatic != null) {
                    api.chromatic.drawAt.invoke(finalCtx, finalPad, finalPad);
                } else {
                    api.draw.invoke(null, tooltip);
                }
            });
            // Copy offscreen FBO pixels into owned byte[] on the render thread BEFORE handing to the async PNG encoder
            // so subsequent renders or hot-reload FBO release NEVER race on OffscreenGlCaptureShim's static ByteBuffers!
            int byteLen = width * height * 4;
            byte[] blackCopy = new byte[byteLen];
            byte[] whiteCopy = new byte[byteLen];
            ByteBuffer bDup = mattes[0].duplicate();
            bDup.position(0);
            bDup.get(blackCopy, 0, byteLen);
            ByteBuffer wDup = mattes[1].duplicate();
            wDup.position(0);
            wDup.get(whiteCopy, 0, byteLen);
            return new CapturedFrame(width, height, blackCopy, whiteCopy);
        } finally {
            try {
                if (request.accessor != null && originalAccessor != null) {
                    NBTTagCompound duringCapture = (NBTTagCompound) api.remoteNbt.get(request.accessor);
                    if (duringCapture != null && duringCapture != request.receivedNbt) {
                        if (matches(duringCapture, request)) {
                            if (duringCapture != request.lastRawRemoteNbt) {
                                request.lastRawRemoteNbt = duringCapture;
                                request.receivedNbt = (NBTTagCompound) duringCapture.copy();
                                request.nbtArrived = true;
                            }
                        } else {
                            api.remoteNbt.set(originalAccessor, duringCapture);
                        }
                    }
                }
            } catch (Throwable ignored) {}
            try {
                if (ray != null) {
                    api.rayTarget.set(ray, originalTarget);
                }
            } catch (Throwable ignored) {}
            try {
                if (originalAccessor != null) {
                    api.accessorInstance.set(null, originalAccessor);
                }
            } catch (Throwable ignored) {}
        }
    }

    private static boolean matches(NBTTagCompound tag, Request request) {
        return tag != null && tag.hasKey("WailaX") && tag.hasKey("WailaY") && tag.hasKey("WailaZ")
                && tag.getInteger("WailaX") == request.x && tag.getInteger("WailaY") == request.y
                && tag.getInteger("WailaZ") == request.z;
    }

    private void encode(Request request, int width, int height, byte[] black, byte[] white) throws Exception {
        int pixelCount = width * height;
        int[] pixels = pixelScratch;
        if (pixels == null || pixels.length != pixelCount) {
            pixels = new int[pixelCount];
            pixelScratch = pixels;
        } else {
            Arrays.fill(pixels, 0);
        }
        int minX = width, minY = height, maxX = -1, maxY = -1;
        for (int y = 0; y < height; y++) {
            for (int x = 0; x < width; x++) {
                int offset = ((height - 1 - y) * width + x) * 4;
                int r = black[offset] & 255, g = black[offset + 1] & 255, b = black[offset + 2] & 255;
                int difference = Math.max((white[offset] & 255) - r,
                        Math.max((white[offset + 1] & 255) - g, (white[offset + 2] & 255) - b));
                int alpha = Math.max(0, Math.min(255, 255 - difference));
                if (alpha != 0) {
                    pixels[y * width + x] = (alpha << 24)
                            | (Math.min(255, (r * 255 + alpha / 2) / alpha) << 16)
                            | (Math.min(255, (g * 255 + alpha / 2) / alpha) << 8)
                            | Math.min(255, (b * 255 + alpha / 2) / alpha);
                    if (x < minX) minX = x;
                    if (x > maxX) maxX = x;
                    if (y < minY) minY = y;
                    if (y > maxY) maxY = y;
                }
            }
        }
        if (maxX < minX || maxY < minY) {
            throw new IllegalStateException("WAILA renderer produced an empty frame");
        }
        int cropW = maxX - minX + 1;
        int cropH = maxY - minY + 1;
        int[] cropped = new int[cropW * cropH];
        for (int row = 0; row < cropH; row++) {
            System.arraycopy(pixels, (minY + row) * width + minX, cropped, row * cropW, cropW);
        }
        if (request.oneShot) {
            if (request.cacheKey != null) {
                int pixelHash = Arrays.hashCode(cropped) ^ (cropW * 31) ^ (cropH * 131);
                synchronized (this) {
                    Integer prevHash = pinnedPixelHashes.get(request.cacheKey);
                    boolean isFirstForce = request.forceSend;
                    if (!isFirstForce && prevHash != null && prevHash == pixelHash) {
                        return;
                    }
                    pinnedPixelHashes.put(request.cacheKey, pixelHash);
                }
            }
        } else {
            synchronized (this) {
                if (active != request) return;
                if (request.lastWidth == cropW && request.lastHeight == cropH && Arrays.equals(request.lastPixels, cropped)
                        && request.lastError == null) {
                    return;
                }
            }
        }
        BufferedImage image = new BufferedImage(cropW, cropH, BufferedImage.TYPE_INT_ARGB);
        int[] imageData = ((DataBufferInt) image.getRaster().getDataBuffer()).getData();
        System.arraycopy(cropped, 0, imageData, 0, cropped.length);
        ByteArrayOutputStream png = new ByteArrayOutputStream(16 * 1024);
        if (!ImageIO.write(image, "PNG", png)) throw new IllegalStateException("PNG encoder unavailable");
        JsonObject response = new JsonParser().parse(request.json).getAsJsonObject();
        response.addProperty("wailaImage", Base64.getEncoder().encodeToString(png.toByteArray()));
        response.addProperty("wailaImageWidth", cropW);
        response.addProperty("wailaImageHeight", cropH);
        if (request.oneShot) {
            request.server.broadcast(encodeResponse(response.toString()));
        } else {
            synchronized (this) {
                if (active != request) return;
                request.server.broadcast(encodeResponse(response.toString()));
                request.lastPixels = cropped;
                request.lastWidth = cropW;
                request.lastHeight = cropH;
                request.lastError = null;
            }
        }
    }

    private synchronized void sendError(Request request, Throwable error) {
        if (!request.oneShot && active != request) return;
        Throwable cause = error;
        while (cause.getCause() != null) cause = cause.getCause();
        String message = cause.getMessage() == null ? cause.getClass().getSimpleName() : cause.getMessage();
        if (!request.oneShot && message.equals(request.lastError)) return;
        request.lastError = message;
        JsonObject response = new JsonParser().parse(request.json).getAsJsonObject();
        response.addProperty("wailaError", message);
        request.server.broadcast(encodeResponse(response.toString()));
        GTNHVisionMod.LOG.warn("WAILA capture unavailable: {}", message);
    }

    private static final class CapturedFrame {
        final int width, height;
        final byte[] black, white;

        CapturedFrame(int width, int height, byte[] black, byte[] white) {
            this.width = width;
            this.height = height;
            this.black = black;
            this.white = white;
        }
    }

    private static final class Request {
        final World world;
        final int x, y, z;
        final String json;
        final LanWebSocketServer server;
        final boolean oneShot;
        final String cacheKey;
        final boolean forceSend;
        Object accessor;
        volatile NBTTagCompound lastRawRemoteNbt;
        volatile NBTTagCompound receivedNbt;
        volatile boolean nbtArrived = false;
        int capturesDone = 0;
        int[] lastPixels;
        int lastWidth, lastHeight;
        String lastError;

        Request(World world, int x, int y, int z, String json, LanWebSocketServer server,
                boolean oneShot, String cacheKey, boolean forceSend) {
            this.world = world;
            this.x = x;
            this.y = y;
            this.z = z;
            this.json = json;
            this.server = server;
            this.oneShot = oneShot;
            this.cacheKey = cacheKey;
            this.forceSend = forceSend;
        }
    }

    private static final class Api {
        final Class<?> accessorClass = Class.forName("mcp.mobius.waila.api.impl.DataAccessorCommon");
        final Class<?> tooltipClass = Class.forName("mcp.mobius.waila.overlay.Tooltip");
        final Class<?> rayClass = Class.forName("mcp.mobius.waila.overlay.RayTracing");
        final Class<?> configClass = Class.forName("mcp.mobius.waila.api.impl.ConfigHandler");
        final Class<?> layoutClass = Class.forName("mcp.mobius.waila.cbcore.Layout");
        final Object metadata = Class.forName("mcp.mobius.waila.api.impl.MetaDataProvider").getConstructor().newInstance();
        final Constructor<?> accessorConstructor = accessorClass.getConstructor();
        final Constructor<?> tooltipConstructor = tooltipClass.getConstructor(List.class, ItemStack.class);
        final Constructor<?> tipConstructor = Class.forName("mcp.mobius.waila.api.impl.TipList").getConstructor();
        final Field accessorInstance = accessorClass.getField("instance");
        final Field remoteNbt = accessorClass.getField("remoteNbt");
        final Field timeLastUpdate = accessorClass.getField("timeLastUpdate");
        final Field rayTarget = field(rayClass, "target");
        final Field tooltipX = field(tooltipClass, "x"), tooltipY = field(tooltipClass, "y");
        final Field tooltipWidth = field(tooltipClass, "w"), tooltipHeight = field(tooltipClass, "h");
        final Field scale = Class.forName("mcp.mobius.waila.overlay.OverlayConfig").getField("scale");
        final Method accessorSet = accessorClass.getMethod("set", World.class, EntityPlayer.class, MovingObjectPosition.class);
        final Method rayInstance = rayClass.getMethod("instance");
        final Method targetStack = rayClass.getMethod("getTargetStack");
        final Method configInstance = configClass.getMethod("instance");
        final Method showTooltip = configClass.getMethod("showTooltip");
        final Method configBoolean = configClass.getMethod("getConfig", String.class, String.class, boolean.class);
        final Method blockText = metadata.getClass().getMethod("handleBlockTextData", ItemStack.class, World.class,
                EntityPlayer.class, MovingObjectPosition.class, accessorClass, List.class, layoutClass);
        final Method draw = Class.forName("mcp.mobius.waila.overlay.OverlayRenderer").getDeclaredMethod("doRenderOverlay", tooltipClass);
        final Object[] layouts = { layoutClass.getField("HEADER").get(null), layoutClass.getField("BODY").get(null), layoutClass.getField("FOOTER").get(null) };
        final ChromaticApi chromatic = ChromaticApi.tryLoad(tooltipClass);

        Api() throws Exception { draw.setAccessible(true); }

        private static Field field(Class<?> type, String name) throws Exception {
            Field field = type.getDeclaredField(name);
            field.setAccessible(true);
            return field;
        }
    }

    private static final class ChromaticApi {
        final Object wailaRequest;
        final Method getRendererFor;
        final Constructor<?> contextConstructor;
        final Constructor<?> wailaComponentConstructor;
        final Method addSection;
        final Method setScaleFactor;
        final Method getTooltipSize;
        final Method drawAt;

        private ChromaticApi(Class<?> wailaTooltipClass) throws Exception {
            Class<?> requestClass = Class.forName("com.slprime.chromatictooltips.api.TooltipRequest");
            Class<?> targetClass = Class.forName("com.slprime.chromatictooltips.api.TooltipTarget");
            Class<?> linesClass = Class.forName("com.slprime.chromatictooltips.api.TooltipLines");
            Class<?> rendererClass = Class.forName("com.slprime.chromatictooltips.api.ITooltipRenderer");
            Class<?> contextClass = Class.forName("com.slprime.chromatictooltips.api.TooltipContext");
            Class<?> handlerClass = Class.forName("com.slprime.chromatictooltips.TooltipHandler");
            Class<?> wailaCompClass = Class.forName("com.slprime.chromatictooltipscompat.util.WAILAComponent");

            Object emptyTarget = targetClass.getField("EMPTY").get(null);
            Constructor<?> reqCtor = requestClass.getConstructor(String.class, targetClass, linesClass, Point.class);
            this.wailaRequest = reqCtor.newInstance("waila", emptyTarget, null, null);
            this.getRendererFor = handlerClass.getMethod("getRendererFor", requestClass);
            this.contextConstructor = contextClass.getConstructor(requestClass, rendererClass);
            this.wailaComponentConstructor = wailaCompClass.getConstructor(wailaTooltipClass);
            this.addSection = contextClass.getMethod("addSection", String.class, List.class);
            this.setScaleFactor = contextClass.getMethod("setScaleFactor", int.class);
            this.getTooltipSize = contextClass.getMethod("getTooltipSize");
            this.drawAt = contextClass.getMethod("drawAt", int.class, int.class);
        }

        static ChromaticApi tryLoad(Class<?> wailaTooltipClass) {
            try {
                ChromaticApi loaded = new ChromaticApi(wailaTooltipClass);
                GTNHVisionMod.LOG.info("Hot-reloadable WAILA capture linked with ChromaticTooltipsCompat (1:1 GTNH style)");
                return loaded;
            } catch (Throwable ignored) {
                return null;
            }
        }
    }
}
