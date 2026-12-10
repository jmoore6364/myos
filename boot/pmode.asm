; =============================================================================
; boot/pmode.asm - switch from real mode to 32-bit protected mode    [STUB]
; =============================================================================
;
; Label:    enter_protected_mode
; Reached:  from stage2.asm with `jmp`, in real mode (bits 16). Never returns.
;
; Contract:
;   In:     DS = ES = SS = 0, SP valid, interrupts enabled, A20 enabled,
;           E820 map stored (see layout.inc).
;   Does:   - `cli` (and leave interrupts off: there is no IDT from here on)
;           - load a GDT whose selectors match layout.inc:
;                 GDT_CODE32_SEL (0x08)  32-bit flat code
;                 GDT_DATA_SEL   (0x10)  flat data
;                 GDT_CODE64_SEL (0x18)  64-bit code (used by lmode.asm)
;           - set CR0.PE and far-jump to 32-bit code (switch to `bits 32`)
;           - load DS/ES/FS/GS/SS with GDT_DATA_SEL, set ESP = STACK_TOP
;   Out:    `jmp enter_long_mode` in 32-bit protected mode, paging off.
;
; The stub prints a marker on the serial port and halts in real mode.

bits 16

enter_protected_mode:
        SERIAL_PRINT16 "[boot] pmode: enter_protected_mode is a stub - halting", 13, 10
        cli
.halt:
        hlt
        jmp     .halt
