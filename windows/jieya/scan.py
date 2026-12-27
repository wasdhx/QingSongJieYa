"""Read-only discovery and private staging of archive inputs."""

from __future__ import annotations

import os
import re
import shutil
import stat
import unicodedata
from collections import defaultdict
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from itertools import permutations
from pathlib import Path

from .volumes import (
    CHUNK,
    find_embedded,
    kind_of,
    rar_index,
    seven_size,
    standalone,
    zip_end,
)

KNOWN = {"zip", "zipx", "7z", "rar", "tar", "gz", "bz2", "xz", "zst", "tgz", "txz", "tbz", "tbz2", "tzst"}
CONTAINERS = {
    "xlsx",
    "pptx",
    "docx",
    "docm",
    "xlsm",
    "pptm",
    "odt",
    "ods",
    "odp",
    "epub",
    "apk",
    "jar",
    "ipa",
    "pages",
    "numbers",
    "key",
    "app",
    "dmg",
    "pkg",
    "cbz",
    "cbr",
    "xpi",
    "vsix",
    "usdz",
    "war",
    "whl",
    "msix",
    "appx",
}
CARRIERS = {
    "mp4",
    "m4v",
    "mov",
    "mkv",
    "avi",
    "wmv",
    "webm",
    "mp3",
    "jpg",
    "jpeg",
    "png",
    "gif",
    "webp",
    "pdf",
    "bin",
    "dat",
    "exe",
    "ts",
    "flv",
}
TITLE = re.compile(
    r"(?:[0-9]+|(?:s|e|ep)[0-9]+(?:e[0-9]+)?|第?[0-9零一二三四五六七八九十]+[季集部期话話])", re.IGNORECASE
)
CHECK = Callable[[], None]
Stamp = tuple[int, int, int, int]


def _key(name: str) -> str:
    return unicodedata.normalize("NFC", name).casefold()


def _ext(path: Path) -> str:
    return path.suffix[1:].lower()


def _stem(path: Path) -> str:
    """Work on a single component; keep episode numbers, spaces and inner dots."""
    ext = _ext(path)
    if not ext or TITLE.fullmatch(ext):
        return path.name
    base = Path(path.name)
    if ext not in KNOWN:
        base = base.with_suffix("")
        if _ext(base) not in KNOWN:
            return base.name
    if _ext(base) in ("gz", "bz2", "xz", "zst") and base.stem.lower().endswith(".tar"):
        return base.stem[:-4]
    return base.stem


def _attributes(path: Path) -> os.stat_result:
    info = path.lstat()
    if getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT or not (
        stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)
    ):
        raise OSError(f"已跳过链接或特殊文件 {path.name}")
    return info


def _stamp(info: os.stat_result) -> Stamp:
    if not stat.S_ISREG(info.st_mode):
        raise OSError("原件已不是普通文件，请重新扫描")
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns


@dataclass(frozen=True)
class Archive:
    source: Path
    parts: tuple[Path, ...]
    stem: str
    kind: str
    offset: int = 0
    length: int | None = None
    error: str = ""
    snapshots: tuple[Stamp, ...] = field(default=(), repr=False)
    style: str = ""  # num (.001), z (.zip/.z01), r (.rar/.r00), part (.part01.rar)
    uncertain: tuple[int, ...] = ()

    @property
    def size(self) -> int:
        if self.snapshots:
            return sum(s[2] for s in self.snapshots)
        return 0 if self.error else sum(_attributes(p).st_size for p in self.parts)

    @property
    def parent(self) -> Path:
        try:
            return Path(os.path.commonpath([p.parent for p in self.parts]))
        except ValueError:  # Matching volumes on different drives.
            return self.source.parent

    def validate(self) -> None:
        if self.error:
            raise OSError(self.error)
        for index, path in enumerate(self.parts):
            current = _stamp(_attributes(path))
            if self.snapshots and current != self.snapshots[index]:
                raise OSError(f"原件已变动，请重新扫描 {path.name}")


@dataclass(frozen=True)
class _Piece:
    path: Path
    stem: str
    style: str
    number: int  # -1 for the .rar or .zip main file
    width: int
    noisy: bool = False


# Match the last archive marker, e.g. the "Part02" in Show.Part02.7z.001 is a title.
_NUMERIC = re.compile(
    r"(.+)\.(?:删掉我?|删除|去掉|移除)?(7z|zip|rar)([^0-9]{0,24})([0-9]{2,5})(?![0-9])(.*)", re.IGNORECASE
)
_PART = re.compile(r"(.+)\.part([0-9]{1,5})(?![0-9])(?:\.rar)?(.*)", re.IGNORECASE)
_LETTER = re.compile(r"(.+)\.([zr])([0-9]{2,4})(?![0-9])(.*)", re.IGNORECASE)
_MAIN = re.compile(r"(.+)\.(zip|rar)(?:[^0-9].*)?", re.IGNORECASE)
_BARE = re.compile(r"(.+)\.([0-9]{3,5})(?![0-9])(.*)")


def _parse(path: Path) -> _Piece | None:
    name = path.name
    numeric, part = _NUMERIC.fullmatch(name), _PART.fullmatch(name)
    if numeric and (not part or len(numeric[1]) > len(part[1])):
        base, label, gap, index, suffix = numeric.groups()
        return _Piece(path, base, label.lower(), int(index), len(index), bool(suffix or gap not in ("", ".")))
    if part:
        return _Piece(path, part[1], "part", int(part[2]), len(part[2]), bool(part[3]))
    if mark := _LETTER.fullmatch(name):
        return _Piece(path, mark[1], mark[2].lower(), int(mark[3]), len(mark[3]), bool(mark[4]))
    if main := _MAIN.fullmatch(name):
        return _Piece(path, main[1], main[2][0].lower(), -1, 2)
    if _ext(path) not in KNOWN and (bare := _BARE.fullmatch(name)):
        return _Piece(path, bare[1], "num", int(bare[2]), len(bare[2]), bool(bare[3]))
    return None


def _assemble(group: list[_Piece], headers: dict[Path, bytes], explicit: dict[Path, int]) -> Archive | None:
    pieces = sorted(group, key=lambda p: p.number)
    numbered = [p for p in pieces if p.number >= 0]
    if not numbered:
        return None
    first = pieces[0]
    paths = tuple(p.path for p in pieces)
    style = first.style
    kind = kind_of(headers[paths[0]]) or {"z": "zip", "r": "rar", "part": "rar"}.get(style, style)
    if style == "num" or all(p.noisy for p in pieces):
        if not kind_of(headers[paths[0]]):
            if all(p.noisy for p in pieces) or not any(p in explicit for p in paths):
                return None
        elif style == "num" and first.number > 1:
            return None
        if len(pieces) == 1 and first.noisy and first.number != 1:
            return None
    if style == "part" and kind != "rar":
        return None
    if style == "rar" and len(paths) > 1 and all(kind_of(headers[p]) == "rar" for p in paths):
        style = "part"

    issue = ""
    if len({p.number for p in pieces}) != len(pieces):
        issue = "同名分卷的卷号重复，请分开选择各套文件夹"
    elif style in ("z", "r") and first.number != -1:
        issue = "缺少主文件 " + first.stem + (".zip" if style == "z" else ".rar")
    else:
        for expected, piece in enumerate(numbered, 0 if style == "r" else 1):
            if expected != piece.number:
                n = str(expected).zfill(piece.width)
                label = {"part": f".part{n}.rar", "z": ".z" + n, "r": ".r" + n, "num": "." + n}.get(
                    style, f".{style}.{n}"
                )
                issue = "缺少分卷 " + first.stem + label
                break
    if not issue and style in ("7z", "zip", "rar", "num") and kind not in ("7z", "zip", "rar"):
        issue = "未识别首卷的格式，请检查分卷文件"
    return Archive(
        first.path,
        paths,
        first.stem,
        kind,
        error=issue,
        style=style if style in ("z", "r", "part") else "num",
    )


def _unordered(
    paths: list[Path], headers: dict[Path, bytes], stamps: dict[Path, Stamp], check: CHECK
) -> Archive | None:
    """Infer a set only from archive metadata, never from a shared name alone."""
    if not 2 <= len(paths) <= 1000 or len({p.parent for p in paths}) != len(paths):
        return None
    marked = [p for p in paths if kind_of(headers[p])]
    if not marked:
        return None
    head = marked[0]
    kind = kind_of(headers[head])
    if kind == "rar" and len(marked) == len(paths):
        numbered = []
        for path in paths:
            check()
            index = rar_index(path)
            if index is None:
                return None
            numbered.append((index, path))
        numbered.sort()
        parts = tuple(path for _, path in numbered)
        ok = all(n == expected for expected, (n, _) in enumerate(numbered, 1))
        return Archive(
            parts[0],
            parts,
            _stem(parts[0]),
            kind,
            style="part",
            error="" if ok else "RAR 内部卷号重复或不连续",
        )
    if len(marked) != 1 or kind not in ("zip", "7z"):
        return None

    total = sum(stamps[p][2] for p in paths)
    different = [p for p in paths if stamps[p][2] != stamps[head][2]]
    if len(different) > 1 or stamps[head][2] < 32 or any(not stamps[p][2] for p in paths):
        return None
    tail = different[0] if different else None
    disks = False
    if kind == "7z":
        if seven_size(headers[head]) != total:
            return None
    else:
        ends = []
        for path in paths:
            check()
            if path != head:
                with path.open("rb") as f:
                    if end := zip_end(f, stamps[path][2]):
                        ends.append((path, end))
        if len(ends) != 1 or (tail and ends[0][0] != tail):
            return None
        tail, end = ends[0]
        disks = end.disk == len(paths) - 1
        if not disks and (end.disk or end.size != total):
            return None

    def folder_number(p: Path) -> int:
        fields = re.findall("[0-9]+", p.parent.name)
        return int(fields[0]) if len(fields) == 1 else -1

    ordered = sorted(paths, key=folder_number)
    uncertain = ()
    issue = ""
    if (
        ordered[0] != head
        or (tail and ordered[-1] != tail)
        or any(folder_number(p) != i for i, p in enumerate(ordered, 1))
    ):
        middle = sorted(p for p in paths if p not in (head, tail))
        ordered = [head, *middle] + ([tail] if tail else [])
        if len(middle) > 1:
            if len(middle) > 4 or total > 256 * 1024 * 1024:
                issue = "卷序不明确，请按原顺序给文件夹编号 01、02、03…"
            else:
                start = 2 if disks else 1
                uncertain = tuple(range(start, start + len(middle)))
    if disks:
        ordered.insert(0, ordered.pop())  # .zip is the entry point, followed by .z01 etc.
    return Archive(
        ordered[0],
        tuple(ordered),
        _stem(head),
        kind,
        style="z" if disks else "num",
        error=issue,
        uncertain=uncertain,
    )


def _failed(path: Path, error: str) -> Archive:
    return Archive(path, (path,), path.name, "", error=error)


def _collect(inputs: list[Path], recursive: bool, check: CHECK):
    selected: dict[Path, Stamp] = {}
    explicit: dict[Path, int] = {}
    errors = []
    visited = set()
    pending = [(Path(os.path.abspath(p)), True) for p in reversed(inputs)]
    while pending:
        check()
        path, direct = pending.pop()
        try:
            info = _attributes(path)
            if stat.S_ISDIR(info.st_mode):
                if path in visited or not (direct or recursive):
                    continue
                if not direct and (
                    _ext(path) in ("app", "bundle")
                    or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_HIDDEN
                ):
                    continue
                visited.add(path)
                for child in path.iterdir():
                    check()
                    if not child.name.startswith("."):
                        pending.append((child, False))
            elif direct or _ext(path) not in CONTAINERS:
                if direct:
                    explicit.setdefault(path, len(explicit))
                selected[path] = _stamp(info)
        except OSError as e:
            if direct:
                errors.append(_failed(path, str(e)))
    return selected, explicit, errors


def scan(
    paths: list[Path], *, recursive=True, cross=True, embedded=True, check: CHECK = lambda: None
) -> list[Archive]:
    selected, explicit, result = _collect(paths, recursive, check)
    # Directly selecting a volume adds only matching siblings in the same directory.
    wanted = defaultdict(set)
    for path in explicit:
        if part := _parse(path):
            wanted[path.parent].add(_key(part.stem))
    stamps = selected.copy()
    for parent, bases in wanted.items():
        try:
            for sibling in parent.iterdir():
                check()
                if sibling in stamps or not (part := _parse(sibling)) or _key(part.stem) not in bases:
                    continue
                try:
                    stamps[sibling] = _stamp(_attributes(sibling))
                except OSError:
                    continue
        except OSError:
            continue

    headers = {}
    pieces = []
    for path in stamps:
        check()
        try:
            with path.open("rb") as stream:
                head = stream.read(512)
        except OSError as e:
            if path in explicit or _ext(path) in KNOWN:
                result.append(_failed(path, str(e)))
            continue
        headers[path] = head[:32] if kind_of(head) != "tar" else head
        if piece := _parse(path):
            pieces.append(piece)

    def scope(piece: _Piece):
        return (None if cross else piece.path.parent, _key(piece.stem))

    # A complete "旅行.zip" in another directory cannot be the missing main
    # file of "旅行.z01". Nor should two unrelated photos named .001 and .002
    # be concatenated just because one actually contains a standalone archive.
    numbered = {scope(p) for p in pieces if p.number != -1}
    candidates = []
    for piece in pieces:
        check()
        if scope(piece) in numbered and not standalone(
            piece.path, headers[piece.path], stamps[piece.path][2]
        ):
            candidates.append(piece)
    mains = {scope(p) for p in candidates if p.style == "z" and p.number == -1}
    families = defaultdict(list)
    for piece in candidates:
        if piece.style == "zip" and piece.width == 2 and scope(piece) in mains:
            piece = replace(piece, style="z")
        families[scope(piece), piece.style].append(piece)
    accounted = set()

    def add(item: Archive) -> None:
        if not any(p in selected for p in item.parts):
            return
        source = min((p for p in item.parts if p in explicit), key=explicit.get, default=item.source)
        snapshots = tuple(stamps[p] for p in item.parts)
        if item.style == "num" and not item.error and item.kind == "7z":
            expected = seven_size(headers[item.parts[0]])
            if expected and expected > sum(s[2] for s in snapshots):
                item = replace(item, error="7z 分卷总长度不足，请检查末卷是否缺失")
        result.append(replace(item, source=source, snapshots=snapshots))
        accounted.update(item.parts)

    for family in families.values():
        check()
        if all(p.number == -1 for p in family):
            continue
        # Preserve independent sets that happen to share a name.
        folders = defaultdict(list)
        for p in family:
            folders[p.path.parent].append(p)
        if len(folders) > 1 and all(len(group) > 1 for group in folders.values()):
            local = [_assemble(group, headers, explicit) for group in folders.values()]
            if all(item and not item.error for item in local):
                for item in local:
                    add(item)
                continue
        if item := _assemble(family, headers, explicit):
            add(item)

    if cross:
        peers = defaultdict(list)
        for path in selected:
            if path in headers and path not in accounted:
                peers[_key(_stem(path))].append(path)
        for group in peers.values():
            check()
            try:
                if item := _unordered(group, headers, stamps, check):
                    add(item)
            except OSError:
                continue

    for path in selected:
        check()
        if path in accounted or path not in headers:
            continue
        kind = kind_of(headers[path])
        if kind:
            add(Archive(path, (path,), _stem(path), kind))
            continue
        visible = path in explicit or _ext(path) in KNOWN
        if embedded and (visible or _ext(path) in CARRIERS):
            try:
                if hit := find_embedded(path, stamps[path][2], check):
                    add(Archive(path, (path,), _stem(path), *hit))
                    continue
            except OSError as e:
                result.append(_failed(path, str(e)))
                continue
        if visible:
            add(_failed(path, "未识别压缩包，文件可能不完整或格式不受支持"))

    return sorted(result, key=lambda a: (explicit.get(a.source, len(explicit)), _key(str(a.source))))


def _names(archive: Archive) -> list[str]:
    count = len(archive.parts)
    if archive.style == "z":
        return ["data.zip"] + [f"data.z{i:02}" for i in range(1, count)]
    if archive.style == "r":
        return ["data.rar"] + [f"data.r{i:02}" for i in range(count - 1)]
    if archive.style == "part":
        return [f"data.part{i:03}.rar" for i in range(1, count + 1)]
    if archive.style == "num":
        return [f"data.{archive.kind}.{i:03}" for i in range(1, count + 1)]
    return [f"data.{archive.kind}"]


def _order(files: list[Path], indices: tuple[int, ...], check: CHECK, verify) -> None:
    # Only rotate our staging copies. Never change the source filenames.
    slots = [files[i] for i in indices]
    parked = [p.with_name(f"slot{i}.tmp") for i, p in enumerate(slots)]
    current = tuple(range(len(slots)))

    def apply(order):
        nonlocal current
        if current == order:
            return
        for path, i in zip(slots, current):
            path.rename(parked[i])
        for path, i in zip(slots, order):
            parked[i].rename(path)
        current = order

    match = None
    if verify:
        for order in permutations(current):
            check()
            apply(order)
            if verify(files[0]):
                if match is not None:
                    raise OSError("存在多种有效卷序，请按真实顺序为文件夹编号")
                match = order
    if match is None:
        raise OSError("无法确认分卷顺序，请按真实顺序为文件夹编号 01、02、03…")
    apply(match)


def prepare(
    archive: Archive, work: Path, check: CHECK = lambda: None, *, verify: Callable[[Path], bool] | None = None
) -> Path:
    """Return a 7-Zip entry point. Caller owns work and supplies bounded verification."""
    check()
    archive.validate()
    if not archive.offset and not archive.style:
        return archive.parts[0]
    work.mkdir(parents=True, exist_ok=True)
    needed = archive.length if archive.length is not None else archive.size
    if shutil.disk_usage(work).free < needed + 64 * 1024 * 1024:
        raise OSError("暂存分卷或附加包的磁盘空间不足")
    files = []
    for index, name in enumerate(_names(archive)):
        check()
        src = archive.parts[index]
        dest = work / name
        with src.open("rb") as reader, dest.open("xb") as writer:
            stamp = _stamp(os.fstat(reader.fileno()))
            if archive.snapshots and stamp != archive.snapshots[index]:
                raise OSError(f"原件已变动，请重新扫描 {src.name}")
            reader.seek(archive.offset)
            left = archive.length if archive.length is not None else stamp[2] - archive.offset
            while left > 0:
                check()
                data = reader.read(min(CHUNK, left))
                if not data:
                    raise OSError(f"读取不完整，请检查 {src.name}")
                writer.write(data)
                left -= len(data)
        files.append(dest)
    archive.validate()
    if archive.uncertain:
        _order(files, archive.uncertain, check, verify)
    return files[0]
