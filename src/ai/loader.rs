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
//! verbatim so the engine (model.rs) can consume them unchanged.

use alloc::vec;
use alloc::vec::Vec;
use crate::ata;

/// Container magic: the ASCII bytes `MYAI`.
const MAGIC: &[u8; 4] = b"MYAI";

const SECTOR_SIZE: usize = 512;

/// A heap byte buffer guaranteed to be 4-byte aligned, so it can be reinterpreted
/// as `&[f32]`. A plain `Vec<u8>` only has alignment 1, which would make the f32
/// weight views undefined behaviour. Backed by a `Vec<u32>` (alignment 4).
pub struct AlignedBytes {
    words: Vec<u32>,
    byte_len: usize,
}

impl AlignedBytes {
    /// Allocate a zeroed, 4-byte-aligned buffer of `byte_len` bytes.
    pub fn zeroed(byte_len: usize) -> Self {
        let words = byte_len.div_ceil(4);
        AlignedBytes { words: vec![0u32; words], byte_len }
    }

    pub fn len(&self) -> usize {
        self.byte_len
    }

    pub fn as_bytes(&self) -> &[u8] {
        // SAFETY: words holds at least byte_len bytes; u32 -> u8 view is always valid.
        unsafe { core::slice::from_raw_parts(self.words.as_ptr() as *const u8, self.byte_len) }
    }

    fn as_mut_bytes(&mut self) -> &mut [u8] {
        // SAFETY: as above; exclusive borrow guarantees no aliasing.
        unsafe { core::slice::from_raw_parts_mut(self.words.as_mut_ptr() as *mut u8, self.byte_len) }
    }

    /// View the buffer as f32 (length = byte_len / 4). Alignment is guaranteed by
    /// the u32 backing store.
    pub fn as_f32(&self) -> &[f32] {
        // SAFETY: 4-byte aligned (u32 backing), and f32 has the same size/align as u32.
        unsafe { core::slice::from_raw_parts(self.words.as_ptr() as *const f32, self.byte_len / 4) }
    }
}

/// The model weights + tokenizer, loaded into the kernel heap.
pub struct ModelBlob {
    /// Raw llama2.c `model.bin` bytes (7xi32 header + fp32 weight tensors),
    /// in a 4-byte-aligned buffer so the engine can view it as `&[f32]`.
    pub model: AlignedBytes,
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

    let mut model = AlignedBytes::zeroed(model_len as usize);
    read_payload(model_offset, model.as_mut_bytes())?;

    let mut tokenizer = vec![0u8; tok_len as usize];
    read_payload(tok_offset, &mut tokenizer)?;

    Ok(ModelBlob { model, tokenizer })
}

/// Fill `dst` from a sector-aligned `byte_offset` on the slave drive.
fn read_payload(byte_offset: u64, dst: &mut [u8]) -> Result<(), LoadError> {
    // The builder always sector-aligns payloads; bail rather than mis-read.
    if byte_offset % SECTOR_SIZE as u64 != 0 {
        return Err(LoadError::Truncated);
    }

    let start_lba = (byte_offset / SECTOR_SIZE as u64) as u32;
    let mut sector = [0u8; SECTOR_SIZE];
    let mut written = 0usize;
    let mut lba = start_lba;

    while written < dst.len() {
        ata::read_sector_slave(lba, &mut sector).map_err(|_| LoadError::DiskError)?;
        let take = core::cmp::min(SECTOR_SIZE, dst.len() - written);
        dst[written..written + take].copy_from_slice(&sector[..take]);
        written += take;
        lba += 1;
    }

    Ok(())
}

fn read_u64(buf: &[u8], at: usize) -> u64 {
    let mut b = [0u8; 8];
    b.copy_from_slice(&buf[at..at + 8]);
    u64::from_le_bytes(b)
}
