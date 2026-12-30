import assert from 'node:assert/strict';
import { test } from 'node:test';
import { previewAssets, previewPath } from './dashboard.mjs';

test('only the exact staging site and dashboard asset paths can be substituted', () => {
  const stage = 'https://app.public-staging.agentrelay.com';
  for (const path of ['/', '/?session=a', '/assets/chunk.js']) {
    assert.equal(previewPath(new URL(path, stage)), true);
  }
  for (const path of ['/login', '/login/oidc/callback', '/runtime-config.js', '/cloud/api/auth/session',
    '/cloud/shared/123', '/assets-other/', 'https://agentrelay.com/', stage + '.example.org/',
    stage + ':8443/', stage.replace('https:', 'http:')]) {
    assert.equal(previewPath(new URL(path, stage)), false, path);
  }
});

test('the preview labels the local UI and leaves runtime configuration to staging', () => {
  const assets = previewAssets([
    { fileName: 'index.html', source: Buffer.from('<body></body>') },
    { fileName: 'assets/edit.js', type: 'chunk', code: 'updated' },
    { fileName: 'assets/site.css', type: 'asset', source: 'body{}' },
    { fileName: 'runtime-config.js', source: 'ignored' },
  ]);
  assert.match(assets.get('/').body, /LOCAL UI · LIVE STAGING/);
  assert.equal(assets.get('/assets/edit.js').body.toString(), 'updated');
  assert.equal(assets.get('/assets/site.css').contentType, 'text/css');
  assert.equal(assets.has('/runtime-config.js'), false);
  assert.throws(() => previewAssets([]), /No dashboard HTML/);
  assert.throws(() => previewAssets([{ fileName: 'index.html', source: '' }]), /Cannot label/);
});
