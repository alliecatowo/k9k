+++
title = "Getting started"
weight = 10
+++

K9k is a macOS Tahoe 26+ Kubernetes manager built with SwiftUI and a bundled Go `client-go` helper (`k9k-core`). It talks directly to the active kubeconfig context. There is no Electron shell, webview, or embedded TUI, and `kubectl` is not required for normal cluster operations.

<div class="callout warn" role="note" aria-label="Signing and Distribution Status">
<p class="callout-title"><span class="badge warn">Signing &amp; Distribution Status</span> Locally ad-hoc signed only &mdash; not Developer ID signed or notarized</p>
<p>K9k macOS preview builds are <strong>locally ad-hoc signed only</strong> (<code>Signature=adhoc</code> via <code>codesign --sign -</code>, <code>TeamIdentifier=not set</code>) and verified with <code>codesign --verify --deep --strict</code>. They are <strong>not</strong> Developer ID signed and <strong>not</strong> notarized until Apple distribution secrets described in <code>Scripts/notarize.sh</code> are configured.</p>
<p>Release automation (<code>.github/workflows/release.yml</code>) publishes Apple Silicon archives with <code>checksums.txt</code> on <a href="https://github.com/alliecatowo/k9k/releases">GitHub Releases</a> and renders the <code>alliecatowo/tap/k9k</code> Homebrew cask, but <strong>neither clears macOS quarantine</strong>. Do <strong>not</strong> bypass macOS Gatekeeper or quarantine protections. For new users, the recommended path is to build, locally ad-hoc sign, and verify K9k directly from source on the Mac where you test it.</p>
</div>

## Requirements

- **macOS Tahoe 26+** on Apple Silicon (`arm64`)
- **Xcode 26+** with the matching **Metal Toolchain** component installed (required to compile SwiftTerm's `Shaders.metal`):
  ```sh
  xcodebuild -downloadComponent MetalToolchain
  ```
- **[mise](https://mise.jdx.dev/)** — installs pinned Go (`1.27.1`), `kubectl`, `kind`, and `helm` from `mise.toml`
- **Optional (for disposable Kind cluster testing)**: a local container runtime over a `unix://` Docker socket and macOS system `ruby`

## Option 1: Build & Verify a Local Release Preview Archive

Clone the repository and install the pinned toolchain:

```sh
git clone https://github.com/alliecatowo/k9k
cd k9k
mise trust
mise install
mise run bootstrap
```

Build a locally ad-hoc signed Release preview bundle and zip archive into a fresh unique directory under `.local/` (gitignored; `Scripts/package-preview.sh` refuses to overwrite unrelated directories or symlinked paths):

```sh
preview_out=".local/preview-$(date -u +%Y%m%d-%H%M%S)"
K9K_GO_JOBS=1 K9K_XCODE_JOBS=1 Scripts/package-preview.sh --configuration Release "$preview_out"
```

Verify the archive integrity and run the strictly offline 7-gate qualification suite (checks checksums, bundle layout, Mach-O/library hygiene, ad-hoc signature proof, clean VCS provenance, and headless disposable-isolation harnesses without opening GUI windows or reading `~/.kube`):

```sh
Scripts/package-preview.sh --verify-archive "$preview_out/K9k-preview-macos-arm64.zip"
Scripts/qualify-preview-archive.sh --require-clean-vcs "$preview_out/K9k-preview-macos-arm64.zip"
```

*(If you are testing uncommitted local changes, omit `--require-clean-vcs`.)*

Verify the SHA-256 checksum, unpack cleanly into a fresh temporary directory (never overwriting `/Applications`), and re-verify the ad-hoc code signature on the unpacked bundle:

```sh
install_dir=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-install.XXXXXX")
(cd "$preview_out" && shasum -a 256 -c K9k-preview-macos-arm64.zip.sha256)
ditto -x -k "$preview_out/K9k-preview-macos-arm64.zip" "$install_dir"
codesign --verify --deep --strict "$install_dir/K9k.app"
```

## Option 2: Launch Safely with Disposable-Only & Read-Only Defaults

<div class="callout safe">
<p class="callout-title"><span class="badge safe">Disposable-Only Isolation</span> What <code>--disposable-only</code> and <code>--read-only</code> guarantee</p>
<p>Enforced independently in both Swift (<code>AppRuntimeConfiguration</code>, <code>CoreClient</code>) and Go (<code>k9k-core</code>):</p>
</div>

- **Ephemeral preferences**: routes all `ClusterStore`, `@AppStorage`, and image-scan preferences to a per-launch `UserDefaults` suite (`com.k9k.app.disposable.<uuid>`) removed on quit; personal `UserDefaults.standard` is never read or modified.
- **Zero `~/.kube` access**: blocks fallback to `~/.kube/config` and refuses any kubeconfig path or symlink resolving inside `$HOME/.kube` or the account's real `~/.kube`.
- **Loopback HTTPS endpoints only**: restricts cluster connections strictly to explicit `https://127.0.0.1:<port>` or `https://[::1]:<port>` endpoints; refuses `cluster.proxy-url`, `exec` auth plugins, `auth-provider`, user impersonation, and external certificate/key/token file paths; and strips proxy (`HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`), `KUBERNETES_*`, `KUBECTL_*`, and `K9S_CONFIG_DIR` environment variables before spawning `k9k-core`.
- **Read-only protection (`--read-only`)**: blocks all Kubernetes mutations, `exec`, `attach`, port-forwards, and kubeconfig/K9s config writes inside `k9k-core` before any API call, while keeping kubeconfig status/reload (`kubeconfig.status`, `kubeconfig.reload`), context inspection (`context.inspect`), and in-memory context switching (`context.select`) working.

Launch the unpacked app inside a fresh temporary `HOME` and `XDG_CONFIG_HOME` with empty `KUBECONFIG` to experience the isolated first-run onboarding flow. Launch the bundle executable directly so macOS LaunchServices does not drop prefix environment variables:

```sh
iso=$(mktemp -d "${TMPDIR:-/tmp}/k9k-preview-home.XXXXXX")
mkdir -p "$iso/.config"
env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
  -u KUBERNETES_MASTER -u KUBERNETES_SERVICE_HOST -u KUBERNETES_SERVICE_PORT -u K9S_CONFIG_DIR \
  HOME="$iso" XDG_CONFIG_HOME="$iso/.config" KUBECONFIG="" K9K_DISPOSABLE_ONLY=1 \
  "$install_dir/K9k.app/Contents/MacOS/K9k" --disposable-only --read-only
```

*(If LaunchServices `open` activation is required, pass each variable explicitly via `open -W -n --env HOME="$iso" --env XDG_CONFIG_HOME="$iso/.config" --env KUBECONFIG="" --env K9K_DISPOSABLE_ONLY=1 "$install_dir/K9k.app" --args --disposable-only --read-only`; plain shell prefix variables on `open` are not forwarded to the app.)*

## Option 3: Optional Disposable Kind Cluster & Personas Walkthrough

The disposable Kind tasks write exclusively under `.local/kind-test/` inside your checkout and never touch `~/.kube/config`. `Scripts/kind-up.sh` intentionally refuses to reuse an existing `k9k-test` cluster or overwrite existing isolated kubeconfigs — destroy any previous disposable cluster first if recreating cleanly.

Create the disposable cluster, seed fixtures and least-privilege RBAC personas, and run the automated 8-scenario helper smoke suite against the packaged `k9k-core`:

```sh
mise run cluster:create
mise run cluster:seed
K9K_CORE_PATH="$install_dir/K9k.app/Contents/Resources/k9k-core" Scripts/kind-smoke.sh
```

*(You can also run `mise run cluster:smoke` to run the same 8-scenario smoke suite against a local Debug build of `k9k-core`.)*

Launch K9k in isolated disposable-only, read-only mode pointing directly at the seeded multi-persona kubeconfig:

```sh
env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
  -u KUBERNETES_MASTER -u KUBERNETES_SERVICE_HOST -u KUBERNETES_SERVICE_PORT -u K9S_CONFIG_DIR \
  HOME="$iso" XDG_CONFIG_HOME="$iso/.config" KUBECONFIG="" K9K_DISPOSABLE_ONLY=1 \
  "$install_dir/K9k.app/Contents/MacOS/K9k" \
  --disposable-only --read-only --kubeconfig "${K9K_KIND_PERSONAS_KUBECONFIG:-$PWD/.local/kind-test/kubeconfig-personas.yaml}"
```

### Seeded test personas

| Context | Default Namespace | What it exercises |
| --- | --- | --- |
| `kind-k9k-test` | `k9k-fixtures` | Full disposable cluster admin: API discovery including CRD `Widget/sample-widget`, full browsing/inspection, and confirming Read-only Mode blocks mutations locally. |
| `k9k-ns-scoped` | `k9k-fixtures` | Least-privilege `list`-only ServiceAccount in `k9k-fixtures`: auto-scoping when cluster `list v1/namespaces` is denied, `All Namespaces` 403 recovery, and inline inspector, events, logs, and rollout permission recovery. |
| `k9k-logs-denied` | `k9k-fixtures` | Read-only `get/list/watch` for Pods, Services, ConfigMaps, Events, `apps/v1` workloads/ReplicaSets, and `controllerrevisions` without `pods/log`: full inspector hydration and rollout history alongside inline **Pod Logs Access Denied** recovery. |
| `k9k-rollout-readonly` | `k9k-fixtures` | Read-only `get/list/watch` including `pods/log` and `apps/v1` workloads/ReplicaSets without Deployment write access: live log streaming, Revision History inspection, and inline **Rollback Permission Denied** (`update apps/v1/deployments`). |
| `k9k-broken-ref` | `k9k-fixtures` | Synthetic context referencing nonexistent `missing-cluster` and `missing-user`: credential-free structural diagnostics in **Manage Contexts…** (`⇧⌘C`). |

### Clean up

Remove your temporary isolated `HOME` and unpacked preview directory when finished:

```sh
rm -rf "$iso" "$install_dir"
```

If (and only if) you created the disposable `k9k-test` cluster for this session and no longer need it, remove the cluster and `.local/kind-test/`:

```sh
mise run cluster:destroy
```

## First-Run Onboarding & Permission Recovery

- **`No Cluster` / `Setup Required` & `Disposable-Only Session`**: When started without a kubeconfig, the sidebar displays `No Cluster` / `Setup Required` and a **Disposable Session** badge, while the onboarding view shows the **Disposable-Only Session** banner and hides **Use Default Kubeconfig**.
- **Choose Kubeconfig (`⇧⌘O`) & Policy Blocking**: Press `⇧⌘O` (**Cluster → Choose Kubeconfig…**) to bind strictly to a selected kubeconfig file without copying credentials into Swift. In disposable-only mode, selecting a kubeconfig with a non-loopback endpoint, proxy, or external auth displays **Context Blocked by Disposable-Only Policy** with zero network contact.
- **Manage Contexts (`⇧⌘C`)**: Press `⇧⌘C` to inspect context references (such as `k9k-broken-ref`) with structural diagnostics and zero endpoint or credential exposure, or switch contexts in memory while **Read-only Mode** stays enabled.
- **Least-Privilege Namespace Auto-Scoping (`⌥⌘N`)**: If cluster-wide `list v1/namespaces` is denied, K9k displays a compact inline banner, automatically scopes to your context's default namespace, and lets you switch namespaces by name with `⌥⌘N` (**Enter Namespace…**).
- **Inline Permission Recovery & Check Access (`⇧⌘A`)**: Forbidden (403) errors across resource lists, inspector tabs (`⌘1`–`⌘4`), Pod logs (`⌘L`), and rollouts render inline with plain-English guidance, a prefilled **Check Access…** (`⇧⌘A`) `SelfSubjectAccessReview` button, and raw Kubernetes API errors collapsed inside **Technical Details**.

## Developer Debug Build & Test Suite

For local development, building the Debug app, running the full test/verification suite, or launching in your normal macOS environment:

```sh
mise run build
mise run test
mise run check
mise run run
```

`mise run build` compiles and bundles `k9k-core` into `DerivedData/Build/Products/Debug/K9k.app`.

See [Signing & notarization](@/signing.md) for the release signing workflow, and the repository guides for [local preview verification](https://github.com/alliecatowo/k9k/blob/main/Docs/LOCAL_PREVIEW_DEMO.md), [disposable Kind testing](https://github.com/alliecatowo/k9k/blob/main/Docs/DISPOSABLE_KIND_TEST_PLAN.md), [accessibility & diagnostics](https://github.com/alliecatowo/k9k/blob/main/Docs/ACCESSIBILITY_AND_DIAGNOSTICS.md), and the [release audit](https://github.com/alliecatowo/k9k/blob/main/Docs/RELEASE_AUDIT.md).

<div class="callout">
<p class="callout-title">Note on <code>mise run run</code></p>
<p><code>mise run run</code> opens the Debug app in your <strong>normal macOS environment and default kubeconfig</strong> (it does not enable <code>--disposable-only</code> or <code>--read-only</code>). Use <strong>Option 2</strong> above whenever you want isolated disposable-only evaluation.</p>
</div>
