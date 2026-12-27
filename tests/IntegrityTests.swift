import Foundation

/// Real listings and synthetic archives. Two optional wrappers model helpers
/// that exit successfully despite returning incomplete or wrong-sized data.
enum IntegrityTests {
    private enum Scenario: String, CaseIterable {
        case movie = "连续解压保留内层 MP4 和其中的内容"
        case trailer = "保留带未处理尾部数据的内包和外层原件"
        case fallback = "文件总大小相同但各文件大小不符时切换引擎"
        case mismatch = "两个引擎均少写文件时不发布结果"
        case child = "清理失败内包的临时内容，保留原包并继续处理其他内包"
        case xz = "无文件名的 XZ 校验通过"
        case bz2 = "无法核对大小的压缩流保留原件"
        case resume = "部分完成后取消只标记剩余任务供重试"
        case password = "默认密码失效时复用本批手动验证的密码"
    }

    static func run(bin: URL, root: URL) -> (total: Int, failed: Int) {
        var failed = 0
        for scenario in Scenario.allCases {
            do {
                try check(scenario, bin:bin, root:root)
                print("PASS 完整性 \(scenario.rawValue)")
            } catch {
                failed += 1
                print("FAIL 完整性 \(scenario.rawValue)  \(error)")
            }
        }
        return (Scenario.allCases.count, failed)
    }

    private static func check(_ scenario: Scenario, bin: URL, root: URL) throws {
        let home = root.child("integrity-" + UUID().uuidString)
        let input = home.child("in")
        let output = home.child("out")
        let build = home.child("build")
        for dir in [input,output,build] { try dir.makeDir() }
        let album = try Data(contentsOf:root.child("data/plain/照片.zip"))
        // A regular RAR exercises both Ziplark and the 7-Zip fallback.
        let dualEngine = scenario == .fallback || scenario == .mismatch
        let main = input.child(dualEngine ? "外层.rar" : "外层.zip")
        var helpers = bin
        var original: Data?
        let payload = Data("Hello, archive!\n".utf8)

        func archive(_ name: String, _ entries: [String:Data]) throws {
            for (path,bytes) in entries { try bytes.write(to:build.child(path),options:.withoutOverwriting) }
            let creation = try Runner(bin:bin).run("7zz",["a",name,"--"] + entries.keys.sorted(),in:build)
            guard creation.ok else { throw Failure("测试包创建失败 \(creation.text)") }
            try files.moveItem(at:build.child(name),to:input.child(name))
        }

        switch scenario {
        case .movie:
            let bytes = try Data(contentsOf:root.child("data/video/演示.mp4"))
            original = bytes
            try archive(main.name,["演示.mp4":bytes])
        case .trailer:
            let bytes = album + Data("extra data".utf8)
            original = bytes
            try archive(main.name,["附件.zip":bytes])
        case .child, .fallback, .mismatch:
            helpers = home.child("模拟引擎")
            try helpers.makeDir()
            if scenario == .child {
                try archive(main.name,["01.zip":album,"02.zip":album])
            } else { try files.copyItem(at:root.child("data/rar/album.rar"),to:main) }
            for executable in ["7zz","ziplark"] {
                let real = helpers.child("real-" + executable)
                try files.createSymbolicLink(at:real,withDestinationURL:bin.child(executable))
                // Both extractors run with the fresh output folder as their cwd.
                // Listings and all unaffected extractions delegate to the real binary.
                let target = scenario == .child ? "01.zip" : main.name
                let broken = executable == "7zz" && scenario == .fallback ? "false" : "true"
                let write = scenario == .fallback ? "printf 123 > a; printf 45678 > b" : "printf 1234 > partial.tmp"
                let script = """
                #!/bin/sh
                set -eu
                for last in "$@"; do :; done
                if [ "\(executable)" = ziplark ]; then last=$2; fi
                if \(broken) && [ "$1" = x ] && [ "${last##*/}" = "\(target)" ]; then
                    \(write)
                    exit 0
                fi
                exec "${0%/*}/real-\(executable)" "$@"
                """
                let command = helpers.child(executable)
                try Data(script.utf8).write(to:command)
                try files.setAttributes([.posixPermissions:0o700],ofItemAtPath:command.path)
            }
        case .xz, .bz2:
            try archive(scenario == .xz ? "plain.txt.xz" : "plain.txt.bz2",["plain.txt":payload])
        case .resume:
            for i in 1...3 { try album.write(to:input.child("\(i).zip")) }
        case .password:
            let locked = root.child("data/password/保密.7z")
            for i in 1...2 { try files.copyItem(at:locked,to:input.child("\(i).7z")) }
        }

        var recycleCalls = 0
        var cleanBeforeNext: Bool?
        var fallback = false
        var prompts = [PasswordPrompt]()
        weak var active: Unpacker?
        let task = Unpacker(bin:helpers,options:Options(output:output),
                            autofill:{ .enabled(scenario == .password ? [
                                PasswordBook.Entry(id:UUID(),name:"测试",password:"invalid")
                            ] : []) },status:{ job,message,_ in
            if scenario == .resume && job.hasPrefix("2 / 3") { active?.cancel() }
            if scenario == .child && message.contains("检查第 2 层 · 02.zip") {
                cleanBeforeNext = (try? snapshot(output).keys.contains { $0.hasSuffix("partial.tmp") }) == false
            }
            if message.contains("重新核对") { fallback = true }
        },ask:{ _,retry in
            prompts.append(retry)
            return scenario == .password && prompts.count == 1 ? "2468" : nil
        },recycle:{ _ in
            recycleCalls += 1
            throw Failure("不允许回收")
        })
        active = task
        let before = try snapshot(input)
        let selected = try task.preview([input])
        let useTrash = [.child,.trailer,.bz2].contains(scenario)
        let reports = try task.runPlanned(selected,trash:useTrash ? Set(selected.map(\.id)) : [])
        guard !reports.isEmpty, try snapshot(input) == before, recycleCalls == 0 else {
            throw Failure("原件有变化或被请求回收")
        }
        let report = reports[0]
        let tree = try snapshot(output)
        let first = Entry.file(Data("one\n".utf8))
        let second = Entry.file(Data("two\n".utf8))
        switch scenario {
        case .movie:
            guard let original, !report.warning, tree["演示.mp4"] == .file(original),
                  tree["外层/第一套/01.txt"] == .file(Data("first\n".utf8)),
                  tree["外层/第二套/01.txt"] == .file(Data("second\n".utf8)), tree.count == 6
            else { throw Failure("视频或附加包内容不符 \(tree.keys) \(report.message)") }
        case .trailer:
            guard let original, report.warning, tree["附件.zip"] == .file(original),
                  tree["外层/图片一.txt"] == first, tree["外层/图片二.txt"] == second,
                  tree.count == 4 else { throw Failure("未保留尾部数据 \(tree.keys) \(report.message)") }
        case .fallback:
            guard fallback, !report.warning, report.message.contains("7-Zip"),
                  tree == ["图片一.txt":first,"图片二.txt":second] else { throw Failure(report.message) }
        case .mismatch:
            guard fallback, report.output == nil, report.retryGroup?.key == main.path, tree.isEmpty,
                  report.message.contains("2 个文件") else { throw Failure(report.message) }
        case .child:
            guard cleanBeforeNext == true, report.warning, report.message.contains("01.zip"),
                  report.message.contains("2 个文件"), tree["01.zip"] == .file(album),
                  tree["外层/图片一.txt"] == first, tree["外层/图片二.txt"] == second,
                  tree.count == 4 else { throw Failure("失败内包处理不符 \(tree.keys) \(report.message)") }
        case .xz, .bz2:
            guard report.warning == (scenario == .bz2), tree == ["plain.txt":.file(payload)]
            else { throw Failure("压缩流处理不符 \(tree.keys) \(report.message)") }
        case .resume:
            guard reports.count == 3, report.output != nil, report.retryGroup == nil,
                  reports.compactMap({ $0.retryGroup?.first.name }) == ["2.zip","3.zip"],
                  reports.dropFirst().allSatisfy({ $0.output == nil && $0.message.contains("已取消") }),
                  tree == ["1":.directory,"1/图片一.txt":first,"1/图片二.txt":second]
            else { throw Failure("取消与重试清单不符 \(reports.map(\.message))") }
        case .password:
            let text = Entry.file(Data("secret test\n".utf8))
            guard prompts == [.automaticFailed], reports.count == 2, reports.allSatisfy({ $0.output != nil }),
                  tree["1/answer.txt"] == text, tree["2/answer.txt"] == text
            else { throw Failure("手输临时密码没有复用 \(prompts) \(reports.map(\.message))") }
        }
    }
}
