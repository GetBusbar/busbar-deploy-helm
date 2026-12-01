# busbar Helm charts

[![Artifact Hub](https://img.shields.io/endpoint?url=https://artifacthub.io/badge/repository/busbar-helm-charts)](https://artifacthub.io/packages/search?repo=busbar-helm-charts)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

The official Helm chart repository for [busbar](https://getbusbar.com), a Rust LLM gateway.

## Usage

```console
helm repo add busbar https://getbusbar.com/helm
helm repo update
helm install my-busbar busbar/busbar -f my-values.yaml
```

`config` is **required** and has no default. busbar is a gateway in front of upstream LLM
providers, so there is no meaningful zero-config install: with no `providers` map the binary
exits 1 at boot. `helm install` with no `config` therefore **fails the render** and prints the
minimal config you need, rather than handing you a `CrashLoopBackOff`.

See the [chart README](charts/busbar/README.md) for the full values reference and examples.

## The two-listener model

busbar always runs **two separate listeners**:

- **Data plane** (`0.0.0.0:8080`) — public LLM proxy traffic. Fronted by a `ClusterIP` Service and,
  optionally, an Ingress.
- **Admin plane** (`admin_listen`, default loopback `127.0.0.1:8081`) — the runtime admin API.

busbar enforces a **boot-guard**: a non-loopback `admin_listen` *refuses to boot* unless the admin
listener requires **mTLS** (`admin_tls` with a `client_ca`). busbar 1.6.0 has no insecure waiver.

The chart is secure by default: the admin plane stays on loopback and is **not** exposed, so the
admin boot-guard is always satisfied. To expose the admin plane (`service.admin.enabled=true`)
you must also enable `adminTLS.enabled=true` (mTLS, ideally via cert-manager), or the chart fails
the render with a clear message.

## Config mutability

busbar 1.6 keeps config in `config.yaml` and the configured Store; the 1.5 overlay file
(`config.overlay`) is retired and the engine refuses it. `configMutability.mode` defaults to
`locked` (a Helm release is a GitOps deployment; you change config with `helm upgrade`). For
admin-API config mutation set `configMutability.mode=none` and `config.config.locked: false`;
mutations then persist through the configured `config.store`. `mode=overlay` no longer exists.

## Governance

With `governance.enabled=true`, busbar owns single-writer state, so the chart deploys a
**StatefulSet with a PVC and `replicas: 1`**. Horizontal scale of a shared single-writer store is
not supported. Stateless (no-governance) deployments use a Deployment and support the HPA.

`memory` is the one store compiled into busbar 1.6.0, so `governance.store.module` defaults to it
(ephemeral). Every durable store is a signed **store** plugin built against the 1.6.0 SDK (a 1.5.x
store plugin no longer loads) that you mount yourself; naming any other module without also wiring
`config.plugins` fails the render.

## Contributing

Charts live under `charts/`. Test a change with `helm unittest charts/busbar` (the
[helm-unittest](https://github.com/helm-unittest/helm-unittest) suites in `charts/busbar/tests`)
and `cargo test --manifest-path tools/ci-checks/Cargo.toml` (the `bump-chart` release helper and the CI-configuration checks). `ct.yaml`
configures [chart-testing](https://github.com/helm/chart-testing) lint and install runs against the
`charts/busbar/ci/*-values.yaml` fixtures.

GitLab push and merge-request pipelines run `chart-tests` (`helm lint --strict` and `helm template` over every `ci/*-values.yaml` fixture, the Helm template unit tests and
Python checks). The build container requests 256 MiB and is capped at 256 MiB: the
full suite measured a 186 MiB cgroup peak with no memory pressure events in job
190857. CI retains peak/event telemetry for growth investigations. Real installation is a separate, outstanding qualification: start a web
pipeline with `RUN_CHART_INSTALL=true`, then play `chart-install`. It creates a kind
cluster and runs `helm install --wait` and `helm test` for the default, governance,
and mutable fixtures. It requires privileged Docker on an arm runner; the current
on-prem pool does not provide that, so a green ordinary pipeline does not prove a
successful cluster installation. The admin-mtls fixture remains render-tested only.

## License

[Apache-2.0](LICENSE) © Busbar, Inc.

## Repository index and releasing a chart

The Helm repository is `https://getbusbar.com/helm` (`https://getbusbar.com/helm/index.yaml`, charts at
`https://getbusbar.com/helm/busbar-<version>.tgz`). It is served by the getbusbar.com site Worker from the Busbar
downloads bucket (R2). GitLab is the source: the chart's release job uploads there, nothing is pushed to GitHub.

The former repository URL, `https://getbusbar.github.io/busbar-deploy-helm`, is kept for a transition period as
a redirect and an index pointing at the new URL (the `gh-pages` branch); update your `helm repo add` to the new URL.
`docs/index.yaml` is the historical index of the charts up to 0.2.10 (GitHub release assets): the first R2 publish
backfills them into the bucket, and it is not used afterwards.

To release: bump `version` and `appVersion` in `charts/busbar/Chart.yaml`, merge to `main` through the
usual dev, qa, main promotion, then push the **protected** tag `chart-vX.Y.Z` (X.Y.Z equal to the chart
`version`) on a commit that is on `main`. The `chart-publish` job (`scripts/ci/publish_chart.sh`) packages
the chart, merges its entry into the served index and uploads the chart and then the index with its GitLab
id_token (keyless; the Worker admits only this project, only a final `chart-v` tag, only the `prod`
environment). It refuses an unprotected ref, a tag that disagrees with `Chart.yaml`, a commit that is not on
`main`, and a version that is already published. Chart releases are final-only: no `-rc` chart tags.
