use crate::lz4_raw;
use serde::{Deserialize, Serialize};

pub const PROTOCOL_VERSION: u32 = 2;

pub const MSG_HELLO_ATLAS: u8 = 0x01;
pub const MSG_NEAR_SUBCHUNK_MESH: u8 = 0x02;
pub const MSG_DH_LOD_TILE_MESH: u8 = 0x03;
pub const MSG_MESH_UNLOAD: u8 = 0x04;
pub const MSG_ENTITY_BATCH: u8 = 0x05;
pub const MSG_TELEMETRY_TICK: u8 = 0x06;
pub const MSG_CAMERA_FOCUS: u8 = 0x07;
pub const MSG_INSPECT_REQUEST: u8 = 0x08;
pub const MSG_INSPECT_RESPONSE: u8 = 0x09;
pub const MSG_CLIENT_PERF: u8 = 0x0A;
pub const MSG_ALERT_BEACONS: u8 = 0x0B;
pub const MSG_ATLAS_TILE_PATCH: u8 = 0x0C;

/// High bit on frame byte `0` indicating standard raw LZ4 block compression:
/// `[u8 (msgType | 0x80)][u32 LE outerPayloadLen (= 4 + lz4.len())][u32 LE uncompressedLen][raw_lz4_block...]`.
pub const MSG_LZ4_FLAG: u8 = 0x80;
pub const MIN_LZ4_COMPRESS_PAYLOAD_LEN: usize = 512;
pub const MAX_LZ4_UNCOMPRESSED_LEN: usize = 64 * 1024 * 1024;

/// `0x03` compact index-less quad stream marker on `index_count`.
pub const DH_COMPACT_QUAD_FLAG: u32 = 0x8000_0000;
/// `0x03` reserved `tier` byte carrying the `256x256` ratio-encoded DH block texture atlas PNG.
pub const DH_ATLAS_TIER_MARKER: u8 = 0xFF;

/// `0x04` unload target kinds.
pub const UNLOAD_KIND_NEAR_SUBCHUNK: u8 = 0;
pub const UNLOAD_KIND_DH_TILE: u8 = 1;

/// `0x07 CAMERA_FOCUS` `mode` capability / state bitflags.
pub const FOCUS_MODE_IMMERSIVE: u8 = 0x01;
pub const FOCUS_MODE_BASE_ANCHOR: u8 = 0x02;
pub const FOCUS_MODE_SUPPORTS_LZ4: u8 = 0x04;

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RenderLayer {
    Opaque = 0,
    Cutout = 1,
    Translucent = 2,
    EuPower = 3,
    GtPipe = 4,
    Ae2Network = 5,
    Emissive = 6,
    OpaqueShaded = 7,
    OpaqueTorchlit = 8,
    OpaqueDark = 9,
}

impl RenderLayer {
    pub const COUNT: usize = 10;
    pub const ALL: [RenderLayer; 10] = [
        RenderLayer::Opaque,
        RenderLayer::Cutout,
        RenderLayer::Translucent,
        RenderLayer::EuPower,
        RenderLayer::GtPipe,
        RenderLayer::Ae2Network,
        RenderLayer::Emissive,
        RenderLayer::OpaqueShaded,
        RenderLayer::OpaqueTorchlit,
        RenderLayer::OpaqueDark,
    ];
}

/// Protocol v2 36-byte near-field subchunk vertex with lossless 4-corner smooth AO / baked sRGB lighting.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Vertex36 {
    pub pos: [f32; 3],
    pub normal: [f32; 3],
    pub uv: [f32; 2],
    pub color_rgba: [u8; 4],
}

#[derive(Debug, Clone)]
pub struct SubchunkMesh {
    pub dim: i32,
    pub cx: i32,
    pub cy: i32,
    pub cz: i32,
    pub layer: RenderLayer,
    pub vertices: Vec<Vertex36>,
    pub indices: Vec<u32>,
}

/// Protocol v2 12-byte compact Distant Horizons quad vertex (`index_count = 0x80000000 | quad_count`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CompactDhVert12 {
    pub ix: i16,
    pub iy: i16,
    pub iz: i16,
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub tex_tile_id: u8,
    /// `(sky_light << 4) | (block_light & 0x0F)`
    pub packed_light: u8,
    /// `normal_idx[0..2] | (micro_x[0..1] << 3) | (micro_z[0..1] << 5) | (is_water ? 0x80 : 0)`
    pub flags: u8,
}

#[derive(Debug, Clone)]
pub struct DhCompactTileMesh {
    pub dim: i32,
    pub tier: u8,
    pub rx: i32,
    pub rz: i32,
    pub vertices: Vec<CompactDhVert12>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PlayerBeacon {
    pub dim: i32,
    pub x: f32,
    pub y: f32,
    pub z: f32,
    pub yaw_deg: f32,
    pub look_block: Option<[i32; 3]>,
}

#[derive(Debug, Clone)]
pub struct AtlasTilePatch {
    pub dest_x: u16,
    pub dest_y: u16,
    pub width: u16,
    pub height: u16,
    pub png_bytes: Vec<u8>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TelemetryTick {
    pub world: String,
    pub mode: String,
    pub dim: i32,
    pub dim_name: String,
    pub tps: f32,
    pub mspt: f32,
    pub near_subchunks: usize,
    pub dh_tiles: usize,
    pub total_triangles: usize,
    pub origin_x: i32,
    pub origin_y: i32,
    pub origin_z: i32,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CameraFocus {
    pub dim: i32,
    pub x: f32,
    pub y: f32,
    pub z: f32,
    pub mode: u8,
    pub immersive: bool,
    pub use_base_anchor: bool,
    pub supports_lz4: bool,
    pub near_radius: u8,
    pub dh_flags: u8,
    pub dh_range: u8,
    pub dh_quality: u8,
    pub dh_enabled: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PollBlockTarget {
    pub x: i32,
    pub y: i32,
    pub z: i32,
    pub dim: Option<i32>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum InspectRequest {
    Start {
        dim: i32,
        fx: f32,
        fy: f32,
        fz: f32,
    },
    Cancel,
    Validate {
        validate_id: String,
        dim: Option<i32>,
        x: i32,
        y: i32,
        z: i32,
        expected_name: String,
        live_refresh: bool,
    },
    PollBlocks {
        blocks: Vec<PollBlockTarget>,
    },
}

/// Server -> AVP `0x09 INSPECT_RESPONSE` payload with `"headlessNative": true`
/// so Apple Vision Pro renders native SwiftUI Liquid Glass vector WAILA cards with zero Minecraft client.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct InspectResponse {
    pub headless_native: bool,
    pub x: i32,
    pub y: i32,
    pub z: i32,
    pub meta: i32,
    pub name: String,
    #[serde(rename = "mod")]
    pub mod_name: String,
    pub category: String,
    pub status: String,
    pub status_color: String,
    pub progress: f32,
    pub progress_text: String,
    pub eu_text: String,
    pub lines: Vec<String>,
    pub items: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waila_error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub validate_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_valid: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct DrawerSlotMetric {
    pub slot: usize,
    pub item_name: String,
    pub item_count: i64,
    pub item_capacity: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct AssignedBlockMetric {
    pub x: i32,
    pub y: i32,
    pub z: i32,
    pub name: String,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub progress: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub progress_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub eu_stored: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub eu_capacity: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub eu_stored_num: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub eu_capacity_num: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub eu_percent: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub eu_rate: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub eu_rate_num: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fluid_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fluid_stored: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fluid_capacity: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fluid_percent: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub item_capacity: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub drawer_slots: Option<Vec<DrawerSlotMetric>>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct WidgetPollResponse {
    pub widget_poll: bool,
    pub blocks: Vec<AssignedBlockMetric>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AlertBeacon {
    pub x: i32,
    pub y: i32,
    pub z: i32,
    pub severity: String,
    pub kind: String,
    pub label: String,
    pub detail: String,
}

#[derive(Debug, Clone, Serialize)]
struct AlertBeaconBatch<'a> {
    alerts: &'a [AlertBeacon],
}

pub fn wrap_frame(msg_type: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + payload.len());
    out.push(msg_type & 0x7F);
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(payload);
    out
}

/// Compresses an uncompressed wire frame with standard raw LZ4 when `payload.len() >= 512`
/// and `4 + lz4.len() < payload.len()`, setting high bit `0x80` on byte `0`.
/// Otherwise returns `uncompressed_frame.to_vec()` unchanged.
pub fn compress_frame_lz4(uncompressed_frame: &[u8]) -> Vec<u8> {
    if uncompressed_frame.len() < 5 || (uncompressed_frame[0] & MSG_LZ4_FLAG) != 0 {
        return uncompressed_frame.to_vec();
    }
    let Ok(len_bytes) = uncompressed_frame[1..5].try_into() else {
        return uncompressed_frame.to_vec();
    };
    let payload_len = u32::from_le_bytes(len_bytes) as usize;
    if uncompressed_frame.len() != 5 + payload_len || payload_len < MIN_LZ4_COMPRESS_PAYLOAD_LEN {
        return uncompressed_frame.to_vec();
    }
    let payload = &uncompressed_frame[5..];
    let lz4_block = lz4_raw::compress_block(payload);
    let outer_payload_len = 4usize.saturating_add(lz4_block.len());
    if outer_payload_len >= payload_len {
        return uncompressed_frame.to_vec();
    }

    let mut out = Vec::with_capacity(5 + outer_payload_len);
    out.push(uncompressed_frame[0] | MSG_LZ4_FLAG);
    out.extend_from_slice(&(outer_payload_len as u32).to_le_bytes());
    out.extend_from_slice(&(payload_len as u32).to_le_bytes());
    out.extend_from_slice(&lz4_block);
    out
}

/// Decodes either an uncompressed (`[msgType][len][payload]`) or LZ4-compressed
/// (`[msgType | 0x80][outerLen][uncompressedLen][rawLz4Block]`) wire frame,
/// capping `uncompressedPayloadLen <= 64 MiB`.
pub fn decompress_frame_if_lz4(frame: &[u8]) -> Option<(u8, Vec<u8>)> {
    if frame.len() < 5 {
        return None;
    }
    let raw_type = frame[0];
    let outer_len = u32::from_le_bytes(frame[1..5].try_into().ok()?) as usize;
    if frame.len() < 5usize.checked_add(outer_len)? {
        return None;
    }
    let outer_payload = &frame[5..5 + outer_len];
    if (raw_type & MSG_LZ4_FLAG) == 0 {
        if outer_len > MAX_LZ4_UNCOMPRESSED_LEN {
            return None;
        }
        return Some((raw_type, outer_payload.to_vec()));
    }

    if outer_len < 4 {
        return None;
    }
    let uncompressed_len = u32::from_le_bytes(outer_payload[0..4].try_into().ok()?) as usize;
    if uncompressed_len > MAX_LZ4_UNCOMPRESSED_LEN {
        return None;
    }
    let decompressed = lz4_raw::decompress_block(&outer_payload[4..], uncompressed_len)?;
    Some((raw_type & 0x7F, decompressed))
}

/// Conditionally compresses `frame` with LZ4 if `supports_lz4` is true.
#[inline]
pub fn maybe_compress_frame(frame: &[u8], supports_lz4: bool) -> Vec<u8> {
    if supports_lz4 {
        compress_frame_lz4(frame)
    } else {
        frame.to_vec()
    }
}

pub fn encode_hello_atlas(
    atlas_width: u32,
    atlas_height: u32,
    tile_px: u16,
    tiles_per_row: u16,
    world_name: &str,
    png_bytes: &[u8],
) -> Vec<u8> {
    let name_bytes = world_name.as_bytes();
    let mut payload = Vec::with_capacity(24 + name_bytes.len() + png_bytes.len());
    payload.extend_from_slice(&PROTOCOL_VERSION.to_le_bytes());
    payload.extend_from_slice(&atlas_width.to_le_bytes());
    payload.extend_from_slice(&atlas_height.to_le_bytes());
    payload.extend_from_slice(&tile_px.to_le_bytes());
    payload.extend_from_slice(&tiles_per_row.to_le_bytes());
    payload.extend_from_slice(&(name_bytes.len() as u32).to_le_bytes());
    payload.extend_from_slice(name_bytes);
    payload.extend_from_slice(&(png_bytes.len() as u32).to_le_bytes());
    payload.extend_from_slice(png_bytes);
    wrap_frame(MSG_HELLO_ATLAS, &payload)
}

/// Encodes `0x02 NEAR_SUBCHUNK_MESH` using Protocol v2 36-byte `Vertex36` (`25 + V*36 + I*4`).
pub fn encode_near_subchunk_mesh(mesh: &SubchunkMesh) -> Vec<u8> {
    let v_bytes = mesh.vertices.len() * 36;
    let i_bytes = mesh.indices.len() * 4;
    let mut payload = Vec::with_capacity(25 + v_bytes + i_bytes);
    payload.extend_from_slice(&mesh.dim.to_le_bytes());
    payload.extend_from_slice(&mesh.cx.to_le_bytes());
    payload.extend_from_slice(&mesh.cy.to_le_bytes());
    payload.extend_from_slice(&mesh.cz.to_le_bytes());
    payload.push(mesh.layer as u8);
    payload.extend_from_slice(&(mesh.vertices.len() as u32).to_le_bytes());
    payload.extend_from_slice(&(mesh.indices.len() as u32).to_le_bytes());

    for v in &mesh.vertices {
        for f in v.pos {
            payload.extend_from_slice(&f.to_le_bytes());
        }
        for f in v.normal {
            payload.extend_from_slice(&f.to_le_bytes());
        }
        for f in v.uv {
            payload.extend_from_slice(&f.to_le_bytes());
        }
        payload.extend_from_slice(&v.color_rgba);
    }
    for &idx in &mesh.indices {
        payload.extend_from_slice(&idx.to_le_bytes());
    }
    wrap_frame(MSG_NEAR_SUBCHUNK_MESH, &payload)
}

/// Encodes `0x03 DH_LOD_TILE_MESH` Sub-Format A (`index_count = 0x80000000 | quad_count`, 12B/vertex).
pub fn encode_dh_lod_compact_tile(tile: &DhCompactTileMesh) -> Vec<u8> {
    let quad_count = (tile.vertices.len() / 4) as u32;
    let vertex_count = quad_count * 4;
    let index_count = DH_COMPACT_QUAD_FLAG | (quad_count & 0x7FFF_FFFF);
    let mut payload = Vec::with_capacity(21 + (vertex_count as usize) * 12);
    payload.extend_from_slice(&tile.dim.to_le_bytes());
    payload.push(tile.tier);
    payload.extend_from_slice(&tile.rx.to_le_bytes());
    payload.extend_from_slice(&tile.rz.to_le_bytes());
    payload.extend_from_slice(&vertex_count.to_le_bytes());
    payload.extend_from_slice(&index_count.to_le_bytes());

    for v in tile.vertices.iter().take(vertex_count as usize) {
        payload.extend_from_slice(&v.ix.to_le_bytes());
        payload.extend_from_slice(&v.iy.to_le_bytes());
        payload.extend_from_slice(&v.iz.to_le_bytes());
        payload.push(v.r);
        payload.push(v.g);
        payload.push(v.b);
        payload.push(v.tex_tile_id);
        payload.push(v.packed_light);
        payload.push(v.flags);
    }
    wrap_frame(MSG_DH_LOD_TILE_MESH, &payload)
}

/// Encodes `0x03 DH_LOD_TILE_MESH` Sub-Format B (`tier = 0xFF` 256x256 ratio-encoded DH block atlas PNG).
pub fn encode_dh_block_atlas(width: i32, height: i32, png_bytes: &[u8]) -> Vec<u8> {
    let mut payload = Vec::with_capacity(21 + png_bytes.len());
    payload.extend_from_slice(&0i32.to_le_bytes());
    payload.push(DH_ATLAS_TIER_MARKER);
    payload.extend_from_slice(&width.to_le_bytes());
    payload.extend_from_slice(&height.to_le_bytes());
    payload.extend_from_slice(&(png_bytes.len() as u32).to_le_bytes());
    payload.extend_from_slice(&0u32.to_le_bytes());
    payload.extend_from_slice(png_bytes);
    wrap_frame(MSG_DH_LOD_TILE_MESH, &payload)
}

/// Encodes `0x04 MESH_UNLOAD` (17-byte payload: `kind: u8, dim: i32, x: i32, y_or_tier: i32, z: i32`).
pub fn encode_mesh_unload(kind: u8, dim: i32, x: i32, y_or_tier: i32, z: i32) -> Vec<u8> {
    let mut payload = Vec::with_capacity(17);
    payload.push(kind);
    payload.extend_from_slice(&dim.to_le_bytes());
    payload.extend_from_slice(&x.to_le_bytes());
    payload.extend_from_slice(&y_or_tier.to_le_bytes());
    payload.extend_from_slice(&z.to_le_bytes());
    wrap_frame(MSG_MESH_UNLOAD, &payload)
}

/// Encodes `0x05 ENTITY_BATCH` 33-byte extended player beacon with optional targeted crosshair block.
pub fn encode_entity_batch(beacon: &PlayerBeacon) -> Vec<u8> {
    let mut payload = Vec::with_capacity(33);
    payload.extend_from_slice(&beacon.dim.to_le_bytes());
    payload.extend_from_slice(&beacon.x.to_le_bytes());
    payload.extend_from_slice(&beacon.y.to_le_bytes());
    payload.extend_from_slice(&beacon.z.to_le_bytes());
    payload.extend_from_slice(&beacon.yaw_deg.to_le_bytes());
    if let Some([lx, ly, lz]) = beacon.look_block {
        payload.push(1);
        payload.extend_from_slice(&lx.to_le_bytes());
        payload.extend_from_slice(&ly.to_le_bytes());
        payload.extend_from_slice(&lz.to_le_bytes());
    } else {
        payload.push(0);
        payload.extend_from_slice(&0i32.to_le_bytes());
        payload.extend_from_slice(&0i32.to_le_bytes());
        payload.extend_from_slice(&0i32.to_le_bytes());
    }
    wrap_frame(MSG_ENTITY_BATCH, &payload)
}

pub fn encode_telemetry(tick: &TelemetryTick) -> Vec<u8> {
    let json = serde_json::to_vec(tick).unwrap_or_default();
    wrap_frame(MSG_TELEMETRY_TICK, &json)
}

#[allow(dead_code)]
pub fn encode_camera_focus(focus: &CameraFocus) -> Vec<u8> {
    let mut payload = Vec::with_capacity(19);
    payload.extend_from_slice(&focus.dim.to_le_bytes());
    payload.extend_from_slice(&focus.x.to_le_bytes());
    payload.extend_from_slice(&focus.y.to_le_bytes());
    payload.extend_from_slice(&focus.z.to_le_bytes());
    let mut mode = focus.mode;
    if focus.immersive {
        mode |= FOCUS_MODE_IMMERSIVE;
    }
    if focus.use_base_anchor {
        mode |= FOCUS_MODE_BASE_ANCHOR;
    }
    if focus.supports_lz4 {
        mode |= FOCUS_MODE_SUPPORTS_LZ4;
    }
    payload.push(mode);
    payload.push(focus.near_radius);
    let dh_flags = if focus.dh_flags != 0 {
        focus.dh_flags
    } else {
        (focus.dh_range & 0x0F) | ((focus.dh_quality & 0x03) << 4)
    };
    payload.push(dh_flags);
    wrap_frame(MSG_CAMERA_FOCUS, &payload)
}

/// Encodes `0x09 INSPECT_RESPONSE` UTF-8 JSON (forcing `headlessNative: true`).
pub fn encode_inspect_response(resp: &InspectResponse) -> Vec<u8> {
    let mut normalized = resp.clone();
    normalized.headless_native = true;
    let json = serde_json::to_vec(&normalized).unwrap_or_default();
    wrap_frame(MSG_INSPECT_RESPONSE, &json)
}

/// Encodes `0x09 INSPECT_RESPONSE` Custom GUI `widgetPoll` batch UTF-8 JSON.
pub fn encode_widget_poll_response(blocks: &[AssignedBlockMetric]) -> Vec<u8> {
    let payload = WidgetPollResponse {
        widget_poll: true,
        blocks: blocks.to_vec(),
    };
    let json = serde_json::to_vec(&payload).unwrap_or_default();
    wrap_frame(MSG_INSPECT_RESPONSE, &json)
}

/// Encodes `0x0B ALERT_BEACONS` UTF-8 JSON (`{"alerts":[...]}`).
pub fn encode_alert_beacons(alerts: &[AlertBeacon]) -> Vec<u8> {
    let json = serde_json::to_vec(&AlertBeaconBatch { alerts }).unwrap_or_default();
    wrap_frame(MSG_ALERT_BEACONS, &json)
}

/// Encodes `0x0C ATLAS_TILE_PATCH` incremental GPU texture atlas blits.
pub fn encode_atlas_tile_patches(patches: &[AtlasTilePatch]) -> Vec<u8> {
    let count = patches.len().min(u16::MAX as usize);
    let body_bytes: usize = patches[..count].iter().map(|p| 12 + p.png_bytes.len()).sum();
    let mut payload = Vec::with_capacity(2 + body_bytes);
    payload.extend_from_slice(&(count as u16).to_le_bytes());
    for p in &patches[..count] {
        payload.extend_from_slice(&p.dest_x.to_le_bytes());
        payload.extend_from_slice(&p.dest_y.to_le_bytes());
        payload.extend_from_slice(&p.width.to_le_bytes());
        payload.extend_from_slice(&p.height.to_le_bytes());
        payload.extend_from_slice(&(p.png_bytes.len() as u32).to_le_bytes());
        payload.extend_from_slice(&p.png_bytes);
    }
    wrap_frame(MSG_ATLAS_TILE_PATCH, &payload)
}

/// Decodes `0x08 INSPECT_REQUEST` JSON (`Start`, `Cancel`, `Validate`, `pollBlocks`), supporting plain & LZ4 frames.
pub fn decode_inspect_request(frame: &[u8]) -> Option<InspectRequest> {
    let (msg_type, payload) = decompress_frame_if_lz4(frame)?;
    if msg_type != MSG_INSPECT_REQUEST {
        return None;
    }
    let val: serde_json::Value = serde_json::from_slice(&payload).ok()?;
    let obj = val.as_object()?;

    if obj.get("cancel").and_then(|v| v.as_bool()) == Some(true) {
        return Some(InspectRequest::Cancel);
    }

    if let Some(validate_id) = obj.get("validateId").and_then(|v| v.as_str()) {
        let x = obj.get("x")?.as_i64()? as i32;
        let y = obj.get("y")?.as_i64()? as i32;
        let z = obj.get("z")?.as_i64()? as i32;
        let dim = obj.get("dim").and_then(|v| v.as_i64()).map(|d| d as i32);
        let expected_name = obj
            .get("expectedName")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let live_refresh = obj
            .get("liveRefresh")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        return Some(InspectRequest::Validate {
            validate_id: validate_id.to_string(),
            dim,
            x,
            y,
            z,
            expected_name,
            live_refresh,
        });
    }

    if let Some(poll_arr) = obj.get("pollBlocks").and_then(|v| v.as_array()) {
        let mut blocks = Vec::with_capacity(poll_arr.len().min(64));
        for entry in poll_arr.iter().take(64) {
            let Some(coords) = entry.as_array() else {
                continue;
            };
            if coords.len() < 3 {
                continue;
            }
            let (Some(x), Some(y), Some(z)) = (
                coords[0].as_i64(),
                coords[1].as_i64(),
                coords[2].as_i64(),
            ) else {
                continue;
            };
            let dim = coords.get(3).and_then(|v| v.as_i64()).map(|d| d as i32);
            blocks.push(PollBlockTarget {
                x: x as i32,
                y: y as i32,
                z: z as i32,
                dim,
            });
        }
        return Some(InspectRequest::PollBlocks { blocks });
    }

    let dim = obj.get("dim").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
    let fx = obj
        .get("fx")
        .or_else(|| obj.get("x"))
        .and_then(|v| v.as_f64())? as f32;
    let fy = obj
        .get("fy")
        .or_else(|| obj.get("y"))
        .and_then(|v| v.as_f64())? as f32;
    let fz = obj
        .get("fz")
        .or_else(|| obj.get("z"))
        .and_then(|v| v.as_f64())? as f32;
    if !fx.is_finite() || !fy.is_finite() || !fz.is_finite() {
        return None;
    }

    Some(InspectRequest::Start { dim, fx, fy, fz })
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClientPerfSnapshot {
    pub timestamp_ms: i64,
    pub fps: f64,
    pub avg_frame_ms: f64,
    pub p95_frame_ms: f64,
    pub max_frame_ms: f64,
    #[serde(rename = "rssMB", alias = "rssMb")]
    pub rss_mb: f64,
    pub active_meshes: usize,
    pub active_triangles: usize,
    pub pending_meshes: usize,
    pub mode: String,
    pub xray_filter: String,
    pub max_y: i32,
    #[serde(default)]
    pub thermal_state: Option<String>,
}

/// Extracts raw UTF-8 JSON payload from any `0x0A` (`MSG_CLIENT_PERF` / `SelfTestReport`) frame (plain or LZ4).
pub fn decode_client_perf_json(frame: &[u8]) -> Option<String> {
    let (msg_type, payload) = decompress_frame_if_lz4(frame)?;
    if msg_type != MSG_CLIENT_PERF {
        return None;
    }
    String::from_utf8(payload).ok()
}

pub fn decode_client_perf(frame: &[u8]) -> Option<(ClientPerfSnapshot, String)> {
    let raw = decode_client_perf_json(frame)?;
    let snap: ClientPerfSnapshot = serde_json::from_str(&raw).ok()?;
    Some((snap, raw))
}

pub fn decode_camera_focus(frame: &[u8]) -> Option<CameraFocus> {
    let (msg_type, payload) = decompress_frame_if_lz4(frame)?;
    if msg_type != MSG_CAMERA_FOCUS || payload.len() < 19 {
        return None;
    }
    let dim = i32::from_le_bytes(payload[0..4].try_into().ok()?);
    let x = f32::from_le_bytes(payload[4..8].try_into().ok()?);
    let y = f32::from_le_bytes(payload[8..12].try_into().ok()?);
    let z = f32::from_le_bytes(payload[12..16].try_into().ok()?);
    if !x.is_finite() || !y.is_finite() || !z.is_finite() {
        return None;
    }
    let mode = payload[16];
    let immersive = (mode & FOCUS_MODE_IMMERSIVE) != 0;
    let use_base_anchor = (mode & FOCUS_MODE_BASE_ANCHOR) != 0;
    let supports_lz4 = (mode & FOCUS_MODE_SUPPORTS_LZ4) != 0;
    let near_radius = payload[17];
    let dh_flags = payload[18];
    let dh_range = dh_flags & 0x0F;
    let dh_quality = (dh_flags >> 4) & 0x03;
    let dh_enabled = dh_range != 0;
    Some(CameraFocus {
        dim,
        x,
        y,
        z,
        mode,
        immersive,
        use_base_anchor,
        supports_lz4,
        near_radius,
        dh_flags,
        dh_range,
        dh_quality,
        dh_enabled,
    })
}

#[cfg(test)]
pub fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}

#[cfg(test)]
pub fn hex_decode(s: &str) -> Option<Vec<u8>> {
    if !s.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    let bytes = s.as_bytes();
    for i in (0..bytes.len()).step_by(2) {
        let hi = (bytes[i] as char).to_digit(16)? as u8;
        let lo = (bytes[i + 1] as char).to_digit(16)? as u8;
        out.push((hi << 4) | lo);
    }
    Some(out)
}

#[cfg(test)]
pub fn canonical_golden_v2_frames() -> Vec<(&'static str, Vec<u8>)> {
    let png_sig = [0x89u8, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    let hello = encode_hello_atlas(2048, 2048, 64, 32, "GTNH 2.9.0", &png_sig);

    let near_single_quad = SubchunkMesh {
        dim: 0,
        cx: -2,
        cy: 4,
        cz: 7,
        layer: RenderLayer::Opaque,
        vertices: vec![
            Vertex36 {
                pos: [0.0, 1.0, 1.0],
                normal: [0.0, 1.0, 0.0],
                uv: [0.0, 0.5],
                color_rgba: [255, 255, 255, 255],
            },
            Vertex36 {
                pos: [1.0, 1.0, 1.0],
                normal: [0.0, 1.0, 0.0],
                uv: [0.5, 0.5],
                color_rgba: [212, 212, 212, 255],
            },
            Vertex36 {
                pos: [1.0, 1.0, 0.0],
                normal: [0.0, 1.0, 0.0],
                uv: [0.5, 1.0],
                color_rgba: [168, 168, 168, 255],
            },
            Vertex36 {
                pos: [0.0, 1.0, 0.0],
                normal: [0.0, 1.0, 0.0],
                uv: [0.0, 1.0],
                color_rgba: [240, 224, 192, 255],
            },
        ],
        indices: vec![0, 1, 2, 0, 2, 3],
    };
    let near_v2 = encode_near_subchunk_mesh(&near_single_quad);

    let dh_tile = DhCompactTileMesh {
        dim: 0,
        tier: 1,
        rx: -3,
        rz: 5,
        vertices: vec![
            CompactDhVert12 {
                ix: 0,
                iy: 64,
                iz: 16,
                r: 92,
                g: 158,
                b: 72,
                tex_tile_id: 1,
                packed_light: 0xF0,
                flags: 0x00,
            },
            CompactDhVert12 {
                ix: 16,
                iy: 64,
                iz: 16,
                r: 92,
                g: 158,
                b: 72,
                tex_tile_id: 1,
                packed_light: 0xF0,
                flags: 0x00,
            },
            CompactDhVert12 {
                ix: 16,
                iy: 64,
                iz: 0,
                r: 92,
                g: 158,
                b: 72,
                tex_tile_id: 1,
                packed_light: 0xF0,
                flags: 0x00,
            },
            CompactDhVert12 {
                ix: 0,
                iy: 64,
                iz: 0,
                r: 92,
                g: 158,
                b: 72,
                tex_tile_id: 1,
                packed_light: 0xF0,
                flags: 0x00,
            },
        ],
    };
    let dh_compact = encode_dh_lod_compact_tile(&dh_tile);

    let unload_dh = encode_mesh_unload(UNLOAD_KIND_DH_TILE, 0, -3, 1, 5);

    let beacon = encode_entity_batch(&PlayerBeacon {
        dim: 0,
        x: -240.5,
        y: 65.0,
        z: 132.25,
        yaw_deg: 180.0,
        look_block: Some([-240, 64, 130]),
    });

    let focus = encode_camera_focus(&CameraFocus {
        dim: 0,
        x: -240.5,
        y: 65.0,
        z: 132.25,
        mode: FOCUS_MODE_IMMERSIVE | FOCUS_MODE_BASE_ANCHOR | FOCUS_MODE_SUPPORTS_LZ4,
        immersive: true,
        use_base_anchor: true,
        supports_lz4: true,
        near_radius: 4,
        dh_flags: 0x12,
        dh_range: 2,
        dh_quality: 1,
        dh_enabled: true,
    });

    // 4-quad subchunk mesh (16 Vertex36 = 576B + 24 indices = 96B + 25B header = 697B >= 512B)
    let mut multi_verts = Vec::with_capacity(16);
    let mut multi_idxs = Vec::with_capacity(24);
    for q in 0..4u32 {
        let x0 = q as f32;
        let x1 = x0 + 1.0;
        let base = multi_verts.len() as u32;
        multi_verts.extend_from_slice(&[
            Vertex36 {
                pos: [x0, 1.0, 1.0],
                normal: [0.0, 1.0, 0.0],
                uv: [0.0, 0.0],
                color_rgba: [255, 255, 255, 255],
            },
            Vertex36 {
                pos: [x1, 1.0, 1.0],
                normal: [0.0, 1.0, 0.0],
                uv: [0.25, 0.0],
                color_rgba: [255, 255, 255, 255],
            },
            Vertex36 {
                pos: [x1, 1.0, 0.0],
                normal: [0.0, 1.0, 0.0],
                uv: [0.25, 0.25],
                color_rgba: [255, 255, 255, 255],
            },
            Vertex36 {
                pos: [x0, 1.0, 0.0],
                normal: [0.0, 1.0, 0.0],
                uv: [0.0, 0.25],
                color_rgba: [255, 255, 255, 255],
            },
        ]);
        multi_idxs.extend_from_slice(&[base, base + 1, base + 2, base, base + 2, base + 3]);
    }
    let plain_multi = encode_near_subchunk_mesh(&SubchunkMesh {
        dim: 0,
        cx: 1,
        cy: 5,
        cz: -3,
        layer: RenderLayer::Opaque,
        vertices: multi_verts,
        indices: multi_idxs,
    });
    let lz4_multi = compress_frame_lz4(&plain_multi);
    assert_eq!(lz4_multi[0], MSG_NEAR_SUBCHUNK_MESH | MSG_LZ4_FLAG);

    vec![
        ("helloAtlasV2", hello),
        ("nearSubchunkV2", near_v2),
        ("dhCompactQuadV2", dh_compact),
        ("meshUnloadDh", unload_dh),
        ("entityBatch33", beacon),
        ("cameraFocusLz4", focus),
        ("lz4CompressedNearSubchunk", lz4_multi),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_v2_subchunk_mesh_vertex36_header_and_sizes() {
        let mesh = SubchunkMesh {
            dim: 0,
            cx: -2,
            cy: 4,
            cz: 7,
            layer: RenderLayer::EuPower,
            vertices: vec![
                Vertex36 {
                    pos: [0.0, 0.0, 0.0],
                    normal: [0.0, 1.0, 0.0],
                    uv: [0.0, 0.0],
                    color_rgba: [255, 255, 255, 255],
                },
                Vertex36 {
                    pos: [1.0, 0.0, 0.0],
                    normal: [0.0, 1.0, 0.0],
                    uv: [1.0, 0.0],
                    color_rgba: [200, 180, 160, 255],
                },
                Vertex36 {
                    pos: [1.0, 0.0, 1.0],
                    normal: [0.0, 1.0, 0.0],
                    uv: [1.0, 1.0],
                    color_rgba: [120, 120, 120, 255],
                },
            ],
            indices: vec![0, 1, 2],
        };
        let bytes = encode_near_subchunk_mesh(&mesh);
        assert_eq!(bytes[0], MSG_NEAR_SUBCHUNK_MESH);
        let payload_len = u32::from_le_bytes(bytes[1..5].try_into().unwrap()) as usize;
        assert_eq!(payload_len, bytes.len() - 5);
        assert_eq!(payload_len, 25 + 3 * 36 + 3 * 4);
        // Check 2nd vertex RGBA at 5 + 25 + 36 + 32
        let rgba_off = 5 + 25 + 36 + 32;
        assert_eq!(&bytes[rgba_off..rgba_off + 4], &[200, 180, 160, 255]);
    }

    #[test]
    fn lz4_wire_frame_threshold_roundtrip_and_64mb_cap() {
        // Frames < 512B payload stay uncompressed
        let small = wrap_frame(MSG_TELEMETRY_TICK, &[0x41; 511]);
        let not_compressed = compress_frame_lz4(&small);
        assert_eq!(not_compressed, small);
        assert_eq!(not_compressed[0], MSG_TELEMETRY_TICK);

        // Compressible frames >= 512B get 0x80 high bit and 4B uncompressedLen prefix
        let payload = vec![0x5Au8; 1024];
        let plain = wrap_frame(MSG_NEAR_SUBCHUNK_MESH, &payload);
        let comp = compress_frame_lz4(&plain);
        assert_eq!(comp[0], MSG_NEAR_SUBCHUNK_MESH | MSG_LZ4_FLAG);
        assert!(comp.len() < plain.len());
        let outer_len = u32::from_le_bytes(comp[1..5].try_into().unwrap()) as usize;
        assert_eq!(outer_len + 5, comp.len());
        let uncomp_len = u32::from_le_bytes(comp[5..9].try_into().unwrap()) as usize;
        assert_eq!(uncomp_len, 1024);

        let (msg_type, recovered) = decompress_frame_if_lz4(&comp).expect("lz4 frame decode");
        assert_eq!(msg_type, MSG_NEAR_SUBCHUNK_MESH);
        assert_eq!(recovered, payload);

        // Plain frames pass through decompress_frame_if_lz4 seamlessly
        let (p_type, p_body) = decompress_frame_if_lz4(&small).expect("plain frame decode");
        assert_eq!(p_type, MSG_TELEMETRY_TICK);
        assert_eq!(p_body.len(), 511);

        // Malicious > 64 MiB uncompressedPayloadLen rejected without allocating
        let mut bomb = vec![MSG_NEAR_SUBCHUNK_MESH | MSG_LZ4_FLAG];
        bomb.extend_from_slice(&5u32.to_le_bytes());
        bomb.extend_from_slice(&((MAX_LZ4_UNCOMPRESSED_LEN as u32) + 1).to_le_bytes());
        bomb.push(0x00);
        assert!(decompress_frame_if_lz4(&bomb).is_none());
    }

    #[test]
    fn encodes_dh_compact_quads_dh_atlas_unload_entity_alerts_and_patches() {
        let dh = DhCompactTileMesh {
            dim: -1,
            tier: 2,
            rx: 4,
            rz: -7,
            vertices: vec![
                CompactDhVert12 {
                    ix: 0,
                    iy: 70,
                    iz: 4,
                    r: 120,
                    g: 80,
                    b: 60,
                    tex_tile_id: 3,
                    packed_light: 0xF4,
                    flags: 0x00,
                };
                4
            ],
        };
        let dh_bytes = encode_dh_lod_compact_tile(&dh);
        assert_eq!(dh_bytes[0], MSG_DH_LOD_TILE_MESH);
        let p = &dh_bytes[5..];
        assert_eq!(p.len(), 21 + 4 * 12);
        assert_eq!(i32::from_le_bytes(p[0..4].try_into().unwrap()), -1);
        assert_eq!(p[4], 2);
        assert_eq!(u32::from_le_bytes(p[13..17].try_into().unwrap()), 4);
        assert_eq!(
            u32::from_le_bytes(p[17..21].try_into().unwrap()),
            DH_COMPACT_QUAD_FLAG | 1
        );

        let dh_atlas = encode_dh_block_atlas(256, 256, &[0x89, 0x50, 0x4E, 0x47]);
        assert_eq!(dh_atlas[0], MSG_DH_LOD_TILE_MESH);
        assert_eq!(dh_atlas[5 + 4], DH_ATLAS_TIER_MARKER);
        assert_eq!(
            u32::from_le_bytes(dh_atlas[5 + 13..5 + 17].try_into().unwrap()),
            4
        );

        let unload = encode_mesh_unload(UNLOAD_KIND_NEAR_SUBCHUNK, 0, -2, 5, 9);
        assert_eq!(unload[0], MSG_MESH_UNLOAD);
        assert_eq!(unload.len(), 5 + 17);
        assert_eq!(unload[5], UNLOAD_KIND_NEAR_SUBCHUNK);

        let entity = encode_entity_batch(&PlayerBeacon {
            dim: 0,
            x: 10.5,
            y: 64.0,
            z: -3.0,
            yaw_deg: 90.0,
            look_block: Some([11, 64, -3]),
        });
        assert_eq!(entity[0], MSG_ENTITY_BATCH);
        assert_eq!(entity.len(), 5 + 33);
        assert_eq!(entity[5 + 20], 1);
        assert_eq!(
            i32::from_le_bytes(entity[5 + 21..5 + 25].try_into().unwrap()),
            11
        );

        let alerts = encode_alert_beacons(&[AlertBeacon {
            x: 3,
            y: 8,
            z: 0,
            severity: "maintenance".into(),
            kind: "wrench".into(),
            label: "EBF Maintenance".into(),
            detail: "Needs Wrench".into(),
        }]);
        assert_eq!(alerts[0], MSG_ALERT_BEACONS);
        let alert_json: serde_json::Value = serde_json::from_slice(&alerts[5..]).unwrap();
        assert_eq!(alert_json["alerts"][0]["label"], "EBF Maintenance");

        let patches = encode_atlas_tile_patches(&[AtlasTilePatch {
            dest_x: 64,
            dest_y: 128,
            width: 64,
            height: 64,
            png_bytes: vec![1, 2, 3, 4],
        }]);
        assert_eq!(patches[0], MSG_ATLAS_TILE_PATCH);
        assert_eq!(patches.len(), 5 + 2 + 12 + 4);
    }

    #[test]
    fn decodes_inspect_requests_and_encodes_headless_native_inspect_responses() {
        let start = wrap_frame(
            MSG_INSPECT_REQUEST,
            br#"{"dim":0,"fx":3.5,"fy":8.2,"fz":-0.4}"#,
        );
        assert_eq!(
            decode_inspect_request(&start),
            Some(InspectRequest::Start {
                dim: 0,
                fx: 3.5,
                fy: 8.2,
                fz: -0.4
            })
        );

        let cancel = wrap_frame(MSG_INSPECT_REQUEST, br#"{"cancel":true}"#);
        assert_eq!(decode_inspect_request(&cancel), Some(InspectRequest::Cancel));

        let validate = wrap_frame(
            MSG_INSPECT_REQUEST,
            br#"{"validateId":"card-1","dim":-1,"x":10,"y":65,"z":-4,"expectedName":"Electric Blast Furnace","liveRefresh":true}"#,
        );
        assert_eq!(
            decode_inspect_request(&validate),
            Some(InspectRequest::Validate {
                validate_id: "card-1".into(),
                dim: Some(-1),
                x: 10,
                y: 65,
                z: -4,
                expected_name: "Electric Blast Furnace".into(),
                live_refresh: true,
            })
        );

        let poll = wrap_frame(
            MSG_INSPECT_REQUEST,
            br#"{"pollBlocks":[[3,8,0,0],[16,8,12]]}"#,
        );
        assert_eq!(
            decode_inspect_request(&poll),
            Some(InspectRequest::PollBlocks {
                blocks: vec![
                    PollBlockTarget {
                        x: 3,
                        y: 8,
                        z: 0,
                        dim: Some(0)
                    },
                    PollBlockTarget {
                        x: 16,
                        y: 8,
                        z: 12,
                        dim: None
                    },
                ]
            })
        );

        assert!(decode_inspect_request(&wrap_frame(MSG_INSPECT_REQUEST, b"{bad")).is_none());

        let resp_frame = encode_inspect_response(&InspectResponse {
            headless_native: true,
            x: 3,
            y: 8,
            z: 0,
            meta: 0,
            name: "Electric Blast Furnace".into(),
            mod_name: "gregtech".into(),
            category: "machine".into(),
            status: "Running".into(),
            status_color: "#34c759".into(),
            progress: 0.5,
            progress_text: "50%".into(),
            eu_text: "120 EU/t".into(),
            lines: vec!["Tier: MV".into()],
            items: vec![],
            waila_error: None,
            validate_id: None,
            is_valid: None,
        });
        assert_eq!(resp_frame[0], MSG_INSPECT_RESPONSE);
        let parsed: serde_json::Value = serde_json::from_slice(&resp_frame[5..]).unwrap();
        assert_eq!(parsed["headlessNative"], true);
        assert_eq!(parsed["mod"], "gregtech");
        assert_eq!(parsed["name"], "Electric Blast Furnace");

        let wp_frame = encode_widget_poll_response(&[AssignedBlockMetric {
            x: 3,
            y: 8,
            z: 0,
            name: "Electric Blast Furnace".into(),
            status: "Running".into(),
            progress: Some(0.75),
            progress_text: Some("75%".into()),
            eu_stored: None,
            eu_capacity: None,
            eu_stored_num: Some(12_000.0),
            eu_capacity_num: Some(16_000.0),
            eu_percent: Some(75.0),
            eu_rate: Some("120 EU/t".into()),
            eu_rate_num: Some(120.0),
            fluid_name: None,
            fluid_stored: None,
            fluid_capacity: None,
            fluid_percent: None,
            item_name: None,
            item_count: None,
            item_capacity: None,
            drawer_slots: None,
        }]);
        assert_eq!(wp_frame[0], MSG_INSPECT_RESPONSE);
        let wp_json: serde_json::Value = serde_json::from_slice(&wp_frame[5..]).unwrap();
        assert_eq!(wp_json["widgetPoll"], true);
        assert_eq!(wp_json["blocks"][0]["euRateNum"], 120.0);
    }

    #[test]
    fn decodes_client_perf_with_swift_rss_mb_casing() {
        let json = r#"{"timestampMs":1700000000000,"fps":90.0,"avgFrameMs":11.1,"p95FrameMs":11.8,"maxFrameMs":13.2,"rssMB":412.5,"activeMeshes":42,"activeTriangles":98000,"pendingMeshes":0,"mode":"diorama","xrayFilter":"All|stock-mtlx","maxY":256}"#;
        let frame = wrap_frame(MSG_CLIENT_PERF, json.as_bytes());
        let (snap, raw) = decode_client_perf(&frame).expect("Swift rssMB payload must decode");
        assert_eq!(snap.timestamp_ms, 1_700_000_000_000);
        assert_eq!(snap.fps, 90.0);
        assert_eq!(snap.rss_mb, 412.5);
        assert_eq!(snap.active_meshes, 42);
        assert_eq!(raw, json);
    }

    #[test]
    fn encodes_hello_atlas_v2_with_utf8_name_and_png_bytes() {
        let png = [0x89u8, 0x50, 0x4E, 0x47, 1, 2, 3, 4];
        let world = "GTNH 2.9.0 — Base";
        let frame = encode_hello_atlas(2048, 1024, 64, 32, world, &png);
        assert_eq!(frame[0], MSG_HELLO_ATLAS);
        let payload_len = u32::from_le_bytes(frame[1..5].try_into().unwrap()) as usize;
        assert_eq!(payload_len, frame.len() - 5);
        let p = &frame[5..];
        assert_eq!(u32::from_le_bytes(p[0..4].try_into().unwrap()), 2);
        assert_eq!(PROTOCOL_VERSION, 2);
        assert_eq!(u32::from_le_bytes(p[4..8].try_into().unwrap()), 2048);
        assert_eq!(u32::from_le_bytes(p[8..12].try_into().unwrap()), 1024);
        assert_eq!(u16::from_le_bytes(p[12..14].try_into().unwrap()), 64);
        assert_eq!(u16::from_le_bytes(p[14..16].try_into().unwrap()), 32);
        let name_len = u32::from_le_bytes(p[16..20].try_into().unwrap()) as usize;
        assert_eq!(std::str::from_utf8(&p[20..20 + name_len]).unwrap(), world);
        let png_off = 20 + name_len;
        let png_len = u32::from_le_bytes(p[png_off..png_off + 4].try_into().unwrap()) as usize;
        assert_eq!(png_len, png.len());
        assert_eq!(&p[png_off + 4..png_off + 4 + png_len], &png);
    }

    #[test]
    fn encodes_telemetry_json_with_camel_case_fields() {
        let tick = TelemetryTick {
            world: "GTNH".to_string(),
            mode: "demo".to_string(),
            dim: 0,
            dim_name: "Overworld".to_string(),
            tps: 20.0,
            mspt: 9.5,
            near_subchunks: 18,
            dh_tiles: 0,
            total_triangles: 42_000,
            origin_x: -240,
            origin_y: 64,
            origin_z: 132,
        };
        let frame = encode_telemetry(&tick);
        assert_eq!(frame[0], MSG_TELEMETRY_TICK);
        let len = u32::from_le_bytes(frame[1..5].try_into().unwrap()) as usize;
        assert_eq!(len, frame.len() - 5);
        let val: serde_json::Value = serde_json::from_slice(&frame[5..]).unwrap();
        assert_eq!(val["world"], "GTNH");
        assert_eq!(val["dim"], 0);
        assert_eq!(val["dimName"], "Overworld");
        assert_eq!(val["nearSubchunks"], 18);
        assert_eq!(val["totalTriangles"], 42_000);
        assert_eq!(val["originX"], -240);
    }

    #[test]
    fn decodes_camera_focus_lz4_capability_dh_fields_and_rejects_malformed_frames() {
        let mut payload = Vec::with_capacity(19);
        payload.extend_from_slice(&(-1i32).to_le_bytes());
        payload.extend_from_slice(&(-240.5f32).to_le_bytes());
        payload.extend_from_slice(&(64.0f32).to_le_bytes());
        payload.extend_from_slice(&(132.25f32).to_le_bytes());
        payload.push(0x07); // immersive (0x01) + useBaseAnchor (0x02) + supportsLz4 (0x04)
        payload.push(4);
        payload.push(0x35); // dh_range=5, dh_quality=3
        let frame = wrap_frame(MSG_CAMERA_FOCUS, &payload);

        let cf = decode_camera_focus(&frame).expect("valid camera focus");
        assert_eq!(cf.dim, -1);
        assert!((cf.x + 240.5).abs() < 1e-4);
        assert!((cf.y - 64.0).abs() < 1e-4);
        assert!((cf.z - 132.25).abs() < 1e-4);
        assert_eq!(cf.mode, 0x07);
        assert!(cf.immersive);
        assert!(cf.use_base_anchor);
        assert!(cf.supports_lz4);
        assert_eq!(cf.near_radius, 4);
        assert_eq!(cf.dh_flags, 0x35);
        assert_eq!(cf.dh_range, 5);
        assert_eq!(cf.dh_quality, 3);
        assert!(cf.dh_enabled);

        // Round-trip encode_camera_focus
        let reencoded = encode_camera_focus(&cf);
        assert_eq!(reencoded, frame);

        // Truncated or wrong opcode returns None
        assert!(decode_camera_focus(&frame[..4]).is_none());
        assert!(decode_camera_focus(&frame[..23]).is_none());
        let mut bad_op = frame.clone();
        bad_op[0] = MSG_TELEMETRY_TICK;
        assert!(decode_camera_focus(&bad_op).is_none());

        // Declared payload_len < 19 or > actual frame length rejected
        let mut short_hdr = frame.clone();
        short_hdr[1..5].copy_from_slice(&18u32.to_le_bytes());
        assert!(decode_camera_focus(&short_hdr).is_none());
        let mut long_hdr = frame.clone();
        long_hdr[1..5].copy_from_slice(&40u32.to_le_bytes());
        assert!(decode_camera_focus(&long_hdr).is_none());

        // Quality bits set with low-nibble range == 0 -> dh_enabled must be false while preserving dh_quality
        let mut dh_off_payload = payload.clone();
        dh_off_payload[16] = 0x01; // immersive=true, useBaseAnchor=false, supportsLz4=false
        dh_off_payload[18] = 0x20; // quality=2, range=0 (Off)
        let cf_off = decode_camera_focus(&wrap_frame(MSG_CAMERA_FOCUS, &dh_off_payload)).expect("dh off focus");
        assert!(!cf_off.use_base_anchor);
        assert!(!cf_off.supports_lz4);
        assert_eq!(cf_off.dh_flags, 0x20);
        assert_eq!(cf_off.dh_range, 0);
        assert_eq!(cf_off.dh_quality, 2);
        assert!(!cf_off.dh_enabled);

        // Non-finite (NaN / Inf) coordinates must be rejected
        for bad_val in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY] {
            for offset in [4usize, 8, 12] {
                let mut bad_coord = payload.clone();
                bad_coord[offset..offset + 4].copy_from_slice(&bad_val.to_le_bytes());
                assert!(decode_camera_focus(&wrap_frame(MSG_CAMERA_FOCUS, &bad_coord)).is_none());
            }
        }
    }

    #[test]
    fn client_perf_decodes_thermal_state_and_extracts_selftest_json() {
        let with_thermal = r#"{"timestampMs":1700000000001,"fps":90.0,"avgFrameMs":11.1,"p95FrameMs":11.5,"maxFrameMs":12.0,"rssMB":380.0,"activeMeshes":20,"activeTriangles":50000,"pendingMeshes":0,"mode":"immersive","xrayFilter":"All","maxY":256,"thermalState":"fair"}"#;
        let (snap, _) = decode_client_perf(&wrap_frame(MSG_CLIENT_PERF, with_thermal.as_bytes()))
            .expect("thermalState decode");
        assert_eq!(snap.thermal_state.as_deref(), Some("fair"));

        let self_test = r#"{"selfTestReport":true,"passed":true,"checks":12}"#;
        let st_frame = wrap_frame(MSG_CLIENT_PERF, self_test.as_bytes());
        assert!(decode_client_perf(&st_frame).is_none());
        assert_eq!(decode_client_perf_json(&st_frame).as_deref(), Some(self_test));
    }

    #[test]
    fn client_perf_supports_rss_mb_alias_and_rejects_invalid_inputs() {
        let legacy_json = r#"{"timestampMs":1,"fps":60.0,"avgFrameMs":16.6,"p95FrameMs":17.0,"maxFrameMs":19.0,"rssMb":256.0,"activeMeshes":5,"activeTriangles":100,"pendingMeshes":0,"mode":"immersive","xrayFilter":"All","maxY":256}"#;
        let frame = wrap_frame(MSG_CLIENT_PERF, legacy_json.as_bytes());
        let (snap, _) = decode_client_perf(&frame).expect("rssMb alias should decode");
        assert_eq!(snap.rss_mb, 256.0);

        assert!(decode_client_perf(&[]).is_none());
        assert!(decode_client_perf(&wrap_frame(MSG_TELEMETRY_TICK, legacy_json.as_bytes())).is_none());
        assert!(decode_client_perf(&wrap_frame(MSG_CLIENT_PERF, b"{bad json")).is_none());
        let mut truncated = frame.clone();
        truncated.pop();
        assert!(decode_client_perf(&truncated).is_none());
    }

    #[test]
    fn render_layer_all_matches_sequential_discriminants() {
        assert_eq!(RenderLayer::ALL.len(), RenderLayer::COUNT);
        for (idx, layer) in RenderLayer::ALL.iter().enumerate() {
            assert_eq!(*layer as usize, idx);
        }
    }

    #[test]
    fn verifies_golden_v2_frames_fixture_bit_for_bit() {
        let golden_path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("..")
            .join("protocol")
            .join("golden-v2-frames.json");
        let raw_json = std::fs::read_to_string(&golden_path)
            .unwrap_or_else(|e| panic!("missing {:?}: {}", golden_path, e));
        let doc: serde_json::Value =
            serde_json::from_str(&raw_json).expect("valid golden-v2-frames.json");
        assert_eq!(doc["protocolVersion"], 2);

        let frames_obj = doc["frames"]
            .as_object()
            .expect("golden-v2-frames.json must have 'frames' object");

        for (name, expected_bytes) in canonical_golden_v2_frames() {
            let hex_str = frames_obj
                .get(name)
                .and_then(|v| v.as_str())
                .unwrap_or_else(|| panic!("missing frame '{}' in golden-v2-frames.json", name));
            assert_eq!(
                hex_str,
                hex_encode(&expected_bytes),
                "golden frame '{}' drifted from canonical Rust v2 wire output",
                name
            );
            let decoded_bytes = hex_decode(hex_str).expect("valid hex string");
            assert_eq!(decoded_bytes, expected_bytes);
        }

        // Also verify LZ4 decompression & CameraFocus decoding on golden frames
        let lz4_bytes = hex_decode(frames_obj["lz4CompressedNearSubchunk"].as_str().unwrap()).unwrap();
        assert_eq!(lz4_bytes[0], MSG_NEAR_SUBCHUNK_MESH | MSG_LZ4_FLAG);
        let (op, plain_payload) = decompress_frame_if_lz4(&lz4_bytes).expect("golden LZ4 decompress");
        assert_eq!(op, MSG_NEAR_SUBCHUNK_MESH);
        assert_eq!(plain_payload.len(), 25 + 16 * 36 + 24 * 4);

        let focus_bytes = hex_decode(frames_obj["cameraFocusLz4"].as_str().unwrap()).unwrap();
        let cf = decode_camera_focus(&focus_bytes).expect("golden cameraFocusLz4");
        assert!(cf.supports_lz4);
        assert!(cf.immersive);
        assert!(cf.use_base_anchor);
        assert_eq!(cf.dh_range, 2);
        assert_eq!(cf.dh_quality, 1);
    }
}
