#!/bin/bash
# Builds Multisampler.app from source.
set -euo pipefail

cd "$(dirname "$0")"
APP="build/Multisampler.app"
SDK="$(xcrun --show-sdk-path)"

echo "Compiling…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O \
    -target arm64-apple-macosx14.2 \
    -sdk "$SDK" \
    -parse-as-library \
    -o "$APP/Contents/MacOS/Multisampler" \
    Sources/Multisampler/*.swift

cp Info.plist "$APP/Contents/Info.plist"

# Ad-hoc signature with the entitlements TCC needs to grant audio capture.
cat > build/entitlements.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.device.audio-input</key>
    <true/>
</dict>
</plist>
EOF

echo "Signing…"
codesign --force --sign - \
    --entitlements build/entitlements.plist \
    --options runtime \
    "$APP"

echo
echo "Built: $(pwd)/$APP"
echo "Run it with:  open \"$APP\""
