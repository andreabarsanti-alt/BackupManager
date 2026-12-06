#!/bin/zsh
# Make a release: set the version, build, commit, tag v<version> (the tag message = release notes),
# push, and publish a GitHub release with build/BackupManager.zip attached.
# Usage: scripts/release.sh 1.2.0 "What changed, one line per item"
# The app checks for newer releases by fetching these tags (see app/Sources/BackupManager/Update.swift).
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=${1:?usage: scripts/release.sh <major.minor.patch> "<notes>"}
NOTES=${2:?release notes required}
[[ $VERSION =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "Version must look like 1.2.0"; exit 1; }
git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null && { echo "v$VERSION already exists"; exit 1; }
if [[ -n "$(git status --porcelain -- app visualizer scripts docs README.md)" ]]; then
    echo "Commit or discard code changes first (data/ changes are fine)."; exit 1
fi

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" app/Info.plist
BUILD=$(( $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' app/Info.plist) + 1 ))
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" app/Info.plist

scripts/build-app.sh

git add app/Info.plist
git commit -q -m "Release $VERSION"
git tag -a "v$VERSION" -m "$NOTES"
git push -q origin HEAD "v$VERSION"
gh release create "v$VERSION" build/BackupManager.zip --title "Backup Manager $VERSION" --notes "$NOTES"
echo "Released $VERSION"
