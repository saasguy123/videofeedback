import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ContactSheetError: Error, LocalizedError, Sendable {
    case invalidImageData(tileNumber: Int)
    case graphicsContextCreationFailed
    case imageEncodingFailed(URL)

    public var errorDescription: String? {
        switch self {
        case .invalidImageData(let tileNumber):
            return "Unable to decode captured still image data for tile #\(tileNumber)."
        case .graphicsContextCreationFailed:
            return "Failed to allocate CoreGraphics bitmap context for contact sheet."
        case .imageEncodingFailed(let url):
            return "Failed to encode JPEG image to \(url.path)."
        }
    }
}

public struct ContactSheetBuilder: Sendable {
    public static let columns: Int = 4
    public static let rows: Int = 3
    public static let tilesPerSheet: Int = columns * rows

    public static let tileWidth: Int = 640
    public static let tileHeight: Int = 360
    public static let outerPadding: Int = 16
    public static let tileGap: Int = 16
    public static let headerHeight: Int = 36

    /// 4×3 high-clarity canvas: 2640 × 1180
    public static let canvasWidth: Int = outerPadding * 2 + columns * tileWidth + (columns - 1) * tileGap
    public static let canvasHeight: Int = outerPadding * 2 + headerHeight + rows * tileHeight + (rows - 1) * tileGap

    public init() {}

    public func writeFramesAndMontages(
        stills: [CapturedStill],
        sessionDirectory: URL
    ) throws -> (frames: [PersistedFrame], montageURLs: [URL]) {
        let fm = FileManager.default
        let framesDir = sessionDirectory.appendingPathComponent("frames", isDirectory: true)
        let montagesDir = sessionDirectory.appendingPathComponent("montages", isDirectory: true)

        try fm.createDirectory(at: framesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: montagesDir, withIntermediateDirectories: true)

        guard !stills.isEmpty else {
            return ([], [])
        }

        // Step 1: Decode stills once and write clean full-res frames/ (zero overlays, zero cursor ring)
        var decodedImages: [CGImage] = []
        decodedImages.reserveCapacity(stills.count)
        var persistedFrames: [PersistedFrame] = []
        persistedFrames.reserveCapacity(stills.count)

        for (index, still) in stills.enumerated() {
            let tileNumber = index + 1
            let montageIndex = (index / Self.tilesPerSheet) + 1
            let positionInMontage = (index % Self.tilesPerSheet) + 1

            guard let cgImage = Self.decodeCGImage(from: still.imageData) else {
                throw ContactSheetError.invalidImageData(tileNumber: tileNumber)
            }
            decodedImages.append(cgImage)

            let frameFileName = String(format: "frame_%03d.jpg", tileNumber)
            let frameRelativePath = "frames/\(frameFileName)"
            let frameURL = framesDir.appendingPathComponent(frameFileName)

            // Write clean full-resolution JPEG bytes directly if already JPEG, else encode clean JPEG
            if Self.isJPEGData(still.imageData) {
                try still.imageData.write(to: frameURL, options: [.atomic])
            } else {
                try Self.writeJPEG(cgImage, to: frameURL, quality: 0.92)
            }

            let montageFileName = String(format: "montage_%02d.jpg", montageIndex)
            let montageRelativePath = "montages/\(montageFileName)"

            let persisted = PersistedFrame(
                tileNumber: tileNumber,
                montageIndex: montageIndex,
                positionInMontage: positionInMontage,
                timestamp: still.timestamp,
                timestampFormatted: TimeFormatter.mmss(still.timestamp),
                trigger: still.trigger,
                relativePath: frameRelativePath,
                absolutePath: frameURL.path,
                montageRelativePath: montageRelativePath,
                width: still.width > 0 ? still.width : cgImage.width,
                height: still.height > 0 ? still.height : cgImage.height,
                appName: still.appName,
                windowTitle: still.windowTitle,
                browserURL: still.browserURL,
                cursorNormalized: still.cursorNormalized,
                clickedElement: still.clickedElement
            )
            persistedFrames.append(persisted)
        }

        // Step 2: Render 4×3 contact sheets (12 tiles per sheet) with badges and subtle red cursor ring
        let sheetCount = (stills.count + Self.tilesPerSheet - 1) / Self.tilesPerSheet
        var montageURLs: [URL] = []
        montageURLs.reserveCapacity(sheetCount)

        for sheetIdx in 0..<sheetCount {
            let start = sheetIdx * Self.tilesPerSheet
            let end = min(start + Self.tilesPerSheet, stills.count)
            let montageNumber = sheetIdx + 1
            let montageURL = montagesDir.appendingPathComponent(
                String(format: "montage_%02d.jpg", montageNumber)
            )

            try renderMontageSheet(
                sheetNumber: montageNumber,
                totalSheets: sheetCount,
                frames: Array(persistedFrames[start..<end]),
                images: Array(decodedImages[start..<end]),
                outputURL: montageURL
            )
            montageURLs.append(montageURL)
        }

        return (persistedFrames, montageURLs)
    }

    // MARK: - Montage Rendering

    private func renderMontageSheet(
        sheetNumber: Int,
        totalSheets: Int,
        frames: [PersistedFrame],
        images: [CGImage],
        outputURL: URL
    ) throws {
        let width = Self.canvasWidth
        let height = Self.canvasHeight
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw ContactSheetError.graphicsContextCreationFailed
        }

        ctx.interpolationQuality = .high
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.textMatrix = .identity

        // Dark slate canvas background (#0F141F)
        ctx.setFillColor(red: 0.059, green: 0.078, blue: 0.122, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Crisp sheet header strip
        if let first = frames.first, let last = frames.last {
            let headerText = String(
                format: "VIDEOFEEDBACK · SHEET %02d/%02d · TILES #%d–#%d · %@ – %@",
                sheetNumber,
                totalSheets,
                first.tileNumber,
                last.tileNumber,
                first.timestampFormatted,
                last.timestampFormatted
            )
            let headerOriginY = CGFloat(height - Self.outerPadding - Self.headerHeight + 10)
            drawText(
                headerText,
                in: ctx,
                at: CGPoint(x: CGFloat(Self.outerPadding + 2), y: headerOriginY),
                fontSize: 15,
                weight: .semibold,
                color: CGColor(red: 0.78, green: 0.84, blue: 0.93, alpha: 0.95)
            )
        }

        // Draw up to 12 tiles in 4×3 grid
        for i in 0..<frames.count {
            let frame = frames[i]
            let image = images[i]
            let col = i % Self.columns
            let row = i / Self.columns

            let tileX = CGFloat(Self.outerPadding + col * (Self.tileWidth + Self.tileGap))
            let topDownY = Self.outerPadding + Self.headerHeight + row * (Self.tileHeight + Self.tileGap)
            let tileY = CGFloat(height - topDownY - Self.tileHeight)
            let tileRect = CGRect(
                x: tileX,
                y: tileY,
                width: CGFloat(Self.tileWidth),
                height: CGFloat(Self.tileHeight)
            )

            drawTile(frame: frame, image: image, in: tileRect, ctx: ctx)
        }

        guard let outputImage = ctx.makeImage() else {
            throw ContactSheetError.imageEncodingFailed(outputURL)
        }
        try Self.writeJPEG(outputImage, to: outputURL, quality: 0.88)
    }

    private func drawTile(
        frame: PersistedFrame,
        image: CGImage,
        in tileRect: CGRect,
        ctx: CGContext
    ) {
        let cornerRadius: CGFloat = 8.0
        let clipPath = CGPath(
            roundedRect: tileRect,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )

        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()

        // Tile card background (#161C29)
        ctx.setFillColor(red: 0.086, green: 0.110, blue: 0.161, alpha: 1.0)
        ctx.fill(tileRect)

        // Aspect-fit screenshot inside tileRect
        let imgW = max(1.0, CGFloat(image.width))
        let imgH = max(1.0, CGFloat(image.height))
        let scale = min(tileRect.width / imgW, tileRect.height / imgH)
        let drawW = imgW * scale
        let drawH = imgH * scale
        let imageRect = CGRect(
            x: tileRect.minX + (tileRect.width - drawW) * 0.5,
            y: tileRect.minY + (tileRect.height - drawH) * 0.5,
            width: drawW,
            height: drawH
        )
        ctx.draw(image, in: imageRect)

        // Subtle translucent red cursor ring at exact normalized cursor position inside drawn screenshot rect
        if let cursor = frame.cursorNormalized {
            let cx = imageRect.minX + CGFloat(cursor.x) * imageRect.width
            let cy = imageRect.maxY - CGFloat(cursor.y) * imageRect.height
            drawCursorRing(at: CGPoint(x: cx, y: cy), in: ctx)
        }

        // Top-left crisp dark pill badge: tile number (#1, #2, ...)
        drawPillBadge(
            text: "#\(frame.tileNumber)",
            alignRight: false,
            in: tileRect,
            ctx: ctx
        )

        // Top-right crisp dark pill badge: MM:SS timestamp
        drawPillBadge(
            text: frame.timestampFormatted,
            alignRight: true,
            in: tileRect,
            ctx: ctx
        )

        ctx.restoreGState()

        // Subtle tile border stroke
        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.setStrokeColor(red: 0.22, green: 0.28, blue: 0.38, alpha: 0.85)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawCursorRing(at center: CGPoint, in ctx: CGContext) {
        ctx.saveGState()

        // Outer translucent red halo
        let haloRadius: CGFloat = 18.0
        let haloRect = CGRect(
            x: center.x - haloRadius,
            y: center.y - haloRadius,
            width: haloRadius * 2.0,
            height: haloRadius * 2.0
        )
        ctx.setFillColor(red: 1.0, green: 0.18, blue: 0.20, alpha: 0.22)
        ctx.fillEllipse(in: haloRect)

        // Crisp 2.5px red ring
        let ringRadius: CGFloat = 13.0
        let ringRect = CGRect(
            x: center.x - ringRadius,
            y: center.y - ringRadius,
            width: ringRadius * 2.0,
            height: ringRadius * 2.0
        )
        ctx.setStrokeColor(red: 0.98, green: 0.16, blue: 0.19, alpha: 0.92)
        ctx.setLineWidth(2.5)
        ctx.strokeEllipse(in: ringRect)

        // Tiny center dot
        let dotRadius: CGFloat = 2.5
        let dotRect = CGRect(
            x: center.x - dotRadius,
            y: center.y - dotRadius,
            width: dotRadius * 2.0,
            height: dotRadius * 2.0
        )
        ctx.setFillColor(red: 1.0, green: 0.18, blue: 0.20, alpha: 0.95)
        ctx.fillEllipse(in: dotRect)

        ctx.restoreGState()
    }

    private func drawPillBadge(
        text: String,
        alignRight: Bool,
        in tileRect: CGRect,
        ctx: CGContext
    ) {
        let font = CTFontCreateUIFontForLanguage(.system, 13.0, nil)
            ?? CTFontCreateWithName("HelveticaNeue-Bold" as CFString, 13.0, nil)
        let boldFont = CTFontCreateCopyWithSymbolicTraits(font, 13.0, nil, .boldTrait, .boldTrait) ?? font
        let textColor = CGColor(red: 0.98, green: 0.99, blue: 1.0, alpha: 1.0)

        let attrs: [CFString: Any] = [
            kCTFontAttributeName: boldFont,
            kCTForegroundColorAttributeName: textColor,
        ]
        let attrString = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        let horizontalPad: CGFloat = 9.0
        let pillWidth = ceil(textWidth + horizontalPad * 2.0)
        let pillHeight: CGFloat = 24.0
        let margin: CGFloat = 8.0

        let pillX = alignRight
            ? (tileRect.maxX - margin - pillWidth)
            : (tileRect.minX + margin)
        let pillY = tileRect.maxY - margin - pillHeight
        let pillRect = CGRect(x: pillX, y: pillY, width: pillWidth, height: pillHeight)

        let pillPath = CGPath(
            roundedRect: pillRect,
            cornerWidth: pillHeight * 0.5,
            cornerHeight: pillHeight * 0.5,
            transform: nil
        )

        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.setFillColor(red: 0.04, green: 0.06, blue: 0.10, alpha: 0.84)
        ctx.fillPath()

        ctx.addPath(pillPath)
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.18)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        let textX = pillRect.minX + (pillRect.width - textWidth) * 0.5
        let baselineY = pillRect.minY + (pillRect.height - (ascent + descent)) * 0.5 + descent
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: textX, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private enum FontWeight {
        case regular
        case semibold
    }

    private func drawText(
        _ text: String,
        in ctx: CGContext,
        at origin: CGPoint,
        fontSize: CGFloat,
        weight: FontWeight,
        color: CGColor
    ) {
        let baseFont = CTFontCreateUIFontForLanguage(.system, fontSize, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, fontSize, nil)
        let font: CTFont
        switch weight {
        case .regular:
            font = baseFont
        case .semibold:
            font = CTFontCreateCopyWithSymbolicTraits(baseFont, fontSize, nil, .boldTrait, .boldTrait) ?? baseFont
        }

        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
        ]
        let attrString = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)

        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: - ImageIO Helpers

    private static func isJPEGData(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        return data[data.startIndex] == 0xFF
            && data[data.index(after: data.startIndex)] == 0xD8
            && data[data.index(data.startIndex, offsetBy: 2)] == 0xFF
    }

    private static func decodeCGImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func writeJPEG(_ image: CGImage, to url: URL, quality: CGFloat) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw ContactSheetError.imageEncodingFailed(url)
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ContactSheetError.imageEncodingFailed(url)
        }
    }
}
