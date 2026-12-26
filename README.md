# ImplusOS

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

ImplusOS is a hobby operating system for **x86_64** and **arm64**. It has its
own kernel, boot manager, C library and desktop, and it can run unmodified Linux
programs, including Chromium, Firefox and Wine.

Most of the code was written with the help of AI coding tools.

## Features

- **Kernel**: monolithic with loadable driver modules, SMP, copy-on-write
  `fork`, KASLR, W^X and page-table isolation
- **Boot**: UEFI on both CPUs, legacy BIOS on x86_64
- **Desktop**: login screen, compositing window manager with optional GPU
  acceleration, file manager, task manager
- **Linux programs**: x86_64, AArch64 and i386 system calls, and a translator
  that runs x86_64 programs on arm64 and the reverse
- **Windows programs**: through Wine
- **Filesystems**: FAT32 and ext2/3/4 (read and write), ISO9660 and UDF
  (read-only)
- **Network**: IPv4, TCP, UDP, DHCP, DNS, USB Wi-Fi
- **Hardware**: PCI, USB, AHCI, NVMe, VirtIO, HD Audio and more; see the
  [overview](Docs/Architecture/Overview.md#supported-hardware)

ImplusOS is developed and tested in QEMU. Treat real hardware as untested, and
do not rely on it for data you care about.

## Getting started

These steps are for macOS on Apple silicon, with the arm64 build.

**1. Get the source.** The components are git submodules.

```bash
git clone --recurse-submodules https://github.com/ImplusOS/ImplusOS.git
cd ImplusOS
```

**2. Install the tools.**

```bash
brew install make nasm mtools llvm lld shared-mime-info \
  aarch64-elf-gcc aarch64-elf-binutils x86_64-elf-gcc x86_64-elf-binutils
git clone --recurse-submodules https://github.com/tianocore/edk2.git ~/edk2
make -C ~/edk2/BaseTools
```

To run the arm64 image you also need a QEMU built with virgl, installed as the
Homebrew formula `qemu-virgl` from a third-party tap.

**3. Build an image and start it.**

```bash
gmake image_livecd ARCH=arm64
gmake run_uefi_disk ARCH=arm64
```

The first build downloads Debian packages and takes much longer than later
ones. The kernel log appears in the terminal, and ImplusOS asks you to create an
account when it starts.

For x86_64, use `ARCH=x86_64`. Chromium, Firefox, Discord and BusyBox are not in
the repository. [Build and Images](Docs/Architecture/Build_and_Images.md)
explains how to add them, and lists every target and option.

## Common commands

| Command | Result |
|---|---|
| `gmake kernel ARCH=arm64` | Builds only the kernel |
| `gmake image_livecd ARCH=arm64` | Builds or updates `Image/ImplusOS-arm64-LiveCD.img` |
| `gmake image ARCH=arm64` | Builds the install media |
| `gmake run_uefi_disk ARCH=arm64` | Starts the LiveCD image in QEMU |
| `gmake run_bios_cdrom ARCH=x86_64` | Starts it through a legacy BIOS |
| `gmake clean` | Deletes `Build/` and `Image/` |

> **Do not share an image you have used.** The image is also the system's disk.
> It holds your account, your files and any logins you made. To share one, build
> it with `IMAGE_REBUILD=1` and do not start it first.

## Repository layout

| Path | Contents |
|---|---|
| `BootLoader/`, `BootManager/` | Boot programs for UEFI and BIOS |
| `Kernel/` | Kernel and driver modules |
| `Userland/` | Init, applications, UI toolkit |
| `libc/I_libc/`, `Library/` | C library; shared crypto and Unicode code |
| `RecoveryEnvironment/` | Installer |
| `Vendor/` | Third-party code and the Debian runtime |
| `Tools/` | Image builder |
| `Docs/` | Documentation and third-party licenses |

## Documentation

- [Architecture documents](Docs/README.md)
- [`AGENTS.md`](AGENTS.md): working rules for AI coding agents, also useful for
  people

## License

ImplusOS is under the [MIT license](LICENSE). Third-party software keeps its own
license; see [`Docs/OSS_License/`](Docs/OSS_License/LICENSE).
