//! On-device AI ("HAL"): the language model as a kernel-resident service (#28).
//!
//! - `loader`    — pulls the weights + tokenizer off disk into the heap.
//! - `model`     — the llama2.c transformer forward pass.
//! - `tokenizer` — SentencePiece BPE encode/decode.
//!
//! `generate()` ties them together; `syscall_ai_query` calls into it so the LLM
//! is reachable as a kernel primitive. See AI_BACKEND.md and VISION.md.

pub mod loader;
pub mod model;
pub mod tokenizer;

use alloc::string::String;
use alloc::vec::Vec;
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

/// Is a model loaded and ready to generate?
pub fn is_ready() -> bool {
    MODEL.lock().is_some()
}

/// Core greedy (temperature-0) decode loop. Calls `emit` with the raw bytes of
/// each decoded token as it is produced — buffered or streamed by the caller.
/// Returns Err(reason) if no usable model is loaded.
fn run<F: FnMut(&[u8])>(prompt: &str, max_tokens: usize, mut emit: F) -> Result<(), &'static str> {
    let guard = MODEL.lock();
    let blob = guard.as_ref().ok_or("no model loaded")?;

    let cfg = model::Config::from_header(blob.model.as_bytes()).ok_or("bad model header")?;
    let weights = model::Weights::map(&cfg, blob.model.as_f32());
    let tok = tokenizer::Tokenizer::new(&blob.tokenizer, cfg.vocab_size).ok_or("bad tokenizer")?;

    let prompt_tokens = tok.encode(prompt, true); // bos = true
    if prompt_tokens.is_empty() {
        return Err("empty prompt");
    }

    let mut state = model::RunState::new(&cfg);
    let steps = max_tokens.min(cfg.seq_len);
    let mut piece: Vec<u8> = Vec::new();

    let mut token = prompt_tokens[0];
    let mut pos = 0usize;
    while pos < steps {
        model::forward(&cfg, &weights, &mut state, token, pos);

        let next = if pos + 1 < prompt_tokens.len() {
            prompt_tokens[pos + 1] // still consuming the prompt
        } else {
            model::argmax(&state.logits) // free generation
        };
        pos += 1;

        // BOS (id 1) delimits stories; treat it as end-of-stream.
        if next == tokenizer::BOS {
            break;
        }
        piece.clear();
        tok.decode(token, next, &mut piece);
        emit(&piece);
        token = next;
    }

    Ok(())
}

/// Generate a continuation of `prompt`, up to `max_tokens` new tokens, returned
/// as a string. The text includes the prompt (the decoder emits prompt tokens as
/// it primes the KV cache), matching llama2.c. Returns a short `[ai: ...]` error
/// string if no model is loaded. Used by `syscall_ai_query`.
pub fn generate(prompt: &str, max_tokens: usize) -> String {
    let mut out: Vec<u8> = Vec::new();
    match run(prompt, max_tokens, |bytes| out.extend_from_slice(bytes)) {
        Ok(()) => String::from_utf8_lossy(&out).into_owned(),
        Err(reason) => alloc::format!("[ai: {}]", reason),
    }
}

/// Generate and stream each token straight to the console as it is produced.
/// Better for an interactive demo on the slow soft-float build: you watch HAL
/// "type" rather than waiting for the whole completion. Returns token count.
pub fn generate_streaming(prompt: &str, max_tokens: usize) {
    let result = run(prompt, max_tokens, |bytes| {
        crate::print!("{}", core::str::from_utf8(bytes).unwrap_or("\u{fffd}"));
    });
    if let Err(reason) = result {
        crate::print!("[ai: {}]", reason);
    }
}

/// Echo the llama2.c config header so a load can be confirmed byte-exact at boot.
fn print_config(blob: &ModelBlob) {
    let bytes = blob.model.as_bytes();
    if bytes.len() < 28 {
        crate::println!("  AI model: weights too small to hold a config header");
        return;
    }
    let f = |i: usize| i32::from_le_bytes([bytes[i * 4], bytes[i * 4 + 1], bytes[i * 4 + 2], bytes[i * 4 + 3]]);
    crate::println!(
        "    config: dim={} hidden={} layers={} heads={} kv_heads={} vocab={} seq_len={}",
        f(0), f(1), f(2), f(3), f(4), f(5), f(6),
    );

    // For small test images, echo the final 4 bytes (the builder writes a known
    // sentinel there) to prove the multi-sector read reassembled in order.
    let n = bytes.len();
    if n < 1024 * 1024 && n >= 4 {
        let v = u32::from_le_bytes([bytes[n - 4], bytes[n - 3], bytes[n - 2], bytes[n - 1]]);
        crate::println!("    tail sentinel: {:#010x}", v);
    }
}
