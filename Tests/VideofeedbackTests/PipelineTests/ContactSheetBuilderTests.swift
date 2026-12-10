import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import VideofeedbackCore

final class ContactSheetBuilderTests: XCTestCase {
    private func makeSolidJPEGData(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())

        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func loadRGBAPixels(at url: URL) throws -> (width: Int, height: Int, bytes: [UInt8]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let w = image.width
        let h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, bytes)
    }

    func testCleanFullResFramesHaveNoRedRingWhile4x3MontageDrawsCursorRingAndSpansTwoSheets() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vf-contactsheet-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Solid cool blue screenshot so any red cursor ring stands out unmistakably
        let blueStillData = try makeSolidJPEGData(width: 640, height: 360, r: 0.08, g: 0.35, b: 0.85)

        // Create 15 stills (> 12 tiles -> should produce 2 contact sheets!)
        var stills: [CapturedStill] = []
        for idx in 0..<15 {
            stills.append(
                CapturedStill(
                    timestamp: Double(idx) * 3.0,
                    trigger: idx == 0 ? .initial : .clickSettled,
                    width: 640,
                    height: 360,
                    imageData: blueStillData,
                    perceptualHash: UInt64(idx + 1),
                    visualDiffScore: 0.25,
                    appName: "Safari",
                    windowTitle: "Dashboard",
                    browserURL: "https://example.com/dashboard",
                    cursorNormalized: NormalizedPoint(x: 0.5, y: 0.5),
                    clickedElement: AccessibilityTargetInfo(role: "AXButton", title: "Submit")
                )
            )
        }

        let builder = ContactSheetBuilder()
        let (frames, montageURLs) = try builder.writeFramesAndMontages(stills: stills, sessionDirectory: tempDir)

        // Verify counts & tile metadata
        XCTAssertEqual(frames.count, 15)
        XCTAssertEqual(montageURLs.count, 2)
        XCTAssertEqual(montageURLs[0].lastPathComponent, "montage_01.jpg")
        XCTAssertEqual(montageURLs[1].lastPathComponent, "montage_02.jpg")

        XCTAssertEqual(frames[0].tileNumber, 1)
        XCTAssertEqual(frames[0].montageIndex, 1)
        XCTAssertEqual(frames[0].positionInMontage, 1)
        XCTAssertEqual(frames[0].relativePath, "frames/frame_001.jpg")
        XCTAssertEqual(frames[0].montageRelativePath, "montages/montage_01.jpg")

        XCTAssertEqual(frames[11].tileNumber, 12)
        XCTAssertEqual(frames[11].montageIndex, 1)
        XCTAssertEqual(frames[11].positionInMontage, 12)

        XCTAssertEqual(frames[12].tileNumber, 13)
        XCTAssertEqual(frames[12].montageIndex, 2)
        XCTAssertEqual(frames[12].positionInMontage, 1)
        XCTAssertEqual(frames[12].montageRelativePath, "montages/montage_02.jpg")

        // 1. Verify clean full-res frame_001.jpg has ZERO red ring pixels around center (0.5, 0.5)
        let frame1URL = URL(fileURLWithPath: frames[0].absolutePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: frame1URL.path))
        let frame1 = try loadRGBAPixels(at: frame1URL)
        XCTAssertEqual(frame1.width, 640)
        XCTAssertEqual(frame1.height, 360)

        var redPixelsInCleanFrame = 0
        for y in (180 - 25)...(180 + 25) {
            for x in (320 - 25)...(320 + 25) {
                let offset = (y * frame1.width + x) * 4
                let r = frame1.bytes[offset]
                let b = frame1.bytes[offset + 2]
                if r > 150 && r > b {
                    redPixelsInCleanFrame += 1
                }
            }
        }
        XCTAssertEqual(redPixelsInCleanFrame, 0, "Clean full-res frame must NOT have cursor ring overlay")

        // 2. Verify montage_01.jpg has exact 4x3 canvas dimensions and red cursor ring at tile #1 center
        let montage1 = try loadRGBAPixels(at: montageURLs[0])
        XCTAssertEqual(montage1.width, ContactSheetBuilder.canvasWidth)
        XCTAssertEqual(montage1.height, ContactSheetBuilder.canvasHeight)

        // Tile #1 center in top-down pixel coordinates of the rendered image:
        let tile1CenterX = ContactSheetBuilder.outerPadding + ContactSheetBuilder.tileWidth / 2
        let tile1CenterY = ContactSheetBuilder.outerPadding + ContactSheetBuilder.headerHeight + ContactSheetBuilder.tileHeight / 2

        var redRingPixels = 0
        for y in (tile1CenterY - 22)...(tile1CenterY + 22) {
            for x in (tile1CenterX - 22)...(tile1CenterX + 22) {
                let offset = (y * montage1.width + x) * 4
                let r = montage1.bytes[offset]
                let g = montage1.bytes[offset + 1]
                let b = montage1.bytes[offset + 2]
                if Int(r) > 170 && Int(r) > Int(b) + 40 && Int(r) > Int(g) + 40 {
                    redRingPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(redRingPixels, 40, "Montage tile #1 must contain visible red cursor ring pixels")

        // 3. Verify montage_02.jpg also exists and is valid
        let montage2 = try loadRGBAPixels(at: montageURLs[1])
        XCTAssertEqual(montage2.width, ContactSheetBuilder.canvasWidth)
        XCTAssertEqual(montage2.height, ContactSheetBuilder.canvasHeight)
    }
}
