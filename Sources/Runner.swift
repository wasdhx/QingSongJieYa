import Foundation

/// Each child process gets its own output directory. Its write permissions do
/// not extend to the input archive, the user's other files, or sibling jobs.
final class Runner {
    let bin: URL
    private let lock = NSCondition()
    private var requested = false
    private var suspended = false
    private var atCheckpoint = false
    let progressState = TaskProgress()
    var space = DiskSpace()

    enum PauseState { case running, waiting, paused }
    var pauseState: PauseState {
        lock.lock(); defer { lock.unlock() }
        if !requested { return .running }
        return suspended || atCheckpoint ? .paused : .waiting
    }
    func pause(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        requested = value
        if requested { suspendLocked() }
        else { resumeLocked() }
    }
    private func suspendLocked() {
        guard !suspended, let job = child, job.isRunning, job.processIdentifier > 0,
              kill(job.processIdentifier,SIGSTOP) == 0 else { return }
        suspended = true
        progressState.suspend(true)
    }
    private func resumeLocked() {
        if suspended, let job = child, job.isRunning, job.processIdentifier > 0 {
            _ = kill(job.processIdentifier,SIGCONT)
        }
        suspended = false
        progressState.suspend(false)
        lock.broadcast()
    }
    // Also used by block copies, scans and the path validation loops.
    func checkpoint() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if requested && !stopped {
            atCheckpoint = true
            progressState.suspend(true)
            while requested && !stopped { lock.wait() }
            atCheckpoint = false
        }
        return stopped
    }
    private var child: Process?
    private var stopped = false
    init(bin: URL) { self.bin = bin }
    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        requested = false
        resumeLocked()
        terminateLocked()
    }

    // Run with lock held. A helper may ignore SIGTERM while its caller is
    // blocked waiting for more pipe data. Escalate only for this same job.
    private func terminateLocked() {
        guard let job = child, job.isRunning else { return }
        if suspended { requested = false; resumeLocked() }
        job.terminate()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1) { [weak self, weak job] in
            guard let self, let job else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.child === job, job.isRunning, job.processIdentifier > 0 else { return }
            _ = kill(job.processIdentifier, SIGKILL)
        }
    }
    func cancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
    func check() throws {
        if checkpoint() { throw CancellationError() }
    }

    // 7-Zip prints percentages at the start of a line or after backspaces.
    // A pipe read can split a number or contain several progress updates.
    struct PercentageReader {
        private var digits = 0
        private var value = 0
        private var last = -1
        mutating func read(_ chunk: Data, progress: (Int) -> Void) {
            for byte in chunk {
                switch byte {
                case 8, 10, 13:
                    digits = 0
                    value = 0
                case 32 where digits == 0:
                    continue
                case 48...57 where (0..<3).contains(digits):
                    digits += 1
                    value = value * 10 + Int(byte - 48)
                case 37 where digits > 0 && value <= 100 && value > last:
                    last = value
                    // Keep the engine's integer for the label. Only the bar needs a fraction.
                    progress(value)
                    digits = -1
                default:
                    digits = -1
                }
            }
        }
    }
    struct Response {
        let ok: Bool
        let text: String
        var wantsPassword: Bool {
            text.contains("Enter password") || text.contains("Wrong password") ||
                text.contains("encrypted file") || text.contains("encrypted archive")
        }
        var failure: ArchiveError {
            if text.contains("Missing volume") || text.contains("Unexpected end") ||
                text.contains("Can not open the file as") && text.contains("Split") {
                return ArchiveError("分卷不齐或压缩包不完整，请检查所有分卷是否下载完毕。")
            }
            if text.contains("No space left") { return ArchiveError("磁盘空间不足，请更换解压位置。") }
            if text.contains("CRC Failed") || text.contains("Data Error") {
                return ArchiveError("文件校验失败，请检查压缩包是否损坏。")
            }
            if text.contains("Unsupported Method") { return ArchiveError("暂不支持这个压缩算法。") }
            if text.contains("Operation not permitted") || text.contains("Permission denied") {
                return ArchiveError("无法访问文件，请检查当前文件夹的读写权限。")
            }
            return ArchiveError("无法解压，请检查文件是否完整、分卷是否齐全。")
        }
    }

    func run(_ name: String, _ arguments: [String], in directory: URL, password: String? = nil,
             listing: Bool = false, monitorOutput: Bool = false, progress: ((Int) -> Void)? = nil) throws -> Response {
        try check()
        let job = Process()
        let executable = bin.child(name)
        // Foundation shortens /private/var to /var. Seatbelt compares the
        // real kernel path, including /private and on-disk character forms.
        guard let actual = realpath(directory.path, nil) else { throw ArchiveError("无法读取临时目录。") }
        let path = String(cString: actual)
        free(actual)
        #if os(macOS)
        let profile = #"""
        (version 1)
        (allow default)
        (deny network*)
        (deny appleevent-send)
        (deny file-write* (require-all
          (require-not (subpath (param "ROOT")))
          (require-not (literal "/dev/null"))))
        """#
        job.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        job.arguments = ["-D", "ROOT=" + path, "-p", profile, executable.path] + arguments
        #else
        job.executableURL = executable
        job.arguments = arguments
        #endif
        job.currentDirectoryURL = directory
        job.environment = ["HOME":path, "TMPDIR":path, "LC_ALL":"en_US.UTF-8", "PATH":"/usr/bin:/bin"]
        let sink = Pipe()
        job.standardOutput = sink
        job.standardError = sink
        let input = Pipe()
        if let password {
            guard password.utf8.count < 4096, !password.contains(where: \.isNewline) else {
                throw ArchiveError("密码过长或含有换行，请检查输入。")
            }
            try input.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
        }
        try input.fileHandleForWriting.close()
        job.standardInput = input
        try job.run()
        lock.lock()
        child = job
        if stopped { terminateLocked() }
        else if requested { suspendLocked() }
        lock.unlock()
        let monitor = DispatchQueue(label:"local.renyi.jieya.space")
        let timer = DispatchSource.makeTimerSource(queue:monitor)
        var diskError: Error?
        var meter = OutputMeter()
        if monitorOutput {
            timer.schedule(deadline:.now(),repeating:.milliseconds(300))
            timer.setEventHandler { [weak self,weak job] in
                guard let self, let job, job.isRunning, diskError == nil, self.pauseState == .running else { return }
                do {
                    try self.space.check(directory)
                    let measurement = meter.read(directory)
                    self.progressState.sample(bytes:measurement?.bytes,currentPath:measurement?.current)
                } catch {
                    diskError = error
                    self.lock.lock()
                    if self.child === job { self.terminateLocked() }
                    self.lock.unlock()
                }
            }
        }
        timer.resume()
        defer {
            lock.lock()
            child = nil
            suspended = false
            lock.unlock()
        }
        var buffer = Data()
        var overflow = false
        var percentages = PercentageReader()
        while true {
            let chunk = autoreleasepool { sink.fileHandleForReading.availableData }
            if chunk.isEmpty { break }
            if overflow { continue }
            buffer.append(chunk)
            if listing && buffer.count > 48 * 1024 * 1024 {
                overflow = true
                buffer = Data()
                lock.lock()
                terminateLocked()
                lock.unlock()
                continue
            }
            if !listing && buffer.count > 65536 { buffer = Data(buffer.suffix(32768)) }
            if let progress { percentages.read(chunk, progress: progress) }
        }
        job.waitUntilExit()
        timer.cancel()
        monitor.sync {}
        try check()
        if let diskError { throw diskError }
        if overflow { throw ArchiveError("压缩包的文件清单过大，已停止处理。") }
        let message = String(decoding: buffer, as: UTF8.self)
        if message.contains("sandbox-exec:") && job.terminationStatus != 0 {
            throw ArchiveError("无法启动受限的解压进程，请检查应用是否完整。")
        }
        return Response(ok: job.terminationStatus == 0, text: message)
    }
}

/// Read the technical listing before writing. Inspect the extracted tree again
/// later as engines can interpret names and link metadata differently.
struct ArchiveEntry: Hashable {
    let path: String
    let directory: Bool
    let size: Int64?
    var encrypted: Bool
}

struct Inventory {
    private(set) var entries = [ArchiveEntry]()
    private(set) var exact = false
    private(set) var selectionIssue: String?
    private init() {}

    func selecting(_ selection: Set<ArchiveEntry>) throws -> Inventory {
        if let selectionIssue { throw ArchiveError(selectionIssue) }
        guard !selection.isEmpty, selection.isSubset(of:Set(entries)) else {
            throw ArchiveError("清单已变动，请重新预览后选择。")
        }
        var subset = Inventory()
        subset.format = format
        subset.volumes = volumes
        subset.trailing = trailing
        subset.exact = true
        subset.entries = entries.filter(selection.contains)
        subset.count = selection.count
        subset.encrypted = subset.entries.contains(where: { $0.encrypted })
        for entry in subset.entries where !entry.directory {
            guard let size = entry.size else { throw ArchiveError("无法核对所选文件大小，请改用整包解压。") }
            subset.regularCount += 1
            subset.sizes.append(size)
            subset.bytes += size
        }
        return subset
    }

    // 7-Zip treats a directory argument as recursive. Only pass a folder
    // when it is an empty leaf, never a partially selected parent.
    func selectionArguments(in folder: URL) throws -> [String] {
        guard exact else { return [] }
        var parents = Set<String>()
        for entry in entries {
            if let slash = entry.path.lastIndex(of:"/") {
                var prefix = String(entry.path[..<slash])
                while parents.insert(prefix).inserted, let cut = prefix.lastIndex(of:"/") {
                    prefix = String(prefix[..<cut])
                }
            }
        }
        let names = entries.filter { !$0.directory || !parents.contains($0.path) }.map(\.path)
        let list = folder.child(UUID().uuidString + ".txt")
        try Data(names.joined(separator:"\n").utf8).write(to:list,options:.withoutOverwriting)
        return ["-spd","-ssc","-r-","-scsUTF-8","-i@" + list.path]
    }
    var format = ""
    var volumes = 1
    var trailing = false
    var encrypted = false
    var bytes: Int64 = 0
    var sizeKnown = true
    var sizes: [Int64] = []
    var count = 0
    var duplicate = false
    var regularCount = 0
    init(_ listing: String, check: () throws -> Void = {}, inspectPath: (([Substring]) -> Void)? = nil) throws {
        var inEntries = false
        var names = Set<String>()
        let unsafe = ArchiveError("压缩包包含越界路径或链接，已停止解压。")
        // A directory may have both "Folder = +" and DOS or Unix attributes,
        // and 7z may emit its attributes after the size. Count each entry once.
        var entry: (path:String,directory:Bool,size:Int64?,locked:Bool)?
        func finishEntry() throws {
            guard let entry else { return }
            entries.append(ArchiveEntry(path:entry.path,directory:entry.directory,size:entry.size,encrypted:entry.locked))
            guard !entry.directory else { return }
            regularCount += 1
            guard let size = entry.size else { sizeKnown = false; return }
            guard size <= Int64.max - bytes else { throw ArchiveError("压缩包标注的文件大小过大。") }
            bytes += size
            sizes.append(size)
        }
        // Avoid allocating a second array of millions of lines for large listings.
        var remaining = listing[...]
        // Archive comments may span multiple lines, including separator
        // and path lookalikes. Entry comments are single-line in -slt.
        if let divider = listing.range(of:"\n----------\n",options:.backwards),
           let comment = listing[..<divider.lowerBound].range(of:"\nComment = ") {
            remaining = (String(listing[..<comment.lowerBound]) + listing[divider.lowerBound...])[...]
        }
        while !remaining.isEmpty {
            let line = remaining.prefix { !$0.isNewline }
            remaining = remaining[line.endIndex...].dropFirst()
            if line.isEmpty { continue }
            if line == "----------" { inEntries = true; continue }
            if line.hasPrefix("Encrypted = +") { encrypted = true; entry?.locked = true }
            if !inEntries {
                if line.hasPrefix("Type = ") { format = line.dropFirst(7).lowercased() }
                if line.hasPrefix("Volumes = "), let value = Int(line.dropFirst(10)) {
                    volumes = max(volumes,value)
                }
                if line.hasPrefix("Tail Size = "), let value = Int(line.dropFirst(12)), value > 0 { trailing = true }
                continue
            }
            if line.hasPrefix("Path = ") {
                try finishEntry()
                let path = line.dropFirst(7).replacingOccurrences(of: "\\", with: "/")
                let parts = path.split(separator: "/")
                guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
                      !parts.contains(".."), parts.count <= 120,
                      parts.first?.hasSuffix(":") != true else { throw unsafe }
                let clean = parts.joined(separator:"/")
                if !names.insert(nameKey(clean)).inserted { duplicate = true }
                if clean != String(line.dropFirst(7)) || parts.contains(".") || clean.contains(where: { $0.isNewline }) {
                    selectionIssue = "路径无法逐项精确匹配，请改用整包解压。"
                }
                entry = (clean,false,nil,false)
                count += 1
                if count % 128 == 0 { try check() }
                if count > 100_000 { throw ArchiveError("文件数超过 10 万，已停止解压。") }
                if let inspectPath, FilenamePassword.hasLabel(path) {
                    inspectPath(parts)
                }
            } else if line.hasPrefix("Folder = +") {
                entry?.directory = true
            } else if line.hasPrefix("Size = ") {
                // Single-stream formats can omit the path or the unpacked size.
                if entry == nil && ["gzip", "bzip2", "xz", "zstd"].contains(format) {
                    entry = ("",false,nil,false)
                    count += 1
                }
                let field = line.dropFirst(7)
                if let size = Int64(field) {
                    guard size >= 0 else { throw ArchiveError("压缩包标注的文件大小无效。") }
                    entry?.size = size
                } else if !field.isEmpty && field.allSatisfy(\.isNumber) {
                    throw ArchiveError("压缩包标注的文件大小过大。")
                }
            } else if line.hasPrefix("Attributes = ") || line.hasPrefix("Mode = ") {
                if line.hasPrefix("Attributes = "), line.dropFirst(13).prefix(while: { $0 != " " }).contains("D") {
                    entry?.directory = true
                }
                if let field = line.split(separator: " ").last, field.count >= 10 {
                    if field.first == "l" { throw unsafe }
                    if field.first == "d" { entry?.directory = true }
                }
            } else if line.hasPrefix("Alternate Stream = +") {
                throw unsafe
            } else if ["Symbolic Link = ", "Hard Link = ", "Copy Link = "].contains(where: {
                line.hasPrefix($0) && line.count > $0.count
            }) { throw unsafe }
        }
        try finishEntry()
        if duplicate { selectionIssue = "含同名或仅大小写不同的条目，无法安全区分，请改用整包解压。" }
        if !["zip","rar","rar5","7z","tar"].contains(format) {
            selectionIssue = "此格式仅支持整包解压。"
        }
        if format == "split" { throw ArchiveError("无法打开分卷，请确认所有分卷齐全且文件名一致。") }
        guard ["zip","7z","rar","rar5","tar","gzip","bzip2","xz","zstd"].contains(format) else {
            throw ArchiveError("没有识别到支持的压缩格式。")
        }
        guard count > 0 else { throw ArchiveError("压缩包为空，没有可解压的内容。") }
    }
}
