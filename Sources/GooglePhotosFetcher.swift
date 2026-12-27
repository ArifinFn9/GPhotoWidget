import AppKit
import Foundation
import ImageIO
import WebKit

struct AlbumFetchResult: Sendable {
    let albumTitle: String?
    let photos: [FetchedPhoto]
}

struct FetchedPhoto: Sendable, Hashable {
    let baseURL: String
    let width: Int
    let height: Int
    let isVideo: Bool
}

enum FetchError: LocalizedError {
    case invalidURL
    case networkError(String)
    case noPhotosFound

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid link. Please use a Google Photos shared album link (photos.app.goo.gl or photos.google.com/share)."
        case .networkError(let msg):
            return "Connection failed: \(msg)"
        case .noPhotosFound:
            return "No photos found. Make sure link sharing is enabled for this album and your internet connection is stable."
        }
    }
}

final class GooglePhotosFetcher: Sendable {
    static let shared = GooglePhotosFetcher()

    // Precompiled regexes (allocated once for the entire app lifetime)
    private static let tupleRegex = try? NSRegularExpression(
        pattern: #"\[\s*"(https:\\?/\\?/lh3\.googleusercontent\.com\\?/(?:pw|lr)\\?/[^"]+)"\s*,\s*(\d+)\s*,\s*(\d+)"#,
        options: []
    )
    private static let looseRegex = try? NSRegularExpression(
        pattern: #"https:\\?/\\?/lh3\.googleusercontent\.com\\?/(?:pw|lr)\\?/[A-Za-z0-9_\-]+"#,
        options: []
    )
    private static let titleRegexes: [NSRegularExpression] = [
        #"<meta\s+property="og:title"\s+content="([^"]+)""#,
        #"<meta\s+content="([^"]+)"\s+property="og:title""#,
        #"<title>([^<]+)</title>"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.httpMaximumConnectionsPerHost = 2
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9,id;q=0.8"
        ]
        self.session = URLSession(configuration: config)
    }

    func fetchAlbum(urlString: String) async throws -> AlbumFetchResult {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http") else {
            throw FetchError.invalidURL
        }

        // Try up to 2 attempts to survive transient Google redirects / rate-limit hiccups
        var lastError: Error = FetchError.noPhotosFound
        for attempt in 1...2 {
            do {
                let result = try await fetchAlbumOnce(url: url)
                if !result.photos.isEmpty {
                    return result
                }
                lastError = FetchError.noPhotosFound
            } catch {
                lastError = error
                if case FetchError.invalidURL = error { throw error }
            }
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        throw lastError
    }

    private func fetchAlbumOnce(url: URL) async throws -> AlbumFetchResult {
        // Primary fast path: direct HTTP GET + SSR payload parsing (AF_initDataCallback)
        do {
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 && http.statusCode != 429 {
                throw FetchError.networkError("HTTP \(http.statusCode)")
            }
            if let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
                let parsed = Self.parseHTML(html)
                if !parsed.photos.isEmpty {
                    return parsed
                }
            }
        } catch let err as FetchError {
            throw err
        } catch {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain &&
                (nsErr.code == NSURLErrorNotConnectedToInternet || nsErr.code == NSURLErrorCannotFindHost) {
                throw FetchError.networkError(error.localizedDescription)
            }
        }

        // Secondary robust fallback: hidden WKWebView with redirect-aware polling
        let webResult = try await WebViewFallbackFetcher.fetch(url: url)
        if webResult.photos.isEmpty {
            throw FetchError.noPhotosFound
        }
        return webResult
    }

    static func parseHTML(_ html: String) -> AlbumFetchResult {
        autoreleasepool {
            let title = extractTitle(from: html)
            var seen = Set<String>()
            var photos: [FetchedPhoto] = []

            // Pattern 1: Structured AF_initDataCallback entries:
            // ["https://lh3.googleusercontent.com/pw/...", 4032, 3024] (supports /pw/ and /lr/)
            if let regex = tupleRegex {
                let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
                let matches = regex.matches(in: html, options: [], range: nsRange)

                for (idx, match) in matches.enumerated() {
                    guard match.numberOfRanges >= 4,
                          let fullRange = Range(match.range, in: html),
                          let urlRange = Range(match.range(at: 1), in: html),
                          let wRange = Range(match.range(at: 2), in: html),
                          let hRange = Range(match.range(at: 3), in: html) else {
                        continue
                    }
                    let rawURL = unescapeGoogleString(String(html[urlRange]))
                    let cleanURL = PhotoItem.stripSizeSuffix(from: rawURL)
                    let width = Int(html[wRange]) ?? 0
                    let height = Int(html[hRange]) ?? 0

                    guard width >= 100, height >= 100 else { continue }

                    let nextStart: String.Index = {
                        if idx + 1 < matches.count, let nextRange = Range(matches[idx + 1].range, in: html) {
                            return nextRange.lowerBound
                        }
                        return html.endIndex
                    }()
                    let cappedEnd = html.index(fullRange.upperBound, offsetBy: 2500, limitedBy: nextStart) ?? nextStart
                    let itemTail = html[fullRange.upperBound..<cappedEnd]
                    let isVideo = isVideoMetadata(itemTail)

                    if seen.insert(cleanURL).inserted {
                        photos.append(FetchedPhoto(baseURL: cleanURL, width: width, height: height, isVideo: isVideo))
                    } else if isVideo, let existingIdx = photos.firstIndex(where: { $0.baseURL == cleanURL }), !photos[existingIdx].isVideo {
                        let existing = photos[existingIdx]
                        photos[existingIdx] = FetchedPhoto(baseURL: existing.baseURL, width: existing.width, height: existing.height, isVideo: true)
                    }
                }
            }

            // Pattern 2: Fallback scan (also supports escaped slashes https:\/\/...)
            if photos.isEmpty, let regex = looseRegex {
                let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
                let matches = regex.matches(in: html, options: [], range: nsRange)
                for (idx, match) in matches.enumerated() {
                    guard let range = Range(match.range, in: html) else { continue }
                    let cleanURL = unescapeGoogleString(String(html[range]))
                    let nextStart: String.Index = {
                        if idx + 1 < matches.count, let nr = Range(matches[idx + 1].range, in: html) {
                            return nr.lowerBound
                        }
                        return html.endIndex
                    }()
                    let cappedEnd = html.index(range.upperBound, offsetBy: 2500, limitedBy: nextStart) ?? nextStart
                    let isVideo = isVideoMetadata(html[range.upperBound..<cappedEnd])

                    if seen.insert(cleanURL).inserted {
                        photos.append(FetchedPhoto(baseURL: cleanURL, width: 1200, height: 1200, isVideo: isVideo))
                    }
                }
            }

            return AlbumFetchResult(albumTitle: title, photos: photos)
        }
    }

    private static func isVideoMetadata(_ slice: Substring) -> Bool {
        if slice.contains("\"76647426\"") || slice.contains("'76647426'") || slice.contains("76647426:") {
            return true
        }
        if slice.contains("video-downloads.googleusercontent.com") {
            return true
        }
        if slice.contains("\"video/") {
            return true
        }
        return false
    }

    static func cleanAlbumTitle(_ input: String) -> String? {
        var raw = decodeHTMLEntities(input)
        raw = raw.replacingOccurrences(of: " - Google Photos", with: "")
        raw = raw.replacingOccurrences(of: " - Google Foto", with: "")
        if let dotRange = raw.range(of: " · ") {
            raw = String(raw[..<dotRange.lowerBound])
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty && cleaned.lowercased() != "google photos" && cleaned.lowercased() != "google foto" {
            return cleaned
        }
        return nil
    }

    private static func extractTitle(from html: String) -> String? {
        let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
        for regex in titleRegexes {
            if let match = regex.firstMatch(in: html, options: [], range: fullRange),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: html),
               let cleaned = cleanAlbumTitle(String(html[range])) {
                return cleaned
            }
        }
        return nil
    }

    private static func unescapeGoogleString(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u003d", with: "=")
            .replacingOccurrences(of: "\\u0026", with: "&")
    }

    private static func decodeHTMLEntities(_ input: String) -> String {
        input
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&middot;", with: "·")
    }
}

/// Hidden WKWebView fallback using non-persistent storage (zero disk WebKit cache, cleaner RAM teardown).
@MainActor
private final class WebViewFallbackFetcher: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<AlbumFetchResult, Error>?
    private var pollTask: Task<Void, Never>?

    static func fetch(url: URL) async throws -> AlbumFetchResult {
        let loader = WebViewFallbackFetcher()
        return try await loader.run(url: url)
    }

    private func run(url: URL) async throws -> AlbumFetchResult {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 900), configuration: config)
            wv.navigationDelegate = self
            self.webView = wv
            wv.load(URLRequest(url: url))

            self.pollTask = Task { [weak self] in
                await self?.pollUntilLoaded()
            }
        }
    }

    private func pollUntilLoaded() async {
        for attempt in 0..<22 {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, let wv = self.webView else { return }

            let currentHost = wv.url?.host?.lowercased() ?? ""
            if currentHost.isEmpty || currentHost.contains("goo.gl") {
                continue
            }

            let js = """
            (() => {
                const title = document.querySelector('meta[property="og:title"]')?.content || document.title || '';
                const html = document.documentElement.innerHTML || '';
                const domItems = new Map();
                document.querySelectorAll('a, div').forEach(el => {
                    const label = (el.getAttribute('aria-label') || '').toLowerCase();
                    const img = el.querySelector('img[src*="lh3.googleusercontent.com/"]');
                    if (img && (img.src.includes('/pw/') || img.src.includes('/lr/'))) {
                        const base = img.src.split('=')[0];
                        const isVideo = label.includes('video') || /\\b\\d+:\\d{2}\\b/.test(el.innerText || '');
                        domItems.set(base, Boolean(domItems.get(base) || isVideo));
                    }
                });
                document.querySelectorAll('img[src*="lh3.googleusercontent.com/"]').forEach(img => {
                    if (img.src.includes('/pw/') || img.src.includes('/lr/')) {
                        const base = img.src.split('=')[0];
                        if (!domItems.has(base)) domItems.set(base, false);
                    }
                });
                return {
                    title,
                    html,
                    items: Array.from(domItems.entries()).map(([url, isVideo]) => ({ url, isVideo }))
                };
            })()
            """

            guard let raw = try? await wv.evaluateJavaScript(js),
                  let dict = raw as? [String: Any] else {
                continue
            }

            let html = dict["html"] as? String ?? ""
            let domEntries = dict["items"] as? [[String: Any]] ?? []
            let rawTitle = (dict["title"] as? String).flatMap { GooglePhotosFetcher.cleanAlbumTitle($0) }

            let parsedFromHTML = GooglePhotosFetcher.parseHTML(html)

            var domVideoSet = Set<String>()
            var domPhotos: [FetchedPhoto] = []
            for entry in domEntries {
                guard let url = entry["url"] as? String else { continue }
                let isVideo = entry["isVideo"] as? Bool ?? false
                if isVideo { domVideoSet.insert(url) }
                domPhotos.append(FetchedPhoto(baseURL: url, width: 1200, height: 1200, isVideo: isVideo))
            }

            if !parsedFromHTML.photos.isEmpty {
                let merged = parsedFromHTML.photos.map { p in
                    FetchedPhoto(
                        baseURL: p.baseURL,
                        width: p.width,
                        height: p.height,
                        isVideo: p.isVideo || domVideoSet.contains(p.baseURL)
                    )
                }
                let finalTitle = parsedFromHTML.albumTitle ?? rawTitle
                self.finish(with: AlbumFetchResult(albumTitle: finalTitle, photos: merged))
                return
            }

            if !domPhotos.isEmpty && attempt >= 2 {
                self.finish(with: AlbumFetchResult(albumTitle: rawTitle, photos: domPhotos))
                return
            }
        }

        self.finishWithError(FetchError.noPhotosFound)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            return
        }
        if nsErr.domain == NSURLErrorDomain &&
            (nsErr.code == NSURLErrorNotConnectedToInternet || nsErr.code == NSURLErrorCannotFindHost) {
            finishWithError(FetchError.networkError(error.localizedDescription))
        }
    }

    private func cleanupWebView() {
        pollTask?.cancel()
        pollTask = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.loadHTMLString("", baseURL: nil)
        webView = nil
    }

    private func finish(with result: AlbumFetchResult) {
        cleanupWebView()
        continuation?.resume(returning: result)
        continuation = nil
    }

    private func finishWithError(_ error: Error) {
        cleanupWebView()
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

/// Pure in-memory image loader that decodes & downsamples off the main thread
/// and tracks real decoded RGBA bitmap byte cost (zero disk cache, max 3 images / ~10 MB decoded RAM).
@MainActor
final class MemoryImageLoader {
    static let shared = MemoryImageLoader()

    private let cache = NSCache<NSString, NSImage>()
    private let session: URLSession
    private var inFlight: [String: Task<NSImage?, Never>] = [:]

    private init() {
        cache.countLimit = 3
        cache.totalCostLimit = 10 * 1024 * 1024 // True decoded RGBA bitmap ceiling (~10 MB)
        let config = URLSessionConfiguration.ephemeral // Zero disk cache
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        self.session = URLSession(configuration: config)
    }

    /// Frees preloaded bitmap cache entries when widget enters auto-pause (the currently displayed image stays retained in AppState).
    func trimForBackground() {
        cache.removeAllObjects()
    }

    func loadImage(for photo: PhotoItem, targetPixelSize: CGSize, cropToFill: Bool) async -> NSImage? {
        // Quantize width & height into 60px buckets to stay crisp on 1x & 2x displays without cache churn
        let bw = max(240, min(((Int(targetPixelSize.width) + 59) / 60) * 60, 1920))
        let bh = max(240, min(((Int(targetPixelSize.height) + 59) / 60) * 60, 1920))
        let modeTag = cropToFill ? "c" : "f"
        let cacheKey = "\(photo.id)@\(bw)x\(bh)\(modeTag)"

        if let existing = cache.object(forKey: cacheKey as NSString) {
            return existing
        }
        if let existingTask = inFlight[cacheKey] {
            return await existingTask.value
        }
        guard let url = photo.sizedURL(pixelWidth: bw, pixelHeight: bh, cropToFill: cropToFill) else { return nil }
        let session = self.session
        let maxDim = max(bw, bh)

        let task = Task<NSImage?, Never> {
            do {
                let (data, response) = try await session.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    return nil
                }
                let decoded = await Task.detached(priority: .userInitiated) {
                    Self.downsampleImage(data: data, maxPixelSize: maxDim)
                }.value
                guard let decoded else { return nil }
                self.cache.setObject(decoded.image, forKey: cacheKey as NSString, cost: decoded.bitmapBytes)
                return decoded.image
            } catch {
                return nil
            }
        }

        inFlight[cacheKey] = task
        let result = await task.value
        inFlight.removeValue(forKey: cacheKey)
        return result
    }

    nonisolated private static func downsampleImage(data: Data, maxPixelSize: Int) -> (image: NSImage, bitmapBytes: Int)? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        let bitmapBytes = max(cgImage.bytesPerRow * cgImage.height, 1)
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        return (image, bitmapBytes)
    }
}
