package com.picode.gtnhvision;

import java.io.File;
import net.minecraftforge.common.config.Configuration;

public final class GTNHVisionConfig {

    public enum BridgeMode {
        CLIENT,
        SERVER,
        DISABLED
    }

    public static BridgeMode mode = BridgeMode.CLIENT;
    public static int port = 8765;
    public static int chunkRadius = 3;
    public static int subchunksPerFrame = 2;
    public static int rescanIntervalTicks = 40;
    public static int serverOriginX = -262;
    public static int serverOriginY = 65;
    public static int serverOriginZ = 138;
    public static String hotReloadJarPath = "D:\\Picode\\AVP\\GTNHVision\\mc-mod\\hotreload\\gtnhvision-engine.jar";

    private GTNHVisionConfig() {}

    public static void load(File configFile) {
        Configuration cfg = new Configuration(configFile);
        try {
            cfg.load();
            String modeStr = cfg.getString(
                    "mode",
                    Configuration.CATEGORY_GENERAL,
                    "CLIENT",
                    "Bridge execution mode: CLIENT (100% exact Tessellator + TextureMap capture on client), SERVER (headless server-side chunk/TileEntity streamer), or DISABLED.");
            try {
                mode = BridgeMode.valueOf(modeStr.trim().toUpperCase());
            } catch (IllegalArgumentException ignored) {
                mode = BridgeMode.CLIENT;
            }

            port = cfg.getInt(
                    "port",
                    Configuration.CATEGORY_GENERAL,
                    8765,
                    1024,
                    65535,
                    "LAN WebSocket port for Apple Vision Pro connections.");
            chunkRadius = cfg.getInt(
                    "chunkRadius",
                    Configuration.CATEGORY_GENERAL,
                    3,
                    1,
                    10,
                    "Near-field chunk radius around player/origin (3 = 7x7 chunks).");
            subchunksPerFrame = cfg.getInt(
                    "subchunksPerFrame",
                    Configuration.CATEGORY_GENERAL,
                    2,
                    1,
                    8,
                    "Max 16x16x16 subchunks captured per render tick in CLIENT mode (keeps FPS smooth).");
            rescanIntervalTicks = cfg.getInt(
                    "rescanIntervalTicks",
                    Configuration.CATEGORY_GENERAL,
                    40,
                    5,
                    400,
                    "Ticks between dirty/nearby subchunk rescan passes.");
            serverOriginX = cfg.getInt("serverOriginX", "server", -262, -30000000, 30000000, "Default origin X in SERVER mode.");
            serverOriginY = cfg.getInt("serverOriginY", "server", 65, 0, 255, "Default origin Y in SERVER mode.");
            serverOriginZ = cfg.getInt("serverOriginZ", "server", 138, -30000000, 30000000, "Default origin Z in SERVER mode.");
            hotReloadJarPath = cfg.getString(
                    "hotReloadJarPath",
                    Configuration.CATEGORY_GENERAL,
                    "D:\\Picode\\AVP\\GTNHVision\\mc-mod\\hotreload\\gtnhvision-engine.jar",
                    "Path watched for live zero-restart engine hot-reloading.");
        } finally {
            if (cfg.hasChanged()) {
                cfg.save();
            }
        }
    }
}
