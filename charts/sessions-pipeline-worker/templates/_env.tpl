{{/*
Tenant org id: tenant.orgId, else global.tenant.orgId (set once by an umbrella).
*/}}
{{- define "sessions-pipeline-worker.orgId" -}}
{{- .Values.tenant.orgId | default (dig "tenant" "orgId" "" (.Values.global | default dict)) -}}
{{- end }}

{{/*
Fail early on missing required values (render time, not crash-loop time).
*/}}
{{- define "sessions-pipeline-worker.validate" -}}
{{- $credentialsMode := .Values.locker.credentials.mode | default "secret" -}}
{{- if not (has (toString .Values.allowInClusterHttp) (list "true" "false")) }}{{ fail "sessions-pipeline-worker: allowInClusterHttp must be true or false" }}{{ end -}}
{{- range .Values.extraEnv }}{{ if eq (.name | default "") "ALLOW_IN_CLUSTER_HTTP" }}{{ fail "sessions-pipeline-worker: extraEnv must not set ALLOW_IN_CLUSTER_HTTP: use allowInClusterHttp" }}{{ end }}{{ end -}}
{{- range $n, $c := .Values.components }}{{ range ($c.env | default list) }}{{ if eq (.name | default "") "ALLOW_IN_CLUSTER_HTTP" }}{{ fail (printf "sessions-pipeline-worker: components.%s.env must not set ALLOW_IN_CLUSTER_HTTP: use allowInClusterHttp" $n) }}{{ end }}{{ end }}{{ end -}}
{{- $scrubReserved := list "SCRUB_ENGINE" "SCRUB_ENGINE_REQUIRED" "READER_MAX_RULESET" -}}
{{- range .Values.extraEnv }}{{ if has (.name | default "") $scrubReserved }}{{ fail (printf "sessions-pipeline-worker: extraEnv must not set %s: use global.scrubEngine" .name) }}{{ end }}{{ end -}}
{{- range $n, $c := .Values.components }}{{ range ($c.env | default list) }}{{ if has (.name | default "") $scrubReserved }}{{ fail (printf "sessions-pipeline-worker: components.%s.env must not set %s: use global.scrubEngine" $n .name) }}{{ end }}{{ end }}{{ end -}}
{{- $migrations := .Values.migrations | default dict -}}
{{- $migrationHoopdb := get $migrations "hoopdb" | default dict -}}
{{- if not (or (eq $credentialsMode "secret") (eq $credentialsMode "podIdentity")) }}{{ fail "sessions-pipeline-worker: locker.credentials.mode must be secret or podIdentity" }}{{ end -}}
{{- if and (eq $credentialsMode "secret") (not .Values.existingSecret) }}{{ fail "sessions-pipeline-worker: existingSecret is required when locker.credentials.mode=secret" }}{{ end -}}
{{- if and (not .Values.hoopdb.existingSecret) (not .Values.existingSecret) }}{{ fail "sessions-pipeline-worker: hoopdb.existingSecret or existingSecret is required for HOOPDB_URL" }}{{ end -}}
{{- if ne (empty (get $migrationHoopdb "existingSecret")) (empty (get $migrationHoopdb "key")) }}{{ fail "sessions-pipeline-worker: migrations.hoopdb.existingSecret and key must be set together" }}{{ end -}}
{{- if and (eq $credentialsMode "secret") (ne (.Values.locker.provider | default "s3") "azure") (not .Values.locker.endpoint) }}{{ fail "sessions-pipeline-worker: locker.endpoint is required when locker.credentials.mode=secret" }}{{ end -}}
{{- if not (include "sessions-pipeline-worker.orgId" .) }}{{ fail "sessions-pipeline-worker: tenant.orgId (or global.tenant.orgId) is required" }}{{ end -}}
{{- $idx := index .Values.components "hoopdb-indexer" -}}
{{- if and $idx.enabled (gt (int $idx.replicas) 1) }}{{ fail "sessions-pipeline-worker: components.hoopdb-indexer.replicas must be 1 (manifest reconcile is not leader-elected)" }}{{ end -}}
{{- /* Phase 2 role verify must run in migrate: with it off, readiness never passes
unless a separate mark_pass step runs, which this chart does not have. */ -}}
{{- $reserved := list "HOOPDB_ROLE_VERIFY" "HOOPDB_ROLE_BOOTSTRAP" "HOOPDB_DB_MODE" "HOOPDB_RDS_LAYOUT" "HOOPDB_SUPABASE_SHIM" "HOOPDB_RUNTIME_ROLE" "HOOPDB_RUNTIME_ROLE_LOGIN" "HOOPDB_RUNTIME_WORKLOAD_ROLE" "HOOPDB_FUNCTION_BOUNDARY_MODE" "HOOPDB_FUNCTION_BOUNDARY_APPROVED" "HOOPDB_ALLOW_BLOCKING_INDEX_BUILD" -}}
{{- range .Values.extraEnv }}{{ if has (.name | default "") $reserved }}{{ fail (printf "sessions-pipeline-worker: extraEnv must not set %s: it is a migrations.* value, rendered into migrate only" .name) }}{{ end }}{{ end -}}
{{- range $n, $c := .Values.components }}{{ range ($c.env | default list) }}{{ if has (.name | default "") $reserved }}{{ fail (printf "sessions-pipeline-worker: components.%s.env must not set %s: it is a migrations.* value, rendered into migrate only" $n .name) }}{{ end }}{{ end }}{{ end -}}
{{- if .Values.migrations.enabled }}{{ include "sessions-pipeline-worker.validateProfile" . }}{{ end -}}
{{- if and .Values.migrations.databaseMode (not (has .Values.migrations.databaseMode (list "local" "selfhosted" "cloudsql" "supabase" "rds"))) }}{{ fail "sessions-pipeline-worker: migrations.databaseMode must be local, selfhosted, cloudsql, supabase or rds" }}{{ end -}}
{{- $bob := index .Values.components "bob-costas" -}}
{{- if and $bob.enabled (not (.Values.summaryEncryption.existingSecret | default .Values.existingSecret)) }}{{ fail "sessions-pipeline-worker: summaryEncryption.existingSecret or existingSecret is required when bob-costas is enabled" }}{{ end -}}
{{- if and $bob.enabled (not .Values.summaryEncryption.key) }}{{ fail "sessions-pipeline-worker: summaryEncryption.key is required when bob-costas is enabled" }}{{ end -}}
{{- if and $bob.enabled (not .Values.summaryEncryption.mountPath) }}{{ fail "sessions-pipeline-worker: summaryEncryption.mountPath is required when bob-costas is enabled" }}{{ end -}}
{{- if and $bob.enabled (not .Values.summaryEncryption.fileName) }}{{ fail "sessions-pipeline-worker: summaryEncryption.fileName is required when bob-costas is enabled" }}{{ end -}}
{{- range $entry := $bob.env }}
{{- if or (eq ($entry.name | default "") "SUMMARY_MASTER_KEYS") (eq ($entry.name | default "") "SUMMARY_MASTER_KEYS_FILE") }}{{ fail "sessions-pipeline-worker: configure summaryEncryption instead of components.bob-costas.env SUMMARY_MASTER_KEYS/SUMMARY_MASTER_KEYS_FILE" }}{{ end -}}
{{- end }}
{{- include "sessions-pipeline-worker.validateEraseFence" . }}
{{- include "sessions-pipeline-worker.validateNativeBrief" . }}
{{- include "sessions-pipeline-worker.validateAdvisor" . }}
{{- include "sessions-pipeline-worker.validateAnalysis" . }}
{{- include "sessions-pipeline-worker.validateLocker" . }}
{{- include "sessions-pipeline-worker.validatePostgresCa" . }}
{{- end }}

{{/*
Operator session erase fence opt-in (components.<name>.eraseFence.enforced):
only the fence-aware bob-costas and referee, plus the managed session-brief
(nativeBrief), and only with the /readyz readiness probe. On session-brief a
fence-capable image holds /readyz at 503 and claims nothing until it has
verified the fence. On bob-costas and referee /readyz covers HoopDb and the
migration ledger only, not the fence.
*/}}
{{- define "sessions-pipeline-worker.validateEraseFence" -}}
{{- range .Values.extraEnv }}{{ if eq (.name | default "") "SESSION_ERASE_FENCE_ENFORCED" }}{{ fail "sessions-pipeline-worker: extraEnv must not set SESSION_ERASE_FENCE_ENFORCED: use components.<name>.eraseFence.enforced" }}{{ end }}{{ end -}}
{{- range $n, $c := .Values.components -}}
{{- range ($c.env | default list) }}{{ if eq (.name | default "") "SESSION_ERASE_FENCE_ENFORCED" }}{{ fail (printf "sessions-pipeline-worker: components.%s.env must not set SESSION_ERASE_FENCE_ENFORCED: use components.%s.eraseFence.enforced" $n $n) }}{{ end }}{{ end -}}
{{- if hasKey $c "eraseFence" -}}
{{- if not (kindIs "map" $c.eraseFence) }}{{ fail (printf "sessions-pipeline-worker: components.%s.eraseFence must be an object" $n) }}{{ end -}}
{{- $enforced := get $c.eraseFence "enforced" -}}
{{- if not (kindIs "bool" $enforced) }}{{ fail (printf "sessions-pipeline-worker: components.%s.eraseFence.enforced must be a boolean" $n) }}{{ end -}}
{{- if $enforced -}}
{{- if not (or (has $n (list "bob-costas" "referee")) (and (eq $n "session-brief") (eq (toString $.Values.nativeBrief.enabled) "true"))) }}{{ fail (printf "sessions-pipeline-worker: components.%s.eraseFence.enforced is supported only on bob-costas and referee, and on session-brief with nativeBrief.enabled=true" $n) }}{{ end -}}
{{- if not $.Values.workerHealth.enabled }}{{ fail (printf "sessions-pipeline-worker: components.%s.eraseFence.enforced requires workerHealth.enabled=true (the /readyz readiness gate)" $n) }}{{ end -}}
{{- $probe := dig "httpGet" dict ($.Values.workerHealth.readinessProbe | default dict) -}}
{{- if or (ne ($probe.path | default "") "/readyz") (not (has (toString $probe.port) (list "health" (toString $.Values.workerHealth.port)))) }}{{ fail (printf "sessions-pipeline-worker: components.%s.eraseFence.enforced requires workerHealth.readinessProbe httpGet /readyz on the health port (workerHealth.port)" $n) }}{{ end -}}
{{- if eq $n "session-brief" -}}
{{- /* Only the canonical-input sweep is qualified beside the erase: it arms new and changed sessions by itself. A push
producer would arm wakeups from the fenced indexer, whose role cannot write them, and the first-summary lane adds a
second, unqualified worker. nativeBrief already fixes the sweep above 0, the workspace list and the Secret reference. */ -}}
{{- if eq (toString $.Values.nativeBrief.push.enabled) "true" }}{{ fail "sessions-pipeline-worker: components.session-brief.eraseFence.enforced requires nativeBrief.push.enabled=false (the sweep arms new and changed sessions)" }}{{ end -}}
{{- if eq (toString $.Values.nativeBrief.firstSummary.enabled) "true" }}{{ fail "sessions-pipeline-worker: components.session-brief.eraseFence.enforced requires nativeBrief.firstSummary.enabled=false (the first-summary lane is not qualified beside the erase)" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Locker provider validation; runs last so the other value checks report first.
*/}}
{{- define "sessions-pipeline-worker.validateLocker" -}}
{{- $auth := dig "azure" "auth" "" .Values.locker -}}
{{- if not (has $auth (list "" "default" "shared-key" "workload-identity" "managed-identity" "sas-socket")) }}{{ fail "unexpected Azure authentication mode: locker.azure.auth must be empty, default, shared-key, workload-identity, managed-identity or sas-socket" }}{{ end -}}
{{- $socket := eq $auth "sas-socket" -}}
{{- if and $auth (not $socket) (ne .Values.locker.provider "azure") }}{{ fail "sessions-pipeline-worker: locker.azure.auth requires locker.provider=azure" }}{{ end -}}
{{- include "sessions-pipeline-worker.validateAzureAuth" . -}}
{{- if and $socket (ne .Values.locker.provider "azure") }}{{ fail "sas-socket requires Azure Blob" }}{{ end -}}
{{- if and $socket (or .Values.secretKeys.lockerAzureAccountKey .Values.sessionAnalysis.enabled (index .Values.components "coordination-advisor").enabled) }}{{ fail "sas-socket excludes account key, analysis and advisor" }}{{ end -}}
{{- /* Node Locker stage handlers use the writer's bare root, never an org suffix. */ -}}
{{- $stageActive := false -}}
{{- range $name := list "bob-costas" "referee" "hoopdb-indexer" -}}
{{- if (index $.Values.components $name).enabled -}}
{{- $stageActive = true -}}
{{- if eq $.Values.locker.provider "azure" -}}
{{- range ((index $.Values.components $name).env | default list) -}}
{{- if eq (.name | default "") "PIPELINE_KEY_PREFIX" }}{{ fail "sessions-pipeline-worker: Azure stage workers manage PIPELINE_KEY_PREFIX; use locker.azure.keyPrefix instead of component env" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and (eq .Values.locker.provider "azure") $stageActive -}}
{{- /* The chart's default services image (7d7229b) predates Azure support in the stage workers, which needs
relayhistory-pipeline 64d79341 or later (a release's release-images.values.yaml pins one). Refuse the stale
default (and the appVersion tag fallback) in the modes this admits newly (Shared Key, Entra); sas-socket keeps its
earlier contract. */ -}}
{{- if and (not $socket) (or (eq (.Values.image.digest | default "") "sha256:6f22ea17dff336e1431664542759fd27958649388b90a0b2f0881883caa7c6b2") (and (not .Values.image.digest) (not .Values.image.tag))) }}{{ fail "sessions-pipeline-worker: bob-costas, referee and hoopdb-indexer on locker.provider=azure need a services image from relayhistory-pipeline 64d79341 or later (for example sha256:5abdf255...); the chart's default image predates it. Set image.digest (an agent-relay release's release-images.values.yaml does)" }}{{ end -}}
{{- $prefix := dig "azure" "keyPrefix" "" .Values.locker -}}
{{- if not (kindIs "string" $prefix) }}{{ fail "sessions-pipeline-worker: locker.azure.keyPrefix must be a bare literal key root" }}{{ end -}}
{{- if not (regexMatch "^[a-z0-9][a-z0-9-]{0,62}$" $prefix) }}{{ fail "sessions-pipeline-worker: locker.azure.keyPrefix must be a bare literal key root" }}{{ end -}}
{{- range .Values.extraEnv -}}
{{- if eq (.name | default "") "PIPELINE_KEY_PREFIX" }}{{ fail "sessions-pipeline-worker: Azure stage workers manage PIPELINE_KEY_PREFIX; use locker.azure.keyPrefix instead of extraEnv" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- $credentialsMode := .Values.locker.credentials.mode | default "secret" -}}
{{- /* Locker provider. The services image selects S3 (unset LOCKER_PROVIDER) or
native GCS (LOCKER_PROVIDER=gcs, Workload Identity through the GKE metadata
server). It refuses HMAC keys on GCS and refuses the S3 client against a
Google Cloud Storage endpoint, so both shapes fail here at render time. */ -}}
{{- $provider := .Values.locker.provider | default "s3" -}}
{{- if not (has $provider (list "s3" "gcs" "azure")) }}{{ fail "sessions-pipeline-worker: locker.provider must be s3, gcs or azure" }}{{ end -}}
{{- $gcs := eq $provider "gcs" -}}
{{- $extraEnvNames := list -}}
{{- range .Values.extraEnv }}{{ $extraEnvNames = append $extraEnvNames (.name | default "") }}{{ end -}}
{{- $endpointHost := "" -}}
{{- if .Values.locker.endpoint }}{{ $endpointHost = (urlParse .Values.locker.endpoint).hostname | lower }}{{ end -}}
{{- if and (not $gcs) (or (eq $endpointHost "storage.googleapis.com") (hasSuffix ".storage.googleapis.com" $endpointHost) (eq $endpointHost "storage.google.com")) }}{{ fail "sessions-pipeline-worker: locker.endpoint is a Google Cloud Storage endpoint: set locker.provider=gcs (the services refuse GCS through the S3 client and HMAC keys)" }}{{ end -}}
{{- if $gcs }}
{{- if ne $credentialsMode "podIdentity" }}{{ fail "sessions-pipeline-worker: locker.provider=gcs requires locker.credentials.mode=podIdentity (GKE Workload Identity; the services refuse HMAC keys on GCS)" }}{{ end -}}
{{- if not (has (.Values.locker.endpoint | default "") (list "" "https://storage.googleapis.com" "https://storage.googleapis.com/")) }}{{ fail "sessions-pipeline-worker: locker.provider=gcs requires locker.endpoint to be empty or https://storage.googleapis.com" }}{{ end -}}
{{- if not .Values.locker.bucket }}{{ fail "sessions-pipeline-worker: locker.bucket is required with locker.provider=gcs" }}{{ end -}}
{{- if .Values.lockerInit.enabled }}{{ fail "sessions-pipeline-worker: lockerInit.enabled must be false with locker.provider=gcs: provision the GCS bucket outside the chart" }}{{ end -}}
{{- range $name := list "CLOUD_SQL_CONNECTION_NAME" "REDIS_HOST" "REDIS_PORT" "REDIS_AUTH_ENABLED" "REDIS_TRANSIT_ENCRYPTION" "REDIS_TLS_CA_PEM" "PUBSUB_TOPIC" "PUBSUB_SUBSCRIPTION" }}
{{- if not (has $name $extraEnvNames) }}{{ fail (printf "sessions-pipeline-worker: locker.provider=gcs arms the services' GCS data-path readiness check, which needs %s in extraEnv (Cloud SQL connection name, Memorystore TLS and Pub/Sub settings); pods never become Ready without it" $name) }}{{ end -}}
{{- end }}
{{- end }}
{{- /* Azure Blob: the services' Locker (src/shared/locker-selection.ts) takes the
storage account, the container as LOCKER_BUCKET and the Shared Key as
LOCKER_AZURE_ACCOUNT_KEY; it refuses S3 keys and an endpoint that is not https
(http only to loopback). The chart reads the key from existingSecret only. */ -}}
{{- if eq $provider "azure" }}
{{- if and (ne $credentialsMode "secret") (not (has $auth (list "workload-identity" "managed-identity"))) }}{{ fail "sessions-pipeline-worker: locker.provider=azure requires locker.credentials.mode=secret unless locker.azure.auth is workload-identity or managed-identity" }}{{ end -}}
{{- if not (regexMatch "^[a-z0-9]{3,24}$" (dig "azure" "account" "" .Values.locker)) }}{{ fail "sessions-pipeline-worker: locker.provider=azure requires locker.azure.account (the storage account: 3-24 lowercase letters or digits)" }}{{ end -}}
{{- if not (regexMatch "^[a-z0-9]+(-[a-z0-9]+)*$" (.Values.locker.bucket | default "")) }}{{ fail "sessions-pipeline-worker: locker.provider=azure requires locker.bucket to be an Azure container name (3-63 lowercase letters, digits and single hyphens)" }}{{ end -}}
{{- if or (lt (len .Values.locker.bucket) 3) (gt (len .Values.locker.bucket) 63) }}{{ fail "sessions-pipeline-worker: locker.provider=azure requires locker.bucket to be an Azure container name (3-63 lowercase letters, digits and single hyphens)" }}{{ end -}}
{{- with .Values.locker.endpoint }}
{{- $label := "[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?" -}}
{{- $origin := printf "(https://%s(\\.%s)*|http://(localhost|127\\.0\\.0\\.1|\\[::1\\]))(:[0-9]{1,5})?" $label $label -}}
{{- if not (regexMatch (printf "^%s(/%s)?/?$" $origin (dig "azure" "account" "" $.Values.locker)) .) }}{{ fail "sessions-pipeline-worker: locker.endpoint with locker.provider=azure must be empty (https://<account>.blob.core.windows.net), https://<host>[:port], or http to loopback, optionally with the path /<account> (no credentials, query or fragment)" }}{{ end -}}
{{- end }}
{{- if and (has $auth (list "" "shared-key")) (not (.Values.secretKeys.lockerAzureAccountKey | default "")) }}{{ fail "sessions-pipeline-worker: secretKeys.lockerAzureAccountKey is required with locker.provider=azure (or select Entra: locker.azure.auth=workload-identity, managed-identity or default)" }}{{ end -}}
{{- if .Values.lockerInit.enabled }}{{ fail "sessions-pipeline-worker: lockerInit.enabled must be false with locker.provider=azure: create the container (with blob versioning on the account) outside the chart" }}{{ end -}}
{{- /* Every worker component reads Azure Blob (sessions-pipeline 64d79341 and later): the stage
workers bob-costas, referee and hoopdb-indexer declare Node-store handlers for every stage they claim
(nodeLocker "custom-stages"), so an Entra or SAS-socket credential reaches them through the Node store
(src/shared/worker.ts workerBindings), and a Shared Key also reaches the vendored raw route
(src/shared/env.ts vendorBindings); session-brief, coordination-advisor and session-analysis read the
Locker through their own store (ownLocker). No component is refused for locker.provider=azure. */ -}}
{{- range $name := list "LOCKER_AZURE_ACCOUNT" "LOCKER_AZURE_ACCOUNT_KEY" "LOCKER_ACCESS_KEY_ID" "LOCKER_SECRET_ACCESS_KEY" }}{{ if has $name $extraEnvNames }}{{ fail (printf "sessions-pipeline-worker: extraEnv must not set %s with locker.provider=azure: use locker.azure and secretKeys" $name) }}{{ end }}{{ end -}}
{{- if has "LOCKER_AZURE_AUTH" $extraEnvNames }}{{ fail "sessions-pipeline-worker: extraEnv must not set LOCKER_AZURE_AUTH with locker.provider=azure: use locker.azure.auth" }}{{ end -}}
{{- range $n, $c := $.Values.components }}{{ range ($c.env | default list) }}{{ if eq (.name | default "") "LOCKER_AZURE_AUTH" }}{{ fail (printf "sessions-pipeline-worker: components.%s.env must not set LOCKER_AZURE_AUTH with locker.provider=azure: use locker.azure.auth" $n) }}{{ end }}{{ end }}{{ end -}}
{{- end }}
{{- range $name := list "LOCKER_PROVIDER" "PIPELINE_RAW_PROVIDER" }}{{ if has $name $extraEnvNames }}{{ fail (printf "sessions-pipeline-worker: extraEnv must not set %s: use locker.provider" $name) }}{{ end }}{{ end -}}
{{- end }}

{{/*
Render Kubernetes EnvVar entries without letting YAML reinterpret a string such
as "6378" as a number. valueFrom is kept as structured YAML.
*/}}
{{- define "sessions-pipeline-worker.renderEnv" -}}
{{- range $entry := . }}
- name: {{ $entry.name | quote }}
{{- if hasKey $entry "value" }}
{{- if kindIs "invalid" $entry.value }}
  value: ""
{{- else }}
  value: {{ $entry.value | toString | quote }}
{{- end }}
{{- end }}
{{- with $entry.valueFrom }}
  valueFrom:
    {{- toYaml . | nindent 4 }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Shared environment: the services' env contract (names must not change).
Usage: include "sessions-pipeline-worker.env" (dict "context" . "service" "referee")
*/}}
{{- define "sessions-pipeline-worker.env" -}}
{{- $v := .context.Values -}}
- name: SERVICE
  value: {{ .service | quote }}
- name: OTEL_SERVICE_NAME
  value: {{ .service | quote }}
{{- $scrub := dict "root" .context "localName" "readerMaxRuleset" -}}
{{- if eq .service "session-brief" }}{{ $_ := set $scrub "localReader" $v.nativeBrief.readerMaxRuleset }}{{ $_ := set $scrub "localName" "nativeBrief.readerMaxRuleset" }}{{ end -}}
{{- include "sessions-pipeline-worker.scrubEngine" $scrub }}
{{ include "sessions-pipeline-worker.hoopdbUrlEnv" (dict "root" .context "migrate" (eq .service "hoopdb-migrate")) }}
- name: LOCKER_ENDPOINT
  value: {{ $v.locker.endpoint | quote }}
- name: LOCKER_BUCKET
  value: {{ $v.locker.bucket | quote }}
- name: LOCKER_REGION
  value: {{ $v.locker.region | quote }}
{{- if eq ($v.locker.provider | default "s3") "gcs" }}
- name: LOCKER_PROVIDER
  value: "gcs"
- name: PIPELINE_RAW_PROVIDER
  value: "gcs"
{{- end }}
{{- if eq ($v.locker.provider | default "s3") "azure" }}
- name: LOCKER_PROVIDER
  value: "azure"
- name: LOCKER_AZURE_ACCOUNT
  value: {{ $v.locker.azure.account | quote }}
{{- $azureAuth := dig "azure" "auth" "" $v.locker }}
{{- /* The stage workers resolve the Azure storage namespace from the writer's bare key root
(src/shared/locker.ts lockerStorageNamespace refuses an Azure Locker without PIPELINE_KEY_PREFIX), in every auth mode. */}}
{{- if has .service (list "bob-costas" "referee" "hoopdb-indexer") }}
- { name: PIPELINE_KEY_PREFIX, value: {{ $v.locker.azure.keyPrefix | quote }} }
{{- end }}
{{- if eq $azureAuth "sas-socket" }}
- { name: LOCKER_AZURE_AUTH, value: sas-socket }
- { name: LOCKER_AZURE_SAS_SOCKET, value: /lease/socket/lease.sock }
{{- else }}
{{- with $azureAuth }}
- { name: LOCKER_AZURE_AUTH, value: {{ . | quote }} }
{{- end }}
{{- if or (has $azureAuth (list "" "shared-key")) (and (eq $azureAuth "default") $v.secretKeys.lockerAzureAccountKey) }}
- name: LOCKER_AZURE_ACCOUNT_KEY
  valueFrom:
    secretKeyRef:
      name: {{ $v.existingSecret }}
      key: {{ $v.secretKeys.lockerAzureAccountKey }}
{{- end }}
{{- end }}
{{- include "sessions-pipeline-worker.azurePassthroughEnv" $v.locker }}
{{- else if eq ($v.locker.credentials.mode | default "secret") "secret" }}
- name: LOCKER_ACCESS_KEY_ID
  valueFrom:
    secretKeyRef:
      name: {{ $v.existingSecret }}
      key: {{ $v.secretKeys.lockerAccessKeyId }}
- name: LOCKER_SECRET_ACCESS_KEY
  valueFrom:
    secretKeyRef:
      name: {{ $v.existingSecret }}
      key: {{ $v.secretKeys.lockerSecretAccessKey }}
{{- end }}
- name: TENANT_ORG_ID
  value: {{ include "sessions-pipeline-worker.orgId" .context | quote }}
- name: WORKSPACE_ID
  value: {{ $v.tenant.workspaceId | quote }}
- name: DEPLOYMENT
  value: {{ $v.deployment.name | quote }}
- name: DEPLOYMENT_ID
  value: {{ $v.deployment.id | default (printf "%s/%s" .context.Release.Namespace .context.Release.Name) | quote }}
- name: ENVIRONMENT
  value: {{ $v.environment | quote }}
- name: ALLOW_IN_CLUSTER_HTTP
  value: {{ ternary "true" "false" (or (eq (toString $v.allowInClusterHttp) "true") (and (eq .service "session-brief") $v.nativeBrief.enabled $v.nativeBrief.allowInClusterHttp)) | quote }}
{{- if eq .service "bob-costas" }}
# The Secret is projected as a file into Bob Costas only; the key material is
# never copied into the Pod spec's environment values.
- name: SUMMARY_MASTER_KEYS_FILE
  value: {{ printf "%s/%s" $v.summaryEncryption.mountPath $v.summaryEncryption.fileName | quote }}
{{- end }}
{{- if $v.global.otel.endpoint }}
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: {{ $v.global.otel.endpoint | quote }}
{{- else }}
# The image bakes a local-stack collector address; blank it so the SDK does
# not export anywhere unless an endpoint is configured.
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: ""
{{- end }}
- name: TMPDIR
  value: /tmp
{{- /* The services' live role gate binds the same mode the migrator verified with
(expectedSchema() reads HOOPDB_DB_MODE); without it, supabase-only compatibility
edges (the postgres admin membership) always fail the gate. Only the long-running
services run the gate: migrate gets the mode from profileEnv, locker-init never
reads it. */ -}}
{{- if and $v.migrations.databaseMode (not (has .service (list "hoopdb-migrate" "locker-init"))) }}
- name: HOOPDB_DB_MODE
  value: {{ $v.migrations.databaseMode | quote }}
{{- end }}
{{- with $v.extraEnv }}
{{ include "sessions-pipeline-worker.renderEnv" . }}
{{- end }}
{{- end }}

{{/*
Pod-level boilerplate shared by every workload and Job.
*/}}
{{- define "sessions-pipeline-worker.podSpecCommon" -}}
{{- $ctx := .context -}}
{{- include "sessions-pipeline-worker.pullSecrets" $ctx }}
serviceAccountName: {{ include "sessions-pipeline-worker.serviceAccountName" $ctx }}
automountServiceAccountToken: {{ $ctx.Values.automountServiceAccountToken }}
{{- with $ctx.Values.podSecurityContext }}
securityContext:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $ctx.Values.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $ctx.Values.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $ctx.Values.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
volumes:
  - name: tmp
    emptyDir: {}
{{- if and (eq .component "session-brief") $ctx.Values.nativeBrief.enabled }}
  - name: native-brief-verified-ca
    emptyDir: { medium: Memory, sizeLimit: 1Mi }
{{- $analytics := $ctx.Values.nativeBrief.analytics }}
{{- if and $analytics.enabled $analytics.caConfigMap }}
  - name: brief-analytics-ca
    configMap:
      name: {{ $analytics.caConfigMap | quote }}
      defaultMode: 0444
      items: [{ key: {{ $analytics.caKey | quote }}, path: ca.crt }]
{{- end }}
{{- end }}
{{- if eq .component "bob-costas" }}
  - name: summary-master-keys
    secret:
      secretName: {{ $ctx.Values.summaryEncryption.existingSecret | default $ctx.Values.existingSecret | quote }}
      # Kubernetes projects this for the Pod's fsGroup: Bob can read it, but
      # it is not world-readable inside the Pod.
      defaultMode: 0440
      items:
        - key: {{ $ctx.Values.summaryEncryption.key | quote }}
          path: {{ $ctx.Values.summaryEncryption.fileName | quote }}
{{- end }}
{{- if and (include "sessions-pipeline-worker.postgresCa" $ctx | fromJson).enabled (ne .component "locker-init") }}
{{ include "sessions-pipeline-worker.postgresCaVolume" $ctx | indent 2 }}
{{- end }}
{{- end }}

{{/*
HOOPDB_URL from the HoopDb Secret (context: the chart root).
*/}}
{{- define "sessions-pipeline-worker.hoopdbUrlEnv" -}}
{{- $v := .root.Values -}}
{{- $secret := $v.hoopdb.existingSecret | default $v.existingSecret -}}
{{- $key := $v.hoopdb.key | default $v.secretKeys.hoopdbUrl -}}
{{- if .migrate -}}
{{- /* migrate and its wait-for-role: the migration-owner URL when set
(migrations.hoopdb). wait-for-role checks current_user's function default, so
it must connect as the same owner as the migrator. */ -}}
{{- $migrations := $v.migrations | default dict -}}
{{- $migrationHoopdb := get $migrations "hoopdb" | default dict -}}
{{- $secret = get $migrationHoopdb "existingSecret" | default $secret -}}
{{- $key = get $migrationHoopdb "key" | default $key -}}
{{- end -}}
- name: HOOPDB_URL
  valueFrom:
    secretKeyRef:
      name: {{ $secret | quote }}
      key: {{ $key | quote }}
{{- end }}

{{/*
The migrator's database profile: the same refusals as sessions-pipeline
migrationProfile() (#99), at render time, plus the chart's own: wait-for-role
is refused in supabase mode (no shim, no bootstrap, no in-cluster role steps).
Role names follow the migrator's pattern exactly.
*/}}
{{- define "sessions-pipeline-worker.validateProfile" -}}
{{- $m := .Values.migrations -}}
{{- $ident := "^[A-Za-z_][A-Za-z0-9_$-]{0,62}$" -}}
{{- if not (has $m.databaseMode (list "local" "selfhosted" "cloudsql" "supabase" "rds")) }}{{ fail "sessions-pipeline-worker: migrations.databaseMode must be local, selfhosted, cloudsql, supabase or rds (HOOPDB_DB_MODE has no default)" }}{{ end -}}
{{- if not (or (kindIs "invalid" $m.roleBootstrap) (kindIs "bool" $m.roleBootstrap)) }}{{ fail "sessions-pipeline-worker: migrations.roleBootstrap must be true or false" }}{{ end -}}
{{- if not (or (kindIs "invalid" $m.supabaseShim) (kindIs "bool" $m.supabaseShim)) }}{{ fail "sessions-pipeline-worker: migrations.supabaseShim must be true or false" }}{{ end -}}
{{- if not (or (kindIs "invalid" $m.runtimeRoleLogin) (kindIs "bool" $m.runtimeRoleLogin)) }}{{ fail "sessions-pipeline-worker: migrations.runtimeRoleLogin must be true or false" }}{{ end -}}
{{- if not (or (kindIs "invalid" $m.allowBlockingIndexBuild) (kindIs "bool" $m.allowBlockingIndexBuild)) }}{{ fail "sessions-pipeline-worker: migrations.allowBlockingIndexBuild must be true or false" }}{{ end -}}
{{- if eq $m.databaseMode "supabase" }}
{{- if $m.rdsLayout }}{{ fail "sessions-pipeline-worker: migrations.rdsLayout is supported only in rds mode" }}{{ end -}}
{{- if eq $m.supabaseShim true }}{{ fail "sessions-pipeline-worker: migrations.supabaseShim must not be true in supabase mode (the plain-Postgres role shim never runs there)" }}{{ end -}}
{{- if $m.waitForRole.enabled }}{{ fail "sessions-pipeline-worker: migrations.waitForRole must be disabled in supabase mode (the roles are operator steps; the migrator verifies them)" }}{{ end -}}
{{- if eq $m.roleBootstrap true }}{{ fail "sessions-pipeline-worker: migrations.roleBootstrap must not be true in supabase mode (the privileged role bootstrap never runs from the migrator there)" }}{{ end -}}
{{- else if eq $m.databaseMode "rds" }}
{{- if and $m.rdsLayout (not (has $m.rdsLayout (list "master-owner" "separate-database"))) }}{{ fail "sessions-pipeline-worker: migrations.rdsLayout must be master-owner or separate-database" }}{{ end -}}
{{- if eq $m.supabaseShim true }}{{ fail "sessions-pipeline-worker: migrations.supabaseShim must not be true in rds mode (supabase/bootstrap/rds_migration_roles.sql replaces it)" }}{{ end -}}
{{- if eq $m.roleBootstrap true }}{{ fail "sessions-pipeline-worker: migrations.roleBootstrap must not be true in rds mode (the operator runs the rds_*.sql bootstrap as the master)" }}{{ end -}}
{{- if $m.waitForRole.enabled }}{{ fail "sessions-pipeline-worker: migrations.waitForRole must be disabled in rds mode (psql and the migrator cannot share a TLS URL there; the migrator verifies the roles)" }}{{ end -}}
{{- if $m.runtimeWorkloadRole }}{{ fail "sessions-pipeline-worker: migrations.runtimeWorkloadRole is not supported in rds mode; the runtime role must log in itself" }}{{ end -}}
{{- if and (kindIs "bool" $m.runtimeRoleLogin) (not $m.runtimeRoleLogin) }}{{ fail "sessions-pipeline-worker: migrations.runtimeRoleLogin must be true in rds mode" }}{{ end -}}
{{- else }}
{{- if $m.rdsLayout }}{{ fail "sessions-pipeline-worker: migrations.rdsLayout is supported only in rds mode" }}{{ end -}}
{{- if kindIs "invalid" $m.supabaseShim }}{{ fail (printf "sessions-pipeline-worker: migrations.supabaseShim must be set (true or false) in %s mode" $m.databaseMode) }}{{ end -}}
{{- end -}}
{{- if not (regexMatch $ident ($m.runtimeRole | default "")) }}{{ fail "sessions-pipeline-worker: migrations.runtimeRole is required: the role the services connect as (HOOPDB_RUNTIME_ROLE)" }}{{ end -}}
{{- if eq $m.runtimeRole "session_directory_search_worker" }}{{ fail "sessions-pipeline-worker: migrations.runtimeRole must not be the search Worker role" }}{{ end -}}
{{- if and (ne $m.databaseMode "local") (kindIs "invalid" $m.runtimeRoleLogin) }}{{ fail (printf "sessions-pipeline-worker: migrations.runtimeRoleLogin must be set (true or false) in %s mode" $m.databaseMode) }}{{ end -}}
{{- if and $m.runtimeWorkloadRole (not (regexMatch $ident $m.runtimeWorkloadRole)) }}{{ fail "sessions-pipeline-worker: migrations.runtimeWorkloadRole must be a role name" }}{{ end -}}
{{- if hasKey $m "functionBoundaryApproved" }}{{ fail "sessions-pipeline-worker: migrations.functionBoundaryApproved was renamed functionBoundaryMode (HOOPDB_FUNCTION_BOUNDARY_MODE); remove it" }}{{ end -}}
{{- if and (eq ($m.functionBoundaryMode | default "") "event-trigger") (ne $m.databaseMode "supabase") }}{{ fail (printf "sessions-pipeline-worker: migrations.functionBoundaryMode=event-trigger is supported only in supabase mode, not %s (selfhosted, cloudsql and rds use global-default-revoke)" $m.databaseMode) }}{{ end -}}
{{- if and $m.functionBoundaryMode (not (has $m.functionBoundaryMode (list "global-default-revoke" "event-trigger"))) }}{{ fail "sessions-pipeline-worker: migrations.functionBoundaryMode must be global-default-revoke or (supabase only) event-trigger" }}{{ end -}}
{{- if and (has $m.databaseMode (list "selfhosted" "cloudsql" "rds")) (not $m.functionBoundaryMode) }}{{ fail (printf "sessions-pipeline-worker: migrations.functionBoundaryMode is required in %s mode (global-default-revoke; the migrator's function-boundary gate refuses without it)" $m.databaseMode) }}{{ end -}}
{{- if and $m.waitForRole.functionDefault (not $m.waitForRole.enabled) }}{{ fail "sessions-pipeline-worker: migrations.waitForRole.functionDefault needs migrations.waitForRole.enabled" }}{{ end -}}
{{- if and $m.waitForRole.functionDefault (ne ($m.functionBoundaryMode | default "") "global-default-revoke") }}{{ fail "sessions-pipeline-worker: migrations.waitForRole.functionDefault needs functionBoundaryMode global-default-revoke" }}{{ end -}}
{{- end }}

{{/*
The migrate container's profile env, each name exactly once (context: migrations).
*/}}
{{- define "sessions-pipeline-worker.profileEnv" -}}
- name: HOOPDB_DB_MODE
  value: {{ .databaseMode | quote }}
{{- with .rdsLayout }}
- name: HOOPDB_RDS_LAYOUT
  value: {{ . | quote }}
{{- end }}
- name: HOOPDB_SUPABASE_SHIM
  value: {{ ternary "true" "false" (eq .supabaseShim true) | quote }}
- name: HOOPDB_RUNTIME_ROLE
  value: {{ .runtimeRole | quote }}
{{- if not (kindIs "invalid" .runtimeRoleLogin) }}
- name: HOOPDB_RUNTIME_ROLE_LOGIN
  value: {{ ternary "true" "false" .runtimeRoleLogin | quote }}
{{- end }}
{{- with .runtimeWorkloadRole }}
- name: HOOPDB_RUNTIME_WORKLOAD_ROLE
  value: {{ . | quote }}
{{- end }}
{{- if not (kindIs "invalid" .roleBootstrap) }}
- name: HOOPDB_ROLE_BOOTSTRAP
  value: {{ ternary "true" "false" .roleBootstrap | quote }}
{{- end }}
{{- with .functionBoundaryMode }}
- name: HOOPDB_FUNCTION_BOUNDARY_MODE
  value: {{ . | quote }}
{{- end }}
{{- if eq .allowBlockingIndexBuild true }}
- name: HOOPDB_ALLOW_BLOCKING_INDEX_BUILD
  value: "true"
{{- end }}
{{- end }}

{{- /* postgresCa as the chart uses it: the values, or the agent-relay chart-managed
RDS CA (global.rdsCa.bundle) when postgresCa names no CA source of its own
(_rds-ca.tpl). */ -}}
{{- define "sessions-pipeline-worker.postgresCa" -}}
{{- $ca := deepCopy (.Values.postgresCa | default dict) -}}
{{- $ca = mergeOverwrite $ca (include "sessions-pipeline-worker.rdsCa.apply" (dict "root" . "ca" $ca "path" "postgresCa" "fields" (dict "configMap" "configMap" "key" "key" "sha256" "sha256" "secret" "secret" "enabled" "enabled")) | fromJson) -}}
{{- toJson $ca -}}
{{- end -}}

{{- /* sessionAnalysis.postgresTls as the chart uses it: with profile custom-ca, the
chart-managed RDS CA when it names no caConfigMap of its own. */ -}}
{{- define "sessions-pipeline-worker.sessionAnalysisTls" -}}
{{- $t := deepCopy (dig "postgresTls" dict (.Values.sessionAnalysis | default dict) | default dict) -}}
{{- if eq (toString ($t.profile | default "")) "custom-ca" -}}
{{- $t = mergeOverwrite $t (include "sessions-pipeline-worker.rdsCa.apply" (dict "root" . "ca" $t "path" "sessionAnalysis.postgresTls" "fields" (dict "configMap" "caConfigMap" "key" "caKey" "sha256" "sha256")) | fromJson) -}}
{{- end -}}
{{- toJson $t -}}
{{- end -}}

{{- /* Optional Postgres server CA bundle (postgresCa.*). NODE_EXTRA_CA_CERTS adds the
mounted PEM to the roots node-pg verifies against for sslmode=verify-full. */ -}}
{{- define "sessions-pipeline-worker.postgresCaVolume" -}}
{{- $ca := include "sessions-pipeline-worker.postgresCa" . | fromJson -}}
- name: postgres-ca
{{- if $ca.configMap }}
  configMap:
    name: {{ $ca.configMap | quote }}
    items: [{ key: {{ $ca.key | quote }}, path: ca.crt }]
{{- else }}
  secret:
    secretName: {{ $ca.secret | quote }}
    # Public certificates, readable whatever the Pod's fsGroup is.
    defaultMode: 0444
    items: [{ key: {{ $ca.key | quote }}, path: ca.crt }]
{{- end }}
{{- end -}}

{{- /* Fail closed on a half-configured bundle: a name without enabled=true would
leave the certificate unverified while looking configured. */ -}}
{{- define "sessions-pipeline-worker.validatePostgresCa" -}}
{{- if not (kindIs "bool" (dig "enabled" false (.Values.postgresCa | default dict))) }}{{ fail "sessions-pipeline-worker: postgresCa.enabled must be a boolean" }}{{ end -}}
{{- $ca := include "sessions-pipeline-worker.postgresCa" . | fromJson -}}
{{- $enabled := dig "enabled" false $ca -}}
{{- $configMap := get $ca "configMap" | default "" | toString -}}
{{- $secret := get $ca "secret" | default "" | toString -}}
{{- if not $enabled -}}
{{- if or $configMap $secret }}{{ fail "sessions-pipeline-worker: postgresCa.configMap and postgresCa.secret require postgresCa.enabled=true; a CA name while disabled would leave the certificate unverified" }}{{ end -}}
{{- else -}}
{{- if eq (empty $configMap) (empty $secret) }}{{ fail "sessions-pipeline-worker: postgresCa.enabled=true requires exactly one of postgresCa.configMap or postgresCa.secret" }}{{ end -}}
{{- $ref := default $secret $configMap -}}
{{- if or (gt (len $ref) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?)*$" $ref)) }}{{ fail "sessions-pipeline-worker: postgresCa.configMap and postgresCa.secret must be a Kubernetes object name" }}{{ end -}}
{{- if not (regexMatch "^[A-Za-z0-9._-]+$" (get $ca "key" | default "" | toString)) }}{{ fail "sessions-pipeline-worker: postgresCa.key must be a Kubernetes data key" }}{{ end -}}
{{- range .Values.extraEnv }}{{ if eq (.name | default "") "NODE_EXTRA_CA_CERTS" }}{{ fail "sessions-pipeline-worker: extraEnv must not set NODE_EXTRA_CA_CERTS: postgresCa manages it" }}{{ end }}{{ end -}}
{{- range $n, $c := .Values.components }}{{ range ($c.env | default list) }}{{ if eq (.name | default "") "NODE_EXTRA_CA_CERTS" }}{{ fail (printf "sessions-pipeline-worker: components.%s.env must not set NODE_EXTRA_CA_CERTS: postgresCa manages it" $n) }}{{ end }}{{ end }}{{ end -}}
{{- end -}}
{{- end -}}
