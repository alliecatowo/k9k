# K9k Local Preview & Reproducible Demo Procedure

This guide builds a **locally ad-hoc signed preview** of `K9k.app` into a fresh unique directory, verifies its archive and clean unpack offline, and walks through a deterministic, isolated 1-take demo lifecycle (**create → seed → isolated launch → live demo → graceful quit → verified owned teardown**) without touching personal preferences, `~/.kube/config`, or any external cluster.

> [!WARNING]
> **Signing disclosure**: Developer ID and Apple Distribution signing identities are absent in this environment. `Scripts/package-preview.sh` produces a **locally ad-hoc signed preview (`Signature=adhoc`, `TeamIdentifier=not set` via `codesign --sign -`) ONLY**. It is **not** Developer ID signed and **not** notarized. Build and verify the preview directly on the Mac where you test it; never bypass macOS Gatekeeper or quarantine protections. See [SIGNING_AND_NOTARIZATION.md](SIGNING_AND_NOTARIZATION.md) for the full comparison between local ad-hoc previews and Developer ID signed + notarized distribution releases.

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
- `"$preview_out/PREVIEW_MANIFEST.txt"` — Git/Go provenance (`vcs.revision`, `vcs.modified=false`), toolchain versions, bundle metadata, per-file SHA-256 digests, Mach-O and `otool -L` hygiene checks, `codesign --verify --deep --strict` proof (with `CDHash`), and post-unpack offline disposable-isolation check results

## 2. Clean Local Unpack & Integrity Recheck

Verify the archive checksum, run automated offline 7-gate archive qualification (with `--require-clean-vcs` to enforce `vcs.modified!=true`, matching `minos`, and zero host `/Users/` debug paths), unpack into a fresh temporary installation folder (never overwriting `/Applications` or existing user folders), and re-verify the unpacked bundle:

```sh
Scripts/package-preview.sh --verify-archive "$preview_out/K9k-preview-macos-arm64.zip"
Scripts/qualify-preview-archive.sh --require-clean-vcs "$preview_out/K9k-preview-macos-arm64.zip"
# (Append --skip-swift-harnesses for read-only Gates 1–6 without compiling Swift harnesses.)

install_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-install.XXXXXX")
(cd "$preview_out" && shasum -a 256 -c K9k-preview-macos-arm64.zip.sha256)
ditto -x -k "$preview_out/K9k-preview-macos-arm64.zip" "$install_dir"
codesign --verify --strict "$install_dir/K9k.app/Contents/Resources/k9k-core"
codesign --verify --deep --strict "$install_dir/K9k.app"
```

## 3. Deterministic Disposable Kind Fixture (Create → Seed → Verify)

If no disposable cluster is currently running, create and seed a fresh isolated cluster (note: `Scripts/kind-up.sh` intentionally refuses to reuse an existing cluster or stale kubeconfig). On a shared Mac, set a unique `K9K_KIND_CLUSTER` (`k9k-*`), a dedicated `K9K_KIND_DIR` (`.local/kind-*`), and a matching `K9K_KIND_CONFIG` stored **outside** `$K9K_KIND_DIR` (so teardown's strict directory allowlist passes), and clear any proxy/`KUBERNETES_*`/`KUBECTL_*` variables:

```sh
Scripts/kind-up.sh
Scripts/kind-seed.sh
K9K_CORE_PATH="$install_dir/K9k.app/Contents/Resources/k9k-core" Scripts/kind-smoke.sh
```

Expected: `Disposable Kind smoke suite passed (8/8 scenarios).`

### Real 5-Persona Kind Fixture Matrix (`kubeconfig-personas.yaml`)

`Scripts/kind-seed.sh` creates namespace `k9k-fixtures`, rolls `Deployment/web` to Revision 2 (leaving inactive Revision 1 rollback-eligible), and mints 2-hour ServiceAccount tokens for the exact 5 personas below (`TestCluster/fixtures-rbac.yaml`):

| Context | Default Namespace | Allowed in `k9k-fixtures` | Intentionally Denied / Diagnostic |
| --- | --- | --- | --- |
| `kind-<cluster>` (default `kind-k9k-test`) | `k9k-fixtures` | Full disposable cluster admin (`Widget` CRD, `Service`, all workloads) | Read-only Mode blocks mutations locally in `k9k-core` |
| `k9k-ns-scoped` | `k9k-fixtures` | `list` `pods`, `services`, `configmaps`, `deployments` | Cluster `list namespaces`, all-namespaces `pods`, `watch`, `get pods`, `events`, `pods/log`, `get deployments` / `replicasets` |
| `k9k-logs-denied` | `k9k-fixtures` | `get/list/watch` `pods`, `events`, `services`, `configmaps`, `deployments`, `replicasets`, `statefulsets`, `daemonsets`, `controllerrevisions` | Cluster `list namespaces`, `get pods/log`, all mutations |
| `k9k-rollout-readonly` | `k9k-fixtures` | `get/list/watch` `pods`, `pods/log`, `events`, `deployments`, `replicasets`, `statefulsets`, `daemonsets`, `controllerrevisions` | Cluster `list namespaces`, `v1/services`, `v1/configmaps`, and `update/patch/delete` on `deployments` |
| `k9k-broken-ref` | `k9k-fixtures` | None (synthetic broken context) | Missing `missing-cluster` and `missing-user` references |

## 4. Isolated Direct-Executable Launch

Always launch with a fresh temporary `HOME` and `XDG_CONFIG_HOME`, empty `KUBECONFIG`, `K9K_DISPOSABLE_ONLY=1`, and `--disposable-only --read-only`. Invoke the bundle executable directly (`K9k.app/Contents/MacOS/K9k`) so macOS LaunchServices does not drop prefix environment variables:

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

- **Zero personal preferences access**: all `ClusterStore`, `@AppStorage`, and image-scan preferences route to an ephemeral per-launch `UserDefaults` suite (`com.k9k.app.disposable.<uuid>`) removed synchronously on graceful app quit (`⌘Q`); `UserDefaults.standard` is never read or written.
- **Zero `~/.kube` access**: blocks fallback to `~/.kube/config` and refuses any kubeconfig path (or symlink) resolving inside either `$HOME/.kube` or the account's real `~/.kube`.
- **Zero external-cluster connectivity**: refuses any kubeconfig context targeting a non-loopback endpoint (only explicit `https://127.0.0.1:<port>` or `https://[::1]:<port>` is allowed), refuses `cluster.proxy-url`, `exec` auth, `auth-provider`, impersonation, and external cert/token paths, and strips proxy/client-override environment variables before spawning `k9k-core`.
- Displays a **Disposable Session** badge in the sidebar and a **Disposable-Only Session** banner in the onboarding view.

*(To launch directly against the disposable Kind personas file, append `--kubeconfig "${K9K_KIND_PERSONAS_KUBECONFIG:-$(pwd)/.local/kind-test/kubeconfig-personas.yaml}"`.)*

## 5. Clean 1-Take Reproducible Demo Storyboard (~5 Minutes)

Prepare two synthetic test configs inside `"$iso"` before launching (never inside `~/Desktop`, `~/Documents`, or `~/.kube`):

```sh
printf 'clusters: [broken\n' > "$iso/invalid.yaml"
cat > "$iso/external.yaml" <<'EOF'
apiVersion: v1
kind: Config
current-context: external-prod
clusters:
  - name: external-prod
    cluster:
      server: https://api.prod.example.com:6443
users:
  - name: prod-user
    user:
      token: synthetic-external-token
contexts:
  - name: external-prod
    context:
      cluster: external-prod
      user: prod-user
EOF
chmod 600 "$iso/invalid.yaml" "$iso/external.yaml"
```

### Take 1: First-Run Onboarding, Policy Blocking & Recovery (~45s)

1. Launch `K9k.app/Contents/MacOS/K9k --disposable-only --read-only` with empty `KUBECONFIG=""` as shown in Section 4.
2. Confirm the sidebar displays **`No Cluster`**, **`Setup Required`**, and the **`Disposable Session`** badge, while the workspace renders **`Connect a Kubernetes Cluster`**, the **`Disposable-Only Session`** banner, **`Reload Kubeconfig`**, and **`Choose Kubeconfig…`** (with **`Use Default Kubeconfig`** hidden).
3. Press **`⇧⌘O`** (**Cluster → Choose Kubeconfig…**) and select `"$iso/invalid.yaml"` → verify **`Kubeconfig Could Not Be Loaded`** appears with **`Reload Kubeconfig`** and **`Choose Kubeconfig…`**, and expand **`Technical Details`** under **`Diagnostics`** to inspect parse diagnostics.
4. Press **`⇧⌘O`** and select `"$iso/external.yaml"` → verify **`Context Blocked by Disposable-Only Policy`** appears (refusing external endpoints with zero network contact) with **`Reload Kubeconfig`**, **`Choose Kubeconfig…`**, and **`Manage Contexts…`**.
5. Press **`⇧⌘O`** and load `"${K9K_KIND_PERSONAS_KUBECONFIG:-.local/kind-test/kubeconfig-personas.yaml}"` → confirm recovery onto `kind-<cluster>` (`k9k-fixtures`).

### Take 2: Context Inspection & Namespace-Scoped RBAC Recovery (~45s)

1. Press **`⇧⌘C`** (**Cluster → Manage Contexts…**) and select **`k9k-broken-ref`** → verify missing `missing-cluster` and `missing-user` diagnostics appear with zero endpoint or token disclosure.
2. Select **`k9k-ns-scoped`** and click **`Use Context`** (works cleanly while **Read-only Mode** stays active).
3. Confirm both compact inline banners appear (**`Cluster Namespace Listing Denied`** auto-scoping to `k9k-fixtures`, and **`Live Watch Permission Denied`**) while `web-*` Pods list cleanly.
4. Switch the Namespace picker to **`All Namespaces`** → **`Permission Denied for Pod`** offers **`Use Namespace “k9k-fixtures”`**, **`Enter Namespace…`**, **`Check Access…`**, **`Switch Context…`**, and **`Retry`** → click **`Use Namespace “k9k-fixtures”`** to recover in one click (and press **`⌥⌘N`** to verify **Cluster → Enter Namespace…**).

### Take 3: Least-Privilege Inspector, Rollout & Log Denials (`k9k-ns-scoped` → `k9k-logs-denied`) (~60s)

1. Still on **`k9k-ns-scoped`**:
   - Click a `web-*` Pod and cycle **`⌘1`–`⌘4`** (Overview: **`Full Object Read Denied`**, Events: **`Events Access Denied`** with paused polling, Raw JSON, Metadata) — confirm raw API errors stay tucked inside expandable **`Technical Details`**.
   - Press **`⌘L`** (**Navigate → View Pod Logs**) → inline **`Pod Logs Access Denied`** → click **`Check Access…`** to verify `SelfSubjectAccessReview` auto-runs for `get v1/pods` subresource `log` (`Not allowed`) → press `Esc` to close sheets.
   - Open `Deployment/web` (**`⌘K`** → `Deployment`) → click **`Load Revision History`** → verify `History: Permission Denied` (`get apps/v1/deployments` in collapsed **`Technical Details`** and prefilled in **`Check Access…`**).
2. Press **`⌘K`** (Command Palette) and switch to **`Context: k9k-logs-denied`**:
   - Confirm full hydrated Pod details (**`⌘1`–`⌘4`**) and `Deployment/web` Revision History (Revision **2** active, Revision **1** inactive rollback candidate) now succeed cleanly.
   - Select a `web-*` Pod and press **`⌘L`** → verify **`Pod Logs Access Denied`** still appears cleanly (and **`Check Access…`** / **`⇧⌘A`** confirms `Not allowed`) → press `Esc` to close.

### Take 4: Live Pod Logs, Dynamic `⌘F` & Rollout Read-Only / RBAC Guard (`k9k-rollout-readonly`) (~75s)

1. Press **`⌘K`**, type `rollout`, select **`Context: k9k-rollout-readonly`**, and press `↩`.
2. Confirm hydrated `web-*` Pod details (**`⌘1`–`⌘3`**) and clear sidebar Storage (`Volume Claims` vs `Volumes`) and toolbar context/scope labels.
3. Press **`⌘L`** (**Navigate → View Pod Logs**) to stream live nginx container logs:
   - Toggle **`Previous`** → observe previous-container recovery state → click **`View Current Container Logs`** to restore the live stream.
   - Verify **Navigate** menu dynamically switches to **`Filter Log Lines`**, press **`⌘F`** to focus **`Filter log lines`**, type a match term (e.g. `GET`), then press **`Esc`** to clear filter text, unfocus, and close the log sheet.
4. Press **`⌘K`**, type `deploy`, select **`Deployment`**, click `web` → click **`Load Revision History`** → open inactive **`Revision 1`**:
   - Verify the Read-only Mode guidance copy:
     > `Use Cluster → Read-only Mode (⌥⌘L) or Settings (⌘,) to disable Read-only Mode before rolling back this Deployment.`
   - Press **`⌥⌘L`** (**Cluster → Read-only Mode**) to disable Read-only Mode temporarily, click **`Roll Back…`**, and confirm the rollback confirmation dialog → observe inline **`Rollback Permission Denied`** (`update apps/v1/deployments`) with **`Check Update Access…`** and collapsed **`Technical Details`**.
   - Press **`⌥⌘L`** to re-enable Read-only Mode and press **`Esc`** to close.

### Take 5: Keyboard-Only Per-Context Back/Forward History & Help (`⌘[` / `⌘]` / `⌘?`) (~45s)

1. Stay on **`k9k-rollout-readonly`** and navigate **`Pod` → `Deployment` → `StatefulSet`** *(explicitly avoiding `v1/services`, which `k9k-rollout-readonly` does not grant; switch to `kind-<cluster>` or `k9k-logs-denied` when demonstrating `Service` or `Widget` CRD browsing)*.
2. Press **`⌘[`** (**Navigate → Go Back**) and **`⌘]`** (**Navigate → Go Forward**) to verify immediate history navigation; optionally revisit **`k9k-ns-scoped`** to confirm navigation history stays isolated per context.
3. In the Resource Browser, press **`⌘F`** (**Navigate → Filter Resources**), filter for `web`, and press **`Esc`** to clear/unfocus.
4. Press **`⌘?`** (**Help → K9k Keyboard & Navigation Help**, sheet header **`Navigation & Commands`**) to inspect shortcuts and recent navigation history, then press **`Esc`** to close.

### Take 6: Graceful Quit (`⌘Q`) (~15s)

1. Press **`⌘Q`** (**K9k → Quit K9k**).
2. Confirm the foreground process exits cleanly (`0`), zero bundled `k9k-core` child processes remain running, and the ephemeral `com.k9k.app.disposable.<uuid>` `UserDefaults` domain has been removed synchronously on quit.

## 6. Verified Owned Teardown & Host Residue Check

Remove the temporary isolated `HOME` and unpacked preview installation directory when finished:

```sh
rm -rf "$iso" "$install_dir"
```

If you created and own the disposable Kind cluster for this session and no longer need it, retire it explicitly using the same `K9K_KIND_CLUSTER`, `K9K_KIND_DIR`, `PATH`, and `DOCKER_HOST` environment used at creation (and remove any external `K9K_KIND_CONFIG` temp directory):

```sh
Scripts/kind-down.sh
```

Confirm verified clean teardown:
- `kind get clusters` no longer lists your owned disposable cluster.
- `$K9K_KIND_DIR` (default `.local/kind-test`) has been removed.
- Personal `$HOME/.kube/config` and `defaults read com.k9k.app` remain untouched.

## Related Documentation

- [SIGNING_AND_NOTARIZATION.md](SIGNING_AND_NOTARIZATION.md) — Local ad-hoc vs. Developer ID signing/notarization workflow, secrets, verification commands, and pre-release checklist
- [DISPOSABLE_KIND_TEST_PLAN.md](DISPOSABLE_KIND_TEST_PLAN.md) — Disposable Kind safety guards, RBAC matrix, and automated 8-scenario helper smoke suite
- [RELEASE_AUDIT.md](RELEASE_AUDIT.md) — Release audit backlog and release gate criteria
