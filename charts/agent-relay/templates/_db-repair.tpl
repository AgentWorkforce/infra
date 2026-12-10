{{- /*
Database login repair (databaseGuard.repair in values.yaml,
docs/self-hosted-rds-manual-setup.md "Credential guard"). Opt-in; off renders
nothing and changes nothing.

On: one helm upgrade heals an install whose Secrets log in as the RDS master
(a hand-built install). In-cluster, it does what scripts/selfhost/rds-setup.sh
pre and post do, with the dedicated hoopdb_owner layout (#485) only:

  db-repair (pre-install/pre-upgrade hook, before the db-guard check)
    reads the master login from databaseGuard.repair.masterSecret, else from
    the offending URLs; refuses PostgreSQL older than 16; creates the
    databases and one owner and one runtime login per service with generated
    passwords (a login whose Secret already holds a working password keeps
    it); merge-patches only the database-URL keys of the existing Secrets, in
    the shape each service reads; restarts the release's Deployments that read
    a changed Secret.
  db-activate (post-install/post-upgrade hook)
    waits for the HoopDb migrate Job, then activates the read API, ingest and
    search logins (rds-setup.sh post) and restarts the read API and ingest edge
    if they are not ready.

Both run in the relaycast image (node, pg, relaycast's TLS rules) with the
SQL files of the sessions-pipeline services image. Their RBAC exists only while
the hooks run (deleted when they succeed) and names the exact Secrets.
agent-relay.dbRepair.layout (called from templates/site/.../site.yaml, before
the subcharts render) sets the HoopDb layout values configure-rds.sh would
write, when they are unset.
*/ -}}

{{- define "agent-relay.dbRepair.enabled" -}}
{{- $r := dig "repair" dict (.Values.databaseGuard | default dict) | default dict -}}
{{- if hasKey $r "enabled" -}}
{{- if not (kindIs "bool" $r.enabled) }}{{ fail "databaseGuard.repair.enabled must be true or false" }}{{ end -}}
{{- if and (hasKey $r "reownMasterObjects") (not (kindIs "bool" $r.reownMasterObjects)) }}{{ fail "databaseGuard.repair.reownMasterObjects must be true or false" }}{{ end -}}
{{- if and (hasKey $r "digestNarrativeLogin") (not (kindIs "bool" $r.digestNarrativeLogin)) }}{{ fail "databaseGuard.repair.digestNarrativeLogin must be true or false" }}{{ end -}}
{{- if $r.enabled -}}
{{- if not (include "agent-relay.dbGuard.enabled" .) }}{{ fail "databaseGuard.repair.enabled=true needs databaseGuard.enabled=true: the guard checks every login the repair writes" }}{{ end -}}
true
{{- end -}}
{{- end -}}
{{- end }}

{{- /* The HoopDb layout configure-rds.sh writes into the values file
(rds-setup.sh write_layout_values), filled when unset. Runs from site.yaml,
which Helm renders before every subchart, so the subcharts see the values. */ -}}
{{- define "agent-relay.dbRepair.layout" -}}
{{- if include "agent-relay.dbRepair.enabled" . -}}
{{- $components := .Values.components | default dict -}}
{{- $sp := index .Values "sessions-pipeline" -}}
{{- if and (dig "sessionsPipeline" true $components) (kindIs "map" $sp) (not (dig "hoopdb" "enabled" true $sp)) -}}
{{- if not (kindIs "map" $sp.worker) }}{{ $_ := set $sp "worker" dict }}{{ end -}}
{{- $w := $sp.worker -}}
{{- if not (kindIs "map" $w.migrations) }}{{ $_ := set $w "migrations" dict }}{{ end -}}
{{- $m := $w.migrations -}}
{{- if dig "enabled" true $m -}}
{{- if ne (toString ($m.databaseMode | default "")) "rds" -}}
{{- fail (printf "databaseGuard.repair builds the Amazon RDS HoopDb layout, but sessions-pipeline.worker.migrations.databaseMode is %q: set it to rds (examples/aws/values.yaml), or turn databaseGuard.repair off" (toString ($m.databaseMode | default ""))) -}}
{{- end -}}
{{- $layout := toString ($m.rdsLayout | default "") -}}
{{- if eq $layout "master-owner" -}}
{{- fail "databaseGuard.repair uses the dedicated hoopdb_owner layout only, never the legacy master-owner layout: delete sessions-pipeline.worker.migrations.rdsLayout (the repair sets separate-database), or turn databaseGuard.repair off" -}}
{{- else if not $layout -}}
{{- $_ := set $m "rdsLayout" "separate-database" -}}
{{- end -}}
{{- if not (kindIs "map" $m.hoopdb) }}{{ $_ := set $m "hoopdb" dict }}{{ end -}}
{{- if not $m.hoopdb.existingSecret -}}
{{- $_ := set $m.hoopdb "existingSecret" (dig "hoopdb" "existingSecret" "" $w | default ($w.existingSecret | default "agent-relay-secrets")) -}}
{{- end -}}
{{- if not $m.hoopdb.key }}{{ $_ := set $m.hoopdb "key" "HOOPDB_MIGRATION_URL" }}{{ end -}}
{{- end -}}
{{- $si := $sp.searchIndexer -}}
{{- if and (kindIs "map" $si) $si.enabled (dig "bootstrap" "enabled" false $si) (not (dig "bootstrap" "existingSecret" "" $si)) -}}
{{- $_ := set $si.bootstrap "existingSecret" "search-indexer-owner" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{- /* Everything the repair Jobs need, checked at render time. */ -}}
{{- define "agent-relay.dbRepair.check" -}}
{{- if not (include "agent-relay.dbGuard.hookEnabled" .) -}}
{{- fail "databaseGuard.repair needs the databaseGuard privilege check to run (databaseGuard.privilegeCheck.enabled, relaycast.runtime.backend=postgres with its postgresCa, and at least one operator-supplied database Secret): the repair runs in the same image and the check verifies what it wrote" -}}
{{- end -}}
{{- $seen := dict -}}
{{- range $t := (include "agent-relay.dbGuard.targets" . | fromJsonArray) -}}
{{- $id := printf "%s/%s" $t.secret $t.key -}}
{{- if and (hasKey $seen $id) (ne (get $seen $id) $t.role) -}}
{{- fail (printf "databaseGuard.repair: %s is read as both the %s and the %s, which need different logins; point one of them at another Secret or key" $id (get $seen $id) $t.role) -}}
{{- end -}}
{{- $_ := set $seen $id $t.role -}}
{{- if $t.external -}}
{{- fail (printf "databaseGuard.repair cannot write Secret %s: externalSecrets manages it and would overwrite the change. Fix the URLs in the external store instead, or remove it from externalSecrets.secrets" $t.secret) -}}
{{- end -}}
{{- end -}}
{{- $_ := include "agent-relay.dbRepair.sqlImage" . -}}
{{- end }}

{{- /* SQL files (supabase/bootstrap) from the sessions-pipeline services image:
databaseGuard.repair.sqlImage, else sessions-pipeline.worker.image. */ -}}
{{- define "agent-relay.dbRepair.sqlImage" -}}
{{- $r := dig "repair" dict (.Values.databaseGuard | default dict) | default dict -}}
{{- $image := $r.sqlImage | default dict -}}
{{- $repo := toString ($image.repository | default "") -}}
{{- if and $repo (not $image.digest) }}{{ fail "databaseGuard.repair.sqlImage.repository needs sqlImage.digest (sha256): set both, or neither to use sessions-pipeline.worker.image" }}{{ end -}}
{{- if not $image.digest -}}
{{- /* The worker's image, resolved as the worker resolves it
(sessions-pipeline-worker.imageRef): a relative repository takes
global.imageRegistry. */ -}}
{{- $w := dig "worker" dict (index .Values "sessions-pipeline" | default dict) | default dict -}}
{{- $image = $w.image | default dict -}}
{{- $repo = toString ($image.repository | default "") -}}
{{- $first := first (splitList "/" $repo) -}}
{{- $qualified := and (gt (len (splitList "/" $repo)) 1) (or (contains "." $first) (contains ":" $first) (eq "localhost" $first)) -}}
{{- $registry := dig "global" "imageRegistry" "" $w | default (dig "imageRegistry" "" (.Values.global | default dict)) | toString -}}
{{- if and $repo $registry (not $qualified) }}{{ $repo = printf "%s/%s" (trimSuffix "/" $registry) $repo }}{{ end -}}
{{- end -}}
{{- if not (and $repo (regexMatch "^sha256:[a-f0-9]{64}$" (toString $image.digest))) -}}
{{- fail "databaseGuard.repair.sqlImage (default sessions-pipeline.worker.image) needs a repository and a sha256 digest: the repair reads the HoopDb SQL files from the services image" -}}
{{- end -}}
{{- printf "%s@%s" $repo $image.digest -}}
{{- end }}

{{- /* Pull Secrets for the repair pods: relaycast's (its image runs the
repair), the services image's (sessions-pipeline.worker.imagePullSecrets) and
databaseGuard.repair.imagePullSecrets, without duplicates. */ -}}
{{- define "agent-relay.dbRepair.pullSecrets" -}}
{{- $out := list -}}
{{- $seen := dict -}}
{{- $w := dig "worker" dict (index .Values "sessions-pipeline" | default dict) | default dict -}}
{{- range $s := concat (dig "imagePullSecrets" list (index .Values "relaycast" | default dict) | default list) ($w.imagePullSecrets | default list) (dig "repair" "imagePullSecrets" list (.Values.databaseGuard | default dict) | default list) -}}
{{- $n := "" -}}
{{- if kindIs "map" $s }}{{ $n = toString ($s.name | default "") }}{{ else }}{{ $n = toString $s }}{{ end -}}
{{- if and $n (not (hasKey $seen $n)) }}{{ $_ := set $seen $n true }}{{ $out = append $out (dict "name" $n) }}{{ end -}}
{{- end -}}
{{- toJson $out -}}
{{- end }}

{{- /* Names of this release's live objects of one kind (Helm lookup; empty
under helm template). The repair's Role may patch or delete only these. */ -}}
{{- define "agent-relay.dbRepair.liveNames" -}}
{{- $names := list -}}
{{- $list := lookup .api .kind .root.Release.Namespace "" | default dict -}}
{{- range $o := ($list.items | default list) -}}
{{- if eq (dig "metadata" "labels" "app.kubernetes.io/instance" "" $o) $.root.Release.Name }}{{ $names = append $names $o.metadata.name }}{{ end -}}
{{- end -}}
{{- toJson ($names | uniq | sortAlpha) -}}
{{- end }}

{{- /* root, suffix, max: <release>-<suffix>, or, when that is longer than max,
the release cut short plus a hash of the whole release name, so two long
release names in one namespace never share these objects. */ -}}
{{- define "agent-relay.dbRepair.name" -}}
{{- $full := printf "%s-%s" .root.Release.Name .suffix -}}
{{- if le (len $full) (int .max) -}}
{{- $full -}}
{{- else -}}
{{- printf "%s-%s-%s" (.root.Release.Name | trunc (sub (int .max) (add (len .suffix) 14) | int) | trimSuffix "-") (.root.Release.Name | sha256sum | trunc 12) .suffix -}}
{{- end -}}
{{- end }}

{{- /* The read API and ingest edge Deployments (their charts' names). */ -}}
{{- define "agent-relay.dbRepair.activateDeployments" -}}
{{- $sp := index .Values "sessions-pipeline" | default dict -}}
{{- $out := list -}}
{{- if dig "sessionReadApi" "enabled" false $sp }}{{ $out = append $out (dig "sessionReadApi" "fullnameOverride" "" $sp | default (printf "%s-read-api" .Release.Name)) }}{{ end -}}
{{- if dig "ingestEdge" "enabled" false $sp }}{{ $out = append $out (dig "ingestEdge" "fullnameOverride" "" $sp | default (printf "%s-ingest-edge" .Release.Name)) }}{{ end -}}
{{- toJson $out -}}
{{- end }}

{{- /* Secrets the repair reads and patches, sorted. */ -}}
{{- define "agent-relay.dbRepair.secretNames" -}}
{{- $names := list -}}
{{- range (include "agent-relay.dbGuard.targets" . | fromJsonArray) }}{{ $names = append $names .secret }}{{ end -}}
{{- toJson ($names | uniq | sortAlpha) -}}
{{- end }}

{{- /* root, live: the live Deployment and Job names, looked up once per render
(the same lists go into the Role). */ -}}
{{- define "agent-relay.dbRepair.config" -}}
{{- $live := .live | default dict -}}
{{- with .root -}}
{{- $r := dig "repair" dict (.Values.databaseGuard | default dict) | default dict -}}
{{- $ms := $r.masterSecret | default dict -}}
{{- $sp := index .Values "sessions-pipeline" | default dict -}}
{{- $restart := list -}}
{{- if dig "sessionReadApi" "enabled" false $sp }}{{ $restart = append $restart (dig "sessionReadApi" "config" "existingSecret" "" $sp) }}{{ end -}}
{{- if dig "ingestEdge" "enabled" false $sp }}{{ $restart = append $restart (dig "ingestEdge" "config" "existingSecret" "" $sp) }}{{ end -}}
{{- toJson (dict
  "release" .Release.Name
  "namespace" .Release.Namespace
  "revision" (toString .Release.Revision)
  "masterSecret" (dict "name" (toString ($ms.name | default "")) "usernameKey" (toString ($ms.usernameKey | default "username")) "passwordKey" (toString ($ms.passwordKey | default "password")) "hostKey" (toString ($ms.hostKey | default "host")))
  "host" (toString ($r.host | default ""))
  "reownMasterObjects" (eq (toString (dig "reownMasterObjects" false $r)) "true")
  "digestNarrativeLogin" (or (eq (toString (dig "digestNarrativeLogin" false $r)) "true") (and (dig "sessionReadApi" "enabled" false $sp) (ne (toString (dig "sessionReadApi" "digest" "narrative" "model" "" $sp)) "")))
  "sqlDir" "/sql"
  "repairDeployments" ($live.deployments | default list)
  "repairJobs" ($live.jobs | default list)
  "activateDeployments" (include "agent-relay.dbRepair.activateDeployments" . | fromJsonArray)
  "activateRestartSecrets" (without $restart "")
  "migrateWaitSeconds" (int64 (dig "activate" "migrationWaitSeconds" 1500 $r))) -}}
{{- end -}}
{{- end }}

{{- /* root, hook: only the pre-install hook carries its own copy of the
chart-managed RDS CA (rds-ca does not exist yet when it runs); the activation
Job mounts rds-ca itself, which keeps the release record small. */ -}}
{{- define "agent-relay.dbRepair.scriptData" -}}
{{- $root := .root -}}
{{- range $path, $_ := $root.Files.Glob "files/db-repair/*.mjs" }}
{{ base $path }}: |
  {{- $root.Files.Get $path | nindent 2 }}
{{- end }}
lib.mjs: |
  {{- $root.Files.Get "files/db-guard/lib.mjs" | nindent 2 }}
targets.json: {{ include "agent-relay.dbGuard.targets" $root | quote }}
config.json: {{ include "agent-relay.dbRepair.config" (dict "root" $root "live" .live) | quote }}
{{- if .hook }}
{{- with include "agent-relay.rdsCa" $root }}
rds-ca.crt: {{ $root.Files.Get (printf "files/rds-ca/%s-bundle.pem" (fromJson .).bundle) | toJson }}
{{- end }}
{{- end }}
{{- end }}

{{- /* root, configMap, hook: the script, and each target's CA (as the db-guard hook
mounts them; never the Secrets: the repair reads them through the API). */ -}}
{{- define "agent-relay.dbRepair.volumes" -}}
- name: script
  configMap: { name: {{ .configMap }} }
- name: sql
  emptyDir: {}
{{- $managed := include "agent-relay.rdsCa" .root -}}
{{- range $dir, $ca := include "agent-relay.dbGuard.caSources" .root | fromJson }}
- name: {{ printf "ca-%s" $dir }}
  {{- if and $.hook $managed (eq $ca.kind "configMap") (eq $ca.name (fromJson $managed).configMap) }}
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
{{- end }}

{{- define "agent-relay.dbRepair.volumeMounts" -}}
- { name: script, mountPath: /opt/relaycast/db-repair, readOnly: true }
- { name: sql, mountPath: /sql, readOnly: true }
{{- range $dir := keys (include "agent-relay.dbGuard.caSources" . | fromJson) | sortAlpha }}
- { name: {{ printf "ca-%s" $dir }}, mountPath: {{ printf "/etc/postgres-ca/%s" $dir }}, readOnly: true }
{{- end }}
{{- end }}

{{- /* root, script: the pod of one repair Job. */ -}}
{{- define "agent-relay.dbRepair.pod" -}}
{{- $root := .root -}}
{{- $g := $root.Values.databaseGuard | default dict -}}
{{- $r := $g.repair | default dict -}}
restartPolicy: Never
serviceAccountName: {{ .serviceAccount }}
securityContext:
  runAsNonRoot: true
  runAsUser: 1000
  runAsGroup: 1000
  fsGroup: 1000
  seccompProfile: { type: RuntimeDefault }
{{- with include "agent-relay.dbRepair.pullSecrets" $root | fromJsonArray }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- $rc := index $root.Values "relaycast" | default dict }}
{{- with $rc.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $rc.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
initContainers:
  # The HoopDb SQL files (supabase/bootstrap) from the services image.
  - name: sql-files
    image: {{ include "agent-relay.dbRepair.sqlImage" $root | quote }}
    imagePullPolicy: IfNotPresent
    command: [cp, -R, /app/supabase/bootstrap/., /sql/]
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities: { drop: [ALL] }
    resources: { requests: { cpu: 10m, memory: 32Mi }, limits: { memory: 128Mi } }
    volumeMounts:
      - { name: sql, mountPath: /sql }
containers:
  - name: {{ .container }}
    image: {{ include "agent-relay.dbGuard.image" $root | quote }}
    imagePullPolicy: IfNotPresent
    command: [node, {{ printf "/opt/relaycast/db-repair/%s" .script | quote }}]
    terminationMessagePolicy: FallbackToLogsOnError
    env:
      - { name: DB_GUARD_TARGETS, value: /opt/relaycast/db-repair/targets.json }
      - { name: DB_REPAIR_CONFIG, value: /opt/relaycast/db-repair/config.json }
      - name: DB_GUARD_MASTER_LOGINS
        value: {{ toJson ($g.masterLogins | default list) | quote }}
      {{- with .env }}
      {{- toYaml . | nindent 6 }}
      {{- end }}
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities: { drop: [ALL] }
    resources:
      {{- toYaml ($r.resources | default (dict "requests" (dict "cpu" "50m" "memory" "128Mi") "limits" (dict "memory" "256Mi"))) | nindent 6 }}
    volumeMounts:
      {{- include "agent-relay.dbRepair.volumeMounts" $root | nindent 6 }}
volumes:
  {{- include "agent-relay.dbRepair.volumes" (dict "root" $root "configMap" .configMap "hook" .hook) | nindent 2 }}
{{- end }}
