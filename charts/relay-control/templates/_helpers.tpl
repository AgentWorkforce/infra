{{- define "relay-control.name" -}}{{ default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}{{- end -}}
{{- define "relay-control.fullname" -}}{{ if .Values.fullnameOverride }}{{ .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}{{ else }}{{ printf "%s-%s" .Release.Name (include "relay-control.name" .) | trunc 63 | trimSuffix "-" }}{{ end }}{{- end -}}
{{- define "relay-control.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{ include "relay-control.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: agent-relay
{{- end -}}
{{- /* Job metadata labels: the runtime component label is replaced by
migration so `kubectl wait job -l app.kubernetes.io/component=migration`
(NOTES.txt) finds the Job. */ -}}
{{- define "relay-control.migrationLabels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/name: {{ include "relay-control.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: migration
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: agent-relay
{{- end -}}
{{- define "relay-control.selectorLabels" -}}
app.kubernetes.io/name: {{ include "relay-control.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: api
{{- end -}}
{{- define "relay-control.serviceAccountName" -}}{{ if .Values.serviceAccount.create }}{{ default (include "relay-control.fullname" .) .Values.serviceAccount.name }}{{ else }}{{ default "default" .Values.serviceAccount.name }}{{ end }}{{- end -}}
{{- define "relay-control.image" -}}
{{- $digest := required "image.digest is required; relay-control images must be pinned by sha256 digest" .Values.image.digest -}}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" $digest) }}{{ fail "image.digest must be sha256:<64 lowercase hex characters>" }}{{ end -}}
{{- printf "%s@%s" (required "image.repository is required; select the repository that published this digest" .Values.image.repository) $digest -}}
{{- end -}}
{{- /* Single-host mode (global.singleHost.host, set once on the agent-relay
umbrella): the API is served on that host under /cloud/api, /login and /api
next to the dashboard, so publicUrl is https://<host> and is derived instead
of set a second time. Desktop and the CLI log in against that same origin. */ -}}
{{- define "relay-control.singleHost" -}}{{ dig "singleHost" "host" "" (.Values.global | default dict) }}{{- end -}}
{{- define "relay-control.publicUrl" -}}
{{- $single := include "relay-control.singleHost" . -}}
{{- if $single }}{{ printf "https://%s" $single }}{{ else }}{{ .Values.publicUrl }}{{ end -}}
{{- end -}}
{{- define "relay-control.validateSingleHost" -}}
{{- $single := include "relay-control.singleHost" . -}}
{{- if $single }}
{{- if or (gt (len $single) 253) (regexMatch "(^|\\.)[0-9]+$" $single) (not (regexMatch "^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)*[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$" $single)) }}{{ fail "global.singleHost.host must be a lowercase DNS hostname (no scheme, port or path; labels of 1-63 characters that start and end with a letter or digit, not an IP address)" }}{{ end -}}
{{- if and .Values.publicUrl (ne (trimSuffix "/" .Values.publicUrl) (printf "https://%s" $single)) }}{{ fail (printf "publicUrl is derived from global.singleHost.host (https://%s); leave publicUrl empty" $single) }}{{ end -}}
{{- if .Values.ingress.enabled }}{{ fail "global.singleHost.host serves the API through the dashboard host's routes (/cloud/api, /login, /api); set ingress.enabled=false (relay-webapp.ingress or the agent-relay gkeIngress routes it)" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- define "relay-control.validate" -}}
{{- /* Control's config refuses a path on these service URLs, and crash-loops;
check what is rendered, including the gate-only SESSION_READ_API_URL. */ -}}
{{- if and .Values.services.sessionReadApiUrl (dig "relaygate" "gateOnly" "enabled" false (.Values.global | default dict)) (lt (int (dig "relaygate" "gateOnly" "sessionsPort" 0 (.Values.global | default dict))) 1) }}{{ fail "relay-control: global.relaygate.gateOnly.enabled needs global.relaygate.gateOnly.sessionsPort (relaygate's internal Sessions listener, SESSION_READ_API_URL)" }}{{ end -}}
{{- if include "relay-control.controlPolicy" . }}
{{- $cp := .Values.global.relaygate.controlPolicy -}}
{{- if or (not (dig "adminToken" "name" "" $cp)) (not (dig "adminToken" "key" "" $cp)) (not (dig "policySecret" "name" "" $cp)) (not (dig "policySecret" "key" "" $cp)) }}{{ fail "relay-control: global.relaygate.controlPolicy.enabled needs controlPolicy.adminToken and controlPolicy.policySecret ({name, key})" }}{{ end -}}
{{- if not (regexMatch "^https?://[^/?#@]+/?$" (include "relay-control.relaygateAdminUrl" .)) }}{{ fail "relay-control: SELFHOST_RELAYGATE_ADMIN_URL must be an http(s) origin with no path" }}{{ end -}}
{{- end -}}
{{- with include "relay-control.sessionReadApiUrl" . }}{{ if not (regexMatch "^https?://[^/?#@]+/?$" .) }}{{ fail (printf "relay-control: SESSION_READ_API_URL would be %s; it must be an http(s) origin with no path, credentials, query or fragment" .) }}{{ end }}{{ end -}}
{{- include "relay-control.historyUpload.validate" . -}}
{{- include "relay-control.validateAdapters" . -}}
{{- include "relay-control.validateRelaygateSessionAccess" . -}}
{{- $image := include "relay-control.image" . -}}
{{- if not (kindIs "invalid" .Values.selectedFeatures) -}}
{{- if not (kindIs "slice" .Values.selectedFeatures) }}{{ fail "selectedFeatures must be a list or null" }}{{ end -}}
{{- if ne (len .Values.selectedFeatures) (len (uniq .Values.selectedFeatures)) }}{{ fail "selectedFeatures must not contain duplicates" }}{{ end -}}
{{- range .Values.selectedFeatures }}{{ if not (has . (list "flows" "relayfile" "chief" "usage" "launch" "usage_people" "events_shim" "teams" "connect" "assistants")) }}{{ fail "selectedFeatures contains an unknown optional component" }}{{ end }}{{ end -}}
{{- end -}}
{{- $shares := .Values.sessionShares | default dict -}}
{{- if not (kindIs "map" $shares) }}{{ fail "sessionShares must be a map" }}{{ end -}}
{{- $sharesEnabled := false -}}
{{- if hasKey $shares "enabled" }}{{ $sharesEnabled = $shares.enabled }}{{ end -}}
{{- if kindIs "invalid" $sharesEnabled }}{{ $sharesEnabled = false }}{{ end -}}
{{- if not (kindIs "bool" $sharesEnabled) }}{{ fail "sessionShares.enabled must be a boolean" }}{{ end -}}
{{- $sharing := .Values.sharing -}}
{{- if kindIs "invalid" $sharing }}{{ $sharing = dict }}{{ end -}}
{{- if not (kindIs "map" $sharing) }}{{ fail "sharing must be a map" }}{{ end -}}
{{- /* Type checks come before any default: Sprig's default treats false, 0 and empty values as absent. */ -}}
{{- $mode := $sharing.defaultMode -}}
{{- if kindIs "invalid" $mode }}{{ $mode = "" }}{{ end -}}
{{- if not (kindIs "string" $mode) }}{{ fail "sharing.defaultMode must be a string: all, new or selected" }}{{ end -}}
{{- if and $mode (not (has $mode (list "all" "new" "selected"))) }}{{ fail (printf "sharing.defaultMode must be all, new or selected, not %q" $mode) }}{{ end -}}
{{- $roles := $sharing.overrideRoles -}}
{{- if kindIs "invalid" $roles }}{{ $roles = list }}{{ end -}}
{{- if not (kindIs "slice" $roles) }}{{ fail "sharing.overrideRoles must be a list of roles: owner, admin" }}{{ end -}}
{{- if ne (len $roles) (len (uniq $roles)) }}{{ fail "sharing.overrideRoles must not contain duplicates" }}{{ end -}}
{{- range $roles }}{{ if not (has . (list "owner" "admin")) }}{{ fail (printf "sharing.overrideRoles: %v is not owner or admin" .) }}{{ end }}{{ end -}}
{{- /* capturePolicyUploads: null (unset) renders nothing and Control uses report. */ -}}
{{- $capture := .Values.capturePolicyUploads -}}
{{- if and (not (kindIs "invalid" $capture)) (not (and (kindIs "string" $capture) (has $capture (list "report" "enforce")))) }}{{ fail (printf "capturePolicyUploads must be null (unset), report or enforce, not %v (SELFHOST_CAPTURE_POLICY_UPLOADS)" $capture) }}{{ end -}}
{{- /* mcpEvents: booleans only; the pump and the provider credential need the endpoint. */ -}}
{{- if and (not (kindIs "invalid" .Values.mcpEvents)) (not (kindIs "map" .Values.mcpEvents)) }}{{ fail "mcpEvents must be a map (enabled, pump.enabled)" }}{{ end -}}
{{- $mcpEvents := .Values.mcpEvents | default dict -}}
{{- /* Check the raw values: a default would turn 0 or "" into false. */ -}}
{{- if and (hasKey $mcpEvents "enabled") (not (kindIs "invalid" $mcpEvents.enabled)) (not (kindIs "bool" $mcpEvents.enabled)) }}{{ fail "mcpEvents.enabled must be true or false" }}{{ end -}}
{{- $mcpPump := $mcpEvents.pump -}}
{{- if and (not (kindIs "invalid" $mcpPump)) (not (kindIs "map" $mcpPump)) }}{{ fail "mcpEvents.pump must be a map with enabled: true or false" }}{{ end -}}
{{- if and (kindIs "map" $mcpPump) (hasKey $mcpPump "enabled") (not (kindIs "invalid" $mcpPump.enabled)) (not (kindIs "bool" $mcpPump.enabled)) }}{{ fail "mcpEvents.pump.enabled must be true or false" }}{{ end -}}
{{- if and (dig "pump" "enabled" false $mcpEvents) (not $mcpEvents.enabled) }}{{ fail "mcpEvents.pump.enabled requires mcpEvents.enabled (SELFHOST_MCP_EVENTS_PUMP requires SELFHOST_MCP_EVENTS=on)" }}{{ end -}}
{{- /* Images published before relay-control 35bb2bf (#420) do not mount the relay-events resource: the flag would
      render and the route would still answer 404. The chart's default (0.5.45) has it; the earlier default 0.5.35,
      still found as an image.digest override, does not. */ -}}
{{- if and $mcpEvents.enabled (has (.Values.image.digest | default "") (list "sha256:1cb5bd714e7c9f326cfe107544b8b7125207c80a7e556ab8debf78a8b2167ad9")) }}{{ fail "mcpEvents.enabled needs a relay-control image built from source 35bb2bf (relay-control #420) or later; image.digest is relay-control 0.5.35, which predates it and serves no /cloud/api/v1/mcp/relay-events. Remove the image.digest override to use the chart default (0.5.45), or set a published image that includes it." }}{{ end -}}
{{- include "relay-control.validateShepherds" . -}}
{{- $shepherds := .Values.shepherds | default dict -}}
{{- $tlsSecret := .Values.introspection.tlsSecret -}}
{{- if and (hasKey .Values.introspection "requireClientCert") (not (kindIs "bool" .Values.introspection.requireClientCert)) }}{{ fail "introspection.requireClientCert must be boolean" }}{{ end -}}
{{- if and .Values.introspection.requireClientCert (not $tlsSecret) }}{{ fail "introspection.requireClientCert requires tlsSecret" }}{{ end -}}
{{- if and (hasKey .Values.introspection "tlsSecret") (not (kindIs "string" $tlsSecret)) }}{{ fail "introspection.tlsSecret must be a Secret name" }}{{ end -}}
{{- if $tlsSecret -}}
{{- range $field := list "gateRelease" "ingestRelease" -}}
{{- $name := get $.Values.introspection $field -}}
{{- if or (not (kindIs "string" $name)) (and $name (or (gt (len $name) 53) (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?([.][a-z0-9]([-a-z0-9]*[a-z0-9])?)*$" $name)))) }}{{ fail (printf "introspection.%s must be a Helm release name" $field) }}{{ end -}}
{{- end -}}
{{- if or (gt (len $tlsSecret) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?([.][a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?)*$" $tlsSecret)) }}{{ fail "introspection.tlsSecret must be a Kubernetes Secret name" }}{{ end -}}
{{- if not (and (kindIs "bool" .Values.networkPolicy.enabled) .Values.networkPolicy.enabled) }}{{ fail "introspection.tlsSecret requires networkPolicy.enabled=true" }}{{ end -}}
{{- if or (eq (int .Values.server.port) 8443) (eq (int .Values.service.port) 8443) }}{{ fail "port 8443 is reserved for introspection.tlsSecret" }}{{ end -}}
{{- if not (or .Values.secretKeys.introspectSecret .Values.introspection.existingSecret) }}{{ fail "introspection.tlsSecret requires the introspection credential" }}{{ end -}}
{{- range $path, $name := include "relay-control.otherSecretNames" . | fromJson -}}
{{- if and $name (eq $tlsSecret (toString $name)) }}{{ fail (printf "introspection.tlsSecret needs a dedicated Secret distinct from %s" $path) }}{{ end -}}
{{- end -}}
{{- end -}}
{{- if and .Values.secretKeys.mcpProviderEventsToken (not $mcpEvents.enabled) }}{{ fail "secretKeys.mcpProviderEventsToken requires mcpEvents.enabled (Control reads the provider events credential only with SELFHOST_MCP_EVENTS=on)" }}{{ end -}}
{{- if ne (int .Values.replicaCount) 1 }}{{ fail "replicaCount must be 1: the self-host API pilot has process-local login/device rate limits and is not HA" }}{{ end -}}
{{- if not .Values.existingSecret }}{{ fail "existingSecret is required; inline credentials are not supported" }}{{ end -}}
{{- if not (kindIs "bool" .Values.services.relayauthEnabled) }}{{ fail "services.relayauthEnabled must be a boolean" }}{{ end -}}
{{- if not (kindIs "bool" .Values.services.sessionReadMintIncludeRole) }}{{ fail "services.sessionReadMintIncludeRole must be true or false" }}{{ end -}}
{{- /* services.sessionReadMintIncludeReaderKind: unset (null) renders nothing and
keeps Control's own rule; true or false render SESSION_READ_MINT_INCLUDE_READER_KIND.
true sends reader_kind on every read-token mint, which only relaygate accepts
(it reads and strips the field; the read API's strict mint schema refuses it),
so it needs gate-only and SESSION_READ_API_URL on relaygate's Sessions listener. */ -}}
{{- $rk := .Values.services.sessionReadMintIncludeReaderKind -}}
{{- if not (or (kindIs "invalid" $rk) (kindIs "bool" $rk)) }}{{ fail "services.sessionReadMintIncludeReaderKind must be true, false or unset (null)" }}{{ end -}}
{{- if eq (toString $rk) "true" }}
{{- $url := include "relay-control.sessionReadApiUrl" . -}}
{{- if or (not (dig "relaygate" "gateOnly" "enabled" false (.Values.global | default dict))) (not (regexMatch "^http://[a-z0-9]([-a-z0-9]*[a-z0-9])?-sessions\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?\\.svc\\.cluster\\.local:[0-9]+$" $url)) }}{{ fail (printf "services.sessionReadMintIncludeReaderKind=true needs global.relaygate.gateOnly.enabled and SESSION_READ_API_URL on relaygate's Sessions listener (http://<relaygate>-sessions.<ns>.svc.cluster.local:<port>), got %q: the read API refuses mint bodies that carry reader_kind" $url) }}{{ end -}}
{{- end }}
{{- $optionalSecretKeys := list "previousEncryptionKey" "internalToken" "telemetryInstallKey" "relaycastInternalSecret" "oidcClientSecret" "microsoftClientSecret" "smtpPassword" "passwordPepper" "introspectSecret" "sessionReadApiSecret" "setupKey" "mcpProviderEventsToken" "delegationSigningKey" "skipChatKey" -}}
{{- $signingKey := .Values.secretKeys.delegationSigningKey -}}
{{- $skipChatKey := .Values.secretKeys.skipChatKey -}}
{{- if and (not (kindIs "invalid" $signingKey)) (not (kindIs "string" $signingKey)) }}{{ fail "secretKeys.delegationSigningKey must be a Secret data key string" }}{{ end -}}
{{- if and (not (kindIs "invalid" $skipChatKey)) (not (kindIs "string" $skipChatKey)) }}{{ fail "secretKeys.skipChatKey must be a Secret data key string" }}{{ end -}}
{{- if and .Values.secretKeys.passwordPepper (eq (toString .Values.secretKeys.passwordPepper) (toString .Values.secretKeys.databaseMigrationsUrl)) }}{{ fail "secretKeys.passwordPepper must not name secretKeys.databaseMigrationsUrl" }}{{ end -}}
{{- if not .Values.services.relayauthEnabled }}{{ $optionalSecretKeys = append $optionalSecretKeys "relayauthApiKey" }}{{ end -}}
{{- range $name, $key := .Values.secretKeys }}{{ if and (has $name $optionalSecretKeys) (empty $key) }}{{ continue }}{{ end }}{{ if not (regexMatch "^[A-Za-z0-9._-]+$" (toString $key)) }}{{ fail (printf "secretKeys.%s must be a Kubernetes Secret data key" $name) }}{{ end }}{{ end -}}
{{- /* Every non-empty secretKeys.* value must name a distinct Secret key. The
API pod projects the runtime and optional keys by key name, so a collision
with databaseMigrationsUrl would mount the migration (owner) credential into
the API pod, and any other collision would feed one credential to two
settings. */ -}}
{{- $seenSecretKeys := dict -}}
{{- range $name := keys .Values.secretKeys | sortAlpha }}{{ $key := toString (index $.Values.secretKeys $name) }}{{ if empty $key }}{{ continue }}{{ end }}{{ if hasKey $seenSecretKeys $key }}{{ fail (printf "secretKeys.%s and secretKeys.%s both name Secret key %q: every secretKeys value must be distinct (a collision with databaseMigrationsUrl would mount the migration credential into the API pod)" (get $seenSecretKeys $key) $name $key) }}{{ end }}{{ $_ := set $seenSecretKeys $key $name }}{{ end -}}
{{- include "relay-control.validateRuntime" . -}}
{{- include "relay-control.validateSessionRead" . -}}
{{- include "relay-control.validateHistoryConnection" . -}}
{{- include "relay-control.validatePostgresCa" . -}}
{{- if and .Values.migrations.enabled (not (regexMatch "^[A-Za-z_][A-Za-z0-9_$]{0,62}$" .Values.database.runtimeRole)) }}{{ fail "database.runtimeRole must be a valid PostgreSQL role name when migrations are enabled" }}{{ end -}}
{{- include "relay-control.validateSingleHost" . -}}
{{- include "relay-control.validateIdentity" . -}}
{{- include "relay-control.validateIntegrations" . -}}
{{- if not (regexMatch "^https://[^/?#]+$" (include "relay-control.publicUrl" .)) }}{{ fail "publicUrl must be an HTTPS origin with no path" }}{{ end -}}
{{- $serviceUrls := dict "relaycastUrl" .Values.services.relaycastUrl -}}
{{- if ne .Values.services.relayhistoryBackend "native" }}{{ $_ := set $serviceUrls "relayhistoryUrl" .Values.services.relayhistoryUrl }}{{ end -}}
{{- if .Values.services.relayauthEnabled }}{{ $_ := set $serviceUrls "relayauthUrl" .Values.services.relayauthUrl }}{{ end -}}
{{- with .Values.services.sessionReadApiUrl }}{{ $_ := set $serviceUrls "sessionReadApiUrl" . }}{{ end -}}
{{- range $name, $url := $serviceUrls }}{{ if not (regexMatch "^https?://[^/?#]+$" $url) }}{{ fail (printf "services.%s must be an HTTP(S) origin with no path" $name) }}{{ end }}{{ end -}}
{{- $publicOriginPattern := "^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(:[0-9]{1,5})?$" -}}
{{- $publicUrls := dict "relaycastPublicUrl" .Values.services.relaycastPublicUrl -}}
{{- if ne .Values.services.relayhistoryBackend "native" }}{{ $_ := set $publicUrls "relayhistoryPublicUrl" .Values.services.relayhistoryPublicUrl }}{{ end -}}
{{- with .Values.services.sessionReadApiPublicUrl }}{{ $_ := set $publicUrls "sessionReadApiPublicUrl" . }}{{ end -}}
{{- range $name, $url := $publicUrls -}}
{{- if or (not (regexMatch $publicOriginPattern $url)) (regexMatch "(?i)\\.(localhost|local|internal|lan|invalid|test|example|home\\.arpa|onion)(:[0-9]{1,5})?$" $url) (regexMatch "(?i)\\.example\\.(com|net|org)(:[0-9]{1,5})?$" $url) }}{{ fail (printf "services.%s must be a public HTTPS origin with multi-label DNS and no credentials, path, query, or fragment" $name) }}{{ end -}}
{{- $portToken := regexFind ":[0-9]+$" $url -}}
{{- if and $portToken (or (lt (int (trimPrefix ":" $portToken)) 1) (gt (int (trimPrefix ":" $portToken)) 65535)) }}{{ fail (printf "services.%s port must be between 1 and 65535" $name) }}{{ end -}}
{{- end -}}
{{- if and .Values.networkPolicy.enabled (not .Values.networkPolicy.allowAllEgress) (empty .Values.networkPolicy.additionalEgress) }}{{ fail "networkPolicy.enabled with allowAllEgress=false requires networkPolicy.additionalEgress: restricted egress allows only same-namespace pods and DNS, which blocks the external PostgreSQL database and any RelayAuth, Relaycast or Relay History URL outside the namespace" }}{{ end -}}
{{- $skipCidrs := .Values.networkPolicy.skipChatCidrs -}}
{{- if and (not (kindIs "invalid" $skipCidrs)) (not (kindIs "slice" $skipCidrs)) }}
  {{- fail "networkPolicy.skipChatCidrs must be a list of provider CIDRs" }}
{{- end }}
{{- if and $skipChatKey .Values.networkPolicy.enabled (not .Values.networkPolicy.allowAllEgress) (empty $skipCidrs) }}
  {{- fail "networkPolicy.skipChatCidrs is required for Skip chat under restricted egress (api.anthropic.com TCP 443)" }}
{{- end }}
{{- range $cidr := $skipCidrs }}
  {{- if not (kindIs "string" $cidr) }}{{ fail "networkPolicy.skipChatCidrs requires CIDR strings" }}{{ end }}
  {{- $octet := "(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])" }}
  {{- $v4 := regexMatch (printf "^(%s[.]){3}%s/([1-9]|[12][0-9]|3[0-2])$" $octet $octet) $cidr }}
  {{- $v6 := false }}
  {{- if regexMatch "^[0-9a-fA-F:]+/([1-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$" $cidr }}
    {{- $ip := first (splitList "/" $cidr) }}
    {{- $parts := splitList "::" $ip }}
    {{- $groups := 0 }}
    {{- $valid := true }}
    {{- range $part := $parts }}
      {{- if $part }}
        {{- if not (regexMatch "^[0-9a-fA-F]{1,4}(:[0-9a-fA-F]{1,4})*$" $part) }}{{ $valid = false }}{{ end }}
        {{- $groups = add $groups (len (splitList ":" $part)) }}
      {{- end }}
    {{- end }}
    {{- /* A single :: must replace at least one of the eight groups. */}}
    {{- $v6 = and $valid (or (and (eq (len $parts) 1) (eq $groups 8)) (and (eq (len $parts) 2) (lt $groups 8))) }}
  {{- end }}
  {{- if not (or $v4 $v6) }}{{ fail "networkPolicy.skipChatCidrs requires explicit IP ranges with nonzero prefixes" }}{{ end }}
{{- end }}
{{- range .Values.networkPolicy.additionalEgress }}{{ if empty .to }}{{ fail "every networkPolicy.additionalEgress rule needs a non-empty to (an empty to matches every destination; use ipBlock 0.0.0.0/0 to allow any destination explicitly)" }}{{ end }}{{ end -}}
{{- range $key, $_ := include "relay-control.selectorLabels" . | fromYaml }}{{ if hasKey ($.Values.podLabels | default dict) $key }}{{ fail (printf "podLabels must not set selector label %s: the Deployment selector would no longer match its pods" $key) }}{{ end }}{{ end -}}
{{- if ne .Values.service.type "ClusterIP" }}{{ fail "service.type must be ClusterIP" }}{{ end -}}
{{- if .Values.ingress.enabled }}{{ if empty .Values.ingress.hosts }}{{ fail "ingress.enabled=true requires at least one host" }}{{ end }}{{ if not (has (urlParse (include "relay-control.publicUrl" .)).hostname .Values.ingress.hosts) }}{{ fail "ingress.hosts must include the publicUrl host" }}{{ end }}{{ if and (not .Values.ingress.externalTls) (empty .Values.ingress.tls) }}{{ fail "ingress.enabled=true requires ingress.tls unless externalTls=true" }}{{ end }}{{ if and .Values.networkPolicy.enabled (empty .Values.networkPolicy.ingressFrom) }}{{ fail "ingress with networkPolicy requires networkPolicy.ingressFrom" }}{{ end }}{{ end -}}
{{- /* extraEnv is appended to the API and migration containers. Reject names
the chart already sets, including duplicates inside extraEnv. */ -}}
{{- $managed := list
  "DATABASE_MIGRATIONS_URL_FILE" "PORT" "RELAYAUTH_URL" "RELAYCAST_PUBLIC_URL"
  "RELAYCAST_URL" "RELAYHISTORY_PUBLIC_URL" "RELAYHISTORY_URL" "SELFHOST_AUTO_JOIN_DOMAINS"
  "SELFHOST_BOOTSTRAP_ADMIN_EMAIL" "SELFHOST_BOOTSTRAP_ADMIN_NAME" "SELFHOST_BOOTSTRAP_ORG_NAME" "SELFHOST_BOOTSTRAP_WORKSPACE_NAME"
  "SELFHOST_DASHBOARD_URL" "SELFHOST_EMAIL_FROM" "SELFHOST_EMAIL_LOGIN" "SELFHOST_ENCRYPTION_KEY_ID"
  "SELFHOST_ENCRYPTION_PREVIOUS_KEY_ID" "SELFHOST_FLOWS_GCS_BUCKET" "SELFHOST_FLOWS_GCS_PREFIX" "SELFHOST_FLOWS_QUEUE_PING_MS"
  "SELFHOST_FLOWS_STORAGE" "SELFHOST_FLOWS_WORKER_RELAYCAST_URL" "SELFHOST_INVITE_TTL_HOURS"
  "SELFHOST_OIDC_ALLOWED_DOMAINS" "SELFHOST_OIDC_ALLOW_HTTP_ISSUER" "SELFHOST_OIDC_CLIENT_ID" "SELFHOST_OIDC_DISPLAY_NAME"
  "SELFHOST_OIDC_ISSUER" "SELFHOST_OIDC_REDIRECT_URL" "SELFHOST_OIDC_SCOPES" "SELFHOST_PUBLIC_URL"
  "SELFHOST_RUNTIME_DATABASE_ROLE" "SELFHOST_SMTP_HOST" "SELFHOST_SMTP_PORT" "SELFHOST_SMTP_SECURITY"
  "SELFHOST_SMTP_USERNAME" "SELFHOST_TELEMETRY_DEPLOYMENT" "SELFHOST_TELEMETRY_ENDPOINT" "SELFHOST_TELEMETRY_INSTALL_ID"
  "SELFHOST_TELEMETRY_LEVEL" "SELFHOST_TELEMETRY_PROBES" "SELFHOST_TELEMETRY_TRANSPORT" "DATABASE_URL_FILE"
  "RELAYAUTH_API_KEY_FILE" "RELAYCAST_INTERNAL_SECRET_FILE" "SELFHOST_BOOTSTRAP_TOKEN_FILE" "SELFHOST_ENCRYPTION_KEY_FILE"
  "SELFHOST_ENCRYPTION_PREVIOUS_KEY_FILE" "SELFHOST_INTERNAL_TOKEN_FILE" "SELFHOST_OIDC_CLIENT_SECRET_FILE" "SELFHOST_SMTP_PASSWORD_FILE"
  "RELAYCONTROL_INTROSPECTION_TLS_CERT_FILE" "RELAYCONTROL_INTROSPECTION_TLS_KEY_FILE" "RELAYCONTROL_INTROSPECTION_CLIENT_CA_FILE"
  "SELFHOST_TELEMETRY_INSTALL_KEY_FILE" "RELAYCONTROL_INTROSPECT_SECRET_FILE" "SESSION_READ_API_SECRET_FILE"
  "SELFHOST_PASSWORD_PEPPER_FILE" "SELFHOST_SETUP_KEY_FILE" "SELFHOST_SIGNIN_METHODS" "SELFHOST_TRUSTED_PROXIES"
  "SELFHOST_MICROSOFT_CLIENT_ID" "SELFHOST_MICROSOFT_TENANT" "SELFHOST_MICROSOFT_REDIRECT_URL" "SELFHOST_MICROSOFT_CLIENT_SECRET_FILE"
  "SESSION_READ_API_URL" "SESSION_READ_API_PUBLIC_URL" "SESSION_READ_API_MCP_READS" "SELFHOST_INTROSPECT_AUDIENCES" "SELFHOST_RELAYGATE_PUBLIC_URL" "SELFHOST_RELAYGATE_ADMIN_URL" "SELFHOST_RELAYGATE_ADMIN_TOKEN" "SELFHOST_RELAYGATE_POLICY_SECRET"
  "SELFHOST_DELEGATION_SIGNING_KEY_FILE" "SELFHOST_SKIP_CHAT_KEY" "SELFHOST_SKIP_CHAT_KEY_FILE"
  "RELAYHISTORY_BACKEND" "SESSION_ERASE_API_URL" "SESSION_ERASE_API_SECRET" "SESSION_SHARES_ENABLED" -}}
{{- if not (kindIs "invalid" .Values.selectedFeatures) }}{{ $managed = append $managed "SELFHOST_FEATURES" }}{{ end -}}
{{- /* relaygateSessionAccess owns the writer secrets (and their _FILE forms) whether or not they are set. */ -}}
{{- $managed = concat $managed (list "RELAYGATE_SESSION_RECOVERY_SECRET" "RELAYGATE_SESSION_RECOVERY_SECRET_FILE" "RELAYGATE_SESSION_DEFAULTS_SECRET" "RELAYGATE_SESSION_DEFAULTS_SECRET_FILE") -}}
{{- if .Values.services.sessionReadMintIncludeRole }}{{ $managed = append $managed "SESSION_READ_MINT_INCLUDE_ROLE" }}{{ end -}}
{{- if not (kindIs "invalid" .Values.services.sessionReadMintIncludeReaderKind) }}{{ $managed = append $managed "SESSION_READ_MINT_INCLUDE_READER_KIND" }}{{ end -}}
{{- if .Values.services.relayhistoryReadApiUrl }}{{ $managed = concat $managed (list "RELAYHISTORY_READ_API_URL" "RELAYHISTORY_READ_API_EVENTS") }}{{ end -}}
{{- /* The sharing.* values own these names whether or not they are set, so extraEnv cannot shadow or duplicate them. */ -}}
{{- $managed = concat $managed (list "SELFHOST_DEFAULT_SHARING_MODE" "SELFHOST_SHARING_MODE_OVERRIDE_ROLES") -}}
{{- /* capturePolicyUploads owns this name whether or not it is set. */ -}}
{{- $managed = append $managed "SELFHOST_CAPTURE_POLICY_UPLOADS" -}}
{{- /* mcpEvents owns these names whether or not it is set. */ -}}
{{- $managed = concat $managed (list "SELFHOST_MCP_EVENTS" "SELFHOST_MCP_EVENTS_PUMP" "SELFHOST_MCP_PROVIDER_EVENTS_TOKEN_FILE") -}}
{{- if (include "relay-control.postgresCa" . | fromJson).enabled }}{{ $managed = append $managed "NODE_EXTRA_CA_CERTS" }}{{ end -}}
{{- if .Values.desktopFeed.signingKeys.existingSecret }}{{ $managed = concat $managed (list "SELFHOST_DESKTOP_FEED_SIGNER" "SELFHOST_DESKTOP_FEED_KEY_FILES") }}{{ end -}}
{{- range $name := $managed }}{{ if hasSuffix "_FILE" $name }}{{ $managed = append $managed (trimSuffix "_FILE" $name) }}{{ end }}{{ end -}}
{{- range $src := list (include "relay-control.runtimeEnv" .) (include "relay-control.secretEnv" .) -}}
{{- range $item := $src | fromYamlArray }}{{ $managed = append $managed (toString $item.name) }}{{ end -}}
{{- end -}}
{{- if .Values.integrations -}}
{{- $integrationEnv := include "relay-control.integrationEnv" . -}}
{{- if $integrationEnv }}{{ range $item := $integrationEnv | fromYamlArray }}{{ $managed = append $managed (toString $item.name) }}{{ end }}{{ end -}}
{{- end -}}
{{- range .Values.extraEnv -}}
{{- if not (kindIs "map" .) }}{{ fail "every extraEnv entry must be an object" }}{{ end -}}
{{- if or (not (kindIs "string" .name)) (not .name) }}{{ fail "every extraEnv name must be a non-empty string" }}{{ end -}}
{{- if or (regexMatch "^(RELAYGATE_SHEPHERD_HISTORY_SECRET|RELAYHISTORY_SELFHOST_SHEPHERD_SECRET)(_FILE)?$" .name) (regexMatch "^SELFHOST_SHEPHERD_GITHUB_APP_" .name) (and $shepherds (eq .name "SELFHOST_REPO_SHEPHERDS")) }}{{ fail "shepherds API settings must not appear in extraEnv" }}{{ end -}}
{{- if regexMatch "^SELFHOST_HISTORY_UPLOAD_" .name }}{{ fail "SELFHOST_HISTORY_UPLOAD_* is managed by historyUpload" }}{{ end -}}
{{- if regexMatch "^SELFHOST_ANALYTICS_" .name }}{{ fail "SELFHOST_ANALYTICS_* is managed by analytics and must not appear in extraEnv" }}{{ end -}}
{{- if or (not (kindIs "string" .name)) (not (regexMatch "^[A-Za-z_][A-Za-z0-9_]*$" (toString .name))) }}{{ fail "extraEnv.name must be a valid environment variable string" }}{{ end -}}
{{- /* Provider hyphens become underscores; reserve unset OAuth names and raw secret FILE aliases. */ -}}
{{- if regexMatch "^SELFHOST_OAUTH_[A-Z0-9]([A-Z0-9_]*[A-Z0-9])?_(CLIENT_ID|CLIENT_SECRET|CLIENT_SECRET_FILE|SCOPES)$" .name }}{{ fail (printf "%s is managed by structured chart values and must not appear in extraEnv" .name) }}{{ end -}}
{{- if has (toString .name) $managed }}{{ fail (printf "%s is managed by structured chart values and must not appear in extraEnv" .name) }}{{ end -}}
{{- if ne (hasKey . "value") (not (hasKey . "valueFrom")) }}{{ fail "extraEnv requires exactly one of value or valueFrom" }}{{ end -}}
{{- if and (hasKey . "value") (not (kindIs "string" .value)) }}{{ fail "extraEnv.value must be a string; quote numbers and booleans" }}{{ end -}}
{{- if and (hasKey . "value") (regexMatch "(?i)(^|_)(SECRET|TOKEN|PASSWORD|CREDENTIAL|DSN|API_KEY|PRIVATE_KEY|ACCESS_KEY|ACCESS_KEY_ID|DATABASE_URL|DB_URL|HOOPDB_URL|POSTGRES_URL|POSTGRESQL_URL|PGPASSWORD)$" .name) }}{{ fail "sensitive extraEnv settings require valueFrom.secretKeyRef, never inline values" }}{{ end -}}
{{- if hasKey . "valueFrom" -}}
{{- if not (kindIs "map" .valueFrom) }}{{ fail "extraEnv valueFrom must be an object" }}{{ end -}}
{{- $fromKeys := keys .valueFrom -}}
{{- if ne (len $fromKeys) 1 }}{{ fail "extraEnv valueFrom must set exactly one of secretKeyRef, configMapKeyRef, fieldRef, or resourceFieldRef" }}{{ end -}}
{{- $fromKey := index $fromKeys 0 -}}
{{- if and (regexMatch "(?i)(^|_)(SECRET|TOKEN|PASSWORD|CREDENTIAL|DSN|API_KEY|PRIVATE_KEY|ACCESS_KEY|ACCESS_KEY_ID|DATABASE_URL|DB_URL|HOOPDB_URL|POSTGRES_URL|POSTGRESQL_URL|PGPASSWORD)$" .name) (ne $fromKey "secretKeyRef") }}{{ fail "sensitive extraEnv settings require valueFrom.secretKeyRef" }}{{ end -}}
{{- if not (has $fromKey (list "secretKeyRef" "configMapKeyRef" "fieldRef" "resourceFieldRef")) }}{{ fail "extraEnv valueFrom must set exactly one of secretKeyRef, configMapKeyRef, fieldRef, or resourceFieldRef" }}{{ end -}}
{{- $src := index .valueFrom $fromKey -}}
{{- if not (kindIs "map" $src) }}{{ fail (printf "extraEnv valueFrom.%s must be an object" $fromKey) }}{{ end -}}
{{- if or (eq $fromKey "secretKeyRef") (eq $fromKey "configMapKeyRef") -}}
{{- if or (not (kindIs "string" $src.name)) (not $src.name) (not (kindIs "string" $src.key)) (not $src.key) }}{{ fail (printf "extraEnv valueFrom.%s requires a non-empty string name and key" $fromKey) }}{{ end -}}
{{- end -}}
{{- if and (eq $fromKey "fieldRef") (or (not (kindIs "string" $src.fieldPath)) (not $src.fieldPath)) }}{{ fail "extraEnv valueFrom.fieldRef requires a non-empty string fieldPath" }}{{ end -}}
{{- if and (eq $fromKey "resourceFieldRef") (or (not (kindIs "string" $src.resource)) (not $src.resource)) }}{{ fail "extraEnv valueFrom.resourceFieldRef requires a non-empty string resource" }}{{ end -}}
{{- if and (eq $fromKey "resourceFieldRef") (hasKey $src "containerName") }}{{ fail "extraEnv resourceFieldRef.containerName is not supported because api and migrate share these settings" }}{{ end -}}
{{- if and $tlsSecret (eq $fromKey "secretKeyRef") (eq $src.name $tlsSecret) }}{{ fail "extraEnv must not reference introspection.tlsSecret" }}{{ end -}}
{{- with $shepherds -}}
{{- if and (eq $fromKey "secretKeyRef") .history (has $src.name (list .history.gateSecret.name .history.ingestSecret.name)) }}{{ fail "extraEnv must not reference API-only shepherd history Secrets" }}{{ end -}}
{{- if and (eq $fromKey "secretKeyRef") .githubApp (eq $src.name .githubApp.privateKeySecret.name) }}{{ fail "extraEnv must not reference the shepherd GitHub Secret" }}{{ end -}}
{{- if and (eq $fromKey "configMapKeyRef") (or (and (eq $src.name .bindings.name) (eq $src.key .bindings.key)) (and .githubApp (eq $src.name .githubApp.allowlist.name) (eq $src.key .githubApp.allowlist.key))) }}{{ fail "extraEnv must not reference an API-only shepherd ConfigMap key" }}{{ end -}}
{{- end -}}
{{- if and (eq $fromKey "secretKeyRef") $.Values.secretKeys.delegationSigningKey (eq $src.name $.Values.existingSecret) (eq $src.key $.Values.secretKeys.delegationSigningKey) }}{{ fail "extraEnv must not reference the API-only secretKeys.delegationSigningKey" }}{{ end -}}
{{- if and (eq $fromKey "secretKeyRef") $.Values.secretKeys.skipChatKey (eq $src.name $.Values.existingSecret) (eq $src.key $.Values.secretKeys.skipChatKey) }}{{ fail "extraEnv must not reference the API-only secretKeys.skipChatKey" }}{{ end -}}
{{- if and (eq $fromKey "secretKeyRef") (eq (toString $src.name) (toString $.Values.existingSecret)) (eq (toString $src.key) (toString $.Values.secretKeys.databaseMigrationsUrl)) }}{{ fail "extraEnv must not reference the migration credential secretKeys.databaseMigrationsUrl" }}{{ end -}}
{{- end -}}
{{- $managed = append $managed (toString .name) -}}
{{- end -}}
{{- end -}}
{{- /* Secret files mounted into the API pod: env name -> Secret data key.
Optional keys are left out while empty. */ -}}
{{- define "relay-control.secretFiles" -}}
{{- $files := dict "DATABASE_URL_FILE" .Values.secretKeys.databaseUrl "SELFHOST_BOOTSTRAP_TOKEN_FILE" .Values.secretKeys.bootstrapToken "SELFHOST_ENCRYPTION_KEY_FILE" .Values.secretKeys.encryptionKey -}}
{{- if .Values.services.relayauthEnabled }}{{ $_ := set $files "RELAYAUTH_API_KEY_FILE" .Values.secretKeys.relayauthApiKey }}{{ end -}}
{{- with .Values.secretKeys.previousEncryptionKey }}{{ $_ := set $files "SELFHOST_ENCRYPTION_PREVIOUS_KEY_FILE" . }}{{ end -}}
{{- with .Values.secretKeys.internalToken }}{{ $_ := set $files "SELFHOST_INTERNAL_TOKEN_FILE" . }}{{ end -}}
{{- with .Values.secretKeys.relaycastInternalSecret }}{{ $_ := set $files "RELAYCAST_INTERNAL_SECRET_FILE" . }}{{ end -}}
{{- with .Values.secretKeys.introspectSecret }}{{ $_ := set $files "RELAYCONTROL_INTROSPECT_SECRET_FILE" . }}{{ end -}}
{{- with .Values.secretKeys.sessionReadApiSecret }}{{ $_ := set $files "SESSION_READ_API_SECRET_FILE" . }}{{ end -}}
{{- with .Values.secretKeys.setupKey }}{{ $_ := set $files "SELFHOST_SETUP_KEY_FILE" . }}{{ end -}}
{{- if include "relay-control.mcpProviderEventsMounted" . }}{{ $_ := set $files "SELFHOST_MCP_PROVIDER_EVENTS_TOKEN_FILE" .Values.secretKeys.mcpProviderEventsToken }}{{ end -}}
{{- if and .Values.auth.oidc.issuer .Values.secretKeys.oidcClientSecret }}{{ $_ := set $files "SELFHOST_OIDC_CLIENT_SECRET_FILE" .Values.secretKeys.oidcClientSecret }}{{ end -}}
{{- if and .Values.auth.microsoft.clientId .Values.secretKeys.microsoftClientSecret }}{{ $_ := set $files "SELFHOST_MICROSOFT_CLIENT_SECRET_FILE" .Values.secretKeys.microsoftClientSecret }}{{ end -}}
{{- if and .Values.smtp.host .Values.smtp.username .Values.secretKeys.smtpPassword }}{{ $_ := set $files "SELFHOST_SMTP_PASSWORD_FILE" .Values.secretKeys.smtpPassword }}{{ end -}}
{{- if and (ne (include "relay-control.telemetryLevel" .) "off") .Values.secretKeys.telemetryInstallKey }}{{ $_ := set $files "SELFHOST_TELEMETRY_INSTALL_KEY_FILE" .Values.secretKeys.telemetryInstallKey }}{{ end -}}
{{- toJson $files -}}
{{- end -}}
{{- define "relay-control.secretEnv" -}}
{{- range $env, $key := include "relay-control.secretFiles" . | fromJson }}
- name: {{ $env }}
  value: /var/run/agent-relay/secrets/{{ $key }}
{{- end }}
{{- end -}}
{{- define "relay-control.secretItems" -}}
{{- range $key := include "relay-control.secretFiles" . | fromJson | values | sortAlpha | uniq }}
{{- if eq $key (toString $.Values.secretKeys.databaseMigrationsUrl) }}{{ fail "the API pod must never mount secretKeys.databaseMigrationsUrl" }}{{ end }}
- { key: {{ $key | quote }}, path: {{ $key | quote }} }
{{- end }}
{{- end -}}
{{- /* YAML 1.1 reads a bare off as false; treat it as "off". */ -}}
{{- /* telemetry.level as configured (validated against off|errors|full). */ -}}
{{- define "relay-control.telemetryConfiguredLevel" -}}
{{- $level := .Values.telemetry.level -}}
{{- if kindIs "bool" $level }}{{ ternary "on" "off" $level }}{{ else }}{{ $level | default "off" | toString | lower }}{{ end -}}
{{- end -}}
{{- /* True (non-empty) once the install is registered: any of installId,
secretKeys.telemetryInstallKey or endpoint is set. */ -}}
{{- define "relay-control.telemetryRegistered" -}}
{{- if or .Values.telemetry.installId .Values.secretKeys.telemetryInstallKey .Values.telemetry.endpoint }}true{{ end -}}
{{- end -}}
{{- /* Effective level: the configured level once the install is registered,
otherwise off. The default (errors) therefore takes effect only after the
operator supplies the registration; a partial registration fails the render. */ -}}
{{- define "relay-control.telemetryLevel" -}}
{{- if include "relay-control.telemetryRegistered" . }}{{ include "relay-control.telemetryConfiguredLevel" . }}{{ else }}off{{ end -}}
{{- end -}}
{{- /* True (non-empty) when the API sends telemetry over the network. */ -}}
{{- define "relay-control.telemetryEgress" -}}
{{- if and (ne (include "relay-control.telemetryLevel" .) "off") (eq (.Values.telemetry.transport | default "https") "https") }}true{{ end -}}
{{- end -}}
{{- /* Non-secret deployment shape for SELFHOST_TELEMETRY_DEPLOYMENT; the API
keeps only short keys, numbers, booleans and version-like strings.
telemetry.deployment is checked in validateRuntime before it is merged. */ -}}
{{- define "relay-control.telemetryDeployment" -}}
{{- $shape := dict "chart" .Chart.Name "chartVersion" .Chart.Version "appVersion" .Chart.AppVersion "replicas" 1 "flowsStorage" (.Values.flows.storage | default "postgres") "networkPolicy" (.Values.networkPolicy.enabled | default false) "ingress" (.Values.ingress.enabled | default false) -}}
{{- toJson (mergeOverwrite $shape (deepCopy (.Values.telemetry.deployment | default dict))) -}}
{{- end -}}
{{- define "relay-control.runtimeEnv" -}}
- { name: SELFHOST_ENCRYPTION_KEY_ID, value: {{ .Values.encryption.keyId | quote }} }
{{- with .Values.encryption.previousKeyId }}
- { name: SELFHOST_ENCRYPTION_PREVIOUS_KEY_ID, value: {{ . | quote }} }
{{- end }}
{{- with .Values.dashboardUrl }}
- { name: SELFHOST_DASHBOARD_URL, value: {{ . | quote }} }
{{- end }}
- { name: SELFHOST_FLOWS_STORAGE, value: {{ .Values.flows.storage | default "postgres" | quote }} }
{{- if eq (.Values.flows.storage | default "postgres") "gcs" }}
- { name: SELFHOST_FLOWS_GCS_BUCKET, value: {{ .Values.flows.gcsBucket | quote }} }
{{- with .Values.flows.gcsPrefix }}
- { name: SELFHOST_FLOWS_GCS_PREFIX, value: {{ . | quote }} }
{{- end }}
{{- end }}
{{- with .Values.flows.workerRelaycastUrl }}
- { name: SELFHOST_FLOWS_WORKER_RELAYCAST_URL, value: {{ . | quote }} }
{{- end }}
{{- if not (kindIs "invalid" .Values.flows.queuePingMs) }}{{ if ne (toString .Values.flows.queuePingMs) "" }}
- { name: SELFHOST_FLOWS_QUEUE_PING_MS, value: {{ int64 .Values.flows.queuePingMs | toString | quote }} }
{{- end }}{{ end }}
{{- if eq .Values.services.relayhistoryBackend "native" }}
- { name: RELAYHISTORY_BACKEND, value: native }
{{- end }}
{{- with include "relay-control.sessionReadApiUrl" . }}
- { name: SESSION_READ_API_URL, value: {{ . | quote }} }
{{- end }}
{{- with .Values.services.sessionReadApiPublicUrl }}
- { name: SESSION_READ_API_PUBLIC_URL, value: {{ . | quote }} }
{{- end }}
{{- if .Values.services.sessionReadApiMcpReads }}
- { name: SESSION_READ_API_MCP_READS, value: "true" }
{{- end }}
{{- if .Values.services.sessionReadMintIncludeRole }}
- { name: SESSION_READ_MINT_INCLUDE_ROLE, value: "true" }
{{- end }}
{{- if not (kindIs "invalid" .Values.services.sessionReadMintIncludeReaderKind) }}
- { name: SESSION_READ_MINT_INCLUDE_READER_KIND, value: {{ .Values.services.sessionReadMintIncludeReaderKind | toString | quote }} }
{{- end }}
{{- with .Values.introspection.audiences }}
- { name: SELFHOST_INTROSPECT_AUDIENCES, value: {{ join "," . | quote }} }
{{- end }}
{{- include "relay-control.identityEnv" . }}
{{- $level := include "relay-control.telemetryLevel" . }}
- { name: SELFHOST_TELEMETRY_LEVEL, value: {{ $level | quote }} }
- { name: SELFHOST_TELEMETRY_TRANSPORT, value: {{ .Values.telemetry.transport | default "https" | quote }} }
{{- if ne $level "off" }}
{{- with .Values.telemetry.endpoint }}
- { name: SELFHOST_TELEMETRY_ENDPOINT, value: {{ . | quote }} }
{{- end }}
- { name: SELFHOST_TELEMETRY_INSTALL_ID, value: {{ .Values.telemetry.installId | quote }} }
{{- with .Values.telemetry.probes }}
- name: SELFHOST_TELEMETRY_PROBES
  value: {{ $probes := list }}{{ range . }}{{ $probes = append $probes (printf "%s=%s" (toString .name) (toString .url)) }}{{ end }}{{ join "," $probes | quote }}
{{- end }}
- name: SELFHOST_TELEMETRY_DEPLOYMENT
  value: {{ include "relay-control.telemetryDeployment" . | quote }}
{{- end }}
{{- end -}}
{{- /* Fail-closed checks for the relaycontrol runtime contract (src/config.ts,
src/flows/config.ts, src/telemetry/config.ts): everything the API would refuse
at startup is refused at render time instead of crash-looping. */ -}}
{{- define "relay-control.validateRuntime" -}}
{{- $idPattern := "^[A-Za-z0-9_-]{1,64}$" -}}
{{- if not .Values.encryption.keyId }}{{ fail "encryption.keyId is required (SELFHOST_ENCRYPTION_KEY_ID): the non-secret id of secretKeys.encryptionKey" }}{{ end -}}
{{- if not (regexMatch $idPattern (toString .Values.encryption.keyId)) }}{{ fail "encryption.keyId must contain 1-64 URL-safe characters (A-Z a-z 0-9 _ -)" }}{{ end -}}
{{- if ne (empty .Values.encryption.previousKeyId) (empty .Values.secretKeys.previousEncryptionKey) }}{{ fail "encryption.previousKeyId and secretKeys.previousEncryptionKey must be set together (both or neither)" }}{{ end -}}
{{- with .Values.encryption.previousKeyId }}
{{- if not (regexMatch $idPattern (toString .)) }}{{ fail "encryption.previousKeyId must contain 1-64 URL-safe characters (A-Z a-z 0-9 _ -)" }}{{ end -}}
{{- if eq (toString .) (toString $.Values.encryption.keyId) }}{{ fail "encryption.previousKeyId must differ from encryption.keyId" }}{{ end -}}
{{- if eq $.Values.secretKeys.previousEncryptionKey $.Values.secretKeys.encryptionKey }}{{ fail "secretKeys.previousEncryptionKey must name a different Secret key than secretKeys.encryptionKey" }}{{ end -}}
{{- end -}}
{{- with .Values.dashboardUrl }}{{ if not (regexMatch "^https?://[^/?#@\\s]+(/[^?#\\s]*)?$" .) }}{{ fail "dashboardUrl must be an absolute http(s) URL without credentials, query or fragment" }}{{ end }}{{ end -}}
{{- $storage := .Values.flows.storage | default "postgres" -}}
{{- if not (has $storage (list "postgres" "gcs")) }}{{ fail "flows.storage must be postgres or gcs" }}{{ end -}}
{{- if and (eq $storage "gcs") (not .Values.flows.gcsBucket) }}{{ fail "flows.gcsBucket is required when flows.storage=gcs" }}{{ end -}}
{{- if and (ne $storage "gcs") (or .Values.flows.gcsBucket .Values.flows.gcsPrefix) }}{{ fail "flows.gcsBucket and flows.gcsPrefix apply only to flows.storage=gcs" }}{{ end -}}
{{- with .Values.flows.gcsBucket }}
{{- $bucket := toString . -}}
{{- if not (regexMatch "^[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]$" $bucket) }}{{ fail "flows.gcsBucket must be a GCS bucket name: 3-222 lowercase letters, digits, dots, dashes and underscores, starting and ending with a letter or digit" }}{{ end -}}
{{- if and (not (contains "." $bucket)) (gt (len $bucket) 63) }}{{ fail "flows.gcsBucket must be at most 63 characters unless it is a dotted name" }}{{ end -}}
{{- range $part := splitList "." $bucket }}{{ if or (empty $part) (gt (len $part) 63) (not (regexMatch "^[a-z0-9]([a-z0-9_-]*[a-z0-9])?$" $part)) }}{{ fail "flows.gcsBucket dotted components must each be 1-63 characters and start and end with a letter or digit" }}{{ end }}{{ end -}}
{{- if or (hasPrefix "goog" $bucket) (contains "google" $bucket) (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$" $bucket) }}{{ fail "flows.gcsBucket must not start with goog, contain google, or be an IP address" }}{{ end -}}
{{- end -}}
{{- with .Values.flows.workerRelaycastUrl }}{{ if not (regexMatch "^https?://[^/?#@\\s]+(/[^?#\\s]*)?$" .) }}{{ fail "flows.workerRelaycastUrl must be an absolute http(s) URL without credentials, query or fragment" }}{{ end }}{{ end -}}
{{- if not (kindIs "invalid" .Values.flows.queuePingMs) }}{{ if ne (toString .Values.flows.queuePingMs) "" }}
{{- if not (regexMatch "^[0-9]+$" (toString .Values.flows.queuePingMs)) }}{{ fail "flows.queuePingMs must be an integer from 1000 to 120000" }}{{ end -}}
{{- if or (lt (int64 .Values.flows.queuePingMs) 1000) (gt (int64 .Values.flows.queuePingMs) 120000) }}{{ fail "flows.queuePingMs must be an integer from 1000 to 120000" }}{{ end -}}
{{- end }}{{ end -}}
{{- if not (has (include "relay-control.telemetryConfiguredLevel" .) (list "off" "errors" "full")) }}{{ fail "telemetry.level must be off, errors, or full" }}{{ end -}}
{{- $level := include "relay-control.telemetryLevel" . -}}
{{- $transport := .Values.telemetry.transport | default "https" -}}
{{- if not (has $transport (list "https" "file")) }}{{ fail "telemetry.transport must be https or file" }}{{ end -}}
{{- with .Values.telemetry.endpoint }}{{ if not (regexMatch "^https://[^/?#@\\s]+(/[^?#\\s]*)?$" .) }}{{ fail "telemetry.endpoint must be an https URL without credentials, query or fragment" }}{{ end }}{{ end -}}
{{- with .Values.telemetry.installId }}{{ if not (regexMatch "^inst_[A-Za-z0-9]{8,64}$" .) }}{{ fail "telemetry.installId must look like inst_<8-64 alphanumerics>" }}{{ end }}{{ end -}}
{{- if ne $level "off" }}
{{- if not .Values.telemetry.installId }}{{ fail "telemetry.installId is required once telemetry is registered (secretKeys.telemetryInstallKey or endpoint set) unless telemetry.level is off" }}{{ end -}}
{{- if not .Values.secretKeys.telemetryInstallKey }}{{ fail "secretKeys.telemetryInstallKey is required once telemetry is registered (installId or endpoint set) unless telemetry.level is off" }}{{ end -}}
{{- if and (eq $transport "https") (not .Values.telemetry.endpoint) }}{{ fail "telemetry.endpoint is required for telemetry.transport=https once telemetry is registered, unless telemetry.level is off" }}{{ end -}}
{{- if and (eq $transport "https") .Values.networkPolicy.enabled (not .Values.networkPolicy.allowAllEgress) (empty .Values.telemetry.egressTo) }}{{ fail "telemetry.egressTo must not be empty: restricted egress would block the telemetry endpoint (list the ingest endpoint's addresses)" }}{{ end -}}
{{- end -}}
{{- $probeNames := list -}}
{{- range .Values.telemetry.probes }}
{{- $probeName := toString .name -}}
{{- if not (kindIs "string" .name) }}{{ fail "telemetry.probes[].name must be a string (quote numeric names)" }}{{ end -}}
{{- if not (regexMatch "^[a-z0-9][a-z0-9-]{0,39}$" $probeName) }}{{ fail "telemetry.probes[].name must be lowercase letters, digits and dashes (max 40)" }}{{ end -}}
{{- if has $probeName $probeNames }}{{ fail (printf "telemetry.probes has a duplicate entry for %s" $probeName) }}{{ end -}}
{{- $probeNames = append $probeNames $probeName -}}
{{- if not (regexMatch "^https?://[^/?#@,\\s]+(/[^#,\\s]*)?$" (toString .url)) }}{{ fail (printf "telemetry.probes %s url must be an http(s) URL without credentials, fragment or commas" $probeName) }}{{ end -}}
{{- end -}}
{{- /* telemetry.deployment: flat, non-secret additions only, mirroring the
API's sanitizeDeploymentShape (src/telemetry/config.ts) so nothing the API
would silently drop, and nothing that could carry data, is rendered. */ -}}
{{- $deployment := .Values.telemetry.deployment | default dict -}}
{{- if not (kindIs "map" $deployment) }}{{ fail "telemetry.deployment must be a map of short keys to scalar values" }}{{ end -}}
{{- if gt (len $deployment) 32 }}{{ fail "telemetry.deployment allows at most 32 keys" }}{{ end -}}
{{- $reservedShape := list "chart" "chartVersion" "appVersion" "replicas" "flowsStorage" "networkPolicy" "ingress" -}}
{{- range $key, $value := $deployment }}
{{- if not (regexMatch "^[A-Za-z][A-Za-z0-9_.-]{0,47}$" $key) }}{{ fail (printf "telemetry.deployment key %q must start with a letter and contain at most 48 letters, digits, dots, dashes and underscores" $key) }}{{ end -}}
{{- if has $key $reservedShape }}{{ fail (printf "telemetry.deployment.%s is rendered by the chart and must not be overridden" $key) }}{{ end -}}
{{- if kindIs "string" $value }}
{{- if or (not (regexMatch "^[A-Za-z0-9][A-Za-z0-9_.+:@/-]{0,79}$" $value)) (contains "//" $value) }}{{ fail (printf "telemetry.deployment.%s must be a short version-like string (letters, digits and _.+:@/-, max 80, no URLs)" $key) }}{{ end -}}
{{- else if not (or (kindIs "bool" $value) (kindIs "int" $value) (kindIs "int64" $value) (kindIs "float64" $value)) }}{{ fail (printf "telemetry.deployment.%s must be a string, number or boolean (nested maps, lists and nulls are not allowed)" $key) }}{{ end -}}
{{- end -}}
{{- if gt (len .Values.telemetry.probes) 20 }}{{ fail "telemetry.probes allows at most 20 entries" }}{{ end -}}
{{- end -}}
{{- /* Session read handoff and introspection (relaycontrol src/config.ts):
what the API would refuse at startup is refused at render time. */ -}}
{{- define "relay-control.validateSessionRead" -}}
{{- $s := .Values.services -}}
{{- $secret := .Values.secretKeys.sessionReadApiSecret -}}
{{- if not (kindIs "bool" $s.sessionReadApiMcpReads) }}{{ fail "services.sessionReadApiMcpReads must be a boolean" }}{{ end -}}
{{- if and (or $s.sessionReadApiUrl $s.sessionReadApiPublicUrl $secret) (not (and $s.sessionReadApiUrl $s.sessionReadApiPublicUrl $secret)) }}{{ fail "services.sessionReadApiUrl, services.sessionReadApiPublicUrl and secretKeys.sessionReadApiSecret must be set together" }}{{ end -}}
{{- if and $s.sessionReadApiMcpReads (not $secret) }}{{ fail "services.sessionReadApiMcpReads requires the session read API handoff (services.sessionReadApiUrl, services.sessionReadApiPublicUrl and secretKeys.sessionReadApiSecret)" }}{{ end -}}
{{- if not (has $s.relayhistoryBackend (list "legacy" "native")) }}{{ fail "services.relayhistoryBackend must be legacy or native" }}{{ end -}}
{{- if eq $s.relayhistoryBackend "native" -}}
{{- if or $s.relayhistoryReadApiUrl $s.relayhistoryReadApiEvents }}{{ fail "native History backend refuses the legacy direct-reader connection" }}{{ end -}}
{{- if $s.relayauthEnabled }}{{ fail "services.relayhistoryBackend=native requires services.relayauthEnabled=false: this mode has no RelayAuth" }}{{ end -}}
{{- if or $s.relayhistoryUrl $s.relayhistoryPublicUrl }}{{ fail "services.relayhistoryBackend=native takes the History origin from the session read API: leave services.relayhistoryUrl and services.relayhistoryPublicUrl empty" }}{{ end -}}
{{- if not $secret }}{{ fail "services.relayhistoryBackend=native requires the session read API handoff (services.sessionReadApiUrl, services.sessionReadApiPublicUrl and secretKeys.sessionReadApiSecret)" }}{{ end -}}
{{- if not (or .Values.secretKeys.introspectSecret .Values.introspection.existingSecret) }}{{ fail "services.relayhistoryBackend=native requires secretKeys.introspectSecret or introspection.existingSecret: the ingest edge authorizes uploads through introspection" }}{{ end -}}
{{- with .Values.introspection.audiences }}{{ if not (has $s.sessionReadApiPublicUrl .) }}{{ fail "introspection.audiences must include services.sessionReadApiPublicUrl with services.relayhistoryBackend=native" }}{{ end }}{{ end -}}
{{- end -}}
{{- $audiences := .Values.introspection.audiences -}}
{{- if not (kindIs "slice" ($audiences | default list)) }}{{ fail "introspection.audiences must be a list of http(s) origins" }}{{ end -}}
{{- if and $audiences (not (or .Values.secretKeys.introspectSecret .Values.introspection.existingSecret)) }}{{ fail "introspection.audiences requires secretKeys.introspectSecret or introspection.existingSecret: without it the introspection route answers 404" }}{{ end -}}
{{- range $audiences }}{{ if not (regexMatch "^https?://[^/?#@,\\s]+$" (toString .)) }}{{ fail "introspection.audiences entries must be http(s) origins without credentials, path, query or fragment" }}{{ end }}{{ end -}}
{{- end -}}
{{- define "relay-control.migrationPodTemplate" -}}
metadata:
  labels:
    app.kubernetes.io/name: {{ include "relay-control.name" . }}
    app.kubernetes.io/instance: {{ .Release.Name }}
    app.kubernetes.io/component: migration
spec:
  restartPolicy: Never
  serviceAccountName: {{ include "relay-control.serviceAccountName" . }}
  automountServiceAccountToken: false
  securityContext: {{ toYaml .Values.podSecurityContext | nindent 4 }}
  {{- with .Values.imagePullSecrets }}
  imagePullSecrets: {{ toYaml . | nindent 4 }}
  {{- end }}
  containers:
    - name: migrate
      image: {{ include "relay-control.image" . | quote }}
      imagePullPolicy: {{ .Values.image.pullPolicy }}
      command: {{ toYaml .Values.migrations.command | nindent 8 }}
      args: {{ toYaml .Values.migrations.args | nindent 8 }}
      securityContext: {{ toYaml .Values.containerSecurityContext | nindent 8 }}
      env:
        - name: DATABASE_MIGRATIONS_URL_FILE
          value: /var/run/agent-relay/secrets/{{ .Values.secretKeys.databaseMigrationsUrl }}
        - name: SELFHOST_RUNTIME_DATABASE_ROLE
          value: {{ .Values.database.runtimeRole | quote }}
        {{- if (include "relay-control.postgresCa" . | fromJson).enabled }}
        - { name: NODE_EXTRA_CA_CERTS, value: /etc/postgres-ca/ca.crt }
        {{- end }}
        {{- with .Values.extraEnv }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      volumeMounts:
        - { name: database, mountPath: /var/run/agent-relay/secrets, readOnly: true }
        - { name: tmp, mountPath: /tmp }
        {{- if (include "relay-control.postgresCa" . | fromJson).enabled }}
        - { name: postgres-ca, mountPath: /etc/postgres-ca, readOnly: true }
        {{- end }}
      resources: {{ toYaml .Values.resources | nindent 8 }}
  volumes:
    - name: database
      secret:
        secretName: {{ .Values.existingSecret }}
        defaultMode: 0440
        items:
          - key: {{ .Values.secretKeys.databaseMigrationsUrl | quote }}
            path: {{ .Values.secretKeys.databaseMigrationsUrl | quote }}
    - name: tmp
      emptyDir: { sizeLimit: 64Mi }
    {{- if (include "relay-control.postgresCa" . | fromJson).enabled }}
    {{- include "relay-control.postgresCaVolume" . | nindent 4 }}
    {{- end }}
{{- end -}}

{{- /* bootstrap-signup: first-boot bootstrap, OIDC, email links, SMTP and
invites (relaycontrol src/identity/config.ts). Nothing renders while the
blocks are empty, so existing renders are unchanged. */ -}}
{{- define "relay-control.identityEnv" -}}
{{- with .Values.bootstrap.orgName }}
- { name: SELFHOST_BOOTSTRAP_ORG_NAME, value: {{ . | quote }} }
- { name: SELFHOST_BOOTSTRAP_ADMIN_EMAIL, value: {{ $.Values.bootstrap.adminEmail | lower | quote }} }
{{- with $.Values.bootstrap.adminName }}
- { name: SELFHOST_BOOTSTRAP_ADMIN_NAME, value: {{ . | quote }} }
{{- end }}
{{- with $.Values.bootstrap.workspaceName }}
- { name: SELFHOST_BOOTSTRAP_WORKSPACE_NAME, value: {{ . | quote }} }
{{- end }}
{{- end }}
{{- with include "relay-control.loginLogoUrl" . }}
- { name: SELFHOST_LOGIN_LOGO_URL, value: {{ . | quote }} }
{{- end }}
{{- with (.Values.login | default dict).orgName }}
- { name: SELFHOST_LOGIN_ORG_NAME, value: {{ . | quote }} }
{{- end }}
{{- $oidc := .Values.auth.oidc }}
{{- with $oidc.issuer }}
- { name: SELFHOST_OIDC_ISSUER, value: {{ . | quote }} }
- { name: SELFHOST_OIDC_CLIENT_ID, value: {{ $oidc.clientId | quote }} }
{{- with $oidc.allowedDomains }}
- { name: SELFHOST_OIDC_ALLOWED_DOMAINS, value: {{ join "," . | lower | quote }} }
{{- end }}
{{- with $oidc.displayName }}
- { name: SELFHOST_OIDC_DISPLAY_NAME, value: {{ . | quote }} }
{{- end }}
{{- with $oidc.scopes }}
- { name: SELFHOST_OIDC_SCOPES, value: {{ . | quote }} }
{{- end }}
{{- with $oidc.redirectUrl }}
- { name: SELFHOST_OIDC_REDIRECT_URL, value: {{ . | quote }} }
{{- end }}
{{- if $oidc.allowHttpIssuer }}
- { name: SELFHOST_OIDC_ALLOW_HTTP_ISSUER, value: "true" }
{{- end }}
{{- end }}
{{- $ms := .Values.auth.microsoft }}
{{- with $ms.clientId }}
- { name: SELFHOST_MICROSOFT_CLIENT_ID, value: {{ . | quote }} }
{{- with $ms.tenant }}
- { name: SELFHOST_MICROSOFT_TENANT, value: {{ . | quote }} }
{{- end }}
{{- with $ms.redirectUrl }}
- { name: SELFHOST_MICROSOFT_REDIRECT_URL, value: {{ . | quote }} }
{{- end }}
{{- end }}
{{- with .Values.smtp.host }}
- { name: SELFHOST_SMTP_HOST, value: {{ . | quote }} }
- { name: SELFHOST_SMTP_PORT, value: {{ int64 (ternary 587 $.Values.smtp.port (or (kindIs "invalid" $.Values.smtp.port) (eq (toString $.Values.smtp.port) ""))) | toString | quote }} }
{{- with $.Values.smtp.security }}
- { name: SELFHOST_SMTP_SECURITY, value: {{ . | quote }} }
{{- end }}
{{- with $.Values.smtp.username }}
- { name: SELFHOST_SMTP_USERNAME, value: {{ . | quote }} }
{{- end }}
- { name: SELFHOST_EMAIL_FROM, value: {{ $.Values.smtp.from | quote }} }
{{- end }}
{{- if .Values.auth.emailLink.enabled }}
- { name: SELFHOST_EMAIL_LOGIN, value: "true" }
{{- end }}
{{- if .Values.auth.password.enabled }}
- { name: SELFHOST_SIGNIN_METHODS, value: {{ ternary "email_link,password" "password" (eq .Values.auth.emailLink.enabled true) | quote }} }
{{- end }}
{{- with include "relay-control.trustedProxies" . }}
- { name: SELFHOST_TRUSTED_PROXIES, value: {{ . | quote }} }
{{- end }}
{{- with .Values.auth.autoJoinDomains }}
- { name: SELFHOST_AUTO_JOIN_DOMAINS, value: {{ join "," . | lower | quote }} }
{{- end }}
{{- if not (kindIs "invalid" .Values.auth.inviteTtlHours) }}{{ if ne (toString .Values.auth.inviteTtlHours) "" }}
- { name: SELFHOST_INVITE_TTL_HOURS, value: {{ int64 .Values.auth.inviteTtlHours | toString | quote }} }
{{- end }}{{ end }}
{{- end -}}

{{- /* SELFHOST_TRUSTED_PROXIES: an explicit auth.trustedProxies, else 1 with
password sign-in (Control refuses to start without a value), else empty. */ -}}
{{- define "relay-control.trustedProxies" -}}
{{- $tp := .Values.auth.trustedProxies -}}
{{- if not (or (kindIs "invalid" $tp) (eq (toString $tp) "")) }}{{ int64 $tp }}{{ else if .Values.auth.password.enabled }}1{{ end -}}
{{- end -}}

{{- /* Sign-in logo: login.logoUrl, else the relay-webapp-hosted
global.branding.logo at <dashboard origin>/brand/<file>. The file name rule
matches relay-webapp.brandLogoFile. */ -}}
{{- define "relay-control.brandLogoFile" -}}
{{- $logo := dig "branding" "logo" dict (.Values.global | default dict) | default dict -}}
{{- if not (kindIs "map" $logo) }}{{ fail "global.branding.logo must be a map with svg, existingConfigMap, key or dashboardKey" }}{{ end -}}
{{- if $logo.svg }}logo.svg{{ else if $logo.existingConfigMap }}{{ $logo.key | default "logo.png" }}{{ end -}}
{{- end -}}
{{- define "relay-control.loginLogoUrl" -}}
{{- $login := .Values.login | default dict -}}
{{- if $login.logoUrl }}{{ $login.logoUrl }}{{ else -}}
{{- with include "relay-control.brandLogoFile" . -}}
{{- $single := include "relay-control.singleHost" $ -}}
{{- $origin := ternary (printf "https://%s" $single) (regexFind "^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]+" ($.Values.dashboardUrl | default "")) (ne $single "") -}}
{{- if not $origin }}{{ fail "global.branding.logo needs dashboardUrl (or global.singleHost.host) so the sign-in page can link <dashboard origin>/brand/<file>; or set login.logoUrl" }}{{ end -}}
{{- if not (hasPrefix "https://" $origin) }}{{ fail (printf "global.branding.logo: the sign-in logo must be https, but the dashboard origin is %s; serve the dashboard over https or set login.logoUrl" $origin) }}{{ end -}}
{{- printf "%s/brand/%s" $origin . -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "relay-control.validateIdentity" -}}
{{- $login := .Values.login | default dict -}}
{{- range $k, $v := $login }}{{ if not (has $k (list "logoUrl" "orgName")) }}{{ fail (printf "login.%s is not a setting (use logoUrl or orgName)" $k) }}{{ end }}{{ if not (or (kindIs "invalid" $v) (kindIs "string" $v)) }}{{ fail (printf "login.%s must be a string" $k) }}{{ end }}{{ end -}}
{{- with include "relay-control.loginLogoUrl" . }}{{ if or (gt (len .) 2048) (not (regexMatch "^https://[A-Za-z0-9\\[][^/?#@\\s\"'<>\\\\]*([/?#][^\\s\"'<>\\\\]*)?$" .)) }}{{ fail "login.logoUrl must be an absolute https URL with a host, without credentials, spaces, quotes or angle brackets (at most 2048 characters)" }}{{ end }}{{ end -}}
{{- with $login.orgName }}{{ if or (gt (len .) 200) (regexMatch "[[:cntrl:]]" .) }}{{ fail "login.orgName must be one line of at most 200 characters" }}{{ end }}{{ end -}}
{{- $email := "^[^@\\s<>()\",;:]+@[^@\\s<>()\",;:]+\\.[^@\\s<>()\",;:]+$" -}}
{{- $domain := "^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$" -}}
{{- $b := .Values.bootstrap -}}
{{- if ne (empty $b.orgName) (empty $b.adminEmail) }}{{ fail "bootstrap.orgName and bootstrap.adminEmail must be set together" }}{{ end -}}
{{- if $b.adminEmail }}{{ if not (regexMatch $email (toString $b.adminEmail)) }}{{ fail "bootstrap.adminEmail must be an email address" }}{{ end }}{{ end -}}
{{- if and $b.orgName (not .Values.secretKeys.relaycastInternalSecret) }}{{ fail "bootstrap.orgName requires secretKeys.relaycastInternalSecret (the Secret key holding relaycast's internal secret, e.g. relaycast-internal-secret): the API creates the default workspace's Relaycast workspace with it" }}{{ end -}}
{{- if and (or $b.adminName $b.workspaceName) (not $b.orgName) }}{{ fail "bootstrap.adminName and bootstrap.workspaceName need bootstrap.orgName and bootstrap.adminEmail" }}{{ end -}}
{{- $oidc := .Values.auth.oidc -}}
{{- $ms := .Values.auth.microsoft -}}
{{- $pw := .Values.auth.password | default dict -}}
{{- if and (hasKey $pw "enabled") (not (kindIs "invalid" $pw.enabled)) (not (kindIs "bool" $pw.enabled)) }}{{ fail "auth.password.enabled must be a boolean" }}{{ end -}}
{{- $tp := .Values.auth.trustedProxies -}}
{{- if not (or (kindIs "invalid" $tp) (eq (toString $tp) "")) }}{{ if or (not (regexMatch "^[0-9]{1,2}$" (toString $tp))) (kindIs "bool" $tp) }}{{ fail "auth.trustedProxies must be an integer from 0 to 99 (or null)" }}{{ end }}{{ end -}}
{{- if and .Values.secretKeys.setupKey (not $pw.enabled) }}{{ fail "secretKeys.setupKey requires auth.password.enabled: the setup key signs the first admin in through password sign-in" }}{{ end -}}
{{- if and (or $b.orgName $oidc.issuer $ms.clientId .Values.auth.emailLink.enabled $pw.enabled .Values.smtp.host) (not .Values.dashboardUrl) (not (include "relay-control.singleHost" .)) }}{{ fail "dashboardUrl is required with bootstrap, auth.oidc, auth.microsoft, auth.emailLink, auth.password or smtp (outside single-host mode): sign-in and invite links land on the dashboard origin, where the session cookie must be set" }}{{ end -}}
{{- if $oidc.issuer }}
{{- if not (regexMatch (ternary "^https?://[^?#@\\s]+$" "^https://[^?#@\\s]+$" (eq $oidc.allowHttpIssuer true)) (toString $oidc.issuer)) }}{{ fail "auth.oidc.issuer must be an https URL without credentials, query or fragment (allowHttpIssuer=true, for tests only, also accepts http)" }}{{ end -}}
{{- if not $oidc.clientId }}{{ fail "auth.oidc.clientId is required with auth.oidc.issuer" }}{{ end -}}
{{- if not .Values.secretKeys.oidcClientSecret }}{{ fail "auth.oidc.issuer requires secretKeys.oidcClientSecret (the Secret key holding the OIDC client secret)" }}{{ end -}}
{{- with $oidc.redirectUrl }}{{ if not (regexMatch "^https?://[^/?#@\\s]+/login/oidc/callback$" (toString .)) }}{{ fail "auth.oidc.redirectUrl must be <origin>/login/oidc/callback" }}{{ end }}{{ end -}}
{{- else if or $oidc.clientId $oidc.allowedDomains $oidc.displayName $oidc.scopes $oidc.redirectUrl $oidc.allowHttpIssuer }}
{{- fail "auth.oidc.* settings need auth.oidc.issuer" -}}
{{- end -}}
{{- if $ms.clientId }}
{{- if not .Values.secretKeys.microsoftClientSecret }}{{ fail "auth.microsoft.clientId requires secretKeys.microsoftClientSecret (the Secret key holding the Microsoft client secret)" }}{{ end -}}
{{- with $ms.tenant }}{{ if not (regexMatch "^(common|consumers|organizations|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$" (toString .)) }}{{ fail "auth.microsoft.tenant must be common, consumers, organizations or a tenant id" }}{{ end }}{{ end -}}
{{- with $ms.redirectUrl }}{{ if not (regexMatch "^https?://[^/?#@\\s]+/login/microsoft/callback$" (toString .)) }}{{ fail "auth.microsoft.redirectUrl must be <origin>/login/microsoft/callback" }}{{ end }}{{ end -}}
{{- else if or $ms.tenant $ms.redirectUrl }}
{{- fail "auth.microsoft.* settings need auth.microsoft.clientId" -}}
{{- end -}}
{{- if not (kindIs "slice" ($oidc.allowedDomains | default list)) }}{{ fail "auth.oidc.allowedDomains must be a list of email domains" }}{{ end -}}
{{- if not (kindIs "slice" (.Values.auth.autoJoinDomains | default list)) }}{{ fail "auth.autoJoinDomains must be a list of email domains" }}{{ end -}}
{{- range $item := concat ($oidc.allowedDomains | default list) (.Values.auth.autoJoinDomains | default list) }}
{{- if not (regexMatch $domain (lower (toString $item))) }}{{ fail (printf "auth.oidc.allowedDomains and auth.autoJoinDomains list email domains such as example.com (got %q)" (toString $item)) }}{{ end -}}
{{- end -}}
{{- if not (kindIs "invalid" .Values.auth.inviteTtlHours) }}{{ if ne (toString .Values.auth.inviteTtlHours) "" }}
{{- if or (not (regexMatch "^[0-9]+$" (toString .Values.auth.inviteTtlHours))) (lt (int64 .Values.auth.inviteTtlHours) 1) (gt (int64 .Values.auth.inviteTtlHours) 720) }}{{ fail "auth.inviteTtlHours must be an integer from 1 to 720" }}{{ end -}}
{{- end }}{{ end -}}
{{- $smtp := .Values.smtp -}}
{{- if and .Values.auth.emailLink.enabled (not $smtp.host) }}{{ fail "auth.emailLink.enabled requires smtp.host" }}{{ end -}}
{{- if $smtp.host }}
{{- if not (regexMatch "^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$" (toString $smtp.host)) }}{{ fail "smtp.host must be a hostname" }}{{ end -}}
{{- $port := ternary 587 $smtp.port (or (kindIs "invalid" $smtp.port) (eq (toString $smtp.port) "")) -}}
{{- if or (not (regexMatch "^[0-9]+$" (toString $port))) (lt (int64 $port) 1) (gt (int64 $port) 65535) }}{{ fail "smtp.port must be 1-65535" }}{{ end -}}
{{- if and $smtp.security (not (has (toString $smtp.security) (list "tls" "starttls" "none"))) }}{{ fail "smtp.security must be tls, starttls or none" }}{{ end -}}
{{- if or (not $smtp.from) (not (contains "@" (toString $smtp.from))) }}{{ fail "smtp.from is required with smtp.host, e.g. \"Agent Relay <relay@example.com>\"" }}{{ end -}}
{{- if ne (empty $smtp.username) (empty .Values.secretKeys.smtpPassword) }}{{ fail "smtp.username and secretKeys.smtpPassword must be set together" }}{{ end -}}
{{- else if or $smtp.username $smtp.from $smtp.security }}
{{- fail "smtp.* settings need smtp.host" -}}
{{- end -}}
{{- if and .Values.secretKeys.oidcClientSecret (not $oidc.issuer) }}{{ fail "secretKeys.oidcClientSecret is set but auth.oidc.issuer is empty" }}{{ end -}}
{{- if and .Values.secretKeys.microsoftClientSecret (not $ms.clientId) }}{{ fail "secretKeys.microsoftClientSecret is set but auth.microsoft.clientId is empty" }}{{ end -}}
{{- if and .Values.secretKeys.smtpPassword (not $smtp.username) }}{{ fail "secretKeys.smtpPassword needs smtp.host and smtp.username" }}{{ end -}}
{{- end -}}

{{- /* Operator OAuth apps for just-in-time integration connects:
SELFHOST_OAUTH_<PROVIDER>_CLIENT_ID from the Secret, the client secret as a
mounted file (_CLIENT_SECRET_FILE), optional _SCOPES. */ -}}
{{- define "relay-control.integrationEnv" -}}
{{- range $provider := keys (.Values.integrations | default dict) | sortAlpha }}
{{- $app := index $.Values.integrations $provider }}
{{- $prefix := printf "SELFHOST_OAUTH_%s" (upper (replace "-" "_" $provider)) }}
- name: {{ printf "%s_CLIENT_ID" $prefix }}
  valueFrom:
    secretKeyRef: { name: {{ $app.existingSecret | quote }}, key: {{ $app.clientIdKey | default "client-id" | quote }} }
- { name: {{ printf "%s_CLIENT_SECRET_FILE" $prefix }}, value: {{ printf "/var/run/agent-relay/integrations/%s/client-secret" $provider | quote }} }
{{- with $app.scopes }}
- { name: {{ printf "%s_SCOPES" $prefix }}, value: {{ . | quote }} }
{{- end }}
{{- end }}
{{- end -}}

{{- define "relay-control.validateIntegrations" -}}
{{- $allowed := list "existingSecret" "clientIdKey" "clientSecretKey" "scopes" -}}
{{- range $provider, $app := (.Values.integrations | default dict) }}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$" $provider) }}{{ fail (printf "integrations.%s: provider ids are lowercase letters, digits and inner -" $provider) }}{{ end }}
{{- if not (kindIs "map" $app) }}{{ fail (printf "integrations.%s must be a map with existingSecret" $provider) }}{{ end }}
{{- range $field, $_ := $app }}{{ if not (has $field $allowed) }}{{ fail (printf "integrations.%s.%s is not supported: client IDs and secrets come only from existingSecret (allowed: existingSecret, clientIdKey, clientSecretKey, scopes)" $provider $field) }}{{ end }}{{ end }}
{{- if empty $app.existingSecret }}{{ fail (printf "integrations.%s.existingSecret is required; client IDs and secrets are never inline" $provider) }}{{ end }}
{{- range $field := list "clientIdKey" "clientSecretKey" }}{{ with index $app $field }}{{ if not (regexMatch "^[A-Za-z0-9._-]+$" (toString .)) }}{{ fail (printf "integrations.%s.%s must be a Kubernetes Secret data key" $provider $field) }}{{ end }}{{ end }}{{ end }}
{{- $idKey := toString ($app.clientIdKey | default "client-id") }}
{{- $secretKey := toString ($app.clientSecretKey | default "client-secret") }}
{{- if eq $idKey $secretKey }}{{ fail (printf "integrations.%s.clientIdKey and clientSecretKey must name different Secret keys" $provider) }}{{ end }}
{{- /* Never hand an API credential (the migration owner credential included) to an integration reference. */ -}}
{{- if eq (toString $app.existingSecret) (toString $.Values.existingSecret) }}{{- range $name, $key := $.Values.secretKeys }}{{- if and (not (empty $key)) (or (eq $idKey (toString $key)) (eq $secretKey (toString $key))) }}{{ fail (printf "integrations.%s must not reuse secretKeys.%s from existingSecret" $provider $name) }}{{ end }}{{ end }}{{ end }}
{{- end }}
{{- end -}}

{{- /* postgresCa as the chart uses it: the values, or the agent-relay chart-managed
RDS CA (global.rdsCa.bundle) when postgresCa names no CA source of its own
(_rds-ca.tpl). */ -}}
{{- define "relay-control.postgresCa" -}}
{{- $ca := deepCopy (.Values.postgresCa | default dict) -}}
{{- $ca = mergeOverwrite $ca (include "relay-control.rdsCa.apply" (dict "root" . "ca" $ca "path" "postgresCa" "fields" (dict "configMap" "configMap" "key" "key" "sha256" "sha256" "secret" "secret" "enabled" "enabled")) | fromJson) -}}
{{- toJson $ca -}}
{{- end -}}

{{- /* Optional Postgres server CA bundle (postgresCa.*). NODE_EXTRA_CA_CERTS adds the
mounted PEM to the roots node-pg verifies against for sslmode=verify-full. */ -}}
{{- define "relay-control.postgresCaVolume" -}}
{{- $ca := include "relay-control.postgresCa" . | fromJson -}}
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
{{- define "relay-control.validatePostgresCa" -}}
{{- if not (kindIs "bool" (dig "enabled" false (.Values.postgresCa | default dict))) }}{{ fail "postgresCa.enabled must be a boolean" }}{{ end -}}
{{- $ca := include "relay-control.postgresCa" . | fromJson -}}
{{- $enabled := dig "enabled" false $ca -}}
{{- $configMap := get $ca "configMap" | default "" | toString -}}
{{- $secret := get $ca "secret" | default "" | toString -}}
{{- if not $enabled -}}
{{- if or $configMap $secret }}{{ fail "postgresCa.configMap and postgresCa.secret require postgresCa.enabled=true; a CA name while disabled would leave the certificate unverified" }}{{ end -}}
{{- else -}}
{{- if eq (empty $configMap) (empty $secret) }}{{ fail "postgresCa.enabled=true requires exactly one of postgresCa.configMap or postgresCa.secret" }}{{ end -}}
{{- $ref := default $secret $configMap -}}
{{- if or (gt (len $ref) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?)*$" $ref)) }}{{ fail "postgresCa.configMap and postgresCa.secret must be a Kubernetes object name" }}{{ end -}}
{{- if not (regexMatch "^[A-Za-z0-9._-]+$" (get $ca "key" | default "" | toString)) }}{{ fail "postgresCa.key must be a Kubernetes data key" }}{{ end -}}
{{- end -}}
{{- end -}}

{{- /* SESSION_READ_API_URL. Gate-only (global.relaygate.gateOnly.enabled):
relaygate's internal Sessions listener (http://<relaygate>-sessions.<ns>.svc.cluster.local:<sessionsPort>,
an origin: Control refuses a path; relaygate serves Sessions at that port's root), so Control's mint, refresh and service-token
calls and its server-side reads go through relaygate, which passes them to the
read API unchanged. services.sessionReadApiUrl stays the read API Service
(the handoff validation and the umbrella's checks still use it). */ -}}
{{- define "relay-control.sessionReadApiUrl" -}}
{{- $g := dig "relaygate" "gateOnly" dict (.Values.global | default dict) | default dict -}}
{{- if and .Values.services.sessionReadApiUrl (dig "enabled" false $g) -}}
{{- $gate := dig "serviceName" "" $g | default (ternary .Release.Name (printf "%s-relaygate" .Release.Name) (contains "relaygate" .Release.Name)) | trunc 63 | trimSuffix "-" -}}
{{- printf "http://%s-sessions.%s.svc.cluster.local:%d" ($gate | trunc 54 | trimSuffix "-") .Release.Namespace (int (dig "sessionsPort" 0 $g)) -}}
{{- else -}}
{{- .Values.services.sessionReadApiUrl -}}
{{- end -}}
{{- end }}

{{- /* Control-owned relaygate policy (global.relaygate.controlPolicy.enabled,
agent-relay umbrella, gate-only installs). */ -}}
{{- define "relay-control.controlPolicy" -}}
{{- $g := dig "relaygate" dict (.Values.global | default dict) | default dict -}}
{{- if and (dig "controlPolicy" "enabled" false $g) (dig "gateOnly" "enabled" false $g) }}true{{ end -}}
{{- end }}

{{- /* relaygate's session access writers (relaygateSessionAccess): the secrets
that render, as JSON {recoverySecret, defaultsSecret} with each {name, key}, or
"{}" when neither is set (nothing renders). relay-control calls the writers at
SESSION_READ_API_URL, which gate-only points at relaygate's internal Sessions
listener (relay-control.sessionReadApiUrl). */ -}}
{{- define "relay-control.relaygateSessionAccess" -}}
{{- $a := .Values.relaygateSessionAccess | default dict -}}
{{- if not (kindIs "map" $a) }}{{ fail "relaygateSessionAccess must be an object" }}{{ end -}}
{{- $refs := dict -}}
{{- range $name := list "recoverySecret" "defaultsSecret" }}
{{- $ref := index $a $name | default dict -}}
{{- if not (kindIs "map" $ref) }}{{ fail (printf "relaygateSessionAccess.%s must be {name, key}" $name) }}{{ end -}}
{{- if dig "name" "" $ref }}{{ $_ := set $refs $name (dict "name" (toString $ref.name) "key" (toString (dig "key" "" $ref | default ""))) }}{{ end -}}
{{- end }}
{{- $refs | toJson -}}
{{- end }}

{{- define "relay-control.validateRelaygateSessionAccess" -}}
{{- $w := include "relay-control.relaygateSessionAccess" . | fromJson -}}
{{- if $w -}}
{{- $object := "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?)*$" -}}
{{- range $name := list "recoverySecret" "defaultsSecret" }}
{{- with index $w $name }}
{{- if or (gt (len .name) 253) (not (regexMatch $object .name)) }}{{ fail (printf "relaygateSessionAccess.%s.name must be a Kubernetes Secret name" $name) }}{{ end -}}
{{- if or (not .key) (gt (len .key) 253) (not (regexMatch "^[A-Za-z0-9._-]+$" .key)) }}{{ fail (printf "relaygateSessionAccess.%s.key must be a Kubernetes Secret data key" $name) }}{{ end -}}
{{- if and $.Values.secretKeys.sessionReadApiSecret (eq .name $.Values.existingSecret) (eq .key (toString $.Values.secretKeys.sessionReadApiSecret)) }}{{ fail (printf "relaygateSessionAccess.%s must not be secretKeys.sessionReadApiSecret: relay-control refuses a writer secret equal to SESSION_READ_API_SECRET" $name) }}{{ end -}}
{{- end }}
{{- end }}
{{- if and $w.recoverySecret $w.defaultsSecret (eq $w.recoverySecret.name $w.defaultsSecret.name) (eq $w.recoverySecret.key $w.defaultsSecret.key) }}{{ fail "relaygateSessionAccess.recoverySecret and defaultsSecret must be different Secret keys: relaygate refuses two writers with one secret" }}{{ end -}}
{{- if not (include "relay-control.sessionReadApiUrl" .) }}{{ fail "relaygateSessionAccess needs services.sessionReadApiUrl: relay-control calls relaygate's session access writers at SESSION_READ_API_URL, relaygate's internal Sessions listener (derived with global.relaygate.gateOnly.enabled)" }}{{ end -}}
{{- end -}}
{{- end }}

{{- define "relay-control.relaygateSessionAccessEnv" -}}
{{- $w := include "relay-control.relaygateSessionAccess" . | fromJson -}}
{{- with $w.recoverySecret }}
- name: RELAYGATE_SESSION_RECOVERY_SECRET
  valueFrom:
    secretKeyRef: { name: {{ .name | quote }}, key: {{ .key | quote }} }
{{- end }}
{{- with $w.defaultsSecret }}
- name: RELAYGATE_SESSION_DEFAULTS_SECRET
  valueFrom:
    secretKeyRef: { name: {{ .name | quote }}, key: {{ .key | quote }} }
{{- end }}
{{- end -}}

{{- /* relaygate's in-cluster admin origin (its main Service; the admin API is on it). */ -}}
{{- define "relay-control.relaygateAdminUrl" -}}
{{- $g := dig "relaygate" "gateOnly" dict (.Values.global | default dict) | default dict -}}
{{- $gate := dig "serviceName" "" $g | default (ternary .Release.Name (printf "%s-relaygate" .Release.Name) (contains "relaygate" .Release.Name)) | trunc 63 | trimSuffix "-" -}}
{{- printf "http://%s.%s.svc.cluster.local:%d" $gate .Release.Namespace (int (dig "servicePort" 8080 $g)) -}}
{{- end }}

{{- /* True when the API serves the provider-to-Events route
(/internal/v1/mcp/events/provider): mcpEvents.enabled with the provider key. */ -}}
{{- define "relay-control.mcpProviderEventsMounted" -}}
{{- if and (dig "enabled" false (.Values.mcpEvents | default dict)) .Values.secretKeys.mcpProviderEventsToken }}true{{ end -}}
{{- end -}}

{{/* Shared by introspection TLS and shepherd history. The latter also checks
its own pair of credentials against each other and the TLS Secret. */}}
{{- define "relay-control.otherSecretNames" -}}
{{- /* Compare Secret objects, never just keys. postgresCa mounts the selected key
as a public certificate in the migration Job as well as the API. */ -}}
{{- $ca := include "relay-control.postgresCa" . | fromJson -}}
{{- $policy := dig "relaygate" "controlPolicy" dict (.Values.global | default dict) -}}
{{- $other := dict
  "existingSecret" .Values.existingSecret
  "postgresCa.secret" $ca.secret
  "introspection.existingSecret" .Values.introspection.existingSecret
  "shepherds.githubApp.privateKeySecret" (dig "githubApp" "privateKeySecret" "name" "" (.Values.shepherds | default dict))
  "analytics.existingSecret" (.Values.analytics | default dict).existingSecret
  "sessionErasureApi.existingSecret" (.Values.sessionErasureApi | default dict).existingSecret
  "desktopFeed.signingKeys.existingSecret" (dig "signingKeys" "existingSecret" "" (.Values.desktopFeed | default dict))
  "historyUpload.credentials.existingSecret" (dig "credentials" "existingSecret" "" (.Values.historyUpload | default dict))
  "historyUpload.witness.existingSecret" (dig "witness" "existingSecret" "" (.Values.historyUpload | default dict))
  "global.relaygate.controlPolicy.adminToken" (dig "adminToken" "name" "" $policy)
  "global.relaygate.controlPolicy.policySecret" (dig "policySecret" "name" "" $policy) -}}
{{- range $name, $integration := (.Values.integrations | default dict) -}}
{{- $_ := set $other (printf "integrations.%s.existingSecret" $name) $integration.existingSecret -}}
{{- end -}}
{{- range $name, $writer := include "relay-control.relaygateSessionAccess" . | fromJson -}}
{{- $_ := set $other (printf "relaygateSessionAccess.%s" $name) $writer.name -}}
{{- end -}}
{{- range $i, $pull := (.Values.imagePullSecrets | default list) -}}
{{- $_ := set $other (printf "imagePullSecrets[%d]" $i) $pull.name -}}
{{- end -}}
{{- range $i, $tls := (.Values.ingress.tls | default list) -}}
{{- $_ := set $other (printf "ingress.tls[%d]" $i) $tls.secretName -}}
{{- end -}}
{{- $other | toJson -}}
{{- end -}}
