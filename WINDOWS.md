# Running MyOS on Windows (native)

This guide gets MyOS building and booting in **QEMU on Windows**, without WSL.
Everything the kernel needs to compile on a current Rust nightly is already
wired into the repo (a vendored, patched bootloader and the right cargo flags) —
you only need to install the toolchain below.

> Prefer WSL/Linux? The same steps work there; just install the Linux packages
> instead. See the main [README](README.md).

---

## 1. Prerequisites

### a) Rust (nightly, via rustup)

MyOS requires the **nightly** toolchain plus the `rust-src` and
`llvm-tools-preview` components (to build the custom bare-metal target).

If you installed Rust through Chocolatey/Scoop as a single *stable* toolchain,
remove it first — it has no `rustup` and cannot switch to nightly:

```powershell
choco uninstall rust -y          # only if you installed Rust via Chocolatey
```

Install rustup (per-user, no admin required). If it complains about an existing
Rust on PATH, set the skip-check variable shown below:

```powershell
$env:TEMP | Out-Null
Invoke-WebRequest https://static.rust-lang.org/rustup/dist/x86_64-pc-windows-msvc/rustup-init.exe -OutFile "$env:TEMP\rustup-init.exe"
$env:RUSTUP_INIT_SKIP_PATH_CHECK = "yes"   # only if it detects an existing Rust
& "$env:TEMP\rustup-init.exe" -y --default-toolchain nightly --profile minimal -c rust-src -c llvm-tools-preview
```

Then restart your shell (or prepend Cargo's bin dir for the current session):

```powershell
$env:PATH = "$env:USERPROFILE\.cargo\bin;$env:PATH"
rustc --version    # should print a nightly build
```

The repo's `rust-toolchain.toml` pins `channel = "nightly"` and lists the
required components, so rustup auto-selects the correct toolchain when you build
inside the project directory.

### b) The MSVC linker (Visual Studio Build Tools)

Building host tooling on `x86_64-pc-windows-msvc` needs the MSVC linker.
Install **Visual Studio 2022** (Community is fine) or the standalone
**Build Tools for Visual Studio** with the *Desktop development with C++*
workload. Modern `rustc` locates `link.exe` automatically — you do **not** need
to launch a "Developer" prompt.

### c) `bootimage`

```powershell
cargo install bootimage
```

### d) QEMU

Install QEMU (e.g. `choco install qemu`) and make sure
`qemu-system-x86_64.exe` is on your `PATH` (the default install dir is
`C:\Program Files\qemu`). Verify:

```powershell
qemu-system-x86_64 --version
```

---

## 2. Build

From the repo root:

```powershell
cargo bootimage
```

This produces the bootable image at:

```
target\x86_64-myos\debug\bootimage-myos.bin
```

No environment variables or extra flags are needed — `.cargo/config.toml`
already sets `build-std`, the custom target, and `json-target-spec = true`.

## 3. Run

```powershell
# Easiest:
cargo run

# Or launch QEMU directly:
qemu-system-x86_64 -drive format=raw,file=target/x86_64-myos/debug/bootimage-myos.bin,snapshot=on -m 512M
```

A QEMU window titled **MyOS** opens and boots to the interactive shell:

```
✓ Kernel initialized successfully!
Welcome to MyOS - The AI-Powered Operating System
Type 'help' for available commands
>
```

Click the window and type `help` to get started.

> **`snapshot=on` is required.** On QEMU 7+/11 the boot image size is not a
> multiple of the host disk's request alignment, so QEMU refuses to open it
> read-write and exits immediately with
> *"Image size is not a multiple of request alignment"*. `snapshot=on` routes
> writes to a throwaway overlay (the `.bin` is opened read-only), which fixes it.
> Disk writes inside the OS are therefore **not** persisted between runs.

### Running with the AI model (#28)

The on-device model is too big for the 2 MB boot disk, so it rides on a second
drive attached as the primary ATA **slave**. Build the image, then boot with it:

```powershell
# Tiny synthetic image to smoke-test the loader (no model download needed):
pwsh tools/build-model-image.ps1 -Synthetic -Out model.img

# ...or pack the real llama2.c files (see AI_BACKEND.md):
pwsh tools/build-model-image.ps1 -Model model.bin -Tokenizer tokenizer.bin -Out model.img

qemu-system-x86_64 `
  -drive format=raw,file=target/x86_64-myos/debug/bootimage-myos.bin,snapshot=on `
  -drive format=raw,file=model.img,if=ide,index=1,snapshot=on `
  -m 512M
```

On boot you'll see `AI model: loaded <N> KiB weights + <N> KiB tokenizer`. Without
the drive, MyOS boots normally and simply skips AI loading.

---

## 4. What the repo already patches for you

Upstream `bootloader 0.9.x` predates several Rust changes and no longer builds
on current nightly. Rather than pinning an ancient nightly (which then breaks the
`x86_64` crate), MyOS vendors a patched copy at **`vendor/bootloader/`**, wired
in via `[patch.crates-io]` in `Cargo.toml`. The patches:

| File | Change | Why |
|------|--------|-----|
| `x86_64-bootloader.json` | `"64"`/`"32"` → numbers `64`/`32` | nightly rejects string-typed numeric target fields |
| `x86_64-bootloader.json` | added `"rustc-abi": "x86-softfloat"` | required to enable `+soft-float` on x86_64 |
| `x86_64-bootloader.json` | updated `data-layout` to the modern LLVM string | LLVM rejects a data-layout that differs from its default |
| `src/main.rs` | removed `#[no_mangle]` on the panic handler | nightly forbids `#[no_mangle]` on internal lang items |

`.cargo/config.toml` adds `json-target-spec = true` so JSON target specs are
accepted without a command-line flag.

---

## 5. Troubleshooting

| Symptom | Fix |
|---------|-----|
| `rustup` not found, only stable `cargo` | You have a non-rustup Rust (e.g. Chocolatey). Uninstall it and install rustup — see §1a. |
| `error: ... requires -Zjson-target-spec` | You're building outside the repo or lost `.cargo/config.toml`. The flag lives there. |
| `error loading target specification: ... invalid type: string "64"` | The vendored bootloader patch is missing/reverted. Restore `vendor/bootloader/x86_64-bootloader.json`. |
| `linker 'link.exe' not found` | Install the VS Build Tools "Desktop development with C++" workload (§1b). |
| QEMU exits instantly, empty screen | Missing `snapshot=on` — see §3. |
| Boots then faults `SEGMENT NOT PRESENT` at "Enabling interrupts" | An old build before the IRQ-mask fix. Rebuild from current source. |
| Freezes at "Created 3 tasks" | An old build before the scheduler `try_lock` fix. Rebuild from current source. |

---

## 6. Optional: VirtualBox / real hardware

The same `bootimage-myos.bin` is a raw bootable disk image; see the main
[README](README.md#on-real-hardware-usb-boot) for VDI conversion and USB notes.
