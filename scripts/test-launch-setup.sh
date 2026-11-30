#!/bin/sh
# test-launch-setup.sh: Fossil's trust store (SSL_CERT_FILE), home
# (FOSSIL_HOME) and user must be set in StoneApp.init(), before the
# background tasks are registered, not when the first screen appears.
#
# Why: iOS can launch Stone in the background for a BGTask with no screen
# at all, so a WindowGroup .task never runs. Such a sync had no CA bundle,
# and Fossil said "Unable to verify SSL cert from ollama.openbeagle.org"
# (stone forum 03cd8771ae and 8b68e68da8, Nov 29 8:43 pm, intermittent:
# it only failed when the background task launched Stone).
set -eu
APP="${1:-ios/Stone/StoneApp.swift}"
fail() { echo "FAIL: $*" >&2; exit 1; }
line() { grep -n -F "$1" "$APP" | head -1 | cut -d: -f1; }
init=$(line "init() {")
setup=$(line "FossilEngine.configureProcess(")
register=$(line "BackgroundSyncScheduler.register()")
body=$(line "var body: some Scene")
[ -n "$init" ] && [ -n "$register" ] && [ -n "$body" ] || fail "can't find init(), register() or body in $APP"
[ -n "$setup" ] || fail "FossilEngine.configureProcess( is never called in $APP"
[ "$init" -lt "$setup" ] && [ "$setup" -lt "$register" ] || fail "configureProcess must run in init() before BackgroundSyncScheduler.register() ($APP lines $setup, $register)"
late=$(sed -n "${body},\$p" "$APP" | grep -c -E 'setCACertificate|setHome\(' || true)
[ "$late" -eq 0 ] || fail "the CA bundle or home is still set after the first screen in $APP"
echo "ok: Fossil's trust store, home and user are set in init(), before background tasks"
