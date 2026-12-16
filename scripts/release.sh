#!/bin/bash
# Builds and zips Slack To-dos, then publishes it as a GitHub release (v<version>, with Slack-To-dos.zip attached),
# which is what install.sh downloads.
#
#   scripts/release.sh            build and publish (on main, clean tree, pushed)
#   scripts/release.sh --dry-run  test, build and zip only (any branch, uncommitted changes allowed)
#
# The version comes from the VERSION file: bump it and commit before releasing.
set -euo pipefail
cd "$(dirname "$0")/.."

DRY_RUN=""
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1

VERSION="$(tr -d '[:space:]' < VERSION)"
if [[ -z "$DRY_RUN" ]]; then
  if [[ -n "$(git status --porcelain)" ]]; then
    echo "error: the working tree isn't clean; commit first" >&2
    exit 1
  fi
  if [[ "$(git branch --show-current)" != "main" ]]; then
    echo "error: releases are made from main" >&2
    exit 1
  fi
  if git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null || gh release view "v$VERSION" >/dev/null 2>&1; then
    echo "error: v$VERSION already exists; bump VERSION first" >&2
    exit 1
  fi
  git fetch -q origin main
  if [[ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]]; then
    echo "error: main isn't pushed (or is behind origin); push or pull first" >&2
    exit 1
  fi
fi

swift test
bash scripts/test-install.sh
scripts/build-app.sh
rm -f build/Slack-To-dos.zip
ditto -c -k --keepParent "build/Slack To-dos.app" build/Slack-To-dos.zip
echo "built build/Slack-To-dos.zip (Slack To-dos $VERSION)"

if [[ -z "$DRY_RUN" ]]; then
  gh release create "v$VERSION" build/Slack-To-dos.zip --target main --title "Slack To-dos $VERSION" --generate-notes
fi
