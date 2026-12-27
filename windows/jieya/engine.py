"""Read and validate an archive before extracting into a private, empty staging area."""

from __future__ import annotations

import io
import os
import re
import stat
import tempfile
import unicodedata
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

from .runner import Cancelled, Control, Failure, NeedPassword, check_space, run

__all__ = ["Cancelled", "Control", "Engine", "Entry", "Failure", "NeedPassword"]


@dataclass(frozen=True, slots=True)
class Entry:
    path: str
    size: int
    is_dir: bool = False
    encrypted: bool = False


_STREAMS = {"gzip", "xz", "bzip2", "zstd"}
_SUPPORTED = _STREAMS | {"7z", "zip", "rar", "rar5", "tar"}
_RESERVED = re.compile(r"(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|CLOCK\$|(?:COM|LPT)[0-9¹²³])", re.IGNORECASE)
_INVALID = re.compile(r'[\x00-\x1f<>:"|?*]')
_LINKS = {"Symbolic Link", "Hard Link", "Copy Link"}
_UNSAFE = "包含 Windows 无法安全使用的路径、设备名或链接，已停止解压。"
_MISMATCH = "实际文件与清单的路径、数量或大小不符，已停止交付。"


def _safe_name(path: str) -> str:
    path = path.replace("\\", "/")
    parts = path.split("/")
    if len(parts) > 120 or _INVALID.search(path) or len(path.encode("utf-16-le")) > 64_000:
        raise Failure(_UNSAFE)
    for part in parts:
        if (
            not part
            or part.endswith((" ", "."))
            or len(part.encode("utf-16-le")) > 510
            or _RESERVED.fullmatch(part.partition(".")[0].rstrip(" "))
        ):
            raise Failure(_UNSAFE)
    return path


def _parents(path: str):
    while "/" in path:
        path = path.rsplit("/", 1)[0]
        yield path


def _validate(entries: list[Entry], check: Callable[[], None]) -> None:
    # A path may first appear as an implicit directory and later have its
    # own directory record. It may never be both a file and a directory.
    explicit = set()
    tree = {}
    path_bytes = 0
    if len(entries) > 100_000:
        raise Failure("文件清单超过 10 万项，已停止处理。")
    for i, item in enumerate(entries):
        if i % 128 == 0:
            check()
        name = _safe_name(item.path)
        if name != item.path or item.size < 0 or item.size > 2**63 - 1:
            raise Failure("清单中的路径或大小无效。")
        if name in explicit:
            raise Failure("压缩包中有同名条目，无法安全区分。")
        explicit.add(name)
        for current in (name, *_parents(name)):
            key = unicodedata.normalize("NFC", current).casefold()
            value = (current, current != name or item.is_dir)
            if key in tree:
                if tree[key] != value:
                    raise Failure("文件名、大小写或目录名有冲突，无法安全区分。")
                # All ancestors of a known directory were checked on insertion.
                break
            tree[key] = value
            # Deep names can expand to many more bytes when implicit parents
            # are enumerated than they occupied in the technical listing.
            path_bytes += len(current.encode("utf-8"))
            if len(tree) > 200_000 or path_bytes > 64 * 1024**2:
                raise Failure("压缩包中的文件和目录过多，已停止处理。")


def _number(value: str) -> int:
    if not re.fullmatch(r"[0-9]{1,19}", value) or int(value) > 2**63 - 1:
        raise Failure("压缩包标注的大小或数量无效。")
    return int(value)


def _stream_name(path: Path) -> str:
    if path.suffix.lower() in {".tgz", ".tpz", ".tbz", ".tbz2", ".txz", ".tzst"}:
        return path.stem + ".tar"
    return path.stem if path.suffix else path.name + "~"


def _entry(fields: dict[str, str], stream: bool, path: Path, measure: Callable[[], int]) -> Entry:
    if (
        any(fields.get(key) for key in _LINKS)
        or fields.get("Alternate Stream") == "+"
        or fields.get("Anti") == "+"
    ):
        raise Failure(_UNSAFE)
    attrs = fields.get("Attributes", "")
    dos = attrs.partition(" ")[0]
    mode = fields.get("Mode", "") or attrs.rpartition(" ")[2]
    if "L" in dos or (len(mode) >= 10 and mode[0] in "lpsbc"):
        raise Failure(_UNSAFE)
    folder = fields.get("Folder") == "+" or "D" in dos or mode.startswith("d")
    name = fields.get("Path") or (_stream_name(path) if stream else "")
    size = fields.get("Size", "")
    if not size and stream:
        length = measure()
    else:
        length = _number(size or ("0" if folder else ""))
    if folder and length:
        raise Failure("目录条目的大小无效。")
    return Entry(_safe_name(name), length, folder, fields.get("Encrypted") == "+")


def _parse(
    raw: bytes, path: Path, volumes: int | None, control: Control, measure: Callable[[], int]
) -> list[Entry]:
    # ZIP comments can contain multiple lines, fake separators and field
    # names. Only the last separator precedes the actual technical records.
    prefix, marker, body = raw.replace(b"\r\n", b"\n").rpartition(b"\n----------\n")
    if not marker:
        raise Failure("未找到可核对的文件清单。")
    prefix = prefix.partition(b"\nComment = ")[0]
    formats = re.findall(rb"^Type = ([a-zA-Z0-9]+)$", prefix, re.MULTILINE)
    kind = formats[-1].decode("ascii").lower() if formats else ""
    if kind not in _SUPPORTED:
        raise Failure("未识别到支持的压缩格式，请检查分卷是否齐全。")
    if re.search(rb"^(?:WARNINGS:|ERRORS:|Tail Size = [1-9])", prefix, re.MULTILINE):
        raise Failure("引擎报告归档异常或末尾有额外数据，已保留原包。")
    counts = re.findall(rb"^Volumes = (\d+)$", prefix, re.MULTILINE)
    actual = max((_number(n.decode("ascii")) for n in counts), default=1)
    if volumes is not None and actual != volumes:
        raise Failure("清单与所选分卷数量不符，请检查是否缺卷或混入其他文件。")

    entries = []
    fields = {}
    stream = kind in _STREAMS
    for index, line in enumerate(io.BytesIO(body + b"\n\n")):
        if index % 256 == 0:
            control.check()
        if line == b"\n":
            if fields:
                if len(entries) >= 100_000:
                    raise Failure("文件清单超过 10 万项，已停止处理。")
                entries.append(_entry(fields, stream, path, measure))
                fields.clear()
            continue
        key, sep, value = line[:-1].partition(b" = ")
        if not sep:
            continue
        try:
            key = key.decode("utf-8")
            if key in fields or len(fields) > 128:
                raise Failure("清单条目无法明确区分。")
            fields[key] = value.decode("utf-8")
        except UnicodeError as exc:
            raise Failure("清单中有无法识别的文字编码。") from exc
    if not entries:
        raise Failure("压缩包为空，没有可解压的内容。")
    _validate(entries, control.check)
    return entries


def _reparse(info: os.stat_result) -> bool:
    return bool(getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT)


def _audit(dest: Path, entries: list[Entry], check: Callable[[], None]) -> None:
    expected = {}
    for index, item in enumerate(entries):
        if index % 128 == 0:
            check()
        name = unicodedata.normalize("NFC", item.path)
        expected[name] = None if item.is_dir else item.size
        for parent in _parents(name):
            if parent in expected:
                break
            expected[parent] = None
    stack = [(dest, "")]
    while stack:
        folder, prefix = stack.pop()
        with os.scandir(folder) as files:
            for entry in files:
                check()
                name = prefix + unicodedata.normalize("NFC", entry.name)
                # On Windows DirEntry.stat() supplies a placeholder link
                # count. Ask the filesystem for the actual count instead.
                info = os.stat(entry.path, follow_symlinks=False)
                if name not in expected or _reparse(info):
                    raise Failure(_MISMATCH)
                size = expected.pop(name)
                if size is None:
                    if not stat.S_ISDIR(info.st_mode):
                        raise Failure(_UNSAFE)
                    stack.append((Path(entry.path), name + "/"))
                elif not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size != size:
                    raise Failure(_MISMATCH)
    if expected:
        raise Failure(_MISMATCH)


class Engine:
    def __init__(
        self, executable: Path, control: Control, progress: Callable[[int], None] = lambda n: None
    ) -> None:
        self.executable = Path(executable).absolute()
        self.control = control
        self.progress = progress

    def list(self, path: Path, password: str | None = None, *, volumes: int | None = None) -> list[Entry]:
        def measure() -> int:
            # For example, bzip2 streams can omit the unpacked size. Test
            # the stream without writing files to determine the actual total.
            output = run(self.executable, self.control, ["t", "-bd", "-bb0"], path)
            result = re.search(rb"^Size: +(\d+)\r?$", output, re.MULTILINE)
            if not result:
                raise Failure("无法核对压缩流大小。")
            return _number(result[1].decode("ascii"))

        raw = run(self.executable, self.control, ["l", "-slt", "-bd"], path, password)
        return _parse(raw, path, volumes, self.control, measure)

    def verify(self, path: Path) -> bool:
        """Test one unencrypted candidate ordering in its private volume folder."""
        try:
            parts = list(path.parent.iterdir())
            if sum(p.stat().st_size for p in parts) > 256 * 1024**2:
                return False

            def reject_unknown_size() -> int:
                raise Failure("无法核对分卷解压量。")

            raw = run(self.executable, self.control, ["l", "-slt", "-bd"], path)
            entries = _parse(raw, path, len(parts), self.control, reject_unknown_size)
            if any(e.encrypted for e in entries) or sum(e.size for e in entries) > 512 * 1024**2:
                return False
            run(self.executable, self.control, ["t", "-bd", "-bb0"], path)
            return True
        except (OSError, Failure):
            return False

    def extract(
        self,
        path: Path,
        dest: Path,
        entries: list[Entry],
        password: str | None = None,
        selected: set[str] | None = None,
    ) -> None:
        """The caller owns and discards the staging directory on any exception."""
        self.control.check()
        dest = dest.absolute()
        _validate(entries, self.control.check)
        wanted = entries
        if selected is not None:
            wanted = [e for e in entries if e.path in selected]
            if not wanted or len(wanted) != len(selected):
                raise Failure("所选路径与当前清单不符，请重新预览。")
        if not wanted:
            raise Failure("没有可解压的内容。")
        if password is None and any(e.encrypted for e in wanted):
            raise NeedPassword("请输入解压密码。")
        args = ["x", "-y", "-aou", "-bb0", "-bsp1", "-snl-", "-snh-", "-sns-", "-o" + str(dest)]
        try:
            info = dest.lstat()
            if not stat.S_ISDIR(info.st_mode) or _reparse(info) or any(dest.iterdir()):
                raise Failure("临时目录必须为空且不能是链接。")
            check_space(dest, sum(e.size for e in wanted))
            with tempfile.TemporaryDirectory(dir=dest.parent, prefix="jieya-list-") as work:
                if selected is not None:
                    # Never send a partially selected directory to 7-Zip, as
                    # directory arguments implicitly include all descendants.
                    parents = {parent for entry in entries for parent in _parents(entry.path)}
                    names = [str(Path(e.path)) for e in wanted if not e.is_dir or e.path not in parents]
                    if not names:
                        raise Failure("请展开目录并勾选需要解压的内容。")
                    manifest = Path(work) / "selected.txt"
                    manifest.write_text("\n".join(names) + "\n", encoding="utf-8", newline="\n")
                    args.extend(["-spd", "-ssc", "-r-", "-scsUTF-8", "-i@" + str(manifest)])
                run(self.executable, self.control, args, path, password, dest=dest, progress=self.progress)
            check_space(dest)
            _audit(dest, wanted, self.control.check)
        except OSError as exc:
            raise Failure("无法创建或核对临时文件，请检查磁盘空间和目录权限。") from exc
        self.control.check()
        self.progress(100)
