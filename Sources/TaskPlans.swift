import Foundation

struct ArchivePreview {
    let item: BatchItem
    let inventory: Inventory
    let rows: [PreviewRow]
    init(item: BatchItem, inventory: Inventory, check: () throws -> Void) throws {
        self.item = item
        self.inventory = inventory
        self.rows = try PreviewRow.build(inventory.entries,check:check)
    }

    func plan(_ selected: Set<ArchiveEntry>) throws -> BatchItem {
        _ = try inventory.selecting(selected)
        var result = item
        result.selection = selected
        result.protectReason = "只解压所选内容，保留原件"
        return result
    }
}

/// Follow only paths in this job, including moves to temporary holding
/// folders. No search through the user's destination or sibling results.
struct InnerFailure: Identifiable {
    let id = UUID()
    private(set) var group: VolumeGroup
    let reason: String
    let level: Int
    let parents: [URL]
    private var originals: [ino_t?]
    private(set) var stamp: SourceTrash?
    private(set) var stem = ""

    init(_ group: VolumeGroup, reason: String, level: Int, parents: [URL]) {
        self.group = group
        self.reason = reason
        self.level = level
        self.parents = parents
        originals = group.pieces.map(Self.inode)
    }
    private static func inode(_ url: URL) -> ino_t? {
        var info = stat()
        guard lstat(url.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return info.st_ino
    }
    mutating func relocate(_ from: URL, _ to: URL) {
        func updated(_ path: URL) -> URL {
            if path.path == from.path { return to }
            guard path.path.hasPrefix(from.path + "/") else { return path }
            return to.child(String(path.path.dropFirst(from.path.count + 1)))
        }
        group.pieces = group.pieces.map(updated)
        group.first = updated(group.first)
        group.selectedPiece = group.selectedPiece.map(updated)
    }
    mutating func freeze(stem: String) {
        self.stem = stem
        guard !originals.contains(nil), originals == group.pieces.map(Self.inode),
              group.problem == nil else { return }
        stamp = try? SourceTrash(group.pieces)
    }
    func plan() throws -> BatchItem {
        guard let stamp, (try? stamp.verify()) != nil else {
            throw ArchiveError("内包已移动、被替换、不可访问或缺卷，请重新选择完整的文件。")
        }
        return BatchItem(group:group,stamp:stamp,protectReason:"继续内层时保留原件",
                         outerName:stem,sourceParents:parents)
    }
}

struct PackingSummary {
    var files = 0
    var directories = 0
    var bytes: Int64 = 0
    var skipped = 0
    var outputBytes: Int64 = 0
}

/// Stage 2 only collects input metadata. Do not route ordinary files
/// through archive discovery, password lookup or source recycling.
final class PackingPreparation {
    let runner = Runner(bin:Bundle.main.bundleURL)
    func run(_ inputs: [URL]) throws -> PackingSummary {
        var summary = PackingSummary()
        var seen = Set<String>()
        for (index,input) in inputs.enumerated() {
            runner.progressState.begin(index+1,of:inputs.count,file:input.name)
            runner.progressState.phase("统计压缩内容")
            var stack = [input]
            while let url = stack.popLast() {
                try runner.check()
                guard seen.insert(url.path).inserted else { continue }
                guard seen.count <= 150_000 else { throw ArchiveError("项目过多，请分批添加。") }
                let attrs = try files.attributesOfItem(atPath:url.path)
                switch attrs[.type] as? FileAttributeType {
                case .typeDirectory:
                    summary.directories += 1
                    stack += try url.contents()
                case .typeRegular:
                    guard let size = (attrs[.size] as? NSNumber)?.int64Value,
                          size >= 0, size <= Int64.max - summary.bytes else { throw ArchiveError("无法统计文件大小。") }
                    summary.files += 1
                    summary.bytes += size
                    runner.progressState.sample(bytes:summary.bytes)
                default: summary.skipped += 1
                }
            }
        }
        try runner.check()
        return summary
    }
}

/// ZIPs often omit directory records. Group by path components so the
/// picker can still select a complete folder in one click.
struct PreviewRow: Identifiable {
    let path: String
    let directory: Bool
    var index: Int?
    var id: String { index.map { "entry-\($0)" } ?? "folder-" + path }
    var members = IndexSet()

    static func build(_ entries: [ArchiveEntry],check: () throws -> Void) throws -> [PreviewRow] {
        var rows = [String:PreviewRow]()
        var duplicates = [PreviewRow]()
        var pathBytes = 0
        func limit(_ path: String) throws {
            pathBytes += path.utf8.count
            if rows.count >= 150_000 || pathBytes > 64 * 1024 * 1024 {
                throw ArchiveError("预览所需的目录清单过大，请改用整包解压。")
            }
        }
        for (index,entry) in entries.enumerated() {
            if index % 128 == 0 { try check() }
            let key = entry.path
            if rows[key]?.index != nil {
                duplicates.append(PreviewRow(path:key,directory:entry.directory,index:index,members:IndexSet(integer:index)))
                continue
            }
            if rows[key] == nil { try limit(key) }
            rows[key,default:PreviewRow(path:key,directory:entry.directory)].index = index
            rows[key]?.members.insert(index)
            var prefix = key[...]
            while let slash = prefix.lastIndex(of:"/") {
                prefix = prefix[..<slash]
                let folder = String(prefix)
                if rows[folder] == nil { try limit(folder) }
                rows[folder,default:PreviewRow(path:folder,directory:true)].members.insert(index)
            }
        }
        let sorted = (Array(rows.values) + duplicates).sorted { $0.path < $1.path }
        try check()
        return sorted
    }
}
