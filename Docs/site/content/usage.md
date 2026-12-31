+++
title = "Usage"
weight = 20
+++

![K9k inspecting a live Pod in a local Kind fixture cluster](../media/k9k-workspace-final.png)

Open a cluster, choose a namespace, and move through live resources in a dense native table. The sidebar, command palette, inspector, sheets, and toolbar are standard macOS controls; Kubernetes semantics stay in the bundled helper.

```text
Cluster → Namespace → Deployments → Inspector → Rollout / Events / Raw JSON
                                       ↘ Scale · Restart · Roll back · Edit manifest
```

## Workflows

- Browse built-in resources and CRDs through discovery, with live list/watch updates.
- Filter, sort, select, export, and inspect resources; save named per-context query scopes.
- Inspect syntax-highlighted raw JSON, metadata, owners, annotations, events, RBAC, rollout state, and available metrics.
- Stream logs; open a real ANSI/VT Pod terminal; attach; add a confirmed ephemeral debug container.
- Transfer regular files or directories to and from a Pod through bounded, traversal-safe tar streams over `pods/exec`.
- Create loopback-only Pod or Service port-forwards, manage several at once, and benchmark a K9k-owned forward.
- Scale, restart, roll back Deployments, trigger CronJobs, cordon/drain Nodes, and apply UID-protected manifests.
- Import up to 100 mixed-resource manifests from local YAML files or directories: each document is dry-run before a confirmed, explicitly non-atomic apply, and post-apply removal targets only newly created objects.
- Manage kubeconfig context references graphically, including default namespace, duplicate, rename, delete, and switch.
- See K9s aliases, custom views, jumps, hotkeys, and plugins; edit K9s-compatible configuration safely.
- Browse Helm v3 Secret-backed release revisions with metadata-only defaults and explicitly acknowledged sensitive inspection (rendered manifest, `NOTES.txt`, and release values), perform confirmed Helm SDK rollbacks and typed-name history-preserving uninstalls, dry-run and apply local packaged `.tgz` chart upgrades, and inspect `repositories.yaml` offline without credentials or network fetches.
- Use native navigation history (`⌘[` / `⌘]`) and check permissions with a graphical `kubectl auth can-i` equivalent (`⇧⌘A`).

## Example: inspect and safely change a rollout

1. Select **Deployments** in the sidebar and choose a workload.
2. Read readiness, revision, conditions, related events, and RBAC access in the inspector (`⌘1`–`⌘4`).
3. Open the **Resource Actions** toolbar menu and choose **Scale…** or **Restart…**. To roll back to an earlier revision, either select an inactive Deployment-owned ReplicaSet and choose **Resource Actions → Roll Back to This Revision…**, or click **Load Revision History** in the Deployment inspector, open an inactive revision, and choose **Roll Back…**.
4. Every mutating action is access-reviewed (`update` on `apps/v1/deployments` for rollbacks), read-only-aware, and confirmed.

## Example: work inside a Pod

1. Select a Pod in **Pods**, then choose **Resource Actions → Open Terminal…**.
2. Pick the container and a shell program (`/bin/sh`, `/bin/bash`, `/bin/ash`, or `sh`).
3. The terminal is a native SwiftTerm VT surface with resize, Unicode, ANSI color, scrollback, and copy/paste. Input goes directly to Kubernetes `pods/exec`; it never runs through a local shell.

## First-run onboarding & permission recovery

- **Missing or invalid kubeconfig**: K9k opens into an inline onboarding view (`No Cluster` / `Setup Required`) instead of failing silently. Use **Choose Kubeconfig…** (`⇧⌘O`) or **Reload Kubeconfig** (`⇧⌘R`) to bind cleanly without copying credentials into Swift. Under `--disposable-only`, the onboarding view shows a **Disposable-Only Session** banner and refuses non-loopback or external-auth contexts with **Context Blocked by Disposable-Only Policy**.
- **Broken context references**: Open **Manage Contexts…** (`⇧⌘C`) to review missing `cluster` or `user` references without disclosing endpoints or credentials, and switch to any valid context in memory even while **Read-only Mode** is active.
- **Least-privilege namespaces & RBAC recovery**: When cluster-wide `list v1/namespaces` is denied, K9k automatically scopes to the context's default namespace and supports entering any permitted namespace by name (`⌥⌘N`). Forbidden (403) errors in lists, inspector tabs, Pod logs (`⌘L`), and rollout actions appear inline with a prefilled **Check Access…** (`⇧⌘A`) review and collapsed **Technical Details**.

## Keyboard shortcuts

| Shortcut | Command | Scope |
| --- | --- | --- |
| `⌘K` | Open Command Palette… | Search resources, contexts, namespaces, K9s aliases, recent destinations, and operational actions. |
| `⌘F` | Filter Resources / Log Lines | Focus the live table filter in the workspace, or the log-line filter when Pod Logs is open (press `Esc` to clear or exit). |
| `⇧⌘F` | Kubernetes Selectors… | Apply server-side label and field selectors to the list and watch. |
| `⌘R` | Refresh / Reload Logs | Relist the current resource, retry connection on onboarding, or reload streamed logs while Pod Logs is open. |
| `⌘[` / `⌘]` | Go Back / Go Forward | Move through recent resource lists within the active Kubernetes context. |
| `⇧⌘N` | New Cluster Window | Open another K9k workspace window. |
| `⌥⌘I` | Toggle Inspector | Show or hide the detail inspector panel. |
| `⌘1` – `⌘4` | Inspector Tabs | Switch directly to Overview (`⌘1`), Events (`⌘2`), Raw JSON (`⌘3`), or Metadata (`⌘4`). |
| `⌘L` | View Pod Logs | Open live container logs for the selected Pod. |
| `⌘G` / `⇧⌘G` | Next / Previous Log Match | Jump to the next or previous matching line while filtering Pod logs. |
| `⇧⌘C` | Manage Contexts… | Inspect context references and switch kubeconfig contexts without exposing credentials. |
| `⇧⌘O` | Choose Kubeconfig… | Bind K9k strictly to a chosen kubeconfig file. |
| `⇧⌘R` | Reload Kubeconfig | Re-read kubeconfig from disk and re-evaluate diagnostics. |
| `⌥⌘N` | Enter Namespace… | Scope to a specific namespace by name when cluster namespace listing is denied. |
| `⌥⌘L` | Toggle Read-only Mode | Block mutations locally and inside `k9k-core` while keeping inspection and context switching available. |
| `⇧⌘A` | Check Access… | Run a read-only Kubernetes `SelfSubjectAccessReview` for the active identity. |
| `⌘,` | Settings… | Review Read-only Mode, kubeconfig status, active context default namespace, and K9s compatibility. |
| `⌘?` | Keyboard & Navigation Help | Open the native **Navigation & Commands** shortcut and recent-history reference. |
| `Esc` | Clear / Dismiss | Clear or exit the active filter, or close active sheets and dialogs. |

See [Signing & notarization](@/signing.md) for distribution details and [Safety model](@/safety.md) for disposable-only and read-only guarantees.

## Raw object fidelity

![K9k showing syntax-highlighted raw Pod JSON beside the live resource table](../media/k9k-raw-json-final.png)
