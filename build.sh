#!/bin/bash
# SPDX-FileCopyrightText: 2026 bitsstdch
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
cd "$(dirname "$0")"
TARGET="arm64-apple-macosx11.0"
APP="build/Mac 透视.app"
RES="$APP/Contents/Resources"
CACHE="build/module-cache"
mkdir -p "$CACHE" "$RES" "$APP/Contents/MacOS" build/MacLens.iconset
cp Bundle/Info.plist "$APP/Contents/Info.plist"
cp Bundle/MacLens.icns "$RES/MacLens.icns"
cp LICENSE NOTICE "$RES/"
flags=(-target "$TARGET" -module-cache-path "$CACHE" -swift-version 5 -j 8 -module-name MacLensApp -Xlinker -rpath -Xlinker @executable_path/../Frameworks)
if [[ "${1:-}" == "test" ]]; then
  swiftc "${flags[@]}" -D DIAGNOSTICS Sources/*.swift Tests.swift -o "$APP/Contents/MacOS/MacLens"
else
  swiftc "${flags[@]}" -O Sources/*.swift -o "$APP/Contents/MacOS/MacLens"
fi
# Apple Silicon Macs running Big Sur need the back-deployed Swift concurrency runtime.
# Prefer the host OS copy when present, then the bundle-local copy.
EXE="$APP/Contents/MacOS/MacLens"
LIBS="$APP/Contents/Frameworks"
mkdir -p "$LIBS"
runtime="$(xcrun swift-stdlib-tool --print --platform macosx --scan-executable "$EXE" | grep '/libswift_Concurrency.dylib$' | head -n 1 || true)"
if [[ -n "$runtime" ]]; then
    ditto --arch arm64 "$runtime" "$LIBS/libswift_Concurrency.dylib"
    codesign --force --sign - "$LIBS/libswift_Concurrency.dylib"
fi
codesign --force --sign - --identifier local.maclens.hardware "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "$APP"
