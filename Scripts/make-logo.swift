// Makes the logo: the walnut mark with "Walnut" in Nunito. Run make-icon.swift
// first, then this, from the project folder: swift Scripts/make-logo.swift
// The font itself isn't part of the app, only the shapes of these six letters.
import AppKit

let fontFile = URL(fileURLWithPath: "Resources/Logo/Nunito-ExtraBold.woff2")
guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(fontFile as CFURL) as? [CTFontDescriptor],
      let descriptor = descriptors.first else { fatalError("can't read \(fontFile.path)") }
let mark = NSImage(contentsOfFile: "App/Assets.xcassets/WalnutMark.imageset/walnut-2x.png")!

/// The name as one shape, resting on y = 0.
func name(size: CGFloat) -> CGPath {
    let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
    let text = NSAttributedString(string: "Walnut", attributes: [.font: font, .kern: -0.02 * size])
    let path = CGMutablePath()
    for run in CTLineGetGlyphRuns(CTLineCreateWithAttributedString(text)) as! [CTRun] {
        for i in 0..<CTRunGetGlyphCount(run) {
            var glyph = CGGlyph(), position = CGPoint()
            CTRunGetGlyphs(run, CFRange(location: i, length: 1), &glyph)
            CTRunGetPositions(run, CFRange(location: i, length: 1), &position)
            if let shape = CTFontCreatePathForGlyph(font, glyph, nil) {
                path.addPath(shape, transform: CGAffineTransform(translationX: position.x, y: position.y))
            }
        }
    }
    return path
}

// For the About window: letters only, which the app colours to suit the theme.
let letters = name(size: 30)
var box = letters.boundingBoxOfPath
var page = CGRect(origin: .zero, size: CGSize(width: ceil(box.width), height: ceil(box.height)))
let pdf = CGContext(URL(fileURLWithPath: "App/Assets.xcassets/Wordmark.imageset/wordmark.pdf") as CFURL, mediaBox: &page, nil)!
pdf.beginPDFPage(nil)
pdf.translateBy(x: -box.minX, y: -box.minY)
pdf.addPath(letters)
pdf.fillPath()
pdf.endPDFPage()
pdf.closePDF()

/// Draws in points and saves at twice that size.
func save(_ file: String, width: CGFloat, height: CGFloat, _ draw: (CGContext) -> Void) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * 2), pixelsHigh: Int(height * 2), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)   // 144 dpi
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.imageInterpolation = .high
    draw(NSGraphicsContext.current!.cgContext)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: file))
}

for (theme, colour) in [("light", CGColor(gray: 0.09, alpha: 1)), ("dark", CGColor(gray: 0.96, alpha: 1))] {
    // Installer: one above the other, in the bottom left corner.
    save("Resources/Logo/installer-\(theme).png", width: 180, height: 160) { c in
        mark.draw(in: NSRect(x: 41, y: 58, width: 98, height: 98))
        let text = name(size: 30), b = text.boundingBoxOfPath
        c.translateBy(x: 90 - b.midX, y: 26 - b.minY)
        c.addPath(text); c.setFillColor(colour); c.fillPath()
    }
    // README: side by side.
    save("Resources/Logo/logo-\(theme).png", width: 236, height: 72) { c in
        mark.draw(in: NSRect(x: 0, y: 0, width: 72, height: 72))
        let text = name(size: 44), b = text.boundingBoxOfPath
        c.translateBy(x: 84 - b.minX, y: 36 - b.midY)
        c.addPath(text); c.setFillColor(colour); c.fillPath()
    }
}
