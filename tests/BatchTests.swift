import Foundation

/// Test preview and execution together. Every Unpacker here uses a private fake
/// recycler. The only files it may move are allowlisted copies in this test.
enum BatchTests {
    private enum Scenario: String, CaseIterable {
        case selection = "排除普通图片和视频，只解压选中项，默认保留"
        case partial = "只回收选中且勾选回收的包"
        case volumes = "五个目录的分卷一次回收"
        case embedded = "附加压缩包的 MP4 强制保留"
        case password = "跳过密码后保留原件"
        case failure = "同批失败包保留，成功包可回收"
        case cancelled = "取消后不回收"
        case replaced = "预览后被替换的压缩包受保护"
        case lateCancel = "写完结果后取消，保留原件"
        case lateChange = "写完结果后更换原件，不回收替换文件"
        case unavailable = "回收不可用时保留原件和成功结果"
    }

    static func run(bin: URL, root: URL) -> (total: Int, failed: Int) {
        var failed = 0
        for scenario in Scenario.allCases {
            do {
                try verify(scenario, bin: bin, root: root)
                print("PASS 批量 \(scenario.rawValue)")
            } catch {
                failed += 1
                print("FAIL 批量 \(scenario.rawValue)  \(error)")
            }
        }
        return (Scenario.allCases.count, failed)
    }

    private static func verify(_ scenario: Scenario, bin: URL, root: URL) throws {
        let home = root.child("batch-" + UUID().uuidString)
        let input = home.child("input")
        let trash = home.child("recycled")
        let data = root.child("data")
        try input.makeDir()
        try trash.makeDir()
        var options = Options()
        if scenario != .volumes && scenario != .embedded {
            options.output = home.child("out")
            try options.output?.makeDir()
        }

        let album = ["图片一.txt": Data("one\n".utf8), "图片二.txt": Data("two\n".utf8)]
        let plain = ["plain.txt": Data("RAR5 OK\n".utf8)]
        var names = Set<String>()
        var approved = [String]()       // input-relative names for exactly one allowed call
        var published = [String: [String: Data]]()
        var failures = 0
        func add(_ fixture: String, listed: Bool = true) throws {
            let file = data.child(fixture)
            try files.copyItem(at: file, to: input.child(file.name))
            if listed { names.insert(file.name) }
        }
        switch scenario {
        case .selection, .partial:
            try add("plain/照片.zip")
            try add("rar/plain.rar")
            try add("video/普通.png", listed: false)
            try add("video/普通.mp4", listed: false)
            if scenario == .selection {
                published = ["out": album]
            } else {
                try add("nested/分类.zip")
                published = ["out/照片": album, "out/plain": plain]
                approved = ["照片.zip"]
            }
        case .volumes:
            for n in 1...5 {
                let part = String(format: "set.zip.%03d", n)
                let relative = "\(n)/\(part)"
                try input.child("\(n)").makeDir()
                try files.copyItem(at: root.child("volumes/1/" + part), to: input.child(relative))
                approved.append(relative)
            }
            names.insert("set.zip.001")
            published = ["input/set": ["payload.bin": try Data(contentsOf: root.child("volumes/1/payload.bin"))]]
        case .embedded:
            try add("video/演示.mp4")
            published = ["input": ["第一套/01.txt": Data("first\n".utf8), "第二套/01.txt": Data("second\n".utf8)]]
        case .password:
            try add("password/保密.7z")
        case .failure:
            try add("reject/parent.zip")
            try add("rar/plain.rar")
            approved = ["plain.rar"]
            published = ["out/plain": plain]
            failures = 1
        case .cancelled, .replaced, .lateChange, .lateCancel, .unavailable:
            try add("plain/照片.zip")
            if scenario == .unavailable || scenario == .lateChange || scenario == .lateCancel {
                published = ["out": album]
            }
            if scenario == .unavailable { approved = ["照片.zip"] }
        }

        var calls = 0
        var prompts = 0
        var violation: String?
        let allowed = Set(approved.map { input.child($0).path })
        let replacement = try Data(contentsOf: data.child("nested/分类.zip"))
        var intervened = false
        weak var running: Unpacker?
        let task = Unpacker(bin: bin, options: options, status: { _, _, _ in
            guard !intervened, scenario == .lateCancel || scenario == .lateChange,
                  home.child("out/图片二.txt").exists else { return }
            intervened = true
            if scenario == .lateCancel { running?.cancel() }
            else {
                do { try replacement.write(to: input.child("照片.zip"), options: .atomic) }
                catch { violation = "无法模拟更换原件 \(error)" }
            }
        }, ask: { _, _ in
            prompts += 1
            return nil
        }, recycle: { urls in
            calls += 1
            func refuse(_ reason: String) throws -> Never {
                violation = reason
                throw Failure(reason)
            }
            let paths = urls.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
            guard !paths.isEmpty, paths.count == allowed.count, Set(paths) == allowed,
                  urls.allSatisfy({ $0.kind == .typeRegular }) else {
                try refuse("回收范围错误 \(paths)")
            }
            // Publishing the successful job must precede any move, even when
            // another job in this batch has not finished yet.
            for (dir, contents) in published where scenario != .partial || dir == "out/照片" {
                for (name, bytes) in contents {
                    guard (try? Data(contentsOf: home.child(dir).child(name))) == bytes else {
                        try refuse("结果尚未写完整就请求回收 \(dir)/\(name)")
                    }
                }
            }
            if scenario == .unavailable { throw CocoaError(.fileWriteNoPermission) }
            for url in urls { try files.moveItem(at: url, to: trash.child(url.name)) }
            return urls.count
        })

        running = task
        let before = try snapshot(home)
        let items = try task.preview([input])
        guard try snapshot(home) == before, calls == 0 else { throw Failure("预览阶段改动了文件") }
        guard Set(items.map({ $0.group.first.name })) == names,
              Set(items.map(\.id)).count == names.count, items.count == names.count else {
            throw Failure("清单有遗漏或误判 \(items.map { $0.group.first.name })")
        }
        if scenario == .embedded && items[0].canTrash { throw Failure("附加包视频允许回收") }
        if scenario == .volumes && Set(items[0].group.pieces.map(\.path)) != allowed {
            throw Failure("跨目录分卷未归为一组")
        }
        if !approved.isEmpty && !items.contains(where: { $0.canTrash && allowed.contains($0.group.first.path) }) {
            throw Failure("正常包未提供回收选项")
        }

        if scenario == .cancelled { task.cancel() }
        if scenario == .replaced {
            // A different, valid ZIP at the same path must not inherit consent.
            try replacement.write(to: input.child("照片.zip"), options: .atomic)
        }
        var expected = try snapshot(home)
        if scenario == .lateChange { expected["input/照片.zip"] = .file(replacement) }
        if scenario != .unavailable {
            for file in approved {
                expected["recycled/" + (file as NSString).lastPathComponent] = expected.removeValue(forKey: "input/" + file)
            }
        }
        for (dir, contents) in published {
            expected[dir] = .directory
            for (name, bytes) in contents {
                let path = dir + "/" + name
                expected[(path as NSString).deletingLastPathComponent] = .directory
                expected[path] = .file(bytes)
            }
        }

        let result = Result { () throws -> [Report] in
            if scenario == .selection {
                return try task.runPlanned(items.filter { $0.group.first.name == "照片.zip" })
            }
            if scenario == .partial {
                // Supply a stale trash ID for the unchecked item as well.
                let selected = items.filter { $0.group.first.name != "分类.zip" }
                let ids = Set(items.filter { $0.group.first.name != "plain.rar" }.map(\.id))
                return try task.runPlanned(selected, trash: ids)
            }
            return try task.runPlanned(items, trash: Set(items.map(\.id)))
        }

        if let violation { throw Failure(violation) }
        if !intervened && (scenario == .lateChange || scenario == .lateCancel) {
            throw Failure("没有到达解压成功后、回收之前的检查点")
        }
        guard calls == (approved.isEmpty ? 0 : 1) else { throw Failure("回收调用次数错误 \(calls)") }
        if scenario == .password && prompts == 0 { throw Failure("未请求密码") }
        let actual = try snapshot(home)
        guard actual == expected else {
            let changed = Set(actual.keys).union(expected.keys).filter { actual[$0] != expected[$0] }
            throw Failure("原件、回收或解压结果不符 \(changed.sorted())  \(result)")
        }
        if published.isEmpty {
            if case let .success(reports) = result, reports.contains(where: { $0.output != nil }) {
                throw Failure("未完成的任务误报成功")
            }
        } else {
            let reports = try result.get()
            let folders = reports.compactMap { $0.output?.resolvingSymlinksInPath().path }
            let moved = scenario == .unavailable ? 0 : approved.count
            guard reports.count == published.count + failures,
                  reports.reduce(0, { $0 + $1.trashed }) == moved,
                  scenario != .unavailable || reports.first?.warning == true,
                  folders.sorted() == published.keys.map({ home.child($0).path }).sorted() else {
                throw Failure("解压报告不符 \(reports.map(\.message))")
            }
        }
    }
}
