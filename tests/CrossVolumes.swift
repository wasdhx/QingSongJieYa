import Foundation

/// Each test selects one outer folder, never an individual part.
enum CrossVolumeChecks {
    private enum Archive { case zip, seven, disks }
    private enum Layout {
        case normal, numberedFolders, nested, independent, missing, duplicate
        case explicitEmpty, explicitBusy, occupied
    }

    static func run(bin: URL, root: URL) -> (total: Int, failed: Int) {
        var total = 0
        var failed = 0
        func check(_ label: String, _ format: Archive = .zip, _ layout: Layout = .normal,
                   suffix: (Int) -> String = { String(format: ".zip.%03d", $0) }) {
            total += 1
            do {
                try verify(bin: bin, source: root.child("volumes"), folder: root.child("cross-\(total)"),
                           format: format, layout: layout, suffix: suffix)
                print("PASS 跨目录 \(label)")
            } catch {
                failed += 1
                print("FAIL 跨目录 \(label)  \(error)")
            }
        }

        check("ZIP .zip.001")
        check("ZIP .zip.001随机中文x") { String(format: ".zip.%03d随机中文x", $0) }
        check("7z .7z.001.乱码", .seven) {
            String(format: ".7z.%03d.乱码", $0) + ["q", "雪", "H", "海", "y"][$0 - 1]
        }
        check("无格式名 .001.奇怪") { String(format: ".%03d.奇怪", $0) }
        check("ZIP .zip02") { String(format: ".zip%02d", $0) }
        check("Info-ZIP .z01 至 .z04 与 .zip", .disks) { $0 == 5 ? ".zip" : String(format: ".z%02d", $0) }
        check("完全改名，按文件夹 01 至 05 排序", .zip, .numberedFolders) {
            [".晴岚", ".陌上", ".浮云", ".朝夕", ".疏影"][$0 - 1]
        }
        for kind in [Archive.zip,.seven,.disks] {
            check("无可见卷号、无序目录，校验卷序 \(kind)", kind) {
                [".云莱", ".xuA9", ".雾凇", ".Yxy", ".涟漪"][$0 - 1]
            }
        }
        check("共同父目录位于所选目录内", .zip, .nested)
        check("五套同名完整分卷各自解压", .zip, .independent)
        check("缺少第三卷", .zip, .missing)
        check("两个内容不同的第三卷", .zip, .duplicate)
        check("用户指定空目录", .zip, .explicitEmpty)
        check("用户指定非空目录", .zip, .explicitBusy)
        check("同名目录已有文件", .zip, .occupied)
        return (total, failed)
    }

    private static func verify(bin: URL, source: URL, folder: URL, format: Archive, layout: Layout,
                               suffix: (Int) -> String) throws {
        let input = folder.child("下载")
        let base = layout == .nested ? input.child("合集") : input
        // No hints in the directory names except in the explicit ordering case.
        let names = ["冬至", "白露", "小满", "春分", "立秋"]
        func subfolder(_ number: Int) -> URL {
            base.child(layout == .numberedFolders ? String(format: "%02d", number) : names[number - 1])
        }
        func copy(_ part: Int, set: Int = 1, to dir: URL) throws {
            let raw: String
            switch format {
            case .zip: raw = String(format: "set.zip.%03d", part)
            case .seven: raw = String(format: "set.7z.%03d", part)
            case .disks: raw = part == 5 ? "disks.zip" : String(format: "disks.z%02d", part)
            }
            try dir.makeDir()
            try files.copyItem(at: source.child("\(set)/\(raw)"), to: dir.child("资源" + suffix(part)))
        }

        for i in [4, 1, 5, 3, 2] {
            if layout == .independent {
                for j in 1...5 { try copy(j, set: i, to: subfolder(i)) }
            } else if layout != .missing || i != 3 {
                try copy(i, to: subfolder(i))
            }
        }
        if layout == .duplicate { try copy(3, set: 2, to: base.child("另一个来源")) }

        var options = Options()
        var outputs = [(directory: URL, set: Int)]()
        switch layout {
        case .missing, .duplicate:
            break
        case .independent:
            outputs = (1...5).map { (subfolder($0), $0) }
        case .explicitEmpty, .explicitBusy:
            let target = folder.child("指定位置")
            try target.makeDir()
            options.output = target
            if layout == .explicitBusy { try Data("existing".utf8).write(to: target.child("保留.txt")) }
            outputs = [(layout == .explicitEmpty ? target : target.child("资源"), 1)]
        case .occupied:
            try base.child("资源").makeDir()
            try Data("existing".utf8).write(to: base.child("资源/payload.bin"))
            outputs = [(base.child("资源 (2)"), 1)]
        default:
            outputs = [(base.child("资源"), 1)]
        }

        var expected = try snapshot(folder)
        for (directory, set) in outputs {
            let relative = String(directory.path.dropFirst(folder.path.count + 1))
            let bytes = try Data(contentsOf: source.child("\(set)/payload.bin"))
            expected[relative] = .directory
            expected[relative + "/payload.bin"] = .file(bytes)
        }
        let engine = Unpacker(bin: bin, options: options, status: { _, _, _ in }, ask: { _, _ in nil })
        let result = Result { try engine.run([input]) }
        let actual = try snapshot(folder)
        let detail = result.map { $0.map(\.message).joined(separator: " / ") }
        let message = (try? detail.get()) ?? String(describing: detail)
        guard actual == expected else {
            let changed = Set(actual.keys).union(expected.keys).filter { actual[$0] != expected[$0] }
            throw Failure("原件、目录或解压内容不符 \(changed.sorted())  \(message)")
        }
        if outputs.isEmpty {
            if case let .success(reports) = result {
                guard !reports.isEmpty, reports.allSatisfy({ $0.output == nil && !$0.message.isEmpty }) else {
                    throw Failure("应拒绝缺卷或冲突 \(message)")
                }
            }
        } else {
            let reports = try result.get()
            let paths = reports.compactMap { $0.output?.resolvingSymlinksInPath().path }
            guard reports.count == outputs.count, paths.sorted() == outputs.map({ $0.directory.path }).sorted() else {
                throw Failure("错误的输出报告 \(paths)  \(message)")
            }
        }
    }
}
