; =============================================================================
; boot/pmode.asm - switch from real mode to 32-bit protected mode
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
;           - prove 32-bit code runs: write "PM32" to VGA text memory at
;             0xB8000 and print a line on the serial port
;   Out:    `jmp enter_long_mode` in 32-bit protected mode, paging off.
;
; The protected-mode switch itself only needs the null, 32-bit code and data
; descriptors. The 64-bit code descriptor is included here as well because
; layout.inc promises GDT_CODE64_SEL to lmode.asm; it is unused until then.
;
; Global labels defined here: enter_protected_mode, gdt_start, gdt_code32,
; gdt_data, gdt_code64, gdt_end, gdt_descriptor.

VGA_TEXT_ADDR       equ 0xB8000     ; colour text mode buffer (char, attribute)
VGA_ATTR_WHITE      equ 0x0F        ; bright white on black

bits 16

enter_protected_mode:
        SERIAL_PRINT16 "[boot] pmode: loading GDT, switching to protected mode", 13, 10

        cli                             ; no IDT from here on

        ; DS = 0 and stage 2 is assembled with org STAGE2_LOAD_ADDR, so the
        ; label is the descriptor's real-mode offset. The GDT sits below
        ; 64 KiB, so the 24-bit base a 16-bit lgdt loads is enough.
        lgdt    [gdt_descriptor]

        mov     eax, cr0
        or      eax, 1                  ; CR0.PE
        mov     cr0, eax

        ; Far jump: loads CS with the 32-bit code selector and flushes the
        ; prefetch queue. A 16-bit offset is enough (stage 2 ends below 64 KiB).
        jmp     GDT_CODE32_SEL:.pm32

bits 32

.pm32:
        mov     ax, GDT_DATA_SEL
        mov     ds, ax
        mov     es, ax
        mov     fs, ax
        mov     gs, ax
        mov     ss, ax
        mov     esp, STACK_TOP
        cld

        ; Proof of 32-bit mode: 0xB8000 is not reachable through DS = 0 with
        ; a 16-bit offset. Each cell is character (low byte) + attribute.
        mov     dword [VGA_TEXT_ADDR],     ('P') | (VGA_ATTR_WHITE << 8) | ('M' << 16) | (VGA_ATTR_WHITE << 24)
        mov     dword [VGA_TEXT_ADDR + 4], ('3') | (VGA_ATTR_WHITE << 8) | ('2' << 16) | (VGA_ATTR_WHITE << 24)

        ; Needs the stack set up above (the macro uses push/call).
        SERIAL_PRINT32 "[boot] pmode: in 32-bit protected mode", 13, 10

        jmp     enter_long_mode

; ---- Global Descriptor Table ------------------------------------------------
; Data only, placed after the final jmp so it is never executed.
;
; Each descriptor: limit 15:0, base 15:0, base 23:16, access, flags + limit
; 19:16, base 31:24. Base 0 and limit 0xFFFFF with 4 KiB granularity = flat
; 4 GiB. Access 0x9A = present, ring 0, code, readable; 0x92 = present,
; ring 0, data, writable. Flags 0xC = 4 KiB granularity + 32-bit default
; size; 0xA = 4 KiB granularity + long mode (L) with D clear.

        align   8, db 0
gdt_start:
        dq      0                       ; 0x00  null descriptor
gdt_code32:                             ; 0x08  GDT_CODE32_SEL
        dw      0xFFFF, 0x0000
        db      0x00, 0x9A, 0xCF, 0x00
gdt_data:                               ; 0x10  GDT_DATA_SEL
        dw      0xFFFF, 0x0000
        db      0x00, 0x92, 0xCF, 0x00
gdt_code64:                             ; 0x18  GDT_CODE64_SEL
        dw      0xFFFF, 0x0000
        db      0x00, 0x9A, 0xAF, 0x00
gdt_end:

gdt_descriptor:
        dw      gdt_end - gdt_start - 1 ; limit = size - 1
        dd      gdt_start               ; linear base address

; Build-time check that the table matches the selectors in layout.inc. Each
; pair emits no bytes when the offset equals the selector; on a mismatch one
; of the two counts is negative and NASM stops with "TIMES value is negative"
; (label differences cannot be tested with %if, which runs before assembly).
        times (gdt_code32 - gdt_start) - GDT_CODE32_SEL db 0
        times GDT_CODE32_SEL - (gdt_code32 - gdt_start) db 0
        times (gdt_data - gdt_start) - GDT_DATA_SEL db 0
        times GDT_DATA_SEL - (gdt_data - gdt_start) db 0
        times (gdt_code64 - gdt_start) - GDT_CODE64_SEL db 0
        times GDT_CODE64_SEL - (gdt_code64 - gdt_start) db 0
