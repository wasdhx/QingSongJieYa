import Foundation

struct ArchiveError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

let files = FileManager.default
extension URL {
    var name: String { lastPathComponent }
    var parent: URL { deletingLastPathComponent() }
    var ext: String { pathExtension.lowercased() }
    var kind: FileAttributeType? { (try? files.attributesOfItem(atPath: path)[.type]) as? FileAttributeType }
    var exists: Bool { kind != nil }
    func child(_ name: String) -> URL { appendingPathComponent(name) }
    func makeDir() throws {
        try files.createDirectory(at: self, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
    }
    func contents() throws -> [URL] {
        try files.contentsOfDirectory(atPath: path).map { child($0) }
    }
}
func nameKey(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
func visibleItems(_ url: URL) throws -> [URL] {
    try url.contents().filter { $0.name != ".DS_Store" }
}

struct VolumeGroup {
    var first: URL
    var pieces: [URL]
    var normalized: [String]
    var title: String
    var problem: String?
    var inferred = false
    var uncertain: [Int] = []
    // Keep the engine entry point and stable batch ID independent of the
    // volume selected in Finder. The selection travels with a retry group.
    var selectedPiece: URL?
    var source: URL { selectedPiece ?? first }
    var split: Bool { pieces.count > 1 || problem != nil }
    var key: String { first.path }
    var display: String { source.name }
    var folderCount: Int { Set(pieces.map { $0.parent.path }).count }
    var directory: URL {
        var common = first.parent
        for piece in pieces {
            let path = piece.parent.path
            while common.path != "/" && path != common.path && !path.hasPrefix(common.path + "/") {
                let next = common.parent
                if common.path == next.path { break }
                common = next
            }
        }
        return common
    }
    var needsStaging: Bool {
        folderCount > 1 || zip(pieces, normalized).contains { $0.name != $1 }
    }
    func staged(in scratch: URL, cancel: () -> Bool, check: () throws -> Void = {}, space: DiskSpace = DiskSpace()) throws -> URL {
        if let problem { throw ArchiveError(problem) }
        guard needsStaging else { return first }
        let folder = scratch.child(UUID().uuidString)
        try folder.makeDir()
        for (input,name) in zip(pieces,normalized) {
            if cancel() { throw CancellationError() }
            let target = folder.child(name)
            guard input.kind == .typeRegular, !name.contains("/"), !target.exists else {
                throw ArchiveError("分卷已变动或卷号重复，请重新选择。")
            }
            // Copy-on-write on APFS. Across disks and on exFAT copy in cancellable blocks.
            #if os(macOS)
            if clonefile(input.path, target.path, 0) == 0 { continue }
            #endif
            let size = (try files.attributesOfItem(atPath:input.path)[.size] as? NSNumber)?.int64Value ?? 0
            try space.check(folder,reserving:size)
            try ArchiveScan.slice(input,from:0,to:target,cancelled:cancel,check:check)
        }
        return folder.child(normalized[0])
    }
}

enum Volumes {
    private static let instruction = #"(?:请?删除(?:这几个字|我|此处|这里|后缀)?|去掉|删掉|去除|改后缀|删|移除)"#
    private static let suffix = try! NSRegularExpression(pattern: "(?:[ ._()（）-]*" + instruction + "[ ._()（）-]*)+$")
    private static let numeric = try! NSRegularExpression(pattern:
        #"(?i)^(.+)\.(?:\#(instruction)[ ._()（）-]*)?(7z|zip|rar)(?:[ ._()（）-]*\#(instruction)[ ._()（）-]*|\.)?([0-9]{2,5})(?![0-9])(.*)$"#)
    private static let bare = try! NSRegularExpression(pattern: #"^(.+)\.([0-9]{3,5})(?![0-9])(.*)$"#)
    private static let part = try! NSRegularExpression(pattern: #"(?i)^(.+)\.part([0-9]{1,5})(?![0-9])(?:\.rar)?(.*)$"#)
    private static let letter = try! NSRegularExpression(pattern: #"(?i)^(.+)\.([zr])([0-9]{2,4})(?![0-9])(.*)$"#)
    private static let noisyNumber = try! NSRegularExpression(pattern: #"(?i)^(.+?)\.(7z|zip|rar)[^0-9]{1,24}([0-9]{2,5})(?![0-9]).*$"#)
    private static let noisyEnd = try! NSRegularExpression(pattern: #"(?i)^(.+)\.(zip|rar)(?:[^0-9].*)?$"#)
    private static let titleNumber = try! NSRegularExpression(pattern:
        #"(?i)^(?:[0-9]+|(?:s|e|ep)[0-9]+(?:e[0-9]+)?|第?[0-9零一二三四五六七八九十]+[季集部期话話])$"#)
    static let known: Set<String> = ["zip","rar","7z","tar","tgz","gz","bz2","xz","txz","tbz","tbz2","zst","zipx"]
    private static let containers: Set<String> = ["xlsx","pptx","docx","docm","xlsm","pptm","odt","ods","odp","epub","apk","jar","ipa","pages","numbers","key","app","dmg","pkg","cbz","cbr","xpi","vsix","usdz","war","whl"]
    private static let carriers: Set<String> = ["mp4","m4v","mov","mkv","avi","wmv","webm","mp3","jpg","jpeg","png","gif","webp","pdf","bin","dat","exe"]
    private static func groups(_ re:NSRegularExpression, _ s:String) -> [String]? {
        let n = s as NSString
        guard let hit = re.firstMatch(in: s, range: NSRange(location:0,length:n.length)) else { return nil }
        return (1..<hit.numberOfRanges).map { i in
            hit.range(at:i).location == NSNotFound ? "" : n.substring(with: hit.range(at:i))
        }
    }
    static func isCarrier(_ f: URL) -> Bool { carriers.contains(f.ext) }

    // Strip one archive extension, including compound tar extensions. For
    // renamed files, require a header, a carrier or a verified set of pieces.
    // A trailing year or episode number can be part of an extensionless name.
    static func stem(_ url: URL, inferred: Bool = false) -> String {
        // Work on the literal component. Deleting a disguised, non-ASCII
        // extension from the full file URL can yield an empty last component.
        let original = url.name as NSString
        let ext = original.pathExtension.lowercased()
        guard !ext.isEmpty else { return url.name }
        var archive = original
        if !known.contains(ext) {
            guard groups(titleNumber, ext) == nil,
                  inferred || isCarrier(url) || ArchiveScan.header(url) != nil else { return url.name }
            archive = original.deletingPathExtension as NSString
            if !known.contains(archive.pathExtension.lowercased()) { return archive as String }
        }
        let base = archive.deletingPathExtension as NSString
        if base.pathExtension.lowercased() == "tar" && ["gz","bz2","xz","zst"].contains(archive.pathExtension.lowercased()) {
            return base.deletingPathExtension
        }
        return base as String
    }

    static func plain(_ url: URL, problem:String? = nil) -> VolumeGroup {
        // An explicit but unusable input may even be a pipe. Never open it.
        let title = problem == nil ? stem(url) : url.name
        return VolumeGroup(first:url,pieces:[url],normalized:[url.name],title:title,problem:problem)
    }
    struct Piece {
        var file: URL
        var name: String
        var index: Int
        var base: String
        var form: String
        var width: Int
        var family: String { nameKey(base) + "/" + form }
        var final: Bool = false
        var loose = false
    }
    private static func parse(_ f: URL) -> Piece? {
        let n = suffix.stringByReplacingMatches(in:f.name,range:NSRange(f.name.startIndex...,in:f.name),withTemplate:"")
        // For "Show.Part02.7z.001", Part02 belongs to the title. Prefer the
        // rightmost marker when an earlier one would swallow it as noise.
        let parts = groups(part,n)
        if let a = groups(numeric,n), let i = Int(a[2]), a[0].count > (parts?.first?.count ?? 0) {
            return Piece(file:f,name:n,index:i,base:a[0],form:"num."+a[1].lowercased(),width:a[2].count,loose:!a[3].isEmpty)
        }
        if let a = parts, let i = Int(a[1]) {
            return Piece(file:f,name:n,index:i,base:a[0],form:"part",width:a[1].count,loose:!a[2].isEmpty)
        }
        if let a = groups(noisyNumber,n), let i = Int(a[2]) {
            return Piece(file:f,name:n,index:i,base:a[0],form:"num."+a[1].lowercased(),width:a[2].count,loose:true)
        }
        if let a = groups(letter,n), let i = Int(a[2]) {
            return Piece(file:f,name:n,index:i,base:a[0],form:a[1].lowercased(),width:a[2].count,loose:!a[3].isEmpty)
        }
        if let a = groups(noisyEnd,n) {
            return Piece(file:f,name:n,index:-1,base:a[0],form:a[1].lowercased()=="zip" ? "z":"r",width:2,final:true)
        }
        if !known.contains(f.ext), let a = groups(bare,n), let i = Int(a[1]) {
            return Piece(file:f,name:n,index:i,base:a[0],form:"num",width:a[1].count,loose:!a[2].isEmpty)
        }
        return nil
    }

    private static func assemble(_ group:[Piece], explicit:Set<String>) -> VolumeGroup? {
        let pp = group.sorted { $0.index < $1.index }
        guard let first = pp.first, pp.contains(where:{ !$0.final }) else { return nil }
        if pp.count == 1 && first.loose { return nil }
        // An independent archive named e.g. 旅行.2026 has its own header.
        // A continuation such as .002 without a header must still flag a missing .001.
        if first.form == "num" {
            let hasHeader = pp.contains { ArchiveScan.header($0.file) != nil }
            if hasHeader && first.index > 1 { return nil }
            if !hasHeader && (first.loose || !pp.contains(where:{ explicit.contains($0.file.path) })) { return nil }
        } else if pp.allSatisfy(\.loose) && !pp.contains(where:{ explicit.contains($0.file.path) }) &&
                    !pp.contains(where:{ ArchiveScan.header($0.file) != nil }) {
            // Do not turn numbered photos and other unrelated data into volume jobs.
            return nil
        }
        var error: String?
        let numbered = pp.filter{!$0.final}
        let expected = first.form == "r" ? 0 : 1
        let end = first.form == "z" ? ".zip" : ".rar"
        if ["r","z"].contains(first.form) && !first.final { error = "缺少主文件 \(first.base)\(end)" }
        if Set(pp.map(\.index)).count != pp.count { error = "同名分卷有重复卷号，无法确定归属，请分别选择对应的文件夹。" }
        if error == nil {
            for (j,p) in numbered.enumerated() where p.index != j + expected {
                let missing=String(format: "%0*d",p.width,j+expected)
                let suffix = first.form == "part" ? ".part\(missing).rar" :
                    (first.form.hasPrefix("num") ? String(first.form.dropFirst(3))+"."+missing : "."+first.form+missing)
                error="缺少分卷 \(first.base)\(suffix)"
                break
            }
        }
        let names=pp.map { p -> String in
            let width = p.form.hasPrefix("num") ? max(3, first.width) : first.width
            let num=String(format:"%0*d", width, p.index)
            if p.final { return first.base+end }
            if p.form=="part" { return first.base+".part"+num+".rar" }
            if p.form.hasPrefix("num") { return first.base+String(p.form.dropFirst(3))+"."+num }
            return first.base+"."+first.form+num
        }
        return VolumeGroup(first:first.file,pieces:pp.map(\.file),normalized:names,title:first.base,problem:error)
    }

    // Start with all selected inputs, including any explicit file that was
    // also reached through a folder. Never search an unselected sibling folder.
    static func collect(_ items:[URL], direct:[URL] = [], deep:Bool, cross:Bool, cancel:()->Bool) throws -> [VolumeGroup] {
        let order = Dictionary(direct.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: min)
        let explicit = Set(order.keys)
        var seen = Set<String>()
        let selected = (items+direct).filter { seen.insert($0.path).inserted }
        var candidates = [Piece]()
        var result = [VolumeGroup]()
        for (parent,chosen) in Dictionary(grouping:selected,by:{$0.parent.path}) {
            if cancel() { throw CancellationError() }
            let wanted = Set(chosen.filter { explicit.contains($0.path) }.compactMap(parse).map { nameKey($0.base) })
            var local = chosen.compactMap(parse)
            if !wanted.isEmpty, let siblings = try? URL(fileURLWithPath:parent).contents() {
                for s in siblings where !seen.contains(s.path) {
                    if let part = parse(s), wanted.contains(nameKey(part.base)) {
                        local.append(part)
                        seen.insert(s.path)
                    }
                }
            }
            candidates += local.filter { $0.file.kind == .typeRegular }
        }
        func scope(_ p:Piece) -> String { cross ? "" : p.file.parent.path + "/" }
        let ends = Set(candidates.filter { $0.final && $0.form == "z" }.map { scope($0) + nameKey($0.base) })
        for i in candidates.indices where candidates[i].form == "num.zip" && candidates[i].width == 2 {
            let item = candidates[i]
            if ends.contains(scope(item) + nameKey(item.base)) { candidates[i].form = "z" }
        }
        var accounted = Set<String>()
        let wanted = Set(selected.map(\.path))
        for (_,family) in Dictionary(grouping:candidates,by:{scope($0)+$0.family}) {
            if cancel() { throw CancellationError() }
            guard family.contains(where:{ !$0.final }) else { continue }
            let byFolder = Dictionary(grouping:family,by:{ $0.file.parent.path })
            // Preserve complete local sets even when every folder uses the same title.
            let separate = byFolder.count > 1 && byFolder.values.allSatisfy { pieces in
                guard pieces.count > 1, let g = assemble(pieces,explicit:explicit) else { return false }
                return g.problem == nil
            }
            for these in (separate ? Array(byFolder.values) : [family]) {
                guard these.contains(where:{wanted.contains($0.file.path)}),
                      let group = assemble(these,explicit:explicit) else { continue }
                result.append(group)
                accounted.formUnion(group.pieces.map(\.path))
            }
        }
        if cross {
            let remaining = selected.filter { !accounted.contains($0.path) && $0.kind == .typeRegular && !containers.contains($0.ext) }
            // A possible shared stem is only a hint until detect verifies the set.
            for (_,peers) in Dictionary(grouping:remaining,by:{nameKey(stem($0,inferred:true))}) where peers.count > 1 {
                if cancel() { throw CancellationError() }
                if let group = try UnmarkedVolumes.detect(peers,cancel:cancel) {
                    result.append(group)
                    accounted.formUnion(group.pieces.map(\.path))
                }
            }
        }
        for f in selected where !accounted.contains(f.path) {
            if cancel() { throw CancellationError() }
            guard f.kind == .typeRegular else {
                if explicit.contains(f.path) { result.append(plain(f,problem:"文件不存在，或不是普通文件")) }
                continue
            }
            if explicit.contains(f.path) || (!containers.contains(f.ext) && (known.contains(f.ext) || ArchiveScan.header(f) != nil || (deep && isCarrier(f)))) {
                result.append(plain(f))
            }
        }
        if !order.isEmpty {
            for i in result.indices where result[i].pieces.count > 1 {
                if let index = result[i].pieces.compactMap({ order[$0.path] }).min() {
                    result[i].selectedPiece = direct[index]
                }
            }
        }
        return result.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
    }
}
