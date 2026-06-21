//! The transformer itself: a `no_std` port of Karpathy's llama2.c forward pass (#28).
//!
//! This is a faithful translation of `run.c` (Llama-2 architecture: RMSNorm,
//! RoPE, grouped-query attention, SwiGLU MLP) operating on the raw fp32 weights
//! loaded from disk. All math is plain f32 array work — no SIMD, no quantization
//! — so it runs even on the kernel's soft-float build (slowly; that's expected
//! for v0, see AI_BACKEND.md "Risks").

use alloc::vec;
use alloc::vec::Vec;
use libm::{cosf, expf, powf, sinf, sqrtf};

/// Hyperparameters, parsed from the 7xi32 `model.bin` header.
pub struct Config {
    pub dim: usize,
    pub hidden_dim: usize,
    pub n_layers: usize,
    pub n_heads: usize,
    pub n_kv_heads: usize,
    pub vocab_size: usize,
    pub seq_len: usize,
    /// dim / n_heads
    pub head_size: usize,
    /// (dim * n_kv_heads) / n_heads — width of the K/V projections.
    pub kv_dim: usize,
    /// True when the classifier shares the token-embedding table (llama2.c packs
    /// this as the sign of vocab_size in the header).
    pub shared_weights: bool,
}

impl Config {
    pub fn from_header(bytes: &[u8]) -> Option<Config> {
        if bytes.len() < 28 {
            return None;
        }
        let rd = |i: usize| {
            i32::from_le_bytes([bytes[i * 4], bytes[i * 4 + 1], bytes[i * 4 + 2], bytes[i * 4 + 3]])
        };
        let dim = rd(0) as usize;
        let hidden_dim = rd(1) as usize;
        let n_layers = rd(2) as usize;
        let n_heads = rd(3) as usize;
        let n_kv_heads = rd(4) as usize;
        let vocab_raw = rd(5);
        let seq_len = rd(6) as usize;

        if dim == 0 || n_heads == 0 || n_kv_heads == 0 {
            return None;
        }
        Some(Config {
            dim,
            hidden_dim,
            n_layers,
            n_heads,
            n_kv_heads,
            vocab_size: vocab_raw.unsigned_abs() as usize,
            seq_len,
            head_size: dim / n_heads,
            kv_dim: (dim * n_kv_heads) / n_heads,
            shared_weights: vocab_raw > 0,
        })
    }
}

/// Borrowed views into the fp32 weight blob, sliced in llama2.c order.
pub struct Weights<'a> {
    token_embedding_table: &'a [f32], // (vocab, dim)
    rms_att_weight: &'a [f32],        // (layer, dim)
    wq: &'a [f32],                    // (layer, dim, n_heads*head_size)
    wk: &'a [f32],                    // (layer, dim, n_kv_heads*head_size)
    wv: &'a [f32],                    // (layer, dim, n_kv_heads*head_size)
    wo: &'a [f32],                    // (layer, n_heads*head_size, dim)
    rms_ffn_weight: &'a [f32],        // (layer, dim)
    w1: &'a [f32],                    // (layer, hidden_dim, dim)
    w2: &'a [f32],                    // (layer, dim, hidden_dim)
    w3: &'a [f32],                    // (layer, hidden_dim, dim)
    rms_final_weight: &'a [f32],      // (dim)
    wcls: &'a [f32],                  // (vocab, dim)
}

fn take<'a>(data: &'a [f32], pos: &mut usize, n: usize) -> &'a [f32] {
    let s = &data[*pos..*pos + n];
    *pos += n;
    s
}

impl<'a> Weights<'a> {
    /// Map the weight blob. `data` is the whole model viewed as f32; the first 7
    /// slots are the (i32) header, so weights start at index 7.
    pub fn map(c: &Config, data: &'a [f32]) -> Weights<'a> {
        let head_size = c.head_size;
        let mut p = 7usize;
        let token_embedding_table = take(data, &mut p, c.vocab_size * c.dim);
        let rms_att_weight = take(data, &mut p, c.n_layers * c.dim);
        let wq = take(data, &mut p, c.n_layers * c.dim * (c.n_heads * head_size));
        let wk = take(data, &mut p, c.n_layers * c.dim * (c.n_kv_heads * head_size));
        let wv = take(data, &mut p, c.n_layers * c.dim * (c.n_kv_heads * head_size));
        let wo = take(data, &mut p, c.n_layers * (c.n_heads * head_size) * c.dim);
        let rms_ffn_weight = take(data, &mut p, c.n_layers * c.dim);
        let w1 = take(data, &mut p, c.n_layers * c.dim * c.hidden_dim);
        let w2 = take(data, &mut p, c.n_layers * c.hidden_dim * c.dim);
        let w3 = take(data, &mut p, c.n_layers * c.dim * c.hidden_dim);
        let rms_final_weight = take(data, &mut p, c.dim);
        // Skip the legacy RoPE frequency tables; run.c recomputes RoPE on the fly.
        let _ = take(data, &mut p, c.seq_len * head_size / 2); // freq_cis_real
        let _ = take(data, &mut p, c.seq_len * head_size / 2); // freq_cis_imag
        let wcls = if c.shared_weights {
            token_embedding_table
        } else {
            &data[p..p + c.vocab_size * c.dim]
        };

        Weights {
            token_embedding_table,
            rms_att_weight,
            wq,
            wk,
            wv,
            wo,
            rms_ffn_weight,
            w1,
            w2,
            w3,
            rms_final_weight,
            wcls,
        }
    }
}

/// Scratch buffers + KV cache for one generation run.
pub struct RunState {
    x: Vec<f32>,           // dim — residual stream
    xb: Vec<f32>,          // dim — scratch
    xb2: Vec<f32>,         // dim — scratch
    hb: Vec<f32>,          // hidden_dim — MLP scratch
    hb2: Vec<f32>,         // hidden_dim — MLP scratch
    q: Vec<f32>,           // dim — query
    att: Vec<f32>,         // n_heads * seq_len — attention scores
    pub logits: Vec<f32>,  // vocab — output
    key_cache: Vec<f32>,   // layer * seq_len * kv_dim
    value_cache: Vec<f32>, // layer * seq_len * kv_dim
}

impl RunState {
    pub fn new(c: &Config) -> RunState {
        RunState {
            x: vec![0.0; c.dim],
            xb: vec![0.0; c.dim],
            xb2: vec![0.0; c.dim],
            hb: vec![0.0; c.hidden_dim],
            hb2: vec![0.0; c.hidden_dim],
            q: vec![0.0; c.dim],
            att: vec![0.0; c.n_heads * c.seq_len],
            logits: vec![0.0; c.vocab_size],
            key_cache: vec![0.0; c.n_layers * c.seq_len * c.kv_dim],
            value_cache: vec![0.0; c.n_layers * c.seq_len * c.kv_dim],
        }
    }
}

fn rmsnorm(out: &mut [f32], x: &[f32], weight: &[f32]) {
    let n = x.len();
    let mut ss = 0.0f32;
    for j in 0..n {
        ss += x[j] * x[j];
    }
    ss = 1.0 / sqrtf(ss / n as f32 + 1e-5);
    for j in 0..n {
        out[j] = weight[j] * (ss * x[j]);
    }
}

fn rmsnorm_inplace(x: &mut [f32], weight: &[f32]) {
    let n = x.len();
    let mut ss = 0.0f32;
    for j in 0..n {
        ss += x[j] * x[j];
    }
    ss = 1.0 / sqrtf(ss / n as f32 + 1e-5);
    for j in 0..n {
        x[j] = weight[j] * (ss * x[j]);
    }
}

fn softmax(x: &mut [f32]) {
    let mut max = x[0];
    for &v in x.iter() {
        if v > max {
            max = v;
        }
    }
    let mut sum = 0.0f32;
    for v in x.iter_mut() {
        *v = expf(*v - max);
        sum += *v;
    }
    for v in x.iter_mut() {
        *v /= sum;
    }
}

/// out[i] = sum_j w[i*n + j] * x[j]; w is a (d, n) row-major matrix.
fn matmul(out: &mut [f32], x: &[f32], w: &[f32], n: usize, d: usize) {
    for i in 0..d {
        let row = &w[i * n..i * n + n];
        let mut val = 0.0f32;
        for j in 0..n {
            val += row[j] * x[j];
        }
        out[i] = val;
    }
}

/// One decode step: run the transformer for `token` at position `pos`, leaving
/// the next-token distribution in `state.logits`.
pub fn forward(c: &Config, w: &Weights, s: &mut RunState, token: usize, pos: usize) {
    let dim = c.dim;
    let kv_dim = c.kv_dim;
    let kv_mul = c.n_heads / c.n_kv_heads;
    let hidden_dim = c.hidden_dim;
    let head_size = c.head_size;
    let sqrt_hs = sqrtf(head_size as f32);

    // seed the residual stream with the token embedding
    s.x.copy_from_slice(&w.token_embedding_table[token * dim..token * dim + dim]);

    for l in 0..c.n_layers {
        let loff = l * c.seq_len * kv_dim;

        // --- attention ---
        rmsnorm(&mut s.xb, &s.x, &w.rms_att_weight[l * dim..l * dim + dim]);

        // q, k, v projections (k/v written straight into the cache at this pos)
        matmul(&mut s.q, &s.xb, &w.wq[l * dim * dim..l * dim * dim + dim * dim], dim, dim);
        let kvoff = loff + pos * kv_dim;
        {
            let kdst = &mut s.key_cache[kvoff..kvoff + kv_dim];
            matmul(kdst, &s.xb, &w.wk[l * dim * kv_dim..l * dim * kv_dim + kv_dim * dim], dim, kv_dim);
        }
        {
            let vdst = &mut s.value_cache[kvoff..kvoff + kv_dim];
            matmul(vdst, &s.xb, &w.wv[l * dim * kv_dim..l * dim * kv_dim + kv_dim * dim], dim, kv_dim);
        }

        // RoPE: rotate q (all dims) and k (first kv_dim dims) in 2-wide pairs
        let mut i = 0;
        while i < dim {
            let head_dim = i % head_size;
            let freq = 1.0 / powf(10000.0, head_dim as f32 / head_size as f32);
            let val = pos as f32 * freq;
            let fcr = cosf(val);
            let fci = sinf(val);
            let rotn = if i < kv_dim { 2 } else { 1 };
            for vsel in 0..rotn {
                if vsel == 0 {
                    let v0 = s.q[i];
                    let v1 = s.q[i + 1];
                    s.q[i] = v0 * fcr - v1 * fci;
                    s.q[i + 1] = v0 * fci + v1 * fcr;
                } else {
                    let v0 = s.key_cache[kvoff + i];
                    let v1 = s.key_cache[kvoff + i + 1];
                    s.key_cache[kvoff + i] = v0 * fcr - v1 * fci;
                    s.key_cache[kvoff + i + 1] = v0 * fci + v1 * fcr;
                }
            }
            i += 2;
        }

        // multi-head attention
        for h in 0..c.n_heads {
            let qoff = h * head_size;
            let attoff = h * c.seq_len;
            let kv_head = (h / kv_mul) * head_size;

            for t in 0..=pos {
                let koff = loff + t * kv_dim + kv_head;
                let mut score = 0.0f32;
                for j in 0..head_size {
                    score += s.q[qoff + j] * s.key_cache[koff + j];
                }
                s.att[attoff + t] = score / sqrt_hs;
            }
            softmax(&mut s.att[attoff..=attoff + pos]);

            for j in 0..head_size {
                s.xb[qoff + j] = 0.0;
            }
            for t in 0..=pos {
                let voff = loff + t * kv_dim + kv_head;
                let a = s.att[attoff + t];
                for j in 0..head_size {
                    s.xb[qoff + j] += a * s.value_cache[voff + j];
                }
            }
        }

        // output projection + residual
        matmul(&mut s.xb2, &s.xb, &w.wo[l * dim * dim..l * dim * dim + dim * dim], dim, dim);
        for j in 0..dim {
            s.x[j] += s.xb2[j];
        }

        // --- feed-forward (SwiGLU) ---
        rmsnorm(&mut s.xb, &s.x, &w.rms_ffn_weight[l * dim..l * dim + dim]);
        let lw = l * dim * hidden_dim;
        matmul(&mut s.hb, &s.xb, &w.w1[lw..lw + hidden_dim * dim], dim, hidden_dim);
        matmul(&mut s.hb2, &s.xb, &w.w3[lw..lw + hidden_dim * dim], dim, hidden_dim);
        for j in 0..hidden_dim {
            let v = s.hb[j];
            s.hb[j] = (v * (1.0 / (1.0 + expf(-v)))) * s.hb2[j]; // SiLU(v) * w3·x
        }
        matmul(&mut s.xb, &s.hb, &w.w2[lw..lw + dim * hidden_dim], hidden_dim, dim);
        for j in 0..dim {
            s.x[j] += s.xb[j];
        }
    }

    // final norm + classifier
    rmsnorm_inplace(&mut s.x, w.rms_final_weight);
    matmul(&mut s.logits, &s.x, w.wcls, dim, c.vocab_size);
}

/// Greedy next token (temperature 0). Deterministic — good for tests/demos.
pub fn argmax(v: &[f32]) -> usize {
    let mut best = 0usize;
    let mut best_val = v[0];
    for (i, &val) in v.iter().enumerate().skip(1) {
        if val > best_val {
            best_val = val;
            best = i;
        }
    }
    best
}
