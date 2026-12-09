package com.picode.gtnhvision.engine;

import static org.junit.Assert.*;

import java.util.Arrays;
import java.util.List;
import net.minecraftforge.common.util.ForgeDirection;
import org.junit.Test;

/**
 * Unit tests for Wave 3 {@link ModMetricAdapters} using pure fake/mock POJOs matching
 * GTNH 2.9.0 reflection contracts (zero external mod JAR compile dependencies).
 */
public class ModMetricAdaptersTest {

    // ==================== 1. Fake AE2 Storage Monitor & Level Emitter on TileCableBus ====================

    public static final class FakeAeStack {
        private final String displayName;
        private final long stackSize;

        public FakeAeStack(String displayName, long stackSize) {
            this.displayName = displayName;
            this.stackSize = stackSize;
        }

        public long getStackSize() { return stackSize; }
        public String getDisplayName() { return displayName; }
    }

    public static final class PartStorageMonitor {
        private final FakeAeStack displayed;
        private final boolean locked;

        public PartStorageMonitor(FakeAeStack displayed, boolean locked) {
            this.displayed = displayed;
            this.locked = locked;
        }

        public Object getDisplayed() { return displayed; }
        public boolean isLocked() { return locked; }
    }

    public static final class PartLevelEmitter {
        private final long reportingValue;
        private final int strongPower;

        public PartLevelEmitter(long reportingValue, int strongPower) {
            this.reportingValue = reportingValue;
            this.strongPower = strongPower;
        }

        public long getReportingValue() { return reportingValue; }
        public int isProvidingStrongPower() { return strongPower; }
    }

    public static final class TileCableBus {
        private final Object[] sideParts = new Object[6];

        public void setPart(ForgeDirection dir, Object part) {
            sideParts[dir.ordinal()] = part;
        }

        public Object getPart(ForgeDirection dir) {
            return (dir != null && dir.ordinal() < 6) ? sideParts[dir.ordinal()] : null;
        }
    }

    @Test
    public void testAe2StorageMonitorAndLevelEmitterInsideCableBus() {
        TileCableBus monitorBus = new TileCableBus();
        monitorBus.setPart(ForgeDirection.NORTH, new PartStorageMonitor(new FakeAeStack("Quantumprocessor", 4096L), true));

        ModMetricAdapters.AdaptedMetrics mon = ModMetricAdapters.extract(monitorBus, 0);
        assertNotNull(mon);
        assertEquals(ModMetricAdapters.KIND_AE2_MONITOR, mon.modKind);
        assertTrue(mon.hasItem);
        assertEquals("Quantumprocessor", mon.itemName);
        assertEquals(4096L, mon.itemCount);
        assertEquals(4096.0, mon.customStoredNum, 1e-6);
        assertTrue(mon.extraLabel.contains("Quantumprocessor"));
        assertTrue(mon.extraLabel.contains("Locked"));

        TileCableBus emitterBus = new TileCableBus();
        emitterBus.setPart(ForgeDirection.UP, new PartLevelEmitter(250_000L, 15));

        ModMetricAdapters.AdaptedMetrics em = ModMetricAdapters.extract(emitterBus, 0);
        assertNotNull(em);
        assertEquals(ModMetricAdapters.KIND_AE2_EMITTER, em.modKind);
        assertEquals(1.0f, em.progress, 1e-6f);
        assertEquals("Redstone ON", em.progressText);
        assertEquals(250_000.0, em.customStoredNum, 1e-6);
        assertTrue(em.extraLabel.contains("ON"));

        // Inactive emitter (strongPower == 0)
        ModMetricAdapters.AdaptedMetrics emOff = ModMetricAdapters.extract(new PartLevelEmitter(500L, 0), 0);
        assertNotNull(emOff);
        assertEquals(ModMetricAdapters.KIND_AE2_EMITTER, emOff.modKind);
        assertEquals(0.0f, emOff.progress, 1e-6f);
        assertEquals("Redstone OFF", emOff.progressText);
    }

    // ==================== 2. Fake CropsNH TileEntityCropSticks ====================

    public interface ICropStickTile {}

    public static final class FakeCropCard {
        private final String displayName;
        private final int growthDuration;

        public FakeCropCard(String displayName, int growthDuration) {
            this.displayName = displayName;
            this.growthDuration = growthDuration;
        }

        public String getDisplayName() { return displayName; }
        public int getGrowthDuration() { return growthDuration; }
    }

    public static final class FakeSeedStats {
        private final int growth, gain, resistance;

        public FakeSeedStats(int growth, int gain, int resistance) {
            this.growth = growth;
            this.gain = gain;
            this.resistance = resistance;
        }

        public int getGrowth() { return growth; }
        public int getGain() { return gain; }
        public int getResistance() { return resistance; }
    }

    public static final class FakeSeedData {
        private final FakeCropCard crop;
        private final FakeSeedStats stats;

        public FakeSeedData(FakeCropCard crop, FakeSeedStats stats) {
            this.crop = crop;
            this.stats = stats;
        }

        public Object getCrop() { return crop; }
        public Object getStats() { return stats; }
    }

    public static final class TileEntityCropSticks implements ICropStickTile {
        private final boolean hasCrop;
        private final boolean crossCrop;
        private final boolean sick;
        private final boolean weed;
        private final int growthProgress;
        private final int waterStorage;
        private final int fertilizerStorage;
        private final int weedExStorage;
        private final FakeSeedData seed;

        public TileEntityCropSticks(
                boolean hasCrop, boolean crossCrop, boolean sick, boolean weed,
                int growthProgress, int waterStorage, int fertilizerStorage, int weedExStorage,
                FakeSeedData seed) {
            this.hasCrop = hasCrop;
            this.crossCrop = crossCrop;
            this.sick = sick;
            this.weed = weed;
            this.growthProgress = growthProgress;
            this.waterStorage = waterStorage;
            this.fertilizerStorage = fertilizerStorage;
            this.weedExStorage = weedExStorage;
            this.seed = seed;
        }

        public boolean hasCrop() { return hasCrop; }
        public boolean isCrossCrop() { return crossCrop; }
        public boolean isSick() { return sick; }
        public boolean hasWeed() { return weed; }
        public int getGrowthProgress() { return growthProgress; }
        public int getWaterStorage() { return waterStorage; }
        public int getFertilizerStorage() { return fertilizerStorage; }
        public int getWeedExStorage() { return weedExStorage; }
        public Object getSeed() { return seed; }
    }

    @Test
    public void testCropsNhGrowthStatsHydrationAndSickAlerts() {
        TileEntityCropSticks saltyRoot = new TileEntityCropSticks(
                true, false, false, false,
                900, 180, 120, 50,
                new FakeSeedData(new FakeCropCard("Salty Root", 1200), new FakeSeedStats(21, 31, 0)));

        ModMetricAdapters.AdaptedMetrics m = ModMetricAdapters.extract(saltyRoot, 0);
        assertNotNull(m);
        assertEquals(ModMetricAdapters.KIND_CROPSNH, m.modKind);
        assertEquals("Salty Root", m.displayNameOverride);
        assertEquals(0.75f, m.progress, 1e-4f);
        assertEquals("75%", m.progressText);
        assertEquals(75.0, m.customStoredNum, 1e-3);
        assertEquals(100.0, m.customCapacityNum, 1e-3);
        assertTrue(m.extraLabel.contains("G:21 Ga:31 Re:0"));
        assertTrue(m.extraLabel.contains("W:180 F:120"));
        assertEquals("Growing", m.status);

        // Sick / weed state flags red status
        TileEntityCropSticks sickCrop = new TileEntityCropSticks(
                true, false, true, false,
                300, 10, 0, 0,
                new FakeSeedData(new FakeCropCard("Glowing Coral", 1000), new FakeSeedStats(12, 15, 2)));
        ModMetricAdapters.AdaptedMetrics sm = ModMetricAdapters.extract(sickCrop, 0);
        assertNotNull(sm);
        assertEquals("Sick!", sm.status);
        assertEquals("red", sm.statusColor);
        assertTrue(sm.extraLabel.contains("[SICK]"));
    }

    // ==================== 3. Fake IC2 Nuclear Control Info Panel ====================

    public static final class TileEntityAdvancedInfoPanel {
        private final String cardTitle;
        private final int heat;
        private final int maxHeat;
        private final List<String> displayStrings;

        public TileEntityAdvancedInfoPanel(String cardTitle, int heat, int maxHeat, List<String> displayStrings) {
            this.cardTitle = cardTitle;
            this.heat = heat;
            this.maxHeat = maxHeat;
            this.displayStrings = displayStrings;
        }

        public String getCardTitle() { return cardTitle; }
        public int getHeat() { return heat; }
        public int getMaxHeat() { return maxHeat; }
        public List<String> getDisplayStrings() { return displayStrings; }
    }

    @Test
    public void testNuclearControlInfoPanelHeatAndHighHeatThreshold() {
        TileEntityAdvancedInfoPanel normal = new TileEntityAdvancedInfoPanel(
                "Thorium Reactor #1", 4200, 10000, Arrays.asList("EU/t: 2,048", "Temp: 42%"));
        ModMetricAdapters.AdaptedMetrics m = ModMetricAdapters.extract(normal, 0);
        assertNotNull(m);
        assertEquals(ModMetricAdapters.KIND_NUCLEAR_CONTROL, m.modKind);
        assertEquals(0.42f, m.progress, 1e-4f);
        assertEquals(4200.0, m.customStoredNum, 1e-3);
        assertEquals(10000.0, m.customCapacityNum, 1e-3);
        assertTrue(m.extraLabel.contains("Thorium Reactor #1"));
        assertTrue(m.extraLabel.contains("EU/t: 2,048"));

        TileEntityAdvancedInfoPanel critical = new TileEntityAdvancedInfoPanel(
                "MOX Core #2", 9100, 10000, Arrays.asList("CRITICAL HEAT"));
        ModMetricAdapters.AdaptedMetrics cm = ModMetricAdapters.extract(critical, 0);
        assertNotNull(cm);
        assertEquals("HIGH HEAT", cm.status);
        assertEquals("red", cm.statusColor);
        assertEquals(0.91f, cm.progress, 1e-4f);
    }

    // ==================== 4. Fake Thaumcraft Warded Jar & Void Jar ====================

    public static final class FakeAspect {
        private final String tag;
        public FakeAspect(String tag) { this.tag = tag; }
        public String getTag() { return tag; }
    }

    public static class TileJarFillable {
        public FakeAspect aspect;
        public int amount;
        public int maxAmount = 64;

        public TileJarFillable(String aspectTag, int amount) {
            this.aspect = aspectTag != null ? new FakeAspect(aspectTag) : null;
            this.amount = amount;
        }
    }

    public static final class TileJarFillableVoid extends TileJarFillable {
        public TileJarFillableVoid(String aspectTag, int amount) {
            super(aspectTag, amount);
        }
    }

    @Test
    public void testThaumcraftWardedAndVoidJars() {
        TileJarFillable ignisJar = new TileJarFillable("ignis", 48);
        ModMetricAdapters.AdaptedMetrics m = ModMetricAdapters.extract(ignisJar, 0);
        assertNotNull(m);
        assertEquals(ModMetricAdapters.KIND_THAUMCRAFT_JAR, m.modKind);
        assertTrue(m.hasFluid);
        assertEquals("Ignis Essentia", m.fluidName);
        assertEquals(48L, m.fluidStored);
        assertEquals(64L, m.fluidCapacity);
        assertEquals(75.0, m.fluidPercent, 1e-4);
        assertEquals(0.75f, m.progress, 1e-4f);
        assertEquals(48.0, m.customStoredNum, 1e-4);
        assertEquals(64.0, m.customCapacityNum, 1e-4);

        TileJarFillableVoid voidJar = new TileJarFillableVoid("praecantatio", 64);
        ModMetricAdapters.AdaptedMetrics vm = ModMetricAdapters.extract(voidJar, 0);
        assertNotNull(vm);
        assertEquals("Praecantatio Essentia", vm.fluidName);
        assertTrue(vm.extraLabel.contains("[Void]"));
        assertEquals(1.0f, vm.progress, 1e-4f);
    }

    // ==================== 5. Fake Botania Mana Pool ====================

    public static final class TilePool {
        private final int currentMana;
        public int manaCap;

        public TilePool(int currentMana, int manaCap) {
            this.currentMana = currentMana;
            this.manaCap = manaCap;
        }

        public int getCurrentMana() { return currentMana; }
    }

    @Test
    public void testBotaniaNormalAndDilutedManaPools() {
        TilePool normalPool = new TilePool(250_000, 1_000_000);
        ModMetricAdapters.AdaptedMetrics m = ModMetricAdapters.extract(normalPool, 0);
        assertNotNull(m);
        assertEquals(ModMetricAdapters.KIND_BOTANIA_MANA, m.modKind);
        assertEquals(0.25f, m.progress, 1e-4f);
        assertEquals(250_000.0, m.customStoredNum, 1e-3);
        assertEquals(1_000_000.0, m.customCapacityNum, 1e-3);
        assertTrue(m.extraLabel.contains("25.0%"));

        // Uninitialized manaCap (-1 on fresh Botania TilePool) + blockMeta == 2 -> Diluted 10,000 cap!
        TilePool dilutedPool = new TilePool(5_000, -1);
        ModMetricAdapters.AdaptedMetrics dm = ModMetricAdapters.extract(dilutedPool, 2);
        assertNotNull(dm);
        assertEquals(ModMetricAdapters.KIND_BOTANIA_MANA, dm.modKind);
        assertEquals(0.50f, dm.progress, 1e-4f);
        assertEquals(5_000.0, dm.customStoredNum, 1e-3);
        assertEquals(10_000.0, dm.customCapacityNum, 1e-3);
        assertTrue(dm.extraLabel.contains("Diluted"));
    }
}
