#!/usr/bin/env python3
"""fat_image.py -- build and check ImplusOS boot images.

What the image is
-----------------
A GPT disk image with exactly one partition: a FAT32 EFI System Partition
that holds the whole system tree (EFI/BOOT, BootManager, Kernel, Userland,
the Linux runtime, ...).  The same file boots

  * from a USB stick or any other disk (`dd` it over the device): the UEFI
    firmware finds the ESP in the GPT and runs \\EFI\\BOOT\\BOOT<ARCH>.EFI;
    a PC with a legacy BIOS starts the boot code of --bios-boot instead;
  * in QEMU as a USB stick, an AHCI/NVMe disk or a virtio-blk disk.

The boot manager then reads the kernel and the driver modules from the same
FAT32 volume through the firmware's SimpleFileSystem, and the kernel mounts
it as its root filesystem (Kernel/Source/Drivers/FileSystem/FAT32).  There is
no ISO9660/UDF volume and no El Torito boot catalog any more, so the image
cannot be burnt to an optical disc.

How it is built / updated
-------------------------
  1. the staging tree is scanned and checked against what FAT32 can hold
     (file size, name characters, names that differ only in case, ...).  If
     IMAGE already exists it is updated in place instead: only files whose
     content differs from the image are copied (mtools), files the previous
     build owned and that left the tree are removed, and everything else on
     the volume (user data under /home, Kernel.log, ...) is left untouched.
     The image root keeps a MANIFEST_NAME manifest of the files/directories
     the build owns so stale files can be told apart from user data;
  2. for a fresh image the partition is sized from the tree: every file
     rounded up to whole clusters, every directory's entries (long-name
     slots included), the FAT itself, plus --free-mb of free space; the disk
     file is created sparse, with a protective MBR and primary and backup
     GPTs;
  3. mtools formats the partition in place (`mformat -i IMG@@OFFSET`) and
     copies the tree into it (`mcopy -s -m`).  mtools follows symbolic links,
     so a link in the tree becomes a copy of its target;
  4. the result is read back and verified (see below).  Pass --rebuild to
     ignore an existing IMAGE and recreate it from scratch.

Usage
-----
    fat_image.py build [--rebuild] [--free-mb N] [--size-mb N] [--label L]
                       [--cluster-sectors N] [--exclude NAME ...]
                       [--bios-boot STAGE1 STAGE2 BOOTMANAGER] ROOT IMAGE
    fat_image.py verify [--root ROOT] IMAGE

--bios-boot puts the x86_64 legacy BIOS boot code outside the partition: stage
1 in the first 440 bytes of the MBR, stage 2 and the BIOS boot manager in the
free sectors between the GPT and the ESP.  An update in place writes it too.

`verify` checks the MBR/GPT (signatures, CRCs, bounds, primary == backup),
the FAT32 boot sector (FAT type from the cluster count -- a "FAT32" volume
with fewer than 65525 clusters is read as FAT16 by UEFI drivers -- hidden
sectors == partition start), walks every directory and cluster chain
(chain length vs. file size, cross-linked clusters, loops), and with --root
that every file of the staging tree is in the image with the same name and
size.  It exits 1 on any error.
"""

import argparse
import hashlib
import json
import os
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import uuid
import zlib

SECTOR = 512
ALIGN_SECTORS = 2048                      # 1 MiB: partition start and size
GPT_ENTRIES = 128
GPT_ENTRY_SIZE = 128
GPT_ENTRY_SECTORS = GPT_ENTRIES * GPT_ENTRY_SIZE // SECTOR   # 32
RESERVED_SECTORS = 32                     # mformat's FAT32 default
NUM_FATS = 2
FAT32_MIN_CLUSTERS = 65525
FAT32_MAX_FILE = 0xFFFFFFFF
FAT_EOC = 0x0FFFFFF8

# BIOS boot code, as in BootManager/Source/BIOS/Stage2_Constants.inc and
# BIOS_Handoff.h.
BIOS_STAGE1_BYTES = 440                   # the disk signature follows
BIOS_STAGE2_LBA = 34
BIOS_STAGE2_SECTORS = 64
BIOS_BOOTMANAGER_LBA = BIOS_STAGE2_LBA + BIOS_STAGE2_SECTORS
BIOS_BOOTMANAGER_SECTORS = 768
BIOS_BOOTMANAGER_MAGIC = 0x4D424D49

TYPE_ESP = uuid.UUID("C12A7328-F81F-11D2-BA4B-00A0C93EC93B")
GUID_NS = uuid.UUID("4b1c9a0e-2f63-4d8e-9a55-0c7d2e6f1b38")
PART_NAME = "ImplusOS"

# Written to the root of images built/updated by this tool.  It records the
# files the build owns (size + SHA-256) and the directories it created, so a
# later update can remove files that left the tree while leaving /home,
# Kernel.log and anything else the running system wrote alone.
MANIFEST_NAME = ".implusos-manifest"
MANIFEST_FORMAT = "implusos-image-manifest"
MANIFEST_VERSION = 1

# Characters a FAT long name cannot hold (besides control characters).
LFN_INVALID = set('"*/:<>?\\|')
# Characters a FAT 8.3 short name can hold (upper case).
SHORT_VALID = set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'()-@^_`{}~")


class ToolError(Exception):
    pass


def align_up(n, a):
    return (n + a - 1) // a * a


def ceil_div(a, b):
    return (a + b - 1) // b


# ── staging tree ───────────────────────────────────────────────────────────

def short_only(name):
    """True when mtools stores `name` as a bare 8.3 entry (no long-name
    slots): a valid 8.3 name whose base and extension are each one case --
    the case goes into the entry's NT flags.  Anything else gets VFAT
    long-name slots."""
    if name in (".", ".."):
        return False
    base, dot, ext = name.partition(".")
    if not base or len(base) > 8 or len(ext) > 3 or "." in ext:
        return False
    if dot and not ext:
        return False
    for part in (base, ext):
        if part != part.upper() and part != part.lower():
            return False
        if any(ch not in SHORT_VALID for ch in part.upper()):
            return False
    return True


def lfn_slots(name):
    if short_only(name):
        return 0
    return ceil_div(len(name.encode("utf-16-le")) // 2, 13)


def check_name(rel, name, errs):
    if any(ord(ch) < 0x20 for ch in name) or any(ch in LFN_INVALID for ch in name):
        errs.append("%s: name has a character FAT cannot hold" % rel)
    if name.endswith(".") or name.endswith(" "):
        errs.append("%s: FAT drops a trailing dot or space from a name" % rel)
    if len(name.encode("utf-16-le")) // 2 > 255:
        errs.append("%s: name is longer than 255 characters" % rel)
    if any(ord(ch) > 0x7E for ch in name):
        # The kernel's FAT32 driver decodes long names as ASCII.
        errs.append("%s: non-ASCII name (the kernel FAT32 driver reads "
                    "long names as ASCII)" % rel)


def scan(root, excludes):
    """Walk the staging tree the way mcopy will copy it (symlinks followed).
    Returns (dirs, files): dirs maps a relative directory path ("" for the
    root) to its entry names, files maps a relative file path to its size."""
    errs = []
    dirs, files = {}, {}
    if not os.path.isdir(root):
        raise ToolError("%s is not a directory" % root)

    def walk(path, rel, ancestors):
        try:
            names = sorted(os.listdir(path))
        except OSError as e:
            errs.append("%s: %s" % (rel or "/", e))
            return
        if rel == "":
            names = [n for n in names if n not in excludes]
        dirs[rel] = names
        seen = {}
        for name in names:
            child = os.path.join(path, name)
            crel = name if rel == "" else rel + "/" + name
            check_name(crel, name, errs)
            folded = name.lower()
            if folded in seen:
                errs.append("%s and %s differ only in case (FAT names are "
                            "case-insensitive)" % (seen[folded], crel))
            seen[folded] = crel
            try:
                st = os.stat(child)            # follows links, like mcopy
            except OSError as e:
                errs.append("%s: %s (dangling link?)" % (crel, e))
                continue
            if stat.S_ISDIR(st.st_mode):
                key = (st.st_dev, st.st_ino)
                if key in ancestors:
                    errs.append("%s: directory link loop" % crel)
                    continue
                walk(child, crel, ancestors | {key})
            elif stat.S_ISREG(st.st_mode):
                if st.st_size > FAT32_MAX_FILE:
                    errs.append("%s: %d bytes is more than a FAT32 file can "
                                "hold (4 GiB - 1)" % (crel, st.st_size))
                files[crel] = st.st_size
            else:
                errs.append("%s: not a regular file or directory" % crel)

    st = os.stat(root)
    walk(root, "", {(st.st_dev, st.st_ino)})
    if errs:
        raise ToolError("the staging tree cannot be put on FAT32:\n  " +
                        "\n  ".join(errs))
    return dirs, files


def needed_clusters(dirs, files, cluster_bytes):
    data = sum(ceil_div(size, cluster_bytes) for size in files.values())
    meta = 0
    for rel, names in dirs.items():
        # "." and ".." in every directory but the root, which instead has
        # the volume label entry.
        slots = (1 if rel == "" else 2) + sum(1 + lfn_slots(n) for n in names)
        meta += max(1, ceil_div(slots * 32, cluster_bytes))
    return data, meta


def partition_sectors(clusters, spc):
    """Smallest 1 MiB-aligned partition that holds `clusters` data clusters
    with mformat's FAT32 layout."""
    clusters = max(clusters, FAT32_MIN_CLUSTERS + 64)
    fat = ceil_div((clusters + 2) * 4, SECTOR)
    total = RESERVED_SECTORS + NUM_FATS * fat + clusters * spc
    return align_up(total, ALIGN_SECTORS)


# ── GPT ────────────────────────────────────────────────────────────────────

def gpt_entry(type_guid, unique, first, last, name):
    e = bytearray(GPT_ENTRY_SIZE)
    e[0:16] = type_guid.bytes_le
    e[16:32] = unique.bytes_le
    struct.pack_into("<QQQ", e, 32, first, last, 0)
    e[56:128] = name.encode("utf-16-le").ljust(72, b"\0")[:72]
    return bytes(e)


def gpt_header(cur, backup, first_usable, last_usable, disk_guid,
               entries_lba, entries_crc):
    h = bytearray(92)
    h[0:8] = b"EFI PART"
    struct.pack_into("<IIII", h, 8, 0x00010000, 92, 0, 0)
    struct.pack_into("<QQQQ", h, 24, cur, backup, first_usable, last_usable)
    h[56:72] = disk_guid.bytes_le
    struct.pack_into("<QIII", h, 72, entries_lba, GPT_ENTRIES,
                     GPT_ENTRY_SIZE, entries_crc)
    struct.pack_into("<I", h, 16, zlib.crc32(bytes(h)) & 0xFFFFFFFF)
    return bytes(h).ljust(SECTOR, b"\0")


def parse_gpt_header(sector):
    if sector[0:8] != b"EFI PART":
        return None
    size = struct.unpack_from("<I", sector, 12)[0]
    if not 92 <= size <= SECTOR:
        return None
    raw = bytearray(sector[:size])
    stored = struct.unpack_from("<I", raw, 16)[0]
    struct.pack_into("<I", raw, 16, 0)
    if zlib.crc32(bytes(raw)) & 0xFFFFFFFF != stored:
        return None
    cur, backup, first, last = struct.unpack_from("<QQQQ", sector, 24)
    entries_lba, num, esize, ecrc = struct.unpack_from("<QIII", sector, 72)
    return dict(cur=cur, backup=backup, first=first, last=last,
                entries_lba=entries_lba, num=num, esize=esize, ecrc=ecrc,
                guid=uuid.UUID(bytes_le=sector[56:72]))


def read_partitions(f, hdr):
    f.seek(hdr["entries_lba"] * SECTOR)
    blob = f.read(hdr["num"] * hdr["esize"])
    ok = zlib.crc32(blob) & 0xFFFFFFFF == hdr["ecrc"]
    parts = []
    for i in range(hdr["num"]):
        e = blob[i * hdr["esize"]:(i + 1) * hdr["esize"]]
        if len(e) < 128 or e[0:16] == bytes(16):
            continue
        first, last, _ = struct.unpack_from("<QQQ", e, 32)
        name = e[56:128].decode("utf-16-le", "replace").rstrip("\0")
        parts.append(dict(index=i + 1, type=uuid.UUID(bytes_le=e[0:16]),
                          first=first, last=last, name=name))
    return parts, ok


def write_gpt(f, total, part_first, part_last, seed):
    disk_guid = uuid.uuid5(GUID_NS, "disk:" + seed)
    entries = bytearray(GPT_ENTRIES * GPT_ENTRY_SIZE)
    entries[0:128] = gpt_entry(TYPE_ESP, uuid.uuid5(disk_guid, "esp"),
                               part_first, part_last, PART_NAME)
    ecrc = zlib.crc32(bytes(entries)) & 0xFFFFFFFF
    last_lba = total - 1
    first_usable = 2 + GPT_ENTRY_SECTORS
    last_usable = last_lba - GPT_ENTRY_SECTORS - 1

    mbr = bytearray(SECTOR)
    mbr[446:462] = struct.pack("<B3sB3sII", 0, b"\x00\x02\x00", 0xEE,
                               b"\xff\xff\xff", 1, min(total - 1, 0xFFFFFFFF))
    mbr[510:512] = b"\x55\xaa"
    f.seek(0)
    f.write(bytes(mbr))
    f.write(gpt_header(1, last_lba, first_usable, last_usable, disk_guid,
                       2, ecrc))
    f.write(bytes(entries))
    f.seek((last_lba - GPT_ENTRY_SECTORS) * SECTOR)
    f.write(bytes(entries))
    f.write(gpt_header(last_lba, 1, first_usable, last_usable, disk_guid,
                       last_lba - GPT_ENTRY_SECTORS, ecrc))
    return disk_guid


# ── BIOS boot code ─────────────────────────────────────────────────────────

def bios_boot_error(stage1, stage2, bootmanager):
    """What is wrong with the BIOS boot code, or None."""
    if len(stage1) != BIOS_STAGE1_BYTES:
        return "stage 1 is %d bytes, not %d" % (len(stage1), BIOS_STAGE1_BYTES)
    if not 0 < len(stage2) <= BIOS_STAGE2_SECTORS * SECTOR:
        return "stage 2 is %d bytes, at most %d fit" % (
            len(stage2), BIOS_STAGE2_SECTORS * SECTOR)
    if len(bootmanager) < 12:
        return "the boot manager has no header"
    magic, size = struct.unpack_from("<II", bootmanager, 4)
    if magic != BIOS_BOOTMANAGER_MAGIC:
        return "the boot manager has no header"
    if not 0 < size <= min(len(bootmanager), BIOS_BOOTMANAGER_SECTORS * SECTOR):
        return "the boot manager header says %d bytes" % size
    return None


def write_bios_boot(path, sources, part_first):
    blobs = []
    for source in sources:
        with open(source, "rb") as f:
            blobs.append(f.read())
    err = bios_boot_error(*blobs)
    if err:
        raise ToolError("--bios-boot: " + err)
    if part_first < BIOS_BOOTMANAGER_LBA + BIOS_BOOTMANAGER_SECTORS:
        raise ToolError("--bios-boot: the partition starts at sector %d, too "
                        "early for the boot code" % part_first)
    stage1, stage2, bootmanager = blobs
    with open(path, "r+b") as f:
        f.seek(BIOS_STAGE2_LBA * SECTOR)
        f.write(stage2.ljust(BIOS_STAGE2_SECTORS * SECTOR, b"\0"))
        f.write(bootmanager.ljust(BIOS_BOOTMANAGER_SECTORS * SECTOR, b"\0"))
        f.seek(0)
        f.write(stage1)


# ── update ─────────────────────────────────────────────────────────────────

def open_fat_image(path, mode):
    """Open an existing ImplusOS image and return (file, Fat32, ESP partition)."""
    f = open(path, mode)
    size = f.seek(0, 2)
    if size % SECTOR:
        f.close()
        raise ToolError("%s: file size is not a multiple of 512" % path)
    total = size // SECTOR
    f.seek(0)
    mbr = f.read(SECTOR)
    if mbr[510:512] != b"\x55\xaa" or \
            0xEE not in [mbr[446 + 16 * i + 4] for i in range(4)]:
        f.close()
        raise ToolError("%s: not a GPT disk image" % path)
    f.seek(SECTOR)
    hdr = parse_gpt_header(f.read(SECTOR))
    if not hdr or hdr["cur"] != 1 or hdr["backup"] != total - 1:
        f.close()
        raise ToolError("%s: primary GPT header is invalid" % path)
    parts, ok = read_partitions(f, hdr)
    if not ok:
        f.close()
        raise ToolError("%s: primary GPT entry array CRC mismatch" % path)
    esps = [p for p in parts if p["type"] == TYPE_ESP]
    if not esps:
        f.close()
        raise ToolError("%s: no EFI System Partition" % path)
    part = esps[0]
    try:
        fat = Fat32(f, part["first"] * SECTOR,
                    (part["last"] - part["first"] + 1) * SECTOR)
        if fat.errs:
            raise ToolError("; ".join(fat.errs))
    except Exception:
        f.close()
        raise
    return f, fat, part


def read_image_tree(fat):
    """Map the existing ESP: files -> (first_cluster, size, chain), dirs set."""
    files, dirs = {}, set()
    stack = [("", fat.root)]
    while stack:
        rel, cluster = stack.pop()
        dirs.add(rel)
        seen = set()
        for name, is_dir, first, fsize in fat.listdir(cluster, rel or "/"):
            crel = name if rel == "" else rel + "/" + name
            if name.lower() in seen:
                fat.errs.append("%s: duplicate name" % crel)
            seen.add(name.lower())
            if is_dir:
                if first < 2:
                    fat.errs.append("%s: directory without a cluster" % crel)
                else:
                    stack.append((crel, first))
                continue
            chain = fat.chain(first, crel) if first else []
            if len(chain) != ceil_div(fsize, fat.cbytes):
                fat.errs.append("%s: %d bytes but %d clusters"
                                % (crel, fsize, len(chain)))
            files[crel] = (first, fsize, chain)
    if fat.errs:
        raise ToolError("existing image ESP is damaged:\n  " +
                        "\n  ".join(fat.errs))
    return files, dirs


def fat_free_clusters(fat):
    n = 0
    for i in range(2, min(len(fat.fat), fat.clusters + 2)):
        if (fat.fat[i] & 0x0FFFFFFF) == 0:
            n += 1
    return n


def digest_staging(root, files):
    """Return rel -> (size, sha256) for every regular file of the staging tree."""
    out = {}
    for rel in sorted(files):
        path = os.path.join(root, *rel.split("/"))
        h = hashlib.sha256()
        with open(path, "rb") as src:
            while True:
                chunk = src.read(1 << 20)
                if not chunk:
                    break
                h.update(chunk)
        out[rel] = (files[rel], h.hexdigest())
    return out


def build_manifest(dirs, digests):
    doc = {
        "format": MANIFEST_FORMAT,
        "version": MANIFEST_VERSION,
        "dirs": sorted(d for d in dirs if d),
        "files": {rel: [digests[rel][0], digests[rel][1]]
                  for rel in sorted(digests)},
    }
    return (json.dumps(doc, sort_keys=True, separators=(",", ":")) +
            "\n").encode("utf-8")


def parse_manifest(raw):
    try:
        doc = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None, None
    if not isinstance(doc, dict) or \
            doc.get("format") != MANIFEST_FORMAT or \
            doc.get("version") != MANIFEST_VERSION:
        return None, None
    files = {}
    raw_files = doc.get("files")
    raw_dirs = doc.get("dirs")
    if not isinstance(raw_files, dict) or not isinstance(raw_dirs, list):
        return None, None
    for rel, val in raw_files.items():
        if not isinstance(rel, str) or not isinstance(val, list) or \
                len(val) != 2 or not isinstance(val[0], int) or \
                val[0] < 0 or not isinstance(val[1], str):
            return None, None
        files[rel] = (val[0], val[1])
    dirs = set()
    for d in raw_dirs:
        if not isinstance(d, str):
            return None, None
        dirs.add(d)
    return files, dirs


def update_image(args, root, out, dirs, files):
    """Update an existing image in place from the staging tree.

    Only files whose content changed are written; files that the previous
    build owned and that left the tree are removed.  Everything else on the
    volume (/home, Kernel.log, ...) stays untouched and keeps its clusters.
    """
    if not verify(out, quiet=True):
        raise ToolError("%s failed verification; rebuild it with --rebuild"
                        % out)
    f, fat, part = open_fat_image(out, "r+b")
    delta_dir = None
    manifest_tmp = None
    try:
        image_files, image_dirs = read_image_tree(fat)
        mkey = next((rel for rel in image_files
                     if rel.lower() == MANIFEST_NAME.lower()), None)
        manifest_raw = None
        manifest_chain = []
        manifest_files = manifest_dirs = None
        if mkey is not None:
            first, msize, manifest_chain = image_files.pop(mkey)
            manifest_raw = fat.read_chain(manifest_chain)[:msize]
            manifest_files, manifest_dirs = parse_manifest(manifest_raw)
        if any(rel.lower() == MANIFEST_NAME.lower() for rel in files):
            raise ToolError("staging tree contains the reserved name %s"
                            % MANIFEST_NAME)

        digests = digest_staging(root, files)
        changed = []
        copied_clusters = 0
        for rel, (size, digest) in digests.items():
            rec = image_files.get(rel)
            unchanged = False
            if rec is not None and rec[1] == size:
                if manifest_files is not None and rel in manifest_files:
                    msize, mdigest = manifest_files[rel]
                    unchanged = (msize == size and mdigest == digest)
                else:
                    unchanged = fat.hash_chain(rec[2], size) == digest
            if not unchanged:
                changed.append(rel)
                copied_clusters += ceil_div(size, fat.cbytes)
        modified = [rel for rel in changed if rel in image_files]
        added = [rel for rel in changed if rel not in image_files]

        stage_dirs = set(dirs)
        stale_files = []
        stale_dirs = set()
        if manifest_files is not None:
            for rel in sorted(manifest_files):
                if rel not in digests and rel in image_files:
                    stale_files.append(rel)
            if manifest_dirs is not None:
                stale_dirs = {d for d in manifest_dirs
                              if d and d not in stage_dirs}
        else:
            # No manifest yet (an image from before manifest support): treat
            # files/dirs under the tree's top-level names as build-owned, but
            # keep anything else on the volume (/home, Kernel.log, ...).
            managed_top = {rel.split("/", 1)[0] for rel in digests}
            managed_top |= {d.split("/", 1)[0] for d in stage_dirs if d}
            stale_files = [rel for rel in sorted(image_files)
                           if rel not in digests and
                           rel.split("/", 1)[0] in managed_top]
            stale_dirs = {d for d in image_dirs
                          if d and d not in stage_dirs and
                          d.split("/", 1)[0] in managed_top}

        new_manifest = build_manifest(dirs, digests)
        manifest_changed = manifest_raw != new_manifest
        delete_files = list(stale_files) + modified
        if manifest_changed and mkey is not None:
            delete_files.append(mkey)
        delete_set = set(delete_files)

        # Check type conflicts before touching the image.
        for rel in changed:
            if rel in image_dirs and rel not in stale_dirs:
                raise ToolError(
                    "%s is a directory in the existing image; cannot replace "
                    "it with a file (remove it or use --rebuild)" % rel)
            if rel in image_dirs:
                prefix = rel + "/"
                bad = [p for p in image_files
                       if p.startswith(prefix) and p not in delete_set]
                bad += [d for d in image_dirs
                        if d.startswith(prefix) and d not in stale_dirs]
                if bad:
                    raise ToolError(
                        "%s: the existing directory is not empty (%s); "
                        "cannot replace it with a file"
                        % (rel, ", ".join(sorted(bad)[:3])))
        for rel in stage_dirs:
            if rel and rel in image_files and rel not in delete_set:
                raise ToolError(
                    "%s is a file in the existing image; cannot replace it "
                    "with a directory (remove it or use --rebuild)" % rel)

        # Make sure the update fits before deleting anything.
        _, meta = needed_clusters(dirs, files, fat.cbytes)
        manifest_clusters = (ceil_div(len(new_manifest), fat.cbytes)
                             if manifest_changed else 0)
        need = copied_clusters + meta + manifest_clusters + 8
        released = sum(len(image_files[rel][2]) for rel in delete_set
                       if rel in image_files)
        if manifest_changed and mkey is not None:
            released += len(manifest_chain)
        free = fat_free_clusters(fat)
        if need > free + released:
            raise ToolError(
                "the existing image has not enough free space for this "
                "update: need about %d MiB, have %d MiB (%d MiB would be "
                "freed by the update). Rebuild with --rebuild or free space "
                "on the image." % (((need - free - released) * fat.cbytes) >> 20,
                                   (free * fat.cbytes) >> 20,
                                   (released * fat.cbytes) >> 20))

        f.close()
        f = None
        target = "%s@@%d" % (out, part["first"] * SECTOR)

        # Delete replaced/stale files in batches, then remove empty stale dirs.
        for i in range(0, len(delete_files), 100):
            batch = delete_files[i:i + 100]
            run_mtools(["mdel", "-i", target] +
                       ["::/" + rel for rel in batch])
        for d in sorted(stale_dirs,
                        key=lambda x: (-x.count("/"), x)):
            try:
                run_mtools(["mrd", "-i", target, "::/" + d])
            except ToolError:
                pass  # not empty: it contains user data, keep it

        missing_dirs = sorted((d for d in stage_dirs
                               if d and d not in image_dirs),
                              key=lambda x: (x.count("/"), x))
        for d in missing_dirs:
            run_mtools(["mmd", "-i", target, "::/" + d])

        if changed:
            delta_dir = tempfile.mkdtemp(
                prefix=".fat_image_delta.", dir=os.path.dirname(out))
            for rel in changed:
                src = os.path.join(root, *rel.split("/"))
                dst = os.path.join(delta_dir, *rel.split("/"))
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                try:
                    os.link(os.path.realpath(src), dst)
                except OSError:
                    shutil.copy2(src, dst)
            top = sorted(os.listdir(delta_dir))
            if top:
                run_mtools(["mcopy", "-s", "-m", "-o", "-Q", "-i", target] +
                           top + ["::/"], cwd=delta_dir)

        if manifest_changed:
            fd, manifest_tmp = tempfile.mkstemp(
                prefix=".fat_image_manifest.", dir=os.path.dirname(out))
            with os.fdopen(fd, "wb") as mf:
                mf.write(new_manifest)
            run_mtools(["mcopy", "-o", "-i", target, manifest_tmp,
                        "::/" + MANIFEST_NAME])
    finally:
        if f is not None:
            f.close()
        if delta_dir is not None:
            shutil.rmtree(delta_dir, ignore_errors=True)
        if manifest_tmp is not None:
            try:
                os.unlink(manifest_tmp)
            except OSError:
                pass

    if args.bios_boot:
        write_bios_boot(out, args.bios_boot, part["first"])

    written = sum(digests[rel][0] for rel in changed)
    print("%s: updated in place from existing image (%d modified, %d added, "
          "%d removed, %d unchanged; %.1f MiB written)"
          % (args.image, len(modified), len(added), len(stale_files),
             len(digests) - len(changed), written / (1024.0 * 1024.0)))
    return verify(out, root, set(args.exclude))


# ── build ──────────────────────────────────────────────────────────────────

def run_mtools(argv, cwd=None):
    env = dict(os.environ)
    env["MTOOLSRC"] = "/dev/null"         # no user/system mtools config
    proc = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True)
    if proc.returncode != 0:
        raise ToolError("%s failed (%d):\n%s"
                        % (argv[0], proc.returncode, proc.stdout.strip()))
    return proc.stdout


def build(args):
    root = os.path.abspath(args.root)
    spc = args.cluster_sectors
    if spc not in (1, 2, 4, 8, 16, 32, 64):
        raise ToolError("--cluster-sectors must be a power of two up to 64 "
                        "(32 KiB clusters)")
    cluster_bytes = spc * SECTOR

    dirs, files = scan(root, set(args.exclude))
    out = os.path.abspath(args.image)
    if os.path.exists(out) and not args.rebuild:
        return update_image(args, root, out, dirs, files)

    data, meta = needed_clusters(dirs, files, cluster_bytes)
    used = data + meta
    # Slack for anything the estimate does not model (mtools grows a
    # directory one cluster at a time, and lays out the FAT itself).
    slack = used // 100 + 64
    free = ceil_div(args.free_mb << 20, cluster_bytes)
    part = partition_sectors(used + slack + free, spc)
    if args.size_mb:
        fixed = args.size_mb * 2048
        if fixed < part - free * spc:
            raise ToolError("--size-mb %d is too small: the tree needs about "
                            "%d MiB" % (args.size_mb,
                                        ceil_div(part - free * spc, 2048)))
        part = align_up(fixed, ALIGN_SECTORS)
    total = ALIGN_SECTORS + part + ALIGN_SECTORS

    tmp = out + ".tmp"
    if os.path.exists(tmp):
        os.unlink(tmp)
    seed = "%s:%d:%d" % (args.label, part, len(files))
    with open(tmp, "wb") as f:
        f.truncate(total * SECTOR)
        disk_guid = write_gpt(f, total, ALIGN_SECTORS,
                              ALIGN_SECTORS + part - 1, seed)
    serial = hashlib.sha1(disk_guid.bytes).hexdigest()[:8]

    target = "%s@@%d" % (tmp, ALIGN_SECTORS * SECTOR)
    run_mtools(["mformat", "-i", target, "-F", "-T", str(part),
                "-H", str(ALIGN_SECTORS), "-c", str(spc),
                "-v", args.label, "-N", serial, "::"])
    top = dirs[""]
    if top:
        run_mtools(["mcopy", "-s", "-m", "-Q", "-i", target] + top + ["::/"],
                   cwd=root)
    if args.bios_boot:
        write_bios_boot(tmp, args.bios_boot, ALIGN_SECTORS)
    os.replace(tmp, out)
    print("%s: GPT + FAT32 ESP, %d MiB (%d files, %d MiB of data, "
          "%d KiB clusters)" % (args.image, (total * SECTOR) >> 20,
                                len(files), (data * cluster_bytes) >> 20,
                                cluster_bytes >> 10))
    return verify(out, root, set(args.exclude))


# ── verify ─────────────────────────────────────────────────────────────────

class Fat32:
    """Just enough of a FAT32 reader to check what mtools wrote."""

    def __init__(self, f, base, length):
        self.f = f
        self.base = base
        f.seek(base)
        bs = f.read(SECTOR)
        self.errs, self.warns = [], []
        if len(bs) < SECTOR or bs[510:512] != b"\x55\xaa":
            raise ToolError("ESP: missing 0x55AA boot-sector signature")
        (self.bps, self.spc, self.rsvd, self.nfats, root_ent, tot16,
         _media, fatsz16) = struct.unpack_from("<HBHBHHBH", bs, 11)
        self.hidden = struct.unpack_from("<I", bs, 28)[0]
        tot32, self.fatsz, _flags, _ver, self.root = struct.unpack_from(
            "<IIHHI", bs, 32)
        if self.bps not in (512, 1024, 2048, 4096) or self.spc == 0 or \
                self.spc & (self.spc - 1) or self.nfats == 0 or self.rsvd == 0:
            raise ToolError("ESP: not a valid FAT BIOS parameter block")
        if fatsz16 != 0 or root_ent != 0 or bs[82:90] != b"FAT32   ":
            raise ToolError("ESP: not formatted as FAT32")
        total = tot16 or tot32
        self.data = self.rsvd + self.nfats * self.fatsz
        self.clusters = (total - self.data) // self.spc
        self.cbytes = self.bps * self.spc
        if self.clusters < FAT32_MIN_CLUSTERS:
            self.errs.append("ESP: FAT32 layout with only %d clusters "
                             "(<65525); UEFI FAT drivers read it as FAT16"
                             % self.clusters)
        if total * self.bps > length:
            self.errs.append("ESP: boot sector says %d bytes but the "
                             "partition holds %d" % (total * self.bps, length))
        if self.bps != SECTOR:
            self.warns.append("ESP: sector size is %d, not 512" % self.bps)
        f.seek(base + self.rsvd * self.bps)
        raw = f.read(self.fatsz * self.bps)
        n = min(len(raw) // 4, self.clusters + 2)
        self.fat = struct.unpack_from("<%dI" % n, raw)
        self.owner = {}

    def chain(self, first, what):
        out = []
        c = first
        while 2 <= c < FAT_EOC:
            if c >= self.clusters + 2:
                self.errs.append("%s: cluster %d is past the end of the "
                                 "volume" % (what, c))
                return out
            if c in self.owner:
                self.errs.append("%s: cluster %d is also used by %s"
                                 % (what, c, self.owner[c]))
                return out
            self.owner[c] = what
            out.append(c)
            c = self.fat[c] & 0x0FFFFFFF
        if c < FAT_EOC:
            self.errs.append("%s: cluster chain ends in free/reserved "
                             "entry %d" % (what, c))
        return out

    def read_chain(self, chain):
        parts = []
        for c in chain:
            self.f.seek(self.base + (self.data + (c - 2) * self.spc) * self.bps)
            parts.append(self.f.read(self.cbytes))
        return b"".join(parts)

    def hash_chain(self, chain, size):
        h = hashlib.sha256()
        remaining = size
        for c in chain:
            if remaining <= 0:
                break
            self.f.seek(self.base + (self.data + (c - 2) * self.spc) * self.bps)
            chunk = self.f.read(min(self.cbytes, remaining))
            h.update(chunk)
            remaining -= len(chunk)
        return h.hexdigest()

    def listdir(self, cluster, what):
        """Yield (name, is_dir, first_cluster, size) the way a VFAT reader
        sees them: long names when their checksum matches, else the short
        name with the NT lower-case flags applied."""
        raw = self.read_chain(self.chain(cluster, what))
        lfn = {}
        lfn_sum = None
        for pos in range(0, len(raw), 32):
            e = raw[pos:pos + 32]
            if e[0] == 0:
                break
            if e[0] == 0xE5:
                lfn, lfn_sum = {}, None
                continue
            attr = e[11]
            if attr == 0x0F:
                order = e[0] & 0x1F
                if e[0] & 0x40:
                    lfn, lfn_sum = {}, e[13]
                if lfn_sum != e[13]:
                    lfn, lfn_sum = {}, None
                    continue
                units = e[1:11] + e[14:26] + e[28:32]
                lfn[order] = units
                continue
            if attr & 0x08:
                lfn, lfn_sum = {}, None
                continue
            short = e[0:11]
            csum = 0
            for b in short:
                csum = (((csum & 1) << 7) + (csum >> 1) + b) & 0xFF
            name = None
            if lfn and lfn_sum == csum and sorted(lfn) == list(range(1, len(lfn) + 1)):
                units = b"".join(lfn[i] for i in range(1, len(lfn) + 1))
                name = units.decode("utf-16-le", "replace").split("\0")[0]
            if name is None:
                base = short[0:8].decode("latin-1").rstrip()
                ext = short[8:11].decode("latin-1").rstrip()
                if base and base[0] == "\x05":
                    base = "\xe5" + base[1:]
                if e[12] & 0x08:
                    base = base.lower()
                if e[12] & 0x10:
                    ext = ext.lower()
                name = base + ("." + ext if ext else "")
            lfn, lfn_sum = {}, None
            if name in (".", ".."):
                continue
            first = (struct.unpack_from("<H", e, 20)[0] << 16) | \
                struct.unpack_from("<H", e, 26)[0]
            size = struct.unpack_from("<I", e, 28)[0]
            yield name, bool(attr & 0x10), first, size


def verify(path, root=None, excludes=(), quiet=False):
    errs, warns, info = [], [], []
    with open(path, "rb") as f:
        size = f.seek(0, 2)
        total = size // SECTOR
        if size % SECTOR:
            errs.append("file size is not a multiple of 512")
        f.seek(0)
        mbr = f.read(SECTOR)
        if mbr[510:512] != b"\x55\xaa":
            errs.append("MBR: missing 0x55AA signature")
        if 0xEE not in [mbr[446 + 16 * i + 4] for i in range(4)]:
            errs.append("MBR: no protective (0xEE) partition")
        if any(mbr[:BIOS_STAGE1_BYTES]):
            f.seek(BIOS_STAGE2_LBA * SECTOR)
            stage2 = f.read(BIOS_STAGE2_SECTORS * SECTOR)
            bootmanager = f.read(BIOS_BOOTMANAGER_SECTORS * SECTOR)
            err = bios_boot_error(mbr[:BIOS_STAGE1_BYTES], stage2, bootmanager)
            if err is None and not any(stage2):
                err = "stage 2 is missing"
            if err:
                errs.append("BIOS boot code: " + err)
            else:
                info.append("BIOS boot code present")
        f.seek(SECTOR)
        h1 = parse_gpt_header(f.read(SECTOR))
        f.seek((total - 1) * SECTOR)
        h2 = parse_gpt_header(f.read(SECTOR))
        if not h1:
            errs.append("primary GPT header missing or CRC bad")
        if not h2:
            errs.append("backup GPT header missing or CRC bad")
        parts = []
        if h1:
            parts, crc_ok = read_partitions(f, h1)
            if not crc_ok:
                errs.append("primary GPT entry array CRC mismatch")
            if h1["cur"] != 1 or h1["backup"] != total - 1:
                errs.append("primary GPT header LBAs are inconsistent")
            if h2:
                p2, ok2 = read_partitions(f, h2)
                if h2["guid"] != h1["guid"] or h2["cur"] != total - 1 or \
                        not ok2 or [(p["first"], p["last"]) for p in p2] != \
                        [(p["first"], p["last"]) for p in parts]:
                    errs.append("primary and backup GPT disagree")
            for p in parts:
                if p["first"] > p["last"] or p["first"] < h1["first"] or \
                        p["last"] > h1["last"]:
                    errs.append("partition %d lies outside the usable area"
                                % p["index"])
        esps = [p for p in parts if p["type"] == TYPE_ESP]
        if not esps:
            errs.append("no EFI System Partition in the GPT")
            esps = []
        for p in esps[:1]:
            if p["first"] % ALIGN_SECTORS:
                warns.append("ESP does not start on a 1 MiB boundary")
            fat = Fat32(f, p["first"] * SECTOR,
                        (p["last"] - p["first"] + 1) * SECTOR)
            if fat.hidden != p["first"]:
                warns.append("ESP: hidden sectors %d != partition start %d"
                             % (fat.hidden, p["first"]))
            image_files, image_dirs = {}, 0
            fragmented = 0
            stack = [("", fat.root)]
            while stack:
                rel, cluster = stack.pop()
                image_dirs += 1
                seen = set()
                for name, is_dir, first, fsize in fat.listdir(
                        cluster, rel or "/"):
                    crel = name if rel == "" else rel + "/" + name
                    if name.lower() in seen:
                        fat.errs.append("%s: duplicate name" % crel)
                    seen.add(name.lower())
                    if is_dir:
                        if first < 2:
                            fat.errs.append("%s: directory without a "
                                            "cluster" % crel)
                        else:
                            stack.append((crel, first))
                        continue
                    chain = fat.chain(first, crel) if first else []
                    if len(chain) != ceil_div(fsize, fat.cbytes):
                        fat.errs.append("%s: %d bytes but %d clusters"
                                        % (crel, fsize, len(chain)))
                    if any(b != a + 1 for a, b in zip(chain, chain[1:])):
                        fragmented += 1
                    image_files[crel] = fsize
            errs += fat.errs
            warns += fat.warns
            free = fat.clusters - len(fat.owner)
            info.append("ESP: FAT32, %d MiB at sector %d, %d files in %d "
                        "directories, %d MiB free, %d fragmented"
                        % (((p["last"] - p["first"] + 1) * SECTOR) >> 20,
                           p["first"], len(image_files), image_dirs,
                           (free * fat.cbytes) >> 20, fragmented))
            folded = {k.lower(): k for k in image_files}
            loaders = [k for k in folded
                       if k in ("efi/boot/bootx64.efi", "efi/boot/bootaa64.efi")]
            if not loaders:
                errs.append("no EFI/BOOT/BOOTX64.EFI or BOOTAA64.EFI on the ESP")
            if root is not None:
                _, src = scan(root, set(excludes))
                for rel, fsize in sorted(src.items()):
                    if rel not in image_files:
                        hit = folded.get(rel.lower())
                        errs.append("%s: %s" % (rel, "missing from the image"
                                    if hit is None else "stored as " + hit))
                    elif image_files[rel] != fsize:
                        errs.append("%s: %d bytes in the image, %d in the "
                                    "tree" % (rel, image_files[rel], fsize))
                for rel in sorted(set(image_files) - set(src)):
                    if rel.lower() == MANIFEST_NAME.lower():
                        continue
                    warns.append("%s: in the image but not in the tree" % rel)
    if not quiet:
        for line in info:
            print(line)
        for w in warns[:50]:
            print("warning: " + w, file=sys.stderr)
        for e in errs[:50]:
            print("error: " + e, file=sys.stderr)
        if len(errs) > 50:
            print("error: ... and %d more" % (len(errs) - 50),
                  file=sys.stderr)
        if not errs:
            print("%s: layout OK" % path)
    return not errs


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="build IMAGE from the tree under ROOT")
    b.add_argument("root")
    b.add_argument("image")
    b.add_argument("--free-mb", type=int, default=256,
                   help="free space to leave on the volume (default 256)")
    b.add_argument("--size-mb", type=int, default=0,
                   help="fixed partition size instead of the computed one")
    b.add_argument("--label", default="IMPLUSOS")
    b.add_argument("--cluster-sectors", type=int, default=8,
                   help="sectors per cluster (default 8: 4 KiB clusters)")
    b.add_argument("--exclude", action="append", default=[],
                   help="top-level name of ROOT to leave out (repeatable)")
    b.add_argument("--rebuild", action="store_true",
                   help="ignore an existing IMAGE and build it from scratch "
                        "(by default an existing image is updated in place)")
    b.add_argument("--bios-boot", nargs=3,
                   metavar=("STAGE1", "STAGE2", "BOOTMANAGER"),
                   help="also install the x86_64 legacy BIOS boot code")
    v = sub.add_parser("verify", help="check an image")
    v.add_argument("image")
    v.add_argument("--root", help="also check every file of this tree is "
                                  "in the image")
    v.add_argument("--exclude", action="append", default=[])
    args = ap.parse_args()
    try:
        if args.cmd == "build":
            ok = build(args)
        else:
            ok = verify(args.image, args.root, set(args.exclude))
    except (ToolError, OSError) as e:
        print("fat_image: " + str(e), file=sys.stderr)
        return 1
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
