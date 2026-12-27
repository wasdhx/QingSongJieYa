// swift scripts/icon.swift <output-directory>
// All dimensions are in a 1024-point canvas, with the origin at the top left.
import AppKit
import ImageIO

let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ v: Int, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgb, components: [
        CGFloat(v >> 16 & 255) / 255, CGFloat(v >> 8 & 255) / 255, CGFloat(v & 255) / 255, a
    ])!
}
func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
func roundRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
}
extension CGMutablePath {
    func move(_ x: CGFloat, _ y: CGFloat) { move(to: point(x, y)) }
    func line(_ x: CGFloat, _ y: CGFloat) { addLine(to: point(x, y)) }
    func curve(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        addCurve(to: point(x, y), control1: point(x1, y1), control2: point(x2, y2))
    }
}
func canvas(_ size: Int) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
              space: rgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func drawIcon() -> CGImage {
    let c = canvas(1024)
    c.translateBy(x: 0, y: 1024)
    c.scaleBy(x: 1, y: -1)
    c.setLineJoin(.round)
    c.setLineCap(.round)

    func fill(_ path: CGPath, _ col: CGColor) {
        c.addPath(path)
        c.setFillColor(col)
        c.fillPath(using: .evenOdd)
    }
    func outline(_ path: CGPath, _ col: CGColor, _ w: CGFloat) {
        c.addPath(path)
        c.setStrokeColor(col)
        c.setLineWidth(w)
        c.strokePath()
    }
    func shadow(_ path: CGPath, _ y: CGFloat, _ blur: CGFloat, _ col: CGColor) {
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -y), blur: blur, color: col)
        fill(path, col)
        c.restoreGState()
    }
    func ramp(_ path: CGPath, _ start: CGPoint, _ end: CGPoint, _ colors: [CGColor], _ stops: [CGFloat]? = nil) {
        c.saveGState()
        c.addPath(path)
        c.clip(using: .evenOdd)
        let g = CGGradient(colorsSpace: rgb, colors: colors as CFArray, locations: stops)!
        c.drawLinearGradient(g, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        c.restoreGState()
    }
    func wash(_ path: CGPath, _ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ tint: Int, _ alpha: CGFloat) {
        c.saveGState()
        c.addPath(path)
        c.clip(using: .evenOdd)
        let gradient = CGGradient(colorsSpace: rgb, colors: [color(tint, alpha), color(tint, 0)] as CFArray, locations: nil)!
        c.drawRadialGradient(gradient, startCenter: point(x, y), startRadius: 0,
                             endCenter: point(x, y), endRadius: radius, options: [])
        c.restoreGState()
    }

    // Continuous corners and a softly chamfered enamel edge.
    func tile(_ inset: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let span = 824 - inset * 2
        for i in 0..<4 {
            var transform = CGAffineTransform(translationX: 512, y: 512)
            transform = transform.rotated(by: CGFloat(i) * .pi / 2)
            transform = transform.scaledBy(x: span / 824, y: span / 824)
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { point(x - 412, y - 412).applying(transform) }
            if i == 0 { path.move(to: p(239, 0)) }
            path.addLine(to: p(585, 0))
            path.addCurve(to: p(767, 57), control1: p(687, 0), control2: p(730, 20))
            path.addCurve(to: p(824, 239), control1: p(804, 94), control2: p(824, 137))
        }
        path.closeSubpath()
        return path
    }
    let base = tile(0)
    shadow(base, 14, 19, color(0x122654, 0.33))
    ramp(base, point(512, 100), point(512, 924),
         [color(0xffffff), color(0xd7eafb), color(0x9db5cf)], [0, 0.88, 1])
    let enamel = tile(6)
    ramp(enamel, point(298, 104), point(653, 918),
         [color(0xffffff), color(0xf1f9ff), color(0xd4e6ff)], [0, 0.46, 1])
    wash(enamel, 555, 830, 420, 0x93bbef, 0.32)
    outline(enamel, color(0xffffff, 0.7), 2.6)
    outline(base, color(0x7497be, 0.17), 1.8)

    // Folder back, tab and a stack of paper just visible above the face.
    let back = CGMutablePath()
    back.move(201, 683)
    back.line(201, 304)
    back.curve(201, 255, 224, 231, 276, 231)
    back.line(380, 231)
    back.curve(404, 231, 417, 236, 436, 251)
    back.line(471, 280)
    back.curve(485, 291, 503, 296, 526, 296)
    back.line(748, 296)
    back.curve(800, 296, 823, 321, 823, 371)
    back.line(823, 683)
    back.closeSubpath()
    shadow(back, 15, 22, color(0x194c95, 0.47))
    ramp(back, point(400, 231), point(400, 437),
         [color(0x7be1ff), color(0x36adfc), color(0x166bdc), color(0x1249b0)], [0, 0.32, 0.8, 1])
    wash(back, 716, 293, 245, 0x8befff, 0.38)
    outline(back, color(0x18559f, 0.32), 2)
    c.saveGState()
    c.addPath(back)
    c.clip()
    c.translateBy(x: 0, y: 3)
    outline(back, color(0xffffff, 0.59), 5)
    c.restoreGState()
    for i in 0..<2 {
        let y = CGFloat(333 + 25 * i)
        let page = roundRect(229, y, 566, 272, 33)
        shadow(page, 0, 12, color(0x154590, 0.55))
        ramp(page, point(400, y), point(400, y + 60),
             [color(0xffffff), color(0xe7f5ff), color(0x97b7e1)])
        outline(page, color(0xffffff, 0.87), 2)
    }

    let front = CGMutablePath()
    front.move(239, 392)
    front.line(785, 392)
    front.curve(837, 392, 858, 414, 854, 466)
    front.line(831, 719)
    front.curve(827, 766, 802, 791, 754, 791)
    front.line(270, 791)
    front.curve(222, 791, 197, 766, 193, 719)
    front.line(170, 466)
    front.curve(166, 414, 187, 392, 239, 392)
    front.closeSubpath()
    shadow(front, 22, 36, color(0x164b9f, 0.62))
    shadow(front, 5, 9, color(0x104884, 0.56))
    ramp(front, point(512, 390), point(512, 792),
         [color(0x8cdcff), color(0x47b7ff), color(0x198cfb), color(0x116aee), color(0x1655d3)],
         [0, 0.055, 0.51, 0.91, 1])
    wash(front, 298, 420, 362, 0x7fedff, 0.39)
    wash(front, 841, 703, 430, 0x144dd7, 0.35)
    outline(front, color(0x125aad, 0.27), 2.5)
    c.saveGState()
    c.addPath(front)
    c.clip()
    c.saveGState()
    c.translateBy(x: 0, y: 3.5)
    outline(front, color(0xffffff, 0.44), 5)
    c.restoreGState()
    c.saveGState()
    c.translateBy(x: 0, y: -5)
    outline(front, color(0x0039a7, 0.35), 7)
    c.restoreGState()

    // The darker fabric tape is inset into the folder.
    let tape = roundRect(452, 380, 120, 428, 6)
    ramp(tape, point(452, 0), point(572, 0),
         [color(0x043c97), color(0x1b64bc), color(0x092962), color(0x1557b2), color(0x023586)],
         [0, 0.12, 0.5, 0.88, 1])
    for x: CGFloat in [449, 575] {
        outline(roundRect(x, 390, 1, 410, 0), color(0xb9ecff, 0.36), 2)
    }
    for x: CGFloat in [463, 561] {
        for y in stride(from: 400, to: 790, by: 18) {
            fill(roundRect(x - 1.5, CGFloat(y), 3, 9, 1.5), color(0x89c6ff, 0.65))
        }
    }
    let silver = [color(0x9eaec3), color(0xf6fbff), color(0xd3deea), color(0xffffff), color(0x90a0b8)]
    for i in 0..<26 {
        let left = i % 2 == 0
        let y = CGFloat(397 + i * 15)
        let x: CGFloat = left ? 474 : 505
        let tooth = roundRect(x, y, 45, 13.5, 4.5)
        fill(roundRect(x, y + 2.5, 45, 13.5, 4.5), color(0x516483))
        ramp(tooth, point(x, y), point(x + 46, y), silver)
        ramp(tooth, point(x, y), point(x, y + 14), [color(0xffffff, 0.65), color(0x173059, 0.26)])
    }
    c.restoreGState()

    // Polished slider and gold pull.
    let slider = CGMutablePath()
    slider.move(470, 377)
    slider.line(554, 377)
    slider.curve(582, 377, 594, 393, 586, 420)
    slider.line(567, 475)
    slider.curve(563, 490, 552, 496, 539, 496)
    slider.line(485, 496)
    slider.curve(472, 496, 461, 490, 457, 475)
    slider.line(438, 420)
    slider.curve(430, 393, 442, 377, 470, 377)
    slider.closeSubpath()
    shadow(slider, 9, 15, color(0x032459, 0.83))
    ramp(slider, point(435, 385), point(589, 412), silver)
    ramp(slider, point(512, 377), point(512, 496),
         [color(0xffffff, 0.94), color(0xe1f1ff, 0.2), color(0x233c69, 0.35)], [0, 0.5, 1])
    outline(slider, color(0x758eaa), 3)
    let hinge = roundRect(475, 394, 74, 75, 20)
    shadow(hinge, 4, 7, color(0x273952, 0.7))
    ramp(hinge, point(475, 394), point(549, 394), silver)
    outline(hinge, color(0x7888a2), 2)
    fill(roundRect(487, 416, 50, 32, 10), color(0x525d70))

    let pull = CGMutablePath()
    pull.move(498, 429)
    pull.line(526, 429)
    pull.curve(541, 429, 548, 437, 551, 456)
    pull.line(571, 568)
    pull.curve(576, 597, 566, 610, 535, 610)
    pull.line(489, 610)
    pull.curve(458, 610, 448, 597, 453, 568)
    pull.line(473, 456)
    pull.curve(476, 437, 483, 429, 498, 429)
    pull.closeSubpath()
    pull.addPath(roundRect(482, 531, 60, 51, 13))
    shadow(pull, 14, 15, color(0x072356, 0.83))
    c.saveGState()
    c.translateBy(x: 0, y: 6)
    fill(pull, color(0xad5d0d))
    c.restoreGState()
    ramp(pull, point(453, 530), point(571, 530),
         [color(0xfcb12a), color(0xffea8a), color(0xffcb37), color(0xffb81a), color(0xffe789), color(0xff9a0c)])
    ramp(pull, point(512, 429), point(512, 610),
         [color(0x9e5800, 0.6), color(0xffffff, 0.12), color(0xffc236, 0), color(0xf08500, 0.66)],
         [0, 0.18, 0.62, 1])
    outline(pull, color(0xffde6b), 3)
    let cap = roundRect(484, 408, 56, 38, 10)
    shadow(cap, 4, 5, color(0x683708, 0.66))
    ramp(cap, point(484, 410), point(540, 410), silver)
    ramp(cap, point(512, 408), point(512, 445), [color(0xffffff, 0.68), color(0x1c3866, 0.36)])
    outline(cap, color(0x75869f, 0.65), 2)
    return c.makeImage()!
}

func write(_ image: CGImage, to url: URL, size: Int) throws {
    let ctx = canvas(size)
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
}

guard CommandLine.arguments.count == 2 else {
    print("Usage: swift scripts/icon.swift <output-directory>")
    exit(2)
}
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
func generateIcons(in folder: URL) throws {
    let set = folder.appendingPathComponent(UUID().uuidString + ".iconset")
    try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: set) }
    let image = drawIcon()
    try write(image, to: folder.appendingPathComponent("Icon.png"), size: 1024)
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
            try write(image, to: set.appendingPathComponent(name), size: size * scale)
        }
    }
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", "-o", folder.appendingPathComponent("AppIcon.icns").path, set.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}
do {
    try generateIcons(in: folder)
} catch {
    FileHandle.standardError.write(Data("Icon export failed: \(error)\n".utf8))
    exit(1)
}
