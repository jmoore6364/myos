//! On-device AI ("HAL"): the language model as a kernel-resident service (#28).
//!
//! Today this module owns the model **loading** path (weights + tokenizer pulled
//! off disk into the heap). The transformer engine (`forward()`), tokenizer, and
//! sampling land in follow-up sub-tasks; once they exist, `syscall_ai_query`
//! swaps its echo stub for `generate()` here. See AI_BACKEND.md and VISION.md.

pub mod loader;

use lazy_static::lazy_static;
use spin::Mutex;

pub use loader::ModelBlob;

lazy_static! {
    /// The loaded model, if a model drive was attached at boot. `None` on a
    /// normal boot — every AI path must tolerate that.
    pub static ref MODEL: Mutex<Option<ModelBlob>> = Mutex::new(None);
}

/// Attempt to load the model from the optional slave drive and report status.
pub fn init() {
    match loader::load_from_slave() {
        Ok(blob) => {
            crate::println!(
                "  AI model: loaded {} KiB weights + {} KiB tokenizer",
                blob.model.len() / 1024,
                blob.tokenizer.len() / 1024,
            );
            print_config(&blob);
            *MODEL.lock() = Some(blob);
        }
        Err(loader::LoadError::NoDrive) => {
            // Plain boot, no model attached: stay quiet.
        }
        Err(loader::LoadError::BadMagic) => {
            crate::println!("  AI model: slave drive present but not a MYAI image");
        }
        Err(loader::LoadError::Truncated) => {
            crate::println!("  AI model: image header/payload mismatch (corrupt?)");
        }
        Err(loader::LoadError::DiskError) => {
            crate::println!("  AI model: disk read error while loading");
        }
    }
}

/// Echo the llama2.c config header (first 7 i32) so a load can be confirmed
/// byte-exact at boot. This is a verification aid for the loader sub-task; the
/// real engine will parse these fields into a typed Config.
fn print_config(blob: &ModelBlob) {
    if blob.model.len() < 28 {
        crate::println!("  AI model: weights too small to hold a config header");
        return;
    }
    let f = |i: usize| {
        let mut b = [0u8; 4];
        b.copy_from_slice(&blob.model[i * 4..i * 4 + 4]);
        i32::from_le_bytes(b)
    };
    crate::println!(
        "    config: dim={} hidden={} layers={} heads={} kv_heads={} vocab={} seq_len={}",
        f(0), f(1), f(2), f(3), f(4), f(5), f(6),
    );

    // For small test images, echo the final 4 bytes. The builder writes a known
    // sentinel there, so this proves the *last* (partial) sector read correctly
    // — i.e. the multi-sector loop reassembled the payload in order.
    let n = blob.model.len();
    if n < 1024 * 1024 && n >= 4 {
        let tail = &blob.model[n - 4..];
        let v = u32::from_le_bytes([tail[0], tail[1], tail[2], tail[3]]);
        crate::println!("    tail sentinel: {:#010x}", v);
    }
}
