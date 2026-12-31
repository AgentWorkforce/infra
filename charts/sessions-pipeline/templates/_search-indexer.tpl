{{- define "sessions-pipeline.searchIndexer.env" -}}
{{- $c := .c -}}
- { name: SERVICE, value: {{ .service }} }
{{- include "sessions-pipeline.scrubEngine" (dict "root" .root "localReader" $c.readerMaxRuleset "localName" "searchIndexer.readerMaxRuleset") }}
- { name: RELAYHISTORY_SELFHOST_PIPELINE_CONSUMER, value: "true" }
{{- if eq .service "session-pipeline-consumer" }}
{{- include "sessions-pipeline.operatorSessionErase.fenceEnv" .root }}
{{- end }}
{{- if .outputFacts }}
- { name: RELAYHISTORY_SELFHOST_OUTPUT_FACTS, value: "true" }
{{- end }}
- name: RELAYHISTORY_PIPELINE_CONSUMER_SECRET
  valueFrom:
    secretKeyRef: { name: {{ .secret | quote }}, key: {{ .key | quote }} }
- { name: SEARCH_INDEX_BACKEND, value: {{ $c.search.backend | quote }} }
- { name: SEARCH_INDEX_POSTGRES_BACKEND_ID, value: {{ $c.search.backendId | quote }} }
{{- if eq .service "session-pipeline-consumer" }}
{{- $reconcile := $c.reconcile | default dict }}
{{- if $c.boundedRepair.enabled }}
- { name: CONSUMER_BOUNDED_REPAIR_ENABLED, value: "true" }
{{- end }}
{{- if eq $c.searchLanes true }}
- { name: CONSUMER_SEARCH_LANES, value: "true" }
{{- end }}
{{- if not (kindIs "invalid" $reconcile.intervalSeconds) }}
- { name: CONSUMER_RECONCILE_EVERY_SECONDS, value: {{ $reconcile.intervalSeconds | int64 | toString | quote }} }
{{- end }}
{{- with $c.limits }}
{{- with .maxScopeBytes }}
- { name: SEARCH_INDEX_MAX_SCOPE_BYTES, value: {{ . | toString | quote }} }
{{- end }}
{{- with .maxScopeEvents }}
- { name: SEARCH_INDEX_MAX_SCOPE_EVENTS, value: {{ . | int64 | toString | quote }} }
{{- end }}
{{- with .maxRows }}
- { name: SEARCH_INDEX_MAX_ROWS, value: {{ . | int64 | toString | quote }} }
{{- end }}
{{- end }}
{{- $streaming := $c.streaming | default dict }}
{{- if kindIs "bool" $streaming.enabled }}
- { name: SEARCH_INDEX_STREAMING_ENABLED, value: {{ ternary "true" "false" $streaming.enabled | quote }} }
{{- end }}
{{- with $streaming.maxReadBytes }}
- { name: SEARCH_INDEX_STREAM_MAX_READ_BYTES, value: {{ . | toString | quote }} }
{{- end }}
{{- with $streaming.maxReadEvents }}
- { name: SEARCH_INDEX_STREAM_MAX_READ_EVENTS, value: {{ . | int64 | toString | quote }} }
{{- end }}
{{- $staged := ($c.stagedReconcile | default dict).enabled }}
{{- if kindIs "bool" $staged }}
- { name: SEARCH_INDEX_STAGED_RECONCILE_ENABLED, value: {{ ternary "true" "false" $staged | quote }} }
{{- end }}
{{- end }}
- { name: READ_API_COMPLETE_SINCE, value: {{ $c.completeSince | quote }} }
- { name: PIPELINE_KEY_PREFIX, value: {{ $c.keyPrefix | quote }} }
- { name: PIPELINE_ORG_FROM_PREFIX, value: "true" }
- { name: LOCKER_PROVIDER, value: {{ $c.locker.provider | quote }} }
{{- if eq $c.locker.provider "gcs" }}
- { name: PIPELINE_RAW_PROVIDER, value: gcs }
{{- end }}
- { name: SESSION_POSTGRES_TLS_PROFILE, value: {{ $c.postgres.tlsProfile | quote }} }
{{- if eq $c.postgres.tlsProfile "custom-ca" }}
- { name: SESSION_POSTGRES_CA_FILE, value: /etc/search-indexer-postgres/ca.crt }
- { name: SESSION_POSTGRES_CA_SHA256, value: {{ $c.postgres.caSha256 | quote }} }
{{- /* runWorker's readiness pool uses the pg driver with sslmode=verify-full, which reads Node's extra CA list. */}}
- { name: NODE_EXTRA_CA_CERTS, value: /etc/search-indexer-postgres/ca.crt }
{{- end }}
- { name: LOCKER_BUCKET, value: {{ $c.locker.bucket | quote }} }
- { name: LOCKER_REGION, value: {{ $c.locker.region | quote }} }
{{- with $c.locker.endpoint }}
- { name: LOCKER_ENDPOINT, value: {{ . | quote }} }
{{- end }}
{{- if eq $c.locker.provider "azure" }}
- { name: LOCKER_AZURE_ACCOUNT, value: {{ $c.locker.azure.account | quote }} }
{{- if (eq (dig "azure" "auth" "" $c.locker) "sas-socket") }}
- { name: LOCKER_AZURE_AUTH, value: sas-socket }
- { name: LOCKER_AZURE_SAS_SOCKET, value: /lease/socket/lease.sock }
{{- else if include "sessions-pipeline.azureAuth.keyed" $c.locker }}
- name: LOCKER_AZURE_ACCOUNT_KEY
  valueFrom:
    secretKeyRef: { name: {{ $c.locker.existingSecret | quote }}, key: {{ $c.locker.accountKeyKey | quote }} }
{{- end }}
{{- include "sessions-pipeline.azureAuth.env" $c.locker }}
{{- else if eq (dig "credentials" "mode" "podIdentity" $c.locker) "secret" }}
- name: LOCKER_ACCESS_KEY_ID
  valueFrom:
    secretKeyRef: { name: {{ $c.locker.existingSecret | quote }}, key: {{ $c.locker.accessKeyIdKey | default "access-key-id" | quote }} }
- name: LOCKER_SECRET_ACCESS_KEY
  valueFrom:
    secretKeyRef: { name: {{ $c.locker.existingSecret | quote }}, key: {{ $c.locker.secretAccessKeyKey | default "secret-access-key" | quote }} }
{{- end }}
# Named in the indexer's startup hint when the search bootstrap hasn't completed.
- name: POD_NAMESPACE
  valueFrom:
    fieldRef: { fieldPath: metadata.namespace }
{{- with $c.extraEnv }}
{{- toYaml . | nindent 0 }}
{{- end }}
{{- if eq $c.search.backend "opensearch" }}
- { name: SEARCH_INDEX_OPENSEARCH_URL, value: {{ $c.search.opensearch.url | quote }} }
- { name: SEARCH_INDEX_OPENSEARCH_AUTH, value: sigv4 }
- { name: SEARCH_INDEX_OPENSEARCH_AWS_REGION, value: {{ $c.search.opensearch.region | quote }} }
- { name: SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX, value: {{ $c.search.opensearch.indexPrefix | quote }} }
{{- with $c.search.opensearch.indexVersion }}
- { name: SEARCH_INDEX_OPENSEARCH_INDEX_VERSION, value: {{ . | toString | quote }} }
{{- end }}
{{- with $c.search.opensearch.numberOfShards }}
- { name: SEARCH_INDEX_OPENSEARCH_NUMBER_OF_SHARDS, value: {{ . | toString | quote }} }
{{- end }}
{{- if eq $c.search.opensearch.eraseBothVersions true }}
- { name: SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS, value: "true" }
{{- end }}
{{- else if and (eq $c.search.backend "postgres") (eq .service "session-pipeline-consumer-bootstrap") }}
{{- with $c.search.postgres.backfillFoldOrgId }}
- { name: SEARCH_INDEX_POSTGRES_BACKFILL_FOLD_ORG_ID, value: {{ . | quote }} }
{{- end }}
{{- with $c.search.postgres.backfillFoldWorkspaceId }}
- { name: SEARCH_INDEX_POSTGRES_BACKFILL_FOLD_WORKSPACE_ID, value: {{ . | quote }} }
{{- end }}
{{- end }}
{{- end -}}
{{- define "sessions-pipeline.searchIndexer.container" -}}
{{- $root := . -}}
{{- $bootstrapGuard := "" -}}
{{- if hasKey . "root" -}}
{{- $root = .root -}}
{{- $bootstrapGuard = .bootstrapGuard -}}
{{- end -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities: { drop: [ALL] }
volumeMounts:
  - { name: tmp, mountPath: /tmp }
  {{- if eq $root.Values.searchIndexer.postgres.tlsProfile "custom-ca" }}
  - { name: postgres-ca, mountPath: /etc/search-indexer-postgres, readOnly: true }
  {{- end }}
  {{- if $bootstrapGuard }}
  # Keep the script below /app so Bun resolves the image's /app/node_modules.
  - { name: bootstrap-guard, mountPath: /app/bootstrap-guard, readOnly: true }
  {{- end }}
{{- end -}}
{{- define "sessions-pipeline.searchIndexer.pod" -}}
{{- $root := . -}}
{{- $bootstrapGuard := "" -}}
{{- if hasKey . "root" -}}
{{- $root = .root -}}
{{- $bootstrapGuard = .bootstrapGuard -}}
{{- end -}}
{{- $c := mergeOverwrite (deepCopy $root.Values.searchIndexer) (include "sessions-pipeline.rdsCa.block" (dict "root" $root "block" "searchIndexer") | fromJson) -}}
automountServiceAccountToken: false
serviceAccountName: {{ $c.serviceAccount.name | quote }}
{{- with $c.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
securityContext:
  runAsNonRoot: true
  runAsUser: 1000
  runAsGroup: 1000
  fsGroup: 1000
  seccompProfile: { type: RuntimeDefault }
{{- with $c.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $c.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $c.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
volumes:
  - name: tmp
    emptyDir: { sizeLimit: 2Gi }
  {{- if eq $c.postgres.tlsProfile "custom-ca" }}
  - name: postgres-ca
    configMap:
      name: {{ $c.postgres.caConfigMap | quote }}
      items:
        - { key: {{ $c.postgres.caKey | quote }}, path: ca.crt }
  {{- end }}
  {{- if $bootstrapGuard }}
  - name: bootstrap-guard
    configMap: { name: {{ $bootstrapGuard | quote }} }
  {{- end }}
{{- end -}}
{{- /* sessions-pipeline.opensearchUrl: a bare host (a VPC endpoint copied
without its scheme, optionally with a port or one trailing slash) becomes
https://<host> (a port must be 1-65535; a non-string is never converted).
Anything else is returned unchanged, so the existing checks
still refuse http://, a path, credentials or a query with their own message. */ -}}
{{- define "sessions-pipeline.opensearchUrl" -}}
{{- $v := toString . -}}
{{- if and (kindIs "string" .) (regexMatch "^[a-z0-9.-]+(:([1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?/?$" $v) -}}
{{- printf "https://%s" (trimSuffix "/" $v) -}}
{{- else -}}
{{- $v -}}
{{- end -}}
{{- end -}}
{{- /* sessions-pipeline.normalizeOpensearchUrls: applies the rule above in
place to searchIndexer and sessionReadApi, so every template sees the
corrected URL (the read-API subchart applies the same rule to its own values).
Idempotent. */ -}}
{{- define "sessions-pipeline.normalizeOpensearchUrls" -}}
{{- range $k := list "searchIndexer" "sessionReadApi" -}}
{{- $block := index $.Values $k | default dict -}}
{{- $os := dig "search" "opensearch" nil $block -}}
{{- /* Strings only: true or 123 must still fail the URL checks, not become https://true. */ -}}
{{- if and (kindIs "map" $os) (kindIs "string" (get $os "url")) (get $os "url") -}}
{{- $_ := set $os "url" (include "sessions-pipeline.opensearchUrl" (get $os "url")) -}}
{{- end -}}
{{- end -}}
{{- end -}}
