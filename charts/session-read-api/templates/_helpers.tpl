{{- define "session-read-api.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- /* The default keeps the Service name the sessions-pipeline readApi block used. */ -}}
{{- define "session-read-api.fullname" -}}
{{- $name := default (printf "%s-read-api" .Release.Name) .Values.fullnameOverride -}}
{{- if or (gt (len $name) 63) (not (regexMatch "^[a-z]([-a-z0-9]*[a-z0-9])?$" $name)) }}{{ fail "session-read-api: fullnameOverride must be a DNS-1035 label of at most 63 characters" }}{{ end -}}
{{- $name -}}
{{- end }}

{{- define "session-read-api.selectorLabels" -}}
app.kubernetes.io/name: session-read-api
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: read-api
{{- end }}

{{- define "session-read-api.labels" -}}
{{ include "session-read-api.selectorLabels" . }}
helm.sh/chart: {{ include "session-read-api.chart" . | quote }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: sessions-pipeline
{{- end }}

{{- /*
Compatibility for the two native-read assumptions that the 2026.11.0
customer pack still put in extraEnv. Return JSON because include returns text.
The structured value is nullable so omitted can be distinguished from an
explicit false, which must continue to conflict with the legacy true.
*/ -}}
{{- define "session-read-api.compatLegacyBool" -}}
{{- $structuredSet := not (kindIs "invalid" .structured) -}}
{{- if and $structuredSet (not (kindIs "bool" .structured)) }}{{ fail (printf "session-read-api: %s must be a boolean" .path) }}{{ end -}}
{{- $enabled := false -}}
{{- if and $structuredSet .structured }}{{ $enabled = true }}{{ end -}}
{{- $legacy := false -}}
{{- range $e := .extraEnv -}}
{{- if eq (toString (get $e "name")) $.name -}}
{{- if $legacy }}{{ fail (printf "session-read-api: extraEnv duplicates a managed or repeated variable: %s" $.name) }}{{ end -}}
{{- $legacy = true -}}
{{- if or (not (hasKey $e "value")) (hasKey $e "valueFrom") (not (kindIs "string" $e.value)) (ne $e.value "true") }}{{ fail (printf "session-read-api: deprecated extraEnv %s conflicts with %s; only literal value \"true\" is compatible" $.name $.path) }}{{ end -}}
{{- if and $structuredSet (not $.structured) }}{{ fail (printf "session-read-api: deprecated extraEnv %s=true conflicts with %s=false" $.name $.path) }}{{ end -}}
{{- $enabled = true -}}
{{- end -}}
{{- end -}}
{{- dict "enabled" $enabled "legacy" $legacy | toJson -}}
{{- end }}

{{- /* Everything that must refuse to render, in one place. Emits nothing. */ -}}
{{- define "session-read-api.gateOnly" -}}
{{- if dig "relaygate" "gateOnly" "enabled" false (.Values.global | default dict) }}true{{ end -}}
{{- end -}}

{{- /* postgresCa as the chart uses it: the values, or with postgres.tlsProfile
custom-ca the agent-relay chart-managed RDS CA (global.rdsCa.bundle) when
postgresCa names no CA source of its own (_rds-ca.tpl). */ -}}
{{- define "session-read-api.postgresCa" -}}
{{- $ca := deepCopy (.Values.postgresCa | default dict) -}}
{{- if eq (toString .Values.postgres.tlsProfile) "custom-ca" -}}
{{- $ca = mergeOverwrite $ca (include "session-read-api.rdsCa.apply" (dict "root" . "ca" $ca "path" "postgresCa" "fields" (dict "configMap" "configMap" "key" "key" "sha256" "sha256" "secret" "secret" "enabled" "enabled")) | fromJson) -}}
{{- end -}}
{{- toJson $ca -}}
{{- end -}}

{{- define "session-read-api.validate" -}}
{{- /* A bare OpenSearch host (no scheme) becomes https://<host>; anything else
is checked below unchanged. In place, so the Deployment renders the fixed URL. */ -}}
{{- $os := dig "opensearch" nil (.Values.search | default dict) -}}
{{- if and (kindIs "map" $os) (kindIs "string" (get $os "url")) (regexMatch "^[A-Za-z0-9.-]+(:([1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]))?/?$" (toString (get $os "url"))) -}}
{{- $_ := set $os "url" (printf "https://%s" (trimSuffix "/" (toString (get $os "url")))) -}}
{{- end -}}
{{- include "session-read-api.analytics.validate" .Values.analytics -}}
{{- $c := .Values -}}
{{- $share := $c.sessionShareTranscript | default dict -}}
{{- if not (kindIs "map" $share) }}{{ fail "session-read-api: sessionShareTranscript must be an object" }}{{ end -}}
{{- $shareEnabled := get $share "enabled" | default false -}}
{{- if not (kindIs "bool" $shareEnabled) }}{{ fail "session-read-api: sessionShareTranscript.enabled must be a boolean" }}{{ end -}}
{{- if and $shareEnabled (include "session-read-api.gateOnly" .) -}}
{{- $declared := dig "relaygate" "gateOnly" "relaygateImageVersion" "" (.Values.global | default dict) | toString -}}
{{- if or (not (regexMatch "^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$" $declared)) (not (semverCompare ">=0.1.4" $declared)) }}{{ fail "session-read-api: sessionShareTranscript.enabled with global.relaygate.gateOnly.enabled requires global.relaygate.gateOnly.relaygateImageVersion >= 0.1.4 and a matching qualified relaygate image digest" }}{{ end -}}
{{- end -}}
{{- $verified := get $share "verifiedWorkspaces" | default "" -}}
{{- if not (kindIs "string" $verified) }}{{ fail "session-read-api: sessionShareTranscript.verifiedWorkspaces must be a string" }}{{ end -}}
{{- $hasVerified := false -}}
{{- range $pair := splitList "," $verified -}}
{{- if $pair -}}
{{- if not (regexMatch "^[^/*[:space:]]+/[^/*[:space:]]+$" $pair) }}{{ fail "session-read-api: sessionShareTranscript.verifiedWorkspaces requires exact <org id>/<workspace id> pairs without wildcards" }}{{ end -}}
{{- $hasVerified = true -}}
{{- end -}}
{{- end -}}
{{- if and $shareEnabled (not $hasVerified) }}{{ fail "session-read-api: sessionShareTranscript.enabled requires a verified workspace" }}{{ end -}}
{{- if and $shareEnabled (not (dig "shareTranscriptConfigFromIngest" false (.Values.global | default dict))) }}{{ fail "session-read-api: sessionShareTranscript.enabled requires the sessions-pipeline release to supply ingest ledger and key root" }}{{ end -}}
{{- if and $shareEnabled (not (hasSuffix "sessions-pipeline/charts/sessionReadApi/templates" .Template.BasePath)) }}{{ fail "session-read-api: sessionShareTranscript.enabled requires the sessions-pipeline release, not a standalone reader" }}{{ end -}}
{{- if include "session-read-api.gateOnly" . -}}
{{- if not $c.networkPolicy.enabled }}{{ fail "session-read-api: global.relaygate.gateOnly.enabled requires networkPolicy.enabled=true; without it every pod can read sessions without relaygate" }}{{ end -}}
{{- if $c.ingress.enabled }}{{ fail "session-read-api: global.relaygate.gateOnly.enabled routes the history host to relaygate; set ingress.enabled=false" }}{{ end -}}
{{- if not (kindIs "bool" $c.networkPolicy.gateOnlyControlDirect) }}{{ fail "session-read-api: networkPolicy.gateOnlyControlDirect must be a boolean" }}{{ end -}}
{{- end -}}
{{- $erase := .Values.global.operatorSessionErase | default dict -}}
{{- if not (kindIs "map" $erase) }}{{ fail "session-read-api: global.operatorSessionErase must be an object" }}{{ end -}}
{{- if not (kindIs "bool" $erase.fenceEnforced) }}{{ fail "session-read-api: global.operatorSessionErase.fenceEnforced must be a boolean" }}{{ end -}}
{{- $repository := required "session-read-api: image.repository is required" $c.image.repository -}}
{{- $repositoryPattern := "^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(:[0-9]{1,5})?/[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*(/[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*)*$" -}}
{{- $registryHost := regexReplaceAll ":[0-9]+$" (first (splitList "/" $repository)) "" -}}
{{- if or (gt (len $registryHost) 253) (not (regexMatch $repositoryPattern $repository)) }}{{ fail "session-read-api: image.repository must include an explicit registry DNS host and image path, without a scheme, tag or digest" }}{{ end -}}
{{- $registryPort := regexFind ":[0-9]+$" (first (splitList "/" $repository)) -}}
{{- if and $registryPort (or (lt (int (trimPrefix ":" $registryPort)) 1) (gt (int (trimPrefix ":" $registryPort)) 65535)) }}{{ fail "session-read-api: image.repository has an invalid registry port" }}{{ end -}}
{{- $digest := required "session-read-api: image.digest requires an owner-approved compatible image" $c.image.digest -}}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" $digest) }}{{ fail "session-read-api: image.digest must be sha256:<64 lowercase hex characters>" }}{{ end -}}
{{- $origin := required "session-read-api: origin is required" $c.origin -}}
{{- if and (not (kindIs "invalid" $c.readerMaxRuleset)) (not (has (toString $c.readerMaxRuleset) (list "8" "9" "10"))) }}{{ fail "session-read-api: readerMaxRuleset must be one of 8, 9, or 10" }}{{ end -}}
{{- $publicOriginPattern := "^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(:[0-9]{1,5})?$" -}}
{{- if or (not (regexMatch $publicOriginPattern $origin)) (regexMatch "(?i)\\.(localhost|local|internal|lan|invalid|test|example|home\\.arpa|onion)(:[0-9]{1,5})?$" $origin) (regexMatch "(?i)\\.example\\.(com|net|org)(:[0-9]{1,5})?$" $origin) }}{{ fail "session-read-api: origin must be a public HTTPS origin with multi-label DNS and no credentials, path, query, or fragment" }}{{ end -}}
{{- $portToken := regexFind ":[0-9]+$" $origin -}}
{{- if and $portToken (or (lt (int (trimPrefix ":" $portToken)) 1) (gt (int (trimPrefix ":" $portToken)) 65535)) }}{{ fail "session-read-api: origin port must be between 1 and 65535" }}{{ end -}}
{{- $_ := required "session-read-api: completeSince requires an explicit coverage floor" $c.completeSince -}}
{{- if not (kindIs "string" $c.directoryWorkspaces) }}{{ fail "session-read-api: directoryWorkspaces must be a string" }}{{ end -}}
{{- $workspaces := required "session-read-api: directoryWorkspaces requires an explicit workspace allowlist" (trim $c.directoryWorkspaces) -}}
{{- /* Exactly "*" is the single-tenant self-host value (every workspace; the
token still binds each read to one workspace), only in self_issued mode: a new
workspace is not on a static list, and its reads would answer 501. */ -}}
{{- if and (contains "*" $workspaces) (not (and (eq $workspaces "*") (eq (toString $c.auth.mode) "self_issued"))) }}{{ fail "session-read-api: directoryWorkspaces must be an explicit allowlist string without '*' (exactly '*' is allowed only with auth.mode=self_issued)" }}{{ end -}}
{{- if or (not (regexMatch "^[0-9]+$" (toString $c.port))) (lt (int $c.port) 1024) (gt (int $c.port) 65535) }}{{ fail "session-read-api: port must be an integer from 1024 to 65535" }}{{ end -}}
{{- if not (has $c.probeRuntime (list "bun" "node")) }}{{ fail "session-read-api: probeRuntime must be bun or node" }}{{ end -}}
{{- if not (kindIs "bool" $c.allowInClusterHttp) }}{{ fail "session-read-api: allowInClusterHttp must be a boolean" }}{{ end -}}
{{- if not (kindIs "bool" $c.login.advertisesSync) }}{{ fail "session-read-api: login.advertisesSync must be a boolean" }}{{ end -}}
{{- /* Search and its Secret. */ -}}
{{- $backend := required "session-read-api: search.backend requires an explicit registered adapter" (trim $c.search.backend) -}}
{{- $clickhouse := $c.search.clickhouse -}}
{{- if not (kindIs "bool" $clickhouse.enabled) }}{{ fail "session-read-api: search.clickhouse.enabled must be a boolean" }}{{ end -}}
{{- if $clickhouse.enabled -}}
{{- $_ := required "session-read-api: search.clickhouse.existingSecret is required when ClickHouse search is enabled" $clickhouse.existingSecret -}}
{{- $_ := required "session-read-api: search.clickhouse.key is required when ClickHouse search is enabled" $clickhouse.key -}}
{{- if not (has $backend (list "postgres" "clickhouse")) }}{{ fail "session-read-api: search.clickhouse.enabled selects clickhouse and conflicts with search.backend" }}{{ end -}}
{{- else -}}
{{- $_ := required "session-read-api: config.existingSecret is required" $c.config.existingSecret -}}
{{- $_ := required "session-read-api: config.key is required" $c.config.key -}}
{{- end -}}
{{- $effective := ternary "clickhouse" $backend $clickhouse.enabled -}}
{{- if not (has $effective (list "postgres" "clickhouse" "opensearch")) }}{{ fail "session-read-api: search.backend must be postgres, clickhouse or opensearch" }}{{ end -}}
{{- if and (ne $effective "opensearch") (not (kindIs "invalid" (dig "indexVersion" nil ($c.search.opensearch | default dict)))) }}{{ fail "session-read-api: search.opensearch.indexVersion requires the OpenSearch backend" }}{{ end -}}
{{- if has $effective (list "postgres" "opensearch") -}}
{{- $v2Backend := and (eq $effective "opensearch") (eq (toString ($c.search.opensearch.indexVersion | default 1)) "2") -}}
{{- if and $v2Backend (not (regexMatch "^[A-Za-z0-9._-]{1,125}$" (toString $c.search.backendId))) }}{{ fail "session-read-api: search.backendId for OpenSearch v2 must be 1..125 ASCII letters, digits, dot, underscore or hyphen" }}{{ end -}}
{{- if and (not $v2Backend) (not (regexMatch "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$" (toString $c.search.backendId))) }}{{ fail "session-read-api: search.backendId is required for postgres and opensearch and must match the indexer" }}{{ end -}}
{{- end -}}
{{- if eq $effective "opensearch" -}}
{{- $version := $c.search.opensearch.indexVersion -}}
{{- if and (not (kindIs "invalid" $version)) (not (has (toString $version) (list "1" "2"))) }}{{ fail "session-read-api: search.opensearch.indexVersion must be 1 or 2" }}{{ end -}}
{{- if not (regexMatch "^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?$" (toString $c.search.opensearch.url)) }}{{ fail "session-read-api: search.opensearch.url must be a base https origin" }}{{ end -}}
{{- if not (regexMatch "^[a-z]{2}(-[a-z]+)+-[0-9]+$" (toString $c.search.opensearch.region)) }}{{ fail "session-read-api: search.opensearch.region must be an AWS region" }}{{ end -}}
{{- if and $c.search.opensearch.indexPrefix (not (regexMatch "^[a-z0-9][a-z0-9_-]{0,63}$" (toString $c.search.opensearch.indexPrefix))) }}{{ fail "session-read-api: search.opensearch.indexPrefix must be lowercase letters, digits, _ or -" }}{{ end -}}
{{- end -}}
{{- if not (kindIs "bool" $c.turns.assumeNoLegacy) }}{{ fail "session-read-api: turns.assumeNoLegacy must be a boolean" }}{{ end -}}
{{- $timingCompat := include "session-read-api.compatLegacyBool" (dict "structured" $c.timing.assumeNoTurns "path" "timing.assumeNoTurns" "name" "READ_API_TIMING_ASSUME_NO_TURNS" "extraEnv" $c.extraEnv) | fromJson -}}
{{- $canonicalCompat := include "session-read-api.compatLegacyBool" (dict "structured" $c.canonical.pinLaggingPointer "path" "canonical.pinLaggingPointer" "name" "READ_API_CANONICAL_PIN_LAGGING_POINTER" "extraEnv" $c.extraEnv) | fromJson -}}
{{- if not (kindIs "bool" $c.serviceAccountCreate) }}{{ fail "session-read-api: serviceAccountCreate must be a boolean" }}{{ end -}}
{{- if and $c.serviceAccountCreate (not $c.serviceAccountName) }}{{ fail "session-read-api: serviceAccountCreate requires serviceAccountName" }}{{ end -}}
{{- /* Postgres TLS: always verified, against the image's pin or a mounted CA. */ -}}
{{- $profile := required "session-read-api: postgres.tlsProfile is required (supabase or custom-ca); the service refuses to start without it" $c.postgres.tlsProfile -}}
{{- if not (has $profile (list "supabase" "custom-ca")) }}{{ fail "session-read-api: postgres.tlsProfile must be supabase or custom-ca" }}{{ end -}}
{{- if not (kindIs "bool" $c.postgresCa.enabled) }}{{ fail "session-read-api: postgresCa.enabled must be a boolean" }}{{ end -}}
{{- $ca := include "session-read-api.postgresCa" . | fromJson -}}
{{- if eq $profile "custom-ca" -}}
{{- if not $ca.enabled }}{{ fail "session-read-api: postgres.tlsProfile=custom-ca requires postgresCa.enabled=true (or let the agent-relay chart manage the RDS CA: global.rdsCa.bundle)" }}{{ end -}}
{{- else if $ca.enabled -}}
{{- fail "session-read-api: postgresCa.enabled=true requires postgres.tlsProfile=custom-ca; a CA with another profile would be ignored" -}}
{{- end -}}
{{- if $ca.enabled -}}
{{- if eq (empty $ca.configMap) (empty $ca.secret) }}{{ fail "session-read-api: postgresCa.enabled=true requires exactly one of postgresCa.configMap or postgresCa.secret" }}{{ end -}}
{{- $ref := default $ca.secret $ca.configMap -}}
{{- if or (gt (len $ref) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?)*$" $ref)) }}{{ fail "session-read-api: postgresCa.configMap and postgresCa.secret must be a Kubernetes object name" }}{{ end -}}
{{- if not (regexMatch "^[A-Za-z0-9._-]+$" (toString $ca.key)) }}{{ fail "session-read-api: postgresCa.key must be a Kubernetes data key" }}{{ end -}}
{{- if not (regexMatch "^[a-f0-9]{64}$" (toString $ca.sha256)) }}{{ fail "session-read-api: postgresCa.sha256 must be 64 lowercase hex characters (or let the agent-relay chart manage the RDS CA: global.rdsCa.bundle)" }}{{ end -}}
{{- else if or $ca.configMap $ca.secret -}}
{{- fail "session-read-api: postgresCa.configMap and postgresCa.secret require postgresCa.enabled=true; a CA name while disabled would leave the certificate unverified" -}}
{{- end -}}
{{- /* Auth. One token family per mode; a half-configured mode refuses to render. */ -}}
{{- if not (kindIs "bool" $c.auth.relaycontrol.enabled) }}{{ fail "session-read-api: auth.relaycontrol.enabled must be a boolean" }}{{ end -}}
{{- if not (kindIs "string" $c.auth.mode) }}{{ fail "session-read-api: auth.mode must be legacy, relaycontrol_only or self_issued" }}{{ end -}}
{{- if not (has $c.auth.mode (list "legacy" "relaycontrol_only" "self_issued")) }}{{ fail "session-read-api: auth.mode must be legacy, relaycontrol_only or self_issued" }}{{ end -}}
{{- $jwks := trim $c.auth.relayauth.jwksUrl -}}
{{- $issuer := trim $c.auth.relayauth.issuer -}}
{{- $selfIssued := $c.auth.selfIssued -}}
{{- $internal := $selfIssued.internalSecret -}}
{{- $previous := $selfIssued.previousInternalSecret -}}
{{- $objectName := "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?)*$" -}}
{{- if eq $c.auth.mode "self_issued" -}}
{{- if or $jwks $issuer }}{{ fail "session-read-api: auth.mode=self_issued requires empty relayauth.jwksUrl and relayauth.issuer" }}{{ end -}}
{{- if $c.auth.relaycontrol.enabled }}{{ fail "session-read-api: auth.mode=self_issued requires auth.relaycontrol.enabled=false; the service refuses Control introspection in this mode" }}{{ end -}}
{{- if or $c.auth.relaycontrol.url $c.auth.relaycontrol.existingSecret }}{{ fail "session-read-api: auth.mode=self_issued requires empty auth.relaycontrol.url and existingSecret" }}{{ end -}}
{{- if $c.login.advertisesSync }}{{ fail "session-read-api: auth.mode=self_issued requires login.advertisesSync=false; POST /v1/cli/login does not exist in this mode" }}{{ end -}}
{{- if or (gt (len (toString $internal.existingSecret)) 253) (not (regexMatch $objectName (toString $internal.existingSecret))) }}{{ fail "session-read-api: auth.mode=self_issued requires auth.selfIssued.internalSecret.existingSecret, a Secret holding at least 32 characters" }}{{ end -}}
{{- if not (regexMatch "^[A-Za-z0-9._-]+$" (toString $internal.key)) }}{{ fail "session-read-api: auth.selfIssued.internalSecret.key must be a Kubernetes data key" }}{{ end -}}
{{- if $previous.existingSecret -}}
{{- if or (gt (len (toString $previous.existingSecret)) 253) (not (regexMatch $objectName (toString $previous.existingSecret))) }}{{ fail "session-read-api: auth.selfIssued.previousInternalSecret.existingSecret must be a Kubernetes object name" }}{{ end -}}
{{- if not (regexMatch "^[A-Za-z0-9._-]+$" (toString $previous.key)) }}{{ fail "session-read-api: auth.selfIssued.previousInternalSecret.key must be a Kubernetes data key" }}{{ end -}}
{{- if and (eq $previous.existingSecret $internal.existingSecret) (eq $previous.key $internal.key) }}{{ fail "session-read-api: auth.selfIssued.previousInternalSecret must name a different Secret key from internalSecret" }}{{ end -}}
{{- end -}}
{{- $ttl := toString $selfIssued.accessTokenTtlSeconds -}}
{{- if or (not (regexMatch "^[1-9][0-9]{0,4}$" $ttl)) (lt (int $ttl) 60) (gt (int $ttl) 300) }}{{ fail "session-read-api: auth.selfIssued.accessTokenTtlSeconds must be an integer from 60 to 300" }}{{ end -}}
{{- if not $c.networkPolicy.enabled }}{{ fail "session-read-api: auth.mode=self_issued requires networkPolicy.enabled=true with networkPolicy.controlFrom, so only Control is admitted for /internal" }}{{ end -}}
{{- else -}}
{{- if or $internal.existingSecret $previous.existingSecret }}{{ fail "session-read-api: auth.selfIssued secrets require auth.mode=self_issued" }}{{ end -}}
{{- if ne (toString $selfIssued.accessTokenTtlSeconds) "300" }}{{ fail "session-read-api: auth.selfIssued.accessTokenTtlSeconds requires auth.mode=self_issued" }}{{ end -}}
{{- if eq $c.auth.mode "relaycontrol_only" -}}
{{- if or $jwks $issuer }}{{ fail "session-read-api: auth.mode=relaycontrol_only requires empty relayauth.jwksUrl and relayauth.issuer" }}{{ end -}}
{{- if not $c.auth.relaycontrol.enabled }}{{ fail "session-read-api: auth.mode=relaycontrol_only requires auth.relaycontrol.enabled=true" }}{{ end -}}
{{- else -}}
{{- $_ := required "session-read-api: auth.relayauth.jwksUrl must explicitly configure the temporary issuer" $jwks -}}
{{- $_ := required "session-read-api: auth.relayauth.issuer must explicitly configure the temporary issuer" $issuer -}}
{{- end -}}
{{- end -}}
{{- if $c.auth.relaycontrol.enabled -}}
{{- $url := required "session-read-api: auth.relaycontrol.url is required" $c.auth.relaycontrol.url -}}
{{- $inCluster := regexMatch "^http://[a-z0-9]([-a-z0-9.]*[a-z0-9])?\\.svc(\\.cluster\\.local)?(:[0-9]{1,5})?$" $url -}}
{{- if not (or (regexMatch "^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?$" $url) (and $c.allowInClusterHttp $inCluster)) }}{{ fail "session-read-api: auth.relaycontrol.url must be a base https origin, or http to an in-cluster Service with allowInClusterHttp=true" }}{{ end -}}
{{- $_ := required "session-read-api: auth.relaycontrol.existingSecret is required" $c.auth.relaycontrol.existingSecret -}}
{{- $_ := required "session-read-api: auth.relaycontrol.key is required" $c.auth.relaycontrol.key -}}
{{- end -}}
{{- /* NetworkPolicy peers: no catch-all can stand in for a named caller. */ -}}
{{- $np := $c.networkPolicy -}}
{{- if not (kindIs "bool" $np.enabled) }}{{ fail "session-read-api: networkPolicy.enabled must be a boolean" }}{{ end -}}
{{- if not (kindIs "bool" $c.ingress.enabled) }}{{ fail "session-read-api: ingress.enabled must be a boolean" }}{{ end -}}
{{- range $field := list "controlFrom" "publicFrom" -}}
{{- $peers := index $np $field -}}
{{- if not (kindIs "slice" $peers) }}{{ fail (printf "session-read-api: networkPolicy.%s must be a list" $field) }}{{ end -}}
{{- range $peer := $peers -}}
{{- if not (kindIs "map" $peer) }}{{ fail (printf "session-read-api: networkPolicy.%s entries must be NetworkPolicy peers" $field) }}{{ end -}}
{{- $pods := index $peer "podSelector" | default dict -}}
{{- $namespaces := index $peer "namespaceSelector" | default dict -}}
{{- $block := index $peer "ipBlock" | default dict -}}
{{- $namesPods := or $pods.matchLabels $pods.matchExpressions -}}
{{- $namesNamespaces := or $namespaces.matchLabels $namespaces.matchExpressions -}}
{{- if eq $field "controlFrom" -}}
{{- if or (not $namesPods) $block }}{{ fail "session-read-api: networkPolicy.controlFrom entries must select Control with podSelector labels (optionally a namespaceSelector), never an ipBlock or a whole namespace" }}{{ end -}}
{{- else if $block -}}
{{- if or $pods $namespaces }}{{ fail "session-read-api: networkPolicy.publicFrom ipBlock entries cannot also set selectors" }}{{ end -}}
{{- if or (not $block.cidr) (has (toString $block.cidr) (list "0.0.0.0/0" "::/0")) }}{{ fail "session-read-api: networkPolicy.publicFrom ipBlock needs a specific cidr, not 0.0.0.0/0 or ::/0" }}{{ end -}}
{{- else if not (or $namesPods $namesNamespaces) -}}
{{- fail "session-read-api: networkPolicy.publicFrom entries need selector labels or an ipBlock; an empty peer admits everyone" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $np.enabled -}}
{{- /* Gate-only ignores controlFrom unless gateOnlyControlDirect keeps its rule. */ -}}
{{- if and (not $np.controlFrom) (or (not (include "session-read-api.gateOnly" .)) $np.gateOnlyControlDirect) }}{{ fail (printf "session-read-api: networkPolicy.%s requires networkPolicy.controlFrom naming the Control pods" (ternary "gateOnlyControlDirect=true" "enabled=true" (not (empty (include "session-read-api.gateOnly" .))))) }}{{ end -}}
{{- if and $c.ingress.enabled (not $np.publicFrom) }}{{ fail "session-read-api: ingress.enabled with networkPolicy.enabled requires networkPolicy.publicFrom, or the policy would block the ingress" }}{{ end -}}
{{- end -}}
{{- if not (kindIs "bool" $c.events.messageIds) }}{{ fail "session-read-api: events.messageIds must be a boolean" }}{{ end -}}
{{- if and $c.summaries (not (kindIs "bool" $c.summaries.listShortSummary)) }}{{ fail "session-read-api: summaries.listShortSummary must be a boolean" }}{{ end -}}
{{- if not (kindIs "map" $c.sessionListFilters) }}{{ fail "session-read-api: sessionListFilters must be a map" }}{{ end -}}
{{- if not (kindIs "bool" $c.sessionListFilters.enabled) }}{{ fail "session-read-api: sessionListFilters.enabled must be a boolean" }}{{ end -}}
{{- $summarySearchBackend := dig "searchBackend" "" ($c.summaries | default dict) -}}
{{- if not (and (kindIs "string" $summarySearchBackend) (has $summarySearchBackend (list "" "postgres"))) }}{{ fail "session-read-api: summaries.searchBackend must be \"\" (renders nothing; the image default is ClickHouse, which this service does not have) or \"postgres\"" }}{{ end -}}
{{- if not (kindIs "bool" (dig "sessionPartialRetryable" false $c.search)) }}{{ fail "session-read-api: search.sessionPartialRetryable must be a boolean (true renders READ_API_SESSION_PARTIAL_RETRYABLE=true)" }}{{ end -}}
{{- if not (kindIs "bool" (dig "sessionOpenCanonical" false $c.search)) }}{{ fail "session-read-api: search.sessionOpenCanonical must be a boolean (true renders READ_API_SESSION_OPEN_CANONICAL=true)" }}{{ end -}}
{{- if not (kindIs "bool" $c.coordinationOverlaps.enabled) }}{{ fail "session-read-api: coordinationOverlaps.enabled must be a boolean" }}{{ end -}}
{{- if not (kindIs "bool" $c.output.enabled) }}{{ fail "session-read-api: output.enabled must be a boolean" }}{{ end -}}
{{- if not (kindIs "bool" $c.digest.enabled) }}{{ fail "session-read-api: digest.enabled must be a boolean" }}{{ end -}}
{{- $narrative := $c.digest.narrative -}}
{{- if not (kindIs "string" $narrative.model) }}{{ fail "session-read-api: digest.narrative.model must be a string" }}{{ end -}}
{{- if $narrative.model -}}
{{- if not $c.digest.enabled }}{{ fail "session-read-api: digest.narrative.model requires digest.enabled=true" }}{{ end -}}
{{- if not (regexMatch "^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$" $narrative.model) }}{{ fail "session-read-api: digest.narrative.model must be a model id ([A-Za-z0-9._:/-], at most 128 characters)" }}{{ end -}}
{{- if or (not $narrative.apiKey.existingSecret) (not $narrative.apiKey.key) }}{{ fail "session-read-api: digest.narrative.model requires digest.narrative.apiKey.existingSecret and key" }}{{ end -}}
{{- if or (not $narrative.writerDatabaseUrl.existingSecret) (not $narrative.writerDatabaseUrl.key) }}{{ fail "session-read-api: digest.narrative.model requires digest.narrative.writerDatabaseUrl.existingSecret and key (the bulls96_digest_narrative login)" }}{{ end -}}
{{- if $narrative.baseUrl -}}
{{- $httpsUrl := regexMatch "^https://[^/?#@ ]+(/[^?#@ ]*)?$" $narrative.baseUrl -}}
{{- $inClusterUrl := and (eq (toString $c.allowInClusterHttp) "true") (regexMatch "^http://([a-z0-9]([-a-z0-9]*[a-z0-9])?|[a-z0-9]([-a-z0-9]*[a-z0-9])?\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?\\.svc(\\.cluster\\.local)?)(:[0-9]{1,5})?(/[^?#@ ]*)?$" $narrative.baseUrl) -}}
{{- if not (or $httpsUrl $inClusterUrl) }}{{ fail "session-read-api: digest.narrative.baseUrl must be an https URL without credentials, query or fragment (plain http only to an in-cluster Service name with allowInClusterHttp=true)" }}{{ end -}}
{{- end -}}
{{- else if or $narrative.baseUrl $narrative.apiKey.existingSecret $narrative.writerDatabaseUrl.existingSecret -}}
{{- fail "session-read-api: digest.narrative.baseUrl/apiKey/writerDatabaseUrl are used only with digest.narrative.model" -}}
{{- end -}}
{{- /* CORS: exact origins only, matching what the service itself accepts. */ -}}
{{- if not (kindIs "slice" $c.cors.allowedOrigins) }}{{ fail "session-read-api: cors.allowedOrigins must be a list" }}{{ end -}}
{{- range $o := $c.cors.allowedOrigins -}}
{{- if not (kindIs "string" $o) }}{{ fail "session-read-api: cors.allowedOrigins entries must be strings" }}{{ end -}}
{{- if not (or (regexMatch "^https://[a-z0-9]([-a-z0-9.]*[a-z0-9])?(:[0-9]{1,5})?$" $o) (regexMatch "^http://(localhost|127\\.0\\.0\\.1)(:[0-9]{1,5})?$" $o)) }}{{ fail "session-read-api: cors.allowedOrigins must be exact lowercase https origins (http only on loopback), with no wildcard, path or trailing slash" }}{{ end -}}
{{- end -}}
{{- if $c.analytics.enabled -}}
{{- range $v := $c.extraVolumes -}}
{{- if eq $v.name "analytics-ca" }}{{ fail "analytics-ca is a managed volume name" }}{{ end -}}
{{- end -}}
{{- range $m := $c.extraVolumeMounts -}}
{{- if or (eq $m.name "analytics-ca") (hasPrefix "/etc/analytics-ca" $m.mountPath) }}{{ fail "analytics-ca is a managed mount" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- /* extraEnv: nothing managed above can be overridden or hidden here. */ -}}
{{- $reserved := list "SERVICE" "SCRUB_ENGINE" "SCRUB_ENGINE_REQUIRED" "READER_MAX_RULESET" "RELAYHISTORY_SELFHOST_READ_API" "RELAYHISTORY_READ_API_PORT" "RELAYHISTORY_READ_API_SECRET" "READ_API_ORIGIN" "READ_API_AUTH_MODE" "READ_API_COMPLETE_SINCE" "READ_API_DIRECTORY_WORKSPACES" "READ_API_CORS_ALLOWED_ORIGINS" "RELAYHISTORY_SELFHOST_LOGIN_ADVERTISES_SYNC" "READ_API_TURNS_ASSUME_NO_LEGACY" "READ_API_TIMING_ASSUME_NO_TURNS" "READ_API_CANONICAL_PIN_LAGGING_POINTER" "READ_API_COORDINATION_OVERLAPS_ENABLED" "READ_API_COORDINATION_OVERLAPS_BACKEND" "READ_API_OUTPUT_ENABLED" "READ_API_OUTPUT_BACKEND" "READ_API_DIGEST_ENABLED" "READ_API_DIGEST_BACKEND" "READ_API_DIGEST_NARRATIVE_MODEL" "READ_API_DIGEST_NARRATIVE_DB_URL" "SEARCH_INDEX_POSTGRES_BACKEND_ID" "SEARCH_INDEX_OPENSEARCH_URL" "SEARCH_INDEX_OPENSEARCH_AUTH" "SEARCH_INDEX_OPENSEARCH_AWS_REGION" "SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX" "SEARCH_INDEX_OPENSEARCH_INDEX_VERSION" "READ_API_INTERNAL_SECRET" "READ_API_INTERNAL_SECRET_PREVIOUS" "READ_API_ACCESS_TOKEN_TTL_SECONDS" "READ_API_EVENT_MESSAGE_IDS" "READ_API_LIST_SHORT_SUMMARY_ENABLED" "READ_API_SUMMARY_SEARCH_BACKEND" "READ_API_SESSION_PARTIAL_RETRYABLE" "READ_API_SESSION_OPEN_CANONICAL" "READ_API_SESSION_LIST_FILTERS" "READ_API_SESSION_SHARE_TRANSCRIPT_ENABLED" "READ_API_SHARE_VERIFIED_WORKSPACES" "SEARCH_INDEX_BACKEND" "ALLOW_IN_CLUSTER_HTTP" "RELAYAUTH_JWKS_URL" "RELAYAUTH_ISSUER" "RELAYHISTORY_ACCEPT_RELAYCONTROL_TOKENS" "RELAYCONTROL_INTROSPECT_URL" "RELAYCONTROL_INTROSPECT_SECRET" "SESSION_POSTGRES_TLS_PROFILE" "SESSION_POSTGRES_CA_FILE" "SESSION_POSTGRES_CA_SHA256" -}}
{{- if $narrative.model }}{{ $reserved = concat $reserved (list "OPENAI_API_KEY" "OPENAI_BASE_URL") }}{{ end -}}
{{- $seen := dict -}}
{{- $canonical := dict -}}
{{- $shareInputs := dict -}}
{{- $legacyBoolNames := list "READ_API_TIMING_ASSUME_NO_TURNS" "READ_API_CANONICAL_PIN_LAGGING_POINTER" -}}
{{- range $e := $c.extraEnv -}}
{{- $envName := required "session-read-api: extraEnv entries require name" $e.name -}}
{{- if eq $envName "SESSION_ERASE_FENCE_ENFORCED" }}{{ fail "session-read-api: extraEnv duplicates a managed or repeated variable: SESSION_ERASE_FENCE_ENFORCED" }}{{ end -}}
{{- /* Upstream verification is owned by global.relaygate.upstreamAuth.verify: an
extraEnv entry must never weaken or replace it (e.g. MODE=off after enforce). */ -}}
{{- /* Compared in lower case so the env registry scan does not read the prefix as a variable name. */ -}}
{{- if hasPrefix "read_api_upstream_assertion_" (lower $envName) }}{{ fail (printf "session-read-api: extraEnv must not set %s; upstream verification is managed by global.relaygate.upstreamAuth.verify" $envName) }}{{ end -}}
{{- if or (and (has $envName $reserved) (not (has $envName $legacyBoolNames))) (hasKey $seen $envName) (hasPrefix "ANALYTICS_" $envName) (and $c.analytics.enabled (eq $envName "NODE_EXTRA_CA_CERTS")) }}{{ fail (printf "session-read-api: extraEnv duplicates a managed or repeated variable: %s" $envName) }}{{ end -}}
{{- if not (regexMatch "^[A-Za-z_][A-Za-z0-9_]*$" $envName) }}{{ fail "session-read-api: extraEnv has an invalid variable name" }}{{ end -}}
{{- if hasPrefix "CLICKHOUSE_" $envName }}{{ fail "session-read-api: the service reads no CLICKHOUSE_* environment; put ClickHouse in the read API Secret's clickhouse block" }}{{ end -}}
{{- if eq (hasKey $e "value") (hasKey $e "valueFrom") }}{{ fail "session-read-api: extraEnv requires exactly one of value or valueFrom" }}{{ end -}}
{{- if regexMatch "(?i)(^|_)(SECRET|TOKEN|PASSWORD|CREDENTIAL|DSN|API_KEY|PRIVATE_KEY|ACCESS_KEY|ACCESS_KEY_ID|DATABASE_URL|DB_URL|HOOPDB_URL|POSTGRES_URL|POSTGRESQL_URL|PGPASSWORD)$" $envName -}}
{{- if hasKey $e "value" }}{{ fail "session-read-api: sensitive extraEnv settings require valueFrom.secretKeyRef, never inline values" }}{{ end -}}
{{- if not (kindIs "map" $e.valueFrom) }}{{ fail "session-read-api: sensitive extraEnv settings require valueFrom.secretKeyRef" }}{{ end -}}
{{- if or (ne (len $e.valueFrom) 1) (not (hasKey $e.valueFrom "secretKeyRef")) }}{{ fail "session-read-api: sensitive extraEnv settings require valueFrom.secretKeyRef" }}{{ end -}}
{{- $ref := $e.valueFrom.secretKeyRef -}}
{{- if not (kindIs "map" $ref) }}{{ fail "session-read-api: extraEnv secretKeyRef must be an object" }}{{ end -}}
{{- if or (not (kindIs "string" $ref.name)) (not $ref.name) (not (kindIs "string" $ref.key)) (not $ref.key) }}{{ fail "session-read-api: extraEnv secretKeyRef requires nonempty string name and key" }}{{ end -}}
{{- end -}}
{{- $_ := set $seen $envName true -}}
{{- if has $envName (list "LOCKER_BUCKET" "PIPELINE_ORG_FROM_PREFIX" "PIPELINE_KEY_PREFIX") }}{{ $_ := set $canonical $envName $e }}{{ end -}}
{{- if has $envName (list "INGEST_LEDGER" "PIPELINE_KEY_PREFIX") }}{{ $_ := set $shareInputs $envName $e }}{{ end -}}
{{- end -}}
{{- if and $c.events.messageIds (not (hasKey $canonical "LOCKER_BUCKET")) }}{{ fail "session-read-api: events.messageIds=true requires LOCKER_BUCKET in extraEnv; the service serves message ids only from the canonical store" }}{{ end -}}
{{- if and $shareEnabled (not (hasKey $canonical "LOCKER_BUCKET")) }}{{ fail "session-read-api: sessionShareTranscript.enabled requires LOCKER_BUCKET in extraEnv" }}{{ end -}}
{{- if $shareEnabled -}}
{{- $ledger := get $shareInputs "INGEST_LEDGER" | default dict -}}
{{- if or (not (hasKey $ledger "value")) (not (kindIs "string" $ledger.value)) (not (has $ledger.value (list "sql" "s3"))) }}{{ fail "session-read-api: Share transcript requires literal extraEnv INGEST_LEDGER=sql or s3" }}{{ end -}}
{{- $prefix := get $shareInputs "PIPELINE_KEY_PREFIX" | default dict -}}
{{- if or (not (hasKey $prefix "value")) (not (kindIs "string" $prefix.value)) (not $prefix.value) (ne (trim $prefix.value) $prefix.value) }}{{ fail "session-read-api: Share transcript requires literal nonempty extraEnv PIPELINE_KEY_PREFIX" }}{{ end -}}
{{- end -}}
{{- $shareScopeMi := 32 -}}
{{- if $shareEnabled -}}
{{- $cappedDigest := get $share "cappedImageDigest" | default "" -}}
{{- if not (kindIs "string" $cappedDigest) }}{{ fail "session-read-api: sessionShareTranscript.cappedImageDigest must be a string" }}{{ end -}}
{{- range $e := $c.extraEnv -}}
{{- if eq (toString (get $e "name")) "READ_API_CANONICAL_SCOPE_BYTES" -}}
{{- if not (hasKey $e "value") }}{{ fail "session-read-api: Share transcript requires a literal READ_API_CANONICAL_SCOPE_BYTES, not valueFrom" }}{{ end -}}
{{- $scope := toString $e.value -}}
{{- if has $scope (list "16MiB" "16777216") }}{{ $shareScopeMi = 16 -}}
{{- else if not (has $scope (list "32MiB" "33554432")) -}}
{{- /* Above 32 MiB only ordinary reads may grow: the image must cap Share reads at 32 MiB itself. The chart cannot
see that, so the operator names the exact digest they verified; another image needs a new statement. */ -}}
{{- if not (regexMatch "^[1-9][0-9]{0,12}(MiB|GiB)?$" $scope) }}{{ fail "session-read-api: Share transcript requires READ_API_CANONICAL_SCOPE_BYTES at 16 MiB, or from 32 MiB to 2 GiB, as a quoted whole number of bytes or with a MiB or GiB suffix" }}{{ end -}}
{{- $scopeNumber := regexFind "^[0-9]+" $scope | int64 -}}
{{- $scopeBytes := ternary (mul $scopeNumber 1073741824) (ternary (mul $scopeNumber 1048576) $scopeNumber (hasSuffix "MiB" $scope)) (hasSuffix "GiB" $scope) -}}
{{- if or (gt $scopeNumber 2147483648) (lt $scopeBytes 33554432) (gt $scopeBytes 2147483648) }}{{ fail "session-read-api: Share transcript requires READ_API_CANONICAL_SCOPE_BYTES at 16 MiB, or from 32 MiB to 2 GiB" }}{{ end -}}
{{- if ne $cappedDigest $digest }}{{ fail "session-read-api: Share transcript with READ_API_CANONICAL_SCOPE_BYTES above 32 MiB requires sessionShareTranscript.cappedImageDigest to equal image.digest, after verifying that this image caps Share reads at 32 MiB" }}{{ end -}}
{{- $shareScopeMi = div (add $scopeBytes 1048575) 1048576 -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $memory := toString (dig "limits" "memory" "" ($c.resources | default dict)) -}}
{{- if not (regexMatch "^[0-9]+(\\.[0-9]+)?(Mi|Gi)$" $memory) }}{{ fail "session-read-api: Share transcript requires a memory limit in Mi or Gi" }}{{ end -}}
{{- $memoryNumber := float64 (regexReplaceAll "(Mi|Gi)$" $memory "") -}}
{{- $memoryMi := ternary (mulf $memoryNumber 1024) $memoryNumber (hasSuffix "Gi" $memory) -}}
{{- /* 1536 MiB covers two Share reads and one ordinary read of 32 MiB. A read holds about 12 times its raw scope, so
each MiB above that adds 12 for the one ordinary read; Share reads stay at their cap. */ -}}
{{- $requiredMi := ternary 1024.0 (float64 (add 1536 (mul 12 (sub $shareScopeMi 32)))) (eq (int64 $shareScopeMi) 16) -}}
{{- if lt $memoryMi $requiredMi }}{{ fail (printf "session-read-api: Share transcript requires at least %.0f MiB memory limit for %d MiB canonical scope" $requiredMi $shareScopeMi) }}{{ end -}}
{{- end -}}
{{- if hasKey $canonical "LOCKER_BUCKET" -}}
{{- $bucket := index $canonical "LOCKER_BUCKET" -}}
{{- if or (not (hasKey $bucket "value")) (not (kindIs "string" $bucket.value)) }}{{ fail "session-read-api: LOCKER_BUCKET requires an explicit nonempty literal value for canonical layout admission" }}{{ end -}}
{{- if or (not $bucket.value) (ne (trim $bucket.value) $bucket.value) }}{{ fail "session-read-api: LOCKER_BUCKET requires an explicit nonempty literal value without surrounding whitespace for canonical layout admission" }}{{ end -}}
{{- $orgPrefix := index $canonical "PIPELINE_ORG_FROM_PREFIX" | default dict -}}
{{- if or (not (hasKey $orgPrefix "value")) (ne (toString $orgPrefix.value) "true") }}{{ fail "session-read-api: LOCKER_BUCKET requires literal PIPELINE_ORG_FROM_PREFIX=true" }}{{ end -}}
{{- $keyPrefix := index $canonical "PIPELINE_KEY_PREFIX" | default dict -}}
{{- if and (not $shareEnabled) (or (not (hasKey $keyPrefix "value")) (ne (toString $keyPrefix.value) "96bulls")) }}{{ fail "session-read-api: LOCKER_BUCKET requires literal PIPELINE_KEY_PREFIX=96bulls (the bare INGEST_KEY_ROOT, without an org suffix)" }}{{ end -}}
{{- end -}}
{{- end -}}
