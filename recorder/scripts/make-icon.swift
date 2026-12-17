// Draws the MeetRecorder app icon (no assets, no Xcode): `swiftc -O scripts/make-icon.swift -o /tmp/make-icon && /tmp/make-icon <out.iconset>`
// then `iconutil -c icns <out.iconset> -o Resources/AppIcon.icns`.
import AppKit

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 255) / 255, CGFloat((hex >> 8) & 255) / 255,
                                            CGFloat(hex & 255) / 255, alpha])!
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}

/// macOS-style continuous-corner squircle (superellipse, n = 5).
func squircle(_ rect: CGRect) -> CGPath {
    let path = CGMutablePath()
    let n = 5.0, steps = 720
    for i in 0...steps {
        let t = Double(i) / Double(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = rect.midX + rect.width / 2 * CGFloat(copysign(pow(abs(c), 2 / n), c))
        let y = rect.midY + rect.height / 2 * CGFloat(copysign(pow(abs(s), 2 / n), s))
        i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
    }
    path.closeSubpath()
    return path
}

func draw(_ ctx: CGContext) {   // 1024 × 1024 canvas, y up
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = squircle(body)

    // Drop shadow under the body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 34, color: color(0x000000, 0.45))
    ctx.addPath(shape); ctx.setFillColor(color(0x0B1030)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()

    // Base: violet (top-left) into deep navy (bottom-right).
    ctx.drawLinearGradient(gradient([(0, color(0x5B3FE0)), (0.45, color(0x2A2486)), (1, color(0x0A0E2C))]),
                           start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])
    // Teal glow behind the waveform.
    ctx.drawRadialGradient(gradient([(0, color(0x22D3EE, 0.42)), (1, color(0x22D3EE, 0))]),
                           startCenter: CGPoint(x: 512, y: 500), startRadius: 0, endCenter: CGPoint(x: 512, y: 500),
                           endRadius: 400, options: [])
    // Glass sheen on the upper half.
    ctx.drawLinearGradient(gradient([(0, color(0xFFFFFF, 0.20)), (1, color(0xFFFFFF, 0))]),
                           start: CGPoint(x: 512, y: body.maxY), end: CGPoint(x: 512, y: 520), options: [])

    // Waveform: nine rounded bars, tallest in the middle.
    let heights: [CGFloat] = [0.20, 0.38, 0.60, 0.82, 1.0, 0.74, 0.52, 0.34, 0.18]
    let barW: CGFloat = 46, gap: CGFloat = 30, maxH: CGFloat = 430
    let total = CGFloat(heights.count) * barW + CGFloat(heights.count - 1) * gap
    let bars = CGMutablePath()
    for (i, h) in heights.enumerated() {
        let x = 512 - total / 2 + CGFloat(i) * (barW + gap)
        let rect = CGRect(x: x, y: 490 - maxH * h / 2, width: barW, height: maxH * h)
        bars.addPath(CGPath(roundedRect: rect, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
    }
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 46, color: color(0x67E8F9, 0.85))
    ctx.addPath(bars); ctx.setFillColor(color(0x67E8F9)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(bars); ctx.clip()
    ctx.drawLinearGradient(gradient([(0, color(0xF5FDFF)), (0.5, color(0x8BEAFF)), (1, color(0x7C9BFF))]),
                           start: CGPoint(x: 512, y: 490 + maxH / 2), end: CGPoint(x: 512, y: 490 - maxH / 2), options: [])
    ctx.restoreGState()

    // Record dot, top-right.
    let dot = CGPoint(x: 715, y: 735), r: CGFloat = 52
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 40, color: color(0xFF3B57, 0.9))
    ctx.setFillColor(color(0xFF3B57))
    ctx.fillEllipse(in: CGRect(x: dot.x - r, y: dot.y - r, width: 2 * r, height: 2 * r))
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: dot.x - r, y: dot.y - r, width: 2 * r, height: 2 * r)); ctx.clip()
    ctx.drawRadialGradient(gradient([(0, color(0xFF8A9B)), (1, color(0xF0203F))]),
                           startCenter: CGPoint(x: dot.x - 14, y: dot.y + 16), startRadius: 0,
                           endCenter: dot, endRadius: r * 1.2, options: [])
    ctx.restoreGState()
    ctx.setStrokeColor(color(0xFFFFFF, 0.9)); ctx.setLineWidth(7)
    ctx.strokeEllipse(in: CGRect(x: dot.x - r - 20, y: dot.y - r - 20, width: 2 * (r + 20), height: 2 * (r + 20)))

    ctx.restoreGState()

    // Hairline highlight around the edge.
    ctx.addPath(shape); ctx.setStrokeColor(color(0xFFFFFF, 0.16)); ctx.setLineWidth(3); ctx.strokePath()
}

func png(size: Int) -> Data {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    draw(ctx)
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try png(size: base).write(to: out.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(size: base * 2).write(to: out.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
