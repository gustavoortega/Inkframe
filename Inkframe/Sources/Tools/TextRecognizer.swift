import CoreGraphics
import Vision

/// On-device text recognition shared by auto-redact and copy text.
enum TextRecognizer {
    struct Line {
        /// Normalized to the whole image, bottom-left origin.
        let box: CGRect
        /// Top three readings, best first.
        let candidates: [String]
    }

    /// Vision downsamples large images and drops small text, so a full-screen capture is read in tiles of about this size.
    private static let tileSide: CGFloat = 1600
    /// Overlap per side, as a fraction of the image, so a line cut by a tile border is whole in the neighbour.
    private static let tileOverlap: CGFloat = 0.04

    /// Recognized lines in reading order: top to bottom, then left to right.
    static func lines(in image: CGImage, languageCorrection: Bool) throws -> [Line] {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        var found: [Line] = []
        for tile in tiles(width: CGFloat(image.width), height: CGFloat(image.height)) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = languageCorrection
            request.regionOfInterest = tile
            try handler.perform([request])
            for observation in request.results ?? [] {
                let candidates = observation.topCandidates(3).map(\.string)
                guard let best = candidates.first else { continue }
                // Boxes are normalized to the region of interest, not the whole image.
                let b = observation.boundingBox
                let box = CGRect(x: tile.minX + b.minX * tile.width, y: tile.minY + b.minY * tile.height,
                                 width: b.width * tile.width, height: b.height * tile.height)
                // Overlapping tiles read the same line twice.
                if found.contains(where: { $0.candidates.first == best && overlap($0.box, box) > 0.5 }) { continue }
                found.append(Line(box: box, candidates: candidates))
            }
        }
        return found.sorted { a, b in
            // Same row when the vertical centres are within half a line height.
            if abs(a.box.midY - b.box.midY) > min(a.box.height, b.box.height) / 2 { return a.box.midY > b.box.midY }
            return a.box.minX < b.box.minX
        }
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let inter = i.width * i.height
        return inter / (a.width * a.height + b.width * b.height - inter)
    }

    /// Normalized regions of interest covering the image.
    private static func tiles(width: CGFloat, height: CGFloat) -> [CGRect] {
        let columns = max(1, Int((width / tileSide).rounded(.up)))
        let rows = max(1, Int((height / tileSide).rounded(.up)))
        var result: [CGRect] = []
        for column in 0..<columns {
            for row in 0..<rows {
                let minX = max(0, CGFloat(column) / CGFloat(columns) - tileOverlap)
                let maxX = min(1, CGFloat(column + 1) / CGFloat(columns) + tileOverlap)
                let minY = max(0, CGFloat(row) / CGFloat(rows) - tileOverlap)
                let maxY = min(1, CGFloat(row + 1) / CGFloat(rows) + tileOverlap)
                result.append(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
            }
        }
        return result
    }
}
