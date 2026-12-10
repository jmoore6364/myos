; =============================================================================
; boot/a20.asm - enable the A20 address line                      [STUB]
; =============================================================================
;
; Label:    a20_enable
; Called:   from stage2.asm with `call`, in real mode (bits 16).
;
; Contract:
;   In:     DS = ES = SS = 0, SP valid, interrupts enabled, BIOS available.
;   Out:    A20 is enabled and verified (memory at 1 MiB no longer wraps to 0),
;           then `ret`. If A20 cannot be enabled, print a message on the serial
;           port (SERIAL_PRINT16) and halt instead of returning.
;   Keeps:  segment registers, SP, the direction flag cleared, [boot_drive].
;           General-purpose registers may be clobbered.
;
; The stub just returns. QEMU starts with A20 already on, so the rest of the
; chain can be developed before this is implemented.

bits 16

a20_enable:
        ret
