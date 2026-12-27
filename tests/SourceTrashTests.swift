import Foundation

@main
struct SourceTrashTests {
    enum Simulated: Error { case refused }

    static func check(_ value: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        guard try value() else { fatalError("SourceTrash failed at line \(line)") }
    }

    @discardableResult
    static func rejects(line: UInt = #line, _ operation: () throws -> Void) -> String {
        do { try operation() } catch { return error.localizedDescription }
        fatalError("SourceTrash unexpectedly succeeded at line \(line)")
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "source-trash-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        func folder(_ name: String) throws -> URL {
            let url = root.appending(path: name, directoryHint: .isDirectory)
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        let one = try folder("文件夹 一"), two = try folder("文件夹 二")
        let a = one.appending(path: "包.zip.001"), b = two.appending(path: "包.zip.002")
        let c = two.appending(path: "包.zip.003")
        let contents = Data("demo".utf8)
        for url in [a, b, c] { try contents.write(to: url) }

        // All moves are injected and target this temporary folder, never the real Trash.
        let bin = try folder("模拟废纸篓")
        func testMove(_ url: URL) throws -> URL {
            let moved = bin.appending(path: "重名 2 " + url.lastPathComponent)
            try fm.moveItem(at: url, to: moved)
            return moved
        }

        rejects { _ = try SourceTrash([]) }
        rejects { _ = try SourceTrash([one]) }
        rejects { _ = try SourceTrash([a, a]) }
        let inTrash = try folder(".Trash").appending(path: "test.7z")
        try contents.write(to: inTrash)
        rejects { _ = try SourceTrash([inTrash]) }
        let linked = one.appending(path: "link")
        try fm.createSymbolicLink(at: linked, withDestinationURL: a)
        rejects { _ = try SourceTrash([linked]) }
        let alias = one.appending(path: "别名")
        try URL.writeBookmarkData(a.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        rejects { _ = try SourceTrash([alias]) }
        let linkedFolder = root.appending(path: "folder-link")
        try fm.createSymbolicLink(at: linkedFolder, withDestinationURL: one)
        rejects { _ = try SourceTrash([linkedFolder.appending(path: a.lastPathComponent)]) }
        let hard = one.appending(path: "hard")
        let single = try SourceTrash([a])
        try fm.linkItem(at: a, to: hard)
        rejects { _ = try SourceTrash([a]) }
        rejects { try single.verify() }
        try fm.removeItem(at: hard)

        let beforeReplacement = try SourceTrash([a, b])
        try beforeReplacement.verify()
        try contents.write(to: b, options: .atomic)
        rejects { try beforeReplacement.verify() }
        var calls = 0
        rejects { _ = try beforeReplacement.move { _ in calls += 1; return nil } }
        try check(calls == 0)
        let beforeEdit = try SourceTrash([a])
        let date = try a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        let writer = try FileHandle(forWritingTo: a)
        try writer.write(contentsOf: Data("EDIT".utf8))
        try writer.close()
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: a.path)
        rejects { try beforeEdit.verify() }
        try contents.write(to: a)

        // A later volume changes after the preflight. Only the first move can run.
        let during = try SourceTrash([a, b])
        let changed = rejects {
            _ = try during.move { file in
                calls += 1
                let moved = try testMove(file)
                try contents.write(to: b, options: .atomic)
                return moved
            }
        }
        try check(calls == 1 && changed.contains("已放回 1 个"))
        try check(Data(contentsOf: a) == contents)
        try check(fm.contentsOfDirectory(atPath: bin.path).isEmpty)

        // Multiple volumes can be restored even if the system chose different names.
        let failure = try SourceTrash([a, b, c])
        let report = rejects {
            _ = try failure.move { file in
                if file == c { throw Simulated.refused }
                return try testMove(file)
            }
        }
        try check(report.contains("已放回 2 个"))
        for url in [a, b, c] { try check(Data(contentsOf: url) == contents) }

        // Never replace a new file occupying the old location, but restore the other volume.
        let conflict = try SourceTrash([a, b, c])
        let replacement = Data("newer".utf8)
        let conflictReport = rejects {
            _ = try conflict.move { file in
                if file == c {
                    try replacement.write(to: a, options: .withoutOverwriting)
                    throw Simulated.refused
                }
                return try testMove(file)
            }
        }
        let displaced = bin.appending(path: "重名 2 " + a.lastPathComponent)
        try check(conflictReport.contains("已放回 1 个") && conflictReport.contains(displaced.lastPathComponent))
        try check(Data(contentsOf: a) == replacement)
        try check(Data(contentsOf: displaced) == contents)
        try check(Data(contentsOf: b) == contents)

        // The location returned by the mover must still contain the same object.
        let swapped = try SourceTrash([b, c])
        let swapReport = rejects {
            _ = try swapped.move { file in
                if file == c { throw Simulated.refused }
                let moved = try testMove(file)
                try replacement.write(to: moved, options: .atomic)
                return moved
            }
        }
        try check(swapReport.contains("1 个未能放回") && !fm.fileExists(atPath: b.path))
        let completed = try SourceTrash([c])
        try check(completed.move(using: testMove) == 1)
        try check(!fm.fileExists(atPath: c.path))
        rejects { try completed.verify() }
        print("SourceTrash: isolated tests passed, including partial failure and no-overwrite rollback")
    }
}
