import Foundation
import ImageIO
import UniformTypeIdentifiers

@main @MainActor
struct BackgroundTests {
    static func main() async throws {
        let suite = "Jieya-Background-Tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let root = URL(filePath:CommandLine.arguments[1],directoryHint:.isDirectory)
        let sample = URL(filePath:CommandLine.arguments[2])
        let store = WallpaperStore(directory:root.appendingPathComponent("Appearance"))
        func start() -> WindowBackground {
            WindowBackground(directory:store.directory,defaults:defaults,mountainURL:sample)
        }

        let model = start()
        precondition(model.style == .grid && model.custom == nil)
        model.toggle()
        precondition(model.style == .mountains && model.photo != nil)
        let original = root.appendingPathComponent("旅行 1.jpg")
        try FileManager.default.copyItem(at:sample,to:original)
        try await model.setImage(original)
        precondition(model.style == .custom && !model.loading)
        let preserved = try Data(contentsOf:original)
        let sampleData = try Data(contentsOf:sample)
        precondition(preserved == sampleData)
        try FileManager.default.moveItem(at:original,to:root.appendingPathComponent("moved.jpg"))
        model.dim = 0.45
        model.blur = 8
        let restored = start()
        precondition(restored.photo?.source == model.photo?.source && restored.style == .custom)
        precondition(restored.dim == 0.45 && restored.blur == 8)
        restored.toggle()
        let grid = start()
        precondition(grid.style == .grid && grid.custom != nil)
        grid.toggle()
        precondition(grid.style == .custom)
        print("PASS 网格、远山、选图、移动原图、重启恢复、切回上次图片和亮度模糊设置")

        let cached = try Data(contentsOf:store.file)
        let invalid = root.appendingPathComponent("invalid.jpg")
        try Data("invalid".utf8).write(to:invalid)
        do {
            try await grid.setImage(invalid)
            preconditionFailure("Expected a decoding error")
        } catch {}
        let stillCached = try Data(contentsOf:store.file)
        precondition(cached == stillCached && grid.style == .custom && !grid.loading)
        print("PASS 图片损坏时保留上次成功的背景")

        let tall = root.appendingPathComponent("portrait.png")
        let canvas = CGContext(data:nil,width:800,height:4200,bitsPerComponent:8,bytesPerRow:0,
                               space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.setFillColor(gray:1,alpha:0.75)
        canvas.fill(CGRect(x:0,y:2000,width:800,height:2000))
        let output = CGImageDestinationCreateWithURL(tall as CFURL,UTType.png.identifier as CFString,1,nil)!
        CGImageDestinationAddImage(output,canvas.makeImage()!,nil)
        precondition(CGImageDestinationFinalize(output))
        try await grid.setImage(tall)
        let input = CGImageSourceCreateWithURL(store.file as CFURL,nil)!
        let converted = CGImageSourceCreateImageAtIndex(input,0,nil)!
        precondition(converted.height == WallpaperStore.maxPixels && converted.width < converted.height)
        precondition(grid.photo?.source != model.photo?.source)
        grid.resetAdjustments()
        precondition(grid.blur == 0 && grid.dim == WindowBackground.defaultDim)
        try grid.remove()
        precondition(grid.style == .grid && start().custom == nil && !FileManager.default.fileExists(atPath:store.file.path))
        precondition(FileManager.default.fileExists(atPath:tall.path))
        print("PASS 替换、透明竖图、按比例缩小、还原调整、仅清除应用副本")
        try await grid.setImage(tall)
        try Data("bad cache".utf8).write(to:store.file)
        let recovered = start()
        precondition(recovered.style == .grid && recovered.photo == nil)
        print("PASS 缓存受损时启动回退到网格")
    }
}
