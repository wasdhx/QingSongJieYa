import Foundation
import CoreFoundation
import Darwin

/// Read only an explicit note beside the current archive. Inner layers live
/// in private staging and never inherit the outer archive's search directory.
enum PasswordNotes {
    private static let noteNames: Set<String> = [
        "密码", "密码提示", "密码说明", "解压密码", "解压口令", "解压码", "解压密码提示", "解压密码说明",
        "password", "pwd", "password hint", "password_hint"
    ]
    private static let maxBytes = 64 * 1024

    static func read(beside group: VolumeGroup, check: () throws -> Void) throws -> String? {
        let directory = group.first.parent
        guard let names = try? files.contentsOfDirectory(atPath:directory.path) else { return nil }
        let excluded = Set(group.pieces.map(\.name))
        let prefixes = [group.title, group.first.name].sorted { $0.count > $1.count }
        var specific = FilenamePassword(), general = FilenamePassword()
        var remaining = 32
        for name in names {
            try check()
            guard !name.hasPrefix("."), !excluded.contains(name), FilenamePassword.hasLabel(name) else { continue }
            let file = directory.child(name)
            let isText = file.ext == "txt"
            guard isText || (!Volumes.known.contains(file.ext) && !Volumes.isCarrier(file)) else { continue }
            var stem = isText ? (name as NSString).deletingPathExtension : name
            var targeted = false
            for prefix in prefixes where !prefix.isEmpty && stem.hasPrefix(prefix) {
                let suffix = stem.dropFirst(prefix.count)
                guard let first = suffix.first, " ._-【[（(".contains(first) else { continue }
                stem = String(suffix.drop(while:{ " ._-".contains($0) }))
                targeted = true
                break
            }
            let key = stem.lowercased().trimmingCharacters(in:.whitespaces)
            let note = isText && noteNames.contains(key)
            guard note || ["密码","解压密码","解压口令","解压码","password","pwd","【","[","（","("].contains(where:key.hasPrefix),
                  file.kind == .typeRegular else { continue }
            // An excessive or ambiguous set of notes must not turn into a
            // long search or depend on the directory enumeration order.
            remaining -= 1
            guard remaining >= 0 else { return nil }
            var hint = targeted ? specific : general
            if note {
                if let text = readSmallText(file) { parse(text, into:&hint) }
            } else {
                hint.read(stem)
            }
            if targeted { specific = hint } else { general = hint }
        }
        return specific.conflicted ? nil : (specific.value ?? general.value)
    }

    private static func parse(_ text: String, into result: inout FilenamePassword) {
        let trimmed = text.trimmingCharacters(in:.whitespacesAndNewlines)
        // A dedicated password.txt may contain just the password. A longer
        // document must explicitly label it. Never interpret text as commands.
        let lines = trimmed.split(whereSeparator:\.isNewline)
            .map { $0.trimmingCharacters(in:.whitespaces).replacingOccurrences(of:"\t",with:" ") }
            .filter { !$0.isEmpty }
        guard let first = lines.first, let last = lines.last else { return }
        let header = first.trimmingCharacters(in:CharacterSet(charactersIn:" :：=＝")).lowercased()
        if lines.count == 1 || (lines.count == 2 && noteNames.contains(header)) {
            var single = FilenamePassword()
            single.read(last)
            if !single.conflicted {
                result.record(single.value ?? last)
                return
            }
        }
        for line in lines { result.read(line) }
    }

    private static func readSmallText(_ file: URL) -> String? {
        var path = file.path
        if path.hasPrefix("/tmp/") || path.hasPrefix("/var/") { path = "/private" + path }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= maxBytes,
              let data = try? handle.read(upToCount:maxBytes+1), data.count == info.st_size else { return nil }
        if data.starts(with:[0xFF,0xFE]) || data.starts(with:[0xFE,0xFF]) {
            return String(data:data,encoding:.utf16)
        }
        guard !data.contains(0) else { return nil }
        let bytes = data.starts(with:[0xEF,0xBB,0xBF]) ? Data(data.dropFirst(3)) : data
        if let text = String(data:bytes,encoding:.utf8) { return text }
        let gb = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        return String(data:bytes, encoding:String.Encoding(rawValue:gb))
    }
}
