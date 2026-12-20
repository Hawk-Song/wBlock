# Repository Agent Instructions (`Hawk-Song/wBlock`)

## Mandatory Build Rules

1. **macOS Builds: Apple Silicon (`arm64`) Only — No Intel (`x86_64`)**
   - Always build macOS targets with `ARCHS=arm64` only.
   - Never build Intel (`x86_64`) or Universal (`arm64 x86_64`) macOS binaries in CI workflows (`.github/workflows/ci.yml`), packaging scripts (`scripts/build-dmg.sh`, `scripts/package-adhoc-macos.sh`), or manual `xcodebuild` invocations.
   - Name Ad-Hoc preview archives `wBlock-macOS-arm64.zip` (artifact `wBlock-macOS-arm64`).

2. **macOS Cross-SDK Compatibility**
   - Do not use SwiftUI's `_AVKit_SwiftUI` `VideoPlayer`; wrap native `AVPlayerView` (macOS) and `AVPlayerViewController` (iOS) directly via `NSViewRepresentable` / `UIViewControllerRepresentable`.
   - Maintain deployment target compatibility (`MACOSX_DEPLOYMENT_TARGET = 12.3`, `IPHONEOS_DEPLOYMENT_TARGET = 15.4`) with zero availability warnings.

3. **Git Workflow**
   - Keep work on feature branches (e.g., `feat/video-downloader`); do not push directly to `main`.

---

# Upstream wBlock issue and PR replies

For documentation-only changes, briefly say what changed. Skip release numbers and release timing.

When an app fix is merged but unreleased, name the first public wBlock release expected to include it. Say “This fix is scheduled for wBlock 4.0.2” instead of “in the next build” or “in the next release.” The version here is an example. Merging a fix does not make it available to users.

Before posting about an app fix, check the release target against the latest public release. Use the planned release version if specified, otherwise check `MARKETING_VERSION` in `wBlock.xcodeproj/project.pbxproj`. If the target is unclear or still matches the published version, confirm it with the maintainer before promising a version. For a shipped fix, name the release that included it.

# Release announcements

Use concise bullet points for TestFlight release notes and Discord release announcements.
