import Foundation

enum OutputTests {
    static func run(bin: URL, root: URL) -> (total: Int, failed: Int) {
        var total = 0, failed = 0
        let data = root.child("data")
        func check(_ label: String, _ test: (URL) throws -> Void) {
            total += 1
            do {
                let dir = root.child("output-\(total)")
                try dir.makeDir()
                try test(dir)
                print("PASS 交付 \(label)")
            } catch {
                failed += 1
                print("FAIL 交付 \(label)  \(error)")
            }
        }
        func engine(_ output: URL? = nil, rename: ((String, String) -> String?)? = nil) -> Unpacker {
            Unpacker(bin:bin, options:Options(output:output), status:{ _,_,_ in }, ask:{ _,_ in nil }, rename:rename)
        }
        let album = data.child("plain/照片.zip")
        let original = Data("original".utf8)
        check("同名非空目录优先编号，保留主名和包内名称") { dir in
            let title = "旅行.2026"
            let source = dir.child(title + ".zip")
            try files.copyItem(at:album, to:source)
            try dir.child(title).makeDir()
            try original.write(to:dir.child(title + "/图片一.txt"))
            let before = try snapshot(dir)
            let row = try engine().run([source]).first
            let after = try snapshot(dir)
            guard row?.source == source, row?.output?.name == title + " (2)",
                  before.allSatisfy({ after[$0.key] == $0.value }),
                  after[title + " (2)/图片一.txt"] == .file(Data("one\n".utf8)),
                  after.count == before.count + 3 else { throw Failure("原件或目录名不符") }
        }
        check("直接写入时在扩展名前编号，保留原件和其他包内文件") { dir in
            let source = dir.child("照片.jpg")
            try files.copyItem(at:data.child("naming/collision.zip"), to:source)
            let archive = try Data(contentsOf:source)
            let result = try engine().run([source])
            guard result.first?.output?.path == dir.path, try snapshot(dir) == [
                "照片.jpg": .file(archive), "照片 (2).jpg": .file(Data("inside".utf8))
            ] else { throw Failure("单文件冲突 \(result.map(\.message))") }
            let other = try OutputNames.vacant(source, file:true, reserved:["照片 (3).jpg"])
            guard other.name == "照片 (4).jpg" else { throw Failure("编号与包内文件冲突") }
        }
        check("直接写入重名文件超长时改用安全目录，原文件名不截断") { dir in
            let source = dir.child(String(repeating:"a", count:251) + ".jpg")
            try files.copyItem(at:data.child("naming/long.zip"), to:source)
            let archive = try Data(contentsOf:source)
            let row = try engine(rename:{ _,reason in reason.contains("过长") ? "照片" : nil }).run([source]).first
            guard row?.output?.name == "照片", try snapshot(dir) == [
                source.name: .file(archive), "照片": .directory, "照片/" + source.name: .file(Data("long name".utf8))
            ] else { throw Failure("重名文件过长时未正常交付 \(row?.message ?? "")") }
        }
        check("保留较长中文、空格、点、表情及用户自取的名称") { dir in
            let stem = "解压结果. " + String(repeating:"旅行", count:44) + " 👩‍💻.S03"
            let file = dir.child(stem + ".zip")
            try files.copyItem(at:data.child("naming/nested.zip"), to:file)
            try original.write(to:dir.child("已有.txt"))
            let row = try engine().run([file]).first
            guard row?.output?.name == stem, row?.warning == false,
                  try snapshot(dir.child(stem)) == [
                    "解压结果.txt": .file(Data("note".utf8)), "照片.jpg": .file(Data("inside".utf8))
                  ] else { throw Failure("外层或内层命名异常 \(row?.message ?? "")") }
        }
        check("三层伪装包沿用最外层主名，同级编号，不改包内文件名") { dir in
            let stem = "样例·旅行"
            let file = dir.child(stem + ".删掉我tar")
            try files.copyItem(at:data.child("naming/" + file.name), to:file)
            let bytes = try Data(contentsOf:file)
            try original.write(to:dir.child("已有.txt"))
            var prompts = 0
            let report = try engine(rename:{ _,_ in prompts += 1; return nil }).run([file]).first
            let photo = Entry.file(Data("inside".utf8))
            guard prompts == 0, report?.output?.name == stem, report?.warning == false,
                  report?.message.contains("解压 3 层") == true,
                  try Data(contentsOf:file) == bytes,
                  try snapshot(dir.child(stem)) == [
                    "外层说明.txt": .file(Data("one".utf8)),
                    stem: .directory, stem + "/中层说明.txt": .file(Data("two".utf8)),
                    stem + "/照片.jpg": photo,
                    stem + " (2)": .directory, stem + " (2)/照片.jpg": photo
                  ] else { throw Failure("多层主名、编号或内容错误") }
        }
        check("手动改名仅确认一次，后续独立任务不沿用该名称") { dir in
            let a = dir.child("A.app.zip"), b = dir.child("B.zip")
            for file in [a,b] { try files.copyItem(at:data.child("naming/unsafe.zip"), to:file) }
            var prompts = 0
            let rows = try engine(rename:{ _,_ in prompts += 1; return "我的目录" }).run([a,b])
            guard prompts == 1, rows.count == 2, rows.allSatisfy({ $0.output != nil && !$0.warning }),
                  dir.child("我的目录/照片.jpg").exists, dir.child("B/照片.jpg").exists,
                  !dir.child("A.app").exists else { throw Failure("改名重复、命名串到下一项或误建应用包") }
        }
        check("三层说明文件合并、自动编号且不覆盖同名的已有结果") { dir in
            let file = dir.child("旅行.zip")
            try files.copyItem(at:data.child("naming/旅行.zip"), to:file)
            try dir.child("旅行").makeDir()
            try original.write(to:dir.child("旅行/照片.jpg"))
            let before = try snapshot(dir)
            let row = try engine().run([file]).first
            let after = try snapshot(dir)
            guard row?.output?.name == "旅行 (2)", row?.message.contains("合并 2 层") == true,
                  before.allSatisfy({ after[$0.key] == $0.value }),
                  try snapshot(dir.child("旅行 (2)")) == [
                    "说明.txt":.file(Data("outer".utf8)), "说明 (2).txt":.file(Data("reserved".utf8)),
                    "说明 (3).txt":.file(Data("middle".utf8)), "说明 (4).txt":.file(Data("inner".utf8)),
                    "照片.jpg":.file(Data("pic".utf8)), "原始分类":.directory,
                    "原始分类/保留.txt":.file(Data("keep".utf8))
                  ] else { throw Failure("合并不符合预期 \(after.keys.sorted())") }
        }
        check("关闭合并恢复原层级，开启时不改动包内同名原始分类") { dir in
            let a = dir.child("旅行.zip"), b = dir.child("原始.zip")
            for file in [a,b] { try files.copyItem(at:data.child("naming/" + file.name),to:file) }
            let off = Unpacker(bin:bin,options:Options(mergeSameName:false),status:{_,_,_ in},ask:{_,_ in nil})
            let result = try off.run([a])
            let other = try engine().run([b])
            guard result.first?.needsAttention == false, other.first?.needsAttention == false,
                  dir.child("旅行/旅行/旅行/照片.jpg").exists,
                  dir.child("原始/原始/说明.txt").exists, dir.child("原始/同名/同名/分类.txt").exists,
                  dir.child("原始/原始 (2)/照片.jpg").exists else { throw Failure("原分类目录被错误合并") }
        }
        check("不创建应用包，不越界，过长或不可用时可重新命名") { dir in
            let file = dir.child("旅行.ApP.zip")
            try files.copyItem(at:album, to:file)
            try original.write(to:dir.child("已有.txt"))
            let invalid = try engine().run([file])
            guard invalid.first?.output == nil, invalid.first?.message.contains("访达") == true,
                  try dir.contents().count == 2 else { throw Failure("误建应用包") }
            var answers = ["../外部", "  ", String(repeating:"a",count:256), "安全名称"]
            var reasons = [String]()
            let row = try engine(rename:{ name, reason in
                reasons.append(reason)
                return name == file.name && !answers.isEmpty ? answers.removeFirst() : nil
            }).run([file]).first
            guard row?.output?.name == "安全名称", answers.isEmpty, reasons.count == 4,
                  reasons[3].contains("过长"), dir.child("安全名称/图片一.txt").exists,
                  !dir.child("旅行.ApP").exists, !root.child("外部").exists, try dir.contents().count == 3
            else { throw Failure("未重新校验输入 \(reasons)") }
        }
        check("目录已被符号链接占用时保留链接并另建目录") { dir in
            let empty = dir.child("无关空目录")
            try empty.makeDir()
            let link = dir.child("照片")
            try files.createSymbolicLink(at:link, withDestinationURL:empty)
            let row = try engine(dir).run([album]).first
            guard row?.output?.name == "照片 (2)", link.kind == .typeSymbolicLink,
                  try empty.contents().isEmpty else { throw Failure("沿链接写入或替换了链接") }
        }
        check("跳过内层命名保留原包及同级内容，禁止回收") { dir in
            let input = data.child("naming/不安全.app.zip")
            try files.copyItem(at:data.child("naming/unsafe.zip"), to:input)
            var recycled = false
            let task = Unpacker(bin:bin,options:Options(output:dir),status:{_,_,_ in},ask:{_,_ in nil},
                                rename:{ _,_ in nil },recycle:{ _ in recycled = true; return 1 })
            let plan = try task.preview([input])
            let row = try task.runPlanned(plan,trash:Set(plan.map(\.id))).first
            guard row?.warning == true, row?.message.contains("危险.app.zip") == true, !recycled,
                  try snapshot(dir) == ["危险.app.zip": .file(Data(contentsOf:data.child("naming/collision.zip"))),
                                        "解压结果.txt": .file(Data("note".utf8))]
            else { throw Failure("跳过内包后原件或旁边的文件丢失") }
        }
        check("使用真实解压流程核对 29%、57%、58% 的文字和进度条") { dir in
            let helpers = dir.child("引擎")
            try helpers.makeDir()
            try files.createSymbolicLink(at:helpers.child("real"), withDestinationURL:bin.child("7zz"))
            let script = """
            #!/bin/sh
            if [ "$1" = x ]; then printf ' 29%%\\r57%%\\r58%%\\n'; fi
            exec "${0%/*}/real" "$@"
            """
            let command = helpers.child("7zz")
            try Data(script.utf8).write(to:command)
            try files.setAttributes([.posixPermissions:0o700], ofItemAtPath:command.path)
            var seen = [String]()
            let task = Unpacker(bin:helpers,options:Options(output:dir),status:{ _,text,fraction in
                if let value = fraction, [0.29,0.57,0.58].contains(value) {
                    seen.append(String(text.split(separator:" ").last ?? ""))
                }
            },ask:{ _,_ in nil })
            let row = try task.run([data.child("time/control.7z")]).first
            guard row?.output != nil, seen == ["29%", "57%", "58%"] else { throw Failure("\(seen)") }
        }
        check("加密 ZIP 的自动、手动失败各有提示，并显示当前包名") { dir in
            let source = data.child("time/locked.zip")
            var labels = [String]()
            let entry = PasswordBook.Entry(id:UUID(),name:"测试",password:"test-wrong")
            let task = Unpacker(bin:bin,options:Options(output:dir),autofill:{ .enabled([entry]) },
                                status:{ _,_,_ in },ask:{ name,prompt in
                labels.append(name + " " + prompt.message)
                return labels.count == 1 ? "again-wrong" : (labels.count == 2 ? "2468" : nil)
            })
            let row = try task.run([source]).first
            guard PasswordPrompt.initial.message == "请输入解压密码", row?.output != nil,
                  labels == ["locked.zip 已有密码不适用，请输入其他密码", "locked.zip 密码错误，请重新输入"]
            else { throw Failure("\(labels) \(row?.message ?? "")") }
        }
        return (total, failed)
    }
}
