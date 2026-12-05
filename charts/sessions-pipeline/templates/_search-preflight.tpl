{{- /* sessions-pipeline.searchPreflight.podSpec: the preflight Pod for one
target (.t, built in search-preflight.yaml): the workload's ServiceAccount,
image, pull secrets and scheduling, so it gets the same Pod Identity
credentials on the same kind of node. */ -}}
{{- define "sessions-pipeline.searchPreflight.podSpec" -}}
{{- $t := .t -}}
{{- $p := .p -}}
restartPolicy: Never
serviceAccountName: {{ $t.sa | quote }}
# No Kubernetes API access. EKS Pod Identity mounts its own token.
automountServiceAccountToken: false
enableServiceLinks: false
{{- with $t.pullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
securityContext:
  runAsNonRoot: true
  runAsUser: 1000
  runAsGroup: 1000
  seccompProfile: { type: RuntimeDefault }
{{- with $t.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $t.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $t.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
containers:
  - name: preflight
    image: {{ $t.image | quote }}
    imagePullPolicy: {{ $t.pullPolicy }}
    {{- if .inline }}
    command: [/bin/sh, -c, 'printf "%s" "$PREFLIGHT_SCRIPT" > /tmp/search-preflight.mjs && exec {{ $t.runtime }} /tmp/search-preflight.mjs']
    {{- else }}
    # The workload's own runtime: Bun in the services image, or the read API's
    # probeRuntime (node for a Node-only image). The script needs only node: builtins.
    command: [{{ $t.runtime }}, /preflight/search-preflight.mjs]
    {{- end }}
    terminationMessagePolicy: FallbackToLogsOnError
    env:
      - { name: PREFLIGHT_ROLE, value: {{ $t.role | quote }} }
      - { name: PREFLIGHT_WORKLOAD, value: {{ $t.workload | quote }} }
      - { name: PREFLIGHT_OPENSEARCH_URL, value: {{ $t.search.url | quote }} }
      - { name: PREFLIGHT_OPENSEARCH_REGION, value: {{ $t.search.region | default "" | quote }} }
      - { name: PREFLIGHT_INDEX_PREFIX, value: {{ $t.search.indexPrefix | default "relayhistory" | quote }} }
      {{- if eq (toString ($t.indexVersion | default 1)) "2" }}
      - { name: PREFLIGHT_INDEX_VERSION, value: "2" }
      {{- end }}
      - { name: PREFLIGHT_URL_VALUE, value: {{ $t.urlValue | quote }} }
      - { name: PREFLIGHT_SERVICE_ACCOUNT, value: {{ $t.sa | quote }} }
      - name: PREFLIGHT_NAMESPACE
        valueFrom:
          fieldRef: { fieldPath: metadata.namespace }
      - { name: PREFLIGHT_EKS_CLUSTER, value: {{ dig "eksClusterName" "" $p | quote }} }
      - { name: PREFLIGHT_EKS_REGION, value: {{ dig "eksRegion" "" $p | quote }} }
      - { name: PREFLIGHT_ROLE_ARN, value: {{ $t.roleArn | quote }} }
      - { name: PREFLIGHT_RELEASE, value: {{ .root.Release.Name | quote }} }
      - { name: PREFLIGHT_WARN_ONLY, value: {{ dig "warnOnly" false $p | toString | quote }} }
      - { name: HOME, value: /tmp }
      {{- with .inline }}
      - name: PREFLIGHT_SCRIPT
        value: {{ . | quote }}
      {{- end }}
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities: { drop: [ALL] }
    resources:
      {{- toYaml (dig "resources" (dict "requests" (dict "cpu" "20m" "memory" "64Mi") "limits" (dict "memory" "256Mi")) $p) | nindent 6 }}
    volumeMounts:
      - { name: tmp, mountPath: /tmp }
      {{- if not .inline }}
      - { name: script, mountPath: /preflight, readOnly: true }
      {{- end }}
volumes:
  - name: tmp
    emptyDir: { medium: Memory, sizeLimit: 16Mi }
  {{- if not .inline }}
  - name: script
    configMap: { name: {{ .configMap | quote }} }
  {{- end }}
{{- end -}}
