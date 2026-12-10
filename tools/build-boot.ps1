<#
.SYNOPSIS
    Assemble the custom bootloader (boot/) and build a raw, bootable disk image.

.DESCRIPTION
    Assembles boot/stage1.asm and boot/stage2.asm with NASM to flat binaries and
    writes a raw disk image under target/:

        sector 0                      stage 1 (boot sector, 512 bytes, 55 AA)
        sector STAGE2_LBA ...         stage 2 (STAGE2_SECTORS sectors)
        sector KERNEL_LBA ...         kernel ELF, appended when the file exists

    STAGE2_LBA, STAGE2_SECTORS, KERNEL_LBA and KERNEL_MAX_SECTORS are read from
    boot/layout.inc, so the image always matches what the loader expects.

    This does not touch the `cargo bootimage` path: the kernel still boots the
    old way through vendor/bootloader. See WINDOWS.md ("Custom bootloader").

.PARAMETER Kernel
    Kernel ELF to append at KERNEL_LBA. Defaults to
    target/x86_64-myos/debug/myos (or .../release/myos with -Release). If the
    file does not exist the image is built without a kernel.

.PARAMETER Out
    Output image path. Defaults to target/boot/myos-boot.img.

.PARAMETER Nasm
    Path to nasm. Defaults to $env:NASM, then `nasm` on PATH, then the usual
    Windows install directories.

.PARAMETER Release
    Use the release kernel ELF as the default -Kernel.

.PARAMETER NoKernel
    Never append a kernel, even if one has been built.

.EXAMPLE
    pwsh tools/build-boot.ps1
    qemu-system-x86_64 -drive format=raw,file=target/boot/myos-boot.img,snapshot=on -serial stdio
#>
[CmdletBinding()]
param(
    [string]$Kernel = "",
    [string]$Out = "",
    [string]$Nasm = "",
    [switch]$Release,
    [switch]$NoKernel
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$SectorSize = 512

function Fail([string]$Message) {
    [Console]::Error.WriteLine("build-boot: error: $Message")
    exit 1
}

function Find-Nasm([string]$Explicit) {
    if ($Explicit) {
        if (Test-Path -LiteralPath $Explicit -PathType Leaf) { return $Explicit }
        Fail "NASM not found at '$Explicit' (given with -Nasm)."
    }

    $candidates = @()
    if ($env:NASM) { $candidates += $env:NASM }

    $onPath = Get-Command nasm -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($onPath) { $candidates += $onPath.Path }

    # `choco install nasm` and the official installer do not always add NASM to
    # PATH, so also look in the directories they install to.
    $installRoots = @($env:ProgramFiles, ${env:ProgramFiles(x86)})
    if ($env:LOCALAPPDATA) { $installRoots += (Join-Path $env:LOCALAPPDATA "bin") }
    foreach ($root in $installRoots) {
        if ($root) { $candidates += (Join-Path (Join-Path $root "NASM") "nasm.exe") }
    }

    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }

    Fail ("the NASM assembler was not found. Install it (Windows: 'choco install nasm' or " +
        "'winget install NASM.NASM'; Linux: 'sudo apt install nasm'; macOS: 'brew install nasm'), " +
        "then either put nasm on PATH, set the NASM environment variable to the full path of " +
        "nasm.exe, or pass -Nasm <path>. See WINDOWS.md.")
}

# Reads `NAME equ <literal>` lines from layout.inc into a name -> Int64 table.
function Read-Layout([string]$Path) {
    $table = @{}
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s+equ\s+(0[xX][0-9A-Fa-f]+|[0-9]+)\s*(;.*)?$') {
            $text = $Matches[2]
            if ($text.Length -gt 2 -and $text.Substring(0, 2) -ieq "0x") {
                $table[$Matches[1]] = [Convert]::ToInt64($text.Substring(2), 16)
            } else {
                $table[$Matches[1]] = [Convert]::ToInt64($text, 10)
            }
        }
    }
    return $table
}

function Get-LayoutValue($Table, [string]$Name, [string]$Path) {
    if (-not $Table.ContainsKey($Name)) {
        Fail "'$Name' is not defined as a plain 'NAME equ <number>' line in $Path."
    }
    return [int64]$Table[$Name]
}

function Invoke-Assembler([string]$NasmExe, [string]$IncludeDir, [string]$Source, [string]$Output) {
    # NASM appends the include name directly to the -I value, so it must end
    # with a path separator.
    # Forward slashes only: a trailing backslash before the closing quote would
    # corrupt the command line when the path contains spaces.
    $include = ($IncludeDir.TrimEnd('\', '/') -replace '\\', '/') + '/'
    & $NasmExe -f bin -I $include -o $Output $Source
    if ($LASTEXITCODE -ne 0) {
        Fail "NASM failed to assemble $Source (exit code $LASTEXITCODE)."
    }
    if (-not (Test-Path -LiteralPath $Output -PathType Leaf)) {
        Fail "NASM reported success but did not produce $Output."
    }
}

# ---- Paths -------------------------------------------------------------------

$repoRoot = Split-Path -Parent $PSScriptRoot
$bootDir = Join-Path $repoRoot "boot"
$outDir = Join-Path (Join-Path $repoRoot "target") "boot"

$stage1Src = Join-Path $bootDir "stage1.asm"
$stage2Src = Join-Path $bootDir "stage2.asm"
$layoutPath = Join-Path $bootDir "layout.inc"
$stage1Bin = Join-Path $outDir "stage1.bin"
$stage2Bin = Join-Path $outDir "stage2.bin"

if (-not $Out) { $Out = Join-Path $outDir "myos-boot.img" }
if (-not $Kernel) {
    $profileDir = "debug"
    if ($Release) { $profileDir = "release" }
    $Kernel = Join-Path (Join-Path (Join-Path (Join-Path $repoRoot "target") "x86_64-myos") $profileDir) "myos"
}

# ---- Preconditions -----------------------------------------------------------

$nasmExe = Find-Nasm $Nasm

if (-not (Test-Path -LiteralPath $stage1Src -PathType Leaf)) {
    Fail ("boot/stage1.asm is missing ($stage1Src). The boot image needs a stage-1 boot sector " +
        "that loads stage 2; see the entry contract at the top of boot/stage2.asm.")
}
if (-not (Test-Path -LiteralPath $stage2Src -PathType Leaf)) {
    Fail "boot/stage2.asm is missing ($stage2Src)."
}
if (-not (Test-Path -LiteralPath $layoutPath -PathType Leaf)) {
    Fail "boot/layout.inc is missing ($layoutPath)."
}

$layout = Read-Layout $layoutPath
$stage2Lba = Get-LayoutValue $layout "STAGE2_LBA" $layoutPath
$stage2Sectors = Get-LayoutValue $layout "STAGE2_SECTORS" $layoutPath
$kernelLba = Get-LayoutValue $layout "KERNEL_LBA" $layoutPath
$kernelMaxSectors = Get-LayoutValue $layout "KERNEL_MAX_SECTORS" $layoutPath

if ($stage2Lba -lt 1) { Fail "STAGE2_LBA ($stage2Lba) must be at least 1: sector 0 is stage 1." }
if ($kernelLba -lt ($stage2Lba + $stage2Sectors)) {
    Fail ("KERNEL_LBA ($kernelLba) overlaps stage 2 (sectors $stage2Lba.." +
        "$($stage2Lba + $stage2Sectors - 1)). Fix boot/layout.inc.")
}

# ---- Assemble ----------------------------------------------------------------

New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$outParent = Split-Path -Parent $Out
if ($outParent) { New-Item -ItemType Directory -Force -Path $outParent | Out-Null }

Write-Host "build-boot: assembler  $nasmExe"
Invoke-Assembler $nasmExe $bootDir $stage1Src $stage1Bin
Invoke-Assembler $nasmExe $bootDir $stage2Src $stage2Bin

$stage1 = [System.IO.File]::ReadAllBytes($stage1Bin)
$stage2 = [System.IO.File]::ReadAllBytes($stage2Bin)

if ($stage1.Length -ne $SectorSize) {
    Fail "stage1.bin is $($stage1.Length) bytes; a boot sector must be exactly $SectorSize bytes."
}
if ($stage1[510] -ne 0x55 -or $stage1[511] -ne 0xAA) {
    Fail "stage1.bin does not end with the 55 AA boot signature, so the BIOS would not boot it."
}
if ($stage2.Length -eq 0) { Fail "stage2.bin is empty." }
if ($stage2.Length -gt ($stage2Sectors * $SectorSize)) {
    Fail ("stage2.bin is $($stage2.Length) bytes but only STAGE2_SECTORS=$stage2Sectors sectors " +
        "($($stage2Sectors * $SectorSize) bytes) are reserved. Raise STAGE2_SECTORS in boot/layout.inc.")
}

# ---- Kernel ------------------------------------------------------------------

$kernelPath = $null
if (-not $NoKernel -and (Test-Path -LiteralPath $Kernel -PathType Leaf)) {
    $kernelPath = (Resolve-Path -LiteralPath $Kernel).Path
    $kernelBytes = (Get-Item -LiteralPath $kernelPath).Length
    if ($kernelBytes -gt ($kernelMaxSectors * $SectorSize)) {
        Fail ("kernel $kernelPath is $kernelBytes bytes, more than KERNEL_MAX_SECTORS=$kernelMaxSectors " +
            "sectors ($($kernelMaxSectors * $SectorSize) bytes). Raise KERNEL_MAX_SECTORS in boot/layout.inc.")
    }
}

# ---- Write the image ---------------------------------------------------------

$image = [System.IO.File]::Open($Out, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
try {
    $image.Write($stage1, 0, $stage1.Length)

    $image.Position = $stage2Lba * $SectorSize
    $image.Write($stage2, 0, $stage2.Length)

    # Always extend to the kernel slot so the layout is the same with or
    # without a kernel (the gap is zero-filled).
    $image.SetLength($kernelLba * $SectorSize)

    if ($kernelPath) {
        $image.Position = $kernelLba * $SectorSize
        $kernelStream = [System.IO.File]::OpenRead($kernelPath)
        try { $kernelStream.CopyTo($image) } finally { $kernelStream.Dispose() }
    }

    # Round up to whole sectors.
    $remainder = $image.Length % $SectorSize
    if ($remainder -ne 0) { $image.SetLength($image.Length + ($SectorSize - $remainder)) }
    $imageBytes = $image.Length
} finally {
    $image.Dispose()
}

Write-Host "build-boot: stage 1    sector 0 ($($stage1.Length) bytes)"
Write-Host "build-boot: stage 2    sector $stage2Lba, $stage2Sectors sectors reserved ($($stage2.Length) bytes)"
if ($kernelPath) {
    Write-Host "build-boot: kernel     sector $kernelLba ($kernelBytes bytes) from $kernelPath"
} elseif ($NoKernel) {
    Write-Host "build-boot: kernel     not appended (-NoKernel)"
} else {
    Write-Host "build-boot: kernel     not appended ($Kernel does not exist; run 'cargo build' first to include it)"
}
Write-Host "build-boot: image      $Out ($imageBytes bytes)"
