import Foundation

/// Detection is independent of the filename. The caller verifies a candidate
/// with the archive engine before putting anything into the output folder.
enum ArchiveScan {
    enum Kind: String { case rar, zip, seven = "7z", other }
    struct Hit {
        let offset: UInt64
        let kind: Kind
    }

    private static let rar = Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07])
    private static let seven = Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])
    private static let chunk = 4 * 1024 * 1024

    // On macOS FileHandle and Data may leave autoreleased buffers alive until
    // the work item ends. Drain those buffers after each block, even on error.
    private static func withBlock<T>(_ body: () throws -> T) rethrows -> T {
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: body)
        #else
        return try body()
        #endif
    }

    static func header(_ file: URL) -> Kind? {
        guard let input = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? input.close() }
        guard let bytes = try? input.read(upToCount: 512), bytes.count >= 4 else { return nil }
        if bytes.starts(with: rar) && (bytes[6...].starts(with: [0]) || bytes[6...].starts(with: [1, 0])) { return .rar }
        if bytes.starts(with: seven) { return .seven }
        if bytes.starts(with: [0x50, 0x4B, 3, 4]) || bytes.starts(with: [0x50, 0x4B, 5, 6]) ||
            bytes.starts(with: [0x50, 0x4B, 7, 8]) { return .zip }
        if bytes.starts(with: [0x1F, 0x8B, 8]) || bytes.starts(with: [0x42, 0x5A, 0x68]) ||
            bytes.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) ||
            (bytes.count >= 262 && bytes[257..<262].elementsEqual("ustar".utf8)) { return .other }
        return nil
    }

    /// Use an independent handle for header checks so probing a match never
    /// disturbs the sequential reader. Retain five bytes across block edges.
    static func embedded(_ file: URL, cancelled: () -> Bool, progress: (Double) -> Void) throws -> [Hit] {
        if cancelled() { throw CancellationError() }
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        let probe = try FileHandle(forReadingFrom: file)
        defer { try? probe.close() }
        let length = try probe.seekToEnd()
        guard length > 12 else { return [] }
        var hits: [Hit] = []
        let zip = try zipRecord(in: probe, size: length)?.offset
        // A ZIP's inner entries may themselves contain archives. Stop at the
        // outer ZIP unless an earlier verified RAR or 7z wraps that ZIP.
        let limit = zip ?? length
        var base: UInt64 = 0
        var carry = Data()
        while base < limit && hits.count < 8 {
            if cancelled() { throw CancellationError() }
            try withBlock {
                guard let block = try source.read(upToCount: Int(min(UInt64(chunk), limit - base))),
                      !block.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                var data = carry
                data.append(block)
                let start = base - UInt64(carry.count)
                let available = 8 - hits.count
                for (marker, kind) in [(rar, Kind.rar), (seven, Kind.seven)] {
                    var pos = 0
                    var found = 0
                    while pos < data.count, found < available,
                          let range = data.range(of: marker, in: pos..<data.count) {
                        if cancelled() { throw CancellationError() }
                        let position = start + UInt64(range.lowerBound)
                        if position > 0, try validHeader(kind, at: position, in: probe, size: length) {
                            hits.append(Hit(offset: position, kind: kind))
                            found += 1
                        }
                        pos = range.upperBound
                    }
                }
                base += UInt64(block.count)
                carry = Data(data.suffix(5))
            }
            progress(Double(base) / Double(limit))
        }
        if let zip, zip > 0 { hits.append(Hit(offset: zip, kind: .zip)) }
        return Array(hits.sorted { $0.offset < $1.offset }.prefix(8))
    }

    /// A failed or cancelled copy removes only the newly created temporary
    /// file. The original is opened read-only and is never renamed.
    static func slice(_ file: URL, from offset: UInt64, to output: URL, cancelled: () -> Bool, check: () throws -> Void = {}) throws {
        if cancelled() { throw CancellationError() }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let length = try input.seekToEnd()
        guard offset < length else { throw CocoaError(.fileReadCorruptFile) }
        try input.seek(toOffset: offset)
        try Data().write(to: output, options: .withoutOverwriting)
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: output) } }
        let target = try FileHandle(forWritingTo: output)
        defer { if !complete { try? target.close() } }
        var remaining = length - offset
        while remaining > 0 {
            try check()
            if cancelled() { throw CancellationError() }
            try withBlock {
                guard let block = try input.read(upToCount: Int(min(UInt64(chunk), remaining))),
                      !block.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                try target.write(contentsOf: block)
                remaining -= UInt64(block.count)
            }
        }
        try target.close()
        complete = true
    }

    private static func bytes(_ input: FileHandle, at offset: UInt64, count: Int) throws -> [UInt8] {
        try input.seek(toOffset: offset)
        return Array(try input.read(upToCount: count) ?? Data())
    }

    private static func little(_ bytes: [UInt8], _ start: Int, _ count: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<count { value |= UInt64(bytes[start + i]) << (8 * i) }
        return value
    }

    /// Derive the prefix from ZIP directory offsets, never from a short PK
    /// match inside the video. ZIP64 stores the relative offset in its locator.
    private static func zipRecord(in input: FileHandle, size: UInt64) throws -> (offset:UInt64,comment:Data)? {
        guard size >= 22 else { return nil }
        let start = size - min(size, 65535 + 22 + 20 + 1024)
        let tail = try bytes(input, at: start, count: Int(size - start))
        guard tail.count >= 22 else { return nil }
        for i in stride(from: tail.count - 22, through: 0, by: -1) where tail[i] == 0x50 {
            guard little(tail, i, 4) == 0x06054B50,
                  i + 22 + Int(little(tail, i + 20, 2)) == tail.count else { continue }
            var end = start + UInt64(i)
            var directorySize = little(tail, i + 12, 4)
            var relative = little(tail, i + 16, 4)
            if i >= 76 && little(tail, i - 20, 4) == 0x07064B50 {
                guard let record = stride(from: i - 76, through: max(0, i - 1044), by: -1).first(where: {
                    little(tail, $0, 4) == 0x06064B50 && little(tail, $0 + 4, 8) == UInt64(i - $0 - 32)
                }) else { continue }
                end = start + UInt64(record)
                directorySize = little(tail, record + 40, 8)
                relative = little(tail, record + 48, 8)
            }
            guard directorySize >= 46, directorySize <= end, relative <= end - directorySize else { continue }
            let directory = end - directorySize
            let prefix = directory - relative
            let central = try bytes(input, at: directory, count: 4)
            guard central == [0x50, 0x4B, 1, 2] else { continue }
            let first = try bytes(input, at: prefix, count: 4)
            if first == [0x50, 0x4B, 3, 4] { return (prefix,Data(tail.dropFirst(i + 22))) }
        }
        return nil
    }

    // Read only the archive-level field pointed to by a verified ZIP end
    // record. An entry comment is never an instruction or password source.
    static func commentPassword(_ file: URL) -> String? {
        guard let input = try? FileHandle(forReadingFrom:file) else { return nil }
        defer { try? input.close() }
        guard let size = try? input.seekToEnd(),
              let record = try? zipRecord(in:input,size:size), !record.comment.isEmpty,
              let comment = String(data:record.comment,encoding:.utf8) else { return nil }
        var hint = FilenamePassword()
        for line in comment.split(whereSeparator:\.isNewline) {
            let text = String(line)
            if FilenamePassword.hasLabel(text) {
                if text.range(of:#"(?i)(密码|口令|解压码|password|pwd).+(密码|口令|解压码|password|pwd)\s*[:：=＝]"#,
                              options:.regularExpression) != nil { return nil }
                hint.read(text)
            }
        }
        return hint.value
    }

    private static func validHeader(_ kind: Kind, at offset: UInt64, in file: FileHandle, size: UInt64) throws -> Bool {
        let head = try bytes(file, at: offset, count: 32)
        guard head.count >= 16 else { return false }
        if kind == .seven {
            guard size - offset >= 32, head.count == 32, head[6] == 0,
                  little(head, 8, 4) == crc(head[12..<32]) else { return false }
            let remaining = size - offset - 32
            let next = little(head, 12, 8)
            return next <= remaining && little(head, 20, 8) <= remaining - next
        }
        if head[6] == 0 { // RAR 4.x main header
            guard head[9] == 0x73 else { return false }
            let count = Int(little(head, 12, 2))
            guard count >= 13 else { return false }
            let block = try bytes(file, at: offset + 7, count: count)
            return block.count == count && (crc(block.dropFirst(2)) & 0xFFFF) == little(head, 7, 2)
        }
        guard head[6] == 1, head[7] == 0 else { return false }
        // RAR 5.x main header or archive encryption header.
        var length = 0
        for i in 12...14 {
            length |= Int(head[i] & 0x7F) << (7 * (i - 12))
            if head[i] & 0x80 != 0 { continue }
            guard length >= 3, head[i + 1] == 1 || head[i + 1] == 4 else { return false }
            let count = i - 11 + length
            let block = try bytes(file, at: offset + 12, count: count)
            return block.count == count && crc(block[...]) == little(head, 8, 4)
        }
        return false
    }

    private static func crc(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        var crc = UInt32.max
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xEDB88320 : 0) }
        }
        return UInt64(~crc)
    }
}
