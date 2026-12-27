import Foundation

enum TimestampTests {
    static func run(bin: URL, root: URL) -> (total: Int, failed: Int) {
        let data = root.child("data/time")
        let sample = data.child("sample.txt")
        // Python writes a two-second DOS timestamp, Info-ZIP and the RAR5
        // fixture keep whole Unix seconds, 7-Zip preserves the fraction.
        let checks: [(name: String, resolution: TimeInterval)] = [
            ("dos.zip", 2), ("unix.zip", 1), ("ntfs.zip", 0), ("locked.zip", 0),
            ("video.mp4", 0), ("nested.zip", 2), ("control.rar", 1), ("control.7z", 0)
        ]
        func modified(_ item: URL) throws -> TimeInterval {
            let attrs = try files.attributesOfItem(atPath:item.path)
            guard let date = attrs[.modificationDate] as? Date else { throw Failure("无法读取修改时间") }
            return date.timeIntervalSince1970
        }
        var failed = 0
        for (name, resolution) in checks {
            do {
                let output = root.child("time-" + name)
                try output.makeDir()
                let archive = data.child(name)
                let original = try Data(contentsOf:archive)
                var prompts = 0
                let task = Unpacker(bin:bin,options:Options(output:output),status:{ _,_,_ in },ask:{ _,_ in
                    prompts += 1
                    return prompts == 1 ? "2468" : nil
                })
                let reports = try task.run([archive])
                guard reports.count == 1, let report = reports.first, !report.needsAttention,
                      prompts == (name == "locked.zip" ? 1 : 0),
                      try Data(contentsOf:archive) == original,
                      try snapshot(output) == [sample.name: .file(Data(contentsOf:sample))]
                else { throw Failure("原件、内容或密码流程异常 \(reports.map(\.message))") }
                let stamp = try modified(sample)
                let expected = resolution == 0 ? stamp : (stamp / resolution).rounded(.down) * resolution
                let actual = try modified(output.child(sample.name))
                guard abs(actual - expected) < 0.000001 else {
                    throw Failure("\(report.message) 预期 \(expected)，实际 \(actual)，相差 \(actual - expected) 秒")
                }
                print("PASS 修改时间 \(name) \(report.message)")
            } catch {
                failed += 1
                print("FAIL 修改时间 \(name) \(error)")
            }
        }
        return (checks.count, failed)
    }
}
