#!/bin/bash
# Exercises install.sh against a fake release zip in a temp folder: install, reinstall, then uninstall. Never touches
# the real /Applications or ~/Library (the SLACKTODOS_* variables point everything at the temp folder).
set -euo pipefail
cd "$(dirname "$0")/.."

T="$(mktemp -d "${TMPDIR:-/tmp}/slacktodos.XXXXXX")"
trap 'rm -rf "$T"' EXIT
fail() { echo "test-install: FAIL: $*" >&2; exit 1; }
export SLACKTODOS_NO_OPEN=1 SLACKTODOS_APPS_DIR="$T/apps" SLACKTODOS_LIBRARY="$T/lib"
APP="$T/apps/Slack To-dos.app"
ID="local.slacktodos.companion"

mkdir -p "$T/build/Slack To-dos.app/Contents"
echo '<plist version="1.0"><dict/></plist>' > "$T/build/Slack To-dos.app/Contents/Info.plist"
ditto -c -k --keepParent "$T/build/Slack To-dos.app" "$T/fake.zip"

bash install.sh "$T/fake.zip" > "$T/install.out" || fail "install exited non-zero"
[[ -f "$APP/Contents/Info.plist" ]] || fail "app not installed"
grep -q "Slack To-dos is installed" "$T/install.out" || fail "no success message"

touch "$APP/Contents/stale-file"
bash install.sh "$T/fake.zip" > /dev/null || fail "reinstall exited non-zero"
[[ ! -e "$APP/Contents/stale-file" ]] || fail "reinstall kept a file from the old copy"

mkdir -p "$T/lib/Logs/SlackTodosCompanion" "$T/lib/WebKit/$ID" "$T/lib/Caches/$ID" "$T/lib/HTTPStorages/$ID" \
         "$T/lib/WebKit/other.app"
bash install.sh --uninstall > "$T/uninstall.out" || fail "uninstall exited non-zero"
[[ ! -e "$APP" ]] || fail "app still there"
for d in "Logs/SlackTodosCompanion" "WebKit/$ID" "Caches/$ID" "HTTPStorages/$ID"; do
  [[ ! -e "$T/lib/$d" ]] || fail "$d still there"
done
[[ -e "$T/lib/WebKit/other.app" ]] || fail "removed another app's data"
grep -q "uninstalled" "$T/uninstall.out" || fail "no uninstall message"

echo "test-install: OK"
