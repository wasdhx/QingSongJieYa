import Foundation

/// Exercise only locally created archives and a disposable password book.
enum AutofillTests {
    static func run(bin: URL, root: URL) -> (total: Int, failed: Int) {
        let data = root.child("data")
        let encrypted = data.child("password/保密.7z")
        let lockedZIP = data.child("time/locked.zip")
        let nested = data.child("password/外层.zip")
        let book = PasswordBook(directory:root.child("自动填写测试密码本"))
        var total = 0, failed = 0
        func check(_ name: String, _ body: (URL) throws -> Void) {
            total += 1
            do {
                let out = root.child("autofill-\(total)")
                try out.makeDir()
                try body(out)
                print("PASS 密码本 \(name)")
            } catch {
                failed += 1
                print("FAIL 密码本 \(name)  \(error)")
            }
        }

        check("ZIP 外层与 7z 内层分别用已保存的密码，无需手输") { out in
            try book.save(name:"内层",password:"2468",makeDefault:false)
            try book.save(name:"外层",password:"1357",makeDefault:false)
            try book.save(name:"常用",password:"other",makeDefault:true)
            let ids = book.entries.map(\.id)
            var accepted = [UUID](), messages = [String]()
            var prompts = 0
            let task = Unpacker(bin:bin,options:Options(output:out),autofill:{ book.autofill },
                                status:{ _,text,_ in messages.append(text) },
                                ask:{ _,_ in prompts += 1; return nil },accepted:{ _,source in
                if case let .saved(id) = source {
                    accepted.append(id)
                    try? book.recordSuccess(id:id)
                }
            })
            let before = try Data(contentsOf:nested)
            let rows = try task.run([nested])
            try book.load()
            let status = (messages + rows.map(\.message)).joined()
            guard prompts == 0, accepted == [ids[1],ids[0]], rows.first?.needsAttention == false,
                  book.defaultID == ids[2], book.entries.map(\.useCount) == [1,1,0],
                  !book.entries.contains(where:{ status.contains($0.password) }),
                  try snapshot(out) == ["answer.txt":.file(Data("secret test\n".utf8))],
                  try before == Data(contentsOf:nested) else { throw Failure("分层填写、计数或文件核对失败") }
        }

        check("重复记录合并尝试，成功后停止，未指定常用时按成功次数排序") { out in
            try book.setDefault(id:nil)
            let correct = book.entries[0].id
            let another = book.entries[1].id
            try book.recordSuccess(id:another)
            try book.save(name:"相同值",password:"1357",makeDefault:true)
            var progress = [String]()
            var accepted = [UUID]()
            let task = Unpacker(bin:bin,options:Options(output:out),autofill:{ book.autofill },status:{ _,text,_ in
                if text.contains("自动填写密码") { progress.append(String(text.suffix(5))) }
            },ask:{ _,_ in nil },accepted:{ _,source in
                if case let .saved(id) = source { accepted.append(id) }
            })
            let row = try task.run([lockedZIP]).first
            try book.setDefault(id:nil)
            guard row?.needsAttention == false, progress == ["1 / 3","2 / 3"], accepted == [correct],
                  book.orderedEntries.first?.id == another, try snapshot(out) == ["sample.txt":.file(Data("midnight\n".utf8))]
            else { throw Failure("未按显示顺序去重或没有及时停止") }
        }

        check("已保存密码全部不符才提示，手动输错再问，批内复用不写入密码本") { out in
            let vault = PasswordBook(directory:root.child("手输测试密码本"))
            for i in 1...3 { try vault.save(name:"样本\(i)",password:"unused-\(i)",makeDefault:i == 2) }
            var attempts = 0, duringPrompt = [Int](), prompts = [PasswordPrompt](), confirmed = 0
            let task = Unpacker(bin:bin,options:Options(output:out),autofill:{ vault.autofill },status:{ _,text,_ in
                if text.contains("自动填写密码") { attempts += 1 }
            },ask:{ _,prompt in
                duringPrompt.append(attempts)
                prompts.append(prompt)
                return prompts.count == 1 ? "wrong" : (prompts.count == 2 ? "2468" : nil)
            },accepted:{ _,value in if case .manual = value { confirmed += 1 } })
            let rows = try task.run([encrypted,lockedZIP])
            try vault.load()
            guard prompts == [.automaticFailed,.manualFailed], duringPrompt == [3,3], attempts == 7,
                  rows.count == 2, rows.allSatisfy({ !$0.needsAttention }), confirmed == 1,
                  vault.entries.map(\.useCount) == [0,0,0] else { throw Failure("自动填写与手动输入切换失败") }
        }

        check("关闭自动尝试后每个加密包都询问，未加密包不请求密码") { out in
            try book.setAutomaticEnabled(false)
            try book.load()
            var requests = 0, prompts = [PasswordPrompt]()
            let task = Unpacker(bin:bin,options:Options(output:out),autofill:{ requests += 1; return book.autofill },
                                status:{ _,_,_ in },ask:{ _,prompt in
                prompts.append(prompt)
                return prompts.count <= 2 ? "2468" : nil
            })
            let rows = try task.run([encrypted,lockedZIP,data.child("plain/照片.zip")])
            guard requests == 2, prompts == [.initial,.initial], rows.count == 3,
                  rows.allSatisfy({ !$0.needsAttention }) else { throw Failure("关闭开关后仍有自动填写") }
        }

        check("自动填写中取消，保留原件，清理临时文件且不请求手输") { out in
            try book.setAutomaticEnabled(true)
            let original = try Data(contentsOf:lockedZIP)
            var calls = 0, prompts = 0, confirmed = 0
            weak var active: Unpacker?
            let task = Unpacker(bin:bin,options:Options(output:out),autofill:{ book.autofill },status:{ _,text,_ in
                if text.contains("自动填写密码") { calls += 1; active?.cancel() }
            },ask:{ _,_ in prompts += 1; return nil },accepted:{ _,_ in confirmed += 1 })
            active = task
            do {
                _ = try task.run([lockedZIP])
                throw Failure("没有响应取消")
            } catch is CancellationError {}
            guard calls == 1, prompts == 0, confirmed == 0, try snapshot(out).isEmpty,
                  try original == Data(contentsOf:lockedZIP) else { throw Failure("取消后异常") }
        }
        check("只识别明确标注，保留大小写、空格、中文、符号与域名") { _ in
            for (name, expected) in [
                ("解压密码123456.txt", "123456"), ("解压密码：abc123.txt", "abc123"),
                ("解压密码是888888.txt", "888888"), ("密码=ABC123.txt", "ABC123"),
                ("【解压密码：1234】.txt", "1234"), ("password=Tea 42!A.txt", "Tea 42!A"),
                ("解压密码：www.example.com.txt", "www.example.com"),
                ("解压密码：测试123/图片.jpg", "测试123"), ("提示[Password: a+b=C#].txt", "a+b=C#")
            ] {
                var hint = FilenamePassword()
                hint.readEntry(name.split(separator:"/"))
                guard hint.value == expected else { throw Failure("未正确识别显式标注") }
            }
            var hint = FilenamePassword()
            for other in ["无密码.txt","解压密码.txt","密码提示.txt","20260101.jpg","资料【密码=内层】.zip"] {
                hint.readEntry(other.split(separator:"/"))
                guard hint.value == nil else { throw Failure("误读无关文件名") }
            }
            hint.read("密码=one")
            hint.read("密码=two")
            hint.read("密码=one")
            guard hint.value == nil else { throw Failure("冲突标注不应被采用") }
        }
        check("文件名标注优先，每层独立，不进密码本或手输缓存") { out in
            var lookups = 0, saved = 0, attempts = 0, manual = 0
            var messages = [String]()
            let task = Unpacker(bin:bin,options:Options(output:out),autofill:{ lookups += 1; return .disabled },
                status:{ _,text,_ in
                    messages.append(text)
                    if text.contains("文件名中标注") { attempts += 1 }
                },ask:{ _,_ in manual += 1; return nil },accepted:{ _,_ in saved += 1 })
            let src = data.child("hints/多层.zip")
            let before = try Data(contentsOf:src)
            let rows = try task.run([src,data.child("hints/可见.zip")])
            guard rows.count == 2, rows.allSatisfy({ !$0.needsAttention }), lookups == 0, saved == 0,
                  attempts == 3, manual == 0, try Data(contentsOf:src) == before,
                  !["Outside9","inner.9","Tea 42!A"].contains(where:{ messages.joined().contains($0) }),
                  try Data(contentsOf:out.child("可见/正文.txt")) == Data("payload".utf8),
                  try Data(contentsOf:out.child("多层/样例.txt")) == Data("inner".utf8),
                  out.child("多层/【解压密码：Outside9】.txt").exists
            else { throw Failure("层间标注处理失败 \(rows.map(\.message))") }
        }
        check("隐藏清单可用外部明确标注，同批下一项不沿用") { out in
            var prompts = [PasswordPrompt]()
            let task = Unpacker(bin:bin,options:Options(output:out),status:{_,_,_ in},ask:{ _,p in
                prompts.append(p); return nil
            })
            let first = data.child("hints/文件名【解压密码：2468】.7z")
            let rows = try task.runPlanned([BatchItem(group:Volumes.plain(first)),BatchItem(group:Volumes.plain(encrypted))])
            guard rows.count == 2, !rows[0].needsAttention, rows[1].output == nil,
                  prompts == [.initial], rows[0].output?.child("answer.txt").exists == true
            else { throw Failure("没有正确区分外部标注与隐藏的清单") }
        }
        check("错误标注回到密码本，关闭识别后直接手输") { out in
            var changes = [String](), prompts = [PasswordPrompt]()
            let entry = PasswordBook.Entry(id:UUID(),name:"合成样例",password:"2468")
            let task = Unpacker(bin:bin,options:Options(output:out),autofill:{ .enabled([entry]) },
                status:{ _,message,_ in
                    if message.contains("文件名中标注") { changes.append("标注") }
                    if message.contains("自动填写密码") { changes.append("密码本") }
                },ask:{ _,p in prompts.append(p); return nil })
            let recovered = try task.run([data.child("hints/旧提示.zip")])
            let off = Unpacker(bin:bin,options:Options(output:out, filenamePassword:false),
                status:{ _,_,_ in },ask:{ _,p in prompts.append(p); return nil })
            let skipped = try off.run([data.child("hints/可见.zip")])
            guard recovered.first?.needsAttention == false, changes == ["标注","密码本"],
                  skipped.first?.output == nil, prompts == [.initial], out.child("password=obsolete.txt").exists
            else { throw Failure("回退顺序或开关错误") }
        }
        return (total, failed)
    }
}
