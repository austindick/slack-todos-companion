#!/bin/bash
# Installs Slack To-dos, a companion window for Slack's To-dos: https://github.com/austindick/slack-todos-companion
#
#   curl -fsSL https://raw.githubusercontent.com/austindick/slack-todos-companion/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/austindick/slack-todos-companion/main/install.sh | bash -s -- --uninstall
#   bash install.sh path/to/Slack-To-dos.zip      (install a local build)
#
# Downloading with curl (rather than a browser) leaves the app without the quarantine flag, so macOS opens it without
# the "can't check this app" warning. Releases are signed ad hoc, not notarized.
#
# It installs in /Applications when that folder is writable, otherwise in ~/Applications. An existing copy in either
# place is replaced where it is. SLACKTODOS_APPS_DIR overrides the folder.
set -euo pipefail

RELEASE_URL="https://github.com/austindick/slack-todos-companion/releases/latest/download/Slack-To-dos.zip"
APP_NAME="Slack To-dos.app"
BUNDLE_ID="local.slacktodos.companion"
LIBRARY="${SLACKTODOS_LIBRARY:-$HOME/Library}"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

apps_dir() {
  if [[ -n "${SLACKTODOS_APPS_DIR:-}" ]]; then echo "$SLACKTODOS_APPS_DIR"
  elif [[ -d "/Applications/$APP_NAME" ]]; then echo /Applications
  elif [[ -d "$HOME/Applications/$APP_NAME" ]]; then echo "$HOME/Applications"
  elif [[ -w /Applications ]]; then echo /Applications
  else echo "$HOME/Applications"
  fi
}
APPS_DIR="$(apps_dir)"
APP="$APPS_DIR/$APP_NAME"

quit_running_app() {
  [[ -n "${SLACKTODOS_NO_OPEN:-}" ]] && return
  pkill -x SlackTodos || true
  sleep 1
}

install_app() {
  local zip="${1:-}"
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/slacktodos.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
  if [[ -z "$zip" ]]; then
    echo "Downloading Slack To-dos…"
    zip="$WORK/Slack-To-dos.zip"
    curl -fsSL "$RELEASE_URL" -o "$zip"
  fi
  ditto -x -k "$zip" "$WORK/unpacked"
  [[ -d "$WORK/unpacked/$APP_NAME" ]] || { echo "error: $zip doesn't contain $APP_NAME" >&2; exit 1; }

  quit_running_app
  mkdir -p "$APPS_DIR"
  rm -rf "$APP"
  ditto "$WORK/unpacked/$APP_NAME" "$APP"
  [[ -n "${SLACKTODOS_NO_OPEN:-}" ]] || "$LSREGISTER" -f "$APP"
  echo "Installed $APP"

  if [[ -z "${SLACKTODOS_NO_OPEN:-}" ]]; then
    # LaunchServices sometimes refuses (-600) right after an old copy quit; wait and retry once.
    open "$APP" || { sleep 2; open "$APP"; }
  fi
  echo "Slack To-dos is installed. Sign in to Slack in its window the first time."
}

uninstall_app() {
  quit_running_app
  if [[ -z "${SLACKTODOS_NO_OPEN:-}" ]]; then   # (skipped in tests, which must not touch this Mac's settings)
    defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
    [[ -d "$APP" ]] && "$LSREGISTER" -u "$APP" || true
  fi
  rm -rf "$APP" \
         "$LIBRARY/Logs/SlackTodosCompanion" \
         "$LIBRARY/WebKit/$BUNDLE_ID" \
         "$LIBRARY/Caches/$BUNDLE_ID" \
         "$LIBRARY/HTTPStorages/$BUNDLE_ID" \
         "$LIBRARY/HTTPStorages/$BUNDLE_ID.binarycookies" \
         "$LIBRARY/Saved Application State/$BUNDLE_ID.savedState"
  echo "Slack To-dos is uninstalled, along with its Slack sign-in and settings."
}

case "${1:-}" in
  --uninstall) uninstall_app ;;
  -h|--help) echo "usage: install.sh [path/to/Slack-To-dos.zip | --uninstall]" ;;
  *) install_app "${1:-}" ;;
esac
