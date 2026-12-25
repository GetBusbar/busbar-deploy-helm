# busbar-deploy-helm

[![Artifact Hub](https://img.shields.io/endpoint?url=https://artifacthub.io/badge/repository/busbar-helm-charts)](https://artifacthub.io/packages/search?repo=busbar-helm-charts)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

The official Helm chart for running [Busbar](https://github.com/GetBusbar/busbar) 1.6.0 on Kubernetes. Busbar is a Rust LLM gateway with a public data plane and a separate admin plane. The admin plane listens on loopback by default and requires mTLS when exposed. This repository is a standalone deployment tool. It is not part of the Busbar binary.

| | |
|---|---|
| **Kind** | Helm chart (`apiVersion: v2`, `type: application`) |
| **Chart** | `busbar` `0.4.0` |
| **Busbar** | `1.6.0` (`appVersion`) |
| **Image** | `getbusbar/busbar:1.6.0` |
| **Kubernetes** | `>=1.24.0-0` |
| **Helm repository** | `https://getbusbar.com/helm` (populated from `chart-v0.4.0+`; `0.2.10`/Busbar `1.5.5` currently served at `https://getbusbar.github.io/busbar-deploy-helm`) |
| **License** | `Apache-2.0` |
| **Links** | [Busbar](https://github.com/GetBusbar/busbar) · [Plugin Guide](https://github.com/GetBusbar/busbar/blob/main/docs/plugins.md) · [Chart README](charts/busbar/README.md) · [Changelog](charts/busbar/CHANGELOG.md) |

## Install

> **Repository availability:** `https://getbusbar.com/helm` is populated on the first `chart-v0.4.0+` (Busbar `1.6.0`) publish. Until `chart-v0.4.0` is published, use `https://getbusbar.github.io/busbar-deploy-helm` for the currently published `0.2.10` (`1.5.5`) chart, or install directly from a checkout of `charts/busbar`.

```console
helm repo add busbar https://getbusbar.github.io/busbar-deploy-helm
# Once chart-v0.4.0 (Busbar 1.6.0) is published:
# helm repo add busbar https://getbusbar.com/helm
helm repo update
helm install my-busbar busbar/busbar --namespace busbar --create-namespace -f my-values.yaml
helm test my-busbar --namespace busbar
```

`config` is **required** and has no default. Busbar is a proxy in front of upstream LLM providers, and without a `providers` map it refuses to boot. If you run `helm install` without `config`, the render fails and prints the minimal config you need, so you get an error up front instead of a `CrashLoopBackOff`.

The [chart README](charts/busbar/README.md) has the full values reference and examples. The defaults are documented inline in [`values.yaml`](charts/busbar/values.yaml) and enforced by [`values.schema.json`](charts/busbar/values.schema.json).

## Capabilities

| Area | What the chart provides |
|---|---|
| Workloads | A `Deployment` for stateless installs (HPA supported). A `StatefulSet` with a PVC and `replicas: 1` when `governance.enabled=true`. |
| Services | A data-plane `ClusterIP` Service, an optional admin Service (requires mTLS) and a headless Service. |
| Ingress | Optional Ingress in front of the data plane. |
| TLS | Data-plane TLS (`dataTLS`) and admin-plane mTLS (`adminTLS`), optionally issued by cert-manager (`Certificate`), with optional Stakater Reloader (`tlsReloader.stakater.enabled`) and manual rollout trigger (`tlsReloader.rolloutTrigger`) support for certificate rotation. |
| Availability | PodDisruptionBudget, HorizontalPodAutoscaler (stateless mode), `terminationGracePeriodSeconds: 60` for draining in-flight LLM/SSE streams, and a native `preStop` sleep (`preStopSleepSeconds: 5`). |
| Network | Optional `NetworkPolicy` with admin namespace allow-list, optional data-plane peer restrictions (`networkPolicy.data.ingressFrom`), and optional egress rules (`networkPolicy.egress`). |
| Image pinning | `image.tag` and/or `image.digest` (renders `repository@digest` or `repository:tag@digest`), plus configurable `test.image` (repository, tag, digest, pullPolicy) for air-gapped installs. If `image.tag` and `image.digest` are both empty, the tag defaults to the chart `appVersion`. |
| Plugins | `extraVolumes` / `extraVolumeMounts` for mounting signed 1.6.0 plugins or `plugins.fetch` download targets. |
| Health | A `helm test` connection hook. |

### Hardened defaults

- **Pod `podSecurityContext`:** `runAsNonRoot: true`, `runAsUser`/`runAsGroup`/`fsGroup` `65532`, `seccompProfile: RuntimeDefault`.
- **Container `securityContext`:** `runAsNonRoot: true`, `runAsUser: 65532`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`.
- A writable `/tmp` `emptyDir` capped by `tmpVolume.sizeLimit` (`256Mi`), so temporary files cannot fill the node disk.
- Resources: requests `cpu: 100m` / `memory: 64Mi`, limits `cpu: "1"` / `memory: 1Gi`.
- `preStopSleepSeconds` uses the Kubernetes `PodLifecycleSleepAction`, which works with distroless images that have no shell. The chart renders the hook only on Kubernetes 1.30 or later, where that action is on by default; set it to `0` to omit the hook everywhere.

## The two-listener model

Busbar always runs **two separate listeners**:

- **Data plane** (`0.0.0.0:8080`): public LLM proxy traffic. It is fronted by a `ClusterIP` Service and optionally an Ingress.
- **Admin plane** (`admin_listen`, default loopback `127.0.0.1:8081`): the runtime admin API.

Busbar enforces an admin **boot-guard** by default: a non-loopback `admin_listen` refuses to boot unless the admin listener requires **mTLS** (`admin_tls` with a `client_ca`). Although the Busbar 1.6.0 engine accepts `admin_require_mtls: false`, this chart intentionally blocks `config.admin_require_mtls: false` and always requires `adminTLS.enabled=true` when exposing the admin plane.

By default the chart keeps the admin plane on loopback and does **not** expose it, so the boot-guard is always satisfied. To expose it with `service.admin.enabled=true`, you must also set `adminTLS.enabled=true` (mTLS, ideally issued by cert-manager). Without it, the chart fails the render.

Busbar loads TLS certificates and client CAs once at startup, so certificate renewal (including cert-manager's 90-day duration / 15-day renewal window) requires a pod restart. Enable `tlsReloader.stakater.enabled=true` (with Stakater Reloader installed), bump `tlsReloader.rolloutTrigger` during `helm upgrade`, or run `kubectl rollout restart` after rotating TLS Secrets.

## Configuration (Busbar 1.6.0)

`config` is rendered into a ConfigMap, mounted at `/etc/busbar/config.yaml` and exposed through `BUSBAR_CONFIG`. The chart **always** manages `config_version`, `listen`, `admin_listen` and `tls` (from `dataTLS`), plus `admin_tls` when `adminTLS.enabled=true`. Do not set these keys in `config`, because the render fails if you do.

### Signed plugins

To mount signed 1.6.0 plugins from a volume, use `extraVolumes` and `extraVolumeMounts`, then point `config.plugins` at the mount:

```yaml
config:
  providers:
    # Required. Render without `config` to print the minimal block,
    # or see charts/busbar/README.md.
  plugins:
    enabled: true
    dir: /etc/busbar/plugins

extraVolumes:
  - name: busbar-plugins
    persistentVolumeClaim:
      claimName: busbar-plugins

extraVolumeMounts:
  - name: busbar-plugins
    mountPath: /etc/busbar/plugins
    readOnly: true
```

### Config mutability

Busbar 1.6.0 keeps config in `config.yaml` and in the configured Store. `configMutability.mode` defaults to `locked`, because a Helm release is a GitOps deployment and config changes go through `helm upgrade`. If you want to change config through the admin API, set `configMutability.mode=none` and `config.config.locked: false`. Mutations then persist through the configured `config.store`.

### Governance

With `governance.enabled=true`, Busbar owns single-writer store state. The chart then deploys a **StatefulSet with a PVC and `replicas: 1`** and ignores `replicaCount`. Horizontal scaling of a shared single-writer store is not supported.

`memory` is the only store compiled into Busbar 1.6.0, so `governance.store.module` defaults to it. That store is ephemeral: keys, group usage, and audit history vanish on every restart even though a PVC is mounted, so the chart requires `governance.acceptEphemeralMemory=true` unless you configure a durable store plugin. Every durable store is a signed **store** plugin built against the 1.6.0 SDK, and you mount it yourself as shown above. If you name any other module without also wiring `config.plugins`, the render fails.

### Render-time checks

The chart fails the render for these specific misconfigurations:

- `config` is missing (no `providers`).
- `config` sets a chart-managed key (`config_version`, `listen`, `admin_listen`, `tls`, `admin_tls`).
- `config` sets `admin_require_mtls: false`.
- The admin Service is exposed without `adminTLS.enabled=true`.
- `governance.enabled=true` uses the ephemeral `memory` store without `governance.acceptEphemeralMemory=true`.
- `governance.store.module` is not `memory` and `config.plugins` is not wired.
- `ingress.enabled=true` omits `ingress.tls` (or leaves a host uncovered) without `ingress.acceptPlaintext=true`.

Values are also checked against [`values.schema.json`](charts/busbar/values.schema.json). These checks do **not** validate every configuration that the Busbar engine can reject at boot. Review the engine's own configuration documentation as well.

## Upgrading from Busbar 1.5.5

Changes to account for before you upgrade a 1.5.5 release to chart `0.4.0` / Busbar 1.6.0:

- **Overlay retired.** The 1.5 overlay file (`config.overlay`) is gone, and the 1.6.0 engine refuses it. `configMutability.mode=overlay` no longer exists, so use `locked` (default) or `none` as described above.
- **Data listener TLS (BREAKING).** Plaintext HTTP on the data listener is no longer the silent default: either enable `dataTLS.enabled=true` with `dataTLS.existingSecret`, or explicitly set `dataTLS.acceptPlaintext=true`. When `ingress.enabled=true`, `ingress.tls` must cover every ingress host unless `ingress.acceptPlaintext=true` is also explicitly set (independent of `dataTLS.acceptPlaintext`).
- **Governance admin credential (BREAKING).** `governance` no longer reads a plaintext `BUSBAR_ADMIN_TOKEN`. Supply a SHA-256 hex digest in `ADMIN_TOKEN_SHA256` (`printf %s "$TOKEN" | sha256sum`) via `secrets.data.ADMIN_TOKEN_SHA256` or your `secrets.existingSecret`, or override the env var name with `governance.adminTokenEnv`. Note that `secrets.existingSecret` contents are not inspected at render time, so verify the key is present before upgrading. When upgrading from a chart release that rendered `stringData` to one that renders `data`, any key removed from `secrets.data` in that same upgrade (such as `BUSBAR_ADMIN_TOKEN` or a removed provider key) is not deleted from the live Secret by Helm's patch and needs one manual removal (for example, `kubectl patch secret <secret> --type=json -p='[{"op":"remove","path":"/data/BUSBAR_ADMIN_TOKEN"}]'`); subsequent upgrades remove dropped keys automatically.
- **Store plugins.** Busbar 1.6.0 cannot load 1.5.x store plugins. Replace each one with a signed plugin **built against the 1.6.0 SDK** before you upgrade.
- **Admin plane.** Busbar's default boot-guard refuses a non-loopback admin listener without mTLS, and this chart blocks `config.admin_require_mtls: false`, so an exposed admin plane always requires `adminTLS.enabled=true`.
- **Memory limit.** The default container memory limit is `1Gi` (it was `256Mi`).

### Handoff scripts

The repository ships operator scripts for a controlled upgrade and rollback:

- [`scripts/handoff-preflight.sh`](scripts/handoff-preflight.sh): pre-upgrade checks. Run this first.
- [`scripts/handoff-upgrade.sh`](scripts/handoff-upgrade.sh): performs the upgrade.
- [`scripts/handoff-rollback.sh`](scripts/handoff-rollback.sh): rolls back a release.
- [`scripts/handoff-operation.sh`](scripts/handoff-operation.sh): shared operation logic used by the scripts above.

Read each script's arguments and behavior before you run it. Do not assume a particular target or rollback revision.

If you operate the release with Helm directly, set the Kubernetes context and namespace explicitly. Select the rollback revision from the release history rather than relying on defaults:

```console
helm --kube-context <context> --namespace <namespace> history my-busbar
helm --kube-context <context> --namespace <namespace> upgrade my-busbar busbar/busbar --version 0.4.0 -f my-values.yaml
helm --kube-context <context> --namespace <namespace> rollback my-busbar <REVISION>
```

Plain `helm upgrade` and `helm rollback` do not run the preflight checks in the handoff scripts.

## Building & Testing

The chart lives in `charts/busbar`.

```sh
# Helm unit tests (helm-unittest suites in charts/busbar/tests)
helm unittest charts/busbar

# Strict lint and render of every CI values fixture
for f in charts/busbar/ci/*-values.yaml; do
  helm lint --strict charts/busbar -f "$f"
  helm template busbar charts/busbar --api-versions cert-manager.io/v1 -f "$f" > /dev/null
done

# Release helper (bump-chart) and repository configuration checks
cargo test --manifest-path tools/ci-checks/Cargo.toml
```

Unit tests use [helm-unittest](https://github.com/helm-unittest/helm-unittest). [`ct.yaml`](ct.yaml) provides optional local [chart-testing](https://github.com/helm/chart-testing) settings for the `charts/busbar/ci/*-values.yaml` fixtures (routine CI runs `helm unittest`, `helm lint --strict`, `helm template`, and `tools/ci-checks` directly).

**Coverage.** Every routine CI run covers unit tests, strict lint and render checks (including `admin-mtls-values.yaml`). Cluster installation testing is a separate, manually triggered run: it installs the chart into a kind cluster (`helm install --wait` plus `helm test`) for the `default`, `governance`, `mutable`, and ephemeral-Secret `admin-mtls` configurations, and it needs privileged Docker. A green routine run does not by itself prove that the chart installs successfully.

## Helm repository

Starting with `chart-v0.4.0` (Busbar `1.6.0`), the chart repository is `https://getbusbar.com/helm`:

- Index: `https://getbusbar.com/helm/index.yaml`
- Chart archives: `https://getbusbar.com/helm/busbar-<version>.tgz`

Until the first `chart-v0.4.0` publish populates `https://getbusbar.com/helm`, the GitHub Pages repository `https://getbusbar.github.io/busbar-deploy-helm` directly serves [`docs/index.yaml`](docs/index.yaml) (HTTP 200) for historical chart versions up to `0.2.10` (Busbar `1.5.5`); it is not used for `0.4.0+` releases.

Chart releases are final-only (no release-candidate chart versions). Published `.tgz` chart archives are integrity-checked via SHA-256 digests in `index.yaml`. `scripts/ci/publish_chart.sh` supports optional Helm `.prov` provenance signing when `HELM_SIGN_KEY` and `HELM_SIGN_KEYRING` are provided in the release environment (until a signing key is provisioned in CI, archives are SHA-256 indexed without `.prov` files). Container images referenced by the chart are checked for multi-arch pullability and manifest/layer digest consistency by `scripts/ci/verify-image.sh` before publication (signature verification is not performed by this script; enforce admission-time signature policy or pin `image.digest` and `test.image.digest` in your cluster if required). To report a vulnerability, see [SECURITY.md](SECURITY.md).

## License

Apache-2.0. See [LICENSE](LICENSE).
