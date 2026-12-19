# K9k macOS Signing & Notarization Workflow

This document defines the exact signing, notarization, stapling, and verification workflows implemented in this repository, separating **local ad-hoc previews** from **Developer ID signed and notarized distribution releases**.

> [!WARNING]
> **Current signing status (truthful disclosure)**: Apple Developer ID signing and notarization secrets are **not yet configured** for this repository. Until those credentials are configured, both local preview builds (`Scripts/package-preview.sh`) and release workflow builds (`.github/workflows/release.yml` → `Scripts/package-release.sh` without `NOTARIZE=true`) produce **locally ad-hoc signed bundles only (`codesign --sign -`, `Signature=adhoc`, `TeamIdentifier=not set`)** — they are **not** Developer ID signed and **not** notarized.
>
> **Zero Gatekeeper bypass policy**: Never bypass macOS Gatekeeper, quarantine protections, or system security policies. To evaluate K9k safely before Developer ID signing and notarization are enabled, build, sign locally, and verify from source directly on your Mac using [LOCAL_PREVIEW_DEMO.md](LOCAL_PREVIEW_DEMO.md).

## 1. Local Ad-Hoc Preview vs. Developer ID Signed + Notarized Distribution

| Dimension | Local Ad-Hoc Preview (Active Today) | Developer ID Signed + Notarized Distribution (Target Release Path) |
| --- | --- | --- |
| **Entry point** | `Scripts/package-preview.sh` | `.github/workflows/release.yml` (`macos-app` job) → `Scripts/package-release.sh` with `NOTARIZE=true` → `Scripts/notarize.sh` |
| **Audience** | Local single-Mac evaluation only | Public GitHub Release downloads and Homebrew Cask (`packaging/homebrew/k9k.rb.tmpl`) |
| **Signing identity** | Ad-hoc (`-` via `codesign --force --sign -`) | `DEVELOPER_ID_APPLICATION` (e.g. `Developer ID Application: Name (TEAMID)`) |
| **Signing flags** | Helper: `--force --sign - --identifier com.k9k.app.k9k-core`<br>App: `--force --sign -` | Inside-out with Hardened Runtime & secure timestamp:<br>Helper: `--force --timestamp --options runtime --sign "$DEVELOPER_ID_APPLICATION"`<br>App: `--force --timestamp --options runtime --sign "$DEVELOPER_ID_APPLICATION" --entitlements K9k/K9k.entitlements` |
| **`codesign -dv --verbose=4`** | `Signature=adhoc`, `TeamIdentifier=not set`, `flags=0x2(adhoc)` | `Authority=Developer ID Application: ...`, 10-character `TeamIdentifier=<TEAMID>`, `flags=0x10000(runtime)`, signed `Timestamp=...` |
| **Notarization & stapling** | None (local-only; `spctl` and `stapler` are expected to fail) | `xcrun notarytool submit ... --wait` + `xcrun stapler staple K9k.app` prior to final `.zip` creation |
| **Primary verification** | `Scripts/package-preview.sh --verify-archive`, `Scripts/qualify-preview-archive.sh --require-clean-vcs`, `codesign --verify --deep --strict` | `codesign --verify --deep --strict --verbose=2`, `xcrun stapler validate`, `spctl --assess --type execute -vv`, plus SHA-256 checksum & Mach-O/provenance checks |

## 2. Bundle Signing Architecture & Entitlements

K9k's Xcode project (`K9k.xcodeproj/project.pbxproj`), helper build (`Scripts/build-core.sh`), and entitlements (`K9k/K9k.entitlements`) establish the following invariants:

- **Bundle identifier & deployment target**: `PRODUCT_BUNDLE_IDENTIFIER = com.k9k.app`, `MACOSX_DEPLOYMENT_TARGET = 26.0`, `ARCHS = arm64`. `Scripts/build-core.sh` compiles `Backend/bin/k9k-core` with `-trimpath -buildvcs=true` and passes `-mmacosx-version-min=26.0` on Darwin so `LC_BUILD_VERSION minos` matches `Info.plist`'s `LSMinimumSystemVersion` (`26.0`).
- **Inside-out bundle sealing**: `K9k.app/Contents/Resources/k9k-core` is copied into the bundle (`chmod 755`) and signed **first**, before sealing `K9k.app`, so the app bundle's `CodeResources` seals the exact signed helper bytes.
- **Unsandboxed Hardened Runtime (`K9k/K9k.entitlements`)**: `ENABLE_APP_SANDBOX = NO` and `ENABLE_HARDENED_RUNTIME = YES`. K9k is distributed outside the Mac App Store and must read kubeconfigs/credential plugins and spawn `k9k-core`, `/usr/bin/ssh`, `zsh`, and user-configured scanners/plugins. `K9k/K9k.entitlements` is intentionally an empty `<dict/>` — no sandbox exceptions, JIT exceptions, or library-validation disable entitlements are requested.
- **Standalone `k9k-core` release tarballs**: The `server` job in `.github/workflows/release.yml` cross-compiles standalone `k9k-core-<VERSION>-<GOOS>-<GOARCH>.tar.gz` archives on `ubuntu-24.04` (`CGO_ENABLED=0`, `go build -trimpath -ldflags "-s -w"`). Only the macOS app bundle in the `macos-app` job passes through `Scripts/notarize.sh`.

## 3. Local Ad-Hoc Preview Signing & Read-Only Verification

Build a local Release preview into a unique directory under `.local/` (never overwriting unrelated directories or `/Applications`):

```sh
preview_out=".local/preview-$(date -u +%Y%m%d-%H%M%S)"
K9K_GO_JOBS=1 K9K_XCODE_JOBS=1 Scripts/package-preview.sh --configuration Release "$preview_out"
```

`Scripts/package-preview.sh` enforces a clean Git worktree (unless `--allow-dirty` is passed), asserts `vcs.modified!=true` on `k9k-core`, strips debug-map host paths (`strip -S` on `K9k`), verifies matching `minos` (`26.0`), seals `k9k-core` and `K9k.app` ad-hoc (`codesign --sign -`), archives with `ditto -c -k --keepParent --norsrc --noextattr`, writes `<zip>.sha256` and `PREVIEW_MANIFEST.txt`, and verifies the unpacked archive offline.

Verify any local preview archive read-only (without modifying the archive or touching personal `~/.kube` / preferences):

```sh
archive="$preview_out/K9k-preview-macos-arm64.zip"

# 1. Automated checksum, clean unpack, metadata, Mach-O, ad-hoc codesign, and helper isolation checks
Scripts/package-preview.sh --verify-archive "$archive"
Scripts/qualify-preview-archive.sh --require-clean-vcs "$archive"
# (Append --skip-swift-harnesses for fast read-only Gates 1–6 without compiling Swift harnesses.)

# 2. Direct read-only inspection in a clean temporary directory
verify_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-verify.XXXXXX")
trap 'rm -rf "$verify_dir"' EXIT HUP INT TERM
(cd "$(dirname "$archive")" && shasum -a 256 -c "$(basename "$archive").sha256")
ditto -x -k "$archive" "$verify_dir"
plutil -lint "$verify_dir/K9k.app/Contents/Info.plist"
codesign --verify --strict --verbose=2 "$verify_dir/K9k.app/Contents/Resources/k9k-core"
codesign --verify --deep --strict --verbose=2 "$verify_dir/K9k.app"
codesign -dv --verbose=4 "$verify_dir/K9k.app"
codesign -dv --verbose=4 "$verify_dir/K9k.app/Contents/Resources/k9k-core"
otool -L "$verify_dir/K9k.app/Contents/MacOS/K9k"
otool -L "$verify_dir/K9k.app/Contents/Resources/k9k-core"
go version -m "$verify_dir/K9k.app/Contents/Resources/k9k-core"
```

Expected local ad-hoc findings:
- `codesign --verify --deep --strict --verbose=2` reports `valid on disk` and `satisfies its Designated Requirement`.
- `codesign -dv --verbose=4` reports `Signature=adhoc` and `TeamIdentifier=not set` (with `Identifier=com.k9k.app` on the app and `Identifier=com.k9k.app.k9k-core` on the helper).
- `otool -L` lists only `/System/Library/...` and `/usr/lib/...` libraries (zero Homebrew, `/usr/local`, or workspace paths).
- `go version -m` reports `mod github.com/k9k-app/k9k/backend`, `-trimpath=true`, `GOOS=darwin`, `GOARCH=arm64`, `vcs.revision=<commit>`, and `vcs.modified=false`.
- `spctl --assess` and `xcrun stapler validate` are **not** expected to pass on ad-hoc previews because no Developer ID certificate or Apple notarization ticket is present.

## 4. Developer ID Signing, Notarization & Stapling Workflow

### Required Secrets & Environment Variables

Every variable below maps directly to `.github/workflows/release.yml`, `Scripts/package-release.sh`, and `Scripts/notarize.sh`:

| Name | Where Configured | Used By | Purpose |
| --- | --- | --- | --- |
| `DEVELOPER_ID_CERT_P12` | GitHub Actions secret | `.github/workflows/release.yml` (`macos-app`) | Base64-encoded `.p12` archive containing the `Developer ID Application` certificate and private key; decoded into an ephemeral keychain (`$RUNNER_TEMP/release.keychain-db`) and immediately deleted from disk. |
| `DEVELOPER_ID_CERT_PASSWORD` | GitHub Actions secret | `.github/workflows/release.yml` (`macos-app`) | Passphrase for `security import "$RUNNER_TEMP/cert.p12" -k "$keychain" -P "$DEVELOPER_ID_CERT_PASSWORD" -T /usr/bin/codesign`. |
| `DEVELOPER_ID_APPLICATION` | GitHub Actions secret / env | `.github/workflows/release.yml`, `Scripts/notarize.sh` | Exact signing identity string in the keychain, e.g. `"Developer ID Application: Name (TEAMID)"`. |
| `APPLE_ID` | GitHub Actions secret / env | `.github/workflows/release.yml`, `Scripts/notarize.sh` | Apple Account email passed to `xcrun notarytool submit --apple-id`. |
| `APPLE_TEAM_ID` | GitHub Actions secret / env | `.github/workflows/release.yml`, `Scripts/notarize.sh` | 10-character Apple Developer Team ID passed to `xcrun notarytool submit --team-id`. |
| `APPLE_APP_PASSWORD` | GitHub Actions secret / env | `.github/workflows/release.yml`, `Scripts/notarize.sh` | App-specific password passed to `xcrun notarytool submit --password`. |
| `NOTARIZE` | Workflow runtime env (`true`) | `.github/workflows/release.yml` → `Scripts/package-release.sh` | When set to `true`, causes `Scripts/package-release.sh` to invoke `Scripts/notarize.sh "$app"` after the isolated helper smoke check and before creating the final release `.zip`. |
| `HOMEBREW_TAP_DEPLOY_KEY` | GitHub Actions secret | `.github/workflows/release.yml` (`update-homebrew`) | SSH deploy key used to clone `alliecatowo/homebrew-tap`, render `packaging/homebrew/k9k.rb.tmpl` (`@VERSION@`, `@SHA256@`) into `Casks/k9k.rb`, and push to `main`. |

> [!IMPORTANT]
> Configure **all six** Apple signing/notarization secrets together before triggering a signed release. In `.github/workflows/release.yml`, the certificate-import step skips notarization when any of `DEVELOPER_ID_CERT_P12`, `DEVELOPER_ID_APPLICATION`, or `APPLE_ID` is empty, while `security import` and `Scripts/notarize.sh` require `DEVELOPER_ID_CERT_PASSWORD`, `APPLE_TEAM_ID`, and `APPLE_APP_PASSWORD` whenever `NOTARIZE=true` is set.

### Automated GitHub Actions Release Flow (`.github/workflows/release.yml`)

1. **Dry-run first via manual dispatch**: Run **Actions → Release → Run workflow** with `version: X.Y.Z` (without a leading `v`) and `publish: false`. This exercises `version`, `test`, `server`, and `macos-app` (including certificate import, `Scripts/package-release.sh`, and `Scripts/notarize.sh` once secrets are present) without tagging, publishing a GitHub Release, or updating `alliecatowo/homebrew-tap`.
2. **Ephemeral keychain setup (`macos-app` on `macos-26`)**:
   - Creates `$RUNNER_TEMP/release.keychain-db` with a fresh `uuidgen` password and `21600`s unlock timeout.
   - Base64-decodes `DEVELOPER_ID_CERT_P12`, imports it with `-T /usr/bin/codesign`, grants partition access via `security set-key-partition-list -S apple-tool:,apple:`, prepends the keychain to the user search list, removes `$RUNNER_TEMP/cert.p12`, and exports `NOTARIZE=true` to `$GITHUB_ENV`.
3. **Build, sign, notarize, staple, and zip (`Scripts/package-release.sh` + `Scripts/notarize.sh`)**:
   - Compiles `GOOS=darwin GOARCH=arm64` `k9k-core` via `Scripts/build-core.sh` and builds `Release` `K9k.app` with `CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=NO MARKETING_VERSION="$version"`.
   - Embeds `Contents/Resources/k9k-core`, seals ad-hoc, and runs the isolated `k9k-core serve` smoke test (`health.ping` and `kubeconfig.status` under a temp `HOME` and missing `KUBECONFIG`).
   - When `NOTARIZE=true`, invokes `Scripts/notarize.sh "$app"`, which:
     1. Re-signs `Contents/Resources/k9k-core` with `codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID_APPLICATION"`.
     2. Re-signs `K9k.app` with `codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID_APPLICATION" --entitlements K9k/K9k.entitlements`.
     3. Verifies `codesign --verify --deep --strict "$app"`.
     4. Zips `K9k.app` into a private temp archive (`ditto -c -k --keepParent`), submits via `xcrun notarytool submit ... --wait`, staples the notarization ticket with `xcrun stapler staple "$app"`, and runs `spctl --assess --type execute --verbose "$app"`.
   - Archives the final stapled `K9k.app` to `dist/K9k-<version>-macos-arm64.zip` (`ditto -c -k --keepParent`).
4. **Publish & Homebrew Cask (`publish` + `update-homebrew`, only when `publish == true` or pushing tag `v*`)**:
   - Computes `sha256sum *.zip *.tar.gz > checksums.txt` and publishes the GitHub Release `v<version>`.
   - Renders `packaging/homebrew/k9k.rb.tmpl` with `@VERSION@` and the exact SHA-256 of `K9k-<version>-macos-arm64.zip` into `alliecatowo/homebrew-tap` (`Casks/k9k.rb`).

### Local Maintainer Signing Invocation (When Developer ID Certificate Is Installed Locally)

When a maintainer holds the `Developer ID Application` identity in their local keychain and wants to test a notarized package locally without publishing:

```sh
NOTARIZE=true \
DEVELOPER_ID_APPLICATION="Developer ID Application: <Name> (<TEAMID>)" \
APPLE_ID="<apple-id-email>" \
APPLE_TEAM_ID="<TEAMID>" \
APPLE_APP_PASSWORD="<app-specific-password>" \
Scripts/package-release.sh 0.1.0 .local/release-test
```

To run notarization directly against an already-assembled `K9k.app` bundle before zipping:

```sh
DEVELOPER_ID_APPLICATION="Developer ID Application: <Name> (<TEAMID>)" \
APPLE_ID="<apple-id-email>" \
APPLE_TEAM_ID="<TEAMID>" \
APPLE_APP_PASSWORD="<app-specific-password>" \
Scripts/notarize.sh /path/to/K9k.app
```

## 5. Verification Commands for Signed & Notarized Distribution Archives

Run these read-only checks on the unpacked distribution archive (`K9k-<version>-macos-arm64.zip`) downloaded from workflow artifacts or a GitHub Release before approving public distribution:

```sh
version="0.1.0"
release_zip="K9k-${version}-macos-arm64.zip"
verify_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-dist-verify.XXXXXX")
trap 'rm -rf "$verify_dir"' EXIT HUP INT TERM

# 1. Verify archive checksum against checksums.txt
shasum -a 256 -c checksums.txt --ignore-missing
# (Or compare directly: shasum -a 256 "$release_zip")

# 2. Clean unpack
ditto -x -k "$release_zip" "$verify_dir"
app="$verify_dir/K9k.app"

# 3. Verify deep strict signature on helper and bundle
codesign --verify --strict --verbose=2 "$app/Contents/Resources/k9k-core"
codesign --verify --deep --strict --verbose=2 "$app"

# 4. Inspect signing authority, TeamIdentifier, Hardened Runtime flag, and secure timestamp
codesign -dv --verbose=4 "$app"
codesign -dv --verbose=4 "$app/Contents/Resources/k9k-core"
codesign -d --entitlements - "$app"

# 5. Validate stapled notarization ticket and Gatekeeper execution assessment
xcrun stapler validate "$app"
spctl --assess --type execute -vv "$app"

# 6. Verify bundle metadata, Mach-O architecture, dynamic link hygiene, and Go provenance
plutil -lint "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$app/Contents/Info.plist"
file -b "$app/Contents/MacOS/K9k" "$app/Contents/Resources/k9k-core"
otool -L "$app/Contents/MacOS/K9k" "$app/Contents/Resources/k9k-core"
otool -l "$app/Contents/MacOS/K9k" | awk '/cmd LC_BUILD_VERSION/{f=1;next} f && $1=="minos"{print "K9k minos:", $2; exit}'
otool -l "$app/Contents/Resources/k9k-core" | awk '/cmd LC_BUILD_VERSION/{f=1;next} f && $1=="minos"{print "k9k-core minos:", $2; exit}'
go version -m "$app/Contents/Resources/k9k-core"
```

Expected signed + notarized verification results:
- `codesign --verify --deep --strict --verbose=2`: `valid on disk` and `satisfies its Designated Requirement`.
- `codesign -dv --verbose=4`: `Authority=Developer ID Application: ...`, `TeamIdentifier=<10-char TEAMID>`, `flags=0x10000(runtime)`, `Timestamp=...`, and **absent** `Signature=adhoc`.
- `xcrun stapler validate "$app"`: `The validate action worked!`.
- `spctl --assess --type execute -vv "$app"`: `accepted` and `source=Notarized Developer ID`.

## 6. Pre-Release Signing & Distribution Checklist

Complete every item before cutting the first signed/notarized public release:

- [ ] **CI & offline safety suites green**: `Scripts/check-tooling.sh`, `Scripts/test-preview-safety.sh`, `Scripts/kind-tooling-test.sh`, Go race/vet checks, and Swift harnesses pass on the target release commit (`vcs.modified=false`).
- [ ] **All distribution secrets configured**: `DEVELOPER_ID_CERT_P12`, `DEVELOPER_ID_CERT_PASSWORD`, `DEVELOPER_ID_APPLICATION`, `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD`, and `HOMEBREW_TAP_DEPLOY_KEY` are populated in GitHub repository secrets.
- [ ] **Dry-run workflow verified**: Manual `workflow_dispatch` on `.github/workflows/release.yml` with `publish: false` succeeds with `NOTARIZE=true` and produces a downloadable `macos-app` artifact.
- [ ] **Post-unpack distribution checks pass**: All commands in Section 5 pass on the downloaded `K9k-<version>-macos-arm64.zip` (especially `codesign --verify --deep --strict --verbose=2`, `xcrun stapler validate`, and `spctl --assess --type execute -vv`).
- [ ] **Binary hygiene verified**: Both `K9k` and `k9k-core` are `arm64` Mach-O executables with `minos 26.0` matching `LSMinimumSystemVersion`, system-only `otool -L` dependencies, `-trimpath=true`, and zero leaked host `/Users/` paths (note: check `Scripts/package-release.sh` archival flags and debug-symbol stripping parity with `Scripts/package-preview.sh` before GA).
- [ ] **Update static unsigned disclosures**: Before publishing the first signed/notarized release, update the static ad-hoc/unsigned text in:
  - `.github/workflows/release.yml` (`macos-app` job display name and `publish` step release `notes`)
  - `packaging/homebrew/k9k.rb.tmpl` (`caveats` block; keep `postflight_steps` absent)
  - `Docs/SIGNING_AND_NOTARIZATION.md`, `Docs/LOCAL_PREVIEW_DEMO.md`, `Docs/RELEASE_AUDIT.md`, and `README.md`
- [ ] **Checksums & Homebrew cask integrity**: Verify `checksums.txt` matches every release asset and `Casks/k9k.rb` in `alliecatowo/homebrew-tap` matches the exact version and `K9k-<version>-macos-arm64.zip` SHA-256.
- [ ] **Zero Gatekeeper bypass language**: Confirm no release note, doc, or Homebrew cask suggests disabling Gatekeeper or bypassing quarantine protections.

## Related Documentation

- [LOCAL_PREVIEW_DEMO.md](LOCAL_PREVIEW_DEMO.md) — Local ad-hoc preview build, offline archive qualification, isolated launch, and 1-take reproducible demo procedure
- [RELEASE_AUDIT.md](RELEASE_AUDIT.md) — Release audit findings, ticket status (`K9K-REL-016`), and release gate criteria
- [DISPOSABLE_KIND_TEST_PLAN.md](DISPOSABLE_KIND_TEST_PLAN.md) — Isolated disposable Kind cluster lifecycle and 5-persona RBAC test matrix
