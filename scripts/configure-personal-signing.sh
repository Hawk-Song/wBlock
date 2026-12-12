#!/usr/bin/env bash
# Rewrites wBlock's Bundle Identifier prefix, App Group, iCloud container, and
# Apple Developer Team ID in your local working copy so you can build & sign
# wBlock in Xcode for your own iPhone / iPad / Mac.
#
# Usage:
#   ./scripts/configure-personal-signing.sh --team <TEAM_ID> --prefix <BUNDLE_PREFIX> [--no-icloud]
#
# Example:
#   ./scripts/configure-personal-signing.sh --team ABCDE12345 --prefix com.yourname.wBlock --no-icloud
#
# Tip: Keep these local signing edits uncommitted (or revert with `git checkout -- .`
# before pulling upstream updates).

set -euo pipefail

TEAM_ID=""
BUNDLE_PREFIX=""
DISABLE_ICLOUD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --team)
      TEAM_ID="${2:-}"
      shift 2
      ;;
    --prefix)
      BUNDLE_PREFIX="${2:-}"
      shift 2
      ;;
    --no-icloud)
      DISABLE_ICLOUD=1
      shift
      ;;
    -h|--help)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -z "$TEAM_ID" || -z "$BUNDLE_PREFIX" ]]; then
  echo "Usage: $0 --team <TEAM_ID> --prefix <BUNDLE_PREFIX> [--no-icloud]" >&2
  exit 2
fi

if [[ ! "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "Warning: Team ID '$TEAM_ID' does not look like a standard 10-character Apple Team ID (continuing anyway)." >&2
fi

if [[ ! "$BUNDLE_PREFIX" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
  echo "Error: --prefix must be a valid reverse-DNS identifier (e.g. com.yourname.wBlock)." >&2
  exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "$ROOT" "$TEAM_ID" "$BUNDLE_PREFIX" "$DISABLE_ICLOUD" <<'PY'
import pathlib, plistlib, sys

root = pathlib.Path(sys.argv[1])
team_id = sys.argv[2]
prefix = sys.argv[3]
disable_icloud = sys.argv[4] == "1"

old_team = "DNP7DGUB7B"
old_prefix = "skula.wBlock"

targets = [
    "wBlock.xcodeproj/project.pbxproj",
    "wBlock Scripts/Info.plist",
    "wBlockCoreService/GroupIdentifier.swift",
    "wBlockCoreService/ContentBlockerTargets.swift",
    "wBlockCoreService/WebExtensionRequestHandler.swift",
    "wBlockCoreService/HeadlessLaunch.swift",
    "wBlockCoreService/UserScriptManager.swift",
    "wBlockCoreService/wBlockCoreService.swift",
    "wBlockCoreService/FilterArtifactStorage.swift",
    "wBlockCoreService/FilterUpdateXPC.swift",
    "wBlock/SafariExtensionSetupSupport.swift",
    "wBlock/AppFilterManager+DisabledSites.swift",
    "wBlock/ZapperRuleManager.swift",
    "wBlock/AutoUpdateLaunchAgentManager.swift",
]

for ent in sorted(root.rglob("*.entitlements")):
    rel = ent.relative_to(root).as_posix()
    if rel not in targets and not rel.startswith("Packages/"):
        targets.append(rel)

updated_count = 0
for rel in targets:
    p = root / rel
    if not p.exists():
        continue
    original = p.read_text(encoding="utf-8")
    updated = original.replace(old_team, team_id).replace(old_prefix, prefix)
    if updated != original:
        p.write_text(updated, encoding="utf-8")
        updated_count += 1

if disable_icloud:
    ent_path = root / "wBlock/wBlock.entitlements"
    if ent_path.exists():
        with ent_path.open("rb") as f:
            plist = plistlib.load(f)
        removed = False
        for key in ("com.apple.developer.icloud-container-identifiers", "com.apple.developer.icloud-services"):
            if key in plist:
                del plist[key]
                removed = True
        if removed:
            with ent_path.open("wb") as f:
                plistlib.dump(plist, f, sort_keys=False)
            print("Removed iCloud/CloudKit entitlements from wBlock/wBlock.entitlements")

print(f"Configured personal signing in {updated_count} files:")
print(f"  Team ID:       {team_id}")
print(f"  Bundle Prefix: {prefix}")
print(f"  App Group:     group.{prefix}")
if not disable_icloud:
    print(f"  iCloud ID:     iCloud.{prefix}")
PY
