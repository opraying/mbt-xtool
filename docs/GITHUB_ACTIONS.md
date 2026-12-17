# `mx` GitHub Actions & Reusable Release Workflows

`opraying/mbt-xtool` provides three composable GitHub Actions primitives for MoonBit apps configured with `mx.jsonc` (with IDE `$schema` autocomplete via [`schemas/mx.schema.json`](../schemas/mx.schema.json); legacy `mx.toml` falls back cleanly):

1. **`opraying/mbt-xtool/setup`** — Composite action that installs MoonBit, `mx` (SHA-256 verified binary release), optional Zig, and optional `mx sdk install` caches.
2. **`opraying/mbt-xtool/changeset`** — Zero-dependency Changesets-style version & `CHANGELOG.md` manager for `mx.jsonc` (or `mx.toml`) + `moon.mod` apps (does not require Node/npm or conflict with `mbt-workspace` core release trains).
3. **`opraying/mbt-xtool/.github/workflows/release-app.yml`** — Reusable workflow that builds `web` + multi-OS native bundles via `mx pack`, deploys the `web` preview to **GitHub Pages**, validates outputs with `mx inspect --json`, and publishes artifacts + `SHA256SUMS-<tag>.txt` to **GitHub Releases**.

---

## 1. Architecture Overview (Single-Ubuntu & Dual-Runner Modes, `mx.jsonc` as SSOT)

`release-app.yml` runs coordinated jobs across two modes:

```text
plan (ubuntu-24.04)
  ├── pack-cross (ubuntu-24.04)  ──► web, linux-*, windows-*, android-* (+ macos-*/ios-* when apple_on_ubuntu=true)
  │     └── deploy-pages (if deploy_pages && web enabled)
  └── pack-apple (macos-15, skipped when apple_on_ubuntu=true) ──► macos-*, ios-*
        └── release (merges artifacts + SHA256SUMS-<tag>.txt + Pages link)
```

- **Single-Ubuntu Cross Mode (Zero macOS Runner)**:
  - Pass a private `darwin_sdk_repo` (default `opraying/darwin-sdk-cache`, tag `xcode-26.6`, asset `apple-sdks-xcode-26.6-slim.tar.gz`) + secret `MX_DARWIN_SDK_TOKEN` (or `apple_runner: ubuntu`).
  - `pack-cross` installs LLVM 19 (`clang`, `lld`/`ld64.lld`, `llvm-ar`), caches the slimmed Darwin SDK under `~/.cache/mbt/sdk/darwin-sysroot`, compiles MoonBit/ObjC/C via `mx` + pure-Rust `.dmg` (`apple-dmg`) / `.pkg` (XAR+BOM+CPIO) / `lipo` / `apple-codesign`, and optionally notarizes via pure-Rust Notary v2 (`Stapler`).
  - **Apple SDK Version & Liquid Glass Note**: The default `xcode-26.6` archive (`apple-sdks-xcode-26.6-slim.tar.gz`) includes Xcode 26.6 SDKs for macOS, iOS/iPadOS, watchOS, tvOS, and visionOS (plus Simulators), providing `LC_BUILD_VERSION sdk >= 26.0` and full **Liquid Glass** API support (`NSGlassEffectView`, `UIGlassEffect`). Older archives such as `v15.4` (`MacOSX15.4.sdk.tar.gz`) target macOS 15 APIs only; override `darwin_sdk_tag` / `darwin_sdk_asset` whenever targeting a different Xcode SDK version.
  - Public demos without `MX_DARWIN_SDK_TOKEN` automatically fall back to `macos-15` under `apple_runner: auto`.
- **3-Layer CI Caching (`mbt-sdk-v2`, `mbt-tools-v2`, `mbt-build-v2`)**:
  - `pack-cross` and `pack-apple` split GitHub Actions caching into three independent layers so heavy SDKs and toolchains are not re-downloaded across builds:
    1. `mbt-sdk-v2`: `~/.cache/mbt/sdk` (Darwin SDK sysroot stamped with `.sdk-stamp`, `xwin` MSVC CRT/WinSDK, WinAppSDK, AppImage runtime) — invalidated only when SDK versions/inputs change;
    2. `mbt-tools-v2`: `~/.local/bin` + `~/.moon/{bin,lib,include}` (MoonBit compiler & `mx` CLI) — skipped reinstalling on cache hit when pinned;
    3. `mbt-build-v2`: `~/.moon/registry`, `.mooncakes`, and `_build` (MoonBit packages and incremental native/JS build outputs).

- **`mx.jsonc` as Single Source of Truth**:
  - `targets: auto` inspects `entry` in `mx.jsonc` and selects `web`, `macos-arm64`, `linux-x86_64`, `windows-<arch>`, `android-arm64` (or `android-universal` when `android.abis` has >= 2 entries), and `ios-arm64` / `ios-sim-arm64` (when `entry.ios` is set). Specify explicit `targets:` for `macos-x86_64`, `macos-universal`, `linux-arm64`, etc.
  - Leaving `*_format` empty defers directly to `formats` in `mx.jsonc`.
  - Incremental target re-runs (e.g., dispatching `targets: windows-x86_64`) merge updated hashes into the existing `SHA256SUMS-<tag>.txt` and preserve previously uploaded assets and Pages URLs.
  - Note: the slimmed `pack-cross` job delegates Windows `xwin` sysroot normalization, `clang` flag handling, and WinAppSDK case resolution directly to `mx` itself (`mx` built from latest `main` / next release).
- **Post-pack quality gate & Apple notarization**:
  - Packed cross-platform artifacts (`.zip`, `.msix`, `.deb`, `.rpm`, `.AppImage`, `.tar.gz`, `.apk`, `.aab`) and Apple outputs (`.app` before `.app.zip` archiving, `.dmg`, `.pkg`, `.ipa`) run through `mx inspect --json` in memory with zero temp extraction (checking PE `RT_MANIFEST` WinRT DLL completeness, XAR/UDIF metadata, bundle binaries, etc.). Unsigned open-source `.aab` warnings are downgraded to `::warning::` when `MX_ANDROID_KEYSTORE` is unset, while structural errors fail the job immediately.
  - When `MX_NOTARY_KEY`, `MX_NOTARY_KEY_ID`, and `MX_NOTARY_ISSUER` are set, `pack-apple` automatically invokes `mx sign <artifact> --notarize` on produced macOS `.dmg`, `.pkg`, and `.app` bundles (before `.app.zip` archiving so the stapled ticket stays inside); when `MX_APPLE_P12` or `MX_APPLE_INSTALLER_P12` is set, an ephemeral macOS keychain is created and deleted on exit.

---

## 2. Quick Start

### A. Changesets-Driven App Release (Recommended for Downstream Apps)

1. Add `.changeset/config.json` and `.changeset/README.md` in your app repository.
2. When making a user-facing change, add a markdown file such as `.changeset/add-theme-export.md`:

```markdown
---
bump: minor
---

Add OKLCH token export preview in Web and macOS studio.
```

3. Add `.github/workflows/release.yml`:

```yaml
name: release

on:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: write
  pull-requests: write
  pages: write
  id-token: write

jobs:
  changeset:
    runs-on: ubuntu-24.04
    outputs:
      should_release: ${{ steps.cs.outputs.should-release }}
      tag: ${{ steps.cs.outputs.tag }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
          fetch-tags: true

      - id: cs
        uses: opraying/mbt-xtool/changeset@main
        with:
          mode: status

      - id: version
        if: steps.cs.outputs.has-changesets == 'true'
        uses: opraying/mbt-xtool/changeset@main
        with:
          mode: version

      - if: steps.cs.outputs.has-changesets == 'true'
        uses: peter-evans/create-pull-request@v7
        with:
          branch: changeset-release/main
          title: "chore: release ${{ steps.version.outputs.tag }}"
          commit-message: "chore: release ${{ steps.version.outputs.tag }}"
          body-path: ${{ steps.version.outputs.pr-body-file }}
          delete-branch: true

  release:
    needs: changeset
    if: needs.changeset.outputs.should_release == 'true'
    uses: opraying/mbt-xtool/.github/workflows/release-app.yml@main
    with:
      tag: ${{ needs.changeset.outputs.tag }}
      targets: auto
      accept_ms_license: true
    secrets: inherit
```

**Flow**:
- Merging feature PRs with `.changeset/*.md` opens or updates a **`chore: release vX.Y.Z`** Release PR (`mx.jsonc`, `moon.mod`, `CHANGELOG.md`).
- Merging that Release PR into `main` leaves `0` pending changesets without a `v<version>` tag yet -> builds `web` + native targets, deploys **GitHub Pages**, and publishes the **GitHub Release**.

### B. Tag-Driven Example App Release (Monorepo / `examples/*`)

```yaml
name: example-release

on:
  push:
    tags: ["v*"]
  workflow_dispatch:

permissions:
  contents: write
  pages: write
  id-token: write

jobs:
  release:
    uses: opraying/mbt-xtool/.github/workflows/release-app.yml@main
    with:
      project_dir: "."
      manifest: examples/notebook/mx.jsonc
      targets: web,macos-universal,linux-x86_64,windows-x86_64,android-arm64
      accept_ms_license: true
    secrets: inherit
```

> **Monorepo tip**: If `entry` paths inside `examples/notebook/mx.jsonc` are written relative to the repository root (e.g. `"macos": "examples/notebook/macos"`), keep `project_dir: "."` and pass `manifest: examples/notebook/mx.jsonc`. Only set `project_dir` to a subdirectory when `entry` paths inside that `mx.jsonc` are relative to that subdirectory.

---

## 3. Workflow Inputs Reference (`release-app.yml`)

| Input | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `tag` | `string` | `""` | Release tag (defaults to `v<mx.jsonc version>` or `github.ref_name` on tag push) |
| `ref` | `string` | `""` | Git ref or SHA to checkout (defaults to triggering SHA) |
| `project_dir` | `string` | `"."` | Directory containing `mx.jsonc` (or `mx.toml`, relative to repo root) |
| `manifest` | `string` | `""` | Explicit path to `mx.jsonc` (overrides `project_dir/mx.jsonc`) |
| `variant` | `string` | `""` | Optional `variant.<name>` overlay in `mx.jsonc` |
| `targets` | `string` | `"auto"` | Comma-separated targets or `auto` (`web`, `macos-*`, `linux-*`, `windows-*`, `android-*`, `ios-*`) |
| `macos_format` | `string` | `""` | Optional macOS format override (`dmg`, `pkg`, `app`; empty uses `mx.jsonc`) |
| `linux_format` | `string` | `""` | Optional Linux format override (`deb`, `rpm`, `tar.gz`, `appimage`; empty uses `mx.jsonc`) |
| `windows_format` | `string` | `""` | Optional Windows format override (`zip`, `msix`; empty uses `mx.jsonc`) |
| `android_format` | `string` | `""` | Optional Android format override (`apk`, `aab`; empty uses `mx.jsonc`) |
| `mx_version` | `string` | `"latest"` | `mx` release tag from `opraying/mbt-xtool` (slimmed `pack-cross` expects `mx` with built-in JSONC, `xwin` sysroot normalization, and PE/ZIP `mx inspect`) |
| `deploy_pages` | `boolean` | `true` | Deploy `web` output to GitHub Pages when `web` is enabled |
| `create_release` | `boolean` | `true` | Publish GitHub Release with packed artifacts and `SHA256SUMS-<tag>.txt` |
| `prerelease` | `boolean` | `false` | Mark GitHub Release as prerelease |
| `draft` | `boolean` | `false` | Create GitHub Release as draft |
| `release_notes` | `string` | `""` | Explicit release notes markdown (overrides `CHANGELOG.md` extraction) |
| `changelog_file` | `string` | `"CHANGELOG.md"` | Changelog file path (relative to `project_dir` or repo root) |
| `accept_ms_license` | `boolean` | `false` | Required `true` to install Microsoft `xwin` + WinAppSDK for Windows WinUI 3 targets |
| `zig_version` | `string` | `"0.14.1"` | Zig toolchain version used on Ubuntu cross-build runners |
| `moon_registry_url` | `string` | `""` | Optional custom MoonBit registry URL (`~/.moon/config.json` + `moon update`) |
| `apple_runner` | `string` | `"auto"` | Apple build host: `auto` (Ubuntu when `darwin_sdk_repo` + `MX_DARWIN_SDK_TOKEN` available, else `macos-15`), `ubuntu`, or `macos` |
| `darwin_sdk_repo` | `string` | `"opraying/darwin-sdk-cache"` | GitHub repo hosting slimmed `MacOSX*.sdk` / `iPhoneOS*.sdk` tarballs for Ubuntu cross-builds |
| `darwin_sdk_tag` | `string` | `"xcode-26.6"` | Release tag inside `darwin_sdk_repo` |
| `darwin_sdk_asset` | `string` | `"apple-sdks-xcode-26.6-slim.tar.gz"` | Tarball filename (or comma-separated list, e.g. `MacOSX.sdk.tar.gz,iPhoneOS.sdk.tar.gz`) inside `darwin_sdk_repo` |

---

## 4. Public Demos vs. Production Signing (Secrets Reference)

`release-app.yml` supports **zero-secret public demos** out of the box (adhoc macOS/iOS simulator or unsigned `.apk`/`.zip`/`.deb`/`.tar.gz`) **and** **signed production releases** when GitHub Secrets are configured.

For file-based secrets (`MX_APPLE_P12`, `MX_APPLE_MOBILEPROVISION`, `MX_NOTARY_KEY`, `MX_ANDROID_KEYSTORE`, `MX_WINDOWS_CERT_PATH`), CI automatically detects whether the secret is:
1. A **Base64-encoded binary payload** (decoded strictly with `validate=True` inside Python via `os.environ`, never passed on argv),
2. A **PEM / ASCII-armored block** (`-----BEGIN ...`, after whitespace trimming), or
3. An existing **file path**.

Decoded files and imported GPG keyrings (`GNUPGHOME`) live inside a private `chmod 700` temp directory (`chmod 600` per file) and are automatically deleted on exit via `trap`.

| Secret | Platform | Accepted Value |
| :--- | :--- | :--- |
| `MX_DARWIN_SDK_TOKEN` | Apple on Ubuntu | GitHub PAT (`repo` read scope) for downloading cached SDK tarballs from a private `darwin_sdk_repo` |
| `MX_APPLE_SIGN_IDENTITY` | macOS / iOS | Signing identity name (or leave empty / `"adhoc"` for public demos) |
| `MX_APPLE_P12` | macOS / iOS | Base64 `.p12` Application certificate bundle (or path) |
| `MX_APPLE_P12_PASSWORD` | macOS / iOS | Password protecting `MX_APPLE_P12` |
| `MX_APPLE_INSTALLER_SIGN_IDENTITY` | macOS `.pkg` | Installer signing identity (optional) |
| `MX_APPLE_INSTALLER_P12` | macOS `.pkg` | Base64 `Developer ID Installer` `.p12` certificate bundle (or path) |
| `MX_APPLE_INSTALLER_P12_PASSWORD` | macOS `.pkg` | Password protecting `MX_APPLE_INSTALLER_P12` |
| `MX_APPLE_MOBILEPROVISION` | iOS `.ipa` | Base64 `.mobileprovision` provisioning profile (or path) |
| `MX_NOTARY_KEY` | macOS | Base64 or PEM `.p8` App Store Connect API key (`AuthKey_<id>.p8`) |
| `MX_NOTARY_KEY_ID` | macOS | App Store Connect Key ID (also needed for `notary` filename) |
| `MX_NOTARY_ISSUER` | macOS | App Store Connect Issuer UUID |
| `MX_ANDROID_KEYSTORE` | Android | Base64 `.jks` / `.keystore` file (or path) |
| `MX_ANDROID_KEYSTORE_PASS` | Android | Keystore password |
| `MX_ANDROID_KEY_ALIAS` | Android | Key alias inside the keystore |
| `MX_ANDROID_KEY_PASS` | Android | Key password (defaults to keystore password if omitted) |
| `MX_WINDOWS_CERT_PATH` | Windows | Base64 `.pfx` code-signing certificate (or path) |
| `MX_WINDOWS_CERT_PASSWORD` | Windows | Password for `.pfx` |
| `MX_WINDOWS_SIGN_COMMAND` | Windows | Custom HSM signing command template (`%1` = artifact path) |
| `MX_GPG_KEY` | Linux | Key ID/fingerprint, or ASCII-armored private GPG key (imported into ephemeral `GNUPGHOME`) |

### Encoding File Secrets for GitHub

```bash
# macOS (avoid line wrapping):
base64 -i release-cert.p12 | tr -d '\n' | pbcopy
base64 -i release.keystore  | tr -d '\n' | pbcopy

# Linux (GNU coreutils):
base64 -w 0 release-cert.p12
```

---

## 5. Repository Settings & Troubleshooting

- **GitHub Pages**: `Settings -> Pages -> Build and deployment -> Source: GitHub Actions`.
- **Release PRs**: `Settings -> Actions -> General -> Workflow permissions -> Allow GitHub Actions to create and approve pull requests` (required by `peter-evans/create-pull-request`).
- **Windows WinUI 3 (`xwin` + WinAppSDK)**: Ensure `accept_ms_license: true` is passed to `release-app.yml` when `windows` is enabled in `mx.jsonc`.
- **Registry Dependencies**: CI runs with `MOON_WORK=off`, so dependencies declared in `moon.mod` must be resolvable from the configured MoonBit registry (default `mooncakes.io`, or set `moon_registry_url`).

---

## 6. Self-Hosted Private Darwin SDK Cache (`templates/darwin-sdk-cache/`)

Because Apple Xcode SDKs cannot be redistributed publicly, single-Ubuntu Apple cross-builds (`apple_runner: ubuntu` or `auto`) fetch slimmed `.sdk` tarballs at CI time from a **Private** repository you own using `MX_DARWIN_SDK_TOKEN`.

### 1. Set Up Your Private SDK Cache Repository

Clone or copy [`templates/darwin-sdk-cache/`](../templates/darwin-sdk-cache/) (`README.md`, `scripts/slim-sdk.sh`, `.github/workflows/publish-sdk.yml`) into a **Private** repository (e.g. `your-org/darwin-sdk-cache`), then trigger **Actions -> `publish-sdk` -> Run workflow**:

| Mode (`source`) | Runner | Secrets Needed | Recommended Use |
| :--- | :--- | :--- | :--- |
| **`runner`** *(default)* | `macos-26` or `macos-15` | None | Extracts preinstalled Xcode from GitHub's hosted macOS runner in ~2 min with zero Apple ID / 2FA setup (`macos-26` provides Xcode 26+ / Liquid Glass SDKs). |
| **`xcodes`** | `macos-26` or `macos-15` | `APPLE_ID`, `APPLE_PASSWORD`, optional `FASTLANE_SESSION` | Downloads exact/beta Xcode releases using `xcodes`. |
| **`xip-url`** | `ubuntu-24.04` | Optional `XIP_AUTH_HEADER` | Streams and slims an `Xcode.xip` via `mx sdk extract-xcode --slim` without a macOS runner. |

`publish-sdk.yml` enforces a `verify-private` job (failing immediately if the repository is public), strips bloat (`usr/share/man`, `doc`, `Kernel.framework`, `DriverKit*`), normalizes Xcode 27+ `arm64e.x1-*` `.tbd` stubs for `ld64.lld`, and publishes both per-platform `*.sdk.tar.gz` and combined `apple-sdks-<tag>-slim.tar.gz` assets + `SHA256SUMS.txt` + `sdk-manifest.json` to a GitHub Release.

### 2. Wire `MX_DARWIN_SDK_TOKEN` & Consume in App Workflows

1. Create a Fine-Grained Personal Access Token scoped **only** to `your-org/darwin-sdk-cache` with **`Contents: Read-only`**, and save it as Secret **`MX_DARWIN_SDK_TOKEN`** in your app repo/org.
2. Reference the published release tag and asset in your caller workflow:

```yaml
uses: opraying/mbt-xtool/.github/workflows/release-app.yml@main
with:
  apple_runner: ubuntu
  darwin_sdk_repo: your-org/darwin-sdk-cache
  darwin_sdk_tag: xcode-26.2
  darwin_sdk_asset: apple-sdks-xcode-26.2-slim.tar.gz
  accept_ms_license: true
secrets: inherit
```
