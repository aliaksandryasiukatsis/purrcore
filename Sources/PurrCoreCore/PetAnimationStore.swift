import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Imports and stores custom pet animations atomically.
/// Supports legacy 8-frame transparent PNG strips as well as arbitrary 1...72 frame sheets,
/// non-PNG formats (JPEG/WebP/HEIC/TIFF/GIF), grids (4×2, 2×4, 1×8, 3×3, custom),
/// single photos, and built-in background removal via `PetSpriteProcessor`.
public struct PetAnimationStore: Sendable {
    public static let frameCount = 8
    private static let maxPersistedFrames = 72
    private let directory: URL
    private var animationURL: URL { directory.appendingPathComponent("animation.png") }
    private var metadataURL: URL { directory.appendingPathComponent("metadata.json") }

    private struct Metadata: Codable {
        let frameCount: Int
    }

    public init(applicationSupportDirectory: URL) {
        directory = applicationSupportDirectory.appendingPathComponent("Pet", isDirectory: true)
    }

    public func load() throws -> [CGImage]? {
        guard FileManager.default.fileExists(atPath: animationURL.path) else { return nil }
        let storedCount = try readStoredFrameCount()
        let strip = try readStrip(from: animationURL, storedCount: storedCount)
        return try frames(in: strip, frameCount: storedCount ?? Self.frameCount)
    }

    /// Legacy strict 8-frame horizontal PNG strip import (preserves exact behavior for existing callers & tests).
    public func importAnimation(from url: URL) throws -> [CGImage] {
        let strip = try readStrip(from: url, storedCount: nil)
        let result = try frames(in: strip, frameCount: Self.frameCount)
        try persist(stripImage: strip, frameCount: Self.frameCount)
        return result
    }

    /// Flexible Pet Studio import supporting any grid, format, animated GIF, single photo, and background removal.
    public func importProcessedAnimation(from url: URL, options: PetImportOptions = PetImportOptions()) throws -> PetProcessedSprite {
        let processed = try PetSpriteProcessor.process(url: url, options: options)
        try persist(stripImage: processed.stripImage, frameCount: processed.frames.count)
        return processed
    }

    /// Persists an already-processed `PetProcessedSprite` preview atomically.
    public func saveProcessedAnimation(_ processed: PetProcessedSprite) throws -> [CGImage] {
        guard !processed.frames.isEmpty else { throw PetAnimationError.emptyFrames }
        let frameCount = processed.frames.count
        let encoded = try encodeStripData(stripImage: processed.stripImage, frameCount: frameCount)
        // Validate and derive the exact compact frames before overwriting any existing pet on disk.
        let compactStrip = try readStrip(from: encoded, storedCount: frameCount)
        let compact = try frames(in: compactStrip, frameCount: frameCount)
        try writePersisted(data: encoded, frameCount: frameCount)
        return compact
    }

    public func reset() throws {
        if FileManager.default.fileExists(atPath: animationURL.path) {
            try FileManager.default.removeItem(at: animationURL)
        }
        if FileManager.default.fileExists(atPath: metadataURL.path) {
            try FileManager.default.removeItem(at: metadataURL)
        }
    }

    private func persist(stripImage: CGImage, frameCount: Int) throws {
        let encoded = try encodeStripData(stripImage: stripImage, frameCount: frameCount)
        try writePersisted(data: encoded, frameCount: frameCount)
    }

    private func encodeStripData(stripImage: CGImage, frameCount: Int) throws -> Data {
        guard (1...Self.maxPersistedFrames).contains(frameCount) else { throw PetAnimationError.invalidStrip }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw PetAnimationError.invalidStrip
        }
        CGImageDestinationAddImage(destination, stripImage, nil)
        // PNG can be much larger than the original compressed artwork. Fail before
        // replacing a usable pet if the saved file would be refused on next launch.
        guard CGImageDestinationFinalize(destination), data.length <= PetPhotoStore.maximumInputBytes else {
            throw PetAnimationError.invalidStrip
        }
        return data as Data
    }

    private func writePersisted(data: Data, frameCount: Int) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try data.write(to: animationURL, options: .atomic)

        let meta = try JSONEncoder().encode(Metadata(frameCount: frameCount))
        try meta.write(to: metadataURL, options: .atomic)
    }

    private func readStoredFrameCount() throws -> Int? {
        guard FileManager.default.fileExists(atPath: metadataURL.path) else { return nil }
        let data = try Data(contentsOf: metadataURL)
        guard let meta = try? JSONDecoder().decode(Metadata.self, from: data),
              (1...Self.maxPersistedFrames).contains(meta.frameCount)
        else { throw PetAnimationError.invalidStrip }
        return meta.frameCount
    }

    private func readStrip(from url: URL, storedCount: Int?) throws -> CGImage {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= PetPhotoStore.maximumInputBytes else {
            throw PetAnimationError.invalidStrip
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try readStrip(from: data, storedCount: storedCount)
    }

    private func readStrip(from data: Data, storedCount: Int?) throws -> CGImage {
        guard data.count <= PetPhotoStore.maximumInputBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              // Only legacy imports need the eight-frame aspect and minimum size.
              // Pet Studio bounds the entire strip width, so many wide frames can be shorter than 16 px.
              width >= (storedCount ?? 128), height >= 1,
              storedCount != nil || (height >= 16 && width > height),
              width <= 16_384, height <= 4_096,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 3_072,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw PetAnimationError.invalidStrip }
        return image
    }

    private func frames(in strip: CGImage, frameCount: Int) throws -> [CGImage] {
        let safeCount = max(1, frameCount)
        let frames = try (0..<safeCount).map { index in
            let start = index * strip.width / safeCount
            let end = (index + 1) * strip.width / safeCount
            guard let frame = strip.cropping(to: CGRect(x: start, y: 0, width: end - start, height: strip.height)) else {
                throw PetAnimationError.invalidStrip
            }
            return frame
        }
        return try trimSharedTransparentMargins(frames)
    }

    // One crop for the whole cycle preserves the pet's scale and baseline.
    // Cropping each frame independently would make its size jump while running.
    private func trimSharedTransparentMargins(_ frames: [CGImage]) throws -> [CGImage] {
        var thresholdBounds = CGRect.null
        var nonZeroBounds = CGRect.null
        for frame in frames {
            guard let context = CGContext(
                data: nil, width: frame.width, height: frame.height,
                bitsPerComponent: 8, bytesPerRow: frame.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ), let data = context.data else { throw PetAnimationError.invalidStrip }
            context.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
            let pixels = data.assumingMemoryBound(to: UInt8.self)
            var left = frame.width, top = frame.height, right = -1, bottom = -1
            var softLeft = frame.width, softTop = frame.height, softRight = -1, softBottom = -1
            for y in 0..<frame.height {
                let rowOffset = y * context.bytesPerRow
                for x in 0..<frame.width {
                    let alpha = pixels[rowOffset + x * 4 + 3]
                    if alpha > 0 {
                        softLeft = min(softLeft, x); softRight = max(softRight, x)
                        softTop = min(softTop, y); softBottom = max(softBottom, y)
                        if alpha > 8 {
                            left = min(left, x); right = max(right, x)
                            top = min(top, y); bottom = max(bottom, y)
                        }
                    }
                }
            }
            guard softRight >= softLeft, softBottom >= softTop else { throw PetAnimationError.invalidStrip }
            nonZeroBounds = nonZeroBounds.union(CGRect(x: softLeft, y: softTop, width: softRight - softLeft + 1, height: softBottom - softTop + 1))
            if right >= left, bottom >= top {
                thresholdBounds = thresholdBounds.union(CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1))
            }
        }
        let bounds = thresholdBounds.isNull ? nonZeroBounds : thresholdBounds
        return try frames.map { frame in
            let frameRect = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
            let safeBounds = bounds.intersection(frameRect)
            guard !safeBounds.isNull, safeBounds.width >= 1, safeBounds.height >= 1,
                  let cropped = frame.cropping(to: safeBounds) else { throw PetAnimationError.invalidStrip }
            return cropped
        }
    }
}

public enum PetAnimationError: LocalizedError, Equatable {
    case invalidStrip
    case invalidImage
    case emptyFrames

    public var errorDescription: String? {
        switch self {
        case .invalidStrip:
            return "Выбери PNG до 20 МБ: восемь кадров в одном горизонтальном ряду, на прозрачном фоне."
        case .invalidImage:
            return "Не удалось открыть изображение до 20 МБ. Поддерживаются PNG, JPEG, WebP, HEIC, TIFF и GIF."
        case .emptyFrames:
            return "Не удалось найти питомца на кадрах. Попробуй ослабить удаление фона или выбрать другую сетку."
        }
    }
}
