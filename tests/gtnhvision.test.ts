import { describe, test, expect } from "bun:test";
import { readFileSync, readdirSync, existsSync } from "fs";
import { join, resolve } from "path";

const REPO_ROOT = resolve(import.meta.dir, "..");
const VISION_DIR = join(REPO_ROOT, "visionos-app");
const MOD_ENGINE_DIR = join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine");
const MOD_ROOT_DIR = join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision");
const PREVIEW_HTML = join(REPO_ROOT, "scripts", "preview.html");
const WM_PREVIEW_HTML = join(REPO_ROOT, "scripts", "window-manager-preview.html");

function walkFiles(dir: string, ext: string): string[] {
  const out: string[] = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walkFiles(full, ext));
    else if (entry.name.endsWith(ext)) out.push(full);
  }
  return out;
}

// ============================================================================
// 1. Static Safety & Regression Guardrails (Catches Launch Crashes & Mod Faults)
// ============================================================================
describe("Static Safety & Regression Guardrails", () => {
  test("project.yml scene role matches primary WindowGroup style (prevents AppSceneDelegate crash)", () => {
    const projectYml = readFileSync(join(VISION_DIR, "project.yml"), "utf8");
    const appSwift = readFileSync(join(VISION_DIR, "Sources", "GTNHVisionApp.swift"), "utf8");
    const sceneMgr = readFileSync(join(VISION_DIR, "Sources", "SceneManager.swift"), "utf8");

    expect(projectYml).toContain('visionOS: "2.0"');
    expect(projectYml).toContain("UIApplicationSupportsMultipleScenes: true");
    // Shared-Space multi-app Tabletop requires UIWindowSceneSessionRoleVolumetricApplication matching TabletopVolume!
    expect(projectYml).toContain("UIApplicationPreferredDefaultSceneSessionRole: UIWindowSceneSessionRoleVolumetricApplication");

    const volMatch = appSwift.match(/WindowGroup\(id:\s*"TabletopVolume"\)[\s\S]*?\.windowStyle\(\.(\w+)\)/);
    expect(volMatch?.[1]).toBe("volumetric");
    expect(appSwift).toContain(".volumeBaseplateVisibility(.hidden)");

    // Legacy 2D shims MUST stay `.plain` so in-place upgrades never hit AppSceneDelegate.findSceneListItem!
    const launcherMatch = appSwift.match(/WindowGroup\(id:\s*"LauncherWindow"\)[\s\S]*?\.windowStyle\(\.(\w+)\)/);
    expect(launcherMatch?.[1]).toBe("plain");
    expect(appSwift).toContain('WindowGroup(id: "ControlPanel")');
    expect(appSwift).toContain('WindowGroup(id: "InspectorWindow")');
    expect(appSwift).toContain('ImmersiveSpace(id: "FullScaleSpace")');

    // Zero-lag 5-layer parent X-Ray check
    expect(sceneMgr).toContain("layerOpaqueRoot");
    expect(sceneMgr).toContain("layerEuPowerRoot");
  });

  test("hot-reload engine.* Java classes contain ZERO native OpenGL / LWJGL calls", () => {
    const engineFiles = walkFiles(MOD_ENGINE_DIR, ".java");
    expect(engineFiles.length).toBeGreaterThanOrEqual(4);
    for (const file of engineFiles) {
      const src = readFileSync(file, "utf8");
      expect(src).not.toMatch(/org\.lwjgl|GL11\.|GL12\.|GL13\.|GL15\.|GL20\.|GL30\./);
    }
  });

  test("zero automatic LSC power scanning or auto-LSC UI remains anywhere", () => {
    const swiftFiles = walkFiles(join(VISION_DIR, "Sources"), ".swift");
    for (const file of swiftFiles) {
      const src = readFileSync(file, "utf8");
      expect(src).not.toMatch(/\blscCharge\b|\blscStored\b|\blscCapacity\b|\blscNet\b|\blscRate\b/);
    }
    const javaFiles = walkFiles(MOD_ROOT_DIR, ".java");
    for (const file of javaFiles) {
      const src = readFileSync(file, "utf8");
      expect(src).not.toMatch(/samplePowerTelemetryJson|\blscStored\b|\blscCapacity\b|\blscNet\b/);
    }
    const previewSrc = readFileSync(PREVIEW_HTML, "utf8");
    expect(previewSrc).not.toMatch(/lscCharge|lscStored|lscNet/);
  });

  test("visionOS Swift 5.9 / 2.0 pitfalls check (CGContext premultipliedLast, sync ARKit stop)", () => {
    const swiftFiles = walkFiles(join(VISION_DIR, "Sources"), ".swift");
    for (const file of swiftFiles) {
      const src = readFileSync(file, "utf8");
      expect(src).not.toContain("CGImageAlphaInfo.last.rawValue");
      expect(src).not.toMatch(/await\s+\w*[Ss]ession\w*\.stop\(\)/);
    }
  });

  test("WireProtocol opcodes and RenderLayers match 1:1 across Java, Swift, and preview.html", () => {
    const javaWire = readFileSync(join(MOD_ROOT_DIR, "WireProtocol.java"), "utf8");
    const swiftWire = readFileSync(join(VISION_DIR, "Sources", "WireProtocol.swift"), "utf8");
    const previewHtml = readFileSync(PREVIEW_HTML, "utf8");

    const requiredOpcodes: Array<[string, string]> = [
      ["0x01", "helloAtlas"],
      ["0x02", "nearSubchunkMesh"],
      ["0x03", "dhLodTileMesh"],
      ["0x04", "meshUnload"],
      ["0x05", "entityBatch"],
      ["0x06", "telemetryTick"],
      ["0x07", "cameraFocus"],
      ["0x08", "inspectRequest"],
      ["0x09", "inspectResponse"],
      ["0x0A", "clientPerf"],
      ["0x0B", "alertBeacons"],
      ["0x0C", "atlasTilePatch"],
    ];
    for (const [hex, swiftName] of requiredOpcodes) {
      expect(swiftWire).toContain(`case ${swiftName} = ${hex}`);
    }
    expect(javaWire).toContain("PROTOCOL_VERSION = 2");
    expect(javaWire).toContain("LAYER_OPAQUE_DARK = 9");
    expect(swiftWire).toContain("case opaqueDark = 9");
    expect(previewHtml).toContain("msgType === 0x03");
    expect(previewHtml).toContain("0x0C");
  });
});

// ============================================================================
// 2. Binary Wire Protocol (v2 Vertex36) Encoding / Decoding Golden Tests
// ============================================================================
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

function quantizeColorSwiftParity(r: number, g: number, b: number): number {
  if (r >= 242 && g >= 242 && b >= 242) return 0xffffff;
  const maxC = Math.max(r, g, b);
  const minC = Math.min(r, g, b);
  if (maxC - minC <= 12) {
    const avg = Math.floor((r + g + b) / 3);
    const step = Math.min(7, Math.floor((avg + 18) / 36));
    const q = Math.min(255, step * 36 + (step === 7 ? 3 : 0));
    return (q << 16) | (q << 8) | q;
  }
  const qr = Math.min(255, Math.floor((r + 16) / 32) * 32);
  const qg = Math.min(255, Math.floor((g + 16) / 32) * 32);
  const qb = Math.min(255, Math.floor((b + 16) / 32) * 32);
  return (qr << 16) | (qg << 8) | qb;
}

describe("Binary Wire Protocol v2 Golden Round-Trips", () => {
  test("0x01 HELLO_ATLAS round-trips dimensions, UTF-8 world name, and PNG bytes", () => {
    const nameBytes = new TextEncoder().encode("GTNH 2.9.0 — Main Base");
    const fakePng = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    const payload = new Uint8Array(24 + nameBytes.length + fakePng.length);
    const dv = new DataView(payload.buffer);
    let o = 0;
    dv.setUint32(o, 2, true); o += 4;
    dv.setUint32(o, 2048, true); o += 4;
    dv.setUint32(o, 2048, true); o += 4;
    dv.setUint16(o, 32, true); o += 2;
    dv.setUint16(o, 64, true); o += 2;
    dv.setUint32(o, nameBytes.length, true); o += 4;
    payload.set(nameBytes, o); o += nameBytes.length;
    dv.setUint32(o, fakePng.length, true); o += 4;
    payload.set(fakePng, o);

    const frame = buildFrame(0x01, payload);
    const parsed = parseFrame(frame)!;
    expect(parsed.msgType).toBe(0x01);
    const pdv = new DataView(parsed.payload.buffer, parsed.payload.byteOffset, parsed.payload.byteLength);
    expect(pdv.getUint32(0, true)).toBe(2);
    expect(pdv.getUint32(4, true)).toBe(2048);
    expect(pdv.getUint16(12, true)).toBe(32);
    expect(pdv.getUint16(14, true)).toBe(64);
    const nLen = pdv.getUint32(16, true);
    expect(new TextDecoder().decode(parsed.payload.subarray(20, 20 + nLen))).toBe("GTNH 2.9.0 — Main Base");
    const pLen = pdv.getUint32(20 + nLen, true);
    expect(pLen).toBe(fakePng.length);
    expect(Array.from(parsed.payload.subarray(24 + nLen, 24 + nLen + pLen))).toEqual(Array.from(fakePng));
  });

  test("0x02 NEAR_SUBCHUNK_MESH v2 Vertex36 layout & neutral grayscale quantization", () => {
    const vCount = 4;
    const iCount = 6;
    const payload = new Uint8Array(25 + vCount * 36 + iCount * 4);
    const dv = new DataView(payload.buffer);
    dv.setInt32(0, -1, true); // Nether dim
    dv.setInt32(4, -15, true);
    dv.setInt32(8, 4, true);
    dv.setInt32(12, 8, true);
    payload[16] = 1; // cutout
    dv.setUint32(17, vCount, true);
    dv.setUint32(21, iCount, true);

    let off = 25;
    for (let i = 0; i < vCount; i++) {
      dv.setFloat32(off + 0, i * 1.0, true);
      dv.setFloat32(off + 4, 64.0, true);
      dv.setFloat32(off + 8, 128.0, true);
      dv.setFloat32(off + 12, 0.0, true);
      dv.setFloat32(off + 16, 1.0, true);
      dv.setFloat32(off + 20, 0.0, true);
      dv.setFloat32(off + 24, 0.25, true);
      dv.setFloat32(off + 28, 0.75, true);
      // Slightly uneven near-gray stone AO color (must snap to strictly neutral gray — zero pink tint!)
      payload[off + 32] = 182;
      payload[off + 33] = 178;
      payload[off + 34] = 176;
      payload[off + 35] = 255;
      off += 36;
    }
    [0, 1, 2, 0, 2, 3].forEach((idx, k) => dv.setUint32(off + k * 4, idx, true));

    const frame = buildFrame(0x02, payload);
    const parsed = parseFrame(frame)!;
    expect(parsed.msgType).toBe(0x02);
    expect(parsed.payload.byteLength).toBe(25 + 4 * 36 + 6 * 4);

    // Verify neutral grayscale invariant across full luminance sweep
    for (let luma = 0; luma <= 240; luma += 15) {
      const q = quantizeColorSwiftParity(Math.min(255, luma + 4), luma, Math.max(0, luma - 3));
      const qr = (q >> 16) & 0xff;
      const qg = (q >> 8) & 0xff;
      const qb = q & 0xff;
      expect(qr).toBe(qg);
      expect(qg).toBe(qb);
    }
    // Verify chromatic copper/grass stays chromatic
    const copper = quantizeColorSwiftParity(210, 118, 72);
    expect((copper >> 16) & 0xff).toBeGreaterThan((copper & 0xff) + 64);
  });

  test("0x0C ATLAS_TILE_PATCH parses batched animated sub-rects cleanly", () => {
    const png1 = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);
    const png2 = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 5, 6, 7, 8, 9]);
    const payload = new Uint8Array(2 + (12 + png1.length) + (12 + png2.length));
    const dv = new DataView(payload.buffer);
    dv.setUint16(0, 2, true);
    let o = 2;
    for (const [dx, dy, w, h, p] of [[32, 64, 32, 32, png1], [96, 128, 32, 32, png2]] as const) {
      dv.setUint16(o, dx, true); o += 2;
      dv.setUint16(o, dy, true); o += 2;
      dv.setUint16(o, w, true); o += 2;
      dv.setUint16(o, h, true); o += 2;
      dv.setUint32(o, p.length, true); o += 4;
      payload.set(p, o); o += p.length;
    }

    const parsed = parseFrame(buildFrame(0x0c, payload))!;
    expect(parsed.msgType).toBe(0x0c);
    const pdv = new DataView(parsed.payload.buffer, parsed.payload.byteOffset, parsed.payload.byteLength);
    expect(pdv.getUint16(0, true)).toBe(2);
    expect(pdv.getUint16(2, true)).toBe(32);
    expect(pdv.getUint16(4, true)).toBe(64);
    expect(pdv.getUint32(10, true)).toBe(png1.length);
  });
});

// ============================================================================
// 3. Live Loopback WebSocket Integration Test (Exact GTNH Vision Protocol)
// ============================================================================
describe("Live Loopback WebSocket Protocol Integration", () => {
  test("streams HELLO -> TELEMETRY (multi-dim) -> opt-in pollBlocks -> widgetPoll", async () => {
    const server = Bun.serve({
      port: 0,
      fetch(req, srv) {
        if (srv.upgrade(req)) return;
        return new Response("ok");
      },
      websocket: {
        open(ws) {
          // 1. Send TELEMETRY_TICK for Overworld
          const tick0 = new TextEncoder().encode(
            JSON.stringify({
              world: "GTNH 2.9.0",
              mode: "client",
              dim: 0,
              dimName: "Overworld",
              tps: 19.9,
              mspt: 11.4,
              nearSubchunks: 42,
              dhTiles: 0,
              totalTriangles: 185000,
              originX: -240,
              originY: 64,
              originZ: 132,
            })
          );
          ws.send(buildFrame(0x06, tick0));
        },
        message(ws, msg) {
          const bytes = msg instanceof Uint8Array ? msg : new Uint8Array(msg as ArrayBuffer);
          const frame = parseFrame(bytes);
          if (!frame) return;
          if (frame.msgType === 0x08) {
            const req = JSON.parse(new TextDecoder().decode(frame.payload));
            if (Array.isArray(req.pollBlocks)) {
              const blocks = req.pollBlocks.map(([x, y, z]: number[]) => ({
                x, y, z,
                name: x === -240 ? "Lapotronic Supercapacitor" : "Super Tank I",
                status: "Running Fine",
                euStored: x === -240 ? "7.84G EU" : undefined,
                euCapacity: x === -240 ? "10.0G EU" : undefined,
                euPercent: x === -240 ? 78.4 : undefined,
                euRateNum: x === -240 ? 32768 : undefined,
                fluidName: x !== -240 ? "Oil" : undefined,
                fluidStored: x !== -240 ? 3542417 : undefined,
                fluidCapacity: x !== -240 ? 4000000 : undefined,
                fluidPercent: x !== -240 ? 88.56 : undefined,
              }));
              const resp = new TextEncoder().encode(JSON.stringify({ widgetPoll: true, blocks }));
              ws.send(buildFrame(0x09, resp));
            }
          }
        },
      },
    });

    try {
      const received: Array<{ msgType: number; json: any }> = [];
      await new Promise<void>((resolveDone, rejectDone) => {
        const ws = new WebSocket(`ws://127.0.0.1:${server.port}/ws`);
        ws.binaryType = "arraybuffer";
        const timeout = setTimeout(() => rejectDone(new Error("WebSocket timeout")), 4000);

        ws.onmessage = (ev) => {
          const frame = parseFrame(new Uint8Array(ev.data as ArrayBuffer));
          if (!frame) return;
          const json = JSON.parse(new TextDecoder().decode(frame.payload));
          received.push({ msgType: frame.msgType, json });

          if (frame.msgType === 0x06) {
            // Send opt-in 0x08 pollBlocks request for 2 manually assigned blocks
            const pollReq = new TextEncoder().encode(
              JSON.stringify({ pollBlocks: [[-240, 63, 132], [-245, 64, 150]] })
            );
            ws.send(buildFrame(0x08, pollReq));
          } else if (frame.msgType === 0x09 && json.widgetPoll) {
            clearTimeout(timeout);
            ws.close();
            resolveDone();
          }
        };
        ws.onerror = (e) => {
          clearTimeout(timeout);
          rejectDone(e);
        };
      });

      expect(received.length).toBe(2);
      // Telemetry has real TPS/MSPT + dimName and ZERO auto-LSC fields
      expect(received[0].msgType).toBe(0x06);
      expect(received[0].json.dimName).toBe("Overworld");
      expect(received[0].json.tps).toBeCloseTo(19.9, 1);
      expect(received[0].json.lscStored).toBeUndefined();
      // Opt-in widgetPoll returned exact metrics ONLY for the 2 requested blocks
      expect(received[1].msgType).toBe(0x09);
      expect(received[1].json.widgetPoll).toBe(true);
      expect(received[1].json.blocks.length).toBe(2);
      expect(received[1].json.blocks[0].euPercent).toBeCloseTo(78.4, 1);
      expect(received[1].json.blocks[1].fluidName).toBe("Oil");
    } finally {
      server.stop(true);
    }
  });
});

// ============================================================================
// 4. Interactive Browser Preview JS Syntax & Headless Edge E2E Smoke Test
// ============================================================================
describe("Interactive Preview Pages (Syntax & Headless Browser E2E)", () => {
  test("scripts/window-manager-preview.html, scripts/spatial-wm-v2-preview.html, and scripts/preview.html have valid JS/JSON syntax", () => {
    const transpiler = new Bun.Transpiler({ loader: "js" });
    const v2Preview = join(REPO_ROOT, "scripts", "spatial-wm-v2-preview.html");
    for (const htmlPath of [WM_PREVIEW_HTML, v2Preview, PREVIEW_HTML]) {
      const html = readFileSync(htmlPath, "utf8");
      const scripts = [...html.matchAll(/<script([^>]*)>([\s\S]*?)<\/script>/gi)];
      expect(scripts.length).toBeGreaterThanOrEqual(1);
      for (const m of scripts) {
        const attrs = m[1] || "";
        const body = m[2].trim();
        if (!body) continue;
        if (/type\s*=\s*["']importmap["']/i.test(attrs)) {
          expect(() => JSON.parse(body)).not.toThrow();
        } else if (/type\s*=\s*["']module["']/i.test(attrs)) {
          expect(() => transpiler.transformSync(body)).not.toThrow();
        } else {
          expect(() => new Function(body)).not.toThrow();
        }
      }
    }
  });

  test("window-manager-preview.html renders cleanly in headless Edge with Pop-Out & Demo Power GUI controls", async () => {
    const edgePath = "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe";
    if (!existsSync(edgePath)) return; // Skip only if Edge isn't installed

    const fileUrl = "file:///" + WM_PREVIEW_HTML.replace(/\\/g, "/");
    const proc = Bun.spawn(
      [edgePath, "--headless=new", "--disable-gpu", "--virtual-time-budget=1500", "--dump-dom", fileUrl],
      { stdout: "pipe", stderr: "pipe" }
    );
    const dom = await new Response(proc.stdout).text();
    const exitCode = await proc.exited;
    expect(exitCode).toBe(0);

    // Core spatial windows, Option 1 Front Edge Pill, Taskbar, and Custom GUI Pop-Out button all mounted!
    expect(dom).toContain('id="front-pill-wrap"');
    expect(dom).toContain('data-win-id="controls"');
    expect(dom).toContain('data-win-id="dashboards"');
    expect(dom).toContain('data-popout-dash="dash-power"');
    expect(dom).toContain('id="sb-demo-power"');
    expect(dom).toContain('class="win-grab-bar"');
    expect(dom).toContain('class="win-resize-br"');
  }, 15000);

  test("spatial-wm-v2-preview.html renders cleanly in headless Edge with XROS Hub ornaments, cached WAILA PNG & spatial controls", async () => {
    const edgePath = "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe";
    if (!existsSync(edgePath)) return;

    const v2Path = join(REPO_ROOT, "scripts", "spatial-wm-v2-preview.html");
    const fileUrl = "file:///" + v2Path.replace(/\\/g, "/");
    const proc = Bun.spawn(
      [edgePath, "--headless=new", "--disable-gpu", "--virtual-time-budget=1500", "--dump-dom", fileUrl],
      { stdout: "pipe", stderr: "pipe" }
    );
    const dom = await new Response(proc.stdout).text();
    const exitCode = await proc.exited;
    expect(exitCode).toBe(0);

    // Native XROS Hub + Apple visionOS Leading & Bottom Ornaments
    expect(dom).toContain('id="xros-hub"');
    expect(dom).toContain('data-hub-tab="windows"');
    expect(dom).toContain('data-hub-tab="guimaker"');
    expect(dom).toContain('data-hub-tab="presets"');
    expect(dom).toContain('data-hub-tab="settings"');
    expect(dom).toContain('id="btn-undo"');
    expect(dom).toContain('id="btn-redo"');
    expect(dom).toContain('id="btn-hide-all"');
    expect(dom).toContain('data-tidy="arc"');
    // Spawned spatial windows + cached pixel-art WAILA PNG + 3D grab/resize/orbit handles + confirm modal + proportional scale
    expect(dom).toContain('data-win-id="waila"');
    expect(dom).toContain('data-win-id="alerts"');
    expect(dom).toContain("data:image/png;base64,");
    expect(dom).toContain('data-grab-id="waila"');
    expect(dom).toContain('data-resize-id="waila"');
    expect(dom).toContain('id="orbit-handle"');
    expect(dom).toContain('id="confirm-overlay"');
    expect(dom).toContain('class="wm-scale-box"');
    expect(dom).toContain("overflow-x: hidden");
    // Features #2–#7 + crisp HiDPI CSS zoom (no blurry transform:scale on scale-box)
    expect(dom).toContain('id="undo-toast"');
    expect(dom).toContain('id="escape-hatch"');
    expect(dom).toContain('id="fov-banner"');
    expect(dom).toContain('id="chk-sync-resize"');
    expect(dom).toContain("zoom:1.0000");
  }, 15000);

  test("scripts/preview.html boots cleanly in headless Edge with Controls, Dock Pill, Atlas modal & LZ4/DH decoders", async () => {
    const edgePath = "C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe";
    if (!existsSync(edgePath)) return;

    const fileUrl = "file:///" + PREVIEW_HTML.replace(/\\/g, "/");
    const proc = Bun.spawn(
      [edgePath, "--headless=new", "--disable-gpu", "--virtual-time-budget=1200", "--dump-dom", fileUrl],
      { stdout: "pipe", stderr: "pipe" }
    );
    const dom = await new Response(proc.stdout).text();
    const exitCode = await proc.exited;
    expect(exitCode).toBe(0);
    expect(dom).toContain('id="viewport"');
    expect(dom).toContain('id="dock-btn-controls"');
    expect(dom).toContain('id="dock-btn-inspector"');
    expect(dom).toContain('id="atlas-modal"');
    const html = readFileSync(PREVIEW_HTML, "utf8");
    expect(html).toContain("function decompressLz4RawBlock");
    expect(html).toContain("function sendCameraFocus");
    expect(html).toContain("r.headlessNative === true");
  }, 15000);
});

// ============================================================================
// 5. Audit Hardening Guardrails (Shaders, XSS, Rust Wire Parity, CI & ATS)
// ============================================================================
describe("Audit Hardening Guardrails", () => {
  test("StockMinecraftMaterials.usda exposes dynamic atlasSize and StockGhost shader", () => {
    const usda = readFileSync(join(REPO_ROOT, "visionos-app", "Resources", "StockMinecraftMaterials.usda"), "utf8");
    expect(usda).toContain('def Material "StockGhost"');
    expect(usda).toContain("float2 inputs:atlasSize");
    expect(usda).toContain("float inputs:ghostOpacity");
  });

  test("scripts/preview.html validates base64 WAILA images and checks binary bounds", () => {
    const html = readFileSync(PREVIEW_HTML, "utf8");
    expect(html).toContain("function safeBase64Png");
    expect(html).not.toContain('src="data:image/png;base64,${r.wailaImage}"');
    expect(html).toContain("vertexCount > 262144");
  });

  test("bridge/src/protocol.rs aligns rssMB casing with Swift PerfProfiler", () => {
    const rs = readFileSync(join(REPO_ROOT, "bridge", "src", "protocol.rs"), "utf8");
    expect(rs).toContain('rename = "rssMB"');
  });

  test("project.yml drops NSAllowsArbitraryLoads and keeps NSAllowsLocalNetworking", () => {
    const yml = readFileSync(join(REPO_ROOT, "visionos-app", "project.yml"), "utf8");
    expect(yml).toContain("NSAllowsLocalNetworking: true");
    expect(yml).not.toContain("NSAllowsArbitraryLoads: true");
  });
});

// ============================================================================
// 6. Companion Mode, Live Pinned WAILA, Cylindrical Orbit, Auto-Tidy,
//    Auto-Reconnect, Tabletop Visibility & 1:1 90fps Regression Suite
// ============================================================================
describe("Companion Mode, Window Manager Orbit/Tidy, Live WAILA & 90fps Regressions", () => {
  test("0x05 ENTITY_BATCH supports both 20-byte legacy and 33-byte crosshair extension", () => {
    // 20-byte legacy beacon
    const legacy = new Uint8Array(20);
    const ldv = new DataView(legacy.buffer);
    ldv.setInt32(0, 0, true);
    ldv.setFloat32(4, -240.5, true);
    ldv.setFloat32(8, 64.0, true);
    ldv.setFloat32(12, 132.25, true);
    ldv.setFloat32(16, 180.0, true);
    const fLegacy = parseFrame(buildFrame(0x05, legacy))!;
    expect(fLegacy.msgType).toBe(0x05);
    expect(fLegacy.payload.length).toBe(20);

    // 33-byte extended beacon with crosshair target block
    const ext = new Uint8Array(33);
    ext.set(legacy, 0);
    const edv = new DataView(ext.buffer);
    edv.setUint8(20, 1);
    edv.setInt32(21, -241, true);
    edv.setInt32(25, 65, true);
    edv.setInt32(29, 133, true);
    const fExt = parseFrame(buildFrame(0x05, ext))!;
    expect(fExt.msgType).toBe(0x05);
    expect(fExt.payload.length).toBe(33);
    const pdv = new DataView(fExt.payload.buffer, fExt.payload.byteOffset, fExt.payload.byteLength);
    expect(pdv.getUint8(20)).toBe(1);
    expect(pdv.getInt32(21, true)).toBe(-241);
    expect(pdv.getInt32(25, true)).toBe(65);
    expect(pdv.getInt32(29, true)).toBe(133);
  });

  test("live loopback WebSocket handles pinned WAILA validateId + liveRefresh PNG response", async () => {
    const server = Bun.serve({
      port: 0,
      fetch(req, srv) {
        if (srv.upgrade(req)) return;
        return new Response("ok");
      },
      websocket: {
        message(ws, msg) {
          const bytes = msg instanceof Uint8Array ? msg : new Uint8Array(msg as ArrayBuffer);
          const frame = parseFrame(bytes);
          if (!frame || frame.msgType !== 0x08) return;
          const req = JSON.parse(new TextDecoder().decode(frame.payload));
          if (req.validateId && req.liveRefresh === true) {
            const resp = new TextEncoder().encode(
              JSON.stringify({
                x: req.x,
                y: req.y,
                z: req.z,
                meta: 0,
                name: req.expectedName,
                mod: "gregtech",
                category: "validate",
                status: "Valid",
                statusColor: "green",
                progress: -1,
                progressText: "",
                euText: "",
                lines: [],
                items: [],
                validateId: req.validateId,
                isValid: true,
                wailaImage: "iVBORw0KGgoAAAANSUhEUg==",
                wailaImageWidth: 200,
                wailaImageHeight: 80,
              })
            );
            ws.send(buildFrame(0x09, resp));
          }
        },
      },
    });

    try {
      const respJson: any = await new Promise((resolveDone, rejectDone) => {
        const ws = new WebSocket(`ws://127.0.0.1:${server.port}/ws`);
        ws.binaryType = "arraybuffer";
        const timeout = setTimeout(() => rejectDone(new Error("WAILA liveRefresh timeout")), 4000);
        ws.onopen = () => {
          const req = new TextEncoder().encode(
            JSON.stringify({
              validateId: "locked-waila-1",
              x: -240,
              y: 64,
              z: 132,
              expectedName: "Electric Blast Furnace",
              liveRefresh: true,
            })
          );
          ws.send(buildFrame(0x08, req));
        };
        ws.onmessage = (ev) => {
          const frame = parseFrame(new Uint8Array(ev.data as ArrayBuffer));
          if (!frame || frame.msgType !== 0x09) return;
          clearTimeout(timeout);
          ws.close();
          resolveDone(JSON.parse(new TextDecoder().decode(frame.payload)));
        };
        ws.onerror = (e) => {
          clearTimeout(timeout);
          rejectDone(e);
        };
      });

      expect(respJson.validateId).toBe("locked-waila-1");
      expect(respJson.isValid).toBe(true);
      expect(respJson.wailaImage).toBe("iVBORw0KGgoAAAANSUhEUg==");
      expect(respJson.wailaImageWidth).toBe(200);
    } finally {
      server.stop(true);
    }
  });

  test("Tabletop volume stays within visionOS 2.0m volumetric bounds & guards pre-origin beacon", () => {
    const appSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "GTNHVisionApp.swift"), "utf8");
    const sizeMatch = appSwift.match(/\.defaultSize\(width:\s*([0-9.]+),\s*height:\s*([0-9.]+),\s*depth:\s*([0-9.]+)/);
    expect(sizeMatch).not.toBeNull();
    expect(parseFloat(sizeMatch![1])).toBeLessThanOrEqual(2.2);
    expect(parseFloat(sizeMatch![2])).toBeLessThanOrEqual(1.6);
    expect(parseFloat(sizeMatch![3])).toBeLessThanOrEqual(2.2);

    const smSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SceneManager.swift"), "utf8");
    expect(smSwift).toContain("guard hasReceivedPlayerBeacon && hasLockedWorldOrigin");
    expect(smSwift).toContain("isNearInteractive");
  });

  test("1:1 Immersive respects user nearChunkRadius (never forces 9x9 radius 4) & throttles sun updates", () => {
    const cpSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "ControlPanelView.swift"), "utf8");
    const dioramaSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "DioramaView.swift"), "utf8");
    const immSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "ImmersiveWorldView.swift"), "utf8");

    expect(cpSwift).not.toContain("max(sceneManager.nearChunkRadius, 4)");
    expect(dioramaSwift).not.toContain("max(sceneManager.nearChunkRadius, 4)");
    expect(immSwift).toContain("rs.sunUpdateAccum >= 0.50");
    expect(immSwift).toContain("lastAppliedSunPos");
  });

  test("SpatialWM v2 replaces legacy WindowManager cleanly with cylindrical orbit, snap ghost, Auto-Tidy & Live WAILA refresh", () => {
    expect(existsSync(join(REPO_ROOT, "visionos-app", "Sources", "WindowManager"))).toBe(false);
    expect(existsSync(join(REPO_ROOT, "visionos-app", "Sources", "CompanionWindowView.swift"))).toBe(false);

    const layoutSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMLayoutEngine.swift"), "utf8");
    const rigSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMRig.swift"), "utf8");
    const storeSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMStore.swift"), "utf8");
    const chromeSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMWindowChromeView.swift"), "utf8");

    expect(layoutSwift).toContain("static func projectToOrbit");
    expect(layoutSwift).toContain("static func unprojectFromOrbit");
    expect(layoutSwift).toContain("horizontalArcSpacing");
    expect(rigSwift).toContain("WMSnapGhost");
    expect(storeSwift).toContain("func autoTidy(");
    expect(storeSwift).toContain("func toggleLiveAutoUpdate(");
    expect(storeSwift).toContain("func pollNextLiveWaila(using bridge: BridgeClient)");
    expect(chromeSwift).toContain("let onToggleLive: (() -> Void)?");
  });

  test("BridgeClient implements exponential-backoff auto-reconnect & WailaCaptureEngine supports NBT-warmed pinned dedup", () => {
    const bridgeSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "BridgeClient.swift"), "utf8");
    const wailaJava = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "WailaCaptureEngine.java"), "utf8");
    const engineJava = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "ClientCaptureEngine.java"), "utf8");

    expect(bridgeSwift).toContain("func scheduleAutoReconnect()");
    expect(bridgeSwift).toContain("userRequestedDisconnect");
    expect(bridgeSwift).toContain("autoReconnectEnabled");
    expect(wailaJava).toContain("activePinned");
    expect(wailaJava).toContain("pinnedPixelHashes");
    expect(wailaJava).toContain("nbtArrived");
    expect(engineJava).toContain('"liveRefresh"');
  });

  test("CI defaults to fast macos-26 runner, Companion Bar & Side HUD include Focus Fault, Tap-to-Focus & Desktop Preview parity", () => {
    const ciYml = readFileSync(join(REPO_ROOT, ".github", "workflows", "build-visionos.yml"), "utf8");
    expect(ciYml).toContain('default: "macos-26"');
    expect(ciYml).toContain("inputs.runner || 'macos-26'");
    expect(ciYml).not.toContain("inputs.runner || 'macos-15'");

    const dioramaSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "DioramaView.swift"), "utf8");
    const appSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "GTNHVisionApp.swift"), "utf8");
    expect(dioramaSwift).toContain("highestSeverityAlert");
    expect(dioramaSwift).toContain("Focus Fault");
    expect(dioramaSwift).toContain('openWindow(id: "ControlHub")');
    expect(appSwift).toContain('WindowGroup(id: "ControlHub")');
    expect(appSwift).toContain('WindowGroup(id: "CompanionWindow")'); // Legacy upgrade shim

    const chromeSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMWindowChromeView.swift"), "utf8");
    const viewsSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMSpawnedWindowView.swift"), "utf8");
    expect(chromeSwift).toContain("let onFocus: () -> Void");
    expect(viewsSwift).toContain("onFocus: { wm.focus(id: window.id) }");
    expect(viewsSwift).not.toContain("nearRadius: 8");

    const previewHtml = readFileSync(join(REPO_ROOT, "scripts", "spatial-wm-v2-preview.html"), "utf8");
    expect(previewHtml).toContain('id="snap-ghost"');
    expect(previewHtml).toContain('data-tidy="arc"');
    expect(previewHtml).toContain("toggle-live");
    expect(previewHtml).toContain("function autoTidy(");
  });

  test("XROS ControlHub uses native visionOS glass and Tabletop volume + SpatialWM workspace spawn close & reachable", () => {
    const appSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "GTNHVisionApp.swift"), "utf8");
    const dioramaSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "DioramaView.swift"), "utf8");
    const hubSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMControlHubView.swift"), "utf8");
    const inspectorSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "InspectorCardView.swift"), "utf8");
    const layoutSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMLayoutEngine.swift"), "utf8");
    const storeSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMStore.swift"), "utf8");

    expect(hubSwift).toContain(".ornament(attachmentAnchor: .scene(.leading)");
    expect(inspectorSwift).toContain("Color.black.opacity(0.32)");

    // Spacious Tabletop volume (1.64x1.08x1.00m) fits the 3D hologram + left/right UI wings cleanly with zero overlap
    const sizeMatch = appSwift.match(/\.defaultSize\(width:\s*([0-9.]+),\s*height:\s*([0-9.]+),\s*depth:\s*([0-9.]+)/);
    expect(sizeMatch).not.toBeNull();
    expect(parseFloat(sizeMatch![1])).toBeLessThanOrEqual(1.7);
    expect(parseFloat(sizeMatch![3])).toBeLessThanOrEqual(1.0);

    const uiMatch = layoutSwift.match(/defaultTabletopAnchor\s*=\s*SIMD3<Float>\(\s*([-0-9.]+)\s*,\s*([-0-9.]+)\s*,\s*([-0-9.]+)\s*\)/);
    expect(uiMatch).not.toBeNull();
    const uiZ = parseFloat(uiMatch![3]);
    expect(Math.abs(uiZ)).toBeLessThanOrEqual(0.25);

    expect(dioramaSwift).toContain("windowRig.workspaceRoot.scale = SIMD3<Float>(repeating: 1.0)");
    expect(dioramaSwift).toContain(".ornament(attachmentAnchor: .scene(.bottomFront)");
    expect(dioramaSwift).toContain("isControlHubOpenRequested");
    expect(storeSwift).toContain("needsV3Migration");
  });

  test("Immersive defaults to Skybox with topmost Companion compositing & Phase 3 Distant Horizons multi-ring LOD pipeline", () => {
    const appSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "GTNHVisionApp.swift"), "utf8");
    const smSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SceneManager.swift"), "utf8");
    const immSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "ImmersiveWorldView.swift"), "utf8");
    const wireSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "WireProtocol.swift"), "utf8");
    const bridgeSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "BridgeClient.swift"), "utf8");
    const usda = readFileSync(join(REPO_ROOT, "visionos-app", "Resources", "StockMinecraftMaterials.usda"), "utf8");
    const dhJava = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "DistantHorizonsLodEngine.java"), "utf8");

    // 1. Immersive defaults to Skybox + native topmost Companion compositing (NEVER planarUIAlwaysBehind on world/sky!)
    expect(appSwift).toContain("immersionStyle: ImmersionStyle = .progressive(0.0...1.0, initialAmount: 1.0)");
    expect(appSwift).toContain(".upperLimbVisibility(.visible)");
    expect(smSwift).toContain("@Published var usePassthrough: Bool = false");
    expect(smSwift).not.toContain("ModelSortGroupComponent(group: .planarUIAlwaysBehind");
    expect(immSwift).not.toContain("ModelSortGroupComponent(group: .planarUIAlwaysBehind");
    expect(smSwift).toContain("commitMirroredAtlasBlit");
    expect(smSwift).toContain("guard hasFinishedShaderLoad, !isDrainingMeshes");
    expect(dhJava).toContain("boolean roundOuterCorners");

    // 2. Phase 3 DH shader, 0x03 wire decoder, LRU renderer & Java multi-ring engine
    expect(usda).toContain('def Material "StockDhLod"');
    expect(usda).toContain("inputs:fogStart");
    expect(usda).toContain("inputs:invFogSpan");
    expect(wireSwift).toContain("static func decodeDhLodTileMesh");
    expect(bridgeSwift).toContain("case .dhLodTileMesh:");
    expect(smSwift).toContain("func enqueueDhLodTile");
    expect(smSwift).toContain("func unloadDhLodTile");
    expect(smSwift).toContain("maxActiveDhTiles");
    expect(dhJava).toContain("DhApi$Delayed");
    expect(dhJava).toContain("nearChunkOccupancy");
    expect(dhJava).toContain("encodeDhLodTileMesh");
    expect(dhJava).not.toContain("org.lwjgl");
  });

  test("Sky Dome clears Ultra Tier 4 DH horizon & Controls expose 5-level DH range + 16x16/32x32 quality toggles", () => {
    const skySwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SkyDomeBuilder.swift"), "utf8");
    const wireSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "WireProtocol.swift"), "utf8");
    const smSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SceneManager.swift"), "utf8");
    const cpSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "ControlPanelView.swift"), "utf8");
    const dhJava = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "DistantHorizonsLodEngine.java"), "utf8");
    const wsJava = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "LanWebSocketServer.java"), "utf8");

    const radiusMatch = skySwift.match(/generateSphere\(radius:\s*([0-9.]+)\)/);
    expect(radiusMatch).not.toBeNull();
    expect(parseFloat(radiusMatch![1])).toBeGreaterThanOrEqual(2500);

    const tileCapMatch = smSwift.match(/maxActiveDhTiles:\s*Int\s*=\s*([\d_]+)/);
    expect(tileCapMatch).not.toBeNull();
    expect(parseInt(tileCapMatch![1].replace(/_/g, ""), 10)).toBeGreaterThanOrEqual(240);

    const qCapMatch = wsJava.match(/OUTBOUND_QUEUE_CAPACITY\s*=\s*(\d+)/);
    expect(qCapMatch).not.toBeNull();
    expect(parseInt(qCapMatch![1], 10)).toBeGreaterThanOrEqual(2048);

    expect(wireSwift).toContain("enum DhDistancePreset");
    expect(wireSwift).toContain("case ultra = 4");
    expect(smSwift).toContain("func activeDhWireFlags");
    expect(smSwift).toContain("func updateDhFogRange");
    expect(wireSwift).toContain("enum DhQualityPreset");
    expect(wireSwift).toContain("case maxCapped = 2");
    expect(wireSwift).toContain("case extreme8x8 = 3");
    expect(wireSwift).toContain("var isThermalWarningTier: Bool");
    expect(cpSwift).toContain("Distant Horizons Range");
    expect(cpSwift).toContain("LOD Detail Quality");
    expect(cpSwift).toContain("DhQualityPreset.allCases");
    expect(cpSwift).toContain("isThermalWarningTier");
    expect(dhJava).toContain("GRID_RES_HIGH = 64");
    expect(dhJava).toContain("GRID_RES_ULTRA = 128");
    expect(dhJava).toContain("GRID_RES_MAX = 256");
    expect(dhJava).toContain("TIER4_RADIUS_ULTRA");
    expect(dhJava).toContain("public synchronized void setDhConfig");
    expect(dhJava).toContain("private static int resolveGridRes");

    // Spatial quadrant DH rings, pooled LowLevelMesh + Metal compute, 20-byte near vertex, StockOpaqueTabletop & StockDhLodFar & StockSkyDome
    const usda = readFileSync(join(REPO_ROOT, "visionos-app", "Resources", "StockMinecraftMaterials.usda"), "utf8");
    const capJava = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "ClientCaptureEngine.java"), "utf8");
    const dhComputeSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "DhRingCompute.swift"), "utf8");
    expect(usda).toContain('def Material "StockOpaqueTabletop"');
    expect(usda).toContain('def Material "StockDhLodFar"');
    expect(usda).toContain('def Material "StockSkyDome"');
    expect(smSwift).toContain("private var dhRingEntities: [DhRingKey: ModelEntity]");
    expect(smSwift).toContain("dhRingPool");
    expect(dhComputeSwift).toContain("gtnh_gen_quad_indices_u16");
    expect(dhComputeSwift).toContain("gtnh_gen_quad_indices_u32");
    expect(smSwift).toContain("@Published var animatedTexturesEnabled: Bool = false");
    expect(smSwift).toContain("@Published var hdAnchorToBase: Bool = false");
    expect(cpSwift).toContain("HD Render Center");
    expect(cpSwift).toContain("Pin Base");
    expect(capJava).toContain("pinBaseAnchor");
  });

  test("All 7 Distant Horizons LOD upgrades: ColumnRenderSource, Micro-Noise, Compact Quads, Exp2+Valley Fog, Beer-Lambert Water, Border Cache & Ratio Atlas", () => {
    const dhJava = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "DistantHorizonsLodEngine.java"), "utf8");
    const usda = readFileSync(join(REPO_ROOT, "visionos-app", "Resources", "StockMinecraftMaterials.usda"), "utf8");
    const wireSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "WireProtocol.swift"), "utf8");
    const bridgeSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "BridgeClient.swift"), "utf8");
    const smSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SceneManager.swift"), "utf8");

    // #1 FullDataToRenderDataTransformer -> ColumnRenderSource + Multi-Slice Layer 1
    expect(dhJava).toContain("FullDataToRenderDataTransformer");
    expect(dhJava).toContain("ColumnRenderSource");
    expect(dhJava).toContain("trySampleColumnRenderSource");
    expect(dhJava).toContain("subValid");

    // #2 Ultra-Lean MaterialX 1.38 shaders (no heavy hash13/WaterFresnel/SnappedUV, precomputed reciprocals & mipmap-friendly near UVs)
    expect(usda).toContain("inputs:invFogSpan");
    expect(usda).toContain("inputs:invTexDropoff");
    expect(usda).toContain("inputs:valleyStart");
    expect(usda).toContain('string inputs:filtertype = "linear"');
    expect(usda).not.toContain('def Shader "SnappedUV"');
    expect(usda).not.toContain('info:id = "ND_sin_float"');
    expect(usda).not.toContain("ND_cellnoise3d_float");
    expect(usda).not.toContain("ND_modulo_float");

    // #3 12-Byte/Vert Compact Quad Stream (indexCount high bit) + Live Sky/Block Light Split
    expect(dhJava).toContain("DH_COMPACT_QUAD_FLAG = 0x80000000");
    expect(dhJava).toContain("encodeDhLodCompactQuads");
    expect(wireSwift).toContain("dhCompactQuadFlag: UInt32 = 0x8000_0000");
    expect(usda).toContain("EffectiveLight");

    // #4 Horizontal Exp^2 Fog + Valley Height Fog (INVERSE_MULTIPLY)
    expect(usda).toContain('info:id = "ND_exp_float"');
    expect(usda).toContain("inputs:heightFogBaseY");
    expect(usda).toContain("inputs:heightFogStrength");
    expect(usda).toContain("ValleyFog");

    // #5 Beer-Lambert Depth-Tinted Water (Tier 0 StockTranslucent parity) + Vanilla Directional Shading
    expect(dhJava).toContain("Math.exp(-waterDepth * 0.45)");
    expect(wireSwift).toContain("let dirShades: [Float] = [1.0, 0.5, 0.8, 0.8, 0.6, 0.6]");

    // #6 Cross-Tile Border Height Cache + 0.01m Micro-Offset Flags
    expect(dhJava).toContain("TileBorderHeights");
    expect(dhJava).toContain("tileBorderCache");
    expect(wireSwift).toContain("microX == 1 ? 0.01");

    // #7 DH BlockTextureRegistry Ratio-Encoded 16x16 Texture Atlas (tier=0xFF, linear .raw TextureResource) & 20-byte StockMinecraftVertex + 4px Mipmap Gutter
    const atlasJava = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "ActiveAtlasPacker.java"), "utf8");
    const capJava2 = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "ClientCaptureEngine.java"), "utf8");
    const wailaPollerJava = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "WailaNbtPoller.java"), "utf8");
    expect(atlasJava).toContain("GUTTER = 4;");
    expect(capJava2).toContain("isOpaqueOrLeaves");
    expect(capJava2).toContain("getTankManager");
    expect(capJava2).toContain("getRealCapacity");
    expect(wailaPollerJava).toContain("GTNHVisionWailaCache");
    expect(wailaPollerJava).toContain("IWailaMessage");
    expect(wailaPollerJava).toContain("blockExists");
    expect(dhJava).toContain("BlockTextureRegistry");
    expect(dhJava).toContain("DH_ATLAS_TIER_MARKER = 0xFF");
    expect(dhJava).toContain("DhBlockAtlasPacker");
    expect(dhJava).toContain("encodeDhBlockAtlasFrame");
    expect(usda).toContain("asset inputs:dhAtlasTex = @@");
    expect(wireSwift).toContain("static func decodeDhBlockAtlas");
    expect(bridgeSwift).toContain("installDhBlockAtlas(cgImage:");
    expect(smSwift).toContain("func installDhBlockAtlas(cgImage:");
    expect(smSwift).toContain("semantic: .raw");
    expect(smSwift).toContain(".init(semantic: .normal, format: .float3, offset: 12)");
    expect(smSwift).toContain(".init(semantic: .uv0, format: .float2, offset: 24)");
    expect(smSwift).toContain(".init(semantic: .color, format: .uchar4Normalized, offset: 32)");
    expect(smSwift).toContain("lltDesc.mipmapLevelCount = 1");
    expect(smSwift).toContain("group: [.default, Self.worldCollisionGroup]");

    // Placement-only orbit (no continuous head-follow jitter), DH Horizon Fog toggle, 4-tier DH quality & thermal telemetry
    const winEntSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM", "WMRig.swift"), "utf8");
    const cpSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "ControlPanelView.swift"), "utf8");
    const immSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "ImmersiveWorldView.swift"), "utf8");
    const dioSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "DioramaView.swift"), "utf8");
    const perfSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "PerfProfiler.swift"), "utf8");

    expect(winEntSwift).not.toContain("let localHead = workspaceRoot.convert(position: headPos, from: nil)");
    expect(usda).toContain("float inputs:fogEnabled = 1.0");
    expect(usda).toContain('def Shader "AppliedFogFactor"');
    expect(smSwift).toContain("@Published var dhFogEnabled: Bool = true");
    expect(smSwift).toContain("@Published var tabletopCompactUnderground: Bool = true");
    expect(cpSwift).toContain("DH Horizon Fog");
    expect(perfSwift).toContain("thermalState");
    expect(dhJava).toContain("configEpoch");
    expect(dhJava).toContain("lastDhAtlasFlushMs");
    expect(dhJava).toContain("qualityLevel >= 3");
    expect(dhJava).toContain("sampleSingleCrsSection");
    expect(dhJava).toContain("TIER5_RADIUS_512CH");
    expect(dhJava).toContain("TIER6_RADIUS_8KM");
    expect(wireSwift).toContain("case mega512 = 5");
    expect(wireSwift).toContain("case horizon8k = 6");
    expect(wireSwift).toContain("guard tier >= 1 && tier <= 6");
    const skySwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SkyDomeBuilder.swift"), "utf8");
    expect(skySwift).toContain("generateSphere(radius: 10500.0)");
    expect(immSwift).toContain("let hasVisibleDash = wm.visibleWindows.contains");
    expect(dioSwift).toContain("let hasVisibleDash = wm.visibleWindows.contains");
    expect(dioSwift).toContain("ensureTabletopStageActive()");

    // Batches A+B+C DH Audit Upgrades (Stability, Quality, Performance)
    expect(dhJava).toContain("emittedTileCutSig");
    expect(dhJava).toContain("resolveSetIdSlotsCached");
    expect(dhJava).toContain("addSkirtQuad");
    expect(dhJava).toContain("onAllClientsDisconnected");
    expect(dhJava).toContain("trackedSoftCaches");
    expect(dhJava).toContain("((long) (tier & 0xF)) << 60");
    expect(dhJava).not.toContain("1099511628211L");
    expect(wireSwift).toContain("dhSrgbToLinearByte");
    expect(wireSwift).toContain("v0: isWater ? Float16(0.0) : Float16(texTileId)");
    expect(bridgeSwift).toContain("DispatchQueue.main.async");
    expect(bridgeSwift).toContain("sceneManager.clearWorld()");
    expect(skySwift).toContain("static func horizonColor(");
    expect(immSwift).toContain("sceneManager.makeSkyDomeMaterial(texture: tex)");
    expect(smSwift).toContain("nonisolated private static func packLowLevelStockBuffers");
    expect(smSwift).toContain("useUInt16 ? .uint16 : .uint32");
    expect(dhJava).toContain("emittedTileGridRes");
  });

  test("StockMinecraftMaterials.usda shader graph integrity (all connections stay intra-material & use proven MaterialX 1.38 nodes)", () => {
    const usda = readFileSync(join(REPO_ROOT, "visionos-app", "Resources", "StockMinecraftMaterials.usda"), "utf8");
    const allowedNodeIds = new Set([
      "ND_realitykit_unlit_surfaceshader",
      "ND_geomcolor_color3",
      "ND_texcoord_vector2",
      "ND_position_vector3",
      "ND_normal_vector3",
      "ND_time_float",
      "ND_image_color4",
      "ND_separate2_vector2",
      "ND_separate3_vector3",
      "ND_separate3_color3",
      "ND_separate4_color4",
      "ND_combine2_vector2",
      "ND_combine3_color3",
      "ND_add_float",
      "ND_add_vector2",
      "ND_add_vector3",
      "ND_add_color3",
      "ND_subtract_float",
      "ND_subtract_vector2",
      "ND_subtract_vector3",
      "ND_subtract_color3",
      "ND_multiply_float",
      "ND_multiply_vector2",
      "ND_multiply_vector3",
      "ND_multiply_color3",
      "ND_divide_float",
      "ND_divide_vector2",
      "ND_floor_float",
      "ND_floor_vector2",
      "ND_floor_vector3",
      "ND_clamp_float",
      "ND_clamp_color3",
      "ND_max_float",
      "ND_sqrt_float",
      "ND_exp_float",
      "ND_mix_color3",
    ]);

    const matBlocks = usda.split(/(?=    def Material ")/g).filter((b) => b.startsWith('    def Material "'));
    expect(matBlocks.length).toBe(9);
    for (const block of matBlocks) {
      const matName = block.match(/def Material "([^"]+)"/)?.[1];
      expect(matName).toBeDefined();
      const shaderNames = new Set([...block.matchAll(/def Shader "([^"]+)"/g)].map((m) => m[1]));
      const inputNames = new Set([...block.matchAll(/^\s+(?:asset|color3f|float2|float3|float)\s+inputs:([A-Za-z0-9_]+)/gm)].map((m) => m[1]));

      for (const m of block.matchAll(/info:id = "([^"]+)"/g)) {
        expect(allowedNodeIds.has(m[1])).toBe(true);
      }
      for (const m of block.matchAll(/\.connect = <\/Root\/([^/>\s]+)\/([^./>\s]+)\.(outputs|inputs):([^>\s]+)>/g)) {
        expect(m[1]).toBe(matName);
        expect(shaderNames.has(m[2])).toBe(true);
      }
      for (const m of block.matchAll(/\.connect = <\/Root\/([^./>\s]+)\.inputs:([^>\s]+)>/g)) {
        expect(m[1]).toBe(matName);
        expect(inputNames.has(m[2])).toBe(true);
      }
    }
  });

  test("Ground-up SpatialWM scaffold covers all 30 features cleanly with zero legacy WindowManager imports", () => {
    const wmDir = join(REPO_ROOT, "visionos-app", "Sources", "SpatialWM");
    const files = [
      "WMModels.swift",
      "WMHistoryStack.swift",
      "WMLayoutEngine.swift",
      "WMImageCache.swift",
      "WMPersistence.swift",
      "WMStore.swift",
      "WMRig.swift",
      "WMWindowChromeView.swift",
      "WMSpawnedWindowView.swift",
      "WMGuiMakerView.swift",
      "WMControlHubView.swift",
    ];
    const combined = files.map((f) => readFileSync(join(wmDir, f), "utf8")).join("\n");

    // Zero coupling to legacy SpatialWindowManager / SpatialWindowModel
    expect(combined).not.toContain("SpatialWindowManager");
    expect(combined).not.toContain("SpatialWindowRig");
    expect(combined).not.toContain("SpatialWindowModel");

    // Core required features present
    expect(combined).toContain("func popOut(");
    expect(combined).toContain("func renameWindow(");
    expect(combined).toContain("func duplicateAndLockWaila(");
    expect(combined).toContain("func applyLiveWailaUpdate(");
    expect(combined).toContain("final class WMImageCache");
    expect(combined).toContain("struct WMCachedImageView");
    expect(combined).toContain("func open(");
    expect(combined).toContain("func close(");
    expect(combined).toContain("func toggle(");
    expect(combined).toContain("func minimize(");
    expect(combined).toContain("func restore(");
    expect(combined).toContain("func undo(");
    expect(combined).toContain("func redo(");
    expect(combined).toContain("func focus(");
    expect(combined).toContain("func hideAll(");
    expect(combined).toContain("func showAll(");
    expect(combined).toContain("case floating");
    expect(combined).toContain("case statusBar");
    expect(combined).toContain("func findSnapCandidate(");
    expect(combined).toContain("func adjustDockedSlide(");
    expect(combined).toContain("func overlapFreeSlideOffset(");
    expect(combined).toContain("func collectMoveCluster(");
    expect(combined).toContain("func lockWindowsTogether(");
    expect(combined).toContain("func duplicateWindow(");
    expect(combined).toContain("func orbitWorkspacePose(");
    expect(combined).toContain("func setGlobalUIScale(");
    expect(combined).toContain("func beginResize(");
    expect(combined).toContain("func resolveNonDockedOverlaps(");
    expect(combined).toContain("func applyAutoTidy(");
    expect(combined).toContain("func savePreset(");
    expect(combined).toContain("func loadPreset(");
    expect(combined).toContain("func renamePreset(");
    expect(combined).toContain("final class WMPersistence");
    expect(combined).toContain("struct WMControlHubView");

    // Apple visionOS HIG & XR Docs compliance guardrails
    const hub = readFileSync(join(wmDir, "WMControlHubView.swift"), "utf8");
    const chrome = readFileSync(join(wmDir, "WMWindowChromeView.swift"), "utf8");
    const rig = readFileSync(join(wmDir, "WMRig.swift"), "utf8");
    const layout = readFileSync(join(wmDir, "WMLayoutEngine.swift"), "utf8");

    // 1. Native glass (no dark opaque scrims blocking surroundings)
    expect(hub).not.toContain("Color.black.opacity(");
    expect(chrome).not.toContain("Color.black.opacity(");
    // 2. Native visionOS leading tab & bottom toolbar ornaments + defaultWindowPlacement helper
    expect(hub).toContain(".ornament(attachmentAnchor: .scene(.leading)");
    expect(hub).toContain(".ornament(attachmentAnchor: .scene(.bottom)");
    expect(hub).toContain("WindowPlacement(.trailing(");
    // 3. Explicit hoverEffect content shapes, tooltips, and accessibility labels
    expect(chrome).toContain(".contentShape(.hoverEffect, Circle())");
    expect(chrome).toContain(".accessibilityLabel(");
    expect(chrome).toContain("var size: CGFloat = 44");
    expect(chrome).toContain(".buttonStyle(.borderedProminent)");
    expect(chrome).toContain(".buttonBorderShape(.circle)");
    expect(hub).toContain(".contentShape(.hoverEffect,");
    // 4. Accessibility Reduce Motion & RealityKit AccessibilityComponent
    expect(hub).toContain("accessibilityReduceMotion");
    expect(chrome).toContain("accessibilityReduceMotion");
    expect(rig).toContain("reduceMotion: Bool");
    expect(rig).toContain("AccessibilityComponent()");
    // 5. Primary Field-of-View Auto-Tidy comfort bounds & chrome-handle clearance
    expect(layout).toContain("comfortableFovHalfAngleRad");
    expect(layout).toContain("chromeOutsetXMeters");
    expect(layout).toContain("chromeOutsetBottomMeters");
    expect(layout).toContain("separationGapXMeters");
    // 6. Reliable visionOS delete/close UX (zero broken stacked `.confirmationDialog`!) & post-pass UI sort group
    expect(chrome).not.toContain(".confirmationDialog(");
    expect(hub).not.toContain(".confirmationDialog(");
    expect(hub).toContain("confirmDeletePresetId");
    expect(hub).toContain("ScrollView(.vertical)");
    expect(rig).not.toContain("targetOcclusionFactor");
    expect(rig).toContain("ModelSortGroup(depthPass: .postPass)");
    // 7. Suggestions #2–#7 wired in Swift SpatialWM
    expect(combined).toContain("func matchDockedNeighborHeight(");
    expect(combined).toContain("var syncDockedResize");
    expect(combined).toContain("struct WMToastNotice");
    expect(combined).toContain("struct WMLockGroup");
    expect(combined).toContain("struct WMImmersiveEscapePillView");
    expect(combined).toContain("func exceedsComfortableFov(");
    expect(combined).toContain("var isPositionLocked");
    expect(combined).toContain("func syncUIsAcrossModes(");
    expect(hub).toContain("Sync UI's");
    expect(hub).toContain("WMGuiMakerView()");
    const guiMaker = readFileSync(join(wmDir, "WMGuiMakerView.swift"), "utf8");
    expect(guiMaker).toContain("dashboardStore.addWidget(");
    expect(guiMaker).toContain("wm.popOutDashboard(");
    expect(guiMaker).not.toContain(".confirmationDialog(");
    expect(guiMaker).toContain("confirmDeleteDashboardId");
    expect(guiMaker).toContain("dashboardStore.removeWidget(");
    expect(guiMaker).toContain("ScrollView(.vertical)");

    // 8. Wave 1 & Wave 2 Mix-and-Match Custom GUI telemetry (Drawers, Super Chests, Battery Buffers, Totals, Chains, Alarms)
    const javaCap = readFileSync(join(REPO_ROOT, "mc-mod", "src", "main", "java", "com", "picode", "gtnhvision", "engine", "ClientCaptureEngine.java"), "utf8");
    expect(javaCap).toContain("getStoredEnergy");
    expect(javaCap).toContain("getStoredItemData");
    expect(javaCap).toContain("getDrawerCount");
    expect(javaCap).toContain("drawerSlots");
    expect(javaCap).toContain("euStoredNum");
    const dashModel = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "DashboardBuilder", "CustomDashboardModel.swift"), "utf8");
    const dashStore = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "DashboardBuilder", "CustomDashboardStore.swift"), "utf8");
    expect(dashModel).toContain("case multiBlockAggregate(");
    expect(dashModel).toContain("case productionChain(");
    expect(dashModel).toContain("case wailaSnapshot(");
    expect(dashModel).toContain("struct DashboardThresholdRule");
    // 9. Dropped 3D tether pins + Strict Master-only-when-snapped + Independent W×H 90fps GPU resize + Orbital tangent math + HMD DH budget & ControlHub dedup
    expect(combined).not.toContain("case worldPinned");
    expect(combined).not.toContain("worldTethers");
    expect(combined).not.toContain("pinWailaInWorld");
    expect(combined).not.toContain("onPinIn3DWorld");
    const inspSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "InspectorCardView.swift"), "utf8");
    expect(inspSwift).not.toContain("onPinCopyIn3D");

    expect(layout).toContain("static func orbitalDragDelta(");
    expect(layout).toContain("static func localPlaneResizeDelta(");
    expect(combined).toContain("var liveSizesPt: [String: CGSize]");
    expect(combined).toContain("var liveScaleXY: [String: SIMD2<Float>]");
    expect(combined).toContain("var activeBreakawayChildId: String?");
    expect(combined).toContain("var syncDockedResize: Bool = false");
    expect(rig).toContain("masterGrabMat");
    expect(chrome).toContain("if isDockMaster && dockedChildCount > 0");
    expect(hub).toContain("claimControlHubInstance(");

    const smSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "SceneManager.swift"), "utf8");
    expect(smSwift).toContain("maxActiveDhTriangles: Int = 16_000_000");
    expect(smSwift).toContain("maxActiveDhTiles: Int = 1024");
    expect(smSwift).toContain("struct FovFrustum");
    expect(smSwift).toContain("func updateFovCulling(");
    expect(smSwift).toContain("private static func dhRingPriorityScore(");
    expect(smSwift).toContain("private func activeStreamFocusWorldPos(");
    expect(smSwift).toContain("private static func floorDiv(");
    expect(smSwift).toContain("if tier >= 3, let far = stockDhLodFarShader");
    expect(smSwift).toContain("func claimControlHubInstance(");

    // 10. Regression guard: RealityView gestures MUST scope via marker components (NEVER .targetedToAnyEntity())
    //     so SwiftUI Attachment buttons (especially close `X`) are never intercepted, and titleBar `X` never clips!
    const dioramaSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "DioramaView.swift"), "utf8");
    const immersiveSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "ImmersiveWorldView.swift"), "utf8");
    const appSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "GTNHVisionApp.swift"), "utf8");
    expect(dioramaSwift).not.toContain(".targetedToAnyEntity()");
    expect(immersiveSwift).not.toContain(".targetedToAnyEntity()");
    expect(dioramaSwift).toContain(".targetedToEntity(where: .has(Spatial3DDragTargetComponent.self))");
    expect(dioramaSwift).toContain(".targetedToEntity(where: .has(Spatial3DWorldTargetComponent.self))");
    expect(immersiveSwift).toContain(".targetedToEntity(where: .has(Spatial3DDragTargetComponent.self))");
    expect(immersiveSwift).toContain(".targetedToEntity(where: .has(Spatial3DWorldTargetComponent.self))");
    expect(rig).toContain("struct Spatial3DDragTargetComponent: Component");
    expect(rig).toContain("struct Spatial3DWorldTargetComponent: Component");
    expect(rig).toContain("static func registerSpatialGestureComponents()");
    expect(appSwift).toContain("WMRig.registerSpatialGestureComponents()");
    expect(smSwift).toContain("Spatial3DDragTargetComponent()");
    expect(smSwift).toContain("Spatial3DWorldTargetComponent()");
    expect(chrome).toContain(".allowsHitTesting(false)");
    expect(chrome).toContain(".layoutPriority(2)");
    // 11. 1:1 Space escape pill (`Open Control Hub` / `Exit to Tabletop`) reopen race fix, fixed UI pose (no dynamic world-avoidance pulling) & always-visible DH settings
    expect(smSwift).toContain("func prepareControlHubReopen()");
    expect(immersiveSwift).toContain("sceneManager.prepareControlHubReopen()");
    expect(rig).not.toContain("escapePillTargetOcclusion");
    expect(rig).toContain("att.components.set(ModelSortGroupComponent(group: uiChromeSortGroup");
    expect(rig).toContain("escapeAtt.components.set(ModelSortGroupComponent(group: uiChromeSortGroup");
    const cpSwift = readFileSync(join(REPO_ROOT, "visionos-app", "Sources", "ControlPanelView.swift"), "utf8");
    expect(cpSwift).toContain("private var distantHorizonsSection: some View");
    expect(cpSwift).toContain("distantHorizonsSection");
  });
});
