{{- define "agent-relay.validate" -}}
{{- range $old, $new := dict "relay-cloud-api" "relay-control" "relay-dashboard" "relay-webapp" }}
{{- if hasKey $.Values $old }}{{ fail (printf "values key %s was renamed to %s; translate overrides explicitly before upgrading (docs/control-webapp-chart-rename.md)" $old $new) }}{{ end }}
{{- end }}
{{- range $old, $new := dict "cloudApi" "control" "dashboard" "webapp" }}
{{- if hasKey ($.Values.components | default dict) $old }}{{ fail (printf "components.%s was renamed to components.%s; translate overrides explicitly before upgrading (docs/control-webapp-chart-rename.md)" $old $new) }}{{ end }}
{{- end }}
{{- include "agent-relay.validatePublicMountOverlap" . -}}
{{- if and (dig "relaycast" true (.Values.components | default dict)) (eq (dig "credentials" "authority" "" (.Values.relaycast | default dict)) "relayauth") (not (dig "relayauth" true (.Values.components | default dict))) }}
{{- fail "relaycast.credentials.authority=relayauth requires components.relayauth=true: RelayAuth is the ar_ credential authority that pushes ar_ws_ keys into Relaycast" }}
{{- end }}
{{- $brand := dig "branding" "logo" dict (.Values.global | default dict) | default dict -}}
{{- if and (kindIs "map" $brand) (or $brand.svg $brand.existingConfigMap) (dig "control" true (.Values.components | default dict)) (not (dig "webapp" true (.Values.components | default dict))) (not (dig "login" "logoUrl" "" (index .Values "relay-control" | default dict))) }}
{{- fail "global.branding.logo is hosted by relay-webapp, but components.webapp=false: the sign-in page would link a logo nothing serves. Enable components.webapp, or host the logo yourself and set relay-control.login.logoUrl" }}
{{- end }}
{{- if and (eq (dig "enabled" false (.Values.eksIngress | default dict) | toString) "true") (dig "enabled" false (.Values.gkeIngress | default dict)) }}{{ fail "eksIngress.enabled and gkeIngress.enabled are exclusive: an install has one edge" }}{{ end }}
{{- include "agent-relay.validateRemovedHistory" . }}
{{- include "agent-relay.validateDurableActors" . }}
{{- include "agent-relay.validateSingleHost" . }}
{{- include "agent-relay.validateNativeHistory" . }}
{{- include "agent-relay.validateOperatorSessionErase" . }}
{{- include "agent-relay.validateGateOnly" . }}
{{- include "agent-relay.validateShepherdSecrets" . }}
{{- include "agent-relay.validateIntrospectionTLS" . }}
{{- include "agent-relay.validateControlPolicy" . }}
{{- include "agent-relay.validateRelaygateSessionAccess" . }}
{{- if and (eq (dig "relaygate" "upstreamAuth" "enabled" false (.Values.global | default dict) | toString) "true") (not (dig "relaygate" false (.Values.components | default dict))) }}{{ fail "global.relaygate.upstreamAuth.enabled requires components.relaygate (relaygate signs the upstream requests)" }}{{ end }}
{{- include "agent-relay.validateUpstreamAuth" . }}
{{- end }}

{{- define "agent-relay.gateOnly" -}}
{{- if dig "relaygate" "gateOnly" "enabled" false (.Values.global | default dict) }}true{{ end -}}
{{- end }}

{{- /* global.relaygate.gateOnly.scope: "all" (default) gates Relaycast and
Sessions; "sessions" (sessions-only) gates History and leaves Relaycast direct.
agent-relay.gateOnly is "true" for either scope (History is gated);
agent-relay.gateCast only when Relaycast is gated too. */ -}}
{{- define "agent-relay.gateScope" -}}
{{- dig "relaygate" "gateOnly" "scope" "all" (.Values.global | default dict) | default "all" | toString -}}
{{- end }}

{{- define "agent-relay.gateCast" -}}
{{- if and (include "agent-relay.gateOnly" .) (eq (include "agent-relay.gateScope" .) "all") }}true{{ end -}}
{{- end }}

{{- /* The public routes relaygate serves, shared by every edge this chart
renders (gkeIngress, eksIngress, traefikIngress). History: exact and prefix
paths on the history host. Cast (scope all only): the Relaycast allowlist.
Everything else on a gated host is denied at the edge, /internal and /admin
explicitly. Keep in step with sessions-pipeline nativeRouting and the relaycast
chart's gate-only ingress (docs/self-hosted-relaygate.md lists them). */ -}}
{{- /* work-groups requires relaygate#59; relaygate enforces GET-only and workspace/ACL safety. */ -}}
{{- define "agent-relay.gate.historyExact" -}}
{{- list "/v1/events" "/v1/ingest" "/v1/auth/token/refresh" "/v1/auth/token/revoke" "/v1/onboarding/heartbeat" "/v1/upload-consent" "/v1/session-intel/work-groups" | toJson -}}
{{- end }}
{{- /* /v1/relayfacts and /v1/coordination are routed unless
global.relaygate.gateOnly.relayfactsRoutes is false (on by default): the
relaygate image the relaygate chart pins (relaygate #49 and later) proxies them;
older images answer 404 relaygate_route_not_proxied after authentication. */ -}}
{{- define "agent-relay.gate.historyPrefix" -}}
{{- /* /v1/delivery covers batches, limits, admission, sessions/selection and
records; relaygate answers relaygate_route_not_proxied for any other child. */ -}}
{{- $p := list "/v1/sessions" "/v1/delivery" "/v1/digest" -}}
{{- if ne (dig "relaygate" "gateOnly" "relayfactsRoutes" true (.Values.global | default dict) | toString) "false" }}{{ $p = concat $p (list "/v1/relayfacts" "/v1/coordination") }}{{ end -}}
{{- $p | toJson -}}
{{- end }}
{{- define "agent-relay.gate.castExact" -}}
{{- list "/v1/register" "/v1/check" "/v1/whoami" "/v1/agent" "/v1/agent/node-token" "/v1/node/ws" "/v1/search" "/v1/inbox" "/v1/token/refresh" | toJson -}}
{{- end }}
{{- define "agent-relay.gate.castPrefix" -}}
{{- list "/v1/agents" "/v1/channels" "/v1/messages" "/v1/dm" "/v1/streams" "/v1/deliveries" | toJson -}}
{{- end }}
{{- define "agent-relay.gate.serviceName" -}}
{{- dig "relaygate" "gateOnly" "serviceName" "" (.Values.global | default dict) | default (ternary .Release.Name (printf "%s-relaygate" .Release.Name) (contains "relaygate" .Release.Name)) | trunc 63 | trimSuffix "-" -}}
{{- end }}
{{- define "agent-relay.gate.servicePort" -}}
{{- dig "relaygate" "gateOnly" "servicePort" 8080 (.Values.global | default dict) | int -}}
{{- end }}

{{- /* "true" when url is http(s) to the in-cluster Service svc in this
release's namespace (svc, svc.<ns>, svc.<ns>.svc or svc.<ns>.svc.cluster.local). */ -}}
{{- define "agent-relay.isService" -}}
{{- $u := urlParse (trim (toString .url)) -}}
{{- $host := lower $u.hostname -}}
{{- $ns := .root.Release.Namespace -}}
{{- if and (has $u.scheme (list "http" "https")) (has $host (list .svc (printf "%s.%s" .svc $ns) (printf "%s.%s.svc" .svc $ns) (printf "%s.%s.svc.cluster.local" .svc $ns))) }}true{{ end -}}
{{- end }}

{{- /* Gate-only (global.relaygate.gateOnly.enabled): every chart narrows its
policy from the one switch; this checks the cross-chart values a parent
cannot set for its children, so a half-configured gate fails to render rather
than leaving a direct path open or a client cut off silently. */ -}}
{{- define "agent-relay.validateGateOnly" -}}
{{- if include "agent-relay.gateOnly" . -}}
{{- $components := .Values.components | default dict -}}
{{- $gate := .Values.relaygate | default dict -}}
{{- $pipeline := index .Values "sessions-pipeline" | default dict -}}
{{- $control := index .Values "relay-control" | default dict -}}
{{- $shareSelected := or (dig "sessionShares" "enabled" false $control) (dig "sessionReadApi" "sessionShareTranscript" "enabled" false $pipeline) -}}
{{- if $shareSelected -}}
{{- $declared := dig "relaygate" "gateOnly" "relaygateImageVersion" "" (.Values.global | default dict) | toString -}}
{{- if or (not (regexMatch "^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$" $declared)) (not (semverCompare ">=0.1.4" $declared)) }}{{ fail "relay-control.sessionShares.enabled or sessions-pipeline.sessionReadApi.sessionShareTranscript.enabled with global.relaygate.gateOnly.enabled requires global.relaygate.gateOnly.relaygateImageVersion >= 0.1.4 and a matching qualified relaygate image digest" }}{{ end -}}
{{- if eq (dig "image" "digest" "" $gate) "sha256:c3d758429b538f2f9c2abf6590ef69ba530d0c3b1de99d5882378b31a636a9a2" }}{{ fail "relay-control.sessionShares.enabled or sessions-pipeline.sessionReadApi.sessionShareTranscript.enabled with global.relaygate.gateOnly.enabled requires a relaygate image digest containing the Share transcript proxy; the chart's v0.1.3 digest does not" }}{{ end -}}
{{- end -}}
{{- $relaycast := .Values.relaycast | default dict -}}
{{- $g := .Values.global.relaygate.gateOnly -}}
{{- $scope := include "agent-relay.gateScope" . -}}
{{- if not (has $scope (list "all" "sessions")) }}{{ fail (printf "global.relaygate.gateOnly.scope must be all (Relaycast and Sessions through relaygate) or sessions (History only; Relaycast stays direct), got %q" $scope) }}{{ end -}}
{{- $gateCast := eq $scope "all" -}}
{{- if not (and (dig "relaygate" false $components) (dig "sessionsPipeline" true $components)) }}{{ fail "global.relaygate.gateOnly.enabled requires components.relaygate and components.sessionsPipeline (relaygate is built in: turn components.relaygate on and set relaygate.image.digest)" }}{{ end -}}
{{- if and $gateCast (not (dig "relaycast" true $components)) }}{{ fail "global.relaygate.gateOnly.scope=all requires components.relaycast (relaygate fronts Relaycast); use scope sessions to gate History only" }}{{ end -}}
{{- if not (and (dig "sessionReadApi" "enabled" false $pipeline) (dig "ingestEdge" "enabled" false $pipeline)) }}{{ fail "global.relaygate.gateOnly.enabled requires sessions-pipeline.sessionReadApi.enabled and ingestEdge.enabled (the native reader and ingest edge relaygate fronts)" }}{{ end -}}
{{- $gateName := dig "fullnameOverride" "" $gate | default (ternary .Release.Name (printf "%s-relaygate" .Release.Name) (contains "relaygate" .Release.Name)) | trunc 63 | trimSuffix "-" -}}
{{- if ne (dig "serviceName" "" $g | default (ternary .Release.Name (printf "%s-relaygate" .Release.Name) (contains "relaygate" .Release.Name)) | trunc 63 | trimSuffix "-") $gateName }}{{ fail (printf "global.relaygate.gateOnly.serviceName must be the relaygate Service %s" $gateName) }}{{ end -}}
{{- $castName := dig "nameOverride" "" $relaycast | default "relaycast" -}}
{{- $castService := dig "fullnameOverride" "" $relaycast | default (ternary .Release.Name (printf "%s-%s" .Release.Name $castName) (contains $castName .Release.Name)) | trunc 63 | trimSuffix "-" -}}
{{- $readService := dig "sessionReadApi" "fullnameOverride" "" $pipeline | default (printf "%s-read-api" .Release.Name) -}}
{{- $ingestService := dig "ingestEdge" "fullnameOverride" "" $pipeline | default (printf "%s-ingest-edge" .Release.Name) -}}
{{- $controlService := dig "fullnameOverride" "" $control | default (printf "%s-%s" .Release.Name (dig "nameOverride" "" $control | default "relay-control")) | trunc 63 | trimSuffix "-" -}}
{{- $proxy := dig "proxy" dict $gate -}}
{{- $upstreams := list (list "sessionsUploadUrl" $ingestService "the ingest edge Service") (list "sessionsReadUrl" $readService "the Sessions reader Service") -}}
{{- /* Sessions-only leaves relaycastUrl optional; when set it must still be the in-cluster Service. */ -}}
{{- if or $gateCast (dig "relaycastUrl" "" $proxy) }}{{ $upstreams = prepend $upstreams (list "relaycastUrl" $castService "the relaycast Service") }}{{ end -}}
{{- range $want := $upstreams }}
{{- $url := dig (index $want 0) "" $proxy -}}
{{- if not (include "agent-relay.isService" (dict "root" $ "url" $url "svc" (index $want 1))) }}{{ fail (printf "global.relaygate.gateOnly.enabled requires relaygate.proxy.%s to be %s (http://%s...), never a public host" (index $want 0) (index $want 2) (index $want 1)) }}{{ end -}}
{{- end }}
{{- $origin := dig "ingestEdge" "origin" "" $pipeline -}}
{{- $historyHosts := list (urlParse $origin).hostname -}}
{{- if dig "enabled" false (.Values.gkeIngress | default dict) }}{{ $historyHosts = append $historyHosts (dig "hosts" "history" "" .Values.gkeIngress) }}{{ end -}}
{{- $historyHosts = concat $historyHosts (include "agent-relay.eksHistoryHosts" . | fromJsonArray) -}}
{{- if dig "enabled" false (.Values.traefikIngress | default dict) }}{{ $historyHosts = append $historyHosts (dig "hosts" "history" "" .Values.traefikIngress) }}{{ end -}}
{{- $listed := dig "sessionsHosts" (list) $proxy -}}
{{- range $h := $historyHosts | uniq }}
{{- if and $h (not (has $h $listed)) }}{{ fail (printf "global.relaygate.gateOnly.enabled routes the history host to relaygate: relaygate.proxy.sessionsHosts must include %s" $h) }}{{ end -}}
{{- end }}
{{- /* relay-control's pod label follows its nameOverride; the peers that admit
Control must select it, or Control loses Sessions (relaygate's internal
listener) and Relaycast under gate-only. */ -}}
{{- $controlName := dig "nameOverride" "" $control | default "relay-control" -}}
{{- $controlPeers := list (list "relaygate.sessionsListener.controlFrom" (dig "sessionsListener" "controlFrom" (list (dict "podSelector" (dict "matchLabels" (dict "app.kubernetes.io/name" "relay-control")))) $gate)) -}}
{{- if $gateCast }}{{ $controlPeers = append $controlPeers (list "relaycast.networkPolicy.gateOnlyFrom" (dig "networkPolicy" "gateOnlyFrom" (list (dict "podSelector" (dict "matchLabels" (dict "app.kubernetes.io/name" "relay-control")))) $relaycast)) }}{{ end -}}
{{- range $want := $controlPeers }}
{{- $found := false -}}
{{- range $peer := index $want 1 }}
{{- if eq (dig "podSelector" "matchLabels" "app.kubernetes.io/name" "" $peer) $controlName }}{{ $found = true }}{{ end -}}
{{- range $e := dig "podSelector" "matchExpressions" (list) $peer }}{{ if and (eq (dig "key" "" $e) "app.kubernetes.io/name") (eq (dig "operator" "" $e) "In") (has $controlName (dig "values" (list) $e)) }}{{ $found = true }}{{ end }}{{ end -}}
{{- end -}}
{{- if not $found }}{{ fail (printf "global.relaygate.gateOnly.enabled: %s must select relay-control's pods (app.kubernetes.io/name %s in podSelector matchLabels, or a matchExpressions In; from relay-control.nameOverride)" (index $want 0) $controlName) }}{{ end -}}
{{- end }}
{{- $cp := dig "control" dict $gate -}}
{{- /* Inline rules matter only when relaygate reads the chart's ConfigMap:
not with existingConfigMap, and not when it pulls its policy from relay-control. */ -}}
{{- $pulls := and (dig "relaygate" "controlPolicy" "enabled" false (.Values.global | default dict)) (dig "relaygate" "controlPolicy" "pull" false (.Values.global | default dict)) -}}
{{- if and (not (dig "existingConfigMap" "" $gate)) (not $pulls) (not (dig "policy" "controlPrincipals" (list) $gate)) }}{{ fail "global.relaygate.gateOnly.enabled requires relaygate.policy.controlPrincipals: relaygate refuses every dashboard and desktop caller no rule maps (docs/self-hosted-relaygate.md, Gate-only)" }}{{ end -}}
{{- $introspect := dig "introspectUrl" "" $cp -}}
{{- if or (not (dig "control" true $components)) (not (include "agent-relay.isService" (dict "root" . "url" $introspect "svc" $controlService))) (not (hasSuffix "/internal/v1/auth/introspect" $introspect)) }}{{ fail (printf "global.relaygate.gateOnly.enabled requires components.control and relaygate.control.introspectUrl=http://%s.%s.svc.cluster.local/internal/v1/auth/introspect (dashboard and desktop callers are mapped through Control)" $controlService .Release.Namespace) }}{{ end -}}
{{- if ne (dig "sessionIngestAudience" "" $cp) $origin }}{{ fail (printf "relaygate.control.sessionIngestAudience must be the ingest origin %s (sessions-pipeline.ingestEdge.origin), the audience of the desktop's upload tokens" $origin) }}{{ end -}}
{{- $want := dig "ingestEdge" "config" dict $pipeline -}}
{{- $have := dig "secrets" "relaycontrolIntrospectSecret" dict $gate -}}
{{- if or (ne (dig "name" "" $have) (dig "existingSecret" "" $want)) (ne (dig "key" "secret" $have) (dig "introspectSecretKey" "introspect-secret" $want)) }}{{ fail (printf "relaygate.secrets.relaycontrolIntrospectSecret must be the ingest edge's Control introspection secret {name: %s, key: %s} (sessions-pipeline.ingestEdge.config)" (dig "existingSecret" "" $want) (dig "introspectSecretKey" "introspect-secret" $want)) }}{{ end -}}
{{- $readerCors := dig "sessionReadApi" "cors" "allowedOrigins" (list) $pipeline -}}
{{- if ne (toJson (dig "sessionsCorsOrigins" (list) $proxy)) (toJson $readerCors) }}{{ fail (printf "relaygate.proxy.sessionsCorsOrigins must equal sessions-pipeline.sessionReadApi.cors.allowedOrigins %s: the dashboard now reads Sessions through relaygate, whose refusals need the same CORS origins" (toJson $readerCors)) }}{{ end -}}
{{- with dig "secrets" "sessionsInternalSecret" "name" "" $gate }}
{{- $reader := dig "sessionReadApi" "auth" "selfIssued" "internalSecret" dict $pipeline -}}
{{- if or (ne . (dig "existingSecret" "" $reader)) (ne (dig "secrets" "sessionsInternalSecret" "key" "secret" $gate) (dig "key" "READ_API_INTERNAL_SECRET" $reader)) }}{{ fail (printf "relaygate.secrets.sessionsInternalSecret must be the read API's internal secret {name: %s, key: %s} (sessions-pipeline.sessionReadApi.auth.selfIssued.internalSecret)" (dig "existingSecret" "" $reader) (dig "key" "READ_API_INTERNAL_SECRET" $reader)) }}{{ end -}}
{{- end }}
{{- with dig "introspection" "audiences" (list) $control }}{{ if not (has $origin .) }}{{ fail (printf "relay-control.introspection.audiences must include %s: relaygate introspects upload tokens for that audience" $origin) }}{{ end }}{{ end -}}
{{- $castPublic := dig "services" "relaycastPublicUrl" "" $control -}}
{{- if and $gateCast (dig "enabled" false (.Values.gkeIngress | default dict)) (ne $castPublic (printf "https://%s" (dig "hosts" "cast" "" .Values.gkeIngress))) }}{{ fail (printf "global.relaygate.gateOnly.enabled requires relay-control.services.relaycastPublicUrl=https://%s: the cast host is relaygate's public origin, and Control also sends it as SELFHOST_RELAYGATE_PUBLIC_URL" (dig "hosts" "cast" "" .Values.gkeIngress)) }}{{ end -}}
{{- if $gateCast }}
{{- range $edge := list (list "eksIngress" (and (eq (dig "enabled" false (.Values.eksIngress | default dict) | toString) "true") (include "agent-relay.eksPrimaryHost" (dict "root" $ "role" "cast")))) (list "traefikIngress" (and (dig "enabled" false (.Values.traefikIngress | default dict)) (dig "hosts" "cast" "" .Values.traefikIngress))) }}
{{- with index $edge 1 }}{{ if ne $castPublic (printf "https://%s" .) }}{{ fail (printf "global.relaygate.gateOnly.scope=all requires relay-control.services.relaycastPublicUrl=https://%s: the %s cast host is relaygate's public origin, and Control also sends it as SELFHOST_RELAYGATE_PUBLIC_URL" . (index $edge 0)) }}{{ end }}{{ end -}}
{{- end }}
{{- end }}
{{- if not (dig "services" "sessionReadApiUrl" "" $control) }}{{ fail "global.relaygate.gateOnly.enabled requires relay-control.services.sessionReadApiUrl (Control's read handoff, then sent through relaygate)" }}{{ end -}}
{{- if and $gateCast (dig "slackRelay" false $components) (not (dig "relaygate" "url" "" (index .Values "slack-relay" | default dict))) }}{{ fail "global.relaygate.gateOnly.enabled requires slack-relay.relaygate.url: Relaycast admits only relaygate, so the Slack app must register through it" }}{{ end -}}
{{- end -}}
{{- end }}

{{- define "agent-relay.validateOperatorSessionErase" -}}
{{- $components := .Values.components | default dict -}}
{{- $pipeline := index .Values "sessions-pipeline" | default dict -}}
{{- $control := index .Values "relay-control" | default dict -}}
{{- $api := dig "operatorSessionErase" "api" dict $pipeline | default dict -}}
{{- $handoff := dig "sessionErasureApi" dict $control | default dict -}}
{{- $apiOn := dig "enabled" false $api -}}
{{- $handoffOn := dig "enabled" false $handoff -}}
{{- $fence := dig "operatorSessionErase" "fenceEnforced" false (.Values.global | default dict) -}}
{{- /* Control's direct-upload grants (relay-control.historyUpload) need a writer-drain protocol under the erase fence.
The supported one is the pipeline's direct-to-S3 path (relayhistory-pipeline docs/operator-session-erase-runtime.md):
scoped erase stages with the S3 erase fence on the S3 upload ledger and an S3 Locker, where the ingest accept path
refuses an erased session 409 before staging it and the eraser scopes its stages to that path. The sessions-pipeline
subchart validates the rest of that composition (bytes, workerTransition, unverifiedOutcome); here the grants must
land where the fenced ingest edge promotes them and the scoped eraser and inbox lifecycle rule cover them. */ -}}
{{- if and $fence (dig "control" true $components) (ne (dig "historyUpload" "mode" "off" $control) "off") -}}
{{- $edge := dig "ingestEdge" dict $pipeline | default dict -}}
{{- $scoped := and (dig "sessionsPipeline" true $components) (eq (toString (dig "operatorSessionErase" "stages" "global" $pipeline)) "scoped") (eq (toString (dig "s3EraseFence" false $edge)) "true") (eq (toString (dig "ledger" "sql" $edge)) "s3") (eq (toString (dig "locker" "provider" "s3" $edge)) "s3") -}}
{{- if not $scoped }}{{ fail "operator session erase fencing requires relay-control.historyUpload.mode=off; Control must not issue direct-upload grants without a supported writer-drain protocol (the supported one: sessions-pipeline.operatorSessionErase.stages=scoped with sessions-pipeline.ingestEdge.s3EraseFence=true, ingestEdge.ledger=s3 and ingestEdge.locker.provider=s3)" }}{{ end -}}
{{- $edgeMode := toString (dig "uploadDirect" "mode" "off" $edge) -}}
{{- if eq $edgeMode "off" }}{{ fail "relay-control.historyUpload with scoped operator session erase requires sessions-pipeline.ingestEdge.uploadDirect.mode allowlist or on: the fenced ingest edge must promote Control's direct uploads, or they stay current in the upload inbox where neither the eraser nor the inbox lifecycle rule removes them" }}{{ end -}}
{{- /* Control on grants every user; an edge allowlist excludes some workspaces, whose uploads the edge leaves current
(history_upload_direct_excluded) in the upload inbox that a scoped pass skips. allowlist on both sides cannot be
compared here (Control lists user IDs, the edge org:/ws:); the operator keeps them consistent (documented). */ -}}
{{- if and (eq (toString (dig "historyUpload" "mode" "off" $control)) "on") (ne $edgeMode "on") }}{{ fail "relay-control.historyUpload.mode=on with scoped operator session erase requires sessions-pipeline.ingestEdge.uploadDirect.mode=on: Control would grant uploads from workspaces the edge allowlist excludes, the edge leaves those uploads current in <keyRoot>/.upload-inbox/ (history_upload_direct_excluded), and scoped erase does not cover the upload inbox, so an erased session's bytes could stay there indefinitely" }}{{ end -}}
{{- if or (ne (toString (dig "historyUpload" "bucket" "" $control)) (toString (dig "locker" "bucket" "" $edge))) (ne (toString (dig "historyUpload" "keyRoot" "96bulls" $control)) (toString (dig "keyRoot" "96bulls" $edge))) }}{{ fail "relay-control.historyUpload with scoped operator session erase requires historyUpload.bucket and keyRoot equal to sessions-pipeline.ingestEdge.locker.bucket and keyRoot: the scoped eraser and the inbox lifecycle rule cover only <keyRoot>/.upload-inbox/ in the ingest Locker bucket" }}{{ end -}}
{{- end -}}
{{- if or $apiOn $handoffOn -}}
{{- if not (dig "sessionsPipeline" true $components) }}{{ fail "operator session erase API requires components.sessionsPipeline=true" }}{{ end -}}
{{- if not (dig "control" true $components) }}{{ fail "operator session erase API requires components.control=true" }}{{ end -}}
{{- if ne $apiOn $handoffOn }}{{ fail "sessions-pipeline.operatorSessionErase.api.enabled and relay-control.sessionErasureApi.enabled must be enabled together" }}{{ end -}}
{{- if not $fence }}{{ fail "operator session erase API requires global.operatorSessionErase.fenceEnforced=true" }}{{ end -}}
{{- $narrativeModel := toString (dig "sessionReadApi" "digest" "narrative" "model" "" $pipeline) -}}
{{- $narrativeLogin := eq (toString (dig "repair" "digestNarrativeLogin" false (.Values.databaseGuard | default dict))) "true" -}}
{{- if or $narrativeModel $narrativeLogin }}{{ fail (printf "operator session erase API cannot run with the session-read-api digest narrative writer (%s): the narrative writer has no erase drain protocol yet, so the session-erase runtime refuses every delete while its bulls96_digest_narrative login can sign in. Leave sessions-pipeline.sessionReadApi.digest.narrative.model empty and databaseGuard.repair.digestNarrativeLogin false (and run ALTER ROLE bulls96_digest_narrative NOLOGIN; as the RDS master), or keep the erase API off" (ternary (printf "sessions-pipeline.sessionReadApi.digest.narrative.model=%s" $narrativeModel) "databaseGuard.repair.digestNarrativeLogin=true" (ne $narrativeModel ""))) }}{{ end -}}
{{- if or (ne (dig "existingSecret" "" $api) (dig "existingSecret" "" $handoff)) (ne (dig "secretKey" "" $api) (dig "secretKey" "" $handoff)) }}{{ fail "Control and ingest must reference the same operator session erase API Secret and key" }}{{ end -}}
{{- $ingest := dig "ingestEdge" dict $pipeline | default dict -}}
{{- $service := default (printf "%s-ingest-edge" .Release.Name) (dig "fullnameOverride" "" $ingest) -}}
{{- $expected := printf "http://%s.%s.svc.cluster.local" $service .Release.Namespace -}}
{{- if ne (dig "url" "" $handoff) $expected }}{{ fail (printf "relay-control.sessionErasureApi.url must be the ingest Service origin %s" $expected) }}{{ end -}}
{{- end -}}
{{- end -}}

{{- define "agent-relay.validateNativeHistory" -}}
{{- $pipeline := index .Values "sessions-pipeline" | default dict -}}
{{- if dig "nativeRouting" "enabled" false $pipeline -}}
{{- if not .Values.components.sessionsPipeline }}{{ fail "native History routing requires components.sessionsPipeline=true" }}{{ end -}}
{{- if (.Values.gkeIngress | default dict).enabled }}{{ fail "native History routing (sessions-pipeline.nativeRouting) cannot be combined with gkeIngress, which routes the history host itself" }}{{ end -}}
{{- if .Values.components.control -}}
{{- $api := index .Values "relay-control" -}}
{{- $origin := dig "nativeRouting" "origin" "" $pipeline -}}
{{- if $api.services.relayauthEnabled }}{{ fail "native History routing requires Control services.relayauthEnabled=false so login forwards the caller token" }}{{ end -}}
{{- if eq ($api.services.relayhistoryBackend | default "legacy") "native" -}}
{{- if ne (dig "sessionReadApi" "auth" "mode" "" $pipeline) "self_issued" }}{{ fail "native Control backend requires an independent self_issued reader" }}{{ end -}}
{{- if or $api.services.relayhistoryPublicUrl (ne $origin $api.services.sessionReadApiPublicUrl) }}{{ fail "native History origin must exactly equal Control's independent reader public origin" }}{{ end -}}
{{- if not $api.services.sessionReadApiMcpReads }}{{ fail "native Control backend requires sessionReadApiMcpReads=true" }}{{ end -}}
{{- else -}}
{{- if eq (dig "sessionReadApi" "auth" "mode" "" $pipeline) "self_issued" }}{{ fail "self_issued reader requires Control services.relayhistoryBackend=native" }}{{ end -}}
{{- if or (ne $origin $api.services.relayhistoryPublicUrl) (ne $origin $api.services.relayhistoryReadApiUrl) }}{{ fail "native History origin must exactly equal Control's managed public and direct-reader origins" }}{{ end -}}
{{- if not $api.services.relayhistoryReadApiEvents }}{{ fail "native History with Control requires services.relayhistoryReadApiEvents=true and a compatible Control image" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The standalone RelayHistory server and its chart were removed: History is the
Sessions read API and ingest edge (relay-control.services.relayhistoryBackend
native). Refuse values that would have deployed it rather than silently
dropping an install's History service on upgrade.
*/}}
{{- define "agent-relay.validateRemovedHistory" -}}
{{- if dig "relayhistory" false (.Values.components | default dict) }}{{ fail "components.relayhistory was removed: the standalone RelayHistory server is no longer part of this chart. History is served by the Sessions read API and ingest edge; see docs/self-hosted-no-relayauth.md" }}{{ end -}}
{{- if .Values.relayhistory }}{{ fail "the relayhistory values block was removed with the standalone RelayHistory server; delete it and configure sessions-pipeline.sessionReadApi and ingestEdge instead (docs/self-hosted-no-relayauth.md)" }}{{ end -}}
{{- end }}

{{/*
durable-actors wiring between the umbrella, the vendored control-plane chart
and its actor-mode consumers (relaycast, relayfile).
*/}}
{{- define "agent-relay.validateDurableActors" -}}
{{- $components := .Values.components | default dict -}}
{{- $actorsOn := dig "durableActors" false $components -}}
{{- $da := index .Values "durable-actors" | default dict -}}
{{- $consumers := list -}}
{{- range $name, $component := dict "relaycast" "relaycast" "relayfile" "relayfile" }}
{{- $child := index $.Values $name | default dict -}}
{{- if and (dig $component false $components) (eq (dig "runtime" "backend" "" $child) "durable-actors") }}
{{- $cfg := dig "runtime" "durableActors" (dict) $child -}}
{{- if not (dig "devRuntime" "enabled" false $cfg) }}
{{- if not (dig "controlPlaneUrl" "" $cfg) }}{{- $consumers = append $consumers $name -}}{{- end }}
{{- if and (not (dig "controlPlaneUrl" "" $cfg)) (not $actorsOn) }}
{{- fail (printf "%s.runtime.backend=durable-actors requires components.durableActors=true (or %s.runtime.durableActors.controlPlaneUrl for an external control plane)" $name $name) }}
{{- end }}
{{- if and $actorsOn (not (dig "controlPlaneUrl" "" $cfg)) }}
{{- $adminSecret := dig "adminKeySecret" "name" "actors-credentials" $cfg -}}
{{- $credentials := dig "credentialsSecret" "actors-credentials" $da -}}
{{- if ne $adminSecret $credentials }}
{{- fail (printf "%s.runtime.durableActors.adminKeySecret.name (%s) must be durable-actors.credentialsSecret (%s): the admin api-key lives in the control plane's credentials Secret" $name $adminSecret $credentials) }}
{{- end }}
{{- $adminKey := dig "adminKeySecret" "key" "api-key" $cfg -}}
{{- if ne $adminKey "api-key" }}
{{- fail (printf "%s.runtime.durableActors.adminKeySecret.key (%s) must be api-key: the control plane reads its admin api-key from credentialsSecret[api-key]" $name $adminKey) }}
{{- end }}
{{- /* durable-actors storage.artifactBucket (patch 14) overrides storage.bucket for code. */ -}}
{{- $bucket := dig "storage" "artifactBucket" "" $da | default (dig "storage" "bucket" "" $da) -}}
{{- $artifact := dig "deployer" "artifactBucket" "" $cfg -}}
{{- if and (dig "deployer" "enabled" true $cfg) $artifact (ne $artifact $bucket) }}
{{- fail (printf "%s.runtime.durableActors.deployer.artifactBucket (%s) must be durable-actors.storage.artifactBucket, or storage.bucket when unset (%s): the control plane reads compiled code only from that bucket" $name $artifact $bucket) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- if and $actorsOn (not $consumers) }}
{{- fail "components.durableActors=true has no consumer: set relaycast.runtime.backend or relayfile.runtime.backend to durable-actors without controlPlaneUrl (devRuntime consumers and consumers with an external controlPlaneUrl do not use the in-umbrella control plane)" }}
{{- end }}
{{- end }}

{{/*
Single-host mode (global.singleHost.host): the dashboard and the control API
share one host (/ and /cloud/api, /login, /relay-node, /api). Relaycast, History,
Relayfile and the durable-actors control plane cannot be served under a path
prefix on that host without app changes, so they stay on their own hosts and
the chart refuses to put them on the single host.
*/}}
{{- define "agent-relay.singleHostGaps" -}}
relaycast: the relaycast-self-host entrypoint refuses a --base-url with a path, the TypeScript SDK drops a base path, and relaycontrol and Desktop refuse a path-prefixed Relaycast URL
history: relay-control and Desktop require the History origin (sessionReadApiPublicUrl) to be a bare origin (it is both the reader token audience and the base URL handed to clients), so a /history prefix cannot be expressed
relayfile: the relayfile mount and listen clients build their WebSocket URLs by replacing the path, which drops a server base path
durable-actors: the control plane refuses a publicUrl with a path and issues actor WebSocket URLs at <origin>/v1/socket, and the SDK refuses a base path
{{- end -}}
{{- define "agent-relay.singleHostGap" -}}
{{- $name := .name -}}
{{- range $line := splitList "\n" (include "agent-relay.singleHostGaps" .root) }}{{ if hasPrefix (printf "%s: " $name) $line }}{{ trimPrefix (printf "%s: " $name) $line }}{{ end }}{{ end -}}
{{- end -}}
{{- define "agent-relay.validateSingleHost" -}}
{{- $single := dig "singleHost" "host" "" (.Values.global | default dict) -}}
{{- if $single }}
{{- if or (gt (len $single) 253) (regexMatch "(^|\\.)[0-9]+$" $single) (not (regexMatch "^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)*[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$" $single)) }}{{ fail "global.singleHost.host must be a lowercase DNS hostname (no scheme, port or path; labels of 1-63 characters that start and end with a letter or digit, not an IP address)" }}{{ end -}}
{{- $components := .Values.components | default dict -}}
{{- $cloudApi := index .Values "relay-control" | default dict -}}
{{- $sessions := index .Values "sessions-pipeline" | default dict -}}
{{- $urls := list
  (list "relaycast" "relaycast.baseUrl" (dig "baseUrl" "" (.Values.relaycast | default dict)) (dig "relaycast" true $components))
  (list "relaycast" "relay-control.services.relaycastPublicUrl" (dig "services" "relaycastPublicUrl" "" $cloudApi) (dig "control" true $components))
  (list "history" "relay-control.services.relayhistoryPublicUrl" (dig "services" "relayhistoryPublicUrl" "" $cloudApi) (dig "control" true $components))
  (list "history" "relay-control.services.sessionReadApiPublicUrl" (dig "services" "sessionReadApiPublicUrl" "" $cloudApi) (dig "control" true $components))
  (list "history" "sessions-pipeline.alleyoop.auth.historyOrigin" (dig "alleyoop" "auth" "historyOrigin" "" $sessions) (dig "sessionsPipeline" true $components))
  (list "history" "sessions-pipeline.sessionReadApi.origin" (dig "sessionReadApi" "origin" "" $sessions) (and (dig "sessionsPipeline" true $components) (dig "sessionReadApi" "enabled" false $sessions)))
  (list "history" "sessions-pipeline.ingestEdge.origin" (dig "ingestEdge" "origin" "" $sessions) (and (dig "sessionsPipeline" true $components) (dig "ingestEdge" "enabled" false $sessions)))
  (list "durable-actors" "durable-actors.publicUrl" (dig "publicUrl" "" (index .Values "durable-actors" | default dict)) (dig "durableActors" false $components))
-}}
{{- range $u := $urls }}
{{- $url := index $u 2 | toString -}}
{{- if and (index $u 3) $url (eq (lower (urlParse $url).hostname) $single) }}
{{- fail (printf "%s must not use global.singleHost.host (%s): %s cannot share the single host yet (%s). Keep it on its own host" (index $u 1) $single (index $u 0) (include "agent-relay.singleHostGap" (dict "root" $ "name" (index $u 0)))) }}
{{- end -}}
{{- end }}
{{- $leafHosts := list
  (list "relaycast" "relaycast.ingress.hosts" (dig "ingress" "hosts" (list) (.Values.relaycast | default dict)) (dig "relaycast" true $components))
-}}
{{- range $l := $leafHosts }}
{{- if and (index $l 3) (has $single (index $l 2)) }}
{{- fail (printf "%s must not include global.singleHost.host (%s): %s cannot share the single host yet (%s). Keep it on its own host" (index $l 1) $single (index $l 0) (include "agent-relay.singleHostGap" (dict "root" $ "name" (index $l 0)))) }}
{{- end -}}
{{- end }}
{{- if dig "relayfile" false $components }}
{{- range $h := dig "ingress" "hosts" (list) (.Values.relayfile | default dict) }}
{{- if eq (dig "host" "" $h) $single }}{{ fail (printf "relayfile.ingress.hosts must not include global.singleHost.host (%s): relayfile cannot share the single host yet (%s). Keep it on its own host" $single (include "agent-relay.singleHostGap" (dict "root" $ "name" "relayfile"))) }}{{ end -}}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{- /* Control-owned relaygate policy: relaygate and relay-control read the
shared Secrets from global.relaygate.controlPolicy; this checks what a parent
can't derive for its children: the Control Service relaygate pulls from. */ -}}
{{- define "agent-relay.validateControlPolicy" -}}
{{- $cp := dig "relaygate" "controlPolicy" dict (.Values.global | default dict) | default dict -}}
{{- if dig "enabled" false $cp -}}
{{- if not (include "agent-relay.gateOnly" .) }}{{ fail "global.relaygate.controlPolicy.enabled requires global.relaygate.gateOnly.enabled: relay-control manages relaygate's policy only on gate-only installs" }}{{ end -}}
{{- if not (dig "control" true (.Values.components | default dict)) }}{{ fail "global.relaygate.controlPolicy.enabled requires components.control" }}{{ end -}}
{{- $control := index .Values "relay-control" | default dict -}}
{{- $controlService := dig "fullnameOverride" "" $control | default (printf "%s-%s" .Release.Name (dig "nameOverride" "" $control | default "relay-control")) | trunc 63 | trimSuffix "-" -}}
{{- $want := dig "controlServiceName" "" $cp | default (printf "%s-relay-control" .Release.Name | trunc 63 | trimSuffix "-") -}}
{{- if ne $want $controlService }}{{ fail (printf "global.relaygate.controlPolicy.controlServiceName must be the relay-control Service %s (relaygate pulls the policy from it)" $controlService) }}{{ end -}}
{{- if ne (int (dig "controlServicePort" 80 $cp)) (int (dig "service" "port" 80 $control)) }}{{ fail (printf "global.relaygate.controlPolicy.controlServicePort must equal relay-control.service.port (%v)" (dig "service" "port" 80 $control)) }}{{ end -}}
{{- end -}}
{{- end }}

{{- /* relaygate's session access writers: with relaygate built in, each secret
relay-control holds (relay-control.relaygateSessionAccess) must be a Secret key
relaygate accepts for that writer: its current one, or its *Previous during a
rotation (relaygate first takes the new secret as current and keeps the old
one as previous, then relay-control switches). relay-control calls them at its
gate-only SESSION_READ_API_URL, relaygate's internal Sessions listener. relaygate may hold a secret relay-control
doesn't yet (rollout sets relaygate first). */ -}}
{{- define "agent-relay.validateRelaygateSessionAccess" -}}
{{- $control := index .Values "relay-control" | default dict -}}
{{- $access := dig "relaygateSessionAccess" dict $control | default dict -}}
{{- if and (kindIs "map" $access) (dig "control" true (.Values.components | default dict)) (dig "relaygate" false (.Values.components | default dict)) -}}
{{- $gate := .Values.relaygate | default dict -}}
{{- $any := false -}}
{{- range $pair := list (list "recoverySecret" "sessionRecoverySecret") (list "defaultsSecret" "sessionDefaultsSecret") }}
{{- $have := index $access (index $pair 0) | default dict -}}
{{- if and (kindIs "map" $have) (dig "name" "" $have) }}
{{- $any = true -}}
{{- $id := printf "%s/%s" (toString (dig "name" "" $have)) (toString (dig "key" "secret" $have)) -}}
{{- $want := dig "secrets" (index $pair 1) dict $gate | default dict -}}
{{- $prev := dig "secrets" (printf "%sPrevious" (index $pair 1)) dict $gate | default dict -}}
{{- $accepted := list -}}
{{- range $ref := list $want $prev }}{{ if and (kindIs "map" $ref) (dig "name" "" $ref) }}{{ $accepted = append $accepted (printf "%s/%s" (toString (dig "name" "" $ref)) (toString (dig "key" "secret" $ref))) }}{{ end }}{{ end -}}
{{- if not (has $id $accepted) }}{{ fail (printf "relay-control.relaygateSessionAccess.%s (%s) must be relaygate.secrets.%s, or %sPrevious during a rotation (relaygate accepts %s): relay-control calls relaygate's session access writer with a secret relaygate holds" (index $pair 0) $id (index $pair 1) (index $pair 1) (ternary "none" (join ", " $accepted) (empty $accepted))) }}{{ end -}}
{{- end }}
{{- end }}
{{- if and $any (not (include "agent-relay.gateOnly" .)) }}{{ fail "relay-control.relaygateSessionAccess with the built-in relaygate needs global.relaygate.gateOnly.enabled: the writers are served only on relaygate's internal Sessions listener, which relay-control's SESSION_READ_API_URL then reaches" }}{{ end }}
{{- end -}}
{{- end }}

{{- /* "true" when .name is a lowercase DNS name (RFC 1123 subdomain): at most
.max characters, each dot-separated label 1-63 letters, digits and inner
hyphens, so no empty label ("a..b") and no label starting or ending with "-". */ -}}
{{- define "agent-relay.isDnsName" -}}
{{- $name := toString .name -}}
{{- $ok := and $name (le (len $name) (int .max)) -}}
{{- range $l := splitList "." $name }}
{{- if not (and (le (len $l) 63) (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $l)) }}{{ $ok = false }}{{ end -}}
{{- end -}}
{{- if $ok }}true{{ end -}}
{{- end }}

{{- /* Compatibility default for upgrades whose saved values predate eksIngress.
Keep in step with values.yaml; the script/chart equivalence tests exercise both
normal defaults and the missing/null-key fallback, with Chief off and on. */ -}}
{{- define "agent-relay.eksDefaultControlPaths" -}}
{{- list "/cloud/api" "/login" "/relay-node" "/mcp" "/cloud/mcp"
  "/.well-known/oauth-protected-resource"
  "/.well-known/oauth-authorization-server"
  "/.well-known/openid-configuration"
  "/cloud/.well-known" "/cloud/oauth" "/cloud/shared" "/connect" "/cloud/connect" | toJson -}}
{{- end -}}

{{- /* Preserve a pre-existing dashboard mount inside a reserved public path
while that feature is off. The feature-on conflict is checked above for every
umbrella edge, so removing only this path never hides an enabled feature. */ -}}
{{- /* Keep this segment check in step with relay-webapp.appInsidePublicPath.
The webapp dependency can be disabled in an umbrella render. */ -}}
{{- define "agent-relay.appInsidePublicPath" -}}
{{- $app := trimSuffix "/" .appPath -}}
{{- if and $app (or (eq $app .path) (hasPrefix (printf "%s/" .path) $app)) }}true{{ end -}}
{{- end -}}
{{- define "agent-relay.mountAwareControlPaths" -}}
{{- $app := dig "runtime" "appPath" "/" (index .root.Values "relay-webapp" | default dict) -}}
{{- $paths := list -}}
{{- range $path := .paths -}}
{{- if not (and (has $path (list "/cloud/shared" "/connect" "/cloud/connect")) (include "agent-relay.appInsidePublicPath" (dict "appPath" $app "path" $path))) -}}
{{- $paths = append $paths $path -}}
{{- end -}}
{{- end -}}
{{- $paths | toJson -}}
{{- end -}}

{{- /* The personal assistant pages are opt-in: "true" only when Control selects
the assistants feature, so every other install renders the same routes as
before. A selection from valueFrom cannot be read here and adds nothing. */ -}}
{{- define "agent-relay.assistantsSelected" -}}
{{- $control := index .Values "relay-control" | default dict -}}
{{- $features := dig "selectedFeatures" list $control | default list -}}
{{- $on := and (kindIs "slice" $features) (has "assistants" $features) -}}
{{- range $e := ($control.extraEnv | default list) -}}
{{- if and (kindIs "map" $e) (eq (toString (get $e "name")) "SELFHOST_FEATURES") (hasKey $e "value") -}}
{{- range $feature := splitList "," (toString $e.value) -}}
{{- if eq (lower (trim $feature)) "assistants" }}{{ $on = true }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $on }}true{{ end -}}
{{- end -}}

{{- /* Dashboard-host paths plus the assistant pages when selected. A pinned
list gets the path too; an explicitly empty list stays empty. */ -}}
{{- define "agent-relay.withAssistantPath" -}}
{{- $paths := .paths -}}
{{- if and $paths (include "agent-relay.assistantsSelected" .root) (not (has "/cloud/assistants" $paths)) -}}
{{- $paths = append $paths "/cloud/assistants" -}}
{{- end -}}
{{- $paths | toJson -}}
{{- end -}}

{{- define "agent-relay.validatePublicMountOverlap" -}}
{{- if and (include "agent-relay.assistantsSelected" .) (include "agent-relay.appInsidePublicPath" (dict "appPath" (dig "runtime" "appPath" "/" (index .Values "relay-webapp" | default dict)) "path" "/cloud/assistants")) -}}
{{- fail "relay-webapp.runtime.appPath overlaps /cloud/assistants; remove assistants from relay-control.selectedFeatures or move the dashboard mount" -}}
{{- end -}}
{{- $control := index .Values "relay-control" | default dict -}}
{{- $app := dig "runtime" "appPath" "/" (index .Values "relay-webapp" | default dict) -}}
{{- if and (get ($control.sessionShares | default dict) "enabled") (include "agent-relay.appInsidePublicPath" (dict "appPath" $app "path" "/cloud/shared")) -}}
{{- fail (printf "relay-webapp.runtime.appPath=%s overlaps /cloud/shared; disable relay-control.sessionShares.enabled or move the dashboard mount before enabling Share" $app) -}}
{{- end -}}
{{- $connectOverlap := or (include "agent-relay.appInsidePublicPath" (dict "appPath" $app "path" "/connect")) (include "agent-relay.appInsidePublicPath" (dict "appPath" $app "path" "/cloud/connect")) -}}
{{- if $connectOverlap -}}
{{- $features := dig "selectedFeatures" list $control | default list -}}
{{- $connect := and (kindIs "slice" $features) (has "connect" $features) -}}
{{- $opaque := false -}}
{{- range $e := ($control.extraEnv | default list) -}}
{{- if and (kindIs "map" $e) (eq (toString (get $e "name")) "SELFHOST_FEATURES") -}}
{{- if not (hasKey $e "value") -}}
{{- $opaque = true -}}
{{- else -}}
{{- range $feature := splitList "," (toString $e.value) -}}
{{- if eq (lower (trim $feature)) "connect" }}{{ $connect = true }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $opaque }}{{ fail (printf "relay-webapp.runtime.appPath=%s overlaps a Connect public path and relay-control.extraEnv SELFHOST_FEATURES comes from valueFrom; use relay-control.selectedFeatures or move the dashboard mount" $app) }}{{ end -}}
{{- if $connect }}{{ fail (printf "relay-webapp.runtime.appPath=%s overlaps a Connect public path; remove connect from relay-control.selectedFeatures or move the dashboard mount before enabling Connect" $app) }}{{ end -}}
{{- end -}}
{{- end -}}

{{- /* An explicitly pinned ingress list can predate a new public feature.
Refuse to enable it if its dashboard-host routes would still hit the SPA. */ -}}
{{- define "agent-relay.validatePublicControlPaths" -}}
{{- $control := index .root.Values "relay-control" | default dict -}}
{{- if get ($control.sessionShares | default dict) "enabled" -}}
{{- if not (has "/cloud/shared" .paths) }}{{ fail (printf "%s.controlPaths must include /cloud/shared when relay-control.sessionShares.enabled=true" .edge) }}{{ end -}}
{{- end -}}
{{- $features := dig "selectedFeatures" list $control | default list -}}
{{- $connect := and (kindIs "slice" $features) (has "connect" $features) -}}
{{- /* An inherited extraEnv selection is valid with selectedFeatures=null.
Inspect it as well, so it cannot bypass a pinned public-path check. */ -}}
{{- range $e := ($control.extraEnv | default list) -}}
{{- if and (kindIs "map" $e) (eq (toString (get $e "name")) "SELFHOST_FEATURES") -}}
{{- if not (hasKey $e "value") -}}
{{- if or (not (has "/connect" $.paths)) (not (has "/cloud/connect" $.paths)) -}}
{{- fail (printf "%s.controlPaths cannot verify relay-control.extraEnv SELFHOST_FEATURES from valueFrom; add /connect and /cloud/connect to controlPaths, or use relay-control.selectedFeatures" $.edge) -}}
{{- end -}}
{{- $connect = true -}}
{{- else -}}
{{- range $feature := splitList "," (toString $e.value) -}}
{{- if eq (lower (trim $feature)) "connect" }}{{ $connect = true }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $connect -}}
{{- range $path := list "/connect" "/cloud/connect" -}}
{{- if not (has $path $.paths) }}{{ fail (printf "%s.controlPaths must include %s when relay-control.selectedFeatures includes connect" $.edge $path) }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* eksIngress: the primary edge's cast host and every edge's history host
(primary and extraEdges), for the gate checks. */ -}}
{{- define "agent-relay.eksPrimaryHost" -}}
{{- $e := .root.Values.eksIngress | default dict -}}
{{- with dig "domain" "" $e }}{{ ternary . (printf "%s.%s" $.role .) (eq $.role "dashboard") }}{{ else }}{{ dig "hosts" $.role "" $e }}{{ end -}}
{{- end }}

{{- define "agent-relay.eksHistoryHosts" -}}
{{- $e := .Values.eksIngress | default dict -}}
{{- $hosts := list -}}
{{- if and (eq (dig "enabled" false $e | toString) "true") (eq (dig "history" "enabled" false $e | toString) "true") }}
{{- $hosts = append $hosts (include "agent-relay.eksPrimaryHost" (dict "root" . "role" "history")) -}}
{{- range $x := dig "extraEdges" list $e | default list }}{{ if kindIs "map" $x }}{{ $hosts = append $hosts (dig "hosts" "history" "" $x) }}{{ end }}{{ end -}}
{{- end }}
{{- $hosts | toJson -}}
{{- end }}

{{- /* Upstream verification across charts: verifiers on (log or enforce)
need the signer on, and relaygate's kid must be one the verifiers accept, or
every proxied request is refused (enforce) or logged (log). */ -}}
{{- /* A kid as a string: an unquoted number (YAML 1000000) would otherwise print as 1e+06. */ -}}
{{- define "agent-relay.kid" -}}
{{- if or (kindIs "float64" .) (kindIs "int" .) (kindIs "int64" .) }}{{ printf "%.0f" (float64 .) }}{{ else }}{{ toString (. | default "") }}{{ end -}}
{{- end }}

{{- define "agent-relay.validateUpstreamAuth" -}}
{{- $ua := dig "relaygate" "upstreamAuth" dict (.Values.global | default dict) | default dict -}}
{{- $m := dig "verify" "mode" "off" $ua -}}
{{- if kindIs "bool" $m }}{{ $m = ternary "on" "off" $m }}{{ end -}}
{{- if not (has (toString $m) (list "off" "log" "enforce")) }}{{ fail (printf "global.relaygate.upstreamAuth.verify.mode must be off, log or enforce, got %q" (toString $m)) }}{{ end -}}
{{- if has (toString $m) (list "log" "enforce") }}
{{- if not (eq (dig "enabled" false $ua | toString) "true") }}{{ fail (printf "global.relaygate.upstreamAuth.verify.mode=%s requires upstreamAuth.enabled: relaygate must sign before the reader and ingest edge verify" $m) }}{{ end -}}
{{- /* Without gate-only the history host routes straight to the reader and
ingest edge, so every public History request would be unsigned: log would only
flood the logs and enforce would refuse them all. */ -}}
{{- if not (include "agent-relay.gateOnly" .) }}{{ fail (printf "global.relaygate.upstreamAuth.verify.mode=%s requires global.relaygate.gateOnly.enabled: without it public History requests reach the reader and ingest edge directly, unsigned, and would be logged (log) or refused (enforce)" $m) }}{{ end -}}
{{- $pk := dig "verify" "publicKeys" dict $ua -}}
{{- $kid := include "agent-relay.kid" (dig "kid" "" $ua) -}}
{{- $cur := include "agent-relay.kid" (dig "currentKid" "" $pk) -}}
{{- $prev := include "agent-relay.kid" (dig "previousKid" "" $pk) -}}
{{- if not (has $kid (compact (list $cur $prev))) }}{{ fail "global.relaygate.upstreamAuth.kid must be verify.publicKeys.currentKid or previousKid: the verifiers would not accept relaygate's assertions" }}{{ end -}}
{{- if and (dig "secretName" "" $pk) (eq (toString $pk.secretName) (toString (dig "privateKey" "name" "" $ua))) }}{{ fail "global.relaygate.upstreamAuth.verify.publicKeys.secretName must not be the Secret holding the private key (upstreamAuth.privateKey.name): verifiers must never mount private key material" }}{{ end -}}
{{- if ne (empty (dig "previousKey" "" $pk)) (empty $prev) }}{{ fail "global.relaygate.upstreamAuth.verify.publicKeys.previousKey and previousKid go together" }}{{ end -}}
{{- if and $prev (eq $prev $cur) }}{{ fail "global.relaygate.upstreamAuth.verify.publicKeys.previousKid must differ from currentKid" }}{{ end -}}
{{- end }}
{{- end }}

{{/* Allow phased deployment. Where both ends are configured their references must agree. */}}
{{- define "agent-relay.validateShepherdSecrets" -}}
{{- $components := .Values.components | default dict -}}
{{- $gate := dict -}}
{{- $edge := dict -}}
{{- $history := dict -}}
{{- if dig "relaygate" false $components -}}
{{- $gate = .Values.relaygate | default dict -}}
{{- end -}}
{{- if dig "sessionsPipeline" true $components -}}
{{- $edge = (index .Values "sessions-pipeline" | default dict).ingestEdge | default dict -}}
{{- end -}}
{{- if dig "control" true $components -}}
{{- $history = ((index .Values "relay-control" | default dict).shepherds | default dict).history | default dict -}}
{{- end -}}
{{- $ingestOn := and $edge.enabled $edge.shepherdBatch -}}
{{- $gateRef := dig "secrets" "shepherdHistorySecret" dict $gate -}}
{{- if and $gate.shepherdHistory $ingestOn $gateRef $edge.shepherdSecret (eq $gateRef.name $edge.shepherdSecret.name) -}}
{{- fail "shepherd history requires distinct gate and ingest Secrets" -}}
{{- end -}}
{{- if and $history $gate.shepherdHistory (not (deepEqual $history.gateSecret $gateRef)) -}}
{{- fail "relay-control.shepherds.history.gateSecret must match relaygate.secrets.shepherdHistorySecret" -}}
{{- end -}}
{{- if and $history $ingestOn (not (deepEqual $history.ingestSecret $edge.shepherdSecret)) -}}
{{- fail "relay-control.shepherds.history.ingestSecret must match sessions-pipeline.ingestEdge.shepherdSecret" -}}
{{- end -}}
{{- end -}}

{{/* Allow listener-first rollout. A client selecting internal trust must point at this release's Control API. */}}
{{- define "agent-relay.validateIntrospectionTLS" -}}
{{- $components := .Values.components | default dict -}}
{{- $control := index .Values "relay-control" | default dict -}}
{{- $gate := .Values.relaygate | default dict -}}
{{- $edge := (index .Values "sessions-pipeline" | default dict).ingestEdge | default dict -}}
{{- $gateEnabled := dig "relaygate" false $components -}}
{{- $edgeEnabled := and (dig "sessionsPipeline" true $components) $edge.enabled -}}
{{- $listener := and (dig "control" true $components) (dig "introspection" "tlsSecret" "" $control) -}}
{{- if $listener -}}
{{- if and $gateEnabled (ne (default .Release.Name $control.introspection.gateRelease) .Release.Name) }}{{ fail "relay-control.introspection.gateRelease must match the umbrella release when relaygate is enabled" }}{{ end -}}
{{- if and $edgeEnabled (ne (default .Release.Name $control.introspection.ingestRelease) .Release.Name) }}{{ fail "relay-control.introspection.ingestRelease must match the umbrella release when the ingest edge is enabled" }}{{ end -}}
{{- /* The private key must stay on Control even when clients have not switched yet. */ -}}
{{- range $name, $default := dict "gkeIngress" "" "traefikIngress" "agent-relay-tls" -}}
{{- $ingress := index $.Values $name | default dict -}}
{{- if and $ingress.enabled (eq (toString $listener) (dig "tlsSecretName" $default $ingress | toString)) }}{{ fail (printf "relay-control.introspection.tlsSecret must be distinct from %s.tlsSecretName" $name) }}{{ end -}}
{{- end -}}
{{- range $client := list (list $gateEnabled $gate) (list $edgeEnabled $edge) -}}
{{- if index $client 0 -}}
{{- range (index $client 1).imagePullSecrets -}}
{{- if eq (toString $listener) (toString .name) }}{{ fail "relay-control.introspection.tlsSecret must be distinct from client imagePullSecrets" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if $gateEnabled -}}
{{- range $key, $ref := $gate.secrets -}}
{{- if and (kindIs "map" $ref) (eq (toString $listener) (toString $ref.name)) }}{{ fail (printf "relay-control.introspection.tlsSecret must be distinct from relaygate.secrets.%s" $key) }}{{ end -}}
{{- end -}}
{{- if eq (toString $listener) (dig "relaygate" "upstreamAuth" "privateKey" "name" "" ($.Values.global | default dict) | toString) }}{{ fail "relay-control.introspection.tlsSecret must be distinct from the upstream assertion key" }}{{ end -}}
{{- end -}}
{{- if $edgeEnabled -}}
{{- $refs := list
  (dig "config" "existingSecret" "" $edge)
  (dig "locker" "existingSecret" "" $edge)
  (dig "analytics" "existingSecret" "" $edge)
  (dig "uploadDirect" "witness" "existingSecret" "" $edge)
  (dig "uploadDirect" "rthVerifier" "jwtSecret" "existingSecret" "" $edge)
  (dig "shepherdSecret" "name" "" $edge) -}}
{{- $sessionCreated := and (kindIs "map" $edge.sessionCreated) (eq (dig "enabled" false $edge.sessionCreated) true) -}}
{{- if $sessionCreated }}{{ $refs = append $refs (dig "sessionCreated" "secret" "name" "" $edge) }}{{ end -}}
{{- if has $listener $refs }}{{ fail "relay-control.introspection.tlsSecret must be distinct from ingestEdge credentials" }}{{ end -}}
{{- /* With the listener on, Control's main port is never 8443 (relay-control refuses it), so a :8443 origin of the
Control Service is the introspection listener, which does not serve /internal/v1/events/session-created. */ -}}
{{- if $sessionCreated -}}
{{- $controlService := dig "fullnameOverride" "" $control | default (printf "%s-%s" .Release.Name (dig "nameOverride" "" $control | default "relay-control")) | trunc 63 | trimSuffix "-" -}}
{{- if regexMatch (printf "^https?://%s[.]%s[.]svc([.]cluster[.]local)?:8443$" (regexQuoteMeta $controlService) (regexQuoteMeta .Release.Namespace)) (trim (toString (dig "sessionCreated" "controlUrl" "" $edge))) }}{{ fail "sessions-pipeline.ingestEdge.sessionCreated.controlUrl must be Control's main HTTP Service port (relay-control service.port), not the 8443 introspection listener" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $gateTLS := and $gateEnabled (dig "control" "caConfigMap" "" $gate) -}}
{{- $edgeTLS := and $edgeEnabled (dig "relaycontrol" "caConfigMap" "" $edge) -}}
{{- $mutual := dig "introspection" "requireClientCert" false $control -}}
{{- $gateKey := dig "control" "clientTLSSecret" "" $gate -}}
{{- $edgeKey := dig "relaycontrol" "clientTLSSecret" "" $edge -}}
{{- if and $gateEnabled $edgeEnabled $gateKey (eq $gateKey $edgeKey) }}{{ fail "clientTLSSecret must be distinct per client" }}{{ end -}}
{{- range $pair := list (list $gateTLS $gateKey $gateEnabled) (list $edgeTLS $edgeKey $edgeEnabled) -}}
{{- $key := index $pair 1 -}}
{{- if and (index $pair 0) (ne $mutual (not (empty $key))) }}{{ fail "clientTLSSecret must match Control requireClientCert" }}{{ end -}}
{{- if and (index $pair 2) $key (eq (toString $listener) $key) }}{{ fail "clientTLSSecret must be distinct from tlsSecret" }}{{ end -}}
{{- end -}}
{{- if or $gateTLS $edgeTLS -}}
{{- if not $listener }}{{ fail "internal Control trust requires relay-control.introspection.tlsSecret" }}{{ end -}}
{{- $service := dig "fullnameOverride" "" $control | default (printf "%s-%s" .Release.Name (dig "nameOverride" "" $control | default "relay-control")) | trunc 63 | trimSuffix "-" -}}
{{- $origin := printf "https://%s.%s.svc.cluster.local:8443" $service .Release.Namespace -}}
{{- if and $gateTLS (or (ne (default "relaygate" $gate.nameOverride) "relaygate") (ne $gate.control.introspectUrl (printf "%s/internal/v1/auth/introspect" $origin))) }}{{ fail (printf "internal trust requires relaygate name and relaygate.control.introspectUrl=%s/internal/v1/auth/introspect" $origin) }}{{ end -}}
{{- if and $edgeTLS (ne $edge.relaycontrol.url $origin) }}{{ fail (printf "internal trust requires sessions-pipeline.ingestEdge.relaycontrol.url=%s" $origin) }}{{ end -}}
{{- end -}}
{{- end -}}
