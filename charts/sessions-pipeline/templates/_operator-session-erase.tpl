{{/* Default-off, fail-closed operator session erase composition. */}}
{{- define "sessions-pipeline.operatorSessionErase.ref" -}}
{{- $value := required (printf "%s is required" .name) .value -}}
{{- if or (not (kindIs "string" $value)) (gt (len $value) 253) (not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?)*$" $value)) }}{{ fail (printf "%s must be a Kubernetes Secret name" .name) }}{{ end -}}
{{- $value -}}
{{- end -}}

{{- define "sessions-pipeline.operatorSessionErase.key" -}}
{{- $value := required (printf "%s is required" .name) .value -}}
{{- if or (not (kindIs "string" $value)) (gt (len $value) 253) (not (regexMatch "^[A-Za-z0-9._-]+$" $value)) }}{{ fail (printf "%s must be a Kubernetes Secret data key" .name) }}{{ end -}}
{{- $value -}}
{{- end -}}

{{- /* One image resolver for the erase guard, the same rule as sessions-pipeline-worker.imageRef: a relative
repository gets the registry prefix, a repository whose first segment is a host (has "." or ":", or is localhost)
is used as is, and the reference is <repository>@<digest>. Empty without a digest. Both the worker and the ingest
edge image go through it, so a registry prefix never makes the same image look different. */ -}}
{{- define "sessions-pipeline.operatorSessionErase.imageRef" -}}
{{- $digest := .digest | default "" | toString -}}
{{- if $digest -}}
{{- $repo := .repository | default "" | toString -}}
{{- $first := first (splitList "/" $repo) -}}
{{- $qualified := and (gt (len (splitList "/" $repo)) 1) (or (contains "." $first) (contains ":" $first) (eq "localhost" $first)) -}}
{{- if and .registry (not $qualified) }}{{ $repo = printf "%s/%s" (trimSuffix "/" (toString .registry)) $repo }}{{ end -}}
{{- printf "%s@%s" $repo $digest -}}
{{- end -}}
{{- end -}}

{{- /* The worker image the worker subchart renders, with the worker's effective global.imageRegistry. */ -}}
{{- define "sessions-pipeline.operatorSessionErase.workerImage" -}}
{{- $image := .Values.worker.image | default dict -}}
{{- include "sessions-pipeline.operatorSessionErase.imageRef" (dict "repository" $image.repository "digest" $image.digest "registry" (dig "global" "imageRegistry" (.Values.global.imageRegistry | default "") .Values.worker | default "")) -}}
{{- end -}}

{{- /* The ingest edge (eraser) image, through the same resolver and registry. */ -}}
{{- define "sessions-pipeline.operatorSessionErase.ingestImage" -}}
{{- $image := .Values.ingestEdge.image | default dict -}}
{{- include "sessions-pipeline.operatorSessionErase.imageRef" (dict "repository" $image.repository "digest" $image.digest "registry" (.Values.global.imageRegistry | default "")) -}}
{{- end -}}

{{- /* An active legacy worker alongside the erase. Only bob-costas and referee are fence-aware, and only
when they opted in (eraseFence.enforced: SESSION_ERASE_FENCE_ENFORCED=1 plus the /readyz gate) on the worker image
whose <repository>@sha256:<digest> is qualified in global.operatorSessionErase.fenceCapableWorkerDigests and is the
very image the ingest edge runs, with workerTransition and unverifiedOutcome enabled. Bob Costas
is qualified only extractive (BOB_COSTAS_MODEL unset, empty, off or extractive) on an S3 Locker. Every other legacy
writer stays scaled to zero. */ -}}
{{- define "sessions-pipeline.operatorSessionErase.fencedWorker" -}}
{{- $root := .root -}}
{{- $name := .component -}}
{{- if not (has $name (list "bob-costas" "referee")) }}{{ fail (printf "operator session erase requires every legacy worker Deployment scaled to zero; worker.components.%s is active (only bob-costas and referee can run alongside the erase)" $name) }}{{ end -}}
{{- $enforced := dig "eraseFence" "enforced" false .entry -}}
{{- if not (and (kindIs "bool" $enforced) $enforced) }}{{ fail (printf "operator session erase requires every legacy worker Deployment scaled to zero; worker.components.%s is active without worker.components.%s.eraseFence.enforced=true" $name $name) }}{{ end -}}
{{- $image := include "sessions-pipeline.operatorSessionErase.workerImage" $root -}}
{{- if not $image }}{{ fail (printf "operator session erase with an active worker.components.%s requires worker.image.digest (the image pinned by @sha256:)" $name) }}{{ end -}}
{{- if not (has $image ($root.Values.global.operatorSessionErase.fenceCapableWorkerDigests | default list)) }}{{ fail (printf "operator session erase with an active worker.components.%s requires the rendered worker image %s (repository and digest) in global.operatorSessionErase.fenceCapableWorkerDigests" $name $image) }}{{ end -}}
{{- $ingestImage := include "sessions-pipeline.operatorSessionErase.ingestImage" $root -}}
{{- if ne $image $ingestImage }}{{ fail (printf "operator session erase with an active worker.components.%s requires the ingest edge and every fenced worker to run the same services image: the worker renders %s but ingestEdge.image is %s" $name $image $ingestImage) }}{{ end -}}
{{- if not (dig "workerTransition" "enabled" false $root.Values.global.operatorSessionErase) }}{{ fail (printf "operator session erase with an active worker.components.%s requires global.operatorSessionErase.workerTransition.enabled=true (SESSION_ERASE_WORKER_TRANSITION on the ingest edge)" $name) }}{{ end -}}
{{- if not (dig "unverifiedOutcome" "enabled" false $root.Values.global.operatorSessionErase) }}{{ fail (printf "operator session erase with an active worker.components.%s requires global.operatorSessionErase.unverifiedOutcome.enabled=true" $name) }}{{ end -}}
{{- /* Every admitted fenced worker (bob-costas and referee) runs on the S3 Locker only. */ -}}
{{- $provider := dig "locker" "provider" "s3" $root.Values.worker | default "s3" -}}
{{- if ne (toString $provider) "s3" }}{{ fail (printf "operator session erase with an active worker.components.%s requires worker.locker.provider=s3, not %s" $name $provider) }}{{ end -}}
{{- /* The env lists can change what the admitted Deployment runs: SERVICE and OTEL_SERVICE_NAME would replace or
relabel the service, LOCKER_PROVIDER and PIPELINE_RAW_PROVIDER the storage. Reserve SERVICE and OTEL_SERVICE_NAME,
and admit the two providers only as the literal s3 (never valueFrom). */ -}}
{{- range $env := concat ($root.Values.worker.extraEnv | default list) (.entry.env | default list) -}}
{{- $envName := $env.name | default "" -}}
{{- if has $envName (list "SERVICE" "OTEL_SERVICE_NAME") }}{{ fail (printf "operator session erase with an active worker.components.%s refuses %s in worker.extraEnv and worker.components.%s.env: it would replace the admitted service" $name $envName $name) }}{{ end -}}
{{- if has $envName (list "LOCKER_PROVIDER" "PIPELINE_RAW_PROVIDER") -}}
{{- if or (hasKey $env "valueFrom") (not (kindIs "string" $env.value)) (ne (toString $env.value) "s3") }}{{ fail (printf "operator session erase with an active worker.components.%s requires %s in worker.extraEnv and worker.components.%s.env to be absent or the literal \"s3\" (not valueFrom)" $name $envName $name) }}{{ end -}}
{{- end -}}
{{- if and (eq $name "bob-costas") (eq $envName "BOB_COSTAS_MODEL") -}}
{{- $model := "" -}}
{{- if not (kindIs "invalid" $env.value) }}{{ $model = $env.value | toString | trim | lower }}{{ end -}}
{{- if or (hasKey $env "valueFrom") (not (has $model (list "" "off" "extractive"))) }}{{ fail "operator session erase with an active worker.components.bob-costas requires extractive summaries: BOB_COSTAS_MODEL in worker.extraEnv and worker.components.bob-costas.env must be unset, empty, \"off\" or \"extractive\" (a literal value, not valueFrom)" }}{{ end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- /* Scoped erase stages (operatorSessionErase.stages=scoped, SESSION_ERASE_STAGES) with the S3 erase fence
(ingestEdge.s3EraseFence, INGEST_S3_ERASE_FENCE=on): relayhistory-pipeline docs/operator-session-erase-runtime.md,
"Direct-to-S3 path". The pair is that path's writer-drain protocol: the ingest accept path refuses an erased session
409 before staging it, and the eraser scopes its staged-objects proof to the org-scoped prefixes. Either half alone,
or scoped off the S3 ledger or without the fence, is refused here, as the binary refuses it at startup. The
remaining requirements are checked in validate. Returns "true" for a scoped install, otherwise nothing. */ -}}
{{- define "sessions-pipeline.operatorSessionErase.scoped" -}}
{{- $erase := .Values.operatorSessionErase | default dict -}}
{{- $stages := "global" -}}
{{- if and (kindIs "map" $erase) (hasKey $erase "stages") (not (kindIs "invalid" (get $erase "stages"))) }}{{ $stages = get $erase "stages" }}{{ end -}}
{{- if or (not (kindIs "string" $stages)) (not (has $stages (list "global" "scoped"))) }}{{ fail "operatorSessionErase.stages must be global or scoped" }}{{ end -}}
{{- $c := .Values.ingestEdge -}}
{{- $fence := false -}}
{{- if and (hasKey $c "s3EraseFence") (not (kindIs "invalid" $c.s3EraseFence)) }}{{ $fence = $c.s3EraseFence }}{{ end -}}
{{- if not (kindIs "bool" $fence) }}{{ fail "ingestEdge.s3EraseFence must be a boolean" }}{{ end -}}
{{- $scoped := eq $stages "scoped" -}}
{{- if and $scoped (not $fence) }}{{ fail "operatorSessionErase.stages=scoped requires ingestEdge.s3EraseFence=true (INGEST_S3_ERASE_FENCE=on): without the S3 erase fence the ingest accept path does not refuse an erased session before staging it, so scoped stages have no writer-drain protocol" }}{{ end -}}
{{- if and $fence (not $scoped) }}{{ fail "ingestEdge.s3EraseFence=true requires operatorSessionErase.stages=scoped: this chart enables the S3 erase fence only together with the scoped erase stages of the direct-to-S3 path" }}{{ end -}}
{{- if $scoped -}}
{{- if ne ($c.ledger | default "sql") "s3" }}{{ fail "operatorSessionErase.stages=scoped requires ingestEdge.ledger=s3 (INGEST_LEDGER=s3): the scoped stages and the S3 erase fence exist only on the S3 upload ledger, and the binary refuses them otherwise at startup" }}{{ end -}}
{{- if not (eq .Values.global.operatorSessionErase.fenceEnforced true) }}{{ fail "operatorSessionErase.stages=scoped requires global.operatorSessionErase.fenceEnforced=true (SESSION_ERASE_FENCE_ENFORCED=1)" }}{{ end -}}
{{- print "true" -}}
{{- end -}}
{{- end -}}

{{- define "sessions-pipeline.operatorSessionErase.validate" -}}
{{- include "sessions-pipeline.normalizeOpensearchUrls" . -}}
{{- $global := .Values.global.operatorSessionErase | default dict -}}
{{- if not (kindIs "map" $global) }}{{ fail "global.operatorSessionErase must be an object" }}{{ end -}}
{{- if not (kindIs "bool" $global.fenceEnforced) }}{{ fail "global.operatorSessionErase.fenceEnforced must be a boolean" }}{{ end -}}
{{- /* Optional keys: an omitted (or null) key takes its default; an explicitly supplied value must have the
right type, so false, "" or 0 never pass as an empty list, an empty object or false. */ -}}
{{- $fenceDigests := list -}}
{{- if and (hasKey $global "fenceCapableWorkerDigests") (not (kindIs "invalid" (get $global "fenceCapableWorkerDigests"))) }}{{ $fenceDigests = get $global "fenceCapableWorkerDigests" }}{{ end -}}
{{- if not (kindIs "slice" $fenceDigests) }}{{ fail "global.operatorSessionErase.fenceCapableWorkerDigests must be a list" }}{{ end -}}
{{- range $fenceDigests }}{{ if not (and (kindIs "string" .) (regexMatch "^[a-z0-9]([a-z0-9._:-]*[a-z0-9])?(/[a-z0-9]([a-z0-9._-]*[a-z0-9])?)*@sha256:[0-9a-f]{64}$" .)) }}{{ fail "global.operatorSessionErase.fenceCapableWorkerDigests entries must be <repository>@sha256:<64 lowercase hex>, the full rendered worker image (registry included)" }}{{ end }}{{ end -}}
{{- $unverified := dict -}}
{{- if and (hasKey $global "unverifiedOutcome") (not (kindIs "invalid" (get $global "unverifiedOutcome"))) }}{{ $unverified = get $global "unverifiedOutcome" }}{{ end -}}
{{- if not (kindIs "map" $unverified) }}{{ fail "global.operatorSessionErase.unverifiedOutcome must be an object" }}{{ end -}}
{{- $unverifiedOn := false -}}
{{- if and (hasKey $unverified "enabled") (not (kindIs "invalid" (get $unverified "enabled"))) }}{{ $unverifiedOn = get $unverified "enabled" }}{{ end -}}
{{- if not (kindIs "bool" $unverifiedOn) }}{{ fail "global.operatorSessionErase.unverifiedOutcome.enabled must be a boolean" }}{{ end -}}
{{- $readers := false -}}
{{- if and (hasKey $global "compatibleReceiptReaders") (not (kindIs "invalid" (get $global "compatibleReceiptReaders"))) }}{{ $readers = get $global "compatibleReceiptReaders" }}{{ end -}}
{{- if not (kindIs "bool" $readers) }}{{ fail "global.operatorSessionErase.compatibleReceiptReaders must be a boolean" }}{{ end -}}
{{- if $unverifiedOn -}}
{{- if not $readers }}{{ fail "global.operatorSessionErase.unverifiedOutcome.enabled=true requires global.operatorSessionErase.compatibleReceiptReaders=true: the ingest edge then returns erase receipts in the erased_unverified state, which an older relay-control answers with 502 and an older relay-web rejects. Deploy relay-control and relay-web versions that accept erased_unverified first, then set compatibleReceiptReaders to attest it" }}{{ end -}}
{{- if not $global.fenceEnforced }}{{ fail "global.operatorSessionErase.unverifiedOutcome.enabled=true requires global.operatorSessionErase.fenceEnforced=true (the ingest edge that produces erase receipts renders the erase environment only with the fence)" }}{{ end -}}
{{- end -}}
{{- $transition := dict -}}
{{- if and (hasKey $global "workerTransition") (not (kindIs "invalid" (get $global "workerTransition"))) }}{{ $transition = get $global "workerTransition" }}{{ end -}}
{{- if not (kindIs "map" $transition) }}{{ fail "global.operatorSessionErase.workerTransition must be an object" }}{{ end -}}
{{- $transitionOn := false -}}
{{- if and (hasKey $transition "enabled") (not (kindIs "invalid" (get $transition "enabled"))) }}{{ $transitionOn = get $transition "enabled" }}{{ end -}}
{{- if not (kindIs "bool" $transitionOn) }}{{ fail "global.operatorSessionErase.workerTransition.enabled must be a boolean" }}{{ end -}}
{{- if and $transitionOn (not $global.fenceEnforced) }}{{ fail "global.operatorSessionErase.workerTransition.enabled=true requires global.operatorSessionErase.fenceEnforced=true" }}{{ end -}}
{{- $erase := .Values.operatorSessionErase -}}
{{- if not (kindIs "map" $erase) }}{{ fail "operatorSessionErase must be an object" }}{{ end -}}
{{- if not (kindIs "map" $erase.api) }}{{ fail "operatorSessionErase.api must be an object" }}{{ end -}}
{{- if not (kindIs "map" $erase.bytes) }}{{ fail "operatorSessionErase.bytes must be an object" }}{{ end -}}
{{- $eraseOs := $erase.bytes.opensearch -}}
{{- if not (kindIs "map" $eraseOs) }}{{ fail "operatorSessionErase.bytes.opensearch must be an object" }}{{ end -}}
{{- if and (not (kindIs "invalid" $eraseOs.indexVersion)) (not (has (toString $eraseOs.indexVersion) (list "1" "2"))) }}{{ fail "operatorSessionErase.bytes.opensearch.indexVersion must be 1 or 2" }}{{ end -}}
{{- if and (not (kindIs "invalid" $eraseOs.eraseBothVersions)) (not (kindIs "bool" $eraseOs.eraseBothVersions)) }}{{ fail "operatorSessionErase.bytes.opensearch.eraseBothVersions must be a boolean" }}{{ end -}}
{{- if and (eq $eraseOs.eraseBothVersions true) (eq (toString ($eraseOs.indexVersion | default 1)) "2") }}{{ fail "operatorSessionErase.bytes.opensearch.eraseBothVersions is only for v1" }}{{ end -}}
{{- range $name, $flag := dict "api.enabled" $erase.api.enabled "bytes.enabled" $erase.bytes.enabled -}}
{{- if not (kindIs "bool" $flag) }}{{ fail (printf "operatorSessionErase.%s must be a boolean" $name) }}{{ end -}}
{{- end -}}
{{- $ownerOn := false -}}
{{- if and (hasKey $erase.api "ownerEnabled") (not (kindIs "invalid" $erase.api.ownerEnabled)) }}{{ $ownerOn = $erase.api.ownerEnabled }}{{ end -}}
{{- if not (kindIs "bool" $ownerOn) }}{{ fail "operatorSessionErase.api.ownerEnabled must be a boolean" }}{{ end -}}
{{- if and $ownerOn (not $erase.api.enabled) }}{{ fail "operatorSessionErase.api.ownerEnabled=true requires operatorSessionErase.api.enabled=true" }}{{ end -}}
{{- $selected := or $erase.api.enabled $erase.bytes.enabled -}}
{{- /* The services erase Azure Blob through their own SESSION_ERASE_AZURE_* runtime, which this chart does not wire yet. */ -}}
{{- if and (or $selected $global.fenceEnforced) (eq .Values.ingestEdge.locker.provider "azure") }}{{ fail "ingestEdge.locker.provider=azure does not support the operator session erase in this chart yet" }}{{ end -}}
{{- if and $selected (not $global.fenceEnforced) }}{{ fail "operatorSessionErase API or bytes requires global.operatorSessionErase.fenceEnforced=true" }}{{ end -}}
{{- $scoped := eq (include "sessions-pipeline.operatorSessionErase.scoped" .) "true" -}}
{{- if $scoped -}}
{{- if not $erase.bytes.enabled }}{{ fail "operatorSessionErase.stages=scoped requires operatorSessionErase.bytes.enabled=true (SESSION_ERASE_BYTES_ENABLED=1): scoped stages lift the async and direct-upload refusals only for an install that runs the erase worker" }}{{ end -}}
{{- if not $transitionOn }}{{ fail "operatorSessionErase.stages=scoped requires global.operatorSessionErase.workerTransition.enabled=true (SESSION_ERASE_WORKER_TRANSITION=1): processed staged copies are removed only on a worker-transition install, and a preexisting install refuses the scoped pass (staged_scope_requires_transition)" }}{{ end -}}
{{- if not $unverifiedOn }}{{ fail "operatorSessionErase.stages=scoped requires global.operatorSessionErase.unverifiedOutcome.enabled=true: a scoped pass completes erased_unverified, and a worker-transition install refuses erase admission without it" }}{{ end -}}
{{- end -}}

{{- if $global.fenceEnforced -}}
{{- if not .Values.ingestEdge.enabled }}{{ fail "global.operatorSessionErase.fenceEnforced=true requires ingestEdge.enabled=true" }}{{ end -}}
{{- /* Scoped stages with the S3 erase fence are the writer-drain protocol for async admission and direct upload. */ -}}
{{- if and (ne .Values.ingestEdge.admission.mode "sync") (not $scoped) }}{{ fail "operator session erase requires ingestEdge.admission.mode=sync; async and drain have no writer-drain protocol (unless operatorSessionErase.stages=scoped with ingestEdge.s3EraseFence=true)" }}{{ end -}}
{{- if and (ne .Values.ingestEdge.uploadDirect.mode "off") (not $scoped) }}{{ fail "operator session erase requires ingestEdge.uploadDirect.mode=off (HISTORY_UPLOAD_DIRECT must remain off unless operatorSessionErase.stages=scoped with ingestEdge.s3EraseFence=true)" }}{{ end -}}
{{- if not .Values.sessionReadApi.enabled }}{{ fail "operator session erase requires sessionReadApi.enabled=true so every read replica enforces the permanent fence" }}{{ end -}}
{{- if .Values.sessionReadApi.search.clickhouse.enabled }}{{ fail "operator session erase requires sessionReadApi.search.clickhouse.enabled=false; the eraser supports only PostgreSQL or OpenSearch projections" }}{{ end -}}
{{- if and .Values.alleyoop.deployment.enabled (gt (int .Values.alleyoop.ingest.replicas) 0) }}{{ fail "operator session erase requires every legacy ingest Deployment scaled to zero; only the fenced ingestEdge may write canonical storage" }}{{ end -}}
{{- range $component, $entry := .Values.worker.components -}}
{{- if and $entry.enabled (gt (int $entry.replicas) 0) -}}
{{- include "sessions-pipeline.operatorSessionErase.fencedWorker" (dict "root" $ "component" $component "entry" $entry) -}}
{{- end -}}
{{- end -}}
{{- if dig "sessionAnalysis" "enabled" false .Values.worker }}{{ fail "operator session erase requires worker.sessionAnalysis.enabled=false; session-analysis writes create-only results to canonical storage and has no writer-drain or erase obligation yet" }}{{ end -}}
{{- $native := .Values.nativeConsumer.enabled -}}
{{- $indexer := or .Values.searchIndexer.enabled .Values.searchIndexer.v2.enabled -}}
{{- if eq $native $indexer }}{{ fail "operator session erase requires exactly one enabled consumer: nativeConsumer or searchIndexer" }}{{ end -}}
{{- if and $native .Values.nativeConsumer.bootstrap.enabled (eq .Values.nativeConsumer.bootstrap.phase "prepare") }}{{ fail "operator session erase requires the nativeConsumer runtime Deployment; bootstrap.phase=prepare renders only the owner Job" }}{{ end -}}

{{- $consumer := ternary .Values.nativeConsumer .Values.searchIndexer $native -}}
{{- $backend := ternary "postgres" .Values.searchIndexer.search.backend $native -}}
{{- if and (ne $backend "opensearch") (or (not (kindIs "invalid" $eraseOs.indexVersion)) (not (kindIs "invalid" $eraseOs.eraseBothVersions))) }}{{ fail "operatorSessionErase.bytes.opensearch v2 values require backend=opensearch" }}{{ end -}}
{{- $v2Active := or .Values.searchIndexer.v2.enabled (and .Values.searchIndexer.enabled (eq (toString (.Values.searchIndexer.search.opensearch.indexVersion | default 1)) "2")) (eq (toString (.Values.sessionReadApi.search.opensearch.indexVersion | default 1)) "2") -}}
{{- $eraserCoversV2 := or (eq (toString ($eraseOs.indexVersion | default 1)) "2") (eq $eraseOs.eraseBothVersions true) -}}
{{- if and $erase.bytes.enabled (eq $backend "opensearch") $v2Active (not $eraserCoversV2) }}{{ fail "operatorSessionErase.bytes.opensearch must select v2 or eraseBothVersions=true while a v2 writer or reader is active" }}{{ end -}}
{{- $backendId := ternary .Values.nativeConsumer.backendId .Values.searchIndexer.search.backendId $native -}}
{{- $completeSince := ternary .Values.nativeConsumer.completeSince .Values.searchIndexer.completeSince $native -}}
{{- $keyRoot := ternary .Values.nativeConsumer.keyPrefix .Values.searchIndexer.keyPrefix $native -}}
{{- $consumerProvider := ternary "s3" .Values.searchIndexer.locker.provider $native -}}
{{- if ne .Values.sessionReadApi.search.backend $backend }}{{ fail "operator session erase requires the read API and active consumer to use the same search backend" }}{{ end -}}
{{- if ne .Values.sessionReadApi.search.backendId $backendId }}{{ fail "operator session erase requires the read API and active consumer to use the same search backendId" }}{{ end -}}
{{- if ne .Values.sessionReadApi.completeSince $completeSince }}{{ fail "operator session erase requires the read API and active consumer to use the same completeSince" }}{{ end -}}
{{- if ne .Values.ingestEdge.keyRoot $keyRoot }}{{ fail "operator session erase requires the ingest and active consumer key roots to match" }}{{ end -}}
{{- if ne .Values.ingestEdge.locker.provider $consumerProvider }}{{ fail "operator session erase requires the ingest and active consumer Locker providers to match" }}{{ end -}}
{{- if or (ne .Values.ingestEdge.locker.bucket $consumer.locker.bucket) (ne .Values.ingestEdge.locker.endpoint $consumer.locker.endpoint) (ne .Values.ingestEdge.locker.region $consumer.locker.region) }}{{ fail "operator session erase requires the ingest and active consumer Locker bucket/endpoint/region to match" }}{{ end -}}
{{- if eq $backend "opensearch" -}}
{{- if or (ne .Values.sessionReadApi.search.opensearch.url .Values.searchIndexer.search.opensearch.url) (ne .Values.sessionReadApi.search.opensearch.region .Values.searchIndexer.search.opensearch.region) (ne .Values.sessionReadApi.search.opensearch.indexPrefix .Values.searchIndexer.search.opensearch.indexPrefix) }}{{ fail "operator session erase requires the read API and searchIndexer OpenSearch target to match" }}{{ end -}}
{{- end -}}

{{- $reader := dict -}}
{{- range $entry := .Values.sessionReadApi.extraEnv }}{{ $_ := set $reader $entry.name $entry }}{{ end -}}
{{- range $name, $value := dict "LOCKER_BUCKET" .Values.ingestEdge.locker.bucket "LOCKER_REGION" .Values.ingestEdge.locker.region "PIPELINE_KEY_PREFIX" .Values.ingestEdge.keyRoot "PIPELINE_ORG_FROM_PREFIX" "true" -}}
{{- $entry := index $reader $name | default dict -}}
{{- if or (not (hasKey $entry "value")) (not (kindIs "string" $entry.value)) (ne $entry.value $value) }}{{ fail (printf "operator session erase requires literal sessionReadApi.extraEnv %s matching ingestEdge" $name) }}{{ end -}}
{{- end -}}
{{- $providerEntry := index $reader "LOCKER_PROVIDER" | default dict -}}
{{- $readerProvider := "s3" -}}
{{- if $providerEntry -}}
{{- if or (not (hasKey $providerEntry "value")) (not (kindIs "string" $providerEntry.value)) }}{{ fail "operator session erase requires literal sessionReadApi.extraEnv LOCKER_PROVIDER when set" }}{{ end -}}
{{- $readerProvider = $providerEntry.value -}}
{{- end -}}
{{- if ne $readerProvider .Values.ingestEdge.locker.provider }}{{ fail "operator session erase requires the ingest, consumer and read API Locker providers to match" }}{{ end -}}
{{- $endpointEntry := index $reader "LOCKER_ENDPOINT" | default dict -}}
{{- if .Values.ingestEdge.locker.endpoint -}}
{{- if or (not (hasKey $endpointEntry "value")) (not (kindIs "string" $endpointEntry.value)) (ne $endpointEntry.value .Values.ingestEdge.locker.endpoint) }}{{ fail "operator session erase requires literal sessionReadApi.extraEnv LOCKER_ENDPOINT matching ingestEdge" }}{{ end -}}
{{- else if and $endpointEntry (or (not (hasKey $endpointEntry "value")) (not (kindIs "string" $endpointEntry.value)) (ne $endpointEntry.value "")) -}}
{{- fail "operator session erase requires sessionReadApi.extraEnv LOCKER_ENDPOINT empty or absent when ingestEdge uses the provider default" -}}
{{- end -}}
{{- end -}}

{{- if $erase.api.enabled -}}
{{- $apiSecret := include "sessions-pipeline.operatorSessionErase.ref" (dict "name" "operatorSessionErase.api.existingSecret" "value" $erase.api.existingSecret) -}}
{{- $apiKey := include "sessions-pipeline.operatorSessionErase.key" (dict "name" "operatorSessionErase.api.secretKey" "value" $erase.api.secretKey) -}}
{{- if or (eq $apiSecret .Values.ingestEdge.config.existingSecret) (eq $apiSecret .Values.ingestEdge.locker.existingSecret) }}{{ fail "operatorSessionErase.api requires a dedicated Secret, separate from ingest runtime and Locker credentials" }}{{ end -}}
{{- if $erase.api.previousSecretKey -}}
{{- $previous := include "sessions-pipeline.operatorSessionErase.key" (dict "name" "operatorSessionErase.api.previousSecretKey" "value" $erase.api.previousSecretKey) -}}
{{- if eq $previous $apiKey }}{{ fail "operatorSessionErase.api.previousSecretKey must differ from secretKey" }}{{ end -}}
{{- end -}}
{{- end -}}

{{- if $erase.bytes.enabled -}}
{{- if ne .Values.ingestEdge.locker.provider "s3" }}{{ fail "operatorSessionErase.bytes requires ingestEdge.locker.provider=s3" }}{{ end -}}
{{- if lt (int .Values.ingestEdge.postgres.poolMax) 2 }}{{ fail "operatorSessionErase.bytes requires ingestEdge.postgres.poolMax at least 2" }}{{ end -}}
{{- $s3 := $erase.bytes.s3Credentials -}}
{{- if not (kindIs "map" $s3) }}{{ fail "operatorSessionErase.bytes.s3Credentials must be an object" }}{{ end -}}
{{- $backend := ternary "postgres" .Values.searchIndexer.search.backend .Values.nativeConsumer.enabled -}}
{{- /* Eraser role auth (EKS Pod Identity): the ingest pod's own role only calls STS and assumes aws.roleArn, whose
session signs the eraser's S3 (s3Credentials.mode=role) and/or OpenSearch (opensearch.auth=sigv4) requests. */ -}}
{{- $s3Mode := $s3.mode | default "secret" -}}
{{- if not (has $s3Mode (list "secret" "role")) }}{{ fail "operatorSessionErase.bytes.s3Credentials.mode must be secret or role" }}{{ end -}}
{{- $osErase := $erase.bytes.opensearch | default dict -}}
{{- if not (kindIs "map" $osErase) }}{{ fail "operatorSessionErase.bytes.opensearch must be an object" }}{{ end -}}
{{- $osAuth := $osErase.auth | default "basic" -}}
{{- if not (has $osAuth (list "basic" "sigv4")) }}{{ fail "operatorSessionErase.bytes.opensearch.auth must be basic or sigv4" }}{{ end -}}
{{- if and (eq $osAuth "sigv4") (ne $backend "opensearch") }}{{ fail "operatorSessionErase.bytes.opensearch.auth=sigv4 requires the opensearch search backend" }}{{ end -}}
{{- $aws := $erase.bytes.aws | default dict -}}
{{- if not (kindIs "map" $aws) }}{{ fail "operatorSessionErase.bytes.aws must be an object" }}{{ end -}}
{{- $roleArn := $aws.roleArn | default "" -}}
{{- $usesRole := or (eq $s3Mode "role") (eq $osAuth "sigv4") -}}
{{- if $usesRole -}}
{{- if or (not (kindIs "string" $roleArn)) (not (regexMatch "^arn:(aws|aws-us-gov|aws-cn):iam::[0-9]{12}:role/([!-~]{1,510}/)?[A-Za-z0-9_+=,.@-]{1,64}$" $roleArn)) }}{{ fail "operatorSessionErase.bytes.aws.roleArn must be the dedicated eraser IAM role ARN (s3Credentials.mode=role or opensearch.auth=sigv4)" }}{{ end -}}
{{- if ne (dig "credentials" "mode" "secret" .Values.ingestEdge.locker) "podIdentity" }}{{ fail "operatorSessionErase.bytes.aws.roleArn is assumed from the ingest pod's EKS Pod Identity: it requires ingestEdge.locker.credentials.mode=podIdentity" }}{{ end -}}
{{- else if $roleArn -}}
{{- fail "operatorSessionErase.bytes.aws.roleArn is set but neither s3Credentials.mode=role nor opensearch.auth=sigv4 uses it" -}}
{{- end -}}
{{- $s3Secret := "" -}}
{{- if eq $s3Mode "role" -}}
{{- if $s3.existingSecret }}{{ fail "operatorSessionErase.bytes.s3Credentials.mode=role uses no static key: existingSecret must stay empty" }}{{ end -}}
{{- if .Values.ingestEdge.locker.endpoint }}{{ fail "operatorSessionErase.bytes.s3Credentials.mode=role requires AWS S3 (ingestEdge.locker.endpoint empty)" }}{{ end -}}
{{- else -}}
{{- $s3Secret = include "sessions-pipeline.operatorSessionErase.ref" (dict "name" "operatorSessionErase.bytes.s3Credentials.existingSecret" "value" $s3.existingSecret) -}}
{{- $s3Access := include "sessions-pipeline.operatorSessionErase.key" (dict "name" "operatorSessionErase.bytes.s3Credentials.accessKeyIdKey" "value" $s3.accessKeyIdKey) -}}
{{- $s3Key := include "sessions-pipeline.operatorSessionErase.key" (dict "name" "operatorSessionErase.bytes.s3Credentials.secretAccessKeyKey" "value" $s3.secretAccessKeyKey) -}}
{{- if eq $s3Access $s3Key }}{{ fail "operatorSessionErase.bytes.s3Credentials requires distinct access and secret keys" }}{{ end -}}
{{- if or (eq $s3Secret .Values.ingestEdge.config.existingSecret) (eq $s3Secret .Values.ingestEdge.locker.existingSecret) (and .Values.nativeConsumer.enabled (eq $s3Secret .Values.nativeConsumer.locker.existingSecret)) }}{{ fail "operatorSessionErase.bytes.s3Credentials requires a dedicated eraser Secret, never ingest or consumer writer credentials" }}{{ end -}}
{{- if and $erase.api.enabled (eq $s3Secret $erase.api.existingSecret) }}{{ fail "operatorSessionErase API and S3 eraser credentials require separate Secrets" }}{{ end -}}
{{- end -}}
{{- if eq $backend "postgres" -}}
{{- $search := $erase.bytes.postgresSearch -}}
{{- if not (kindIs "map" $search) }}{{ fail "operatorSessionErase.bytes.postgresSearch must be an object" }}{{ end -}}
{{- $searchSecret := include "sessions-pipeline.operatorSessionErase.ref" (dict "name" "operatorSessionErase.bytes.postgresSearch.existingSecret" "value" $search.existingSecret) -}}
{{- $_ := include "sessions-pipeline.operatorSessionErase.key" (dict "name" "operatorSessionErase.bytes.postgresSearch.urlKey" "value" $search.urlKey) -}}
{{- if eq $searchSecret $s3Secret }}{{ fail "operatorSessionErase Postgres search and S3 eraser credentials require separate Secrets" }}{{ end -}}
{{- if $erase.bytes.opensearch.existingSecret }}{{ fail "operatorSessionErase.bytes.opensearch must stay empty with the postgres search backend" }}{{ end -}}
{{- else if and (eq $backend "opensearch") (eq $osAuth "sigv4") -}}
{{- if $osErase.existingSecret }}{{ fail "operatorSessionErase.bytes.opensearch.auth=sigv4 uses no basic-auth user: existingSecret must stay empty" }}{{ end -}}
{{- if not .Values.searchIndexer.search.opensearch.region }}{{ fail "operatorSessionErase.bytes.opensearch.auth=sigv4 requires searchIndexer.search.opensearch.region (the signing region)" }}{{ end -}}
{{- if $erase.bytes.postgresSearch.existingSecret }}{{ fail "operatorSessionErase.bytes.postgresSearch must stay empty with the opensearch backend" }}{{ end -}}
{{- else if eq $backend "opensearch" -}}
{{- $search := $erase.bytes.opensearch -}}
{{- $searchSecret := include "sessions-pipeline.operatorSessionErase.ref" (dict "name" "operatorSessionErase.bytes.opensearch.existingSecret" "value" $search.existingSecret) -}}
{{- $username := include "sessions-pipeline.operatorSessionErase.key" (dict "name" "operatorSessionErase.bytes.opensearch.usernameKey" "value" $search.usernameKey) -}}
{{- $password := include "sessions-pipeline.operatorSessionErase.key" (dict "name" "operatorSessionErase.bytes.opensearch.passwordKey" "value" $search.passwordKey) -}}
{{- if eq $username $password }}{{ fail "operatorSessionErase.bytes.opensearch requires distinct username and password keys" }}{{ end -}}
{{- if eq $searchSecret $s3Secret }}{{ fail "operatorSessionErase OpenSearch and S3 eraser credentials require separate Secrets" }}{{ end -}}
{{- if $erase.bytes.postgresSearch.existingSecret }}{{ fail "operatorSessionErase.bytes.postgresSearch must stay empty with the opensearch backend" }}{{ end -}}
{{- else -}}
{{- fail "operatorSessionErase.bytes requires postgres or opensearch search" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "sessions-pipeline.operatorSessionErase.fenceEnv" -}}
{{- if .Values.global.operatorSessionErase.fenceEnforced }}
- { name: SESSION_ERASE_FENCE_ENFORCED, value: "1" }
{{- end }}
{{- end -}}

{{- define "sessions-pipeline.operatorSessionErase.ingestEnv" -}}
{{- include "sessions-pipeline.operatorSessionErase.fenceEnv" . }}
{{- if dig "unverifiedOutcome" "enabled" false .Values.global.operatorSessionErase }}
- { name: SESSION_ERASE_UNVERIFIED_OUTCOME, value: "1" }
{{- end }}
{{- if dig "workerTransition" "enabled" false .Values.global.operatorSessionErase }}
- { name: SESSION_ERASE_WORKER_TRANSITION, value: "1" }
{{- end }}
{{- $erase := .Values.operatorSessionErase -}}
{{- if eq (include "sessions-pipeline.operatorSessionErase.scoped" .) "true" }}
- { name: SESSION_ERASE_STAGES, value: scoped }
{{- end }}
{{- if $erase.api.enabled }}
- { name: SESSION_ERASE_API_ENABLED, value: "1" }
{{- if eq (dig "ownerEnabled" false $erase.api) true }}
- { name: SESSION_ERASE_OWNER_API_ENABLED, value: "1" }
{{- end }}
- name: SESSION_ERASE_API_SECRET
  valueFrom:
    secretKeyRef: { name: {{ $erase.api.existingSecret | quote }}, key: {{ $erase.api.secretKey | quote }} }
{{- with $erase.api.previousSecretKey }}
- name: SESSION_ERASE_API_SECRET_PREVIOUS
  valueFrom:
    secretKeyRef: { name: {{ $erase.api.existingSecret | quote }}, key: {{ . | quote }} }
{{- end }}
{{- end }}
{{- if $erase.bytes.enabled }}
- { name: SESSION_ERASE_BYTES_ENABLED, value: "1" }
- { name: SESSION_ERASE_S3_BUCKET, value: {{ .Values.ingestEdge.locker.bucket | quote }} }
- { name: SESSION_ERASE_S3_REGION, value: {{ .Values.ingestEdge.locker.region | quote }} }
{{- with .Values.ingestEdge.locker.endpoint }}
- { name: SESSION_ERASE_S3_ENDPOINT, value: {{ . | quote }} }
{{- end }}
- { name: SESSION_ERASE_KEY_ROOT, value: {{ .Values.ingestEdge.keyRoot | quote }} }
{{- with (dig "aws" "roleArn" "" $erase.bytes) }}
- { name: SESSION_ERASE_AWS_ROLE_ARN, value: {{ . | quote }} }
{{- end }}
{{- if eq ($erase.bytes.s3Credentials.mode | default "secret") "role" }}
- { name: SESSION_ERASE_S3_AUTH, value: role }
{{- else }}
- name: SESSION_ERASE_S3_ACCESS_KEY_ID
  valueFrom:
    secretKeyRef: { name: {{ $erase.bytes.s3Credentials.existingSecret | quote }}, key: {{ $erase.bytes.s3Credentials.accessKeyIdKey | quote }} }
- name: SESSION_ERASE_S3_SECRET_ACCESS_KEY
  valueFrom:
    secretKeyRef: { name: {{ $erase.bytes.s3Credentials.existingSecret | quote }}, key: {{ $erase.bytes.s3Credentials.secretAccessKeyKey | quote }} }
{{- end }}
{{- $backend := ternary "postgres" .Values.searchIndexer.search.backend .Values.nativeConsumer.enabled }}
- { name: SEARCH_INDEX_BACKEND, value: {{ $backend | quote }} }
{{- if eq $backend "postgres" }}
- name: SESSION_ERASE_SEARCH_POSTGRES_URL
  valueFrom:
    secretKeyRef: { name: {{ $erase.bytes.postgresSearch.existingSecret | quote }}, key: {{ $erase.bytes.postgresSearch.urlKey | quote }} }
{{- else }}
- { name: SEARCH_INDEX_OPENSEARCH_URL, value: {{ .Values.searchIndexer.search.opensearch.url | quote }} }
{{- with .Values.operatorSessionErase.bytes.opensearch.indexVersion }}
- { name: SEARCH_INDEX_OPENSEARCH_INDEX_VERSION, value: {{ . | toString | quote }} }
{{- end }}
{{- if eq .Values.operatorSessionErase.bytes.opensearch.eraseBothVersions true }}
- { name: SEARCH_INDEX_OPENSEARCH_ERASE_BOTH_VERSIONS, value: "true" }
{{- end }}
{{- with .Values.searchIndexer.search.opensearch.indexPrefix }}
- { name: SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX, value: {{ . | quote }} }
{{- end }}
{{- if eq ($erase.bytes.opensearch.auth | default "basic") "sigv4" }}
- { name: SESSION_ERASE_OPENSEARCH_AUTH, value: sigv4 }
- { name: SEARCH_INDEX_OPENSEARCH_AWS_REGION, value: {{ .Values.searchIndexer.search.opensearch.region | quote }} }
{{- else }}
- name: SESSION_ERASE_OPENSEARCH_USERNAME
  valueFrom:
    secretKeyRef: { name: {{ $erase.bytes.opensearch.existingSecret | quote }}, key: {{ $erase.bytes.opensearch.usernameKey | quote }} }
- name: SESSION_ERASE_OPENSEARCH_PASSWORD
  valueFrom:
    secretKeyRef: { name: {{ $erase.bytes.opensearch.existingSecret | quote }}, key: {{ $erase.bytes.opensearch.passwordKey | quote }} }
{{- end }}
{{- end }}
{{- end }}
{{- end -}}
