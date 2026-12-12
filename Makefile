.PHONY: build run clean test usb help

# Default target
all: build

# Build the OS
build:
	@echo "Building MyOS..."
	cargo bootimage

# NOTE: snapshot=on is required on QEMU 7+/11. The image size is not a multiple
# of the host request alignment, so QEMU refuses to open it read-write. snapshot
# mode writes to a throwaway overlay (disk changes are not persisted to the file).

# NOTE: -m 512M gives headroom for the 128 MiB kernel heap (model weights +
# activations, see AI_BACKEND.md). The old 128M was too small once the heap grew.

# Run in QEMU
run:
	@echo "Starting MyOS in QEMU..."
	qemu-system-x86_64 -drive format=raw,file=target/x86_64-myos/debug/bootimage-myos.bin,snapshot=on -m 512M -serial stdio

# Run in QEMU with KVM acceleration (Linux only)
run-kvm:
	@echo "Starting MyOS in QEMU with KVM..."
	qemu-system-x86_64 -drive format=raw,file=target/x86_64-myos/debug/bootimage-myos.bin,snapshot=on -m 512M -serial stdio -enable-kvm

# Run in release mode
run-release: build-release
	@echo "Starting MyOS (Release) in QEMU..."
	qemu-system-x86_64 -drive format=raw,file=target/x86_64-myos/release/bootimage-myos.bin,snapshot=on -m 512M -serial stdio

# Run in QEMU with the AI model attached as the primary slave drive (#28).
# Build the image first:  pwsh tools/build-model-image.ps1 -Model model.bin -Tokenizer tokenizer.bin
# (or  -Synthetic  for a tiny loader smoke-test image).
run-ai: build
	@echo "Starting MyOS in QEMU with AI model drive..."
	qemu-system-x86_64 \
		-drive format=raw,file=target/x86_64-myos/debug/bootimage-myos.bin,snapshot=on \
		-drive format=raw,file=model.img,if=ide,index=1,snapshot=on \
		-m 512M -serial stdio

# Build release version
build-release:
	@echo "Building MyOS (Release)..."
	cargo bootimage --release

# Run tests
test:
	@echo "Running tests..."
	cargo test

# Clean build artifacts
clean:
	@echo "Cleaning build artifacts..."
	cargo clean

# Create VirtualBox VDI image
vdi: build
	@echo "Creating VirtualBox VDI image..."
	qemu-img convert -f raw -O vdi target/x86_64-myos/debug/bootimage-myos.bin myos.vdi
	@echo "VDI created: myos.vdi"

# Write to USB drive (BE CAREFUL!)
usb: build
	@echo "⚠️  WARNING: This will erase the USB drive!"
	@read -p "Enter USB device path (e.g., /dev/sdb): " device && \
	sudo dd if=target/x86_64-myos/debug/bootimage-myos.bin of=$$device bs=4M status=progress && sync
	@echo "✓ USB drive created successfully"

# Show help
help:
	@echo "MyOS Build System"
	@echo ""
	@echo "Available targets:"
	@echo "  make build         - Build the OS"
	@echo "  make run           - Run in QEMU"
	@echo "  make run-ai        - Run in QEMU with the AI model drive (model.img, #28)"
	@echo "  make run-kvm       - Run in QEMU with KVM (faster, Linux only)"
	@echo "  make run-release   - Run optimized release build"
	@echo "  make test          - Run tests"
	@echo "  make vdi           - Create VirtualBox VDI image"
	@echo "  make usb           - Write to USB drive (⚠️  destructive!)"
	@echo "  make clean         - Clean build artifacts"
	@echo "  make help          - Show this help"

# Install dependencies
install-deps:
	@echo "Installing build dependencies..."
	rustup default nightly
	rustup component add rust-src llvm-tools-preview
	cargo install bootimage
	@echo "✓ Dependencies installed"
	@echo ""
	@echo "Don't forget to install QEMU:"
	@echo "  Ubuntu/Debian: sudo apt install qemu-system-x86"
	@echo "  macOS: brew install qemu"
	@echo "  Windows: choco install qemu"

# ---- Custom bootloader (boot/) ----------------------------------------------
# Separate from the `cargo bootimage` targets above, which still boot the kernel
# through vendor/bootloader. Needs NASM (see WINDOWS.md, "Custom bootloader").
.PHONY: boot-image run-boot boot-check

# Assemble boot/stage1.asm + boot/stage2.asm into target/boot/myos-boot.img
# (stage 1 in sector 0, stage 2 from sector 1, kernel ELF at KERNEL_LBA if built).
boot-image:
	@echo "Building custom boot image..."
	pwsh tools/build-boot.ps1

# Boot the custom image in QEMU; the loader's sign-of-life goes to the serial port.
run-boot: boot-image
	@echo "Starting custom boot image in QEMU..."
	qemu-system-x86_64 -drive format=raw,file=target/boot/myos-boot.img,snapshot=on -serial stdio -m 512M

# Build the kernel ELF, put it in the custom image and boot it without a window.
# The handoff is proven by the serial lines "[boot] handoff: boot info at ..."
# followed by "[kernel] boot info at ... loader=custom". Stop QEMU with Ctrl+C.
boot-check:
	@echo "Building the kernel and the custom boot image..."
	cargo build
	pwsh tools/build-boot.ps1
	qemu-system-x86_64 -drive format=raw,file=target/boot/myos-boot.img,snapshot=on -m 512M -serial stdio -display none -no-reboot
