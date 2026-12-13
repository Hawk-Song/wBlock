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
