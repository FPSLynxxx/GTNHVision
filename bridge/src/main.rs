mod atlas;
mod mesher;
mod protocol;
mod world;

use anyhow::Result;
use clap::Parser;
use futures_util::{SinkExt, StreamExt};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio_tungstenite::tungstenite::Message;
use tracing::{info, warn};

const MAX_CLIENTS: usize = 8;
const SEND_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Parser, Debug)]
#[command(name = "gtnh-bridge", about = "GTNH 2.9.0 LAN WebSocket bridge for Apple Vision Pro")]
struct Args {
    /// Listen port for Vision Pro WebSocket connections
    #[arg(long, default_value_t = 8765)]
    port: u16,

    /// Optional path to GTNH 2.9.0 world folder (if omitted, serves built-in GTNH Demo Base)
    #[arg(long)]
    world: Option<PathBuf>,

    /// Optional path to GTNH 2.9.0 mods/ folder for real modded block textures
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

    /// Load world, bake atlas, mesh subchunks, print stats, and exit without starting WebSocket server
    #[arg(long, default_value_t = false)]
    dry_run: bool,

    /// Optional writable file path for AVP client perf telemetry JSONL (disabled by default to keep CWD/server dirs strictly read-only)
    #[arg(long)]
    telemetry_log: Option<PathBuf>,
}

struct BridgeState {
    hello_frame: Vec<u8>,
    mesh_frames: Vec<Vec<u8>>,
    telemetry: protocol::TelemetryTick,
    telemetry_log: Option<PathBuf>,
    active_clients: Arc<AtomicUsize>,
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

async fn send_with_timeout<S>(tx: &mut S, msg: Message) -> Result<()>
where
    S: SinkExt<Message> + Unpin,
    S::Error: std::error::Error + Send + Sync + 'static,
{
    tokio::time::timeout(SEND_TIMEOUT, tx.send(msg))
        .await
        .map_err(|_| anyhow::anyhow!("WebSocket send timed out after {}s", SEND_TIMEOUT.as_secs()))??;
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
    let atlas = atlas::TextureAtlas::build(args.mods.as_deref(), args.vanilla_jar.as_deref())?;

    let loaded = match args.world.as_deref() {
        Some(path) => world::load_gtnh_world(path, &atlas, args.center_x, args.center_y, args.center_z, args.radius)?,
        None => world::build_demo_gtnh_base(),
    };

    let mut mesh_frames = Vec::new();
    let mut total_triangles = 0usize;
    for grid in &loaded.subchunks {
        let meshes = mesher::mesh_subchunk(grid, &atlas);
        for m in meshes {
            total_triangles += m.indices.len() / 3;
            mesh_frames.push(protocol::encode_near_subchunk_mesh(&m));
        }
    }

    let hello_frame = protocol::encode_hello_atlas(
        atlas.width,
        atlas.height,
        atlas.tile_px,
        atlas.tiles_per_row,
        &loaded.name,
        &atlas.png_bytes,
    );

    let telemetry = protocol::TelemetryTick {
        world: loaded.name.clone(),
        mode: loaded.mode.clone(),
        tps: 20.0,
        mspt: 12.4,
        near_subchunks: loaded.subchunks.len(),
        dh_tiles: 0,
        total_triangles,
        origin_x: loaded.origin[0],
        origin_y: loaded.origin[1],
        origin_z: loaded.origin[2],
    };

    info!(
        "Ready: '{}' | {} subchunks | {} layer meshes | {} triangles",
        telemetry.world,
        telemetry.near_subchunks,
        mesh_frames.len(),
        telemetry.total_triangles
    );

    if args.dry_run {
        info!("Dry-run complete; exiting.");
        return Ok(());
    }

    let state = Arc::new(BridgeState {
        hello_frame,
        mesh_frames,
        telemetry,
        telemetry_log: args.telemetry_log,
        active_clients: Arc::new(AtomicUsize::new(0)),
    });

    let addr = SocketAddr::from(([0, 0, 0, 0], args.port));
    let listener = TcpListener::bind(addr).await?;
    info!("GTNH Vision Bridge listening on ws://0.0.0.0:{}", args.port);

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

async fn handle_client(stream: TcpStream, peer: SocketAddr, state: Arc<BridgeState>) -> Result<()> {
    let ws = tokio_tungstenite::accept_async(stream).await?;
    info!("Vision Pro connected from {}", peer);
    let (mut tx, mut rx) = ws.split();

    // 1. Send shared texture atlas first
    send_with_timeout(&mut tx, Message::Binary(state.hello_frame.clone().into())).await?;

    // 2. Stream all near-field subchunk meshes
    for frame in &state.mesh_frames {
        send_with_timeout(&mut tx, Message::Binary(frame.clone().into())).await?;
    }

    // 3. Send initial telemetry tick
    let tick_bytes = protocol::encode_telemetry(&state.telemetry);
    send_with_timeout(&mut tx, Message::Binary(tick_bytes.clone().into())).await?;

    let mut interval = tokio::time::interval_at(
        tokio::time::Instant::now() + Duration::from_secs(1),
        Duration::from_secs(1),
    );
    loop {
        tokio::select! {
            _ = interval.tick() => {
                send_with_timeout(&mut tx, Message::Binary(tick_bytes.clone().into())).await?;
            }
            msg = rx.next() => {
                match msg {
                    Some(Ok(Message::Binary(data))) => {
                        if let Some(focus) = protocol::decode_camera_focus(&data) {
                            info!(
                                "Camera focus from {}: dim={} ({:.1}, {:.1}, {:.1}) mode={:#04x} baseAnchor={} nearR={} dhFlags={:#04x}",
                                peer, focus.dim, focus.x, focus.y, focus.z, focus.mode, focus.use_base_anchor, focus.near_radius, focus.dh_flags
                            );
                        } else if let Some((perf, raw_json)) = protocol::decode_client_perf(&data) {
                            info!(
                                "AVP Perf | {:.1} fps ({:.1}ms, p95 {:.1}ms, max {:.1}ms) | {:.0} MB RSS | {} meshes ({}k tris, {} queued) | mode={} xray={} Y<={} thermal={}",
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
                                perf.thermal_state.as_deref().unwrap_or("unknown")
                            );
                            append_telemetry_log(&state.telemetry_log, raw_json);
                        } else if let Some(raw_json) = protocol::decode_client_perf_json(&data) {
                            info!("AVP 0x0A Report from {}: {}", peer, raw_json);
                            append_telemetry_log(&state.telemetry_log, raw_json.to_string());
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
        assert!(try_acquire_client_slot(&counter).is_none(), "must reject client above MAX_CLIENTS");

        guards.pop();
        assert_eq!(counter.load(Ordering::Acquire), MAX_CLIENTS - 1);
        let extra = try_acquire_client_slot(&counter).expect("slot freed after drop");
        assert_eq!(counter.load(Ordering::Acquire), MAX_CLIENTS);
        drop(extra);
        drop(guards);
        assert_eq!(counter.load(Ordering::Acquire), 0);
    }
}
