package com.picode.gtnhvision;

import java.io.File;
import java.io.IOException;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.function.Supplier;

/**
 * Child-first URLClassLoader hot-reload manager.
 * Watches `hotReloadJarPath` every ~1s; copies to a temp file before loading so Windows
 * never locks the source JAR while Gradle rebuilds it.
 */
public final class HotReloadManager {

    private final File watchJar;
    private final String engineClassName;
    private final Supplier<byte[]> atlasFrameSupplier;
    private long lastLoadedModified = -1L;
    private URLClassLoader activeLoader;
    private File activeTempJar;
    private volatile IGtnhVisionEngine activeEngine;

    public HotReloadManager(String watchJarPath, String engineClassName, Supplier<byte[]> atlasFrameSupplier) {
        this.watchJar = new File(watchJarPath);
        this.engineClassName = engineClassName;
        this.atlasFrameSupplier = atlasFrameSupplier;
    }

    public IGtnhVisionEngine getEngine() {
        return activeEngine;
    }

    public synchronized void loadInitialOrReload() {
        if (watchJar.isFile()) {
            long mod = watchJar.lastModified();
            if (mod > 0 && mod != lastLoadedModified) {
                reloadFromExternalJar(mod);
                return;
            }
        }
        // Fallback: if external hotreload jar doesn't exist yet, load embedded class from our own mod JAR
        if (activeEngine == null) {
            try {
                Class<?> cls = Class.forName(engineClassName);
                IGtnhVisionEngine eng = (IGtnhVisionEngine) cls.getDeclaredConstructor().newInstance();
                eng.start(
                        GTNHVisionConfig.port,
                        GTNHVisionConfig.chunkRadius,
                        GTNHVisionConfig.subchunksPerFrame,
                        GTNHVisionConfig.rescanIntervalTicks,
                        atlasFrameSupplier);
                activeEngine = eng;
                GTNHVisionMod.LOG.info("GTNHVision loaded embedded engine: {}", engineClassName);
            } catch (Throwable t) {
                GTNHVisionMod.LOG.error("Failed to instantiate embedded engine {}", engineClassName, t);
            }
        }
    }

    public synchronized void checkForUpdate() {
        if (!watchJar.isFile()) {
            return;
        }
        long mod = watchJar.lastModified();
        if (mod > 0 && mod != lastLoadedModified) {
            // Brief settle check so we don't read a half-written copy
            if (System.currentTimeMillis() - mod < 250) {
                return;
            }
            reloadFromExternalJar(mod);
        }
    }

    public synchronized void shutdown() {
        stopActiveEngine();
    }

    private void reloadFromExternalJar(long modifiedTime) {
        GTNHVisionMod.LOG.info("Hot-reloading GTNHVision engine from {} ...", watchJar.getAbsolutePath());

        File tempCopy = null;
        URLClassLoader loader = null;
        IGtnhVisionEngine eng = null;
        try {
            // Stage copy, classload, and instantiation BEFORE stopping the live engine
            // so transient file locks or broken JARs never kill the running bridge.
            tempCopy = File.createTempFile("gtnhvision-engine-", ".jar");
            tempCopy.deleteOnExit();
            Files.copy(watchJar.toPath(), tempCopy.toPath(), StandardCopyOption.REPLACE_EXISTING);

            loader = new ChildFirstEngineLoader(
                    new URL[] {tempCopy.toURI().toURL()},
                    IGtnhVisionEngine.class.getClassLoader());

            Class<?> cls = Class.forName(engineClassName, true, loader);
            eng = (IGtnhVisionEngine) cls.getDeclaredConstructor().newInstance();

            stopActiveEngine();
            eng.start(
                    GTNHVisionConfig.port,
                    GTNHVisionConfig.chunkRadius,
                    GTNHVisionConfig.subchunksPerFrame,
                    GTNHVisionConfig.rescanIntervalTicks,
                    atlasFrameSupplier);

            activeLoader = loader;
            activeTempJar = tempCopy;
            activeEngine = eng;
            lastLoadedModified = modifiedTime;
            GTNHVisionMod.LOG.info("GTNHVision hot-reload complete! ({})", engineClassName);
        } catch (Throwable t) {
            GTNHVisionMod.LOG.error("GTNHVision hot-reload FAILED", t);
            if (eng != null) {
                try { eng.stop(); } catch (Throwable ignored) {}
            }
            if (loader != null) {
                try { loader.close(); } catch (IOException ignored) {}
            }
            if (tempCopy != null) {
                tempCopy.delete();
            }
            // Retry on next poll if an IOException occurred (e.g. Windows file lock during Gradle copy);
            // only suppress repeat attempts for non-IO failures until the JAR is rebuilt.
            boolean isIoFailure = (t instanceof IOException) || (t.getCause() instanceof IOException);
            if (!isIoFailure) {
                lastLoadedModified = modifiedTime;
            }
        }
    }

    private void stopActiveEngine() {
        if (activeEngine != null) {
            try {
                activeEngine.stop();
            } catch (Throwable ignored) {}
            activeEngine = null;
        }
        if (activeLoader != null) {
            try {
                activeLoader.close();
            } catch (IOException ignored) {}
            activeLoader = null;
        }
        if (activeTempJar != null) {
            activeTempJar.delete();
            activeTempJar = null;
        }
    }

    /**
     * Loads `com.picode.gtnhvision.engine.*` child-first from the new JAR,
     * delegating Minecraft/Forge/LWJGL and `IGtnhVisionEngine` to the parent loader.
     */
    private static final class ChildFirstEngineLoader extends URLClassLoader {
        ChildFirstEngineLoader(URL[] urls, ClassLoader parent) {
            super(urls, parent);
        }

        @Override
        protected Class<?> loadClass(String name, boolean resolve) throws ClassNotFoundException {
            synchronized (getClassLoadingLock(name)) {
                Class<?> loaded = findLoadedClass(name);
                if (loaded == null && name.startsWith("com.picode.gtnhvision.engine.")) {
                    try {
                        loaded = findClass(name);
                    } catch (ClassNotFoundException ignored) {}
                }
                if (loaded == null) {
                    loaded = super.loadClass(name, false);
                }
                if (resolve) {
                    resolveClass(loaded);
                }
                return loaded;
            }
        }
    }
}
