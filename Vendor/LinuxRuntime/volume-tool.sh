#!/bin/busybox sh
b=/bin/busybox
export PATH=/usr/bin:/bin LANG=C.UTF-8 LC_ALL=C.UTF-8
FAILED=1 REPAIRED=3 BUSY=4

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

case "$1" in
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
