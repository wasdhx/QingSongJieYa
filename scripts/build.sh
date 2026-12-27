#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
umask 022

app="$(plutil -extract CFBundleName raw -o - scripts/Info.plist).app"
plutil -lint scripts/Info.plist
if [ -e "$app" ] || [ -L "$app" ]; then
    previous=$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
    if [ -L "$app" ] || [ "$previous" != "local.renyi.jieya" ]; then
        echo "已存在其他同名文件，保留原文件，停止构建。$PWD/$app" >&2
        exit 1
    fi
fi

sh scripts/fetch-engines.sh
(
    cd Interface
    if [ ! -x node_modules/.bin/tailwindcss ] || [ package-lock.json -nt node_modules/.package-lock.json ]; then
        npm ci --ignore-scripts --no-audit --no-fund --cache ../.build/npm
    fi
    node build.mjs
)
stage=$(mktemp -d .build.XXXXXXXX)
cleanup() {
    # Restore a previous build if the final move failed.
    if [ -d "$stage/previous.app" ] && [ ! -e "$app" ]; then
        mv "$stage/previous.app" "$app" || return 1
    fi
    rm -r "$stage"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

contents="$stage/$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Resources"
cp scripts/Info.plist "$contents/Info.plist"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 \
    Sources/*.swift -o "$contents/MacOS/Jieya"
swift scripts/icon.swift "$contents/Resources"
test -s "$contents/Resources/AppIcon.icns"
test -s "$contents/Resources/Icon.png"
install -m 644 Interface/photos/alps.jpg "$contents/Resources/alps.jpg"
install -m 644 Interface/dist/Glass.html "$contents/Resources/Glass.html"
mkdir "$contents/Resources/licenses"
install -m 644 Interface/dist/ThirdPartyNotices.txt "$contents/Resources/licenses/Interface.txt"
for notice in ENGINES.txt 7-Zip.txt LGPL-2.1.txt Ziplark.txt Ziplark-Third-Party.md; do
    if [ ! -s "vendor/licenses/$notice" ] || [ -L "vendor/licenses/$notice" ]; then
        echo "缺少有效许可文件：$notice" >&2
        exit 1
    fi
    install -m 644 "vendor/licenses/$notice" "$contents/Resources/licenses/$notice"
done
for name in 7zz ziplark; do
    helper="$contents/Helpers/$name"
    install -m 755 "vendor/bin/$name" "$helper"
    codesign --force --sign - --timestamp=none "$helper"
    codesign --verify --strict "$helper"
done
codesign --force --sign - --timestamp=none "$stage/$app"
codesign --verify --deep --strict --verbose=2 "$stage/$app"

if [ -d "$app" ]; then
    mv "$app" "$stage/previous.app"
fi
mv "$stage/$app" "$app"
echo "构建完成  $PWD/$app"
