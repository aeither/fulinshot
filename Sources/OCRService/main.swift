import Foundation
import OCRShared
@preconcurrency import Vision

// macshotOCR.xpc: runs Vision text recognition for the app in a process that
// can be thrown away. On macOS 27 an accurate request can block forever and
// poison every later request in the same process (FB25403069). The app gives
// up waiting after a few seconds and answers from the fast model; this process
// ends itself when a request outlives its hard deadline, or when the app drops
// the connection, and launchd starts a fresh one on the next request.
//
// The same binary ships twice, as two processes: fulinshotOCR.xpc runs the
// accurate model, fulinshotOCRQuick.xpc the quick one (see QuickOCRClient).

/// Result handoff between Vision's completion and the waiting work thread.
private final class Outcome: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<[OCRTextObservation], Error>?
    func set(_ result: Result<[OCRTextObservation], Error>) { lock.lock(); value = result; lock.unlock() }
    func get() -> Result<[OCRTextObservation], Error>? { lock.lock(); defer { lock.unlock() }; return value }
}

final class OCRService: NSObject, OCRServiceProtocol, @unchecked Sendable {
    /// One read at a time. Concurrent reads can occupy every Swift concurrency
    /// thread while Vision waits on its own queue, and nothing finishes.
    private let work = DispatchQueue(label: "com.fulinlabs.fulinshot.ocr-service.work", qos: .userInitiated)

    func processIdentifier(reply: @escaping (Int32) -> Void) {
        reply(getpid())
    }

    func recognize(_ requestData: Data, pixels: Data, reply: @escaping (Data?, String?) -> Void) {
        guard let request = try? JSONDecoder().decode(OCRServiceRequest.self, from: requestData) else {
            reply(nil, "Invalid OCR request")
            return
        }
        if request.quickModel {
            work.async {
                // Compiled models can disappear between two attempts; a new
                // process compiles them again (about 2 s).
                let response = QuickRead.run(requestData, pixels: pixels) ?? QuickRead.run(requestData, pixels: pixels)
                reply(response, response == nil ? "Quick recognition failed" : nil)
            }
            return
        }
        work.async {
            guard let image = OCRServicePixels.unpack(pixels, width: request.width, height: request.height,
                                                      bytesPerRow: request.bytesPerRow) else {
                reply(nil, "Invalid OCR image")
                return
            }

            // A stuck Vision call cannot be cancelled. Ending the process is the
            // only recovery, and the app has already answered from the fast model.
            let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            watchdog.schedule(deadline: .now() + max(1, request.hardDeadline))
            watchdog.setEventHandler { _exit(0) }
            watchdog.resume()
            defer { watchdog.cancel() }

            #if OCR_FAULT_INJECTION
            switch request.debugBehavior {
            case "hang":
                // Same shape as the macOS 27 bug: blocked at 0% CPU, never returns.
                DispatchSemaphore(value: 0).wait()
            case "empty":
                reply(try? JSONEncoder().encode(OCRServiceResponse(lines: [])), nil)
                return
            case "error":
                reply(nil, "Injected recognition failure")
                return
            default:
                break
            }
            #endif

            let finished = DispatchSemaphore(value: 0)
            let outcome = Outcome()
            _ = VisionOCR.startTextRecognition(
                cgImage: image,
                recognitionLevel: request.accurate ? .accurate : .fast,
                preferredLanguages: request.preferredLanguages,
                priority: request.background ? .background : .userInitiated
            ) { result in
                outcome.set(result)
                finished.signal()
            }
            finished.wait()

            switch outcome.get() {
            case .success(let observations):
                do {
                    reply(try JSONEncoder().encode(OCRServiceResponse(
                        observations, includeCharacterBoxes: request.includeCharacterBoxes)), nil)
                } catch {
                    reply(nil, error.localizedDescription)
                }
            case .failure(let error):
                reply(nil, error.localizedDescription)
            case nil:
                reply(nil, "Text recognition finished without a result")
            }
        }
    }
}

final class OCRServiceDelegate: NSObject, NSXPCListenerDelegate {
    private let service = OCRService()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: OCRServiceProtocol.self)
        connection.exportedObject = service
        // The app drops the connection to replace a process it no longer
        // trusts (an error, or no text where the fast model found some). Exit
        // so the next connection gets a fresh process, not this one.
        connection.invalidationHandler = { _exit(0) }
        connection.resume()
        return true
    }
}

/// One read with Vision's previous model, in a child process of its own.
///
/// macOS marks compiled models as purgeable and, on a nearly full disk, deletes
/// them right after use. A process that has read once then fails every later
/// read (e5rt error 13) or silently finds no text. A new process always works.
private enum QuickRead {
    static let argument = "--quick-read"

    /// The encoded response, or nil if the child failed.
    static func run(_ request: Data, pixels: Data) -> Data? {
        guard let executable = Bundle.main.executableURL else { return nil }
        let child = Process()
        let input = Pipe(), output = Pipe()
        child.executableURL = executable
        child.arguments = [argument, String(request.count)]
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        do {
            try child.run()
            // The child reads all of its input before it writes.
            try input.fileHandleForWriting.write(contentsOf: request)
            try input.fileHandleForWriting.write(contentsOf: pixels)
            try input.fileHandleForWriting.close()
        } catch {
            if child.isRunning { child.terminate() }
            return nil
        }
        let response = try? output.fileHandleForReading.readToEnd()
        child.waitUntilExit()
        return child.terminationStatus == 0 ? response : nil
    }

    /// The child's side.
    static func main(requestLength: Int) -> Never {
        guard let input = try? FileHandle.standardInput.readToEnd(), input.count > requestLength,
              let request = try? JSONDecoder().decode(OCRServiceRequest.self, from: input.prefix(requestLength)),
              let image = OCRServicePixels.unpack(Data(input.dropFirst(requestLength)), width: request.width,
                                                  height: request.height, bytesPerRow: request.bytesPerRow)
        else { exit(1) }
        alarm(UInt32(max(1, request.hardDeadline)))  // ends the process if Vision hangs

        guard var observations = read(image, request) else { exit(1) }
        // This model shrinks large images and then misses small text, or all
        // of it. "No text" can also mean a missing model. The fast model can't
        // read every script, but it needs no compile and notices text.
        if observations.isEmpty || max(image.width, image.height) > tileSize.width,
           case .success(let fast) = VisionOCR.recognizeWithLegacyAPI(
            cgImage: image, recognitionLevel: .fast, preferredLanguages: request.preferredLanguages),
           observations.count * 4 < fast.count * 3 {
            observations = readTiles(of: image, request)
            if observations.isEmpty { exit(1) }
        }

        let response = OCRServiceResponse(observations, includeCharacterBoxes: request.includeCharacterBoxes)
        guard let data = try? JSONEncoder().encode(response),
              (try? FileHandle.standardOutput.write(contentsOf: data)) != nil else { exit(1) }
        exit(0)
    }

    private static func read(_ image: CGImage, _ request: OCRServiceRequest) -> [OCRTextObservation]? {
        try? VisionOCR.recognizeWithLegacyAPI(
            cgImage: image, recognitionLevel: .accurate, revision: VisionOCR.quickRevision,
            preferredLanguages: request.preferredLanguages).get()
    }

    private static let tileSize = (width: 1600, height: 1000)

    /// A line across a tile edge comes back in two pieces, which is why this
    /// isn't the normal way to read.
    private static func readTiles(of image: CGImage, _ request: OCRServiceRequest) -> [OCRTextObservation] {
        var result: [OCRTextObservation] = []
        let width = CGFloat(image.width), height = CGFloat(image.height)
        for y in stride(from: 0, to: image.height, by: tileSize.height) {
            for x in stride(from: 0, to: image.width, by: tileSize.width) {
                let tile = CGRect(x: x, y: y, width: min(tileSize.width, image.width - x),
                                  height: min(tileSize.height, image.height - y))
                guard let crop = image.cropping(to: tile) else { continue }
                // Normalized, bottom-left origin: tile to whole image.
                let toImage = { (box: CGRect) in
                    CGRect(x: (tile.minX + box.minX * tile.width) / width,
                           y: (height - tile.maxY + box.minY * tile.height) / height,
                           width: box.width * tile.width / width, height: box.height * tile.height / height)
                }
                result += (read(crop, request) ?? []).map { line in
                    OCRTextObservation(text: line.text, boundingBox: toImage(line.boundingBox),
                                       substringBounds: { line.boundingBox(for: $0).map(toImage) })
                }
            }
        }
        return result
    }
}

signal(SIGPIPE, SIG_IGN)
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == QuickRead.argument,
   let length = Int(CommandLine.arguments[2]) {
    QuickRead.main(requestLength: length)
}

let delegate = OCRServiceDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
