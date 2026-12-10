; =============================================================================
; boot/stage2.asm - stage-2 loader entry (real mode) and story chain
; =============================================================================
;
; Assembled with NASM as a flat binary (see tools/build-boot.ps1):
;
;       nasm -f bin -I boot/ -o target/boot/stage2.bin boot/stage2.asm
;
; Entry contract (what stage 1 must provide):
;   - real mode, loaded at 0000:STAGE2_LOAD_ADDR (STAGE2_SECTORS sectors read
;     from LBA STAGE2_LBA), execution starts at the first byte
;   - DL = BIOS boot drive
;
; Control flow - each step lives in its own file and is reached only through
; the fixed label named here, so a story can fill in its file without touching
; anyone else's:
;
;   stage2_entry                    (this file, real mode)
;     call a20_enable               a20.asm      real mode, returns
;     call e820_collect             e820.asm     real mode, returns
;     jmp  enter_protected_mode     pmode.asm    16 -> 32 bit, never returns
;       jmp  enter_long_mode        lmode.asm    32 -> 64 bit, never returns
;         call load_kernel          elf.asm      long mode, returns RAX = entry
;         jmp  kernel_handoff       handoff.asm  long mode, never returns
;
; Every file sets its own `bits`. Shared addresses come from layout.inc and
; serial output helpers from serial.inc.

%include "layout.inc"
%include "serial.inc"       ; macros only - must come before their first use

bits 16
org STAGE2_LOAD_ADDR

stage2_entry:
        cli
        xor     ax, ax
        mov     ds, ax
        mov     es, ax
        mov     ss, ax
        mov     sp, STACK_TOP
        sti
        cld

        mov     [boot_drive], dl

        call    serial_init16
        SERIAL_PRINT16 "[boot] stage2: entered", 13, 10

        ; Start from an empty memory map so later stages never read garbage,
        ; even while e820_collect is still a stub.
        mov     dword [E820_COUNT_ADDR], 0

        call    a20_enable
        SERIAL_PRINT16 "[boot] stage2: a20_enable returned", 13, 10

        call    e820_collect
        SERIAL_PRINT16 "[boot] stage2: e820_collect returned", 13, 10

        jmp     enter_protected_mode

; BIOS drive number stage 1 booted from (valid for the whole real-mode part).
boot_drive:
        db      0

; ---- Shared helpers ---------------------------------------------------------
; serial_init/putc/puts for 16-, 32- and 64-bit code (macro from serial.inc).
SERIAL_EMIT_ROUTINES

; ---- Per-story files, in execution order ------------------------------------
%include "a20.asm"          ; a20_enable            (bits 16)
%include "e820.asm"         ; e820_collect          (bits 16)
%include "pmode.asm"        ; enter_protected_mode  (bits 16 -> 32)
%include "lmode.asm"        ; enter_long_mode       (bits 32 -> 64)
%include "elf.asm"          ; load_kernel           (bits 64)
%include "handoff.asm"      ; kernel_handoff        (bits 64)

; Pad to exactly STAGE2_SECTORS sectors. If stage 2 outgrows its slot NASM
; fails here ("TIMES value is negative"): raise STAGE2_SECTORS in layout.inc.
stage2_end:
        times (STAGE2_SECTORS * SECTOR_SIZE) - ($ - $$) db 0
