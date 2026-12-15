{{- /*
Database credential guard (databaseGuard in values.yaml,
docs/self-hosted-rds-manual-setup.md "Credential guard").

agent-relay.dbGuard.targets: JSON list of every database URL this release's
workloads read from a Secret, one entry per Secret key:
  secret, key   the Secret and key
  format        url (a bare postgres:// URL) or json (a JSON object holding it)
  field         the JSON field holding the URL (format json)
  role          the login's job; two different roles must not share a login
  relaycast     owner or runtime: relaycast's own identity check applies in full
  allowMaster   true only for the HoopDb owner on Cloud SQL or legacy
                master-owner RDS installs
  external      the Secret comes from this release's ExternalSecrets, so it may
                not exist before the install
  ca            the CA the component itself verifies TLS with ({kind, name,
                key}); empty means relaycast.postgresCa
  caFile        where the hook and status test mount that CA
Only enabled components contribute, and only Secrets an operator supplies:
in-cluster HoopDb (sessions-pipeline.hoopdb.enabled) is chart-managed and skipped.
*/ -}}
{{- /* {kind,name,key} for a CA given as configMap/secret/key fields, or {}. */ -}}
{{- define "agent-relay.dbGuard.caRef" -}}
{{- $c := . | default dict -}}
{{- if and (hasKey $c "enabled") (not $c.enabled) }}{}{{ else if $c.configMap }}{{ dict "kind" "configMap" "name" $c.configMap "key" ($c.key | default "ca.crt") | toJson }}{{ else if $c.secret }}{{ dict "kind" "secret" "name" $c.secret "key" ($c.key | default "ca.crt") | toJson }}{{ else }}{}{{ end -}}
{{- end }}

{{- /* With global.rdsCa.bundle a component may name no CA at all and still
verify against the chart-managed rds-ca: the guard checks with the CA each
component actually uses (_rds-ca.tpl, the same rules as the subcharts).
pgCa: root, ca (a postgresCa block), path, want (default true) -> the block.
tlsCa: root, pg (a postgres TLS block), path, want -> {configMap, key}. */ -}}
{{- define "agent-relay.dbGuard.pgCa" -}}
{{- $ca := deepCopy (.ca | default dict) -}}
{{- if or (not (hasKey . "want")) .want -}}
{{- $ca = mergeOverwrite $ca (include "agent-relay.rdsCa.apply" (dict "root" .root "ca" $ca "path" .path "fields" (dict "configMap" "configMap" "key" "key" "sha256" "sha256" "secret" "secret" "enabled" "enabled")) | fromJson) -}}
{{- end -}}
{{- toJson $ca -}}
{{- end }}
{{- define "agent-relay.dbGuard.tlsCa" -}}
{{- $pg := deepCopy (.pg | default dict) -}}
{{- if .want }}{{ $pg = mergeOverwrite $pg (include "agent-relay.rdsCa.apply" (dict "root" .root "ca" $pg "path" .path "fields" (dict "configMap" "caConfigMap" "key" "caKey" "sha256" "caSha256")) | fromJson) }}{{ end -}}
{{- dict "configMap" (get $pg "caConfigMap" | default "") "key" (get $pg "caKey" | default "ca.crt") | toJson -}}
{{- end }}

{{- define "agent-relay.dbGuard.targets" -}}
{{- $v := .Values -}}
{{- $components := $v.components | default dict -}}
{{- $es := $v.externalSecrets | default dict -}}
{{- $esSecrets := dict -}}
{{- if $es.enabled }}{{ $esSecrets = $es.secrets | default dict }}{{ end -}}
{{- $out := list -}}
{{- if dig "control" true $components -}}
{{- $c := index $v "relay-control" | default dict -}}
{{- $secret := toString ($c.existingSecret | default "") -}}
{{- $ca := include "agent-relay.dbGuard.caRef" (include "agent-relay.dbGuard.pgCa" (dict "root" $ "ca" (get $c "postgresCa") "path" "relay-control.postgresCa") | fromJson) | fromJson -}}
{{- if $secret -}}
{{- $out = append $out (dict "secret" $secret "key" (dig "secretKeys" "databaseUrl" "database-url" $c) "format" "url" "role" "relay-control runtime" "ca" $ca) -}}
{{- /* With migrations off the owner credential lives outside this release. */ -}}
{{- if dig "migrations" "enabled" true $c -}}
{{- $out = append $out (dict "secret" $secret "key" (dig "secretKeys" "databaseMigrationsUrl" "database-migrations-url" $c) "format" "url" "role" "relay-control migrations owner" "ca" $ca) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $rc := index $v "relaycast" | default dict -}}
{{- if and (dig "relaycast" true $components) (eq (dig "runtime" "backend" "" $rc | toString) "postgres") -}}
{{- $secret := toString ($rc.existingSecret | default "") -}}
{{- if $secret -}}
{{- $ca := include "agent-relay.dbGuard.caRef" (include "agent-relay.dbGuard.pgCa" (dict "root" $ "ca" (get $rc "postgresCa") "path" "relaycast.postgresCa") | fromJson) | fromJson -}}
{{- $out = append $out (dict "secret" $secret "key" (dig "secretKeys" "databaseOwnerUrl" "database-owner-url" $rc) "format" "url" "role" "relaycast owner" "relaycast" "owner" "ca" $ca) -}}
{{- $out = append $out (dict "secret" $secret "key" (dig "secretKeys" "databaseRuntimeUrl" "database-runtime-url" $rc) "format" "url" "role" "relaycast runtime" "relaycast" "runtime" "ca" $ca) -}}
{{- end -}}
{{- end -}}
{{- $sp := index $v "sessions-pipeline" | default dict -}}
{{- if and (dig "sessionsPipeline" true $components) (not (dig "hoopdb" "enabled" true $sp)) -}}
{{- $migrations := dig "worker" "migrations" dict $sp -}}
{{- $allowMaster := or (eq $migrations.databaseMode "cloudsql") (eq $migrations.rdsLayout "master-owner") -}}
{{- $workerCa := include "agent-relay.dbGuard.caRef" (include "agent-relay.dbGuard.pgCa" (dict "root" $ "ca" (dig "worker" "postgresCa" dict $sp) "path" "worker.postgresCa") | fromJson) | fromJson -}}
{{- $runtime := dig "worker" "hoopdb" dict $sp | default dict -}}
{{- if $runtime.existingSecret -}}
{{- $out = append $out (dict "secret" $runtime.existingSecret "key" ($runtime.key | default "HOOPDB_URL") "format" "url" "role" "HoopDb runtime" "ca" $workerCa) -}}
{{- end -}}
{{- $mig := dig "worker" "migrations" "hoopdb" dict $sp | default dict -}}
{{- if and $mig.existingSecret $mig.key -}}
{{- $out = append $out (dict "secret" $mig.existingSecret "key" $mig.key "format" "url" "role" "HoopDb owner" "allowMaster" $allowMaster "ca" $workerCa) -}}
{{- end -}}
{{- $read := $sp.sessionReadApi | default dict -}}
{{- if and $read.enabled (dig "config" "existingSecret" "" $read) -}}
{{- $out = append $out (dict "secret" $read.config.existingSecret "key" ($read.config.key | default "RELAYHISTORY_READ_API_SECRET") "format" "json" "field" "supabase_url" "role" "read API" "ca" (include "agent-relay.dbGuard.caRef" (include "agent-relay.dbGuard.pgCa" (dict "root" $ "ca" (get $read "postgresCa") "path" "sessionReadApi.postgresCa" "want" (eq (dig "postgres" "tlsProfile" "" $read | toString) "custom-ca")) | fromJson) | fromJson)) -}}
{{- end -}}
{{- $ingest := $sp.ingestEdge | default dict -}}
{{- if and $ingest.enabled (dig "config" "existingSecret" "" $ingest) -}}
{{- $out = append $out (dict "secret" $ingest.config.existingSecret "key" ($ingest.config.databaseUrlKey | default "database-url") "format" "url" "role" "ingest edge" "ca" (include "agent-relay.dbGuard.caRef" (include "agent-relay.dbGuard.tlsCa" (dict "root" $ "pg" (dig "postgres" dict $ingest) "path" "ingestEdge.postgres" "want" (eq (dig "postgres" "tlsProfile" "custom-ca" $ingest | default "custom-ca" | toString) "custom-ca")) | fromJson) | fromJson)) -}}
{{- end -}}
{{- $search := $sp.searchIndexer | default dict -}}
{{- $searchRuns := or $search.enabled (dig "v2" "enabled" false $search) -}}
{{- $searchCa := include "agent-relay.dbGuard.caRef" (include "agent-relay.dbGuard.tlsCa" (dict "root" $ "pg" (dig "postgres" dict $search) "path" "searchIndexer.postgres" "want" (and $searchRuns (eq (dig "postgres" "tlsProfile" "custom-ca" $search | toString) "custom-ca"))) | fromJson) | fromJson -}}
{{- if $searchRuns -}}
{{- if dig "config" "existingSecret" "" $search -}}
{{- $out = append $out (dict "secret" $search.config.existingSecret "key" ($search.config.key | default "RELAYHISTORY_PIPELINE_CONSUMER_SECRET") "format" "json" "field" "hoopdb_url" "role" "search indexer runtime" "ca" $searchCa) -}}
{{- end -}}
{{- if and (dig "bootstrap" "enabled" false $search) (dig "bootstrap" "existingSecret" "" $search) -}}
{{- $out = append $out (dict "secret" $search.bootstrap.existingSecret "key" ($search.bootstrap.key | default "RELAYHISTORY_PIPELINE_CONSUMER_SECRET") "format" "json" "field" "hoopdb_url" "role" "HoopDb owner" "allowMaster" $allowMaster "ca" $searchCa) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* One entry per Secret key and role: a key read by two different roles
(a shared owner/runtime URL) stays twice so the shared-login check sees it. */ -}}
{{- $fallbackCa := include "agent-relay.dbGuard.caRef" (include "agent-relay.dbGuard.pgCa" (dict "root" $ "ca" (dig "postgresCa" dict $rc) "path" "relaycast.postgresCa" "want" (eq (dig "runtime" "backend" "" $rc | toString) "postgres")) | fromJson) | fromJson -}}
{{- $seen := dict -}}
{{- $uniq := list -}}
{{- range $t := $out -}}
{{- $id := printf "%s/%s/%s" $t.secret $t.key $t.role -}}
{{- if hasKey $seen $id }}{{ continue }}{{ end -}}
{{- $_ := set $seen $id true -}}
{{- $_ := set $t "external" (hasKey $esSecrets $t.secret) -}}
{{- $_ := set $t "allowMaster" (eq (toString (get $t "allowMaster")) "true") -}}
{{- if not (get $t "ca") }}{{ $_ := set $t "ca" $fallbackCa }}{{ end -}}
{{- if $t.ca }}{{ $_ := set $t "caFile" (printf "/etc/postgres-ca/%s/ca.crt" (include "agent-relay.dbGuard.caDir" $t.ca)) }}{{ end -}}
{{- $uniq = append $uniq $t -}}
{{- end -}}
{{- toJson $uniq -}}
{{- end }}

{{- define "agent-relay.dbGuard.caDir" -}}
{{- printf "%s/%s/%s" .kind .name .key | sha256sum | trunc 12 -}}
{{- end }}

{{- define "agent-relay.dbGuard.enabled" -}}
{{- $g := .Values.databaseGuard | default dict -}}
{{- if not (hasKey $g "enabled") }}true{{ else if not (kindIs "bool" $g.enabled) }}{{ fail "databaseGuard.enabled must be true or false" }}{{ else if $g.enabled }}true{{ end -}}
{{- end }}

{{- /* Where the db-guard hook refuses PostgreSQL older than 16: "all" with
databaseGuard.repair, "hoopdb" for the dedicated hoopdb_owner layout (its RDS
security model needs 16+), "" otherwise, so an existing PostgreSQL 15 install
(legacy master-owner HoopDb, or no HoopDb) upgrades as before. */ -}}
{{- define "agent-relay.dbGuard.requirePg16" -}}
{{- $sp := index .Values "sessions-pipeline" | default dict -}}
{{- if include "agent-relay.dbRepair.enabled" . -}}
all
{{- else if and (dig "sessionsPipeline" true (.Values.components | default dict)) (not (dig "hoopdb" "enabled" true $sp)) (eq (dig "worker" "migrations" "rdsLayout" "" $sp | toString) "separate-database") -}}
hoopdb
{{- end -}}
{{- end }}

{{- define "agent-relay.dbGuard.pointer" -}}
{{- if include "agent-relay.dbRepair.enabled" . -}}
databaseGuard.repair is on and these logins are still wrong (a missing Secret must be created first, even empty): read why with kubectl -n {{ .Release.Namespace }} logs job/{{ printf "%s-db-guard" .Release.Name | trunc 52 | trimSuffix "-" }} (and job/{{ include "agent-relay.dbRepair.name" (dict "root" . "suffix" "db-repair" "max" 52) }} while it exists), or see docs/self-hosted-rds-manual-setup.md §1.3 (https://agentrelay.com/docs/self-hosting/troubleshooting#database-logins).
{{- else -}}
Fix: create any missing Secret (even empty), then run the same helm command again with --set databaseGuard.repair.enabled=true: the chart then creates one dedicated login per service with the master login these Secrets hold (or databaseGuard.repair.masterSecret) and rewrites only their database URL keys. Or run scripts/selfhost/configure-rds.sh, or see docs/self-hosted-rds-manual-setup.md §1.3 (https://agentrelay.com/docs/self-hosting/troubleshooting#database-logins).
{{- end -}}
{{- end }}

{{- /*
Render-time check with Helm lookup. lookup returns nothing under helm
template, helm install/upgrade --dry-run (client) and helm lint, so the check
runs only against a live cluster: it is skipped unless the release
namespace's default ServiceAccount answers (namespaced, so the documented
namespace-scoped operator Role suffices; docs/selfhost-secret-access.md).
Fails the render with every problem at once, before anything is applied.
*/ -}}
{{- define "agent-relay.dbGuard.render" -}}
{{- if include "agent-relay.dbGuard.enabled" . -}}
{{- if lookup "v1" "ServiceAccount" .Release.Namespace "default" -}}
{{- $g := .Values.databaseGuard | default dict -}}
{{- $masters := list -}}
{{- range ($g.masterLogins | default list) }}{{ $masters = append $masters (lower (toString .)) }}{{ end -}}
{{- $problems := list -}}
{{- /* databaseGuard.repair rewrites every URL below before the check hook
runs: only what it cannot fix (a missing Secret) stops the render. */ -}}
{{- $repair := include "agent-relay.dbRepair.enabled" . -}}
{{- $byLogin := dict -}}
{{- $cache := dict -}}
{{- range $t := (include "agent-relay.dbGuard.targets" . | fromJsonArray) -}}
{{- $label := printf "%s: %s" $t.secret $t.key -}}
{{- if not (hasKey $cache $t.secret) }}{{ $_ := set $cache $t.secret (lookup "v1" "Secret" $.Release.Namespace $t.secret | default dict) }}{{ end -}}
{{- $s := get $cache $t.secret -}}
{{- if not $s -}}
{{- if not $t.external }}{{ $problems = append $problems (printf "%s: Secret %q does not exist in namespace %q (it must hold %s, the %s database URL)." $t.secret $t.secret $.Release.Namespace $t.key $t.role) }}{{ end -}}
{{- continue -}}
{{- end -}}
{{- if $repair }}{{ continue }}{{ end -}}
{{- $data := $s.data | default dict -}}
{{- if not (hasKey $data $t.key) -}}
{{- $problems = append $problems (printf "%s has no key %s (the %s database URL)." $t.secret $t.key $t.role) -}}
{{- continue -}}
{{- end -}}
{{- $raw := trim (b64dec (get $data $t.key)) -}}
{{- $url := $raw -}}
{{- if eq $t.format "json" -}}
{{- if regexMatch "^postgres(ql)?://" $raw -}}
{{- $problems = append $problems (printf "%s holds a bare URL; it must be JSON {%q:\"postgresql://...\"}." $label $t.field) -}}
{{- continue -}}
{{- end -}}
{{- $obj := dict -}}
{{- if hasPrefix "{" $raw }}{{ $obj = fromJson $raw }}{{ end -}}
{{- if or (not $obj) (hasKey $obj "Error") (not (kindIs "string" (get $obj $t.field))) -}}
{{- $problems = append $problems (printf "%s is not JSON with a %q field; it must be {%q:\"postgresql://...\"}." $label $t.field $t.field) -}}
{{- continue -}}
{{- end -}}
{{- $url = trim (get $obj $t.field) -}}
{{- else if hasPrefix "{" $raw -}}
{{- $problems = append $problems (printf "%s holds JSON; it must be a bare postgresql:// URL." $label) -}}
{{- continue -}}
{{- end -}}
{{- /* Parsed with regexes, never urlParse: its errors would echo the URL and password. */ -}}
{{- $authority := regexReplaceAll "^postgres(ql)?://([^/?#]*).*$" $url "${2}" -}}
{{- if or (not (regexMatch "^postgres(ql)?://" $url)) (not (contains "@" $authority)) -}}
{{- $problems = append $problems (printf "%s is not a postgres:// or postgresql:// URL with a login (user@host)." $label) -}}
{{- continue -}}
{{- end -}}
{{- $at := splitList "@" $authority -}}
{{- $hostport := last $at -}}
{{- $user := index (splitList ":" (join "@" (initial $at))) 0 -}}
{{- $host := regexReplaceAll ":[0-9]*$" (trimAll "[]" $hostport) "" -}}
{{- if not $user -}}
{{- $problems = append $problems (printf "%s names no login (user) in its URL." $label) -}}
{{- continue -}}
{{- end -}}
{{- if not $host -}}
{{- $problems = append $problems (printf "%s names no database host in its URL." $label) -}}
{{- continue -}}
{{- end -}}
{{- if and (has (lower $user) $masters) (not $t.allowMaster) -}}
{{- $what := "a database master/administrator login" -}}
{{- if contains ".rds.amazonaws.com" $host }}{{ $what = "the RDS master user" }}{{ end -}}
{{- $problems = append $problems (printf "%s logs in as %q (%s). Each service needs its own login." $label $user $what) -}}
{{- continue -}}
{{- end -}}
{{- if and (eq $t.role "HoopDb owner") (not (hasKey $byLogin "__hoopOwner")) }}{{ $_ := set $byLogin "__hoopOwner" (dict "user" $user "label" $label "master" (has (lower $user) $masters)) }}{{ end -}}
{{- $prev := get $byLogin $user -}}
{{- if and $prev (ne $prev.role $t.role) -}}
{{- $problems = append $problems (printf "%s: %s and %s both log in as %q; the %s and the %s need different logins." $prev.secret $prev.key $label $user $prev.role $t.role) -}}
{{- else if not $prev -}}
{{- $_ := set $byLogin $user (dict "secret" $t.secret "key" $t.key "role" $t.role) -}}
{{- end -}}
{{- end -}}
{{- /* A later plain helm upgrade without configure-rds.sh's layout setting
leaves rdsLayout unset (the legacy preflight), which refuses a dedicated
owner: the migrate Job fails with rds_profile_unproven. */ -}}
{{- $sp := index .Values "sessions-pipeline" | default dict -}}
{{- $owner := get $byLogin "__hoopOwner" -}}
{{- if and $owner (not $owner.master) (dig "worker" "migrations" "enabled" true $sp) (eq (dig "worker" "migrations" "databaseMode" "" $sp | toString) "rds") (not (dig "worker" "migrations" "rdsLayout" "" $sp)) -}}
{{- $problems = append $problems (printf "sessions-pipeline.worker.migrations.rdsLayout is unset, but %s logs in as %q, a dedicated HoopDb owner: set rdsLayout: separate-database in your values file (scripts/selfhost/configure-rds.sh writes it there). Without it the HoopDb migrate Job fails with rds_profile_unproven." $owner.label $owner.user) -}}
{{- end -}}
{{- if $problems -}}
{{- $header := "AR_DB_LOGIN: the database credentials in this release's Secrets are wrong; nothing was installed or changed:" -}}
{{- $footer := printf "%s Then run helm again. (databaseGuard.enabled=false turns this check off, only for a setup it does not understand.)" (include "agent-relay.dbGuard.pointer" .) -}}
{{- fail (printf "\n%s\n  - %s\n%s" $header (join "\n  - " $problems) $footer) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{- /* The live privilege check (pre-install/pre-upgrade hook) runs in the
relaycast image, whose @relaycast/engine/adapters/postgres verifyIdentity is
the single source of the identity rules. Rendered when the guard is on, the
hook is on, relaycast runs on PostgreSQL (so its image and CA exist) and there
is at least one target. */ -}}
{{- define "agent-relay.dbGuard.hookEnabled" -}}
{{- $g := .Values.databaseGuard | default dict -}}
{{- $rc := index .Values "relaycast" | default dict -}}
{{- if and (include "agent-relay.dbGuard.enabled" .) (dig "privilegeCheck" "enabled" true $g) (dig "relaycast" true (.Values.components | default dict)) (eq (dig "runtime" "backend" "" $rc | toString) "postgres") (include "agent-relay.dbGuard.pgCa" (dict "root" . "ca" (dig "postgresCa" dict $rc) "path" "relaycast.postgresCa") | fromJson).enabled (include "agent-relay.dbGuard.targets" . | fromJsonArray) }}true{{ end -}}
{{- end }}

{{- /* Image for the guard hook and the status test: databaseGuard.privilegeCheck.image,
else relaycast.runtime.postgres.image. */ -}}
{{- define "agent-relay.dbGuard.image" -}}
{{- $g := .Values.databaseGuard | default dict -}}
{{- $image := dig "privilegeCheck" "image" dict $g | default dict -}}
{{- if not $image.digest }}{{ $image = dig "runtime" "postgres" "image" dict (index .Values "relaycast" | default dict) }}{{ end -}}
{{- if not (regexMatch "^sha256:[a-f0-9]{64}$" (toString $image.digest)) }}{{ fail "databaseGuard.privilegeCheck.image (default relaycast.runtime.postgres.image) needs a sha256 digest" }}{{ end -}}
{{- printf "%s@%s" $image.repository $image.digest -}}
{{- end }}

{{- /* Secret name -> sorted keys, for the mounts. */ -}}
{{- define "agent-relay.dbGuard.secretKeys" -}}
{{- $secrets := dict -}}
{{- range (include "agent-relay.dbGuard.targets" . | fromJsonArray) }}{{ $_ := set $secrets .secret (append (get $secrets .secret | default list) .key | uniq | sortAlpha) }}{{ end -}}
{{- toJson $secrets -}}
{{- end }}

{{- /* Distinct CA sources across targets: caDir -> {kind,name,key}. */ -}}
{{- define "agent-relay.dbGuard.caSources" -}}
{{- $cas := dict -}}
{{- range (include "agent-relay.dbGuard.targets" . | fromJsonArray) }}{{ if .ca }}{{ $_ := set $cas (include "agent-relay.dbGuard.caDir" .ca) .ca }}{{ end }}{{ end -}}
{{- toJson $cas -}}
{{- end }}

{{- define "agent-relay.dbGuard.volumeMounts" -}}
- { name: script, mountPath: /opt/relaycast/db-guard, readOnly: true }
{{- range $dir := keys (include "agent-relay.dbGuard.caSources" . | fromJson) | sortAlpha }}
- { name: {{ printf "ca-%s" $dir }}, mountPath: {{ printf "/etc/postgres-ca/%s" $dir }}, readOnly: true }
{{- end }}
{{- range $i, $s := keys (include "agent-relay.dbGuard.secretKeys" . | fromJson) | sortAlpha }}
- { name: {{ printf "secret-%d" $i }}, mountPath: {{ printf "/db-guard/secrets/%s" $s | quote }}, readOnly: true }
{{- end }}
{{- end }}

{{- /* root, configMap: the script ConfigMap name. */ -}}
{{- define "agent-relay.dbGuard.volumes" -}}
{{- $secrets := include "agent-relay.dbGuard.secretKeys" .root | fromJson -}}
- name: script
  configMap: { name: {{ .configMap }} }
{{- $managed := include "agent-relay.rdsCa" .root -}}
{{- range $dir, $ca := include "agent-relay.dbGuard.caSources" .root | fromJson }}
- name: {{ printf "ca-%s" $dir }}
  {{- if and (ne (toString $.hook) "false") $managed (eq $ca.kind "configMap") (eq $ca.name (fromJson $managed).configMap) }}
  # The chart-managed RDS CA: rds-ca itself is created after this pre-install
  # hook, so the hook carries the same bundle in its own ConfigMap.
  configMap:
    name: {{ $.configMap }}
    items: [{ key: rds-ca.crt, path: ca.crt }]
  {{- else if eq $ca.kind "configMap" }}
  configMap:
    name: {{ $ca.name | quote }}
    optional: true
    items: [{ key: {{ $ca.key | quote }}, path: ca.crt }]
  {{- else }}
  secret:
    secretName: {{ $ca.name | quote }}
    optional: true
    defaultMode: 0444
    items: [{ key: {{ $ca.key | quote }}, path: ca.crt }]
  {{- end }}
{{- end }}
{{- range $i, $s := keys $secrets | sortAlpha }}
- name: {{ printf "secret-%d" $i }}
  secret:
    secretName: {{ $s | quote }}
    # A missing Secret or key is reported by the check, not left Pending.
    optional: true
    defaultMode: 0440
    # Only the database URLs: the pod never sees the other keys.
    items:
      {{- range $k := get $secrets $s }}
      - { key: {{ $k | quote }}, path: {{ $k | quote }} }
      {{- end }}
{{- end }}
{{- end }}

{{- /* The guard's scripts and target list (no CA): what `helm test` needs;
by then the chart-managed rds-ca exists, so the status Pod mounts it. */ -}}
{{- define "agent-relay.dbGuard.scripts" -}}
{{- range $path, $_ := .Files.Glob "files/db-guard/*.mjs" }}
{{ base $path }}: |
  {{- $.Files.Get $path | nindent 2 }}
{{- end }}
targets.json: {{ include "agent-relay.dbGuard.targets" . | quote }}
{{- end }}

{{- /* The pre-install hook's ConfigMap: the scripts plus its own copy of the
chart-managed RDS CA (rds-ca does not exist yet before a first install). */ -}}
{{- define "agent-relay.dbGuard.scriptData" -}}
{{- include "agent-relay.dbGuard.scripts" . }}
{{- with include "agent-relay.rdsCa" . }}
rds-ca.crt: {{ $.Files.Get (printf "files/rds-ca/%s-bundle.pem" (fromJson .).bundle) | toJson }}
{{- end }}
{{- end }}

{{- define "agent-relay.dbGuard.podSecurity" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: 1000
  runAsGroup: 1000
  fsGroup: 1000
  seccompProfile: { type: RuntimeDefault }
{{- $rc := index .Values "relaycast" | default dict }}
{{- with $rc.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $rc.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $rc.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{- /* The status test runs in the relaycast image: relaycast on PostgreSQL. */ -}}
{{- define "agent-relay.statusTest.enabled" -}}
{{- $rc := index .Values "relaycast" | default dict -}}
{{- if and (dig "statusTest" "enabled" true (.Values.databaseGuard | default dict)) (dig "relaycast" true (.Values.components | default dict)) (eq (dig "runtime" "backend" "" $rc | toString) "postgres") }}true{{ end -}}
{{- end }}
