+++
title = "Getting started"
weight = 10
+++

K9k is a macOS Tahoe 26+ Kubernetes manager built with SwiftUI and a bundled Go `client-go` helper. It talks directly to the active kubeconfig context. There is no Electron shell, webview, or embedded TUI, and `kubectl` is not required for normal cluster operations.

## Install

```sh
brew install --cask alliecatowo/tap/k9k
```

Releases are Apple Silicon builds, ad-hoc signed and not yet notarized. The cask clears the quarantine flag on `K9k.app` so Gatekeeper does not block first launch; downloading the zip from the [GitHub Releases](https://github.com/alliecatowo/k9k/releases) page instead means right-click, Open. `checksums.txt` is attached to every release.

## Requirements

- macOS Tahoe 26+
- Xcode 26+
- [mise](https://mise.jdx.dev/)

## Build from source

```sh
git clone https://github.com/alliecatowo/k9k
cd k9k
mise trust
mise install
mise run bootstrap
mise run build
mise run test
mise run run
```

The Debug app is built at `DerivedData/Build/Products/Debug/K9k.app`. `mise run build` compiles and bundles `k9k-core` into the app.

## Try it on an isolated disposable cluster

The disposable Kind tasks write exclusively to `.local/kind-test/` inside the checkout and never modify `~/.kube/config`:

```sh
mise run cluster:create
mise run cluster:seed
KUBECONFIG="$PWD/.local/kind-test/kubeconfig-personas.yaml" open DerivedData/Build/Products/Debug/K9k.app
```

When finished, tear down the disposable cluster and isolated kubeconfig files with:

```sh
mise run cluster:destroy
```
