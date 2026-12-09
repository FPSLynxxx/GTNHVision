package com.picode.gtnhvision.engine;

import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import net.minecraft.inventory.IInventory;
import net.minecraft.item.ItemStack;
import net.minecraft.nbt.NBTTagCompound;
import net.minecraft.util.StatCollector;
import net.minecraftforge.common.util.ForgeDirection;
import net.minecraftforge.fluids.Fluid;
import net.minecraftforge.fluids.FluidStack;

/**
 * Wave 3 zero-dependency reflection adapters for deep GTNH 2.9.0 mod telemetry.
 * Shared across {@code ClientCaptureEngine} and headless {@code ServerCaptureEngine} with
 * zero client-only imports and 100% thread-safe cached reflection lookups.
 *
 * <p>Supported mod families:
 * <ol>
 *   <li>AE2 ME Storage Monitors &amp; Level Emitters ({@code TileStorageMonitor}, {@code PartStorageMonitor},
 *       {@code PartLevelEmitter} standalone or inside {@code IPartHost} / {@code TileCableBus})</li>
 *   <li>CropsNH &amp; IC2 Crops ({@code TileEntityCropSticks}, {@code TileEntityCrop}, {@code ICropStickTile})</li>
 *   <li>IC2 Nuclear Control Info Panels ({@code TileEntityInfoPanel}, {@code TileEntityAdvancedInfoPanel})</li>
 *   <li>Thaumcraft Warded Jars &amp; Void Jars ({@code TileJarFillable}, {@code TileJarFillableVoid})</li>
 *   <li>Botania Mana Pools ({@code TilePool})</li>
 * </ol>
 */
public final class ModMetricAdapters {

    public static final String KIND_AE2_MONITOR = "ae2_monitor";
    public static final String KIND_AE2_EMITTER = "ae2_emitter";
    public static final String KIND_CROPSNH = "cropsnh";
    public static final String KIND_NUCLEAR_CONTROL = "nuclear_control";
    public static final String KIND_THAUMCRAFT_JAR = "thaumcraft_jar";
    public static final String KIND_BOTANIA_MANA = "botania_mana";

    private static final Object MISSING_MEMBER = new Object();
    private static final Map<String, Object> METHOD_CACHE = new ConcurrentHashMap<>();
    private static final Map<String, Object> FIELD_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Boolean> CROP_IFACE_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Object> PART_HOST_DIR_METHOD_CACHE = new ConcurrentHashMap<>();
    private static final Map<Class<?>, Object> PART_HOST_INT_METHOD_CACHE = new ConcurrentHashMap<>();

    private ModMetricAdapters() {}

    public static final class AdaptedMetrics {
        public final String modKind;
        public final String displayNameOverride;
        public final String status;
        public final String statusColor;
        public final float progress;
        public final String progressText;
        public final String extraLabel;
        public final double customStoredNum;
        public final double customCapacityNum;

        public final boolean hasItem;
        public final String itemName;
        public final long itemCount;
        public final long itemCapacity;

        public final boolean hasFluid;
        public final String fluidName;
        public final long fluidStored;
        public final long fluidCapacity;
        public final double fluidPercent;

        public final List<String> inspectLines;

        AdaptedMetrics(
                String modKind,
                String displayNameOverride,
                String status,
                String statusColor,
                float progress,
                String progressText,
                String extraLabel,
                double customStoredNum,
                double customCapacityNum,
                boolean hasItem,
                String itemName,
                long itemCount,
                long itemCapacity,
                boolean hasFluid,
                String fluidName,
                long fluidStored,
                long fluidCapacity,
                double fluidPercent,
                List<String> inspectLines) {
            this.modKind = modKind;
            this.displayNameOverride = displayNameOverride;
            this.status = status != null ? status : "Idle";
            this.statusColor = statusColor != null ? statusColor : "cyan";
            this.progress = Float.isFinite(progress) ? Math.max(0f, Math.min(1f, progress)) : 0f;
            this.progressText = progressText != null ? progressText : "";
            this.extraLabel = extraLabel != null ? extraLabel : "";
            this.customStoredNum = Double.isFinite(customStoredNum) ? customStoredNum : -1.0;
            this.customCapacityNum = Double.isFinite(customCapacityNum) ? customCapacityNum : -1.0;
            this.hasItem = hasItem;
            this.itemName = itemName != null ? itemName : "";
            this.itemCount = itemCount;
            this.itemCapacity = itemCapacity;
            this.hasFluid = hasFluid;
            this.fluidName = fluidName != null ? fluidName : "";
            this.fluidStored = fluidStored;
            this.fluidCapacity = fluidCapacity;
            this.fluidPercent = Double.isFinite(fluidPercent) ? fluidPercent : -1.0;
            this.inspectLines = inspectLines != null
                    ? Collections.unmodifiableList(inspectLines)
                    : Collections.emptyList();
        }
    }

    public static AdaptedMetrics extract(Object te) {
        return extract(te, 0);
    }

    public static AdaptedMetrics extract(Object te, int blockMeta) {
        if (te == null) {
            return null;
        }
        Class<?> cls = te.getClass();
        String clsName = cls.getName();
        String simpleName = cls.getSimpleName();

        try {
            // 1. Thaumcraft Warded Jars & Void Jars
            if (clsName.contains("TileJarFillable") || simpleName.contains("TileJarFillable")) {
                return extractThaumcraftJar(te, clsName);
            }

            // 2. Botania Mana Pools
            if (simpleName.equals("TilePool")
                    || simpleName.contains("TileManaPool")
                    || clsName.endsWith(".TilePool")
                    || (clsName.contains("botania") && simpleName.contains("Pool"))) {
                return extractBotaniaPool(te, blockMeta);
            }

            // 3. CropsNH & IC2 Crops
            if (clsName.contains("cropsnh")
                    || simpleName.contains("TileEntityCrop")
                    || simpleName.contains("CropStick")
                    || implementsCropInterface(cls)) {
                return extractCropsNh(te);
            }

            // 4. IC2 Nuclear Control Info Panels
            if (simpleName.contains("TileEntityInfoPanel")
                    || simpleName.contains("TileEntityAdvancedInfoPanel")
                    || (clsName.contains("nuclearcontrol") && simpleName.contains("InfoPanel"))) {
                return extractNuclearControlPanel(te);
            }

            // 5. Direct AE2 Storage Monitor / Level Emitter or AE2 IPartHost Cable Bus
            if (isAe2MonitorClass(cls, simpleName)) {
                return extractAe2MonitorPart(te);
            }
            if (isAe2EmitterClass(cls, simpleName)) {
                return extractAe2EmitterPart(te);
            }
            if (clsName.contains("TileCableBus")
                    || clsName.contains("appeng")
                    || clsName.contains("ae2")
                    || hasPartHostMethod(cls)) {
                AdaptedMetrics fromBus = extractAe2PartHost(te, cls);
                if (fromBus != null) {
                    return fromBus;
                }
            }
        } catch (Throwable ignored) {
            // Never crash tick or worker thread on exotic modded TileEntities
        }
        return null;
    }

    // ==================== 1. AE2 Storage Monitors & Level Emitters ====================

    private static boolean isAe2MonitorClass(Class<?> cls, String simple) {
        return simple.contains("StorageMonitor")
                || simple.contains("ConversionMonitor")
                || findNoArgMethod(cls, "getDisplayed") != null;
    }

    private static boolean isAe2EmitterClass(Class<?> cls, String simple) {
        return simple.contains("LevelEmitter")
                || findNoArgMethod(cls, "getReportingValue") != null;
    }

    private static boolean hasPartHostMethod(Class<?> cls) {
        return resolvePartHostDirMethod(cls) != null || resolvePartHostIntMethod(cls) != null;
    }

    private static Method resolvePartHostDirMethod(Class<?> cls) {
        Object cached = PART_HOST_DIR_METHOD_CACHE.get(cls);
        if (cached != null) {
            return cached == MISSING_MEMBER ? null : (Method) cached;
        }
        Method m = null;
        try {
            m = cls.getMethod("getPart", ForgeDirection.class);
            m.setAccessible(true);
        } catch (Throwable ignored) {}
        PART_HOST_DIR_METHOD_CACHE.put(cls, m != null ? m : MISSING_MEMBER);
        return m;
    }

    private static Method resolvePartHostIntMethod(Class<?> cls) {
        Object cached = PART_HOST_INT_METHOD_CACHE.get(cls);
        if (cached != null) {
            return cached == MISSING_MEMBER ? null : (Method) cached;
        }
        Method m = null;
        try {
            m = cls.getMethod("getPart", int.class);
            m.setAccessible(true);
        } catch (Throwable ignored) {}
        PART_HOST_INT_METHOD_CACHE.put(cls, m != null ? m : MISSING_MEMBER);
        return m;
    }

    private static AdaptedMetrics extractAe2PartHost(Object host, Class<?> hostCls) {
        List<Object> parts = new ArrayList<>(6);
        Method dirM = resolvePartHostDirMethod(hostCls);
        if (dirM != null) {
            for (ForgeDirection dir : ForgeDirection.VALID_DIRECTIONS) {
                try {
                    Object p = dirM.invoke(host, dir);
                    if (p != null) parts.add(p);
                } catch (Throwable ignored) {}
            }
        } else {
            Method intM = resolvePartHostIntMethod(hostCls);
            if (intM != null) {
                for (int side = 0; side < 6; side++) {
                    try {
                        Object p = intM.invoke(host, Integer.valueOf(side));
                        if (p != null) parts.add(p);
                    } catch (Throwable ignored) {}
                }
            }
        }
        if (parts.isEmpty()) {
            return null;
        }

        Object firstEmptyMonitor = null;
        Object firstEmitter = null;
        for (int i = 0; i < parts.size(); i++) {
            Object part = parts.get(i);
            Class<?> pCls = part.getClass();
            String pSimple = pCls.getSimpleName();
            if (isAe2MonitorClass(pCls, pSimple)) {
                Object displayed = invokeNoArg(part, "getDisplayed");
                if (displayed != null) {
                    return extractAe2MonitorPart(part);
                }
                if (firstEmptyMonitor == null) {
                    firstEmptyMonitor = part;
                }
            } else if (isAe2EmitterClass(pCls, pSimple) && firstEmitter == null) {
                firstEmitter = part;
            }
        }
        if (firstEmptyMonitor != null) {
            return extractAe2MonitorPart(firstEmptyMonitor);
        }
        if (firstEmitter != null) {
            return extractAe2EmitterPart(firstEmitter);
        }
        return null;
    }

    private static AdaptedMetrics extractAe2MonitorPart(Object monitor) {
        Object aeStack = invokeNoArg(monitor, "getDisplayed");
        boolean locked = invokeBoolean(monitor, "isLocked", readBooleanField(monitor, "isLocked", false));

        String resolvedName = "";
        long count = 0L;
        if (aeStack != null) {
            count = Math.max(0L, readLongStat(aeStack, "getStackSize", "stackSize", "amount"));
            resolvedName = resolveAeStackDisplayName(aeStack);
        }

        String status;
        String extra;
        if (aeStack == null) {
            status = locked ? "Empty (Locked)" : "Empty";
            extra = locked ? "Empty Monitor [Locked]" : "Empty Monitor";
        } else {
            status = locked ? (count + " (Locked)") : Long.toString(count);
            String labelName = resolvedName.isEmpty() ? "Stored" : resolvedName;
            extra = labelName + " · " + formatCompact(count) + (locked ? " [Locked]" : "");
        }

        List<String> lines = new ArrayList<>(2);
        lines.add("Monitor: " + extra);
        return new AdaptedMetrics(
                KIND_AE2_MONITOR,
                "ME Storage Monitor",
                status,
                (aeStack != null && count > 0L) ? "green" : "cyan",
                (aeStack != null && count > 0L) ? 1.0f : 0.0f,
                locked ? "Locked" : "Unlocked",
                extra,
                (double) count,
                -1.0,
                true,
                resolvedName,
                count,
                Math.max(1L, count),
                false,
                "",
                0L,
                0L,
                -1.0,
                lines);
    }

    private static String resolveAeStackDisplayName(Object aeStack) {
        if (aeStack == null) return "";
        Object itemStackObj = invokeNoArg(aeStack, "getItemStack");
        if (itemStackObj instanceof ItemStack) {
            ItemStack is = (ItemStack) itemStackObj;
            if (is.getItem() != null) {
                try {
                    String dn = is.getDisplayName();
                    if (dn != null && !dn.isEmpty()) return dn;
                } catch (Throwable ignored) {}
            }
        } else if (itemStackObj != null) {
            String dn = invokeString(itemStackObj, "getDisplayName");
            if (!dn.isEmpty()) return dn;
        }

        Object fluidStackObj = invokeNoArg(aeStack, "getFluidStack");
        if (fluidStackObj instanceof FluidStack) {
            try {
                String fn = ((FluidStack) fluidStackObj).getLocalizedName();
                if (fn != null && !fn.isEmpty()) return fn;
            } catch (Throwable ignored) {}
        } else if (fluidStackObj != null) {
            String fn = invokeString(fluidStackObj, "getLocalizedName");
            if (fn.isEmpty()) fn = invokeString(fluidStackObj, "getDisplayName");
            if (!fn.isEmpty()) return fn;
        }

        Object fluidObj = invokeNoArg(aeStack, "getFluid");
        if (fluidObj instanceof Fluid) {
            try {
                String fn = ((Fluid) fluidObj).getLocalizedName();
                if (fn != null && !fn.isEmpty()) return fn;
            } catch (Throwable ignored) {}
        } else if (fluidObj != null) {
            String fn = invokeString(fluidObj, "getLocalizedName");
            if (fn.isEmpty()) fn = invokeString(fluidObj, "getName");
            if (!fn.isEmpty()) return fn;
        }

        String direct = invokeString(aeStack, "getDisplayName");
        if (direct.isEmpty()) direct = invokeString(aeStack, "getLocalizedName");
        if (direct.isEmpty()) direct = invokeString(aeStack, "getItemName");
        if (direct.isEmpty()) direct = readStringField(aeStack, "displayName", "name");
        return direct;
    }

    private static AdaptedMetrics extractAe2EmitterPart(Object emitter) {
        long threshold = readLongStat(emitter, "getReportingValue", "reportingValue", "threshold");
        if (threshold < 0L) {
            threshold = 0L;
        }
        boolean emitting = readEmitterActiveState(emitter);

        String status = emitting ? ("Emitting (" + formatCompact(threshold) + ")") : ("Idle (" + formatCompact(threshold) + ")");
        String progressText = emitting ? "Redstone ON" : "Redstone OFF";
        String extra = (emitting ? "ON" : "OFF") + " @ " + formatCompact(threshold);
        List<String> lines = new ArrayList<>(2);
        lines.add("Level Emitter: " + extra);

        return new AdaptedMetrics(
                KIND_AE2_EMITTER,
                "ME Level Emitter",
                status,
                emitting ? "green" : "cyan",
                emitting ? 1.0f : 0.0f,
                progressText,
                extra,
                (double) threshold,
                -1.0,
                false,
                "",
                -1L,
                -1L,
                false,
                "",
                0L,
                0L,
                -1.0,
                lines);
    }

    private static boolean readEmitterActiveState(Object emitter) {
        Object strong = invokeNoArg(emitter, "isProvidingStrongPower");
        if (strong instanceof Boolean) {
            return ((Boolean) strong).booleanValue();
        }
        if (strong instanceof Number) {
            return ((Number) strong).intValue() > 0;
        }
        Object weak = invokeNoArg(emitter, "isProvidingWeakPower");
        if (weak instanceof Boolean) {
            return ((Boolean) weak).booleanValue();
        }
        if (weak instanceof Number) {
            return ((Number) weak).intValue() > 0;
        }
        Boolean onMethod = invokeOptionalBoolean(emitter, "isLevelEmitterOn");
        if (onMethod != null) return onMethod.booleanValue();
        onMethod = invokeOptionalBoolean(emitter, "isActive");
        if (onMethod != null) return onMethod.booleanValue();
        return readBooleanField(emitter, "prevState", readBooleanField(emitter, "active", false));
    }

    // ==================== 2. CropsNH & IC2 Crops ====================

    private static boolean implementsCropInterface(Class<?> cls) {
        Boolean cached = CROP_IFACE_CACHE.get(cls);
        if (cached != null) return cached.booleanValue();
        boolean found = false;
        Class<?> cur = cls;
        while (cur != null && cur != Object.class && !found) {
            for (Class<?> iface : cur.getInterfaces()) {
                String in = iface.getName();
                if (in.contains("ICropStickTile") || in.contains("ICropTile")) {
                    found = true;
                    break;
                }
            }
            cur = cur.getSuperclass();
        }
        CROP_IFACE_CACHE.put(cls, Boolean.valueOf(found));
        return found;
    }

    private static AdaptedMetrics extractCropsNh(Object te) {
        boolean isCross = invokeBoolean(te, "isCrossCrop", readBooleanField(te, "crossCrop", false));
        boolean hasWeed = invokeBoolean(te, "hasWeed", readBooleanField(te, "hasWeed", false));
        boolean isSick = invokeBoolean(te, "isSick", readBooleanField(te, "isSick", false));

        Object seedObj = invokeNoArg(te, "getSeed");
        Object cropCard = (seedObj != null) ? invokeNoArg(seedObj, "getCrop") : invokeNoArg(te, "getCrop");
        boolean hasCrop = invokeBoolean(te, "hasCrop", cropCard != null || seedObj != null);

        String cropName = resolveCropDisplayName(te, seedObj, cropCard);
        if ("weed".equalsIgnoreCase(cropName)
                || (cropCard != null && invokeBoolean(cropCard, "isWeed", false))) {
            hasWeed = true;
        }

        Object statsObj = (seedObj != null) ? invokeNoArg(seedObj, "getStats") : null;
        int growthStat = readIntWithFallbacks(statsObj, seedObj, te, "getGrowth", "growth", "statGrowth");
        int gainStat = readIntWithFallbacks(statsObj, seedObj, te, "getGain", "gain", "statGain");
        int resistStat = readIntWithFallbacks(statsObj, seedObj, te, "getResistance", "resistance", "statResistance");

        int water = readIntStat(te, "getWaterStorage", "waterStorage", "hydrationStorage");
        int fert = readIntStat(te, "getFertilizerStorage", "fertilizerStorage", "nutrientStorage");
        int weedEx = readIntStat(te, "getWeedExStorage", "weedExStorage", "nutrientStorage");

        float growthRatio = computeCropGrowthRatio(te, cropCard, hasCrop);
        double growthPct = Math.max(0.0, Math.min(100.0, growthRatio * 100.0));

        String status;
        String statusColor;
        if (hasWeed) {
            status = "Weed!";
            statusColor = "red";
        } else if (isSick) {
            status = "Sick!";
            statusColor = "red";
        } else if (!hasCrop) {
            status = isCross ? "Cross-Crop" : "Empty Sticks";
            statusColor = "cyan";
        } else if (growthRatio >= 0.999f) {
            status = "Mature";
            statusColor = "green";
        } else {
            status = "Growing";
            statusColor = "cyan";
        }

        StringBuilder extra = new StringBuilder(64);
        if (!cropName.isEmpty()) {
            extra.append(cropName);
        } else {
            extra.append(isCross ? "Cross-Crop Sticks" : "Crop Sticks");
        }
        String statsText = "";
        if (hasCrop && (growthStat >= 0 || gainStat >= 0 || resistStat >= 0)) {
            statsText = String.format(
                    Locale.US,
                    "G:%d Ga:%d Re:%d",
                    Math.max(0, growthStat),
                    Math.max(0, gainStat),
                    Math.max(0, resistStat));
            extra.append(" · ").append(statsText);
        }
        if (water >= 0 || fert >= 0) {
            extra.append(" · W:").append(Math.max(0, water)).append(" F:").append(Math.max(0, fert));
        }
        if (hasWeed) extra.append(" [WEED]");
        if (isSick) extra.append(" [SICK]");

        String progressText = hasCrop
                ? String.format(Locale.US, "%d%%", Math.round(growthPct))
                : (isCross ? "Cross-Crop" : "Empty");

        List<String> lines = new ArrayList<>(3);
        if (!statsText.isEmpty()) {
            lines.add("Stats: " + statsText + " (" + progressText + ")");
        }
        if (water >= 0 || fert >= 0 || weedEx >= 0) {
            lines.add(String.format(
                    Locale.US,
                    "Soil: Water %d · Fert %d · Weed-Ex %d",
                    Math.max(0, water), Math.max(0, fert), Math.max(0, weedEx)));
        }
        if (hasWeed || isSick) {
            lines.add("Alert: " + (hasWeed ? "Weed Infestation" : "Sick Crop"));
        }

        String displayOverride = !cropName.isEmpty() ? cropName : (isCross ? "Cross-Crop Sticks" : null);
        return new AdaptedMetrics(
                KIND_CROPSNH,
                displayOverride,
                status,
                statusColor,
                growthRatio,
                progressText,
                extra.toString(),
                growthPct,
                100.0,
                false,
                "",
                -1L,
                -1L,
                false,
                "",
                0L,
                0L,
                -1.0,
                lines);
    }

    private static float computeCropGrowthRatio(Object te, Object cropCard, boolean hasCrop) {
        if (!hasCrop) return 0.0f;
        Object pctObj = invokeNoArg(te, "getGrowthPercent");
        if (pctObj instanceof Number) {
            double v = ((Number) pctObj).doubleValue();
            if (Double.isFinite(v)) {
                return (float) Math.max(0.0, Math.min(1.0, v > 1.0001 ? (v / 100.0) : v));
            }
        }
        int gp = readIntStat(te, "getGrowthProgress", "growthProgress", "progress");
        int gd = (cropCard != null) ? readIntStat(cropCard, "getGrowthDuration", "growthDuration", "maxGrowth") : -1;
        if (gd <= 0) {
            gd = readIntStat(te, "getGrowthDuration", "growthDuration", "maxGrowthProgress");
        }
        if (gp >= 0 && gd > 0) {
            return Math.max(0.0f, Math.min(1.0f, (float) gp / (float) gd));
        }

        int sz = readIntStat(te, "getSize", "size", "currentSize");
        int maxSz = (cropCard != null) ? readIntStat(cropCard, "maxSize", "maxSize", "getMaxSize") : -1;
        if (maxSz <= 0 && cropCard != null) {
            maxSz = readIntStat(cropCard, "getMaxSize", "maxSize", "maxStage");
        }
        if (maxSz <= 0) {
            maxSz = readIntStat(te, "getMaxSize", "maxSize", "maxStage");
        }
        if (sz >= 1 && maxSz > 1) {
            return Math.max(0.0f, Math.min(1.0f, (float) (sz - 1) / (float) (maxSz - 1)));
        }
        if (gp >= 0 && gp <= 100) {
            return gp / 100.0f;
        }
        return 0.0f;
    }

    private static String resolveCropDisplayName(Object te, Object seedObj, Object cropCard) {
        if (cropCard != null) {
            String dn = invokeString(cropCard, "getDisplayName");
            if (!dn.isEmpty()) return dn;
            String unloc = invokeString(cropCard, "getUnlocalizedName");
            if (!unloc.isEmpty()) {
                try {
                    String tr = StatCollector.translateToLocal(unloc);
                    if (tr != null && !tr.isEmpty() && !tr.equals(unloc)) {
                        return tr;
                    }
                } catch (Throwable ignored) {}
                int dot = unloc.lastIndexOf('.');
                int colon = unloc.lastIndexOf(':');
                int cut = Math.max(dot, colon);
                String tail = cut >= 0 ? unloc.substring(cut + 1) : unloc;
                if (!tail.isEmpty()) return capitalizeWords(tail);
            }
            String nm = invokeString(cropCard, "getName");
            if (nm.isEmpty()) nm = invokeString(cropCard, "getId");
            if (!nm.isEmpty()) return capitalizeWords(nm);
        }
        if (seedObj != null) {
            String sdn = invokeString(seedObj, "getDisplayName");
            if (!sdn.isEmpty()) return sdn;
            Object st = invokeNoArg(seedObj, "getStack");
            if (st instanceof ItemStack && ((ItemStack) st).getItem() != null) {
                try {
                    return ((ItemStack) st).getDisplayName();
                } catch (Throwable ignored) {}
            }
        }
        String direct = invokeString(te, "getCropName");
        if (direct.isEmpty()) direct = readStringField(te, "cropName", "seedName");
        return direct;
    }

    // ==================== 3. IC2 Nuclear Control Info Panels ====================

    private static AdaptedMetrics extractNuclearControlPanel(Object te) {
        String cardTitle = invokeString(te, "getCardTitle");
        if (cardTitle.isEmpty()) cardTitle = invokeString(te, "getTitle");
        if (cardTitle.isEmpty()) cardTitle = readStringField(te, "cardTitle", "title");

        int heat = readIntStat(te, "getHeat", "heat", "reactorHeat");
        int maxHeat = readIntStat(te, "getMaxHeat", "maxHeat", "maxReactorHeat");
        long energy = readLongStat(te, "getEnergy", "energy", "storedEnergy");
        long maxEnergy = readLongStat(te, "getMaxEnergy", "maxEnergy", "maxStorage");
        boolean powered = invokeBoolean(te, "getPowered", readBooleanField(te, "powered", true));

        List<String> panelStrings = new ArrayList<>(4);
        collectStringsFromObject(invokeNoArg(te, "getDisplayStrings"), panelStrings);
        if (panelStrings.isEmpty()) {
            collectStringsFromObject(invokeNoArg(te, "getPanelLines"), panelStrings);
        }
        String directText = invokeString(te, "getDisplayText");
        if (!directText.isEmpty() && panelStrings.isEmpty()) {
            panelStrings.add(directText);
        }

        // Probe installed IC2 Nuclear Control sensor card ItemStack + NBTTagCompound
        ItemStack cardStack = resolveNuclearControlCardStack(te);
        if (cardStack != null) {
            try {
                NBTTagCompound tag = cardStack.getTagCompound();
                if (tag != null) {
                    if (cardTitle.isEmpty() && tag.hasKey("title")) {
                        cardTitle = tag.getString("title");
                    }
                    if (heat < 0 && tag.hasKey("heat")) {
                        heat = tag.getInteger("heat");
                    }
                    if (maxHeat <= 0 && tag.hasKey("maxHeat")) {
                        maxHeat = tag.getInteger("maxHeat");
                    }
                    if (energy < 0L) {
                        if (tag.hasKey("energyL")) energy = tag.getLong("energyL");
                        else if (tag.hasKey("energy")) energy = tag.getLong("energy");
                    }
                    if (maxEnergy <= 0L) {
                        if (tag.hasKey("maxStorageL")) maxEnergy = tag.getLong("maxStorageL");
                        else if (tag.hasKey("maxStorage")) maxEnergy = tag.getLong("maxStorage");
                    }
                    if (panelStrings.isEmpty() && tag.hasKey("text")) {
                        String t = tag.getString("text");
                        if (t != null && !t.trim().isEmpty()) {
                            for (String line : t.split("\\r?\\n")) {
                                if (!line.trim().isEmpty()) panelStrings.add(line.trim());
                            }
                        }
                    }
                }
                if (cardTitle.isEmpty() && cardStack.getItem() != null) {
                    cardTitle = cardStack.getDisplayName();
                }
            } catch (Throwable ignored) {}
        }

        float progress;
        String progressText;
        double storedNum;
        double capNum;
        String status;
        String statusColor;

        if (maxHeat > 0) {
            int safeHeat = Math.max(0, heat);
            progress = Math.max(0f, Math.min(1f, (float) safeHeat / (float) maxHeat));
            progressText = safeHeat + " / " + maxHeat + " Heat";
            storedNum = (double) safeHeat;
            capNum = (double) maxHeat;
            status = progress >= 0.85f ? "HIGH HEAT" : (powered ? "Monitoring" : "Offline");
            statusColor = progress >= 0.85f ? "red" : (progress >= 0.50f ? "orange" : "green");
        } else if (maxEnergy > 0L) {
            long safeE = Math.max(0L, energy);
            progress = Math.max(0f, Math.min(1f, (float) safeE / (float) maxEnergy));
            progressText = formatCompact(safeE) + " / " + formatCompact(maxEnergy);
            storedNum = (double) safeE;
            capNum = (double) maxEnergy;
            status = powered ? "Monitoring" : "Offline";
            statusColor = "green";
        } else {
            progress = powered ? 1.0f : 0.0f;
            progressText = powered ? "Online" : "Offline";
            storedNum = (heat >= 0) ? (double) heat : 0.0;
            capNum = 100.0;
            status = powered ? "Online" : "Offline";
            statusColor = powered ? "green" : "cyan";
        }

        StringBuilder extra = new StringBuilder(64);
        if (!cardTitle.isEmpty()) {
            extra.append(cardTitle);
        }
        if (!panelStrings.isEmpty()) {
            if (extra.length() > 0) extra.append(" · ");
            extra.append(panelStrings.get(0));
            if (panelStrings.size() > 1) {
                extra.append(" | ").append(panelStrings.get(1));
            }
        } else if (maxHeat > 0 || maxEnergy > 0L) {
            if (extra.length() > 0) extra.append(" · ");
            extra.append(progressText);
        }
        if (extra.length() == 0) {
            extra.append("Info Panel (").append(progressText).append(')');
        }

        List<String> lines = new ArrayList<>(4);
        if (!cardTitle.isEmpty()) lines.add("Panel: " + cardTitle);
        if (maxHeat > 0) lines.add("Reactor Heat: " + progressText);
        for (int i = 0; i < Math.min(3, panelStrings.size()); i++) {
            lines.add(panelStrings.get(i));
        }

        return new AdaptedMetrics(
                KIND_NUCLEAR_CONTROL,
                !cardTitle.isEmpty() ? cardTitle : null,
                status,
                statusColor,
                progress,
                progressText,
                extra.toString(),
                storedNum,
                capNum,
                false,
                "",
                -1L,
                -1L,
                false,
                "",
                0L,
                0L,
                -1.0,
                lines);
    }

    private static ItemStack resolveNuclearControlCardStack(Object te) {
        Object cardsObj = invokeNoArg(te, "getCards");
        if (cardsObj instanceof List) {
            List<?> list = (List<?>) cardsObj;
            for (Object o : list) {
                if (o instanceof ItemStack && ((ItemStack) o).getItem() != null) {
                    return (ItemStack) o;
                }
            }
        } else if (cardsObj instanceof Object[]) {
            for (Object o : (Object[]) cardsObj) {
                if (o instanceof ItemStack && ((ItemStack) o).getItem() != null) {
                    return (ItemStack) o;
                }
            }
        }
        if (te instanceof IInventory) {
            try {
                IInventory inv = (IInventory) te;
                if (inv.getSizeInventory() > 0) {
                    ItemStack s0 = inv.getStackInSlot(0);
                    if (s0 != null && s0.getItem() != null) return s0;
                }
            } catch (Throwable ignored) {}
        }
        return null;
    }

    private static void collectStringsFromObject(Object src, List<String> out) {
        if (src == null) return;
        if (src instanceof String[]) {
            for (String s : (String[]) src) {
                if (s != null && !s.trim().isEmpty()) out.add(s.trim());
            }
        } else if (src instanceof Iterable) {
            for (Object o : (Iterable<?>) src) {
                if (o != null) {
                    String s = o.toString().trim();
                    if (!s.isEmpty()) out.add(s);
                }
            }
        }
    }

    // ==================== 4. Thaumcraft Warded Jars & Void Jars ====================

    private static AdaptedMetrics extractThaumcraftJar(Object te, String clsName) {
        boolean isVoid = clsName.contains("Void");
        Object aspectObj = readObjectFieldOrGetter(te, "aspect", "getAspect");
        if (aspectObj == null) {
            aspectObj = readObjectFieldOrGetter(te, "aspectFilter", "getAspectFilter");
        }
        String aspectName = resolveThaumcraftAspectName(aspectObj);

        int amount = Math.max(0, readIntStat(te, "getAmount", "amount", "essentiaAmount"));
        int maxAmount = readIntStat(te, "getMaxAmount", "maxAmount", "capacity");
        if (maxAmount <= 0) {
            maxAmount = 64;
        }
        if (amount > maxAmount) {
            maxAmount = amount;
        }

        String fluidName = aspectName.isEmpty() ? "Essentia" : (aspectName + " Essentia");
        double fluidPct = Math.max(0.0, Math.min(100.0, (amount * 100.0) / (double) maxAmount));
        float progress = Math.max(0.0f, Math.min(1.0f, (float) amount / (float) maxAmount));
        String progressText = amount + " / " + maxAmount + (isVoid ? " (Void)" : "");

        String status;
        if (amount <= 0) {
            status = aspectName.isEmpty() ? "Empty" : ("Empty (" + aspectName + ")");
        } else {
            status = amount + " / " + maxAmount + " " + (aspectName.isEmpty() ? "Essentia" : aspectName);
        }
        String extra = aspectName.isEmpty()
                ? ("Empty Jar · 0 / " + maxAmount + (isVoid ? " [Void]" : ""))
                : (fluidName + " · " + amount + " / " + maxAmount + (isVoid ? " [Void]" : ""));

        List<String> lines = new ArrayList<>(2);
        lines.add("Essentia: " + extra);

        return new AdaptedMetrics(
                KIND_THAUMCRAFT_JAR,
                null,
                status,
                amount > 0 ? "green" : "cyan",
                progress,
                progressText,
                extra,
                (double) amount,
                (double) maxAmount,
                false,
                "",
                -1L,
                -1L,
                true,
                fluidName,
                (long) amount,
                (long) maxAmount,
                fluidPct,
                lines);
    }

    private static String resolveThaumcraftAspectName(Object aspectObj) {
        if (aspectObj == null) return "";
        if (aspectObj instanceof String) {
            return capitalizeWords((String) aspectObj);
        }
        String name = invokeString(aspectObj, "getName");
        if (!name.isEmpty()) return capitalizeWords(name);
        String tag = invokeString(aspectObj, "getTag");
        if (!tag.isEmpty()) return capitalizeWords(tag);
        tag = readStringField(aspectObj, "tag", "name");
        return tag.isEmpty() ? "" : capitalizeWords(tag);
    }

    // ==================== 5. Botania Mana Pools ====================

    private static AdaptedMetrics extractBotaniaPool(Object te, int blockMeta) {
        int currentMana = Math.max(0, readIntStat(te, "getCurrentMana", "mana", "currentMana"));
        int manaCap = readIntStat(te, "getMaxMana", "manaCap", "maxMana");
        boolean diluted = (blockMeta == 2)
                || invokeBoolean(te, "isDiluted", readBooleanField(te, "diluted", false))
                || manaCap == 10_000;
        if (manaCap <= 0) {
            manaCap = diluted ? 10_000 : 1_000_000;
        }
        if (currentMana > manaCap) {
            manaCap = currentMana;
        }

        float progress = Math.max(0.0f, Math.min(1.0f, (float) currentMana / (float) manaCap));
        double pct = progress * 100.0;
        String curStr = formatCompact(currentMana);
        String capStr = formatCompact(manaCap);
        String progressText = String.format(Locale.US, "%.1f%% (%s / %s)", pct, curStr, capStr);
        String extra = String.format(
                Locale.US,
                "%sMana: %s / %s (%.1f%%)",
                diluted ? "Diluted " : "",
                curStr,
                capStr,
                pct);
        String status = currentMana <= 0 ? "Empty" : (curStr + " / " + capStr + " Mana");

        List<String> lines = new ArrayList<>(1);
        lines.add(extra);

        return new AdaptedMetrics(
                KIND_BOTANIA_MANA,
                diluted ? "Diluted Mana Pool" : null,
                status,
                currentMana > 0 ? "green" : "cyan",
                progress,
                progressText,
                extra,
                (double) currentMana,
                (double) manaCap,
                false,
                "",
                -1L,
                -1L,
                false,
                "",
                0L,
                0L,
                -1.0,
                lines);
    }

    // ==================== Cached Reflection & Formatting Helpers ====================

    private static Method findNoArgMethod(Class<?> cls, String methodName) {
        if (cls == null || methodName == null) return null;
        String key = cls.getName() + "#" + methodName;
        Object cached = METHOD_CACHE.get(key);
        if (cached != null) {
            return cached == MISSING_MEMBER ? null : (Method) cached;
        }
        Method found = null;
        try {
            found = cls.getMethod(methodName);
            found.setAccessible(true);
        } catch (Throwable ignored) {
            Class<?> cur = cls;
            while (cur != null && cur != Object.class) {
                try {
                    found = cur.getDeclaredMethod(methodName);
                    found.setAccessible(true);
                    break;
                } catch (Throwable ignored2) {
                    cur = cur.getSuperclass();
                }
            }
        }
        METHOD_CACHE.put(key, found != null ? found : MISSING_MEMBER);
        return found;
    }

    private static Field findField(Class<?> cls, String fieldName) {
        if (cls == null || fieldName == null) return null;
        String key = cls.getName() + "." + fieldName;
        Object cached = FIELD_CACHE.get(key);
        if (cached != null) {
            return cached == MISSING_MEMBER ? null : (Field) cached;
        }
        Field found = null;
        Class<?> cur = cls;
        while (cur != null && cur != Object.class) {
            try {
                found = cur.getDeclaredField(fieldName);
                found.setAccessible(true);
                break;
            } catch (Throwable ignored) {
                cur = cur.getSuperclass();
            }
        }
        FIELD_CACHE.put(key, found != null ? found : MISSING_MEMBER);
        return found;
    }

    private static Object invokeNoArg(Object target, String methodName) {
        if (target == null) return null;
        Method m = findNoArgMethod(target.getClass(), methodName);
        if (m == null) return null;
        try {
            return m.invoke(target);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static String invokeString(Object target, String methodName) {
        Object res = invokeNoArg(target, methodName);
        return (res instanceof String) ? ((String) res).trim() : "";
    }

    private static Boolean invokeOptionalBoolean(Object target, String methodName) {
        Object res = invokeNoArg(target, methodName);
        return (res instanceof Boolean) ? (Boolean) res : null;
    }

    private static boolean invokeBoolean(Object target, String methodName, boolean def) {
        Boolean b = invokeOptionalBoolean(target, methodName);
        return b != null ? b.booleanValue() : def;
    }

    private static boolean readBooleanField(Object target, String fieldName, boolean def) {
        if (target == null) return def;
        Field f = findField(target.getClass(), fieldName);
        if (f == null) return def;
        try {
            Object v = f.get(target);
            if (v instanceof Boolean) return ((Boolean) v).booleanValue();
        } catch (Throwable ignored) {}
        return def;
    }

    private static String readStringField(Object target, String f1, String f2) {
        if (target == null) return "";
        for (String fn : new String[] { f1, f2 }) {
            if (fn == null) continue;
            Field f = findField(target.getClass(), fn);
            if (f != null) {
                try {
                    Object v = f.get(target);
                    if (v instanceof String && !((String) v).trim().isEmpty()) {
                        return ((String) v).trim();
                    }
                } catch (Throwable ignored) {}
            }
        }
        return "";
    }

    private static Object readObjectFieldOrGetter(Object target, String fieldName, String getterName) {
        if (target == null) return null;
        Field f = findField(target.getClass(), fieldName);
        if (f != null) {
            try {
                Object v = f.get(target);
                if (v != null) return v;
            } catch (Throwable ignored) {}
        }
        return invokeNoArg(target, getterName);
    }

    private static int readIntStat(Object target, String getterName, String field1, String field2) {
        if (target == null) return -1;
        Object r = invokeNoArg(target, getterName);
        if (r instanceof Number) {
            return ((Number) r).intValue();
        }
        for (String fn : new String[] { field1, field2 }) {
            if (fn == null) continue;
            Field f = findField(target.getClass(), fn);
            if (f != null) {
                try {
                    Object v = f.get(target);
                    if (v instanceof Number) return ((Number) v).intValue();
                } catch (Throwable ignored) {}
            }
        }
        return -1;
    }

    private static int readIntWithFallbacks(
            Object primary, Object secondary, Object tertiary, String getter, String f1, String f2) {
        int v = readIntStat(primary, getter, f1, f2);
        if (v >= 0) return v;
        v = readIntStat(secondary, getter, f1, f2);
        if (v >= 0) return v;
        return readIntStat(tertiary, getter, f1, f2);
    }

    private static long readLongStat(Object target, String getterName, String field1, String field2) {
        if (target == null) return -1L;
        Object r = invokeNoArg(target, getterName);
        if (r instanceof Number) {
            return ((Number) r).longValue();
        }
        for (String fn : new String[] { field1, field2 }) {
            if (fn == null) continue;
            Field f = findField(target.getClass(), fn);
            if (f != null) {
                try {
                    Object v = f.get(target);
                    if (v instanceof Number) return ((Number) v).longValue();
                } catch (Throwable ignored) {}
            }
        }
        return -1L;
    }

    private static String capitalizeWords(String raw) {
        if (raw == null || raw.isEmpty()) return "";
        String cleaned = raw.replace('_', ' ').trim();
        if (cleaned.isEmpty()) return "";
        StringBuilder sb = new StringBuilder(cleaned.length());
        boolean capNext = true;
        for (int i = 0; i < cleaned.length(); i++) {
            char c = cleaned.charAt(i);
            if (Character.isWhitespace(c)) {
                sb.append(' ');
                capNext = true;
            } else if (capNext) {
                sb.append(Character.toUpperCase(c));
                capNext = false;
            } else {
                sb.append(c);
            }
        }
        return sb.toString();
    }

    static String formatCompact(long v) {
        long abs = Math.abs(v);
        if (abs >= 1_000_000_000L) return String.format(Locale.US, "%.2fG", v / 1_000_000_000.0);
        if (abs >= 1_000_000L) return String.format(Locale.US, "%.2fM", v / 1_000_000.0);
        if (abs >= 10_000L) return String.format(Locale.US, "%.1fk", v / 1_000.0);
        return Long.toString(v);
    }
}
