#!/usr/bin/env bash
# Ad-hoc signs a Release macOS wBlock.app bundle (stripping paid-only CloudKit
# entitlements via wBlock-DirectDistribution.entitlements) and packages it into
# a symlink-safe .zip archive via `ditto` for local Mac testing.
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <path/to/wBlock.app> <output/wBlock-macOS.zip>" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_APP="$1"
OUT_ZIP="$2"

if [[ ! -d "${SRC_APP}" ]]; then
  echo "Source app bundle not found: ${SRC_APP}" >&2
  exit 1
fi

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "${STAGE_DIR}"' EXIT
STAGE_APP="${STAGE_DIR}/wBlock.app"

echo "Staging wBlock.app…"
ditto "${SRC_APP}" "${STAGE_APP}"

# Strip any stale provisioning profile so ad-hoc signatures never conflict with it.
rm -f "${STAGE_APP}/Contents/embedded.provisionprofile"

sign_adhoc() {
  local item_path="$1"
  local entitlements_path="${2:-}"
  if [[ -n "${entitlements_path}" && -f "${entitlements_path}" ]]; then
    codesign --force --sign - --entitlements "${entitlements_path}" "${item_path}"
  else
    codesign --force --sign - "${item_path}"
  fi
}

echo "Ad-hoc signing embedded frameworks and libraries…"
if [[ -d "${STAGE_APP}/Contents/Frameworks" ]]; then
  while IFS= read -r -d '' framework_item; do
    sign_adhoc "${framework_item}"
  done < <(find "${STAGE_APP}/Contents/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0)
fi

echo "Ad-hoc signing embedded XPC services…"
if [[ -d "${STAGE_APP}/Contents/XPCServices" ]]; then
  while IFS= read -r -d '' xpc; do
    sign_adhoc "${xpc}" "${ROOT_DIR}/FilterUpdateService/FilterUpdateService.entitlements"
  done < <(find "${STAGE_APP}/Contents/XPCServices" -maxdepth 1 -name "*.xpc" -print0)
fi

echo "Ad-hoc signing embedded Safari extensions…"
if [[ -d "${STAGE_APP}/Contents/PlugIns" ]]; then
  while IFS= read -r -d '' appex; do
    if [[ -d "${appex}/Contents/Frameworks" ]]; then
      while IFS= read -r -d '' nested; do
        sign_adhoc "${nested}"
      done < <(find "${appex}/Contents/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0)
    fi

    appex_name="$(basename "${appex}" .appex)"
    entitlements=""
    case "${appex_name}" in
      "wBlock Ads") entitlements="${ROOT_DIR}/wBlock Ads/wBlock_Ads.entitlements" ;;
      "wBlock Scripts") entitlements="${ROOT_DIR}/wBlock Scripts/wBlock Scripts.entitlements" ;;
      "wBlock Security") entitlements="${ROOT_DIR}/wBlock Security/wBlock_Security.entitlements" ;;
      "wBlock Foreign") entitlements="${ROOT_DIR}/wBlock Foreign/wBlock_Foreign.entitlements" ;;
      "wBlock Custom") entitlements="${ROOT_DIR}/wBlock Custom/wBlock_Custom.entitlements" ;;
      "wBlock Privacy") entitlements="${ROOT_DIR}/wBlock Privacy/wBlock_Privacy.entitlements" ;;
    esac
    sign_adhoc "${appex}" "${entitlements}"
  done < <(find "${STAGE_APP}/Contents/PlugIns" -maxdepth 1 -name "*.appex" -print0)
fi

echo "Ad-hoc signing helper executables…"
main_executable_name="$(basename "${STAGE_APP}" .app)"
if [[ -d "${STAGE_APP}/Contents/MacOS" ]]; then
  while IFS= read -r -d '' helper; do
    helper_name="$(basename "${helper}")"
    if [[ "${helper_name}" == "${main_executable_name}" ]]; then
      continue
    fi
    entitlements=""
    case "${helper_name}" in
      "FilterUpdateAgent") entitlements="${ROOT_DIR}/FilterUpdateAgent/FilterUpdateAgent.entitlements" ;;
    esac
    sign_adhoc "${helper}" "${entitlements}"
  done < <(find "${STAGE_APP}/Contents/MacOS" -maxdepth 1 -type f -perm -111 -print0)
fi

echo "Ad-hoc signing embedded login items…"
if [[ -d "${STAGE_APP}/Contents/Library/LoginItems" ]]; then
  while IFS= read -r -d '' login_item; do
    if [[ -d "${login_item}/Contents/Frameworks" ]]; then
      while IFS= read -r -d '' nested; do
        sign_adhoc "${nested}"
      done < <(find "${login_item}/Contents/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0)
    fi
    login_item_name="$(basename "${login_item}" .app)"
    entitlements=""
    case "${login_item_name}" in
      "FilterUpdateLoginItem") entitlements="${ROOT_DIR}/FilterUpdateLoginItem/FilterUpdateLoginItem.entitlements" ;;
    esac
    sign_adhoc "${login_item}" "${entitlements}"
  done < <(find "${STAGE_APP}/Contents/Library/LoginItems" -maxdepth 1 -name "*.app" -print0)
fi

echo "Ad-hoc signing main app bundle (direct-distribution entitlements without CloudKit)…"
sign_adhoc "${STAGE_APP}" "${ROOT_DIR}/wBlock/wBlock-DirectDistribution.entitlements"

echo "Verifying deep strict signature…"
codesign --verify --deep --strict --verbose=2 "${STAGE_APP}"
codesign -d --entitlements - "${STAGE_APP}" 2>&1 | head -n 40

echo "Verifying Apple Silicon (arm64-only) architecture…"
binary_archs="$(lipo -archs "${STAGE_APP}/Contents/MacOS/wBlock")"
echo "Detected architectures: ${binary_archs}"
if [[ "${binary_archs}" != "arm64" ]]; then
  echo "ERROR: Expected Apple Silicon arm64-only binary, got: ${binary_archs}" >&2
  exit 1
fi

echo "Verifying AVKit linkage (ensuring _AVKit_SwiftUI is not referenced)…"
otool -L "${STAGE_APP}/Contents/MacOS/wBlock" | grep -i avkit || true
if nm -u "${STAGE_APP}/Contents/MacOS/wBlock" 2>/dev/null | grep -qF "14_AVKit_SwiftUI"; then
  echo "ERROR: wBlock still references _AVKit_SwiftUI symbols!" >&2
  exit 1
fi

mkdir -p "$(dirname "${OUT_ZIP}")"
rm -f "${OUT_ZIP}"
echo "Packaging ${OUT_ZIP}…"
ditto -c -k --sequesterRsrc --keepParent "${STAGE_APP}" "${OUT_ZIP}"
ls -lh "${OUT_ZIP}"
