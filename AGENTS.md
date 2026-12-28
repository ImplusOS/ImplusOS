# Agent Guide

Instructions for AI coding agents working on ImplusOS, a hobby operating system
for x86_64 and arm64. `CLAUDE.md` and `GEMINI.md` import this file; put shared
rules here.

## Before you change something

Read the document for that area. The source has no comments, so the reasons are
there.

| Area | Document |
|---|---|
| Where things are | `Docs/Architecture/Overview.md` |
| Makefile, images, QEMU | `Docs/Architecture/Build_and_Images.md` |
| Boot loader, boot manager, `Core/Kernel.c` | `Docs/Architecture/Boot_Sequence.md` |
| Processes, system calls, IPC | `Docs/Architecture/Kernel_Architecture.md` |
| Paging, allocators, user pointers | `Docs/Architecture/Memory_and_Hardening.md` |
| Anything in `Kernel/Source/Drivers/` | `Docs/Architecture/Driver_Module_Guide.md` |
| VFS, filesystems | `Docs/Architecture/VFS_and_FileSystems.md` |
| Network | `Docs/Architecture/Network_Stack.md` |
| Linux programs, translator, Wine | `Docs/Architecture/Compat_Layers.md` |
| Desktop, applications, libc | `Docs/Architecture/Userland.md` |
| How anything on the screen looks | `Docs/Design/DesignLanguage.md` |

If a document and the code disagree, the code is right. Fix the document.

## Build and run

Use GNU Make 3.82 or later (`gmake` on macOS), from the repository root.

```bash
gmake kernel ARCH=arm64            # kernel only
gmake driver_build ARCH=arm64      # driver modules
gmake app_build ARCH=arm64         # applications
gmake image_livecd ARCH=arm64      # boot image
gmake run_uefi_disk ARCH=arm64 QEMU_BOOT_SNAPSHOT=1
```

- `ARCH` defaults to `arm64`. Always pass it.
- `QEMU_BOOT_SNAPSHOT=1` keeps the test run from changing the image.
- **`gmake clean` also deletes `Image/`.** An image holds the user's accounts
  and files. Do not run `clean`, `IMAGE_REBUILD=1` or delete an image without
  being asked. To rebuild a part, delete its directory under `Build/$ARCH/`.
- Make does not notice changed flags. After changing
  `Kernel/Source/Config/Arch.mk` or `EXTRA_KERNEL_CFLAGS`, delete
  `Build/$ARCH/Kernel`.

## Checking your work

There is no automated test suite. In order of effort:

1. Build what you changed **for both CPUs** with no new warnings. Kernel code
   can be built with `CI=1`, which makes warnings errors.
2. Boot an image in QEMU and read the serial log.
3. Try the feature you changed.

Changes to system-call entry, exceptions or page tables also need a boot with
`EXTRA_KERNEL_CFLAGS=-DOS_CONFIG_KPTI=2`.

Say which of these you did. Do not report something as working if you only
compiled it.

## Submodules

`Kernel`, `BootLoader`, `BootManager`, `Library`, `libc/I_libc`, `Userland`,
`Userland/API`, `RecoveryEnvironment`, `Docs`, `Vendor/Library/freetype`,
`Vendor/Library/mbedtls` and `Vendor/Library/uacpi` are separate git repositories.

- `git status` at the root does not show which files changed inside them. Use
  `git -C Kernel status`, or `git submodule foreach --recursive git status -s`.
- Commit in the submodule first, then commit the new pointer in its parent.
  `Userland/API` has two parents above it.
- Commit or push only when asked.

## Rules for the code

**Style**

- C and assembly files contain no comments. Use clear names, and explain
  reasons in `Docs/`. Keep shebang lines in scripts.
- `snake_case` functions, `UPPER_CASE` macros, `PascalCase` file names, `g_`
  for file-level variables, 4 spaces.
- New headers start with `#pragma once`.
- The build uses `-Wconversion` and `-Wshadow`. Cast on purpose, not to silence.

**Kernel**

- No code for one application, service or device in the kernel. Put it in
  userland, a driver module or the arch layer.
- Fix Linux compatibility problems at their cause, not with a special case for
  the program that showed them.
- Reach CPU features through `arch_ops_t` or `Include/Interfaces/`, not with
  `#ifdef` in shared code.
- Copy user memory only with `copy_from_user()` and `copy_to_user()`.
- A static object's address is not physical. Use `kernel_image_to_phys()`.
- Access device registers with `Include/Interfaces/MMIO.h`.
- A blocking system call is run again from the start after it wakes.
- Return an `os_status_t` value from `Status.h` on failure.

**Things that must change together**

| If you change | Also change |
|---|---|
| `BOOT_INFO` | Both `BootInfo.h` files; rebuild the kernel and the boot manager |
| BIOS sector numbers | `Stage2_Constants.inc`, `BIOS_Handoff.h`, `Tools/fat_image.py` |
| `driver_binary_t` | API version in `DriverBinary.h`; rebuild all modules |
| System-call numbers | `Kernel/Source/Core/Syscall/Syscall.h`, `Userland/Source/Syscalls.c` and `.h` |
| `.c` files in `Userland/API/Source/` | The top-level `Makefile` and `Userland/Source/AppCommon.mk` |
| Window manager drawing code | Check `com.ImplusOS.loginui`, which compiles the same files |
| A Linux system call | The x86_64 core and the arm64 and i386 front ends |

## Do not

- commit anything in `Build/`, `Image/`, application `Resource/` directories
  that are ignored, or `Vendor/LinuxRuntime/cache`
- edit files unpacked from Debian packages; use an environment profile or our
  own desktop entry
- edit `packages.lock` by hand; run `make -C Vendor/LinuxRuntime resolve`
- write to a real disk; test with image files
- put personal data, tokens or logins in files, logs or images

## Debugging

- The serial log is on QEMU's standard output and in `/Kernel.log` on the image.
- To find a kernel panic address, subtract the printed `kernel base`, add
  `0xFFFFFFFF80000000`, and look it up in
  `Build/$ARCH/Kernel/Kernel_Main.ELF.sym`.
- If a Linux program fails on arm64, run it with `XL_NOJIT=1`. If that helps,
  the fault is in the translator.
- `AUTOSTART=<path>` at image build time starts a program at boot, which is
  useful for tests without a screen.
