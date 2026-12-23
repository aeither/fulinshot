import Foundation
import CoreGraphics

// App-only entry points. VisionOCR.swift is also compiled into the OCR service,
// which must not know about the client that talks to it.
extension VisionOCR {

    /// All consumers share the same recovery path, including geometry-based tools.
    /// Pass `includeCharacterBoxes` when the caller needs `boundingBox(for:)`
    /// on substrings (PII redaction); it costs one Vision lookup per character.
    nonisolated static func performTextRecognition(
        cgImage: CGImage,
        includeCharacterBoxes: Bool = false,
        completionHandler: @escaping ([OCRTextObservation], Error?) -> Void
    ) {
        OCRServiceClient.shared.recognize(cgImage: cgImage, includeCharacterBoxes: includeCharacterBoxes) { lines, error, _ in
            completionHandler(lines, error)
        }
    }

    /// Text and QR detection run side by side; QR detection is cheap but was
    /// serialized behind the (possibly long) text request.
    nonisolated static func performTextAndQRCodeRecognition(
        cgImage: CGImage,
        completionHandler: @escaping (OCRScanResult) -> Void
    ) {
        final class Join: @unchecked Sendable {
            let lock = NSLock()
            var text: ([OCRTextObservation], Error?, OCRRefinement?)?
            var qr: [QRCodePayload]?
            var done = false
        }
        let join = Join()
        func finishIfDone() {
            join.lock.lock()
            guard !join.done, let text = join.text, let qr = join.qr else { join.lock.unlock(); return }
            join.done = true
            join.lock.unlock()
            let joined = text.0.map(\.text).joined(separator: "\n")
            let hasText = !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            // An error only matters when it left the user with nothing.
            let message = (hasText || !qr.isEmpty) ? nil : text.1?.localizedDescription
            completionHandler(OCRScanResult(text: joined, qrCodes: qr, errorMessage: message, refinement: text.2))
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let qr = detectQRCodes(cgImage: cgImage)
            join.lock.lock(); join.qr = qr; join.lock.unlock()
            finishIfDone()
        }
        let refinement = OCRRefinement()
        OCRServiceClient.shared.recognize(cgImage: cgImage, refined: { observations in
            refinement.finish(observations.map { $0.map(\.text).joined(separator: "\n") })
        }) { observations, error, route in
            // A backup model answered and no accurate text will follow.
            let backup = error == nil && route != .service && route != .inProcess
            if backup && route != .quickBeforeAccurate { refinement.finish(nil) }
            join.lock.lock()
            join.text = (observations, error, backup ? refinement : nil)
            join.lock.unlock()
            finishIfDone()
        }
    }
}
