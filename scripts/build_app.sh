#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="AeroStab"
APP_BUNDLE="$ROOT_DIR/${APP_NAME}.app"
BUILD_DIR="$ROOT_DIR/.build-release"
ICONSET_DIR="$ROOT_DIR/Resources/AppIcon.iconset"
ICNS_PATH="$ROOT_DIR/Resources/AppIcon.icns"
SDK_PATH="$(xcrun --show-sdk-path)"
MOD_CACHE="/tmp/swift_mod_cache_clean"

mkdir -p "$BUILD_DIR" "$MOD_CACHE"

# Auto-workaround for Apple CommandLineTools 15->16 upgrade bug where both
# module.modulemap and bridging.modulemap exist in /Library/Developer/CommandLineTools/usr/include/swift/
SWIFT_VFS_ARGS=()
CLT_SWIFT_INC="/Library/Developer/CommandLineTools/usr/include/swift"
if [[ -f "$CLT_SWIFT_INC/module.modulemap" && -f "$CLT_SWIFT_INC/bridging.modulemap" ]]; then
    VFS_EMPTY="$BUILD_DIR/empty.modulemap"
    VFS_YAML="$BUILD_DIR/clt_bridging_fix.yaml"
    : > "$VFS_EMPTY"
    cat > "$VFS_YAML" << EOF
{
  "version": 0,
  "use-external-names": false,
  "roots": [
    {
      "name": "$CLT_SWIFT_INC",
      "type": "directory",
      "contents": [
        {
          "name": "module.modulemap",
          "type": "file",
          "external-contents": "$VFS_EMPTY"
        }
      ]
    }
  ]
}
EOF
    SWIFT_VFS_ARGS=(-vfsoverlay "$VFS_YAML" -Xcc -ivfsoverlay -Xcc "$VFS_YAML")
fi

echo "==> [1/5] Compiling CAeroCore C 10-bit/12-bit Log Engine (-O3 ARM64)..."
clang -O3 -ffast-math -Wall -Wextra -arch arm64 \
    -isysroot "$SDK_PATH" \
    -mmacosx-version-min=14.0 \
    -I"$ROOT_DIR/Sources/CAeroCore/include" \
    -c "$ROOT_DIR/Sources/CAeroCore/aero_core.c" \
    -o "$BUILD_DIR/aero_core.o"

echo "==> [2/5] Compiling AeroStab SwiftUI macOS Application (-O ARM64)..."
SWIFT_FILES=("$ROOT_DIR"/Sources/AeroStab/**/*.swift)
swiftc -O -wmo -swift-version 5 \
    "${SWIFT_VFS_ARGS[@]}" \
    -module-cache-path "$MOD_CACHE" \
    -target arm64-apple-macosx14.0 \
    -sdk "$SDK_PATH" \
    -I "$ROOT_DIR/Sources/CAeroCore/include" \
    -parse-as-library \
    -framework AppKit \
    -framework SwiftUI \
    -framework AVFoundation \
    -framework CoreMedia \
    -framework CoreVideo \
    -framework Vision \
    -framework Accelerate \
    -framework UniformTypeIdentifiers \
    "$BUILD_DIR/aero_core.o" \
    "${SWIFT_FILES[@]}" \
    -o "$BUILD_DIR/${APP_NAME}"

echo "==> [3/5] Generating macOS AppIcon.icns..."
rm -rf "$ICONSET_DIR"
swiftc -swift-version 5 \
    "${SWIFT_VFS_ARGS[@]}" \
    -module-cache-path "$MOD_CACHE" \
    -target arm64-apple-macosx14.0 \
    -sdk "$SDK_PATH" \
    -framework AppKit \
    "$ROOT_DIR/scripts/generate_icon.swift" \
    -o "$BUILD_DIR/generate_icon"
"$BUILD_DIR/generate_icon" "$ICNS_PATH" "$BUILD_DIR/icon_preview_512.png"

echo "==> [4/5] Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp "$BUILD_DIR/${APP_NAME}" "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"
chmod +x "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"
cp "$ICNS_PATH" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$ROOT_DIR/Resources/sam2_tracker_worker.py" "$APP_BUNDLE/Contents/Resources/sam2_tracker_worker.py"
chmod +x "$APP_BUNDLE/Contents/Resources/sam2_tracker_worker.py"

cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>AeroStab</string>
    <key>CFBundleExecutable</key>
    <string>AeroStab</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.aerostab.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>AeroStab</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.video</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Video Clip</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.movie</string>
                <string>public.mpeg-4</string>
                <string>com.apple.quicktime-movie</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

echo "==> [5/5] Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Build succeeded: $APP_BUNDLE"
