import Foundation

extension Options {
    // Only the switches follow the user into the next session. In
    // particular, don't persist paths, a selection, or consent to recycle.
    private static let preferenceKey = "extractionSwitches.v1"
    private static let filterKey = "outputFilter.v1"

    static func restored(from defaults: UserDefaults = .standard) -> Options {
        let flags = defaults.dictionary(forKey: preferenceKey) as? [String: Bool] ?? [:]
        var options = Options()
        options.deep = flags["deep"] ?? options.deep
        options.recursive = flags["recursive"] ?? options.recursive
        options.tidy = flags["tidy"] ?? options.tidy
        options.cross = flags["cross"] ?? options.cross
        options.subfolders = flags["subfolders"] ?? options.subfolders
        options.mergeSameName = flags["mergeSameName"] ?? options.mergeSameName
        options.filenamePassword = flags["filenamePassword"] ?? options.filenamePassword
        options.passwordNotes = flags["passwordNotes"] ?? options.passwordNotes
        options.commentPassword = flags["commentPassword"] ?? options.commentPassword
        if let data = defaults.data(forKey:filterKey),
           let saved = try? JSONDecoder().decode(OutputFilter.self,from:data), saved.valid {
            options.filter = saved
        }
        return options
    }

    func saveSwitches(to defaults: UserDefaults = .standard) {
        defaults.set(["deep": deep, "recursive": recursive, "tidy": tidy,
                      "cross": cross, "subfolders": subfolders, "mergeSameName": mergeSameName,
                      "filenamePassword": filenamePassword, "passwordNotes": passwordNotes, "commentPassword":commentPassword], forKey: Self.preferenceKey)
        if filter.valid, let value = try? JSONEncoder().encode(filter) {
            defaults.set(value,forKey:Self.filterKey)
        }
    }
}

extension BatchItem {
    func matches(_ text: String) -> Bool {
        text.isEmpty || group.pieces.contains { $0.path.localizedStandardContains(text) }
    }
}

extension Report {
    var needsAttention: Bool { output == nil || warning }
    var canRetry: Bool {
        // A missing or ambiguous volume set needs a fresh scan, not another
        // pass through a plan known to be incomplete.
        guard output == nil, let group = retryGroup else { return false }
        return group.problem == nil
    }
}

enum RetryBatch {
    /// Keep the exact set of inputs and order from the original task. Recheck
    /// attachments from scratch and never carry over permission to use Trash.
    static func items(from reports: [Report]) -> [BatchItem] {
        reports.compactMap { row in
            guard row.canRetry, var group = row.retryGroup else { return nil }
            if !group.pieces.allSatisfy({ $0.kind == .typeRegular }) {
                group.problem = "原文件已移动或不可用，请重新添加。"
            }
            return BatchItem(group:group,stamp:row.selectionStamp,protectReason:"重试时保留原件",selection:row.selection)
        }
    }

    static func merged(_ previous: [Report], with updates: [Report]) -> [Report] {
        if previous.isEmpty { return updates }
        let changed = Dictionary(updates.map { ($0.source.path, $0) }, uniquingKeysWith: { _, new in new })
        return previous.map { row in
            row.canRetry ? changed[row.source.path] ?? row : row
        }
    }
}
