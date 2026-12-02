#!/usr/bin/env bash
#
# linux-stuck-sync-test.sh -- builds the bridge as scripts/linux-crosslink-test.sh
# does (run that first: it leaves build/linux-crosslink-test/libfossil_linux.a),
# recompiles only StoneFossil.c, and runs linux-stuck-sync-driver.c.
#
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${REPO_ROOT}/vendor/fossil-src-2.26"
BRIDGE="${REPO_ROOT}/ios/FossilBridge"
LIB="${REPO_ROOT}/build/linux-crosslink-test/libfossil_linux.a"
WORK="${REPO_ROOT}/build/linux-stuck-sync-test"
CC="${CC:-clang}"
if [[ ! -f "${LIB}" ]]; then
  echo "Run scripts/linux-crosslink-test.sh first (it builds ${LIB})." >&2
  exit 1
fi
FLAGS="-g -Os -fno-common -w -I${SRC} -I${SRC}/src -I${SRC}/extsrc -I${SRC}/bld -I${BRIDGE} \
-DFOSSIL_ENABLE_JSON -DFOSSIL_DYNAMIC_BUILD=1 -DHAVE_AUTOCONFIG_H -Dexit=stone_exit"
rm -rf "${WORK}"; mkdir -p "${WORK}/run"
cp "${LIB}" "${WORK}/lib.a"
${CC} ${FLAGS} -c "${BRIDGE}/StoneFossil.c" -o "${WORK}/StoneFossil.o"
ar rcs "${WORK}/lib.a" "${WORK}/StoneFossil.o"
${CC} ${FLAGS} -c "${REPO_ROOT}/scripts/linux-stuck-sync-driver.c" -o "${WORK}/driver.o"
${CC} -o "${WORK}/stuck-sync-test" "${WORK}/driver.o" "${WORK}/lib.a" -lz -ldl -lpthread -lm
export USER=stone
"${WORK}/stuck-sync-test" "${WORK}/run"
