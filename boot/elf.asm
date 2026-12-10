; =============================================================================
; boot/elf.asm - load the kernel ELF image and map its segments      [STUB]
; =============================================================================
;
; Label:    load_kernel
; Called:   from lmode.asm with `call`, in 64-bit long mode (bits 64).
;
; Contract:
;   In:     long mode, interrupts off, RSP valid, low memory and
;           KERNEL_LOAD_BUFFER identity-mapped, CR3 = PAGE_TABLE_ADDR.
;           No BIOS is available any more.
;   Does:   - read the kernel ELF64 file from disk, starting at LBA KERNEL_LBA
;             (at most KERNEL_MAX_SECTORS sectors), into KERNEL_LOAD_BUFFER
;           - validate the ELF header (magic, 64-bit, x86-64, executable)
;           - map every PT_LOAD segment at its virtual address with the
;             segment's permissions, zero-filling .bss (p_memsz > p_filesz),
;             taking extra page-table pages from the PAGE_TABLE_ADDR area
;           - on any error print a message (SERIAL_PRINT64) and halt
;   Out:    RAX = kernel entry point (e_entry), then `ret`.
;   Keeps:  RSP, RBX, RBP, R12-R15 (SysV callee-saved registers).
;
; The stub prints a marker on the serial port and returns RAX = 0, which
; kernel_handoff must treat as "no kernel loaded".

bits 64

load_kernel:
        SERIAL_PRINT64 "[boot] elf: load_kernel is a stub - no kernel loaded", 13, 10
        xor     eax, eax
        ret
