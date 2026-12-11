#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
destination="${1:-$project/build}"
runtime="${2:-$project/Runtime}"
private_api="${3:-}"
private_tone="${4:-}"
mkdir -p "$destination"
destination="$(cd "$destination" && pwd)"
if [[ ! -f "$runtime/libtdjson.dylib" ]]; then
    printf '%s\n' '缺少 TDLib。请先执行 ./prepare-runtime.sh，或把运行库目录作为第二个参数。' >&2
    exit 1
fi
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

app="$scratch/Telegram Native.app"
resources="$app/Contents/Resources"
frameworks="$app/Contents/Frameworks"
mkdir -p "$app/Contents/MacOS" "$resources/Licenses" "$frameworks"
cp "$project/Resources/Info.plist" "$app/Contents/Info.plist"
cp "$runtime"/*.dylib "$frameworks/"
cp "$runtime"/*LICENSE.txt "$resources/Licenses/"
if [[ -n "$private_api" ]]; then
    install -m 600 "$private_api" "$resources/TelegramAPI.json"
fi
if [[ -n "$private_tone" ]]; then
    install -m 644 "$private_tone" "$resources/NotificationTone.mp3"
fi
for library in "$frameworks"/*.dylib; do codesign --force --sign - "$library"; done

cache="${TELEGRAM_NATIVE_MODULE_CACHE:-$scratch/module-cache}"
xcrun clang -target arm64-apple-macosx15.0 -c "$project/Platform/LegacyKeychain.c" -o "$scratch/LegacyKeychain.o"
xcrun swiftc -O -warnings-as-errors -swift-version 5 -module-cache-path "$cache" \
    -target arm64-apple-macosx15.0 -module-name TelegramNative \
    -import-objc-header "$project/Platform/LegacyKeychain.h" \
    "$project"/Sources/*.swift "$scratch/LegacyKeychain.o" -o "$app/Contents/MacOS/TelegramNative"
xcrun swift -module-cache-path "$cache" "$project/Resources/DrawIcon.swift" "$resources/AppIcon.icns"

codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
ditto "$app" "$destination/Telegram Native.app"
