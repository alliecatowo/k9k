# K9k Local Preview & Reproducible Demo Procedure

This guide builds an **easy-to-test locally ad-hoc signed preview** of `K9k.app` and provides a short, repeatable, zero-personal-config demo procedure for the coordinator.

> [!WARNING]
> **Signing disclosure**: Developer ID / Apple Distribution signing identities are absent in this environment. `Scripts/package-preview.sh` produces a **locally ad-hoc signed preview (`Signature=adhoc` via `codesign --sign -`) ONLY**. It is **not** Developer ID signed and **not** notarized.

## 1. Build & Verify the Local Preview Bundle

Ensure the Metal Toolchain component matches the active Xcode version (required by SwiftTerm's `Shaders.metal`; if Xcode was recently upgraded, run `xcodebuild -downloadComponent MetalToolchain` first). Check host load (`uptime`), then run with bounded single-job compilation:

```sh
K9K_GO_JOBS=1 K9K_XCODE_JOBS=1 Scripts/package-preview.sh
```

Outputs under `.local/preview/` (gitignored):

- `.local/preview/K9k.app` — ad-hoc signed app bundle with embedded `Contents/Resources/k9k-core`
- `.local/preview/K9k-preview-macos-arm64.zip` — installable archive (`ditto -c -k --keepParent`)
- `.local/preview/K9k-preview-macos-arm64.zip.sha256` — archive SHA-256 checksum
- `.local/preview/PREVIEW_MANIFEST.txt` — verified bundle metadata, Mach-O architecture checks, `codesign --verify --deep --strict` confirmation, and bundled helper offline disposable check result

To install locally from the zip on another test directory (without touching `/Applications`):

```sh
preview_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-install.XXXXXX")
ditto -x -k .local/preview/K9k-preview-macos-arm64.zip "$preview_dir"
codesign --verify --deep --strict "$preview_dir/K9k.app"
```

*(If transferred from another Mac, strip quarantine before launching an ad-hoc preview: `xattr -dr com.apple.quarantine "$preview_dir/K9k.app"`.)*

## 2. Prepare Disposable Kind Fixtures (Coordinator Only)

```sh
Scripts/kind-down.sh   # ensure clean slate (kind-up refuses cluster reuse)
Scripts/kind-up.sh
Scripts/kind-seed.sh
K9K_CORE_PATH=".local/preview/K9k.app/Contents/Resources/k9k-core" Scripts/kind-smoke.sh
```

Expected: `Disposable Kind smoke suite passed (8/8 scenarios).`

## 3. Launch in Explicit Disposable-Only Mode (Zero Personal Settings or `~/.kube` Access)

Always launch with `--disposable-only` (`K9K_DISPOSABLE_ONLY=1`), `--read-only`, and a fresh temporary `HOME` / `XDG_CONFIG_HOME`:

```sh
iso=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-home.XXXXXX")
mkdir -p "$iso/.config"

# First-run onboarding demo (no kubeconfig yet):
HOME="$iso" XDG_CONFIG_HOME="$iso/.config" KUBECONFIG="" K9K_DISPOSABLE_ONLY=1 \
  open -W -n .local/preview/K9k.app --args --disposable-only --read-only
```

What `--disposable-only` guarantees:

- Uses a per-launch ephemeral `UserDefaults` suite (`com.k9k.app.disposable.<uuid>`) — **never reads or modifies personal `com.k9k.app` preferences**.
- Blocks fallback to `$HOME/.kube/config` and refuses any kubeconfig path resolving inside `$HOME/.kube` (enforced independently in both Swift and `k9k-core`).
- Displays a **Disposable Session** badge in the sidebar and onboarding view.

*(Or skip straight to the seeded personas kubeconfig by passing `--kubeconfig "$(pwd)/.local/kind-test/kubeconfig-personas.yaml"`.)*

## 4. Short 5-Minute Reproducible Demo Walkthrough

1. **First-run onboarding (`No Cluster` / `Setup Required`)**:
   - Confirm the **Disposable Session** banner appears and **Use Default Kubeconfig** is hidden.
   - Press `⇧⌘O` (**Cluster → Choose Kubeconfig…**) and select `.local/kind-test/kubeconfig-personas.yaml`.
2. **Context inspection & broken-reference recovery (`⇧⌘C`)**:
   - Press `⇧⌘C` (**Manage Contexts…**), click `k9k-broken-ref` -> verify missing `cluster` and `user` reference diagnostics appear with zero endpoint/credential disclosure.
   - Select `k9k-ns-scoped` and click **Use Context** (works cleanly while **Read-only Mode** stays active).
3. **Least-privilege namespace, inspector, events & logs recovery (`k9k-ns-scoped`)**:
   - Confirm the inline banner notes cluster `list namespaces` was denied and K9k auto-scoped to `k9k-fixtures`, listing `web-*` Pods.
   - Switch Namespace picker to **All Namespaces** -> click **Use Namespace “k9k-fixtures”** to recover in one click (or press `⌥⌘N` to test **Enter Namespace…**).
   - Click a `web-*` Pod -> press `⌘1` (Overview: inline **Full Object Read Denied**), `⌘2` (Events: inline **Events Access Denied** with paused polling), `⌘3` (Raw JSON: inline recovery with **Check Access…**), `⌘4` (Metadata).
   - Press `⌘L` (**View Pod Logs**) -> inline **Pod Logs Access Denied** -> click **Check Access…** to see `SelfSubjectAccessReview` auto-run for `get v1/pods` subresource `log` -> press `Esc` to close sheets.
4. **Inspector success, actual pod logs & rollout history (`⌘K` keyboard workflow)**:
   - Press `⌘K` (Command Palette), type `rollout`, select **Context: k9k-rollout-readonly** and press `↩`.
   - Select a `web-*` Pod -> press `⌘1` / `⌘2` / `⌘3` to confirm full hydrated Pod details, events, and sorted Raw JSON load cleanly.
   - Press `⌘L` to stream live nginx logs -> toggle **Previous** (triggers inline **View Current Container Logs** recovery) -> click **View Current Container Logs** -> press `⌘F` to filter lines, `Esc` to clear/close.
   - Press `⌘K`, type `deploy`, select **Deployment**, click `web` -> click **Load Revision History** -> open inactive Revision 1 -> observe Read-only Mode notice -> press `⌥⌘L` to toggle Read-only off temporarily, click **Roll Back…** -> observe inline **Rollback Permission Denied** (`update apps/v1/deployments`) -> press `⌥⌘L` to re-enable Read-only Mode.
5. **Keyboard & Help check**:
   - Press `⌘?` (**Navigation & Commands**) to inspect all menu shortcuts and recent navigation history, then `Esc` to close.

## 5. Clean Teardown

```sh
Scripts/kind-down.sh
rm -rf "$iso"
```

Confirm `$HOME/.kube/config` and personal `defaults read com.k9k.app` were untouched.
