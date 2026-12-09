//! Strictly read-only Distant Horizons (`DistantHorizons.sqlite`) header/schema probe
//! and zero-C-dependency regional `.mca` HeightMap + Top-Block `0x03` Compact-Quad LOD mesher.
//!
//! Works out of the box on every Minecraft 1.7.10 / GTNH 2.9.0 world directory using strictly
//! read-only `OpenOptions::new().read(true)` file handles, Near-Chunk Occupancy Bitmask seam culling,
//! and 2D scanline greedy rectangle merging (`mesher::greedy_merge_2d`).

use crate::mesher::greedy_merge_2d;
use crate::protocol::{CompactDhVert12, DhCompactTileMesh};
use anyhow::Result;
use image::{ImageBuffer, Rgba, RgbaImage};
use std::collections::{HashMap, HashSet};
use std::fs::OpenOptions;
use std::io::{Cursor, Read};
use std::path::{Path, PathBuf};

const SQLITE3_MAGIC: &[u8; 16] = b"SQLite format 3\0";

/// Read-only metadata extracted from a `DistantHorizons.sqlite` database header (zero SQLite C library needed).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DhSqliteInfo {
    pub path: PathBuf,
    pub file_size_bytes: u64,
    pub page_size: u32,
    pub page_count: u32,
    pub wal_mode: bool,
    pub wal_sidecar_present: bool,
    pub schema_cookie: u32,
    pub detected_dh_tables: Vec<String>,
}

/// Inspects candidate `DistantHorizons.sqlite` locations strictly read-only (`write(false), create(false)`).
pub fn probe_dh_sqlite_readonly(world_dir: &Path, dim_dir: &Path) -> Option<DhSqliteInfo> {
    let candidates = [
        dim_dir.join("data").join("DistantHorizons.sqlite"),
        dim_dir.join("DistantHorizons.sqlite"),
        world_dir.join("data").join("DistantHorizons.sqlite"),
        world_dir.join("DistantHorizons.sqlite"),
    ];

    for path in candidates {
        if let Some(info) = inspect_sqlite_file_readonly(&path) {
            return Some(info);
        }
    }
    None
}

pub fn inspect_sqlite_file_readonly(path: &Path) -> Option<DhSqliteInfo> {
    let mut file = OpenOptions::new()
        .read(true)
        .write(false)
        .create(false)
        .open(path)
        .ok()?;
    let file_size_bytes = file.metadata().ok()?.len();
    if file_size_bytes < 100 {
        return None;
    }

    let mut page1 = vec![0u8; 4096.min(file_size_bytes as usize)];
    let n = file.read(&mut page1).ok()?;
    if n < 100 || &page1[0..16] != SQLITE3_MAGIC {
        return None;
    }

    let raw_ps = u16::from_be_bytes([page1[16], page1[17]]);
    let page_size: u32 = if raw_ps == 1 { 65_536 } else { raw_ps as u32 };
    let wal_mode = page1[18] == 2 || page1[19] == 2;
    let page_count = u32::from_be_bytes([page1[28], page1[29], page1[30], page1[31]]);
    let schema_cookie = u32::from_be_bytes([page1[40], page1[41], page1[42], page1[43]]);

    // If page_size > 4096 and file has full page 1, read remaining bytes of page 1 to inspect sqlite_master text
    let target_p1 = (page_size as usize).min(65_536).min(file_size_bytes as usize);
    if target_p1 > page1.len() {
        let extra_len = target_p1 - page1.len();
        let mut extra = vec![0u8; extra_len];
        if let Ok(en) = file.read(&mut extra) {
            page1.extend_from_slice(&extra[..en]);
        }
    }

    let lossy = String::from_utf8_lossy(&page1);
    let mut detected_dh_tables = Vec::new();
    for needle in ["FullData", "DhFullData", "LodData", "MetaFile"] {
        if lossy.contains(needle) {
            detected_dh_tables.push(needle.to_string());
        }
    }

    let wal_path = PathBuf::from(format!("{}-wal", path.display()));
    let wal_sidecar_present = wal_path.is_file();

    Some(DhSqliteInfo {
        path: path.to_path_buf(),
        file_size_bytes,
        page_size,
        page_count,
        wal_mode,
        wal_sidecar_present,
        schema_cookie,
        detected_dh_tables,
    })
}

/// Surface column sample used to compile regional `0x03` compact quad tiles.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DhColumnSample {
    pub height_y: i16,
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub tex_tile_id: u8,
    pub packed_light: u8,
    pub is_water: bool,
}

impl DhColumnSample {
    pub const fn grass(height_y: i16) -> Self {
        Self {
            height_y,
            r: 92,
            g: 158,
            b: 72,
            tex_tile_id: 1,
            packed_light: 0xF0,
            is_water: false,
        }
    }

    pub const fn water(height_y: i16) -> Self {
        Self {
            height_y,
            r: 44,
            g: 114,
            b: 212,
            tex_tile_id: 0,
            packed_light: 0xF0,
            is_water: true,
        }
    }

    pub const fn stone(height_y: i16) -> Self {
        Self {
            height_y,
            r: 126,
            g: 128,
            b: 132,
            tex_tile_id: 2,
            packed_light: 0xF0,
            is_water: false,
        }
    }

    pub const fn sand(height_y: i16) -> Self {
        Self {
            height_y,
            r: 218,
            g: 206,
            b: 158,
            tex_tile_id: 3,
            packed_light: 0xF0,
            is_water: false,
        }
    }

    pub const fn snow(height_y: i16) -> Self {
        Self {
            height_y,
            r: 240,
            g: 246,
            b: 250,
            tex_tile_id: 4,
            packed_light: 0xF0,
            is_water: false,
        }
    }

    pub const fn netherrack(height_y: i16) -> Self {
        Self {
            height_y,
            r: 128,
            g: 58,
            b: 54,
            tex_tile_id: 5,
            packed_light: 0x94,
            is_water: false,
        }
    }

    pub const fn end_stone(height_y: i16) -> Self {
        Self {
            height_y,
            r: 218,
            g: 222,
            b: 168,
            tex_tile_id: 3,
            packed_light: 0xC0,
            is_water: false,
        }
    }
}

/// Maps `dh_range` (`0..=6` from `0x07 CAMERA_FOCUS`) to the maximum active DH tier (`0` when Off).
#[inline]
pub fn max_tier_for_dh_range(dh_range: u8) -> u8 {
    match dh_range {
        0 => 0,
        1 => 2,
        2 => 3,
        3 | 4 => 4,
        5 => 5,
        _ => 6,
    }
}

/// Grid resolution per regional DH tile (`32` for Fast, `64` for Ultra/Max/Extreme).
#[inline]
pub fn grid_res_for_quality(tier: u8, dh_quality: u8) -> usize {
    match dh_quality {
        0 => 32,
        1 => {
            if tier == 1 {
                64
            } else {
                32
            }
        }
        _ => 64,
    }
}

/// Builds the `256x256` ratio-encoded DH block texture atlas PNG (`tier = 0xFF`) centered on neutral gray `128`.
pub fn build_dh_ratio_atlas_png() -> Result<Vec<u8>> {
    let img: RgbaImage = ImageBuffer::from_fn(256, 256, |px, py| {
        let tile_x = px / 16;
        let tile_y = py / 16;
        let tile_id = tile_y * 16 + tile_x;
        let lx = px % 16;
        let ly = py % 16;

        // Neutral slot 0 (water / smooth) = exact 128
        if tile_id == 0 {
            return Rgba([128, 128, 128, 255]);
        }

        let mut h = lx
            .wrapping_mul(374_761_393)
            ^ ly.wrapping_mul(668_265_263)
            ^ tile_id.wrapping_mul(1_274_126_177);
        h = (h ^ (h >> 13)).wrapping_mul(1_274_126_177);
        let noise = (((h ^ (h >> 16)) & 0x1F) as i32) - 16; // -16..+15 gentle micro-detail around 128
        let v = (128 + noise).clamp(96, 160) as u8;
        Rgba([v, v, v, 255])
    });

    let mut png = Vec::new();
    img.write_to(&mut Cursor::new(&mut png), image::ImageFormat::Png)?;
    Ok(png)
}

/// Compiles a single regional `DhCompactTileMesh` (`tier in 1..=6`, `tile_blocks = 64 << (tier - 1)`)
/// using Near-Chunk Occupancy Bitmask seam culling (`Tier 1..=2`) and 2D scanline greedy quad merging
/// plus watertight vertical cliff skirts.
pub fn compile_dh_tile<F>(
    dim: i32,
    tier: u8,
    rx: i32,
    rz: i32,
    grid_res: usize,
    near_occupied_chunks: &HashSet<(i32, i32)>,
    mut sample_fn: F,
) -> Option<DhCompactTileMesh>
where
    F: FnMut(i32, i32) -> Option<DhColumnSample>,
{
    if !(1..=6).contains(&tier) || grid_res == 0 {
        return None;
    }
    let tile_blocks = 64i32 << (tier - 1);
    let step = (tile_blocks as usize / grid_res).max(1) as i32;
    let res = (tile_blocks / step) as usize;
    let base_wx = rx * tile_blocks;
    let base_wz = rz * tile_blocks;

    // Sample (res + 2) x (res + 2) padded height/surface grid so boundary cliff skirts seal cleanly
    let pad_w = res + 2;
    let mut padded: Vec<Option<DhColumnSample>> = vec![None; pad_w * pad_w];
    for gz in 0..pad_w {
        let wz = base_wz + ((gz as i32) - 1) * step + (step / 2);
        for gx in 0..pad_w {
            let wx = base_wx + ((gx as i32) - 1) * step + (step / 2);
            padded[gz * pad_w + gx] = sample_fn(wx, wz);
        }
    }

    // Build active cell mask excluding cells covered by Tier 0 Near-Chunk Occupancy Bitmask
    let mut mask: Vec<Option<DhColumnSample>> = vec![None; res * res];
    let mut any_visible = false;
    for gz in 0..res {
        for gx in 0..res {
            let Some(col) = padded[(gz + 1) * pad_w + (gx + 1)] else {
                continue;
            };
            if tier <= 2 && !near_occupied_chunks.is_empty() {
                let x0 = base_wx + (gx as i32) * step;
                let z0 = base_wz + (gz as i32) * step;
                let x1 = x0 + step - 1;
                let z1 = z0 + step - 1;
                let mut all_near = true;
                'chk: for cz in x_to_chunk(z0)..=x_to_chunk(z1) {
                    for cx in x_to_chunk(x0)..=x_to_chunk(x1) {
                        if !near_occupied_chunks.contains(&(cx, cz)) {
                            all_near = false;
                            break 'chk;
                        }
                    }
                }
                if all_near {
                    continue;
                }
            }
            mask[gz * res + gx] = Some(col);
            any_visible = true;
        }
    }

    if !any_visible {
        return None;
    }

    let mut vertices: Vec<CompactDhVert12> = Vec::new();

    // 1. 2D Greedy-Merged Top (+Y, normal_idx = 0) Quads
    for rect in greedy_merge_2d(res, res, &mask) {
        let c = rect.key;
        let x0 = (rect.u as i32 * step) as i16;
        let z0 = (rect.v as i32 * step) as i16;
        let x1 = ((rect.u + rect.w) as i32 * step) as i16;
        let z1 = ((rect.v + rect.h) as i32 * step) as i16;
        let y = c.height_y;
        let flags = if c.is_water { 0x80 } else { 0x00 }; // normalIdx = 0 (+Y)

        push_quad_verts(
            &mut vertices,
            [[x0, y, z1], [x1, y, z1], [x1, y, z0], [x0, y, z0]],
            c,
            flags,
        );
    }

    // 2. Watertight Cliff Side Skirts (-Z=2, +Z=3, -X=4, +X=5) where height drops to adjacent column
    for gz in 0..res {
        for gx in 0..res {
            let Some(c) = mask[gz * res + gx] else {
                continue;
            };
            if c.is_water {
                continue;
            }
            let x0 = (gx as i32 * step) as i16;
            let x1 = ((gx + 1) as i32 * step) as i16;
            let z0 = (gz as i32 * step) as i16;
            let z1 = ((gz + 1) as i32 * step) as i16;
            let y_hi = c.height_y;

            let neighbor_floor = |pgx: usize, pgz: usize| -> i16 {
                match padded[pgz * pad_w + pgx] {
                    Some(nb) if nb.is_water => nb.height_y.saturating_sub(1),
                    Some(nb) => nb.height_y,
                    None => y_hi,
                }
            };

            // -Z (North, normalIdx = 2)
            let y_nz = neighbor_floor(gx + 1, gz);
            if y_hi > y_nz {
                push_quad_verts(
                    &mut vertices,
                    [[x1, y_nz, z0], [x0, y_nz, z0], [x0, y_hi, z0], [x1, y_hi, z0]],
                    c,
                    2,
                );
            }
            // +Z (South, normalIdx = 3)
            let y_pz = neighbor_floor(gx + 1, gz + 2);
            if y_hi > y_pz {
                push_quad_verts(
                    &mut vertices,
                    [[x0, y_pz, z1], [x1, y_pz, z1], [x1, y_hi, z1], [x0, y_hi, z1]],
                    c,
                    3,
                );
            }
            // -X (West, normalIdx = 4)
            let y_nx = neighbor_floor(gx, gz + 1);
            if y_hi > y_nx {
                push_quad_verts(
                    &mut vertices,
                    [[x0, y_nx, z0], [x0, y_nx, z1], [x0, y_hi, z1], [x0, y_hi, z0]],
                    c,
                    4,
                );
            }
            // +X (East, normalIdx = 5)
            let y_px = neighbor_floor(gx + 2, gz + 1);
            if y_hi > y_px {
                push_quad_verts(
                    &mut vertices,
                    [[x1, y_px, z1], [x1, y_px, z0], [x1, y_hi, z0], [x1, y_hi, z1]],
                    c,
                    5,
                );
            }
        }
    }

    if vertices.is_empty() {
        None
    } else {
        Some(DhCompactTileMesh {
            dim,
            tier,
            rx,
            rz,
            vertices,
        })
    }
}

#[inline]
fn x_to_chunk(coord: i32) -> i32 {
    coord.div_euclid(16)
}

#[inline]
fn push_quad_verts(
    out: &mut Vec<CompactDhVert12>,
    positions: [[i16; 3]; 4],
    c: DhColumnSample,
    flags: u8,
) {
    for p in positions {
        out.push(CompactDhVert12 {
            ix: p[0],
            iy: p[1],
            iz: p[2],
            r: c.r,
            g: c.g,
            b: c.b,
            tex_tile_id: c.tex_tile_id,
            packed_light: c.packed_light,
            flags,
        });
    }
}

/// Builds concentric regional DH LOD tiles around `(center_x, center_z)` for the built-in GTNH Demo Base
/// or procedural dimension terrain so 1:1 `ImmersiveSpace` has seamless horizon rings out of the box.
pub fn build_procedural_dh_tiles(
    dim: i32,
    center_x: i32,
    center_z: i32,
    dh_range: u8,
    dh_quality: u8,
    near_occupied_chunks: &HashSet<(i32, i32)>,
) -> Vec<DhCompactTileMesh> {
    let max_tier = max_tier_for_dh_range(dh_range);
    if max_tier == 0 {
        return Vec::new();
    }

    let mut tiles = Vec::new();
    for tier in 1..=max_tier {
        let tile_blocks = 64i32 << (tier - 1);
        let center_rx = center_x.div_euclid(tile_blocks);
        let center_rz = center_z.div_euclid(tile_blocks);
        let ring_r: i32 = if tier <= 2 { 2 } else { 1 };
        let res = grid_res_for_quality(tier, dh_quality);

        let mut coords: Vec<(i32, i32, i32)> = Vec::new();
        for drz in -ring_r..=ring_r {
            for drx in -ring_r..=ring_r {
                // Skip inner core of higher tiers already covered by Tier - 1
                if tier > 1 && drx == 0 && drz == 0 {
                    continue;
                }
                let dist2 = drx * drx + drz * drz;
                coords.push((dist2, center_rx + drx, center_rz + drz));
            }
        }
        // Nearest-first radial ordering
        coords.sort_by_key(|c| c.0);

        for (_, rx, rz) in coords {
            if let Some(mesh) = compile_dh_tile(
                dim,
                tier,
                rx,
                rz,
                res,
                near_occupied_chunks,
                |wx, wz| Some(procedural_column(dim, wx, wz)),
            ) {
                tiles.push(mesh);
            }
        }
    }
    tiles
}

fn procedural_column(dim: i32, wx: i32, wz: i32) -> DhColumnSample {
    let fx = wx as f32 * 0.018;
    let fz = wz as f32 * 0.018;
    let ridge = ((fx.sin() * fz.cos()) + ((fx * 0.43 + 1.1).cos() * (fz * 0.37 - 0.7).sin())) * 0.5;
    match dim {
        -1 => {
            let h = (42.0 + ridge * 18.0).round() as i16;
            DhColumnSample::netherrack(h.max(12))
        }
        1 => {
            let dist = ((wx * wx + wz * wz) as f32).sqrt();
            if dist > 260.0 && ridge < -0.15 {
                DhColumnSample::end_stone(48)
            } else {
                DhColumnSample::end_stone((58.0 + ridge * 8.0).round() as i16)
            }
        }
        _ => {
            // Smoothly join Demo Base ground elevation (y = 8) near origin and rise into rolling hills/lakes
            let dist = ((wx * wx + wz * wz) as f32).sqrt();
            let blend = ((dist - 48.0) / 96.0).clamp(0.0, 1.0);
            let hill = 8.0 + blend * (10.0 + ridge * 22.0);
            let y = hill.round() as i16;
            if y <= 7 {
                DhColumnSample::water(7)
            } else if y == 8 && blend > 0.35 {
                DhColumnSample::sand(8)
            } else if y >= 24 {
                DhColumnSample::snow(y)
            } else if y >= 19 {
                DhColumnSample::stone(y)
            } else {
                DhColumnSample::grass(y)
            }
        }
    }
}

/// Maps a chunk column `(height_y, surface_reg_name)` extracted from `.mca` `HeightMap` + top section
/// to an authentic `DhColumnSample`.
pub fn classify_dh_surface_column(dim: i32, height_y: i16, reg_name: &str) -> DhColumnSample {
    let lower = reg_name.to_ascii_lowercase();
    if lower.contains("water") {
        DhColumnSample::water(height_y)
    } else if lower.contains("sand") {
        DhColumnSample::sand(height_y)
    } else if lower.contains("snow") || lower.contains("ice") {
        DhColumnSample::snow(height_y)
    } else if lower.contains("netherrack") || dim == -1 {
        DhColumnSample::netherrack(height_y)
    } else if lower.contains("end_stone") || dim == 1 {
        DhColumnSample::end_stone(height_y)
    } else if lower.contains("stone") || lower.contains("cobble") || lower.contains("gravel") || lower.contains("ore") {
        DhColumnSample::stone(height_y)
    } else if lower.contains("dirt") || lower.contains("mud") {
        DhColumnSample {
            height_y,
            r: 134,
            g: 96,
            b: 67,
            tex_tile_id: 6,
            packed_light: 0xF0,
            is_water: false,
        }
    } else if lower.contains("leaves") || lower.contains("foliage") {
        DhColumnSample {
            height_y,
            r: 64,
            g: 128,
            b: 52,
            tex_tile_id: 7,
            packed_light: 0xF0,
            is_water: false,
        }
    } else {
        DhColumnSample::grass(height_y)
    }
}

/// Compiles regional `0x03` compact-quad DH tiles from pre-extracted `(cx, cz) -> [DhColumnSample; 256]`
/// `.mca` chunk heightmaps (strictly read-only).
pub fn compile_mca_heightmap_dh_tiles(
    dim: i32,
    center_x: i32,
    center_z: i32,
    dh_range: u8,
    dh_quality: u8,
    near_occupied_chunks: &HashSet<(i32, i32)>,
    chunk_columns: &HashMap<(i32, i32), Box<[DhColumnSample; 256]>>,
) -> Vec<DhCompactTileMesh> {
    if chunk_columns.is_empty() {
        return Vec::new();
    }
    let max_tier = max_tier_for_dh_range(dh_range).min(3);
    if max_tier == 0 {
        return Vec::new();
    }

    let mut tiles = Vec::new();
    for tier in 1..=max_tier {
        let tile_blocks = 64i32 << (tier - 1);
        let center_rx = center_x.div_euclid(tile_blocks);
        let center_rz = center_z.div_euclid(tile_blocks);
        let ring_r: i32 = if tier == 1 { 3 } else { 2 };
        let res = grid_res_for_quality(tier, dh_quality);

        let mut coords = Vec::new();
        for drz in -ring_r..=ring_r {
            for drx in -ring_r..=ring_r {
                coords.push((drx * drx + drz * drz, center_rx + drx, center_rz + drz));
            }
        }
        coords.sort_by_key(|c| c.0);

        for (_, rx, rz) in coords {
            if let Some(mesh) = compile_dh_tile(
                dim,
                tier,
                rx,
                rz,
                res,
                near_occupied_chunks,
                |wx, wz| {
                    let cx = wx.div_euclid(16);
                    let cz = wz.div_euclid(16);
                    let lx = wx.rem_euclid(16) as usize;
                    let lz = wz.rem_euclid(16) as usize;
                    chunk_columns.get(&(cx, cz)).map(|cols| cols[lz * 16 + lx])
                },
            ) {
                tiles.push(mesh);
            }
        }
    }
    tiles
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::encode_dh_lod_compact_tile;

    #[test]
    fn greedy_merges_flat_64x64_dh_region_into_single_quad_and_culls_near_occupied_chunks() {
        let empty_near = HashSet::new();
        let flat = compile_dh_tile(0, 1, 0, 0, 64, &empty_near, |_wx, _wz| {
            Some(DhColumnSample::grass(64))
        })
        .expect("flat DH tile");

        // 64x64 uniform height=64 plain has 0 cliff drops and greedy-merges into 1 single +Y quad (4 vertices!)
        assert_eq!(flat.vertices.len(), 4);
        let wire = encode_dh_lod_compact_tile(&flat);
        assert_eq!(wire.len(), 5 + 21 + 4 * 12);

        // Now mark all 4x4 chunks (0..4, 0..4) of Tier 1 tile (0, 0) as Near-Field occupied -> completely culled!
        let mut full_near = HashSet::new();
        for cz in 0..4 {
            for cx in 0..4 {
                full_near.insert((cx, cz));
            }
        }
        let culled = compile_dh_tile(0, 1, 0, 0, 64, &full_near, |_wx, _wz| {
            Some(DhColumnSample::grass(64))
        });
        assert!(
            culled.is_none(),
            "Tier 1 tile fully covered by Near-Chunk Occupancy Bitmask must be seam-culled"
        );
    }

    #[test]
    fn inspects_sqlite_header_readonly_and_generates_256x256_dh_ratio_atlas() {
        let png = build_dh_ratio_atlas_png().expect("DH ratio atlas PNG");
        assert!(png.starts_with(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]));
        let decoded = image::load_from_memory(&png).unwrap().to_rgba8();
        assert_eq!(decoded.dimensions(), (256, 256));
        assert_eq!(*decoded.get_pixel(0, 0), Rgba([128, 128, 128, 255]));

        // Build a synthetic 4096-byte read-only SQLite3 header with WAL flags & FullData table text
        let tmp_path = std::env::temp_dir().join(format!(
            "gtnhvision-dh-sqlite-test-{}.sqlite",
            std::process::id()
        ));
        let mut fake_db = vec![0u8; 4096];
        fake_db[0..16].copy_from_slice(SQLITE3_MAGIC);
        fake_db[16..18].copy_from_slice(&4096u16.to_be_bytes());
        fake_db[18] = 2; // WAL write version
        fake_db[19] = 2; // WAL read version
        fake_db[28..32].copy_from_slice(&128u32.to_be_bytes());
        fake_db[40..44].copy_from_slice(&7u32.to_be_bytes());
        let sql_text = b"CREATE TABLE FullData (DetailLevel INT, PosX INT, PosZ INT, Data BLOB)";
        fake_db[120..120 + sql_text.len()].copy_from_slice(sql_text);
        std::fs::write(&tmp_path, &fake_db).unwrap();

        let info = inspect_sqlite_file_readonly(&tmp_path).expect("valid SQLite3 header");
        assert_eq!(info.page_size, 4096);
        assert_eq!(info.page_count, 128);
        assert!(info.wal_mode);
        assert_eq!(info.schema_cookie, 7);
        assert!(info.detected_dh_tables.contains(&"FullData".to_string()));

        let _ = std::fs::remove_file(&tmp_path);
    }
}
