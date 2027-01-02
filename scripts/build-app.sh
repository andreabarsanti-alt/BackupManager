#!/bin/zsh
# Build "Backup Manager.app" (universal: Apple silicon + Intel) into build/ and zip it for download.
# Needs the Xcode Command Line Tools (xcode-select --install); full Xcode is not required.
set -euo pipefail
cd "$(dirname "$0")/.."

# Universal: Apple silicon and Intel (e.g. an iMac 2019), built one after the other and joined with lipo.
swift build -c release --package-path app --arch arm64
swift build -c release --package-path app --arch x86_64
ARM=$(swift build -c release --package-path app --arch arm64 --show-bin-path)
X86=$(swift build -c release --package-path app --arch x86_64 --show-bin-path)

APP="build/Backup Manager.app"
rm -rf "$APP" build/BackupManager.zip
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web"
lipo -create "$ARM/BackupManager" "$X86/BackupManager" -output "$APP/Contents/MacOS/BackupManager"
cp app/Info.plist "$APP/Contents/"
cp app/AppIcon.icns "$APP/Contents/Resources/"     # regenerate with: swift scripts/make-icon.swift
cp visualizer/index.html visualizer/app.js visualizer/assistant.js visualizer/assistant-tools.js "$APP/Contents/Resources/web/"

# Ad-hoc signature: enough to run locally; other Macs need "Open Anyway" once (see README).
codesign --force --deep -s - "$APP"
ditto -c -k --keepParent "$APP" build/BackupManager.zip

echo "Built $APP and build/BackupManager.zip"
