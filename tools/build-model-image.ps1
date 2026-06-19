<#
.SYNOPSIS
  Build a "MYAI" disk image carrying the AI model + tokenizer for MyOS (#28).

.DESCRIPTION
  Packs llama2.c-style model.bin / tokenizer.bin into a single raw image that
  MyOS reads off the primary ATA slave drive. Layout (little-endian):

    sector 0 : header { magic "MYAI", u32 version, u64 model_off, u64 model_len,
                        u64 tok_off, u64 tok_len }
    model_off: model.bin bytes        (sector-aligned, zero-padded)
    tok_off  : tokenizer.bin bytes    (sector-aligned, zero-padded)

  Attach the result to QEMU with:
    -drive format=raw,file=model.img,if=ide,index=1

.PARAMETER Model
  Path to model.bin (llama2.c weights).

.PARAMETER Tokenizer
  Path to tokenizer.bin.

.PARAMETER Out
  Output image path. Default: model.img in the current directory.

.PARAMETER Synthetic
  Ignore -Model/-Tokenizer and emit a tiny fake pair for smoke-testing the
  loader: a valid 7xi32 config header (dim=8,hidden=16,layers=1,heads=2,
  kv_heads=2,vocab=32,seq_len=16), padded across several sectors, with a
  0xDEADBEEF sentinel as the final 4 bytes of the model payload.
#>
param(
    [string]$Model,
    [string]$Tokenizer,
    [string]$Out = "model.img",
    [switch]$Synthetic
)

$ErrorActionPreference = "Stop"
$SECTOR = 512

function SectorPaddedLen([int]$n) {
    return [int]([math]::Ceiling($n / $SECTOR) * $SECTOR)
}

# NOTE: PowerShell variables are case-insensitive, so the local payload arrays
# must NOT be named $model/$tokenizer — those would alias the [string]-typed
# -Model/-Tokenizer parameters and get coerced to strings.
if ($Synthetic) {
    # --- synthetic model.bin: config header + filler + tail sentinel (3000 B) ---
    $modelBytes = [byte[]]::new(3000)
    $cfg = @(8, 16, 1, 2, 2, 32, 16)   # dim,hidden,layers,heads,kv_heads,vocab,seq_len
    for ($i = 0; $i -lt $cfg.Count; $i++) {
        [BitConverter]::GetBytes([int32]$cfg[$i]).CopyTo($modelBytes, $i * 4)
    }
    for ($i = 28; $i -lt ($modelBytes.Length - 4); $i++) { $modelBytes[$i] = [byte]($i % 251) }
    [BitConverter]::GetBytes([uint32]3735928559).CopyTo($modelBytes, $modelBytes.Length - 4)  # 0xDEADBEEF

    # --- synthetic tokenizer.bin: max_token_len + filler (1500 B) ---
    $tokBytes = [byte[]]::new(1500)
    [BitConverter]::GetBytes([int32]8).CopyTo($tokBytes, 0)
    for ($i = 4; $i -lt $tokBytes.Length; $i++) { $tokBytes[$i] = [byte]((($i * 7) + 3) % 251) }

    Write-Host "Synthetic: model=$($modelBytes.Length) B, tokenizer=$($tokBytes.Length) B"
}
else {
    if (-not $Model -or -not (Test-Path $Model))         { throw "model.bin not found: '$Model' (or use -Synthetic)" }
    if (-not $Tokenizer -or -not (Test-Path $Tokenizer)) { throw "tokenizer.bin not found: '$Tokenizer' (or use -Synthetic)" }
    $modelBytes = [System.IO.File]::ReadAllBytes((Resolve-Path $Model))
    $tokBytes   = [System.IO.File]::ReadAllBytes((Resolve-Path $Tokenizer))
    Write-Host "model=$($modelBytes.Length) B, tokenizer=$($tokBytes.Length) B"
}

# --- layout (payloads sector-aligned; zero-init image provides the padding) ---
$modelOff = $SECTOR
$tokOff   = $modelOff + (SectorPaddedLen $modelBytes.Length)
$total    = $tokOff + (SectorPaddedLen $tokBytes.Length)

$image = [byte[]]::new($total)

# header in sector 0
[System.Text.Encoding]::ASCII.GetBytes("MYAI").CopyTo($image, 0)
[BitConverter]::GetBytes([uint32]1).CopyTo($image, 4)
[BitConverter]::GetBytes([uint64]$modelOff).CopyTo($image, 8)
[BitConverter]::GetBytes([uint64]$modelBytes.Length).CopyTo($image, 16)
[BitConverter]::GetBytes([uint64]$tokOff).CopyTo($image, 24)
[BitConverter]::GetBytes([uint64]$tokBytes.Length).CopyTo($image, 32)

# payloads (the gap to the next sector boundary stays zero)
[Array]::Copy($modelBytes, 0, $image, $modelOff, $modelBytes.Length)
[Array]::Copy($tokBytes,   0, $image, $tokOff,   $tokBytes.Length)

$outPath = Join-Path (Get-Location) $Out
[System.IO.File]::WriteAllBytes($outPath, $image)
Write-Host ("Wrote {0} ({1} bytes): model_off={2} model_len={3} tok_off={4} tok_len={5}" -f `
    $Out, $total, $modelOff, $modelBytes.Length, $tokOff, $tokBytes.Length)
