; =============================================================================
; boot/e820.asm - collect the BIOS memory map (INT 15h, EAX=E820h)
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
; How the walk works:
;   - Each call: EAX = 0xE820, EDX = 'SMAP', ECX = 24, ES:DI = next free slot,
;     EBX = continuation value (0 for the first call). EDX and ECX are reloaded
;     every time because some BIOSes trash them.
;   - The entry count lives in memory (E820_COUNT_ADDR) and DI is recomputed
;     from it, so a BIOS that trashes DI cannot derail the walk.
;   - End of list: EBX = 0 after a call (that entry is still stored), carry
;     set or a bad signature on a later call, or fewer than 20 bytes returned.
;   - Skipped (the slot is reused): zero-length entries, and 24-byte entries
;     whose ACPI 3.0 attribute bit 0 ("entry is valid") is clear.
;   - Buffer full while the BIOS still has entries: keep what is stored, print
;     a warning and carry on booting.
;
; The map stays where it is for the rest of the boot: the buffer is fixed low
; memory that the stack, stage 2 and the page tables do not overlap (see
; layout.inc), so it survives the switches to protected and long mode as long
; as low memory stays mapped.
;
; After collecting, the map is dumped on the serial port (base, length and
; type of every entry, in hex) so the Boot check can show it.
;
; E820_LIMIT (test only): assemble with -DE820_LIMIT=3 to exercise the
; buffer-full path without touching layout.inc. Defaults to E820_MAX_ENTRIES.

bits 16

%ifndef E820_LIMIT
%define E820_LIMIT E820_MAX_ENTRIES
%endif

E820_SMAP           equ 0x534D4150      ; 'SMAP'
E820_MIN_ENTRY      equ 20              ; smallest entry a BIOS may return

; ---- Assemble-time checks ---------------------------------------------------
; layout.inc constants are `equ` symbols, which the preprocessor's %if cannot
; see, so these use the same trick as the padding line in stage2.asm: each
; line emits nothing when the check holds and fails with "TIMES value -1 is
; negative" when it does not.
;
; 1. The buffer must end at or below BOOT_INFO_ADDR.
        times -(((BOOT_INFO_ADDR - (E820_BUFFER_ADDR + E820_MAX_ENTRIES * E820_ENTRY_SIZE)) >> 63) & 1) db 0
; 2. E820_LIMIT must be at most E820_MAX_ENTRIES ...
        times -(((E820_MAX_ENTRIES - E820_LIMIT) >> 63) & 1) db 0
; 3. ... and at least 1.
        times -(((E820_LIMIT - 1) >> 63) & 1) db 0

e820_collect:
        mov     dword [E820_COUNT_ADDR], 0
        mov     byte [e820_first_call], 1
        xor     ebx, ebx                ; continuation value: 0 = start

.next:
        ; Buffer full? We only get here with more entries pending (first call
        ; or EBX != 0), so reaching the limit means the map is truncated.
        cmp     dword [E820_COUNT_ADDR], E820_LIMIT
        jae     .truncated

        call    e820_slot_di            ; DI = next free slot (clobbers AX, DX)
        mov     dword [di + 20], 1      ; attributes default: "entry is valid"

        mov     eax, 0xE820
        mov     edx, E820_SMAP
        mov     ecx, E820_ENTRY_SIZE
        int     0x15

        ; Check carry and the signature straight away: the serial macros
        ; clobber flags.
        jc      .call_failed
        cmp     eax, E820_SMAP
        jne     .call_failed
        mov     byte [e820_first_call], 0

        ; CL = number of bytes the BIOS stored. Too few: treat as end of list.
        cmp     cl, E820_MIN_ENTRY
        jb      .done

        call    e820_slot_di            ; the BIOS may have trashed DI
        cmp     cl, E820_ENTRY_SIZE
        jb      .short_entry
        test    byte [di + 20], 1       ; ACPI 3.0: bit 0 clear = ignore entry
        jz      .skip
        jmp     .check_length
.short_entry:
        mov     dword [di + 20], 1      ; 20-byte answer: no attributes given
.check_length:
        mov     eax, [di + 8]
        or      eax, [di + 12]
        jz      .skip                   ; zero-length entry
        inc     dword [E820_COUNT_ADDR] ; keep it
.skip:
        test    ebx, ebx                ; EBX = 0: that was the last entry
        jnz     .next
        jmp     .done

.call_failed:
        ; Carry set or bad signature. On the very first call the BIOS does not
        ; support E820 at all; later it just means the list has ended.
        cmp     byte [e820_first_call], 0
        je      .done
        SERIAL_PRINT16 "[boot] e820: BIOS E820 not supported - halting", 13, 10
        jmp     .hang

.truncated:
        SERIAL_PRINT16 "[boot] e820: map truncated at 0x"
        mov     al, E820_LIMIT
        call    e820_print_hex8
        SERIAL_PRINT16 " entries", 13, 10

.done:
        cmp     dword [E820_COUNT_ADDR], 0
        jne     .dump
        SERIAL_PRINT16 "[boot] e820: no entries returned - halting", 13, 10
.hang:
        cli
        hlt
        jmp     .hang

        ; ---- Dump the map on the serial port ----
.dump:
        SERIAL_PRINT16 "[boot] e820: 0x"
        mov     al, [E820_COUNT_ADDR]
        call    e820_print_hex8
        SERIAL_PRINT16 " entries", 13, 10

        mov     cx, [E820_COUNT_ADDR]
        mov     si, E820_BUFFER_ADDR
.dump_entry:
        SERIAL_PRINT16 "[boot] e820:   base=0x"
        mov     eax, [si + 4]
        call    e820_print_hex32
        mov     eax, [si]
        call    e820_print_hex32
        SERIAL_PRINT16 " len=0x"
        mov     eax, [si + 12]
        call    e820_print_hex32
        mov     eax, [si + 8]
        call    e820_print_hex32
        SERIAL_PRINT16 " type=0x"
        mov     eax, [si + 16]
        call    e820_print_hex32
        SERIAL_PRINT16 13, 10
        add     si, E820_ENTRY_SIZE
        dec     cx
        jnz     .dump_entry

        cld
        ret

; ---- Helpers (real mode) ----------------------------------------------------

; DI = address of the slot for entry number [E820_COUNT_ADDR].
; Clobbers AX, DX and flags.
e820_slot_di:
        mov     ax, [E820_COUNT_ADDR]
        mov     dx, E820_ENTRY_SIZE
        mul     dx                      ; at most 128 * 24: fits in AX
        add     ax, E820_BUFFER_ADDR
        mov     di, ax
        ret

; Print AL as 2 hex digits / EAX as 8 hex digits on the serial port.
; Preserve every register; clobber flags.
e820_print_hex8:
        push    eax
        push    cx
        shl     eax, 24                 ; move the byte to the top of EAX
        mov     cx, 2
        jmp     short e820_print_hex_digits
e820_print_hex32:
        push    eax
        push    cx
        mov     cx, 8
e820_print_hex_digits:                  ; prints the top CX nibbles of EAX
.digit:
        rol     eax, 4                  ; next nibble into the low 4 bits
        push    ax
        and     al, 0x0F
        add     al, '0'
        cmp     al, '9'
        jbe     .emit
        add     al, 'A' - '9' - 1
.emit:
        call    serial_putc16
        pop     ax
        dec     cx
        jnz     .digit
        pop     cx
        pop     eax
        ret

; 1 until the first INT 15h/E820 call has succeeded.
e820_first_call:
        db      1
