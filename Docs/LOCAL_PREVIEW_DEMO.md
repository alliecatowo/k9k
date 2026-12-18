# K9k Local Preview & Reproducible Demo Procedure

This guide builds a **locally ad-hoc signed preview** of `K9k.app` into a fresh unique directory, verifies its archive and clean unpack, and walks through an explicitly isolated disposable-only demo without touching personal preferences, `~/.kube/config`, or any external cluster.

> [!WARNING]
> **Signing disclosure**: Developer ID and Apple Distribution signing identities are absent in this environment. `Scripts/package-preview.sh` produces a **locally ad-hoc signed preview (`Signature=adhoc` via `codesign --sign -`) ONLY**. It is **not** Developer ID signed and **not** notarized. Build and verify the preview directly on the Mac where you test it; do not bypass macOS Gatekeeper or quarantine protections.

## 1. Build & Verify a Fresh Local Release Preview

Ensure the Metal Toolchain component matches your active Xcode version (required by SwiftTerm's `Shaders.metal`), check host load (`uptime`), and build into a fresh unique artifact directory under `.local/` (gitignored):

```sh
preview_out=".local/preview-$(date -u +%Y%m%d-%H%M%S)"
K9K_GO_JOBS=1 K9K_XCODE_JOBS=1 Scripts/package-preview.sh --configuration Release "$preview_out"
```

`Scripts/package-preview.sh` refuses to overwrite unrelated existing folders or symlinked paths and produces:

- `"$preview_out/K9k.app"` — ad-hoc signed app bundle with embedded `Contents/Resources/k9k-core`
- `"$preview_out/K9k-preview-macos-arm64.zip"` — archive (`ditto -c -k --keepParent --norsrc --noextattr`; uses `uname -m`, i.e. `arm64` on Apple Silicon)
- `"$preview_out/K9k-preview-macos-arm64.zip.sha256"` — SHA-256 checksum
- `"$preview_out/PREVIEW_MANIFEST.txt"` — Git/Go provenance, toolchain versions, bundle metadata, per-file SHA-256 digests, Mach-O and `otool -L` hygiene checks, `codesign --verify --deep --strict` proof (with `CDHash`), and post-unpack offline disposable-isolation check results

## 2. Clean Local Unpack & Integrity Recheck

Verify the archive checksum, run automated offline archive qualification (with `--require-clean-vcs` to enforce clean VCS metadata, `minos`, and host-path checks), unpack into a fresh temporary installation folder (never overwriting `/Applications` or existing user folders), and re-verify the unpacked bundle:

```sh
Scripts/package-preview.sh --verify-archive "$preview_out/K9k-preview-macos-arm64.zip"
Scripts/qualify-preview-archive.sh --require-clean-vcs "$preview_out/K9k-preview-macos-arm64.zip"

install_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-install.XXXXXX")
(cd "$preview_out" && shasum -a 256 -c K9k-preview-macos-arm64.zip.sha256)
ditto -x -k "$preview_out/K9k-preview-macos-arm64.zip" "$install_dir"
codesign --verify --deep --strict "$install_dir/K9k.app"
```

## 3. Optional Disposable Kind Setup (Coordinator Only)

If no disposable cluster is currently running, create and seed a fresh isolated cluster (note: `Scripts/kind-up.sh` intentionally refuses to reuse an existing cluster or stale kubeconfig). On a shared Mac, set a unique `K9K_KIND_CLUSTER`, a dedicated `K9K_KIND_DIR`, and a matching `K9K_KIND_CONFIG` stored **outside** `$K9K_KIND_DIR` (so teardown's strict directory allowlist passes), and clear any proxy/`KUBERNETES_*`/`KUBECTL_*` variables:

```sh
Scripts/kind-up.sh
Scripts/kind-seed.sh
K9K_CORE_PATH="$install_dir/K9k.app/Contents/Resources/k9k-core" Scripts/kind-smoke.sh
```

Expected: `Disposable Kind smoke suite passed (8/8 scenarios).`

## 4. Launch in Explicit Disposable-Only Isolation

Always launch with a fresh temporary `HOME` and `XDG_CONFIG_HOME`, empty `KUBECONFIG`, `K9K_DISPOSABLE_ONLY=1`, and `--disposable-only --read-only`. Launch the bundle executable directly so macOS LaunchServices does not drop prefix environment variables:

```sh
iso=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-home.XXXXXX")
mkdir -p "$iso/.config"

# First-run onboarding demo (empty explicit kubeconfig):
env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
  -u KUBERNETES_MASTER -u KUBERNETES_SERVICE_HOST -u KUBERNETES_SERVICE_PORT -u K9S_CONFIG_DIR \
  HOME="$iso" XDG_CONFIG_HOME="$iso/.config" KUBECONFIG="" K9K_DISPOSABLE_ONLY=1 \
  "$install_dir/K9k.app/Contents/MacOS/K9k" --disposable-only --read-only
```

*(If LaunchServices `open` activation is required, pass each variable explicitly via `open -W -n --env HOME="$iso" --env XDG_CONFIG_HOME="$iso/.config" --env KUBECONFIG="" --env K9K_DISPOSABLE_ONLY=1 "$install_dir/K9k.app" --args --disposable-only --read-only`; plain shell prefix variables on `open` are not forwarded to the app.)*

What `--disposable-only` (`K9K_DISPOSABLE_ONLY=1`) guarantees independently in both Swift and `k9k-core`:

- **Zero personal preferences access**: all `ClusterStore`, `@AppStorage`, and image-scan preferences route to an ephemeral per-launch `UserDefaults` suite (`com.k9k.app.disposable.<uuid>`) removed on app quit; `UserDefaults.standard` is never read or written.
- **Zero `~/.kube` access**: blocks fallback to `~/.kube/config` and refuses any kubeconfig path (or symlink) resolving inside either `$HOME/.kube` or the account's real `~/.kube`.
- **Zero external-cluster connectivity**: refuses any kubeconfig context targeting a non-loopback endpoint (only explicit `https://127.0.0.1:<port>` or `https://[::1]:<port>` is allowed), refuses `cluster.proxy-url`, `exec` auth, `auth-provider`, impersonation, and external cert/token paths, and strips proxy/client-override environment variables before spawning `k9k-core`.
- Displays a **Disposable Session** badge in the sidebar and a **Disposable-Only Session** banner in the onboarding view.

*(To launch directly against the disposable Kind personas file, append `--kubeconfig "${K9K_KIND_PERSONAS_KUBECONFIG:-$(pwd)/.local/kind-test/kubeconfig-personas.yaml}"`.)*

## 5. Short 5-Minute Reproducible Demo Walkthrough

1. **First-run onboarding (`No Cluster` / `Setup Required`)**:
   - Confirm the sidebar displays `No Cluster`, `Setup Required`, and the **Disposable Session** badge, while the onboarding view shows **Connect a Kubernetes Cluster**, the **Disposable-Only Session** banner, **Reload Kubeconfig**, and **Choose Kubeconfig…** (with **Use Default Kubeconfig** hidden).
2. **Invalid config, disposable policy blocking & recovery**:
   - Create two synthetic test configs inside `$iso/`: a malformed YAML (`printf 'clusters: [broken\n' > "$iso/invalid.yaml"`) and an invented external-cluster YAML (`"$iso/external.yaml"` pointing to `https://api.prod.example.com:6443`).
   - Press `⇧⌘O` (**Cluster → Choose Kubeconfig…**) and select `"$iso/invalid.yaml"` -> verify **Kubeconfig Could Not Be Loaded** appears with **Reload Kubeconfig** and **Choose Kubeconfig…**, and expand **Technical Details** under **Diagnostics** to inspect the parse diagnostics.
   - Press `⇧⌘O` and select `"$iso/external.yaml"` -> verify **Context Blocked by Disposable-Only Policy** appears (refusing external endpoints with zero network contact) with **Reload Kubeconfig**, **Choose Kubeconfig…**, and **Manage Contexts…**, then press `⇧⌘O` (**Choose Kubeconfig…**) to load `"${K9K_KIND_PERSONAS_KUBECONFIG:-.local/kind-test/kubeconfig-personas.yaml}"` and recover cleanly.
3. **Context inspection & broken-reference recovery (`⇧⌘C`)**:
   - Press `⇧⌘C` (**Cluster → Manage Contexts…**), click `k9k-broken-ref` -> verify missing `cluster` and `user` reference diagnostics appear with zero endpoint/credential disclosure.
   - Select `k9k-ns-scoped` and click **Use Context** (works cleanly while **Read-only Mode** stays active).
4. **Least-privilege namespace, inspector, events, logs & rollout denial (`k9k-ns-scoped`)**:
   - Confirm both compact inline banners appear (**Cluster Namespace Listing Denied** auto-scoping to `k9k-fixtures`, and **Live Watch Permission Denied**) while `web-*` Pods list cleanly.
   - Switch Namespace picker to **All Namespaces** -> `Permission Denied for Pod` offers **Use Namespace “k9k-fixtures”**, **Enter Namespace…**, **Check Access…**, **Switch Context…**, and **Retry** -> click **Use Namespace “k9k-fixtures”** to recover in one click (and press `⌥⌘N` to test **Cluster → Enter Namespace…**).
   - Click a `web-*` Pod -> press `⌘1` (Overview: **Full Object Read Denied**), `⌘2` (Events: **Events Access Denied**, paused polling), `⌘3` (Raw JSON), `⌘4` (Metadata) — confirm permission recovery is concise with raw errors tucked inside expandable **Technical Details**.
   - Press `⌘L` (**Navigate → View Pod Logs**) -> inline **Pod Logs Access Denied** -> click **Check Access…** to see `SelfSubjectAccessReview` auto-run for `get v1/pods` subresource `log` (`Not allowed`) -> press `Esc` to close sheets.
   - Open `Deployment/web` (`⌘K` → `Deployment`) -> click **Load Revision History** -> verify `History: Permission Denied`, with `get apps/v1/deployments` in collapsed **Technical Details** and prefilled in **Check Access…**.
5. **Inspector success, actual pod logs & rollout history (`⌘K` keyboard workflow)**:
   - Press `⌘K` (Command Palette), type `rollout`, select **Context: k9k-rollout-readonly** and press `↩`.
   - Confirm sidebar Storage rows (`Volume Claims` vs `Volumes`), Networking rows, and toolbar context/scope labels are clear and never truncate identically.
   - Select a `web-*` Pod -> press `⌘1` / `⌘2` / `⌘3` to verify full hydrated Pod details, events, and sorted Raw JSON.
   - Press `⌘L` to stream live nginx logs -> toggle **Previous** -> click **View Current Container Logs** -> filter lines via **Filter log lines** (click the field directly if macOS menu `⌘F` targets the background browser), then press `Esc` to clear filter text, unfocus, and close the sheet.
   - Press `⌘K`, type `deploy`, select **Deployment**, click `web` -> click **Load Revision History** -> open inactive **Revision 1** -> observe Read-only Mode notice -> press `⌥⌘L` (**Cluster → Read-only Mode**) to toggle Read-only off temporarily, click **Roll Back…**, and confirm the rollback confirmation dialog -> observe inline **Rollback Permission Denied** (`update apps/v1/deployments`) -> press `⌥⌘L` to re-enable Read-only Mode and `Esc` to close.
6. **Back/forward navigation & Help check**:
   - Switch between resource types within the active context (e.g., `Deployment` → `Service` → `Pod`), press `⌘[` (**Navigate → Go Back**) and `⌘]` (**Navigate → Go Forward**) to verify history navigation, then press `⌘?` (**Help → K9k Keyboard & Navigation Help**, sheet header **Navigation & Commands**) to inspect shortcuts and recent navigation history, and `Esc` to close.

## 6. Clean Up Local Temp Directories

Remove the temporary isolated `HOME` and unpacked preview install directory when finished:

```sh
rm -rf "$iso" "$install_dir"
```

If you created a disposable Kind cluster specifically for this trial and no longer need it, retire it explicitly when ready with `Scripts/kind-down.sh` (using the same `K9K_KIND_CLUSTER`, `K9K_KIND_DIR`, `PATH`, and `DOCKER_HOST`, then remove any external `K9K_KIND_CONFIG` temp directory). Confirm `$HOME/.kube/config` and personal `defaults read com.k9k.app` remain untouched.
