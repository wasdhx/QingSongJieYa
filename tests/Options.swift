import Foundation

/// Additional end-to-end tests. Only use the temporary directories created by run.sh.
enum WorkflowChecks {
    struct Failed: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(bin: URL, data: URL, root: URL) throws -> Int {
        var passed = 0
        func expect(_ condition: Bool, _ name: String) throws {
            guard condition else { throw Failed(message:name) }
            print("PASS \(name)")
            passed += 1
        }
        func output() throws -> URL {
            let dir = root.child(UUID().uuidString)
            try dir.makeDir()
            return dir
        }
        func program(_ options: Options) -> Unpacker {
            Unpacker(bin:bin,options:options,status:{ _,_,_ in },ask:{ _,_ in nil })
        }
        let movie = data.child("video/演示.mp4")
        let original = try Data(contentsOf:movie)
        let album = data.child("plain/照片.zip")
        let dir1 = try output()
        let r1 = try program(Options(output:dir1,deep:false)).run([movie])
        try expect(r1.first?.output == nil && (try? dir1.contents().isEmpty) == true, "关闭附加包识别")
        let dir2 = try output()
        let r2 = try program(Options(output:dir2,recursive:false)).run([movie])
        try expect(r2.first?.output != nil && ArchiveScan.header(dir2.child("内层.其他")) == .zip, "关闭连续解压后保留内层")
        let dir3 = try output()
        let r3 = try program(Options(output:dir3,tidy:false)).run([album])
        try expect(r3.first?.output?.child("相册/照片/图片一.txt").exists == true, "关闭整理后保留原始目录")
        let dir4 = try output()
        let dir5 = try output()
        try files.copyItem(at:movie,to:dir4.child("影片.mp4"))
        try files.copyItem(at:album,to:dir4.child("相册.zip"))
        try files.copyItem(at:data.child("splitzip"),to:dir4.child("分卷"))
        let r4 = try program(Options(output:dir5)).run([dir4,dir4.child("分卷/包.zip.003")])
        let paths = ["影片/第一套/01.txt","影片/第二套/01.txt","相册/图片二.txt","包/payload.bin"]
        try expect(r4.count == 3 && r4.allSatisfy { $0.output != nil } && paths.allSatisfy { dir5.child($0).exists },
                   "文件夹批量解压与分卷去重")
        let dir6 = try output()
        var retries = [PasswordPrompt]()
        let task = Unpacker(bin:bin,options:Options(output:dir6),status:{ _,_,_ in },ask:{ _,retry in
            retries.append(retry)
            if retries.count > 2 { return nil }
            return retry == .manualFailed ? "2468" : "wrong"
        })
        let r5 = try task.run([data.child("password/保密.7z")])
        try expect(retries == [.initial,.manualFailed] && r5.first?.output?.child("answer.txt").exists == true, "输入错误密码后重试")
        let dir7 = try output()
        var cancel: Unpacker?
        cancel = Unpacker(bin:bin,options:Options(output:dir7),status:{ _,_,part in
            if part != nil { cancel?.cancel() }
        },ask:{ _,_ in nil })
        var stopped = false
        do { _ = try cancel?.run([movie]) } catch is CancellationError { stopped = true }
        cancel = nil
        try expect(stopped && (try? dir7.contents().isEmpty) == true && (try? Data(contentsOf:movie)) == original,
                   "取消时清理临时目录并保留原件")
        let dir8 = try output()
        let reserved = dir8.child("照片")
        try reserved.makeDir()
        let r6 = try program(Options(output:dir8)).run([album])
        let r7 = try program(Options(output:dir8)).run([album])
        try expect(r6.first?.output?.path == reserved.path && r7.first?.output?.path == dir8.child("照片 (2)").path &&
                   reserved.child("图片一.txt").exists && dir8.child("照片 (2)/图片一.txt").exists,
                   "同名空目录复用和重复解压避让")
        let local = root.child("本机密码本测试")
        let vault = PasswordBook(directory:local)
        try vault.save(name:"第一条",password:"not-default",makeDefault:false)
        let sample = data.child("password/保密.7z")
        var prompts = 0
        var stored = 0
        let manual = Unpacker(bin:bin,options:Options(output:try output()),status:{_,_,_ in},ask:{ _,_ in
            prompts += 1
            return prompts == 1 ? "invalid" : (prompts == 2 ? "2468" : nil)
        },accepted:{ _,source in
            guard case let .manual(secret) = source else { return }
            stored += 1
            try? vault.save(name:"第二条",password:secret,makeDefault:true)
        })
        let written = try manual.run([sample])
        try expect(written.first?.output != nil && prompts == 2 && stored == 1 && vault.defaultPassword == "2468",
                   "只有验证成功的密码才保存为默认值")
        let reopened = PasswordBook(directory:local)
        try reopened.load()
        prompts = 0
        let auto = Unpacker(bin:bin,options:Options(output:try output()),autofill:{ reopened.autofill },
                            status:{_,_,_ in},ask:{ _,_ in prompts += 1; return nil })
        let automatic = try auto.run([sample])
        try expect(automatic.first?.output?.child("answer.txt").exists == true && prompts == 0,
                   "重新加载本地密码本后自动解压，无需手选")
        try reopened.setDefault(id:reopened.entries.first?.id)
        var used: UUID?
        let fallback = Unpacker(bin:bin,options:Options(output:try output()),autofill:{ reopened.autofill },
                                status:{_,_,_ in},ask:{ _,_ in prompts += 1; return nil },accepted:{ _,source in
            if case let .saved(id) = source { used = id }
        })
        let fallbackRows = try fallback.run([sample])
        try expect(fallbackRows.first?.output != nil && prompts == 0 && used == reopened.entries.last?.id &&
                   reopened.defaultPassword == "not-default", "常用密码不适用时自动使用下一条，保留常用设置")
        try reopened.remove(id:reopened.entries[1].id)
        var sawRetry = false
        let retry = Unpacker(bin:bin,options:Options(output:try output()),autofill:{ reopened.autofill },
                             status:{_,_,_ in},ask:{ _,again in sawRetry = again == .automaticFailed; prompts += 1; return prompts == 1 ? "2468" : nil })
        let recovered = try retry.run([sample])
        try expect(recovered.first?.output != nil && sawRetry && prompts == 1 && reopened.defaultPassword == "not-default",
                   "默认密码错误时提示重试，未勾选时保留原默认密码")

        let suite = "jieya.tests.\(UUID().uuidString)"
        guard let prefs = UserDefaults(suiteName:suite) else { throw Failed(message:"无法创建测试偏好") }
        defer { prefs.removePersistentDomain(forName:suite) }
        let initial = Options.restored(from:prefs)
        try expect(initial.deep && initial.recursive && initial.tidy && initial.cross && initial.subfolders &&
                   initial.mergeSameName && initial.filenamePassword && initial.passwordNotes && !initial.filter.enabled,
                   "首次启动可读提示，默认保留所有类型")
        prefs.set(["recursive":false], forKey:"extractionSwitches.v1")
        let migrated = Options.restored(from:prefs)
        try expect(!migrated.recursive && migrated.mergeSameName && migrated.filenamePassword &&
                   migrated.passwordNotes && !migrated.filter.enabled, "旧偏好保留，筛选默认关闭")
        let savedTypes = OutputFilter(enabled:true,videos:false,other:["srt","pdf"],combine:true)
        Options(output:dir2,deep:false,recursive:false,tidy:false,cross:false,subfolders:false,
                mergeSameName:false,filenamePassword:false,passwordNotes:false,filter:savedTypes).saveSwitches(to:prefs)
        let restored = Options.restored(from:prefs)
        try expect(!restored.deep && !restored.recursive && !restored.tidy && !restored.cross &&
                   !restored.subfolders && !restored.mergeSameName && !restored.filenamePassword &&
                   !restored.passwordNotes && restored.filter == savedTypes &&
                   restored.output == nil, "记住开关及筛选类型，重启不带入指定输出位置")

        let inputs = try output()
        let destination = try output()
        let extracted = inputs.child("已完成.zip")
        try files.copyItem(at:album,to:extracted)
        for i in 1...3 {
            let part = "包.zip.00\(i)"
            let dir = inputs.child("卷\(i)")
            try dir.makeDir()
            try files.copyItem(at:data.child("splitzip").child(part),to:dir.child(part))
        }
        let plan = try program(Options()).preview([inputs])
        guard let pieces = plan.first(where:{ $0.group.split }) else { throw Failed(message:"缺少分卷") }
        let actualSize = try pieces.group.pieces.reduce(Int64(0)) { try $0 + Int64(Data(contentsOf:$1).count) }
        try expect(pieces.group.pieces.count == 3 && pieces.stamp?.byteCount == actualSize,
                   "分卷体积包含不同文件夹的所有卷")
        try expect(pieces.matches("卷2/包.ZIP.002") && !pieces.matches("已完成") &&
                   plan.filter { $0.matches("已完成") }.count == 1, "搜索匹配非首卷的文件名和路径")
        // Force only the split job to fail after the scan, then put the volume
        // back. A new unrelated compressed file must not enter the retry batch.
        let removed = inputs.child("卷2/包.zip.002")
        let temporary = root.child("临时保留第二卷")
        try files.moveItem(at:removed,to:temporary)
        let first = try program(Options(output:destination)).runPlanned(plan,trash:[pieces.id])
        try expect(first.count == 2 && first.filter(\.canRetry).map(\.source) == [pieces.group.first] &&
                   first.first(where:{ $0.source == extracted })?.output != nil, "失败组可重试，成功组不重复")
        try files.moveItem(at:temporary,to:removed)
        try files.copyItem(at:album,to:inputs.child("新增.zip"))
        let pending = RetryBatch.items(from:first)
        try expect(pending.count == 1 && pending[0].group.pieces == pieces.group.pieces && !pending[0].canTrash &&
                   pending[0].attachment == nil, "重试只沿用原分组，不继承回收选择")
        let again = try program(Options(output:destination)).runPlanned(pending)
        let final = RetryBatch.merged(first,with:again)
        try expect(final.map(\.source) == first.map(\.source) && final.allSatisfy { !$0.needsAttention } &&
                   (try? destination.contents().count) == 2 && destination.child("包/payload.bin").exists &&
                   pieces.group.pieces.allSatisfy(\.exists), "补回原分卷后重试成功，合并报告且没有重复输出")
        let missing = try program(Options(output:destination)).run([data.child("missing/包.zip.003")])
        try expect(missing.first?.output == nil && RetryBatch.items(from:missing).isEmpty,
                   "已知缺卷的分组需重新扫描")
        let stopFolder = try output()
        let encrypted = try output()
        for name in ["1.7z","2.7z"] { try files.copyItem(at:sample,to:encrypted.child(name)) }
        var asks = 0
        weak var current: Unpacker?
        let stopAtPassword = Unpacker(bin:bin,options:Options(output:stopFolder),status:{_,_,_ in},ask:{_,_ in
            asks += 1
            current?.cancel()
            return nil
        })
        current = stopAtPassword
        let before = try snapshot(encrypted)
        var cancelledBatch = false
        do { _ = try stopAtPassword.run([encrypted]) } catch is CancellationError { cancelledBatch = true }
        try expect(asks == 1 && cancelledBatch && (try? snapshot(encrypted)) == before &&
                   (try? stopFolder.contents().isEmpty) == true, "从密码框取消整批，无后续弹窗或残留文件")
        return passed
    }
}
