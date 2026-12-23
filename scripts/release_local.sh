#!/usr/bin/env bash
set -euo pipefail

APP_NAME="VibePulse"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION_RAW="${1:-}"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

if [ -z "$VERSION_RAW" ]; then
  echo "Usage: SIGN_IDENTITY=... NOTARY_PROFILE=... scripts/release_local.sh v0.1.0"
  exit 1
fi

if [ -z "$SIGN_IDENTITY" ]; then
  echo "Set SIGN_IDENTITY (e.g. 'Developer ID Application: Name (TEAMID)')."
  exit 1
fi

if [ -z "$NOTARY_PROFILE" ]; then
  echo "Set NOTARY_PROFILE (from 'xcrun notarytool store-credentials')."
  exit 1
fi

if [ -n "$(git -C "$ROOT_DIR" status --porcelain)" ]; then
  echo "Working tree is dirty. Commit or stash changes before releasing."
  exit 1
fi

HEAD_COMMIT="$(git -C "$ROOT_DIR" rev-parse HEAD)"
TAG_REF="refs/tags/$VERSION_RAW"

if ! TAG_COMMIT="$(git -C "$ROOT_DIR" rev-parse --verify --quiet "$TAG_REF^{commit}")"; then
  echo "Tag $VERSION_RAW not found. Create it first (e.g. git tag -a $VERSION_RAW -m 'Release $VERSION_RAW')."
  exit 1
fi

if [ "$TAG_COMMIT" != "$HEAD_COMMIT" ]; then
  echo "Tag $VERSION_RAW is not on the checked-out commit. Run 'git checkout $VERSION_RAW' first."
  exit 1
fi

# gh release create makes a missing remote tag itself, on the default branch.
# For an annotated tag, the peeled ^{} line with the commit comes last.
REMOTE_COMMIT="$(git -C "$ROOT_DIR" ls-remote origin "$TAG_REF" "$TAG_REF^{}" | tail -n 1 | cut -f 1)"
if [ "$REMOTE_COMMIT" != "$HEAD_COMMIT" ]; then
  echo "Tag $VERSION_RAW on origin is missing or on another commit. Run 'git push origin $VERSION_RAW' first."
  exit 1
fi

VERSION="${VERSION_RAW#v}"
DMG_PATH="$ROOT_DIR/dist/${APP_NAME}-${VERSION}.dmg"

SIGN_IDENTITY="$SIGN_IDENTITY" "$ROOT_DIR/scripts/build_dmg.sh" "$VERSION_RAW"
"$ROOT_DIR/scripts/notarize_dmg.sh" "$DMG_PATH"

if ! command -v gh >/dev/null 2>&1; then
  echo "GitHub CLI (gh) not found. Install it to publish the release."
  exit 1
fi

# Phase 1: create or update draft release with DMG
if gh release view "$VERSION_RAW" >/dev/null 2>&1; then
  gh release upload "$VERSION_RAW" "$DMG_PATH" --clobber
else
  gh release create "$VERSION_RAW" "$DMG_PATH" \
    --generate-notes --draft
fi

# Phase 2: generate and attach appcast
"$ROOT_DIR/scripts/generate_appcast.sh" "$VERSION_RAW"
gh release upload "$VERSION_RAW" \
  "$ROOT_DIR/dist/appcast.xml" --clobber

# Phase 3: publish the draft
gh release edit "$VERSION_RAW" --draft=false

echo "Release published: $VERSION_RAW"
