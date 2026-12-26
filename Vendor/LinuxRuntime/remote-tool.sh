#!/bin/busybox sh
b=/bin/busybox
export PATH=/usr/bin:/bin LC_ALL=C.UTF-8
BUSY=4

case "$1" in
connect)
	$b mkdir -p "$TARGET" || exit 1
	o=StrictHostKeyChecking=accept-new,NumberOfPasswordPrompts=1
	o=$o,ConnectTimeout=15,ServerAliveInterval=15,ServerAliveCountMax=3
	if [ "$ASK" = 1 ]; then o=$o,password_stdin; else o=$o,BatchMode=yes; fi
	sshfs -o "ssh_command=ssh -E $TARGET.log" -o "$o" -p "$PORT" "$REMOTE" "$TARGET" 2>>"$TARGET.log" && {
		$b rm -f "$TARGET.log"
		exit 0
	}
	$b rmdir "$TARGET" 2>/dev/null
	exit 1 ;;
disconnect)
	why=$($b umount "$TARGET" 2>&1) || {
		case "$why" in *busy*) exit $BUSY ;; esac
		exit 1
	}
	$b rmdir "$TARGET" 2>/dev/null
	exit 0 ;;
esac
exit 1
