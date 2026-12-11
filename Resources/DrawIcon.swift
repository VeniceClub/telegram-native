import AppKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let representations = [
    ("icp4", 16), ("icp5", 32), ("ic07", 128), ("ic08", 256), ("ic09", 512),
    ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512), ("ic10", 1024)
]
var iconData = Data()

func appendHeader(_ type: String, size: Int, to data: inout Data) {
    data.append(contentsOf: type.utf8)
    var length = UInt32(size).bigEndian
    withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
}

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
    NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
}

for (type, size) in representations {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSAffineTransform(transform: AffineTransform(scale: CGFloat(size) / 1024)).concat()

    let mask = NSBezierPath(roundedRect: NSRect(x: 78, y: 78, width: 868, height: 868),
                            xRadius: 199, yRadius: 199)
    NSGradient(starting: color(0.26, 0.15, 0.61), ending: color(0.62, 0.40, 0.96))!
        .draw(in: mask, angle: 64)

    let plane = NSBezierPath()
    plane.move(to: NSPoint(x: 253, y: 531))
    plane.line(to: NSPoint(x: 762, y: 733))
    plane.line(to: NSPoint(x: 657, y: 301))
    plane.line(to: NSPoint(x: 477, y: 444))
    plane.line(to: NSPoint(x: 418, y: 375))
    plane.line(to: NSPoint(x: 423, y: 477))
    plane.close()
    color(0.99, 0.97, 1.00).setFill()
    plane.fill()

    let fold = NSBezierPath()
    fold.move(to: NSPoint(x: 423, y: 477))
    fold.line(to: NSPoint(x: 683, y: 669))
    fold.line(to: NSPoint(x: 477, y: 444))
    fold.line(to: NSPoint(x: 418, y: 375))
    fold.close()
    color(0.77, 0.68, 0.96).setFill()
    fold.fill()
    NSGraphicsContext.restoreGraphicsState()

    let png = bitmap.representation(using: .png, properties: [:])!
    appendHeader(type, size: 8 + png.count, to: &iconData)
    iconData.append(png)
}

var file = Data()
appendHeader("icns", size: 8 + iconData.count, to: &file)
file.append(iconData)
try file.write(to: destination)
