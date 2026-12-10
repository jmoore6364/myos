; =============================================================================
; boot/a20.asm - enable the A20 address line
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
; Order of attempts (each one is followed by the wraparound test):
;   1. a20_check            already on (QEMU/SeaBIOS)?   -> return
;   2. fast A20             set bit 1 of port 0x92       -> return if on
;   3. keyboard controller  set bit 1 of the 8042 output port -> return if on
;   4. give up              message, then cli + hlt forever
;
; One line is written to the serial port per outcome:
;   [boot] a20: already enabled
;   [boot] a20: enabled (fast gate 0x92)
;   [boot] a20: enabled (keyboard controller)
;   [boot] a20: FAILED - cannot enable A20, halting
;
; Wraparound test (a20_check): 0000:0500 is linear 0x000500 and FFFF:0510 is
; linear 0x100500. With A20 off, bit 20 is forced to 0 and both name the same
; byte; with A20 on they are different bytes. Both are free at this point
; (see layout.inc) and are restored after the test.
;
; Debug: emulators start with A20 on, so steps 2-4 normally never run. Build
; with `nasm -dA20_FORCE_OFF ...` to switch A20 off through port 0x92 first.
;
; Flags note: SERIAL_PRINT16 clobbers the arithmetic flags, so every branch
; below is taken on a fresh `test`, never across a print.

bits 16

A20_FAST_PORT       equ 0x92        ; system control port A
A20_FAST_GATE       equ 0x02        ;   bit 1: A20 gate
A20_FAST_RESET      equ 0x01        ;   bit 0: fast CPU reset - must stay 0

A20_KBC_DATA        equ 0x60        ; 8042 data port
A20_KBC_CMD         equ 0x64        ; 8042 command (write) / status (read)
A20_KBC_ST_OUTPUT   equ 0x01        ;   status bit 0: output buffer full
A20_KBC_ST_INPUT    equ 0x02        ;   status bit 1: input buffer full
A20_KBC_CMD_KBD_OFF equ 0xAD        ; disable keyboard interface
A20_KBC_CMD_KBD_ON  equ 0xAE        ; enable keyboard interface
A20_KBC_CMD_READ_OP equ 0xD0        ; read controller output port
A20_KBC_CMD_WRITE_OP equ 0xD1       ; write controller output port
A20_KBC_OP_GATE     equ 0x02        ;   output port bit 1: A20 gate
A20_KBC_TIMEOUT     equ 0xFFFF      ; polls before a wait gives up

A20_DELAY_PORT      equ 0x80        ; POST code port: a write is a short delay

A20_TEST_LOW_SEG    equ 0x0000      ; 0000:0500 = linear 0x000500
A20_TEST_LOW_OFF    equ 0x0500
A20_TEST_HIGH_SEG   equ 0xFFFF      ; FFFF:0510 = linear 0x100500
A20_TEST_HIGH_OFF   equ 0x0510
A20_CHECK_RETRIES   equ 32          ; the gate can take a moment to switch

; -----------------------------------------------------------------------------
; a20_enable - see the contract at the top of the file.
; -----------------------------------------------------------------------------
a20_enable:
%ifdef A20_FORCE_OFF
        in      al, A20_FAST_PORT
        and     al, ~(A20_FAST_GATE | A20_FAST_RESET) & 0xFF
        out     A20_FAST_PORT, al
        SERIAL_PRINT16 "[boot] a20: forced off for testing (A20_FORCE_OFF)", 13, 10
%endif

        ; 1. Already on?
        call    a20_check
        test    ax, ax
        jz      .try_fast
        SERIAL_PRINT16 "[boot] a20: already enabled", 13, 10
        ret

        ; 2. Fast A20 gate. Only write if the bit is clear, and never set the
        ;    reset bit.
.try_fast:
        in      al, A20_FAST_PORT
        test    al, A20_FAST_GATE
        jnz     .fast_check
        or      al, A20_FAST_GATE
        and     al, ~A20_FAST_RESET & 0xFF
        out     A20_FAST_PORT, al
.fast_check:
        call    a20_check_retry
        test    ax, ax
        jz      .try_kbc
        SERIAL_PRINT16 "[boot] a20: enabled (fast gate 0x92)", 13, 10
        ret

        ; 3. Keyboard controller. Whether it worked is decided by the test,
        ;    not by the controller's answers.
.try_kbc:
        call    a20_kbc_enable
        call    a20_check_retry
        test    ax, ax
        jz      .fail
        SERIAL_PRINT16 "[boot] a20: enabled (keyboard controller)", 13, 10
        ret

        ; 4. Nothing worked: memory above 1 MiB is unusable, so stop here.
.fail:
        SERIAL_PRINT16 "[boot] a20: FAILED - cannot enable A20, halting", 13, 10
        cli
.halt:
        hlt
        jmp     .halt

; -----------------------------------------------------------------------------
; a20_check - wraparound write/read test.
;   Out:  AX = 1 if A20 is on (a write at 0x100500 does not alias 0x000500),
;         AX = 0 if it is off.
;   Keeps every other register, the segment registers and the flags (including
;   the interrupt and direction flags). Memory is left as it was found.
; -----------------------------------------------------------------------------
a20_check:
        pushf
        cli                             ; no IRQ may see the scratch bytes
        push    ds
        push    es
        push    si
        push    di
        push    bx

        mov     ax, A20_TEST_LOW_SEG
        mov     ds, ax
        mov     ax, A20_TEST_HIGH_SEG
        mov     es, ax
        mov     si, A20_TEST_LOW_OFF
        mov     di, A20_TEST_HIGH_OFF

        mov     bl, [ds:si]             ; save both bytes
        mov     bh, [es:di]

        mov     byte [ds:si], 0x00      ; low  <- 0x00
        mov     byte [es:di], 0xFF      ; high <- 0xFF (hits low if A20 is off)
        mov     al, [ds:si]             ; 0x00 = distinct bytes, 0xFF = aliased

        mov     [es:di], bh             ; restore, high first so that when the
        mov     [ds:si], bl             ; two alias the low value wins

        test    al, al
        mov     ax, 0                   ; mov leaves the flags from `test`
        jnz     .done                   ; aliased -> A20 off
        inc     ax                      ; distinct -> A20 on
.done:
        pop     bx
        pop     di
        pop     si
        pop     es
        pop     ds
        popf
        ret

; -----------------------------------------------------------------------------
; a20_check_retry - a20_check, repeated with a short delay while it reports off.
;   Out:  AX = 1 as soon as A20 is on, AX = 0 after A20_CHECK_RETRIES tries.
;   Keeps every other register. Clobbers the arithmetic flags.
; -----------------------------------------------------------------------------
a20_check_retry:
        push    cx
        mov     cx, A20_CHECK_RETRIES
.again:
        call    a20_check
        test    ax, ax
        jnz     .done
        out     A20_DELAY_PORT, al      ; value is irrelevant, the I/O is the delay
        loop    .again
.done:
        pop     cx
        ret

; -----------------------------------------------------------------------------
; a20_kbc_enable - set the A20 gate bit in the 8042 output port.
;   Runs with interrupts off (the keyboard IRQ handler must not steal the byte
;   we read from port 0x60) and restores the caller's interrupt flag. Every
;   wait is bounded, so a machine without an 8042 falls through instead of
;   hanging; the caller finds out through a20_check.
;   Clobbers AX. Keeps every other register.
; -----------------------------------------------------------------------------
a20_kbc_enable:
        pushf
        cli

        call    a20_kbc_wait_input
        jc      .out                    ; no controller answering: leave it alone
        mov     al, A20_KBC_CMD_KBD_OFF
        out     A20_KBC_CMD, al

        ; Drop a stale byte (e.g. a pending keystroke) so the next read is ours.
        in      al, A20_KBC_CMD
        test    al, A20_KBC_ST_OUTPUT
        jz      .read_port
        in      al, A20_KBC_DATA

.read_port:
        call    a20_kbc_wait_input
        jc      .kbd_on
        mov     al, A20_KBC_CMD_READ_OP
        out     A20_KBC_CMD, al
        call    a20_kbc_wait_output
        jc      .kbd_on
        in      al, A20_KBC_DATA
        push    ax                      ; current output port value

        call    a20_kbc_wait_input
        jc      .drop_kbd_on
        mov     al, A20_KBC_CMD_WRITE_OP
        out     A20_KBC_CMD, al
        call    a20_kbc_wait_input
        jc      .drop_kbd_on
        pop     ax
        or      al, A20_KBC_OP_GATE
        out     A20_KBC_DATA, al
        jmp     .kbd_on

.drop_kbd_on:
        pop     ax
.kbd_on:
        call    a20_kbc_wait_input      ; best effort: re-enable regardless
        mov     al, A20_KBC_CMD_KBD_ON
        out     A20_KBC_CMD, al
        call    a20_kbc_wait_input      ; let the controller take the command
.out:
        popf
        ret

; -----------------------------------------------------------------------------
; a20_kbc_wait_input  - wait until the 8042 can accept a byte (status bit 1 = 0).
; a20_kbc_wait_output - wait until the 8042 has a byte for us (status bit 0 = 1).
;   Out:  carry clear on success, carry set after A20_KBC_TIMEOUT polls.
;   Clobbers AL. Keeps every other register.
; -----------------------------------------------------------------------------
a20_kbc_wait_input:
        push    cx
        mov     cx, A20_KBC_TIMEOUT
.poll:
        in      al, A20_KBC_CMD
        test    al, A20_KBC_ST_INPUT
        jz      .ready
        out     A20_DELAY_PORT, al
        loop    .poll
        pop     cx
        stc
        ret
.ready:
        pop     cx
        clc
        ret

a20_kbc_wait_output:
        push    cx
        mov     cx, A20_KBC_TIMEOUT
.poll:
        in      al, A20_KBC_CMD
        test    al, A20_KBC_ST_OUTPUT
        jnz     .ready
        out     A20_DELAY_PORT, al
        loop    .poll
        pop     cx
        stc
        ret
.ready:
        pop     cx
        clc
        ret
