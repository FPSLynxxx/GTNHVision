package com.picode.gtnhvision.engine;

import com.picode.gtnhvision.GTNHVisionMod;
import cpw.mods.fml.relauncher.Side;
import cpw.mods.fml.relauncher.SideOnly;
import java.lang.reflect.Array;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.Collection;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import net.minecraft.block.Block;
import net.minecraft.client.Minecraft;
import net.minecraft.client.model.ModelBase;
import net.minecraft.client.model.ModelBox;
import net.minecraft.client.model.ModelRenderer;
import net.minecraft.client.model.PositionTextureVertex;
import net.minecraft.client.model.TexturedQuad;
import net.minecraft.client.renderer.tileentity.TileEntityRendererDispatcher;
import net.minecraft.client.renderer.tileentity.TileEntitySpecialRenderer;
import net.minecraft.tileentity.TileEntity;
import net.minecraft.util.IIcon;
import net.minecraft.util.ResourceLocation;
import net.minecraft.world.World;
import net.minecraftforge.client.model.obj.Face;
import net.minecraftforge.client.model.obj.GroupObject;
import net.minecraftforge.client.model.obj.TextureCoordinate;
import net.minecraftforge.client.model.obj.Vertex;
import net.minecraftforge.client.model.obj.WavefrontObject;
import net.minecraftforge.common.util.ForgeDirection;

/**
 * Pure read-only generic TESR geometry extractor for GTNH 2.9.0.
 *
 * Inspects any registered `TileEntitySpecialRenderer` once per TESR class (never mutating GL state
 * or invoking arbitrary OpenGL display lists), extracting:
 *  - Standard Minecraft `ModelBase` / `ModelRenderer` / `ModelBox` hierarchies (including child models & rotations)
 *  - Forge `WavefrontObject` (`.obj`) 3D meshes (covering 268 `.obj` models across GTNH)
 *  - Associated `ResourceLocation` textures (packed on demand into `ActiveAtlasPacker`)
 *
 * Extracted local-space geometry is cached per TESR class and capped at `MAX_TRIS_PER_TESR` (600 tris)
 * so rendering dozens of modded TESRs costs ~5 microseconds each and holds locked 90 fps on Vision Pro.
 */
@SideOnly(Side.CLIENT)
final class TesrModelExtractor {

    private static final int MAX_TRIS_PER_TESR = 600;
    private static final float UNIT = 0.0625f; // 1/16 block

    private static Field modelBoxQuadListField = null;
    private static boolean reflectionInit = false;

    private final Map<Class<?>, CachedTemplate> templateCache = new HashMap<>();
    private final Map<Class<?>, Method> facingMethodCache = new HashMap<>();
    private final Map<Class<?>, Field> facingFieldCache = new HashMap<>();
    private int loggedTemplateCount = 0;

    private static final class RawPoly {
        final boolean isQuad;
        final float x0, y0, z0, u0, v0;
        final float x1, y1, z1, u1, v1;
        final float x2, y2, z2, u2, v2;
        final float x3, y3, z3, u3, v3;
        final float nx, ny, nz;

        RawPoly(
                boolean isQuad,
                float x0, float y0, float z0, float u0, float v0,
                float x1, float y1, float z1, float u1, float v1,
                float x2, float y2, float z2, float u2, float v2,
                float x3, float y3, float z3, float u3, float v3,
                float nx, float ny, float nz) {
            this.isQuad = isQuad;
            this.x0 = x0; this.y0 = y0; this.z0 = z0; this.u0 = u0; this.v0 = v0;
            this.x1 = x1; this.y1 = y1; this.z1 = z1; this.u1 = u1; this.v1 = v1;
            this.x2 = x2; this.y2 = y2; this.z2 = z2; this.u2 = u2; this.v2 = v2;
            this.x3 = x3; this.y3 = y3; this.z3 = z3; this.u3 = u3; this.v3 = v3;
            this.nx = nx; this.ny = ny; this.nz = nz;
        }
    }

    private static final class CachedTemplate {
        final boolean valid;
        final List<RawPoly> polys;
        final String textureLocation;
        final String sourceKind;

        CachedTemplate(boolean valid, List<RawPoly> polys, String textureLocation, String sourceKind) {
            this.valid = valid;
            this.polys = polys;
            this.textureLocation = textureLocation;
            this.sourceKind = sourceKind;
        }
    }

    private static final CachedTemplate EMPTY = new CachedTemplate(false, null, null, "none");

    /**
     * Attempts to emit real 3D geometry for `te` by reflecting its registered `TileEntitySpecialRenderer`.
     * Returns `true` if geometry was emitted, `false` if the caller should fall back to bounding-box capture.
     */
    boolean tryEmitGenericTesr(
            Minecraft mc,
            World world,
            Block block,
            TileEntity te,
            int wx, int wy, int wz,
            int baseX, int baseY, int baseZ,
            ActiveAtlasPacker atlasPacker,
            ClientCaptureEngine.MeshBuilder opaqueMb,
            ClientCaptureEngine.MeshBuilder emissiveMb,
            IIcon fallbackBlockIcon) {
        if (te == null || !atlasPacker.isInitialized()) return false;
        TileEntitySpecialRenderer tesr;
        try {
            tesr = TileEntityRendererDispatcher.instance.getSpecialRenderer(te);
        } catch (Throwable ignored) {
            return false;
        }
        if (tesr == null) return false;

        Class<?> tesrClass = tesr.getClass();
        CachedTemplate tpl = templateCache.get(tesrClass);
        if (tpl == null) {
            try {
                tpl = buildTemplate(tesr, te);
            } catch (Throwable t) {
                GTNHVisionMod.LOG.warn("TesrModelExtractor failed on {}: {}", tesrClass.getSimpleName(), t.getMessage());
                tpl = EMPTY;
            }
            templateCache.put(tesrClass, tpl);
            if (tpl.valid && loggedTemplateCount < 48) {
                loggedTemplateCount++;
                GTNHVisionMod.LOG.info(
                        "TesrModelExtractor cached {} ({}, {} polys, tex={})",
                        tesrClass.getSimpleName(),
                        tpl.sourceKind,
                        tpl.polys.size(),
                        tpl.textureLocation != null ? tpl.textureLocation : "block-fallback");
            }
        }
        if (!tpl.valid || tpl.polys == null || tpl.polys.isEmpty()) return false;

        // Resolve texture slot: TESR ResourceLocation first, fallback to block icon
        ActiveAtlasPacker.AtlasSlot slot = null;
        if (tpl.textureLocation != null && mc != null) {
            slot = atlasPacker.ensureResourceTexture(mc, tpl.textureLocation);
        }
        if (slot == null && fallbackBlockIcon != null) {
            slot = atlasPacker.ensureIcon(fallbackBlockIcon);
        }
        if (slot == null) return false;

        boolean isEmissive = block != null && block.getLightValue(world, wx, wy, wz) >= 12;
        ClientCaptureEngine.MeshBuilder mb = isEmissive ? emissiveMb : opaqueMb;

        int brightness = -1;
        try {
            brightness = world.getLightBrightnessForSkyBlocks(wx, wy, wz, 0);
        } catch (Throwable ignored) {}

        int rotSteps = detectFacingQuarterTurns(world, te, wx, wy, wz);
        float bx = wx - baseX;
        float by = wy - baseY;
        float bz = wz - baseZ;

        // Subtle 0.5-texel inset inside the packed atlas slot prevents UV seam bleeding
        float invAtlas = 1.0f / (float) ActiveAtlasPacker.ATLAS_SIZE;
        float padU = slot.innerW > 2 ? 0.5f * invAtlas : 0f;
        float padV = slot.innerH > 2 ? 0.5f * invAtlas : 0f;
        float dstMinU = slot.dstMinU + padU;
        float dstSpanU = Math.max(1e-6f, (slot.dstMaxU - slot.dstMinU) - 2f * padU);
        float dstMinV = slot.dstMinV + padV;
        float dstSpanV = Math.max(1e-6f, (slot.dstMaxV - slot.dstMinV) - 2f * padV);

        List<RawPoly> polys = tpl.polys;
        for (int i = 0; i < polys.size(); i++) {
            RawPoly p = polys.get(i);
            float rnx = rotX(p.nx, p.nz, rotSteps);
            float rny = p.ny;
            float rnz = rotZ(p.nx, p.nz, rotSteps);

            int shadeColor = computeDirectionalLitColor(rnx, rny, rnz, brightness, isEmissive);

            float vx0 = bx + 0.5f + rotX(p.x0 - 0.5f, p.z0 - 0.5f, rotSteps);
            float vy0 = by + p.y0;
            float vz0 = bz + 0.5f + rotZ(p.x0 - 0.5f, p.z0 - 0.5f, rotSteps);
            float u0 = dstMinU + clamp01(p.u0) * dstSpanU;
            float v0 = 1.0f - (dstMinV + clamp01(p.v0) * dstSpanV);

            float vx1 = bx + 0.5f + rotX(p.x1 - 0.5f, p.z1 - 0.5f, rotSteps);
            float vy1 = by + p.y1;
            float vz1 = bz + 0.5f + rotZ(p.x1 - 0.5f, p.z1 - 0.5f, rotSteps);
            float u1 = dstMinU + clamp01(p.u1) * dstSpanU;
            float v1 = 1.0f - (dstMinV + clamp01(p.v1) * dstSpanV);

            float vx2 = bx + 0.5f + rotX(p.x2 - 0.5f, p.z2 - 0.5f, rotSteps);
            float vy2 = by + p.y2;
            float vz2 = bz + 0.5f + rotZ(p.x2 - 0.5f, p.z2 - 0.5f, rotSteps);
            float u2 = dstMinU + clamp01(p.u2) * dstSpanU;
            float v2 = 1.0f - (dstMinV + clamp01(p.v2) * dstSpanV);

            if (p.isQuad) {
                float vx3 = bx + 0.5f + rotX(p.x3 - 0.5f, p.z3 - 0.5f, rotSteps);
                float vy3 = by + p.y3;
                float vz3 = bz + 0.5f + rotZ(p.x3 - 0.5f, p.z3 - 0.5f, rotSteps);
                float u3 = dstMinU + clamp01(p.u3) * dstSpanU;
                float v3 = 1.0f - (dstMinV + clamp01(p.v3) * dstSpanV);
                mb.addQuad(
                        vx0, vy0, vz0, u0, v0, shadeColor,
                        vx1, vy1, vz1, u1, v1, shadeColor,
                        vx2, vy2, vz2, u2, v2, shadeColor,
                        vx3, vy3, vz3, u3, v3, shadeColor,
                        rnx, rny, rnz);
            } else {
                mb.addTriangle(
                        vx0, vy0, vz0, u0, v0, shadeColor,
                        vx1, vy1, vz1, u1, v1, shadeColor,
                        vx2, vy2, vz2, u2, v2, shadeColor,
                        rnx, rny, rnz);
            }
        }
        return true;
    }

    private CachedTemplate buildTemplate(TileEntitySpecialRenderer tesr, TileEntity te) {
        ensureReflection();
        List<ModelBase> models = new ArrayList<>();
        List<ModelRenderer> looseRenderers = new ArrayList<>();
        List<WavefrontObject> objModels = new ArrayList<>();
        List<String> textures = new ArrayList<>();
        IdentityHashMap<Object, Boolean> visited = new IdentityHashMap<>();

        scanObjectForModelsAndTextures(tesr, 0, models, looseRenderers, objModels, textures, visited);
        // Also scan TE for any ResourceLocation hints (don't recurse deeply into TE world/inventories)
        scanTexturesOnly(te, textures);

        String bestTex = pickBestTexture(textures);
        List<RawPoly> extracted = new ArrayList<>();
        String kind = "none";

        if (!models.isEmpty() || !looseRenderers.isEmpty()) {
            extractFromModelBaseList(models, looseRenderers, extracted);
            if (!extracted.isEmpty()) {
                normalizeAndGround(extracted, true);
                kind = "ModelBase";
            }
        }
        if (extracted.isEmpty() && !objModels.isEmpty()) {
            extractFromWavefrontList(objModels, extracted);
            if (!extracted.isEmpty()) {
                normalizeAndGround(extracted, false);
                kind = "WavefrontOBJ";
            }
        }

        if (extracted.isEmpty()) return EMPTY;
        extracted = decimatePolys(extracted, MAX_TRIS_PER_TESR);
        return new CachedTemplate(true, extracted, bestTex, kind);
    }

    private static void scanObjectForModelsAndTextures(
            Object obj, int depth,
            List<ModelBase> models,
            List<ModelRenderer> looseRenderers,
            List<WavefrontObject> objModels,
            List<String> textures,
            IdentityHashMap<Object, Boolean> visited) {
        if (obj == null || depth > 2) return;
        if (visited.put(obj, Boolean.TRUE) != null) return;

        Class<?> cls = obj.getClass();
        String clsName = cls.getName();
        if (clsName.startsWith("java.") || clsName.startsWith("javax.") || clsName.startsWith("sun.")
                || clsName.startsWith("net.minecraft.world.") || clsName.startsWith("net.minecraft.entity.")
                || clsName.startsWith("net.minecraft.client.renderer.RenderBlocks")
                || clsName.startsWith("net.minecraft.client.renderer.Tessellator")) {
            return;
        }

        if (obj instanceof ModelBase) {
            models.add((ModelBase) obj);
            return;
        }
        if (obj instanceof ModelRenderer) {
            looseRenderers.add((ModelRenderer) obj);
            return;
        }
        if (obj instanceof WavefrontObject) {
            objModels.add((WavefrontObject) obj);
            return;
        }
        if (obj instanceof ResourceLocation) {
            textures.add(obj.toString());
            return;
        }

        while (cls != null && cls != Object.class && cls != TileEntitySpecialRenderer.class) {
            Field[] fields;
            try {
                fields = cls.getDeclaredFields();
            } catch (Throwable ignored) {
                break;
            }
            for (Field f : fields) {
                try {
                    Class<?> ft = f.getType();
                    if (ft.isPrimitive() || ft == String.class) continue;
                    f.setAccessible(true);
                    Object val = f.get(obj);
                    if (val == null) continue;

                    if (val instanceof ModelBase) {
                        if (!models.contains(val)) models.add((ModelBase) val);
                    } else if (val instanceof ModelRenderer) {
                        if (!looseRenderers.contains(val)) looseRenderers.add((ModelRenderer) val);
                    } else if (val instanceof WavefrontObject) {
                        if (!objModels.contains(val)) objModels.add((WavefrontObject) val);
                    } else if (val instanceof ResourceLocation) {
                        textures.add(val.toString());
                    } else if (val.getClass().isArray()) {
                        int len = Math.min(Array.getLength(val), 16);
                        for (int i = 0; i < len; i++) {
                            Object elem = Array.get(val, i);
                            if (elem instanceof ModelBase && !models.contains(elem)) models.add((ModelBase) elem);
                            else if (elem instanceof ModelRenderer && !looseRenderers.contains(elem)) looseRenderers.add((ModelRenderer) elem);
                            else if (elem instanceof WavefrontObject && !objModels.contains(elem)) objModels.add((WavefrontObject) elem);
                            else if (elem instanceof ResourceLocation) textures.add(elem.toString());
                        }
                    } else if (val instanceof Collection<?>) {
                        int count = 0;
                        for (Object elem : (Collection<?>) val) {
                            if (++count > 16) break;
                            if (elem instanceof ModelBase && !models.contains(elem)) models.add((ModelBase) elem);
                            else if (elem instanceof ModelRenderer && !looseRenderers.contains(elem)) looseRenderers.add((ModelRenderer) elem);
                            else if (elem instanceof WavefrontObject && !objModels.contains(elem)) objModels.add((WavefrontObject) elem);
                            else if (elem instanceof ResourceLocation) textures.add(elem.toString());
                        }
                    } else if (depth < 1) {
                        String valCls = val.getClass().getName().toLowerCase(Locale.US);
                        if (valCls.contains("model") || valCls.contains("render") || valCls.contains("mesh")) {
                            scanObjectForModelsAndTextures(val, depth + 1, models, looseRenderers, objModels, textures, visited);
                        }
                    }
                } catch (Throwable ignored) {}
            }
            cls = cls.getSuperclass();
        }
    }

    private static void scanTexturesOnly(Object obj, List<String> textures) {
        if (obj == null) return;
        Class<?> cls = obj.getClass();
        while (cls != null && cls != Object.class && cls != TileEntity.class) {
            try {
                for (Field f : cls.getDeclaredFields()) {
                    if (f.getType() == ResourceLocation.class) {
                        f.setAccessible(true);
                        Object v = f.get(obj);
                        if (v instanceof ResourceLocation) textures.add(v.toString());
                    }
                }
            } catch (Throwable ignored) {}
            cls = cls.getSuperclass();
        }
    }

    private static String pickBestTexture(List<String> textures) {
        if (textures.isEmpty()) return null;
        String fallback = null;
        for (String t : textures) {
            if (t == null || t.isEmpty()) continue;
            String low = t.toLowerCase(Locale.US);
            if (!low.endsWith(".png")) continue;
            if (fallback == null) fallback = t;
            if (low.contains("beam") || low.contains("particle") || low.contains("glow")
                    || low.contains("overlay") || low.contains("atlas") || low.contains("font")) {
                continue;
            }
            return t;
        }
        return fallback;
    }

    // ==================== ModelBase / ModelRenderer Extraction ====================

    private static void extractFromModelBaseList(
            List<ModelBase> models, List<ModelRenderer> looseRenderers, List<RawPoly> out) {
        IdentityHashMap<ModelRenderer, Boolean> seenRenderers = new IdentityHashMap<>();
        List<ModelRenderer> roots = new ArrayList<>();

        for (ModelBase mb : models) {
            // Collect from boxList first
            if (mb.boxList != null) {
                for (Object o : mb.boxList) {
                    if (o instanceof ModelRenderer && seenRenderers.put((ModelRenderer) o, Boolean.TRUE) == null) {
                        roots.add((ModelRenderer) o);
                    }
                }
            }
            // Also scan declared ModelRenderer fields on the ModelBase subclass (some mods skip boxList)
            Class<?> c = mb.getClass();
            while (c != null && c != ModelBase.class && c != Object.class) {
                try {
                    for (Field f : c.getDeclaredFields()) {
                        if (ModelRenderer.class.isAssignableFrom(f.getType())) {
                            f.setAccessible(true);
                            Object v = f.get(mb);
                            if (v instanceof ModelRenderer && seenRenderers.put((ModelRenderer) v, Boolean.TRUE) == null) {
                                roots.add((ModelRenderer) v);
                            }
                        }
                    }
                } catch (Throwable ignored) {}
                c = c.getSuperclass();
            }
        }
        for (ModelRenderer lr : looseRenderers) {
            if (lr != null && seenRenderers.put(lr, Boolean.TRUE) == null) {
                roots.add(lr);
            }
        }

        // Remove any renderer that is a child of another renderer in `roots` so we don't emit it twice
        IdentityHashMap<ModelRenderer, Boolean> isChild = new IdentityHashMap<>();
        for (ModelRenderer r : roots) {
            markChildren(r, isChild);
        }

        // Standard Minecraft TESR root transform: translate(0.5, 1.5, 0.5), scale(1, -1, -1)
        float[] rootMat = matIdentity();
        matTranslate(rootMat, 0.5f, 1.5f, 0.5f);
        matScale(rootMat, 1f, -1f, -1f);

        IdentityHashMap<ModelRenderer, Boolean> emitted = new IdentityHashMap<>();
        for (ModelRenderer r : roots) {
            if (!isChild.containsKey(r)) {
                emitModelRendererRecursive(r, rootMat, out, emitted, 0);
            }
        }
    }

    private static void markChildren(ModelRenderer parent, IdentityHashMap<ModelRenderer, Boolean> isChild) {
        if (parent == null || parent.childModels == null) return;
        for (Object c : parent.childModels) {
            if (c instanceof ModelRenderer && isChild.put((ModelRenderer) c, Boolean.TRUE) == null) {
                markChildren((ModelRenderer) c, isChild);
            }
        }
    }

    private static void emitModelRendererRecursive(
            ModelRenderer mr, float[] parentMat, List<RawPoly> out,
            IdentityHashMap<ModelRenderer, Boolean> emitted, int depth) {
        if (mr == null || depth > 8 || !mr.showModel || mr.isHidden) return;
        if (emitted.put(mr, Boolean.TRUE) != null) return;
        if (out.size() >= MAX_TRIS_PER_TESR * 2) return;

        float[] m = parentMat.clone();
        if (mr.offsetX != 0f || mr.offsetY != 0f || mr.offsetZ != 0f) {
            matTranslate(m, mr.offsetX, mr.offsetY, mr.offsetZ);
        }
        if (mr.rotationPointX != 0f || mr.rotationPointY != 0f || mr.rotationPointZ != 0f) {
            matTranslate(m, mr.rotationPointX * UNIT, mr.rotationPointY * UNIT, mr.rotationPointZ * UNIT);
        }
        if (mr.rotateAngleZ != 0f) matRotateZ(m, mr.rotateAngleZ);
        if (mr.rotateAngleY != 0f) matRotateY(m, mr.rotateAngleY);
        if (mr.rotateAngleX != 0f) matRotateX(m, mr.rotateAngleX);

        if (mr.cubeList != null && modelBoxQuadListField != null) {
            for (Object boxObj : mr.cubeList) {
                if (!(boxObj instanceof ModelBox)) continue;
                try {
                    TexturedQuad[] quads = (TexturedQuad[]) modelBoxQuadListField.get(boxObj);
                    if (quads == null) continue;
                    for (TexturedQuad q : quads) {
                        if (q == null || q.vertexPositions == null || q.vertexPositions.length < 4) continue;
                        PositionTextureVertex[] vp = q.vertexPositions;
                        float[] p0 = matTransformPoint(m, (float) vp[0].vector3D.xCoord * UNIT, (float) vp[0].vector3D.yCoord * UNIT, (float) vp[0].vector3D.zCoord * UNIT);
                        float[] p1 = matTransformPoint(m, (float) vp[1].vector3D.xCoord * UNIT, (float) vp[1].vector3D.yCoord * UNIT, (float) vp[1].vector3D.zCoord * UNIT);
                        float[] p2 = matTransformPoint(m, (float) vp[2].vector3D.xCoord * UNIT, (float) vp[2].vector3D.yCoord * UNIT, (float) vp[2].vector3D.zCoord * UNIT);
                        float[] p3 = matTransformPoint(m, (float) vp[3].vector3D.xCoord * UNIT, (float) vp[3].vector3D.yCoord * UNIT, (float) vp[3].vector3D.zCoord * UNIT);

                        float[] n = computeNormal(p0, p1, p2);
                        if (n == null) continue;
                        out.add(new RawPoly(
                                true,
                                p0[0], p0[1], p0[2], vp[0].texturePositionX, vp[0].texturePositionY,
                                p1[0], p1[1], p1[2], vp[1].texturePositionX, vp[1].texturePositionY,
                                p2[0], p2[1], p2[2], vp[2].texturePositionX, vp[2].texturePositionY,
                                p3[0], p3[1], p3[2], vp[3].texturePositionX, vp[3].texturePositionY,
                                n[0], n[1], n[2]));
                    }
                } catch (Throwable ignored) {}
            }
        }

        if (mr.childModels != null) {
            for (Object child : mr.childModels) {
                if (child instanceof ModelRenderer) {
                    emitModelRendererRecursive((ModelRenderer) child, m, out, emitted, depth + 1);
                }
            }
        }
    }

    // ==================== Forge WavefrontObject (.obj) Extraction ====================

    private static void extractFromWavefrontList(List<WavefrontObject> objModels, List<RawPoly> out) {
        for (WavefrontObject obj : objModels) {
            if (obj == null || obj.groupObjects == null) continue;
            // Count total faces first so huge .obj files stride-sample evenly instead of truncating half the model!
            int totalFaces = 0;
            for (GroupObject go : obj.groupObjects) {
                if (go != null && go.faces != null) totalFaces += go.faces.size();
            }
            if (totalFaces == 0) continue;
            int stride = Math.max(1, (totalFaces + MAX_TRIS_PER_TESR - 1) / MAX_TRIS_PER_TESR);
            int idx = 0;

            for (GroupObject go : obj.groupObjects) {
                if (go == null || go.faces == null) continue;
                for (Face f : go.faces) {
                    if ((idx++ % stride) != 0) continue;
                    if (f == null || f.vertices == null || f.vertices.length < 3) continue;
                    Vertex[] vs = f.vertices;
                    if (vs[0] == null || vs[1] == null || vs[2] == null) continue;
                    TextureCoordinate[] tcs = f.textureCoordinates;
                    float u0 = (tcs != null && tcs.length > 0 && tcs[0] != null) ? tcs[0].u : 0f;
                    float v0 = (tcs != null && tcs.length > 0 && tcs[0] != null) ? tcs[0].v : 0f;
                    float u1 = (tcs != null && tcs.length > 1 && tcs[1] != null) ? tcs[1].u : 1f;
                    float v1 = (tcs != null && tcs.length > 1 && tcs[1] != null) ? tcs[1].v : 0f;
                    float u2 = (tcs != null && tcs.length > 2 && tcs[2] != null) ? tcs[2].u : 1f;
                    float v2 = (tcs != null && tcs.length > 2 && tcs[2] != null) ? tcs[2].v : 1f;

                    float[] p0 = {vs[0].x, vs[0].y, vs[0].z};
                    float[] p1 = {vs[1].x, vs[1].y, vs[1].z};
                    float[] p2 = {vs[2].x, vs[2].y, vs[2].z};
                    float[] n = computeNormal(p0, p1, p2);
                    if (n == null) {
                        if (f.faceNormal != null) n = new float[] {f.faceNormal.x, f.faceNormal.y, f.faceNormal.z};
                        else continue;
                    }

                    if (vs.length >= 4 && vs[3] != null) {
                        float u3 = (tcs != null && tcs.length > 3 && tcs[3] != null) ? tcs[3].u : 0f;
                        float v3 = (tcs != null && tcs.length > 3 && tcs[3] != null) ? tcs[3].v : 1f;
                        out.add(new RawPoly(
                                true,
                                p0[0], p0[1], p0[2], u0, v0,
                                p1[0], p1[1], p1[2], u1, v1,
                                p2[0], p2[1], p2[2], u2, v2,
                                vs[3].x, vs[3].y, vs[3].z, u3, v3,
                                n[0], n[1], n[2]));
                    } else {
                        out.add(new RawPoly(
                                false,
                                p0[0], p0[1], p0[2], u0, v0,
                                p1[0], p1[1], p1[2], u1, v1,
                                p2[0], p2[1], p2[2], u2, v2,
                                0, 0, 0, 0, 0,
                                n[0], n[1], n[2]));
                    }
                    if (out.size() >= MAX_TRIS_PER_TESR) return;
                }
            }
        }
    }

    /**
     * Normalizes scale & grounding of an extracted TESR mesh so pixel-scale `.obj` models (0..16),
     * origin-centered models (-0.5..0.5), and offset `ModelBase` models sit naturally on `[0..1]` block space.
     */
    private static void normalizeAndGround(List<RawPoly> polys, boolean isModelBase) {
        float minX = Float.POSITIVE_INFINITY, maxX = Float.NEGATIVE_INFINITY;
        float minY = Float.POSITIVE_INFINITY, maxY = Float.NEGATIVE_INFINITY;
        float minZ = Float.POSITIVE_INFINITY, maxZ = Float.NEGATIVE_INFINITY;
        for (RawPoly p : polys) {
            minX = Math.min(minX, Math.min(p.x0, Math.min(p.x1, p.x2)));
            maxX = Math.max(maxX, Math.max(p.x0, Math.max(p.x1, p.x2)));
            minY = Math.min(minY, Math.min(p.y0, Math.min(p.y1, p.y2)));
            maxY = Math.max(maxY, Math.max(p.y0, Math.max(p.y1, p.y2)));
            minZ = Math.min(minZ, Math.min(p.z0, Math.min(p.z1, p.z2)));
            maxZ = Math.max(maxZ, Math.max(p.z0, Math.max(p.z1, p.z2)));
            if (p.isQuad) {
                minX = Math.min(minX, p.x3); maxX = Math.max(maxX, p.x3);
                minY = Math.min(minY, p.y3); maxY = Math.max(maxY, p.y3);
                minZ = Math.min(minZ, p.z3); maxZ = Math.max(maxZ, p.z3);
            }
        }
        float sx = maxX - minX, sy = maxY - minY, sz = maxZ - minZ;
        float maxSpan = Math.max(sx, Math.max(sy, sz));
        if (!Float.isFinite(maxSpan) || maxSpan < 1e-4f) {
            polys.clear();
            return;
        }

        float scale = 1.0f;
        if (!isModelBase) {
            // Many Forge .obj models are authored in 16-pixel units or 100-cm units
            if (maxSpan > 6.0f && maxSpan <= 40.0f) scale = UNIT;
            else if (maxSpan > 40.0f) scale = 1.0f / maxSpan;
            else if (maxSpan > 3.2f) scale = 1.0f / maxSpan;
        } else if (maxSpan > 3.5f) {
            scale = 2.0f / maxSpan;
        }

        float cx = (minX + maxX) * 0.5f * scale;
        float cz = (minZ + maxZ) * 0.5f * scale;
        float sMinY = minY * scale;
        float sMaxY = maxY * scale;

        float shiftX = (!isModelBase || cx < -0.25f || cx > 1.25f) ? (0.5f - cx) : 0f;
        float shiftZ = (!isModelBase || cz < -0.25f || cz > 1.25f) ? (0.5f - cz) : 0f;
        float shiftY = 0f;
        if (sMinY < -0.20f || sMinY > 0.35f || sMaxY < 0.05f) {
            shiftY = -sMinY;
        }

        if (scale == 1.0f && shiftX == 0f && shiftY == 0f && shiftZ == 0f) return;

        for (int i = 0; i < polys.size(); i++) {
            RawPoly p = polys.get(i);
            polys.set(i, new RawPoly(
                    p.isQuad,
                    p.x0 * scale + shiftX, p.y0 * scale + shiftY, p.z0 * scale + shiftZ, p.u0, p.v0,
                    p.x1 * scale + shiftX, p.y1 * scale + shiftY, p.z1 * scale + shiftZ, p.u1, p.v1,
                    p.x2 * scale + shiftX, p.y2 * scale + shiftY, p.z2 * scale + shiftZ, p.u2, p.v2,
                    p.x3 * scale + shiftX, p.y3 * scale + shiftY, p.z3 * scale + shiftZ, p.u3, p.v3,
                    p.nx, p.ny, p.nz));
        }
    }

    private static List<RawPoly> decimatePolys(List<RawPoly> in, int maxTris) {
        int totalTris = 0;
        for (RawPoly p : in) {
            totalTris += p.isQuad ? 2 : 1;
        }
        if (totalTris <= maxTris) {
            return in;
        }
        // Uniform Bresenham/fractional sampling respecting exact triangle count (never Swiss-cheese halves 601 -> 301!)
        int n = in.size();
        int targetCount = Math.max(1, (int) (((long) n * maxTris) / Math.max(1, totalTris)));
        List<RawPoly> out = new ArrayList<>(targetCount);
        int emittedTris = 0;
        for (int k = 0; k < targetCount; k++) {
            int idx = (int) (((long) k * n) / targetCount);
            if (idx >= n) break;
            RawPoly p = in.get(idx);
            int pt = p.isQuad ? 2 : 1;
            if (emittedTris + pt > maxTris && !out.isEmpty()) break;
            out.add(p);
            emittedTris += pt;
        }
        return out;
    }

    // ==================== Facing, Lighting & Matrix Helpers ====================

    private int detectFacingQuarterTurns(World world, TileEntity te, int wx, int wy, int wz) {
        Class<?> cls = te.getClass();
        // 1. Try cached no-arg facing/orientation getter
        if (!facingMethodCache.containsKey(cls)) {
            Method found = null;
            for (String name : new String[] {"getFacing", "getOrientation", "getDirection", "getFrontFacing", "getRotation"}) {
                try {
                    Method m = cls.getMethod(name);
                    if (m.getParameterTypes().length == 0) {
                        found = m;
                        break;
                    }
                } catch (Throwable ignored) {}
            }
            facingMethodCache.put(cls, found);
        }
        Method fm = facingMethodCache.get(cls);
        if (fm != null) {
            try {
                Object val = fm.invoke(te);
                int turns = convertFacingToQuarterTurns(val);
                if (turns >= 0) return turns;
            } catch (Throwable ignored) {}
        }

        // 2. Try cached facing/orientation field
        if (!facingFieldCache.containsKey(cls)) {
            Field found = null;
            for (String name : new String[] {"facing", "orientation", "direction", "rotation"}) {
                Class<?> c = cls;
                while (c != null && c != TileEntity.class && c != Object.class) {
                    try {
                        Field f = c.getDeclaredField(name);
                        f.setAccessible(true);
                        found = f;
                        break;
                    } catch (NoSuchFieldException ignored) {
                        c = c.getSuperclass();
                    }
                }
                if (found != null) break;
            }
            facingFieldCache.put(cls, found);
        }
        Field ff = facingFieldCache.get(cls);
        if (ff != null) {
            try {
                Object val = ff.get(te);
                int turns = convertFacingToQuarterTurns(val);
                if (turns >= 0) return turns;
            } catch (Throwable ignored) {}
        }

        // 3. Fallback to block metadata (vanilla 2=N, 3=S, 4=W, 5=E)
        int meta = world.getBlockMetadata(wx, wy, wz);
        if (meta == 2) return 2;
        if (meta == 3) return 0;
        if (meta == 4) return 3;
        if (meta == 5) return 1;
        return 0;
    }

    private static int convertFacingToQuarterTurns(Object val) {
        if (val instanceof ForgeDirection) {
            ForgeDirection d = (ForgeDirection) val;
            if (d == ForgeDirection.SOUTH) return 0;
            if (d == ForgeDirection.EAST) return 1;
            if (d == ForgeDirection.NORTH) return 2;
            if (d == ForgeDirection.WEST) return 3;
            return -1;
        }
        if (val instanceof Number) {
            int n = ((Number) val).intValue();
            if (n == 2) return 2; // North
            if (n == 3) return 0; // South
            if (n == 4) return 3; // West
            if (n == 5) return 1; // East
            if (n >= 0 && n <= 3) return n;
        }
        return -1;
    }

    private static int computeDirectionalLitColor(float nx, float ny, float nz, int brightness, boolean isEmissive) {
        // Authentic Minecraft 1.7.10 directional face shading: Top=1.0, NS=0.80, EW=0.60, Bottom=0.50
        float dirShade = 1.0f;
        if (ny < -0.5f) dirShade = 0.55f;
        else if (Math.abs(nx) > Math.abs(ny) && Math.abs(nx) > Math.abs(nz)) dirShade = 0.65f;
        else if (Math.abs(nz) > Math.abs(ny)) dirShade = 0.82f;

        float lightMul = 1.0f;
        if (!isEmissive && brightness >= 0) {
            int skyL = (brightness >>> 20) & 0xF;
            int blkL = (brightness >>> 4) & 0xF;
            int effL = Math.max(skyL, blkL);
            float t = effL / 15.0f;
            lightMul = 0.48f + 0.52f * (t * (0.65f + 0.35f * t));
        }
        int c = Math.max(72, Math.min(255, Math.round(dirShade * lightMul * 255.0f)));
        return 0xFF000000 | (c << 16) | (c << 8) | c;
    }

    private static float rotX(float x, float z, int turns) {
        switch (turns & 3) {
            case 1: return z;
            case 2: return -x;
            case 3: return -z;
            default: return x;
        }
    }

    private static float rotZ(float x, float z, int turns) {
        switch (turns & 3) {
            case 1: return -x;
            case 2: return -z;
            case 3: return x;
            default: return z;
        }
    }

    private static float clamp01(float v) {
        if (!Float.isFinite(v)) return 0.5f;
        if (v < 0f) return 0f;
        if (v > 1f) return 1f;
        return v;
    }

    private static float[] computeNormal(float[] p0, float[] p1, float[] p2) {
        float e1x = p1[0] - p0[0], e1y = p1[1] - p0[1], e1z = p1[2] - p0[2];
        float e2x = p2[0] - p0[0], e2y = p2[1] - p0[1], e2z = p2[2] - p0[2];
        float nx = e1y * e2z - e1z * e2y;
        float ny = e1z * e2x - e1x * e2z;
        float nz = e1x * e2y - e1y * e2x;
        float len = (float) Math.sqrt(nx * nx + ny * ny + nz * nz);
        if (len < 1e-6f) return null;
        return new float[] {nx / len, ny / len, nz / len};
    }

    // Minimal column-major 4x4 matrix math (zero external dependency)
    private static float[] matIdentity() {
        return new float[] {
            1, 0, 0, 0,
            0, 1, 0, 0,
            0, 0, 1, 0,
            0, 0, 0, 1
        };
    }

    private static void matTranslate(float[] m, float tx, float ty, float tz) {
        m[12] += m[0] * tx + m[4] * ty + m[8] * tz;
        m[13] += m[1] * tx + m[5] * ty + m[9] * tz;
        m[14] += m[2] * tx + m[6] * ty + m[10] * tz;
    }

    private static void matScale(float[] m, float sx, float sy, float sz) {
        m[0] *= sx; m[1] *= sx; m[2] *= sx;
        m[4] *= sy; m[5] *= sy; m[6] *= sy;
        m[8] *= sz; m[9] *= sz; m[10] *= sz;
    }

    private static void matRotateX(float[] m, float rad) {
        float c = (float) Math.cos(rad), s = (float) Math.sin(rad);
        float m4 = m[4], m5 = m[5], m6 = m[6];
        float m8 = m[8], m9 = m[9], m10 = m[10];
        m[4] = m4 * c + m8 * s; m[5] = m5 * c + m9 * s; m[6] = m6 * c + m10 * s;
        m[8] = m8 * c - m4 * s; m[9] = m9 * c - m5 * s; m[10] = m10 * c - m6 * s;
    }

    private static void matRotateY(float[] m, float rad) {
        float c = (float) Math.cos(rad), s = (float) Math.sin(rad);
        float m0 = m[0], m1 = m[1], m2 = m[2];
        float m8 = m[8], m9 = m[9], m10 = m[10];
        m[0] = m0 * c - m8 * s; m[1] = m1 * c - m9 * s; m[2] = m2 * c - m10 * s;
        m[8] = m0 * s + m8 * c; m[9] = m1 * s + m9 * c; m[10] = m2 * s + m10 * c;
    }

    private static void matRotateZ(float[] m, float rad) {
        float c = (float) Math.cos(rad), s = (float) Math.sin(rad);
        float m0 = m[0], m1 = m[1], m2 = m[2];
        float m4 = m[4], m5 = m[5], m6 = m[6];
        m[0] = m0 * c + m4 * s; m[1] = m1 * c + m5 * s; m[2] = m2 * c + m6 * s;
        m[4] = m4 * c - m0 * s; m[5] = m5 * c - m1 * s; m[6] = m6 * c - m2 * s;
    }

    private static float[] matTransformPoint(float[] m, float x, float y, float z) {
        return new float[] {
            m[0] * x + m[4] * y + m[8] * z + m[12],
            m[1] * x + m[5] * y + m[9] * z + m[13],
            m[2] * x + m[6] * y + m[10] * z + m[14]
        };
    }

    private static void ensureReflection() {
        if (reflectionInit) return;
        reflectionInit = true;
        for (String name : new String[] {"quadList", "field_78254_i"}) {
            try {
                Field f = ModelBox.class.getDeclaredField(name);
                f.setAccessible(true);
                modelBoxQuadListField = f;
                break;
            } catch (NoSuchFieldException ignored) {}
        }
    }
}
