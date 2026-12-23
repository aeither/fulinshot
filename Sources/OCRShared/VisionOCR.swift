@preconcurrency import Vision

package struct QRCodePayload: Equatable, Sendable {
    package let value: String

    package init(value: String) { self.value = value }

    package var url: URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }
}

/// Delivers the accurate text after a quick answer was already shown. Finishes
/// once: with the text, or with nil when the accurate model never answered.
package final class OCRRefinement: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: String??
    private var handlers: [(String?) -> Void] = []

    package init() {}

    /// Runs `handler` on the main queue, also when the outcome is already in.
    package func onFinish(_ handler: @escaping (String?) -> Void) {
        lock.lock()
        let known = outcome
        if known == nil { handlers.append(handler) }
        lock.unlock()
        if let known { DispatchQueue.main.async { handler(known) } }
    }

    package func finish(_ text: String?) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = .some(text)
        let callbacks = handlers
        handlers = []
        lock.unlock()
        for callback in callbacks { DispatchQueue.main.async { callback(text) } }
    }
}

package struct OCRScanResult: Sendable {
    package let text: String
    package let qrCodes: [QRCodePayload]
    /// Why recognition produced nothing (hard deadline, engine unavailable),
    /// as opposed to "there is no text in the image". Shown to the user.
    package let errorMessage: String?
    /// Set when `text` came from the quick model: it can lack Vietnamese tone
    /// marks, and the accurate text follows here.
    package let refinement: OCRRefinement?

    package init(text: String, qrCodes: [QRCodePayload], errorMessage: String? = nil,
                 refinement: OCRRefinement? = nil) {
        self.text = text
        self.qrCodes = qrCodes
        self.errorMessage = errorMessage
        self.refinement = refinement
    }

    package var copyText: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return text }
        return qrCodes.map(\.value).joined(separator: "\n")
    }
}

// Compiled into both the app and the macshotOCR XPC service. The entry points
// that choose between them (performTextRecognition and friends) are app-only,
// in VisionOCR+Routing.swift.
package enum VisionOCR {

    /// The pre-service recovery path: accurate, then fast, in this process.
    /// Used when the OCR service isn't embedded (unit tests) or can't launch.
    package nonisolated static func performTextRecognitionInProcess(
        cgImage: CGImage,
        completionHandler: @escaping ([OCRTextObservation], Error?) -> Void
    ) {
        OCRRecognitionSession(timeout: 10, startAttempt: { level, completion in
            startTextRecognition(cgImage: cgImage, recognitionLevel: level, completion: completion)
        }, completion: completionHandler).start()
    }

    /// Starts exactly one attempt. Cancellation is best effort: the session's
    /// deadline does not wait for Vision to acknowledge it or finish compiling.
    package nonisolated static func startTextRecognition(
        cgImage: CGImage,
        recognitionLevel: VNRequestTextRecognitionLevel,
        preferredLanguages: [String] = userLanguages(),
        priority: TaskPriority = .userInitiated,
        completion: @escaping (Result<[OCRTextObservation], Error>) -> Void
    ) -> () -> Void {
        let task = Task.detached(priority: priority) {
            do {
                var request = RecognizeTextRequest()
                request.recognitionLevel = recognitionLevel == .accurate ? .accurate : .fast
                request.usesLanguageCorrection = true
                // Keep detection on: with it off, Vietnamese diacritics were
                // sometimes dropped even with vi-VT in the list (measured).
                request.automaticallyDetectsLanguage = true
                let supported = request.supportedRecognitionLanguages
                let languages = recognitionLanguages(
                    preferred: preferredLanguages,
                    supported: supported.map(\.maximalIdentifier))
                if !languages.isEmpty {
                    // Hand Vision the exact Locale.Language values it reports.
                    request.recognitionLanguages = languages.compactMap { id in
                        supported.first { $0.maximalIdentifier == id }
                    }
                }
                let observations = try await request.perform(on: cgImage)
                let lines = observations.compactMap { observation -> OCRTextObservation? in
                    guard let candidate = observation.topCandidates(1).first else { return nil }
                    return OCRTextObservation(text: candidate.string,
                        boundingBox: observation.boundingBox.cgRect,
                        substringBounds: { candidate.boundingBox(for: $0)?.boundingBox.cgRect })
                }
                completion(.success(lines))
            } catch {
                completion(.failure(error))
            }
        }
        return { task.cancel() }
    }

    /// The previous accurate model: compiles in about 2 s instead of a minute.
    package nonisolated static let quickRevision = 2  // VNRecognizeTextRequestRevision2, deprecated by name only

    /// Synchronous legacy-API recognition on the calling thread. The app's
    /// fast fallback uses it on its own serial queue, so a slow request never
    /// occupies a Swift concurrency thread.
    package nonisolated static func recognizeWithLegacyAPI(
        cgImage: CGImage,
        recognitionLevel: VNRequestTextRecognitionLevel,
        revision: Int? = nil,
        preferredLanguages: [String]
    ) -> Result<[OCRTextObservation], Error> {
        performLegacy(makeLegacyRequest(recognitionLevel: recognitionLevel, revision: revision,
                                        preferredLanguages: preferredLanguages),
                      cgImage: cgImage)
    }

    nonisolated private static func makeLegacyRequest(
        recognitionLevel: VNRequestTextRecognitionLevel,
        revision: Int?,
        preferredLanguages: [String]
    ) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        if let revision { request.revision = revision }
        request.recognitionLevel = recognitionLevel
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        // The fast model only reads Latin scripts; non-Latin entries are
        // simply ignored by it.
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        let languages = recognitionLanguages(preferred: preferredLanguages, supported: supported)
        if !languages.isEmpty { request.recognitionLanguages = languages }
        return request
    }

    nonisolated private static func performLegacy(_ request: VNRecognizeTextRequest,
                                                  cgImage: CGImage) -> Result<[OCRTextObservation], Error> {
        do {
            try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
            let lines = (request.results ?? []).compactMap { observation -> OCRTextObservation? in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                return OCRTextObservation(text: candidate.string,
                    boundingBox: observation.boundingBox,
                    substringBounds: { (try? candidate.boundingBox(for: $0))?.boundingBox })
            }
            return .success(lines)
        } catch {
            return .failure(error)
        }
    }

    /// THE recognition language list. Change it here and nowhere else.
    ///
    /// Owner reads Simplified and Traditional Chinese, Vietnamese and English,
    /// and this Mac's system language is only en-US, so system-derived lists
    /// ended up empty (English-only Vision). Order is Vision's priority order.
    /// Measured on a mixed zh-Hans / zh-Hant / vi / en sample, every ordering
    /// read identically with automatic detection on; Chinese first is kept
    /// because Han text is what an English-first list mislabels on mixed lines
    /// (#462), while Latin text is covered by the later vi and en entries.
    package nonisolated static let recognitionLanguageIdentifiers = ["zh-Hans", "zh-Hant", "vi-VT", "en-US"]

    package nonisolated static func userLanguages() -> [String] {
        recognitionLanguageIdentifiers
    }

    /// Resolves each wanted identifier to what Vision reports as supported
    /// (same language and script; exact region preferred), keeping order.
    /// Identifiers Vision doesn't know are skipped. Empty means "use Vision's
    /// default".
    package nonisolated static func recognitionLanguages(preferred: [String], supported: [String]) -> [String] {
        struct Key: Equatable { let language: String; let script: String?; let region: String? }
        func key(_ identifier: String) -> Key? {
            let language = Locale.Language(identifier: identifier.replacingOccurrences(of: "_", with: "-"))
            let maximal = Locale.Language(identifier: language.maximalIdentifier)
            guard let code = maximal.languageCode?.identifier else { return nil }
            return Key(language: code, script: maximal.script?.identifier, region: maximal.region?.identifier)
        }
        let candidates = supported.compactMap { id in key(id).map { (id, $0) } }
        var result: [String] = []
        for identifier in preferred {
            guard let wanted = key(identifier) else { continue }
            let sameScript = candidates.filter { $0.1.language == wanted.language && $0.1.script == wanted.script }
            guard let match = sameScript.first(where: { $0.1.region == wanted.region }) ?? sameScript.first,
                  !result.contains(match.0) else { continue }
            result.append(match.0)
        }
        return result
    }

    package nonisolated static func detectQRCodes(cgImage: CGImage) -> [QRCodePayload] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr, .microQR]

        do {
            try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
        } catch {
            return []
        }

        var seen = Set<String>()
        return (request.results ?? []).compactMap { observation -> QRCodePayload? in
            guard observation.symbology == .qr || observation.symbology == .microQR,
                  let value = observation.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty,
                  seen.insert(value).inserted else {
                return nil
            }
            return QRCodePayload(value: value)
        }
    }

}

/// Normalized bottom-left geometry from either Vision API. Keep substring boxes
/// for PII redaction, which must not lose precision during the API migration.
package struct OCRTextObservation: @unchecked Sendable {
    package let text: String
    package let boundingBox: CGRect
    nonisolated(unsafe) private let substringBounds: (Range<String.Index>) -> CGRect?

    package nonisolated init(text: String, boundingBox: CGRect,
                     substringBounds: @escaping (Range<String.Index>) -> CGRect? = { _ in nil }) {
        self.text = text
        self.boundingBox = boundingBox
        self.substringBounds = substringBounds
    }

    package nonisolated func boundingBox(for range: Range<String.Index>) -> CGRect? {
        substringBounds(range)
    }
}

/// Serializes deadlines and results so an abandoned attempt can never complete
/// the caller twice or replace the fast retry's result. A task group would wait
/// for an uncooperative Vision task at scope exit, defeating the timeout.
package final class OCRRecognitionSession: @unchecked Sendable {
    package typealias AttemptCompletion = (Result<[OCRTextObservation], Error>) -> Void
    package typealias StartAttempt = (VNRequestTextRecognitionLevel, @escaping AttemptCompletion) -> () -> Void

    package enum Failure: LocalizedError {
        case timedOut
        package var errorDescription: String? { "Text recognition timed out. Please try again." }
    }

    private let queue = DispatchQueue(label: "com.fulinlabs.fulinshot.ocr", qos: .userInitiated)
    private let timeout: TimeInterval
    nonisolated(unsafe) private let startAttempt: StartAttempt
    nonisolated(unsafe) private var completion: (([OCRTextObservation], Error?) -> Void)?
    nonisolated(unsafe) private var generation = 0
    nonisolated(unsafe) private var deadline: DispatchSourceTimer?
    nonisolated(unsafe) private var cancelAttempt: (() -> Void)?

    package nonisolated init(timeout: TimeInterval, startAttempt: @escaping StartAttempt,
         completion: @escaping ([OCRTextObservation], Error?) -> Void) {
        self.timeout = timeout
        self.startAttempt = startAttempt
        self.completion = completion
    }

    package nonisolated func start() {
        queue.async { self.begin(level: .accurate) }
    }

    nonisolated private func begin(level: VNRequestTextRecognitionLevel) {
        generation += 1
        let attempt = generation
        // The deadline owns the session until the attempt settles, even when
        // a broken engine never calls its completion. Worker callbacks are weak.
        let deadline = DispatchSource.makeTimerSource(queue: queue)
        deadline.schedule(deadline: .now() + timeout)
        deadline.setEventHandler {
            self.receive(.failure(Failure.timedOut), attempt: attempt, level: level)
        }
        self.deadline = deadline
        deadline.resume()
        cancelAttempt = startAttempt(level) { [weak self] result in
            guard let self else { return }
            self.queue.async { self.receive(result, attempt: attempt, level: level) }
        }
    }

    nonisolated private func receive(_ result: Result<[OCRTextObservation], Error>,
                         attempt: Int, level: VNRequestTextRecognitionLevel) {
        guard completion != nil, attempt == generation else { return }
        generation += 1 // Discard late results even while the next attempt starts.
        // Release the timer's ownership immediately, including captured pixels.
        deadline?.setEventHandler {}
        deadline?.cancel()
        deadline = nil
        let cancellation = cancelAttempt
        cancelAttempt = nil

        if case .failure(let error) = result, error is Failure { cancellation?() }
        switch result {
        case .success(let observations):
            if level == .accurate,
               !observations.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                begin(level: .fast)
            } else {
                finish(observations, error: nil)
            }
        case .failure(let error):
            if level == .accurate {
                begin(level: .fast)
            } else {
                finish([], error: error)
            }
        }
    }

    nonisolated private func finish(_ observations: [OCRTextObservation], error: Error?) {
        let callback = completion
        completion = nil
        // Consumer work (QR detection, annotation rendering) cannot block deadlines.
        DispatchQueue.global(qos: .userInitiated).async { callback?(observations, error) }
    }
}
