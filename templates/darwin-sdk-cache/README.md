# darwin-sdk-cache (Private Template)

Self-hosted **private** Apple SDK cache repository for single-Ubuntu cross-compilation with [`opraying/mbt-xtool`](https://github.com/opraying/mbt-xtool) (`mx` + `release-app.yml`).

> **Compliance Notice (Important)**  
> Apple Xcode SDKs are governed by the Apple Software License Agreement and must **never** be uploaded to public repositories. Keep this repository **Private**. The included workflow enforces a mandatory `verify-private` check and refuses to run on public repositories.

---

## Quick Start (Recommended: Zero Apple ID Required)

1. **Create a Private repository** in your GitHub user account or organization (for example `your-org/darwin-sdk-cache`) and copy or clone this template into it:
   - `README.md`
   - `scripts/slim-sdk.sh`
   - `.github/workflows/publish-sdk.yml`
2. **Run the `publish-sdk` GitHub Action** (`Actions -> publish-sdk -> Run workflow`):
   - `source`: **`runner`** (default — extracts the preinstalled Xcode from GitHub's hosted macOS runner; no Apple ID or 2FA needed)
   - `runner_os`: **`macos-26`** (includes Xcode 26+ / macOS 26 & iOS 26 Liquid Glass SDKs; choose `macos-15` if macOS 15 / Xcode 16 is preferred)
   - `xcode_version`: `latest` (or pin e.g. `26.2`)
   - `platforms`: `MacOSX,iPhoneOS,iPhoneSimulator,WatchOS,WatchSimulator,AppleTVOS,AppleTVSimulator,XROS,XRSimulator` (macOS, iOS/iPadOS, watchOS, tvOS, visionOS + Simulators)
   - `bundle_mode`: `both` (publishes both per-platform `MacOSX*.sdk.tar.gz` / `iPhoneOS*.sdk.tar.gz` and combined `apple-sdks-<tag>-slim.tar.gz` + `SHA256SUMS.txt` + `sdk-manifest.json`)
3. **Create a read-only token (`MX_DARWIN_SDK_TOKEN`)**:
   - Create a GitHub Fine-Grained Personal Access Token scoped **only** to this private `darwin-sdk-cache` repository with **`Contents: Read-only`** permission.
   - Add it as an Organization/Repository Secret named **`MX_DARWIN_SDK_TOKEN`** in the consumer app repository (or org).
4. **Configure your app's workflow** using [`opraying/mbt-xtool/.github/workflows/release-app.yml`](https://github.com/opraying/mbt-xtool/blob/main/.github/workflows/release-app.yml):

```yaml
jobs:
  release:
    uses: opraying/mbt-xtool/.github/workflows/release-app.yml@main
    with:
      targets: web,macos-universal,ios-arm64,linux-x86_64,windows-x86_64,android-arm64
      apple_runner: ubuntu
      darwin_sdk_repo: your-org/darwin-sdk-cache
      darwin_sdk_tag: xcode-26.2            # match the published release tag
      darwin_sdk_asset: apple-sdks-xcode-26.2-slim.tar.gz
      accept_ms_license: true
    secrets: inherit # supplies MX_DARWIN_SDK_TOKEN (+ optional signing secrets)
```

From then on, all targets (including `macos-arm64`, `macos-x86_64`, `macos-universal`, `ios-arm64`, and `ios-sim-arm64`) compile, link, package (`.dmg`/`.pkg`/`.ipa`), and optionally sign/notarize directly on `ubuntu-24.04` with zero macOS CI runners.

---

## Acquisition Modes (`publish-sdk.yml`)

| Mode (`source`) | Runner | Apple Account Secrets | When to Use |
| :--- | :--- | :--- | :--- |
| **`runner`** *(default)* | `macos-26` or `macos-15` | None | Extract preinstalled Xcode on GitHub runners in ~2 minutes cleanly without 2FA prompts. |
| **`xcodes`** | `macos-26` or `macos-15` | `APPLE_ID`, `APPLE_PASSWORD`, optional `FASTLANE_SESSION` | Download specific/beta Xcode releases via [`xcodes`](https://github.com/XcodesOrg/xcodes). |
| **`xip-url`** | `ubuntu-24.04` | Optional `XIP_AUTH_HEADER` | Stream & slim an `Xcode.xip` from private storage via `mx sdk extract-xcode --slim` without a macOS runner. |
| Local script | Your Mac | None | Run `./scripts/slim-sdk.sh --xcode /Applications/Xcode.app --tag v26.2` and upload `dist-sdk/*` with `gh release create`. |

### Using `xcodes` Mode (`source: xcodes`)

GitHub Actions has no interactive terminal for Apple 2FA prompts. If your Apple ID has 2FA enabled:
1. Generate a Fastlane session locally (`fastlane spaceauth -u your@apple.com`) and store the exported string in repository Secret `FASTLANE_SESSION`.
2. Add `APPLE_ID` and `APPLE_PASSWORD` repository Secrets.
3. Run `publish-sdk` with `source: xcodes` and `xcode_version: <exact-version>`.

---

## What `scripts/slim-sdk.sh` Keeps & Strips

- **Keeps**: `SDKSettings.json` / `SDKSettings.plist`, `usr/include/**`, `usr/lib/**/*.tbd`, and `System/Library/Frameworks/**/*.framework` headers, modulemaps, and `.tbd` stubs (~65–90 MB compressed vs. 10–30 GB full Xcode).
- **Normalizes**: Rewrites Xcode 27+ Beta `arm64e.x1-*` TBD triples to `arm64-*` and deduplicates target lists for LLVM `ld64.lld` compatibility.
- **Strips**: `usr/share/man`, `usr/share/doc`, `Kernel.framework`, `DriverKit*`, `System/Library/Kernels`, AppleDouble `._*` metadata, Xcode IDE, and simulator runtimes.
