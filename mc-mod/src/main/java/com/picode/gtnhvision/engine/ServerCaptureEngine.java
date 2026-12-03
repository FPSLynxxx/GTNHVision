package com.picode.gtnhvision.engine;

import com.picode.gtnhvision.GTNHVisionConfig;
import com.picode.gtnhvision.GTNHVisionMod;
import com.picode.gtnhvision.IGtnhVisionEngine;
import com.picode.gtnhvision.LanWebSocketServer;
import com.picode.gtnhvision.WireProtocol;
import java.util.Locale;
import net.minecraft.server.MinecraftServer;

public class ServerCaptureEngine implements IGtnhVisionEngine {

    private LanWebSocketServer wsServer;
    private int tickCounter = 0;

    @Override
    public void start(
            int port,
            int chunkRadius,
            int subchunksPerFrame,
            int rescanIntervalTicks,
            java.util.function.Supplier<byte[]> atlasFrameSupplier) {
        wsServer = new LanWebSocketServer(port);
        wsServer.start();
        GTNHVisionMod.LOG.info("ServerCaptureEngine started on port {}", port);
    }

    @Override
    public void stop() {
        if (wsServer != null) {
            wsServer.stop();
            wsServer = null;
        }
    }

    @Override
    public void onClientTick() {}

    @Override
    public void onRenderWorldLast() {}

    @Override
    public void onServerTick() {
        if (wsServer == null || !wsServer.hasClients()) {
            return;
        }
        tickCounter++;
        if (tickCounter % 20 != 0) {
            return;
        }
        MinecraftServer srv = MinecraftServer.getServer();
        if (srv == null) return;

        long[] times = srv.tickTimeArray;
        double meanTickMs = 50.0;
        if (times != null && times.length > 0) {
            long sum = 0;
            for (long v : times) sum += v;
            meanTickMs = ((double) sum / times.length) * 1.0e-6;
        }
        double tps = Math.min(20.0, 1000.0 / Math.max(meanTickMs, 1.0));
        String folder = srv.getFolderName() == null ? "GTNH" : srv.getFolderName().replace("\"", "\\\"");
        String json = String.format(
                Locale.US,
                "{\"world\":\"%s\",\"mode\":\"server\",\"tps\":%.1f,\"mspt\":%.1f,\"nearSubchunks\":%d,\"dhTiles\":0,\"totalTriangles\":0,\"originX\":%d,\"originY\":%d,\"originZ\":%d}",
                folder,
                tps,
                meanTickMs,
                wsServer.getCachedMeshCount(),
                GTNHVisionConfig.serverOriginX,
                GTNHVisionConfig.serverOriginY,
                GTNHVisionConfig.serverOriginZ);
        wsServer.broadcast(WireProtocol.encodeTelemetryJson(json));
    }
}
