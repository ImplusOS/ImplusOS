#!/usr/bin/env bash
# fat_image.sh -- build and check ImplusOS boot images.
#
# What the image is
# -----------------
# A GPT disk image with exactly one partition: a FAT32 EFI System Partition
# that holds the whole system tree (EFI/BOOT, BootManager, Kernel, Userland,
# the Linux runtime, ...). The same file boots
#
#   * from a USB stick or any other disk (`dd` it over the device): the UEFI
#     firmware finds the ESP in the GPT and runs \EFI\BOOT\BOOT<ARCH>.EFI;
#     a PC with a legacy BIOS starts the boot code of --bios-boot instead;
#   * in QEMU as a USB stick, an AHCI/NVMe disk or a virtio-blk disk.
#
# The boot manager then reads the kernel and the driver modules from the same
# FAT32 volume through the firmware's SimpleFileSystem, and the kernel mounts
# it as its root filesystem (Kernel/Source/Drivers/FileSystem/FAT32). There is
# no ISO9660/UDF volume and no El Torito boot catalog any more, so the image
# cannot be burnt to an optical disc.
#
# How it is built / updated
# -------------------------
# Ordinary command line tools only; no root access and no loop devices:
#
#   sgdisk    writes the protective MBR and the primary/backup GPTs, with the
#             ESP at sector 2048 (the partition-table sectors below it stay
#             free for the legacy BIOS boot code, as before);
#   mkfs.fat  formats the ESP in place (`--offset`, dosfstools);
#   mtools    copies the tree into the ESP (`mcopy -i IMG@@OFFSET`).
#
# 1. the staging tree is scanned and checked against what FAT32 can hold
#    (file size, name characters, names that differ only in case, ...). If
#    IMAGE already exists it is updated in place instead: only files whose
#    SHA-256 differs from the manifest on the volume are copied (mtools),
#    files the previous build owned and that left the tree are removed, and
#    everything else on the volume (user data under /home, Kernel.log, ...)
#    is left untouched. The volume root keeps a `.implusos-manifest` file of
#    the files/directories the build owns so stale files can be told apart
#    from user data:
#
#        # implusos-image-manifest 1
#        S<TAB>--free-mb<TAB>--size-mb (the size settings it was made with)
#        D<TAB>directory
#        F<TAB>sha256<TAB>size<TAB>path
#
#    An image without that manifest (for example one made by the former
#    Python tool, which wrote JSON instead) has its build-managed top level
#    recopied once; user data is still left alone.
#    When --free-mb or --size-mb is not what the image was made with, it is
#    first given the size that a new image would get. See resize_image.
# 2. for a fresh image the partition is sized from the tree: every file
#    rounded up to whole clusters, every directory's entries (long-name
#    slots included), the FAT itself, plus --free-mb of free space; the disk
#    file is created sparse;
# 3. mtools sometimes (4.0.49) stores a long name with `+` and similar
#    characters replaced by `_`; such entries are renamed back (mren);
# 4. the result is read back and verified (see below). Pass --rebuild to
#    ignore an existing IMAGE and recreate it from scratch.
#
# Usage
# -----
#     fat_image.sh build [--rebuild] [--free-mb N] [--size-mb N] [--label L]
#                        [--cluster-sectors N] [--exclude NAME ...]
#                        [--bios-boot STAGE1 STAGE2 BOOTMANAGER] ROOT IMAGE
#     fat_image.sh verify IMAGE [--root ROOT] [--exclude NAME ...]
#
# --bios-boot puts the x86_64 legacy BIOS boot code outside the partition:
# stage 1 in the first 440 bytes of the MBR, stage 2 and the BIOS boot
# manager in the free sectors between the GPT and the ESP (sectors 34 and
# 98; keep the constants below in sync with BootManager/Source/BIOS/
# Stage2_Constants.inc and BIOS_Handoff.h). An update in place writes it too.
#
# `verify` checks the GPT with `sgdisk -v` (signatures, CRCs, bounds; note
# that a backup header that is not at the end of the file-backed device is
# reported there), the FAT32 boot sector with minfo (FAT type from the
# cluster count -- a "FAT32" volume with fewer than 65525 clusters is read
# as FAT16 by UEFI drivers -- hidden sectors == partition start), and the
# filesystem itself with fsck.fat, on a clone of the image. With --root
# it also checks that every file of the staging tree is in the image under
# the same name. It exits 1 on any error.
#
# Writing the image to a USB stick: the backup GPT sits at the end of the
# image *file*. On a stick that is larger than the image, move it to the
# end of the device afterwards -- some firmware rejects a GPT whose backup
# header is not on the last sector:
#
#     dd if=IMAGE of=/dev/rdiskN bs=4m conv=fsync   # macOS; adjust per OS
#     sgdisk -e /dev/rdiskN                        # backup GPT to the end
#
# Tools needed: sgdisk (gptfdisk), mkfs.fat and fsck.fat (dosfstools),
# mtools (mcopy, mdel, mmd, mrd, mren, mdir, minfo), and the usual text
# tools (awk, sort, comm, od). On macOS: brew install gptfdisk dosfstools
# mtools. On Linux: the gptfdisk, dosfstools and mtools packages.

set -euo pipefail

export LC_ALL=C
export MTOOLSRC=/dev/null

SECTOR=512
ALIGN_SECTORS=2048
PART_START=2048
PART_NAME=ImplusOS
RESERVED_SECTORS=32
NUM_FATS=2
FAT32_MIN_CLUSTERS=65525
FAT32_MAX_FILE=4294967295

BIOS_STAGE1_BYTES=440
BIOS_STAGE2_LBA=34
BIOS_STAGE2_SECTORS=64
BIOS_BOOTMANAGER_LBA=98
BIOS_BOOTMANAGER_SECTORS=768
BIOS_BOOTMANAGER_MAGIC_HEX=494d424d

MANIFEST_NAME=.implusos-manifest
MANIFEST_HEADER='# implusos-image-manifest 1'

TAB=$(printf '\t')
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fat_image.XXXXXX")
FSCK_VIEW=''
NEW_IMAGE=''
SCANNED_ROOT=''
trap 'rm -rf "$WORK"; for f in "$FSCK_VIEW" "$NEW_IMAGE"; do [ -z "$f" ] || rm -f "$f"; done' EXIT

die() {
    echo "fat_image: $*" >&2
    exit 1
}

need_tools() {
    local t missing=''
    for t in sgdisk mkfs.fat fsck.fat mcopy mdel mmd mrd mren mdir minfo \
             awk sed sort comm cut cp dd od find stat xargs; do
        command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
    done
    if ! command -v sha256sum >/dev/null 2>&1 && \
       ! command -v shasum >/dev/null 2>&1; then
        missing="$missing sha256sum-or-shasum"
    fi
    [ -z "$missing" ] || die "missing tool(s):$missing (see the header of this script)"
}

abs_path() {
    case $1 in
        /*) printf '%s\n' "$1" ;;
        *)  printf '%s\n' "$PWD/$1" ;;
    esac
}

file_size() {
    stat -Lc%s "$1" 2>/dev/null || stat -Lf%z "$1"
}

# sha256_list OUT FILE... -- append "digest  name" lines to OUT
sha256_list() {
    local out=$1
    shift
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -- "$@" >> "$out"
    else
        shasum -a 256 -- "$@" >> "$out"
    fi
}

count_lines() {
    awk 'END{print NR+0}' "$1"
}

align_up() {
    echo $(( (($1 + $2 - 1) / $2) * $2 ))
}

partition_sectors() {
    local clusters=$1 spc=$2 fat total
    [ "$clusters" -ge $((FAT32_MIN_CLUSTERS + 512)) ] || \
        clusters=$((FAT32_MIN_CLUSTERS + 512))
    fat=$(( ((clusters + 2) * 4 + SECTOR - 1) / SECTOR ))
    total=$((RESERVED_SECTORS + NUM_FATS * fat + clusters * spc))
    align_up "$total" "$ALIGN_SECTORS"
}

# clone_file SRC DST -- copy-on-write where the filesystem can (APFS, Btrfs,
# XFS), otherwise a copy that keeps the holes of a sparse file.
clone_file() {
    cp --reflink=auto --sparse=auto "$1" "$2" 2>/dev/null || \
        cp -c "$1" "$2" 2>/dev/null || cp "$1" "$2"
}

# scan_tree ROOT -- check the staging tree against FAT32 limits.
# Writes $WORK/dirs.txt, $WORK/files.txt (sorted relative paths), all.txt (both)
# and $WORK/sizes.tsv (size<TAB>path, same order as files.txt).
#
# The trees have thousands of files: start no process per file here or below.
scan_tree() {
    local root=$1 kind
    [ "$SCANNED_ROOT" != "$root" ] || return 0
    if ! (cd "$root" && find -L . -mindepth 1 ! -type f ! -type d -print) \
            > "$WORK/other.txt" 2> "$WORK/find.err"; then
        die "cannot walk the staging tree $root: $(cat "$WORK/find.err")"
    fi
    if [ -s "$WORK/find.err" ]; then
        die "the staging tree cannot be put on FAT32: $(cat "$WORK/find.err")"
    fi
    if [ -s "$WORK/other.txt" ]; then
        die "the staging tree cannot be put on FAT32 (not a regular file or directory, or a dangling/symbolic-link loop): $(head -n 3 "$WORK/other.txt" | tr '\n' ' ')"
    fi
    for kind in d f; do
        (cd "$root" && find -L . -mindepth 1 -type "$kind" -print) \
            > "$WORK/find.$kind" || die "cannot walk the staging tree $root"
        awk '
            FILENAME == ARGV[1] { skip[$0] = 1; next }
            {
                rel = substr($0, 3)
                top = rel
                sub(/\/.*/, "", top)
                if (!(top in skip)) print rel
            }' "$WORK/excludes.txt" "$WORK/find.$kind" \
            | LC_ALL=C sort > "$WORK/found.$kind"
    done
    mv "$WORK/found.d" "$WORK/dirs.txt"
    mv "$WORK/found.f" "$WORK/files.txt"
    cat "$WORK/dirs.txt" "$WORK/files.txt" > "$WORK/all.txt"

    awk -v manifest="$MANIFEST_NAME" '
        function bad(text) { print text; exit }
        {
            n = split($0, parts, "/")
            base = parts[n]
            if (base ~ /[. ]$/)
                bad($0 ": FAT drops a trailing dot or space from a name")
            if (length(base) > 255)
                bad($0 ": name is longer than 255 characters")
            if (base ~ /[^ -~]/)
                bad($0 ": non-ASCII or control character in name (FAT long names here are read as ASCII)")
            if (base ~ /["*:<>?\\|]/)
                bad($0 ": name has a character FAT cannot hold")
            key = tolower($0)
            if (key == tolower(manifest))
                bad("the staging tree contains the reserved name " manifest)
            if (key in seen)
                bad("names that differ only in case break on FAT (case-insensitive): " seen[key] " " $0)
            seen[key] = $0
        }' "$WORK/all.txt" > "$WORK/bad.txt"
    [ ! -s "$WORK/bad.txt" ] || die "$(cat "$WORK/bad.txt")"

    : > "$WORK/sizes.tsv"
    if [ -s "$WORK/files.txt" ]; then
        local -a size_cmd=(stat -L -f "%z$TAB%N")
        stat -Lc%s / >/dev/null 2>&1 && size_cmd=(stat -L -c "%s$TAB%n")
        (cd "$root" && tr '\n' '\0' < "$WORK/files.txt" \
            | xargs -0 -n 500 "${size_cmd[@]}") > "$WORK/sizes.tsv" || \
            die "cannot read the file sizes in $root"
    fi
    awk -F'\t' -v max="$FAT32_MAX_FILE" '
        $1 + 0 > max + 0 {
            print $2 ": " $1 " bytes is more than a FAT32 file can hold (4 GiB - 1)"
            exit
        }' "$WORK/sizes.tsv" > "$WORK/bad.txt"
    [ ! -s "$WORK/bad.txt" ] || die "$(cat "$WORK/bad.txt")"
    SCANNED_ROOT=$root
}

# needed_clusters CLUSTER_BYTES -- sets USED_CLUSTERS for the scanned tree.
needed_clusters() {
    local cb=$1
    DATA_CLUSTERS=$(awk -F'\t' -v cb="$cb" '
        { n += int(($1 + cb - 1) / cb) }
        END { printf "%.0f\n", n }' "$WORK/sizes.tsv")
    META_CLUSTERS=$(awk -v cb="$cb" '
        function shortonly(b,    nd, dp, base, ext, both) {
            nd = split(b, dp, ".")
            if (nd > 2) return 0
            base = dp[1]
            ext = (nd == 2) ? dp[2] : ""
            if (length(base) < 1 || length(base) > 8 || length(ext) > 3) return 0
            if (nd == 2 && length(ext) == 0) return 0
            if (!(base == toupper(base) || base == tolower(base))) return 0
            if (!(ext == toupper(ext) || ext == tolower(ext))) return 0
            both = base ext
            if (both ~ /[^A-Za-z0-9_-]/) return 0
            return 1
        }
        NR == FNR {
            rel = $0
            n = split(rel, parts, "/")
            base = parts[n]
            parent = ""
            for (i = 1; i < n; i++) parent = parent (i > 1 ? "/" : "") parts[i]
            seen[parent] = 1
            cnt[parent] += 1 + (shortonly(base) ? 0 : int((length(base) + 12) / 13))
            next
        }
        {
            seen[$0] = 1
        }
        BEGIN {
            seen[""] = 1
        }
        END {
            meta = 0
            for (p in seen) {
                slots = cnt[p] + (p == "" ? 1 : 2)
                c = int((slots * 32 + cb - 1) / cb)
                if (c < 1) c = 1
                meta += c
            }
            print meta
        }' "$WORK/all.txt" "$WORK/dirs.txt")
    USED_CLUSTERS=$((DATA_CLUSTERS + META_CLUSTERS))
}

# make_digests ROOT -- writes digests.tsv (sha256<TAB>size<TAB>path), in the
# order of files.txt. Every batch has its own output file, because lines of
# parallel writers to one file could mix.
make_digests() {
    local root=$1
    mkdir "$WORK/sums"
    if [ -s "$WORK/files.txt" ]; then
        export -f sha256_list
        (cd "$root" && tr '\n' '\0' < "$WORK/files.txt" \
            | xargs -0 -n 64 -P "$JOBS" \
                bash -c 'sha256_list "$0/$$" "$@"' "$WORK/sums") || \
            die "cannot read all files of $root"
        cat "$WORK/sums/"* > "$WORK/sums.txt"
    else
        : > "$WORK/sums.txt"
    fi
    awk '
        FILENAME == ARGV[1] { sha[substr($0, 67)] = substr($0, 1, 64); next }
        {
            rel = substr($0, index($0, "\t") + 1)
            if (!(rel in sha)) exit 1
            print sha[rel] "\t" $0
        }' "$WORK/sums.txt" "$WORK/sizes.tsv" > "$WORK/digests.tsv" || \
        die "a file of $root has no SHA-256"
}

build_manifest() {
    {
        printf '%s\n' "$MANIFEST_HEADER"
        [ -z "$SIZE_SETTING" ] || printf 'S\t%s\n' "$SIZE_SETTING"
        awk '{ print "D\t" $0 }' "$WORK/dirs.txt"
        awk '{ print "F\t" $0 }' "$WORK/digests.tsv"
    } > "$1"
}

# parse_manifest RAW -- on success writes manifest_digests.tsv / manifest_dirs.txt
# and sets IMAGE_SETTING (empty for an image that does not say)
parse_manifest() {
    local raw=$1
    [ -f "$raw" ] || return 1
    [ "$(head -n 1 "$raw")" = "$MANIFEST_HEADER" ] || return 1
    awk -F'\t' '$1 == "F" {print $2 "\t" $3 "\t" $4}' "$raw" \
        > "$WORK/manifest_digests.tsv"
    awk -F'\t' '$1 == "D" {print $2}' "$raw" | LC_ALL=C sort \
        > "$WORK/manifest_dirs.txt"
    IMAGE_SETTING=$(awk -F'\t' '$1 == "S" {print $2 "\t" $3; exit}' "$raw")
    return 0
}

check_gpt() {
    local image=$1 out
    out=$(sgdisk -v "$image" 2>&1)
    case $out in
        *"No problems found"*) ;;
        *) die "$image: GPT check failed: $out" ;;
    esac
    # sgdisk also prints this when it can regenerate a damaged backup
    # header in memory; a verification has to fail on those warnings too.
    case $out in
        *ERROR*|*CRC*|*Caution*|*Warning*|*Problem*|*corrupt*|*invalid*|*mismatch*|*"gap between"*|*Identified*)
            die "$image: GPT check failed: $out" ;;
    esac
}

# partition_info IMAGE -- sets P_START, P_END, P_SECTORS, P_OFFSET
partition_info() {
    local image=$1 info
    [ -f "$image" ] || die "$image: no such file"
    info=$(sgdisk -p "$image" 2>/dev/null | awk '
        $1 ~ /^[0-9]+$/ {
            for (i = 1; i <= NF; i++)
                if ($i == "EF00" && !found++) print $2, $3
        }')
    [ -n "$info" ] || \
        die "$image: no EFI System Partition in a GPT found (rebuild it with --rebuild)"
    P_START=${info%% *}
    P_END=${info##* }
    P_SECTORS=$((P_END - P_START + 1))
    P_OFFSET=$((P_START * SECTOR))
}

# fat_info TARGET -- sets FAT_BIG, FAT_FATLEN, FAT_RSV, FAT_SPC, FAT_HIDDEN, FAT_CLUSTERS
fat_info() {
    local target=$1 out
    out=$(minfo -i "$target" :: </dev/null 2>/dev/null) || \
        die "cannot read the FAT boot sector at $target (minfo failed)"
    FAT_BIG=$(awk '/^big size:/{print $3; exit}' <<< "$out")
    FAT_FATLEN=$(awk -F= '/^Big fatlen=/{print $2; exit}' <<< "$out")
    FAT_RSV=$(awk '/^reserved \(boot\) sectors:/{print $4; exit}' <<< "$out")
    FAT_SPC=$(awk '/^cluster size:/{print $3; exit}' <<< "$out")
    FAT_HIDDEN=$(awk '/^hidden sectors:/{print $3; exit}' <<< "$out")
    case $out in
        *'disk type="FAT32   "'*) FAT_TYPE=FAT32 ;;
        *) FAT_TYPE=other ;;
    esac
    FAT_CLUSTERS=0
    if [ -n "$FAT_BIG" ] && [ -n "$FAT_FATLEN" ] && [ -n "$FAT_RSV" ] && \
       [ -n "$FAT_SPC" ] && [ "$FAT_SPC" -gt 0 ]; then
        FAT_CLUSTERS=$(( (FAT_BIG - FAT_RSV - NUM_FATS * FAT_FATLEN) / FAT_SPC ))
    fi
}

# list_image TARGET -- writes sorted image_files.txt / image_dirs.txt
list_image() {
    local target=$1
    mdir -s -b -i "$target" ::/ </dev/null > "$WORK/mdir.txt" 2>/dev/null || \
        die "cannot list the ESP at $target (mdir failed)"
    sed -n 's|^::/\(..*\)/$|\1|p' "$WORK/mdir.txt" \
        | LC_ALL=C sort > "$WORK/image_dirs.txt"
    sed -n -e '/\/$/d' -e 's|^::/||p' "$WORK/mdir.txt" \
        | LC_ALL=C sort > "$WORK/image_files.txt"
}

# restore_names IMAGE TARGET -- undo mtools' replacement of +,;=[] with _
restore_names() {
    local image=$1 target=$2 attempt stored base
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
        list_image "$target"
        cat "$WORK/image_files.txt" "$WORK/image_dirs.txt" > "$WORK/image_all.txt"
        awk '
            FILENAME == ARGV[1] { have[$0] = 1; next }
            { want[$0] = 1; order[++n] = $0 }
            END {
                for (i = 1; i <= n; i++) {
                    rel = order[i]
                    if (rel in have) continue
                    base = rel
                    sub(/.*\//, "", base)
                    stored = base
                    gsub(/[+;,=]/, "_", stored)
                    gsub(/\[/, "_", stored)
                    gsub(/\]/, "_", stored)
                    stored = substr(rel, 1, length(rel) - length(base)) stored
                    if (stored == rel || !(stored in have) || (stored in want))
                        continue
                    print stored "\t" base
                }
            }' "$WORK/image_all.txt" "$WORK/all.txt" > "$WORK/wrong.txt"
        [ -s "$WORK/wrong.txt" ] || return 0
        while IFS=$TAB read -r stored base; do
            mren -i "$target" "::/$stored" "$base" </dev/null >/dev/null 2>&1 || \
                die "$image: cannot rename ::/$stored back to $base"
        done < "$WORK/wrong.txt"
    done
    die "$image: mtools stored some names with characters replaced by _ and they could not all be renamed back"
}

any_nonzero() {
    local out
    out=$(od -An -tu1 "$1")
    case $out in
        *[1-9]*) return 0 ;;
        *)       return 1 ;;
    esac
}

u32_at() {
    dd if="$1" bs=1 skip="$2" count=4 2>/dev/null | od -An -tu4 | tr -d ' \n'
}

validate_bios() {
    local s1=$1 s2=$2 bm=$3 n magic size fsize
    [ -f "$s1" ] && [ -f "$s2" ] && [ -f "$bm" ] || die "--bios-boot: boot file missing"
    n=$(file_size "$s1")
    [ "$n" -eq "$BIOS_STAGE1_BYTES" ] || \
        die "--bios-boot: stage 1 is $n bytes, not $BIOS_STAGE1_BYTES"
    n=$(file_size "$s2")
    if [ "$n" -lt 1 ] || [ "$n" -gt $((BIOS_STAGE2_SECTORS * SECTOR)) ]; then
        die "--bios-boot: stage 2 is $n bytes, at most $((BIOS_STAGE2_SECTORS * SECTOR)) fit"
    fi
    fsize=$(file_size "$bm")
    [ "$fsize" -ge 12 ] || die "--bios-boot: the boot manager has no header"
    magic=$(dd if="$bm" bs=1 skip=4 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
    [ "$magic" = "$BIOS_BOOTMANAGER_MAGIC_HEX" ] || \
        die "--bios-boot: the boot manager has no header"
    size=$(u32_at "$bm" 8)
    case $size in ''|*[!0-9]*) die "--bios-boot: cannot read the boot manager size" ;; esac
    if [ "$size" -lt 1 ] || [ "$size" -gt "$fsize" ] || \
       [ "$size" -gt $((BIOS_BOOTMANAGER_SECTORS * SECTOR)) ]; then
        die "--bios-boot: the boot manager header says $size bytes"
    fi
}

write_bios_boot() {
    local image=$1 s1=$2 s2=$3 bm=$4
    validate_bios "$s1" "$s2" "$bm"
    [ "$PART_START" -ge $((BIOS_BOOTMANAGER_LBA + BIOS_BOOTMANAGER_SECTORS)) ] || \
        die "--bios-boot: the partition starts at sector $PART_START, too early for the boot code"
    dd if=/dev/zero of="$image" bs=$SECTOR seek=$BIOS_STAGE2_LBA \
        count=$((BIOS_STAGE2_SECTORS + BIOS_BOOTMANAGER_SECTORS)) \
        conv=notrunc 2>/dev/null
    dd if="$s2" of="$image" bs=$SECTOR seek=$BIOS_STAGE2_LBA conv=notrunc 2>/dev/null
    dd if="$bm" of="$image" bs=$SECTOR seek=$BIOS_BOOTMANAGER_LBA conv=notrunc 2>/dev/null
    dd if="$s1" of="$image" bs=1 count=$BIOS_STAGE1_BYTES seek=0 conv=notrunc 2>/dev/null
}

uint_at() {
    od -An -tu"$3" -j"$2" -N"$3" "$1" | tr -d ' \n'
}

# put_uint FILE OFFSET BYTES VALUE -- write a little-endian number
put_uint() {
    local value=$4 i out=''
    for ((i = 0; i < $3; i++)); do
        out="$out\\$(printf '%03o' $((value & 255)))"
        value=$((value >> 8))
    done
    printf "$out" | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}

# add_to_field FILE OFFSET BYTES N -- add N to a little-endian number
add_to_field() {
    local value
    value=$(($(uint_at "$1" "$2" "$3") + $4))
    [ "$value" -lt $((1 << (8 * $3))) ] || \
        die "the FAT boot sector cannot be moved to the start of the disk"
    put_uint "$1" "$2" "$3" "$value"
}

# fsck_partition IMAGE -- sets FSCK_OUT, and FSCK_FILES, FSCK_USED and
# FSCK_TOTAL (clusters) from it; fails when fsck.fat does.
#
# fsck.fat cannot start at an offset, and taking the partition out of the image
# means copying all of it. So it gets a clone of the whole image that is itself
# a FAT32 volume: the boot sector is put on sector 0, with the sectors before
# the partition counted as reserved ones. FATs and clusters stay where they are.
fsck_partition() {
    local image=$1 backup part sector counts status=0
    FSCK_VIEW="$image.fsck.$$"
    clone_file "$image" "$FSCK_VIEW"
    dd if="$image" of="$WORK/boot.bin" bs=$SECTOR skip="$P_START" count=1 2>/dev/null
    backup=$(uint_at "$WORK/boot.bin" 50 2)
    if [ "$backup" -lt 1 ] || [ "$backup" -ge "$(uint_at "$WORK/boot.bin" 14 2)" ]; then
        die "$image: the ESP has no backup boot sector"
    fi
    for sector in 0 "$backup"; do
        part="$WORK/boot.$sector"
        dd if="$image" of="$part" bs=$SECTOR skip=$((P_START + sector)) \
            count=1 2>/dev/null
        add_to_field "$part" 14 2 "$P_START"
        add_to_field "$part" 32 4 "$P_START"
        add_to_field "$part" 48 2 "$P_START"
        add_to_field "$part" 50 2 "$P_START"
    done
    dd if="$WORK/boot.0" of="$FSCK_VIEW" bs=$SECTOR conv=notrunc 2>/dev/null
    dd if="$WORK/boot.$backup" of="$FSCK_VIEW" bs=$SECTOR \
        seek=$((P_START + backup)) conv=notrunc 2>/dev/null
    FSCK_OUT=$(fsck.fat -n "$FSCK_VIEW" 2>&1) || status=1
    rm -f "$FSCK_VIEW"
    FSCK_VIEW=''
    counts=$(printf '%s\n' "$FSCK_OUT" \
        | sed -n 's|^.*: \([0-9]*\) files, \([0-9]*\)/\([0-9]*\) clusters$|\1 \2 \3|p')
    read -r FSCK_FILES FSCK_USED FSCK_TOTAL <<< "${counts:-0 0 0}"
    return $status
}

# verify_image IMAGE ROOT|"" -- ROOT empty means: layout only.
verify_image() {
    local image=$1 root=$2 target rel stored \
          nfiles ndirs free_mib info
    partition_info "$image"
    target="$image@@$P_OFFSET"
    check_gpt "$image"

    fat_info "$target"
    [ "$FAT_TYPE" = FAT32 ] || die "$image: ESP is not formatted as FAT32"
    if [ -z "$FAT_BIG" ] || [ "$FAT_BIG" -gt "$P_SECTORS" ]; then
        die "$image: ESP boot sector claims $FAT_BIG sectors but the partition holds $P_SECTORS"
    fi
    [ "$FAT_CLUSTERS" -ge "$FAT32_MIN_CLUSTERS" ] || \
        die "$image: FAT32 layout with only $FAT_CLUSTERS clusters (<65525); UEFI FAT drivers read it as FAT16"
    if [ "$FAT_HIDDEN" != "$P_START" ]; then
        echo "warning: $image: ESP hidden sectors $FAT_HIDDEN != partition start $P_START" >&2
    fi

    # BIOS boot code, when present (stage 1 is the first 440 bytes)
    dd if="$image" of="$WORK/stage1.bin" bs=1 count=$BIOS_STAGE1_BYTES 2>/dev/null
    if any_nonzero "$WORK/stage1.bin"; then
        dd if="$image" of="$WORK/stage2.bin" bs=$SECTOR \
            skip=$BIOS_STAGE2_LBA count=$BIOS_STAGE2_SECTORS 2>/dev/null
        dd if="$image" of="$WORK/bm.bin" bs=$SECTOR \
            skip=$BIOS_BOOTMANAGER_LBA count=$BIOS_BOOTMANAGER_SECTORS 2>/dev/null
        validate_bios "$WORK/stage1.bin" "$WORK/stage2.bin" "$WORK/bm.bin"
        any_nonzero "$WORK/stage2.bin" || \
            die "$image: BIOS boot code: stage 2 is missing"
        info='BIOS boot code present'
    else
        info=''
    fi

    fsck_partition "$image" || die "$image: fsck.fat failed: $FSCK_OUT"

    list_image "$target"
    nfiles=$(count_lines "$WORK/image_files.txt")
    ndirs=$(count_lines "$WORK/image_dirs.txt")
    free_mib=0
    if [ "$FSCK_TOTAL" -gt 0 ]; then
        free_mib=$(( (FSCK_TOTAL - FSCK_USED) * FAT_SPC * SECTOR / 1048576 ))
    fi
    printf '%s: ESP: FAT32, %s MiB at sector %s, %s files in %s directories, %s MiB free\n' \
        "$image" "$((P_SECTORS * SECTOR / 1048576))" "$P_START" \
        "$nfiles" "$((ndirs + 1))" "$free_mib"
    [ -z "$info" ] || printf '%s\n' "$info"

    if ! grep -Fxqi -e 'efi/boot/bootx64.efi' -e 'efi/boot/bootaa64.efi' \
            "$WORK/image_files.txt"; then
        die "$image: no EFI/BOOT/BOOTX64.EFI or BOOTAA64.EFI on the ESP"
    fi

    if [ -n "$root" ]; then
        scan_tree "$root"
        comm -23 "$WORK/files.txt" "$WORK/image_files.txt" > "$WORK/absent.txt"
        if [ -s "$WORK/absent.txt" ]; then
            rel=$(head -n 1 "$WORK/absent.txt")
            stored=$(awk 'FILENAME == ARGV[1] { if (FNR == 1) want = tolower($0); next }
                tolower($0) == want { print; exit }' \
                "$WORK/absent.txt" "$WORK/image_files.txt")
            [ -z "$stored" ] || die "$rel: stored as $stored in the image"
            die "$rel: missing from the image"
        fi
        comm -13 "$WORK/files.txt" "$WORK/image_files.txt" \
            | awk -v manifest="$MANIFEST_NAME" -v image="$image" '
                tolower($0) == tolower(manifest) { next }
                ++n <= 3 { some = some (n > 1 ? ", " : "") $0 }
                END {
                    if (n) print image ": " n " files are not from the tree" \
                        " (written by the system or its users): " some \
                        (n > 3 ? ", ..." : "")
                }'
    fi
    echo "$image: layout OK"
}

# plan_partition SPC -- sets PLAN_PART, the sectors of the partition that the
# scanned tree gets with --free-mb or --size-mb
plan_partition() {
    local spc=$1 cb used free_clusters min_part
    cb=$((spc * SECTOR))
    needed_clusters "$cb"
    used=$((USED_CLUSTERS + USED_CLUSTERS / 100 + 64))
    free_clusters=$(( (FREE_MB * 1048576 + cb - 1) / cb ))
    PLAN_PART=$(partition_sectors $((used + free_clusters)) "$spc")
    if [ "$SIZE_MB" -gt 0 ]; then
        min_part=$(partition_sectors "$used" "$spc")
        if [ $((SIZE_MB * 2048)) -lt "$min_part" ]; then
            die "--size-mb $SIZE_MB is too small: the tree needs about $(( (min_part + 2047) / 2048 )) MiB"
        fi
        PLAN_PART=$(align_up $((SIZE_MB * 2048)) "$ALIGN_SECTORS")
    fi
}

# create_volume FILE PART SPC [SGDISK-OPTION ...] -- a sparse disk file with an
# empty FAT32 partition of PART sectors. Sets what partition_info and fat_info do.
create_volume() {
    local file=$1 part=$2 spc=$3 blocks
    shift 3
    rm -f "$file"
    dd if=/dev/zero of="$file" bs=$SECTOR \
        seek=$((PART_START + part + ALIGN_SECTORS)) count=0 2>/dev/null
    sgdisk --clear \
        --new=1:$PART_START:$((PART_START + part - 1)) \
        --typecode=1:EF00 --change-name=1:"$PART_NAME" "$@" "$file" >/dev/null
    check_gpt "$file"
    partition_info "$file"
    [ "$P_START" -eq "$PART_START" ] || \
        die "$file: sgdisk put the ESP at sector $P_START, not $PART_START"

    # mkfs.fat counts BLOCKS in 1 KiB units including the reserved sectors,
    # and rounds the volume size up to a whole track (63 sectors here), so
    # ask for a little less than the partition and check the result below.
    blocks=$(( (part - 126 + RESERVED_SECTORS) / 2 ))
    if ! mkfs.fat -F 32 -S $SECTOR -s "$spc" -f $NUM_FATS -R $RESERVED_SECTORS \
            -h $PART_START -g 255/63 --offset=$PART_START \
            -n "$LABEL" "$file" "$blocks" > "$WORK/mkfs.out" 2>&1; then
        die "mkfs.fat failed: $(cat "$WORK/mkfs.out")"
    fi
    fat_info "$file@@$P_OFFSET"
    [ "$FAT_TYPE" = FAT32 ] || die "$file: mkfs.fat did not create a FAT32 volume"
    if [ -z "$FAT_BIG" ] || [ "$FAT_BIG" -gt "$part" ]; then
        die "$file: mkfs.fat made a $FAT_BIG-sector volume inside a $part-sector partition"
    fi
    [ "$FAT_CLUSTERS" -ge "$FAT32_MIN_CLUSTERS" ] || \
        die "$file: FAT32 layout with only $FAT_CLUSTERS clusters (<65525)"
}

# copy_sectors FROM TO SKIP SEEK COUNT -- the first dd only moves the file
# offsets, so that the next one can use large blocks at any sector. With
# "sparse", the dd of macOS cuts TO off after the last byte it wrote.
copy_sectors() {
    { dd bs=$SECTOR skip="$3" seek="$4" count=0 conv=notrunc && \
      dd bs=1048576 count=$(($5 / 2048)) conv=notrunc,sparse && \
      dd bs=$SECTOR count=$(($5 % 2048)) conv=notrunc; } \
        < "$1" 1<> "$2" 2> "$WORK/dd.err"
}

# resize_image IMAGE NEED -- give an existing image the size that a new one
# would get, when the size settings changed. NEED is the bytes that the update
# adds. Sets KEEPS_SIZE to 1 when the image cannot take the new size.
#
# A FAT in front of the data has to grow with the volume, so this cannot be done
# in place. The image is written again next to the old one: a new empty volume,
# then the old FAT and the old clusters, as they are. Clusters keep their
# numbers, so no directory changes. The old image is replaced only after
# fsck.fat found the same number of files and clusters in the new one.
resize_image() {
    local image=$1 need=$2 part=$P_SECTORS spc clusters fatlen data fat_start \
          files used diff guid part_guid tail_bytes keep_fat keep hint users \
          room size sector gpt_at
    KEEPS_SIZE=0
    [ "$IMAGE_SETTING" != "$SIZE_SETTING" ] || return 0
    if [ "$P_START" -ne "$PART_START" ]; then
        KEEPS_SIZE=1
        return 0
    fi
    fat_info "$image@@$P_OFFSET"
    spc=$FAT_SPC clusters=$FAT_CLUSTERS fatlen=$FAT_FATLEN
    fat_start=$((P_START + FAT_RSV))
    data=$((fat_start + NUM_FATS * fatlen))
    plan_partition "$spc"
    diff=$((PLAN_PART - part))
    [ "$diff" -ne 0 ] || return 0
    # An image that does not say its settings: a small difference only means
    # that the tree has changed since.
    if [ -z "$IMAGE_SETTING" ] && [ "${diff#-}" -lt $((64 * 2048)) ]; then
        return 0
    fi

    if command -v lsof >/dev/null 2>&1; then
        users=$(lsof -- "$image" 2>/dev/null | awk 'NR > 1 {print $1 " " $2}' | sort -u | tr '\n' ' ') || true
        [ -z "$users" ] || die "$image: cannot change the size while a program uses the image: $users"
    fi
    dd if="$image" of="$WORK/old_boot.bin" bs=$SECTOR skip="$P_START" count=1 2>/dev/null
    if [ "$(uint_at "$WORK/old_boot.bin" 11 2)" != "$SECTOR" ] || \
       [ "$(uint_at "$WORK/old_boot.bin" 16 1)" != "$NUM_FATS" ] || \
       [ "$(uint_at "$WORK/old_boot.bin" 44 4)" != 2 ]; then
        echo "$image: keeps its size: its FAT32 layout is not one of this script" >&2
        KEEPS_SIZE=1
        return 0
    fi
    fsck_partition "$image" || \
        die "$image: fsck.fat found errors, so its size is not changed: $FSCK_OUT"
    files=$FSCK_FILES used=$FSCK_USED
    [ "$FSCK_TOTAL" -eq "$clusters" ] || \
        die "$image: fsck.fat counts $FSCK_TOTAL clusters, minfo $clusters"

    guid=$(sgdisk -p "$image" | sed -n 's/^Disk identifier (GUID): //p')
    part_guid=$(sgdisk -i 1 "$image" | sed -n 's/^Partition unique GUID: //p')
    [ -n "$guid" ] && [ -n "$part_guid" ] || die "$image: cannot read the GUIDs of the GPT"
    NEW_IMAGE="$image.resize.$$"
    create_volume "$NEW_IMAGE" "$PLAN_PART" "$spc" \
        --disk-guid="$guid" --partition-guid=1:"$part_guid"

    keep=$clusters keep_fat=$fatlen
    if [ "$FAT_CLUSTERS" -lt "$clusters" ]; then
        keep=$FAT_CLUSTERS
        tail_bytes=$({ dd bs=4 skip=$((fat_start * SECTOR / 4 + keep + 2)) count=0 2>/dev/null
            head -c $(( (clusters - keep) * 4 )); } < "$image" \
            | tr -d '\0' | head -c 1 | wc -c) || true
        if [ "$tail_bytes" -ne 0 ] || \
           [ $(( (keep - used) * spc * SECTOR )) -lt "$need" ]; then
            echo "$image: keeps its $((part / 2048)) MiB: files are stored in the part that $((PLAN_PART / 2048)) MiB would cut off" >&2
            rm -f "$NEW_IMAGE"
            NEW_IMAGE=''
            KEEPS_SIZE=1
            return 0
        fi
    fi
    [ "$FAT_FATLEN" -ge "$keep_fat" ] || keep_fat=$FAT_FATLEN

    room=$(df -Pk "$(dirname "$image")" | awk 'NR == 2 {print $4}')
    size=$(du -k "$image" | awk '{print $1}')
    [ "$room" -gt $((size + 262144)) ] || \
        die "$image: changing the size needs $((size / 1024)) MiB on the disk for a moment, and $((room / 1024)) MiB are free"
    echo "$image: changing the size from $((part / 2048)) to $((PLAN_PART / 2048)) MiB; its files stay"

    gpt_at=$((PART_START + PLAN_PART + ALIGN_SECTORS - 33))
    dd if="$NEW_IMAGE" of="$WORK/backup_gpt.bin" bs=$SECTOR skip=$gpt_at 2>/dev/null
    dd if="$image" of="$NEW_IMAGE" bs=1 count=$BIOS_STAGE1_BYTES conv=notrunc 2>/dev/null
    copy_sectors "$image" "$NEW_IMAGE" $BIOS_STAGE2_LBA $BIOS_STAGE2_LBA \
        $((PART_START - BIOS_STAGE2_LBA)) && \
    copy_sectors "$image" "$NEW_IMAGE" "$fat_start" \
        $((PART_START + FAT_RSV)) "$keep_fat" && \
    copy_sectors "$image" "$NEW_IMAGE" "$fat_start" \
        $((PART_START + FAT_RSV + FAT_FATLEN)) "$keep_fat" && \
    copy_sectors "$image" "$NEW_IMAGE" "$data" \
        $((PART_START + FAT_RSV + NUM_FATS * FAT_FATLEN)) $((keep * spc)) && \
    dd if="$WORK/backup_gpt.bin" of="$NEW_IMAGE" bs=$SECTOR seek=$gpt_at \
        conv=notrunc 2> "$WORK/dd.err" || \
        die "$image: copying to the new size failed, the image is unchanged: $(cat "$WORK/dd.err")"
    # volume serial number and label, in both boot sectors
    for sector in 0 "$(uint_at "$WORK/old_boot.bin" 50 2)"; do
        dd if="$WORK/old_boot.bin" of="$NEW_IMAGE" bs=1 skip=67 count=15 \
            seek=$(( (PART_START + sector) * SECTOR + 67 )) conv=notrunc 2>/dev/null
    done
    # free clusters and where to look for the next one
    dd if="$image" of="$WORK/old_info.bin" bs=$SECTOR count=1 \
        skip=$((P_START + $(uint_at "$WORK/old_boot.bin" 48 2))) 2>/dev/null
    hint=$(uint_at "$WORK/old_info.bin" 492 4)
    [ "$hint" -lt $((FAT_CLUSTERS + 2)) ] || hint=2
    put_uint "$NEW_IMAGE" $(( (PART_START + 1) * SECTOR + 488 )) 4 $((FAT_CLUSTERS - used))
    put_uint "$NEW_IMAGE" $(( (PART_START + 1) * SECTOR + 492 )) 4 "$hint"

    check_gpt "$NEW_IMAGE"
    fsck_partition "$NEW_IMAGE" || \
        die "$image: the copy with the new size has errors, the image is unchanged: $FSCK_OUT"
    if [ "$FSCK_FILES" -ne "$files" ] || [ "$FSCK_USED" -ne "$used" ]; then
        die "$image: the copy with the new size has $FSCK_FILES files in $FSCK_USED clusters instead of $files in $used, the image is unchanged"
    fi
    mv -f "$NEW_IMAGE" "$image"
    NEW_IMAGE=''
    partition_info "$image"
}

fresh_image() {
    local root=$1 image=$2 tmp target total tops top
    plan_partition "$SPC"
    total=$((PART_START + PLAN_PART + ALIGN_SECTORS))
    case $image in
        */*) mkdir -p "$(dirname "$image")" ;;
    esac
    tmp="$image.tmp"
    NEW_IMAGE=$tmp
    create_volume "$tmp" "$PLAN_PART" "$SPC"
    target="$tmp@@$P_OFFSET"

    tops=$(cat "$WORK/dirs.txt" "$WORK/files.txt" | awk -F/ '{print $1}' | LC_ALL=C sort -u)
    if [ -n "$tops" ]; then
        local -a top_args=()
        while IFS= read -r top; do
            top_args+=("./$top")
        done <<EOF
$tops
EOF
        (cd "$root" && mcopy -s -m -Q -i "$target" "${top_args[@]}" ::/) \
            </dev/null >/dev/null
    fi
    restore_names "$tmp" "$target"
    make_digests "$root"
    build_manifest "$WORK/manifest.txt"
    mcopy -o -i "$target" "$WORK/manifest.txt" "::/$MANIFEST_NAME" </dev/null >/dev/null
    if [ -n "$BIOS1" ]; then
        write_bios_boot "$tmp" "$BIOS1" "$BIOS2" "$BIOS3"
    fi
    mv "$tmp" "$image"
    NEW_IMAGE=''
    printf '%s: GPT + FAT32 ESP, %s MiB (%s files, %s MiB of data, %s KiB clusters)\n' \
        "$image" "$((total * SECTOR / 1048576))" "$(count_lines "$WORK/files.txt")" \
        "$((DATA_CLUSTERS * SPC * SECTOR / 1048576))" "$((SPC * SECTOR / 1024))"
    verify_image "$image" "$root"
}

update_image() {
    local root=$1 image=$2 target manifest_valid=0 manifest_changed=1 \
          changed_bytes released_bytes need_bytes free_bytes missing_n \
          top dir last rel
    make_digests "$root"
    build_manifest "$WORK/new_manifest"
    partition_info "$image"
    target="$image@@$P_OFFSET"
    list_image "$target"

    cut -f3 "$WORK/digests.tsv" > "$WORK/staging_rels.txt"
    if grep -Fxq -e "$MANIFEST_NAME" "$WORK/image_files.txt"; then
        if mcopy -i "$target" "::/$MANIFEST_NAME" "$WORK/old_manifest" \
                </dev/null >/dev/null 2>/dev/null; then
            parse_manifest "$WORK/old_manifest" && manifest_valid=1
        fi
    fi
    if [ "$manifest_valid" -eq 1 ] && cmp -s "$WORK/old_manifest" "$WORK/new_manifest"; then
        manifest_changed=0
    fi

    if [ "$manifest_valid" -eq 1 ]; then
        awk -F'\t' '
            NR == FNR { msha[$3] = $1; msz[$3] = $2; next }
            { if (($3 in msha) && msha[$3] == $1 && msz[$3] == $2) print $3 }' \
            "$WORK/manifest_digests.tsv" "$WORK/digests.tsv" \
            | LC_ALL=C sort > "$WORK/unchanged1.txt"
        comm -12 "$WORK/unchanged1.txt" "$WORK/image_files.txt" \
            > "$WORK/unchanged.txt"
    else
        : > "$WORK/unchanged.txt"
    fi
    comm -23 "$WORK/staging_rels.txt" "$WORK/unchanged.txt" > "$WORK/changed.txt"

    if [ "$manifest_valid" -eq 1 ]; then
        cut -f3 "$WORK/manifest_digests.tsv" > "$WORK/manifest_rels.txt"
        comm -23 "$WORK/manifest_rels.txt" "$WORK/staging_rels.txt" > "$WORK/stale1.txt"
        comm -12 "$WORK/stale1.txt" "$WORK/image_files.txt" > "$WORK/stale_files.txt"
        comm -23 "$WORK/manifest_dirs.txt" "$WORK/dirs.txt" > "$WORK/stale_dirs.txt"
    else
        # Managed top levels only -- /home always holds user data, never
        # build output, so it is never reconciled even without a manifest.
        cat "$WORK/staging_rels.txt" "$WORK/dirs.txt" \
            | awk -F/ '$1 != "home" {print $1}' \
            | LC_ALL=C sort -u > "$WORK/tops.txt"
        awk '
            FILENAME == ARGV[1] { top[$1] = 1; next }
            FILENAME == ARGV[2] { stage[$1] = 1; next }
            { split($1, a, "/"); if ((a[1] in top) && !($1 in stage)) print $1 }' \
            "$WORK/tops.txt" "$WORK/staging_rels.txt" "$WORK/image_files.txt" \
            > "$WORK/stale_files.txt"
        awk '
            FILENAME == ARGV[1] { top[$1] = 1; next }
            FILENAME == ARGV[2] { stage[$1] = 1; next }
            { split($1, a, "/"); if ((a[1] in top) && !($1 in stage)) print $1 }' \
            "$WORK/tops.txt" "$WORK/dirs.txt" "$WORK/image_dirs.txt" \
            > "$WORK/stale_dirs.txt"
    fi

    comm -12 "$WORK/changed.txt" "$WORK/image_files.txt" > "$WORK/modified.txt"
    comm -23 "$WORK/changed.txt" "$WORK/image_files.txt" > "$WORK/added.txt"
    cat "$WORK/stale_files.txt" "$WORK/modified.txt" | LC_ALL=C sort -u \
        > "$WORK/delete.txt"
    comm -23 "$WORK/dirs.txt" "$WORK/image_dirs.txt" > "$WORK/missing_dirs.txt"

    comm -12 "$WORK/changed.txt" "$WORK/image_dirs.txt" > "$WORK/conflict1.txt"
    comm -23 "$WORK/conflict1.txt" "$WORK/stale_dirs.txt" > "$WORK/conflict.txt"
    if [ -s "$WORK/conflict.txt" ]; then
        die "$(head -n 1 "$WORK/conflict.txt"): is a directory in the existing image; cannot replace it with a file (remove it or use --rebuild)"
    fi
    comm -12 "$WORK/dirs.txt" "$WORK/image_files.txt" > "$WORK/conflict1.txt"
    comm -23 "$WORK/conflict1.txt" "$WORK/delete.txt" > "$WORK/conflict.txt"
    if [ -s "$WORK/conflict.txt" ]; then
        die "$(head -n 1 "$WORK/conflict.txt"): is a file in the existing image; cannot replace it with a directory (remove it or use --rebuild)"
    fi

    changed_bytes=$(awk -F'\t' '
        NR == FNR { ch[$1] = 1; next }
        { if ($3 in ch) s += $2 }
        END { printf "%.0f\n", s }' "$WORK/changed.txt" "$WORK/digests.tsv")
    if [ "$manifest_valid" -eq 1 ]; then
        released_bytes=$(awk -F'\t' '
            NR == FNR { del[$1] = 1; next }
            { if ($3 in del) s += $2 }
            END { printf "%.0f\n", s }' "$WORK/delete.txt" "$WORK/manifest_digests.tsv")
    else
        released_bytes=$(awk -F'\t' '
            NR == FNR { del[$1] = 1; next }
            { if ($3 in del) s += $2 }
            END { printf "%.0f\n", s }' "$WORK/delete.txt" "$WORK/digests.tsv")
    fi
    missing_n=$(count_lines "$WORK/missing_dirs.txt")
    need_bytes=$((changed_bytes + missing_n * SPC * SECTOR))
    if [ "$manifest_changed" -eq 1 ]; then
        need_bytes=$((need_bytes + $(file_size "$WORK/new_manifest")))
    fi
    resize_image "$image" $((need_bytes - released_bytes))
    if [ "$KEEPS_SIZE" -eq 1 ]; then
        SIZE_SETTING=$IMAGE_SETTING
        build_manifest "$WORK/new_manifest"
        manifest_changed=1
        cmp -s "$WORK/old_manifest" "$WORK/new_manifest" && manifest_changed=0
    fi
    free_bytes=$(mdir -i "$target" ::/ </dev/null 2>/dev/null \
        | grep 'bytes free' | tail -n 1 | sed 's/[^0-9]//g')
    case $free_bytes in ''|*[!0-9]*) free_bytes=0 ;; esac
    if [ "$need_bytes" -gt $((free_bytes + released_bytes)) ]; then
        die "the existing image has not enough free space for this update: need about $(( (need_bytes - free_bytes - released_bytes) / 1048576 )) MiB more (free $((free_bytes / 1048576 )) MiB, $((released_bytes / 1048576)) MiB would be freed by the update). Raise --free-mb (IMAGE_FREE_MB) or delete files in the image."
    fi

    if [ -s "$WORK/delete.txt" ]; then
        sed 's|^|::/|' "$WORK/delete.txt" | tr '\n' '\0' | \
            xargs -0 -n 100 mdel -i "$target" || \
            die "mdel failed while updating $image"
    fi
    if [ -s "$WORK/stale_dirs.txt" ]; then
        awk -F/ '{print NF, $0}' "$WORK/stale_dirs.txt" \
            | LC_ALL=C sort -rn | cut -d' ' -f2- | sed 's|^|::/|' \
            | tr '\n' '\0' | xargs -0 -n 100 mrd -i "$target" \
            >/dev/null 2>&1 || true
    fi
    if [ -s "$WORK/missing_dirs.txt" ]; then
        awk -F/ '{print NF, $0}' "$WORK/missing_dirs.txt" \
            | LC_ALL=C sort -n | cut -d' ' -f2- | sed 's|^|::/|' \
            | tr '\n' '\0' | xargs -0 -n 100 mmd -i "$target" \
            > "$WORK/mmd.out" 2>&1 || \
            die "mmd failed in $image (is a stale file in the way? remove it or use --rebuild): $(head -n 3 "$WORK/mmd.out")"
    fi

    if [ -s "$WORK/changed.txt" ]; then
        # A tree of links to the changed files, one ln for each directory.
        awk '{
                dir = $0
                if (!sub(/\/[^\/]*$/, "", dir)) dir = "."
                print dir "\t" $0
            }' "$WORK/changed.txt" | LC_ALL=C sort > "$WORK/delta.tsv"
        cut -f1 "$WORK/delta.tsv" | uniq | sed "s|^|$WORK/delta/|" \
            | tr '\n' '\0' | xargs -0 mkdir -p
        local -a batch=()
        last=''
        while IFS=$TAB read -r dir rel; do
            if [ "${#batch[@]}" -gt 0 ] && \
               { [ "$dir" != "$last" ] || [ "${#batch[@]}" -ge 500 ]; }; then
                ln -s "${batch[@]}" "$WORK/delta/$last/"
                batch=()
            fi
            last=$dir
            batch+=("$root/$rel")
        done < "$WORK/delta.tsv"
        ln -s "${batch[@]}" "$WORK/delta/$last/"
        local -a top_args=()
        while IFS= read -r top; do
            top_args+=("./$top")
        done < <(awk -F/ '{print $1}' "$WORK/changed.txt" | LC_ALL=C sort -u)
        (cd "$WORK/delta" && mcopy -s -m -o -Q -i "$target" "${top_args[@]}" ::/) \
            </dev/null >/dev/null
    fi
    restore_names "$image" "$target"

    if [ "$manifest_changed" -eq 1 ]; then
        if grep -Fxq -e "$MANIFEST_NAME" "$WORK/image_files.txt"; then
            mdel -i "$target" "::/$MANIFEST_NAME" </dev/null >/dev/null 2>&1 || true
        fi
        mcopy -o -i "$target" "$WORK/new_manifest" "::/$MANIFEST_NAME" \
            </dev/null >/dev/null
    fi

    if [ -n "$BIOS1" ]; then
        write_bios_boot "$image" "$BIOS1" "$BIOS2" "$BIOS3"
    fi

    printf '%s: updated in place from existing image (%s modified, %s added, %s removed, %s unchanged; %s MiB written)\n' \
        "$image" "$(count_lines "$WORK/modified.txt")" \
        "$(count_lines "$WORK/added.txt")" "$(count_lines "$WORK/stale_files.txt")" \
        "$(count_lines "$WORK/unchanged.txt")" "$((changed_bytes / 1048576))"
    verify_image "$image" "$root"
}

usage() {
    echo "usage: fat_image.sh build [--rebuild] [--free-mb N] [--size-mb N] [--label L] [--cluster-sectors N] [--exclude NAME ...] [--bios-boot STAGE1 STAGE2 BOOTMANAGER] ROOT IMAGE" >&2
    echo "       fat_image.sh verify IMAGE [--root ROOT] [--exclude NAME ...]" >&2
    exit 1
}

need_tools
: > "$WORK/excludes.txt"

CMD=${1:-}
[ $# -ge 1 ] && shift
FREE_MB=256
SIZE_MB=0
LABEL=IMPLUSOS
SPC=8
REBUILD=0
BIOS1=''
BIOS2=''
BIOS3=''
ROOT_ARG=''
VERIFY_ROOT=''

case $CMD in
    build)
        while [ $# -gt 0 ]; do
            case $1 in
                --free-mb)          [ $# -ge 2 ] || usage; FREE_MB=$2; shift 2 ;;
                --size-mb)          [ $# -ge 2 ] || usage; SIZE_MB=$2; shift 2 ;;
                --label)            [ $# -ge 2 ] || usage; LABEL=$2; shift 2 ;;
                --cluster-sectors)  [ $# -ge 2 ] || usage; SPC=$2; shift 2 ;;
                --rebuild)          REBUILD=1; shift ;;
                --exclude)          [ $# -ge 2 ] || usage; printf '%s\n' "$2" >> "$WORK/excludes.txt"; shift 2 ;;
                --bios-boot)        [ $# -ge 4 ] || usage; BIOS1=$2; BIOS2=$3; BIOS3=$4; shift 4 ;;
                --)                 shift; break ;;
                -*)                 usage ;;
                *)                  break ;;
            esac
        done
        [ $# -eq 2 ] || usage
        ROOT_ARG=$1
        IMAGE_ARG=$2
        case $FREE_MB in ''|*[!0-9]*) die "--free-mb must be a number" ;; esac
        case $SIZE_MB in ''|*[!0-9]*) die "--size-mb must be a number" ;; esac
        case $SPC in 1|2|4|8|16|32|64) ;;
            *) die "--cluster-sectors must be a power of two up to 64 (32 KiB clusters)" ;;
        esac
        [ "${#LABEL}" -le 11 ] || die "--label is longer than 11 characters"
        [ -d "$ROOT_ARG" ] || die "$ROOT_ARG is not a directory"
        # The copy steps run mtools inside a subshell after cd, where a
        # relative -i image path would point at the wrong directory.
        ROOT_ARG=$(abs_path "$ROOT_ARG")
        IMAGE_ARG=$(abs_path "$IMAGE_ARG")
        if [ -n "$BIOS1" ]; then
            BIOS1=$(abs_path "$BIOS1")
            BIOS2=$(abs_path "$BIOS2")
            BIOS3=$(abs_path "$BIOS3")
        fi
        SIZE_SETTING="$FREE_MB$TAB$SIZE_MB"
        IMAGE_SETTING=''
        scan_tree "$ROOT_ARG"
        if [ -f "$IMAGE_ARG" ] && [ "$REBUILD" -eq 0 ]; then
            update_image "$ROOT_ARG" "$IMAGE_ARG"
        else
            fresh_image "$ROOT_ARG" "$IMAGE_ARG"
        fi
        ;;
    verify)
        IMAGE_ARG=''
        while [ $# -gt 0 ]; do
            case $1 in
                --root)     [ $# -ge 2 ] || usage; VERIFY_ROOT=$2; shift 2 ;;
                --exclude)  [ $# -ge 2 ] || usage; printf '%s\n' "$2" >> "$WORK/excludes.txt"; shift 2 ;;
                --)         shift
                            if [ $# -eq 1 ] && [ -z "$IMAGE_ARG" ]; then
                                IMAGE_ARG=$1
                                shift
                            fi
                            break ;;
                -*)         usage ;;
                *)          [ -z "$IMAGE_ARG" ] || usage; IMAGE_ARG=$1; shift ;;
            esac
        done
        [ $# -eq 0 ] && [ -n "$IMAGE_ARG" ] || usage
        IMAGE_ARG=$(abs_path "$IMAGE_ARG")
        if [ -n "$VERIFY_ROOT" ]; then
            VERIFY_ROOT=$(abs_path "$VERIFY_ROOT")
        fi
        verify_image "$IMAGE_ARG" "$VERIFY_ROOT"
        ;;
    *)
        usage
        ;;
esac
