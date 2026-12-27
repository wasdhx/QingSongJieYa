#!/bin/sh
# Rebuild only missing or damaged macOS arm64 dependencies in vendor/.
set -eu
cd "$(dirname "$0")/.."
mkdir -p vendor/bin vendor/licenses
cd vendor
stage=$(mktemp -d .fetch.XXXXXXXX)
trap 'rm -r "$stage"' EXIT
trap 'exit 1' INT TERM HUP

matches() {
    [ -f "$1" ] && [ ! -L "$1" ] &&
        [ "$(shasum -a 256 "$1" | awk '{print $1}')" = "$2" ]
}

verify() {
    matches "$1" "$2" || { echo "SHA-256 verification failed for $1" >&2; exit 1; }
}

download() {
    curl -q --fail --silent --show-error --location --proto '=https' \
        --retry 3 --connect-timeout 15 --max-time 180 -o "$1" "$2"
    verify "$1" "$3"
}

member() {
    # archive, member, destination, digest, mode
    tar -xOf "$1" "$2" > "$stage/payload"
    verify "$stage/payload" "$4"
    chmod "$5" "$stage/payload"
    mv -f "$stage/payload" "$3"
}

ziplark=b5fbf78e9659b07e23836c0f39ba594f608b835412357ceb7f8d8c542546c600
mit=2295874e04baae33c96f5abe9c77a46c933aa31bf653ad1837ac4d3b80fb1f09
third_party=fc8029fd24acbe5f8969a8504335bc9267f6ac701c4ead4519054dc994ab15fd
if ! matches bin/ziplark "$ziplark" || ! matches licenses/Ziplark.txt "$mit" ||
   ! matches licenses/Ziplark-Third-Party.md "$third_party"; then
    name=ziplark-v0.7.0-aarch64-apple-darwin
    download "$stage/ziplark.tar.gz" \
        "https://github.com/zhitongblog/ziplark/releases/download/v0.7.0/$name.tar.gz" \
        2ec5a844d15059d8513d2f97b03c9f5bb55ace5799c0eceac99a3322d23cc3da
    member "$stage/ziplark.tar.gz" "$name/ziplark" bin/ziplark "$ziplark" 755
    member "$stage/ziplark.tar.gz" "$name/LICENSE" licenses/Ziplark.txt "$mit" 644
    member "$stage/ziplark.tar.gz" "$name/THIRD_PARTY_LICENSES.md" licenses/Ziplark-Third-Party.md "$third_party" 644
fi

sevenzip=56cf8eb2fdc6f9c0ac5d7a3cd238505814ac8ed6b88a7c64a7e3256036252c60
sevenlicense=1790374e5352329cedb46ee3808930a88e9ca2f08b82b10fcf5cf605d2c301b1
if ! matches bin/7zz "$sevenzip" || ! matches licenses/7-Zip.txt "$sevenlicense"; then
    download "$stage/7z.tar.xz" \
        https://github.com/ip7z/7zip/releases/download/26.06/7z2606-mac.tar.xz \
        b6f17920b4240940461dac8ef4009891881ac44d2a5ead625ede2ec8472185dd
    member "$stage/7z.tar.xz" 7zz bin/7zz "$sevenzip" 755
    member "$stage/7z.tar.xz" License.txt licenses/7-Zip.txt "$sevenlicense" 644
fi

lgpl=dc626520dcd53a22f727af3ee42c770e56c97a64fe3adb063799d8ab032fe551
if ! matches licenses/LGPL-2.1.txt "$lgpl"; then
    download "$stage/lgpl.txt" \
        https://raw.githubusercontent.com/ip7z/7zip/26.06/DOC/copying.txt "$lgpl"
    chmod 644 "$stage/lgpl.txt"
    mv -f "$stage/lgpl.txt" licenses/LGPL-2.1.txt
fi
for engine in bin/ziplark bin/7zz; do
    [ -x "$engine" ] || chmod 755 "$engine"
done
echo "Verified Ziplark 0.7.0 and 7-Zip 26.06 (macOS arm64)."
