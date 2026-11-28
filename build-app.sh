#!/bin/zsh
# Builds GoodMouse.app (universal: Apple Silicon + Intel, signed with "JaNein Signing" (ad-hoc fallback)) into dist/GoodMouse <version>/.
# The version comes from the VERSION file; earlier versions stay untouched.
# Needs only the Xcode Command Line Tools.
#
#   ./build-app.sh            development build (ad-hoc signature if the signing identity is missing)
#   ./build-app.sh --release  release build: must be signed with the release identity (installed copies
#                             only accept updates with the same signature), complete translations,
#                             passing tests, and GoodMouse-<version>.zip next to the app
set -e
cd "${0:A:h}"
RELEASE=0
[[ "${1:-}" == "--release" ]] && RELEASE=1
VERSION="$(tr -d '[:space:]' < VERSION)"
# Translations: every L("…") key needs a German entry (missing ones would just show English).
if ! python3 check-strings.py; then
    (( RELEASE )) && { echo "Release stopped: translations incomplete"; exit 1; }
    echo "Warning: translations incomplete, see above"
fi
(( RELEASE )) && swift test
swift build -c release --arch arm64
swift build -c release --arch x86_64
OUT="dist/GoodMouse $VERSION"
APP="$OUT/GoodMouse.app"

# Never replace an app that is running: a running event tap whose app file disappears loses
# its permission and can freeze mouse and keyboard input. Only this exact copy is quit.
if pgrep -f "$APP/Contents/MacOS/GoodMouse" >/dev/null; then
    pkill -TERM -f "$APP/Contents/MacOS/GoodMouse" || true
    for i in {1..20}; do pgrep -f "$APP/Contents/MacOS/GoodMouse" >/dev/null || break; sleep 0.25; done
    pkill -KILL -f "$APP/Contents/MacOS/GoodMouse" 2>/dev/null || true
    sleep 0.5
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# App icon: Icon/make-icon.swift → 1024 px PNG → .icns (regenerated only when missing).
if [[ ! -f Icon/AppIcon.icns ]]; then
    [[ -f Icon/icon-1024.png ]] || swift Icon/make-icon.swift Icon/icon-1024.png
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for s in 16 32 128 256 512; do
        sips -z $s $s Icon/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        sips -z $((s*2)) $((s*2)) Icon/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o Icon/AppIcon.icns
fi
cp Icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Text follows the system language: English keys in the code, translations in Localization/.
cp -R Localization/en.lproj Localization/de.lproj "$APP/Contents/Resources/"
lipo -create .build/arm64-apple-macosx/release/GoodMouse .build/x86_64-apple-macosx/release/GoodMouse \
     -output "$APP/Contents/MacOS/GoodMouse"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>io.github.janeinhub.GoodMouse</string>
    <key>CFBundleName</key><string>GoodMouse</string>
    <key>CFBundleExecutable</key><string>GoodMouse</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key><array><string>en</string><string>de</string></array>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHumanReadableCopyright</key><string>© 2026 JaNeinHub · GPL-3.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
# Sign with the local self-signed identity (stable identity, so macOS keeps
# permissions across updates). Override with SIGN_IDENTITY=...; falls back to
# ad-hoc when the identity isn't in the keychain (e.g. builds from source).
SIGN_ID="${SIGN_IDENTITY:-JaNein Signing}"
if security find-identity -p codesigning | grep -qF "\"$SIGN_ID\""; then
    codesign --force --sign "$SIGN_ID" --timestamp=none "$APP"
elif (( RELEASE )); then
    echo "Release stopped: signing identity '$SIGN_ID' not found. An ad-hoc release could not update itself."
    exit 1
else
    echo "Signing identity '$SIGN_ID' not found, signing ad-hoc"
    codesign --force --sign - --timestamp=none "$APP"
fi
codesign -dv --verbose=2 "$APP" 2>&1 | grep -E '^(Authority|Signature)=' || true
lipo -archs "$APP/Contents/MacOS/GoodMouse"
echo "Built $APP"
if (( RELEASE )); then
    codesign --verify --deep --strict "$APP"
    ZIP="$OUT/GoodMouse-$VERSION.zip"   # the updater looks for exactly this name
    rm -f "$ZIP"
    ditto -c -k --norsrc --noextattr --keepParent "$APP" "$ZIP"
    echo "Release zip: $ZIP"
fi
