#!/bin/busybox sh
b=/bin/busybox
export PATH=/usr/bin:/bin LANG=C.UTF-8 LC_ALL=C.UTF-8
FAILED=1 REPAIRED=3 BUSY=4 WRONG_KEY=5 UNSUPPORTED=6

finish(){
	$b rmdir "$TARGET" 2>/dev/null
	exit "$1"
}

connect(){
	case "$TYPE" in
	ntfs)
		ntfs-3g -o "allow_other,uid=$OWNER,gid=$OWNER" "$DEVICE" "$TARGET" ||
			ntfs-3g -o "ro,allow_other,uid=$OWNER,gid=$OWNER" "$DEVICE" "$TARGET" ;;
	btrfs|xfs|hfsplus|f2fs)
		grub-mount "$DEVICE" "$TARGET" && $b mount -o remount,allow_other "$TARGET" &&
			$b mount -o remount,ro "$TARGET" ;;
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
			printf "%.0f %.0f %d\n", offset, span, unit
		}'
}

luks_key(){
	layout=$(luks_layout) || return $UNSUPPORTED
	dump=$(printf %s "$secret" | cryptsetup luksDump -q --dump-volume-key -d - "$DEVICE")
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
	luks_key
	exit $? ;;
encrypt)
	IFS= read -r secret
	[ -n "$secret" ] || exit $FAILED
	printf %s "$secret" | cryptsetup luksFormat -q --type luks2 --cipher aes-xts-plain64 \
		--key-size 512 -d - "$DEVICE" >&2 || exit $FAILED
	luks_key
	exit $? ;;
mount)
	$b mkdir -p "$TARGET" || exit $FAILED
	connect || finish $FAILED
	exit 0 ;;
eject)
	why=$($b umount "$TARGET" 2>&1) && finish 0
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
