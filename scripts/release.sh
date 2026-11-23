#!/usr/bin/env bash
# Publishes a new release on GitHub: sets the version in Info.plist,
# packages build/Skärpning.dmg (scripts/package.sh), commits the version,
# pushes main and creates the release with the disk image attached.
#
# Usage: scripts/release.sh VERSION [NOTES]
#   VERSION  e.g. 0.2.0; the release is tagged v0.2.0
#   NOTES    the release notes; by default the subjects of the commits since
#            the previous release
#
# Run outside a sandbox, from main with no uncommitted changes. Needs push
# access to the repository and the GitHub CLI (gh) signed in. Asks before
# anything is pushed or published.
set -euo pipefail

cd "$(dirname "$0")/.."

VERSION="${1:-}"
NOTES="${2:-}"
TAG="v$VERSION"
PLIST="Resources/Info.plist"
DMG="build/Skärpning.dmg"

fail() { echo "release: $*" >&2; exit 1; }

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "usage: scripts/release.sh VERSION [NOTES], e.g. 0.2.0"
[[ "$(git branch --show-current)" == main ]] || fail "not on main"
git diff --quiet && git diff --cached --quiet || fail "there are uncommitted changes"
gh auth status >/dev/null 2>&1 || fail "gh is not signed in: run gh auth login"

git fetch --quiet --tags origin
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && fail "$TAG already exists"
[[ -z "$(git log --oneline main..origin/main)" ]] || fail "origin/main has commits that main lacks: pull first"

# The release notes: by default the commits since the previous release.
PREVIOUS="$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)"
if [[ -z "$NOTES" ]]; then
  [[ -n "$PREVIOUS" ]] || fail "no previous release to list the changes since: pass NOTES"
  NOTES="$(git log --reverse --format='- %s' "$PREVIOUS"..HEAD)"
  [[ -n "$NOTES" ]] || fail "no commits since $PREVIOUS"
fi

# The version, as shown in About and Finder. The build number counts up.
BUILD=$(( $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST") + 1 ))
plutil -replace CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -replace CFBundleVersion -string "$BUILD" "$PLIST"
# Until the version is committed, a failure puts Info.plist back.
trap 'git checkout -- "$PLIST"' ERR INT

scripts/package.sh

echo
echo "Release $TAG (build $BUILD) of $(git rev-parse --short HEAD), with $DMG:"
echo "$NOTES"
echo
read -r -p "Commit the version, push main and publish the release? [y/N] " answer
if [[ "$answer" != [yY] ]]; then
  git checkout -- "$PLIST"
  echo "Nothing published; Info.plist is unchanged."
  exit 1
fi

git commit --quiet -m "Release $VERSION" -- "$PLIST"
trap - ERR INT
git push --quiet origin main
gh release create "$TAG" "$DMG" --target main --title "Skärpning! $VERSION" --notes "$NOTES"
