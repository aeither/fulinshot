import Foundation
import NaturalLanguage
import SwiftUI
@preconcurrency import Translation

/// Text translation. Apple's on-device framework first (no network, ~1 s the
/// first time and ~0.05 s after), Google's public endpoint only when the
/// language pack for the pair isn't installed.
///
/// `TranslationSession(installedSource:target:)` is the one entry point that
/// works without a SwiftUI view, but it can only use packs that are already
/// installed (it can't show the download prompt). So a missing pack is handled
/// by answering through Google right away and reporting `missingPack`, which
/// the OCR window offers to install via `LanguagePackInstaller`.
nonisolated enum TranslationService {

    // MARK: - Target language (overlay path only)

    /// Used by the in-image translate overlay (macshot://ocr-translate) and its
    /// language picker. The text flow picks its target itself, see `route(for:)`.
    static var targetLanguage: String {
        get { UserDefaults.standard.string(forKey: "translateTargetLang") ?? "en" }
        set { UserDefaults.standard.set(newValue, forKey: "translateTargetLang") }
    }

    static let availableLanguages: [(code: String, name: String)] = [
        ("en", "English"),
        ("es", "Spanish"),
        ("fr", "French"),
        ("de", "German"),
        ("it", "Italian"),
        ("pt", "Portuguese"),
        ("nl", "Dutch"),
        ("pl", "Polish"),
        ("ru", "Russian"),
        ("zh-CN", "Chinese (Simplified)"),
        ("zh-TW", "Chinese (Traditional)"),
        ("ja", "Japanese"),
        ("ko", "Korean"),
        ("ar", "Arabic"),
        ("tr", "Turkish"),
        ("sv", "Swedish"),
        ("da", "Danish"),
        ("fi", "Finnish"),
        ("nb", "Norwegian"),
        ("uk", "Ukrainian"),
        ("cs", "Czech"),
        ("ro", "Romanian"),
        ("hu", "Hungarian"),
        ("sk", "Slovak"),
        ("bg", "Bulgarian"),
        ("hr", "Croatian"),
        ("id", "Indonesian"),
        ("hi", "Hindi"),
        ("th", "Thai"),
        ("vi", "Vietnamese"),
    ]

    // MARK: - Types

    enum Engine: String, Sendable {
        case apple = "Apple on-device"
        case google = "Google Translate"
    }

    struct LanguagePair: Sendable {
        var source: Locale.Language
        var target: Locale.Language

        var displayName: String {
            let locale = Locale.current
            func name(_ language: Locale.Language) -> String {
                locale.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
            }
            return "\(name(source)) → \(name(target))"
        }
    }

    struct Outcome: Sendable {
        var text: String
        var pair: LanguagePair
        var engine: Engine
        /// Set when Apple could have done it with a pack that isn't installed.
        var missingPack: LanguagePair?
    }

    // MARK: - Routing

    /// Anything that isn't English goes to English (en-US: the Translation
    /// framework needs a region for English); English goes to Simplified Chinese.
    static func route(for text: String) -> LanguagePair {
        let source = detectSource(text)
        if source.languageCode?.identifier == "en" {
            return LanguagePair(source: source, target: Locale.Language(identifier: "zh-Hans"))
        }
        return LanguagePair(source: source, target: Locale.Language(identifier: "en-US"))
    }

    static func detectSource(_ text: String) -> Locale.Language {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if let dominant = recognizer.dominantLanguage, dominant != .undetermined {
            return Locale.Language(identifier: dominant.rawValue)
        }
        // Too short to classify: Han characters mean Chinese, else assume English.
        let hasHan = text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        return Locale.Language(identifier: hasHan ? "zh-Hans" : "en")
    }

    /// OCR gives visual lines. Translating each line alone loses the sentence
    /// (and Apple treats a newline as a sentence break), so lines that look
    /// wrapped are joined into one paragraph: no terminal punctuation and
    /// either a near-full-width line or a lowercase continuation.
    static func paragraphs(from text: String) -> [String] {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let widest = max(1, lines.map(\.count).max() ?? 1)
        let terminals = CharacterSet(charactersIn: ".!?:;。！？：；…\"”」)）")
        var result: [String] = []
        var current = ""
        for (index, line) in lines.enumerated() {
            if line.isEmpty {
                if !current.isEmpty { result.append(current); current = "" }
                continue
            }
            if current.isEmpty {
                current = line
            } else {
                let lastScalar = current.unicodeScalars.last!
                let endsSentence = terminals.contains(lastScalar)
                let nextLower = line.first.map { $0.isLowercase } ?? false
                let nearFull = Double(lines[index - 1].count) >= 0.75 * Double(widest)
                if !endsSentence && (nearFull || nextLower) {
                    let cjkJoin = isCJK(current.unicodeScalars.last!) || isCJK(line.unicodeScalars.first!)
                    current += (cjkJoin ? "" : " ") + line
                } else {
                    result.append(current)
                    current = line
                }
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(scalar.value) || (0x3400...0x9FFF).contains(scalar.value)
            || (0xAC00...0xD7AF).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value)
    }

    // MARK: - Public entry points (completion on the main queue)

    /// Translates OCR text into the auto-chosen language.
    static func translateAuto(_ text: String, completion: @escaping (Result<Outcome, Error>) -> Void) {
        let pair = route(for: text)
        let paragraphs = paragraphs(from: text)
        Task.detached(priority: .userInitiated) {
            do {
                let (texts, engine, missing) = try await translate(paragraphs: paragraphs, pair: pair)
                let outcome = Outcome(text: texts.joined(separator: "\n"), pair: pair, engine: engine, missingPack: missing)
                DispatchQueue.main.async { completion(.success(outcome)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    /// Per-block translation for the in-image overlay (source auto-detected).
    static func translateBatch(
        texts: [String],
        targetLang: String,
        completion: @escaping (Result<[String], Error>) -> Void
    ) {
        guard !texts.isEmpty else { completion(.success([])); return }
        let pair = LanguagePair(source: detectSource(texts.joined(separator: " ")),
                                target: appleLocale(from: targetLang))
        Task.detached(priority: .userInitiated) {
            do {
                let (translated, _, _) = try await translate(paragraphs: texts, pair: pair)
                DispatchQueue.main.async { completion(.success(translated)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    // MARK: - Engines

    /// Empty paragraphs pass through, so the result lines up with the input.
    private static func translate(paragraphs: [String], pair: LanguagePair) async throws
        -> ([String], Engine, LanguagePair?) {
        let indices = paragraphs.indices.filter { !paragraphs[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !indices.isEmpty else { return (paragraphs, .apple, nil) }
        let inputs = indices.map { paragraphs[$0].trimmingCharacters(in: .whitespacesAndNewlines) }

        // Same language: nothing to do (and the framework would refuse).
        if pair.source.languageCode == pair.target.languageCode
            && (pair.source.script == pair.target.script || pair.source.script == nil) {
            return (paragraphs, .apple, nil)
        }

        let status = await LanguageAvailability().status(from: pair.source, to: pair.target)
        var missing: LanguagePair?
        var output: [String]?
        var engine = Engine.apple
        if status == .installed {
            output = try? await translateApple(inputs, pair: pair)
        } else if status == .supported {
            missing = pair
        }
        if output == nil {
            engine = .google
            output = try await translateGoogle(inputs, target: pair.target)
        }
        var result = paragraphs
        for (slot, index) in indices.enumerated() { result[index] = output![slot] }
        return (result, engine, missing)
    }

    private static func translateApple(_ inputs: [String], pair: LanguagePair) async throws -> [String] {
        let session = TranslationSession(installedSource: pair.source, target: pair.target)
        let requests = inputs.map { TranslationSession.Request(sourceText: $0) }
        let responses = try await session.translations(from: requests)
        guard responses.count == inputs.count else { throw TranslationError.emptyResult }
        return responses.map(\.targetText)
    }

    private static func translateGoogle(_ inputs: [String], target: Locale.Language) async throws -> [String] {
        let code = googleCode(for: target)
        return try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for (index, text) in inputs.enumerated() {
                group.addTask { (index, try await translateOneGoogle(text: text, targetLang: code)) }
            }
            var results = Array(repeating: "", count: inputs.count)
            for try await (index, text) in group { results[index] = text }
            return results
        }
    }

    private static func translateOneGoogle(text: String, targetLang: String) async throws -> String {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        components.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: targetLang),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text),
        ]
        guard let url = components.url else { throw TranslationError.badURL }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let outer = json.first as? [[Any]] else { throw TranslationError.parseError }
        let translated = outer.compactMap { $0.first as? String }.joined()
        guard !translated.isEmpty else { throw TranslationError.emptyResult }
        return translated
    }

    // MARK: - Language codes

    /// Our picker codes to Apple's Locale.Language. English needs a region.
    static func appleLocale(from code: String) -> Locale.Language {
        switch code {
        case "zh-CN": return Locale.Language(identifier: "zh-Hans")
        case "zh-TW": return Locale.Language(identifier: "zh-Hant")
        case "nb":    return Locale.Language(identifier: "no")
        case "en":    return Locale.Language(identifier: "en-US")
        default:      return Locale.Language(identifier: code)
        }
    }

    private static func googleCode(for language: Locale.Language) -> String {
        if language.languageCode?.identifier == "zh" {
            return language.script?.identifier == "Hant" ? "zh-TW" : "zh-CN"
        }
        return language.languageCode?.identifier ?? "en"
    }
}

// MARK: - Language pack download

/// Shows the system's own download prompt for a language pair. Only a SwiftUI
/// `.translationTask` session can do that, so a 1 pt hosting view is attached
/// to a window of ours for the duration of the request.
@MainActor
enum LanguagePackInstaller {
    private struct Host: View {
        let pair: TranslationService.LanguagePair
        let finished: (Bool) -> Void
        @State private var configuration: TranslationSession.Configuration?

        var body: some View {
            Color.clear
                .frame(width: 1, height: 1)
                .onAppear {
                    configuration = TranslationSession.Configuration(source: pair.source, target: pair.target)
                }
                .translationTask(configuration) { session in
                    do {
                        try await session.prepareTranslation()
                        finished(true)
                    } catch {
                        finished(false)
                    }
                }
        }
    }

    static func requestInstall(_ pair: TranslationService.LanguagePair, in window: NSWindow,
                               completion: @escaping (Bool) -> Void) {
        guard let content = window.contentView else { completion(false); return }
        var hosting: NSHostingView<Host>?
        hosting = NSHostingView(rootView: Host(pair: pair) { success in
            DispatchQueue.main.async {
                hosting?.removeFromSuperview()
                hosting = nil
                completion(success)
            }
        })
        hosting!.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
        content.addSubview(hosting!)
    }
}

enum TranslationError: LocalizedError {
    case badURL, noData, parseError, emptyResult
    var errorDescription: String? {
        switch self {
        case .badURL:      return "Invalid translation URL"
        case .noData:      return "No response from translation service"
        case .parseError:  return "Could not parse translation response"
        case .emptyResult: return "Translation returned empty result"
        }
    }
}
