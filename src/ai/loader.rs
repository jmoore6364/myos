//! Loads the AI model + tokenizer from disk into heap buffers (#28).
//!
//! The model (TinyStories `stories15M` is ~58 MiB fp32) is far too big for the
//! 2 MB boot disk, so it rides on a **separate drive** attached as the primary
//! ATA slave (QEMU `-drive ...,if=ide,index=1`). Both files are packed into one
//! raw image with a tiny header so we only need a single extra drive instead of
//! standing up the secondary ATA bus.
//!
//! ## On-disk container layout ("MYAI")
//!
//! Sector 0 holds a little-endian header; the two payloads follow at
//! sector-aligned offsets:
//!
//! | off | type     | field         |
//! |-----|----------|---------------|
//! | 0   | [u8; 4]  | magic `MYAI`  |
//! | 4   | u32      | version (= 1) |
//! | 8   | u64      | model_offset  |
//! | 16  | u64      | model_len     |
//! | 24  | u64      | tok_offset    |
//! | 32  | u64      | tok_len       |
//!
//! The image is produced by `tools/build-model-image.ps1`. The two payloads are
//! the stock llama2.c `model.bin` / `tokenizer.bin` (see AI_BACKEND.md), stored
//! verbatim so the engine port (#28 core) can consume them unchanged.

use alloc::vec::Vec;
use crate::ata;

/// Container magic: the ASCII bytes `MYAI`.
const MAGIC: &[u8; 4] = b"MYAI";

const SECTOR_SIZE: usize = 512;

/// The model weights + tokenizer, loaded into the kernel heap.
pub struct ModelBlob {
    /// Raw llama2.c `model.bin` bytes (header + fp32 weight tensors).
    pub model: Vec<u8>,
    /// Raw llama2.c `tokenizer.bin` bytes.
    pub tokenizer: Vec<u8>,
}

/// Why a load attempt produced no model. Most are benign (no drive attached).
pub enum LoadError {
    /// No slave drive is present — the normal case on a plain boot.
    NoDrive,
    /// A drive is present but doesn't carry a MYAI container.
    BadMagic,
    /// Header advertises a payload the drive can't satisfy (corrupt image).
    Truncated,
    /// A sector read failed mid-way.
    DiskError,
}

/// Read the MYAI container off the primary slave drive into heap buffers.
pub fn load_from_slave() -> Result<ModelBlob, LoadError> {
    // Cheap presence check before we touch the bus.
    ata::slave_info().ok_or(LoadError::NoDrive)?;

    let mut header = [0u8; SECTOR_SIZE];
    ata::read_sector_slave(0, &mut header).map_err(|_| LoadError::DiskError)?;

    if &header[0..4] != MAGIC {
        return Err(LoadError::BadMagic);
    }

    let model_offset = read_u64(&header, 8);
    let model_len = read_u64(&header, 16);
    let tok_offset = read_u64(&header, 24);
    let tok_len = read_u64(&header, 32);

    let model = read_range(model_offset, model_len)?;
    let tokenizer = read_range(tok_offset, tok_len)?;

    Ok(ModelBlob { model, tokenizer })
}

/// Read `len` bytes starting at a sector-aligned `byte_offset` into a heap Vec.
fn read_range(byte_offset: u64, len: u64) -> Result<Vec<u8>, LoadError> {
    // The builder always sector-aligns payloads; bail rather than mis-read.
    if byte_offset % SECTOR_SIZE as u64 != 0 {
        return Err(LoadError::Truncated);
    }

    let len = len as usize;
    let start_lba = (byte_offset / SECTOR_SIZE as u64) as u32;
    let sector_count = len.div_ceil(SECTOR_SIZE);

    let mut out = Vec::with_capacity(len);
    let mut sector = [0u8; SECTOR_SIZE];
    for i in 0..sector_count {
        ata::read_sector_slave(start_lba + i as u32, &mut sector)
            .map_err(|_| LoadError::DiskError)?;
        let remaining = len - out.len();
        let take = core::cmp::min(SECTOR_SIZE, remaining);
        out.extend_from_slice(&sector[..take]);
    }

    if out.len() != len {
        return Err(LoadError::Truncated);
    }
    Ok(out)
}

fn read_u64(buf: &[u8], at: usize) -> u64 {
    let mut b = [0u8; 8];
    b.copy_from_slice(&buf[at..at + 8]);
    u64::from_le_bytes(b)
}
