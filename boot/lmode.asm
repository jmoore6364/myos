; =============================================================================
; boot/lmode.asm - switch from protected mode to 64-bit long mode
; =============================================================================
;
; Label:    enter_long_mode
; Reached:  from pmode.asm with `jmp`, in 32-bit protected mode (bits 32).
;           Never returns.
;
; Contract:
;   In:     flat 32-bit segments (CS = GDT_CODE32_SEL, data = GDT_DATA_SEL),
;           ESP = STACK_TOP, interrupts off, paging off, A20 enabled.
;   Does:   - check CPUID for long-mode support; if missing, print a message
;             (SERIAL_PRINT32) and halt
;           - zero PAGE_TABLE_ADDR .. +PAGE_TABLE_SIZE and build page tables
;             there (PML4 = first page), see "Mappings" below
;           - set CR4.PAE, load CR3, set EFER.LME (and EFER.NXE when the CPU
;             has NX), set CR0.PG
;           - far-jump through GDT_CODE64_SEL to 64-bit code (`bits 64`)
;           - reload data segments, set RSP = STACK_TOP
;           - prove 64-bit code runs: write "LM64" to the second VGA text row
;             with one 64-bit store, check EFER.LMA and the physical-memory
;             map, and print CR3 on the serial port
;   Out:    in long mode:
;               call load_kernel        ; elf.asm, returns RAX = kernel entry
;               jmp  kernel_handoff     ; handoff.asm, RAX passed through
;
; Mappings (2 MiB pages, present + writable, no 4 KiB page tables):
;
;   virtual                                   physical        via
;   0x0000_0000_0000_0000 - 0x3FFF_FFFF       0 - 1 GiB       PML4[0]
;   PHYS_MAP_OFFSET       - +PHYS_MAP_GIB GiB 0 - 4 GiB       PML4[256]
;
;   The identity map covers the loader, the stack, the page tables, VGA text
;   memory and KERNEL_LOAD_BUFFER (1 MiB + 16 MiB). The second range is the
;   "all physical memory at one offset" map the kernel expects: the kernel
;   reads the offset from its boot info (physical_memory_offset), so
;   handoff.asm must report PHYS_MAP_OFFSET there. When E820 reports usable
;   RAM above PHYS_MAP_GIB GiB, handoff.asm adds one page directory per extra
;   GiB (taken from elf_next_table) and hooks it into LMODE_PDPT_PHYS; it
;   relies on LMODE_PDPT_PHYS, LMODE_PTE_TABLE and LMODE_PTE_LARGE below.
;
; Page-table area use (pages from PAGE_TABLE_ADDR):
;
;   +0x0000  PML4          (CR3)
;   +0x1000  PDPT for PML4[0]
;   +0x2000  PD for the first 1 GiB (identity)
;   +0x3000  PDPT for PML4[256]
;   +0x4000  PHYS_MAP_GIB PDs for the physical-memory map
;   PAGE_TABLE_FIRST_FREE ...  unused and zeroed: elf.asm takes further
;                              page-table pages from here
;
; Names other files may use (preprocessor defines, each under %ifndef so
; layout.inc can take them over later without a change here):
;   PHYS_MAP_OFFSET, PHYS_MAP_GIB, PAGE_TABLE_USED_PAGES, PAGE_TABLE_FIRST_FREE
;
; Uses VGA_TEXT_ADDR and VGA_ATTR_WHITE from pmode.asm (included before this
; file). CR0.WP is left clear.
;
; Global labels defined here: enter_long_mode, lmode_put_hex64.

%ifndef PHYS_MAP_OFFSET
%define PHYS_MAP_OFFSET         0xFFFF800000000000  ; PML4[256], first higher-half address
%endif
%ifndef PHYS_MAP_GIB
%define PHYS_MAP_GIB            4                   ; GiB of physical memory mapped there (1..512)
%endif
%ifndef PAGE_TABLE_USED_PAGES
%define PAGE_TABLE_USED_PAGES   (4 + PHYS_MAP_GIB)  ; PML4, 2 PDPTs, 1 PD + PHYS_MAP_GIB PDs
%endif
%ifndef PAGE_TABLE_FIRST_FREE
%define PAGE_TABLE_FIRST_FREE   (PAGE_TABLE_ADDR + PAGE_TABLE_USED_PAGES * 0x1000)
%endif

LMODE_PML4          equ PAGE_TABLE_ADDR + 0x0000
LMODE_PDPT_LOW      equ PAGE_TABLE_ADDR + 0x1000
LMODE_PD_LOW        equ PAGE_TABLE_ADDR + 0x2000
LMODE_PDPT_PHYS     equ PAGE_TABLE_ADDR + 0x3000
LMODE_PD_PHYS       equ PAGE_TABLE_ADDR + 0x4000    ; PHYS_MAP_GIB contiguous pages

LMODE_PTE_TABLE     equ 0x03        ; present + writable (points to a table)
LMODE_PTE_LARGE     equ 0x83        ; present + writable + PS (2 MiB page)
LMODE_PML4_PHYS_IDX equ 256         ; PML4 slot of PHYS_MAP_OFFSET

LMODE_EFER_MSR      equ 0xC0000080
LMODE_EFER_LME      equ 1 << 8      ; long mode enable
LMODE_EFER_LMA      equ 1 << 10     ; long mode active (read-only)
LMODE_EFER_NXE      equ 1 << 11     ; no-execute enable

bits 32

enter_long_mode:
        ; ---- 1. Is long mode available? ---------------------------------
        ; CPUID exists if EFLAGS.ID (bit 21) can be flipped.
        pushfd
        pop     eax
        mov     ecx, eax                ; original EFLAGS
        xor     eax, 1 << 21
        push    eax
        popfd
        pushfd
        pop     eax
        push    ecx
        popfd                           ; restore original EFLAGS
        xor     eax, ecx
        test    eax, 1 << 21
        jz      .no_long_mode

        mov     eax, 0x80000000         ; highest extended leaf
        cpuid
        cmp     eax, 0x80000001
        jb      .no_long_mode

        mov     eax, 0x80000001
        cpuid
        test    edx, 1 << 29            ; LM
        jz      .no_long_mode
        mov     ebp, edx                ; keep the feature bits (NX = bit 20)

        ; ---- 2. Zero the whole page-table area --------------------------
        mov     edi, PAGE_TABLE_ADDR
        mov     ecx, PAGE_TABLE_SIZE / 4
        xor     eax, eax
        cld
        rep stosd

        ; ---- 3. Build the tables ----------------------------------------
        ; Entries are 8 bytes. Only the low dword is written where the high
        ; dword is 0, which the zeroing above already made it.

        ; Identity map of the first 1 GiB: PML4[0] -> PDPT_LOW[0] -> PD_LOW.
        mov     dword [LMODE_PML4], LMODE_PDPT_LOW | LMODE_PTE_TABLE
        mov     dword [LMODE_PDPT_LOW], LMODE_PD_LOW | LMODE_PTE_TABLE

        mov     edi, LMODE_PD_LOW
        mov     eax, LMODE_PTE_LARGE    ; physical 0, 2 MiB page
        mov     ecx, 512
.fill_low:
        mov     [edi], eax
        add     eax, 0x200000
        add     edi, 8
        dec     ecx
        jnz     .fill_low

        ; Physical-memory map: PML4[256] -> PDPT_PHYS[n] -> PD_PHYS page n.
        mov     dword [LMODE_PML4 + LMODE_PML4_PHYS_IDX * 8], LMODE_PDPT_PHYS | LMODE_PTE_TABLE

        mov     edi, LMODE_PDPT_PHYS
        mov     eax, LMODE_PD_PHYS | LMODE_PTE_TABLE
        mov     ecx, PHYS_MAP_GIB
.fill_pdpt_phys:
        mov     [edi], eax
        add     eax, 0x1000
        add     edi, 8
        dec     ecx
        jnz     .fill_pdpt_phys

        ; One loop over all PHYS_MAP_GIB * 512 entries of the contiguous PDs.
        ; Entry i maps physical i * 2 MiB: low dword = (i << 21) | flags,
        ; high dword = i >> 11 (non-zero from 4 GiB up).
        mov     edi, LMODE_PD_PHYS
        xor     ebx, ebx                ; i
.fill_phys:
        mov     eax, ebx
        shl     eax, 21
        or      eax, LMODE_PTE_LARGE
        mov     [edi], eax
        mov     eax, ebx
        shr     eax, 11
        mov     [edi + 4], eax
        add     edi, 8
        inc     ebx
        cmp     ebx, PHYS_MAP_GIB * 512
        jb      .fill_phys

        ; ---- 4. PAE, CR3, EFER.LME, paging ------------------------------
        mov     eax, cr4
        or      eax, 1 << 5             ; CR4.PAE
        mov     cr4, eax

        mov     eax, LMODE_PML4
        mov     cr3, eax

        mov     ecx, LMODE_EFER_MSR
        rdmsr
        or      eax, LMODE_EFER_LME
        test    ebp, 1 << 20            ; CPUID NX
        jz      .efer_ready
        or      eax, LMODE_EFER_NXE
.efer_ready:
        wrmsr

        mov     eax, cr0
        or      eax, 1 << 31            ; CR0.PG (PE is already set)
        mov     cr0, eax                ; long mode is now active (compatibility mode)

        ; ---- 5. Far jump into the 64-bit code segment -------------------
        jmp     GDT_CODE64_SEL:.lm64

.no_long_mode:
        SERIAL_PRINT32 "[boot] lmode: CPU has no 64-bit long mode - halting", 13, 10
        cli
.halt32:
        hlt
        jmp     .halt32

bits 64

.lm64:
        mov     ax, GDT_DATA_SEL
        mov     ds, ax
        mov     es, ax
        mov     fs, ax
        mov     gs, ax
        mov     ss, ax
        mov     rsp, STACK_TOP
        cld

        ; Proof of 64-bit mode: four VGA cells (character + attribute each)
        ; written with a single 64-bit store, on the row below "PM32".
        mov     rax, ('L') | (VGA_ATTR_WHITE << 8) | ('M' << 16) | (VGA_ATTR_WHITE << 24) | ('6' << 32) | (VGA_ATTR_WHITE << 40) | ('4' << 48) | (VGA_ATTR_WHITE << 56)
        mov     rdi, VGA_TEXT_ADDR + 160
        mov     [rdi], rax

        ; The CPU sets EFER.LMA itself once LME and PG are both on.
        mov     ecx, LMODE_EFER_MSR
        rdmsr
        test    eax, LMODE_EFER_LMA
        jz      .no_lma

        ; The PML4 must read the same through the physical-memory map as
        ; through the identity map (PML4[0] is never zero).
        mov     rsi, LMODE_PML4
        mov     rbx, PHYS_MAP_OFFSET + LMODE_PML4
        mov     rax, [rbx]
        cmp     rax, [rsi]
        jne     .bad_phys_map

        SERIAL_PRINT64 "[boot] lmode: in 64-bit long mode, paging on, CR3=0x"
        mov     rax, cr3
        call    lmode_put_hex64
        SERIAL_PRINT64 13, 10

        call    load_kernel             ; elf.asm: RAX = kernel entry (0 = none)
        jmp     kernel_handoff          ; handoff.asm: RAX passed through

.no_lma:
        SERIAL_PRINT64 "[boot] lmode: EFER.LMA is clear after enabling paging - halting", 13, 10
        jmp     .halt64

.bad_phys_map:
        SERIAL_PRINT64 "[boot] lmode: physical-memory map does not match identity map - halting", 13, 10

.halt64:
        cli
.halt64_loop:
        hlt
        jmp     .halt64_loop

; lmode_put_hex64 - print RAX as 16 upper-case hex digits on the serial port.
; 64-bit mode only. Preserves every register.
lmode_put_hex64:
        push    rax
        push    rcx
        push    rdx
        mov     rdx, rax
        mov     ecx, 16
.next:
        rol     rdx, 4                  ; next digit, most significant first
        mov     al, dl
        and     al, 0x0F
        cmp     al, 10
        jb      .digit
        add     al, 'A' - '0' - 10
.digit:
        add     al, '0'
        call    serial_putc64
        dec     ecx
        jnz     .next
        pop     rdx
        pop     rcx
        pop     rax
        ret

; Build-time check that the tables fit the reserved area. Emits no bytes
; when PAGE_TABLE_USED_PAGES <= PAGE_TABLE_SIZE / 0x1000; otherwise the count
; is negative and NASM stops with "TIMES value is negative".
        times -((PAGE_TABLE_USED_PAGES - 1) / (PAGE_TABLE_SIZE / 0x1000)) db 0
