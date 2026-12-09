use crate::atlas::{TextureAtlas, TileId};
use crate::dh_lod::{
    self, classify_dh_surface_column, compile_mca_heightmap_dh_tiles, probe_dh_sqlite_readonly,
    DhColumnSample, DhSqliteInfo,
};
use crate::mesher::{BlockCell, BlockShape, SubchunkGrid};
use crate::protocol::{
    AlertBeacon, AssignedBlockMetric, DhCompactTileMesh, InspectResponse, PollBlockTarget,
    RenderLayer,
};
use anyhow::{anyhow, Context, Result};
use flate2::read::{GzDecoder, ZlibDecoder};
use std::collections::{HashMap, HashSet};
use std::fs::OpenOptions;
use std::io::{Cursor, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use tracing::{info, warn};

#[derive(Debug, Clone)]
pub struct RichTileEntityInfo {
    pub id: String,
    pub mid: Option<i32>,
    pub connections: u8,
    pub facing: u8,
    pub active: bool,
    pub eut: i64,
    pub progress_ticks: i32,
    pub max_progress_ticks: i32,
    pub stored_eu: i64,
    pub capacity_eu: i64,
    pub needs_maintenance: bool,
    pub maintenance_detail: Option<String>,
    pub fluid_name: Option<String>,
    pub fluid_amount: i64,
    pub fluid_capacity: i64,
    pub item_name: Option<String>,
    pub item_count: i64,
    pub custom_name: Option<String>,
}

impl RichTileEntityInfo {
    #[cfg(test)]
    fn minimal(id: &str, mid: Option<i32>, connections: u8, facing: u8, active: bool) -> Self {
        Self {
            id: id.to_string(),
            mid,
            connections,
            facing,
            active,
            eut: 0,
            progress_ticks: 0,
            max_progress_ticks: 0,
            stored_eu: 0,
            capacity_eu: 0,
            needs_maintenance: false,
            maintenance_detail: None,
            fluid_name: None,
            fluid_amount: 0,
            fluid_capacity: 0,
            item_name: None,
            item_count: 0,
            custom_name: None,
        }
    }
}

pub struct LoadedWorld {
    pub name: String,
    pub mode: String,
    pub dim: i32,
    pub dim_name: String,
    pub origin: [i32; 3],
    pub subchunks: Vec<SubchunkGrid>,
    pub id_to_name: HashMap<u32, String>,
    /// Compact `(block_id, meta)` lookup per `(cx, cy, cz)` subchunk (`4096` entries each) for `0x08 -> 0x09` inspection.
    raw_subchunks: HashMap<(i32, i32, i32), Vec<(u32, u8)>>,
    /// Rich TileEntity metadata indexed by `(x, y, z)` in `self.dim`.
    tile_entities: HashMap<(i32, i32, i32), RichTileEntityInfo>,
    /// Regional `.mca` surface heightmap columns `(cx, cz) -> [DhColumnSample; 256]` for `0x03` DH LOD compilation.
    dh_columns: HashMap<(i32, i32), Box<[DhColumnSample; 256]>>,
    /// Optional read-only `DistantHorizons.sqlite` probe summary if detected on disk.
    pub dh_sqlite: Option<DhSqliteInfo>,
}

pub fn dimension_name(dim: i32) -> String {
    match dim {
        0 => "Overworld".to_string(),
        -1 => "Nether".to_string(),
        1 => "The End".to_string(),
        7 => "Twilight Forest".to_string(),
        180 => "Personal Dimension".to_string(),
        -28 => "Moon".to_string(),
        -29 => "Mars".to_string(),
        -30 => "Asteroids".to_string(),
        other => format!("DIM {other}"),
    }
}

/// Resolves the Forge 1.7.10 dimension directory (`world/` for `0`, `world/DIM-1`, `world/DIM1`, `world/DIM<id>`).
pub fn resolve_dimension_dir(world_dir: &Path, dim: i32) -> PathBuf {
    if dim == 0 {
        return world_dir.to_path_buf();
    }
    let primary = world_dir.join(format!("DIM{dim}"));
    if primary.is_dir() {
        return primary;
    }
    let underscore = world_dir.join(format!("DIM_{dim}"));
    if underscore.is_dir() {
        return underscore;
    }
    primary
}

impl LoadedWorld {
    /// Returns the Near-Chunk Occupancy Bitmask set of `(cx, cz)` columns present in Tier 0.
    pub fn near_occupied_chunks(&self) -> HashSet<(i32, i32)> {
        self.subchunks.iter().map(|g| (g.cx, g.cz)).collect()
    }

    /// Compiles concentric regional `0x03` compact-quad DH LOD tiles (`Tier 1..6`) with seam culling against Tier 0.
    pub fn build_dh_tiles(&self, dh_range: u8, dh_quality: u8) -> Vec<DhCompactTileMesh> {
        if dh_range == 0 {
            return Vec::new();
        }
        let near_mask = self.near_occupied_chunks();
        if !self.dh_columns.is_empty() {
            compile_mca_heightmap_dh_tiles(
                self.dim,
                self.origin[0],
                self.origin[2],
                dh_range,
                dh_quality,
                &near_mask,
                &self.dh_columns,
            )
        } else {
            dh_lod::build_procedural_dh_tiles(
                self.dim,
                self.origin[0],
                self.origin[2],
                dh_range,
                dh_quality,
                &near_mask,
            )
        }
    }

    /// Looks up `(block_id, meta)` at world voxel `(x, y, z)` in `self.dim`.
    pub fn get_raw_block(&self, x: i32, y: i32, z: i32) -> Option<(u32, u8)> {
        if !(0..256).contains(&y) {
            return None;
        }
        let cx = x.div_euclid(16);
        let cy = y.div_euclid(16);
        let cz = z.div_euclid(16);
        let raw = self.raw_subchunks.get(&(cx, cy, cz))?;
        let lx = x.rem_euclid(16) as usize;
        let ly = y.rem_euclid(16) as usize;
        let lz = z.rem_euclid(16) as usize;
        let entry = raw[SubchunkGrid::idx(lx, ly, lz)];
        if entry.0 == 0 {
            None
        } else {
            Some(entry)
        }
    }

    /// Resolves a raycast hit point `(fx, fy, fz)` to the nearest solid voxel at or touching the hit face
    /// and returns a native vector `0x09 INSPECT_RESPONSE` (`"headlessNative": true`).
    pub fn inspect_ray_hit(&self, dim: i32, fx: f32, fy: f32, fz: f32) -> InspectResponse {
        let bx = fx.floor() as i32;
        let by = fy.floor() as i32;
        let bz = fz.floor() as i32;

        if dim != self.dim {
            return empty_inspect_response(bx, by, bz, "Different active dimension");
        }

        let candidates = [
            [bx, by, bz],
            [(fx - 0.02).floor() as i32, (fy - 0.02).floor() as i32, (fz - 0.02).floor() as i32],
            [bx, by - 1, bz],
            [bx - 1, by, bz],
            [bx + 1, by, bz],
            [bx, by, bz - 1],
            [bx, by, bz + 1],
        ];

        for [cx, cy, cz] in candidates {
            if self.get_raw_block(cx, cy, cz).is_some() {
                return self.inspect_block_at(cx, cy, cz);
            }
        }

        empty_inspect_response(bx, by, bz, "Air")
    }

    /// Builds a rich `"headlessNative": true` `InspectResponse` for exact voxel `(x, y, z)`.
    pub fn inspect_block_at(&self, x: i32, y: i32, z: i32) -> InspectResponse {
        let Some((block_id, meta)) = self.get_raw_block(x, y, z) else {
            return empty_inspect_response(x, y, z, "Air");
        };

        let reg_name = self.registry_name_for_id(block_id);
        let (mod_id, raw_block) = reg_name.split_once(':').unwrap_or(("minecraft", reg_name));
        let te = self.tile_entities.get(&(x, y, z));

        let mut name = prettify_block_name(raw_block);
        let mut category = infer_category(mod_id, raw_block);
        let mut status = "Placed".to_string();
        let mut status_color = "#8e8e93".to_string();
        let mut progress = 0.0_f32;
        let mut progress_text = String::new();
        let mut eu_text = String::new();
        let mut lines = vec![
            format!("Coords: ({x}, {y}, {z}) · {}", self.dim_name),
            format!("Registry: {reg_name} (ID {block_id}:{meta})"),
        ];
        let mut items = Vec::new();

        if let Some(te) = te {
            if let Some(ref custom) = te.custom_name {
                if !custom.is_empty() {
                    name = custom.clone();
                }
            } else if te.id == "BaseMetaTileEntity" {
                name = gt_metatile_display_name(te.mid);
                category = "machine".to_string();
            } else if te.id == "BaseMetaPipeEntity" {
                name = gt_metapipe_display_name(te.mid);
                category = if is_gt_eu_cable_mid(te.mid.unwrap_or(0)) {
                    "power".to_string()
                } else {
                    "pipe".to_string()
                };
            }

            if te.needs_maintenance {
                status = "Needs Maintenance".to_string();
                status_color = "#ff9f0a".to_string();
                if let Some(ref detail) = te.maintenance_detail {
                    lines.push(format!("Maintenance: {detail}"));
                }
            } else if te.active {
                status = "Running".to_string();
                status_color = "#34c759".to_string();
            } else if te.id == "BaseMetaTileEntity" {
                status = "Idle".to_string();
                status_color = "#64d2ff".to_string();
            }

            if let Some(mid) = te.mid {
                lines.push(format!("GregTech MetaID: {mid} · Facing {}", facing_label(te.facing)));
            }
            if te.max_progress_ticks > 0 {
                progress =
                    (te.progress_ticks as f32 / te.max_progress_ticks as f32).clamp(0.0, 1.0);
                progress_text = format!(
                    "{:.0}% ({:.1}s / {:.1}s)",
                    progress * 100.0,
                    te.progress_ticks as f32 / 20.0,
                    te.max_progress_ticks as f32 / 20.0
                );
                lines.push(format!("Progress: {progress_text}"));
            }
            if te.eut != 0 {
                eu_text = format!("{} EU/t ({})", te.eut.abs(), gt_voltage_tier(te.eut.abs()));
                lines.push(format!("Power: {eu_text}"));
            }
            if te.capacity_eu > 0 || te.stored_eu > 0 {
                let cap = te.capacity_eu.max(te.stored_eu);
                lines.push(format!("Stored EU: {} / {} EU", te.stored_eu, cap));
                if eu_text.is_empty() {
                    eu_text = format!("{} EU", te.stored_eu);
                }
            }
            if let Some(ref fl) = te.fluid_name {
                lines.push(format!("Fluid: {fl} ({} mB)", te.fluid_amount));
            }
            if let Some(ref it) = te.item_name {
                items.push(format!("{} × {}", it, te.item_count));
            }
        }

        InspectResponse {
            headless_native: true,
            x,
            y,
            z,
            meta: meta as i32,
            name,
            mod_name: mod_id.to_string(),
            category,
            status,
            status_color,
            progress,
            progress_text,
            eu_text,
            lines,
            items,
            waila_error: None,
            validate_id: None,
            is_valid: None,
        }
    }

    pub fn validate_pinned_block(
        &self,
        validate_id: &str,
        req_dim: Option<i32>,
        x: i32,
        y: i32,
        z: i32,
        expected_name: &str,
    ) -> InspectResponse {
        let target_dim = req_dim.unwrap_or(self.dim);
        if target_dim != self.dim || self.get_raw_block(x, y, z).is_none() {
            let mut resp = empty_inspect_response(x, y, z, expected_name);
            resp.validate_id = Some(validate_id.to_string());
            resp.is_valid = Some(false);
            return resp;
        }
        let mut resp = self.inspect_block_at(x, y, z);
        let matches = expected_name.is_empty()
            || resp.name.eq_ignore_ascii_case(expected_name)
            || resp
                .name
                .to_ascii_lowercase()
                .contains(&expected_name.to_ascii_lowercase());
        resp.validate_id = Some(validate_id.to_string());
        resp.is_valid = Some(matches);
        resp
    }

    pub fn poll_assigned_blocks(
        &self,
        active_dim: i32,
        targets: &[PollBlockTarget],
    ) -> Vec<AssignedBlockMetric> {
        let mut out = Vec::with_capacity(targets.len().min(64));
        for target in targets.iter().take(64) {
            let target_dim = target.dim.unwrap_or(active_dim);
            if target_dim != self.dim {
                continue;
            }
            let Some((block_id, _meta)) = self.get_raw_block(target.x, target.y, target.z) else {
                continue;
            };
            let reg_name = self.registry_name_for_id(block_id);
            let (_, raw_block) = reg_name.split_once(':').unwrap_or(("minecraft", reg_name));
            let te = self.tile_entities.get(&(target.x, target.y, target.z));

            let mut metric = AssignedBlockMetric {
                x: target.x,
                y: target.y,
                z: target.z,
                name: prettify_block_name(raw_block),
                status: "Placed".to_string(),
                progress: None,
                progress_text: None,
                eu_stored: None,
                eu_capacity: None,
                eu_stored_num: None,
                eu_capacity_num: None,
                eu_percent: None,
                eu_rate: None,
                eu_rate_num: None,
                fluid_name: None,
                fluid_stored: None,
                fluid_capacity: None,
                fluid_percent: None,
                item_name: None,
                item_count: None,
                item_capacity: None,
                drawer_slots: None,
            };

            if let Some(te) = te {
                if let Some(ref custom) = te.custom_name {
                    metric.name = custom.clone();
                } else if te.id == "BaseMetaTileEntity" {
                    metric.name = gt_metatile_display_name(te.mid);
                }
                metric.status = if te.needs_maintenance {
                    "Needs Maintenance".to_string()
                } else if te.active {
                    "Running".to_string()
                } else {
                    "Idle".to_string()
                };

                if te.max_progress_ticks > 0 {
                    let p = (te.progress_ticks as f32 / te.max_progress_ticks as f32)
                        .clamp(0.0, 1.0);
                    metric.progress = Some(p);
                    metric.progress_text = Some(format!("{:.0}%", p * 100.0));
                }
                if te.capacity_eu > 0 || te.stored_eu > 0 {
                    let cap = te.capacity_eu.max(te.stored_eu).max(1);
                    let pct = ((te.stored_eu as f64 / cap as f64) * 100.0).clamp(0.0, 100.0);
                    metric.eu_stored = Some(format!("{} EU", te.stored_eu));
                    metric.eu_capacity = Some(format!("{} EU", cap));
                    metric.eu_stored_num = Some(te.stored_eu as f64);
                    metric.eu_capacity_num = Some(cap as f64);
                    metric.eu_percent = Some(pct);
                }
                if te.eut != 0 {
                    metric.eu_rate = Some(format!("{} EU/t", te.eut));
                    metric.eu_rate_num = Some(te.eut as f64);
                }
                if let Some(ref fl) = te.fluid_name {
                    let cap = te.fluid_capacity.max(te.fluid_amount).max(1);
                    metric.fluid_name = Some(fl.clone());
                    metric.fluid_stored = Some(te.fluid_amount);
                    metric.fluid_capacity = Some(cap);
                    metric.fluid_percent =
                        Some(((te.fluid_amount as f64 / cap as f64) * 100.0).clamp(0.0, 100.0));
                }
                if let Some(ref it) = te.item_name {
                    metric.item_name = Some(it.clone());
                    metric.item_count = Some(te.item_count);
                }
            }

            out.push(metric);
        }
        out
    }

    pub fn collect_alert_beacons(&self) -> Vec<AlertBeacon> {
        let mut alerts = Vec::new();
        for (&(x, y, z), te) in &self.tile_entities {
            if te.needs_maintenance {
                alerts.push(AlertBeacon {
                    x,
                    y,
                    z,
                    severity: "maintenance".to_string(),
                    kind: "maintenance".to_string(),
                    label: te
                        .custom_name
                        .clone()
                        .unwrap_or_else(|| gt_metatile_display_name(te.mid)),
                    detail: te
                        .maintenance_detail
                        .clone()
                        .unwrap_or_else(|| "Maintenance required".to_string()),
                });
            }
        }
        alerts.sort_by_key(|a| (a.x, a.y, a.z));
        alerts
    }

    fn registry_name_for_id(&self, block_id: u32) -> &str {
        self.id_to_name
            .get(&block_id)
            .map(String::as_str)
            .unwrap_or(fallback_vanilla_registry_name(block_id))
    }
}

fn empty_inspect_response(x: i32, y: i32, z: i32, label: &str) -> InspectResponse {
    InspectResponse {
        headless_native: true,
        x,
        y,
        z,
        meta: 0,
        name: label.to_string(),
        mod_name: "minecraft".to_string(),
        category: "air".to_string(),
        status: "Unloaded".to_string(),
        status_color: "#636366".to_string(),
        progress: 0.0,
        progress_text: String::new(),
        eu_text: String::new(),
        lines: vec![format!("Coords: ({x}, {y}, {z})")],
        items: Vec::new(),
        waila_error: None,
        validate_id: None,
        is_valid: None,
    }
}

fn fallback_vanilla_registry_name(block_id: u32) -> &'static str {
    match block_id {
        1 => "minecraft:stone",
        2 => "minecraft:grass",
        3 => "minecraft:dirt",
        4 => "minecraft:cobblestone",
        5 => "minecraft:planks",
        7 => "minecraft:bedrock",
        8 | 9 => "minecraft:water",
        10 | 11 => "minecraft:lava",
        12 => "minecraft:sand",
        13 => "minecraft:gravel",
        17 => "minecraft:log",
        18 => "minecraft:leaves",
        20 | 95 | 102 => "minecraft:glass",
        24 => "minecraft:sandstone",
        45 => "minecraft:brick_block",
        49 => "minecraft:obsidian",
        50 => "minecraft:torch",
        54 => "minecraft:chest",
        79 => "minecraft:ice",
        80 => "minecraft:snow",
        82 => "minecraft:clay",
        87 => "minecraft:netherrack",
        121 => "minecraft:end_stone",
        _ => "gtnh:unknown",
    }
}

fn prettify_block_name(raw_block: &str) -> String {
    let cleaned = raw_block
        .trim_start_matches("tile.")
        .trim_start_matches("block.")
        .trim_start_matches("gt.");
    let mut words = Vec::new();
    for part in cleaned.split(['_', '.', '-']) {
        if part.is_empty() {
            continue;
        }
        let mut chars = part.chars();
        if let Some(first) = chars.next() {
            let mut w = first.to_ascii_uppercase().to_string();
            w.push_str(chars.as_str());
            words.push(w);
        }
    }
    if words.is_empty() {
        raw_block.to_string()
    } else {
        words.join(" ")
    }
}

fn infer_category(mod_id: &str, raw_block: &str) -> String {
    let lower = raw_block.to_ascii_lowercase();
    if mod_id.contains("appliedenergistics") || mod_id.starts_with("ae2") {
        "ae2".to_string()
    } else if lower.contains("cable") || lower.contains("wire") {
        "power".to_string()
    } else if lower.contains("pipe") || lower.contains("conduit") {
        "pipe".to_string()
    } else if lower.contains("machine") || lower.contains("casing") || lower.contains("coil") {
        "machine".to_string()
    } else if lower.contains("chest") || lower.contains("drawer") || lower.contains("barrel") {
        "storage".to_string()
    } else {
        "block".to_string()
    }
}

fn is_gt_eu_cable_mid(mid: i32) -> bool {
    (1200..=2999).contains(&mid) || (11400..=11999).contains(&mid) || (15300..=15499).contains(&mid)
}

fn gt_metatile_display_name(mid: Option<i32>) -> String {
    match mid {
        Some(1000) => "Electric Blast Furnace".to_string(),
        Some(1001) => "Implosion Compressor".to_string(),
        Some(1002) => "Vacuum Freezer".to_string(),
        Some(1003) => "Multi Smelter".to_string(),
        Some(1126) => "Large Chemical Reactor".to_string(),
        Some(1154) => "Cleanroom Controller".to_string(),
        Some(1170) => "Assembly Line".to_string(),
        Some(1193..=1195) => "Fusion Control Computer".to_string(),
        Some(m) => format!("GregTech Machine (mID {m})"),
        None => "GregTech Machine".to_string(),
    }
}

fn gt_metapipe_display_name(mid: Option<i32>) -> String {
    match mid {
        Some(m) if (4096..=5095).contains(&m) => format!("GregTech Frame Box (mID {m})"),
        Some(m) if is_gt_eu_cable_mid(m) => format!("GregTech EU Cable (mID {m})"),
        Some(m) => format!("GregTech Fluid/Item Pipe (mID {m})"),
        None => "GregTech Conduit".to_string(),
    }
}

fn gt_voltage_tier(eut_abs: i64) -> &'static str {
    match eut_abs {
        0..=8 => "ULV",
        9..=32 => "LV",
        33..=128 => "MV",
        129..=512 => "HV",
        513..=2048 => "EV",
        2049..=8192 => "IV",
        8193..=32768 => "LuV",
        32769..=131072 => "ZPM",
        131073..=524288 => "UV",
        _ => "UHV+",
    }
}

fn facing_label(facing: u8) -> &'static str {
    match facing {
        0 => "Down (-Y)",
        1 => "Up (+Y)",
        2 => "North (-Z)",
        3 => "South (+Z)",
        4 => "West (-X)",
        5 => "East (+X)",
        _ => "South (+Z)",
    }
}

/// Generates a rich multi-chunk synthetic GTNH 2.9.0 base diorama for instant testing:
/// underground EU/Pipe/AE2 cable trenches, EBF with Kanthal coils, Cleanroom, AE2 Core, and Stargate.
pub fn build_demo_gtnh_base() -> LoadedWorld {
    build_demo_gtnh_dimension(0)
}

/// Generates a synthetic GTNH 2.9.0 scene for any dimension (`0` Overworld Base, `-1` Nether Pump Outpost, `1` End Asteroid).
pub fn build_demo_gtnh_dimension(dim: i32) -> LoadedWorld {
    let mut grids: HashMap<(i32, i32, i32), SubchunkGrid> = HashMap::new();
    let mut raw_subchunks: HashMap<(i32, i32, i32), Vec<(u32, u8)>> = HashMap::new();
    let mut tile_entities: HashMap<(i32, i32, i32), RichTileEntityInfo> = HashMap::new();

    let mut id_to_name = HashMap::new();
    id_to_name.insert(1, "minecraft:stone".to_string());
    id_to_name.insert(2, "minecraft:grass".to_string());
    id_to_name.insert(3, "minecraft:dirt".to_string());
    id_to_name.insert(9, "minecraft:water".to_string());
    id_to_name.insert(87, "minecraft:netherrack".to_string());
    id_to_name.insert(121, "minecraft:end_stone".to_string());
    id_to_name.insert(200, "chisel:laboratoryblock".to_string());
    id_to_name.insert(201, "gregtech:gt.blockcasings.11".to_string());
    id_to_name.insert(202, "gregtech:gt.blockcasings5.1".to_string());
    id_to_name.insert(203, "gregtech:gt.blockmachines".to_string());
    id_to_name.insert(204, "gregtech:gt.cable".to_string());
    id_to_name.insert(205, "gregtech:gt.pipe".to_string());
    id_to_name.insert(206, "appliedenergistics2:tile.BlockController".to_string());
    id_to_name.insert(207, "appliedenergistics2:tile.BlockCableBus".to_string());
    id_to_name.insert(208, "gregtech:gt.cleanroom.glass".to_string());
    id_to_name.insert(209, "gregtech:gt.cleanroom.filter".to_string());
    id_to_name.insert(210, "SGCraft:stargateRing".to_string());
    id_to_name.insert(211, "SGCraft:stargateChevron".to_string());
    id_to_name.insert(212, "SGCraft:stargatePortal".to_string());
    id_to_name.insert(213, "gregtech:gt.blockores".to_string());

    let mut set_block_id = |wx: i32, wy: i32, wz: i32, block_id: u32, cell: Option<BlockCell>| {
        if !(0..256).contains(&wy) {
            return;
        }
        let cx = wx.div_euclid(16);
        let cy = wy.div_euclid(16);
        let cz = wz.div_euclid(16);
        let lx = wx.rem_euclid(16) as usize;
        let ly = wy.rem_euclid(16) as usize;
        let lz = wz.rem_euclid(16) as usize;
        let grid = grids
            .entry((cx, cy, cz))
            .or_insert_with(|| SubchunkGrid::new(dim, cx, cy, cz));
        grid.set(lx, ly, lz, cell);
        let raw = raw_subchunks
            .entry((cx, cy, cz))
            .or_insert_with(|| vec![(0, 0); 4096]);
        raw[SubchunkGrid::idx(lx, ly, lz)] = (if cell.is_some() { block_id } else { 0 }, 0);
    };

    if dim != 0 {
        // Compact multi-dimension outpost platform for Nether (-1), The End (1), or modded dimensions
        let ground_tile = if dim == -1 {
            TileId::GraniteRed
        } else {
            TileId::Sandstone
        };
        let ground_id = if dim == -1 { 87 } else { 121 };
        for wz in -12..=12 {
            for wx in -12..=12 {
                for wy in 4..=7 {
                    set_block_id(
                        wx,
                        wy,
                        wz,
                        ground_id,
                        Some(BlockCell::cube(ground_tile as u16, RenderLayer::Opaque)),
                    );
                }
            }
        }
        set_block_id(
            0,
            8,
            0,
            203,
            Some(BlockCell::machine(
                TileId::MachineHull as u16,
                3,
                TileId::MachineFrontActive as u16,
            )),
        );
        tile_entities.insert(
            (0, 8, 0),
            RichTileEntityInfo {
                id: "BaseMetaTileEntity".into(),
                mid: Some(1126),
                connections: 0,
                facing: 3,
                active: true,
                eut: -480,
                progress_ticks: 80,
                max_progress_ticks: 160,
                stored_eu: 24_000,
                capacity_eu: 32_000,
                needs_maintenance: false,
                maintenance_detail: None,
                fluid_name: Some(if dim == -1 {
                    "Lava".into()
                } else {
                    "Liquid Ender".into()
                }),
                fluid_amount: 48_000,
                fluid_capacity: 64_000,
                item_name: None,
                item_count: 0,
                custom_name: Some(format!("{} Outpost Rig", dimension_name(dim))),
            },
        );
        let subchunks: Vec<SubchunkGrid> = grids.into_values().collect();
        return LoadedWorld {
            name: format!("GTNH 2.9.0 Demo ({})", dimension_name(dim)),
            mode: "demo".to_string(),
            dim,
            dim_name: dimension_name(dim),
            origin: [0, 8, 0],
            subchunks,
            id_to_name,
            raw_subchunks,
            tile_entities,
            dh_columns: HashMap::new(),
            dh_sqlite: None,
        };
    }

    // 1. Terrain & underground lab foundation (-16..31 in X/Z)
    for wz in -16..32i32 {
        for wx in -16..32i32 {
            let in_pad = (-10..=24).contains(&wx) && (-10..=24).contains(&wz);
            for wy in 0..=4 {
                let is_ore = wy == 2 && ((wx * 7 + wz * 13).abs() % 19 == 0);
                let (bid, tile) = if is_ore {
                    (213, TileId::OreGold)
                } else {
                    (1, TileId::Stone)
                };
                set_block_id(
                    wx,
                    wy,
                    wz,
                    bid,
                    Some(BlockCell::cube(tile as u16, RenderLayer::Opaque)),
                );
            }
            if in_pad {
                set_block_id(wx, 5, wz, 0, None);
                set_block_id(wx, 6, wz, 0, None);
                set_block_id(
                    wx,
                    7,
                    wz,
                    200,
                    Some(BlockCell::cube(TileId::LabFloor as u16, RenderLayer::Opaque)),
                );
            } else {
                let pond = (14..=28).contains(&wx) && (-15..=-11).contains(&wz);
                set_block_id(
                    wx,
                    5,
                    wz,
                    3,
                    Some(BlockCell::cube(TileId::Dirt as u16, RenderLayer::Opaque)),
                );
                set_block_id(
                    wx,
                    6,
                    wz,
                    3,
                    Some(BlockCell::cube(TileId::Dirt as u16, RenderLayer::Opaque)),
                );
                if pond {
                    set_block_id(
                        wx,
                        7,
                        wz,
                        9,
                        Some(BlockCell::cube(
                            TileId::Water as u16,
                            RenderLayer::Translucent,
                        )),
                    );
                } else {
                    set_block_id(wx, 7, wz, 2, Some(BlockCell::grass()));
                }
            }
        }
    }

    // 2. Underground EU Power Bus, GT Steel Pipe Bus & AE2 Dense Cable Bus (y=5..6)
    let eu_cable = BlockCell::conduit(TileId::EuCable as u16, RenderLayer::EuPower);
    let gt_pipe = BlockCell::conduit(TileId::GtSteelPipe as u16, RenderLayer::GtPipe);
    let ae2_cable = BlockCell::conduit(TileId::Ae2DenseCable as u16, RenderLayer::Ae2Network);

    for wx in -8..=20 {
        set_block_id(wx, 5, 2, 204, Some(eu_cable));
        set_block_id(wx, 5, 5, 205, Some(gt_pipe));
        set_block_id(wx, 6, 8, 207, Some(ae2_cable));
    }
    for wz in -6..=18 {
        set_block_id(4, 5, wz, 204, Some(eu_cable));
        set_block_id(12, 5, wz, 205, Some(gt_pipe));
        set_block_id(16, 6, wz, 207, Some(ae2_cable));
    }
    for wy in 5..=8 {
        set_block_id(4, wy, 2, 204, Some(eu_cable));
        set_block_id(12, wy, 5, 205, Some(gt_pipe));
        set_block_id(16, wy, 8, 207, Some(ae2_cable));
    }

    // 3. Electric Blast Furnace (EBF) at x=2..4, z=-2..0, y=8..11
    let ebf_casing = BlockCell::cube(TileId::EbfCasing as u16, RenderLayer::Opaque);
    let kanthal = BlockCell::cube(TileId::KanthalCoil as u16, RenderLayer::EuPower);
    let machine_active = BlockCell::machine(
        TileId::MachineHull as u16,
        3,
        TileId::MachineFrontActive as u16,
    );
    for dx in 0..3 {
        for dz in 0..3 {
            set_block_id(2 + dx, 8, -2 + dz, 201, Some(ebf_casing));
            set_block_id(2 + dx, 11, -2 + dz, 201, Some(ebf_casing));
            let edge = dx == 0 || dx == 2 || dz == 0 || dz == 2;
            if edge {
                set_block_id(2 + dx, 9, -2 + dz, 202, Some(kanthal));
                set_block_id(2 + dx, 10, -2 + dz, 202, Some(kanthal));
            }
        }
    }
    set_block_id(3, 8, 0, 203, Some(machine_active));
    tile_entities.insert(
        (3, 8, 0),
        RichTileEntityInfo {
            id: "BaseMetaTileEntity".into(),
            mid: Some(1000),
            connections: 0,
            facing: 3,
            active: true,
            eut: -120,
            progress_ticks: 184,
            max_progress_ticks: 400,
            stored_eu: 14_200,
            capacity_eu: 16_000,
            needs_maintenance: false,
            maintenance_detail: None,
            fluid_name: Some("Oxygen".into()),
            fluid_amount: 12_000,
            fluid_capacity: 16_000,
            item_name: Some("Hot Aluminium Ingot".into()),
            item_count: 16,
            custom_name: Some("Electric Blast Furnace (Kanthal)".into()),
        },
    );

    // 4. Cleanroom at x=9..15, z=2..8, y=8..13
    let filter = BlockCell::cube(TileId::CleanroomFilter as u16, RenderLayer::Opaque);
    let glass = BlockCell::cube(TileId::CleanroomGlass as u16, RenderLayer::Translucent);
    let hull = BlockCell::cube(TileId::MachineHull as u16, RenderLayer::EuPower);
    for wx in 9..=15 {
        for wz in 2..=8 {
            set_block_id(wx, 13, wz, 209, Some(filter));
            let is_wall = wx == 9 || wx == 15 || wz == 2 || wz == 8;
            let is_corner = (wx == 9 || wx == 15) && (wz == 2 || wz == 8);
            for wy in 8..=12 {
                if is_corner {
                    set_block_id(wx, wy, wz, 201, Some(ebf_casing));
                } else if is_wall {
                    set_block_id(wx, wy, wz, 208, Some(glass));
                }
            }
        }
    }
    for wx in 11..=13 {
        set_block_id(wx, 8, 5, 203, Some(hull));
        set_block_id(wx, 9, 5, 203, Some(machine_active));
        tile_entities.insert(
            (wx, 9, 5),
            RichTileEntityInfo {
                id: "BaseMetaTileEntity".into(),
                mid: Some(1170),
                connections: 0,
                facing: 3,
                active: true,
                eut: -480,
                progress_ticks: 120,
                max_progress_ticks: 200,
                stored_eu: 28_000,
                capacity_eu: 32_000,
                needs_maintenance: wx == 13,
                maintenance_detail: if wx == 13 {
                    Some("Circuit Assembler needs Soldering Iron".into())
                } else {
                    None
                },
                fluid_name: Some("Molten Soldering Alloy".into()),
                fluid_amount: 5_760,
                fluid_capacity: 16_000,
                item_name: Some("EV Microprocessor".into()),
                item_count: 8,
                custom_name: Some(format!("Cleanroom Circuit Assembler #{}", wx - 10)),
            },
        );
    }

    // 5. AE2 ME Controller Core at x=16..18, z=12..14, y=8..10
    let ae2_ctrl = BlockCell::cube(TileId::Ae2Controller as u16, RenderLayer::Ae2Network);
    for dx in 0..3 {
        for dy in 0..3 {
            for dz in 0..3 {
                let on_frame =
                    (dx != 1 && dy != 1) || (dx != 1 && dz != 1) || (dy != 1 && dz != 1);
                if on_frame {
                    set_block_id(16 + dx, 8 + dy, 12 + dz, 206, Some(ae2_ctrl));
                }
            }
        }
    }
    for wz in 8..=12 {
        set_block_id(16, 8, wz, 207, Some(ae2_cable));
    }

    // 6. SGCraft Stargate Ring at x=-5..1, z=15, y=8..14
    let sg_ring = BlockCell::cube(TileId::StargateRing as u16, RenderLayer::Opaque);
    let sg_chev = BlockCell::cube(TileId::StargateChevron as u16, RenderLayer::EuPower);
    let sg_portal = BlockCell::cube(TileId::StargatePortal as u16, RenderLayer::Translucent);
    for dx in 0..7 {
        for dy in 0..7 {
            let is_border = dx == 0 || dx == 6 || dy == 0 || dy == 6;
            let is_corner = (dx == 0 || dx == 6) && (dy == 0 || dy == 6);
            if is_corner {
                continue;
            }
            if is_border {
                let is_chev = (dx == 3 && dy == 6)
                    || (dy == 3 && (dx == 0 || dx == 6))
                    || (dy == 5 && (dx == 0 || dx == 6));
                set_block_id(
                    -5 + dx,
                    8 + dy,
                    15,
                    if is_chev { 211 } else { 210 },
                    Some(if is_chev { sg_chev } else { sg_ring }),
                );
            } else {
                set_block_id(-5 + dx, 8 + dy, 15, 212, Some(sg_portal));
            }
        }
    }

    let subchunks: Vec<SubchunkGrid> = grids.into_values().collect();
    info!(
        "Generated demo GTNH 2.9.0 base diorama ({} active subchunks)",
        subchunks.len()
    );

    LoadedWorld {
        name: "GTNH 2.9.0 Demo Base".to_string(),
        mode: "demo".to_string(),
        dim: 0,
        dim_name: "Overworld".to_string(),
        origin: [4, 8, 6],
        subchunks,
        id_to_name,
        raw_subchunks,
        tile_entities,
        dh_columns: HashMap::new(),
        dh_sqlite: None,
    }
}

/// Loads near-field Overworld (`dim = 0`) chunks from a real GTNH 2.9.0 world directory.
pub fn load_gtnh_world(
    world_dir: &Path,
    atlas: &TextureAtlas,
    center_x: i32,
    center_y: i32,
    center_z: i32,
    radius_chunks: i32,
) -> Result<LoadedWorld> {
    load_gtnh_world_dim(
        world_dir,
        0,
        atlas,
        center_x,
        center_y,
        center_z,
        radius_chunks,
    )
}

/// Loads near-field chunks + regional `.mca` HeightMap DH LOD columns for any Forge dimension (`0`, `-1`, `1`, `DIM<id>`)
/// strictly read-only (`OpenOptions::new().read(true).write(false)`).
pub fn load_gtnh_world_dim(
    world_dir: &Path,
    dim: i32,
    atlas: &TextureAtlas,
    center_x: i32,
    center_y: i32,
    center_z: i32,
    radius_chunks: i32,
) -> Result<LoadedWorld> {
    let world_name = world_dir
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("GTNH World")
        .to_string();

    // 1. Parse root level.dat FML block ID registry strictly read-only (shared across all dimensions)
    let id_to_name = read_level_dat_registry(&world_dir.join("level.dat")).unwrap_or_else(|e| {
        warn!(
            "Could not parse level.dat registry ({}); using heuristic block mapping",
            e
        );
        HashMap::new()
    });
    info!(
        "Loaded {} FML block ID mappings from level.dat for dim {} ({})",
        id_to_name.len(),
        dim,
        dimension_name(dim)
    );

    let dim_dir = resolve_dimension_dir(world_dir, dim);
    let region_dir = dim_dir.join("region");
    let dh_sqlite = probe_dh_sqlite_readonly(world_dir, &dim_dir);
    if let Some(ref db) = dh_sqlite {
        info!(
            "Detected DistantHorizons.sqlite read-only: {:?} ({:.1} MB, page={}B, wal={}, tables={:?})",
            db.path,
            db.file_size_bytes as f64 / (1024.0 * 1024.0),
            db.page_size,
            db.wal_mode,
            db.detected_dh_tables
        );
    }

    let center_cx = center_x.div_euclid(16);
    let center_cz = center_z.div_euclid(16);
    let dh_radius = (radius_chunks + 10).clamp(radius_chunks, 20);

    let mut subchunks = Vec::new();
    let mut raw_subchunks = HashMap::new();
    let mut tile_entities = HashMap::new();
    let mut dh_columns = HashMap::new();
    let mut region_cache: HashMap<(i32, i32), Option<Vec<u8>>> = HashMap::new();
    let mut te_id_counts: HashMap<String, usize> = HashMap::new();
    let mut block_name_counts: HashMap<String, usize> = HashMap::new();

    for cz in (center_cz - dh_radius)..=(center_cz + dh_radius) {
        for cx in (center_cx - dh_radius)..=(center_cx + dh_radius) {
            let rx = cx.div_euclid(32);
            let rz = cz.div_euclid(32);
            let region_bytes = region_cache.entry((rx, rz)).or_insert_with(|| {
                let p = region_dir.join(format!("r.{rx}.{rz}.mca"));
                read_file_readonly(&p).ok()
            });
            let Some(bytes) = region_bytes.as_ref() else {
                continue;
            };

            let in_near = (cx - center_cx).abs() <= radius_chunks
                && (cz - center_cz).abs() <= radius_chunks;

            if in_near {
                if let Ok(mut decoded) = decode_mca_chunk_full(
                    bytes,
                    dim,
                    cx,
                    cz,
                    &id_to_name,
                    atlas,
                    &mut te_id_counts,
                    &mut block_name_counts,
                ) {
                    subchunks.append(&mut decoded.grids);
                    for (k, v) in decoded.raw_blocks {
                        raw_subchunks.insert(k, v);
                    }
                    for (pos, te) in decoded.tile_entities {
                        tile_entities.insert(pos, te);
                    }
                    if let Some(cols) = decoded.dh_surface {
                        dh_columns.insert((cx, cz), cols);
                    }
                }
            } else if let Ok(Some(cols)) =
                decode_mca_chunk_heightmap_only(bytes, dim, cx, cz, &id_to_name)
            {
                dh_columns.insert((cx, cz), cols);
            }
        }
    }

    let mut top_blocks: Vec<_> = block_name_counts.into_iter().collect();
    top_blocks.sort_by(|a, b| b.1.cmp(&a.1));
    if !top_blocks.is_empty() {
        info!("Top 20 block registry names in dim {} (with resolved atlas tile):", dim);
        for (name, cnt) in top_blocks.into_iter().take(20) {
            let (tile_idx, matched) = atlas.resolve_registry_name(&name);
            let tile_label = atlas
                .tile_names
                .get(tile_idx as usize)
                .map(String::as_str)
                .unwrap_or("?");
            info!(
                "  {:>7}  {:36} -> [{}] {} (matched={})",
                cnt, name, tile_idx, tile_label, matched
            );
        }
    }
    let mut top_tes: Vec<_> = te_id_counts.into_iter().collect();
    top_tes.sort_by(|a, b| b.1.cmp(&a.1));
    if !top_tes.is_empty() {
        info!("Top 20 TileEntity IDs in dim {}:", dim);
        for (name, cnt) in top_tes.into_iter().take(20) {
            info!("  {:>7}  {}", cnt, name);
        }
    }

    info!(
        "Loaded {} non-empty subchunks + {} DH heightmap chunks around ({}, {}) in dim {} from {:?}",
        subchunks.len(),
        dh_columns.len(),
        center_x,
        center_z,
        dim,
        dim_dir
    );

    Ok(LoadedWorld {
        name: world_name,
        mode: "save-v2-headless".to_string(),
        dim,
        dim_name: dimension_name(dim),
        origin: [center_x, center_y, center_z],
        subchunks,
        id_to_name,
        raw_subchunks,
        tile_entities,
        dh_columns,
        dh_sqlite,
    })
}

fn read_file_readonly(path: &Path) -> Result<Vec<u8>> {
    let mut file = OpenOptions::new()
        .read(true)
        .write(false)
        .create(false)
        .open(path)
        .with_context(|| format!("open read-only {:?}", path))?;
    let mut out = Vec::new();
    file.read_to_end(&mut out)?;
    Ok(out)
}

fn classify_block(
    block_id: u32,
    meta: u8,
    id_to_name: &HashMap<u32, String>,
    atlas: &TextureAtlas,
    te_info: Option<&RichTileEntityInfo>,
) -> Option<BlockCell> {
    if block_id == 0 {
        return None;
    }
    let reg_name = id_to_name
        .get(&block_id)
        .map(String::as_str)
        .unwrap_or_else(|| fallback_vanilla_registry_name(block_id));

    if reg_name == "minecraft:air" {
        return None;
    }
    if reg_name == "minecraft:grass" {
        return Some(BlockCell::grass());
    }

    let lower = reg_name.to_ascii_lowercase();
    let (modid, block_part) = lower.split_once(':').unwrap_or(("minecraft", lower.as_str()));
    let (tile, _matched) = atlas.resolve_registry_name(reg_name);

    // 1. Exact TileEntity-based classification & shape/orientation for GT, AE2, EnderIO, CropsNH, Chests
    if let Some(te) = te_info {
        let te_lower = te.id.to_ascii_lowercase();

        if te.id == "BaseMetaPipeEntity" {
            let mid = te.mid.unwrap_or(0);
            if (4096..=5095).contains(&mid) {
                return Some(BlockCell::cube(TileId::EbfCasing as u16, RenderLayer::Opaque));
            }
            if is_gt_eu_cable_mid(mid) {
                return Some(BlockCell::conduit_masked(
                    TileId::EuCable as u16,
                    RenderLayer::EuPower,
                    te.connections,
                ));
            }
            return Some(BlockCell::conduit_masked(
                TileId::GtSteelPipe as u16,
                RenderLayer::GtPipe,
                te.connections,
            ));
        }

        if te.id == "BaseMetaTileEntity" {
            let front_tile = if te.active {
                TileId::MachineFrontActive as u16
            } else {
                TileId::MachineHull as u16
            };
            return Some(BlockCell::machine(
                TileId::MachineHull as u16,
                te.facing,
                front_tile,
            ));
        }

        if te_lower.contains("conduitbundle") {
            return Some(BlockCell::conduit(
                TileId::GtSteelPipe as u16,
                RenderLayer::GtPipe,
            ));
        }

        if te_lower.contains("tilecablebus") || te_lower.contains("cablebus") {
            return Some(BlockCell::conduit(
                TileId::Ae2DenseCable as u16,
                RenderLayer::Ae2Network,
            ));
        }

        if te_lower.contains("cropsticks") {
            return Some(BlockCell::shaped(
                TileId::WoodLog as u16,
                RenderLayer::Cutout,
                BlockShape::Cross,
            ));
        }

        if te_lower == "chest"
            || te_lower == "hopper"
            || te_lower.contains("barrel")
            || te_lower.contains("drawer")
        {
            return Some(BlockCell::shaped(
                tile,
                RenderLayer::Opaque,
                BlockShape::InsetBox,
            ));
        }
    }

    // 2. Strict modid-based infrastructure classification
    if matches!(
        modid,
        "appliedenergistics2" | "ae2fc" | "ae2stuff" | "extracells" | "thaumicenergistics"
    ) {
        if block_part.contains("cable") {
            return Some(BlockCell::conduit(
                TileId::Ae2DenseCable as u16,
                RenderLayer::Ae2Network,
            ));
        }
        let ae_tile = if block_part.contains("controller") {
            TileId::Ae2Controller as u16
        } else {
            tile
        };
        return Some(BlockCell::cube(ae_tile, RenderLayer::Ae2Network));
    }

    if modid == "gregtech" && block_part.contains("blockcasings5") {
        return Some(BlockCell::cube(
            TileId::KanthalCoil as u16,
            RenderLayer::EuPower,
        ));
    }

    if (modid == "buildcraft|transport" || modid == "extrautilities") && block_part.contains("pipe")
    {
        return Some(BlockCell::conduit(
            TileId::GtSteelPipe as u16,
            RenderLayer::GtPipe,
        ));
    }

    // 3. Emissive light sources & non-cube architectural shapes
    if block_part.contains("torch") || block_part.contains("lantern") {
        return Some(BlockCell::shaped(
            TileId::Torch as u16,
            RenderLayer::Emissive,
            BlockShape::Torch,
        ));
    }
    if block_part.contains("lava")
        || block_part.contains("glowstone")
        || block_part.contains("sea_lantern")
        || block_part.contains("lamp")
    {
        return Some(BlockCell::cube(tile, RenderLayer::Emissive));
    }
    if block_part.contains("slab") {
        let shape = if (meta & 8) != 0 {
            BlockShape::SlabTop
        } else {
            BlockShape::SlabBottom
        };
        return Some(BlockCell::shaped(tile, RenderLayer::Opaque, shape));
    }
    if block_part.contains("stair") {
        return Some(BlockCell::shaped(
            tile,
            RenderLayer::Opaque,
            BlockShape::Stair,
        ));
    }
    if block_part.contains("fence") || block_part.contains("wall") && !block_part.contains("tank")
    {
        return Some(BlockCell::shaped(
            tile,
            RenderLayer::Opaque,
            BlockShape::Fence,
        ));
    }
    if block_part.contains("tallgrass")
        || block_part.contains("flower")
        || block_part.contains("sapling")
        || block_part.contains("double_plant")
        || block_part.contains("reeds")
        || block_part.contains("crop")
    {
        return Some(BlockCell::shaped(
            TileId::Leaves as u16,
            RenderLayer::Cutout,
            BlockShape::Cross,
        ));
    }
    if block_part.contains("carpet")
        || block_part.contains("pressure_plate")
        || block_part.contains("snow_layer")
        || block_part.contains("glow_lichen")
        || block_part.contains("rail")
    {
        return Some(BlockCell::shaped(
            tile,
            RenderLayer::Opaque,
            BlockShape::ThinPlate,
        ));
    }
    if block_part.contains("chest") || block_part.contains("hopper") || block_part.contains("barrel")
    {
        return Some(BlockCell::shaped(
            tile,
            RenderLayer::Opaque,
            BlockShape::InsetBox,
        ));
    }

    // 4. Translucent liquids & glass
    if lower.contains("water")
        || lower.contains("glass")
        || lower.contains("ice")
        || lower.contains("portal")
    {
        return Some(BlockCell::cube(tile, RenderLayer::Translucent));
    }

    Some(BlockCell::cube(tile, RenderLayer::Opaque))
}

struct DecodedChunk {
    grids: Vec<SubchunkGrid>,
    raw_blocks: Vec<((i32, i32, i32), Vec<(u32, u8)>)>,
    tile_entities: Vec<((i32, i32, i32), RichTileEntityInfo)>,
    dh_surface: Option<Box<[DhColumnSample; 256]>>,
}

fn decompress_mca_chunk_nbt(mca_bytes: &[u8], cx: i32, cz: i32) -> Result<Option<HashMap<String, NbtVal>>> {
    if mca_bytes.len() < 8192 {
        return Ok(None);
    }
    let lx = cx.rem_euclid(32) as usize;
    let lz = cz.rem_euclid(32) as usize;
    let header_idx = (lx + lz * 32) * 4;
    let offset = ((mca_bytes[header_idx] as usize) << 16)
        | ((mca_bytes[header_idx + 1] as usize) << 8)
        | (mca_bytes[header_idx + 2] as usize);
    let sector_count = mca_bytes[header_idx + 3] as usize;
    if offset == 0 || sector_count == 0 {
        return Ok(None);
    }
    let start = offset * 4096;
    if start + 5 > mca_bytes.len() {
        return Ok(None);
    }
    let length = u32::from_be_bytes(mca_bytes[start..start + 4].try_into()?) as usize;
    let compression = mca_bytes[start + 4];
    if length <= 1 || start + 4 + length > mca_bytes.len() {
        return Ok(None);
    }
    let compressed = &mca_bytes[start + 5..start + 4 + length];
    const MAX_NBT_DECOMPRESSED_BYTES: u64 = 32 * 1024 * 1024;
    let mut raw_nbt = Vec::new();
    match compression {
        1 => {
            GzDecoder::new(compressed)
                .take(MAX_NBT_DECOMPRESSED_BYTES)
                .read_to_end(&mut raw_nbt)?;
        }
        2 => {
            ZlibDecoder::new(compressed)
                .take(MAX_NBT_DECOMPRESSED_BYTES)
                .read_to_end(&mut raw_nbt)?;
        }
        3 => {
            if compressed.len() as u64 > MAX_NBT_DECOMPRESSED_BYTES {
                return Ok(None);
            }
            raw_nbt.extend_from_slice(compressed);
        }
        _ => return Ok(None),
    }

    Ok(Some(parse_nbt_root(&raw_nbt)?))
}

#[allow(clippy::too_many_arguments)]
fn decode_mca_chunk_full(
    mca_bytes: &[u8],
    dim: i32,
    cx: i32,
    cz: i32,
    id_to_name: &HashMap<u32, String>,
    atlas: &TextureAtlas,
    te_id_counts: &mut HashMap<String, usize>,
    block_name_counts: &mut HashMap<String, usize>,
) -> Result<DecodedChunk> {
    let Some(root) = decompress_mca_chunk_nbt(mca_bytes, cx, cz)? else {
        return Ok(DecodedChunk {
            grids: Vec::new(),
            raw_blocks: Vec::new(),
            tile_entities: Vec::new(),
            dh_surface: None,
        });
    };
    let Some(NbtVal::Compound(level)) = root.get("Level") else {
        return Ok(DecodedChunk {
            grids: Vec::new(),
            raw_blocks: Vec::new(),
            tile_entities: Vec::new(),
            dh_surface: None,
        });
    };

    // Index TileEntities by (x, y, z) -> RichTileEntityInfo
    let mut te_by_pos: HashMap<(i32, i32, i32), RichTileEntityInfo> = HashMap::new();
    if let Some(NbtVal::List(tes)) = level.get("TileEntities") {
        for te in tes {
            if let NbtVal::Compound(c) = te {
                if let Some((pos, rich)) = extract_rich_tile_entity(c) {
                    let key = if let Some(m) = rich.mid {
                        format!("{}(mID={m})", rich.id)
                    } else {
                        rich.id.clone()
                    };
                    *te_id_counts.entry(key).or_insert(0) += 1;
                    te_by_pos.insert(pos, rich);
                }
            }
        }
    }

    let dh_surface = extract_chunk_dh_surface(level, dim, id_to_name);

    let Some(NbtVal::List(sections)) = level.get("Sections") else {
        return Ok(DecodedChunk {
            grids: Vec::new(),
            raw_blocks: Vec::new(),
            tile_entities: te_by_pos.into_iter().collect(),
            dh_surface,
        });
    };

    let mut grids = Vec::new();
    let mut raw_blocks = Vec::new();

    for sec in sections {
        let NbtVal::Compound(map) = sec else { continue };
        let Some(NbtVal::Byte(cy)) = map.get("Y") else {
            continue;
        };
        let cy = *cy as i32;
        if !(0..16).contains(&cy) {
            continue;
        }

        let sky_light_nibble = match map.get("SkyLight") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 2048 => Some(b),
            _ => None,
        };
        let block_light_nibble = match map.get("BlockLight") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 2048 => Some(b),
            _ => None,
        };
        let data_nibble = match map.get("Data") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 2048 => Some(b),
            _ => None,
        };

        let mut grid = SubchunkGrid::new(dim, cx, cy, cz);
        let mut sec_raw = vec![(0u32, 0u8); 4096];
        let mut non_empty = false;

        for idx in 0..4096usize {
            let block_id = read_section_block_id(map, idx);
            if block_id != 0 {
                if let Some(name) = id_to_name.get(&block_id) {
                    *block_name_counts.entry(name.clone()).or_insert(0) += 1;
                }
            }
            let x = idx & 15;
            let z = (idx >> 4) & 15;
            let y = (idx >> 8) & 15;
            let wx = cx * 16 + x as i32;
            let wy = cy * 16 + y as i32;
            let wz = cz * 16 + z as i32;
            let te_info = te_by_pos.get(&(wx, wy, wz));

            let meta = data_nibble.map(|d| nibble(d, idx)).unwrap_or(0);
            let sky_l = sky_light_nibble.map(|s| nibble(s, idx)).unwrap_or(15);
            let blk_l = block_light_nibble.map(|b| nibble(b, idx)).unwrap_or(0);
            grid.set_light(x, y, z, sky_l, blk_l);
            sec_raw[SubchunkGrid::idx(x, y, z)] = (block_id, meta);

            if let Some(cell) = classify_block(block_id, meta, id_to_name, atlas, te_info) {
                grid.set(x, y, z, Some(cell));
                non_empty = true;
            }
        }

        if non_empty {
            grids.push(grid);
            raw_blocks.push(((cx, cy, cz), sec_raw));
        }
    }

    Ok(DecodedChunk {
        grids,
        raw_blocks,
        tile_entities: te_by_pos.into_iter().collect(),
        dh_surface,
    })
}

fn decode_mca_chunk_heightmap_only(
    mca_bytes: &[u8],
    dim: i32,
    cx: i32,
    cz: i32,
    id_to_name: &HashMap<u32, String>,
) -> Result<Option<Box<[DhColumnSample; 256]>>> {
    let Some(root) = decompress_mca_chunk_nbt(mca_bytes, cx, cz)? else {
        return Ok(None);
    };
    let Some(NbtVal::Compound(level)) = root.get("Level") else {
        return Ok(None);
    };
    Ok(extract_chunk_dh_surface(level, dim, id_to_name))
}

fn read_section_block_id(section: &HashMap<String, NbtVal>, idx: usize) -> u32 {
    if let Some(NbtVal::ByteArray(b16)) = section.get("Blocks16") {
        if b16.len() >= 8192 {
            return u16::from_le_bytes([b16[idx * 2] as u8, b16[idx * 2 + 1] as u8]) as u32;
        }
    }
    if let Some(NbtVal::ByteArray(b8)) = section.get("Blocks") {
        if b8.len() >= 4096 {
            let mut id = (b8[idx] as u8) as u32;
            if let Some(NbtVal::ByteArray(add)) = section.get("Add") {
                if add.len() >= 2048 {
                    id |= (nibble(add, idx) as u32) << 8;
                }
            }
            if let Some(NbtVal::ByteArray(add2)) = section.get("Add2") {
                if add2.len() >= 2048 {
                    id |= (nibble(add2, idx) as u32) << 12;
                }
            }
            return id;
        }
    }
    0
}

fn extract_chunk_dh_surface(
    level: &HashMap<String, NbtVal>,
    dim: i32,
    id_to_name: &HashMap<u32, String>,
) -> Option<Box<[DhColumnSample; 256]>> {
    let hm = match level.get("HeightMap") {
        Some(NbtVal::IntArray(arr)) if arr.len() >= 256 => Some(arr),
        _ => None,
    };

    let mut sections_by_cy: HashMap<i32, &HashMap<String, NbtVal>> = HashMap::new();
    if let Some(NbtVal::List(secs)) = level.get("Sections") {
        for sec in secs {
            if let NbtVal::Compound(m) = sec {
                if let Some(NbtVal::Byte(cy)) = m.get("Y") {
                    sections_by_cy.insert(*cy as i32, m);
                }
            }
        }
    }

    if hm.is_none() && sections_by_cy.is_empty() {
        return None;
    }

    let mut cols = Box::new([DhColumnSample::grass(64); 256]);
    for lz in 0..16usize {
        for lx in 0..16usize {
            let col_idx = lz * 16 + lx;
            let top_y = hm
                .map(|arr| arr[col_idx].clamp(1, 255) - 1)
                .unwrap_or(63);
            let cy = top_y.div_euclid(16);
            let ly = top_y.rem_euclid(16) as usize;
            let block_id = sections_by_cy
                .get(&cy)
                .map(|sec| read_section_block_id(sec, (ly << 8) | (lz << 4) | lx))
                .unwrap_or(2);
            let reg_name = id_to_name
                .get(&block_id)
                .map(String::as_str)
                .unwrap_or_else(|| fallback_vanilla_registry_name(block_id));
            cols[col_idx] = classify_dh_surface_column(dim, (top_y + 1) as i16, reg_name);
        }
    }

    Some(cols)
}

fn extract_rich_tile_entity(c: &HashMap<String, NbtVal>) -> Option<((i32, i32, i32), RichTileEntityInfo)> {
    let NbtVal::String(id) = c.get("id")? else {
        return None;
    };
    let x = nbt_as_i64(c.get("x")?)? as i32;
    let y = nbt_as_i64(c.get("y")?)? as i32;
    let z = nbt_as_i64(c.get("z")?)? as i32;

    let mid = c.get("mID").and_then(nbt_as_i64).map(|v| v as i32);
    let connections = c
        .get("mConnections")
        .and_then(nbt_as_i64)
        .unwrap_or(0) as u8;
    let facing = c.get("mFacing").and_then(nbt_as_i64).unwrap_or(3) as u8;
    let active = c
        .get("mActive")
        .and_then(nbt_as_i64)
        .map(|v| v != 0)
        .unwrap_or(false);

    let eut = c.get("mEUt").and_then(nbt_as_i64).unwrap_or(0);
    let progress_ticks = c.get("mProgresstime").and_then(nbt_as_i64).unwrap_or(0) as i32;
    let max_progress_ticks = c.get("mMaxProgresstime").and_then(nbt_as_i64).unwrap_or(0) as i32;
    let stored_eu = c
        .get("mStoredEnergy")
        .or_else(|| c.get("stored"))
        .and_then(nbt_as_f64)
        .map(|v| v.round() as i64)
        .unwrap_or(0);
    let capacity_eu = c
        .get("maxStorage")
        .or_else(|| c.get("mMaxEnergy"))
        .and_then(nbt_as_f64)
        .map(|v| v.round() as i64)
        .unwrap_or(0);

    // GregTech 5u maintenance tool flags (`1` = OK, `0` = broken/unrepaired on multiblock controllers)
    let mut missing_tools = Vec::new();
    for (tag, label) in [
        ("mWrench", "Wrench"),
        ("mScrewdriver", "Screwdriver"),
        ("mSoftHammer", "Soft Mallet"),
        ("mHardHammer", "Hammer"),
        ("mSolderingTool", "Soldering Iron"),
        ("mCrowbar", "Crowbar"),
    ] {
        if let Some(val) = c.get(tag).and_then(nbt_as_i64) {
            if val == 0 {
                missing_tools.push(label);
            }
        }
    }
    let needs_maintenance = !missing_tools.is_empty();
    let maintenance_detail = if needs_maintenance {
        Some(format!("Needs {}", missing_tools.join(", ")))
    } else {
        None
    };

    let (fluid_name, fluid_amount) = c
        .get("mFluid")
        .or_else(|| c.get("Tank"))
        .and_then(|v| match v {
            NbtVal::Compound(fc) => {
                let name = match fc.get("FluidName") {
                    Some(NbtVal::String(s)) if !s.is_empty() => Some(s.clone()),
                    _ => None,
                };
                let amt = fc.get("Amount").and_then(nbt_as_i64).unwrap_or(0);
                name.map(|n| (Some(n), amt))
            }
            _ => None,
        })
        .unwrap_or((None, 0));

    let custom_name = match c.get("CustomName") {
        Some(NbtVal::String(s)) if !s.is_empty() => Some(s.clone()),
        _ => None,
    };

    let item_count = c
        .get("ItemCount")
        .or_else(|| c.get("mItemCount"))
        .and_then(nbt_as_i64)
        .unwrap_or(0);
    let item_name = if item_count > 0 {
        Some("Stored Items".to_string())
    } else {
        None
    };

    Some((
        (x, y, z),
        RichTileEntityInfo {
            id: id.clone(),
            mid,
            connections,
            facing,
            active,
            eut,
            progress_ticks,
            max_progress_ticks,
            stored_eu,
            capacity_eu,
            needs_maintenance,
            maintenance_detail,
            fluid_name,
            fluid_amount,
            fluid_capacity: if fluid_amount > 0 {
                fluid_amount.max(16_000)
            } else {
                0
            },
            item_name,
            item_count,
            custom_name,
        },
    ))
}

fn nbt_as_i64(val: &NbtVal) -> Option<i64> {
    match val {
        NbtVal::Byte(b) => Some(*b as i64),
        NbtVal::Short(s) => Some(*s as i64),
        NbtVal::Int(i) => Some(*i as i64),
        NbtVal::Long(l) => Some(*l),
        NbtVal::Float(f) => Some(*f as i64),
        NbtVal::Double(d) => Some(*d as i64),
        NbtVal::LongArray(arr) => arr.first().copied(),
        _ => None,
    }
}

fn nbt_as_f64(val: &NbtVal) -> Option<f64> {
    match val {
        NbtVal::Byte(b) => Some(*b as f64),
        NbtVal::Short(s) => Some(*s as f64),
        NbtVal::Int(i) => Some(*i as f64),
        NbtVal::Long(l) => Some(*l as f64),
        NbtVal::Float(f) => Some(*f as f64),
        NbtVal::Double(d) => Some(*d),
        _ => None,
    }
}

#[inline]
fn nibble(arr: &[i8], idx: usize) -> u8 {
    let byte = arr[idx >> 1] as u8;
    if idx & 1 == 0 {
        byte & 0x0F
    } else {
        (byte >> 4) & 0x0F
    }
}

fn read_level_dat_registry(path: &Path) -> Result<HashMap<u32, String>> {
    let mut file = OpenOptions::new()
        .read(true)
        .write(false)
        .create(false)
        .open(path)
        .with_context(|| format!("open read-only {:?}", path))?;
    let mut raw = Vec::new();
    GzDecoder::new(&mut file)
        .take(32 * 1024 * 1024)
        .read_to_end(&mut raw)?;
    let root = parse_nbt_root(&raw)?;
    let mut map = HashMap::new();

    if let Some(NbtVal::Compound(fml)) = root.get("FML") {
        if let Some(NbtVal::List(items)) = fml.get("ItemData") {
            for item in items {
                if let NbtVal::Compound(c) = item {
                    if let (Some(NbtVal::String(k)), Some(NbtVal::Int(v))) =
                        (c.get("K"), c.get("V"))
                    {
                        if let Some(clean) = k.strip_prefix('\u{0001}') {
                            if *v > 0 && !clean.is_empty() {
                                map.insert(*v as u32, clean.to_string());
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(map)
}

// ============================================================================
// Minimal, Zero-Dependency Minecraft 1.7.10 NBT Reader
// ============================================================================

#[derive(Debug)]
enum NbtVal {
    Byte(i8),
    Short(i16),
    Int(i32),
    Long(i64),
    Float(f32),
    Double(f64),
    ByteArray(Vec<i8>),
    String(String),
    List(Vec<NbtVal>),
    Compound(HashMap<String, NbtVal>),
    IntArray(Vec<i32>),
    LongArray(Vec<i64>),
}

const MAX_NBT_DEPTH: usize = 512;

fn remaining_bytes(cur: &Cursor<&[u8]>) -> usize {
    cur.get_ref().len().saturating_sub(cur.position() as usize)
}

fn parse_nbt_root(bytes: &[u8]) -> Result<HashMap<String, NbtVal>> {
    let mut cur = Cursor::new(bytes);
    let tag = read_u8(&mut cur)?;
    if tag != 10 {
        return Err(anyhow!("Expected root NBT compound (10), got {}", tag));
    }
    let _root_name = read_nbt_string(&mut cur)?;
    match read_nbt_payload(&mut cur, 10, 0)? {
        NbtVal::Compound(m) => Ok(m),
        _ => Err(anyhow!("Root NBT was not compound")),
    }
}

fn read_nbt_payload(cur: &mut Cursor<&[u8]>, tag: u8, depth: usize) -> Result<NbtVal> {
    if depth > MAX_NBT_DEPTH {
        return Err(anyhow!("NBT nesting depth exceeded {}", MAX_NBT_DEPTH));
    }
    Ok(match tag {
        1 => NbtVal::Byte(read_u8(cur)? as i8),
        2 => NbtVal::Short(read_i16(cur)?),
        3 => NbtVal::Int(read_i32(cur)?),
        4 => NbtVal::Long(read_i64(cur)?),
        5 => NbtVal::Float(f32::from_bits(read_i32(cur)? as u32)),
        6 => NbtVal::Double(f64::from_bits(read_i64(cur)? as u64)),
        7 => {
            let len = read_i32(cur)?.max(0) as usize;
            if len > remaining_bytes(cur) {
                return Err(anyhow!(
                    "NBT ByteArray length {} exceeds remaining bytes",
                    len
                ));
            }
            let mut buf = vec![0u8; len];
            cur.read_exact(&mut buf)?;
            NbtVal::ByteArray(buf.into_iter().map(|b| b as i8).collect())
        }
        8 => NbtVal::String(read_nbt_string(cur)?),
        9 => {
            let elem_tag = read_u8(cur)?;
            let len = read_i32(cur)?.max(0) as usize;
            if elem_tag != 0 && len > remaining_bytes(cur) {
                return Err(anyhow!("NBT List length {} exceeds remaining bytes", len));
            }
            let mut list = Vec::with_capacity(len.min(1024));
            for _ in 0..len {
                list.push(read_nbt_payload(cur, elem_tag, depth + 1)?);
            }
            NbtVal::List(list)
        }
        10 => {
            let mut map = HashMap::new();
            loop {
                let child_tag = read_u8(cur)?;
                if child_tag == 0 {
                    break;
                }
                let name = read_nbt_string(cur)?;
                let val = read_nbt_payload(cur, child_tag, depth + 1)?;
                map.insert(name, val);
            }
            NbtVal::Compound(map)
        }
        11 => {
            let len = read_i32(cur)?.max(0) as usize;
            if len.saturating_mul(4) > remaining_bytes(cur) {
                return Err(anyhow!(
                    "NBT IntArray length {} exceeds remaining bytes",
                    len
                ));
            }
            let mut arr = Vec::with_capacity(len.min(1024));
            for _ in 0..len {
                arr.push(read_i32(cur)?);
            }
            NbtVal::IntArray(arr)
        }
        12 => {
            let len = read_i32(cur)?.max(0) as usize;
            if len.saturating_mul(8) > remaining_bytes(cur) {
                return Err(anyhow!(
                    "NBT LongArray length {} exceeds remaining bytes",
                    len
                ));
            }
            let mut arr = Vec::with_capacity(len.min(1024));
            for _ in 0..len {
                arr.push(read_i64(cur)?);
            }
            NbtVal::LongArray(arr)
        }
        _ => {
            cur.seek(SeekFrom::End(0))?;
            return Err(anyhow!("Unknown NBT tag {}", tag));
        }
    })
}

fn read_u8(cur: &mut Cursor<&[u8]>) -> Result<u8> {
    let mut b = [0u8; 1];
    cur.read_exact(&mut b)?;
    Ok(b[0])
}
fn read_u16(cur: &mut Cursor<&[u8]>) -> Result<u16> {
    let mut b = [0u8; 2];
    cur.read_exact(&mut b)?;
    Ok(u16::from_be_bytes(b))
}
fn read_i16(cur: &mut Cursor<&[u8]>) -> Result<i16> {
    let mut b = [0u8; 2];
    cur.read_exact(&mut b)?;
    Ok(i16::from_be_bytes(b))
}
fn read_i32(cur: &mut Cursor<&[u8]>) -> Result<i32> {
    let mut b = [0u8; 4];
    cur.read_exact(&mut b)?;
    Ok(i32::from_be_bytes(b))
}
fn read_i64(cur: &mut Cursor<&[u8]>) -> Result<i64> {
    let mut b = [0u8; 8];
    cur.read_exact(&mut b)?;
    Ok(i64::from_be_bytes(b))
}
fn read_nbt_string(cur: &mut Cursor<&[u8]>) -> Result<String> {
    let len = read_u16(cur)? as usize;
    if len > remaining_bytes(cur) {
        return Err(anyhow!("NBT String length {} exceeds remaining bytes", len));
    }
    let mut buf = vec![0u8; len];
    cur.read_exact(&mut buf)?;
    Ok(String::from_utf8_lossy(&buf).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mesher::mesh_world_subchunks;

    #[test]
    fn demo_gtnh_base_builds_multi_layer_subchunks_inspects_headless_native_and_switches_dims() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let world = build_demo_gtnh_base();
        assert_eq!(world.mode, "demo");
        assert_eq!(world.dim, 0);
        assert_eq!(world.origin, [4, 8, 6]);
        assert!(!world.subchunks.is_empty());

        let mut seen_layers = HashSet::new();
        let mut total_tris = 0usize;
        for mesh in mesh_world_subchunks(&world.subchunks, &atlas) {
            seen_layers.insert(mesh.layer);
            assert_eq!(mesh.indices.len() % 3, 0);
            total_tris += mesh.indices.len() / 3;
        }
        assert!(seen_layers.contains(&RenderLayer::Opaque));
        assert!(seen_layers.contains(&RenderLayer::Translucent));
        assert!(seen_layers.contains(&RenderLayer::EuPower));
        assert!(seen_layers.contains(&RenderLayer::GtPipe));
        assert!(seen_layers.contains(&RenderLayer::Ae2Network));
        assert!(total_tris > 1000);

        // Headless native 0x09 inspection on Demo EBF controller at (3, 8, 0)
        let ebf = world.inspect_ray_hit(0, 3.5, 8.5, 0.5);
        assert!(ebf.headless_native);
        assert_eq!(ebf.x, 3);
        assert_eq!(ebf.y, 8);
        assert_eq!(ebf.z, 0);
        assert!(ebf.name.contains("Electric Blast Furnace"));
        assert_eq!(ebf.status, "Running");
        assert!(ebf.progress > 0.4);

        // Validate pinned card & pollBlocks + maintenance alert beacon
        let valid = world.validate_pinned_block("pin-1", Some(0), 3, 8, 0, "Electric Blast Furnace");
        assert_eq!(valid.is_valid, Some(true));
        let metrics = world.poll_assigned_blocks(
            0,
            &[PollBlockTarget {
                x: 3,
                y: 8,
                z: 0,
                dim: Some(0),
            }],
        );
        assert_eq!(metrics.len(), 1);
        assert_eq!(metrics[0].eu_stored_num, Some(14_200.0));
        assert!(!world.collect_alert_beacons().is_empty());

        // DH LOD generation with Near-Chunk Occupancy Bitmask seam culling
        let dh_tiles = world.build_dh_tiles(2, 1);
        assert!(!dh_tiles.is_empty());

        // Multi-dimension directory resolution (`DIM-1`, `DIM1`, `DIM180`)
        let root = Path::new("/tmp/gtnh-world");
        assert_eq!(resolve_dimension_dir(root, 0), root);
        assert_eq!(resolve_dimension_dir(root, -1), root.join("DIM-1"));
        assert_eq!(resolve_dimension_dir(root, 1), root.join("DIM1"));
        assert_eq!(resolve_dimension_dir(root, 180), root.join("DIM180"));
    }

    #[test]
    fn nibble_extracts_low_and_high_four_bits_with_signed_bytes() {
        let arr: [i8; 2] = [0xABu8 as i8, 0x3Cu8 as i8];
        assert_eq!(nibble(&arr, 0), 0x0B);
        assert_eq!(nibble(&arr, 1), 0x0A);
        assert_eq!(nibble(&arr, 2), 0x0C);
        assert_eq!(nibble(&arr, 3), 0x03);
    }

    #[test]
    fn parse_nbt_root_decodes_compound_types_and_rejects_malformed_inputs() {
        fn push_str(buf: &mut Vec<u8>, s: &str) {
            buf.extend_from_slice(&(s.len() as u16).to_be_bytes());
            buf.extend_from_slice(s.as_bytes());
        }

        let mut raw = Vec::new();
        raw.push(10);
        push_str(&mut raw, "");
        raw.push(1);
        push_str(&mut raw, "b");
        raw.push((-5i8) as u8);
        raw.push(3);
        push_str(&mut raw, "i");
        raw.extend_from_slice(&123456i32.to_be_bytes());
        raw.push(8);
        push_str(&mut raw, "s");
        push_str(&mut raw, "GTNH");
        raw.push(7);
        push_str(&mut raw, "ba");
        raw.extend_from_slice(&3i32.to_be_bytes());
        raw.extend_from_slice(&[1, 2, 3]);
        raw.push(11);
        push_str(&mut raw, "ia");
        raw.extend_from_slice(&1i32.to_be_bytes());
        raw.extend_from_slice(&42i32.to_be_bytes());
        raw.push(0);

        let parsed = parse_nbt_root(&raw).expect("valid NBT compound");
        assert!(matches!(parsed.get("b"), Some(NbtVal::Byte(-5))));
        assert!(matches!(parsed.get("i"), Some(NbtVal::Int(123456))));
        assert!(matches!(parsed.get("s"), Some(NbtVal::String(s)) if s == "GTNH"));
        assert!(matches!(parsed.get("ba"), Some(NbtVal::ByteArray(v)) if v.len() == 3));
        assert!(matches!(parsed.get("ia"), Some(NbtVal::IntArray(v)) if v == &vec![42]));

        assert!(parse_nbt_root(&[1, 0, 0]).is_err());

        let mut oob = vec![10, 0, 0, 7, 0, 1, b'x'];
        oob.extend_from_slice(&999_999i32.to_be_bytes());
        assert!(parse_nbt_root(&oob).is_err());
    }

    #[test]
    fn read_nbt_string_handles_unsigned_lengths_above_32767() {
        let long_str = "A".repeat(40_000);
        let mut raw = Vec::new();
        raw.push(10);
        raw.extend_from_slice(&0u16.to_be_bytes());
        raw.push(8);
        raw.extend_from_slice(&3u16.to_be_bytes());
        raw.extend_from_slice(b"big");
        raw.extend_from_slice(&(long_str.len() as u16).to_be_bytes());
        raw.extend_from_slice(long_str.as_bytes());
        raw.push(3);
        raw.extend_from_slice(&5u16.to_be_bytes());
        raw.extend_from_slice(b"after");
        raw.extend_from_slice(&77i32.to_be_bytes());
        raw.push(0);

        let parsed = parse_nbt_root(&raw).expect("unsigned >32767B NBT string must decode");
        assert!(matches!(parsed.get("big"), Some(NbtVal::String(s)) if s.len() == 40_000));
        assert!(matches!(parsed.get("after"), Some(NbtVal::Int(77))));

        let mut trunc = Vec::new();
        trunc.extend_from_slice(&40_000u16.to_be_bytes());
        trunc.extend_from_slice(b"short");
        let mut cur = Cursor::new(trunc.as_slice());
        assert!(read_nbt_string(&mut cur).is_err());
    }

    #[test]
    fn classify_block_handles_air_grass_and_gregtech_tile_entities() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let mut id_map = HashMap::new();
        id_map.insert(1, "minecraft:stone".to_string());
        id_map.insert(2, "minecraft:grass".to_string());
        id_map.insert(500, "gregtech:gt.blockmachines".to_string());

        assert!(classify_block(0, 0, &id_map, &atlas, None).is_none());
        assert_eq!(
            classify_block(2, 0, &id_map, &atlas, None),
            Some(BlockCell::grass())
        );

        let cable_te =
            RichTileEntityInfo::minimal("BaseMetaPipeEntity", Some(1500), 0b001100, 0, false);
        let cable = classify_block(500, 0, &id_map, &atlas, Some(&cable_te)).unwrap();
        assert_eq!(cable.layer, RenderLayer::EuPower);
        assert_eq!(cable.shape, BlockShape::Conduit(0b001100));

        let pipe_te =
            RichTileEntityInfo::minimal("BaseMetaPipeEntity", Some(5500), 0b000011, 0, false);
        let pipe = classify_block(500, 0, &id_map, &atlas, Some(&pipe_te)).unwrap();
        assert_eq!(pipe.layer, RenderLayer::GtPipe);
        assert_eq!(pipe.shape, BlockShape::Conduit(0b000011));

        let frame_te = RichTileEntityInfo::minimal("BaseMetaPipeEntity", Some(4200), 0, 0, false);
        let frame = classify_block(500, 0, &id_map, &atlas, Some(&frame_te)).unwrap();
        assert_eq!(frame.layer, RenderLayer::Opaque);
        assert_eq!(frame.shape, BlockShape::Cube);

        let mach_te = RichTileEntityInfo::minimal("BaseMetaTileEntity", Some(1000), 0, 3, true);
        let mach = classify_block(500, 0, &id_map, &atlas, Some(&mach_te)).unwrap();
        assert_eq!(mach.layer, RenderLayer::EuPower);
        assert_eq!(
            mach.tile_front,
            Some((3, TileId::MachineFrontActive as u16))
        );
    }

    #[test]
    fn loads_synthetic_multidim_mca_world_and_dh_sqlite_readonly() {
        use flate2::write::{GzEncoder, ZlibEncoder};
        use flate2::Compression;
        use std::io::Write;

        fn nbt_str(out: &mut Vec<u8>, s: &str) {
            out.extend_from_slice(&(s.len() as u16).to_be_bytes());
            out.extend_from_slice(s.as_bytes());
        }

        // Build minimal synthetic root level.dat with FML block ID 500 -> gregtech:gt.blockmachines
        let mut level_nbt = Vec::new();
        level_nbt.push(10); // root compound
        nbt_str(&mut level_nbt, "");
        level_nbt.push(10); // FML compound
        nbt_str(&mut level_nbt, "FML");
        level_nbt.push(9); // ItemData list of compounds
        nbt_str(&mut level_nbt, "ItemData");
        level_nbt.push(10); // elem = compound
        level_nbt.extend_from_slice(&1i32.to_be_bytes());
        level_nbt.push(8);
        nbt_str(&mut level_nbt, "K");
        nbt_str(&mut level_nbt, "\u{0001}gregtech:gt.blockmachines");
        level_nbt.push(3);
        nbt_str(&mut level_nbt, "V");
        level_nbt.extend_from_slice(&500i32.to_be_bytes());
        level_nbt.push(0); // end item compound
        level_nbt.push(0); // end FML
        level_nbt.push(0); // end root

        // Build minimal synthetic chunk (0, 0) NBT with HeightMap, EndlessIDs Blocks16, and GT BaseMetaTileEntity
        let mut chunk_nbt = Vec::new();
        chunk_nbt.push(10);
        nbt_str(&mut chunk_nbt, "");
        chunk_nbt.push(10);
        nbt_str(&mut chunk_nbt, "Level");
        // HeightMap: 256 ints = 65
        chunk_nbt.push(11);
        nbt_str(&mut chunk_nbt, "HeightMap");
        chunk_nbt.extend_from_slice(&256i32.to_be_bytes());
        for _ in 0..256 {
            chunk_nbt.extend_from_slice(&65i32.to_be_bytes());
        }
        // Sections: 1 section at Y=4 (y=64..79) with block (2, 0, 3) = ID 500
        chunk_nbt.push(9);
        nbt_str(&mut chunk_nbt, "Sections");
        chunk_nbt.push(10);
        chunk_nbt.extend_from_slice(&1i32.to_be_bytes());
        chunk_nbt.push(1);
        nbt_str(&mut chunk_nbt, "Y");
        chunk_nbt.push(4);
        chunk_nbt.push(7);
        nbt_str(&mut chunk_nbt, "Blocks16");
        chunk_nbt.extend_from_slice(&8192i32.to_be_bytes());
        let mut b16 = vec![0u8; 8192];
        let vox_idx = (3 << 4) | 2; // y=0, z=3, x=2 -> world (2, 64, 3)
        b16[vox_idx * 2..vox_idx * 2 + 2].copy_from_slice(&500u16.to_le_bytes());
        chunk_nbt.extend_from_slice(&b16);
        chunk_nbt.push(0); // end section
        // TileEntities: 1 GT EBF at (2, 64, 3)
        chunk_nbt.push(9);
        nbt_str(&mut chunk_nbt, "TileEntities");
        chunk_nbt.push(10);
        chunk_nbt.extend_from_slice(&1i32.to_be_bytes());
        chunk_nbt.push(8);
        nbt_str(&mut chunk_nbt, "id");
        nbt_str(&mut chunk_nbt, "BaseMetaTileEntity");
        for (k, v) in [("x", 2i32), ("y", 64), ("z", 3), ("mID", 1000), ("mEUt", -120)] {
            chunk_nbt.push(3);
            nbt_str(&mut chunk_nbt, k);
            chunk_nbt.extend_from_slice(&v.to_be_bytes());
        }
        chunk_nbt.push(1);
        nbt_str(&mut chunk_nbt, "mActive");
        chunk_nbt.push(1);
        chunk_nbt.push(1);
        nbt_str(&mut chunk_nbt, "mWrench");
        chunk_nbt.push(0); // triggers maintenance alert!
        chunk_nbt.push(0); // end TE
        chunk_nbt.push(0); // end Level
        chunk_nbt.push(0); // end root

        let mut zlib_enc = ZlibEncoder::new(Vec::new(), Compression::fast());
        zlib_enc.write_all(&chunk_nbt).unwrap();
        let compressed_chunk = zlib_enc.finish().unwrap();

        let mut mca = vec![0u8; 8192 + 4096];
        mca[0] = 0;
        mca[1] = 0;
        mca[2] = 2; // sector offset 2 (byte 8192)
        mca[3] = 1; // 1 sector
        let chunk_len = (compressed_chunk.len() + 1) as u32;
        mca[8192..8196].copy_from_slice(&chunk_len.to_be_bytes());
        mca[8196] = 2; // zlib
        mca[8197..8197 + compressed_chunk.len()].copy_from_slice(&compressed_chunk);

        let sandbox = std::env::temp_dir().join(format!(
            "gtnhvision-world-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(sandbox.join("region")).unwrap();
        std::fs::create_dir_all(sandbox.join("DIM-1").join("region")).unwrap();
        std::fs::create_dir_all(sandbox.join("data")).unwrap();

        let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
        gz.write_all(&level_nbt).unwrap();
        std::fs::write(sandbox.join("level.dat"), gz.finish().unwrap()).unwrap();
        std::fs::write(sandbox.join("region").join("r.0.0.mca"), &mca).unwrap();
        std::fs::write(sandbox.join("DIM-1").join("region").join("r.0.0.mca"), &mca).unwrap();

        let mut sqlite_hdr = vec![0u8; 4096];
        sqlite_hdr[0..16].copy_from_slice(b"SQLite format 3\0");
        sqlite_hdr[16..18].copy_from_slice(&4096u16.to_be_bytes());
        sqlite_hdr[28..32].copy_from_slice(&1u32.to_be_bytes());
        std::fs::write(sandbox.join("data").join("DistantHorizons.sqlite"), &sqlite_hdr).unwrap();

        let atlas = TextureAtlas::build(None, None).unwrap();
        let ow = load_gtnh_world(&sandbox, &atlas, 0, 64, 0, 1).expect("load Overworld");
        assert_eq!(ow.dim, 0);
        assert!(ow.dh_sqlite.is_some());
        assert_eq!(ow.subchunks.len(), 1);
        let inspected = ow.inspect_block_at(2, 64, 3);
        assert!(inspected.headless_native);
        assert_eq!(inspected.name, "Electric Blast Furnace");
        assert_eq!(inspected.status, "Needs Maintenance");
        assert_eq!(ow.collect_alert_beacons().len(), 1);

        let nether =
            load_gtnh_world_dim(&sandbox, -1, &atlas, 0, 64, 0, 1).expect("load DIM-1 Nether");
        assert_eq!(nether.dim, -1);
        assert_eq!(nether.dim_name, "Nether");
        assert_eq!(nether.subchunks.len(), 1);

        let _ = std::fs::remove_dir_all(&sandbox);
    }
}
