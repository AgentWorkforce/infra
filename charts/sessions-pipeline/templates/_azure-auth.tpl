{{/*
Azure Blob authentication for the ingest edge and the search indexer
(<component>.locker.azure.auth -> LOCKER_AZURE_AUTH):
  ""                 the Shared Key from locker.existingSecret[accountKeyKey], no mode rendered (unchanged)
  shared-key         the same key, mode pinned
  workload-identity  Microsoft Entra through AKS workload identity; no key (a key is refused)
  managed-identity   Entra through IMDS; no key (a key is refused)
  default            the services choose: key if configured, then workload identity env, then managed identity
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

{{- /* The workload identity client id for the ServiceAccount annotation (context: locker). */ -}}
{{- define "sessions-pipeline.azureAuth.clientId" -}}
{{- if eq (dig "azure" "auth" "" .) "workload-identity" }}{{ dig "azure" "workloadIdentity" "clientId" "" . }}{{ end -}}
{{- end -}}

{{- /* The pod label the AKS workload identity webhook selects on (context: locker). */ -}}
{{- define "sessions-pipeline.azureAuth.podLabel" -}}
{{- if and (eq (dig "azure" "auth" "" .) "workload-identity") (dig "azure" "workloadIdentity" "podLabel" true .) }}azure.workload.identity/use: "true"{{ end -}}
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
{{- if and $clientId (ne $mode "workload-identity") }}{{ fail (printf "%s.locker.azure.workloadIdentity.clientId requires %s.locker.azure.auth=workload-identity" .name .name) }}{{ end -}}
{{- if eq $mode "workload-identity" -}}
{{- if not .saName }}{{ fail (printf "%s.locker.azure.auth=workload-identity requires a named ServiceAccount with a federated credential (%s)" .name (ternary "serviceAccount.name" "serviceAccountName" (eq .name "searchIndexer"))) }}{{ end -}}
{{- $has := hasKey (.saAnnotations | default dict) "azure.workload.identity/client-id" -}}
{{- if and .createSa (not $clientId) (not $has) }}{{ fail (printf "%s.locker.azure.auth=workload-identity needs %s.locker.azure.workloadIdentity.clientId (the azure.workload.identity/client-id ServiceAccount annotation)" .name .name) }}{{ end -}}
{{- if and $clientId $has }}{{ fail (printf "%s: set the workload identity client id once, in locker.azure.workloadIdentity.clientId or the ServiceAccount annotations" .name) }}{{ end -}}
{{- end -}}
{{- with dig "azure" "tokenScope" "" $l }}{{ if not (regexMatch "^https://[^\\s?#@]+/\\.default$" (toString .)) }}{{ fail (printf "%s.locker.azure.tokenScope must be an https resource ending /.default (AZURE_STORAGE_TOKEN_SCOPE)" $.name) }}{{ end }}{{ end -}}
{{- with dig "azure" "authorityHost" "" $l }}{{ if not (regexMatch "^https://[a-z0-9.-]+(:[0-9]{1,5})?/?$" (toString .)) }}{{ fail (printf "%s.locker.azure.authorityHost must be a bare https origin (AZURE_AUTHORITY_HOST)" $.name) }}{{ end }}{{ end -}}
{{- with dig "azure" "selfCheck" "" $l }}{{ if ne (toString .) "off" }}{{ fail (printf "%s.locker.azure.selfCheck must be empty or off (AZURE_STORAGE_SELF_CHECK)" $.name) }}{{ end }}{{ end -}}
{{- end -}}
