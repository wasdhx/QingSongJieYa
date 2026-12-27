import Foundation

struct Options {
    var output: URL? = nil
    var deep = true
    var recursive = true
    var tidy = true
    var cross = true
    var subfolders = true
    var mergeSameName = true
    var filenamePassword = true
    var passwordNotes = true
    var filter = OutputFilter()
    var commentPassword = true
}

enum PasswordPrompt: Equatable {
    case initial, automaticFailed, manualFailed

    var message: String {
        switch self {
        case .initial: return "请输入解压密码"
        case .automaticFailed: return "已有密码不适用，请输入其他密码"
        case .manualFailed: return "密码错误，请重新输入"
        }
    }
}

enum AcceptedPassword {
    case saved(UUID)
    case manual(String)
}

struct Report {
    let source: URL
    let output: URL?
    var message: String
    var trashed = 0
    var warning = false
    var retryGroup: VolumeGroup?
    var cancelled = false
    var elapsed: TimeInterval = 0
    var engines = [String]()
    var inner = [InnerFailure]()
    var selection: Set<ArchiveEntry>?
    var selectionStamp: SourceTrash?
    var otherWarning = false
}

struct BatchItem: Identifiable {
    let group: VolumeGroup
    var stamp: SourceTrash?
    var attachment: ArchiveScan.Hit?
    var protectReason: String?
    var selection: Set<ArchiveEntry>?
    var outerName: String?
    var sourceParents: [URL]?
    var id: String { group.key }
    var canTrash: Bool { selection == nil && outerName == nil && stamp != nil && group.problem == nil && attachment == nil && protectReason == nil }
}

final class Unpacker {
    let tool: Runner
    private(set) var cancelledReports = [Report]()
    private var batchPassword: String?
    private let directoryPassword: ([URL]) -> UUID?
    private var sourceParents = [URL]()
    private var selection: Set<ArchiveEntry>?
    private var inner = [InnerFailure]()
    private var otherWarning = false
    private var targetVolume: URL?
    private var nextDiskCheck = 0.0
    private var filterActive: Bool { options.filter.enabled && selection == nil }
    private var progress: TaskProgress { tool.progressState }
    private func checkpoint() throws {
        try tool.check()
        let now = ProcessInfo.processInfo.systemUptime
        if let targetVolume, now >= nextDiskCheck {
            nextDiskCheck = now + 0.3
            try tool.space.check(targetVolume)
        }
    }
    private let options: Options
    private let status: (String, String, Double?) -> Void
    private let ask: (String, PasswordPrompt) -> String?
    private let autofill: () -> PasswordBook.Autofill
    private let accepted: (String, AcceptedPassword) -> Void
    private let rename: ((String, String) -> String?)?
    private let recycle: (([URL]) throws -> Int)?
    private var lastManualPassword: String?
    private var job = ""
    // One stem per outer archive. Collision numbers are local to each parent.
    private var folderStem = ""
    // Only wrappers created in this job's private staging directory are eligible.
    // An inode survives a move through a sole-child layer with no wrapper.
    private var mergeableFolders = Set<ino_t>()
    private var numberedItems = [ino_t:(name:String, order:Int)]()
    private var merged = 0
    private var filtered: (kept:Int, omitted:Int)?
    private var levels = 0
    private var attempted = 0
    private var entries = 0
    private var engines = [String]()
    private var embedded = false
    private var keptCarriers = 0
    private var skipped = 0
    private var stripped = 0
    private var firstIssue: String?
    private var plannedHit: ArchiveScan.Hit?

    init(bin: URL, options: Options,
         batchPassword: String? = nil, directoryPassword: @escaping ([URL]) -> UUID? = { _ in nil },
         space: DiskSpace = DiskSpace(),
         autofill: @escaping () -> PasswordBook.Autofill = { .enabled([]) },
         status: @escaping (String, String, Double?) -> Void,
         ask: @escaping (String, PasswordPrompt) -> String?,
         accepted: @escaping (String, AcceptedPassword) -> Void = { _,_ in },
         rename: ((String, String) -> String?)? = nil,
         recycle: (([URL]) throws -> Int)? = nil) {
        tool = Runner(bin: bin)
        tool.space = space
        self.batchPassword = batchPassword?.isEmpty == false ? batchPassword : nil
        self.directoryPassword = directoryPassword
        self.options = options
        self.autofill = autofill
        self.status = status
        self.ask = ask
        self.accepted = accepted
        self.rename = rename
        self.recycle = recycle
    }

    func cancel() { tool.cancel() }

    private struct Contents {
        let files: [URL]
        var issue: String?
        var inventory: Inventory?
    }

    private struct OutputMismatch: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func walk(_ folder: URL, checking: Inventory? = nil) throws -> Contents {
        let extracted = checking != nil
        var result = [URL]()
        var sizes = [Int64]()
        var paths = [String:Int64]()
        var directories = Set<String>()
        var stack = [folder]
        var seen = 0
        while let dir = stack.popLast() {
            try checkpoint()
            for url in try dir.contents() {
                try checkpoint()
                seen += 1
                if seen > 150_000 { throw ArchiveError("文件夹中项目过多，请分批处理。") }
                if !extracted && url.name == ".DS_Store" { continue }
                let relative = String(url.path.dropFirst(folder.path.count + 1))
                switch url.kind {
                case .typeRegular:
                    if extracted {
                        let attrs = try files.attributesOfItem(atPath: url.path)
                        if (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1 > 1 {
                            throw ArchiveError("解出的文件中含有硬链接，已停止处理。")
                        }
                        guard let size = (attrs[.size] as? NSNumber)?.int64Value, size >= 0 else {
                            throw ArchiveError("无法读取解出的文件大小，请检查磁盘和文件权限。")
                        }
                        sizes.append(size)
                        if checking?.exact == true { paths[relative] = size }
                    }
                    if url.name != ".DS_Store" { result.append(url) }
                case .typeDirectory:
                    if checking?.exact == true { directories.insert(relative) }
                    if extracted && url.name == ".DS_Store" {
                        throw ArchiveError("压缩包包含名为 .DS_Store 的目录，请检查文件清单。")
                    }
                    if extracted || (options.subfolders && !url.name.hasPrefix(".") && !OutputNames.isPackage(url)) { stack.append(url) }
                default:
                    if extracted { throw ArchiveError("解出的内容含有链接或特殊文件，已停止处理。") }
                }
            }
        }
        guard let info = checking else { return Contents(files:result) }
        if info.exact {
            var expected = [String:Int64]()
            var allowed = Set<String>()
            for entry in info.entries {
                if entry.directory { allowed.insert(entry.path) } else { expected[entry.path] = entry.size }
                var path = entry.path[...]
                while let i = path.lastIndex(of:"/") {
                    path = path[..<i]
                    if !allowed.insert(String(path)).inserted { break }
                }
            }
            guard paths == expected, directories == allowed else {
                throw OutputMismatch(message:"所选路径或大小与解出的清单不符，未发布文件。")
            }
        }
        guard info.exact || !result.isEmpty else { throw OutputMismatch(message:"解压后没有可用文件，原件已保留。") }
        guard sizes.count == info.regularCount else {
            throw OutputMismatch(message:"应解出 \(info.regularCount) 个文件，实际得到 \(sizes.count) 个。请检查压缩包是否完整。")
        }
        // Engines can auto-rename colliding entries. Compare the distribution of
        // file sizes, not just the total, without relying on translated names.
        var issue: String?
        if !info.sizeKnown || (info.format == "gzip" && sizes.count == 1 && sizes[0] > info.bytes) {
            // gzip's last member has a 32-bit length, and some streams have no length at all.
            issue = "无法从清单核实全部文件大小"
        } else if sizes.sorted() != info.sizes.sorted() {
            throw OutputMismatch(message:"解压文件大小与清单不符，请检查压缩包是否完整。")
        } else if info.trailing {
            issue = "压缩包尾部还有未处理的数据"
        }
        return Contents(files:result,issue:issue)
    }

    private func discover(_ urls:[URL]) throws -> (groups:[VolumeGroup], explicit:Set<String>) {
        status(urls.count == 1 ? urls[0].name : "正在扫描文件", "查找压缩包和同组分卷", nil)
        var direct = [URL]()
        var discovered = [URL]()
        var issues = [VolumeGroup]()
        for raw in urls {
            try checkpoint()
            let item = raw.standardizedFileURL
            if item.kind == .typeDirectory {
                do { discovered += try walk(item).files }
                catch is CancellationError { throw CancellationError() }
                catch { issues.append(Volumes.plain(item,problem:error.localizedDescription)) }
            } else { direct.append(item) }
        }
        let groups = try Volumes.collect(discovered,direct:direct,deep:options.deep,cross:options.cross,cancel:tool.checkpoint)
        return (issues + groups,Set(direct.map(\.path)))
    }

    private func findAttachment(_ input: URL, title: String) throws -> ArchiveScan.Hit? {
        var last = -1
        let hits = try ArchiveScan.embedded(input, cancelled:tool.checkpoint) { fraction in
            let percentage = Int((fraction * 100).rounded())
            if percentage > last {
                last = percentage
                self.status(title,"正在检查 \(input.name)  \(percentage)%",Double(percentage) / 100)
            }
        }
        return hits.first
    }

    /// Freeze the exact groups shown in the preview. A later run cannot pick
    /// up new archives that appeared after selection or regroup different files.
    func preview(_ urls: [URL]) throws -> [BatchItem] {
        let scan = try discover(urls)
        var items = [BatchItem]()
        for (i,group) in scan.groups.enumerated() {
            try checkpoint()
            progress.begin(i+1,of:scan.groups.count,file:group.display)
            let title = "正在检查文件  \(i+1) / \(scan.groups.count)"
            if i % 20 == 0 { status(title,group.display,Double(i)/Double(scan.groups.count)) }
            var item = BatchItem(group:group)
            if group.problem != nil { items.append(item); continue }
            do { item.stamp = try SourceTrash(group.pieces) }
            catch { item.protectReason = "无法确认原件身份，解压后保留" }
            if !group.split && ArchiveScan.header(group.first) == nil {
                if options.deep {
                    do { item.attachment = try findAttachment(group.first,title:title) }
                    catch is CancellationError { throw CancellationError() }
                    catch {
                        items.append(BatchItem(group:Volumes.plain(group.first,problem:error.localizedDescription)))
                        continue
                    }
                }
                if item.attachment != nil { item.protectReason = "附加压缩包，保留原文件" }
                else if !Volumes.known.contains(group.first.ext) {
                    if scan.explicit.contains(group.key) {
                        items.append(BatchItem(group:Volumes.plain(group.first,problem:"未识别到可解压的内容")))
                    }
                    continue
                } else {
                    item.protectReason = "文件头不明确，解压后保留"
                }
            }
            if options.filter.enabled && item.protectReason == nil { item.protectReason = "按类型筛选时保留原件" }
            items.append(item)
        }
        try checkpoint()
        if items.isEmpty { throw ArchiveError("没有找到可解压的文件。") }
        return items
    }

    func run(_ urls: [URL]) throws -> [Report] {
        defer { batchPassword = nil }
        let scan = try discover(urls)
        return try process(scan.groups.map { BatchItem(group:$0) },trash:[],explicit:scan.explicit)
    }

    func runPlanned(_ items: [BatchItem], trash: Set<String> = []) throws -> [Report] {
        var seen = Set<String>()
        let unique = items.filter { seen.insert($0.id).inserted }
        return try process(unique,trash:trash,explicit:seen)
    }

    private func process(_ items:[BatchItem], trash:Set<String>, explicit:Set<String>) throws -> [Report] {
        defer { lastManualPassword = nil; batchPassword = nil; plannedHit = nil; selection = nil }
        var reports = [Report]()
        var next = 0
        var itemStart: TimeInterval?
        for (idx,item) in items.enumerated() {
            if tool.checkpoint() { break }
            let g = item.group
            progress.begin(idx + 1,of:items.count,file:g.display)
            let start = progress.snapshot.elapsed
            itemStart = start
            sourceParents = item.sourceParents ?? g.pieces.map(\.parent)
            selection = item.selection
            inner = []
            otherWarning = false
            job = (items.count > 1 ? "\(idx + 1) / \(items.count)    " : "") + g.display
            levels = 0
            attempted = 0
            entries = 0
            engines = []
            embedded = false
            keptCarriers = 0
            skipped = 0
            stripped = 0
            merged = 0
            filtered = nil
            mergeableFolders.removeAll()
            numberedItems.removeAll()
            plannedHit = item.attachment
            firstIssue = nil
            let wantsTrash = !filterActive && trash.contains(item.id) && item.canTrash
            do {
                try item.stamp?.verify()
                if let folder = try extract(g, single:items.count == 1, outerName:item.outerName) {
                    for index in inner.indices { inner[index].freeze(stem:folderStem) }
                    var details = [engines.joined(separator:" + ")]
                    if selection != nil { details.append("仅解压所选内容") }
                    if g.split { details.append("\(g.pieces.count) 卷") }
                    if g.folderCount > 1 { details.append("来自 \(g.folderCount) 个文件夹") }
                    if g.inferred { details.append("已还原卷序") }
                    if embedded { details.append("含内嵌包") }
                    if keptCarriers > 0 && filtered == nil { details.append("已保留 \(keptCarriers) 个带附加包的文件") }
                    if levels > 1 { details.append("解压 \(levels) 层") }
                    if stripped > 0 { details.append("去掉 \(stripped) 层目录") }
                    if merged > 0 { details.append("合并 \(merged) 层同名目录") }
                    if skipped > 0 { details.append("已保留 \(skipped) 个未解开的内包") }
                    if let filtered {
                        details.append("保留 \(filtered.kept) 个文件，滤掉 \(filtered.omitted) 个")
                    } else if filterActive {
                        details.append("解压未完整通过检查，未筛选")
                    }
                    if let firstIssue { details.append(firstIssue) }
                    var moved = 0
                    var warning = firstIssue != nil
                    if wantsTrash, let originals = item.stamp {
                        // Never roll back a valid extraction on a Trash failure.
                        if tool.cancelled() || warning || folder.kind != .typeDirectory {
                            details.append("已保留原件")
                            warning = true
                        } else {
                            do {
                                status(job,"正在将已解压的原件移到废纸篓",nil)
                                try originals.verify()
                                try checkpoint()
                                if let recycle { moved = try recycle(g.pieces) }
                                else { moved = try originals.move() }
                                details.append("\(moved) 个原文件已移到废纸篓")
                            } catch is CancellationError {
                                details.append("已保留原件")
                            } catch {
                                warning = true
                                details.append("移到废纸篓失败。\((error as NSError).localizedDescription)")
                            }
                        }
                    } else if filterActive || item.protectReason != nil || item.stamp != nil || warning {
                        details.append("已保留原件")
                    }
                    reports.append(Report(source:g.source,output:folder,message:details.joined(separator:" · "),trashed:moved,warning:warning,inner:inner,otherWarning:otherWarning || (warning && inner.isEmpty)))
                } else if explicit.contains(g.key) || explicit.contains(g.source.path) {
                    reports.append(Report(source:g.source, output:nil, message:options.deep ?
                        "没有找到可解压的内容，原文件已保留。" : "未识别到压缩包，可尝试开启「识别附加压缩包」。",retryGroup:g))
                }
            } catch is CancellationError { break }
            catch { reports.append(Report(source:g.source,output:nil,message:error.localizedDescription,retryGroup:g)) }
            if let last = reports.indices.last, reports[last].source == g.source {
                reports[last].elapsed = progress.snapshot.elapsed - start
                reports[last].engines = engines
                reports[last].selection = selection
                reports[last].selectionStamp = selection == nil ? nil : item.stamp
            }
            next = idx + 1
            itemStart = nil
        }
        let noneCompleted = reports.isEmpty
        cancelledReports = []
        // Retrying never reuses consent to recycle or a cached archive offset.
        // Manual selection also needs the identity bound to the listed paths.
        if tool.cancelled() {
            let elapsed = itemStart.map { progress.snapshot.elapsed - $0 } ?? 0
            for item in items.dropFirst(next) {
                let started = itemStart != nil && item.id == items[next].id
                reports.append(Report(source:item.group.source,output:nil,
                                      message:"已取消，未解压。原件已保留。",retryGroup:item.group,cancelled:true,
                                      elapsed:started ? elapsed : 0,engines:started ? engines : [],selection:item.selection,
                                      selectionStamp:item.selection == nil ? nil : item.stamp))
            }
        }
        if noneCompleted && tool.cancelled() {
            cancelledReports = reports
            throw CancellationError()
        }
        if reports.isEmpty { throw ArchiveError("没有找到可解压的文件，请检查分卷或选择其他文件。") }
        return reports
    }

    private func extract(_ g: VolumeGroup, single: Bool, outerName: String?) throws -> URL? {
        if let problem = g.problem { throw ArchiveError(problem) }
        folderStem = outerName ?? g.title
        let base = (options.output ?? g.directory).standardizedFileURL.resolvingSymlinksInPath()
        if g.folderCount > 1 && options.output == nil && ["/","/Volumes",NSHomeDirectory()].contains(base.path) {
            throw ArchiveError("这些分卷的目录相隔较远，请手动选择解压位置。")
        }
        guard base.kind == .typeDirectory else { throw ArchiveError("解压目录不存在，请重新选择。") }
        try tool.space.check(base)
        targetVolume = base
        defer { targetVolume = nil }
        let tmp = base.child(".jieya-" + UUID().uuidString)
        try tmp.makeDir()
        defer { try? files.removeItem(at: tmp) }
        guard let expanded = try expand(g, root:tmp, level:1) else { return nil }
        try checkpoint()
        progress.phase("整理与交付",file:g.display,level:1)
        try tool.space.check(base)
        status(job, "正在整理文件夹", nil)
        var source = try tidyRoot(expanded.tree)
        let inputPaths = Set(g.pieces.map { $0.resolvingSymlinksInPath().path })
        let reserved = Set([NSHomeDirectory(),"/","/Volumes","/Applications"] +
            ["Desktop","Downloads","Documents","Pictures","Movies","Music"].map { NSHomeDirectory()+"/"+$0 })
        let shouldFilter = filterActive && firstIssue == nil
        let reuse = selection == nil && outerName == nil && options.tidy && !(shouldFilter && options.filter.combine) &&
            (options.output != nil ? single : !reserved.contains(base.path))
        let direct = try reuse && visibleItems(base).allSatisfy { $0.path == tmp.path || inputPaths.contains($0.path) }
        if shouldFilter {
            status(job, "正在筛选文件类型", nil)
            if !direct { try mergeGeneratedChild(in:source, scratch:tmp) }
            let selected = tmp.child(UUID().uuidString)
            filtered = try options.filter.select(from:source, into:selected, check:checkpoint)
            source = selected
        }
        var namingIssue: OutputNames.Invalid?
        if direct {
            do {
                try publishItems(source, to:base)
                return base
            } catch let error as OutputNames.Invalid {
                // Numbering a name at the file system limit can overflow it.
                // Offer a wrapper instead of shortening the file's own name.
                namingIssue = error
            }
        }
        let target = try outputFolder(for:g, in:base, reuseEmpty:options.tidy && selection == nil && outerName == nil, issue:namingIssue)
        try checkpoint()
        if !shouldFilter { try mergeGeneratedChild(in:source, scratch:tmp) }
        if target.reuse {
            try publishItems(source, to:target.url)
        } else {
            try checkpoint()
            try move(source,to:target.url)
        }
        return target.url
    }

    private func move(_ from: URL, to: URL) throws {
        guard renamex_np(from.path,to.path,UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain:NSPOSIXErrorDomain,code:Int(errno))
        }
        for i in inner.indices { inner[i].relocate(from,to) }
    }

    private func outputFolder(for group: VolumeGroup, in parent: URL, reuseEmpty: Bool,
                              issue: OutputNames.Invalid? = nil) throws -> (url: URL, reuse: Bool) {
        var name = folderStem
        var problem = issue
        while true {
            try checkpoint()
            if let error = problem {
                guard let rename else { throw error }
                progress.suspend(true)
                let answer = rename(group.display, error.reason)
                progress.suspend(false)
                try checkpoint()
                guard let answer else { throw ArchiveError("已跳过命名，原件已保留。") }
                name = answer
            }
            do {
                let target = try OutputNames.folder(name, in:parent, reuseEmpty:reuseEmpty)
                // Reuse a confirmed replacement in subsequent layers of this job.
                folderStem = name
                return target
            }
            catch let error as OutputNames.Invalid { problem = error }
        }
    }

    // A user-selected empty folder may already contain the original volumes.
    // Use non-replacing moves and undo earlier moves on a mid-commit failure.
    private func publishItems(_ source: URL, to dest: URL, merging: Bool = false) throws {
        let items = try visibleItems(source)
        if items.isEmpty { throw ArchiveError("解压后没有可用文件。") }
        try checkpoint()
        var reserved = Set(items.map { nameKey($0.name) })
        // A file may collide at several levels. Only strip numbering we
        // generated on the very same item, never suffixes from the archive.
        let plans = try items.map { item in
            try checkpoint()
            let previous = numberedItems.isEmpty ? nil : itemID(item).flatMap { numberedItems[$0] }
            return (item:item, original:previous?.name, order:previous?.order ?? -1)
        }
        let ordered = numberedItems.isEmpty ? plans : plans.sorted { $0.order < $1.order }
        // Check every name before moving the first file, including the rare
        // case of a direct collision too long to number on this volume.
        let moves = try ordered.map { plan -> (URL, URL) in
            try checkpoint()
            let item = plan.item
            let out = try OutputNames.vacant(dest.child(item.name), file:item.kind == .typeRegular,
                                             reserved:reserved, numberFrom:plan.original)
            if out.name != item.name {
                reserved.insert(nameKey(out.name))
                if merging, plan.original == nil, let id = itemID(item) {
                    numberedItems[id] = (item.name, numberedItems.count)
                }
            }
            return (item, out)
        }
        var moved = [(URL, URL)]()
        do {
            for (item, out) in moves {
                try checkpoint()
                try move(item,to:out)
                moved.append((out,item))
            }
        } catch {
            for (out,item) in moved.reversed() { try? move(out,to:item) }
            throw error
        }
    }

    private func tidyRoot(_ tree: URL) throws -> URL {
        var current = tree
        guard options.tidy && selection == nil else { return tree }
        while true {
            let items = try visibleItems(current)
            guard items.count == 1, let next = items.first, next.kind == .typeDirectory,
                  !OutputNames.isPackage(next), !(try visibleItems(next)).isEmpty else { break }
            current = next
            stripped += 1
        }
        return current
    }

    private func itemID(_ url: URL) -> ino_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_ino != 0 else { return nil }
        return info.st_ino
    }

    // Called only when source itself is about to become a wrapper with the
    // outer stem. Never flatten by scanning an existing output directory.
    private func mergeGeneratedChild(in source: URL, scratch: URL) throws {
        guard options.mergeSameName, !mergeableFolders.isEmpty else { return }
        let child = source.child(folderStem)
        guard child.kind == .typeDirectory, let id = itemID(child), mergeableFolders.remove(id) != nil else { return }
        try checkpoint()
        // Vacate the wrapper name first so an original item of that name
        // inside the child keeps its name. On failure discard private staging.
        let holding = scratch.child(UUID().uuidString)
        try move(child,to:holding)
        try publishItems(holding, to:source, merging:true)
        merged += 1
    }

    private func prepare(_ group: VolumeGroup, attachment: ArchiveScan.Hit?, in probe: URL) throws -> URL {
        let input = group.first
        let archive: URL
        if let hit = attachment {
            progress.phase("读取附加包",file:input.name)
            let size = (try files.attributesOfItem(atPath:input.path)[.size] as? NSNumber)?.int64Value ?? 0
            try tool.space.check(probe,reserving:max(0,size - Int64(hit.offset)))
            archive = probe.child("embedded." + hit.kind.rawValue)
            status(job, "发现内嵌的 \(hit.kind.rawValue.uppercased())，正在读取", nil)
            try ArchiveScan.slice(input, from:hit.offset, to:archive, cancelled:tool.checkpoint,check:checkpoint)
        } else {
            if group.needsStaging {
                progress.phase("归集分卷")
                status(job, "正在归集 \(group.folderCount) 个文件夹中的 \(group.pieces.count) 个分卷",nil)
            }
            archive = try group.staged(in:probe,cancel:tool.checkpoint,check:checkpoint,space:tool.space)
            if !group.uncertain.isEmpty {
                try UnmarkedVolumes.arrange(group,in:archive.parent) { index,count in
                    try self.checkpoint()
                    self.status(self.job,"正在校验分卷顺序  \(index) / \(count)",Double(index-1)/Double(count))
                    let listing = try self.tool.run("7zz",["l","-slt","-sccUTF-8","--",archive.path],in:probe,listing:true)
                    if !listing.ok && listing.wantsPassword {
                        throw ArchiveError("加密包缺少明确卷序，请按顺序为子文件夹编号 01、02、03…")
                    }
                    guard listing.ok, let info = try? Inventory(listing.text) else { return false }
                    guard !info.encrypted, info.sizeKnown, info.bytes <= 512 * 1024 * 1024 else {
                        throw ArchiveError("无法自动验证这组卷序，请按顺序为子文件夹编号 01、02、03…")
                    }
                    return try self.tool.run("7zz",["t","-bd","-bb0","--",archive.path],in:probe).ok
                }
            }
        }
        return archive
    }

    func inspect(_ item: BatchItem) throws -> ArchivePreview {
        defer { batchPassword = nil }
        let group = item.group
        if let problem = group.problem { throw ArchiveError(problem) }
        try item.stamp?.verify()
        try checkpoint()
        sourceParents = group.pieces.map(\.parent)
        job = group.display
        progress.begin(1,of:1,file:job)
        progress.phase("预览清单",level:1)
        let probe = files.temporaryDirectory.child(".jieya-" + UUID().uuidString)
        try probe.makeDir()
        defer { try? files.removeItem(at:probe); targetVolume = nil }
        targetVolume = probe
        let archive = try prepare(group,attachment:item.attachment,in:probe)
        let contents = try unpack(archive,group:group,out:probe,probe:probe,level:1,previewOnly:true)
        guard let info = contents.inventory else { throw ArchiveError("无法读取文件清单。") }
        try item.stamp?.verify()
        try checkpoint()
        return try ArchivePreview(item:item,inventory:info,check:checkpoint)
    }

    private struct Expansion {
        let tree: URL
        let keepInput: Bool
    }

    private func expand(_ group: VolumeGroup, root: URL, level: Int) throws -> Expansion? {
        try checkpoint()
        if let issue = group.problem { throw ArchiveError(issue) }
        let input = group.first
        progress.phase("识别压缩包",file:group.display,level:level)
        let kind = ArchiveScan.header(input)
        var attachment: ArchiveScan.Hit? = level == 1 ? plannedHit : nil
        let name = group.display
        if attachment == nil && kind == nil && !group.split && options.deep {
            attachment = try findAttachment(input,title:job)
        }
        if attachment == nil && kind == nil && !group.split && !Volumes.known.contains(input.ext) { return nil }
        guard level <= 8, attempted < 200 else { throw ArchiveError("已达到连续解压上限，可单独解压此文件。") }
        attempted += 1
        let probe = root.child(UUID().uuidString)
        try probe.makeDir()
        defer { try? files.removeItem(at:probe) }
        let archive = try prepare(group,attachment:attachment,in:probe)
        let tree = root.child(UUID().uuidString)
        try tree.makeDir()
        // A failed inner attempt must release its disk space before the next
        // sibling runs, even when that sibling belongs to a different engine.
        var ready = false
        defer { if !ready { try? files.removeItem(at:tree) } }
        let contents = try unpack(archive,group:group,out:tree,probe:probe,level:level)
        if attachment != nil {
            embedded = true
            if level > 1 { keptCarriers += 1 }
        }
        if contents.issue != nil { otherWarning = true }
        if let issue = contents.issue, firstIssue == nil { firstIssue = "「\(name)」\(issue)" }
        let keep = attachment != nil || contents.issue != nil || (!group.split && kind == nil)
        levels = max(levels,level)
        if options.recursive && selection == nil { try expandChildren(contents.files, root:root, level:level) }
        ready = true
        return Expansion(tree:tree,keepInput:keep)
    }

    // Decide whether the parent will become empty before deleting any
    // successfully unpacked volume. A skipped naming prompt must keep all pieces.
    private func containsOnlyGroup(_ group: VolumeGroup, in parent: URL) throws -> Bool {
        var paths = Set(group.pieces.map(\.path))
        var folders = Set<String>()
        for piece in group.pieces {
            var folder = piece.parent
            while folder.path != parent.path && folder.path.hasPrefix(parent.path + "/") {
                if !folders.insert(folder.path).inserted { break }
                folder = folder.parent
            }
        }
        paths.formUnion(folders)
        for path in folders.union([parent.path]) {
            try checkpoint()
            if try visibleItems(URL(fileURLWithPath:path)).contains(where:{ !paths.contains($0.path) }) { return false }
        }
        return true
    }

    private func expandChildren(_ children: [URL], root: URL, level: Int) throws {
        progress.phase("检查内包",level:level)
        status(job,"正在检查第 \(level) 层的内包",nil)
        let candidates = try Volumes.collect(children,deep:options.deep,cross:options.cross,cancel:tool.checkpoint)
        var archivesByParent = [String:Int]()
        var wrappers = [URL]()
        for child in candidates {
            try checkpoint()
            let startFailure = inner.count
            let sub: Expansion
            let parent = child.directory
            let destination: URL?
            do {
                guard let result = try expand(child,root:root,level:level+1) else { continue }
                sub = result
                do {
                    if !sub.keepInput, options.tidy, try containsOnlyGroup(child, in:parent) {
                        destination = nil
                    } else {
                        destination = try outputFolder(for:child, in:parent, reuseEmpty:false).url
                    }
                } catch {
                    try? files.removeItem(at:sub.tree)
                    throw error
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                archivesByParent[parent.path,default:0] += 1
                // A damaged, unsupported, or skipped inner archive must remain available.
                inner.removeSubrange(startFailure...)
                inner.append(InnerFailure(child,reason:error.localizedDescription,level:level+1,parents:sourceParents))
                skipped = inner.count
                if firstIssue == nil { firstIssue = "「\(child.display)」\(error.localizedDescription)" }
                continue
            }
            archivesByParent[parent.path,default:0] += 1
            defer { try? files.removeItem(at:sub.tree) }
            let actual = try tidyRoot(sub.tree)
            // Even in private staging, a movie with an appended archive holds
            // content beyond the archive. Keep it alongside its extracted files.
            if !sub.keepInput {
                for piece in child.pieces { try files.removeItem(at:piece) }
            }
            if !sub.keepInput && options.tidy && child.folderCount > 1 {
                for piece in child.pieces {
                    var folder = piece.parent
                    while folder.path != parent.path && folder.path.hasPrefix(parent.path + "/") && folder.kind == .typeDirectory {
                        guard try visibleItems(folder).isEmpty else { break }
                        try files.removeItem(at:folder)
                        folder = folder.parent
                    }
                }
            }
            if let destination {
                try mergeGeneratedChild(in:actual, scratch:root)
                try move(actual,to:destination)
                if options.mergeSameName, !sub.keepInput, destination.name == folderStem {
                    wrappers.append(destination)
                }
            } else {
                try publishItems(actual, to:parent)
            }
        }
        // Count real archives only. A photo probed for appended data and
        // found to be an ordinary photo does not create a second branch.
        for wrapper in wrappers where archivesByParent[wrapper.parent.path] == 1 {
            if let id = itemID(wrapper) { mergeableFolders.insert(id) }
        }
    }

    private func unpack(_ url: URL, group: VolumeGroup, out: URL, probe: URL, level: Int, previewOnly: Bool = false) throws -> Contents {
        let display = group.display
        let volumes = group.pieces.count
        var declaration = FilenamePassword()
        if options.filenamePassword { declaration.read(group.title) }
        var secret: String?
        var savedID: UUID?
        var checkedBook = false
        var automatic = [(id: UUID?, value: String)]()
        var next = 0
        var manual = false
        var stage = 0
        var seen = Set<Data>()
        var format = ""
        func request() throws {
            try checkpoint()
            savedID = nil
            // Resolve one source at a time. A successful earlier candidate
            // never triggers a directory read or a password book lookup.
            while stage < 4 {
                defer { stage += 1 }
                let candidate: String?
                let message: String
                switch stage {
                case 0:
                    candidate = batchPassword
                    message = "正在使用本批密码"
                case 1:
                    candidate = declaration.value
                    message = "正在使用文件名中标注的密码"
                case 2:
                    candidate = options.passwordNotes ? try PasswordNotes.read(beside:group,check:checkpoint) : nil
                    message = "正在使用密码提示文件"
                default:
                    candidate = options.commentPassword && format == "zip" && volumes == 1
                        ? ArchiveScan.commentPassword(url) : nil
                    message = "正在使用归档注释中标注的密码"
                }
                if let candidate, seen.insert(Data(candidate.utf8)).inserted {
                    secret = candidate
                    status(job,message,nil)
                    return
                }
            }
            if !checkedBook {
                checkedBook = true
                if case let .enabled(saved) = autofill() {
                    var entries = saved
                    if let preferred = directoryPassword(sourceParents),
                       let index = entries.firstIndex(where:{ $0.id == preferred }) {
                        entries.insert(entries.remove(at:index),at:0)
                    }
                    for entry in entries where seen.insert(Data(entry.password.utf8)).inserted {
                        automatic.append((entry.id, entry.password))
                    }
                    if let recent = lastManualPassword, !seen.contains(Data(recent.utf8)) {
                        automatic.append((nil, recent))
                    }
                }
            }
            if next < automatic.count {
                let item = automatic[next]
                next += 1
                savedID = item.id
                secret = item.value
                status(job, "正在自动填写密码 · \(display)  \(next) / \(automatic.count)", nil)
                return
            }
            let prompt: PasswordPrompt = manual ? .manualFailed : (secret == nil ? .initial : .automaticFailed)
            progress.suspend(true)
            let answer = ask(display, prompt)
            progress.suspend(false)
            try checkpoint()
            guard let answer else { throw ArchiveError("已跳过需要密码的压缩包。") }
            secret = answer
            manual = true
        }
        while true {
            try checkpoint()
            progress.phase(previewOnly ? "预览清单" : "检查清单",file:display,level:level)
            status(job, "正在检查第 \(level) 层 · \(display)", nil)
            let listing = try tool.run("7zz",["l","-slt","-sccUTF-8","--",url.path],
                                       in:probe,password:secret,listing:true)
            if !listing.ok {
                if listing.wantsPassword { try request(); continue }
                throw listing.failure
            }
            let inspect: (([Substring]) -> Void)? = options.filenamePassword && secret == nil
                ? { declaration.readEntry($0) } : nil
            let full = try Inventory(listing.text, check:checkpoint, inspectPath:inspect)
            format = full.format
            let info = try selection.map { try full.selecting($0) } ?? full
            if info.volumes != volumes || (volumes > 1 && info.trailing) {
                throw ArchiveError("分卷数量或内容与压缩包记录不符，已停止合并。")
            }
            if previewOnly { return Contents(files:[],inventory:info) }
            if info.encrypted && secret == nil { try request() }
            if entries + info.count > 100_000 { throw ArchiveError("累计文件超过 10 万项，已停止处理。") }
            try tool.space.check(out,reserving:info.bytes)
            func processing(_ engine: String) {
                if !engines.contains(engine) { engines.append(engine) }
                progress.phase("解压 · " + engine,file:display,level:level,total:info.sizeKnown ? info.bytes : nil)
            }
            func verified() throws -> Contents {
                try checkpoint()
                try tool.space.check(out)
                progress.phase(info.exact ? "校验路径和大小" : "校验数量和大小",file:display,level:level)
                status(job,"正在校验第 \(level) 层 · \(display)",nil)
                return try walk(out,checking:info)
            }
            let title = "第 \(level) 层 · \(display)"
            // Ziplark 0.7.0 can interpret ZIP's local DOS time as UTC even
            // when an NTFS timestamp is present. Use the listing engine for
            // ZIP so DOS, Unix and NTFS dates follow the same rules on disk.
            let useZiplark = selection == nil && volumes == 1 && !info.encrypted && secret == nil && !info.duplicate &&
                ["rar","rar5"].contains(info.format) && info.count < 1500
            var contents: Contents?
            if useZiplark {
                processing("Ziplark")
                status(job, "Ziplark 正在解压\(title)", nil)
                let result = try tool.run("ziplark",["x",url.path,"-o",out.path,"--json"],in:out,monitorOutput:true)
                if result.ok {
                    do { contents = try verified() }
                    catch is OutputMismatch {
                        status(job,"正在使用 7-Zip 重新核对文件数量和大小",nil)
                    }
                }
                if contents == nil { try reset(out) }
            }
            if contents == nil {
                processing("7-Zip")
                status(job, "7-Zip 正在解压\(title)", nil)
                let filters = try info.selectionArguments(in:probe)
                let args = ["x","-y","-aou","-bb0","-bsp1","-sccUTF-8","-o" + out.path] + filters + ["--",url.path]
                let result = try tool.run("7zz",args,in:out,password:secret,monitorOutput:true) { percent in
                    self.progress.sample(percent:percent)
                    if let value = self.progress.snapshot.percent {
                        self.status(self.job, "7-Zip 正在解压\(title)  \(value)%", Double(value) / 100)
                    }
                }
                if !result.ok {
                    if result.wantsPassword && (secret == nil || result.text.contains("Wrong password") || result.text.contains("encrypted file")) {
                        try reset(out)
                        try request()
                        continue
                    }
                    throw result.failure
                }
                contents = try verified()
                try checkpoint()
                if let secret, manual {
                    lastManualPassword = secret
                    accepted(display, .manual(secret))
                } else if let savedID {
                    accepted(display, .saved(savedID))
                }
            }
            guard let contents else { throw ArchiveError("文件未完整解出，已保留原件。") }
            entries += info.count
            return contents
        }
    }

    private func reset(_ folder: URL) throws {
        try files.removeItem(at:folder)
        try folder.makeDir()
    }
}
