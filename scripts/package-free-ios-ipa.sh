#!/usr/bin/env bash
# Packages a Release iOS device wBlock.app bundle into a 2-App-ID free-sideloadable
# IPA (`wBlock-iOS-free.ipa`) designed for SideStore / AltStore / Sideloadly / Xcode
# with a free Apple ID, coexisting cleanly alongside the official App Store wBlock app.
#
# Key transformations:
# 1. Keeps ONLY `wBlock Scripts iOS.appex` in PlugIns/ (2 App IDs total: main app +
#    Safari Web Extension) so it fits easily inside Apple's 10-App-ID free-account limit.
# 2. Strips paid-only iCloud/CloudKit entitlements and re-signs ad-hoc with only an
#    isolated personal App Group (`group.skula.wBlock.personal`) so SideStore/AltStore
#    automatically provisions a shared container via ALTAppGroups while no-group signers
#    (Xcode Personal Team / Sideloadly) fall back cleanly to local pasteboard handoff.
# 3. Switches Bundle ID (`skula.wBlock.personal`), Display Name (`wBlock Personal`),
#    Safari extension name (`wBlock Personal`), and custom URL scheme (`wblockfree://`)
#    so it installs side-by-side with App Store `wBlock` (`skula.wBlock`, `wblockapp://`)
#    without any bundle ID, App Group, or URL-scheme collision.
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <path/to/Release-iphoneos/wBlock.app> <output/wBlock-iOS-free.ipa>" >&2
  exit 2
fi

SRC_APP="$1"
OUT_IPA_RAW="$2"

PERSONAL_BUNDLE_ID="${WBLOCK_FREE_BUNDLE_ID:-skula.wBlock.personal}"
PERSONAL_DISPLAY_NAME="${WBLOCK_FREE_DISPLAY_NAME:-wBlock Personal}"
PERSONAL_URL_SCHEME="${WBLOCK_FREE_URL_SCHEME:-wblockfree}"
PERSONAL_APP_GROUP="${WBLOCK_FREE_APP_GROUP:-group.skula.wBlock.personal}"
SCRIPTS_APPEX_NAME="wBlock Scripts iOS.appex"
PERSONAL_SCRIPTS_BUNDLE_ID="${PERSONAL_BUNDLE_ID}.wBlock-Scripts--iOS-"

if [[ ! -d "${SRC_APP}" ]]; then
  echo "Source iOS app bundle not found: ${SRC_APP}" >&2
  exit 1
fi

mkdir -p "$(dirname "${OUT_IPA_RAW}")"
OUT_IPA="$(cd "$(dirname "${OUT_IPA_RAW}")" && pwd)/$(basename "${OUT_IPA_RAW}")"

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "${STAGE_DIR}"' EXIT
PAYLOAD_DIR="${STAGE_DIR}/Payload"
STAGE_APP="${PAYLOAD_DIR}/wBlock.app"
mkdir -p "${PAYLOAD_DIR}"

echo "Staging iOS wBlock.app…"
ditto "${SRC_APP}" "${STAGE_APP}"

echo "Pruning PlugIns/ to keep only ${SCRIPTS_APPEX_NAME} (2 App IDs total)…"
PLUGINS_DIR="${STAGE_APP}/PlugIns"
if [[ ! -d "${PLUGINS_DIR}" ]]; then
  echo "ERROR: Expected PlugIns directory missing in ${STAGE_APP}" >&2
  exit 1
fi

while IFS= read -r -d '' appex; do
  name="$(basename "${appex}")"
  if [[ "${name}" != "${SCRIPTS_APPEX_NAME}" ]]; then
    echo "  Removing ${name}"
    rm -rf "${appex}"
  fi
done < <(find "${PLUGINS_DIR}" -maxdepth 1 -name "*.appex" -print0)

SCRIPTS_APPEX="${PLUGINS_DIR}/${SCRIPTS_APPEX_NAME}"
if [[ ! -d "${SCRIPTS_APPEX}" ]]; then
  echo "ERROR: Required extension not found after pruning: ${SCRIPTS_APPEX}" >&2
  exit 1
fi

REMAINING_APPEX_COUNT="$(find "${PLUGINS_DIR}" -maxdepth 1 -name "*.appex" | wc -l | tr -d ' ')"
if [[ "${REMAINING_APPEX_COUNT}" != "1" ]]; then
  echo "ERROR: Expected exactly 1 .appex in PlugIns/, found ${REMAINING_APPEX_COUNT}" >&2
  exit 1
fi
echo "Verified PlugIns/ contains only ${SCRIPTS_APPEX_NAME} (main app + 1 extension = 2 App IDs)."

echo "Stripping any stale provisioning profiles and code signatures…"
find "${STAGE_APP}" \( -name "embedded.mobileprovision" -o -name "embedded.provisionprofile" \) -delete
find "${STAGE_APP}" -type d -name "_CodeSignature" -prune -exec rm -rf {} +

echo "Patching Info.plist metadata and Safari extension localized names…"
python3 - \
  "${STAGE_APP}/Info.plist" \
  "${SCRIPTS_APPEX}/Info.plist" \
  "${SCRIPTS_APPEX}" \
  "${PERSONAL_BUNDLE_ID}" \
  "${PERSONAL_SCRIPTS_BUNDLE_ID}" \
  "${PERSONAL_DISPLAY_NAME}" \
  "${PERSONAL_URL_SCHEME}" <<'PY'
import json
import pathlib
import plistlib
import sys

(
    app_plist_path,
    ext_plist_path,
    ext_root,
    app_bundle_id,
    ext_bundle_id,
    display_name,
    url_scheme,
) = sys.argv[1:8]

with open(app_plist_path, "rb") as f:
    app_plist = plistlib.load(f)

app_plist["CFBundleIdentifier"] = app_bundle_id
app_plist["CFBundleDisplayName"] = display_name
app_plist["WBlockFreeSideloadMode"] = True
app_plist["WBlockURLScheme"] = url_scheme
# Keep abp:/ubo:/wblockapp: exclusively bound to the official App Store wBlock app.
app_plist["CFBundleURLTypes"] = [
    {
        "CFBundleURLName": f"{app_bundle_id}.app",
        "CFBundleURLSchemes": [url_scheme],
    }
]

with open(app_plist_path, "wb") as f:
    plistlib.dump(app_plist, f, fmt=plistlib.FMT_BINARY)

with open(ext_plist_path, "rb") as f:
    ext_plist = plistlib.load(f)

ext_plist["CFBundleIdentifier"] = ext_bundle_id
ext_plist["CFBundleDisplayName"] = display_name
ext_plist["WBlockFreeSideloadMode"] = True
ext_plist["WBlockURLScheme"] = url_scheme

with open(ext_plist_path, "wb") as f:
    plistlib.dump(ext_plist, f, fmt=plistlib.FMT_BINARY)

ext_root_path = pathlib.Path(ext_root)
patched_locales = 0
for messages_path in sorted(ext_root_path.rglob("_locales/*/messages.json")):
    try:
        data = json.loads(messages_path.read_text(encoding="utf-8"))
    except Exception:
        continue
    if isinstance(data, dict) and isinstance(data.get("extension_name"), dict):
        data["extension_name"]["message"] = display_name
        messages_path.write_text(
            json.dumps(data, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        patched_locales += 1

print(f"Patched app & extension Info.plist and {patched_locales} locale message files.")
PY

FREE_ENTITLEMENTS="${STAGE_DIR}/free-sideload.entitlements"
cat > "${FREE_ENTITLEMENTS}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.application-groups</key>
	<array>
		<string>${PERSONAL_APP_GROUP}</string>
	</array>
</dict>
</plist>
EOF

echo "Ad-hoc signing embedded frameworks, extension, and main app with minimal free-sideload entitlements…"
if [[ -d "${STAGE_APP}/Frameworks" ]]; then
  while IFS= read -r -d '' fw; do
    codesign --force --sign - "${fw}"
  done < <(find "${STAGE_APP}/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0)
fi

if [[ -d "${SCRIPTS_APPEX}/Frameworks" ]]; then
  while IFS= read -r -d '' fw; do
    codesign --force --sign - "${fw}"
  done < <(find "${SCRIPTS_APPEX}/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0)
fi

codesign --force --sign - --entitlements "${FREE_ENTITLEMENTS}" "${SCRIPTS_APPEX}"
codesign --force --sign - --entitlements "${FREE_ENTITLEMENTS}" "${STAGE_APP}"

echo "Verifying arm64 architecture for main app and Safari Web Extension…"
app_archs="$(lipo -archs "${STAGE_APP}/wBlock")"
ext_archs="$(lipo -archs "${SCRIPTS_APPEX}/wBlock Scripts iOS")"
echo "  wBlock: ${app_archs}"
echo "  wBlock Scripts iOS: ${ext_archs}"
if [[ "${app_archs}" != "arm64" || "${ext_archs}" != "arm64" ]]; then
  echo "ERROR: Expected arm64-only iOS binaries, got app='${app_archs}', ext='${ext_archs}'" >&2
  exit 1
fi

echo "Verifying stripped paid-only entitlements (no iCloud/CloudKit/App Store group)…"
for target in "${STAGE_APP}" "${SCRIPTS_APPEX}"; do
  ent_dump="$(codesign -d --entitlements :- "${target}" 2>/dev/null || true)"
  if echo "${ent_dump}" | grep -qiE "icloud|cloudkit|app-sandbox|group\.skula\.wBlock</string>"; then
    echo "ERROR: Restricted entitlement leaked into ${target}:" >&2
    echo "${ent_dump}" >&2
    exit 1
  fi
  if ! echo "${ent_dump}" | grep -qF "${PERSONAL_APP_GROUP}"; then
    echo "ERROR: Expected personal app group ${PERSONAL_APP_GROUP} missing in ${target}" >&2
    exit 1
  fi
done

echo "Verifying Info.plist free-sideload configuration…"
python3 - "${STAGE_APP}/Info.plist" "${SCRIPTS_APPEX}/Info.plist" "${PERSONAL_BUNDLE_ID}" "${PERSONAL_SCRIPTS_BUNDLE_ID}" "${PERSONAL_URL_SCHEME}" <<'PY'
import plistlib
import sys

app_path, ext_path, expected_app_id, expected_ext_id, expected_scheme = sys.argv[1:6]
with open(app_path, "rb") as f:
    app_pl = plistlib.load(f)
with open(ext_path, "rb") as f:
    ext_pl = plistlib.load(f)

assert app_pl["CFBundleIdentifier"] == expected_app_id, app_pl["CFBundleIdentifier"]
assert app_pl["WBlockFreeSideloadMode"] is True
assert app_pl["WBlockURLScheme"] == expected_scheme
schemes = [s for entry in app_pl.get("CFBundleURLTypes", []) for s in entry.get("CFBundleURLSchemes", [])]
assert schemes == [expected_scheme], f"Unexpected URL schemes: {schemes}"

assert ext_pl["CFBundleIdentifier"] == expected_ext_id, ext_pl["CFBundleIdentifier"]
assert ext_pl["WBlockFreeSideloadMode"] is True
assert ext_pl["WBlockURLScheme"] == expected_scheme
print("Verified main app and extension Info.plist values.")
PY

echo "Verifying AVKit linkage (ensuring _AVKit_SwiftUI is not referenced)…"
if nm -u "${STAGE_APP}/wBlock" 2>/dev/null | grep -qF "14_AVKit_SwiftUI"; then
  echo "ERROR: iOS wBlock references _AVKit_SwiftUI symbols!" >&2
  exit 1
fi

rm -f "${OUT_IPA}"
echo "Packaging ${OUT_IPA}…"
(
  cd "${STAGE_DIR}"
  zip -qry "${OUT_IPA}" Payload
)

echo "Verifying IPA archive contents…"
if ! unzip -Z1 "${OUT_IPA}" | grep -qx "Payload/wBlock.app/Info.plist"; then
  echo "ERROR: IPA missing Payload/wBlock.app/Info.plist" >&2
  exit 1
fi
if ! unzip -Z1 "${OUT_IPA}" | grep -qx "Payload/wBlock.app/PlugIns/${SCRIPTS_APPEX_NAME}/Info.plist"; then
  echo "ERROR: IPA missing Payload/wBlock.app/PlugIns/${SCRIPTS_APPEX_NAME}/Info.plist" >&2
  exit 1
fi
other_appex="$(unzip -Z1 "${OUT_IPA}" | grep -E '^Payload/wBlock\.app/PlugIns/[^/]+\.appex/Info\.plist$' | grep -vF "${SCRIPTS_APPEX_NAME}" || true)"
if [[ -n "${other_appex}" ]]; then
  echo "ERROR: Unexpected extra app extensions in IPA:" >&2
  echo "${other_appex}" >&2
  exit 1
fi

ls -lh "${OUT_IPA}"
echo "Successfully built free self-signable iOS IPA: ${OUT_IPA}"
