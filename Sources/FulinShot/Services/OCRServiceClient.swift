import Foundation
import CoreText
@preconcurrency import Vision

/// Sends text recognition to the macshotOCR XPC service and keeps the app
/// responsive when it gets stuck.
///
/// On macOS 27 an accurate Vision request can block forever, ignore cancel(),
/// and make every later request in the same process queue behind it
/// (FB25403069). A timeout alone only hides that: the app stays poisoned until
/// it is relaunched. So accurate recognition runs in a separate process:
///
/// - The app prewarms the service at launch (`prewarm()`) so the model compile
///   (44-66 s cold on macOS 27) happens before the first real request.
/// - Each request gets `softTimeout` to answer. If it doesn't, the in-process
///   fast model is tried. The fast model only reads Latin scripts, so its
///   answer is used only when it found plausible text; otherwise the request
///   keeps waiting for the accurate model. Further requests go straight to the
///   fast model while the service is busy.
/// - The service keeps working for up to `hardDeadline`, then ends itself if
///   stuck, and the caller gets an error rather than a spinner forever.
///   launchd starts a fresh process for the next request, and the client
///   re-warms it.
/// - An error, or no text where the fast model finds some, means the service
///   can't be trusted any more: the connection is dropped, the service exits,
///   and the next request starts a new one.
/// - Without the embedded service (unit tests) or if it can't launch, the
///   original in-process path runs instead.
nonisolated final class OCRServiceClient: @unchecked Sendable {

    enum Route: String, Sendable {
        /// The service answered.
        case service
        /// The service didn't answer in time; the fast model did.
        case fastAfterTimeout
        /// An earlier request is still stuck in the service.
        case fastWhileServiceBusy
        /// The service returned an error or its process went away.
        case fastAfterServiceFailure
        /// The service found nothing but the fast model found text.
        case fastAfterEmptyResult
        /// A replaced service can't relaunch yet (launchd's respawn throttle).
        case fastWhileServiceRestarts
        /// No usable service: the original in-process accurate/fast session.
        case inProcess
        /// No usable service on macOS 27 or later, where an accurate request
        /// in this process can hang and take every later request with it:
        /// the fast model only.
        case fastWithoutService
    }

    struct Timing: Sendable {
        var softTimeout: TimeInterval = 25
        var hardDeadline: TimeInterval = 90
        var fastTimeout: TimeInterval = 10
        /// launchd won't relaunch a job until this long after its last launch.
        var relaunchThrottle: TimeInterval = 10
    }

    static let shared = OCRServiceClient(serviceName: embeddedServiceName())

    /// The service's bundle identifier, read from the app bundle so it follows
    /// whatever bundle ID the build variant gives it.
    static func embeddedServiceName(in bundle: Bundle = .main) -> String? {
        let url = bundle.bundleURL.appendingPathComponent("Contents/XPCServices/fulinshotOCR.xpc")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }

    let serviceName: String?

    private let queue = DispatchQueue(label: "com.fulinlabs.fulinshot.ocr-client", qos: .userInitiated)
    /// Fast fallback reads, one at a time, on a plain GCD thread.
    private let fastQueue = DispatchQueue(label: "com.fulinlabs.fulinshot.ocr-fast", qos: .userInitiated)

    // All state below is confined to `queue`.
    nonisolated(unsafe) private var timing = Timing()
    nonisolated(unsafe) private var connection: NSXPCConnection?
    nonisolated(unsafe) private var pending: [UInt64: Pending] = [:]
    nonisolated(unsafe) private var nextAttempt: UInt64 = 0
    /// A request outlived its soft timeout and the service hasn't answered since.
    nonisolated(unsafe) private var serviceBusy = false
    /// When the current service process was (approximately) launched: the
    /// first message after a new connection or after the process ended.
    nonisolated(unsafe) private var serviceLaunchedAt: Date?
    /// After a replacement, requests sent before this would wait for launchd.
    nonisolated(unsafe) private var relaunchAllowedAt: Date?
    /// Failures that came back before the soft timeout, with no answer since.
    /// Three in a row means the service can't run here; use the in-process path.
    nonisolated(unsafe) private var consecutiveQuickFailures = 0
    nonisolated(unsafe) private var disabled = false
    /// Bumped whenever this client drops its own connection. A request sent
    /// on an older connection fails because of that, not because the service
    /// can't run, so its failure must not count towards `disabled`.
    nonisolated(unsafe) private var connectionGeneration: UInt64 = 0
    /// Set when this client replaced the service. The first failure after
    /// that can be a request that reached the old process as it exited.
    nonisolated(unsafe) private var replacedSinceLastAnswer = false
    nonisolated(unsafe) private var rewarmScheduled = false
    /// Re-warms in a row without a healthy answer in between; caps a loop
    /// against a service that can't run.
    nonisolated(unsafe) private var consecutiveRewarms = 0
    #if OCR_FAULT_INJECTION
    nonisolated(unsafe) private var nextDebugBehavior: String?
    #endif

    private struct Pending {
        let image: CGImage
        let languages: [String]
        let finish: Finish
        /// False for the prewarm request: it never answers from the fast
        /// model and never marks the service busy.
        var fastAllowed = true
    }

    /// Reasons a result is an error rather than "no text".
    enum ClientError: LocalizedError {
        case unavailable
        var errorDescription: String? {
            "Accurate text recognition is unavailable right now (it is restarting). Please try again in a few seconds."
        }
    }

    /// Calls the caller's completion once, off the client queue.
    private final class Finish: @unchecked Sendable {
        private var completion: (([OCRTextObservation], Error?, Route) -> Void)?
        private let lock = NSLock()
        init(_ completion: @escaping ([OCRTextObservation], Error?, Route) -> Void) { self.completion = completion }
        func callAsFunction(_ lines: [OCRTextObservation], _ error: Error?, _ route: Route) {
            lock.lock()
            let callback = completion
            completion = nil
            lock.unlock()
            guard let callback else { return }
            DispatchQueue.global(qos: .userInitiated).async { callback(lines, error, route) }
        }
    }

    init(serviceName: String?) {
        self.serviceName = serviceName
    }

    func setTiming(_ timing: Timing) {
        queue.sync { self.timing = timing }
    }

    #if OCR_FAULT_INJECTION
    /// Probe hook: the next service request hangs, returns nothing, or fails.
    func injectNextServiceBehavior(_ behavior: String) {
        queue.sync { nextDebugBehavior = behavior }
    }
    #endif

    /// The current service process, for diagnostics and the probe.
    func serviceProcessIdentifier(_ completion: @escaping (Int32?) -> Void) {
        queue.async { [self] in
            guard let proxy = proxy(errorHandler: { _ in completion(nil) }) else { completion(nil); return }
            proxy.processIdentifier { completion($0) }
        }
    }

    func recognize(cgImage: CGImage,
                   preferredLanguages: [String] = VisionOCR.userLanguages(),
                   includeCharacterBoxes: Bool = false,
                   isPrewarm: Bool = false,
                   completion: @escaping ([OCRTextObservation], Error?, Route) -> Void) {
        let finish = Finish(completion)
        guard serviceName != nil else {
            if !isPrewarm { runInProcess(cgImage, finish: finish) }
            return
        }
        // Packing (and downscaling) a large capture takes a moment; keep it
        // off the client queue.
        DispatchQueue.global(qos: isPrewarm ? .utility : .userInitiated).async { [self] in
            let packed = OCRServicePixels.pack(cgImage)
            queue.async { [self] in
                start(image: cgImage, packed: packed, languages: preferredLanguages,
                      includeCharacterBoxes: includeCharacterBoxes, finish: finish, fastAllowed: !isPrewarm)
            }
        }
    }

    /// Loads the accurate model in the service before the first real request,
    /// with the same languages. Low priority and fire-and-forget.
    func prewarm() {
        guard serviceName != nil, let image = Self.makeWarmupImage() else { return }
        recognize(cgImage: image, isPrewarm: true) { _, _, _ in }
    }

    /// Mixed Chinese / Vietnamese / English text. A blank image may never wake
    /// the recognizer, so the warm-up image has to contain real text.
    nonisolated static func makeWarmupImage() -> CGImage? {
        let width = 640, height = 140
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("PingFang SC" as CFString, 30, nil)
        let lines = ["你好，世界 繁體中文 Hello", "Xin chào thế giới, tiếng Việt"]
        for (index, text) in lines.enumerated() {
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            context.textPosition = CGPoint(x: 16, y: CGFloat(height - 50 - index * 50))
            CTLineDraw(line, context)
        }
        return context.makeImage()
    }

    // MARK: - Request lifecycle (on `queue`)

    private func start(image: CGImage, packed: (data: Data, width: Int, height: Int, bytesPerRow: Int)?,
                       languages: [String], includeCharacterBoxes: Bool, finish: Finish, fastAllowed: Bool = true) {
        let waiting = Pending(image: image, languages: languages, finish: finish, fastAllowed: fastAllowed)
        if disabled || packed == nil {
            if fastAllowed { runWithoutService(image, languages: languages, finish: finish) }
            return
        }
        if serviceBusy {
            answerFromFast(waiting, route: .fastWhileServiceBusy)
            return
        }
        if let allowed = relaunchAllowedAt {
            if Date() < allowed {
                answerFromFast(waiting, route: .fastWhileServiceRestarts)
                return
            }
            relaunchAllowedAt = nil
        }

        nextAttempt &+= 1
        let attempt = nextAttempt
        var debugBehavior: String?
        #if OCR_FAULT_INJECTION
        debugBehavior = nextDebugBehavior
        nextDebugBehavior = nil
        #endif
        let request = OCRServiceRequest(width: packed!.width, height: packed!.height, bytesPerRow: packed!.bytesPerRow,
                                        accurate: true, preferredLanguages: languages,
                                        includeCharacterBoxes: includeCharacterBoxes,
                                        hardDeadline: timing.hardDeadline, debugBehavior: debugBehavior)
        let generation = connectionGeneration
        guard let requestData = try? JSONEncoder().encode(request),
              let proxy = proxy(errorHandler: { [weak self] error in
                  self?.queue.async { self?.serviceFailed(error, attempt: attempt, generation: generation) }
              }) else {
            if fastAllowed { runWithoutService(image, languages: languages, finish: finish) }
            return
        }

        pending[attempt] = waiting
        if serviceLaunchedAt == nil { serviceLaunchedAt = Date() }
        if fastAllowed {
            queue.asyncAfter(deadline: .now() + timing.softTimeout) { [weak self] in
                self?.softTimeoutExpired(attempt: attempt)
            }
        }
        // The service ends itself at hardDeadline; this is the caller's own
        // limit, so an answer or an error always arrives.
        queue.asyncAfter(deadline: .now() + timing.hardDeadline + 5) { [weak self] in
            self?.hardDeadlineExpired(attempt: attempt)
        }
        proxy.recognize(requestData, pixels: packed!.data) { [weak self] data, message in
            self?.queue.async { self?.serviceReplied(attempt: attempt, data: data, message: message) }
        }
    }

    private func serviceReplied(attempt: UInt64, data: Data?, message: String?) {
        // Any answer means the service is responsive again.
        serviceBusy = false
        consecutiveQuickFailures = 0
        replacedSinceLastAnswer = false
        guard let request = pending.removeValue(forKey: attempt) else { return } // already answered by fast

        guard message == nil, let data,
              let response = try? JSONDecoder().decode(OCRServiceResponse.self, from: data) else {
            replaceService(rewarm: request.fastAllowed)
            answerFromFast(request, route: .fastAfterServiceFailure)
            return
        }
        consecutiveRewarms = 0
        let lines = response.lines.map { line in
            OCRTextObservation(text: line.text, boundingBox: line.boundingBox, substringBounds: { range in
                OCRCharacterBoxes.union(text: line.text, boxes: line.characterBoxes, range: range)
            })
        }
        if Self.containsText(lines) || !request.fastAllowed || Self.needsAccurateScript(request.languages) {
            request.finish(lines, nil, .service)
            return
        }
        // Nothing found: either there's no text, or the accurate model has
        // failed silently (seen on macOS 27). Ask the fast model (Latin only).
        runFast(request.image, languages: request.languages) { [weak self] result, error in
            if Self.containsText(result) {
                self?.queue.async { self?.replaceService() }
                request.finish(result, nil, .fastAfterEmptyResult)
            } else {
                request.finish(lines, nil, .service)
            }
        }
    }

    private func softTimeoutExpired(attempt: UInt64) {
        guard let request = pending[attempt] else { return }
        // Owner's language list includes Chinese and Vietnamese. The fast model
        // can't read those; accepting its Latin-only answer would drop the CJK
        // on a mixed screen. Keep waiting for the accurate service.
        guard !Self.needsAccurateScript(request.languages) else { return }
        runFast(request.image, languages: request.languages) { [weak self] lines, _ in
            self?.queue.async {
                // The service may have answered while the fast model ran.
                guard let self, let request = self.pending[attempt] else { return }
                // The fast model reads only Latin scripts. Empty or garbled
                // output is no answer: keep waiting for the accurate model.
                guard Self.isPlausible(lines) else { return }
                self.pending.removeValue(forKey: attempt)
                self.serviceBusy = true
                request.finish(lines, nil, .fastAfterTimeout)
            }
        }
    }

    /// Nothing came back from the service in time and the fast model had no
    /// usable answer: stop waiting, restart the service, and say so.
    private func hardDeadlineExpired(attempt: UInt64) {
        guard let request = pending.removeValue(forKey: attempt) else { return }
        replaceService(rewarm: request.fastAllowed)
        request.finish([], OCRRecognitionSession.Failure.timedOut, .fastAfterTimeout)
    }

    /// Answers from the fast model after the accurate one failed or isn't
    /// available. Plausible text is returned; empty or garbled output is an
    /// error, because after a failure "no text" would be a guess. Skipped when
    /// the request needs Chinese/Vietnamese — the fast model can't read them.
    private func answerFromFast(_ request: Pending, route: Route) {
        guard request.fastAllowed else {
            request.finish([], ClientError.unavailable, route)
            return
        }
        if Self.needsAccurateScript(request.languages) {
            request.finish([], ClientError.unavailable, route)
            return
        }
        runFast(request.image, languages: request.languages) { lines, error in
            if Self.isPlausible(lines) {
                request.finish(lines, nil, route)
            } else {
                request.finish([], error ?? ClientError.unavailable, route)
            }
        }
    }

    /// The service process went away (crash, its own deadline, or replacement)
    /// or never launched.
    private func serviceFailed(_ error: Error, attempt: UInt64, generation: UInt64) {
        // This client dropped that connection itself (a replacement while
        // this request was still queued behind another): the current service
        // is not to blame, so neither its launch time nor the failure count
        // change.
        guard generation == connectionGeneration else {
            guard let request = pending.removeValue(forKey: attempt) else { return }
            answerFromFast(request, route: .fastAfterServiceFailure)
            return
        }
        serviceEnded()
        // A request already answered by the fast model (a hang that hit the
        // service's own deadline) is expected and doesn't count.
        guard let request = pending.removeValue(forKey: attempt) else { return }
        if replacedSinceLastAnswer {
            // Possibly sent to the replaced process as it exited.
            replacedSinceLastAnswer = false
        } else {
            consecutiveQuickFailures += 1
        }
        if consecutiveQuickFailures >= 3 {
            disabled = true
            dropConnection()
        }
        if disabled {
            if request.fastAllowed {
                runWithoutService(request.image, languages: request.languages, finish: request.finish)
            }
        } else {
            if request.fastAllowed { scheduleRewarm() }
            answerFromFast(request, route: .fastAfterServiceFailure)
        }
    }

    /// Drop the connection; the service exits when it notices, and the next
    /// request gets a new process.
    private func replaceService(rewarm: Bool = true) {
        dropConnection()
        replacedSinceLastAnswer = true
        serviceEnded()
        if rewarm { scheduleRewarm() }
    }

    /// A replaced service starts cold. Warm it once launchd will relaunch it,
    /// unless it keeps failing.
    private func scheduleRewarm() {
        guard !rewarmScheduled, !disabled, consecutiveRewarms < 2 else { return }
        rewarmScheduled = true
        consecutiveRewarms += 1
        queue.asyncAfter(deadline: .now() + timing.relaunchThrottle + 1) { [weak self] in
            guard let self else { return }
            self.rewarmScheduled = false
            self.prewarm()
        }
    }

    private func dropConnection() {
        guard let connection else { return }
        connectionGeneration &+= 1
        self.connection = nil
        connection.invalidate()
    }

    /// The service process is gone or going. If it was young, launchd will
    /// hold back its successor; answer from the fast model until then rather
    /// than leave the user waiting on a request launchd is sitting on.
    private func serviceEnded() {
        serviceBusy = false
        if let launched = serviceLaunchedAt {
            let allowed = launched.addingTimeInterval(timing.relaunchThrottle)
            if allowed > Date() { relaunchAllowedAt = max(allowed, relaunchAllowedAt ?? allowed) }
        }
        serviceLaunchedAt = nil
    }

    private func proxy(errorHandler: @escaping (Error) -> Void) -> OCRServiceProtocol? {
        guard let serviceName, !disabled else { return nil }
        if connection == nil {
            let connection = NSXPCConnection(serviceName: serviceName)
            connection.remoteObjectInterface = NSXPCInterface(with: OCRServiceProtocol.self)
            connection.interruptionHandler = { [weak self] in
                // The process ended; the next message relaunches it.
                self?.queue.async { self?.serviceEnded() }
            }
            let identity = ObjectIdentifier(connection)
            connection.invalidationHandler = { [weak self] in
                self?.queue.async {
                    guard let self, let current = self.connection, ObjectIdentifier(current) == identity else { return }
                    self.connection = nil
                }
            }
            connection.resume()
            self.connection = connection
        }
        return connection?.remoteObjectProxyWithErrorHandler(errorHandler) as? OCRServiceProtocol
    }

    // MARK: - Fallbacks

    private func runFast(_ image: CGImage, languages: [String],
                         completion: @escaping ([OCRTextObservation], Error?) -> Void) {
        let once = Finish { lines, error, _ in completion(lines, error) }
        let timeout = timing.fastTimeout
        fastQueue.async {
            let result = VisionOCR.recognizeWithLegacyAPI(cgImage: image, recognitionLevel: .fast,
                                                          preferredLanguages: languages)
            switch result {
            case .success(let lines): once(lines, nil, .service)
            case .failure(let error): once([], error, .service)
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            once([], OCRRecognitionSession.Failure.timedOut, .service)
        }
    }

    /// Used when the service can't be used. Before macOS 27 that is the
    /// original in-process session; on macOS 27 an accurate request in this
    /// process can block forever and poison every later one (FB25403069),
    /// so only the fast model runs.
    private func runWithoutService(_ image: CGImage, languages: [String], finish: Finish) {
        if Self.inProcessAccurateIsUnsafe {
            runFast(image, languages: languages) { finish($0, $1, .fastWithoutService) }
        } else {
            runInProcess(image, finish: finish)
        }
    }

    static var inProcessAccurateIsUnsafe: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    }

    private func runInProcess(_ image: CGImage, finish: Finish) {
        VisionOCR.performTextRecognitionInProcess(cgImage: image) { lines, error in
            finish(lines, error, .inProcess)
        }
    }

    /// True when preferred languages include a script the fast model can't read
    /// (Chinese, Vietnamese). Latin-only fallbacks would drop that text.
    static func needsAccurateScript(_ languages: [String]) -> Bool {
        languages.contains { id in
            let lower = id.lowercased()
            return lower.hasPrefix("zh") || lower.hasPrefix("vi")
                || lower.contains("han") || lower.contains("viet")
        }
    }

    /// Text the fast model can be trusted with: some text, mostly made of
    /// letters, digits, punctuation and spaces (on a page it can't read, it
    /// returns symbol soup).
    static func isPlausible(_ lines: [OCRTextObservation]) -> Bool {
        guard containsText(lines) else { return false }
        let text = lines.map(\.text).joined()
        let good = text.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || CharacterSet.whitespaces.contains($0)
                || CharacterSet.punctuationCharacters.contains($0)
        }.count
        return Double(good) >= 0.7 * Double(max(1, text.unicodeScalars.count))
    }

    private static func containsText(_ lines: [OCRTextObservation]) -> Bool {
        lines.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}
