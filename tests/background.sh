#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/jieya-background.XXXXXXXX")
trap 'rm -r "$tmp"' EXIT
trap 'exit 1' INT TERM HUP
swiftc -target arm64-apple-macosx14.0 -swift-version 5 -parse-as-library \
    Sources/WindowBackground.swift tests/BackgroundTests.swift -o "$tmp/check"
"$tmp/check" "$tmp" "$PWD/Interface/photos/alps.jpg"
