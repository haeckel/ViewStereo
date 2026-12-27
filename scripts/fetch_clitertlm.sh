#!/usr/bin/env bash
# Fetch and extract the official arm64 thin slice of CLiteRTLM_mac.xcframework (v0.21.0)
# into ViewStereo/Vendor/CLiteRTLM_mac/ (excluded from Git).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VIEWSTEREO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
VENDOR_DIR="${VIEWSTEREO_ROOT}/Vendor/CLiteRTLM_mac"

VERSION="v0.21.0"
ZIP_URL="https://github.com/google-ai-edge/LiteRT-LM/releases/download/${VERSION}/CLiteRTLM_mac.xcframework.zip"
EXPECTED_SHA256="66eaa42dd57674203788a013d002fc6ac16da82a2608b84ebe25f98ac5da224e"
STAMP_FILE="${VENDOR_DIR}/.version_stamp"

if [[ -f "${VENDOR_DIR}/libCLiteRTLM_mac.dylib" && -f "${VENDOR_DIR}/Headers/CLiteRTLM/engine.h" && -f "${STAMP_FILE}" ]]; then
  if [[ "$(cat "${STAMP_FILE}")" == "${VERSION}:${EXPECTED_SHA256}:arm64" ]]; then
    echo "[fetch_clitertlm] Already up to date: ${VENDOR_DIR} (${VERSION}, arm64 thin)"
    exit 0
  fi
fi

WORK_DIR="$(mktemp -d /tmp/clitertlm_fetch.XXXXXX)"
cleanup() { rm -rf "${WORK_DIR}"; }
trap cleanup EXIT

ZIP_PATH="${WORK_DIR}/CLiteRTLM_mac.xcframework.zip"

if [[ -n "${CLITERTLM_ZIP_CACHE:-}" && -f "${CLITERTLM_ZIP_CACHE}" ]]; then
  echo "[fetch_clitertlm] Using cached zip: ${CLITERTLM_ZIP_CACHE}"
  cp -f "${CLITERTLM_ZIP_CACHE}" "${ZIP_PATH}"
else
  echo "[fetch_clitertlm] Downloading ${ZIP_URL} ..."
  curl -fL --retry 3 "${ZIP_URL}" -o "${ZIP_PATH}"
fi

ACTUAL_SHA256="$(shasum -a 256 "${ZIP_PATH}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]]; then
  echo "[fetch_clitertlm] ERROR: SHA-256 mismatch!" >&2
  echo "  expected: ${EXPECTED_SHA256}" >&2
  echo "  actual  : ${ACTUAL_SHA256}" >&2
  exit 1
fi
echo "[fetch_clitertlm] SHA-256 verified (${ACTUAL_SHA256})"

unzip -q -o "${ZIP_PATH}" -d "${WORK_DIR}/unpacked"
SLICE_DIR="${WORK_DIR}/unpacked/CLiteRTLM_mac.xcframework/macos-arm64_x86_64"

rm -rf "${VENDOR_DIR}"
mkdir -p "${VENDOR_DIR}/Headers"

echo "[fetch_clitertlm] Extracting arm64 thin slice..."
lipo -thin arm64 "${SLICE_DIR}/libCLiteRTLM_mac.dylib" -output "${VENDOR_DIR}/libCLiteRTLM_mac.dylib"
chmod 755 "${VENDOR_DIR}/libCLiteRTLM_mac.dylib"
cp -R "${SLICE_DIR}/Headers/CLiteRTLM" "${VENDOR_DIR}/Headers/CLiteRTLM"
echo "${VERSION}:${EXPECTED_SHA256}:arm64" > "${STAMP_FILE}"

echo "[fetch_clitertlm] Installed to ${VENDOR_DIR}"
ls -lh "${VENDOR_DIR}/libCLiteRTLM_mac.dylib"
