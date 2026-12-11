#!/bin/bash
set -euo pipefail
project="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cache="${TELEGRAM_NATIVE_MODULE_CACHE:-$scratch/module-cache}"
xcrun clang -target arm64-apple-macosx15.0 -c "$project/Platform/LegacyKeychain.c" -o "$scratch/LegacyKeychain.o"
xcrun swiftc -warnings-as-errors -swift-version 5 -module-cache-path "$cache" \
    -target arm64-apple-macosx15.0 \
    -import-objc-header "$project/Platform/LegacyKeychain.h" \
    "$project/Sources/TDTransport.swift" "$project/Sources/AccountStore.swift" \
    "$project/Sources/TelegramData.swift" "$project/Sources/Mentions.swift" "$project/Sources/ChatComposer.swift" "$project/Sources/TelegramSession.swift" \
    "$project/Sources/TelegramWorkspace.swift" "$project/Sources/TelegramAlertSound.swift" "$project/Sources/WorkWebUnread.swift" \
    "$project/Sources/WorkWebIdleRefresh.swift" "$project/Sources/WorkWebRecovery.swift" \
    "$project/Tests/NativeChecks.swift" "$scratch/LegacyKeychain.o" -o "$scratch/checks"
"$scratch/checks" "$@"
