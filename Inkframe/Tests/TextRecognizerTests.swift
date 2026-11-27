import XCTest
import CoreText
@testable import Inkframe

final class TextRecognizerTests: XCTestCase {
    /// Copy text pastes what the user sees, in order and once: a full-screen selection is read in overlapping
    /// tiles, so a line inside the overlap band is recognized by two tiles and must come out a single time.
    func testFullScreenTextComesOutInReadingOrderOnce() throws {
        let width = 5120, height = 2880
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 44, nil)
        func draw(_ text: String, x: CGFloat, y: CGFloat) {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1),
            ]))
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
        }
        // Rows split at y 1440 with a 115 px overlap each side; the middle line sits inside both row tiles.
        draw("Alpha bravo charlie", x: 300, y: 2000)
        draw("Delta echo foxtrot", x: 300, y: 1430)
        draw("Golf hotel india", x: 300, y: 800)
        let image = try XCTUnwrap(context.makeImage())

        let text = try TextRecognizer.lines(in: image, languageCorrection: true).compactMap(\.candidates.first)
        XCTAssertEqual(text, ["Alpha bravo charlie", "Delta echo foxtrot", "Golf hotel india"])
    }
}
