import CryptoKit
import Foundation

@main
struct PasswordBookTests {
    private static func check(_ condition: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        guard try condition() else { fatalError("PasswordBook check failed at line \(line)") }
    }

    private static func rejects(_ action: () throws -> Void, line: UInt = #line) {
        do { try action() } catch { return }
        fatalError("PasswordBook should have rejected this action at line \(line)")
    }

    private static func permissions(_ url: URL) throws -> Int {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int ?? -1
    }

    private static func autofill(in folder: URL) throws {
        let book = PasswordBook(directory: folder)
        try book.load()
        try check(book.automaticEnabled && book.orderedEntries.isEmpty)
        try book.setAutomaticEnabled(false)
        try book.load()
        try check(!book.automaticEnabled && book.entries.isEmpty)
        try book.setAutomaticEnabled(true)

        let secret = "test-\u{00e9}"
        try book.save(name: "A", password: "first", makeDefault: false)
        try book.save(name: "B", password: "second", makeDefault: true)
        try book.save(name: "C", password: secret, makeDefault: false)
        let a = book.entries[0].id, b = book.entries[1].id, c = book.entries[2].id
        try check(book.defaultID == b && book.orderedEntries.map(\.id) == [b, a, c])
        try book.recordSuccess(id: c)
        try check(book.orderedEntries.map(\.id) == [b, c, a])
        try book.recordSuccess(id: a)
        try check(book.orderedEntries.map(\.id) == [b, a, c])
        try book.recordSuccess(id: c)

        let fresh = PasswordBook(directory: folder)
        try fresh.load()
        try check(fresh.automaticEnabled && fresh.defaultID == b)
        try check(fresh.entries.map(\.id) == [a, b, c] && fresh.entries.map(\.useCount) == [1, 0, 2])
        guard case let .enabled(candidates) = fresh.autofill else { fatalError("Expected autofill") }
        try check(candidates.map(\.id) == [b, c, a])
        try fresh.setDefault(id: nil)
        try check(fresh.defaultID == nil && fresh.orderedEntries.map(\.id) == [c, a, b])
        try fresh.setAutomaticEnabled(false)
        rejects { try book.recordSuccess(id: a) } // Reject a stale write after the switch changed.
        try book.load()
        guard case .disabled = book.autofill else { fatalError("Autofill should stay off after reload") }
        try check(!book.automaticEnabled && book.defaultID == nil && book.entries == fresh.entries)

        try book.update(id: c, name: "Renamed", password: secret, makeDefault: false)
        try book.load()
        try check(book.entries[2].name == "Renamed" && book.entries[2].useCount == 2)
        // Visually equivalent strings can be different passwords at the byte level.
        try book.update(id: c, name: "Renamed", password: "test-e\u{0301}", makeDefault: true)
        try book.load()
        try check(book.defaultID == c && book.entries.map(\.useCount) == [1, 0, 0])
        try book.remove(id: c)
        rejects { try book.recordSuccess(id: c) }
        try fresh.load()
        try check(fresh.defaultID == nil && !fresh.automaticEnabled)
        try check(fresh.entries.map(\.id) == [a, b] && fresh.entries.map(\.useCount) == [1, 0])
    }

    // Build 5 wrote only entries and defaultID. Generate a disposable encrypted
    // fixture independently so changes to the current encoder cannot mask a regression.
    private static func legacyBook(in folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let id = UUID()
        let entry = ["id": id.uuidString, "name": "Legacy", "password": UUID().uuidString]
        let json = try JSONSerialization.data(withJSONObject: ["entries": [entry], "defaultID": id.uuidString])
        let key = SymmetricKey(size: .bits256)
        let context = Data("local.renyi.jieya.passwords.v1".utf8)
        let sealed = try AES.GCM.seal(json, using: key, authenticating: context)
        guard let bytes = sealed.combined else { fatalError("Missing fixture") }
        let file = folder.appending(path: "passwords.enc")
        let raw = key.withUnsafeBytes { Data($0) }
        try check(fm.createFile(atPath: folder.appending(path: "passwords.key").path, contents: raw, attributes: [.posixPermissions: 0o600]))
        try check(fm.createFile(atPath: file.path, contents: bytes, attributes: [.posixPermissions: 0o600]))
        let book = PasswordBook(directory: folder)
        try book.load()
        try check(book.defaultID == id && book.defaultPassword == entry["password"])
        try check(book.automaticEnabled && book.orderedEntries.map(\.useCount) == [0])
        try check(Data(contentsOf: file) == bytes)
        try book.recordSuccess(id: id)
        try book.load()
        try check(book.entries.map(\.useCount) == [1] && book.defaultPassword == entry["password"])
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "jieya-book-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appending(path: "测试 密码本")
        let key = folder.appending(path: "passwords.key")
        let data = folder.appending(path: "passwords.enc")
        let secret = " \(UUID().uuidString) 😄  "
        let title = "私有测试-\(UUID().uuidString)"
        let book = PasswordBook(directory: folder)
        try book.load()
        try book.load()
        try check(book.entries.isEmpty && book.defaultPassword == nil)
        for bad in ["", "abc\n", "x\0y", String(repeating: "中", count: 1400)] {
            rejects { try book.save(name: title, password: bad, makeDefault: true) }
        }
        rejects { try book.save(name: "  ", password: secret, makeDefault: true) }
        try check(!fm.fileExists(atPath: folder.path))

        try book.save(name: "  \(title)  ", password: secret, makeDefault: true)
        try check(book.defaultPassword == secret && book.defaultName == title)
        try check(permissions(folder) == 0o700)
        try check(permissions(key) == 0o600)
        try check(permissions(data) == 0o600)
        let originalKey = try Data(contentsOf: key)
        let first = try Data(contentsOf: data)
        try check(originalKey.count == 32)
        try check(first.range(of: Data(secret.utf8)) == nil && first.range(of: Data(title.utf8)) == nil)
        try check(Set(fm.contentsOfDirectory(atPath: folder.path)) == ["passwords.enc", "passwords.key"])
        let fresh = PasswordBook(directory: folder)
        try fresh.load()
        try check(fresh.defaultPassword == secret && fresh.entries == book.entries)
        try fresh.save(name: title, password: secret, makeDefault: false)
        try check(fresh.entries.count == 1 && fresh.defaultName == title)
        let beforeDuplicate = try Data(contentsOf: data)
        rejects { try fresh.save(name: title, password: "different", makeDefault: true) }
        try check(beforeDuplicate == Data(contentsOf: data))
        try fresh.save(name: "B", password: "other", makeDefault: true)
        try check(fresh.defaultName == "B" && fresh.entries.count == 2)
        let a = fresh.entries[0].id, b = fresh.entries[1].id
        rejects { try fresh.update(id: a, name: "b", password: "x", makeDefault: false) }
        try fresh.update(id: a, name: "A", password: "changed", makeDefault: false)
        try check(fresh.defaultName == "B")
        try fresh.setDefault(id: a)
        try check(fresh.defaultPassword == "changed" && fresh.defaultName == "A")
        try fresh.update(id: a, name: "A2", password: "changed2", makeDefault: true)
        try check(fresh.defaultName == "A2" && fresh.defaultPassword == "changed2")
        try fresh.setDefault(id: nil)
        try check(fresh.defaultPassword == nil)
        try fresh.setDefault(id: b)
        try fresh.remove(id: b)
        try check(fresh.defaultPassword == nil && fresh.entries.count == 1)
        try check(originalKey == Data(contentsOf: key))
        try check(permissions(data) == 0o600)
        try check(first != Data(contentsOf: data))

        // A stale instance must not erase a change made by another instance.
        let lastGood = try Data(contentsOf: data)
        rejects { try book.save(name: "C", password: secret, makeDefault: false) }
        try check(lastGood == Data(contentsOf: data))
        try book.load()
        try check(book.entries == fresh.entries)

        var damaged = lastGood
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: data)
        rejects { try book.remove(id: a) }
        rejects { try book.load() }
        rejects { try book.save(name: "D", password: secret, makeDefault: true) }
        try check(damaged == Data(contentsOf: data))
        try lastGood.write(to: data)
        try book.load()
        try Data(repeating: 5, count: 32).write(to: key)
        rejects { try book.setDefault(id: a) }
        try check(lastGood == Data(contentsOf: data))
        try originalKey.write(to: key)
        let backup = folder.appending(path: "saved")
        for missing in [key, data] {
            try fm.moveItem(at: missing, to: backup)
            rejects { try book.load() }
            rejects { try book.save(name: "E", password: secret, makeDefault: true) }
            try check(!fm.fileExists(atPath: missing.path))
            try fm.createSymbolicLink(at: missing, withDestinationURL: backup)
            rejects { try book.load() }
            try fm.removeItem(at: missing)
            try fm.moveItem(at: backup, to: missing)
        }
        try book.load()
        try book.remove(id: a)
        try fresh.load()
        try check(fresh.entries.isEmpty && fresh.defaultPassword == nil)
        try check(Set(fm.contentsOfDirectory(atPath: folder.path)) == ["passwords.enc", "passwords.key"])
        try autofill(in: root.appending(path: "自动填写"))
        try legacyBook(in: root.appending(path: "旧版密码本"))
        print("PasswordBook: all tests passed in an isolated temporary directory")
    }
}
