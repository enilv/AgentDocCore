import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import XCTest
@testable import AgentDocCore

final class PDFPreviewRasterAlignmentTests: XCTestCase {
    @MainActor func testRasterPixelCoordinatesMatchSourceWhenUpscalingCroppingAndDownscaling() throws {
        for (media, crop) in [
            (CGRect(x: 0, y: 0, width: 601, height: 487), CGRect(x: 0, y: 0, width: 601, height: 487)),
            (CGRect(x: -35, y: -19, width: 991, height: 805), CGRect(x: 87, y: 103, width: 653, height: 509)),
            (CGRect(x: 0, y: 0, width: 3_121, height: 2_097), CGRect(x: 0, y: 0, width: 3_121, height: 2_097))
        ] {
            let fixture = try makePDF(media: media, crop: crop)
            let page = try XCTUnwrap(fixture.document.page(at: 0))
            XCTAssertEqual(page.bounds(for: .cropBox), crop)
            let preview = try XCTUnwrap(PDFPageInspectionPreview.render(page))
            let bitmap = try pixels(preview.pngData)
            XCTAssertEqual(max(bitmap.width, bitmap.height), 1_500)
            XCTAssertEqual(preview.pageBounds, crop)

            try assertPixelRect(bitmap.red, matches: preview.normalizedBounds(for: fixture.red), in: bitmap)
            try assertPixelRect(bitmap.blue, matches: preview.normalizedBounds(for: fixture.blue), in: bitmap)
            XCTAssertEqual(bitmap.outsideGreenPixels, 0, "Content outside the CropBox must not appear")

            let text = try XCTUnwrap(page.string)
            let name = (text as NSString).range(of: "ALPHA")
            XCTAssertNotEqual(name.location, NSNotFound)
            let selected = try XCTUnwrap(page.selection(for: name)?.bounds(for: page))
            let expected = preview.normalizedBounds(for: selected)
            let bounds = try XCTUnwrap(bitmap.green)
            let selectionInPixels = pixelRect(expected, in: bitmap).insetBy(dx: -2, dy: -2)
            XCTAssertTrue(selectionInPixels.contains(bounds),
                          "Rendered glyphs \(bounds) must fit their native PDFKit selection rectangle \(selectionInPixels)")
        }
    }

    @MainActor func testRotatedAndTooThinPageDoNotPretendToHaveRenderableSelectionCoordinates() throws {
        let bounds = CGRect(x: 0, y: 0, width: 590, height: 820)
        let fixture = try makePDF(media: bounds, crop: bounds)
        let page = try XCTUnwrap(fixture.document.page(at: 0))
        page.rotation = 90
        XCTAssertNil(PDFPageInspectionPreview.render(page))
        let sliver = CGRect(x: 0, y: 0, width: 6_000, height: 1)
        let second = try makePDF(media: sliver, crop: sliver)
        XCTAssertNil(PDFPageInspectionPreview.render(try XCTUnwrap(second.document.page(at: 0))))
    }

    private func assertPixelRect(_ actual: CGRect?, matches normalized: CGRect, in bitmap: Pixels) throws {
        let expected = pixelRect(normalized, in: bitmap)
        let actual = try XCTUnwrap(actual)
        for (observed, target) in zip([actual.minX,actual.minY,actual.maxX,actual.maxY],
                                     [expected.minX,expected.minY,expected.maxX,expected.maxY]) {
            XCTAssertEqual(observed, target, accuracy: 2,
                           "Observed \(actual), expected source projection \(expected)")
        }
    }

    private func pixelRect(_ rect: CGRect, in pixels: Pixels) -> CGRect {
        CGRect(x: rect.minX * CGFloat(pixels.width), y: rect.minY * CGFloat(pixels.height),
               width: rect.width * CGFloat(pixels.width), height: rect.height * CGFloat(pixels.height))
    }

    private struct Pixels {
        let width: Int
        let height: Int
        let red: CGRect?
        let blue: CGRect?
        let green: CGRect?
        let outsideGreenPixels: Int
    }

    private func pixels(_ data: Data) throws -> Pixels {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let width = image.width, height = image.height
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                               bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let raw = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: context.bytesPerRow * height)
        var minX = [width, width, width], maxX = [-1, -1, -1]
        var minY = [height, height, height], maxY = [-1, -1, -1]
        var outside = 0
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * context.bytesPerRow + x * 4
                let (r,g,b) = (raw[offset], raw[offset+1], raw[offset+2])
                if r < 35 && g > 175 && b > 175 { outside += 1 }
                let classID = r > 175 && g < 45 && b < 45 ? 0
                    : b > 175 && r < 45 && g < 45 ? 1
                    : g > 100 && r < 45 && b < 45 ? 2 : -1
                if classID >= 0 {
                    minX[classID] = min(x, minX[classID]); maxX[classID] = max(x, maxX[classID])
                    minY[classID] = min(y, minY[classID]); maxY[classID] = max(y, maxY[classID])
                }
            }
        }
        func bounds(_ i: Int) -> CGRect? {
            guard maxX[i] >= 0 else { return nil }
            return CGRect(x: minX[i], y: minY[i], width: maxX[i]-minX[i]+1, height: maxY[i]-minY[i]+1)
        }
        return Pixels(width: width, height: height, red: bounds(0), blue: bounds(1), green: bounds(2),
                      outsideGreenPixels: outside)
    }

    private func makePDF(media: CGRect, crop: CGRect) throws -> (document: PDFDocument, red: CGRect, blue: CGRect) {
        let bytes = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: bytes))
        var mediaBox = media, cropBox = crop
        let pdf = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        pdf.beginPDFPage([kCGPDFContextCropBox as String: Data(bytes: &cropBox, count: MemoryLayout<CGRect>.size)] as CFDictionary)
        let red = CGRect(x: crop.minX + crop.width * 0.12, y: crop.minY + crop.height * 0.69,
                         width: crop.width * 0.15, height: crop.height * 0.095)
        let blue = CGRect(x: crop.minX + crop.width * 0.69, y: crop.minY + crop.height * 0.14,
                          width: crop.width * 0.10, height: crop.height * 0.12)
        let cyan = CGRect(x: crop.minX - 32, y: crop.minY + 60, width: 20, height: 35)
        pdf.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); pdf.fill(red)
        pdf.setFillColor(red: 0, green: 0, blue: 1, alpha: 1); pdf.fill(blue)
        pdf.setFillColor(red: 0, green: 1, blue: 1, alpha: 1); pdf.fill(cyan)
        let font = CTFontCreateWithName("Helvetica" as CFString, 23, nil)
        let glyphs = NSAttributedString(string: "ALPHA", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0.7, blue: 0, alpha: 1)
        ])
        pdf.textPosition = CGPoint(x: crop.minX + crop.width * 0.43, y: crop.minY + crop.height * 0.46)
        CTLineDraw(CTLineCreateWithAttributedString(glyphs), pdf)
        pdf.endPDFPage()
        pdf.closePDF()
        return (try XCTUnwrap(PDFDocument(data: bytes as Data)), red, blue)
    }
}
