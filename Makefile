ifeq ($(filter oneshell,$(.FEATURES)),)
$(error GNU Make >= 3.82 is required (found $(MAKE_VERSION)). On macOS: brew install make, then run 'gmake')
endif

.ONESHELL:
SHELL := /bin/bash
.SHELLFLAGS := -euxo pipefail -c

export MTOOLSRC := /dev/null

.PHONY: all kernel app_build driver_build driver_stage recovery_build install_payload \
        image image_livecd qemu_input_status qemu_vars verify_image verify_usb \
        signing_keys run_uefi_usb run_uefi_disk run_uefi_cdrom run_bios_cdrom \
        qemu_disks clean edk2_bootloader edk2_bootmanager vendor_libs linux_runtime_stage

HOST_OS := $(shell uname -s 2>/dev/null || echo Unknown)

ifeq ($(HOST_OS),Darwin)
  CP_TREE := /bin/cp -c -a
  UNAME_M := $(shell uname -m 2>/dev/null)
  ifeq ($(UNAME_M),arm64)
    HOMEBREW_PREFIX ?= /opt/homebrew
  else
    HOMEBREW_PREFIX ?= /usr/local
  endif
else ifeq ($(HOST_OS),Linux)
  CP_TREE := cp -a --reflink=auto
  HOMEBREW_PREFIX ?= /home/linuxbrew/.linuxbrew
else
  CP_TREE := cp -a
  $(warning Unsupported host OS '$(HOST_OS)'. Defaults may not work.)
  HOMEBREW_PREFIX ?= /home/linuxbrew/.linuxbrew
endif

export HOMEBREW_PREFIX

ARCH ?= arm64

BUILD_ROOT ?= Build
BUILD_DIR ?= $(BUILD_ROOT)/$(ARCH)
IMAGE_DIR := Image
IMAGE := $(IMAGE_DIR)/ImplusOS-$(ARCH)-InstallMedia.img

EDK2_DIR ?= $(HOME)/edk2
EDK2_TARGET ?= RELEASE
EDK2_TOOLCHAIN ?= CLANGDWARF

ifeq ($(ARCH),arm64)
CROSS_COMPILE ?= aarch64-elf-
EDK2_ARCH := AARCH64
BOOTLOADER_EFI := $(BUILD_DIR)/Loader/BOOTAA64.EFI
QEMU_FIRMWARE := $(CURDIR)/AAVMF_CODE.fd
USERLAND_ARCH_CFLAGS := -mstrict-align -mno-outline-atomics
USERLAND_ARCH_CXXFLAGS := -mstrict-align -mno-outline-atomics
else ifeq ($(ARCH),x86_64)
CROSS_COMPILE ?= x86_64-elf-
EDK2_ARCH := X64
BOOTLOADER_EFI := $(BUILD_DIR)/Loader/BOOTX64.EFI
QEMU_FIRMWARE := $(CURDIR)/OVMF_CODE_4M.fd
USERLAND_ARCH_CFLAGS := -mcmodel=large -mno-red-zone
USERLAND_ARCH_CXXFLAGS := -mcmodel=large -mno-red-zone
else
$(error Unsupported ARCH '$(ARCH)'. Use x86_64 or arm64.)
endif

CC := $(CROSS_COMPILE)gcc
CXX := $(CROSS_COMPILE)g++
LD := $(CROSS_COMPILE)ld
OBJCOPY := $(CROSS_COMPILE)objcopy
NASM := nasm

KERNEL_DIR   := Kernel
RECOVERY_DIR := RecoveryEnvironment/Source

KERNEL_ELF        := $(BUILD_DIR)/Kernel/Kernel.elf
BOOTMANAGER_EFI   := $(BUILD_DIR)/BootManager/BOOTMANAGER.EFI
USERLAND_INIT_ELF := $(BUILD_DIR)/Userland/Userland.elf
RECOVERY_INIT_ELF := $(BUILD_DIR)/RecoveryEnvironment/Userland.elf

INSTALL_PAYLOAD_DIR  := $(BUILD_DIR)/InstallPayload
INSTALL_PAYLOAD_ROOT := $(INSTALL_PAYLOAD_DIR)/root
INSTALL_DISK_IMAGE   := $(INSTALL_PAYLOAD_DIR)/ImplusOS-install.img
INSTALL_MANIFEST     := $(INSTALL_PAYLOAD_DIR)/MANIFEST.txt
INSTALL_DISK_IMAGE_SIZE_MB ?= 2560

IMAGE_STAGE_DIR := $(BUILD_DIR)/IMAGE_ROOT

ifeq ($(ARCH),arm64)
IMAGE_FREE_MB ?= 0
else
IMAGE_FREE_MB ?= 0
endif
IMAGE_CLUSTER_SECTORS ?= 8

define MASTER_FAT_IMAGE
	$(CURDIR)/Tools/fat_image.sh build \
		$(if $(filter 1,$(IMAGE_REBUILD)),--rebuild,) \
		--free-mb $(IMAGE_FREE_MB) \
		--cluster-sectors $(IMAGE_CLUSTER_SECTORS) \
		--label IMPLUSOS \
		$(if $(BIOS_BOOT_FILES),--bios-boot $(BIOS_BOOT_FILES),) \
		$(2) $(1)
endef

LEGACY_IMAGE_LEFTOVERS := $(BUILD_DIR)/ISO_ROOT $(IMAGE_DIR)/esp-$(ARCH).img

LINUX_RUNTIME_DIR   := Vendor/LinuxRuntime
LINUX_RUNTIME_TRANSLATED ?= 1
LINUX_RUNTIME_STAGE := $(BUILD_ROOT)/x86_64/LinuxRuntime/stage
ifeq ($(ARCH),x86_64)
LINUX_RUNTIME_SHIP := 1
else
LINUX_RUNTIME_SHIP := $(LINUX_RUNTIME_TRANSLATED)
endif
LIVECD_IMAGE := $(IMAGE_DIR)/ImplusOS-$(ARCH)-LiveCD.img

BOOT_RESOURCE_DIR := $(firstword $(wildcard BootManager/Source/Resource))
ifeq ($(BOOT_RESOURCE_DIR),)
$(error BootManager resource directory not found. Expected BootManager/Source/Resource.)
endif

ifeq ($(ARCH),x86_64)
BIOS_LOADER_SRC := BootLoader/Source/x86_64/BIOS
BIOS_MANAGER_SRC := BootManager/Source/BIOS
BIOS_BUILD_DIR := $(BUILD_DIR)/BIOS
BIOS_BOOT_FILES := $(BIOS_BUILD_DIR)/Stage1.BIN $(BIOS_BUILD_DIR)/Stage2.BIN \
	$(BIOS_BUILD_DIR)/BootManager_BIOS.BIN
BIOS_STAGE2_OBJS := $(addprefix $(BIOS_BUILD_DIR)/,Stage2_Entry.o Lowlevel.o BIOSLoader.o)
BIOS_MANAGER_OBJS := $(addprefix $(BIOS_BUILD_DIR)/,BIOSMain_Entry.o BootManager_BIOS.o \
	KASLR_RNG.o string.o)
BIOS_CFLAGS := -m32 -march=i686 -mno-sse -mno-mmx -ffreestanding -fno-builtin -fno-pic \
	-fno-stack-protector -fno-asynchronous-unwind-tables \
	--param=min-pagesize=0 -Os -g0 -Wall -Wextra -MMD -MP -I$(BIOS_MANAGER_SRC)
BIOS_NASMFLAGS := -I$(BIOS_MANAGER_SRC)/
endif

BOOTLOADER_DSC := BootLoader/Source/Configuration/ImplusOSBootLoader.dsc
BOOTMANAGER_DSC := BootManager/Source/BootManager.dsc

EDK2_OUTPUT_ROOT := $(EDK2_DIR)/Build/$(EDK2_TARGET)_$(EDK2_TOOLCHAIN)/$(EDK2_ARCH)
BOOTLOADER_MODULE_NAME := ImplusOSBootLoader
BOOTMANAGER_MODULE_NAME := BootManager

EDK2_SOURCES := $(shell find BootLoader BootManager Library/Source Vendor/Header \
	-type f ! -name '.*' ! -path '*/Resource/*' 2>/dev/null) \
	$(wildcard $(addprefix $(EDK2_DIR)/,.git/logs/HEAD Conf/target.txt Conf/tools_def.txt))

define EDK2_BUILD_MODULE
	cd $(EDK2_DIR) && \
	export PYTHON_COMMAND=python3 && \
	set +u && \
	. ./edksetup.sh && \
	set -u && \
	export WORKSPACE=$(EDK2_DIR) && \
	export PACKAGES_PATH=$(CURDIR) && \
	build \
		-a $(EDK2_ARCH) \
		-t $(EDK2_TOOLCHAIN) \
		-b $(EDK2_TARGET) \
		-p $(abspath $(1))
endef

define COPY_EDK2_OUTPUT
	src="$$(find "$(EDK2_OUTPUT_ROOT)" -type f \( -name '$(1).efi' -o -name '$(1).EFI' \) | sort | head -n 1)"; \
	if [ -z "$$src" ]; then \
		find "$(EDK2_OUTPUT_ROOT)" -type f \( -name '*.efi' -o -name '*.EFI' \) | sort || true; \
		exit 1; \
	fi; \
	mkdir -p "$(dir $(2))"; \
	cp "$$src" "$(2)"
endef

DRIVER_MAKEFILES := $(shell find Kernel/Source/Drivers -mindepth 2 -name Makefile -print 2>/dev/null | sort)
DRIVER_DIRS      := $(sort $(patsubst %/,%,$(dir $(DRIVER_MAKEFILES))))
DRIVER_MODULE_NAMES := $(shell sed -n 's/^DRIVER_NAME[[:space:]]*:=[[:space:]]*//p' $(DRIVER_MAKEFILES) 2>/dev/null | sort -u)
DRIVER_BUILD_ROOT := $(BUILD_ROOT)/Modules
DRIVER_STAGE_DIR  := $(BUILD_DIR)/Kernel/Drivers

FIRMWARE_SRC_DIR := Kernel/Source/Drivers/Firmware

ON_DEMAND_MANIFEST := Kernel/Source/Drivers/Manifest/OnDemand.txt
ON_DEMAND_DRIVER_ELFS := $(if $(wildcard $(ON_DEMAND_MANIFEST)),$(shell sed -e 's/#.*//' -e '/^[[:space:]]*$$/d' $(ON_DEMAND_MANIFEST)))
DRIVER_DB_SRC := Kernel/Source/Drivers/Manifest/DriverDB.txt

define STAGE_DRIVER_ELFS
	for f in $(DRIVER_STAGE_DIR)/*.elf; do \
		[ -e "$$f" ] || continue; \
		base=$$(basename "$$f"); \
		case " $(ON_DEMAND_DRIVER_ELFS) " in \
			*" $$base "*) cp "$$f" "$(1)/Kernel/Driver/OnDemand/";; \
			*) cp "$$f" "$(1)/Kernel/Driver/";; \
		esac; \
	done
endef

SIGNING_KEYS_DIR := $(CURDIR)/Keys
SIGNING_KEYS := $(if $(wildcard $(SIGNING_KEYS_DIR)/db.key),$(SIGNING_KEYS_DIR))

define STAGE_FILE_LIST
	python3 -I $(CURDIR)/Tools/boot_manifest.py --arch $(ARCH) \
		$(if $(SIGNING_KEYS),--keys "$(SIGNING_KEYS)") $(1)
endef

BUSYBOX_BIN := Userland/Application/BusyBox/Resource/busybox

AUTOSTART ?=
define STAGE_AUTOSTART
	if [ -n "$(AUTOSTART)" ]; then \
		mkdir -p "$(1)/Userland"; \
		printf '%s\n' $(foreach p,$(AUTOSTART),'$(p)') > "$(1)/Userland/autostart.list"; \
	fi
endef

define STAGE_POSIX_SHELL
	if [ -f $(BUSYBOX_BIN) ]; then \
		mkdir -p "$(1)/bin"; \
		cp $(BUSYBOX_BIN) "$(1)/bin/busybox"; \
		if [ -f "$(1)/usr/bin/dash" ]; then \
			cp "$(1)/usr/bin/dash" "$(1)/bin/sh"; \
		else \
			cp $(BUSYBOX_BIN) "$(1)/bin/sh"; \
		fi; \
		printf '%s\n' \
			'#!/bin/sh' \
			'# ImplusOS terminal session: app launch log + shell.' \
			'/bin/busybox cat /dev/applog &' \
			'exec /bin/sh' > "$(1)/bin/imsession"; \
		chmod +x "$(1)/bin/imsession"; \
	fi
endef

XDG_OPEN_ELF := $(BUILD_DIR)/Userland/XdgOpen/XdgOpen.elf
define STAGE_XDG_OPEN
	if [ -f $(XDG_OPEN_ELF) ]; then \
		mkdir -p "$(1)/usr/bin"; \
		cp $(XDG_OPEN_ELF) "$(1)/usr/bin/xdg-open"; \
	fi
endef

LINUX_ENV_FILES := $(wildcard Userland/API/Environment/*.env \
                              Userland/Application/*/Environment/*.env)
define STAGE_LINUX_ENV
	mkdir -p "$(1)/etc/ImplusOS/linux-env"; \
	for f in $(LINUX_ENV_FILES); do \
		dst="$(1)/etc/ImplusOS/linux-env/$$(basename "$$f")"; \
		if [ -e "$$dst" ] && ! cmp -s "$$f" "$$dst"; then \
			exit 1; \
		fi; \
		cp "$$f" "$$dst"; \
	done
endef

ROOTFS_SEED_DIR := Userland/RootFS
define STAGE_ROOTFS
	for d in $(ROOTFS_SEED_DIR)/*/; do \
		[ -d "$$d" ] || continue; \
		cp -R "$${d%/}" "$(1)/"; \
	done
endef

define STAGE_ROOTFS_FAT
	for d in $(ROOTFS_SEED_DIR)/*/; do \
		[ -d "$$d" ] || continue; \
		mcopy -s -o -i $(1) "$${d%/}" ::/; \
	done;
endef

define STAGE_FIRMWARE
	for d in $(FIRMWARE_SRC_DIR)/*/; do \
		[ -d "$$d" ] || continue; \
		name=$$(basename "$$d"); \
		mkdir -p "$(1)/Kernel/Driver/Firmware/$$name"; \
		cp -a "$$d." "$(1)/Kernel/Driver/Firmware/$$name/"; \
	done
endef

define STAGE_FIRMWARE_FAT
	for d in $(FIRMWARE_SRC_DIR)/*/; do \
		[ -d "$$d" ] || continue; \
		name=$$(basename "$$d"); \
		mmd -i $(1) "::/Kernel/Driver/Firmware/$$name"; \
		for f in "$$d"*; do \
			[ -e "$$f" ] || continue; \
			mcopy -o -i $(1) "$$f" "::/Kernel/Driver/Firmware/$$name/"; \
		done; \
	done;
endef

APP_DIRS := $(patsubst %/,%,$(filter-out $(dir $(wildcard Userland/Application/*/.nobuild)),$(dir $(wildcard Userland/Application/*/Makefile))))

LIBRARY_C_SRCS := $(shell find Library/Source -name "*.c" 2>/dev/null)

USERLAND_C_SRCS := \
	libc/I_libc/Source/src/assert.c \
	libc/I_libc/Source/src/math.c \
	libc/I_libc/Source/src/stdlib.c \
	libc/I_libc/Source/src/string.c \
	libc/I_libc/Source/src/iconv.c \
	libc/I_libc/Source/src/stdio.c \
	libc/I_libc/Source/src/errno.c \
	libc/I_libc/Source/src/posix.c \
	libc/I_libc/Source/src/resolv.c \
	libc/I_libc/Source/src/dlfcn.c \
	libc/I_libc/Source/src/sys/syscalls.c \
	libc/I_libc/Source/src/sys/$(ARCH)/hal_syscall.c \
	libc/I_libc/Source/src/sys/$(ARCH)/setjmp.c \
	$(LIBRARY_C_SRCS) \
	Userland/Source/Userland.c \
	Userland/Source/DiskUnlock.c \
	Userland/Source/Syscalls.c \
	Userland/API/Source/Keymap.c \
	Userland/API/Source/Language.c \
	Userland/API/Source/Luks.c \
	Userland/API/Source/LuksDisk.c \
	Userland/API/Source/Tpm.c \
	Userland/API/Source/DiskTpm.c \
	Userland/API/Source/LuksJson.c

USERLAND_APP_C_SRCS := \
	libc/I_libc/Source/src/assert.c \
	libc/I_libc/Source/src/math.c \
	libc/I_libc/Source/src/stdlib.c \
	libc/I_libc/Source/src/string.c \
	libc/I_libc/Source/src/iconv.c \
	libc/I_libc/Source/src/stdio.c \
	libc/I_libc/Source/src/errno.c \
	libc/I_libc/Source/src/posix.c \
	libc/I_libc/Source/src/resolv.c \
	libc/I_libc/Source/src/dlfcn.c \
	libc/I_libc/Source/src/sys/syscalls.c \
	libc/I_libc/Source/src/sys/$(ARCH)/hal_syscall.c \
	libc/I_libc/Source/src/sys/$(ARCH)/setjmp.c \
	$(LIBRARY_C_SRCS) \
	Userland/Source/Syscalls.c \
	Userland/API/Source/Theme.c \
	Userland/API/Source/FileKind.c \
	Userland/API/Source/XSession.c \
	Userland/API/Source/X11Wire.c \
	Userland/API/Source/LinuxEnv.c \
	Userland/API/Source/Session.c \
	Userland/API/Source/Settings.c \
	Userland/API/Source/Accounts.c \
	Userland/API/Source/Clipboard.c \
	Userland/API/Source/XClipboard.c \
	Userland/API/Source/XSettings.c \
	Userland/API/Source/Deflate.c \
	Userland/API/Source/Language.c \
	Userland/API/Source/Broker.c \
	Userland/API/Source/Firewall.c \
	Userland/API/Source/Power.c \
	Userland/API/Source/Png.c \
	Userland/API/Source/TimeZone.c \
	Userland/API/Source/Keymap.c \
	Userland/API/Source/Luks.c \
	Userland/API/Source/LuksDisk.c \
	Userland/API/Source/Tpm.c \
	Userland/API/Source/DiskTpm.c \
	Userland/API/Source/LuksJson.c

USERLAND_INIT_OBJS := \
	$(patsubst Userland/Source/%.c,$(BUILD_DIR)/Userland/%.o,$(filter Userland/Source/%.c,$(USERLAND_C_SRCS))) \
	$(if $(filter Userland/Source/Syscalls.c,$(USERLAND_C_SRCS)),$(BUILD_DIR)/Userland/Syscalls.o) \
	$(patsubst Userland/API/Source/%.c,$(BUILD_DIR)/Userland/API/%.o,$(filter Userland/API/Source/%.c,$(USERLAND_C_SRCS))) \
	$(patsubst libc/I_libc/Source/%.c,$(BUILD_DIR)/Userland/libc/I_libc/%.o,$(filter libc/I_libc/Source/%.c,$(USERLAND_C_SRCS))) \
	$(patsubst Library/Source/%.c,$(BUILD_DIR)/Library/%.o,$(filter Library/Source/%.c,$(USERLAND_C_SRCS)))

USERLAND_APP_OBJS := \
	$(if $(filter Userland/Source/Syscalls.c,$(USERLAND_APP_C_SRCS)),$(BUILD_DIR)/Userland/Syscalls.o) \
	$(patsubst Userland/API/Source/%.c,$(BUILD_DIR)/Userland/API/%.o,$(filter Userland/API/Source/%.c,$(USERLAND_APP_C_SRCS))) \
	$(patsubst libc/I_libc/Source/%.c,$(BUILD_DIR)/Userland/libc/I_libc/%.o,$(filter libc/I_libc/Source/%.c,$(USERLAND_APP_C_SRCS))) \
	$(patsubst Library/Source/%.c,$(BUILD_DIR)/Library/%.o,$(filter Library/Source/%.c,$(USERLAND_APP_C_SRCS)))

RECOVERY_OBJS := \
	$(BUILD_DIR)/RecoveryEnvironment/Recovery.o \
	$(BUILD_DIR)/RecoveryEnvironment/Install.o \
	$(BUILD_DIR)/RecoveryEnvironment/Fat32Image.o \
	$(USERLAND_APP_OBJS)

USERLAND_CFLAGS := \
	-I. \
	-IKernel/Source/Include \
	-Ilibc/I_libc/Source/include \
	-ILibrary/Source \
	-IVendor \
	-IVendor/Library/freetype/include \
	-fno-stack-protector -ffreestanding -fno-pic -fno-builtin \
	$(USERLAND_ARCH_CFLAGS) -nostdlib -nostartfiles -nodefaultlibs \
	-Wall -Wextra -Wtype-limits -Wconversion -Wsign-conversion -Wshadow \
	-O2 -g0 -ffunction-sections -fdata-sections -MMD -MP \
	$(EXTRA_USERLAND_CFLAGS)

USERLAND_CXXFLAGS := \
	-ffreestanding -fno-stack-protector -fno-pic -fno-builtin \
	$(USERLAND_ARCH_CXXFLAGS) -nostdlib -nostartfiles -nodefaultlibs \
	-fno-exceptions -fno-rtti \
	-Wall -Wextra -O2 -g0 -ffunction-sections -fdata-sections -MMD -MP

USERLAND_LDFLAGS := -T Userland/Source/Userland.ld -nostdlib --build-id=none --gc-sections

ifeq ($(ARCH),arm64)
USERLAND_LIBS := $(shell $(CC) -print-libgcc-file-name)
else
USERLAND_LIBS :=
endif

all: $(BOOTLOADER_EFI) $(BOOTMANAGER_EFI) $(BIOS_BOOT_FILES) kernel vendor_libs app_build driver_stage $(USERLAND_INIT_ELF)

vendor_libs:
	@$(MAKE) -C Vendor/Library ARCH=$(ARCH) CROSS_COMPILE=$(CROSS_COMPILE) TOP_BUILD_DIR="$(abspath $(BUILD_DIR))"

linux_runtime_stage:
ifeq ($(LINUX_RUNTIME_SHIP),1)
	@$(MAKE) -C $(LINUX_RUNTIME_DIR) runtime \
		STAGE_DIR="$(abspath $(LINUX_RUNTIME_STAGE))" \
		CHROME_BIN="$(abspath Userland/Application/Chromium/Resource/chrome)"
endif

kernel:
	@$(MAKE) -C Kernel ARCH=$(ARCH) BUILD_DIR=$(abspath $(BUILD_DIR)) \
		EXTRA_KERNEL_CFLAGS="$(EXTRA_KERNEL_CFLAGS)"

app_build: vendor_libs $(USERLAND_INIT_OBJS) \
	$(BUILD_DIR)/Userland/API/UI.o $(BUILD_DIR)/Userland/API/TextFace.o \
	$(BUILD_DIR)/Userland/API/XSession.o $(BUILD_DIR)/Userland/API/X11Wire.o \
	$(BUILD_DIR)/Userland/API/Theme.o $(BUILD_DIR)/Userland/API/FileKind.o \
	$(BUILD_DIR)/Userland/API/LinuxEnv.o \
	$(BUILD_DIR)/Userland/API/Session.o $(BUILD_DIR)/Userland/API/Settings.o \
	$(BUILD_DIR)/Userland/API/Accounts.o \
	$(BUILD_DIR)/Userland/API/Clipboard.o \
	$(BUILD_DIR)/Userland/API/XClipboard.o $(BUILD_DIR)/Userland/API/XSettings.o \
	$(BUILD_DIR)/Userland/API/Deflate.o \
	$(BUILD_DIR)/Userland/API/Language.o \
	$(BUILD_DIR)/Userland/API/Broker.o \
	$(BUILD_DIR)/Userland/API/Firewall.o \
	$(BUILD_DIR)/Userland/API/Power.o \
	$(BUILD_DIR)/Userland/API/Png.o \
	$(BUILD_DIR)/Userland/API/TimeZone.o $(BUILD_DIR)/Userland/API/Keymap.o \
	$(BUILD_DIR)/Userland/API/Luks.o $(BUILD_DIR)/Userland/API/LuksDisk.o \
	$(BUILD_DIR)/Userland/API/Tpm.o $(BUILD_DIR)/Userland/API/DiskTpm.o \
	$(BUILD_DIR)/Userland/API/LuksJson.o \
	$(BUILD_DIR)/Userland/API/Tls.o $(BUILD_DIR)/Userland/API/Http.o
	@set -e; \
	for dir in $(APP_DIRS); do \
			$(MAKE) -C $$dir \
				ARCH=$(ARCH) \
				CROSS_COMPILE=$(CROSS_COMPILE) \
				TOP_BUILD_DIR="$(abspath $(BUILD_DIR))" \
				USERLAND_CFLAGS="$(USERLAND_CFLAGS)" \
				USERLAND_ARCH_CFLAGS="$(USERLAND_ARCH_CFLAGS)" \
				HOMEBREW_PREFIX="$(HOMEBREW_PREFIX)"; \
		done

recovery_build: $(RECOVERY_INIT_ELF)

edk2_bootloader:
	@$(call EDK2_BUILD_MODULE,$(BOOTLOADER_DSC))

edk2_bootmanager: | edk2_bootloader
	@$(call EDK2_BUILD_MODULE,$(BOOTMANAGER_DSC))

$(BOOTLOADER_EFI): $(EDK2_SOURCES)
	@( $(call EDK2_BUILD_MODULE,$(BOOTLOADER_DSC)) )
	@mkdir -p $(dir $@)
	@$(call COPY_EDK2_OUTPUT,$(BOOTLOADER_MODULE_NAME),$@)

$(BOOTMANAGER_EFI): $(EDK2_SOURCES) | $(BOOTLOADER_EFI)
	@( $(call EDK2_BUILD_MODULE,$(BOOTMANAGER_DSC)) )
	@mkdir -p $(dir $@)
	@$(call COPY_EDK2_OUTPUT,$(BOOTMANAGER_MODULE_NAME),$@)

ifeq ($(ARCH),x86_64)
$(BIOS_BUILD_DIR)/Stage1.BIN: $(BIOS_LOADER_SRC)/Stage1.asm $(BIOS_MANAGER_SRC)/Stage2_Constants.inc
	@mkdir -p $(dir $@)
	$(NASM) -f bin $(BIOS_NASMFLAGS) $< -o $@

$(BIOS_BUILD_DIR)/Stage2_Entry.o $(BIOS_BUILD_DIR)/Lowlevel.o: \
		$(BIOS_BUILD_DIR)/%.o: $(BIOS_LOADER_SRC)/%.asm $(BIOS_MANAGER_SRC)/Stage2_Constants.inc
	@mkdir -p $(dir $@)
	$(NASM) -f elf32 $(BIOS_NASMFLAGS) $< -o $@

$(BIOS_BUILD_DIR)/BIOSMain_Entry.o: $(BIOS_MANAGER_SRC)/BIOSMain_Entry.asm $(BIOS_MANAGER_SRC)/Stage2_Constants.inc
	@mkdir -p $(dir $@)
	$(NASM) -f elf32 $(BIOS_NASMFLAGS) $< -o $@

$(BIOS_BUILD_DIR)/BIOSLoader.o: $(BIOS_LOADER_SRC)/BIOSLoader.c
	@mkdir -p $(dir $@)
	$(CC) $(BIOS_CFLAGS) -c $< -o $@

$(BIOS_BUILD_DIR)/BootManager_BIOS.o: $(BIOS_MANAGER_SRC)/BootManager_BIOS.c
	@mkdir -p $(dir $@)
	$(CC) $(BIOS_CFLAGS) -c $< -o $@

$(BIOS_BUILD_DIR)/KASLR_RNG.o: BootManager/Source/Core/KASLR_RNG.c
	@mkdir -p $(dir $@)
	$(CC) $(BIOS_CFLAGS) -c $< -o $@

$(BIOS_BUILD_DIR)/string.o: BootManager/Source/BootManager_libc/Source/string.c
	@mkdir -p $(dir $@)
	$(CC) $(BIOS_CFLAGS) -c $< -o $@

$(BIOS_BUILD_DIR)/Stage2.BIN: $(BIOS_MANAGER_SRC)/linker.ld $(BIOS_STAGE2_OBJS)
	$(LD) -m elf_i386 --no-warn-rwx-segments -T $(BIOS_MANAGER_SRC)/linker.ld $(BIOS_STAGE2_OBJS) -o $(@:.BIN=.elf)
	$(OBJCOPY) -O binary $(@:.BIN=.elf) $@

$(BIOS_BUILD_DIR)/BootManager_BIOS.BIN: $(BIOS_MANAGER_SRC)/Bootmanager_BIOS.ld $(BIOS_MANAGER_OBJS)
	$(LD) -m elf_i386 --no-warn-rwx-segments -T $(BIOS_MANAGER_SRC)/Bootmanager_BIOS.ld $(BIOS_MANAGER_OBJS) -o $(@:.BIN=.elf)
	$(OBJCOPY) -O binary $(@:.BIN=.elf) $@

-include $(BIOS_STAGE2_OBJS:.o=.d) $(BIOS_MANAGER_OBJS:.o=.d)
endif

$(BUILD_DIR)/Userland/%.o: Userland/Source/%.c
	@mkdir -p $(dir $@)
	$(CC) $(USERLAND_CFLAGS) -c $< -o $@

$(BUILD_DIR)/Userland/Syscalls.o: Userland/Source/Syscalls.c
	@mkdir -p $(dir $@)
	$(CC) $(USERLAND_CFLAGS) -c $< -o $@

$(BUILD_DIR)/Userland/API/Tls.o: USERLAND_CFLAGS += \
	-isystem Vendor/Library/mbedtls-config \
	-isystem Vendor/Library/mbedtls/include \
	-isystem Vendor/Library/mbedtls/tf-psa-crypto/include \
	-isystem Vendor/Library/mbedtls/tf-psa-crypto/drivers/builtin/include \
	-DMBEDTLS_USER_CONFIG_FILE='"ImplusOS_TLS.h"' \
	-DTF_PSA_CRYPTO_USER_CONFIG_FILE='"ImplusOS_Crypto.h"'

$(BUILD_DIR)/Userland/API/%.o: Userland/API/Source/%.c
	@mkdir -p $(dir $@)
	$(CC) $(USERLAND_CFLAGS) -c $< -o $@

$(BUILD_DIR)/Userland/libc/I_libc/%.o: libc/I_libc/Source/%.c
	@mkdir -p $(dir $@)
	$(CC) $(USERLAND_CFLAGS) -c $< -o $@

$(BUILD_DIR)/Library/%.o: Library/Source/%.c
	@mkdir -p $(dir $@)
	$(CC) $(USERLAND_CFLAGS) -c $< -o $@

$(BUILD_DIR)/Userland/%.o: Userland/Source/%.cpp
	@mkdir -p $(dir $@)
	$(CXX) $(USERLAND_CXXFLAGS) -c $< -o $@

$(USERLAND_INIT_ELF): $(USERLAND_INIT_OBJS)
	@mkdir -p $(dir $@)
	$(LD) $(USERLAND_LDFLAGS) $^ $(USERLAND_LIBS) -o $@.tmp
	$(OBJCOPY) --strip-all -R .note -R .comment $@.tmp $@
	@rm -f $@.tmp

$(BUILD_DIR)/RecoveryEnvironment/%.o: $(RECOVERY_DIR)/%.c
	@mkdir -p $(dir $@)
	$(CC) $(USERLAND_CFLAGS) $(if $(filter 1,$(RECOVERY_AUDIO_TEST)),-DRECOVERY_AUDIO_TEST) \
		-IUserland/Source -IUserland/API/Source -c $< -o $@

$(RECOVERY_INIT_ELF): $(RECOVERY_OBJS)
	@mkdir -p $(dir $@)
	$(LD) $(USERLAND_LDFLAGS) $^ $(USERLAND_LIBS) -o $@.tmp
	$(OBJCOPY) --strip-all -R .note -R .comment $@.tmp $@
	@rm -f $@.tmp

driver_build:
	@set -e; \
	for dir in $(DRIVER_DIRS); do \
		$(MAKE) -C $$dir ARCH=$(ARCH); \
	done

driver_stage: driver_build
	@mkdir -p $(DRIVER_STAGE_DIR)
	@find $(DRIVER_STAGE_DIR) -maxdepth 1 -type f -name '*.elf' -delete
	@for name in $(DRIVER_MODULE_NAMES); do \
		elf=$(DRIVER_BUILD_ROOT)/$(ARCH)/$$name/$$name.elf; \
		if [ -f "$$elf" ]; then \
			cp "$$elf" $(DRIVER_STAGE_DIR)/; \
		fi; \
	done

install_payload: all linux_runtime_stage
	@rm -rf $(INSTALL_PAYLOAD_ROOT)
	@mkdir -p \
		$(INSTALL_PAYLOAD_ROOT)/EFI/BOOT \
		$(INSTALL_PAYLOAD_ROOT)/Kernel/Driver \
		$(INSTALL_PAYLOAD_ROOT)/Kernel/Driver/OnDemand \
		$(INSTALL_PAYLOAD_ROOT)/Userland \
		$(INSTALL_PAYLOAD_ROOT)/BootManager \
		$(INSTALL_PAYLOAD_ROOT)/mnt
	@cp $(BOOTLOADER_EFI)       $(INSTALL_PAYLOAD_ROOT)/EFI/BOOT/$(notdir $(BOOTLOADER_EFI))
	@cp $(BOOTMANAGER_EFI)      $(INSTALL_PAYLOAD_ROOT)/EFI/BOOT/BOOTMANAGER.EFI
	@cp $(KERNEL_ELF)           $(INSTALL_PAYLOAD_ROOT)/Kernel/Kernel.elf
	@cp $(USERLAND_INIT_ELF)    $(INSTALL_PAYLOAD_ROOT)/Userland/Userland.elf
	@for dir in $(APP_DIRS); do \
		name=$$(basename "$$dir"); \
		$(CP_TREE) "$(BUILD_DIR)/Userland/$$name" "$(INSTALL_PAYLOAD_ROOT)/Userland/"; \
	done
	@$(CP_TREE) $(BOOT_RESOURCE_DIR) $(INSTALL_PAYLOAD_ROOT)/BootManager/
	@if [ "$(LINUX_RUNTIME_SHIP)" = "1" ]; then \
		$(CP_TREE) $(LINUX_RUNTIME_STAGE)/lib64 $(INSTALL_PAYLOAD_ROOT)/; \
		$(CP_TREE) $(LINUX_RUNTIME_STAGE)/usr   $(INSTALL_PAYLOAD_ROOT)/; \
		$(CP_TREE) $(LINUX_RUNTIME_STAGE)/etc   $(INSTALL_PAYLOAD_ROOT)/; \
	fi
	@$(call STAGE_POSIX_SHELL,$(INSTALL_PAYLOAD_ROOT))
	@$(call STAGE_XDG_OPEN,$(INSTALL_PAYLOAD_ROOT))
	@$(call STAGE_LINUX_ENV,$(INSTALL_PAYLOAD_ROOT))
	@$(call STAGE_ROOTFS,$(INSTALL_PAYLOAD_ROOT))
	@$(call STAGE_AUTOSTART,$(INSTALL_PAYLOAD_ROOT))
	@$(call STAGE_DRIVER_ELFS,$(INSTALL_PAYLOAD_ROOT))
	@$(call STAGE_FIRMWARE,$(INSTALL_PAYLOAD_ROOT))
	@cp $(DRIVER_DB_SRC) $(INSTALL_PAYLOAD_ROOT)/Kernel/Driver/DriverDB.txt
	@find $(INSTALL_PAYLOAD_ROOT) -type f \( -name '*.o' -o -name '*.d' -o -name '*.a' \) -delete
	@mkdir -p $(INSTALL_PAYLOAD_DIR)
	@$(call STAGE_FILE_LIST,$(INSTALL_PAYLOAD_ROOT))
	@{ \
		find $(INSTALL_PAYLOAD_ROOT) -type f | sort | sed 's#^$(INSTALL_PAYLOAD_ROOT)/#/#'; \
	} > $(INSTALL_MANIFEST)
	@rm -f $(INSTALL_DISK_IMAGE)
	@need_kb=0; \
	for p in EFI BootManager Kernel Userland etc $(if $(filter x86_64,$(ARCH)),lib64 usr); do \
		[ -e "$(INSTALL_PAYLOAD_ROOT)/$$p" ] || continue; \
		need_kb=$$((need_kb + $$(du -sk "$(INSTALL_PAYLOAD_ROOT)/$$p" | cut -f1))); \
	done; \
	size_mb=$$((need_kb * 9 / 8 / 1024 + 128)); \
	[ "$$size_mb" -ge "$(INSTALL_DISK_IMAGE_SIZE_MB)" ] || size_mb=$(INSTALL_DISK_IMAGE_SIZE_MB); \
	dd if=/dev/zero of=$(INSTALL_DISK_IMAGE) bs=1048576 seek=$$size_mb count=0 2>/dev/null
	@mformat -i $(INSTALL_DISK_IMAGE) -F -v "IMPLUSOS" ::
	@PART_IMG=$(INSTALL_DISK_IMAGE); \
	mmd -i $$PART_IMG ::/EFI; \
	mmd -i $$PART_IMG ::/EFI/BOOT; \
	mmd -i $$PART_IMG ::/Kernel; \
	mmd -i $$PART_IMG ::/Kernel/Driver; \
	mmd -i $$PART_IMG ::/Kernel/Driver/OnDemand; \
	mmd -i $$PART_IMG ::/Kernel/Driver/Firmware; \
	mmd -i $$PART_IMG ::/Userland; \
	mmd -i $$PART_IMG ::/BootManager; \
	mmd -i $$PART_IMG ::/BootManager/Resource; \
	if [ "$(ARCH)" = "x86_64" ]; then mcopy -o -i $$PART_IMG $(INSTALL_PAYLOAD_ROOT)/EFI/BOOT/BOOTX64.EFI ::/EFI/BOOT/BOOTX64.EFI; fi; \
	if [ "$(ARCH)" = "arm64" ]; then mcopy -o -i $$PART_IMG $(INSTALL_PAYLOAD_ROOT)/EFI/BOOT/BOOTAA64.EFI ::/EFI/BOOT/BOOTAA64.EFI; fi; \
	mcopy -o -i $$PART_IMG $(INSTALL_PAYLOAD_ROOT)/EFI/BOOT/BOOTMANAGER.EFI ::/EFI/BOOT/BOOTMANAGER.EFI; \
	if [ -d $(INSTALL_PAYLOAD_ROOT)/EFI/Keys ]; then mcopy -s -o -i $$PART_IMG $(INSTALL_PAYLOAD_ROOT)/EFI/Keys ::/EFI/; fi; \
	mcopy -s -i $$PART_IMG $(BOOT_RESOURCE_DIR) ::/BootManager; \
	mcopy -o -i $$PART_IMG $(KERNEL_ELF) ::/Kernel/Kernel.elf; \
	mcopy -o -i $$PART_IMG $(INSTALL_PAYLOAD_ROOT)/Kernel/Manifest.efi ::/Kernel/Manifest.efi; \
	mcopy -o -i $$PART_IMG $(USERLAND_INIT_ELF) ::/Userland/Userland.elf; \
	mcopy -s -i $$PART_IMG $(INSTALL_PAYLOAD_ROOT)/Userland ::/Userland; \
	if [ "$(ARCH)" = "x86_64" ]; then \
		mcopy -s -o -i $$PART_IMG $(INSTALL_PAYLOAD_ROOT)/lib64 ::/; \
		mcopy -s -o -i $$PART_IMG $(INSTALL_PAYLOAD_ROOT)/usr ::/; \
	fi; \
	for f in $(DRIVER_STAGE_DIR)/*.elf; do \
		[ -e "$$f" ] || continue; \
		base=$$(basename "$$f"); \
		case " $(ON_DEMAND_DRIVER_ELFS) " in \
			*" $$base "*) mcopy -o -i $$PART_IMG "$$f" ::/Kernel/Driver/OnDemand/;; \
			*) mcopy -o -i $$PART_IMG "$$f" ::/Kernel/Driver/;; \
		esac; \
	done; \
	$(call STAGE_FIRMWARE_FAT,$$PART_IMG) \
	$(call STAGE_ROOTFS_FAT,$$PART_IMG) \
	mcopy -o -i $$PART_IMG $(DRIVER_DB_SRC) ::/Kernel/Driver/DriverDB.txt; \

signing_keys:
	@python3 -I $(CURDIR)/Tools/secure_boot_keys.py $(SIGNING_KEYS_DIR)

image: install_payload recovery_build
	@mkdir -p $(IMAGE_DIR)
	@rm -rf $(LEGACY_IMAGE_LEFTOVERS) $(IMAGE_STAGE_DIR)
	@mkdir -p \
		$(IMAGE_STAGE_DIR)/EFI/BOOT \
		$(IMAGE_STAGE_DIR)/Recovery \
		$(IMAGE_STAGE_DIR)/Kernel/Driver \
		$(IMAGE_STAGE_DIR)/Kernel/Driver/OnDemand \
		$(IMAGE_STAGE_DIR)/Userland \
		$(IMAGE_STAGE_DIR)/BootManager/Resource
	@cp $(KERNEL_ELF) $(IMAGE_STAGE_DIR)/Kernel/Kernel.elf
	@cp $(RECOVERY_INIT_ELF) $(IMAGE_STAGE_DIR)/Userland/Userland.elf
	@cp $(USERLAND_INIT_ELF) $(IMAGE_STAGE_DIR)/Recovery/Userland.elf
	@$(CP_TREE) $(INSTALL_DISK_IMAGE) $(IMAGE_STAGE_DIR)/Recovery/ImplusOS-install.img
	@cp $(INSTALL_MANIFEST) $(IMAGE_STAGE_DIR)/Recovery/MANIFEST.txt
	@cp $(INSTALL_PAYLOAD_ROOT)/Kernel/Manifest.efi $(IMAGE_STAGE_DIR)/Recovery/Manifest.efi
	@$(CP_TREE) $(BOOT_RESOURCE_DIR)/* $(IMAGE_STAGE_DIR)/BootManager/Resource/
	@cp $(BOOTLOADER_EFI) $(IMAGE_STAGE_DIR)/EFI/BOOT/$(notdir $(BOOTLOADER_EFI))
	@cp $(BOOTMANAGER_EFI) $(IMAGE_STAGE_DIR)/EFI/BOOT/BOOTMANAGER.EFI
	@$(call STAGE_DRIVER_ELFS,$(IMAGE_STAGE_DIR))
	@$(call STAGE_FIRMWARE,$(IMAGE_STAGE_DIR))
	@cp $(DRIVER_DB_SRC) $(IMAGE_STAGE_DIR)/Kernel/Driver/DriverDB.txt
	@$(call STAGE_FILE_LIST,$(IMAGE_STAGE_DIR))
	@$(call MASTER_FAT_IMAGE,$(IMAGE),$(IMAGE_STAGE_DIR))

image_livecd: all linux_runtime_stage
	@mkdir -p $(IMAGE_DIR)
	@rm -rf $(LEGACY_IMAGE_LEFTOVERS) $(IMAGE_STAGE_DIR)
	@mkdir -p \
		$(IMAGE_STAGE_DIR)/EFI/BOOT \
		$(IMAGE_STAGE_DIR)/Kernel/Driver \
		$(IMAGE_STAGE_DIR)/Kernel/Driver/OnDemand \
		$(IMAGE_STAGE_DIR)/Userland \
		$(IMAGE_STAGE_DIR)/BootManager/Resource \
		$(IMAGE_STAGE_DIR)/mnt
	@cp $(KERNEL_ELF) $(IMAGE_STAGE_DIR)/Kernel/Kernel.elf
	@cp $(USERLAND_INIT_ELF) $(IMAGE_STAGE_DIR)/Userland/Userland.elf
	@for dir in $(APP_DIRS); do \
		name=$$(basename "$$dir"); \
		$(CP_TREE) "$(BUILD_DIR)/Userland/$$name" "$(IMAGE_STAGE_DIR)/Userland/"; \
	done
	@if [ "$(LINUX_RUNTIME_SHIP)" = "1" ]; then \
		$(CP_TREE) $(LINUX_RUNTIME_STAGE)/lib64 $(IMAGE_STAGE_DIR)/; \
		$(CP_TREE) $(LINUX_RUNTIME_STAGE)/usr   $(IMAGE_STAGE_DIR)/; \
		$(CP_TREE) $(LINUX_RUNTIME_STAGE)/etc   $(IMAGE_STAGE_DIR)/; \
	fi
	@$(call STAGE_POSIX_SHELL,$(IMAGE_STAGE_DIR))
	@$(call STAGE_XDG_OPEN,$(IMAGE_STAGE_DIR))
	@$(call STAGE_LINUX_ENV,$(IMAGE_STAGE_DIR))
	@$(call STAGE_ROOTFS,$(IMAGE_STAGE_DIR))
	@$(call STAGE_AUTOSTART,$(IMAGE_STAGE_DIR))
	@$(CP_TREE) $(BOOT_RESOURCE_DIR)/* $(IMAGE_STAGE_DIR)/BootManager/Resource/
	@cp $(BOOTLOADER_EFI) $(IMAGE_STAGE_DIR)/EFI/BOOT/$(notdir $(BOOTLOADER_EFI))
	@cp $(BOOTMANAGER_EFI) $(IMAGE_STAGE_DIR)/EFI/BOOT/BOOTMANAGER.EFI
	@$(call STAGE_DRIVER_ELFS,$(IMAGE_STAGE_DIR))
	@$(call STAGE_FIRMWARE,$(IMAGE_STAGE_DIR))
	@cp $(DRIVER_DB_SRC) $(IMAGE_STAGE_DIR)/Kernel/Driver/DriverDB.txt
	@$(call STAGE_FILE_LIST,$(IMAGE_STAGE_DIR))
	@$(call MASTER_FAT_IMAGE,$(LIVECD_IMAGE),$(IMAGE_STAGE_DIR))

ifeq ($(ARCH),arm64)
QEMU_MACHINE ?= virt
else
QEMU_MACHINE ?= pc
endif

QEMU_BOOT_IMAGE ?= $(LIVECD_IMAGE)
QEMU_BOOT_SNAPSHOT ?= 0
comma := ,
QEMU_BOOT_DRIVE_OPTS := format=raw$(if $(filter 1,$(QEMU_BOOT_SNAPSHOT)),$(comma)snapshot=on)

QEMU_VARS_TEMPLATE ?= $(CURDIR)/OVMF_VARS_4M.fd
QEMU_VARS ?= $(BUILD_DIR)/OVMF_VARS.fd
QEMU_VARS_DRIVE :=
ifeq ($(ARCH),x86_64)
ifneq ($(wildcard $(QEMU_VARS_TEMPLATE)),)
QEMU_VARS_DRIVE := -drive if=pflash,format=raw,file=$(QEMU_VARS)
endif
endif

QEMU_FIRMWARE_FALLBACK := $(HOMEBREW_PREFIX)/share/qemu/edk2-$(if $(filter arm64,$(ARCH)),aarch64,x86_64)-code.fd
ifeq ($(wildcard $(QEMU_FIRMWARE)),)
ifneq ($(wildcard $(QEMU_FIRMWARE_FALLBACK)),)
QEMU_FIRMWARE := $(QEMU_FIRMWARE_FALLBACK)
endif
endif

ifeq ($(HOST_OS),Darwin)
QEMU_HOST_ARCH := $(if $(filter arm64 aarch64,$(UNAME_M)),arm64,x86_64)
ifeq ($(ARCH),$(QEMU_HOST_ARCH))
ifeq ($(ARCH),arm64)
QEMU_ACCEL ?= -accel hvf -cpu host -machine kernel-irqchip=off
else
QEMU_ACCEL ?= -accel hvf -cpu host
endif
else ifeq ($(ARCH),x86_64)
QEMU_ACCEL ?= -accel tcg,thread=multi -cpu max,-adx
else
QEMU_ACCEL ?= -accel tcg,thread=multi -cpu max
endif
QEMU_DISPLAY ?= cocoa
ifeq ($(ARCH),arm64)
QEMU_SYSTEM_AARCH64 ?= $(if $(wildcard $(HOMEBREW_PREFIX)/opt/qemu-virgl/bin/qemu-system-aarch64),$(HOMEBREW_PREFIX)/opt/qemu-virgl/bin/qemu-system-aarch64,qemu-system-aarch64)
QEMU_GPU ?= virgl
endif
QEMU_GPU ?= none
QEMU_AUDIO_DEVICES ?= \
	-audiodev coreaudio,id=snd0 \
	-device ich9-intel-hda \
	-device hda-output,audiodev=snd0
else
QEMU_ACCEL ?= -cpu host -enable-kvm
endif

QEMU_DISPLAY ?= gtk
QEMU_GPU ?= virgl
ifeq ($(QEMU_GPU),virgl)
ifeq ($(HOST_OS),Darwin)
QEMU_DISPLAY := cocoa,gl=es
else
QEMU_DISPLAY := sdl,gl=es
endif
QEMU_GPU_DEVICES := -vga none -device virtio-gpu-gl-pci
else ifeq ($(ARCH),arm64)
QEMU_GPU_DEVICES := -device virtio-gpu-gl-pci
else
QEMU_GPU_DEVICES :=
endif
VIRGL_HOST_PREFIX ?= $(BUILD_ROOT)/host/virglrenderer
VIRGL_HOST_LIBDIR := $(VIRGL_HOST_PREFIX)/lib
QEMU_ENV :=
ifeq ($(HOST_OS),Darwin)
ifneq ($(wildcard $(VIRGL_HOST_LIBDIR)/libvirglrenderer.1.dylib),)
QEMU_ENV := DYLD_LIBRARY_PATH=$(VIRGL_HOST_LIBDIR)
endif
endif

QEMU_EXTRA ?= 
QEMU_DISK_SIZE ?= 128M

QEMU_DATA_DISK ?=
ifneq ($(strip $(QEMU_DATA_DISK)),)
ifeq ($(ARCH),arm64)
QEMU_DATA_DEVICES := \
	-drive if=none,id=datadisk,format=raw,file=$(QEMU_DATA_DISK) \
	-device nvme,serial=implusdata,drive=datadisk
else
QEMU_DATA_DEVICES := \
	-drive if=none,id=datadisk,format=raw,file=$(QEMU_DATA_DISK) \
	-device ide-hd,drive=datadisk,bus=sata.1
endif
endif

QEMU_SYSTEM_AARCH64 ?= qemu-system-aarch64
QEMU_SYSTEM_X86_64 ?= qemu-system-x86_64
QEMU_SYSTEM := $(if $(filter arm64,$(ARCH)),$(QEMU_SYSTEM_AARCH64),$(QEMU_SYSTEM_X86_64))
ifeq ($(HOST_OS),Darwin)
QEMU_HINT := echo "on macOS this is usually a libvirglrenderer mismatch (dyld: Symbol not found: _virgl_renderer_create_handle_for_scanout); fix it with: brew uninstall virglrenderer && brew install startergo/virglrenderer/virglrenderer" >&2;
else
QEMU_HINT := echo "check that QEMU is installed and its libraries match it" >&2;
endif
QEMU_INPUT_DEVICES := \
    -device qemu-xhci,id=xhci \
    -device usb-kbd,bus=xhci.0 \
    -device usb-tablet,bus=xhci.0
QEMU_NET_DEVICES ?= \
	-netdev user,id=net0 \
	-device virtio-net-pci,netdev=net0
QEMU_AUDIO_DEVICES ?= \
	-device ich9-intel-hda \
	-device hda-duplex
QEMU_SMP ?= 6

QEMU_COMMON = \
	-machine $(QEMU_MACHINE) \
	$(QEMU_ACCEL) \
	-m 8192 \
	-smp $(QEMU_SMP) \
	-device ich9-ahci,id=sata \
	$(QEMU_INPUT_DEVICES) \
	$(QEMU_NET_DEVICES) \
	$(QEMU_AUDIO_DEVICES) \
	$(QEMU_GPU_DEVICES) \
	-display $(QEMU_DISPLAY) \
	-serial stdio \
	$(QEMU_DATA_DEVICES) \
	$(QEMU_EXTRA)
	
QEMU_USB := \
	-drive if=none,id=usbstick,file=$(QEMU_BOOT_IMAGE),$(QEMU_BOOT_DRIVE_OPTS) \
	-device usb-storage,bus=xhci.0,drive=usbstick,bootindex=0

ifeq ($(ARCH),arm64)
QEMU_DISK := \
	-drive if=none,id=bootdisk,file=$(QEMU_BOOT_IMAGE),$(QEMU_BOOT_DRIVE_OPTS) \
	-device virtio-blk-pci,drive=bootdisk,bootindex=0
else
QEMU_DISK := \
	-drive if=none,id=bootdisk,file=$(QEMU_BOOT_IMAGE),$(QEMU_BOOT_DRIVE_OPTS) \
	-device ide-hd,drive=bootdisk,bus=sata.0,bootindex=0
endif

qemu_disks:
	@[ -f disk1.qcow2 ] || qemu-img create -f qcow2 disk1.qcow2 $(QEMU_DISK_SIZE)
	@[ -f disk2.qcow2 ] || qemu-img create -f qcow2 disk2.qcow2 $(QEMU_DISK_SIZE)

qemu_input_status:
	@set +x; \
	[ -f "$(QEMU_BOOT_IMAGE)" ]; \
	if ! $(QEMU_ENV) $(QEMU_SYSTEM) --version >/dev/null 2>&1; then \
		echo "error: cannot run $(QEMU_SYSTEM)" >&2; \
		echo "run '$(QEMU_SYSTEM) --version' to see the error" >&2; \
		$(QEMU_HINT) \
		exit 1; \
	fi

QEMU_VARS_LAYOUT = $(QEMU_MACHINE) | $(strip $(QEMU_INPUT_DEVICES)) | $(strip $(QEMU_NET_DEVICES)) | $(strip $(QEMU_AUDIO_DEVICES)) | $(strip $(QEMU_GPU_DEVICES))

qemu_vars:
	@if [ -n "$(QEMU_VARS_DRIVE)" ]; then \
		layout='$(QEMU_VARS_LAYOUT)'; \
		if [ ! -f "$(QEMU_VARS)" ] || \
		   [ "$$(cat "$(QEMU_VARS).layout" 2>/dev/null)" != "$$layout" ]; then \
			mkdir -p "$(dir $(QEMU_VARS))"; \
			cp "$(QEMU_VARS_TEMPLATE)" "$(QEMU_VARS)"; \
			printf '%s\n' "$$layout" > "$(QEMU_VARS).layout"; \
		fi; \
	fi

verify_image:
	@$(CURDIR)/Tools/fat_image.sh verify $(QEMU_BOOT_IMAGE)

verify_usb: verify_image

run_uefi_usb: qemu_input_status qemu_vars
	@if [ "$(ARCH)" = "arm64" ]; then \
		$(QEMU_ENV) $(QEMU_SYSTEM_AARCH64) $(QEMU_COMMON) -drive if=pflash,format=raw,file=$(HOMEBREW_PREFIX)/opt/qemu-virgl/share/qemu/edk2-aarch64-code.fd,readonly=on $(QEMU_USB); \
	else \
		$(QEMU_ENV) $(QEMU_SYSTEM_X86_64) $(QEMU_COMMON) -drive if=pflash,format=raw,readonly=on,file=$(QEMU_FIRMWARE) $(QEMU_VARS_DRIVE) $(QEMU_USB); \
	fi

run_uefi_disk: qemu_input_status qemu_vars
	@if [ "$(ARCH)" = "arm64" ]; then \
		$(QEMU_ENV) $(QEMU_SYSTEM_AARCH64) $(QEMU_COMMON) -drive if=pflash,format=raw,file=$(HOMEBREW_PREFIX)/opt/qemu-virgl/share/qemu/edk2-aarch64-code.fd,readonly=on $(QEMU_DISK); \
	else \
		$(QEMU_ENV) $(QEMU_SYSTEM_X86_64) $(QEMU_COMMON) -drive if=pflash,format=raw,readonly=on,file=$(QEMU_FIRMWARE) $(QEMU_VARS_DRIVE) $(QEMU_DISK); \
	fi

run_uefi_cdrom: run_uefi_disk

run_bios_cdrom: QEMU_GPU_DEVICES := -vga std
run_bios_cdrom: qemu_input_status
	@if [ "$(ARCH)" != "x86_64" ]; then \
		echo "run_bios_cdrom: legacy BIOS boot needs ARCH=x86_64" >&2; \
		exit 1; \
	else \
		$(QEMU_ENV) $(QEMU_SYSTEM_X86_64) $(QEMU_COMMON) $(QEMU_DISK); \
	fi

clean:
	@rm -rf $(BUILD_ROOT) $(IMAGE_DIR)

-include $(USERLAND_INIT_OBJS:.o=.d)
-include $(USERLAND_APP_OBJS:.o=.d)