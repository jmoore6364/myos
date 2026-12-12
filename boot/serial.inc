; =============================================================================
; boot/serial.inc - COM1 (0x3F8) debug output for the bootloader
; =============================================================================
;
; The Boot check only shows what is written to the serial port, so this is the
; bootloader's sign-of-life channel. The same routines exist for every CPU mode
; stage 2 passes through; pick the suffix that matches the `bits` you are in:
;
;   real mode (bits 16)        protected mode (bits 32)    long mode (bits 64)
;   -------------------        ------------------------    -------------------
;   call serial_init16         (init once, in real mode)
;   call serial_putc16         call serial_putc32          call serial_putc64
;   call serial_puts16         call serial_puts32          call serial_puts64
;   SERIAL_PRINT16 "x",13,10   SERIAL_PRINT32 "x",13,10    SERIAL_PRINT64 "x",13,10
;
;   serial_initNN   no arguments. 38400 baud, 8N1 - the same settings the
;                   kernel's uart_16550 driver programs later.
;   serial_putcNN   AL = character.
;   serial_putsNN   SI / ESI / RSI = NUL-terminated string (DS-relative in
;                   16/32-bit mode).
;   SERIAL_PRINTnn  prints the string literal given as its arguments; the text
;                   is stored inline and jumped over.
;
; All routines and macros preserve every register (the macros also preserve
; flags' direction bit as "cleared"; other flags are clobbered). They only do
; port I/O, so they work with interrupts disabled and without a BIOS.
;
; Including this file emits NO code: it only defines macros, so include it at
; the very top (next to layout.inc) - NASM macros must be defined before the
; first line that uses them. The routines themselves are emitted where
; stage2.asm invokes SERIAL_EMIT_ROUTINES (once, after the entry code); that
; leaves the assembler in `bits 64`, and every file sets its own `bits` anyway.

%ifndef BOOT_SERIAL_INC
%define BOOT_SERIAL_INC

COM1_PORT           equ 0x3F8
COM1_LSR_THR_EMPTY  equ 0x20        ; line status: transmit holding register empty

; SERIAL_DEFINE <suffix>, <accumulator>, <data reg>, <source index reg>
; Emits serial_init/putc/puts for the current `bits` setting.
%macro SERIAL_DEFINE 4

serial_init%1:
        push    %3
        push    %2
        mov     dx, COM1_PORT + 1       ; interrupt enable: all off
        xor     al, al
        out     dx, al
        mov     dx, COM1_PORT + 3       ; line control: DLAB on
        mov     al, 0x80
        out     dx, al
        mov     dx, COM1_PORT + 0       ; divisor low  = 3 (38400 baud)
        mov     al, 0x03
        out     dx, al
        mov     dx, COM1_PORT + 1       ; divisor high = 0
        xor     al, al
        out     dx, al
        mov     dx, COM1_PORT + 3       ; line control: 8N1, DLAB off
        mov     al, 0x03
        out     dx, al
        mov     dx, COM1_PORT + 2       ; FIFO: enable + clear, 14-byte threshold
        mov     al, 0xC7
        out     dx, al
        mov     dx, COM1_PORT + 4       ; modem control: DTR + RTS + OUT2
        mov     al, 0x0B
        out     dx, al
        pop     %2
        pop     %3
        ret

serial_putc%1:
        push    %3
        push    %2
        mov     ah, al                  ; keep the character while polling
        mov     dx, COM1_PORT + 5       ; line status
%%wait:
        in      al, dx
        test    al, COM1_LSR_THR_EMPTY
        jz      %%wait
        mov     dx, COM1_PORT
        mov     al, ah
        out     dx, al
        pop     %2
        pop     %3
        ret

serial_puts%1:
        push    %2
        push    %4
        cld
%%next:
        lodsb
        test    al, al
        jz      %%done
        call    serial_putc%1
        jmp     %%next
%%done:
        pop     %4
        pop     %2
        ret

%endmacro

; ---- SERIAL_PRINTnn "text", 13, 10 -----------------------------------------

%macro SERIAL_PRINT16 1+
        jmp     %%after
%%msg:  db      %1, 0
%%after:
        push    si
        mov     si, %%msg
        call    serial_puts16
        pop     si
%endmacro

%macro SERIAL_PRINT32 1+
        jmp     %%after
%%msg:  db      %1, 0
%%after:
        push    esi
        mov     esi, %%msg
        call    serial_puts32
        pop     esi
%endmacro

%macro SERIAL_PRINT64 1+
        jmp     %%after
%%msg:  db      %1, 0
%%after:
        push    rsi
        lea     rsi, [rel %%msg]
        call    serial_puts64
        pop     rsi
%endmacro

; ---- SERIAL_EMIT_ROUTINES ---------------------------------------------------
; Emits the routines once per mode. Invoke exactly once, after the stage-2
; entry code. Leaves the assembler in `bits 64`.

%macro SERIAL_EMIT_ROUTINES 0
bits 16
SERIAL_DEFINE 16, ax, dx, si

bits 32
SERIAL_DEFINE 32, eax, edx, esi

bits 64
SERIAL_DEFINE 64, rax, rdx, rsi
%endmacro

%endif ; BOOT_SERIAL_INC
