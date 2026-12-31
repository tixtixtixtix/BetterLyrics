import AppKit
import CoreImage
import Foundation
import SwiftUI

/// Lightweight off-main-actor fetcher & cache for high-res track artwork, Apple Music animated
/// square album covers (`.mp4` / `.m3u8`), edge-clamped pre-blurred artwork backdrops, 2-stop
/// vibrant gradient palettes, and explicit-content badges.
enum TrackMediaExtras {
    struct TrackEnrichment: Sendable {
        let isExplicit: Bool
        let fallbackArtworkURL: URL?
        let animatedArtworkURL: URL?
    }

    struct ResolvedArtwork: @unchecked Sendable {
        let image: NSImage
        let blurredImage: NSImage
        let primaryColor: Color
        let secondaryColor: Color
        let pixelWidth: Int
        let pixelHeight: Int
        /// `true` only when the average sRGB behind the Expanded progress bar exceeds (230, 230, 230) on all 3 channels.
        let isLightBottomBackdrop: Bool
        /// `true` only when the extracted primary accent exceeds (230, 230, 230) on all 3 sRGB channels.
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
    nonisolated(unsafe) private static let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 48
        return cache
    }()
    nonisolated(unsafe) private static var resolvedCache: [String: ResolvedArtwork] = [:]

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
    /// animated album cover video (when the album has motion artwork on `music.apple.com`).
    static func fetchEnrichment(title: String, artist: String, album: String = "") async -> TrackEnrichment {
        let cleanTitle = cleanMediaText(title)
        let cleanArtist = cleanMediaText(artist)
        let cleanAlbum = cleanMediaText(album)
        guard !cleanTitle.isEmpty else {
            return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil, animatedArtworkURL: nil)
        }
        let key = "\(cleanTitle.lowercased())|\(cleanArtist.lowercased())|\(cleanAlbum.lowercased())"
        if let hit = cachedEnrichment(for: key) {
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
            return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil, animatedArtworkURL: nil)
        }

        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil, animatedArtworkURL: nil)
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

            let best = scored.first?.item
            let explicit = (best?.trackExplicitness?.lowercased() == "explicit")
            let artURL: URL? = best?.artworkUrl100.flatMap { raw in
                let hiRes = raw
                    .replacingOccurrences(of: "100x100bb", with: "1000x1000bb")
                    .replacingOccurrences(of: "100x100", with: "1000x1000")
                return URL(string: hiRes) ?? URL(string: raw)
            }

            // Try up to 2 top distinct matching album pages for Apple Music square motion artwork.
            var animatedURL: URL?
            var seenCollectionIDs: Set<Int> = []
            for entry in scored where entry.score >= 30 {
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

            let result = TrackEnrichment(
                isExplicit: explicit,
                fallbackArtworkURL: artURL,
                animatedArtworkURL: animatedURL
            )
            storeEnrichment(result, for: key)
            return result
        } catch {
            return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil, animatedArtworkURL: nil)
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

    static func loadImage(from url: URL) async -> NSImage? {
        let key = url.absoluteString as NSString
        if let cached = cachedImage(for: key) {
            return cached
        }
        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else {
                return nil
            }
            storeImage(image, for: key)
            return image
        } catch {
            return nil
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
        guard let image = await loadImage(from: url) else { return nil }
        let resolved = buildResolvedArtwork(from: image)
        storeResolved(resolved, for: cacheKey)
        return resolved
    }

    static func buildResolvedArtwork(from image: NSImage) -> ResolvedArtwork {
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let pxW = cg?.width ?? Int(image.size.width)
        let pxH = cg?.height ?? Int(image.size.height)
        let (primary, secondary) = extractVibrantGradientColors(from: image)
        let blurred = makeMirroredBlurredArtwork(from: image) ?? image
        let lightBottom = isBottomControlsBandAboveRGB230(in: blurred)
        let accentLight = isColorAboveRGB230(primary)
        return ResolvedArtwork(
            image: image,
            blurredImage: blurred,
            primaryColor: primary,
            secondaryColor: secondary,
            pixelWidth: pxW,
            pixelHeight: pxH,
            isLightBottomBackdrop: lightBottom,
            isAccentVeryLight: accentLight
        )
    }

    /// Samples the bottom ~28% band of the seamless upright+mirrored blurred backdrop (the exact
    /// mirrored reflection sitting behind the Expanded progress bar and transport controls) in sRGB
    /// 0...255 and returns `true` strictly when R > 230 AND G > 230 AND B > 230.
    private static func isBottomControlsBandAboveRGB230(in backdropImage: NSImage) -> Bool {
        guard let cgImage = backdropImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return false
        }
        let width = 32
        let height = 44
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // In CGBitmapContext memory, scanline 0 is the top of the image and scanline `height - 1`
        // is the bottom; rows 31..<43 cover the bottom ~28% behind the progress bar & controls.
        var rSum = 0.0, gSum = 0.0, bSum = 0.0, count = 0.0
        for row in 31..<43 {
            for col in 2..<(width - 2) {
                let idx = (row * width + col) * 4
                let a = Double(pixels[idx + 3])
                guard a > 128 else { continue }
                let invA = 255.0 / a
                rSum += min(255.0, Double(pixels[idx]) * invA)
                gSum += min(255.0, Double(pixels[idx + 1]) * invA)
                bSum += min(255.0, Double(pixels[idx + 2]) * invA)
                count += 1
            }
        }
        guard count > 0 else { return false }
        let avgR = rSum / count
        let avgG = gSum / count
        let avgB = bSum / count
        return avgR > 230.0 && avgG > 230.0 && avgB > 230.0
    }

    private static func isColorAboveRGB230(_ color: Color) -> Bool {
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return false }
        return (ns.redComponent * 255.0) > 230.0
            && (ns.greenComponent * 255.0) > 230.0
            && (ns.blueComponent * 255.0) > 230.0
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
            space: CGColorSpaceCreateDeviceRGB(),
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

    /// Extracts two complementary vibrant colors from the album cover for the Compact/Mini
    /// gradient waveform and Compact progress bar.
    static func extractVibrantGradientColors(from image: NSImage) -> (Color, Color) {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return (LyricsPlaybackModel.defaultAccentColor, LyricsPlaybackModel.defaultSecondaryAccentColor)
        }
        let width = 24
        let height = 24
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (LyricsPlaybackModel.defaultAccentColor, LyricsPlaybackModel.defaultSecondaryAccentColor)
        }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        struct Bucket {
            var index: Int
            var weight: Double = 0
            var rSum: Double = 0
            var gSum: Double = 0
            var bSum: Double = 0
        }
        var buckets = (0..<18).map { Bucket(index: $0) }
        var fallbackR = 0.0, fallbackG = 0.0, fallbackB = 0.0, fallbackCount = 0.0

        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let a = Double(pixels[idx + 3]) / 255.0
            guard a > 0.5 else { continue }
            let r = Double(pixels[idx]) / 255.0
            let g = Double(pixels[idx + 1]) / 255.0
            let b = Double(pixels[idx + 2]) / 255.0

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            let brightness = maxC
            let saturation = maxC > 0.001 ? delta / maxC : 0

            fallbackR += r
            fallbackG += g
            fallbackB += b
            fallbackCount += 1

            guard saturation > 0.16, brightness > 0.16 else { continue }

            var hue: Double = 0
            if delta > 0.0001 {
                if maxC == r {
                    hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
                } else if maxC == g {
                    hue = ((b - r) / delta) + 2
                } else {
                    hue = ((r - g) / delta) + 4
                }
                hue /= 6.0
                if hue < 0 { hue += 1 }
            }

            let bin = min(17, max(0, Int(hue * 18.0)))
            let w = (saturation * saturation) * (0.35 + brightness * 0.65)
            buckets[bin].weight += w
            buckets[bin].rSum += r * w
            buckets[bin].gSum += g * w
            buckets[bin].bSum += b * w
        }

        let sorted = buckets.sorted { $0.weight > $1.weight }
        if let first = sorted.first, first.weight > 0.20 {
            let pR = first.rSum / first.weight
            let pG = first.gSum / first.weight
            let pB = first.bSum / first.weight
            let primary = liftForDarkSurface(r: pR, g: pG, b: pB)

            if let second = sorted.dropFirst().first(where: { b in
                let dist = min(abs(b.index - first.index), 18 - abs(b.index - first.index))
                return dist >= 2 && b.weight > first.weight * 0.14
            }) {
                let sR = second.rSum / second.weight
                let sG = second.gSum / second.weight
                let sB = second.bSum / second.weight
                let secondary = liftForDarkSurface(r: sR, g: sG, b: sB)
                return (primary, secondary)
            }
            return (primary, shiftedCompanionColor(r: pR, g: pG, b: pB))
        }

        if fallbackCount > 0 {
            let r = fallbackR / fallbackCount
            let g = fallbackG / fallbackCount
            let b = fallbackB / fallbackCount
            return (liftForDarkSurface(r: r, g: g, b: b), shiftedCompanionColor(r: r, g: g, b: b))
        }
        return (LyricsPlaybackModel.defaultAccentColor, LyricsPlaybackModel.defaultSecondaryAccentColor)
    }

    private static func liftForDarkSurface(r: Double, g: Double, b: Double) -> Color {
        let ns = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
        ns.getHue(&h, saturation: &s, brightness: &br, alpha: &a)
        let boostedS = s < 0.10 ? s : min(0.84, max(0.38, s * 1.12))
        let boostedB = min(0.98, max(0.72, br * 1.16))
        return Color(hue: Double(h), saturation: Double(boostedS), brightness: Double(boostedB))
    }

    private static func shiftedCompanionColor(r: Double, g: Double, b: Double) -> Color {
        let ns = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
        ns.getHue(&h, saturation: &s, brightness: &br, alpha: &a)
        let shiftedH = (h + 0.09).truncatingRemainder(dividingBy: 1.0)
        let boostedS = s < 0.10 ? s : min(0.82, max(0.36, s * 1.05))
        let boostedB = min(0.98, max(0.76, br * 1.22))
        return Color(hue: Double(shiftedH), saturation: Double(boostedS), brightness: Double(boostedB))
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

    private static func cachedImage(for key: NSString) -> NSImage? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return imageCache.object(forKey: key)
    }

    private static func storeImage(_ image: NSImage, for key: NSString) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        imageCache.setObject(image, forKey: key)
    }

    private static func cachedResolved(for key: String) -> ResolvedArtwork? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return resolvedCache[key]
    }

    private static func storeResolved(_ value: ResolvedArtwork, for key: String) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if resolvedCache.count > 32 { resolvedCache.removeAll(keepingCapacity: true) }
        resolvedCache[key] = value
    }
}
