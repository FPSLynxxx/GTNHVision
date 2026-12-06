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
    Cobblestone = 24,
    Planks = 25,
    Sand = 26,
    Sandstone = 27,
    Gravel = 28,
    Bedrock = 29,
    Clay = 30,
    Obsidian = 31,
    Snow = 32,
    Ice = 33,
    Chest = 34,
    Torch = 35,
    GraniteRed = 36,
    GraniteBlack = 37,
    Marble = 38,
    Basalt = 39,
}

pub struct TextureAtlas {
    pub width: u32,
    pub height: u32,
    pub tile_px: u16,
    pub tiles_per_row: u16,
    pub png_bytes: Vec<u8>,
    pub tile_names: Vec<String>,
    pub name_to_tile: HashMap<String, u16>,
    /// Lowercase `(modid -> Vec<(normalized_path_stem, tile_idx)>)` for fuzzy modded matching
    mod_textures: HashMap<String, Vec<(String, u16)>>,
    /// Global `normalized_stem -> tile_idx` fallback across all mods
    stem_to_tile: HashMap<String, u16>,
}

impl TextureAtlas {
    /// Builds a crisp nearest-neighbor upscaled PNG atlas so RealityKit renders
    /// razor-sharp Minecraft pixel art without linear blur.
    pub fn build(mods_dir: Option<&Path>, vanilla_jar: Option<&Path>) -> Result<Self> {
        let mut raw_tiles: Vec<RgbaImage> = Vec::new();
        let mut tile_names: Vec<String> = Vec::new();
        let mut name_to_tile: HashMap<String, u16> = HashMap::new();
        let mut mod_textures: HashMap<String, Vec<(String, u16)>> = HashMap::new();
        let mut stem_to_tile: HashMap<String, u16> = HashMap::new();

        // 1. Seed deterministic 16x16 procedural GTNH + vanilla tiles (indices 0..=39)
        let builtins: [(TileId, &str, RgbaImage); 40] = [
            (TileId::Stone, "minecraft:stone", make_noisy_tile([126, 128, 132, 255], 16, 1)),
            (TileId::GrassTop, "minecraft:grass_top", make_noisy_tile([92, 158, 72, 255], 18, 2)),
            (TileId::GrassSide, "minecraft:grass_side", make_grass_side()),
            (TileId::Dirt, "minecraft:dirt", make_noisy_tile([134, 96, 67, 255], 18, 3)),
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
            (TileId::Unknown, "gtnh:unknown", make_noisy_tile([146, 142, 136, 255], 14, 23)),
            (TileId::Cobblestone, "minecraft:cobblestone", make_cobble_tile([124, 124, 124, 255], [84, 84, 84, 255])),
            (TileId::Planks, "minecraft:planks", make_planks_tile([168, 134, 84, 255], [128, 98, 58, 255])),
            (TileId::Sand, "minecraft:sand", make_noisy_tile([218, 206, 158, 255], 14, 26)),
            (TileId::Sandstone, "minecraft:sandstone", make_planks_tile([214, 200, 152, 255], [186, 170, 122, 255])),
            (TileId::Gravel, "minecraft:gravel", make_noisy_tile([132, 128, 126, 255], 28, 28)),
            (TileId::Bedrock, "minecraft:bedrock", make_noisy_tile([58, 58, 62, 255], 28, 29)),
            (TileId::Clay, "minecraft:clay", make_noisy_tile([158, 164, 178, 255], 10, 30)),
            (TileId::Obsidian, "minecraft:obsidian", make_noisy_tile([34, 24, 52, 255], 16, 31)),
            (TileId::Snow, "minecraft:snow", make_noisy_tile([240, 246, 250, 255], 8, 32)),
            (TileId::Ice, "minecraft:ice", make_glass_tile([152, 198, 248, 190])),
            (TileId::Chest, "minecraft:chest", make_bordered_tile([164, 114, 52, 255], [96, 64, 28, 255])),
            (TileId::Torch, "minecraft:torch", make_machine_front([255, 220, 96, 255])),
            (TileId::GraniteRed, "gregtech:gt.blockgranites.red", make_noisy_tile([138, 76, 68, 255], 18, 36)),
            (TileId::GraniteBlack, "gregtech:gt.blockgranites.black", make_noisy_tile([44, 44, 50, 255], 14, 37)),
            (TileId::Marble, "chisel:marble", make_noisy_tile([228, 228, 224, 255], 12, 38)),
            (TileId::Basalt, "chisel:basalt", make_noisy_tile([54, 56, 62, 255], 12, 39)),
        ];

        for (id, name, img) in builtins {
            debug_assert_eq!(raw_tiles.len(), id as usize);
            raw_tiles.push(img);
            tile_names.push(name.to_string());
            name_to_tile.insert(name.to_ascii_lowercase(), id as u16);
        }

        // 1b. Replace procedural vanilla tiles with REAL Minecraft 1.7.10 textures from client jar if available!
        if let Some(jar_path) = vanilla_jar {
            if jar_path.is_file() {
                ingest_vanilla_jar_textures(jar_path, &mut raw_tiles, &mut tile_names, &mut name_to_tile);
            } else {
                warn!("Vanilla jar {:?} not found; using procedural vanilla fallbacks", jar_path);
            }
        }

        // 2. Ingest real 16x16 block textures from GTNH 2.9.0 mods/*.jar (up to 2400 tiles)
        if let Some(dir) = mods_dir {
            if dir.is_dir() {
                ingest_mod_jar_textures(
                    dir,
                    &mut raw_tiles,
                    &mut tile_names,
                    &mut name_to_tile,
                    &mut mod_textures,
                    &mut stem_to_tile,
                    2400,
                );
            } else {
                warn!("Mods directory {:?} not found; using built-in GTNH palette", dir);
            }
        }

        // 3. Pack into a crisp nearest-neighbor atlas (3x upscale = 48px if >1024 tiles so total stays <= 4096px)
        let count = raw_tiles.len() as u32;
        let scale: u32 = if count > 1600 { 3 } else { 4 };
        let tile_px: u32 = 16 * scale;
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
            "Baked crisp {}x nearest-neighbor atlas: {}x{} ({} tiles, {:.1} KB PNG)",
            scale,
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
            tile_names,
            name_to_tile,
            mod_textures,
            stem_to_tile,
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
        let pad = 1.25;
        let u0 = (tx as f32 * tp + pad) / w;
        let u1 = ((tx + 1) as f32 * tp - pad) / w;
        // RealityKit texture coordinates have V=0 at bottom, PNG row 0 at top -> flip V
        let v_top = 1.0 - (ty as f32 * tp + pad) / h;
        let v_bot = 1.0 - ((ty + 1) as f32 * tp - pad) / h;
        (u0, v_bot, u1, v_top)
    }

    pub fn resolve_registry_name(&self, reg_name: &str) -> (u16, bool) {
        let lower = reg_name.to_ascii_lowercase();
        if let Some(&id) = self.name_to_tile.get(&lower) {
            return (id, true);
        }

        // Split `modid:blockname` and normalize blockname (strip `tile.`, `block.`, punctuation)
        let (modid, raw_block) = lower.split_once(':').unwrap_or(("minecraft", &lower));
        let norm_block = normalize_token(raw_block);

        // 1. Exact normalized match within the SAME modid only (prevents random cross-mod texture hijacking)
        if let Some(list) = self.mod_textures.get(modid) {
            for (stem, idx) in list {
                if stem == &norm_block {
                    return (*idx, true);
                }
            }
        }

        // 2. Exact stem match only for well-known vanilla/shared block names (>= 6 chars)
        if norm_block.len() >= 6 {
            if let Some(&idx) = self.stem_to_tile.get(&norm_block) {
                return (idx, true);
            }
        }

        // 3. Rich vanilla + GTNH keyword palette fallback
        let fallback = if lower.contains("grass") {
            TileId::GrassTop as u16
        } else if lower.contains("dirt") || lower.contains("podzol") || lower.contains("mud") || lower.contains("soil") {
            TileId::Dirt as u16
        } else if lower.contains("cobble") {
            TileId::Cobblestone as u16
        } else if lower.contains("sandstone") {
            TileId::Sandstone as u16
        } else if lower.contains("sand") {
            TileId::Sand as u16
        } else if lower.contains("gravel") {
            TileId::Gravel as u16
        } else if lower.contains("bedrock") {
            TileId::Bedrock as u16
        } else if lower.contains("clay") {
            TileId::Clay as u16
        } else if lower.contains("obsidian") {
            TileId::Obsidian as u16
        } else if lower.contains("snow") {
            TileId::Snow as u16
        } else if lower.contains("ice") {
            TileId::Ice as u16
        } else if lower.contains("water") {
            TileId::Water as u16
        } else if lower.contains("glass") || lower.contains("pane") {
            TileId::CleanroomGlass as u16
        } else if lower.contains("plank") || lower.contains("slab") || lower.contains("stair") || lower.contains("fence") || lower.contains("door") {
            TileId::Planks as u16
        } else if lower.contains("log") || lower.contains("wood") || lower.contains("bark") {
            TileId::WoodLog as u16
        } else if lower.contains("leaves") || lower.contains("leaf") || lower.contains("foliage") || lower.contains("sapling") {
            TileId::Leaves as u16
        } else if lower.contains("chest") || lower.contains("barrel") || lower.contains("drawer") || lower.contains("crate") {
            TileId::Chest as u16
        } else if lower.contains("torch") || lower.contains("lamp") || lower.contains("glow") || lower.contains("lantern") {
            TileId::Torch as u16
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
        } else if lower.contains("gt.blockmachines") || lower.contains("gregtech") && lower.contains("machine") {
            TileId::MachineHull as u16
        } else if lower.contains("granite") && lower.contains("black") {
            TileId::GraniteBlack as u16
        } else if lower.contains("granite") {
            TileId::GraniteRed as u16
        } else if lower.contains("marble") || lower.contains("quartz") || lower.contains("limestone") {
            TileId::Marble as u16
        } else if lower.contains("basalt") || lower.contains("abyssal") || lower.contains("slate") {
            TileId::Basalt as u16
        } else if lower.contains("ore") {
            TileId::OreGold as u16
        } else if lower.contains("brick") || lower.contains("seared") || lower.contains("coke") {
            TileId::Brick as u16
        } else if lower.contains("lab") || lower.contains("concrete") || lower.contains("factory") || lower.contains("iron") || lower.contains("steel") {
            TileId::LabFloor as u16
        } else if lower.contains("stargate") {
            TileId::StargateRing as u16
        } else if lower.contains("deepslate") || lower.contains("tuff") {
            TileId::Basalt as u16
        } else if lower.contains("calcite") {
            TileId::Marble as u16
        } else if lower.contains("lava") {
            TileId::StargateChevron as u16
        } else if lower.contains("netherrack") {
            TileId::GraniteRed as u16
        } else if lower.contains("amethyst") {
            TileId::Ae2Controller as u16
        } else if lower.contains("stone") || lower.contains("rock") || lower.contains("mineral") {
            TileId::Stone as u16
        } else {
            return (TileId::Unknown as u16, false);
        };
        (fallback, true)
    }
}

fn normalize_token(s: &str) -> String {
    let trimmed = s
        .trim_start_matches("tile.")
        .trim_start_matches("block.")
        .trim_start_matches("gt.")
        .trim_end_matches("_block")
        .trim_end_matches("block");
    trimmed
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .collect::<String>()
        .to_ascii_lowercase()
}

fn ingest_vanilla_jar_textures(
    jar_path: &Path,
    raw_tiles: &mut Vec<RgbaImage>,
    tile_names: &mut Vec<String>,
    name_to_tile: &mut HashMap<String, u16>,
) {
    let Ok(file) = File::open(jar_path) else { return };
    let Ok(mut archive) = ZipArchive::new(file) else { return };

    // Map real Minecraft 1.7.10 vanilla block PNGs directly over our built-in TileIds + extra vanilla names
    let overrides: [(&str, TileId, Option<[f32; 3]>); 24] = [
        ("stone", TileId::Stone, None),
        ("grass_top", TileId::GrassTop, Some([0.48, 0.78, 0.34])), // biome grass green tint
        ("grass_side", TileId::GrassSide, None),
        ("dirt", TileId::Dirt, None),
        ("cobblestone", TileId::Cobblestone, None),
        ("planks_oak", TileId::Planks, None),
        ("log_oak", TileId::WoodLog, None),
        ("leaves_oak", TileId::Leaves, Some([0.38, 0.72, 0.28])), // biome foliage green tint
        ("sand", TileId::Sand, None),
        ("sandstone_normal", TileId::Sandstone, None),
        ("gravel", TileId::Gravel, None),
        ("bedrock", TileId::Bedrock, None),
        ("clay", TileId::Clay, None),
        ("obsidian", TileId::Obsidian, None),
        ("snow", TileId::Snow, None),
        ("ice", TileId::Ice, None),
        ("water_still", TileId::Water, Some([0.28, 0.52, 0.96])),
        ("glass", TileId::CleanroomGlass, None),
        ("brick", TileId::Brick, None),
        ("torch_on", TileId::Torch, None),
        ("gold_ore", TileId::OreGold, None),
        ("netherrack", TileId::GraniteRed, None),
        ("lava_still", TileId::StargateChevron, None),
        ("quartz_block_side", TileId::Marble, None),
    ];

    let mut replaced = 0usize;
    let mut added = 0usize;

    for i in 0..archive.len() {
        let Ok(mut zf) = archive.by_index(i) else { continue };
        let name = zf.name().to_string();
        if !name.starts_with("assets/minecraft/textures/blocks/") || !name.ends_with(".png") {
            continue;
        }
        let stem = name
            .trim_start_matches("assets/minecraft/textures/blocks/")
            .trim_end_matches(".png")
            .to_ascii_lowercase();
        if stem.contains('/') {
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
        let mut tile = image::imageops::crop_imm(&rgba, 0, 0, 16, 16).to_image();

        if let Some((_, tid, tint)) = overrides.iter().find(|(s, _, _)| *s == stem) {
            if let Some([tr, tg, tb]) = tint {
                for px in tile.pixels_mut() {
                    px[0] = ((px[0] as f32) * tr).clamp(0.0, 255.0) as u8;
                    px[1] = ((px[1] as f32) * tg).clamp(0.0, 255.0) as u8;
                    px[2] = ((px[2] as f32) * tb).clamp(0.0, 255.0) as u8;
                }
            }
            raw_tiles[*tid as usize] = tile;
            replaced += 1;
        } else {
            let key = format!("minecraft:{stem}");
            if !name_to_tile.contains_key(&key) {
                let idx = raw_tiles.len() as u16;
                raw_tiles.push(tile);
                tile_names.push(key.clone());
                name_to_tile.insert(key, idx);
                added += 1;
            }
        }
    }
    info!(
        "Loaded REAL Minecraft 1.7.10 vanilla textures from {:?} ({} core replaced, {} extra added)",
        jar_path, replaced, added
    );
}

fn ingest_mod_jar_textures(
    mods_dir: &Path,
    raw_tiles: &mut Vec<RgbaImage>,
    tile_names: &mut Vec<String>,
    name_to_tile: &mut HashMap<String, u16>,
    mod_textures: &mut HashMap<String, Vec<(String, u16)>>,
    stem_to_tile: &mut HashMap<String, u16>,
    max_extra: usize,
) {
    let mut added = 0usize;
    let Ok(entries) = std::fs::read_dir(mods_dir) else {
        return;
    };
    let mut jars: Vec<_> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("jar"))
        .collect();
    // Prioritize GregTech, Chisel, AE2, Railcraft, TConstruct, BiomesOPlenty, Thaumcraft first
    jars.sort_by_key(|p| {
        let n = p.file_name().and_then(|s| s.to_str()).unwrap_or("").to_ascii_lowercase();
        let prio = if n.contains("gregtech") || n.contains("chisel") || n.contains("appliedenergistics")
            || n.contains("railcraft") || n.contains("tconstruct") || n.contains("biomesoplenty")
            || n.contains("thaumcraft") || n.contains("forestry") || n.contains("enderio")
        {
            0
        } else {
            1
        };
        (prio, n)
    });

    for path in jars {
        if added >= max_extra {
            break;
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
            let cropped = image::imageops::crop_imm(&rgba, 0, 0, 16, 16).to_image();
            let parts: Vec<&str> = name.split('/').collect();
            if parts.len() >= 5 {
                let modid = parts[1].to_ascii_lowercase();
                let stem_raw = parts.last().unwrap().trim_end_matches(".png").to_ascii_lowercase();
                let key = format!("{modid}:{stem_raw}");
                if !name_to_tile.contains_key(&key) {
                    let idx = raw_tiles.len() as u16;
                    raw_tiles.push(cropped);
                    tile_names.push(name.clone());
                    name_to_tile.insert(key, idx);
                    let norm = normalize_token(&stem_raw);
                    if norm.len() >= 3 {
                        mod_textures.entry(modid.clone()).or_default().push((norm.clone(), idx));
                        stem_to_tile.entry(norm).or_insert(idx);
                    }
                    // Also index parent subfolder name (e.g. `assets/chisel/textures/blocks/cobblestone/variant.png` -> `chisel:cobblestone`)
                    if parts.len() >= 6 {
                        let folder = normalize_token(parts[parts.len() - 2]);
                        if folder.len() >= 3 {
                            let folder_key = format!("{modid}:{folder}");
                            name_to_tile.entry(folder_key).or_insert(idx);
                            let entry = mod_textures.entry(modid).or_default();
                            if !entry.iter().any(|(k, _)| k == &folder) {
                                entry.push((folder, idx));
                            }
                        }
                    }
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

fn make_cobble_tile(light: [u8; 4], dark: [u8; 4]) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        let seam = (y % 4 == 0) || ((x + (y / 4) * 3) % 5 == 0);
        let base = if seam { dark } else { light };
        let d = (hash_px(x, y, 24) * 18) / 128;
        Rgba([
            clamp_u8(base[0] as i32 + d),
            clamp_u8(base[1] as i32 + d),
            clamp_u8(base[2] as i32 + d),
            255,
        ])
    })
}

fn make_planks_tile(wood: [u8; 4], seam: [u8; 4]) -> RgbaImage {
    ImageBuffer::from_fn(16, 16, |x, y| {
        let is_line = (y % 4 == 0) || (x == 0 && (y / 4) % 2 == 0) || (x == 8 && (y / 4) % 2 == 1);
        let base = if is_line { seam } else { wood };
        let d = (hash_px(x, y / 2, 25) * 10) / 128;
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_builtin_atlas_png_with_valid_grid_and_non_overlapping_uvs() {
        let atlas = TextureAtlas::build(None, None).expect("builtin atlas build");
        assert_eq!(atlas.tile_names.len(), 40);
        assert_eq!(atlas.tile_px, 64); // 16 * 4x upscale when <= 1600 tiles
        assert_eq!(atlas.width, atlas.tiles_per_row as u32 * atlas.tile_px as u32);
        assert!(atlas.height >= atlas.tile_px as u32);
        assert!(atlas.png_bytes.starts_with(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]));

        let mut prev_uvs = Vec::new();
        for idx in 0..40u16 {
            let (u0, v0, u1, v1) = atlas.tile_uv(idx);
            assert!(u0 >= 0.0 && u0 < u1 && u1 <= 1.0, "invalid U for tile {}", idx);
            assert!(v0 >= 0.0 && v0 < v1 && v1 <= 1.0, "invalid V for tile {}", idx);
            for &(pu0, pv0, pu1, pv1) in &prev_uvs {
                let disjoint = u1 <= pu0 || u0 >= pu1 || v1 <= pv0 || v0 >= pv1;
                assert!(disjoint, "UV overlap detected for tile {}", idx);
            }
            prev_uvs.push((u0, v0, u1, v1));
        }
    }

    #[test]
    fn resolves_exact_keyword_fallbacks_and_unknown_registry_names() {
        let atlas = TextureAtlas::build(None, None).unwrap();

        // Exact built-in matches (case-insensitive)
        assert_eq!(atlas.resolve_registry_name("MINECRAFT:STONE"), (TileId::Stone as u16, true));
        assert_eq!(atlas.resolve_registry_name("gregtech:gt.blockcasings.11"), (TileId::EbfCasing as u16, true));

        // Keyword palette fallbacks
        assert_eq!(atlas.resolve_registry_name("mod:super_kanthal_coil"), (TileId::KanthalCoil as u16, true));
        assert_eq!(atlas.resolve_registry_name("appliedenergistics2:dense_cable"), (TileId::Ae2DenseCable as u16, true));
        assert_eq!(atlas.resolve_registry_name("gregtech:gt.black_granite"), (TileId::GraniteBlack as u16, true));
        assert_eq!(atlas.resolve_registry_name("gregtech:gt.red_granite"), (TileId::GraniteRed as u16, true));
        assert_eq!(atlas.resolve_registry_name("chisel:limestone_pillar"), (TileId::Marble as u16, true));
        assert_eq!(atlas.resolve_registry_name("mod:mystery_liquid_water"), (TileId::Water as u16, true));
        assert_eq!(atlas.resolve_registry_name("mod:ender_pipe_mk2"), (TileId::GtSteelPipe as u16, true));

        // Completely unknown registry name falls back cleanly with matched=false
        assert_eq!(atlas.resolve_registry_name("xyzmod:flibbertigibbet"), (TileId::Unknown as u16, false));
    }

    #[test]
    fn normalize_token_strips_prefixes_suffixes_and_punctuation() {
        assert_eq!(normalize_token("tile.iron_block"), "iron");
        assert_eq!(normalize_token("block.lab-floor_block"), "labfloor");
        assert_eq!(normalize_token("gt.Machine_Hull"), "machinehull");
    }
}
