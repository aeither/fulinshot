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
/// - A cold accurate model takes 44-66 s to compile on macOS 27, and the
///   compiled copy disappears whenever the disk is nearly full. Nobody waits
///   for that: `QuickOCRClient` reads first, with Vision's previous model. Its
///   answer is held back for `accurateGrace`; if the accurate text isn't there
///   by then, it goes out and the accurate text follows through `refined`.
///   One after the other, because the system compiles one model at a time and
///   the quick one would wait behind the accurate one. On a nearly full disk,
///   where both keep disappearing, a cold accurate model (`isCold`) compiles
///   at background priority: much slower, but in a separate compiler.
/// - For languages the in-process fast model can read (no Chinese or
///   Vietnamese), that model is the backup instead, after `softTimeout`.
///   Further requests go straight to it while the service is busy.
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
        /// The quick model answered first; the accurate text follows (`refined`).
        case quickBeforeAccurate
        /// No usable service: the original in-process accurate/fast session.
        case inProcess
        /// No usable service on macOS 27 or later, where an accurate request
        /// in this process can hang and take every later request with it:
        /// the fast model only.
        case fastWithoutService
    }

    struct Timing: Sendable {
        var softTimeout: TimeInterval = 25
        /// Long enough for a request queued behind a cold compile. Nobody
        /// waits this long: the quick model has answered by then.
        var hardDeadline: TimeInterval = 150
        /// The same for a compile at background priority.
        var backgroundHardDeadline: TimeInterval = 600
        /// An accurate answer slower than this had to compile a model.
        var coldThreshold: TimeInterval = 8
        /// How long a finished quick answer waits for the accurate one. A warm
        /// accurate read takes 0.2-0.8 s.
        var accurateGrace: TimeInterval = 0.9
        /// The same when the accurate model is probably being compiled.
        var accurateGraceWhenCold: TimeInterval = 0.2
        /// Covers a quick model that has to compile behind another compile.
        var quickTimeout: TimeInterval = 30
        var fastTimeout: TimeInterval = 10
        /// launchd won't relaunch a job until this long after its last launch.
        var relaunchThrottle: TimeInterval = 10
    }

    static let shared = OCRServiceClient(serviceName: embeddedServiceName())

    /// The service's bundle identifier, read from the app bundle so it follows
    /// whatever bundle ID the build variant gives it.
    static func embeddedServiceName(in bundle: Bundle = .main, bundleName: String = "fulinshotOCR.xpc") -> String? {
        let url = bundle.bundleURL.appendingPathComponent("Contents/XPCServices/\(bundleName)")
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
    nonisolated(unsafe) private var isPrewarming = false
    /// The last accurate read was slow, failed or never happened: its model is
    /// probably not compiled.
    nonisolated(unsafe) private var isCold = true
    #if OCR_FAULT_INJECTION
    nonisolated(unsafe) private var nextDebugBehavior: String?
    #endif

    private struct Pending {
        let image: CGImage
        let languages: [String]
        let includeCharacterBoxes: Bool
        let finish: Finish
        /// Receives the accurate text (or nil) after a quick answer.
        let refined: (([OCRTextObservation]?) -> Void)?
        /// The quick model already answered the caller.
        var answered = false
        /// What the quick model read, held back for `accurateGrace`.
        var quickLines: [OCRTextObservation]?
        var triedQuick = false
        /// The quick model had to compile, so the accurate one is gone too.
        var quickWasSlow = false
        var sentAt = Date()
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

    /// `refined` is called once after a `.quickBeforeAccurate` answer, with the
    /// accurate text or nil if it never came. Never called for other routes.
    func recognize(cgImage: CGImage,
                   preferredLanguages: [String] = VisionOCR.userLanguages(),
                   includeCharacterBoxes: Bool = false,
                   isPrewarm: Bool = false,
                   refined: (([OCRTextObservation]?) -> Void)? = nil,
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
                start(Pending(image: cgImage, languages: preferredLanguages,
                              includeCharacterBoxes: includeCharacterBoxes, finish: finish, refined: refined,
                              fastAllowed: !isPrewarm), packed: packed)
            }
        }
    }

    /// Compiles every model at launch. Quick model first: see the type comment.
    func prepareModels() {
        guard serviceName != nil else { return }
        QuickOCRClient.shared.warmUp { [weak self] in
            // The accurate model wouldn't survive until the first read.
            if !Self.diskIsNearlyFull { self?.prewarm() }
        }
    }

    /// macOS drops compiled models while the disk is this full (seen with 8 to
    /// 11 GB free; the exact limit isn't documented).
    static var diskIsNearlyFull: Bool {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let free = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        else { return false }
        return free < 15_000_000_000
    }

    /// Compiles every accurate model in the service, with the same languages as
    /// real requests. Fire-and-forget; does nothing while the service is in use.
    func prewarm() {
        guard serviceName != nil, let image = Self.makeWarmupImage(),
              let dense = Self.makeDenseWarmupImage() else { return }
        queue.async { [self] in
            guard !isPrewarming, pending.isEmpty else { return }
            isPrewarming = true
            // The last read is quick if the models are there, and clears `isCold`.
            prewarm(with: [image, dense, image])
        }
    }

    /// One image after the other, so a real request can go in between.
    private func prewarm(with images: [CGImage]) {
        guard let image = images.first else { isPrewarming = false; return }
        recognize(cgImage: image, isPrewarm: true) { [weak self] _, error, _ in
            self?.queue.async { self?.prewarm(with: error == nil ? Array(images.dropFirst()) : []) }
        }
    }

    /// Vision loads one more model for pages with more than about 60 pieces of
    /// text, and compiling it takes another 30 s. Without this, the first
    /// full-screen read was slow even after a warm-up.
    nonisolated static func makeDenseWarmupImage() -> CGImage? {
        makeTextImage(width: 1280, height: 1800, fontSize: 14, lineHeight: 20,
                      lines: (0..<88).map { "Line \($0) 你好，世界 Xin chào" })
    }

    /// Mixed Chinese / Vietnamese / English text. A blank image may never wake
    /// the recognizer, so the warm-up image has to contain real text.
    nonisolated static func makeWarmupImage() -> CGImage? {
        makeTextImage(width: 640, height: 140, fontSize: 30, lineHeight: 50,
                      lines: ["你好，世界 繁體中文 Hello", "Xin chào thế giới, tiếng Việt"])
    }

    nonisolated private static func makeTextImage(width: Int, height: Int, fontSize: CGFloat, lineHeight: CGFloat,
                                                  lines: [String]) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("PingFang SC" as CFString, fontSize, nil)
        for (index, text) in lines.enumerated() {
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            context.textPosition = CGPoint(x: 16, y: CGFloat(height) - lineHeight * CGFloat(index + 1))
            CTLineDraw(line, context)
        }
        return context.makeImage()
    }

    // MARK: - Request lifecycle (on `queue`)

    private func start(_ request: Pending, packed: (data: Data, width: Int, height: Int, bytesPerRow: Int)?) {
        var waiting = request
        if disabled || packed == nil {
            runWithoutService(waiting)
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

        if waiting.fastAllowed, !waiting.triedQuick, Self.needsAccurateScript(waiting.languages) {
            let started = Date()
            runQuick(waiting) { [weak self] lines, error in
                self?.queue.async {
                    var next = request
                    next.triedQuick = true
                    next.quickWasSlow = Date().timeIntervalSince(started) > 1.5
                    next.quickLines = error == nil ? lines : nil
                    self?.start(next, packed: packed)
                }
            }
            return
        }

        nextAttempt &+= 1
        let attempt = nextAttempt
        var debugBehavior: String?
        #if OCR_FAULT_INJECTION
        debugBehavior = nextDebugBehavior
        nextDebugBehavior = nil
        #endif
        let needsQuick = Self.needsAccurateScript(waiting.languages)
        let background = isCold && Self.diskIsNearlyFull && needsQuick && (waiting.quickLines != nil || !waiting.fastAllowed)
        let hardDeadline = background ? timing.backgroundHardDeadline : timing.hardDeadline
        let message = OCRServiceRequest(width: packed!.width, height: packed!.height, bytesPerRow: packed!.bytesPerRow,
                                        accurate: true, preferredLanguages: waiting.languages,
                                        includeCharacterBoxes: waiting.includeCharacterBoxes,
                                        hardDeadline: hardDeadline, background: background,
                                        debugBehavior: debugBehavior)
        waiting.sentAt = Date()
        let generation = connectionGeneration
        guard let requestData = try? JSONEncoder().encode(message),
              let proxy = proxy(errorHandler: { [weak self] error in
                  self?.queue.async { self?.serviceFailed(error, attempt: attempt, generation: generation) }
              }) else {
            runWithoutService(waiting)
            return
        }

        pending[attempt] = waiting
        if serviceLaunchedAt == nil { serviceLaunchedAt = Date() }
        if waiting.fastAllowed {
            let delay = !needsQuick ? timing.softTimeout
                : isCold || waiting.quickWasSlow ? timing.accurateGraceWhenCold : timing.accurateGrace
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.softTimeoutExpired(attempt: attempt)
            }
        }
        // The service ends itself at hardDeadline; this is the caller's own
        // limit, so an answer or an error always arrives.
        queue.asyncAfter(deadline: .now() + hardDeadline + 5) { [weak self] in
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
            replaceService()
            answerFromFast(request, route: .fastAfterServiceFailure)
            return
        }
        let lines = response.observations
        if Self.containsText(lines) {
            consecutiveRewarms = 0
            isCold = Date().timeIntervalSince(request.sentAt) > timing.coldThreshold
            if request.answered {
                request.refined?(lines)
            } else {
                request.finish(lines, nil, .service)
            }
            return
        }
        if !request.fastAllowed {
            // The warm-up images do contain text: the model fails silently.
            replaceService()
            request.finish([], ClientError.unavailable, .service)
            return
        }
        // Nothing found: either there's no text, or the accurate model has
        // failed silently (seen on macOS 27). Compare with the backup model.
        runBackup(request) { [weak self] result, error in
            if request.answered {
                if Self.containsText(result) { self?.queue.async { self?.replaceService() } }
                request.refined?(nil)
            } else if Self.containsText(result) {
                self?.queue.async { self?.replaceService() }
                request.finish(result, nil, .fastAfterEmptyResult)
            } else {
                request.finish(lines, nil, .service)
            }
        }
    }

    private func softTimeoutExpired(attempt: UInt64) {
        guard let request = pending[attempt], !request.answered else { return }
        // The in-process fast model can't read Chinese or Vietnamese; accepting
        // its Latin-only answer would drop that text on a mixed screen. The
        // quick model can, so it answers, and the request stays pending for
        // the accurate text. If it failed, keep waiting.
        if Self.needsAccurateScript(request.languages) {
            guard let lines = request.quickLines else { return }
            pending[attempt]?.answered = true
            request.finish(lines, nil, .quickBeforeAccurate)
            return
        }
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
        replaceService()
        if request.answered {
            request.refined?(nil)
            return
        }
        request.finish([], OCRRecognitionSession.Failure.timedOut, .fastAfterTimeout)
    }

    /// Answers from the backup model after the accurate one failed or isn't
    /// available. Empty or garbled output of the fast model is an error,
    /// because after a failure "no text" would be a guess.
    private func answerFromFast(_ request: Pending, route: Route) {
        guard request.fastAllowed else {
            request.finish([], ClientError.unavailable, route)
            return
        }
        if request.answered {
            request.refined?(nil)
            return
        }
        let quick = Self.needsAccurateScript(request.languages)
        runBackup(request) { lines, error in
            if quick ? error == nil : Self.isPlausible(lines) {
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
            runWithoutService(request)
        } else {
            scheduleRewarm()
            answerFromFast(request, route: .fastAfterServiceFailure)
        }
    }

    /// Drop the connection; the service exits when it notices, and the next
    /// request gets a new process.
    private func replaceService() {
        isCold = true
        dropConnection()
        replacedSinceLastAnswer = true
        serviceEnded()
        scheduleRewarm()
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

    /// The quick model for languages with Chinese or Vietnamese, else the
    /// in-process fast model.
    private func runBackup(_ request: Pending, completion: @escaping ([OCRTextObservation], Error?) -> Void) {
        if Self.needsAccurateScript(request.languages) {
            runQuick(request, completion: completion)
        } else {
            runFast(request.image, languages: request.languages, completion: completion)
        }
    }

    private func runQuick(_ request: Pending, completion: @escaping ([OCRTextObservation], Error?) -> Void) {
        if let lines = request.quickLines { completion(lines, nil); return }
        QuickOCRClient.shared.recognize(cgImage: request.image, languages: request.languages,
                                        includeCharacterBoxes: request.includeCharacterBoxes,
                                        timeout: timing.quickTimeout) { result in
            switch result {
            case .success(let lines): completion(lines, nil)
            case .failure(let error): completion([], error)
            }
        }
    }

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
    /// so only the backup models run.
    private func runWithoutService(_ request: Pending) {
        guard request.fastAllowed else {
            request.finish([], ClientError.unavailable, .fastWithoutService)
            return
        }
        if request.answered {
            request.refined?(nil)
            return
        }
        guard Self.inProcessAccurateIsUnsafe else {
            runInProcess(request.image, finish: request.finish)
            return
        }
        runBackup(request) { lines, error in
            guard error != nil, Self.needsAccurateScript(request.languages) else {
                request.finish(lines, error, .fastWithoutService)
                return
            }
            self.runFast(request.image, languages: request.languages) {
                request.finish($0, $1, .fastWithoutService)
            }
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
