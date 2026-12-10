; =============================================================================
; boot/lmode.asm - switch from protected mode to 64-bit long mode    [STUB]
; =============================================================================
;
; Label:    enter_long_mode
; Reached:  from pmode.asm with `jmp`, in 32-bit protected mode (bits 32).
;           Never returns.
;
; Contract:
;   In:     flat 32-bit segments (CS = GDT_CODE32_SEL, data = GDT_DATA_SEL),
;           ESP = STACK_TOP, interrupts off, paging off, A20 enabled.
;   Does:   - check CPUID for long-mode support; if missing, print a message
;             (SERIAL_PRINT32) and halt
;           - zero PAGE_TABLE_ADDR .. +PAGE_TABLE_SIZE and build page tables
;             there (PML4 = first page) that identity-map at least the low
;             memory the loader runs in and KERNEL_LOAD_BUFFER
;           - set CR4.PAE, load CR3, set EFER.LME, set CR0.PG
;           - far-jump through GDT_CODE64_SEL to 64-bit code (`bits 64`)
;           - reload data segments, set RSP = STACK_TOP
;   Out:    in long mode:
;               call load_kernel        ; elf.asm, returns RAX = kernel entry
;               jmp  kernel_handoff     ; handoff.asm, RAX passed through
;
; The stub prints a marker on the serial port and halts in protected mode.

bits 32

enter_long_mode:
        SERIAL_PRINT32 "[boot] lmode: enter_long_mode is a stub - halting", 13, 10
        cli
.halt:
        hlt
        jmp     .halt
