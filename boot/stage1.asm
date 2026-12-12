; =============================================================================
; boot/stage1.asm - stage-1 boot sector (512-byte MBR, real mode)
; =============================================================================
;
; Assembled with NASM as a flat binary (see tools/build-boot.ps1):
;
;       nasm -f bin -I boot/ -o target/boot/stage1.bin boot/stage1.asm
;
; The BIOS loads this one sector to 0000:7C00 (STAGE1_LOAD_ADDR) in 16-bit
; real mode and jumps to it with DL = boot drive. It is too small to do real
; work, so all it does is:
;
;   1. normalise CS, set DS = ES = SS = 0 and a stack below the boot sector
;   2. print the sign-of-life character '1' (BIOS int 10h teletype, mirrored
;      to COM1 because the Boot check only shows serial output)
;   3. read STAGE2_SECTORS sectors from LBA STAGE2_LBA to
;      0000:STAGE2_LOAD_ADDR with BIOS int 13h AH=42h (LBA extensions)
;   4. jump to 0000:STAGE2_LOAD_ADDR with DL = boot drive
;      (the entry contract at the top of stage2.asm)
;
; On any disk error (no int 13h extensions, or the read fails three times) it
; prints 'E' and halts instead of jumping into whatever is in memory.
;
; Expected output on a good boot:  1[boot] stage2: entered ...
; Expected output on a disk error: 1E
;
; Every address, sector count and LBA comes from layout.inc, which
; tools/build-boot.ps1 also reads to lay out the disk image.

%include "layout.inc"
%include "serial.inc"       ; COM1_PORT only. Emits no code; do NOT invoke
                            ; SERIAL_EMIT_ROUTINES / SERIAL_PRINT16 here: the
                            ; routines do not fit in a boot sector.

SIGN_OF_LIFE_CHAR   equ '1'
DISK_ERROR_CHAR     equ 'E'
READ_ATTEMPTS       equ 3

; First address past the stage-2 load area.
STAGE2_END_ADDR     equ STAGE2_LOAD_ADDR + STAGE2_SECTORS * SECTOR_SIZE

bits 16
org STAGE1_LOAD_ADDR

; ---- Assemble-time layout checks ---------------------------------------------
; layout.inc constants are `equ` symbols, which the preprocessor cannot see, so
; `%if` cannot test them. Each line below emits nothing when the check holds
; and fails with "TIMES value -1 is negative" when it does not (the sign bit of
; `limit - value` is 1 exactly when value > limit).
;
; One int 13h AH=42h call transfers at most 127 sectors.
        times -(((127 - STAGE2_SECTORS) >> 63) & 1) db 0
; The read goes to segment 0 and must not run past the end of it (64 KiB).
        times -(((0x10000 - STAGE2_END_ADDR) >> 63) & 1) db 0

; ---- Entry ---------------------------------------------------------------------
stage1_entry:
        ; Some BIOSes enter at 07C0:0000 instead of 0000:7C00. A far jump makes
        ; CS = 0 so every label below matches `org`.
        jmp     0x0000:start

start:
        cli
        xor     ax, ax
        mov     ds, ax
        mov     es, ax
        mov     ss, ax
        mov     sp, STACK_TOP           ; grows down, away from this sector
        sti
        cld

        mov     [boot_drive], dl        ; BIOS boot drive, needed for int 13h

        ; ---- Sign of life ----
        mov     al, SIGN_OF_LIFE_CHAR
        call    putc

        ; ---- Are the int 13h LBA extensions available? ----
        mov     ah, 0x41
        mov     bx, 0x55AA
        mov     dl, [boot_drive]
        int     0x13
        jc      disk_error
        cmp     bx, 0xAA55
        jne     disk_error
        test    cx, 1                   ; bit 0: AH=42h/43h with a DAP supported
        jz      disk_error

        ; ---- Read stage 2 ----
        mov     di, READ_ATTEMPTS
read_retry:
        ; A failed read may leave the number of sectors actually transferred
        ; in the packet, so set the count again before every attempt.
        mov     word [dap_count], STAGE2_SECTORS
        mov     si, dap                 ; DS:SI = disk address packet
        mov     ah, 0x42
        mov     dl, [boot_drive]
        int     0x13
        jnc     stage2_loaded

        xor     ah, ah                  ; AH=00h: reset the disk system
        mov     dl, [boot_drive]
        int     0x13
        dec     di
        jnz     read_retry
        jmp     disk_error

stage2_loaded:
        ; ---- Hand over: real mode, DL = boot drive, first byte of stage 2 ----
        mov     dl, [boot_drive]
        jmp     0x0000:STAGE2_LOAD_ADDR

; ---- Error path ------------------------------------------------------------------
disk_error:
        mov     al, DISK_ERROR_CHAR
        call    putc
hang:
        cli
        hlt
        jmp     hang

; ---- putc ------------------------------------------------------------------------
; AL = character. Prints it with the BIOS teletype call and writes the same
; byte to COM1. Preserves every register.
;
; The UART is not programmed here (stage 2 does that in serial_init16) and the
; transmitter is not polled: this sends at most two characters, and QEMU
; passes the byte on whatever the line settings are.
putc:
        push    ax
        push    bx
        push    dx

        push    ax                      ; int 10h may change AX
        mov     ah, 0x0E                ; teletype output
        mov     bx, 0x0007              ; BH = page 0, BL = light grey
        int     0x10
        pop     ax

        mov     dx, COM1_PORT
        out     dx, al

        pop     dx
        pop     bx
        pop     ax
        ret

; ---- Data (after all code, so it is never executed) --------------------------
boot_drive:
        db      0

; Disk address packet for int 13h AH=42h (16 bytes).
        align   4, db 0
dap:
        db      0x10                    ; +0  packet size
        db      0                       ; +1  reserved
dap_count:
        dw      STAGE2_SECTORS          ; +2  sectors to read
        dw      STAGE2_LOAD_ADDR        ; +4  buffer offset
        dw      0x0000                  ; +6  buffer segment
        dq      STAGE2_LBA              ; +8  first sector (64-bit LBA)

; ---- Padding and boot signature ----------------------------------------------
; If the code outgrows the sector NASM fails here ("TIMES value is negative").
        times 510 - ($ - $$) db 0
        dw      0xAA55                  ; bytes 510/511 = 55 AA
