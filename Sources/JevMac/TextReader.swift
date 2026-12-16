import CoreGraphics
import Foundation
import JevCore
import Vision

/// Apple's on-device text recognition over one stored frame.
public enum TextReader {
    /// - Parameters:
    ///   - region: the part to read, in accessibility coordinates; nil reads the whole frame.
    ///   - display: what the image shows, in the same coordinates.
    public static func read(_ image: CGImage, display: Frame, region: Frame? = nil, accurate: Bool = false) throws -> [TextLine] {
        let area = region.map { AXWalker.intersect($0, display) } ?? display
        guard area.width >= 8, area.height >= 8, display.width > 0, display.height > 0 else { return [] }
        // Vision keeps large buffers alive until the pool drains.
        return try autoreleasepool {
            let sx = Double(image.width) / display.width, sy = Double(image.height) / display.height
            let crop = CGRect(x: (area.x - display.x) * sx, y: (area.y - display.y) * sy, width: area.width * sx, height: area.height * sy).integral
            guard let part = image.cropping(to: crop) else { return [] }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = accurate ? .accurate : .fast
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: part).perform([request])
            return (request.results ?? []).compactMap { found in
                guard let best = found.topCandidates(1).first else { return nil }
                let b = found.boundingBox      // 0...1, origin at the bottom left
                return TextLine(text: AXWalker.clean(best.string), confidence: Double(best.confidence),
                                frame: Frame(x: area.x + b.minX * area.width, y: area.y + (1 - b.maxY) * area.height,
                                             width: b.width * area.width, height: b.height * area.height))
            }
        }
    }
}
