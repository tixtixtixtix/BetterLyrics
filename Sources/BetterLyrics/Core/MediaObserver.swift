import AppKit
import Carbon
import Combine
import DroppyKit
import Foundation
import SwiftUI

/// Reads playback state and sends seek commands to running music apps using public Apple Events
/// (`NSAppleEventDescriptor.sendEvent`) on a dedicated serial queue so Droppy's main actor is never blocked.
enum AppleEventsMediaBridge {
    // Accessed only on the polling queue. A title alone is not a track ID.
    nonisolated(unsafe) private static var metadata: [MediaSourceApp: CachedTrackMetadata] = [:]
    private struct CachedTrackMetadata {
        let pid: pid_t
        let id: String
        let title: String
        let artist: String
        let album: String
        let duration: Double
    }

    enum QueryOutcome: Sendable {
        case snapshot(MediaSnapshot)
        case idle
        case permissionDenied
        case unavailable
    }

    private struct KasetInfoPayload: Decodable {
        struct Track: Decodable {
            let name: String?
            let title: String?
            let artist: String?
            let album: String?
            let duration: Double?
            let videoId: String?
            let artworkURL: String?
            let thumbnailURL: String?
        }
        let currentTrack: Track?
        let duration: Double?
        let isPlaying: Bool?
        let isPaused: Bool?
        let isAd: Bool?
        /// Opt in per track when the player implements `Kastseek` (direct object: seconds as a double).
        let canSeek: Bool?
        let position: Double?
        let likeStatus: String?
        let shuffling: Bool?
        let repeating: String?
        let shuffle: Bool?
        let isShuffling: Bool?
        let shuffleEnabled: Bool?
        let shuffleMode: String?
        let repeatMode: String?
        let `repeat`: String?
    }

    private struct KasetQueueRawItem: Decodable {
        let videoId: String?
        let audioVideoId: String?
        let title: String?
        let name: String?
        let artist: String?
        let thumbnailURL: String?
        let artworkURL: String?
        let isCurrent: Bool?
        let index: Int?
    }

    private struct KasetQueuePayload: Decodable {
        let currentIndex: Int?
        let items: [KasetQueueRawItem]?
        let tracks: [KasetQueueRawItem]?
        let queue: [KasetQueueRawItem]?
        let entries: [KasetQueueRawItem]?
    }

    private static let queue = DispatchQueue(label: "better-lyrics.media-apple-events", qos: .userInitiated)
    private static let polling = DispatchQueue(label: "better-lyrics.poll", qos: .userInitiated)
    private static let queueListing = DispatchQueue(label: "better-lyrics.queue-list", qos: .utility)
    private static let queueArtwork = DispatchQueue(label: "better-lyrics.queue-artwork", qos: .utility)
    private static let aeTimeout: TimeInterval = 1.2
    /// Track which sources have already had a chance to present macOS's one-time Automation consent prompt.
    nonisolated(unsafe) private static var promptedSources: Set<MediaSourceApp> = []

    // Apple Event four-character codes shared by Apple Music and Spotify scripting dictionaries.
    private static let propPlayerState: OSType = fourCC("pPlS")
    private static let propPlayerPosition: OSType = fourCC("pPos")
    private static let propCurrentTrack: OSType = fourCC("pTrk")
    private static let propCurrentPlaylist: OSType = fourCC("pPla")
    private static let propName: OSType = fourCC("pnam")
    private static let propArtist: OSType = fourCC("pArt")
    private static let propAlbum: OSType = fourCC("pAlb")
    private static let propDuration: OSType = fourCC("pDur")
    private static let propIndex: OSType = fourCC("pidx")
    private static let propFavorited: OSType = fourCC("pLov")
    private static let propMusicShuffleEnabled: OSType = fourCC("pShE")
    private static let propMusicSongRepeat: OSType = fourCC("pRpt")
    private static let enumRepeatOff: OSType = fourCC("kRpO")
    private static let enumRepeatAll: OSType = fourCC("kAll")
    private static let enumRepeatOne: OSType = fourCC("kRp1")
    private static let propArtworkRawData: OSType = fourCC("pRaw")
    private static let propSpotifyArtworkURL: OSType = fourCC("aUrl")
    private static let propSpotifyStarred: OSType = fourCC("spSt")
    private static let propSpotifyShuffling: OSType = fourCC("pShu")
    private static let propSpotifyRepeating: OSType = fourCC("pRep")
    private static let classArtwork: OSType = fourCC("cArt")
    private static let classTrack: OSType = fourCC("cTrk")
    private static let statePlaying: OSType = fourCC("kPSP")
    private static let statePaused: OSType = fourCC("kPSp")
    private static let musicEventClass: OSType = fourCC("hook")
    private static let musicPlayPauseID: OSType = fourCC("PlPs")
    private static let musicNextID: OSType = fourCC("Next")
    private static let musicBackID: OSType = fourCC("Prev")
    private static let musicPlayID: OSType = fourCC("Play")
    private static let spotifyEventClass: OSType = fourCC("spfy")
    private static let spotifyPlayPauseID: OSType = fourCC("PlPs")
    private static let spotifyNextID: OSType = fourCC("Next")
    private static let spotifyPrevID: OSType = fourCC("Prev")
    private static let kasetEventClass: OSType = fourCC("Kast")
    private static let kasetInfoEventID: OSType = fourCC("info")
    private static let kasetSeekEventID: OSType = fourCC("seek")
    private static let kasetToggleEventID: OSType = fourCC("togg")
    private static let kasetNextEventID: OSType = fourCC("next")
    private static let kasetPrevEventID: OSType = fourCC("prev")
    private static let kasetLikeEventID: OSType = fourCC("like")
    private static let kasetShuffleEventID: OSType = fourCC("shuf")
    private static let kasetRepeatEventID: OSType = fourCC("repe")
    private static let kasetGetQueueEventID: OSType = fourCC("gque")
    private static let kasetPlayIndexEventID: OSType = fourCC("plix")
    private static let kasetRemoveQueueEventID: OSType = fourCC("remq")

    private static func fourCC(_ s: String) -> OSType {
        var result: OSType = 0
        for byte in s.utf8 {
            result = (result << 8) | OSType(byte)
        }
        return result
    }

    /// Queries all enabled, currently running sources off the main actor using each app's exact PID
    /// (`NSAppleEventDescriptor(processIdentifier:)` avoids LaunchServices bundle-ID misrouting/timeouts
    /// on multi-process WebKit apps like Kaset and avoids ever launching a quit app).
    static func pollRunningSources(
        enabledSources: [MediaSourceApp],
        runningPIDs: [MediaSourceApp: pid_t]
    ) async -> [MediaSourceApp: QueryOutcome] {
        let targets: [(MediaSourceApp, pid_t)] = enabledSources.compactMap { source in
            guard let pid = runningPIDs[source] else { return nil }
            return (source, pid)
        }
        guard !targets.isEmpty else { return [:] }
        return await withCheckedContinuation { continuation in
            polling.async {
                var results: [MediaSourceApp: QueryOutcome] = [:]
                for (source, pid) in targets {
                    results[source] = querySync(source, pid: pid, cached: metadata[source])
                }
                continuation.resume(returning: results)
            }
        }
    }

    /// Sends a public Apple Event seek to a player that advertises support.
    /// Returns `nil` on success, or an OSStatus error code when the player rejects or fails the Apple Event.
    static func seek(source: MediaSourceApp, pid: pid_t, to seconds: Double) async -> Int32? {
        guard seconds.isFinite else { return -1 }
        let clamped = max(0, seconds)
        return await withCheckedContinuation { continuation in
            queue.async {
                let target = NSAppleEventDescriptor(processIdentifier: pid)
                let position = NSAppleEventDescriptor(double: clamped)
                let isKaset = source == .kaset || source == .kasetPlus
                let event = NSAppleEventDescriptor.appleEvent(
                    withEventClass: isKaset ? kasetEventClass : AEEventClass(kAECoreSuite),
                    eventID: isKaset ? kasetSeekEventID : AEEventID(kAESetData),
                    targetDescriptor: target,
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID)
                )
                if isKaset {
                    event.setParam(position, forKeyword: AEKeyword(keyDirectObject))
                } else {
                    let specifier = propertySpecifier(code: propPlayerPosition, container: .null())
                    event.setParam(specifier, forKeyword: AEKeyword(keyDirectObject))
                    event.setParam(position, forKeyword: AEKeyword(keyAEData))
                }
                do {
                    let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout)
                    if let errDesc = reply.forKeyword(AEKeyword(keyErrorNumber)), errDesc.int32Value != 0 {
                        continuation.resume(returning: errDesc.int32Value)
                    } else {
                        continuation.resume(returning: nil)
                    }
                } catch let error as NSError {
                    continuation.resume(returning: Int32(error.code))
                }
            }
        }
    }

    // MARK: - Transport, Artwork, & Up Next Queue Commands

    static func togglePlayPause(source: MediaSourceApp, pid: pid_t?) async {
        let (eventClass, eventID): (OSType, OSType)
        switch source {
        case .music: (eventClass, eventID) = (musicEventClass, musicPlayPauseID)
        case .spotify: (eventClass, eventID) = (spotifyEventClass, spotifyPlayPauseID)
        case .kaset, .kasetPlus: (eventClass, eventID) = (kasetEventClass, kasetToggleEventID)
        }
        await sendSimpleCommand(source: source, pid: pid, eventClass: eventClass, eventID: eventID)
    }

    static func nextTrack(source: MediaSourceApp, pid: pid_t?) async {
        let (eventClass, eventID): (OSType, OSType)
        switch source {
        case .music: (eventClass, eventID) = (musicEventClass, musicNextID)
        case .spotify: (eventClass, eventID) = (spotifyEventClass, spotifyNextID)
        case .kaset, .kasetPlus: (eventClass, eventID) = (kasetEventClass, kasetNextEventID)
        }
        await sendSimpleCommand(source: source, pid: pid, eventClass: eventClass, eventID: eventID)
    }

    static func previousTrack(source: MediaSourceApp, pid: pid_t?) async {
        let (eventClass, eventID): (OSType, OSType)
        switch source {
        case .music: (eventClass, eventID) = (musicEventClass, musicBackID)
        case .spotify: (eventClass, eventID) = (spotifyEventClass, spotifyPrevID)
        case .kaset, .kasetPlus: (eventClass, eventID) = (kasetEventClass, kasetPrevEventID)
        }
        await sendSimpleCommand(source: source, pid: pid, eventClass: eventClass, eventID: eventID)
    }

    private static func accepted(_ event: NSAppleEventDescriptor) -> Bool {
        guard let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout) else { return false }
        return (reply.forKeyword(AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0
    }

    static func toggleLike(source: MediaSourceApp, pid: pid_t?, currentlyLiked: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                let target = pid.map { NSAppleEventDescriptor(processIdentifier: $0) }
                    ?? NSAppleEventDescriptor(bundleIdentifier: source.bundleIdentifier)
                switch source {
                case .kaset, .kasetPlus:
                    let event = NSAppleEventDescriptor.appleEvent(
                        withEventClass: kasetEventClass,
                        eventID: kasetLikeEventID,
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    continuation.resume(returning: accepted(event) ? !currentlyLiked : currentlyLiked)
                case .music:
                    let trackSpec = propertySpecifier(code: propCurrentTrack, container: .null())
                    let favSpec = propertySpecifier(code: propFavorited, container: trackSpec)
                    let event = NSAppleEventDescriptor.appleEvent(
                        withEventClass: AEEventClass(kAECoreSuite),
                        eventID: AEEventID(kAESetData),
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    event.setParam(favSpec, forKeyword: AEKeyword(keyDirectObject))
                    event.setParam(NSAppleEventDescriptor(boolean: !currentlyLiked), forKeyword: AEKeyword(keyAEData))
                    if let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout),
                       (reply.forKeyword(AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0 {
                        continuation.resume(returning: !currentlyLiked)
                    } else {
                        continuation.resume(returning: currentlyLiked)
                    }
                case .spotify:
                    continuation.resume(returning: currentlyLiked)
                }
            }
        }
    }

    static func toggleShuffle(source: MediaSourceApp, pid: pid_t?, currentlyShuffling: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                let target = pid.map { NSAppleEventDescriptor(processIdentifier: $0) }
                    ?? NSAppleEventDescriptor(bundleIdentifier: source.bundleIdentifier)
                let nextVal = !currentlyShuffling
                switch source {
                case .kaset, .kasetPlus:
                    let event = NSAppleEventDescriptor.appleEvent(
                        withEventClass: kasetEventClass,
                        eventID: kasetShuffleEventID,
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    continuation.resume(returning: accepted(event) ? nextVal : currentlyShuffling)
                case .music, .spotify:
                    let code = (source == .music) ? propMusicShuffleEnabled : propSpotifyShuffling
                    let spec = propertySpecifier(code: code, container: .null())
                    let event = NSAppleEventDescriptor.appleEvent(
                        withEventClass: AEEventClass(kAECoreSuite),
                        eventID: AEEventID(kAESetData),
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    event.setParam(spec, forKeyword: AEKeyword(keyDirectObject))
                    event.setParam(NSAppleEventDescriptor(boolean: nextVal), forKeyword: AEKeyword(keyAEData))
                    if let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout),
                       (reply.forKeyword(AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0 {
                        continuation.resume(returning: nextVal)
                    } else {
                        continuation.resume(returning: currentlyShuffling)
                    }
                }
            }
        }
    }

    static func cycleRepeat(source: MediaSourceApp, pid: pid_t?, currentMode: PlaybackRepeatMode) async -> PlaybackRepeatMode {
        let nextMode: PlaybackRepeatMode
        switch source {
        case .spotify:
            nextMode = (currentMode == .off) ? .all : .off
        case .music, .kaset, .kasetPlus:
            switch currentMode {
            case .off: nextMode = .all
            case .all: nextMode = .one
            case .one: nextMode = .off
            }
        }
        return await withCheckedContinuation { continuation in
            queue.async {
                let target = pid.map { NSAppleEventDescriptor(processIdentifier: $0) }
                    ?? NSAppleEventDescriptor(bundleIdentifier: source.bundleIdentifier)
                switch source {
                case .kaset, .kasetPlus:
                    let event = NSAppleEventDescriptor.appleEvent(
                        withEventClass: kasetEventClass,
                        eventID: kasetRepeatEventID,
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    continuation.resume(returning: accepted(event) ? nextMode : currentMode)
                case .music:
                    let spec = propertySpecifier(code: propMusicSongRepeat, container: .null())
                    let enumCode: OSType
                    switch nextMode {
                    case .off: enumCode = enumRepeatOff
                    case .all: enumCode = enumRepeatAll
                    case .one: enumCode = enumRepeatOne
                    }
                    let event = NSAppleEventDescriptor.appleEvent(
                        withEventClass: AEEventClass(kAECoreSuite),
                        eventID: AEEventID(kAESetData),
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    event.setParam(spec, forKeyword: AEKeyword(keyDirectObject))
                    event.setParam(NSAppleEventDescriptor(enumCode: enumCode), forKeyword: AEKeyword(keyAEData))
                    if let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout),
                       (reply.forKeyword(AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0 {
                        continuation.resume(returning: nextMode)
                    } else {
                        continuation.resume(returning: currentMode)
                    }
                case .spotify:
                    let spec = propertySpecifier(code: propSpotifyRepeating, container: .null())
                    let event = NSAppleEventDescriptor.appleEvent(
                        withEventClass: AEEventClass(kAECoreSuite),
                        eventID: AEEventID(kAESetData),
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    event.setParam(spec, forKeyword: AEKeyword(keyDirectObject))
                    event.setParam(NSAppleEventDescriptor(boolean: nextMode != .off), forKeyword: AEKeyword(keyAEData))
                    if let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout),
                       (reply.forKeyword(AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0 {
                        continuation.resume(returning: nextMode)
                    } else {
                        continuation.resume(returning: currentMode)
                    }
                }
            }
        }
    }

    /// Fetches raw artwork bytes from Apple Music's `artwork 1 of current track` once per track change.
    static func fetchAppleMusicArtworkData(pid: pid_t?) async -> Data? {
        guard let pid else { return nil }
        return await withCheckedContinuation { continuation in
            queueArtwork.async {
                let target = NSAppleEventDescriptor(processIdentifier: pid)
                let trackSpec = propertySpecifier(code: propCurrentTrack, container: .null())
                let artworkSpec = indexSpecifier(elementClass: classArtwork, index: 1, container: trackSpec)
                if let desc = try? getProperty(propArtworkRawData, of: artworkSpec, target: target),
                   !desc.data.isEmpty {
                    continuation.resume(returning: desc.data)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Read artwork only for mounted rows, without blocking transport commands.
    static func fetchMusicQueueThumbnail(pid: pid_t, item: QueueTrackItem) async -> NSImage? {
        let key = "music-queue:\(pid):\(item.id):\(item.artist)"
        if let hit = TrackMediaExtras.cachedQueueThumbnail(key: key) { return hit }
        return await withCheckedContinuation { continuation in
            queueArtwork.async {
                if let hit = TrackMediaExtras.cachedQueueThumbnail(key: key) {
                    continuation.resume(returning: hit)
                    return
                }
                let target = NSAppleEventDescriptor(processIdentifier: pid)
                let playlist = propertySpecifier(code: propCurrentPlaylist, container: .null())
                let track = indexSpecifier(elementClass: classTrack, index: Int32(item.queueIndex), container: playlist)
                let artwork = indexSpecifier(elementClass: classArtwork, index: 1, container: track)
                guard let name = try? getProperty(propName, of: track, target: target, timeout: 0.6).stringValue,
                      name.trimmingCharacters(in: .whitespacesAndNewlines) == item.title,
                      let data = try? getProperty(propArtworkRawData, of: artwork, target: target, timeout: 0.6).data,
                      !data.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: TrackMediaExtras.decodeQueueThumbnail(data, key: key))
            }
        }
    }

    /// Fetches the active player's upcoming queue off the main actor (called on demand when Mini Player is open).
    static func fetchUpNextQueue(source: MediaSourceApp, pid: pid_t?) async -> [QueueTrackItem]? {
        guard source.supportsQueue, let pid else { return nil }
        return await withCheckedContinuation { continuation in
            queueListing.async {
                let target = NSAppleEventDescriptor(processIdentifier: pid)
                switch source {
                case .kaset, .kasetPlus:
                    continuation.resume(returning: fetchKasetQueueSync(target: target))
                case .music:
                    continuation.resume(returning: fetchMusicQueueSync(target: target))
                case .spotify:
                    continuation.resume(returning: [])
                }
            }
        }
    }

    /// Jumps directly to a queued track (1-based index in Kaset/KasetPlus queue or Apple Music current playlist).
    static func playQueueItem(source: MediaSourceApp, pid: pid_t?, index: Int) async {
        guard index >= 1, Int32(exactly: index) != nil else { return }
        await withCheckedContinuation { continuation in
            queue.async {
                let target = pid.map { NSAppleEventDescriptor(processIdentifier: $0) }
                    ?? NSAppleEventDescriptor(bundleIdentifier: source.bundleIdentifier)
                switch source {
                case .kaset, .kasetPlus:
                    let event = NSAppleEventDescriptor.appleEvent(
                        withEventClass: kasetEventClass,
                        eventID: kasetPlayIndexEventID,
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    event.setParam(NSAppleEventDescriptor(int32: Int32(index)), forKeyword: AEKeyword(keyDirectObject))
                    _ = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout)
                case .music:
                    let playlistSpec = propertySpecifier(code: propCurrentPlaylist, container: .null())
                    let trackSpec = indexSpecifier(elementClass: classTrack, index: Int32(index), container: playlistSpec)
                    let event = NSAppleEventDescriptor.appleEvent(
                        withEventClass: musicEventClass,
                        eventID: musicPlayID,
                        targetDescriptor: target,
                        returnID: AEReturnID(kAutoGenerateReturnID),
                        transactionID: AETransactionID(kAnyTransactionID)
                    )
                    event.setParam(trackSpec, forKeyword: AEKeyword(keyDirectObject))
                    _ = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout)
                case .spotify:
                    break
                }
                continuation.resume()
            }
        }
    }

    /// Removes a queued item by YouTube video ID in Kaset / KasetPlus.
    static func removeFromQueue(source: MediaSourceApp, pid: pid_t?, videoID: String) async {
        guard (source == .kaset || source == .kasetPlus), !videoID.isEmpty else { return }
        await withCheckedContinuation { continuation in
            queue.async {
                let target = pid.map { NSAppleEventDescriptor(processIdentifier: $0) }
                    ?? NSAppleEventDescriptor(bundleIdentifier: source.bundleIdentifier)
                let event = NSAppleEventDescriptor.appleEvent(
                    withEventClass: kasetEventClass,
                    eventID: kasetRemoveQueueEventID,
                    targetDescriptor: target,
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID)
                )
                event.setParam(NSAppleEventDescriptor(string: videoID), forKeyword: AEKeyword(keyDirectObject))
                _ = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout)
                continuation.resume()
            }
        }
    }

    private static func sendSimpleCommand(
        source: MediaSourceApp,
        pid: pid_t?,
        eventClass: OSType,
        eventID: OSType
    ) async {
        await withCheckedContinuation { continuation in
            queue.async {
                let target = pid.map { NSAppleEventDescriptor(processIdentifier: $0) }
                    ?? NSAppleEventDescriptor(bundleIdentifier: source.bundleIdentifier)
                let event = NSAppleEventDescriptor.appleEvent(
                    withEventClass: eventClass,
                    eventID: eventID,
                    targetDescriptor: target,
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID)
                )
                _ = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: aeTimeout)
                continuation.resume()
            }
        }
    }

    private static func fetchKasetQueueSync(target: NSAppleEventDescriptor) -> [QueueTrackItem]? {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: kasetEventClass,
            eventID: kasetGetQueueEventID,
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        guard let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1.8),
              (reply.forKeyword(AEKeyword(keyErrorNumber))?.int32Value ?? 0) == 0,
              let jsonString = reply.forKeyword(AEKeyword(keyDirectObject))?.stringValue ?? reply.stringValue,
              let data = jsonString.data(using: .utf8) else {
            return nil
        }

        let rawItems: [KasetQueueRawItem]
        let explicitCurrentIdx: Int?
        if let payload = try? JSONDecoder().decode(KasetQueuePayload.self, from: data),
           let list = payload.items ?? payload.tracks ?? payload.queue ?? payload.entries {
            rawItems = list
            explicitCurrentIdx = payload.currentIndex
        } else if let array = try? JSONDecoder().decode([KasetQueueRawItem].self, from: data) {
            rawItems = array
            explicitCurrentIdx = nil
        } else {
            return nil
        }

        let activeIndex = explicitCurrentIdx ?? rawItems.firstIndex(where: { $0.isCurrent == true }) ?? -1
        guard activeIndex >= -1, activeIndex < rawItems.count else { return nil }
        let startIdx = max(0, activeIndex + 1)
        guard startIdx < rawItems.count else { return [] }

        return rawItems[startIdx..<min(rawItems.count, startIdx + 24)].enumerated().compactMap { offset, item in
            let zeroBased = startIdx + offset
            let title = (item.title ?? item.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let artist = (item.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rawArt = [item.artworkURL, item.thumbnailURL].compactMap { $0 }.first { !$0.isEmpty }
            let artURL = rawArt
                .flatMap { URL(string: $0) }
                .map { TrackMediaExtras.upgradeArtworkURL($0, targetDimension: 240) }
            let vid = item.audioVideoId ?? item.videoId
            let oneBased = item.index ?? (zeroBased + 1)
            guard oneBased > 0, Int32(exactly: oneBased) != nil else { return nil }
            return QueueTrackItem(
                id: "\(vid ?? title)-\(oneBased)",
                title: title,
                artist: artist,
                artworkURL: artURL,
                queueIndex: oneBased,
                videoID: vid,
                canRemove: vid != nil
            )
        }
    }

    private static func fetchMusicQueueSync(target: NSAppleEventDescriptor) -> [QueueTrackItem]? {
        let trackSpec = propertySpecifier(code: propCurrentTrack, container: .null())
        guard let idxDesc = try? getProperty(propIndex, of: trackSpec, target: target) else {
            return nil
        }
        let currentIdx = Int(idxDesc.int32Value)
        guard currentIdx >= 1, currentIdx <= Int(Int32.max) - 12 else { return nil }

        let playlistSpec = propertySpecifier(code: propCurrentPlaylist, container: .null())
        var items: [QueueTrackItem] = []
        items.reserveCapacity(12)
        for offset in 1...12 {
            let nextIdx = currentIdx + offset
            let itemSpec = indexSpecifier(elementClass: classTrack, index: Int32(nextIdx), container: playlistSpec)
            guard let nameDesc = try? getProperty(propName, of: itemSpec, target: target),
                  let title = nameDesc.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else {
                break
            }
            let artist = (try? getProperty(propArtist, of: itemSpec, target: target).stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            items.append(QueueTrackItem(
                id: "music-\(nextIdx)-\(title)",
                title: title,
                artist: artist,
                artworkURL: nil,
                queueIndex: nextIdx,
                videoID: nil,
                canRemove: false
            ))
        }
        return items
    }

    // MARK: - Per-app AE queries (always called on `queue`)

    private static func querySync(_ source: MediaSourceApp, pid: pid_t, cached: CachedTrackMetadata?) -> QueryOutcome {
        let allowPrompt = promptedSources.insert(source).inserted
        switch source {
        case .kaset, .kasetPlus:
            return queryKaset(source: source, pid: pid, allowPrompt: allowPrompt)
        case .music:
            return queryStandardPlayer(source: .music, pid: pid, durationInMilliseconds: false, cached: cached, allowPrompt: allowPrompt)
        case .spotify:
            return queryStandardPlayer(source: .spotify, pid: pid, durationInMilliseconds: true, cached: cached, allowPrompt: allowPrompt)
        }
    }

    private static func queryKaset(source: MediaSourceApp, pid: pid_t, allowPrompt: Bool) -> QueryOutcome {
        let sentAt = Date.now
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: kasetEventClass,
            eventID: kasetInfoEventID,
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        do {
            let options: NSAppleEventDescriptor.SendOptions = allowPrompt ? [.waitForReply] : [.waitForReply, .neverInteract]
            let reply = try event.sendEvent(options: options, timeout: allowPrompt ? 8.0 : aeTimeout)
            let receivedAt = Date.now
            if let errDesc = reply.forKeyword(AEKeyword(keyErrorNumber)), errDesc.int32Value != 0 {
                return classifyAEError(NSError(domain: NSOSStatusErrorDomain, code: Int(errDesc.int32Value)))
            }
            guard let jsonString = reply.forKeyword(AEKeyword(keyDirectObject))?.stringValue ?? reply.stringValue,
                  let data = jsonString.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(KasetInfoPayload.self, from: data) else {
                return .idle
            }
            if payload.isAd == true { return .idle }
            let title = (payload.currentTrack?.name ?? payload.currentTrack?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return .idle }
            let artist = payload.currentTrack?.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let album = payload.currentTrack?.album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Kaset reports `currentTrack.duration == 0` and puts the real track duration on top-level `duration`.
            let trackDur = payload.currentTrack?.duration ?? 0
            let topDur = payload.duration ?? 0
            let rawDuration = (trackDur.isFinite && trackDur > 0) ? trackDur : topDur
            let duration = (rawDuration.isFinite && rawDuration > 0 && rawDuration < 360_000) ? rawDuration : 0
            let elapsed = max(0, payload.position ?? 0)
            let isPlaying = (payload.isPlaying ?? false) && !(payload.isPaused ?? false)
            let rawVideoID = payload.currentTrack?.videoId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let videoID = (rawVideoID?.count == 11) ? rawVideoID : nil
            let artURL = payload.currentTrack?.artworkURL ?? payload.currentTrack?.thumbnailURL
            let liked: Bool? = payload.likeStatus.map { $0.lowercased() == "liked" || $0.lowercased() == "like" }
            let shuffleFlag = payload.shuffling ?? payload.shuffle ?? payload.isShuffling
            let shuffling: Bool? = shuffleFlag ?? payload.shuffleEnabled ?? payload.shuffleMode.map {
                let s = $0.lowercased()
                return s == "on" || s == "true" || s == "songs" || s == "all" || s == "smart"
            }
            let repeatMode: PlaybackRepeatMode? = (payload.repeating ?? payload.repeatMode ?? payload.`repeat`).flatMap { raw in
                switch raw.lowercased() {
                case "off", "none", "false", "0": return .off
                case "one", "single", "track", "1": return .one
                case "all", "on", "playlist", "context", "true", "2": return .all
                default: return nil
                }
            }
            return .snapshot(MediaSnapshot(
                source: source,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                elapsed: elapsed,
                isPlaying: isPlaying,
                playbackRate: isPlaying ? 1.0 : 0.0,
                videoID: videoID,
                canSeek: payload.canSeek == true && duration > 0,
                artworkURLString: artURL,
                isLiked: liked,
                isShuffling: shuffling,
                repeatMode: repeatMode,
                sentAt: sentAt,
                receivedAt: receivedAt
            ))
        } catch let error as NSError {
            return classifyAEError(error)
        }
    }

    private static func queryStandardPlayer(
        source: MediaSourceApp,
        pid: pid_t,
        durationInMilliseconds: Bool,
        cached: CachedTrackMetadata?,
        allowPrompt: Bool
    ) -> QueryOutcome {
        let target = NSAppleEventDescriptor(processIdentifier: pid)

        let stateReply: NSAppleEventDescriptor
        do {
            stateReply = try getProperty(propPlayerState, of: .null(), target: target, allowPrompt: allowPrompt)
        } catch let error as NSError {
            return classifyAEError(error)
        }

        let stateCode = stateReply.enumCodeValue
        guard stateCode == statePlaying || stateCode == statePaused else {
            return .idle
        }
        let isPlaying = (stateCode == statePlaying)

        let trackSpec = propertySpecifier(code: propCurrentTrack, container: .null())
        do {
            let nameDesc = try getProperty(propName, of: trackSpec, target: target)
            let title = nameDesc.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { return .idle }

            let artist: String
            let album: String
            let duration: Double
            var artworkURLString: String?
            var isLiked: Bool?
            let idCode = fourCC(source == .music ? "pPIS" : "ID  ")
            let id = (try? getProperty(idCode, of: trackSpec, target: target).stringValue) ?? ""
            if let cached, cached.pid == pid, cached.id == id, cached.title == title, !id.isEmpty {
                artist = cached.artist
                album = cached.album
                duration = cached.duration
            } else {
                artist = (try? getProperty(propArtist, of: trackSpec, target: target).stringValue)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                album = (try? getProperty(propAlbum, of: trackSpec, target: target).stringValue)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                var parsedDuration = 0.0
                if let durDesc = try? getProperty(propDuration, of: trackSpec, target: target) {
                    let raw = extractDouble(from: durDesc) ?? 0
                    if durationInMilliseconds {
                        // Spotify's scripting dictionary reports duration in milliseconds.
                        parsedDuration = raw > 1000 ? raw / 1000.0 : raw
                    } else {
                        parsedDuration = raw
                    }
                }
                duration = (parsedDuration.isFinite && parsedDuration > 0 && parsedDuration < 360_000) ? parsedDuration : 0

                if !id.isEmpty, !artist.isEmpty, duration > 0 {
                    metadata[source] = CachedTrackMetadata(pid: pid, id: id, title: title, artist: artist, album: album, duration: duration)
                }
            }
            // Favorite status remains mutable on a cached track.
            if source == .spotify {
                artworkURLString = (try? getProperty(propSpotifyArtworkURL, of: trackSpec, target: target).stringValue)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                isLiked = try? getProperty(propSpotifyStarred, of: trackSpec, target: target).booleanValue
            } else if let favDesc = try? getProperty(propFavorited, of: trackSpec, target: target) {
                isLiked = favDesc.booleanValue
            }

            let sentAt = Date.now
            let posDesc = try getProperty(propPlayerPosition, of: .null(), target: target)
            let receivedAt = Date.now
            let elapsed = max(0, extractDouble(from: posDesc) ?? 0)

            var isShuffling: Bool?
            var repeatMode: PlaybackRepeatMode?
            if source == .music {
                if let shufDesc = try? getProperty(propMusicShuffleEnabled, of: .null(), target: target) {
                    isShuffling = shufDesc.booleanValue
                }
                if let rptDesc = try? getProperty(propMusicSongRepeat, of: .null(), target: target) {
                    switch rptDesc.enumCodeValue {
                    case enumRepeatOne: repeatMode = .one
                    case enumRepeatAll: repeatMode = .all
                    default: repeatMode = .off
                    }
                }
            } else if source == .spotify {
                if let shufDesc = try? getProperty(propSpotifyShuffling, of: .null(), target: target) {
                    isShuffling = shufDesc.booleanValue
                }
                if let rptDesc = try? getProperty(propSpotifyRepeating, of: .null(), target: target) {
                    repeatMode = rptDesc.booleanValue ? .all : .off
                }
            }

            return .snapshot(MediaSnapshot(
                source: source,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                elapsed: elapsed,
                isPlaying: isPlaying,
                playbackRate: isPlaying ? 1.0 : 0.0,
                videoID: nil,
                canSeek: true,
                artworkURLString: artworkURLString,
                isLiked: isLiked,
                isShuffling: isShuffling,
                repeatMode: repeatMode,
                sentAt: sentAt,
                receivedAt: receivedAt
            ))
        } catch let error as NSError {
            return classifyAEError(error)
        }
    }

    private static func propertySpecifier(code: OSType, container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: OSType(typeProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code), forKeyword: AEKeyword(keyAEKeyData))
        return record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) ?? record
    }

    private static func indexSpecifier(elementClass: OSType, index: Int32, container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: elementClass), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formAbsolutePosition)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(NSAppleEventDescriptor(int32: index), forKeyword: AEKeyword(keyAEKeyData))
        return record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) ?? record
    }

    private static func getProperty(
        _ code: OSType,
        of container: NSAppleEventDescriptor,
        target: NSAppleEventDescriptor,
        allowPrompt: Bool = false,
        timeout: TimeInterval = aeTimeout
    ) throws -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kAECoreSuite),
            eventID: AEEventID(kAEGetData),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(propertySpecifier(code: code, container: container), forKeyword: AEKeyword(keyDirectObject))
        let options: NSAppleEventDescriptor.SendOptions = allowPrompt ? [.waitForReply] : [.waitForReply, .neverInteract]
        let reply = try event.sendEvent(options: options, timeout: allowPrompt ? 8.0 : timeout)
        if let errDesc = reply.forKeyword(AEKeyword(keyErrorNumber)), errDesc.int32Value != 0 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errDesc.int32Value))
        }
        return reply.forKeyword(AEKeyword(keyDirectObject)) ?? reply
    }

    private static func extractDouble(from desc: NSAppleEventDescriptor) -> Double? {
        if desc.descriptorType == DescType(typeIEEE64BitFloatingPoint) {
            return desc.doubleValue
        }
        if let coerced = desc.coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint)) {
            return coerced.doubleValue
        }
        if let str = desc.stringValue, let val = Double(str) {
            return val
        }
        return Double(desc.int32Value)
    }

    private static func classifyAEError(_ error: NSError) -> QueryOutcome {
        // -1743 = errAEEventNotPermitted (Automation permission denied by user)
        if error.code == -1743 {
            return .permissionDenied
        }
        return .unavailable
    }
}

/// Coordinates media observation, clock locking/reconciliation, lyrics fetching, and idle pausing
/// across the shelf widget and pop-out window.
@MainActor
public final class LyricsController {
    public let song = LyricsPlaybackModel()

    private weak var hostOwner: BetterLyricsDroplet?
    private var host: DropletHost?
    private var isActive = false

    /// Active visible viewport tokens (shelf widget while shelf is open, pop-out window while shown).
    /// Polling and shelf-hold run strictly while non-empty; 0% idle CPU/GPU when empty.
    private var visibleTokens: Set<UUID> = []
    /// Lightweight playback-watch tokens (e.g. collapsed Mini Player waiting for playback to start).
    private var backgroundWatchTokens: Set<UUID> = []
    private var isShelfWidgetMounted = false
    private var shelfObserver: AnyCancellable?
    private var distributedObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var hasRunningPollingOnlyPlayer = false

    private var pollAgain = false
    private var missedPolls = 0
    private var likeID = UUID(), shuffleID = UUID(), repeatID = UUID()
    private var retryTranslation: Task<Void, Never>?
    private var retryLyricsTask: Task<Void, Never>?
    private var currentKey: String {
        LyricsClient.cacheKey(title: song.title, artist: song.artist, videoID: song.videoID, album: song.album, duration: song.length)
    }
    private var pollTimer: Timer?
    private var currentPollInterval: TimeInterval = 0
    private var pollTask: Task<Void, Never>?
    private var lyricsTask: Task<Void, Never>?
    private var translationTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var queueTask: Task<Void, Never>?
    private var loseSongWorkItem: DispatchWorkItem?
    private var recheckWorkItem: DispatchWorkItem?
    private var transitionIconTask: Task<Void, Never>?
    private var transitionIconWake: Date?
    private var transitionHandoffUntil: Date?
    private var lastManualTrackChange: Date?

    /// True while a surface that needs album artwork & metadata (e.g. Mini Player) is active.
    private var artworkConsumerTokens: Set<UUID> = []
    private var lastArtworkTrackKey = ""
    private var lastArtworkURLString: String?

    // Clock reconciliation & stale-timestamp guard state (mirroring RadianTweaks Player.swift)
    private var asked: Date?
    /// Optimistic play/pause & like locks prevent in-flight polls from flickering back to stale state
    /// while Apple Music / Spotify / Kaset finish processing a button tap.
    private var optimisticPlayState: (isPlaying: Bool, until: Date)?
    private var optimisticLikeState: (isLiked: Bool, until: Date)?
    private var optimisticShuffleState: (isShuffling: Bool, until: Date)?
    private var optimisticRepeatState: (mode: PlaybackRepeatMode, until: Date)?
    private var clockGeneration = 0
    private var hasClockLock = false
    private var driftStreak = 0
    private var lastDriftSign = 0
    private var lastReportedElapsed = -1.0
    private var lastReportedPlaying = false
    private var lastSampledAdvanceDate: Date?
    private var lastQuantizedSecond: Int?
    private var lastQuantizedPollDate: Date?
    private var lastQuantizedAdvanceDate: Date?
    private var lastLyricsKey = ""
    private var lastTranslationKey = ""
    private var deniedBackoffUntil: [MediaSourceApp: Date] = [:]

    /// Becomes `true` after the first live media poll finishes so preview/harness mounts stay expanded
    /// while live shelf mounts collapse cleanly when nothing is playing or lyrics are unavailable.
    public private(set) var hasCompletedInitialPoll = false

    /// Optional callback invoked when discrete player or lyrics status changes.
    var onDiscreteStateChange: (() -> Void)?

    public init() {}

    func attach(host: DropletHost, owner: BetterLyricsDroplet) {
        self.host = host
        self.hostOwner = owner
        self.isActive = true

        shelfObserver = host.shelf.didChange.sink { [weak self] in
            self?.handleShelfStateChanged()
        }

        let dnc = DistributedNotificationCenter.default()
        let musicObs = dnc.addObserver(
            forName: NSNotification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleExternalMediaNotification(source: .music)
            }
        }
        let spotifyObs = dnc.addObserver(
            forName: NSNotification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleExternalMediaNotification(source: .spotify)
            }
        }
        distributedObservers = [musicObs, spotifyObs]
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map { name in
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let bundleID = app.bundleIdentifier else { return }
                Task { @MainActor [weak self] in
                    guard let self, let source = self.enabledSources().first(where: { $0.bundleIdentifiers.contains(bundleID) }) else { return }
                    self.handleExternalMediaNotification(source: source)
                }
            }
        }
        updatePollingAndShelfHold()
    }

    func detach() {
        isActive = false
        pollAgain = false
        missedPolls = 0
        retryTranslation?.cancel()
        retryLyricsTask?.cancel()
        lastLyricsKey = ""
        lastTranslationKey = ""
        song.lyrics = .idle
        song.translations = [:]
        shelfObserver?.cancel()
        shelfObserver = nil
        let dnc = DistributedNotificationCenter.default()
        for obs in distributedObservers {
            dnc.removeObserver(obs)
        }
        distributedObservers.removeAll()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        hasRunningPollingOnlyPlayer = false

        pollTimer?.invalidate()
        pollTimer = nil
        currentPollInterval = 0
        pollTask?.cancel()
        pollTask = nil
        lyricsTask?.cancel()
        lyricsTask = nil
        translationTask?.cancel()
        translationTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        queueTask?.cancel()
        queueTask = nil
        loseSongWorkItem?.cancel()
        loseSongWorkItem = nil
        recheckWorkItem?.cancel()
        recheckWorkItem = nil
        clearTransitionIcon()
        lastManualTrackChange = nil
        visibleTokens.removeAll()
        backgroundWatchTokens.removeAll()
        artworkConsumerTokens.removeAll()
        lastArtworkTrackKey = ""
        lastArtworkURLString = nil
        isShelfWidgetMounted = false
        deniedBackoffUntil.removeAll()
        hasCompletedInitialPoll = false
        _ = host?.shelf.setHoldsOpen(false)
        host = nil
        hostOwner = nil
    }

    // MARK: - Visibility & Shelf Hold

    var hasVisibleSurface: Bool { !visibleTokens.isEmpty }
    var hasBackgroundWatch: Bool { !backgroundWatchTokens.isEmpty }

    func registerBackgroundPlaybackWatch(_ token: UUID) {
        let wasIdle = visibleTokens.isEmpty && backgroundWatchTokens.isEmpty
        backgroundWatchTokens.insert(token)
        if wasIdle {
            hasClockLock = false
            refreshNow()
        }
        updatePollingAndShelfHold()
    }

    func unregisterBackgroundPlaybackWatch(_ token: UUID) {
        backgroundWatchTokens.remove(token)
        updatePollingAndShelfHold()
    }

    func registerVisibleSurface(_ token: UUID, isShelfWidget: Bool, needsArtwork: Bool = false) {
        let wasEmpty = visibleTokens.isEmpty
        visibleTokens.insert(token)
        if isShelfWidget { isShelfWidgetMounted = true }
        if needsArtwork {
            let hadArtworkConsumers = !artworkConsumerTokens.isEmpty
            artworkConsumerTokens.insert(token)
            if !hadArtworkConsumers && song.hasTrack {
                syncArtworkAndExtrasForCurrentSong(artworkURLString: lastArtworkURLString, force: song.artworkImage == nil)
                updateTransitionIcon()
            }
        }
        if song.hasTrack && (song.lyrics == .idle || (wasEmpty && song.lyrics == .unavailable)) {
            syncLyricsForCurrentSong()
        }
        if wasEmpty {
            if song.hasTrack && lastTranslationKey.isEmpty { syncTranslationsForCurrentSong() }
            hasClockLock = false
            lastQuantizedSecond = nil
            lastQuantizedPollDate = nil
            refreshNow()
        }
        updatePollingAndShelfHold()
    }

    func unregisterVisibleSurface(_ token: UUID, isShelfWidget: Bool) {
        visibleTokens.remove(token)
        artworkConsumerTokens.remove(token)
        if artworkConsumerTokens.isEmpty { clearTransitionIcon() }
        if isShelfWidget { isShelfWidgetMounted = false }
        updatePollingAndShelfHold()
    }

    func handleShelfStateChanged() {
        updatePollingAndShelfHold()
        if hasVisibleSurface && host?.shelf.isExpanded == true {
            hasClockLock = false
            refreshNow()
        }
    }

    func preferencesDidChange() {
        deniedBackoffUntil.removeAll()
        clockGeneration &+= 1
        updatePollingAndShelfHold()
        if hasVisibleSurface {
            refreshNow()
        }
    }

    func updatePollingAndShelfHold() {
        guard isActive else { return }

        // Hold the shelf open only when the user enabled the preference (or pinned manually),
        // our shelf widget is currently mounted, and a track is actively playing.
        let shouldHoldShelf = isShelfWidgetMounted
            && (hostOwner?.shouldHoldShelfOpen(isPlaying: song.isPlaying) ?? false)
        if host?.shelf.holdsOpen != shouldHoldShelf {
            _ = host?.shelf.setHoldsOpen(shouldHoldShelf)
        }

        guard hasVisibleSurface || hasBackgroundWatch else {
            pollTimer?.invalidate()
            pollTimer = nil
            currentPollInterval = 0
            pollTask?.cancel()
            pollTask = nil
            pollAgain = false
            recheckWorkItem?.cancel()
            return
        }

        let desiredInterval: TimeInterval
        if !hasVisibleSurface {
            // Launch and playback notifications wake us promptly. Keep the quicker fallback
            // only while a player without playback notifications is actually running.
            desiredInterval = hasRunningPollingOnlyPlayer ? 3.0 : 8.0
        } else if song.hasTrack && song.isPlaying {
            if song.sourceApp?.sendsDistributedNotifications == false {
                // Kaset updates its internal `player.progress` every ~250ms and pushes no notifications;
                // lock quickly at 0.35s on track start/seek, then track smoothly at 0.65s.
                desiredInterval = hasClockLock ? 0.65 : 0.35
            } else {
                // Apple Music & Spotify push instant DistributedNotifications on track/play/pause/seek,
                // so a calm 3s drift heartbeat is plenty once the clock is locked.
                desiredInterval = hasClockLock ? 3.0 : 0.8
            }
        } else {
            desiredInterval = (song.sourceApp?.sendsDistributedNotifications == false) ? 1.5 : 3.5
        }

        if pollTimer == nil || abs(currentPollInterval - desiredInterval) > 0.05 {
            pollTimer?.invalidate()
            currentPollInterval = desiredInterval
            let timer = Timer(timeInterval: desiredInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { if self?.pollTask == nil { self?.refreshNow() } }
            }
            timer.tolerance = desiredInterval * 0.2
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
        }
    }

    // MARK: - User Actions

    public func seek(to position: Double) {
        guard song.hasTrack, song.canSeek, position.isFinite, let source = song.sourceApp,
              let pid = Self.runningPID(for: source) else { return }
        clearTransitionIcon()
        let clamped = song.length > 0 ? min(max(0, position), song.length) : max(0, position)
        clockGeneration &+= 1
        hasClockLock = false
        driftStreak = 0
        lastQuantizedSecond = nil
        song.move(to: clamped, notify: true)
        asked = .now

        Task { [weak self] in
            if let errCode = await AppleEventsMediaBridge.seek(source: source, pid: pid, to: clamped) {
                await MainActor.run {
                    self?.host?.log.notice("Seek failed for \(source.displayName) (OSStatus \(errCode))")
                }
            }
        }
        scheduleRecheck()
    }

    public func seekRelative(by deltaSeconds: Double) {
        guard song.hasTrack, song.canSeek else { return }
        let target = song.position(at: .now) + deltaSeconds
        seek(to: target)
    }

    public func openActivePlayerApp() {
        guard let source = song.sourceApp else { return }
        let workspace = NSWorkspace.shared
        for bundleID in source.bundleIdentifiers {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { !$0.isTerminated }
            if let app = apps.first(where: { $0.activationPolicy != .prohibited }) ?? apps.first {
                if let url = app.bundleURL {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    workspace.openApplication(at: url, configuration: config)
                } else {
                    app.activate()
                }
                return
            }
        }
        for bundleID in source.bundleIdentifiers {
            if let url = workspace.urlForApplication(withBundleIdentifier: bundleID) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                workspace.openApplication(at: url, configuration: config)
                return
            }
        }
    }

    public func togglePlayPause() {
        guard song.hasTrack, let source = song.sourceApp else { return }
        let nowPos = song.position(at: .now)
        let targetPlaying = !song.isPlaying
        // Discard any in-flight poll or pending recheck captured before this tap and hold the
        // optimistic state briefly until the player confirms (eliminates play/pause icon flicker).
        recheckWorkItem?.cancel()
        recheckWorkItem = nil
        clockGeneration &+= 1
        optimisticPlayState = (targetPlaying, Date.now.addingTimeInterval(1.5))
        hasClockLock = false
        if !targetPlaying { clearTransitionIcon() }
        song.isPlaying = targetPlaying
        song.move(to: nowPos, notify: true)
        onDiscreteStateChange?()

        let pid = Self.runningPID(for: source)
        Task { [weak self] in
            await AppleEventsMediaBridge.togglePlayPause(source: source, pid: pid)
            await MainActor.run { self?.scheduleRecheck(after: 0.45) }
        }
        updatePollingAndShelfHold()
    }

    public func nextTrack() {
        guard song.hasTrack, let source = song.sourceApp else { return }
        noteManualTrackChange()
        hasClockLock = false
        let pid = Self.runningPID(for: source)
        Task { [weak self] in
            await AppleEventsMediaBridge.nextTrack(source: source, pid: pid)
            await MainActor.run { self?.scheduleRecheck() }
        }
    }

    public func previousTrack() {
        guard song.hasTrack, let source = song.sourceApp else { return }
        noteManualTrackChange()
        hasClockLock = false
        let pid = Self.runningPID(for: source)
        Task { [weak self] in
            await AppleEventsMediaBridge.previousTrack(source: source, pid: pid)
            await MainActor.run { self?.scheduleRecheck() }
        }
    }

    public func toggleLike() {
        guard song.hasTrack, let source = song.sourceApp, source.supportsLikeMutation else { return }
        let id = UUID()
        likeID = id
        let currentlyLiked = song.isLiked
        let targetLiked = !currentlyLiked
        optimisticLikeState = (targetLiked, Date.now.addingTimeInterval(0.95))
        song.isLiked = targetLiked
        let pid = Self.runningPID(for: source)
        Task { [weak self] in
            let confirmed = await AppleEventsMediaBridge.toggleLike(source: source, pid: pid, currentlyLiked: currentlyLiked)
            await MainActor.run {
                guard let self, self.isActive, self.likeID == id, self.song.sourceApp == source else { return }
                self.song.isLiked = confirmed
                self.optimisticLikeState = (confirmed, Date.now.addingTimeInterval(0.6))
            }
        }
    }

    public func toggleShuffle() {
        guard song.hasTrack, let source = song.sourceApp else { return }
        let id = UUID()
        shuffleID = id
        let current = song.isShuffling
        let target = !current
        optimisticShuffleState = (target, Date.now.addingTimeInterval(1.2))
        song.isShuffling = target
        let pid = Self.runningPID(for: source)
        Task { [weak self] in
            let confirmed = await AppleEventsMediaBridge.toggleShuffle(source: source, pid: pid, currentlyShuffling: current)
            await MainActor.run {
                guard let self, self.isActive, self.shuffleID == id, self.song.sourceApp == source else { return }
                self.song.isShuffling = confirmed
                self.optimisticShuffleState = (confirmed, Date.now.addingTimeInterval(0.75))
            }
        }
    }

    public func cycleRepeat() {
        guard song.hasTrack, let source = song.sourceApp else { return }
        let id = UUID()
        repeatID = id
        let current = song.repeatMode
        let next: PlaybackRepeatMode
        if source == .spotify {
            next = (current == .off) ? .all : .off
        } else {
            switch current {
            case .off: next = .all
            case .all: next = .one
            case .one: next = .off
            }
        }
        optimisticRepeatState = (next, Date.now.addingTimeInterval(1.2))
        song.repeatMode = next
        let pid = Self.runningPID(for: source)
        Task { [weak self] in
            let confirmed = await AppleEventsMediaBridge.cycleRepeat(source: source, pid: pid, currentMode: current)
            await MainActor.run {
                guard let self, self.isActive, self.repeatID == id, self.song.sourceApp == source else { return }
                self.song.repeatMode = confirmed
                self.optimisticRepeatState = (confirmed, Date.now.addingTimeInterval(0.75))
            }
        }
    }

    public func refreshQueue() {
        guard isActive, song.hasTrack, let source = song.sourceApp, source.supportsQueue else {
            if !song.upNextQueue.isEmpty { song.upNextQueue = [] }
            song.isLoadingQueue = false
            return
        }
        queueTask?.cancel()
        song.isLoadingQueue = true
        let pid = Self.runningPID(for: source)
        let track = (song.title, song.artist, song.album, song.videoID)
        queueTask = Task { [weak self] in
            let items = await AppleEventsMediaBridge.fetchUpNextQueue(source: source, pid: pid)
            guard let self, !Task.isCancelled else { return }
            self.song.isLoadingQueue = false
            let current = (self.song.title, self.song.artist, self.song.album, self.song.videoID)
            guard self.song.hasTrack, self.song.sourceApp == source, current == track else { return }
            self.song.queueUnavailable = items == nil
            if self.song.upNextQueue != items { self.song.upNextQueue = items ?? [] }
        }
    }

    func loadQueueThumbnail(_ item: QueueTrackItem) async -> NSImage? {
        if let url = item.artworkURL { return await TrackMediaExtras.loadQueueThumbnail(from: url) }
        guard !Task.isCancelled, song.sourceApp == .music, song.upNextQueue.contains(item),
              let pid = Self.runningPID(for: .music) else { return nil }
        return await AppleEventsMediaBridge.fetchMusicQueueThumbnail(pid: pid, item: item)
    }

    public func playQueueItem(_ item: QueueTrackItem) {
        guard let source = song.sourceApp, source.supportsQueue, song.upNextQueue.contains(item) else { return }
        noteManualTrackChange()
        let pid = Self.runningPID(for: source)
        Task { [weak self] in
            await AppleEventsMediaBridge.playQueueItem(source: source, pid: pid, index: item.queueIndex)
            await MainActor.run { self?.scheduleRecheck() }
        }
    }

    public func removeFromQueue(_ item: QueueTrackItem) {
        guard let source = song.sourceApp, let vid = item.videoID, song.upNextQueue.contains(item) else { return }
        guard !vid.isEmpty else { return }
        queueTask?.cancel()
        song.upNextQueue = [] // remaining indices may change
        song.isLoadingQueue = true
        let pid = Self.runningPID(for: source)
        queueTask = Task { [weak self] in
            await AppleEventsMediaBridge.removeFromQueue(source: source, pid: pid, videoID: vid)
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, self.isActive, self.song.sourceApp == source else { return }
            self.refreshQueue()
        }
    }

    private static func runningPID(for source: MediaSourceApp) -> pid_t? {
        for bundleID in source.bundleIdentifiers {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { !$0.isTerminated }
            if let mainApp = apps.first(where: { $0.activationPolicy != .prohibited }) ?? apps.first {
                return mainApp.processIdentifier
            }
        }
        return nil
    }

    public func retryLyrics() {
        guard song.hasTrack, !song.title.isEmpty else { return }
        let key = currentKey
        LyricsClient.clearCache(key: key)
        LyricsTranslator.clearCache(forTrackKey: key)
        lastTranslationKey = ""
        syncLyricsForCurrentSong(force: true, bypassCache: true)
    }

    public func translationSettingsDidChange() {
        if !song.translationConfig.enabled {
            translationTask?.cancel()
            translationTask = nil
            lastTranslationKey = ""
            if !song.translations.isEmpty {
                song.translations = [:]
            }
            return
        }
        syncTranslationsForCurrentSong(force: true)
    }

    public func refreshNow() {
        guard isActive else { return }
        guard hasVisibleSurface || hasBackgroundWatch else { return }
        guard pollTask == nil else { pollAgain = true; return }

        let now = Date.now
        let enabled = enabledSources().filter { source in
            if let until = deniedBackoffUntil[source], until > now { return false }
            return true
        }
        // Resolve the main process PID for each enabled running player directly (never scans all processes).
        var runningPIDs: [MediaSourceApp: pid_t] = [:]
        for source in enabled {
            if let pid = Self.runningPID(for: source) {
                runningPIDs[source] = pid
            }
        }
        let pollingOnlyPlayerIsRunning = runningPIDs.keys.contains { !$0.sendsDistributedNotifications }
        if hasRunningPollingOnlyPlayer != pollingOnlyPlayerIsRunning {
            hasRunningPollingOnlyPlayer = pollingOnlyPlayerIsRunning
            updatePollingAndShelfHold()
        }
        let gen = clockGeneration

        pollTask = Task { [weak self] in
            let results = await AppleEventsMediaBridge.pollRunningSources(
                enabledSources: enabled,
                runningPIDs: runningPIDs
            )
            await MainActor.run {
                guard let self, !Task.isCancelled, self.isActive else { return }
                self.pollTask = nil
                defer {
                    if self.pollAgain { self.pollAgain = false; self.refreshNow() }
                }
                guard gen == self.clockGeneration else { return }
                self.applyPollResults(results)
            }
        }
    }

    // MARK: - Notification & Poll Reconciliation

    private func handleExternalMediaNotification(source: MediaSourceApp) {
        guard isActive, enabledSources().contains(source) else { return }
        guard hasVisibleSurface || hasBackgroundWatch else {
            // While hidden, only clear stale lock so reopening snaps immediately.
            hasClockLock = false
            return
        }
        hasClockLock = false
        refreshNow()
    }

    private func enabledSources() -> [MediaSourceApp] {
        MediaSourceApp.allCases.filter { source in
            hostOwner?.isSourceEnabled(source) ?? true
        }
    }

    private func applyPollResults(_ results: [MediaSourceApp: AppleEventsMediaBridge.QueryOutcome]) {
        let firstPoll = !hasCompletedInitialPoll
        hasCompletedInitialPoll = true
        var snapshots: [MediaSnapshot] = []
        var denied = song.permissionDeniedSources

        for (source, outcome) in results {
            switch outcome {
            case .snapshot(let snap):
                snapshots.append(snap)
                denied.remove(source)
                deniedBackoffUntil.removeValue(forKey: source)
            case .idle:
                denied.remove(source)
                deniedBackoffUntil.removeValue(forKey: source)
            case .permissionDenied:
                denied.insert(source)
                deniedBackoffUntil[source] = Date.now.addingTimeInterval(15)
            case .unavailable:
                break
            }
        }

        if song.permissionDeniedSources != denied {
            song.permissionDeniedSources = denied
            onDiscreteStateChange?()
        }

        if let current = song.sourceApp, case .unavailable = results[current], missedPolls < 2,
           !snapshots.contains(where: \.isPlaying) {
            missedPolls += 1
            scheduleRecheck(after: 0.6)
            return
        }
        missedPolls = 0
        guard let chosen = selectBestSnapshot(from: snapshots) else {
            loseSong()
            if firstPoll {
                onDiscreteStateChange?()
            }
            return
        }

        applySnapshot(chosen)
        if firstPoll {
            onDiscreteStateChange?()
        }
    }

    private func selectBestSnapshot(from snapshots: [MediaSnapshot]) -> MediaSnapshot? {
        guard !snapshots.isEmpty else { return nil }
        let playing = snapshots.filter(\.isPlaying)
        if !playing.isEmpty {
            if let current = song.sourceApp, let keep = playing.first(where: { $0.source == current }) {
                return keep
            }
            return playing.first
        }
        if let current = song.sourceApp, let keep = snapshots.first(where: { $0.source == current }) {
            return keep
        }
        return snapshots.first
    }

    private func noteManualTrackChange() {
        lastManualTrackChange = .now
        clearTransitionIcon()
    }

    private func clearTransitionIcon() {
        transitionIconTask?.cancel()
        transitionIconTask = nil
        transitionIconWake = nil
        transitionHandoffUntil = nil
        if song.isAutoMixing { song.isAutoMixing = false }
    }

    func automixPreferenceDidChange() {
        updateTransitionIcon()
    }

    func animatedArtworkPreferenceDidChange(enabled: Bool) {
        guard enabled, !artworkConsumerTokens.isEmpty, song.hasTrack, song.artworkVideoURL == nil else { return }
        syncArtworkAndExtrasForCurrentSong(artworkURLString: lastArtworkURLString, force: true)
    }

    /// Music doesn't report its mix state. Use its playback clock for the outgoing cue,
    /// and carry the cue across a likely automatic handoff without restarting the animation.
    private func handleTrackHandoff(to next: MediaSnapshot) {
        let now = Date.now
        if song.appleMusicAutomixEnabled, !artworkConsumerTokens.isEmpty, song.hasTrack, song.isPlaying, next.isPlaying,
           song.sourceApp == .music, next.source == .music,
           song.length >= 25, song.length - song.position(at: now) <= 18,
           (0...20).contains(next.elapsed),
           lastManualTrackChange.map({ now.timeIntervalSince($0) >= 3 }) ?? true {
            transitionHandoffUntil = now.addingTimeInterval(4)
        } else {
            clearTransitionIcon()
        }
    }

    private func updateTransitionIcon() {
        guard song.appleMusicAutomixEnabled, !artworkConsumerTokens.isEmpty, song.hasTrack, song.isPlaying, song.sourceApp == .music else {
            clearTransitionIcon()
            return
        }

        let now = Date.now
        let remaining = song.length - song.position(at: now)
        let rate = max(0.25, song.playbackRate)
        let showIcon: Bool
        let wake: Date
        if let handoff = transitionHandoffUntil, handoff > now {
            showIcon = true
            wake = handoff
        } else if song.length >= 25, remaining > 0 {
            transitionHandoffUntil = nil
            let tailStart = now.addingTimeInterval((remaining - 10) / rate)
            let manualCooldown = lastManualTrackChange?.addingTimeInterval(3) ?? .distantPast
            let start = max(tailStart, manualCooldown)
            showIcon = start <= now
            wake = showIcon ? now.addingTimeInterval(remaining / rate) : start
        } else {
            clearTransitionIcon()
            return
        }

        if song.isAutoMixing != showIcon { song.isAutoMixing = showIcon }
        // Reuse the one-shot wake when clock reconciliation only nudges it slightly.
        if let scheduled = transitionIconWake, scheduled > now, abs(scheduled.timeIntervalSince(wake)) < 0.10 { return }
        transitionIconTask?.cancel()
        transitionIconWake = wake
        transitionIconTask = Task { [weak self] in
            let delay = max(0.02, wake.timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.transitionIconTask = nil
            self.transitionIconWake = nil
            self.updateTransitionIcon()
        }
    }

    private func applySnapshot(_ snap: MediaSnapshot) {
        loseSongWorkItem?.cancel()
        loseSongWorkItem = nil

        let isNew = !song.hasTrack
            || snap.title != song.title
            || snap.artist != song.artist
            || snap.album != song.album
            || (snap.duration > 0 && song.length > 0 && abs(snap.duration - song.length) > 1)
            || snap.source != song.sourceApp
            || snap.videoID != song.videoID

        let prevPlaying = song.isPlaying
        let prevSource = song.sourceApp
        let prevHasTrack = song.hasTrack

        if isNew {
            handleTrackHandoff(to: snap)
            likeID = UUID(); shuffleID = UUID(); repeatID = UUID()
            optimisticShuffleState = nil; optimisticRepeatState = nil
            song.isShuffling = snap.isShuffling ?? false
            song.repeatMode = snap.repeatMode ?? .off
            song.queueUnavailable = false
            song.isLoadingQueue = false
            queueTask?.cancel()
        }
        if !song.hasTrack { song.hasTrack = true }
        if song.title != snap.title { song.title = snap.title }
        if song.artist != snap.artist { song.artist = snap.artist }
        if song.album != snap.album { song.album = snap.album }
        if song.videoID != snap.videoID { song.videoID = snap.videoID }
        if song.sourceApp != snap.source { song.sourceApp = snap.source }
        if song.length != snap.duration { song.length = snap.duration }
        if song.canSeek != snap.canSeek { song.canSeek = snap.canSeek }

        if let liked = snap.isLiked {
            if let optLike = optimisticLikeState, !isNew, optLike.until > .now {
                if liked == optLike.isLiked {
                    optimisticLikeState = nil
                    if song.isLiked != liked { song.isLiked = liked }
                }
            } else {
                optimisticLikeState = nil
                if song.isLiked != liked { song.isLiked = liked }
            }
        }

        if let shuffling = snap.isShuffling {
            if let optShuf = optimisticShuffleState, optShuf.until > .now {
                if shuffling == optShuf.isShuffling {
                    optimisticShuffleState = nil
                    if song.isShuffling != shuffling { song.isShuffling = shuffling }
                }
            } else {
                optimisticShuffleState = nil
                if song.isShuffling != shuffling { song.isShuffling = shuffling }
            }
        }

        if let rpt = snap.repeatMode {
            if let optRpt = optimisticRepeatState, optRpt.until > .now {
                if rpt == optRpt.mode {
                    optimisticRepeatState = nil
                    if song.repeatMode != rpt { song.repeatMode = rpt }
                }
            } else {
                optimisticRepeatState = nil
                if song.repeatMode != rpt { song.repeatMode = rpt }
            }
        }

        // Keep optimistic user seek visible for 0.6s until the player reflects the seek.
        if let asked, asked.timeIntervalSinceNow > -0.6, !isNew {
            scheduleRecheck()
            return
        }
        asked = nil

        if isNew {
            clockGeneration &+= 1
            optimisticPlayState = nil
            optimisticLikeState = nil
            hasClockLock = false
            driftStreak = 0
            lastDriftSign = 0
            lastReportedElapsed = -1
            lastReportedPlaying = false
            lastSampledAdvanceDate = nil
            lastQuantizedSecond = nil
            lastQuantizedPollDate = nil
            lastQuantizedAdvanceDate = nil
            if snap.isLiked == nil { song.isLiked = false }
            song.isExplicit = false
            song.upNextQueue = []
        }

        // Hold optimistic play/pause steady until the player reflects the new state (prevents flicker).
        var effectiveSnap = snap
        if let optPlay = optimisticPlayState, !isNew, optPlay.until > .now {
            if snap.isPlaying == optPlay.isPlaying {
                optimisticPlayState = nil
            } else {
                effectiveSnap = MediaSnapshot(
                    source: snap.source,
                    title: snap.title,
                    artist: snap.artist,
                    album: snap.album,
                    duration: snap.duration,
                    elapsed: song.position(at: .now),
                    isPlaying: optPlay.isPlaying,
                    playbackRate: optPlay.isPlaying ? 1.0 : 0.0,
                    videoID: snap.videoID,
                    canSeek: snap.canSeek,
                    artworkURLString: snap.artworkURLString,
                    isLiked: snap.isLiked,
                    isShuffling: snap.isShuffling,
                    repeatMode: snap.repeatMode,
                    sentAt: .now,
                    receivedAt: .now
                )
                scheduleRecheck(after: 0.35)
            }
        } else {
            optimisticPlayState = nil
        }

        if song.isPlaying != effectiveSnap.isPlaying { song.isPlaying = effectiveSnap.isPlaying }
        let sampled = !effectiveSnap.source.sendsDistributedNotifications
        let unchanged = !isNew && abs(effectiveSnap.elapsed - lastReportedElapsed) <= 0.001
        let stalled = sampled && effectiveSnap.isPlaying && (effectiveSnap.elapsed < 0.05
            || (unchanged && (lastSampledAdvanceDate?.timeIntervalSinceNow ?? 0) < -1))
        let effectiveRate = stalled ? 0 : (effectiveSnap.playbackRate > 0 && effectiveSnap.playbackRate <= 4) ? effectiveSnap.playbackRate : 1.0
        if song.playbackRate != effectiveRate {
            song.playbackRate = effectiveRate
            if sampled { song.move(to: effectiveSnap.elapsed, notify: true) }
        }

        reconcileClock(snapshot: effectiveSnap, isNew: isNew)
        updateTransitionIcon()

        if isNew {
            lastArtworkURLString = snap.artworkURLString
            if hasVisibleSurface || effectiveSnap.isPlaying {
                syncLyricsForCurrentSong()
            } else {
                lastLyricsKey = ""
                song.lyrics = .idle
            }
            if !artworkConsumerTokens.isEmpty {
                syncArtworkAndExtrasForCurrentSong(artworkURLString: snap.artworkURLString, force: true)
            } else {
                lastArtworkTrackKey = ""
            }
        } else if let freshURL = snap.artworkURLString, !freshURL.isEmpty, lastArtworkURLString != freshURL {
            lastArtworkURLString = freshURL
            if !artworkConsumerTokens.isEmpty && song.artworkImage == nil {
                syncArtworkAndExtrasForCurrentSong(artworkURLString: freshURL, force: true)
            }
        }

        if isNew || prevPlaying != song.isPlaying || prevSource != song.sourceApp || prevHasTrack != song.hasTrack {
            onDiscreteStateChange?()
        }
        updatePollingAndShelfHold()
    }

    /// Reconciles the local high-precision playback clock against fresh media snapshots without
    /// introducing backward yanks or jitter across word/line boundaries.
    private func reconcileClock(snapshot snap: MediaSnapshot, isNew: Bool) {
        let now = Date.now
        let rawRTT = snap.receivedAt.timeIntervalSince(snap.sentAt)
        let age = snap.isPlaying ? max(0, now.timeIntervalSince(snap.receivedAt)) : 0
        guard snap.elapsed >= 0, snap.elapsed.isFinite else { return }

        if snap.source.reportsQuantizedSeconds {
            reconcileQuantizedClock(snapshot: snap, isNew: isNew, rtt: max(0, min(0.4, rawRTT)), now: now)
            return
        }

        if !snap.source.sendsDistributedNotifications {
            reconcileSampledClock(snapshot: snap, isNew: isNew, rtt: max(0, min(0.6, rawRTT)) + 2 * age, now: now)
            return
        }

        // Sub-second event-driven sources (Apple Music, Spotify): exact RadianTweaks Player.swift reconciliation.
        guard rawRTT >= 0, rawRTT < 0.4 || isNew else { return }
        let rtt = min(0.4, max(0, rawRTT))
        let liveTime = snap.elapsed + (snap.isPlaying ? (rtt * 0.5 + age) * song.playbackRate : 0)

        if isNew {
            hasClockLock = true
            driftStreak = 0
            lastReportedElapsed = snap.elapsed
            lastReportedPlaying = snap.isPlaying
            song.move(to: liveTime, notify: true)
            return
        }

        // Stale-elapsed-time guard: never re-stamp identical elapsed values with `.now` while playing.
        let elapsedChanged = abs(snap.elapsed - lastReportedElapsed) > 0.001
        let playingChanged = snap.isPlaying != lastReportedPlaying
        lastReportedElapsed = snap.elapsed
        lastReportedPlaying = snap.isPlaying

        if !elapsedChanged && !playingChanged && snap.isPlaying {
            return
        }

        let predicted = song.position(at: now)
        let diff = liveTime - predicted

        if !hasClockLock {
            hasClockLock = true
            driftStreak = 0
            if abs(diff) > 0.06 || !snap.isPlaying {
                song.move(to: liveTime, notify: abs(diff) > 0.35 || !snap.isPlaying)
            }
            return
        }

        if abs(diff) > 0.75 || playingChanged {
            driftStreak = 0
            song.move(to: liveTime, notify: true)
        } else if abs(diff) > 0.18 {
            let sign = diff > 0 ? 1 : -1
            if sign == lastDriftSign {
                driftStreak += 1
                if driftStreak >= 2 {
                    driftStreak = 0
                    song.move(to: predicted + diff * 0.5, notify: !snap.isPlaying)
                }
            } else {
                lastDriftSign = sign
                driftStreak = 1
            }
        } else {
            driftStreak = 0
        }
    }

    /// Leading-edge phase-locked clock reconciliation for periodically sampled players (Kaset / KasetPlus).
    /// Kaset samples `player.progress` every ~250 ms (and WebView `timeupdate` ~250–1000 ms), so reported
    /// positions always trail true audio by `age ∈ [0, samplePeriod]` and pause at `0.0` while buffering:
    /// - Never drops slow-RTT snapshots on track switch.
    /// - Holds the local clock pinned while Kaset buffers at `0.0` or stalls mid-track.
    /// - Advances immediately onto fresh leading-edge timestamps so lyrics never lag behind vocals.
    /// - Ignores normal 0–380 ms sample-age jitter instead of yanking lyrics backward.
    private func reconcileSampledClock(snapshot snap: MediaSnapshot, isNew: Bool, rtt: Double, now: Date) {
        let prevElapsed = lastReportedElapsed
        let playingChanged = snap.isPlaying != lastReportedPlaying
        let elapsedChanged = abs(snap.elapsed - prevElapsed) > 0.001
        lastReportedElapsed = snap.elapsed
        lastReportedPlaying = snap.isPlaying

        let halfRTT = snap.isPlaying ? (rtt * 0.5) * song.playbackRate : 0

        if isNew {
            // Stay unlocked (`0.35s` polling) until we observe an active moving timestamp edge.
            hasClockLock = false
            driftStreak = 0
            lastDriftSign = 0
            lastSampledAdvanceDate = now
            // Compensate ~120ms average sample age once audio is actually past the initial 0.0 buffer.
            let sampleLead: Double = (snap.isPlaying && snap.elapsed > 0.05) ? 0.12 : 0.0
            song.move(to: snap.elapsed + halfRTT + sampleLead, notify: true)
            return
        }

        if !snap.isPlaying {
            hasClockLock = false
            driftStreak = 0
            lastSampledAdvanceDate = now
            if playingChanged || abs(snap.elapsed - song.position(at: now)) > 0.15 {
                song.move(to: snap.elapsed, notify: true)
            }
            return
        }

        // Playing, but Kaset reported the exact same timestamp as the previous poll:
        if !elapsedChanged {
            let stuckFor = lastSampledAdvanceDate.map { now.timeIntervalSince($0) } ?? 0
            if snap.elapsed < 0.05 {
                // Track is still buffering at 0.0 — hold lyrics at 0.0 instead of racing ahead!
                hasClockLock = false
                if song.position(at: now) > 0.05 {
                    song.move(to: 0.0, notify: true)
                }
            } else if stuckFor > 1.0 {
                // Mid-song buffer stall — hold at Kaset's position until audio resumes moving.
                hasClockLock = false
                if abs(song.position(at: now) - snap.elapsed) > 0.25 {
                    song.move(to: snap.elapsed, notify: true)
                }
            }
            return
        }

        lastSampledAdvanceDate = now
        let rawLive = snap.elapsed + halfRTT
        let predicted = song.position(at: now)
        let diff = rawLive - predicted

        // Large jump (user scrubbed inside Kaset or buffered track suddenly started moving): snap cleanly.
        if abs(diff) > 0.75 || playingChanged {
            hasClockLock = false
            driftStreak = 0
            song.move(to: rawLive + 0.10, notify: true)
            return
        }

        if !hasClockLock {
            // First moving sample(s) after track start/seek: lock tightly onto the leading edge!
            hasClockLock = true
            driftStreak = 0
            let target = rawLive + 0.10
            if abs(target - predicted) > 0.04 {
                song.move(to: target, notify: abs(target - predicted) > 0.30)
            }
            return
        }

        // Because Kaset's sampled position is always <= true audio time (by 0..250ms sample age):
        // - If `rawLive > predicted`, our local clock is genuinely behind true audio -> advance immediately!
        // - If `rawLive < predicted` within 0.38s, that is normal sample-age jitter -> DO NOT pull backward!
        if diff > 0.04 {
            driftStreak = 0
            let advance = diff > 0.30 ? (diff + 0.08) : (diff * 0.75)
            song.move(to: predicted + advance, notify: diff > 0.35)
        } else if diff < -0.38 {
            if lastDriftSign == -1 {
                driftStreak += 1
                if driftStreak >= 2 {
                    driftStreak = 0
                    song.move(to: rawLive + 0.12, notify: true)
                }
            } else {
                lastDriftSign = -1
                driftStreak = 1
            }
        } else {
            driftStreak = 0
        }
    }

    /// Reconciles integer-second sources (Kaset) by locking onto exact integer second transitions (`N -> N+1`)
    /// so repeated polls of the same integer second never yank the local running clock backward.
    private func reconcileQuantizedClock(snapshot snap: MediaSnapshot, isNew: Bool, rtt: Double, now: Date) {
        let reportedSec = Int(snap.elapsed.rounded(.towardZero))
        let prevSec = lastQuantizedSecond
        let prevPollDate = lastQuantizedPollDate
        let playingChanged = snap.isPlaying != lastReportedPlaying

        lastQuantizedSecond = reportedSec
        lastQuantizedPollDate = now
        lastReportedElapsed = snap.elapsed
        lastReportedPlaying = snap.isPlaying

        if isNew {
            hasClockLock = false
            driftStreak = 0
            lastQuantizedAdvanceDate = now
            let initialEstimate = snap.isPlaying ? Double(reportedSec) + 0.35 : Double(reportedSec)
            song.move(to: initialEstimate, notify: true)
            return
        }

        if !snap.isPlaying {
            let current = song.position(at: now)
            // Keep fractional position inside the reported second when paused, otherwise snap cleanly.
            if current < Double(reportedSec) || current >= Double(reportedSec) + 1.0 || playingChanged {
                song.move(to: Double(reportedSec), notify: true)
            } else {
                song.move(to: current, notify: playingChanged)
            }
            return
        }

        // Actively playing: check if the reported integer second changed.
        if let prevSec {
            let deltaSec = reportedSec - prevSec
            if deltaSec == 0 {
                // Same integer second — DO NOT yank backward unless the local clock ran way ahead (> 1.8s)
                // indicating a stall or buffer wait.
                let predicted = song.position(at: now)
                if predicted - Double(reportedSec) > 1.8 {
                    song.move(to: Double(reportedSec) + 0.5, notify: true)
                }
                return
            }

            lastQuantizedAdvanceDate = now
            let pollGap = prevPollDate.map { min(0.8, max(0, now.timeIntervalSince($0))) } ?? 0.35
            let edgeTime = Double(reportedSec) + (pollGap * 0.5) + (rtt * 0.5)

            if deltaSec < 0 || deltaSec >= 2 {
                // External seek or skip within the same track.
                hasClockLock = true
                driftStreak = 0
                song.move(to: edgeTime, notify: true)
                return
            }

            // Clean +1 second edge! Reconcile with the exact same lock & 2-sample smooth blend discipline.
            let predicted = song.position(at: now)
            let diff = edgeTime - predicted
            if !hasClockLock {
                hasClockLock = true
                driftStreak = 0
                if abs(diff) > 0.08 {
                    song.move(to: edgeTime, notify: abs(diff) > 0.45)
                }
            } else if abs(diff) > 0.85 {
                driftStreak = 0
                song.move(to: edgeTime, notify: true)
            } else if abs(diff) > 0.24 {
                let sign = diff > 0 ? 1 : -1
                if sign == lastDriftSign {
                    driftStreak += 1
                    if driftStreak >= 2 {
                        driftStreak = 0
                        song.move(to: predicted + diff * 0.5, notify: false)
                    }
                } else {
                    lastDriftSign = sign
                    driftStreak = 1
                }
            } else {
                driftStreak = 0
            }
        } else {
            song.move(to: Double(reportedSec) + 0.35, notify: playingChanged)
        }
    }

    private func loseSong() {
        guard song.hasTrack, loseSongWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lyricsTask?.cancel()
            self.lyricsTask = nil
            self.translationTask?.cancel()
            self.translationTask = nil
            self.artworkTask?.cancel()
            self.artworkTask = nil
            self.queueTask?.cancel()
            self.queueTask = nil
            self.lastLyricsKey = ""
            self.lastTranslationKey = ""
            self.lastArtworkTrackKey = ""
            self.lastArtworkURLString = nil
            self.lastReportedElapsed = -1
            self.lastReportedPlaying = false
            self.lastSampledAdvanceDate = nil
            self.lastQuantizedSecond = nil
            self.lastQuantizedPollDate = nil
            self.lastQuantizedAdvanceDate = nil
            self.clockGeneration &+= 1
            self.hasClockLock = false
            self.driftStreak = 0
            self.song.hasTrack = false
            self.song.title = ""
            self.song.artist = ""
            self.song.album = ""
            self.song.videoID = nil
            self.song.sourceApp = nil
            self.song.isPlaying = false
            self.song.length = 0
            self.song.canSeek = false
            self.song.isExplicit = false
            self.song.isLiked = false
            self.clearTransitionIcon()
            self.song.artworkImage = nil
            self.song.artworkBlurredImage = nil
            self.song.artworkVideoURL = nil
            self.song.miniPlayerArtworkContrast = .init()
            self.song.isAccentVeryLight = false
            self.song.artworkAccentColor = LyricsPlaybackModel.defaultAccentColor
            self.song.artworkSecondaryColor = LyricsPlaybackModel.defaultSecondaryAccentColor
            self.song.upNextQueue = []
            self.song.isLoadingQueue = false
            self.song.lyrics = .idle
            if !self.song.translations.isEmpty { self.song.translations = [:] }
            self.song.move(to: 0, notify: true)
            self.loseSongWorkItem = nil
            self.onDiscreteStateChange?()
            self.updatePollingAndShelfHold()
        }
        loseSongWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    private func scheduleRecheck(after delay: TimeInterval = 0.7) {
        recheckWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recheckWorkItem = nil
            self.refreshNow()
        }
        recheckWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Lyrics Fetch Lifecycle

    private func syncLyricsForCurrentSong(force: Bool = false, bypassCache: Bool = false) {
        let key = currentKey
        retryLyricsTask?.cancel()
        if !force, key == lastLyricsKey, song.lyrics != .idle, song.lyrics != .unavailable {
            syncTranslationsForCurrentSong()
            return
        }
        if !bypassCache, !force, let hit = LyricsClient.cached(key: key) {
            lastLyricsKey = key
            if !song.translations.isEmpty { song.translations = [:] }
            lastTranslationKey = ""
            withAnimation(LyricsMotion.animation) { song.lyrics = hit }
            syncTranslationsForCurrentSong()
            onDiscreteStateChange?()
            return
        }
        guard !song.title.isEmpty else { return }
        lastLyricsKey = key
        lastTranslationKey = ""
        lyricsTask?.cancel()
        translationTask?.cancel()
        translationTask = nil
        if !song.translations.isEmpty { song.translations = [:] }
        song.lyrics = .loading
        onDiscreteStateChange?()

        let title = song.title
        let artist = song.artist
        let album = song.album
        let length = song.length
        let videoID = song.videoID
        lyricsTask = Task { [weak self] in
            let result = await LyricsClient.fetch(
                title: title,
                artist: artist,
                album: album,
                duration: length,
                videoID: videoID,
                bypassCache: bypassCache
            )
            await MainActor.run {
                guard let self, !Task.isCancelled, self.lastLyricsKey == key else { return }
                withAnimation(LyricsMotion.animation) { self.song.lyrics = result }
                if result == .unavailable && !bypassCache {
                    self.retryLyricsTask = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(30)) } catch { return }
                        guard let self, self.isActive, self.hasVisibleSurface, self.currentKey == key, self.song.lyrics == .unavailable else { return }
                        self.syncLyricsForCurrentSong(force: true, bypassCache: true)
                    }
                }
                self.syncTranslationsForCurrentSong(bypassCache: bypassCache)
                self.onDiscreteStateChange?()
            }
        }
    }

    private func syncTranslationsForCurrentSong(force: Bool = false, bypassCache: Bool = false) {
        let config = song.translationConfig
        guard config.enabled,
              case .loaded(let lines, _, _) = song.lyrics,
              !lines.isEmpty else {
            translationTask?.cancel()
            translationTask = nil
            lastTranslationKey = ""
            if !song.translations.isEmpty { song.translations = [:] }
            return
        }

        let trackKey = currentKey
        let targetLang = config.targetLanguage
        let trKey = "\(trackKey)|\(targetLang.resolvedCode.lowercased())|\(song.lyricsRevision)"
        if !force, !bypassCache, trKey == lastTranslationKey { return }

        if !bypassCache, let cached = LyricsTranslator.cached(trackKey: trackKey, language: targetLang, lines: lines) {
            translationTask?.cancel()
            translationTask = nil
            lastTranslationKey = trKey
            if song.translations != cached {
                withAnimation(LyricsMotion.animation) {
                    song.translations = cached
                }
            }
            return
        }

        lastTranslationKey = trKey
        translationTask?.cancel()
        if !song.translations.isEmpty { song.translations = [:] }

        let expectedLyricsRev = song.lyricsRevision
        translationTask = Task { [weak self] in
            let result = await LyricsTranslator.translate(
                lines: lines,
                trackKey: trackKey,
                language: targetLang,
                bypassCache: bypassCache
            )
            await MainActor.run {
                guard let self,
                      !Task.isCancelled,
                      self.lastTranslationKey == trKey,
                      self.song.lyricsRevision == expectedLyricsRev,
                      self.song.translationConfig.enabled else { return }
                if !result.succeeded && !bypassCache {
                    // Transient network / provider failure: keep any partial embedded translations and
                    // allow a retry after a short cooldown instead of locking the track empty forever.
                    self.host?.log.notice("Lyrics translation unavailable for \(self.song.title); will retry later")
                    let failedKey = trKey
                    self.retryTranslation?.cancel()
                    self.retryTranslation = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(20)) } catch { return }
                        guard let self, self.isActive, self.lastTranslationKey == failedKey else { return }
                        self.lastTranslationKey = ""
                        if self.hasVisibleSurface { self.syncTranslationsForCurrentSong(force: true, bypassCache: true) }
                    }
                }
                if self.song.translations != result.translations {
                    withAnimation(LyricsMotion.animation) {
                        self.song.translations = result.translations
                    }
                }
            }
        }
    }

    // MARK: - Artwork & Metadata Enrichment (Mini Player Only)

    private func syncArtworkAndExtrasForCurrentSong(artworkURLString: String?, force: Bool) {
        guard song.hasTrack, !song.title.isEmpty, let source = song.sourceApp else { return }
        let trackKey = "\(source.rawValue)|\(currentKey)"
        if !force, trackKey == lastArtworkTrackKey, song.artworkImage != nil { return }
        lastArtworkTrackKey = trackKey
        artworkTask?.cancel()
        // Clear any previous track's animated video immediately so the next track's static art appears cleanly.
        if song.artworkVideoURL != nil {
            song.artworkVideoURL = nil
        }

        let title = song.title
        let artist = song.artist
        let album = song.album
        let pid = Self.runningPID(for: source)
        let directURL = artworkURLString.flatMap { URL(string: $0) }
        let includeMotionArtwork = song.animatedArtworkEnabled && !song.lowPowerOptions.contains(.staticArtwork)

        artworkTask = Task { [weak self] in
            async let enrichmentTask = TrackMediaExtras.fetchEnrichment(
                title: title,
                artist: artist,
                album: album,
                includeMotionArtwork: includeMotionArtwork
            )

            var resolved: TrackMediaExtras.ResolvedArtwork?
            if let directURL {
                let upgradedURL = TrackMediaExtras.upgradeArtworkURL(directURL, targetDimension: 1000)
                if upgradedURL != directURL {
                    resolved = await TrackMediaExtras.resolveArtwork(url: upgradedURL)
                }
                if resolved == nil {
                    resolved = await TrackMediaExtras.resolveArtwork(url: directURL)
                }
            } else if source == .music {
                if let rawData = await AppleEventsMediaBridge.fetchAppleMusicArtworkData(pid: pid) {
                    guard !Task.isCancelled else { return }
                    resolved = await TrackMediaExtras.decodeArtwork(rawData, key: trackKey)
                }
            }

            // Deliver immediate high-res static artwork right away without waiting for animated video HTML scrape.
            if let earlyResolved = resolved, !earlyResolved.isLowResolution {
                await MainActor.run {
                    guard let self, !Task.isCancelled, self.lastArtworkTrackKey == trackKey else { return }
                    self.song.artworkBlurredImage = earlyResolved.blurredImage
                    self.song.miniPlayerArtworkContrast = earlyResolved.contrast
                    self.song.isAccentVeryLight = earlyResolved.isAccentVeryLight
                    self.song.artworkAccentColor = earlyResolved.primaryColor
                    self.song.artworkSecondaryColor = earlyResolved.secondaryColor
                    self.song.artworkImage = earlyResolved.image
                }
            }

            let enrichment = await enrichmentTask
            // Upgrade automatically to crisp 1000×1000 Apple/iTunes album cover if direct art is missing or low-res (<300px).
            if (resolved == nil || resolved?.isLowResolution == true),
               let fallbackURL = enrichment.fallbackArtworkURL,
               let hiResFallback = await TrackMediaExtras.resolveArtwork(url: fallbackURL) {
                resolved = hiResFallback
            }

            await MainActor.run {
                guard let self, !Task.isCancelled, self.lastArtworkTrackKey == trackKey else { return }
                if self.song.isExplicit != enrichment.isExplicit {
                    self.song.isExplicit = enrichment.isExplicit
                }
                if self.song.artworkVideoURL != enrichment.animatedArtworkURL {
                    self.song.artworkVideoURL = enrichment.animatedArtworkURL
                }
                if let resolved {
                    if self.song.artworkImage !== resolved.image {
                        self.song.artworkBlurredImage = resolved.blurredImage
                        self.song.miniPlayerArtworkContrast = resolved.contrast
                        self.song.isAccentVeryLight = resolved.isAccentVeryLight
                        self.song.artworkAccentColor = resolved.primaryColor
                        self.song.artworkSecondaryColor = resolved.secondaryColor
                        self.song.artworkImage = resolved.image
                    }
                } else {
                    self.song.artworkBlurredImage = nil
                    self.song.miniPlayerArtworkContrast = .init()
                    self.song.isAccentVeryLight = false
                    self.song.artworkAccentColor = LyricsPlaybackModel.defaultAccentColor
                    self.song.artworkSecondaryColor = LyricsPlaybackModel.defaultSecondaryAccentColor
                    self.song.artworkImage = nil
                }
            }
        }
    }
}
