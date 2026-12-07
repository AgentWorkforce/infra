{{/* work-groups-producer: validation and env. */}}

{{- define "sessions-pipeline-worker.validateWorkGroupsProducer" -}}
{{- $comp := index .Values.components "work-groups-producer" | default dict -}}
{{- $w := .Values.workGroupsProducer | default dict -}}
{{- if $comp.enabled -}}
{{- if ne (int $comp.replicas) 1 }}{{ fail "sessions-pipeline-worker: components.work-groups-producer.replicas must be 1" }}{{ end -}}
{{- if not (kindIs "bool" $w.run) }}{{ fail "sessions-pipeline-worker: workGroupsProducer.run must be true or false" }}{{ end -}}
{{- if not (kindIs "slice" $w.workspaces) }}{{ fail "sessions-pipeline-worker: workGroupsProducer.workspaces must be a list" }}{{ end -}}
{{- $n := $w.intervalSeconds -}}
{{- if not (or (kindIs "invalid" $n) (eq (toString $n) "")) }}{{ if not (and (or (kindIs "int" $n) (kindIs "int64" $n) (and (kindIs "float64" $n) (eq (floor $n) $n))) (ge (int64 $n) 1)) }}{{ fail "sessions-pipeline-worker: workGroupsProducer.intervalSeconds must be an integer >= 1" }}{{ end }}{{ end -}}
{{- end -}}
{{- /* Chart-managed producer names, refused in its own env list whether or not it is enabled.
READ_API_DIRECTORY_WORKSPACES is already refused in extraEnv by the advisor validation. */ -}}
{{- $reserved := list "WORK_GROUPS_PRODUCER_ENABLED" "WORK_GROUPS_PRODUCER_INTERVAL_SECONDS" "READ_API_DIRECTORY_WORKSPACES" -}}
{{- range (.Values.extraEnv | default list) }}{{ if has (.name | default "") (list "WORK_GROUPS_PRODUCER_ENABLED" "WORK_GROUPS_PRODUCER_INTERVAL_SECONDS") }}{{ fail (printf "sessions-pipeline-worker: extraEnv must not set %s: use workGroupsProducer.*" .name) }}{{ end }}{{ end -}}
{{- range ($comp.env | default list) }}{{ if has (.name | default "") $reserved }}{{ fail (printf "sessions-pipeline-worker: components.work-groups-producer.env must not set %s: use workGroupsProducer.*" .name) }}{{ end }}{{ end -}}
{{- end }}

{{- define "sessions-pipeline-worker.workGroupsProducerEnv" -}}
{{- $w := .Values.workGroupsProducer -}}
- { name: WORK_GROUPS_PRODUCER_ENABLED, value: {{ ternary "true" "false" $w.run | quote }} }
- { name: READ_API_DIRECTORY_WORKSPACES, value: {{ join "," $w.workspaces | quote }} }
{{- with $w.intervalSeconds }}
- { name: WORK_GROUPS_PRODUCER_INTERVAL_SECONDS, value: {{ int64 . | toString | quote }} }
{{- end }}
{{- end }}
