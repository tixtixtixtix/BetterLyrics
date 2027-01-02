// Fetches synced lyrics via Better Lyrics (unison.betterlyrics.org, lyrics-api.boidu.dev) with LRCLib fallback,
// and precomputes exact line/word layout metrics once per width so rendering is virtualized and 120fps-smooth.
import AppKit
import Foundation

/// Strips parenthetical and bracketed text (including nested brackets) plus "- Topic" tags.
public func cleanMediaText(_ raw: String) -> String {
    let pairs: [Character: Character] = ["(": ")", "[": "]", "{": "}", "（": "）", "【": "】"]
    let closers = Set(pairs.values)
    var stack: [Character] = []
    var stripped = ""
    stripped.reserveCapacity(raw.count)
    for ch in raw {
        if let close = pairs[ch] {
            stack.append(close)
        } else if let top = stack.last, ch == top {
            stack.removeLast()
        } else if stack.isEmpty && !closers.contains(ch) {
            stripped.append(ch)
        }
    }
    let ns = stripped as NSString
    let out = topicSuffixRegex.stringByReplacingMatches(
        in: stripped,
        range: NSRange(location: 0, length: ns.length),
        withTemplate: ""
    )
    let cleaned = out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return cleaned.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
}

private let topicSuffixRegex = try! NSRegularExpression(pattern: #"\s*[-–—]\s*topic\b"#, options: .caseInsensitive)

public struct LyricSpan: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let text: String
    public let trailingSpace: Bool

    public init(start: Double, end: Double, text: String, trailingSpace: Bool) {
        self.start = start
        self.end = end
        self.text = text
        self.trailingSpace = trailingSpace
    }
}

public struct LyricWord: Identifiable, Equatable, Sendable {
    public let id: Int
    public let spans: [LyricSpan]
    public var start: Double { spans.first?.start ?? 0 }
    public var end: Double { spans.last?.end ?? start }
    public var text: String { spans.map(\.text).joined() }

    public init(id: Int, spans: [LyricSpan]) {
        self.id = id
        self.spans = spans
    }
}

public enum LyricAlignment: Equatable, Sendable {
    case leading
    case trailing
}

public struct BackgroundVocal: Equatable, Sendable {
    public let start: Double
    public let end: Double?
    public let text: String
    public let spans: [LyricSpan]
    public let words: [LyricWord]

    public init(start: Double, end: Double?, text: String, spans: [LyricSpan]) {
        self.start = start
        self.end = end
        self.text = text
        self.spans = spans
        self.words = LyricLine.groupWords(spans)
    }

    public var hasWordTiming: Bool { !spans.isEmpty }
}

public struct LyricLine: Identifiable, Equatable, Sendable {
    public let id: Int
    public let start: Double
    public let end: Double?
    public let text: String
    public let spans: [LyricSpan]
    public let words: [LyricWord]
    public let alignment: LyricAlignment
    public let isBackgroundOnly: Bool
    public let background: BackgroundVocal?
    /// Native translations embedded in TTML (`ttm:role="x-translation"`), keyed by lowercased language code (`""` if unspecified).
    public let embeddedTranslations: [String: String]

    public init(
        id: Int,
        start: Double,
        end: Double?,
        text: String,
        spans: [LyricSpan],
        alignment: LyricAlignment = .leading,
        isBackgroundOnly: Bool = false,
        background: BackgroundVocal? = nil,
        embeddedTranslations: [String: String] = [:]
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
        self.spans = spans
        self.words = Self.groupWords(spans)
        self.alignment = alignment
        self.isBackgroundOnly = isBackgroundOnly
        self.background = background
        self.embeddedTranslations = embeddedTranslations
    }

    public var hasWordTiming: Bool { !spans.isEmpty }

    var backingVocalStart: Double? {
        if let background, !background.text.isEmpty {
            return background.spans.first?.start ?? background.start
        }
        return isBackgroundOnly ? (spans.first?.start ?? start) : nil
    }

    public static func groupWords(_ spans: [LyricSpan]) -> [LyricWord] {
        guard !spans.isEmpty else { return [] }
        var result: [LyricWord] = []
        var current: [LyricSpan] = []
        for span in spans {
            current.append(span)
            if span.trailingSpace {
                result.append(LyricWord(id: result.count, spans: current))
                current = []
            }
        }
        if !current.isEmpty {
            result.append(LyricWord(id: result.count, spans: current))
        }
        return result
    }
}

/// Lyrics data providers queried by `LyricsClient`, along with canonical attribution links.
public enum LyricsProvider: String, CaseIterable, Identifiable, Sendable, Equatable {
    case unison
    case betterLyrics
    case lyricsPlus
    case lrclib

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .unison: return "Unison"
        case .betterLyrics: return "Better Lyrics"
        case .lyricsPlus: return "LyricsPlus"
        case .lrclib: return "LRCLIB"
        }
    }

    public var subtitle: String {
        switch self {
        case .unison: return "Community-submitted word-synced TTML lyrics."
        case .betterLyrics: return "Synchronized TTML lyrics API."
        case .lyricsPlus: return "Multi-source word-synced TTML lyrics backend."
        case .lrclib: return "Open synced and plain lyrics catalog."
        }
    }

    public var websiteURL: URL? {
        switch self {
        case .unison: return URL(string: "https://unison.betterlyrics.org")
        case .betterLyrics: return URL(string: "https://betterlyrics.org")
        case .lyricsPlus: return nil
        case .lrclib: return URL(string: "https://lrclib.net")
        }
    }

    public var repositoryURL: URL {
        switch self {
        case .unison: return URL(string: "https://github.com/better-lyrics/unison")!
        case .betterLyrics: return URL(string: "https://github.com/better-lyrics/api")!
        case .lyricsPlus: return URL(string: "https://github.com/ibratabian17/LyricsPlus")!
        case .lrclib: return URL(string: "https://github.com/tranxuanthang/lrclib")!
        }
    }
}

/// Per-track attribution shown at the end of the lyrics scroll.
public struct LyricsCredit: Equatable, Sendable {
    public let provider: LyricsProvider
    /// Submitter display name (included for Unison submissions).
    public let submitter: String?
    /// Optional upstream source reported by multi-backend aggregators such as LyricsPlus.
    public let upstreamSource: String?

    public init(provider: LyricsProvider, submitter: String? = nil, upstreamSource: String? = nil) {
        self.provider = provider
        let cleanSub = submitter?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.submitter = (cleanSub?.isEmpty == false) ? cleanSub : nil
        let cleanSrc = upstreamSource?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.upstreamSource = (cleanSrc?.isEmpty == false) ? cleanSrc : nil
    }

    public var displayLine: String {
        switch provider {
        case .unison:
            if let submitter {
                return "Lyrics via Unison · Submitted by \(submitter)"
            }
            return "Lyrics via Unison"
        case .betterLyrics:
            return "Lyrics via Better Lyrics"
        case .lyricsPlus:
            if let upstreamSource {
                return "Lyrics via LyricsPlus (\(upstreamSource))"
            }
            return "Lyrics via LyricsPlus"
        case .lrclib:
            return "Lyrics via LRCLIB"
        }
    }
}

/// An instrumental intro or mid-song break where Apple Music displays 3 sequential progress dots.
public struct InstrumentalInterlude: Equatable, Sendable {
    public let upcomingLineIndex: Int
    public let start: Double
    public let end: Double
    public let alignment: LyricAlignment
}

public enum LyricsState: Equatable, Sendable {
    case idle
    case loading
    case loaded([LyricLine], synced: Bool, credit: LyricsCredit? = nil)
    case unavailable

    public var lines: [LyricLine] {
        if case .loaded(let lines, _, _) = self { return lines }
        return []
    }

    public var isSynced: Bool {
        if case .loaded(_, let synced, _) = self { return synced }
        return false
    }

    public var credit: LyricsCredit? {
        if case .loaded(_, _, let credit) = self { return credit }
        return nil
    }

    private static func effectiveEnd(of line: LyricLine, nextStart: Double?) -> Double? {
        let explicit = max(line.end ?? 0, line.background?.end ?? 0)
        if explicit > 0 { return explicit }
        let spanEnd = max(line.spans.last?.end ?? 0, line.background?.spans.last?.end ?? 0)
        if spanEnd > line.start { return spanEnd }
        // Plain LRC lines without explicit end timestamps: only infer a break on genuinely long gaps (>= 8s).
        if let nextStart, nextStart - line.start >= 8.0 {
            return line.start + 3.5
        }
        return nil
    }

    /// The line index currently being sung at `time`, or nil during an intro or long instrumental break.
    public func activeIndex(at time: Double) -> Int? {
        guard case .loaded(let lines, true, _) = self, !lines.isEmpty else { return nil }
        let t = time + 0.06
        var lo = 0, hi = lines.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].start <= t {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard found >= 0 else { return nil }
        let nextStart: Double? = (found + 1 < lines.count) ? lines[found + 1].start : nil
        // A short interjection can end before the lead it overlaps. Keep the release
        // grace period on the last voice to finish, not the last voice to start.
        if var end = Self.effectiveEnd(of: lines[found], nextStart: nextStart) {
            if t >= end {
                for i in (0..<found).reversed() {
                    guard let priorEnd = Self.effectiveEnd(of: lines[i], nextStart: nil) else { continue }
                    if priorEnd > t { return i }
                    if priorEnd > end { found = i; end = priorEnd }
                }
            }
            if let nextStart {
                if t > end + 0.85, nextStart - end >= 4.0 { return nil }
            } else if t > end + 3.5 {
                return nil
            }
        }
        return found
    }

    /// Active instrumental interlude (intro or >= 4 s mid-song break) at `time`, or nil while singing.
    public func instrumentalInterlude(at time: Double) -> InstrumentalInterlude? {
        guard case .loaded(let lines, true, _) = self, !lines.isEmpty else { return nil }
        guard activeIndex(at: time) == nil else { return nil }
        let t = time + 0.06

        // Intro instrumental before line 0
        if t < lines[0].start {
            let introEnd = lines[0].start - 0.06
            guard introEnd >= 3.5, time < introEnd else { return nil }
            return InstrumentalInterlude(
                upcomingLineIndex: 0,
                start: 0.0,
                end: introEnd,
                alignment: lines[0].alignment
            )
        }

        // Mid-song instrumental break between lines[nextIdx - 1] and lines[nextIdx]
        guard let nextIdx = lines.firstIndex(where: { $0.start > t }), nextIdx > 0 else { return nil }
        let next = lines[nextIdx]
        guard let prevEnd = lines[..<nextIdx].lazy.compactMap({ Self.effectiveEnd(of: $0, nextStart: next.start) }).max(),
              next.start - prevEnd >= 4.0 else {
            return nil
        }
        let gapStart = prevEnd + 0.85
        let gapEnd = next.start - 0.06
        guard gapEnd - gapStart >= 2.2, t >= gapStart, time < gapEnd else { return nil }
        return InstrumentalInterlude(
            upcomingLineIndex: nextIdx,
            start: gapStart,
            end: gapEnd,
            alignment: next.alignment
        )
    }

    /// All lines currently being sung at `time`: returns a single line for sequential lyrics, and multiple lines only
    /// when a previous line (or its background vocal) truly overlaps past the start of a later line and is still active.
    public func activeIndices(at time: Double) -> Set<Int> {
        guard case .loaded(let lines, true, _) = self, !lines.isEmpty else { return [] }
        guard let latest = activeIndex(at: time) else { return [] }
        let t = time + 0.06
        let latestStart = lines[latest].start
        var result: Set<Int> = [latest]
        var i = latest - 1
        while i >= 0 {
            let line = lines[i]
            let explicitEnd = Self.effectiveEnd(of: line, nextStart: nil) ?? 0
            if line.start <= t, explicitEnd > latestStart + 0.05, t < explicitEnd {
                result.insert(i)
            }
            i -= 1
        }
        return result
    }

    /// Line index to keep centered in the stage (falls back to the upcoming line during intros/breaks).
    public func focusIndex(at time: Double) -> Int? {
        guard case .loaded(let lines, true, _) = self, !lines.isEmpty else { return nil }
        if let active = activeIndex(at: time) { return active }
        if let next = lines.firstIndex(where: { $0.start > time }) { return next }
        return lines.count - 1
    }

    /// Exact next song timestamp (> `time`) at which `activeIndex`, `activeIndices`, `focusIndex`,
    /// or `instrumentalInterlude` can change, allowing the stage to sleep with 0% CPU between transitions.
    public func nextTransitionTime(after time: Double) -> Double? {
        guard case .loaded(let lines, true, _) = self, !lines.isEmpty else { return nil }
        let lead = 0.06
        let t = time + lead
        var lo = 0, hi = lines.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].start <= t {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }

        var earliest: Double?
        func consider(_ candidate: Double) {
            guard candidate > time else { return }
            if let current = earliest {
                if candidate < current { earliest = candidate }
            } else {
                earliest = candidate
            }
        }

        // Next line activation (and focus / interlude handoff).
        let nextIdx = found + 1
        if nextIdx < lines.count {
            consider(lines[nextIdx].start - lead)
            consider(lines[nextIdx].start)
        }

        if found >= 0 {
            let nextStart: Double? = (found + 1 < lines.count) ? lines[found + 1].start : nil
            if let end = Self.effectiveEnd(of: lines[found], nextStart: nextStart) {
                if let nextStart {
                    if nextStart - end >= 4.0 {
                        consider(end + 0.85 - lead)
                    }
                } else {
                    consider(end + 3.5 - lead)
                }
            }
            if let end = Self.effectiveEnd(of: lines[found], nextStart: nil) { consider(end - lead) }
            // Include sustained vocals across several interjections.
            let latestStart = lines[found].start
            var i = found - 1
            while i >= 0 {
                let line = lines[i]
                let explicitEnd = Self.effectiveEnd(of: line, nextStart: nil) ?? 0
                if explicitEnd > latestStart + 0.05 {
                    consider(explicitEnd - lead)
                    if let nextStart {
                        if nextStart - explicitEnd >= 4 { consider(explicitEnd + 0.85 - lead) }
                    } else {
                        consider(explicitEnd + 3.5 - lead)
                    }
                }
                i -= 1
            }
        }

        return earliest
    }
}

// MARK: Precomputed AppKit font layout (zero SwiftUI onGeometryChange / WordFlowLayout overhead)

public struct PlacedSpan: Sendable {
    public let span: LyricSpan
    public let x: CGFloat
    public let y: CGFloat
    public let width: CGFloat
    public let height: CGFloat
}

public struct PlacedPhrase: Sendable {
    public let y: CGFloat
    public let height: CGFloat
    public let minX: CGFloat
    public let maxX: CGFloat
    public let start: Double
    public let end: Double
    public let spans: [PlacedSpan]

    /// Continuous wave-front X coordinate across this phrase (smooth 50ms entry, 1:1 per-span & inter-word glide,
    /// smooth 90ms exit) so the mask never jumps at word starts, boundaries, or ends.
    public func waveX(at now: Double, halfFeather: CGFloat) -> CGFloat {
        let lead = 0.05
        let tail = 0.09
        if now <= start - lead { return minX - halfFeather }
        if now < start {
            let u = (now - (start - lead)) / lead
            return (minX - halfFeather) + halfFeather * u
        }
        if now >= end + tail { return maxX + 4 + halfFeather }
        if now > end {
            let u = (now - end) / tail
            return maxX + (4 + halfFeather) * u
        }
        for i in 0..<spans.count {
            let sp = spans[i]
            if now <= sp.span.start {
                if i == 0 { return minX }
                let prev = spans[i - 1]
                let prevEndX = prev.x + prev.width
                let gap = max(0.001, sp.span.start - prev.span.end)
                let u = min(1, max(0, (now - prev.span.end) / gap))
                return prevEndX + (sp.x - prevEndX) * u
            }
            if now <= sp.span.end {
                let dur = max(0.001, sp.span.end - sp.span.start)
                let u = min(1, max(0, (now - sp.span.start) / dur))
                return sp.x + sp.width * u
            }
        }
        return maxX
    }
}

public struct PlacedBlock: Sendable {
    public let originY: CGFloat
    public let height: CGFloat
    public let wrappedText: String
    public let spans: [PlacedSpan]
    public let phrases: [PlacedPhrase]
}

public struct PlacedLine: Sendable {
    public let id: Int
    public let originY: CGFloat
    public let height: CGFloat
    public let midY: CGFloat
    public let alignment: LyricAlignment
    public let isBackgroundOnly: Bool
    public let main: PlacedBlock?
    public let translation: PlacedBlock?
    public let background: PlacedBlock?
}

/// Cumulative height removed by unrevealed backing vocals. The expensive text
/// layout stays cached; this projection changes only at vocal starts or seeks.
struct BackingVocalLayout {
    var removedBefore: [CGFloat] = []

    func shift(before index: Int) -> CGFloat {
        removedBefore.isEmpty ? 0 : removedBefore[index]
    }

    func hiddenHeight(at index: Int) -> CGFloat {
        shift(before: index + 1) - shift(before: index)
    }

    var removedHeight: CGFloat { removedBefore.last ?? 0 }
}

@MainActor
public final class LyricsLayout {
    public let width: CGFloat
    public let contentWidth: CGFloat
    public let lines: [PlacedLine]
    public let totalHeight: CGFloat
    public let fontSize: CGFloat
    public let bgFontSize: CGFloat
    public let translationFontSize: CGFloat
    public let nsFont: NSFont
    public let bgNSFont: NSFont
    public let translationNSFont: NSFont
    private let backingStarts: [Double?]
    private var backingProjection: (through: Double?, layout: BackingVocalLayout)?

    public static let fontSize: CGFloat = 19
    public static let miniPlayerFontScale: CGFloat = 1.16
    public static let tracking: CGFloat = -0.25
    public static let rowGap: CGFloat = 3
    public static let bgFontSize: CGFloat = 13.5
    public static let bgTracking: CGFloat = -0.1
    public static let bgRowGap: CGFloat = 2
    public static let bgTopGap: CGFloat = 4
    public static let translationTracking: CGFloat = -0.1
    public static let translationRowGap: CGFloat = 2
    public static let translationTopGap: CGFloat = 3
    public static let lineGap: CGFloat = 14
    public static let horizontalPadding: CGFloat = 15
    public static let topPadding: CGFloat = 16
    public static let bottomPadding: CGFloat = 20

    public static let nsFont: NSFont = .systemFont(ofSize: fontSize, weight: .bold)
    public static let bgNSFont: NSFont = .systemFont(ofSize: bgFontSize, weight: .semibold)

    private struct RevisionCacheKey: Hashable {
        let revision: Int
        let translationRevision: Int
        let width: Int
        let scaleBucket: Int
        let bgScaleBucket: Int
        let translationScaleBucket: Int
        let weightRaw: Int
        let translationWeightRaw: Int
    }

    // Bounded multi-entry caches so simultaneous shelf widget + pop-out + mini player widths never thrash each other.
    // The revisionless public overload cannot identify content cheaply.
    private static var revCacheOrder: [RevisionCacheKey] = []
    private static var revCacheEntries: [RevisionCacheKey: LyricsLayout] = [:]

    /// Fast zero-allocation cache lookup keyed by monotonic lyrics/translation revisions, width, font scales, and weights.
    public static func cached(
        for lines: [LyricLine],
        revision: Int,
        width: CGFloat,
        fontScale: CGFloat = 1.0,
        bgScale: CGFloat = 0.65,
        weight: LyricFontWeightOption = .bold,
        translations: [Int: String] = [:],
        translationRevision: Int = 0,
        translationScale: CGFloat = 0.65,
        translationWeight: LyricFontWeightOption = .medium
    ) -> LyricsLayout {
        let bucketWidth = max(80, width.rounded())
        let scaleBucket = Int((fontScale * 100).rounded())
        let bgScaleBucket = Int((bgScale * 100).rounded())
        let hasTranslations = !translations.isEmpty
        let trRev = hasTranslations ? translationRevision : 0
        let trScaleBucket = hasTranslations ? Int((translationScale * 100).rounded()) : 0
        let trWeightRaw = hasTranslations ? translationWeight.rawValue : -1
        let key = RevisionCacheKey(
            revision: revision,
            translationRevision: trRev,
            width: Int(bucketWidth),
            scaleBucket: scaleBucket,
            bgScaleBucket: bgScaleBucket,
            translationScaleBucket: trScaleBucket,
            weightRaw: weight.rawValue,
            translationWeightRaw: trWeightRaw
        )
        if let hit = revCacheEntries[key] { return hit }
        let built = LyricsLayout(
            lines: lines,
            width: bucketWidth,
            fontScale: fontScale,
            bgScale: bgScale,
            weight: weight,
            translations: translations,
            translationScale: translationScale,
            translationWeight: translationWeight
        )
        if revCacheOrder.count >= 20, let oldest = revCacheOrder.first {
            revCacheOrder.removeFirst()
            revCacheEntries.removeValue(forKey: oldest)
        }
        revCacheOrder.append(key)
        revCacheEntries[key] = built
        return built
    }

    public static func cached(
        for lines: [LyricLine],
        width: CGFloat,
        fontScale: CGFloat = 1.0,
        bgScale: CGFloat = 0.65,
        weight: LyricFontWeightOption = .bold,
        translations: [Int: String] = [:],
        translationScale: CGFloat = 0.65,
        translationWeight: LyricFontWeightOption = .medium
    ) -> LyricsLayout {
        let bucketWidth = max(80, width.rounded())
        // Avoid reusing another song that happens to share the first and last lines.
        let built = LyricsLayout(
            lines: lines,
            width: bucketWidth,
            fontScale: fontScale,
            bgScale: bgScale,
            weight: weight,
            translations: translations,
            translationScale: translationScale,
            translationWeight: translationWeight
        )
        return built
    }

    private struct StyleMetrics {
        let attrs: [NSAttributedString.Key: Any]
        let blockAttrs: [NSAttributedString.Key: Any]
        let spaceWidth: CGFloat
        let rowHeight: CGFloat
        let rowStep: CGFloat
    }

    private static func makeStyle(font: NSFont, tracking: CGFloat, rowGap: CGFloat, space: CGFloat, rowHeight: CGFloat) -> StyleMetrics {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = rowGap
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .kern: tracking]
        let blockAttrs: [NSAttributedString.Key: Any] = [.font: font, .kern: tracking, .paragraphStyle: para]
        return StyleMetrics(attrs: attrs, blockAttrs: blockAttrs, spaceWidth: space, rowHeight: rowHeight, rowStep: rowHeight + rowGap)
    }

    /// Breaks a single over-wide word or span into chunks that each fit within `maxWidth`,
    /// preferring natural break characters (`-`, `–`, `—`, `/`) before falling back to character breaks.
    private static func splitOverwideToken(_ text: String, maxWidth: CGFloat, attrs: [NSAttributedString.Key: Any]) -> [String] {
        guard !text.isEmpty else { return [] }
        if (text as NSString).size(withAttributes: attrs).width <= maxWidth {
            return [text]
        }
        let chars = Array(text)
        var chunks: [String] = []
        var start = 0
        while start < chars.count {
            // Binary search for the longest prefix starting at `start` that fits within `maxWidth`.
            var lo = start + 1
            var hi = chars.count
            var best = start + 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                let candidate = String(chars[start..<mid])
                let w = (candidate as NSString).size(withAttributes: attrs).width
                if w <= maxWidth {
                    best = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            var end = best
            // If we didn't reach the end of the token, prefer breaking right after a hyphen or slash.
            if end < chars.count {
                let minBreak = start + max(1, (end - start) / 2)
                for i in stride(from: end - 1, through: minBreak, by: -1) {
                    let c = chars[i]
                    if c == "-" || c == "–" || c == "—" || c == "/" {
                        end = i + 1
                        break
                    }
                }
            }
            chunks.append(String(chars[start..<end]))
            start = end
        }
        return chunks
    }

    private static func layoutBlock(
        text: String,
        words: [LyricWord],
        originY: CGFloat,
        alignment: LyricAlignment,
        wrapWidth: CGFloat,
        fullWidth: CGFloat,
        style: StyleMetrics
    ) -> PlacedBlock {
        if !words.isEmpty {
            var spansOut: [PlacedSpan] = []
            spansOut.reserveCapacity(words.count * 2)
            var rows: [String] = []
            var currentRowParts: [String] = []
            var currentRowSpans: [PlacedSpan] = []
            var x: CGFloat = 0
            var row = 0

            func flushRow() {
                guard !currentRowSpans.isEmpty else { return }
                let rowWidth = currentRowSpans.map { $0.x + $0.width }.max() ?? 0
                let shift = alignment == .trailing ? max(0, fullWidth - rowWidth) : 0
                for sp in currentRowSpans {
                    spansOut.append(PlacedSpan(span: sp.span, x: sp.x + shift, y: sp.y, width: sp.width, height: sp.height))
                }
                rows.append(currentRowParts.joined())
                currentRowParts.removeAll(keepingCapacity: true)
                currentRowSpans.removeAll(keepingCapacity: true)
            }

            func nextRow() {
                flushRow()
                x = 0
                row += 1
            }

            for word in words {
                var widths: [CGFloat] = []
                widths.reserveCapacity(word.spans.count)
                var wordWidth: CGFloat = 0
                for sp in word.spans {
                    let w = (sp.text as NSString).size(withAttributes: style.attrs).width
                    widths.append(w)
                    wordWidth += w
                }
                if x > 0, x + wordWidth > wrapWidth {
                    nextRow()
                }

                if wordWidth <= wrapWidth {
                    let y = CGFloat(row) * style.rowStep
                    if !currentRowParts.isEmpty { currentRowParts.append(" ") }
                    var sx = x
                    for (idx, sp) in word.spans.enumerated() {
                        let w = widths[idx]
                        currentRowSpans.append(PlacedSpan(span: sp, x: sx, y: y, width: w, height: style.rowHeight))
                        sx += w
                    }
                    currentRowParts.append(word.text)
                    x += wordWidth + style.spaceWidth
                } else {
                    // Single word exceeds the available line width: wrap cleanly across spans or characters
                    // while preserving exact proportional word-sweep timestamps on every wrapped line.
                    if !currentRowParts.isEmpty { currentRowParts.append(" ") }
                    for (idx, sp) in word.spans.enumerated() {
                        let spW = widths[idx]
                        if spW <= wrapWidth {
                            if x > 0, x + spW > wrapWidth {
                                nextRow()
                            }
                            let y = CGFloat(row) * style.rowStep
                            currentRowSpans.append(PlacedSpan(span: sp, x: x, y: y, width: spW, height: style.rowHeight))
                            currentRowParts.append(sp.text)
                            x += spW
                        } else {
                            let chunks = splitOverwideToken(sp.text, maxWidth: wrapWidth, attrs: style.attrs)
                            let totalChars = max(1, chunks.reduce(0) { $0 + $1.count })
                            let spanDur = max(0.0, sp.end - sp.start)
                            var charCursor = 0
                            for (cIdx, chunk) in chunks.enumerated() {
                                let cw = (chunk as NSString).size(withAttributes: style.attrs).width
                                if x > 0, x + cw > wrapWidth {
                                    nextRow()
                                }
                                let cStart = sp.start + spanDur * (Double(charCursor) / Double(totalChars))
                                charCursor += chunk.count
                                let cEnd = sp.start + spanDur * (Double(charCursor) / Double(totalChars))
                                let isLastChunk = (cIdx == chunks.count - 1)
                                let piece = LyricSpan(
                                    start: cStart,
                                    end: cEnd,
                                    text: chunk,
                                    trailingSpace: isLastChunk ? sp.trailingSpace : false
                                )
                                let y = CGFloat(row) * style.rowStep
                                currentRowSpans.append(PlacedSpan(span: piece, x: x, y: y, width: cw, height: style.rowHeight))
                                currentRowParts.append(chunk)
                                x += cw
                                if !isLastChunk {
                                    nextRow()
                                }
                            }
                        }
                    }
                    x += style.spaceWidth
                }
            }
            flushRow()
            let h = CGFloat(row) * style.rowStep + style.rowHeight
            let phrases = buildPhrases(from: spansOut)
            return PlacedBlock(originY: originY, height: h, wrappedText: rows.joined(separator: "\n"), spans: spansOut, phrases: phrases)
        } else {
            // Wrap plain/line-synced text explicitly so multi-singer channels and over-wide single words never clip.
            let rawWords = text.split(whereSeparator: \.isWhitespace).map(String.init)
            var rows: [String] = []
            var current: [String] = []
            var x: CGFloat = 0
            for word in rawWords {
                let w = (word as NSString).size(withAttributes: style.attrs).width
                if x > 0, x + w > wrapWidth {
                    rows.append(current.joined(separator: " "))
                    current.removeAll(keepingCapacity: true)
                    x = 0
                }
                if w <= wrapWidth {
                    current.append(word)
                    x += w + style.spaceWidth
                } else {
                    let chunks = splitOverwideToken(word, maxWidth: wrapWidth, attrs: style.attrs)
                    for (cIdx, chunk) in chunks.enumerated() {
                        let cw = (chunk as NSString).size(withAttributes: style.attrs).width
                        if cIdx < chunks.count - 1 {
                            rows.append(chunk)
                        } else {
                            current.append(chunk)
                            x = cw + style.spaceWidth
                        }
                    }
                }
            }
            if !current.isEmpty { rows.append(current.joined(separator: " ")) }
            let wrapped = rows.isEmpty ? text : rows.joined(separator: "\n")
            let h = max(style.rowHeight, CGFloat(max(1, rows.count) - 1) * style.rowStep + style.rowHeight)
            return PlacedBlock(originY: originY, height: h, wrappedText: wrapped, spans: [], phrases: [])
        }
    }

    /// Groups consecutive spans on the same visual row (without a long vocal pause between them) into a single
    /// continuous sweep phrase so the soft gradient mask glides seamlessly across word boundaries.
    private static func buildPhrases(from spans: [PlacedSpan]) -> [PlacedPhrase] {
        guard !spans.isEmpty else { return [] }
        var result: [PlacedPhrase] = []
        var bucket: [PlacedSpan] = [spans[0]]

        func finishBucket() {
            guard let first = bucket.first else { return }
            let minX = bucket.map(\.x).min() ?? first.x
            let maxX = bucket.map { $0.x + $0.width }.max() ?? (first.x + first.width)
            let start = bucket.map(\.span.start).min() ?? first.span.start
            let end = bucket.map(\.span.end).max() ?? first.span.end
            result.append(PlacedPhrase(
                y: first.y,
                height: first.height,
                minX: minX,
                maxX: maxX,
                start: start,
                end: end,
                spans: bucket
            ))
        }

        for i in 1..<spans.count {
            let prev = spans[i - 1]
            let cur = spans[i]
            let sameRow = abs(cur.y - prev.y) < 0.5
            let continuous = cur.span.start - prev.span.end <= 0.16 && cur.x >= prev.x
            if sameRow && continuous {
                bucket.append(cur)
            } else {
                finishBucket()
                bucket = [cur]
            }
        }
        finishBucket()
        return result
    }

    private init(
        lines: [LyricLine],
        width: CGFloat,
        fontScale: CGFloat = 1.0,
        bgScale: CGFloat = 0.65,
        weight: LyricFontWeightOption = .bold,
        translations: [Int: String] = [:],
        translationScale: CGFloat = 0.65,
        translationWeight: LyricFontWeightOption = .medium
    ) {
        self.width = width
        let resolvedFontSize = (Self.fontSize * fontScale).rounded(.toNearestOrAwayFromZero)
        let resolvedBgFontSize = max(9, (resolvedFontSize * bgScale).rounded(.toNearestOrAwayFromZero))
        let resolvedTrFontSize = max(9, (resolvedFontSize * translationScale).rounded(.toNearestOrAwayFromZero))
        let resolvedMainFont = NSFont.systemFont(ofSize: resolvedFontSize, weight: weight.nsFontWeight)
        let resolvedBgFont = NSFont.systemFont(ofSize: resolvedBgFontSize, weight: weight.bgNSFontWeight)
        let resolvedTrFont = NSFont.systemFont(ofSize: resolvedTrFontSize, weight: translationWeight.nsFontWeight)
        self.fontSize = resolvedFontSize
        self.bgFontSize = resolvedBgFontSize
        self.translationFontSize = resolvedTrFontSize
        self.nsFont = resolvedMainFont
        self.bgNSFont = resolvedBgFont
        self.translationNSFont = resolvedTrFont

        let fullWidth = max(60, width - 2 * Self.horizontalPadding)
        self.contentWidth = fullWidth
        let hasMultipleSingers = lines.contains { $0.alignment == .trailing }
        // In duets, give each singer ~86% width so left vs right alignment reads unmistakably even on longer lines.
        let wrapWidth = max(60, (hasMultipleSingers ? floor(fullWidth * 0.86) : fullWidth) - 4)

        let mainAttrs: [NSAttributedString.Key: Any] = [.font: resolvedMainFont, .kern: Self.tracking]
        let bgAttrs: [NSAttributedString.Key: Any] = [.font: resolvedBgFont, .kern: Self.bgTracking]
        let trAttrs: [NSAttributedString.Key: Any] = [.font: resolvedTrFont, .kern: Self.translationTracking]
        let mainSpace = (" " as NSString).size(withAttributes: mainAttrs).width
        let bgSpace = (" " as NSString).size(withAttributes: bgAttrs).width
        let trSpace = (" " as NSString).size(withAttributes: trAttrs).width
        let mainRowHeight = ceil(resolvedMainFont.ascender - resolvedMainFont.descender + resolvedMainFont.leading)
        let bgRowHeight = ceil(resolvedBgFont.ascender - resolvedBgFont.descender + resolvedBgFont.leading)
        let trRowHeight = ceil(resolvedTrFont.ascender - resolvedTrFont.descender + resolvedTrFont.leading)
        let mainStyle = Self.makeStyle(font: resolvedMainFont, tracking: Self.tracking, rowGap: Self.rowGap, space: mainSpace, rowHeight: mainRowHeight)
        let bgStyle = Self.makeStyle(font: resolvedBgFont, tracking: Self.bgTracking, rowGap: Self.bgRowGap, space: bgSpace, rowHeight: bgRowHeight)
        let trStyle = Self.makeStyle(font: resolvedTrFont, tracking: Self.translationTracking, rowGap: Self.translationRowGap, space: trSpace, rowHeight: trRowHeight)

        var placed: [PlacedLine] = []
        placed.reserveCapacity(lines.count)
        var cursorY = Self.topPadding

        for line in lines {
            let trText = translations[line.id]?.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isBackgroundOnly {
                let bgWords = line.background?.words ?? line.words
                let bgText = line.background?.text ?? line.text
                let bgBlock = Self.layoutBlock(
                    text: bgText,
                    words: bgWords,
                    originY: 0,
                    alignment: line.alignment,
                    wrapWidth: wrapWidth,
                    fullWidth: fullWidth,
                    style: bgStyle
                )
                var trBlock: PlacedBlock?
                var totalH = bgBlock.height
                if let trText, !trText.isEmpty {
                    let block = Self.layoutBlock(
                        text: trText,
                        words: [],
                        originY: bgBlock.height + Self.translationTopGap,
                        alignment: line.alignment,
                        wrapWidth: wrapWidth,
                        fullWidth: fullWidth,
                        style: trStyle
                    )
                    trBlock = block
                    totalH = block.originY + block.height
                }
                placed.append(PlacedLine(
                    id: line.id,
                    originY: cursorY,
                    height: totalH,
                    midY: cursorY + totalH / 2,
                    alignment: line.alignment,
                    isBackgroundOnly: true,
                    main: nil,
                    translation: trBlock,
                    background: bgBlock
                ))
                cursorY += totalH + Self.lineGap
            } else {
                let mainBlock = Self.layoutBlock(
                    text: line.text,
                    words: line.words,
                    originY: 0,
                    alignment: line.alignment,
                    wrapWidth: wrapWidth,
                    fullWidth: fullWidth,
                    style: mainStyle
                )
                var trBlock: PlacedBlock?
                var totalH = mainBlock.height
                if let trText, !trText.isEmpty {
                    let block = Self.layoutBlock(
                        text: trText,
                        words: [],
                        originY: totalH + Self.translationTopGap,
                        alignment: line.alignment,
                        wrapWidth: wrapWidth,
                        fullWidth: fullWidth,
                        style: trStyle
                    )
                    trBlock = block
                    totalH = block.originY + block.height
                }
                var bgBlock: PlacedBlock?
                if let bg = line.background, !bg.text.isEmpty {
                    let block = Self.layoutBlock(
                        text: bg.text,
                        words: bg.words,
                        originY: totalH + Self.bgTopGap,
                        alignment: line.alignment,
                        wrapWidth: wrapWidth,
                        fullWidth: fullWidth,
                        style: bgStyle
                    )
                    bgBlock = block
                    totalH = block.originY + block.height
                }
                placed.append(PlacedLine(
                    id: line.id,
                    originY: cursorY,
                    height: totalH,
                    midY: cursorY + totalH / 2,
                    alignment: line.alignment,
                    isBackgroundOnly: false,
                    main: mainBlock,
                    translation: trBlock,
                    background: bgBlock
                ))
                cursorY += totalH + Self.lineGap
            }
        }

        self.lines = placed
        self.backingStarts = lines.map(\.backingVocalStart)
        self.totalHeight = max(Self.topPadding, cursorY - Self.lineGap + Self.bottomPadding)
    }

    func backingVocalLayout(through time: Double?) -> BackingVocalLayout {
        if let backingProjection, backingProjection.through == time { return backingProjection.layout }
        var offsets: [CGFloat] = [0]
        offsets.reserveCapacity(lines.count + 1)
        var removed: CGFloat = 0
        for (index, line) in lines.enumerated() {
            if let start = backingStarts[index], start.isFinite, time.map({ start > $0 }) ?? true {
                if line.main != nil, let bg = line.background {
                    // Collapse ONLY the backing vocal slot so translations remain visible and unaffected.
                    removed += Self.bgTopGap + bg.height
                } else if line.isBackgroundOnly {
                    removed += line.height + Self.lineGap
                }
            }
            offsets.append(removed)
        }
        let projection = BackingVocalLayout(removedBefore: offsets)
        backingProjection = (time, projection)
        return projection
    }

    /// Returns the index range of lines that intersect `[minY, maxY]` in content coordinates.
    public func visibleRange(minY: CGFloat, maxY: CGFloat) -> Range<Int> {
        visibleRange(minY: minY, maxY: maxY, backing: BackingVocalLayout())
    }

    func visibleRange(minY: CGFloat, maxY: CGFloat, backing: BackingVocalLayout) -> Range<Int> {
        guard !lines.isEmpty else { return 0..<0 }
        var lo = 0, hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let bottom = lines[mid].originY - backing.shift(before: mid) + max(0, lines[mid].height - backing.hiddenHeight(at: mid))
            if bottom < minY { lo = mid + 1 } else { hi = mid }
        }
        let start = lo
        lo = start; hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].originY - backing.shift(before: mid) <= maxY { lo = mid + 1 } else { hi = mid }
        }
        return start..<lo
    }
}

// MARK: Bracket-to-background extraction

private let lyricBracketPairs: [Character: Character] = ["(": ")", "[": "]", "{": "}", "（": "）", "【": "】"]
private let lyricBracketChars = Set<Character>(["(", ")", "[", "]", "{", "}", "（", "）", "【", "】"])

/// Classifies each character offset: 0 = main, 1 = outer matched bracket (stripped), 2 = inside matched brackets.
/// Unbalanced brackets (e.g. ":)" or stray "(") stay role 0 so lyrics are never truncated.
private func bracketCharacterRoles(_ chars: [Character]) -> [UInt8] {
    var stack: [(index: Int, expected: Character)] = []
    var matched: [(Int, Int)] = []
    for (i, ch) in chars.enumerated() {
        if let close = lyricBracketPairs[ch] {
            stack.append((i, close))
        } else if let idx = stack.lastIndex(where: { $0.expected == ch }) {
            let open = stack[idx].index
            stack.removeSubrange(idx...)
            matched.append((open, i))
        }
    }
    guard !matched.isEmpty else { return [] }
    var depth = Array(repeating: 0, count: chars.count)
    for (open, close) in matched where open + 1 < close {
        for j in (open + 1)..<close { depth[j] += 1 }
    }
    var roles = Array(repeating: UInt8(0), count: chars.count)
    for (open, close) in matched {
        let role: UInt8 = depth[open] == 0 ? 1 : 2
        roles[open] = role
        roles[close] = role
    }
    for j in 0..<chars.count where roles[j] == 0 && depth[j] > 0 {
        roles[j] = 2
    }
    return roles
}

/// Removes all bracket characters from smaller background vocals (text and word spans) so "(oh yeah)", "(oh yeah)!",
/// "(oh) (yeah)", and split-span TTML brackets all render cleanly as "oh yeah".
private func stripBackgroundBrackets(text: String, spans: [LyricSpan]) -> (String, [LyricSpan]) {
    func cleanString(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            if lyricBracketPairs[ch] != nil {
                if !out.isEmpty, out.last != " " { out.append(" ") }
            } else if lyricBracketChars.contains(ch) {
                continue
            } else {
                out.append(ch)
            }
        }
        return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    let cleanedText = cleanString(text)
    guard !spans.isEmpty else { return (cleanedText, []) }

    var out: [LyricSpan] = []
    out.reserveCapacity(spans.count)
    var pendingSpace = false
    for sp in spans {
        let hadLeadingBracket = sp.text.first.map { lyricBracketChars.contains($0) } ?? false
        let hadTrailingBracket = sp.text.last.map { lyricBracketChars.contains($0) } ?? false
        let stripped = String(sp.text.filter { !lyricBracketChars.contains($0) }).trimmingCharacters(in: .whitespaces)
        if stripped.isEmpty {
            if !out.isEmpty { pendingSpace = true }
            continue
        }
        if (pendingSpace || hadLeadingBracket), let prev = out.popLast() {
            out.append(LyricSpan(start: prev.start, end: prev.end, text: prev.text, trailingSpace: true))
        }
        out.append(LyricSpan(start: sp.start, end: sp.end, text: stripped, trailingSpace: sp.trailingSpace))
        pendingSpace = hadTrailingBracket && sp.trailingSpace
    }
    if let last = out.popLast() {
        out.append(LyricSpan(start: last.start, end: last.end, text: last.text, trailingSpace: false))
    }
    let finalText = out.isEmpty ? cleanedText : joinSpansText(out)
    return (finalText, out)
}

private func joinSpansText(_ spans: [LyricSpan]) -> String {
    var out = ""
    for (i, sp) in spans.enumerated() {
        out += sp.text
        if sp.trailingSpace && i + 1 < spans.count { out += " " }
    }
    return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

private func mergeBackgroundVocals(_ first: BackgroundVocal?, _ second: BackgroundVocal?) -> BackgroundVocal? {
    guard let first else { return second }
    guard let second else { return first }
    let text = [first.text, second.text].filter { !$0.isEmpty }.joined(separator: " ")
    var spans: [LyricSpan] = []
    if !first.spans.isEmpty && !second.spans.isEmpty {
        spans = first.spans
        if let last = spans.popLast() {
            spans.append(LyricSpan(start: last.start, end: last.end, text: last.text, trailingSpace: true))
        }
        spans.append(contentsOf: second.spans)
    }
    let end: Double? = switch (first.end, second.end) {
    case let (a?, b?): max(a, b)
    case let (a?, nil): a
    case let (nil, b?): b
    case (nil, nil): nil
    }
    return BackgroundVocal(start: min(first.start, second.start), end: end, text: text, spans: spans)
}

/// Automatically promotes any balanced bracketed text in lyrics into smaller background vocals while preserving
/// exact per-word/syllable timestamps.
public func splitBracketedLyrics(
    text: String,
    spans: [LyricSpan],
    existingBackground: BackgroundVocal?,
    start: Double,
    end: Double?
) -> (mainText: String, mainSpans: [LyricSpan], background: BackgroundVocal?, isBackgroundOnly: Bool) {
    let cleanedExisting: BackgroundVocal? = existingBackground.flatMap { bg in
        let (t, sp) = stripBackgroundBrackets(text: bg.text, spans: bg.spans)
        guard !t.isEmpty else { return nil }
        return BackgroundVocal(start: bg.start, end: bg.end, text: t, spans: sp)
    }

    var mainText = text
    var mainSpans = spans
    var extractedBg: BackgroundVocal?

    if !spans.isEmpty {
        var allChars: [Character] = []
        var ranges: [(Int, Int)] = []
        ranges.reserveCapacity(spans.count)
        for sp in spans {
            let lo = allChars.count
            allChars.append(contentsOf: sp.text)
            ranges.append((lo, allChars.count))
        }
        let roles = bracketCharacterRoles(allChars)
        if !roles.isEmpty {
            var outMain: [LyricSpan] = []
            var outBg: [LyricSpan] = []
            var pendingMainSpace = false
            var pendingBgSpace = false

            for (idx, sp) in spans.enumerated() {
                let (lo, hi) = ranges[idx]
                var mChars: [Character] = []
                var bChars: [Character] = []
                var sawRole1 = false
                for pos in lo..<hi {
                    switch roles[pos] {
                    case 0: mChars.append(allChars[pos])
                    case 2: bChars.append(allChars[pos])
                    default: sawRole1 = true
                    }
                }
                let mStr = String(mChars).trimmingCharacters(in: .whitespaces)
                let bStr = String(bChars).trimmingCharacters(in: .whitespaces)

                if !mStr.isEmpty {
                    if pendingMainSpace, let prev = outMain.popLast() {
                        outMain.append(LyricSpan(start: prev.start, end: prev.end, text: prev.text, trailingSpace: true))
                    }
                    outMain.append(LyricSpan(start: sp.start, end: sp.end, text: mStr, trailingSpace: sp.trailingSpace))
                    pendingMainSpace = false
                } else if sp.trailingSpace || sawRole1 {
                    pendingMainSpace = true
                }

                if !bStr.isEmpty {
                    let startsNewBracket = lo < hi && roles[lo] == 1
                    if (pendingBgSpace || startsNewBracket), let prev = outBg.popLast() {
                        outBg.append(LyricSpan(start: prev.start, end: prev.end, text: prev.text, trailingSpace: true))
                    }
                    outBg.append(LyricSpan(start: sp.start, end: sp.end, text: bStr, trailingSpace: sp.trailingSpace))
                    pendingBgSpace = false
                } else if sawRole1 && !outBg.isEmpty {
                    pendingBgSpace = true
                }
                if sawRole1 && !bStr.isEmpty && sp.trailingSpace {
                    pendingBgSpace = true
                }
            }
            if let last = outMain.popLast() {
                outMain.append(LyricSpan(start: last.start, end: last.end, text: last.text, trailingSpace: false))
            }
            if let last = outBg.popLast() {
                outBg.append(LyricSpan(start: last.start, end: last.end, text: last.text, trailingSpace: false))
            }
            mainSpans = outMain
            mainText = joinSpansText(outMain)
            let bgText = joinSpansText(outBg)
            if !bgText.isEmpty {
                extractedBg = BackgroundVocal(
                    start: outBg.first?.start ?? start,
                    end: outBg.last?.end ?? end,
                    text: bgText,
                    spans: outBg
                )
            }
        }
    } else {
        let chars = Array(text)
        let roles = bracketCharacterRoles(chars)
        if !roles.isEmpty {
            var mChars: [Character] = []
            var bChars: [Character] = []
            for (i, ch) in chars.enumerated() {
                switch roles[i] {
                case 0: mChars.append(ch)
                case 2: bChars.append(ch)
                default:
                    mChars.append(" ")
                    bChars.append(" ")
                }
            }
            mainText = String(mChars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let bgText = String(bChars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !bgText.isEmpty {
                extractedBg = BackgroundVocal(start: start, end: end, text: bgText, spans: [])
            }
        }
    }

    let mergedBg = mergeBackgroundVocals(extractedBg, cleanedExisting).flatMap { bg -> BackgroundVocal? in
        let (t, sp) = stripBackgroundBrackets(text: bg.text, spans: bg.spans)
        guard !t.isEmpty else { return nil }
        return BackgroundVocal(start: bg.start, end: bg.end, text: t, spans: sp)
    }
    if mainText.isEmpty, let mergedBg {
        return (mergedBg.text, mergedBg.spans, mergedBg, true)
    }
    return (mainText, mainSpans, mergedBg, false)
}

// MARK: Fetching

/// Extracts a YouTube video ID if the URL is YouTube or YouTube Music.
public func youtubeVideoID(from urlString: String?) -> String? {
    guard let urlString, let url = URL(string: urlString), let host = url.host?.lowercased() else { return nil }
    if host == "youtu.be" {
        let id = url.pathComponents.dropFirst().first ?? ""
        return id.count == 11 ? id : nil
    }
    guard host.hasSuffix("youtube.com") else { return nil }
    if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
       let v = components.queryItems?.first(where: { $0.name == "v" })?.value,
       v.count == 11 {
        return v
    }
    return nil
}

private func splitDashTitle(_ title: String) -> (String, String)? {
    for sep in [" - ", " – ", " — "] {
        if let range = title.range(of: sep) {
            let left = title[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            let right = title[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if !left.isEmpty && !right.isEmpty { return (left, right) }
        }
    }
    return nil
}

private let editionDashSuffixRegex = try! NSRegularExpression(
    pattern: #"\s*[-–—]\s*(?:\d{4}\s+)?(?:remaster(?:ed)?(?:\s+\d{4})?(?:\s+version)?|radio\s+edit|single\s+version|album\s+version|original\s+mix|extended\s+mix|mono(?:\s+version)?|stereo(?:\s+version)?|deluxe(?:\s+edition)?|bonus\s+track|explicit|clean|live(?:\s+at\b.*)?|acoustic(?:\s+version)?|unplugged|from\s+["“].*|soundtrack(?:\s+version)?|motion\s+picture\s+soundtrack)\s*$"#,
    options: .caseInsensitive
)

private let featTitleRegex = try! NSRegularExpression(
    pattern: #"\s+(?:feat\.?|ft\.?|featuring|with)\s+.+$"#,
    options: .caseInsensitive
)

private let artistSplitRegex = try! NSRegularExpression(
    pattern: #"\s*(?:,\s*|\s+&\s+|\s+feat\.?\s+|\s+ft\.?\s+|\s+featuring\s+|\s+x\s+|\s*×\s*|\s*/\s*)"#,
    options: .caseInsensitive
)

/// Strips common trailing dash edition/remaster/featuring suffixes (e.g. "- Remastered 2011", "- 2004 Remaster").
private func stripEditionSuffix(_ raw: String) -> String {
    var current = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for _ in 0..<2 {
        let ns = current as NSString
        let next = editionDashSuffixRegex.stringByReplacingMatches(
            in: current,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if next == current || next.isEmpty { break }
        current = next
    }
    let ns = current as NSString
    let withoutFeat = featTitleRegex.stringByReplacingMatches(
        in: current,
        range: NSRange(location: 0, length: ns.length),
        withTemplate: ""
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    return withoutFeat.isEmpty ? current : withoutFeat
}

/// Extracts the leading/primary artist name for secondary fallback lookups on multi-artist credits.
private func extractPrimaryArtist(_ raw: String) -> String {
    let ns = raw as NSString
    guard let match = artistSplitRegex.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)),
          match.range.location > 0 else {
        return raw
    }
    let head = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
    return head.count >= 2 ? head : raw
}

private func cleanLookupArtist(_ raw: String) -> String {
    var artist = cleanMediaText(raw)
    if artist.hasSuffix("VEVO"), artist.count > 4 { artist = String(artist.dropLast(4)) }
    return artist.trimmingCharacters(in: .whitespacesAndNewlines)
}

public enum LyricsClient {
    private final class CacheStore: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: LyricsState] = [:]

        func get(_ key: String) -> LyricsState? {
            lock.lock()
            defer { lock.unlock() }
            return storage[key]
        }

        func set(_ state: LyricsState, for key: String) -> LyricsState {
            lock.lock()
            defer { lock.unlock() }
            guard !Task.isCancelled else { return state }
            if storage.count > 64 { storage.removeAll() }
            storage[key] = state
            return state
        }

        func remove(_ key: String) {
            lock.lock()
            defer { lock.unlock() }
            storage.removeValue(forKey: key)
        }
    }

    private static let cache = CacheStore()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 7
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()

    public static func cacheKey(title: String, artist: String, videoID: String?, album: String = "", duration: Double = 0) -> String {
        [videoID ?? "", title, artist, album, String(duration.rounded())].map { "\($0.utf8.count):\($0)" }.joined()
    }

    static func cached(key: String) -> LyricsState? { cache.get(key) }
    static func clearCache(key: String) { cache.remove(key) }

    public static func cached(title: String, artist: String, videoID: String?) -> LyricsState? {
        cache.get(cacheKey(title: title, artist: artist, videoID: videoID))
    }

    public static func clearCache(title: String, artist: String, videoID: String?) {
        cache.remove(cacheKey(title: title, artist: artist, videoID: videoID))
    }

    private struct Candidate: Sendable {
        let state: LyricsState
        let duration: Double?
        /// Lower number wins tie-breaks within the same quality tier (0 = Unison, 1 = BL API, 2 = Boidu, 3 = LyricsPlus, 4 = LRCLIB).
        let priority: Int

        var hasWordTiming: Bool { state.lines.contains(where: \.hasWordTiming) }

        func matches(duration target: Double) -> Bool {
            guard target > 0, let duration, duration > 0 else { return true }
            return abs(duration - target) <= 14
        }

        func rank(targetDuration: Double) -> Int {
            let durOK = matches(duration: targetDuration)
            if hasWordTiming && durOK { return 4 }
            if state.isSynced && durOK { return 3 }
            if hasWordTiming { return 2 }
            if state.isSynced { return 1 }
            return 0
        }

        func isBetter(than other: Candidate?, targetDuration: Double) -> Bool {
            guard let other else { return true }
            let lhsRank = rank(targetDuration: targetDuration)
            let rhsRank = other.rank(targetDuration: targetDuration)
            if lhsRank != rhsRank { return lhsRank > rhsRank }
            return priority < other.priority
        }
    }

    /// Queries Unison, Better Lyrics API (`api.betterlyrics.org` & `lyrics-api.boidu.dev`), LyricsPlus TTML,
    /// and LRCLIB in parallel tiers, strongly preferring duration-matched word-by-word lyrics with full attribution.
    public static func fetch(
        title: String,
        artist: String,
        album: String = "",
        duration: Double,
        videoID: String?,
        bypassCache: Bool = false
    ) async -> LyricsState {
        let key = cacheKey(title: title, artist: artist, videoID: videoID, album: album, duration: duration)
        if !bypassCache, let hit = cache.get(key) { return hit }

        let cleanedTitle = cleanMediaText(title)
        let strippedTitle = stripEditionSuffix(cleanedTitle)
        let cleanedArtist = cleanLookupArtist(artist)
        let primaryArtist = extractPrimaryArtist(cleanedArtist)
        let cleanedAlbum = cleanMediaText(album)

        var best: Candidate?

        // 1. Better Lyrics Unison by exact YouTube videoId (exact video audio timing).
        // Return immediately if word-synced; if only line-synced, keep as candidate and still try word-synced APIs.
        if let videoID, !videoID.isEmpty,
           let hit = await fetchUnison(query: [URLQueryItem(name: "v", value: videoID)]) {
            if hit.hasWordTiming { return cache.set(hit.state, for: key) }
            if hit.isBetter(than: best, targetDuration: duration) { best = hit }
        }

        // Build deduplicated query pairs from most specific to cleanest fallback.
        var pairs: [(String, String)] = []
        var seenPairs: Set<String> = []
        func addPair(_ song: String, _ art: String) {
            let s = song.trimmingCharacters(in: .whitespacesAndNewlines)
            let a = art.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { return }
            let pairKey = "\(s.lowercased())|\(a.lowercased())"
            if seenPairs.insert(pairKey).inserted {
                pairs.append((s, a))
            }
        }

        // Prefer stripped edition title first when it differs from raw (e.g. "- Remastered 2011" breaks TTML lookups),
        // while keeping exact cleanedTitle right behind it for titles whose dash suffix is part of the track name.
        if strippedTitle != cleanedTitle {
            addPair(strippedTitle, cleanedArtist)
        }
        addPair(cleanedTitle, cleanedArtist)
        if primaryArtist != cleanedArtist {
            addPair(strippedTitle, primaryArtist)
        }
        if let (left, right) = splitDashTitle(cleanedTitle) {
            addPair(right, left)
            addPair(left, right)
        }

        // 2. Parallel Tier-1 Word-Synced Providers (Unison + api.betterlyrics.org + boidu + LyricsPlus TTML).
        for (song, art) in pairs.prefix(3) where !art.isEmpty {
            let hits = await fetchParallelWordSynced(
                song: song,
                artist: art,
                album: cleanedAlbum,
                duration: duration
            )
            for hit in hits {
                if hit.isBetter(than: best, targetDuration: duration) {
                    best = hit
                }
            }
            if let current = best, current.rank(targetDuration: duration) >= 4 {
                return cache.set(current.state, for: key)
            }
        }

        // 3. LRCLIB fallback (only needed if we still don't have duration-matched synced lyrics).
        if best == nil || (best?.rank(targetDuration: duration) ?? 0) < 3 {
            for (song, art) in pairs.prefix(3) {
                if let hit = await fetchLRCLib(song: song, artist: art, duration: duration) {
                    if hit.isBetter(than: best, targetDuration: duration) {
                        best = hit
                    }
                    if hit.rank(targetDuration: duration) >= 3 { break }
                }
            }
        }

        if let best { return cache.set(best.state, for: key) }
        return .unavailable // A timeout or cancellation is not an authoritative negative.
    }

    // MARK: Providers

    private static func fetchParallelWordSynced(
        song: String,
        artist: String,
        album: String,
        duration: Double
    ) async -> [Candidate] {
        await withTaskGroup(of: Candidate?.self, returning: [Candidate].self) { group in
            group.addTask {
                await fetchUnison(query: [
                    URLQueryItem(name: "song", value: song),
                    URLQueryItem(name: "artist", value: artist),
                ])
            }
            group.addTask {
                await fetchBetterLyricsAPI(
                    endpoint: "https://api.betterlyrics.org/getLyrics",
                    song: song,
                    artist: artist,
                    album: album,
                    duration: duration,
                    priority: 1
                )
            }
            group.addTask {
                await fetchBetterLyricsAPI(
                    endpoint: "https://lyrics-api.boidu.dev/getLyrics",
                    song: song,
                    artist: artist,
                    album: album,
                    duration: duration,
                    priority: 2
                )
            }
            group.addTask {
                await fetchLyricsPlusTTML(
                    song: song,
                    artist: artist,
                    album: album,
                    duration: duration
                )
            }
            var results: [Candidate] = []
            for await item in group {
                if let item {
                    results.append(item)
                    // Return immediately on the first duration-matched word-synced hit so a slow mirror
                    // never stalls lyrics loading for several seconds.
                    if item.rank(targetDuration: duration) >= 4 {
                        group.cancelAll()
                        return results
                    }
                }
            }
            return results
        }
    }

    private static func getJSON(_ urlString: String, query: [URLQueryItem]) async -> Any? {
        guard var comps = URLComponents(string: urlString) else { return nil }
        comps.queryItems = query
        guard let url = comps.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("BetterLyricsDroplet/1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func fetchUnison(query: [URLQueryItem]) async -> Candidate? {
        guard let json = await getJSON("https://unison.betterlyrics.org/lyrics", query: query) as? [String: Any],
              json["success"] as? Bool == true,
              let data = json["data"] as? [String: Any],
              let raw = data["lyrics"] as? String, !raw.isEmpty else { return nil }
        let format = (data["format"] as? String ?? "").lowercased()
        let submitter = (data["submitter"] as? [String: Any])?["displayName"] as? String
        let credit = LyricsCredit(provider: .unison, submitter: submitter)
        return parse(raw: raw, format: format, knownDuration: nil, credit: credit, priority: 0)
    }

    private static func fetchBetterLyricsAPI(
        endpoint: String,
        song: String,
        artist: String,
        album: String,
        duration: Double,
        priority: Int
    ) async -> Candidate? {
        var query = [
            URLQueryItem(name: "s", value: song),
            URLQueryItem(name: "a", value: artist),
        ]
        if !album.isEmpty {
            query.append(URLQueryItem(name: "al", value: album))
        }
        if duration > 0 {
            query.append(URLQueryItem(name: "d", value: String(Int(duration.rounded()))))
        }
        guard let json = await getJSON(endpoint, query: query) as? [String: Any] else { return nil }
        let credit = LyricsCredit(provider: .betterLyrics)
        if let ttml = json["ttml"] as? String, !ttml.isEmpty,
           let parsed = parse(raw: ttml, format: "ttml", knownDuration: nil, credit: credit, priority: priority) {
            return parsed
        }
        if let lrc = json["lyrics"] as? String, !lrc.isEmpty,
           let parsed = parse(raw: lrc, format: json["format"] as? String ?? "", knownDuration: nil, credit: credit, priority: priority) {
            return parsed
        }
        return nil
    }

    private static func fetchLyricsPlusTTML(
        song: String,
        artist: String,
        album: String,
        duration: Double
    ) async -> Candidate? {
        var query = [
            URLQueryItem(name: "title", value: song),
            URLQueryItem(name: "artist", value: artist),
            URLQueryItem(name: "source", value: "apple,lyricsplus,musixmatch-word,musixmatch,spotify"),
        ]
        if !album.isEmpty {
            query.append(URLQueryItem(name: "album", value: album))
        }
        if duration > 0 {
            query.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
        }
        guard let json = await getJSON("https://lyricsplus.binimum.org/v1/ttml/get", query: query) as? [String: Any],
              let ttml = json["ttml"] as? String, !ttml.isEmpty else { return nil }

        let processing = json["processingTime"] as? [String: Any]
        let meta = processing?["selectedSongMetadata"] as? [String: Any]
        let metaDuration = meta?["duration"] as? Double
        let rawWinner = (processing?["winnerSource"] as? String ?? "").lowercased()
        let upstreamLabel: String? = switch rawWinner {
        case "apple": "Apple Music"
        case "musixmatch", "musixmatch-word": "Musixmatch"
        case "spotify": "Spotify"
        case "deezer": "Deezer"
        default: nil
        }
        let credit = LyricsCredit(provider: .lyricsPlus, upstreamSource: upstreamLabel)
        return parse(raw: ttml, format: "ttml", knownDuration: metaDuration, credit: credit, priority: 3)
    }

    private static func fetchLRCLib(song: String, artist: String, duration: Double) async -> Candidate? {
        if !artist.isEmpty {
            var items = [URLQueryItem(name: "track_name", value: song), URLQueryItem(name: "artist_name", value: artist)]
            if duration > 0 { items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
            if let dict = await getJSON("https://lrclib.net/api/get", query: items) as? [String: Any],
               let parsed = parseLRCLibRecord(dict) { return parsed }
        }
        let q = artist.isEmpty ? song : "\(song) \(artist)"
        guard let list = await getJSON("https://lrclib.net/api/search", query: [URLQueryItem(name: "q", value: q)]) as? [[String: Any]] else { return nil }
        let filtered = duration > 0
            ? list.filter { abs(($0["duration"] as? Double ?? duration) - duration) <= 14 }
            : list
        let pool = filtered.isEmpty ? list : filtered
        let sorted = pool.sorted { a, b in
            let aSync = (a["syncedLyrics"] as? String)?.isEmpty == false
            let bSync = (b["syncedLyrics"] as? String)?.isEmpty == false
            if aSync != bSync { return aSync }
            if duration > 0 {
                return abs((a["duration"] as? Double ?? 0) - duration) < abs((b["duration"] as? Double ?? 0) - duration)
            }
            return false
        }
        for record in sorted {
            if let parsed = parseLRCLibRecord(record) { return parsed }
        }
        return nil
    }

    private static func parseLRCLibRecord(_ dict: [String: Any]) -> Candidate? {
        let dur = dict["duration"] as? Double
        let credit = LyricsCredit(provider: .lrclib)
        if let synced = dict["syncedLyrics"] as? String, !synced.isEmpty, let parsed = parseLRC(synced, credit: credit) {
            return Candidate(state: parsed, duration: dur, priority: 4)
        }
        if let plain = dict["plainLyrics"] as? String, !plain.isEmpty, let parsed = parsePlain(plain, credit: credit) {
            return Candidate(state: parsed, duration: dur, priority: 4)
        }
        return nil
    }

    // MARK: Parsing

    private static func parse(
        raw: String,
        format: String,
        knownDuration: Double?,
        credit: LyricsCredit?,
        priority: Int
    ) -> Candidate? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if format == "ttml" || trimmed.hasPrefix("<tt") || trimmed.hasPrefix("<?xml") {
            let (lines, dur) = TTMLParser.parse(trimmed)
            if !lines.isEmpty {
                return Candidate(
                    state: .loaded(lines, synced: true, credit: credit),
                    duration: dur ?? knownDuration,
                    priority: priority
                )
            }
        }
        if format == "lrc" || trimmed.contains("]") {
            if let lrc = parseLRC(trimmed, credit: credit) {
                return Candidate(state: lrc, duration: knownDuration, priority: priority)
            }
        }
        guard !trimmed.hasPrefix("<") else { return nil }
        return parsePlain(trimmed, credit: credit).map {
            Candidate(state: $0, duration: knownDuration, priority: priority)
        }
    }

    private static let lrcRegex = try! NSRegularExpression(pattern: #"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]"#)
    private static let wordTagRegex = try! NSRegularExpression(pattern: #"<(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?>"#)

    private static func parseTagTime(_ ns: NSString, match: NSTextCheckingResult) -> Double {
        let mins = Double(ns.substring(with: match.range(at: 1))) ?? 0
        let secs = Double(ns.substring(with: match.range(at: 2))) ?? 0
        let fracRange = match.range(at: 3)
        let fracStr = fracRange.location != NSNotFound ? ns.substring(with: fracRange) : ""
        let frac: Double = switch fracStr.count {
        case 1: (Double(fracStr) ?? 0) / 10
        case 2: (Double(fracStr) ?? 0) / 100
        case 3: (Double(fracStr) ?? 0) / 1000
        default: 0
        }
        return mins * 60 + secs + frac
    }

    private static func parseEnhancedSpans(_ body: String, lineStart: Double, fallbackEnd: Double) -> (String, [LyricSpan]) {
        let ns = body as NSString
        let tags = wordTagRegex.matches(in: body, range: NSRange(location: 0, length: ns.length))
        guard !tags.isEmpty else { return (body, []) }
        var spans: [LyricSpan] = []
        let prefix = ns.substring(to: tags[0].range.location)
        var clean = prefix
        let firstTime = parseTagTime(ns, match: tags[0])
        let leading = prefix.trimmingCharacters(in: .whitespaces)
        if !leading.isEmpty {
            spans.append(LyricSpan(start: min(lineStart, firstTime), end: max(lineStart + 0.05, firstTime), text: leading, trailingSpace: prefix.last?.isWhitespace == true))
        }
        for i in 0..<tags.count {
            let start = parseTagTime(ns, match: tags[i])
            let textStart = tags[i].range.location + tags[i].range.length
            let textEnd = i + 1 < tags.count ? tags[i + 1].range.location : ns.length
            let rawChunk = ns.substring(with: NSRange(location: textStart, length: max(0, textEnd - textStart)))
            if rawChunk.first?.isWhitespace == true, let prior = spans.last, !prior.trailingSpace {
                spans[spans.count - 1] = LyricSpan(start: prior.start, end: prior.end, text: prior.text, trailingSpace: true)
                clean += " "
            }
            let hasTrailing = rawChunk.last?.isWhitespace == true
            let word = rawChunk.trimmingCharacters(in: .whitespaces)
            guard !word.isEmpty else { continue }
            let end = i + 1 < tags.count ? parseTagTime(ns, match: tags[i + 1]) : max(start + 0.4, fallbackEnd)
            spans.append(LyricSpan(start: start, end: max(start + 0.05, end), text: word, trailingSpace: hasTrailing))
            clean += word + (hasTrailing ? " " : "")
        }
        return (clean.trimmingCharacters(in: .whitespaces), spans)
    }

    public static func parseLRC(_ text: String, credit: LyricsCredit? = nil) -> LyricsState? {
        var entries: [(Double, String)] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine), ns = line as NSString
            let matches = lrcRegex.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            let body = ns.substring(from: last.range.location + last.range.length).trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }
            for match in matches {
                entries.append((parseTagTime(ns, match: match), body))
            }
        }
        guard !entries.isEmpty else { return nil }
        entries.sort { $0.0 < $1.0 }
        let lines = entries.enumerated().map { i, item in
            let nextStart = i + 1 < entries.count ? entries[i + 1].0 : nil
            let (cleanText, spans) = parseEnhancedSpans(item.1, lineStart: item.0, fallbackEnd: nextStart ?? item.0 + 3)
            let lineEnd = spans.last?.end ?? nextStart.map { $0 - item.0 >= 8 ? item.0 + 3.5 : $0 }
            let split = splitBracketedLyrics(text: cleanText, spans: spans, existingBackground: nil, start: item.0, end: lineEnd)
            return LyricLine(
                id: i,
                start: item.0,
                end: lineEnd,
                text: split.mainText,
                spans: split.mainSpans,
                isBackgroundOnly: split.isBackgroundOnly,
                background: split.background
            )
        }
        return .loaded(lines, synced: true, credit: credit)
    }

    public static func parsePlain(_ text: String, credit: LyricsCredit? = nil) -> LyricsState? {
        let rawLines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !rawLines.isEmpty else { return nil }
        return .loaded(rawLines.enumerated().map { i, raw in
            let split = splitBracketedLyrics(text: raw, spans: [], existingBackground: nil, start: 0, end: nil)
            return LyricLine(
                id: i,
                start: 0,
                end: nil,
                text: split.mainText,
                spans: [],
                isBackgroundOnly: split.isBackgroundOnly,
                background: split.background
            )
        }, synced: false, credit: credit)
    }

    public static func parseTTML(_ xml: String) -> ([LyricLine], Double?) {
        TTMLParser.parse(xml)
    }
}

private final class TTMLParser: NSObject, XMLParserDelegate {
    private struct RawLine {
        let start: Double
        let end: Double?
        let text: String
        let spans: [LyricSpan]
        let agent: String?
        let isBackgroundOnly: Bool
        let background: BackgroundVocal?
        let embeddedTranslations: [String: String]
    }

    private var rawLines: [RawLine] = []
    private var bodyDuration: Double?
    private var agentOrder: [String] = []
    private var agentTypes: [String: String] = [:]

    private var inP = false
    private var skipDepth = 0
    private var bgDepth = 0
    private var trDepth = 0
    private var trIsBg = false
    private var trLang = ""
    private var inMainSpan = false
    private var inBgSpan = false

    private var currentBegin = 0.0
    private var currentEnd: Double?
    private var currentAgent: String?
    private var mainBuffer = ""
    private var mainSpans: [LyricSpan] = []
    private var bgBuffer = ""
    private var bgSpans: [LyricSpan] = []
    private var trMainBuffers: [String: String] = [:]
    private var trBgBuffers: [String: String] = [:]
    private var bgContainerBegin: Double?
    private var bgContainerEnd: Double?

    private var spanBegin = 0.0
    private var spanEnd: Double?
    private var spanBuffer = ""

    static func parse(_ xml: String) -> ([LyricLine], Double?) {
        guard let data = xml.data(using: .utf8) else { return ([], nil) }
        let parser = XMLParser(data: data)
        let delegate = TTMLParser()
        parser.delegate = delegate
        guard parser.parse(), parser.parserError == nil else { return ([], nil) }
        let lines = delegate.finalizeLines()
        return (lines, delegate.bodyDuration)
    }

    private func finalizeLines() -> [LyricLine] {
        // Resolve which person agents sit on the right (standard Apple Music / Better Lyrics duet alignment).
        let usedAgents = Set(rawLines.compactMap(\.agent))
        var personAgents: [String] = []
        for id in agentOrder where usedAgents.contains(id) {
            let kind = (agentTypes[id] ?? "person").lowercased()
            if kind == "person", id != "v1000" { personAgents.append(id) }
        }
        for line in rawLines {
            if let id = line.agent, id != "v1000", !personAgents.contains(id) {
                let kind = (agentTypes[id] ?? "person").lowercased()
                if kind == "person" { personAgents.append(id) }
            }
        }
        // Keep v1 first if present so primary vocalist is always on the left and v2 on the right.
        if let v1Idx = personAgents.firstIndex(of: "v1"), v1Idx > 0 {
            personAgents.remove(at: v1Idx)
            personAgents.insert("v1", at: 0)
        }
        var trailingAgents = Set<String>()
        if personAgents.count >= 2 {
            for (idx, id) in personAgents.enumerated() where idx % 2 == 1 {
                trailingAgents.insert(id)
            }
        }

        let sorted = rawLines.sorted { a, b in
            if abs(a.start - b.start) > 0.001 { return a.start < b.start }
            let aTrail = a.agent.map { trailingAgents.contains($0) } ?? false
            let bTrail = b.agent.map { trailingAgents.contains($0) } ?? false
            return !aTrail && bTrail
        }

        // Collapse exact simultaneous unison duplicates (both singers singing the exact same line at the exact same time)
        // into a single leading line while preserving distinct overlapping duet parts.
        var deduped: [LyricLine] = []
        deduped.reserveCapacity(sorted.count)
        for item in sorted {
            let alignment: LyricAlignment = item.agent.map { trailingAgents.contains($0) ? .trailing : .leading } ?? .leading
            if let last = deduped.last,
               abs(last.start - item.start) < 0.05,
               last.isBackgroundOnly == item.isBackgroundOnly,
               last.text.caseInsensitiveCompare(item.text) == .orderedSame {
                if last.background == nil, let bg = item.background {
                    deduped[deduped.count - 1] = LyricLine(
                        id: last.id,
                        start: last.start,
                        end: last.end ?? item.end,
                        text: last.text,
                        spans: last.spans,
                        alignment: .leading,
                        isBackgroundOnly: last.isBackgroundOnly,
                        background: bg,
                        embeddedTranslations: last.embeddedTranslations.isEmpty ? item.embeddedTranslations : last.embeddedTranslations
                    )
                }
                continue
            }
            deduped.append(LyricLine(
                id: deduped.count,
                start: item.start,
                end: item.end,
                text: item.text,
                spans: item.spans,
                alignment: alignment,
                isBackgroundOnly: item.isBackgroundOnly,
                background: item.background,
                embeddedTranslations: item.embeddedTranslations
            ))
        }
        return deduped
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        let local = element.split(separator: ":").last.map(String.init) ?? element
        if local == "agent", !inP {
            if let id = attributes["xml:id"] ?? attributes["id"] {
                if !agentOrder.contains(id) { agentOrder.append(id) }
                agentTypes[id] = attributes["type"] ?? "person"
            }
            return
        }
        if local == "body", let dur = attributes["dur"].flatMap(Self.parseTime) {
            bodyDuration = dur
            return
        }
        if local == "p" {
            if let begin = attributes["begin"].flatMap(Self.parseTime) {
                inP = true
                skipDepth = 0
                bgDepth = 0
                trDepth = 0
                trIsBg = false
                trLang = ""
                inMainSpan = false
                inBgSpan = false
                currentBegin = begin
                currentEnd = attributes["end"].flatMap(Self.parseTime)
                currentAgent = attributes["ttm:agent"] ?? attributes["agent"]
                mainBuffer = ""
                mainSpans = []
                bgBuffer = ""
                bgSpans = []
                trMainBuffers = [:]
                trBgBuffers = [:]
                bgContainerBegin = nil
                bgContainerEnd = nil
            }
            return
        }
        guard inP else { return }
        if skipDepth > 0 {
            skipDepth += 1
            return
        }
        if trDepth > 0 {
            trDepth += 1
            return
        }
        let role = attributes["ttm:role"] ?? attributes["role"] ?? ""
        if role == "x-roman" {
            skipDepth = 1
            return
        }
        if role == "x-translation" {
            trDepth = 1
            trIsBg = (bgDepth > 0)
            trLang = (attributes["xml:lang"] ?? attributes["lang"] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if trIsBg {
                if let existing = trBgBuffers[trLang], !existing.isEmpty, existing.last?.isWhitespace == false {
                    trBgBuffers[trLang] = existing + " "
                }
            } else {
                if let existing = trMainBuffers[trLang], !existing.isEmpty, existing.last?.isWhitespace == false {
                    trMainBuffers[trLang] = existing + " "
                }
            }
            return
        }
        if role == "x-bg" {
            bgDepth = 1
            if !bgBuffer.isEmpty, bgBuffer.last?.isWhitespace == false { bgBuffer.append(" ") }
            if !bgSpans.isEmpty {
                let last = bgSpans.removeLast()
                bgSpans.append(LyricSpan(start: last.start, end: last.end, text: last.text, trailingSpace: true))
            }
            if bgContainerBegin == nil { bgContainerBegin = attributes["begin"].flatMap(Self.parseTime) }
            if let end = attributes["end"].flatMap(Self.parseTime) { bgContainerEnd = end }
            return
        }
        if bgDepth > 0 {
            bgDepth += 1
            if local == "span", !inBgSpan, let begin = attributes["begin"].flatMap(Self.parseTime) {
                inBgSpan = true
                spanBegin = begin
                spanEnd = attributes["end"].flatMap(Self.parseTime)
                spanBuffer = ""
            }
            return
        }
        if local == "span", !inMainSpan, let begin = attributes["begin"].flatMap(Self.parseTime) {
            inMainSpan = true
            spanBegin = begin
            spanEnd = attributes["end"].flatMap(Self.parseTime)
            spanBuffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inP, skipDepth == 0 else { return }
        if trDepth > 0 {
            if trIsBg {
                trBgBuffers[trLang, default: ""].append(string)
            } else {
                trMainBuffers[trLang, default: ""].append(string)
            }
            return
        }
        if bgDepth > 0 {
            bgBuffer.append(string)
            if inBgSpan {
                spanBuffer.append(string)
            } else if string.contains(where: \.isWhitespace), !bgSpans.isEmpty {
                let last = bgSpans.removeLast()
                bgSpans.append(LyricSpan(start: last.start, end: last.end, text: last.text, trailingSpace: true))
            }
            return
        }
        mainBuffer.append(string)
        if inMainSpan {
            spanBuffer.append(string)
        } else if string.contains(where: \.isWhitespace), !mainSpans.isEmpty {
            let last = mainSpans.removeLast()
            mainSpans.append(LyricSpan(start: last.start, end: last.end, text: last.text, trailingSpace: true))
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = element.split(separator: ":").last.map(String.init) ?? element
        if local == "p", inP {
            inP = false
            skipDepth = 0
            bgDepth = 0
            trDepth = 0
            trIsBg = false
            inMainSpan = false
            inBgSpan = false

            let cleanMain = mainBuffer.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let cleanBg = bgBuffer.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let normMain = normalizeSpans(mainSpans, lineEnd: currentEnd)
            let normBg = normalizeSpans(bgSpans, lineEnd: bgContainerEnd ?? currentEnd)

            let bgVocal: BackgroundVocal? = cleanBg.isEmpty ? nil : BackgroundVocal(
                start: normBg.first?.start ?? bgContainerBegin ?? currentBegin,
                end: normBg.last?.end ?? bgContainerEnd ?? currentEnd,
                text: cleanBg,
                spans: normBg
            )

            let split = splitBracketedLyrics(
                text: cleanMain,
                spans: normMain,
                existingBackground: bgVocal,
                start: currentBegin,
                end: currentEnd
            )
            var mergedTranslations: [String: String] = [:]
            let allLangs = Set(trMainBuffers.keys).union(trBgBuffers.keys)
            for lang in allLangs {
                let m = (trMainBuffers[lang] ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let bRaw = (trBgBuffers[lang] ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let b = stripBackgroundBrackets(text: bRaw, spans: []).0
                if split.isBackgroundOnly {
                    let combined = !b.isEmpty ? b : m
                    if !combined.isEmpty { mergedTranslations[lang] = combined }
                } else if !m.isEmpty && !b.isEmpty {
                    mergedTranslations[lang] = "\(m) (\(b))"
                } else if !m.isEmpty {
                    mergedTranslations[lang] = m
                } else if !b.isEmpty {
                    mergedTranslations[lang] = "(\(b))"
                }
            }
            if !split.mainText.isEmpty {
                rawLines.append(RawLine(
                    start: split.isBackgroundOnly ? (split.background?.start ?? currentBegin) : currentBegin,
                    end: split.isBackgroundOnly ? (split.background?.end ?? currentEnd) : currentEnd,
                    text: split.mainText,
                    spans: split.mainSpans,
                    agent: currentAgent,
                    isBackgroundOnly: split.isBackgroundOnly,
                    background: split.background,
                    embeddedTranslations: mergedTranslations
                ))
            }
            mainBuffer = ""; mainSpans = []
            bgBuffer = ""; bgSpans = []
            trMainBuffers = [:]; trBgBuffers = [:]
            return
        }
        guard inP else { return }
        if skipDepth > 0 {
            skipDepth -= 1
            return
        }
        if trDepth > 0 {
            trDepth -= 1
            return
        }
        if bgDepth > 0 {
            if local == "span", inBgSpan {
                inBgSpan = false
                appendClosedSpan(into: &bgSpans)
            }
            bgDepth -= 1
            return
        }
        if local == "span", inMainSpan {
            inMainSpan = false
            appendClosedSpan(into: &mainSpans)
        }
    }

    private func appendClosedSpan(into target: inout [LyricSpan]) {
        let hadTrailing = spanBuffer.last?.isWhitespace == true
        let hadLeading = spanBuffer.first?.isWhitespace == true
        if hadLeading, !target.isEmpty {
            let prev = target.removeLast()
            target.append(LyricSpan(start: prev.start, end: prev.end, text: prev.text, trailingSpace: true))
        }
        let text = spanBuffer.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if !text.isEmpty {
            let end = spanEnd ?? spanBegin
            target.append(LyricSpan(start: spanBegin, end: end, text: text, trailingSpace: hadTrailing))
        }
        spanBuffer = ""
    }

    private func normalizeSpans(_ raw: [LyricSpan], lineEnd: Double?) -> [LyricSpan] {
        guard !raw.isEmpty else { return [] }
        return raw.enumerated().map { i, span in
            let nextStart = i + 1 < raw.count ? raw[i + 1].start : lineEnd
            let end = span.end > span.start ? span.end : max(span.start + 0.05, nextStart ?? (span.start + 0.35))
            return LyricSpan(start: span.start, end: end, text: span.text, trailingSpace: i + 1 < raw.count ? span.trailingSpace : false)
        }
    }

    private static func parseTime(_ raw: String) -> Double? {
        guard let value = parseRawTime(raw), value.isFinite, (0...360_000).contains(value) else { return nil }
        return value
    }

    private static func parseRawTime(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasSuffix("ms") { return Double(s.dropLast(2)).map { $0 / 1000 } }
        if s.hasSuffix("s") { return Double(s.dropLast(1)) }
        let fields = s.split(separator: ":", omittingEmptySubsequences: false)
        let parts = fields.compactMap { Double($0) }
        guard fields.count == parts.count else { return nil }
        switch parts.count {
        case 1: return parts[0]
        case 2: return parts[0] * 60 + parts[1]
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default: return nil
        }
    }
}
