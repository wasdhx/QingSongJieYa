import Foundation

enum VolumeNameTests {
    static func run(bin: URL, root: URL) -> (total: Int, failed: Int) {
        let data = root.child("data")
        var total = 0
        var failed = 0
        func check(_ label: String, _ verify: (URL) throws -> Void) {
            total += 1
            do {
                let dir = root.child("names-\(total)")
                try dir.makeDir()
                try verify(dir)
                print("PASS 原名 \(label)")
            } catch {
                failed += 1
                print("FAIL 原名 \(label)  \(error)")
            }
        }
        func group(_ direct: [URL], found: [URL] = []) throws -> VolumeGroup {
            let groups = try Volumes.collect(found, direct:direct, deep:true, cross:true, cancel:{ false })
            guard groups.count == 1, let g = groups.first, g.problem == nil else {
                throw Failure("归集失败 \(direct.map(\.name)) \(groups.compactMap(\.problem))")
            }
            return g
        }

        check("保留点、空格、年份、季集和用户原名") { dir in
            for (name, expected) in [
                ("样例·旅行.删掉我tar", "样例·旅行"), ("样例·旅行.删掉我zip", "样例·旅行"),
                ("旅行.2026.ZiP", "旅行.2026"), (" 旅.行.S03E02 .zip", " 旅.行.S03E02 "),
                ("原名.zip.zip", "原名.zip"), ("解压结果.zip", "解压结果"),
                ("剧集.S03", "剧集.S03"), ("剧集.S03E02", "剧集.S03E02"), ("旅行.2026", "旅行.2026"),
                ("旅行.2026.zip.伪装", "旅行.2026"), ("剧集.S03.其他", "剧集.S03"), ("作品.mp4", "作品")
            ] {
                let file = dir.child(name)
                try files.copyItem(at:data.child("plain/照片.zip"), to:file)
                let g = try group([file])
                guard g.title == expected, g.display == name, g.source == file else {
                    throw Failure("\(name) 得到 \(g.display) 和目录 \(g.title)")
                }
            }
            guard Volumes.plain(dir.child("资料.tar.GZ")).title == "资料",
                  Volumes.plain(dir.child("资料.不明")).title == "资料.不明" else {
                throw Failure("复合后缀或未经确认的后缀")
            }
        }

        check("各格式分卷入口不随所选卷改变") { dir in
            for (title, suffixes) in [
                ("剧集.S03", [".part01.rar",".part02.rar"]), ("旅行.S02", [".rar",".r00"]),
                ("作品.2026", [".zip",".z01"]), ("Show.Part02", [".7z.001",".7z.002"])
            ] {
                let pieces = suffixes.map { dir.child(title + $0) }
                for file in pieces { try Data().write(to:file) } // Test the grouping rules only.
                let g = try group([pieces[1]])
                guard g.title == title, g.source == pieces[1], g.display == pieces[1].name,
                      g.first == pieces[0], g.key == pieces[0].path else { throw Failure(title) }
            }
        }

        check("跨目录无卷号时按元数据归集，保留所选卷") { dir in
            var pieces = [URL]()
            for i in 1...3 {
                let folder = dir.child("卷\(i)")
                try folder.makeDir()
                let file = folder.child("旅行.2026.7z.假后缀\(i)")
                try files.copyItem(at:data.child("split7/包.7z.00\(i)"), to:file)
                pieces.append(file)
            }
            let g = try group([pieces[1],pieces[0],pieces[1]], found:pieces.reversed())
            let scanned = try group([], found:pieces.reversed())
            guard g.inferred, g.first == pieces[0], g.source == pieces[1], scanned.source == g.first,
                  g.title == "旅行.2026", scanned.title == g.title, g.key == scanned.key else {
                throw Failure("无卷号分组的名称或顺序错误")
            }
        }

        check("从第二卷预览、失败、重试，实际输出仍用主名") { dir in
            let second = dir.child("剧集.S03.7z.002")
            for i in 1...3 {
                try files.copyItem(at:data.child("split7/包.7z.00\(i)"), to:dir.child("剧集.S03.7z.00\(i)"))
            }
            let output = dir.child("输出")
            var titles = [String]()
            func unpacker() -> Unpacker {
                Unpacker(bin:bin, options:Options(output:output), status:{ name,_,_ in titles.append(name) }, ask:{ _,_ in nil })
            }
            let plan = try unpacker().preview([second])
            guard plan.count == 1, plan[0].group.display == second.name,
                  plan[0].group.first.name == "剧集.S03.7z.001" else { throw Failure("未标明所选卷") }
            let before = try unpacker().runPlanned(plan)
            guard before.count == 1, before[0].source == second, before[0].canRetry else {
                throw Failure("失败报告未保留所选卷")
            }
            try output.makeDir()
            try Data("已有内容".utf8).write(to:output.child("原有.txt"))
            titles.removeAll()
            let updated = try unpacker().runPlanned(RetryBatch.items(from:before))
            let after = RetryBatch.merged(before, with:updated)
            let folder = output.child("剧集.S03")
            guard after.count == 1, after[0].source == second, after[0].output?.path == folder.path,
                  !titles.isEmpty, titles.allSatisfy({ $0 == second.name }),
                  try Data(contentsOf:folder.child("payload.bin")) == Data(contentsOf:root.child("expected.bin"))
            else { throw Failure("重试的标题、报告或目录有误 \(after.map(\.message)) \(titles)") }
        }
        return (total, failed)
    }
}
