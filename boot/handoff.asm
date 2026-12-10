; =============================================================================
; boot/handoff.asm - build the boot info and jump into the kernel
; =============================================================================
;
; Label:    kernel_handoff
; Reached:  from lmode.asm with `jmp`, in 64-bit long mode (bits 64).
;           Never returns.
;
; Contract:
;   In:     RAX = kernel entry point returned by load_kernel (0 = none),
;           kernel segments mapped, E820 map at E820_BUFFER_ADDR with its
;           count at E820_COUNT_ADDR, interrupts off, RSP = loader stack.
;   Does:   - if RAX is 0, print a message (SERIAL_PRINT64) and halt
;           - pick a kernel stack (KERNEL_STACK_PAGES pages right after the
;             kernel image) and check that it is usable RAM
;           - extend the physical-memory map of lmode.asm when E820 reports
;             usable RAM above PHYS_MAP_GIB GiB (one page directory per GiB)
;           - fill in the boot info at BOOT_INFO_ADDR, see "Boot info" below
;           - set CR0.WP
;   Out:    jumps to the kernel entry with
;               RDI = PHYS_MAP_OFFSET + BOOT_INFO_ADDR  (SysV first argument:
;                     `_start(boot_info: &'static mut bootloader::BootInfo)`)
;               RSP = PHYS_MAP_OFFSET + stack top - 8   (as after a `call`:
;                     RSP + 8 is 16-byte aligned; the "return address" is 0)
;               RBP = 0, interrupts off, direction flag clear.
;           The boot-info pointer and the stack use the higher-half alias of
;           their physical memory so both stay valid in page tables that only
;           share the upper half (PML4 entries 256-511) with the boot tables.
;
; Boot info (one page at BOOT_INFO_ADDR; the kernel-side mirror with
; compile-time checks of every offset below is src/boot_info.rs):
;
;   0x000  bootloader 0.9.23 `BootInfo`, features = map_physical_memory:
;          0x000  memory_map.entries          64 x 24 bytes:
;                     +0  qword start frame number
;                     +8  qword end frame number (exclusive)
;                     +16 dword region type (BI_TYPE_*), +20 dword padding
;          0x600  memory_map.next_entry_index qword: number of valid entries
;          0x608  physical_memory_offset      qword: PHYS_MAP_OFFSET
;          0x610  tls_template                3 qwords, all zero
;          0x628  _non_exhaustive             byte, zero
;   0x800  extension block (absent under bootloader 0.9; the kernel checks
;          the magic before reading it):
;          +0x00 qword magic 'MYOSBOOT'      +0x08 dword version (1)
;          +0x0C dword size of the block     +0x10 dword display kind (0 = VGA text)
;          +0x14 word  columns (80)          +0x16 word  rows (25)
;          +0x18 qword display buffer, physical (VGA_TEXT_ADDR)
;          +0x20 qword kernel_phys_start     +0x28 qword kernel_phys_end
;          +0x30 qword kernel stack bottom, physical
;          +0x38 qword kernel stack top, physical (exclusive)
;          +0x40 qword raw E820 buffer, physical
;          +0x48 dword raw E820 entry count  +0x4C dword reserved (0)
;
; Memory map handed over, ascending by start frame:
;   FrameZero   [0, 1)
;   Bootloader  low memory around the boot info and the page tables, up to
;               the kernel image (loader, stack, E820 buffer, ELF scratch)
;   BootInfo    the page at BOOT_INFO_ADDR
;   PageTable   PAGE_TABLE_ADDR .. + PAGE_TABLE_SIZE
;   Kernel      [kernel_phys_start, kernel_phys_end), rounded outward
;   KernelStack the stack chosen here
;   then every E820 entry, clipped to start at the stack top: type 1 becomes
;   Usable (rounded inward, clipped to the mapped limit), types 2-5 keep
;   their number (Reserved / AcpiReclaimable / AcpiNvs / BadMemory), any
;   other type becomes Reserved (rounded outward).
;
; Uses from other files: lmode_put_hex64, PHYS_MAP_OFFSET, PHYS_MAP_GIB,
; LMODE_PDPT_PHYS, LMODE_PTE_TABLE, LMODE_PTE_LARGE (lmode.asm); kernel_entry,
; kernel_phys_start, kernel_phys_end, elf_next_table (elf.asm); VGA_TEXT_ADDR
; (pmode.asm).
;
; Global labels defined here: kernel_handoff, handoff_add_region,
; handoff_map_full.

; ---- bootloader 0.9.23 BootInfo layout (mirror: src/boot_info.rs) -----------
BI_ENTRY_SIZE       equ 24
BI_MAX_ENTRIES      equ 64
BI_COUNT_OFF        equ 0x600           ; memory_map.next_entry_index
BI_PHYS_OFF         equ 0x608           ; physical_memory_offset
BI_TLS_OFF          equ 0x610           ; tls_template (left zero)
BI_SIZE             equ 0x630           ; size_of::<BootInfo>()

BI_TYPE_USABLE      equ 0               ; MemoryRegionType discriminants
BI_TYPE_RESERVED    equ 2               ; 2..5 equal the E820 type numbers
BI_TYPE_BAD_MEMORY  equ 5
BI_TYPE_KERNEL      equ 6
BI_TYPE_KSTACK      equ 7
BI_TYPE_PAGE_TABLE  equ 8
BI_TYPE_BOOTLOADER  equ 9
BI_TYPE_FRAME_ZERO  equ 10
BI_TYPE_EMPTY       equ 11
BI_TYPE_BOOT_INFO   equ 12

; ---- Extension block (mirror: BootInfoExt in src/boot_info.rs) --------------
BI_EXT_OFF          equ 0x800
BI_EXT_SIZE         equ 0x50
BI_EXT_MAGIC        equ 0x544F4F42534F594D  ; bytes "MYOSBOOT" in memory order
BI_EXT_VERSION      equ 1
BI_DISPLAY_VGA_TEXT equ 0

; ---- Kernel stack -----------------------------------------------------------
KERNEL_STACK_PAGES  equ 512             ; 2 MiB, the bootloader 0.9 default
HANDOFF_STACK_LIMIT equ 0x40000000      ; stack must end inside the first 1 GiB
HANDOFF_E820_USABLE equ 1

; ---- Assemble-time checks (same trick as e820.asm: nothing is emitted when
; the check holds, "TIMES value is negative" when it does not) ----------------
; 1. The extension block must fit in the boot-info page ...
        times -(((BOOT_INFO_SIZE - (BI_EXT_OFF + BI_EXT_SIZE)) >> 63) & 1) db 0
; 2. ... and start after the BootInfo struct.
        times -(((BI_EXT_OFF - BI_SIZE) >> 63) & 1) db 0
; 3. The entry array must end where the entry count starts.
        times -(((BI_COUNT_OFF - BI_MAX_ENTRIES * BI_ENTRY_SIZE) >> 63) & 1) db 0

bits 64

; -----------------------------------------------------------------------------
; kernel_handoff - see the contract at the top of this file.
;
; Register use:  R12 = kernel stack bottom (physical, page-aligned)
;                R13 = kernel stack top (physical, page-aligned, exclusive)
;                R14 = mapped limit: physical memory below it is reachable
;                      at PHYS_MAP_OFFSET
;                R15 = number of memory regions written so far
; -----------------------------------------------------------------------------
kernel_handoff:
        test    rax, rax
        jz      .no_kernel
        cld

        ; ---- 1. Kernel stack: right after the kernel image --------------
        mov     r12, [rel kernel_phys_end]
        add     r12, 0xFFF
        and     r12, -0x1000
        lea     r13, [r12 + KERNEL_STACK_PAGES * 0x1000]
        cmp     r13, HANDOFF_STACK_LIMIT
        ja      .bad_stack

        ; The whole stack must lie inside one usable E820 entry.
        mov     ecx, [E820_COUNT_ADDR]
        mov     rsi, E820_BUFFER_ADDR
.stack_scan:
        test    ecx, ecx
        jz      .bad_stack
        cmp     dword [rsi + 16], HANDOFF_E820_USABLE
        jne     .stack_next
        mov     rax, [rsi]              ; base
        cmp     rax, r12
        ja      .stack_next
        add     rax, [rsi + 8]          ; end
        jnc     .stack_end_ok
        mov     rax, -1                 ; wrapped: runs to the top of memory
.stack_end_ok:
        cmp     rax, r13
        jae     .stack_ok
.stack_next:
        add     rsi, E820_ENTRY_SIZE
        dec     ecx
        jmp     .stack_scan
.stack_ok:

        ; ---- 2. Physical-memory map: cover all usable RAM ---------------
        ; R8 = highest end address of any usable E820 entry.
        xor     r8d, r8d
        mov     ecx, [E820_COUNT_ADDR]
        mov     rsi, E820_BUFFER_ADDR
.top_scan:
        test    ecx, ecx
        jz      .top_done
        cmp     dword [rsi + 16], HANDOFF_E820_USABLE
        jne     .top_next
        mov     rax, [rsi]
        add     rax, [rsi + 8]
        jnc     .top_have
        mov     rax, -1
.top_have:
        cmp     rax, r8
        jbe     .top_next
        mov     r8, rax
.top_next:
        add     rsi, E820_ENTRY_SIZE
        dec     ecx
        jmp     .top_scan
.top_done:

        ; lmode.asm mapped GiB 0 .. PHYS_MAP_GIB-1. Add one page directory
        ; (512 x 2 MiB pages) per further GiB until R8 is covered.
        mov     ebx, PHYS_MAP_GIB       ; RBX = next GiB to map
.map_more:
        mov     r14, rbx
        shl     r14, 30                 ; mapped limit so far
        cmp     r14, r8
        jae     .map_done
        cmp     ebx, 512                ; one PDPT covers 512 GiB
        jae     .map_short
        mov     rdi, [rel elf_next_table]
        cmp     rdi, PAGE_TABLE_ADDR + PAGE_TABLE_SIZE
        jae     .map_short
        lea     rax, [rdi + 0x1000]
        mov     [rel elf_next_table], rax

        mov     rax, r14                ; first physical address of this GiB
        or      rax, LMODE_PTE_LARGE
        mov     rdx, rdi
        mov     ecx, 512
.fill_pd:
        mov     [rdx], rax
        add     rax, 0x200000
        add     rdx, 8
        dec     ecx
        jnz     .fill_pd

        or      rdi, LMODE_PTE_TABLE    ; the entry was not present before,
        mov     [LMODE_PDPT_PHYS + rbx*8], rdi  ; so no TLB flush is needed
        inc     ebx
        jmp     .map_more

.map_short:
        SERIAL_PRINT64 "[boot] handoff: warning: cannot map all RAM (raise PAGE_TABLE_SIZE); usable memory is cut at 0x"
        mov     rax, r14
        call    lmode_put_hex64
        SERIAL_PRINT64 13, 10
.map_done:

        ; ---- 3. Empty boot info -----------------------------------------
        mov     rdi, BOOT_INFO_ADDR
        mov     ecx, BOOT_INFO_SIZE / 8
        xor     eax, eax
        rep stosq

        mov     rdi, BOOT_INFO_ADDR     ; as MemoryRegion::empty() does
        mov     ecx, BI_MAX_ENTRIES
.empty_next:
        mov     dword [rdi + 16], BI_TYPE_EMPTY
        add     rdi, BI_ENTRY_SIZE
        dec     ecx
        jnz     .empty_next

        ; ---- 4. Regions the loader owns, ascending ----------------------
        xor     r15d, r15d

        xor     eax, eax
        mov     edx, 1
        mov     ecx, BI_TYPE_FRAME_ZERO
        call    handoff_add_region

        mov     eax, 1
        mov     edx, BOOT_INFO_ADDR >> 12
        mov     ecx, BI_TYPE_BOOTLOADER
        call    handoff_add_region

        mov     eax, BOOT_INFO_ADDR >> 12
        mov     edx, (BOOT_INFO_ADDR + BOOT_INFO_SIZE) >> 12
        mov     ecx, BI_TYPE_BOOT_INFO
        call    handoff_add_region

        mov     eax, (BOOT_INFO_ADDR + BOOT_INFO_SIZE) >> 12
        mov     edx, PAGE_TABLE_ADDR >> 12
        mov     ecx, BI_TYPE_BOOTLOADER
        call    handoff_add_region

        mov     eax, PAGE_TABLE_ADDR >> 12
        mov     edx, (PAGE_TABLE_ADDR + PAGE_TABLE_SIZE) >> 12
        mov     ecx, BI_TYPE_PAGE_TABLE
        call    handoff_add_region

        ; Rest of low memory and the ELF scratch area at 1 MiB.
        mov     eax, (PAGE_TABLE_ADDR + PAGE_TABLE_SIZE) >> 12
        mov     rdx, [rel kernel_phys_start]
        shr     rdx, 12
        mov     ecx, BI_TYPE_BOOTLOADER
        call    handoff_add_region

        mov     rax, [rel kernel_phys_start]
        shr     rax, 12
        mov     rdx, r12
        shr     rdx, 12
        mov     ecx, BI_TYPE_KERNEL
        call    handoff_add_region

        mov     rax, r12
        shr     rax, 12
        mov     rdx, r13
        shr     rdx, 12
        mov     ecx, BI_TYPE_KSTACK
        call    handoff_add_region

        ; ---- 5. E820 entries --------------------------------------------
        ; R9 = first frame not owned by the loader, R10 = mapped limit as a
        ; frame number, R11 = index of the first E820-derived region.
        mov     r9, r13
        shr     r9, 12
        mov     r10, r14
        shr     r10, 12
        mov     r11d, r15d

        mov     ebx, [E820_COUNT_ADDR]
        mov     rsi, E820_BUFFER_ADDR
.e820_next:
        test    ebx, ebx
        jz      .e820_done
        mov     rax, [rsi]              ; base
        mov     rdx, rax
        add     rdx, [rsi + 8]          ; end
        jnc     .e820_end_ok
        mov     rdx, -0x1000            ; wrapped: clamp to the last page
.e820_end_ok:
        mov     ecx, [rsi + 16]
        cmp     ecx, HANDOFF_E820_USABLE
        jne     .e820_other

        ; Usable: only whole frames, and only below the mapped limit.
        add     rax, 0xFFF
        jc      .e820_skip
        shr     rax, 12
        shr     rdx, 12
        cmp     rdx, r10
        jbe     .e820_usable
        mov     rdx, r10
.e820_usable:
        mov     ecx, BI_TYPE_USABLE
        jmp     .e820_clip

.e820_other:
        ; Types 2..5 carry over unchanged; anything else is Reserved.
        cmp     ecx, BI_TYPE_RESERVED
        jb      .e820_force
        cmp     ecx, BI_TYPE_BAD_MEMORY
        jbe     .e820_round
.e820_force:
        mov     ecx, BI_TYPE_RESERVED
.e820_round:
        shr     rax, 12                 ; every frame the entry touches
        add     rdx, 0xFFF
        jnc     .e820_round_ok
        mov     rdx, -1
.e820_round_ok:
        shr     rdx, 12

.e820_clip:
        cmp     rax, r9                 ; never below the kernel stack top
        jae     .e820_add
        mov     rax, r9
.e820_add:
        call    handoff_add_region      ; drops the region if it is empty
.e820_skip:
        add     rsi, E820_ENTRY_SIZE
        dec     ebx
        jmp     .e820_next
.e820_done:

        ; ---- 6. Sort the E820-derived regions by start frame ------------
        ; Insertion sort over entries R11 .. R15-1. The loader's regions
        ; before them are ascending already and end at R9. An entry is three
        ; qwords (the type dword plus its zero padding is moved as one).
        imul    rdx, r11, BI_ENTRY_SIZE
        add     rdx, BOOT_INFO_ADDR     ; RDX = first sortable slot
        lea     eax, [r11 + 1]          ; RAX = i
.sort_outer:
        cmp     eax, r15d
        jae     .sort_done
        imul    rdi, rax, BI_ENTRY_SIZE
        add     rdi, BOOT_INFO_ADDR     ; RDI = slot i
        mov     r8, [rdi]               ; key
        mov     r9, [rdi + 8]
        mov     r10, [rdi + 16]
.sort_inner:
        cmp     rdi, rdx
        jbe     .sort_place
        mov     rcx, [rdi - BI_ENTRY_SIZE]
        cmp     rcx, r8
        jbe     .sort_place
        mov     [rdi], rcx              ; shift the larger entry up one slot
        mov     rcx, [rdi - BI_ENTRY_SIZE + 8]
        mov     [rdi + 8], rcx
        mov     rcx, [rdi - BI_ENTRY_SIZE + 16]
        mov     [rdi + 16], rcx
        sub     rdi, BI_ENTRY_SIZE
        jmp     .sort_inner
.sort_place:
        mov     [rdi], r8
        mov     [rdi + 8], r9
        mov     [rdi + 16], r10
        inc     eax
        jmp     .sort_outer
.sort_done:

        cmp     byte [rel handoff_map_full], 0
        je      .map_fits
        SERIAL_PRINT64 "[boot] handoff: warning: more than 64 memory regions, the rest is not handed to the kernel", 13, 10
.map_fits:

        ; ---- 7. Scalar fields and the extension block -------------------
        mov     rbx, BOOT_INFO_ADDR
        mov     [rbx + BI_COUNT_OFF], r15
        mov     rax, PHYS_MAP_OFFSET
        mov     [rbx + BI_PHYS_OFF], rax
        ; tls_template and _non_exhaustive stay zero.

        mov     rax, BI_EXT_MAGIC
        mov     [rbx + BI_EXT_OFF + 0x00], rax
        mov     dword [rbx + BI_EXT_OFF + 0x08], BI_EXT_VERSION
        mov     dword [rbx + BI_EXT_OFF + 0x0C], BI_EXT_SIZE
        mov     dword [rbx + BI_EXT_OFF + 0x10], BI_DISPLAY_VGA_TEXT
        mov     word [rbx + BI_EXT_OFF + 0x14], 80
        mov     word [rbx + BI_EXT_OFF + 0x16], 25
        mov     qword [rbx + BI_EXT_OFF + 0x18], VGA_TEXT_ADDR
        mov     rax, [rel kernel_phys_start]
        mov     [rbx + BI_EXT_OFF + 0x20], rax
        mov     rax, [rel kernel_phys_end]
        mov     [rbx + BI_EXT_OFF + 0x28], rax
        mov     [rbx + BI_EXT_OFF + 0x30], r12
        mov     [rbx + BI_EXT_OFF + 0x38], r13
        mov     qword [rbx + BI_EXT_OFF + 0x40], E820_BUFFER_ADDR
        mov     eax, [E820_COUNT_ADDR]
        mov     [rbx + BI_EXT_OFF + 0x48], eax

        ; ---- 8. CR0.WP, as bootloader 0.9 sets it before its jump -------
        mov     rax, cr0
        bts     rax, 16
        mov     cr0, rax

        ; ---- 9. Report, then jump ---------------------------------------
        SERIAL_PRINT64 "[boot] handoff: boot info at 0x"
        mov     rax, PHYS_MAP_OFFSET
        add     rax, rbx
        call    lmode_put_hex64
        SERIAL_PRINT64 " regions=0x"
        mov     rax, r15
        call    lmode_put_hex64
        SERIAL_PRINT64 " phys offset=0x"
        mov     rax, PHYS_MAP_OFFSET
        call    lmode_put_hex64
        SERIAL_PRINT64 " stack top=0x"
        mov     rax, PHYS_MAP_OFFSET
        add     rax, r13
        call    lmode_put_hex64
        SERIAL_PRINT64 " entry=0x"
        mov     rax, [rel kernel_entry]
        call    lmode_put_hex64
        SERIAL_PRINT64 13, 10

        mov     rax, PHYS_MAP_OFFSET
        lea     rdi, [rax + rbx]        ; RDI = boot info, higher-half alias
        lea     rsp, [rax + r13]        ; kernel stack, higher-half alias
        xor     ebp, ebp
        cld
        push    0                       ; fake return address: RSP is now 8 mod 16
        jmp     [rel kernel_entry]

.no_kernel:
        SERIAL_PRINT64 "[boot] handoff: no kernel loaded - halting", 13, 10
        jmp     .halt
.bad_stack:
        SERIAL_PRINT64 "[boot] handoff: no usable RAM below 1 GiB for the kernel stack after the kernel image - halting", 13, 10
.halt:
        cli
.halt_loop:
        hlt
        jmp     .halt_loop

; -----------------------------------------------------------------------------
; handoff_add_region - append one region to the boot-info memory map.
;
;   In:     RAX = start frame number, RDX = end frame number (exclusive),
;           ECX = region type (BI_TYPE_*), R15 = regions written so far
;   Out:    R15 incremented when the region was stored. An empty region
;           (start >= end) is dropped. When all BI_MAX_ENTRIES slots are in
;           use the region is dropped and handoff_map_full is set.
;   Keeps:  every other register.
; -----------------------------------------------------------------------------
handoff_add_region:
        cmp     rax, rdx
        jae     .done
        cmp     r15d, BI_MAX_ENTRIES
        jae     .full
        push    rdi
        imul    rdi, r15, BI_ENTRY_SIZE
        add     rdi, BOOT_INFO_ADDR
        mov     [rdi], rax
        mov     [rdi + 8], rdx
        mov     [rdi + 16], ecx
        pop     rdi
        inc     r15d
.done:
        ret
.full:
        mov     byte [rel handoff_map_full], 1
        ret

; ---- Data -------------------------------------------------------------------
handoff_map_full:
        db      0                       ; 1 = a region did not fit in the map
