#!/bin/zsh
# Build "Backup Manager.app" (arm64) into build/ and zip it for download.
# Needs the Xcode Command Line Tools (xcode-select --install); full Xcode is not required.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --package-path app

APP="build/Backup Manager.app"
rm -rf "$APP" build/BackupManager.zip
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web"
cp app/.build/release/BackupManager "$APP/Contents/MacOS/"
cp app/Info.plist "$APP/Contents/"
cp app/AppIcon.icns "$APP/Contents/Resources/"     # regenerate with: swift scripts/make-icon.swift
cp visualizer/index.html visualizer/app.js "$APP/Contents/Resources/web/"

# Ad-hoc signature: enough to run locally; other Macs need "Open Anyway" once (see README).
codesign --force --deep -s - "$APP"
ditto -c -k --keepParent "$APP" build/BackupManager.zip

echo "Built $APP and build/BackupManager.zip"
