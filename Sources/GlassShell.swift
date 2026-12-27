import SwiftUI
import WebKit

/// The bundled page draws the toolbar, grid and home controls. The queue,
/// secure fields and all file operations stay on the native side.
struct GlassShell: NSViewRepresentable {
    @ObservedObject var model: Workspace
    @ObservedObject var background: WindowBackground
    @Environment(\.colorScheme) private var scheme
    @Binding var failed: Bool
    @Binding var hovering: Bool

    private var title: String {
        switch model.page {
        case .archive: return "包内文件"
        case .review: return "批量解压"
        case .results: return "处理结果"
        case .busy:
            if model.mode == .pack { return "压缩准备" }
            if model.inspecting { return "读取清单" }
            return model.scanning ? "扫描压缩包" : "解压进度"
        default: return ""
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FileDropWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator,name:"workspace")
        let view = FileDropWebView(frame:.zero,configuration:config)
        view.receiver = context.coordinator
        view.navigationDelegate = context.coordinator
        view.underPageBackgroundColor = .windowBackgroundColor
        view.registerForDraggedTypes([.fileURL])
        if let url = Coordinator.resource {
            view.loadFileURL(url,allowingReadAccessTo:url)
        } else {
            DispatchQueue.main.async { failed = true }
        }
        return view
    }

    func updateNSView(_ view: FileDropWebView, context: Context) {
        let home = model.page == .home
        let state: NSDictionary = [
            "page":model.page.rawValue, "title":title, "pack":model.mode == .pack,
            "dark":scheme == .dark, "photo":background.photo != nil, "recursive":model.options.recursive,
            "imageID":background.photo?.id ?? "", "custom":background.style == .custom,
            "dim":background.dim, "blur":background.blur, "loading":background.loading,
            "destination":home ? model.options.output?.name ?? "" : "",
            "filter":home && model.options.filter.enabled ? model.options.filter.summary : "",
            "notice":home ? model.notice ?? "" : ""
        ]
        context.coordinator.parent = self
        guard state != context.coordinator.state else { return }
        context.coordinator.state = state
        context.coordinator.render(view)
    }

    static func dismantleNSView(_ view: FileDropWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName:"workspace")
        view.navigationDelegate = nil
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        static let resource = Bundle.main.url(forResource:"Glass",withExtension:"html")
        var parent: GlassShell
        var state = NSDictionary()
        private var loaded = false
        private var renderedImage: String?
        private var picker: NSPopover?
        init(_ parent: GlassShell) { self.parent = parent }

        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.targetFrame?.isMainFrame == true && action.request.url == Self.resource ? .allow : .cancel)
        }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            renderedImage = nil
            loaded = true
            render(view)
        }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { parent.failed = true }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { parent.failed = true }
        func webViewWebContentProcessDidTerminate(_ view: WKWebView) { parent.failed = true }

        func render(_ view: WKWebView) {
            guard loaded else { return }
            // Moving a slider or updating the queue must not re-send image data.
            var arguments: [String:Any] = ["state":state,"image":NSNull()]
            let imageID = state["imageID"] as? String
            if renderedImage != imageID {
                arguments["image"] = parent.background.photo?.source ?? ""
                renderedImage = imageID
            }
            view.callAsyncJavaScript("window.updateShell(state,image)",arguments:arguments,in:nil,in:.page) { [weak self] result in
                if case .failure = result { self?.parent.failed = true }
            }
        }

        private func showBackground(at x: CGFloat, in view: WKWebView) {
            guard x.isFinite, view.bounds.contains(NSPoint(x:x,y:30)) else { return }
            if let picker, picker.isShown { picker.performClose(nil); return }
            let panel = NSPopover()
            panel.behavior = .transient
            let background = parent.background
            let controller = NSHostingController(rootView:BackgroundPicker(background:background) { [weak panel] in
                panel?.performClose(nil)
                DispatchQueue.main.async { background.choose() }
            })
            controller.sizingOptions = [.preferredContentSize]
            panel.contentViewController = controller
            picker = panel
            let y = view.isFlipped ? 50 : view.bounds.height - 50
            panel.show(relativeTo:NSRect(x:x-1,y:y,width:2,height:1),of:view,preferredEdge:.maxY)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.frameInfo.request.url == Self.resource,
                  NSApp.modalWindow == nil else { return }
            if let info = message.body as? [String:Double], let x = info["background"], let view = message.webView {
                showBackground(at:x,in:view)
                return
            }
            guard let action = message.body as? String else { return }
            let model = parent.model
            guard model.idle else { return }
            if action == "back" { model.back(); return }
            guard model.canAdd else { return }
            if action == "book", model.mode == .extract { model.showBook = true; return }
            guard model.review == nil else { return }
            if action == "settings", model.mode == .extract { model.showSettings = true; return }
            if action == "pack" { model.changeMode(.pack); return }
            if action == "extract" { model.changeMode(.extract); return }
            guard model.page == .home else { return }
            switch action {
            case "file", "folder": model.choose(folder:action == "folder")
            case "destination": model.choose(folder:true,output:true)
            case "reset": model.options.output = nil
            case "filter": model.showFilter = true
            case "recursiveOn", "recursiveOff": model.options.recursive = action == "recursiveOn"
            default: break
            }
        }
    }
}

/// Never hand a Finder drop to the web document or navigate to the dropped URL.
final class FileDropWebView: WKWebView {
    weak var receiver: GlassShell.Coordinator?
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let accept = receiver?.parent.model.canAdd == true && sender.draggingPasteboard.canReadObject(
            forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true])
        receiver?.parent.hovering = accept
        return accept ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        receiver?.parent.hovering == true ? .copy : []
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { receiver?.parent.hovering = false }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { receiver?.parent.model.canAdd == true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        receiver?.parent.hovering = false
        guard let model = receiver?.parent.model, model.canAdd,
              let urls = sender.draggingPasteboard.readObjects(forClasses:[NSURL.self],
                  options:[.urlReadingFileURLsOnly:true]) as? [URL], !urls.isEmpty else { return false }
        model.add(urls)
        return true
    }
}
