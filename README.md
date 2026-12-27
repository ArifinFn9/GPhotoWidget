# GPhotoWidget

A lightweight, native macOS desktop widget app (built with Swift & SwiftUI) that displays a photo slideshow directly from **Google Photos Shared Albums** — with **no Google login required** and **zero local photo downloads** to your Mac's SSD.

<p align="center">
  <img src="assets/preview-albums.jpg" alt="GPhotoWidget Desktop Widget & Album Manager" width="49%" />
  <img src="assets/preview-settings.jpg" alt="GPhotoWidget Slideshow & Display Settings" width="49%" />
</p>

## Features

- **Multiple Shared Albums:** Add as many `https://photos.app.goo.gl/...` shared album links as you want, toggle each album on/off, and edit names or links anytime.
- **Cross-Album Shuffle:** Combine photos from all enabled albums into a unified slideshow with an optional **Shuffle** switch.
- **Skip Videos (Photos Only):** Automatically detects videos inside shared albums so they can be skipped for a photo-only slideshow.
- **Native macOS Desktop Widget Feel:** Borderless rounded frame pinned to the desktop layer (behind normal app windows), smooth crossfade transitions, free drag & resize (plus quick presets), and **Fill Frame** or **Original Aspect Ratio (Blur BG)** modes.
- **Pure RAM Streaming (0 MB Photo Storage):** Decodes and downsamples photos off the main thread into a lean in-memory cache (~24 MB decoded RAM cap) — never fills up your SSD, with instant startup via a tiny URL index cache.
- **Smart Auto-Pause (0 Idle CPU Wakeups):** Suspends slideshow timers completely while using fullscreen apps, when covered by other windows, or when your Mac screen is locked/asleep, then resumes with a fresh photo once the desktop is visible again.
- **Auto-Sync & Launch at Login:** Periodically checks shared albums for new photos added from your phone (every 5 min – 1 hour, or manual) and supports launching automatically at login.

## Requirements

- macOS 14 (Sonoma) or newer (Universal Binary: native on both Apple Silicon M1–M4 and Intel Macs)
- Xcode Command Line Tools (`xcode-select --install`) if building from source

## Download

Download `GPhotoWidget-v1.1.0-macOS-Universal.zip` from the [Releases](https://github.com/ArifinFn9/GPhotoWidget/releases) page, unzip it, and move **GPhotoWidget.app** into your **Applications** folder.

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
