# K9k

[![CI](https://github.com/alliecatowo/k9k/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/alliecatowo/k9k/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/alliecatowo/k9k?include_prereleases&sort=semver)](https://github.com/alliecatowo/k9k/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Docs](https://github.com/alliecatowo/k9k/actions/workflows/docs.yml/badge.svg?branch=main)](https://alliecatowo.github.io/k9k/)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-lightgrey)

**[Docs](https://alliecatowo.github.io/k9k/)** · pre-release, build from source

**K9s operational depth, designed as a native macOS app.**

K9k is a macOS Tahoe 26+ Kubernetes manager built with SwiftUI and a bundled Go `client-go` helper. It speaks directly to the active kubeconfig context—there is no Electron shell, webview, embedded TUI, or required `kubectl` installation for normal cluster operations.

> K9s defines the Kubernetes workflows. Apple’s native macOS design defines the interface.

![K9k inspecting a live Pod in a local Kind fixture cluster](Documentation/Media/k9k-workspace-final.png)

<p align="center"><sub>Live fixture-cluster capture from the app: wide native sidebar, dense Pod browser, RBAC preflight, metrics diagnostics, and operational metadata in one window.</sub></p>

## What it feels like

Open a cluster, choose a namespace, and move through live resources in a dense native table. The sidebar, command palette, inspector, sheets, and toolbar are standard macOS controls; Kubernetes semantics stay in the bundled helper.

```text
Cluster → Namespace → Deployment → Inspector → Rollout / Events / Raw JSON
                                      ↘ Scale · Restart · Roll back · Edit manifest
```

## Production workflows

- Browse built-in resources and CRDs through discovery, with progressive list/watch updates and live `events.watch` streaming (`events.k8s.io/v1` with `core/v1` fallback).
- Filter, interactively sort, select, export, and inspect resources without leaving the app; save named per-context production and staging query scopes.
- Inspect syntax-highlighted raw JSON (with explicit reveal gating for Secrets and sensitive annotations), metadata, owners, annotations, live events, RBAC, rollout state, and available metrics.
- Stream logs; open a real ANSI/VT Pod terminal; attach; add a confirmed ephemeral debug container.
- Transfer regular files or directories directly to and from a Pod through bounded, traversal-safe tar streams over `pods/exec`.
- Create loopback-only Pod or Service port-forwards, manage several at once, and benchmark a K9k-owned forward with a bounded session-only history, native rate chart, and explicit JSON export.
- Scale, restart, roll back Deployments, trigger CronJobs, cordon/drain Nodes, and apply UID-protected manifests.
- Import up to 100 mixed-resource manifests from local YAML files or directories: live discovery resolves each GVR, every document dry-runs before a confirmed, explicitly non-atomic apply, and post-apply removal is strictly restricted to newly created objects.
- Manage kubeconfig context references graphically, including default namespace, duplicate, rename, delete, and switch.
- See K9s aliases, custom views, jumps, hotkeys, and plugins; edit K9s-compatible configuration safely.
- Browse Helm v3 Secret-backed release revisions with metadata-only defaults and explicitly acknowledged sensitive inspection (rendered manifest, `NOTES.txt`, and release values), perform confirmed Helm SDK rollbacks and typed-name history-preserving uninstalls, dry-run and apply local packaged `.tgz` chart upgrades, and inspect `repositories.yaml` offline without credentials or network fetches; use native navigation history and check access with a graphical `kubectl auth can-i` equivalent.

### Example: inspect and safely change a rollout

1. Select **Deployments** in the sidebar and choose a workload.
2. Read readiness, revision, conditions, related events, and RBAC access in the inspector.
3. Use **Resource Actions → Scale…** or **Restart…**. To roll back to an earlier revision, either select an inactive Deployment-owned ReplicaSet and choose **Resource Actions → Roll Back to This Revision…**, or click **Load Revision History** in the Deployment inspector, open an inactive revision, and choose **Roll Back…**.
4. Every mutating action is access-reviewed, read-only-aware, and confirmed.

### Example: work inside a production Pod

1. Select a Pod, then choose **Resource Actions → Open Terminal…**.
2. Pick the container and a shell program (`/bin/sh`, `/bin/bash`, `/bin/ash`, or `sh`).
3. The terminal is a native SwiftTerm VT surface with resize, Unicode, ANSI color, scrollback, and copy/paste. Input goes directly to Kubernetes `pods/exec`; it never runs through a local shell.

### Example: a safe production change without tab-hopping

```text
⌘K  →  Deployments  →  api  →  Overview
                                  ├─ inspect rollout + recent Events
                                  ├─ check “can I patch?” with active identity
                                  └─ Resource Actions → Scale… → confirm
```

K9k keeps the cluster context, namespace scope, selected resource, and navigation history together. The action remains deliberately close to the evidence: its health, raw object, owners, RBAC answer, and live events are all immediately available in the inspector.

### Raw object fidelity

![K9k showing syntax-highlighted raw Pod JSON beside the live resource table](Documentation/Media/k9k-raw-json-final.png)

<p align="center"><sub>Live fixture-cluster capture: inspect the API-faithful object without leaving the resource browser.</sub></p>

## Architecture

```text
SwiftUI macOS app
  ├─ NavigationSplitView · Table · Inspector · Sheets · Swift Charts
  └─ versioned NDJSON IPC
        └─ bundled Go helper
              └─ client-go typed, dynamic, discovery, metrics, SPDY APIs
                    └─ active kubeconfig context
```

The app never reads kubeconfig credentials into Swift. The helper owns Kubernetes authentication, applies direct API calls, and returns structured results and errors.

## Requirements

- macOS Tahoe 26+
- Xcode 26+
- [mise](https://mise.jdx.dev/)

## Install

The recommended way to evaluate K9k today is to **build, locally ad-hoc sign, and verify directly from source** on your own Mac:

```sh
mise install
mise run bootstrap
mise run build
```

For a verified local Release preview archive and isolated disposable launch walkthrough, follow [LOCAL_PREVIEW_DEMO.md](Docs/LOCAL_PREVIEW_DEMO.md).

Prebuilt Apple Silicon release artifacts are also published on [GitHub Releases](https://github.com/alliecatowo/k9k/releases) (with `checksums.txt` and Go dependency SBOMs) and via the Homebrew cask:

```sh
brew install --cask alliecatowo/tap/k9k
```

Releases are currently **locally ad-hoc signed only** — they are **not** Developer ID signed and **not** notarized until the Apple distribution secrets described in `Scripts/notarize.sh` are configured. Do not bypass macOS Gatekeeper or quarantine protections. Release builds are produced by `.github/workflows/release.yml`.

## Build and run

```sh
mise install
mise run bootstrap
mise run build
mise run test
mise run run
```

The Debug app is built at `DerivedData/Build/Products/Debug/K9k.app`. `mise run build` compiles and bundles `k9k-core` into the app. `mise run run` opens `K9k.app` using your normal macOS environment and kubeconfig (unlike the isolated disposable Kind command below).

For an isolated Kind fixture cluster (writes exclusively under `.local/kind-test/` and never modifies `~/.kube/config`):

```sh
mise run cluster:create
mise run cluster:seed
mise run cluster:smoke
iso=$(mktemp -d "${TMPDIR:-/tmp}/k9k-kind-home.XXXXXX")
mkdir -p "$iso/.config"
env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
  -u KUBERNETES_MASTER -u KUBERNETES_SERVICE_HOST -u KUBERNETES_SERVICE_PORT -u K9S_CONFIG_DIR \
  HOME="$iso" XDG_CONFIG_HOME="$iso/.config" KUBECONFIG="" K9K_DISPOSABLE_ONLY=1 \
  DerivedData/Build/Products/Debug/K9k.app/Contents/MacOS/K9k \
  --disposable-only --read-only --kubeconfig "$PWD/.local/kind-test/kubeconfig-personas.yaml"
```

When finished, remove `"$iso"` and, if you created the disposable `k9k-test` cluster for this session, run `mise run cluster:destroy` to delete it and remove `.local/kind-test/`. See [DISPOSABLE_KIND_TEST_PLAN.md](Docs/DISPOSABLE_KIND_TEST_PLAN.md) for the full onboarding and permission-recovery test plan.

## Safety model

- Explicit confirmation for destructive and mutating operations.
- Native read-only mode disables mutation paths.
- Direct API client; no recurring `kubectl get` subprocesses.
- Port forwards bind to loopback only.
- Manifest edits can compare imported YAML with a UID-pinned live object through a server-side-apply dry run (unified or structured diff), then dry-run before apply; they preserve UID identity and never force field ownership.
- Kubeconfig credentials and endpoints remain opaque to the Swift UI.

## Parity status

K9k is actively developed and deliberately candid about parity. It covers many high-value K9s workflows today, but it is not yet complete K9s parity. Notable remaining areas include remote/OCI Helm sources and non-Secret storage, Kustomize rendering, multi-container merged Pod logs, the remainder of K9s's specialised renderers, independent per-window `ClusterStore` state, and Developer ID notarization. Host SSH is an explicit handoff to macOS OpenSSH using a supplied host/alias and existing SSH configuration/agent—K9k stores no credentials and never prompts for a password. Image scanning is available only through an explicitly configured local scanner; K9k never downloads, guesses, or auto-runs one. Node Shell is available through an explicitly configured, existing trusted DaemonSet rather than an automatically created privileged Pod.

See [CHANGELOG.md](CHANGELOG.md) for release notes, [ROADMAP.md](ROADMAP.md) for upcoming milestones, [MASTER_AUDIT_INVENTORY.md](Docs/MASTER_AUDIT_INVENTORY.md) for the full audit inventory, [RELEASE_AUDIT.md](Docs/RELEASE_AUDIT.md) for the prioritized implementation backlog, [K9S_PARITY.md](Docs/K9S_PARITY.md) for the source-pinned capability ledger, [ARCHITECTURE.md](Docs/ARCHITECTURE.md) for design, and [IPC_PROTOCOL.md](Docs/IPC_PROTOCOL.md) for the helper contract.

## Provenance

K9k was seeded from Apple’s official Liquid Glass Landmarks sample. The exact source and transformation record are in [APPLE_SAMPLE_PROVENANCE.md](Docs/APPLE_SAMPLE_PROVENANCE.md).
