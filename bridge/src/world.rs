use crate::atlas::{TextureAtlas, TileId};
use crate::mesher::{BlockCell, BlockShape, SubchunkGrid};
use crate::protocol::RenderLayer;
use anyhow::{anyhow, Context, Result};
use flate2::read::{GzDecoder, ZlibDecoder};
use std::collections::HashMap;
use std::fs::File;
use std::io::{Cursor, Read, Seek, SeekFrom};
use std::path::Path;
use tracing::{info, warn};

pub struct LoadedWorld {
    pub name: String,
    pub mode: String,
    pub origin: [i32; 3],
    pub subchunks: Vec<SubchunkGrid>,
}

/// Generates a rich multi-chunk synthetic GTNH 2.9.0 base diorama for instant testing:
/// underground EU/Pipe/AE2 cable trenches, EBF with Kanthal coils, Cleanroom, AE2 Core, and Stargate.
pub fn build_demo_gtnh_base() -> LoadedWorld {
    let mut grids: HashMap<(i32, i32, i32), SubchunkGrid> = HashMap::new();

    let mut set_block = |wx: i32, wy: i32, wz: i32, cell: Option<BlockCell>| {
        if wy < 0 || wy >= 256 {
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
            .or_insert_with(|| SubchunkGrid::new(0, cx, cy, cz));
        grid.set(lx, ly, lz, cell);
    };

    // 1. Terrain & underground lab foundation (-16..31 in X/Z)
    for wz in -16..32i32 {
        for wx in -16..32i32 {
            let in_pad = (-10..=24).contains(&wx) && (-10..=24).contains(&wz);
            // Stone + occasional GT Gold Ore vein
            for wy in 0..=4 {
                let is_ore = wy == 2 && ((wx * 7 + wz * 13).abs() % 19 == 0);
                let tile = if is_ore { TileId::OreGold } else { TileId::Stone };
                set_block(wx, wy, wz, Some(BlockCell::cube(tile as u16, RenderLayer::Opaque)));
            }
            if in_pad {
                // Sub-floor utility space at y=5..6 (hollow trench for cables & pipes!)
                set_block(wx, 5, wz, None);
                set_block(wx, 6, wz, None);
                // Chisel lab floor at y=7
                set_block(wx, 7, wz, Some(BlockCell::cube(TileId::LabFloor as u16, RenderLayer::Opaque)));
            } else {
                // Surrounding rolling grass + small cooling pond
                let pond = (14..=28).contains(&wx) && (-15..=-11).contains(&wz);
                set_block(wx, 5, wz, Some(BlockCell::cube(TileId::Dirt as u16, RenderLayer::Opaque)));
                set_block(wx, 6, wz, Some(BlockCell::cube(TileId::Dirt as u16, RenderLayer::Opaque)));
                if pond {
                    set_block(wx, 7, wz, Some(BlockCell::cube(TileId::Water as u16, RenderLayer::Translucent)));
                } else {
                    set_block(wx, 7, wz, Some(BlockCell::grass()));
                }
            }
        }
    }

    // 2. Underground EU Power Bus, GT Steel Pipe Bus & AE2 Dense Cable Bus (y=5..6)
    let eu_cable = BlockCell::conduit(TileId::EuCable as u16, RenderLayer::EuPower);
    let gt_pipe = BlockCell::conduit(TileId::GtSteelPipe as u16, RenderLayer::GtPipe);
    let ae2_cable = BlockCell::conduit(TileId::Ae2DenseCable as u16, RenderLayer::Ae2Network);

    for wx in -8..=20 {
        set_block(wx, 5, 2, Some(eu_cable));
        set_block(wx, 5, 5, Some(gt_pipe));
        set_block(wx, 6, 8, Some(ae2_cable));
    }
    for wz in -6..=18 {
        set_block(4, 5, wz, Some(eu_cable));
        set_block(12, 5, wz, Some(gt_pipe));
        set_block(16, 6, wz, Some(ae2_cable));
    }
    // Risers up through the lab floor into machines
    for wy in 5..=8 {
        set_block(4, wy, 2, Some(eu_cable));
        set_block(12, wy, 5, Some(gt_pipe));
        set_block(16, wy, 8, Some(ae2_cable));
    }

    // 3. Electric Blast Furnace (EBF) at x=2..4, z=-2..0, y=8..11
    let ebf_casing = BlockCell::cube(TileId::EbfCasing as u16, RenderLayer::Opaque);
    let kanthal = BlockCell::cube(TileId::KanthalCoil as u16, RenderLayer::EuPower);
    let machine_active = BlockCell::cube(TileId::MachineFrontActive as u16, RenderLayer::EuPower);
    for dx in 0..3 {
        for dz in 0..3 {
            // Bottom & top Heat-Proof Casing layers
            set_block(2 + dx, 8, -2 + dz, Some(ebf_casing));
            set_block(2 + dx, 11, -2 + dz, Some(ebf_casing));
            // 2 hollow Kanthal Coil rings
            let edge = dx == 0 || dx == 2 || dz == 0 || dz == 2;
            if edge {
                set_block(2 + dx, 9, -2 + dz, Some(kanthal));
                set_block(2 + dx, 10, -2 + dz, Some(kanthal));
            }
        }
    }
    set_block(3, 8, 0, Some(machine_active));

    // 4. Cleanroom at x=9..15, z=2..8, y=8..13
    let filter = BlockCell::cube(TileId::CleanroomFilter as u16, RenderLayer::Opaque);
    let glass = BlockCell::cube(TileId::CleanroomGlass as u16, RenderLayer::Translucent);
    let hull = BlockCell::cube(TileId::MachineHull as u16, RenderLayer::EuPower);
    for wx in 9..=15 {
        for wz in 2..=8 {
            set_block(wx, 13, wz, Some(filter));
            let is_wall = wx == 9 || wx == 15 || wz == 2 || wz == 8;
            let is_corner = (wx == 9 || wx == 15) && (wz == 2 || wz == 8);
            for wy in 8..=12 {
                if is_corner {
                    set_block(wx, wy, wz, Some(ebf_casing));
                } else if is_wall {
                    set_block(wx, wy, wz, Some(glass));
                }
            }
        }
    }
    // Machines inside cleanroom
    for wx in 11..=13 {
        set_block(wx, 8, 5, Some(hull));
        set_block(wx, 9, 5, Some(machine_active));
    }

    // 5. AE2 ME Controller Core at x=16..18, z=12..14, y=8..10
    let ae2_ctrl = BlockCell::cube(TileId::Ae2Controller as u16, RenderLayer::Ae2Network);
    for dx in 0..3 {
        for dy in 0..3 {
            for dz in 0..3 {
                let on_frame = (dx != 1 && dy != 1) || (dx != 1 && dz != 1) || (dy != 1 && dz != 1);
                if on_frame {
                    set_block(16 + dx, 8 + dy, 12 + dz, Some(ae2_ctrl));
                }
            }
        }
    }
    // Connect AE2 cable from riser to ME controller
    for wz in 8..=12 {
        set_block(16, 8, wz, Some(ae2_cable));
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
                set_block(-5 + dx, 8 + dy, 15, Some(if is_chev { sg_chev } else { sg_ring }));
            } else {
                set_block(-5 + dx, 8 + dy, 15, Some(sg_portal));
            }
        }
    }

    let subchunks: Vec<SubchunkGrid> = grids.into_values().collect();
    info!("Generated demo GTNH 2.9.0 base diorama ({} active subchunks)", subchunks.len());

    LoadedWorld {
        name: "GTNH 2.9.0 Demo Base".to_string(),
        mode: "demo".to_string(),
        origin: [4, 8, 6],
        subchunks,
    }
}

/// Loads near-field chunks from a real GTNH 2.9.0 world directory (`level.dat` + `region/*.mca`),
/// supporting both standard 1.7.10 and `EndlessIDs` extended block ID arrays.
pub fn load_gtnh_world(
    world_dir: &Path,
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

    // 1. Parse level.dat FML block ID registry (best-effort)
    let id_to_name = read_level_dat_registry(&world_dir.join("level.dat")).unwrap_or_else(|e| {
        warn!("Could not parse level.dat registry ({}); using heuristic block mapping", e);
        HashMap::new()
    });
    info!("Loaded {} FML block ID mappings from level.dat", id_to_name.len());

    let center_cx = center_x.div_euclid(16);
    let center_cz = center_z.div_euclid(16);
    let region_dir = world_dir.join("region");

    let mut subchunks = Vec::new();
    let mut region_cache: HashMap<(i32, i32), Option<Vec<u8>>> = HashMap::new();
    let mut te_id_counts: HashMap<String, usize> = HashMap::new();
    let mut block_name_counts: HashMap<String, usize> = HashMap::new();

    for cz in (center_cz - radius_chunks)..=(center_cz + radius_chunks) {
        for cx in (center_cx - radius_chunks)..=(center_cx + radius_chunks) {
            let rx = cx.div_euclid(32);
            let rz = cz.div_euclid(32);
            let region_bytes = region_cache.entry((rx, rz)).or_insert_with(|| {
                let p = region_dir.join(format!("r.{rx}.{rz}.mca"));
                std::fs::read(&p).ok()
            });
            let Some(bytes) = region_bytes.as_ref() else {
                continue;
            };
            if let Ok(mut chunk_grids) = decode_mca_chunk(
                bytes,
                cx,
                cz,
                &id_to_name,
                atlas,
                &mut te_id_counts,
                &mut block_name_counts,
            ) {
                subchunks.append(&mut chunk_grids);
            }
        }
    }

    let mut top_blocks: Vec<_> = block_name_counts.into_iter().collect();
    top_blocks.sort_by(|a, b| b.1.cmp(&a.1));
    info!("Top 20 block registry names in base (with resolved atlas tile):");
    for (name, cnt) in top_blocks.into_iter().take(20) {
        let (tile_idx, matched) = atlas.resolve_registry_name(&name);
        let tile_label = atlas.tile_names.get(tile_idx as usize).map(String::as_str).unwrap_or("?");
        info!("  {:>7}  {:36} -> [{}] {} (matched={})", cnt, name, tile_idx, tile_label, matched);
    }
    let mut top_tes: Vec<_> = te_id_counts.into_iter().collect();
    top_tes.sort_by(|a, b| b.1.cmp(&a.1));
    info!("Top 20 TileEntity IDs in base:");
    for (name, cnt) in top_tes.into_iter().take(20) {
        info!("  {:>7}  {}", cnt, name);
    }

    info!(
        "Loaded {} non-empty subchunks around ({}, {}) radius {} from {:?}",
        subchunks.len(),
        center_x,
        center_z,
        radius_chunks,
        world_dir
    );

    Ok(LoadedWorld {
        name: world_name,
        mode: "save".to_string(),
        origin: [center_x, center_y, center_z],
        subchunks,
    })
}

#[derive(Debug, Clone)]
struct TileEntityInfo {
    id: String,
    mid: Option<i32>,
    connections: u8,
    facing: u8,
    active: bool,
}

fn classify_block(
    block_id: u32,
    meta: u8,
    id_to_name: &HashMap<u32, String>,
    atlas: &TextureAtlas,
    te_info: Option<&TileEntityInfo>,
) -> Option<BlockCell> {
    if block_id == 0 {
        return None;
    }
    let reg_name = id_to_name
        .get(&block_id)
        .map(String::as_str)
        .unwrap_or(match block_id {
            1 => "minecraft:stone",
            2 => "minecraft:grass",
            3 => "minecraft:dirt",
            8 | 9 => "minecraft:water",
            10 | 11 => "minecraft:lava",
            17 => "minecraft:log",
            18 => "minecraft:leaves",
            20 | 95 | 102 => "minecraft:glass",
            50 => "minecraft:torch",
            _ => "gtnh:unknown",
        });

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
            let is_eu_cable = (1200..=2999).contains(&mid)
                || (11400..=11999).contains(&mid)
                || (15300..=15499).contains(&mid);
            if is_eu_cable {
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
            return Some(BlockCell::machine(TileId::MachineHull as u16, te.facing, front_tile));
        }

        if te_lower.contains("conduitbundle") {
            return Some(BlockCell::conduit(TileId::GtSteelPipe as u16, RenderLayer::GtPipe));
        }

        if te_lower.contains("tilecablebus") || te_lower.contains("cablebus") {
            return Some(BlockCell::conduit(TileId::Ae2DenseCable as u16, RenderLayer::Ae2Network));
        }

        if te_lower.contains("cropsticks") {
            return Some(BlockCell::shaped(TileId::WoodLog as u16, RenderLayer::Opaque, BlockShape::Cross));
        }

        if te_lower == "chest" || te_lower == "hopper" || te_lower.contains("barrel") || te_lower.contains("drawer") {
            return Some(BlockCell::shaped(tile, RenderLayer::Opaque, BlockShape::InsetBox));
        }
    }

    // 2. Strict modid-based infrastructure classification
    if matches!(
        modid,
        "appliedenergistics2" | "ae2fc" | "ae2stuff" | "extracells" | "thaumicenergistics"
    ) {
        if block_part.contains("cable") {
            return Some(BlockCell::conduit(TileId::Ae2DenseCable as u16, RenderLayer::Ae2Network));
        }
        let ae_tile = if block_part.contains("controller") {
            TileId::Ae2Controller as u16
        } else {
            tile
        };
        return Some(BlockCell::cube(ae_tile, RenderLayer::Ae2Network));
    }

    if modid == "gregtech" && block_part.contains("blockcasings5") {
        return Some(BlockCell::cube(TileId::KanthalCoil as u16, RenderLayer::EuPower));
    }

    if (modid == "buildcraft|transport" || modid == "extrautilities") && block_part.contains("pipe") {
        return Some(BlockCell::conduit(TileId::GtSteelPipe as u16, RenderLayer::GtPipe));
    }

    // 3. Emissive light sources & non-cube architectural shapes
    if block_part.contains("torch") || block_part.contains("lantern") {
        return Some(BlockCell::shaped(TileId::Torch as u16, RenderLayer::Emissive, BlockShape::Torch));
    }
    if block_part.contains("lava") || block_part.contains("glowstone") || block_part.contains("sea_lantern") || block_part.contains("lamp") {
        return Some(BlockCell::cube(tile, RenderLayer::Emissive));
    }
    if block_part.contains("slab") {
        let shape = if (meta & 8) != 0 { BlockShape::SlabTop } else { BlockShape::SlabBottom };
        return Some(BlockCell::shaped(tile, RenderLayer::Opaque, shape));
    }
    if block_part.contains("stair") {
        return Some(BlockCell::shaped(tile, RenderLayer::Opaque, BlockShape::Stair));
    }
    if block_part.contains("fence") || block_part.contains("wall") && !block_part.contains("tank") {
        return Some(BlockCell::shaped(tile, RenderLayer::Opaque, BlockShape::Fence));
    }
    if block_part.contains("tallgrass")
        || block_part.contains("flower")
        || block_part.contains("sapling")
        || block_part.contains("double_plant")
        || block_part.contains("reeds")
        || block_part.contains("crop")
    {
        return Some(BlockCell::shaped(TileId::Leaves as u16, RenderLayer::Opaque, BlockShape::Cross));
    }
    if block_part.contains("carpet")
        || block_part.contains("pressure_plate")
        || block_part.contains("snow_layer")
        || block_part.contains("glow_lichen")
        || block_part.contains("rail")
    {
        return Some(BlockCell::shaped(tile, RenderLayer::Opaque, BlockShape::ThinPlate));
    }
    if block_part.contains("chest") || block_part.contains("hopper") || block_part.contains("barrel") {
        return Some(BlockCell::shaped(tile, RenderLayer::Opaque, BlockShape::InsetBox));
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

fn decode_mca_chunk(
    mca_bytes: &[u8],
    cx: i32,
    cz: i32,
    id_to_name: &HashMap<u32, String>,
    atlas: &TextureAtlas,
    te_id_counts: &mut HashMap<String, usize>,
    block_name_counts: &mut HashMap<String, usize>,
) -> Result<Vec<SubchunkGrid>> {
    if mca_bytes.len() < 8192 {
        return Ok(Vec::new());
    }
    let lx = cx.rem_euclid(32) as usize;
    let lz = cz.rem_euclid(32) as usize;
    let header_idx = (lx + lz * 32) * 4;
    let offset = ((mca_bytes[header_idx] as usize) << 16)
        | ((mca_bytes[header_idx + 1] as usize) << 8)
        | (mca_bytes[header_idx + 2] as usize);
    let sector_count = mca_bytes[header_idx + 3] as usize;
    if offset == 0 || sector_count == 0 {
        return Ok(Vec::new());
    }
    let start = offset * 4096;
    if start + 5 > mca_bytes.len() {
        return Ok(Vec::new());
    }
    let length = u32::from_be_bytes(mca_bytes[start..start + 4].try_into()?) as usize;
    let compression = mca_bytes[start + 4];
    if length <= 1 || start + 4 + length > mca_bytes.len() {
        return Ok(Vec::new());
    }
    let compressed = &mca_bytes[start + 5..start + 4 + length];
    let mut raw_nbt = Vec::new();
    match compression {
        1 => {
            GzDecoder::new(compressed).read_to_end(&mut raw_nbt)?;
        }
        2 => {
            ZlibDecoder::new(compressed).read_to_end(&mut raw_nbt)?;
        }
        3 => {
            raw_nbt.extend_from_slice(compressed);
        }
        _ => return Ok(Vec::new()),
    }

    let root = parse_nbt_root(&raw_nbt)?;
    let Some(NbtVal::Compound(level)) = root.get("Level") else {
        return Ok(Vec::new());
    };

    // Index TileEntities by (x, y, z) -> TileEntityInfo (id, mID, mConnections, mFacing, mActive)
    let mut te_by_pos: HashMap<(i32, i32, i32), TileEntityInfo> = HashMap::new();
    if let Some(NbtVal::List(tes)) = level.get("TileEntities") {
        for te in tes {
            if let NbtVal::Compound(c) = te {
                if let (
                    Some(NbtVal::String(id)),
                    Some(NbtVal::Int(x)),
                    Some(NbtVal::Int(y)),
                    Some(NbtVal::Int(z)),
                ) = (c.get("id"), c.get("x"), c.get("y"), c.get("z"))
                {
                    let mid = match c.get("mID") {
                        Some(NbtVal::Short(s)) => Some(*s as i32),
                        Some(NbtVal::Int(i)) => Some(*i),
                        _ => None,
                    };
                    let connections = match c.get("mConnections") {
                        Some(NbtVal::Byte(b)) => *b as u8,
                        Some(NbtVal::Int(i)) => *i as u8,
                        _ => 0,
                    };
                    let facing = match c.get("mFacing") {
                        Some(NbtVal::Byte(b)) => *b as u8,
                        Some(NbtVal::Int(i)) => *i as u8,
                        _ => 3,
                    };
                    let active = match c.get("mActive") {
                        Some(NbtVal::Byte(b)) => *b != 0,
                        _ => false,
                    };
                    let key = if let Some(m) = mid {
                        format!("{id}(mID={m})")
                    } else {
                        id.clone()
                    };
                    *te_id_counts.entry(key).or_insert(0) += 1;
                    te_by_pos.insert(
                        (*x, *y, *z),
                        TileEntityInfo {
                            id: id.clone(),
                            mid,
                            connections,
                            facing,
                            active,
                        },
                    );
                }
            }
        }
    }

    let Some(NbtVal::List(sections)) = level.get("Sections") else {
        return Ok(Vec::new());
    };

    let mut out = Vec::new();
    for sec in sections {
        let NbtVal::Compound(map) = sec else { continue };
        let Some(NbtVal::Byte(cy)) = map.get("Y") else { continue };
        let cy = *cy as i32;
        if !(0..16).contains(&cy) {
            continue;
        }

        // Support EndlessIDs (Blocks16 or Blocks + Add + Add2) & vanilla 1.7.10
        let blocks_base = match map.get("Blocks") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 4096 => Some(b),
            _ => None,
        };
        let blocks16 = match map.get("Blocks16") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 8192 => Some(b),
            _ => None,
        };
        let add_nibble = match map.get("Add") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 2048 => Some(b),
            _ => None,
        };
        let add2_nibble = match map.get("Add2") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 2048 => Some(b),
            _ => None,
        };
        let data_nibble = match map.get("Data") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 2048 => Some(b),
            _ => None,
        };
        let sky_light_nibble = match map.get("SkyLight") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 2048 => Some(b),
            _ => None,
        };
        let block_light_nibble = match map.get("BlockLight") {
            Some(NbtVal::ByteArray(b)) if b.len() >= 2048 => Some(b),
            _ => None,
        };

        let mut grid = SubchunkGrid::new(0, cx, cy, cz);
        let mut non_empty = false;

        for idx in 0..4096usize {
            let block_id: u32 = if let Some(b16) = blocks16 {
                u16::from_le_bytes([b16[idx * 2] as u8, b16[idx * 2 + 1] as u8]) as u32
            } else if let Some(b8) = blocks_base {
                let mut id = (b8[idx] as u8) as u32;
                if let Some(add) = add_nibble {
                    let nib = nibble(add, idx) as u32;
                    id |= nib << 8;
                }
                if let Some(add2) = add2_nibble {
                    let nib2 = nibble(add2, idx) as u32;
                    id |= nib2 << 12;
                }
                id
            } else {
                0
            };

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
            if let Some(cell) = classify_block(block_id, meta, id_to_name, atlas, te_info) {
                grid.set(x, y, z, Some(cell));
                non_empty = true;
            }
        }

        if non_empty {
            out.push(grid);
        }
    }

    Ok(out)
}

#[inline]
fn nibble(arr: &[i8], idx: usize) -> u8 {
    let byte = arr[idx >> 1] as u8;
    if idx & 1 == 0 { byte & 0x0F } else { (byte >> 4) & 0x0F }
}

fn read_level_dat_registry(path: &Path) -> Result<HashMap<u32, String>> {
    let mut file = File::open(path).with_context(|| format!("open {:?}", path))?;
    let mut raw = Vec::new();
    // level.dat is gzipped NBT
    GzDecoder::new(&mut file).read_to_end(&mut raw)?;
    let root = parse_nbt_root(&raw)?;
    let mut map = HashMap::new();

    if let Some(NbtVal::Compound(fml)) = root.get("FML") {
        if let Some(NbtVal::List(items)) = fml.get("ItemData") {
            for item in items {
                if let NbtVal::Compound(c) = item {
                    if let (Some(NbtVal::String(k)), Some(NbtVal::Int(v))) = (c.get("K"), c.get("V")) {
                        // FML prefixes BLOCKS with '\u{0001}' and ITEMS with '\u{0002}'.
                        // Only ingest blocks so item IDs never overwrite block IDs!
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
                return Err(anyhow!("NBT ByteArray length {} exceeds remaining bytes", len));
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
                return Err(anyhow!("NBT IntArray length {} exceeds remaining bytes", len));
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
                return Err(anyhow!("NBT LongArray length {} exceeds remaining bytes", len));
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
    use crate::mesher::mesh_subchunk;

    #[test]
    fn demo_gtnh_base_builds_multi_layer_subchunks_and_meshes_cleanly() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let world = build_demo_gtnh_base();
        assert_eq!(world.mode, "demo");
        assert_eq!(world.origin, [4, 8, 6]);
        assert!(!world.subchunks.is_empty());

        let mut seen_layers = std::collections::HashSet::new();
        let mut total_tris = 0usize;
        for grid in &world.subchunks {
            for mesh in mesh_subchunk(grid, &atlas) {
                seen_layers.insert(mesh.layer);
                assert_eq!(mesh.indices.len() % 3, 0);
                total_tris += mesh.indices.len() / 3;
            }
        }
        assert!(seen_layers.contains(&RenderLayer::Opaque));
        assert!(seen_layers.contains(&RenderLayer::Translucent));
        assert!(seen_layers.contains(&RenderLayer::EuPower));
        assert!(seen_layers.contains(&RenderLayer::GtPipe));
        assert!(seen_layers.contains(&RenderLayer::Ae2Network));
        assert!(total_tris > 1000);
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
        raw.push(10); // TAG_Compound root
        push_str(&mut raw, "");
        // TAG_Byte "b" = -5
        raw.push(1); push_str(&mut raw, "b"); raw.push((-5i8) as u8);
        // TAG_Int "i" = 123456
        raw.push(3); push_str(&mut raw, "i"); raw.extend_from_slice(&123456i32.to_be_bytes());
        // TAG_String "s" = "GTNH"
        raw.push(8); push_str(&mut raw, "s"); push_str(&mut raw, "GTNH");
        // TAG_ByteArray "ba" = [1, 2, 3]
        raw.push(7); push_str(&mut raw, "ba"); raw.extend_from_slice(&3i32.to_be_bytes()); raw.extend_from_slice(&[1, 2, 3]);
        // TAG_IntArray "ia" = [42]
        raw.push(11); push_str(&mut raw, "ia"); raw.extend_from_slice(&1i32.to_be_bytes()); raw.extend_from_slice(&42i32.to_be_bytes());
        // TAG_End
        raw.push(0);

        let parsed = parse_nbt_root(&raw).expect("valid NBT compound");
        assert!(matches!(parsed.get("b"), Some(NbtVal::Byte(-5))));
        assert!(matches!(parsed.get("i"), Some(NbtVal::Int(123456))));
        assert!(matches!(parsed.get("s"), Some(NbtVal::String(s)) if s == "GTNH"));
        assert!(matches!(parsed.get("ba"), Some(NbtVal::ByteArray(v)) if v.len() == 3));
        assert!(matches!(parsed.get("ia"), Some(NbtVal::IntArray(v)) if v == &vec![42]));

        // Non-compound root rejected
        assert!(parse_nbt_root(&[1, 0, 0]).is_err());

        // Oversized ByteArray length exceeding remaining buffer rejected safely (no OOM!)
        let mut oob = vec![10, 0, 0, 7, 0, 1, b'x'];
        oob.extend_from_slice(&999_999i32.to_be_bytes());
        assert!(parse_nbt_root(&oob).is_err());
    }

    #[test]
    fn read_nbt_string_handles_unsigned_lengths_above_32767() {
        let long_str = "A".repeat(40_000);
        let mut raw = Vec::new();
        raw.push(10); // TAG_Compound root
        raw.extend_from_slice(&0u16.to_be_bytes());
        // TAG_String "big" = 40,000 'A's (exceeds signed i16::MAX = 32767)
        raw.push(8);
        raw.extend_from_slice(&3u16.to_be_bytes());
        raw.extend_from_slice(b"big");
        raw.extend_from_slice(&(long_str.len() as u16).to_be_bytes());
        raw.extend_from_slice(long_str.as_bytes());
        // Follow with TAG_Int "after" = 77 to prove cursor alignment stayed intact
        raw.push(3);
        raw.extend_from_slice(&5u16.to_be_bytes());
        raw.extend_from_slice(b"after");
        raw.extend_from_slice(&77i32.to_be_bytes());
        raw.push(0); // TAG_End

        let parsed = parse_nbt_root(&raw).expect("unsigned >32767B NBT string must decode");
        assert!(matches!(parsed.get("big"), Some(NbtVal::String(s)) if s.len() == 40_000));
        assert!(matches!(parsed.get("after"), Some(NbtVal::Int(77))));

        // Truncated >32767B string must error cleanly rather than reading 0 bytes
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
        assert_eq!(classify_block(2, 0, &id_map, &atlas, None), Some(BlockCell::grass()));

        // GT EU cable (mid 1500) -> EuPower conduit with exact mConnections mask
        let cable_te = TileEntityInfo { id: "BaseMetaPipeEntity".into(), mid: Some(1500), connections: 0b001100, facing: 0, active: false };
        let cable = classify_block(500, 0, &id_map, &atlas, Some(&cable_te)).unwrap();
        assert_eq!(cable.layer, RenderLayer::EuPower);
        assert_eq!(cable.shape, BlockShape::Conduit(0b001100));

        // GT fluid pipe (mid 5500) -> GtPipe conduit
        let pipe_te = TileEntityInfo { id: "BaseMetaPipeEntity".into(), mid: Some(5500), connections: 0b000011, facing: 0, active: false };
        let pipe = classify_block(500, 0, &id_map, &atlas, Some(&pipe_te)).unwrap();
        assert_eq!(pipe.layer, RenderLayer::GtPipe);
        assert_eq!(pipe.shape, BlockShape::Conduit(0b000011));

        // GT framebox/casing (mid 4200) -> Opaque cube
        let frame_te = TileEntityInfo { id: "BaseMetaPipeEntity".into(), mid: Some(4200), connections: 0, facing: 0, active: false };
        let frame = classify_block(500, 0, &id_map, &atlas, Some(&frame_te)).unwrap();
        assert_eq!(frame.layer, RenderLayer::Opaque);
        assert_eq!(frame.shape, BlockShape::Cube);

        // GT active machine -> EuPower with MachineFrontActive on facing dir
        let mach_te = TileEntityInfo { id: "BaseMetaTileEntity".into(), mid: Some(1000), connections: 0, facing: 3, active: true };
        let mach = classify_block(500, 0, &id_map, &atlas, Some(&mach_te)).unwrap();
        assert_eq!(mach.layer, RenderLayer::EuPower);
        assert_eq!(mach.tile_front, Some((3, TileId::MachineFrontActive as u16)));
    }
}
