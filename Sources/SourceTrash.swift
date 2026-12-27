import Darwin
import Foundation

/// One original archive or a complete group of its source volumes.
struct SourceTrash {
    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
        let generation: UInt32

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            generation = info.st_gen
        }
    }

    // Reopen on each check. Never follow a symlink, even in an ancestor.
    private final class Folder {
        let fd: Int32
        let identity: Identity

        init(containing url: URL) throws {
            var path = url.deletingLastPathComponent().path
            // Foundation commonly returns the built-in /var and /tmp aliases.
            if path == "/var" || path.hasPrefix("/var/") || path == "/tmp" || path.hasPrefix("/tmp/") {
                path = "/private" + path
            }
            let handle = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard handle >= 0 else { throw Failure("无法安全访问「\(url.lastPathComponent)」所在的文件夹。") }
            var info = stat()
            guard fstat(handle, &info) == 0 else {
                close(handle)
                throw Failure("无法核对「\(url.lastPathComponent)」所在的文件夹。")
            }
            fd = handle
            identity = Identity(info)
        }

        deinit { close(fd) }

        func inspect(_ url: URL) throws -> stat {
            var info = stat()
            guard fstatat(fd, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw Failure("「\(url.lastPathComponent)」已变动、不可访问或是链接。")
            }
            return info
        }
    }

    private struct Item {
        let url: URL
        let parent: Identity
        let original: stat

        init(_ source: URL) throws {
            guard source.isFileURL, !source.path.utf8.contains(0),
                  !source.pathComponents.contains(where: { ["..", ".trash", ".trashes"].contains($0.lowercased()) })
            else { throw Failure("不能将「\(source.lastPathComponent)」移入废纸篓。") }
            let folder = try Folder(containing: source)
            original = try folder.inspect(source)
            guard original.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
                throw Failure("「\(source.lastPathComponent)」已锁定，请保留原件。")
            }
            let fresh = URL(fileURLWithPath: source.path, isDirectory: false)
            guard try fresh.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == false else {
                throw Failure("「\(source.lastPathComponent)」可能是替身，已保留原件。")
            }
            parent = folder.identity
            url = source
        }

        private func sameFile(_ info: stat) -> Bool {
            func equal(_ lhs: timespec, _ rhs: timespec) -> Bool {
                lhs.tv_sec == rhs.tv_sec && lhs.tv_nsec == rhs.tv_nsec
            }
            return Identity(info) == Identity(original) && info.st_size == original.st_size &&
                equal(info.st_birthtimespec, original.st_birthtimespec) &&
                equal(info.st_mtimespec, original.st_mtimespec)
        }

        func verify() throws {
            let folder = try Folder(containing: url)
            let current = try folder.inspect(url)
            guard folder.identity == parent, sameFile(current),
                  current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else {
                throw Failure("原文件「\(url.lastPathComponent)」已变动，请重新选择。")
            }
        }

        func putBack(from location: URL?) -> Bool {
            // A move can change ctime. Require the original object, size and mtime,
            // and restore only to the original directory and a vacant filename.
            guard let location, location.isFileURL,
                  let from = try? Folder(containing: location),
                  let moved = try? from.inspect(location), sameFile(moved),
                  let to = try? Folder(containing: url), to.identity == parent else { return false }
            return withExtendedLifetime((from, to)) {
                renameatx_np(from.fd, location.lastPathComponent, to.fd, url.lastPathComponent,
                             UInt32(RENAME_EXCL)) == 0
            }
        }
    }

    private let items: [Item]

    /// Sizes from the original scan, including every piece of a split archive.
    /// No additional filesystem requests are needed while updating the UI.
    var byteCount: Int64? {
        var count: Int64 = 0
        for item in items {
            let size = item.original.st_size
            guard size >= 0, size <= Int64.max - count else { return nil }
            count += size
        }
        return count
    }

    init(_ urls: [URL]) throws {
        guard !urls.isEmpty else { throw Failure("没有可处理的原文件。") }
        var seen = Set<Identity>()
        items = try urls.map { url in
            let item = try Item(url)
            guard seen.insert(Identity(item.original)).inserted else {
                throw Failure("原文件「\(url.lastPathComponent)」重复，请检查分卷。")
            }
            return item
        }
    }

    func verify() throws {
        for item in items { try item.verify() }
    }

    func move() throws -> Int {
        try move { url in
            var location: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &location)
            return location as URL?
        }
    }

    func move(using trash: (URL) throws -> URL?) throws -> Int {
        try verify()
        var moved: [(item: Item, location: URL?)] = []
        for item in items {
            do {
                try item.verify()
                let location = try trash(item.url)
                moved.append((item, location))
            } catch {
                var remaining: [String] = []
                for record in moved.reversed() where !record.item.putBack(from: record.location) {
                    remaining.append(record.location?.lastPathComponent ?? record.item.url.lastPathComponent)
                }
                var message = "「\(item.url.lastPathComponent)」未能移入废纸篓。\(error.localizedDescription)"
                if !moved.isEmpty {
                    message += " 已放回 \(moved.count - remaining.count) 个原文件。"
                }
                if !remaining.isEmpty {
                    message += " 还有 \(remaining.count) 个未能放回，请检查废纸篓中的「\(remaining.joined(separator: "」、「"))」。"
                }
                throw Failure(message)
            }
        }
        return moved.count
    }
}
