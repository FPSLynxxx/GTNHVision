# GTNH Vision Viewer — Binary WebSocket Wire Protocol (v1)

All messages are sent over a standard LAN WebSocket connection (`ws://<host>:<port>/ws`) as **Binary Frames** using **little-endian** byte order.

---

## Common Frame Header (5 Bytes)

| Offset | Type | Field | Description |
| :--- | :--- | :--- | :--- |
| `0` | `u8` | `msg_type` | Frame type identifier |
| `1` | `u32` | `payload_len` | Byte length of `payload` following this header |
| `5` | `[u8]` | `payload` | Message-specific binary payload |

---

## Message Types

### `0x01` — `HELLO_ATLAS` (Server → AVP)
Sent immediately after connection (and whenever the atlas is rebuilt). Contains the shared 4× nearest-neighbor upscaled texture atlas PNG.

| Type | Field | Description |
| :--- | :--- | :--- |
| `u32` | `protocol_version` | Currently `1` |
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
| `u8` | `layer` | `0` Opaque, `1` Cutout, `2` Translucent, `3` EU Power, `4` GT Pipe, `5` AE2 Network |
| `u32` | `vertex_count` | Number of vertices |
| `u32` | `index_count` | Number of triangle indices (multiple of 3) |
| `[Vertex32]` | `vertices` | `vertex_count × 32` bytes: `f32 px, py, pz, nx, ny, nz, u, v` |
| `[u32]` | `indices` | `index_count × 4` bytes: CCW triangle indices |

*Sending `vertex_count == 0` for a `(dim, cx, cy, cz, layer)` removes that layer's entity from the scene.*

---

### `0x03` — `DH_LOD_TILE_MESH` (Server → AVP)
Coarse Distant Horizons far-field regional LOD mesh (untextured, vertex-colored). Positions are relative to `(rx * tileBlocks, 0, rz * tileBlocks)`.

| Type | Field | Description |
| :--- | :--- | :--- |
| `i32` | `dim` | Dimension ID |
| `u8` | `tier` | DH LOD tier (`1` = 64×64, `2` = 128×128, `3` = 256×256) |
| `i32` | `rx` | Region X index |
| `i32` | `rz` | Region Z index |
| `u32` | `vertex_count` | Number of vertices |
| `u32` | `index_count` | Number of triangle indices |
| `[Vertex28]` | `vertices` | `vertex_count × 28` bytes: `f32 px, py, pz, nx, ny, nz` + `u8 r, g, b, a` |
| `[u32]` | `indices` | `index_count × 4` bytes |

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

### `0x06` — `TELEMETRY_TICK` (Server → AVP)
UTF-8 JSON payload sent at ~1 Hz containing live server & bridge stats:
```json
{
  "world": "GTNH 2.9.0",
  "mode": "demo",
  "tps": 20.0,
  "mspt": 14.2,
  "nearSubchunks": 48,
  "dhTiles": 0,
  "originX": 0,
  "originY": 64,
  "originZ": 0
}
```

---

### `0x07` — `CAMERA_FOCUS` (AVP → Server)
Sent when the user pans, switches modes, or changes radii.

| Type | Field | Description |
| :--- | :--- | :--- |
| `i32` | `dim` | Active dimension ID |
| `f32` | `x, y, z` | World focus coordinates |
| `u8` | `mode` | `0` = Tabletop Diorama, `1` = 1:1 ImmersiveSpace |
| `u8` | `near_radius` | Requested near-field chunk radius (`1..12`) |
| `u8` | `dh_enabled` | `0` = disabled, `1` = enabled |
