# busbar

[![Artifact Hub](https://img.shields.io/endpoint?url=https://artifacthub.io/badge/repository/busbar-helm-charts)](https://artifacthub.io/packages/search?repo=busbar-helm-charts)

A production-grade Helm chart for [busbar](https://getbusbar.com), a Rust LLM gateway.

busbar runs **two listeners**:

- **Data plane** (`0.0.0.0:8080`) — public LLM proxy traffic.
- **Admin plane** (`admin_listen`, default loopback `127.0.0.1:8081`) — the runtime admin API.

busbar has a **boot-guard**: by default a non-loopback `admin_listen` *refuses to boot* unless it
requires mTLS (`admin_tls` with a client CA). Although the 1.6.0 engine accepts
`admin_require_mtls: false`, this chart blocks that override and always enforces mTLS when exposing
the admin plane. See [Admin plane](#admin-plane) below.

## Installing

> **Repository availability:** `https://getbusbar.com/helm` is populated on the first `chart-v0.4.0+` (Busbar `1.6.0`) publish. Until then, `https://getbusbar.github.io/busbar-deploy-helm` serves the `0.2.10` (`1.5.5`) chart, or install directly from a local checkout of `charts/busbar`. Chart `.tgz` archives are SHA-256 indexed in `index.yaml`; `scripts/ci/publish_chart.sh` supports optional Helm `.prov` signing when `HELM_SIGN_KEY` and `HELM_SIGN_KEYRING` are configured in the release environment.

```console
helm repo add busbar https://getbusbar.github.io/busbar-deploy-helm
# Once chart-v0.4.0 (Busbar 1.6.0) is published:
# helm repo add busbar https://getbusbar.com/helm
helm repo update
helm install my-busbar busbar/busbar -f my-values.yaml
```

To serve TLS from busbar, set `dataTLS.enabled=true,dataTLS.existingSecret=<secret>` (the data
Service sets `appProtocol: https`; if you also enable an Ingress controller such as ingress-nginx
in front of a TLS backend, set its backend-protocol annotation, e.g.
`nginx.ingress.kubernetes.io/backend-protocol: HTTPS`).
To accept plaintext at the pod listener, set `dataTLS.acceptPlaintext=true`.
The chart requires one of these choices. The ClusterIP Service forwards TCP.
An external Ingress, gateway, or service mesh can terminate TLS for client traffic
and forward plaintext through the ClusterIP Service to the pod.
`dataTLS.plaintextReason` records the operator's acceptance of plaintext on the pod listener.

`config` is **required and has no default.** busbar is a gateway in front of upstream LLM
providers, and it exits 1 at boot without a `providers` map
(`[error] config.yaml: invalid YAML: missing field 'providers'`), so there is no honest
zero-config default to ship: any "bootable" one would mean inventing credentials for an upstream
nobody configured. Installing with no `config` therefore **fails the render** and prints the
minimal config you need, instead of giving you a `CrashLoopBackOff`.

Everything else is secure by default: the admin plane stays on loopback and is not exposed, so the
admin boot-guard is satisfied out of the box. The complete examples below accept plaintext for an
isolated first boot. Use the TLS settings above when traffic to the pod needs encryption, and configure
a real data authentication chain before exposing it.

```console
helm install my-busbar busbar/busbar -f - <<'EOF'
dataTLS:
  acceptPlaintext: true  # isolated first boot
secrets:
  data:
    ANTHROPIC_KEY: sk-ant-...
    ADMIN_TOKEN_SHA256: "<sha256 hex of your admin token>"   # e.g. printf %s "$TOKEN" | sha256sum
config:
  identity-providers:
    admin-tokens:
      module: admin-tokens
      settings: { sha256: "${ADMIN_TOKEN_SHA256}" }
  auth:
    chain: [anonymous]
    role_bindings:
      anonymous:
        "*": { allowed_pools: [default] }
    admin_auth: [admin-tokens]
  providers:
    anthropic:
      api_key: { env: ANTHROPIC_KEY }
  pools:
    models:
      claude:
        provider: anthropic
    default:
      members:
        - model: claude
EOF
```

Secrets are injected as environment variables (`secrets.mountMode: env`, default) or mounted as
read-only `0400` files under `secrets.mountPath` (`secrets.mountMode: file` or `both`, with
optional `secrets.items` key projections) from a Kubernetes Secret and referenced from the config
by **secret reference** (`api_key: { env: ANTHROPIC_KEY }` or
`api_key: { file: /etc/busbar/secrets/ANTHROPIC_KEY }`) - busbar 1.5.x removed the old
`*_env` string fields. The provider catalog ships inside the image at `/etc/busbar/providers.yaml`;
only set `providersCatalog` to override it.

`auth.chain: [anonymous]` is an **open relay** and is for a first boot only; configure a real auth chain
before you expose the data plane.

## Config mutability

busbar 1.6 keeps config in `config.yaml` and the configured Store. The 1.5 overlay file
(`config.overlay`, `BUSBAR_CONFIG_OVERLAY`) is retired: the engine refuses `config.overlay`, and
the chart fails the render if it is set. `configMutability.mode`:

| mode | renders | meaning |
|---|---|---|
| `locked` (default) | `config: { locked: true }` | The ConfigMap is the source of truth. The admin API refuses **config mutations** (it still serves keys, stats, `/config/reload` and the rest); you change config with `helm upgrade`, and `reloadOnConfigChange` rolls the pods. |
| `none` | nothing | You own `config.locked` inside `.Values.config`. For admin-API config mutation set `config: { config: { locked: false } }`; mutations are Store-backed, so configure a durable `config.store` shared by all replicas. |

`mode: overlay` and `configMutability.overlayFile` were removed (upgrade: use `mode: none` plus
`config.config.locked: false`). `locked` is the default because a Helm release **is** a GitOps
deployment. Anything you set under `.Values.config.config` wins over the chart's value in every mode.

ConfigMap files use `subPath` mounts: when `reloadOnConfigChange=false`, or when you change an
`existingConfigMap` / `secrets.existingSecret` (the chart only hashes what it renders), roll the pods
after changing them; env vars and `subPath` files are only read at pod start, so `/config/reload`
alone cannot see the change.

## Admin plane

The admin plane is **not exposed** by default. To reach it cluster-wide, set
`service.admin.enabled=true`, which binds `admin_listen: 0.0.0.0:8081`. Because of the boot-guard
you must ALSO enable `adminTLS.enabled=true` (mTLS, ideally via cert-manager). This chart blocks
`config.admin_require_mtls: false`. Set `adminTLS.clientCASecret` to a trust-bundle-only Secret
containing `ca.crt`, including when cert-manager issues the server certificate. The pod mounts only
`ca.crt`.

If you enable the admin Service without it, the chart **fails the render** with a clear message.

### TLS certificate rotation

busbar loads TLS certificates and client CAs once at startup. Renewing a cert-manager Certificate
(90-day duration, renewed 15 days before expiry) or updating `adminTLS`/`dataTLS` Secrets does not
take effect until the pod restarts. You can trigger restarts automatically by setting
`tlsReloader.stakater.enabled=true` (adds `secret.reloader.stakater.com/reload` listing all active
TLS Secrets on the Deployment or StatefulSet, requiring Stakater Reloader in the cluster), or
manually by updating `tlsReloader.rolloutTrigger` on `helm upgrade` or running
`kubectl rollout restart`.

When `networkPolicy.enabled=true`, an empty `networkPolicy.admin.allowedNamespaces` list denies
admin ingress; add namespace names to allow those sources. Data-plane ingress remains open unless
`networkPolicy.data.ingressFrom` is set, and egress is unrestricted unless
`networkPolicy.egress.enabled=true` is set.

## Governance

When `governance.enabled=true`, busbar owns single-writer state, so the chart switches to a
**StatefulSet with a PVC and `replicas: 1`**. **Horizontal scale of a shared single-writer store is
not supported.** Stateless (no governance) deployments use a Deployment and may scale out (HPA
supported).

### Governance handoff and recovery

Use staged upgrades for every mode change, including when reverting a mode change or
returning to an older chart. The handoff requires downtime.

1. Upgrade with the outgoing mode's values and a chart version that supports
   `governance.workloadPaused=true`. Set that flag to remove the workload controllers.
   Keep the outgoing naming values for this step.
2. Wait for the outgoing controller and all of its pods, including terminating pods,
   to disappear. From this repository, run
   `scripts/handoff-preflight.sh --kube-context <context> <namespace> <release-name>`
   and proceed only when it succeeds. By default it checks resources whose
   `app.kubernetes.io/name` or chart name is `busbar`; if you set `nameOverride`,
   add `--name <nameOverride>`, and if an umbrella chart installs `busbar` under an
   alias (for example `alias: gateway`), add `--chart-name <alias>` (plus `--name` if
   `nameOverride` differs from the alias) after the kubeconfig options on
   `handoff-preflight.sh`, `handoff-upgrade.sh`, and `handoff-rollback.sh`. The
   script requires `kubectl`, `jq`, and permission to list Deployments,
   StatefulSets, and Pods in the release namespace.
3. For a staged upgrade, run
   `scripts/handoff-upgrade.sh --kube-context <context> <namespace> <release-name> <chart>`
   with the target chart version, target values, and
   `governance.workloadPaused=false` if the target supports the flag. To revert
   across modes to a stored revision, run
   `scripts/handoff-rollback.sh --kube-context <context> <namespace> <release-name> <revision>`.
   Both scripts atomically create the `handoff-<release>` Lease in the release
   namespace and hold it through preflight and the Helm command. If another
   operation holds the Lease, the script exits before running preflight.

Use the same context for every handoff, migration, and recovery command. Pass
`--context <context>` to every `kubectl` command and `--kube-context <context>`
to the handoff scripts and Helm commands. With a custom kubeconfig, pass
`--kubeconfig <path>` with the same path to every command.

```text
kubectl --context <context> --kubeconfig <path> -n <namespace> get pods
scripts/handoff-preflight.sh --kube-context <context> --kubeconfig <path> <namespace> <release-name>
scripts/handoff-upgrade.sh --kube-context <context> --kubeconfig <path> <namespace> <release-name> <chart>
scripts/handoff-rollback.sh --kube-context <context> --kubeconfig <path> <namespace> <release-name> <revision>
```

Both `handoff-upgrade.sh` and `handoff-rollback.sh` require `create`, `get`, and
`delete` on `leases.coordination.k8s.io` in the release namespace. They check
these permissions before creating the Lease. On a live install or upgrade the Helm identity
also needs `get` on `leases.coordination.k8s.io` in the release namespace.
The chart rejects a live upgrade while a Lease exists with any operation other
than `upgrade`. If a Lease is left behind after an interrupted operation or failed
cleanup, confirm that the recorded holder has stopped before deleting the Lease
and retrying. The handoff scripts report cleanup failures and exit nonzero even
when Helm succeeds.

The upgrade script checks whether the target chart accepts the handoff holder
before creating the Lease. It reads the local schema and dependencies when
available, using `tar` for a packaged chart. For remote targets, it pulls the
chart into a temporary directory with `helm pull` and runs the same archive
inspection.

On a live, unpaused install or upgrade, the chart rejects rendering if any outgoing
controller carries the release's selector labels, even if its name differs from
the incoming values. A Helm-managed controller of this chart for the same release
(`helm.sh/chart: busbar-<version>`) also counts, so a `nameOverride` change that moves
the `app.kubernetes.io/name` label is still caught as a rename. Workload pods carry
`busbar.dev/component: workload` alongside the selector labels (without a versioned
`helm.sh/chart` label so chart upgrades do not restart pods), so for pods created by
this chart version or later a `nameOverride` rename is still caught even after the
outgoing controller is deleted; for pods from older chart versions, confirm outgoing
pod deletion in step 2 before renaming. It then checks the target controller by name and ownership.
The Helm identity needs `list` on `deployments`, `statefulsets`, and `pods` in the
release namespace, plus `get` on `deployments` and `statefulsets` for the target lookup.
A live install, or an upgrade without an active, owned target controller, rejects
rendering while any workload pod with the release's selector labels still exists.
This includes terminating pods and pods created by older chart versions. An existing
target must use the same app name and release instance in its selector. An active
handoff Lease blocks installs. Paused operations check only the Lease. Offline
renders proceed when the lookups return empty results.

Confirm pod termination in step 2 using the outgoing names, especially if naming
values change or the target chart predates the guard. Direct `helm rollback`
across workload modes is unsupported because Helm replays stored manifests
without rendering templates. Use `scripts/handoff-rollback.sh` to enforce
quiescence and hold the Lease while Helm writes a rollback revision.

For the one-time migration of a governance StatefulSet from before 0.4.0, keep
the existing StatefulSet name and claim template name so the replacement can
mount the same PVC. If needed, set `governance.statefulSetNameOverride` to the
existing name, provided it meets the chart's StatefulSet name limits. Verify the
PVC retention policy is `Retain` (the Kubernetes default) before removing the
controller. Delete the StatefulSet with
`kubectl --context <context> -n <namespace> delete statefulset <release-fullname> --cascade=foreground`,
or use the pause in step 1 if the outgoing chart supports it. Wait for its pod to
terminate, confirm the PVC still exists with
`kubectl --context <context> -n <namespace> get pvc <claim-name>`, and run the
required preflight in step 2. Then run
`scripts/handoff-upgrade.sh --kube-context <context> <namespace> <release-name> <chart>`
with governance enabled and the workload unpaused. The new pod mounts the
existing PVC after the old writer has exited.

If a historical pre-rollback hook left the release in `pending-rollback`, use
`helm history --kube-context <context> -n <namespace> <release-name>` to identify
an existing paused revision. Disable any HPA and remove the outgoing workload
controller, checking PVC retention first for a StatefulSet. Wait for all of its
pods to terminate as in step 2. Then recover with
`scripts/handoff-rollback.sh --kube-context <context> <namespace> <release-name> <paused-revision> --no-hooks --wait`
and continue at step 3. If there is no paused revision, use the last known-good
revision of the same mode with the rollback script, then start the staged upgrade
at step 1. That recovery can restart the outgoing workload. After the release is
out of the pending state, adding `--cleanup-on-fail` to the upgrade command can
clean up newly created resources after an upgrade failure.

To retain an existing StatefulSet and its PVC identity, set
`governance.statefulSetNameOverride` to its exact name before upgrading if the
generated name would change. The override must be a DNS label of at most 52 characters.

Generated Service names include a hash when their workload name needs shortening or
normalization. To keep an existing Service name, set `service.data.nameOverride`,
`service.admin.nameOverride`, or `service.headless.nameOverride` to the full current
Service name, including its suffix. Set the headless override before upgrading an
existing StatefulSet when its Service name would change so its immutable
`spec.serviceName` retains the existing value.

For a durable plugin that accepts `config.store.settings.db_path`, point the database file
inside `governance.persistence.mountPath`. For example, use `/data` as the mount path
with `/data/busbar.db` as the database path. An empty mount path uses the directory of
`governance.dbPath` for compatibility. With an external ConfigMap, check the store path
against the mount path yourself.

busbar 1.6.0 has no top-level `governance:` config block (the binary refuses it). Governance is a
required `store:` (a config without one is refused) plus an admin-tokens identity provider
referenced from `auth.admin_auth`. The chart renders that shape for you.

`memory` is the one store compiled into the binary, so `governance.store.module` defaults to it:
keys, group usage, the audit log and runtime config mutations are **ephemeral** and reset on
restart even though a PVC is mounted. The chart therefore requires
`governance.acceptEphemeralMemory=true` whenever `governance.enabled=true` resolves to the
`memory` store. Every durable store is a signed **store** plugin built against the 1.6.0 SDK (a 1.5.x
store plugin no longer loads). To get durability, mount the signed store plugin into the pod
yourself, set `config.plugins.enabled: true` and `config.plugins.dir`, pin the archive's SHA-256 in
the base `config.plugins.fetch` entry, then set `governance.store.module`. The chart fails the
render if you name a non-`memory` module without `config.plugins.enabled`, because busbar would
otherwise refuse to boot.

## Examples

### Minimal (admin on loopback)

```yaml
dataTLS:
  acceptPlaintext: true  # isolated first boot
secrets:
  data:
    ANTHROPIC_KEY: sk-ant-...
    ADMIN_TOKEN_SHA256: "<sha256 hex of your admin token>"   # e.g. printf %s "$TOKEN" | sha256sum
config:
  identity-providers:
    admin-tokens:
      module: admin-tokens
      settings: { sha256: "${ADMIN_TOKEN_SHA256}" }
  auth:
    chain: [anonymous]        # explicit open relay (an empty chain is refused at boot); set a real chain before exposing the data plane
    role_bindings:
      anonymous:
        "*": { allowed_pools: [default] }
    admin_auth: [admin-tokens]
  providers:
    anthropic:
      api_key: { env: ANTHROPIC_KEY }
  pools:
    models:
      claude:
        provider: anthropic
    default:
      members:
        - model: claude       # `model:`, not the retired 1.4.x `target:`
```

### With governance

Governance requires the SHA-256 (64 lower-case hex) of your admin token, not the token itself (busbar 1.6 refuses the 1.5 `token:` form). Put the digest in `secrets.data` under the key named by
`governance.adminTokenEnv` (default `ADMIN_TOKEN_SHA256`); the chart wires
`identity-providers.admin-tokens` and `auth.admin_auth` for you. (`helm install` fails fast if it
is missing.)

```yaml
dataTLS:
  acceptPlaintext: true  # isolated first boot
governance:
  enabled: true
  acceptEphemeralMemory: true # required when using the ephemeral memory store
  store:
    module: memory            # see the note above about durable store plugins
  dbPath: /var/lib/busbar/governance.db
  persistence:
    size: 5Gi
    storageClass: fast-ssd
secrets:
  data:
    ANTHROPIC_KEY: sk-ant-...
    ADMIN_TOKEN_SHA256: "<sha256 hex of your admin token>"
config:
  auth:
    chain: [anonymous]
    role_bindings:
      anonymous:
        "*": { allowed_pools: [default] }
  providers:
    anthropic:
      api_key: { env: ANTHROPIC_KEY }
  pools:
    models:
      claude:
        provider: anthropic
    default:
      members:
        - model: claude
```

### With ingress (data plane)

```yaml
ingress:
  enabled: true
  className: nginx
  hosts:
    - host: gw.example.com
      paths:
        - path: /
          pathType: Prefix
  tls:
    - secretName: gw-tls
      hosts:
        - gw.example.com
```

### With admin mTLS (cert-manager)

```yaml
service:
  admin:
    enabled: true
adminTLS:
  enabled: true
  certManager:
    enabled: true
    issuerRef:
      name: busbar-ca
      kind: ClusterIssuer
  clientCASecret: busbar-admin-client-ca   # trust-bundle-only Secret with ca.crt
networkPolicy:
  enabled: true
  admin:
    allowedNamespaces:
      - platform-ops
```

## Values

| Key | Description | Default |
|---|---|---|
| `image.repository` | Image repository | `getbusbar/busbar` |
| `image.tag` | Image tag (falls back to `.Chart.AppVersion`) | `""` |
| `image.digest` | Optional OCI image digest (`sha256:...` or `@sha256:...`) pinned instead of tag | `""` |
| `image.pullPolicy` | Image pull policy | `IfNotPresent` |
| `test.image.repository` | Test pod image repository (override for air-gapped registries) | `curlimages/curl` |
| `test.image.tag` | Test pod image tag | `8.11.0` |
| `test.image.digest` | Optional OCI digest (`sha256:...`) for the test pod image | `""` |
| `test.image.pullPolicy` | Test pod image pull policy | `IfNotPresent` |
| `imagePullSecrets` | Pull secrets for private registries | `[]` |
| `nameOverride` | Override the chart name | `""` |
| `fullnameOverride` | Override the full resource name | `""` |
| `replicaCount` | Replicas (stateless mode) | `1` |
| `strategy` | Deployment update strategy. `Recreate` keeps two busbar versions off the same store during an upgrade; set `type: RollingUpdate` only if both versions may share it | `{type: Recreate}` |
| `serviceAccount.create` | Create a ServiceAccount | `true` |
| `serviceAccount.name` | ServiceAccount name | `""` |
| `serviceAccount.annotations` | ServiceAccount annotations | `{}` |
| `podAnnotations` | Pod annotations | `{}` |
| `podSecurityContext` | Pod security context | hardened (non-root, RuntimeDefault) |
| `securityContext` | Container security context | hardened (RO rootfs, drop ALL) |
| `resources` | Resource requests/limits | see values.yaml |
| `terminationGracePeriodSeconds` | Pod graceful termination period in seconds for draining in-flight streams | `60` |
| `preStopSleepSeconds` | PreStop native sleep duration in seconds on Kubernetes >= 1.30 (must be `< terminationGracePeriodSeconds`) | `5` |
| `tmpVolume.sizeLimit` | Size limit on the writable `/tmp` `emptyDir` volume | `256Mi` |
| `startupProbe.periodSeconds` | Startup probe check interval in seconds | `10` |
| `startupProbe.timeoutSeconds` | Startup probe request timeout in seconds | `1` |
| `startupProbe.conditionalRecordsPlanes` | Number of planes using conditional record loading (expands startup budget; default 7 gives a 935 s startup budget) | `7` |
| `startupProbe.extraBudgetSeconds` | Additional startup probe budget in seconds | `0` |
| `nodeSelector` | Node selector | `{}` |
| `tolerations` | Tolerations | `[]` |
| `affinity` | Affinity | `{}` |
| `topologySpreadConstraints` | Topology spread constraints across zones or nodes | `[]` |
| `extraVolumes` | Additional pod volumes (e.g. signed 1.6.0 plugins or writable `plugins.fetch` cache) | `[]` |
| `extraVolumeMounts` | Additional mounts on the `busbar` container (paired with `extraVolumes`) | `[]` |
| `config` | **Required.** Structured map rendered to `config.yaml` (chart manages `config_version`, `listen`, `admin_listen`, `tls`, and `admin_tls` when `adminTLS.enabled`; setting a managed key here fails the render) | `{}` (fails the render) |
| `configMutability.mode` | `locked` / `none` (see [Config mutability](#config-mutability)) | `locked` |
| `providersCatalog` | Optional map rendered to `providers.yaml` (else the image's catalog is used) | `{}` |
| `existingConfigMap` | Use an existing ConfigMap instead of rendering config | `""` |
| `existingConfigMapHasProviders` | Mount the existing ConfigMap's `providers.yaml` key; nonempty `providersCatalog` also selects this key for compatibility | `false` |
| `secrets.create` | Create a Secret from `secrets.data` | `true` |
| `secrets.existingSecret` | Use an existing Secret | `""` |
| `secrets.mountMode` | How the Secret is delivered: `env` (`envFrom`), `file` (read-only `0400` volume), or `both` | `env` |
| `secrets.mountPath` | Directory for file-mounted Secrets when `secrets.mountMode` is `file` or `both` | `/etc/busbar/secrets` |
| `secrets.items` | Optional Secret key-to-path projections when `secrets.mountMode` is `file` or `both` | `[]` |
| `secrets.data` | Key/value secret data injected into the pod (rendered as base64 `data:`; keys dropped in the one-time upgrade off an older `stringData` release need one manual removal from the live Secret) | `{}` |
| `governance.enabled` | Enable governance (StatefulSet + PVC, replicas=1) | `false` |
| `governance.acceptEphemeralMemory` | Explicitly accept ephemeral `memory` store state when `governance.enabled=true` | `false` |
| `governance.adminTokenEnv` | Secret key holding the 64-character lowercase SHA-256 hex digest of the admin token | `ADMIN_TOKEN_SHA256` |
| `governance.store.module` | `store:` module. Non-`memory` needs a signed store plugin you supply | `memory` |
| `governance.dbPath` | Governance DB path (`store.settings.db_path`, non-`memory` only) | `/var/lib/busbar/governance.db` |
| `governance.workloadPaused` | Remove workload controllers during a staged handoff | `false` |
| `governance.handoffHolder` | Lease holder identity injected by `handoff-upgrade.sh` during a staged mode handoff | `""` |
| `governance.statefulSetNameOverride` | Preserve an existing StatefulSet name and PVC identity | `""` |
| `governance.persistence.mountPath` | PVC mount path, defaults to the directory of `governance.dbPath` | `""` |
| `governance.persistence.size` | Governance PVC size | `1Gi` |
| `governance.persistence.storageClass` | Governance PVC storage class | `""` |
| `governance.persistence.accessMode` | Governance PVC access mode | `ReadWriteOnce` |
| `service.data.type` | Data Service type | `ClusterIP` |
| `service.data.port` | Data Service port | `8080` |
| `service.data.annotations` | Data Service annotations | `{}` |
| `service.admin.enabled` | Expose the admin plane via a Service | `false` |
| `service.admin.type` | Admin Service type | `ClusterIP` |
| `service.admin.port` | Admin Service port | `8081` |
| `adminTLS.enabled` | Terminate mTLS on the admin listener | `false` |
| `adminTLS.certManager.enabled` | Issue the admin cert via cert-manager | `false` |
| `adminTLS.certManager.issuerRef.name` | cert-manager issuer name | `""` |
| `adminTLS.certManager.issuerRef.kind` | cert-manager issuer kind | `Issuer` |
| `adminTLS.existingSecret` | Existing admin server cert Secret | `""` |
| `adminTLS.clientCASecret` | Trust-bundle-only Secret for an exposed admin listener. Only `ca.crt` is mounted | `""` |
| `dataTLS.enabled` | Terminate TLS on the data listener | `false` |
| `dataTLS.existingSecret` | Existing data TLS cert Secret | `""` |
| `ingress.enabled` | Create a data-plane Ingress | `false` |
| `ingress.className` | IngressClass name | `""` |
| `ingress.annotations` | Ingress annotations | `{}` |
| `ingress.hosts` | Ingress hosts | `[]` |
| `ingress.tls` | Ingress TLS config | `[]` |
| `ingress.acceptPlaintext` | Explicitly allow plaintext HTTP on the Ingress (independent of `dataTLS.acceptPlaintext`) | `false` |
| `networkPolicy.enabled` | Create a NetworkPolicy | `false` |
| `networkPolicy.admin.allowedNamespaces` | Namespaces allowed to reach the admin plane | `[]` |
| `networkPolicy.data.ingressFrom` | Optional `NetworkPolicyPeer` list restricting data-plane (port 8080) ingress sources | `[]` |
| `networkPolicy.egress.enabled` | Enforce egress policy (`Egress` in `policyTypes`; empty `rules` denies all egress) | `false` |
| `networkPolicy.egress.rules` | Optional `NetworkPolicyEgressRule` list when `networkPolicy.egress.enabled=true` | `[]` |
| `autoscaling.enabled` | Enable an HPA (data Deployment only) | `false` |
| `autoscaling.minReplicas` | HPA min replicas | `1` |
| `autoscaling.maxReplicas` | HPA max replicas | `5` |
| `autoscaling.targetCPUUtilizationPercentage` | HPA target CPU | `80` |
| `podDisruptionBudget.enabled` | Create a PodDisruptionBudget | `false` |
| `podDisruptionBudget.minAvailable` | PDB minAvailable | `1` |
| `reloadOnConfigChange` | Roll pods when the chart-rendered ConfigMap/Secret changes (checksum) | `true` |
| `tlsReloader.stakater.enabled` | Add `secret.reloader.stakater.com/reload` annotation listing active TLS Secrets on Deployment/StatefulSet | `false` |
| `tlsReloader.rolloutTrigger` | Optional opaque token rendered as `busbar.dev/tls-rollout` pod annotation to trigger rollout on TLS rotation | `""` |
