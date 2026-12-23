import Foundation
import CoreGraphics

// Shared by the app and the macshotOCR XPC service (see the "fulinshot" folder
// exception for the macshotOCR target). Keep it free of AppKit and app state.
//
// Why a separate process: on macOS 27, Vision's accurate text recognition can
// get stuck inside the process for good. The call never returns, cancel() is
// ignored, and every later request queues behind it (FB25403069). Only a new
// process recovers, so accurate OCR runs in a service that can be replaced.

/// The XPC interface. Requests and responses are JSON so both sides can evolve
/// without NSSecureCoding classes; pixels travel separately as raw RGBA8.
@objc package nonisolated protocol OCRServiceProtocol {
    func recognize(_ request: Data, pixels: Data, reply: @escaping (Data?, String?) -> Void)
    /// The service's process ID. Used by the probe to prove a replacement.
    func processIdentifier(reply: @escaping (Int32) -> Void)
}

package nonisolated struct OCRServiceRequest: Codable, Sendable {
    package var width: Int
    package var height: Int
    package var bytesPerRow: Int
    package var accurate: Bool
    package var preferredLanguages: [String]
    /// Per-character boxes let the app compute substring boxes (PII redaction)
    /// without a live Vision object.
    package var includeCharacterBoxes: Bool
    /// The service ends itself if one request runs longer than this. Long
    /// enough for a cold model compile (44-66 s observed on macOS 27).
    package var hardDeadline: TimeInterval
    /// Use Vision's previous accurate model (see `QuickOCRClient`).
    package var quickModel: Bool
    /// Run at background priority. The system then compiles a missing model in
    /// a separate compiler, and a quick model that needs compiling at the same
    /// time doesn't queue behind it (45 s measured).
    package var background: Bool
    /// Fault injection, honored only in builds with OCR_FAULT_INJECTION.
    package var debugBehavior: String?

    package init(width: Int, height: Int, bytesPerRow: Int, accurate: Bool, preferredLanguages: [String],
                 includeCharacterBoxes: Bool, hardDeadline: TimeInterval,
                 quickModel: Bool = false, background: Bool = false, debugBehavior: String? = nil) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.accurate = accurate
        self.preferredLanguages = preferredLanguages
        self.includeCharacterBoxes = includeCharacterBoxes
        self.hardDeadline = hardDeadline
        self.quickModel = quickModel
        self.background = background
        self.debugBehavior = debugBehavior
    }
}

package nonisolated struct OCRServiceLine: Codable, Sendable {
    package var text: String
    /// Normalized, bottom-left origin, as Vision reports it.
    package var boundingBox: CGRect
    /// One entry per Character of `text`; nil for whitespace or when Vision
    /// has no box. Empty when not requested.
    package var characterBoxes: [CGRect?]

    package init(text: String, boundingBox: CGRect, characterBoxes: [CGRect?]) {
        self.text = text
        self.boundingBox = boundingBox
        self.characterBoxes = characterBoxes
    }
}

package nonisolated struct OCRServiceResponse: Codable, Sendable {
    package var lines: [OCRServiceLine]

    package init(lines: [OCRServiceLine]) { self.lines = lines }

    package init(_ observations: [OCRTextObservation], includeCharacterBoxes: Bool) {
        lines = observations.map { observation in
            OCRServiceLine(
                text: observation.text,
                boundingBox: observation.boundingBox,
                characterBoxes: includeCharacterBoxes
                    ? OCRCharacterBoxes.compute(text: observation.text) { observation.boundingBox(for: $0) }
                    : [])
        }
    }

    package var observations: [OCRTextObservation] {
        lines.map { line in
            OCRTextObservation(text: line.text, boundingBox: line.boundingBox, substringBounds: { range in
                OCRCharacterBoxes.union(text: line.text, boxes: line.characterBoxes, range: range)
            })
        }
    }
}

package nonisolated enum OCRServicePixels {
    /// Longest side sent to the service. Vision works on a downscaled copy
    /// anyway; a 5K Retina selection is ~59 MB of RGBA that only costs time to
    /// copy and send. Boxes are normalized, so scaling doesn't affect them.
    package static let maxDimension = 3200

    /// UI-text crops smaller than this (longest side, pixels) are upscaled
    /// before packing. Full-screen / large selections are left alone so OCR
    /// stays as fast as today. Measured: 2× on a ~400px crop helps accuracy
    /// with little cost; 2× on a 1920px image multiplies Vision work ~4×.
    package static let upscaleBelow = 720
    package static let upscaleFactor = 2.0

    /// Scale factor applied before packing: 2× for small crops, otherwise 1×
    /// then clamp to `maxDimension`.
    package static func recognitionScale(forImageWidth width: Int, height: Int,
                                         upscaleBelow: Int = OCRServicePixels.upscaleBelow,
                                         upscaleFactor: Double = OCRServicePixels.upscaleFactor,
                                         maxDimension: Int = OCRServicePixels.maxDimension) -> Double {
        let longest = max(width, height)
        guard longest > 0 else { return 1 }
        var scale = longest < upscaleBelow ? upscaleFactor : 1.0
        let after = Double(longest) * scale
        if after > Double(maxDimension) {
            scale *= Double(maxDimension) / after
        }
        return scale
    }

    /// Draws `image` into a tightly packed sRGB RGBA8 buffer. Small crops are
    /// upscaled; large images are only shrunk to `maxDimension`.
    package static func pack(_ image: CGImage, maxDimension: Int = OCRServicePixels.maxDimension)
        -> (data: Data, width: Int, height: Int, bytesPerRow: Int)? {
        guard image.width > 0, image.height > 0 else { return nil }
        let scale = recognitionScale(forImageWidth: image.width, height: image.height,
                                     maxDimension: maxDimension)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        let bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: bytesPerRow, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (data, width, height, bytesPerRow) : nil
    }

    /// Rebuilds the image on the service side. Rejects inconsistent geometry.
    package static func unpack(_ data: Data, width: Int, height: Int, bytesPerRow: Int) -> CGImage? {
        guard width > 0, height > 0, bytesPerRow >= width * 4,
              height <= Int.max / bytesPerRow, data.count >= bytesPerRow * height,
              let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

package nonisolated enum OCRCharacterBoxes {
    /// Boxes for each Character of `text`. Whitespace is skipped on purpose:
    /// Vision returns a box spanning to the image edge for a space.
    package static func compute(text: String, box: (Range<String.Index>) -> CGRect?) -> [CGRect?] {
        var result: [CGRect?] = []
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            result.append(text[index].isWhitespace ? nil : box(index..<next))
            index = next
        }
        return result
    }

    /// The union of the character boxes covering `range`, or nil if none has a box.
    package static func union(text: String, boxes: [CGRect?], range: Range<String.Index>) -> CGRect? {
        guard !boxes.isEmpty,
              range.lowerBound >= text.startIndex, range.upperBound <= text.endIndex else { return nil }
        let start = text.distance(from: text.startIndex, to: range.lowerBound)
        let end = text.distance(from: text.startIndex, to: range.upperBound)
        guard start < end, end <= boxes.count else { return nil }
        var result: CGRect?
        for box in boxes[start..<end] {
            guard let box else { continue }
            result = result?.union(box) ?? box
        }
        return result
    }
}
