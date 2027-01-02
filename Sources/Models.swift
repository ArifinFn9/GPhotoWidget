import Foundation

enum DisplayMode: String, Codable, CaseIterable, Identifiable {
    case fill = "fill"
    case fit = "fit"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fill: return "Fill Frame (Widget Style)"
        case .fit: return "Original Aspect Ratio (Blur BG)"
        }
    }
}

enum WindowPlacement: String, Codable, CaseIterable, Identifiable {
    case desktop = "desktop"
    case floating = "floating"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .desktop: return "Pinned to Desktop (Widget)"
        case .floating: return "Always on Top (Floating)"
        }
    }
}

enum DimStyle: String, Codable, CaseIterable, Identifiable {
    case monochrome = "monochrome"
    case off = "off"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .monochrome: return "Automatic (Monochrome)"
        case .off: return "Full Color"
        }
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = (raw == "off") ? .off : .monochrome
    }
}

enum OrientationFilter: String, Codable, CaseIterable, Identifiable {
    case all = "all"
    case matchWidget = "matchWidget"
    case portraitOnly = "portraitOnly"
    case landscapeOnly = "landscapeOnly"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "All Photos"
        case .matchWidget: return "Match Widget Shape (Auto)"
        case .portraitOnly: return "Portrait Only"
        case .landscapeOnly: return "Landscape Only"
        }
    }
}

enum AlbumBadgeMode: String, Codable, CaseIterable, Identifiable {
    case hoverOnly = "hoverOnly"
    case always = "always"
    case hidden = "hidden"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hoverOnly: return "Hover Only (Clean Widget)"
        case .always: return "Always Visible"
        case .hidden: return "Hidden"
        }
    }
}

struct AlbumItem: Identifiable, Codable, Equatable {
    let id: UUID
    var url: String
    var name: String
    var isEnabled: Bool
    var photoCount: Int
    var videoCount: Int
    var expectedItemCount: Int?
    var lastSynced: Date?
    var lastError: String?

    init(
        id: UUID = UUID(),
        url: String,
        name: String = "",
        isEnabled: Bool = true,
        photoCount: Int = 0,
        videoCount: Int = 0,
        expectedItemCount: Int? = nil,
        lastSynced: Date? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.url = url
        self.name = name
        self.isEnabled = isEnabled
        self.photoCount = photoCount
        self.videoCount = videoCount
        self.expectedItemCount = expectedItemCount
        self.lastSynced = lastSynced
        self.lastError = lastError
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        url = try c.decode(String.self, forKey: .url)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        photoCount = try c.decodeIfPresent(Int.self, forKey: .photoCount) ?? 0
        videoCount = try c.decodeIfPresent(Int.self, forKey: .videoCount) ?? 0
        expectedItemCount = try c.decodeIfPresent(Int.self, forKey: .expectedItemCount)
        lastSynced = try c.decodeIfPresent(Date.self, forKey: .lastSynced)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }

    var displayName: String {
        if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return url
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
    }
}

struct PhotoItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    let mediaID: String?
    let baseURL: String
    let albumId: UUID
    let albumName: String
    let width: Int
    let height: Int
    let isVideo: Bool

    init(
        id: String,
        mediaID: String? = nil,
        baseURL: String,
        albumId: UUID,
        albumName: String,
        width: Int,
        height: Int,
        isVideo: Bool
    ) {
        self.id = id
        self.mediaID = mediaID
        self.baseURL = baseURL
        self.albumId = albumId
        self.albumName = albumName
        self.width = width
        self.height = height
        self.isVideo = isVideo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        mediaID = try c.decodeIfPresent(String.self, forKey: .mediaID)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        albumId = try c.decode(UUID.self, forKey: .albumId)
        albumName = try c.decode(String.self, forKey: .albumName)
        width = try c.decode(Int.self, forKey: .width)
        height = try c.decode(Int.self, forKey: .height)
        isVideo = try c.decode(Bool.self, forKey: .isVideo)
    }

    /// Stable identity key preferring Google Photos mediaID over URL so rotated URLs map cleanly.
    var stableKey: String {
        if let mediaID, !mediaID.isEmpty { return mediaID }
        return id
    }

    /// Returns a Google Photos URL sized cleanly to match the widget's exact pixel aspect ratio,
    /// saving ~30-40% bandwidth on portrait/wide widgets while keeping Retina sharpness.
    func sizedURL(pixelWidth: Int, pixelHeight: Int, cropToFill: Bool) -> URL? {
        let w = max(240, min(pixelWidth, 1920))
        let h = max(240, min(pixelHeight, 1920))
        let cleanBase = Self.stripSizeSuffix(from: baseURL)
        if cropToFill {
            return URL(string: "\(cleanBase)=w\(w)-h\(h)-c")
        } else {
            return URL(string: "\(cleanBase)=w\(w)-h\(h)")
        }
    }

    static func stripSizeSuffix(from url: String) -> String {
        if let eqRange = url.range(of: "=", options: .backwards) {
            let suffix = url[eqRange.lowerBound...]
            if !suffix.contains("/") {
                return String(url[..<eqRange.lowerBound])
            }
        }
        return url
    }
}

struct AppSettings: Codable, Equatable {
    var albums: [AlbumItem] = []
    var intervalSeconds: Double = 15
    var isShuffled: Bool = true
    var skipVideos: Bool = true
    var autoPauseWhenHidden: Bool = true
    var pauseInLowPowerMode: Bool = true
    var displayMode: DisplayMode = .fill
    var windowPlacement: WindowPlacement = .desktop
    var dimStyle: DimStyle = .monochrome
    var orientationFilter: OrientationFilter = .all
    var albumBadgeMode: AlbumBadgeMode = .hoverOnly
    var showAlbumLabel: Bool = true // Legacy compatibility key
    var isPositionLocked: Bool = false
    var autoSyncMinutes: Int = 15 // 0 = manual
    var cornerRadius: Double = 24
    var isPaused: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        albums = try c.decodeIfPresent([AlbumItem].self, forKey: .albums) ?? []
        intervalSeconds = try c.decodeIfPresent(Double.self, forKey: .intervalSeconds) ?? 15
        isShuffled = try c.decodeIfPresent(Bool.self, forKey: .isShuffled) ?? true
        skipVideos = try c.decodeIfPresent(Bool.self, forKey: .skipVideos) ?? true
        autoPauseWhenHidden = try c.decodeIfPresent(Bool.self, forKey: .autoPauseWhenHidden) ?? true
        pauseInLowPowerMode = try c.decodeIfPresent(Bool.self, forKey: .pauseInLowPowerMode) ?? true
        displayMode = try c.decodeIfPresent(DisplayMode.self, forKey: .displayMode) ?? .fill
        windowPlacement = try c.decodeIfPresent(WindowPlacement.self, forKey: .windowPlacement) ?? .desktop
        dimStyle = try c.decodeIfPresent(DimStyle.self, forKey: .dimStyle) ?? .monochrome
        orientationFilter = try c.decodeIfPresent(OrientationFilter.self, forKey: .orientationFilter) ?? .all
        let legacyShowLabel = try c.decodeIfPresent(Bool.self, forKey: .showAlbumLabel) ?? true
        showAlbumLabel = legacyShowLabel
        albumBadgeMode = try c.decodeIfPresent(AlbumBadgeMode.self, forKey: .albumBadgeMode) ?? (legacyShowLabel ? .hoverOnly : .hidden)
        isPositionLocked = try c.decodeIfPresent(Bool.self, forKey: .isPositionLocked) ?? false
        autoSyncMinutes = try c.decodeIfPresent(Int.self, forKey: .autoSyncMinutes) ?? 15
        cornerRadius = try c.decodeIfPresent(Double.self, forKey: .cornerRadius) ?? 24
        isPaused = try c.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
    }
}

struct PlaybackState: Codable, Equatable {
    var isShuffled: Bool
    var playlistOrder: [String]
    var currentPhotoID: String?
    var currentIndex: Int
}

enum SettingsStore {
    private static let key = "GPhotoWidget.AppSettings.v1"

    static func load() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    static func save(_ settings: AppSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

private enum AppStorageDir {
    static var directory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("GPhotoWidget", isDirectory: true)
    }
}

/// Lightweight JSON index of album photo URLs (~20-40 KB text only, zero image files on disk)
/// so the widget displays a photo instantly (<1s) on Mac boot/relaunch before background sync completes.
enum PhotoIndexCache {
    private static var cacheURL: URL {
        AppStorageDir.directory.appendingPathComponent("album-index.json")
    }

    static func load() -> [UUID: [PhotoItem]] {
        guard let data = try? Data(contentsOf: cacheURL),
              let raw = try? JSONDecoder().decode([String: [PhotoItem]].self, from: data) else {
            return [:]
        }
        var result: [UUID: [PhotoItem]] = [:]
        for (key, value) in raw {
            if let uuid = UUID(uuidString: key) {
                result[uuid] = value
            }
        }
        return result
    }

    static func save(_ map: [UUID: [PhotoItem]]) {
        let stringKeyed = Dictionary(uniqueKeysWithValues: map.map { ($0.key.uuidString, $0.value) })
        let dir = AppStorageDir.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(stringKeyed) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }
}

/// Lightweight playback progress store (~20-40 KB JSON) so restarts resume right where you left off
/// in both sequential and shuffled modes without repeating already-seen photos.
enum PlaybackStateStore {
    private static var stateURL: URL {
        AppStorageDir.directory.appendingPathComponent("playback-state.json")
    }

    static func load() -> PlaybackState? {
        guard let data = try? Data(contentsOf: stateURL),
              let decoded = try? JSONDecoder().decode(PlaybackState.self, from: data) else {
            return nil
        }
        return decoded
    }

    static func save(_ state: PlaybackState) {
        let dir = AppStorageDir.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }
}
