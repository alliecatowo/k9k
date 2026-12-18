# Security Policy

## Supported versions

K9k is pre-release software. Security fixes land on `main` and ship in the next
pre-release; only the most recent pre-release and current `main` are supported.
There is no LTS branch and no backport policy yet.

## Reporting a vulnerability

**Please do not open a public issue for a security vulnerability.** Report it
privately through [GitHub Security Advisories](https://github.com/alliecatowo/k9k/security/advisories/new)
("Report a vulnerability" under the Security tab). If that is not workable for you,
email me@allisons.dev.

Please include:

- what you found and why you think it is a security issue;
- steps to reproduce or a proof of concept;
- the version or commit you tested (the release tag, or the commit SHA if you built from source) and your platform;
- whether you know of it being public or exploited.

You should get an acknowledgement within a few days. This is a single-maintainer
project, so fix timelines depend on severity and complexity; you will be kept
informed and credited in the advisory unless you prefer otherwise.

## Scope

In scope: the K9k app and its bundled `k9k-core` helper — for example credential or kubeconfig leakage, read-only or disposable-only mode bypasses, unconfirmed cluster mutations, unsafe file transfer paths, or port-forwards that bind beyond loopback. Out of scope: vulnerabilities in Kubernetes itself or in the clusters you connect to, unless K9k makes them reachable.
