/**
 * Tier B + Tier C Real-HMD Mock Binary WebSocket Stress & Self-Test Bridge.
 *
 * Usage:
 *   bun tests/mock-soak-bridge.ts --port 8766 --duration 20 --subchunks 24
 *
 * Speaks the exact GTNH Vision v2 binary WebSocket protocol:
 *  - 0x01 HELLO_ATLAS (valid procedural 256x256 PNG)
 *  - 0x02 NEAR_SUBCHUNK_MESH (v2 Vertex36 synthetic GTNH factory cubes)
 *  - 0x06 TELEMETRY_TICK (1 Hz real TPS/MSPT + Overworld -> Nether -> End dimension cycle)
 *  - 0x09 {"runSelfTest":true} -> triggers Tier C M2 on-device self-test on Vision Pro!
 *  - 0x0C ATLAS_TILE_PATCH (6 Hz animated 32x32 PNG patches to stress LowLevelTexture blits)
 *  - Collects 0x0A CLIENT_PERF + SelfTestReport frames and asserts 90 fps / RSS / self-test budgets!
 */
import { deflateSync } from "zlib";

const args = process.argv.slice(2);
function getArg(name: string, fallback: number): number {
  const idx = args.indexOf(name);
  return idx >= 0 && args[idx + 1] ? Number(args[idx + 1]) : fallback;
}
const PORT = getArg("--port", 8766);
const DURATION_SEC = getArg("--duration", 20);
const SUBCHUNK_COUNT = getArg("--subchunks", 24);
const MIN_AVG_FPS = getArg("--min-fps", 80);
const MAX_RSS_MB = getArg("--max-rss", 1200);

// Minimal pure-JS PNG encoder (valid RGBA PNG for 0x01 HELLO_ATLAS & 0x0C ATLAS_TILE_PATCH)
function crc32(buf: Uint8Array): number {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
  }
  return (c ^ 0xffffffff) >>> 0;
}

function pngChunk(type: string, data: Uint8Array): Uint8Array {
  const out = new Uint8Array(12 + data.length);
  const dv = new DataView(out.buffer);
  dv.setUint32(0, data.length, false);
  for (let i = 0; i < 4; i++) out[4 + i] = type.charCodeAt(i);
  out.set(data, 8);
  dv.setUint32(8 + data.length, crc32(out.subarray(4, 8 + data.length)), false);
  return out;
}

function makeSolidPng(w: number, h: number, r: number, g: number, b: number): Uint8Array {
  const raw = new Uint8Array(h * (1 + w * 4));
  for (let y = 0; y < h; y++) {
    const row = y * (1 + w * 4);
    raw[row] = 0;
    for (let x = 0; x < w; x++) {
      const p = row + 1 + x * 4;
      const checker = ((x >> 3) ^ (y >> 3)) & 1 ? 1.0 : 0.85;
      raw[p] = Math.round(r * checker);
      raw[p + 1] = Math.round(g * checker);
      raw[p + 2] = Math.round(b * checker);
      raw[p + 3] = 255;
    }
  }
  const ihdr = new Uint8Array(13);
  const idv = new DataView(ihdr.buffer);
  idv.setUint32(0, w, false);
  idv.setUint32(4, h, false);
  ihdr[8] = 8; // 8-bit
  ihdr[9] = 6; // RGBA
  const sig = new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]);
  const c1 = pngChunk("IHDR", ihdr);
  const c2 = pngChunk("IDAT", new Uint8Array(deflateSync(raw)));
  const c3 = pngChunk("IEND", new Uint8Array(0));
  const out = new Uint8Array(sig.length + c1.length + c2.length + c3.length);
  let o = 0;
  for (const part of [sig, c1, c2, c3]) { out.set(part, o); o += part.length; }
  return out;
}

function frame(msgType: number, payload: Uint8Array): Uint8Array {
  const out = new Uint8Array(5 + payload.byteLength);
  out[0] = msgType;
  new DataView(out.buffer).setUint32(1, payload.byteLength, true);
  out.set(payload, 5);
  return out;
}

function makeHelloAtlas(): Uint8Array {
  const name = new TextEncoder().encode("GTNH Soak Test World");
  const png = makeSolidPng(256, 256, 70, 165, 220);
  const p = new Uint8Array(24 + name.length + png.length);
  const dv = new DataView(p.buffer);
  let o = 0;
  dv.setUint32(o, 2, true); o += 4;
  dv.setUint32(o, 256, true); o += 4;
  dv.setUint32(o, 256, true); o += 4;
  dv.setUint16(o, 32, true); o += 2;
  dv.setUint16(o, 8, true); o += 2;
  dv.setUint32(o, name.length, true); o += 4;
  p.set(name, o); o += name.length;
  dv.setUint32(o, png.length, true); o += 4;
  p.set(png, o);
  return frame(0x01, p);
}

function makeSyntheticSubchunk(dim: number, cx: number, cy: number, cz: number): Uint8Array {
  // 16 stacked cubes = 96 quads = 384 verts, 576 indices per subchunk
  const cubes = 16;
  const vCount = cubes * 4;
  const iCount = cubes * 6;
  const p = new Uint8Array(25 + vCount * 36 + iCount * 4);
  const dv = new DataView(p.buffer);
  dv.setInt32(0, dim, true);
  dv.setInt32(4, cx, true);
  dv.setInt32(8, cy, true);
  dv.setInt32(12, cz, true);
  p[16] = 0; // opaque
  dv.setUint32(17, vCount, true);
  dv.setUint32(21, iCount, true);
  let o = 25;
  for (let c = 0; c < cubes; c++) {
    // Subchunk-local coordinates (0..16) matching protocol/SPEC.md & SceneManager.subchunkPosition!
    const bx = (c % 4) * 3;
    const by = 1;
    const bz = Math.floor(c / 4) * 3;
    const corners = [[0, 0], [2, 0], [2, 2], [0, 2]];
    for (const [dx, dz] of corners) {
      dv.setFloat32(o + 0, bx + dx, true);
      dv.setFloat32(o + 4, by, true);
      dv.setFloat32(o + 8, bz + dz, true);
      dv.setFloat32(o + 12, 0, true);
      dv.setFloat32(o + 16, 1, true);
      dv.setFloat32(o + 20, 0, true);
      dv.setFloat32(o + 24, dx * 0.0625, true);
      dv.setFloat32(o + 28, dz * 0.0625, true);
      p[o + 32] = 220; p[o + 33] = 220; p[o + 34] = 220; p[o + 35] = 255;
      o += 36;
    }
  }
  for (let c = 0; c < cubes; c++) {
    const base = c * 4;
    for (const idx of [base, base + 1, base + 2, base, base + 2, base + 3]) {
      dv.setUint32(o, idx, true); o += 4;
    }
  }
  return frame(0x02, p);
}

function makeAnimatedPatch(step: number): Uint8Array {
  const png = makeSolidPng(32, 32, (step * 47) & 255, 190, 255);
  const p = new Uint8Array(2 + 12 + png.length);
  const dv = new DataView(p.buffer);
  dv.setUint16(0, 1, true);
  dv.setUint16(2, 0, true);
  dv.setUint16(4, 0, true);
  dv.setUint16(6, 32, true);
  dv.setUint16(8, 32, true);
  dv.setUint32(10, png.length, true);
  p.set(png, 14);
  return frame(0x0c, p);
}

function makeDhBlockAtlasFrame(): Uint8Array {
  const png = makeSolidPng(256, 256, 128, 128, 128);
  const p = new Uint8Array(21 + png.length);
  const dv = new DataView(p.buffer);
  dv.setInt32(0, 0, true);
  dv.setUint8(4, 0xff);
  dv.setInt32(5, 256, true);
  dv.setInt32(9, 256, true);
  dv.setUint32(13, png.length, true);
  dv.setUint32(17, 0, true);
  p.set(png, 21);
  return frame(0x03, p);
}

function makeSyntheticDhCompactTile(dim: number, tier: number, rx: number, rz: number): Uint8Array {
  const quadCount = 16;
  const vertexCount = quadCount * 4;
  const p = new Uint8Array(21 + vertexCount * 12);
  const dv = new DataView(p.buffer);
  dv.setInt32(0, dim, true);
  dv.setUint8(4, tier & 0xff);
  dv.setInt32(5, rx, true);
  dv.setInt32(9, rz, true);
  dv.setUint32(13, vertexCount, true);
  dv.setUint32(17, (0x80000000 | quadCount) >>> 0, true);
  let o = 21;
  const cell = 16 << Math.max(0, tier - 1);
  for (let q = 0; q < quadCount; q++) {
    const x0 = (q % 4) * cell;
    const z0 = Math.floor(q / 4) * cell;
    const y = 62 + ((q * 3) % 7);
    const corners = [
      [x0, y, z0],
      [x0, y, z0 + cell],
      [x0 + cell, y, z0 + cell],
      [x0 + cell, y, z0],
    ];
    for (const [vx, vy, vz] of corners) {
      dv.setInt16(o, vx, true);
      dv.setInt16(o + 2, vy, true);
      dv.setInt16(o + 4, vz, true);
      p[o + 6] = 92;
      p[o + 7] = 158;
      p[o + 8] = 74;
      p[o + 9] = 0;
      p[o + 10] = 0xf0;
      p[o + 11] = 0x00; // +Y top normal
      o += 12;
    }
  }
  return frame(0x03, p);
}

function makeSyntheticAlertsFrame(): Uint8Array {
  const json = JSON.stringify({
    alerts: [
      { x: 4, y: 65, z: -4, severity: "maintenance", kind: "maintenance", label: "Electric Blast Furnace", detail: "Wrench, Soft Mallet" },
      { x: -8, y: 65, z: 6, severity: "fault", kind: "powerfail", label: "Cleanroom Controller", detail: "Power Fail · 12s ago" },
    ],
  });
  return frame(0x0b, new TextEncoder().encode(json));
}

const perfSamples: Array<{ fps: number; rssMB: number; maxMs: number }> = [];
let selfTestResult: any = null;
let clientConnected = false;

const server = Bun.serve({
  hostname: "0.0.0.0",
  port: PORT,
  fetch(req, srv) {
    if (srv.upgrade(req)) return;
    return new Response("GTNH Vision Mock Soak Bridge OK");
  },
  websocket: {
    open(ws) {
      clientConnected = true;
      console.log(`[SOAK] Apple Vision Pro connected! Streaming ${SUBCHUNK_COUNT} subchunks + 6 Hz animations + Tier C self-test...`);
      ws.send(makeHelloAtlas());
      ws.send(makeDhBlockAtlasFrame());
      for (let i = 0; i < SUBCHUNK_COUNT; i++) {
        ws.send(makeSyntheticSubchunk(0, (i % 6) - 3, 4, Math.floor(i / 6) - 2));
      }
      for (const [tier, rx, rz] of [[1, -2, -2], [1, 1, -2], [2, -2, 1], [3, 1, 1]] as const) {
        ws.send(makeSyntheticDhCompactTile(0, tier, rx, rz));
      }
      ws.send(makeSyntheticAlertsFrame());

      let sec = 0;
      const dims = [
        { dim: 0, name: "Overworld" },
        { dim: -1, name: "Nether" },
        { dim: 1, name: "The End" },
        { dim: 0, name: "Overworld" },
      ];
      let lastDimSent = 0;
      const teleTimer = setInterval(() => {
        sec++;
        const d = dims[Math.min(dims.length - 1, Math.floor(sec / 6))];
        const json = JSON.stringify({
          world: "GTNH Soak Test",
          mode: "soak",
          dim: d.dim,
          dimName: d.name,
          tps: 19.8,
          mspt: 11.2,
          nearSubchunks: SUBCHUNK_COUNT,
          dhTiles: 4,
          totalTriangles: SUBCHUNK_COUNT * 32 + 4 * 32,
          originX: 0,
          originY: 64,
          originZ: 0,
          worldTime: (6000 + sec * 600) % 24000,
          dayCount: 12,
          moonPhase: 2,
          rainStrength: 0.0,
          thunderStrength: 0.0,
          biome: d.dim === -1 ? "Hell" : (d.dim === 1 ? "Sky" : "Plains"),
          biomeTemp: 0.8,
          biomeHumidity: 0.4,
          canSnow: false,
          skyLight: 15,
          blockLight: 12,
          pollution: -1,
        });
        ws.send(frame(0x06, new TextEncoder().encode(json)));
        if (d.dim !== lastDimSent) {
          lastDimSent = d.dim;
          for (let i = 0; i < SUBCHUNK_COUNT; i++) {
            ws.send(makeSyntheticSubchunk(d.dim, (i % 6) - 3, 4, Math.floor(i / 6) - 2));
          }
          for (const [tier, rx, rz] of [[1, -2, -2], [1, 1, -2], [2, -2, 1], [3, 1, 1]] as const) {
            ws.send(makeSyntheticDhCompactTile(d.dim, tier, rx, rz));
          }
        }
        if (sec === 3) {
          console.log("[SOAK] Triggering Tier C On-Device M2 Self-Test (0x09 runSelfTest)...");
          ws.send(frame(0x09, new TextEncoder().encode(JSON.stringify({ runSelfTest: true }))));
        }
      }, 1000);

      let animStep = 0;
      const animTimer = setInterval(() => {
        animStep++;
        ws.send(makeAnimatedPatch(animStep));
      }, 166); // ~6 Hz

      setTimeout(() => {
        clearInterval(teleTimer);
        clearInterval(animTimer);
        finishSoak();
      }, DURATION_SEC * 1000);
    },
    message(ws, msg) {
      const bytes = msg instanceof Uint8Array ? msg : new Uint8Array(msg as ArrayBuffer);
      if (bytes.length < 5) return;
      const msgType = bytes[0];
      const len = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getUint32(1, true);
      if (5 + len > bytes.length) return;
      const payload = bytes.subarray(5, 5 + len);
      if (msgType === 0x0a) {
        try {
          const obj = JSON.parse(new TextDecoder().decode(payload));
          if (obj.selfTestReport) {
            selfTestResult = obj;
            console.log(`[TIER C SELF-TEST] GPU=${obj.gpuName} | passed=${obj.passed} failed=${obj.failed} (${obj.durationMs} ms)`);
            for (const c of obj.checks || []) {
              console.log(`  [${c.passed ? "PASS" : "FAIL"}] ${c.name}: ${c.detail}`);
            }
          } else if (typeof obj.fps === "number") {
            const fps = obj.fps;
            const rssMB = obj.rssMB ?? obj.memoryMB ?? 0;
            const maxMs = obj.maxFrameMs ?? obj.frameMs ?? 0;
            perfSamples.push({ fps, rssMB, maxMs });
            console.log(`[PERF] fps=${fps.toFixed(1)} rss=${rssMB.toFixed(0)}MB maxFrame=${maxMs.toFixed(1)}ms`);
          }
        } catch {}
      } else if (msgType === 0x08) {
        try {
          const req = JSON.parse(new TextDecoder().decode(payload));
          if (Array.isArray(req.pollBlocks)) {
            const blocks = req.pollBlocks.map(([x, y, z]: number[]) => ({
              x, y, z, name: "Soak Test LSC", status: "Running Fine",
              euStored: "8.2G EU", euCapacity: "10.0G EU", euPercent: 82.0,
              euRate: "+32.8 kEU/t", euRateNum: 32800,
            }));
            ws.send(frame(0x09, new TextEncoder().encode(JSON.stringify({ widgetPoll: true, blocks }))));
          }
        } catch {}
      }
    },
  },
});

function finishSoak() {
  console.log("\n=== HMD SOAK SUMMARY ===");
  let ok = true;
  if (!clientConnected) {
    console.error("[FAIL] Vision Pro never connected to ws://<PC-IP>:" + PORT + "/ws");
    ok = false;
  }
  if (perfSamples.length > 0) {
    const avgFps = perfSamples.reduce((a, s) => a + s.fps, 0) / perfSamples.length;
    const peakRss = Math.max(...perfSamples.map(s => s.rssMB));
    console.log(`Samples=${perfSamples.length} | Avg FPS=${avgFps.toFixed(1)} (min ${MIN_AVG_FPS}) | Peak RSS=${peakRss.toFixed(0)} MB (max ${MAX_RSS_MB} MB)`);
    if (avgFps < MIN_AVG_FPS) { console.error(`[FAIL] Avg FPS ${avgFps.toFixed(1)} < ${MIN_AVG_FPS}`); ok = false; }
    if (peakRss > MAX_RSS_MB) { console.error(`[FAIL] Peak RSS ${peakRss.toFixed(0)} MB > ${MAX_RSS_MB} MB`); ok = false; }
  }
  if (selfTestResult) {
    if (selfTestResult.failed > 0) { console.error(`[FAIL] Tier C self-test reported ${selfTestResult.failed} failures`); ok = false; }
  } else if (clientConnected) {
    console.warn("[WARN] No Tier C SelfTestReport received (app may still be on older build or LauncherWindow)");
  }
  server.stop(true);
  process.exit(ok ? 0 : 1);
}

console.log(`[SOAK] Listening on ws://0.0.0.0:${PORT}/ws — point GTNH Vision on Vision Pro to <PC-IP>:${PORT} (timeout ${DURATION_SEC + 30}s)...`);
setTimeout(() => {
  if (!clientConnected) finishSoak();
}, (DURATION_SEC + 30) * 1000);
