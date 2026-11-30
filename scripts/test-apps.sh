#!/bin/sh
# test-apps.sh: every app is declared the same way, in the Apps folder,
# and no screen carries a button or address special to one app.
#
# Each ios/Stone/Apps/NAME/release.txt names its project and either a
# bundled module ("SHA256  app.wasm", matching the file) or a page on its
# project's server ("remote PATH", relative to the project's address).
# The Console is such an app: "remote" until its app.wasm is bundled.
#
# Why: the maintainer, ocx-console forum 586d96be39: "why is this the place
# it enters the UI? Is this an app? why would an app show under
# conversations? seems like a total lack of generalization and
# orthogonality." (stone forum a12d40ff97)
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
  sum=$(awk '$2 == "app.wasm" { print $1 }' "$rel")
  remote=$(awk '$1 == "remote" { print $2 }' "$rel")
  if [ -n "$sum" ]; then
    [ -f "$dir/app.wasm" ] || fail "$name: release.txt lists app.wasm, but there's none"
    actual=$(sha256 "$dir/app.wasm")
    [ "$actual" = "$sum" ] || fail "$name: app.wasm doesn't match release.txt"
  elif [ -n "$remote" ]; then
    case "$remote" in
      /*|*://*|*..*) fail "$name: remote must be a path under the project's address, not $remote" ;;
    esac
  else
    fail "$name: release.txt has neither app.wasm nor remote"
  fi
  count=$((count + 1))
done
[ -f "$APPS/console/release.txt" ] || fail "the Console isn't in Apps"
special=$(find "$ROOT/ios/Stone" -name '*.swift' -exec grep -l -e 'ocx2-cgi/app/console' -e 'consoleURL' {} + || true)
[ -z "$special" ] || fail "an app's address is built into a screen: $special"
echo "ok: $count apps, each declared in Apps; no screen special to one app"
