#!/usr/bin/env bash
# stage-certs.sh — the system CA bundle, /etc/ssl/certs/ca-certificates.crt.
#
# Debian builds that file at install time (update-ca-certificates, from the
# package's /usr/share/ca-certificates/mozilla/*.crt); nothing runs a package's
# maintainer scripts here, so it is assembled the same way now: every
# certificate, in name order, concatenated as PEM.
#
# Who reads it: Wine's crypt32, which fills the Windows "Root" store from the
# first of /etc/ssl/certs/ca-certificates.crt, /etc/ssl/certs, ... it finds.
# Without it every certificate chain ends at an untrusted root, so any
# Windows program that validates TLS through CryptoAPI fails. Steam's
# bootstrapper rejected its CDN's certificate and reported itself offline.
# OpenSSL (OPENSSLDIR /usr/lib/ssl -> /etc/ssl) and GnuTLS (Debian's default
# trust file) look for the same path.
#
# Input (env): CACHE_DIR WORK_DIR STAGE_DIR CERTS_LOCK [LICENSE_DIR]
set -euo pipefail
: "${CACHE_DIR:?}" "${WORK_DIR:?}" "${STAGE_DIR:?}" "${CERTS_LOCK:?}"

log(){ printf '[certs] %s\n' "$*" >&2; }
die(){ printf '[certs] ERROR: %s\n' "$*" >&2; exit 1; }

W="$WORK_DIR/certs"; rm -rf "$W"; mkdir -p "$W"
while IFS=$'\t' read -r pkg ver url sha; do
	case "$pkg" in ''|\#*) continue ;; esac
	deb="$CACHE_DIR/${url##*/}"
	[ -s "$deb" ] || die "missing $deb for $pkg (make -C Vendor/LinuxRuntime certdata fetches it)"
	( cd "$W" && ar x "$deb" && { tar -xf data.tar.xz 2>/dev/null || tar --zstd -xf data.tar.zst; } ) ||
		die "cannot extract $deb"
	if [ -n "${LICENSE_DIR:-}" ] && [ -f "$W/usr/share/doc/$pkg/copyright" ]; then
		mkdir -p "$LICENSE_DIR"
		cp -f "$W/usr/share/doc/$pkg/copyright" "$LICENSE_DIR/$pkg.copyright"
	fi
done < "$CERTS_LOCK"

SRC="$W/usr/share/ca-certificates/mozilla"
[ -d "$SRC" ] || die "no usr/share/ca-certificates/mozilla in the package"
OUT="$STAGE_DIR/etc/ssl/certs/ca-certificates.crt"
mkdir -p "${OUT%/*}"
: > "$OUT.part"
n=0
for crt in $(cd "$SRC" && LC_ALL=C ls *.crt); do
	cat "$SRC/$crt" >> "$OUT.part"
	# update-ca-certificates guarantees each PEM block ends with a newline
	[ -n "$(tail -c1 "$SRC/$crt")" ] && printf '\n' >> "$OUT.part"
	n=$((n+1))
done
[ "$n" -gt 0 ] || die "no certificates"
mv "$OUT.part" "$OUT"
log "staged $n CA certificates as $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
