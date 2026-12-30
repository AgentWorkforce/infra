{{- define "relaygate.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "relaygate.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "relaygate.selectorLabels" -}}
app.kubernetes.io/name: {{ include "relaygate.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "relaygate.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "relaygate.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "relaygate.gateOnly" -}}
{{- if dig "relaygate" "gateOnly" "enabled" false (.Values.global | default dict) }}true{{ end -}}
{{- end }}

{{- /* The gate's Service name every chart derives when global.relaygate.gateOnly.serviceName is empty. */ -}}
{{- define "relaygate.gateOnly.defaultName" -}}
{{- ternary .Release.Name (printf "%s-relaygate" .Release.Name) (contains "relaygate" .Release.Name) | trunc 63 | trimSuffix "-" -}}
{{- end }}

{{- /* Gate-only: the internal Sessions listener (relaygate SESSIONS_PORT,
relaygate #28 or later) serves Sessions at its root with relay-control's
internal mint allowed. relay-control's SESSION_READ_API_URL must be an origin
without a path, so Control uses http://<this>.<ns>.svc.cluster.local:<port>
(relay-control.sessionReadApiUrl derives the same name and port from
global.relaygate.gateOnly). Never on an Ingress or NEG. */ -}}
{{- define "relaygate.sessionsServiceName" -}}
{{- printf "%s-sessions" (include "relaygate.fullname" . | trunc 54 | trimSuffix "-") -}}
{{- end }}

{{- define "relaygate.sessionsPort" -}}
{{- dig "relaygate" "gateOnly" "sessionsPort" 0 (.Values.global | default dict) | int -}}
{{- end }}

{{- /* Control-owned policy (global.relaygate.controlPolicy, agent-relay umbrella).
enabled: relay-control manages the policy (it gets relaygate's admin URL and
token and the policy secret); relaygate still reads its file, so the operator
can import it into Control. pull: relaygate then pulls it from relay-control
and the file and ConfigMap go away. */ -}}
{{- define "relaygate.controlPolicy" -}}
{{- dig "relaygate" "controlPolicy" dict (.Values.global | default dict) | default dict | toJson -}}
{{- end }}

{{- define "relaygate.controlPolicy.pull" -}}
{{- $cp := include "relaygate.controlPolicy" . | fromJson -}}
{{- if and (dig "enabled" false $cp) (dig "pull" false $cp) }}true{{ end -}}
{{- end }}

{{- /* relay-control's in-cluster policy route (relaygate docs/design/control-owned-policy.md). */ -}}
{{- define "relaygate.controlPolicy.url" -}}
{{- $cp := include "relaygate.controlPolicy" . | fromJson -}}
{{- $svc := dig "controlServiceName" "" $cp | default (printf "%s-relay-control" .Release.Name | trunc 63 | trimSuffix "-") -}}
{{- printf "http://%s.%s.svc.cluster.local:%d/internal/v1/relaygate/policy" $svc .Release.Namespace (int (dig "controlServicePort" 80 $cp)) -}}
{{- end }}

{{- /* RELAYGATE_ADMIN_TOKEN: the shared controlPolicy.adminToken when enabled
(relay-control uses the same Secret), else secrets.adminToken. */ -}}
{{- define "relaygate.adminToken" -}}
{{- $cp := include "relaygate.controlPolicy" . | fromJson -}}
{{- if dig "enabled" false $cp -}}
{{- dig "adminToken" dict $cp | toJson -}}
{{- else if .Values.secrets.adminToken.name -}}
{{- .Values.secrets.adminToken | toJson -}}
{{- else -}}
{{- "{}" -}}
{{- end -}}
{{- end }}

{{- /* Upstream verification (global.relaygate.upstreamAuth): relaygate signs
proxied Sessions requests. "enabled" without a current key fails the render. */ -}}
{{- define "relaygate.upstreamAuth" -}}
{{- dig "relaygate" "upstreamAuth" dict (.Values.global | default dict) | default dict | toJson -}}
{{- end }}

{{- /* A kid as a string: an unquoted number (YAML 1000000) would otherwise print as 1e+06. */ -}}
{{- define "relaygate.kid" -}}
{{- if or (kindIs "float64" .) (kindIs "int" .) (kindIs "int64" .) }}{{ printf "%.0f" (float64 .) }}{{ else }}{{ toString (. | default "") }}{{ end -}}
{{- end }}

{{- define "relaygate.validateUpstreamAuth" -}}
{{- $ua := include "relaygate.upstreamAuth" . | fromJson -}}
{{- $on := dig "enabled" false $ua -}}
{{- if not (kindIs "bool" $on) }}{{ fail "relaygate: global.relaygate.upstreamAuth.enabled must be true or false" }}{{ end -}}
{{- if $on }}
{{- if or (not (dig "privateKey" "name" "" $ua)) (not (dig "privateKey" "key" "" $ua)) }}{{ fail "relaygate: global.relaygate.upstreamAuth.enabled needs upstreamAuth.privateKey.name and privateKey.key (the Secret holding the Ed25519 private key, canonical base64 PKCS#8 DER)" }}{{ end -}}
{{- if not (regexMatch "^[A-Za-z0-9._-]{1,64}$" (include "relaygate.kid" (dig "kid" "" $ua))) }}{{ fail "relaygate: global.relaygate.upstreamAuth.kid is required: the signing key's id, 1-64 of A-Z a-z 0-9 . _ -" }}{{ end -}}
{{- $ttl := dig "ttlSeconds" 30 $ua -}}
{{- if or (not (or (kindIs "int" $ttl) (kindIs "int64" $ttl) (kindIs "float64" $ttl))) (ne (float64 $ttl) (float64 (int $ttl))) (lt (int $ttl) 5) (gt (int $ttl) 60) }}{{ fail "relaygate: global.relaygate.upstreamAuth.ttlSeconds must be a whole number of seconds from 5 to 60" }}{{ end -}}
{{- if not (trim .Values.proxy.sessionsUrl) }}{{ fail "relaygate: global.relaygate.upstreamAuth.enabled signs proxied Sessions requests; it needs proxy.sessionsUrl (the Sessions proxy)" }}{{ end -}}
{{- end }}
{{- end }}

{{- /* The session access writers' Secret references (secrets.session*Secret*),
keyed by the env var each sets: {name, key}, name empty when unset. */ -}}
{{- define "relaygate.sessionAccessWriters" -}}
{{- $refs := dict "sessionRecoverySecret" .Values.secrets.sessionRecoverySecret "sessionRecoverySecretPrevious" .Values.secrets.sessionRecoverySecretPrevious "sessionDefaultsSecret" .Values.secrets.sessionDefaultsSecret "sessionDefaultsSecretPrevious" .Values.secrets.sessionDefaultsSecretPrevious -}}
{{- $out := dict -}}
{{- range $env, $value := dict "RELAYGATE_SESSION_RECOVERY_SECRET" "sessionRecoverySecret" "RELAYGATE_SESSION_RECOVERY_SECRET_PREVIOUS" "sessionRecoverySecretPrevious" "RELAYGATE_SESSION_DEFAULTS_SECRET" "sessionDefaultsSecret" "RELAYGATE_SESSION_DEFAULTS_SECRET_PREVIOUS" "sessionDefaultsSecretPrevious" }}
{{- $ref := index $refs $value | default dict -}}
{{- if not (kindIs "map" $ref) }}{{ fail (printf "relaygate: secrets.%s must be {name, key}" $value) }}{{ end -}}
{{- $_ := set $out $env (dict "value" $value "name" (toString (dig "name" "" $ref | default "")) "key" (toString (dig "key" "" $ref | default ""))) -}}
{{- end -}}
{{- $out | toJson -}}
{{- end }}

{{- /* Session access writers: each set reference needs a key, a _PREVIOUS needs
its current secret, they need the internal Sessions listener (gate-only) and
the Sessions proxy, and no two relaygate secrets may share a Secret key
(relaygate refuses a writer secret equal to any other secret it holds). */ -}}
{{- define "relaygate.validateSessionAccessWriters" -}}
{{- $w := include "relaygate.sessionAccessWriters" . | fromJson -}}
{{- $any := false -}}
{{- range $env, $ref := $w }}
{{- if $ref.name }}
{{- $any = true -}}
{{- if not $ref.key }}{{ fail (printf "relaygate: secrets.%s.name needs secrets.%s.key" $ref.value $ref.value) }}{{ end -}}
{{- end }}
{{- end }}
{{- range $base := list "RELAYGATE_SESSION_RECOVERY_SECRET" "RELAYGATE_SESSION_DEFAULTS_SECRET" }}
{{- if and (index $w (printf "%s_PREVIOUS" $base)).name (not (index $w $base).name) }}{{ fail (printf "relaygate: secrets.%s (%s_PREVIOUS) needs secrets.%s (%s)" (index $w (printf "%s_PREVIOUS" $base)).value $base (index $w $base).value $base) }}{{ end -}}
{{- end }}
{{- if $any }}
{{- if not (trim .Values.proxy.sessionsUrl) }}{{ fail "relaygate: the session access writer secrets (secrets.sessionRecoverySecret, sessionDefaultsSecret and their *Previous) need proxy.sessionsUrl" }}{{ end -}}
{{- if not (include "relaygate.gateOnly" .) }}{{ fail "relaygate: the session access writer secrets (secrets.sessionRecoverySecret, sessionDefaultsSecret and their *Previous) need global.relaygate.gateOnly.enabled: their routes are served only on the internal Sessions listener (SESSIONS_PORT)" }}{{ end -}}
{{- /* The other secrets relaygate loads in this render (src/service-principals.ts compares the writers with these). */ -}}
{{- $named := dict "sessionsToken" .Values.secrets.sessionsToken "claimCheckToken" .Values.secrets.claimCheckToken "sessionsInternalSecret" .Values.secrets.sessionsInternalSecret -}}
{{- if trim .Values.proxy.relaycastUrl }}{{ $_ := set $named "relaycastWorkspaceKey" .Values.secrets.relaycastWorkspaceKey }}{{ $_ := set $named "relaygateSecret" .Values.secrets.relaygateSecret }}{{ end -}}
{{- if trim .Values.control.introspectUrl }}{{ $_ := set $named "relaycontrolIntrospectSecret" .Values.secrets.relaycontrolIntrospectSecret }}{{ end -}}
{{- $others := dict -}}
{{- range $name, $ref := $named }}
{{- $ref = $ref | default dict -}}
{{- if and (kindIs "map" $ref) (dig "name" "" $ref) }}{{ $_ := set $others (printf "%s/%s" (toString $ref.name) (toString (dig "key" "" $ref))) (printf "secrets.%s" $name) }}{{ end -}}
{{- end }}
{{- with include "relaygate.adminToken" . | fromJson }}{{ $_ := set $others (printf "%s/%s" (toString .name) (toString .key)) "the admin token (RELAYGATE_ADMIN_TOKEN)" }}{{ end -}}
{{- if include "relaygate.controlPolicy.pull" . }}{{ $_ := set $others (printf "%s/%s" (toString .Values.global.relaygate.controlPolicy.policySecret.name) (toString .Values.global.relaygate.controlPolicy.policySecret.key)) "global.relaygate.controlPolicy.policySecret" }}{{ end -}}
{{- $ua := include "relaygate.upstreamAuth" . | fromJson -}}
{{- if and (dig "enabled" false $ua) (dig "privateKey" "name" "" $ua) }}{{ $_ := set $others (printf "%s/%s" (toString $ua.privateKey.name) (toString (dig "privateKey" "key" "" $ua))) "global.relaygate.upstreamAuth.privateKey" }}{{ end -}}
{{- range $env, $ref := $w }}
{{- if $ref.name }}
{{- $id := printf "%s/%s" $ref.name $ref.key -}}
{{- with index $others $id }}{{ fail (printf "relaygate: secrets.%s must be a different Secret key from %s (%s): %s must differ from every other relaygate secret" $ref.value . $id $env) }}{{ end -}}
{{- $_ := set $others $id (printf "secrets.%s" $ref.value) -}}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{- /* control.sessionCreatedOrganizations: the session.created.v1 URL, on the introspection origin (relaygate
refuses any other with a client certificate). Empty when off. */ -}}
{{- define "relaygate.sessionCreatedUrl" -}}
{{- if .Values.control.sessionCreatedOrganizations }}{{ trimSuffix "/internal/v1/auth/introspect" (trim .Values.control.introspectUrl) }}/internal/v1/events/session-created{{ end -}}
{{- end }}
{{- define "relaygate.validateSessionCreated" -}}
{{- $orgs := .Values.control.sessionCreatedOrganizations | default list -}}
{{- if not (kindIs "slice" $orgs) }}{{ fail "relaygate: control.sessionCreatedOrganizations must be a list of organization UUIDs" }}{{ end -}}
{{- $ref := .Values.secrets.sessionCreatedSecret | default dict -}}
{{- if not (kindIs "map" $ref) }}{{ fail "relaygate: secrets.sessionCreatedSecret must be {name, key}" }}{{ end -}}
{{- if and (dig "name" "" $ref) (not $orgs) }}{{ fail "relaygate: secrets.sessionCreatedSecret needs control.sessionCreatedOrganizations" }}{{ end -}}
{{- if $orgs }}
{{- if not (and (eq (len $orgs) 1) (eq (toString (first $orgs)) "*")) }}{{ range $orgs }}{{ if not (regexMatch "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$" (toString .)) }}{{ fail "relaygate: control.sessionCreatedOrganizations must be lowercase organization UUIDs, or \"*\" alone" }}{{ end }}{{ end }}{{ end -}}
{{- if not (regexMatch "^https?://[^/?#]+/internal/v1/auth/introspect$" (trim .Values.control.introspectUrl)) }}{{ fail "relaygate: control.sessionCreatedOrganizations needs control.introspectUrl to be http(s)://<host>/internal/v1/auth/introspect, with no path prefix" }}{{ end -}}
{{- if or (not (dig "name" "" $ref)) (not (dig "key" "" $ref)) }}{{ fail "relaygate: control.sessionCreatedOrganizations needs secrets.sessionCreatedSecret.name and key" }}{{ end -}}
{{- if ne (include "relaygate.claimCheck" . | trim) "on" }}{{ fail "relaygate: control.sessionCreatedOrganizations needs claimCheck \"on\": without it no session start is ever sent" }}{{ end -}}
{{- $writers := include "relaygate.sessionAccessWriters" . | fromJson -}}
{{- if not (index $writers "RELAYGATE_SESSION_DEFAULTS_SECRET").name }}{{ fail "relaygate: control.sessionCreatedOrganizations needs secrets.sessionDefaultsSecret, with which relay-control writes the default" }}{{ end -}}
{{- $id := printf "%s/%s" (toString $ref.name) (toString $ref.key) -}}
{{- $others := dict "relaycastWorkspaceKey" .Values.secrets.relaycastWorkspaceKey "relaygateSecret" .Values.secrets.relaygateSecret "sessionsToken" .Values.secrets.sessionsToken "claimCheckToken" .Values.secrets.claimCheckToken "shepherdHistorySecret" .Values.secrets.shepherdHistorySecret "adminToken" .Values.secrets.adminToken "relaycontrolIntrospectSecret" .Values.secrets.relaycontrolIntrospectSecret "sessionsInternalSecret" .Values.secrets.sessionsInternalSecret "sessionRecoverySecret" .Values.secrets.sessionRecoverySecret "sessionRecoverySecretPrevious" .Values.secrets.sessionRecoverySecretPrevious "sessionDefaultsSecret" .Values.secrets.sessionDefaultsSecret "sessionDefaultsSecretPrevious" .Values.secrets.sessionDefaultsSecretPrevious "anthropicApiKey" .Values.secrets.anthropicApiKey -}}
{{- /* The same three that relaygate also loads from global.relaygate. */ -}}
{{- with include "relaygate.adminToken" . | fromJson }}{{ $_ := set $others "adminToken" . }}{{ end -}}
{{- if include "relaygate.controlPolicy.pull" . }}{{ $_ := set $others "controlPolicy.policySecret (global.relaygate)" (dict "name" .Values.global.relaygate.controlPolicy.policySecret.name "key" .Values.global.relaygate.controlPolicy.policySecret.key) }}{{ end -}}
{{- $ua := include "relaygate.upstreamAuth" . | fromJson -}}
{{- if dig "enabled" false $ua }}{{ $_ := set $others "upstreamAuth.privateKey (global.relaygate)" (dig "privateKey" dict $ua) }}{{ end -}}
{{- range $name, $other := $others }}
{{- if and (kindIs "map" $other) (dig "name" "" $other) (eq $id (printf "%s/%s" (toString $other.name) (toString (dig "key" "" $other)))) }}{{ fail (printf "relaygate: secrets.sessionCreatedSecret must be a different Secret key from %s" (ternary $name (printf "secrets.%s" $name) (contains "(global" $name))) }}{{ end -}}
{{- end }}
{{- end }}
{{- end }}

{{- /* "on" or "off". Unquoted YAML on/off arrive as booleans; anything else is refused, never defaulted. */ -}}
{{- define "relaygate.claimCheck" -}}
{{- $c := .Values.claimCheck -}}
{{- if kindIs "invalid" $c }}on
{{- else if kindIs "bool" $c }}{{ ternary "on" "off" $c }}
{{- else if and (kindIs "string" $c) (has $c (list "on" "off")) }}{{ $c }}
{{- else }}{{ fail "relaygate: claimCheck must be \"on\" or \"off\"" }}
{{- end }}
{{- end }}
{{- define "relaygate.validate" -}}
{{- if and (hasKey .Values "shepherdHistory") (not (kindIs "bool" .Values.shepherdHistory)) }}
{{- fail "relaygate: shepherdHistory must be a boolean" }}
{{- end }}
{{- if .Values.shepherdHistory }}
{{- $aud := trim .Values.control.sessionIngestAudience }}
{{- if not (trim .Values.secrets.claimCheckToken.name) }}
{{- fail "relaygate: shepherdHistory requires secrets.claimCheckToken.name" }}
{{- end }}
{{- if not (hasSuffix "/introspect" (trim .Values.control.introspectUrl)) }}
{{- fail "relaygate: shepherdHistory requires control.introspectUrl ending in /introspect" }}
{{- end }}
{{- /* Sessions routing uses a hostname, but the token audience binds the entire origin. */ -}}
{{- if not (regexMatch "^https://[a-z0-9.-]+(:[1-9][0-9]{0,4})?$" $aud) }}
{{- fail "relaygate: shepherdHistory requires a normalized HTTPS origin for control.sessionIngestAudience" }}
{{- end }}
{{- $port := int (trimPrefix ":" (regexFind ":[0-9]+$" $aud)) }}
{{- if or (gt $port 65535) (eq $port 443) (not (has (urlParse $aud).hostname .Values.proxy.sessionsHosts)) }}
{{- fail "relaygate: shepherdHistory requires a normalized HTTPS control.sessionIngestAudience matching proxy.sessionsHosts" }}
{{- end }}
{{- $sh := .Values.secrets.shepherdHistorySecret -}}
{{- if or (not (kindIs "map" $sh)) (ne (len $sh) 2) (not (kindIs "string" $sh.name)) (not (kindIs "string" $sh.key)) -}}
{{- fail "secrets.shepherdHistorySecret requires exactly name and key strings" -}}
{{- end -}}
{{- if or (gt (len $sh.name) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?([.][a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?)*$" $sh.name)) -}}
{{- fail "secrets.shepherdHistorySecret.name must be a Kubernetes Secret name" -}}
{{- end -}}
{{- if or (gt (len $sh.key) 253) (not (regexMatch "^[A-Za-z0-9._-]+$" $sh.key)) (eq $sh.key ".") (hasPrefix ".." $sh.key) -}}
{{- fail "secrets.shepherdHistorySecret.key must be a Kubernetes data key" -}}
{{- end -}}
{{- range $ref := list .Values.secrets.relaycastWorkspaceKey .Values.secrets.relaygateSecret .Values.secrets.sessionsToken .Values.secrets.claimCheckToken .Values.secrets.adminToken .Values.secrets.relaycontrolIntrospectSecret .Values.secrets.sessionsInternalSecret .Values.secrets.sessionRecoverySecret .Values.secrets.sessionRecoverySecretPrevious .Values.secrets.sessionDefaultsSecret .Values.secrets.sessionDefaultsSecretPrevious .Values.secrets.anthropicApiKey -}}
{{- if and (kindIs "map" $ref) (eq $ref.name $sh.name) }}{{ fail "secrets.shepherdHistorySecret needs a dedicated Secret" }}{{ end -}}
{{- end -}}
{{- $globalGate := (.Values.global | default dict).relaygate | default dict -}}
{{- range $ref := list (dig "controlPolicy" "adminToken" dict $globalGate) (dig "controlPolicy" "policySecret" dict $globalGate) (dig "upstreamAuth" "privateKey" dict $globalGate) -}}
{{- if and (kindIs "map" $ref) (eq $ref.name $sh.name) }}{{ fail "secrets.shepherdHistorySecret needs a dedicated Secret" }}{{ end -}}
{{- end -}}
{{- end }}
{{- if and (hasKey .Values "privateAdoption") (not (kindIs "invalid" .Values.privateAdoption)) (not (kindIs "bool" .Values.privateAdoption)) }}
{{- fail "relaygate: privateAdoption must be a boolean" }}
{{- end }}
{{- if and .Values.privateAdoption (include "relaygate.gateOnly" .) }}
{{- fail "relaygate: privateAdoption requires direct reads with gateOnly disabled" }}
{{- end }}
{{- $_ := include "relaygate.claimCheck" . -}}
{{- if and (hasKey .Values "claimCheckMint") (not (kindIs "invalid" .Values.claimCheckMint)) (not (kindIs "bool" .Values.claimCheckMint)) }}
{{- fail "relaygate: claimCheckMint must be a boolean" }}
{{- end }}
{{- if .Values.claimCheckMint }}
{{- if ne (include "relaygate.claimCheck" . | trim) "on" }}{{ fail "relaygate: claimCheckMint needs claimCheck \"on\"" }}{{ end }}
{{- if or (not (trim .Values.proxy.sessionsUrl)) (not .Values.secrets.sessionsInternalSecret.name) (not (trim .Values.control.introspectUrl)) (not (trim .Values.control.sessionIngestAudience)) }}
{{- fail "relaygate: claimCheckMint needs proxy.sessionsUrl, secrets.sessionsInternalSecret, control.introspectUrl and control.sessionIngestAudience" }}
{{- end }}
{{- end }}
{{- with .Values.secrets.claimCheckToken }}
{{- if and .name (or (not (trim $.Values.proxy.sessionsUrl)) (not (trim (default "" .key)))) }}
{{- fail "relaygate: claimCheckToken needs proxy.sessionsUrl and a Secret key" }}
{{- end }}
{{- end }}
{{- include "relaygate.validateUpstreamAuth" . -}}
{{- include "relaygate.validateSessionAccessWriters" . -}}
{{- include "relaygate.validateSessionCreated" . -}}
{{- $cp := include "relaygate.controlPolicy" . | fromJson -}}
{{- if dig "enabled" false $cp }}
{{- if not (include "relaygate.gateOnly" .) }}{{ fail "relaygate: global.relaygate.controlPolicy.enabled needs global.relaygate.gateOnly.enabled (relay-control manages the policy only on gate-only installs)" }}{{ end }}
{{- if or (not (dig "adminToken" "name" "" $cp)) (not (dig "adminToken" "key" "" $cp)) (not (dig "policySecret" "name" "" $cp)) (not (dig "policySecret" "key" "" $cp)) }}{{ fail "relaygate: global.relaygate.controlPolicy.enabled needs controlPolicy.adminToken and controlPolicy.policySecret ({name, key}): relaygate and relay-control share both" }}{{ end }}
{{- if and .Values.secrets.adminToken.name (or (ne .Values.secrets.adminToken.name $cp.adminToken.name) (ne .Values.secrets.adminToken.key $cp.adminToken.key)) }}{{ fail "relaygate: with global.relaygate.controlPolicy.enabled, RELAYGATE_ADMIN_TOKEN comes from controlPolicy.adminToken; leave secrets.adminToken empty or set it to the same Secret" }}{{ end }}
{{- if and (dig "policySecret" "name" "" $cp) (eq (dig "policySecret" "name" "" $cp) .Values.secrets.relaycontrolIntrospectSecret.name) (eq (dig "policySecret" "key" "" $cp) .Values.secrets.relaycontrolIntrospectSecret.key) }}{{ fail "relaygate: controlPolicy.policySecret must be a different secret from the introspection secret" }}{{ end }}
{{- else if dig "pull" false $cp }}
{{- fail "relaygate: global.relaygate.controlPolicy.pull needs controlPolicy.enabled" }}
{{- end }}
{{- if and (include "relaygate.controlPolicy.pull" .) .Values.existingConfigMap }}{{ fail "relaygate: global.relaygate.controlPolicy.pull pulls the policy from relay-control; existingConfigMap would be ignored, so leave it empty" }}{{ end }}
{{- if include "relaygate.gateOnly" . }}
{{- /* Gate-only (global.relaygate.gateOnly.enabled, agent-relay umbrella):
Relaycast and Sessions admit only relaygate, so a proxy or the Control
mapping left off would cut clients off instead of gating them. */ -}}
{{- $g := .Values.global.relaygate.gateOnly -}}
{{- $scope := dig "scope" "all" $g | default "all" | toString -}}
{{- if not (has $scope (list "all" "sessions")) }}{{ fail (printf "relaygate: global.relaygate.gateOnly.scope must be all or sessions, got %q" $scope) }}{{ end -}}
{{- if and (eq $scope "all") (not (trim .Values.proxy.relaycastUrl)) }}
{{- fail "relaygate: global.relaygate.gateOnly.enabled needs proxy.relaycastUrl, proxy.sessionsUrl, proxy.sessionsUploadUrl, proxy.sessionsReadUrl (the in-cluster Services) and proxy.sessionsHosts (the history host)" }}
{{- end }}
{{- if or (not (trim .Values.proxy.sessionsUrl)) (not (trim .Values.proxy.sessionsUploadUrl)) (not (trim .Values.proxy.sessionsReadUrl)) (not .Values.proxy.sessionsHosts) }}
{{- fail (printf "relaygate: global.relaygate.gateOnly.enabled needs %sproxy.sessionsUrl, proxy.sessionsUploadUrl, proxy.sessionsReadUrl (the in-cluster Services) and proxy.sessionsHosts (the history host)" (ternary "proxy.relaycastUrl, " "" (eq $scope "all"))) }}
{{- end }}
{{- if not (trim .Values.control.introspectUrl) }}
{{- fail "relaygate: global.relaygate.gateOnly.enabled needs control.introspectUrl, control.sessionIngestAudience and secrets.relaycontrolIntrospectSecret (dashboard and desktop callers reach Sessions through relaygate)" }}
{{- end }}
{{- $want := dig "serviceName" "" $g | default (include "relaygate.gateOnly.defaultName" .) -}}
{{- if ne $want (include "relaygate.fullname" .) }}
{{- fail (printf "relaygate: the Service is %s but global.relaygate.gateOnly.serviceName resolves to %s; set global.relaygate.gateOnly.serviceName to the Service name" (include "relaygate.fullname" .) $want) }}
{{- end }}
{{- if ne (int (dig "servicePort" 8080 $g)) (int .Values.service.port) }}
{{- fail "relaygate: global.relaygate.gateOnly.servicePort must equal service.port" }}
{{- end }}
{{- $sp := int (include "relaygate.sessionsPort" .) -}}
{{- /* The main listener always binds 8080 (PORT); service.port only remaps the Service. */ -}}
{{- if or (lt $sp 1) (gt $sp 65535) (eq $sp 8080) }}
{{- fail "relaygate: global.relaygate.gateOnly.enabled needs global.relaygate.gateOnly.sessionsPort (relaygate SESSIONS_PORT, e.g. 8081, not 8080, the main listener): relay-control reaches Sessions there at the root" }}
{{- end }}
{{- $peers := .Values.sessionsListener.controlFrom -}}
{{- if or (not (kindIs "slice" $peers)) (empty $peers) }}
{{- fail "relaygate: gate-only needs sessionsListener.controlFrom (the relay-control pods): an empty peer list would admit every source to the internal Sessions listener" }}
{{- end }}
{{- /* Every peer must select pods by label: no ipBlock, and no bare (or empty)
namespaceSelector, which would admit every pod in the selected namespaces. */ -}}
{{- range $peers }}
{{- if or (not (kindIs "map" .)) (empty .) }}{{ fail "relaygate: sessionsListener.controlFrom entries must be NetworkPolicy peers with selectors; an empty peer admits every source" }}{{ end -}}
{{- if hasKey . "ipBlock" }}{{ fail "relaygate: sessionsListener.controlFrom must select the relay-control pods by label, never an ipBlock" }}{{ end -}}
{{- if and (empty (dig "podSelector" "matchLabels" dict .)) (empty (dig "podSelector" "matchExpressions" list .)) }}{{ fail "relaygate: sessionsListener.controlFrom podSelector entries must name the relay-control pods by label (a namespaceSelector alone admits every pod it selects)" }}{{ end -}}
{{- end }}
{{- if .Values.nameOverride }}{{ fail "relaygate: nameOverride is unsupported with gate-only: the NetworkPolicies select app.kubernetes.io/name=relaygate" }}{{ end }}
{{- end }}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" (.Values.image.digest | default "")) }}
{{- fail "relaygate: image.digest is required (sha256:<64 hex>)" }}
{{- end }}
{{- if and (trim .Values.proxy.relaycastUrl) (or (not .Values.secrets.relaycastWorkspaceKey.name) (not .Values.secrets.relaygateSecret.name)) }}
{{- fail "relaygate: proxy.relaycastUrl needs secrets.relaycastWorkspaceKey.name and secrets.relaygateSecret.name" }}
{{- end }}
{{- if and (not (trim .Values.proxy.sessionsUrl)) (or (trim .Values.proxy.sessionsUploadUrl) (trim .Values.proxy.sessionsReadUrl) .Values.proxy.sessionsHosts) }}
{{- fail "relaygate: proxy.sessionsUploadUrl, sessionsReadUrl and sessionsHosts need proxy.sessionsUrl" }}
{{- end }}
{{- if and (not (trim .Values.proxy.sessionsUrl)) (or .Values.proxy.sessionsCorsOrigins .Values.secrets.sessionsInternalSecret.name) }}
{{- fail "relaygate: proxy.sessionsCorsOrigins and secrets.sessionsInternalSecret need proxy.sessionsUrl" }}
{{- end }}
{{- if and (not (trim .Values.control.introspectUrl)) (or (trim .Values.control.sessionIngestAudience) .Values.secrets.relaycontrolIntrospectSecret.name) }}
{{- fail "relaygate: control.sessionIngestAudience and secrets.relaycontrolIntrospectSecret need control.introspectUrl" }}
{{- end }}
{{- if and (trim .Values.control.introspectUrl) (or (not (trim .Values.control.sessionIngestAudience)) (not .Values.secrets.relaycontrolIntrospectSecret.name)) }}
{{- fail "relaygate: control.introspectUrl needs control.sessionIngestAudience and secrets.relaycontrolIntrospectSecret.name" }}
{{- end }}
{{- with .Values.proxy.sessionsHosts }}
{{- if or (not (trim $.Values.proxy.sessionsUploadUrl)) (not (trim $.Values.proxy.sessionsReadUrl)) }}
{{- fail "relaygate: proxy.sessionsHosts needs proxy.sessionsUploadUrl and proxy.sessionsReadUrl (the upstream Services, not the history origin that now points at relaygate)" }}
{{- end }}
{{- range $u := list $.Values.proxy.sessionsUploadUrl $.Values.proxy.sessionsReadUrl }}
{{- $h := first (splitList ":" (urlParse (trim $u)).host) | lower }}
{{- range $.Values.proxy.sessionsHosts }}
{{- if eq (lower .) $h }}
{{- fail (printf "relaygate: proxy.sessionsHosts lists %s, which is also an upstream (%s); requests would loop back to relaygate" . $u) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- /* The inline policy is checked only when relaygate reads it (not with
existingConfigMap, nor when it pulls its policy from relay-control). */ -}}
{{- if and (not .Values.existingConfigMap) (not (include "relaygate.controlPolicy.pull" .)) }}
{{- range .Values.policy.enrollmentKeys }}
{{- if not (regexMatch "^[a-f0-9]{64}$" (.sha256 | default "")) }}
{{- fail (printf "relaygate: enrollmentKeys[%s].sha256 must be the 64-hex sha256 of the key, never the key itself" (.id | default "?")) }}
{{- end }}
{{- end }}
{{- if and .Values.policy.classifier.model.enabled (not .Values.secrets.anthropicApiKey.name) }}
{{- fail "relaygate: policy.classifier.model.enabled needs secrets.anthropicApiKey.name" }}
{{- end }}
{{- end }}
{{- end }}
