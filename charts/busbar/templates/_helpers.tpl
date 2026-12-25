{{/*
Expand the name of the chart.
*/}}
{{- define "busbar.name" -}}
{{- regexReplaceAll "[-._]+$" (default .Chart.Name .Values.nameOverride | trunc 63) "" }}
{{- end }}

{{/*
Create a default fully qualified app name.
Truncated at 63 chars because some Kubernetes name fields are limited.
*/}}
{{- define "busbar.fullnameUntruncated" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name }}
{{- end }}
{{- end }}
{{- end }}

{{- define "busbar.fullname" -}}
{{- regexReplaceAll "[-._]+$" (include "busbar.fullnameUntruncated" . | trunc 63) "" -}}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "busbar.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "busbar.labels" -}}
helm.sh/chart: {{ include "busbar.chart" . | quote }}
{{ include "busbar.selectorLabels" . }}
{{- if .Chart.AppVersion }}
{{- $label := regexReplaceAll "[^A-Za-z0-9_.-]" .Chart.AppVersion "_" | trunc 63 | trimAll "_.-" -}}
{{- if $label }}
app.kubernetes.io/version: {{ $label | quote }}
{{- end }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service | quote }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "busbar.selectorLabels" -}}
app.kubernetes.io/name: {{ include "busbar.name" . | quote }}
app.kubernetes.io/instance: {{ .Release.Name | quote }}
{{- end }}

{{/*
Create the name of the service account to use.
*/}}
{{- define "busbar.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "busbar.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
The image reference, with optional digest pinning and tag falling back to appVersion.
*/}}
{{- define "busbar.image" -}}
{{- $digest := trimPrefix "@" (.Values.image.digest | default "") -}}
{{- if $digest -}}
{{- if .Values.image.tag -}}
{{- printf "%s:%s@%s" .Values.image.repository .Values.image.tag $digest -}}
{{- else -}}
{{- printf "%s@%s" .Values.image.repository $digest -}}
{{- end -}}
{{- else -}}
{{- $tag := default .Chart.AppVersion .Values.image.tag -}}
{{- printf "%s:%s" .Values.image.repository $tag -}}
{{- end -}}
{{- end }}

{{/*
The helm-test pod image reference, configurable for air-gapped registries with optional digest pinning.
*/}}
{{- define "busbar.testImage" -}}
{{- $img := (.Values.test | default dict).image | default dict -}}
{{- $repo := $img.repository | default "curlimages/curl" -}}
{{- $digest := trimPrefix "@" ($img.digest | default "") -}}
{{- if $digest -}}
{{- if $img.tag -}}
{{- printf "%s:%s@%s" $repo $img.tag $digest -}}
{{- else -}}
{{- printf "%s@%s" $repo $digest -}}
{{- end -}}
{{- else -}}
{{- $tag := default "8.11.0" $img.tag -}}
{{- printf "%s:%s" $repo $tag -}}
{{- end -}}
{{- end }}

{{/*
Comma-separated list of active TLS Secret names mounted by the workload, for
Stakater Reloader (`secret.reloader.stakater.com/reload`) annotations.
*/}}
{{- define "busbar.tlsSecretNames" -}}
{{- $names := list -}}
{{- if .Values.adminTLS.enabled -}}
  {{- if .Values.adminTLS.certManager.enabled -}}
    {{- $names = append $names (include "busbar.adminCertificateSecretName" .) -}}
  {{- else if .Values.adminTLS.existingSecret -}}
    {{- $names = append $names .Values.adminTLS.existingSecret -}}
  {{- end -}}
  {{- if .Values.adminTLS.clientCASecret -}}
    {{- $names = append $names .Values.adminTLS.clientCASecret -}}
  {{- end -}}
{{- end -}}
{{- if and .Values.dataTLS.enabled .Values.dataTLS.existingSecret -}}
  {{- $names = append $names .Values.dataTLS.existingSecret -}}
{{- end -}}
{{- $names | uniq | join "," -}}
{{- end }}

{{/*
The admin_listen bind address. Loopback by default (never exposed); when the
admin Service is enabled we bind 0.0.0.0 so it is reachable in-cluster.
*/}}
{{- define "busbar.adminListen" -}}
{{- if (.Values.service.admin | default dict).enabled -}}
0.0.0.0:8081
{{- else -}}
127.0.0.1:8081
{{- end -}}
{{- end }}

{{/*
Boot-guard enforcement: by default a non-loopback admin_listen refuses to boot
unless it requires mTLS (adminTLS). While the busbar 1.6.0 engine accepts
`admin_require_mtls: false`, this chart intentionally blocks disabling admin mTLS
so an exposed admin listener always requires mTLS. Fail the render early with a
clear message so the user never ships an un-bootable or unauthenticated deployment.
*/}}
{{- define "busbar.validateAdmin" -}}
{{- /* The admin server cert has exactly one source: cert-manager or an operator-named
       Secret. Without either the pod would mount a Secret named "" and never start. */}}
{{- if and .Values.adminTLS.enabled (not .Values.adminTLS.certManager.enabled) (not .Values.adminTLS.existingSecret) -}}
{{ fail "\n\nadminTLS.enabled=true needs a server certificate, but neither adminTLS.certManager.enabled nor adminTLS.existingSecret is set.\n\nFix one of:\n  --set adminTLS.certManager.enabled=true --set adminTLS.certManager.issuerRef.name=<issuer>\n  --set adminTLS.existingSecret=<secret with tls.crt/tls.key>\n" }}
{{- end -}}
{{- if (.Values.service.admin | default dict).enabled -}}
{{- if not .Values.adminTLS.enabled -}}
{{ fail "\n\nservice.admin.enabled=true exposes the admin plane on a non-loopback address (0.0.0.0:8081), which busbar's boot-guard REFUSES TO BOOT by default unless the admin listener requires mTLS (this chart does not allow disabling admin mTLS via admin_require_mtls: false).\n\nFix:\n  --set adminTLS.enabled=true    (mTLS via cert-manager or an existing cert + client CA)\n\nOr leave service.admin.enabled=false (default) to keep the admin plane on loopback.\n" }}
{{- end -}}
{{- if not .Values.adminTLS.clientCASecret -}}
{{ fail "exposed admin mTLS requires adminTLS.clientCASecret (a Secret containing the client CA bundle as ca.crt)" }}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Governance boot-guard: busbar gates the admin plane on an admin token, which the
chart wires as identity-providers.admin-tokens -> auth.admin_auth, sourcing the
token SHA-256 (settings.sha256) from ${<adminTokenEnv>}. That env var must therefore be supplied. When the
chart renders the Secret (secrets.create) we can check it here and fail fast;
with an existingSecret we can't introspect, so we trust the operator.

Also keeps a known store database inside the governance PVC mount. The store-plugin
boot-guard lives in busbar.validateStorePlugins so it covers every workload mode.
*/}}
{{- define "busbar.validateGovernance" -}}
{{- if .Values.governance.enabled -}}
{{- $cfg := .Values.config | default dict -}}
{{- $auth := $cfg.auth | default dict -}}
{{- $providers := index $cfg "identity-providers" | default dict -}}
{{- if and (not .Values.existingConfigMap) (not (hasKey $auth "admin_auth")) (not (hasKey $providers "admin-tokens")) -}}
{{- $secretMode := .Values.secrets.mountMode | default "env" -}}
{{- if eq $secretMode "file" -}}
{{- fail "governance.enabled=true auto-wires admin-tokens with an environment variable (${ADMIN_TOKEN_SHA256}), which is incompatible with secrets.mountMode=file; use secrets.mountMode=both or configure config.identity-providers.admin-tokens and config.auth.admin_auth explicitly" -}}
{{- end -}}
{{- if not .Values.secrets.existingSecret -}}
{{- if not .Values.secrets.create -}}
{{- fail "governance admin token requires secrets.create=true or secrets.existingSecret" -}}
{{- end -}}
{{- if not (hasKey (default dict .Values.secrets.data) .Values.governance.adminTokenEnv) -}}
{{ fail (printf "\n\ngovernance.enabled=true requires the admin token SHA-256, but secrets.data has no %q key. busbar refuses to gate its admin plane without one.\n\nFix: add the token to the Secret, e.g.\n  --set secrets.data.%s=<sha256-hex-of-a-long-random-token>\nor set governance.adminTokenEnv to a key you already provide (or use an existingSecret that contains it).\n" .Values.governance.adminTokenEnv .Values.governance.adminTokenEnv) }}
{{- end -}}
{{- if not (index (default dict .Values.secrets.data) .Values.governance.adminTokenEnv) -}}
{{- fail "governance admin token must be non-empty in secrets.data (or use secrets.existingSecret)" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $mount := include "busbar.governanceMountPath" . -}}
{{- if or (not (isAbs $mount)) (has $mount (list "/" "/etc" "/tmp" "/etc/busbar")) (hasPrefix "/etc/busbar/" $mount) (hasPrefix "/tmp/" $mount) -}}
{{- fail (printf "governance.persistence.mountPath (defaults to the directory of governance.dbPath) must be an absolute path outside the chart's reserved mounts, got %q" $mount) -}}
{{- end -}}
{{- $storeModule := .Values.governance.store.module | default "memory" -}}
{{- if not .Values.existingConfigMap -}}
{{- $effectiveStoreModule := $storeModule -}}
{{- $dbPath := "" -}}
{{- if hasKey $cfg "store" -}}
{{- if kindIs "map" $cfg.store -}}
{{- $effectiveStoreModule = $cfg.store.module | default "memory" -}}
{{- if kindIs "map" $cfg.store.settings -}}
{{- $dbPath = $cfg.store.settings.db_path | default "" -}}
{{- end -}}
{{- else -}}
{{- $effectiveStoreModule = "" -}}
{{- end -}}
{{- else if ne $storeModule "memory" -}}
{{- $dbPath = include "busbar.governanceDBPath" . -}}
{{- end -}}
{{- if and (eq (toString $effectiveStoreModule) "memory") (not .Values.governance.acceptEphemeralMemory) -}}
{{ fail "\n\ngovernance.enabled=true with store.module=\"memory\" mounts a PVC but stores keys, group usage, and audit history only in process memory, so all governance state vanishes on every pod restart.\n\nFix one of:\n  mount a signed durable store plugin (config.plugins.enabled=true) and set governance.store.module or config.store.module\n  --set governance.acceptEphemeralMemory=true   (explicitly accept ephemeral in-memory governance state)\n" }}
{{- end -}}
{{- if and (kindIs "string" $dbPath) $dbPath (not (hasPrefix (printf "%s/" $mount) (clean $dbPath))) -}}
{{- fail (printf "store.settings.db_path %q must be inside governance.persistence.mountPath %q" $dbPath $mount) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Store-plugin boot-guard, independent of the workload mode: only `memory` is compiled
into busbar 1.6.0, so any other effective store module (config.store.module, or
governance.store.module when the chart renders the governance store) needs
config.plugins.enabled=true or busbar exits 1 at boot.
*/}}
{{- define "busbar.validateStorePlugins" -}}
{{- if not .Values.existingConfigMap -}}
{{- $cfg := .Values.config | default dict -}}
{{- $storeModule := "memory" -}}
{{- $source := "config.store.module" -}}
{{- if hasKey $cfg "store" -}}
{{- if not (kindIs "map" $cfg.store) -}}
{{- fail "config.store must be a mapping (remove config.store to use the default memory store)" -}}
{{- end -}}
{{- if and (hasKey $cfg.store "module") (not (kindIs "string" (get $cfg.store "module"))) -}}
{{- fail "config.store.module must be a string" -}}
{{- end -}}
{{- $storeModule = $cfg.store.module | default "memory" -}}
{{- else if .Values.governance.enabled -}}
{{- $storeModule = toString (.Values.governance.store.module | default "memory") -}}
{{- $source = "governance.store.module" -}}
{{- end -}}
{{- $plugins := $cfg.plugins | default dict -}}
{{- $pluginsEnabled := and (kindIs "map" $plugins) (kindIs "bool" (get $plugins "enabled")) (eq (get $plugins "enabled") true) -}}
{{- if and (ne $storeModule "memory") (not $pluginsEnabled) -}}
{{ fail (printf "\n\n%s=%q is a store PLUGIN, but config.plugins.enabled is not true, so busbar would exit 1 at boot:\n  [error] store.module: %q requires the plugin subsystem, but plugins.enabled is false (the default).\n\nOnly the memory store is compiled into busbar 1.6.0; every durable store is a signed store plugin built against the 1.6.0 SDK, so the chart cannot supply one for you.\n\nFix one of:\n  --set %s=memory   (ephemeral: keys, group usage and ledgers reset on restart)\n  mount the signed %q store plugin into the pod via extraVolumes/extraVolumeMounts and set config.plugins.enabled=true plus config.plugins.dir to that path\n" $source $storeModule $storeModule $source $storeModule) }}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Config boot-guard. Also rejects dataTLS without its Secret and chart-managed keys
(listen/admin_listen/tls, admin_tls with adminTLS) set inside .Values.config.

busbar is a proxy in front of upstream LLM providers and
refuses to boot without a `providers` map, so an empty .Values.config renders a
two-line listener stub that exits 1 with
  [error] config.yaml: invalid YAML: missing field `providers`
There is no honest bootable zero-config default (it would mean inventing
credentials for an upstream nobody configured), so fail the render with the
config the user actually needs instead of shipping a CrashLoopBackOff.
*/}}
{{- define "busbar.validateConfig" -}}
{{- if and .Values.dataTLS.enabled (not .Values.dataTLS.existingSecret) -}}
{{- fail "dataTLS.enabled=true requires dataTLS.existingSecret" -}}
{{- end -}}
{{- if not .Values.existingConfigMap -}}
{{- $userCfg := .Values.config | default dict -}}
{{- $managed := list "config_version" "listen" "admin_listen" "tls" -}}
{{- if .Values.adminTLS.enabled -}}{{- $managed = append $managed "admin_tls" -}}{{- end -}}
{{- range $key := $managed -}}
{{- if hasKey $userCfg $key -}}
{{- if eq $key "config_version" -}}
{{- fail "config.config_version is chart-managed; the chart stamps it, so remove this key from inline config" -}}
{{- else -}}
{{- fail (printf "config.%s is chart-managed; configure service/adminTLS/dataTLS values instead" $key) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if not .Values.config -}}
{{ fail "\n\n`config` is REQUIRED and is empty.\n\nbusbar is a gateway in front of upstream LLM providers: with no `providers` map it exits 1 at boot with\n  [error] config.yaml: invalid YAML: missing field `providers`\nso there is no bootable zero-config default and the chart refuses to render one.\n\nSupply a busbar 1.6 config, e.g. in a values file:\n\n  dataTLS:\n    acceptPlaintext: true  # isolated first boot only; otherwise enable TLS and set existingSecret\n  secrets:\n    data:\n      ANTHROPIC_KEY: sk-ant-...\n      ADMIN_TOKEN_SHA256: \"<sha256 hex of your admin token>\"   # e.g. printf %s \"$TOKEN\" | sha256sum\n  config:\n    identity-providers:\n      admin-tokens:\n        module: admin-tokens\n        settings: { sha256: \"${ADMIN_TOKEN_SHA256}\" }\n    auth:\n      chain: [anonymous]\n      role_bindings:\n        anonymous:\n          '*': { allowed_pools: [default] }\n      admin_auth: [admin-tokens]\n    providers:\n      anthropic:\n        api_key: { env: ANTHROPIC_KEY }\n    pools:\n      models:\n        claude:\n          provider: anthropic\n      default:\n        members:\n          - model: claude\n\nNote `auth.chain: [anonymous]` is an OPEN RELAY and is for a first boot only; set a real\nauth chain before you expose the data plane.\n\nOr point the chart at a config you already manage with `existingConfigMap`.\n" }}
{{- end -}}
{{- if not (and (hasKey $userCfg "providers") (kindIs "map" (get $userCfg "providers"))) -}}
{{- fail "inline `config` must include a `providers` mapping (busbar refuses to start without `providers`)" -}}
{{- end -}}
{{- if hasKey $userCfg "governance" -}}
{{- fail "config.governance was removed in busbar 1.6.0; configure top-level governance values instead" -}}
{{- end -}}
{{- if hasKey $userCfg "models" -}}
{{- fail "config.models was removed in busbar 1.6.0; define models under config.pools.models" -}}
{{- end -}}
{{- if and (hasKey $userCfg "admin_require_mtls") (not (get $userCfg "admin_require_mtls")) -}}
{{- fail "config.admin_require_mtls=false is blocked by this chart: an exposed admin listener must require mTLS via adminTLS.enabled=true, or keep the admin plane on loopback with service.admin.enabled=false" -}}
{{- end -}}
{{- $userAuth := get $userCfg "auth" | default dict -}}
{{- if and (kindIs "map" $userAuth) (hasKey $userAuth "chain") -}}
{{- $chain := get $userAuth "chain" -}}
{{- if not (and (kindIs "slice" $chain) (gt (len $chain) 0)) -}}
{{- fail "config.auth.chain must be a non-empty array when set (busbar 1.6 refuses an empty auth.chain at boot)" -}}
{{- end -}}
{{- end -}}
{{- /* `tls` is always chart-managed: the probes and the helm test pick HTTP or HTTPS
       from dataTLS.enabled, so a data-listener TLS block set only in config would
       leave them speaking HTTP to an HTTPS listener and crash-loop the pod. */ -}}
{{- /* Plaintext acceptance is the operator's statement, never a chart default. */ -}}
{{- if and (not .Values.dataTLS.enabled) (not .Values.dataTLS.acceptPlaintext) (not (hasKey $userCfg "listen_insecure_transport")) -}}
{{- fail "\n\nThe data listener binds 0.0.0.0 and busbar 1.6 refuses a non-loopback listener without TLS unless you accept the plaintext in writing. The chart does not accept it for you.\n\nFix one of:\n  --set dataTLS.enabled=true,dataTLS.existingSecret=<secret>   (serve TLS from busbar)\n  --set dataTLS.acceptPlaintext=true   (accept plaintext on the pod listener)\n" -}}
{{- end -}}
{{- with .Values.providersCatalog -}}
{{- range $name, $entry := . -}}
{{- if not (and (kindIs "map" $entry) (kindIs "string" (get $entry "protocol")) (ne (trim (get $entry "protocol")) "")) -}}
{{- fail (printf "providersCatalog.%s must be a mapping with a non-empty `protocol` field (busbar rejects provider catalog entries without `protocol` at startup)" $name) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- include "busbar.validateStorePlugins" . -}}
{{- include "busbar.validateStoreScale" . -}}
{{- if and (kindIs "map" .Values.strategy) (eq (get .Values.strategy "type") "RollingUpdate") -}}
{{- $ru := get .Values.strategy "rollingUpdate" | default dict -}}
{{- if kindIs "map" $ru -}}
{{- $surgeZero := and (hasKey $ru "maxSurge") (or (eq (toString (get $ru "maxSurge")) "0") (eq (toString (get $ru "maxSurge")) "0%")) -}}
{{- $unavailZero := and (hasKey $ru "maxUnavailable") (or (eq (toString (get $ru "maxUnavailable")) "0") (eq (toString (get $ru "maxUnavailable")) "0%")) -}}
{{- if and $surgeZero $unavailZero -}}
{{- fail "strategy.rollingUpdate.maxSurge and maxUnavailable cannot both be 0" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Multi-replica store guard: the default in-memory store keeps keys, group usage and
ledgers in process memory, so horizontal scaling requires a shared durable store.
*/}}
{{- define "busbar.validateStoreScale" -}}
{{- if and (not .Values.existingConfigMap) (not .Values.governance.enabled) (not .Values.governance.workloadPaused) -}}
{{- $userCfg := .Values.config | default dict -}}
{{- $storeModule := "memory" -}}
{{- if and (hasKey $userCfg "store") (kindIs "map" $userCfg.store) -}}
{{- $storeModule = $userCfg.store.module | default "memory" -}}
{{- end -}}
{{- $multiReplica := or (and (not .Values.autoscaling.enabled) (gt (int .Values.replicaCount) 1)) (and .Values.autoscaling.enabled (gt (int .Values.autoscaling.maxReplicas) 1)) -}}
{{- if and (eq $storeModule "memory") $multiReplica -}}
{{- fail "\n\nThe in-memory store (`store.module: memory`, the default) cannot be combined with replicaCount > 1 or autoscaling.maxReplicas > 1: each pod keeps its own copy of keys, group usage and ledgers in process memory.\n\nFix one of:\n  configure a shared durable store plugin in `config.store` (with `config.plugins.enabled: true`)\n  keep `replicaCount: 1` and `autoscaling.enabled: false` (or `autoscaling.maxReplicas: 1`)\n" -}}
{{- end -}}
{{- if and (eq $storeModule "memory") (kindIs "map" .Values.strategy) (eq (get .Values.strategy "type") "RollingUpdate") -}}
{{- $ru := get .Values.strategy "rollingUpdate" | default dict -}}
{{- $surgeVal := "" -}}
{{- if and (kindIs "map" $ru) (hasKey $ru "maxSurge") (not (kindIs "invalid" (get $ru "maxSurge"))) -}}
{{- $surgeVal = toString (get $ru "maxSurge") -}}
{{- end -}}
{{- if and (ne $surgeVal "0") (ne $surgeVal "0%") -}}
{{- fail "the in-memory store (`store.module: memory`) cannot run surge pods during rolling updates; use `strategy.type: Recreate` or set `strategy.rollingUpdate.maxSurge: 0`" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
StatefulSet name. The controller labels each pod with
controller-revision-hash=<name>-<hash up to 10 chars>, a label value capped at 63,
so a longer name renders but never creates a pod.
*/}}
{{- define "busbar.statefulSetName" -}}
{{- if .Values.governance.statefulSetNameOverride -}}
{{- .Values.governance.statefulSetNameOverride -}}
{{- else -}}
{{- $name := include "busbar.fullnameUntruncated" . -}}
{{- if or (gt (len $name) 52) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $name)) -}}
{{- $prefix := regexReplaceAll "[^a-z0-9-]+" (lower $name) "-" | trunc 41 | trimAll "-" | default "busbar" -}}
{{- printf "%s-%s" $prefix ($name | sha256sum | trunc 10) -}}
{{- else -}}
{{- $name -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "busbar.governanceMountPath" -}}
{{- $persistence := .Values.governance.persistence | default dict -}}
{{- default (dir (include "busbar.governanceDBPath" .)) $persistence.mountPath | clean -}}
{{- end -}}

{{- define "busbar.governanceDBPath" -}}
{{- .Values.governance.dbPath | default "/var/lib/busbar/governance.db" -}}
{{- end -}}

{{/* Preserve valid Service names and hash identities that require normalization or shortening. */}}
{{- define "busbar.serviceName" -}}
{{- $settings := get .root.Values.service (trimPrefix "-" .suffix) | default dict -}}
{{- if $settings.nameOverride -}}
{{- $settings.nameOverride -}}
{{- else -}}
{{- $untruncated := include "busbar.fullnameUntruncated" .root -}}
{{- $candidate := printf "%s%s" $untruncated .suffix -}}
{{- if and (le (len $candidate) 63) (regexMatch "^[a-z]([-a-z0-9]*[a-z0-9])?$" $candidate) -}}
{{- $candidate -}}
{{- else -}}
{{- $limit := int (sub 52 (len .suffix)) -}}
{{- $name := regexReplaceAll "[^a-z0-9-]+" (lower $untruncated) "-" | trimAll "-" -}}
{{- if not (regexMatch "^[a-z]" $name) -}}{{- $name = printf "busbar-%s" $name -}}{{- end -}}
{{- printf "%s-%s%s" ($name | trunc $limit | trimAll "-") ($untruncated | sha256sum | trunc 10) .suffix -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Check the names of the same Services that the chart renders. */}}
{{- define "busbar.validateServices" -}}
{{- $appName := include "busbar.name" . -}}
{{- if or (gt (len $appName) 63) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $appName)) -}}
{{- fail (printf "rendered chart name %q is not a valid Kubernetes DNS label (lowercase alphanumeric and '-', <= 63 chars); fix nameOverride" $appName) -}}
{{- end -}}
{{- if .Values.fullnameOverride -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" .Values.fullnameOverride) -}}
{{- fail (printf "fullnameOverride %q is not a valid Kubernetes DNS subdomain (lowercase alphanumeric, '-', and '.')" .Values.fullnameOverride) -}}
{{- end -}}
{{- end -}}
{{- $fullname := include "busbar.fullname" . -}}
{{- if and (or (ne .Release.Name "RELEASE-NAME") .Values.fullnameOverride) (or (gt (len $fullname) 63) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" $fullname))) -}}
{{- fail (printf "rendered resource name %q is not a valid Kubernetes DNS subdomain (lowercase alphanumeric, '-', and '.', <= 63 chars); fix release name/nameOverride/fullnameOverride" $fullname) -}}
{{- end -}}
{{- if .Values.governance.enabled -}}
{{- $sts := include "busbar.statefulSetName" . -}}
{{- if and (or (ne .Release.Name "RELEASE-NAME") .Values.governance.statefulSetNameOverride) (or (gt (len $sts) 52) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $sts))) -}}
{{- fail (printf "rendered StatefulSet name %q is not a valid Kubernetes DNS label <= 52 chars" $sts) -}}
{{- end -}}
{{- end -}}
{{- $services := list "data" -}}
{{- if (.Values.service.admin | default dict).enabled -}}
  {{- $services = append $services "admin" -}}
{{- end -}}
{{- if .Values.governance.enabled -}}
  {{- $services = append $services "headless" -}}
{{- end -}}
{{- $owners := dict -}}
{{- range $service := $services -}}
  {{- $key := printf "service.%s.nameOverride" $service -}}
  {{- $name := include "busbar.serviceName" (dict "root" $ "suffix" (printf "-%s" $service)) -}}
  {{- if or (gt (len $name) 63) (not (regexMatch "^[a-z]([-a-z0-9]*[a-z0-9])?$" $name)) -}}
    {{- fail (printf "rendered Service name %q for %s is not a valid Kubernetes Service DNS-1035 label" $name $service) -}}
  {{- end -}}
  {{- if hasKey $owners $name -}}
    {{- fail (printf "%s and %s resolve to the same Service name %q" (get $owners $name) $key $name) -}}
  {{- end -}}
  {{- $_ := set $owners $name $key -}}
{{- end -}}
{{- end -}}

{{/* Secret written by the admin Certificate and mounted by the workload. */}}
{{- define "busbar.adminCertificateSecretName" -}}
{{- printf "%s-tls" (include "busbar.serviceName" (dict "root" . "suffix" "-admin")) -}}
{{- end -}}

{{/* Cover the engine's first start (200 + 105 seconds per conditional-records
     plane), plus migration time, between the first and last probe failures. */}}
{{- define "busbar.startupProbeTiming" -}}
{{- $startup := .Values.startupProbe | default dict -}}
{{- $period := int (default 10 $startup.periodSeconds) -}}
{{- $planes := 7 -}}
{{- if hasKey $startup "conditionalRecordsPlanes" -}}
{{- $planes = int $startup.conditionalRecordsPlanes -}}
{{- end -}}
{{- $budget := add 200 (mul 105 $planes) (int (default 0 $startup.extraBudgetSeconds)) -}}
periodSeconds: {{ $period }}
failureThreshold: {{ add 1 (div (add $budget (sub $period 1)) $period) }}
{{- end -}}

{{/* Require the active upgrade holder and check quiescence before creating a workload. */}}
{{- define "busbar.validateHandoff" -}}
{{- $leaseName := printf "handoff-%s" .Release.Name -}}
{{- $holder := .Values.governance.handoffHolder | default "" -}}
{{- with lookup "coordination.k8s.io/v1" "Lease" .Release.Namespace $leaseName -}}
{{- $annotations := .metadata.annotations | default dict -}}
{{- if or (not $.Release.IsUpgrade) (ne (get $annotations "busbar.dev/handoff-operation") "upgrade") (eq $holder "") (ne (get (.spec | default dict) "holderIdentity") $holder) -}}
{{- fail (printf "%s blocked by handoff Lease %s: another handoff invocation holds the release lock; wait for it to finish before retrying" (ternary "upgrade" "install" $.Release.IsUpgrade) $leaseName) -}}
{{- end -}}
{{- end -}}
{{- if not .Values.governance.workloadPaused -}}
{{- $appName := include "busbar.name" . -}}
{{- $deployment := include "busbar.fullname" . -}}
{{- $statefulSet := include "busbar.statefulSetName" . -}}
{{- $governance := .Values.governance.enabled -}}
{{- $targetKind := ternary "StatefulSet" "Deployment" $governance -}}
{{- $targetName := ternary $statefulSet $deployment $governance -}}
{{- $chartPattern := printf "^%s-v?(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)([-_].*)?$" (regexQuoteMeta $.Chart.Name) -}}
{{- range $kind := list "Deployment" "StatefulSet" -}}
{{- range (lookup "apps/v1" $kind $.Release.Namespace "").items -}}
{{- $labels := .metadata.labels | default dict -}}
{{- /* Ours: the selector labels, or (after a nameOverride change moved app.kubernetes.io/name) this chart's
       Helm-managed controller labels, so renaming via nameOverride cannot slip past the guard. */ -}}
{{- $sameName := eq (get $labels "app.kubernetes.io/name") $appName -}}
{{- $thisChart := and (eq (get $labels "app.kubernetes.io/managed-by") "Helm") (regexMatch $chartPattern (get $labels "helm.sh/chart" | default "")) -}}
{{- if and (eq (get $labels "app.kubernetes.io/instance") $.Release.Name) (or $sameName $thisChart) (or (ne $kind $targetKind) (ne .metadata.name $targetName)) -}}
{{- $reason := ternary "governance mode switch" "workload rename" (ne $kind $targetKind) -}}
{{- fail (printf "%s requires governance.workloadPaused=true in the outgoing mode and deletion of the outgoing %s %s and its pods before continuing" $reason $kind .metadata.name) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $target := lookup "apps/v1" $targetKind .Release.Namespace $targetName -}}
{{- $targetMetadata := get $target "metadata" | default dict -}}
{{- $targetLabels := get $targetMetadata "labels" | default dict -}}
{{- if not (and .Release.IsUpgrade (eq (get $targetLabels "app.kubernetes.io/instance") .Release.Name) (eq (get $targetLabels "app.kubernetes.io/name") $appName) (not (get $targetMetadata "deletionTimestamp"))) -}}
{{- range (lookup "v1" "Pod" .Release.Namespace "").items -}}
{{- $labels := .metadata.labels | default dict -}}
{{- /* Existing workload pods carry the selector labels, busbar.dev/component: workload, or
       this chart's Helm-managed labels (excluding the Helm test pod). */ -}}
{{- $sameName := eq (get $labels "app.kubernetes.io/name") $appName -}}
{{- $isTestPod := eq (get $labels "app.kubernetes.io/component") "test" -}}
{{- $isWorkloadPod := eq (get $labels "busbar.dev/component") "workload" -}}
{{- $thisChart := and (eq (get $labels "app.kubernetes.io/managed-by") "Helm") (regexMatch $chartPattern (get $labels "helm.sh/chart" | default "")) -}}
{{- $podChart := get $labels "busbar.dev/chart" | default "" -}}
{{- $matchesSubchart := or (eq $podChart "") (eq $podChart $.Chart.Name) -}}
{{- if and (not $isTestPod) (eq (get $labels "app.kubernetes.io/instance") $.Release.Name) $matchesSubchart (or $sameName $isWorkloadPod $thisChart) -}}
{{- fail (printf "workload handoff requires deletion of outgoing pod %s before continuing" .metadata.name) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $target -}}
{{- $selector := dig "spec" "selector" "matchLabels" (dict) $target | default dict -}}
{{- if or (ne (get $selector "app.kubernetes.io/name") $appName) (ne (get $selector "app.kubernetes.io/instance") .Release.Name) -}}
{{- fail (printf "existing %s %s has different selector labels; use the staged handoff (scripts/handoff-operation.sh) or restore the original selector labels" $targetKind $targetName) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
