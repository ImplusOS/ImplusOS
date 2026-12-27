#!/bin/sh
# Takes the files that mbedTLS generates for a release from its archive.
# Usage: update.sh VERSION SHA256
set -eu
cd "$(dirname "$0")"
version=$1 want=$2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
name=mbedtls-$version
curl -fsSL -o "$work/$name.tar.bz2" \
	"https://github.com/Mbed-TLS/mbedtls/releases/download/$name/$name.tar.bz2"
got=$(shasum -a 256 "$work/$name.tar.bz2" 2>/dev/null || sha256sum "$work/$name.tar.bz2")
[ "${got%% *}" = "$want" ] || { echo "update.sh: hash mismatch: ${got%% *}" >&2; exit 1; }
tar xjf "$work/$name.tar.bz2" -C "$work"
for file in \
	library/mbedtls_config_check_before.h \
	library/mbedtls_config_check_final.h \
	library/mbedtls_config_check_user.h \
	tf-psa-crypto/core/tf_psa_crypto_config_check_before.h \
	tf-psa-crypto/core/tf_psa_crypto_config_check_final.h \
	tf-psa-crypto/core/tf_psa_crypto_config_check_user.h \
	tf-psa-crypto/core/psa_crypto_driver_wrappers.h \
	tf-psa-crypto/core/psa_crypto_driver_wrappers_no_static.c; do
	cp "$work/$name/$file" .
done
echo "$version" > VERSION
