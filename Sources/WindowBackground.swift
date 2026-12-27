import SwiftUI
import ImageIO
import UniformTypeIdentifiers

// Decode only a display-sized frame, apply EXIF orientation and strip the original
// metadata. Neither the chosen path nor the original file is shared with WebKit.
struct WallpaperStore {
    let directory: URL
    var file: URL { directory.appendingPathComponent("Wallpaper.jpg") }
    static let maxPixels = 3200

    private static func thumbnail(_ source: CGImageSource, size: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source,0,[
            kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceCreateThumbnailWithTransform:true,
            kCGImageSourceThumbnailMaxPixelSize:size,
            kCGImageSourceShouldCacheImmediately:true
        ] as CFDictionary)
    }

    func importImage(_ url: URL) throws -> Photo {
        guard url.isFileURL, try url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true,
              let input = CGImageSourceCreateWithURL(url as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),
              let type = CGImageSourceGetType(input), UTType(type as String)?.conforms(to:.image) == true,
              let frame = Self.thumbnail(input,size:Self.maxPixels),
              CGImageSourceGetStatusAtIndex(input,0) == .statusComplete else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Give transparent PNGs an opaque base before JPEG encoding.
        guard let canvas = CGContext(data:nil,width:frame.width,height:frame.height,bitsPerComponent:8,
                                     bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,
                                     bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CocoaError(.fileReadTooLarge)
        }
        let rect = CGRect(x:0,y:0,width:frame.width,height:frame.height)
        canvas.setFillColor(gray:0.09,alpha:1)
        canvas.fill(rect)
        canvas.draw(frame,in:rect)
        let data = NSMutableData()
        guard let image = canvas.makeImage(),
              let encoder = CGImageDestinationCreateWithData(data,UTType.jpeg.identifier as CFString,1,nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(encoder,image,[kCGImageDestinationLossyCompressionQuality:0.9] as CFDictionary)
        guard CGImageDestinationFinalize(encoder) else { throw CocoaError(.fileWriteUnknown) }
        let jpeg = data as Data
        guard let photo = Photo(data:jpeg) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,
                                                attributes:[.posixPermissions:0o700])
        try jpeg.write(to:file,options:.atomic)
        return photo
    }

    func remove() throws {
        guard FileManager.default.fileExists(atPath:file.path) else { return }
        guard try file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.removeItem(at:file)
    }

    struct Photo {
        let id = UUID().uuidString
        let source: String
        let preview: CGImage

        init?(data: Data) {
            guard let input = CGImageSourceCreateWithData(data as CFData,nil),
                  CGImageSourceGetType(input) as String? == UTType.jpeg.identifier,
                  let thumb = WallpaperStore.thumbnail(input,size:224),
                  CGImageSourceGetStatusAtIndex(input,0) == .statusComplete else { return nil }
            source = "data:image/jpeg;base64," + data.base64EncodedString()
            preview = thumb
        }

        init?(url: URL) {
            guard let info = try? url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey]),
                  info.isRegularFile == true, let bytes = info.fileSize, bytes <= 24*1024*1024,
                  let data = try? Data(contentsOf:url) else { return nil }
            self.init(data:data)
        }
    }
}

@MainActor
final class WindowBackground: ObservableObject {
    enum Style: String { case grid, mountains, custom }
    private let store: WallpaperStore
    private let defaults: UserDefaults
    let mountains: WallpaperStore.Photo?
    @Published private(set) var custom: WallpaperStore.Photo?
    @Published private(set) var style: Style
    @Published private(set) var loading = false
    @Published var dim: Double { didSet { defaults.set(dim,forKey:"background.dim") } }
    @Published var blur: Double { didSet { defaults.set(blur,forKey:"background.blur") } }
    static let defaultDim = 0.34

    init(directory: URL = URL.applicationSupportDirectory.appending(path:"local.renyi.jieya/Appearance",directoryHint:.isDirectory),
         defaults: UserDefaults = .standard, mountainURL: URL? = Bundle.main.url(forResource:"alps",withExtension:"jpg")) {
        self.defaults = defaults
        let storage = WallpaperStore(directory:directory)
        store = storage
        mountains = mountainURL.flatMap(WallpaperStore.Photo.init(url:))
        custom = WallpaperStore.Photo(url:storage.file)
        dim = min(0.8,max(0,defaults.object(forKey:"background.dim") as? Double ?? Self.defaultDim))
        blur = min(20,max(0,defaults.double(forKey:"background.blur")))
        style = defaults.string(forKey:"background.style").flatMap(Style.init(rawValue:)) ?? .grid
        if style != .grid && photo == nil { select(.grid) }
    }

    var photo: WallpaperStore.Photo? {
        switch style {
        case .grid: return nil
        case .mountains: return mountains
        case .custom: return custom
        }
    }

    func select(_ next: Style) {
        guard !loading, next != .custom || custom != nil, next != .mountains || mountains != nil else { return }
        style = next
        defaults.set(next.rawValue,forKey:"background.style")
        if next != .grid { defaults.set(next.rawValue,forKey:"background.lastPhoto") }
    }

    func toggle() {
        let useCustom = custom != nil && defaults.string(forKey:"background.lastPhoto") == Style.custom.rawValue
        select(style == .grid ? (useCustom ? .custom : .mountains) : .grid)
    }

    func resetAdjustments() {
        dim = Self.defaultDim
        blur = 0
    }

    func setImage(_ url: URL) async throws {
        guard !loading else { return }
        loading = true
        let storage = store
        let result = await Task.detached(priority:.userInitiated) {
            try storage.importImage(url)
        }.result
        loading = false
        custom = try result.get()
        select(.custom)
    }

    func remove() throws {
        guard !loading else { return }
        try store.remove()
        if style == .custom { select(.grid) }
        custom = nil
        resetAdjustments()
    }

    func choose() {
        guard !loading, NSApp.modalWindow == nil, NSApp.mainWindow?.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "选择背景图片"
        panel.prompt = "设为背景"
        panel.message = "图片会按比例铺满窗口。应用只在本机保存一份显示用副本。"
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do { try await setImage(url) }
            catch {
                let alert = NSAlert()
                alert.messageText = "无法设置背景图片"
                alert.informativeText = "原背景已保留。请确认图片完整且本机有可用空间，或改用 JPEG、PNG、HEIC 等格式。"
                alert.runModal()
            }
        }
    }
}

struct BackgroundPicker: View {
    @ObservedObject var background: WindowBackground
    let choose: () -> Void
    @State private var removalError = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Text("窗口背景").font(.system(size:15,weight:.semibold))
                Spacer()
                Button(background.custom == nil ? "选择图片…" : "更换图片…",action:choose)
                    .buttonBorderShape(.capsule)
            }
            HStack(spacing:12) {
                tile(.grid,"网格",nil)
                tile(.mountains,"远山",background.mountains)
                tile(.custom,"自定义",background.custom)
            }
            if background.style == .custom {
                Divider()
                adjustment("调暗","sun.max",value:$background.dim,range:0...0.8,scale:100,
                           amount:"\(Int((background.dim * 100).rounded()))%")
                adjustment("模糊","drop",value:$background.blur,range:0...20,scale:1,
                           amount:"\(Int(background.blur)) px")
                HStack {
                    Button("移除图片") {
                        do { try background.remove() } catch { removalError = true }
                    }.help("仅移除应用保存的背景副本，不改动原图")
                    Spacer()
                    Button("还原调整") { background.resetAdjustments() }
                        .disabled(background.dim == WindowBackground.defaultDim && background.blur == 0)
                }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
            }
        }
        .disabled(background.loading)
        .frame(width:288).padding(19)
        .alert("无法移除背景副本",isPresented:$removalError) { Button("好") {} }
    }

    private func adjustment(_ title:String, _ icon:String, value:Binding<Double>, range:ClosedRange<Double>,
                            scale:Double, amount:String) -> some View {
        HStack(spacing:9) {
            Image(systemName:icon).frame(width:16)
            Text(title)
            Slider(value:Binding(get:{ value.wrappedValue },set:{ value.wrappedValue = ($0*scale).rounded()/scale }),
                   in:range).labelsHidden().accessibilityLabel(title).accessibilityValue(amount)
            Text(amount).monospacedDigit().font(.caption).foregroundStyle(.secondary)
                .frame(width:39,alignment:.trailing)
        }
    }

    private func tile(_ style:WindowBackground.Style, _ title:String, _ photo:WallpaperStore.Photo?) -> some View {
        let selected = style == background.style
        return Button {
            if style == .custom && photo == nil { choose() } else { background.select(style) }
        } label: {
            VStack(spacing:7) {
                ZStack {
                    if let photo {
                        Image(decorative:photo.preview,scale:1).resizable().scaledToFill()
                    } else if style == .grid {
                        Canvas { context, size in
                            var grid = Path()
                            for i in stride(from:CGFloat(4),to:size.width,by:10) {
                                grid.move(to:CGPoint(x:i,y:0)); grid.addLine(to:CGPoint(x:i,y:size.height))
                            }
                            for i in stride(from:CGFloat(5),to:size.height,by:10) {
                                grid.move(to:CGPoint(x:0,y:i)); grid.addLine(to:CGPoint(x:size.width,y:i))
                            }
                            context.stroke(grid,with:.color(.primary.opacity(0.12)),lineWidth:0.6)
                        }.background(scheme == .dark ? Color(white:0.085) : Color(white:0.975))
                    } else {
                        Color.primary.opacity(0.05)
                        Image(systemName:"plus").font(.system(size:20,weight:.light))
                    }
                }
                .frame(width:88,height:58).clipShape(RoundedRectangle(cornerRadius:10))
                .overlay(RoundedRectangle(cornerRadius:10).strokeBorder(.primary.opacity(0.13)))
                .overlay(RoundedRectangle(cornerRadius:13).inset(by:-3)
                    .stroke(.primary.opacity(selected ? 0.85 : 0),lineWidth:1.6))
                Text(title).font(.system(size:12,weight:selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.primary : .secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
