#!/bin/bash
# tests/run.sh [directory-containing-7zz-and-ziplark]
set -euo pipefail
if (( $# > 1 )); then
    echo "Usage: $0 [engine-directory]" >&2
    exit 2
fi
project=$(cd "$(dirname "$0")/.." && pwd -P)
bin=$(cd "${1:-$project/vendor/bin}" && pwd -P)
for name in 7zz ziplark; do
    [[ -x "$bin/$name" ]] || { echo "Missing executable: $bin/$name" >&2; exit 1; }
done

cd "$project"
work=$(mktemp -d "${TMPDIR:-/tmp}/unpack-tests.XXXXXXXX")
trap 'rm -r -- "$work"' EXIT
trap 'exit 1' INT TERM HUP

sources=()
for file in Sources/*.swift; do
    case "$file" in
        Sources/App.swift|Sources/UI.swift|Sources/GlassShell.swift|Sources/WindowBackground.swift) continue ;;
    esac
    sources+=("$file")
done
swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macosx14.0 "${sources[@]}" \
    tests/Smoke.swift tests/Options.swift tests/CrossVolumes.swift tests/BatchTests.swift \
    tests/IntegrityTests.swift tests/TimestampTests.swift tests/VolumeNameTests.swift tests/OutputTests.swift \
    tests/AutofillTests.swift tests/FilterTests.swift tests/StageTwoTests.swift -o "$work/smoke"

# Use the selected 7zz for fixture generation too. Read the expected payload
# independently with Python's ZIP reader, so a truncated extraction fails.
python3 -B - "$bin" "$work" <<'PY'
import io
from pathlib import Path
import random
import sys
import zipfile
sys.path.insert(0, "tests")
import fixtures

fixtures.SEVEN = Path(sys.argv[1]) / "7zz"
work = Path(sys.argv[2])
data = work / "data"
fixtures.create(data)
fixtures.run("ffmpeg", "-nostdin", "-v", "error", "-i", "普通.mp4", "-frames:v", "1",
             "-update", "1", "普通.png", cwd=data / "video")
parts = sorted((data / "splitzip").glob("包.zip.*"))
with zipfile.ZipFile(io.BytesIO(b"".join(p.read_bytes() for p in parts))) as archive:
    (work / "expected.bin").write_bytes(archive.read("payload.bin"))

# 288 KiB stored in 64 KiB volumes gives four full volumes and one partial one.
# A different payload per directory catches accidental mixing of same-named sets.
for number in range(1, 6):
    folder = work / "volumes" / str(number)
    folder.mkdir(parents=True)
    payload = random.Random(200 + number).randbytes(288 * 1024)
    (folder / "payload.bin").write_bytes(payload)
    fixtures.run(fixtures.SEVEN, "a", "-tzip", "-mx=0", "-v64k", "set.zip",
                 "payload.bin", cwd=folder)
    if number == 1:
        fixtures.run(fixtures.SEVEN, "a", "-t7z", "-mx=0", "-v64k", "set.7z",
                     "payload.bin", cwd=folder)
        fixtures.run("zip", "-q", "-0", "-s", "64k", "disks.zip", "payload.bin", cwd=folder)
PY
"$work/smoke" "$bin" "$work"
