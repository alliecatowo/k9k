+++
title = "Signing & notarization"
weight = 40
+++

K9k separates **local ad-hoc previews** from **Developer ID signed and notarized distribution releases**.

<div class="callout warn" role="note" aria-label="Current Signing Status">
<p class="callout-title"><span class="badge warn">Ad-Hoc Only</span> Apple Developer ID signing and notarization secrets are not yet configured</p>
<p>Until all six Apple distribution secrets are configured, both local previews (<code>Scripts/package-preview.sh</code>) and release builds (<code>.github/workflows/release.yml</code> &rarr; <code>Scripts/package-release.sh</code>) produce <strong>locally ad-hoc signed bundles only</strong> (<code>codesign --sign -</code>, <code>Signature=adhoc</code>, <code>TeamIdentifier=not set</code>). They are <strong>not</strong> Developer ID signed and <strong>not</strong> notarized.</p>
</div>

Never bypass macOS Gatekeeper or quarantine protections. Build, sign locally, and verify from source directly on your Mac following [Getting started](@/getting-started.md).

## Local preview vs. notarized distribution

| Dimension | Local Ad-Hoc Preview (Active Today) | Developer ID Signed + Notarized (Target Path) |
| --- | --- | --- |
| Entry point | `Scripts/package-preview.sh` | `.github/workflows/release.yml` (`macos-app`) &rarr; `Scripts/package-release.sh` (`NOTARIZE=true`) &rarr; `Scripts/notarize.sh` |
| Signing identity | Ad-hoc (`-`) | `DEVELOPER_ID_APPLICATION` |
| Signing order | Inside-out: `k9k-core` (`--identifier com.k9k.app.k9k-core`), then `K9k.app` | Inside-out with Hardened Runtime, `--timestamp`, `--identifier com.k9k.app.k9k-core` on helper, and `K9k/K9k.entitlements` on app |
| Notarization & stapling | None | Ephemeral keychain via `xcrun notarytool store-credentials --no-validate` (PTY prompt, never CLI argv), `submit --wait`, `stapler staple`, `stapler validate`, `spctl --assess` |
| Verification | `package-preview.sh --verify-archive` (fails closed on missing `.sha256`), `qualify-preview-archive.sh --require-clean-vcs` | `codesign --verify --deep --strict --verbose=2`, `xcrun stapler validate`, `spctl --assess --type execute -vv`, `checksums.txt`, and Go dependency SBOM |

## Bundle invariants

- `PRODUCT_BUNDLE_IDENTIFIER = com.k9k.app` and `MACOSX_DEPLOYMENT_TARGET = 26.0` live in `K9k.xcodeproj/project.pbxproj`; `ARCHS=arm64` is passed via `xcodebuild` CLI flags in `Scripts/package-release.sh`.
- `Scripts/build-core.sh` builds with `-trimpath -buildvcs=true` (adding `-ldflags "-s -w"` for Release) and `-mmacosx-version-min=26.0`.
- `K9k.app/Contents/Resources/` bundles `k9k-core`, `LICENSE`, `NOTICE.md`, `THIRD_PARTY_NOTICES.md`, and `APPLE_SAMPLE_LICENSE.txt`.
- `K9k/K9k.entitlements` is intentionally an empty `<dict/>` (unsandboxed Hardened Runtime).

## Automated release workflow

`.github/workflows/release.yml` runs on version tags (`v*`) or manual `workflow_dispatch` (`publish: false` for dry runs):

1. `version`: validates strict semver.
2. `test`: runs `Scripts/check-go-format.sh`, isolated `go test -p 2 -race ./...`, `go vet ./...`, and uploads `k9k-<version>-go-sbom.json`.
3. `server`: cross-compiles standalone `k9k-core` tarballs (`CGO_ENABLED=0`, `-trimpath -ldflags "-s -w"`) with license/notice files.
4. `macos-app`: checks all 6 Apple secrets (`0/6` builds ad-hoc; `6/6` enables `NOTARIZE=true` while preserving existing user keychains and setting `security default-keychain`; `1..5/6` fails the job), runs the core Swift regression suites, invokes `Scripts/package-release.sh` (stripping `K9k`, checking `/Users/` leaks and `LC_BUILD_VERSION minos` on both binaries, signing **first**, running the isolated helper smoke test **after**, then archiving via `Scripts/archive-app.sh`).
5. `publish`: writes `checksums.txt` across `*.zip *.tar.gz *.json` and publishes/updates the GitHub Release (refreshing notes and prerelease flag on re-upload).
6. `update-homebrew`: skips prerelease tags, verifies `HOMEBREW_TAP_DEPLOY_KEY` is non-empty, pins GitHub's `ssh-ed25519` host key, refuses semver downgrades, and renders `packaging/homebrew/k9k.rb.tmpl` (stripping the `# @UNSIGNED_CAVEATS_START@`..`# @UNSIGNED_CAVEATS_END@` block when `NOTARIZED=true`).

See the full runbook and verification commands in [`Docs/SIGNING_AND_NOTARIZATION.md`](https://github.com/alliecatowo/k9k/blob/main/Docs/SIGNING_AND_NOTARIZATION.md) and [Safety model](@/safety.md).
