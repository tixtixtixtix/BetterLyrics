import AppKit
import CoreImage
import Foundation
import SwiftUI

/// Lightweight off-main-actor fetcher & cache for track artwork, edge-clamped pre-blurred artwork
/// backdrops, 2-stop vibrant gradient palettes, and explicit-content badges.
enum TrackMediaExtras {
    struct TrackEnrichment: Sendable {
        let isExplicit: Bool
        let fallbackArtworkURL: URL?
    }

    struct ResolvedArtwork: @unchecked Sendable {
        let image: NSImage
        let blurredImage: NSImage
        let primaryColor: Color
        let secondaryColor: Color
    }

    private struct ITunesSearchResponse: Decodable {
        struct Item: Decodable {
            let trackName: String?
            let artistName: String?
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

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var enrichmentCache: [String: TrackEnrichment] = [:]
    nonisolated(unsafe) private static let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 48
        return cache
    }()
    nonisolated(unsafe) private static var resolvedCache: [String: ResolvedArtwork] = [:]

    /// Fetches explicitness and a high-res fallback artwork URL from Apple's public iTunes Search API.
    static func fetchEnrichment(title: String, artist: String) async -> TrackEnrichment {
        let cleanTitle = cleanMediaText(title)
        let cleanArtist = cleanMediaText(artist)
        guard !cleanTitle.isEmpty else {
            return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil)
        }
        let key = "\(cleanTitle.lowercased())|\(cleanArtist.lowercased())"
        if let hit = cachedEnrichment(for: key) {
            return hit
        }

        let query = cleanArtist.isEmpty ? cleanTitle : "\(cleanTitle) \(cleanArtist)"
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: query),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "6"),
        ]
        guard let url = components?.url else {
            return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil)
        }

        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil)
            }
            let decoded = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
            let normTitle = normalizeMatch(cleanTitle)
            let normArtist = normalizeMatch(cleanArtist)

            let best = decoded.results.first { item in
                let t = normalizeMatch(cleanMediaText(item.trackName ?? ""))
                let a = normalizeMatch(cleanMediaText(item.artistName ?? ""))
                let titleMatches = t == normTitle || t.contains(normTitle) || normTitle.contains(t)
                let artistMatches = normArtist.isEmpty || a == normArtist || a.contains(normArtist) || normArtist.contains(a)
                return titleMatches && artistMatches
            } ?? decoded.results.first

            let explicit = (best?.trackExplicitness?.lowercased() == "explicit")
            let artURL: URL? = best?.artworkUrl100.flatMap { raw in
                let hiRes = raw
                    .replacingOccurrences(of: "100x100bb", with: "600x600bb")
                    .replacingOccurrences(of: "100x100", with: "600x600")
                return URL(string: hiRes) ?? URL(string: raw)
            }
            let result = TrackEnrichment(isExplicit: explicit, fallbackArtworkURL: artURL)
            storeEnrichment(result, for: key)
            return result
        } catch {
            return TrackEnrichment(isExplicit: false, fallbackArtworkURL: nil)
        }
    }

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
        let (primary, secondary) = extractVibrantGradientColors(from: image)
        let blurred = makeEdgeClampedBlurredArtwork(from: image) ?? image
        return ResolvedArtwork(
            image: image,
            blurredImage: blurred,
            primaryColor: primary,
            secondaryColor: secondary
        )
    }

    /// Creates a lush, recognizable, 100%-opaque edge-clamped blurred version of the album cover
    /// once per track. `clampedToExtent()` guarantees edges NEVER fade to transparent.
    static func makeEdgeClampedBlurredArtwork(from image: NSImage, dimension: Int = 240, blurSigma: Double = 8.5) -> NSImage? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let targetRect = CGRect(x: 0, y: 0, width: dimension, height: dimension)
        guard let ctx = CGContext(
            data: nil,
            width: dimension,
            height: dimension,
            bitsPerComponent: 8,
            bytesPerRow: dimension * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        // Aspect-fill into the square so blurred art has zero empty bars.
        let srcW = CGFloat(cgImage.width)
        let srcH = CGFloat(cgImage.height)
        let scale = max(CGFloat(dimension) / max(1, srcW), CGFloat(dimension) / max(1, srcH))
        let drawW = srcW * scale
        let drawH = srcH * scale
        ctx.draw(cgImage, in: CGRect(
            x: (CGFloat(dimension) - drawW) * 0.5,
            y: (CGFloat(dimension) - drawH) * 0.5,
            width: drawW,
            height: drawH
        ))
        guard let smallCG = ctx.makeImage() else { return nil }

        let ci = CIImage(cgImage: smallCG)
        let clampedBlurred = ci
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurSigma)
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.24,
                kCIInputBrightnessKey: -0.02,
                kCIInputContrastKey: 1.04,
            ])
            .cropped(to: targetRect)

        guard let outCG = ciContext.createCGImage(clampedBlurred, from: targetRect) else {
            return nil
        }
        return NSImage(cgImage: outCG, size: NSSize(width: dimension, height: dimension))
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

            // Pick a distinct secondary hue bin at least 2 bins (~40°) away if vibrant enough.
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
