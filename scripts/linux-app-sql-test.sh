#!/usr/bin/env bash
#
# linux-app-sql-test.sh -- an app's `fossil sql` (stone, forum b8f7b45dab).
# Builds as scripts/linux-crosslink-test.sh does (run that first: it leaves
# build/linux-crosslink-test/libfossil_linux.a), then:
#   1. stone_fossil_query_shell must answer as the Fossil CLI's sql does,
#      in .mode list, json and quote, for a set of queries;
#   2. the Console's two imports, in a loop for 5 s beside 4 reader threads
#      and Fossil commands, must keep Stone running and read correctly.
#
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${REPO_ROOT}/vendor/fossil-src-2.26"
BRIDGE="${REPO_ROOT}/ios/FossilBridge"
LIB="${REPO_ROOT}/build/linux-crosslink-test/libfossil_linux.a"
WORK="${REPO_ROOT}/build/linux-app-sql-test"
FOSSIL_CLI="${SRC}/fossil"
CC="${CC:-clang}"
if [[ ! -f "${LIB}" ]]; then
  echo "Run scripts/linux-crosslink-test.sh first (it builds ${LIB})." >&2
  exit 1
fi
FLAGS="-g -Os -fno-common -w -I${SRC} -I${SRC}/src -I${SRC}/extsrc -I${SRC}/bld -I${BRIDGE} \
-DFOSSIL_ENABLE_JSON -DFOSSIL_DYNAMIC_BUILD=1 -DHAVE_AUTOCONFIG_H -Dexit=stone_exit"
rm -rf "${WORK}"; mkdir -p "${WORK}"
${CC} ${FLAGS} -c "${REPO_ROOT}/scripts/linux-app-sql-driver.c" -o "${WORK}/driver.o"
${CC} -o "${WORK}/app-sql-test" "${WORK}/driver.o" "${LIB}" -lz -ldl -lpthread -lm
export USER=stone
REPO="${WORK}/app-sql.fossil"
"${FOSSIL_CLI}" init "${REPO}" >/dev/null

failed=0
for mode in list json quote; do
  for sql in "SELECT value FROM config WHERE name='project-code';" \
             "SELECT login, cap, uid FROM user ORDER BY uid;" \
             "SELECT 1 AS n, 2.5 AS x, NULL AS nul, 'it''s \"q\"' AS t, 'two
lines' AS nl;" \
             "SELECT name FROM config WHERE 0;" \
             "SELECT 1 AS a; SELECT 'b' AS b;" \
             "SELECT 2461377.6228750240098 AS mtime, -0.1 AS small;"; do
    want="$("${FOSSIL_CLI}" sql -R "${REPO}" ".mode ${mode}" "${sql}"; echo .)"
    got="$("${WORK}/app-sql-test" print "${REPO}" "${mode}" "${sql}"; echo .)"
    if [[ "${want}" != "${got}" ]]; then
      echo "DIFFERS in .mode ${mode} for: ${sql}"
      echo "--- Fossil's shell:"; printf '%s\n' "${want%.}"
      echo "--- Stone:"; printf '%s\n' "${got%.}"
      failed=1
    fi
  done
done
# content(), as the Console reads forum posts (forum b8f7b45dab, its 500):
# every artifact of a repository with deltas, full and by prefix, plus none.
CREPO="${WORK}/content.fossil"
"${FOSSIL_CLI}" init "${CREPO}" >/dev/null
( mkdir -p "${WORK}/co" && cd "${WORK}/co" && "${FOSSIL_CLI}" open --nested "${CREPO}" >/dev/null &&
  for i in 1 2 3 4 5; do seq 1 $((i * 400)) > f.txt; "${FOSSIL_CLI}" add f.txt >/dev/null 2>&1 || true
    "${FOSSIL_CLI}" commit -m "change ${i}" --no-warnings >/dev/null; done )
if [[ "$("${FOSSIL_CLI}" sql -R "${CREPO}" "SELECT count(*) FROM delta;")" == "0" ]]; then
  echo "DIFFERS: the content test repository has no deltas"; failed=1
fi
for sql in "SELECT uuid, CAST(content(uuid) AS TEXT) FROM blob ORDER BY rid;" \
           "SELECT CAST(content(substr(uuid,1,12)) AS TEXT) FROM blob ORDER BY rid;"; do
  want="$("${FOSSIL_CLI}" sql -R "${CREPO}" ".mode json" "${sql}"; echo .)"
  got="$("${WORK}/app-sql-test" print "${CREPO}" json "${sql}"; echo .)"
  if [[ "${want}" != "${got}" ]]; then
    echo "DIFFERS for: ${sql}"; printf '%s\n' "--- Fossil's shell:" "${want%.}" "--- Stone:" "${got%.}" | head -20
    failed=1
  fi
done
# A name that matches nothing is NULL here; Fossil's shell quits on it.
if [[ "$("${WORK}/app-sql-test" print "${CREPO}" json "SELECT content('ffffffffffffffff') IS NULL AS none;")" != '[{"none":1}]' ]]; then
  echo "DIFFERS: content() of an unknown name must be NULL"; failed=1
fi

if ! { "${WORK}/app-sql-test" print "${REPO}" json "SELECT nosuch FROM nowhere;" || true; } | grep -q "^Error: "; then
  echo "DIFFERS: a bad query must answer with an Error: line"; failed=1
fi
if ! { "${WORK}/app-sql-test" print "${REPO}" list "ATTACH '${REPO}' AS other; SELECT 1;" || true; } | grep -q "^Error: "; then
  echo "DIFFERS: an app's sql must not ATTACH other files"; failed=1
fi
[[ ${failed} == 0 ]] && echo "PASS: answers match Fossil's shell in .mode list, json and quote."

# The bridge's SHA3-256, which forum_post names posts by, against Fossil's.
for size in 0 3 135 136 137 272 100000; do
  head -c "${size}" /dev/urandom > "${WORK}/hash.bin"
  want="$("${FOSSIL_CLI}" sha3sum "${WORK}/hash.bin" | cut -c1-64)"
  got="$("${WORK}/app-sql-test" sha3 "${WORK}/hash.bin")"
  [[ "${want}" == "${got}" ]] || { echo "DIFFERS: SHA3-256 of ${size} bytes"; failed=1; }
done
printf '# Post\n\nA [link](https://example.com) and **bold** text.\n' > "${WORK}/post.md"
"${WORK}/app-sql-test" markdown "${REPO}" "${WORK}/post.md" 200 || failed=1
"${WORK}/app-sql-test" stress "${REPO}" 5
exit ${failed}
