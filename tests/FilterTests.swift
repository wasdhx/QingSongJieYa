import Foundation

enum FilterTests {
    static func run(bin: URL, root: URL) -> (total:Int,failed:Int) {
        let data = root.child("data")
        let sample = data.child("filter/作品.zip")
        var total = 0, failed = 0
        func check(_ name: String, _ body: (URL) throws -> Void) {
            total += 1
            do {
                let out = root.child("filter-\(total)")
                try out.makeDir()
                try body(out)
                print("PASS 提示与筛选 \(name)")
            } catch {
                failed += 1
                print("FAIL 提示与筛选 \(name)  \(error)")
            }
        }
        func task(_ out: URL, _ filter: OutputFilter, notes:Bool = true) -> Unpacker {
            Unpacker(bin:bin,options:Options(output:out,passwordNotes:notes,filter:filter),
                     status:{_,_,_ in},ask:{_,_ in nil})
        }
        check("空的提示文件名、GB18030 正文，各自独立，不保存和显示密码") { out in
            var messages = [String](), calls = 0
            let worker = Unpacker(bin:bin,options:Options(output:out,filenamePassword:false),
                autofill:{ calls += 1; return .disabled },status:{ _,s,_ in messages.append(s) },
                ask:{ _,_ in calls += 1; return nil },accepted:{ _,_ in calls += 1 })
            let rows = try worker.run([data.child("note/资料.7z"),data.child("note-text/资料.7z")])
            guard calls == 0, rows.count == 2, rows.allSatisfy({ !$0.needsAttention }),
                  messages.filter({ $0.contains("使用密码提示文件") }).count == 2,
                  !(messages + rows.map(\.message)).joined().contains("Movie 42!"),
                  out.child("资料/片段.MP4").exists, out.child("资料 (2)/片段.MP4").exists
            else { throw Failure("未正确读取独立提示 \(rows.map(\.message))") }
        }
        check("专属提示优先，通用冲突跳过，UTF-16 与单行纯密码") { out in
            let g = Volumes.plain(out.child("示例.zip"))
            try Data("password=one".utf8).write(to:out.child("password.txt"))
            try Data("two".utf8).write(to:out.child("密码.txt"))
            guard try PasswordNotes.read(beside:g,check:{}) == nil else { throw Failure("冲突未跳过") }
            try "提示\n解压密码：A 中文 34!".data(using:.utf16)!.write(to:out.child("示例.zip.密码.txt"))
            try Data("wrong".utf8).write(to:out.child("其他.密码.txt"))
            guard try PasswordNotes.read(beside:g,check:{}) == "A 中文 34!" else { throw Failure("未优先专属提示") }
        }
        check("忽略链接、过大文件、普通 TXT 和同名说明目录") { out in
            let g = Volumes.plain(out.child("示例.zip"))
            let file = out.child("私人.txt")
            try Data("解压密码：secret".utf8).write(to:file)
            try files.createSymbolicLink(at:out.child("密码.txt"),withDestinationURL:file)
            try files.linkItem(at:file,to:out.child("解压密码.txt"))
            try Data(repeating:65,count:65537).write(to:out.child("pwd.txt"))
            try out.child("密码=abc").makeDir()
            guard try PasswordNotes.read(beside:g,check:{}) == nil else { throw Failure("采用了范围外的提示") }
        }
        check("单行内容可含 password 字样，标签可分两行") { out in
            let g = Volumes.plain(out.child("样本.7z"))
            let note = out.child("解压密码.txt")
            for (text, value) in [("MyPassword42", "MyPassword42"), ("解压密码：\r\n\r\nTea 42!", "Tea 42!"),
                                  ("\u{FEFF}解压码为：ABcd", "ABcd")] {
                try Data(text.utf8).write(to:note)
                guard try PasswordNotes.read(beside:g,check:{}) == value else { throw Failure("提示格式未正确识别") }
            }
        }
        check("正文多个标注冲突，开关可单独关闭") { out in
            let g = Volumes.plain(out.child("示例.zip"))
            try Data("解压密码：first\npwd=second".utf8).write(to:out.child("解压密码.txt"))
            guard try PasswordNotes.read(beside:g,check:{}) == nil else { throw Failure("采用了冲突提示") }
            let rows = try task(out,OutputFilter(),notes:false).run([data.child("note-text/资料.7z")])
            guard rows.first?.canRetry == true else { throw Failure("关闭无效") }
        }
        check("提示无效后使用密码本，不污染下一项") { out in
            var used = [UUID](), count = 0
            let entry = PasswordBook.Entry(id:UUID(),name:"测试",password:"2468")
            let dir = out.child("源")
            try dir.makeDir()
            try files.copyItem(at:data.child("password/保密.7z"),to:dir.child("第一.7z"))
            try Data("obsolete".utf8).write(to:dir.child("password.txt"))
            let worker = Unpacker(bin:bin,options:Options(output:out),autofill:{ .enabled([entry]) },
                status:{ _,s,_ in if s.contains("使用密码提示文件") { count += 1 } },
                ask:{_,_ in nil},accepted:{_,source in if case let .saved(id) = source { used.append(id) } })
            let rows = try worker.run([dir.child("第一.7z"),data.child("password/保密.7z")])
            guard count == 1, used == [entry.id,entry.id], rows.allSatisfy({!$0.needsAttention})
            else { throw Failure("提示回退顺序错误") }
        }
        check("扩展名中英文分隔、去点去重、非法值和空选项") { _ in
            guard OutputFilter.extensions(" .Srt, srt； PDF、.Ass  mp3，7Z") == ["srt","pdf","ass","mp3","7z"],
                  OutputFilter.extensions("pdf ../jpg") == nil, OutputFilter.extensions("*.jpg") == nil,
                  !OutputFilter(videos:false,images:false).valid else { throw Failure("输入解析错误") }
        }
        check("内包读取外层 TXT 后仅保留视频，保留现有输出和原件") { out in
            let before = try Data(contentsOf:sample)
            try Data("original".utf8).write(to:out.child("片段.MP4"))
            let row = try task(out,OutputFilter(enabled:true,images:false)).run([sample]).first
            guard row?.needsAttention == false, row?.message.contains("保留 1 个文件") == true,
                  try snapshot(out) == ["片段.MP4":.file(Data("original".utf8)), "作品":.directory,
                    "作品/片段.MP4":.file(Data(contentsOf:data.child("video/普通.mp4")))],
                  try Data(contentsOf:sample) == before else { throw Failure("内容或原件有误 \(row?.message ?? "")") }
        }
        check("只保留图片，集中存放并避开同名和原有编号") { out in
            let row = try task(out,OutputFilter(enabled:true,videos:false,combine:true)).run([sample]).first
            let pictures = try out.child("作品").contents()
            let contents = try pictures.map { try Data(contentsOf:$0) }
            guard row?.needsAttention == false,
                  Set(pictures.map(\.name)) == ["海边.png","海边 (2).png","海边 (3).png","海边 (4).png"],
                  contents.contains(Data("outer".utf8)), contents.contains(Data("another".utf8)),
                  contents.contains(where:{ $0.starts(with:[137,80,78,71]) }),
                  try Data(contentsOf:out.child("作品/海边 (2).png")) == Data("reserved".utf8)
            else { throw Failure("图片丢失或编号有误") }
        }
        check("仅自定义后缀，跨层保留原始分类且不回收原件") { out in
            let filter = OutputFilter(enabled:true,videos:false,images:false,other:["srt","pdf"])
            var calls = 0
            let worker = Unpacker(bin:bin,options:Options(output:out,filter:filter),
                status:{_,_,_ in},ask:{_,_ in nil},recycle:{_ in calls += 1; return 1})
            let plan = try worker.preview([sample])
            let previouslyAllowed = try task(out,OutputFilter()).preview([sample])
            let row = try worker.runPlanned(previouslyAllowed,trash:[plan[0].id]).first
            guard !plan[0].canTrash, previouslyAllowed[0].canTrash, calls == 0, row?.trashed == 0,
                  try snapshot(out) == ["作品":.directory,"作品/字幕.srt":.file(Data("subtitle".utf8)),
                       "原始分类":.directory,"原始分类/字幕.SRT":.file(Data("alt".utf8)),
                       "原始分类/介绍.pdf":.file(Data("pdf".utf8))]
            else { throw Failure("分类、扩展名或回收原件错误") }
        }
        check("同时勾选视频、图片和其他后缀") { out in
            let row = try task(out,OutputFilter(enabled:true,other:["srt"],combine:true)).run([sample]).first
            let items = try out.child("作品").contents()
            guard row?.needsAttention == false, items.count == 7, Set(items.map(\.ext)) == ["srt","mp4","png"]
            else { throw Failure("混合类型有误") }
        }
        check("无匹配时无空输出，可关闭筛选重试") { out in
            let first = try task(out,OutputFilter(enabled:true)).run([data.child("filter/仅有说明.zip")])
            guard first.first?.canRetry == true, try snapshot(out).isEmpty else { throw Failure("意外发布") }
            let next = try task(out,OutputFilter()).runPlanned(RetryBatch.items(from:first))
            guard next.first?.needsAttention == false, out.child("介绍.txt").exists else { throw Failure("未完成重试") }
        }
        check("内层失败保留未解内包及其余内容，明确提示") { out in
            let row = try task(out,OutputFilter(enabled:true,combine:true)).run([data.child("filter/未完成.zip")]).first
            guard row?.warning == true, row?.message.contains("未筛选") == true,
                  out.child("内层.7z").exists, out.child("封面.jpg").exists, out.child("介绍.txt").exists
            else { throw Failure("未解开内包被筛掉") }
        }
        check("筛选阶段取消不发布结果") { out in
            weak var active: Unpacker?
            let worker = Unpacker(bin:bin,options:Options(output:out,filter:OutputFilter(enabled:true)),
                status:{ _,s,_ in if s.contains("正在筛选") { active?.cancel() } },ask:{_,_ in nil})
            active = worker
            do { _ = try worker.run([sample]); throw Failure("没有取消") } catch is CancellationError {}
            guard try snapshot(out).isEmpty, sample.exists else { throw Failure("取消后残留输出") }
        }
        return (total,failed)
    }
}
