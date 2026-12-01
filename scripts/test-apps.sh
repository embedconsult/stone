#!/bin/sh
# test-apps.sh: every app is declared the same way, in the Apps folder,
# runs on this phone, and no screen carries a button or address special
# to one app.
#
# Each ios/Stone/Apps/NAME/release.txt names its project and a bundled
# module ("SHA256  app.wasm", matching the file). There are no apps that
# are a page on a server: an app runs locally, as WebAssembly, against
# repositories on the phone, and reaches agents only through threads and
# chat that sync.
#
# Why: the maintainer, ocx-console forum 586d96be39 ("why would an app
# show under conversations?") and 8f51b554ec ("Why would the phone have
# an app for ocx-console on the server? The console should be local, with
# a remote agent (or agents), on a thread and chat.")
set -eu
ROOT="${1:-.}"
APPS="$ROOT/ios/Stone/Apps"
sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}
fail() { echo "FAIL: $*" >&2; exit 1; }
[ -d "$APPS" ] || fail "no $APPS"
count=0
for dir in "$APPS"/*/; do
  name=$(basename "$dir")
  echo "$name" | grep -qE '^[a-z0-9-]+$' || fail "$name: an app's name is lowercase letters, digits and dashes"
  rel="$dir/release.txt"
  [ -f "$rel" ] || fail "$name: no release.txt"
  grep -qE '^project [a-z0-9-]+$' "$rel" || fail "$name: release.txt names no project"
  ! grep -q '^remote ' "$rel" || fail "$name: an app runs on the phone, not as a page on its server"
  sum=$(awk '$2 == "app.wasm" { print $1 }' "$rel")
  [ -n "$sum" ] || fail "$name: release.txt lists no app.wasm"
  [ -f "$dir/app.wasm" ] || fail "$name: release.txt lists app.wasm, but there's none"
  actual=$(sha256 "$dir/app.wasm")
  [ "$actual" = "$sum" ] || fail "$name: app.wasm doesn't match release.txt"
  count=$((count + 1))
done
special=$(find "$ROOT/ios/Stone" -name '*.swift' -exec grep -l -e 'ocx2-cgi/app/console' -e 'consoleURL' -e 'remotePage' {} + || true)
[ -z "$special" ] || fail "an app is a server page in a screen: $special"
# An app's project is matched to a phone clone by PluginHost.projectName
# (the last part of the clone's server address), never by its file name:
# Stone names files "Console-1a2b3c4d.fossil", so "ocx-console" never
# matched, and Apps said "Its repository isn't on this phone" beside a
# synced ocx-console clone (maintainer, ocx-console forum 5a5c5b9cba).
byfile=$(find "$ROOT/ios/Stone" -name '*.swift' -exec grep -n -e '[=!]= app\.project' -e 'app\.project [=!]=' {} + \
  | grep 'fileName' | grep -v 'projectName(' || true)
[ -z "$byfile" ] || fail "an app's project is matched by file name: $byfile"
echo "ok: $count apps, each a local module declared in Apps; no screen special to one app"
