import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ detail: String) { description = detail }
}

enum Entry: Equatable {
    case directory, file(Data)
}

// Include hidden files and empty directories so leftover staging files fail the test.
// Never follow a link produced by the extractor.
func snapshot(_ folder: URL, prefix: String = "") throws -> [String: Entry] {
    var tree = [String: Entry]()
    let fm = FileManager.default
    for url in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
        let path = prefix + url.lastPathComponent
        let type = try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        switch type {
        case .typeDirectory:
            tree[path] = .directory
            tree.merge(try snapshot(url, prefix: path + "/")) { old, _ in old }
        case .typeRegular:
            tree[path] = .file(try Data(contentsOf: url))
        default:
            throw Failure("发现链接或非常规文件 \(path)")
        }
    }
    return tree
}

private enum Destination { case separate, besideInput, newFolder }
private enum Outcome {
    case unpack([String: Data], Destination)
    case skip, reject
}

private struct Check {
    let fixture: String
    let outcome: Outcome
    let siblings: Bool
    let password: String?

    init(_ path: String, _ result: Outcome, siblings: Bool = false, password: String? = nil) {
        fixture = path
        outcome = result
        self.siblings = siblings
        self.password = password
    }

    func run(bin: URL, data: URL, root: URL) throws {
        let fm = FileManager.default
        let source = data.appendingPathComponent(fixture)
        let input = root.appendingPathComponent("待解压")
        let target = root.appendingPathComponent("指定 空文件夹")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        if siblings {
            try fm.copyItem(at: source.deletingLastPathComponent(), to: input)
        } else {
            try fm.createDirectory(at: input, withIntermediateDirectories: false)
            try fm.copyItem(at: source, to: input.appendingPathComponent(source.lastPathComponent))
        }
        let selected = input.appendingPathComponent(source.lastPathComponent)
        guard fm.fileExists(atPath: selected.path) else { throw Failure("缺少样本 \(fixture)") }
        let separate: Bool
        switch outcome {
        case .unpack(_, let dest): separate = dest == .separate
        default: separate = true
        }
        if separate { try fm.createDirectory(at: target, withIntermediateDirectories: false) }
        var expected = try snapshot(root)
        var prompts = 0
        let options = Options(output: separate ? target : nil, deep: true, recursive: true, tidy: true)
        let engine = Unpacker(bin: bin, options: options, status: { _, _, _ in }, ask: { _, _ in
            prompts += 1
            return prompts == 1 ? password : nil
        })

        var reports = [Report]()
        var runError: Error?
        do { reports = try engine.run([selected]) } catch { runError = error }
        let actual = try snapshot(root)
        for (path, entry) in expected where actual[path] != entry {
            throw Failure("原件丢失或被修改 \(path)")
        }
        let detail = runError?.localizedDescription ?? reports.map(\.message).joined(separator: " / ")
        switch outcome {
        case .skip:
            guard runError == nil, reports.count <= 1, reports.first?.output == nil else {
                throw Failure("应跳过普通文件 \(detail)")
            }
        case .reject:
            guard runError != nil || (reports.count == 1 && reports[0].output == nil && !detail.isEmpty) else {
                throw Failure("应报告失败 \(detail)")
            }
        case let .unpack(contents, destination):
            guard runError == nil, reports.count == 1, let folder = reports[0].output else {
                throw Failure("未正确解压，收到 \(reports.count) 条报告 \(detail)")
            }
            let output = folder.resolvingSymlinksInPath().standardizedFileURL
            let relative: String
            switch destination {
            case .separate: relative = target.lastPathComponent
            case .besideInput: relative = input.lastPathComponent
            case .newFolder:
                relative = input.lastPathComponent + "/" + output.lastPathComponent
                guard expected[relative] == nil else { throw Failure("未新建目录") }
                expected[relative] = .directory
            }
            guard output.path == root.appendingPathComponent(relative).standardizedFileURL.path else {
                throw Failure("输出目录错误 \(folder.path)，应为 \(relative)")
            }
            for (file, bytes) in contents {
                let path = relative + "/" + file
                if file.contains("/") { expected[(path as NSString).deletingLastPathComponent] = .directory }
                expected[path] = .file(bytes)
            }
        }
        if password != nil && prompts == 0 { throw Failure("加密包未请求密码") }
        guard actual == expected else {
            let changed = Set(actual.keys).union(expected.keys).filter { actual[$0] != expected[$0] }
            throw Failure("目录结构或文件内容不符 \(changed.sorted())")
        }
    }
}

@main
private enum Smoke {
    static func main() {
        guard CommandLine.arguments.count == 3 else { print("Use tests/run.sh [engine-directory]"); exit(2) }
        let bin = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
        let data = root.appendingPathComponent("data")
        guard let payload = try? Data(contentsOf: root.appendingPathComponent("expected.bin")),
              payload.count == 160 * 1024 else { print("缺少分卷数据对照文件"); exit(1) }
        let split = Outcome.unpack(["payload.bin": payload], .separate)
        let categories = ["第一套/01.txt": Data("first\n".utf8), "第二套/01.txt": Data("second\n".utf8)]
        let checks = [
            Check("rar/plain.rar", .unpack(["plain.txt": Data("RAR5 OK\n".utf8)], .separate)),
            Check("rar/资源.改后缀", .unpack(["结果.txt": Data("RAR5 OK\n".utf8)], .besideInput)),
            Check("plain/照片.zip", .unpack(["图片一.txt": Data("one\n".utf8), "图片二.txt": Data("two\n".utf8)], .besideInput)),
            Check("nested/分类.zip", .unpack(categories, .separate)),
            Check("video/演示.mp4", .unpack(categories, .separate)),
            Check("video/已经改名.rar", .unpack(categories, .separate)),
            Check("split7/包.7z.002", split, siblings: true),
            Check("splitzip/包.zip.003", split, siblings: true),
            Check("compact/包.zip02", split, siblings: true),
            Check("short/包.zip.02", split, siblings: true),
            Check("renamed/包.7z.002删除", split, siblings: true),
            Check("z01/包.z02", split, siblings: true),
            Check("conflict/新文件.zip", .unpack(["结果.txt": Data("new\n".utf8)], .newFolder), siblings: true),
            Check("password/保密.7z", .unpack(["answer.txt": Data("secret test\n".utf8)], .separate), password: "2468"),
            Check("password/保密.7z", .reject, password: "incorrect"),
            Check("video/普通.mp4", .skip),
            Check("plain/普通.txt", .skip),
            Check("missing/包.zip.003", .reject, siblings: true),
            Check("reject/parent.zip", .reject),
            Check("reject/link.zip", .reject)
        ]
        var failed = 0
        for (index, check) in checks.enumerated() {
            let label = check.fixture + (check.password == "incorrect" ? "（错误密码）" : "")
            do {
                try check.run(bin: bin, data: data, root: root.appendingPathComponent("case-\(index)"))
                print("PASS \(label)")
            } catch {
                failed += 1
                print("FAIL \(label)  \(error)")
            }
        }
        let cross = CrossVolumeChecks.run(bin: bin, root: root)
        let batch = BatchTests.run(bin: bin, root: root)
        let integrity = IntegrityTests.run(bin: bin, root: root)
        let stamps = TimestampTests.run(bin:bin, root:root)
        let names = VolumeNameTests.run(bin:bin, root:root)
        let output = OutputTests.run(bin:bin, root:root)
        let autofill = AutofillTests.run(bin:bin, root:root)
        let filters = FilterTests.run(bin:bin, root:root)
        let stageTwo = StageTwoTests.run(bin:bin,root:root)
        let suites = [cross, batch, integrity, stamps, names, output, autofill, filters, stageTwo]
        failed += suites.reduce(0) { $0 + $1.failed }
        do {
            let extra = try WorkflowChecks.run(bin:bin,data:data,root:root)
            let total = checks.count + suites.reduce(0) { $0 + $1.total } + extra
            print("\(total - failed)/\(total) 通过")
        } catch {
            print("FAIL \(error.localizedDescription)")
            failed += 1
        }
        if failed != 0 { exit(1) }
    }
}
