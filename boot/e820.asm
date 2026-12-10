; =============================================================================
; boot/e820.asm - collect the BIOS memory map (INT 15h, EAX=E820h)   [STUB]
; =============================================================================
;
; Label:    e820_collect
; Called:   from stage2.asm with `call`, in real mode (bits 16).
;
; Contract:
;   In:     DS = ES = SS = 0, SP valid, interrupts enabled, BIOS available.
;           The dword at E820_COUNT_ADDR is already 0.
;   Out:    Up to E820_MAX_ENTRIES entries of E820_ENTRY_SIZE (24) bytes each
;           stored at E820_BUFFER_ADDR, in the order the BIOS returned them:
;               +0  qword base address
;               +8  qword length in bytes
;               +16 dword type (1 = usable, 2 = reserved, 3 = ACPI reclaimable,
;                               4 = ACPI NVS, 5 = bad memory)
;               +20 dword ACPI 3.0 extended attributes (1 if the BIOS returned
;                         only 20 bytes)
;           The dword at E820_COUNT_ADDR holds the number of entries stored.
;           Then `ret`. If the BIOS call is unsupported or returns no entries,
;           print a message on the serial port (SERIAL_PRINT16) and halt.
;   Keeps:  segment registers, SP, the direction flag cleared, [boot_drive].
;           General-purpose registers may be clobbered.
;
; The stub just returns, leaving the entry count at 0.

bits 16

e820_collect:
        ret
