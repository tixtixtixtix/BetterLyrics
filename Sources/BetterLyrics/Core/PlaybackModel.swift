import AppKit
import Observation
import SwiftUI

/// Motion constants matching the reference expanded lyrics behavior, honoring Reduce Motion.
enum LyricsMotion {
    static let spring = Spring(response: 0.34, dampingRatio: 0.86)
    static var isReduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var animation: Animation { isReduced ? .easeOut(duration: 0.15) : .spring(spring) }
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

    public var supportsSeek: Bool {
        switch self {
        case .music, .spotify: return true
        case .kaset, .kasetPlus: return false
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
    let sentAt: Date
    let receivedAt: Date
}

/// Isolated playback and lyrics state model.
/// High-frequency clock properties (`position`, `moment`) are `@ObservationIgnored` so 60–120 fps
/// `TimelineView` renders read them without triggering SwiftUI view-tree invalidations.
@MainActor
@Observable
public final class LyricsPlaybackModel {
    public var hasTrack = false
    public var title = ""
    public var artist = ""
    public var album = ""
    public var videoID: String?
    public var sourceApp: MediaSourceApp?
    public var isPlaying = false
    public var playbackRate = 1.0
    public var length = 0.0
    public var canSeek = false
    public var lyrics: LyricsState = .idle {
        didSet { lyricsRevision &+= 1 }
    }
    public var permissionDeniedSources: Set<MediaSourceApp> = []

    /// Monotonic counter incremented whenever `lyrics` changes (avoids string-key hashing on hot paths).
    @ObservationIgnored public private(set) var lyricsRevision = 0

    /// Incremented only on explicit seeks, track changes, or large external clock snaps so paused views
    /// refresh cleanly without triggering full-tree invalidations during continuous playback.
    public var seekRevision = 0

    /// Incremented on every clock anchor update (including gentle drift nudges) so ONLY the active
    /// GPU word-sweep animation and event-driven line scheduler re-sync without touching inactive rows.
    public var clockRevision = 0

    /// Non-observable high-precision playback anchor (read without invalidating the view tree).
    @ObservationIgnored public var position = 0.0
    @ObservationIgnored public var moment = Date.now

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
