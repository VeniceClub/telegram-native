#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
destination="${1:-$project/Runtime}"
mkdir -p "$destination"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

td_hash='3547c483a74c9832df62765a8c4c7cbfdbb2659f8376cf276fb572bbd7db7dd3'
ssl_hash='5113ce59c9aa7434c1bc3fd30e0c6d8d37454e345d1dba5fbe2d0492a88fc8b9'
for name in tdlib openssl; do
    if [[ "$name" == tdlib ]]; then package='tdlib'; hash="$td_hash"
    else package='openssl/4'; hash="$ssl_hash"
    fi
    curl --fail --silent --show-error --location --retry 2 -H 'Authorization: Bearer QQ==' \
         "https://ghcr.io/v2/homebrew/core/$package/blobs/sha256:$hash" -o "$scratch/$name.tar.gz"
    (cd "$scratch" && printf '%s  %s.tar.gz\n' "$hash" "$name" | shasum -a 256 -c)
    tar -xzf "$scratch/$name.tar.gz" -C "$scratch"
done

cp "$scratch/tdlib/1.8.71/lib/libtdjson.1.8.71.dylib" "$destination/libtdjson.dylib"
cp "$scratch/openssl@4/4.1.1/lib/libssl.4.dylib" "$scratch/openssl@4/4.1.1/lib/libcrypto.4.dylib" "$destination/"
cp "$scratch/openssl@4/4.1.1/LICENSE.txt" "$destination/OpenSSL-LICENSE.txt"
curl --fail --silent --show-error --location --retry 2 \
    https://raw.githubusercontent.com/tdlib/td/v1.8.71/LICENSE_1_0.txt -o "$destination/TDLib-LICENSE.txt"
chmod u+w "$destination"/*.dylib

install_name_tool -id @loader_path/libtdjson.dylib \
    -change '@@HOMEBREW_PREFIX@@/opt/openssl@4/lib/libssl.4.dylib' @loader_path/libssl.4.dylib \
    -change '@@HOMEBREW_PREFIX@@/opt/openssl@4/lib/libcrypto.4.dylib' @loader_path/libcrypto.4.dylib \
    "$destination/libtdjson.dylib"
install_name_tool -id @loader_path/libssl.4.dylib \
    -change '@@HOMEBREW_CELLAR@@/openssl@4/4.1.1/lib/libcrypto.4.dylib' @loader_path/libcrypto.4.dylib \
    "$destination/libssl.4.dylib"
install_name_tool -id @loader_path/libcrypto.4.dylib "$destination/libcrypto.4.dylib"
for library in "$destination"/*.dylib; do codesign --force --sign - "$library"; done
