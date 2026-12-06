package com.picode.gtnhvision;

import cpw.mods.fml.common.FMLCommonHandler;
import cpw.mods.fml.common.event.FMLInitializationEvent;
import cpw.mods.fml.common.eventhandler.SubscribeEvent;
import cpw.mods.fml.common.gameevent.TickEvent;
import cpw.mods.fml.relauncher.Side;
import cpw.mods.fml.relauncher.SideOnly;
import java.awt.image.BufferedImage;
import java.awt.image.DataBufferInt;
import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import javax.imageio.ImageIO;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.texture.ITextureObject;
import net.minecraft.client.renderer.texture.TextureMap;
import net.minecraftforge.client.event.RenderWorldLastEvent;
import net.minecraftforge.common.MinecraftForge;
import org.lwjgl.BufferUtils;
import org.lwjgl.opengl.GL11;
import org.lwjgl.opengl.GL12;

/**
 * Permanent Forge shim for CLIENT mode (loaded by LaunchClassLoader so LWJGL3ify/Angelica
 * ASM transforms apply to all GL calls). Delegates capture & WS logic to the hot-reloadable engine.
 */
@SideOnly(Side.CLIENT)
public class ClientProxy extends CommonProxy {

    private int clientReloadCheckTick = 0;

    @Override
    public void init(FMLInitializationEvent event) {
        super.init(event);
        if (GTNHVisionConfig.mode == GTNHVisionConfig.BridgeMode.CLIENT) {
            hotReload = new HotReloadManager(
                    GTNHVisionConfig.hotReloadJarPath,
                    "com.picode.gtnhvision.engine.ClientCaptureEngine",
                    ClientProxy::exportStitchedBlockAtlasFrame);
            hotReload.loadInitialOrReload();
            FMLCommonHandler.instance().bus().register(this);
            MinecraftForge.EVENT_BUS.register(this);
        }
    }

    @SubscribeEvent
    public void onClientTick(TickEvent.ClientTickEvent event) {
        if (event.phase != TickEvent.Phase.END || hotReload == null) {
            return;
        }
        clientReloadCheckTick++;
        if (clientReloadCheckTick % 20 == 0) {
            hotReload.checkForUpdate();
        }
        IGtnhVisionEngine eng = hotReload.getEngine();
        if (eng != null) {
            eng.onClientTick();
        }
    }

    @SubscribeEvent
    public void onRenderWorldLast(RenderWorldLastEvent event) {
        if (hotReload == null) {
            return;
        }
        IGtnhVisionEngine eng = hotReload.getEngine();
        if (eng != null) {
            eng.onRenderWorldLast();
        }
    }

    @SubscribeEvent
    public void onRenderTick(TickEvent.RenderTickEvent event) {
        if (event.phase != TickEvent.Phase.END || hotReload == null) {
            return;
        }
        IGtnhVisionEngine eng = hotReload.getEngine();
        if (eng != null) {
            eng.onRenderTick();
        }
    }

    public static final class RawAtlasPixels {
        public final int width;
        public final int height;
        public final int[] argb;

        public RawAtlasPixels(int width, int height, int[] argb) {
            this.width = width;
            this.height = height;
            this.argb = argb;
        }
    }

    /**
     * Direct GPU -> int[] ARGB readback in LaunchClassLoader, eliminating the ~750 MB 8K PNG encode -> decode round-trip!
     */
    public static RawAtlasPixels captureStitchedBlockAtlasPixels() {
        try {
            Minecraft mc = Minecraft.getMinecraft();
            if (mc == null || mc.getTextureManager() == null) return null;
            ITextureObject texObj = mc.getTextureManager().getTexture(TextureMap.locationBlocksTexture);
            if (texObj == null) return null;
            int glId = texObj.getGlTextureId();
            if (glId <= 0) return null;

            int prevTex = GL11.glGetInteger(GL11.GL_TEXTURE_BINDING_2D);
            try {
                mc.getTextureManager().bindTexture(TextureMap.locationBlocksTexture);
                int width = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0, GL11.GL_TEXTURE_WIDTH);
                int height = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0, GL11.GL_TEXTURE_HEIGHT);
                if (width <= 0 || height <= 0) return null;

                ByteBuffer pixels = BufferUtils.createByteBuffer(width * height * 4);
                GL11.glGetTexImage(GL11.GL_TEXTURE_2D, 0, GL12.GL_BGRA, GL11.GL_UNSIGNED_BYTE, pixels);
                int[] argb = new int[width * height];
                for (int i = 0; i < argb.length; i++) {
                    int b = pixels.get(i * 4) & 0xFF;
                    int g = pixels.get(i * 4 + 1) & 0xFF;
                    int r = pixels.get(i * 4 + 2) & 0xFF;
                    int a = pixels.get(i * 4 + 3) & 0xFF;
                    argb[i] = (a << 24) | (r << 16) | (g << 8) | b;
                }
                return new RawAtlasPixels(width, height, argb);
            } finally {
                GL11.glBindTexture(GL11.GL_TEXTURE_2D, prevTex);
            }
        } catch (Throwable t) {
            GTNHVisionMod.LOG.error("Failed to capture stitched TextureMap pixels", t);
            return null;
        }
    }

    /**
     * Executed inside LaunchClassLoader so LWJGL3ify/Angelica GLStateManager hooks work safely.
     */
    public static byte[] exportStitchedBlockAtlasFrame() {
        try {
            RawAtlasPixels raw = captureStitchedBlockAtlasPixels();
            if (raw == null) return null;
            BufferedImage img = new BufferedImage(raw.width, raw.height, BufferedImage.TYPE_INT_ARGB);
            int[] dst = ((DataBufferInt) img.getRaster().getDataBuffer()).getData();
            System.arraycopy(raw.argb, 0, dst, 0, raw.argb.length);

            ByteArrayOutputStream baos = new ByteArrayOutputStream();
            ImageIO.write(img, "PNG", baos);
            byte[] pngBytes = baos.toByteArray();

            GTNHVisionMod.LOG.info(
                    "Exported REAL stitched Minecraft+GTNH block atlas: {}x{} ({} KB PNG)",
                    raw.width,
                    raw.height,
                    pngBytes.length / 1024);
            return WireProtocol.encodeHelloAtlas(
                    raw.width, raw.height, 16, Math.max(1, raw.width / 16), "GTNH 2.9.0 (Live Client)", pngBytes);
        } catch (Throwable t) {
            GTNHVisionMod.LOG.error("Failed to export stitched TextureMap atlas", t);
            return null;
        }
    }
}
