import AppKit
import SwiftUI

struct WidgetView: View {
    @ObservedObject var state: AppState
    @State private var isHovered = false

    var body: some View {
        GeometryReader { geo in
            let radius = CGFloat(state.settings.cornerRadius)
            let isMonochrome = !state.isDesktopActive && !isHovered && state.settings.dimStyle == .monochrome

            ZStack {
                if isMonochrome {
                    VisualEffectBlur(material: .underWindowBackground, blendingMode: .behindWindow)
                }

                if let image = state.currentImage, let photo = state.currentPhoto {
                    photoContent(image: image, photo: photo, size: geo.size)
                        .id(photo.id)
                        .transition(.opacity)
                        .saturation(isMonochrome ? 0.0 : 1.0)
                        .contrast(isMonochrome ? 0.94 : 1.0)
                        .opacity(isMonochrome ? 0.88 : 1.0)
                        .animation(.easeInOut(duration: 0.28), value: isMonochrome)
                } else if state.isSyncing || state.isLoadingImage {
                    loadingStateView
                } else {
                    emptyStateView
                }

                // Hover HUD overlay (subtle macOS widget controls)
                if isHovered && state.currentPhoto != nil {
                    hoverControlsOverlay
                        .transition(.opacity.animation(.easeInOut(duration: 0.18)))
                } else if state.settings.albumBadgeMode == .always, let photo = state.currentPhoto, state.currentImage != nil {
                    passiveAlbumBadge(photo: photo)
                        .opacity(isMonochrome ? 0.72 : 1.0)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                ZStack {
                    // Subtle outer dark hairline for crisp separation on light wallpapers
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(Color.black.opacity(0.22), lineWidth: 0.5)
                    // Liquid Glass inner specular rim highlight
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .inset(by: 0.5)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(isMonochrome ? 0.28 : 0.42),
                                    Color.white.opacity(0.14),
                                    Color.white.opacity(0.06)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                }
            )
            .animation(.easeInOut(duration: 0.65), value: state.currentPhoto?.id)
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.18)) {
                    isHovered = hovering
                }
            }
            .onChange(of: geo.size) { _, newSize in
                state.updateWidgetPixelSize(
                    width: newSize.width,
                    height: newSize.height,
                    backingScale: state.currentBackingScale
                )
            }
            .onAppear {
                state.updateWidgetPixelSize(
                    width: geo.size.width,
                    height: geo.size.height,
                    backingScale: state.currentBackingScale
                )
            }
            .contextMenu {
                Button("Next Photo") { state.nextPhoto() }
                Button("Previous Photo") { state.previousPhoto() }
                Button(state.settings.isPaused ? "Resume Slideshow" : "Pause Slideshow") {
                    state.togglePause()
                }
                if !state.settings.albums.isEmpty {
                    Menu("Jump to Album") {
                        ForEach(state.settings.albums) { album in
                            Button {
                                state.playAlbum(id: album.id)
                            } label: {
                                if state.currentPhoto?.albumId == album.id {
                                    Label(album.displayName, systemImage: "checkmark")
                                } else {
                                    Text(album.displayName)
                                }
                            }
                        }
                    }
                }
                Divider()
                Menu("Widget Size") {
                    Button("Small (170×170)") { state.onResizePreset?(CGSize(width: 186, height: 186)) }
                    Button("Medium (364×170)") { state.onResizePreset?(CGSize(width: 380, height: 186)) }
                    Button("Large (364×364)") { state.onResizePreset?(CGSize(width: 380, height: 380)) }
                    Divider()
                    Button("Portrait (280×420)") { state.onResizePreset?(CGSize(width: 296, height: 436)) }
                    Button("Wide (480×280)") { state.onResizePreset?(CGSize(width: 496, height: 296)) }
                }
                if state.currentImage != nil {
                    Divider()
                    Button("Copy Photo") { state.copyCurrentPhotoToClipboard() }
                    Button("Save Full-Res Photo...") { state.saveCurrentPhotoToDisk() }
                    Button("Open Album in Browser") { state.openCurrentAlbumInBrowser() }
                }
                Divider()
                Toggle("Shuffle", isOn: Binding(
                    get: { state.settings.isShuffled },
                    set: { state.settings.isShuffled = $0 }
                ))
                Toggle("Skip Videos (Photos Only)", isOn: Binding(
                    get: { state.settings.skipVideos },
                    set: { state.settings.skipVideos = $0 }
                ))
                Toggle("Lock Position", isOn: Binding(
                    get: { state.settings.isPositionLocked },
                    set: { state.settings.isPositionLocked = $0 }
                ))
                Button("Refresh Albums Now") {
                    Task { await state.refreshAllAlbums() }
                }
                Divider()
                Button("Settings & Albums...") {
                    state.onOpenSettings?()
                }
            }
        }
        .padding(8) // Leaves room for window shadow without clipping
    }

    @ViewBuilder
    private func photoContent(image: NSImage, photo: PhotoItem, size: CGSize) -> some View {
        switch state.settings.displayMode {
        case .fill:
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size.width, height: size.height)
                .clipped()
        case .fit:
            ZStack {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size.width, height: size.height)
                    .blur(radius: 22)
                    .scaleEffect(1.12)
                    .overlay(Color.black.opacity(0.28))
                    .clipped()
                    .drawingGroup()

                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size.width, height: size.height)
            }
        }
    }

    private func passiveAlbumBadge(photo: PhotoItem) -> some View {
        VStack {
            Spacer()
            HStack {
                Text(photo.albumName)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.55), radius: 3, x: 0, y: 1)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
            .padding(.top, 26)
            .background(
                LinearGradient(
                    colors: [Color.clear, Color.black.opacity(0.45)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .allowsHitTesting(false)
    }

    private var hoverControlsOverlay: some View {
        VStack {
            HStack {
                if state.isSyncing {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .padding(6)
                        .background(.ultraThinMaterial, in: Circle())
                }
                Spacer()
                Button {
                    state.onOpenSettings?()
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.black.opacity(0.45), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Settings & Albums")
            }
            .padding(10)

            Spacer()

            HStack(spacing: 8) {
                if let photo = state.currentPhoto, state.settings.albumBadgeMode != .hidden {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(photo.albumName)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(state.currentIndex + 1) / \(state.totalPhotos)")
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                } else if state.currentPhoto != nil {
                    Text("\(state.currentIndex + 1) / \(state.totalPhotos)")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.85))
                }

                Spacer()

                HStack(spacing: 4) {
                    controlButton(systemName: "chevron.left", help: "Previous") {
                        state.previousPhoto()
                    }
                    controlButton(
                        systemName: state.settings.isPaused ? "play.fill" : "pause.fill",
                        help: state.settings.isPaused ? "Resume" : "Pause"
                    ) {
                        state.togglePause()
                    }
                    controlButton(systemName: "chevron.right", help: "Next") {
                        state.nextPhoto()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                LinearGradient(
                    colors: [Color.clear, Color.black.opacity(0.65)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }

    private func controlButton(systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(Color.white.opacity(0.18), in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var loadingStateView: some View {
        ZStack {
            VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.regular)
                Text("Loading album photos...")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyStateView: some View {
        ZStack {
            VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
            VStack(spacing: 10) {
                Image(systemName: "photo.stack.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)

                Text(state.settings.albums.isEmpty ? "No Albums Yet" : "No Active Photos")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))

                Text("Paste one or more Google Photos shared album links to start your slideshow.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)

                Button {
                    state.onOpenSettings?()
                } label: {
                    Label("Add Album Link", systemImage: "plus.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.top, 2)
            }
            .padding(16)
        }
    }
}

struct VisualEffectBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}
