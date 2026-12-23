import CoreGraphics
import Foundation

/// Text recognition that never makes the user wait for a model compile.
///
/// Vision compiles its models for the Neural Engine on first use and macOS
/// keeps the result in purgeable files. On a nearly full disk they disappear
/// within minutes or even seconds, and the current accurate model then takes
/// about a minute to compile again. The previous one (revision 2) takes about
/// 2 s and reads Chinese and English equally well. It drops Vietnamese tone
/// marks, so the accurate text replaces its answer when it arrives. Nothing in
/// Vision avoids the compile: CPU and GPU devices still go through it, and a
/// running process doesn't keep models loaded between reads (macOS 27).
///
/// It runs in its own XPC process (a second copy of the OCR service), because
/// the accurate one handles one request at a time and may be the one stuck.
nonisolated final class QuickOCRClient: @unchecked Sendable {
    static let shared = QuickOCRClient(
        serviceName: OCRServiceClient.embeddedServiceName(bundleName: "fulinshotOCRQuick.xpc"))

    private let serviceName: String?
    private let queue = DispatchQueue(label: "com.fulinlabs.fulinshot.ocr-quick", qos: .userInitiated)
    /// Confined to `queue`.
    nonisolated(unsafe) private var connection: NSXPCConnection?

    init(serviceName: String?) { self.serviceName = serviceName }

    /// Calls back exactly once, on any queue.
    func recognize(cgImage: CGImage, languages: [String], includeCharacterBoxes: Bool, timeout: TimeInterval,
                   completion: @escaping (Result<[OCRTextObservation], Error>) -> Void) {
        let once = Once(completion)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            guard let packed = OCRServicePixels.pack(cgImage),
                  let request = try? JSONEncoder().encode(OCRServiceRequest(
                    width: packed.width, height: packed.height, bytesPerRow: packed.bytesPerRow, accurate: true,
                    preferredLanguages: languages, includeCharacterBoxes: includeCharacterBoxes,
                    hardDeadline: timeout, quickModel: true)),
                  let proxy = queue.sync(execute: { connect() })?
                    .remoteObjectProxyWithErrorHandler({ once(.failure($0)) }) as? OCRServiceProtocol else {
                once(.failure(OCRServiceClient.ClientError.unavailable))
                return
            }
            proxy.recognize(request, pixels: packed.data) { data, message in
                guard message == nil, let data,
                      let response = try? JSONDecoder().decode(OCRServiceResponse.self, from: data) else {
                    once(.failure(OCRServiceClient.ClientError.unavailable))
                    return
                }
                once(.success(response.observations))
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            once(.failure(OCRRecognitionSession.Failure.timedOut))
        }
    }

    /// Reads a small image so the model is compiled before someone needs it.
    func warmUp(completion: @escaping () -> Void) {
        guard serviceName != nil, let image = OCRServiceClient.makeWarmupImage() else { completion(); return }
        recognize(cgImage: image, languages: VisionOCR.userLanguages(), includeCharacterBoxes: false,
                  timeout: 60) { _ in completion() }
    }

    private func connect() -> NSXPCConnection? {
        guard let serviceName else { return nil }
        if let connection { return connection }
        let connection = NSXPCConnection(serviceName: serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: OCRServiceProtocol.self)
        let identity = ObjectIdentifier(connection)
        connection.invalidationHandler = { [weak self] in
            self?.queue.async {
                guard let self, let current = self.connection, ObjectIdentifier(current) == identity else { return }
                self.connection = nil
            }
        }
        connection.resume()
        self.connection = connection
        return connection
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: ((Result<[OCRTextObservation], Error>) -> Void)?
        init(_ completion: @escaping (Result<[OCRTextObservation], Error>) -> Void) { self.completion = completion }
        func callAsFunction(_ result: Result<[OCRTextObservation], Error>) {
            lock.lock()
            let callback = completion
            completion = nil
            lock.unlock()
            callback?(result)
        }
    }
}
