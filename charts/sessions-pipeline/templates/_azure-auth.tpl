{{/*
Azure Blob authentication for the ingest edge and the search indexer
(<component>.locker.azure.auth -> LOCKER_AZURE_AUTH):
  ""                 the Shared Key from locker.existingSecret[accountKeyKey], no mode rendered (unchanged)
  shared-key         the same key, mode pinned
  workload-identity  Microsoft Entra through AKS workload identity; no key (a key is refused)
  managed-identity   Entra through IMDS; no key (a key is refused)
  default            the services choose: a configured key, then a SAS socket, then workload identity env, then
                     managed identity; workloadIdentity.clientId opts the pod into the AKS webhook
  sas-socket         an operator-delivered SAS lease socket; no key
The AKS webhook injects AZURE_CLIENT_ID, AZURE_TENANT_ID, AZURE_FEDERATED_TOKEN_FILE and
AZURE_AUTHORITY_HOST; the chart never renders them. The full guide:
charts/sessions-pipeline/docs/azure-entra-auth.md.
*/}}

{{- define "sessions-pipeline.azureAuth.mode" -}}
{{- dig "azure" "auth" "" . -}}
{{- end -}}

{{- /* "true" when the component reads the Shared Key from locker.existingSecret (context: locker). */ -}}
{{- define "sessions-pipeline.azureAuth.keyed" -}}
{{- $mode := dig "azure" "auth" "" . -}}
{{- if or (has $mode (list "" "shared-key")) (and (eq $mode "default") .existingSecret) }}true{{ end -}}
{{- end -}}

{{- /* "true" when the pod opts into the AKS workload identity webhook: explicit
workload-identity, or default with a client id (context: locker). */ -}}
{{- define "sessions-pipeline.azureAuth.workloadIdentity" -}}
{{- $mode := dig "azure" "auth" "" . -}}
{{- if or (eq $mode "workload-identity") (and (eq $mode "default") (dig "azure" "workloadIdentity" "clientId" "" .)) }}true{{ end -}}
{{- end -}}

{{- /* The workload identity client id for the ServiceAccount annotation (context: locker). */ -}}
{{- define "sessions-pipeline.azureAuth.clientId" -}}
{{- if include "sessions-pipeline.azureAuth.workloadIdentity" . }}{{ dig "azure" "workloadIdentity" "clientId" "" . }}{{ end -}}
{{- end -}}

{{- /* The pod label the AKS workload identity webhook selects on (context: locker). */ -}}
{{- define "sessions-pipeline.azureAuth.podLabel" -}}
{{- if and (include "sessions-pipeline.azureAuth.workloadIdentity" .) (dig "azure" "workloadIdentity" "podLabel" true .) }}azure.workload.identity/use: "true"{{ end -}}
{{- end -}}

{{- /* Pod annotation carrying the client id, so a client id change rolls the pods:
the webhook injects AZURE_CLIENT_ID only when it admits a pod (context: locker). */ -}}
{{- define "sessions-pipeline.azureAuth.podAnnotation" -}}
{{- with include "sessions-pipeline.azureAuth.clientId" . }}agentworkforce.dev/azure-workload-identity-client-id: {{ . | quote }}{{ end -}}
{{- end -}}

{{- /* The locker values with workloadIdentity.clientId filled from a manual
azure.workload.identity/client-id ServiceAccount annotation when the value is
empty, so the pod label and rollout annotation follow the effective client id.
Usage: include ... (dict "locker" $c.locker "saAnnotations" map) | fromJson.
Use it for pods only; the ServiceAccount renders the explicit value. */ -}}
{{- define "sessions-pipeline.azureAuth.effectiveLocker" -}}
{{- $l := deepCopy (.locker | default dict) -}}
{{- $manual := get (.saAnnotations | default dict) "azure.workload.identity/client-id" | default "" -}}
{{- if and (eq ($l.provider | default "s3") "azure") $manual (not (dig "azure" "workloadIdentity" "clientId" "" $l)) -}}
{{- $az := get $l "azure" | default dict -}}
{{- $wi := get $az "workloadIdentity" | default dict -}}
{{- $_ := set $wi "clientId" $manual -}}
{{- $_ := set $az "workloadIdentity" $wi -}}
{{- $_ := set $l "azure" $az -}}
{{- end -}}
{{- toJson $l -}}
{{- end -}}

{{- /* LOCKER_AZURE_AUTH (Entra, shared-key, default) and the optional passthrough
(context: locker). sas-socket renders its own lines. */ -}}
{{- define "sessions-pipeline.azureAuth.env" -}}
{{- $mode := dig "azure" "auth" "" . -}}
{{- if and $mode (ne $mode "sas-socket") }}
- { name: LOCKER_AZURE_AUTH, value: {{ $mode | quote }} }
{{- end }}
{{- with dig "azure" "authorityHost" "" . }}
- { name: AZURE_AUTHORITY_HOST, value: {{ . | quote }} }
{{- end }}
{{- with dig "azure" "tokenScope" "" . }}
- { name: AZURE_STORAGE_TOKEN_SCOPE, value: {{ . | quote }} }
{{- end }}
{{- with dig "azure" "selfCheck" "" . }}
- { name: AZURE_STORAGE_SELF_CHECK, value: {{ . | quote }} }
{{- end }}
{{- end -}}

{{- /* Usage: include "sessions-pipeline.azureAuth.validate" (dict "name" "ingestEdge" "locker" $c.locker
"createSa" bool "saAnnotations" map "saName" string) */ -}}
{{- define "sessions-pipeline.azureAuth.validate" -}}
{{- $l := .locker -}}
{{- $mode := dig "azure" "auth" "" $l -}}
{{- $azure := eq ($l.provider | default "s3") "azure" -}}
{{- $wi := dig "azure" "workloadIdentity" dict $l | default dict -}}
{{- $clientId := $wi.clientId | default "" -}}
{{- if not (has $mode (list "" "default" "shared-key" "workload-identity" "managed-identity" "sas-socket")) }}{{ fail (printf "unexpected Azure authentication mode: %s.locker.azure.auth must be empty, default, shared-key, workload-identity, managed-identity or sas-socket" .name) }}{{ end -}}
{{- if and (not $azure) (or (and $mode (ne $mode "sas-socket")) $clientId (dig "azure" "tokenScope" "" $l) (dig "azure" "authorityHost" "" $l) (dig "azure" "selfCheck" "" $l)) }}{{ fail (printf "%s.locker.azure auth settings require %s.locker.provider=azure" .name .name) }}{{ end -}}
{{- if and (has $mode (list "workload-identity" "managed-identity")) $l.existingSecret }}{{ fail (printf "%s.locker.azure.auth=%s refuses a configured account key (the services fail with azure_auth_conflict): remove the key by setting %s.locker.existingSecret to \"\"" .name $mode .name) }}{{ end -}}
{{- if not (kindIs "bool" (dig "podLabel" true $wi)) }}{{ fail (printf "%s.locker.azure.workloadIdentity.podLabel must be true or false" .name) }}{{ end -}}
{{- if and $clientId (not (regexMatch "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$" (toString $clientId))) }}{{ fail (printf "%s.locker.azure.workloadIdentity.clientId must be the managed identity or app registration client id (a GUID)" .name) }}{{ end -}}
{{- if and $clientId (not (has $mode (list "workload-identity" "default"))) }}{{ fail (printf "%s.locker.azure.workloadIdentity.clientId requires %s.locker.azure.auth=workload-identity or default" .name .name) }}{{ end -}}
{{- if and (eq $mode "default") $clientId (not .saName) }}{{ fail (printf "%s.locker.azure.workloadIdentity.clientId requires a named ServiceAccount with a federated credential" .name) }}{{ end -}}
{{- range $k := list "tokenScope" "authorityHost" "selfCheck" }}{{ if not (kindIs "string" (dig "azure" $k "" $l)) }}{{ fail (printf "%s.locker.azure.%s must be a string (quote it: an unquoted off is YAML false)" $.name $k) }}{{ end }}{{ end -}}
{{- $has := hasKey (.saAnnotations | default dict) "azure.workload.identity/client-id" -}}
{{- /* Any mode: a chart-rendered client id would overwrite a manual annotation. */ -}}
{{- if and $clientId $has }}{{ fail (printf "%s: set the workload identity client id once, in locker.azure.workloadIdentity.clientId or the ServiceAccount annotations" .name) }}{{ end -}}
{{- if eq $mode "workload-identity" -}}
{{- if not .saName }}{{ fail (printf "%s.locker.azure.auth=workload-identity requires a named ServiceAccount with a federated credential (%s)" .name (ternary "serviceAccount.name" "serviceAccountName" (eq .name "searchIndexer"))) }}{{ end -}}
{{- if and .createSa (not $clientId) (not $has) }}{{ fail (printf "%s.locker.azure.auth=workload-identity needs %s.locker.azure.workloadIdentity.clientId (the azure.workload.identity/client-id ServiceAccount annotation)" .name .name) }}{{ end -}}
{{- end -}}
{{- with dig "azure" "tokenScope" "" $l }}{{ if not (regexMatch "^https://[^\\s?#@]+/\\.default$" (toString .)) }}{{ fail (printf "%s.locker.azure.tokenScope must be an https resource ending /.default (AZURE_STORAGE_TOKEN_SCOPE)" $.name) }}{{ end }}{{ end -}}
{{- with dig "azure" "authorityHost" "" $l }}{{ $port := regexFind ":[0-9]+/?$" (toString .) | trimPrefix ":" | trimSuffix "/" }}{{ if or (not (regexMatch "^https://[a-z0-9.-]+(:[0-9]{1,5})?/?$" (toString .))) (and $port (or (lt (atoi $port) 1) (gt (atoi $port) 65535))) }}{{ fail (printf "%s.locker.azure.authorityHost must be a bare https origin (AZURE_AUTHORITY_HOST)" $.name) }}{{ end }}{{ end -}}
{{- with dig "azure" "selfCheck" "" $l }}{{ if ne (toString .) "off" }}{{ fail (printf "%s.locker.azure.selfCheck must be empty or off (AZURE_STORAGE_SELF_CHECK)" $.name) }}{{ end }}{{ end -}}
{{- end -}}
