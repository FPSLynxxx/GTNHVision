package com.picode.gtnhvision;

import cpw.mods.fml.relauncher.Side;
import cpw.mods.fml.relauncher.SideOnly;
import java.nio.ByteBuffer;
import net.minecraft.client.renderer.OpenGlHelper;
import net.minecraft.client.shader.Framebuffer;
import org.lwjgl.BufferUtils;
import org.lwjgl.opengl.GL11;
import org.lwjgl.opengl.GL13;

/**
 * Tiny permanent OpenGL offscreen FBO shim loaded under Forge's LaunchClassLoader so
 * LWJGL3ify and Angelica transform all GL calls. Contains ZERO WAILA/UI logic so the
 * entire WAILA/ChromaticTooltips capture pipeline in `com.picode.gtnhvision.engine.*`
 * remains 100% live hot-reloadable without restarting Minecraft.
 */
@SideOnly(Side.CLIENT)
public final class OffscreenGlCaptureShim {

    @FunctionalInterface
    public interface DrawCallback {
        void draw() throws Exception;
    }

    private static Framebuffer framebuffer;
    private static ByteBuffer blackPixels;
    private static ByteBuffer whitePixels;

    private OffscreenGlCaptureShim() {}

    public static boolean isFramebufferSupported() {
        return OpenGlHelper.isFramebufferEnabled();
    }

    public static int getMaxTextureSize() {
        return Math.min(4096, GL11.glGetInteger(GL11.GL_MAX_TEXTURE_SIZE));
    }

    /**
     * Renders `drawCallback` twice into an offscreen FBO (once on a black matte, once on a white matte)
     * with normalized 2D GUI OpenGL state and returns `{ blackRgba, whiteRgba }` pixel buffers.
     */
    public static ByteBuffer[] captureDualMatte(
            int width, int height, int guiScale, float scale, DrawCallback drawCallback) throws Exception {
        int oldFramebuffer = GL11.glGetInteger(0x8CA6); // GL_FRAMEBUFFER_BINDING
        int oldMatrixMode = GL11.glGetInteger(GL11.GL_MATRIX_MODE);
        int oldActiveTexture = GL11.glGetInteger(GL13.GL_ACTIVE_TEXTURE);
        GL11.glPushAttrib(GL11.GL_ALL_ATTRIB_BITS);
        GL11.glPushClientAttrib(GL11.GL_CLIENT_PIXEL_STORE_BIT);
        OpenGlHelper.setActiveTexture(OpenGlHelper.defaultTexUnit);
        GL11.glMatrixMode(GL11.GL_PROJECTION);
        GL11.glPushMatrix();
        GL11.glMatrixMode(GL11.GL_MODELVIEW);
        GL11.glPushMatrix();
        try {
            if (framebuffer == null || framebuffer.framebufferWidth != width || framebuffer.framebufferHeight != height) {
                Framebuffer oldFb = framebuffer;
                framebuffer = null;
                blackPixels = null;
                whitePixels = null;
                if (oldFb != null) oldFb.deleteFramebuffer();
                framebuffer = new Framebuffer(width, height, true);
                blackPixels = BufferUtils.createByteBuffer(width * height * 4);
                whitePixels = BufferUtils.createByteBuffer(width * height * 4);
            }
            framebuffer.bindFramebuffer(true);

            renderMatte(0.0f, scale, width, height, guiScale, blackPixels, drawCallback);
            renderMatte(1.0f, scale, width, height, guiScale, whitePixels, drawCallback);
            return new ByteBuffer[] { blackPixels, whitePixels };
        } finally {
            OpenGlHelper.func_153171_g(OpenGlHelper.field_153198_e, oldFramebuffer);
            GL11.glMatrixMode(GL11.GL_MODELVIEW);
            GL11.glPopMatrix();
            GL11.glMatrixMode(GL11.GL_PROJECTION);
            GL11.glPopMatrix();
            GL11.glMatrixMode(oldMatrixMode);
            GL11.glPopClientAttrib();
            GL11.glPopAttrib();
            OpenGlHelper.setActiveTexture(oldActiveTexture);
        }
    }

    private static void normalize2dGuiState(int width, int height, int guiScale) {
        OpenGlHelper.setActiveTexture(OpenGlHelper.defaultTexUnit);
        GL11.glMatrixMode(GL11.GL_PROJECTION);
        GL11.glLoadIdentity();
        GL11.glOrtho(0, (double) width / guiScale, (double) height / guiScale, 0, 1000, 3000);
        GL11.glMatrixMode(GL11.GL_MODELVIEW);
        GL11.glLoadIdentity();
        GL11.glTranslatef(0, 0, -2000);
        GL11.glDisable(GL11.GL_SCISSOR_TEST);
        GL11.glDisable(GL11.GL_CULL_FACE);
        GL11.glDisable(GL11.GL_FOG);
        GL11.glDisable(GL11.GL_LIGHTING);
        GL11.glDisable(GL11.GL_DEPTH_TEST);
        GL11.glEnable(GL11.GL_TEXTURE_2D);
        GL11.glEnable(GL11.GL_ALPHA_TEST);
        GL11.glAlphaFunc(GL11.GL_GREATER, 0.1f);
        GL11.glEnable(GL11.GL_BLEND);
        GL11.glBlendFunc(GL11.GL_SRC_ALPHA, GL11.GL_ONE_MINUS_SRC_ALPHA);
        GL11.glColorMask(true, true, true, true);
        GL11.glDepthMask(true);
        GL11.glPixelStorei(GL11.GL_PACK_ALIGNMENT, 1);
        GL11.glPixelStorei(GL11.GL_PACK_ROW_LENGTH, 0);
        GL11.glPixelStorei(GL11.GL_PACK_SKIP_ROWS, 0);
        GL11.glPixelStorei(GL11.GL_PACK_SKIP_PIXELS, 0);
    }

    private static void renderMatte(
            float matte, float scale, int width, int height, int guiScale, ByteBuffer pixels, DrawCallback drawCallback)
            throws Exception {
        normalize2dGuiState(width, height, guiScale);
        GL11.glClearColor(matte, matte, matte, 1.0f);
        GL11.glClear(GL11.GL_COLOR_BUFFER_BIT | GL11.GL_DEPTH_BUFFER_BIT);
        GL11.glColor4f(1.0f, 1.0f, 1.0f, 1.0f);
        GL11.glPushMatrix();
        try {
            if (scale != 1.0f) {
                GL11.glScalef(scale, scale, 1.0f);
            }
            drawCallback.draw();
        } finally {
            GL11.glMatrixMode(GL11.GL_MODELVIEW);
            GL11.glPopMatrix();
        }
        pixels.clear();
        GL11.glReadPixels(0, 0, width, height, GL11.GL_RGBA, GL11.GL_UNSIGNED_BYTE, pixels);
    }

    public static void release() {
        Framebuffer fb = framebuffer;
        framebuffer = null;
        blackPixels = null;
        whitePixels = null;
        if (fb != null) {
            try {
                fb.deleteFramebuffer();
            } catch (Throwable ignored) {}
        }
    }
}
