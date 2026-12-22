{{/* Keep operator data outside release values. No optional references or inline material. */}}
{{- define "relay-control.shepherdRef" -}}
{{- $ref := .ref -}}
{{- if or (not (kindIs "map" $ref)) (ne (len $ref) 2) (not (kindIs "string" $ref.name)) (not (kindIs "string" $ref.key)) -}}
{{- fail (printf "%s requires exactly name and key strings" .path) -}}
{{- end -}}
{{- if or (gt (len $ref.name) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?([.][a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" $ref.name)) -}}
{{- fail (printf "%s.name must be a Kubernetes object name" .path) -}}
{{- end -}}
{{- if or (gt (len $ref.key) 253) (not (regexMatch "^[A-Za-z0-9._-]+$" $ref.key)) (eq $ref.key ".") (hasPrefix ".." $ref.key) -}}
{{- fail (printf "%s.key must be a Kubernetes data key" .path) -}}
{{- end -}}
{{- end -}}

{{- define "relay-control.validateShepherds" -}}
{{- $s := .Values.shepherds -}}
{{- if and (not (kindIs "invalid" $s)) (not (kindIs "map" $s)) }}{{ fail "shepherds must be a map" }}{{ end -}}
{{- if $s -}}
{{- if omit $s "bindings" "githubApp" "history" }}{{ fail "shepherds accepts only bindings, githubApp and history" }}{{ end -}}
{{- include "relay-control.shepherdRef" (dict "ref" $s.bindings "path" "shepherds.bindings") -}}
{{- if not (dig "enabled" false (.Values.mcpEvents | default dict)) }}{{ fail "shepherds requires mcpEvents.enabled" }}{{ end -}}
{{- if eq .Values.image.digest "sha256:a0d6e0f9fe18e0a51de80522a56c71e13727ffe67428742f86edea5fd32478da" }}{{ fail "shepherds requires a newer Control image with repository shepherd support" }}{{ end -}}
{{- if hasKey $s "history" -}}
{{- $h := $s.history -}}
{{- if or (not (kindIs "map" $h)) (omit $h "gateSecret" "ingestSecret") }}{{ fail "invalid shepherds.history fields" }}{{ end -}}
{{- $other := include "relay-control.otherSecretNames" . | fromJson -}}
{{- $_ := set $other "introspection.tlsSecret" .Values.introspection.tlsSecret -}}
{{- range $key := list "gateSecret" "ingestSecret" -}}
{{- $ref := get $h $key -}}
{{- include "relay-control.shepherdRef" (dict "ref" $ref "path" (printf "shepherds.history.%s" $key)) -}}
{{- range $path, $name := $other -}}
{{- if and $name (eq $ref.name (toString $name)) }}{{ fail (printf "shepherds.history.%s needs a dedicated Secret distinct from %s" $key $path) }}{{ end -}}
{{- end -}}
{{- end -}}
{{- if eq $h.gateSecret.name $h.ingestSecret.name }}{{ fail "shepherds.history needs two distinct Secrets" }}{{ end -}}
{{- end -}}
{{- if hasKey $s "githubApp" -}}
{{- $app := $s.githubApp -}}
{{- if or (not (kindIs "map" $app)) (omit $app "id" "installationId" "privateKeySecret" "allowlist" "optionalReads") }}{{ fail "invalid shepherds.githubApp fields" }}{{ end -}}
{{- range $field := list "id" "installationId" -}}
{{- $value := index $app $field -}}
{{- if or (not (kindIs "string" $value)) (not (regexMatch "^[1-9][0-9]{0,19}$" $value)) }}{{ fail (printf "shepherds.githubApp.%s must be a positive decimal string" $field) }}{{ end -}}
{{- end -}}
{{- include "relay-control.shepherdRef" (dict "ref" $app.privateKeySecret "path" "shepherds.githubApp.privateKeySecret") -}}
{{- if eq $app.privateKeySecret.name .Values.existingSecret }}{{ fail "shepherds.githubApp.privateKeySecret needs a dedicated Secret" }}{{ end -}}
{{- include "relay-control.shepherdRef" (dict "ref" $app.allowlist "path" "shepherds.githubApp.allowlist") -}}
{{- if deepEqual $app.allowlist $s.bindings }}{{ fail "shepherds.githubApp.allowlist must be separate from bindings" }}{{ end -}}
{{- if hasKey $app "optionalReads" -}}
{{- if not (kindIs "slice" $app.optionalReads) }}{{ fail "shepherds.githubApp.optionalReads must be a list" }}{{ end -}}
{{- $seen := dict -}}
{{- range $read := $app.optionalReads -}}
{{- if or (not (has $read (list "actions" "deployments"))) (hasKey $seen $read) }}{{ fail "shepherds.githubApp.optionalReads accepts actions and deployments once each" }}{{ end -}}
{{- $_ := set $seen $read true -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
