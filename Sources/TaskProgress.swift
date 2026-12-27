import Foundation

/// Read from the UI on a timer. The worker and the helper monitor update
/// different fields, never invoking UI code under this lock.
final class TaskProgress {
    struct Snapshot {
        var item = 0, count = 0, level = 0
        var phase = "扫描"
        var file = ""
        var currentPath: String?
        var bytes: Int64 = 0
        var total: Int64?
        var percent: Int?
        var rate: Double?
        var elapsed: TimeInterval = 0
        var remaining: TimeInterval? {
            guard let total, let rate, rate > 0, total > bytes else { return nil }
            return Double(total - bytes) / rate
        }
        // Count only committed or otherwise concluded tasks. A nested
        // archive can introduce more work at any time.
        var completed = 0
    }
    private let lock = NSLock()
    private var state = Snapshot()
    private var origin = ProcessInfo.processInfo.systemUptime
    private var pausedAt: Double?
    private var checkpoint: (Double,Int64) = (0,0)
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private var active: Double { (pausedAt ?? now) - origin }

    var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        var copy = state
        copy.elapsed = active
        if pausedAt != nil { copy.rate = nil }
        return copy
    }

    func suspend(_ flag: Bool) {
        lock.lock(); defer { lock.unlock() }
        if flag && pausedAt == nil { pausedAt = now }
        if !flag, let start = pausedAt {
            origin += now - start
            pausedAt = nil
        }
    }

    func begin(_ index: Int, of count: Int, file: String) {
        lock.lock(); defer { lock.unlock() }
        state = Snapshot(item:index,count:count,file:file,completed:index - 1)
    }

    func phase(_ name: String, file: String? = nil, level: Int? = nil, total: Int64? = nil) {
        lock.lock(); defer { lock.unlock() }
        state.phase = name
        state.currentPath = nil
        if let file { state.file = file }
        if let level { state.level = level }
        state.bytes = 0
        state.percent = nil
        state.total = total
        state.rate = nil
        checkpoint = (active,0)
    }

    func sample(bytes: Int64? = nil, percent: Int? = nil, currentPath: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard pausedAt == nil else { return }
        if let currentPath { state.currentPath = currentPath }
        if let bytes { state.bytes = max(state.bytes,bytes) }
        if let total = state.total, total > 0 {
            if let percent {
                let value = Int64(percent)
                state.bytes = max(state.bytes,(total / 100) * value + (total % 100) * value / 100)
            }
            state.bytes = min(total,state.bytes)
            // Integer division preserves 29/57/58 exactly, even for very
            // large declarations where bytes * 100 would overflow Int64.
            let product = state.bytes.multipliedFullWidth(by:100)
            let measured = Int(total.dividingFullWidth(product).quotient)
            state.percent = max(state.percent ?? 0, min(99,max(measured,percent ?? 0)))
        }
        let interval = active - checkpoint.0
        if interval >= 0.35 {
            state.rate = Double(state.bytes - checkpoint.1) / interval
            checkpoint = (active,state.bytes)
        }
    }
}

struct DiskSpace {
    var available: (URL) throws -> Int64 = { folder in
        let attributes = try files.attributesOfFileSystem(forPath:folder.path)
        guard let bytes = attributes[.systemFreeSize] as? NSNumber else {
            throw ArchiveError("无法确认目标磁盘的可用空间。")
        }
        return bytes.int64Value
    }
    func check(_ folder: URL, reserving bytes: Int64 = 0) throws {
        let free = try available(folder)
        guard free >= 64 * 1024 * 1024, bytes <= free - 64 * 1024 * 1024 else {
            throw ArchiveError("磁盘空间不足，请换一个解压位置。")
        }
    }
}

/// Read the private tree only, without following links. Bound the cost on
/// very large archives, where 7-Zip's percentage is the primary signal.
struct OutputMeter {
    private var previous: [String:Int] = [:]
    private var overLimit = false
    static func bytes(in root: URL) -> Int64? {
        var meter = Self()
        return meter.read(root)?.bytes
    }

    mutating func read(_ root: URL) -> (bytes:Int64,current:String?)? {
        guard !overLimit else { return nil }
        var pending = [String:Int]()
        var growth = 0
        guard let iterator = files.enumerator(at:root,includingPropertiesForKeys:[.isRegularFileKey,.fileSizeKey]) else { return nil }
        var count = 0
        var current: String?
        var bytes: Int64 = 0
        while let url = iterator.nextObject() as? URL {
            count += 1
            if count > 2500 { overLimit = true; previous = [:]; return nil }
            guard let values = try? url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey]) else { return nil }
            if values.isRegularFile == true, let size = values.fileSize, size <= Int64.max - bytes {
                bytes += Int64(size)
                let delta = size - (previous[url.path] ?? 0)
                pending[url.path] = size
                if delta > growth {
                    current = String(url.path.dropFirst(root.path.count + 1))
                    growth = delta
                }
            }
        }
        previous = pending
        return (bytes,current)
    }
}
