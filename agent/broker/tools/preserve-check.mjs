// Node 22.13+. Offline review only. See preserve-check.md for input provenance.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { stripTypeScriptTypes } from 'node:module';

const hash = bytes => createHash('sha256').update(bytes).digest('hex');
function checked(path, expected) {
  const bytes = readFileSync(path);
  assert.equal(hash(bytes), expected);
  return bytes.toString('utf8');
}
const moduleUrl = source => 'data:text/javascript;base64,' +
  Buffer.from(stripTypeScriptTypes(source)).toString('base64');

try {
  const [sourceDir, baselinePath, baselineDigest, latestPath, oldPath, newPath, reviewedDigest] =
    process.argv.slice(2);
  const baseline = JSON.parse(checked(baselinePath, baselineDigest));
  const latest = JSON.parse(readFileSync(latestPath));
  for (const key of ['policy_sha256','claims_sha256','pending_sha256','audit_sha256','replay_sha256']) {
    assert.match(baseline[key], /^[0-9a-f]{64}$/);
    assert.equal(latest[key], baseline[key]);
  }
  assert.match(baseline.lock_identity, /^\d+:\d+$/);
  assert.equal(latest.lock_identity, baseline.lock_identity);
  assert.ok(Date.parse(latest.cutoff) > Date.parse(baseline.cutoff));
  for (const snap of [baseline, latest]) {
    assert.equal(snap.within_window, 0);
    assert.equal(snap.expired_pending, snap.pending);
    assert.equal(snap.claims_with_id, 0);
    assert.equal(snap.delivered_flags.true, snap.claims_without_id);
    assert.equal(snap.delivered_flags.false, 0);
    assert.equal(snap.delivered_flags.absent, 0);
  }
  const old = JSON.parse(checked(oldPath, baseline.policy_sha256));
  const proposed = JSON.parse(checked(newPath, reviewedDigest));
  // Read and hash the exact two reviewed modules before evaluating their bytes.
  const envelope = checked(join(sourceDir,'envelope.ts'),'5464ef5920743b3c02b31152cbe7ed44e2f3963d9c3758f7db603fe0f1367d6f');
  const source = checked(join(sourceDir,'policy.ts'),'2c02230b1573fd8cc8b953d48a37ed6012d025a4ddb016d1ea82e5e365509f48');
  const engine = await import(moduleUrl(source.replace('"./envelope.ts"', JSON.stringify(moduleUrl(envelope)))));
  assert.ok(engine.identityBindingsValid(proposed.humanApprovers));
  for (const validate of [engine.delegationConfigProblems, engine.workspaceAutoProblems, engine.ownerDelegatesProblems])
    assert.equal(validate(proposed).length, 0);
  assert.equal(old.approvalWindowMinutes, latest.approval_window_minutes);
  // Permit only replacement of existing name lists with reviewed name/ID pairs.
  // Additional provider policies or changes to capabilities need a separate review.
  const projected = structuredClone(proposed);
  function names(bindings) {
    assert.ok(engine.identityBindingsValid(bindings));
    return bindings.map(binding => binding.name);
  }
  projected.humanApprovers = names(projected.humanApprovers);
  for (const delegate of projected.delegatedApprovers ?? []) delegate.requesters = names(delegate.requesters);
  for (const cap of projected.workspaceAuto?.capabilities ?? []) {
    if ('requesters' in cap) cap.requesters = names(cap.requesters);
  }
  assert.deepEqual(projected, old);
  console.log(JSON.stringify({inventoryComparison:'matched', awsPolicyProjection:'matched',
    activation:'blocked', pendingRefusalCanMoveRecord:true, relayOnlyEnforcementRequiresSeparateProof:true}));
  process.exitCode = 2;
} catch {
  console.error('Incomplete: snapshot, policy or source validation failed.');
  process.exitCode = 1;
}
