{{/* work-groups-producer: validation and env (relayhistory-pipeline src/work-groups-producer). */}}

{{- define "sessions-pipeline-worker.validateWorkGroupsProducer" -}}
{{- $comp := index .Values.components "work-groups-producer" | default dict -}}
{{- $w := .Values.workGroupsProducer | default dict -}}
{{- if $comp.enabled -}}
{{- $r := $comp.replicas -}}
{{- if not (and (or (kindIs "int" $r) (kindIs "int64" $r) (and (kindIs "float64" $r) (eq (floor $r) $r))) (has (int $r) (list 0 1))) }}{{ fail "sessions-pipeline-worker: components.work-groups-producer.replicas must be 1, or 0 to scale it down (the producer has no leader election and its census cursor is process-local)" }}{{ end -}}
{{- if not (kindIs "bool" $w.run) }}{{ fail "sessions-pipeline-worker: workGroupsProducer.run must be true or false" }}{{ end -}}
{{- if not (kindIs "slice" $w.workspaces) }}{{ fail "sessions-pipeline-worker: workGroupsProducer.workspaces must be a list" }}{{ end -}}
{{- range $w.workspaces }}{{ if not (and (kindIs "string" .) (ne . "")) }}{{ fail "sessions-pipeline-worker: workGroupsProducer.workspaces entries must be non-empty strings (workspace ids or \"*\")" }}{{ end }}{{ end -}}
{{- $n := $w.intervalSeconds -}}
{{- if not (or (kindIs "invalid" $n) (eq (toString $n) "")) }}{{ if not (and (or (kindIs "int" $n) (kindIs "int64" $n) (and (kindIs "float64" $n) (eq (floor $n) $n))) (ge (int64 $n) 1)) }}{{ fail "sessions-pipeline-worker: workGroupsProducer.intervalSeconds must be an integer >= 1" }}{{ end }}{{ end -}}
{{- end -}}
{{- /* Chart-managed producer names, refused whether or not the producer is enabled.
extraEnv reaches every worker; READ_API_DIRECTORY_WORKSPACES is also refused there by the advisor validation. */ -}}
{{- $reserved := list "WORK_GROUPS_PRODUCER_ENABLED" "WORK_GROUPS_PRODUCER_INTERVAL_SECONDS" "WORK_GROUPS_PRODUCER_RUN_ONCE" "READ_API_DIRECTORY_WORKSPACES" -}}
{{- range (.Values.extraEnv | default list) }}{{ if has (.name | default "") $reserved }}{{ fail (printf "sessions-pipeline-worker: extraEnv must not set %s: use workGroupsProducer.* (or coordinationAdvisor.* for the advisor's workspaces)" .name) }}{{ end }}{{ end -}}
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
