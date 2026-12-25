{{/*
The shared pod spec used by both the Deployment (stateless) and the
StatefulSet (governance). Governance adds a governance-data volumeMount which
is backed by a volumeClaimTemplate in the StatefulSet; the mount is rendered only
when governance.enabled, so the Deployment never carries it.
*/}}
{{- define "busbar.podSpec" -}}
{{- $fullName := include "busbar.fullname" . -}}
{{- $mountProviders := or .Values.providersCatalog (and .Values.existingConfigMap .Values.existingConfigMapHasProviders) -}}
{{- $startupTiming := include "busbar.startupProbeTiming" . | fromYaml -}}
{{- $startup := .Values.startupProbe | default dict -}}
{{- $grace := 60 -}}
{{- if not (kindIs "invalid" .Values.terminationGracePeriodSeconds) -}}
{{- $grace = int .Values.terminationGracePeriodSeconds -}}
{{- end -}}
{{- $preStop := 5 -}}
{{- if not (kindIs "invalid" .Values.preStopSleepSeconds) -}}
{{- $preStop = int .Values.preStopSleepSeconds -}}
{{- end -}}
{{- if and (gt $preStop 0) (ge $preStop $grace) -}}
{{- fail (printf "preStopSleepSeconds (%d) must be less than terminationGracePeriodSeconds (%d) so in-flight streams can drain before SIGKILL" $preStop $grace) -}}
{{- end -}}
{{- $tmpVolume := .Values.tmpVolume | default dict -}}
{{- $tlsReloader := .Values.tlsReloader | default dict -}}
{{- $tlsRolloutTrigger := $tlsReloader.rolloutTrigger | default "" -}}
{{- $hasSecret := or (and .Values.secrets.create .Values.secrets.data) .Values.secrets.existingSecret -}}
{{- $secretMode := .Values.secrets.mountMode | default "env" -}}
{{- $secretMountPath := (.Values.secrets.mountPath | default "/etc/busbar/secrets") | clean -}}
{{- if and $hasSecret (or (eq $secretMode "file") (eq $secretMode "both")) -}}
{{- if or (not (isAbs $secretMountPath)) (has $secretMountPath (list "/" "/etc" "/tmp" "/etc/busbar" "/etc/busbar/tls")) (hasPrefix "/tmp/" $secretMountPath) (hasPrefix "/etc/busbar/tls/" $secretMountPath) -}}
{{- fail (printf "secrets.mountPath must be an absolute path outside the chart's reserved mounts, got %q" $secretMountPath) -}}
{{- end -}}
{{- end -}}
metadata:
  labels:
    busbar.dev/component: workload
    busbar.dev/chart: {{ .Chart.Name | quote }}
    {{- include "busbar.selectorLabels" . | nindent 4 }}
  annotations:
    {{- if .Values.reloadOnConfigChange }}
    {{- if not .Values.existingConfigMap }}
    {{- /* Hash the data only, not the metadata labels that carry the chart version. */}}
    checksum/config: {{ (include (print $.Template.BasePath "/configmap.yaml") . | fromYaml).data | toYaml | sha256sum }}
    {{- end }}
    {{- if and .Values.secrets.create (not .Values.secrets.existingSecret) }}
    checksum/secret: {{ (include (print $.Template.BasePath "/secret.yaml") . | fromYaml).data | toYaml | sha256sum }}
    {{- end }}
    {{- end }}
    {{- if $tlsRolloutTrigger }}
    busbar.dev/tls-rollout: {{ $tlsRolloutTrigger | quote }}
    {{- end }}
    {{- with .Values.podAnnotations }}
    {{- range $key := list "checksum/config" "checksum/secret" "busbar.dev/tls-rollout" }}
    {{- if hasKey $.Values.podAnnotations $key }}
    {{- fail (printf "podAnnotations must not set reserved chart-managed key %q" $key) }}
    {{- end }}
    {{- end }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
spec:
  {{- with .Values.imagePullSecrets }}
  imagePullSecrets:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  serviceAccountName: {{ include "busbar.serviceAccountName" . | quote }}
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: {{ $grace }}
  securityContext:
    {{- toYaml .Values.podSecurityContext | nindent 4 }}
  containers:
    - name: busbar
      image: {{ include "busbar.image" . | quote }}
      imagePullPolicy: {{ .Values.image.pullPolicy }}
      args: []
      env:
        # Only BUSBAR_CONFIG is set: busbar 1.6.0 retired BUSBAR_PROVIDERS and resolves
        # providers.yaml beside the resolved config (/etc/busbar/providers.yaml).
        - name: BUSBAR_CONFIG
          value: /etc/busbar/config.yaml
      {{- if and $hasSecret (or (eq $secretMode "env") (eq $secretMode "both")) }}
      envFrom:
        - secretRef:
            name: {{ .Values.secrets.existingSecret | default $fullName | quote }}
      {{- end }}
      ports:
        - name: data
          containerPort: 8080
          protocol: TCP
        {{- if (.Values.service.admin | default dict).enabled }}
        - name: admin
          containerPort: 8081
          protocol: TCP
        {{- end }}
      # No listener is bound while a replica waits on another's first start of a shared store or
      # migrates a 1.5.5 dataset, so liveness and readiness only begin once /livez answers.
      startupProbe:
        httpGet:
          path: /livez
          port: data
          {{- if .Values.dataTLS.enabled }}
          scheme: HTTPS
          {{- end }}
        periodSeconds: {{ $startupTiming.periodSeconds }}
        timeoutSeconds: {{ int (default 1 $startup.timeoutSeconds) }}
        failureThreshold: {{ $startupTiming.failureThreshold }}
      # Upstream availability is readiness, never a reason to restart the gateway;
      # /livez verifies the HTTP event loop answers without checking upstreams.
      livenessProbe:
        httpGet:
          path: /livez
          port: data
          {{- if .Values.dataTLS.enabled }}
          scheme: HTTPS
          {{- end }}
        initialDelaySeconds: 5
        periodSeconds: 10
      readinessProbe:
        httpGet:
          path: /readyz
          port: data
          {{- if .Values.dataTLS.enabled }}
          scheme: HTTPS
          {{- end }}
        initialDelaySeconds: 3
        periodSeconds: 10
      {{- /* lifecycle sleep (PodLifecycleSleepAction) is on by default only from
             Kubernetes 1.30; older API servers drop the field and reject a preStop
             with no handler, and distroless has no shell for an exec fallback. */}}
      {{- if and (gt $preStop 0) (semverCompare ">=1.30-0" .Capabilities.KubeVersion.Version) }}
      lifecycle:
        preStop:
          sleep:
            seconds: {{ $preStop }}
      {{- end }}
      securityContext:
        {{- toYaml .Values.securityContext | nindent 8 }}
      resources:
        {{- toYaml .Values.resources | nindent 8 }}
      volumeMounts:
        # Mount config.yaml (and providers.yaml only when overridden) as individual
        # files via subPath, NOT the whole /etc/busbar dir — a directory mount would
        # shadow the provider catalog baked into the image at /etc/busbar/providers.yaml.
        - name: config
          mountPath: /etc/busbar/config.yaml
          subPath: config.yaml
          readOnly: true
        {{- if $mountProviders }}
        - name: config
          mountPath: /etc/busbar/providers.yaml
          subPath: providers.yaml
          readOnly: true
        {{- end }}
        - name: tmp
          mountPath: /tmp
        {{- if and $hasSecret (or (eq $secretMode "file") (eq $secretMode "both")) }}
        - name: secrets
          mountPath: {{ $secretMountPath | quote }}
          readOnly: true
        {{- end }}
        {{- if .Values.adminTLS.enabled }}
        - name: admin-tls
          mountPath: /etc/busbar/tls/admin
          readOnly: true
        {{- if .Values.adminTLS.clientCASecret }}
        - name: admin-ca
          mountPath: /etc/busbar/tls/admin-ca
          readOnly: true
        {{- end }}
        {{- end }}
        {{- if .Values.dataTLS.enabled }}
        - name: data-tls
          mountPath: /etc/busbar/tls/data
          readOnly: true
        {{- end }}
        {{- if .Values.governance.enabled }}
        - name: governance-data
          mountPath: {{ include "busbar.governanceMountPath" . | quote }}
        {{- end }}
        {{- with .Values.extraVolumeMounts }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
  volumes:
    - name: config
      configMap:
        name: {{ .Values.existingConfigMap | default $fullName | quote }}
    - name: tmp
      emptyDir:
        sizeLimit: {{ $tmpVolume.sizeLimit | default "256Mi" }}
    {{- if and $hasSecret (or (eq $secretMode "file") (eq $secretMode "both")) }}
    - name: secrets
      secret:
        defaultMode: 256 # 0400
        secretName: {{ .Values.secrets.existingSecret | default $fullName | quote }}
        {{- with .Values.secrets.items }}
        items:
          {{- toYaml . | nindent 10 }}
        {{- end }}
    {{- end }}
    {{- if .Values.adminTLS.enabled }}
    - name: admin-tls
      secret:
        defaultMode: 256 # 0400
        {{- if .Values.adminTLS.certManager.enabled }}
        secretName: {{ include "busbar.adminCertificateSecretName" . | quote }}
        {{- else }}
        secretName: {{ .Values.adminTLS.existingSecret | quote }}
        {{- end }}
    {{- if .Values.adminTLS.clientCASecret }}
    - name: admin-ca
      secret:
        defaultMode: 256 # 0400
        secretName: {{ .Values.adminTLS.clientCASecret | quote }}
        items:
          - key: ca.crt
            path: ca.crt
    {{- end }}
    {{- end }}
    {{- if .Values.dataTLS.enabled }}
    - name: data-tls
      secret:
        defaultMode: 256 # 0400
        secretName: {{ .Values.dataTLS.existingSecret | quote }}
    {{- end }}
    {{- with .Values.extraVolumes }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
  {{- with .Values.nodeSelector }}
  nodeSelector:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.tolerations }}
  tolerations:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.affinity }}
  affinity:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  {{- with .Values.topologySpreadConstraints }}
  topologySpreadConstraints:
    {{- toYaml . | nindent 4 }}
  {{- end }}
{{- end }}
