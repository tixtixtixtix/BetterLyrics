import AppKit
import Observation
import SwiftUI

/// Motion constants matching the reference expanded lyrics behavior, honoring Reduce Motion.
enum LyricsMotion {
    static let spring = Spring(response: 0.34, dampingRatio: 0.86)
    static var isReduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var animation: Animation { isReduced ? .easeOut(duration: 0.15) : .spring(spring) }
}

struct MiniPlayerArtworkContrast: Equatable, Sendable {
    var header = false
    var waveform = false
    var timeline = false
    var transport = false
}

/// Supported local macOS music players observed via public Apple Events.
public enum MediaSourceApp: String, CaseIterable, Codable, Sendable, Identifiable {
    case music
    case spotify
    case kaset
    case kasetPlus

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .music: return "Apple Music"
        case .spotify: return "Spotify"
        case .kaset: return "Kaset"
        case .kasetPlus: return "KasetPlus"
        }
    }

    public var bundleIdentifier: String {
        switch self {
        case .music: return "com.apple.Music"
        case .spotify: return "com.spotify.client"
        case .kaset: return "com.sertacozercan.Kaset"
        case .kasetPlus: return "com.sertacozercan.KasetPlus"
        }
    }

    /// All supported bundle identifiers for this player (regular Kaset plus legacy fork ID).
    public var bundleIdentifiers: [String] {
        switch self {
        case .kaset: return ["com.sertacozercan.Kaset", "com.popcornfuzzy.Kaset"]
        case .kasetPlus: return ["com.sertacozercan.KasetPlus"]
        default: return [bundleIdentifier]
        }
    }

    public var preferenceKey: String {
        "source.\(rawValue).enabled"
    }

    public var supportsLikeMutation: Bool {
        switch self {
        case .music, .kaset, .kasetPlus: return true
        case .spotify: return false
        }
    }

    public var supportsQueue: Bool {
        switch self {
        case .kaset, .kasetPlus, .music: return true
        case .spotify: return false
        }
    }

    /// Whether the player pushes DistributedNotifications on track/play/pause changes.
    public var sendsDistributedNotifications: Bool {
        self == .music || self == .spotify
    }

    /// Music, Spotify, Kaset, and KasetPlus all report sub-second floating-point playback positions.
    public var reportsQuantizedSeconds: Bool {
        false
    }
}

/// Playback repeat mode across Apple Music, Spotify, and Kaset / KasetPlus.
public enum PlaybackRepeatMode: String, Codable, Equatable, Hashable, Sendable {
    case off
    case all
    case one
}

/// Customizable action assignable to either side slot flanking the Mini Player's transport controls
/// (primary action and optional `Option (⌥)` alternate action).
public enum MiniPlayerSideAction: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case favorite
    case upNext
    case lyrics
    case translate
    case shuffle
    case repeatMode
    case popOutLyrics
    case none

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .favorite: return "Favorite / Like"
        case .upNext: return "Up Next"
        case .lyrics: return "Lyrics"
        case .translate: return "Translate"
        case .shuffle: return "Shuffle"
        case .repeatMode: return "Repeat"
        case .popOutLyrics: return "Pop-out lyrics"
        case .none: return "None"
        }
    }

    public var settingsIcon: String {
        switch self {
        case .favorite: return "star.fill"
        case .upNext: return "list.bullet"
        case .lyrics: return "quote.bubble"
        case .translate: return "translate"
        case .shuffle: return "shuffle"
        case .repeatMode: return "repeat"
        case .popOutLyrics: return "macwindow"
        case .none: return "minus.circle"
        }
    }
}

/// One upcoming item in the active player's Up Next queue.
public struct QueueTrackItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let artist: String
    public let artworkURL: URL?
    /// 1-based queue or playlist index used to jump directly to this item.
    public let queueIndex: Int
    public let videoID: String?
    public let canRemove: Bool
}

/// Raw snapshot captured from an active media source off the main actor.
struct MediaSnapshot: Sendable, Equatable {
    let source: MediaSourceApp
    let title: String
    let artist: String
    let album: String
    let duration: Double
    let elapsed: Double
    let isPlaying: Bool
    let playbackRate: Double
    let videoID: String?
    let canSeek: Bool
    let artworkURLString: String?
    let isLiked: Bool?
    let isShuffling: Bool?
    let repeatMode: PlaybackRepeatMode?
    let sentAt: Date
    let receivedAt: Date
}

/// User-configurable lyric font weight shared by all lyrics views.
public enum LyricFontWeightOption: Int, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case regular = 0
    case medium = 1
    case semibold = 2
    case bold = 3
    case heavy = 4

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .regular: return "Regular"
        case .medium: return "Medium"
        case .semibold: return "Semibold"
        case .bold: return "Bold"
        case .heavy: return "Heavy"
        }
    }

    public var nsFontWeight: NSFont.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        }
    }

    public var swiftUIWeight: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        }
    }

    public var bgNSFontWeight: NSFont.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .regular
        case .semibold: return .medium
        case .bold: return .semibold
        case .heavy: return .bold
        }
    }

    public var bgSwiftUIWeight: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .regular
        case .semibold: return .medium
        case .bold: return .semibold
        case .heavy: return .bold
        }
    }
}

/// Configurable appearance & synchronized breathing pulse for the 3 instrumental progress dots.
public struct InstrumentalDotsConfig: Equatable, Sendable {
    public var dot1Size: CGFloat = 13.0
    public var dot2Size: CGFloat = 13.0
    public var dot3Size: CGFloat = 13.0
    public var spacing: CGFloat = 7.0
    public var verticalPadding: CGFloat = 6.0
    public var leadingPadding: CGFloat = 0.0
    /// Synchronized breathing cycles per second (`0.2 ... 3.0 Hz`).
    public var pulseSpeed: Double = 0.3
    /// Unified grow/shrink amplitude for all 3 dots together (`0.0 ... 0.50`; `0` disables scaling).
    public var pulseIntensity: Double = 0.10

    public var maxDotSize: CGFloat {
        max(dot1Size, max(dot2Size, dot3Size))
    }

    public init() {}
}

/// Configurable lyric translation behavior and typography (rendered as calm whole-line text
/// directly beneath each lead line, independent of the Reveal backing vocals setting).
public struct LyricsTranslationConfig: Equatable, Sendable {
    public var enabled: Bool = true
    public var targetLanguage: LyricsTranslationLanguage = .system
    /// Relative scale compared to the main lyric font size (`0.50 ... 1.00`, default `0.65`).
    public var fontScale: CGFloat = 0.65
    /// Independent font weight for translations (default `.medium`, while main lyrics default `.bold`).
    public var fontWeight: LyricFontWeightOption = .medium

    public init() {}
}

/// Configurable Apple Music-style rising wave and progressive glow for sustained/belted lyric words,
/// growing smoothly in both glow intensity and wave motion the longer a word is held.
public struct LyricWordWaveConfig: Equatable, Sendable {
    public var enabled: Bool = true
    static let maxGlow = 3.0
    /// Gaussian glow gain, from zero to three times the original maximum.
    public var glowIntensity: Double = 0.55
    /// Max vertical wave lift in points for long held words (`0.0 ... 8.0 pt`, default `3.0 pt`).
    public var waveHeight: CGFloat = 3.0
    /// Max subtle scale swell for long held words (`0.0 ... 0.12`, default `0.12` = `12%`).
    public var waveScale: CGFloat = 0.12
    /// Minimum word duration in seconds before glow & wave engage (`0.5 ... 2.0 s`, default `1.0 s`).
    public var minDuration: Double = 1.0

    public init() {}
}

/// Isolated playback and lyrics state model.
/// Clock anchors (`position`, `moment`) are `@ObservationIgnored` so sampling the
/// playback position does not invalidate the rest of the player.
@MainActor
@Observable
public final class LyricsPlaybackModel {
    public nonisolated static let defaultAccentColor = Color(red: 0.88, green: 0.56, blue: 0.84)
    public nonisolated static let defaultSecondaryAccentColor = Color(red: 0.96, green: 0.72, blue: 0.58)

    public var hasTrack = false
    public var title = ""
    public var artist = ""
    public var album = ""
    public var videoID: String?
    public var sourceApp: MediaSourceApp?
    public var isPlaying = false
    public var playbackRate = 1.0
    var clockRunning: Bool { isPlaying && playbackRate > 0 }
    private static var revision = 0
    private static func nextRevision() -> Int {
        revision &+= 1
        return revision
    }
    var queueUnavailable = false
    public var length = 0.0
    public var canSeek = false
    public var isExplicit = false
    public var isLiked = false
    public var isShuffling = false
    public var repeatMode: PlaybackRepeatMode = .off
    /// Presentation flag for the estimated Apple Music transition window,
    /// not confirmation of an audio crossfade.
    public var isAutoMixing = false
    public var artworkImage: NSImage? {
        didSet { artworkRevision &+= 1 }
    }
    /// Pre-blurred edge-clamped artwork computed once per track in CoreImage (100% opaque edges, 0% live blur CPU).
    public var artworkBlurredImage: NSImage?
    /// Official Apple Music square animated album cover video URL (`.mp4` / `.m3u8`), when available.
    public var artworkVideoURL: URL?
    var miniPlayerArtworkContrast = MiniPlayerArtworkContrast()
    /// Whether the extracted accent needs a darker substitute on light glass.
    public var isAccentVeryLight = false
    public var artworkAccentColor: Color = LyricsPlaybackModel.defaultAccentColor
    public var artworkSecondaryColor: Color = LyricsPlaybackModel.defaultSecondaryAccentColor
    public var upNextQueue: [QueueTrackItem] = []
    public var isLoadingQueue = false
    public var lyrics: LyricsState = .idle {
        didSet { lyricsRevision = Self.nextRevision() }
    }
    public var translations: [Int: String] = [:] {
        didSet { translationRevision = Self.nextRevision() }
    }
    public var lyricFontWeight: LyricFontWeightOption = .bold
    public var bgLyricFontScale: CGFloat = 0.65
    public var translationConfig = LyricsTranslationConfig()
    var revealsBackingVocals = false
    public var instrumentalDotsConfig = InstrumentalDotsConfig()
    public var wordWaveConfig = LyricWordWaveConfig()
    var lowPowerOptions: Set<LowPowerOption> = []

    /// Mirrors Droppy's "Moving album art" setting (`liquidPlayerMotionArtwork`).
    public var animatedArtworkEnabled = true
    /// Mirrors Droppy's "Word-by-word lyrics" setting (`wordByWordLyrics`).
    public var wordByWordEnabled = true
    /// Mirrors Droppy's "React to live audio" setting (`liveAudioVisualizer`).
    public var liveAudioVisualizerEnabled = true
    /// Mirrors Droppy's "Apple Music Automix animation" setting (`enableAppleMusicAutomixIndicator`).
    public var appleMusicAutomixEnabled = true

    var usesPresetWaveform: Bool {
        !liveAudioVisualizerEnabled || lowPowerOptions.contains(.presetWaveform)
    }

    var renderedWordWaveConfig: LyricWordWaveConfig {
        var config = wordWaveConfig
        if lowPowerOptions.contains(.noLyricGlow) { config.glowIntensity = 0 }
        return config
    }

    public var permissionDeniedSources: Set<MediaSourceApp> = []

    /// Monotonic counter incremented whenever `lyrics` changes (avoids string-key hashing on hot paths).
    public private(set) var lyricsRevision = 0

    /// Monotonic counter incremented whenever `translations` changes so layout updates without wiping lyrics.
    @ObservationIgnored public private(set) var translationRevision = 0

    /// Monotonic counter incremented whenever `artworkImage` changes for progressive cross-fade transitions.
    public private(set) var artworkRevision = 0

    /// Incremented only on explicit seeks, track changes, or large external clock snaps so paused views
    /// refresh cleanly without triggering full-tree invalidations during continuous playback.
    public var seekRevision = 0

    /// Incremented on every clock anchor update (including gentle drift nudges) so ONLY the active
    /// GPU word-sweep animation and event-driven line scheduler re-sync without touching inactive rows.
    public var clockRevision = 0

    /// Non-observable high-precision playback anchor (read without invalidating the view tree).
    @ObservationIgnored public var position = 0.0
    @ObservationIgnored public var moment = Date.now

    public var canLike: Bool {
        sourceApp?.supportsLikeMutation ?? false
    }

    public var supportsQueue: Bool {
        !queueUnavailable && (sourceApp?.supportsQueue ?? false)
    }

    public init() {}

    public func position(at now: Date) -> Double {
        let elapsed = isPlaying ? max(0, now.timeIntervalSince(moment)) * playbackRate : 0
        let pos = position + elapsed
        return length > 0 ? min(pos, length) : pos
    }

    public func move(to position: Double, notify: Bool = false) {
        let clamped = length > 0 ? min(max(0, position), length) : max(0, position)
        (self.position, moment) = (clamped, .now)
        clockRevision &+= 1
        if notify { seekRevision &+= 1 }
    }
}

/// Per-viewport manual trackpad browsing state (each open viewport — shelf widget or pop-out window —
/// owns its own instance so scrolling one never disturbs the other).
@MainActor
@Observable
final class LyricsBrowseState {
    /// Manual scroll offset while browsing expanded lyrics (0 = auto-synced to playback).
    var lyricsBrowseOffset: CGFloat = 0
    var isBrowsingLyrics = false
    @ObservationIgnored private var browseReset: DispatchWorkItem?

    func scrollLyrics(
        by deltaY: CGFloat,
        synced: Bool,
        viewportHeight: CGFloat,
        anchorY: CGFloat,
        contentHeight: CGFloat,
        baseOffset: CGFloat
    ) {
        let maxTotal: CGFloat = synced ? anchorY : LyricsLayout.topPadding
        let minTotal = min(maxTotal, viewportHeight - contentHeight - (synced ? 56 : 16))
        let nextTotal = min(maxTotal, max(minTotal, baseOffset + lyricsBrowseOffset + deltaY))
        lyricsBrowseOffset = nextTotal - baseOffset
        if !isBrowsingLyrics {
            withAnimation(.easeOut(duration: 0.18)) { isBrowsingLyrics = true }
        }
        browseReset?.cancel()
        guard synced else { return }
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            withAnimation(.spring(response: 0.5, dampingFraction: 0.88)) {
                self.lyricsBrowseOffset = 0
                self.isBrowsingLyrics = false
            }
        }
        browseReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: reset)
    }

    func resetLyricsBrowse(animated: Bool = true) {
        browseReset?.cancel()
        browseReset = nil
        guard lyricsBrowseOffset != 0 || isBrowsingLyrics else { return }
        if animated && !LyricsMotion.isReduced {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.88)) {
                lyricsBrowseOffset = 0
                isBrowsingLyrics = false
            }
        } else {
            lyricsBrowseOffset = 0
            isBrowsingLyrics = false
        }
    }

    func cancelTimers() {
        browseReset?.cancel()
        browseReset = nil
    }
}
