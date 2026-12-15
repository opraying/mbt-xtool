//! Bake formats the guest compiler writes.
//!
//! These are the constants this crate actually emits. The full wire table lives
//! in `contracts/spec` and `moonbit/spec`; hosts read that, not this module.
//! Values match `contracts/spec/spec.ts` (pak, img, tileset, font atlas, PSM).

pub const TEX_MAX_DIM: u32 = 512;

pub mod psm {
    pub const PSM_5650: u32 = 0;
    pub const PSM_4444: u32 = 2;
    pub const PSM_8888: u32 = 3;
}

pub mod img {
    /// Bilinear sampling. The default is nearest.
    pub const FLAG_LINEAR: u8 = 2;
}

pub mod pak {
    pub const MAGIC: u32 = 0x4b504344; // 'DCPK' LE
    pub const VERSION: u16 = 1;
    pub const HEADER_SIZE: usize = 32;
    pub const ENTRY_SIZE: usize = 24;
    pub const ALIGN: usize = 16;
    pub const FNV1A_OFFSET_BASIS: u32 = 0x811c9dc5;
    pub const FNV1A_PRIME: u32 = 0x01000193;
}

pub mod tileset {
    pub const MAGIC: u32 = 0x53544b50; // 'PKTS' LE
    pub const VERSION: u16 = 1;
    pub const HEADER_SIZE: usize = 32;
    pub const DIR_ENTRY_SIZE: usize = 8;
    pub const ABSENT: u32 = 0xffffffff;
    pub const FLAG_RLE: u16 = 1;
}

pub mod font_atlas {
    pub const MAGIC: u32 = 0x41464344; // 'DCFA' LE
    pub const VERSION: u16 = 3;
    pub const HEADER_SIZE: usize = 16;
    pub const CMAP_ENTRY_SIZE: usize = 8;
    pub const FLAG_BOLD: u8 = 1;
}
