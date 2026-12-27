import Foundation

/// Each source can supply a single explicit value. Conflicts invalidate it.
struct FilenamePassword {
    private(set) var value: String?
    private(set) var conflicted = false

    private static let label = try! NSRegularExpression(pattern:
        #"(?i)^(?:(?:解压密码|解压口令|解压码|密码|password|pwd)\s*(?:[:：=＝]|[是为]\s*[:：=＝]?)\s*(.+)|解压密码([0-9]+)|(?:解压密码|解压口令|解压码|password|pwd)\s+([^\s:：=＝].*))$"#)
    private static let brackets: [(Character, Character)] = [
        ("【","】"), ("[","]"), ("（","）"), ("(",")")
    ]

    mutating func read(_ name: String) {
        guard !conflicted, name.utf8.count < 4096,
              Self.hasLabel(name),
              !name.unicodeScalars.contains(where:{ $0.properties.generalCategory == .control }) else { return }
        let text = name.trimmingCharacters(in:.whitespaces)
        guard text.lowercased() != "password hint" else { return }
        if recordLabel(text) { return }
        // A label embedded in a longer name needs a clear end delimiter.
        for (open,close) in Self.brackets {
            var rest = text[...]
            while let start = rest.firstIndex(of:open) {
                rest = rest[rest.index(after:start)...]
                guard let end = rest.firstIndex(of:close) else { break }
                _ = recordLabel(String(rest[..<end]).trimmingCharacters(in:.whitespaces))
                rest = rest[rest.index(after:end)...]
            }
        }
    }

    static func hasLabel<S: StringProtocol>(_ text: S) -> Bool {
        text.contains("密码") || text.contains("解压口令") || text.contains("解压码") ||
            text.range(of:"password",options:.caseInsensitive) != nil ||
            text.range(of:"pwd",options:.caseInsensitive) != nil
    }

    private mutating func recordLabel(_ text: String) -> Bool {
        let ns = text as NSString
        guard let match = Self.label.firstMatch(in:text,range:NSRange(location:0,length:ns.length)) else { return false }
        guard let field = (1..<match.numberOfRanges).first(where:{ match.range(at:$0).location != NSNotFound }) else { return false }
        record(ns.substring(with:match.range(at:field)))
        return true
    }

    mutating func record(_ literal: String) {
        guard !literal.isEmpty, literal.utf8.count < 4096,
              !literal.unicodeScalars.contains(where:{ $0.properties.generalCategory == .control }) else { return }
        if let previous = value, !previous.utf8.elementsEqual(literal.utf8) {
            conflicted = true
            value = nil
        } else if !conflicted {
            value = literal
        }
    }

    mutating func readEntry(_ components: [Substring]) {
        guard !conflicted, let last = components.last else { return }
        // An archive may have no separate records for its folders.
        for part in components.dropLast() { read(String(part)) }
        let name = String(last) as NSString
        let ext = name.pathExtension.lowercased()
        // A nested archive's own declaration belongs to the next layer.
        guard !Volumes.known.contains(ext), !["zip","7z","rar","tar"].contains(where:ext.hasSuffix),
              !(ext.count >= 2 && ext.allSatisfy(\.isNumber) &&
                Volumes.known.contains((name.deletingPathExtension as NSString).pathExtension.lowercased()))
        else { return }
        read(ext == "txt" ? name.deletingPathExtension : name as String)
    }
}
