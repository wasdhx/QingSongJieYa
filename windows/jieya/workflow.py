"""One staging area per task. Only a complete directory is published."""

from __future__ import annotations

import ctypes
import os
import re
import shutil
import stat
import sys
import tempfile
import time
from collections import Counter
from dataclasses import dataclass, field, replace
from pathlib import Path

from . import passwords
from .engine import Cancelled, Control, Engine, Failure, NeedPassword
from .preferences import Options, regular
from .scan import Archive, prepare, scan


@dataclass(frozen=True)
class Job:
    archive: Archive
    selected: frozenset[str] | None = None
    outer: str = ""
    origins: tuple[Path, ...] = ()


@dataclass
class Result:
    job: Job
    state: str
    message: str
    output: Path | None = None
    inner: list[Job] = field(default_factory=list)
    elapsed: float = 0


def explain(exc):
    if isinstance(exc, PermissionError):
        return "没有文件或目录的访问权限，请检查占用情况或更换位置。"
    if isinstance(exc, OSError) and exc.errno == 28:
        return "目标磁盘剩余空间不足，请选择其他位置。"
    if isinstance(exc, OSError) and getattr(exc, "winerror", 0) == 206:
        return "路径过长，请选择靠近盘符的短目录。"
    return str(exc) or "文件处理失败，请检查原件和输出位置。"


def safe_name(name):
    return (
        bool(name.strip())
        and not name.startswith(".")
        and not name.endswith((" ", "."))
        and len(name.encode("utf-16-le")) <= 480
        and not re.search(r'[\\/:*?"<>|\x00-\x1f]', name)
        and not re.fullmatch(
            r"(?i)(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³]) *", name.partition(".")[0]
        )
    )


def vacant(path, file=False, reserved=()):
    suffix = path.suffix if file else ""
    base = path.stem if file else path.name
    candidate = path
    i = 1
    while os.path.lexists(candidate) or (i > 1 and candidate.name.casefold() in reserved):
        i += 1
        candidate = path.with_name(f"{base} ({i}){suffix}")
    return candidate


def publish(source, target):
    # Windows MoveFile without REPLACE_EXISTING fails if another process wins the race.
    # The Mac development harness needs the equivalent exclusive rename flag.
    if sys.platform == "darwin":
        rename = ctypes.CDLL(None, use_errno=True).renamex_np
        if rename(os.fsencode(source), os.fsencode(target), 4):
            code = ctypes.get_errno()
            raise OSError(code, os.strerror(code), target)
    else:
        if os.name != "nt" and os.path.lexists(target):
            raise FileExistsError(target)
        source.rename(target)


def tidy_root(root, check):
    while True:
        check()
        with os.scandir(root) as it:
            first = next(it, None)
            if not first or next(it, None) or not first.is_dir(follow_symlinks=False):
                return root
        root = Path(first.path)


def new_directory(parent):
    return Path(tempfile.mkdtemp(dir=parent, prefix="j-"))


def plan_files(paths, recursive, check):
    """Compression preparation, as in the original app. Do not read file contents."""
    pending = [(path, True) for path in paths]
    visited = set()
    files = folders = size = skipped = 0
    while pending:
        check()
        path, top = pending.pop()
        if path in visited:
            continue
        visited.add(path)
        try:
            info = path.lstat()
            if (
                stat.S_ISLNK(info.st_mode)
                or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
            ):
                skipped += 1
            elif stat.S_ISDIR(info.st_mode) and (recursive or top):
                folders += 1
                for child in path.iterdir():
                    check()
                    pending.append((child, False))
            elif stat.S_ISREG(info.st_mode):
                files += 1
                size += info.st_size
            else:
                skipped += 1
        except OSError:
            skipped += 1
    return files, folders, size, skipped


class Batch:
    def __init__(
        self,
        executable: Path,
        options: Options,
        *,
        output=None,
        batch_password="",
        control: Control | None = None,
        book=None,
        ask=lambda *args: None,
        status=lambda *args: None,
        clock=time.monotonic,
    ):
        self.options = options
        self.output = output
        self.password = batch_password
        self.recent = ""
        self.control = control or Control()
        self.check = self.control.check
        self.book = book
        self.ask = ask
        self.status = status
        self.clock = clock
        self.engine = Engine(executable, self.control, self.progress)
        self.stage = ("", 0, "", 0)
        self.failures = []
        self.issues = []
        self.origins = ()

    def phase(self, archive, level, text, size=0):
        self.stage = archive.source.name, level, text, size
        self.status(*self.stage, None)

    def progress(self, percent):
        self.status(*self.stage, min(99, percent))

    def candidates(self, archive, path, entries):
        yield self.password, None
        opts = self.options
        if opts.labels:
            yield passwords.named(archive.stem, entries), None
        if opts.notes:
            yield passwords.beside(archive, self.check), None
        if opts.comments and archive.kind == "zip" and len(archive.parts) == 1:
            yield passwords.zip_comment(path), None
        if opts.autofill:
            if self.book:
                for item in self.book.ordered(self.origins):
                    yield item.value, item
            yield self.recent, None

    def remember(self, manual, secret, save, record):
        if manual:
            self.recent = secret
        if not self.book or not (save or record):
            return
        if save:
            record = next((r for r in self.book.records if r.value == secret), None)
        items = [
            replace(r, count=r.count + (r is record), favorite=(r is record if save else r.favorite))
            for r in self.book.records
        ]
        if save and not record:
            items.append(passwords.Record(f"手动保存 {len(items) + 1}", secret, True, 1))
        try:
            self.book.save(items)
        except OSError:
            self.issues.append("未能更新本机密码本")

    def unpack(self, job, root, level, preview=False):
        archive = job.archive
        if archive.error:
            raise Failure(archive.error)
        archive.validate()
        self.check()
        self.phase(
            archive,
            level,
            "读取附加包" if archive.offset else "归集分卷" if len(archive.parts) > 1 else "识别格式",
        )
        with tempfile.TemporaryDirectory(dir=root, prefix="p-") as probe:
            path = prepare(archive, Path(probe), self.check, verify=self.engine.verify)
            entries = None
            tried = set()
            candidates = None
            secret = record = None
            manual = save = False
            while True:
                self.check()
                tree = None
                try:
                    if entries is None:
                        self.phase(archive, level, "核对文件清单")
                        listing = self.engine.list(path, secret, volumes=len(archive.parts))
                        if preview:
                            archive.validate()
                            return listing
                        if self.entries + len(listing) > 100000:
                            raise Failure("累计清单超过 10 万项，请分开处理。")
                        if job.selected is not None and (
                            not job.selected or not job.selected.issubset({item.path for item in listing})
                        ):
                            raise Failure("所选文件与当前清单不一致，请重新预览。")
                        entries = listing
                        self.entries += len(entries)
                        chosen = [e for e in entries if job.selected is None or e.path in job.selected]
                        total = sum(e.size for e in chosen if not e.is_dir)
                        if not secret and any(e.encrypted for e in chosen):
                            raise NeedPassword()
                    tree = new_directory(root)
                    self.phase(archive, level, "正在解压", total)
                    self.engine.extract(
                        path, tree, entries, secret, set(job.selected) if job.selected is not None else None
                    )
                    self.check()
                    archive.validate()
                    if not any(tree.iterdir()):
                        raise Failure("压缩包内没有可交付的文件。")
                    self.remember(manual, secret, save, record)
                    return tree
                except NeedPassword:
                    if tree:
                        shutil.rmtree(tree)
                    if candidates is None:
                        candidates = self.candidates(archive, path, entries or [])
                    record = None
                    for candidate, saved in candidates:
                        if passwords.valid(candidate) and candidate not in tried:
                            secret, record = candidate, saved
                            break
                    else:
                        title = (
                            "密码错误，请重新输入"
                            if manual
                            else "已有密码不适用，请输入其他密码"
                            if tried
                            else "请输入解压密码"
                        )
                        answer = self.ask(
                            "preview" if preview else "password", archive.source.name, title, level
                        )
                        self.check()
                        if not answer:
                            raise Failure("已跳过输入密码，原件已保留。")
                        secret, save = answer
                        manual = True
                        if not passwords.valid(secret):
                            raise Failure("密码为空、过长或包含控制字符。")
                    tried.add(secret)
                except BaseException:
                    if tree:
                        shutil.rmtree(tree, ignore_errors=True)
                    raise

    def preview(self, job):
        self.origins = job.origins or tuple(p.parent for p in job.archive.parts)
        with tempfile.TemporaryDirectory(prefix="JieYa-preview-") as folder:
            return self.unpack(job, Path(folder), 1, preview=True)

    def move(self, source, target):
        # Failed inner volumes travel with their output subtree. Keep the original
        # identity snapshots so "继续解压" rejects a changed or missing piece.
        def relocate(path):
            return target / path.relative_to(source) if path.is_relative_to(source) else path

        updates = []
        for job in self.failures:
            old = job.archive
            parts = tuple(relocate(p) for p in old.parts)
            updates.append(replace(job, archive=replace(old, source=relocate(old.source), parts=parts)))
        publish(source, target)
        self.failures = updates

    def flatten(self, tree, dest):
        items = sorted(tree.iterdir())
        reserved = {p.name.casefold() for p in items}
        for item in items:
            self.check()
            self.move(item, vacant(dest / item.name, item.is_file(), reserved))

    def expand(self, job, root, level):
        if level > 8 or self.count >= 200:
            raise Failure("达到连续解压上限，可单独继续解压。")
        self.count += 1
        tree = self.unpack(job, root, level)
        self.depth = max(level, self.depth)
        if job.selected is not None or not self.options.nested:
            return tree
        self.phase(job.archive, level, "检查内层压缩包")
        children = scan(
            [tree], recursive=True, cross=self.options.cross, embedded=self.options.embedded, check=self.check
        )
        branches = Counter(child.parent for child in children)
        for child in children:
            self.check()
            parent = child.parent
            if not parent.is_relative_to(tree) or not all(p.is_relative_to(tree) for p in child.parts):
                raise Failure("内包位于临时目录之外，已停止整理。")
            subjob = Job(child, outer=self.stem, origins=self.origins)
            before = len(self.failures)
            try:
                sub = self.expand(subjob, root, level + 1)
            except (Failure, OSError, ValueError) as exc:
                self.failures[before:] = [subjob]
                self.issues.append(f"{child.source.name}　{explain(exc)}")
                continue
            if self.options.tidy:
                sub = tidy_root(sub, self.check)
            if not child.offset:
                for part in child.parts:
                    self.check()
                    if not regular(part):
                        raise Failure("临时文件已更改，已停止整理。")
                    try:
                        part.unlink()
                    except PermissionError:
                        # A nested archive can inherit a Windows read-only attribute.
                        # Only the audited copy under this task's tree is disposable.
                        if (
                            os.name != "nt"
                            or not part.stat().st_file_attributes & stat.FILE_ATTRIBUTE_READONLY
                        ):
                            raise
                        part.chmod(stat.S_IWRITE)
                        part.unlink()
                if self.options.tidy:
                    for part in child.parts:
                        folder = part.parent
                        while folder != parent and folder.is_relative_to(parent):
                            if folder.exists() and not any(folder.iterdir()):
                                folder.rmdir()
                            folder = folder.parent
            merge = self.options.merge and parent == tree and branches[parent] == 1 and not child.offset
            if merge or (self.options.tidy and not any(parent.iterdir())):
                self.flatten(sub, parent)
            else:
                self.move(sub, vacant(parent / self.stem))
        return tree

    def filter_tree(self, tree, root):
        opts = self.options
        other = opts.extensions()
        selected = []
        total = 0
        for path in tree.rglob("*"):
            self.check()
            if path.is_dir():
                continue
            if not regular(path):
                raise Failure("拒绝筛选链接或特殊文件。")
            total += 1
            if opts.matches(path, other):
                selected.append(path)
        if not selected:
            raise Failure("没有符合筛选条件的文件。请更改类型后重试。")
        result = new_directory(root)
        reserved = {p.name.casefold() for p in selected}
        for path in sorted(selected):
            self.check()
            dest = result if opts.combine else result / path.parent.relative_to(tree)
            dest.mkdir(exist_ok=True, parents=True)
            publish(path, vacant(dest / path.name, True, reserved))
        return result, f"筛选后保留 {len(selected)} / {total} 个文件"

    def extract_one(self, job):
        a = job.archive
        self.origins = job.origins or tuple(p.parent for p in a.parts)
        self.stem = job.outer or a.stem
        self.issues = []
        self.failures = []
        self.entries = self.count = self.depth = 0
        self.check()
        if a.error:
            raise Failure(a.error)
        while not safe_name(self.stem):
            answer = self.ask("name", a.source.name, "请为本次输出填写 Windows 可用的文件夹名", 1)
            self.check()
            if not answer:
                raise Failure("已跳过命名，原件已保留。")
            self.stem = answer[0]
        base = self.output or a.parent
        if not base.is_dir() or base.is_symlink() or base.is_junction():
            raise Failure("请重新选择存在的普通输出目录。")
        if not self.output and base == base.parent:
            raise Failure("请为跨目录分卷指定解压位置。")
        if shutil.disk_usage(base).free < 64 * 1024**2:
            raise Failure("目标磁盘可用空间不足 64 MiB。")
        staging = tempfile.TemporaryDirectory(dir=base, prefix=".jieya-")
        delivered = False
        try:
            root = Path(staging.name)
            tree = self.expand(job, root, 1)
            self.phase(a, 1, "整理与交付")
            notes = [f"解压 {self.depth} 层"]
            if job.selected is not None:
                notes = [f"已解压所选 {len(job.selected)} 项"]
            else:
                if self.options.tidy:
                    tree = tidy_root(tree, self.check)
                if self.options.filtering:
                    if self.issues:
                        notes.append("未筛选，已保留内包")
                    else:
                        tree, info = self.filter_tree(tree, root)
                        notes.append(info)
            a.validate()
            self.check()
            target = vacant(base / self.stem)
            self.move(tree, target)
            delivered = True
        finally:
            try:
                staging.cleanup()
            except OSError:
                # A scanner can briefly lock a temporary file after publication.
                # Do not retry a directory that has already been delivered.
                if not delivered:
                    raise
                self.issues.insert(0, f"已输出，未能完全清理暂存目录 {staging.name}")
        return Result(
            job,
            "需检查" if self.issues else "成功",
            " · ".join(notes + self.issues[:3]),
            target,
            self.failures,
        )

    def run(self, jobs, update=lambda result: None):
        reports = []
        for job in jobs:
            started = self.clock()
            try:
                result = self.extract_one(job)
            except Cancelled:
                result = Result(job, "已取消", "未交付此项，原件已保留。")
            except (Failure, OSError, ValueError) as exc:
                result = Result(job, "未完成", explain(exc))
            result.elapsed = max(0, self.clock() - started)
            reports.append(result)
            update(result)
        self.password = self.recent = ""
        return reports
