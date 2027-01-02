import AppKit
import Foundation
import ImageIO
import WebKit

struct AlbumFetchResult: Sendable {
    let albumTitle: String?
    let photos: [FetchedPhoto]
    let expectedTotalCount: Int?
    let hasMorePages: Bool
    let isPartialFallback: Bool

    init(
        albumTitle: String?,
        photos: [FetchedPhoto],
        expectedTotalCount: Int? = nil,
        hasMorePages: Bool = false,
        isPartialFallback: Bool = false
    ) {
        self.albumTitle = albumTitle
        self.photos = photos
        self.expectedTotalCount = expectedTotalCount
        self.hasMorePages = hasMorePages
        self.isPartialFallback = isPartialFallback
    }
}

struct FetchedPhoto: Sendable, Hashable {
    let mediaID: String?
    let baseURL: String
    let width: Int
    let height: Int
    let isVideo: Bool

    init(mediaID: String? = nil, baseURL: String, width: Int, height: Int, isVideo: Bool) {
        self.mediaID = mediaID
        self.baseURL = baseURL
        self.width = width
        self.height = height
        self.isVideo = isVideo
    }

    var dedupKey: String {
        if let mediaID, !mediaID.isEmpty { return mediaID }
        return baseURL
    }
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

    func fetchAlbum(
        urlString: String,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> AlbumFetchResult {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http") else {
            throw FetchError.invalidURL
        }

        var lastError: Error = FetchError.noPhotosFound
        for attempt in 1...2 {
            do {
                let result = try await fetchAlbumOnce(url: url, onProgress: onProgress)
                if !result.photos.isEmpty {
                    return result
                }
                lastError = FetchError.noPhotosFound
            } catch {
                lastError = error
                if case FetchError.invalidURL = error { throw error }
            }
            if attempt < 2 {
                onProgress?("Retrying...")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        throw lastError
    }

    private func fetchAlbumOnce(
        url: URL,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> AlbumFetchResult {
        onProgress?("Syncing...")
        var fastResult: AlbumFetchResult?

        // Primary fast path: direct HTTP GET + structured AF_initDataCallback JSON parsing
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
                    let needsMorePages = parsed.hasMorePages ||
                        (parsed.expectedTotalCount.map { $0 > parsed.photos.count } ?? false)
                    if !needsMorePages {
                        return parsed
                    }
                    fastResult = parsed
                    onProgress?("Loading more (\(parsed.photos.count) found)...")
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

        // Secondary path: hidden non-persistent WKWebView with XHR/fetch interception + auto-scroll pagination
        do {
            let webResult = try await WebViewFallbackFetcher.fetch(
                url: url,
                seedResult: fastResult,
                onProgress: onProgress
            )
            if let seed = fastResult {
                let merged = Self.mergePhotos(primary: seed.photos, additional: webResult.photos)
                let finalTitle = webResult.albumTitle ?? seed.albumTitle
                let expected = webResult.expectedTotalCount ?? seed.expectedTotalCount
                let partial = webResult.isPartialFallback && merged.count <= seed.photos.count
                return AlbumFetchResult(
                    albumTitle: finalTitle,
                    photos: merged,
                    expectedTotalCount: expected,
                    hasMorePages: false,
                    isPartialFallback: partial
                )
            }
            if !webResult.photos.isEmpty {
                return webResult
            }
        } catch {
            if let seed = fastResult, !seed.photos.isEmpty {
                return seed
            }
            throw error
        }

        if let seed = fastResult, !seed.photos.isEmpty {
            return seed
        }
        throw FetchError.noPhotosFound
    }

    /// Merges photo arrays without duplicates (matching by mediaID or baseURL), preferring entries with richer metadata.
    static func mergePhotos(primary: [FetchedPhoto], additional: [FetchedPhoto]) -> [FetchedPhoto] {
        var result: [FetchedPhoto] = []
        var indexByURL: [String: Int] = [:]
        var indexByMediaID: [String: Int] = [:]

        func upsert(_ photo: FetchedPhoto) {
            let existingIdx: Int? = {
                if let mid = photo.mediaID, let idx = indexByMediaID[mid] { return idx }
                return indexByURL[photo.baseURL]
            }()

            if let idx = existingIdx {
                let cur = result[idx]
                let merged = FetchedPhoto(
                    mediaID: cur.mediaID ?? photo.mediaID,
                    baseURL: photo.baseURL.isEmpty ? cur.baseURL : photo.baseURL,
                    width: cur.width > 0 ? cur.width : photo.width,
                    height: cur.height > 0 ? cur.height : photo.height,
                    isVideo: cur.isVideo || photo.isVideo
                )
                result[idx] = merged
                indexByURL[merged.baseURL] = idx
                if let mid = merged.mediaID { indexByMediaID[mid] = idx }
            } else {
                let newIdx = result.count
                result.append(photo)
                indexByURL[photo.baseURL] = newIdx
                if let mid = photo.mediaID { indexByMediaID[mid] = newIdx }
            }
        }

        for p in primary { upsert(p) }
        for p in additional { upsert(p) }
        return result
    }

    // MARK: - Structured JSON Parser for AF_initDataCallback

    static func parseHTML(_ html: String) -> AlbumFetchResult {
        autoreleasepool {
            let title = extractTitle(from: html)

            // 1. Structured JSON parse of AF_initDataCallback blocks (accurate per-item video/motion detection + pagination)
            let structured = parseStructuredAFCallbacks(in: html, fallbackTitle: title)
            if !structured.photos.isEmpty {
                return structured
            }

            // 2. Emergency regex fallback if Google changes wrapper format
            return parseHTMLRegexFallback(html, title: title)
        }
    }

    /// Parses raw Google Photos batchexecute JSON chunks captured during auto-scroll pagination.
    static func parseBatchExecutePayload(_ text: String) -> [FetchedPhoto] {
        autoreleasepool {
            var collected: [FetchedPhoto] = []
            // batchexecute responses contain escaped JSON strings inside wrb.fr envelopes;
            // extract nested JSON strings and also parse any top-level JSON arrays directly.
            let lines = text.components(separatedBy: .newlines)
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("[") else { continue }
                guard let data = trimmed.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) else { continue }
                extractPhotosFromAnyJSON(json, into: &collected)
            }
            return mergePhotos(primary: collected, additional: [])
        }
    }

    private static func parseStructuredAFCallbacks(in html: String, fallbackTitle: String?) -> AlbumFetchResult {
        var bestPhotos: [FetchedPhoto] = []
        var bestExpectedCount: Int?
        var bestHasMorePages = false
        var bestTitle: String? = fallbackTitle

        let marker = "AF_initDataCallback("
        var searchStart = html.startIndex

        while let markerRange = html.range(of: marker, range: searchStart..<html.endIndex) {
            searchStart = markerRange.upperBound
            // Look for "data:" within the next 300 chars of this callback header
            let headerEnd = html.index(markerRange.upperBound, offsetBy: 300, limitedBy: html.endIndex) ?? html.endIndex
            guard let dataKeyRange = html.range(of: "data:", range: markerRange.upperBound..<headerEnd) else {
                continue
            }

            // Advance past whitespace to the opening '['
            var idx = dataKeyRange.upperBound
            while idx < html.endIndex && html[idx].isWhitespace {
                idx = html.index(after: idx)
            }
            guard idx < html.endIndex, html[idx] == "[" else { continue }

            guard let arrayEnd = findMatchingJSONBracketEnd(in: html, openIndex: idx) else {
                continue
            }
            searchStart = arrayEnd

            let jsonSlice = String(html[idx..<arrayEnd])
            guard jsonSlice.contains("lh3.googleusercontent.com"),
                  let jsonData = jsonSlice.data(using: .utf8),
                  let rootArray = try? JSONSerialization.jsonObject(with: jsonData) as? [Any] else {
                continue
            }

            let extracted = extractAlbumPayload(from: rootArray)
            if extracted.photos.count > bestPhotos.count {
                bestPhotos = extracted.photos
                bestExpectedCount = extracted.expectedTotalCount
                bestHasMorePages = extracted.hasMorePages
                if let t = extracted.albumTitle { bestTitle = t }
            }
        }

        return AlbumFetchResult(
            albumTitle: bestTitle,
            photos: bestPhotos,
            expectedTotalCount: bestExpectedCount,
            hasMorePages: bestHasMorePages,
            isPartialFallback: false
        )
    }

    /// Walks a decoded `AF_initDataCallback` `data` array to extract media items, nextPageToken, and total count.
    private static func extractAlbumPayload(from rootArray: [Any]) -> AlbumFetchResult {
        var photos: [FetchedPhoto] = []
        var nextPageToken: String?
        var expectedCount: Int?
        var albumTitle: String?

        // Standard Google Photos shared album ds:1 layout:
        // rootArray[1] = [[mediaID, [url, w, h, ...], timestamp, ..., {metadata}], ...]
        // rootArray[2] = nextPageToken (String, non-empty when more pages exist)
        // rootArray[3] = album metadata array (contains title at [1] and total item count at [21])
        for (i, element) in rootArray.enumerated() {
            if let candidateList = element as? [Any], !candidateList.isEmpty {
                var parsedFromThisList: [FetchedPhoto] = []
                for entry in candidateList {
                    if let itemArr = entry as? [Any], let photo = parseMediaItemArray(itemArr) {
                        parsedFromThisList.append(photo)
                    }
                }
                if parsedFromThisList.count > photos.count {
                    photos = parsedFromThisList
                    // Check sibling element immediately after the items array for a continuation token
                    if i + 1 < rootArray.count, let token = rootArray[i + 1] as? String {
                        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleanToken.isEmpty && cleanToken.count >= 4 {
                            nextPageToken = cleanToken
                        }
                    }
                }
            }
        }

        // Extract total count & album title from album metadata array (typically rootArray[3])
        if rootArray.count > 3, let meta = rootArray[3] as? [Any] {
            if meta.count > 1, let rawTitle = meta[1] as? String, let cleaned = cleanAlbumTitle(rawTitle) {
                albumTitle = cleaned
            }
            if meta.count > 21, let count = meta[21] as? Int, count >= photos.count {
                expectedCount = count
            }
        }

        let merged = mergePhotos(primary: photos, additional: [])
        let hasMore = (nextPageToken != nil) || (expectedCount.map { $0 > merged.count } ?? false)
        return AlbumFetchResult(
            albumTitle: albumTitle,
            photos: merged,
            expectedTotalCount: expectedCount,
            hasMorePages: hasMore,
            isPartialFallback: false
        )
    }

    /// Recursively extracts photos from arbitrary decoded batchexecute JSON (including nested JSON strings).
    private static func extractPhotosFromAnyJSON(_ obj: Any, into out: inout [FetchedPhoto]) {
        if let arr = obj as? [Any] {
            if let photo = parseMediaItemArray(arr) {
                out.append(photo)
                return
            }
            for item in arr {
                extractPhotosFromAnyJSON(item, into: &out)
            }
        } else if let str = obj as? String, str.hasPrefix("["), str.contains("lh3.googleusercontent.com"),
                  let data = str.data(using: .utf8),
                  let nested = try? JSONSerialization.jsonObject(with: data) {
            extractPhotosFromAnyJSON(nested, into: &out)
        }
    }

    /// Parses a single structured Google Photos media item array:
    /// `[mediaID: String, [baseURL: String, width: Int, height: Int, ...], ..., {metadataDict}]`
    private static func parseMediaItemArray(_ item: [Any]) -> FetchedPhoto? {
        guard item.count >= 2,
              let mediaID = item[0] as? String,
              mediaID.count >= 8,
              !mediaID.hasPrefix("http"),
              let mediaInfo = item[1] as? [Any],
              mediaInfo.count >= 3,
              let rawURL = mediaInfo[0] as? String,
              isGooglePhotoMediaURL(rawURL) else {
            return nil
        }

        let width = intValue(mediaInfo[1]) ?? 0
        let height = intValue(mediaInfo[2]) ?? 0
        guard width >= 100, height >= 100 else { return nil }

        let cleanURL = PhotoItem.stripSizeSuffix(from: unescapeGoogleString(rawURL))
        let isVideo = isStructuredItemVideo(item)

        return FetchedPhoto(
            mediaID: mediaID,
            baseURL: cleanURL,
            width: width,
            height: height,
            isVideo: isVideo
        )
    }

    /// Inspects ONLY this single media item's metadata dictionaries/elements to accurately distinguish
    /// true standalone videos from photos and Android Motion Photos (which carry key "139842850").
    private static func isStructuredItemVideo(_ item: [Any]) -> Bool {
        var hasVideoExtKey = false
        var hasMotionPhotoKey = false
        var hasVideoStreamOrMime = false

        func inspect(_ value: Any, depth: Int) {
            guard depth <= 4 else { return }
            if let dict = value as? [String: Any] {
                if dict["139842850"] != nil {
                    hasMotionPhotoKey = true
                }
                if let videoVal = dict["76647426"] {
                    // Key 76647426 holds [durationMs, ...] for standalone videos
                    if let arr = videoVal as? [Any], let first = arr.first, (intValue(first) ?? 0) > 0 {
                        hasVideoExtKey = true
                    } else if !(videoVal is NSNull) {
                        hasVideoExtKey = true
                    }
                }
                for (_, v) in dict {
                    inspect(v, depth: depth + 1)
                }
            } else if let arr = value as? [Any] {
                for v in arr {
                    inspect(v, depth: depth + 1)
                }
            } else if let str = value as? String {
                if str.contains("video-downloads.googleusercontent.com") || str.hasPrefix("video/") {
                    hasVideoStreamOrMime = true
                }
            }
        }

        // Skip index 0 (mediaID) and inspect metadata fields of THIS item only
        for element in item.dropFirst() {
            inspect(element, depth: 0)
        }

        // Motion Photos (Android Live Photos) are still photos with an embedded micro-video — never skip them!
        if hasMotionPhotoKey {
            return false
        }
        return hasVideoExtKey || hasVideoStreamOrMime
    }

    private static func isGooglePhotoMediaURL(_ url: String) -> Bool {
        let lower = url.lowercased()
        guard lower.hasPrefix("https://lh3.googleusercontent.com/") else { return false }
        return lower.contains("/pw/") || lower.contains("/lr/")
    }

    private static func intValue(_ any: Any) -> Int? {
        if let i = any as? Int { return i }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s) }
        return nil
    }

    /// Balanced JSON `[...]` scanner that properly skips quoted strings and escapes.
    private static func findMatchingJSONBracketEnd(in str: String, openIndex: String.Index) -> String.Index? {
        var depth = 0
        var inString = false
        var escaped = false
        var i = openIndex

        while i < str.endIndex {
            let ch = str[i]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "[" {
                    depth += 1
                } else if ch == "]" {
                    depth -= 1
                    if depth == 0 {
                        return str.index(after: i)
                    }
                }
            }
            i = str.index(after: i)
        }
        return nil
    }

    // MARK: - Emergency Regex Fallback

    private static func parseHTMLRegexFallback(_ html: String, title: String?) -> AlbumFetchResult {
        var seen = Set<String>()
        var photos: [FetchedPhoto] = []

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
                    // Cap trailing scan tightly for the last item so it doesn't bleed into global footer metadata
                    return html.index(fullRange.upperBound, offsetBy: 600, limitedBy: html.endIndex) ?? html.endIndex
                }()
                let cappedEnd = html.index(fullRange.upperBound, offsetBy: 1400, limitedBy: nextStart) ?? nextStart
                let itemTail = html[fullRange.upperBound..<cappedEnd]
                let isVideo = isVideoMetadataRegex(itemTail)

                if seen.insert(cleanURL).inserted {
                    photos.append(FetchedPhoto(baseURL: cleanURL, width: width, height: height, isVideo: isVideo))
                } else if isVideo, let existingIdx = photos.firstIndex(where: { $0.baseURL == cleanURL }), !photos[existingIdx].isVideo {
                    let existing = photos[existingIdx]
                    photos[existingIdx] = FetchedPhoto(baseURL: existing.baseURL, width: existing.width, height: existing.height, isVideo: true)
                }
            }
        }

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
                    return html.index(range.upperBound, offsetBy: 600, limitedBy: html.endIndex) ?? html.endIndex
                }()
                let cappedEnd = html.index(range.upperBound, offsetBy: 1400, limitedBy: nextStart) ?? nextStart
                let isVideo = isVideoMetadataRegex(html[range.upperBound..<cappedEnd])

                if seen.insert(cleanURL).inserted {
                    photos.append(FetchedPhoto(baseURL: cleanURL, width: 1200, height: 1200, isVideo: isVideo))
                }
            }
        }

        return AlbumFetchResult(albumTitle: title, photos: photos, isPartialFallback: false)
    }

    private static func isVideoMetadataRegex(_ slice: Substring) -> Bool {
        if slice.contains("\"139842850\"") { return false } // Motion photo
        if slice.contains("\"76647426\"") || slice.contains("'76647426'") || slice.contains("76647426:") {
            return true
        }
        if slice.contains("video-downloads.googleusercontent.com") || slice.contains("\"video/") {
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

/// Hidden non-persistent WKWebView fallback with passive `batchexecute` hook + controlled auto-scroll
/// so multi-page albums (>150-250 items) load completely without hardcoding private Google RPC IDs.
@MainActor
private final class WebViewFallbackFetcher: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<AlbumFetchResult, Error>?
    private var pollTask: Task<Void, Never>?
    private var interceptedBatchPhotos: [FetchedPhoto] = []

    static func fetch(
        url: URL,
        seedResult: AlbumFetchResult?,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> AlbumFetchResult {
        let loader = WebViewFallbackFetcher()
        return try await loader.run(url: url, seedResult: seedResult, onProgress: onProgress)
    }

    private func run(
        url: URL,
        seedResult: AlbumFetchResult?,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> AlbumFetchResult {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()

            // Passively capture paginated batchexecute payloads triggered as the page scrolls
            let hookJS = """
            (() => {
                if (window.__gphotoHooked) return;
                window.__gphotoHooked = true;
                const postBatch = (text) => {
                    if (typeof text === 'string' && text.includes('lh3.googleusercontent.com/')) {
                        try { window.webkit.messageHandlers.batchData.postMessage(text); } catch (_) {}
                    }
                };
                const origOpen = XMLHttpRequest.prototype.open;
                const origSend = XMLHttpRequest.prototype.send;
                XMLHttpRequest.prototype.open = function(method, url) {
                    this.__gpUrl = String(url || '');
                    return origOpen.apply(this, arguments);
                };
                XMLHttpRequest.prototype.send = function() {
                    if (this.__gpUrl && this.__gpUrl.includes('batchexecute')) {
                        this.addEventListener('load', () => { postBatch(this.responseText); });
                    }
                    return origSend.apply(this, arguments);
                };
                const origFetch = window.fetch;
                if (origFetch) {
                    window.fetch = function(input, init) {
                        const url = typeof input === 'string' ? input : (input && input.url ? input.url : '');
                        const p = origFetch.apply(this, arguments);
                        if (url.includes('batchexecute')) {
                            p.then(r => r.clone().text().then(postBatch)).catch(() => {});
                        }
                        return p;
                    };
                }
            })();
            """
            let script = WKUserScript(source: hookJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            config.userContentController.addUserScript(script)
            config.userContentController.add(self, name: "batchData")

            let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 900), configuration: config)
            wv.navigationDelegate = self
            self.webView = wv
            wv.load(URLRequest(url: url))

            self.pollTask = Task { [weak self] in
                await self?.pollAndPaginate(seedResult: seedResult, onProgress: onProgress)
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "batchData", let text = message.body as? String else { return }
        let batchPhotos = GooglePhotosFetcher.parseBatchExecutePayload(text)
        if !batchPhotos.isEmpty {
            interceptedBatchPhotos = GooglePhotosFetcher.mergePhotos(
                primary: interceptedBatchPhotos,
                additional: batchPhotos
            )
        }
    }

    private func pollAndPaginate(
        seedResult: AlbumFetchResult?,
        onProgress: (@Sendable (String) -> Void)?
    ) async {
        var accumulated: [FetchedPhoto] = seedResult?.photos ?? []
        var detectedTitle: String? = seedResult?.albumTitle
        var expectedTotal: Int? = seedResult?.expectedTotalCount
        var gotStructuredHTML = (seedResult != nil)
        var pageReady = false

        // Phase 1: Wait for redirect & initial SPA hydration (up to ~14s)
        for _ in 0..<18 {
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard !Task.isCancelled, let wv = self.webView else { return }

            let currentHost = wv.url?.host?.lowercased() ?? ""
            if currentHost.isEmpty || currentHost.contains("goo.gl") {
                continue
            }

            if let snapshot = await evaluateDOMSnapshot(on: wv) {
                if let t = snapshot.title { detectedTitle = detectedTitle ?? t }
                if !snapshot.html.isEmpty {
                    let parsed = GooglePhotosFetcher.parseHTML(snapshot.html)
                    if !parsed.photos.isEmpty {
                        gotStructuredHTML = true
                        accumulated = GooglePhotosFetcher.mergePhotos(primary: accumulated, additional: parsed.photos)
                        if let exp = parsed.expectedTotalCount { expectedTotal = exp }
                        if let t = parsed.albumTitle { detectedTitle = t }
                        pageReady = true
                        if !parsed.hasMorePages && (expectedTotal == nil || accumulated.count >= expectedTotal!) {
                            let finalMerged = mergeWithDOMHints(accumulated, domPhotos: snapshot.domPhotos)
                            finish(with: AlbumFetchResult(
                                albumTitle: detectedTitle,
                                photos: finalMerged,
                                expectedTotalCount: expectedTotal,
                                hasMorePages: false,
                                isPartialFallback: false
                            ))
                            return
                        }
                        break
                    }
                }
                if !snapshot.domPhotos.isEmpty {
                    accumulated = GooglePhotosFetcher.mergePhotos(primary: accumulated, additional: snapshot.domPhotos)
                    pageReady = true
                    break
                }
            }
        }

        if !pageReady {
            finishWithError(FetchError.noPhotosFound)
            return
        }

        // Phase 2: Controlled auto-scroll to trigger Google Photos's own batchexecute pagination for large albums
        var stagnantSteps = 0
        for step in 1...22 {
            guard !Task.isCancelled, let wv = self.webView else { return }

            let countBefore = accumulated.count
            onProgress?("Loading more (\(countBefore)\(expectedTotal.map { "/\($0)" } ?? "") items)...")

            // Scroll both window and any scrollable Google Photos grid container
            let scrollJS = """
            (() => {
                window.scrollBy(0, window.innerHeight * 2.5);
                document.querySelectorAll('div, c-wiz').forEach(el => {
                    if (el.scrollHeight > el.clientHeight + 200) {
                        el.scrollTop = Math.min(el.scrollTop + Math.max(el.clientHeight * 2, 1600), el.scrollHeight);
                    }
                });
            })()
            """
            _ = try? await wv.evaluateJavaScript(scrollJS)
            try? await Task.sleep(nanoseconds: 900_000_000)

            if !interceptedBatchPhotos.isEmpty {
                gotStructuredHTML = true
                accumulated = GooglePhotosFetcher.mergePhotos(primary: accumulated, additional: interceptedBatchPhotos)
            }
            if let snapshot = await evaluateDOMSnapshot(on: wv), !snapshot.domPhotos.isEmpty {
                accumulated = mergeWithDOMHints(accumulated, domPhotos: snapshot.domPhotos)
            }

            if let exp = expectedTotal, accumulated.count >= exp {
                break
            }
            if accumulated.count > countBefore {
                stagnantSteps = 0
            } else {
                stagnantSteps += 1
                if stagnantSteps >= 3 || (step >= 4 && expectedTotal == nil && interceptedBatchPhotos.isEmpty && !gotStructuredHTML) {
                    break
                }
            }
        }

        if accumulated.isEmpty {
            finishWithError(FetchError.noPhotosFound)
            return
        }

        finish(with: AlbumFetchResult(
            albumTitle: detectedTitle,
            photos: accumulated,
            expectedTotalCount: expectedTotal,
            hasMorePages: false,
            isPartialFallback: !gotStructuredHTML
        ))
    }

    private func mergeWithDOMHints(_ base: [FetchedPhoto], domPhotos: [FetchedPhoto]) -> [FetchedPhoto] {
        var domVideoURLs = Set<String>()
        for d in domPhotos where d.isVideo {
            domVideoURLs.insert(d.baseURL)
        }
        let updatedBase = base.map { p in
            FetchedPhoto(
                mediaID: p.mediaID,
                baseURL: p.baseURL,
                width: p.width,
                height: p.height,
                isVideo: p.isVideo || domVideoURLs.contains(p.baseURL)
            )
        }
        return GooglePhotosFetcher.mergePhotos(primary: updatedBase, additional: domPhotos)
    }

    private func evaluateDOMSnapshot(on wv: WKWebView) async -> (title: String?, html: String, domPhotos: [FetchedPhoto])? {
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
            return nil
        }
        let title = (dict["title"] as? String).flatMap { GooglePhotosFetcher.cleanAlbumTitle($0) }
        let html = dict["html"] as? String ?? ""
        let domEntries = dict["items"] as? [[String: Any]] ?? []
        let domPhotos: [FetchedPhoto] = domEntries.compactMap { entry in
            guard let url = entry["url"] as? String else { return nil }
            let isVideo = entry["isVideo"] as? Bool ?? false
            return FetchedPhoto(baseURL: url, width: 1200, height: 1200, isVideo: isVideo)
        }
        return (title, html, domPhotos)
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
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "batchData")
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

    func trimForBackground() {
        cache.removeAllObjects()
    }

    func loadImage(for photo: PhotoItem, targetPixelSize: CGSize, cropToFill: Bool) async -> NSImage? {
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
