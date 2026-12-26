import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Renders from pixels and CPU samples only. No window capture or source-image metadata.
public enum PetReplayExporter {
    public enum ExportError: Error { case invalidInput, renderingFailed }

    private static let width = 600
    private static let height = 240
    private static let fps = 10

    public static func data(format: UTType, frames: [CGImage], livePoints: [HistoryPoint]) throws -> Data {
        try autoreleasepool {
            guard !frames.isEmpty, format == .gif || format == .png else { throw ExportError.invalidInput }
            let count = format == .gif ? 6 * fps : 1
            let result = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                result, format.identifier as CFString, count, nil
            ), let context = CGContext(data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw ExportError.renderingFailed }

            var properties: CFDictionary?
            if format == .gif {
                CGImageDestinationSetProperties(destination, [
                    kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
                ] as CFDictionary)
                properties = [kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: 1.0 / Double(fps)
                ]] as CFDictionary
            }

            let curve = cpuCurve(livePoints)
            let trace = CGMutablePath()
            for (index, value) in curve.values.enumerated() {
                let point = position(index, value)
                if index == 0 { trace.move(to: point) } else { trace.addLine(to: point) }
            }
            var phase = 0.0
            for index in 0..<count {
                try autoreleasepool {
                    let sample = count == 1 ? 60 : index * 60 / (count - 1)
                    let cpu = curve.values[sample]
                    draw(context, frame: frames[Int(phase) % frames.count], cpu: cpu,
                         trace: trace, marker: position(sample, cpu), duration: curve.duration)
                    guard let image = context.makeImage() else { throw ExportError.renderingFailed }
                    CGImageDestinationAddImage(destination, image, properties)
                    phase += 1.0 / (Double(fps) * CatSpeedPolicy.frameInterval(cpuPercent: cpu))
                }
            }
            guard CGImageDestinationFinalize(destination) else { throw ExportError.renderingFailed }
            return result as Data
        }
    }

    /// Interpolate by timestamp, not sample count: sampling cadence changes with demand.
    static func cpuCurve(_ points: [HistoryPoint]) -> (values: [Double], duration: Int?) {
        let end = points.last?.timestamp ?? .now
        let cutoff = end.addingTimeInterval(-60)
        let samples = points.filter {
            $0.availability.cpu && $0.cpuPercent.isFinite && $0.timestamp >= cutoff && $0.timestamp <= end
        }.sorted { $0.timestamp < $1.timestamp }
        guard samples.count >= 3, let start = samples.first?.timestamp, let last = samples.last?.timestamp,
              last > start else {
            let values = (0...60).map { index -> Double in
                let t = Double(index) * .pi / 30
                return 38 + 18 * sin(2 * t) + 10 * sin(5 * t) + 5 * cos(9 * t)
            }
            return (values, nil)
        }
        // Do not fill missing start-up history or an unavailable tail with invented activity.
        let duration = last.timeIntervalSince(start)
        var cursor = 0
        let values = (0...60).map { index -> Double in
            let time = start.addingTimeInterval(duration * Double(index) / 60)
            while cursor + 1 < samples.count && samples[cursor + 1].timestamp <= time { cursor += 1 }
            let a = samples[cursor], b = samples[min(cursor + 1, samples.count - 1)]
            let span = b.timestamp.timeIntervalSince(a.timestamp)
            let fraction = span > 0 ? max(0, time.timeIntervalSince(a.timestamp) / span) : 0
            let low = min(100, max(0, a.cpuPercent)), high = min(100, max(0, b.cpuPercent))
            return low + (high - low) * fraction
        }
        return (values, max(1, Int(duration.rounded())))
    }

    private static func position(_ second: Int, _ cpu: Double) -> CGPoint {
        CGPoint(x: Double(30 + 9 * second), y: 27 + cpu)
    }

    private static func draw(_ ctx: CGContext, frame: CGImage, cpu: Double,
                             trace: CGPath, marker: CGPoint, duration: Int?) {
        let ink = CGColor(red: 0.10, green: 0.16, blue: 0.21, alpha: 1)
        let muted = CGColor(red: 0.29, green: 0.36, blue: 0.41, alpha: 1)
        let accent = CGColor(red: 0.01, green: 0.43, blue: 0.46, alpha: 1)
        ctx.setFillColor(red: 0.94, green: 0.96, blue: 0.97, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setStrokeColor(red: 0.81, green: 0.85, blue: 0.87, alpha: 1)
        ctx.setLineWidth(1)
        for y in [27.5, 77.5, 127.5] {
            ctx.move(to: CGPoint(x: 30, y: y))
            ctx.addLine(to: CGPoint(x: 570, y: y))
        }
        ctx.strokePath()
        ctx.addPath(trace)
        ctx.setStrokeColor(accent)
        ctx.setLineWidth(3)
        ctx.setLineJoin(.round)
        ctx.strokePath()
        ctx.setFillColor(accent)
        ctx.fillEllipse(in: CGRect(x: marker.x - 6, y: marker.y - 6, width: 12, height: 12))

        let pill = CGRect(x: 196, y: 154, width: 208, height: 64)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 32, cornerHeight: 32, transform: nil))
        ctx.fillPath()
        let scale = min(90 / CGFloat(frame.width), 46 / CGFloat(frame.height))
        let w = CGFloat(frame.width) * scale, h = CGFloat(frame.height) * scale
        ctx.interpolationQuality = .high
        ctx.draw(frame, in: CGRect(x: 261 - w / 2, y: pill.midY - h / 2, width: w, height: h))

        func label(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat, color: CGColor, digits: Bool = false) {
            let font = digits ? CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
                              : CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color] as CFDictionary
            let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes))
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: x - CTLineGetTypographicBounds(line, nil, nil, nil) / 2, y: y)
            CTLineDraw(line, ctx)
        }
        label("PurrCore", x: 76, y: 179, size: 21, color: ink)
        label("\(Int(cpu.rounded()))%", x: 348, y: 177, size: 27, color: ink, digits: true)
        label(duration.map { "CPU · \($0) s" } ?? "CPU · 60 s · DEMO", x: 494, y: 180, size: 17, color: muted)
    }
}
