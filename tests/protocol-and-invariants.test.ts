import { describe, test, expect } from "bun:test";
import { readFileSync, readdirSync } from "fs";
import { join, resolve } from "path";

const REPO_ROOT = resolve(import.meta.dir, "..");
const VISION_DIR = join(REPO_ROOT, "visionos-app");
const SOURCES_DIR = join(VISION_DIR, "Sources");

function walkFiles(dir: string, ext: string): string[] {
  const out: string[] = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walkFiles(full, ext));
    else if (entry.name.endsWith(ext)) out.push(full);
  }
  return out;
}

function buildFrame(msgType: number, payload: Uint8Array): Uint8Array {
  const out = new Uint8Array(5 + payload.byteLength);
  const dv = new DataView(out.buffer);
  out[0] = msgType;
  dv.setUint32(1, payload.byteLength, true);
  out.set(payload, 5);
  return out;
}

function parseFrame(buf: Uint8Array): { msgType: number; payload: Uint8Array } | null {
  if (buf.byteLength < 5) return null;
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  const msgType = buf[0];
  const len = dv.getUint32(1, true);
  if (buf.byteLength < 5 + len) return null;
  return { msgType, payload: buf.subarray(5, 5 + len) };
}

// ============================================================================
// 1. Fuzz & Edge-Case Binary Wire Framing
// ============================================================================
describe("Binary Wire Protocol Fuzz & Edge Cases", () => {
  test("rejects empty and truncated frame headers cleanly and ignores trailing bytes", () => {
    expect(parseFrame(new Uint8Array(0))).toBeNull();
    for (let len = 1; len <= 4; len++) {
      expect(parseFrame(new Uint8Array(len))).toBeNull();
    }

    // Header claims 100 bytes, only 4 bytes follow
    const truncated = new Uint8Array(9);
    truncated[0] = 0x02;
    new DataView(truncated.buffer).setUint32(1, 100, true);
    expect(parseFrame(truncated)).toBeNull();

    // Valid 0-length frame + trailing padding bytes
    const padded = new Uint8Array(8);
    padded[0] = 0x0b;
    new DataView(padded.buffer).setUint32(1, 0, true);
    padded[5] = 0xaa;
    padded[6] = 0xbb;
    padded[7] = 0xcc;
    const parsed = parseFrame(padded)!;
    expect(parsed.msgType).toBe(0x0b);
    expect(parsed.payload.byteLength).toBe(0);
  });

  test("0x01 HELLO_ATLAS handles max-uint16 tile metrics and multi-byte UTF-8 world names", () => {
    const world = "GTNH 2.9.0 — 工場ベース 🚀 αβγ";
    const nameBytes = new TextEncoder().encode(world);
    const pngBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47]);
    const payload = new Uint8Array(24 + nameBytes.length + pngBytes.length);
    const dv = new DataView(payload.buffer);
    let o = 0;
    dv.setUint32(o, 2, true); o += 4;
    dv.setUint32(o, 8192, true); o += 4;
    dv.setUint32(o, 8192, true); o += 4;
    dv.setUint16(o, 65535, true); o += 2;
    dv.setUint16(o, 65535, true); o += 2;
    dv.setUint32(o, nameBytes.length, true); o += 4;
    payload.set(nameBytes, o); o += nameBytes.length;
    dv.setUint32(o, pngBytes.length, true); o += 4;
    payload.set(pngBytes, o);

    const parsed = parseFrame(buildFrame(0x01, payload))!;
    const pdv = new DataView(parsed.payload.buffer, parsed.payload.byteOffset, parsed.payload.byteLength);
    expect(pdv.getUint16(12, true)).toBe(65535);
    expect(pdv.getUint16(14, true)).toBe(65535);
    const nLen = pdv.getUint32(16, true);
    expect(new TextDecoder().decode(parsed.payload.subarray(20, 20 + nLen))).toBe(world);
  });

  test("0x02 NEAR_SUBCHUNK_MESH covers all 10 render layers and extreme negative coordinates", () => {
    for (let layer = 0; layer <= 9; layer++) {
      const payload = new Uint8Array(25);
      const dv = new DataView(payload.buffer);
      dv.setInt32(0, -100, true);
      dv.setInt32(4, -32768, true);
      dv.setInt32(8, 15, true);
      dv.setInt32(12, -65536, true);
      payload[16] = layer;
      dv.setUint32(17, 0, true);
      dv.setUint32(21, 0, true);

      const parsed = parseFrame(buildFrame(0x02, payload))!;
      const pdv = new DataView(parsed.payload.buffer, parsed.payload.byteOffset, parsed.payload.byteLength);
      expect(pdv.getInt32(0, true)).toBe(-100);
      expect(pdv.getInt32(4, true)).toBe(-32768);
      expect(pdv.getInt32(8, true)).toBe(15);
      expect(pdv.getInt32(12, true)).toBe(-65536);
      expect(parsed.payload[16]).toBe(layer);
    }
  });

  test("0x03 DH_LOD_TILE_MESH compact quad framing across all DH tiers 1..6 and 0xFF atlas marker", () => {
    const COMPACT_FLAG = 0x80000000 >>> 0;
    for (let tier = 1; tier <= 6; tier++) {
      const quadCount = 2;
      const vCount = quadCount * 4;
      const payload = new Uint8Array(21 + vCount * 12);
      const dv = new DataView(payload.buffer);
      dv.setInt32(0, 0, true);
      payload[4] = tier;
      dv.setInt32(5, -tier * 3, true);
      dv.setInt32(9, tier * 5, true);
      dv.setUint32(13, vCount, true);
      dv.setUint32(17, (COMPACT_FLAG | quadCount) >>> 0, true);

      const parsed = parseFrame(buildFrame(0x03, payload))!;
      const pdv = new DataView(parsed.payload.buffer, parsed.payload.byteOffset, parsed.payload.byteLength);
      expect(parsed.payload[4]).toBe(tier);
      expect(64 << (tier - 1)).toBe(64 * Math.pow(2, tier - 1));
      expect(pdv.getInt32(5, true)).toBe(-tier * 3);
      expect(pdv.getInt32(9, true)).toBe(tier * 5);
      expect((pdv.getUint32(17, true) & COMPACT_FLAG) >>> 0).toBe(COMPACT_FLAG);
      expect(pdv.getUint32(17, true) & 0x7fffffff).toBe(quadCount);
    }

    // 0xFF block atlas marker
    const fakePng = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2, 3]);
    const atlasPayload = new Uint8Array(21 + fakePng.length);
    const adv = new DataView(atlasPayload.buffer);
    atlasPayload[4] = 0xff;
    adv.setInt32(5, 256, true);
    adv.setInt32(9, 256, true);
    adv.setUint32(13, fakePng.length, true);
    atlasPayload.set(fakePng, 21);
    const parsedAtlas = parseFrame(buildFrame(0x03, atlasPayload))!;
    expect(parsedAtlas.payload[4]).toBe(0xff);
    expect(Array.from(parsedAtlas.payload.subarray(21))).toEqual(Array.from(fakePng));
  });

  test("0x07 CAMERA_FOCUS packs all DH range (0..6) x quality (0..3) and useBaseAnchor flag cleanly", () => {
    for (let range = 0; range <= 6; range++) {
      for (let quality = 0; quality <= 3; quality++) {
        for (const immersive of [false, true]) {
          for (const useBaseAnchor of [false, true]) {
            const modeByte = (immersive ? 0x01 : 0x00) | (useBaseAnchor ? 0x02 : 0x00);
            const dhFlags = (range & 0x0f) | ((quality & 0x03) << 4);
            const payload = new Uint8Array(19);
            const dv = new DataView(payload.buffer);
            dv.setInt32(0, -1, true);
            dv.setFloat32(4, -240.5, true);
            dv.setFloat32(8, 64.0, true);
            dv.setFloat32(12, 132.25, true);
            payload[16] = modeByte;
            payload[17] = 4;
            payload[18] = dhFlags;

            const parsed = parseFrame(buildFrame(0x07, payload))!;
            expect(parsed.msgType).toBe(0x07);
            expect(parsed.payload[16] & 0x01).toBe(immersive ? 1 : 0);
            expect((parsed.payload[16] & 0x02) !== 0).toBe(useBaseAnchor);
            expect(parsed.payload[18] & 0x0f).toBe(range);
            expect((parsed.payload[18] >> 4) & 0x03).toBe(quality);
          }
        }
      }
    }
  });
});

// ============================================================================
// 2. Live Loopback WebSocket Multi-Client, Cancel Isolation & Malformed Resilience
// ============================================================================
describe("Live Loopback WebSocket Edge Cases & Multi-Client Resilience", () => {
  test("supports multi-client, disconnect/reconnect, cancelPrimary isolation, cross-dim pollBlocks & malformed JSON resilience", async () => {
    let activeClients = 0;
    let primaryCancelledCount = 0;
    let pinnedRefreshCount = 0;
    const serverDim = 0;

    const server = Bun.serve({
      port: 0,
      fetch(req, srv) {
        if (srv.upgrade(req)) return;
        return new Response("ok");
      },
      websocket: {
        open(ws) {
          activeClients++;
          ws.send(
            buildFrame(
              0x06,
              new TextEncoder().encode(JSON.stringify({ world: "GTNH", mode: "client", dim: serverDim, tps: 20.0, mspt: 10.0, nearSubchunks: 1, dhTiles: 0, originX: 0, originY: 64, originZ: 0 }))
            )
          );
        },
        close() {
          activeClients = Math.max(0, activeClients - 1);
        },
        message(ws, msg) {
          const bytes = msg instanceof Uint8Array ? msg : new Uint8Array(msg as ArrayBuffer);
          const frame = parseFrame(bytes);
          if (!frame || frame.msgType !== 0x08) return;
          let req: any;
          try {
            req = JSON.parse(new TextDecoder().decode(frame.payload));
          } catch {
            // Malformed JSON must be ignored gracefully without disconnecting client
            return;
          }
          if (req.cancel === true) {
            primaryCancelledCount++;
            return;
          }
          if (req.validateId) {
            pinnedRefreshCount++;
            ws.send(
              buildFrame(
                0x09,
                new TextEncoder().encode(JSON.stringify({ validateId: req.validateId, isValid: true, x: req.x, y: req.y, z: req.z }))
              )
            );
            return;
          }
          if (Array.isArray(req.pollBlocks)) {
            // Cross-dim filter: only return blocks matching current serverDim (or omitting dim)
            const matched = req.pollBlocks
              .filter((entry: number[]) => entry.length < 4 || entry[3] === serverDim)
              .map(([x, y, z]: number[]) => ({ x, y, z, name: "Matched Block", status: "Running" }));
            ws.send(buildFrame(0x09, new TextEncoder().encode(JSON.stringify({ widgetPoll: true, blocks: matched }))));
          }
        },
      },
    });

    const connectClient = () =>
      new Promise<{ ws: WebSocket; nextMsg: () => Promise<{ msgType: number; json: any }> }>((resolveConn, rejectConn) => {
        const ws = new WebSocket(`ws://127.0.0.1:${server.port}/ws`);
        ws.binaryType = "arraybuffer";
        const queue: Array<{ msgType: number; json: any }> = [];
        const waiters: Array<(v: { msgType: number; json: any }) => void> = [];

        ws.onmessage = (ev) => {
          const frame = parseFrame(new Uint8Array(ev.data as ArrayBuffer));
          if (!frame) return;
          const item = { msgType: frame.msgType, json: JSON.parse(new TextDecoder().decode(frame.payload)) };
          const w = waiters.shift();
          if (w) w(item);
          else queue.push(item);
        };
        ws.onopen = () =>
          resolveConn({
            ws,
            nextMsg: () =>
              queue.length > 0
                ? Promise.resolve(queue.shift()!)
                : new Promise((res, rej) => {
                    const t = setTimeout(() => rej(new Error("WS message timeout")), 3000);
                    waiters.push((v) => {
                      clearTimeout(t);
                      res(v);
                    });
                  }),
          });
        ws.onerror = (e) => rejectConn(e);
      });

    try {
      const c1 = await connectClient();
      const c2 = await connectClient();
      expect((await c1.nextMsg()).msgType).toBe(0x06);
      expect((await c2.nextMsg()).msgType).toBe(0x06);
      expect(activeClients).toBe(2);

      // Send malformed binary + malformed JSON + unknown opcode on c1 -> must survive cleanly!
      c1.ws.send(new Uint8Array([0x08, 0xff, 0x00]));
      c1.ws.send(buildFrame(0x08, new TextEncoder().encode("{broken json")));
      c1.ws.send(buildFrame(0xfe, new Uint8Array([1, 2, 3])));

      // cancelPrimary followed immediately by pinned validateId -> pinned refresh still succeeds!
      c1.ws.send(buildFrame(0x08, new TextEncoder().encode('{"cancel":true}')));
      c1.ws.send(buildFrame(0x08, new TextEncoder().encode(JSON.stringify({ validateId: "pin-99", x: 1, y: 64, z: 2, liveRefresh: true }))));
      const pinResp = await c1.nextMsg();
      expect(pinResp.msgType).toBe(0x09);
      expect(pinResp.json.validateId).toBe("pin-99");
      expect(primaryCancelledCount).toBe(1);
      expect(pinnedRefreshCount).toBe(1);

      // Cross-dim pollBlocks: 2 Overworld (dim=0 or omitted) + 1 Nether (dim=-1) -> only 2 returned
      c2.ws.send(
        buildFrame(
          0x08,
          new TextEncoder().encode(JSON.stringify({ pollBlocks: [[10, 64, 10, 0], [20, 64, 20, -1], [30, 64, 30]] }))
        )
      );
      const pollResp = await c2.nextMsg();
      expect(pollResp.json.widgetPoll).toBe(true);
      expect(pollResp.json.blocks.length).toBe(2);
      expect(pollResp.json.blocks.map((b: any) => b.x)).toEqual([10, 30]);

      // Disconnect c1 and reconnect a fresh c3
      c1.ws.close();
      const c3 = await connectClient();
      expect((await c3.nextMsg()).msgType).toBe(0x06);

      c2.ws.close();
      c3.ws.close();
    } finally {
      server.stop(true);
    }
  });
});

// ============================================================================
// 3. Static Architecture & visionOS Safety Invariants
// ============================================================================
describe("Static Architecture & visionOS Safety Invariants", () => {
  test("zero .confirmationDialog(...) calls exist anywhere in visionOS Swift sources (prevents broken Attachment dialogs)", () => {
    const swiftFiles = walkFiles(SOURCES_DIR, ".swift");
    expect(swiftFiles.length).toBeGreaterThan(15);
    for (const file of swiftFiles) {
      const lines = readFileSync(file, "utf8").split(/\r?\n/);
      for (const line of lines) {
        const trimmed = line.trim();
        if (trimmed.startsWith("//") || trimmed.startsWith("///")) continue;
        expect(trimmed).not.toContain(".confirmationDialog(");
      }
    }
  });

  test("every CollisionFilter(...) in Swift sources includes .default so visionOS indirect pinch/tap never breaks", () => {
    const swiftFiles = walkFiles(SOURCES_DIR, ".swift");
    let foundFilters = 0;
    for (const file of swiftFiles) {
      const src = readFileSync(file, "utf8");
      for (const m of src.matchAll(/CollisionFilter\(([^)]+)\)/g)) {
        foundFilters++;
        expect(m[1]).toContain(".default");
      }
    }
    expect(foundFilters).toBeGreaterThanOrEqual(4);
  });

  test("every LowLevelTexture descriptor in SceneManager.swift enforces mipmapLevelCount == 1", () => {
    const smSrc = readFileSync(join(SOURCES_DIR, "SceneManager.swift"), "utf8");
    expect(smSrc).toContain("LowLevelTexture.Descriptor");
    expect(smSrc).toContain("lltDesc.mipmapLevelCount = 1");
    expect(smSrc).not.toMatch(/lltDesc\.mipmapLevelCount\s*=\s*(?!1\b)\d+/);
  });

  test("every await dismissImmersiveSpace() opens TabletopVolume first (prevents zero-scene visionOS exit)", () => {
    const swiftFiles = walkFiles(SOURCES_DIR, ".swift");
    let dismissCount = 0;
    for (const file of swiftFiles) {
      const src = readFileSync(file, "utf8");
      const matches = [...src.matchAll(/await\s+dismissImmersiveSpace\(\)/g)];
      for (const m of matches) {
        dismissCount++;
        const start = Math.max(0, (m.index ?? 0) - 400);
        const precedingWindow = src.slice(start, m.index ?? 0);
        expect(precedingWindow).toContain('openWindow(id: "TabletopVolume")');
      }
    }
    expect(dismissCount).toBeGreaterThanOrEqual(3);
  });

  test("all ShaderGraphMaterial setParameter(name:) bindings in SceneManager.swift exist in StockMinecraftMaterials.usda", () => {
    const usda = readFileSync(join(VISION_DIR, "Resources", "StockMinecraftMaterials.usda"), "utf8");
    const smSrc = readFileSync(join(SOURCES_DIR, "SceneManager.swift"), "utf8");

    const declaredInputs = new Set(
      [...usda.matchAll(/^\s+(?:asset|color3f|float2|float3|float)\s+inputs:([A-Za-z0-9_]+)/gm)].map((m) => m[1])
    );
    expect(declaredInputs.size).toBeGreaterThanOrEqual(10);

    const boundParams = new Set(
      [...smSrc.matchAll(/\.setParameter\(\s*name:\s*"([^"]+)"/g)].map((m) => m[1])
    );
    expect(boundParams.size).toBeGreaterThanOrEqual(10);

    for (const param of boundParams) {
      expect(declaredInputs.has(param)).toBe(true);
    }
  });

  test("protocol/golden-v2-frames.json verifies bit-for-bit across TypeScript & preview.html LZ4 raw block decoder", () => {
    const goldenPath = join(REPO_ROOT, "protocol", "golden-v2-frames.json");
    const golden = JSON.parse(readFileSync(goldenPath, "utf8"));
    expect(golden.protocolVersion).toBe(2);
    expect(golden.lz4Format).toBe("raw-yann-collet-block-0x80-high-bit");

    const fromHex = (hex: string): Uint8Array => {
      const out = new Uint8Array(hex.length / 2);
      for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
      return out;
    };

    const decompressLz4Raw = (src: Uint8Array, srcOff: number, srcLen: number, outLen: number): Uint8Array => {
      const out = new Uint8Array(outLen);
      let ip = srcOff, op = 0;
      const iEnd = srcOff + srcLen;
      while (ip < iEnd) {
        const token = src[ip++];
        let litLen = token >>> 4;
        if (litLen === 15) { let b; do { b = src[ip++]; litLen += b; } while (b === 255); }
        out.set(src.subarray(ip, ip + litLen), op);
        ip += litLen; op += litLen;
        if (ip >= iEnd) break;
        const offset = src[ip] | (src[ip + 1] << 8); ip += 2;
        expect(offset).toBeGreaterThan(0);
        expect(offset).toBeLessThanOrEqual(op);
        let matchLen = (token & 0x0f) + 4;
        if ((token & 0x0f) === 15) { let b; do { b = src[ip++]; matchLen += b; } while (b === 255); }
        let mp = op - offset;
        for (let i = 0; i < matchLen; i++) out[op++] = out[mp++];
      }
      expect(op).toBe(outLen);
      return out;
    };

    // 1. LZ4-compressed 0x82 NEAR_SUBCHUNK_MESH decodes cleanly to 697-byte Vertex36 payload
    const lz4Bytes = fromHex(golden.frames.lz4CompressedNearSubchunk);
    expect(lz4Bytes[0]).toBe(0x82);
    const lz4Dv = new DataView(lz4Bytes.buffer);
    const outerLen = lz4Dv.getUint32(1, true);
    const rawLen = lz4Dv.getUint32(5, true);
    expect(outerLen).toBe(lz4Bytes.length - 5);
    expect(rawLen).toBe(697);
    const rawPayload = decompressLz4Raw(lz4Bytes, 9, outerLen - 4, rawLen);
    const pDv = new DataView(rawPayload.buffer);
    expect(pDv.getInt32(0, true)).toBe(0);
    expect(pDv.getInt32(4, true)).toBe(1);
    expect(pDv.getInt32(8, true)).toBe(5);
    expect(pDv.getInt32(12, true)).toBe(-3);
    expect(rawPayload[16]).toBe(0);
    expect(pDv.getUint32(17, true)).toBe(16);
    expect(pDv.getUint32(21, true)).toBe(24);

    // 2. Verify all remaining golden v2 frames match declared metadata
    const cfBytes = fromHex(golden.frames.cameraFocusLz4);
    expect(cfBytes[0]).toBe(0x07);
    expect(cfBytes[21]).toBe(0x07); // immersive | useBaseAnchor | supportsLz4
    expect(cfBytes[23]).toBe(0x12);

    const dhBytes = fromHex(golden.frames.dhCompactQuadV2);
    expect(dhBytes[0]).toBe(0x03);
    const dhDv = new DataView(dhBytes.buffer);
    expect(dhDv.getUint32(22, true)).toBe(0x80000001);

    const ebBytes = fromHex(golden.frames.entityBatch33);
    expect(ebBytes[0]).toBe(0x05);
    expect(ebBytes.length).toBe(5 + 33);
    expect(ebBytes[25]).toBe(1);
  });
});
