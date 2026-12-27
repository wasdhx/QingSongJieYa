import Foundation

/// A one-based position in a RAR set. A position alone does not identify
/// which set a file belongs to. Never infer it from the filename here.
enum VolumeMetadata {
    static func rarIndex(_ url: URL) -> Int? {
        guard url.isFileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let input = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? input.close() }
        do {
            guard let data = try input.read(upToCount: 20), data.count >= 16,
                  data.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) else { return nil }
            let head = Array(data)
            if head[6] == 1 && head[7] == 0 { return try rar5(head, input) }
            if head[6] == 0 { return try rar4(head, input) }
        } catch { return nil }
        return nil
    }

    // RAR5 main header. Encrypted headers start with a different block type.
    // https://www.rarlab.com/technote.htm
    private static func rar5(_ prefix: [UInt8], _ input: FileHandle) throws -> Int? {
        var bytes = prefix
        var position = 12
        guard let length = vint(bytes, &position, limit: 3), (3...65536).contains(length) else { return nil }
        let end = position + length
        if end > bytes.count {
            guard let rest = try input.read(upToCount: end - bytes.count),
                  rest.count == end - bytes.count else { return nil }
            bytes.append(contentsOf: rest)
        } else {
            bytes.removeSubrange(end...)
        }
        let checksum = word(bytes, 8) | word(bytes, 10) << 16
        guard crc(bytes[12...]) == checksum, vint(bytes, &position) == 1,
              let flags = vint(bytes, &position), flags & ~0x05 == 0 else { return nil }
        var extra = 0
        if flags & 1 != 0 {
            guard let count = vint(bytes, &position), count <= end - position else { return nil }
            extra = count
        }
        guard let archive = vint(bytes, &position), archive & 1 != 0, archive & ~0x1F == 0 else { return nil }
        var index = 1
        if archive & 2 != 0 {
            // For the first volume the number is omitted. The second stores 1.
            guard let number = vint(bytes, &position), number > 0 else { return nil }
            index = number + 1
        }
        return end - position == extra ? index : nil
    }

    // Only small unsigned fields are used here. Reject integers too large
    // for these fields before any arithmetic on offsets or volume numbers.
    private static func vint(_ bytes: [UInt8], _ pos: inout Int, limit: Int = 10) -> Int? {
        var value: UInt64 = 0
        for i in 0..<limit {
            guard pos < bytes.count else { return nil }
            let byte = bytes[pos]
            pos += 1
            guard i < 5 || byte & 0x7F == 0 else { return nil }
            value |= UInt64(byte & 0x7F) << (7 * i)
            if byte & 0x80 == 0 { return value < UInt32.max ? Int(value) : nil }
        }
        return nil
    }

    private static func rar4(_ head: [UInt8], _ input: FileHandle) throws -> Int? {
        guard head.count == 20, head[9] == 0x73, word(head, 12) == 13,
              crc(head[9...]) & 0xFFFF == word(head, 7) else { return nil }
        let flags = word(head, 10)
        guard flags & 1 != 0 else { return nil }
        let first = flags & 0x100 != 0
        // The first-volume bit alone is conclusive. Later disks require
        // a readable, numbered ENDARC block with a valid header checksum.
        let fallback: Int? = first ? 1 : nil
        guard flags & 0x80 == 0 else { return fallback }
        let length = try input.seekToEnd()
        guard length >= 29 else { return fallback }
        let count = Int(min(20, length - 20))
        try input.seek(toOffset: length - UInt64(count))
        guard let data = try input.read(upToCount: count), data.count == count else { return nil }
        let tail = Array(data)
        for size in [9, 13, 16, 20] where size <= count {
            let start = count - size
            guard tail[start + 2] == 0x7B, word(tail, start + 5) == size else { continue }
            let endFlags = word(tail, start + 3)
            let dataCRC = endFlags & 2 != 0 ? 4 : 0
            let reserved = endFlags & 4 != 0 ? 7 : 0
            guard endFlags & 8 != 0, endFlags & ~0x400F == 0,
                  size == 9 + dataCRC + reserved,
                  crc(tail[(start + 2)...]) & 0xFFFF == word(tail, start) else { continue }
            let number = word(tail, start + 7 + dataCRC)
            guard !first || number == 0 else { return nil }
            return number + 1
        }
        return fallback
    }

    private static func word(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
    }

    private static func crc(_ bytes: ArraySlice<UInt8>) -> Int {
        var value = UInt32.max
        for byte in bytes {
            value ^= UInt32(byte)
            for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 1 ? 0xEDB88320 : 0) }
        }
        return Int(~value)
    }
}
