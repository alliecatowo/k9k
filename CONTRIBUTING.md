# Contributing to K9k

Thanks for your interest. K9k is pre-release and maintained by one person, so
small, focused pull requests with a clear description are the easiest to review.

## Before you start

- Search [existing issues](https://github.com/alliecatowo/k9k/issues) first. For anything larger
  than a bug fix, open an issue to discuss the approach before writing code.
- Security problems go through [SECURITY.md](SECURITY.md), not public issues.
- By participating you agree to the [Code of Conduct](CODE_OF_CONDUCT.md).

## Development setup

You need macOS 26 (Tahoe) or later, Xcode 26 or later, and [mise](https://mise.jdx.dev/), which pins Go and the other tools.

```sh
git clone https://github.com/alliecatowo/k9k.git
cd k9k
mise trust && mise install
mise run bootstrap
mise run build       # builds the Go helper and K9k.app
mise run test        # Go race tests, all 13 Swift harnesses, tooling audits, and Xcode build
mise run check       # non-mutating format check, full test suite, and static analysis
```

`mise run check` matches what CI runs (`Scripts/check-go-format.sh`, isolated `go test -race`, `go vet`, `golangci-lint`, all 13 standalone Swift behavioral/UI/geometry harnesses, ShellCheck, and the Kind/preview/packaging audits in `Scripts/check-tooling.sh`). Swift suites in `IntegrationTests/` run through isolated shell scripts (`Scripts/test-*.sh`) rather than an XCTest target so every run starts under a clean temporary `HOME`, `XDG_CONFIG_HOME`, `KUBECONFIG`, and `K9K_DISPOSABLE_ONLY=1` with zero host preference or kubeconfig contact. Never point tests at a real cluster: use the disposable Kind fixture in `TestCluster/`.

## Making a change

1. Fork the repository and branch from `main`.
2. Keep the change focused; unrelated clean-ups belong in a separate PR.
3. Add or update tests for behaviour you change.
4. Run the checks above locally. CI runs the same checks and must pass before merge.
5. Update documentation in the same PR when behaviour or usage changes.
6. Open a pull request and fill in the template.

Commit messages should say what changed and why. [Conventional Commits](https://www.conventionalcommits.org/)
prefixes (`fix:`, `feat:`, `docs:`, `ci:`) are welcome but not required.

## Licence

K9k is licensed under the [MIT License](LICENSE). By contributing, you agree that your contributions are licensed under the same terms.
