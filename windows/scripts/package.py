# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["pefile==2024.8.26", "ziglang==0.14.1"]
# ///
"""Build the Windows x64 portable ZIP without running downloaded Windows code.

uv run --python 3.12 scripts/package.py --sevenzip /path/to/7zz
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

import pefile

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / ".cache"
DIST = ROOT / "dist"
NAME = "QingSongJieYa-1.0-Win11-x64"
LAUNCHER = ROOT / "launcher"
DOWNLOADS = {
    "cpython": (
        "https://www.python.org/ftp/python/3.12.10/python-3.12.10-embed-amd64.zip",
        "4acbed6dd1c744b0376e3b1cf57ce906f9dc9e95e68824584c8099a63025a3c3",
    ),
    "qt": (
        (
            "https://files.pythonhosted.org/packages/8e/0f/5d8c6da7586e57ee032643e0c0e62335ef1a1add1a980160ddd1654f1d8d/"
            "PySide6_Essentials-6.8.3-cp39-abi3-win_amd64.whl"
        ),
        "3c0fae5550aff69f2166f46476c36e0ef56ce73d84829eac4559770b0c034b07",
    ),
    "shiboken": (
        (
            "https://files.pythonhosted.org/packages/aa/29/e77f3fba5337f2d98f977eece0fd24cda6cf7d83be2699514d2ca1d34f6c/"
            "shiboken6-6.8.3-cp39-abi3-win_amd64.whl"
        ),
        "bca3a94513ce9242f7d4bbdca902072a1631888e0aa3a8711a52cc5dbe93588f",
    ),
    "7zip": (
        "https://github.com/ip7z/7zip/releases/download/26.06/7z2606-x64.exe",
        "9b697f65ecc2d9b0152f5ee96d72dde522a7827690349d9307935dacf40f42ec",
    ),
    "lgpl": (
        "https://raw.githubusercontent.com/qt/qtbase/v6.8.3/LICENSES/LGPL-3.0-only.txt",
        "da7eabb7bafdf7d3ae5e9f223aa5bdc1eece45ac569dc21b3b037520b4464768",
    ),
    "gpl": (
        "https://raw.githubusercontent.com/qt/qtbase/v6.8.3/LICENSES/GPL-3.0-only.txt",
        "8ceb4b9ee5adedde47b31e975c1d90c73ad27b6b165a1dcd80c7c545eb65b903",
    ),
    "lgpl21": (
        "https://raw.githubusercontent.com/ip7z/7zip/26.06/DOC/copying.txt",
        "dc626520dcd53a22f727af3ee42c770e56c97a64fe3adb063799d8ab032fe551",
    ),
}


def sha(path: Path) -> str:
    with path.open("rb") as fp:
        return hashlib.file_digest(fp, "sha256").hexdigest()


def download(key: str) -> Path:
    url, digest = DOWNLOADS[key]
    target = CACHE / "downloads" / url.rsplit("/", 1)[1]
    if target.is_file() and not target.is_symlink() and sha(target) == digest:
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as work:
        temp = Path(work) / target.name
        print("Downloading", target.name, flush=True)
        subprocess.run(
            ["curl", "-qfsSL", "--proto", "=https", "--retry", "3", "--max-time", "600", "-o", temp, url],
            check=True,
        )
        if sha(temp) != digest:
            raise ValueError(f"SHA-256 mismatch: {url}")
        temp.replace(target)
    return target


def runtime(dest: Path, sevenzip: str) -> None:
    dest.mkdir()
    with ZipFile(download("cpython")) as wheel:
        wheel.extractall(dest)
    # Keep python312._pth intact. Only the embedded stdlib and this runtime are on sys.path.
    with ZipFile(download("shiboken")) as wheel:
        for name in (
            "__init__.py",
            "_config.py",
            "_git_shiboken_module_version.py",
            "Shiboken.pyd",
            "shiboken6.abi3.dll",
        ):
            wheel.extract("shiboken6/" + name, dest)
        wheel.extract("shiboken6-6.8.3.dist-info/METADATA", dest)
    with ZipFile(download("qt")) as wheel:
        for name in (
            "__init__.py",
            "_config.py",
            "_git_pyside_version.py",
            "pyside6.abi3.dll",
            "QtCore.pyd",
            "QtGui.pyd",
            "QtWidgets.pyd",
            "Qt6Core.dll",
            "Qt6Gui.dll",
            "Qt6Widgets.dll",
            "plugins/platforms/qwindows.dll",
            "plugins/platforms/qoffscreen.dll",
            "plugins/styles/qmodernwindowsstyle.dll",
            "plugins/imageformats/qico.dll",
            "plugins/imageformats/qjpeg.dll",
            "plugins/imageformats/qgif.dll",
            "translations/qtbase_zh_CN.qm",
        ):
            wheel.extract("PySide6/" + name, dest)
        wheel.extract("PySide6_Essentials-6.8.3.dist-info/METADATA", dest)
        # Use the executable directory for libraries imported by both Qt and shiboken.
        for name in ("msvcp140.dll", "msvcp140_1.dll", "msvcp140_2.dll"):
            (dest / name).write_bytes(wheel.read("PySide6/" + name))
    (dest / "qt.conf").write_text(
        "[Paths]\nPrefix = PySide6\nPlugins = plugins\nTranslations = translations\n", encoding="ascii"
    )
    shutil.copyfile(LAUNCHER / "app.ico", dest / "app.ico")
    licenses = dest / "licenses"
    licenses.mkdir()
    for key in ("lgpl", "gpl", "lgpl21"):
        item = download(key)
        shutil.copyfile(item, licenses / ("LGPL-2.1.txt" if key == "lgpl21" else item.name))
    shutil.copyfile(ROOT / "THIRD_PARTY.md", licenses / "THIRD_PARTY.md")
    engine = dest / "7zip"
    subprocess.run(
        [sevenzip, "x", "-y", "-o" + str(engine), str(download("7zip")), "7z.exe", "7z.dll", "License.txt"],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    for name, expected in (
        ("7z.exe", "dc0493429fe28136fcb177a0e77c9875cbb3b0bff5f2f8eeba4df302e98cef76"),
        ("7z.dll", "500db9eb17f3c21b729ba41dd02ecfe1823da05028c7e4ba129084cc74cc364e"),
        ("License.txt", "519ac0a4bded9c18ea02e0afb71f663d8c47373bd9facd3ac96a79f51d77765d"),
    ):
        if sha(engine / name) != expected:
            raise ValueError(f"7-Zip content mismatch: {name}")


def launcher(work: Path, dest: Path) -> None:
    env = dict(
        os.environ,
        ZIG_GLOBAL_CACHE_DIR=str(CACHE / "zig-global"),
        ZIG_LOCAL_CACHE_DIR=str(CACHE / "zig-local"),
    )
    zig = [sys.executable, "-m", "ziglang"]
    res = os.path.relpath(work / "app.res", LAUNCHER)
    exe = os.path.relpath(work / "launcher.exe", LAUNCHER)
    subprocess.run([*zig, "rc", "app.rc", res], check=True, cwd=LAUNCHER, env=env)
    subprocess.run(
        [
            *zig,
            "cc",
            "-target",
            "x86_64-windows-gnu",
            "-municode",
            "-Wl,--subsystem,windows",
            "-Oz",
            "-s",
            "main.c",
            res,
            "-luser32",
            "-lshell32",
            "-o",
            exe,
        ],
        check=True,
        cwd=LAUNCHER,
        env=env,
    )
    (work / "launcher.exe").replace(dest / "轻松解压.exe")


def application(dest: Path) -> None:
    target = dest / "runtime" / "jieya"
    target.mkdir()
    for item in sorted((ROOT / "jieya").glob("*.py")):
        if item.is_symlink() or item.name.startswith((".", "test_")):
            raise ValueError(f"Unexpected source: {item}")
        data = item.read_bytes()
        compile(data, item.name, "exec")
        (target / item.name).write_bytes(data)
    for name in ("__init__.py", "__main__.py", "engine.py", "scan.py", "workflow.py"):
        if not (target / name).is_file():
            raise FileNotFoundError(name)
    manual = "使用说明.txt"
    (dest / manual).write_text(
        (ROOT / manual).read_text(encoding="utf-8-sig"), encoding="utf-8-sig", newline="\r\n"
    )


def check_windows_files(dest: Path) -> None:
    files = [p for p in dest.rglob("*") if p.suffix.lower() in (".exe", ".dll", ".pyd")]
    system = {
        "advapi32",
        "authz",
        "bcrypt",
        "cabinet",
        "comdlg32",
        "crypt32",
        "d3d11",
        "d3d12",
        "d3d9",
        "dwmapi",
        "dwrite",
        "dxgi",
        "gdi32",
        "imm32",
        "iphlpapi",
        "kernel32",
        "mpr",
        "msi",
        "msvcrt",
        "netapi32",
        "ole32",
        "oleaut32",
        "propsys",
        "rpcrt4",
        "setupapi",
        "shell32",
        "shlwapi",
        "uiautomationcore",
        "user32",
        "userenv",
        "uxtheme",
        "version",
        "winmm",
        "ws2_32",
        "wtsapi32",
    }
    available = {name + ".dll" for name in system} | {p.name.lower() for p in files}
    for file in files:
        with pefile.PE(str(file), fast_load=True) as image:
            if image.FILE_HEADER.Machine != 0x8664:
                raise ValueError(f"Non-x64 executable: {file}")
            image.parse_data_directories(
                directories=[
                    pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_IMPORT"],
                    pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT"],
                ]
            )
            for entry in (
                *getattr(image, "DIRECTORY_ENTRY_IMPORT", ()),
                *getattr(image, "DIRECTORY_ENTRY_DELAY_IMPORT", ()),
            ):
                name = entry.dll.decode("ascii").lower()
                if not name.startswith("api-ms-win-") and name not in available:
                    raise ValueError(f"Unresolved import {name} in {file.name}")
            if file.name == "轻松解压.exe":
                if image.OPTIONAL_HEADER.Subsystem != 2:
                    raise ValueError("The launcher is not a Windows GUI executable")
                image.parse_data_directories(
                    directories=[pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_RESOURCE"]]
                )
                ids = {x.id for x in image.DIRECTORY_ENTRY_RESOURCE.entries}
                if not {3, 14, 16, 24} <= ids:
                    raise ValueError("Missing icon, version or manifest")
    print(f"{len(files)} x64 PE files checked")


def package(dest: Path) -> None:
    # Use fixed timestamps and explicitly enumerate files to avoid Finder metadata.
    zip_path = dest.with_name(dest.name + ".zip")
    with ZipFile(zip_path, "w") as archive:
        for source in sorted(dest.rglob("*")):
            if not source.is_file() or source.name.startswith("."):
                continue
            name = source.relative_to(dest.parent).as_posix()
            entry = ZipInfo(name, (2026, 1, 1, 0, 0, 0))
            entry.create_system = 0
            entry.external_attr = 0x20
            archive.writestr(entry, source.read_bytes(), compress_type=ZIP_DEFLATED, compresslevel=6)
    with ZipFile(zip_path) as archive:
        bad = archive.testzip()
        if bad:
            raise ValueError(f"ZIP verification failed in {bad}")
        for name in archive.namelist():
            if archive.read(name) != (dest.parent / name).read_bytes():
                raise ValueError(f"Content mismatch in {name}")
        print(f"{len(archive.namelist())} ZIP entries verified")
    digest = sha(zip_path)
    checksum = zip_path.with_suffix(".zip.sha256")
    checksum.write_text(f"{digest}  {zip_path.name}\n", encoding="ascii")
    DIST.mkdir(exist_ok=True)
    zip_path.replace(DIST / zip_path.name)
    checksum.replace(DIST / checksum.name)
    print(DIST / zip_path.name)
    print("SHA-256", digest)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--sevenzip",
        default=os.environ.get("SEVENZIP") or shutil.which("7zz") or shutil.which("7z"),
        help="7zz / 7z executable on this build machine",
    )
    args = parser.parse_args()
    if not args.sevenzip:
        parser.error("Provide --sevenzip /path/to/7zz")
    CACHE.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as work:
        dest = Path(work) / NAME
        dest.mkdir()
        runtime(dest / "runtime", args.sevenzip)
        launcher(Path(work), dest)
        application(dest)
        check_windows_files(dest)
        package(dest)


if __name__ == "__main__":
    main()
