import Foundation

enum StageTwoTests {
    static func run(bin: URL, root: URL) -> (total:Int,failed:Int) {
        let data = root.child("data")
        let inputs = data.child("stage2")
        var total = 0, failed = 0
        func check(_ title: String, _ test: (URL) throws -> Void) {
            total += 1
            do {
                let out = root.child("stage2-case-\(total)")
                try out.makeDir()
                let before = try snapshot(inputs)
                try test(out)
                guard try snapshot(inputs) == before,
                      try !out.contents().contains(where: { $0.name.hasPrefix(".jieya-") }) else {
                    throw Failure("样本变动或暂存残留")
                }
                print("PASS 阶段二 \(title)")
            } catch {
                failed += 1
                print("FAIL 阶段二 \(title)  \(error)")
            }
        }
        func task(_ out: URL, secret: String? = nil) -> Unpacker {
            Unpacker(bin:bin,options:Options(output:out),batchPassword:secret,status:{ _,_,_ in },ask:{ _,_ in nil })
        }

        check("压缩模式仅读取文件元数据，同一路径去重") { out in
            let dir = out.child("素材")
            try dir.makeDir()
            try Data([1,2,3]).write(to:dir.child("无效.zip"))
            try files.createSymbolicLink(at:dir.child("链接"),withDestinationURL:dir)
            let before = try snapshot(inputs)
            let prep = PackingPreparation()
            let result = try prep.run([dir,dir.child("无效.zip")])
            guard result.files == 1, result.directories == 1, result.bytes == 3, result.outputBytes == 0,
                  result.skipped == 1, try snapshot(inputs) == before else { throw Failure("压缩统计不符") }
            prep.runner.cancel()
            do { _ = try prep.run([dir]); throw Failure("未取消") } catch is CancellationError {}
        }
        check("目录关联按真实来源生效，同名目录、冲突、关闭、删除和替换") { out in
            let a = out.child("一/同名"), b = out.child("二/同名")
            try a.makeDir(); try b.makeDir()
            let folder = out.child("测试密码本")
            let book = PasswordBook(directory:folder)
            try book.save(name:"A",password:"wrong",makeDefault:true)
            try book.save(name:"B",password:"2468",makeDefault:false)
            let x = book.entries[0].id, y = book.entries[1].id
            try book.associate(a,with:x); try book.associate(b,with:y)
            try book.load()
            guard book.preferredID(for:[a]) == x, book.preferredID(for:[b]) == y,
                  book.preferredID(for:[a,b]) == nil, book.preferredID(for:[a,out]) == nil else { throw Failure("关联冲突") }
            let locked = b.child("来源.7z")
            try files.copyItem(at:data.child("password/保密.7z"),to:locked)
            var tries = 0
            let engine = Unpacker(bin:bin,options:Options(output:a),directoryPassword:book.preferredID,
                                  autofill:{book.autofill},status:{ _,s,_ in if s.contains("自动填写") { tries += 1 } },
                                  ask:{ _,_ in nil })
            guard try engine.run([locked]).first?.output != nil, tries == 1 else { throw Failure("按输出目录匹配") }
            try book.setAutomaticEnabled(false)
            guard book.preferredID(for:[a]) == nil else { throw Failure("关闭仍生效") }
            try book.setAutomaticEnabled(true)
            try files.moveItem(at:a,to:out.child("移走")); try a.makeDir()
            try book.remove(id:y)
            guard book.preferredID(for:[a]) == nil, book.folders(for:y).isEmpty else { throw Failure("失效关联仍生效") }
        }
        check("本批密码优先、提示回退和跨批次清除") { out in
            var calls = [String](), prompted = [PasswordPrompt]()
            let worker = Unpacker(bin:bin,options:Options(output:out),batchPassword:"2468",
                                  status:{ _,s,_ in calls.append(s) },ask:{ _,p in prompted.append(p); return nil })
            let row = try worker.run([inputs.child("注释.zip")])[0]
            guard row.output != nil, calls.contains(where:{$0.contains("本批密码")}),
                  !calls.joined().contains("2468"), !row.message.contains("2468"), prompted.isEmpty,
                  try worker.run([data.child("password/保密.7z")])[0].output == nil,
                  prompted == [.initial] else { throw Failure("临时密码串批或泄漏") }
            let fallback = task(out,secret:"不适用")
            guard try fallback.run([inputs.child("注释.zip")])[0].output != nil else { throw Failure("没有回退到注释") }
        }
        check("注释与清单隔离，条目注释、冲突及关闭开关") { out in
            let worker = task(out)
            let preview = try worker.inspect(worker.preview([inputs.child("注释.zip")])[0])
            guard preview.inventory.regularCount == 2, preview.inventory.encrypted,
                  !preview.inventory.entries.contains(where:{ $0.path == "假路径" }), try snapshot(out).isEmpty
            else { throw Failure("注释污染清单") }
            for name in ["冲突.zip","条目.zip"] {
                let url = inputs.child(name)
                guard ArchiveScan.commentPassword(url) == nil, try worker.run([url])[0].output == nil else { throw Failure(name) }
            }
            let off = Unpacker(bin:bin,options:Options(output:out,commentPassword:false),status:{ _,_,_ in },ask:{ _,_ in nil })
            guard try off.run([inputs.child("注释.zip")])[0].output == nil else { throw Failure("注释开关") }
        }
        check("媒体识别优先，保留原名、自选后缀、附加包视频") { out in
            let filter = OutputFilter(enabled:true,videos:true,images:false,other:["srt"],recognizeContent:true)
            let worker = Unpacker(bin:bin,options:Options(output:out,filter:filter),status:{ _,_,_ in },ask:{ _,_ in nil })
            let result = try worker.run([inputs.child("识别.zip")])[0]
            guard !result.needsAttention, out.child("视频.jpg").exists, out.child("原视频.mp4").exists,
                  out.child("字面.srt").exists, !out.child("伪装.jpg").exists, !out.child("无后缀").exists,
                  OutputFilter.media(data.child("video/普通.png")) == .image else { throw Failure(result.message) }
            let images = OutputFilter(enabled:true,videos:false,images:true,recognizeContent:true)
            let other = Unpacker(bin:bin,options:Options(output:out,recursive:false,filter:images),status:{_,_,_ in},ask:{_,_ in nil})
            guard let folder = try other.run([inputs.child("识别.zip")])[0].output,
                  try folder.contents().map(\.name) == ["无后缀"] else { throw Failure("错后缀或伪装包误判") }
        }
        check("第三层跳过后只继续失败分支，沿用外层名，保留成功同级") { out in
            let row = try task(out).run([inputs.child("三层.zip")])[0]
            guard let branch = row.inner.first, row.warning, branch.level == 3, branch.group.first.exists else {
                throw Failure("没有定位第三层 \(row.message)")
            }
            let existing = try snapshot(out)
            let plan = try branch.plan()
            let worker = Unpacker(bin:bin,options:Options(),batchPassword:"2468",status:{_,_,_ in},ask:{_,_ in nil})
            let resumed = try worker.runPlanned([plan],trash:[plan.id])[0]
            let now = try snapshot(out)
            guard let folder = resumed.output, folder.name.hasPrefix("三层"), folder.child("answer.txt").exists,
                  !plan.canTrash, branch.group.first.exists, existing.allSatisfy({ now[$0.key] == $0.value }),
                  existing.keys.contains(where:{ $0.hasSuffix("同级.txt") }) else { throw Failure(resumed.message) }
            let original = try Data(contentsOf:branch.group.first)
            try original.write(to:branch.group.first,options:.atomic)
            guard (try? branch.plan()) == nil else { throw Failure("接受了被替换的内包") }
        }
        check("整理后的第三层分卷核对整组身份，缺卷拒绝") { out in
            let row = try task(out).run([inputs.child("三层分卷.zip")])[0]
            guard let branch = row.inner.first, branch.group.pieces.count == 3,
                  try branch.plan().group.pieces.allSatisfy(\.exists) else { throw Failure(row.message) }
            try files.moveItem(at:branch.group.pieces[1],to:out.child("移走的卷"))
            guard (try? branch.plan()) == nil else { throw Failure("缺卷后仍允许继续") }
        }
        check("只解选定路径，通配符、空目录、同名、内包和原件保护") { out in
            var recycled = false
            let filter = OutputFilter(enabled:true,videos:true,images:false,combine:true)
            let worker = Unpacker(bin:bin,options:Options(output:out,filter:filter),status:{_,_,_ in},
                                  ask:{_,_ in nil},recycle:{_ in recycled = true; return 1})
            let preview = try worker.inspect(worker.preview([inputs.child("选择.zip")])[0])
            let wanted: Set<String> = ["甲/报告 [1]*?.txt","@注.txt","-参数.txt","空目录","分类/内包.zip"]
            guard try snapshot(out).isEmpty, preview.rows.contains(where:{ $0.path == "甲" && $0.members.count == 2 }) else {
                throw Failure("预览产生输出或目录缺失")
            }
            let plan = try preview.plan(Set(preview.inventory.entries.filter{ wanted.contains($0.path) }))
            let row = try worker.runPlanned([plan],trash:[plan.id])[0]
            guard let dir = row.output, !row.warning, !recycled, !plan.canTrash,
                  try Set(snapshot(dir).keys) == wanted.union(["甲","分类"]),
                  try Data(contentsOf:dir.child("甲/报告 [1]*?.txt")) == Data("right".utf8) else { throw Failure(row.message) }
        }
        for (path,target) in [("stage2/vol/secret.7z.002","answer.txt"),("stage2/注释.zip","answer.txt"),
                              ("rar/album.rar","图片一.txt"),("video/演示.mp4","内层.其他"),
                              ("splitzip/包.zip.002","payload.bin")] {
            check("预览与手选 \(path)") { out in
                let worker = task(out,secret:"2468")
                let item = try worker.preview([data.child(path)])[0]
                let preview = try worker.inspect(item)
                guard try snapshot(out).isEmpty else { throw Failure("预览提前发布") }
                let chosen = try preview.plan(Set(preview.inventory.entries.filter{ $0.path == target }))
                let row = try task(out,secret:"2468").runPlanned([chosen])[0]
                guard let folder = row.output, try folder.contents().map(\.name) == [target],
                      row.engines == ["7-Zip"], row.elapsed > 0 else { throw Failure(row.message) }
            }
        }
        check("加密清单输入、同名提示、越界路径拒绝") { out in
            var prompts = 0
            let worker = Unpacker(bin:bin,options:Options(output:out),status:{_,_,_ in},ask:{_,_ in prompts += 1; return "2468"})
            let encrypted = try worker.inspect(worker.preview([data.child("password/保密.7z")])[0])
            let ambiguous = try worker.inspect(worker.preview([inputs.child("重名.zip")])[0])
            let unsafe = try worker.preview([data.child("reject/parent.zip")])[0]
            guard prompts == 1, encrypted.inventory.entries.contains(where:\.encrypted),
                  ambiguous.inventory.selectionIssue != nil, (try? ambiguous.plan(Set(ambiguous.inventory.entries))) == nil,
                  (try? worker.inspect(unsafe)) == nil, try snapshot(out).isEmpty else { throw Failure("预览边界错误") }
        }
        check("可用空间不足时不发布，不改动目标原有内容") { out in
            let old = out.child("已有")
            try Data("keep".utf8).write(to:old)
            let worker = Unpacker(bin:bin,options:Options(output:out),space:DiskSpace(available:{ _ in 64*1024*1024+1 }),
                                  status:{_,_,_ in},ask:{_,_ in nil})
            let row = try worker.run([inputs.child("选择.zip")])[0]
            guard row.output == nil, row.message.contains("空间不足"), try snapshot(out) == ["已有":.file(Data("keep".utf8))]
            else { throw Failure(row.message) }
        }
        check("取消后分类并保留手选计划，换位置仍只解所选") { out in
            let worker = task(out)
            let preview = try worker.inspect(worker.preview([inputs.child("选择.zip")])[0])
            let chosen = try preview.plan(Set(preview.inventory.entries.filter { $0.path == "@注.txt" }))
            worker.cancel()
            do { _ = try worker.runPlanned([chosen]); throw Failure("未取消") } catch is CancellationError {}
            let retry = RetryBatch.items(from:worker.cancelledReports)
            guard worker.cancelledReports.first?.cancelled == true, retry.first?.selection == chosen.selection,
                  try snapshot(out).isEmpty else { throw Failure("丢失手选清单") }
            let second = out.child("换位置")
            try second.makeDir()
            guard let dir = try task(second).runPlanned(retry)[0].output, try dir.contents().map(\.name) == ["@注.txt"]
            else { throw Failure("重试误解整包") }
        }
        check("模拟引擎把所选文件写到等大错误路径，必须拒绝交付") { out in
            let original = task(out)
            let preview = try original.inspect(original.preview([inputs.child("选择.zip")])[0])
            let plan = try preview.plan(Set(preview.inventory.entries.filter { $0.path == "@注.txt" }))
            let helpers = root.child("错路径引擎")
            try helpers.makeDir()
            let command = helpers.child("7zz")
            try files.createSymbolicLink(at:helpers.child("real"),withDestinationURL:bin.child("7zz"))
            let script = """
            #!/bin/sh
            if [ "$1" = "x" ]; then printf at > wrong.txt; exit 0; fi
            exec "${0%/*}/real" "$@"
            """
            try Data(script.utf8).write(to:command)
            try files.setAttributes([.posixPermissions:0o700],ofItemAtPath:command.path)
            let worker = Unpacker(bin:helpers,options:Options(output:out),status:{_,_,_ in},ask:{_,_ in nil})
            let row = try worker.runPlanned([plan])[0]
            guard row.output == nil, row.message.contains("路径"), try snapshot(out).isEmpty else { throw Failure(row.message) }
        }
        check("已选原件被替换时拒绝交付，目标不可写时保留已有文件") { out in
            let sample = root.child("替换.zip")
            let bytes = try Data(contentsOf:inputs.child("选择.zip"))
            try bytes.write(to:sample)
            let worker = task(out)
            let preview = try worker.inspect(worker.preview([sample])[0])
            let plan = try preview.plan(Set(preview.inventory.entries.filter { $0.path == "@注.txt" }))
            try bytes.write(to:sample,options:.atomic)
            guard try worker.runPlanned([plan])[0].output == nil, try snapshot(out).isEmpty else { throw Failure("接受替换") }
            let existing = out.child("已有文件")
            try Data([1,2]).write(to:existing)
            try files.setAttributes([.posixPermissions:0o500],ofItemAtPath:out.path)
            defer { try? files.setAttributes([.posixPermissions:0o700],ofItemAtPath:out.path) }
            if !files.isWritableFile(atPath:out.path) {
                guard try task(out).run([sample])[0].output == nil, try snapshot(out) == ["已有文件":.file(Data([1,2]))]
                else { throw Failure("无写权限仍交付") }
            }
        }
        return (total,failed)
    }
}
