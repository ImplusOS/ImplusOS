#!/bin/busybox sh
b=/bin/busybox
home=${HOME:-/tmp}
say(){ echo "sandbox: $*" >&2; exit 2; }

usage(){
	$b cat >&2 <<'T'
usage: sandbox [options] program [arguments]
Runs a program that sees the system read-only and none of your files.
  --network      let it use the network
  --window       let it open windows
  --see DIR      show it this folder, read-only
  --share DIR    let it change this folder
  --keep NAME    keep its files in ~/.sandbox/NAME
T
	exit 2
}

list=$($b mktemp /tmp/sandbox.XXXXXX) || say "cannot write to /tmp"
exec 8>"$list" 9<"$list"
$b rm -f "$list"
give(){ for word; do printf '%s\0' "$word" >&8; done; }

give --die-with-parent --new-session --cap-drop ALL
give --unshare-user --unshare-ipc --unshare-pid --unshare-uts --hostname sandbox
give --ro-bind / / --dev /dev --proc /proc
for d in /tmp /run /home /mnt /root; do [ ! -d "$d" ] || give --tmpfs "$d"; done

network=; window=; keep=
while [ $# -gt 0 ]; do
	case "$1" in
	--network) network=1; shift; continue ;;
	--window) window=1; shift; continue ;;
	--see|--share|--keep) [ $# -gt 1 ] || usage ;;
	--) shift; break ;;
	-*) usage ;;
	*) break ;;
	esac
	case "$1" in
	--keep)
		case "$2" in ''|.*|*/*) say "bad name: $2" ;; esac
		keep=$home/.sandbox/$2 ;;
	*)
		folder=$($b realpath "$2" 2>/dev/null) && [ -d "$folder" ] || say "no such folder: $2"
		how=--bind; [ "$1" = --share ] || how=--ro-bind
		later="$later$how
$folder
" ;;
	esac
	shift 2
done
[ $# -gt 0 ] || usage

if [ -n "$keep" ]; then
	$b mkdir -p "$keep" || say "cannot make $keep"
	give --bind "$keep" "$home"
else
	give --dir "$home"
fi
while read -r how && read -r folder; do
	give "$how" "$folder" "$folder"
done <<T
${later%?}
T

if [ -n "$network" ]; then
	[ ! -e /run/resolv.conf ] || give --ro-bind /run/resolv.conf /run/resolv.conf
else
	give --unshare-net
fi
if [ -n "$window" ]; then
	found=
	for socket in /tmp/wayland-0 /tmp/.X11-unix; do
		[ -e "$socket" ] || continue
		give --bind "$socket" "$socket"
		found=1
	done
	[ -n "$found" ] || say "no display"
	[ ! -e /dev/dri ] || give --dev-bind /dev/dri /dev/dri
fi
give --chdir "$home"
exec 8>&-
exec /usr/bin/bwrap --args 9 -- "$@"
