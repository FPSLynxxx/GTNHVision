package com.picode.gtnhvision;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.BufferedWriter;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.File;
import java.io.IOException;
import java.io.OutputStream;
import java.net.BindException;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardOpenOption;
import java.security.MessageDigest;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Deque;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArraySet;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.Consumer;

/**
 * Zero-dependency RFC 6455 binary WebSocket server for LAN streaming to Apple Vision Pro.
 * Uses per-session bounded outbound queues + dedicated writer threads so Minecraft's
 * tick & render threads NEVER block on TCP writes and Pong frames never race broadcasts.
 */
public final class LanWebSocketServer {

    private static final String WS_MAGIC = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    private static final int MAX_CLIENTS = 8;
    private static final int MAX_INCOMING_FRAME_BYTES = 1024 * 1024; // 1 MB max client->server frame
    private static final int MAX_HEADER_LINES = 64;
    private static final int MAX_LINE_LENGTH = 4096;
    private static final int OUTBOUND_QUEUE_CAPACITY = 8192;
    private static final int DROPPABLE_HIGH_WATER = 7168;
    private static final int CLIENT_READ_TIMEOUT_MS = 30_000;
    private static final long PING_INTERVAL_MS = 10_000L;
    private static final byte[] EMPTY_PAYLOAD = new byte[0];
    private static final long MAX_TELEMETRY_LOG_BYTES = 10L * 1024L * 1024L;

    private final int port;
    private final AtomicBoolean running = new AtomicBoolean(false);
    private final AtomicInteger activeSessions = new AtomicInteger(0);
    private final AtomicLong totalConnections = new AtomicLong(0);
    private final Object membershipLock = new Object();
    private volatile ServerSocket serverSocket;
    private volatile Thread acceptThread;

    private volatile byte[] cachedHelloAtlas;
    private final Map<String, byte[]> cachedSubchunks = new ConcurrentHashMap<>();
    private volatile int focusSubchunkX = 0;
    private volatile int focusSubchunkY = 4;
    private volatile int focusSubchunkZ = 0;
    private volatile boolean hasFocusSubchunk = false;
    private final Set<ClientSession> clients = new CopyOnWriteArraySet<>();
    private final File telemetryLogFile = new File("logs", "gtnh-vision-telemetry.jsonl");
    private volatile Consumer<byte[]> incomingBinaryHandler;

    public LanWebSocketServer(int port) {
        this.port = port;
    }

    public void setIncomingBinaryHandler(Consumer<byte[]> handler) {
        this.incomingBinaryHandler = handler;
    }

    public void start() {
        if (!running.compareAndSet(false, true)) {
            return;
        }
        Thread t = new Thread(this::acceptLoop, "GTNHVision-WS-Accept");
        t.setDaemon(true);
        acceptThread = t;
        t.start();
    }

    public void stop() {
        running.set(false);
        incomingBinaryHandler = null;
        ServerSocket ss = serverSocket;
        serverSocket = null;
        try {
            if (ss != null) {
                ss.close();
            }
        } catch (IOException ignored) {}
        Thread at = acceptThread;
        acceptThread = null;
        if (at != null && at != Thread.currentThread()) {
            try {
                at.join(1000);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
        List<ClientSession> toClose;
        synchronized (membershipLock) {
            toClose = new ArrayList<>(clients);
            clients.clear();
        }
        for (ClientSession c : toClose) {
            c.close();
        }
    }

    public boolean hasClients() {
        return !clients.isEmpty();
    }

    /** Returns the bound TCP port (useful when started with port 0 in loopback integration tests), or -1 if unbound. */
    public int getBoundPort() {
        ServerSocket ss = this.serverSocket;
        return (ss != null && ss.isBound()) ? ss.getLocalPort() : -1;
    }

    public long getConnectionGeneration() {
        return totalConnections.get();
    }

    public int getCachedMeshCount() {
        return cachedSubchunks.size();
    }

    /** Returns the maximum Distant Horizons range tier (0..6) requested by any connected 1:1 client session. */
    public int getMaxClientDhRange() {
        int maxRange = 0;
        for (ClientSession c : clients) {
            if (!c.closed.get()) {
                int r = c.sessionDhRange;
                if (r > maxRange) {
                    maxRange = r;
                }
            }
        }
        return maxRange;
    }

    /** Returns the maximum Distant Horizons quality preset (0..3) requested across active client sessions. */
    public int getMaxClientDhQuality() {
        int maxActiveQuality = 0;
        boolean anyActiveDh = false;
        int maxAnyQuality = 0;
        boolean anySession = false;
        for (ClientSession c : clients) {
            if (!c.closed.get()) {
                anySession = true;
                int q = c.sessionDhQuality;
                if (q > maxAnyQuality) {
                    maxAnyQuality = q;
                }
                if (c.sessionDhRange > 0) {
                    anyActiveDh = true;
                    if (q > maxActiveQuality) {
                        maxActiveQuality = q;
                    }
                }
            }
        }
        if (anyActiveDh) {
            return maxActiveQuality;
        }
        return anySession ? maxAnyQuality : 1;
    }

    /** Updates the current player/base anchor subchunk coordinate so newly connected clients receive cached subchunks closest-first. */
    public void setFocusSubchunk(int cx, int cy, int cz) {
        this.focusSubchunkX = cx;
        this.focusSubchunkY = cy;
        this.focusSubchunkZ = cz;
        this.hasFocusSubchunk = true;
    }

    /** Parses `dim:cx:cy:cz:layer` cache keys into a radial sort key (3D distSq << 4 | layer) so nearest solid subchunks replay first. */
    static long subchunkReplaySortKey(String key, int fcx, int fcy, int fcz) {
        if (key == null) return Long.MAX_VALUE;
        int c1 = key.indexOf(':');
        if (c1 < 0) return Long.MAX_VALUE;
        int c2 = key.indexOf(':', c1 + 1);
        if (c2 < 0) return Long.MAX_VALUE;
        int c3 = key.indexOf(':', c2 + 1);
        if (c3 < 0) return Long.MAX_VALUE;
        int c4 = key.indexOf(':', c3 + 1);
        if (c4 < 0) return Long.MAX_VALUE;
        try {
            int cx = Integer.parseInt(key.substring(c1 + 1, c2));
            int cy = Integer.parseInt(key.substring(c2 + 1, c3));
            int cz = Integer.parseInt(key.substring(c3 + 1, c4));
            int layer = Integer.parseInt(key.substring(c4 + 1));
            long dx = cx - fcx;
            long dy = cy - fcy;
            long dz = cz - fcz;
            long distSq = dx * dx + dy * dy + dz * dz;
            return (distSq << 4) | (layer & 0xFL);
        } catch (NumberFormatException ignored) {
            return Long.MAX_VALUE;
        }
    }

    public void setHelloAtlas(byte[] frame) {
        synchronized (membershipLock) {
            this.cachedHelloAtlas = frame;
            if (frame == null) return;
            for (ClientSession c : clients) {
                c.sendPriorityBinary(frame);
            }
        }
    }

    public void sendHelloToNewClients(byte[] frame, long sinceSessionId) {
        if (frame == null) return;
        synchronized (membershipLock) {
            this.cachedHelloAtlas = frame;
            for (ClientSession c : clients) {
                if (c.sessionId > sinceSessionId) {
                    c.sendPriorityBinary(frame);
                }
            }
        }
    }

    public void sendToNewClients(byte[] frame, long sinceSessionId) {
        if (frame == null) return;
        synchronized (membershipLock) {
            for (ClientSession c : clients) {
                if (c.sessionId > sinceSessionId) {
                    c.sendBinary(frame);
                }
            }
        }
    }

    public void putAndBroadcastSubchunk(String key, byte[] frame) {
        synchronized (membershipLock) {
            cachedSubchunks.put(key, frame);
            broadcastLocked(frame);
        }
    }

    public void removeAndBroadcastSubchunk(String key, byte[] clearOrUnloadFrame) {
        synchronized (membershipLock) {
            cachedSubchunks.remove(key);
            broadcastLocked(clearOrUnloadFrame);
        }
    }

    public void clearCache() {
        synchronized (membershipLock) {
            cachedSubchunks.clear();
        }
    }

    public void broadcast(byte[] binaryFrame) {
        if (binaryFrame == null) {
            return;
        }
        synchronized (membershipLock) {
            broadcastLocked(binaryFrame);
        }
    }

    private void broadcastLocked(byte[] binaryFrame) {
        if (binaryFrame == null || clients.isEmpty()) {
            return;
        }
        for (ClientSession c : clients) {
            c.sendBinary(binaryFrame);
        }
    }

    static boolean isNonDroppableFrame(int opcode, byte[] payload) {
        if (opcode == 0x09 || opcode == 0x0A) {
            return true;
        }
        if (opcode != 0x02 || payload == null || payload.length == 0) {
            return false;
        }
        byte msgType = payload[0];
        // Stateful world geometry (`0x02` near subchunks and `0x03` DH tiles) MUST NEVER be silently dropped!
        // Only ephemeral periodic status broadcasts (`0x05`, `0x06`, `0x0B`) coalesce via latest-value registers.
        return msgType != WireProtocol.MSG_ENTITY_BATCH
                && msgType != WireProtocol.MSG_TELEMETRY_TICK
                && msgType != WireProtocol.MSG_ALERT_BEACONS;
    }

    static int readLeInt(byte[] p, int off) {
        return (p[off] & 0xFF)
                | ((p[off + 1] & 0xFF) << 8)
                | ((p[off + 2] & 0xFF) << 16)
                | ((p[off + 3] & 0xFF) << 24);
    }

    static long packNearLaneKey(int dim, int cx, int cy, int cz, int layer) {
        return (((long) (dim & 0xFFF)) << 52)
                | (((long) (cx & 0x1FFFFF)) << 31)
                | (((long) (cz & 0x1FFFFF)) << 10)
                | (((long) (cy & 0x1F)) << 5)
                | ((long) (layer & 0x1F));
    }

    static long packDhLaneKey(int dim, int tier, int rx, int rz) {
        return (((long) (tier & 0xF)) << 60)
                | (((long) (dim & 0xFFFF)) << 44)
                | (((long) (rx & 0x3FFFFF)) << 22)
                | ((long) (rz & 0x3FFFFF));
    }

    private void acceptLoop() {
        ServerSocket ss = null;
        try {
            // Bounded bind retry on Windows hot-reload socket handoff (prevents permanent port-8765 death on TIME_WAIT race!)
            int bindAttempt = 0;
            while (true) {
                ss = new ServerSocket();
                ss.setReuseAddress(true);
                try {
                    ss.bind(new InetSocketAddress(port));
                    break;
                } catch (BindException be) {
                    try { ss.close(); } catch (IOException ignored) {}
                    ss = null;
                    if (!running.get() || ++bindAttempt >= 6) {
                        throw be;
                    }
                    try {
                        Thread.sleep(150L);
                    } catch (InterruptedException ie) {
                        Thread.currentThread().interrupt();
                        return;
                    }
                }
            }
            serverSocket = ss;
            GTNHVisionMod.LOG.info("GTNHVision WebSocket bridge listening on ws://0.0.0.0:{}/ws", port);
            while (running.get()) {
                Socket sock = ss.accept();
                if (activeSessions.incrementAndGet() > MAX_CLIENTS) {
                    activeSessions.decrementAndGet();
                    try { sock.close(); } catch (IOException ignored) {}
                    continue;
                }
                try {
                    sock.setTcpNoDelay(true);
                    sock.setKeepAlive(true);
                    ClientSession session = new ClientSession(sock);
                    Thread t = new Thread(session::run, "GTNHVision-WS-Client-" + sock.getRemoteSocketAddress());
                    t.setDaemon(true);
                    t.start();
                } catch (Throwable t) {
                    activeSessions.decrementAndGet();
                    try { sock.close(); } catch (IOException ignored) {}
                }
            }
        } catch (IOException e) {
            if (running.get()) {
                GTNHVisionMod.LOG.error("WebSocket accept loop error", e);
            }
        } finally {
            running.set(false);
            serverSocket = null;
            if (ss != null) {
                try { ss.close(); } catch (IOException ignored) {}
            }
        }
    }

    private void handleIncomingBinary(ClientSession session, byte[] data) {
        if (data.length < 5) {
            return;
        }
        byte msgType = data[0];
        if (session != null && data.length >= 24 && msgType == WireProtocol.MSG_CAMERA_FOCUS) {
            int pLen = readLeInt(data, 1);
            if (pLen >= 19 && pLen <= data.length - 5) {
                session.sessionDim = readLeInt(data, 5);
                int mode = data[21] & 0xFF;
                session.supportsLz4 = (mode & 0x04) != 0;
                int dhFlags = data[23] & 0xFF;
                session.sessionDhRange = ((mode & 0x01) != 0) ? (dhFlags & 0x0F) : 0;
                session.sessionDhQuality = (dhFlags >> 4) & 0x03;
            }
        } else if (msgType == WireProtocol.MSG_CLIENT_PERF) {
            int len = (data[1] & 0xFF)
                    | ((data[2] & 0xFF) << 8)
                    | ((data[3] & 0xFF) << 16)
                    | ((data[4] & 0xFF) << 24);
            if (len > 0 && len <= data.length - 5) {
                String json = new String(data, 5, len, StandardCharsets.UTF_8);
                if (json.contains("selfTest")) {
                    GTNHVisionMod.LOG.info("AVP SelfTest: {}", json);
                } else {
                    GTNHVisionMod.LOG.debug("AVP Perf: {}", json);
                }
                appendTelemetry(json);
            }
        }
        Consumer<byte[]> handler = this.incomingBinaryHandler;
        if (handler != null) {
            try {
                handler.accept(data);
            } catch (Throwable ignored) {}
        }
    }

    private synchronized void appendTelemetry(String json) {
        try {
            File parent = telemetryLogFile.getParentFile();
            if (parent != null && !parent.exists()) {
                parent.mkdirs();
            }
            if (telemetryLogFile.exists() && telemetryLogFile.length() > MAX_TELEMETRY_LOG_BYTES) {
                File bak = new File(parent, "gtnh-vision-telemetry.jsonl.bak");
                if (bak.exists()) bak.delete();
                telemetryLogFile.renameTo(bak);
            }
            try (BufferedWriter bw = Files.newBufferedWriter(
                    telemetryLogFile.toPath(),
                    StandardCharsets.UTF_8,
                    StandardOpenOption.CREATE,
                    StandardOpenOption.APPEND)) {
                bw.write(json);
                bw.newLine();
            }
        } catch (IOException ignored) {}
    }

    private static final class OutboundFrame {
        final int opcode;
        final byte[] payload;
        final boolean poison;

        OutboundFrame(int opcode, byte[] payload, boolean poison) {
            this.opcode = opcode;
            this.payload = payload;
            this.poison = poison;
        }

        static final OutboundFrame POISON = new OutboundFrame(0, null, true);
    }

    private final class ClientSession {
        private final Socket socket;
        private final Object enqueueLock = new Object();
        // 4-Lane Priority + Key-Coalescing Outbound Scheduler:
        // - Lane 0 (Control/Atlas/Unload/Pong): strict FIFO (`0x09`/`0x0A` WS control, `0x01` HELLO, `0x0C` patch, `0x03:0xFF` DH atlas, `0x04` unload)
        // - Lane 1 (Interactive & Latest Ephemeral): `0x09` WAILA/widget FIFO + single-slot coalesced `0x05` / `0x06` / `0x0B`
        // - Lane 2 (Near-Field `0x02`): key-coalesced `LinkedHashMap` (latest mesh/0-vert clear overwrites stale queued copy; ZERO drops!)
        // - Lane 3 (Far-Field DH `0x03`): key-coalesced `LinkedHashMap` (Pass-1 overwrites Pass-0; ZERO drops, ZERO HoL stall!)
        private final Deque<OutboundFrame> lane0Control = new ArrayDeque<>(256);
        private final Deque<OutboundFrame> lane1Inspect = new ArrayDeque<>(64);
        private OutboundFrame latestEntityBatch = null;
        private OutboundFrame latestTelemetryTick = null;
        private OutboundFrame latestAlertBeacons = null;
        private final LinkedHashMap<Long, OutboundFrame> lane2Near = new LinkedHashMap<>(512);
        private final LinkedHashMap<Long, OutboundFrame> lane3Dh = new LinkedHashMap<>(384);
        private boolean poisoned = false;
        private final byte[] frameHeaderScratch = new byte[10];
        private final AtomicBoolean closed = new AtomicBoolean(false);
        private volatile long sessionId;
        volatile boolean supportsLz4 = false;
        volatile int sessionDhRange = 0;
        volatile int sessionDhQuality = 1;
        volatile int sessionDim = 0;
        private OutputStream out;
        private Thread writerThread;

        ClientSession(Socket socket) {
            this.socket = socket;
        }

        void run() {
            try {
                socket.setSoTimeout(5000);
                DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
                out = new BufferedOutputStream(socket.getOutputStream(), 32768);

                if (!performHandshake(in, out)) {
                    close();
                    return;
                }
                socket.setSoTimeout(CLIENT_READ_TIMEOUT_MS);

                // Start dedicated writer thread before enqueueing initial snapshot
                writerThread = new Thread(this::writeLoop, "GTNHVision-WS-Write-" + socket.getRemoteSocketAddress());
                writerThread.setDaemon(true);
                writerThread.start();

                // Atomically snapshot initial atlas + cached meshes AND register in `clients` under `membershipLock`
                // (pre-computing radial sort keys ONCE per entry instead of O(N log N) string parsing!)
                boolean registered;
                synchronized (membershipLock) {
                    if (!running.get() || closed.get()) {
                        registered = false;
                    } else {
                        byte[] atlas = cachedHelloAtlas;
                        if (atlas != null) {
                            enqueueFrame(0x02, atlas, true);
                        }
                        if (hasFocusSubchunk && cachedSubchunks.size() > 1) {
                            final int fcx = focusSubchunkX;
                            final int fcy = focusSubchunkY;
                            final int fcz = focusSubchunkZ;
                            final int n = cachedSubchunks.size();
                            final List<byte[]> payloads = new ArrayList<>(n);
                            final long[] sortKeys = new long[n];
                            final Integer[] order = new Integer[n];
                            int idx = 0;
                            for (Map.Entry<String, byte[]> entry : cachedSubchunks.entrySet()) {
                                payloads.add(entry.getValue());
                                sortKeys[idx] = subchunkReplaySortKey(entry.getKey(), fcx, fcy, fcz);
                                order[idx] = Integer.valueOf(idx);
                                idx++;
                            }
                            java.util.Arrays.sort(order, 0, idx, (a, b) -> Long.compare(sortKeys[a.intValue()], sortKeys[b.intValue()]));
                            for (int i = 0; i < idx; i++) {
                                enqueueFrame(0x02, payloads.get(order[i].intValue()), false);
                            }
                        } else {
                            for (byte[] mesh : cachedSubchunks.values()) {
                                enqueueFrame(0x02, mesh, false);
                            }
                        }
                        this.sessionId = totalConnections.incrementAndGet();
                        clients.add(this);
                        registered = true;
                    }
                }
                if (!registered) {
                    close();
                    return;
                }
                GTNHVisionMod.LOG.info("Apple Vision Pro connected from {} (session #{})", socket.getRemoteSocketAddress(), sessionId);

                ByteArrayOutputStream fragBuf = null;
                int fragOpcode = -1;

                // Read frames until closed
                while (running.get() && !closed.get() && !socket.isClosed()) {
                    int b0 = in.read();
                    if (b0 < 0) break;
                    int b1 = in.read();
                    if (b1 < 0) break;

                    boolean fin = (b0 & 0x80) != 0;
                    int opcode = b0 & 0x0F;
                    boolean masked = (b1 & 0x80) != 0;
                    long payloadLen = b1 & 0x7F;
                    if (payloadLen == 126) {
                        payloadLen = in.readUnsignedShort();
                    } else if (payloadLen == 127) {
                        payloadLen = in.readLong();
                    }
                    if (payloadLen < 0 || payloadLen > MAX_INCOMING_FRAME_BYTES) {
                        break;
                    }
                    // RFC 6455: control frames MUST NOT be fragmented and MUST have payload <= 125 bytes
                    if ((opcode & 0x08) != 0 && (!fin || payloadLen > 125)) {
                        break;
                    }

                    byte[] mask = new byte[4];
                    if (masked) {
                        in.readFully(mask);
                    }
                    byte[] payload = new byte[(int) payloadLen];
                    in.readFully(payload);
                    if (masked) {
                        for (int i = 0; i < payload.length; i++) {
                            payload[i] ^= mask[i & 3];
                        }
                    }

                    if (opcode == 0x08) {
                        break; // Close
                    } else if (opcode == 0x09) {
                        enqueueFrame(0x0A, payload, true); // Pong routed safely through writer thread!
                    } else if (opcode == 0x0A) {
                        // Unsolicited or solicited Pong — silently accept (read already reset soTimeout)
                    } else if (opcode == 0x02 || opcode == 0x01) {
                        if (fragBuf != null) {
                            break; // New data frame started while fragmented frame still in progress
                        }
                        if (fin) {
                            if (opcode == 0x02) {
                                handleIncomingBinary(this, payload);
                            }
                        } else {
                            fragBuf = new ByteArrayOutputStream(Math.min(Math.max(payload.length * 2, 256), MAX_INCOMING_FRAME_BYTES));
                            fragBuf.write(payload);
                            fragOpcode = opcode;
                        }
                    } else if (opcode == 0x00) {
                        if (fragBuf == null) {
                            break; // Unexpected continuation frame
                        }
                        if (fragBuf.size() + payload.length > MAX_INCOMING_FRAME_BYTES) {
                            break;
                        }
                        fragBuf.write(payload);
                        if (fin) {
                            byte[] assembled = fragBuf.toByteArray();
                            int completedOpcode = fragOpcode;
                            fragBuf = null;
                            fragOpcode = -1;
                            if (completedOpcode == 0x02) {
                                handleIncomingBinary(this, assembled);
                            }
                        }
                    }
                }
            } catch (IOException ignored) {
            } finally {
                clients.remove(this);
                close();
                activeSessions.decrementAndGet();
                GTNHVisionMod.LOG.info("Apple Vision Pro disconnected: {}", socket.getRemoteSocketAddress());
            }
        }

        private OutboundFrame pollNextScheduledLocked() {
            if (poisoned) {
                return OutboundFrame.POISON;
            }
            OutboundFrame f = lane0Control.pollFirst();
            if (f != null) return f;
            f = lane1Inspect.pollFirst();
            if (f != null) return f;
            if (latestEntityBatch != null) {
                f = latestEntityBatch;
                latestEntityBatch = null;
                return f;
            }
            if (latestTelemetryTick != null) {
                f = latestTelemetryTick;
                latestTelemetryTick = null;
                return f;
            }
            if (latestAlertBeacons != null) {
                f = latestAlertBeacons;
                latestAlertBeacons = null;
                return f;
            }
            if (!lane2Near.isEmpty()) {
                Iterator<OutboundFrame> it = lane2Near.values().iterator();
                f = it.next();
                it.remove();
                return f;
            }
            if (!lane3Dh.isEmpty()) {
                Iterator<OutboundFrame> it = lane3Dh.values().iterator();
                f = it.next();
                it.remove();
                return f;
            }
            return null;
        }

        private boolean hasAnyScheduledLocked() {
            return poisoned
                    || !lane0Control.isEmpty()
                    || !lane1Inspect.isEmpty()
                    || latestEntityBatch != null
                    || latestTelemetryTick != null
                    || latestAlertBeacons != null
                    || !lane2Near.isEmpty()
                    || !lane3Dh.isEmpty();
        }

        private void writeLoop() {
            try {
                int unflushedBytes = 0;
                long lastPingMs = System.currentTimeMillis();
                while (!closed.get() && !socket.isClosed()) {
                    OutboundFrame frame;
                    boolean moreQueued;
                    synchronized (enqueueLock) {
                        frame = pollNextScheduledLocked();
                        if (frame == null && !closed.get()) {
                            enqueueLock.wait(1000L);
                            frame = pollNextScheduledLocked();
                        }
                        moreQueued = hasAnyScheduledLocked();
                    }
                    if (frame != null) {
                        if (frame.poison) {
                            break;
                        }
                        byte[] wirePayload = frame.payload;
                        if (supportsLz4
                                && frame.opcode == 0x02
                                && wirePayload != null
                                && wirePayload.length >= 517
                                && (wirePayload[0] & 0x80) == 0
                                && (wirePayload[0] == WireProtocol.MSG_NEAR_SUBCHUNK_MESH
                                        || wirePayload[0] == WireProtocol.MSG_DH_LOD_TILE_MESH)) {
                            wirePayload = Lz4FrameCodec.compressWireFrame(wirePayload);
                        }
                        sendRawFrame(frame.opcode, wirePayload);
                        unflushedBytes += wirePayload.length;
                        if (!moreQueued || unflushedBytes >= 32768) {
                            if (out != null && !socket.isClosed()) {
                                out.flush();
                            }
                            unflushedBytes = 0;
                        }
                    } else if (unflushedBytes > 0) {
                        if (out != null && !socket.isClosed()) {
                            out.flush();
                        }
                        unflushedBytes = 0;
                    }
                    long now = System.currentTimeMillis();
                    if (!closed.get() && !socket.isClosed() && now - lastPingMs >= PING_INTERVAL_MS) {
                        sendRawFrame(0x09, EMPTY_PAYLOAD);
                        if (out != null && !socket.isClosed()) {
                            out.flush();
                        }
                        unflushedBytes = 0;
                        lastPingMs = now;
                    }
                }
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } catch (IOException ignored) {
            } finally {
                clients.remove(this);
                close();
            }
        }

        void sendBinary(byte[] payload) {
            enqueueFrame(0x02, payload, false);
        }

        void sendPriorityBinary(byte[] payload) {
            enqueueFrame(0x02, payload, true);
        }

        private void enqueueFrame(int opcode, byte[] payload, boolean mustDeliver) {
            if (closed.get() || payload == null) return;
            boolean shouldClose = false;
            synchronized (enqueueLock) {
                if (closed.get()) return;
                OutboundFrame f = new OutboundFrame(opcode, payload, false);
                if (opcode != 0x02 || payload.length == 0) {
                    // WebSocket control frames (Pong 0x0A, Ping 0x09) -> Lane 0 immediate priority!
                    if (lane0Control.size() >= OUTBOUND_QUEUE_CAPACITY) {
                        shouldClose = true;
                    } else {
                        lane0Control.addLast(f);
                    }
                } else {
                    byte msgType = payload[0];
                    if (msgType == WireProtocol.MSG_ENTITY_BATCH) {
                        latestEntityBatch = f;
                    } else if (msgType == WireProtocol.MSG_TELEMETRY_TICK) {
                        latestTelemetryTick = f;
                    } else if (msgType == WireProtocol.MSG_ALERT_BEACONS) {
                        latestAlertBeacons = f;
                    } else if (msgType == WireProtocol.MSG_INSPECT_RESPONSE) {
                        if (lane1Inspect.size() >= DROPPABLE_HIGH_WATER) {
                            lane1Inspect.pollFirst();
                        }
                        lane1Inspect.addLast(f);
                    } else if (msgType == WireProtocol.MSG_MESH_UNLOAD && payload.length >= 22) {
                        // Purge any superseded pending mesh for this exact subchunk/DH tile so Lane-0 unload NEVER resurrects zombies!
                        int kind = payload[5] & 0xFF;
                        int dim = readLeInt(payload, 6);
                        int x = readLeInt(payload, 10);
                        int yOrTier = readLeInt(payload, 14);
                        int z = readLeInt(payload, 18);
                        if (kind == 0) {
                            for (int l = 0; l < 16; l++) {
                                lane2Near.remove(Long.valueOf(packNearLaneKey(dim, x, yOrTier, z, l)));
                            }
                        } else if (kind == 1) {
                            lane3Dh.remove(Long.valueOf(packDhLaneKey(dim, yOrTier, x, z)));
                        }
                        if (lane0Control.size() >= OUTBOUND_QUEUE_CAPACITY) {
                            shouldClose = true;
                        } else {
                            lane0Control.addLast(f);
                        }
                    } else if (msgType == WireProtocol.MSG_NEAR_SUBCHUNK_MESH && payload.length >= 22 && !mustDeliver) {
                        int dim = readLeInt(payload, 5);
                        int cx = readLeInt(payload, 9);
                        int cy = readLeInt(payload, 13);
                        int cz = readLeInt(payload, 17);
                        int layer = payload[21] & 0xFF;
                        Long k = Long.valueOf(packNearLaneKey(dim, cx, cy, cz, layer));
                        if (lane2Near.containsKey(k)) {
                            lane2Near.put(k, f); // Overwrite in-place preserving radial queue position!
                        } else if (lane2Near.size() >= OUTBOUND_QUEUE_CAPACITY) {
                            shouldClose = true;
                        } else {
                            lane2Near.put(k, f);
                        }
                    } else if (msgType == WireProtocol.MSG_DH_LOD_TILE_MESH
                            && payload.length >= 18
                            && (payload[9] & 0xFF) != 0xFF
                            && !mustDeliver) {
                        int dim = readLeInt(payload, 5);
                        int tier = payload[9] & 0xFF;
                        int rx = readLeInt(payload, 10);
                        int rz = readLeInt(payload, 14);
                        Long k = Long.valueOf(packDhLaneKey(dim, tier, rx, rz));
                        if (lane3Dh.containsKey(k)) {
                            lane3Dh.put(k, f); // Pass-1 refinement overwrites queued Pass-0 in-place!
                        } else if (lane3Dh.size() >= OUTBOUND_QUEUE_CAPACITY) {
                            shouldClose = true;
                        } else {
                            lane3Dh.put(k, f);
                        }
                    } else {
                        // `0x01 HELLO_ATLAS`, `0x0C ATLAS_TILE_PATCH`, `0x03 (tier == 0xFF)` DH block atlas, or explicit priority frame -> Lane 0!
                        if (lane0Control.size() >= OUTBOUND_QUEUE_CAPACITY) {
                            shouldClose = true;
                        } else {
                            lane0Control.addLast(f);
                        }
                    }
                }
                enqueueLock.notifyAll();
            }
            if (shouldClose) {
                clients.remove(this);
                close();
            }
        }

        private void sendRawFrame(int opcode, byte[] payload) throws IOException {
            if (out == null || socket.isClosed()) return;
            int len = payload.length;
            int hdrLen;
            frameHeaderScratch[0] = (byte) (0x80 | (opcode & 0x0F));
            if (len < 126) {
                frameHeaderScratch[1] = (byte) len;
                hdrLen = 2;
            } else if (len < 65536) {
                frameHeaderScratch[1] = 126;
                frameHeaderScratch[2] = (byte) ((len >> 8) & 0xFF);
                frameHeaderScratch[3] = (byte) (len & 0xFF);
                hdrLen = 4;
            } else {
                frameHeaderScratch[1] = 127;
                for (int i = 0; i < 8; i++) {
                    frameHeaderScratch[2 + i] = (byte) (((long) len >>> (56 - i * 8)) & 0xFF);
                }
                hdrLen = 10;
            }
            out.write(frameHeaderScratch, 0, hdrLen);
            out.write(payload);
        }

        void close() {
            if (!closed.compareAndSet(false, true)) return;
            synchronized (enqueueLock) {
                lane0Control.clear();
                lane1Inspect.clear();
                latestEntityBatch = null;
                latestTelemetryTick = null;
                latestAlertBeacons = null;
                lane2Near.clear();
                lane3Dh.clear();
                poisoned = true;
                enqueueLock.notifyAll();
            }
            try {
                socket.close();
            } catch (IOException ignored) {}
            Thread wt = writerThread;
            if (wt != null && wt != Thread.currentThread()) {
                wt.interrupt();
            }
        }

        private boolean performHandshake(DataInputStream in, OutputStream out) throws IOException {
            String wsKey = null;
            String line;
            int lineCount = 0;
            while ((line = readAsciiLine(in)) != null && !line.isEmpty()) {
                if (++lineCount > MAX_HEADER_LINES) {
                    return false;
                }
                if (line.regionMatches(true, 0, "Sec-WebSocket-Key:", 0, 18)) {
                    wsKey = line.substring(18).trim();
                }
            }
            if (wsKey == null || wsKey.isEmpty() || wsKey.length() > 128) {
                return false;
            }
            try {
                MessageDigest sha1 = MessageDigest.getInstance("SHA-1");
                byte[] digest = sha1.digest((wsKey + WS_MAGIC).getBytes(StandardCharsets.US_ASCII));
                String accept = Base64.getEncoder().encodeToString(digest);
                String resp = "HTTP/1.1 101 Switching Protocols\r\n"
                        + "Upgrade: websocket\r\n"
                        + "Connection: Upgrade\r\n"
                        + "Sec-WebSocket-Accept: " + accept + "\r\n\r\n";
                out.write(resp.getBytes(StandardCharsets.US_ASCII));
                out.flush();
                return true;
            } catch (Exception e) {
                return false;
            }
        }

        private String readAsciiLine(DataInputStream in) throws IOException {
            StringBuilder sb = new StringBuilder();
            int prev = -1;
            int cur;
            while ((cur = in.read()) != -1) {
                if (cur == '\n') {
                    if (prev == '\r' && sb.length() > 0) {
                        sb.setLength(sb.length() - 1);
                    }
                    return sb.toString();
                }
                if (sb.length() >= MAX_LINE_LENGTH) {
                    throw new IOException("HTTP header line too long");
                }
                sb.append((char) cur);
                prev = cur;
            }
            return sb.length() == 0 ? null : sb.toString();
        }
    }
}
