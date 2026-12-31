# Third-party notices

## Apple sample code

K9k is seeded from Apple's **Landmarks: Building an app with Liquid Glass** sample. The original distributed license is preserved in `APPLE_SAMPLE_LICENSE.txt`; retrieval and transformation details are in `Docs/APPLE_SAMPLE_PROVENANCE.md`.

## K9s

K9s is Copyright © Derailed, LLC and contributors, licensed under Apache License 2.0. K9k uses K9s as a source-derived behavioral reference pinned in `Docs/K9S_PARITY.md`. No K9s terminal UI or branding is bundled.

File-level adapted source attribution:
- `Backend/internal/kube/workloads.go` (`TriggerCronJob`): adapted from `.vendor/k9s/internal/dao/cronjob.go` (Apache License 2.0).

## Kubernetes Go libraries

`k9k-core` uses `k8s.io/client-go`, `k8s.io/api`, `k8s.io/apimachinery`, `k8s.io/metrics` (`v0.37.4`), and `sigs.k8s.io/yaml` (`v1.6.0`), each under Apache License 2.0. Their complete resolved versions are recorded in `Backend/go.mod` and `Backend/go.sum`.

## Additional Go direct modules

`k9k-core` also directly imports `go.yaml.in/yaml/v3` (`v3.0.5`, MIT and Apache License 2.0) and `golang.org/x/text` (`v0.43.0`, BSD-3-Clause). The complete resolved dependency graph is recorded in `Backend/go.mod` and `Backend/go.sum`.

## Helm Go SDK

Native release inspection, rollback, uninstall, and local packaged-chart upgrade use `helm.sh/helm/v3` `v3.22.2`, Copyright The Helm Authors, under Apache License 2.0. K9k links the SDK into `k9k-core`; it does not bundle or invoke the Helm command-line executable. The complete resolved dependency graph is recorded in `Backend/go.mod` and `Backend/go.sum`.

## Swift packages

- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) `1.15.0` (commit `dd2fb8ac5b861e7bf617c872895e338f38165648`), Copyright © Miguel de Icaza and contributors, under the MIT License. Pinned in `K9k.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` and isolated behind `K9k/Terminal/KubernetesTerminalView.swift`.
- [swift-argument-parser](https://github.com/apple/swift-argument-parser) `1.8.2` (transitive dependency via SwiftTerm), Copyright © Apple Inc. and the Swift project authors, under Apache License 2.0. Pinned in `K9k.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.
