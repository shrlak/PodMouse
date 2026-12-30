#!/bin/zsh
# Builds PodMouse.app next to this file, then runs its tests.
# The app is signed locally, without a certificate, so macOS may ask for its permissions again after a rebuild.
set -euo pipefail
cd -- "${0:A:h}"
out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT

echo "Compiling the Bluetooth helpers…"
clang -fobjc-arc -O2 -Wall -Wextra -Werror -framework Foundation -framework CoreBluetooth -framework IOBluetooth \
    Vendor/AirPointer/CaseSustainedRenewal.m -o "$out/ClosedCaseMotion.bin"
xcrun swiftc -swift-version 5 -O Vendor/AirPointer/ClosedCaseRestore.swift -o "$out/ClosedCaseRestore.bin"

echo "Compiling PodMouse…"
xcrun swiftc -swift-version 5 -O -whole-module-optimization -target arm64-apple-macos15.0 -module-name PodMouse \
    Sources/*.swift Vendor/AirPointer/{AudioOutputGuard,ClosedCaseTap,ClosedCaseAirPods,MotionLearning,Checks}.swift -o "$out/PodMouse"

app="$out/PodMouse.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
mv "$out/PodMouse" "$app/MacOS/"
mv "$out/ClosedCaseMotion.bin" "$out/ClosedCaseRestore.bin" "$app/Resources/"
cp Vendor/AirPointer/LICENSE "$app/Resources/LICENSE-AirPointer.txt"
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>PodMouse</string>
<key>CFBundleIdentifier</key><string>local.podmouse</string>
<key>CFBundleName</key><string>PodMouse</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSBluetoothAlwaysUsageDescription</key><string>PodMouse reads motion from your AirPods while they are in their case.</string>
<key>NSMotionUsageDescription</key><string>PodMouse reads motion from your AirPods while they are out of their case.</string>
</dict></plist>
PLIST

echo "Drawing the icon…"
mkdir "$out/AppIcon.iconset"
"$app/MacOS/PodMouse" --icon "$out/AppIcon.iconset"
iconutil -c icns "$out/AppIcon.iconset" -o "$app/Resources/AppIcon.icns"
codesign --force --sign - --timestamp=none "$out/PodMouse.app"

echo "Testing…"
"$app/MacOS/PodMouse" --self-test Tests/TapFixtures.csv
"$app/Resources/ClosedCaseMotion.bin" --self-test

rm -rf PodMouse.app && mv "$out/PodMouse.app" PodMouse.app
echo "Built $PWD/PodMouse.app"
