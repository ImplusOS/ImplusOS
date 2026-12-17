# CLAUDE.md — ImplusOS Project Guide for Claude Code

*Last reviewed: 2026-12-12*

## Project Overview

ImplusOS is a hobby operating system with a **monolithic kernel** and loadable
driver modules (position-independent ELF shared objects), a minimal freestanding
C library, and userland applications that reach the kernel through an
architecture-specific trap ABI.

- **Architectures**: `x86_64` (Long Mode) — primary, regularly booted in QEMU —
  and `arm64` (AArch64) — boots to the desktop in QEMU `virt` (TCG and macOS
  HVF; SMP via PSCI, GICv2/v3). Device registers on arm64 go through
  `Kernel/Source/include/interfaces/mmio.h` (HVF cannot replay writeback MMIO). The default build target is `x86_64`; pass `ARCH=arm64` to
  target AArch64. The bundled foreign Linux binaries (Xorg/xterm, Chromium,
  dash, Wine, ...) are x86_64 builds; the arm64 image bundles the same
  x86_64 runtime and runs it under the translator (below), slowly.
  The kernel itself runs three Linux ABIs: x86_64 and i386 (32-bit
  compatibility mode, `int $0x80`) on x86_64, AArch64 (PIE only) on arm64 --
  see `Docs/Architecture/Compat_Layers.md` §6. A Linux ELF for the *other*
  CPU (x86_64 on arm64, AArch64 on x86_64) is run by the user-mode CPU
  translator `Userland/Application/Translator` (interpreter + syscall
  translation, qemu-user style), which exec/spawn start in its place --
  `Compat_Layers.md` §7.
  arm64 userland links libgcc for binary128 `long double` soft-fp.
- **Boot paths**: UEFI (both architectures, EDK2-based loader + boot manager)
  and legacy BIOS (x86_64 only).
- Development is expected to happen in an interactive Linux environment; builds
  may not complete in restricted/non-interactive containers.

## Repository Layout

```
ImplusOS/
├── BootLoader/            First-stage loader entry points
│   ├── x86_64/UEFI/       UEFI loader shim (EDK2 app)
│   ├── x86_64/BIOS/       BIOS loader (BiosLoader.c)
│   ├── arm64/UEFI/        AArch64 UEFI loader shim
│   └── Configuration/     EDK2 .dsc for the loader
├── BootManager/           Second-stage boot manager (loads Kernel_Main.ELF + driver/userland ELFs)
│   ├── Core/              ElfLoader, KASLR_RNG, platform abstraction
│   ├── UEFI/              UEFI entry + AArch64Trampoline.c (EL2→EL1)
│   ├── BIOS/              BIOS entry (stage2, real→long mode trampoline)
│   ├── BootManager_libc/  Tiny libc for the boot manager
│   └── Resource/          Boot logo + font staged onto the ESP
├── Kernel/
│   ├── Arch/{x86_64,arm64}/   cpu, hal, mmu, smp, timer, virt, interrupt, linker
│   ├── Boot/                  Boot progress bar (LoadBar)
│   ├── Compat/Linux/          Linux syscall-ABI compat layer + compat_registry
│   ├── Core/                  kernel_main + drm, elf, hardening, kvm, memory,
│   │                          process, sound (ALSA ABI + mixer), sync, syscall,
│   │                          sysinfo, timer, usercopy, vfs
│   ├── Debug/                 serial, printf, panic
│   ├── Drivers/               Loadable driver modules + kernel-resident driver glue
│   │   ├── Audio/{AC97,HDA,VirtIOSound}
│   │   ├── Block/{AHCI,ATA,NVMe,VirtIOBlk}
│   │   ├── Bus/{PCI,USB/{OHCI,UHCI,EHCI,XHCI,HID,MassStorage}}
│   │   ├── Display/{ImplusOS_Generic,VirtIO}
│   │   ├── FileSystem/{FAT32,exFAT,ISO9660,UDF,ExtFS}
│   │   ├── Input/PS2
│   │   ├── NIC/{VirtIONet,I219V,WiFi}
│   │   ├── Wi-Fi/AIC8800        Firmware/AIC8800  RTC/CMOS  Serial  ExampleDriver
│   │   ├── Manifest/DriverDB.txt  usb/pci VID→on-demand-module map
│   │   ├── Module/              DriverManager/BusRegistry/DeviceRegistry, *_VFS_Bridge,
│   │   │                        NetworkBuiltinDrivers, DriverSelect, resident bus gateways
│   │   └── module.mk            Shared build rules for driver modules
│   ├── IPC/                   Ring-buffer message queues + AF_UNIX (UnixSocket.c)
│   ├── MemoryManagement/      Bitmap PMM, kernel heap, DMA allocator
│   ├── Network/               ethernet, arp, ipv4, icmp, udp, tcp, network_main
│   ├── Platform/              acpi, interrupt, io (block layer over BlockManager), timer
│   ├── config/arch.mk         Per-architecture compiler/linker flags
│   └── include/               interfaces/arch_ops.h, kernel/{status.h,config.h,
│                              boot_info.h,interfaces/vfs_types.h}
├── Library/                 Shared source library, compiled into BOTH kernel and userland
│   ├── Crypto/              AES(-GCM/CBC/CTR), ChaCha20-Poly1305, SHA2, HMAC, HKDF,
│   │                        PBKDF2, RSA (PKCS1v15/PSS), ECDSA, ECDHE, Ed25519, X25519,
│   │                        X509(+verify), ASN1, Base64, Hex, CSPRNG, OCSP/CRL,
│   │                        TLS record layer + TLS 1.3 key schedule
│   ├── Unicode/{CP932,UTF8}
│   └── Identifier/UUID
├── Userland/
│   ├── API/                 Typed syscall wrappers (File.h, Graphics.h, Input.h,
│   │                        Socket.h, Audio.h, WiFi.h, OSDebug.h, ...) + helper
│   │                        libs (FreeType.c), the UI toolkit (UI.c) and desktop theme (Theme.c)
│   ├── Application/         com.ImplusOS.windowmanager, com.ImplusOS.sysnotif, BusyBox,
│   │                        Translator (x86_64 <-> AArch64 Linux program translator)
│   ├── RootFS/              Plain files staged into every image root (etc/: passwd,
│   │                        nsswitch.conf, fonts/fonts.conf, ...; not kernel-generated)
│   ├── Syscalls.c/.h        Unified syscall wrapper
│   ├── Userland.c           Init process (_start entry point)
│   └── Userland.ld          Linker script for userland ELFs
├── libc/I_libc/             Minimal freestanding C library
│   ├── include/             string.h, stdlib.h, stdio.h, math.h, errno.h + POSIX-ish
│   │                        headers (unistd.h, fcntl.h, pthread.h, sys/socket.h, ...)
│   └── src/sys/{x86_64,arm64}/hal_syscall.c   arch trap implementation
├── RecoveryEnvironment/     Recovery.c + Makefile (minimal init used by the install media)
├── Vendor/
│   ├── Header/              stb_truetype.h, stb_image.h
│   └── Library/             freetype (built by Vendor/Library/Makefile)
├── Docs/                    Architecture/, Others/, Images/, OSS_License/
├── Makefile                 Top-level build orchestrator
└── Doxyfile                 Doxygen configuration
```

## Build System

### Toolchain

```bash
sudo apt install -y build-essential nasm binutils parted \
  qemu-system-x86 qemu-system-arm dosfstools mtools python3 util-linux gdb

# Cross toolchains (Homebrew formulae are what the Makefile auto-detects;
# it looks under /home/linuxbrew/.linuxbrew on Linux, /opt/homebrew or
# /usr/local on macOS):
brew install x86_64-elf-gcc x86_64-elf-binutils
brew install aarch64-elf-gcc aarch64-elf-binutils   # only for ARCH=arm64
brew install gptfdisk lld
```

**macOS hosts**: run the build with `gmake` (`brew install make`; the
system `/usr/bin/make` is 3.81 and is rejected). Also `brew install nasm
mtools qemu llvm lld glib shared-mime-info` — `lld` must be the same version
as `llvm` or the EDK2 LTO link crashes. `make run_*` uses TCG + cocoa + Homebrew's EDK2 firmware there,
and Core Audio (`-audiodev coreaudio` + `hda-output`) for sound. Homebrew's
QEMU has no virgl (`virtio-gpu-gl-pci`), so the guest never reports a 3D GPU
and Chromium runs without GPU acceleration (WebGL unavailable) on a Mac --
`Docs/Others/TODO_Chromium_LinuxABI.md` §21. UTM does have virgl (ANGLE),
but its host offers no multisample textures, so Mesa caps at ES 3.0 with
GL_MAX_SAMPLES 1, ANGLE at ES 2.0, and Chromium (ES 3.0 required) still
falls back to software (§23). When `milesbuckton/qemu-virgl` is installed,
arm64 `run_*` use it with `QEMU_GPU=virgl` (`virtio-gpu-gl-pci`,
`cocoa,gl=es`); its host GL is the same ANGLE ES 3.0, so the same applies
-- the host-side virglrenderer bugs behind it are in §25.
`linux_runtime_stage` works but cannot run Linux binaries on the host, so it
stages no glibc C.UTF-8 locale-archive and no gdk-pixbuf `loaders.cache`
(and no `mime.cache` unless `update-mime-database` is installed); it logs a
WARN for each. `mime.cache` is not optional: without it gdk-pixbuf cannot
tell a PNG from anything else and every GTK3 program (gtk3-demo,
gtk3-widget-factory, gtk3-icon-browser) aborts on its first icon --
Homebrew's `shared-mime-info` provides the `update-mime-database` the
staging falls back to. (PNG/JPEG are built into Debian's gdk-pixbuf, so the
missing `loaders.cache` only costs the rarer formats.)

Building the UEFI EFI binaries additionally needs a checkout of
[EDK2](https://github.com/tianocore/edk2) at `$HOME/edk2` (override with
`EDK2_DIR=`), built once with `make -C BaseTools`. The Makefile drives EDK2 with
the `CLANGDWARF` toolchain (`EDK2_TOOLCHAIN=`, `EDK2_TARGET=RELEASE`).

### Key Build Commands

| Command | Description |
|---|---|
| `make` | Build everything for `ARCH` (bootloader shim, kernel, vendor lib, apps, drivers, init) |
| `make ARCH=arm64` | Build for AArch64 instead of x86_64 |
| `make kernel` | Build the kernel ELF only |
| `make app_build` | Build `Userland/Application/*` |
| `make driver_build` | Build all driver modules |
| `make driver_stage` | Build drivers + copy `.ELF`s into the staging dir |
| `make recovery_build` | Build the recovery-environment init |
| `make vendor_libs` | Build the vendored library (freetype) |
| `make image` | Build the install media (`Image/ImplusOS-$(ARCH)-InstallMedia.img`): a GPT disk image with one FAT32 ESP holding the whole tree, made by `Tools/fat_image.py` (mtools) |
| `make image_livecd` | Build the LiveCD (`Image/ImplusOS-$(ARCH)-LiveCD.img`), the same kind of FAT32 disk image. If the target image exists, `fat_image.py` updates it in place differentially from that image (only changed files copied/removed; user data and `Kernel.log` preserved); `IMAGE_REBUILD=1` forces a fresh image |
| `make image_livecd ARCH=arm64 LINUX_RUNTIME_TRANSLATED=0` | arm64 image without the (translated) x86_64 Linux runtime |
| `make run_uefi_usb` | Boot the LiveCD image in QEMU via UEFI, as a USB disk |
| `make run_uefi_disk` | Boot the LiveCD image in QEMU via UEFI, as a SATA (x86_64) / virtio-blk (arm64) disk; `run_uefi_cdrom` is an alias |
| `make image_livecd IMAGE_FREE_MB=16384` | Free space left on the image's volume, where `/home` (browser profiles, the Wine prefix, Steam and its games) lives; default 8192 on arm64, 4096 on x86_64. The file is sparse |
| `make verify_image` | Check the image's GPT and FAT32 (`Tools/fat_image.py verify`) |
| `make run_bios_cdrom` | Legacy BIOS boot (x86_64 only); the FAT32 image is UEFI-only, so SeaBIOS finds nothing to boot |
| `make run_uefi_disk QEMU_GPU=virgl` | Same, with a virtio-gpu-gl device: Xorg/glamor and Chromium render on the host GPU (see `Docs/Others/TODO_Chromium_LinuxABI.md` §16) |
| `make clean` | Remove `Build/` and `Image/` |

The `run_*` targets boot `Image/ImplusOS-$(ARCH)-LiveCD.img`, so run
`make image_livecd` first (or run `make edk2_bootloader edk2_bootmanager`
once to produce the EFI binaries). The guest writes to the image (it is
its root filesystem; `/Kernel.log` lives there, capped at
`OS_CONFIG_LOG_FILE_MAX_BYTES`, the previous one in `/Kernel.log.old`);
`QEMU_BOOT_SNAPSHOT=1` boots it with `snapshot=on` instead.

### Build Artifacts (`Build/$(ARCH)/`)

- `Build/$(ARCH)/Loader/BOOTX64.EFI` (or `BOOTAA64.EFI`) — UEFI loader shim
- `Build/$(ARCH)/BootManager/BOOTMANAGER.EFI` — UEFI boot manager
- `Build/$(ARCH)/Kernel/Kernel_Main.ELF` — kernel binary
- `Build/$(ARCH)/Userland/Userland.ELF` — init process
- `Build/Modules/$(ARCH)/<name>/<name>.ELF` — driver modules
- `Build/$(ARCH)/Userland/<app>/<name>.ELF` — apps
- `Image/ImplusOS-$(ARCH)-InstallMedia.img`, `Image/ImplusOS-$(ARCH)-LiveCD.img`

### Compiler / Linker Flags (`Kernel/Source/config/arch.mk`, top-level `Makefile`)

- **Kernel**: `x86_64-elf-gcc -ffreestanding -fstack-protector-strong -fPIE
  -fno-plt -fno-builtin -nostdlib -nostartfiles -nodefaultlibs -mcmodel=small
  -mno-red-zone -O2 -DKERNEL -DPLATFORM_X86_64`
  (`-DPLATFORM_ARM64` + `-mstrict-align -mno-outline-atomics
  -mgeneral-regs-only` for arm64; driver modules use the same).
- **Kernel link**: `x86_64-elf-ld -nostdlib --build-id=none -e kernel_main -pie
  --no-dynamic-linker -T Arch/x86_64/linker/linker.ld --gc-sections`
- **Userland**: freestanding, `-mcmodel=large -mno-red-zone` (x86_64) /
  `-mstrict-align -mno-outline-atomics` (arm64); linked with `Userland/Source/Userland.ld`,
  entry `_start`.
- **Driver modules**: `-fPIC -shared`; each `Makefile` is just `include ../../module.mk`.
- **Warnings**: `-Wall -Wextra -Wtype-limits -Wconversion -Wsign-conversion -Wshadow`.
  `make CI=1 ...` promotes them to `-Werror` (not clean tree-wide yet; see
  `Docs/Architecture/CI_CD.md` §3).

## Architecture Key Details

### Kernel

- **Entry point**: `kernel_main()` in `Kernel/Source/Core/kernel_main.c` gets onto a
  known-good stack, then `kernel_main_after_stack_switch()` runs the
  **19 instrumented boot phases** (`boot_profile_begin/end`, dumped over serial).
  Canonical list: `Docs/Architecture/Boot_Sequence.md`. Summary order:
  `cpu_tables → pmm → paging → heap → acpi_interrupts → timer → syscall → smp →
  driver_module_load → driver_module_critical → input_init → disk_io_init →
  fs_init → display_init → process_manager → kernel_services → userland_elf →
  driver_module_deferred → audio_network_init`.
- **Arch abstraction**: `arch_ops_t` (`Kernel/Source/include/interfaces/arch_ops.h`)
  hides x86_64/arm64 differences (`init_cpu_tables`, `get_timer_hal`,
  `virtualization_init`, `enter_user_mode`, ...). `kernel_main.c` has no
  `#ifdef PLATFORM_*` branches left for phase selection.
- **Syscall ABI**: x86_64 `SYSCALL`/`SYSRET` (num in `RAX`; args `RDI, RSI, RDX,
  R10, R8, R9`); arm64 `SVC #0` (num in `X8`; args `X0`–`X5`). Numbers in
  `Kernel/Source/Core/syscall/Syscall_Main.h`; dispatch in `Syscall_Dispatch.c`.
- **Foreign ABIs**: `Kernel/Source/Compat/` registers per-ABI syscall-number
  translators via `compat_registry`. `Kernel/Source/Compat/Linux/` implements Linux
  once in the x86_64 numbering (`Syscall_LinuxCompat.c`); `i386/` (x86_64
  kernel, `int $0x80`, ILP32) and `arm64/` (arm64 kernel, generic numbering)
  are front ends that translate into it through `linux_syscall_core()`
  (`Linux_CompatCore.h`). `ELF_Loader.c` picks `process_t.abi_mode`
  (`PROCESS_ABI_LINUX`, `_LINUX_I386` for ELFCLASS32 EM_386, `_LINUX_ARM64`);
  `PROCESS_ABI_IS_LINUX()` covers all three. i386 programs live in a reserved
  low window (`OS_CONFIG_LINUX_I386_WINDOW_*`, 256 MiB of RAM withheld at
  boot). Details: `Docs/Architecture/Compat_Layers.md` §6.
- **Foreign CPUs**: exec/spawn of an ELFCLASS64 Linux binary for the other
  CPU loads `OS_CONFIG_TRANSLATOR_DIR/<x86_64|aarch64>.ELF` instead
  (`process_foreign_translator()` in `ProcessManager_Create.c`), with argv
  `{translator, "-0", argv0, path, argv1..}`; the process keeps the guest's
  name and exe path. The translator is a static host-Linux-ABI program that
  loads and runs the guest: x86_64 guests on arm64 through a JIT to AArch64
  code (`guest/x86_64/x86_jit.c`; it needs EL0 cache maintenance, which the
  arm64 kernel enables via `SCTLR_EL1.UCI`/`UCT`), AArch64 guests on x86_64
  through a uop block engine. Details: `Compat_Layers.md` §7 and
  `Userland/Application/Translator/README.md`.
- **Error model**: kernel subsystems return `os_status_t` (int64_t); negative =
  error, mapping to errno via `os_status_to_errno()`. See
  `Kernel/Source/include/kernel/status.h`. (Some older VFS/driver APIs still return
  `bool`; migration to `os_status_t` is incremental — `TODO_OS_Refactor.md` §7.)
- **Configuration**: compile-time `#define`s in `Kernel/Source/include/kernel/config.h`.
- **No device/service policy in the kernel**: no RTC code (`CLOCK_REALTIME`
  starts from UEFI `GetTime()` passed in `BOOT_INFO.BootWallClock` and
  re-bases on the first `DEVICE_TYPE_RTC` module, `Drivers/RTC/CMOS` on a PC),
  no DHCP client (userland, `com.ImplusOS.dhcpclient`, through
  SYSCALL_NET_GET_LINK / NET_SET_IPV4 / UDP_SEND_FROM), no generated `/etc`
  files (`/etc` is a tmpfs overlay over the boot medium's, `vfs_mount_overlay()`),
  and no GPU-specific DRM UAPI (driver-private DRM commands go to
  `driver_display_t.gpu_drm_ioctl`; virtio_gpu's are in
  `Drivers/Display/VirtIO/VirtIO_Drm.c`). Status: `TODO_OS_Refactor.md` §14.
- **Process model**: per-process address space (x86_64 CR3 / arm64 TTBR0_EL1),
  capability bitmask, round-robin scheduling with timer preemption.
- **Hardening**: `-fstack-protector-strong` in the kernel; `__stack_chk_guard`
  reseeded twice at boot from RDTSC / `CNTVCT_EL0`
  (`Kernel/Source/Core/hardening/StackProtector.c`). KASLR RNG in the boot manager.
- **IPC**: ring-buffer message queues, 256 bytes/message,
  128 messages/process (`Kernel/Source/IPC/IPC_Main.h`).
- **Driver modules**: PIC ELF shared objects. The kernel hands each a
  `driver_binary_t` vtable; the module exports `driver_module_init()` returning a
  `driver_module_descriptor_t`. Kernel-resident glue (bus gateways, VFS bridges)
  lives in `Kernel/Source/Drivers/Module/`. See `Docs/Architecture/Driver_Module_Guide.md`.

### Kernel Configuration (`Kernel/Source/include/kernel/config.h`, current defaults)

| Macro | Default | Notes |
|---|---|---|
| `OS_CONFIG_PROCESS_MAX_COUNT` | 1024 | tasks (every thread takes a slot), range 1–1024 |
| `OS_CONFIG_FILE_MAX_FD` | 8192 | system-wide (global) fd table, range 4–16384. 512–1023 is skipped (inet 512–767, AF_UNIX 768–1023); Linux-ABI processes get numbers ≥1024 and native programs 0–511, so neither can use up the other's; Linux programs see per-process numbers (`Compat/Linux/Linux_FdTable.c`). AF_UNIX has 768 more endpoints at 0x8000+ for Linux-ABI processes (`UNIX_SOCK_MAX` 1024, `IPC/UnixSocket.h`), and inet 768 more sockets at 0x9000+ (`SOCKET_TABLE_SIZE` 1024, `Core/syscall/Syscall_Socket.h`) |
| `OS_CONFIG_FILE_MAX_DIR_HANDLE` | 192 | range 4–256 |
| `OS_CONFIG_SMP_MAX_CPUS` | 16 | |
| `OS_CONFIG_SMP_ENABLED` | 1 | |
| `OS_CONFIG_DRIVER_MODULE_MAX_COUNT` | 64 | |
| `OS_CONFIG_SIGNAL_HANDLER_MAX_PER_PROCESS` | 32 | |
| `OS_CONFIG_PENDING_SIGNAL_MAX_PER_PROCESS` | 32 | |
| `OS_CONFIG_LOG_FILE_MAX_BYTES` | 512 KiB | |
| `OS_CONFIG_BOOT_FADE` | 0 | fade-to-black transition disabled |
| `KERNEL_COW_FORK` | 1 | copy-on-write fork on both architectures (needed by multi-process Chromium); `-DKERNEL_COW_FORK=0` for eager copy |
| `OS_CONFIG_NET_IPV4_ADDR` / `MASK` / `GATEWAY` | 10.0.2.15 / 255.255.255.0 / 10.0.2.2 | QEMU user-net defaults |
| `OS_CONFIG_LINUX_I386_WINDOW_BASE` / `_SIZE` | 0x08000000 / 256 MiB | x86_64: address window for Linux i386 programs; its RAM is withheld at boot (0 disables) |
| `OS_CONFIG_TRANSLATOR_DIR` | `/Userland/Translator` | where exec/spawn look for `<isa>.ELF` to run a Linux program for the other CPU (`""` disables) |
| `OS_CONFIG_ARM64_WIN64_4G_WINDOW_MB` | 256 | arm64: RAM from exactly 4 GiB withheld at boot (same RAM minimum) so Wine's upward searches from 4 GiB succeed; the translator then keeps Wine's 128 TiB reserved area from it (0 disables) |
| `OS_CONFIG_ARM64_WOW64_HIGH_WINDOW_MB` / `_MIN_RAM_MB` | 1024 / 6144 | arm64: RAM in [2 GiB, 4 GiB) withheld at boot so large-address-aware 32-bit Windows programs (Wine WoW64) get more than ~1.1 GiB; taken only with at least `_MIN_RAM_MB` of RAM (0 disables) |

### Process Capabilities (`Kernel/Source/Core/process/ProcessManager.h`)

`SERIAL`, `PROCESS`, `FILE`, `MEMORY`, `INPUT`, `SIGNAL`, `IPC`, `NETWORK`,
`DISPLAY` (bits 0–8). `PROCESS_CAP_DEFAULT_MASK` grants all of them.

### Userland

- **Init process**: `Userland/Source/Userland.c` (`_start`) — renders the boot
  screen, then spawns `com.ImplusOS.loginui`, which owns the
  rest of the session (falls back to launching the window manager directly if
  the login app is missing from the image).
- **Login screen**: `com.ImplusOS.loginui` — drawn straight to the
  framebuffer before the WM exists, with the WM's own rasteriser, FreeType
  font code, icons and theme compiled in (`WM_Raster.c`, `WM_Font.c`,
  `WM_Icons.c`, `WM_Theme.c`), so it looks like the desktop: wallpaper,
  taskbar (logo, power menu, clock) and a WM-framed "サインイン" window
  (account list + password) or "ユーザーの作成" window. With no account it
  asks for one first. Accounts persist in `/home/.users.db` on the boot disk
  (`name:salt_hex:hash_hex`, PBKDF2-HMAC-SHA256 via `Library/Crypto`;
  per-boot `/var/System/users.db` only if the disk is read-only); uid =
  1000 + record index. Signing in makes `/home/<name>` (Desktop, Documents,
  Downloads, ..., XDG dirs), rewrites `/etc/passwd`/`/etc/group` in the
  overlay, writes `/run/session.{user,uid,home}` and starts the WM session.
  The rest of the system asks `Userland/API/Source/Session.h`; Linux
  launchers put HOME/XDG_* there (`linux_env_add_session()`), so browser
  profiles, Discord, the Wine prefix and downloads live in the user's
  folder — FAT32 holds their symlinks as "XSym" files. Unattended login:
  `/var/System/autologin` or `Resource/autologin.conf` (`name` or
  `name:password`; the shipped file is comments only, so test rigs must
  provide one).
- **Applications** (`Userland/Application/`, reverse-domain names): the window
  manager (`com.ImplusOS.windowmanager` — compositor, decorations, scene graph,
  theme, IPC input routing, depth-layered "spatial" wallpaper made by
  `Tools/spatial_wallpaper.py`), the notification daemon (`com.ImplusOS.sysnotif`), the DHCP client
  (`com.ImplusOS.dhcpclient`, started first by init: leases the address and
  writes `/etc/resolv.conf`, `/etc/hosts`, `/run/dhcp/lease`),
  the login screen (`com.ImplusOS.loginui`), the file manager
  (`com.ImplusOS.filemanager`, Explorer-style; runs `.exe` through Wine),
  `BusyBox`, `XdgOpen` (staged as `/usr/bin/xdg-open`; hands what Linux
  programs open — e.g. Chromium's downloads and "Show in folder" — to Wine
  for Windows programs and to the file manager for everything else), and
  `com.ImplusOS.linuxapp` (the
  generic X11 host: takes `[Title|][WxH|]/usr/bin/prog --flags` and runs any
  foreign program through `Userland/API/Source/XSession.c`). Each has its own
  `Makefile` that pulls in `Userland/Source/AppCommon.mk` -- except
  `Translator`, a static host-Linux-ABI program with its own build (staged
  as `/Userland/Translator/x86_64.ELF` on arm64, `aarch64.ELF` on x86_64).
- **Application list**: the window manager builds the Start menu and the
  desktop icons from freedesktop.org desktop entries — `/var/System/applications`,
  `.../windowmanager/Resource/Applications`, `/usr/local/share/applications`,
  `/usr/share/applications` (what `Vendor/LinuxRuntime` staged out of the Debian
  packages), in that precedence order, resolved by desktop file ID. So a Linux
  program reaches the desktop by way of a text file, not a bespoke launcher.
  Parser: `.../windowmanager/Linux/WM_DesktopEntry.c`; full description in
  `Docs/Architecture/Userland_Specification.md` §6.
  `Resource/Apps/apps.list` is now only a fallback for an image whose entries
  are missing, and `Resource/Apps/desktop.icons` seeds the desktop grid.
- **POSIX layer**: `libc/I_libc/Source/src/posix.c` maps native syscalls to
  POSIX (open/read/write/fork/exec/socket/pthread/...). Name lookup goes through
  `getaddrinfo()`/`gethostbyname()`, backed by the DNS stub resolver in
  `libc/I_libc/Source/src/resolv.c` (UDP, TCP fallback on truncation, TTL
  cache; the server is the first `nameserver` of `/etc/resolv.conf`). Applications resolve names only through `<netdb.h>`.
- **Syscall wrappers**: `Userland/API/*.h` call `Userland/Source/Syscalls.c`, which
  dispatches to `libc/I_libc/Source/src/sys/$(ARCH)/hal_syscall.c`.

### Memory Layout (User-Space, x86_64)

| Region | Start | End |
|---|---|---|
| Code | `0x4000000000` | `0x4080000000` |
| Heap | `0x4100000000` | `0x47E0000000` |
| Stack | `0x47E0000000` | `0x4800000000` (32 MiB) |

arm64 uses different bases (see `Kernel/Source/Arch/arm64/linker/linker.ld`).

## Coding Conventions

- **Language**: C11, plus NASM for x86_64 arch-specific assembly (`nasm -f elf64`).
  arm64 assembly is GAS (`.S`), built by the cross `gcc`.
- **Naming**: PascalCase for types/structs, snake_case for functions, UPPER_CASE
  for macros/constants.
- **Headers**: `#pragma once`.
- **Freestanding**: kernel and userland use `libc/I_libc/`, not a host libc.
- **Driver modules**: must be position-independent; export `driver_module_init()`.

## Testing

- Primary testing is a QEMU boot in q35 / OVMF (x86_64) or AAVMF (arm64), 4 GiB
  RAM, VirtIO-Net, XHCI USB, NVMe/AHCI storage. On arm64 `run_uefi_disk`
  attaches the image as virtio-blk (AAVMF has no AHCI driver) plus a
  `ramfb` display; the PL011 UART at 0x09000000 is the serial port.
- Serial (COM1, 115200 baud, mapped to `-serial stdio`) is the main debug
  channel; `boot_profile_dump("boot")` prints per-phase timings.
- There is no automated test suite in-tree. `Docs/Architecture/CI_CD.md`
  describes intended GitHub Actions workflows; the `.github/` directory is not
  currently committed.
- The window manager does have host-compiled unit tests:
  `make -C Userland/Application/com.ImplusOS.windowmanager test ARCH=x86_64`
  builds `Tests/*.c` against the host libc with the file and display syscalls
  stubbed out, and runs them. Worth doing before a QEMU boot.
  The file manager has the same: `make -C Userland/Application/com.ImplusOS.filemanager
  test ARCH=x86_64` (its model and its recursive copy / move / delete engine
  on a host scratch directory).

## Important Files to Know

| File | Purpose |
|---|---|
| `Kernel/Source/Core/kernel_main.c` | Kernel entry + 19-phase init sequence |
| `Kernel/Source/include/interfaces/arch_ops.h` | x86_64/arm64 abstraction vtable |
| `Kernel/Source/Core/syscall/Syscall_Main.h` | All native syscall numbers |
| `Kernel/Source/Core/syscall/Syscall_Dispatch.c` | Native syscall dispatch (giant switch) |
| `Kernel/Source/Compat/Linux/Syscall_LinuxCompat.c` | Linux syscall-ABI translation table |
| `Kernel/Source/include/kernel/config.h` | Compile-time kernel configuration |
| `Kernel/Source/include/kernel/status.h` | `os_status_t` codes + errno mapping |
| `Kernel/Source/include/kernel/interfaces/vfs_types.h` | `vfs_driver_t` contract |
| `Kernel/Source/Drivers/Module/DriverBinary.h` | Driver module API vtable |
| `Kernel/Source/Core/process/ProcessManager.h` | Process API + capabilities |
| `Userland/Source/Userland.c` | Init process |
| `Userland/Application/com.ImplusOS.windowmanager/Linux/WM_DesktopEntry.c` | Desktop-entry + icon-theme reader behind the Start menu |
| `libc/I_libc/Source/src/posix.c` | POSIX layer (incl. `getaddrinfo`) |
| `Kernel/Source/config/arch.mk` | Per-architecture compiler/linker flags |
| `Docs/Architecture/Boot_Sequence.md` | Canonical boot-phase reference |
| `Docs/Others/TODO_OS_Refactor.md` | Repo-wide refactor plan + status |
