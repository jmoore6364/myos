; =============================================================================
; boot/handoff.asm - build the boot info and jump into the kernel    [STUB]
; =============================================================================
;
; Label:    kernel_handoff
; Reached:  from lmode.asm with `jmp`, in 64-bit long mode (bits 64).
;           Never returns.
;
; Contract:
;   In:     RAX = kernel entry point returned by load_kernel (0 = none),
;           kernel segments mapped, E820 map at E820_BUFFER_ADDR with its
;           count at E820_COUNT_ADDR, interrupts off.
;   Does:   - if RAX is 0, print a message (SERIAL_PRINT64) and halt
;           - fill in the boot info at BOOT_INFO_ADDR (BOOT_INFO_SIZE bytes)
;             in the layout the kernel's entry point expects (memory map
;             derived from the E820 entries, physical-memory offset, ...)
;           - set up whatever mappings and stack the kernel entry requires
;   Out:    jumps to the kernel entry with RDI = pointer to the boot info
;           (SysV first argument, as `entry_point!` expects) and a valid,
;           16-byte-aligned kernel stack.
;
; The stub prints a marker on the serial port and halts.

bits 64

kernel_handoff:
        SERIAL_PRINT64 "[boot] handoff: kernel_handoff is a stub - halting", 13, 10
        cli
.halt:
        hlt
        jmp     .halt
