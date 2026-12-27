import SwiftUI
import AppKit
import UniformTypeIdentifiers

private let blue = Color(nsColor:.systemBlue)
private let line = Color.primary.opacity(0.095)
private let shape = RoundedRectangle(cornerRadius:15,style:.continuous)

private struct PrimaryAction: ButtonStyle {
    @Environment(\.colorScheme) var scheme
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        let ink = scheme == .dark ? Color.black : Color.white
        let fill = scheme == .dark ? Color.white : Color.black
        configuration.label
            .font(.system(size:14,weight:.semibold))
            .padding(.horizontal,19).frame(minHeight:40)
            .foregroundStyle(ink)
            .background(fill.opacity(configuration.isPressed ? 0.74 : 0.93),in:Capsule())
            .overlay(Capsule().strokeBorder(ink.opacity(0.12)))
            .shadow(color:.black.opacity(0.12),radius:6,y:3)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .contentShape(Capsule())
            .opacity(enabled ? 1 : 0.4)
    }
}

struct ContentView: View {
    @ObservedObject var model: Workspace
    @ObservedObject var background: WindowBackground
    @Environment(\.colorScheme) private var mode
    @State private var hovering = false
    @State private var onlyProblems = false
    @State private var failed = false
    @State private var editingFilter = false

    private var finished: Bool { !model.reports.isEmpty }
    private var card: Color { (background.photo != nil || mode == .dark) ? Color.white.opacity(0.045) : Color.white.opacity(0.55) }

    var body: some View {
        ZStack {
            if failed {
                fallback
            } else {
                GlassShell(model:model,background:background,failed:$failed,hovering:$hovering)
            }
            if model.page != .home {
                ZStack {
                    if let items = model.review {
                        // Keep selection, query and scroll offset while inspecting a single item.
                        BatchReview(model:model,items:items)
                            .opacity(model.page == .review ? 1 : 0)
                            .allowsHitTesting(model.page == .review)
                            .accessibilityHidden(model.page != .review)
                            .disabled(model.page != .review)
                    }
                    if let archive = model.archive {
                        ArchiveBrowser(model:model,preview:archive)
                    } else if model.page != .review {
                        mainPanel
                    }
                }
                .frame(maxWidth:.infinity,maxHeight:.infinity)
                .padding(.top,60)
            }
            if hovering && model.canAdd {
                RoundedRectangle(cornerRadius:18).strokeBorder(blue.opacity(0.75),lineWidth:2)
                    .background(blue.opacity(0.05),in:shape).padding(8).allowsHitTesting(false)
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .ignoresSafeArea()
        .environment(\.colorScheme,background.photo != nil ? .dark : mode)
        .sheet(isPresented:$model.showBook) {
            PasswordBookView(book:model.book, filenamePassword:$model.options.filenamePassword,
                             passwordNotes:$model.options.passwordNotes,commentPassword:$model.options.commentPassword)
        }
        .sheet(isPresented:$model.showSettings) {
            VStack(spacing:18) {
                HStack {
                    Text("解压选项").font(.title2.bold())
                    Spacer()
                    Button("完成") { model.showSettings = false }.keyboardShortcut(.defaultAction)
                }
                settings
            }.padding(24).frame(width:564)
                .sheet(isPresented:$editingFilter) { FileTypeEditor(filter:$model.options.filter) }
        }
        .sheet(isPresented:$model.showFilter) { FileTypeEditor(filter:$model.options.filter) }
        .sheet(isPresented:$model.showHelp) { UsageGuide() }
        .disabled(model.importing)
        .onDrop(of:[UTType.fileURL.identifier],isTargeted:$hovering,perform:model.dropped)
    }

    // Keep navigation and the file picker usable if the WebKit process is unavailable.
    private var fallback: some View {
        VStack(spacing:0) {
            HStack {
                if model.page != .home && !model.running {
                    Button("返回",systemImage:"chevron.left",action:model.back)
                }
                Spacer()
                if model.page == .home || model.page == .queue {
                    Picker("任务模式",selection:Binding(get:{model.mode},set:model.changeMode)) {
                        Text("解压").tag(Workspace.Mode.extract)
                        Text("压缩").tag(Workspace.Mode.pack)
                    }.labelsHidden().pickerStyle(.segmented).frame(width:166)
                }
                Spacer()
                if model.canAdd && model.mode == .extract {
                    Button("密码本") { model.showBook = true }
                    if model.review == nil { Button("解压选项") { model.showSettings = true } }
                }
            }.padding(.leading,94).padding(.trailing,26).frame(height:60)
            Divider()
            Spacer()
            if model.page == .home {
                Text("拖入文件或文件夹").font(.system(size:40,weight:.semibold))
                Text(model.notice ?? (model.mode == .pack ? "统计文件数量和大小，暂不创建压缩包" : "支持 ZIP、RAR、7z 和分卷，改过后缀也能识别"))
                    .foregroundStyle(.secondary).padding(.top,12)
                HStack(spacing:16) {
                    Button("选择文件") { model.choose(folder:false) }
                    Button("选择文件夹") { model.choose(folder:true) }
                }.controlSize(.extraLarge).padding(.top,38)
                Spacer()
                Spacer().frame(height:60)
            }
        }.background(.background)
    }

    private var mainPanel: some View {
        VStack(spacing:0) {
            Group {
                if let request = model.pendingInput {
                    ViewThatFits(in:.vertical) {
                        ExtractionInputView(model:model,request:request)
                        ScrollView { ExtractionInputView(model:model,request:request) }
                    }.id(request.id)
                } else if model.running { progress }
                else if finished { results }
                else { queue }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
                .frame(maxWidth:880).padding(.horizontal,60).padding(.vertical,18)
            footer.frame(height:73).padding(.horizontal,37)
        }
    }

    private func heading(_ title: String) -> some View {
        HStack(spacing:15) {
            Text(title).font(.system(size:22,weight:.semibold)).fixedSize()
            Spacer()
            if !model.hasFolder && model.mode == .extract {
                if model.inputs.count == 1 {
                    Button("预览包内文件") { model.inspect() }.buttonStyle(.plain)
                }
                Button("批量选择…") { model.preview() }.buttonStyle(.plain)
            }
            Button("清空") { model.clear() }.buttonStyle(.plain).foregroundStyle(.secondary)
            Menu {
                Button("添加文件…") { model.choose(folder:false) }
                Button("添加文件夹…") { model.choose(folder:true) }
            } label:{ Label("添加",systemImage:"plus") }
                .fixedSize().controlSize(.large).menuIndicator(.hidden)
        }.frame(height:58)
    }

    private var queue: some View {
        VStack(spacing:0) {
            heading("已添加 \(model.inputs.count) 项")
            Divider()
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(model.inputs,id:\.path) { url in
                        let folder = url.kind == .typeDirectory
                        HStack(spacing:15) {
                            Image(systemName:folder ? "folder" : model.mode == .pack ? "doc" : "doc.zipper")
                                .font(.system(size:22,weight:.regular)).frame(width:25)
                            VStack(alignment:.leading,spacing:4) {
                                Text(url.name).font(.system(size:15,weight:.medium)).lineLimit(1).truncationMode(.middle)
                                Text(url.parent.path).font(.system(size:12)).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            if folder {
                                Text("文件夹").foregroundStyle(.secondary).fixedSize()
                            } else if let count = (try? files.attributesOfItem(atPath:url.path)[.size]) as? NSNumber {
                                Text(prettyBytes(count.int64Value)).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                            }
                            Button { model.inputs.removeAll { $0 == url }; model.notice = nil } label:{
                                Image(systemName:"xmark").font(.system(size:13)).frame(width:26,height:26)
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(.secondary).help("移出列表").accessibilityLabel("移出列表")
                        }
                        .padding(.horizontal,4).frame(height:65).help(url.path)
                        Divider()
                    }
                }
            }.frame(maxHeight:min(325,CGFloat(model.inputs.count)*66))
            if model.mode == .pack {
                packInfo.padding(.top,12)
            } else {
                HStack(spacing:14) {
                    if model.hasFolder {
                        Toggle("包含子文件夹",isOn:$model.options.subfolders).toggleStyle(.checkbox)
                        Text(model.options.filter.enabled ? "扫描后可勾选压缩包，筛选时保留原件。" :
                             "扫描后可勾选压缩包，并决定是否保留原件。").foregroundStyle(.secondary)
                    } else {
                        Label(model.options.filter.enabled ? "按类型筛选时保留原压缩包。" :
                              "默认保留原件。可在「批量选择」中设置成功后移到废纸篓。",systemImage:"checkmark.shield")
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength:0)
                }.font(.system(size:12)).frame(height:48)
            }
            if let note = model.notice {
                Label(note,systemImage:"exclamationmark.circle").foregroundStyle(.orange)
                    .font(.system(size:12)).lineLimit(2).help(note)
            }
        }
    }

    private var locationAndFilter: some View {
        HStack(spacing:14) {
            Menu {
                Button("原文件所在位置") { model.options.output = nil }
                Button("选择其他文件夹…") { model.choose(folder:true,output:true) }
            } label: {
                Label(model.options.output?.name ?? "原文件所在位置",systemImage:"folder")
                    .lineLimit(1).truncationMode(.middle)
            }.menuStyle(.borderlessButton).fixedSize(horizontal:false,vertical:true)
                .frame(maxWidth:164).help(model.options.output?.path ?? "原文件所在位置")
            Divider().frame(height:20)
            Button { model.showFilter = true } label: {
                HStack(spacing:7) {
                    Image(systemName:"line.3.horizontal.decrease")
                    Text(model.options.filter.enabled ? model.options.filter.summary : "全部文件").lineLimit(1)
                    Image(systemName:"chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
            }.buttonStyle(.plain).help("文件筛选")
        }.frame(maxWidth:314,alignment:.leading)
    }

    @ViewBuilder private var progress: some View {
        if let runner = model.control { LiveProgress(model:model,runner:runner) }
    }

    private var packInfo: some View {
        VStack(alignment:.leading,spacing:8) {
            if let input = model.packing {
                Text("\(input.files) 个文件 · \(input.directories) 个文件夹 · \(prettyBytes(input.bytes))").font(.headline)
                Text("已跳过 \(input.skipped) 项 · 输出 \(prettyBytes(input.outputBytes))").foregroundStyle(.secondary)
            } else {
                Label("压缩准备",systemImage:"archivebox").font(.headline)
            }
            Text("仅统计文件信息，跳过链接和特殊文件。当前版本暂不创建压缩包。")
                .foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,alignment:.leading).padding(18).background(card,in:shape)
    }

    private var results: some View {
        let issues = model.reports.filter(\.needsAttention)
        let warnings = issues.filter { $0.output != nil }.count
        let stopped = issues.filter(\.cancelled).count
        let failed = issues.count - warnings - stopped
        let count = model.reports.count - issues.count
        return VStack(spacing:0) {
            HStack(spacing:12) {
                if stopped > 0 { Text("已取消 \(stopped)").foregroundStyle(.secondary) }
                Label("成功 \(count)",systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                if warnings > 0 {
                    Label("需检查 \(warnings)",systemImage:"exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                if failed > 0 {
                    Label("未完成 \(failed)",systemImage:"xmark.circle.fill").foregroundStyle(.red)
                }
                Spacer(minLength:0)
                if !issues.isEmpty && count > 0 {
                    Toggle("只看异常",isOn:$onlyProblems).toggleStyle(.checkbox)
                }
            }.font(.system(size:13,weight:.medium)).padding(.horizontal,18).frame(height:51)
            Divider()
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(onlyProblems && !issues.isEmpty ? issues : model.reports,id:\.source.path) { row in
                        HStack(spacing:13) {
                            Image(systemName:row.output == nil ? (row.cancelled ? "stop.circle.fill" : "xmark.circle.fill") :
                                    (row.warning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                                .font(.system(size:21)).frame(width:24)
                                .foregroundStyle(row.output == nil ? (row.cancelled ? Color.secondary : Color.red) : (row.warning ? Color.orange : Color.green))
                            VStack(alignment:.leading,spacing:4) {
                                Text(row.source.name).font(.system(size:14,weight:.medium)).lineLimit(1).truncationMode(.middle)
                                    .help(row.source.path)
                                Text(row.message).foregroundStyle(row.needsAttention ? Color.primary : Color.secondary).font(.system(size:12))
                                    .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                                Text(row.timing)
                                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                ForEach(row.inner) { branch in
                                    HStack {
                                        Text("第 \(branch.level) 层 · " + branch.group.display)
                                            .lineLimit(1).truncationMode(.middle).help(branch.group.source.path)
                                        Button("继续解压") { model.resume(branch) }.disabled(branch.stamp == nil)
                                    }
                                    Text(branch.stamp == nil ? "无法确认分卷或文件身份，请重新选择。" : branch.reason)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                let path = (row.output ?? row.source).path
                                HStack(spacing:6) {
                                    Text(row.output == nil ? "原件" : "解压到").fixedSize()
                                    Text(path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                }.font(.caption).foregroundStyle(.secondary).help(path)
                            }
                            Spacer()
                            if let out = row.output {
                                Button("打开文件夹") { NSWorkspace.shared.open(out) }.help(out.path)
                            } else {
                                Button("查看原件") { NSWorkspace.shared.activateFileViewerSelecting([row.source]) }
                            }
                        }
                        .padding(.horizontal,18).padding(.vertical,14)
                        Divider().padding(.leading,55)
                    }
                }
            }
        }.onDisappear { onlyProblems = false }
    }

    private func glyph(_ symbol: String) -> some View {
        Image(systemName:symbol).font(.system(size:15,weight:.semibold))
            .foregroundStyle(.primary).frame(width:31,height:31)
    }

    private func setting(_ label: String, _ note: String, symbol: String, value: Binding<Bool>) -> some View {
        HStack(spacing:13) {
            glyph(symbol)
            VStack(alignment:.leading,spacing:4) {
                Text(label).font(.system(size:14,weight:.medium))
                Text(note).font(.system(size:12)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.88)
            }
            Spacer(minLength:10)
            Toggle(label,isOn:value).labelsHidden().toggleStyle(.switch).controlSize(.regular)
        }.padding(.horizontal,17).frame(height:47)
    }

    private var settings: some View {
        VStack(spacing:0) {
            HStack(spacing:13) {
                glyph("folder")
                VStack(alignment:.leading,spacing:4) {
                    Text("解压到").font(.system(size:14,weight:.medium))
                    Text(model.options.output?.path ?? (model.options.cross ? "原文件所在位置，跨文件夹时使用共同的上级目录" : "原文件所在的文件夹"))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .font(.system(size:12)).help(model.options.output?.path ?? "每个压缩包都解压到各自所在的位置")
                }
                Spacer()
                if model.options.output != nil {
                    Button("恢复默认") { model.options.output = nil }.buttonStyle(.link)
                }
                Button("更改…") { model.choose(folder:true,output:true) }
            }.padding(.horizontal,17).frame(height:50)
            Divider().padding(.leading,61)
            HStack(spacing:13) {
                glyph("line.3.horizontal.decrease.circle")
                VStack(alignment:.leading,spacing:4) {
                    Text("只保留指定类型").font(.system(size:14,weight:.medium))
                    Text(model.options.filter.enabled ? model.options.filter.summary +
                         (model.options.filter.combine ? " · 集中存放" : " · 保留分类") :
                         "当前保留全部，可多选视频、图片和其他类型")
                        .lineLimit(1).truncationMode(.tail).font(.system(size:12))
                        .foregroundStyle(model.options.filter.enabled ? blue : Color.secondary)
                        .help(model.options.filter.summary)
                }
                Spacer(minLength:4)
                Button("选择类型…") {
                    editingFilter = true
                }
                Toggle("只保留指定类型",isOn:$model.options.filter.enabled)
                    .labelsHidden().toggleStyle(.switch)
            }.padding(.horizontal,17).frame(height:50)
            Divider().padding(.leading,61)
            setting("跨文件夹查找分卷","自动归集不同子文件夹中的分卷，识别被改乱的后缀",
                    symbol:"folder.badge.gearshape",value:$model.options.cross)
            Divider().padding(.leading,61)
            setting("识别附加压缩包","检查能正常播放的 MP4 等文件中是否还藏着压缩包",
                    symbol:"doc.text.magnifyingglass",value:$model.options.deep)
            Divider().padding(.leading,61)
            setting("连续解压","最多解开 8 层，新建文件夹沿用最外层压缩包主名",
                    symbol:"square.3.layers.3d",value:$model.options.recursive)
            Divider().padding(.leading,61)
            setting("合并同名文件夹","只合并连续解压新建的同名层级，保留并列的独立压缩包分类",
                    symbol:"rectangle.stack",value:$model.options.mergeSameName)
                .disabled(!model.options.recursive)
            Divider().padding(.leading,61)
            setting("去掉多余文件夹","优先使用空文件夹，逐层去掉多余目录，保留不同分类",
                    symbol:"folder.badge.minus",value:$model.options.tidy)
        }
        .background(card,in:shape).overlay(shape.stroke(line,lineWidth:1))
    }

    private var footer: some View {
        let moved = model.reports.reduce(0) { $0 + $1.trashed }
        let retryCount = model.reports.filter(\.canRetry).count
        return HStack(spacing:12) {
            if !model.running && !finished && model.mode == .extract {
                locationAndFilter
            } else if model.importing {
                Label("正在添加文件…",systemImage:"doc.badge.plus").foregroundStyle(.secondary)
            } else if let note = model.notice {
                Label(note,systemImage:"exclamationmark.circle").foregroundStyle(.orange)
                    .font(.system(size:12)).lineLimit(2).help(note)
            } else if model.trashCount > 0 {
                Label("仅将成功解压的原件移到废纸篓",systemImage:"trash")
                    .font(.system(size:12)).foregroundStyle(.secondary)
            } else if moved > 0 {
                Label("\(moved) 个原文件已移到废纸篓",systemImage:"trash")
                    .font(.system(size:12)).foregroundStyle(.secondary)
            } else if model.reports.contains(where:{ $0.output == nil && !$0.canRetry }) {
                Label("请检查原文件后重新添加",systemImage:"exclamationmark.triangle")
                    .font(.system(size:12)).foregroundStyle(.orange)
            } else if retryCount > 0 {
                Label("重试时保留原件",systemImage:"checkmark.shield")
                    .font(.system(size:12)).foregroundStyle(.secondary)
            } else if model.reports.contains(where:{ $0.warning }) {
                Label("请检查上方的处理结果",systemImage:"exclamationmark.triangle")
                    .font(.system(size:12)).foregroundStyle(.orange)
            } else if model.mode == .pack {
                Label("保留原件",systemImage:"checkmark.shield").foregroundStyle(.secondary)
            } else {
                Label("保留原件，不覆盖已有文件",systemImage:"checkmark.shield")
                    .font(.system(size:12)).foregroundStyle(.secondary)
            }
            Spacer()
            if model.running {
                Button(model.pendingInput != nil ? "取消本批" : (model.mode == .pack ? "取消统计" : (model.inspecting ? "取消预览" : (model.scanning ? "取消扫描" : "取消解压")))) { model.stop() }
                    .controlSize(.large).disabled(model.cancelling)
                if !model.cancelling && model.pendingInput == nil {
                    Button(model.pauseRequested ? "继续" : "暂停") { model.togglePause() }.buttonStyle(PrimaryAction())
                }
            } else if finished {
                if retryCount > 0 {
                    Button("新任务") { model.clear() }.controlSize(.large)
                    Button { model.retry() } label: {
                        Label("重试未解压项 (\(retryCount))",systemImage:"arrow.clockwise")
                            .frame(minHeight:23)
                    }.buttonStyle(PrimaryAction()).controlSize(.large)
                } else {
                    Button { model.clear() } label:{
                        Label("新任务",systemImage:"plus").frame(minWidth:85,minHeight:23)
                    }.buttonStyle(PrimaryAction()).controlSize(.large)
                }
            } else if model.mode == .pack {
                Button("统计压缩内容") { model.start() }.buttonStyle(PrimaryAction())
                    .controlSize(.large).disabled(model.inputs.isEmpty)
            } else {
                if !model.inputs.isEmpty { BatchSecret(model:model) }
                Button { model.start() } label:{
                    Label(model.hasFolder ? "扫描压缩包" : "开始解压",systemImage:model.hasFolder ? "folder.badge.magnifyingglass" : "arrow.down.to.line")
                        .font(.system(size:14,weight:.semibold)).frame(width:110,height:23)
                }.buttonStyle(PrimaryAction()).controlSize(.large)
                    .keyboardShortcut(.defaultAction).disabled(model.inputs.isEmpty)
            }
        }
    }
}

private struct FileTypeEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var filter: OutputFilter
    @State private var draft: OutputFilter
    @State private var custom: String

    init(filter: Binding<OutputFilter>) {
        _filter = filter
        _draft = State(initialValue:filter.wrappedValue)
        _custom = State(initialValue:filter.wrappedValue.other.joined(separator:", "))
    }

    var body: some View {
        let extra = OutputFilter.extensions(custom)
        let empty = !draft.videos && !draft.images && (extra?.isEmpty ?? true)
        VStack(alignment:.leading,spacing:16) {
            Label("只保留指定类型",systemImage:"line.3.horizontal.decrease.circle")
                .font(.title2.bold())
            Text("解压并校验后再筛选，可同时保留多种类型。")
                .foregroundStyle(.secondary)
            VStack(alignment:.leading,spacing:14) {
                HStack {
                    Toggle("视频",isOn:$draft.videos)
                        .focusEffectDisabled()
                        .frame(width:90,alignment:.leading)
                    Text("MP4、MOV、MKV、AVI、WebM 等").foregroundStyle(.secondary)
                }
                HStack {
                    Toggle("图片",isOn:$draft.images).frame(width:90,alignment:.leading)
                    Text("JPG、PNG、HEIC、GIF、WebP 等").foregroundStyle(.secondary)
                }
                Divider()
                Text("其他扩展名").fontWeight(.medium)
                TextField("例如 srt, ass, mp3, pdf",text:$custom)
                    .accessibilityLabel("其他扩展名").textFieldStyle(.roundedBorder)
                if extra == nil {
                    Text("请填写扩展名，用逗号或空格分隔。不要输入路径或通配符。").foregroundStyle(.red)
                } else if empty {
                    Text("请至少选择一种类型或填写一个扩展名。").foregroundStyle(.orange)
                } else {
                    Text("用逗号或空格分隔，不区分大小写。留空则只用上方勾选的类型。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.toggleStyle(.checkbox).padding(16)
                .background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:12))
            Toggle("根据文件内容识别视频和图片",isOn:Binding(get:{ draft.recognizeContent == true },
                                                            set:{ draft.recognizeContent = $0 }))
            Text("优先识别常见媒体文件头，无法判断时按扩展名。自定义扩展名始终按字面匹配。")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("将每个压缩包的结果集中到一个文件夹",isOn:$draft.combine)
            Text(draft.combine ? "各层的同名文件会自动编号，原压缩包始终保留。" :
                 "保留原来的分类目录和原压缩包。没有匹配文件时可更改筛选后重试。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("保留全部") { filter.enabled = false; dismiss() }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用并开启") {
                    guard let extra, !empty else { return }
                    draft.other = extra
                    draft.enabled = true
                    filter = draft
                    dismiss()
                }.keyboardShortcut(.defaultAction)
                    .disabled(extra == nil || empty)
            }.controlSize(.large)
        }.padding(24).frame(width:480)
    }
}

private struct ExtractionInputView: View {
    @ObservedObject var model: Workspace
    let request: ExtractionPrompt
    @State private var value = ""
    @State private var remember = false
    @FocusState private var focused: Bool

    private var isPassword: Bool {
        if case .password = request.kind { return true }
        return false
    }

    private var title: String {
        switch request.kind {
        case .password(let prompt): return prompt.message
        case .folder: return "请为解压文件夹命名"
        }
    }

    private var canSubmit: Bool {
        isPassword ? !value.isEmpty : !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment:.leading, spacing:18) {
            VStack(alignment:.leading, spacing:8) {
                Image(systemName:isPassword ? "lock.fill" : "folder.badge.plus")
                    .font(.system(size:25, weight:.medium)).foregroundStyle(blue)
                    .frame(width:52,height:52)
                    .background(blue.opacity(0.1),in:RoundedRectangle(cornerRadius:14))
                    .padding(.bottom,4)
                Text(title).font(.system(size:19,weight:.semibold))
                Text(verbatim:request.file).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).help(request.file)
            }
            switch request.kind {
            case .folder(let reason):
                Text(reason).fixedSize(horizontal:false,vertical:true).foregroundStyle(.secondary)
                TextField("新文件夹名称",text:$value)
                    .accessibilityLabel("新文件夹名称").focused($focused)
                    .autocorrectionDisabled()
            case .password:
                if !model.book.entries.isEmpty {
                    Menu("从密码本选择…") {
                        ForEach(model.book.orderedEntries) { entry in
                            Button(entry.name) { value = entry.password; focused = true }
                        }
                    }.frame(maxWidth:.infinity)
                }
                SecureField("解压密码",text:$value).accessibilityLabel("解压密码").focused($focused)
                if !model.inspecting {
                    Toggle("解压成功后保存到本机并设为常用密码",isOn:$remember)
                        .toggleStyle(.checkbox).controlSize(.regular)
                }
            }
            HStack(spacing:12) {
                Spacer()
                Button("跳过此项") { model.answer(request,value:nil) }.keyboardShortcut(.cancelAction)
                Button(model.inspecting ? "读取清单" : (isPassword ? "解压" : "继续")) {
                    model.answer(request,value:value,remember:remember)
                }
                .buttonStyle(PrimaryAction()).keyboardShortcut(.defaultAction).disabled(!canSubmit)
            }.padding(.top,4)
        }
        .textFieldStyle(.roundedBorder).controlSize(.large)
        .frame(maxWidth:390).padding(30)
        .onAppear { focused = true }
    }
}

private struct BatchReview: View {
    @ObservedObject var model: Workspace
    let items: [BatchItem]
    let available: Set<String>
    let volumes: Set<String>
    let recyclable: Set<String>
    @State private var selected: Set<String>
    @State private var trash = Set<String>()
    @State private var showingPaths: String?
    @State private var query = ""
    @FocusState private var searching: Bool

    init(model: Workspace, items: [BatchItem]) {
        self.model = model
        self.items = items
        let eligible = items.filter { $0.group.problem == nil }
        available = Set(eligible.map(\.id))
        volumes = Set(eligible.filter { $0.group.pieces.count > 1 }.map(\.id))
        recyclable = Set(eligible.filter(\.canTrash).map(\.id))
        _selected = State(initialValue:available)
    }

    private var chosen: [BatchItem] { items.filter { selected.contains($0.id) } }
    private var selectionSize: String? {
        var bytes: Int64 = 0
        for item in items where selected.contains(item.id) {
            guard let size = item.stamp?.byteCount, size <= Int64.max - bytes else { return nil }
            bytes += size
        }
        return selected.isEmpty ? nil : ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)
    }
    private var fileCount: Int {
        items.reduce(0) { $0 + (trash.contains($1.id) ? $1.group.pieces.count : 0) }
    }
    private var mode: Int {
        if trash.isEmpty { return 0 }
        return trash == selected.intersection(recyclable) ? 1 : 2
    }
    private func choose(_ ids:Set<String>) {
        selected = ids
        // A newly selected item always starts in keep mode.
        trash.formIntersection(ids)
    }

    var body: some View {
        let text = query.trimmingCharacters(in:.whitespacesAndNewlines)
        let matches = text.isEmpty ? items : items.filter { $0.matches(text) }
        let matchedIDs = text.isEmpty ? available : available.intersection(matches.map(\.id))
        let hidden = text.isEmpty ? 0 : selected.subtracting(matchedIDs).count
        return VStack(spacing:0) {
            VStack(spacing:0) {
                HStack(spacing:10) {
                    HStack(spacing:6) {
                        Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索文件名或路径",text:$query).textFieldStyle(.plain)
                            .focused($searching).onSubmit { searching = false }
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel("清除搜索").foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal,9).frame(height:29)
                        .background(Color.primary.opacity(0.055),in:RoundedRectangle(cornerRadius:8))
                    if text.isEmpty {
                        Button("全选") { choose(available) }.disabled(selected == available)
                        Button("仅选分卷") { choose(volumes) }.disabled(volumes.isEmpty)
                        Button("全不选") { choose([]) }.disabled(selected.isEmpty)
                    } else {
                        Button("仅选匹配项 (\(matchedIDs.count))") {
                            choose(matchedIDs)
                            query = ""
                            searching = false
                        }.disabled(matchedIDs.isEmpty)
                    }
                }.padding(.horizontal,16).frame(height:51)
                Divider()
                ScrollView {
                    LazyVStack(spacing:0) {
                        ForEach(matches) { item in
                            row(item)
                            Divider().padding(.leading,48)
                        }
                    }
                }.overlay {
                    if matches.isEmpty { Text("没有匹配的文件").foregroundStyle(.secondary) }
                }
                Divider()
                HStack(spacing:8) {
                    Text("已选 \(selected.count) / \(items.count) 项").fontWeight(.medium).foregroundStyle(.primary)
                    if let size = selectionSize {
                        Text("·  \(size)").monospacedDigit().help("所选原文件的总大小，包含所有分卷")
                    }
                    Spacer(minLength:2)
                    if hidden > 0 {
                        Text("另有 \(hidden) 项已选中但未显示").foregroundStyle(.orange)
                    } else if items.count > available.count {
                        Text("\(items.count - available.count) 项异常").foregroundStyle(.orange)
                    } else {
                        Text("点文件名查看原件").lineLimit(1)
                    }
                }.font(.system(size:12)).foregroundStyle(.secondary).padding(.horizontal,16).frame(height:37)
            }
            .frame(maxHeight:.infinity)
            .clipShape(shape)
            VStack(spacing:0) {
                HStack(spacing:12) {
                    Image(systemName:"folder").foregroundStyle(.primary).frame(width:24)
                    Text("解压到").fontWeight(.medium)
                    Text(model.options.output?.path ?? (model.options.cross ? "各自所在位置，跨目录分卷使用共同上级目录" : "各自所在的文件夹"))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).font(.system(size:12))
                    Spacer(minLength:0)
                    if model.options.output != nil {
                        Button("恢复默认") { model.options.output = nil }.buttonStyle(.link)
                    }
                    Button("更改…") { model.choose(folder:true,output:true) }
                }.padding(.horizontal,16).frame(height:52)
                Divider().padding(.leading,52)
                HStack(spacing:12) {
                    Image(systemName:trash.isEmpty ? "archivebox.fill" : "trash")
                        .foregroundStyle(trash.isEmpty ? Color.primary : Color.orange).frame(width:24)
                    if model.options.filter.enabled {
                        Text("只保留 " + model.options.filter.summary).fontWeight(.medium)
                            .lineLimit(1).help(model.options.filter.summary)
                    } else {
                        Text("解压成功后").fontWeight(.medium)
                    }
                    Spacer()
                    Picker("解压成功后的原件处理",selection:Binding(get:{ mode },set:{ option in
                        if option == 0 { trash.removeAll() }
                        if option == 1 { trash = selected.intersection(recyclable) }
                    })) {
                        Text("保留原压缩包").tag(0)
                        Text("移到废纸篓").tag(1)
                        if mode == 2 { Text("分别设置").tag(2) }
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                        .disabled(selected.isDisjoint(with:recyclable))
                }.padding(.horizontal,16).frame(height:53)
            }
            .overlay(alignment:.top) { Divider() }
            if let issue = model.notice { Text(issue).foregroundStyle(.orange).lineLimit(2).help(issue) }
            HStack(spacing:12) {
                if trash.isEmpty {
                    Label("所有原件都会保留",systemImage:"checkmark.shield")
                        .font(.system(size:12)).foregroundStyle(.secondary)
                } else {
                    Label("成功后移到废纸篓，最多 \(fileCount) 个原文件。失败的会保留。",systemImage:"trash")
                        .font(.system(size:12)).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
                }
                Spacer(minLength:0)
                BatchSecret(model:model)
                Button { model.unpack(chosen,trash:trash) } label:{
                    Text(hidden > 0 ? "解压全部已选 (\(selected.count))" : "开始解压 (\(selected.count))")
                        .frame(minWidth:98,minHeight:23)
                }
                .controlSize(.large).buttonStyle(PrimaryAction()).disabled(selected.isEmpty)
                .keyboardShortcut(searching || hidden > 0 ? nil : .defaultAction)
            }.frame(height:74)
        }.padding(.horizontal,40).padding(.top,8)
    }

    private func row(_ item:BatchItem) -> some View {
        let group = item.group
        let enabled = available.contains(item.id)
        let checked = selected.contains(item.id)
        let title = group.display
        let parent = group.directory.path
        let whereFrom = group.folderCount > 1 ? "\(group.folderCount) 个文件夹  ·  \(parent)" : parent
        return HStack(spacing:12) {
            Toggle(title,isOn:Binding(get:{ checked },set:{ on in
                if on { selected.insert(item.id) }
                else { selected.remove(item.id); trash.remove(item.id) }
            })).toggleStyle(.checkbox).labelsHidden().disabled(!enabled).accessibilityLabel("选择 " + title)
            Image(systemName: enabled ? (item.attachment == nil ? (group.pieces.count > 1 ? "square.stack.3d.up.fill" : "doc.zipper") : "film") : "exclamationmark.triangle.fill")
                .font(.system(size:18)).frame(width:22).foregroundStyle(enabled ? Color.primary : Color.orange)
            Button { showingPaths = item.id } label:{
                VStack(alignment:.leading,spacing:4) {
                    HStack(spacing:5) {
                        Text(title).font(.system(size:13,weight:.medium)).lineLimit(1).truncationMode(.middle)
                        if group.pieces.count > 1 {
                            Text("\(group.pieces.count) 卷").font(.caption).foregroundStyle(.secondary).fixedSize()
                        }
                        Image(systemName:"info.circle").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(group.problem ?? item.protectReason ?? whereFrom)
                        .foregroundStyle(enabled ? Color.secondary : Color.orange)
                        .font(.system(size:11)).multilineTextAlignment(.leading).lineLimit(enabled ? 1 : 2).truncationMode(.middle)
                }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(group.source.path)
            .popover(isPresented:Binding(get:{showingPaths == item.id},set:{if !$0 { showingPaths = nil }})) {
                VStack(alignment:.leading,spacing:10) {
                    Text("原文件（\(group.pieces.count)）").font(.headline)
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:10) {
                            ForEach(group.pieces,id:\.path) { piece in
                                HStack {
                                    Text(piece.path).font(.system(size:12)).textSelection(.enabled)
                                        .fixedSize(horizontal:false,vertical:true)
                                    Spacer()
                                    Button { NSWorkspace.shared.activateFileViewerSelecting([piece]) } label:{
                                        Image(systemName:"magnifyingglass")
                                    }.help("在访达中显示")
                                }
                            }
                        }
                    }.frame(height:min(230,CGFloat(group.pieces.count)*58))
                }.padding(18).frame(width:414)
            }
            if let bytes = item.stamp?.byteCount {
                Text(ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file))
                    .foregroundStyle(.secondary).font(.caption).monospacedDigit().fixedSize()
            }
            if enabled {
                Button { model.inspect(item) } label: { Image(systemName:"eye") }
                    .help("预览包内文件").accessibilityLabel("预览 " + title)
            }
            if item.canTrash {
                Picker("处理 " + title,selection:Binding(get:{trash.contains(item.id)},set:{ on in
                    if on && checked { trash.insert(item.id) } else { trash.remove(item.id) }
                })) {
                    Text("保留").tag(false)
                    Text("移到废纸篓").tag(true)
                }.labelsHidden().pickerStyle(.menu).frame(width:119).disabled(!checked)
                  .tint(trash.contains(item.id) ? .orange : .secondary)
            } else {
                Text(enabled ? "保留原件" : "跳过").foregroundStyle(.secondary).frame(width:119)
            }
        }.padding(.horizontal,16).frame(minHeight:61)
    }
}

private struct UsageGuide: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("使用说明").font(.title2.bold())
            tip("doc.zipper", "单个压缩包", "拖入文件，或按 ⌘O 添加。改过后缀的压缩包可以直接尝试解压。开启「识别附加压缩包」还会检查视频等文件，扫描大文件需要一些时间。")
            tip("folder", "批量处理与分卷", "按 ⇧⌘O 添加文件夹，选错时点左上角「返回」或按 Esc。分卷散落在不同位置时，添加共同的上级文件夹，开启「跨文件夹查找分卷」和「包含子文件夹」。扫描后点文件名可查看各卷。")
            tip("eye", "预览与手选", "单个文件点「预览包内文件」，批量清单点眼睛图标。勾选后仅解压此包的所选内容，保留原件及路径。关闭预览可回到整包解压。")
            tip("folder.badge.plus", "解压位置", "连续解压沿用最外层主名。合并同名文件夹只处理应用创建的嵌套目录，保留并列分类，重名加序号。「去掉多余文件夹」可直接解到空文件夹。")
            tip("line.3.horizontal.decrease.circle", "只保留指定类型", "点左下角的文件筛选，勾选视频、图片或填写扩展名。可开启内容识别。只筛选本次成功解出的文件，保留原压缩包。")
            tip("key", "解压密码", "可先填仅本批使用的密码。之后依次尝试文件名、同目录说明、ZIP 注释、来源文件夹关联和其他密码本记录。各自动选项可在密码本关闭。")
            tip("checkmark.shield", "原件与重试", "暂停后可继续或取消。已完成的输出会保留。重试只处理未完成项，失败内包可单独继续。缺卷或原件变动时请重新选择。")
            Divider()
            HStack {
                Text("应用会记住开关设置，重启后恢复默认解压位置。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("好") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.frame(width:445).padding(26)
    }

    private func tip(_ icon: String, _ title: String, _ note: String) -> some View {
        HStack(alignment:.top,spacing:12) {
            Image(systemName:icon).font(.system(size:17)).foregroundStyle(blue).frame(width:22)
            VStack(alignment:.leading,spacing:4) {
                Text(title).font(.headline)
                Text(note).font(.system(size:13)).foregroundStyle(.secondary)
                    .lineSpacing(2).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}

private extension Report {
    var timing: String {
        if cancelled && engines.isEmpty && elapsed == 0 { return "未开始" }
        let used = engines.joined(separator:" + ")
        if used.isEmpty || message.hasPrefix(used) { return durationText(elapsed) }
        return used + " · " + durationText(elapsed)
    }
}

private func prettyBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)
}

private func durationText(_ time: TimeInterval) -> String {
    if time > 0 && time < 0.1 { return "不到 0.1 秒" }
    let seconds = Int(time)
    if seconds < 60 { return String(format:"%.1f 秒",time) }
    return String(format:"%02d:%02d:%02d",seconds/3600,seconds/60%60,seconds%60)
}

private struct LiveProgress: View {
    @ObservedObject var model: Workspace
    let runner: Runner

    var body: some View {
        TimelineView(.periodic(from:.now,by:0.25)) { _ in
            panel(runner.progressState.snapshot,runner.pauseState)
        }
    }

    private func panel(_ state: TaskProgress.Snapshot, _ pause: Runner.PauseState) -> some View {
        let paused = pause != .running
        let total = state.total.map { " / " + prettyBytes($0) } ?? ""
        let phase = model.cancelling ? "正在取消" :
            (paused ? (pause == .paused ? "已暂停" : "正在等待暂停") : state.phase)
        let percent = state.percent ?? (state.total == nil ? model.fraction.map { Int(($0*100).rounded()) } : nil)
        return VStack(spacing:12) {
            HStack(spacing:9) {
                Text(phase)
                if state.level > 0 { Text("·  第 \(state.level) 层") }
                if state.count > 0 { Text("·  第 \(state.item) 项，共 \(state.count) 项") }
            }.font(.system(size:15,weight:.medium)).foregroundStyle(.secondary)
            if let percent {
                Text("\(percent)%").font(.system(size:72,weight:.semibold)).tracking(-3)
            }
            Text(state.file.isEmpty ? model.title : state.file)
                .font(.system(size:22,weight:.semibold)).lineLimit(1).truncationMode(.middle).help(model.title)
            Group {
                if let percent {
                    GeometryReader { proxy in
                        Capsule().fill(Color.primary.opacity(0.12))
                            .overlay(alignment:.leading) {
                                Capsule().fill(Color.primary).frame(width:proxy.size.width * CGFloat(min(100,max(0,percent)))/100)
                            }
                    }.frame(height:5).accessibilityLabel("当前进度").accessibilityValue("\(percent)%")
                } else {
                    ProgressView().progressViewStyle(.linear).tint(.primary)
                }
            }.padding(.top,10)
            HStack {
                if model.mode == .pack { Text("已统计 " + prettyBytes(state.bytes) + " · 输出 0 字节") }
                else if state.total != nil || state.bytes > 0 { Text(prettyBytes(state.bytes) + total) }
                Spacer()
                if let rate = state.rate, rate > 0, !paused { Text(prettyBytes(Int64(min(rate,9e18))) + "/秒") }
                Spacer()
                if let remaining = state.remaining, remaining < 315360000, !paused {
                    Text("约 " + durationText(remaining))
                }
            }.foregroundStyle(.secondary)
            if let path = state.currentPath {
                Text("正在写入 " + path).lineLimit(1).truncationMode(.middle).help(path)
            }
            if !model.detail.isEmpty {
                Text(model.detail).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    .truncationMode(.middle).help(model.detail)
            }
            HStack {
                Text("已用 " + durationText(state.elapsed))
                Spacer()
                if state.count > 0 { Text("整批已处理 \(state.completed) / \(state.count)") }
            }.foregroundStyle(.secondary)
            if state.count > 1 {
                ProgressView(value:Double(state.completed),total:Double(state.count)).tint(.secondary)
            }
        }.monospacedDigit().frame(maxWidth:490)
    }
}

private struct ArchiveBrowser: View {
    @ObservedObject var model: Workspace
    let preview: ArchivePreview
    @State private var selection = IndexSet()
    @State private var query = ""
    private var inventory: Inventory { preview.inventory }

    private func selectedEntries() -> Set<ArchiveEntry> {
        // Drop partially selected directory records. The engine recreates
        // necessary ancestors for the remaining exact paths.
        var keep = selection
        for row in preview.rows where row.directory {
            if let index = row.index, !selection.isSuperset(of:row.members) { keep.remove(index) }
        }
        return Set(keep.map { inventory.entries[$0] })
    }

    private func row(_ item: PreviewRow) -> some View {
        let entry = item.index.map { inventory.entries[$0] }
        let selected = selection.isSuperset(of:item.members)
        return HStack(spacing:10) {
            Toggle("选择 " + item.path,isOn:Binding(get:{selected},set:{ on in
                if on { selection.formUnion(item.members) }
                else {
                    selection.subtract(item.members)
                    for parent in preview.rows where parent.directory && item.path.hasPrefix(parent.path + "/") {
                        if let index = parent.index { selection.remove(index) }
                    }
                }
            })).toggleStyle(.checkbox).labelsHidden().disabled(inventory.selectionIssue != nil)
            Image(systemName:item.directory ? "folder" : "doc").foregroundStyle(.primary)
            Text(verbatim:item.path.isEmpty ? "单文件压缩流" : item.path)
                .lineLimit(1).truncationMode(.middle).help(item.path)
            Spacer()
            if let entry, !entry.directory {
                if entry.encrypted { Label("已加密",systemImage:"lock.fill").font(.caption) }
                Text(entry.size.map(prettyBytes) ?? "大小未知").foregroundStyle(.secondary)
                    .monospacedDigit().frame(minWidth:74,alignment:.trailing)
            } else if item.directory {
                Text("文件夹").font(.caption).foregroundStyle(.secondary)
            }
        }.frame(height:34).padding(.horizontal,14)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(preview.item.group.display).font(.title3.bold()).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(inventory.regularCount) 个文件").foregroundStyle(.secondary)
                if inventory.sizeKnown { Text(prettyBytes(inventory.bytes)).foregroundStyle(.secondary) }
            }
            HStack {
                TextField("查找包内路径",text:$query).textFieldStyle(.roundedBorder)
                Button("全选") { selection = IndexSet(integersIn:inventory.entries.indices) }
                    .disabled(inventory.selectionIssue != nil)
                Button("清空选择") { selection = [] }
            }
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(query.isEmpty ? preview.rows : preview.rows.filter { $0.path.localizedStandardContains(query) }) { item in
                        row(item)
                        Divider().padding(.leading,42)
                    }
                }
            }.frame(maxHeight:.infinity).overlay(alignment:.top) { Divider() }
            if let issue = inventory.selectionIssue ?? model.notice {
                Text(issue).foregroundStyle(.orange)
            }
            Text("只解压当前包中勾选的内容，保留相对路径和原件，不筛选、不集中存放、不展开内包。加密文件在解压时验证密码。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Label(model.options.output?.path ?? preview.item.group.directory.path,systemImage:"folder")
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                if model.options.output != nil {
                    Button("恢复默认") { model.options.output = nil }.buttonStyle(.plain)
                }
                Button("更改位置…") { model.choose(folder:true,output:true) }
            }
            HStack {
                Text("已选 \(selection.count) 个条目" + (query.isEmpty ? "" : "（全部路径）")).foregroundStyle(.secondary)
                Spacer()
                Button("解压所选") { model.extractSelection(selectedEntries()) }
                    .buttonStyle(PrimaryAction()).disabled(selection.isEmpty || inventory.selectionIssue != nil)
                    .keyboardShortcut(.defaultAction)
            }.controlSize(.large).frame(height:61)
        }.padding(.horizontal,44).padding(.top,23).padding(.bottom,6)
    }
}

private struct BatchSecret: View {
    @ObservedObject var model: Workspace
    var body: some View {
        SecureField("本批密码（可选）",text:$model.batchPassword)
            .privacySensitive().textFieldStyle(.roundedBorder).frame(width:139)
            .help("优先用于本批，不保存。取消、执行结束或切换模式后清除。")
    }
}
