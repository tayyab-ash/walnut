// Draws the walnut artwork. Run from the project folder: swift Scripts/make-icon.swift
import AppKit

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
func gradient(_ colors: [CGColor], _ stops: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: stops)!
}

/// A walnut seen from the front, in a 100 x 100 box with y pointing up.
func drawWalnut(_ c: CGContext) {
    let shell = CGMutablePath()
    shell.move(to: CGPoint(x: 50, y: 97))
    shell.addCurve(to: CGPoint(x: 91, y: 47), control1: CGPoint(x: 62, y: 93), control2: CGPoint(x: 91, y: 78))
    shell.addCurve(to: CGPoint(x: 50, y: 4), control1: CGPoint(x: 91, y: 20), control2: CGPoint(x: 72, y: 4))
    shell.addCurve(to: CGPoint(x: 9, y: 47), control1: CGPoint(x: 28, y: 4), control2: CGPoint(x: 9, y: 20))
    shell.addCurve(to: CGPoint(x: 50, y: 97), control1: CGPoint(x: 9, y: 78), control2: CGPoint(x: 38, y: 93))
    shell.closeSubpath()

    c.saveGState()
    c.addPath(shell); c.clip()
    c.drawRadialGradient(gradient([color(0xE0B07A), color(0xB97F4C), color(0x7E4E2B)], [0, 0.55, 1]),
                         startCenter: CGPoint(x: 36, y: 68), startRadius: 2, endCenter: CGPoint(x: 50, y: 50), endRadius: 58, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    // Wrinkles on the right half; mirrored for the left with small changes.
    let wrinkles: [[CGFloat]] = [
        [60, 84, 70, 82, 68, 74, 78, 70], [61, 72, 66, 64, 74, 66, 75, 57], [84, 60, 77, 52, 86, 47, 82, 38],
        [60, 58, 70, 55, 62, 46, 72, 44], [61, 38, 68, 40, 67, 31, 77, 32], [60, 24, 66, 26, 68, 17, 74, 20],
        [62, 14, 65, 15, 66, 11, 69, 12],
    ]
    c.setLineCap(.round)
    for mirrored in [false, true] {
        for (i, w) in wrinkles.enumerated() {
            func p(_ k: Int) -> CGPoint {
                let y = w[k + 1] + (mirrored ? (i % 2 == 0 ? -4 : 3) : 0)
                return CGPoint(x: mirrored ? 100 - w[k] : w[k], y: y)
            }
            for (offset, paint, width) in [(CGFloat(-1.1), color(0xF0CB9C, 0.55), CGFloat(2.2)), (0, color(0x5E3719, 0.9), 2.7)] {
                c.move(to: CGPoint(x: p(0).x, y: p(0).y + offset))
                c.addCurve(to: CGPoint(x: p(6).x, y: p(6).y + offset), control1: CGPoint(x: p(2).x, y: p(2).y + offset), control2: CGPoint(x: p(4).x, y: p(4).y + offset))
                c.setStrokeColor(paint); c.setLineWidth(width); c.strokePath()
            }
        }
    }
    // The seam: a raised ridge with a dark line down the middle.
    for (paint, width) in [(color(0x6B4022), CGFloat(13)), (color(0xC98F5B), 10), (color(0xE3B582), 5.5), (color(0x5E3719), 1.9)] {
        c.move(to: CGPoint(x: 50, y: 98))
        c.addCurve(to: CGPoint(x: 50, y: 2), control1: CGPoint(x: 52.5, y: 66), control2: CGPoint(x: 47.5, y: 34))
        c.setStrokeColor(paint); c.setLineWidth(width); c.strokePath()
    }
    c.restoreGState()
    c.addPath(shell); c.setStrokeColor(color(0x5E3719)); c.setLineWidth(2.4); c.strokePath()
}

func render(_ pixels: Int, to path: String, _ draw: (CGContext, CGFloat) -> Void) {
    let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    draw(c, CGFloat(pixels))
    try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

func drawIcon(_ c: CGContext, _ size: CGFloat) {
    c.scaleBy(x: size / 1024, y: size / 1024)
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10 * size / 1024), blur: 24 * size / 1024, color: color(0x000000, 0.3))
    c.addPath(tile); c.setFillColor(color(0xF3E6D3)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(tile); c.clip()
    c.drawLinearGradient(gradient([color(0xFBF3E6), color(0xE2C9A8)], [0, 1]), start: CGPoint(x: 0, y: 924), end: CGPoint(x: 0, y: 100), options: [])
    c.restoreGState()
    c.setFillColor(color(0x6B4022, 0.22))
    c.fillEllipse(in: CGRect(x: 292, y: 196, width: 440, height: 56))
    c.translateBy(x: 232, y: 222); c.scaleBy(x: 5.6, y: 5.6)
    drawWalnut(c)
}

let assets = "App/Assets.xcassets"
for pixels in [16, 32, 64, 128, 256, 512, 1024] {
    render(pixels, to: "\(assets)/AppIcon.appiconset/icon-\(pixels).png", drawIcon)
}
for scale in [1, 2] {
    render(128 * scale, to: "\(assets)/WalnutMark.imageset/walnut-\(scale)x.png") { c, size in
        c.scaleBy(x: size / 100, y: size / 100)
        drawWalnut(c)
    }
}
