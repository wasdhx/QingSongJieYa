import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Only the extraction worker waits. The main queue remains free to draw the
/// form, handle keyboard events, and cancel the job while input is pending.
final class ExtractionPrompt: Identifiable {
    enum Kind {
        case folder(reason: String)
        case password(PasswordPrompt)
    }

    let id = UUID()
    let file: String
    let kind: Kind
    private let gate = DispatchSemaphore(value: 0)
    private var answer: String?

    init(_ file: String, _ kind: Kind) {
        self.file = file
        self.kind = kind
    }

    fileprivate func waitForAnswer() -> String? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        gate.wait()
        return answer
    }

    fileprivate func finish(_ value: String?) {
        dispatchPrecondition(condition: .onQueue(.main))
        answer = value
        gate.signal()
    }
}

final class Workspace: ObservableObject {
    enum Mode { case extract, pack }
    @Published private(set) var mode: Mode = .extract
    @Published var batchPassword = ""
    @Published var archive: ArchivePreview?
    @Published var inspecting = false
    @Published var packing: PackingSummary?
    @Published var pauseRequested = false
    private(set) var control: Runner?
    @Published var inputs: [URL] = [] {
        didSet {
            packing = nil
            hasFolder = inputs.contains { $0.kind == .typeDirectory }
            if inputs.isEmpty { batchPassword = "" }
        }
    }
    @Published var options = Options.restored() {
        didSet { options.saveSwitches() }
    }
    @Published var reports: [Report] = []
    @Published private(set) var pendingInput: ExtractionPrompt?
    @Published var running = false
    @Published var cancelling = false
    @Published var title = ""
    @Published var detail = ""
    @Published var fraction: Double?
    @Published var notice: String?
    @Published var cancelled = false
    @Published var showBook = false
    @Published var showHelp = false
    @Published var showFilter = false
    @Published var showSettings = false
    @Published var review: [BatchItem]?
    @Published var scanning = false
    @Published var trashCount = 0
    private(set) var hasFolder = false
    @Published private(set) var importing = false
    var idle: Bool { !running && !importing && !showBook && !showHelp && !showFilter && !showSettings }
    var canAdd: Bool { idle && archive == nil }

    enum Page: String { case home, queue, busy, review, archive, results }
    var page: Page {
        if running { return .busy }
        if archive != nil { return .archive }
        if review != nil { return .review }
        if !reports.isEmpty { return .results }
        return inputs.isEmpty ? .home : .queue
    }

    // A navigation action never stops a worker or touches anything on disk.
    func back() {
        guard idle else { return }
        switch page {
        case .archive: archive = nil
        case .review: review = nil
        case .queue, .results: clear()
        case .home, .busy: return
        }
        notice = nil
    }
    private enum Outcome { case preview([BatchItem]); case finished([Report]); case archive(ArchivePreview) }
    let book = PasswordBook()
    private var saveAfterSuccess = false
    var finishTermination = false
    func changeMode(_ newMode: Mode) {
        guard canAdd, newMode != mode, reports.isEmpty else { return }
        mode = newMode
        options.output = nil
        packing = nil
        notice = nil
        review = nil
        archive = nil
        batchPassword = ""
        trashCount = 0
    }

    func togglePause() {
        guard running, !cancelling, pendingInput == nil else { return }
        pauseRequested.toggle()
        control?.pause(pauseRequested)
    }

    private func preparePacking() {
        guard canAdd, !inputs.isEmpty else { return }
        let task = PackingPreparation()
        control = task.runner
        title = "正在统计压缩内容"
        detail = "只读取文件信息"
        fraction = nil
        running = true
        cancelling = false
        cancelled = false
        packing = nil
        notice = nil
        let urls = inputs
        DispatchQueue.global(qos:.userInitiated).async {
            let result = Result { try task.run(urls) }
            DispatchQueue.main.async {
                self.running = false
                self.cancelled = self.cancelling
                self.cancelling = false
                self.pauseRequested = false
                self.control = nil
                if self.cancelled { self.notice = "已取消统计，原件已保留。" }
                else {
                    switch result {
                    case .success(let summary): self.packing = summary
                    case .failure(let error): self.notice = error.localizedDescription
                    }
                }
                if self.finishTermination { NSApp.reply(toApplicationShouldTerminate:true) }
            }
        }
    }

    func add(_ urls: [URL]) {
        guard canAdd, !urls.isEmpty else { return }
        review = nil
        if !reports.isEmpty { clear() }
        notice = nil
        var paths = Set(inputs.map(\.path))
        let additions = urls.filter(\.isFileURL).map(\.standardizedFileURL)
            .filter { paths.insert($0.path).inserted }
        inputs.append(contentsOf: additions)
    }

    func dropped(_ providers: [NSItemProvider]) -> Bool {
        guard canAdd else { return false }
        let type = UTType.fileURL.identifier
        let candidates = providers.filter { $0.hasItemConformingToTypeIdentifier(type) }
        guard !candidates.isEmpty else { return false }
        importing = true
        // One update per drop, in Finder order, even if a provider is slow.
        var received = [URL?](repeating:nil, count:candidates.count)
        var pending = candidates.count
        for (index,provider) in candidates.enumerated() {
            provider.loadDataRepresentation(forTypeIdentifier:type) { [weak self] data,_ in
                let url = data.flatMap { URL(dataRepresentation:$0,relativeTo:nil) }
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let url, url.isFileURL { received[index] = url }
                    pending -= 1
                    guard pending == 0 else { return }
                    self.importing = false
                    let urls = received.compactMap { $0 }
                    self.add(urls)
                    if urls.count < received.count {
                        self.notice = "\(received.count - urls.count) 项未能添加，请用「选择文件」或「选择文件夹」重试。"
                    }
                }
            }
        }
        return true
    }

    func choose(folder: Bool, output: Bool = false) {
        guard canAdd || (output && !running && !importing && (archive != nil || showSettings)) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = folder
        panel.canChooseFiles = !folder
        panel.canCreateDirectories = output
        panel.allowsMultipleSelection = !output
        panel.prompt = output ? "解压到这里" : "添加"
        panel.title = output ? "选择解压位置" : (folder ? "选择要扫描的文件夹" : "选择文件或任意一个分卷")
        if mode == .pack { panel.title = folder ? "选择待压缩的文件夹" : "选择待压缩的文件" }
        if output { panel.directoryURL = options.output ?? inputs.first?.parent }
        if panel.runModal() == .OK {
            if output { options.output = panel.url }
            else { add(panel.urls) }
        }
    }

    func clear() {
        guard !running else { return }
        review = nil
        trashCount = 0
        archive = nil
        inputs = []
        reports = []
        notice = nil
        cancelled = false
    }

    private func requestInput(_ request: ExtractionPrompt) -> String? {
        DispatchQueue.main.async {
            guard self.running, !self.cancelling else {
                request.finish(nil)
                return
            }
            self.saveAfterSuccess = false
            if self.pauseRequested { self.togglePause() }
            self.pendingInput = request
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        return request.waitForAnswer()
    }

    func answer(_ request: ExtractionPrompt, value: String?, remember: Bool = false) {
        // Ignore a repeated click or a delayed submission from a prior layer.
        guard pendingInput === request else { return }
        if case .password = request.kind { saveAfterSuccess = value != nil && remember }
        pendingInput = nil
        request.finish(value)
    }

    private func passwordAccepted(_ name: String, _ password: AcceptedPassword) {
        defer { saveAfterSuccess = false }
        let id: UUID
        switch password {
        case .saved(let entryID):
            id = entryID
        case .manual(let value):
            let existing = book.orderedEntries.first { $0.password.utf8.elementsEqual(value.utf8) }
            do {
                if let existing {
                    id = existing.id
                    if saveAfterSuccess { try book.setDefault(id:id) }
                } else {
                    guard saveAfterSuccess else { return }
                    let stem = (name as NSString).deletingPathExtension
                    var label = stem
                    var number = 2
                    while book.entries.contains(where: { nameKey($0.name) == nameKey(label) }) {
                        label = "\(stem) (\(number))"
                        number += 1
                    }
                    try book.save(name:label,password:value,makeDefault:true)
                    guard let newID = book.defaultID else { return }
                    id = newID
                }
            } catch {
                notice = "密码未保存。" + error.localizedDescription
                return
            }
        }
        do { try book.recordSuccess(id:id) }
        catch { notice = "密码使用次数未更新。" + error.localizedDescription }
    }

    func start() {
        if mode == .pack { preparePacking() }
        else { execute(scan:hasFolder) }
    }
    func inspect(_ item: BatchItem? = nil) {
        execute(scan:false,inspect:true,inspectedItem:item)
    }
    func extractSelection(_ entries: Set<ArchiveEntry>) {
        guard let archive else { return }
        do {
            let chosen = try archive.plan(entries)
            self.archive = nil
            unpack([chosen],trash:[])
        } catch { notice = error.localizedDescription }
    }
    func resume(_ branch: InnerFailure) {
        do {
            let item = try branch.plan()
            execute(scan:false,chosen:[item],retrying:reports,branch:branch)
        } catch { notice = error.localizedDescription }
    }
    func preview() { execute(scan:true) }
    func unpack(_ chosen:[BatchItem], trash:Set<String>) {
        guard !chosen.isEmpty else { return }
        execute(scan:false,chosen:chosen,trash:trash)
    }
    func retry() {
        guard reports.contains(where:\.canRetry) else { return }
        execute(scan:false,retrying:reports)
    }

    private func execute(scan:Bool, chosen:[BatchItem]? = nil, trash:Set<String> = [],
                         retrying previous:[Report] = [], branch:InnerFailure? = nil,
                         inspect:Bool = false, inspectedItem:BatchItem? = nil) {
        guard canAdd, mode == .extract, !inputs.isEmpty else { return }
        if !scan && (batchPassword.utf8.count >= 4096 || batchPassword.utf8.contains(0) || batchPassword.contains(where:\.isNewline)) {
            notice = "本批密码过长或含有换行，请重新填写。"
            return
        }
        let urls = inputs
        inspecting = inspect
        if !inspect { review = nil }
        scanning = scan
        trashCount = chosen?.filter { $0.canTrash && trash.contains($0.id) }.reduce(0) { $0 + $1.group.pieces.count } ?? 0
        saveAfterSuccess = false
        reports = []
        notice = nil
        if !scan {
            do { try book.load() } catch { notice = "无法读取密码本。" + error.localizedDescription }
        }
        running = true
        cancelling = false
        cancelled = false
        fraction = nil
        title = urls.count == 1 && !hasFolder ? urls[0].name : (scan ? "正在查找压缩包" : "准备解压")
        detail = ""
        let bin = Bundle.main.bundleURL.child("Contents").child("Helpers")
        var activeOptions = options
        if branch != nil {
            activeOptions.output = nil
            activeOptions.filter.enabled = false
        }
        let task = Unpacker(bin:bin, options:activeOptions, batchPassword:scan ? nil : batchPassword,
                            directoryPassword:{ [weak self] parents in
            DispatchQueue.main.sync { self?.book.preferredID(for:parents) }
        }, autofill:{ [weak self] in
            DispatchQueue.main.sync { self?.book.autofill ?? .disabled }
        }, status:{ [weak self] name, message, fraction in
            DispatchQueue.main.async {
                guard let self, !self.cancelling else { return }
                self.title = name
                self.detail = message
                self.fraction = fraction
            }
        }, ask:{ [weak self] name, prompt in
            self?.requestInput(ExtractionPrompt(name, .password(prompt)))
        }, accepted:{ [weak self] name, password in
            DispatchQueue.main.sync { self?.passwordAccepted(name, password) }
        }, rename:{ [weak self] name, reason in
            self?.requestInput(ExtractionPrompt(name, .folder(reason:reason)))
        })
        if !scan && !inspect { batchPassword = "" }
        control = task.tool
        DispatchQueue.global(qos:.userInitiated).async { [weak self] in
            let result = Result<Outcome, Error> {
                if scan { return .preview(try task.preview(urls)) }
                if inspect {
                    if let inspectedItem { return .archive(try task.inspect(inspectedItem)) }
                    let items = try task.preview(urls)
                    guard items.count == 1 else { return .preview(items) }
                    return .archive(try task.inspect(items[0]))
                }
                if branch == nil && !previous.isEmpty {
                    let pending = RetryBatch.items(from:previous)
                    return .finished(try task.runPlanned(pending))
                }
                if let chosen { return .finished(try task.runPlanned(chosen,trash:trash)) }
                return .finished(try task.run(urls))
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.cancelled = self.cancelling
                self.cancelling = false
                self.running = false
                self.scanning = false
                self.trashCount = 0
                self.control = nil
                self.pauseRequested = false
                self.inspecting = false
                if self.cancelled { self.batchPassword = "" }
                switch result {
                case .success(.archive(let preview)):
                    if !self.cancelled { self.archive = preview }
                case .success(.preview(let rows)):
                    if self.cancelled { self.notice = "已取消扫描。" } else { self.review = rows }
                case .success(.finished(let rows)):
                    if let branch, let row = rows.first {
                        self.reports = previous
                        if row.output != nil {
                            if let index = self.reports.firstIndex(where:{ $0.inner.contains { $0.id == branch.id } }) {
                                self.reports[index].inner.removeAll { $0.id == branch.id }
                                if self.reports[index].inner.isEmpty && !self.reports[index].otherWarning {
                                    self.reports[index].warning = false
                                    self.reports[index].message = "已从内层继续解压，原件和此前的输出均已保留。"
                                }
                            }
                            self.reports.append(row)
                        } else { self.notice = row.message }
                    } else { self.reports = RetryBatch.merged(previous,with:rows) }
                case .failure(let error):
                    if !previous.isEmpty { self.reports = previous }
                    else if !task.cancelledReports.isEmpty { self.reports = task.cancelledReports }
                    else if error is CancellationError, let chosen {
                        // Cancelled before the first output. Keep only the chosen
                        // groups, without carrying over any Trash selection.
                        self.reports = chosen.map {
                            Report(source:$0.group.source,output:nil,message:"已取消，原件已保留。",retryGroup:$0.group,cancelled:true,selection:$0.selection,selectionStamp:$0.stamp)
                        }
                    }
                    self.notice = error is CancellationError ? "已取消，原件已保留。" : error.localizedDescription
                }
                if self.finishTermination { NSApp.reply(toApplicationShouldTerminate:true) }
            }
        }
    }
    func stop() {
        cancelling = true
        title = "正在取消"
        detail = scanning ? "正在停止扫描" : "正在清理临时文件"
        fraction = nil
        control?.cancel()
        batchPassword = ""
        if let pendingInput { answer(pendingInput, value:nil) }
    }
}

private final class WorkspaceWindow: NSWindow {
    weak var workspace: Workspace?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Leave Escape to a modal panel, text input or a running task's prompt.
        if event.keyCode == 53, event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty,
           let workspace, workspace.idle, workspace.page != .home, attachedSheet == nil,
           NSApp.modalWindow == nil, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            if !event.isARepeat { workspace.back() }
            return true
        }
        return super.performKeyEquivalent(with:event)
    }
}

@main @MainActor
final class Application: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let appName = Bundle.main.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String ?? "轻松解压"
    let state = Workspace()
    let background = WindowBackground()
    private var window: NSWindow!

    static func main() {
        let application = NSApplication.shared
        let delegate = Application()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { application.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setMenu()
        let size = NSSize(width:788,height:534)
        let w = WorkspaceWindow(contentRect:NSRect(origin:.zero,size:size),
                         styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],
                         backing:.buffered, defer:false)
        w.workspace = state
        w.title = appName
        w.titleVisibility = .hidden
        w.toolbarStyle = .unified
        w.toolbar = NSToolbar(identifier:"Jieya")
        w.titlebarAppearsTransparent = true
        w.titlebarSeparatorStyle = .none
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.minSize = NSSize(width:660,height:500)
        let host = NSHostingView(rootView:ContentView(model:state,background:background))
        host.sizingOptions = []
        host.safeAreaRegions = []
        w.contentView = host
        w.setFrame(NSRect(origin:w.frame.origin,size:size),display:true)
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        if !state.canAdd {
            let alert = NSAlert()
            alert.messageText = "请完成当前操作后再添加文件。"
            alert.runModal()
            return
        }
        state.changeMode(.extract)
        state.add(urls)
        window?.makeKeyAndOrderFront(nil)
        sender.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if !state.running { return true }
        NSApp.terminate(nil)
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard state.running else { return .terminateNow }
        if !state.cancelling {
            let panel = NSAlert()
            panel.messageText = "要停止当前任务并退出吗？"
            panel.informativeText = "已完成的结果会保留。未完成的压缩包不会移到废纸篓。"
            panel.addButton(withTitle:"继续处理")
            panel.addButton(withTitle:"停止并退出")
            if panel.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        if !state.running { return .terminateNow }
        state.finishTermination = true
        state.stop()
        return .terminateLater
    }

    @objc func back() {
        guard window?.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        state.back()
    }
    @objc func togglePhoto() { background.toggle() }
    @objc func choosePhoto() { background.choose() }
    @objc func toggleAppearance() {
        let isDark = background.photo != nil || window.effectiveAppearance.bestMatch(from:[.aqua,.darkAqua]) == .darkAqua
        background.select(.grid)
        NSApp.appearance = NSAppearance(named:isDark ? .aqua : .darkAqua)
    }
    @objc func systemAppearance() {
        background.select(.grid)
        NSApp.appearance = nil
    }

    @objc func selectFiles() { state.choose(folder:false) }
    @objc func selectFolder() { state.choose(folder:true) }
    @objc func showUsage() {
        guard state.canAdd else { return }
        state.showHelp = true
    }
    @objc func about() {
        let alert = NSAlert()
        let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? ""
        alert.messageText = "\(appName) \(version)（构建 \(build)）"
        alert.informativeText = "Apple Silicon  ·  macOS 14 或更高版本\n\n按内容识别改过后缀的压缩包和视频中的附加包，支持分卷和最多 8 层连续解压。所有文件均在本机处理。\n\n内置 Ziplark 0.7.0 和 7-Zip 26.06。\n\n问题反馈  cnczmo@gmail.com"
        alert.addButton(withTitle:"好")
        alert.addButton(withTitle:"第三方许可")
        if alert.runModal() == .alertSecondButtonReturn, let root = Bundle.main.resourceURL {
            NSWorkspace.shared.open(root.child("licenses"))
        }
    }
    private func setMenu() {
        let bar = NSMenu()
        func menu(_ name: String) -> NSMenu {
            let group = bar.addItem(withTitle:name, action:nil,keyEquivalent:"")
            let child = NSMenu(title:name)
            group.submenu = child
            return child
        }
        let app = menu(appName)
        app.addItem(withTitle:"关于" + appName, action:#selector(about),keyEquivalent:"").target = self
        app.addItem(.separator())
        app.addItem(withTitle:"隐藏" + appName,action:#selector(NSApplication.hide(_:)),keyEquivalent:"h")
        app.addItem(withTitle:"退出" + appName,action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let file = menu("文件")
        file.addItem(withTitle:"添加文件…",action:#selector(selectFiles),keyEquivalent:"o").target = self
        let folder = file.addItem(withTitle:"添加文件夹…",action:#selector(selectFolder),keyEquivalent:"O")
        folder.target = self
        folder.keyEquivalentModifierMask = [.command,.shift]
        file.addItem(.separator())
        file.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        let edit = menu("编辑")
        edit.addItem(withTitle:"剪切",action:#selector(NSText.cut(_:)),keyEquivalent:"x")
        edit.addItem(withTitle:"复制",action:#selector(NSText.copy(_:)),keyEquivalent:"c")
        edit.addItem(withTitle:"粘贴",action:#selector(NSText.paste(_:)),keyEquivalent:"v")
        edit.addItem(withTitle:"全选",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
        let view = menu("显示")
        view.addItem(withTitle:"返回",action:#selector(back),keyEquivalent:"[").target = self
        view.addItem(.separator())
        view.addItem(withTitle:"切换深浅外观",action:#selector(toggleAppearance),keyEquivalent:"d").target = self
        view.addItem(withTitle:"跟随系统外观",action:#selector(systemAppearance),keyEquivalent:"").target = self
        view.addItem(.separator())
        view.addItem(withTitle:"选择背景图片…",action:#selector(choosePhoto),keyEquivalent:"").target = self
        view.addItem(withTitle:"切换网格与图片背景",action:#selector(togglePhoto),keyEquivalent:"b").target = self
        let windows = menu("窗口")
        windows.addItem(withTitle:"最小化",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        windows.addItem(withTitle:"缩放",action:#selector(NSWindow.performZoom(_:)),keyEquivalent:"")
        NSApp.windowsMenu = windows
        let help = menu("帮助")
        help.addItem(withTitle:appName + "使用说明",action:#selector(showUsage),keyEquivalent:"?").target = self
        NSApp.helpMenu = help
        NSApp.mainMenu = bar
    }
}
