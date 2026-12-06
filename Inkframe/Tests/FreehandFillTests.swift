import XCTest
@testable import Inkframe

final class FreehandFillTests: XCTestCase {
    private let triangle = [NSPoint(x: 10, y: 10), NSPoint(x: 90, y: 10), NSPoint(x: 50, y: 80)]
    private let centroid = NSPoint(x: 50, y: 33)

    /// Filled shape paints the area it encloses translucently; the plain pencil must still leave it empty.
    func testFilledShapePaintsItsInsideAndPencilDoesNot() throws {
        XCTAssertEqual(try alpha(at: centroid, filled: true), 0.3, accuracy: 0.03)
        XCTAssertEqual(try alpha(at: NSPoint(x: 90, y: 80), filled: true), 0, "painted outside the shape")
        XCTAssertEqual(try alpha(at: centroid, filled: false), 0, "pencil started filling")
    }

    /// The Move tool grabs a filled shape from anywhere inside it, as it does a filled rectangle.
    func testFilledShapeIsGrabbedFromInside() {
        XCTAssertTrue(annotation(filled: true).hitTest(point: centroid))
        XCTAssertFalse(annotation(filled: false).hitTest(point: centroid))
    }

    private func annotation(filled: Bool) -> Annotation {
        let a = Annotation(toolType: .freehand, color: NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), lineWidth: 2)
        a.points = triangle
        a.isFilled = filled
        return a
    }

    private func alpha(at point: NSPoint, filled: Bool) throws -> CGFloat {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        annotation(filled: filled).draw(in: context, viewBounds: NSRect(x: 0, y: 0, width: 100, height: 100))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        // CG bitmaps store y = 0 in the last row.
        let offset = ((99 - Int(point.y)) * 100 + Int(point.x)) * 4
        return CGFloat(data[offset + 3]) / 255
    }
}
