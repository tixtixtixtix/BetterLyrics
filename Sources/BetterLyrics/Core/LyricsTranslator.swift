import Foundation
import NaturalLanguage

/// Supported target languages for song lyric translations.
public enum LyricsTranslationLanguage: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case system = "system"
    case afrikaans = "af"
    case arabic = "ar"
    case chineseSimplified = "zh-CN"
    case chineseTraditional = "zh-TW"
    case dutch = "nl"
    case english = "en"
    case french = "fr"
    case german = "de"
    case hindi = "hi"
    case indonesian = "id"
    case italian = "it"
    case japanese = "ja"
    case korean = "ko"
    case polish = "pl"
    case portuguese = "pt"
    case russian = "ru"
    case spanish = "es"
    case thai = "th"
    case turkish = "tr"
    case ukrainian = "uk"
    case vietnamese = "vi"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "System language"
        case .afrikaans: return "Afrikaans"
        case .arabic: return "Arabic"
        case .chineseSimplified: return "Chinese (Simplified)"
        case .chineseTraditional: return "Chinese (Traditional)"
        case .dutch: return "Dutch"
        case .english: return "English"
        case .french: return "French"
        case .german: return "German"
        case .hindi: return "Hindi"
        case .indonesian: return "Indonesian"
        case .italian: return "Italian"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .polish: return "Polish"
        case .portuguese: return "Portuguese"
        case .russian: return "Russian"
        case .spanish: return "Spanish"
        case .thai: return "Thai"
        case .turkish: return "Turkish"
        case .ukrainian: return "Ukrainian"
        case .vietnamese: return "Vietnamese"
        }
    }

    /// Resolves `.system` into a translation language code (e.g. `"en"`, `"zh-CN"`, `"af"`).
    public var resolvedCode: String {
        if self != .system { return rawValue }
        guard let preferred = Locale.preferredLanguages.first else { return "en" }
        let lower = preferred.lowercased()
        if lower.hasPrefix("zh") {
            if lower.contains("hant") || lower.contains("-tw") || lower.contains("-hk") || lower.contains("-mo") {
                return "zh-TW"
            }
            return "zh-CN"
        }
        let base = lower.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? "en"
        return base.isEmpty ? "en" : base
    }

    /// Normalized base ISO code (`"zh-CN"` -> `"zh"`, `"en-US"` -> `"en"`).
    public var resolvedBaseCode: String {
        resolvedCode.lowercased().split(separator: "-").first.map(String.init) ?? "en"
    }
}

/// Outcome of a track translation request so callers can distinguish an authoritative empty result
/// (song already in target language) from a transient network/provider failure.
public struct LyricsTranslationResult: Sendable {
    public let translations: [Int: String]
    public let succeeded: Bool
}

/// Fast, resilient, non-blocking lyrics translation engine:
/// 1. Uses native TTML `x-translation` lines immediately (`0 ms`) when present in the target language.
/// 2. Runs offline `NaturalLanguage` pre-flight language detection (`<1 ms`) to skip tracks already
///    in the target language with zero network traffic.
/// 3. Deduplicates repeated chorus lines and translates lead + backing vocals in a single polite
///    batched `POST` (`~400–650 ms`), formatting backing translations in brackets beside the lead
///    translation (`"Lead translation (backing translation)"`).
/// 4. Respects HTTP 429 cooldowns per provider (zero retry storms) and falls back cleanly across
///    providers so translations keep working even if one endpoint temporarily rate-limits.
public enum LyricsTranslator {
    private enum Provider: Hashable {
        case googleAT
        case googleGTX
        case myMemory
    }

    private enum FetchOutcome {
        case ok(String)
        case rateLimited
        case failed
    }

    private enum ChunkOutcome {
        case ok([String])
        case rateLimited
        case failed
    }

    private final class StateStore: @unchecked Sendable {
        private let lock = NSLock()
        private var order: [String] = []
        private var storage: [String: [Int: String]] = [:]
        private var cooldownUntil: [Provider: Date] = [:]
        private let maxEntries = 48

        func get(_ key: String) -> [Int: String]? {
            lock.lock()
            defer { lock.unlock() }
            return storage[key]
        }

        func set(_ value: [Int: String], for key: String) {
            lock.lock()
            defer { lock.unlock() }
            if storage[key] == nil {
                if order.count >= maxEntries, let oldest = order.first {
                    order.removeFirst()
                    storage.removeValue(forKey: oldest)
                }
                order.append(key)
            }
            storage[key] = value
        }

        func removePrefix(_ prefix: String) {
            lock.lock()
            defer { lock.unlock() }
            let keysToDrop = storage.keys.filter { $0.hasPrefix(prefix) }
            for key in keysToDrop {
                storage.removeValue(forKey: key)
            }
            order.removeAll { $0.hasPrefix(prefix) }
        }

        func isCoolingDown(_ provider: Provider) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard let until = cooldownUntil[provider] else { return false }
            if until <= Date.now {
                cooldownUntil.removeValue(forKey: provider)
                return false
            }
            return true
        }

        func markRateLimited(_ provider: Provider, seconds: TimeInterval = 120) {
            lock.lock()
            defer { lock.unlock() }
            cooldownUntil[provider] = Date.now.addingTimeInterval(seconds)
        }
    }

    private static let store = StateStore()
    private static let formAllowedChars = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._*"
    )
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 14
        return URLSession(configuration: config)
    }()

    public static func clearCache(forTrackKey trackKey: String) {
        store.removePrefix("\(trackKey)|")
    }

    private static func key(_ track: String, _ language: LyricsTranslationLanguage, _ lines: [LyricLine]) -> String {
        var hash = Hasher()
        for line in lines {
            hash.combine(line.id); hash.combine(line.text); hash.combine(line.background?.text)
            hash.combine(line.isBackgroundOnly); hash.combine(line.embeddedTranslations)
        }
        return "\(track)|\(language.resolvedCode.lowercased())|\(hash.finalize())"
    }

    public static func cached(trackKey: String, language: LyricsTranslationLanguage, lines: [LyricLine]) -> [Int: String]? {
        store.get(key(trackKey, language, lines))
    }

    /// Translates all eligible lines (lead + backing vocals combined in brackets) for the given track.
    public static func translate(
        lines: [LyricLine],
        trackKey: String,
        language: LyricsTranslationLanguage,
        bypassCache: Bool = false
    ) async -> LyricsTranslationResult {
        guard !lines.isEmpty else { return LyricsTranslationResult(translations: [:], succeeded: true) }
        let targetCode = language.resolvedCode
        let targetBase = language.resolvedBaseCode
        let cacheKey = key(trackKey, language, lines)

        if !bypassCache, let hit = store.get(cacheKey) {
            return LyricsTranslationResult(translations: hit, succeeded: true)
        }

        // Tier 0: Native embedded TTML translations matching the user's target language (0 ms).
        let embedded = resolveEmbeddedTranslations(lines: lines, targetCode: targetCode, targetBase: targetBase)
        let nonEmptyCount = lines.reduce(0) { $0 + ($1.text.isEmpty ? 0 : 1) }
        if !embedded.isEmpty && embedded.count >= max(1, nonEmptyCount) {
            store.set(embedded, for: cacheKey)
            return LyricsTranslationResult(translations: embedded, succeeded: true)
        }

        // Pre-flight offline language check (<1 ms): skip network request when the song is already
        // wholly in the user's target language.
        if targetBase != "zh", isTrackAlreadyInTargetLanguage(lines: lines, targetBase: targetBase) {
            store.set(embedded, for: cacheKey)
            return LyricsTranslationResult(translations: embedded, succeeded: true)
        }

        // Collect deduplicated unique source strings from both lead and backing vocals.
        var uniqueTexts: [String] = []
        var uniqueIndex: [String: Int] = [:]
        func register(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, hasTranslatableLetters(trimmed) else { return }
            if uniqueIndex[trimmed] == nil {
                uniqueIndex[trimmed] = uniqueTexts.count
                uniqueTexts.append(trimmed)
            }
        }
        for line in lines {
            if line.isBackgroundOnly {
                register(line.background?.text ?? line.text)
            } else {
                register(line.text)
                register(line.background?.text)
            }
        }
        guard !uniqueTexts.isEmpty else {
            store.set([:], for: cacheKey)
            return LyricsTranslationResult(translations: [:], succeeded: true)
        }

        // Tier 1 -> Tier 2 -> Tier 3 resilient translation chain.
        let detectedSource = detectSourceLanguageCode(lines: lines, targetBase: targetBase)
        guard let translatedMap = await translateUniqueStrings(
            uniqueTexts,
            sourceHint: detectedSource,
            targetCode: targetCode,
            targetBase: targetBase
        ) else {
            // Network error or rate limit on all providers: fall back to any embedded TTML without caching failure.
            return LyricsTranslationResult(translations: embedded, succeeded: false)
        }

        var output: [Int: String] = [:]
        output.reserveCapacity(lines.count)
        for line in lines {
            if let native = embedded[line.id], !native.isEmpty {
                output[line.id] = native
                continue
            }
            if line.isBackgroundOnly {
                let origBg = normalizeLookupKey(line.background?.text ?? line.text)
                if let trBg = translatedMap[origBg]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !trBg.isEmpty,
                   !isEffectivelySame(trBg, origBg) {
                    output[line.id] = trBg
                }
            } else {
                let origMain = normalizeLookupKey(line.text)
                let trMain: String? = translatedMap[origMain]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .flatMap { (!$0.isEmpty && !isEffectivelySame($0, origMain)) ? $0 : nil }

                let trBg: String? = line.background.flatMap { bg in
                    let origBg = normalizeLookupKey(bg.text)
                    guard !origBg.isEmpty else { return nil }
                    return translatedMap[origBg]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .flatMap { (!$0.isEmpty && !isEffectivelySame($0, origBg)) ? $0 : nil }
                }

                if let trMain, let trBg {
                    output[line.id] = "\(trMain) (\(trBg))"
                } else if let trMain {
                    output[line.id] = trMain
                } else if let trBg {
                    output[line.id] = "(\(trBg))"
                }
            }
        }

        let complete = !Task.isCancelled && uniqueTexts.allSatisfy { translatedMap[$0]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        if complete { store.set(output, for: cacheKey) }
        return LyricsTranslationResult(translations: output, succeeded: complete)
    }

    private static func normalizeLookupKey(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Tier 0: Native Embedded TTML Translations

    private static func resolveEmbeddedTranslations(
        lines: [LyricLine],
        targetCode: String,
        targetBase: String
    ) -> [Int: String] {
        let exactKey = targetCode.lowercased()
        let baseKey = targetBase.lowercased()
        var out: [Int: String] = [:]
        for line in lines where !line.embeddedTranslations.isEmpty {
            let candidate = line.embeddedTranslations[exactKey]
                ?? line.embeddedTranslations.first(where: { key, _ in
                    if baseKey == "zh" {
                        let script = exactKey == "zh-tw" ? "zh-hant" : "zh-hans"
                        return key == script || key.hasPrefix(script + "-")
                    }
                    return !key.isEmpty && (key == baseKey || key.hasPrefix("\(baseKey)-"))
                })?.value
                ?? line.embeddedTranslations[""]
            if let raw = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty,
               !isEffectivelySame(raw, line.text) {
                out[line.id] = raw
            }
        }
        return out
    }

    // MARK: - Offline Language Pre-flight & Source Detection

    private static func sampleLinesAcrossTrack(_ lines: [LyricLine], limit: Int = 32) -> [String] {
        var all: [String] = []
        all.reserveCapacity(lines.count)
        for line in lines {
            if !line.text.isEmpty { all.append(line.text) }
            if let bg = line.background?.text, !bg.isEmpty { all.append(bg) }
        }
        guard all.count > limit else { return all }
        var sampled: [String] = []
        sampled.reserveCapacity(limit)
        let step = Double(all.count - 1) / Double(limit - 1)
        for i in 0..<limit {
            sampled.append(all[Int((Double(i) * step).rounded())])
        }
        return sampled
    }

    private static func isTrackAlreadyInTargetLanguage(lines: [LyricLine], targetBase: String) -> Bool {
        let samples = sampleLinesAcrossTrack(lines)
        guard !samples.isEmpty else { return true }

        // If target uses Latin script and any line contains non-Latin script (CJK, Hangul, Cyrillic,
        // Arabic, Devanagari, Thai, Hebrew, Greek), definitely translate so bilingual tracks work cleanly.
        let targetIsLatin = !["ja", "ko", "zh", "ru", "ar", "hi", "th", "uk", "he", "el"].contains(targetBase)
        if targetIsLatin {
            for sample in samples where containsNonLatinLetters(sample) {
                return false
            }
        }

        let joined = samples.joined(separator: "\n")
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(joined)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        guard let top = hypotheses.max(by: { $0.value < $1.value }) else { return false }
        let detectedBase = top.key.rawValue.lowercased().split(separator: "-").first.map(String.init) ?? ""
        guard detectedBase == targetBase, top.value >= 0.85 else { return false }

        // Also ensure no individual longer line is clearly a different language (e.g. Spanish verse in an English pop song).
        let lineRecognizer = NLLanguageRecognizer()
        for sample in samples where sample.count >= 18 {
            lineRecognizer.reset()
            lineRecognizer.processString(sample)
            if let dominant = lineRecognizer.dominantLanguage {
                let lineBase = dominant.rawValue.lowercased().split(separator: "-").first.map(String.init) ?? ""
                let confidence = lineRecognizer.languageHypotheses(withMaximum: 1)[dominant] ?? 0
                if lineBase != targetBase && confidence >= 0.82 {
                    return false
                }
            }
        }
        return true
    }

    /// Detects the track's dominant ISO source language code offline for fallback providers
    /// that require an explicit `source|target` pair (such as MyMemory).
    private static func detectSourceLanguageCode(lines: [LyricLine], targetBase: String) -> String? {
        let samples = sampleLinesAcrossTrack(lines)
        guard !samples.isEmpty else { return nil }
        let joined = samples.joined(separator: "\n")

        var kanaCount = 0
        var hangulCount = 0
        var cjkCount = 0
        var cyrillicCount = 0
        var arabicCount = 0
        var devanagariCount = 0
        var thaiCount = 0
        for scalar in joined.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) { kanaCount += 1 }
            else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) { hangulCount += 1 }
            else if (0x3400...0x9FFF).contains(v) { cjkCount += 1 }
            else if (0x0400...0x052F).contains(v) { cyrillicCount += 1 }
            else if (0x0600...0x06FF).contains(v) { arabicCount += 1 }
            else if (0x0900...0x097F).contains(v) { devanagariCount += 1 }
            else if (0x0E00...0x0E7F).contains(v) { thaiCount += 1 }
        }
        if kanaCount >= 3 { return "ja" }
        if hangulCount >= 3 { return "ko" }
        if cjkCount >= 4 { return "zh-CN" }
        if arabicCount >= 4 { return "ar" }
        if devanagariCount >= 4 { return "hi" }
        if thaiCount >= 4 { return "th" }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(joined)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
            .sorted { $0.value > $1.value }
        for (lang, score) in hypotheses where score >= 0.25 {
            let code = lang.rawValue.lowercased()
            let base = code.split(separator: "-").first.map(String.init) ?? code
            if base != targetBase {
                return base == "zh" ? "zh-CN" : base
            }
        }
        if cyrillicCount >= 4 { return "ru" }
        return nil
    }

    private static func containsNonLatinLetters(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0370...0x052F).contains(v)       // Greek & Cyrillic
                || (0x0590...0x06FF).contains(v)   // Hebrew & Arabic
                || (0x0900...0x0E7F).contains(v)   // Indic & Thai
                || (0x1100...0x11FF).contains(v)   // Hangul Jamo
                || (0x3040...0x30FF).contains(v)   // Hiragana & Katakana
                || (0x3400...0x9FFF).contains(v)   // CJK Unified Ideographs
                || (0xAC00...0xD7AF).contains(v)   // Hangul Syllables
            {
                return true
            }
        }
        return false
    }

    private static func hasTranslatableLetters(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.letters.contains($0) }
    }

    private static func isEffectivelySame(_ a: String, _ b: String) -> Bool {
        func normalize(_ s: String) -> String {
            s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                .unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) }
                .map(String.init)
                .joined()
        }
        let na = normalize(a)
        let nb = normalize(b)
        return na.isEmpty || na == nb
    }

    // MARK: - Provider Orchestration

    private static func translateUniqueStrings(
        _ texts: [String],
        sourceHint: String?,
        targetCode: String,
        targetBase: String
    ) async -> [String: String]? {
        if Task.isCancelled { return nil }

        // Tier 1: Google Translate `client=at&dj=1` (fast, structured JSON, single POST per song).
        if !store.isCoolingDown(.googleAT),
           let map = await translateViaGoogle(texts, targetCode: targetCode, provider: .googleAT) {
            return map
        }
        if Task.isCancelled { return nil }

        // Tier 2: Google Translate `client=gtx` (secondary Google endpoint if `at` failed/cooling down).
        if !store.isCoolingDown(.googleGTX),
           let map = await translateViaGoogle(texts, targetCode: targetCode, provider: .googleGTX) {
            return map
        }
        if Task.isCancelled { return nil }

        // Tier 3: MyMemory public REST API fallback when Google endpoints are rate-limited or unreachable.
        if !store.isCoolingDown(.myMemory),
           let sourceHint,
           sourceHint.split(separator: "-").first.map(String.init) != targetBase,
           let map = await translateViaMyMemory(texts, sourceCode: sourceHint, targetCode: targetCode) {
            return map
        }

        return nil
    }

    // MARK: - Tier 1 & 2: Fast Batched Google Translate POST

    private static func translateViaGoogle(
        _ texts: [String],
        targetCode: String,
        provider: Provider
    ) async -> [String: String]? {
        // Chunk by byte budget so ~98% of songs finish in 1 single POST (~400–650 ms).
        var chunks: [[String]] = []
        var current: [String] = []
        var currentBytes = 0
        for item in texts {
            let est = item.utf8.count + 2
            if !current.isEmpty && (currentBytes + est > 3400 || current.count >= 65) {
                chunks.append(current)
                current = []
                currentBytes = 0
            }
            current.append(item)
            currentBytes += est
        }
        if !current.isEmpty { chunks.append(current) }

        var mapping: [String: String] = [:]
        mapping.reserveCapacity(texts.count)

        for chunk in chunks {
            if Task.isCancelled { return nil }
            switch await requestGoogleChunk(chunk, targetCode: targetCode, provider: provider, allowSplit: true) {
            case .ok(let translated):
                for (src, dst) in zip(chunk, translated) {
                    mapping[src] = dst
                }
            case .rateLimited:
                store.markRateLimited(provider)
                return nil
            case .failed:
                return nil
            }
        }
        return mapping.isEmpty ? nil : mapping
    }

    private static func requestGoogleChunk(
        _ lines: [String],
        targetCode: String,
        provider: Provider,
        allowSplit: Bool
    ) async -> ChunkOutcome {
        guard !lines.isEmpty else { return .ok([]) }
        if Task.isCancelled { return .failed }

        // Step 1: Fast newline-joined single batch POST.
        let joined = lines.joined(separator: "\n")
        switch await postGoogleTranslate(query: joined, targetCode: targetCode, provider: provider) {
        case .rateLimited:
            return .rateLimited
        case .failed:
            return .failed
        case .ok(let rawText):
            if let aligned = alignLineBatch(rawText, expectedCount: lines.count) {
                return .ok(aligned)
            }
        }

        if Task.isCancelled { return .failed }
        if lines.count == 1 {
            // Single line cannot misalign — normalize any embedded newline to a space.
            if case .ok(let single) = await postGoogleTranslate(query: lines[0], targetCode: targetCode, provider: provider) {
                return .ok([single.replacingOccurrences(of: "\n", with: " ")])
            }
            return .failed
        }

        // Step 2: Only reached when Step 1 returned HTTP 200 with a line-count mismatch.
        // Re-send once with explicit numeric markers so every index aligns 1:1.
        let marked = lines.enumerated().map { "[\($0.offset)] \($0.element)" }.joined(separator: "\n")
        switch await postGoogleTranslate(query: marked, targetCode: targetCode, provider: provider) {
        case .rateLimited:
            return .rateLimited
        case .failed:
            return .failed
        case .ok(let rawMarked):
            if let parsed = parseMarkedLines(rawMarked, expectedCount: lines.count) {
                return .ok(parsed)
            }
        }

        // Step 3: At most ONE non-recursive 2-way split (never exponential).
        guard allowSplit, lines.count >= 4 else { return .failed }
        let mid = lines.count / 2
        let leftRes = await requestGoogleChunk(Array(lines[..<mid]), targetCode: targetCode, provider: provider, allowSplit: false)
        guard case .ok(let left) = leftRes else { return leftRes }
        let rightRes = await requestGoogleChunk(Array(lines[mid...]), targetCode: targetCode, provider: provider, allowSplit: false)
        guard case .ok(let right) = rightRes else { return rightRes }
        return .ok(left + right)
    }

    private static func alignLineBatch(_ rawText: String, expectedCount: Int) -> [String]? {
        let normalized = rawText.replacingOccurrences(of: "\r\n", with: "\n")
        var split = normalized.components(separatedBy: "\n")
        if split.count == expectedCount {
            return split
        }
        // Google Translate occasionally appends a trailing newline on the final segment.
        if split.count == expectedCount + 1, split.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            split.removeLast()
            return split
        }
        return nil
    }

    private static func parseMarkedLines(_ raw: String, expectedCount: Int) -> [String]? {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        var result = Array(repeating: "", count: expectedCount)
        var filled = 0
        let openClosePairs: [(Character, Character)] = [("[", "]"), ("［", "］"), ("【", "】"), ("(", ")"), ("（", "）")]

        for row in normalized.components(separatedBy: "\n") {
            let trimmed = row.trimmingCharacters(in: .whitespaces)
            guard let first = trimmed.first,
                  let pair = openClosePairs.first(where: { $0.0 == first }),
                  let closeIdx = trimmed.firstIndex(of: pair.1) else { continue }
            let numSlice = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]
                .trimmingCharacters(in: .whitespaces)
            guard let idx = Int(numSlice), idx >= 0, idx < expectedCount else { continue }
            let body = trimmed[trimmed.index(after: closeIdx)...].trimmingCharacters(in: .whitespaces)
            if result[idx].isEmpty && !body.isEmpty { filled += 1 }
            if !body.isEmpty { result[idx] = body }
        }
        // Accept full matches or near-complete matches (>= 85% of lines) so one blank/punctuation line never drops the whole song.
        let minimum = expectedCount <= 3 ? expectedCount : Int(ceil(Double(expectedCount) * 0.85))
        return filled >= minimum ? result : nil
    }

    private static func postGoogleTranslate(
        query: String,
        targetCode: String,
        provider: Provider
    ) async -> FetchOutcome {
        var comps = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        var items = [
            URLQueryItem(name: "client", value: provider == .googleAT ? "at" : "gtx"),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: targetCode),
            URLQueryItem(name: "dt", value: "t"),
        ]
        if provider == .googleAT {
            items.append(URLQueryItem(name: "dj", value: "1"))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return .failed }

        guard let encodedQ = query.addingPercentEncoding(withAllowedCharacters: formAllowedChars)?
            .replacingOccurrences(of: "%20", with: "+") else {
            return .failed
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("BetterLyrics/1.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = "q=\(encodedQ)".data(using: .utf8)

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .failed
        }
        if http.statusCode == 429 || http.statusCode == 403 {
            return .rateLimited
        }
        guard (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return .failed
        }

        // `dj=1` returns a structured dictionary `{ "sentences": [{ "trans": "..." }, ...] }`.
        if let dict = json as? [String: Any],
           let sentences = dict["sentences"] as? [[String: Any]] {
            var combined = ""
            combined.reserveCapacity(query.count)
            for item in sentences {
                if let text = item["trans"] as? String {
                    combined.append(text)
                }
            }
            return combined.isEmpty ? .failed : .ok(combined)
        }

        // Legacy array format `[[["translated", "orig", ...], ...], ...]`.
        if let root = json as? [Any],
           let segments = root.first as? [Any] {
            var combined = ""
            combined.reserveCapacity(query.count)
            for seg in segments {
                if let pair = seg as? [Any], let text = pair.first as? String {
                    combined.append(text)
                }
            }
            return combined.isEmpty ? .failed : .ok(combined)
        }

        return .failed
    }

    // MARK: - Tier 3: MyMemory Public REST Fallback

    private static func translateViaMyMemory(
        _ texts: [String],
        sourceCode: String,
        targetCode: String
    ) async -> [String: String]? {
        // MyMemory enforces a 500-byte query limit per request.
        var chunks: [[String]] = []
        var current: [String] = []
        var currentBytes = 0
        for item in texts {
            let est = item.utf8.count + 2
            if !current.isEmpty && (currentBytes + est > 400 || current.count >= 12) {
                chunks.append(current)
                current = []
                currentBytes = 0
            }
            current.append(item)
            currentBytes += est
        }
        if !current.isEmpty { chunks.append(current) }

        var mapping: [String: String] = [:]
        mapping.reserveCapacity(texts.count)
        let langPair = "\(sourceCode)|\(targetCode)"

        for chunk in chunks {
            if Task.isCancelled { return nil }
            var comps = URLComponents(string: "https://api.mymemory.translated.net/get")
            comps?.queryItems = [
                URLQueryItem(name: "q", value: chunk.joined(separator: "\n")),
                URLQueryItem(name: "langpair", value: langPair),
            ]
            guard let url = comps?.url else { continue }
            var request = URLRequest(url: url)
            request.setValue("BetterLyrics/1.0", forHTTPHeaderField: "User-Agent")

            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse else {
                continue
            }
            if http.statusCode == 429 {
                store.markRateLimited(.myMemory, seconds: 300)
                break
            }
            guard (200..<300).contains(http.statusCode),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if dict["quotaFinished"] as? Bool == true {
                store.markRateLimited(.myMemory, seconds: 300)
                break
            }
            let status = (dict["responseStatus"] as? Int) ?? Int(dict["responseStatus"] as? String ?? "") ?? 0
            guard status == 200,
                  let respData = dict["responseData"] as? [String: Any],
                  let translated = respData["translatedText"] as? String,
                  !translated.isEmpty else {
                continue
            }
            if let aligned = alignLineBatch(translated, expectedCount: chunk.count) {
                for (src, dst) in zip(chunk, aligned) {
                    mapping[src] = dst
                }
            }
        }
        return mapping.isEmpty ? nil : mapping
    }
}
