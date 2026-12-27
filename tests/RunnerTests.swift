import Foundation

@main
private enum RunnerTests {
    static func check(_ ok: Bool, _ name: String) {
        guard ok else { print("FAIL \(name)"); exit(1) }
        print("PASS \(name)")
    }

    // Launch this disposable test binary through the same sandbox as the engines.
    // A slow helper will eventually exit by itself so regressions can't hang CI.
    static func simulate(_ mode: String) throws {
        let out = FileHandle.standardOutput
        switch mode {
        case "cancel", "overflow":
            signal(SIGTERM, SIG_IGN)
            if mode == "cancel" {
                try out.write(contentsOf: Data("  1%".utf8))
            } else {
                let block = Data(repeating: 65, count: 1024 * 1024)
                for _ in 0..<49 { try out.write(contentsOf: block) }
            }
            sleep(5)
            try Data().write(to: URL(fileURLWithPath: "./\(mode).late"))
        case "password":
            guard let password = readLine(), password == "假测试 密码", readLine() == nil,
                  !CommandLine.arguments.contains(where: { $0.contains(password) }),
                  !ProcessInfo.processInfo.environment.values.contains(where: { $0.contains(password) })
            else { exit(2) }
            try out.write(contentsOf: Data("ok".utf8))
        case "verbose":
            let block = Data(repeating: 65, count: 256 * 1024)
            try out.write(contentsOf: block)
            try FileHandle.standardError.write(contentsOf: Data("Unsupported Method".utf8))
            exit(2)
        default:
            exit(2)
        }
    }

    static func main() throws {
        if let mode = CommandLine.arguments.dropFirst().first { return try simulate(mode) }
        let binary = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let root = binary.parent.child("临时目录")
        try root.makeDir()
        var parser = Runner.PercentageReader()
        var seen: [Int] = []
        for fragment in ["Path = 99%照片.zip\n  3", "7%\u{8}\u{8}  42%\r41%", "\r101%\r100", "%"] {
            parser.read(Data(fragment.utf8)) { seen.append($0) }
        }
        check(seen == [37, 42, 100], "识别分段进度并忽略文件名中的百分比")
        parser = Runner.PercentageReader()
        seen = []
        for fragment in ["  2", "9%\r57", "%\r57%\r58%"] {
            parser.read(Data(fragment.utf8)) { seen.append($0) }
        }
        check(seen == [29, 57, 58], "保留 7-Zip 报出的整数百分比，忽略重复值")

        // Use the monitor callback only after the real helper has started.
        // Hold the callback briefly, check that bytes and active time freeze,
        // then release or cancel. No signal targets an unrelated process.
        if CommandLine.arguments.count == 1, let source = ProcessInfo.processInfo.environment["JIEYA_ENGINE_TESTS"] {
            let bin = URL(fileURLWithPath:source)
            for name in ["7zz","ziplark"] {
                for cancel in [false,true] {
                    let out = root.child(UUID().uuidString)
                    try out.makeDir()
                    let sample = binary.parent.child(name == "7zz" ? "pause.zip" : "pause.rar")
                    let args = name == "7zz" ? ["x","-y","-bsp1","--",sample.path] : ["x",sample.path,"-o",out.path,"--json"]
                    let engine = Runner(bin:bin)
                    var checked = false
                    engine.space = DiskSpace(available:{ [weak engine] folder in
                        if let engine, !checked {
                            engine.pause(true)
                            usleep(30_000)
                            let before = engine.progressState.snapshot.elapsed
                            let size = OutputMeter.bytes(in:folder)
                            usleep(170_000)
                            checked = engine.pauseState == .paused && size == OutputMeter.bytes(in:folder) &&
                                abs(engine.progressState.snapshot.elapsed - before) < 0.02
                            if cancel { engine.cancel() } else { engine.pause(false) }
                        }
                        return Int64.max
                    })
                    var completed = false
                    do { completed = try engine.run(name,args,in:out,monitorOutput:true).ok }
                    catch is CancellationError { completed = false }
                    let correct = cancel ? engine.cancelled() && !completed :
                        completed && OutputMeter.bytes(in:out) == 16 * 1024 * 1024
                    check(checked && correct,"\(name) 暂停冻结写入和计时，随后" + (cancel ? "取消" : "继续"))
                }
            }
        }
        let lowSpace = Runner(bin:binary.parent)
        lowSpace.space = DiskSpace(available:{ _ in 1024 })
        var rejected = false
        do { _ = try lowSpace.run(binary.name,["cancel"],in:root,monitorOutput:true) }
        catch let error as ArchiveError { rejected = error.message.contains("空间不足") }
        check(rejected && !root.child("cancel.late").exists,"运行时可用空间过低，回收子进程")
        let clock = TaskProgress()
        clock.begin(2,of:4,file:"a.rar")
        clock.phase("解压",level:3,total:1000)
        usleep(380_000)
        clock.sample(bytes:290)
        let snapshot = clock.snapshot
        check(snapshot.percent == 29 && snapshot.bytes == 290 && snapshot.rate != nil &&
              snapshot.remaining != nil && snapshot.completed == 1 && snapshot.level == 3,"按实际写入计算百分比、速度与剩余时间")
        for value in [29,57,58] {
            clock.sample(bytes:Int64(value * 10))
            check(clock.snapshot.percent == value,"按写入字节精确显示 \(value)%")
        }
        clock.phase("未知大小")
        clock.sample(bytes:80,percent:12)
        check(clock.snapshot.percent == nil && clock.snapshot.remaining == nil && clock.snapshot.bytes == 80,
              "未知总量不推算百分比或剩余时间")

        let task = Runner(bin: binary.parent)
        var cancelled = false
        do {
            _ = try task.run(binary.name, ["cancel"], in: root) { _ in task.cancel() }
        } catch is CancellationError { cancelled = true }
        check(cancelled && !root.child("cancel.late").exists, "取消不响应退出请求的解压进程")
        let runner = Runner(bin: binary.parent)
        var overflow = false
        do {
            _ = try runner.run(binary.name, ["overflow"], in: root, listing: true)
        } catch let error as ArchiveError { overflow = error.message.contains("清单过大") }
        check(overflow && !root.child("overflow.late").exists, "中止超过 48 MiB 的清单并回收进程")
        let password = try runner.run(binary.name, ["password"], in: root, password: "假测试 密码")
        check(password.ok && password.text == "ok", "密码仅通过标准输入传递，结束后关闭输入")
        let verbose = try runner.run(binary.name, ["verbose"], in: root)
        check(!verbose.ok && verbose.text.utf8.count <= 65536 && verbose.failure.message.contains("算法"),
              "大段输出保留末尾错误信息")

        for (format, marker) in [("7z", "Attributes = D"), ("zip", "Folder = +\nAttributes = D drwxr-xr-x"),
                                 ("tar", "Folder = +\nMode = drwxr-xr-x"), ("Rar5", "Folder = +")] {
            let summary = try Inventory("""
                Type = \(format)
                ----------
                Path = 目录
                Size = 0
                \(marker)

                Path = 目录/空文件
                Size = 0

                Path = 目录/文本
                Size = 42
                """)
            check(summary.count == 3 && summary.regularCount == 2 && summary.sizeKnown &&
                  summary.bytes == 42 && summary.sizes == [0, 42], "\(format) 目录及零字节文件计数")
        }
        let xz = try Inventory("Type = xz\n----------\nSize = 26\nPacked Size = 52\n")
        let bz = try Inventory("Type = bzip2\n----------\nSize = \nPacked Size = \n")
        check(xz.regularCount == 1 && xz.sizes == [26] && xz.sizeKnown &&
              bz.regularCount == 1 && bz.sizes.isEmpty && !bz.sizeKnown, "单流清单缺失文件名或大小")
        let partial = try Inventory("Type = zip\n----------\nPath = a\nSize = ?\nPath = b\nSize = 1\n")
        check(!partial.sizeKnown && partial.regularCount == 2 && partial.sizes == [1], "未知大小不能当作空文件")
        let huge = "Type = zip\n----------\nPath = a\nSize = \(Int64.max)\nPath = b\nSize = 1\n"
        check((try? Inventory(huge)) == nil, "拒绝总大小溢出的清单")
    }
}
