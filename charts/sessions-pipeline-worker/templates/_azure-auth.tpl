{{/*
Azure Blob authentication (locker.provider=azure): Shared Key, a SAS lease
socket or Microsoft Entra (AKS workload identity or a managed identity).

The services read LOCKER_AZURE_AUTH (default/unset, shared-key,
workload-identity, managed-identity, sas-socket) and the runner
SESSION_ANALYSIS_AZURE_AUTH (the same modes but sas-socket). An explicit Entra
mode refuses a configured key (azure_auth_conflict), so the chart refuses it
at render time: switching to Entra means removing the key. On AKS the
workload identity webhook injects AZURE_CLIENT_ID, AZURE_TENANT_ID,
AZURE_FEDERATED_TOKEN_FILE and AZURE_AUTHORITY_HOST into pods labelled
azure.workload.identity/use=true whose ServiceAccount carries
azure.workload.identity/client-id; the chart never renders those variables.
*/}}

{{- /* The effective session-analysis mode: sessionAnalysis.azure.auth, else
locker.azure.auth. Empty means the legacy Shared Key file without an explicit
mode (today's rendering). */ -}}
{{- define "sessions-pipeline-worker.analysisAzureAuth" -}}
{{- $own := dig "azure" "auth" "" (.Values.sessionAnalysis | default dict) -}}
{{- $own | default (dig "azure" "auth" "" .Values.locker) -}}
{{- end }}

{{- /* "true" when session-analysis mounts the Shared Key file. */ -}}
{{- define "sessions-pipeline-worker.analysisAzureKeyed" -}}
{{- $mode := include "sessions-pipeline-worker.analysisAzureAuth" . -}}
{{- $ks := dig "azure" "accountKeySecret" dict (.Values.sessionAnalysis | default dict) | default dict -}}
{{- $configured := or $ks.name $ks.key .Values.secretKeys.lockerAzureAccountKey -}}
{{- if or (has $mode (list "" "shared-key")) (and (eq $mode "default") $configured) }}true{{ end -}}
{{- end }}

{{- /* The workload identity client id a pod's ServiceAccount carries: explicit
workload-identity, or default with a client id (the services then find the
webhook's env). Usage: (dict "mode" $mode "clientId" $id); "" when none. */ -}}
{{- define "sessions-pipeline-worker.azureClientId" -}}
{{- if or (eq (.mode | default "") "workload-identity") (and (eq (.mode | default "") "default") .clientId) }}{{ .clientId | default "" }}{{ end -}}
{{- end }}

{{- /* The worker pods' effective client id: locker.azure.workloadIdentity.clientId,
else a manual serviceAccount.annotations azure.workload.identity/client-id. */ -}}
{{- define "sessions-pipeline-worker.lockerClientId" -}}
{{- dig "azure" "workloadIdentity" "clientId" "" .Values.locker | default (get (.Values.serviceAccount.annotations | default dict) "azure.workload.identity/client-id") | default "" -}}
{{- end }}

{{- /* "true" when the pod opts into the AKS workload identity webhook. */ -}}
{{- define "sessions-pipeline-worker.azureUsesWorkloadIdentity" -}}
{{- if or (eq (.mode | default "") "workload-identity") (and (eq (.mode | default "") "default") .clientId) }}true{{ end -}}
{{- end }}

{{- /* The pod label the AKS workload identity webhook selects on. Usage:
include "sessions-pipeline-worker.azureWorkloadLabel" (dict "root" $ "mode" $mode "clientId" $id) */ -}}
{{- define "sessions-pipeline-worker.azureWorkloadLabel" -}}
{{- $v := .root.Values -}}
{{- if and (include "sessions-pipeline-worker.azureUsesWorkloadIdentity" .) (dig "azure" "workloadIdentity" "podLabel" true $v.locker) (not (hasKey ($v.podLabels | default dict) "azure.workload.identity/use")) }}
azure.workload.identity/use: "true"
{{- end }}
{{- end }}

{{- /* Pod annotation carrying the client id, so a client id change rolls the pods
(the webhook injects AZURE_CLIENT_ID only at admission). JSON map. */ -}}
{{- define "sessions-pipeline-worker.azureClientIdAnnotation" -}}
{{- with include "sessions-pipeline-worker.azureClientId" . }}{{ dict "agentworkforce.dev/azure-workload-identity-client-id" . | toJson }}{{ else }}{}{{ end -}}
{{- end }}

{{- /* ServiceAccount annotations: the given annotations plus the workload
identity client id. Usage: (dict "annotations" map "clientId" string) */ -}}
{{- define "sessions-pipeline-worker.azureSaAnnotations" -}}
{{- $a := deepCopy (.annotations | default dict) -}}
{{- with .clientId }}{{ $_ := set $a "azure.workload.identity/client-id" . }}{{ end -}}
{{- if $a }}{{ toYaml $a }}{{ end -}}
{{- end }}

{{- /* Optional process-wide Azure settings (context: locker values). */ -}}
{{- define "sessions-pipeline-worker.azurePassthroughEnv" -}}
{{- with dig "azure" "authorityHost" "" . }}
- { name: AZURE_AUTHORITY_HOST, value: {{ . | quote }} }
{{- end }}
{{- with dig "azure" "tokenScope" "" . }}
- { name: AZURE_STORAGE_TOKEN_SCOPE, value: {{ . | quote }} }
{{- end }}
{{- with dig "azure" "selfCheck" "" . }}
- { name: AZURE_STORAGE_SELF_CHECK, value: {{ . | quote }} }
{{- end }}
{{- end }}

{{- define "sessions-pipeline-worker.validateAzureAuth" -}}
{{- $v := .Values -}}
{{- $azure := eq ($v.locker.provider | default "s3") "azure" -}}
{{- $auth := dig "azure" "auth" "" $v.locker -}}
{{- $s := $v.sessionAnalysis | default dict -}}
{{- $analysisOwn := dig "azure" "auth" "" $s -}}
{{- $wi := dig "azure" "workloadIdentity" dict $v.locker | default dict -}}
{{- $clientId := $wi.clientId | default "" -}}
{{- $analysisClientId := dig "azure" "workloadIdentity" "clientId" "" $s -}}
{{- $guid := "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$" -}}
{{- if not (has $analysisOwn (list "" "default" "shared-key" "workload-identity" "managed-identity")) }}{{ fail "sessions-pipeline-worker: sessionAnalysis.azure.auth must be empty (follow locker.azure.auth), default, shared-key, workload-identity or managed-identity (the runner refuses sas-socket: azure_auth_invalid)" }}{{ end -}}
{{- if and (not $azure) (or $analysisOwn $clientId $analysisClientId (dig "azure" "tokenScope" "" $v.locker) (dig "azure" "authorityHost" "" $v.locker) (dig "azure" "selfCheck" "" $v.locker)) }}{{ fail "sessions-pipeline-worker: locker.azure.* and sessionAnalysis.azure.auth/workloadIdentity require locker.provider=azure" }}{{ end -}}
{{- if $azure -}}
{{- $analysisMode := ternary (include "sessions-pipeline-worker.analysisAzureAuth" .) "" (not (not $s.enabled)) -}}
{{- if has $auth (list "workload-identity" "managed-identity") -}}
{{- if $v.secretKeys.lockerAzureAccountKey }}{{ fail (printf "sessions-pipeline-worker: locker.azure.auth=%s refuses a configured account key (the services fail with azure_auth_conflict): remove the key by setting secretKeys.lockerAzureAccountKey to \"\"" $auth) }}{{ end -}}
{{- end -}}
{{- if and $s.enabled (has $analysisMode (list "workload-identity" "managed-identity")) -}}
{{- $ks := dig "azure" "accountKeySecret" dict $s | default dict -}}
{{- if or $ks.name $ks.key }}{{ fail (printf "sessions-pipeline-worker: session-analysis Azure auth %s refuses an account key file (the runner fails with azure_auth_conflict): remove sessionAnalysis.azure.accountKeySecret" $analysisMode) }}{{ end -}}
{{- end -}}
{{- if not (kindIs "bool" (dig "podLabel" true $wi)) }}{{ fail "sessions-pipeline-worker: locker.azure.workloadIdentity.podLabel must be true or false" }}{{ end -}}
{{- range $id := list $clientId $analysisClientId }}{{ if and $id (not (regexMatch $guid (toString $id))) }}{{ fail "sessions-pipeline-worker: azure workloadIdentity.clientId must be the managed identity or app registration client id (a GUID)" }}{{ end }}{{ end -}}
{{- if and $clientId (not (has $auth (list "workload-identity" "default"))) (not (has $analysisMode (list "workload-identity" "default"))) }}{{ fail "sessions-pipeline-worker: locker.azure.workloadIdentity.clientId requires locker.azure.auth=workload-identity or default (or a session-analysis runner in one of them)" }}{{ end -}}
{{- if and $analysisClientId (not (has $analysisMode (list "workload-identity" "default"))) }}{{ fail "sessions-pipeline-worker: sessionAnalysis.azure.workloadIdentity.clientId requires session-analysis in workload-identity or default (sessionAnalysis.enabled and sessionAnalysis.azure.auth or locker.azure.auth)" }}{{ end -}}
{{- $lockerWi := include "sessions-pipeline-worker.azureUsesWorkloadIdentity" (dict "mode" $auth "clientId" $clientId) -}}
{{- $analysisWi := and $s.enabled (include "sessions-pipeline-worker.azureUsesWorkloadIdentity" (dict "mode" $analysisMode "clientId" ($analysisClientId | default $clientId))) -}}
{{- $useLabel := get ($v.podLabels | default dict) "azure.workload.identity/use" -}}
{{- if and (or $lockerWi $analysisWi) (hasKey ($v.podLabels | default dict) "azure.workload.identity/use") (ne (toString $useLabel) "true") }}{{ fail "sessions-pipeline-worker: podLabels azure.workload.identity/use must be \"true\" with workload identity (the AKS webhook skips the pod otherwise)" }}{{ end -}}
{{- /* In any mode a chart-rendered client id would overwrite a manual annotation: refuse both. */ -}}
{{- if and $clientId $v.serviceAccount.create (include "sessions-pipeline-worker.azureClientId" (dict "mode" $auth "clientId" $clientId)) (hasKey ($v.serviceAccount.annotations | default dict) "azure.workload.identity/client-id") }}{{ fail "sessions-pipeline-worker: set the workload identity client id once: locker.azure.workloadIdentity.clientId or serviceAccount.annotations, not both" }}{{ end -}}
{{- if eq $auth "workload-identity" -}}
{{- if and $v.serviceAccount.create (not $clientId) (not (hasKey ($v.serviceAccount.annotations | default dict) "azure.workload.identity/client-id")) }}{{ fail "sessions-pipeline-worker: locker.azure.auth=workload-identity needs locker.azure.workloadIdentity.clientId (the azure.workload.identity/client-id ServiceAccount annotation)" }}{{ end -}}
{{- end -}}
{{- if $s.enabled -}}
{{- $saAnn := dig "serviceAccount" "annotations" dict $s | default dict -}}
{{- if and (include "sessions-pipeline-worker.azureClientId" (dict "mode" $analysisMode "clientId" ($analysisClientId | default $clientId))) (hasKey $saAnn "azure.workload.identity/client-id") }}{{ fail "sessions-pipeline-worker: set the session-analysis workload identity client id once: workloadIdentity.clientId or sessionAnalysis.serviceAccount.annotations, not both" }}{{ end -}}
{{- if and (eq $analysisMode "workload-identity") (not ($analysisClientId | default $clientId)) (not (hasKey $saAnn "azure.workload.identity/client-id")) }}{{ fail "sessions-pipeline-worker: session-analysis in workload-identity needs sessionAnalysis.azure.workloadIdentity.clientId (or locker.azure.workloadIdentity.clientId)" }}{{ end -}}
{{- end -}}
{{- range $k := list "tokenScope" "authorityHost" "selfCheck" }}{{ if not (kindIs "string" (dig "azure" $k "" $v.locker)) }}{{ fail (printf "sessions-pipeline-worker: locker.azure.%s must be a string (quote it: an unquoted off is YAML false)" $k) }}{{ end }}{{ end -}}
{{- with dig "azure" "tokenScope" "" $v.locker }}{{ if not (regexMatch "^https://[^\\s?#@]+/\\.default$" (toString .)) }}{{ fail "sessions-pipeline-worker: locker.azure.tokenScope must be an https resource ending /.default (AZURE_STORAGE_TOKEN_SCOPE)" }}{{ end }}{{ end -}}
{{- with dig "azure" "authorityHost" "" $v.locker }}{{ $port := regexFind ":[0-9]+/?$" (toString .) | trimPrefix ":" | trimSuffix "/" }}{{ if or (not (regexMatch "^https://[a-z0-9.-]+(:[0-9]{1,5})?/?$" (toString .))) (and $port (or (lt (atoi $port) 1) (gt (atoi $port) 65535))) }}{{ fail "sessions-pipeline-worker: locker.azure.authorityHost must be a bare https origin (AZURE_AUTHORITY_HOST)" }}{{ end }}{{ end -}}
{{- with dig "azure" "selfCheck" "" $v.locker }}{{ if ne (toString .) "off" }}{{ fail "sessions-pipeline-worker: locker.azure.selfCheck must be empty or off (AZURE_STORAGE_SELF_CHECK)" }}{{ end }}{{ end -}}
{{- /* The webhook owns the identity variables; the chart owns the passthrough ones. */ -}}
{{- $reserved := list -}}
{{- if or $lockerWi $analysisWi }}{{ $reserved = concat $reserved (list "AZURE_CLIENT_ID" "AZURE_TENANT_ID" "AZURE_FEDERATED_TOKEN_FILE" "AZURE_AUTHORITY_HOST") }}{{ end -}}
{{- range $k, $n := dict "authorityHost" "AZURE_AUTHORITY_HOST" "tokenScope" "AZURE_STORAGE_TOKEN_SCOPE" "selfCheck" "AZURE_STORAGE_SELF_CHECK" }}{{ if dig "azure" $k "" $v.locker }}{{ $reserved = append $reserved $n }}{{ end }}{{ end -}}
{{- range ($v.extraEnv | default list) }}{{ if has (.name | default "") $reserved }}{{ fail (printf "sessions-pipeline-worker: extraEnv must not set %s: the AKS workload identity webhook or locker.azure.* sets it" .name) }}{{ end }}{{ end -}}
{{- range $n, $c := $v.components }}{{ range ($c.env | default list) }}{{ if has (.name | default "") $reserved }}{{ fail (printf "sessions-pipeline-worker: components.%s.env must not set %s: the AKS workload identity webhook or locker.azure.* sets it" $n .name) }}{{ end }}{{ end }}{{ end -}}
{{- end -}}
{{- end }}
