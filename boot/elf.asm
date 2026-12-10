; =============================================================================
; boot/elf.asm - load the kernel ELF64 image and place its segments
; =============================================================================
;
; Label:    load_kernel
; Called:   from lmode.asm with `call`, in 64-bit long mode (bits 64).
;
; Contract:
;   In:     long mode, interrupts off, RSP valid, the first 1 GiB
;           identity-mapped (lmode.asm), CR3 = PAGE_TABLE_ADDR.
;           No BIOS is available any more.
;   Does:   - read the kernel ELF64 file from disk, starting at LBA KERNEL_LBA,
;             with a polling ATA PIO driver (see "Disk access")
;           - validate the ELF header (magic, 64-bit, little-endian, ET_EXEC,
;             x86-64, program-header table inside the first 4 KiB)
;           - copy every PT_LOAD segment to its physical address p_paddr and
;             zero-fill the tail where p_memsz > p_filesz (.bss)
;           - map the segment at p_vaddr when that differs from p_paddr
;             (see "Mapping")
;           - check that e_entry lies inside a loaded, executable segment
;           - on any error print a message (SERIAL_PRINT64) and halt
;   Out:    RAX = kernel entry point (e_entry), also stored in `kernel_entry`,
;           then `ret`.
;           RAX = 0 when there is no ELF image at KERNEL_LBA (the sector
;           cannot be read or has no ELF magic). kernel_handoff treats 0 as
;           "no kernel loaded". This is the normal path for an image built
;           without a kernel, so it does not halt here.
;   Keeps:  RSP, RBX, RBP, R12-R15 (SysV callee-saved registers).
;
; Disk access:
;   ATA PIO, LBA28, primary bus (ports 0x1F0-0x1F7, control 0x3F6), master
;   drive, one sector per READ SECTORS command, polled. This is the disk QEMU
;   presents for `-drive format=raw,file=...` (see `make run-boot`). The BIOS
;   drive number in `boot_drive` is not consulted. Drive interrupts are
;   masked (nIEN) while loading and unmasked again before returning.
;
; Memory use:
;   The file is NOT read whole into KERNEL_LOAD_BUFFER: the kernel is linked
;   just above it, so a large image would be overwritten by its own segments
;   while they are copied. Instead:
;     KERNEL_LOAD_BUFFER + 0x0000   first 4 KiB of the file (ELF header and
;                                   program headers)
;     KERNEL_LOAD_BUFFER + 0x1000   one-sector bounce buffer
;   and every segment is streamed from disk straight to its destination. A
;   segment must lie inside [KERNEL_LOAD_BUFFER + 0x2000, 1 GiB) physically,
;   which keeps it clear of the loader, the stack, the page tables, this
;   scratch area, and inside the identity map.
;
; Mapping:
;   A segment with p_vaddr == p_paddr relies on the identity map from
;   lmode.asm (2 MiB pages, present + writable, executable): no page tables
;   are added and the segment's R/W/X flags are not enforced.
;   A segment with p_vaddr != p_paddr gets 4 KiB mappings with the segment's
;   permissions (writable if PF_W, no-execute if not PF_X and EFER.NXE is
;   set). New page-table pages come from PAGE_TABLE_FIRST_FREE upward
;   (`elf_next_table` is the next free one). Such a p_vaddr must not fall
;   inside a range lmode.asm mapped with 2 MiB pages.
;
; Global labels defined here (handoff.asm may use the data ones):
;   load_kernel
;   kernel_entry        dq  e_entry of the loaded kernel, 0 = none
;   kernel_phys_start   dq  lowest p_paddr of any loaded segment
;   kernel_phys_end     dq  highest p_paddr + p_memsz (exclusive)
;   elf_next_table      dq  next unused page in the page-table area
;   elf_* routines      internal
;
; Uses lmode_put_hex64, LMODE_EFER_MSR, LMODE_EFER_NXE and
; PAGE_TABLE_FIRST_FREE from lmode.asm (included before this file).

; ---- Scratch memory ---------------------------------------------------------
ELF_HDR_BUF         equ KERNEL_LOAD_BUFFER
ELF_HDR_SECTORS     equ 8
ELF_HDR_BYTES       equ ELF_HDR_SECTORS * SECTOR_SIZE       ; 4096
ELF_SECTOR_BUF      equ KERNEL_LOAD_BUFFER + 0x1000
ELF_SCRATCH_END     equ KERNEL_LOAD_BUFFER + 0x2000
ELF_IDENTITY_LIMIT  equ 0x40000000                          ; end of the identity map
ELF_FILE_LIMIT      equ KERNEL_MAX_SECTORS * SECTOR_SIZE    ; largest kernel file

; ---- ELF64 header -----------------------------------------------------------
ELF_MAGIC           equ 0x464C457F      ; 0x7F 'E' 'L' 'F' as a little-endian dword
ELF_EI_CLASS        equ 4
ELF_EI_DATA         equ 5
ELF_E_TYPE          equ 16              ; word
ELF_E_MACHINE       equ 18              ; word
ELF_E_ENTRY         equ 24              ; qword
ELF_E_PHOFF         equ 32              ; qword
ELF_E_PHENTSIZE     equ 54              ; word
ELF_E_PHNUM         equ 56              ; word

ELF_CLASS64         equ 2
ELF_DATA2LSB        equ 1
ELF_ET_EXEC         equ 2
ELF_EM_X86_64       equ 0x3E

; ---- ELF64 program header ---------------------------------------------------
ELF_PHDR_SIZE       equ 56
ELF_P_TYPE          equ 0               ; dword
ELF_P_FLAGS         equ 4               ; dword
ELF_P_OFFSET        equ 8               ; qword
ELF_P_VADDR         equ 16              ; qword
ELF_P_PADDR         equ 24              ; qword
ELF_P_FILESZ        equ 32              ; qword
ELF_P_MEMSZ         equ 40              ; qword

ELF_PT_LOAD         equ 1
ELF_PF_X            equ 1
ELF_PF_W            equ 2

; ---- Page-table entries -----------------------------------------------------
ELF_PTE_PRESENT     equ 0x01
ELF_PTE_WRITABLE    equ 0x02
ELF_PTE_HUGE        equ 0x80            ; PS: entry maps a 2 MiB / 1 GiB page
ELF_PTE_ADDR_MASK   equ 0x000FFFFFFFFFF000

; ---- ATA (primary bus) ------------------------------------------------------
ATA_DATA            equ 0x1F0
ATA_SECCOUNT        equ 0x1F2
ATA_LBA_LOW         equ 0x1F3
ATA_LBA_MID         equ 0x1F4
ATA_LBA_HIGH        equ 0x1F5
ATA_DRIVE           equ 0x1F6
ATA_COMMAND         equ 0x1F7           ; write
ATA_STATUS          equ 0x1F7           ; read
ATA_CONTROL         equ 0x3F6           ; write: device control
ATA_ALT_STATUS      equ 0x3F6           ; read: status without side effects

ATA_CMD_READ        equ 0x20            ; READ SECTORS (PIO, LBA28)
ATA_DRIVE_MASTER    equ 0xE0            ; LBA mode, master, + LBA bits 27..24
ATA_CTL_NIEN        equ 0x02            ; device control: mask the drive's IRQ
ATA_SR_ERR          equ 0x01
ATA_SR_DRQ          equ 0x08
ATA_SR_DF           equ 0x20
ATA_SR_BSY          equ 0x80
ATA_TIMEOUT         equ 0x200000        ; status polls before giving up

bits 64

; -----------------------------------------------------------------------------
; load_kernel - see the contract at the top of this file.
;
; Register use:  RBX = ELF_HDR_BUF      R12 = current program header
;                R13 = headers left     R14 = e_entry
;                R15 = 1 once e_entry was found in an executable segment
;                RBP = number of PT_LOAD segments loaded
; -----------------------------------------------------------------------------
load_kernel:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15

        SERIAL_PRINT64 "[boot] elf: reading kernel from LBA 0x"
        mov     eax, KERNEL_LBA
        call    lmode_put_hex64
        SERIAL_PRINT64 13, 10

        ; Polling only: keep the drive from raising IRQ14.
        mov     dx, ATA_CONTROL
        mov     al, ATA_CTL_NIEN
        out     dx, al

        ; Start from a zeroed header buffer so a file shorter than 4 KiB
        ; leaves zeros, not stale memory, behind its last sector.
        mov     rdi, ELF_HDR_BUF
        mov     ecx, ELF_HDR_BYTES / 8
        xor     eax, eax
        cld
        rep stosq

        ; ---- 1. First sector: is there an ELF file at all? --------------
        mov     rbx, ELF_HDR_BUF
        mov     rdi, rbx
        mov     eax, KERNEL_LBA
        call    elf_ata_read_sector     ; RDI advances by one sector
        jc      .no_kernel
        cmp     dword [rbx], ELF_MAGIC
        jne     .no_kernel

        ; Rest of the first 4 KiB. A failed read here only means the file
        ; (and the disk) ends early; the validation below catches a header
        ; table that does not fit.
        mov     eax, KERNEL_LBA + 1
        mov     ecx, ELF_HDR_SECTORS - 1
.hdr_next:
        call    elf_ata_read_sector
        jc      .hdr_done
        inc     eax
        dec     ecx
        jnz     .hdr_next
.hdr_done:

        ; ---- 2. Validate the ELF header ---------------------------------
        cmp     byte [rbx + ELF_EI_CLASS], ELF_CLASS64
        jne     .bad_class
        cmp     byte [rbx + ELF_EI_DATA], ELF_DATA2LSB
        jne     .bad_data
        cmp     word [rbx + ELF_E_TYPE], ELF_ET_EXEC
        jne     .bad_type
        cmp     word [rbx + ELF_E_MACHINE], ELF_EM_X86_64
        jne     .bad_machine
        cmp     word [rbx + ELF_E_PHENTSIZE], ELF_PHDR_SIZE
        jne     .bad_phentsize
        movzx   r13d, word [rbx + ELF_E_PHNUM]
        test    r13d, r13d
        jz      .bad_phnum

        ; The whole program-header table must be inside the 4 KiB we read.
        mov     rax, [rbx + ELF_E_PHOFF]
        cmp     rax, ELF_HDR_BYTES
        ja      .bad_phoff
        imul    rcx, r13, ELF_PHDR_SIZE ; at most 65535 * 56, no overflow
        add     rcx, rax
        cmp     rcx, ELF_HDR_BYTES
        ja      .bad_phoff

        mov     r14, [rbx + ELF_E_ENTRY]
        test    r14, r14
        jz      .bad_entry

        lea     r12, [rbx + rax]        ; first program header
        xor     r15d, r15d
        xor     ebp, ebp

        ; ---- 3. Load every PT_LOAD segment ------------------------------
.seg_loop:
        cmp     dword [r12 + ELF_P_TYPE], ELF_PT_LOAD
        jne     .seg_next
        cmp     qword [r12 + ELF_P_MEMSZ], 0
        je      .seg_next

        SERIAL_PRINT64 "[boot] elf: PT_LOAD paddr=0x"
        mov     rax, [r12 + ELF_P_PADDR]
        call    lmode_put_hex64
        SERIAL_PRINT64 " vaddr=0x"
        mov     rax, [r12 + ELF_P_VADDR]
        call    lmode_put_hex64
        SERIAL_PRINT64 " filesz=0x"
        mov     rax, [r12 + ELF_P_FILESZ]
        call    lmode_put_hex64
        SERIAL_PRINT64 " memsz=0x"
        mov     rax, [r12 + ELF_P_MEMSZ]
        call    lmode_put_hex64
        SERIAL_PRINT64 13, 10

        mov     rdx, [r12 + ELF_P_MEMSZ]
        mov     rcx, [r12 + ELF_P_FILESZ]
        cmp     rcx, rdx
        ja      .bad_filesz

        ; File range: p_offset + p_filesz <= ELF_FILE_LIMIT. Each term is
        ; checked on its own first, so the sum cannot wrap.
        mov     rsi, [r12 + ELF_P_OFFSET]
        mov     rax, ELF_FILE_LIMIT
        cmp     rsi, rax
        ja      .bad_offset
        cmp     rcx, rax
        ja      .bad_offset
        lea     r8, [rsi + rcx]
        cmp     r8, rax
        ja      .bad_offset

        ; Memory range: ELF_SCRATCH_END <= p_paddr and
        ; p_paddr + p_memsz <= ELF_IDENTITY_LIMIT, again without wrapping.
        mov     rdi, [r12 + ELF_P_PADDR]
        cmp     rdi, ELF_SCRATCH_END
        jb      .bad_paddr_low
        mov     eax, ELF_IDENTITY_LIMIT
        cmp     rdi, rax
        jae     .bad_paddr_high
        cmp     rdx, rax
        ja      .bad_paddr_high
        lea     r8, [rdi + rdx]         ; physical end of the segment
        cmp     r8, rax
        ja      .bad_paddr_high

        cmp     rdi, [rel kernel_phys_start]
        jae     .keep_start
        mov     [rel kernel_phys_start], rdi
.keep_start:
        cmp     r8, [rel kernel_phys_end]
        jbe     .keep_end
        mov     [rel kernel_phys_end], r8
.keep_end:

        ; File part: RSI = file offset, RCX = p_filesz, RDI = p_paddr.
        call    elf_read_bytes          ; returns RDI = p_paddr + p_filesz

        ; .bss part: zero p_memsz - p_filesz bytes after it.
        mov     rcx, [r12 + ELF_P_MEMSZ]
        sub     rcx, [r12 + ELF_P_FILESZ]
        xor     eax, eax
        cld
        rep stosb

        ; Make the segment reachable at p_vaddr.
        mov     rax, [r12 + ELF_P_VADDR]
        cmp     rax, [r12 + ELF_P_PADDR]
        je      .mapped                 ; identity map already covers it
        call    elf_map_segment
.mapped:

        ; Does this segment hold the entry point (and is it executable)?
        test    dword [r12 + ELF_P_FLAGS], ELF_PF_X
        jz      .seg_counted
        mov     rax, r14
        sub     rax, [r12 + ELF_P_VADDR]
        jb      .seg_counted            ; entry below the segment
        cmp     rax, [r12 + ELF_P_MEMSZ]
        jae     .seg_counted            ; entry above the segment
        mov     r15d, 1
.seg_counted:
        inc     ebp

.seg_next:
        add     r12, ELF_PHDR_SIZE
        dec     r13d
        jnz     .seg_loop

        test    ebp, ebp
        jz      .bad_no_load
        test    r15d, r15d
        jz      .bad_entry_range

        ; ---- 4. Record the entry point ----------------------------------
        mov     [rel kernel_entry], r14
        SERIAL_PRINT64 "[boot] elf: kernel loaded, entry=0x"
        mov     rax, r14
        call    lmode_put_hex64
        SERIAL_PRINT64 13, 10
        mov     rax, r14
        jmp     .return

.no_kernel:
        SERIAL_PRINT64 "[boot] elf: no kernel image at KERNEL_LBA (unreadable or no ELF magic) - nothing loaded", 13, 10
        xor     eax, eax

.return:
        push    rax
        mov     dx, ATA_STATUS          ; reading status drops a pending IRQ
        in      al, dx
        mov     dx, ATA_CONTROL         ; unmask the drive's IRQ again
        xor     al, al
        out     dx, al
        pop     rax

        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

.bad_class:
        SERIAL_PRINT64 "[boot] elf: kernel is not a 64-bit ELF (EI_CLASS) - halting", 13, 10
        jmp     elf_halt
.bad_data:
        SERIAL_PRINT64 "[boot] elf: kernel is not little-endian (EI_DATA) - halting", 13, 10
        jmp     elf_halt
.bad_type:
        SERIAL_PRINT64 "[boot] elf: kernel is not a static executable (e_type is not ET_EXEC) - halting", 13, 10
        jmp     elf_halt
.bad_machine:
        SERIAL_PRINT64 "[boot] elf: kernel is not built for x86-64 (e_machine) - halting", 13, 10
        jmp     elf_halt
.bad_phentsize:
        SERIAL_PRINT64 "[boot] elf: unexpected program header size (e_phentsize is not 56) - halting", 13, 10
        jmp     elf_halt
.bad_phnum:
        SERIAL_PRINT64 "[boot] elf: kernel has no program headers - halting", 13, 10
        jmp     elf_halt
.bad_phoff:
        SERIAL_PRINT64 "[boot] elf: program headers do not fit in the first 4096 bytes of the file - halting", 13, 10
        jmp     elf_halt
.bad_entry:
        SERIAL_PRINT64 "[boot] elf: kernel has no entry point (e_entry is 0) - halting", 13, 10
        jmp     elf_halt
.bad_filesz:
        SERIAL_PRINT64 "[boot] elf: segment has p_filesz larger than p_memsz - halting", 13, 10
        jmp     elf_halt
.bad_offset:
        SERIAL_PRINT64 "[boot] elf: segment data lies beyond KERNEL_MAX_SECTORS - halting", 13, 10
        jmp     elf_halt
.bad_paddr_low:
        SERIAL_PRINT64 "[boot] elf: segment p_paddr is below KERNEL_LOAD_BUFFER + 0x2000 (loader memory) - halting", 13, 10
        jmp     elf_halt
.bad_paddr_high:
        SERIAL_PRINT64 "[boot] elf: segment does not fit below 1 GiB of physical memory - halting", 13, 10
        jmp     elf_halt
.bad_no_load:
        SERIAL_PRINT64 "[boot] elf: kernel has no PT_LOAD segment - halting", 13, 10
        jmp     elf_halt
.bad_entry_range:
        SERIAL_PRINT64 "[boot] elf: e_entry is not inside a loaded executable segment - halting", 13, 10
        jmp     elf_halt

; -----------------------------------------------------------------------------
; elf_read_bytes - copy a byte range of the kernel file from disk to memory.
;
;   In:     RSI = offset in the file, RCX = length in bytes, RDI = destination
;           (the caller has checked the range against ELF_FILE_LIMIT)
;   Out:    RDI = destination + length
;   Uses:   RAX, RCX, RSI, R8, R9. Halts with a message on a disk error.
;
; Whole sectors are read straight to the destination; a partial first or last
; sector goes through ELF_SECTOR_BUF.
; -----------------------------------------------------------------------------
elf_read_bytes:
        mov     r8, rsi                 ; file offset
        mov     r9, rcx                 ; bytes left
.next:
        test    r9, r9
        jz      .done

        mov     rax, r8
        shr     rax, 9                  ; / SECTOR_SIZE
        add     rax, KERNEL_LBA         ; EAX = LBA of the sector holding R8

        test    r8d, SECTOR_SIZE - 1
        jnz     .bounce
        cmp     r9, SECTOR_SIZE
        jb      .bounce

        call    elf_ata_read_sector     ; sector-aligned: RDI += SECTOR_SIZE
        jc      .error
        add     r8, SECTOR_SIZE
        sub     r9, SECTOR_SIZE
        jmp     .next

.bounce:
        push    rdi
        mov     rdi, ELF_SECTOR_BUF
        call    elf_ata_read_sector
        pop     rdi                     ; (pop leaves CF alone)
        jc      .error

        mov     rax, r8
        and     eax, SECTOR_SIZE - 1    ; offset inside the sector
        mov     ecx, SECTOR_SIZE
        sub     ecx, eax                ; bytes this sector can supply
        cmp     rcx, r9
        jbe     .count_ok
        mov     rcx, r9
.count_ok:
        lea     rsi, [rax + ELF_SECTOR_BUF]
        add     r8, rcx
        sub     r9, rcx
        cld
        rep movsb
        jmp     .next

.done:
        ret

.error:
        SERIAL_PRINT64 "[boot] elf: disk read error at LBA 0x"
        call    lmode_put_hex64         ; RAX still holds the LBA
        SERIAL_PRINT64 " - halting", 13, 10
        jmp     elf_halt

; -----------------------------------------------------------------------------
; elf_ata_read_sector - read one 512-byte sector (ATA PIO, LBA28, primary
; master) by polling.
;
;   In:     EAX = LBA (28 bits), RDI = destination
;   Out:    CF clear: RDI advanced by SECTOR_SIZE
;           CF set:   error or timeout, RDI unchanged
;   Keeps:  every other register.
; -----------------------------------------------------------------------------
elf_ata_read_sector:
        push    rax
        push    rbx
        push    rcx
        push    rdx
        mov     ebx, eax                ; LBA

        ; The drive must not be busy before a new command.
        mov     ecx, ATA_TIMEOUT
        mov     dx, ATA_STATUS
.idle:
        in      al, dx
        test    al, ATA_SR_BSY
        jz      .select
        dec     ecx
        jnz     .idle
        jmp     .fail

.select:
        mov     dx, ATA_DRIVE
        mov     eax, ebx
        shr     eax, 24
        and     al, 0x0F
        or      al, ATA_DRIVE_MASTER
        out     dx, al
        call    elf_ata_delay

        mov     dx, ATA_SECCOUNT
        mov     al, 1
        out     dx, al
        mov     eax, ebx
        mov     dx, ATA_LBA_LOW
        out     dx, al                  ; LBA bits 7..0
        shr     eax, 8
        mov     dx, ATA_LBA_MID
        out     dx, al                  ; LBA bits 15..8
        shr     eax, 8
        mov     dx, ATA_LBA_HIGH
        out     dx, al                  ; LBA bits 23..16
        mov     dx, ATA_COMMAND
        mov     al, ATA_CMD_READ
        out     dx, al
        call    elf_ata_delay           ; status is valid 400 ns after a command

        mov     ecx, ATA_TIMEOUT
        mov     dx, ATA_STATUS
.poll:
        in      al, dx
        test    al, ATA_SR_BSY
        jnz     .again                  ; other bits mean nothing while busy
        test    al, ATA_SR_ERR | ATA_SR_DF
        jnz     .fail
        test    al, ATA_SR_DRQ
        jnz     .ready
.again:
        dec     ecx
        jnz     .poll
        jmp     .fail

.ready:
        mov     dx, ATA_DATA
        mov     ecx, SECTOR_SIZE / 2
        cld
        rep insw                        ; 256 words to [RDI]
        clc
        jmp     .done

.fail:
        stc
.done:
        pop     rdx                     ; (pops leave CF alone)
        pop     rcx
        pop     rbx
        pop     rax
        ret

; elf_ata_delay - wait about 400 ns: four reads of the alternate status
; register. Keeps every register.
elf_ata_delay:
        push    rax
        push    rdx
        mov     dx, ATA_ALT_STATUS
        in      al, dx
        in      al, dx
        in      al, dx
        in      al, dx
        pop     rdx
        pop     rax
        ret

; -----------------------------------------------------------------------------
; elf_map_segment - map [p_vaddr, p_vaddr + p_memsz) to p_paddr with 4 KiB
; pages. Only called for segments where p_vaddr != p_paddr.
;
;   In:     R12 = program header
;   Uses:   RAX, RCX, RDX, RSI, RDI, R8-R11. Halts with a message on error.
;
; Register use:  R8 = virtual page   R9 = physical page
;                R10 = end of the virtual range (page-aligned, exclusive)
;                R11 = page-table entry flags for this segment
; -----------------------------------------------------------------------------
elf_map_segment:
        mov     r8, [r12 + ELF_P_VADDR]
        mov     r9, [r12 + ELF_P_PADDR]

        ; Both addresses need the same offset inside a page.
        mov     rax, r8
        xor     rax, r9
        test    eax, 0xFFF
        jnz     .bad_align

        mov     r10, r8
        add     r10, [r12 + ELF_P_MEMSZ]
        jc      .bad_vaddr
        add     r10, 0xFFF
        jc      .bad_vaddr
        and     r10, -0x1000
        and     r8, -0x1000
        and     r9, -0x1000

        ; First and last byte must be canonical addresses (bits 63..47 all
        ; equal): the shifted value is then 0 or -1.
        mov     rax, r8
        sar     rax, 47
        inc     rax
        cmp     rax, 1
        ja      .bad_vaddr
        lea     rax, [r10 - 1]
        sar     rax, 47
        inc     rax
        cmp     rax, 1
        ja      .bad_vaddr

        ; Entry flags from p_flags.
        mov     r11d, ELF_PTE_PRESENT
        mov     esi, [r12 + ELF_P_FLAGS]
        test    esi, ELF_PF_W
        jz      .not_writable
        or      r11, ELF_PTE_WRITABLE
.not_writable:
        test    esi, ELF_PF_X
        jnz     .page                   ; executable: leave NX clear
        mov     ecx, LMODE_EFER_MSR
        rdmsr                           ; clobbers EAX, EDX
        test    eax, LMODE_EFER_NXE
        jz      .page                   ; NX is a reserved bit without NXE
        bts     r11, 63

.page:
        cmp     r8, r10
        jae     .done

        mov     rdi, cr3
        and     rdi, -0x1000            ; PML4
        mov     ecx, 39
        call    elf_map_descend         ; -> PDPT
        mov     ecx, 30
        call    elf_map_descend         ; -> PD
        mov     ecx, 21
        call    elf_map_descend         ; -> PT

        mov     rax, r8
        shr     rax, 12
        and     eax, 0x1FF
        lea     rsi, [rdi + rax*8]      ; the page's entry
        mov     rax, [rsi]
        test    al, ELF_PTE_PRESENT
        jz      .fresh

        ; Already mapped by an earlier segment sharing this page: it must be
        ; the same frame. Keep the more permissive of the two mappings.
        mov     rdx, ELF_PTE_ADDR_MASK
        and     rdx, rax
        cmp     rdx, r9
        jne     .bad_conflict
        mov     rdx, r11
        and     edx, ELF_PTE_WRITABLE
        or      rax, rdx
        bt      r11, 63
        jc      .store                  ; this segment is NX: keep the old NX bit
        btr     rax, 63
        jmp     .store

.fresh:
        mov     rax, r9
        or      rax, r11
.store:
        mov     [rsi], rax
        invlpg  [r8]

        add     r8, 0x1000
        add     r9, 0x1000
        jmp     .page

.done:
        ret

.bad_align:
        SERIAL_PRINT64 "[boot] elf: segment p_vaddr and p_paddr differ in their page offset - halting", 13, 10
        jmp     elf_halt
.bad_vaddr:
        SERIAL_PRINT64 "[boot] elf: segment p_vaddr range is not a canonical address range - halting", 13, 10
        jmp     elf_halt
.bad_conflict:
        SERIAL_PRINT64 "[boot] elf: two segments map the same virtual page to different memory - halting", 13, 10
        jmp     elf_halt

; elf_map_descend - one step down the page-table tree for address R8.
;
;   In:     RDI = table at this level, ECX = bit position of this level's
;           index (39 = PML4, 30 = PDPT, 21 = PD), R8 = virtual address
;   Out:    RDI = next-level table, allocated (zeroed) if it was missing
;   Uses:   RAX, RSI. Halts with a message on error.
elf_map_descend:
        mov     rax, r8
        shr     rax, cl
        and     eax, 0x1FF
        lea     rsi, [rdi + rax*8]
        mov     rax, [rsi]
        test    al, ELF_PTE_PRESENT
        jz      .alloc
        test    al, ELF_PTE_HUGE
        jnz     .bad_huge
        mov     rdi, ELF_PTE_ADDR_MASK
        and     rdi, rax
        ret

.alloc:
        ; lmode.asm zeroed the whole page-table area, so a page taken from
        ; it is already an empty table.
        mov     rdi, [rel elf_next_table]
        cmp     rdi, PAGE_TABLE_ADDR + PAGE_TABLE_SIZE
        jae     .bad_full
        lea     rax, [rdi + 0x1000]
        mov     [rel elf_next_table], rax
        mov     rax, rdi
        or      rax, ELF_PTE_PRESENT | ELF_PTE_WRITABLE
        mov     [rsi], rax              ; permissions are enforced in the PTE
        ret

.bad_huge:
        SERIAL_PRINT64 "[boot] elf: segment p_vaddr lies inside a 2 MiB mapping made by lmode.asm - halting", 13, 10
        jmp     elf_halt
.bad_full:
        SERIAL_PRINT64 "[boot] elf: out of page-table pages (raise PAGE_TABLE_SIZE) - halting", 13, 10
        jmp     elf_halt

; elf_halt - stop for good after an error message.
elf_halt:
        cli
.loop:
        hlt
        jmp     .loop

; ---- Data -------------------------------------------------------------------
        align   8
kernel_entry:
        dq      0                       ; e_entry, 0 = no kernel loaded
kernel_phys_start:
        dq      -1                      ; lowest p_paddr seen
kernel_phys_end:
        dq      0                       ; highest p_paddr + p_memsz seen
elf_next_table:
        dq      PAGE_TABLE_FIRST_FREE   ; next unused page-table page
