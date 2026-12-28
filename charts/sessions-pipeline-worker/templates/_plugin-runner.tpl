{{- define "sessions-pipeline-worker.pluginRunner" -}}
{{- $p := dict -}}
{{- if hasKey .Values "pluginRunner" -}}
{{- $p = get .Values "pluginRunner" -}}
{{- if not (kindIs "map" $p) -}}
{{- fail "sessions-pipeline-worker: pluginRunner must be a mapping" -}}
{{- end -}}
{{- end -}}
{{- range $flag := list "enabled" "enqueueCompleted" "liveWrites" -}}
{{- if and (hasKey $p $flag) (not (kindIs "bool" (get $p $flag))) -}}
{{- fail (printf "sessions-pipeline-worker: pluginRunner.%s must be a boolean" $flag) -}}
{{- end -}}
{{- end -}}
{{- mergeOverwrite (dict "enabled" false "enqueueCompleted" false "liveWrites" false) $p | toJson -}}
{{- end -}}

{{- define "sessions-pipeline-worker.pluginRunnerEgressPeer" -}}
{{- if not (kindIs "map" .peer) -}}
{{- fail .error -}}
{{- end -}}
{{- $restricted := false -}}
{{- range $key := keys .peer -}}
{{- if not (has $key (list "ipBlock" "namespaceSelector" "podSelector")) -}}
{{- fail $.error -}}
{{- end -}}
{{- end -}}
{{- if hasKey .peer "ipBlock" -}}
{{- $ip := get .peer "ipBlock" -}}
{{- if or (ne (len .peer) 1) (not (kindIs "map" $ip)) -}}
{{- fail .error -}}
{{- end -}}
{{- $cidr := get $ip "cidr" -}}
{{- $restricted = and (kindIs "string" $cidr) (contains "/" $cidr) (not (regexMatch "/0+$" $cidr)) -}}
{{- else -}}
{{- range $selector := values .peer -}}
{{- if not (kindIs "map" $selector) -}}
{{- fail $.error -}}
{{- end -}}
{{- $restricted = or $restricted (not (empty (get $selector "matchLabels"))) (not (empty (get $selector "matchExpressions"))) -}}
{{- end -}}
{{- end -}}
{{- if not $restricted -}}
{{- fail .error -}}
{{- end -}}
{{- end -}}
