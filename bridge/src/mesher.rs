use crate::atlas::{TextureAtlas, TileId};
use crate::protocol::{RenderLayer, SubchunkMesh, Vertex32};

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
/// plus Minecraft `SkyLight` (0..15) and `BlockLight` (0..15) nibbles for baked lighting & AO.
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

/// Compiles a 16x16x16 subchunk into per-layer face-culled meshes + non-cube TileEntity primitives,
/// routing Opaque faces into baked SkyLight / BlockLight / Voxel AO light tiers.
pub fn mesh_subchunk(grid: &SubchunkGrid, atlas: &TextureAtlas) -> Vec<SubchunkMesh> {
    let mut layer_verts: [Vec<Vertex32>; RenderLayer::COUNT] = Default::default();
    let mut layer_idxs: [Vec<u32>; RenderLayer::COUNT] = Default::default();

    for y in 0..16i32 {
        for z in 0..16i32 {
            for x in 0..16i32 {
                let Some(cell) = grid.get(x, y, z) else {
                    continue;
                };
                if cell.shape == BlockShape::Cube && cell.layer == RenderLayer::Opaque {
                    emit_cube_lit(grid, x, y, z, cell, atlas, &mut layer_verts, &mut layer_idxs);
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
                        emit_conduit(grid, x, y, z, cell, mask, atlas, verts, idxs);
                    }
                    BlockShape::Torch => {
                        let uv = atlas.tile_uv(cell.tile_side);
                        push_box(verts, idxs, [fx + 0.43, fy, fz + 0.43], [fx + 0.57, fy + 0.62, fz + 0.57], uv);
                    }
                    BlockShape::SlabBottom => {
                        let uv = atlas.tile_uv(cell.tile_top);
                        push_box(verts, idxs, [fx, fy, fz], [fx + 1.0, fy + 0.5, fz + 1.0], uv);
                    }
                    BlockShape::SlabTop => {
                        let uv = atlas.tile_uv(cell.tile_top);
                        push_box(verts, idxs, [fx, fy + 0.5, fz], [fx + 1.0, fy + 1.0, fz + 1.0], uv);
                    }
                    BlockShape::Stair => {
                        let uv = atlas.tile_uv(cell.tile_side);
                        push_box(verts, idxs, [fx, fy, fz], [fx + 1.0, fy + 0.5, fz + 1.0], uv);
                        push_box(verts, idxs, [fx, fy + 0.5, fz], [fx + 1.0, fy + 1.0, fz + 0.5], uv);
                    }
                    BlockShape::Fence => {
                        emit_fence(grid, x, y, z, cell, atlas, verts, idxs);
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
                        push_box(verts, idxs, [fx, fy, fz], [fx + 1.0, fy + 0.08, fz + 1.0], uv);
                    }
                    BlockShape::Cube => {
                        emit_cube(grid, x, y, z, cell, atlas, verts, idxs);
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

/// Emits an Opaque cube with real Minecraft SkyLight, BlockLight, and 4-neighbor Voxel AO
/// routed into `Opaque` (sunlit), `OpaqueShaded` (AO/shadow), `OpaqueTorchlit` (warm interior), or `OpaqueDark` (cave).
fn emit_cube_lit(
    grid: &SubchunkGrid,
    x: i32,
    y: i32,
    z: i32,
    cell: BlockCell,
    atlas: &TextureAtlas,
    layer_verts: &mut [Vec<Vertex32>; RenderLayer::COUNT],
    layer_idxs: &mut [Vec<u32>; RenderLayer::COUNT],
) {
    let fx = x as f32;
    let fy = y as f32;
    let fz = z as f32;

    let neighbors: [([i32; 3], [f32; 3], u16, [[f32; 3]; 4]); 6] = [
        ([0, 1, 0], [0.0, 1.0, 0.0], cell.tile_top, [[fx, fy + 1.0, fz + 1.0], [fx + 1.0, fy + 1.0, fz + 1.0], [fx + 1.0, fy + 1.0, fz], [fx, fy + 1.0, fz]]),
        ([0, -1, 0], [0.0, -1.0, 0.0], cell.tile_bottom, [[fx, fy, fz], [fx + 1.0, fy, fz], [fx + 1.0, fy, fz + 1.0], [fx, fy, fz + 1.0]]),
        ([1, 0, 0], [1.0, 0.0, 0.0], cell.tile_side, [[fx + 1.0, fy, fz + 1.0], [fx + 1.0, fy, fz], [fx + 1.0, fy + 1.0, fz], [fx + 1.0, fy + 1.0, fz + 1.0]]),
        ([-1, 0, 0], [-1.0, 0.0, 0.0], cell.tile_side, [[fx, fy, fz], [fx, fy, fz + 1.0], [fx, fy + 1.0, fz + 1.0], [fx, fy + 1.0, fz]]),
        ([0, 0, 1], [0.0, 0.0, 1.0], cell.tile_side, [[fx, fy, fz + 1.0], [fx + 1.0, fy, fz + 1.0], [fx + 1.0, fy + 1.0, fz + 1.0], [fx, fy + 1.0, fz + 1.0]]),
        ([0, 0, -1], [0.0, 0.0, -1.0], cell.tile_side, [[fx + 1.0, fy, fz], [fx, fy, fz], [fx, fy + 1.0, fz], [fx + 1.0, fy + 1.0, fz]]),
    ];

    for (off, normal, tile, corners) in neighbors {
        let nx = x + off[0];
        let ny = y + off[1];
        let nz = z + off[2];
        if matches!(grid.get(nx, ny, nz), Some(n) if n.is_opaque_occluder()) {
            continue;
        }

        // Sample Minecraft SkyLight & BlockLight in the adjacent air voxel
        let (sky, block) = grid.get_light(nx, ny, nz);

        // Compute 4-neighbor Voxel Ambient Occlusion around the face plane
        let mut ao_occluders = 0u8;
        let tangents: [[i32; 3]; 4] = if off[1] != 0 {
            [[1, 0, 0], [-1, 0, 0], [0, 0, 1], [0, 0, -1]]
        } else if off[0] != 0 {
            [[0, 1, 0], [0, -1, 0], [0, 0, 1], [0, 0, -1]]
        } else {
            [[1, 0, 0], [-1, 0, 0], [0, 1, 0], [0, -1, 0]]
        };
        for t in tangents {
            if matches!(grid.get(nx + t[0], ny + t[1], nz + t[2]), Some(n) if n.is_opaque_occluder()) {
                ao_occluders += 1;
            }
        }

        let target_layer = if block >= 7 && sky < 12 {
            RenderLayer::OpaqueTorchlit
        } else if sky <= 4 && block <= 6 {
            RenderLayer::OpaqueDark
        } else if sky <= 10 || ao_occluders >= 2 || off[1] == -1 {
            RenderLayer::OpaqueShaded
        } else {
            RenderLayer::Opaque
        };

        let li = target_layer as usize;
        push_quad(&mut layer_verts[li], &mut layer_idxs[li], corners, normal, atlas.tile_uv(tile));
    }
}

fn emit_cube(
    grid: &SubchunkGrid,
    x: i32,
    y: i32,
    z: i32,
    cell: BlockCell,
    atlas: &TextureAtlas,
    verts: &mut Vec<Vertex32>,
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
        let nb = grid.get(x + off[0], y + off[1], z + off[2]);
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

fn emit_conduit(
    grid: &SubchunkGrid,
    x: i32,
    y: i32,
    z: i32,
    cell: BlockCell,
    mask: u8,
    atlas: &TextureAtlas,
    verts: &mut Vec<Vertex32>,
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
            matches!(grid.get(nx, ny, nz), Some(n) if n.layer == cell.layer)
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

fn emit_fence(
    grid: &SubchunkGrid,
    x: i32,
    y: i32,
    z: i32,
    cell: BlockCell,
    atlas: &TextureAtlas,
    verts: &mut Vec<Vertex32>,
    idxs: &mut Vec<u32>,
) {
    let uv = atlas.tile_uv(cell.tile_side);
    let fx = x as f32;
    let fy = y as f32;
    let fz = z as f32;
    // Center post
    push_box(verts, idxs, [fx + 0.375, fy, fz + 0.375], [fx + 0.625, fy + 1.0, fz + 0.625], uv);
    let connects = |nx: i32, ny: i32, nz: i32| -> bool {
        matches!(grid.get(nx, ny, nz), Some(n) if n.shape == BlockShape::Fence || n.is_opaque_occluder())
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
    verts: &mut Vec<Vertex32>,
    idxs: &mut Vec<u32>,
) {
    // Slim X-crossed sticks for crop sticks, tallgrass, flowers
    push_box(verts, idxs, [fx + 0.22, fy, fz + 0.22], [fx + 0.30, fy + 0.78, fz + 0.30], uv);
    push_box(verts, idxs, [fx + 0.70, fy, fz + 0.22], [fx + 0.78, fy + 0.78, fz + 0.30], uv);
    push_box(verts, idxs, [fx + 0.22, fy, fz + 0.70], [fx + 0.30, fy + 0.78, fz + 0.78], uv);
    push_box(verts, idxs, [fx + 0.70, fy, fz + 0.70], [fx + 0.78, fy + 0.78, fz + 0.78], uv);
}

fn push_box(
    verts: &mut Vec<Vertex32>,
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
    verts: &mut Vec<Vertex32>,
    idxs: &mut Vec<u32>,
    corners: [[f32; 3]; 4],
    normal: [f32; 3],
    uv: (f32, f32, f32, f32),
) {
    let base = verts.len() as u32;
    let (u0, v0, u1, v1) = uv;
    let uvs = [[u0, v0], [u1, v0], [u1, v1], [u0, v1]];
    for i in 0..4 {
        verts.push(Vertex32 {
            pos: corners[i],
            normal,
            uv: uvs[i],
        });
    }
    idxs.extend_from_slice(&[base, base + 1, base + 2, base, base + 2, base + 3]);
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
        let total_indices: usize = meshes.iter().map(|m| m.indices.len()).sum();
        // 2 cubes = 12 faces total, minus 2 shared interior faces = 10 faces = 20 triangles = 60 indices
        assert_eq!(total_indices, 60);
    }

    #[test]
    fn routes_opaque_faces_into_all_four_baked_lighting_tiers() {
        let atlas = TextureAtlas::build(None, None).unwrap();
        let mut grid = SubchunkGrid::new(0, 0, 0, 0);
        grid.set(4, 4, 4, Some(BlockCell::cube(TileId::Stone as u16, RenderLayer::Opaque)));

        // Top neighbor (+Y): sunlit (sky=15, block=0) -> Opaque
        grid.set_light(4, 5, 4, 15, 0);
        // East neighbor (+X): warm torchlit interior (sky=4, block=12) -> OpaqueTorchlit
        grid.set_light(5, 4, 4, 4, 12);
        // West neighbor (-X): dark cave (sky=2, block=2) -> OpaqueDark
        grid.set_light(3, 4, 4, 2, 2);
        // Bottom neighbor (-Y): always shaded -> OpaqueShaded
        grid.set_light(4, 3, 4, 15, 0);

        let meshes = mesh_subchunk(&grid, &atlas);
        let layers: Vec<RenderLayer> = meshes.iter().map(|m| m.layer).collect();
        assert!(layers.contains(&RenderLayer::Opaque));
        assert!(layers.contains(&RenderLayer::OpaqueShaded));
        assert!(layers.contains(&RenderLayer::OpaqueTorchlit));
        assert!(layers.contains(&RenderLayer::OpaqueDark));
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
        // Explicit mask with 3 arms (+X bit 5, +Y bit 1, -Z bit 2) -> hub + 3 arms = 4 boxes * 36 indices = 144
        let mask = (1 << 5) | (1 << 1) | (1 << 2);
        grid.set(5, 5, 5, Some(BlockCell::conduit_masked(TileId::EuCable as u16, RenderLayer::EuPower, mask)));
        let meshes = mesh_subchunk(&grid, &atlas);
        assert_eq!(meshes.len(), 1);
        assert_eq!(meshes[0].indices.len(), 4 * 36);

        // Auto-connect (mask == 0) between 2 adjacent GT pipes -> each gets hub + 1 arm = 2 boxes each = 4 * 36 = 144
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

        // Machine front face uses distinct UV tile on facing direction (dir 3 = +Z)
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

        // Out-of-bounds grid queries are safe
        assert!(mgrid.get(-1, 0, 0).is_none());
        assert!(mgrid.get(16, 0, 0).is_none());
        assert_eq!(mgrid.get_light(-1, 16, 0), (15, 0));
    }
}
