#!/bin/bash
# Type-checks shared/TuffKit on its own, for iOS and macOS, against shared/HostContract.swift:
# fails if shared code uses AppKit / UIKit-only API or anything one app defines that isn't in the
# contract.
set -euo pipefail
cd "$(dirname "$0")"
files=()
while IFS= read -r -d '' f; do files+=("$f"); done < <(find TuffKit -name '*.swift' -print0 | sort -z)
status=0
check() {
    local name=$1 sdk=$2 target=$3
    if out=$(xcrun swiftc -typecheck -swift-version 5 -module-name Tuff -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" \
            -target "$target" "${files[@]}" HostContract.swift 2>&1); then
        echo "shared/TuffKit: $name OK (${#files[@]} files)"
    else
        echo "$out" | grep -E "error:" >&2 || echo "$out" >&2
        echo "shared/TuffKit: $name FAILED" >&2
        status=1
    fi
}
check iOS iphonesimulator arm64-apple-ios26.0-simulator
check macOS macosx arm64-apple-macos15.4
exit $status
