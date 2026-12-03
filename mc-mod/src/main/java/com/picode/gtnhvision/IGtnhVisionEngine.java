package com.picode.gtnhvision;

import java.util.function.Supplier;

/**
 * Stable interface shared between the permanent Forge loader shim (`gtnhvision.jar`)
 * and the hot-reloadable engine (`gtnhvision-engine.jar`).
 */
public interface IGtnhVisionEngine {
    void start(
            int port,
            int chunkRadius,
            int subchunksPerFrame,
            int rescanIntervalTicks,
            Supplier<byte[]> atlasFrameSupplier);
    void stop();
    void onClientTick();
    void onRenderWorldLast();
    default void onRenderTick() {}
    void onServerTick();
}
