# `mx` GitHub Actions & Reusable Release Workflows

`opraying/mbt-xtool` provides three composable GitHub Actions primitives for MoonBit apps with `mx.toml`:

1. **`opraying/mbt-xtool/setup`** — Composite action that installs MoonBit, `mx` (precompiled binary verified via `SHA256SUMS`), optional `zig`, and optional `mx sdk install` caches.
2. **`opraying/mbt-xtool/changeset`** — Zero-dependency Changesets-style version & `CHANGELOG.md` manager for `mx.toml` + `moon.mod` apps (without requiring Node packages or conflicting with `mbt-workspace` core release trains).
3. **`opraying/mbt-xtool/.github/workflows/release-app.yml`** — Reusable workflow that builds `web` + multi-OS native bundles via `mx pack`, deploys the `web` preview to **GitHub Pages**, and publishes all platform artifacts + `SHA256SUMS` to **GitHub Releases**.

---

## 1. Quick Start: Changesets-Driven App Release (Recommended for `boom/*` & Downstream Apps)

1. Add `.changeset/config.json` and `.changeset/README.md` in your app repository.
2. When making a user-facing change, add a markdown file like `.changeset/add-theme-export.md`:

```markdown
---
bump: minor
---

Add OKLCH token export preview in Web and macOS studio.
```

3. Add `.github/workflows/release.yml` in your app repository:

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

**Defaults (`mx.toml` as SSOT)**:
- `targets: auto` infers targets from `[entry]` in `mx.toml` (`web`, `macos-arm64`, `linux-x86_64`, `windows-<arch>`, `android-arm64` / `android-universal`).
- Empty `macos_format` / `linux_format` / `windows_format` / `android_format` defer directly to `formats = [...]` in `mx.toml`.
- Re-running with a subset of `targets` (e.g. `targets: windows-x86_64`) incrementally merges `SHA256SUMS-<tag>.txt` and preserves previously uploaded platform artifacts and the GitHub Pages preview link.

**Flow**:
- Merging feature PRs with `.changeset/*.md` opens/updates a **`Version Packages` Release PR** (`mx.toml`, `moon.mod`, `CHANGELOG.md`).
- Merging that Release PR into `main` sees `0` pending changesets and no `v<version>` tag yet → automatically builds `web` + native targets, deploys **GitHub Pages**, and publishes the **GitHub Release** with a live preview link.

---

## 2. Tag-Driven Example App Release (Good for `mbt-*/examples/*`)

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
      project_dir: examples/notebook
      targets: web,macos-universal,linux-x86_64,windows-x86_64,android-arm64
      accept_ms_license: true
    secrets: inherit
```

---

## 3. Repository Settings Required

- **GitHub Pages**: `Settings → Pages → Build and deployment → Source: GitHub Actions`.
- **Release PRs**: `Settings → Actions → General → Workflow permissions → Allow GitHub Actions to create and approve pull requests` (required by `peter-evans/create-pull-request`).
- **Registry Dependencies**: CI runs with `MOON_WORK=off`, so dependencies declared in `moon.mod` must be resolvable from the configured MoonBit registry (default `mooncakes.io`, or pass `moon_registry_url` to write `~/.moon/config.json` + run `moon update`).
