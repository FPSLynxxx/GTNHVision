package com.picode.gtnhvision;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.BufferedWriter;
import java.io.DataInputStream;
import java.io.File;
import java.io.FileWriter;
import java.io.IOException;
import java.io.OutputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Base64;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArraySet;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Consumer;

/**
 * Zero-dependency RFC 6455 binary WebSocket server for LAN streaming to Apple Vision Pro.
 */
public final class LanWebSocketServer {

    private static final String WS_MAGIC = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

    private final int port;
    private final AtomicBoolean running = new AtomicBoolean(false);
    private ServerSocket serverSocket;
    private Thread acceptThread;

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
        acceptThread = new Thread(this::acceptLoop, "GTNHVision-WS-Accept");
        acceptThread.setDaemon(true);
        acceptThread.start();
    }

    public void stop() {
        running.set(false);
        try {
            if (serverSocket != null) {
                serverSocket.close();
            }
        } catch (IOException ignored) {}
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
        broadcast(frame);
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
        try {
            serverSocket = new ServerSocket(port);
            GTNHVisionMod.LOG.info("GTNHVision WebSocket bridge listening on ws://0.0.0.0:{}/ws", port);
            while (running.get()) {
                Socket sock = serverSocket.accept();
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
            if (len > 0 && 5 + len <= data.length) {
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
            try (BufferedWriter bw = new BufferedWriter(new FileWriter(telemetryLogFile, true))) {
                bw.write(json);
                bw.newLine();
            }
        } catch (IOException ignored) {}
    }

    private final class ClientSession {
        private final Socket socket;
        private OutputStream out;

        ClientSession(Socket socket) {
            this.socket = socket;
        }

        void run() {
            try {
                DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
                out = new BufferedOutputStream(socket.getOutputStream());

                if (!performHandshake(in, out)) {
                    close();
                    return;
                }

                clients.add(this);
                GTNHVisionMod.LOG.info("Apple Vision Pro connected from {}", socket.getRemoteSocketAddress());

                // Send cached atlas + all cached meshes immediately
                byte[] atlas = cachedHelloAtlas;
                if (atlas != null) {
                    sendBinary(atlas);
                }
                for (byte[] mesh : cachedSubchunks.values()) {
                    sendBinary(mesh);
                }

                // Read frames until closed
                while (running.get() && !socket.isClosed()) {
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
                    if (payloadLen < 0 || payloadLen > 64L * 1024L * 1024L) {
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
                        sendRawFrame(0x0A, payload); // Pong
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

        synchronized void sendBinary(byte[] payload) {
            try {
                sendRawFrame(0x02, payload);
            } catch (IOException e) {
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
            out.flush();
        }

        void close() {
            try {
                socket.close();
            } catch (IOException ignored) {}
        }

        private boolean performHandshake(DataInputStream in, OutputStream out) throws IOException {
            StringBuilder headers = new StringBuilder();
            String wsKey = null;
            String line;
            while ((line = readAsciiLine(in)) != null && !line.isEmpty()) {
                headers.append(line).append('\n');
                if (line.regionMatches(true, 0, "Sec-WebSocket-Key:", 0, 18)) {
                    wsKey = line.substring(18).trim();
                }
            }
            if (wsKey == null) {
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
                sb.append((char) cur);
                prev = cur;
            }
            return sb.length() == 0 ? null : sb.toString();
        }
    }
}
