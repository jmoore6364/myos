//! SentencePiece-style byte-level BPE tokenizer (#28), ported from llama2.c.
//!
//! Reads the stock `tokenizer.bin`: an i32 `max_token_length`, then `vocab_size`
//! entries of `{ f32 score, i32 len, [u8; len] bytes }`. `encode` reproduces
//! run.c's greedy-merge BPE; `decode` handles the leading-space convention and
//! `<0xNN>` byte-fallback tokens.

use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;

/// Llama vocab places <unk>,<s>,</s> at ids 0,1,2 and the 256 raw-byte tokens at
/// ids 3..259, so a literal byte `b` maps to token id `b + 3`.
const BYTE_TOKEN_OFFSET: usize = 3;
/// Beginning-of-sequence token id (also used as the story delimiter / stop).
pub const BOS: usize = 1;

pub struct Tokenizer {
    vocab: Vec<String>,
    scores: Vec<f32>,
    /// Reverse map (piece -> id) for merge lookups. First id wins on duplicates.
    lookup: BTreeMap<String, usize>,
}

impl Tokenizer {
    pub fn new(bytes: &[u8], vocab_size: usize) -> Option<Tokenizer> {
        let mut off = 0usize;
        let rd_i32 = |b: &[u8], o: usize| i32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]]);

        if bytes.len() < 4 {
            return None;
        }
        let _max_token_length = rd_i32(bytes, off);
        off += 4;

        let mut vocab = Vec::with_capacity(vocab_size);
        let mut scores = Vec::with_capacity(vocab_size);
        let mut lookup = BTreeMap::new();

        for id in 0..vocab_size {
            if off + 8 > bytes.len() {
                return None;
            }
            let score = f32::from_le_bytes([bytes[off], bytes[off + 1], bytes[off + 2], bytes[off + 3]]);
            off += 4;
            let len = rd_i32(bytes, off) as usize;
            off += 4;
            if off + len > bytes.len() {
                return None;
            }
            // Pieces may contain raw (non-UTF-8) bytes; keep them lossily as a key
            // but that's fine — encode only matches on exact UTF-8 codepoints.
            let piece = String::from_utf8_lossy(&bytes[off..off + len]).into_owned();
            off += len;
            lookup.entry(piece.clone()).or_insert(id);
            vocab.push(piece);
            scores.push(score);
        }

        Some(Tokenizer { vocab, scores, lookup })
    }

    /// Encode `text` into token ids. `bos` prepends the BOS token; llama2.c also
    /// adds a "dummy prefix" space before the first real piece.
    pub fn encode(&self, text: &str, bos: bool) -> Vec<usize> {
        let mut tokens: Vec<usize> = Vec::new();
        if bos {
            tokens.push(BOS);
        }

        // dummy prefix: a leading space token, matching the reference encoder
        if !text.is_empty() {
            if let Some(&id) = self.lookup.get(" ") {
                tokens.push(id);
            }
        }

        // seed with per-codepoint tokens, falling back to raw bytes
        let mut buf = [0u8; 4];
        for ch in text.chars() {
            let s = ch.encode_utf8(&mut buf);
            if let Some(&id) = self.lookup.get(s) {
                tokens.push(id);
            } else {
                for &b in s.as_bytes() {
                    tokens.push(b as usize + BYTE_TOKEN_OFFSET);
                }
            }
        }

        // greedily merge the best-scoring adjacent pair until none can merge
        loop {
            let mut best_score = f32::NEG_INFINITY;
            let mut best_id: Option<usize> = None;
            let mut best_idx: Option<usize> = None;

            for i in 0..tokens.len().saturating_sub(1) {
                let mut merged = self.vocab[tokens[i]].clone();
                merged.push_str(&self.vocab[tokens[i + 1]]);
                if let Some(&id) = self.lookup.get(&merged) {
                    if self.scores[id] > best_score {
                        best_score = self.scores[id];
                        best_id = Some(id);
                        best_idx = Some(i);
                    }
                }
            }

            match (best_idx, best_id) {
                (Some(i), Some(id)) => {
                    tokens[i] = id;
                    tokens.remove(i + 1);
                }
                _ => break,
            }
        }

        tokens
    }

    /// Append the bytes that `token` decodes to (given the previous token) to `out`.
    pub fn decode(&self, prev: usize, token: usize, out: &mut Vec<u8>) {
        let piece = match self.vocab.get(token) {
            Some(p) => p,
            None => return,
        };

        // raw byte-fallback token "<0xNN>" -> the single byte NN
        if let Some(b) = parse_byte_piece(piece) {
            out.push(b);
            return;
        }

        // SentencePiece strips the leading space that follows BOS
        let bytes = piece.as_bytes();
        let start = if prev == BOS && bytes.first() == Some(&b' ') { 1 } else { 0 };
        out.extend_from_slice(&bytes[start..]);
    }
}

/// Parse a "<0xNN>" byte token into its raw byte value.
fn parse_byte_piece(piece: &str) -> Option<u8> {
    let b = piece.as_bytes();
    if b.len() == 6 && &b[0..3] == b"<0x" && b[5] == b'>' {
        u8::from_str_radix(&piece[3..5], 16).ok()
    } else {
        None
    }
}
