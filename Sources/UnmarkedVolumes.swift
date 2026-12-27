import Foundation

/// Recovery of a missing extension is restricted to matching stems in different
/// folders. Require positive archive metadata before using any sibling files.
enum UnmarkedVolumes {
    private static func folderNumber(_ file: URL) -> Int? {
        let fields = file.parent.name.split { !$0.isNumber }
        guard fields.count == 1, let value = fields.first else { return nil }
        return Int(value)
    }

    private static func little(_ bytes: [UInt8], at: Int, length: Int) -> UInt64 {
        (0..<length).reduce(0) { $0 | (UInt64(bytes[at+$1]) << (8*$1)) }
    }

    private static func totalSeven(_ file:URL) -> UInt64? {
        guard let input = try? FileHandle(forReadingFrom:file) else { return nil }
        defer { try? input.close() }
        guard let data = try? input.read(upToCount:32), data.count == 32 else { return nil }
        let bytes = Array(data)
        let next = little(bytes,at:12,length:8)
        let size = little(bytes,at:20,length:8)
        guard next <= UInt64.max - 32, size <= UInt64.max - 32 - next else { return nil }
        return next + size + 32
    }

    private struct ZipEnd {
        let disk: Int
        let total: UInt64
    }
    private static func zipEnd(_ url:URL) -> ZipEnd? {
        guard let handle = try? FileHandle(forReadingFrom:url) else { return nil }
        defer { try? handle.close() }
        guard let n = try? handle.seekToEnd(), n >= 22 else { return nil }
        let amount = Int(min(n,65557))
        do { try handle.seek(toOffset:n-UInt64(amount)) } catch { return nil }
        guard let data = try? handle.read(upToCount:amount), data.count == amount else { return nil }
        let b = Array(data)
        for i in stride(from:amount-22,through:0,by:-1) where b[i] == 0x50 {
            if little(b,at:i,length:4) != 0x06054b50 || i + 22 + Int(little(b,at:i+20,length:2)) != amount { continue }
            let disk = Int(little(b,at:i+4,length:2))
            let size = little(b,at:i+12,length:4)
            let offset = little(b,at:i+16,length:4)
            return ZipEnd(disk:disk,total:size+offset+UInt64(amount-i))
        }
        return nil
    }

    static func detect(_ peers:[URL],cancel:()->Bool) throws -> VolumeGroup? {
        guard peers.count > 1, peers.count <= 1000, Set(peers.map { $0.parent.path }).count == peers.count else { return nil }
        let headers = peers.compactMap { url in ArchiveScan.header(url).map { (url, $0) } }
        if headers.count == peers.count && headers.allSatisfy({ $0.1 == .rar }) {
            let tuples = peers.compactMap { f in VolumeMetadata.rarIndex(f).map { ($0,f) } }.sorted { $0.0 < $1.0 }
            guard tuples.count == peers.count else { return nil }
            let files = tuples.map { $0.1 }
            let title = Volumes.stem(files[0], inferred:true)
            let names = (1...peers.count).map { String(format:"data.part%03d.rar",$0) }
            let error = tuples.map { $0.0 } == Array(1...tuples.count) ? nil : "RAR 分卷的内部卷号重复或不连续。"
            return VolumeGroup(first:files[0],pieces:files,normalized:names,title:title,problem:error,inferred:true)
        }
        guard headers.count == 1, let (head,kind) = headers.first, kind == .zip || kind == .seven else { return nil }
        var sizes = [URL:UInt64]()
        var total: UInt64 = 0
        for piece in peers {
            if cancel() { throw CancellationError() }
            guard let size = (try? files.attributesOfItem(atPath:piece.path)[.size]) as? NSNumber else { return nil }
            let bytes = size.uint64Value
            guard bytes > 0, bytes < UInt64.max - total else { return nil }
            total += bytes
            sizes[piece] = bytes
        }
        guard let volumeSize = sizes[head], volumeSize >= 32, sizes.values.filter({ $0 == volumeSize }).count >= peers.count-1 else {
            return nil
        }
        var tail = peers.first { sizes[$0] != volumeSize }
        var isDisks = false
        if kind == .seven {
            guard totalSeven(head) == total else { return nil }
        } else {
            var ends = [(URL,ZipEnd)]()
            for p in peers where p != head {
                if cancel() { throw CancellationError() }
                if let end = zipEnd(p) { ends.append((p,end)) }
            }
            guard ends.count == 1, let (last,end) = ends.first, tail == nil || tail == last else { return nil }
            tail = last
            isDisks = end.disk == peers.count-1
            guard isDisks || (end.disk == 0 && end.total == total) else { return nil }
        }
        let numbered = peers.sorted { (folderNumber($0) ?? 0) < (folderNumber($1) ?? 0) }
        let ordered = numbered.compactMap(folderNumber) == Array(1...peers.count) &&
            numbered.first == head && (tail == nil || numbered.last == tail)
        var unknown = [Int]()
        var logical = numbered
        var issue: String?
        if !ordered {
            let middle = peers.filter { $0 != head && $0 != tail }.sorted { $0.path < $1.path }
            logical = [head] + middle
            if let tail { logical.append(tail) }
            if middle.count > 1 {
                if middle.count <= 4 && total <= 256 * 1024 * 1024 {
                    unknown = Array(1...middle.count)
                } else {
                    issue = "没有足够的卷序信息。请按实际顺序给子文件夹编号 01、02、03… 后重试。"
                }
            }
        }
        let names: [String]
        if isDisks {
            logical.insert(logical.removeLast(),at:0)
            unknown = unknown.map { $0+1 }
            names = ["data.zip"] + (1..<peers.count).map { String(format:"data.z%02d",$0) }
        } else {
            names = (1...peers.count).map { "data." + kind.rawValue + String(format:".%03d",$0) }
        }
        let title = Volumes.stem(logical[0], inferred:true)
        return VolumeGroup(first:logical[0],pieces:logical,normalized:names,title:title,problem:issue,inferred:true,uncertain:unknown)
    }

    // Only rearrange private staging copies. Require exactly one ordering that
    // passes the archive engine's full data check. Never request passwords here.
    static func arrange(_ group: VolumeGroup, in folder: URL, test: (Int,Int) throws -> Bool) throws {
        let slots = group.uncertain.map { folder.child(group.normalized[$0]) }
        guard slots.count > 1 && slots.count <= 4 else { return }
        func orders(_ rest: [Int]) -> [[Int]] {
            if rest.count < 2 { return [rest] }
            return rest.flatMap { x in orders(rest.filter { $0 != x }).map { [x] + $0 } }
        }
        let choices = orders(Array(slots.indices))
        var current = Array(slots.indices)
        func apply(_ order: [Int]) throws {
            if order == current { return }
            let temporary = slots.map { _ in folder.child(UUID().uuidString) }
            for j in slots.indices { try files.moveItem(at:slots[j],to:temporary[current[j]]) }
            for j in slots.indices { try files.moveItem(at:temporary[order[j]],to:slots[j]) }
            current = order
        }
        var match: [Int]?
        for (i, order) in choices.enumerated() {
            try apply(order)
            if try test(i+1,choices.count) {
                if match != nil { throw ArchiveError("存在多种可用顺序，请按实际顺序给子文件夹编号 01、02、03…") }
                match = order
            }
        }
        guard let match else { throw ArchiveError("分卷校验未通过，请检查是否缺卷，或按真实顺序给各子文件夹编号。") }
        try apply(match)
    }
}
