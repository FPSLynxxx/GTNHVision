use serde::Serialize;

pub const PROTOCOL_VERSION: u32 = 1;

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

#[derive(Debug, Clone, Copy)]
pub struct Vertex32 {
    pub pos: [f32; 3],
    pub normal: [f32; 3],
    pub uv: [f32; 2],
}

#[derive(Debug, Clone)]
pub struct SubchunkMesh {
    pub dim: i32,
    pub cx: i32,
    pub cy: i32,
    pub cz: i32,
    pub layer: RenderLayer,
    pub vertices: Vec<Vertex32>,
    pub indices: Vec<u32>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TelemetryTick {
    pub world: String,
    pub mode: String,
    pub tps: f32,
    pub mspt: f32,
    pub near_subchunks: usize,
    pub dh_tiles: usize,
    pub total_triangles: usize,
    pub origin_x: i32,
    pub origin_y: i32,
    pub origin_z: i32,
}

#[derive(Debug, Clone, Copy)]
pub struct CameraFocus {
    pub dim: i32,
    pub x: f32,
    pub y: f32,
    pub z: f32,
    pub mode: u8,
    pub near_radius: u8,
    pub dh_enabled: bool,
}

fn wrap_frame(msg_type: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + payload.len());
    out.push(msg_type);
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(payload);
    out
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

pub fn encode_near_subchunk_mesh(mesh: &SubchunkMesh) -> Vec<u8> {
    let v_bytes = mesh.vertices.len() * 32;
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
    }
    for &idx in &mesh.indices {
        payload.extend_from_slice(&idx.to_le_bytes());
    }
    wrap_frame(MSG_NEAR_SUBCHUNK_MESH, &payload)
}

pub fn encode_telemetry(tick: &TelemetryTick) -> Vec<u8> {
    let json = serde_json::to_vec(tick).unwrap_or_default();
    wrap_frame(MSG_TELEMETRY_TICK, &json)
}

#[derive(Debug, Clone, serde::Deserialize)]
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
}

pub fn decode_client_perf(frame: &[u8]) -> Option<(ClientPerfSnapshot, String)> {
    if frame.len() < 5 || frame[0] != MSG_CLIENT_PERF {
        return None;
    }
    let payload_len = u32::from_le_bytes(frame[1..5].try_into().ok()?) as usize;
    if frame.len() < 5 + payload_len {
        return None;
    }
    let raw = std::str::from_utf8(&frame[5..5 + payload_len]).ok()?;
    let snap: ClientPerfSnapshot = serde_json::from_str(raw).ok()?;
    Some((snap, raw.to_string()))
}

pub fn decode_camera_focus(frame: &[u8]) -> Option<CameraFocus> {
    if frame.len() < 5 || frame[0] != MSG_CAMERA_FOCUS {
        return None;
    }
    let payload = &frame[5..];
    if payload.len() < 19 {
        return None;
    }
    let dim = i32::from_le_bytes(payload[0..4].try_into().ok()?);
    let x = f32::from_le_bytes(payload[4..8].try_into().ok()?);
    let y = f32::from_le_bytes(payload[8..12].try_into().ok()?);
    let z = f32::from_le_bytes(payload[12..16].try_into().ok()?);
    let mode = payload[16];
    let near_radius = payload[17];
    let dh_enabled = payload[18] != 0;
    Some(CameraFocus {
        dim,
        x,
        y,
        z,
        mode,
        near_radius,
        dh_enabled,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_subchunk_mesh_header_and_sizes() {
        let mesh = SubchunkMesh {
            dim: 0,
            cx: -2,
            cy: 4,
            cz: 7,
            layer: RenderLayer::EuPower,
            vertices: vec![
                Vertex32 { pos: [0.0, 0.0, 0.0], normal: [0.0, 1.0, 0.0], uv: [0.0, 0.0] },
                Vertex32 { pos: [1.0, 0.0, 0.0], normal: [0.0, 1.0, 0.0], uv: [1.0, 0.0] },
                Vertex32 { pos: [1.0, 0.0, 1.0], normal: [0.0, 1.0, 0.0], uv: [1.0, 1.0] },
            ],
            indices: vec![0, 1, 2],
        };
        let bytes = encode_near_subchunk_mesh(&mesh);
        assert_eq!(bytes[0], MSG_NEAR_SUBCHUNK_MESH);
        let payload_len = u32::from_le_bytes(bytes[1..5].try_into().unwrap()) as usize;
        assert_eq!(payload_len, bytes.len() - 5);
        assert_eq!(payload_len, 25 + 3 * 32 + 3 * 4);
    }

    #[test]
    fn decodes_client_perf_with_swift_rss_mb_casing() {
        let json = r#"{"timestampMs":1700000000000,"fps":90.0,"avgFrameMs":11.1,"p95FrameMs":11.8,"maxFrameMs":13.2,"rssMB":412.5,"activeMeshes":42,"activeTriangles":98000,"pendingMeshes":0,"mode":"diorama","xrayFilter":"All|stock-mtlx","maxY":256}"#;
        let frame = wrap_frame(MSG_CLIENT_PERF, json.as_bytes());
        let (snap, raw) = decode_client_perf(&frame).expect("Swift rssMB payload must decode");
        assert_eq!(snap.fps, 90.0);
        assert_eq!(snap.rss_mb, 412.5);
        assert_eq!(snap.active_meshes, 42);
        assert_eq!(raw, json);
    }
}
