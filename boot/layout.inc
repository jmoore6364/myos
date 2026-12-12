; =============================================================================
; boot/layout.inc - fixed memory / disk layout shared by every bootloader stage
; =============================================================================
;
; Single source of truth for the addresses the boot stories agree on. Include
; it from any boot/*.asm file:
;
;       %include "layout.inc"
;
; tools/build-boot.ps1 also parses this file (STAGE2_LBA, STAGE2_SECTORS,
; KERNEL_LBA, KERNEL_MAX_SECTORS) to lay out the disk image, so the constants
; it reads must stay plain `NAME equ <decimal or 0x-hex literal>` lines: no
; expressions and no digit separators on those four.
;
; Physical memory map (everything below 1 MiB unless noted):
;
;   0x0000_0500 - 0x0000_4FFF   free (BIOS data area ends at 0x4FF)
;   0x0000_5000 - 0x0000_5C07   E820 memory map (count + entries)
;   0x0000_6000 - 0x0000_6FFF   boot info handed to the kernel
;   0x0000_7000 - 0x0000_7BFF   stack (grows down from STACK_TOP)
;   0x0000_7C00 - 0x0000_7DFF   stage 1 (boot sector, loaded by the BIOS)
;   0x0000_7E00 - 0x0000_BDFF   stage 2 (STAGE2_SECTORS sectors)
;   0x0001_0000 - 0x0002_FFFF   page tables (PML4 first)
;   0x0010_0000 - ...           raw kernel ELF image as read from disk
;
; Disk layout (512-byte sectors, LBA):
;
;   LBA 0                       stage 1
;   LBA STAGE2_LBA ...          stage 2, STAGE2_SECTORS sectors
;   LBA KERNEL_LBA ...          kernel ELF, at most KERNEL_MAX_SECTORS sectors

%ifndef BOOT_LAYOUT_INC
%define BOOT_LAYOUT_INC

SECTOR_SIZE         equ 512

; ---- Stage 1 ----------------------------------------------------------------
STAGE1_LOAD_ADDR    equ 0x7C00      ; where the BIOS loads the boot sector

; ---- Stage 2 ----------------------------------------------------------------
; Stage 1 reads STAGE2_SECTORS sectors starting at LBA STAGE2_LBA to
; 0000:STAGE2_LOAD_ADDR and jumps there with DL = BIOS boot drive.
STAGE2_LOAD_ADDR    equ 0x7E00
STAGE2_LBA          equ 1
STAGE2_SECTORS      equ 32          ; 16 KiB; stage2.bin is padded to exactly this

; ---- Stack ------------------------------------------------------------------
; Real-mode SS:SP = 0000:STACK_TOP. Later modes may keep using it (ESP/RSP =
; STACK_TOP) until the kernel installs its own stack.
STACK_TOP           equ 0x7C00

; ---- E820 memory map --------------------------------------------------------
; dword at E820_COUNT_ADDR = number of valid entries, followed by the entries
; at E820_BUFFER_ADDR. Each entry is E820_ENTRY_SIZE bytes:
;   +0  qword base, +8 qword length, +16 dword type, +20 dword ACPI attributes
E820_COUNT_ADDR     equ 0x5000
E820_BUFFER_ADDR    equ 0x5008
E820_ENTRY_SIZE     equ 24
E820_MAX_ENTRIES    equ 128

; ---- Boot info --------------------------------------------------------------
; One 4 KiB page the handoff code fills in and passes to the kernel.
BOOT_INFO_ADDR      equ 0x6000
BOOT_INFO_SIZE      equ 0x1000

; ---- Page tables ------------------------------------------------------------
; Zeroed, page-aligned area for the long-mode page tables. The PML4 is the
; first page (CR3 = PAGE_TABLE_ADDR); the rest is handed out page by page.
PAGE_TABLE_ADDR     equ 0x10000
PAGE_TABLE_SIZE     equ 0x20000     ; 32 pages

; ---- Kernel image -----------------------------------------------------------
; tools/build-boot.ps1 appends the kernel ELF to the disk image at KERNEL_LBA.
; load_kernel reads it to KERNEL_LOAD_BUFFER (needs A20) and maps its segments.
KERNEL_LBA          equ 64
KERNEL_MAX_SECTORS  equ 32768       ; 16 MiB cap, checked by the build script
KERNEL_LOAD_BUFFER  equ 0x100000

; ---- GDT selectors ----------------------------------------------------------
; The GDT itself lives in pmode.asm; these selector values are the contract
; lmode.asm and handoff.asm rely on.
GDT_CODE32_SEL      equ 0x08        ; 32-bit flat code
GDT_DATA_SEL        equ 0x10        ; flat data (32- and 64-bit)
GDT_CODE64_SEL      equ 0x18        ; 64-bit code

%endif ; BOOT_LAYOUT_INC
