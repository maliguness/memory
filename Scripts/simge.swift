// Uygulama simgesini çizer.
// Kullanım: swift Scripts/simge.swift onizleme <dosya.png>
//           swift Scripts/simge.swift iconset <klasör.iconset> <palet>
import AppKit

func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

func rounded(_ rect: NSRect, _ radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
}

struct Palette {
    let name: String, title: String
    let bottom, top, pins, chip, level, warning: UInt32
}

let palettes = [
    Palette(name: "grafit", title: "1 · Grafit", bottom: 0x17181A, top: 0x45474D,
            pins: 0xA9ADB5, chip: 0xFFFFFF, level: 0x34C759, warning: 0xFF9F0A),
    Palette(name: "zumrut", title: "2 · Zümrüt", bottom: 0x05352C, top: 0x14806A,
            pins: 0x9FE0CD, chip: 0xFFFFFF, level: 0x1FA98A, warning: 0xFFB020),
    Palette(name: "okyanus", title: "3 · Okyanus", bottom: 0x005C78, top: 0x1FB5C9,
            pins: 0xD5F6FA, chip: 0xFFFFFF, level: 0x0E8FA8, warning: 0xFF8A3D),
    Palette(name: "gumus", title: "4 · Gümüş", bottom: 0xC9CCD3, top: 0xF7F8FA,
            pins: 0x6B7079, chip: 0x25272B, level: 0x30D158, warning: 0xFF9F0A),
]

// Tüm ölçüler 1024'lük tuval üzerindedir.
func draw(_ palette: Palette) {
    let plate = rounded(NSRect(x: 100, y: 100, width: 824, height: 824), 186)
    NSGradient(starting: color(palette.bottom), ending: color(palette.top))!.draw(in: plate, angle: 90)
    color(palette.pins).setFill()
    for i in 0..<4 {
        let p = 352 + CGFloat(i) * 92
        for rect in [NSRect(x: p, y: 196, width: 44, height: 90), NSRect(x: p, y: 738, width: 44, height: 90),
                     NSRect(x: 196, y: p, width: 90, height: 44), NSRect(x: 738, y: p, width: 90, height: 44)] {
            rounded(rect, 20).fill()
        }
    }
    color(palette.chip).setFill()
    rounded(NSRect(x: 264, y: 264, width: 496, height: 496), 88).fill()
    for (i, level) in [palette.level, palette.level, palette.warning].enumerated() {
        color(level).setFill()
        rounded(NSRect(x: 340, y: 348 + CGFloat(i) * 116, width: 344, height: 80), 26).fill()
    }
}

func render(width: Int, height: Int, _ body: () -> Void) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    body()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func icon(_ palette: Palette, at origin: NSPoint, size: CGFloat) {
    NSGraphicsContext.saveGraphicsState()
    let transform = NSAffineTransform()
    transform.translateX(by: origin.x, yBy: origin.y)
    transform.scale(by: size / 1024)
    transform.concat()
    draw(palette)
    NSGraphicsContext.restoreGraphicsState()
}

let arguments = CommandLine.arguments
let mode = arguments.count > 2 ? arguments[1] : ""
if mode == "onizleme" {
    let data = render(width: 1600, height: 540) {
        color(0xE9E9EE).setFill()
        NSRect(x: 0, y: 0, width: 1600, height: 540).fill()
        for (i, palette) in palettes.enumerated() {
            let x = CGFloat(i) * 400
            icon(palette, at: NSPoint(x: x + 20, y: 160), size: 360)
            icon(palette, at: NSPoint(x: x + 130, y: 80), size: 64)
            icon(palette, at: NSPoint(x: x + 220, y: 96), size: 32)
            (palette.title as NSString).draw(
                at: NSPoint(x: x + 130, y: 30),
                withAttributes: [.font: NSFont.boldSystemFont(ofSize: 28), .foregroundColor: color(0x222222)])
        }
    }
    try data.write(to: URL(fileURLWithPath: arguments[2]))
} else if mode == "iconset", arguments.count > 3,
          let palette = palettes.first(where: { $0.name == arguments[3] }) {
    let folder = URL(fileURLWithPath: arguments[2])
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let pixels = size * scale
            let data = render(width: pixels, height: pixels) {
                icon(palette, at: .zero, size: CGFloat(pixels))
            }
            let suffix = scale == 2 ? "@2x" : ""
            try data.write(to: folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
        }
    }
} else {
    print("Kullanım: onizleme <png> | iconset <klasör> <grafit|zumrut|okyanus|gumus>")
    exit(2)
}
