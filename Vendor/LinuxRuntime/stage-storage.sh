#!/usr/bin/env bash
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}" "${STORAGE_LOCK:?}"

PROGRAMS="ntfs-3g ntfsfix ntfslabel mkntfs grub-mount fsapfsmount
	mke2fs e2fsck tune2fs resize2fs dumpe2fs mkfs.fat fsck.fat
	mkfs.exfat fsck.exfat btrfs mkfs.btrfs xfs_repair mkfs.xfs xfs_db
	sshfs ssh sftp scp ssh-keygen smbnetfs dropbear dropbearkey bwrap
	gocryptfs fusermount3 cryptsetup lklfuse smbd smbpasswd"
SHARE_HELPERS="samba-dcerpcd rpcd_classic rpcd_winreg"

log(){ echo "[storage] $*" >&2; }
die(){ echo "[storage] ERROR: $*" >&2; exit 1; }

HERE="$(cd "$(dirname "$0")" && pwd)"
W="$WORK_DIR/storage"; rm -rf "$W"; mkdir -p "$W"
while IFS=$'\t' read -r pkg ver url sha; do
	case "$pkg" in ''|\#*) continue ;; esac
	deb="$CACHE_DIR/${url##*/}"
	[ -s "$deb" ] || die "missing $deb for $pkg (make -C Vendor/LinuxRuntime storagedata fetches it)"
	case "$deb" in *.nar.zst)
		mkdir -p "$W/usr/bin"
		zstd -dcq "$deb" | python3 -I "$HERE/unpack-nar.py" "$W/usr/bin" bin/lklfuse ||
			die "cannot extract $deb (is zstd installed?)"
		chmod 0755 "$W/usr/bin/lklfuse"
		if [ -n "${LICENSE_DIR:-}" ]; then
			mkdir -p "$LICENSE_DIR"
			cp -f "$HERE/$pkg.copyright" "$LICENSE_DIR/$pkg.copyright"
		fi
		continue ;;
	esac
	( cd "$W" && ar x "$deb" && { tar -xf data.tar.xz 2>/dev/null || tar --zstd -xf data.tar.zst; } ) ||
		die "cannot extract $deb"
	if [ -n "${LICENSE_DIR:-}" ] && [ -f "$W/usr/share/doc/$pkg/copyright" ]; then
		mkdir -p "$LICENSE_DIR"
		cp -f "$W/usr/share/doc/$pkg/copyright" "$LICENSE_DIR/$pkg.copyright"
	fi
done < "$STORAGE_LOCK"

find_file(){
	local dir
	for dir in "$@"; do
		if [ -e "$dir" ]; then readlink -f "$dir"; return 0; fi
	done
	return 1
}

LIBDIR="$STAGE_DIR/usr/lib/x86_64-linux-gnu"
mkdir -p "$STAGE_DIR/usr/bin" "$STAGE_DIR/etc" "$LIBDIR"
queue=""
for name in $PROGRAMS; do
	from="$(find_file "$W/usr/bin/$name" "$W/usr/sbin/$name" "$W/bin/$name" "$W/sbin/$name")" ||
		die "$name is in no package"
	install -m 0755 "$from" "$STAGE_DIR/usr/bin/$name"
	queue="$queue $STAGE_DIR/usr/bin/$name"
done
mkdir -p "$STAGE_DIR/usr/lib"
install -m 0755 "$(find_file "$W/usr/lib/openssh/sftp-server")" "$STAGE_DIR/usr/lib/sftp-server"
mkdir -p "$STAGE_DIR/usr/libexec/samba"
for name in $SHARE_HELPERS; do
	from="$(find_file "$W/usr/libexec/samba/$name")" || die "$name is in no package"
	install -m 0755 "$from" "$STAGE_DIR/usr/libexec/samba/$name"
	queue="$queue $STAGE_DIR/usr/libexec/samba/$name"
done
install -m 0755 "$(dirname "$0")/volume-tool.sh" "$STAGE_DIR/usr/bin/volume-tool"
install -m 0755 "$(dirname "$0")/remote-tool.sh" "$STAGE_DIR/usr/bin/remote-tool"
install -m 0755 "$(dirname "$0")/sandbox.sh" "$STAGE_DIR/usr/bin/sandbox"
install -m 0644 "$W/etc/mke2fs.conf" "$STAGE_DIR/etc/mke2fs.conf"

missing=0
seen=" "
while [ -n "$queue" ]; do
	next=""
	for need in $(readelf -d $queue 2>/dev/null | awk -F'[][]' '/\(NEEDED\)/{print $2}' | sort -u); do
		case "$seen" in *" $need "*) continue ;; esac
		seen="$seen$need "
		[ -e "$STAGE_DIR/lib64/$need" ] && continue
		if [ ! -e "$LIBDIR/$need" ] &&
			from="$(find_file "$W/usr/lib/x86_64-linux-gnu/$need" "$W/lib/x86_64-linux-gnu/$need" \
				"$W/usr/lib/x86_64-linux-gnu/samba/$need")"; then
			install -m 0755 "$from" "$LIBDIR/$need"
		fi
		if [ -e "$LIBDIR/$need" ]; then
			next="$next $LIBDIR/$need"
		else
			log "$need is needed but is in no package"
			missing=$((missing+1))
		fi
	done
	queue="$next"
done
[ "$missing" -eq 0 ] || die "$missing libraries missing"
log "staged $(echo $PROGRAMS | wc -w | tr -d ' ') programs for disks, remote folders and sandboxes"
