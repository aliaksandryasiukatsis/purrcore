import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PurrCoreCore

final class V010PetTests: XCTestCase {
    private func sprite(width: Int = 80) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: width / 2,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1)
        context.fillEllipse(in: CGRect(x: 0, y: 0, width: width, height: width / 2))
        return try XCTUnwrap(context.makeImage())
    }

    func testInstanceHitTestingUsesInsetTopLeftCoordinatesAndRowStride() {
        let map = PetInstanceMap(labels: Data([2, 0, 7, 7, 7, 9, 2, 2]), width: 3, height: 2,
            bytesPerRow: 4, instances: [2, 7], sourceRect: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))
        XCTAssertEqual(map.instance(at: CGPoint(x: 0.2, y: 0.2)), 2)
        XCTAssertEqual(map.instance(at: CGPoint(x: 0.8, y: 0.2)), 7)
        XCTAssertEqual(map.instance(at: CGPoint(x: 0.2, y: 0.8)), 7)
        XCTAssertNil(map.instance(at: CGPoint(x: 0.5, y: 0.2))) // background
        XCTAssertNil(map.instance(at: CGPoint(x: 0.5, y: 0.8))) // unknown label
        XCTAssertNil(map.instance(at: CGPoint(x: 0.99, y: 0.2)))
        XCTAssertNil(map.instance(at: CGPoint(x: CGFloat.nan, y: 0.2)))
        let merged = PetInstanceMap(labels: Data([1]), width: 1, height: 1, bytesPerRow: 1,
            instances: [1], sourceRect: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertNil(merged.instance(at: CGPoint(x: 0.5, y: 0.5)))
    }

    private func sample(_ seconds: Int, cpu: Double) -> HistoryPoint {
        HistoryPoint(timestamp: Date(timeIntervalSince1970: Double(seconds)), cpuPercent: cpu,
            memoryUsedBytes: 123456789, networkDownloadBytesPerSecond: 0, networkUploadBytesPerSecond: 0,
            diskReadBytesPerSecond: 0, diskWriteBytesPerSecond: 0)
    }

    func testCurveUsesLastMinuteAndFallsBackOnlyWithSparseData() {
        let points = [sample(-1, cpu: 88), sample(0, cpu: -1), sample(20, cpu: 80), sample(60, cpu: 120)]
        let curve = PetReplayExporter.cpuCurve(points)
        XCTAssertEqual(curve.duration, 60)
        XCTAssertEqual(curve.values.count, 61)
        XCTAssertEqual(curve.values[0], 0)
        XCTAssertEqual(curve.values[10], 40)
        XCTAssertEqual(curve.values[40], 90)
        XCTAssertEqual(curve.values[60], 100)
        XCTAssertNil(PetReplayExporter.cpuCurve([]).duration)
        XCTAssertNil(PetReplayExporter.cpuCurve([points[0], points[2], points[3], sample(60, cpu: .nan)]).duration)
        let short = PetReplayExporter.cpuCurve([
            sample(58, cpu: 90), sample(59, cpu: 10), sample(60, cpu: 40), sample(65, cpu: .nan)
        ])
        XCTAssertEqual(short.duration, 2)
        XCTAssertEqual(short.values[30], 10)
        XCTAssertEqual(short.values.last, 40)
    }

    func testReplayFormatsTimingAndPrivacy() throws {
        for format: UTType in [.gif, .png] {
            let input = format == .gif ? [] : [sample(0, cpu: 50), sample(5, cpu: 95)]
            let data = try PetReplayExporter.data(format: format, frames: [sprite(), sprite(width: 60)], livePoints: input)
            XCTAssertFalse(data.isEmpty)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, format.identifier)
            let count = CGImageSourceGetCount(source)
            XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, count - 1, nil))
            if format == .gif {
                XCTAssertGreaterThan(count, 10)
                let global = try XCTUnwrap(CGImageSourceCopyProperties(source, nil) as? [String: Any])
                let gif = try XCTUnwrap(global[kCGImagePropertyGIFDictionary as String] as? [String: Any])
                XCTAssertEqual(gif[kCGImagePropertyGIFLoopCount as String] as? Int, 0)
                var duration = 0.0
                for index in 0..<count {
                    let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any])
                    let frame = try XCTUnwrap(info[kCGImagePropertyGIFDictionary as String] as? [String: Any])
                    duration += try XCTUnwrap(frame[kCGImagePropertyGIFDelayTime as String] as? Double)
                }
                XCTAssertEqual(duration, 6, accuracy: 0.001)
            } else {
                XCTAssertEqual(count, 1)
            }
            for secret in ["/Users/", NSHomeDirectory(), ProcessInfo.processInfo.hostName,
                           ProcessInfo.processInfo.processName, "123456789"] where !secret.isEmpty {
                XCTAssertNil(data.range(of: Data(secret.utf8)))
            }
        }
        XCTAssertThrowsError(try PetReplayExporter.data(format: .jpeg, frames: [sprite()], livePoints: []))
        XCTAssertThrowsError(try PetReplayExporter.data(format: .gif, frames: [], livePoints: []))
    }

    func testAppliedFramesMatchCompactReload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PetAnimationStore(applicationSupportDirectory: directory)
        let preview = try PetSpriteProcessor.process(sourceFrames: [sprite(width: 1200)], isAnimated: false,
            options: PetImportOptions(gridPreset: .singlePhotoAnimated, backgroundMode: .none))
        let applied = try store.saveProcessedAnimation(preview)
        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(applied.map(\.width), loaded.map(\.width))
        XCTAssertEqual(applied.map(\.height), loaded.map(\.height))
        XCTAssertLessThan(applied[0].width, preview.frames[0].width)

        // Saving an invalid transparent strip must fail before replacing the working pet on disk.
        let transparentContext = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 64 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let blankStrip = try XCTUnwrap(transparentContext.makeImage())
        let broken = PetProcessedSprite(
            instanceMap: nil,
            detectedInstanceCount: 0,
            frames: [blankStrip],
            allExtractedFrames: [blankStrip],
            activeFrameIndices: [0],
            stripImage: blankStrip,
            columns: 1,
            rows: 1,
            sourceWasAnimated: false,
            removedBackground: false,
            detectedSinglePhoto: true,
            backgroundGuardTriggered: false,
            removedOverlayImage: nil,
            suggestsReordering: false,
            orderImprovementPercent: 0
        )
        XCTAssertThrowsError(try store.saveProcessedAnimation(broken))
        let preserved = try XCTUnwrap(store.load())
        XCTAssertEqual(preserved.count, applied.count)
        XCTAssertEqual(preserved.map(\.width), applied.map(\.width))
    }
}
