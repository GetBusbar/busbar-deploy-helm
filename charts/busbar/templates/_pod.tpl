{{/*
The shared pod spec used by both the Deployment (stateless) and the
StatefulSet (governance). Governance adds a governance-data volumeMount which
is backed by a volumeClaimTemplate in the StatefulSet; the mount is rendered only
when governance.enabled, so the Deployment never carries it.
*/}}
{{- define "busbar.podSpec" -}}
{{- $fullName := include "busbar.fullname" . -}}
{{- $mountProviders := or .Values.providersCatalog (and .Values.existingConfigMap .Values.existingConfigMapHasProviders) -}}
{{- /* Startup budget the engine documents (docs/operations.md, first start with several
       replicas): 200 + 105 x P seconds, P = conditional-records planes, plus any extra for the
       one-time 1.5.5 upgrade boot. The interval between the first and last failures must cover it: a probe kill
       resets a waiter's takeover window. */ -}}
{{- $startup := .Values.startupProbe | default dict -}}
{{- $startupPeriod := int (default 10 $startup.periodSeconds) -}}
{{- $startupTimeout := int (default 1 $startup.timeoutSeconds) -}}
{{- $planes := 7 -}}
{{- if hasKey $startup "conditionalRecordsPlanes" -}}
{{- $planes = int $startup.conditionalRecordsPlanes -}}
{{- end -}}
{{- $startupBudget := add 200 (mul 105 $planes) (int (default 0 $startup.extraBudgetSeconds)) -}}
metadata:
  labels:
    {{- include "busbar.selectorLabels" . | nindent 4 }}
  annotations:
    {{- if .Values.reloadOnConfigChange }}
    {{- if not .Values.existingConfigMap }}
    {{- /* Hash the data only, not the metadata labels that carry the chart version. */}}
    checksum/config: {{ (include (print $.Template.BasePath "/configmap.yaml") . | fromYaml).data | toYaml | sha256sum }}
    {{- end }}
    {{- if and .Values.secrets.create (not .Values.secrets.existingSecret) }}
    checksum/secret: {{ (include (print $.Template.BasePath "/secret.yaml") . | fromYaml).stringData | toYaml | sha256sum }}
    {{- end }}
    {{- end }}
    {{- with .Values.podAnnotations }}
    {{- range $key := list "checksum/config" "checksum/secret" }}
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
      {{- if or (and .Values.secrets.create .Values.secrets.data) .Values.secrets.existingSecret }}
      envFrom:
        - secretRef:
            name: {{ .Values.secrets.existingSecret | default $fullName | quote }}
      {{- end }}
      ports:
        - name: data
          containerPort: 8080
          protocol: TCP
        {{- if .Values.service.admin.enabled }}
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
        periodSeconds: {{ $startupPeriod }}
        timeoutSeconds: {{ $startupTimeout }}
        failureThreshold: {{ add 1 (div (add $startupBudget (sub $startupPeriod 1)) $startupPeriod) }}
      # Upstream availability is readiness, never a reason to restart the gateway.
      livenessProbe:
        tcpSocket:
          port: data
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
      emptyDir: {}
    {{- if .Values.adminTLS.enabled }}
    - name: admin-tls
      secret:
        {{- if .Values.adminTLS.certManager.enabled }}
        secretName: {{ include "busbar.adminCertificateSecretName" . | quote }}
        {{- else }}
        secretName: {{ .Values.adminTLS.existingSecret | quote }}
        {{- end }}
    {{- if .Values.adminTLS.clientCASecret }}
    - name: admin-ca
      secret:
        secretName: {{ .Values.adminTLS.clientCASecret | quote }}
    {{- end }}
    {{- end }}
    {{- if .Values.dataTLS.enabled }}
    - name: data-tls
      secret:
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
{{- end }}
