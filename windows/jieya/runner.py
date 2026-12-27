"""Control a single 7-Zip child without exposing credentials in command lines."""

from __future__ import annotations

import os
import re
import shutil
import signal
import subprocess
from collections.abc import Callable
from pathlib import Path
from threading import Condition, Event, Thread


class Cancelled(Exception):
    pass


class Failure(Exception):
    pass


class NeedPassword(Failure):
    pass


class Control:
    """One control per batch. Only the worker waits at checkpoints."""

    def __init__(self) -> None:
        self._state = Condition()
        self._paused = False
        self._cancelled = False

    @property
    def paused(self) -> bool:
        with self._state:
            return self._paused

    @property
    def cancelled(self) -> bool:
        with self._state:
            return self._cancelled

    def pause(self) -> None:
        with self._state:
            if not self._cancelled:
                self._paused = True

    def resume(self) -> None:
        with self._state:
            self._paused = False
            self._state.notify_all()

    def cancel(self) -> None:
        with self._state:
            self._cancelled = True
            self._paused = False
            self._state.notify_all()

    def check(self) -> None:
        with self._state:
            self._state.wait_for(lambda: not self._paused)
            if self._cancelled:
                raise Cancelled("已取消")


def check_space(folder: Path, required: int = 0) -> None:
    try:
        free = shutil.disk_usage(folder).free
    except OSError as exc:
        raise Failure("无法读取目标磁盘的可用空间。") from exc
    if free < required + 64 * 1024**2:
        raise Failure("目标磁盘空间不足，解压后还需保留 64 MiB 可用空间。")


def _set_paused(child: subprocess.Popen, paused: bool) -> None:
    if os.name == "nt":
        import ctypes

        # Use only the handle returned by Popen for our own helper. No PID
        # lookup, thread enumeration, elevation, or process-wide UI lock.
        dll = ctypes.WinDLL("ntdll")
        action = dll.NtSuspendProcess if paused else dll.NtResumeProcess
        action.argtypes = [ctypes.c_void_p]
        action.restype = ctypes.c_long
        if action(int(child._handle)) < 0 and child.poll() is None:
            raise Failure("无法暂停或继续解压进程，请重试。")
    else:
        child.send_signal(signal.SIGSTOP if paused else signal.SIGCONT)


def _monitor(
    child: subprocess.Popen, control: Control, folder: Path | None, stop: Event, errors: list[Exception]
) -> None:
    """Also runs while the child is silent and the worker blocks in read()."""
    suspended = False
    try:
        while not stop.is_set() and child.poll() is None:
            if control.cancelled:
                child.kill()
                return
            requested = control.paused
            if requested != suspended:
                _set_paused(child, requested)
                suspended = requested
            if folder is not None and not suspended:
                check_space(folder)
            stop.wait(0.08)
    except (OSError, AttributeError, Failure) as exc:
        if child.poll() is None:
            errors.append(exc if isinstance(exc, Failure) else Failure("无法控制解压进程。"))
            child.kill()


def _error(output: bytes, supplied: bool) -> Failure:
    text = output.lower()
    if (
        b"wrong password" in text
        or b"encrypted file" in text
        or b"cannot open encrypted archive" in text
        or (not supplied and b"enter password" in text)
    ):
        return NeedPassword("密码不适用，请重新输入。" if supplied else "请输入解压密码。")
    if b"missing volume" in text or b"unexpected end" in text:
        return Failure("分卷不齐或压缩包不完整，请检查所有分卷。")
    if b"no space left" in text or b"not enough space" in text or b"0x80070070" in text:
        return Failure("目标磁盘空间不足，请更换解压位置。")
    if b"crc failed" in text or b"data error" in text:
        return Failure("数据校验失败，请检查压缩包是否损坏。")
    if b"unsupported method" in text:
        return Failure("暂不支持这个压缩算法。")
    if b"permission denied" in text or b"access is denied" in text:
        return Failure("无法访问文件，请检查文件夹的读写权限。")
    return Failure("无法完整读取压缩包，请检查文件和分卷。")


_PERCENT = re.compile(rb"[\x08\r\n] *([0-9]{1,3})%")
_LIST_LIMIT = 48 * 1024**2


def run(
    executable: Path,
    control: Control,
    args: list[str],
    path: Path,
    password: str | None = None,
    *,
    dest: Path | None = None,
    progress: Callable[[int], None] | None = None,
) -> bytes:
    control.check()
    secret = b"" if password is None else password.encode("utf-8") + b"\n"
    if len(secret) > 4096 or (password is not None and any(c in password for c in "\r\n\0")):
        raise Failure("密码过长或含有换行或空字符，请检查输入。")
    output = bytearray()
    pending = b"\n"
    last = -1
    errors: list[Exception] = []
    stop = Event()
    try:
        with subprocess.Popen(
            [str(executable), *args, "-sccUTF-8", "--", str(path.absolute())],
            cwd=dest or executable.parent,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        ) as child:
            watcher = Thread(target=_monitor, args=(child, control, dest, stop, errors))
            watcher.start()
            try:
                # Send one UTF-8 line over the private pipe. EOF on an empty
                # input allows a locked header to report that it needs a key.
                try:
                    with child.stdin:
                        if secret:
                            child.stdin.write(secret)
                except BrokenPipeError:
                    pass
                while chunk := child.stdout.read1(65536):
                    output.extend(chunk)
                    if args[0] == "l":
                        if len(output) > _LIST_LIMIT:
                            raise Failure("压缩包的文件清单超过 48 MiB，已停止处理。")
                    elif len(output) > 65536:
                        del output[:-32768]
                    if progress is not None:
                        data = pending + chunk
                        for match in _PERCENT.finditer(data):
                            value = int(match[1])
                            if last < value <= 100:
                                # The last percent is reserved for the tree audit.
                                progress(min(value, 99))
                                last = value
                        pending = data[-12:]
                child.wait()
            finally:
                stop.set()
                if child.poll() is None:
                    child.kill()
                watcher.join()
    except OSError as exc:
        control.check()
        raise Failure("无法运行 7-Zip，请检查软件文件和临时目录权限。") from exc
    control.check()
    if errors:
        raise errors[0]
    if child.returncode != 0:
        raise _error(output, password is not None)
    return bytes(output)
