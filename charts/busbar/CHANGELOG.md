# Changelog

## 0.4.0

- **Deployment upgrades stop the old pods first.** The Deployment now renders `strategy.type: Recreate` by default (new `strategy` value). With no strategy Kubernetes used `RollingUpdate`, which ran the old and new busbar versions (e.g. 1.5.5 and 1.6.0) against the same store during `helm upgrade`. Upgrades now have a short outage while the old pods stop; set `strategy.type: RollingUpdate` to opt back in when both versions may share the store.

- **Store-plugin boot guard covers every mode.** A non-memory `config.store.module` without `config.plugins.enabled: true` now fails the render in Deployment mode too (and in governance mode when `config.store` is set), instead of rendering a config busbar 1.6.0 exits 1 on. Previously only `governance.store.module` was checked.

- **preStop sleep only on Kubernetes 1.30+.** `lifecycle.preStop.sleep` (PodLifecycleSleepAction) is on by default only from 1.30, and older API servers reject the resulting handler-less preStop. The chart now renders the hook only when the cluster reports 1.30 or later.

- **Handoff checks match this chart's workloads only.** The live-render handoff guard and `scripts/handoff-preflight.sh` now require `app.kubernetes.io/name` to equal the chart name, so a sibling subchart in the same umbrella release no longer blocks upgrades. `handoff-preflight.sh` takes `--name <nameOverride>` for renamed charts.

- **The packaged chart carries its LICENSE.** `helm package` includes `charts/busbar/LICENSE` (Apache-2.0), so the .tgz a user downloads states the terms the chart is distributed under. The chart holds no third-party code; the image it deploys carries the engine's NOTICE and THIRD-PARTY-LICENSES under /licenses.

- **Config shapes 1.6 accepts.** 1.6 refuses a non-loopback data listener without TLS unless the operator accepts the plaintext in writing (BUSBAR-3172), and the chart does not write that acceptance by default. **BREAKING:** an install now needs one of `dataTLS.enabled=true` with `dataTLS.existingSecret`, or `dataTLS.acceptPlaintext=true` (renders `listen_insecure_transport`, reason in `dataTLS.plaintextReason`), or your own `config.listen_insecure_transport`; with none the render fails naming both values. README, values comments, help text and CI fixtures put `models` under `pools:` (a root `models:` is refused in 1.6).

- **Auth chain in examples and fixtures.** busbar 1.6 refuses an empty `auth.chain` at boot; the README, values comments, empty-config help text and CI fixtures now use the explicit open relay `chain: [anonymous]` with `role_bindings.anonymous`. The chart itself never rendered a chain, so rendered output is unchanged.

- **Config format and admin token (busbar 1.6).** config.yaml now starts with `config_version: 1`, without which 1.6 treats the read-only ConfigMap as a 1.5 file and refuses to boot. With `governance.enabled` the chart renders the 1.6 operator credential, `identity-providers.admin-tokens.settings.sha256: "${<governance.adminTokenEnv>}"`, instead of the refused 1.5 `token:` form. **BREAKING:** `governance.adminTokenEnv` now defaults to `ADMIN_TOKEN_SHA256` and the Secret key must hold the SHA-256 (64 lower-case hex) of the admin token, not the token. Upgrade step: before `helm upgrade`, replace the Secret value that held the token in `BUSBAR_ADMIN_TOKEN` with its digest under `ADMIN_TOKEN_SHA256` (`printf %s "$TOKEN" | sha256sum`), or keep your key name and set `governance.adminTokenEnv` to it; the token itself is what clients keep sending. The chart now renders `Secret.data` instead of write-only `stringData` so removed keys are deleted on future upgrades; keys dropped in the same upgrade that moves off `stringData` (such as `BUSBAR_ADMIN_TOKEN` or a removed provider key) need one manual removal from the live Secret. `config.config_version` is chart-managed.

- **Startup probe and `/readyz` readiness.** A `startupProbe` on `/livez` (HTTPS with `dataTLS`) is sized from `startupProbe.conditionalRecordsPlanes` (default 7), `extraBudgetSeconds` and `periodSeconds` to cover the engine's 200 + 105 x P second first-start budget (default 94 x 10 s = 940 s), so a replica waiting on a shared store's first start or a 1.5.5 upgrade boot is no longer killed by liveness after about 35 s. Readiness now probes `/readyz`.

- **Default memory limit raised from 256Mi to 1Gi** on the Deployment and the governance StatefulSet, to leave room for the engine's in-RAM audit buffer. A `resources.limits.memory` you set still wins.

- **BREAKING: `configMutability.mode=overlay` and `configMutability.overlayFile` removed.** busbar 1.6 refuses `config.overlay` (config lives in config.yaml and the Store). The chart now fails the render for `mode: overlay` (the schema enum rejects it) and for a user-set `config.config.overlay`. For admin-API config mutation use `configMutability.mode=none` with `config.config.locked: false`. `ci/overlay-values.yaml` is replaced by `ci/mutable-values.yaml`; values.yaml, NOTES and READMEs describe 1.6.

- **Governance StatefulSet upgrades no longer fail on every chart release.** The
  `volumeClaimTemplates` carried the chart-version and appVersion labels, and that field is
  immutable, so `helm upgrade` to any newer chart was rejected. They now carry only the stable
  selector labels. For the one-time migration from before 0.4.0, confirm the PVC
  retention policy is `Retain` and keep the StatefulSet and claim template names.
  Run `kubectl --context <context> -n <namespace> delete statefulset <release-fullname> --cascade=foreground`
  or pause with `governance.workloadPaused=true` if the outgoing chart supports it.
  Wait for the pod to terminate and confirm the PVC remains with
  `kubectl --context <context> -n <namespace> get pvc <claim-name>`. Run
  `scripts/handoff-upgrade.sh --kube-context <context> <namespace> <release-name> <chart>`
  with governance enabled and unpaused. The replacement mounts the existing PVC
  after the old writer exits.
- **Cross-mode reversions require a quiescence preflight.** After removing the
  old workload, run
  `scripts/handoff-rollback.sh --kube-context <context> <namespace> <release-name> <revision>`.
  Both handoff scripts hold the `handoff-<release>` Lease through preflight and
  the Helm command. Direct `helm rollback` across
  workload modes is unsupported because Helm replays stored manifests without
  rendering templates.
  Use the same context for all migration and recovery commands. Pass
  `--context <context>` to every `kubectl` command and `--kube-context <context>`
  to the handoff scripts and Helm. With a
  custom kubeconfig, pass `--kubeconfig <path>` with the same path to every command.
- The governance StatefulSet name is capped at 52 characters, so the controller's
  `controller-revision-hash` pod label fits in 63. Longer names previously rendered but never
  created a pod.
- With governance enabled, a `governance.dbPath` that is relative, sits at `/`, or whose
  directory is `/etc`, `/tmp` or under `/etc/busbar` now fails the render. The PVC mounts at that
  directory, so these previously rendered a pod the API server rejects (duplicate or invalid
  mountPath) or shadowed the image's `/etc/busbar` files.
- The values schema types `config.config`, `config.auth`, `config.identity-providers` and
  `config.plugins` as maps (or null), so a scalar or list there gets a schema error naming the key instead
  of a template type error.
- `config.tls` is always chart-managed (use `dataTLS`); set alone it left the probes and the
  helm test speaking HTTP to an HTTPS listener.
- A missing governance admin token key now gets the detailed error naming the key, and
  `config: null` gets the "config is REQUIRED" message instead of a template type error.
- `autoscaling.targetCPUUtilizationPercentage` accepts values above 100 (it is a percentage of
  the CPU request).
- The helm test pod no longer carries the workload selector labels, so the HPA (which selects
  pods through the Deployment selector) no longer counts the request-less curl pod and stalls
  CPU autoscaling while a test pod exists. It is labelled `app.kubernetes.io/component: test`.
- `checksum/config` and `checksum/secret` hash only the rendered data, so a chart or appVersion
  bump with unchanged config no longer rolls the pods. The checksum format changes once, so the
  upgrade to this chart rolls them one last time.
- NOTES no longer tell a `config.store` user to set `governance.store.module`.
- NOTES no longer fail when `configMutability` is null (they apply the same `locked` default as
  the ConfigMap), and use `curl -k` for the health hints when the data listener terminates TLS.
- NOTES report the effective store module and config lock when they come from `config` or an
  `existingConfigMap`.
- `bump_chart.py` exits 2 (not 1, "not newer") for malformed versions and warns when it cannot
  rewrite the Artifact Hub image annotation.
  A mode flag with the wrong argument count prints usage (exit 2) instead of a traceback, and a
  version argument whose numeric part is too long for Python's int is reported as malformed (exit 2) instead of crashing.

## 0.3.1

- Empty admin namespace allowlists now deny admin ingress instead of allowing every source.
- Governance adds its admin identity provider beside existing data providers and validates only chart-generated credentials and stores.
- Reject duplicate chart-managed listener/TLS config and missing data TLS Secrets at render time.
- Existing ConfigMaps can explicitly supply a provider catalog with `existingConfigMapHasProviders: true`.
- Service names reserve space for suffixes without renaming workloads.
- Correct admin access and ConfigMap reload instructions.
- Release automation respects SemVer prerelease precedence, rejects malformed versions and surfaces upstream API failures.
- Health-test pods no longer receive an unused Kubernetes API credential.
- Run chart regression and release-script tests in CI.

## 0.3.0

- **appVersion 1.6.0.**
- **BREAKING: `adminInsecure` is removed.** busbar 1.6.0 refuses `admin_insecure`, so the chart no
  longer renders it. Exposing the admin plane (`service.admin.enabled=true`) now requires
  `adminTLS.enabled=true`; the render fails otherwise. A values file that still sets `adminInsecure`
  gets no waiver.
- `helm unittest` suite (`charts/busbar/tests`) asserts the secure defaults: non-root, uid/gid
  65532, `readOnlyRootFilesystem`, no privilege escalation, `drop: [ALL]`, and that
  `admin_insecure` is never rendered.
- `adminTLS.enabled=true` with neither `adminTLS.certManager.enabled` nor `adminTLS.existingSecret`
  now fails the render instead of producing a pod that mounts a Secret named `""` and never
  starts. A second unittest suite pins the admin TLS wiring: loopback by default with no cert,
  the cert-manager `Certificate` writes the Secret the pod mounts, and an exposed admin plane
  always gets a `client_ca`.
- The `ci/*-values.yaml` install tests pin `image.tag` to a published 1.6.0 pre-release build,
  because `getbusbar/busbar:1.6.0` is not on Docker Hub until busbar 1.6.0 ships.

## 0.2.8

Chart 0.2.7 / appVersion 1.5.3 could not boot by any documented route. Three defects, all
reproduced by running `getbusbar/busbar:1.5.3` with the chart's own rendered config mounted
read-only at the chart's mount path as the chart's uid (65532), plus a fourth found on the way.

- **The chart now manages `config.locked` / `config.overlay` (`configMutability`).** busbar 1.5.3
  refuses to boot a mutable config (`config.locked: false`, its default) whose overlay backend is
  not writable, and that backend defaults to `busbar-overlay.json` next to the resolved
  `config.yaml`, i.e. `/etc/busbar/busbar-overlay.json` - a read-only ConfigMap subPath mount under
  `readOnlyRootFilesystem: true`. Every install, including a correct one, died with
  `[error] config is mutable (config.locked: false) but the overlay backend ... is not writable`.
  New `configMutability.mode` defaults to **`locked`**: a Helm release is a GitOps deployment, the
  ConfigMap is the source of truth, and locked is the only mode that behaves correctly at
  `replicaCount > 1`. `mode: overlay` re-enables admin-API config mutation against the chart's
  writable `/tmp` emptyDir, with the ephemerality and replica-divergence tradeoff spelled out in
  `values.yaml` and the README. `mode: none` hands the keys back to you. `.Values.config.config`
  always wins over the chart's value.
- **`config` is now required, and an empty one fails the render.** `helm install my-busbar
  busbar/busbar` with no values rendered a two-line listener stub that busbar rejects with
  `[error] config.yaml: invalid YAML: missing field 'providers'`, while both READMEs claimed the
  defaults "always boot". There is no honest bootable zero-config default for a gateway that
  proxies upstream providers, so the chart fails fast with the minimal 1.5.x config inline in the
  error, and both READMEs were corrected.
- **Every config example is now busbar 1.5.x syntax.** The chart README's "Minimal" example was a
  1.x config that 1.5.3 hard-rejects (`auth.client_tokens:`, `providers.openai.api_key_env:`).
  Both READMEs, the `values.yaml` comments and all `ci/` fixtures now use secret references
  (`api_key: { env: VAR }`), an `identity-providers` admin-tokens definition referenced by name
  from `auth.admin_auth`, and pool members keyed on `model:` rather than the retired `target:`.
- **`governance.enabled=true` no longer renders a config busbar refuses to boot.** It emitted a
  top-level `governance:` block, which 1.5.3 flags as a 1.x marker
  (`governance: block (dissolved into store / rate_card / per_request_fee / groups / advanced /
  auth)`). It now renders `identity-providers.admin-tokens` + `auth.admin_auth: [admin-tokens]` +
  `store:`. New `governance.store.module` defaults to `memory` because every durable store in
  1.5.x is a signed store plugin and the 1.5.3 image ships none; naming another module without
  wiring `config.plugins` fails the render with the exact error busbar would have printed.
- **`adminTLS`/`dataTLS` now emit 1.5.x secret references.** Caught by `ct install` on a real kind
  cluster: the chart still rendered the 1.4.x plaintext path fields, so every TLS-enabled install
  died with `[error] config.yaml: invalid YAML: admin_tls: unknown field 'cert_file', expected one
  of 'cert', 'key', 'client_ca'`. `cert_file`/`key_file`/`client_ca_file` are now
  `cert: { file: ... }` / `key: { file: ... }` / `client_ca: { file: ... }`.
- Added `ci/overlay-values.yaml` so `configMutability.mode=overlay` is covered by `ct install`.
- The bundled `helm test` now retries. It could fire before the data Service endpoint had
  propagated and fail instantly with `curl: (7) ... Could not connect to server`, reporting a
  healthy gateway as broken.

`appVersion` stays at `1.5.3`.

## 0.2.3

Fixes an Artifact Hub scan failure (`image not found (package busbar:0.2.2)`) and a real
ImagePullBackOff for anyone installing the chart with defaults: `appVersion`/the default image
tag pointed at `1.5.0`, which has never been tagged or published — `getbusbar/busbar:1.5.0` does
not exist on Docker Hub.

- **Reverts the `1.5.0` look-ahead bump from 0.2.0/0.2.2.** `appVersion` (and the default
  `image.tag`) go back to **`1.4.1`**, the real latest published release (verified against
  Docker Hub: `getbusbar/busbar:1.4.1` resolves and matches `:latest`).
- **Reverts the config-syntax rewrite from 0.2.0** (`configmap.yaml`, `_helpers.tpl`, the `ci/`
  value fixtures, `values.yaml`/`README.md` wording) back to the syntax the real `1.4.1` binary
  actually understands: `api_key_env`, `tls`/`admin_tls` `*_file` plaintext fields, and
  `governance.admin_token`. The `1.5.0` secret-reference syntax (`api_key: { env }`, `cert: {
  file }`, `auth.admin_auth`) does not exist in any published busbar release yet (confirmed
  against the `1.4.1` source) — shipping it as the chart default would have swapped an
  ImagePullBackOff for a config-parse boot failure instead of fixing anything.
- The `bump-chart` workflow's "never move `appVersion` backward" guard (added in 0.2.2) is
  unchanged and is still correct in general — the bug was a *manual* look-ahead bump to an
  unreleased version, not the automation. Going forward, don't hand-bump `appVersion`/the image
  annotation ahead of a tag that's actually published and pullable; let `bump-chart` track real
  releases.

## 0.2.0

busbar 1.5.0 config redesign — this chart now emits 1.5.0 config syntax:

- `appVersion` bumped to `1.5.0`; a fresh `helm install` with no `image.tag` override now
  pulls `getbusbar/busbar:1.5.0`.
- `tls.cert_file`/`key_file` and `admin_tls.cert_file`/`key_file`/`client_ca_file` →
  `cert: { file }` / `key: { file }` / `client_ca: { file }` secret references (1.5.0
  removed the plaintext path fields).
- `governance.enabled` now wires `auth.admin_auth: [admin-tokens: {token: {env:
  <adminTokenEnv>}}]` instead of the removed `governance.admin_token`. **Caveat:** 1.5.0
  moved durable key/usage storage behind a signed store plugin
  (`busbar-store-sqlite`) loaded via `plugins.dir`; this chart does not yet fetch/mount
  that plugin, so `governance.enabled` currently gives you the admin token + the
  StatefulSet/PVC scaffold, but admin/key state is still in-memory (ephemeral) until
  plugin support is added. Tracked as follow-up work.
- Added `.github/workflows/bump-chart.yml`, mirroring `homebrew-busbar`'s bump-formula
  workflow: polls `GetBusbar/busbar` releases daily (+ on-demand / `repository_dispatch`)
  and auto-bumps `appVersion` + the chart `version`.

## 0.1.3

- Releases now carry a **Sigstore build-provenance attestation** on the chart `.tgz`,
  verifiable with `gh attestation verify busbar-<version>.tgz --repo GetBusbar/helm-charts`.
- Listed on [Artifact Hub](https://artifacthub.io/packages/search?repo=busbar-helm-charts).

## 0.1.2

Found by testing the admin-mTLS path on a live (cert-manager) cluster:

- **`adminTLS.enabled` now yields real mTLS.** busbar's boot-guard requires a client CA
  (`client_ca_file`) on a network-exposed admin listener, not just a server cert — a
  server-cert-only config crash-looped. The chart now wires `client_ca_file` from the
  `ca.crt` that cert-manager writes into the server-cert Secret (clients present certs
  signed by the same issuing CA), so `adminTLS.certManager.enabled=true` works out of the
  box. An explicit `clientCASecret` still takes precedence.
- **New guard:** `adminTLS.enabled` with an `existingSecret` but no `clientCASecret` (where
  the chart can't derive a CA) now fails `helm install` with guidance instead of
  crash-looping the pod.

## 0.1.1

Fixes found by deploying the chart to a live (kind) cluster — none were catchable by
`helm lint`/`helm template`:

- **Config mount no longer shadows the image's provider catalog.** The ConfigMap was
  mounted over the whole `/etc/busbar` directory, hiding the built-in
  `/etc/busbar/providers.yaml` and crash-looping the pod. Now `config.yaml` (and
  `providers.yaml` only when `providersCatalog` is set) mount as individual files via
  `subPath`.
- **Governance now wires an admin token.** busbar refuses to boot with governance
  enabled but no `admin_token`. The chart renders `governance.admin_token: ${<env>}`
  from the new `governance.adminTokenEnv` (default `BUSBAR_ADMIN_TOKEN`), and a
  render-time guard fails `helm install` fast if the token isn't provided.
- **Governance keeps a normal data Service.** The data (traffic) Service is no longer
  made headless for the StatefulSet — a separate headless Service provides stable pod
  identity. This keeps the traffic-plane cluster VIP and lets a release switch
  governance on/off without hitting Service `clusterIP` immutability.

## 0.1.0

Initial release of the busbar Helm chart.

- Deployment (stateless) or StatefulSet + PVC (governance / single-writer SQLite).
- The two Services busbar needs: public data plane (`:8080`) and a separate,
  loopback-by-default admin plane (`:8081`) with a render-time boot-guard.
- ConfigMap + `${VAR}`-injected Secret, cert-manager admin mTLS, NetworkPolicy,
  HPA (data only), PDB, Ingress. Hardened pod securityContext.
