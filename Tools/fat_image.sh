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
#        D<TAB>directory
#        F<TAB>sha256<TAB>size<TAB>path
#
#    An image without that manifest (for example one made by the former
#    Python tool, which wrote JSON instead) has its build-managed top level
#    recopied once; user data is still left alone.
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
# filesystem itself with fsck.fat on the extracted partition. With --root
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

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fat_image.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

die() {
    echo "fat_image: $*" >&2
    exit 1
}

need_tools() {
    local t missing=''
    for t in sgdisk mkfs.fat fsck.fat mcopy mdel mmd mrd mren mdir minfo \
             awk sort comm cut dd od find readlink stat; do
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

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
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

is_excluded() {
    local top=$1 e
    [ -s "$WORK/excludes.txt" ] || return 1
    while IFS= read -r e; do
        [ "$e" = "$top" ] && return 0
    done < "$WORK/excludes.txt"
    return 1
}

# scan_tree ROOT -- check the staging tree against FAT32 limits.
# Writes $WORK/dirs.txt, $WORK/files.txt (sorted relative paths) and
# $WORK/sizes.tsv (size<TAB>path, same order as files.txt).
scan_tree() {
    local root=$1 rel top base parent lower sz
    if ! (cd "$root" && find -L . -mindepth 1 -print) \
            > "$WORK/find.txt" 2> "$WORK/find.err"; then
        die "cannot walk the staging tree $root: $(cat "$WORK/find.err")"
    fi
    if [ -s "$WORK/find.err" ]; then
        die "the staging tree cannot be put on FAT32: $(cat "$WORK/find.err")"
    fi
    if ! (cd "$root" && find -L . -mindepth 1 ! -type f ! -type d -print) \
            > "$WORK/other.txt" 2>/dev/null; then
        die "cannot walk the staging tree $root"
    fi
    if [ -s "$WORK/other.txt" ]; then
        die "the staging tree cannot be put on FAT32 (not a regular file or directory, or a dangling/symbolic-link loop): $(head -n 3 "$WORK/other.txt" | tr '\n' ' ')"
    fi

    : > "$WORK/dirs.txt"
    : > "$WORK/files.txt"
    while IFS= read -r rel; do
        rel=${rel#./}
        top=${rel%%/*}
        is_excluded "$top" && continue
        if [ -d "$root/$rel" ]; then
            printf '%s\n' "$rel" >> "$WORK/dirs.txt"
        else
            printf '%s\n' "$rel" >> "$WORK/files.txt"
        fi
    done < "$WORK/find.txt"
    LC_ALL=C sort -o "$WORK/dirs.txt" "$WORK/dirs.txt"
    LC_ALL=C sort -o "$WORK/files.txt" "$WORK/files.txt"

    cat "$WORK/dirs.txt" "$WORK/files.txt" > "$WORK/all.txt"
    : > "$WORK/checkkeys.txt"
    while IFS= read -r rel; do
        base=${rel##*/}
        case $base in
            *.|*" ") die "$rel: FAT drops a trailing dot or space from a name" ;;
        esac
        [ "${#base}" -le 255 ] || die "$rel: name is longer than 255 characters"
        printf '%s' "$base" | grep -q '[^ -~]' && \
            die "$rel: non-ASCII or control character in name (FAT long names here are read as ASCII)"
        printf '%s' "$base" | grep -q '["*/:<>?\\|]' && \
            die "$rel: name has a character FAT cannot hold"
        parent=${rel%/*}
        [ "$parent" = "$rel" ] && parent=''
        parent=$(printf '%s' "$parent" | tr '[:upper:]' '[:lower:]')
        lower=$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')
        printf '%s/%s\n' "$parent" "$lower" >> "$WORK/checkkeys.txt"
        top=${rel%%/*}
        if [ "$top" = "$rel" ]; then
            lower=$(printf '%s' "$top" | tr '[:upper:]' '[:lower:]')
            [ "$lower" != "$(printf '%s' "$MANIFEST_NAME" | tr '[:upper:]' '[:lower:]')" ] || \
                die "the staging tree contains the reserved name $MANIFEST_NAME"
        fi
    done < "$WORK/all.txt"
    LC_ALL=C sort "$WORK/checkkeys.txt" | uniq -d > "$WORK/dup.txt"
    if [ -s "$WORK/dup.txt" ]; then
        die "names that differ only in case break on FAT (case-insensitive): $(head -n 3 "$WORK/dup.txt" | tr '\n' ' ')"
    fi

    : > "$WORK/sizes.tsv"
    DATA_BYTES=0
    while IFS= read -r rel; do
        sz=$(file_size "$root/$rel")
        [ "$sz" -le "$FAT32_MAX_FILE" ] || \
            die "$rel: $sz bytes is more than a FAT32 file can hold (4 GiB - 1)"
        printf '%s\t%s\n' "$sz" "$rel" >> "$WORK/sizes.tsv"
        DATA_BYTES=$((DATA_BYTES + sz))
    done < "$WORK/files.txt"
}

# needed_clusters CLUSTER_BYTES -- sets USED_CLUSTERS for the scanned tree.
needed_clusters() {
    local cb=$1 sz rel
    DATA_CLUSTERS=0
    while IFS="$(printf '\t')" read -r sz rel; do
        DATA_CLUSTERS=$((DATA_CLUSTERS + (sz + cb - 1) / cb))
    done < "$WORK/sizes.tsv"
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

make_digests() {
    local root=$1 sz rel
    : > "$WORK/digests.tsv"
    while IFS="$(printf '\t')" read -r sz rel; do
        printf '%s\t%s\t%s\n' "$(sha256_of "$root/$rel")" "$sz" "$rel" \
            >> "$WORK/digests.tsv"
    done < "$WORK/sizes.tsv"
}

build_manifest() {
    local out=$1 d sha sz rel
    {
        printf '%s\n' "$MANIFEST_HEADER"
        while IFS= read -r d; do
            printf 'D\t%s\n' "$d"
        done < "$WORK/dirs.txt"
        while IFS="$(printf '\t')" read -r sha sz rel; do
            printf 'F\t%s\t%s\t%s\n' "$sha" "$sz" "$rel"
        done < "$WORK/digests.tsv"
    } > "$out"
}

# parse_manifest RAW -- on success writes manifest_digests.tsv / manifest_dirs.txt
parse_manifest() {
    local raw=$1
    [ -f "$raw" ] || return 1
    [ "$(head -n 1 "$raw")" = "$MANIFEST_HEADER" ] || return 1
    awk -F'\t' '$1 == "F" {print $2 "\t" $3 "\t" $4}' "$raw" \
        > "$WORK/manifest_digests.tsv"
    awk -F'\t' '$1 == "D" {print $2}' "$raw" | LC_ALL=C sort \
        > "$WORK/manifest_dirs.txt"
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
                if ($i == "EF00") { print $2, $3; exit }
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
    FAT_BIG=$(printf '%s\n' "$out" | awk '/^big size:/{print $3; exit}')
    FAT_FATLEN=$(printf '%s\n' "$out" | awk -F= '/^Big fatlen=/{print $2; exit}')
    FAT_RSV=$(printf '%s\n' "$out" | awk '/^reserved \(boot\) sectors:/{print $4; exit}')
    FAT_SPC=$(printf '%s\n' "$out" | awk '/^cluster size:/{print $3; exit}')
    FAT_HIDDEN=$(printf '%s\n' "$out" | awk '/^hidden sectors:/{print $3; exit}')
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
    local target=$1 line rel
    mdir -s -b -i "$target" ::/ </dev/null > "$WORK/mdir.txt" 2>/dev/null || \
        die "cannot list the ESP at $target (mdir failed)"
    : > "$WORK/image_files.txt"
    : > "$WORK/image_dirs.txt"
    while IFS= read -r line; do
        case $line in
            '::/') continue ;;
            '::/'*) rel=${line#'::/'} ;;
            *) continue ;;
        esac
        case $rel in
            */) printf '%s\n' "${rel%/}" >> "$WORK/image_dirs.txt" ;;
            *)  printf '%s\n' "$rel" >> "$WORK/image_files.txt" ;;
        esac
    done < "$WORK/mdir.txt"
    LC_ALL=C sort -o "$WORK/image_files.txt" "$WORK/image_files.txt"
    LC_ALL=C sort -o "$WORK/image_dirs.txt" "$WORK/image_dirs.txt"
}

# restore_names IMAGE TARGET -- undo mtools' replacement of +,;=[] with _
restore_names() {
    local image=$1 target=$2 attempt rel parent base mangled stored have
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
        list_image "$target"
        cat "$WORK/image_files.txt" "$WORK/image_dirs.txt" > "$WORK/image_all.txt"
        : > "$WORK/wrong.txt"
        while IFS= read -r rel; do
            grep -Fxq -e "$rel" "$WORK/image_all.txt" && continue
            parent=${rel%/*}
            [ "$parent" = "$rel" ] && parent=''
            base=${rel##*/}
            mangled=$(printf '%s' "$base" | tr '+;,=[]' '______')
            if [ -n "$parent" ]; then
                stored="$parent/$mangled"
            else
                stored="$mangled"
            fi
            [ "$stored" = "$rel" ] && continue
            grep -Fxq -e "$stored" "$WORK/image_all.txt" || continue
            grep -Fxq -e "$stored" "$WORK/all.txt" && continue
            printf '%s\t%s\n' "$stored" "$base" >> "$WORK/wrong.txt"
        done <<EOF
$(cat "$WORK/dirs.txt" "$WORK/files.txt")
EOF
        [ -s "$WORK/wrong.txt" ] || return 0
        while IFS="$(printf '\t')" read -r stored base; do
            mren -i "$target" "::/$stored" "$base" </dev/null >/dev/null 2>&1 || \
                die "$image: cannot rename ::/$stored back to $base"
        done < "$WORK/wrong.txt"
        have=$attempt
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

resolve_link() {
    local p=$1 t i
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        [ -L "$p" ] || break
        t=$(readlink "$p")
        case $t in
            /*) p=$t ;;
            *)  p=$(dirname "$p")/$t ;;
        esac
    done
    printf '%s' "$p"
}

# verify_image IMAGE ROOT|"" -- ROOT empty means: layout only.
verify_image() {
    local image=$1 root=$2 target esp_size fsck_out used total rel lower \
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

    esp_size=$P_SECTORS
    dd if="$image" of="$WORK/esp.img" bs=$SECTOR skip="$P_START" \
        count="$esp_size" conv=sparse 2>/dev/null || \
        dd if="$image" of="$WORK/esp.img" bs=$SECTOR skip="$P_START" \
        count="$esp_size" 2>/dev/null
    fsck_out=$(fsck.fat -n "$WORK/esp.img" 2>&1) || \
        die "$image: fsck.fat failed: $fsck_out"

    list_image "$target"
    nfiles=$(count_lines "$WORK/image_files.txt")
    ndirs=$(count_lines "$WORK/image_dirs.txt")
    used=$(awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\/[0-9]+$/){split($i,a,"/"); print a[1]; exit}}' <<< "$fsck_out")
    total=$(awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\/[0-9]+$/){split($i,a,"/"); print a[2]; exit}}' <<< "$fsck_out")
    free_mib=0
    case $used in ''|*[!0-9]*) used=0 ;; esac
    case $total in ''|*[!0-9]*) total=0 ;; esac
    if [ "$total" -gt 0 ]; then
        free_mib=$(( (total - used) * FAT_SPC * SECTOR / 1048576 ))
    fi
    printf '%s: ESP: FAT32, %s MiB at sector %s, %s files in %s directories, %s MiB free\n' \
        "$image" "$((P_SECTORS * SECTOR / 1048576))" "$P_START" \
        "$nfiles" "$((ndirs + 1))" "$free_mib"
    [ -z "$info" ] || printf '%s\n' "$info"

    tr '[:upper:]' '[:lower:]' < "$WORK/image_files.txt" \
        > "$WORK/image_files_lower.txt"
    if ! grep -Fxq -e 'efi/boot/bootx64.efi' "$WORK/image_files_lower.txt" && \
       ! grep -Fxq -e 'efi/boot/bootaa64.efi' "$WORK/image_files_lower.txt"; then
        die "$image: no EFI/BOOT/BOOTX64.EFI or BOOTAA64.EFI on the ESP"
    fi

    if [ -n "$root" ]; then
        scan_tree "$root"
        while IFS= read -r rel; do
            if ! grep -Fxq -e "$rel" "$WORK/image_files.txt"; then
                lower=$(printf '%s' "$rel" | tr '[:upper:]' '[:lower:]')
                rel2=$(awk -v t="$lower" 'tolower($0) == t {print; exit}' \
                       "$WORK/image_files.txt")
                if [ -n "$rel2" ]; then
                    die "$rel: stored as $rel2 in the image"
                fi
                die "$rel: missing from the image"
            fi
        done < "$WORK/files.txt"
        while IFS= read -r rel; do
            grep -Fxq -e "$rel" "$WORK/image_files.txt" && continue
            [ "$(printf '%s' "$rel" | tr '[:upper:]' '[:lower:]')" = \
              "$(printf '%s' "$MANIFEST_NAME" | tr '[:upper:]' '[:lower:]')" ] && continue
            echo "warning: $rel: in the image but not in the tree" >&2
        done < "$WORK/image_files.txt"
    fi
    echo "$image: layout OK"
}

fresh_image() {
    local root=$1 image=$2 tmp target part total blocks used slack \
          free_clusters min_part tops top
    needed_clusters $((SPC * SECTOR))
    used=$USED_CLUSTERS
    slack=$((used / 100 + 64))
    free_clusters=$(( (FREE_MB * 1048576 + SPC * SECTOR - 1) / (SPC * SECTOR) ))
    part=$(partition_sectors $((used + slack + free_clusters)) "$SPC")
    if [ "$SIZE_MB" -gt 0 ]; then
        min_part=$(partition_sectors $((used + slack)) "$SPC")
        if [ $((SIZE_MB * 2048)) -lt "$min_part" ]; then
            die "--size-mb $SIZE_MB is too small: the tree needs about $(( (min_part + 2047) / 2048 )) MiB"
        fi
        part=$(align_up $((SIZE_MB * 2048)) "$ALIGN_SECTORS")
    fi
    total=$((PART_START + part + ALIGN_SECTORS))

    case $image in
        */*) mkdir -p "$(dirname "$image")" ;;
    esac
    tmp="$image.tmp"
    rm -f "$tmp"
    dd if=/dev/zero of="$tmp" bs=$SECTOR seek="$total" count=0 2>/dev/null
    sgdisk --clear \
        --new=1:$PART_START:$((PART_START + part - 1)) \
        --typecode=1:EF00 --change-name=1:"$PART_NAME" "$tmp" >/dev/null
    check_gpt "$tmp"
    partition_info "$tmp"
    [ "$P_START" -eq "$PART_START" ] || \
        die "$image: sgdisk put the ESP at sector $P_START, not $PART_START"

    target="$tmp@@$((PART_START * SECTOR))"
    # mkfs.fat counts BLOCKS in 1 KiB units including the reserved sectors,
    # and rounds the volume size up to a whole track (63 sectors here), so
    # ask for a little less than the partition and check the result below.
    blocks=$(( (part - 126 + RESERVED_SECTORS) / 2 ))
    if ! mkfs.fat -F 32 -S $SECTOR -s "$SPC" -f 2 -R $RESERVED_SECTORS \
            -h $PART_START -g 255/63 --offset=$PART_START \
            -n "$LABEL" "$tmp" "$blocks" > "$WORK/mkfs.out" 2>&1; then
        die "mkfs.fat failed: $(cat "$WORK/mkfs.out")"
    fi
    fat_info "$target"
    [ "$FAT_TYPE" = FAT32 ] || die "$image: mkfs.fat did not create a FAT32 volume"
    if [ -z "$FAT_BIG" ] || [ "$FAT_BIG" -gt "$part" ]; then
        die "$image: mkfs.fat made a $FAT_BIG-sector volume inside a $part-sector partition"
    fi
    [ "$FAT_CLUSTERS" -ge "$FAT32_MIN_CLUSTERS" ] || \
        die "$image: FAT32 layout with only $FAT_CLUSTERS clusters (<65525)"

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
    printf '%s: GPT + FAT32 ESP, %s MiB (%s files, %s MiB of data, %s KiB clusters)\n' \
        "$image" "$((total * SECTOR / 1048576))" "$(count_lines "$WORK/files.txt")" \
        "$((DATA_CLUSTERS * SPC * SECTOR / 1048576))" "$((SPC * SECTOR / 1024))"
    verify_image "$image" "$root"
}

update_image() {
    local root=$1 image=$2 target manifest_valid=0 manifest_changed=1 \
          changed_bytes released_bytes need_bytes free_bytes missing_n \
          src dst top rel stored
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
        END { print s + 0 }' "$WORK/changed.txt" "$WORK/digests.tsv")
    if [ "$manifest_valid" -eq 1 ]; then
        released_bytes=$(awk -F'\t' '
            NR == FNR { del[$1] = 1; next }
            { if ($3 in del) s += $2 }
            END { print s + 0 }' "$WORK/delete.txt" "$WORK/manifest_digests.tsv")
    else
        released_bytes=$(awk -F'\t' '
            NR == FNR { del[$1] = 1; next }
            { if ($3 in del) s += $2 }
            END { print s + 0 }' "$WORK/delete.txt" "$WORK/digests.tsv")
    fi
    missing_n=$(count_lines "$WORK/missing_dirs.txt")
    need_bytes=$((changed_bytes + missing_n * SPC * SECTOR))
    if [ "$manifest_changed" -eq 1 ]; then
        need_bytes=$((need_bytes + $(file_size "$WORK/new_manifest")))
    fi
    free_bytes=$(mdir -i "$target" ::/ </dev/null 2>/dev/null \
        | grep 'bytes free' | tail -n 1 | sed 's/[^0-9]//g')
    case $free_bytes in ''|*[!0-9]*) free_bytes=0 ;; esac
    if [ "$need_bytes" -gt $((free_bytes + released_bytes)) ]; then
        die "the existing image has not enough free space for this update: need about $(( (need_bytes - free_bytes - released_bytes) / 1048576 )) MiB more (free $((free_bytes / 1048576 )) MiB, $((released_bytes / 1048576)) MiB would be freed by the update). Rebuild with --rebuild or free space on the image."
    fi

    if [ -s "$WORK/delete.txt" ]; then
        sed 's|^|::/|' "$WORK/delete.txt" | tr '\n' '\0' | \
            xargs -0 -n 100 mdel -i "$target" || \
            die "mdel failed while updating $image"
    fi
    if [ -s "$WORK/stale_dirs.txt" ]; then
        awk -F/ '{print NF, $0}' "$WORK/stale_dirs.txt" \
            | LC_ALL=C sort -rn | cut -d' ' -f2- > "$WORK/stale_dirs_rev.txt"
        while IFS= read -r rel; do
            mrd -i "$target" "::/$rel" </dev/null >/dev/null 2>&1 || true
        done < "$WORK/stale_dirs_rev.txt"
    fi
    if [ -s "$WORK/missing_dirs.txt" ]; then
        awk -F/ '{print NF, $0}' "$WORK/missing_dirs.txt" \
            | LC_ALL=C sort -n | cut -d' ' -f2- > "$WORK/missing_sorted.txt"
        while IFS= read -r rel; do
            mmd -i "$target" "::/$rel" </dev/null >/dev/null 2>&1 || \
                die "mmd failed for ::/$rel in $image (is a stale file in the way? remove it or use --rebuild)"
        done < "$WORK/missing_sorted.txt"
    fi

    if [ -s "$WORK/changed.txt" ]; then
        mkdir -p "$WORK/delta"
        while IFS= read -r rel; do
            src=$(resolve_link "$root/$rel")
            dst="$WORK/delta/$rel"
            mkdir -p "$(dirname "$dst")"
            ln "$src" "$dst" 2>/dev/null || cp -L "$root/$rel" "$dst"
        done < "$WORK/changed.txt"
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
