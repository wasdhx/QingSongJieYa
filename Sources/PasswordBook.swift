import CryptoKit
import Darwin
import SwiftUI

private enum BookError: String, LocalizedError {
    case badName = "请输入密码名称。"
    case badPassword = "请输入有效密码，不能含换行或超过 4095 字节。"
    case duplicate = "这个名称已经用过。请换一个名称，或编辑已有密码。"
    case changed = "密码本已更改，请重新打开后再试。"
    case damaged = "密码本或密钥缺失、损坏。已保留原文件，请从同一份备份恢复这两个文件。"
    case permission = "无法安全访问密码本，请检查本地目录和文件权限。"
    case busy = "密码本正在使用，请稍后重试。"
    case write = "未能保存密码本，请检查可用空间和文件权限。"

    var errorDescription: String? { rawValue }
}

final class PasswordBook: ObservableObject {
    struct Entry: Codable, Identifiable, Equatable {
        let id: UUID
        let name: String
        let password: String
        // Build 5 and earlier saved neither counts nor the autofill switch.
        var successes: Int?
        var useCount: Int { successes ?? 0 }
    }

    private struct FolderRule: Codable, Equatable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let birth: Int
        let id: UUID

        init?(_ directory: URL, id: UUID) {
            let path = directory.standardizedFileURL.resolvingSymlinksInPath().path
            var status = stat()
            guard lstat(path,&status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return nil }
            self.path = path
            device = status.st_dev
            inode = status.st_ino
            birth = status.st_birthtimespec.tv_sec
            self.id = id
        }
    }

    private struct Contents: Codable {
        var folders: [FolderRule]?
        var entries: [Entry] = []
        var defaultID: UUID?
        var automatic: Bool?
        var current: Entry? { entries.first { $0.id == defaultID } }
    }

    enum Autofill {
        case disabled
        case enabled([Entry])
    }

    private let directory: URL
    private let keyFile = "passwords.key"
    private let dataFile = "passwords.enc"
    private let context = Data("local.renyi.jieya.passwords.v1".utf8)
    @Published private var contents = Contents()
    private var revision: Data?
    private var loaded = false

    var entries: [Entry] { contents.entries }
    var defaultPassword: String? { contents.current?.password }
    var defaultName: String? { contents.current?.name }
    var defaultID: UUID? { contents.defaultID }
    var automaticEnabled: Bool { contents.automatic ?? true }
    var orderedEntries: [Entry] {
        let pinned = defaultID
        // Swift's stable sort keeps the original save order for equal counts.
        return entries.sorted { lhs, rhs in
            if (lhs.id == pinned) != (rhs.id == pinned) { return lhs.id == pinned }
            return lhs.useCount > rhs.useCount
        }
    }
    var autofill: Autofill { automaticEnabled ? .enabled(orderedEntries) : .disabled }

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "local.renyi.jieya", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    func load() throws {
        do {
            guard let folder = try openDirectory(writing: false) else {
                publish(Contents(), revision: nil)
                return
            }
            defer { close(folder) }
            let saved = try read(folder)
            publish(saved.book, revision: saved.revision)
        } catch {
            loaded = false
            revision = nil
            contents = Contents()
            throw error
        }
    }

    func save(name: String, password: String, makeDefault: Bool) throws {
        try change(id: nil, name: name, password: password, makeDefault: makeDefault)
    }

    func update(id: UUID, name: String, password: String, makeDefault: Bool) throws {
        try change(id: id, name: name, password: password, makeDefault: makeDefault)
    }

    private func change(id: UUID?, name: String, password: String, makeDefault: Bool) throws {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !title.contains(where: \.isNewline) else { throw BookError.badName }
        guard !password.isEmpty, password.utf8.count < 4096, !password.utf8.contains(0),
              !password.contains(where: \.isNewline) else { throw BookError.badPassword }
        try modify { book in
            if let existing = book.entries.first(where: {
                $0.id != id && $0.name.caseInsensitiveCompare(title) == .orderedSame
            }) {
                // Re-saving the exact same secret is safe. Only explicit editing can replace it.
                guard id == nil, existing.password.utf8.elementsEqual(password.utf8) else { throw BookError.duplicate }
                if makeDefault { book.defaultID = existing.id }
                return
            }
            var entry = Entry(id: id ?? UUID(), name: title, password: password)
            if let id {
                guard let i = book.entries.firstIndex(where: { $0.id == id }) else { throw BookError.changed }
                if book.entries[i].password.utf8.elementsEqual(password.utf8) {
                    entry.successes = book.entries[i].successes
                }
                book.entries[i] = entry
                if !makeDefault && book.defaultID == id { book.defaultID = nil }
            } else {
                book.entries.append(entry)
            }
            if makeDefault { book.defaultID = entry.id }
        }
    }

    func setDefault(id: UUID?) throws {
        try modify { book in
            if let id, !book.entries.contains(where: { $0.id == id }) { throw BookError.changed }
            book.defaultID = id
        }
    }

    func setAutomaticEnabled(_ enabled: Bool) throws {
        try modify { $0.automatic = enabled }
    }

    func recordSuccess(id: UUID) throws {
        try modify { book in
            guard let i = book.entries.firstIndex(where: { $0.id == id }) else { throw BookError.changed }
            let count = book.entries[i].useCount
            if count < Int.max { book.entries[i].successes = count + 1 }
        }
    }

    func folders(for id: UUID) -> [String] {
        (contents.folders ?? []).filter { $0.id == id }.map(\.path).sorted()
    }

    func associate(_ folder: URL, with id: UUID) throws {
        guard let rule = FolderRule(folder,id:id) else { throw BookError.permission }
        try modify { book in
            guard book.entries.contains(where:{ $0.id == id }) else { throw BookError.changed }
            book.folders = (book.folders ?? []).filter { $0.path != rule.path } + [rule]
        }
    }

    func forgetFolder(_ path: String, for id: UUID) throws {
        try modify { $0.folders?.removeAll { $0.path == path && $0.id == id } }
    }

    // Match every original parent. A missing rule, replaced folder, or
    // conflicting volume is a reason to use normal book ordering instead.
    func preferredID(for parents: [URL]) -> UUID? {
        guard automaticEnabled, let rules = contents.folders, !rules.isEmpty else { return nil }
        var match: UUID?
        for folder in Set(parents) {
            let path = folder.standardizedFileURL.resolvingSymlinksInPath().path
            guard let rule = rules.first(where:{ $0.path == path }),
                  FolderRule(folder,id:rule.id) == rule, match == nil || match == rule.id,
                  entries.contains(where:{ $0.id == rule.id }) else { return nil }
            match = rule.id
        }
        return match
    }

    func remove(id: UUID) throws {
        try modify { book in
            guard let i = book.entries.firstIndex(where: { $0.id == id }) else { throw BookError.changed }
            book.entries.remove(at: i)
            book.folders?.removeAll { $0.id == id }
            if book.defaultID == id { book.defaultID = nil }
        }
    }

    private func publish(_ book: Contents, revision: Data?) {
        self.revision = revision
        loaded = true
        contents = book
    }

    private func modify(_ edit: (inout Contents) throws -> Void) throws {
        if !loaded { try load() }
        var next = contents
        try edit(&next)
        if revision == nil && next.entries.isEmpty && next.automatic == nil { return }
        guard let folder = try openDirectory(writing: true) else { throw BookError.write }
        defer { close(folder) }
        // Authenticate and compare under the same directory lock before replacing anything.
        let saved = try read(folder)
        guard saved.revision == revision else { throw BookError.changed }
        let key = saved.key ?? SymmetricKey(size: .bits256)
        let json = try JSONEncoder().encode(next)
        let box = try AES.GCM.seal(json, using: key, authenticating: context)
        guard let data = box.combined else { throw BookError.write }

        if saved.key == nil {
            try write(key.withUnsafeBytes { Data($0) }, to: keyFile, in: folder, replacing: false)
        }
        do {
            try write(data, to: dataFile, in: folder, replacing: saved.key != nil)
        } catch {
            if saved.key == nil { unlinkat(folder, keyFile, 0) }
            throw error
        }
        publish(next, revision: data)
    }

    private func read(_ folder: Int32) throws -> (book: Contents, key: SymmetricKey?, revision: Data?) {
        let raw = try bytes(keyFile, in: folder)
        let data = try bytes(dataFile, in: folder)
        if raw == nil && data == nil { return (Contents(), nil, nil) }
        guard let raw, raw.count == 32, let data else { throw BookError.damaged }
        let key = SymmetricKey(data: raw)
        do {
            let box = try AES.GCM.SealedBox(combined: data)
            let json = try AES.GCM.open(box, using: key, authenticating: context)
            let book = try JSONDecoder().decode(Contents.self, from: json)
            return (book, key, data)
        } catch {
            throw BookError.damaged
        }
    }

    // The only two persistent files live under a private directory. No plaintext
    // is staged on disk, and file operations stay anchored to the open directory.
    private func openDirectory(writing: Bool) throws -> Int32? {
        if writing {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && !writing && errno == ENOENT { return nil }
        guard fd >= 0 else { throw BookError.permission }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), !writing || fchmod(fd, 0o700) == 0 else {
            close(fd)
            throw BookError.permission
        }
        guard flock(fd, LOCK_NB | (writing ? LOCK_EX : LOCK_SH)) == 0 else {
            close(fd)
            throw BookError.busy
        }
        return fd
    }

    private func bytes(_ file: String, in folder: Int32) throws -> Data? {
        let fd = openat(folder, file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw BookError.permission }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw BookError.permission }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }

    private func write(_ data: Data, to file: String, in folder: Int32, replacing: Bool) throws {
        let temporary = ".\(UUID().uuidString).tmp"
        let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BookError.write }
        defer { close(fd); unlinkat(folder, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        let flags = replacing ? 0 : UInt32(RENAME_EXCL)
        guard renameatx_np(folder, temporary, folder, file, flags) == 0 else { throw BookError.write }
    }
}

struct PasswordBookView: View {
    private enum Reveal: Equatable {
        case entry(UUID)
        case editor
    }

    @ObservedObject var book: PasswordBook
    @Binding var filenamePassword: Bool
    @Binding var passwordNotes: Bool
    @Binding var commentPassword: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var revealed: Reveal?
    @State private var editing = false
    @State private var editID: UUID?
    @State private var name = ""
    @State private var password = ""
    @State private var makeDefault = false
    @State private var deleting: PasswordBook.Entry?
    @State private var loadFailure: String?
    @State private var errorText: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "key.fill").font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.tint).frame(width: 42, height: 42)
                    .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 4) {
                    Text(editID == nil ? "密码本" : "编辑密码").font(.system(size: 19, weight: .semibold))
                    Text("密码加密保存在这台 Mac 上。")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            Toggle(isOn: $filenamePassword) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("自动识别文件名里的解压密码").fontWeight(.medium)
                    Text("优先使用压缩包名或可见文件名中标注的密码，仅用于当前层，不自动保存。")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .accessibilityLabel("自动识别文件名里的解压密码")
            Toggle(isOn: $passwordNotes) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("读取密码提示文件").fontWeight(.medium)
                    Text("读取同目录的提示文件名和密码说明 TXT 正文。仅用于当前层，不自动保存。")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .accessibilityLabel("读取密码提示文件")
            Toggle("读取 ZIP 归档注释中明确标注的密码",isOn:$commentPassword)
                .toggleStyle(.switch).help("仅支持可读取的 UTF-8 归档注释，不读取条目注释，不保存。")
            if loadFailure == nil {
                automaticSetting
            }
            Group {
                if let loadFailure {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.orange)
                        Text(loadFailure).multilineTextAlignment(.center).padding(.horizontal, 24)
                    }
                } else if editing {
                    editor
                } else {
                    list
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.primary.opacity(0.1)))
            HStack(spacing: 10) {
                if loadFailure != nil {
                    Button("重试") { reload() }
                    Spacer()
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                } else if editing {
                    Spacer()
                    Button(book.entries.isEmpty ? "关闭" : "取消") {
                        if book.entries.isEmpty { dismiss() } else { endEdit() }
                    }.keyboardShortcut(.cancelAction)
                    Button(editID == nil ? "添加密码" : "保存修改") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button { beginEdit(nil) } label: { Label("添加密码", systemImage: "plus") }
                    Spacer()
                    Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }.controlSize(.large)
        }
        .padding(22)
        .frame(width: 568, height: 598)
        .onAppear { reload() }
        .onDisappear { revealed = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            revealed = nil
        }
        .onExitCommand {
            if editing && !book.entries.isEmpty { endEdit() } else { dismiss() }
        }
        .alert("密码本", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("好") { errorText = nil }
        } message: { Text(errorText ?? "") }
    }

    private var automaticSetting: some View {
        Toggle(isOn: Binding(
            get: { book.automaticEnabled },
            set: { enabled in perform { try book.setAutomaticEnabled(enabled) } }
        )) {
            VStack(alignment: .leading, spacing: 4) {
                Text("自动尝试已保存的密码").fontWeight(.medium)
                Text(book.automaticEnabled
                     ? "先试来源文件夹关联的密码，再试常用密码和其他记录。"
                     : "停用目录关联、密码本自动填写和手输复用。仍可指定本批密码。")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .accessibilityLabel("自动尝试已保存的密码")
    }

    private var editor: some View {
        Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 16) {
            GridRow {
                Text("名称")
                TextField("例如，工作资料", text: $name).focused($nameFocused)
                    .accessibilityLabel("密码名称")
            }
            GridRow {
                Text("密码")
                HStack(spacing: 8) {
                    Group {
                        if revealed == .editor {
                            TextField("输入解压密码", text: $password)
                                .autocorrectionDisabled().privacySensitive()
                        } else {
                            SecureField("输入解压密码", text: $password)
                        }
                    }
                    .accessibilityLabel("解压密码")
                    revealButton(for: .editor)
                }
            }
            GridRow {
                Color.clear.frame(width: 0, height: 0)
                Toggle("设为常用", isOn: $makeDefault).toggleStyle(.checkbox)
            }
        }
        .textFieldStyle(.roundedBorder)
        .controlSize(.large)
        .padding(.horizontal, 24)
        .onAppear { nameFocused = true }
    }

    private func revealButton(for target: Reveal) -> some View {
        let visible = revealed == target
        let title = visible ? "隐藏密码" : "显示密码"
        return Button {
            revealed = visible ? nil : target
        } label: {
            Image(systemName: visible ? "eye.slash" : "eye")
                .font(.system(size: 14)).frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityLabel(title)
    }

    private func folderMenu(_ entry: PasswordBook.Entry) -> some View {
        Menu {
            Button("关联来源文件夹…") {
                revealed = nil
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.prompt = "关联"
                panel.message = "仅匹配压缩包直接所在的文件夹。重新关联将替换该文件夹原有的优先密码。"
                if panel.runModal() == .OK, let url = panel.url {
                    perform { try book.associate(url,with:entry.id) }
                }
            }
            ForEach(book.folders(for:entry.id),id:\.self) { path in
                Button("解除关联  " + path) { perform { try book.forgetFolder(path,for:entry.id) } }
            }
        } label: { Image(systemName:book.folders(for:entry.id).isEmpty ? "folder.badge.plus" : "folder.fill") }
        .menuStyle(.borderlessButton).fixedSize().help("关联或移除来源文件夹").accessibilityLabel("来源文件夹")
    }

    private var list: some View {
        let entries = book.orderedEntries
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(entries) { entry in
                    let isDefault = entry.id == book.defaultID
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(entry.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                    .help(entry.name)
                                if isDefault {
                                    Text("常用").font(.caption.weight(.medium)).foregroundStyle(.tint)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(.tint.opacity(0.12), in: Capsule()).fixedSize()
                                }
                                Text("解压成功 \(entry.useCount) 次").font(.caption).monospacedDigit()
                                    .foregroundStyle(.secondary).fixedSize()
                            }
                            if revealed == .entry(entry.id) {
                                Text(verbatim: entry.password)
                                    .font(.system(size: 13, design: .monospaced))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .privacySensitive().textSelection(.enabled)
                            } else {
                                Text("••••••••").font(.system(size: 13)).foregroundStyle(.secondary)
                                    .accessibilityLabel("密码已隐藏")
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                        HStack(spacing: 12) {
                            Button(isDefault ? "取消常用" : "设为常用") {
                                revealed = nil
                                perform { try book.setDefault(id: isDefault ? nil : entry.id) }
                            }.buttonStyle(.link).fixedSize()
                            folderMenu(entry)
                            revealButton(for: .entry(entry.id))
                            Button { beginEdit(entry) } label: { Image(systemName: "pencil") }
                                .help("编辑密码").accessibilityLabel("编辑密码")
                            Button { revealed = nil; deleting = entry } label: { Image(systemName: "trash") }
                                .help("删除密码").accessibilityLabel("删除密码")
                        }
                        .frame(height: 36)
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    if entry.id != entries.last?.id { Divider().padding(.horizontal, 16) }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .alert("删除密码？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { entry in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                perform {
                    try book.remove(id: entry.id)
                    if book.entries.isEmpty { beginEdit(nil) }
                }
            }
        } message: { entry in Text("将从这台 Mac 的密码本中删除「\(entry.name)」。") }
    }

    private func reload() {
        do {
            try book.load()
            loadFailure = nil
            if book.entries.isEmpty { beginEdit(nil) } else { endEdit() }
        } catch { loadFailure = error.localizedDescription }
    }

    private func beginEdit(_ entry: PasswordBook.Entry?) {
        revealed = nil
        editID = entry?.id
        name = entry?.name ?? ""
        password = entry?.password ?? ""
        makeDefault = entry == nil ? book.entries.isEmpty : editID == book.defaultID
        editing = true
    }

    private func endEdit() {
        revealed = nil
        name = ""
        password = ""
        editID = nil
        editing = false
    }

    private func save() {
        perform {
            if let editID {
                try book.update(id: editID, name: name, password: password, makeDefault: makeDefault)
            } else {
                try book.save(name: name, password: password, makeDefault: makeDefault)
            }
            endEdit()
        }
    }

    private func perform(_ operation: () throws -> Void) {
        do { try operation() } catch { errorText = error.localizedDescription }
    }
}
