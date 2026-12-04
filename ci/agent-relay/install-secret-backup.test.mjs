import test from 'node:test';
import assert from 'node:assert/strict';
import { backup } from '../../charts/agent-relay/files/install-backup/backup.mjs';

const options = { namespace: 'test', sources: ['first', 'second'], destination: 'backup' };
const state = 'agentworkforce.dev/backup-state';
function fixture() {
  const secrets = {};
  for (const name of [...options.sources, options.destination]) {
    secrets[name] = { apiVersion: 'v1', kind: 'Secret', type: 'Opaque',
      metadata: { name, namespace: 'test', resourceVersion: '1', annotations: {} },
      data: { shared: Buffer.from(name).toString('base64'), binary: '/wA=', empty: '' } };
  }
  const dest = secrets.backup;
  dest.data = {};
  dest.metadata.annotations[state] = 'pending';
  const api = async (method, name, patch) => {
    if (method === 'GET') return structuredClone(secrets[name]);
    assert.equal(method, 'PATCH');
    assert.equal(name, options.destination);
    assert.equal(patch.metadata.resourceVersion, dest.metadata.resourceVersion);
    if (patch.data) {
      assert.ok(!dest.immutable);
      Object.assign(dest, { data: patch.data, immutable: patch.immutable });
    }
    Object.assign(dest.metadata.annotations, patch.metadata.annotations);
    dest.metadata.resourceVersion = String(Number(dest.metadata.resourceVersion) + 1);
  };
  return { api, dest, secrets };
}
test('all keys survive, immutable retry verifies without writing again', async () => {
  const { api, dest, secrets } = fixture();
  await backup(options, api);
  assert.equal(dest.metadata.annotations[state], 'verified');
  assert.equal(dest.immutable, true);
  const list = JSON.parse(Buffer.from(dest.data['secrets.json'], 'base64'));
  assert.deepEqual(list.items.map(s => s.data), options.sources.map(n => secrets[n].data));
  const version = dest.metadata.resourceVersion;
  await backup(options, api);
  assert.equal(dest.metadata.resourceVersion, version);
});
for (const failure of ['missing', 'forbidden', 'write denied', 'lost key', 'source changed', 'missing marker']) {
  test('fails closed on ' + failure, async () => {
    const { api, dest } = fixture();
    let reads = 0;
    await assert.rejects(backup(options, async (method, name, patch) => {
      if (name === 'second' && failure === 'missing') return null;
      if (name === 'second' && failure === 'forbidden') throw Error('403');
      if (method === 'PATCH' && failure === 'write denied') throw Error('403');
      const result = await api(method, name, patch);
      if (name === 'first' && ++reads === 2 && failure === 'source changed') delete result.data.binary;
      if (method === 'GET' && result.immutable && failure === 'lost key') {
        const list = JSON.parse(Buffer.from(result.data['secrets.json'], 'base64'));
        delete list.items[1].data.empty;
        result.data['secrets.json'] = Buffer.from(JSON.stringify(list)).toString('base64');
      }
      if (result?.metadata.annotations[state] === 'verified' && failure === 'missing marker') {
        delete result.metadata.annotations[state];
      }
      return result;
    }));
    if (failure !== 'missing marker') assert.equal(dest.metadata.annotations[state], 'pending');
  });
}
test('interrupted write resumes only after readback', async () => {
  const { api, dest } = fixture();
  await assert.rejects(backup(options, async (...args) => {
    const value = await api(...args);
    if (args[2]?.immutable) throw Error('connection lost');
    return value;
  }));
  assert.equal(dest.metadata.annotations[state], 'pending');
  await backup(options, api);
  assert.equal(dest.metadata.annotations[state], 'verified');
});
