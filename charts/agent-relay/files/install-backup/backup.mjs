import https from 'node:https';
import { readFileSync } from 'node:fs';
import { isDeepStrictEqual } from 'node:util';
import { pathToFileURL } from 'node:url';

class BackupError extends Error {}

const state = 'agentworkforce.dev/backup-state';

export async function backup({ namespace, sources, destination }, request) {
  async function get(name) {
    const s = await request('GET', name);
    if (s?.apiVersion !== 'v1' || s.kind !== 'Secret' || s.metadata?.name !== name ||
        s.metadata.namespace !== namespace || !s.metadata.resourceVersion) {
      throw new BackupError('invalid Secret response for ' + name);
    }
    return s;
  }
  async function snapshot() {
    const items = [];
    for (const name of sources) {
      const { type, data } = await get(name);
      if (!type || !data || typeof data !== 'object' || Array.isArray(data) ||
          !Object.keys(data).length || Object.values(data).some(v => typeof v !== 'string' ||
            Buffer.from(v, 'base64').toString('base64') !== v)) {
        throw new BackupError('incomplete Secret data for ' + name);
      }
      items.push({ apiVersion: 'v1', kind: 'Secret', metadata: { name, namespace }, type, data });
    }
    return { apiVersion: 'v1', kind: 'List', items };
  }
  const expected = await snapshot();
  let dest = await get(destination);
  const status = s => s.metadata.annotations?.[state];
  if (status(dest) === 'pending' && !dest.immutable && !Object.keys(dest.data ?? {}).length) {
    await request('PATCH', destination, {
      metadata: { resourceVersion: dest.metadata.resourceVersion },
      immutable: true,
      data: { 'secrets.json': Buffer.from(JSON.stringify(expected)).toString('base64') },
    });
    dest = await get(destination);
  }
  function matches(s) {
    return s.immutable === true && Object.keys(s.data ?? {}).length === 1 &&
      isDeepStrictEqual(JSON.parse(Buffer.from(s.data['secrets.json'], 'base64')), expected);
  }
  if (!['pending', 'verified'].includes(status(dest)) || !matches(dest) ||
      !isDeepStrictEqual(await snapshot(), expected)) throw new BackupError('source or backup readback mismatch');
  if (status(dest) === 'pending') {
    await request('PATCH', destination, { metadata: { resourceVersion: dest.metadata.resourceVersion,
      annotations: { [state]: 'verified' } } });
  }
  const final = await get(destination);
  if (status(final) !== 'verified' || !matches(final)) throw new BackupError('verified backup readback failed');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [namespace, destination, ...sources] = process.argv.slice(2);
  const sa = '/var/run/secrets/kubernetes.io/serviceaccount';
  const request = (method, name, body) => new Promise((resolve, reject) => {
    const req = https.request({
      hostname: 'kubernetes.default.svc', port: 443, method,
      path: '/api/v1/namespaces/' + namespace + '/secrets/' + encodeURIComponent(name),
      ca: readFileSync(sa + '/ca.crt'),
      headers: { authorization: 'Bearer ' + readFileSync(sa + '/token', 'utf8').trim(),
        'content-type': 'application/merge-patch+json' },
      timeout: 15000,
    }, res => {
      const chunks = [];
      res.on('error', reject);
      res.on('data', chunk => chunks.push(chunk));
      res.on('end', () => {
        if (res.statusCode !== 200) return reject(new BackupError(method + ' ' + name + ' HTTP ' + res.statusCode));
        try { resolve(JSON.parse(Buffer.concat(chunks))); } catch { reject(Error('invalid API response')); }
      });
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(Error('API timeout')));
    req.end(body && JSON.stringify(body));
  });
  try {
    await backup({ namespace, sources, destination }, request);
    console.log('Verified backup ' + destination);
  } catch (err) {
    // Parser and admission errors can contain Secret data. Only expose diagnostics constructed from names and status.
    const reason = err instanceof BackupError ? err.message : 'unreadable response or API access failure';
    console.error('Install Secret backup ' + destination + ': ' + reason);
    process.exitCode = 1;
  }
}
