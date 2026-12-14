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
            var text: ([OCRTextObservation], Error?)?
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
            completionHandler(OCRScanResult(text: joined, qrCodes: qr, errorMessage: message))
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let qr = detectQRCodes(cgImage: cgImage)
            join.lock.lock(); join.qr = qr; join.lock.unlock()
            finishIfDone()
        }
        performTextRecognition(cgImage: cgImage) { observations, error in
            join.lock.lock(); join.text = (observations, error); join.lock.unlock()
            finishIfDone()
        }
    }
}
