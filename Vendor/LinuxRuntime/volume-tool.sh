#!/bin/busybox sh
b=/bin/busybox
export PATH=/usr/bin:/bin LANG=C.UTF-8 LC_ALL=C.UTF-8
FAILED=1 REPAIRED=3 BUSY=4 WRONG_KEY=5 UNSUPPORTED=6

finish(){
	$b rmdir "$TARGET" 2>/dev/null
	exit "$1"
}

linux_driver(){
	/lib64/ld-linux-x86-64.so.2 /usr/bin/lklfuse "$DEVICE" "$TARGET" \
		-o "type=$TYPE,allow_other,default_permissions$1" && $b mountpoint -q "$TARGET"
}

grub_driver(){
	grub-mount "$DEVICE" "$TARGET" && $b mount -o remount,allow_other "$TARGET" &&
		$b mount -o remount,ro "$TARGET"
}

wait_for_driver(){
	tries=0
	while $b pgrep -f "/usr/bin/lklfuse $DEVICE " >/dev/null && [ $tries -lt 300 ]; do
		$b sleep 0.1
		tries=$((tries + 1))
	done
}

connect(){
	case "$TYPE" in
	ntfs)
		ntfs-3g -o "allow_other,uid=$OWNER,gid=$OWNER" "$DEVICE" "$TARGET" ||
			ntfs-3g -o "ro,allow_other,uid=$OWNER,gid=$OWNER" "$DEVICE" "$TARGET" ;;
	btrfs|xfs)
		linux_driver "" ||
			{ linux_driver ",ro" && $b mount -o remount,ro "$TARGET"; } || grub_driver ;;
	hfsplus|f2fs)
		grub_driver ;;
	apfs)
		fsapfsmount -X allow_other "$DEVICE" "$TARGET" >/dev/null &&
			$b mount -o remount,ro "$TARGET" ;;
	*)
		false ;;
	esac
}

luks_layout(){
	cryptsetup luksDump "$DEVICE" | $b awk '
		/^Version:/ { version = $2 }
		/^Requirements:/ { bad = 1 }
		/^[^ \t]/ { inside = /^Data segments:/ }
		/^Cipher name:/ { name = $3 }
		/^Cipher mode:/ { mode = $3 }
		/^Payload offset:/ { offset = $3 * 512; unit = 512 }
		inside && /^ +[0-9]+: / { ++segments; if ($2 != "crypt") bad = 1 }
		inside && $1 == "offset:" { offset = $2 }
		inside && $1 == "length:" { span = $2 ~ /^[0-9]+$/ ? $2 : 0 }
		inside && $1 == "cipher:" { cipher = $2 }
		inside && $1 == "sector:" { unit = $2 }
		inside && $1 == "integrity:" { bad = 1 }
		END {
			if (version == 1) { cipher = name "-" mode; segments = 1 }
			if (bad || segments != 1 || cipher != "aes-xts-plain64") exit 1
			printf "%.0f %.0f %d 0 0 0 0 0 0 0 0\n", offset, span, unit
		}'
}

number_at(){
	$b dd if="$DEVICE" bs=1 skip="$1" count="$2" 2>/dev/null | $b od -An -v -t "u$2" | $b tr -d ' \n'
}

bitlk_layout(){
	cryptsetup bitlkDump "$DEVICE" | $b awk '
		/^Version:/ && $2 != 2 { bad = 1 }
		/^Sector size:/ { unit = $3 }
		/^Cipher mode:/ { cipher = index(" xts-plain64 cbc-eboiv   cbc-elephant", " " $3) }
		/protected with clear key/ { bad = 1 }
		/FVE metadata area/ { area = 1 }
		/: Volume header/ { area = 0; inside = 1 }
		$1 == "Offset:" { if (area) hidden = hidden " " $2; else start = $2 }
		$1 == "Size:" { if (area) size = $2; else if (inside) length_of_start = $2 }
		END {
			if (bad || !unit || !cipher || split(hidden, places, " ") != 3 || !start) exit 1
			printf "0 0 %d %d 1 %.0f %.0f%s %d\n", unit, (cipher - 1) / 12, start, length_of_start, hidden, size
		}'
}

bitlk_is_whole(){
	at=160
	[ "$($b dd if="$DEVICE" bs=1 skip=3 count=8 2>/dev/null)" = "-FVE-FS-" ] || at=424
	[ "$(number_at $at 4)" = 1231541819 ] || return 1
	place=$(number_at $((at + 16)) 8)
	[ "$(number_at $((place + 12)) 2) $(number_at $((place + 14)) 2)" = "4 4" ]
}

volume_key(){
	kind=luksDump
	if [ "$TYPE" = bitlocker ]; then
		kind=bitlkDump
		bitlk_is_whole && layout=$(bitlk_layout) || return $UNSUPPORTED
	else
		layout=$(luks_layout) || return $UNSUPPORTED
	fi
	dump=$(printf %s "$secret" | cryptsetup $kind -q --dump-volume-key -d - "$DEVICE" 2>/dev/null)
	case $? in 0) ;; 2) return $WRONG_KEY ;; *) return $FAILED ;; esac
	printf '%s ' $layout
	printf '%s\n' "$dump" | $b awk '
		/^[^ \t]/ { inside = 0 }
		/^MK dump:/ { inside = 1; sub(/^MK dump:/, "") }
		inside { gsub(/[ \t]/, ""); printf "%s", $0 }
		END { print "" }'
}

case "$1" in
unlock)
	IFS= read -r secret
	volume_key
	exit $? ;;
encrypt)
	IFS= read -r secret
	[ -n "$secret" ] || exit $FAILED
	printf %s "$secret" | cryptsetup luksFormat -q --type luks2 --cipher aes-xts-plain64 \
		--key-size 512 -d - "$DEVICE" >&2 || exit $FAILED
	volume_key
	exit $? ;;
mount)
	$b mkdir -p "$TARGET" || exit $FAILED
	connect || finish $FAILED
	exit 0 ;;
eject)
	why=$($b umount "$TARGET" 2>&1) && { wait_for_driver; finish 0; }
	case "$why" in *busy*) exit $BUSY ;; esac
	exit $FAILED ;;
format)
	case "$TYPE" in
	ntfs) mkntfs -Q -q -F -L "$LABEL" "$DEVICE" ;;
	ext4) mke2fs -q -F -t ext4 -L "$LABEL" -E "root_owner=$OWNER:$OWNER" "$DEVICE" ;;
	*) false ;;
	esac || exit $FAILED
	exit 0 ;;
check)
	case "$TYPE" in
	ntfs)
		ntfsfix "$DEVICE" && exit 0 ;;
	ext2|ext3|ext4)
		e2fsck -f -y "$DEVICE"
		case $? in 0) exit 0 ;; 1|2|3) exit $REPAIRED ;; esac ;;
	fat12|fat16|fat32)
		fsck.fat -a "$DEVICE"
		case $? in 0) exit 0 ;; 1) exit $REPAIRED ;; esac ;;
	exfat)
		fsck.exfat -y "$DEVICE"
		case $? in 0) exit 0 ;; 1) exit $REPAIRED ;; esac ;;
	btrfs)
		btrfs check --readonly "$DEVICE" && exit 0 ;;
	esac
	exit $FAILED ;;
esac
exit $FAILED
