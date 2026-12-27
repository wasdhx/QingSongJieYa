#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/jieya-navigation.XXXXXXXX")
trap 'rm -r "$tmp"' EXIT
trap 'exit 1' INT TERM HUP
# Import the real Workspace without running the application entry point.
swiftc -target arm64-apple-macosx14.0 -swift-version 5 -parse-as-library \
    -enable-testing -module-name Jieya -emit-library -emit-module \
    -emit-module-path "$tmp/Jieya.swiftmodule" Sources/*.swift -o "$tmp/libJieya.dylib"
swiftc -target arm64-apple-macosx14.0 -swift-version 5 -I "$tmp" -L "$tmp" -lJieya \
    tests/NavigationTests.swift -o "$tmp/check"
"$tmp/check" "$tmp"
