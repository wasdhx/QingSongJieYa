"""Bounded header probes shared by embedded-archive and volume detection."""

from __future__ import annotations

import struct
import zlib
from collections.abc import Callable
from dataclasses import dataclass
from heapq import merge
from pathlib import Path
from typing import BinaryIO

CHUNK = 4 * 1024 * 1024
RAR = b"Rar!\x1a\x07"
SEVEN = b"7z\xbc\xaf'\x1c"
SIGNATURES = {
    "rar": (RAR + b"\x00", RAR + b"\x01\x00"),
    "zip": (b"PK\x03\x04", b"PK\x05\x06", b"PK\x07\x08"),
    "7z": (SEVEN,),
    "gz": (b"\x1f\x8b\x08",),
    "bz2": (b"BZh",),
    "xz": (b"\xfd7zXZ\x00",),
    "zst": (b"\x28\xb5\x2f\xfd",),
}


def kind_of(data: bytes) -> str:
    for kind, markers in SIGNATURES.items():
        if data.startswith(markers):
            return kind
    return "tar" if data[257:262] == b"ustar" else ""


def seven_size(data: bytes) -> int | None:
    """7z's Start Header gives the total size, even in the first split piece."""
    if len(data) < 32 or not data.startswith(SEVEN + b"\x00"):
        return None
    crc, offset, count = struct.unpack_from("<IQQ", data, 8)
    if zlib.crc32(data[12:32]) == crc:
        return 32 + offset + count
    return None


@dataclass(frozen=True)
class ZipEnd:
    disk: int
    size: int
    directory: int


def zip_end(stream: BinaryIO, size: int) -> ZipEnd | None:
    """Require an exact end of central directory. Ignore PK bytes inside media."""
    start = max(0, size - 65535 - 22 - 20 - 1024)
    stream.seek(start)
    tail = stream.read(size - start)
    i = len(tail)
    while (i := tail.rfind(b"PK\x05\x06", 0, i)) != -1:
        if i + 22 > len(tail):
            continue
        disk, _, _, _, length, relative, comment = struct.unpack_from("<4HIIH", tail, i + 4)
        if i + 22 + comment != len(tail):
            continue
        end = i
        if i >= 76 and tail[i - 20 : i - 16] == b"PK\x06\x07":
            end = tail.rfind(b"PK\x06\x06", max(0, i - 1044), i - 72)
            if end < 0 or struct.unpack_from("<Q", tail, end + 4)[0] != i - end - 32:
                continue
            disk = struct.unpack_from("<I", tail, end + 16)[0]
            length, relative = struct.unpack_from("<QQ", tail, end + 40)
        if length >= 46:
            return ZipEnd(disk, length + relative + len(tail) - end, start + end - length)
    return None


def _zip_offset(stream: BinaryIO, size: int) -> int | None:
    record = zip_end(stream, size)
    if not record or record.disk or record.size >= size or record.directory < 0:
        return None
    stream.seek(record.directory)
    if stream.read(4) != b"PK\x01\x02":
        return None
    stream.seek(size - record.size)
    if stream.read(4) == b"PK\x03\x04":
        return size - record.size
    return None


def _vint(data: bytes, pos: int) -> tuple[int, int]:
    value = 0
    for shift in range(0, 64, 7):
        if pos >= len(data):
            break
        byte = data[pos]
        pos += 1
        value |= (byte & 127) << shift
        if not byte & 128:
            return value, pos
    raise ValueError("Invalid RAR5 integer")


def _rar5_block(stream: BinaryIO, at: int) -> tuple[int, bytes, int]:
    stream.seek(at)
    prefix = stream.read(7)
    length, pos = _vint(prefix, 4)
    if not 2 <= length <= 2**21 - 1:
        raise ValueError
    header = prefix[pos : pos + length]
    if len(header) < length:
        header += stream.read(length - len(header))
    if len(header) != length or zlib.crc32(prefix[4:pos] + header) != int.from_bytes(prefix[:4], "little"):
        raise ValueError
    block_type, cursor = _vint(header, 0)
    flags, cursor = _vint(header, cursor)
    if flags & 1:
        _, cursor = _vint(header, cursor)
    payload = 0
    if flags & 2:
        payload, cursor = _vint(header, cursor)
    return block_type, header[cursor:], at + pos + length + payload


def _rar4_block(stream: BinaryIO, at: int) -> tuple[int, int, int]:
    stream.seek(at)
    header = stream.read(7)
    crc, block_type, flags, length = struct.unpack("<HBHH", header)
    if length < 7:
        raise ValueError
    header += stream.read(length - 7)
    if len(header) != length or zlib.crc32(header[2:]) & 65535 != crc:
        raise ValueError
    payload = struct.unpack_from("<I", header, 7)[0] if flags & 0x8000 else 0
    if block_type in (0x74, 0x7A) and flags & 0x100:
        payload += struct.unpack_from("<I", header, 32)[0] << 32
    return block_type, flags, at + length + payload


def rar_index(path: Path) -> int | None:
    """One-based position, only when the archive actually declares a volume."""
    try:
        with path.open("rb") as f:
            if f.read(8) == RAR + b"\x01\x00":
                block, data, _ = _rar5_block(f, 8)
                flags, pos = _vint(data, 0)
                if block == 1 and flags & 1:
                    return 1 + (_vint(data, pos)[0] if flags & 2 else 0)
                return None
            block, flags, _ = _rar4_block(f, 7)
            if block != 0x73 or not flags & 1:
                return None
            if flags & 0x100:
                return 1
            if flags & 0x80:
                return None
            size = f.seek(0, 2)
            for length in (9, 13, 16, 20):
                if size < length + 20:
                    continue
                f.seek(size - length)
                data = f.read(length)
                crc, kind, flags, count = struct.unpack_from("<HBHH", data)
                pos = 7 + (4 if flags & 2 else 0)
                if (
                    kind == 0x7B
                    and flags & 8
                    and count == length == pos + 2 + (7 if flags & 4 else 0)
                    and zlib.crc32(data[2:]) & 65535 == crc
                ):
                    return struct.unpack_from("<H", data, pos)[0] + 1
    except (struct.error, ValueError):
        pass
    return None


def standalone(path: Path, header: bytes, size: int) -> bool:
    """A standalone archive can share a basename with unrelated split sets."""
    kind = kind_of(header)
    if not kind:
        return False
    if kind == "7z":
        return seven_size(header) == size
    if kind not in ("rar", "zip"):
        return True
    try:
        with path.open("rb") as f:
            if kind == "zip":
                record = zip_end(f, size)
                return bool(record and not record.disk and record.size == size)
            if header.startswith(RAR + b"\x01\x00"):
                block, data, _ = _rar5_block(f, 8)
                return block == 1 and not (_vint(data, 0)[0] & 1)
            block, flags, _ = _rar4_block(f, 7)
            return block == 0x73 and not (flags & 1)
    except (OSError, struct.error, ValueError):
        return False


def _rar_end(f: BinaryIO, start: int, size: int, check: Callable[[], None]) -> int | None:
    """Follow checked header lengths, never search compressed bytes for a terminator."""
    f.seek(start)
    signature = f.read(8)
    v5 = signature == RAR + b"\x01\x00"
    if not v5 and not signature.startswith(RAR + b"\x00"):
        return None
    pos = start + (8 if v5 else 7)
    for i in range(100_004):
        if i % 128 == 0:
            check()
        if pos >= size:
            return None
        try:
            if v5:
                kind, _, pos = _rar5_block(f, pos)
                if i == 0 and kind not in (1, 4):
                    return None
                encrypted, last = kind == 4, kind == 5
            else:
                kind, flags, pos = _rar4_block(f, pos)
                if i == 0 and kind != 0x73:
                    return None
                encrypted, last = i == 0 and flags & 0x80, kind == 0x7B
        except (struct.error, ValueError):
            return None
        if pos > size:
            return None
        if encrypted:
            # End record is also encrypted. Let the engine verify the whole remainder.
            return size
        if last:
            return pos
    return None


def _matches(data: bytes, marker: bytes):
    start = 0
    while (i := data.find(marker, start)) >= 0:
        yield i, marker
        start = i + len(marker)


def find_embedded(path: Path, size: int, check: Callable[[], None]) -> tuple[str, int, int] | None:
    # A ZIP may itself contain a stored RAR or 7z. Search only before that ZIP.
    with path.open("rb") as reader, path.open("rb") as probe:
        zip_start = _zip_offset(probe, size)
        stop = zip_start or size
        carry = b""
        pos = 0
        while pos < stop:
            check()
            chunk = reader.read(min(stop - pos, CHUNK))
            if not chunk:
                raise OSError("读取附加包时原件发生变化")
            data = carry + chunk
            for index, marker in merge(_matches(data, RAR), _matches(data, SEVEN)):
                check()
                at = pos - len(carry) + index
                if at <= 0:
                    continue
                if marker == SEVEN:
                    probe.seek(at)
                    length = seven_size(probe.read(32))
                    if length and at + length <= size:
                        return "7z", at, length
                else:
                    end = _rar_end(probe, at, size, check)
                    if end:
                        return "rar", at, end - at
            pos += len(chunk)
            carry = data[-5:]
        if zip_start:
            return "zip", zip_start, size - zip_start
    return None
