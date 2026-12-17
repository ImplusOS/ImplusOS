# ImplusOS

ImplusOS is a hobby operating system: a monolithic **x86-64 / arm64** kernel with
loadable driver modules, a UEFI (and legacy-BIOS, on x86-64) boot path, a minimal
freestanding C library, and a small graphical userland.

The default build target is **x86_64** (the architecture that is regularly booted
and tested in QEMU). Pass `ARCH=arm64` to build for **AArch64**; arm64 boots to
the desktop in QEMU and has UEFI, SMP, GIC, MMU, virtio and Linux-ABI support.

Most of the code has been written with the help of AI coding tools.

Please do not distribute your own LiveCD images as they are. LiveCD images may contain user data, applications, and login / authentication data.

You may distribute customized LiveCD images in accordance with the license.

<p>
  <img width="480" alt="ImplusOS running in QEMU and running Linux Chromium" src="https://github.com/ImplusOS/Docs/blob/9ded82544d5296017aa2e4f82ed364afabc80ea4/Images/Demonstration/Qemu_10.2.1(Debian).png" />
</p>

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

## Architecture at a Glance

| Component | Description |
|---|---|
| **Target** | x86-64 (Long Mode); arm64 (AArch64) |
| **Boot** | UEFI via EDK2 (both arches) → boot manager → ELF64 kernel; legacy BIOS on x86-64 |
| **Kernel model** | Monolithic, with loadable driver modules (PIC ELF shared objects) |
| **Memory** | 4-level paging, bitmap PMM, kernel heap, DMA allocator, KASLR |
| **Filesystem** | Prefix-mounted VFS → FAT32 (read/write), exFAT (read-only), ISO9660/UDF (read-only), ExtFS (read/write), plus DevFS/TmpFS/ProcFS/SysFS; `/etc` is a writable tmpfs overlay over the boot medium |
| **Process model** | Per-process address space, capability-based, round-robin scheduling |
| **Syscall ABI** | x86_64 `SYSCALL`/`SYSRET`; arm64 `SVC`. Linux syscall-ABI compat layer for foreign binaries |
| **IPC** | Ring-buffer message queues (256 B/message, 128 messages/process); AF_UNIX sockets |
| **Display** | VirtIO-GPU and generic UEFI-GOP framebuffer, double-buffered |
| **Input** | PS/2 and USB HID (keyboard + mouse) |
| **Networking** | Ethernet / ARP / IPv4 / UDP / TCP / ICMP (VirtIO-Net, Intel I219-V, AIC8800 Wi-Fi); userland DHCP client and DNS; TLS primitives in `Library/Crypto` |
| **Audio** | AC97, Intel HDA, VirtIO-Sound |
| **Hardening** | Kernel stack protector, `-fPIE` kernel, boot-time KASLR RNG |
| **Debug** | COM1 serial (115200), kernel `printf`, panic handler, 19-phase boot profiler |

```
┌──────────────────────────────────────────────────────────────┐
│                     Userland (Ring 3 / EL0)                   │
│  Init → loginui → WindowManager, sysnotif                     │
├───────────────────────── SYSCALL / SVC ──────────────────────┤
│                     Kernel (Ring 0 / EL1)                     │
│  Process │ VFS (FAT32/exFAT/ISO9660/pseudo) │ IPC │ Network   │
│  ┌────────────────────────────────────────────────────────┐  │
│  │  Driver Module Manager (PIC ELF modules)               │  │
│  │  PCI · USB · Display · Input · NIC · Block · Audio · FS │  │
│  └────────────────────────────────────────────────────────┘  │
│  Memory/Paging │ GDT/IDT · EL vectors │ SMP │ ACPI/APIC/GIC   │
├──────────────────────────────────────────────────────────────┤
│   Boot Manager (UEFI / BIOS)  →  Loader shim  →  firmware     │
└──────────────────────────────────────────────────────────────┘
```

## Prerequisites

Host tools (Ubuntu/Debian; the build is meant for an interactive Linux shell):

```bash
sudo apt install -y build-essential nasm binutils parted \
  qemu-system-x86 qemu-system-arm dosfstools mtools python3 util-linux gdb
```

Cross toolchains — the Makefile auto-detects the Homebrew prefix
(`/home/linuxbrew/.linuxbrew` on Linux, `/opt/homebrew` or `/usr/local` on macOS):

```bash
brew install x86_64-elf-gcc x86_64-elf-binutils
brew install aarch64-elf-gcc aarch64-elf-binutils   # only needed for ARCH=arm64
brew install lld gptfdisk
```

The UEFI EFI binaries are built with EDK2. Check it out once and build its
BaseTools:

```bash
git clone https://github.com/tianocore/edk2.git ~/edk2
cd ~/edk2 && git submodule update --init && make -C BaseTools
```

(Override the location with `EDK2_DIR=`; the Makefile drives EDK2 with the
`CLANGDWARF` toolchain.)

## Build & Run

```bash
make                     # full build for the default arch (x86_64)
make ARCH=arm64          # full build for AArch64

make image               # install media (GPT + FAT32 disk image) -> Image/ImplusOS-x86_64-InstallMedia.img
make image_livecd        # LiveCD (GPT + FAT32 disk image)        -> Image/ImplusOS-x86_64-LiveCD.img

make run_uefi_usb        # boot the LiveCD in QEMU via UEFI, as a USB disk
make run_uefi_disk       # boot the LiveCD in QEMU via UEFI, as a SATA / virtio-blk disk
make verify_image        # check the image's GPT and FAT32

make clean
```

The `run_*` targets boot `Image/ImplusOS-$(ARCH)-LiveCD.img`, so run
`make image_livecd` first. The image is an ordinary GPT disk with one FAT32
EFI System Partition holding everything, so it can be written to a USB stick
as is (`dd`), and the running system writes to it like any disk
(`QEMU_BOOT_SNAPSHOT=1` keeps the image unchanged under QEMU).
When the target image already exists, `make image` / `make image_livecd`
update it in place from the existing image: only files whose content changed
are copied and files that left the tree are removed, while the rest of the
volume (including `/home`, `Kernel.log` and other data written by the running
system) is preserved. Use `IMAGE_REBUILD=1` to ignore the existing image and
build it from scratch. Other useful targets: `kernel`, `app_build`,
`driver_build`, `driver_stage`, `recovery_build`, `vendor_libs`,
`edk2_bootloader`, `edk2_bootmanager`.

> Building in non-interactive environments (CI containers, restricted sandboxes)
> may not work.

## Current Feature Set

- Dual-architecture kernel: **x86_64** (Long Mode) and **arm64** (AArch64),
  sharing one source tree via an `arch_ops_t` abstraction.
- UEFI boot for both arches (EDK2 loader + boot manager) plus a legacy-BIOS
  path on x86_64; boot-time KASLR.
- 19-phase instrumented boot sequence with a serial boot profiler.
- Process manager, per-process address spaces, capability-based security,
  round-robin preemptive scheduling.
- VFS with longest-prefix mounts: FAT32 (read/write), exFAT (read-only),
  ISO9660 and UDF (read-only), ExtFS (read/write), DevFS, TmpFS, ProcFS, SysFS; `/etc` is a
  writable tmpfs overlay over the boot medium's.
- Loadable PIC driver modules with runtime unload/reload:
  - Bus: PCI, USB (OHCI/UHCI/EHCI/XHCI) with HID and Mass Storage classes.
  - Block: AHCI, NVMe, VirtIO-Blk.
  - Display: VirtIO-GPU, generic UEFI-GOP framebuffer (double-buffered).
  - Input: PS/2 keyboard and mouse; USB HID.
  - NIC: VirtIO-Net, Intel I219-V, AIC8800D80 Wi-Fi (with firmware blob).
  - Audio: AC97, Intel HDA, VirtIO-Sound.
- Network stack: Ethernet, ARP, IPv4, UDP, TCP, ICMP; a userland DHCP client
  (`com.ImplusOS.dhcpclient`) and DNS resolver; a crypto library (`Library/Crypto`) with AES-GCM,
  ChaCha20-Poly1305, SHA-2, RSA, ECDSA/ECDHE, Ed25519, X25519, X.509
  verification and a TLS 1.3 record/key-schedule layer.
- IPC via ring-buffer message queues; AF_UNIX sockets.
- SMP (x86_64: APIC + AP trampoline; arm64: PSCI + GIC).
- NX paging, kernel `-fstack-protector-strong`, `-fPIE` kernel.
- Graphical userland: login screen, compositing window manager, notification daemon,
  file manager, desktop entry launchers, X11/Linux application host, BusyBox.
- POSIX layer in libc (`libc/I_libc`), including `getaddrinfo` backed by a
  DNS stub resolver.
- Linux syscall-ABI compatibility layer (`Kernel/Source/Compat/Linux/`) for x86_64,
  i386, and AArch64 Linux binaries, plus a user-mode translator for foreign CPUs.
- Berkeley socket API, pthreads, and a large POSIX surface in userland.
- Helper userland libraries: FreeType, stb_truetype, stb_image, an XML
  parser for UI layouts.

## Current Constraints

- Verified operation is QEMU-centric (x86_64: OVMF; arm64: AAVMF). Physical
  hardware is not guaranteed.
- exFAT is **read-only**.
- No automated test suite is committed. `Docs/Architecture/CI_CD.md` describes
  intended GitHub Actions workflows; the `.github/` directory is not currently
  in the tree.

## Error and Status Contract

- Kernel subsystems return `os_status_t` (`Kernel/Source/include/kernel/status.h`);
  negative values are errors.
- Userland wrappers expose `os_errno` with status-to-errno conversion.
- Some older VFS/driver APIs still return `bool`; the migration to `os_status_t`
  is incremental (`Docs/Others/TODO_OS_Refactor.md` §7).

## Documentation

- `Docs/Architecture/` — Kernel architecture, boot sequence, VFS & filesystems,
  driver module guide, network stack, compatibility layers, CI/CD.
- `Docs/Others/` — refactor plan and status, Linux-ABI / Chromium notes,
  release-note template.
- Guides for AI coding assistants: `CLAUDE.md`, `AGENTS.md`, `GEMINI.md`.
- API docs: `doxygen Doxyfile`.

## Repository Structure

```
ImplusOS/
├── BootLoader/          UEFI + BIOS first-stage loaders (x86_64/, arm64/)
├── BootManager/         Second-stage boot manager (Core/, UEFI/, BIOS/, BootManager_libc/)
├── Kernel/              Kernel source
│   ├── Arch/            x86_64/, arm64/ (cpu, hal, mmu, smp, timer, virt, interrupt)
│   ├── Compat/Linux/    Linux syscall-ABI compat layer
│   ├── Core/            kernel_main + process, vfs, syscall, elf, timer, sync,
│   │                    memory, usercopy, hardening, drm, kvm, sysinfo
│   ├── Debug/           serial, printf, panic
│   ├── Drivers/         Loadable driver modules + kernel-resident glue (Module/)
│   ├── IPC/             Message queues + AF_UNIX
│   ├── MemoryManagement/ PMM, heap, DMA
│   ├── Network/         Ethernet/ARP/IPv4/UDP/TCP/ICMP
│   ├── Platform/        ACPI, interrupt controllers, I/O protocols, timer
│   ├── config/arch.mk   Per-architecture flags
│   └── include/          Shared headers (arch_ops.h, status.h, config.h, ...)
├── Library/            Shared crypto / Unicode / UUID source, built into kernel + userland
├── Userland/           Init, API wrappers, applications
├── libc/I_libc/        Minimal freestanding C library
├── RecoveryEnvironment/ Minimal init for the install media
├── Vendor/             Header/ (stb) + Library/freetype
├── Docs/               Documentation and images
├── Makefile            Top-level build orchestrator
└── Doxyfile
```

## License

MIT — see `LICENSE`. Third-party components under `Vendor/` keep their own
licenses; see `Docs/OSS_License/`.
