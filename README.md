# GPhotoWidget

A lightweight, native macOS desktop widget app (built with Swift & SwiftUI) that displays a photo slideshow directly from **Google Photos Shared Albums** — with **no Google login required** and **zero local photo downloads** to your Mac's SSD.

<p align="center">
  <img src="assets/preview-albums.jpg" alt="GPhotoWidget Desktop Widget & Album Manager" width="49%" />
  <img src="assets/preview-settings.jpg" alt="GPhotoWidget Slideshow & Display Settings" width="49%" />
</p>

## Features

- **Multiple Shared Albums & Full Pagination:** Add as many `https://photos.app.goo.gl/...` shared album links as you want, toggle each album on/off, edit names or links anytime, and sync full multi-page albums via structured JSON parsing + automatic pagination.
- **Jump to Album & Cross-Album Shuffle:** Combine photos from all enabled albums with an optional **Shuffle** switch, jump straight to any album via the **Play (`▶`)** button or **Jump to Album** menu, or right-click an album row to play it exclusively.
- **Skip Videos & Smart Orientation Filter:** Automatically detects standalone videos (without skipping Android Motion Photos) and optionally filters photos to match your widget's Portrait or Wide shape.
- **Native macOS Desktop Widget Feel:** Borderless rounded frame with Liquid Glass specular rim, **Automatic (Monochrome)** vibrancy style when working in other apps, exact native macOS grid presets (**Small / Medium / Large** + **Portrait / Wide**) accessible from right-click, magnetic screen-edge snapping, clean **Hover Only** album badge, and **Copy / Save Full-Res Photo** actions.
- **Resume Playback, Diff-Sync & Self-Healing Cache:** Remembers your exact photo position and shuffled queue across restarts (~30 KB JSON state), splices new photos into the unseen queue, protects against partial sync overwrites, and auto-heals expired URLs when online.
- **Pure RAM Streaming (0 MB Photo Storage):** Requests photos matched to your widget's exact screen scale & aspect ratio (native `1×` or Retina `2×`), decodes off the main thread into a lean 3-photo in-memory cache (~10 MB decoded RAM cap), releases Settings views when closed, and starts up in <1 second.
- **Smart Auto-Pause & Wi-Fi Aware:** Suspends timers and preloading completely when hidden, fullscreen, asleep, or in **Low Power Mode** (0 idle CPU wakeups & 0 KB traffic), and waits silently for Wi-Fi after boot/wake via `NWPathMonitor`.
- **Auto-Sync & Launch at Login:** Periodically checks shared albums for new photos added from your phone (every 5 min – 1 hour, or manual) and supports launching automatically at login.

## Requirements

- macOS 14 (Sonoma) or newer (Universal Binary: native on both Apple Silicon M1–M4 and Intel Macs)
- Xcode Command Line Tools (`xcode-select --install`) if building from source

## Download

Download `GPhotoWidget-v1.3.0-macOS-Universal.zip` from the [Releases](https://github.com/ArifinFn9/GPhotoWidget/releases) page, unzip it, and move **GPhotoWidget.app** into your **Applications** folder.

> Because the app is locally ad-hoc signed, right-click `GPhotoWidget.app` → **Open** on first launch (or allow it in *System Settings → Privacy & Security*).

## Build from Source

```bash
git clone https://github.com/ArifinFn9/GPhotoWidget.git
cd GPhotoWidget
chmod +x build.sh
./build.sh
```

The compiled app bundle is generated at `build/GPhotoWidget.app`. To install and launch it:

```bash
cp -R build/GPhotoWidget.app /Applications/GPhotoWidget.app
open /Applications/GPhotoWidget.app
```

## How to Use

1. In **Google Photos** (Android, iOS, or Web), open the album you want to display → tap **Share** → **Create link**.
2. Open **GPhotoWidget** and click the photo icon in the **Menu Bar** → **Settings & Albums...**.
3. Paste one or more shared album links and click **Add**.
4. Customize your slideshow interval (in seconds), shuffle mode, video filter, display fit, and widget size.

## Privacy & Limitations

- No Google account sign-in or OAuth credentials are needed. Your album links and preferences are stored locally in macOS `UserDefaults`.
- Because Google deprecated read-only album access in the Google Photos Library API, GPhotoWidget reads media lists from **Shared Album** links (make sure *Link sharing* is enabled on each album you add).

## License

MIT License — see [LICENSE](LICENSE).
