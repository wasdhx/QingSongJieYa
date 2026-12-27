import Foundation
import ImageIO

/// Match the final extension, after archive detection and recursive extraction.
/// A saved configuration is reusable even while the filter is turned off.
struct OutputFilter: Codable, Equatable {
    var enabled = false
    var videos = true
    var images = true
    var other: [String] = []
    var combine = false
    // Optional so configurations saved before build 11 still decode.
    var recognizeContent: Bool?

    enum Media { case video, image, archive }
    static func media(_ file: URL) -> Media? {
        if ArchiveScan.header(file) != nil { return .archive }
        guard let handle = try? FileHandle(forReadingFrom:file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount:64 * 1024), data.count >= 8 else { return nil }
        if let image = CGImageSourceCreateWithData(data as CFData,nil), CGImageSourceGetType(image) != nil {
            return .image
        }
        let bytes = [UInt8](data.prefix(64))
        guard bytes.count >= 12 else { return nil }
        func tag(_ start: Int) -> String { String(decoding:bytes[start..<(start+4)],as:UTF8.self) }
        if tag(4) == "ftyp" {
            let brand = tag(8)
            if ["heic","heix","mif1","avif","avis","hevc","heis"].contains(brand) { return .image }
            if ["isom","iso2","iso4","iso5","iso6","avc1","mp41","mp42","qt  ","M4V ","3gp4","3gp5","dash"].contains(brand) { return .video }
        }
        if (tag(0) == "RIFF" && tag(8) == "AVI ") || bytes.starts(with:[0x1a,0x45,0xdf,0xa3]) ||
            bytes.starts(with:[0x46,0x4c,0x56,1]) || bytes.starts(with:[0,0,1,0xba]) { return .video }
        return nil
    }

    private func matches(_ item: URL, extensions: Set<String>) -> Bool {
        if other.contains(item.ext) { return true }
        if recognizeContent == true, videos || images, let kind = Self.media(item) {
            switch kind {
            case .image: return images
            case .video: return videos
            case .archive: return false
            }
        }
        return extensions.contains(item.ext)
    }

    private static let videoTypes: Set<String> = [
        "mp4","m4v","mov","mkv","webm","avi","wmv","asf","mpg","mpeg","mpe","m2v","m1v",
        "ts","mts","m2ts","mxf","vob","flv","f4v","3gp","3g2","rm","rmvb","ogv","divx","dv"
    ]
    private static let imageTypes: Set<String> = [
        "jpg","jpeg","jpe","jfif","png","apng","gif","bmp","webp","heic","heif","avif","tif","tiff",
        "ico","svg","jxl","jp2","jpf","jpx","dng","raw","arw","cr2","cr3","nef","orf","raf","rw2","srw"
    ]

    static func extensions(_ input: String) -> [String]? {
        guard input.utf8.count <= 2048 else { return nil }
        var result = [String]()
        for part in input.split(whereSeparator:{ $0.isWhitespace || ",，、;；".contains($0) }) {
            let value = (part.first == "." ? part.dropFirst() : part).lowercased()
            guard !value.isEmpty, value.count <= 32,
                  value.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
            if !result.contains(value) { result.append(value) }
        }
        return result
    }

    var valid: Bool {
        (videos || images || !other.isEmpty) && Self.extensions(other.joined(separator:",")) == other
    }

    var summary: String {
        var types = [String]()
        if videos { types.append("视频") }
        if images { types.append("图片") }
        return (types + other).joined(separator:"、")
    }

    /// Both roots are new directories under this job's private temporary
    /// directory. Move selected files into an empty tree. The input archive
    /// and anything already in the destination are out of scope.
    func select(from source: URL, into target: URL, check: () throws -> Void) throws -> (kept:Int, omitted:Int) {
        guard valid else { throw ArchiveError("请选择要保留的文件类型。") }
        var allowed = Set(other)
        if videos { allowed.formUnion(Self.videoTypes) }
        if images { allowed.formUnion(Self.imageTypes) }
        var pending = [(source,target)]
        var selections = [(file:URL, folder:URL)]()
        var omitted = 0
        while let (dir, output) = pending.popLast() {
            try check()
            for item in try visibleItems(dir) {
                try check()
                switch item.kind {
                case .typeDirectory:
                    pending.append((item,combine ? target : output.child(item.name)))
                case .typeRegular:
                    if matches(item,extensions:allowed) { selections.append((item,output)) }
                    else { omitted += 1 }
                default:
                    throw ArchiveError("筛选时发现链接或特殊文件，已停止处理。")
                }
            }
        }
        guard !selections.isEmpty else {
            throw ArchiveError("没有符合筛选条件的文件，未输出。原件已保留，可在「选项」中更改类型后重试。")
        }
        // Reserve literal names such as 01 (2).jpg before numbering duplicates.
        var reserved = Set<String>()
        if combine {
            selections.sort { $0.file.path < $1.file.path }
            reserved = Set(selections.map { nameKey($0.file.name) })
        }
        var made = Set<String>()
        for (file,folder) in selections {
            try check()
            if made.insert(folder.path).inserted { try folder.makeDir() }
            let path = folder.child(file.name)
            let destination = combine ? try OutputNames.vacant(path,file:true,reserved:reserved) : path
            try files.moveItem(at:file,to:destination)
        }
        return (selections.count,omitted)
    }
}
