use anyhow::Result;
use image::{ImageBuffer, Rgba, RgbaImage};
use std::collections::HashMap;
use std::fs::File;
use std::io::{Cursor, Read};
use std::path::Path;
use tracing::{info, warn};
use zip::ZipArchive;

/// Logical block visual styles used by both the demo generator and GTNH registry mapping.
#[repr(u16)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TileId {
    Stone = 0,
    GrassTop = 1,
    GrassSide = 2,
    Dirt = 3,
    LabFloor = 4,
    EbfCasing = 5,
    KanthalCoil = 6,
    MachineHull = 7,
    MachineFrontActive = 8,
    EuCable = 9,
    GtSteelPipe = 10,
    Ae2Controller = 11,
    Ae2DenseCable = 12,
    CleanroomGlass = 13,
    CleanroomFilter = 14,
    StargateRing = 15,
    StargateChevron = 16,
    StargatePortal = 17,
    Water = 18,
    WoodLog = 19,
    Leaves = 20,
    OreGold = 21,
    Brick = 22,
    Unknown = 23,
}

pub struct TextureAtlas {
    pub width: u32,
    pub height: u32,
    pub tile_px: u16,
    pub tiles_per_row: u16,
    pub png_bytes: Vec<u8>,
    pub name_to_tile: HashMap<String, u16>,
}

impl TextureAtlas {
    /// Builds a 4x nearest-neighbor upscaled PNG atlas (64x64 per 16x16 source tile)
    /// so RealityKit renders razor-sharp Minecraft pixel art without linear blur.
    pub fn build(mods_dir: Option<&Path>) -> Result<Self> {
        let mut raw_tiles: Vec<RgbaImage> = Vec::new();
        let mut name_to_tile: HashMap<String, u16> = HashMap::new();

        // 1. Seed deterministic 16x16 procedural GTNH + vanilla tiles (indices 0..=23)
        let builtins: [(TileId, &str, RgbaImage); 24] = [
            (TileId::Stone, "minecraft:stone", make_noisy_tile([126, 128, 132, 255], 14, 1)),
            (TileId::GrassTop, "minecraft:grass_top", make_noisy_tile([92, 158, 72, 255], 16, 2)),
            (TileId::GrassSide, "minecraft:grass_side", make_grass_side()),
            (TileId::Dirt, "minecraft:dirt", make_noisy_tile([134, 96, 67, 255], 16, 3)),
            (TileId::LabFloor, "chisel:laboratoryblock", make_bordered_tile([220, 226, 232, 255], [164, 174, 184, 255])),
            (TileId::EbfCasing, "gregtech:gt.blockcasings.11", make_bordered_tile([64, 68, 74, 255], [38, 42, 48, 255])),
            (TileId::KanthalCoil, "gregtech:gt.blockcasings5.1", make_coil_tile([214, 152, 54, 255], [128, 78, 28, 255])),
            (TileId::MachineHull, "gregtech:gt.blockmachines", make_bordered_tile([182, 194, 208, 255], [116, 128, 144, 255])),
            (TileId::MachineFrontActive, "gregtech:gt.machine.active", make_machine_front([255, 168, 46, 255])),
            (TileId::EuCable, "gregtech:gt.cable", make_striped_tile([28, 30, 34, 255], [242, 194, 48, 255])),
            (TileId::GtSteelPipe, "gregtech:gt.pipe", make_striped_tile([132, 140, 150, 255], [88, 96, 108, 255])),
            (TileId::Ae2Controller, "appliedenergistics2:tile.BlockController", make_ae2_controller()),
            (TileId::Ae2DenseCable, "appliedenergistics2:tile.BlockCableBus", make_striped_tile([96, 56, 184, 255], [156, 114, 248, 255])),
            (TileId::CleanroomGlass, "gregtech:gt.cleanroom.glass", make_glass_tile([176, 224, 242, 145])),
            (TileId::CleanroomFilter, "gregtech:gt.cleanroom.filter", make_grid_tile([208, 220, 228, 255], [122, 138, 152, 255])),
            (TileId::StargateRing, "SGCraft:stargateRing", make_bordered_tile([74, 82, 98, 255], [46, 52, 64, 255])),
            (TileId::StargateChevron, "SGCraft:stargateChevron", make_machine_front([255, 116, 36, 255])),
            (TileId::StargatePortal, "SGCraft:stargatePortal", make_noisy_tile([56, 168, 255, 190], 26, 9)),
            (TileId::Water, "minecraft:water", make_noisy_tile([44, 114, 212, 175], 14, 11)),
            (TileId::WoodLog, "minecraft:log", make_striped_tile([110, 82, 52, 255], [86, 62, 38, 255])),
            (TileId::Leaves, "minecraft:leaves", make_noisy_tile([64, 128, 52, 255], 24, 13)),
            (TileId::OreGold, "gregtech:gt.blockores", make_ore_tile([126, 128, 132, 255], [244, 202, 64, 255])),
            (TileId::Brick, "minecraft:brick_block", make_grid_tile([154, 82, 68, 255], [194, 186, 176, 255])),
            (TileId::Unknown, "gtnh:unknown", make_bordered_tile([150, 156, 166, 255], [108, 114, 124, 255])),
        ];

        for (id, name, img) in builtins {
            debug_assert_eq!(raw_tiles.len(), id as usize);
            raw_tiles.push(img);
            name_to_tile.insert(name.to_string(), id as u16);
        }

        // 2. Optionally ingest real 16x16 block textures from GTNH 2.9.0 mods/*.jar
        if let Some(dir) = mods_dir {
            if dir.is_dir() {
                ingest_mod_jar_textures(dir, &mut raw_tiles, &mut name_to_tile, 512);
            } else {
                warn!("Mods directory {:?} not found; using built-in GTNH palette", dir);
            }
        }

        // 3. Pack into a power-of-two grid with 4x nearest-neighbor upscaling (16 -> 64 px)
        let scale: u32 = 4;
        let tile_px: u32 = 16 * scale;
        let count = raw_tiles.len() as u32;
        let tiles_per_row = (count as f32).sqrt().ceil().max(4.0) as u32;
        let rows = count.div_ceil(tiles_per_row);
        let width = tiles_per_row * tile_px;
        let height = rows * tile_px;

        let mut atlas: RgbaImage = ImageBuffer::from_pixel(width, height, Rgba([0, 0, 0, 255]));
        for (idx, tile) in raw_tiles.iter().enumerate() {
            let tx = (idx as u32) % tiles_per_row;
            let ty = (idx as u32) / tiles_per_row;
            let ox = tx * tile_px;
            let oy = ty * tile_px;
            for y in 0..16u32 {
                for x in 0..16u32 {
                    let px = *tile.get_pixel(x, y);
                    for sy in 0..scale {
                        for sx in 0..scale {
                            atlas.put_pixel(ox + x * scale + sx, oy + y * scale + sy, px);
                        }
                    }
                }
            }
        }

        let mut png_bytes = Vec::new();
        atlas.write_to(&mut Cursor::new(&mut png_bytes), image::ImageFormat::Png)?;
        info!(
            "Baked crisp 4x nearest-neighbor atlas: {}x{} ({} tiles, {:.1} KB PNG)",
            width,
            height,
            raw_tiles.len(),
            png_bytes.len() as f64 / 1024.0
        );

        Ok(Self {
            width,
            height,
            tile_px: tile_px as u16,
            tiles_per_row: tiles_per_row as u16,
            png_bytes,
            name_to_tile,
        })
    }

    /// Returns `(u0, v0, u1, v1)` inset slightly by 1 texel to prevent atlas bleeding.
    pub fn tile_uv(&self, tile_index: u16) -> (f32, f32, f32, f32) {
        let tpr = self.tiles_per_row as u32;
        let tx = (tile_index as u32) % tpr;
        let ty = (tile_index as u32) / tpr;
        let tp = self.tile_px as f32;
        let w = self.width as f32;
        let h = self.height as f32;
        let pad = 1.5;
        let u0 = (tx as f32 * tp + pad) / w;
        let u1 = ((tx + 1) as f32 * tp - pad) / w;
        // RealityKit texture coordinates have V=0 at bottom, PNG row 0 at top -> flip V
        let v_top = 1.0 - (ty as f32 * tp + pad) / h;
        let v_bot = 1.0 - ((ty + 1) as f32 * tp - pad) / h;
        (u0, v_bot, u1, v_top)
    }

    pub fn resolve_registry_name(&self, reg_name: &str) -> u16 {
        if let Some(&id) = self.name_to_tile.get(reg_name) {
            return id;
        }
        let lower = reg_name.to_ascii_lowercase();
        if lower.contains("grass") {
            TileId::GrassTop as u16
        } else if lower.contains("dirt") || lower.contains("podzol") {
            TileId::Dirt as u16
        } else if lower.contains("water") {
            TileId::Water as u16
        } else if lower.contains("glass") {
            TileId::CleanroomGlass as u16
        } else if lower.contains("coil") {
            TileId::KanthalCoil as u16
        } else if lower.contains("casing") {
            TileId::EbfCasing as u16
        } else if lower.contains("cable") && lower.contains("appliedenergistics") {
            TileId::Ae2DenseCable as u16
        } else if lower.contains("controller") && lower.contains("appliedenergistics") {
            TileId::Ae2Controller as u16
        } else if lower.contains("pipe") || lower.contains("conduit") {
            TileId::GtSteelPipe as u16
        } else if lower.contains("wire") || lower.contains("cable") {
            TileId::EuCable as u16
        } else if lower.contains("gt.blockmachines") || lower.contains("gregtech") {
            TileId::MachineHull as u16
        } else if lower.contains("ore") {
            TileId::OreGold as u16
        } else if lower.contains("log") || lower.contains("wood") || lower.contains("plank") {
            TileId::WoodLog as u16
        } else if lower.contains("leaves") {
            TileId::Leaves as u16
        } else if lower.contains("brick") {
            TileId::Brick as u16
        } else if lower.contains("lab") || lower.contains("concrete") || lower.contains("quartz") {
            TileId::LabFloor as u16
        } else if lower.contains("stargate") {
            TileId::StargateRing as u16
        } else if lower.contains("stone") || lower.contains("cobble") || lower.contains("granite") {
            TileId::Stone as u16
        } else {
            TileId::Unknown as u16
        }
    }
}

fn ingest_mod_jar_textures(
    mods_dir: &Path,
    raw_tiles: &mut Vec<RgbaImage>,
    name_to_tile: &mut HashMap<String, u16>,
    max_extra: usize,
) {
    let mut added = 0usize;
    let Ok(entries) = std::fs::read_dir(mods_dir) else {
        return;
    };
    for entry in entries.flatten() {
        if added >= max_extra {
            break;
        }
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("jar") {
            continue;
        }
        let Ok(file) = File::open(&path) else { continue };
        let Ok(mut archive) = ZipArchive::new(file) else { continue };
        for i in 0..archive.len() {
            if added >= max_extra {
                break;
            }
            let Ok(mut zf) = archive.by_index(i) else { continue };
            let name = zf.name().to_string();
            if !name.starts_with("assets/") || !name.contains("/textures/blocks/") || !name.ends_with(".png") {
                continue;
            }
            let mut buf = Vec::new();
            if zf.read_to_end(&mut buf).is_err() {
                continue;
            }
            let Ok(dyn_img) = image::load_from_memory(&buf) else { continue };
            let rgba = dyn_img.to_rgba8();
            if rgba.width() != 16 || rgba.height() < 16 {
                continue;
            }
            // Crop first 16x16 frame (handles animated vertical strip textures cleanly)
            let cropped = image::imageops::crop_imm(&rgba, 0, 0, 16, 16).to_image();
            // Extract `modid:blockname` key
            let parts: Vec<&str> = name.split('/').collect();
            if parts.len() >= 5 {
                let modid = parts[1];
                let stem = parts.last().unwrap().trim_end_matches(".png");
                let key = format!("{modid}:{stem}");
                if !name_to_tile.contains_key(&key) {
                    let idx = raw_tiles.len() as u16;
                    raw_tiles.push(cropped);
                    name_to_tile.insert(key, idx);
                    added += 1;
                }
            }
        }
    }
    if added > 0 {
        info!("Ingested {} modded 16x16 block textures from {:?}", added, mods_dir);
    }
}

fn hash_px(x: u32, y: u32, seed: u32) -> i32 {
    let mut n = x.wrapping_mul(374761393)
        ^ y.wrapping_mul(668265263)
        ^ seed.wrapping_mul(2147483647);
    n = (n ^ (n >> 13)).wrapping_mul(1274126177);
    ((n ^ (n >> 16)) & 0xFF) as i32 - 128
}

fn clamp_u8(v: i32) -> u8 {
    v.clamp(0, 255) as u8
}

fn make_noisy_tile(base: [u8; 4], amp: i32, seed: u32) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        let d = (hash_px(x, y, seed) * amp) / 128;
        Rgba([
            clamp_u8(base[0] as i32 + d),
            clamp_u8(base[1] as i32 + d),
            clamp_u8(base[2] as i32 + d),
            base[3],
        ])
    })
}

fn make_grass_side() -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        let edge = 3 + ((hash_px(x, 0, 7).abs() as u32) % 3);
        let base = if y < edge { [92, 158, 72, 255] } else { [134, 96, 67, 255] };
        let d = (hash_px(x, y, 4) * 14) / 128;
        Rgba([
            clamp_u8(base[0] as i32 + d),
            clamp_u8(base[1] as i32 + d),
            clamp_u8(base[2] as i32 + d),
            255,
        ])
    })
}

fn make_bordered_tile(fill: [u8; 4], border: [u8; 4]) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        let is_border = x == 0 || y == 0 || x == 15 || y == 15;
        let is_rivet = (x == 2 || x == 13) && (y == 2 || y == 13);
        if is_border || is_rivet {
            Rgba(border)
        } else {
            let d = (hash_px(x, y, 17) * 6) / 128;
            Rgba([
                clamp_u8(fill[0] as i32 + d),
                clamp_u8(fill[1] as i32 + d),
                clamp_u8(fill[2] as i32 + d),
                fill[3],
            ])
        }
    })
}

fn make_coil_tile(bright: [u8; 4], dark: [u8; 4]) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        if (y % 4) == 0 || (y % 4) == 1 {
            let d = if (x % 4) == 0 { -18 } else { 8 };
            Rgba([
                clamp_u8(bright[0] as i32 + d),
                clamp_u8(bright[1] as i32 + d),
                clamp_u8(bright[2] as i32 + d),
                255,
            ])
        } else {
            Rgba(dark)
        }
    })
}

fn make_machine_front(glow: [u8; 4]) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        if x == 0 || y == 0 || x == 15 || y == 15 {
            Rgba([72, 82, 96, 255])
        } else if (4..=11).contains(&x) && (5..=10).contains(&y) {
            Rgba(glow)
        } else {
            Rgba([164, 176, 192, 255])
        }
    })
}

fn make_striped_tile(a: [u8; 4], b: [u8; 4]) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        if ((x + y) / 3) % 2 == 0 { Rgba(a) } else { Rgba(b) }
    })
}

fn make_ae2_controller() -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        if x == 0 || y == 0 || x == 15 || y == 15 {
            Rgba([34, 32, 46, 255])
        } else if x == 7 || x == 8 || y == 7 || y == 8 {
            Rgba([144, 96, 255, 255])
        } else if (x == 4 || x == 11) && (y == 4 || y == 11) {
            Rgba([72, 232, 255, 255])
        } else {
            Rgba([54, 50, 72, 255])
        }
    })
}

fn make_glass_tile(tint: [u8; 4]) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        if x == 0 || y == 0 || x == 15 || y == 15 {
            Rgba([210, 236, 248, 220])
        } else if (x == 3 && y == 4) || (x == 4 && y == 3) {
            Rgba([255, 255, 255, 200])
        } else {
            Rgba(tint)
        }
    })
}

fn make_grid_tile(fill: [u8; 4], line: [u8; 4]) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        if x % 4 == 0 || y % 4 == 0 { Rgba(line) } else { Rgba(fill) }
    })
}

fn make_ore_tile(stone: [u8; 4], ore: [u8; 4]) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        let speck = hash_px(x, y, 99) > 78;
        if speck { Rgba(ore) } else { Rgba(stone) }
    })
}
