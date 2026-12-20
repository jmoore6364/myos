#![no_std]
#![no_main]
#![feature(abi_x86_interrupt)]
// `cargo test` has no `test` crate on this no_std target, so tests are
// `#[test_case]` functions collected into `test_main()` and run in QEMU.
#![feature(custom_test_frameworks)]
#![test_runner(crate::test_harness)]
#![reexport_test_harness_main = "test_main"]

extern crate alloc;

use core::panic::PanicInfo;
use lazy_static::lazy_static;
use spin::Mutex;

mod vga_buffer;
mod serial;
mod interrupts;
mod gdt;
mod keyboard;
mod memory;
mod time;
mod pit;
mod shell;
mod halscript;
mod vfs;
mod task;
mod context;
mod syscall;
mod process;
mod signal;
mod pipe;
mod shm;
mod sem;
mod msgq;
mod ata;
mod simplefs;
mod elf;
mod usermode;
mod ai;
mod boot_info;

lazy_static! {
    pub static ref SHELL: Mutex<shell::Shell> = Mutex::new(shell::Shell::new());
    pub static ref HAL_REPL: Mutex<halscript::Interpreter> = Mutex::new(halscript::Interpreter::new());
    pub static ref SCHEDULER: Mutex<task::Scheduler> = Mutex::new(task::Scheduler::new());
}

/// Test task functions demonstrating syscalls
extern "C" fn task_a() {
    use crate::syscall;

    for i in 0..5 {
        let msg = alloc::format!("Task A iteration {}\n", i);
        syscall::sys_print(&msg);

        // Sleep using syscall
        syscall::sleep(500); // 500ms
    }

    syscall::sys_print("Task A completed!\n");
    syscall::exit(0);
}

extern "C" fn task_b() {
    use crate::syscall;

    for i in 0..5 {
        let msg = alloc::format!("  Task B iteration {}\n", i);
        syscall::sys_print(&msg);

        // Sleep using syscall
        syscall::sleep(700); // 700ms
    }

    syscall::sys_print("  Task B completed!\n");
    syscall::exit(0);
}

extern "C" fn task_c() {
    use crate::syscall;

    for i in 0..5 {
        let msg = alloc::format!("    Task C iteration {} (time: {}s)\n", i, syscall::get_time());
        syscall::sys_print(&msg);

        // Sleep using syscall
        syscall::sleep(1000); // 1000ms
    }

    syscall::sys_print("    Task C completed!\n");
    syscall::exit(0);
}

/// User mode test task - runs in Ring 3
extern "C" fn user_mode_task() -> ! {
    use crate::syscall;

    // This task runs in Ring 3 (user mode) and demonstrates syscalls
    syscall::sys_print("🔒 USER MODE: Starting user mode task (Ring 3)\n");

    for i in 0..3 {
        let msg = alloc::format!("🔒 USER MODE: Iteration {} (time: {}s)\n", i, syscall::get_time());
        syscall::sys_print(&msg);
        syscall::sleep(800); // 800ms
    }

    syscall::sys_print("🔒 USER MODE: User mode task completed successfully!\n");
    syscall::exit(0);

    // Should never reach here
    loop {
        x86_64::instructions::hlt();
    }
}

/// Initialize test tasks for demonstrating multitasking
fn init_test_tasks() {
    let mut scheduler = SCHEDULER.lock();

    // Create three test tasks
    let task_a = task::Task::new(alloc::string::String::from("Task A"), 1, task_a);
    let task_b = task::Task::new(alloc::string::String::from("Task B"), 1, task_b);
    let task_c = task::Task::new(alloc::string::String::from("Task C"), 1, task_c);

    scheduler.add_task(task_a);
    scheduler.add_task(task_b);
    scheduler.add_task(task_c);

    println!("  Created {} tasks", scheduler.task_count());
}

/// Allocate a user mode stack
fn allocate_user_stack(size: usize) -> x86_64::VirtAddr {
    use alloc::alloc::{alloc, Layout};

    unsafe {
        let layout = Layout::from_size_align(size, 16).expect("Invalid layout");
        let ptr = alloc(layout);
        if ptr.is_null() {
            panic!("Failed to allocate user stack");
        }

        // Return the top of the stack (stacks grow downward)
        x86_64::VirtAddr::from_ptr(ptr) + size
    }
}

/// Initialize and switch to user mode task (Ring 3 demonstration)
fn test_user_mode() {
    println!("\n[TEST] Switching to user mode (Ring 3)...");
    println!("[TEST] This demonstrates kernel/user privilege separation");

    // Allocate a stack for user mode
    const USER_STACK_SIZE: usize = 4096 * 4; // 16KB
    let user_stack = allocate_user_stack(USER_STACK_SIZE);

    println!("[TEST] User stack allocated at: {:#x}", user_stack.as_u64());
    println!("[TEST] Jumping to Ring 3...\n");

    // Switch to user mode - this never returns
    unsafe {
        gdt::switch_to_usermode(user_mode_task, user_stack);
    }
}

/// Entry point for the kernel
#[no_mangle]
pub extern "C" fn _start(boot_info: &'static mut bootloader::BootInfo) -> ! {
    println!("╔════════════════════════════════════════════╗");
    println!("║          MyOS v0.1.0 - Booting...         ║");
    println!("╚════════════════════════════════════════════╝");
    println!();

    // Initialize kernel subsystems
    println!("[1/6] Initializing GDT...");
    gdt::init();

    println!("[2/6] Initializing IDT...");
    interrupts::init_idt();

    println!("[3/6] Initializing PIC...");
    unsafe { interrupts::PICS.lock().initialize() };
    // Mask all hardware IRQs except Timer (IRQ0) and Keyboard (IRQ1).
    // The ATA driver uses PIO polling and has no IRQ handler, so leaving the
    // disk interrupt (IRQ14) unmasked would raise a Segment-Not-Present fault
    // the instant interrupts are enabled. 0xFC = keep IRQ0/IRQ1, mask the rest
    // (including IRQ2 cascade, which disables the slave PIC / IRQ8-15).
    unsafe { interrupts::PICS.lock().write_masks(0xFC, 0xFF) };

    println!("[4/6] Initializing memory...");
    // Serial proof of the handoff: which loader called us and what it passed.
    boot_info::log(boot_info);
    memory::init(boot_info);

    println!("[5/7] Initializing time...");
    time::init();

    println!("[6/7] Initializing PIT...");
    pit::init();

    println!("[7/11] Initializing process subsystem...");
    process::init();

    println!("[8/12] Initializing ATA disk driver...");
    ata::init();

    println!("[9/12] Initializing filesystem...");
    simplefs::init();

    // Load the on-device AI model from the optional slave drive (#28). No-op if
    // the model image isn't attached, so a normal boot is unaffected.
    ai::init();

    println!("[10/12] Enabling interrupts...");
    x86_64::instructions::interrupts::enable();

    // The demo tasks are skipped in the test build so the scheduler does not
    // preempt the test run or interleave its output.
    #[cfg(not(test))]
    {
        println!("[11/12] Creating test tasks...");
        init_test_tasks();
    }

    println!("[12/12] Starting scheduler...");

    println!();
    println!("✓ Kernel initialized successfully!");
    // println! only reaches the VGA screen; the Boot check reads the serial port.
    serial_println!("Kernel initialized");
    println!();
    println!("Welcome to MyOS - The AI-Powered Operating System");
    println!("System Information:");
    println!("  Architecture: x86_64");
    println!("  Build: Development");
    println!("  Features: Interrupts, Memory Management, Keyboard Input");
    println!();
    println!("Type 'help' for available commands");
    println!();

    #[cfg(test)]
    test_main();

    // --- AI demo: round-trip a prompt through the AI syscall (INT 0x80). ---
    // Proves the model is reachable as a kernel primitive. With the model drive
    // attached (#28) this runs real on-device inference; otherwise it echoes via
    // the stub (#11).
    if ai::is_ready() {
        println!("[#28] on-device inference, ai(\"Once upon a time\"):");
        ai::generate_streaming("Once upon a time", 48);
        println!();
    } else {
        println!("[#11] ai(\"hi\") via INT 0x80 -> {}", syscall::ai("hi"));
    }
    println!();

    // Print initial shell prompt
    print!("> ");

    // Main kernel loop
    loop {
        x86_64::instructions::hlt();
    }
}

/// Panic handler
#[cfg(not(test))]
#[panic_handler]
fn panic(info: &PanicInfo) -> ! {
    // Serial first, so a failed boot is visible in the headless Boot check.
    serial_println!("[kernel] PANIC: {}", info);
    println!("{}", info);
    loop {
        x86_64::instructions::hlt();
    }
}

#[cfg(test)]
#[panic_handler]
fn panic(info: &PanicInfo) -> ! {
    serial_println!("[failed]\n");
    serial_println!("Error: {}\n", info);
    exit_qemu(QemuExitCode::Failed);
    loop {
        x86_64::instructions::hlt();
    }
}

/// A test case that reports its own name and result on the serial port.
#[cfg(test)]
pub trait Testable {
    fn run(&self);
}

#[cfg(test)]
impl<T: Fn()> Testable for T {
    fn run(&self) {
        serial_print!("{}...\t", core::any::type_name::<T>());
        self();
        serial_println!("[ok]");
    }
}

#[cfg(test)]
pub fn test_harness(tests: &[&dyn Testable]) {
    serial_println!("Running {} tests", tests.len());
    for test in tests {
        test.run();
    }
    serial_println!("All {} tests passed", tests.len());
    exit_qemu(QemuExitCode::Success);
}

#[cfg_attr(not(test), allow(dead_code))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
pub enum QemuExitCode {
    Success = 0x10,
    Failed = 0x11,
}

#[cfg_attr(not(test), allow(dead_code))]
pub fn exit_qemu(exit_code: QemuExitCode) {
    use x86_64::instructions::port::Port;

    unsafe {
        let mut port = Port::new(0xf4);
        port.write(exit_code as u32);
    }
}
