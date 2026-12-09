# AGENTS.md — GTNH Vision Viewer (Apple Vision Pro)

This document defines the architecture, engineering constraints, performance budgets, and build/deployment rules for **GTNH Vision Viewer**: an interactive, real-time 3D spatial viewer for a locally hosted **GregTech: New Horizons (GTNH) 2.9.0** server on **Apple Vision Pro (visionOS 2.0)**, with full support for **Distant Horizons (DH)** far-field LOD rendering.

> **END-GOAL ARCHITECTURAL DIRECTIVE (MANDATORY):**
> The **end goal** of this project is to be **entirely a server-side mode** — **no Minecraft client required and ZERO rendering done on a Minecraft client**.
> All rendering, meshing, atlas baking, LOD compilation, and UI/tooltip/WAILA generation must run **either on the server/bridge host OR natively on the Apple Vision Pro (AVP)** — choosing whichever side has **less performance impact and makes the most architectural sense** for that workload (e.g., off-tick async chunk meshing, texture atlas baking, DH LOD generation, and raw machine/WAILA data extraction on the server/bridge host; native GPU rendering, shaders, lighting, spatial window management, and SwiftUI/Liquid Glass UI rendering on AVP).
> Any current Minecraft-client capture shim (`mc-mod/` `CLIENT` mode) is strictly a **temporary development/prototyping bridge** to be retired once full server-side parity is reached.

---

## 1. Project Context & Environment

- **Game / Modpack:** GregTech: New Horizons (**GTNH 2.9.0**), Minecraft `1.7.10` running on modern Java (LWJGL3ify / Java 17–25), with `EndlessIDs`, GregTech 5 Unofficial (GTNH fork), AE2, and the **Distant Horizons** 1.7.10 backport.
- **World Host:** Locally hosted GTNH 2.9.0 server (Crafty-4) at `K:\crafty-4\servers\27ec32fc-7049-4caa-8141-7f5a8ffc0630`.
  - **STRICT READ-ONLY SAFETY RULE:** **NEVER** modify, write, or delete any file inside `K:\crafty-4\servers\27ec32fc-7049-4caa-8141-7f5a8ffc0630` without first asking the user and receiving explicit permission. All `bridge/` reads (`level.dat`, `.mca`, `mods/*.jar`, `DistantHorizons.sqlite`) must open files strictly **read-only**.
- **GTNH 2.9.0 Client Instance (Temporary Dev Prototype Bridge Only):** `C:\Users\refle\AppData\Roaming\PrismLauncher\instances\GT_New_Horizons_2.9.0_Java_17-26(1)\.minecraft\mods\gtnhvision.jar` (telemetry logs write to `...\logs\gtnh-vision-telemetry.jsonl`). *Transitional only — the target architecture eliminates the Minecraft client completely.*
- **Target Device:** Apple Vision Pro (`visionOS 2.0`, `arm64`, `RealityDevice14,1`) — 90 Hz stereo rendering.
- **Dev & Deploy Pipeline (No Mac, No Paid Apple Developer Account):**
  - **Code & Bridge Host:** Windows (PowerShell 5.1).
  - **visionOS Cloud Build:** GitHub Actions on **`macos-26`** (Apple Silicon default, with `macos-15` fallback) using XcodeGen (`project.yml`) → unsigned `.ipa`.
  - **Signing:** Local free Apple ID signing via `plumesign.exe` (7-day cert refresh; max 3 active sideloaded apps per free team).
  - **Deployment:** Wireless Wi-Fi in-place install via `pymobiledevice3 --remotepairing`.

---

## 2. System Architecture

The repository is split into three cleanly decoupled components sharing a compact binary WebSocket protocol. **Target deployment is 100% server-side + Apple Vision Pro (zero client-side Minecraft rendering):** every rendering/compute responsibility belongs on either the **server/bridge host** (off-tick background threads) or **Apple Vision Pro** (M2 GPU / native SwiftUI & RealityKit), whichever minimizes performance impact and fits the workload cleanly.

```text
GTNHVision/
├── AGENTS.md                 # This specification
├── protocol/                 # Shared binary wire format spec (SPEC.md)
├── mc-mod/                   # Forge 1.7.10 mod (GTNH 2.9.0; client capture bridge -> target pure server-side)
├── bridge/                   # Rust off-tick async mesher, .jar texture atlas baker & DH LOD reader
├── visionos-app/             # Native SwiftUI + RealityKit visionOS 2.0 app (XcodeGen)
├── scripts/                  # Build, deploy, hot-reload, preview HTML & HMD E2E/soak test harnesses
└── tests/                    # Cross-stack TypeScript protocol/invariant tests & mock soak bridge
```

### Component Responsibilities

1. **`server-mod/` (Forge 1.7.10, Server-Side Only)**
   - Hooks into `WorldServer` to snapshot near-field chunks (`EndlessIDs` block IDs + metadata), `IGregTechTileEntity` state (`mID`, facing, active state, covers, EU/t, recipe progress), AE2/GT pipe connection bitmasks, live block deltas, player transforms, and server TPS.
   - **Zero Tick-Thread Blocking Rule:** The server tick thread (`50 ms` budget) must **never** perform meshing, compression, texture lookups, or network serialization. Copy immutable raw chunk/delta snapshots in `< 1 ms` onto a lock-free ring buffer consumed by background worker threads (or stream raw snapshots over local IPC/loopback to `bridge/`).
2. **`bridge/` (Windows / Server Host Daemon — Rust or Java Worker)**
   - **Texture Atlas Baker:** Scans GTNH 2.9.0 `mods/*.jar` once at startup (cached by modpack hash), extracts block/machine textures, applies GregTech material color tints, and packs them into a **nearest-neighbor 4× upscaled atlas** (`64×64` per tile in a `4096×4096` PNG/KTX2 = 4,096 crisp modded block faces) so RealityKit renders razor-sharp pixel art without linear blur.
   - **Near-Field Greedy Mesher:** Compiles `16×16×16` subchunks into indexed binary meshes with face culling, greedy quad merging, and infrastructure layer tags (`opaque`, `cutout`, `translucent`, `eu_cable`, `pipe`, `ae2`).
   - **Distant Horizons (DH) LOD Mesher:** Reads DH quadtree LODs (via DH's in-process API or **read-only SQLite WAL mode** on `DistantHorizons.sqlite`) and compiles coarse **untextured, vertex-colored** LOD meshes grouped into large regional tiles (`64×64` to `256×256` blocks per mesh).
   - **LAN WebSocket Server:** Streams binary meshes, delta subchunk updates, player/entity transforms, and machine inspection responses to Vision Pro.
3. **`visionos-app/` (Native SwiftUI + RealityKit, visionOS 2.0)**
   - **Volumetric Tabletop Diorama Mode:** Miniature base floating over the user's physical desk (`1 block ≈ 1–3 cm`) with two-hand rotate/zoom/pan, Y-level cutaway slicer, and X-Ray infrastructure filters.
   - **1:1 `ImmersiveSpace` Fly-Through Mode:** Life-size exploration inside the base with full **Distant Horizons concentric LOD rings** extending to the horizon.
   - **Detached Liquid Glass & 3D Orbital Cards (`SpatialWM/` v2):** Floating ControlHub & orbital cards for Y-slicer, X-Ray filter pills (EU Power, Pipes, AE2), live server TPS/MSPT telemetry, Custom Spatial GUIs (`pollBlocks`), and tap-to-inspect GregTech WAILA cards.

---

## 3. Distant Horizons (DH) Complexity, LOD Strategy & 90 fps Budgets

Rendering both full-detail modded GTNH chunks **and** Distant Horizons far-field terrain in stereo 90 Hz on Vision Pro (M2 GPU) is the hardest technical challenge in this project. **Every agent MUST adhere to the following budgets and tiering rules.**

### Hard Performance Budgets (Vision Pro Stereo 90 Hz)

| Resource | Hard Target | Rationale |
| :--- | :--- | :--- |
| **Frame Time** | `≤ 11.1 ms` (90 fps locked) | Stereo reprojection/judder causes immediate eye fatigue |
| **Visible Triangles (FoV-Active)** | `~1.0M–2.5M` visible (`16M` OOM guard) | 3D Head-Pose FoV Frustum Culling (`136°×124°`) disables ~60–65% of geometry behind/outside view |
| **Active Draw Calls (`isEnabled`)** | `≤ 400` active (`~70–120` w/ `2×1×2` + FoV cull) | `2×1×2` Opaque Super-Chunks + 3D FoV Culling cut draw calls ~60–75% |
| **App Memory Footprint** | `≤ 1.2 GB` RSS | visionOS aggressively jetsams apps exceeding ~2.0–2.5 GB |
| **Subchunk Delta Latency** | `≤ 50 ms` server-edit → swap | Only re-mesh the single dirty `16×16×16` subchunk (multi-lane WS priority) |

### Dual-Tier Rendering, Concentric LOD Rings & 3D FoV Culling

Split the scene into concentric rings (`Tier 0` + `DH Tiers 1–6` out to `~8–9.2 km`) bucketed into `2×2`-tile spatial cells (`DhRingCompute` `LowLevelMesh` + M2 Metal compute quad indices) and culled every frame against the user's 3D head-pose FoV frustum:

| Tier | Span / Tile Size | Source | Mesh Granularity | Shading / Material |
| :--- | :--- | :--- | :--- | :--- |
| **Tier 0: Near-Field** | `1–5` ch radius (`16³`) | Live chunks + TileEntities (`Y = 0..255`) | `2×1×2` Opaque Super-Chunks + `16³` detail (`Vertex36`) | `StockMinecraftMaterials` (`Opaque`, `Cutout`, `Translucent`, `Emissive`, `Ghost`) |
| **Tiers 1–2: DH Near/Mid** | `64×64` / `128×128` blk | DH `FullData` / `ColumnRenderSource` | `2×2`-tile `LowLevelMesh` spatial cells | `StockDhLod` (`256×256` ratio block atlas + Beer-Lambert water + fog) |
| **Tiers 3–6: DH Far (to ~8km)** | `256²` .. `2048²` blk | DH `FullData` / `ColumnRenderSource` | `2×2`-tile `LowLevelMesh` spatial cells | `StockDhLodFar` (untextured vertex-lit + exp2/valley horizon fog) |

### Mandatory Distant Horizons Engineering Rules

1. **Strict Near/Far Seam Culling (No Stereo Z-Fighting):**
   - Maintain a **Near-Chunk Occupancy Bitmask** on the bridge/client. Whenever a `16×16` chunk column is active in Tier 0 (Near-Field), **exclude/cull** its overlapping cells from the Tier 1 DH LOD mesh.
   - Apply a slight outward depth/skirt bias (`0.02–0.05 m` at 1:1 scale) at LOD tier transitions so stereo eye views never flicker along chunk borders.
2. **Mode-Specific DH Behavior:**
   - **Tabletop Diorama Mode:** **Disable far-field DH rings** (or clip strictly to a clean circular/square pedestal radius of `12–20` chunks with vertical cutaway skirt walls). Distant terrain must never protrude uncontrollably through the user's physical room.
   - **1:1 `ImmersiveSpace` Mode:** Enable full concentric DH LOD rings (`Tier 0` through `Tier 3`) with progressive distance fog/sky blending so the world feels seamless and infinite.
3. **Never Create Per-Block or Per-Chunk DH Entities:**
   - Always batch DH LOD geometry into large regional `MeshResource` tiles (`64×64` to `256×256` blocks) so `256×256` chunks of distant terrain costs only **~60–120 draw calls**, not 65,000.
4. **Safe `DistantHorizons.sqlite` Access:**
   - Because the live GTNH 2.9.0 server actively writes to `DistantHorizons.sqlite` in WAL mode, external readers **MUST** open the database strictly read-only (`mode=ro`) with short read transactions—or preferably read LOD data in-process via the Forge mod's DH hooks to avoid `SQLITE_BUSY` contention and schema-version drift.
5. **Progressive Streaming & LRU Eviction:**
   - Stream meshes outward from the focal point (`Tier 0` first, then `Tier 1 → 3`). Throttle RealityKit `MeshResource.generate(from:)` uploads to **at most 4–8 meshes per frame** to prevent frame-time spikes during fast flight, and LRU-evict out-of-range tiles to stay under the `1.2 GB` memory cap.

---

## 4. GTNH 2.9.0 Modded Fidelity Rules

- **Extended Block IDs (`EndlessIDs`):** Always read 16-bit/32-bit block ID arrays and `level.dat` FML ID registries—never assume vanilla 1.7.10 12-bit block IDs.
- **GregTech MetaTileEntities (`gt.blockmachines`):**
  - Decode `mID`, facing direction, active/running state, and hull tier from `TileEntity` NBT.
  - Render front-face machine overlays and subtle emissive/active highlights on running machines (EBFs, AssLines, Fusion Reactors, etc.).
  - Support tap-to-inspect raycasting from Vision Pro → `INSPECT_REQUEST(x, y, z)` → server returns machine name, tier, active status, EU/t, recipe progress, and multiblock structure health.
- **Procedural Pipes, Wires & AE2 Cables:**
  - Generate thin-box core + directional connection arms from TileEntity connection bitmasks rather than opaque full cubes.
  - Tag pipe/cable/AE2 geometry into dedicated sub-meshes or vertex attributes so **X-Ray Infrastructure Modes** (dimming stone/casings to 10% opacity while highlighting EU cables, GT pipes, or AE2 networks) toggle instantaneously without full chunk re-meshing.
- **Fallback for Exotic 1.7.10 `ISBRH` / `TESR` Blocks:**
  - Non-cube modded blocks without a custom mesher (e.g., Thaumcraft jars, Carpenter's blocks, plants) fall back cleanly to a compact proxy shape (billboard, half-slab, or tinted mini-cube) while still remaining tappable for inspection.

---

## 5. Binary Wire Protocol (`LAN WebSocket`)

All messages use a compact little-endian binary header: `[u8 msgType][u32 payloadLen][payload...]` (with `msgType | 0x80` **Raw LZ4 Block compression** negotiated via `0x07` `mode & 0x04` and verified across all 4 languages via [golden-v2-frames.json](file:///D:/PiCode/AVP/GTNHVision/protocol/golden-v2-frames.json)):

| `msgType` | Direction | Purpose |
| :--- | :---: | :--- |
| `0x01 HELLO_ATLAS` | Server → AVP | Protocol version (`2`), active atlas dimensions, world name, initial PNG |
| `0x02 NEAR_SUBCHUNK_MESH` | Server → AVP | Indexed `Vertex36` (`pos`, `normal`, `uv`, `rgba8` AO) for a `16×16×16` subchunk layer |
| `0x03 DH_LOD_TILE_MESH` | Server → AVP | `12B` compact quads (`0x80000000 \| quadCount`, Tiers `1..6`) or `0xFF` DH block atlas PNG |
| `0x04 MESH_UNLOAD` | Server → AVP | Evict a subchunk (`kind=0`) or DH LOD tile (`kind=1`) from RealityKit scene & RAM |
| `0x05 ENTITY_BATCH` | Server → AVP | ~10 Hz player position, yaw, and optional 33-byte targeted crosshair block |
| `0x06 TELEMETRY_TICK` | Server → AVP | 1 Hz server TPS, MSPT, active dimension/environment, and mesh counts (zero auto-LSC!) |
| `0x07 CAMERA_FOCUS` | AVP → Server | Current viewer focus `(dim, x, y, z)`, mode/Base-Anchor bits, near radius, packed DH range+quality |
| `0x08 INSPECT_REQUEST` | AVP → Server | Raycasted block `(dim, x, y, z)` inspect, cancel, validate, or `pollBlocks` (up to 64) |
| `0x09 INSPECT_RESPONSE` | Server → AVP | JSON payload with block/GT machine/WAILA PNG, polled block metrics, or `runSelfTest` trigger |
| `0x0A CLIENT_PERF` | AVP → Server | 1 Hz FPS/frame-time/RSS telemetry or Tier C `SelfTestReport` JSON |
| `0x0B ALERT_BEACONS` | Server → AVP | Active GregTech power-fail, structure, muffler, and maintenance alert beacons |
| `0x0C ATLAS_TILE_PATCH` | Server → AVP | Incremental PNG tile blits into the live `2048×2048` active GPU atlas (`LowLevelTexture`) |

---

## 6. visionOS & Windows Build/Deploy Non-Negotiable Rules

### Build, Sign & Push Pipeline
1. **XcodeGen Only:** Manage the Xcode project via `visionos-app/project.yml` (`platform: visionOS`, `deploymentTarget: "2.0"`, `SDKROOT: xros`, `SUPPORTED_PLATFORMS: "xros xrsimulator"`, `TARGETED_DEVICE_FAMILY: "7"`). **Never** hand-edit `.pbxproj` or generated `Info.plist`.
2. **GitHub Actions Runner:** Default to **`macos-26`** (Apple Silicon, with `macos-15` fallback). Never use `macos-*-intel` or congested `macos-latest`. Build unsigned with `CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""`.
3. **SHA-256 Git Repos:** Never use `actions/checkout@v4` on SHA-256 GitHub repos—use `git clone --depth 1` with `${{ github.token }}`.
4. **Never Uninstall to Update:** Always run `pymobiledevice3 developer dvt pkill <AppName> --remotepairing` followed by `pymobiledevice3 apps install --remotepairing <signed.ipa>` for clean in-place updates.
5. **PowerShell 5.1 Gotchas:**
   - Set `$ErrorActionPreference = "Continue"` before running `plumesign.exe` or `pymobiledevice3` (they log `INFO` to `stderr`) and check `$LASTEXITCODE` explicitly.
   - Always pass `-UseBasicParsing` to `Invoke-WebRequest` / `Invoke-RestMethod`.
   - Pipe raw ASCII bytes (no UTF-8 BOM) when calling `git credential fill`.

### visionOS SwiftUI & RealityKit Hygiene
- **Shared MaterialX Shaders Only:** Reuse the shared `ShaderGraphMaterial` instances from `StockMinecraftMaterials.usda` across all chunks and DH buckets — never allocate a new material per chunk.
- **Prevent Redundant SwiftUI Updates:** Guard `@Published` telemetry properties with `!=` checks so 1 Hz updates don't trigger unnecessary `RealityView` `update:` passes.
- **HIG Eye-Tracking Targets:** All Liquid Glass ornament buttons must be at least `48×48pt` (`>= 60pt` center-to-center spacing) with `.hoverEffect(.highlight)` or `.hoverEffect(.lift)`.
- **Swift 5.9 / visionOS 2.0 Pitfalls:** Use explicit `Color` types in `.foregroundStyle` ternaries, switch exhaustively on `Bool?`, guard `simd_length(v) > 0.001` before `simd_normalize(v)`, and use `CGImageAlphaInfo.premultipliedLast` for any `CGContext` texture generation.
- **On-Device Profiling:** Because Vision Pro syslog drops `NSLog`, expose a toggleable in-app Liquid Glass **Perf Overlay** showing live FPS, frame time (`ms`), active draw calls, near/DH triangle counts, and RSS memory.
- **Automated Verification Entry Points:**
  - **4-Suite Local Tests (`132+` tests):** `.\scripts\run-tests.ps1` (Rust `bridge/`, Java `mc-mod/`, TypeScript `tests/protocol-and-invariants.test.ts`; Swift `visionos-app/Tests/` runs on `macos-26` CI).
  - **Unattended Real-HMD E2E Test:** `.\scripts\test-hmd-e2e.ps1` launches the real Vision Pro app with `GTNH_E2E_RUN=1` (`HeadsetE2EDriver.swift`) to drive live Tabletop, Y-Slicer, X-Ray, `ControlHub`, `SpatialWM` v2, WAILA `0x08→0x09`, Custom GUI pop-out, and 1:1 `FullScaleSpace` + DH LODs while capturing real `dvt fps`, `dvt screenshot`, RSS, and crash diffs.
  - **Real-HMD Mock Soak & M2 Self-Test:** `.\scripts\test-hmd-soak.ps1 -Soak` (`tests/mock-soak-bridge.ts` + `OnDeviceSelfTest.swift`).

---

## 7. Phased Implementation Roadmap

### Phase 1 — Near-Field Tabletop Diorama (MVP) — **DONE**
- [x] Define `protocol/` binary schema (`HELLO_ATLAS`, `NEAR_SUBCHUNK_MESH`, `CAMERA_FOCUS`, `ATLAS_TILE_PATCH`).
- [x] Build compact `2048×2048` Active Atlas + Stock Minecraft 1.7.10 nearest-neighbor & 4-corner smooth AO MaterialX shader (`LowLevelMesh`).
- [x] Build `visionos-app/` Unbounded Mixed-Reality Tabletop (`.mixed` Passthrough + Option 1 Auto-Facing Front Pill + `1:1` scale continuum) with pinch rotate/zoom/pan, Y-level cutaway slicer, Perf Overlay, and 1:1 `preview.html` parity.
- [x] **Verified:** GTNH 2.9.0 base renders on Apple Vision Pro at locked **90 fps** with razor-sharp stock textures.

### Phase 2 — GTNH 2.9.0 Live Telemetry, Diagnostics, Fidelity & Multi-Dimension
> **Scope Note (Revised):** Live entities, dropped items, and mobs are explicitly **excluded** from Phase 2.
- [x] Live subchunk deltas (`~50–70 ms` interactive fast-path + per-layer diff hash), player beacon, and `X-Ray` infrastructure filters (`EU Power`, `GT Pipes`, `AE2`).
- [x] 1:1 WAILA Tap-to-Inspect (`0x08`→`0x09`), Duplicate & Lock persisted 3D floating cards with live validation (no 3D tether rods), `Teleport To`, and GregTech Maintenance/Powerfail Alert Beacons (`0x0B`).
- [x] Modded block/TESR fidelity: Chests, Compartments, CropsNH (zero Z-flicker), Draconic PlacedItems, Storage Drawers, JABBA (+ Stickers), AE2 Monitors, Tinkers', Thaumcraft Pedestals, generic read-only `TesrModelExtractor`, and 90 fps `LowLevelTexture` live block/TE animations.
- [x] Real server TPS / MSPT telemetry (`0x06 TELEMETRY_TICK`) — power/tank/machine monitors are **always manually assigned** via Custom Spatial GUIs (zero automatic LSC scanning).
- [x] Clean multi-dimension switching (automatic old-dimension mesh eviction, origin re-lock, and dimension sky palette across Overworld / Nether / End / Space / Personal Dim).
- [x] Apple visionOS HIG Custom Spatial GUI Builder scaffold (`DashboardBuilder/`) with explicit opt-in multi-block metric polling (`pollBlocks`) for graphs, fill bars, metrics, status pills, and custom labels.
- [ ] **Done when:** All Phase 2 diagnostics, real TPS/MSPT telemetry, manual Custom GUI block monitors, multi-dimension switching, and desktop preview parity are verified live without needing live entities/mobs/dropped items.

### Phase 3 — Distant Horizons (DH) Multi-Ring LOD Engine & 1:1 `ImmersiveSpace`
- [x] Integrate safe in-process Distant Horizons API (`DhApi$Delayed` reflection + soft cache, zero-GL, off-tick background worker) into `mc-mod/` (`DistantHorizonsLodEngine.java`).
- [x] Implement coarse regional DH LOD multi-body, stratified 3D voxel-column mesher (`Tier 1–6` out to `~8–9.2 km`: distance-scaled bodies/strata, `-Y` underside ceilings, exact 1D interval-subtracted sides, rim-seeded BFS cave welding, inner-seam floor quantization, and preemptible **Near-Chunk Occupancy Bitmask** Tier 1–2 seam culling).
- [x] Add 1:1 `ImmersiveSpace` fly-through mode defaulting to Skybox (`.progressive`) with Passthrough toggle, topmost Companion compositing, and gaze-relative locomotion.
- [x] Add radial nearest-first + gaze-biased DH LOD streaming (`0x03` / `0x04`), **3D Head-Pose FoV Frustum Culling** (`FovFrustum` across near subchunks & `2×2` DH cells), `DhRingCompute` pooled `LowLevelMesh` + Metal compute quad indices, and `StockDhLod` / `StockDhLodFar` horizon fog.
- [ ] **Done when:** Standing inside the base at 1:1 scale is verified live on Vision Pro rendering crisp near-field GTNH machines seamlessly transitioning into 64–128+ chunks of Distant Horizons terrain at 90 fps with zero Z-fighting.

### Phase 4 — Pure Server-Side Mode (End-Goal Directive)
- [x] Implement zero-tick-block `WorldServer` snapshots (`ServerCaptureEngine.java`) + Rust `bridge/` Protocol v2 `18×18×18` neighbor-apron `Vertex36` smooth-AO mesher + disk-cached `.jar` atlas baker + read-only `.mca`/DH `0x03` compact-quad compiler + native SwiftUI Liquid Glass vector WAILA cards (`headlessNative: true`) on Vision Pro.
- [ ] Retire temporary `CLIENT` capture bridge once live server-host parity testing on Apple Vision Pro is signed off.

### SpatialWM v2 & Mix-and-Match Custom GUI Maker Roadmap
- [x] **Full Production Cutover to `SpatialWM/` v2 (3D Orbital Cards):** Deleted legacy `Sources/WindowManager/` (5 files), `Sources/CompanionWindowView.swift` (`-4,935` lines), and 3D tether rods, wiring `WMStore`, `WMRig`, `WMSpawnedWindowView`, and native XROS `WindowGroup(id: "ControlHub")` (`WMControlHubView` + leading/bottom `.ornament`s + `Sync UI's` + `WMGuiMakerView` + cylindrical orbital tangent drag, magnetic edge snapping with Master assigned strictly when `>= 1` card is snapped, 90 fps GPU-stretched independent `W×H` corner resizing committed once on release, Undo/Redo, Presets, Lock-Group Quick Config, Position Lock, Soft-Delete Toast, FoV Overflow Repack, 1:1 Safety Escape Pill) across `GTNHVisionApp`, `DioramaView`, `ImmersiveWorldView`, `ControlPanelView`, `CustomDashboardViews`, `OnDeviceSelfTest`, and unit tests (`SpatialWMTests.swift`), keeping a `LegacySceneRedirectView` shim on `"CompanionWindow"` for crash-free in-place upgrades. Interactive preview: [spatial-wm-v2-preview.html](file:///D:/Picode/AVP/GTNHVision/scripts/spatial-wm-v2-preview.html).
- [x] **Custom GUI Wave 1 & Wave 2:** Java `StorageDrawers` (`IDrawerGroup`/`IDrawer` multi-slot), `MTEDigitalChestBase` Super/Quantum Chests, `MTEBasicBatteryBuffer.getStoredEnergy()` inner-battery EU summation, raw `euStoredNum`/`euCapacityNum`, `64`-block batch polling; Swift `BoundBlockRef`, `multiBlockAggregate`, `productionChain`, `wailaSnapshot`, `DashboardThresholdRule` (+ 3D beacons), `recentInspectedBlocks` tray, and client-side Delta/Runway ETA.
- [x] **Custom GUI Wave 3 (Deep GTNH Mod Adapters & 1-Tap Starter Blueprints):** Implemented `ModMetricAdapters.java` reflection adapters for **AE2 ME Storage Monitors & Level Emitters**, **CropsNH** (`G/Ga/Re` stats & hydration), **IC2 Nuclear Control Info Panels**, **Thaumcraft Warded/Void Jars**, and **Botania Mana Pools**, plus 4 1-tap **Starter Blueprints** (*Main Power Grid*, *EBF & Multiblock Wall*, *Petrochem Tank Line*, *AE2, CropsNH & Essentia*) in `WMGuiMakerView` & `CustomDashboardStore`.
