+++
title = "Safety model"
weight = 30
+++

K9k is designed so destructive changes, credentials, and preview isolation are explicit, verifiable, and enforced in the bundled Go helper as well as the SwiftUI interface.

- Explicit confirmation for destructive and mutating operations.
- Native Read-only Mode enforced in both the SwiftUI workspace and `k9k-core`.
- Direct Kubernetes API client (`client-go`); no recurring `kubectl get` subprocesses.
- Port-forwards bind to loopback addresses only (`127.0.0.1` or `::1`).
- Manifest edits can compare imported YAML with a UID-pinned live object through a server-side-apply dry run (unified or structured diff), then dry-run before apply; they preserve UID identity and never force field ownership.
- Kubeconfig credentials and cluster endpoints remain opaque to the Swift UI: `k9k-core` owns Kubernetes authentication.

## Signing & preview status

<div class="callout warn" role="note" aria-label="Signing and Preview Status">
<p class="callout-title"><span class="badge warn">Ad-Hoc Local Preview</span> Locally ad-hoc signed only &mdash; not Developer ID signed or notarized</p>
<p>Preview and release builds of <code>K9k.app</code> are currently <strong>locally ad-hoc signed only</strong> (<code>Signature=adhoc</code> via <code>codesign --sign -</code>, <code>TeamIdentifier=not set</code>), verified with <code>codesign --verify --deep --strict</code>. They are <strong>not</strong> Developer ID signed and <strong>not</strong> notarized until Apple distribution secrets described in <code>Scripts/notarize.sh</code> are configured.</p>
<p>Neither GitHub Releases nor the <code>alliecatowo/tap/k9k</code> Homebrew cask clears macOS quarantine. Never bypass macOS Gatekeeper or quarantine protections.</p>
</div>

Build, locally ad-hoc sign, and verify K9k from source on your own Mac following [Getting started](@/getting-started.md), or review the full release pipeline in [Signing & notarization](@/signing.md).

## Disposable-only isolation (`--disposable-only` / `K9K_DISPOSABLE_ONLY=1`)

<div class="callout safe">
<p class="callout-title"><span class="badge safe">Zero Personal State</span> Independent Swift and Go boundary enforcement</p>
<p>Launching K9k with <code>--disposable-only</code> (or <code>K9K_DISPOSABLE_ONLY=1</code>) isolates local previews and test sessions from your personal macOS preferences, <code>~/.kube/config</code>, and non-local clusters.</p>
</div>

Both the Swift app (`AppRuntimeConfiguration`, `CoreClient`) and the bundled `k9k-core` helper independently enforce:

- **Ephemeral preferences**: all `ClusterStore`, `@AppStorage`, and image-scan preferences route to a per-launch `UserDefaults` suite (`com.k9k.app.disposable.<uuid>`) removed on quit; `UserDefaults.standard` is never read or written.
- **No `~/.kube` fallback or symlinks**: disables fallback to `~/.kube/config` and refuses any explicit kubeconfig path (or symlink target) resolving inside `$HOME/.kube` or the user account's real `~/.kube`.
- **Loopback HTTPS clusters only**: refuses any context whose server endpoint is not an explicit `https://127.0.0.1:<port>` or `https://[::1]:<port>` address.
- **No proxies, plugins, or external credential files**: rejects `cluster.proxy-url`, `exec` credential plugins, `auth-provider`, user impersonation, and external CA/certificate/key/token file paths, and strips `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY` (upper/lower case), `KUBERNETES_MASTER`, `KUBERNETES_SERVICE_*`, `KUBECTL_*`, and `K9S_CONFIG_DIR` before launching `k9k-core`.

## Read-only mode

Read-only Mode (`--read-only` or `⌥⌘L` / **Cluster → Read-only Mode**) is tracked as an app-wide policy generation in `CoreClient` and replayed via `policy.readOnly` to every primary, secondary, or relaunched `k9k-core` process before its next ordinary request.

- **Blocked before Kubernetes is contacted**: enabling Read-only Mode executes synchronously in `k9k-core` and cancels active `exec`/`attach`/`portforward` sessions. Kubeconfig and K9s config writes (`context.update`, `context.rename`, `context.copy`, `context.delete`, `config.write`), all Kubernetes mutations (`resource.patch`, `resource.delete`, `resource.scale`, `manifest.apply*`, `manifest.deleteBatch`, `node.drain`, `pod.debug`, `cronjob.trigger`, `deployment.rollback`, `helm.rollback`, `helm.uninstall`, `helm.upgrade`, `helm.upgrade.plan`), and interactive/tunnel operations (`exec.open`, `exec.stdin`, `exec.stdin.close`, `exec.resize`, `attach.open`, `portforward.open`) are rejected with `code: "read_only"`.
- **Intentionally kept available**: read-only inspection, listing, watching, logs, rollout history, `kubeconfig.status`, `kubeconfig.reload`, `context.inspect`, and **in-memory `context.select`** stay enabled so operators can safely inspect clusters, reload kubeconfigs, and recover from broken contexts without disabling Read-only Mode.

## Parity status

K9k is actively developed and deliberately candid about parity. It covers many high-value K9s workflows today, but it is not yet complete K9s parity. Notable remaining areas include remote/OCI Helm sources and non-Secret storage, Kustomize rendering, multi-container merged Pod logs, the remainder of K9s's specialised renderers, independent per-window `ClusterStore` state, and Developer ID notarization.

- **Host SSH** is an explicit `/usr/bin/ssh -tt` handoff to macOS OpenSSH using a supplied host/alias and existing SSH configuration/agent — K9k stores no credentials and never prompts for a password.
- **Image scanning** is available only through an explicitly configured local scanner — K9k never downloads, guesses, or auto-runs one.
- **Node Shell** uses an explicitly configured, existing trusted DaemonSet rather than an automatically created privileged Pod.

See the [parity ledger](@/parity.md) for details.
