#!/bin/busybox sh
b=/bin/busybox
export PATH=/usr/bin:/bin LC_ALL=C.UTF-8
BUSY=4
WRONG_PASSWORD=12
SMB_PORT=445
SMB_DENIED='login failed:.*(logon|account|password)|NT_STATUS_(LOGON|ACCOUNT|PASSWORD|ACCESS_DENIED)'

ssh_connect(){
	$b mkdir -p "$TARGET" || exit 1
	o=StrictHostKeyChecking=accept-new,NumberOfPasswordPrompts=1
	o=$o,ConnectTimeout=15,ServerAliveInterval=15,ServerAliveCountMax=3
	if [ "$ASK" = 1 ]; then o=$o,password_stdin; else o=$o,BatchMode=yes; fi
	sshfs -o "ssh_command=ssh -E $TARGET.log" -o "$o" -p "$PORT" "$REMOTE" "$TARGET" 2>>"$TARGET.log" && {
		$b rm -f "$TARGET.log"
		exit 0
	}
	$b rmdir "$TARGET" 2>/dev/null
	exit 1
}

quoted(){ printf '%s' "$1" | $b sed 's/[\\"]/\\&/g'; }

smb_places(){
	settings="${TARGET%/*}/.smb/${TARGET##*/}"
}

smb_forget(){
	$b rm -rf "$settings"
	$b rmdir "$TARGET" 2>/dev/null
}

smb_settings(){
	{
		echo 'use_libsecret "false"'
		echo 'smb_query_browsers "false"'
		echo 'config_update_period 0'
		echo "smb_debug_level $1"
		echo "host \"$(quoted "$HOST")\" visible=true"
		echo "auth \"$(quoted "$HOST")\" \"$(quoted "$LOGIN")\" \"$(quoted "$secret")\""
	} >"$settings/.smb/smbnetfs.conf"
}

smb_refuse(){
	echo "$1" >"$TARGET.log"
	smb_forget
	exit 1
}

smb_check(){
	log="$settings/log"
	smb_settings 3
	HOME="$settings" smbnetfs -f "$TARGET" >"$log" 2>&1 &
	server=$!
	for i in 1 2 3 4 5 6 7 8 9 10; do
		$b grep -q " $TARGET " /proc/mounts && break
		$b usleep 200000
	done
	shown=$($b ls -A "$TARGET/$HOST$FOLDER/" 2>&1)
	found=$?
	$b umount "$TARGET"
	wait $server
	share="${FOLDER#/}"
	share="${share%%/*}"
	if [ -z "$PLAIN" ] && $b grep -qE "$SMB_DENIED" "$log"; then smb_refuse 'Permission denied'; fi
	if [ $found != 0 ]; then smb_refuse 'No such file'; fi
	if [ -n "$shown" ]; then return; fi
	if [ -n "$share" ] && $b grep -qiF "connect ok: //$HOST/$share:" "$log"; then return; fi
	if $b grep -qE "$SMB_DENIED" "$log"; then smb_refuse 'Permission denied'; fi
	smb_refuse 'No such file'
}

smb_connect(){
	umask 077
	IFS= read -r secret
	smb_places
	$b mkdir -p "$TARGET" "$settings/.smb" || exit 1
	why=$($b nc -z -w 10 "$HOST" $SMB_PORT 2>&1) || case "$why" in
		*'bad address'*) smb_refuse 'Could not resolve' ;;
		*) smb_refuse 'timed out' ;;
	esac
	{
		echo '[global]'
		echo 'unix charset = UTF-8'
		echo 'dos charset = ASCII'
		echo 'client use kerberos = disabled'
		for part in lock state cache pid; do echo "$part directory = $settings"; done
		echo "private dir = $settings"
	} >"$settings/.smb/smb.conf"
	smb_check
	smb_settings 0
	HOME="$settings" smbnetfs "$TARGET" >/dev/null 2>&1 &&
		$b ls "$TARGET/$HOST$FOLDER/" >/dev/null 2>&1 &&
		printf '%s' "$HOST$FOLDER" >"$settings/folder" && {
		$b rm -f "$log" "$settings/.smb/smbnetfs.conf"
		exit 0
	}
	$b umount "$TARGET" 2>/dev/null
	smb_refuse 'failed'
}

vault_open(){
	$b mkdir -p "$TARGET" || exit 1
	gocryptfs -q -nosyslog -fsname vault "$VAULT" "$TARGET" >"$TARGET.log" 2>&1
	result=$?
	if [ $result = 0 ]; then
		$b mkdir -p "${TARGET%/*}/.vault"
		printf '%s' "$VAULT" >"${TARGET%/*}/.vault/${TARGET##*/}"
		$b rm -f "$TARGET.log"
		exit 0
	fi
	[ $result = $WRONG_PASSWORD ] && echo 'Permission denied' >"$TARGET.log"
	$b rmdir "$TARGET"
	exit 1
}

vault_create(){
	umask 077
	IFS= read -r secret
	$b mkdir "$VAULT" || exit 1
	printf '%s\n' "$secret" | gocryptfs -q -init "$VAULT" >"$TARGET.log" 2>&1 || {
		$b rm -f "$VAULT/gocryptfs.conf" "$VAULT/gocryptfs.diriv"
		$b rmdir "$VAULT"
		exit 1
	}
	printf '%s\n' "$secret" | vault_open
	exit $?
}

disconnect(){
	smb_places
	why=$($b umount "$TARGET" 2>&1) || {
		case "$why" in *busy*) exit $BUSY ;; esac
		exit 1
	}
	smb_forget
	$b rm -f "${TARGET%/*}/.vault/${TARGET##*/}"
	exit 0
}

$b mkdir -p "${TARGET%/*}" || exit 1
case "$1" in
connect) if [ "$KIND" = smb ]; then smb_connect; else ssh_connect; fi ;;
disconnect) disconnect ;;
vault-open) vault_open ;;
vault-create) vault_create ;;
esac
exit 1
