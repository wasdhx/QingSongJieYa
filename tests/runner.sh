#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d "${TMPDIR:-/tmp}/jieya-runner-test.XXXXXXXX")
trap 'rm -r "$tmp"' EXIT
trap 'exit 1' INT TERM HUP
swiftc -target arm64-apple-macosx14.0 -swift-version 5 -parse-as-library -O \
    Sources/ArchiveScan.swift Sources/Volumes.swift Sources/VolumeMetadata.swift \
    Sources/UnmarkedVolumes.swift Sources/FilenamePassword.swift Sources/TaskProgress.swift Sources/Runner.swift tests/RunnerTests.swift -o "$tmp/test"
python3 -B - "$tmp" <<'END'
from pathlib import Path
import sys
sys.path.insert(0,"tests")
import fixtures
import zipfile
root = Path(sys.argv[1])
payload = bytes(16 * 1024 * 1024)
with zipfile.ZipFile(root/"pause.zip","x") as z:
    z.writestr("data.bin",payload)
(root/"pause.rar").write_bytes(fixtures.rar5_stored("data.bin",payload))
END
JIEYA_ENGINE_TESTS="${1:-$PWD/vendor/bin}" "$tmp/test"
