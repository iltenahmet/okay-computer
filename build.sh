#!/bin/zsh
# Builds "Okay Computer.app" next to this script, or in the folder given as an argument.
set -e
cd "${0:a:h}"
swift build -c release
app="${1:-$PWD}/Okay Computer.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/OkayComputer "$app/Contents/MacOS/Okay Computer"
cp -R .build/release/*.bundle "$app/Contents/Resources/" 2>/dev/null || true
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>app.okaycomputer.mac</string>
    <key>CFBundleName</key><string>Okay Computer</string>
    <key>CFBundleDisplayName</key><string>Okay Computer</string>
    <key>CFBundleExecutable</key><string>Okay Computer</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Okay Computer listens for “Computer on”. What you say is turned into text on this Mac, and only requests meant for it are sent to Codex.</string>
</dict></plist>
PLIST
# There is no signing certificate here. Pinning the identifier keeps the microphone permission after a rebuild.
codesign --force --sign - --identifier app.okaycomputer.mac \
    --requirements '=designated => identifier "app.okaycomputer.mac"' "$app"
echo "Built $app"
