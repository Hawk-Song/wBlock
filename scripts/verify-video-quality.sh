#!/usr/bin/env bash
set -euo pipefail

# Five-Pillar Video Subsystem Quality, Benchmark, Memory & Crash-Safety Gate
#
# Proves:
#   1. Feature Parity  (JS contract tests + Native unit tests + Real Loopback HTTP E2E)
#   2. Performance     (JS idle-page/Mutation/XHR benchmarks + Native Remux/AES/M3U8/WriteAmp)
#   3. Memory Budget   (Darwin phys_footprint peak scaling + 30-round soak + FD leak + JS heap)
#   4. Architecture    (Cohesion LOC/complexity budgets + Coupling layer/isolation + AGENTS rules)
#   5. Crash Safety    (Static crash anti-patterns + 900+ Fuzz + 50-round cancel torture stress)
#
# Usage:
#   ./scripts/verify-video-quality.sh [--mode baseline|strict] [--save-baseline PATH] [--compare PATH] [--skip-build]

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

MODE="baseline"
SAVE_BASELINE=""
COMPARE_PATH=""
SKIP_BUILD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      MODE="${2:-baseline}"
      shift 2
      ;;
    --save-baseline)
      SAVE_BASELINE="${2:-}"
      shift 2
      ;;
    --compare)
      COMPARE_PATH="${2:-}"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    -h|--help)
      sed -n '3,16p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

TMP="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP"
}
trap cleanup EXIT

ARCH_JSON="$TMP/arch.json"
JS_JSON="$TMP/js.json"
NATIVE_JSON="$TMP/native.json"

echo "[video-quality] Step 1/5: Architecture cohesion, coupling & static crash-risk gate ($MODE mode)"
node scripts/video-quality/check_architecture.mjs --mode "$MODE" --json "$ARCH_JSON"

echo ""
echo "[video-quality] Step 2/5: Existing JS regression & Cloudflare exclusion suites"
node scripts/test_video_sniffer.mjs
node scripts/test_cloudflare_turnstile_exclusions.mjs

echo ""
echo "[video-quality] Step 3/5: JS extended contracts, performance, memory soak & hostile fuzz"
node scripts/video-quality/bench_js_sniffer.mjs --json "$JS_JSON"

echo ""
echo "[video-quality] Step 4/5: Build wBlockCoreService (arm64 only) & run Native suites"
if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  if ! xcodebuild -version >/dev/null 2>&1; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi
DERIVED_DATA="${WBLOCK_VIDEO_QUALITY_DERIVED_DATA:-$HOME/Library/Developer/Xcode/DerivedData/wBlock-VideoQuality}"
CORE_PRODUCTS="$DERIVED_DATA/Build/Products/Debug"

if [[ ! -d "$ROOT/Packages/wblock-engine/build/WBE.xcframework" ]]; then
  echo "[video-quality] Building WBE.xcframework..."
  "$ROOT/Packages/wblock-engine/scripts/build-xcframework.sh"
fi

if [[ "$SKIP_BUILD" -eq 0 || ! -d "$CORE_PRODUCTS/wBlockCoreService.framework" ]]; then
  echo "[video-quality] Building wBlockCoreService (Debug, macOS arm64 only)..."
  xcodebuild -project wBlock.xcodeproj \
    -scheme wBlockCoreService \
    -configuration Debug \
    -destination 'platform=macOS,arch=arm64' \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES \
    CODE_SIGNING_ALLOWED=NO \
    -derivedDataPath "$DERIVED_DATA" \
    build > "$TMP/xcodebuild.log" 2>&1 || {
      echo "[video-quality] xcodebuild failed; tailing log:" >&2
      tail -60 "$TMP/xcodebuild.log" >&2
      exit 1
    }
fi

echo "[video-quality] Verifying compiler-level 3-domain isolation (independent swiftc -typecheck)..."
MACOS_SDK="$(xcrun --show-sdk-path)"
WBE_MAC_HEADERS="$(ls -d "$ROOT"/Packages/wblock-engine/build/WBE.xcframework/macos-*/Headers | head -n 1)"
swiftc -typecheck -sdk "$MACOS_SDK" -target arm64-apple-macos12.3 \
  wBlockCoreService/VideoPlayback/*.swift
swiftc -typecheck -sdk "$MACOS_SDK" -target arm64-apple-macos12.3 \
  wBlockCoreService/GroupIdentifier.swift \
  wBlockCoreService/VideoShared/*.swift \
  wBlockCoreService/VideoSniffing/*.swift
swiftc -typecheck -sdk "$MACOS_SDK" -target arm64-apple-macos12.3 \
  -I "$CORE_PRODUCTS" -I "$WBE_MAC_HEADERS" \
  wBlockCoreService/GroupIdentifier.swift \
  wBlockCoreService/VideoShared/*.swift \
  wBlockCoreService/VideoDownloading/*.swift
echo "[video-quality] PASS: VideoPlayback, VideoSniffing, and VideoDownloading independently typecheck with ZERO cross-domain files!"

echo "[video-quality] Compiling & running scripts/test_video_downloader.swift..."
swiftc -parse-as-library \
  -F "$CORE_PRODUCTS" -I "$CORE_PRODUCTS" -I "$CORE_PRODUCTS/include" -L "$CORE_PRODUCTS" \
  -framework wBlockCoreService \
  -Xlinker -rpath -Xlinker "$CORE_PRODUCTS" \
  scripts/test_video_downloader.swift -o "$TMP/test_video_downloader"
"$TMP/test_video_downloader"

echo "[video-quality] Compiling & running scripts/video-quality/verify_native_video.swift..."
swiftc -parse-as-library \
  -F "$CORE_PRODUCTS" -I "$CORE_PRODUCTS" -I "$CORE_PRODUCTS/include" -L "$CORE_PRODUCTS" \
  -framework wBlockCoreService \
  -Xlinker -rpath -Xlinker "$CORE_PRODUCTS" \
  scripts/video-quality/verify_native_video.swift -o "$TMP/verify_native_video"
"$TMP/verify_native_video" --json "$NATIVE_JSON"

echo ""
echo "[video-quality] Step 5/5: Aggregating Five-Pillar Scorecard"
COMPARE_ARGS=(--arch "$ARCH_JSON" --js "$JS_JSON" --native "$NATIVE_JSON" --mode "$MODE")
if [[ -n "$SAVE_BASELINE" ]]; then
  COMPARE_ARGS+=(--save "$SAVE_BASELINE")
fi
if [[ -n "$COMPARE_PATH" ]]; then
  COMPARE_ARGS+=(--compare "$COMPARE_PATH")
fi
node scripts/video-quality/compare_reports.mjs "${COMPARE_ARGS[@]}"

if [[ -n "$SAVE_BASELINE" ]]; then
  echo "[video-quality] Baseline snapshot saved to: $SAVE_BASELINE"
fi
