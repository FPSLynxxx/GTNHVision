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
    pub use_base_anchor: bool,
    pub near_radius: u8,
    pub dh_flags: u8,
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
    #[serde(default)]
    pub thermal_state: Option<String>,
}

/// Extracts raw UTF-8 JSON payload from any `0x0A` (`MSG_CLIENT_PERF` / `SelfTestReport`) frame.
pub fn decode_client_perf_json(frame: &[u8]) -> Option<&str> {
    if frame.len() < 5 || frame[0] != MSG_CLIENT_PERF {
        return None;
    }
    let payload_len = u32::from_le_bytes(frame[1..5].try_into().ok()?) as usize;
    if frame.len() < 5 + payload_len {
        return None;
    }
    std::str::from_utf8(&frame[5..5 + payload_len]).ok()
}

pub fn decode_client_perf(frame: &[u8]) -> Option<(ClientPerfSnapshot, String)> {
    let raw = decode_client_perf_json(frame)?;
    let snap: ClientPerfSnapshot = serde_json::from_str(raw).ok()?;
    Some((snap, raw.to_string()))
}

pub fn decode_camera_focus(frame: &[u8]) -> Option<CameraFocus> {
    if frame.len() < 5 || frame[0] != MSG_CAMERA_FOCUS {
        return None;
    }
    let payload_len = u32::from_le_bytes(frame[1..5].try_into().ok()?) as usize;
    if payload_len < 19 || frame.len() < 5 + payload_len {
        return None;
    }
    let payload = &frame[5..5 + payload_len];
    let dim = i32::from_le_bytes(payload[0..4].try_into().ok()?);
    let x = f32::from_le_bytes(payload[4..8].try_into().ok()?);
    let y = f32::from_le_bytes(payload[8..12].try_into().ok()?);
    let z = f32::from_le_bytes(payload[12..16].try_into().ok()?);
    if !x.is_finite() || !y.is_finite() || !z.is_finite() {
        return None;
    }
    let mode = payload[16];
    let use_base_anchor = (mode & 0x02) != 0;
    let near_radius = payload[17];
    let dh_flags = payload[18];
    let dh_enabled = (dh_flags & 0x0F) != 0;
    Some(CameraFocus {
        dim,
        x,
        y,
        z,
        mode,
        use_base_anchor,
        near_radius,
        dh_flags,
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

    #[test]
    fn encodes_hello_atlas_with_utf8_name_and_png_bytes() {
        let png = [0x89u8, 0x50, 0x4E, 0x47, 1, 2, 3, 4];
        let world = "GTNH 2.9.0 — Base";
        let frame = encode_hello_atlas(2048, 1024, 64, 32, world, &png);
        assert_eq!(frame[0], MSG_HELLO_ATLAS);
        let payload_len = u32::from_le_bytes(frame[1..5].try_into().unwrap()) as usize;
        assert_eq!(payload_len, frame.len() - 5);
        let p = &frame[5..];
        assert_eq!(u32::from_le_bytes(p[0..4].try_into().unwrap()), PROTOCOL_VERSION);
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
        assert_eq!(val["nearSubchunks"], 18);
        assert_eq!(val["totalTriangles"], 42_000);
        assert_eq!(val["originX"], -240);
    }

    #[test]
    fn decodes_camera_focus_and_rejects_malformed_frames() {
        let mut payload = Vec::with_capacity(19);
        payload.extend_from_slice(&(-1i32).to_le_bytes());
        payload.extend_from_slice(&(-240.5f32).to_le_bytes());
        payload.extend_from_slice(&(64.0f32).to_le_bytes());
        payload.extend_from_slice(&(132.25f32).to_le_bytes());
        payload.push(0x03); // immersive + useBaseAnchor
        payload.push(4);
        payload.push(0x12);
        let frame = wrap_frame(MSG_CAMERA_FOCUS, &payload);

        let cf = decode_camera_focus(&frame).expect("valid camera focus");
        assert_eq!(cf.dim, -1);
        assert!((cf.x + 240.5).abs() < 1e-4);
        assert!((cf.y - 64.0).abs() < 1e-4);
        assert!((cf.z - 132.25).abs() < 1e-4);
        assert_eq!(cf.mode, 0x03);
        assert!(cf.use_base_anchor);
        assert_eq!(cf.near_radius, 4);
        assert_eq!(cf.dh_flags, 0x12);
        assert!(cf.dh_enabled);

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

        // Quality bits set with low-nibble range == 0 -> dh_enabled must be false while preserving dh_flags
        let mut dh_off_payload = payload.clone();
        dh_off_payload[16] = 0x01; // immersive, useBaseAnchor=false
        dh_off_payload[18] = 0x20; // quality=2, range=0 (Off)
        let cf_off = decode_camera_focus(&wrap_frame(MSG_CAMERA_FOCUS, &dh_off_payload)).expect("dh off focus");
        assert!(!cf_off.use_base_anchor);
        assert_eq!(cf_off.dh_flags, 0x20);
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
        let (snap, _) = decode_client_perf(&wrap_frame(MSG_CLIENT_PERF, with_thermal.as_bytes())).expect("thermalState decode");
        assert_eq!(snap.thermal_state.as_deref(), Some("fair"));

        // SelfTestReport sent on 0x0A does not match ClientPerfSnapshot, but decode_client_perf_json still extracts raw JSON
        let self_test = r#"{"selfTestReport":true,"passed":true,"checks":12}"#;
        let st_frame = wrap_frame(MSG_CLIENT_PERF, self_test.as_bytes());
        assert!(decode_client_perf(&st_frame).is_none());
        assert_eq!(decode_client_perf_json(&st_frame), Some(self_test));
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
}
