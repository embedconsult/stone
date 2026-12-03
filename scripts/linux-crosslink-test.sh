#!/usr/bin/env bash
#
# linux-crosslink-test.sh -- reproduces ticket 3a4b6c6bb8 (SIGABRT in
# manifest_crosslink_begin on the phone's second sync of a session) on
# Linux, without needing an iOS device or a live remote server.
#
# Linux counterpart to scripts/mac-demo.sh: compiles the same StoneFossil.c
# shim the iOS app embeds against a native Linux build of the vendored
# Fossil core (same source tree, same -Dexit=stone_exit embedding flags),
# then runs two drivers against it:
#
#   linux-crosslink-test-driver.c          mechanism-level: directly calls
#     manifest_crosslink_begin() + db_force_rollback() without the paired
#     end(), simulating what ANY fossil_fatal() mid-crosslink leaves
#     behind, then runs ordinary invocations afterward.
#   linux-crosslink-realsync-driver.c      command-level: the real `sync`
#     command against a real embedded loopback server, once with a wrong
#     password (a genuine, offline-reproducible client_sync failure) and
#     twice more with the correct one.
#   linux-ticket-cache-driver.c            ticket 11018cb484's stale
#     per-process ticket-field cache across two repos with different schemas.
#   linux-mainmenu-driver.c                each repository's pages show
#                                          its own main menu.
#   linux-cards-driver.c                   stone_fossil_card() -- the
#     console's cards -- against OCX's shared examples in
#     scripts/card-examples, before and after `fossil rebuild`.
#   linux-query-driver.c                   ticket f0c612c027's
#     stone_fossil_query() -- MaintainerRequestScanner's read path -- against
#     a real .fossil file, using Fossil's own bundled SQLite exclusively.
#
# See each driver's own comments for why each step is there.
#
# Usage:
#   scripts/linux-crosslink-test.sh
#
# Exit 0 (and prints PASS twice) only if every post-leak fossil_main()
# invocation, in both drivers, completes without aborting the process.
#
set -euo pipefail

FOSSIL_VERSION="2.26"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${REPO_ROOT}/vendor/fossil-src-${FOSSIL_VERSION}"
BRIDGE="${REPO_ROOT}/ios/FossilBridge"
WORK="${REPO_ROOT}/build/linux-crosslink-test"

if [[ ! -f "${SRC}/bld/page_index.h" || ! -f "${SRC}/autoconfig.h" ]]; then
  echo "Generated sources missing. Run scripts/gen-fossil-sources.sh first." >&2
  exit 1
fi
if ! grep -q "STONE:" "${SRC}/src/cgi.c"; then
  echo "scripts/fossil-inprocess.patch not applied to ${SRC}." >&2
  echo "Run scripts/gen-fossil-sources.sh (it applies the patch) first." >&2
  exit 1
fi

rm -rf "${WORK}"
mkdir -p "${WORK}/obj" "${WORK}/run"

# --- Flag groups (same as scripts/mac-demo.sh, verbatim from src/main.mk,
# minus the macOS-only -isysroot bits) -----------------------------------
SQLITE_OPTIONS="-DNDEBUG=1 -DSQLITE_DQS=0 -DSQLITE_THREADSAFE=2 \
-DSQLITE_DEFAULT_MEMSTATUS=0 -DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 \
-DSQLITE_LIKE_DOESNT_MATCH_BLOBS -DSQLITE_OMIT_DECLTYPE -DSQLITE_OMIT_DEPRECATED \
-DSQLITE_OMIT_PROGRESS_CALLBACK -DSQLITE_OMIT_SHARED_CACHE \
-DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_MAX_EXPR_DEPTH=0 \
-DSQLITE_ENABLE_LOCKING_STYLE=0 -DSQLITE_DEFAULT_FILE_FORMAT=4 \
-DSQLITE_ENABLE_DBSTAT_VTAB -DSQLITE_ENABLE_EXPLAIN_COMMENTS \
-DSQLITE_ENABLE_FTS4 -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_MATH_FUNCTIONS \
-DSQLITE_ENABLE_STMTVTAB -DSQLITE_HAVE_ZLIB -DSQLITE_ENABLE_DBPAGE_VTAB \
-DSQLITE_TRUSTED_SCHEMA=0 -DHAVE_USLEEP"
SHELL_OPTIONS="${SQLITE_OPTIONS} -Dmain=sqlite3_shell -DSQLITE_SHELL_IS_UTF8=1 \
-DSQLITE_OMIT_LOAD_EXTENSION=1 -DUSE_SYSTEM_SQLITE=0 \
-DSQLITE_SHELL_DBNAME_PROC=sqlcmd_get_dbname -DSQLITE_SHELL_INIT_PROC=sqlcmd_init_proc"
PIKCHR_OPTIONS="-DPIKCHR_TOKEN_LIMIT=10000"
# -Dexit=stone_exit: redirect Fossil's per-request exit() into the shim's
# longjmp so the in-process server survives requests (see StoneFossil.c) --
# the same flag the real iOS build uses, so this test exercises the actual
# embedding mechanism, not a stand-in for it.
FOSSIL_OPTIONS="-DFOSSIL_ENABLE_JSON -DFOSSIL_DYNAMIC_BUILD=1 -DHAVE_AUTOCONFIG_H -Dexit=stone_exit"
INCLUDES="-I${SRC} -I${SRC}/src -I${SRC}/extsrc -I${SRC}/bld -I${BRIDGE}"
COMMON="-g -Os -fno-common -w ${INCLUDES}"

CC="${CC:-clang}"
OBJ="${WORK}/obj"

echo "Compiling Fossil core for Linux (patched, ~1 min)..."
${CC} ${COMMON} ${SQLITE_OPTIONS} -c "${SRC}/extsrc/sqlite3.c"           -o "${OBJ}/sqlite3.o"
${CC} ${COMMON} ${SHELL_OPTIONS}  -c "${SRC}/extsrc/shell.c"             -o "${OBJ}/shell.o"
${CC} ${COMMON} ${PIKCHR_OPTIONS} -c "${SRC}/extsrc/pikchr.c"            -o "${OBJ}/pikchr.o"
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${SRC}/extsrc/cson_amalgamation.c" -o "${OBJ}/cson.o"
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${SRC}/extsrc/linenoise.c"        -o "${OBJ}/linenoise.o"
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${SRC}/src/th.c"      -o "${OBJ}/th.o"
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${SRC}/src/th_lang.c" -o "${OBJ}/th_lang.o"
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${SRC}/src/th_tcl.c"  -o "${OBJ}/th_tcl.o"
for f in "${SRC}"/bld/*_.c; do
  extra=""
  [[ "$(basename "${f}")" == "main_.c" ]] && extra="-Dmain=fossil_cli_main"
  ${CC} ${COMMON} ${FOSSIL_OPTIONS} ${extra} -c "${f}" -o "${OBJ}/$(basename "${f}" .c).o"
done
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${BRIDGE}/StoneFossil.c" -o "${OBJ}/StoneFossil.o"
ar rcs "${WORK}/libfossil_linux.a" "${OBJ}"/*.o

echo "Linking crosslink-test drivers..."
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${REPO_ROOT}/scripts/linux-crosslink-test-driver.c" -o "${OBJ}/driver.o"
${CC} -o "${WORK}/crosslink-test" "${OBJ}/driver.o" "${WORK}/libfossil_linux.a" -lz -ldl -lpthread -lm
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${REPO_ROOT}/scripts/linux-crosslink-realsync-driver.c" -o "${OBJ}/realsync-driver.o"
${CC} -o "${WORK}/crosslink-realsync-test" "${OBJ}/realsync-driver.o" "${WORK}/libfossil_linux.a" -lz -ldl -lpthread -lm
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${REPO_ROOT}/scripts/linux-crosslink-server-helper.c" -o "${OBJ}/server-helper.o"
${CC} -o "${WORK}/crosslink-server-helper" "${OBJ}/server-helper.o" "${WORK}/libfossil_linux.a" -lz -ldl -lpthread -lm
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${REPO_ROOT}/scripts/linux-ticket-cache-driver.c" -o "${OBJ}/ticket-cache-driver.o"
${CC} -o "${WORK}/ticket-cache-test" "${OBJ}/ticket-cache-driver.o" "${WORK}/libfossil_linux.a" -lz -ldl -lpthread -lm
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${REPO_ROOT}/scripts/linux-query-driver.c" -o "${OBJ}/query-driver.o"
${CC} -o "${WORK}/query-test" "${OBJ}/query-driver.o" "${WORK}/libfossil_linux.a" -lz -ldl -lpthread -lm
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${REPO_ROOT}/scripts/linux-query-stress-driver.c" -o "${OBJ}/query-stress-driver.o"
${CC} -o "${WORK}/query-stress-test" "${OBJ}/query-stress-driver.o" "${WORK}/libfossil_linux.a" -lz -ldl -lpthread -lm
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${REPO_ROOT}/scripts/linux-query-lock-driver.c" -o "${OBJ}/query-lock-driver.o"
${CC} -o "${WORK}/query-lock-test" "${OBJ}/query-lock-driver.o" "${WORK}/libfossil_linux.a" -lz -ldl -lpthread -lm

${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${REPO_ROOT}/scripts/linux-mainmenu-driver.c" -o "${OBJ}/mainmenu-driver.o"
${CC} -o "${WORK}/mainmenu-test" "${OBJ}/mainmenu-driver.o" "${WORK}/libfossil_linux.a" -lz -ldl -lpthread -lm
${CC} ${COMMON} ${FOSSIL_OPTIONS} -c "${REPO_ROOT}/scripts/linux-cards-driver.c" -o "${OBJ}/cards-driver.o"
${CC} -o "${WORK}/cards-test" "${OBJ}/cards-driver.o" "${WORK}/libfossil_linux.a" -lz -ldl -lpthread -lm

echo "Running mechanism-level reproduction..."
"${WORK}/crosslink-test" "${WORK}/run"

echo
echo "Running ticket-field-cache reproduction (ticket 11018cb484)..."
bash "${REPO_ROOT}/scripts/linux-ticket-cache-setup.sh" "${WORK}/run-tkcache"
"${WORK}/ticket-cache-test" "${WORK}/run-tkcache/repoA.fossil" "${WORK}/run-tkcache/repoB.fossil"

echo
echo "Running stone_fossil_query reproduction (ticket f0c612c027)..."
mkdir -p "${WORK}/run-query"
"${WORK}/query-test" "${WORK}/run-query"

echo
echo "Running main-menu check (forum 405152d5b2): each repository its own menu..."
mkdir -p "${WORK}/run-mainmenu"
"${WORK}/mainmenu-test" "${WORK}/run-mainmenu"

echo
echo "Running stone_fossil_card against OCX's card examples..."
# Each example's build.sh uses `fossil` from PATH: the generated 2.26 CLI,
# the version the app embeds. Answers must not change after a rebuild.
# build.sh opens a checkout, which Fossil refuses inside this one, so the
# examples are built outside it.
CARDS_RUN="$(mktemp -d "${TMPDIR:-/tmp}/stone-cards-XXXXXX")"
for example in "${REPO_ROOT}"/scripts/card-examples/*/; do
  built="${CARDS_RUN}/$(basename "${example}")"
  mkdir -p "${built}"
  (export USER=stone PATH="${SRC}:${PATH}"; sh "${example}build.sh" "${built}")
  "${WORK}/cards-test" "${example}" "${built}"
  for repo in "${built}"/*.fossil; do "${SRC}/fossil" rebuild -R "${repo}" >/dev/null; done
  "${WORK}/cards-test" "${example}" "${built}"
done
rm -rf "${CARDS_RUN}"

echo
echo "Running real-command (sync) reproduction..."
mkdir -p "${WORK}/run-realsync"
SERVER_REPO="${WORK}/run-realsync/server.fossil"
# Ordinary standalone fossil CLI (no -Dexit=stone_exit) built as a side
# effect of gen-fossil-sources.sh's ./configure && make -- fine for one-shot
# setup commands that exit normally, no embedding needed here.
FOSSIL_CLI="${SRC}/fossil"
# This sandbox has no resolvable OS user identity (no USER/LOGNAME env,
# unlike a real login shell), and the standalone CLI -- unlike
# StoneFossil.c's stone_init_env(), which seeds this for every embedded
# call -- doesn't default one on its own.
export USER=stone
"${FOSSIL_CLI}" init "${SERVER_REPO}" >/dev/null
# "stone" is the admin user init creates automatically (full Setup
# capability already) -- just override its random initial password with
# a known one for the client to log in with.
"${FOSSIL_CLI}" user password stone correcthorse -R "${SERVER_REPO}"

# The server MUST be a separate process from the client -- see
# linux-crosslink-server-helper.c's doc for why (StoneFossil.c's single
# non-recursive lock deadlocks a client syncing against a same-process
# server).
"${WORK}/crosslink-server-helper" "${SERVER_REPO}" > "${WORK}/server-port.txt" &
SERVER_PID=$!
trap 'kill "${SERVER_PID}" 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do
  if [[ -s "${WORK}/server-port.txt" ]]; then break; fi
  sleep 0.1
done
SERVER_PORT="$(cat "${WORK}/server-port.txt")"
if [[ -z "${SERVER_PORT}" ]]; then
  echo "ERROR: server helper never printed a port." >&2
  exit 1
fi
echo "server helper (pid ${SERVER_PID}) listening on 127.0.0.1:${SERVER_PORT}"

"${WORK}/crosslink-realsync-test" "${WORK}/run-realsync" "${SERVER_PORT}"
kill "${SERVER_PID}" 2>/dev/null || true
trap - EXIT

# Queries on other threads while Fossil runs: crashed with SQLITE_THREADSAFE=0.
echo "Concurrency: stone_fossil_query on 4 threads alongside Fossil for 5 s..."
"${WORK}/query-stress-test" "${SERVER_REPO}" 5
echo "PASS: concurrent queries and Fossil runs, no crash."

# Queries while Fossil writes: a read landing in a COMMIT failed at once, and its
# error went into the writing command's output, where it read as a failed sync.
echo "Concurrency: stone_fossil_query and stone_fossil_card on 4 threads alongside Fossil writing for 5 s..."
cp "${SERVER_REPO}" "${WORK}/query-lock.fossil"
"${WORK}/query-lock-test" "${WORK}/query-lock.fossil" 5
echo "PASS: reads wait out a write, and no read's error reaches the writer's output."

echo
echo "Stalled sync (forum bf03cfb54e): a sync with no data from its server ends and says why..."
bash "${REPO_ROOT}/scripts/linux-stuck-sync-test.sh"

echo
echo "App sql (forum b8f7b45dab): an app's fossil sql is answered without Fossil's shell, and never ends Stone..."
bash "${REPO_ROOT}/scripts/linux-app-sql-test.sh"
