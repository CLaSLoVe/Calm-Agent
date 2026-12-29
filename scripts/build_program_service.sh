#!/bin/bash
set -euo pipefail
product="$1"
identity="$2"
service="$product/Contents/XPCServices/ProgramRunner.xpc"
mkdir -p "$service/Contents/MacOS"
cp ProgramService/Info.plist "$service/Contents/Info.plist"
host=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$product/Contents/Info.plist")
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $host.ProgramRunner" "$service/Contents/Info.plist"
slices=()
for arch in $(lipo -archs "$product/Contents/MacOS/Ferrila"); do
  slice="$ORVLET_RUN_DIR/ProgramRunner-$arch"
  xcrun swiftc -j4 -O -target "$arch-apple-macos14.0" \
    Orvlet/App/FerrilaEdition.swift Orvlet/App/SelectionServiceProtocol.swift Orvlet/App/ProgramProcess.swift ProgramService/main.swift -o "$slice"
  slices+=("$slice")
done
lipo -create "${slices[@]}" -output "$service/Contents/MacOS/ProgramRunner"
codesign --force --sign "$identity" "$service"
codesign --verify --strict "$service"
