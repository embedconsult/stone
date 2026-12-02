#!/bin/sh
# Bundles each app pinned in ios/apps.pin into ios/Stone/Apps/NAME/
# (app.wasm and release.txt, which PluginHost reads), for Xcode Cloud's
# ci_post_clone.sh. Stops with an error unless every download matches its
# pin: the module's SHA-256, and an inventory that lists that SHA-256 for
# app.wasm and the pinned check-in.
#
#   scripts/fetch-apps.sh [PIN [APPS_DIR]]
#
# Plan: stone forum df2aca7b58 step 2. Tested by scripts/test-fetch-apps.sh.
set -eu
pin=${1:-ios/apps.pin}
apps=${2:-ios/Stone/Apps}

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

fail() { echo "fetch-apps: $*" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
count=0
while read -r name project code checkin sum module inventory extra; do
  case "$name" in ''|'#'*) continue ;; esac
  [ -n "$inventory" ] && [ -z "${extra:-}" ] || fail "$name: a pin line has seven fields"
  echo "$name" | grep -Eq '^[a-z][a-z0-9-]*$' || fail "$name: not an app name"
  echo "$code" | grep -Eq '^([0-9a-f]{40}|[0-9a-f]{64})$' || fail "$name: project code is not 40 or 64 hex digits"
  echo "$checkin" | grep -Eq '^([0-9a-f]{40}|[0-9a-f]{64})$' || fail "$name: check-in is not a full hash"
  echo "$sum" | grep -Eq '^[0-9a-f]{64}$' || fail "$name: sha256 is not a SHA-256"
  curl -fsSL --proto '=https,file' --proto-redir '=https' -o "$work/app.wasm" "$module" || fail "$name: couldn't download $module"
  curl -fsSL --proto '=https,file' --proto-redir '=https' -o "$work/inventory" "$inventory" || fail "$name: couldn't download $inventory"
  got=$(sha256 "$work/app.wasm")
  [ "$got" = "$sum" ] || fail "$name: app.wasm is $got, the pin says $sum"
  grep -Eq "^$sum[[:space:]]+\*?(.*/)?app\.wasm\$" "$work/inventory" \
    || fail "$name: the inventory doesn't list $sum for app.wasm"
  # The check-in is named in the inventory, or by the release folder both
  # files sit in (OCX's wasm/NAME/CHECKIN12/), a prefix of the pinned hash.
  folder=$(basename "$(dirname "$module")")
  ifolder=$(basename "$(dirname "$inventory")")
  if ! grep -Fq "$checkin" "$work/inventory"; then
    case "$checkin" in
      "$folder"*) [ "$folder" = "$ifolder" ] && [ ${#folder} -ge 12 ] \
        || fail "$name: the inventory doesn't name check-in $checkin" ;;
      *) fail "$name: the inventory doesn't name check-in $checkin" ;;
    esac
  fi
  # The pinned project code is the guard; a release that names one must
  # name the same (OCX's release builder is to add the line).
  listed=$(awk '$1 == "project-code" { print $2 }' "$work/inventory")
  [ -z "$listed" ] || [ "$listed" = "$code" ] || fail "$name: the release names project code $listed, the pin says $code"
  mkdir -p "$apps/$name"
  cp "$work/app.wasm" "$apps/$name/app.wasm"
  printf 'project %s\nproject-code %s\ncheck-in %s\n%s  app.wasm\n' "$project" "$code" "$checkin" "$sum" > "$apps/$name/release.txt"
  echo "fetch-apps: $name $sum from $project $checkin"
  count=$((count + 1))
done < "$pin"
echo "fetch-apps: $count app(s) bundled"
