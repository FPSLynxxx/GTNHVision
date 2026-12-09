use crate::atlas::{TextureAtlas, TileId};
use crate::protocol::{RenderLayer, SubchunkMesh, Vertex36};
use std::collections::HashMap;

const WHITE_RGBA: [u8; 4] = [255, 255, 255, 255];

/// Geometry primitive for each voxel cell.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BlockShape {
    Cube,
    /// Thin conduit/pipe with optional ForgeDirection bitmask (bit 0=-Y, 1=+Y, 2=-Z, 3=+Z, 4=-X, 5=+X).
    /// When mask == 0, connects automatically to adjacent conduits/machines on the same layer.
    Conduit(u8),
    Torch,
    SlabBottom,
    SlabTop,
    Stair,
    Fence,
    /// X-crossed thin geometry (cropsnh cropSticksTE, tallgrass, flowers, saplings)
    Cross,
    /// Slightly inset 14/16 block (chests, barrels, hoppers, drawers)
    InsetBox,
    /// Thin floor plate (snow layers, carpets, pressure plates, glow lichen)
    ThinPlate,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BlockCell {
    pub tile_top: u16,
    pub tile_side: u16,
    pub tile_bottom: u16,
    pub tile_front: Option<(u8, u16)>, // Optional ForgeDirection (2=-Z, 3=+Z, 4=-X, 5=+X) front-face tile
    pub layer: RenderLayer,
    pub shape: BlockShape,
}

impl BlockCell {
    pub fn cube(tile: u16, layer: RenderLayer) -> Self {
        Self {
            tile_top: tile,
            tile_side: tile,
            tile_bottom: tile,
            tile_front: None,
            layer,
            shape: BlockShape::Cube,
        }
    }

    pub fn shaped(tile: u16, layer: RenderLayer, shape: BlockShape) -> Self {
        Self {
            tile_top: tile,
            tile_side: tile,
            tile_bottom: tile,
            tile_front: None,
            layer,
            shape,
        }
    }

    pub fn machine(hull_tile: u16, front_dir: u8, front_tile: u16) -> Self {
        Self {
            tile_top: hull_tile,
            tile_side: hull_tile,
            tile_bottom: hull_tile,
            tile_front: Some((front_dir, front_tile)),
            layer: RenderLayer::EuPower,
            shape: BlockShape::Cube,
        }
    }

    pub fn grass() -> Self {
        Self {
            tile_top: TileId::GrassTop as u16,
            tile_side: TileId::GrassSide as u16,
            tile_bottom: TileId::Dirt as u16,
            tile_front: None,
            layer: RenderLayer::Opaque,
            shape: BlockShape::Cube,
        }
    }

    pub fn conduit(tile: u16, layer: RenderLayer) -> Self {
        Self::conduit_masked(tile, layer, 0)
    }

    pub fn conduit_masked(tile: u16, layer: RenderLayer, mask: u8) -> Self {
        Self {
            tile_top: tile,
            tile_side: tile,
            tile_bottom: tile,
            tile_front: None,
            layer,
            shape: BlockShape::Conduit(mask),
        }
    }

    #[inline]
    pub fn is_opaque_occluder(&self) -> bool {
        self.shape == BlockShape::Cube
            && matches!(
                self.layer,
                RenderLayer::Opaque | RenderLayer::EuPower | RenderLayer::Ae2Network
            )
    }
}

/// 16x16x16 subchunk block grid indexed as `y * 256 + z * 16 + x`,
/// plus Minecraft `SkyLight` (0..15) and `BlockLight` (0..15) nibbles for baked smooth AO & lighting.
pub struct SubchunkGrid {
    pub dim: i32,
    pub cx: i32,
    pub cy: i32,
    pub cz: i32,
    pub cells: Vec<Option<BlockCell>>,
    pub sky_light: Vec<u8>,
    pub block_light: Vec<u8>,
}

impl SubchunkGrid {
    pub fn new(dim: i32, cx: i32, cy: i32, cz: i32) -> Self {
        Self {
            dim,
            cx,
            cy,
            cz,
            cells: vec![None; 16 * 16 * 16],
            sky_light: vec![15; 16 * 16 * 16],
            block_light: vec![0; 16 * 16 * 16],
        }
    }

    #[inline]
    pub fn idx(x: usize, y: usize, z: usize) -> usize {
        (y << 8) | (z << 4) | x
    }

    #[inline]
    pub fn set(&mut self, x: usize, y: usize, z: usize, cell: Option<BlockCell>) {
        self.cells[Self::idx(x, y, z)] = cell;
    }

    #[inline]
    pub fn set_light(&mut self, x: usize, y: usize, z: usize, sky: u8, block: u8) {
        let i = Self::idx(x, y, z);
        self.sky_light[i] = sky;
        self.block_light[i] = block;
    }

    #[inline]
    pub fn get_light(&self, x: i32, y: i32, z: i32) -> (u8, u8) {
        if !(0..16).contains(&x) || !(0..16).contains(&y) || !(0..16).contains(&z) {
            return (15, 0);
        }
        let i = Self::idx(x as usize, y as usize, z as usize);
        (self.sky_light[i], self.block_light[i])
    }

    #[inline]
    pub fn get(&self, x: i32, y: i32, z: i32) -> Option<BlockCell> {
        if !(0..16).contains(&x) || !(0..16).contains(&y) || !(0..16).contains(&z) {
            return None;
        }
        self.cells[Self::idx(x as usize, y as usize, z as usize)]
    }
}

/// Padded `18x18x18` voxel + light apron (`x, y, z in -1..=16`) around a `16x16x16` subchunk.
/// Enables O(1) array-indexed cross-subchunk boundary face culling (eliminating 100% of buried
/// `16x16` subchunk seam faces) and seamless 4-corner smooth AO across chunk borders.
pub struct SubchunkApron {
    cells: Vec<Option<BlockCell>>,
    sky_light: Vec<u8>,
    block_light: Vec<u8>,
}

impl SubchunkApron {
    const SIDE: usize = 18;
    const TOTAL: usize = 18 * 18 * 18;

    #[inline]
    fn idx(x: i32, y: i32, z: i32) -> usize {
        debug_assert!((-1..=16).contains(&x) && (-1..=16).contains(&y) && (-1..=16).contains(&z));
        ((y + 1) as usize) * (Self::SIDE * Self::SIDE)
            + ((z + 1) as usize) * Self::SIDE
            + ((x + 1) as usize)
    }

    /// Builds an `18x18x18` apron from a standalone `SubchunkGrid` (border `-1` and `16` default to open air).
    pub fn from_single(grid: &SubchunkGrid) -> Self {
        let mut apron = Self {
            cells: vec![None; Self::TOTAL],
            sky_light: vec![15; Self::TOTAL],
            block_light: vec![0; Self::TOTAL],
        };
        apron.copy_interior(grid);
        apron
    }

    /// Builds a full `18x18x18` apron populated from `grid` and up to 26 adjacent `(dim, cx, cy, cz)` subchunks.
    pub fn from_world(
        grid: &SubchunkGrid,
        neighbors: &HashMap<(i32, i32, i32, i32), &SubchunkGrid>,
    ) -> Self {
        let mut apron = Self::from_single(grid);

        for dy in -1..=1i32 {
            for dz in -1..=1i32 {
                for dx in -1..=1i32 {
                    if dx == 0 && dy == 0 && dz == 0 {
                        continue;
                    }
                    let Some(nb) = neighbors.get(&(
                        grid.dim,
                        grid.cx + dx,
                        grid.cy + dy,
                        grid.cz + dz,
                    )) else {
                        continue;
                    };

                    let x_range: std::ops::RangeInclusive<i32> = match dx {
                        -1 => -1..=-1,
                        0 => 0..=15,
                        _ => 16..=16,
                    };
                    let y_range: std::ops::RangeInclusive<i32> = match dy {
                        -1 => -1..=-1,
                        0 => 0..=15,
                        _ => 16..=16,
                    };
                    let z_range: std::ops::RangeInclusive<i32> = match dz {
                        -1 => -1..=-1,
                        0 => 0..=15,
                        _ => 16..=16,
                    };

                    for ay in y_range {
                        let ny = ay.rem_euclid(16) as usize;
                        for az in z_range.clone() {
                            let nz = az.rem_euclid(16) as usize;
                            for ax in x_range.clone() {
                                let nx = ax.rem_euclid(16) as usize;
                                let src_i = SubchunkGrid::idx(nx, ny, nz);
                                let dst_i = Self::idx(ax, ay, az);
                                apron.cells[dst_i] = nb.cells[src_i];
                                apron.sky_light[dst_i] = nb.sky_light[src_i];
                                apron.block_light[dst_i] = nb.block_light[src_i];
                            }
                        }
                    }
                }
            }
        }

        apron
    }

    fn copy_interior(&mut self, grid: &SubchunkGrid) {
        for y in 0..16i32 {
            for z in 0..16i32 {
                for x in 0..16i32 {
                    let dst_i = Self::idx(x, y, z);
                    let (sky, blk) = grid.get_light(x, y, z);
                    self.cells[dst_i] = grid.get(x, y, z);
                    self.sky_light[dst_i] = sky;
                    self.block_light[dst_i] = blk;
                }
            }
        }
    }

    #[inline]
    pub fn get(&self, x: i32, y: i32, z: i32) -> Option<BlockCell> {
        if !(-1..=16).contains(&x) || !(-1..=16).contains(&y) || !(-1..=16).contains(&z) {
            return None;
        }
        self.cells[Self::idx(x, y, z)]
    }

    #[inline]
    pub fn get_light(&self, x: i32, y: i32, z: i32) -> (u8, u8) {
        if !(-1..=16).contains(&x) || !(-1..=16).contains(&y) || !(-1..=16).contains(&z) {
            return (15, 0);
        }
        let i = Self::idx(x, y, z);
        (self.sky_light[i], self.block_light[i])
    }

    #[inline]
    pub fn is_opaque_occluder(&self, x: i32, y: i32, z: i32) -> bool {
        matches!(self.get(x, y, z), Some(c) if c.is_opaque_occluder())
    }
}

/// Merged 2D axis-aligned rectangle produced by `greedy_merge_2d`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GreedyRect<K> {
    pub u: usize,
    pub v: usize,
    pub w: usize,
    pub h: usize,
    pub key: K,
}

/// Optimal 2D scanline greedy rectangle merger over a `width x height` mask (`grid[v * width + u]`).
/// Used by Distant Horizons regional compact-quad compilation (where `uv1` repeats per world block)
/// and solid-color untiled proxy surfaces.
pub fn greedy_merge_2d<K: Copy + Eq>(
    width: usize,
    height: usize,
    grid: &[Option<K>],
) -> Vec<GreedyRect<K>> {
    if width == 0 || height == 0 || grid.len() < width * height {
        return Vec::new();
    }
    let mut visited = vec![false; width * height];
    let mut rects = Vec::new();

    for v in 0..height {
        for u in 0..width {
            let idx = v * width + u;
            if visited[idx] {
                continue;
            }
            let Some(key) = grid[idx] else {
                visited[idx] = true;
                continue;
            };

            let mut w = 1usize;
            while u + w < width {
                let next_idx = v * width + (u + w);
                if !visited[next_idx] && grid[next_idx] == Some(key) {
                    w += 1;
                } else {
                    break;
                }
            }

            let mut h = 1usize;
            'grow_h: while v + h < height {
                let row_base = (v + h) * width;
                for du in 0..w {
                    let cell_idx = row_base + u + du;
                    if visited[cell_idx] || grid[cell_idx] != Some(key) {
                        break 'grow_h;
                    }
                }
                h += 1;
            }

            for dv in 0..h {
                let row_base = (v + dv) * width;
                for du in 0..w {
                    visited[row_base + u + du] = true;
                }
            }

            rects.push(GreedyRect { u, v, w, h, key });
        }
    }

    rects
}

/// Compiles a standalone `16x16x16` subchunk into Protocol v2 `Vertex36` per-layer meshes.
#[allow(dead_code)]
pub fn mesh_subchunk(grid: &SubchunkGrid, atlas: &TextureAtlas) -> Vec<SubchunkMesh> {
    let apron = SubchunkApron::from_single(grid);
    mesh_subchunk_with_apron(grid, &apron, atlas)
}

/// Compiles a `16x16x16` subchunk with full cross-subchunk neighbor lookup (`18x18x18` apron).
pub fn mesh_subchunk_with_neighbors<'a>(
    grid: &SubchunkGrid,
    neighbors: &HashMap<(i32, i32, i32, i32), &'a SubchunkGrid>,
    atlas: &TextureAtlas,
) -> Vec<SubchunkMesh> {
    let apron = SubchunkApron::from_world(grid, neighbors);
    mesh_subchunk_with_apron(grid, &apron, atlas)
}

/// Compiles an entire world slice of `SubchunkGrid`s with full cross-subchunk `18x18x18` neighbor culling & smooth AO.
pub fn mesh_world_subchunks(
    subchunks: &[SubchunkGrid],
    atlas: &TextureAtlas,
) -> Vec<SubchunkMesh> {
    let mut index: HashMap<(i32, i32, i32, i32), &SubchunkGrid> =
        HashMap::with_capacity(subchunks.len());
    for g in subchunks {
        index.insert((g.dim, g.cx, g.cy, g.cz), g);
    }

    let mut out = Vec::new();
    for g in subchunks {
        let mut meshes = mesh_subchunk_with_neighbors(g, &index, atlas);
        out.append(&mut meshes);
    }
    out
}

/// Compiles a `16x16x16` subchunk using a prebuilt `18x18x18` `SubchunkApron`.
/// All `RenderLayer::Opaque` faces bake 4-corner smooth AO + SkyLight/BlockLight into `Vertex36.color_rgba`
/// on the single `RenderLayer::Opaque` layer (cutting opaque draw calls 4x vs legacy 4-tier layer splitting).
pub fn mesh_subchunk_with_apron(
    grid: &SubchunkGrid,
    apron: &SubchunkApron,
    atlas: &TextureAtlas,
) -> Vec<SubchunkMesh> {
    let mut layer_verts: [Vec<Vertex36>; RenderLayer::COUNT] = Default::default();
    let mut layer_idxs: [Vec<u32>; RenderLayer::COUNT] = Default::default();

    for y in 0..16i32 {
        for z in 0..16i32 {
            for x in 0..16i32 {
                let Some(cell) = apron.get(x, y, z) else {
                    continue;
                };
                if cell.shape == BlockShape::Cube && cell.layer == RenderLayer::Opaque {
                    emit_cube_smooth_ao(
                        apron,
                        x,
                        y,
                        z,
                        cell,
                        atlas,
                        &mut layer_verts[RenderLayer::Opaque as usize],
                        &mut layer_idxs[RenderLayer::Opaque as usize],
                    );
                    continue;
                }

                let li = cell.layer as usize;
                let verts = &mut layer_verts[li];
                let idxs = &mut layer_idxs[li];
                let fx = x as f32;
                let fy = y as f32;
                let fz = z as f32;

                match cell.shape {
                    BlockShape::Conduit(mask) => {
                        emit_conduit(apron, x, y, z, cell, mask, atlas, verts, idxs);
                    }
                    BlockShape::Torch => {
                        let uv = atlas.tile_uv(cell.tile_side);
                        push_box(
                            verts,
                            idxs,
                            [fx + 0.43, fy, fz + 0.43],
                            [fx + 0.57, fy + 0.62, fz + 0.57],
                            uv,
                        );
                    }
                    BlockShape::SlabBottom => {
                        let uv = atlas.tile_uv(cell.tile_top);
                        push_box(verts, idxs, [fx, fy, fz], [fx + 1.0, fy + 0.5, fz + 1.0], uv);
                    }
                    BlockShape::SlabTop => {
                        let uv = atlas.tile_uv(cell.tile_top);
                        push_box(
                            verts,
                            idxs,
                            [fx, fy + 0.5, fz],
                            [fx + 1.0, fy + 1.0, fz + 1.0],
                            uv,
                        );
                    }
                    BlockShape::Stair => {
                        let uv = atlas.tile_uv(cell.tile_side);
                        push_box(verts, idxs, [fx, fy, fz], [fx + 1.0, fy + 0.5, fz + 1.0], uv);
                        push_box(
                            verts,
                            idxs,
                            [fx, fy + 0.5, fz],
                            [fx + 1.0, fy + 1.0, fz + 0.5],
                            uv,
                        );
                    }
                    BlockShape::Fence => {
                        emit_fence(apron, x, y, z, cell, atlas, verts, idxs);
                    }
                    BlockShape::Cross => {
                        emit_cross(fx, fy, fz, atlas.tile_uv(cell.tile_side), verts, idxs);
                    }
                    BlockShape::InsetBox => {
                        let uv = atlas.tile_uv(cell.tile_side);
                        push_box(
                            verts,
                            idxs,
                            [fx + 0.0625, fy, fz + 0.0625],
                            [fx + 0.9375, fy + 0.875, fz + 0.9375],
                            uv,
                        );
                    }
                    BlockShape::ThinPlate => {
                        let uv = atlas.tile_uv(cell.tile_top);
                        push_box(
                            verts,
                            idxs,
                            [fx, fy, fz],
                            [fx + 1.0, fy + 0.08, fz + 1.0],
                            uv,
                        );
                    }
                    BlockShape::Cube => {
                        emit_cube(apron, x, y, z, cell, atlas, verts, idxs);
                    }
                }
            }
        }
    }

    let mut out = Vec::new();
    for layer in RenderLayer::ALL {
        let li = layer as usize;
        if !layer_idxs[li].is_empty() {
            out.push(SubchunkMesh {
                dim: grid.dim,
                cx: grid.cx,
                cy: grid.cy,
                cz: grid.cz,
                layer,
                vertices: std::mem::take(&mut layer_verts[li]),
                indices: std::mem::take(&mut layer_idxs[li]),
            });
        }
    }
    out
}

/// Computes per-corner smooth Minecraft AO + SkyLight + warm BlockLight RGBA8 (`Vertex36.color_rgba`)
/// and emits all visible faces onto the single `RenderLayer::Opaque` buffer with anisotropy-free diagonal flip.
#[allow(clippy::too_many_arguments)]
fn emit_cube_smooth_ao(
    apron: &SubchunkApron,
    x: i32,
    y: i32,
    z: i32,
    cell: BlockCell,
    atlas: &TextureAtlas,
    verts: &mut Vec<Vertex36>,
    idxs: &mut Vec<u32>,
) {
    let fx = x as f32;
    let fy = y as f32;
    let fz = z as f32;

    let faces: [([i32; 3], [f32; 3], u16, [[f32; 3]; 4]); 6] = [
        (
            [0, 1, 0],
            [0.0, 1.0, 0.0],
            cell.tile_top,
            [
                [fx, fy + 1.0, fz + 1.0],
                [fx + 1.0, fy + 1.0, fz + 1.0],
                [fx + 1.0, fy + 1.0, fz],
                [fx, fy + 1.0, fz],
            ],
        ),
        (
            [0, -1, 0],
            [0.0, -1.0, 0.0],
            cell.tile_bottom,
            [
                [fx, fy, fz],
                [fx + 1.0, fy, fz],
                [fx + 1.0, fy, fz + 1.0],
                [fx, fy, fz + 1.0],
            ],
        ),
        (
            [1, 0, 0],
            [1.0, 0.0, 0.0],
            cell.tile_side,
            [
                [fx + 1.0, fy, fz + 1.0],
                [fx + 1.0, fy, fz],
                [fx + 1.0, fy + 1.0, fz],
                [fx + 1.0, fy + 1.0, fz + 1.0],
            ],
        ),
        (
            [-1, 0, 0],
            [-1.0, 0.0, 0.0],
            cell.tile_side,
            [
                [fx, fy, fz],
                [fx, fy, fz + 1.0],
                [fx, fy + 1.0, fz + 1.0],
                [fx, fy + 1.0, fz],
            ],
        ),
        (
            [0, 0, 1],
            [0.0, 0.0, 1.0],
            cell.tile_side,
            [
                [fx, fy, fz + 1.0],
                [fx + 1.0, fy, fz + 1.0],
                [fx + 1.0, fy + 1.0, fz + 1.0],
                [fx, fy + 1.0, fz + 1.0],
            ],
        ),
        (
            [0, 0, -1],
            [0.0, 0.0, -1.0],
            cell.tile_side,
            [
                [fx + 1.0, fy, fz],
                [fx, fy, fz],
                [fx, fy + 1.0, fz],
                [fx + 1.0, fy + 1.0, fz],
            ],
        ),
    ];

    for (off, normal, tile, corners) in faces {
        let ax = x + off[0];
        let ay = y + off[1];
        let az = z + off[2];
        if apron.is_opaque_occluder(ax, ay, az) {
            continue;
        }

        let dir_shade: f32 = if off[1] > 0 {
            1.00
        } else if off[1] < 0 {
            0.54
        } else if off[2] != 0 {
            0.82
        } else {
            0.66
        };

        let (c_sky, c_blk) = apron.get_light(ax, ay, az);
        let mut corner_colors = [WHITE_RGBA; 4];
        let mut corner_ao = [3u8; 4];

        for (ci, corner) in corners.iter().enumerate() {
            let hx = if corner[0] > fx + 0.5 { 1 } else { -1 };
            let hy = if corner[1] > fy + 0.5 { 1 } else { -1 };
            let hz = if corner[2] > fz + 0.5 { 1 } else { -1 };

            let (t1, t2): ([i32; 3], [i32; 3]) = if off[1] != 0 {
                ([hx, 0, 0], [0, 0, hz])
            } else if off[0] != 0 {
                ([0, hy, 0], [0, 0, hz])
            } else {
                ([hx, 0, 0], [0, hy, 0])
            };

            let p1 = [ax + t1[0], ay + t1[1], az + t1[2]];
            let p2 = [ax + t2[0], ay + t2[1], az + t2[2]];
            let pc = [ax + t1[0] + t2[0], ay + t1[1] + t2[1], az + t1[2] + t2[2]];

            let s1 = apron.is_opaque_occluder(p1[0], p1[1], p1[2]);
            let s2 = apron.is_opaque_occluder(p2[0], p2[1], p2[2]);
            let cn = apron.is_opaque_occluder(pc[0], pc[1], pc[2]);

            let ao_level: u8 = if s1 && s2 {
                0
            } else {
                3 - (s1 as u8 + s2 as u8 + cn as u8)
            };
            corner_ao[ci] = ao_level;
            let ao_mult = [0.46_f32, 0.65, 0.82, 1.00][ao_level as usize];

            // Weighted smooth light sample around the vertex corner
            let mut sky_sum = (c_sky as f32) * 4.0;
            let mut blk_sum = (c_blk as f32) * 4.0;
            let mut weight = 4.0_f32;

            if !s1 {
                let (s, b) = apron.get_light(p1[0], p1[1], p1[2]);
                sky_sum += (s as f32) * 0.5;
                blk_sum += (b as f32) * 0.5;
                weight += 0.5;
            }
            if !s2 {
                let (s, b) = apron.get_light(p2[0], p2[1], p2[2]);
                sky_sum += (s as f32) * 0.5;
                blk_sum += (b as f32) * 0.5;
                weight += 0.5;
            }
            if !(s1 && s2) && !cn {
                let (s, b) = apron.get_light(pc[0], pc[1], pc[2]);
                sky_sum += (s as f32) * 0.5;
                blk_sum += (b as f32) * 0.5;
                weight += 0.5;
            }

            let sky_norm = (sky_sum / weight) / 15.0;
            let blk_norm = (blk_sum / weight) / 15.0;
            let sky_int = 0.14 + 0.86 * sky_norm;
            let blk_int = 0.96 * blk_norm;
            let base = sky_int.max(blk_int) * dir_shade * ao_mult;
            let warmth = (blk_norm - sky_norm * 0.65).clamp(0.0, 1.0);

            let r = ((base * (1.0 + 0.10 * warmth)).clamp(0.0, 1.0) * 255.0).round() as u8;
            let g = ((base * (1.0 - 0.03 * warmth)).clamp(0.0, 1.0) * 255.0).round() as u8;
            let b = ((base * (1.0 - 0.22 * warmth)).clamp(0.0, 1.0) * 255.0).round() as u8;
            corner_colors[ci] = [r, g, b, 255];
        }

        let flip_diag = (corner_ao[0] as u16 + corner_ao[2] as u16)
            < (corner_ao[1] as u16 + corner_ao[3] as u16);
        push_quad_colored(
            verts,
            idxs,
            corners,
            normal,
            atlas.tile_uv(tile),
            corner_colors,
            flip_diag,
        );
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_cube(
    apron: &SubchunkApron,
    x: i32,
    y: i32,
    z: i32,
    cell: BlockCell,
    atlas: &TextureAtlas,
    verts: &mut Vec<Vertex36>,
    idxs: &mut Vec<u32>,
) {
    let fx = x as f32;
    let fy = y as f32;
    let fz = z as f32;

    let face_tile = |dir: u8, default_tile: u16| -> u16 {
        if let Some((fdir, ftile)) = cell.tile_front {
            if fdir == dir {
                return ftile;
            }
        }
        default_tile
    };

    // ForgeDirection: 0=-Y, 1=+Y, 2=-Z, 3=+Z, 4=-X, 5=+X
    let neighbors: [(u8, [i32; 3], [f32; 3], u16, [[f32; 3]; 4]); 6] = [
        (
            1,
            [0, 1, 0],
            [0.0, 1.0, 0.0],
            face_tile(1, cell.tile_top),
            [
                [fx, fy + 1.0, fz + 1.0],
                [fx + 1.0, fy + 1.0, fz + 1.0],
                [fx + 1.0, fy + 1.0, fz],
                [fx, fy + 1.0, fz],
            ],
        ),
        (
            0,
            [0, -1, 0],
            [0.0, -1.0, 0.0],
            face_tile(0, cell.tile_bottom),
            [
                [fx, fy, fz],
                [fx + 1.0, fy, fz],
                [fx + 1.0, fy, fz + 1.0],
                [fx, fy, fz + 1.0],
            ],
        ),
        (
            5,
            [1, 0, 0],
            [1.0, 0.0, 0.0],
            face_tile(5, cell.tile_side),
            [
                [fx + 1.0, fy, fz + 1.0],
                [fx + 1.0, fy, fz],
                [fx + 1.0, fy + 1.0, fz],
                [fx + 1.0, fy + 1.0, fz + 1.0],
            ],
        ),
        (
            4,
            [-1, 0, 0],
            [-1.0, 0.0, 0.0],
            face_tile(4, cell.tile_side),
            [
                [fx, fy, fz],
                [fx, fy, fz + 1.0],
                [fx, fy + 1.0, fz + 1.0],
                [fx, fy + 1.0, fz],
            ],
        ),
        (
            3,
            [0, 0, 1],
            [0.0, 0.0, 1.0],
            face_tile(3, cell.tile_side),
            [
                [fx, fy, fz + 1.0],
                [fx + 1.0, fy, fz + 1.0],
                [fx + 1.0, fy + 1.0, fz + 1.0],
                [fx, fy + 1.0, fz + 1.0],
            ],
        ),
        (
            2,
            [0, 0, -1],
            [0.0, 0.0, -1.0],
            face_tile(2, cell.tile_side),
            [
                [fx + 1.0, fy, fz],
                [fx, fy, fz],
                [fx, fy + 1.0, fz],
                [fx + 1.0, fy + 1.0, fz],
            ],
        ),
    ];

    for (_dir, off, normal, tile, corners) in neighbors {
        let nb = apron.get(x + off[0], y + off[1], z + off[2]);
        let occluded = match nb {
            Some(n) if cell.layer == RenderLayer::Translucent => {
                n.layer == RenderLayer::Translucent || n.is_opaque_occluder()
            }
            Some(n) => n.is_opaque_occluder(),
            None => false,
        };
        if !occluded {
            push_quad(verts, idxs, corners, normal, atlas.tile_uv(tile));
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_conduit(
    apron: &SubchunkApron,
    x: i32,
    y: i32,
    z: i32,
    cell: BlockCell,
    mask: u8,
    atlas: &TextureAtlas,
    verts: &mut Vec<Vertex36>,
    idxs: &mut Vec<u32>,
) {
    let uv = atlas.tile_uv(cell.tile_side);
    let r = 0.22f32;
    let cx = x as f32 + 0.5;
    let cy = y as f32 + 0.5;
    let cz = z as f32 + 0.5;

    // Center hub
    push_box(verts, idxs, [cx - r, cy - r, cz - r], [cx + r, cy + r, cz + r], uv);

    // If GregTech `mConnections` bitmask is provided (>0), use exact ForgeDirection bits:
    // bit 0 = -Y, bit 1 = +Y, bit 2 = -Z, bit 3 = +Z, bit 4 = -X, bit 5 = +X
    let has_mask = mask != 0;
    let connects = |bit: u8, nx: i32, ny: i32, nz: i32| -> bool {
        if has_mask {
            (mask & (1 << bit)) != 0
        } else {
            matches!(apron.get(nx, ny, nz), Some(n) if n.layer == cell.layer)
        }
    };

    if connects(5, x + 1, y, z) {
        push_box(verts, idxs, [cx + r, cy - r, cz - r], [x as f32 + 1.0, cy + r, cz + r], uv);
    }
    if connects(4, x - 1, y, z) {
        push_box(verts, idxs, [x as f32, cy - r, cz - r], [cx - r, cy + r, cz + r], uv);
    }
    if connects(1, x, y + 1, z) {
        push_box(verts, idxs, [cx - r, cy + r, cz - r], [cx + r, y as f32 + 1.0, cz + r], uv);
    }
    if connects(0, x, y - 1, z) {
        push_box(verts, idxs, [cx - r, y as f32, cz - r], [cx + r, cy - r, cz + r], uv);
    }
    if connects(3, x, y, z + 1) {
        push_box(verts, idxs, [cx - r, cy - r, cz + r], [cx + r, cy + r, z as f32 + 1.0], uv);
    }
    if connects(2, x, y, z - 1) {
        push_box(verts, idxs, [cx - r, cy - r, z as f32], [cx + r, cy + r, cz - r], uv);
    }
}

#[allow(clippy::too_many_arguments)]
fn emit_fence(
    apron: &SubchunkApron,
    x: i32,
    y: i32,
    z: i32,
    cell: BlockCell,
    atlas: &TextureAtlas,
    verts: &mut Vec<Vertex36>,
    idxs: &mut Vec<u32>,
) {
    let uv = atlas.tile_uv(cell.tile_side);
    let fx = x as f32;
    let fy = y as f32;
    let fz = z as f32;
    // Center post
    push_box(verts, idxs, [fx + 0.375, fy, fz + 0.375], [fx + 0.625, fy + 1.0, fz + 0.625], uv);
    let connects = |nx: i32, ny: i32, nz: i32| -> bool {
        matches!(apron.get(nx, ny, nz), Some(n) if n.shape == BlockShape::Fence || n.is_opaque_occluder())
    };
    if connects(x + 1, y, z) {
        push_box(verts, idxs, [fx + 0.625, fy + 0.35, fz + 0.44], [fx + 1.0, fy + 0.85, fz + 0.56], uv);
    }
    if connects(x - 1, y, z) {
        push_box(verts, idxs, [fx, fy + 0.35, fz + 0.44], [fx + 0.375, fy + 0.85, fz + 0.56], uv);
    }
    if connects(x, y, z + 1) {
        push_box(verts, idxs, [fx + 0.44, fy + 0.35, fz + 0.625], [fx + 0.56, fy + 0.85, fz + 1.0], uv);
    }
    if connects(x, y, z - 1) {
        push_box(verts, idxs, [fx + 0.44, fy + 0.35, fz], [fx + 0.56, fy + 0.85, fz + 0.375], uv);
    }
}

fn emit_cross(
    fx: f32,
    fy: f32,
    fz: f32,
    uv: (f32, f32, f32, f32),
    verts: &mut Vec<Vertex36>,
    idxs: &mut Vec<u32>,
) {
    // Slim X-crossed sticks for crop sticks, tallgrass, flowers
    push_box(verts, idxs, [fx + 0.22, fy, fz + 0.22], [fx + 0.30, fy + 0.78, fz + 0.30], uv);
    push_box(verts, idxs, [fx + 0.70, fy, fz + 0.22], [fx + 0.78, fy + 0.78, fz + 0.30], uv);
    push_box(verts, idxs, [fx + 0.22, fy, fz + 0.70], [fx + 0.30, fy + 0.78, fz + 0.78], uv);
    push_box(verts, idxs, [fx + 0.70, fy, fz + 0.70], [fx + 0.78, fy + 0.78, fz + 0.78], uv);
}

fn push_box(
    verts: &mut Vec<Vertex36>,
    idxs: &mut Vec<u32>,
    min: [f32; 3],
    max: [f32; 3],
    uv: (f32, f32, f32, f32),
) {
    let [x0, y0, z0] = min;
    let [x1, y1, z1] = max;
    push_quad(verts, idxs, [[x0, y1, z1], [x1, y1, z1], [x1, y1, z0], [x0, y1, z0]], [0.0, 1.0, 0.0], uv);
    push_quad(verts, idxs, [[x0, y0, z0], [x1, y0, z0], [x1, y0, z1], [x0, y0, z1]], [0.0, -1.0, 0.0], uv);
    push_quad(verts, idxs, [[x1, y0, z1], [x1, y0, z0], [x1, y1, z0], [x1, y1, z1]], [1.0, 0.0, 0.0], uv);
    push_quad(verts, idxs, [[x0, y0, z0], [x0, y0, z1], [x0, y1, z1], [x0, y1, z0]], [-1.0, 0.0, 0.0], uv);
    push_quad(verts, idxs, [[x0, y0, z1], [x1, y0, z1], [x1, y1, z1], [x0, y1, z1]], [0.0, 0.0, 1.0], uv);
    push_quad(verts, idxs, [[x1, y0, z0], [x0, y0, z0], [x0, y1, z0], [x1, y1, z0]], [0.0, 0.0, -1.0], uv);
}

fn push_quad(
    verts: &mut Vec<Vertex36>,
    idxs: &mut Vec<u32>,
    corners: [[f32; 3]; 4],
    normal: [f32; 3],
    uv: (f32, f32, f32, f32),
) {
    push_quad_colored(verts, idxs, corners, normal, uv, [WHITE_RGBA; 4], false);
}

fn push_quad_colored(
    verts: &mut Vec<Vertex36>,
    idxs: &mut Vec<u32>,
    corners: [[f32; 3]; 4],
    normal: [f32; 3],
    uv: (f32, f32, f32, f32),
    colors: [[u8; 4]; 4],
    flip_diag: bool,
) {
    let base = verts.len() as u32;
    let (u0, v0, u1, v1) = uv;
    let uvs = [[u0, v0], [u1, v0], [u1, v1], [u0, v1]];
    for i in 0..4 {
        verts.push(Vertex36 {
            pos: corners[i],
            normal,
            uv: uvs[i],
            color_rgba: colors[i],
        });
    }
    if flip_diag {
        idxs.extend_from_slice(&[base + 1, base + 2, base + 3, base + 1, base + 3, base]);
    } else {
        idxs.extend_from_slice(&[base, base + 1, base + 2, base, base + 2, base + 3]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn culls_interior_faces_between_adjacent_cubes() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let mut grid = SubchunkGrid::new(0, 0, 0, 0);
        grid.set(4, 4, 4, Some(BlockCell::cube(TileId::Stone as u16, RenderLayer::Opaque)));
        grid.set(5, 4, 4, Some(BlockCell::cube(TileId::Stone as u16, RenderLayer::Opaque)));
        let meshes = mesh_subchunk(&grid, &atlas);
        assert_eq!(meshes.len(), 1);
        assert_eq!(meshes[0].layer, RenderLayer::Opaque);
        // 2 cubes = 12 faces total, minus 2 shared interior faces = 10 faces = 20 triangles = 60 indices
        assert_eq!(meshes[0].indices.len(), 60);
    }

    #[test]
    fn culls_100_percent_of_buried_cross_subchunk_border_faces_with_18x18x18_apron() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let fill_stone = |cx: i32, cy: i32, cz: i32| -> SubchunkGrid {
            let mut g = SubchunkGrid::new(0, cx, cy, cz);
            let stone = Some(BlockCell::cube(TileId::Stone as u16, RenderLayer::Opaque));
            for y in 0..16 {
                for z in 0..16 {
                    for x in 0..16 {
                        g.set(x, y, z, stone);
                    }
                }
            }
            g
        };

        // Center solid subchunk (0,1,0) surrounded on all 6 faces by solid subchunks:
        // Without neighbor apron: 6 * 16 * 16 = 1,536 faces = 3,072 buried triangles!
        // With 18x18x18 apron: 0 triangles!
        let center = fill_stone(0, 1, 0);
        let standalone = mesh_subchunk(&center, &atlas);
        let standalone_tris: usize = standalone.iter().map(|m| m.indices.len() / 3).sum();
        assert_eq!(standalone_tris, 3_072);

        let world_grids = vec![
            center,
            fill_stone(1, 1, 0),
            fill_stone(-1, 1, 0),
            fill_stone(0, 2, 0),
            fill_stone(0, 0, 0),
            fill_stone(0, 1, 1),
            fill_stone(0, 1, -1),
        ];
        let world_meshes = mesh_world_subchunks(&world_grids, &atlas);
        let center_meshes: Vec<_> = world_meshes
            .iter()
            .filter(|m| m.cx == 0 && m.cy == 1 && m.cz == 0)
            .collect();
        assert!(
            center_meshes.is_empty(),
            "fully surrounded solid subchunk must emit 0 triangles (got {})",
            center_meshes.iter().map(|m| m.indices.len() / 3).sum::<usize>()
        );
    }

    #[test]
    fn bakes_smooth_ao_and_four_lighting_environments_onto_single_opaque_layer() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let mut grid = SubchunkGrid::new(0, 0, 0, 0);
        grid.set(4, 4, 4, Some(BlockCell::cube(TileId::Stone as u16, RenderLayer::Opaque)));
        // Add an L-corner AO occluder above-east `(5, 5, 4)` to shade the +X side of the top (+Y) face!
        grid.set(5, 5, 4, Some(BlockCell::cube(TileId::Stone as u16, RenderLayer::Opaque)));

        // Top neighbor (+Y): sunlit (sky=15, block=0)
        grid.set_light(4, 5, 4, 15, 0);
        // East neighbor (+X): warm torchlit interior (sky=4, block=14)
        grid.set_light(5, 4, 4, 4, 14);
        // West neighbor (-X): dark cave (sky=1, block=1)
        grid.set_light(3, 4, 4, 1, 1);
        // Bottom neighbor (-Y): directional underside shade
        grid.set_light(4, 3, 4, 15, 0);

        let meshes = mesh_subchunk(&grid, &atlas);
        // Must emit ONLY 1 single RenderLayer::Opaque mesh (4x draw call reduction!)
        assert_eq!(meshes.len(), 1);
        assert_eq!(meshes[0].layer, RenderLayer::Opaque);

        let verts = &meshes[0].vertices;
        // 1. Open corner of sunlit +Y face is full white [255, 255, 255, 255], while AO-occluded corner is darkened
        let top_verts: Vec<_> = verts
            .iter()
            .filter(|v| (v.normal[1] - 1.0).abs() < 1e-4 && (v.pos[1] - 5.0).abs() < 1e-4)
            .collect();
        assert!(top_verts.iter().any(|v| v.color_rgba == [255, 255, 255, 255]));
        assert!(top_verts.iter().any(|v| v.color_rgba[0] < 230));

        // 2. Warm torchlit +X face has amber tint (R > B)
        let east_vert = verts
            .iter()
            .find(|v| (v.normal[0] - 1.0).abs() < 1e-4 && (v.pos[0] - 5.0).abs() < 1e-4)
            .expect("+X face");
        assert!(
            east_vert.color_rgba[0] > east_vert.color_rgba[2],
            "expected warm torch tint R > B, got {:?}",
            east_vert.color_rgba
        );

        // 3. Dark cave -X face is significantly darker than sunlit top
        let west_vert = verts
            .iter()
            .find(|v| (v.normal[0] + 1.0).abs() < 1e-4 && (v.pos[0] - 4.0).abs() < 1e-4)
            .expect("-X face");
        assert!(west_vert.color_rgba[0] < 110);

        // 4. Shaded bottom -Y face is directionally dimmed
        let bot_vert = verts
            .iter()
            .find(|v| (v.normal[1] + 1.0).abs() < 1e-4 && (v.pos[1] - 4.0).abs() < 1e-4)
            .expect("-Y face");
        assert!(bot_vert.color_rgba[0] < 160);
    }

    #[test]
    fn greedy_merge_2d_coalesces_uniform_planes_and_splits_heterogeneous_regions() {
        // 16x16 uniform slab merges into 1 single rectangle
        let uniform = vec![Some(7u16); 16 * 16];
        let merged = greedy_merge_2d(16, 16, &uniform);
        assert_eq!(merged.len(), 1);
        assert_eq!(
            merged[0],
            GreedyRect {
                u: 0,
                v: 0,
                w: 16,
                h: 16,
                key: 7
            }
        );

        // Two distinct halves (left 8x16 = 1, right 8x16 = 2) -> 2 rectangles covering 256 cells
        let mut two_halves = vec![None; 16 * 16];
        for v in 0..16 {
            for u in 0..16 {
                two_halves[v * 16 + u] = Some(if u < 8 { 1u8 } else { 2u8 });
            }
        }
        let rects = greedy_merge_2d(16, 16, &two_halves);
        assert_eq!(rects.len(), 2);
        let area: usize = rects.iter().map(|r| r.w * r.h).sum();
        assert_eq!(area, 256);
    }

    #[test]
    fn translucent_culls_shared_faces_between_adjacent_water_blocks() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let mut grid = SubchunkGrid::new(0, 0, 0, 0);
        grid.set(2, 2, 2, Some(BlockCell::cube(TileId::Water as u16, RenderLayer::Translucent)));
        grid.set(3, 2, 2, Some(BlockCell::cube(TileId::Water as u16, RenderLayer::Translucent)));
        let meshes = mesh_subchunk(&grid, &atlas);
        assert_eq!(meshes.len(), 1);
        assert_eq!(meshes[0].layer, RenderLayer::Translucent);
        assert_eq!(meshes[0].indices.len(), 60);
    }

    #[test]
    fn conduit_masked_and_auto_connect_emit_exact_box_counts() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let mut grid = SubchunkGrid::new(0, 0, 0, 0);
        let mask = (1 << 5) | (1 << 1) | (1 << 2);
        grid.set(5, 5, 5, Some(BlockCell::conduit_masked(TileId::EuCable as u16, RenderLayer::EuPower, mask)));
        let meshes = mesh_subchunk(&grid, &atlas);
        assert_eq!(meshes.len(), 1);
        assert_eq!(meshes[0].indices.len(), 4 * 36);

        let mut grid2 = SubchunkGrid::new(0, 0, 0, 0);
        grid2.set(5, 5, 5, Some(BlockCell::conduit(TileId::GtSteelPipe as u16, RenderLayer::GtPipe)));
        grid2.set(6, 5, 5, Some(BlockCell::conduit(TileId::GtSteelPipe as u16, RenderLayer::GtPipe)));
        let meshes2 = mesh_subchunk(&grid2, &atlas);
        assert_eq!(meshes2.len(), 1);
        assert_eq!(meshes2[0].indices.len(), 4 * 36);
    }

    #[test]
    fn all_non_cube_shapes_and_machine_front_emit_valid_geometry() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let shapes = [
            BlockShape::Torch,
            BlockShape::SlabBottom,
            BlockShape::SlabTop,
            BlockShape::Stair,
            BlockShape::Fence,
            BlockShape::Cross,
            BlockShape::InsetBox,
            BlockShape::ThinPlate,
        ];
        for (i, shape) in shapes.iter().enumerate() {
            let mut grid = SubchunkGrid::new(0, 0, 0, 0);
            grid.set(i + 1, 2, 2, Some(BlockCell::shaped(TileId::Planks as u16, RenderLayer::Cutout, *shape)));
            let meshes = mesh_subchunk(&grid, &atlas);
            assert_eq!(meshes.len(), 1, "shape {:?}", shape);
            let m = &meshes[0];
            assert!(!m.indices.is_empty());
            assert_eq!(m.indices.len() % 3, 0);
            assert!(m.indices.iter().all(|&idx| (idx as usize) < m.vertices.len()));
        }

        let mut mgrid = SubchunkGrid::new(0, 0, 0, 0);
        mgrid.set(4, 4, 4, Some(BlockCell::machine(TileId::MachineHull as u16, 3, TileId::MachineFrontActive as u16)));
        let mmeshes = mesh_subchunk(&mgrid, &atlas);
        assert_eq!(mmeshes.len(), 1);
        assert_eq!(mmeshes[0].layer, RenderLayer::EuPower);
        let front_uv = atlas.tile_uv(TileId::MachineFrontActive as u16);
        let has_front = mmeshes[0].vertices.iter().any(|v| {
            (v.normal[2] - 1.0).abs() < 1e-4 && (v.uv[0] - front_uv.0).abs() < 1e-4
        });
        assert!(has_front, "Expected +Z face to carry MachineFrontActive UV");

        assert!(mgrid.get(-1, 0, 0).is_none());
        assert!(mgrid.get(16, 0, 0).is_none());
        assert_eq!(mgrid.get_light(-1, 16, 0), (15, 0));
    }
}
