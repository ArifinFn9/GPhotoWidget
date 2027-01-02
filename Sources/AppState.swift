import AppKit
import Combine
import Darwin
import Foundation
import Network

@MainActor
final class AppState: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            SettingsStore.save(settings)
            handleSettingsChanged(oldValue: oldValue, newValue: settings)
        }
    }

    private(set) var photosByAlbum: [UUID: [PhotoItem]] = [:]
    @Published private(set) var playlist: [PhotoItem] = []
    @Published private(set) var currentIndex: Int = 0
    @Published private(set) var currentImage: NSImage?
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var syncingAlbumStatus: [UUID: String] = [:]
    @Published private(set) var isLoadingImage: Bool = false
    @Published private(set) var isAutoPausedByVisibility: Bool = false
    @Published private(set) var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published private(set) var isOnline: Bool = true
    @Published var isDesktopActive: Bool = true
    @Published var isWidgetVisible: Bool = true
    @Published var launchAtLogin: Bool = false

    var onWindowStyleUpdate: (() -> Void)?
    var onResizePreset: ((CGSize) -> Void)?
    var onOpenSettings: (() -> Void)?
    var checkWidgetVisible: (() -> Bool)?

    private var slideshowTimer: Timer?
    private var autoSyncTimer: Timer?
    private var playbackSaveTimer: Timer?
    private var imageLoadTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?
    private var widgetPixelSize = CGSize(width: 480, height: 480)
    private(set) var currentBackingScale: CGFloat = 1.0
    private var lastWidgetOrientationBucket: Int = 0 // -1 portrait, 0 square, 1 landscape
    private var lastPhotoChangeDate: Date = Date()
    private var lastAutoSyncDate: Date = Date()
    private var lastAutoHealDate: Date = .distantPast
    private var consecutiveLoadFailures: Int = 0
    private var pendingRefreshWhenOnline: Bool = false
    private var playbackStateDirty: Bool = false
    private var restoredPlaybackState: PlaybackState?

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.local.gphotowidget.network")

    init() {
        self.settings = SettingsStore.load()
        self.launchAtLogin = LoginItemHelper.isEnabled()
        self.restoredPlaybackState = PlaybackStateStore.load()

        // Load lightweight URL index + saved playback position immediately (<1s startup)
        let cachedIndex = PhotoIndexCache.load()
        if !cachedIndex.isEmpty {
            let validIDs = Set(settings.albums.map(\.id))
            self.photosByAlbum = cachedIndex.filter { validIDs.contains($0.key) }
            syncPlaylistPreservingProgress(forceReshuffle: false)
        }

        setupNetworkMonitor()
        setupLowPowerObserver()
        restartSlideshowTimer()
        restartAutoSyncTimer()

        if !settings.albums.isEmpty {
            Task {
                // Brief grace delay on boot/launch so NWPathMonitor reports initial Wi-Fi state
                try? await Task.sleep(nanoseconds: 400_000_000)
                if self.isOnline {
                    await self.refreshAllAlbums()
                } else {
                    self.pendingRefreshWhenOnline = true
                }
            }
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

    /// Total eligible photos across enabled albums BEFORE orientation filtering (for transparent UI feedback).
    var totalSyncedPhotos: Int {
        var seen = Set<String>()
        var count = 0
        for album in settings.albums where album.isEnabled {
            for photo in (photosByAlbum[album.id] ?? []) {
                if settings.skipVideos && photo.isVideo { continue }
                if seen.insert(photo.stableKey).inserted {
                    count += 1
                }
            }
        }
        return count
    }

    var isOrientationFiltered: Bool {
        settings.orientationFilter != .all && totalPhotos > 0 && totalPhotos < totalSyncedPhotos
    }

    var orientationFilterActiveSummary: String {
        switch settings.orientationFilter {
        case .all: return ""
        case .portraitOnly: return "portrait"
        case .landscapeOnly: return "landscape"
        case .matchWidget:
            let bucket = orientationBucket(for: widgetPixelSize)
            if bucket == -1 { return "portrait" }
            if bucket == 1 { return "landscape" }
            return "all"
        }
    }

    var isEffectivelyAutoPaused: Bool {
        (settings.autoPauseWhenHidden && isAutoPausedByVisibility) ||
        (settings.pauseInLowPowerMode && isLowPowerMode)
    }

    func updateWidgetPixelSize(width: CGFloat, height: CGFloat, backingScale: CGFloat) {
        let scale = max(backingScale, 1.0)
        currentBackingScale = scale
        let pw = max(240, min(width * scale, 1920))
        let ph = max(240, min(height * scale, 1920))
        let newSize = CGSize(width: pw, height: ph)
        let changedSignificantly = abs(newSize.width - widgetPixelSize.width) > 60 ||
            abs(newSize.height - widgetPixelSize.height) > 60
        widgetPixelSize = newSize

        let newBucket = orientationBucket(for: newSize)
        if newBucket != lastWidgetOrientationBucket {
            lastWidgetOrientationBucket = newBucket
            if settings.orientationFilter == .matchWidget && !photosByAlbum.isEmpty {
                syncPlaylistPreservingProgress(forceReshuffle: false)
                return
            }
        }

        if changedSignificantly && currentPhoto != nil && !isEffectivelyAutoPaused {
            loadCurrentImage()
        }
    }

    private func orientationBucket(for size: CGSize) -> Int {
        guard size.height > 0 else { return 0 }
        let aspect = size.width / size.height
        if aspect < 0.85 { return -1 } // Portrait
        if aspect > 1.18 { return 1 }  // Landscape
        return 0 // Square
    }

    private func matchesOrientationFilter(_ photo: PhotoItem) -> Bool {
        guard photo.width > 0, photo.height > 0 else { return true }
        let ratio = Double(photo.width) / Double(photo.height)
        switch settings.orientationFilter {
        case .all:
            return true
        case .portraitOnly:
            return ratio <= 1.05
        case .landscapeOnly:
            return ratio >= 0.95
        case .matchWidget:
            let bucket = orientationBucket(for: widgetPixelSize)
            if bucket == -1 { return ratio <= 1.05 } // Portrait widget
            if bucket == 1 { return ratio >= 0.95 }  // Landscape widget
            return true // Square widget accepts all
        }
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

    // MARK: - Network & Low Power Observers

    private func setupNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let onlineNow = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasOffline = !self.isOnline
                self.isOnline = onlineNow
                if onlineNow {
                    self.consecutiveLoadFailures = 0
                    if self.currentImage == nil && !self.playlist.isEmpty && !self.isEffectivelyAutoPaused {
                        self.loadCurrentImage()
                    }
                    if (wasOffline || self.pendingRefreshWhenOnline) && !self.settings.albums.isEmpty && !self.isSyncing {
                        self.pendingRefreshWhenOnline = false
                        await self.refreshAllAlbums()
                    }
                }
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func setupLowPowerObserver() {
        NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                self.isLowPowerMode = lowPower
                self.handleAutoPauseStateChange()
            }
        }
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
        syncPlaylistPreservingProgress(forceReshuffle: false)
    }

    func toggleAlbum(id: UUID) {
        guard let idx = settings.albums.firstIndex(where: { $0.id == id }) else { return }
        settings.albums[idx].isEnabled.toggle()
        if settings.albums[idx].isEnabled && (photosByAlbum[id]?.isEmpty ?? true) {
            Task { await refreshAlbum(id: id) }
        } else {
            syncPlaylistPreservingProgress(forceReshuffle: false)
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
                    mediaID: $0.mediaID,
                    baseURL: $0.baseURL,
                    albumId: $0.albumId,
                    albumName: resolved,
                    width: $0.width,
                    height: $0.height,
                    isVideo: $0.isVideo
                )
            }
            PhotoIndexCache.save(photosByAlbum)
            syncPlaylistPreservingProgress(forceReshuffle: false)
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
                    mediaID: $0.mediaID,
                    baseURL: $0.baseURL,
                    albumId: $0.albumId,
                    albumName: resolved,
                    width: $0.width,
                    height: $0.height,
                    isVideo: $0.isVideo
                )
            }
            PhotoIndexCache.save(photosByAlbum)
            syncPlaylistPreservingProgress(forceReshuffle: false)
        }
        return nil
    }

    func refreshAllAlbums() async {
        let enabledIDs = settings.albums.filter(\.isEnabled).map(\.id)
        guard !enabledIDs.isEmpty else {
            syncPlaylistPreservingProgress(forceReshuffle: false)
            return
        }
        guard isOnline else {
            pendingRefreshWhenOnline = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        for (index, id) in enabledIDs.enumerated() {
            guard isOnline else {
                pendingRefreshWhenOnline = true
                break
            }
            await refreshAlbum(id: id, manageSyncFlag: false)
            if index + 1 < enabledIDs.count {
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
        }
        lastAutoSyncDate = Date()
    }

    func refreshAlbum(id: UUID, manageSyncFlag: Bool = true) async {
        guard let album = settings.albums.first(where: { $0.id == id }) else { return }
        if !isOnline {
            pendingRefreshWhenOnline = true
            return
        }
        if manageSyncFlag { isSyncing = true }
        syncingAlbumStatus[id] = "Syncing..."
        defer {
            syncingAlbumStatus.removeValue(forKey: id)
            if manageSyncFlag { isSyncing = false }
        }

        do {
            let result = try await GooglePhotosFetcher.shared.fetchAlbum(urlString: album.url) { [weak self] progressMsg in
                Task { @MainActor [weak self] in
                    self?.syncingAlbumStatus[id] = progressMsg
                }
            }
            guard let idx = settings.albums.firstIndex(where: { $0.id == id }) else { return }
            if settings.albums[idx].name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let autoTitle = result.albumTitle {
                settings.albums[idx].name = autoTitle
            }
            let displayName = settings.albums[idx].displayName
            var items = result.photos.map {
                PhotoItem(
                    id: $0.baseURL,
                    mediaID: $0.mediaID,
                    baseURL: $0.baseURL,
                    albumId: id,
                    albumName: displayName,
                    width: $0.width,
                    height: $0.height,
                    isVideo: $0.isVideo
                )
            }

            // Anti-downgrade protection: never wipe a larger cached album if a partial DOM fallback returned fewer items
            if result.isPartialFallback, let existing = photosByAlbum[id], existing.count > items.count {
                var merged: [PhotoItem] = []
                var seenKeys = Set<String>()
                for item in items {
                    if seenKeys.insert(item.stableKey).inserted { merged.append(item) }
                }
                for old in existing {
                    if seenKeys.insert(old.stableKey).inserted {
                        merged.append(PhotoItem(
                            id: old.id,
                            mediaID: old.mediaID,
                            baseURL: old.baseURL,
                            albumId: id,
                            albumName: displayName,
                            width: old.width,
                            height: old.height,
                            isVideo: old.isVideo
                        ))
                    }
                }
                items = merged
            }

            let videoCount = items.filter(\.isVideo).count
            let photoOnlyCount = items.count - videoCount

            photosByAlbum[id] = items
            PhotoIndexCache.save(photosByAlbum)
            settings.albums[idx].photoCount = photoOnlyCount
            settings.albums[idx].videoCount = videoCount
            settings.albums[idx].expectedItemCount = result.expectedTotalCount
            settings.albums[idx].lastSynced = Date()
            settings.albums[idx].lastError = nil
            syncPlaylistPreservingProgress(forceReshuffle: false)
        } catch {
            if !isOnline {
                pendingRefreshWhenOnline = true
                return
            }
            if let idx = settings.albums.firstIndex(where: { $0.id == id }) {
                settings.albums[idx].lastError = error.localizedDescription
            }
        }
    }

    // MARK: - Playlist Diff-Sync & Resume State

    /// Updates the active playlist while preserving your exact playback position across restarts
    /// and background album syncs (inserting new photos into the unseen portion of the queue).
    func syncPlaylistPreservingProgress(forceReshuffle: Bool) {
        let activePhotoIDBefore = currentPhoto?.id ?? restoredPlaybackState?.currentPhotoID
        let savedIndexFallback = playlist.isEmpty ? (restoredPlaybackState?.currentIndex ?? 0) : currentIndex

        var seen = Set<String>()
        var allCandidates: [PhotoItem] = []

        for album in settings.albums where album.isEnabled {
            for photo in (photosByAlbum[album.id] ?? []) {
                if settings.skipVideos && photo.isVideo {
                    continue
                }
                if seen.insert(photo.id).inserted {
                    allCandidates.append(photo)
                }
            }
        }

        // Apply orientation filter with smart fallback to all photos if no photos match
        let filteredCandidates = allCandidates.filter { matchesOrientationFilter($0) }
        let sequential = filteredCandidates.isEmpty ? allCandidates : filteredCandidates
        var byID: [String: PhotoItem] = [:]
        var byMediaID: [String: PhotoItem] = [:]
        for item in sequential {
            byID[item.id] = item
            if let mid = item.mediaID { byMediaID[mid] = item }
        }

        if sequential.isEmpty {
            playlist = []
            currentIndex = 0
            currentImage = nil
            scheduleSavePlaybackState()
            return
        }

        let updatedList: [PhotoItem]

        if !settings.isShuffled {
            updatedList = sequential
        } else if forceReshuffle {
            var shuffled = sequential
            shuffled.shuffle()
            updatedList = shuffled
        } else {
            // Pick the existing shuffled order (in-memory playlist or restored saved order)
            let priorOrderIDs: [String]
            if !playlist.isEmpty {
                priorOrderIDs = playlist.map(\.id)
            } else if let restored = restoredPlaybackState, restored.isShuffled, !restored.playlistOrder.isEmpty {
                priorOrderIDs = restored.playlistOrder
            } else {
                priorOrderIDs = []
            }

            if priorOrderIDs.isEmpty {
                var shuffled = sequential
                shuffled.shuffle()
                updatedList = shuffled
            } else {
                // Diff-sync: retain still-existing photos in their exact shuffled order,
                // then splice newly added photos randomly into the remaining unseen queue.
                var kept: [PhotoItem] = []
                var keptKeys = Set<String>()
                for id in priorOrderIDs {
                    if let item = byID[id] ?? byMediaID[id], keptKeys.insert(item.stableKey).inserted {
                        kept.append(item)
                    }
                }

                var newlyAdded = sequential.filter { !keptKeys.contains($0.stableKey) }
                if !newlyAdded.isEmpty {
                    newlyAdded.shuffle()
                    let anchorIdx: Int = {
                        if let activeID = activePhotoIDBefore, let idx = kept.firstIndex(where: { $0.id == activeID }) {
                            return idx
                        }
                        return min(max(0, savedIndexFallback), kept.count)
                    }()
                    let insertStart = min(anchorIdx + 1, kept.count)
                    for newPhoto in newlyAdded {
                        let pos = Int.random(in: insertStart...kept.count)
                        kept.insert(newPhoto, at: pos)
                    }
                }
                updatedList = kept
            }
        }

        playlist = updatedList
        restoredPlaybackState = nil // Consumed cleanly

        if !forceReshuffle, let prevID = activePhotoIDBefore, let newIdx = updatedList.firstIndex(where: { $0.id == prevID }) {
            currentIndex = newIdx
            if currentImage == nil {
                loadCurrentImage()
            } else if !isEffectivelyAutoPaused {
                preloadNextImage()
            }
        } else if !forceReshuffle && savedIndexFallback > 0 {
            currentIndex = min(savedIndexFallback, updatedList.count - 1)
            loadCurrentImage()
        } else {
            currentIndex = 0
            loadCurrentImage()
        }

        scheduleSavePlaybackState()
    }

    func reshuffleNow() {
        guard settings.isShuffled, playlist.count > 1 else { return }
        syncPlaylistPreservingProgress(forceReshuffle: true)
    }

    /// Jumps straight to the first photo of the specified album while keeping all other albums active.
    func playAlbum(id: UUID) {
        guard let albumIdx = settings.albums.firstIndex(where: { $0.id == id }) else { return }
        if !settings.albums[albumIdx].isEnabled {
            settings.albums[albumIdx].isEnabled = true
        }

        if photosByAlbum[id]?.isEmpty ?? true {
            Task {
                await refreshAlbum(id: id)
                jumpToAlbumInCurrentPlaylist(id: id)
            }
            return
        }

        syncPlaylistPreservingProgress(forceReshuffle: false)
        jumpToAlbumInCurrentPlaylist(id: id)
    }

    /// Focuses playback exclusively on one album (shortcut via album row context menu).
    func playOnlyAlbum(id: UUID) {
        for i in settings.albums.indices {
            settings.albums[i].isEnabled = (settings.albums[i].id == id)
        }
        if photosByAlbum[id]?.isEmpty ?? true {
            Task {
                await refreshAlbum(id: id)
                jumpToAlbumInCurrentPlaylist(id: id)
            }
        } else {
            syncPlaylistPreservingProgress(forceReshuffle: false)
            jumpToAlbumInCurrentPlaylist(id: id)
        }
    }

    /// Re-enables every album in one click.
    func enableAllAlbums() {
        var needsFetch: [UUID] = []
        for i in settings.albums.indices {
            if !settings.albums[i].isEnabled {
                settings.albums[i].isEnabled = true
            }
            if photosByAlbum[settings.albums[i].id]?.isEmpty ?? true {
                needsFetch.append(settings.albums[i].id)
            }
        }
        syncPlaylistPreservingProgress(forceReshuffle: false)
        if !needsFetch.isEmpty {
            Task {
                for id in needsFetch {
                    await refreshAlbum(id: id)
                }
            }
        }
    }

    private func jumpToAlbumInCurrentPlaylist(id: UUID) {
        guard let targetIdx = playlist.firstIndex(where: { $0.albumId == id }) else { return }
        currentIndex = targetIdx
        lastPhotoChangeDate = Date()
        loadCurrentImage()
        restartSlideshowTimer()
        scheduleSavePlaybackState()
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
        scheduleSavePlaybackState()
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
        scheduleSavePlaybackState()
    }

    /// SSD-friendly debounced persistence (coalesces writes to at most once every 30s during normal playback).
    private func scheduleSavePlaybackState() {
        playbackStateDirty = true
        guard playbackSaveTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.flushPlaybackStateNow()
            }
        }
        timer.tolerance = 5.0
        playbackSaveTimer = timer
    }

    /// Immediately writes playback position to disk (called on Quit, Sleep, or debounced timer).
    func flushPlaybackStateNow() {
        playbackSaveTimer?.invalidate()
        playbackSaveTimer = nil
        guard playbackStateDirty else { return }
        playbackStateDirty = false

        let snapshot = PlaybackState(
            isShuffled: settings.isShuffled,
            playlistOrder: settings.isShuffled ? playlist.map(\.id) : [],
            currentPhotoID: currentPhoto?.id,
            currentIndex: currentIndex
        )
        PlaybackStateStore.save(snapshot)
    }

    /// Called by AppDelegate when desktop occlusion, Space, fullscreen, or sleep/lock state changes.
    func updateVisibilityState(isVisibleOnScreen: Bool) {
        guard settings.autoPauseWhenHidden else {
            if isAutoPausedByVisibility {
                isAutoPausedByVisibility = false
                handleAutoPauseStateChange()
            }
            return
        }

        let wasAutoPaused = isEffectivelyAutoPaused
        isAutoPausedByVisibility = !isVisibleOnScreen
        handleAutoPauseStateChange(wasAutoPaused: wasAutoPaused)
    }

    private func handleAutoPauseStateChange(wasAutoPaused: Bool? = nil) {
        let nowPaused = isEffectivelyAutoPaused

        if nowPaused {
            // Suspend timer, cancel preloads, and trim preloaded RAM cache -> 0 CPU wakeups & leaner idle RAM
            slideshowTimer?.invalidate()
            slideshowTimer = nil
            preloadTask?.cancel()
            preloadTask = nil
            MemoryImageLoader.shared.trimForBackground()
            flushPlaybackStateNow()
            return
        }

        let cameBackFromPause = wasAutoPaused ?? (slideshowTimer == nil)
        if cameBackFromPause {
            let elapsed = Date().timeIntervalSince(lastPhotoChangeDate)
            if !settings.isPaused && isWidgetVisible && playlist.count > 1 && elapsed >= max(3.0, settings.intervalSeconds) {
                nextPhoto()
            } else {
                restartSlideshowTimer()
                if currentImage == nil && !playlist.isEmpty {
                    loadCurrentImage()
                }
            }
            if settings.autoSyncMinutes > 0 && !isSyncing && isOnline {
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

    func copyCurrentPhotoToClipboard() {
        guard let image = currentImage else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([image])
    }

    func openCurrentAlbumInBrowser() {
        guard let photo = currentPhoto,
              let album = settings.albums.first(where: { $0.id == photo.albumId }),
              let url = URL(string: album.url) else { return }
        NSWorkspace.shared.open(url)
    }

    func saveCurrentPhotoToDisk() {
        guard let photo = currentPhoto else { return }
        let panel = NSSavePanel()
        panel.title = "Save Photo"
        let safeAlbum = photo.albumName
            .components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(safeAlbum.isEmpty ? "GPhotoWidget" : safeAlbum)-\(currentIndex + 1).jpg"
        panel.canCreateDirectories = true

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        // Download full high-res image (=s0) directly to chosen file
        let cleanBase = PhotoItem.stripSizeSuffix(from: photo.baseURL)
        guard let fullURL = URL(string: "\(cleanBase)=s0") else { return }

        Task.detached(priority: .userInitiated) {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            let session = URLSession(configuration: config)
            if let (data, response) = try? await session.data(from: fullURL),
               (response as? HTTPURLResponse)?.statusCode ?? 500 < 400 {
                try? data.write(to: destURL, options: .atomic)
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        LoginItemHelper.setEnabled(enabled)
        launchAtLogin = LoginItemHelper.isEnabled()
    }

    // MARK: - Image Streaming (RAM-only, aspect-aware)

    private func loadCurrentImage() {
        imageLoadTask?.cancel()
        guard let photo = currentPhoto else {
            currentImage = nil
            return
        }
        guard isOnline else { return }

        let targetSize = widgetPixelSize
        let cropToFill = (settings.displayMode == .fill)
        isLoadingImage = (currentImage == nil)

        imageLoadTask = Task { [weak self] in
            guard let self else { return }
            var image = await MemoryImageLoader.shared.loadImage(
                for: photo,
                targetPixelSize: targetSize,
                cropToFill: cropToFill
            )
            // 1x fast retry (0.6s) before skipping in case of a brief Wi-Fi blip
            if image == nil && !Task.isCancelled && self.isOnline {
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled else { return }
                image = await MemoryImageLoader.shared.loadImage(
                    for: photo,
                    targetPixelSize: targetSize,
                    cropToFill: cropToFill
                )
            }
            guard !Task.isCancelled else { return }
            if let image {
                self.consecutiveLoadFailures = 0
                self.currentImage = image
                self.isLoadingImage = false
                if !self.isEffectivelyAutoPaused {
                    self.preloadNextImage()
                }
            } else {
                self.isLoadingImage = false
                self.consecutiveLoadFailures += 1

                // Self-healing cache: if 3 consecutive photos fail while online (e.g., rotated Google URLs),
                // automatically refresh albums once in the background (10-minute cooldown).
                if self.isOnline && self.consecutiveLoadFailures >= 3 && !self.isSyncing {
                    let sinceLastHeal = Date().timeIntervalSince(self.lastAutoHealDate)
                    if sinceLastHeal >= 600 {
                        self.lastAutoHealDate = Date()
                        Task { [weak self] in
                            await self?.refreshAllAlbums()
                        }
                    }
                }

                let maxSkips = min(5, self.playlist.count - 1)
                if self.isOnline && self.playlist.count > 1 && self.consecutiveLoadFailures <= maxSkips {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return }
                    self.nextPhoto()
                }
            }
        }
    }

    private func preloadNextImage() {
        preloadTask?.cancel()
        guard playlist.count > 1, isOnline, !isEffectivelyAutoPaused else { return }
        let nextIdx = (currentIndex + 1) % playlist.count
        let nextPhoto = playlist[nextIdx]
        let targetSize = widgetPixelSize
        let cropToFill = (settings.displayMode == .fill)

        preloadTask = Task {
            _ = await MemoryImageLoader.shared.loadImage(
                for: nextPhoto,
                targetPixelSize: targetSize,
                cropToFill: cropToFill
            )
        }
    }

    // MARK: - Timers & Settings Reactivity

    private func handleSettingsChanged(oldValue: AppSettings, newValue: AppSettings) {
        if oldValue.isShuffled != newValue.isShuffled {
            syncPlaylistPreservingProgress(forceReshuffle: newValue.isShuffled)
        } else if oldValue.skipVideos != newValue.skipVideos ||
            oldValue.orientationFilter != newValue.orientationFilter {
            syncPlaylistPreservingProgress(forceReshuffle: false)
        }
        if oldValue.displayMode != newValue.displayMode && currentPhoto != nil {
            loadCurrentImage()
        }
        if oldValue.intervalSeconds != newValue.intervalSeconds || oldValue.isPaused != newValue.isPaused {
            restartSlideshowTimer()
        }
        if oldValue.autoSyncMinutes != newValue.autoSyncMinutes {
            restartAutoSyncTimer()
        }
        if oldValue.autoPauseWhenHidden != newValue.autoPauseWhenHidden ||
            oldValue.pauseInLowPowerMode != newValue.pauseInLowPowerMode {
            if !newValue.autoPauseWhenHidden {
                isAutoPausedByVisibility = false
            } else if let visible = checkWidgetVisible?() {
                isAutoPausedByVisibility = !visible
            }
            handleAutoPauseStateChange()
        }
        if oldValue.windowPlacement != newValue.windowPlacement ||
            oldValue.isPositionLocked != newValue.isPositionLocked {
            onWindowStyleUpdate?()
        }
    }

    private func restartSlideshowTimer() {
        slideshowTimer?.invalidate()
        slideshowTimer = nil

        guard !settings.isPaused, !isEffectivelyAutoPaused else { return }
        let interval = max(3.0, settings.intervalSeconds)
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isWidgetVisible, self.playlist.count > 1 else { return }
                if self.isEffectivelyAutoPaused {
                    self.slideshowTimer?.invalidate()
                    self.slideshowTimer = nil
                    return
                }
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
                if self.isEffectivelyAutoPaused { return }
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
