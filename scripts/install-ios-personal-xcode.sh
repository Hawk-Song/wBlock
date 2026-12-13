#!/usr/bin/env bash
# ==============================================================================
# wBlock Personal — Pure Official Apple Xcode iOS Installer & Wi-Fi Auto-Refresh
# ==============================================================================
# Builds, signs, and installs a 2-App-ID personal iOS companion (`wBlock Personal`)
# onto your own iPhone using ONLY official Apple Xcode tools (`xcodebuild`,
# `xcrun devicectl`, `security`, `plutil`, `launchctl`) — zero third-party
# sideloaders, zero VPNs, zero paid $99/yr Apple Developer account required.
#
# What this script builds & keeps completely clean:
# - Generates gitignored `wBlock-Personal.xcodeproj` and `.xcode-personal/`
#   without modifying `wBlock.xcodeproj` or any tracked source file.
# - Keeps ONLY `wBlock` + `wBlock Scripts iOS.appex` (= 2 App IDs total, well
#   under Apple's 10-App-ID free personal account limit).
# - Strips all paid-only entitlements (no iCloud/CloudKit, no App Groups,
#   `REGISTER_APP_GROUPS = NO`) so Xcode Free Personal Team signs cleanly.
# - Uses a dedicated Bundle ID (`com.personal.<team-id>.wblock`), display name
#   (`wBlock Personal`), and URL scheme (`wblockfree://`) so it coexists cleanly
#   alongside the official App Store `wBlock` app (`wblockapp://`).
# - Persists your Team ID, Bundle ID, and iPhone UDID in `.xcode-personal/config.env`
#   so every 5-day refresh updates in place and keeps all downloaded videos,
#   saved pages, and Safari extension toggles intact.
# ==============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="${ROOT}/.xcode-personal"
CONFIG_FILE="${WORK_DIR}/config.env"
LAST_INSTALL_FILE="${WORK_DIR}/last-install-epoch"
DERIVED_DATA="${WORK_DIR}/DerivedData"
PERSONAL_PROJECT="${ROOT}/wBlock-Personal.xcodeproj"
LAUNCH_AGENT_LABEL="com.wblock.personal-ios-refresh"
LAUNCH_AGENT_PLIST="${HOME}/Library/LaunchAgents/${LAUNCH_AGENT_LABEL}.plist"
AUTO_REFRESH_LOG="${WORK_DIR}/auto-refresh.log"

DEFAULT_DISPLAY_NAME="wBlock Personal"
DEFAULT_URL_SCHEME="wblockfree"
DEFAULT_CONFIGURATION="Release"
DEFAULT_REFRESH_DAYS="5"

CLI_TEAM_ID=""
CLI_BUNDLE_ID=""
CLI_DEVICE=""
CLI_CONFIGURATION=""
CLI_DISPLAY_NAME=""
CLI_REFRESH_DAYS=""
MODE="install"
SKIP_RUST=0

usage() {
  cat <<'EOF'
Usage: scripts/install-ios-personal-xcode.sh [options]

Pure official Apple Xcode iOS builder, wireless installer, and Wi-Fi auto-refresh
helper for free Apple ID (Personal Team) accounts — zero third-party sideloaders.

Options:
  --team <TEAM_ID>          10-character Apple Development Team ID (auto-detected
                            from Keychain / Xcode Accounts when omitted).
  --bundle-id <BUNDLE_ID>   Unique iOS Bundle ID (default: com.personal.<team>.wblock).
                            Persisted in .xcode-personal/config.env so refreshes
                            update in place and keep all app data.
  --device <UDID|NAME>      Target iPhone UDID, CoreDevice UUID, or device name
                            (auto-detected via `xcrun devicectl` when omitted).
  --configuration <CFG>     Release (default) or Debug.
  --display-name <NAME>     App & Safari extension display name (default: wBlock Personal).
  --refresh-days <N>        Days before background Wi-Fi auto-refresh renews
                            (default: 5; Apple free certificates expire after 7).
  --skip-rust               Skip running build-xcframework.sh if WBE.xcframework exists.

Actions:
  (default)                 Generate personal Xcode project, build arm64 iOS app,
                            sign with Apple Personal Team, and install to iPhone.
  --open-xcode              Generate project, build iOS Rust engine, and open
                            wBlock-Personal.xcodeproj in Xcode GUI.
  --generate-only           Only generate wBlock-Personal.xcodeproj & .xcode-personal/
                            without building Rust or invoking xcodebuild/devicectl.
  --list-devices            List paired iOS devices visible to `xcrun devicectl`.
  --install-auto-refresh    Install macOS LaunchAgent to auto-refresh over home Wi-Fi
                            every 12 hours when >= 5 days have elapsed.
  --uninstall-auto-refresh  Remove the macOS LaunchAgent.
  -h, --help                Show this help text.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --team)
      [[ $# -ge 2 ]] || { echo "ERROR: --team requires a value" >&2; exit 2; }
      CLI_TEAM_ID="$2"
      shift 2
      ;;
    --bundle-id)
      [[ $# -ge 2 ]] || { echo "ERROR: --bundle-id requires a value" >&2; exit 2; }
      CLI_BUNDLE_ID="$2"
      shift 2
      ;;
    --device)
      [[ $# -ge 2 ]] || { echo "ERROR: --device requires a value" >&2; exit 2; }
      CLI_DEVICE="$2"
      shift 2
      ;;
    --configuration)
      [[ $# -ge 2 ]] || { echo "ERROR: --configuration requires a value" >&2; exit 2; }
      CLI_CONFIGURATION="$2"
      shift 2
      ;;
    --display-name)
      [[ $# -ge 2 ]] || { echo "ERROR: --display-name requires a value" >&2; exit 2; }
      CLI_DISPLAY_NAME="$2"
      shift 2
      ;;
    --refresh-days)
      [[ $# -ge 2 ]] || { echo "ERROR: --refresh-days requires a value" >&2; exit 2; }
      CLI_REFRESH_DAYS="$2"
      shift 2
      ;;
    --skip-rust)
      SKIP_RUST=1
      shift
      ;;
    --open-xcode)
      MODE="open-xcode"
      shift
      ;;
    --generate-only)
      MODE="generate-only"
      shift
      ;;
    --list-devices)
      MODE="list-devices"
      shift
      ;;
    --install-auto-refresh)
      MODE="install-auto-refresh"
      shift
      ;;
    --uninstall-auto-refresh)
      MODE="uninstall-auto-refresh"
      shift
      ;;
    --auto-refresh-tick)
      MODE="auto-refresh-tick"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

log() {
  printf '[wBlock Personal] %s\n' "$*"
}

die() {
  printf '[wBlock Personal] ERROR: %s\n' "$*" >&2
  exit 1
}

require_macos_xcode() {
  if [[ "$(uname -s)" != "Darwin" ]]; then
    die "This action must be run on macOS with Xcode installed."
  fi
  if ! command -v xcodebuild >/dev/null 2>&1 || ! xcodebuild -version >/dev/null 2>&1; then
    die "Full Xcode.app is required (not just Command Line Tools). Install Xcode from the Mac App Store, open it once, then run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  fi
  if ! xcrun devicectl --version >/dev/null 2>&1; then
    die "xcrun devicectl is unavailable. Please install Xcode 15+ from the Mac App Store."
  fi
}

# Load saved config (plain KEY=VALUE pairs, parsed safely without eval/source).
SAVED_TEAM_ID=""
SAVED_BUNDLE_ID=""
SAVED_DEVICE_UDID=""
SAVED_CONFIGURATION=""
SAVED_DISPLAY_NAME=""
SAVED_REFRESH_DAYS=""

load_config() {
  if [[ ! -f "${CONFIG_FILE}" ]]; then
    return 0
  fi
  while IFS='=' read -r key val; do
    case "${key}" in
      TEAM_ID) SAVED_TEAM_ID="${val}" ;;
      BUNDLE_ID) SAVED_BUNDLE_ID="${val}" ;;
      DEVICE_UDID) SAVED_DEVICE_UDID="${val}" ;;
      CONFIGURATION) SAVED_CONFIGURATION="${val}" ;;
      DISPLAY_NAME) SAVED_DISPLAY_NAME="${val}" ;;
      REFRESH_DAYS) SAVED_REFRESH_DAYS="${val}" ;;
    esac
  done < "${CONFIG_FILE}"
}

save_config() {
  mkdir -p "${WORK_DIR}"
  cat > "${CONFIG_FILE}" <<EOF
TEAM_ID=${TEAM_ID}
BUNDLE_ID=${BUNDLE_ID}
DEVICE_UDID=${DEVICE_UDID}
CONFIGURATION=${CONFIGURATION}
DISPLAY_NAME=${DISPLAY_NAME}
REFRESH_DAYS=${REFRESH_DAYS}
EOF
}

validate_inputs() {
  if [[ -n "${TEAM_ID}" ]] && [[ ! "${TEAM_ID}" =~ ^[A-Za-z0-9]{10}$ ]]; then
    die "Invalid Team ID '${TEAM_ID}' (expected 10 alphanumeric characters, e.g. ABCD1234EF)."
  fi
  if [[ -n "${BUNDLE_ID}" ]] && [[ ! "${BUNDLE_ID}" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
    die "Invalid Bundle ID '${BUNDLE_ID}' (expected reverse-DNS identifier like com.personal.abc123.wblock)."
  fi
  if [[ "${CONFIGURATION}" != "Release" && "${CONFIGURATION}" != "Debug" ]]; then
    die "Invalid --configuration '${CONFIGURATION}' (expected Release or Debug)."
  fi
  if [[ ! "${REFRESH_DAYS}" =~ ^[0-9]+$ ]] || [[ "${REFRESH_DAYS}" -lt 1 || "${REFRESH_DAYS}" -gt 6 ]]; then
    die "Invalid --refresh-days '${REFRESH_DAYS}' (expected integer 1..6; Apple free certs expire after 7 days)."
  fi
  if [[ "${DISPLAY_NAME}" == *'"'* || "${DISPLAY_NAME}" == *'\'* || "${DISPLAY_NAME}" == *$'\n'* ]]; then
    die "Display name cannot contain quotes, backslashes, or newlines."
  fi
}

detect_team_id() {
  if [[ "$(uname -s)" != "Darwin" ]]; then
    return 0
  fi
  python3 - <<'PY'
import pathlib
import plistlib
import re
import subprocess
import sys

teams = []
seen = set()

# 1. Check Apple Development signing identities in Keychain.
try:
    out = subprocess.check_output(
        ["security", "find-identity", "-v", "-p", "codesigning"],
        stderr=subprocess.DEVNULL,
        text=True,
    )
    for m in re.finditer(r'"Apple Development:[^"]*\(([A-Z0-9]{10})\)"', out):
        tid = m.group(1)
        if tid not in seen:
            seen.add(tid)
            teams.append((tid, "Keychain Apple Development certificate"))
except Exception:
    pass

# 2. Fallback: Check Xcode Accounts (`IDEProvisioningTeams`) in Xcode preferences.
if not teams:
    xcode_plist = pathlib.Path.home() / "Library/Preferences/com.apple.dt.Xcode.plist"
    if xcode_plist.is_file():
        try:
            with xcode_plist.open("rb") as f:
                data = plistlib.load(f)
            prov = data.get("IDEProvisioningTeams", {})
            if isinstance(prov, dict):
                for acct, entries in prov.items():
                    if not isinstance(entries, list):
                        continue
                    for entry in entries:
                        if not isinstance(entry, dict):
                            continue
                        tid = str(entry.get("teamID", "")).strip()
                        if re.fullmatch(r"[A-Z0-9]{10}", tid) and tid not in seen:
                            seen.add(tid)
                            name = entry.get("teamName") or acct
                            kind = "Personal Team" if entry.get("isFreeProvisioningTeam") else "Team"
                            teams.append((tid, f"{name} ({kind})"))
        except Exception:
            pass

if len(teams) == 1:
    print(teams[0][0])
elif len(teams) > 1:
    sys.stderr.write("Multiple Apple Development Team IDs found. Pass --team <TEAM_ID>:\n")
    for tid, desc in teams:
        sys.stderr.write(f"  {tid}  - {desc}\n")
    sys.exit(3)
PY
}

list_ios_devices_table() {
  local tmp_json rc=0
  tmp_json="$(mktemp "${TMPDIR:-/tmp}/wblock-devices.XXXXXX")"
  xcrun devicectl list devices --timeout 10 --json-output "${tmp_json}" >/dev/null 2>&1 || true
  python3 - "${tmp_json}" <<'PY' || rc=$?
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    print("No devices returned by xcrun devicectl.")
    sys.exit(0)

devices = data.get("result", {}).get("devices", [])
ios_devices = [
    d for d in devices
    if d.get("hardwareProperties", {}).get("platform") == "iOS"
]
if not ios_devices:
    print("No paired iOS devices found.")
    print("Connect your iPhone via USB once, tap 'Trust This Computer', and open Xcode -> Window -> Devices and Simulators.")
    sys.exit(0)

print(f"{'NAME':<24} {'UDID':<42} {'OS':<8} {'STATE':<14} {'TRANSPORT':<14} {'DEV_MODE'}")
for d in ios_devices:
    dp = d.get("deviceProperties", {})
    hp = d.get("hardwareProperties", {})
    cp = d.get("connectionProperties", {})
    name = str(dp.get("name") or hp.get("marketingName") or "iPhone")[:23]
    udid = str(hp.get("udid") or d.get("identifier") or "-")
    osv = str(dp.get("osVersionNumber") or "-")
    state = str(cp.get("tunnelState") or cp.get("pairingState") or "-")
    transport = str(cp.get("transportType") or "-")
    dev_mode = str(dp.get("developerModeStatus") or "-")
    print(f"{name:<24} {udid:<42} {osv:<8} {state:<14} {transport:<14} {dev_mode}")
PY
  rm -f "${tmp_json}"
  return "${rc}"
}

resolve_ios_device() {
  local requested="$1"
  local tmp_json rc=0
  tmp_json="$(mktemp "${TMPDIR:-/tmp}/wblock-devices.XXXXXX")"
  xcrun devicectl list devices --timeout 10 --json-output "${tmp_json}" >/dev/null 2>&1 || true
  python3 - "${tmp_json}" "${requested}" <<'PY' || rc=$?
import json
import sys

json_path, requested = sys.argv[1], sys.argv[2].strip()
try:
    with open(json_path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(1)

devices = data.get("result", {}).get("devices", [])
ios_devices = [
    d for d in devices
    if d.get("hardwareProperties", {}).get("platform") == "iOS"
    and d.get("connectionProperties", {}).get("pairingState") == "paired"
]

def score(d):
    cp = d.get("connectionProperties", {})
    tunnel = cp.get("tunnelState", "")
    transport = cp.get("transportType", "")
    s = 0
    if tunnel == "connected":
        s += 100
    elif tunnel == "disconnected":
        s += 40
    if transport == "wired":
        s += 30
    elif transport == "localNetwork":
        s += 20
    return s

def emit(d):
    hp = d.get("hardwareProperties", {})
    dp = d.get("deviceProperties", {})
    cp = d.get("connectionProperties", {})
    udid = hp.get("udid") or d.get("identifier") or ""
    name = dp.get("name") or hp.get("marketingName") or "iPhone"
    dev_mode = dp.get("developerModeStatus") or "unknown"
    transport = cp.get("transportType") or "unknown"
    tunnel = cp.get("tunnelState") or "unknown"
    print(f"{udid}\t{name}\t{dev_mode}\t{transport}\t{tunnel}")

if requested:
    req_low = requested.lower()
    for d in ios_devices:
        hp = d.get("hardwareProperties", {})
        dp = d.get("deviceProperties", {})
        candidates = [
            str(hp.get("udid") or ""),
            str(d.get("identifier") or ""),
            str(dp.get("name") or ""),
        ]
        if any(c.lower() == req_low for c in candidates if c):
            emit(d)
            sys.exit(0)
    sys.exit(2)

if not ios_devices:
    sys.exit(1)

ios_devices.sort(key=score, reverse=True)
best = ios_devices[0]
if len(ios_devices) > 1 and score(ios_devices[0]) == score(ios_devices[1]):
    sys.stderr.write("Multiple paired iOS devices found. Pass --device <UDID>:\n")
    for d in ios_devices:
        hp = d.get("hardwareProperties", {})
        dp = d.get("deviceProperties", {})
        sys.stderr.write(f"  {hp.get('udid')}  - {dp.get('name')}\n")
    sys.exit(3)

emit(best)
PY
  rm -f "${tmp_json}"
  return "${rc}"
}

generate_personal_project() {
  local team_id="$1"
  local bundle_id="$2"
  local display_name="$3"
  local url_scheme="${DEFAULT_URL_SCHEME}"

  mkdir -p "${WORK_DIR}"

  log "Generating gitignored personal Xcode project (${PERSONAL_PROJECT##*/})…"
  rm -rf "${PERSONAL_PROJECT}"
  cp -R "${ROOT}/wBlock.xcodeproj" "${PERSONAL_PROJECT}"
  rm -rf "${PERSONAL_PROJECT}/xcuserdata" "${PERSONAL_PROJECT}/project.xcworkspace/xcuserdata"
  if [[ -d "${PERSONAL_PROJECT}/xcshareddata/xcschemes" ]]; then
    find "${PERSONAL_PROJECT}/xcshareddata/xcschemes" -maxdepth 1 -name '*.xcscheme' ! -name 'wBlock.xcscheme' -delete
  fi

  python3 - \
    "${ROOT}" \
    "${WORK_DIR}" \
    "${PERSONAL_PROJECT}" \
    "${team_id}" \
    "${bundle_id}" \
    "${display_name}" \
    "${url_scheme}" <<'PY'
import pathlib
import plistlib
import re
import sys

root = pathlib.Path(sys.argv[1])
work_dir = pathlib.Path(sys.argv[2])
proj_dir = pathlib.Path(sys.argv[3])
team_id = sys.argv[4]
bundle_id = sys.argv[5]
display_name = sys.argv[6]
url_scheme = sys.argv[7]

scripts_bundle_id = f"{bundle_id}.wBlock-Scripts--iOS-"
core_bundle_id = f"{bundle_id}.CoreService"

# 1. Write empty entitlements (zero iCloud/CloudKit, zero App Groups -> Free Personal Team compatible).
empty_entitlements = work_dir / "empty.entitlements"
with empty_entitlements.open("wb") as f:
    plistlib.dump({}, f, fmt=plistlib.FMT_XML)

# 2. Generate personal App Info.plist (isolated URL scheme `wblockfree://` + free sideload flag).
with (root / "wBlock/Info.plist").open("rb") as f:
    app_info = plistlib.load(f)
app_info["WBlockFreeSideloadMode"] = True
app_info["WBlockURLScheme"] = url_scheme
app_info["CFBundleURLTypes"] = [
    {
        "CFBundleURLName": f"{bundle_id}.app",
        "CFBundleURLSchemes": [url_scheme],
    }
]
with (work_dir / "App-Info.plist").open("wb") as f:
    plistlib.dump(app_info, f, fmt=plistlib.FMT_XML)

# 3. Generate personal Safari Web Extension Info.plist.
with (root / "wBlock Scripts (iOS)/Info.plist").open("rb") as f:
    scripts_info = plistlib.load(f)
scripts_info["WBlockFreeSideloadMode"] = True
scripts_info["WBlockURLScheme"] = url_scheme
with (work_dir / "Scripts-Info.plist").open("wb") as f:
    plistlib.dump(scripts_info, f, fmt=plistlib.FMT_XML)

# 4. Update scheme container reference to wBlock-Personal.xcodeproj.
scheme_path = proj_dir / "xcshareddata/xcschemes/wBlock.xcscheme"
if not scheme_path.is_file():
    raise SystemExit(f"Expected scheme missing: {scheme_path}")
scheme_text = scheme_path.read_text(encoding="utf-8")
updated_scheme = scheme_text.replace("container:wBlock.xcodeproj", "container:wBlock-Personal.xcodeproj")
if updated_scheme == scheme_text:
    raise SystemExit("Failed to update container reference in wBlock.xcscheme")
scheme_path.write_text(updated_scheme, encoding="utf-8")

# 5. Patch wBlock-Personal.xcodeproj/project.pbxproj cleanly and deterministically.
pbx_path = proj_dir / "project.pbxproj"
pbx = pbx_path.read_text(encoding="utf-8")

def edit_block(text: str, uuid: str, transform, label: str) -> str:
    pattern = re.compile(rf"(^\t\t{uuid}\b.*?^\t\t\}};)", re.M | re.S)
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        raise SystemExit(f"Expected exactly 1 block for {label} ({uuid}), found {len(matches)}")
    old_block = matches[0].group(1)
    new_block = transform(old_block)
    if new_block == old_block:
        raise SystemExit(f"No changes applied when transforming {label} ({uuid})")
    return text[:matches[0].start(1)] + new_block + text[matches[0].end(1):]

def keep_only_list_ids(block: str, list_key: str, allowed_ids: set[str], label: str) -> str:
    pattern = re.compile(rf"(\t\t\t{list_key} = \(\n)(.*?)(\t\t\t\);)", re.S)
    m = pattern.search(block)
    if not m:
        raise SystemExit(f"Could not find {list_key} list in {label}")
    kept_lines = []
    found_ids = set()
    for line in m.group(2).splitlines(keepends=True):
        id_match = re.search(r"([0-9A-F]{24})", line)
        if id_match and id_match.group(1) in allowed_ids:
            kept_lines.append(line)
            found_ids.add(id_match.group(1))
    missing = allowed_ids - found_ids
    if missing:
        raise SystemExit(f"Missing expected IDs in {label}.{list_key}: {sorted(missing)}")
    return block[:m.start(2)] + "".join(kept_lines) + block[m.end(2):]

def remove_list_ids(block: str, list_key: str, drop_ids: set[str], label: str) -> str:
    pattern = re.compile(rf"(\t\t\t{list_key} = \(\n)(.*?)(\t\t\t\);)", re.S)
    m = pattern.search(block)
    if not m:
        raise SystemExit(f"Could not find {list_key} list in {label}")
    kept_lines = []
    removed_ids = set()
    for line in m.group(2).splitlines(keepends=True):
        id_match = re.search(r"([0-9A-F]{24})", line)
        if id_match and id_match.group(1) in drop_ids:
            removed_ids.add(id_match.group(1))
            continue
        kept_lines.append(line)
    if removed_ids != drop_ids:
        raise SystemExit(f"Expected to remove {sorted(drop_ids)} from {label}.{list_key}, removed {sorted(removed_ids)}")
    return block[:m.start(2)] + "".join(kept_lines) + block[m.end(2):]

def replace_setting(block: str, key: str, value_literal: str, label: str) -> str:
    pattern = re.compile(rf"^(\t\t\t\t{re.escape(key)} = )[^;]+;$", re.M)
    new_block, count = pattern.subn(lambda m: f"{m.group(1)}{value_literal};", block)
    if count != 1:
        raise SystemExit(f"Expected 1 occurrence of {key} in {label}, found {count}")
    return new_block

# 5a. Keep only the 3 required targets in PBXProject (wBlock, wBlockCoreService, wBlock Scripts iOS).
pbx = edit_block(
    pbx,
    "C1A41C252DE0897C0056F63D",
    lambda b: keep_only_list_ids(
        b,
        "targets",
        {
            "C1A41C2C2DE0897C0056F63D",  # wBlock
            "C1A41C442DE089C50056F63D",  # wBlockCoreService
            "C1A41CB52DE08CAB0056F63D",  # wBlock Scripts iOS
        },
        "PBXProject",
    ),
    "PBXProject",
)

# 5b. Keep only wBlockCoreService + wBlock Scripts iOS in wBlock target dependencies,
#     and drop macOS-only embed phases.
def patch_wblock_target(b: str) -> str:
    b = keep_only_list_ids(
        b,
        "dependencies",
        {
            "C1A41C4C2DE089C50056F63D",  # wBlockCoreService
            "C1A41CCD2DE08CAB0056F63D",  # wBlock Scripts iOS
        },
        "wBlock target",
    )
    b = remove_list_ids(
        b,
        "buildPhases",
        {
            "C1A2874D2E73617D00F5B43D",  # Embed XPC Services (macOS)
            "B48F1A766F504E9084FB6A9D",  # Embed Helper Executables (macOS)
            "093FF2B3D8FF427095202FE5",  # Embed Launch Agents (macOS)
            "F00100000000000000000008",  # Embed Login Items (macOS)
        },
        "wBlock target",
    )
    return b

pbx = edit_block(pbx, "C1A41C2C2DE0897C0056F63D", patch_wblock_target, "wBlock target")

# 5c. Keep ONLY `wBlock Scripts iOS.appex` in Embed Foundation Extensions (= 2 App IDs total).
pbx = edit_block(
    pbx,
    "C1A41C7B2DE08AD30056F63D",
    lambda b: keep_only_list_ids(
        b,
        "files",
        {"C1A41CCE2DE08CAB0056F63D"},  # wBlock Scripts iOS.appex
        "Embed Foundation Extensions",
    ),
    "Embed Foundation Extensions",
)

# 5d. Stamp both version and display name into manifest.json BEFORE Xcode CodeSign runs.
#     Piping `plutil ... -o - | plutil ... -o "${SCRIPT_OUTPUT_FILE_0}" -` touches only
#     declared inputPaths/outputPaths (compatible with ENABLE_USER_SCRIPT_SANDBOXING = YES).
def patch_manifest_script(b: str) -> str:
    new_script = (
        'set -eu\\n'
        'plutil -replace version -string \\"${MARKETING_VERSION}\\" -o - \\"${SCRIPT_INPUT_FILE_0}\\" '
        f'| plutil -replace name -string \\"{display_name}\\" -o \\"${{SCRIPT_OUTPUT_FILE_0}}\\" -\\n'
    )
    pattern = re.compile(r'^(\t\t\tshellScript = )".*";$', re.M)
    new_b, count = pattern.subn(lambda m: f'{m.group(1)}"{new_script}";', b)
    if count != 1:
        raise SystemExit(f"Expected 1 shellScript in Stamp Manifest Version, found {count}")
    return new_b

pbx = edit_block(pbx, "C1D5F0032F7A000000000003", patch_manifest_script, "Stamp Manifest Version")

# 5e. Replace upstream Team ID and disable automatic App Group registration globally.
team_literal = team_id if team_id else '""'
pbx, team_count = re.subn(r"DEVELOPMENT_TEAM = DNP7DGUB7B;", f"DEVELOPMENT_TEAM = {team_literal};", pbx)
if team_count == 0:
    raise SystemExit("Expected upstream DEVELOPMENT_TEAM entries in project.pbxproj")

pbx, grp_count = re.subn(r"REGISTER_APP_GROUPS = YES;", "REGISTER_APP_GROUPS = NO;", pbx)
if grp_count == 0:
    raise SystemExit("Expected REGISTER_APP_GROUPS = YES entries in project.pbxproj")

# 5f. Patch wBlock Debug & Release build configurations.
for cfg_uuid, cfg_name in (
    ("C1A41C3C2DE0897D0056F63D", "wBlock Debug"),
    ("C1A41C3D2DE0897D0056F63D", "wBlock Release"),
):
    def patch_app_cfg(b: str, name=cfg_name) -> str:
        b = replace_setting(b, "CODE_SIGN_ENTITLEMENTS", '".xcode-personal/empty.entitlements"', name)
        b = replace_setting(b, "INFOPLIST_FILE", '".xcode-personal/App-Info.plist"', name)
        b = replace_setting(b, "INFOPLIST_KEY_CFBundleDisplayName", f'"{display_name}"', name)
        b = replace_setting(b, "PRODUCT_BUNDLE_IDENTIFIER", f'"{bundle_id}"', name)
        b = replace_setting(b, "SUPPORTED_PLATFORMS", '"iphoneos iphonesimulator"', name)
        return b
    pbx = edit_block(pbx, cfg_uuid, patch_app_cfg, cfg_name)

# 5g. Patch wBlock Scripts iOS Debug & Release build configurations.
for cfg_uuid, cfg_name in (
    ("C1A41CD02DE08CAB0056F63D", "wBlock Scripts iOS Debug"),
    ("C1A41CD12DE08CAB0056F63D", "wBlock Scripts iOS Release"),
):
    def patch_ext_cfg(b: str, name=cfg_name) -> str:
        b = replace_setting(b, "CODE_SIGN_ENTITLEMENTS", '".xcode-personal/empty.entitlements"', name)
        b = replace_setting(b, "INFOPLIST_FILE", '".xcode-personal/Scripts-Info.plist"', name)
        b = replace_setting(b, "INFOPLIST_KEY_CFBundleDisplayName", f'"{display_name}"', name)
        b = replace_setting(b, "PRODUCT_BUNDLE_IDENTIFIER", f'"{scripts_bundle_id}"', name)
        return b
    pbx = edit_block(pbx, cfg_uuid, patch_ext_cfg, cfg_name)

# 5h. Patch wBlockCoreService Debug & Release bundle identifier into the personal namespace.
for cfg_uuid, cfg_name in (
    ("C1A41C502DE089C50056F63D", "wBlockCoreService Debug"),
    ("C1A41C512DE089C50056F63D", "wBlockCoreService Release"),
):
    pbx = edit_block(
        pbx,
        cfg_uuid,
        lambda b, name=cfg_name: replace_setting(b, "PRODUCT_BUNDLE_IDENTIFIER", f'"{core_bundle_id}"', name),
        cfg_name,
    )

pbx_path.write_text(pbx, encoding="utf-8")
print(f"Configured {proj_dir.name}:")
print(f"  App Bundle ID:       {bundle_id}")
print(f"  Extension Bundle ID: {scripts_bundle_id}")
print(f"  Display Name:        {display_name}")
print(f"  URL Scheme:          {url_scheme}://")
print(f"  Team ID:             {team_id or '(select in Xcode Signing & Capabilities)'}")
PY
}

build_ios_rust_engine() {
  if [[ "${SKIP_RUST}" -eq 1 ]]; then
    if [[ ! -d "${ROOT}/Packages/wblock-engine/build/WBE.xcframework" ]]; then
      die "--skip-rust was passed, but Packages/wblock-engine/build/WBE.xcframework does not exist."
    fi
    log "Skipping Rust engine build (--skip-rust)."
    return 0
  fi
  log "Ensuring iOS arm64 Rust engine (WBE.xcframework) is up to date…"
  WBE_SLICES=ios bash "${ROOT}/Packages/wblock-engine/scripts/build-xcframework.sh"
}

build_and_install_to_iphone() {
  local team_id="$1"
  local device_udid="$2"
  local configuration="$3"

  local build_log="${WORK_DIR}/xcodebuild.log"
  log "Building ${DISPLAY_NAME} (${configuration}, arm64) and signing with Team ${team_id}…"
  set +e
  xcodebuild \
    -project "${PERSONAL_PROJECT}" \
    -scheme wBlock \
    -configuration "${configuration}" \
    -destination "id=${device_udid}" \
    -derivedDataPath "${DERIVED_DATA}" \
    ARCHS=arm64 \
    CODE_SIGN_STYLE=Automatic \
    DEVELOPMENT_TEAM="${team_id}" \
    -allowProvisioningUpdates \
    -allowProvisioningDeviceRegistration \
    build 2>&1 | tee "${build_log}"
  local build_status="${PIPESTATUS[0]}"
  set -e

  if [[ "${build_status}" -ne 0 ]]; then
    echo "" >&2
    echo "xcodebuild failed (exit ${build_status}). Full log: ${build_log}" >&2
    echo "Common first-time fixes:" >&2
    echo "  1. Open Xcode -> Settings -> Accounts and verify your Apple ID is signed in." >&2
    echo "  2. Plug in your iPhone via USB once, unlock it, and tap 'Trust This Computer'." >&2
    echo "  3. Or run with --open-xcode and press Cmd+R once in Xcode to authorize signing." >&2
    exit "${build_status}"
  fi

  local built_app="${DERIVED_DATA}/Build/Products/${configuration}-iphoneos/wBlock.app"
  if [[ ! -d "${built_app}" ]]; then
    die "Expected built iOS app not found: ${built_app}"
  fi

  log "Installing ${DISPLAY_NAME} onto iPhone (${device_udid}) via Apple devicectl…"
  xcrun devicectl device install app --device "${device_udid}" "${built_app}"

  date +%s > "${LAST_INSTALL_FILE}"
  log "Installed successfully! Next certificate refresh due in 7 days (auto-refresh threshold: ${REFRESH_DAYS} days)."
}

install_launch_agent() {
  require_macos_xcode
  if [[ -z "${TEAM_ID}" || -z "${DEVICE_UDID}" ]]; then
    die "Run scripts/install-ios-personal-xcode.sh once first (with your iPhone connected) so Team ID, Bundle ID, and iPhone UDID are saved in .xcode-personal/config.env."
  fi
  save_config

  mkdir -p "${HOME}/Library/LaunchAgents" "${WORK_DIR}"
  local script_path="${ROOT}/scripts/install-ios-personal-xcode.sh"
  local user_path="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${HOME}/.cargo/bin"

  python3 - \
    "${LAUNCH_AGENT_PLIST}" \
    "${LAUNCH_AGENT_LABEL}" \
    "${script_path}" \
    "${ROOT}" \
    "${AUTO_REFRESH_LOG}" \
    "${user_path}" \
    "${HOME}" <<'PY'
import pathlib
import plistlib
import sys

plist_path, label, script_path, root_dir, log_path, path_env, home_dir = sys.argv[1:8]
payload = {
    "Label": label,
    "ProgramArguments": ["/bin/bash", script_path, "--auto-refresh-tick"],
    "WorkingDirectory": root_dir,
    "StartInterval": 43200,  # Check every 12 hours; only rebuilds/installs when >= REFRESH_DAYS old
    "RunAtLoad": False,
    "ProcessType": "Background",
    "StandardOutPath": log_path,
    "StandardErrorPath": log_path,
    "EnvironmentVariables": {
        "PATH": path_env,
        "HOME": home_dir,
    },
}
with pathlib.Path(plist_path).open("wb") as f:
    plistlib.dump(payload, f, fmt=plistlib.FMT_XML)
PY

  local uid_num
  uid_num="$(id -u)"
  launchctl bootout "gui/${uid_num}/${LAUNCH_AGENT_LABEL}" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/${uid_num}" "${LAUNCH_AGENT_PLIST}"

  log "Installed macOS LaunchAgent: ${LAUNCH_AGENT_PLIST}"
  log "Schedule: checks every 12 hours; automatically renews over home Wi-Fi when >= ${REFRESH_DAYS} days since last install."
  log "Log file: ${AUTO_REFRESH_LOG}"
  log "Make sure 'Connect via network' is checked for your iPhone in Xcode -> Window -> Devices and Simulators."
}

uninstall_launch_agent() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    local uid_num
    uid_num="$(id -u)"
    launchctl bootout "gui/${uid_num}/${LAUNCH_AGENT_LABEL}" >/dev/null 2>&1 || true
  fi
  rm -f "${LAUNCH_AGENT_PLIST}"
  log "Removed macOS LaunchAgent (${LAUNCH_AGENT_LABEL})."
}

run_auto_refresh_tick() {
  mkdir -p "${WORK_DIR}"
  log "=== Auto-refresh check at $(date '+%Y-%m-%d %H:%M:%S') ==="
  require_macos_xcode

  if [[ -z "${TEAM_ID}" || -z "${DEVICE_UDID}" || -z "${BUNDLE_ID}" ]]; then
    die "Missing saved configuration in ${CONFIG_FILE}. Run scripts/install-ios-personal-xcode.sh interactively once first."
  fi

  local now_epoch last_epoch age_secs threshold_secs
  now_epoch="$(date +%s)"
  last_epoch=0
  if [[ -f "${LAST_INSTALL_FILE}" ]]; then
    last_epoch="$(tr -cd '0-9' < "${LAST_INSTALL_FILE}" || echo 0)"
    [[ -n "${last_epoch}" ]] || last_epoch=0
  fi
  age_secs=$(( now_epoch - last_epoch ))
  threshold_secs=$(( REFRESH_DAYS * 86400 ))

  if [[ "${last_epoch}" -gt 0 && "${age_secs}" -lt "${threshold_secs}" ]]; then
    local age_hours=$(( age_secs / 3600 ))
    log "Last install was ${age_hours}h ago (< ${REFRESH_DAYS} days); skipping refresh."
    exit 0
  fi

  log "Refresh due (last install >= ${REFRESH_DAYS} days ago). Probing iPhone ${DEVICE_UDID} over Wi-Fi/USB…"
  if ! xcrun devicectl device info details --device "${DEVICE_UDID}" --timeout 15 >/dev/null 2>&1; then
    log "iPhone ${DEVICE_UDID} is currently unreachable on Wi-Fi/USB; will retry at next 12h check."
    exit 0
  fi

  build_ios_rust_engine
  generate_personal_project "${TEAM_ID}" "${BUNDLE_ID}" "${DISPLAY_NAME}"
  build_and_install_to_iphone "${TEAM_ID}" "${DEVICE_UDID}" "${CONFIGURATION}"

  # Optional quiet macOS notification on successful background renewal.
  osascript -e "display notification \"${DISPLAY_NAME} was renewed on your iPhone for another 7 days.\" with title \"wBlock Personal\"" >/dev/null 2>&1 || true
}

# ==============================================================================
# Main flow
# ==============================================================================
load_config

TEAM_ID="${CLI_TEAM_ID:-${SAVED_TEAM_ID}}"
BUNDLE_ID="${CLI_BUNDLE_ID:-${SAVED_BUNDLE_ID}}"
DEVICE_INPUT="${CLI_DEVICE:-${SAVED_DEVICE_UDID}}"
DEVICE_UDID="${SAVED_DEVICE_UDID}"
CONFIGURATION="${CLI_CONFIGURATION:-${SAVED_CONFIGURATION:-${DEFAULT_CONFIGURATION}}}"
DISPLAY_NAME="${CLI_DISPLAY_NAME:-${SAVED_DISPLAY_NAME:-${DEFAULT_DISPLAY_NAME}}}"
REFRESH_DAYS="${CLI_REFRESH_DAYS:-${SAVED_REFRESH_DAYS:-${DEFAULT_REFRESH_DAYS}}}"

case "${MODE}" in
  list-devices)
    require_macos_xcode
    list_ios_devices_table
    exit 0
    ;;
  uninstall-auto-refresh)
    uninstall_launch_agent
    exit 0
    ;;
  auto-refresh-tick)
    validate_inputs
    run_auto_refresh_tick
    exit 0
    ;;
esac

# Auto-detect Team ID if not supplied or saved.
if [[ -z "${TEAM_ID}" ]]; then
  set +e
  DETECTED_TEAM="$(detect_team_id)"
  DETECT_RC=$?
  set -e
  if [[ "${DETECT_RC}" -eq 3 ]]; then
    exit 1
  fi
  TEAM_ID="${DETECTED_TEAM}"
fi

# Derive default Bundle ID once Team ID is known (or user-scoped fallback for --open-xcode/--generate-only).
if [[ -z "${BUNDLE_ID}" ]]; then
  if [[ -n "${TEAM_ID}" ]]; then
    TEAM_LOWER="$(printf '%s' "${TEAM_ID}" | tr '[:upper:]' '[:lower:]')"
    BUNDLE_ID="com.personal.${TEAM_LOWER}.wblock"
  else
    USER_SLUG="$(whoami | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')"
    [[ -n "${USER_SLUG}" ]] || USER_SLUG="user"
    BUNDLE_ID="com.personal.${USER_SLUG}.wblock"
  fi
fi

validate_inputs

case "${MODE}" in
  generate-only)
    generate_personal_project "${TEAM_ID}" "${BUNDLE_ID}" "${DISPLAY_NAME}"
    exit 0
    ;;
  open-xcode)
    require_macos_xcode
    build_ios_rust_engine
    generate_personal_project "${TEAM_ID}" "${BUNDLE_ID}" "${DISPLAY_NAME}"
    save_config
    log "Opening ${PERSONAL_PROJECT} in Xcode…"
    open "${PERSONAL_PROJECT}"
    echo ""
    echo "Next steps in Xcode:"
    echo "  1. Select your iPhone in the top destination bar."
    echo "  2. If Team is blank, pick your Personal Team in Signing & Capabilities for BOTH 'wBlock' and 'wBlock Scripts iOS'."
    echo "  3. Press Cmd+R to build and install '${DISPLAY_NAME}' onto your iPhone."
    exit 0
    ;;
  install-auto-refresh)
    if [[ -n "${DEVICE_INPUT}" && -z "${DEVICE_UDID}" ]]; then
      require_macos_xcode
      RESOLVED_LINE="$(resolve_ios_device "${DEVICE_INPUT}")" || die "Could not resolve device '${DEVICE_INPUT}'."
      DEVICE_UDID="$(printf '%s' "${RESOLVED_LINE}" | cut -f1)"
    fi
    install_launch_agent
    exit 0
    ;;
esac

# Default mode: full build + sign + install onto iPhone via official Xcode & devicectl.
require_macos_xcode

if [[ -z "${TEAM_ID}" ]]; then
  cat >&2 <<'EOF'
[wBlock Personal] ERROR: Could not auto-detect an Apple Development Team ID.

One-time Xcode setup (free Apple ID, $0):
  1. Open Xcode -> Settings (Cmd+,) -> Accounts -> click '+' -> sign in with your Apple ID.
  2. Click 'Manage Certificates...' -> '+' -> 'Apple Development' (or simply run with --open-xcode once).
  3. Re-run: ./scripts/install-ios-personal-xcode.sh
EOF
  exit 1
fi

set +e
DEVICE_LINE="$(resolve_ios_device "${DEVICE_INPUT}")"
DEV_RC=$?
set -e
if [[ "${DEV_RC}" -eq 3 ]]; then
  exit 1
elif [[ "${DEV_RC}" -ne 0 || -z "${DEVICE_LINE}" ]]; then
  echo "[wBlock Personal] ERROR: No matching paired iOS device found." >&2
  echo "  - Plug in your iPhone via USB, unlock it, and tap 'Trust This Computer'." >&2
  echo "  - Run './scripts/install-ios-personal-xcode.sh --list-devices' to inspect visible devices." >&2
  exit 1
fi

DEVICE_UDID="$(printf '%s' "${DEVICE_LINE}" | cut -f1)"
DEVICE_NAME="$(printf '%s' "${DEVICE_LINE}" | cut -f2)"
DEVICE_DEV_MODE="$(printf '%s' "${DEVICE_LINE}" | cut -f3)"
DEVICE_TRANSPORT="$(printf '%s' "${DEVICE_LINE}" | cut -f4)"
DEVICE_TUNNEL="$(printf '%s' "${DEVICE_LINE}" | cut -f5)"

log "Target iPhone: ${DEVICE_NAME} (UDID=${DEVICE_UDID}, transport=${DEVICE_TRANSPORT}, state=${DEVICE_TUNNEL})"
if [[ "${DEVICE_DEV_MODE}" == "disabled" ]]; then
  log "WARNING: Developer Mode is currently OFF on '${DEVICE_NAME}'."
  log "Enable it on iPhone: Settings -> Privacy & Security -> Developer Mode (requires one reboot)."
fi

save_config
build_ios_rust_engine
generate_personal_project "${TEAM_ID}" "${BUNDLE_ID}" "${DISPLAY_NAME}"
build_and_install_to_iphone "${TEAM_ID}" "${DEVICE_UDID}" "${CONFIGURATION}"

cat <<EOF

Done! '${DISPLAY_NAME}' has been installed on '${DEVICE_NAME}' (2 App IDs total, 100% official Xcode).

First-time checklist on iPhone:
  1. If iOS shows 'Untrusted Developer', open:
     Settings -> General -> VPN & Device Management -> tap your Apple ID -> Trust.
  2. Enable the Safari extension:
     Settings -> Apps -> Safari -> Extensions -> '${DISPLAY_NAME}' -> ON -> All Websites: Allow.
     (Keep App Store 'wBlock 1..5' ON for ad blocking, and keep App Store 'wBlock Scripts' OFF.)

Enable wireless Wi-Fi auto-refresh every ${REFRESH_DAYS} days (optional, 100% Apple built-in):
  1. In Xcode -> Window -> Devices and Simulators -> select '${DEVICE_NAME}' -> check 'Connect via network'.
  2. Run: ./scripts/install-ios-personal-xcode.sh --install-auto-refresh
EOF
