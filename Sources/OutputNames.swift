import Foundation
import UniformTypeIdentifiers

/// Only proposed wrapper directories are subject to the naming prompt.
/// Names already present in an archive have a separate collision rule.
enum OutputNames {
    struct Invalid: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static func isPackage(_ url: URL) -> Bool {
        let ext = url.ext
        guard !ext.isEmpty else { return false }
        // Some package types are only registered when their owning app is installed.
        if ["app","bundle","framework","plugin","photoslibrary","rtfd","pages","numbers","key","pkg",
            "xcodeproj","xcworkspace","playground","appex","kext","workflow","prefpane","scptd"].contains(ext) {
            return true
        }
        return UTType.types(tag:ext, tagClass:.filenameExtension, conformingTo:.package).contains { !$0.isDynamic }
    }

    static func folder(_ name: String, in parent: URL, reuseEmpty: Bool) throws -> (url: URL, reuse: Bool) {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
              !name.contains(":"), !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw Invalid(reason:"名称为空、以点开头或含有路径分隔符等特殊字符。请另选安全的文件夹名称。")
        }
        let target = parent.appendingPathComponent(name, isDirectory:false)
        guard !isPackage(target) else {
            throw Invalid(reason:"访达可能将这个文件夹当作应用或文稿包。请另选安全的文件夹名称。")
        }
        if reuseEmpty, target.kind == .typeDirectory, (try? visibleItems(target).isEmpty) == true {
            return (target, true)
        }
        return (try vacant(target, file:false), false)
    }

    /// lstat counts broken symlinks as occupied and asks the actual volume
    /// about component length. A fixed UTF-8 byte limit would truncate CJK names.
    static func vacant(_ proposed: URL, file: Bool, reserved: Set<String> = [],
                       numberFrom original: String? = nil) throws -> URL {
        let name = (original ?? proposed.name) as NSString
        let hasExtension = file && !name.pathExtension.isEmpty
        let stem = hasExtension ? name.deletingPathExtension : name as String
        let suffix = hasExtension ? "." + name.pathExtension : ""
        var candidate = proposed
        var number = 1
        while true {
            var info = stat()
            if lstat(candidate.path, &info) != 0 {
                let code = errno
                if code == ENAMETOOLONG {
                    throw Invalid(reason:"名称或路径过长。请使用较短的安全名称，或选择层级较少的解压位置。")
                }
                guard code == ENOENT else { throw NSError(domain:NSPOSIXErrorDomain, code:Int(code)) }
                if number == 1 || !reserved.contains(nameKey(candidate.name)) { return candidate }
            }
            number += 1
            candidate = proposed.parent.appendingPathComponent("\(stem) (\(number))\(suffix)", isDirectory:false)
        }
    }
}
