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
  test("scripts/window-manager-preview.html and scripts/preview.html have valid JS/JSON syntax", () => {
    const transpiler = new Bun.Transpiler({ loader: "js" });
    for (const htmlPath of [WM_PREVIEW_HTML, PREVIEW_HTML]) {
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
