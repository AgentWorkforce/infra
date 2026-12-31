// Run from infra with relay-webapp and relay-control beside it.
import { spawn } from 'node:child_process';
import { existsSync, mkdirSync } from 'node:fs';
import { createRequire } from 'node:module';
import { homedir } from 'node:os';
import { resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';

const workspace = resolve(import.meta.dirname, '../../..');
const web = resolve(workspace, 'relay-webapp');
const control = resolve(workspace, 'relay-control');
const ui = 'http://127.0.0.1:5173';
const api = 'http://127.0.0.1:8787';
const staging = 'https://app.public-staging.agentrelay.com';

async function approve(code, ids) {
  // The fixed fixture credential from relay-control/scripts/dev-server.ts.
  // Only send it to the loopback harness. Never follow a redirect.
  const response = await fetch(api + '/api/v1/auth/device/approve', {
    method: 'POST',
    redirect: 'error',
    headers: {
      'content-type': 'application/json',
      authorization: 'Bearer dev-bootstrap-token-0123456789abcdef',
    },
    body: JSON.stringify({
      action: 'approve', user_code: code, user_id: ids.ownerId, workspace_id: ids.workspaceId,
    }),
  });
  if (!response.ok) throw new Error('Local approval failed (' + response.status + '). Reload /login and retry.');
}

async function local(vite) {
  const db = resolve(process.env.RELAY_LOCAL_DB || resolve(homedir(), '.local/share/relay-dev/control'));
  mkdirSync(db, { recursive: true, mode: 0o700 });
  process.env.DASHBOARD_API_ORIGIN = api;
  const server = await vite.createServer();
  const env = {
    ...process.env, PORT: '8787', DEV_PGLITE_DIR: db,
    SELFHOST_PUBLIC_URL: ui, SELFHOST_DASHBOARD_URL: ui + '/',
  };
  // Use only the seeded harness, even in a shell configured for a real Engine.
  for (const key of ['DEV_CHIEF_MODULE', 'DEV_CONTROL_CONFIG_FILE', 'DEV_RELAYCAST_API_KEY']) delete env[key];
  const child = spawn(process.execPath, [
    '--watch', '--watch-preserve-output', '--import', 'tsx', 'scripts/dev-server.ts',
  ], { cwd: control, env, stdio: ['ignore', 'pipe', 'inherit'] });
  const terminal = createInterface({ input: process.stdin });
  let ids;
  let closing = false;
  async function stop() {
    if (closing) return;
    closing = true;
    terminal.close();
    child.kill('SIGTERM');
    await server.close();
  }
  process.once('SIGINT', stop);
  process.once('SIGTERM', stop);
  terminal.once('SIGINT', stop);
  child.once('exit', code => {
    if (!closing) {
      process.exitCode = code ?? 1;
      void stop();
    }
  });
  createInterface({ input: child.stdout }).on('line', async line => {
    let info;
    try { info = JSON.parse(line); } catch { /* Node watch also prints status lines. */ }
    if (info?.origin !== api || !info.ownerId || !info.workspaceId) {
      console.log(line);
      return;
    }
    try {
      if (!ids) await server.listen();
      ids = info;
      console.log('Local Control ready. Database', db);
      console.log('Open ' + ui + '/login and enter its code here. Already signed in? Open ' + ui + '/');
    } catch (error) {
      console.error(error.message);
      process.exitCode = 1;
      await stop();
    }
  });
  terminal.on('line', async input => {
    const code = input.trim().toUpperCase();
    if (!ids || !/^[A-Z0-9]{4}-[A-Z0-9]{4}$/.test(code)) {
      console.log('Enter the XXXX-XXXX code from your local login page once Control is ready.');
      return;
    }
    try {
      await approve(code, ids);
      console.log('Approved locally. The page will redirect.');
    } catch (error) {
      console.error(error.message);
    }
  });
}

const mime = {
  js: 'text/javascript', css: 'text/css', svg: 'image/svg+xml', woff2: 'font/woff2',
  png: 'image/png', webp: 'image/webp',
};

export function previewAssets(bundle) {
  const assets = new Map();
  for (const item of Object.values(bundle)) {
    if (item.fileName === 'index.html') {
      const label = '<div style="position:fixed;right:4px;bottom:4px;z-index:2147483647;background:#632303;' +
        'color:white;font:12px system-ui;padding:3px 8px;pointer-events:none">LOCAL UI · LIVE STAGING</div>';
      const html = Buffer.from(item.source).toString();
      if (!html.includes('</body>')) throw new Error('Cannot label the staging preview');
      assets.set('/', { contentType: 'text/html; charset=utf-8', body: html.replace('</body>', label + '</body>') });
    } else if (item.fileName.startsWith('assets/')) {
      assets.set('/' + item.fileName, {
        contentType: mime[item.fileName.split('.').pop()] || 'application/octet-stream',
        body: Buffer.from(item.type === 'chunk' ? item.code : item.source),
      });
    }
  }
  if (!assets.has('/')) throw new Error('No dashboard HTML in the build');
  return assets;
}

export function previewPath(url) {
  return url.origin === staging && (url.pathname === '/' || url.pathname.startsWith('/assets/'));
}

async function preview(vite) {
  const { chromium } = createRequire(resolve(control, 'package.json'))('playwright');
  process.env.DASHBOARD_RUNTIME_CONFIG_URL = '/runtime-config.js';
  console.log('Use trusted source only. Your actions affect shared staging.');
  const browser = await chromium.launch({ channel: 'chrome', headless: false, chromiumSandbox: true });
  let watcher;
  let closing = false;
  async function stop() {
    if (closing) return;
    closing = true;
    await watcher?.close();
    await browser.close();
  }
  process.once('SIGINT', stop);
  process.once('SIGTERM', stop);
  browser.once('disconnected', stop);
  try {
    const context = await browser.newContext({ viewport: null, serviceWorkers: 'block' });
    const page = await context.newPage();
    page.once('close', stop);
    let assets;
    // Keep login, cookies, runtime flags and API traffic in Chrome on staging.
    await page.route(previewPath, route => {
      const request = route.request();
      const asset = assets?.get(new URL(request.url()).pathname);
      if (request.method() !== 'GET' || !asset) return route.continue();
      return route.fulfill({ ...asset, headers: { 'cache-control': 'no-store' } });
    });
    watcher = await vite.build({
      build: { watch: {}, write: false, copyPublicDir: false, reportCompressedSize: false },
      plugins: [{
        name: 'staging-preview', enforce: 'post',
        generateBundle(_, bundle) { assets = previewAssets(bundle); },
      }],
    });
    let first = true;
    watcher.on('event', async event => {
      try {
        if (event.code === 'ERROR') console.error(event.error);
        if (event.code === 'BUNDLE_END') await event.result.close();
        if (event.code !== 'END' || !assets || closing) return;
        if (first) {
          first = false;
          await page.goto(staging + '/', { waitUntil: 'domcontentloaded' });
        } else {
          const url = new URL(page.url());
          if (url.origin === staging && url.pathname === '/') await page.reload({ waitUntil: 'domcontentloaded' });
        }
      } catch (error) {
        if (!closing) console.error(error.message);
      }
    });
  } catch (error) {
    await stop();
    throw error;
  }
}

if (import.meta.main) {
  const mode = process.argv[2];
  if (!['local', 'staging'].includes(mode)) {
    console.error('Usage: node scripts/dev/dashboard.mjs local|staging');
    process.exit(2);
  }
  for (const file of [resolve(web, 'node_modules/vite/package.json'), resolve(control,
    mode === 'local' ? 'node_modules/tsx/package.json' : 'node_modules/playwright/package.json')]) {
    if (!existsSync(file)) {
      console.error('Missing ' + file + '. See docs/how-to-develop.md for checkout names and npm ci.');
      process.exit(1);
    }
  }
  process.chdir(web);
  delete process.env.DASHBOARD_PREVIEW_HOST;
  delete process.env.DASHBOARD_API_ORIGIN;
  delete process.env.DASHBOARD_RUNTIME_CONFIG_URL;
  process.env.DASHBOARD_BASE_PATH = '/';
  const vite = await import(pathToFileURL(createRequire(resolve(web, 'package.json')).resolve('vite')));
  if (mode === 'local') await local(vite);
  else await preview(vite);
}
