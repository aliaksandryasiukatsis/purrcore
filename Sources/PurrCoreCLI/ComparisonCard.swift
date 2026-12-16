import AppKit

/// Only aggregate times and public system specs reach the share card.
struct ComparisonCard {
    let a: Double
    let b: Double
    let pairs: Int
    let system: String
    let warning: String?

    @MainActor
    func png() throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 630,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .calibratedRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CocoaError(.fileWriteUnknown) }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context

        let white = NSColor(white: 0.99, alpha: 1)
        let soft = NSColor(srgbRed: 0.75, green: 0.79, blue: 0.85, alpha: 1)
        let mint = NSColor(srgbRed: 0.48, green: 0.92, blue: 0.75, alpha: 1)
        let lilac = NSColor(srgbRed: 0.74, green: 0.68, blue: 1, alpha: 1)
        NSColor(srgbRed: 0.065, green: 0.090, blue: 0.14, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 1200, height: 630).fill()
        func label(_ text: String, _ x: CGFloat, _ top: CGFloat, _ size: CGFloat,
                   _ color: NSColor, _ weight: NSFont.Weight = .medium, right: Bool = false) {
            let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            let value = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            let bounds = value.size()
            value.draw(at: NSPoint(x: right ? x - bounds.width : x, y: 630 - top - bounds.height))
        }
        let locale = Locale(identifier: "en_US_POSIX")
        label("PurrCore   /   Mac Under Load", 64, 46, 26, mint, .semibold)
        label(system, 1136, 46, 26, soft, right: true)
        let delta = (b / a - 1) * 100
        label("Median elapsed time", 64, 115, 58, white, .bold)
        let percent = abs(delta) < 0.05 ? "<0.1% apart" : String(format: "%+.1f%%", locale: locale, delta)
        label(percent, 1136, 121, percent.count > 10 ? 32 : 50, white, .bold, right: true)
        for (index, time) in [a, b].enumerated() {
            let top = CGFloat(241 + index * 108)
            let color = index == 0 ? mint : lilac
            label(index == 0 ? "A" : "B", 64, top, 38, color, .bold)
            let track = NSRect(x: 134, y: 630 - top - 40, width: 735, height: 32)
            NSColor(white: 1, alpha: 0.10).setFill()
            NSBezierPath(roundedRect: track, xRadius: 8, yRadius: 8).fill()
            var bar = track
            bar.size.width *= time / max(a, b)
            color.setFill()
            NSBezierPath(roundedRect: bar, xRadius: 8, yRadius: 8).fill()
            let digits = time >= 10000 ? "%.3g s" : "%.3f s"
            label(String(format: digits, locale: locale, time), 1136, top, 36, white, .semibold, right: true)
        }
        let note = pairs < 5 ? "Smoke test only" : "\(pairs) pairs"
        label(note + "  ·  " + (warning ?? "Alternating AB / BA"),
              64, 473, 30, warning == nil ? white : mint, .semibold)
        label("A: baseline    B: comparison    /    Positive means B took longer", 64, 540, 26, soft)
        context.flushGraphics()
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        return data
    }
}
