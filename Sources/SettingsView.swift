import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var state: AppState
    @State private var newAlbumURL = ""
    @State private var newAlbumName = ""
    @State private var isAdding = false
    @State private var feedbackMessage: String?
    @State private var feedbackIsError = false
    @State private var memoryMB: Double = AppState.currentMemoryMB()
    @State private var editingAlbum: AlbumItem?

    private let quickIntervals: [(String, Double)] = [
        ("5s", 5),
        ("10s", 10),
        ("15s", 15),
        ("30s", 30),
        ("1m", 60),
        ("5m", 300)
    ]

    private var appVersionLabel: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.3.0"
        return "v\(ver)"
    }

    var body: some View {
        VStack(spacing: 6) {
            TabView {
                albumsTab
                    .tabItem {
                        Label("Albums", systemImage: "photo.on.rectangle.angled")
                    }

                appearanceTab
                    .tabItem {
                        Label("Slideshow & Display", systemImage: "slider.horizontal.3")
                    }
            }

            Text(appVersionLabel)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .frame(width: 540, height: 485)
        .sheet(item: $editingAlbum) { album in
            EditAlbumSheet(album: album, state: state)
        }
    }

    // MARK: - Albums Tab

    private var albumsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Add Google Photos Shared Album Link")
                    .font(.headline)
                Text("Add as many shared album links as you like. Photos from all active albums are combined and can be shuffled together.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                TextField("https://photos.app.goo.gl/...", text: $newAlbumURL)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addAlbumAction() }

                TextField("Name (optional)", text: $newAlbumName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 125)
                    .onSubmit { addAlbumAction() }

                Button {
                    addAlbumAction()
                } label: {
                    if isAdding {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Add")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isAdding || newAlbumURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let msg = feedbackMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(feedbackIsError ? .red : .green)
            }

            Divider()

            HStack {
                if state.isOrientationFiltered {
                    Text("Albums (\(state.settings.albums.count)) · \(state.totalSyncedPhotos) synced · \(state.totalPhotos) \(state.orientationFilterActiveSummary)")
                        .font(.subheadline.weight(.medium))
                } else {
                    Text("Albums (\(state.settings.albums.count)) · \(state.totalPhotos) active photos")
                        .font(.subheadline.weight(.medium))
                }
                Spacer()
                Button {
                    Task { await state.refreshAllAlbums() }
                } label: {
                    Label(state.isSyncing ? "Syncing..." : "Refresh All", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .disabled(state.isSyncing || state.settings.albums.isEmpty)
            }

            if state.settings.albums.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "link.badge.plus")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text("No album links added yet")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("In Google Photos: open an album → Share → Create link → paste it above.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List {
                    ForEach(state.settings.albums) { album in
                        albumRow(album)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func albumRow(_ album: AlbumItem) -> some View {
        let isCurrentlyPlaying = state.currentPhoto?.albumId == album.id
        let syncStatus = state.syncingAlbumStatus[album.id]

        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { album.isEnabled },
                set: { _ in state.toggleAlbum(id: album.id) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(album.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if isCurrentlyPlaying {
                        Image(systemName: "waveform")
                            .font(.system(size: 10))
                            .foregroundStyle(Color.accentColor)
                            .help("Currently showing on widget")
                    }
                }

                if let syncStatus {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(syncStatus)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if let err = album.lastError {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else {
                    HStack(spacing: 6) {
                        Text("\(album.photoCount) photos")
                        if album.videoCount > 0 {
                            Text("· \(album.videoCount) videos\(state.settings.skipVideos ? " skipped" : "")")
                        }
                        if let synced = album.lastSynced {
                            Text("·")
                            Text("Synced \(synced.formatted(.relative(presentation: .named)))")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                state.playAlbum(id: album.id)
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(isCurrentlyPlaying ? Color.accentColor : Color.primary)
            }
            .buttonStyle(.borderless)
            .help("Jump to this album")

            Button {
                editingAlbum = album
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Edit album name & link")

            Button {
                Task { await state.refreshAlbum(id: album.id) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(syncStatus != nil)
            .help("Refresh this album")

            Button {
                if let url = URL(string: album.url) {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Image(systemName: "safari")
            }
            .buttonStyle(.borderless)
            .help("Open in browser")

            Button(role: .destructive) {
                state.removeAlbum(id: album.id)
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .help("Remove album")
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Jump to Album") { state.playAlbum(id: album.id) }
            Button("Play Only This Album") { state.playOnlyAlbum(id: album.id) }
            Button("Enable All Albums") { state.enableAllAlbums() }
            Divider()
            Button("Edit Name & Link...") { editingAlbum = album }
            Button("Refresh This Album") { Task { await state.refreshAlbum(id: album.id) } }
            Button("Open in Browser") {
                if let url = URL(string: album.url) { NSWorkspace.shared.open(url) }
            }
            Divider()
            Button("Remove Album", role: .destructive) { state.removeAlbum(id: album.id) }
        }
    }

    private func addAlbumAction() {
        let url = newAlbumURL
        let name = newAlbumName
        isAdding = true
        feedbackMessage = nil

        Task {
            let errorMsg = await state.addAlbum(url: url, customName: name)
            isAdding = false
            if let errorMsg {
                feedbackIsError = true
                feedbackMessage = errorMsg
            } else {
                feedbackIsError = false
                feedbackMessage = "Album added and synced!"
                newAlbumURL = ""
                newAlbumName = ""
            }
        }
    }

    // MARK: - Appearance & Slideshow Tab

    private var appearanceTab: some View {
        Form {
            Section("Slideshow") {
                Toggle("Shuffle across all active albums", isOn: $state.settings.isShuffled)
                Toggle("Skip videos (photos only)", isOn: $state.settings.skipVideos)
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Auto-pause when hidden", isOn: $state.settings.autoPauseWhenHidden)
                    Text("Automatically pauses while using fullscreen apps, when covered by other windows, or while the screen is locked/asleep.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Pause in Low Power Mode", isOn: $state.settings.pauseInLowPowerMode)
                    Text("Automatically pauses slideshow and network streaming while macOS Low Power Mode is active.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Slideshow interval:")
                        Spacer()
                        Stepper(
                            "\(Int(state.settings.intervalSeconds)) sec",
                            value: $state.settings.intervalSeconds,
                            in: 3...3600,
                            step: 1
                        )
                    }

                    HStack(spacing: 6) {
                        ForEach(quickIntervals, id: \.1) { item in
                            Button(item.0) {
                                state.settings.intervalSeconds = item.1
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .tint(state.settings.intervalSeconds == item.1 ? .accentColor : nil)
                        }
                    }
                }

                Picker("Auto-check for new photos:", selection: $state.settings.autoSyncMinutes) {
                    Text("Every 5 minutes").tag(5)
                    Text("Every 15 minutes").tag(15)
                    Text("Every 30 minutes").tag(30)
                    Text("Every 1 hour").tag(60)
                    Text("Manual only").tag(0)
                }
            }

            Section("Widget Appearance") {
                Picker("Photo fit mode:", selection: $state.settings.displayMode) {
                    ForEach(DisplayMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }

                Picker("Orientation filter:", selection: $state.settings.orientationFilter) {
                    ForEach(OrientationFilter.allCases) { filter in
                        Text(filter.label).tag(filter)
                    }
                }

                Picker("Widget style:", selection: $state.settings.dimStyle) {
                    ForEach(DimStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }

                Picker("Window placement:", selection: $state.settings.windowPlacement) {
                    ForEach(WindowPlacement.allCases) { place in
                        Text(place.label).tag(place)
                    }
                }

                Picker("Album name badge:", selection: $state.settings.albumBadgeMode) {
                    ForEach(AlbumBadgeMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }

                Toggle("Lock widget position & size", isOn: $state.settings.isPositionLocked)

                VStack(alignment: .leading, spacing: 6) {
                    Text("macOS widget size presets:")
                    HStack(spacing: 6) {
                        // Visible card sizes match native macOS widget grid (+16pt for transparent shadow padding)
                        presetButton("Small", size: CGSize(width: 186, height: 186))
                        presetButton("Medium", size: CGSize(width: 380, height: 186))
                        presetButton("Large", size: CGSize(width: 380, height: 380))
                        presetButton("Portrait", size: CGSize(width: 296, height: 436))
                        presetButton("Wide", size: CGSize(width: 496, height: 296))
                    }
                    Text("Tip: Dragging near screen edges snaps cleanly to macOS widget margins (hold Option to free-drag).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Section("System") {
                Toggle("Launch automatically at login", isOn: Binding(
                    get: { state.launchAtLogin },
                    set: { state.setLaunchAtLogin($0) }
                ))
                HStack {
                    Text("Current memory usage:")
                    Spacer()
                    Text(String(format: "%.1f MB", memoryMB))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Button {
                        memoryMB = AppState.currentMemoryMB()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh RAM usage")
                }
                .onAppear {
                    memoryMB = AppState.currentMemoryMB()
                }
            }
        }
        .formStyle(.grouped)
    }

    private func presetButton(_ title: String, size: CGSize) -> some View {
        Button(title) {
            state.onResizePreset?(size)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

private struct EditAlbumSheet: View {
    let album: AlbumItem
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var url: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(album: AlbumItem, state: AppState) {
        self.album = album
        self.state = state
        _name = State(initialValue: album.name)
        _url = State(initialValue: album.url)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Album")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Album Name (optional — leave blank for auto-detect)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Album name", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Google Photos Shared Album Link")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("https://photos.app.goo.gl/...", text: $url)
                    .textFieldStyle(.roundedBorder)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    save()
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Save")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        Task {
            let err = await state.updateAlbum(id: album.id, newURL: url, newName: name)
            isSaving = false
            if let err {
                errorMessage = err
            } else {
                dismiss()
            }
        }
    }
}
