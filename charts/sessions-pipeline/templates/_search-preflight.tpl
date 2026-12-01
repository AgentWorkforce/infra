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
    command: [bun, run, /preflight/search-preflight.mjs]
    terminationMessagePolicy: FallbackToLogsOnError
    env:
      - { name: PREFLIGHT_ROLE, value: {{ $t.role | quote }} }
      - { name: PREFLIGHT_WORKLOAD, value: {{ $t.workload | quote }} }
      - { name: PREFLIGHT_OPENSEARCH_URL, value: {{ $t.search.url | quote }} }
      - { name: PREFLIGHT_OPENSEARCH_REGION, value: {{ $t.search.region | default "" | quote }} }
      - { name: PREFLIGHT_INDEX_PREFIX, value: {{ $t.search.indexPrefix | default "relayhistory" | quote }} }
      - { name: PREFLIGHT_URL_VALUE, value: {{ $t.urlValue | quote }} }
      - { name: PREFLIGHT_SERVICE_ACCOUNT, value: {{ $t.sa | quote }} }
      - name: PREFLIGHT_NAMESPACE
        valueFrom:
          fieldRef: { fieldPath: metadata.namespace }
      - { name: PREFLIGHT_EKS_CLUSTER, value: {{ dig "eksClusterName" "" $p | quote }} }
      - { name: PREFLIGHT_ROLE_ARN, value: {{ $t.roleArn | quote }} }
      - { name: PREFLIGHT_RELEASE, value: {{ .root.Release.Name | quote }} }
      - { name: PREFLIGHT_WARN_ONLY, value: {{ dig "warnOnly" false $p | toString | quote }} }
      - { name: HOME, value: /tmp }
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities: { drop: [ALL] }
    resources:
      {{- toYaml (dig "resources" (dict "requests" (dict "cpu" "20m" "memory" "64Mi") "limits" (dict "memory" "256Mi")) $p) | nindent 6 }}
    volumeMounts:
      - { name: tmp, mountPath: /tmp }
      - { name: script, mountPath: /preflight, readOnly: true }
volumes:
  - name: tmp
    emptyDir: { medium: Memory, sizeLimit: 16Mi }
  - name: script
    configMap: { name: {{ .configMap | quote }} }
{{- end -}}
