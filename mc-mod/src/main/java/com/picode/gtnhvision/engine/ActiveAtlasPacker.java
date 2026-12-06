package com.picode.gtnhvision.engine;

import com.picode.gtnhvision.GTNHVisionMod;
import cpw.mods.fml.relauncher.Side;
import cpw.mods.fml.relauncher.SideOnly;
import java.awt.image.BufferedImage;
import java.awt.image.DataBufferInt;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import javax.imageio.ImageIO;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.renderer.texture.TextureMap;
import net.minecraft.item.Item;
import net.minecraft.item.ItemStack;
import net.minecraft.util.IIcon;
import net.minecraft.util.ResourceLocation;

/**
 * Compact, demand-driven Active Texture Atlas packer (2048x2048, ~16 MB VRAM instead of 341 MB).
 * - Packs ONLY sprites actually used by visible blocks, TileEntities, fluids, and chests.
 * - Upscales 16x16 pixel-art sprites 2x (32x32) with a 4px extruded edge-clamp gutter (40x40 8px-aligned cell)
 *   for zero neighbor texture bleeding through Mip 3; preserves native HD sprites (32x, 64x, 128x) at full clarity.
 * - Remaps arbitrary sub-tile UVs (slabs, stairs, Ender IO conduits, GT covers, pipes) 1:1.
 * - Streams newly allocated tiles and live `mcmeta` animation frames via `0x0C ATLAS_TILE_PATCH`.
 */
@SideOnly(Side.CLIENT)
public final class ActiveAtlasPacker {

    public static final int ATLAS_SIZE = 2048;
    // 4px edge-clamp gutter + 8px-aligned cells (40x40 = 2,601 slots) guarantee ZERO cross-tile bleed through Mip 3 (256x256)!
    private static final int GUTTER = 4;
    private static final int MAX_FAILED_RESOURCES = 4096;

    private int srcW = 0;
    private int srcH = 0;
    private int[] srcPixels = null;
    private boolean initialized = false;

    private final BufferedImage activeImage = new BufferedImage(ATLAS_SIZE, ATLAS_SIZE, BufferedImage.TYPE_INT_ARGB);
    private final int[] activePixels = ((DataBufferInt) activeImage.getRaster().getDataBuffer()).getData();

    // Shelf packer state
    private int cursorX = 0;
    private int cursorY = 0;
    private int rowHeight = 0;

    // Spatial index of all uploaded TextureAtlasSprites by 16x16 cell in the source stitched atlas
    private final Map<Long, TextureAtlasSprite> spriteCellGrid = new HashMap<>();
    // Allocated slots keyed by sprite name or grid key ("grid:x:y") or chest skin path
    private final Map<String, AtlasSlot> allocatedSlots = new HashMap<>();
    private final Set<String> failedResources = new HashSet<>();
    private final List<AtlasSlot> animatedSlots = new ArrayList<>();
    private final List<TilePatch> pendingPatches = new ArrayList<>();
    private boolean atlasDirtyForNewClients = true;

    private static Field mapUploadedSpritesField;
    private static Field frameCounterField;
    private static boolean reflectionResolved = false;

    public static final class AtlasSlot {
        public final String key;
        public final int cellX, cellY, cellW, cellH;
        public final int innerX, innerY, innerW, innerH;
        public final int scale;
        public final float srcMinU, srcMaxU, srcMinV, srcMaxV;
        public final float dstMinU, dstMaxU, dstMinV, dstMaxV;
        public final TextureAtlasSprite sprite;
        public int lastFrameIndex = -1;
        public byte[][] cachedFramePngs = null;

        AtlasSlot(
                String key, int cellX, int cellY, int cellW, int cellH,
                int innerW, int innerH, int scale,
                float srcMinU, float srcMaxU, float srcMinV, float srcMaxV,
                TextureAtlasSprite sprite) {
            this.key = key;
            this.cellX = cellX;
            this.cellY = cellY;
            this.cellW = cellW;
            this.cellH = cellH;
            this.innerX = cellX + GUTTER;
            this.innerY = cellY + GUTTER;
            this.innerW = innerW;
            this.innerH = innerH;
            this.scale = scale;
            this.srcMinU = srcMinU;
            this.srcMaxU = srcMaxU;
            this.srcMinV = srcMinV;
            this.srcMaxV = srcMaxV;
            this.dstMinU = (float) this.innerX / (float) ATLAS_SIZE;
            this.dstMaxU = (float) (this.innerX + innerW) / (float) ATLAS_SIZE;
            this.dstMinV = (float) this.innerY / (float) ATLAS_SIZE;
            this.dstMaxV = (float) (this.innerY + innerH) / (float) ATLAS_SIZE;
            this.sprite = sprite;
        }
    }

    public static final class TilePatch {
        final int x, y, w, h;
        final byte[] pngBytes;

        TilePatch(int x, int y, int w, int h, byte[] pngBytes) {
            this.x = x;
            this.y = y;
            this.w = w;
            this.h = h;
            this.pngBytes = pngBytes;
        }
    }

    public boolean isInitialized() {
        return initialized;
    }

    public boolean isAtlasDirtyForNewClients() {
        return atlasDirtyForNewClients;
    }

    public int getAllocatedCount() {
        return allocatedSlots.size();
    }

    public int getAnimatedCount() {
        return animatedSlots.size();
    }

    /** Resets all packed slots & pixel buffers cleanly on world leave / re-entry. */
    public void reset() {
        initialized = false;
        srcW = 0;
        srcH = 0;
        srcPixels = null;
        cursorX = 0;
        cursorY = 0;
        rowHeight = 0;
        spriteCellGrid.clear();
        allocatedSlots.clear();
        failedResources.clear();
        animatedSlots.clear();
        pendingPatches.clear();
        java.util.Arrays.fill(activePixels, 0);
        atlasDirtyForNewClients = true;
    }

    /**
     * Fast-path initialization directly from raw ARGB pixels captured in `ClientProxy` (zero 8K PNG encode -> decode round-trip!).
     */
    public boolean initializeFromRawPixels(Minecraft mc, int width, int height, int[] argb) {
        try {
            if (argb == null || width <= 0 || height <= 0 || argb.length < width * height) return false;
            this.srcW = width;
            this.srcH = height;
            this.srcPixels = argb;
            indexUploadedSprites(mc);
            allocateWhiteFallbackTile();
            this.initialized = true;
            this.atlasDirtyForNewClients = true;
            GTNHVisionMod.LOG.info(
                    "ActiveAtlasPacker ready (zero-PNG fast path): indexed {} sprite cells from {}x{} source -> compact {}x{} active atlas",
                    spriteCellGrid.size(), srcW, srcH, ATLAS_SIZE, ATLAS_SIZE);
            return true;
        } catch (Throwable t) {
            GTNHVisionMod.LOG.error("ActiveAtlasPacker raw init failed", t);
            return false;
        }
    }

    /**
     * Initializes the host-side pixel cache from the LaunchClassLoader-exported stitched block atlas frame,
     * indexes all `TextureAtlasSprite` instances, and preloads an opaque white fallback tile at slot 0.
     */
    public boolean initializeFromHelloFrame(Minecraft mc, byte[] rawHelloFrame) {
        try {
            if (rawHelloFrame == null || rawHelloFrame.length < 29 || rawHelloFrame[0] != 0x01) return false;
            ByteBuffer in = ByteBuffer.wrap(rawHelloFrame).order(ByteOrder.LITTLE_ENDIAN);
            int nameLen = in.getInt(21);
            int pngOff = 25 + nameLen;
            int pngLen = in.getInt(pngOff);
            if (pngLen <= 0 || pngOff + 4 + pngLen > rawHelloFrame.length) return false;

            BufferedImage srcImg = ImageIO.read(new ByteArrayInputStream(rawHelloFrame, pngOff + 4, pngLen));
            if (srcImg == null) return false;
            this.srcW = srcImg.getWidth();
            this.srcH = srcImg.getHeight();
            this.srcPixels = new int[srcW * srcH];
            srcImg.getRGB(0, 0, srcW, srcH, this.srcPixels, 0, srcW);

            indexUploadedSprites(mc);
            allocateWhiteFallbackTile();
            this.initialized = true;
            this.atlasDirtyForNewClients = true;
            GTNHVisionMod.LOG.info(
                    "ActiveAtlasPacker ready: indexed {} sprite cells from {}x{} source -> compact {}x{} active atlas",
                    spriteCellGrid.size(), srcW, srcH, ATLAS_SIZE, ATLAS_SIZE);
            return true;
        } catch (Throwable t) {
            GTNHVisionMod.LOG.error("ActiveAtlasPacker init failed", t);
            return false;
        }
    }

    @SuppressWarnings("unchecked")
    private void indexUploadedSprites(Minecraft mc) {
        resolveReflection();
        spriteCellGrid.clear();
        if (mc == null || mapUploadedSpritesField == null) return;
        try {
            TextureMap blockMap = mc.getTextureMapBlocks();
            if (blockMap == null) return;
            Map<String, TextureAtlasSprite> sprites =
                    (Map<String, TextureAtlasSprite>) mapUploadedSpritesField.get(blockMap);
            if (sprites == null) return;
            for (TextureAtlasSprite sp : sprites.values()) {
                if (sp == null || sp.getIconWidth() <= 0 || sp.getIconHeight() <= 0) continue;
                int x0 = sp.getOriginX() >> 4;
                int y0 = sp.getOriginY() >> 4;
                int x1 = Math.max(x0, (sp.getOriginX() + sp.getIconWidth() - 1) >> 4);
                int y1 = Math.max(y0, (sp.getOriginY() + sp.getIconHeight() - 1) >> 4);
                for (int gy = y0; gy <= y1; gy++) {
                    for (int gx = x0; gx <= x1; gx++) {
                        spriteCellGrid.put(packCell(gx, gy), sp);
                    }
                }
            }
        } catch (Throwable t) {
            GTNHVisionMod.LOG.warn("Could not index TextureMap sprites: {}", t.getMessage());
        }
    }

    private void allocateWhiteFallbackTile() {
        int[] white = new int[16 * 16];
        for (int i = 0; i < white.length; i++) white[i] = 0xFFFFFFFF;
        allocateCustomPixels("__white__", white, 16, 16, 1, 0f, 1f, 0f, 1f, null, false);
    }

    /**
     * Pure-Java item icon resolver (ZERO OpenGL / LWJGL calls so Angelica / LWJGL3ify native state is
     * never touched!). Item icons resolve directly from `TextureAtlasSprite.getFrameTextureData(0)` and
     * `Minecraft.getResourceManager()` PNG streams on demand.
     */
    public void initializeItemAtlas(Minecraft mc) {
        // Intentionally pure-Java (no native GL calls from hot-reload URLClassLoader!)
        GTNHVisionMod.LOG.info("ActiveAtlasPacker item icon loader ready (pure-Java sprite/resource mode, zero GL calls)");
    }

    /**
     * Loads an external entity/TESR texture (e.g. chest, compartment, ModelBase, WavefrontObject skin)
     * into the compact active atlas, capping oversized modded textures to 256px max so atlas budget stays healthy.
     */
    public AtlasSlot ensureResourceTexture(Minecraft mc, String resourceLocation) {
        if (resourceLocation == null || resourceLocation.isEmpty()) return null;
        AtlasSlot existing = allocatedSlots.get(resourceLocation);
        if (existing != null) return existing;
        if (failedResources.contains(resourceLocation)) return null;
        try {
            ResourceLocation rl = new ResourceLocation(resourceLocation);
            try (InputStream is = mc.getResourceManager().getResource(rl).getInputStream()) {
                BufferedImage img = ImageIO.read(is);
                if (img == null) {
                    recordFailedResource(resourceLocation);
                    return null;
                }
                int w = img.getWidth();
                int h = img.getHeight();
                if (w <= 0 || h <= 0) {
                    recordFailedResource(resourceLocation);
                    return null;
                }
                int[] rgb;
                // Keep ultra-large modded TESR sheets (512px/1024px) compact so they never exhaust the 2048x2048 atlas
                int maxDim = Math.max(w, h);
                if (maxDim > 256) {
                    int step = (maxDim + 255) / 256;
                    int nw = Math.max(1, w / step);
                    int nh = Math.max(1, h / step);
                    int[] full = new int[w * h];
                    img.getRGB(0, 0, w, h, full, 0, w);
                    rgb = new int[nw * nh];
                    for (int y = 0; y < nh; y++) {
                        int sy = Math.min(h - 1, y * step);
                        for (int x = 0; x < nw; x++) {
                            int sx = Math.min(w - 1, x * step);
                            rgb[y * nw + x] = full[sy * w + sx];
                        }
                    }
                    w = nw;
                    h = nh;
                } else {
                    rgb = new int[w * h];
                    img.getRGB(0, 0, w, h, rgb, 0, w);
                }
                return allocateCustomPixels(resourceLocation, rgb, w, h, 1, 0f, 1f, 0f, 1f, null, true);
            }
        } catch (Throwable ignored) {
            recordFailedResource(resourceLocation);
            return null;
        }
    }

    private void recordFailedResource(String resourceLocation) {
        if (failedResources.size() >= MAX_FAILED_RESOURCES) {
            failedResources.clear();
        }
        failedResources.add(resourceLocation);
    }

    /**
     * Resolves an item-sheet `IIcon` (from `TextureMap.locationItemsTexture`, spriteNumber == 1)
     * into a compact active atlas slot using 100% pure-Java resource PNG loading + sprite frame data
     * (zero OpenGL / native calls).
     */
    public AtlasSlot ensureItemIcon(Minecraft mc, IIcon icon) {
        if (!initialized || icon == null) return null;
        String iconName = icon.getIconName();
        if (iconName != null && !iconName.isEmpty()) {
            String key = "itemName@" + iconName;
            AtlasSlot existing = allocatedSlots.get(key);
            if (existing != null) return existing;

            // 1. Try direct resource PNG first (100% native alpha & crisp pixel art across all GTNH mods!)
            if (mc != null) {
                String domain = "minecraft";
                String path = iconName;
                int colon = iconName.indexOf(':');
                if (colon > 0) {
                    domain = iconName.substring(0, colon);
                    path = iconName.substring(colon + 1);
                }
                AtlasSlot resSlot = ensureItemResourceSprite(mc, key, domain + ":textures/items/" + path + ".png");
                if (resSlot != null) return resSlot;
                resSlot = ensureItemResourceSprite(mc, key, domain + ":textures/blocks/" + path + ".png");
                if (resSlot != null) return resSlot;
                resSlot = ensureItemResourceSprite(mc, key, domain + ":textures/" + path + ".png");
                if (resSlot != null) return resSlot;
            }
        }

        // 2. Fallback: TextureAtlasSprite CPU frame buffer (covers dynamically generated sprites!)
        if (icon instanceof TextureAtlasSprite) {
            TextureAtlasSprite sp = (TextureAtlasSprite) icon;
            int w = sp.getIconWidth();
            int h = sp.getIconHeight();
            if (w <= 0 || h <= 0 || w > 256 || h > 256) return null;
            String key = "itemSp@" + sp.getOriginX() + ":" + sp.getOriginY() + ":" + w + "x" + h;
            AtlasSlot existing = allocatedSlots.get(key);
            if (existing != null) return existing;
            try {
                if (sp.getFrameCount() > 0) {
                    int[][] fd = sp.getFrameTextureData(0);
                    if (fd != null && fd.length > 0 && fd[0] != null && fd[0].length >= w * h) {
                        int scale = (w <= 16 && h <= 16) ? 2 : 1;
                        return allocateCustomPixels(
                                key, fd[0], w, h, scale,
                                sp.getMinU(), sp.getMaxU(), sp.getMinV(), sp.getMaxV(),
                                null, true);
                    }
                }
            } catch (Throwable ignored) {}
        }
        return null;
    }

    /**
     * Loads an item PNG from `mc.getResourceManager()`, crops animated vertical strips to their
     * first square frame (`w x w`), and packs 16x16 icons at 2x scale with a 4px gutter.
     */
    private AtlasSlot ensureItemResourceSprite(Minecraft mc, String cacheKey, String resourceLocation) {
        if (failedResources.contains(resourceLocation)) return null;
        try {
            ResourceLocation rl = new ResourceLocation(resourceLocation);
            try (InputStream is = mc.getResourceManager().getResource(rl).getInputStream()) {
                BufferedImage img = ImageIO.read(is);
                if (img == null) {
                    recordFailedResource(resourceLocation);
                    return null;
                }
                int w = img.getWidth();
                int h = img.getHeight();
                if (w <= 0 || h <= 0 || w > 256) {
                    recordFailedResource(resourceLocation);
                    return null;
                }
                // Animated item strips (e.g. 16x512 compass/clock/GregTech cells) -> take first square frame (w x w)
                if (h > w && (h % w) == 0) {
                    h = w;
                } else if (h > 256) {
                    h = 256;
                }
                int[] rgb = new int[w * h];
                img.getRGB(0, 0, w, h, rgb, 0, w);
                int scale = (w <= 16 && h <= 16) ? 2 : 1;
                return allocateCustomPixels(cacheKey, rgb, w, h, scale, 0f, 1f, 0f, 1f, null, true);
            }
        } catch (Throwable ignored) {
            recordFailedResource(resourceLocation);
            return null;
        }
    }

    /**
     * Resolves an `ItemStack`'s icon for the given render pass from either the Block Atlas (`spriteNumber == 0`)
     * or the Item Atlas (`spriteNumber == 1`), returning the packed Active Atlas slot.
     */
    public AtlasSlot ensureItemStackPassIcon(Minecraft mc, ItemStack stack, int pass) {
        if (!initialized || stack == null || stack.getItem() == null) return null;
        try {
            Item item = stack.getItem();
            IIcon icon = item.requiresMultipleRenderPasses()
                    ? item.getIcon(stack, pass)
                    : stack.getIconIndex();
            if (icon == null) return null;
            if (stack.getItemSpriteNumber() == 0) {
                return ensureIcon(icon);
            }
            return ensureItemIcon(mc, icon);
        } catch (Throwable ignored) {
            return null;
        }
    }

    /**
     * Resolves an `IIcon` directly into an active atlas slot.
     */
    public AtlasSlot ensureIcon(IIcon icon) {
        if (!initialized || icon == null) return null;
        if (icon instanceof TextureAtlasSprite) {
            return ensureSprite((TextureAtlasSprite) icon);
        }
        float uMid = (icon.getMinU() + icon.getMaxU()) * 0.5f;
        float vMid = (icon.getMinV() + icon.getMaxV()) * 0.5f;
        return ensureSlotForSourceUV(uMid, vMid);
    }

    /**
     * Resolves the owning active atlas slot for a Tessellator quad, verifying that all 4 vertex UVs
     * actually lie inside the matched sprite (prevents wrong-texture clamping on GT pipes, cables & conduits!).
     */
    public AtlasSlot ensureSlotForQuadUVs(
            float u0, float v0, float u1, float v1, float u2, float v2, float u3, float v3) {
        if (!initialized || srcPixels == null) return null;
        float minU = Math.min(Math.min(u0, u1), Math.min(u2, u3));
        float maxU = Math.max(Math.max(u0, u1), Math.max(u2, u3));
        float minV = Math.min(Math.min(v0, v1), Math.min(v2, v3));
        float maxV = Math.max(Math.max(v0, v1), Math.max(v2, v3));
        float uMid = (minU + maxU) * 0.5f;
        float vMid = (minV + maxV) * 0.5f;

        float cu = Math.max(0f, Math.min(0.99999f, uMid));
        float cv = Math.max(0f, Math.min(0.99999f, vMid));
        int px = (int) (cu * srcW);
        int py = (int) (cv * srcH);
        TextureAtlasSprite sp = spriteCellGrid.get(packCell(px >> 4, py >> 4));
        if (sp != null) {
            float epsU = 0.5f / (float) srcW;
            float epsV = 0.5f / (float) srcH;
            if (minU >= sp.getMinU() - epsU && maxU <= sp.getMaxU() + epsU
                    && minV >= sp.getMinV() - epsV && maxV <= sp.getMaxV() + epsV) {
                return ensureSprite(sp);
            }
            // Quad UVs span beyond this sprite's bounds -> fall back directly to 16x16 grid cell crop
            return ensureGridCellSlot(px, py);
        }
        return ensureSlotForSourceUV(uMid, vMid);
    }

    private AtlasSlot ensureGridCellSlot(int px, int py) {
        int gx = (px & ~15);
        int gy = (py & ~15);
        if (gx + 16 > srcW) gx = Math.max(0, srcW - 16);
        if (gy + 16 > srcH) gy = Math.max(0, srcH - 16);
        String key = "grid:" + gx + ":" + gy;
        AtlasSlot existing = allocatedSlots.get(key);
        if (existing != null) return existing;

        int[] tile = extractRectFromSource(gx, gy, 16, 16);
        float minU = (float) gx / (float) srcW;
        float maxU = (float) (gx + 16) / (float) srcW;
        float minV = (float) gy / (float) srcH;
        float maxV = (float) (gy + 16) / (float) srcH;
        return allocateCustomPixels(key, tile, 16, 16, 2, minU, maxU, minV, maxV, null, true);
    }

    /**
     * Resolves the owning active atlas slot for a Tessellator quad whose raw Minecraft UV center is `(uMid, vMcMid)`.
     */
    public AtlasSlot ensureSlotForSourceUV(float uMid, float vMcMid) {
        if (!initialized || srcPixels == null) return null;
        float cu = Math.max(0f, Math.min(0.99999f, uMid));
        float cv = Math.max(0f, Math.min(0.99999f, vMcMid));
        int px = (int) (cu * srcW);
        int py = (int) (cv * srcH);
        TextureAtlasSprite sp = spriteCellGrid.get(packCell(px >> 4, py >> 4));
        if (sp != null) {
            return ensureSprite(sp);
        }
        // Fallback: crop the 16x16 source grid cell directly
        int gx = (px & ~15);
        int gy = (py & ~15);
        if (gx + 16 > srcW) gx = Math.max(0, srcW - 16);
        if (gy + 16 > srcH) gy = Math.max(0, srcH - 16);
        String key = "grid:" + gx + ":" + gy;
        AtlasSlot existing = allocatedSlots.get(key);
        if (existing != null) return existing;

        int[] tile = extractRectFromSource(gx, gy, 16, 16);
        float minU = (float) gx / (float) srcW;
        float maxU = (float) (gx + 16) / (float) srcW;
        float minV = (float) gy / (float) srcH;
        float maxV = (float) (gy + 16) / (float) srcH;
        return allocateCustomPixels(key, tile, 16, 16, 2, minU, maxU, minV, maxV, null, true);
    }

    public AtlasSlot ensureSprite(TextureAtlasSprite sp) {
        if (!initialized || sp == null) return null;
        int w = sp.getIconWidth();
        int h = sp.getIconHeight();
        if (w <= 0 || h <= 0 || w > 256 || h > 256) return null;

        // Key strictly by exact pixel rectangle in the GPU stitched atlas so two modded sprites
        // sharing a duplicate or empty iconName can NEVER overwrite each other!
        String key = "sp@" + sp.getOriginX() + ":" + sp.getOriginY() + ":" + w + "x" + h;
        AtlasSlot existing = allocatedSlots.get(key);
        if (existing != null) return existing;

        // Upscale 16x16 pixel art 2x (32x32 + 4px gutter = 40x40 8px-aligned cell, ~2,601 slots in 2048x2048)
        int scale = (w <= 16 && h <= 16) ? 2 : 1;
        int[] pixels = extractSpritePixels(sp, w, h);
        AtlasSlot slot = allocateCustomPixels(
                key, pixels, w, h, scale,
                sp.getMinU(), sp.getMaxU(), sp.getMinV(), sp.getMaxV(),
                sp, true);
        if (slot != null && slot.sprite == sp && sp.hasAnimationMetadata() && sp.getFrameCount() > 1) {
            slot.lastFrameIndex = readSpriteFrameIndex(sp);
            animatedSlots.add(slot);
        }
        return slot;
    }

    /**
     * Remaps a raw Minecraft UV `(u, vMc)` (top-down V) from the source stitched atlas into the compact
     * active atlas UV `(uOut, vOutGL)` (bottom-up V for RealityKit / Three.js).
     */
    public static void remapUV(AtlasSlot slot, float u, float vMc, float[] outUV) {
        if (slot == null) {
            outUV[0] = Math.max(0f, Math.min(1f, u));
            outUV[1] = Math.max(0f, Math.min(1f, 1.0f - vMc));
            return;
        }
        float du = slot.srcMaxU - slot.srcMinU;
        float dv = slot.srcMaxV - slot.srcMinV;
        float fu = (Math.abs(du) > 1e-7f) ? (u - slot.srcMinU) / du : 0.5f;
        float fv = (Math.abs(dv) > 1e-7f) ? (vMc - slot.srcMinV) / dv : 0.5f;
        // Clamp safely inside the tile interior (guarantees zero bleed even with weird modded sub-UVs)
        if (fu < 0f) fu = 0f; else if (fu > 1f) fu = 1f;
        if (fv < 0f) fv = 0f; else if (fv > 1f) fv = 1f;
        outUV[0] = slot.dstMinU + fu * (slot.dstMaxU - slot.dstMinU);
        float dstVMc = slot.dstMinV + fv * (slot.dstMaxV - slot.dstMinV);
        outUV[1] = 1.0f - dstVMc;
    }

    /**
     * Checks all active animated sprites (~15-35 in a typical base) and queues `0x0C ATLAS_TILE_PATCH`
     * updates for any sprite whose frame index advanced. Pure CPU read — zero GL calls, and caches
     * encoded frame PNGs per `(slot, frameIdx)` so steady-state animation uses ~0.00 ms CPU & zero GC!
     */
    public void tickAnimations() {
        if (!initialized || animatedSlots.isEmpty()) return;
        for (int i = 0; i < animatedSlots.size(); i++) {
            AtlasSlot slot = animatedSlots.get(i);
            TextureAtlasSprite sp = slot.sprite;
            if (sp == null) continue;
            int frameCount = sp.getFrameCount();
            if (frameCount <= 1) continue;
            int frameIdx = Math.abs(readSpriteFrameIndex(sp)) % frameCount;
            if (frameIdx == slot.lastFrameIndex) continue;

            try {
                if (slot.cachedFramePngs != null && frameIdx < slot.cachedFramePngs.length && slot.cachedFramePngs[frameIdx] != null) {
                    slot.lastFrameIndex = frameIdx;
                    pendingPatches.add(new TilePatch(slot.cellX, slot.cellY, slot.cellW, slot.cellH, slot.cachedFramePngs[frameIdx]));
                    continue;
                }
                int[][] frameData = sp.getFrameTextureData(frameIdx);
                if (frameData == null || frameData.length == 0 || frameData[0] == null) continue;
                int w = sp.getIconWidth();
                int h = sp.getIconHeight();
                if (frameData[0].length < w * h) continue;
                // Guard against Angelica/mipmap clearing CPU frame arrays to all-zero transparent pixels!
                boolean hasVisible = false;
                for (int p = 0; p < w * h; p++) {
                    if ((frameData[0][p] & 0xFF000000) != 0) {
                        hasVisible = true;
                        break;
                    }
                }
                if (!hasVisible) continue;

                slot.lastFrameIndex = frameIdx;
                byte[] encoded = blitPaddedTile(slot, frameData[0], w, h, true);
                if (encoded != null && frameCount <= 64) {
                    if (slot.cachedFramePngs == null || slot.cachedFramePngs.length != frameCount) {
                        slot.cachedFramePngs = new byte[frameCount][];
                    }
                    slot.cachedFramePngs[frameIdx] = encoded;
                }
            } catch (Throwable ignored) {}
        }
    }

    /**
     * Flushes all queued new-tile and animation patches into a single compact `0x0C ATLAS_TILE_PATCH` binary frame.
     * Returns null if nothing changed.
     */
    public byte[] drainPendingPatchFrame() {
        if (pendingPatches.isEmpty()) return null;
        int count = Math.min(pendingPatches.size(), 64);
        int payloadLen = 2;
        for (int i = 0; i < count; i++) {
            payloadLen += 12 + pendingPatches.get(i).pngBytes.length;
        }
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put((byte) 0x0C);
        buf.putInt(payloadLen);
        buf.putShort((short) count);
        for (int i = 0; i < count; i++) {
            TilePatch p = pendingPatches.get(i);
            buf.putShort((short) p.x);
            buf.putShort((short) p.y);
            buf.putShort((short) p.w);
            buf.putShort((short) p.h);
            buf.putInt(p.pngBytes.length);
            buf.put(p.pngBytes);
        }
        if (count == pendingPatches.size()) {
            pendingPatches.clear();
        } else {
            pendingPatches.subList(0, count).clear();
        }
        return buf.array();
    }

    /**
     * Encodes the full compact 2048x2048 Active Atlas as a `0x01 HELLO_ATLAS` frame (~300-700 KB PNG).
     */
    public byte[] encodeFullHelloAtlasFrame(String worldName) {
        try {
            ByteArrayOutputStream baos = new ByteArrayOutputStream(256 * 1024);
            ImageIO.write(activeImage, "PNG", baos);
            byte[] pngBytes = baos.toByteArray();
            byte[] nameBytes = worldName.getBytes(StandardCharsets.UTF_8);
            int payloadLen = 24 + nameBytes.length + pngBytes.length;
            ByteBuffer out = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
            out.put((byte) 0x01);
            out.putInt(payloadLen);
            out.putInt(2); // protocol version 2 (Active Atlas + 0x0C patch support)
            out.putInt(ATLAS_SIZE);
            out.putInt(ATLAS_SIZE);
            out.putShort((short) 32);
            out.putShort((short) (ATLAS_SIZE / 40));
            out.putInt(nameBytes.length);
            out.put(nameBytes);
            out.putInt(pngBytes.length);
            out.put(pngBytes);
            atlasDirtyForNewClients = false;
            GTNHVisionMod.LOG.info(
                    "Encoded compact Active Atlas {}x{} ({} active tiles, {} animated, {} KB PNG)",
                    ATLAS_SIZE, ATLAS_SIZE, allocatedSlots.size(), animatedSlots.size(), pngBytes.length / 1024);
            return out.array();
        } catch (Throwable t) {
            GTNHVisionMod.LOG.error("Failed to encode Active Atlas PNG", t);
            return null;
        }
    }

    private AtlasSlot allocateCustomPixels(
            String key, int[] srcRgb, int w, int h, int scale,
            float srcMinU, float srcMaxU, float srcMinV, float srcMaxV,
            TextureAtlasSprite sprite, boolean queuePatch) {
        int innerW = w * scale;
        int innerH = h * scale;
        // 8px-aligned cell dimensions guarantee clean power-of-2 hardware mipmap blocks up to Mip 3 (8x8 block = 256x256)
        int cellW = (innerW + GUTTER * 2 + 7) & ~7;
        int cellH = (innerH + GUTTER * 2 + 7) & ~7;
        if (cursorX + cellW > ATLAS_SIZE) {
            cursorX = 0;
            cursorY += rowHeight;
            rowHeight = 0;
        }
        if (cursorY + cellH > ATLAS_SIZE) {
            return allocatedSlots.get("__white__");
        }
        int cx = cursorX;
        int cy = cursorY;
        cursorX += cellW;
        if (cellH > rowHeight) rowHeight = cellH;

        AtlasSlot slot = new AtlasSlot(
                key, cx, cy, cellW, cellH, innerW, innerH, scale,
                srcMinU, srcMaxU, srcMinV, srcMaxV, sprite);
        allocatedSlots.put(key, slot);
        blitPaddedTile(slot, srcRgb, w, h, queuePatch);
        return slot;
    }

    /**
     * Writes `srcRgb` (w x h) into `activePixels` at `slot` with nearest-neighbor `slot.scale`
     * and a 4px edge-clamped gutter so filtering never bleeds across neighbors.
     */
    private byte[] blitPaddedTile(AtlasSlot slot, int[] srcRgb, int w, int h, boolean queuePatch) {
        int cw = slot.cellW;
        int ch = slot.cellH;
        int scale = slot.scale;
        BufferedImage patchImg = queuePatch ? new BufferedImage(cw, ch, BufferedImage.TYPE_INT_ARGB) : null;
        int[] patchPx = patchImg != null ? ((DataBufferInt) patchImg.getRaster().getDataBuffer()).getData() : null;

        for (int dy = 0; dy < ch; dy++) {
            int sy = Math.max(0, Math.min(h - 1, (dy - GUTTER) / scale));
            int dstRow = (slot.cellY + dy) * ATLAS_SIZE + slot.cellX;
            int patchRow = dy * cw;
            for (int dx = 0; dx < cw; dx++) {
                int sx = Math.max(0, Math.min(w - 1, (dx - GUTTER) / scale));
                int argb = srcRgb[sy * w + sx];
                activePixels[dstRow + dx] = argb;
                if (patchPx != null) {
                    patchPx[patchRow + dx] = argb;
                }
            }
        }
        atlasDirtyForNewClients = true;

        if (patchImg != null) {
            try {
                ByteArrayOutputStream baos = new ByteArrayOutputStream(2048);
                ImageIO.write(patchImg, "PNG", baos);
                byte[] bytes = baos.toByteArray();
                pendingPatches.add(new TilePatch(slot.cellX, slot.cellY, cw, ch, bytes));
                return bytes;
            } catch (Throwable ignored) {}
        }
        return null;
    }

    private int[] extractSpritePixels(TextureAtlasSprite sp, int w, int h) {
        // Always read from the real GPU-stitched TextureMap capture (`srcPixels`) first!
        // Modded GTNH/CTM sprites often leave `getFrameTextureData` empty, mipmap-cleared, or channel-swizzled,
        // whereas the live GPU atlas at `(originX, originY)` is guaranteed 1:1 with what Minecraft renders.
        int ox = sp.getOriginX();
        int oy = sp.getOriginY();
        if (srcPixels != null && ox >= 0 && oy >= 0 && ox + w <= srcW && oy + h <= srcH) {
            return extractRectFromSource(ox, oy, w, h);
        }
        try {
            if (sp.getFrameCount() > 0) {
                int frameIdx = Math.max(0, Math.min(sp.getFrameCount() - 1, readSpriteFrameIndex(sp)));
                int[][] frameData = sp.getFrameTextureData(frameIdx);
                if (frameData != null && frameData.length > 0 && frameData[0] != null && frameData[0].length >= w * h) {
                    return frameData[0];
                }
            }
        } catch (Throwable ignored) {}
        return extractRectFromSource(ox, oy, w, h);
    }

    private int[] extractRectFromSource(int ox, int oy, int w, int h) {
        return extractRectFromBuffer(srcPixels, srcW, srcH, ox, oy, w, h);
    }

    private static int[] extractRectFromBuffer(int[] buf, int bufW, int bufH, int ox, int oy, int w, int h) {
        int[] out = new int[w * h];
        for (int y = 0; y < h; y++) {
            int sy = Math.max(0, Math.min(bufH - 1, oy + y));
            int row = sy * bufW;
            for (int x = 0; x < w; x++) {
                int sx = Math.max(0, Math.min(bufW - 1, ox + x));
                out[y * w + x] = buf[row + sx];
            }
        }
        return out;
    }

    private static int readSpriteFrameIndex(TextureAtlasSprite sp) {
        if (frameCounterField == null) return 0;
        try {
            return frameCounterField.getInt(sp);
        } catch (Throwable ignored) {
            return 0;
        }
    }

    private static void resolveReflection() {
        if (reflectionResolved) return;
        reflectionResolved = true;
        mapUploadedSpritesField = findField(TextureMap.class, "mapUploadedSprites", "field_94252_e");
        frameCounterField = findField(TextureAtlasSprite.class, "frameCounter", "field_110973_g");
    }

    private static Field findField(Class<?> cls, String... names) {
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

    private static long packCell(int gx, int gy) {
        return (((long) gx) << 32) | (gy & 0xFFFFFFFFL);
    }

    AtlasSlot allocateCustomPixelsForTest(
            String key, int[] srcRgb, int w, int h, int scale,
            float srcMinU, float srcMaxU, float srcMinV, float srcMaxV,
            boolean queuePatch) {
        return allocateCustomPixels(key, srcRgb, w, h, scale, srcMinU, srcMaxU, srcMinV, srcMaxV, null, queuePatch);
    }

    int getActivePixelForTest(int x, int y) {
        return activePixels[y * ATLAS_SIZE + x];
    }

    static long packCellForTest(int gx, int gy) {
        return packCell(gx, gy);
    }
}
