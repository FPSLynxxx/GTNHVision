package com.picode.gtnhvision;

import cpw.mods.fml.common.FMLCommonHandler;
import cpw.mods.fml.common.event.FMLInitializationEvent;
import cpw.mods.fml.common.event.FMLPreInitializationEvent;
import cpw.mods.fml.common.event.FMLServerStartingEvent;
import cpw.mods.fml.common.event.FMLServerStoppingEvent;
import cpw.mods.fml.common.eventhandler.SubscribeEvent;
import cpw.mods.fml.common.gameevent.TickEvent;

/**
 * Permanent Forge shim for Common / SERVER mode.
 * Delegates all logic to the hot-reloadable `com.picode.gtnhvision.engine.ServerCaptureEngine`.
 */
public class CommonProxy {

    protected HotReloadManager hotReload;
    private int serverReloadCheckTick = 0;

    public void preInit(FMLPreInitializationEvent event) {
        GTNHVisionConfig.load(event.getSuggestedConfigurationFile());
        GTNHVisionMod.LOG.info(
                "GTNHVision shim configured: mode={}, port={}, radius={}, hotReload={}",
                GTNHVisionConfig.mode,
                GTNHVisionConfig.port,
                GTNHVisionConfig.chunkRadius,
                GTNHVisionConfig.hotReloadJarPath);
    }

    public void init(FMLInitializationEvent event) {
        if (GTNHVisionConfig.mode == GTNHVisionConfig.BridgeMode.SERVER) {
            FMLCommonHandler.instance().bus().register(this);
        }
    }

    public void serverStarting(FMLServerStartingEvent event) {
        if (GTNHVisionConfig.mode == GTNHVisionConfig.BridgeMode.SERVER) {
            hotReload = new HotReloadManager(
                    GTNHVisionConfig.hotReloadJarPath,
                    "com.picode.gtnhvision.engine.ServerCaptureEngine",
                    () -> null);
            hotReload.loadInitialOrReload();
        }
    }

    public void serverStopping(FMLServerStoppingEvent event) {
        // Only tear down the SERVER engine here; in CLIENT mode exiting singleplayer must NOT kill ClientProxy.hotReload!
        if (GTNHVisionConfig.mode == GTNHVisionConfig.BridgeMode.SERVER && hotReload != null) {
            hotReload.shutdown();
            hotReload = null;
        }
    }

    @SubscribeEvent
    public void onServerTick(TickEvent.ServerTickEvent event) {
        if (event.phase != TickEvent.Phase.END || hotReload == null) {
            return;
        }
        serverReloadCheckTick++;
        if (serverReloadCheckTick % 20 == 0) {
            hotReload.checkForUpdate();
        }
        IGtnhVisionEngine eng = hotReload.getEngine();
        if (eng != null) {
            eng.onServerTick();
        }
    }
}
