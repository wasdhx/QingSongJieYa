#!/bin/sh
# Package the exact build that passed the tests. Never rebuild during packaging.
set -eu
cd "$(dirname "$0")/.."
umask 022

name=$(plutil -extract CFBundleName raw -o - scripts/Info.plist)
app="$name.app"
if [ -L "$app" ] || ! cmp -s scripts/Info.plist "$app/Contents/Info.plist"; then
    echo "未找到当前版本的${app}。请先运行 ./scripts/build.sh 并复测。" >&2
    exit 1
fi
version=$(plutil -extract CFBundleShortVersionString raw -o - scripts/Info.plist)
case "$version" in ''|*[!0-9.]*) echo "版本号无效。" >&2; exit 1 ;; esac
build=$(plutil -extract CFBundleVersion raw -o - scripts/Info.plist)
case "$build" in ''|*[!0-9]*) echo "构建号无效。" >&2; exit 1 ;; esac
# Development builds may share the release version. Keep its installer intact.
image="$name-$version-build$build-arm64.dmg"
codesign --verify --deep --strict "$app"
for exe in MacOS/Jieya Helpers/7zz Helpers/ziplark; do
    test -x "$app/Contents/$exe"
    lipo "$app/Contents/$exe" -verify_arch arm64
done
if [ -n "$(find "$app" \( -type l -o -iname 'passwords.*' -o -name '.DS_Store' \) -print)" ]; then
    echo "应用内有额外的链接或本机文件，请重新构建。" >&2
    exit 1
fi
if [ -L dist ] || [ -d "dist/$image" ] || [ -d "dist/$image.sha256" ]; then
    echo "请检查 dist 目录及同名文件。" >&2
    exit 1
fi
mkdir -p dist
stage=$(mktemp -d "$PWD/dist/.package.XXXXXXXX")
mountpoint="$stage/check"
cleanup() {
    # A signal or a failed check can leave the read-only image mounted.
    if [ -d "$mountpoint" ] && [ "$(stat -f %d "$mountpoint")" != "$(stat -f %d "$stage")" ]; then
        diskutil eject "$mountpoint" || exit 1
    fi
    rm -r "$stage"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

mkdir "$stage/root"
ditto --norsrc --noextattr --noacl "$app" "$stage/root/$app"
ln -s /Applications "$stage/root/Applications"
if diskutil image create from --help >/dev/null 2>&1; then
    diskutil image create from --format UDZO --volumeName "$name $version" "$stage/root" "$stage/$image"
    diskutil image attach --readOnly --nobrowse --mountPoint "$mountpoint" "$stage/$image"
else
    # Earlier macOS versions ship hdiutil without the diskutil image commands.
    hdiutil create -format UDZO -fs HFS+ -volname "$name $version" -srcfolder "$stage/root" "$stage/$image"
    hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mountpoint" "$stage/$image"
fi
test "$(readlink "$mountpoint/Applications")" = /Applications
codesign --verify --deep --strict "$mountpoint/$app"
diff -rq "$app" "$mountpoint/$app"
diskutil eject "$mountpoint"
hdiutil verify -quiet "$stage/$image"
(
    cd "$stage"
    shasum -a 256 "$image" > "$image.sha256"
    shasum -a 256 -c "$image.sha256"
)
mv -f "$stage/$image" "$stage/$image.sha256" dist/
echo "打包完成（本地临时签名，未公证）  $PWD/dist/$image"
