#!/bin/sh
# Cut a 0B77 release: clean-tree check, local bundle + DMG smoke, annotated
# tag, push. Publishing is CI's job: the tag push triggers release.yml, which
# builds the DMG and creates the GitHub release (CHANGELOG notes). Creating it
# here too would race that workflow.
# Usage: Scripts/release.sh <version>   (e.g. Scripts/release.sh 0.2.1)
set -eu
cd "$(dirname "$0")/.."
VER="${1:?usage: Scripts/release.sh <version>}"
TAG="v$VER"

[ -z "$(git status --porcelain)" ] || {
  echo "ERROR: tree not clean — commit first"; exit 1
}

export VERSION="$VER"
./Scripts/bundle.sh release
./Scripts/make-dmg.sh "$VER"
if git rev-parse "$TAG" >/dev/null 2>&1; then
  echo "tag $TAG already exists — reusing"
else
  git tag -a "$TAG" -m "0B77 $VER"
  echo "tagged $TAG"
fi
./Scripts/release-notes.sh "$VER" >/dev/null 2>&1 \
  || echo "NOTE: no CHANGELOG section for $VER — release will use generated notes"

git push origin main "$TAG"
echo "pushed $TAG: release.yml builds and publishes the release"
if command -v gh >/dev/null 2>&1; then
  echo "watch it with: gh run watch \$(gh run list --workflow release.yml -L1 --json databaseId -q '.[0].databaseId')"
fi
