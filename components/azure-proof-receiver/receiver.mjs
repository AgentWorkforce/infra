// Proof workload only. Node 24 with built-in TypeScript stripping.
import http from 'node:http';
import { chmodSync, lstatSync, statfsSync, unlinkSync } from 'node:fs';
import { join } from 'node:path';
import {performance} from 'node:perf_hooks';
import { newKeyPair, open } from './envelope.ts';

function check(condition) {
  if (!condition) throw new Error('refused');
}

const [mode, controlDir, appDir, uid, subscription, account, container, permission, minutes] = process.argv.slice(2);
const control = join(controlDir, 'control.sock');
const limit = 32768;
async function body(stream) {
  let size = 0;
  const chunks = [];
  for await (const chunk of stream) {
    size += chunk.length;
    check(size <= limit);
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks).toString());
}

async function serve() {
  const ttl = Number(minutes);
  check(uid && subscription && /^[a-z0-9]{3,24}$/.test(account));
  check(/^[a-z0-9](?:[a-z0-9-]{1,61}[a-z0-9])$/.test(container) && !container.includes('--'));
  check(['r','rl','racw','racwl'].includes(permission));
  check(Number.isInteger(ttl) && ttl >= 15 && ttl <= 60);
  let challenge, lease;
  function validate(value) {
    const now = Date.now();
    const expiry = Date.parse(value.expiration);
    check(value.provider === 'azure' && value.subscriptionId === subscription &&
      value.account === account && value.container === container && value.permissions === permission);
    check(expiry > now && expiry <= now + ttl * 60000 && typeof value.sasToken === 'string');
    const params = new URLSearchParams(value.sasToken);
    const fields = 'sp st se spr sv sr skoid sktid skt ske sks skv sig'.split(' ');
    check(params.size === fields.length && fields.every(k => params.getAll(k).length === 1 && params.get(k)));
    check(params.get('sv') === '2023-11-03'); // pinned issuer version
    check(params.get('sp') === permission && params.get('sr') === 'c' && params.get('spr') === 'https');
    check(Date.parse(params.get('se')) === expiry && Date.parse(params.get('st')) <= now);
    check(params.get('sks') === 'b' && Date.parse(params.get('skt')) <= now && Date.parse(params.get('ske')) >= expiry);
    return {sas: value.sasToken, expiresAt: value.expiration};
  }
  function command(frame) {
    check(frame.uid === uid);
    if (frame.op === 'prepare') {
      const now = Date.now();
      const deadline = frame.deadline ?? now + 300000;
      check(Number.isSafeInteger(deadline) && deadline > now && deadline <= now + 300000);
      challenge = {...newKeyPair(), deadline, monotonicDeadline:performance.now() + (deadline-now)};
      return {uid, publicKey: challenge.publicKey, deadline};
    }
    check(challenge && Date.now() < challenge.deadline && performance.now() < challenge.monotonicDeadline && frame.publicKey === challenge.publicKey);
    check(typeof frame.requestId === 'string' && /^[a-zA-Z0-9_-]{1,128}$/.test(frame.requestId));
    if (frame.op === 'bind') {
      check(!challenge.requestId);
      challenge.requestId = frame.requestId;
      return {bound: true};
    }
    check(frame.op === 'deliver' && challenge.requestId === frame.requestId);
    const key = challenge.privateKey;
    const deadline = challenge.deadline, monotonicDeadline = challenge.monotonicDeadline;
    challenge = undefined;
    const next = validate(JSON.parse(open(frame.envelope, key, frame.requestId)));
    check(!lease || Date.parse(next.expiresAt) > Date.parse(lease.expiresAt));
    check(Date.now() < deadline && performance.now() < monotonicDeadline);
    lease = next;
    return {accepted: true};
  }
  async function listen(dir, file, perms, handler) {
    check(statfsSync(dir).type === 0x01021994); // Linux TMPFS_MAGIC
    const info = lstatSync(dir);
    check(info.isDirectory() && info.uid === process.getuid() && !(info.mode & (dir === controlDir ? 0o077 : 0o027)));
    const path = join(dir, file);
    // One daemon per pod. A killed previous receiver may leave its socket inode.
    try { const old = lstatSync(path); check(old.isSocket() && old.uid === process.getuid()); unlinkSync(path); }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
    const server = http.createServer(async (req, res) => {
      try {
        const value = await handler(req);
        res.writeHead(200, {'Cache-Control':'no-store'}).end(JSON.stringify(value));
      } catch { res.writeHead(403).end(); }
    });
    server.requestTimeout = 5000;
    await new Promise((ok, fail) => server.once('error', fail).listen(path, ok));
    chmodSync(path, perms);
  }
  check(controlDir !== appDir);
  process.umask(0o077);
  await listen(controlDir, 'control.sock', 0o600, async req => {
    check(req.method === 'POST' && req.url === '/control');
    return command(await body(req));
  });
  await listen(appDir, 'lease.sock', 0o660, async req => {
    check(req.method === 'GET' && req.url === '/lease' && lease && Date.parse(lease.expiresAt) > Date.now());
    return lease;
  });
}

async function submit() {
  const frame = await body(process.stdin);
  const reply = await new Promise((ok, fail) => {
    const req = http.request({socketPath:control, path:'/control', method:'POST'}, ok);
    req.once('error', fail).end(JSON.stringify(frame));
  });
  check(reply.statusCode === 200);
  console.log(JSON.stringify(await body(reply))); // public challenge or boolean acknowledgment only
}
try {
  check(mode === 'serve' || mode === 'submit');
  await (mode === 'serve' ? serve() : submit());
} catch { console.error('receiver refused'); process.exit(1); }
