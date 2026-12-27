#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="GPhotoWidget"
VERSION="1.2.0"
BUILD_NUM="3"
MIN_MACOS="14.0"
BUILD_DIR="$PROJECT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" /tmp/gphoto-module-cache
export CLANG_MODULE_CACHE_PATH=/tmp/gphoto-module-cache
export TMPDIR=/tmp

SOURCES=(
  "$PROJECT_DIR/Sources/Models.swift"
  "$PROJECT_DIR/Sources/GooglePhotosFetcher.swift"
  "$PROJECT_DIR/Sources/AppState.swift"
  "$PROJECT_DIR/Sources/WidgetView.swift"
  "$PROJECT_DIR/Sources/SettingsView.swift"
  "$PROJECT_DIR/Sources/AppDelegate.swift"
  "$PROJECT_DIR/Sources/main.swift"
)

FRAMEWORKS=(
  -framework AppKit
  -framework SwiftUI
  -framework Combine
  -framework ImageIO
  -framework Network
  -framework WebKit
)

echo "Compiling $APP_NAME ($VERSION) for x86_64 (macOS $MIN_MACOS+)..."
swiftc -O \
  -target "x86_64-apple-macosx$MIN_MACOS" \
  -module-cache-path /tmp/gphoto-module-cache \
  "${FRAMEWORKS[@]}" \
  "${SOURCES[@]}" \
  -o "$BUILD_DIR/${APP_NAME}-x86_64"

echo "Compiling $APP_NAME ($VERSION) for arm64 (macOS $MIN_MACOS+)..."
swiftc -O \
  -target "arm64-apple-macosx$MIN_MACOS" \
  -module-cache-path /tmp/gphoto-module-cache \
  "${FRAMEWORKS[@]}" \
  "${SOURCES[@]}" \
  -o "$BUILD_DIR/${APP_NAME}-arm64"

echo "Creating Universal Binary..."
lipo -create \
  "$BUILD_DIR/${APP_NAME}-x86_64" \
  "$BUILD_DIR/${APP_NAME}-arm64" \
  -output "$MACOS_DIR/$APP_NAME"
rm -f "$BUILD_DIR/${APP_NAME}-x86_64" "$BUILD_DIR/${APP_NAME}-arm64"

cat > "$CONTENTS/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>GPhotoWidget</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.gphotowidget</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>GPhotoWidget</string>
    <key>CFBundleDisplayName</key>
    <string>GPhotoWidget</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUM</string>
    <key>LSMinimumSystemVersion</key>
    <string>$MIN_MACOS</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Generate a clean native AppIcon.icns directly
swift -module-cache-path /tmp/gphoto-module-cache - "$RESOURCES_DIR/AppIcon.icns" << 'SWIFT_EOF'
import AppKit
import Foundation

let outPath = CommandLine.arguments[1]

func renderIcon(px: Int) -> Data? {
    let size = CGSize(width: px, height: px)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(origin: .zero, size: size)
    let inset = CGFloat(px) * 0.06
    let bgRect = rect.insetBy(dx: inset, dy: inset)
    let radius = bgRect.width * 0.225
    let path = NSBezierPath(roundedRect: bgRect, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.22, green: 0.56, blue: 0.98, alpha: 1.0),
        NSColor(calibratedRed: 0.45, green: 0.34, blue: 0.95, alpha: 1.0)
    ])
    gradient?.draw(in: path, angle: -45)

    NSColor.white.withAlphaComponent(0.25).setStroke()
    path.lineWidth = max(1, CGFloat(px) * 0.015)
    path.stroke()

    if let sym = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: CGFloat(px) * 0.44, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        if let styled = sym.withSymbolConfiguration(cfg) {
            let symSize = styled.size
            let drawRect = NSRect(
                x: (size.width - symSize.width) / 2,
                y: (size.height - symSize.height) / 2,
                width: symSize.width,
                height: symSize.height
            )
            styled.draw(in: drawRect)
        }
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

let chunks: [(String, Int)] = [
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024)
]

var body = Data()
for (type, px) in chunks {
    if let png = renderIcon(px: px) {
        body.append(type.data(using: .ascii)!)
        appendUInt32BE(UInt32(8 + png.count), to: &body)
        body.append(png)
    }
}

var icns = Data()
icns.append("icns".data(using: .ascii)!)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)
try icns.write(to: URL(fileURLWithPath: outPath))
SWIFT_EOF

codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "Built Universal app: $APP_BUNDLE"
lipo -info "$MACOS_DIR/$APP_NAME"
