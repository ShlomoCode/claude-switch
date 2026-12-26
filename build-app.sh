#!/bin/sh
set -eu
cd "$(dirname "$0")"
swift build --disable-sandbox -c release
binary="$(swift build --disable-sandbox -c release --show-bin-path)/ClaudeSwitch"
app="$PWD/dist/Claude Switch.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers"
install -m 0755 "$binary" "$app/Contents/MacOS/ClaudeSwitch"
install -m 0644 Assets/AppIcon.icns Assets/Assets.car "$app/Contents/Resources/"
(cd Tools/PinStore && CGO_ENABLED=0 go build -trimpath -mod=readonly -o "$app/Contents/Helpers/PinStore" .)
codesign --force --sign - "$app/Contents/Helpers/PinStore"
CGO_ENABLED=0 go build -trimpath -o "$app/Contents/Helpers/ClaudeCLI" ./Tools/ClaudeCLI/main.go
codesign --force --sign - "$app/Contents/Helpers/ClaudeCLI"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>ClaudeSwitch</string>
<key>CFBundleIdentifier</key><string>local.shlomo.claude-switch</string>
<key>CFBundleName</key><string>Claude Switch</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
<key>CFBundleVersion</key><string>19</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIconName</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
printf '%s\n' "$app"
