# GTNH Vision Viewer — Binary WebSocket Wire Protocol (v2)

All messages are sent over a standard LAN WebSocket connection (`ws://<host>:<port>/ws`) as **Binary Frames** using **little-endian** byte order.

---

## Common Frame Header (5 Bytes) + Optional Raw LZ4 Block Compression (`0x80`)

| Offset | Type | Field | Description |
| :--- | :--- | :--- | :--- |
| `0` | `u8` | `msg_type` | Frame type identifier (`0x01..0x0C`); high bit `0x80` (`msg_type \| 0x80`) marks **Raw LZ4 Block compression** |
| `1` | `u32` | `payload_len` | Byte length of `payload` following this header |
| `5` | `[u8]` | `payload` | Uncompressed payload, OR `[u32 uncompressed_len][raw_lz4_block...]` when `(msg_type & 0x80) != 0` |

*When a client sets `mode` bit `0x04` (`supportsLz4`) in `0x07 CAMERA_FOCUS`, servers compress `0x02`/`0x03` payloads `>= 512` bytes using standard Yann Collet Raw LZ4 Block format (`3.5×–5×` wire reduction, zero frame header/checksum).*

---

## Message Types

### `0x01` — `HELLO_ATLAS` (Server → AVP)
Sent immediately after connection (and whenever the atlas is rebuilt). Contains the shared 4× nearest-neighbor upscaled texture atlas PNG.

| Type | Field | Description |
| :--- | :--- | :--- |
| `u32` | `protocol_version` | `2` (v2 Active Atlas + `Vertex36` + `0x0C` patches; v1 still decoded for backward compatibility) |
| `u32` | `atlas_width` | Atlas width in pixels (e.g., `1024`–`4096`) |
| `u32` | `atlas_height` | Atlas height in pixels |
| `u16` | `tile_px` | Upscaled tile size in pixels (e.g., `64`) |
| `u16` | `tiles_per_row` | Number of tiles per row |
| `u32` | `world_name_len` | UTF-8 byte length of `world_name` |
| `[u8]` | `world_name` | UTF-8 world/server name |
| `u32` | `png_len` | Byte length of `png_bytes` |
| `[u8]` | `png_bytes` | Standard PNG file bytes |

---

### `0x02` — `NEAR_SUBCHUNK_MESH` (Server → AVP)
Greedy-meshed geometry for a single `16×16×16` subchunk and render layer. Positions are **subchunk-local** (`0.0...16.0`) so RealityKit entities maintain full floating-point precision at arbitrary world coordinates.

| Type | Field | Description |
| :--- | :--- | :--- |
| `i32` | `dim` | Dimension ID (`0` = Overworld, `-1` = Nether, etc.) |
| `i32` | `cx` | Chunk X coordinate (`worldX >> 4`) |
| `i32` | `cy` | Subchunk Y index (`0..15`) |
| `i32` | `cz` | Chunk Z coordinate (`worldZ >> 4`) |
| `u8` | `layer` | `0` Opaque, `1` Cutout, `2` Translucent, `3` EU Power, `4` GT Pipe, `5` AE2 Network, `6` Emissive, `7` OpaqueShaded, `8` OpaqueTorchlit, `9` OpaqueDark |
| `u32` | `vertex_count` | Number of vertices (max `262,144`) |
| `u32` | `index_count` | Number of triangle indices (multiple of 3, max `786,432`, each `< vertex_count`) |
| `[Vertex36]` | `vertices` | v2: `vertex_count × 36` bytes (`f32 px, py, pz, nx, ny, nz, u, v` + `u8 r, g, b, a`); v1 fallback: `Vertex32` (`32` bytes) |
| `[u32]` | `indices` | `index_count × 4` bytes: CCW triangle indices |

*Sending `vertex_count == 0` for a `(dim, cx, cy, cz, layer)` removes that layer's entity from the scene.*

---

### `0x03` — `DH_LOD_TILE_MESH` (Server → AVP)
Coarse Distant Horizons far-field regional LOD mesh across **Tiers `1..6`** (`64×64` to `2048×2048` blocks/tile, up to `~9.2 km`), plus the reserved `tier == 0xFF` 256×256 ratio-encoded DH block texture atlas PNG.

#### Sub-Format A: Compact Index-Less Quad Stream (`index_count & 0x80000000 != 0`, Production Default)
Positions are tile-local integer block coordinates (`0..tileBlocks`) relative to `(rx * tileBlocks, 0, rz * tileBlocks)`:

| Type | Field | Description |
| :--- | :--- | :--- |
| `i32` | `dim` | Dimension ID |
| `u8` | `tier` | DH LOD tier (`1` = 64, `2` = 128, `3` = 256, `4` = 512, `5` = 1024, `6` = 2048 blocks) |
| `i32` | `rx` | Region X index |
| `i32` | `rz` | Region Z index |
| `u32` | `vertex_count` | `quad_count × 4` |
| `u32` | `index_count` | `0x80000000 \| quad_count` (index buffer generated on GPU via `DhRingCompute` `[0,1,2, 0,2,3]`) |
| `[CompactVert12]` | `vertices` | `vertex_count × 12` bytes: `i16 ix, iy, iz`, `u8 r, g, b`, `u8 tex_tile_id`, `u8 packed_light` (`sky<<4 \| blk`), `u8 flags` (`normalIdx[0..2] \| microX[3..4] \| microZ[5..6] \| isWater[7]`) |

#### Sub-Format B: Ratio-Encoded DH Block Texture Atlas (`tier == 0xFF`)
Header: `[i32 0][u8 0xFF][i32 width=256][i32 height=256][u32 png_len][u32 0]` followed by `png_len` PNG bytes (`16×16` grid of `16×16` block ratio tiles centered on neutral `128`).

#### Sub-Format C: Legacy Indexed `Vertex28` (`index_count & 0x80000000 == 0` and `tier != 0xFF`)
`21`-byte header followed by `vertex_count × 28` bytes (`f32 px, py, pz, nx, ny, nz` + `u8 r, g, b, a`) and `index_count × 4` bytes (`u32` indices).

---

### `0x04` — `MESH_UNLOAD` (Server → AVP)
Evicts a subchunk (all layers) or DH LOD tile from the RealityKit scene and RAM.

| Type | Field | Description |
| :--- | :--- | :--- |
| `u8` | `kind` | `0` = Near Subchunk, `1` = DH LOD Tile |
| `i32` | `dim` | Dimension ID |
| `i32` | `x` | `cx` or `rx` |
| `i32` | `y_or_tier` | `cy` (`0..15`) or DH `tier` |
| `i32` | `z` | `cz` or `rz` |

---

### `0x05` — `ENTITY_BATCH` (Server → AVP)
Live player beacon pose + optional crosshair target block streamed at ~10 Hz (`20`-byte base or `33`-byte extended binary payload):

| Type | Field | Description |
| :--- | :--- | :--- |
| `i32` | `dim` | Player dimension ID (clients filter against active `currentDimension`) |
| `f32` | `x, y, z` | Player world position |
| `f32` | `yaw_deg` | Player horizontal yaw in degrees |
| `u8` | `has_look_block` | *(Optional, bytes 20..32)* `1` if player crosshair targets a block, `0` otherwise |
| `i32` | `look_x, look_y, look_z` | *(Optional)* Targeted block coordinates when `has_look_block == 1` |

---

### `0x06` — `TELEMETRY_TICK` (Server → AVP)
UTF-8 JSON payload sent at ~1 Hz containing live server, dimension & environment telemetry:
```json
{
  "world": "GTNH 2.9.0 (Live Client)",
  "mode": "client-v3-active-atlas",
  "dim": 0,
  "dimName": "Overworld",
  "tps": 20.0,
  "mspt": 14.2,
  "nearSubchunks": 48,
  "dhTiles": 0,
  "totalTriangles": 182400,
  "originX": 0,
  "originY": 64,
  "originZ": 0,
  "worldTime": 6000,
  "dayCount": 12,
  "moonPhase": 0,
  "rainStrength": 0.0,
  "thunderStrength": 0.0,
  "biome": "Plains",
  "biomeTemp": 0.8,
  "biomeHumidity": 0.4,
  "canSnow": false,
  "skyLight": 15,
  "blockLight": 12,
  "pollution": -1
}
```
*Environment fields, `dim`, `dimName`, and `totalTriangles` are optional for backward compatibility (`pollution: -1` indicates GTNH pollution is disabled/unavailable).*

---

### `0x07` — `CAMERA_FOCUS` (AVP → Server)
Sent on connect and whenever the user switches viewing modes, toggles Base Anchor, or changes near/DH range or quality (`19`-byte payload):

| Type | Field | Description |
| :--- | :--- | :--- |
| `i32` | `dim` | Active dimension ID |
| `f32` | `x, y, z` | World focus coordinates (or pinned Base Anchor coordinates when `mode & 0x02 != 0`) |
| `u8` | `mode` | Bit `0x01`: `1` = 1:1 ImmersiveSpace (`0` = Tabletop); Bit `0x02`: `1` = Pin Base Anchor active; Bit `0x04`: `1` = Client supports `0x80` Raw LZ4 Block frames |
| `u8` | `near_radius` | Requested near-field chunk radius (`1..5` enforced by active capture engine) |
| `u8` | `dh_flags` | Bits `0..3`: DH range (`0` Off, `1` Near T1–2, `2` Med T1–3, `3` Far T1–4, `4` Ultra T1–4, `5` 4km T1–5, `6` 8km T1–6); Bits `4..5`: DH quality (`0` Fast, `1` Ultra, `2` Max, `3` Extreme 8×8) |

### `0x08` — `INSPECT_REQUEST` (AVP → Server)

UTF-8 JSON payload. Four forms:

| Form | Payload | Effect |
| :--- | :--- | :--- |
| Start | `{"dim":0,"fx":12.5,"fy":64.0,"fz":-3.2}` | Inspect the block at the raycast hit point (world coordinates). Starts the tooltip stream for that target and replaces any active stream. |
| Cancel | `{"cancel":true}` | Stops the active tooltip stream. No-op when none is active. |
| Validate | `{"validateId":"...","dim":0,"x":12,"y":64,"z":-4,"expectedName":"...","liveRefresh":true}` | Checks whether a persisted locked WAILA block still exists (and optionally refreshes its WAILA PNG) without interrupting the primary stream. |
| Poll Assigned Blocks | `{"pollBlocks":[[x,y,z,dim], ...]}` | Polls live read-only metrics ONLY for blocks explicitly assigned by the user in Custom Spatial GUIs (max 64; 3-tuple `[x,y,z]` defaults to current `dim`). |

Clients send Cancel when the inspector is dismissed (Close, tap on empty space, view disappears, preview page closes). Selecting a new block sends a new Start without Cancel.

---

### `0x09` — `INSPECT_RESPONSE` (Server → AVP)

UTF-8 JSON payload. After a Start request the server sends an initial response, then a new response whenever the captured tooltip or metadata changes, at most 4 Hz, until Cancel, a newer Start, or disconnect. Responses arriving after Cancel are discarded by clients.

```json
{
  "x": 12, "y": 64, "z": -4, "meta": 0,
  "name": "Electric Blast Furnace", "mod": "gregtech", "category": "machine",
  "status": "Running", "statusColor": "#34c759",
  "progress": 0.42, "progressText": "42%", "euText": "120 EU/t",
  "lines": [], "items": [],
  "wailaImage": "iVBORw0KGgo…",
  "wailaImageWidth": 182,
  "wailaImageHeight": 64
}
```

| Field | Type | Description |
| :--- | :--- | :--- |
| `x`, `y`, `z` | int | Inspected block coordinates |
| `meta`, `name`, `mod`, `category`, `status`, `statusColor`, `progress`, `progressText`, `euText`, `lines`, `items` | — | Block metadata (unchanged) |
| `wailaImage` | string, optional | Base64 PNG of the actual WAILA tooltip as rendered in-game. Transparent outside the tooltip; includes WAILA's configured background, border, text, and icons. |
| `wailaImageWidth`, `wailaImageHeight` | int, required with `wailaImage` | Native pixel dimensions of the PNG |
| `wailaError` | string, optional | Reason the capture failed (e.g. WAILA not installed, nothing rendered for this block) |

No `wailaImage` and no `wailaError` means the capture is still loading. With `wailaError`, the tooltip is unavailable. Clients never recreate the tooltip from text or metadata.

Additional `0x09` response fields & forms multiplexed on this opcode:
- **Headless Native Vector WAILA (`"headlessNative": true`):** Emitted by pure server-side engines (`ServerCaptureEngine`, Rust `bridge/`) when no Minecraft client GL context exists; Vision Pro and `preview.html` render a native Liquid Glass vector WAILA card directly from `name`, `mod`, `status`, `progress`, `euText`, `lines`, and `items`.
- **Pinned Card Validation:** `{"validateId":"...","isValid":true|false,"x":12,"y":64,"z":-4,...}` (optionally includes refreshed `wailaImage`).
- **Custom GUI Widget Poll Batch:** `{"widgetPoll":true,"blocks":[...]}` returning `AssignedBlockMetric` objects (`euStoredNum`, `euCapacityNum`, `euRateNum`, `drawerSlots`, fluid/tank/progress fields, plus Wave 3 `modKind`, `extraLabel`, `customStoredNum`, `customCapacityNum`).
- **On-Device Self-Test Trigger:** `{"runSelfTest":true}` instructing Vision Pro to execute `OnDeviceSelfTest` and report back via `0x0A`.

---

### `0x0A` — `CLIENT_PERF` (AVP → Server)
1 Hz UTF-8 JSON performance telemetry (`timestampMs`, `fps`, `avgFrameMs`, `p95FrameMs`, `maxFrameMs`, `rssMB`, `activeMeshes`, `activeTriangles`, `pendingMeshes`, `mode`, `xrayFilter`, `maxY`, optional `thermalState`) OR Tier C `SelfTestReport` JSON (`{"selfTestReport":true, ...}`).

---

### `0x0B` — `ALERT_BEACONS` (Server → AVP)
UTF-8 JSON payload (`{"alerts":[{"x":...,"y":...,"z":...,"severity":"fault"|"maintenance","kind":"...","label":"...","detail":"..."}]}`) listing active GregTech power-fail, structure, muffler, and maintenance alerts.

---

### `0x0C` — `ATLAS_TILE_PATCH` (Server → AVP)

Incremental tile update for the compact active-only texture atlas (`2048×2048`). Sent whenever a newly discovered block/fluid/TileEntity sprite is allocated into the active atlas, or when an active animated sprite (`water`, `lava`, flowing pipe fluids, active GTNH machines, Ender IO conduits, AE2 controllers) advances its animation frame.

| Type | Field | Description |
| :--- | :--- | :--- |
| `u16` | `patch_count` | Number of tile patches in this frame |
| `[TilePatch]` | `patches` | Repeated `patch_count` times: `u16 dest_x`, `u16 dest_y`, `u16 width`, `u16 height`, `u32 png_len`, `[u8] png_bytes` |

*Clients blit each decoded PNG directly into `(dest_x, dest_y)` of the live GPU atlas texture (`LowLevelTexture` on Vision Pro, `CanvasTexture` on desktop preview) with zero mesh rebuilds.*
