package com.picode.gtnhvision;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.BufferedWriter;
import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.File;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardOpenOption;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArraySet;
import java.util.concurrent.TimeUnit;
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

    public long getConnectionGeneration() {
        return totalConnections.get();
    }

    public int getCachedMeshCount() {
        return cachedSubchunks.size();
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
        if (msgType == WireProtocol.MSG_HELLO_ATLAS
                || msgType == WireProtocol.MSG_MESH_UNLOAD
                || msgType == WireProtocol.MSG_ATLAS_TILE_PATCH
                || msgType == WireProtocol.MSG_INSPECT_RESPONSE) {
            return true;
        }
        return msgType == WireProtocol.MSG_DH_LOD_TILE_MESH
                && payload.length >= 10
                && (payload[9] & 0xFF) == 0xFF;
    }

    private void acceptLoop() {
        ServerSocket ss = null;
        try {
            ss = new ServerSocket();
            ss.setReuseAddress(true);
            ss.bind(new InetSocketAddress(port));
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

    private void handleIncomingBinary(byte[] data) {
        if (data.length < 5) {
            return;
        }
        byte msgType = data[0];
        if (msgType == WireProtocol.MSG_CLIENT_PERF) {
            int len = (data[1] & 0xFF)
                    | ((data[2] & 0xFF) << 8)
                    | ((data[3] & 0xFF) << 16)
                    | ((data[4] & 0xFF) << 24);
            if (len > 0 && len <= data.length - 5) {
                String json = new String(data, 5, len, StandardCharsets.UTF_8);
                GTNHVisionMod.LOG.info("AVP Perf: {}", json);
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
        private final ArrayBlockingQueue<OutboundFrame> outbound = new ArrayBlockingQueue<>(OUTBOUND_QUEUE_CAPACITY);
        private final AtomicBoolean closed = new AtomicBoolean(false);
        private volatile long sessionId;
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

                // Atomically enqueue initial atlas + cached meshes AND register in `clients` under `membershipLock`
                // (strict lock order: membershipLock -> enqueueLock) so no setHelloAtlas/unload is missed and no
                // session can join after stop().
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
                            List<Map.Entry<String, byte[]>> sortedSubchunks = new ArrayList<>(cachedSubchunks.entrySet());
                            sortedSubchunks.sort((a, b) -> Long.compare(
                                    subchunkReplaySortKey(a.getKey(), fcx, fcy, fcz),
                                    subchunkReplaySortKey(b.getKey(), fcx, fcy, fcz)));
                            for (Map.Entry<String, byte[]> entry : sortedSubchunks) {
                                enqueueFrame(0x02, entry.getValue(), false);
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
                                handleIncomingBinary(payload);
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
                                handleIncomingBinary(assembled);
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

        private void writeLoop() {
            try {
                int unflushedBytes = 0;
                long lastPingMs = System.currentTimeMillis();
                while (!closed.get() && !socket.isClosed()) {
                    OutboundFrame frame = outbound.poll(1000L, TimeUnit.MILLISECONDS);
                    if (frame != null) {
                        if (frame.poison) {
                            break;
                        }
                        sendRawFrame(frame.opcode, frame.payload);
                        unflushedBytes += frame.payload.length;
                        if (outbound.isEmpty() || unflushedBytes >= 32768) {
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
            boolean nonDroppable = mustDeliver || isNonDroppableFrame(opcode, payload);
            boolean shouldClose = false;
            synchronized (enqueueLock) {
                if (closed.get()) return;
                if (!nonDroppable && outbound.size() >= DROPPABLE_HIGH_WATER) {
                    // Shed incoming droppable frame at high-water mark so stateful frames & head order stay intact
                    return;
                }
                OutboundFrame f = new OutboundFrame(opcode, payload, false);
                if (!outbound.offer(f)) {
                    if (nonDroppable) {
                        // Queue is completely full of non-droppable frames (stalled client): disconnect cleanly
                        shouldClose = true;
                    }
                }
            }
            if (shouldClose) {
                clients.remove(this);
                close();
            }
        }

        private void sendRawFrame(int opcode, byte[] payload) throws IOException {
            if (out == null || socket.isClosed()) return;
            out.write(0x80 | (opcode & 0x0F));
            int len = payload.length;
            if (len < 126) {
                out.write(len);
            } else if (len < 65536) {
                out.write(126);
                out.write((len >> 8) & 0xFF);
                out.write(len & 0xFF);
            } else {
                out.write(127);
                for (int shift = 56; shift >= 0; shift -= 8) {
                    out.write((int) (((long) len >>> shift) & 0xFF));
                }
            }
            out.write(payload);
        }

        void close() {
            if (!closed.compareAndSet(false, true)) return;
            synchronized (enqueueLock) {
                outbound.clear();
                outbound.offer(OutboundFrame.POISON);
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
