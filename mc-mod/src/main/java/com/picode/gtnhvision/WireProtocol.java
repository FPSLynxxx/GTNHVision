package com.picode.gtnhvision;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;

public final class WireProtocol {

    public static final int PROTOCOL_VERSION = 2; // v2 adds per-vertex RGBA8 color (Vertex36)

    public static final byte MSG_HELLO_ATLAS = 0x01;
    public static final byte MSG_NEAR_SUBCHUNK_MESH = 0x02;
    public static final byte MSG_DH_LOD_TILE_MESH = 0x03;
    public static final byte MSG_MESH_UNLOAD = 0x04;
    public static final byte MSG_ENTITY_BATCH = 0x05;
    public static final byte MSG_TELEMETRY_TICK = 0x06;
    public static final byte MSG_CAMERA_FOCUS = 0x07;
    public static final byte MSG_INSPECT_REQUEST = 0x08;
    public static final byte MSG_INSPECT_RESPONSE = 0x09;
    public static final byte MSG_CLIENT_PERF = 0x0A;
    public static final byte MSG_ALERT_BEACONS = 0x0B;
    public static final byte MSG_ATLAS_TILE_PATCH = 0x0C;

    public static final byte LAYER_OPAQUE = 0;
    public static final byte LAYER_CUTOUT = 1;
    public static final byte LAYER_TRANSLUCENT = 2;
    public static final byte LAYER_EU_POWER = 3;
    public static final byte LAYER_GT_PIPE = 4;
    public static final byte LAYER_AE2_NETWORK = 5;
    public static final byte LAYER_EMISSIVE = 6;
    public static final byte LAYER_OPAQUE_SHADED = 7;
    public static final byte LAYER_OPAQUE_TORCHLIT = 8;
    public static final byte LAYER_OPAQUE_DARK = 9;

    public static final int MODE_IMMERSIVE = 0x01;
    public static final int MODE_BASE_ANCHOR = 0x02;
    public static final int MODE_SUPPORTS_LZ4 = 0x04;

    private WireProtocol() {}

    public static byte[] compressWireFrame(byte[] rawFrame) {
        return Lz4FrameCodec.compressWireFrame(rawFrame);
    }

    public static byte[] decompressWireFrame(byte[] frame) {
        return Lz4FrameCodec.decompressWireFrame(frame);
    }

    public static byte[] encodeHelloAtlas(
            int atlasWidth,
            int atlasHeight,
            int tilePx,
            int tilesPerRow,
            String worldName,
            byte[] pngBytes) {
        byte[] nameBytes = worldName.getBytes(StandardCharsets.UTF_8);
        int payloadLen = 24 + nameBytes.length + pngBytes.length;
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_HELLO_ATLAS);
        buf.putInt(payloadLen);
        buf.putInt(PROTOCOL_VERSION);
        buf.putInt(atlasWidth);
        buf.putInt(atlasHeight);
        buf.putShort((short) tilePx);
        buf.putShort((short) tilesPerRow);
        buf.putInt(nameBytes.length);
        buf.put(nameBytes);
        buf.putInt(pngBytes.length);
        buf.put(pngBytes);
        return buf.array();
    }

    /**
     * Encodes a single 16x16x16 subchunk layer mesh (Protocol v2: Vertex36).
     * `vertices` contains `vertexCount * 8` floats: (px, py, pz, nx, ny, nz, u, v).
     * `colors` contains `vertexCount` packed RGBA8 ints (R in bits 0..7, G in 8..15, B in 16..23, A in 24..31).
     */
    public static byte[] encodeNearSubchunkMesh(
            int dim,
            int cx,
            int cy,
            int cz,
            byte layer,
            float[] vertices,
            int[] colors,
            int vertexCount,
            int[] indices,
            int indexCount) {
        int payloadLen = 25 + vertexCount * 36 + indexCount * 4;
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_NEAR_SUBCHUNK_MESH);
        buf.putInt(payloadLen);
        buf.putInt(dim);
        buf.putInt(cx);
        buf.putInt(cy);
        buf.putInt(cz);
        buf.put(layer);
        buf.putInt(vertexCount);
        buf.putInt(indexCount);
        for (int i = 0; i < vertexCount; i++) {
            int o = i * 8;
            buf.putFloat(vertices[o]);
            buf.putFloat(vertices[o + 1]);
            buf.putFloat(vertices[o + 2]);
            buf.putFloat(vertices[o + 3]);
            buf.putFloat(vertices[o + 4]);
            buf.putFloat(vertices[o + 5]);
            buf.putFloat(vertices[o + 6]);
            buf.putFloat(vertices[o + 7]);
            buf.putInt(colors[i]);
        }
        for (int i = 0; i < indexCount; i++) {
            buf.putInt(indices[i]);
        }
        return buf.array();
    }

    public static byte[] encodeMeshUnload(byte kind, int dim, int x, int yOrTier, int z) {
        int payloadLen = 17;
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_MESH_UNLOAD);
        buf.putInt(payloadLen);
        buf.put(kind);
        buf.putInt(dim);
        buf.putInt(x);
        buf.putInt(yOrTier);
        buf.putInt(z);
        return buf.array();
    }

    /**
     * Encodes a Phase 3 Distant Horizons coarse regional LOD tile (`0x03`, Vertex28: pos3 + norm3 + rgba8).
     */
    public static byte[] encodeDhLodTileMesh(
            int dim,
            byte tier,
            int rx,
            int rz,
            float[] posNorm,
            int[] colorsRgba,
            int vertexCount,
            int[] indices,
            int indexCount) {
        int payloadLen = 21 + vertexCount * 28 + indexCount * 4;
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_DH_LOD_TILE_MESH);
        buf.putInt(payloadLen);
        buf.putInt(dim);
        buf.put(tier);
        buf.putInt(rx);
        buf.putInt(rz);
        buf.putInt(vertexCount);
        buf.putInt(indexCount);
        for (int i = 0; i < vertexCount; i++) {
            int o = i * 6;
            buf.putFloat(posNorm[o]);
            buf.putFloat(posNorm[o + 1]);
            buf.putFloat(posNorm[o + 2]);
            buf.putFloat(posNorm[o + 3]);
            buf.putFloat(posNorm[o + 4]);
            buf.putFloat(posNorm[o + 5]);
            buf.putInt(colorsRgba[i]);
        }
        for (int i = 0; i < indexCount; i++) {
            buf.putInt(indices[i]);
        }
        return buf.array();
    }

    public static byte[] encodePlayerBeacon(int dim, float x, float y, float z, float yawDeg) {
        int payloadLen = 20;
        ByteBuffer buf = ByteBuffer.allocate(5 + payloadLen).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_ENTITY_BATCH);
        buf.putInt(payloadLen);
        buf.putInt(dim);
        buf.putFloat(x);
        buf.putFloat(y);
        buf.putFloat(z);
        buf.putFloat(yawDeg);
        return buf.array();
    }

    public static byte[] encodeTelemetryJson(String json) {
        byte[] bytes = json.getBytes(StandardCharsets.UTF_8);
        ByteBuffer buf = ByteBuffer.allocate(5 + bytes.length).order(ByteOrder.LITTLE_ENDIAN);
        buf.put(MSG_TELEMETRY_TICK);
        buf.putInt(bytes.length);
        buf.put(bytes);
        return buf.array();
    }
}
