import AppKit
import CoreImage
import Foundation
import ImageIO
import SwiftUI

/// Lightweight off-main-actor fetcher & cache for high-res track artwork, Apple Music animated
/// square album covers (`.mp4` / `.m3u8`), edge-clamped pre-blurred artwork backdrops, 2-stop
/// vibrant gradient palettes, and explicit-content badges.
enum TrackMediaExtras {
    struct TrackEnrichment: Sendable {
        let isExplicit: Bool
        let fallbackArtworkURL: URL?
        let animatedArtworkURL: URL?
        let didCheckMotionArtwork: Bool
    }

    struct ResolvedArtwork: @unchecked Sendable {
        let image: NSImage
        let blurredImage: NSImage
        let primaryColor: Color
        let secondaryColor: Color
        let pixelWidth: Int
        let pixelHeight: Int
        /// Whether each region of the expanded player needs dark foreground ink.
        let contrast: MiniPlayerArtworkContrast
        /// Whether the accent is too bright to use on light glass.
        let isAccentVeryLight: Bool

        var isLowResolution: Bool {
            min(pixelWidth, pixelHeight) < 300
        }
    }

    private struct ITunesSearchResponse: Decodable {
        struct Item: Decodable {
            let trackName: String?
            let artistName: String?
            let collectionName: String?
            let collectionId: Int?
            let collectionViewUrl: String?
            let artworkUrl100: String?
            let trackExplicitness: String?
        }
        let results: [Item]
    }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 10
        cfg.waitsForConnectivity = false
        cfg.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 48 * 1024 * 1024)
        return URLSession(configuration: cfg)
    }()

    private static let browserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var enrichmentCache: [String: TrackEnrichment] = [:]
    nonisolated(unsafe) private static var collectionAnimatedCache: [Int: URL?] = [:]
    private final class CachedArtwork {
        let value: ResolvedArtwork
        init(_ value: ResolvedArtwork) { self.value = value }
    }

    nonisolated(unsafe) private static let resolvedCache: NSCache<NSString, CachedArtwork> = {
        let cache = NSCache<NSString, CachedArtwork>()
        cache.countLimit = 32
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    nonisolated(unsafe) private static let queueThumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 48
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    // MARK: - Artwork URL Quality Upgrading (Kaset / YouTube Music / Spotify / iTunes)

    /// Rewrites low-resolution thumbnail URLs (notably Kaset / YouTube Music's 60×60 or 120×120
    /// `lh3.googleusercontent.com` thumbnails, YouTube `ytimg.com` low-res frames, Spotify 64/300px
    /// covers, and 100px iTunes icons) into crisp high-resolution square URLs.
    static func upgradeArtworkURL(_ url: URL, targetDimension: Int = 1000) -> URL {
        let raw = url.absoluteString
        let host = (url.host ?? "").lowercased()

        // 1. YouTube Music / Google Photos (`lh3.googleusercontent.com`, `yt3.ggpht.com`, etc.)
        if host.contains("googleusercontent.com") || host.contains("ggpht.com") {
            // Replace `=w60-h60-l90-rj`, `=w120-h120-p-l90-rj`, `=w226-h226-l90-rj`, etc.
            if let range = raw.range(of: #"=w\d+-h\d+[^&\s]*"#, options: .regularExpression) {
                let suffix = raw[range]
                let hasCrop = suffix.contains("-p-") || suffix.contains("-c")
                let replacement = hasCrop
                    ? "=w\(targetDimension)-h\(targetDimension)-p-l90-rj"
                    : "=w\(targetDimension)-h\(targetDimension)-l90-rj"
                var upgraded = raw
                upgraded.replaceSubrange(range, with: replacement)
                if let out = URL(string: upgraded) { return out }
            }
            // Replace `=s60`, `=s120-c`, `=s240-c-k-c0x00ffffff-no-rj`, etc.
            if let range = raw.range(of: #"=s\d+[^&\s]*"#, options: .regularExpression) {
                var upgraded = raw
                upgraded.replaceSubrange(range, with: "=s\(targetDimension)")
                if let out = URL(string: upgraded) { return out }
            }
            // Bare googleusercontent asset without explicit sizing suffix.
            if !raw.contains("=") && !raw.contains("?"),
               let out = URL(string: "\(raw)=w\(targetDimension)-h\(targetDimension)-l90-rj") {
                return out
            }
        }

        // 2. YouTube video thumbnails (`i.ytimg.com/vi/<id>/default.jpg` etc.)
        if host.contains("ytimg.com") {
            for low in ["/default.jpg", "/mqdefault.jpg", "/hqdefault.jpg"] {
                if raw.contains(low),
                   let out = URL(string: raw.replacingOccurrences(of: low, with: "/maxresdefault.jpg")) {
                    return out
                }
            }
        }

        // 3. Spotify CDN (`i.scdn.co/image/ab67616d00004851...` 64px / `00001e02` 300px → `0000b273` 640px)
        if host.contains("scdn.co") {
            let upgraded = raw
                .replacingOccurrences(of: "ab67616d00004851", with: "ab67616d0000b273")
                .replacingOccurrences(of: "ab67616d00001e02", with: "ab67616d0000b273")
            if upgraded != raw, let out = URL(string: upgraded) {
                return out
            }
        }

        // 4. Apple / iTunes CDN (`100x100bb` → `<dim>x<dim>bb`)
        if host.contains("mzstatic.com") {
            if let range = raw.range(of: #"/\d+x\d+bb"#, options: .regularExpression) {
                var upgraded = raw
                upgraded.replaceSubrange(range, with: "/\(targetDimension)x\(targetDimension)bb")
                if let out = URL(string: upgraded) { return out }
            }
        }

        return url
    }

    // MARK: - iTunes Metadata + Apple Music Animated Album Cover Fetching

    /// Fetches explicitness, high-res 1000×1000 fallback artwork, and Apple Music's official square
    /// animated album cover video (when enabled and the album has motion artwork on `music.apple.com`).
    static func fetchEnrichment(
        title: String,
        artist: String,
        album: String = "",
        includeMotionArtwork: Bool = true
    ) async -> TrackEnrichment {
        let cleanTitle = cleanMediaText(title)
        let cleanArtist = cleanMediaText(artist)
        let cleanAlbum = cleanMediaText(album)
        guard !cleanTitle.isEmpty else {
            return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil, animatedArtworkURL: nil, didCheckMotionArtwork: includeMotionArtwork)
        }
        let key = "\(cleanTitle.lowercased())|\(cleanArtist.lowercased())|\(cleanAlbum.lowercased())"
        if let hit = cachedEnrichment(for: key), (!includeMotionArtwork || hit.didCheckMotionArtwork) {
            return hit
        }

        let query = cleanArtist.isEmpty ? cleanTitle : "\(cleanTitle) \(cleanArtist)"
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: query),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "10"),
        ]
        guard let url = components?.url else {
            return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil, animatedArtworkURL: nil, didCheckMotionArtwork: includeMotionArtwork)
        }

        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil, animatedArtworkURL: nil, didCheckMotionArtwork: includeMotionArtwork)
            }
            let decoded = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
            let normTitle = normalizeMatch(cleanTitle)
            let normArtist = normalizeMatch(cleanArtist)
            let normAlbum = normalizeMatch(cleanAlbum)
            let titleHasQualifier = hasVariantQualifier(normTitle)

            let scored: [(score: Int, item: ITunesSearchResponse.Item)] = decoded.results.map { item in
                let t = normalizeMatch(cleanMediaText(item.trackName ?? ""))
                let a = normalizeMatch(cleanMediaText(item.artistName ?? ""))
                let c = normalizeMatch(cleanMediaText(item.collectionName ?? ""))
                var score = 0
                if t == normTitle {
                    score += 55
                } else if !normTitle.isEmpty && (t.contains(normTitle) || normTitle.contains(t)) {
                    score += 28
                }
                if !normArtist.isEmpty {
                    if a == normArtist {
                        score += 35
                    } else if a.contains(normArtist) || normArtist.contains(a) {
                        score += 22
                    }
                }
                if !normAlbum.isEmpty {
                    if c == normAlbum {
                        score += 45
                    } else if c.contains(normAlbum) || normAlbum.contains(c) {
                        score += 28
                    }
                }
                if !titleHasQualifier && hasVariantQualifier(t) {
                    score -= 42
                }
                if !c.contains("single") && !c.isEmpty {
                    // Albums are far more likely than standalone singles to carry motion artwork.
                    score += 6
                }
                return (score, item)
            }.sorted { $0.score > $1.score }

            let matches = scored.filter { entry in
                let name = normalizeMatch(cleanMediaText(entry.item.trackName ?? ""))
                let performer = normalizeMatch(cleanMediaText(entry.item.artistName ?? ""))
                return entry.score >= 50 && !name.isEmpty && name == normTitle && (normArtist.isEmpty || (!performer.isEmpty && (performer.contains(normArtist) || normArtist.contains(performer))))
            }
            let best = matches.first?.item
            let explicit = (best?.trackExplicitness?.lowercased() == "explicit")
            let artURL: URL? = best?.artworkUrl100.flatMap { raw in
                let hiRes = raw
                    .replacingOccurrences(of: "100x100bb", with: "1000x1000bb")
                    .replacingOccurrences(of: "100x100", with: "1000x1000")
                return URL(string: hiRes) ?? URL(string: raw)
            }

            // Try up to 2 top distinct matching album pages for Apple Music square motion artwork.
            var animatedURL: URL?
            if includeMotionArtwork {
                var seenCollectionIDs: Set<Int> = []
                for entry in matches {
                    guard let cid = entry.item.collectionId,
                          let viewURL = entry.item.collectionViewUrl,
                          seenCollectionIDs.insert(cid).inserted else {
                        continue
                    }
                    if let resolvedMotion = await fetchAnimatedArtworkURL(collectionID: cid, collectionViewURL: viewURL) {
                        animatedURL = resolvedMotion
                        break
                    }
                    if seenCollectionIDs.count >= 2 { break }
                }
            }

            let result = TrackEnrichment(
                isExplicit: explicit,
                fallbackArtworkURL: artURL,
                animatedArtworkURL: animatedURL,
                didCheckMotionArtwork: includeMotionArtwork
            )
            storeEnrichment(result, for: key)
            return result
        } catch {
            return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil, animatedArtworkURL: nil, didCheckMotionArtwork: false)
        }
    }

    private static func fetchAnimatedArtworkURL(collectionID: Int, collectionViewURL: String) async -> URL? {
        if let cached = cachedCollectionAnimated(for: collectionID) {
            return cached
        }
        // Strip `?i=...` so we fetch the canonical album page directly.
        let cleanPageString = collectionViewURL.components(separatedBy: "?").first ?? collectionViewURL
        guard let pageURL = URL(string: cleanPageString) else {
            storeCollectionAnimated(nil, for: collectionID)
            return nil
        }

        var request = URLRequest(url: pageURL)
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let html = String(data: data, encoding: .utf8) else {
                storeCollectionAnimated(nil, for: collectionID)
                return nil
            }

            guard let masterM3U8 = extractSquareMotionM3U8(from: html) else {
                storeCollectionAnimated(nil, for: collectionID)
                return nil
            }

            // Resolve a crisp hardware-friendly 768×768 or 960×960 direct MP4 loop (seamless in
            // AVPlayerLooper with minimal bandwidth/GPU decode), falling back to the master `.m3u8`.
            let finalURL = await resolveOptimalLoopURL(fromMasterM3U8: masterM3U8) ?? masterM3U8
            storeCollectionAnimated(finalURL, for: collectionID)
            return finalURL
        } catch {
            return nil
        }
    }

    private static func extractSquareMotionM3U8(from html: String) -> URL? {
        let patterns = [
            #"<amp-ambient-video[^>]+src="(https://mvod\.itunes\.apple\.com/[^"]+\.m3u8)""#,
            #""motionDetailSquare"[\s\S]{0,600}?"video"\s*:\s*"(https://mvod\.itunes\.apple\.com/[^"]+\.m3u8)""#,
            #""motionSquareVideo1x1"[\s\S]{0,600}?"video"\s*:\s*"(https://mvod\.itunes\.apple\.com/[^"]+\.m3u8)""#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: html) {
                let raw = String(html[range]).replacingOccurrences(of: "\\/", with: "/")
                if let url = URL(string: raw) {
                    return url
                }
            }
        }
        return nil
    }

    /// Parses an Apple Music HLS master playlist to select a sharp ~768–1080px SDR square variant
    /// and resolves its underlying fMP4 loop file (which loops frame-accurately in `AVPlayerLooper`).
    private static func resolveOptimalLoopURL(fromMasterM3U8 masterURL: URL) async -> URL? {
        do {
            let (data, response) = try await session.data(from: masterURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }

            let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            struct Variant {
                let url: URL
                let dimension: Int
                let isHEVC: Bool
                let bandwidth: Int
            }
            var variants: [Variant] = []

            for i in 0..<lines.count {
                let line = lines[i]
                guard line.hasPrefix("#EXT-X-STREAM-INF:"), i + 1 < lines.count else { continue }
                let uriLine = lines[i + 1]
                guard !uriLine.isEmpty, !uriLine.hasPrefix("#"),
                      let resolved = URL(string: uriLine, relativeTo: masterURL)?.absoluteURL else {
                    continue
                }
                // Skip trick-play / HDR variants for crisp SDR UI compositing.
                if uriLine.contains("trickPlay") || line.contains("VIDEO-RANGE=PQ") || line.contains("VIDEO-RANGE=HLG") {
                    continue
                }
                let dim = extractFirstInt(in: line, pattern: #"RESOLUTION=(\d+)x\d+"#)
                    ?? extractFirstInt(in: uriLine, pattern: #"_(\d+)x\d+_"#)
                    ?? 0
                let bw = extractFirstInt(in: line, pattern: #"AVERAGE-BANDWIDTH=(\d+)"#)
                    ?? extractFirstInt(in: line, pattern: #"BANDWIDTH=(\d+)"#)
                    ?? 0
                let isHEVC = line.contains("hvc1")
                variants.append(Variant(url: resolved, dimension: dim, isHEVC: isHEVC, bandwidth: bw))
            }

            guard !variants.isEmpty else { return nil }

            // Target 768–1080px square (Retina-sharp at 300–405pt without decoding 4K video);
            // prefer HEVC (smaller download & native Apple Silicon VideoToolbox decode) at moderate bitrate.
            let targetDim = 960
            let chosen = variants.min { lhs, rhs in
                let lDist = abs(lhs.dimension - targetDim) + (lhs.dimension < 600 ? 400 : 0) + (lhs.dimension > 1200 ? 800 : 0)
                let rDist = abs(rhs.dimension - targetDim) + (rhs.dimension < 600 ? 400 : 0) + (rhs.dimension > 1200 ? 800 : 0)
                if lDist != rDist { return lDist < rDist }
                if lhs.isHEVC != rhs.isHEVC { return lhs.isHEVC }
                return lhs.bandwidth < rhs.bandwidth
            }
            guard let chosen else { return nil }

            // Read the chosen variant playlist to get the single fMP4 URL (`#EXT-X-MAP:URI="..."`).
            let (vData, vResp) = try await session.data(from: chosen.url)
            guard (vResp as? HTTPURLResponse)?.statusCode == 200,
                  let vText = String(data: vData, encoding: .utf8) else {
                return chosen.url
            }

            if let regex = try? NSRegularExpression(pattern: #"#EXT-X-MAP:URI="([^"]+\.mp4)""#),
               let match = regex.firstMatch(in: vText, range: NSRange(vText.startIndex..., in: vText)),
               match.numberOfRanges >= 2,
               let r = Range(match.range(at: 1), in: vText),
               let mp4URL = URL(string: String(vText[r]), relativeTo: chosen.url)?.absoluteURL {
                return mp4URL
            }
            return chosen.url
        } catch {
            return nil
        }
    }

    private static func extractFirstInt(in string: String, pattern: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: string) else {
            return nil
        }
        return Int(string[range])
    }

    private static func hasVariantQualifier(_ normalized: String) -> Bool {
        let tokens = ["remix", "live", "instrumental", "karaoke", "sped up", "slowed", "acoustic", "8d", "cover"]
        return tokens.contains { normalized.contains($0) }
    }

    // MARK: - Image Loading & Resolution

    private static func imageData(from url: URL) async -> Data? {
        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    static func loadQueueThumbnail(from url: URL) async -> NSImage? {
        let key = url.absoluteString
        if let hit = cachedQueueThumbnail(key: key) { return hit }
        guard let data = await imageData(from: url), !Task.isCancelled else { return nil }
        return decodeQueueThumbnail(data, key: key)
    }

    static func cachedQueueThumbnail(key: String) -> NSImage? {
        queueThumbnailCache.object(forKey: key as NSString)
    }

    // Keep native Music artwork and remote thumbnails on the same small decoded-image budget.
    static func decodeQueueThumbnail(_ data: Data, key: String) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                // A 36 pt row at the maximum 135% scale fits even at 3×.
                kCGImageSourceThumbnailMaxPixelSize: 160,
              ] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: thumbnail, size: .zero)
        queueThumbnailCache.setObject(image, forKey: key as NSString, cost: thumbnail.bytesPerRow * thumbnail.height)
        return image
    }

    private static let decodeQueue = DispatchQueue(label: "better-lyrics.artwork-decode", qos: .utility)

    static func decodeArtwork(_ data: Data, key: String) async -> ResolvedArtwork? {
        await withCheckedContinuation { continuation in
            decodeQueue.async {
                continuation.resume(returning: resolveArtwork(data: data, cacheKey: key))
            }
        }
    }

    static func resolveArtwork(data: Data, cacheKey: String) -> ResolvedArtwork? {
        if let cached = cachedResolved(for: cacheKey) {
            return cached
        }
        guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        let resolved = buildResolvedArtwork(from: image)
        storeResolved(resolved, for: cacheKey)
        return resolved
    }

    static func resolveArtwork(url: URL) async -> ResolvedArtwork? {
        let cacheKey = url.absoluteString
        if let cached = cachedResolved(for: cacheKey) {
            return cached
        }
        guard let data = await imageData(from: url), !Task.isCancelled else { return nil }
        return resolveArtwork(data: data, cacheKey: cacheKey)
    }

    static func buildResolvedArtwork(from image: NSImage) -> ResolvedArtwork {
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let pxW = cg?.width ?? Int(image.size.width)
        let pxH = cg?.height ?? Int(image.size.height)
        let (primary, secondary) = extractVibrantGradientColors(from: image)
        let blurred = makeMirroredBlurredArtwork(from: image) ?? image
        let contrast = miniPlayerContrast(of: blurred)
        let accentLight = accentNeedsDarkInk(primary)
        return ResolvedArtwork(
            image: image,
            blurredImage: blurred,
            primaryColor: primary,
            secondaryColor: secondary,
            pixelWidth: pxW,
            pixelHeight: pxH,
            contrast: contrast,
            isAccentVeryLight: accentLight
        )
    }

    private static func linearComponent(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    private static let linearRGB = (0...255).map { linearComponent(Double($0) / 255) }

    private static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /// Checks the actual artwork bands behind the timeline and transport controls.
    static func miniPlayerContrast(of backdropImage: NSImage) -> MiniPlayerArtworkContrast {
        guard let cgImage = backdropImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return .init() }
        let width = 32
        let height = 44
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .init() }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        defer { withExtendedLifetime(ctx) {} }
        guard let pixels = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return .init() }

        // In CGBitmapContext memory, scanline 0 is the top of the image and scanline `height - 1`
        // is the bottom; rows 31..<43 cover the bottom ~28% behind the progress bar & controls.
        func needsDarkInk(_ rows: Range<Int>, _ columns: Range<Int> = 2..<30) -> Bool {
            var bright = 0
            var total = 0.0
            for row in rows {
                for col in columns {
                    let i = (row * width + col) * 4
                    let level = luminance(linearRGB[Int(pixels[i])], linearRGB[Int(pixels[i + 1])], linearRGB[Int(pixels[i + 2])])
                    total += level
                    if level >= 0.38 { bright += 1 }
                }
            }
            let count = Double(rows.count * columns.count)
            return Double(bright) / count >= 0.45 || total / count >= 0.38
        }
        return MiniPlayerArtworkContrast(
            header: needsDarkInk(29..<34, 2..<23),
            waveform: needsDarkInk(30..<34, 26..<30),
            timeline: needsDarkInk(35..<38),
            transport: needsDarkInk(38..<43)
        )
    }

    private static func accentNeedsDarkInk(_ color: Color) -> Bool {
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return false }
        return luminance(linearComponent(ns.redComponent), linearComponent(ns.greenComponent), linearComponent(ns.blueComponent)) > 0.55
    }

    /// Creates a single seamless Expanded-aspect (`290:396`) blurred backdrop whose upper square is
    /// the upright cover and whose lower extension is its exact vertical mirror reflection across
    /// the bottom edge, blurred once with `CIGaussianBlur` for zero seams (both at rest and mid-morph)
    /// and 0% live blur CPU.
    static func makeMirroredBlurredArtwork(from image: NSImage, width: Int = 200, totalHeight: Int = 274, blurSigma: Double = 14.0) -> NSImage? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let w = CGFloat(width)
        let h = CGFloat(totalHeight)
        let mirrorH = max(1, h - w)
        let targetRect = CGRect(x: 0, y: 0, width: w, height: h)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        let srcW = CGFloat(cgImage.width)
        let srcH = CGFloat(cgImage.height)
        let scale = max(w / max(1, srcW), w / max(1, srcH))
        let drawW = srcW * scale
        let drawH = srcH * scale
        let drawX = (w - drawW) * 0.5
        let drawYOffset = (w - drawH) * 0.5

        // 1. Upper square (`deviceY = mirrorH ... h`): upright cover matching the Hero artwork 1:1.
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: mirrorH, width: w, height: w))
        ctx.draw(cgImage, in: CGRect(x: drawX, y: mirrorH + drawYOffset, width: drawW, height: drawH))
        ctx.restoreGState()

        // 2. Lower extension (`deviceY = 0 ... mirrorH`): vertically mirrored reflection touching the
        //    bottom pixel row of the upright cover at `deviceY = mirrorH` with C0 symmetry.
        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: w, height: mirrorH))
        ctx.translateBy(x: 0, y: mirrorH)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cgImage, in: CGRect(x: drawX, y: drawYOffset, width: drawW, height: drawH))
        ctx.restoreGState()

        guard let compositeCG = ctx.makeImage() else { return nil }

        let ci = CIImage(cgImage: compositeCG)
        let clampedBlurred = ci
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurSigma)
            .cropped(to: targetRect)

        guard let outCG = ciContext.createCGImage(clampedBlurred, from: targetRect) else {
            return nil
        }
        return NSImage(cgImage: outCG, size: NSSize(width: width, height: totalHeight))
    }

    /// Extracts two tones from the album cover for the Compact/Mini
    /// gradient waveform and Compact progress bar.
    static func extractVibrantGradientColors(from image: NSImage) -> (Color, Color) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return (LyricsPlaybackModel.defaultAccentColor, LyricsPlaybackModel.defaultSecondaryAccentColor)
        }
        let width = 24
        let height = 24
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (LyricsPlaybackModel.defaultAccentColor, LyricsPlaybackModel.defaultSecondaryAccentColor)
        }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        defer { withExtendedLifetime(context) {} }
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return (LyricsPlaybackModel.defaultAccentColor, LyricsPlaybackModel.defaultSecondaryAccentColor) }

        // KasetPlus ColorExtractor: weight midtones by saturation. Retain a
        // full-range average for monochrome and very bright covers.
        var middle = SIMD3<Double>.zero, all = SIMD3<Double>.zero
        var weight = 0.0, count = 0.0
        for idx in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = Double(pixels[idx + 3])
            guard alpha > 128 else { continue }
            let rgb = SIMD3(Double(pixels[idx]), Double(pixels[idx + 1]), Double(pixels[idx + 2])) / alpha
            all += rgb
            count += 1
            let peak = rgb.max()
            guard peak > 0.1, peak < 0.95 else { continue }
            let w = 0.3 + 0.7 * (peak - rgb.min()) / peak
            middle += rgb * w
            weight += w
        }
        guard count > 0 else {
            return (LyricsPlaybackModel.defaultAccentColor, LyricsPlaybackModel.defaultSecondaryAccentColor)
        }
        let rgb = weight > 0 ? middle / weight : all / count
        let ns = NSColor(srgbRed: rgb.x, green: rgb.y, blue: rgb.z, alpha: 1)
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
        ns.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
        // Keep the waveform visible. The backdrop applies its own darkness
        // slider, so preserve the two-to-one tonal ratio at full brightness.
        let sat = min(1, saturation * 1.2)
        let value = min(1, 0.62 + brightness * 0.38)
        return (
            Color(hue: hue, saturation: sat, brightness: value),
            Color(hue: hue, saturation: sat, brightness: value * 0.5)
        )
    }

    private static func normalizeMatch(_ s: String) -> String {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func cachedEnrichment(for key: String) -> TrackEnrichment? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return enrichmentCache[key]
    }

    private static func storeEnrichment(_ value: TrackEnrichment, for key: String) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if enrichmentCache.count > 120 { enrichmentCache.removeAll(keepingCapacity: true) }
        enrichmentCache[key] = value
    }

    private static func cachedCollectionAnimated(for id: Int) -> URL?? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        guard let hit = collectionAnimatedCache[id] else { return nil }
        return .some(hit)
    }

    private static func storeCollectionAnimated(_ value: URL?, for id: Int) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if collectionAnimatedCache.count > 120 { collectionAnimatedCache.removeAll(keepingCapacity: true) }
        collectionAnimatedCache[id] = value
    }

    private static func cachedResolved(for key: String) -> ResolvedArtwork? {
        resolvedCache.object(forKey: key as NSString)?.value
    }

    private static func storeResolved(_ value: ResolvedArtwork, for key: String) {
        let artworkBytes = value.pixelWidth * value.pixelHeight * 4
        let backdropBytes = value.blurredImage === value.image
            ? 0 : Int(value.blurredImage.size.width * value.blurredImage.size.height) * 4
        resolvedCache.setObject(CachedArtwork(value), forKey: key as NSString, cost: artworkBytes + backdropBytes)
    }
}
