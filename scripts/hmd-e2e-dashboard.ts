/**
 * Live Real-HMD E2E Diagnostics Receiver & Orca Embedded Browser Dashboard.
 *
 * Usage:
 *   bun scripts/hmd-e2e-dashboard.ts --port 8799 --out-dir <path> [--no-screenshots] [--timeout 120]
 *
 * - Listens on 0.0.0.0:<port> (no admin/UAC required on Windows)
 * - Receives POST /e2e JSON events directly from HeadsetE2EDriver.swift on Apple Vision Pro
 * - Captures `pymobiledevice3 developer dvt screenshot` synchronously on `kind === "snapshot"`
 * - Serves a live auto-updating diagnostics UI at http://127.0.0.1:<port>/ for Orca's browser tab
 * - Writes `live-diagnostics.jsonl` & `summary.json` into --out-dir and prints live logs to stdout
 */
import { appendFileSync, existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "fs";
import { basename, join } from "path";

const argv = process.argv.slice(2);
function getArg(name: string, fallback: string): string {
  const idx = argv.indexOf(name);
  return idx >= 0 && argv[idx + 1] ? argv[idx + 1] : fallback;
}
const PORT = Number(getArg("--port", "8799"));
const OUT_DIR = getArg("--out-dir", join(process.env.TEMP || ".", "gtnhvision_hmd_e2e_live"));
const TIMEOUT_SEC = Number(getArg("--timeout", "120"));
const NO_SCREENSHOTS = argv.includes("--no-screenshots");

mkdirSync(OUT_DIR, { recursive: true });
const LOG_PATH = join(OUT_DIR, "live-diagnostics.jsonl");
const SUMMARY_PATH = join(OUT_DIR, "summary.json");

interface StepEntry {
  step: string;
  status: string;
  detail: string;
  durationMs: number;
}

interface LogLine {
  time: string;
  kind: string;
  text: string;
  level: "info" | "pass" | "fail" | "warn";
}

const state = {
  status: "WAITING_FOR_HMD" as "WAITING_FOR_HMD" | "RUNNING" | "PASS" | "FAIL" | "TIMEOUT",
  startedAt: new Date().toISOString(),
  outDir: OUT_DIR,
  latest: {
    fps: 0,
    avgFrameMs: 0,
    p95FrameMs: 0,
    rssMB: 0,
    thermalState: "unknown",
    bridgeConnected: false,
    hostAddress: "",
    dimension: 0,
    entities: 0,
    triangles: 0,
    dhTiles: 0,
    dhTriangles: 0,
    xrayFilter: "Off",
    maxSubchunkY: 15,
    openWindows: 0,
    isImmersiveOpen: false,
  },
  steps: [] as StepEntry[],
  shots: [] as { name: string; file: string; ok: boolean }[],
  logs: [] as LogLine[],
  summary: null as any,
};

let shotIndex = 0;
let finished = false;
let exitCode = 2;

function ts(): string {
  return new Date().toISOString().substring(11, 23);
}

function addLog(kind: string, text: string, level: "info" | "pass" | "fail" | "warn" = "info") {
  const entry: LogLine = { time: ts(), kind, text, level };
  state.logs.push(entry);
  if (state.logs.length > 300) state.logs.shift();
  const tag = level === "pass" ? "PASS" : level === "fail" ? "FAIL" : level === "warn" ? "WARN" : "INFO";
  console.log(`[${entry.time}] [${tag}] [${kind}] ${text}`);
}

function upsertStep(step: string, status: string, detail: string, durationMs = 0) {
  const existing = state.steps.find((s) => s.step === step);
  if (existing) {
    existing.status = status;
    existing.detail = detail;
    existing.durationMs = durationMs;
  } else {
    state.steps.push({ step, status, detail, durationMs });
  }
}

async function captureScreenshot(name: string): Promise<{ file: string; ok: boolean }> {
  const safe = name.replace(/[^A-Za-z0-9_\-]/g, "_");
  const fileName = `step_${String(++shotIndex).padStart(2, "0")}_${safe}.png`;
  const fullPath = join(OUT_DIR, fileName);
  if (NO_SCREENSHOTS) {
    return { file: fileName, ok: false };
  }
  try {
    const proc = Bun.spawn(["pymobiledevice3", "developer", "dvt", "screenshot", fullPath, "--remotepairing"], {
      stdout: "pipe",
      stderr: "pipe",
    });
    await proc.exited;
    const ok = existsSync(fullPath) && statSync(fullPath).size > 0;
    return { file: fileName, ok };
  } catch {
    return { file: fileName, ok: false };
  }
}

function renderHtml(): string {
  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>GTNHVision — Live Real-HMD E2E Diagnostics</title>
<style>
  * { box-sizing: border-box; }
  body { margin: 0; padding: 18px 22px; background: #0d1017; color: #e6edf3; font-family: system-ui, -apple-system, Segoe UI, sans-serif; font-size: 13px; }
  .top { display: flex; align-items: center; justify-content: space-between; margin-bottom: 14px; gap: 12px; flex-wrap: wrap; }
  h1 { margin: 0; font-size: 17px; font-weight: 700; letter-spacing: -0.01em; }
  .pill { padding: 4px 10px; border-radius: 999px; font-family: ui-monospace, monospace; font-weight: 700; font-size: 12px; }
  .WAITING_FOR_HMD { background: #262c3a; color: #a5b4fc; }
  .RUNNING { background: #1d3a5f; color: #60a5fa; }
  .PASS { background: #123828; color: #34d399; }
  .FAIL, .TIMEOUT { background: #451a1f; color: #f87171; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(145px, 1fr)); gap: 10px; margin-bottom: 16px; }
  .card { background: #151a24; border: 1px solid #263042; border-radius: 10px; padding: 10px 12px; }
  .k { color: #8b98b1; font-size: 11px; text-transform: uppercase; letter-spacing: 0.04em; }
  .v { font-family: ui-monospace, monospace; font-size: 18px; font-weight: 700; margin-top: 3px; }
  .cols { display: grid; grid-template-columns: 1fr 1.2fr; gap: 14px; }
  @media (max-width: 900px) { .cols { grid-template-columns: 1fr; } }
  .panel { background: #151a24; border: 1px solid #263042; border-radius: 10px; padding: 12px 14px; }
  .panel h2 { margin: 0 0 10px 0; font-size: 13px; color: #cbd5e1; }
  table { width: 100%; border-collapse: collapse; font-size: 12px; }
  th, td { text-align: left; padding: 6px 6px; border-bottom: 1px solid #202838; }
  .st-PASS { color: #34d399; font-weight: 700; }
  .st-FAIL { color: #f87171; font-weight: 700; }
  .st-SKIP { color: #fbbf24; font-weight: 700; }
  .st-RUNNING { color: #60a5fa; font-weight: 700; }
  .logs { font-family: ui-monospace, Consolas, monospace; font-size: 11.5px; max-height: 360px; overflow-y: auto; line-height: 1.5; }
  .log-pass { color: #34d399; }
  .log-fail { color: #f87171; }
  .log-warn { color: #fbbf24; }
  .log-info { color: #cbd5e1; }
  .shots { display: grid; grid-template-columns: repeat(auto-fill, minmax(180px, 1fr)); gap: 10px; margin-top: 14px; }
  .shot { background: #151a24; border: 1px solid #263042; border-radius: 8px; overflow: hidden; }
  .shot img { width: 100%; display: block; background: #000; }
  .shot .cap { padding: 6px 8px; font-size: 11px; color: #94a3b8; font-family: ui-monospace, monospace; }
</style>
</head>
<body>
  <div class="top">
    <h1>GTNHVision — Live Apple Vision Pro E2E Diagnostics</h1>
    <span id="status" class="pill WAITING_FOR_HMD">WAITING_FOR_HMD</span>
  </div>
  <div class="grid" id="kpis"></div>
  <div class="cols">
    <div class="panel">
      <h2>E2E Steps</h2>
      <table><thead><tr><th>Step</th><th>Status</th><th>ms</th><th>Detail</th></tr></thead><tbody id="steps"></tbody></table>
    </div>
    <div class="panel">
      <h2>Live Diagnostics Log</h2>
      <div class="logs" id="logs"></div>
    </div>
  </div>
  <div class="shots" id="shots"></div>
<script>
async function poll() {
  try {
    const r = await fetch('/api/state');
    const s = await r.json();
    const st = document.getElementById('status');
    st.textContent = s.status;
    st.className = 'pill ' + s.status;
    const L = s.latest;
    const kpis = [
      ['FPS', L.fps.toFixed(1)],
      ['Frame ms', L.avgFrameMs.toFixed(2)],
      ['RSS MB', L.rssMB.toFixed(1) + ' / 1200'],
      ['Entities', L.entities],
      ['Triangles', L.triangles.toLocaleString()],
      ['DH Tiles', L.dhTiles + ' (' + L.dhTriangles.toLocaleString() + ')'],
      ['Bridge', L.bridgeConnected ? 'Connected' : 'Offline'],
      ['Mode', (L.isImmersiveOpen ? '1:1 Immersive' : 'Tabletop') + ' · Y≤' + L.maxSubchunkY],
    ];
    document.getElementById('kpis').innerHTML = kpis.map(([k,v]) =>
      '<div class="card"><div class="k">' + k + '</div><div class="v">' + v + '</div></div>'
    ).join('');
    document.getElementById('steps').innerHTML = s.steps.map(x =>
      '<tr><td>' + x.step + '</td><td class="st-' + x.status + '">' + x.status + '</td><td>' + (x.durationMs || '') + '</td><td>' + (x.detail || '') + '</td></tr>'
    ).join('');
    const logEl = document.getElementById('logs');
    logEl.innerHTML = s.logs.map(l =>
      '<div class="log-' + l.level + '">[' + l.time + '] [' + l.kind + '] ' + l.text.replace(/</g,'&lt;') + '</div>'
    ).join('');
    logEl.scrollTop = logEl.scrollHeight;
    document.getElementById('shots').innerHTML = s.shots.filter(x => x.ok).map(x =>
      '<div class="shot"><img src="/shots/' + encodeURIComponent(x.file) + '" /><div class="cap">' + x.name + '</div></div>'
    ).join('');
  } catch {}
}
poll();
setInterval(poll, 500);
</script>
</body>
</html>`;
}

const server = Bun.serve({
  hostname: "0.0.0.0",
  port: PORT,
  async fetch(req) {
    const url = new URL(req.url);
    if (req.method === "GET" && url.pathname === "/") {
      return new Response(renderHtml(), { headers: { "Content-Type": "text/html; charset=utf-8" } });
    }
    if (req.method === "GET" && url.pathname === "/api/state") {
      return Response.json(state);
    }
    if (req.method === "GET" && url.pathname.startsWith("/shots/")) {
      const file = basename(decodeURIComponent(url.pathname.slice(7)));
      const full = join(OUT_DIR, file);
      if (existsSync(full)) {
        return new Response(readFileSync(full), { headers: { "Content-Type": "image/png" } });
      }
      return new Response("Not found", { status: 404 });
    }
    if (req.method === "POST" && url.pathname === "/e2e") {
      try {
        const evt = (await req.json()) as any;
        appendFileSync(LOG_PATH, JSON.stringify(evt) + "\n", "utf8");

        // Update live telemetry gauges
        for (const k of [
          "fps", "avgFrameMs", "p95FrameMs", "rssMB", "thermalState",
          "bridgeConnected", "hostAddress", "dimension", "entities", "triangles",
          "dhTiles", "dhTriangles", "xrayFilter", "maxSubchunkY", "openWindows", "isImmersiveOpen"
        ]) {
          if (evt[k] !== undefined && evt[k] !== null) {
            (state.latest as any)[k] = evt[k];
          }
        }

        if (evt.kind === "start") {
          state.status = "RUNNING";
          addLog("start", `HMD connected -> ${evt.detail || ""}`, "info");
        } else if (evt.kind === "step_begin") {
          upsertStep(evt.step, "RUNNING", evt.detail || "", 0);
          addLog("step", `BEGIN ${evt.step} ${evt.detail || ""}`, "info");
        } else if (evt.kind === "step_end") {
          const st = evt.status || "PASS";
          upsertStep(evt.step, st, evt.detail || "", evt.durationMs || 0);
          const lvl = st === "PASS" ? "pass" : st === "FAIL" ? "fail" : "warn";
          addLog("step", `${st} ${evt.step} (${evt.durationMs || 0}ms) — ${evt.detail || ""}`, lvl);
        } else if (evt.kind === "perf") {
          addLog(
            "perf",
            `FPS=${Number(evt.fps || 0).toFixed(1)} frame=${Number(evt.avgFrameMs || 0).toFixed(2)}ms RSS=${Number(evt.rssMB || 0).toFixed(1)}MB ent=${evt.entities || 0} tris=${evt.triangles || 0} dh=${evt.dhTiles || 0} xray=${evt.xrayFilter || "Off"}`,
            "info"
          );
        } else if (evt.kind === "snapshot" && evt.snapshotName) {
          const res = await captureScreenshot(evt.snapshotName);
          state.shots.push({ name: evt.snapshotName, file: res.file, ok: res.ok });
          if (res.ok) {
            addLog("snapshot", `Captured ${res.file}`, "pass");
          } else if (!NO_SCREENSHOTS) {
            addLog("snapshot", `Screenshot unavailable for ${evt.snapshotName} (display asleep/locked)`, "warn");
          }
        } else if (evt.kind === "done") {
          state.summary = evt.summary || null;
          if (evt.summary) {
            writeFileSync(SUMMARY_PATH, JSON.stringify(evt.summary, null, 2), "utf8");
          }
          const pass = evt.status === "PASS";
          state.status = pass ? "PASS" : "FAIL";
          addLog("done", `${evt.status}: ${evt.detail || ""}`, pass ? "pass" : "fail");
          finished = true;
          exitCode = pass ? 0 : 2;
          setTimeout(() => {
            server.stop();
            process.exit(exitCode);
          }, 800);
        }
        return Response.json({ ok: true });
      } catch (err) {
        addLog("error", `Malformed /e2e payload: ${String(err)}`, "fail");
        return Response.json({ ok: false }, { status: 400 });
      }
    }
    return new Response("Not found", { status: 404 });
  },
});

addLog("server", `Live E2E dashboard ready at http://127.0.0.1:${PORT}/ (outDir=${OUT_DIR})`, "info");

setTimeout(() => {
  if (!finished) {
    state.status = "TIMEOUT";
    addLog("timeout", `No DONE event received within ${TIMEOUT_SEC}s`, "fail");
    server.stop();
    process.exit(3);
  }
}, TIMEOUT_SEC * 1000);
