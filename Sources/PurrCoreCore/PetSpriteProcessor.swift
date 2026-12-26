import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

public enum PetGridPreset: String, CaseIterable, Identifiable, Sendable {
    case auto
    case grid4x2
    case strip8x1
    case grid2x4
    case grid3x2
    case strip6x1
    case strip4x1
    case grid2x2
    case grid3x3
    case grid4x4
    case singlePhotoAnimated
    case singlePhotoStatic
    case custom

    public var id: String { rawValue }

    public var fixedDimensions: (columns: Int, rows: Int)? {
        switch self {
        case .auto, .custom: nil
        case .grid4x2: (4, 2)
        case .strip8x1: (8, 1)
        case .grid2x4: (2, 4)
        case .grid3x2: (3, 2)
        case .strip6x1: (6, 1)
        case .strip4x1: (4, 1)
        case .grid2x2: (2, 2)
        case .grid3x3: (3, 3)
        case .grid4x4: (4, 4)
        case .singlePhotoAnimated, .singlePhotoStatic: (1, 1)
        }
    }
}

public enum PetBackgroundRemovalMode: String, CaseIterable, Identifiable, Sendable {
    case auto
    case solidBorder
    case visionSubject
    case none

    public var id: String { rawValue }
}

public struct PetImportOptions: Equatable, Sendable {
    public var foregroundPoint: CGPoint?
    public var gridPreset: PetGridPreset
    public var customColumns: Int
    public var customRows: Int
    public var backgroundMode: PetBackgroundRemovalMode
    public var backgroundTolerance: Double
    public var cellInsetFraction: Double
    public var alignFrames: Bool
    public var equalizeScale: Bool
    public var autoOrderFrames: Bool
    public var excludedFrameIndices: Set<Int>
    public var flipHorizontally: Bool
    public var skipEmptyTrailingFrames: Bool
    public var trimOuterMargins: Bool

    public init(
        gridPreset: PetGridPreset = .auto,
        customColumns: Int = 4,
        customRows: Int = 2,
        backgroundMode: PetBackgroundRemovalMode = .auto,
        backgroundTolerance: Double = 0.16,
        cellInsetFraction: Double = 0.0,
        alignFrames: Bool = true,
        equalizeScale: Bool = true,
        autoOrderFrames: Bool = false,
        excludedFrameIndices: Set<Int> = [],
        flipHorizontally: Bool = false,
        skipEmptyTrailingFrames: Bool = true,
        trimOuterMargins: Bool = true
    ) {
        self.gridPreset = gridPreset
        self.customColumns = min(max(customColumns, 1), 12)
        self.customRows = min(max(customRows, 1), 6)
        self.backgroundMode = backgroundMode
        self.backgroundTolerance = min(max(backgroundTolerance, 0.03), 0.45)
        self.cellInsetFraction = min(max(cellInsetFraction, 0.0), 0.22)
        self.alignFrames = alignFrames
        self.equalizeScale = equalizeScale
        self.autoOrderFrames = autoOrderFrames
        self.excludedFrameIndices = excludedFrameIndices
        self.flipHorizontally = flipHorizontally
        self.skipEmptyTrailingFrames = skipEmptyTrailingFrames
        self.trimOuterMargins = trimOuterMargins
    }
}

/// A copy of the small label plane only, never a Vision observation, handler or CVPixelBuffer.
public struct PetInstanceMap: Sendable {
    let labels: Data
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let instances: IndexSet
    let sourceRect: CGRect

    /// The canvas and Vision's label rows both start at the top left. The single cell
    /// may have been inset before segmentation, but the canvas shows the full source.
    public func instance(at point: CGPoint) -> Int? {
        guard instances.count > 1, sourceRect.contains(point), width > 0, height > 0 else { return nil }
        let x = Int((point.x - sourceRect.minX) / sourceRect.width * CGFloat(width))
        let y = Int((point.y - sourceRect.minY) / sourceRect.height * CGFloat(height))
        guard x >= 0, x < width, y >= 0, y < height else { return nil }
        let value = Int(labels[y * bytesPerRow + x])
        return value != 0 && instances.contains(value) ? value : nil
    }
}

public struct PetProcessedSprite: @unchecked Sendable {
    public let instanceMap: PetInstanceMap?
    public let detectedInstanceCount: Int
    public let frames: [CGImage]
    public let allExtractedFrames: [CGImage]
    public let activeFrameIndices: [Int]
    public let stripImage: CGImage
    public let columns: Int
    public let rows: Int
    public let sourceWasAnimated: Bool
    public let removedBackground: Bool
    public let detectedSinglePhoto: Bool
    public let backgroundGuardTriggered: Bool
    public let removedOverlayImage: CGImage?
    public let suggestsReordering: Bool
    public let orderImprovementPercent: Int
}

public enum PetSpriteProcessor {
    public static let maxImportedFrames = 16
    public static let maxPixelDimension = 4_096
    private static let maxComposedStripWidth = 3_072
    private static let maxCellSide = 384

    public static func loadSourceImage(from url: URL) throws -> (frames: [CGImage], isAnimated: Bool) {
        try Task.checkCancellation()
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= PetPhotoStore.maximumInputBytes else {
            throw PetAnimationError.invalidImage
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= PetPhotoStore.maximumInputBytes else {
            throw PetAnimationError.invalidImage
        }
        return try loadSourceImage(from: data)
    }

    public static func loadSourceImage(from data: Data) throws -> (frames: [CGImage], isAnimated: Bool) {
        try Task.checkCancellation()
        guard data.count <= PetPhotoStore.maximumInputBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else {
            throw PetAnimationError.invalidImage
        }
        let count = CGImageSourceGetCount(source)
        guard count >= 1 else { throw PetAnimationError.invalidImage }

        if count > 1 {
            let indices = evenlySpacedIndices(total: count, limit: maxImportedFrames)
            var extracted: [CGImage] = []
            extracted.reserveCapacity(indices.count)
            for idx in indices {
                try Task.checkCancellation()
                if let image = decodeFrame(from: source, at: idx, maxPixelSize: 1_024) {
                    extracted.append(image)
                }
            }
            if extracted.count >= 2 {
                return (extracted, true)
            }
        }

        guard let single = decodeFrame(from: source, at: 0, maxPixelSize: maxPixelDimension),
              single.width >= 32, single.height >= 16
        else {
            throw PetAnimationError.invalidImage
        }
        return ([single], false)
    }

    public static func process(url: URL, options: PetImportOptions = PetImportOptions()) throws -> PetProcessedSprite {
        let loaded = try loadSourceImage(from: url)
        return try process(sourceFrames: loaded.frames, isAnimated: loaded.isAnimated, options: options)
    }

    public static func process(data: Data, options: PetImportOptions = PetImportOptions()) throws -> PetProcessedSprite {
        let loaded = try loadSourceImage(from: data)
        return try process(sourceFrames: loaded.frames, isAnimated: loaded.isAnimated, options: options)
    }

    public static func process(
        sourceFrames: [CGImage],
        isAnimated: Bool,
        options: PetImportOptions = PetImportOptions()
    ) throws -> PetProcessedSprite {
        try Task.checkCancellation()
        guard let first = sourceFrames.first else { throw PetAnimationError.invalidImage }

        let rawCells: [CGImage]
        let usedCols: Int
        let usedRows: Int
        var detectedSinglePhoto = false

        if isAnimated && sourceFrames.count >= 2 {
            rawCells = sourceFrames
            usedCols = sourceFrames.count
            usedRows = 1
        } else {
            let (cols, rows) = resolveGrid(for: first, options: options)
            try Task.checkCancellation()
            usedCols = cols
            usedRows = rows
            detectedSinglePhoto = (cols == 1 && rows == 1)
            let sheetImage: CGImage
            if cols * rows > 1 && options.trimOuterMargins {
                sheetImage = trimUniformOuterMargins(for: first, columns: cols, rows: rows) ?? first
            } else {
                sheetImage = first
            }
            try Task.checkCancellation()
            rawCells = try sliceGrid(image: sheetImage, columns: cols, rows: rows, insetFraction: options.cellInsetFraction)
        }

        var cleanedCells: [CGImage] = []
        cleanedCells.reserveCapacity(rawCells.count)
        var didRemoveBackground = false
        var backgroundGuardTriggered = false
        var removedOverlayImage: CGImage?
        var instanceMap: PetInstanceMap?
        var detectedInstanceCount = 0

        for (index, cell) in rawCells.enumerated() {
            try Task.checkCancellation()
            let sourceRect = detectedSinglePhoto ? CGRect(
                x: CGFloat(first.width - cell.width) / (2 * CGFloat(first.width)),
                y: CGFloat(first.height - cell.height) / (2 * CGFloat(first.height)),
                width: CGFloat(cell.width) / CGFloat(first.width),
                height: CGFloat(cell.height) / CGFloat(first.height)
            ) : nil
            let result = try removeBackgroundIfNeeded(from: cell, options: options, sourceRect: sourceRect)
            instanceMap = result.instanceMap
            detectedInstanceCount = result.instanceCount
            try Task.checkCancellation()
            didRemoveBackground = didRemoveBackground || result.removed
            backgroundGuardTriggered = backgroundGuardTriggered || result.guardTriggered
            if index == 0, result.removed {
                removedOverlayImage = makeRemovedOverlay(original: cell, cleaned: result.image)
            }
            let debrided: CGImage
            if !isAnimated && usedCols * usedRows > 1 && result.removed {
                debrided = removeEdgeDebris(from: result.image)
            } else {
                debrided = result.image
            }
            let oriented = options.flipHorizontally ? (flipImageHorizontally(debrided) ?? debrided) : debrided
            cleanedCells.append(oriented)
        }

        var filteredPairs: [(CGImage, CGRect)] = []
        for cell in cleanedCells {
            try Task.checkCancellation()
            let box = opaqueBounds(in: cell)
            if !box.isNull && box.width >= 2 && box.height >= 2 {
                filteredPairs.append((cell, box))
            } else if !options.skipEmptyTrailingFrames {
                throw PetAnimationError.emptyFrames
            }
        }

        if filteredPairs.isEmpty {
            throw PetAnimationError.emptyFrames
        }

        let shouldSynthesizeBounce =
            options.gridPreset == .singlePhotoAnimated ||
            (options.gridPreset == .auto && detectedSinglePhoto)

        let allNormalizedFrames: [CGImage]
        if shouldSynthesizeBounce, let single = filteredPairs.first {
            allNormalizedFrames = try synthesizeGentleBounceFrames(from: single.0, bounds: single.1)
        } else if options.alignFrames {
            allNormalizedFrames = try normalizeAlignedFrames(filteredPairs, equalizeScale: options.equalizeScale)
        } else {
            allNormalizedFrames = try normalizeSharedCropFrames(filteredPairs)
        }

        // Apply optional user exclusions from the Pet Studio filmstrip (always keeping at least 1 frame).
        var keptIndices = Array(0..<allNormalizedFrames.count).filter { !options.excludedFrameIndices.contains($0) }
        if keptIndices.isEmpty {
            keptIndices = Array(0..<allNormalizedFrames.count)
        }
        let keptFrames = keptIndices.map { allNormalizedFrames[$0] }

        // Evaluate cyclic pose smoothness and optionally reorder scrambled AI frames.
        try Task.checkCancellation()
        let orderEval = try evaluateCyclicOrder(for: keptFrames)
        let finalIndices: [Int]
        let finalFrames: [CGImage]
        if options.autoOrderFrames && keptFrames.count >= 4 {
            finalIndices = orderEval.optimalOrder.map { keptIndices[$0] }
            finalFrames = orderEval.optimalOrder.map { keptFrames[$0] }
        } else {
            finalIndices = keptIndices
            finalFrames = keptFrames
        }

        let strip = try composeHorizontalStrip(from: finalFrames)
        try Task.checkCancellation()
        return PetProcessedSprite(
            instanceMap: instanceMap,
            detectedInstanceCount: detectedInstanceCount,
            frames: finalFrames,
            allExtractedFrames: allNormalizedFrames,
            activeFrameIndices: finalIndices,
            stripImage: strip,
            columns: usedCols,
            rows: usedRows,
            sourceWasAnimated: isAnimated,
            removedBackground: didRemoveBackground,
            detectedSinglePhoto: detectedSinglePhoto,
            backgroundGuardTriggered: backgroundGuardTriggered,
            removedOverlayImage: removedOverlayImage,
            suggestsReordering: !shouldSynthesizeBounce && orderEval.suggestsReordering,
            orderImprovementPercent: orderEval.improvementPercent
        )
    }

    public static func resolveGrid(for image: CGImage, options: PetImportOptions) -> (columns: Int, rows: Int) {
        if let fixed = options.gridPreset.fixedDimensions {
            return fixed
        }
        if options.gridPreset == .custom {
            return (min(max(options.customColumns, 1), 12), min(max(options.customRows, 1), 6))
        }
        return detectGrid(for: image)
    }

    /// Auto-detects the most likely sprite sheet grid (e.g. 8x1, 4x2, 2x4, 3x2, 3x3, 4x1, 2x2)
    /// or `(1, 1)` when internal seams cut straight across a single continuous portrait/photo.
    public static func detectGrid(for image: CGImage) -> (columns: Int, rows: Int) {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return (8, 1) }

        let ratio = Double(width) / Double(height)
        if ratio >= 5.6 {
            return (8, 1)
        }

        let candidates: [(Int, Int)]
        if ratio >= 3.4 {
            candidates = [(8, 1), (6, 1), (4, 1), (4, 2)]
        } else if ratio >= 1.55 {
            candidates = [(4, 2), (3, 2), (4, 1), (2, 1)]
        } else if ratio >= 0.72 {
            candidates = [(2, 2), (3, 3), (4, 4), (4, 2), (2, 4)]
        } else {
            candidates = [(2, 4), (2, 3), (1, 4), (1, 8)]
        }

        guard let mask = foregroundMaskGrid(for: image, maxSide: 320) else {
            return candidates.first ?? (4, 2)
        }

        var bestCandidate = candidates[0]
        var bestScore = -Double.infinity
        var bestSeamFG = 1.0

        for (cols, rows) in candidates {
            if Task.isCancelled { break }
            let cellAspect = (Double(width) / Double(cols)) / max(Double(height) / Double(rows), 1)
            // Penalize absurdly thin or tall cells; pets usually live in 0.55...2.2 aspect cells.
            if cellAspect < 0.35 || cellAspect > 3.2 { continue }

            let result = scoreGridCandidate(
                mask: mask,
                columns: cols,
                rows: rows,
                cellAspect: cellAspect
            )
            if result.score > bestScore {
                bestScore = result.score
                bestSeamFG = result.avgSeamFG
                bestCandidate = (cols, rows)
            }
        }

        // If every multi-cell seam slices heavily across foreground pixels (no clear gutters),
        // treat near-square/portrait/standard photos (ratio < 2.2) as a single photo rather than slicing the pet.
        if ratio < 2.2 && bestSeamFG > 0.14 {
            return (1, 1)
        }
        return bestCandidate
    }

    // MARK: - Private Image Processing Helpers

    private static func decodeFrame(from source: CGImageSource, at index: Int, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }

    private static func evenlySpacedIndices(total: Int, limit: Int) -> [Int] {
        guard total > limit else { return Array(0..<total) }
        return (0..<limit).map { i in
            min(total - 1, Int((Double(i) * Double(total - 1) / Double(max(limit - 1, 1))).rounded()))
        }
    }

    private static func sliceGrid(
        image: CGImage,
        columns: Int,
        rows: Int,
        insetFraction: Double
    ) throws -> [CGImage] {
        guard columns >= 1, rows >= 1 else { throw PetAnimationError.invalidImage }

        // Compute adaptive valley seams within ±8% of nominal dividers so overhanging tails/paws
        // in slightly uneven AI sprite sheets aren't chopped across cell borders.
        var xBounds = (0...columns).map { $0 * image.width / columns }
        var yBounds = (0...rows).map { $0 * image.height / rows }

        if columns * rows > 1, let mask = foregroundMaskGrid(for: image, maxSide: 480) {
            let mw = mask.width
            let mh = mask.height
            let scaleX = Double(image.width) / Double(mw)
            let scaleY = Double(image.height) / Double(mh)

            if columns > 1 {
                let searchHalf = max(2, Int((Double(mw) / Double(columns) * 0.08).rounded()))
                for c in 1..<columns {
                    let nomM = c * mw / columns
                    let nomDensity = columnForegroundDensity(mask: mask, x: nomM)
                    var bestX = nomM
                    var bestDensity = nomDensity
                    let lo = max(1, nomM - searchHalf)
                    let hi = min(mw - 2, nomM + searchHalf)
                    for mx in lo...hi {
                        let d = columnForegroundDensity(mask: mask, x: mx)
                        if d + 0.005 < bestDensity || (abs(d - bestDensity) <= 0.005 && abs(mx - nomM) < abs(bestX - nomM)) {
                            bestDensity = d
                            bestX = mx
                        }
                    }
                    if bestDensity < nomDensity && bestDensity < 0.12 {
                        let candidatePx = Int((Double(bestX) * scaleX).rounded())
                        if candidatePx > xBounds[c - 1] + 8 && candidatePx < xBounds[c + 1] - 8 {
                            xBounds[c] = candidatePx
                        }
                    }
                }
            }

            if rows > 1 {
                let searchHalf = max(2, Int((Double(mh) / Double(rows) * 0.08).rounded()))
                for r in 1..<rows {
                    let nomM = r * mh / rows
                    let nomDensity = rowForegroundDensity(mask: mask, y: nomM)
                    var bestY = nomM
                    var bestDensity = nomDensity
                    let lo = max(1, nomM - searchHalf)
                    let hi = min(mh - 2, nomM + searchHalf)
                    for my in lo...hi {
                        let d = rowForegroundDensity(mask: mask, y: my)
                        if d + 0.005 < bestDensity || (abs(d - bestDensity) <= 0.005 && abs(my - nomM) < abs(bestY - nomM)) {
                            bestDensity = d
                            bestY = my
                        }
                    }
                    if bestDensity < nomDensity && bestDensity < 0.12 {
                        let candidatePx = Int((Double(bestY) * scaleY).rounded())
                        if candidatePx > yBounds[r - 1] + 8 && candidatePx < yBounds[r + 1] - 8 {
                            yBounds[r] = candidatePx
                        }
                    }
                }
            }
        }

        var result: [CGImage] = []
        result.reserveCapacity(columns * rows)
        for row in 0..<rows {
            let y0 = yBounds[row]
            let y1 = yBounds[row + 1]
            let cellH = y1 - y0
            let insetY = Int((Double(cellH) * insetFraction).rounded())
            for col in 0..<columns {
                let x0 = xBounds[col]
                let x1 = xBounds[col + 1]
                let cellW = x1 - x0
                let insetX = Int((Double(cellW) * insetFraction).rounded())

                let cropRect = CGRect(
                    x: x0 + insetX,
                    y: y0 + insetY,
                    width: max(1, cellW - insetX * 2),
                    height: max(1, cellH - insetY * 2)
                ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))

                guard !cropRect.isNull, let cell = image.cropping(to: cropRect) else {
                    throw PetAnimationError.invalidImage
                }
                result.append(cell)
            }
        }
        return result
    }

    private static func columnForegroundDensity(mask: ForegroundMask, x: Int) -> Double {
        let clampedX = min(max(x, 0), mask.width - 1)
        var count = 0
        for y in 0..<mask.height {
            count += Int(mask.data[y * mask.width + clampedX])
        }
        return Double(count) / Double(max(mask.height, 1))
    }

    private static func rowForegroundDensity(mask: ForegroundMask, y: Int) -> Double {
        let clampedY = min(max(y, 0), mask.height - 1)
        let rowBase = clampedY * mask.width
        var count = 0
        for x in 0..<mask.width {
            count += Int(mask.data[rowBase + x])
        }
        return Double(count) / Double(max(mask.width, 1))
    }

    private struct RGBPixel: Equatable {
        let r: Int
        let g: Int
        let b: Int

        func distanceSq(to other: RGBPixel) -> Int {
            let dr = r - other.r
            let dg = g - other.g
            let db = b - other.b
            return dr * dr + dg * dg + db * db
        }
    }

    private struct BackgroundRemovalResult {
        let image: CGImage
        let removed: Bool
        let guardTriggered: Bool
        var instanceMap: PetInstanceMap?
        var instanceCount = 0
    }

    private static func removeBackgroundIfNeeded(
        from image: CGImage,
        options: PetImportOptions, sourceRect: CGRect?
    ) throws -> BackgroundRemovalResult {
        switch options.backgroundMode {
        case .none:
            return BackgroundRemovalResult(image: image, removed: false, guardTriggered: false)
        case .visionSubject:
            if let masked = applyVisionForegroundMask(to: image, sourceRect: sourceRect, point: options.foregroundPoint) {
                return masked
            }
            return try applyBorderFloodFill(to: image, tolerance: options.backgroundTolerance)
        case .solidBorder:
            return try applyBorderFloodFill(to: image, tolerance: options.backgroundTolerance)
        case .auto:
            var flood = hasTransparentBorder(image)
                ? BackgroundRemovalResult(image: image, removed: false, guardTriggered: false)
                : try applyBorderFloodFill(to: image, tolerance: options.backgroundTolerance)
            try Task.checkCancellation()
            // Auto retains its original cutout for one subject. For single photos, also
            // check for multiple subjects even when border removal seemed successful.
            if sourceRect != nil || flood.guardTriggered {
                let vision = applyVisionForegroundMask(to: image, sourceRect: sourceRect,
                    point: options.foregroundPoint, fallback: flood.guardTriggered ? nil : flood)
                if let vision {
                    flood = BackgroundRemovalResult(image: vision.image, removed: vision.removed,
                        guardTriggered: flood.guardTriggered, instanceMap: vision.instanceMap,
                        instanceCount: vision.instanceCount)
                }
            }
            return flood
        }
    }

    private static func hasTransparentBorder(_ image: CGImage) -> Bool {
        guard let (buffer, width, height) = readRGBA(image) else { return false }
        let samplePositions = [
            (0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1),
            (width / 2, 0), (width / 2, height - 1), (0, height / 2), (width - 1, height / 2)
        ]
        var transparentCount = 0
        for (x, y) in samplePositions {
            let idx = (y * width + x) * 4
            if buffer[idx + 3] < 24 {
                transparentCount += 1
            }
        }
        return transparentCount >= 4
    }

    /// Removes solid OR 2-color fake-checkerboard backgrounds starting strictly from cell borders,
    /// protects white/neutral fur next to chromatic pastel backgrounds (e.g. mint green), removes enclosed
    /// chromatic background pockets trapped between tucked legs, and de-spills colored edge halos.
    private static func applyBorderFloodFill(to image: CGImage, tolerance: Double) throws -> BackgroundRemovalResult {
        try Task.checkCancellation()
        guard let (initialPixels, width, height) = readRGBA(image), width >= 2, height >= 2 else {
            return BackgroundRemovalResult(image: image, removed: false, guardTriggered: false)
        }
        var pixels = initialPixels

        let palette = dominantBorderPalette(pixels: pixels, width: width, height: height)
        guard let primaryBG = palette.first else {
            return BackgroundRemovalResult(image: image, removed: false, guardTriggered: false)
        }

        struct PaletteMetric {
            let color: RGBPixel
            let chroma: Int
            let isChromatic: Bool
            let cr: Double
            let cg: Double
            let cb: Double
            let norm: Double
        }

        let metrics: [PaletteMetric] = palette.map { bg in
            let maxCh = max(bg.r, max(bg.g, bg.b))
            let minCh = min(bg.r, min(bg.g, bg.b))
            let chroma = maxCh - minCh
            let sat = Double(chroma) / Double(max(maxCh, 1))
            let mean = Double(bg.r + bg.g + bg.b) / 3.0
            let cr = Double(bg.r) - mean
            let cg = Double(bg.g) - mean
            let cb = Double(bg.b) - mean
            let norm = sqrt(cr * cr + cg * cg + cb * cb)
            return PaletteMetric(
                color: bg,
                chroma: chroma,
                isChromatic: chroma >= 26 && sat >= 0.13 && norm > 1e-3,
                cr: cr,
                cg: cg,
                cb: cb,
                norm: norm
            )
        }
        let primaryMetric = metrics[0]

        let maxDist = tolerance * 441.67 // sqrt(255^2 * 3)
        let thresholdSq = Int((maxDist * maxDist).rounded())
        let holeThresholdSq = Int((Double(thresholdSq) * 0.48).rounded())
        let featherThresholdSq = Int(((maxDist * 1.50) * (maxDist * 1.50)).rounded())

        func matchesChromaAligned(
            r: Int, g: Int, b: Int,
            metric: PaletteMetric,
            limitSq: Int,
            exactBypassSq: Int,
            minChromaRatio: Double,
            minCosSim: Double
        ) -> Bool {
            let p = RGBPixel(r: r, g: g, b: b)
            let d2 = p.distanceSq(to: metric.color)
            guard d2 <= limitSq else { return false }
            if !metric.isChromatic || d2 <= exactBypassSq { return true }
            let pChroma = max(r, max(g, b)) - min(r, min(g, b))
            guard Double(pChroma) >= Double(metric.chroma) * minChromaRatio else { return false }
            let mean = Double(r + g + b) / 3.0
            let cr = Double(r) - mean
            let cg = Double(g) - mean
            let cb = Double(b) - mean
            let pNorm = sqrt(cr * cr + cg * cg + cb * cb)
            guard pNorm > 1e-3 else { return false }
            let cosSim = (cr * metric.cr + cg * metric.cg + cb * metric.cb) / (pNorm * metric.norm)
            return cosSim >= minCosSim
        }

        func matchesBorder(_ r: Int, _ g: Int, _ b: Int, _ a: Int) -> Bool {
            if a < 16 { return true }
            for m in metrics {
                if matchesChromaAligned(
                    r: r, g: g, b: b,
                    metric: m,
                    limitSq: thresholdSq,
                    exactBypassSq: 22 * 22,
                    minChromaRatio: 0.42,
                    minCosSim: 0.72
                ) {
                    return true
                }
            }
            return false
        }

        var visited = [UInt8](repeating: 0, count: width * height)
        var removed = [UInt8](repeating: 0, count: width * height)
        var queue = [Int]()
        queue.reserveCapacity((width + height) * 4)

        func enqueueIfBackground(x: Int, y: Int) {
            let pos = y * width + x
            guard visited[pos] == 0 else { return }
            let off = pos * 4
            if matchesBorder(Int(pixels[off]), Int(pixels[off + 1]), Int(pixels[off + 2]), Int(pixels[off + 3])) {
                visited[pos] = 1
                removed[pos] = 1
                queue.append(pos)
            }
        }

        for x in 0..<width {
            enqueueIfBackground(x: x, y: 0)
            enqueueIfBackground(x: x, y: height - 1)
        }
        for y in 0..<height {
            enqueueIfBackground(x: 0, y: y)
            enqueueIfBackground(x: width - 1, y: y)
        }

        var head = 0
        while head < queue.count {
            if head.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let pos = queue[head]
            head += 1
            let x = pos % width
            let y = pos / width

            if x > 0 { enqueueIfBackground(x: x - 1, y: y) }
            if x + 1 < width { enqueueIfBackground(x: x + 1, y: y) }
            if y > 0 { enqueueIfBackground(x: x, y: y - 1) }
            if y + 1 < height { enqueueIfBackground(x: x, y: y + 1) }
        }

        // Guard: if flood fill would erase >92% of the frame (e.g. white pet on white blanket leaving only eyes/collar),
        // keep the original and flag guardTriggered so Auto can fall back to Vision or warn the user.
        if queue.count > Int(Double(width * height) * 0.92) {
            return BackgroundRemovalResult(image: image, removed: false, guardTriggered: true)
        }

        // Remove enclosed chromatic background pockets trapped between tucked paws/tails
        // while strict chroma + hue alignment leaves neutral white fur and dark eyes untouched.
        var totalRemoved = queue.count
        if primaryMetric.isChromatic {
            let minHolePixels = max(8, Int(Double(width * height) * 0.0003))
            let maxTotalAllowed = Int(Double(width * height) * 0.90)
            var holeVisited = visited
            var component: [Int] = []
            for start in 0..<(width * height) where holeVisited[start] == 0 {
                if start.isMultiple(of: 16_384) { try Task.checkCancellation() }
                let off = start * 4
                guard pixels[off + 3] >= 16,
                      matchesChromaAligned(
                        r: Int(pixels[off]), g: Int(pixels[off + 1]), b: Int(pixels[off + 2]),
                        metric: primaryMetric,
                        limitSq: holeThresholdSq,
                        exactBypassSq: 0,
                        minChromaRatio: 0.52,
                        minCosSim: 0.86
                      )
                else { continue }

                component.removeAll(keepingCapacity: true)
                component.append(start)
                holeVisited[start] = 1
                var cHead = 0
                while cHead < component.count {
                    if cHead.isMultiple(of: 16_384) { try Task.checkCancellation() }
                    let pos = component[cHead]
                    cHead += 1
                    let x = pos % width
                    let y = pos / width
                    let neighbors = [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                    for (nx, ny) in neighbors where nx >= 0 && nx < width && ny >= 0 && ny < height {
                        let np = ny * width + nx
                        guard holeVisited[np] == 0 else { continue }
                        let noff = np * 4
                        if pixels[noff + 3] >= 16 &&
                            matchesChromaAligned(
                                r: Int(pixels[noff]), g: Int(pixels[noff + 1]), b: Int(pixels[noff + 2]),
                                metric: primaryMetric,
                                limitSq: holeThresholdSq,
                                exactBypassSq: 0,
                                minChromaRatio: 0.52,
                                minCosSim: 0.86
                            )
                        {
                            holeVisited[np] = 1
                            component.append(np)
                        }
                    }
                }
                if component.count >= minHolePixels && totalRemoved + component.count < maxTotalAllowed {
                    for p in component { removed[p] = 1 }
                    totalRemoved += component.count
                }
            }
        }

        // Clear background pixels.
        try Task.checkCancellation()
        for pos in 0..<(width * height) {
            let off = pos * 4
            if removed[pos] == 1 {
                pixels[off] = 0
                pixels[off + 1] = 0
                pixels[off + 2] = 0
                pixels[off + 3] = 0
            }
        }

        // Apply 1px anti-fringe feather + background color de-spill (with proper alpha premultiplication)
        // so edges stay clean on both Light and Dark macOS menu bars.
        let greenDominantBG = primaryMetric.isChromatic && primaryBG.g > primaryBG.r + 18 && primaryBG.g > primaryBG.b + 18
        let blueDominantBG = primaryMetric.isChromatic && primaryBG.b > primaryBG.r + 18 && primaryBG.b > primaryBG.g + 18
        let redDominantBG = primaryMetric.isChromatic && primaryBG.r > primaryBG.g + 18 && primaryBG.r > primaryBG.b + 18

        for y in 0..<height {
            try Task.checkCancellation()
            for x in 0..<width {
                let pos = y * width + x
                guard removed[pos] == 0 else { continue }
                let touchesRemoved =
                    (x > 0 && removed[pos - 1] == 1) ||
                    (x + 1 < width && removed[pos + 1] == 1) ||
                    (y > 0 && removed[pos - width] == 1) ||
                    (y + 1 < height && removed[pos + width] == 1)
                guard touchesRemoved else { continue }
                let off = pos * 4
                let origA = Double(pixels[off + 3])
                guard origA > 0 else { continue }
                let invOrigA = 255.0 / origA
                var nr = min(255.0, Double(pixels[off]) * invOrigA)
                var ng = min(255.0, Double(pixels[off + 1]) * invOrigA)
                var nb = min(255.0, Double(pixels[off + 2]) * invOrigA)
                var na = origA

                let p = RGBPixel(r: Int(nr.rounded()), g: Int(ng.rounded()), b: Int(nb.rounded()))
                let closest = palette.min(by: { p.distanceSq(to: $0) < p.distanceSq(to: $1) }) ?? primaryBG
                let minDistSq = p.distanceSq(to: closest)

                if minDistSq <= featherThresholdSq {
                    let baseSq = primaryMetric.isChromatic ? holeThresholdSq : thresholdSq
                    let ratio = max(0.0, min(1.0, Double(minDistSq - baseSq) / Double(max(featherThresholdSq - baseSq, 1))))
                    let newAlphaFrac = max(0.0, min(1.0, (origA / 255.0) * ratio * 0.72))
                    if newAlphaFrac > 0.18 {
                        let inv = 1.0 / newAlphaFrac
                        let ur = min(255.0, max(0.0, (nr - (1.0 - newAlphaFrac) * Double(closest.r)) * inv))
                        let ug = min(255.0, max(0.0, (ng - (1.0 - newAlphaFrac) * Double(closest.g)) * inv))
                        let ub = min(255.0, max(0.0, (nb - (1.0 - newAlphaFrac) * Double(closest.b)) * inv))
                        nr = nr * 0.35 + ur * 0.65
                        ng = ng * 0.35 + ug * 0.65
                        nb = nb * 0.35 + ub * 0.65
                    }
                    na = newAlphaFrac * 255.0
                }

                if greenDominantBG && ng > max(nr, nb) {
                    ng = max(nr, nb)
                } else if blueDominantBG && nb > max(nr, ng) {
                    nb = max(nr, ng)
                } else if redDominantBG && nr > max(ng, nb) {
                    nr = max(ng, nb)
                }

                let af = na / 255.0
                pixels[off] = UInt8(min(255, max(0, (nr * af).rounded())))
                pixels[off + 1] = UInt8(min(255, max(0, (ng * af).rounded())))
                pixels[off + 2] = UInt8(min(255, max(0, (nb * af).rounded())))
                pixels[off + 3] = UInt8(min(255, max(0, na.rounded())))
            }
        }

        guard let out = makeImage(fromRGBA: pixels, width: width, height: height) else {
            return BackgroundRemovalResult(image: image, removed: false, guardTriggered: false)
        }
        return BackgroundRemovalResult(image: out, removed: totalRemoved > 0, guardTriggered: false)
    }

    /// Removes tiny disconnected border-touching slivers (< 4% of main silhouette area)
    /// that occasionally leak across tight AI grid seams from adjacent cells.
    private static func removeEdgeDebris(from image: CGImage) -> CGImage {
        guard let (initialPixels, width, height) = readRGBA(image), width >= 8, height >= 8 else { return image }
        var pixels = initialPixels
        var labels = [Int32](repeating: -1, count: width * height)
        var compPixels: [[Int]] = []
        var compTouchesEdge: [Bool] = []
        var queue: [Int] = []

        for start in 0..<(width * height) where labels[start] == -1 && pixels[start * 4 + 3] > 16 {
            let label = Int32(compPixels.count)
            labels[start] = label
            queue.removeAll(keepingCapacity: true)
            queue.append(start)
            var touchesEdge = false
            var head = 0
            while head < queue.count {
                let pos = queue[head]
                head += 1
                let x = pos % width
                let y = pos / width
                if x <= 1 || x >= width - 2 || y <= 1 || y >= height - 2 {
                    touchesEdge = true
                }
                let neighbors = [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                for (nx, ny) in neighbors where nx >= 0 && nx < width && ny >= 0 && ny < height {
                    let np = ny * width + nx
                    if labels[np] == -1 && pixels[np * 4 + 3] > 16 {
                        labels[np] = label
                        queue.append(np)
                    }
                }
            }
            compPixels.append(queue)
            compTouchesEdge.append(touchesEdge)
        }

        guard compPixels.count >= 2, let largest = compPixels.map(\.count).max(), largest >= 16 else {
            return image
        }
        let debrisLimit = max(4, Int(Double(largest) * 0.04))
        var removedAny = false
        for (idx, comp) in compPixels.enumerated() where compTouchesEdge[idx] && comp.count < debrisLimit {
            removedAny = true
            for pos in comp {
                let off = pos * 4
                pixels[off] = 0
                pixels[off + 1] = 0
                pixels[off + 2] = 0
                pixels[off + 3] = 0
            }
        }
        guard removedAny, let cleaned = makeImage(fromRGBA: pixels, width: width, height: height) else {
            return image
        }
        return cleaned
    }

    /// Trims uneven or oversized uniform outer margins from an AI-generated sprite sheet before grid slicing,
    /// so an extra-wide left/top margin doesn't shift internal cell boundaries across tails or ears.
    private static func trimUniformOuterMargins(for image: CGImage, columns: Int, rows: Int) -> CGImage? {
        guard let mask = foregroundMaskGrid(for: image, maxSide: 480) else { return nil }
        let mw = mask.width
        let mh = mask.height
        var minX = mw
        var maxX = -1
        var minY = mh
        var maxY = -1

        for y in 0..<mh {
            let rowBase = y * mw
            for x in 0..<mw where mask.data[rowBase + x] == 1 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX > minX, maxY > minY else { return nil }

        let leftFrac = Double(minX) / Double(mw)
        let rightFrac = Double(mw - 1 - maxX) / Double(mw)
        let topFrac = Double(minY) / Double(mh)
        let bottomFrac = Double(mh - 1 - maxY) / Double(mh)

        let hAsymmetry = abs(leftFrac - rightFrac)
        let vAsymmetry = abs(topFrac - bottomFrac)
        let maxOuter = max(max(leftFrac, rightFrac), max(topFrac, bottomFrac))

        // Only trim when margins are genuinely asymmetric (>3.5%) or large (>8%) to leave clean balanced sheets untouched.
        guard hAsymmetry > 0.035 || vAsymmetry > 0.035 || maxOuter > 0.08 else {
            return nil
        }

        let scaleX = Double(image.width) / Double(mw)
        let scaleY = Double(image.height) / Double(mh)
        let padX = max(2.0, Double(image.width) / Double(max(columns, 1)) * 0.03)
        let padY = max(2.0, Double(image.height) / Double(max(rows, 1)) * 0.03)

        let cropX = max(0, Int((Double(minX) * scaleX - padX).rounded(.down)))
        let cropY = max(0, Int((Double(minY) * scaleY - padY).rounded(.down)))
        let cropMaxX = min(image.width, Int((Double(maxX + 1) * scaleX + padX).rounded(.up)))
        let cropMaxY = min(image.height, Int((Double(maxY + 1) * scaleY + padY).rounded(.up)))

        let cropW = cropMaxX - cropX
        let cropH = cropMaxY - cropY
        guard cropW >= max(columns * 8, 32), cropH >= max(rows * 8, 16) else { return nil }
        return image.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH))
    }

    /// Creates a diagnostic overlay showing removed background pixels tinted translucent red over the original frame.
    private static func makeRemovedOverlay(original: CGImage, cleaned: CGImage) -> CGImage? {
        guard original.width == cleaned.width, original.height == cleaned.height,
              let (origPixels, w, h) = readRGBA(original),
              let (cleanPixels, _, _) = readRGBA(cleaned)
        else { return nil }

        var overlay = origPixels
        for pos in 0..<(w * h) {
            let off = pos * 4
            let origA = origPixels[off + 3]
            let cleanA = cleanPixels[off + 3]
            if origA > 24 && cleanA < 24 {
                // Blend 58% alert red over the removed pixel so the user sees whether fur or blanket was erased.
                overlay[off] = UInt8(min(255, Int(Double(origPixels[off]) * 0.42 + 235.0 * 0.58)))
                overlay[off + 1] = UInt8(min(255, Int(Double(origPixels[off + 1]) * 0.42 + 58.0 * 0.58)))
                overlay[off + 2] = UInt8(min(255, Int(Double(origPixels[off + 2]) * 0.42 + 48.0 * 0.58)))
                overlay[off + 3] = 255
            }
        }
        return makeImage(fromRGBA: overlay, width: w, height: h)
    }

    private static func dominantBorderPalette(pixels: [UInt8], width: Int, height: Int) -> [RGBPixel] {
        var buckets: [Int: (count: Int, rSum: Int, gSum: Int, bSum: Int)] = [:]
        let stepX = max(1, width / 40)
        let stepY = max(1, height / 40)

        func add(x: Int, y: Int) {
            let off = (y * width + x) * 4
            guard pixels[off + 3] >= 24 else { return }
            let r = Int(pixels[off])
            let g = Int(pixels[off + 1])
            let b = Int(pixels[off + 2])
            let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
            var entry = buckets[key] ?? (0, 0, 0, 0)
            entry.count += 1
            entry.rSum += r
            entry.gSum += g
            entry.bSum += b
            buckets[key] = entry
        }

        for x in stride(from: 0, to: width, by: stepX) {
            add(x: x, y: 0)
            add(x: x, y: height - 1)
        }
        for y in stride(from: 0, to: height, by: stepY) {
            add(x: 0, y: y)
            add(x: width - 1, y: y)
        }

        let sorted = buckets.values.sorted { $0.count > $1.count }
        guard let primary = sorted.first, primary.count > 0 else { return [] }
        let c1 = RGBPixel(r: primary.rSum / primary.count, g: primary.gSum / primary.count, b: primary.bSum / primary.count)
        var result = [c1]

        // Detect fake Photoshop transparency checkerboard (two neutral border colors with substantial share).
        if let secondary = sorted.dropFirst().first(where: { entry in
            let c2 = RGBPixel(r: entry.rSum / entry.count, g: entry.gSum / entry.count, b: entry.bSum / entry.count)
            let isNeutral1 = max(abs(c1.r - c1.g), abs(c1.g - c1.b)) <= 20
            let isNeutral2 = max(abs(c2.r - c2.g), abs(c2.g - c2.b)) <= 20
            return entry.count >= max(4, primary.count / 3) && isNeutral1 && isNeutral2 && c1.distanceSq(to: c2) >= 256
        }) {
            result.append(
                RGBPixel(
                    r: secondary.rSum / secondary.count,
                    g: secondary.gSum / secondary.count,
                    b: secondary.bSum / secondary.count
                )
            )
        }
        return result
    }

    private static func applyVisionForegroundMask(
        to image: CGImage, sourceRect: CGRect?, point: CGPoint?, fallback: BackgroundRemovalResult? = nil
    ) -> BackgroundRemovalResult? {
        autoreleasepool {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
                guard !Task.isCancelled, let observation = request.results?.first else { return nil }
                let instances = observation.allInstances
                if instances.count <= 1, var fallback {
                    fallback.instanceCount = instances.count
                    return fallback
                }
                var map: PetInstanceMap?
                if let sourceRect, instances.count > 1 {
                    let buffer = observation.instanceMask
                    guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8,
                          CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
                    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
                    let height = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
                    map = PetInstanceMap(labels: Data(bytes: base, count: height * stride),
                        width: CVPixelBufferGetWidth(buffer), height: height, bytesPerRow: stride,
                        instances: instances, sourceRect: sourceRect)
                }
                let hit = point.flatMap { map?.instance(at: $0) }
                let maskedBuffer = try observation.generateMaskedImage(
                    ofInstances: hit.map { IndexSet(integer: $0) } ?? instances,
                    from: handler, croppedToInstancesExtent: false
                )
                let ciImage = CIImage(cvPixelBuffer: maskedBuffer)
                let context = CIContext(options: [.useSoftwareRenderer: false])
                guard let cutout = context.createCGImage(ciImage, from: ciImage.extent,
                    format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB(), deferred: false) else { return nil }
                return BackgroundRemovalResult(image: cutout, removed: true, guardTriggered: false,
                    instanceMap: map, instanceCount: sourceRect == nil ? 0 : instances.count)
            } catch {
                return nil
            }
        }
    }

    private static func flipImageHorizontally(_ image: CGImage) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }
        context.translateBy(x: CGFloat(image.width), y: 0)
        context.scaleBy(x: -1, y: 1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    private static func opaqueBounds(in image: CGImage) -> CGRect {
        guard let (pixels, width, height) = readRGBA(image) else { return .null }
        var left = width, top = height, right = -1, bottom = -1
        var softLeft = width, softTop = height, softRight = -1, softBottom = -1

        for y in 0..<height {
            let rowOff = y * width * 4
            for x in 0..<width {
                let alpha = pixels[rowOff + x * 4 + 3]
                if alpha > 0 {
                    softLeft = min(softLeft, x); softRight = max(softRight, x)
                    softTop = min(softTop, y); softBottom = max(softBottom, y)
                    if alpha > 12 {
                        left = min(left, x); right = max(right, x)
                        top = min(top, y); bottom = max(bottom, y)
                    }
                }
            }
        }
        if right >= left, bottom >= top {
            return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        }
        if softRight >= softLeft, softBottom >= softTop {
            return CGRect(x: softLeft, y: softTop, width: softRight - softLeft + 1, height: softBottom - softTop + 1)
        }
        return .null
    }

    /// Synthesizes a smooth 8-frame gentle running/bouncing motion from a single cutout pet photo
    /// so any user can add their pet in 10 seconds with zero external AI tools.
    private static func synthesizeGentleBounceFrames(from frame: CGImage, bounds: CGRect) throws -> [CGImage] {
        guard let cropped = frame.cropping(to: bounds) else { throw PetAnimationError.invalidImage }
        let baseW = max(1, cropped.width)
        let baseH = max(1, cropped.height)
        let scale = min(1.0, Double(maxCellSide - 24) / Double(max(baseW, baseH)))
        let drawW = max(1, Double(baseW) * scale)
        let drawH = max(1, Double(baseH) * scale)
        let padX = max(8, Int((drawW * 0.14).rounded()))
        let padY = max(8, Int((drawH * 0.22).rounded()))
        let outW = max(16, Int(drawW.rounded()) + padX * 2)
        let outH = max(16, Int(drawH.rounded()) + padY)

        // 8-phase gentle hop + tilt cycle (honestly labeled as gentle motion from single photo).
        let offsetsY: [CGFloat] = [0.0, 0.35, 0.85, 1.0, 0.7, 0.25, 0.0, 0.08]
        let tiltsDeg: [CGFloat] = [-2.5, 1.5, 4.5, 2.0, -1.5, -4.0, -2.5, -1.0]
        let maxHop = CGFloat(max(2, Int((drawH * 0.14).rounded())))

        return try (0..<8).map { idx in
            try Task.checkCancellation()
            guard let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { throw PetAnimationError.invalidImage }
            ctx.interpolationQuality = .high
            let cx = CGFloat(outW) / 2
            let cy = CGFloat(drawH) / 2 + offsetsY[idx] * maxHop
            ctx.translateBy(x: cx, y: cy)
            ctx.rotate(by: tiltsDeg[idx] * .pi / 180.0)
            ctx.draw(cropped, in: CGRect(x: -CGFloat(drawW) / 2, y: -CGFloat(drawH) / 2, width: CGFloat(drawW), height: CGFloat(drawH)))
            guard let img = ctx.makeImage() else { throw PetAnimationError.invalidImage }
            return img
        }
    }

    private struct FrameCoreStats {
        let cropBox: CGRect
        let totalArea: Double
        let coreCX: Double // relative to cropBox.minX
        let coreCY: Double // top-down relative to cropBox.minY
    }

    /// Stabilizes multi-frame pet animations across arbitrary animal proportions using:
    /// 1) Integral-image density³ core centroid (locks onto solid torso + head, ignoring whipping tails/wings/paws),
    /// 2) Damped square-root area scale equalization (tames AI size pulsing without crushing stretch/coil poses),
    /// 3) 2D mean-torso template correlation refinement (removes residual frame-to-frame sway/head-bob),
    /// 4) Tight shared canvas with ~3% breathing margin so no ears/paws clip in the 24pt menu bar.
    private static func normalizeAlignedFrames(_ pairs: [(CGImage, CGRect)], equalizeScale: Bool) throws -> [CGImage] {
        guard !pairs.isEmpty else { throw PetAnimationError.emptyFrames }

        if pairs.count == 1, let single = pairs.first {
            guard let cropped = single.0.cropping(to: single.1) else { throw PetAnimationError.invalidImage }
            let scale = min(1.0, Double(maxCellSide) / Double(max(cropped.width, cropped.height)))
            let outW = max(1, Int((Double(cropped.width) * scale).rounded()))
            let outH = max(1, Int((Double(cropped.height) * scale).rounded()))
            guard let ctx = CGContext(
                data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: outW * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { throw PetAnimationError.invalidImage }
            ctx.interpolationQuality = .high
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            guard let out = ctx.makeImage() else { throw PetAnimationError.invalidImage }
            return [out]
        }

        // Pass 1: Density-weighted torso/head core analysis per frame.
        let stats: [FrameCoreStats] = try pairs.map { frame, box in
            try Task.checkCancellation()
            return analyzeFrameCore(frame: frame, box: box)
        }

        let sortedAreas = stats.map(\.totalArea).sorted()
        let midIdx = sortedAreas.count / 2
        let medianArea: Double = sortedAreas.count.isMultiple(of: 2)
            ? (sortedAreas[midIdx - 1] + sortedAreas[midIdx]) * 0.5
            : sortedAreas[midIdx]
        let medianSqrtArea = sqrt(max(medianArea, 1.0))

        let perFrameScales: [Double] = stats.map { st in
            guard equalizeScale, st.totalArea >= 16 else { return 1.0 }
            let raw = medianSqrtArea / sqrt(st.totalArea)
            let damped = 1.0 + 0.72 * (raw - 1.0)
            return min(max(damped, 0.86), 1.16)
        }

        // Compute Pass-1 shared envelope around core centroid.
        var minRelX = Double.infinity
        var maxRelX = -Double.infinity
        var minRelY = Double.infinity
        var maxRelY = -Double.infinity
        for i in 0..<stats.count {
            let st = stats[i]
            let s = perFrameScales[i]
            minRelX = min(minRelX, -st.coreCX * s)
            maxRelX = max(maxRelX, (Double(st.cropBox.width) - st.coreCX) * s)
            minRelY = min(minRelY, -st.coreCY * s)
            maxRelY = max(maxRelY, (Double(st.cropBox.height) - st.coreCY) * s)
        }
        let baseW = max(1.0, maxRelX - minRelX)
        let baseH = max(1.0, maxRelY - minRelY)

        // Pass 2: 2D mean-torso template correlation refinement on a fast 48x32 alpha grid.
        let fineOffsets = try refineOffsetsAgainstMeanTemplate(
            pairs: pairs,
            stats: stats,
            scales: perFrameScales,
            minRelX: minRelX,
            minRelY: minRelY,
            baseW: baseW,
            baseH: baseH
        )

        // Recompute exact final envelope with fine shifts.
        var finalMinX = Double.infinity
        var finalMaxX = -Double.infinity
        var finalMinY = Double.infinity
        var finalMaxY = -Double.infinity
        for i in 0..<stats.count {
            let st = stats[i]
            let s = perFrameScales[i]
            let off = fineOffsets[i]
            finalMinX = min(finalMinX, -st.coreCX * s + off.dx)
            finalMaxX = max(finalMaxX, (Double(st.cropBox.width) - st.coreCX) * s + off.dx)
            finalMinY = min(finalMinY, -st.coreCY * s + off.dy)
            finalMaxY = max(finalMaxY, (Double(st.cropBox.height) - st.coreCY) * s + off.dy)
        }

        let envW = max(1.0, finalMaxX - finalMinX)
        let envH = max(1.0, finalMaxY - finalMinY)
        let padRaw = max(1.5, max(envW, envH) * 0.025)
        let canvasRawW = envW + padRaw * 2.0
        let canvasRawH = envH + padRaw * 2.0
        let globalScale = min(1.0, Double(maxCellSide) / max(canvasRawW, canvasRawH))
        let outW = max(1, Int((canvasRawW * globalScale).rounded()))
        let outH = max(1, Int((canvasRawH * globalScale).rounded()))

        return try pairs.enumerated().map { idx, pair in
            try Task.checkCancellation()
            let st = stats[idx]
            let s = perFrameScales[idx] * globalScale
            let off = fineOffsets[idx]
            guard let cropped = pair.0.cropping(to: st.cropBox),
                  let context = CGContext(
                    data: nil,
                    width: outW,
                    height: outH,
                    bitsPerComponent: 8,
                    bytesPerRow: outW * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  )
            else { throw PetAnimationError.invalidImage }
            context.interpolationQuality = .high
            let drawW = Double(cropped.width) * s
            let drawH = Double(cropped.height) * s
            let drawX = (padRaw - finalMinX + off.dx) * globalScale - st.coreCX * s
            let topY = (padRaw - finalMinY + off.dy) * globalScale - st.coreCY * s
            // CoreGraphics origin is bottom-left: convert top-down topY into bottom-up drawY.
            let drawY = Double(outH) - topY - drawH
            context.draw(cropped, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
            guard let out = context.makeImage() else { throw PetAnimationError.invalidImage }
            return out
        }
    }

    private static func analyzeFrameCore(frame: CGImage, box: CGRect) -> FrameCoreStats {
        let bw = max(1, Int(box.width.rounded()))
        let bh = max(1, Int(box.height.rounded()))
        guard let (pixels, width, height) = readRGBA(frame) else {
            return FrameCoreStats(cropBox: box, totalArea: Double(bw * bh), coreCX: Double(bw) * 0.5, coreCY: Double(bh) * 0.5)
        }
        let minX = min(max(Int(box.minX.rounded(.down)), 0), max(width - 1, 0))
        let minY = min(max(Int(box.minY.rounded(.down)), 0), max(height - 1, 0))
        let safeW = min(bw, width - minX)
        let safeH = min(bh, height - minY)
        guard safeW >= 1, safeH >= 1 else {
            return FrameCoreStats(cropBox: box, totalArea: 1, coreCX: 0.5, coreCY: 0.5)
        }

        // Summed-area table of opaque foreground pixels inside the cropped bounding box.
        let stride = safeW + 1
        var sat = [Int](repeating: 0, count: stride * (safeH + 1))
        var totalArea = 0.0
        for y in 0..<safeH {
            var rowSum = 0
            let srcRowBase = (minY + y) * width
            let dstRow = (y + 1) * stride
            let prevRow = y * stride
            for x in 0..<safeW {
                let a = pixels[(srcRowBase + minX + x) * 4 + 3] > 20 ? 1 : 0
                rowSum += a
                if a == 1 { totalArea += 1.0 }
                sat[dstRow + x + 1] = sat[prevRow + x + 1] + rowSum
            }
        }

        // Local density radius ~8% of body span isolates dense torso+head from thin tails/paws/wings.
        let radius = min(max(Int((Double(max(safeW, safeH)) * 0.08).rounded()), 3), 24)
        var sumWX = 0.0
        var sumWY = 0.0
        var sumW = 0.0
        for y in 0..<safeH {
            let y0 = max(0, y - radius)
            let y1 = min(safeH, y + radius + 1)
            let srcRowBase = (minY + y) * width
            for x in 0..<safeW {
                guard pixels[(srcRowBase + minX + x) * 4 + 3] > 20 else { continue }
                let x0 = max(0, x - radius)
                let x1 = min(safeW, x + radius + 1)
                let boxCount = sat[y1 * stride + x1] - sat[y0 * stride + x1] - sat[y1 * stride + x0] + sat[y0 * stride + x0]
                let boxArea = Double((x1 - x0) * (y1 - y0))
                let density = Double(boxCount) / max(boxArea, 1.0)
                let weight = density * density * density
                sumWX += Double(x) * weight
                sumWY += Double(y) * weight
                sumW += weight
            }
        }

        let cx = sumW > 0 ? sumWX / sumW : Double(safeW) * 0.5
        let cy = sumW > 0 ? sumWY / sumW : Double(safeH) * 0.5
        return FrameCoreStats(
            cropBox: CGRect(x: minX, y: minY, width: safeW, height: safeH),
            totalArea: max(totalArea, 1.0),
            coreCX: cx,
            coreCY: cy
        )
    }

    private static func refineOffsetsAgainstMeanTemplate(
        pairs: [(CGImage, CGRect)],
        stats: [FrameCoreStats],
        scales: [Double],
        minRelX: Double,
        minRelY: Double,
        baseW: Double,
        baseH: Double
    ) throws -> [(dx: Double, dy: Double)] {
        let fw = 48
        let fh = 32
        let sx = Double(fw) / max(baseW, 1.0)
        let sy = Double(fh) / max(baseH, 1.0)

        var masks: [[Double]] = []
        masks.reserveCapacity(pairs.count)
        for i in 0..<pairs.count {
            let st = stats[i]
            let s = scales[i]
            guard let crop = pairs[i].0.cropping(to: st.cropBox) else {
                return Array(repeating: (0, 0), count: pairs.count)
            }
            var buf = [UInt8](repeating: 0, count: fw * fh * 4)
            let drawn = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                        data: base, width: fw, height: fh, bitsPerComponent: 8, bytesPerRow: fw * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                      )
                else { return false }
                let dw = Double(st.cropBox.width) * s * sx
                let dh = Double(st.cropBox.height) * s * sy
                let dx = (-minRelX - st.coreCX * s) * sx
                let topY = (-minRelY - st.coreCY * s) * sy
                ctx.draw(crop, in: CGRect(x: dx, y: Double(fh) - topY - dh, width: dw, height: dh))
                return true
            }
            guard drawn else { return Array(repeating: (0, 0), count: pairs.count) }
            masks.append((0..<(fw * fh)).map { Double(buf[$0 * 4 + 3]) / 255.0 })
        }

        // Squared mean silhouette highlights the invariant torso+head core while blurring out moving limbs.
        var meanTemplate = [Double](repeating: 0, count: fw * fh)
        for m in masks {
            for k in 0..<(fw * fh) { meanTemplate[k] += m[k] }
        }
        let invN = 1.0 / Double(max(masks.count, 1))
        for k in 0..<(fw * fh) {
            let v = meanTemplate[k] * invN
            meanTemplate[k] = v * v
        }

        let pxPerGridX = baseW / Double(fw)
        let pxPerGridY = baseH / Double(fh)
        return try masks.map { mask in
            try Task.checkCancellation()
            var bestScore = -Double.infinity
            var bestDx = 0
            var bestDy = 0
            for dy in -4...4 {
                for dx in -4...4 {
                    var corr = 0.0
                    for y in 0..<fh {
                        let syIdx = y - dy
                        guard syIdx >= 0 && syIdx < fh else { continue }
                        let srcRow = syIdx * fw
                        let tmplRow = y * fw
                        for x in 0..<fw {
                            let sxIdx = x - dx
                            guard sxIdx >= 0 && sxIdx < fw else { continue }
                            corr += mask[srcRow + sxIdx] * meanTemplate[tmplRow + x]
                        }
                    }
                    // Gentle quadratic spring regularization prevents drift on symmetric/uniform poses.
                    let score = corr - 0.65 * Double(dx * dx + dy * dy)
                    if score > bestScore {
                        bestScore = score
                        bestDx = dx
                        bestDy = dy
                    }
                }
            }
            return (Double(bestDx) * pxPerGridX, Double(bestDy) * pxPerGridY)
        }
    }

    // MARK: - Cyclic Pose-Order Optimization

    private struct CyclicOrderEvaluation {
        let optimalOrder: [Int]
        let suggestsReordering: Bool
        let improvementPercent: Int
    }

    private static func evaluateCyclicOrder(for frames: [CGImage]) throws -> CyclicOrderEvaluation {
        let n = frames.count
        let identity = Array(0..<n)
        guard n >= 4 else {
            return CyclicOrderEvaluation(optimalOrder: identity, suggestsReordering: false, improvementPercent: 0)
        }

        let fw = 48
        let fh = 32
        let features: [(mask: [Float], luma: [Float])] = frames.map { frame in
            var buf = [UInt8](repeating: 0, count: fw * fh * 4)
            _ = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                        data: base, width: fw, height: fh, bitsPerComponent: 8, bytesPerRow: fw * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                      )
                else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(frame, in: CGRect(x: 0, y: 0, width: fw, height: fh))
                return true
            }
            var mask = [Float](repeating: 0, count: fw * fh)
            var luma = [Float](repeating: 0, count: fw * fh)
            for i in 0..<(fw * fh) {
                let off = i * 4
                mask[i] = Float(buf[off + 3]) / 255.0
                luma[i] = (0.299 * Float(buf[off]) + 0.587 * Float(buf[off + 1]) + 0.114 * Float(buf[off + 2])) / 255.0
            }
            return (mask, luma)
        }

        var dist = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        for i in 0..<n {
            try Task.checkCancellation()
            for j in (i + 1)..<n {
                var num = 0.0
                var den = 0.0
                let a = features[i]
                let b = features[j]
                for y in 0..<fh {
                    // Weight lower half (legs/paws) 1.8x so stride progression dominates ordering.
                    let wY: Double = y >= fh / 2 ? 1.8 : 1.0
                    let rowBase = y * fw
                    for x in 0..<fw {
                        let k = rowBase + x
                        let dm = abs(Double(a.mask[k] - b.mask[k]))
                        let dl = abs(Double(a.luma[k] - b.luma[k]))
                        num += wY * (dm * 0.72 + dl * 0.28)
                        den += wY * max(Double(a.mask[k]), Double(b.mask[k]))
                    }
                }
                let d = num / max(den, 1e-6)
                dist[i][j] = d
                dist[j][i] = d
            }
        }

        func tourMetrics(_ order: [Int]) -> (cost: Double, maxJump: Double) {
            var total = 0.0
            var worst = 0.0
            for i in 0..<order.count {
                let d = dist[order[i]][order[(i + 1) % order.count]]
                total += d
                worst = max(worst, d)
            }
            return (total, worst)
        }

        let orig = tourMetrics(identity)
        guard orig.cost > 1e-5 else {
            return CyclicOrderEvaluation(optimalOrder: identity, suggestsReordering: false, improvementPercent: 0)
        }

        let rawTour: [Int] = n <= 12 ? solveHeldKarpCyclicTSP(dist) : solveTwoOptCyclicTSP(dist)

        // Pick whichever cyclic direction agrees more closely with the sheet's original reading order,
        // keeping frame 0 anchored at index 0.
        let forwardTour = rawTour
        let reverseTour = [rawTour[0]] + rawTour.dropFirst().reversed()
        let chosenTour = forwardAgreementScore(forwardTour) >= forwardAgreementScore(reverseTour)
            ? forwardTour
            : reverseTour

        let opt = tourMetrics(chosenTour)
        let improvement = max(0.0, (orig.cost - opt.cost) / orig.cost)
        let maxJumpDrop = orig.maxJump > 1e-5 ? max(0.0, (orig.maxJump - opt.maxJump) / orig.maxJump) : 0.0
        let suggests = chosenTour != identity && (improvement >= 0.07 || (maxJumpDrop >= 0.10 && improvement >= 0.03))
        return CyclicOrderEvaluation(
            optimalOrder: chosenTour,
            suggestsReordering: suggests,
            improvementPercent: Int((improvement * 100.0).rounded())
        )
    }

    private static func forwardAgreementScore(_ tour: [Int]) -> Int {
        let n = tour.count
        var score = 0
        for i in 0..<n {
            let delta = (tour[(i + 1) % n] - tour[i] + n) % n
            if delta > 0 && delta <= n / 2 {
                score += 1
            } else if delta > n / 2 {
                score -= 1
            }
        }
        return score
    }

    /// Exact Held-Karp dynamic programming solver for minimum-cost cyclic tour (N <= 12, < 1 ms).
    private static func solveHeldKarpCyclicTSP(_ dist: [[Double]]) -> [Int] {
        let n = dist.count
        let stateCount = 1 << n
        let fullMask = stateCount - 1
        var dp = [Double](repeating: .infinity, count: stateCount * n)
        var parent = [Int8](repeating: -1, count: stateCount * n)
        dp[1 * n + 0] = 0

        for mask in 1...fullMask where (mask & 1) != 0 {
            let base = mask * n
            for u in 0..<n where (mask & (1 << u)) != 0 {
                let cur = dp[base + u]
                guard cur.isFinite else { continue }
                for v in 1..<n where (mask & (1 << v)) == 0 {
                    let nextMask = mask | (1 << v)
                    let nextIdx = nextMask * n + v
                    let cand = cur + dist[u][v]
                    if cand < dp[nextIdx] {
                        dp[nextIdx] = cand
                        parent[nextIdx] = Int8(u)
                    }
                }
            }
        }

        var bestCost = Double.infinity
        var bestLast = 1
        let fullBase = fullMask * n
        for u in 1..<n {
            let cost = dp[fullBase + u] + dist[u][0]
            if cost < bestCost {
                bestCost = cost
                bestLast = u
            }
        }

        var tour = [Int](repeating: 0, count: n)
        var mask = fullMask
        var curr = bestLast
        for idx in stride(from: n - 1, through: 1, by: -1) {
            tour[idx] = curr
            let prev = Int(parent[mask * n + curr])
            mask ^= (1 << curr)
            curr = max(0, prev)
        }
        tour[0] = 0
        return tour
    }

    /// Fast nearest-neighbor + 2-opt cyclic solver for larger sheets (13...16 frames).
    private static func solveTwoOptCyclicTSP(_ dist: [[Double]]) -> [Int] {
        let n = dist.count
        var visited = [Bool](repeating: false, count: n)
        var tour = [0]
        visited[0] = true
        while tour.count < n {
            let last = tour[tour.count - 1]
            var bestNext = -1
            var bestDist = Double.infinity
            for v in 0..<n where !visited[v] && dist[last][v] < bestDist {
                bestDist = dist[last][v]
                bestNext = v
            }
            guard bestNext >= 0 else { break }
            visited[bestNext] = true
            tour.append(bestNext)
        }

        var improved = true
        var passes = 0
        while improved && passes < 32 {
            improved = false
            passes += 1
            for i in 1..<(n - 1) {
                for j in (i + 1)..<n {
                    let a = tour[i - 1], b = tour[i]
                    let c = tour[j], d = tour[(j + 1) % n]
                    if dist[a][c] + dist[b][d] + 1e-6 < dist[a][b] + dist[c][d] {
                        tour[i...j].reverse()
                        improved = true
                    }
                }
            }
        }
        return tour
    }

    /// Preserves original relative placement inside each cell (shared union crop across all frames).
    private static func normalizeSharedCropFrames(_ pairs: [(CGImage, CGRect)]) throws -> [CGImage] {
        var unionBox = CGRect.null
        for (_, box) in pairs {
            unionBox = unionBox.union(box)
        }
        guard !unionBox.isNull, unionBox.width >= 1, unionBox.height >= 1 else {
            throw PetAnimationError.emptyFrames
        }
        return try pairs.map { frame, _ in
            try Task.checkCancellation()
            let frameRect = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
            let safe = unionBox.intersection(frameRect)
            guard !safe.isNull, safe.width >= 1, safe.height >= 1,
                  let cropped = frame.cropping(to: safe)
            else { throw PetAnimationError.invalidImage }
            return cropped
        }
    }

    private static func composeHorizontalStrip(from frames: [CGImage]) throws -> CGImage {
        guard let first = frames.first, !frames.isEmpty else { throw PetAnimationError.emptyFrames }
        let rawCellW = first.width
        let rawCellH = first.height
        let maxAllowedCellW = max(16, maxComposedStripWidth / frames.count)
        let scale = min(1.0, Double(maxAllowedCellW) / Double(max(rawCellW, 1)))
        let cellW = max(1, Int((Double(rawCellW) * scale).rounded()))
        let cellH = max(1, Int((Double(rawCellH) * scale).rounded()))
        let stripW = cellW * frames.count

        guard let context = CGContext(
            data: nil,
            width: stripW,
            height: cellH,
            bitsPerComponent: 8,
            bytesPerRow: stripW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { throw PetAnimationError.invalidImage }
        context.interpolationQuality = .high
        for (idx, frame) in frames.enumerated() {
            try Task.checkCancellation()
            context.draw(frame, in: CGRect(x: idx * cellW, y: 0, width: cellW, height: cellH))
        }
        guard let strip = context.makeImage() else { throw PetAnimationError.invalidImage }
        return strip
    }

    // MARK: - Grid Auto-Detection Helpers

    private struct ForegroundMask {
        let width: Int
        let height: Int
        let data: [UInt8] // 1 = foreground, 0 = background
    }

    private static func foregroundMaskGrid(for image: CGImage, maxSide: Int) -> ForegroundMask? {
        let scale = min(1.0, Double(maxSide) / Double(max(image.width, image.height)))
        let w = max(16, Int((Double(image.width) * scale).rounded()))
        let h = max(16, Int((Double(image.height) * scale).rounded()))
        guard let ctx = CGContext(
            data: nil, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ), let ptr = ctx.data else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = Array(UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: w * h * 4))

        let hasAlphaBorder: Bool = {
            let pts = [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)]
            return pts.filter { pixels[($0.1 * w + $0.0) * 4 + 3] < 24 }.count >= 2
        }()

        let palette = hasAlphaBorder ? [] : dominantBorderPalette(pixels: pixels, width: w, height: h)
        let thresholdSq = 45 * 45
        var mask = [UInt8](repeating: 0, count: w * h)

        for i in 0..<(w * h) {
            let off = i * 4
            let a = Int(pixels[off + 3])
            if a < 20 { continue }
            if hasAlphaBorder {
                mask[i] = 1
            } else {
                let p = RGBPixel(r: Int(pixels[off]), g: Int(pixels[off + 1]), b: Int(pixels[off + 2]))
                let isBG = palette.contains { p.distanceSq(to: $0) <= thresholdSq }
                mask[i] = isBG ? 0 : 1
            }
        }
        return ForegroundMask(width: w, height: h, data: mask)
    }

    private static func scoreGridCandidate(
        mask: ForegroundMask,
        columns: Int,
        rows: Int,
        cellAspect: Double
    ) -> (score: Double, avgSeamFG: Double) {
        let w = mask.width
        let h = mask.height

        // Measure how clean (background-dominated) the internal seam lines are.
        var seamPenalty = 0.0
        var seamSamples = 0

        if columns > 1 {
            for c in 1..<columns {
                let seamX = c * w / columns
                for dx in -1...1 {
                    let x = min(max(seamX + dx, 0), w - 1)
                    var fg = 0
                    for y in 0..<h { fg += Int(mask.data[y * w + x]) }
                    seamPenalty += Double(fg) / Double(h)
                    seamSamples += 1
                }
            }
        }
        if rows > 1 {
            for r in 1..<rows {
                let seamY = r * h / rows
                for dy in -1...1 {
                    let y = min(max(seamY + dy, 0), h - 1)
                    var fg = 0
                    for x in 0..<w { fg += Int(mask.data[y * w + x]) }
                    seamPenalty += Double(fg) / Double(w)
                    seamSamples += 1
                }
            }
        }
        let avgSeamFG = seamSamples > 0 ? seamPenalty / Double(seamSamples) : 0

        // Measure how many cells actually contain a pet silhouette (balanced occupancy).
        var cellDensities: [Double] = []
        for r in 0..<rows {
            let y0 = r * h / rows
            let y1 = (r + 1) * h / rows
            for c in 0..<columns {
                let x0 = c * w / columns
                let x1 = (c + 1) * w / columns
                var fg = 0
                let area = max(1, (x1 - x0) * (y1 - y0))
                for y in y0..<y1 {
                    let rowBase = y * w
                    for x in x0..<x1 {
                        fg += Int(mask.data[rowBase + x])
                    }
                }
                cellDensities.append(Double(fg) / Double(area))
            }
        }
        let populated = cellDensities.filter { $0 >= 0.015 }.count
        let occupancyRatio = Double(populated) / Double(max(columns * rows, 1))

        // Prefer ~square-to-2:1 cells and 4..8 frame counts typical of running animations.
        let aspectScore = 1.0 - min(abs(log(max(cellAspect, 0.1))), 1.0)
        let framePreference = (columns * rows == 8) ? 0.25 : ((columns * rows == 6 || columns * rows == 4) ? 0.12 : 0.0)

        let totalScore = (1.0 - avgSeamFG) * 3.0 + occupancyRatio * 1.6 + aspectScore * 0.6 + framePreference
        return (totalScore, avgSeamFG)
    }

    private static func readRGBA(_ image: CGImage) -> ([UInt8], Int, Int)? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let success = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  )
            else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard success else { return nil }
        return (buffer, w, h)
    }

    private static func makeImage(fromRGBA pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
