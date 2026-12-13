//! Regional 4x8 tile perceptual hashing.
//!
//! Unlike a single global dHash (which falsely invalidates when the iOS status bar clock
//! changes or misses small dynamic text edits like an OTP or price), a 4x8 tile hash grid
//! masks out the status bar (row 0) by default and localizes exact screen mutations.

use crate::schema::NormalizedRect;

pub const GRID_COLS: usize = 4;
pub const GRID_ROWS: usize = 8;
pub const TILE_COUNT: usize = GRID_COLS * GRID_ROWS;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TileGridHash {
    pub tiles: [u64; TILE_COUNT],
}

impl TileGridHash {
    /// Computes a 4x8 tile perceptual hash grid from an 8-bit grayscale buffer.
    pub fn from_luma(width: usize, height: usize, luma: &[u8]) -> Option<Self> {
        if width < GRID_COLS * 9 || height < GRID_ROWS * 8 || luma.len() < width * height {
            return None;
        }
        let mut tiles = [0u64; TILE_COUNT];
        let tile_w = width / GRID_COLS;
        let tile_h = height / GRID_ROWS;

        for row in 0..GRID_ROWS {
            for col in 0..GRID_COLS {
                let x0 = col * tile_w;
                let y0 = row * tile_h;
                tiles[row * GRID_COLS + col] =
                    compute_tile_dhash(luma, width, x0, y0, tile_w, tile_h);
            }
        }
        Some(Self { tiles })
    }

    /// Computes a deterministic tile fingerprint from structured UI elements when raw pixels
    /// are unavailable (e.g. headless AX-only or intent snapshots).
    pub fn from_elements(elements: &[(NormalizedRect, &str)]) -> Self {
        let mut tiles = [0xcbf29ce484222325u64; TILE_COUNT];
        for (rect, label) in elements {
            let affected = tiles_overlapping(*rect);
            for idx in affected {
                let mut h = tiles[idx];
                for b in label.as_bytes() {
                    h ^= *b as u64;
                    h = h.wrapping_mul(0x100000001b3);
                }
                for coord in [rect.x1, rect.y1, rect.x2, rect.y2] {
                    h ^= coord as u64;
                    h = h.wrapping_mul(0x100000001b3);
                }
                tiles[idx] = h;
            }
        }
        Self { tiles }
    }

    /// Returns indices of tiles whose Hamming distance exceeds `max_bit_distance`.
    /// When `ignore_status_bar` is true, row 0 (tiles 0..4) is skipped.
    pub fn diff(&self, other: &Self, max_bit_distance: u32, ignore_status_bar: bool) -> Vec<usize> {
        let start = if ignore_status_bar { GRID_COLS } else { 0 };
        let mut changed = Vec::new();
        for idx in start..TILE_COUNT {
            let dist = (self.tiles[idx] ^ other.tiles[idx]).count_ones();
            if dist > max_bit_distance {
                changed.push(idx);
            }
        }
        changed
    }

    /// Anti-TOCTOU check: verifies that none of the tiles overlapping `target` mutated
    /// between observation and tap execution.
    pub fn target_region_stable(
        &self,
        current: &Self,
        target: NormalizedRect,
        max_bit_distance: u32,
    ) -> bool {
        for idx in tiles_overlapping(target) {
            let dist = (self.tiles[idx] ^ current.tiles[idx]).count_ones();
            if dist > max_bit_distance {
                return false;
            }
        }
        true
    }

    pub fn compact_fingerprint(&self, ignore_status_bar: bool) -> String {
        let start = if ignore_status_bar { GRID_COLS } else { 0 };
        let mut acc: u64 = 0xcbf29ce484222325;
        for idx in start..TILE_COUNT {
            acc ^= self.tiles[idx];
            acc = acc.wrapping_mul(0x100000001b3);
        }
        format!("tile4x8:{:016x}", acc)
    }
}

/// Maps a normalized 0..=1000 rect to all overlapping tile indices in the 4x8 grid.
pub fn tiles_overlapping(rect: NormalizedRect) -> Vec<usize> {
    let col_start = ((rect.x1 as usize * GRID_COLS) / 1001).min(GRID_COLS - 1);
    let col_end = ((rect.x2 as usize * GRID_COLS) / 1001).min(GRID_COLS - 1);
    let row_start = ((rect.y1 as usize * GRID_ROWS) / 1001).min(GRID_ROWS - 1);
    let row_end = ((rect.y2 as usize * GRID_ROWS) / 1001).min(GRID_ROWS - 1);

    let mut out = Vec::new();
    for r in row_start..=row_end {
        for c in col_start..=col_end {
            out.push(r * GRID_COLS + c);
        }
    }
    out
}

fn compute_tile_dhash(
    luma: &[u8],
    stride: usize,
    x0: usize,
    y0: usize,
    tile_w: usize,
    tile_h: usize,
) -> u64 {
    // Sample a 9x8 downscaled grid inside the tile, compare adjacent horizontal samples -> 64 bits.
    let mut samples = [0u16; 9 * 8];
    for sy in 0..8 {
        let py = y0 + (sy * tile_h) / 8;
        for sx in 0..9 {
            let px = x0 + (sx * tile_w) / 9;
            samples[sy * 9 + sx] = luma[py * stride + px] as u16;
        }
    }

    let mut hash: u64 = 0;
    let mut bit = 0;
    for sy in 0..8 {
        for sx in 0..8 {
            let left = samples[sy * 9 + sx];
            let right = samples[sy * 9 + sx + 1];
            if left > right {
                hash |= 1u64 << bit;
            }
            bit += 1;
        }
    }
    hash
}
