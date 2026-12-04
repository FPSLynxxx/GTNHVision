package com.picode.gtnhvision;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.BufferedWriter;
import java.io.DataInputStream;
import java.io.File;
import java.io.FileWriter;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Base64;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArraySet;
import java.util.concurrent.atomic.AtomicBoolean;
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
    private static final long MAX_TELEMETRY_LOG_BYTES = 10L * 1024L * 1024L;

    private final int port;
    private final AtomicBoolean running = new AtomicBoolean(false);
    private volatile ServerSocket serverSocket;
    private volatile Thread acceptThread;

    private volatile byte[] cachedHelloAtlas;
    private final Map<String, byte[]> cachedSubchunks = new ConcurrentHashMap<>();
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
        for (ClientSession c : clients) {
            c.close();
        }
        clients.clear();
    }

    public boolean hasClients() {
        return !clients.isEmpty();
    }

    public int getCachedMeshCount() {
        return cachedSubchunks.size();
    }

    public void setHelloAtlas(byte[] frame) {
        this.cachedHelloAtlas = frame;
        for (ClientSession c : clients) {
            c.sendPriorityBinary(frame);
        }
    }

    public void putAndBroadcastSubchunk(String key, byte[] frame) {
        cachedSubchunks.put(key, frame);
        broadcast(frame);
    }

    public void removeAndBroadcastSubchunk(String key, byte[] clearOrUnloadFrame) {
        cachedSubchunks.remove(key);
        broadcast(clearOrUnloadFrame);
    }

    public void clearCache() {
        cachedSubchunks.clear();
    }

    public void broadcast(byte[] binaryFrame) {
        if (binaryFrame == null || clients.isEmpty()) {
            return;
        }
        for (ClientSession c : clients) {
            c.sendBinary(binaryFrame);
        }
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
                if (clients.size() >= MAX_CLIENTS) {
                    try { sock.close(); } catch (IOException ignored) {}
                    continue;
                }
                sock.setTcpNoDelay(true);
                ClientSession session = new ClientSession(sock);
                Thread t = new Thread(session::run, "GTNHVision-WS-Client-" + sock.getRemoteSocketAddress());
                t.setDaemon(true);
                t.start();
            }
        } catch (IOException e) {
            if (running.get()) {
                GTNHVisionMod.LOG.error("WebSocket accept loop error", e);
            }
        } finally {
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
            try (BufferedWriter bw = new BufferedWriter(new FileWriter(telemetryLogFile, true))) {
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
        private final ArrayBlockingQueue<OutboundFrame> outbound = new ArrayBlockingQueue<>(OUTBOUND_QUEUE_CAPACITY);
        private final AtomicBoolean closed = new AtomicBoolean(false);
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
                socket.setSoTimeout(0);

                // Start dedicated writer thread before enqueueing initial snapshot
                writerThread = new Thread(this::writeLoop, "GTNHVision-WS-Write-" + socket.getRemoteSocketAddress());
                writerThread.setDaemon(true);
                writerThread.start();

                // Enqueue initial atlas + cached meshes BEFORE registering in `clients` so live 0x0C patches
                // are strictly ordered AFTER 0x01 HELLO_ATLAS!
                byte[] atlas = cachedHelloAtlas;
                if (atlas != null) {
                    enqueueFrame(0x02, atlas, true);
                }
                for (byte[] mesh : cachedSubchunks.values()) {
                    enqueueFrame(0x02, mesh, false);
                }

                clients.add(this);
                GTNHVisionMod.LOG.info("Apple Vision Pro connected from {}", socket.getRemoteSocketAddress());

                // Read frames until closed
                while (running.get() && !closed.get() && !socket.isClosed()) {
                    int b0 = in.read();
                    if (b0 < 0) break;
                    int b1 = in.read();
                    if (b1 < 0) break;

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
                        enqueueFrame(0x0A, payload, false); // Pong routed safely through writer thread!
                    } else if (opcode == 0x02) {
                        handleIncomingBinary(payload);
                    }
                }
            } catch (IOException ignored) {
            } finally {
                clients.remove(this);
                close();
                GTNHVisionMod.LOG.info("Apple Vision Pro disconnected: {}", socket.getRemoteSocketAddress());
            }
        }

        private void writeLoop() {
            try {
                int unflushedBytes = 0;
                while (!closed.get() && !socket.isClosed()) {
                    OutboundFrame frame = outbound.take();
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
            OutboundFrame f = new OutboundFrame(opcode, payload, false);
            if (!outbound.offer(f)) {
                if (mustDeliver) {
                    outbound.clear();
                    if (!outbound.offer(f)) {
                        clients.remove(this);
                        close();
                    }
                } else {
                    // Drop oldest stale frame on mild backpressure; if still full, close stalled client
                    outbound.poll();
                    if (!outbound.offer(f)) {
                        clients.remove(this);
                        close();
                    }
                }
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
            outbound.clear();
            outbound.offer(OutboundFrame.POISON);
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
