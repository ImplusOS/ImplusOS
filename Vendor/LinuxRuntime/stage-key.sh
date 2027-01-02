#!/usr/bin/env bash
# Prints a key of everything that decides what the staging steps produce, and
# of what is in the stage now. The same key means there is nothing to stage.
set -euo pipefail
: "${CACHE_DIR:?}" "${STAGE_DIR:?}"
export LC_ALL=C

cd "$(dirname "$0")"

sha256_all(){
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi
}

list_files(){
	local -a show=(stat -f '%p %z %m %N')
	stat -c%s / >/dev/null 2>&1 && show=(stat -c '%f %s %Y %n')
	( cd "$1" && find . ! -type d ! -path ./.stage-key ! -name '*.part' -print0 |
		sort -z | xargs -0 "${show[@]}" )
}

[ -d "$CACHE_DIR" ] && [ -d "$STAGE_DIR" ] || { echo "nothing staged"; exit 0; }
{
	sha256_all Makefile *.sh *.py *.lock *.copyright closure.txt \
		../../BootManager/Source/Resource/Fonts/NotoSansJP-Regular.ttf \
		../../Userland/Application/com.ImplusOS.windowmanager/Resource/Fonts/NotoSansJP-Variable.ttf \
		2>/dev/null || true
	for tool in glib-compile-schemas update-mime-database mkfontdir localedef; do
		command -v "$tool" || echo "no $tool"
	done
	list_files "$CACHE_DIR"
	list_files "$STAGE_DIR"
} | sha256_all | cut -d' ' -f1
