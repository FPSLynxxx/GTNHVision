mod atlas;
mod dh_lod;
mod lz4_raw;
mod mesher;
mod protocol;
mod world;

use anyhow::Result;
use clap::Parser;
use futures_util::{SinkExt, StreamExt};
use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::RwLock;
use tokio_tungstenite::tungstenite::Message;
use tracing::{info, warn};

const MAX_CLIENTS: usize = 8;
const SEND_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Parser, Debug)]
#[command(name = "gtnh-bridge", about = "GTNH 2.9.0 Headless Server-Side v2 LAN WebSocket bridge for Apple Vision Pro")]
struct Args {
    /// Listen port for Vision Pro WebSocket connections
    #[arg(long, default_value_t = 8765)]
    port: u16,

    /// Optional path to GTNH 2.9.0 world folder (if omitted, serves built-in GTNH Demo Base)
    #[arg(long)]
    world: Option<PathBuf>,

    /// Initial Forge dimension ID to load (`0` Overworld, `-1` Nether, `1` The End, `180` Personal Dim)
    #[arg(long, default_value_t = 0, allow_hyphen_values = true)]
    dim: i32,

    /// Optional path to GTNH 2.9.0 mods/ folder for real modded block textures (cached in OS temp dir)
    #[arg(long)]
    mods: Option<PathBuf>,

    /// Optional path to Minecraft 1.7.10 client .jar for authentic vanilla block textures
    #[arg(long)]
    vanilla_jar: Option<PathBuf>,

    /// Center block X coordinate when loading a real world
    #[arg(long, default_value_t = 0, allow_hyphen_values = true)]
    center_x: i32,

    /// Center block Y coordinate when loading a real world
    #[arg(long, default_value_t = 65, allow_hyphen_values = true)]
    center_y: i32,

    /// Center block Z coordinate when loading a real world
    #[arg(long, default_value_t = 0, allow_hyphen_values = true)]
    center_z: i32,

    /// Near-field chunk radius around center (default 4 -> 9x9 chunks)
    #[arg(long, default_value_t = 4)]
    radius: i32,

    /// Load world, bake/load cached atlas, mesh subchunks + DH LODs, print stats, and exit
    #[arg(long, default_value_t = false)]
    dry_run: bool,

    /// Optional writable file path for AVP client perf telemetry JSONL (disabled by default to keep CWD/server dirs strictly read-only)
    #[arg(long)]
    telemetry_log: Option<PathBuf>,
}

struct DimensionSlice {
    world: world::LoadedWorld,
    subchunk_coords: Vec<(i32, i32, i32)>,
    mesh_frames: Vec<Vec<u8>>,
    alert_frame: Vec<u8>,
    beacon_frame: Vec<u8>,
    near_triangles: usize,
}

impl DimensionSlice {
    fn compile(loaded: world::LoadedWorld, atlas: &atlas::TextureAtlas) -> Self {
        let subchunk_coords: Vec<(i32, i32, i32)> = loaded
            .subchunks
            .iter()
            .map(|g| (g.cx, g.cy, g.cz))
            .collect();

        let meshes = mesher::mesh_world_subchunks(&loaded.subchunks, atlas);
        let mut near_triangles = 0usize;
        let mut mesh_frames = Vec::with_capacity(meshes.len());
        for m in &meshes {
            near_triangles += m.indices.len() / 3;
            mesh_frames.push(protocol::encode_near_subchunk_mesh(m));
        }

        let alerts = loaded.collect_alert_beacons();
        let alert_frame = protocol::encode_alert_beacons(&alerts);
        let beacon_frame = protocol::encode_entity_batch(&protocol::PlayerBeacon {
            dim: loaded.dim,
            x: loaded.origin[0] as f32 + 0.5,
            y: loaded.origin[1] as f32,
            z: loaded.origin[2] as f32 + 0.5,
            yaw_deg: 0.0,
            look_block: None,
        });

        Self {
            world: loaded,
            subchunk_coords,
            mesh_frames,
            alert_frame,
            beacon_frame,
            near_triangles,
        }
    }

    fn telemetry(&self, dh_tiles: usize, dh_quads: usize) -> protocol::TelemetryTick {
        protocol::TelemetryTick {
            world: self.world.name.clone(),
            mode: self.world.mode.clone(),
            dim: self.world.dim,
            dim_name: self.world.dim_name.clone(),
            tps: 20.0,
            mspt: 8.4,
            near_subchunks: self.world.subchunks.len(),
            dh_tiles,
            total_triangles: self.near_triangles + dh_quads * 2,
            origin_x: self.world.origin[0],
            origin_y: self.world.origin[1],
            origin_z: self.world.origin[2],
        }
    }
}

struct BridgeState {
    world_dir: Option<PathBuf>,
    default_center: [i32; 3],
    default_radius: i32,
    initial_dim: i32,
    atlas: Arc<atlas::TextureAtlas>,
    hello_frame: Vec<u8>,
    dh_atlas_frame: Vec<u8>,
    initial_patch_frame: Option<Vec<u8>>,
    dimensions: RwLock<HashMap<i32, Arc<DimensionSlice>>>,
    telemetry_log: Option<PathBuf>,
    active_clients: Arc<AtomicUsize>,
}

impl BridgeState {
    async fn get_or_load_dimension(&self, dim: i32) -> Result<Arc<DimensionSlice>> {
        if let Some(existing) = self.dimensions.read().await.get(&dim).cloned() {
            return Ok(existing);
        }

        let world_dir = self.world_dir.clone();
        let atlas = Arc::clone(&self.atlas);
        let center = self.default_center;
        let radius = self.default_radius;

        let slice = tokio::task::spawn_blocking(move || -> Result<DimensionSlice> {
            let loaded = match world_dir.as_deref() {
                Some(path) => world::load_gtnh_world_dim(
                    path,
                    dim,
                    &atlas,
                    center[0],
                    center[1],
                    center[2],
                    radius,
                )?,
                None => world::build_demo_gtnh_dimension(dim),
            };
            Ok(DimensionSlice::compile(loaded, &atlas))
        })
        .await??;

        let arc = Arc::new(slice);
        self.dimensions.write().await.insert(dim, Arc::clone(&arc));
        Ok(arc)
    }
}

struct ClientSlotGuard {
    counter: Arc<AtomicUsize>,
}

impl Drop for ClientSlotGuard {
    fn drop(&mut self) {
        self.counter.fetch_sub(1, Ordering::AcqRel);
    }
}

fn try_acquire_client_slot(counter: &Arc<AtomicUsize>) -> Option<ClientSlotGuard> {
    let mut cur = counter.load(Ordering::Acquire);
    loop {
        if cur >= MAX_CLIENTS {
            return None;
        }
        match counter.compare_exchange_weak(cur, cur + 1, Ordering::AcqRel, Ordering::Acquire) {
            Ok(_) => {
                return Some(ClientSlotGuard {
                    counter: Arc::clone(counter),
                });
            }
            Err(observed) => cur = observed,
        }
    }
}

async fn send_frame_with_timeout<S>(tx: &mut S, raw_frame: &[u8], supports_lz4: bool) -> Result<()>
where
    S: SinkExt<Message> + Unpin,
    S::Error: std::error::Error + Send + Sync + 'static,
{
    let wire = protocol::maybe_compress_frame(raw_frame, supports_lz4);
    tokio::time::timeout(SEND_TIMEOUT, tx.send(Message::Binary(wire.into())))
        .await
        .map_err(|_| {
            anyhow::anyhow!("WebSocket send timed out after {}s", SEND_TIMEOUT.as_secs())
        })??;
    Ok(())
}

fn append_telemetry_log(log_path: &Option<PathBuf>, line: String) {
    if let Some(path) = log_path.clone() {
        tokio::task::spawn_blocking(move || {
            if let Ok(mut f) = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&path)
            {
                use std::io::Write;
                let _ = writeln!(f, "{}", line);
                let _ = f.flush();
            }
        });
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "gtnh_bridge=info".into()),
        )
        .init();

    let args = Args::parse();
    if let Some(ref log_path) = args.telemetry_log {
        let log_abs = std::fs::canonicalize(log_path)
            .or_else(|_| {
                log_path
                    .parent()
                    .and_then(|p| std::fs::canonicalize(p).ok())
                    .map(|p| p.join(log_path.file_name().unwrap_or_default()))
                    .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "no parent"))
            })
            .unwrap_or_else(|_| log_path.clone());
        for ro_root in [args.world.as_deref(), args.mods.as_deref()]
            .into_iter()
            .flatten()
        {
            if let Ok(ro_abs) = std::fs::canonicalize(ro_root) {
                if log_abs.starts_with(&ro_abs) {
                    anyhow::bail!(
                        "--telemetry-log ({:?}) MUST NOT reside inside read-only server directory {:?}",
                        log_path,
                        ro_root
                    );
                }
            }
        }
    }

    let atlas = Arc::new(atlas::TextureAtlas::build(
        args.mods.as_deref(),
        args.vanilla_jar.as_deref(),
    )?);

    let loaded = match args.world.as_deref() {
        Some(path) if args.dim == 0 => {
            world::load_gtnh_world(path, &atlas, args.center_x, args.center_y, args.center_z, args.radius)?
        }
        Some(path) => world::load_gtnh_world_dim(
            path,
            args.dim,
            &atlas,
            args.center_x,
            args.center_y,
            args.center_z,
            args.radius,
        )?,
        None if args.dim == 0 => world::build_demo_gtnh_base(),
        None => world::build_demo_gtnh_dimension(args.dim),
    };

    let world_title = loaded.name.clone();
    let initial_slice = Arc::new(DimensionSlice::compile(loaded, &atlas));

    let hello_frame = protocol::encode_hello_atlas(
        atlas.width,
        atlas.height,
        atlas.tile_px,
        atlas.tiles_per_row,
        &world_title,
        &atlas.png_bytes,
    );

    let dh_ratio_png = dh_lod::build_dh_ratio_atlas_png()?;
    let dh_atlas_frame = protocol::encode_dh_block_atlas(256, 256, &dh_ratio_png);
    let initial_patch_frame = Some(protocol::encode_atlas_tile_patches(&[]));

    let dry_dh = initial_slice.world.build_dh_tiles(2, 1);
    let dry_dh_quads: usize = dry_dh.iter().map(|t| t.vertices.len() / 4).sum();
    let init_telemetry = initial_slice.telemetry(dry_dh.len(), dry_dh_quads);

    info!(
        "Ready (Protocol v{}): '{}' [dim={} {}] | {} subchunks | {} layer meshes | {} near tris | {} DH tiles ({} DH quads) | dhSqlite={}",
        protocol::PROTOCOL_VERSION,
        init_telemetry.world,
        init_telemetry.dim,
        init_telemetry.dim_name,
        init_telemetry.near_subchunks,
        initial_slice.mesh_frames.len(),
        initial_slice.near_triangles,
        dry_dh.len(),
        dry_dh_quads,
        initial_slice.world.dh_sqlite.is_some()
    );

    if args.dry_run {
        info!("Dry-run complete; exiting.");
        return Ok(());
    }

    let mut dim_map = HashMap::new();
    dim_map.insert(args.dim, initial_slice);

    let state = Arc::new(BridgeState {
        world_dir: args.world,
        default_center: [args.center_x, args.center_y, args.center_z],
        default_radius: args.radius,
        initial_dim: args.dim,
        atlas,
        hello_frame,
        dh_atlas_frame,
        initial_patch_frame,
        dimensions: RwLock::new(dim_map),
        telemetry_log: args.telemetry_log,
        active_clients: Arc::new(AtomicUsize::new(0)),
    });

    let addr = SocketAddr::from(([0, 0, 0, 0], args.port));
    let listener = TcpListener::bind(addr).await?;
    info!("GTNH Vision Bridge v2 listening on ws://0.0.0.0:{}", args.port);

    loop {
        match listener.accept().await {
            Ok((stream, peer)) => {
                let Some(slot_guard) = try_acquire_client_slot(&state.active_clients) else {
                    warn!("Rejecting {}: max clients ({}) reached", peer, MAX_CLIENTS);
                    drop(stream);
                    continue;
                };
                if let Err(e) = stream.set_nodelay(true) {
                    warn!("Failed to set TCP_NODELAY for {}: {}", peer, e);
                }
                let state = Arc::clone(&state);
                tokio::spawn(async move {
                    let _guard = slot_guard;
                    if let Err(e) = handle_client(stream, peer, state).await {
                        warn!("Client {} disconnected: {}", peer, e);
                    }
                });
            }
            Err(e) => {
                warn!("Transient accept error (continuing): {}", e);
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        }
    }
}

async fn handle_client(
    stream: TcpStream,
    peer: SocketAddr,
    state: Arc<BridgeState>,
) -> Result<()> {
    let ws = tokio_tungstenite::accept_async(stream).await?;
    info!("Vision Pro connected from {}", peer);
    let (mut tx, mut rx) = ws.split();

    let mut supports_lz4 = false;
    let mut dh_atlas_sent = false;
    let mut active_dim = state.initial_dim;
    let mut active_slice = state.get_or_load_dimension(active_dim).await?;
    let mut active_dh_keys: Vec<(i32, u8, i32, i32)> = Vec::new();
    let mut active_dh_quads = 0usize;
    let mut last_dh_cfg: (bool, u8, u8) = (false, 0, 0);
    let mut active_inspect_target: Option<(i32, f32, f32, f32)> = None;

    // 1. Send shared v2 texture atlas + empty patch capability heartbeat
    send_frame_with_timeout(&mut tx, &state.hello_frame, supports_lz4).await?;
    if let Some(ref patch_noop) = state.initial_patch_frame {
        send_frame_with_timeout(&mut tx, patch_noop, supports_lz4).await?;
    }

    // 2. Stream initial near-field subchunk meshes, alert beacons, player origin beacon & telemetry
    for frame in &active_slice.mesh_frames {
        send_frame_with_timeout(&mut tx, frame, supports_lz4).await?;
    }
    send_frame_with_timeout(&mut tx, &active_slice.alert_frame, supports_lz4).await?;
    send_frame_with_timeout(&mut tx, &active_slice.beacon_frame, supports_lz4).await?;

    let init_tick = protocol::encode_telemetry(&active_slice.telemetry(0, 0));
    send_frame_with_timeout(&mut tx, &init_tick, supports_lz4).await?;

    let mut interval = tokio::time::interval_at(
        tokio::time::Instant::now() + Duration::from_secs(1),
        Duration::from_secs(1),
    );

    loop {
        tokio::select! {
            _ = interval.tick() => {
                let tick = protocol::encode_telemetry(
                    &active_slice.telemetry(active_dh_keys.len(), active_dh_quads)
                );
                send_frame_with_timeout(&mut tx, &tick, supports_lz4).await?;
                if let Some((idim, fx, fy, fz)) = active_inspect_target {
                    if idim == active_dim {
                        let resp = active_slice.world.inspect_ray_hit(idim, fx, fy, fz);
                        let frame = protocol::encode_inspect_response(&resp);
                        send_frame_with_timeout(&mut tx, &frame, supports_lz4).await?;
                    }
                }
            }
            msg = rx.next() => {
                match msg {
                    Some(Ok(Message::Binary(data))) => {
                        if let Some(focus) = protocol::decode_camera_focus(&data) {
                            supports_lz4 = focus.supports_lz4;
                            info!(
                                "Camera focus from {}: dim={} ({:.1}, {:.1}, {:.1}) mode={:#04x} lz4={} immersive={} baseAnchor={} nearR={} dhRange={} dhQuality={}",
                                peer,
                                focus.dim,
                                focus.x,
                                focus.y,
                                focus.z,
                                focus.mode,
                                focus.supports_lz4,
                                focus.immersive,
                                focus.use_base_anchor,
                                focus.near_radius,
                                focus.dh_range,
                                focus.dh_quality
                            );

                            // Handle multi-dimension switch (`0x04 MESH_UNLOAD` old dim -> stream new dim)
                            if focus.dim != active_dim {
                                for &(cx, cy, cz) in &active_slice.subchunk_coords {
                                    let unload = protocol::encode_mesh_unload(
                                        protocol::UNLOAD_KIND_NEAR_SUBCHUNK,
                                        active_dim,
                                        cx,
                                        cy,
                                        cz,
                                    );
                                    send_frame_with_timeout(&mut tx, &unload, supports_lz4).await?;
                                }
                                for (ddim, tier, rx_i, rz_i) in active_dh_keys.drain(..) {
                                    let unload = protocol::encode_mesh_unload(
                                        protocol::UNLOAD_KIND_DH_TILE,
                                        ddim,
                                        rx_i,
                                        tier as i32,
                                        rz_i,
                                    );
                                    send_frame_with_timeout(&mut tx, &unload, supports_lz4).await?;
                                }
                                active_dh_quads = 0;
                                last_dh_cfg = (false, 0, 0);
                                active_inspect_target = None;

                                match state.get_or_load_dimension(focus.dim).await {
                                    Ok(new_slice) => {
                                        active_dim = focus.dim;
                                        active_slice = new_slice;
                                        for frame in &active_slice.mesh_frames {
                                            send_frame_with_timeout(&mut tx, frame, supports_lz4).await?;
                                        }
                                        send_frame_with_timeout(&mut tx, &active_slice.alert_frame, supports_lz4).await?;
                                        send_frame_with_timeout(&mut tx, &active_slice.beacon_frame, supports_lz4).await?;
                                    }
                                    Err(e) => {
                                        warn!("Failed to load dimension {} for {}: {}", focus.dim, peer, e);
                                    }
                                }
                            }

                            // Mode-specific DH behavior: enable concentric DH rings in 1:1 ImmersiveSpace; evict in Tabletop
                            let want_dh = focus.immersive && focus.dh_enabled;
                            let next_dh_cfg = (want_dh, if want_dh { focus.dh_range } else { 0 }, focus.dh_quality);
                            if next_dh_cfg != last_dh_cfg {
                                for (ddim, tier, rx_i, rz_i) in active_dh_keys.drain(..) {
                                    let unload = protocol::encode_mesh_unload(
                                        protocol::UNLOAD_KIND_DH_TILE,
                                        ddim,
                                        rx_i,
                                        tier as i32,
                                        rz_i,
                                    );
                                    send_frame_with_timeout(&mut tx, &unload, supports_lz4).await?;
                                }
                                active_dh_quads = 0;
                                last_dh_cfg = next_dh_cfg;

                                if want_dh {
                                    if !dh_atlas_sent {
                                        send_frame_with_timeout(&mut tx, &state.dh_atlas_frame, supports_lz4).await?;
                                        dh_atlas_sent = true;
                                    }
                                    let dh_tiles = active_slice.world.build_dh_tiles(focus.dh_range, focus.dh_quality);
                                    for tile in &dh_tiles {
                                        active_dh_keys.push((tile.dim, tile.tier, tile.rx, tile.rz));
                                        active_dh_quads += tile.vertices.len() / 4;
                                        let frame = protocol::encode_dh_lod_compact_tile(tile);
                                        send_frame_with_timeout(&mut tx, &frame, supports_lz4).await?;
                                    }
                                }

                                let tick = protocol::encode_telemetry(
                                    &active_slice.telemetry(active_dh_keys.len(), active_dh_quads)
                                );
                                send_frame_with_timeout(&mut tx, &tick, supports_lz4).await?;
                            }
                        } else if let Some(req) = protocol::decode_inspect_request(&data) {
                            match req {
                                protocol::InspectRequest::Start { dim, fx, fy, fz } => {
                                    active_inspect_target = Some((dim, fx, fy, fz));
                                    let slice = if dim == active_dim {
                                        Arc::clone(&active_slice)
                                    } else {
                                        state.get_or_load_dimension(dim).await.unwrap_or_else(|_| Arc::clone(&active_slice))
                                    };
                                    let resp = slice.world.inspect_ray_hit(dim, fx, fy, fz);
                                    let frame = protocol::encode_inspect_response(&resp);
                                    send_frame_with_timeout(&mut tx, &frame, supports_lz4).await?;
                                }
                                protocol::InspectRequest::Cancel => {
                                    active_inspect_target = None;
                                }
                                protocol::InspectRequest::Validate {
                                    validate_id,
                                    dim,
                                    x,
                                    y,
                                    z,
                                    expected_name,
                                    live_refresh: _,
                                } => {
                                    let target_dim = dim.unwrap_or(active_dim);
                                    let slice = if target_dim == active_dim {
                                        Arc::clone(&active_slice)
                                    } else {
                                        state.get_or_load_dimension(target_dim).await.unwrap_or_else(|_| Arc::clone(&active_slice))
                                    };
                                    let resp = slice.world.validate_pinned_block(
                                        &validate_id,
                                        Some(target_dim),
                                        x,
                                        y,
                                        z,
                                        &expected_name,
                                    );
                                    let frame = protocol::encode_inspect_response(&resp);
                                    send_frame_with_timeout(&mut tx, &frame, supports_lz4).await?;
                                }
                                protocol::InspectRequest::PollBlocks { blocks } => {
                                    let metrics = active_slice.world.poll_assigned_blocks(active_dim, &blocks);
                                    let frame = protocol::encode_widget_poll_response(&metrics);
                                    send_frame_with_timeout(&mut tx, &frame, supports_lz4).await?;
                                }
                            }
                        } else if let Some((perf, raw_json)) = protocol::decode_client_perf(&data) {
                            info!(
                                "AVP Perf | {:.1} fps ({:.1}ms, p95 {:.1}ms, max {:.1}ms) | {:.0} MB RSS | {} meshes ({}k tris, {} queued) | mode={} xray={} Y<={} thermal={} ts={}",
                                perf.fps,
                                perf.avg_frame_ms,
                                perf.p95_frame_ms,
                                perf.max_frame_ms,
                                perf.rss_mb,
                                perf.active_meshes,
                                perf.active_triangles / 1000,
                                perf.pending_meshes,
                                perf.mode,
                                perf.xray_filter,
                                perf.max_y,
                                perf.thermal_state.as_deref().unwrap_or("unknown"),
                                perf.timestamp_ms
                            );
                            append_telemetry_log(&state.telemetry_log, raw_json);
                        } else if let Some(raw_json) = protocol::decode_client_perf_json(&data) {
                            info!("AVP 0x0A Report from {}: {}", peer, raw_json);
                            append_telemetry_log(&state.telemetry_log, raw_json);
                        }
                    }
                    Some(Ok(Message::Close(_))) | None => break,
                    Some(Err(e)) => return Err(e.into()),
                    _ => {}
                }
            }
        }
    }

    info!("Vision Pro {} closed cleanly", peer);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn client_slot_guard_enforces_max_clients_and_releases_on_drop() {
        let counter = Arc::new(AtomicUsize::new(0));
        let mut guards = Vec::new();
        for _ in 0..MAX_CLIENTS {
            guards.push(try_acquire_client_slot(&counter).expect("slot within MAX_CLIENTS"));
        }
        assert_eq!(counter.load(Ordering::Acquire), MAX_CLIENTS);
        assert!(
            try_acquire_client_slot(&counter).is_none(),
            "must reject client above MAX_CLIENTS"
        );

        guards.pop();
        assert_eq!(counter.load(Ordering::Acquire), MAX_CLIENTS - 1);
        let extra = try_acquire_client_slot(&counter).expect("slot freed after drop");
        assert_eq!(counter.load(Ordering::Acquire), MAX_CLIENTS);
        drop(extra);
        drop(guards);
        assert_eq!(counter.load(Ordering::Acquire), 0);
    }
}
