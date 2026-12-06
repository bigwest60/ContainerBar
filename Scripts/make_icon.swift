// Renders the AppIcon (rounded-rect accent background + stacked container artwork)
// into an .iconset directory.
//
// Usage: swift Scripts/make_icon.swift <iconset-dir>
import AppKit

guard CommandLine.arguments.count >= 2 else {
    FileHandle.standardError.write("usage: make_icon.swift <iconset-dir>\n".data(using: .utf8)!)
    exit(2)
}
let outputDir = CommandLine.arguments[1]

let entries: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16),
    ("icon_16x16@2x", 32),
    ("icon_32x32", 32),
    ("icon_32x32@2x", 64),
    ("icon_128x128", 128),
    ("icon_128x128@2x", 256),
    ("icon_256x256", 256),
    ("icon_256x256@2x", 512),
    ("icon_512x512", 512),
    ("icon_512x512@2x", 1024),
]

func renderIcon(size pixels: Int) -> NSImage {
    let size = NSSize(width: pixels, height: pixels)
    let image = NSImage(size: size)
    image.lockFocus()

    let rect = NSRect(origin: .zero, size: size)

    // Rounded-rect background in the accent color.
    let inset = CGFloat(pixels) * 0.06
    let radius = CGFloat(pixels) * 0.225
    let background = NSBezierPath(
        roundedRect: rect.insetBy(dx: inset, dy: inset),
        xRadius: radius,
        yRadius: radius
    )
    NSColor.controlAccentColor.setFill()
    background.fill()

    // Two offset freight containers with corrugated sides.
    let unit = CGFloat(pixels) / 100
    for (x, y) in [(CGFloat(30), CGFloat(51)), (CGFloat(19), CGFloat(27))] {
        NSColor.white.setFill()
        let panel = NSRect(x: x * unit, y: y * unit, width: 51 * unit, height: 20 * unit)
        NSBezierPath(roundedRect: panel, xRadius: 3 * unit, yRadius: 3 * unit).fill()
        NSColor.controlAccentColor.setFill()
        for offset in [10, 20, 30, 40] {
            NSRect(x: (x + CGFloat(offset)) * unit, y: (y + 4) * unit,
                   width: 3 * unit, height: 12 * unit).fill()
        }
    }

    image.unlockFocus()
    return image
}

var failures = 0
for entry in entries {
    let image = renderIcon(size: entry.pixels)
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        print("failed to encode \(entry.name)")
        failures += 1
        continue
    }
    let url = URL(fileURLWithPath: outputDir).appendingPathComponent("\(entry.name).png")
    do {
        try png.write(to: url)
    } catch {
        print("failed to write \(entry.name): \(error)")
        failures += 1
    }
}
exit(failures == 0 ? 0 : 1)
