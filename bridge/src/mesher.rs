use crate::atlas::{TextureAtlas, TileId};
use crate::protocol::{RenderLayer, SubchunkMesh, Vertex32};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BlockCell {
    pub tile_top: u16,
    pub tile_side: u16,
    pub tile_bottom: u16,
    pub layer: RenderLayer,
    /// Thin conduit/pipe style (renders core + connection arms instead of full 1x1x1 cube)
    pub is_conduit: bool,
}

impl BlockCell {
    pub const AIR: Option<BlockCell> = None;

    pub fn cube(tile: u16, layer: RenderLayer) -> Self {
        Self {
            tile_top: tile,
            tile_side: tile,
            tile_bottom: tile,
            layer,
            is_conduit: false,
        }
    }

    pub fn grass() -> Self {
        Self {
            tile_top: TileId::GrassTop as u16,
            tile_side: TileId::GrassSide as u16,
            tile_bottom: TileId::Dirt as u16,
            layer: RenderLayer::Opaque,
            is_conduit: false,
        }
    }

    pub fn conduit(tile: u16, layer: RenderLayer) -> Self {
        Self {
            tile_top: tile,
            tile_side: tile,
            tile_bottom: tile,
            layer,
            is_conduit: true,
        }
    }

    #[inline]
    pub fn is_opaque_occluder(&self) -> bool {
        !self.is_conduit
            && matches!(
                self.layer,
                RenderLayer::Opaque | RenderLayer::EuPower | RenderLayer::Ae2Network
            )
    }
}

/// 16x16x16 subchunk block grid indexed as `y * 256 + z * 16 + x`.
pub struct SubchunkGrid {
    pub dim: i32,
    pub cx: i32,
    pub cy: i32,
    pub cz: i32,
    pub cells: Vec<Option<BlockCell>>,
}

impl SubchunkGrid {
    pub fn new(dim: i32, cx: i32, cy: i32, cz: i32) -> Self {
        Self {
            dim,
            cx,
            cy,
            cz,
            cells: vec![None; 16 * 16 * 16],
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
    pub fn get(&self, x: i32, y: i32, z: i32) -> Option<BlockCell> {
        if !(0..16).contains(&x) || !(0..16).contains(&y) || !(0..16).contains(&z) {
            return None;
        }
        self.cells[Self::idx(x as usize, y as usize, z as usize)]
    }
}

/// Compiles a 16x16x16 subchunk into per-layer face-culled meshes (with procedural conduit arms).
pub fn mesh_subchunk(grid: &SubchunkGrid, atlas: &TextureAtlas) -> Vec<SubchunkMesh> {
    let mut layer_verts: [Vec<Vertex32>; 6] = Default::default();
    let mut layer_idxs: [Vec<u32>; 6] = Default::default();

    for y in 0..16i32 {
        for z in 0..16i32 {
            for x in 0..16i32 {
                let Some(cell) = grid.get(x, y, z) else {
                    continue;
                };
                let li = cell.layer as usize;
                let verts = &mut layer_verts[li];
                let idxs = &mut layer_idxs[li];

                if cell.is_conduit {
                    emit_conduit(grid, x, y, z, cell, atlas, verts, idxs);
                    continue;
                }

                let fx = x as f32;
                let fy = y as f32;
                let fz = z as f32;

                // 6 cardinal faces: (+Y, -Y, +X, -X, +Z, -Z)
                let neighbors: [([i32; 3], [f32; 3], u16, [[f32; 3]; 4]); 6] = [
                    // +Y (Top)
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
                    // -Y (Bottom)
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
                    // +X (East)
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
                    // -X (West)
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
                    // +Z (South)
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
                    // -Z (North)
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

                for (off, normal, tile, corners) in neighbors {
                    let nb = grid.get(x + off[0], y + off[1], z + off[2]);
                    let occluded = match nb {
                        Some(n) if cell.layer == RenderLayer::Translucent => n.layer == RenderLayer::Translucent || n.is_opaque_occluder(),
                        Some(n) => n.is_opaque_occluder(),
                        None => false,
                    };
                    if !occluded {
                        push_quad(verts, idxs, corners, normal, atlas.tile_uv(tile));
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

fn emit_conduit(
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
    let r = 0.22f32;
    let cx = x as f32 + 0.5;
    let cy = y as f32 + 0.5;
    let cz = z as f32 + 0.5;

    // Center hub
    push_box(verts, idxs, [cx - r, cy - r, cz - r], [cx + r, cy + r, cz + r], uv);

    // Connect to neighboring conduits or machines on the same infrastructure layer
    let connects = |nx: i32, ny: i32, nz: i32| -> bool {
        match grid.get(nx, ny, nz) {
            Some(n) => n.layer == cell.layer || (n.is_conduit && n.layer == cell.layer),
            None => false,
        }
    };

    if connects(x + 1, y, z) {
        push_box(verts, idxs, [cx + r, cy - r, cz - r], [x as f32 + 1.0, cy + r, cz + r], uv);
    }
    if connects(x - 1, y, z) {
        push_box(verts, idxs, [x as f32, cy - r, cz - r], [cx - r, cy + r, cz + r], uv);
    }
    if connects(x, y + 1, z) {
        push_box(verts, idxs, [cx - r, cy + r, cz - r], [cx + r, y as f32 + 1.0, cz + r], uv);
    }
    if connects(x, y - 1, z) {
        push_box(verts, idxs, [cx - r, y as f32, cz - r], [cx + r, cy - r, cz + r], uv);
    }
    if connects(x, y, z + 1) {
        push_box(verts, idxs, [cx - r, cy - r, cz + r], [cx + r, cy + r, z as f32 + 1.0], uv);
    }
    if connects(x, y, z - 1) {
        push_box(verts, idxs, [cx - r, cy - r, z as f32], [cx + r, cy + r, cz - r], uv);
    }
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
    // +Y
    push_quad(verts, idxs, [[x0, y1, z1], [x1, y1, z1], [x1, y1, z0], [x0, y1, z0]], [0.0, 1.0, 0.0], uv);
    // -Y
    push_quad(verts, idxs, [[x0, y0, z0], [x1, y0, z0], [x1, y0, z1], [x0, y0, z1]], [0.0, -1.0, 0.0], uv);
    // +X
    push_quad(verts, idxs, [[x1, y0, z1], [x1, y0, z0], [x1, y1, z0], [x1, y1, z1]], [1.0, 0.0, 0.0], uv);
    // -X
    push_quad(verts, idxs, [[x0, y0, z0], [x0, y0, z1], [x0, y1, z1], [x0, y1, z0]], [-1.0, 0.0, 0.0], uv);
    // +Z
    push_quad(verts, idxs, [[x0, y0, z1], [x1, y0, z1], [x1, y1, z1], [x0, y1, z1]], [0.0, 0.0, 1.0], uv);
    // -Z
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
        let atlas = TextureAtlas::build(None).unwrap();
        let mut grid = SubchunkGrid::new(0, 0, 0, 0);
        grid.set(4, 4, 4, Some(BlockCell::cube(TileId::Stone as u16, RenderLayer::Opaque)));
        grid.set(5, 4, 4, Some(BlockCell::cube(TileId::Stone as u16, RenderLayer::Opaque)));
        let meshes = mesh_subchunk(&grid, &atlas);
        assert_eq!(meshes.len(), 1);
        // 2 cubes = 12 faces total, minus 2 shared interior faces = 10 faces = 20 triangles = 60 indices
        assert_eq!(meshes[0].indices.len(), 60);
    }
}
