#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/jieya-source-test.XXXXXXXX")
trap 'rm -r "$tmp"' EXIT
trap 'exit 1' INT TERM HUP
swiftc -target arm64-apple-macosx14.0 -swift-version 5 -parse-as-library -O \
    Sources/SourceTrash.swift tests/SourceTrashTests.swift -o "$tmp/test"
"$tmp/test"
