#!/bin/zsh
set -euo pipefail
export SWIFTPM_MODULECACHE_OVERRIDE="${PWD}/work/module-cache"
export CLANG_MODULE_CACHE_PATH="${PWD}/work/clang-cache"
export HOME="${PWD}/work/home"
mkdir -p "$HOME" "$SWIFTPM_MODULECACHE_OVERRIDE" "$CLANG_MODULE_CACHE_PATH"
swift build --disable-sandbox -c release --scratch-path "${PWD}/work/build"
APP="${PWD}/outputs/SD Card Eraser.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "${PWD}/work/build/release/SDCardEraser" "$APP/Contents/MacOS/SDCardEraser"
cp "${PWD}/Resources/Info.plist" "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "$APP"
