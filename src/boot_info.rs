//! The boot-info contract between a boot loader and the kernel.
//!
//! The kernel entry point is `_start(boot_info: &'static mut bootloader::BootInfo)`.
//! Two loaders can call it:
//!
//! * `bootloader` 0.9 (the `cargo bootimage` path), which builds the struct
//!   itself, and
//! * the custom loader in `boot/`, whose `boot/handoff.asm` writes the same
//!   struct byte by byte at fixed offsets.
//!
//! The assembly cannot see the Rust definition, so the checks below pin every
//! size, offset and discriminant `boot/handoff.asm` hard-codes. If the vendored
//! crate or its features change, the kernel build fails here instead of the
//! custom boot breaking silently.
//!
//! The custom loader also passes what `BootInfo` has no slot for (display,
//! kernel and stack ranges, the raw E820 map) in an extension block
//! ([`BootInfoExt`]) at [`EXT_OFFSET`] in the same page, guarded by a magic
//! value. Under bootloader 0.9 the block is absent and [`ext`] returns `None`.

#![allow(dead_code)]

use bootloader::bootinfo::{MemoryMap, MemoryRegion, MemoryRegionType};
use bootloader::BootInfo;
use core::mem::{offset_of, size_of};

/// Where all physical memory is mapped: virtual = physical + this offset.
///
/// Must equal `PHYS_MAP_OFFSET` in `boot/lmode.asm` (first address of PML4
/// entry 256) and `physical-memory-offset` under
/// `[package.metadata.bootloader]` in `Cargo.toml`. The kernel still reads the
/// offset from the boot info; `memory::init` warns when it differs.
pub const PHYSICAL_MEMORY_OFFSET: u64 = 0xFFFF_8000_0000_0000;

/// Offset of the extension block inside the boot-info page (`BI_EXT_OFF`).
pub const EXT_OFFSET: usize = 0x800;
/// Magic at the start of the extension block (`BI_EXT_MAGIC`).
pub const EXT_MAGIC: u64 = u64::from_le_bytes(*b"MYOSBOOT");
/// Extension block version this kernel understands (`BI_EXT_VERSION`).
pub const EXT_VERSION: u32 = 1;
/// `BootInfoExt::display_kind`: 80x25-style VGA text buffer.
pub const DISPLAY_VGA_TEXT: u32 = 0;

const PAGE_SIZE: usize = 4096;

/// Extra boot information written by `boot/handoff.asm`.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct BootInfoExt {
    /// [`EXT_MAGIC`].
    pub magic: u64,
    /// [`EXT_VERSION`].
    pub version: u32,
    /// Size of this block in bytes as the loader wrote it.
    pub size: u32,
    /// Kind of display the loader left active ([`DISPLAY_VGA_TEXT`]).
    pub display_kind: u32,
    /// Text columns.
    pub display_cols: u16,
    /// Text rows.
    pub display_rows: u16,
    /// Physical address of the display buffer.
    pub display_buffer_phys: u64,
    /// Lowest physical address of the loaded kernel image.
    pub kernel_phys_start: u64,
    /// End of the loaded kernel image (exclusive).
    pub kernel_phys_end: u64,
    /// Physical address of the bottom of the boot stack.
    pub kernel_stack_phys_start: u64,
    /// Physical address of the top of the boot stack (exclusive).
    pub kernel_stack_phys_end: u64,
    /// Physical address of the raw BIOS E820 entries (24 bytes each).
    pub e820_phys_addr: u64,
    /// Number of raw E820 entries.
    pub e820_count: u32,
    /// Zero.
    pub reserved: u32,
}

// ---- Layout pinned for boot/handoff.asm (BI_* constants there) --------------

const _: () = assert!(size_of::<MemoryRegion>() == 24); // BI_ENTRY_SIZE
const _: () = assert!(size_of::<MemoryRegionType>() == 4);
const _: () = assert!(offset_of!(MemoryRegion, region_type) == 16);
const _: () = assert!(size_of::<MemoryMap>() == 0x608); // 64 entries + count
const _: () = assert!(offset_of!(BootInfo, memory_map) == 0);
const _: () = assert!(offset_of!(BootInfo, physical_memory_offset) == 0x608); // BI_PHYS_OFF
const _: () = assert!(size_of::<BootInfo>() == 0x630); // BI_SIZE

const _: () = assert!(MemoryRegionType::Usable as u32 == 0);
const _: () = assert!(MemoryRegionType::Reserved as u32 == 2);
const _: () = assert!(MemoryRegionType::AcpiReclaimable as u32 == 3);
const _: () = assert!(MemoryRegionType::AcpiNvs as u32 == 4);
const _: () = assert!(MemoryRegionType::BadMemory as u32 == 5);
const _: () = assert!(MemoryRegionType::Kernel as u32 == 6);
const _: () = assert!(MemoryRegionType::KernelStack as u32 == 7);
const _: () = assert!(MemoryRegionType::PageTable as u32 == 8);
const _: () = assert!(MemoryRegionType::Bootloader as u32 == 9);
const _: () = assert!(MemoryRegionType::FrameZero as u32 == 10);
const _: () = assert!(MemoryRegionType::Empty as u32 == 11);
const _: () = assert!(MemoryRegionType::BootInfo as u32 == 12);

const _: () = assert!(size_of::<BootInfoExt>() == 0x50); // BI_EXT_SIZE
const _: () = assert!(offset_of!(BootInfoExt, version) == 0x08);
const _: () = assert!(offset_of!(BootInfoExt, size) == 0x0C);
const _: () = assert!(offset_of!(BootInfoExt, display_kind) == 0x10);
const _: () = assert!(offset_of!(BootInfoExt, display_cols) == 0x14);
const _: () = assert!(offset_of!(BootInfoExt, display_rows) == 0x16);
const _: () = assert!(offset_of!(BootInfoExt, display_buffer_phys) == 0x18);
const _: () = assert!(offset_of!(BootInfoExt, kernel_phys_start) == 0x20);
const _: () = assert!(offset_of!(BootInfoExt, kernel_phys_end) == 0x28);
const _: () = assert!(offset_of!(BootInfoExt, kernel_stack_phys_start) == 0x30);
const _: () = assert!(offset_of!(BootInfoExt, kernel_stack_phys_end) == 0x38);
const _: () = assert!(offset_of!(BootInfoExt, e820_phys_addr) == 0x40);
const _: () = assert!(offset_of!(BootInfoExt, e820_count) == 0x48);
const _: () = assert!(EXT_OFFSET >= size_of::<BootInfo>());
const _: () = assert!(EXT_OFFSET + size_of::<BootInfoExt>() <= PAGE_SIZE);

/// Returns the extension block when the custom loader wrote one.
///
/// The block is only looked for when the boot info starts on a page boundary,
/// so that reading at [`EXT_OFFSET`] stays inside the page that holds the boot
/// info under either loader.
pub fn ext(boot_info: &BootInfo) -> Option<&'static BootInfoExt> {
    let base = boot_info as *const BootInfo as usize;
    if base % PAGE_SIZE != 0 {
        return None;
    }
    // SAFETY: `base` is page-aligned and mapped (it holds the boot info), and
    // the block ends before the end of that page (checked at compile time).
    // `BootInfoExt` is plain integers, so any bit pattern is a valid value.
    let ext = unsafe { &*((base + EXT_OFFSET) as *const BootInfoExt) };
    if ext.magic != EXT_MAGIC || ext.version != EXT_VERSION {
        return None;
    }
    Some(ext)
}

/// Prints what the loader handed over on the serial port.
///
/// This is the kernel-side proof of the handoff: it runs first thing in
/// `_start`, and the Boot check only shows serial output.
pub fn log(boot_info: &BootInfo) {
    let mut regions = 0usize;
    let mut usable_frames = 0u64;
    for region in boot_info.memory_map.iter() {
        regions += 1;
        if region.region_type == MemoryRegionType::Usable {
            usable_frames += region
                .range
                .end_frame_number
                .saturating_sub(region.range.start_frame_number);
        }
    }

    let ext = ext(boot_info);
    crate::serial_println!(
        "[kernel] boot info at {:#x} phys_offset={:#x} regions={} usable={} MiB loader={}",
        boot_info as *const BootInfo as usize,
        boot_info.physical_memory_offset,
        regions,
        usable_frames / 256,
        if ext.is_some() { "custom" } else { "bootloader" },
    );

    if let Some(ext) = ext {
        crate::serial_println!(
            "[kernel] boot info ext: display kind={} {}x{} at {:#x}, kernel {:#x}-{:#x}, stack {:#x}-{:#x}, e820 {} entries at {:#x}",
            ext.display_kind,
            ext.display_cols,
            ext.display_rows,
            ext.display_buffer_phys,
            ext.kernel_phys_start,
            ext.kernel_phys_end,
            ext.kernel_stack_phys_start,
            ext.kernel_stack_phys_end,
            ext.e820_count,
            ext.e820_phys_addr,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test_case]
    fn test_ext_magic() {
        assert_eq!(EXT_MAGIC.to_le_bytes(), *b"MYOSBOOT");
        // The value boot/handoff.asm spells out as BI_EXT_MAGIC.
        assert_eq!(EXT_MAGIC, 0x544F_4F42_534F_594D);
    }

    #[test_case]
    fn test_ext_offset_inside_page() {
        assert!(EXT_OFFSET >= size_of::<BootInfo>());
        assert!(EXT_OFFSET + size_of::<BootInfoExt>() <= PAGE_SIZE);
    }

    #[test_case]
    fn test_phys_offset_is_pml4_256() {
        assert_eq!((PHYSICAL_MEMORY_OFFSET >> 39) & 0x1FF, 256);
        // Canonical: bits 63..47 are all ones.
        assert_eq!(PHYSICAL_MEMORY_OFFSET >> 47, 0x1_FFFF);
    }

    #[test_case]
    fn test_ext_layout() {
        assert_eq!(size_of::<BootInfoExt>(), 0x50);
        assert_eq!(offset_of!(BootInfoExt, e820_count), 0x48);
    }
}
