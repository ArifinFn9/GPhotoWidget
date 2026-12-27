import AppKit
import Combine
import Darwin
import Foundation

@MainActor
final class AppState: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            SettingsStore.save(settings)
            handleSettingsChanged(oldValue: oldValue, newValue: settings)
        }
    }

    @Published private(set) var photosByAlbum: [UUID: [PhotoItem]] = [:]
    @Published private(set) var playlist: [PhotoItem] = []
    @Published private(set) var currentIndex: Int = 0
    @Published private(set) var currentImage: NSImage?
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var isLoadingImage: Bool = false
    @Published private(set) var isAutoPausedByVisibility: Bool = false
    @Published var isWidgetVisible: Bool = true
    @Published var launchAtLogin: Bool = false

    var onWindowStyleUpdate: (() -> Void)?
    var onResizePreset: ((CGSize) -> Void)?
    var onOpenSettings: (() -> Void)?
    var checkWidgetVisible: (() -> Bool)?

    private var slideshowTimer: Timer?
    private var autoSyncTimer: Timer?
    private var imageLoadTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?
    private var widgetPixelSize: Int = 900
    private var lastPhotoChangeDate: Date = Date()
    private var lastAutoSyncDate: Date = Date()
    private var consecutiveLoadFailures: Int = 0

    init() {
        self.settings = SettingsStore.load()
        self.launchAtLogin = LoginItemHelper.isEnabled()

        // Load lightweight URL index immediately so a photo displays in <1s on launch/boot
        let cachedIndex = PhotoIndexCache.load()
        if !cachedIndex.isEmpty {
            let validIDs = Set(settings.albums.map(\.id))
            self.photosByAlbum = cachedIndex.filter { validIDs.contains($0.key) }
            rebuildPlaylist(keepCurrentIfPossible: false)
        }

        restartSlideshowTimer()
        restartAutoSyncTimer()

        if !settings.albums.isEmpty {
            Task { await refreshAllAlbums() }
        }
    }

    var currentPhoto: PhotoItem? {
        guard !playlist.isEmpty, currentIndex >= 0, currentIndex < playlist.count else {
            return nil
        }
        return playlist[currentIndex]
    }

    var totalActiveAlbums: Int {
        settings.albums.filter(\.isEnabled).count
    }

    var totalPhotos: Int {
        playlist.count
    }

    var skippedVideosCount: Int {
        guard settings.skipVideos else { return 0 }
        var seen = Set<String>()
        var count = 0
        for album in settings.albums where album.isEnabled {
            for item in (photosByAlbum[album.id] ?? []) where item.isVideo {
                if seen.insert(item.id).inserted {
                    count += 1
                }
            }
        }
        return count
    }

    func updateWidgetPixelSize(width: CGFloat, height: CGFloat, backingScale: CGFloat) {
        let maxSide = Int(max(width, height) * max(backingScale, 2.0))
        widgetPixelSize = max(600, min(maxSide, 2000))
    }

    /// Returns current app physical memory footprint in MB (matches macOS Activity Monitor).
    static func currentMemoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    // MARK: - Album Management

    func addAlbum(url rawURL: String, customName: String = "") async -> String? {
        let cleaned = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "Link cannot be empty." }
        if settings.albums.contains(where: { $0.url.caseInsensitiveCompare(cleaned) == .orderedSame }) {
            return "This album link is already in the list."
        }

        let newAlbum = AlbumItem(url: cleaned, name: customName.trimmingCharacters(in: .whitespacesAndNewlines))
        settings.albums.append(newAlbum)
        await refreshAlbum(id: newAlbum.id)

        if let updated = settings.albums.first(where: { $0.id == newAlbum.id }), let err = updated.lastError {
            return err
        }
        return nil
    }

    func removeAlbum(id: UUID) {
        settings.albums.removeAll { $0.id == id }
        photosByAlbum.removeValue(forKey: id)
        PhotoIndexCache.save(photosByAlbum)
        rebuildPlaylist(keepCurrentIfPossible: true)
    }

    func toggleAlbum(id: UUID) {
        guard let idx = settings.albums.firstIndex(where: { $0.id == id }) else { return }
        settings.albums[idx].isEnabled.toggle()
        if settings.albums[idx].isEnabled && (photosByAlbum[id]?.isEmpty ?? true) {
            Task { await refreshAlbum(id: id) }
        } else {
            rebuildPlaylist(keepCurrentIfPossible: true)
        }
    }

    func renameAlbum(id: UUID, name: String) {
        guard let idx = settings.albums.firstIndex(where: { $0.id == id }) else { return }
        settings.albums[idx].name = name
        if let existing = photosByAlbum[id] {
            let resolved = settings.albums[idx].displayName
            photosByAlbum[id] = existing.map {
                PhotoItem(
                    id: $0.id,
                    baseURL: $0.baseURL,
                    albumId: $0.albumId,
                    albumName: resolved,
                    width: $0.width,
                    height: $0.height,
                    isVideo: $0.isVideo
                )
            }
            PhotoIndexCache.save(photosByAlbum)
            rebuildPlaylist(keepCurrentIfPossible: true)
        }
    }

    func updateAlbum(id: UUID, newURL: String, newName: String) async -> String? {
        guard let idx = settings.albums.firstIndex(where: { $0.id == id }) else {
            return "Album not found."
        }
        let cleanedURL = newURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedURL.isEmpty else { return "Link cannot be empty." }
        if settings.albums.contains(where: { $0.id != id && $0.url.caseInsensitiveCompare(cleanedURL) == .orderedSame }) {
            return "This album link is already in the list."
        }

        let urlChanged = settings.albums[idx].url.caseInsensitiveCompare(cleanedURL) != .orderedSame
        let cleanedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)

        settings.albums[idx].url = cleanedURL
        settings.albums[idx].name = cleanedName

        if urlChanged {
            photosByAlbum.removeValue(forKey: id)
            settings.albums[idx].photoCount = 0
            settings.albums[idx].videoCount = 0
            settings.albums[idx].lastError = nil
            await refreshAlbum(id: id)
            if let updated = settings.albums.first(where: { $0.id == id }), let err = updated.lastError {
                return err
            }
        } else if let existing = photosByAlbum[id] {
            let resolved = settings.albums[idx].displayName
            photosByAlbum[id] = existing.map {
                PhotoItem(
                    id: $0.id,
                    baseURL: $0.baseURL,
                    albumId: $0.albumId,
                    albumName: resolved,
                    width: $0.width,
                    height: $0.height,
                    isVideo: $0.isVideo
                )
            }
            PhotoIndexCache.save(photosByAlbum)
            rebuildPlaylist(keepCurrentIfPossible: true)
        }
        return nil
    }

    func refreshAllAlbums() async {
        let enabledIDs = settings.albums.filter(\.isEnabled).map(\.id)
        guard !enabledIDs.isEmpty else {
            rebuildPlaylist(keepCurrentIfPossible: false)
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        // Fetch albums sequentially with a short polite pause so Google Photos never rate-limits
        // or drops redirects due to concurrent burst requests.
        for (index, id) in enabledIDs.enumerated() {
            await refreshAlbum(id: id, manageSyncFlag: false)
            if index + 1 < enabledIDs.count {
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
        }
        lastAutoSyncDate = Date()
    }

    func refreshAlbum(id: UUID, manageSyncFlag: Bool = true) async {
        guard let album = settings.albums.first(where: { $0.id == id }) else { return }
        if manageSyncFlag { isSyncing = true }
        defer { if manageSyncFlag { isSyncing = false } }

        do {
            let result = try await GooglePhotosFetcher.shared.fetchAlbum(urlString: album.url)
            guard let idx = settings.albums.firstIndex(where: { $0.id == id }) else { return }
            if settings.albums[idx].name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let autoTitle = result.albumTitle {
                settings.albums[idx].name = autoTitle
            }
            let displayName = settings.albums[idx].displayName
            let items = result.photos.map {
                PhotoItem(
                    id: $0.baseURL,
                    baseURL: $0.baseURL,
                    albumId: id,
                    albumName: displayName,
                    width: $0.width,
                    height: $0.height,
                    isVideo: $0.isVideo
                )
            }
            let videoCount = items.filter(\.isVideo).count
            let photoOnlyCount = items.count - videoCount

            photosByAlbum[id] = items
            PhotoIndexCache.save(photosByAlbum)
            settings.albums[idx].photoCount = photoOnlyCount
            settings.albums[idx].videoCount = videoCount
            settings.albums[idx].lastSynced = Date()
            settings.albums[idx].lastError = nil
            rebuildPlaylist(keepCurrentIfPossible: true)
        } catch {
            if let idx = settings.albums.firstIndex(where: { $0.id == id }) {
                settings.albums[idx].lastError = error.localizedDescription
            }
        }
    }

    // MARK: - Playlist & Slideshow

    func rebuildPlaylist(keepCurrentIfPossible: Bool) {
        let previousPhotoID = keepCurrentIfPossible ? currentPhoto?.id : nil

        var seen = Set<String>()
        var combined: [PhotoItem] = []

        for album in settings.albums where album.isEnabled {
            for photo in (photosByAlbum[album.id] ?? []) {
                if settings.skipVideos && photo.isVideo {
                    continue
                }
                if seen.insert(photo.id).inserted {
                    combined.append(photo)
                }
            }
        }

        if settings.isShuffled {
            combined.shuffle()
        }

        playlist = combined

        if combined.isEmpty {
            currentIndex = 0
            currentImage = nil
            return
        }

        if let prevID = previousPhotoID, let newIdx = combined.firstIndex(where: { $0.id == prevID }) {
            currentIndex = newIdx
            if currentImage == nil {
                loadCurrentImage()
            } else {
                preloadNextImage()
            }
        } else {
            currentIndex = 0
            loadCurrentImage()
        }
    }

    func nextPhoto() {
        guard !playlist.isEmpty else { return }
        if currentIndex + 1 >= playlist.count {
            if settings.isShuffled && playlist.count > 1 {
                let lastID = currentPhoto?.id
                playlist.shuffle()
                if playlist.first?.id == lastID {
                    playlist.swapAt(0, playlist.count - 1)
                }
            }
            currentIndex = 0
        } else {
            currentIndex += 1
        }
        lastPhotoChangeDate = Date()
        loadCurrentImage()
        restartSlideshowTimer()
    }

    func previousPhoto() {
        guard !playlist.isEmpty else { return }
        if currentIndex - 1 < 0 {
            currentIndex = playlist.count - 1
        } else {
            currentIndex -= 1
        }
        lastPhotoChangeDate = Date()
        loadCurrentImage()
        restartSlideshowTimer()
    }

    /// Called by AppDelegate when desktop occlusion, Space, fullscreen, or sleep/lock state changes.
    func updateVisibilityState(isVisibleOnScreen: Bool) {
        guard settings.autoPauseWhenHidden else {
            if isAutoPausedByVisibility { isAutoPausedByVisibility = false }
            return
        }

        let wasAutoPaused = isAutoPausedByVisibility
        isAutoPausedByVisibility = !isVisibleOnScreen

        if !isVisibleOnScreen {
            // Suspend timer completely while hidden/fullscreen/asleep -> 0 CPU wakeups
            slideshowTimer?.invalidate()
            slideshowTimer = nil
            return
        }

        if wasAutoPaused && isVisibleOnScreen {
            // Catch up immediately with a fresh photo if the interval elapsed while widget was hidden
            let elapsed = Date().timeIntervalSince(lastPhotoChangeDate)
            if !settings.isPaused && isWidgetVisible && playlist.count > 1 && elapsed >= max(3.0, settings.intervalSeconds) {
                nextPhoto()
            } else {
                restartSlideshowTimer()
            }
            // Catch up auto-sync if sync interval elapsed while Mac was asleep/hidden
            if settings.autoSyncMinutes > 0 && !isSyncing {
                let syncElapsed = Date().timeIntervalSince(lastAutoSyncDate)
                if syncElapsed >= TimeInterval(settings.autoSyncMinutes * 60) {
                    Task { await refreshAllAlbums() }
                }
            }
        } else if slideshowTimer == nil && !settings.isPaused {
            restartSlideshowTimer()
        }
    }

    func togglePause() {
        settings.isPaused.toggle()
    }

    func toggleShuffle() {
        settings.isShuffled.toggle()
    }

    func toggleSkipVideos() {
        settings.skipVideos.toggle()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        LoginItemHelper.setEnabled(enabled)
        launchAtLogin = LoginItemHelper.isEnabled()
    }

    // MARK: - Image Streaming (RAM-only)

    private func loadCurrentImage() {
        imageLoadTask?.cancel()
        guard let photo = currentPhoto else {
            currentImage = nil
            return
        }
        let targetPixels = widgetPixelSize
        isLoadingImage = (currentImage == nil)

        imageLoadTask = Task { [weak self] in
            guard let self else { return }
            let image = await MemoryImageLoader.shared.loadImage(for: photo, maxDimension: targetPixels)
            guard !Task.isCancelled else { return }
            if let image {
                self.consecutiveLoadFailures = 0
                self.currentImage = image
                self.isLoadingImage = false
                self.preloadNextImage()
            } else {
                self.isLoadingImage = false
                // Auto-skip a broken/deleted photo URL (capped to avoid looping when offline)
                let maxSkips = min(5, self.playlist.count - 1)
                if self.playlist.count > 1 && self.consecutiveLoadFailures < maxSkips {
                    self.consecutiveLoadFailures += 1
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return }
                    self.nextPhoto()
                }
            }
        }
    }

    private func preloadNextImage() {
        preloadTask?.cancel()
        guard playlist.count > 1 else { return }
        let nextIdx = (currentIndex + 1) % playlist.count
        let nextPhoto = playlist[nextIdx]
        let targetPixels = widgetPixelSize

        preloadTask = Task {
            _ = await MemoryImageLoader.shared.loadImage(for: nextPhoto, maxDimension: targetPixels)
        }
    }

    // MARK: - Timers & Settings Reactivity

    private func handleSettingsChanged(oldValue: AppSettings, newValue: AppSettings) {
        if oldValue.isShuffled != newValue.isShuffled || oldValue.skipVideos != newValue.skipVideos {
            rebuildPlaylist(keepCurrentIfPossible: true)
        }
        if oldValue.intervalSeconds != newValue.intervalSeconds || oldValue.isPaused != newValue.isPaused {
            restartSlideshowTimer()
        }
        if oldValue.autoSyncMinutes != newValue.autoSyncMinutes {
            restartAutoSyncTimer()
        }
        if oldValue.autoPauseWhenHidden != newValue.autoPauseWhenHidden {
            if !newValue.autoPauseWhenHidden {
                isAutoPausedByVisibility = false
            } else if let visible = checkWidgetVisible?() {
                updateVisibilityState(isVisibleOnScreen: visible)
            }
        }
        if oldValue.windowPlacement != newValue.windowPlacement ||
            oldValue.isPositionLocked != newValue.isPositionLocked {
            onWindowStyleUpdate?()
        }
    }

    private func restartSlideshowTimer() {
        slideshowTimer?.invalidate()
        slideshowTimer = nil

        guard !settings.isPaused else { return }
        if settings.autoPauseWhenHidden && isAutoPausedByVisibility {
            return
        }
        let interval = max(3.0, settings.intervalSeconds)
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isWidgetVisible, self.playlist.count > 1 else { return }
                if self.settings.autoPauseWhenHidden {
                    let visibleNow = self.checkWidgetVisible?() ?? true
                    if !visibleNow {
                        self.updateVisibilityState(isVisibleOnScreen: false)
                        return
                    }
                }
                self.nextPhoto()
            }
        }
        timer.tolerance = min(interval * 0.15, 5.0)
        slideshowTimer = timer
    }

    private func restartAutoSyncTimer() {
        autoSyncTimer?.invalidate()
        autoSyncTimer = nil

        let minutes = settings.autoSyncMinutes
        guard minutes > 0 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.settings.autoPauseWhenHidden && !(self.checkWidgetVisible?() ?? true) {
                    return
                }
                await self.refreshAllAlbums()
            }
        }
        timer.tolerance = 60.0
        autoSyncTimer = timer
    }
}

enum LoginItemHelper {
    private static let label = "com.local.gphotowidget"

    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func isEnabled() -> Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) {
        if !enabled {
            try? FileManager.default.removeItem(at: plistURL)
            return
        }

        let execPath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? ""
        guard !execPath.isEmpty else { return }

        let dir = plistURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": false
        ]

        if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            try? data.write(to: plistURL)
        }
    }
}
