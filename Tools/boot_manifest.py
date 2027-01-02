#!/usr/bin/env python3
"""Write the list of files that the boot manager and the kernel may load.

usage: boot_manifest.py --arch arm64|x86_64 [--keys DIR] ROOT

ROOT is the tree an image is made from. The result is ROOT/Kernel/Manifest.efi:
a UEFI program that does nothing, with one line "SHA-256  path" for each file in
its .hashes section. It is a program because the firmware then checks its
signature with the keys of Secure Boot and records it in the TPM.

--keys signs the list, the loader and the boot manager with db.key and db.crt
from DIR, and copies the *.auth files to ROOT/EFI/Keys. Make them with
secure_boot_keys.py. This needs osslsigncode.
"""

import argparse
import hashlib
import pathlib
import shutil
import struct
import subprocess
import sys

MACHINES = {"x86_64": (0x8664, b"\x31\xC0\xC3"), "arm64": (0xAA64, bytes.fromhex("00008052C0035FD6"))}
MANIFEST = "Kernel/Manifest.efi"
FILE_ALIGN = 512
PAGE = 4096
HEADER_BYTES = 1024


def round_up(value, to):
    return (value + to - 1) // to * to


def section(name, size, address, raw_size, raw_at, flags):
    return struct.pack("<8sIIIIIIHHI", name, size, address, raw_size, raw_at, 0, 0, 0, 0, flags)


def make_program(arch, text):
    machine, code = MACHINES[arch]
    code_raw = round_up(len(code), FILE_ALIGN)
    text_raw = round_up(len(text), FILE_ALIGN)
    text_at = 2 * PAGE
    end = round_up(text_at + len(text), PAGE)
    coff = struct.pack("<HHIIIHH", machine, 2, 0, 0, 0, 112 + 16 * 8, 0x0022)
    optional = struct.pack("<HBBIIIII", 0x20B, 14, 0, code_raw, text_raw, 0, PAGE, PAGE)
    optional += struct.pack("<QIIHHHHHHIIIIHH", 0, PAGE, FILE_ALIGN, 0, 0, 0, 0, 0, 0, 0, end,
                            HEADER_BYTES, 0, 10, 0x0100)
    optional += struct.pack("<QQQQII", 0, 0, 0, 0, 0, 16) + bytes(16 * 8)
    sections = section(b".text", len(code), PAGE, code_raw, HEADER_BYTES, 0x60000020)
    sections += section(b".hashes", len(text), text_at, text_raw, HEADER_BYTES + code_raw, 0x40000040)
    dos = b"MZ" + bytes(58) + struct.pack("<I", 64)
    header = dos + b"PE\0\0" + coff + optional + sections
    return (header.ljust(HEADER_BYTES, b"\0") + code.ljust(code_raw, b"\0") +
            text.ljust(text_raw, b"\0"))


def listed_files(root):
    for folder in ("BootManager", "Kernel"):
        for path in sorted((root / folder).rglob("*")):
            if path.is_file() and path.relative_to(root).as_posix() != MANIFEST:
                yield path
    init = root / "Userland/Userland.elf"
    if init.is_file():
        yield init


def sign(path, keys):
    result = path.with_name(path.name + ".signed")
    result.unlink(missing_ok=True)
    subprocess.run(["osslsigncode", "sign", "-h", "sha256", "-certs", str(keys / "db.crt"),
                    "-key", str(keys / "db.key"), "-in", str(path), "-out", str(result)],
                   check=True, stdout=subprocess.DEVNULL)
    result.replace(path)


def is_signed(path):
    data = path.read_bytes()
    at = struct.unpack_from("<I", data, 60)[0]
    return struct.unpack_from("<I", data, at + 24 + 112 + 4 * 8 + 4)[0] != 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--arch", choices=sorted(MACHINES), required=True)
    parser.add_argument("--keys", type=pathlib.Path)
    parser.add_argument("root", type=pathlib.Path)
    args = parser.parse_args()
    lines = []
    for path in listed_files(args.root):
        name = path.relative_to(args.root).as_posix()
        lines.append(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {name}\n")
    manifest = args.root / MANIFEST
    manifest.write_bytes(make_program(args.arch, "".join(lines).encode("ascii")))
    if args.keys is None:
        return 0
    if shutil.which("osslsigncode") is None:
        print("boot_manifest.py: osslsigncode is needed to sign", file=sys.stderr)
        return 1
    sign(manifest, args.keys)
    for path in sorted((args.root / "EFI/BOOT").glob("*.EFI")):
        if not is_signed(path):
            sign(path, args.keys)
    store = args.root / "EFI/Keys"
    store.mkdir(exist_ok=True)
    for name in ("db", "KEK", "PK"):
        shutil.copyfile(args.keys / f"{name}.auth", store / f"{name}.auth")
    return 0


if __name__ == "__main__":
    sys.exit(main())
