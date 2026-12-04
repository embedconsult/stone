#!/usr/bin/env bash
#
# fetch-libressl.sh — download and unpack the pinned LibreSSL source tree.
#
# Single purpose: place a clean LibreSSL portable source tree under vendor/.
# LibreSSL provides Fossil's TLS layer (src/http_ssl.c uses the OpenSSL API,
# which LibreSSL implements) so clone/sync over https:// works.
#
# Skips re-extracting if ${SRC_DIR} already exists, since the version is
# pinned in the path -- a version bump gets a new SRC_DIR automatically, so an
# existing one is always the right content. Set FORCE=1 to re-extract anyway.
#
set -euo pipefail

LIBRESSL_VERSION="4.1.0"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR_DIR="${REPO_ROOT}/vendor"
SRC_DIR="${VENDOR_DIR}/libressl-${LIBRESSL_VERSION}"
TARBALL="${VENDOR_DIR}/libressl-src.tar.gz"
# cdn.openbsd.org: ftp.openbsd.org stopped answering HTTPS (Dec 3, Xcode
# Cloud's ci_post_clone.sh exited 35). The SHA-256 is OpenBSD's own, from
# its SHA256 file on cdn.openbsd.org and on the ftp.fau.de mirror, which agree.
URL="https://cdn.openbsd.org/pub/OpenBSD/LibreSSL/libressl-${LIBRESSL_VERSION}.tar.gz"
SHA256="0f71c16bd34bdaaccdcb96a5d94a4921bfb612ec6e0eba7a80d8854eefd8bb61"

if [[ -d "${SRC_DIR}" && -z "${FORCE:-}" ]]; then
  echo "LibreSSL source already present at ${SRC_DIR}  (set FORCE=1 to re-extract)"
  exit 0
fi

mkdir -p "${VENDOR_DIR}"

if [[ ! -f "${TARBALL}" ]]; then
  echo "Downloading LibreSSL ${LIBRESSL_VERSION} source..."
  curl -fsSL --max-time 300 --retry 3 --retry-delay 5 -o "${TARBALL}" "${URL}" \
    || { rc=$?; echo "$(basename "$0"): curl exit ${rc} downloading ${URL}" >&2; exit "${rc}"; }
fi

GOT="$( (shasum -a 256 "${TARBALL}" 2>/dev/null || sha256sum "${TARBALL}") | awk '{print $1}')"
if [[ "${GOT}" != "${SHA256}" ]]; then
  echo "LibreSSL tarball SHA-256 is ${GOT}, expected ${SHA256}" >&2
  exit 1
fi

echo "Extracting into ${SRC_DIR}..."
rm -rf "${SRC_DIR}"
tar -xzf "${TARBALL}" -C "${VENDOR_DIR}"

echo "Done. LibreSSL source at: ${SRC_DIR}"
