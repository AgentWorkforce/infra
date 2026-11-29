// Root-operated qualification delivery. Not a Relay credential-broker adapter.
import {createHash, randomBytes} from 'node:crypto';
import {readFileSync, lstatSync} from 'node:fs';
import {dirname, isAbsolute, resolve} from 'node:path';
import {spawn, spawnSync} from 'node:child_process';
import https from 'node:https';
import {stripTypeScriptTypes} from 'node:module';
import {pathToFileURL} from 'node:url';
import {performance} from 'node:perf_hooks';
import {SHARED_FILES} from './stage-shared.mjs';

export const ENVELOPE_SHA = '5464ef5920743b3c02b31152cbe7ed44e2f3963d9c3758f7db603fe0f1367d6f';
export const VERSION = '2023-11-03';
export const BRIDGE_SHA256 = '035cc479459e9b5f318c70f21299e768712fe6fa17656975a4b3fbffcb927e90';
const ARM = 'https://management.azure.com';
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const NAME = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const SHA = /^[a-f0-9]{64}$/;
const PURPOSES = ['synthetic-database','synthetic-jwt','synthetic-keyring','synthetic-internal-auth'];
const CLOUD_REF = /(azure|aws|google|gcp|sas|broker|arm[-_]|account[-_]?key|access[-_]?key)/i;
const inside = (child,parent) => child === parent || child.startsWith(parent+'/');
export function check(ok) { if (!ok) throw new Error('delivery_refused'); }
export function hash(bytes) { return createHash('sha256').update(bytes).digest('hex'); }
export function canonical(v) {
  if (Array.isArray(v)) return `[${v.map(canonical).join(',')}]`;
  if (v && typeof v === 'object') return `{${Object.keys(v).sort().map(k => `${JSON.stringify(k)}:${canonical(v[k])}`).join(',')}}`;
  return JSON.stringify(v);
}
function exactKeys(v, keys) { check(v && typeof v === 'object' && !Array.isArray(v) && Object.keys(v).sort().join() === [...keys].sort().join()); }
export function protectedBytes(path, executable = false) {
  check(isAbsolute(path) && resolve(path) === path);
  let current = path;
  while (true) {
    const s = lstatSync(current);
    check(!s.isSymbolicLink() && !(s.mode & 0o022));
    check(s.uid === 0 || s.uid === process.getuid());
    if (current === path) check(s.isFile() && (executable || !(s.mode & 0o077)));
    if (dirname(current) === current) break;
    current = dirname(current);
  }
  return readFileSync(path);
}
export function validatePlan(p) {
  check(p.schema === 'azure-root-proof-delivery-v1' && UUID.test(p.subscriptionId) && UUID.test(p.tenantId) && UUID.test(p.issuerOid));
  check(/^[a-z0-9]{3,24}$/.test(p.account) && NAME.test(p.container) && p.container.length >= 3 && !p.container.includes('--'));
  check(NAME.test(p.resourceGroup) && NAME.test(p.runId) && NAME.test(p.workspaceId));
  check(['r','rl','racw','racwl'].includes(p.permissions) && Number.isInteger(p.minutes) && p.minutes >= 15 && p.minutes <= 59);
  check(Number.isInteger(p.receiverMaxMinutes) && p.receiverMaxMinutes >= p.minutes && p.receiverMaxMinutes <= 60);
  check(['bootstrap','renewal'].includes(p.deliveryPhase));
  const u = new URL(p.kube.server);
  check(u.protocol === 'https:' && !u.username && !u.password && !u.search && !u.hash && u.pathname === '/');
  check(typeof p.kube.context === 'string' && /^[a-zA-Z0-9_.:-]{1,128}$/.test(p.kube.context));
  check(NAME.test(p.kube.namespace) && NAME.test(p.kube.pod) && NAME.test(p.kube.receiver));
  for (const v of [p.kube.clusterUid,p.kube.namespaceUid,p.kube.podUid]) check(UUID.test(v));
  check(isAbsolute(p.kubectlBridgePath) && isAbsolute(p.sharedBrokerDir));
  check(SHA.test(p.kube.podSpecSha256) && SHA.test(p.kubectlSha256) && SHA.test(p.nodeSha256));
  check(Buffer.from(p.kube.caData,'base64').toString('base64') === p.kube.caData && Buffer.from(p.kube.caData,'base64').length >= 64);
  check(Array.isArray(p.kube.syntheticSecretRefs) && p.kube.syntheticSecretRefs.length <= 32);
  for (const ref of p.kube.syntheticSecretRefs) {
    exactKeys(ref,['container','env','secretName','key','purpose']);
    check(NAME.test(ref.container) && ref.container !== p.kube.receiver && NAME.test(ref.secretName) && /^[A-Za-z0-9_.-]{1,253}$/.test(ref.key));
    check(/^[A-Z][A-Z0-9_]{0,127}$/.test(ref.env) && !/(AZURE|AWS|GOOGLE|GCP|SAS|BROKER|ARM_)/.test(ref.env));
    check(!CLOUD_REF.test(ref.secretName+' '+ref.key) && PURPOSES.includes(ref.purpose));
  }
  check(Array.isArray(p.kube.syntheticSecretVolumes) && p.kube.syntheticSecretVolumes.length <= 128);
  for (const ref of p.kube.syntheticSecretVolumes) {
    exactKeys(ref,['container','volumeName','secretName','key','path','mountPath','purpose']);
    check(NAME.test(ref.container) && ref.container !== p.kube.receiver && NAME.test(ref.volumeName) && NAME.test(ref.secretName));
    check(/^[A-Za-z0-9_.-]{1,253}$/.test(ref.key) && /^[A-Za-z0-9_-]+$/.test(ref.path));
    check(typeof ref.mountPath === 'string' && resolve(ref.mountPath) === ref.mountPath && ref.mountPath.startsWith('/'));
    check(!CLOUD_REF.test([ref.volumeName,ref.secretName,ref.key,ref.path,ref.mountPath].join(' ')) && PURPOSES.includes(ref.purpose));
  }
  check(p.kube.initImageIds && Object.values(p.kube.initImageIds).every(v => /^sha256:[a-f0-9]{64}$/.test(v)));
  check(Object.keys(p.kube.imageIds).length >= 1 && Object.values(p.kube.imageIds).every(v => /^sha256:[a-f0-9]{64}$/.test(v)));
  for (const v of [p.controlDir,p.leaseDir,p.controlMountPath,p.leaseMountPath]) check(/^\/[a-zA-Z0-9_/-]+$/.test(v) && resolve(v) === v && !v.includes('..') && v !== '/');
  check(inside(p.controlDir,p.controlMountPath) && inside(p.leaseDir,p.leaseMountPath));
  check(!inside(p.controlMountPath,p.leaseMountPath) && !inside(p.leaseMountPath,p.controlMountPath));
  check(p.controlDir !== p.leaseDir && Number.isInteger(p.receiverUid) && p.receiverUid > 0 && Number.isInteger(p.sharedGid) && p.sharedGid > 0);
  check(p.accountCreatedAfter && Number.isFinite(Date.parse(p.accountCreatedAfter)) && Number.isFinite(Date.parse(p.accountCreatedBefore)) && Date.parse(p.accountCreatedBefore) >= Date.parse(p.accountCreatedAfter));
  return p;
}
export function accountPath(p) { return `/subscriptions/${p.subscriptionId}/resourceGroups/${p.resourceGroup}/providers/Microsoft.Storage/storageAccounts/${p.account}`; }
function tokenClaims(token, p, audience, now) {
  check(typeof token === 'string' && token.length < 32768 && /^[\w-]+\.[\w-]+\.[\w-]+$/.test(token));
  const c = JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString());
  // Claim inspection is a constraint, NOT local signature verification. Azure must accept it.
  check(c.tid === p.tenantId && c.oid === p.issuerOid && audience.includes(c.aud));
  check([`https://sts.windows.net/${p.tenantId}/`,`https://login.microsoftonline.com/${p.tenantId}/v2.0`].includes(c.iss));
  check(Number.isFinite(c.exp) && c.exp * 1000 > now + 120000 && (!c.nbf || c.nbf * 1000 <= now));
}
export function validateInputs(p, input, now = Date.now()) {
  exactKeys(input, ['armBearer','storageBearer','kubeBearer']);
  tokenClaims(input.armBearer,p,['https://management.azure.com/','https://management.core.windows.net/'],now);
  tokenClaims(input.storageBearer,p,['https://storage.azure.com/'],now);
  check(typeof input.kubeBearer === 'string' && input.kubeBearer.length >= 20 && input.kubeBearer.length <= 32768 && !/[\s\x00-\x1f]/.test(input.kubeBearer));
}
export function checkNamespace(p, ns) {
  check(ns.metadata?.uid === p.kube.namespaceUid && !ns.metadata.deletionTimestamp);
  labels(p,ns.metadata.labels);
}
function labels(p, l) { check(l?.['agentrelay.com/proof-run'] === p.runId && l?.['agentrelay.com/proof-workspace'] === p.workspaceId); }
function imageDigest(v) {
  if (typeof v !== 'string') return undefined;
  if (/^sha256:[a-f0-9]{64}$/.test(v)) return v;
  return v.match(/(?:@|\/\/)(sha256:[a-f0-9]{64})$/)?.[1];
}
export function checkPod(p, pod) {
  check(pod.metadata?.uid === p.kube.podUid && !pod.metadata.deletionTimestamp && pod.metadata.name === p.kube.pod && pod.metadata.namespace === p.kube.namespace);
  labels(p,pod.metadata.labels);
  const s = pod.spec;
  check(hash(canonical(s)) === p.kube.podSpecSha256 && s.automountServiceAccountToken === false);
  check(!s.hostPID && !s.hostIPC && !s.hostNetwork && !s.shareProcessNamespace && !s.ephemeralContainers?.length);
  check(!s.volumes?.some(v => v.hostPath || v.projected?.sources?.some(x => x.serviceAccountToken || x.secret)));
  const cs = s.containers;
  const observedRefs = [];
  const approvedRefs = p.kube.syntheticSecretRefs.map(({purpose,...ref}) => ref);
  check(Array.isArray(cs) && cs.length >= 1 && cs.length === Object.keys(p.kube.imageIds).length);
  const initContainers = s.initContainers ?? [];
  const receivers = [...cs,...initContainers].filter(c => c.name === p.kube.receiver);
  check(receivers.length === 1);
  const receiver = receivers[0];
  if (initContainers.includes(receiver)) check(receiver.restartPolicy === 'Always');
  check(receiver && canonical(receiver.command) === canonical(['node','/app/receiver.mjs']));
  check(canonical(receiver.args) === canonical(['serve',p.controlDir,p.leaseDir,'$(POD_UID)',p.subscriptionId,p.account,p.container,p.permissions,String(p.receiverMaxMinutes)]));
  check(!receiver.envFrom && receiver.env?.length === 1 && receiver.env[0].name === 'POD_UID' && receiver.env[0].valueFrom?.fieldRef?.fieldPath === 'metadata.uid');
  const sc = receiver.securityContext;
  check(sc?.runAsUser === p.receiverUid && sc.runAsGroup === p.sharedGid && sc.runAsNonRoot === true && sc.readOnlyRootFilesystem === true && sc.allowPrivilegeEscalation === false && sc.capabilities?.drop?.includes('ALL'));
  const control = receiver.volumeMounts?.find(v => v.mountPath === p.controlMountPath);
  const lease = receiver.volumeMounts?.find(v => v.mountPath === p.leaseMountPath);
  check(control && lease && control.name !== lease.name && !control.subPath && !lease.subPath && !control.subPathExpr && !lease.subPathExpr);
  for (const mount of [control,lease]) check(s.volumes?.find(v => v.name === mount.name)?.emptyDir?.medium === 'Memory');
  for (const c of cs) {
    check(c.image?.includes('@sha256:') && !c.envFrom && !c.env?.some(e => e.name === 'NODE_OPTIONS'));
    const status = pod.status?.containerStatuses?.find(x => x.name === c.name);
    check(imageDigest(status?.imageID) === p.kube.imageIds[c.name]);
    check(status?.state?.running || (p.deliveryPhase === 'bootstrap' && c !== receiver && status?.state?.waiting?.reason === 'CrashLoopBackOff'));

    if (c === receiver || p.deliveryPhase === 'renewal') check(status.ready === true);
    if (c !== receiver) {
      check(c.securityContext?.runAsUser > 0 && c.securityContext.runAsUser !== p.receiverUid && c.securityContext.allowPrivilegeEscalation === false && c.securityContext.capabilities?.drop?.includes('ALL'));
      check(!c.volumeMounts?.some(v => v.name === control.name));
      check(c.volumeMounts?.filter(v => v.name === lease.name).every(v => v.readOnly === true && !v.subPath && !v.subPathExpr));
    }
  }
  const observedVolumes = [];
  for (const c of [...cs,...initContainers]) {
    check(!c.envFrom);
    check(!c.env?.some(e => /^(AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY|SESSION_TOKEN)|AZURE_(STORAGE_KEY|CLIENT_SECRET|ACCESS_TOKEN)|ARM_ACCESS_TOKEN|GOOGLE_APPLICATION_CREDENTIALS|LOCKER_(ACCESS_KEY_ID|SECRET_ACCESS_KEY|AZURE_ACCOUNT_KEY|AZURE_SAS_TOKEN))$/.test(e.name)));
    for (const env of c.env ?? []) if (env.valueFrom?.secretKeyRef) {
      check(c !== receiver); const ref = env.valueFrom.secretKeyRef;
      check(ref.optional !== true && Object.keys(ref).every(k => ['name','key','optional'].includes(k)));
      observedRefs.push({container:c.name,env:env.name,secretName:ref.name,key:ref.key});
    }
    for (const mount of c.volumeMounts ?? []) {
      const secret = s.volumes?.find(v => v.name === mount.name)?.secret;
      if (!secret) continue;
      check(c !== receiver && mount.readOnly === true && !mount.subPath && !mount.subPathExpr);
      check(secret.optional !== true && Array.isArray(secret.items) && secret.items.length > 0 && secret.items.length <= 32);
      for (const item of secret.items) observedVolumes.push({container:c.name,volumeName:mount.name,secretName:secret.secretName,key:item.key,path:item.path,mountPath:mount.mountPath});
    }
  }
  for (const volume of s.volumes ?? []) if (volume.secret) check(observedVolumes.some(ref => ref.volumeName === volume.name));
  check(canonical(observedRefs.map(canonical).sort()) === canonical(approvedRefs.map(canonical).sort()));
  const approvedVolumes = p.kube.syntheticSecretVolumes.map(({purpose,...ref}) => ref);
  check(canonical(observedVolumes.map(canonical).sort()) === canonical(approvedVolumes.map(canonical).sort()));
  check((s.initContainers ?? []).length === Object.keys(p.kube.initImageIds).length);
  for (const init of s.initContainers ?? []) {
    const status = pod.status?.initContainerStatuses?.find(x => x.name === init.name);
    check(init.image?.includes('@sha256:') && imageDigest(status?.imageID) === p.kube.initImageIds[init.name]);
    if (init === receiver) check(init.restartPolicy === 'Always' && status?.ready === true && status.state?.running);
    else check(init.restartPolicy !== 'Always' && status?.state?.terminated?.exitCode === 0);
  }
}
// No redirect, proxy, retry, ambient credential, verbose diagnostics or unbounded body.
export async function request(url, method, bearer, body = '', extra = {}, budget = {}) {
  const timeout = Math.min(15000,budget.remaining?.() ?? 15000); check(timeout > 0 && !budget.signal?.aborted);
  return await new Promise((ok, fail) => {
    let settled = false;
    const finish = (error, value) => { if (!settled) { settled = true; error ? fail(new Error('transport_refused')) : ok(value); } };
    const req = https.request(url, {method, agent:false, signal:budget.signal, headers:{Authorization:`Bearer ${bearer}`, 'Content-Type':'application/xml', ...extra}}, res => {
      const chunks = []; let bytes = 0;
      res.on('data', c => { bytes += c.length; if (bytes > 1024 * 1024) { req.destroy(); finish(true); } else chunks.push(c); });
      res.on('end', () => finish(false,{status:res.statusCode,body:Buffer.concat(chunks).toString()}));
      res.on('error', () => finish(true));
    });
    req.setTimeout(Math.min(10000,timeout), () => { req.destroy(); finish(true); });
    const timer = setTimeout(() => { req.destroy(); finish(true); },timeout);
    req.on('close', () => clearTimeout(timer));
    req.on('error', () => finish(true));
    req.end(body);
  });
}
export function checkArm(p, group, account, container) {
  check(group.id === `/subscriptions/${p.subscriptionId}/resourceGroups/${p.resourceGroup}` && group.tags?.runId === p.runId);
  check(account.id === accountPath(p) && account.name === p.account && account.tags?.runId === p.runId);
  check(account.kind === 'StorageV2' && account.properties?.provisioningState === 'Succeeded' && account.properties.isHnsEnabled !== true);
  const created = Date.parse(account.properties.creationTime);
  check(Number.isFinite(created) && created >= Date.parse(p.accountCreatedAfter) && created <= Date.parse(p.accountCreatedBefore));
  check(container.id === `${accountPath(p)}/blobServices/default/containers/${p.container}` && container.properties?.publicAccess === 'None');
  check(container.properties.hasLegalHold !== true && container.properties.hasImmutabilityPolicy !== true && !container.properties.immutabilityPolicy);
}
export function parseKey(xml, p, start, expiry) {
  check(typeof xml === 'string' && Buffer.byteLength(xml) < 16384 && !/[&!]/.test(xml));
  // Azure may prefix UTF-8 XML with one BOM; all remaining content stays strict.
  if (xml.startsWith('\uFEFF')) xml = xml.slice(1);
  check(!xml.includes('\uFEFF'));
  const inner = xml.match(/^(?:<\?xml[^?]*\?>\s*)?<UserDelegationKey>\s*([\s\S]*?)\s*<\/UserDelegationKey>\s*$/)?.[1];
  check(inner !== undefined);
  const out = {}; let consumed = '';
  for (const m of inner.matchAll(/<([A-Za-z]+)>([^<>]*)<\/\1>/g)) { check(!Object.hasOwn(out,m[1])); out[m[1]] = m[2]; consumed += m[0]; }
  check(inner.replace(/\s/g,'') === consumed.replace(/\s/g,'') && Object.keys(out).sort().join() === ['SignedOid','SignedTid','SignedStart','SignedExpiry','SignedService','SignedVersion','Value'].sort().join());
  check(out.SignedOid === p.issuerOid && out.SignedTid === p.tenantId && out.SignedService === 'b' && out.SignedVersion === VERSION);
  check(Date.parse(out.SignedStart) === Date.parse(start) && Date.parse(out.SignedExpiry) === Date.parse(expiry));
  const key = Buffer.from(out.Value,'base64');
  check(key.length >= 32 && key.length <= 256 && key.toString('base64') === out.Value);
  return out;
}
export async function envelopeModule(path) {
  const bytes = protectedBytes(path);
  check(hash(bytes) === ENVELOPE_SHA);
  return await import(`data:text/javascript;base64,${Buffer.from(stripTypeScriptTypes(bytes.toString())).toString('base64')}`);
}
export async function sharedSignerModule(directory) {
  for (const [file,digest] of Object.entries(SHARED_FILES)) check(hash(protectedBytes(resolve(directory,file))) === digest);
  return await import(pathToFileURL(resolve(directory,'azure.ts')).href);
}
export class Kubectl {
  constructor(p, token) { this.p = p; this.token = token; this.calls = 0; }
  async call(args, frame, budget = {}) {
    check(++this.calls <= 24 && hash(protectedBytes(this.p.kubectlPath,true)) === this.p.kubectlSha256);
    const k = this.p.kube;
    const config = {apiVersion:'v1',kind:'Config',clusters:[{name:'proof',cluster:{server:k.server,'certificate-authority-data':k.caData}}],users:[{name:'operator',user:{token:this.token}}],contexts:[{name:k.context,context:{cluster:'proof',user:'operator'}}],'current-context':k.context};
    const timeout = Math.min(20000,budget.remaining?.() ?? 20000); check(timeout > 0 && !budget.signal?.aborted);
    const program = readFileSync(this.p.kubectlBridgePath); check(hash(program) === BRIDGE_SHA256);
    const argv = ['--context',k.context,'--cache-dir=/dev/null','--request-timeout=10s','--v=0',...args];
    return await new Promise((ok,fail) => {
      const child = spawn('/usr/bin/python3',['-I','-S','-B','-c',program.toString(),String(Math.floor(timeout)),this.p.kubectlPath,...argv],{env:{PATH:'/usr/bin:/bin'},cwd:'/',detached:true,stdio:['pipe','pipe','pipe']});
      let size = 0; const chunks = []; let failed = false;
      const refuse = () => { failed = true; try { process.kill(-child.pid,'SIGKILL'); } catch { child.kill('SIGKILL'); } };
      const timer = setTimeout(refuse,timeout);
      budget.signal?.addEventListener('abort',refuse,{once:true});
      child.stdout.on('data', b => { size += b.length; if (size > 1024*1024) refuse(); else chunks.push(b); });
      child.stderr.on('data', () => {}); // Never surface server/kubectl response content.
      child.on('error', refuse);
      child.stdin.on('error', refuse);
      child.on('close', code => { clearTimeout(timer); budget.signal?.removeEventListener('abort',refuse); if (failed || code !== 0) fail(new Error('kubernetes_refused')); else { try { ok(JSON.parse(Buffer.concat(chunks).toString())); } catch { fail(new Error('kubernetes_refused')); } } });
      child.stdin.end(JSON.stringify({kubeconfig:config,frame:frame ?? null}));
    });
  }
  async verify(budget = {}) {
    const k = this.p.kube;
    const cluster = await this.call(['get','--raw','/api/v1/namespaces/kube-system'],undefined,budget);
    check(cluster.metadata?.uid === k.clusterUid && !cluster.metadata.deletionTimestamp);
    checkNamespace(this.p,await this.call(['get','--raw',`/api/v1/namespaces/${k.namespace}`],undefined,budget));
    checkPod(this.p,await this.call(['get','--raw',`/api/v1/namespaces/${k.namespace}/pods/${k.pod}`],undefined,budget));
  }
  async control(frame, budget = {}) {
    return await this.call(['exec','-i','--namespace',this.p.kube.namespace,this.p.kube.pod,'--container',this.p.kube.receiver,'--','node','/app/receiver.mjs','submit',this.p.controlDir],frame,budget);
  }
}
export async function deliver(p, input, ports = {}) {
  validatePlan(p); validateInputs(p,input,ports.now?.() ?? Date.now());
  const now = ports.now ?? Date.now;
  const monotonic = ports.monotonic ?? (()=>performance.now());
  const started = monotonic(), admitBefore = now()+90000;
  const abort = new AbortController(); const timer = setTimeout(()=>abort.abort(),90000);
  const remaining = () => { const n = Math.floor(90000-(monotonic()-started)); check(n > 0 && !abort.signal.aborted); return n; };
  const budget = {remaining,signal:abort.signal};
  const live = () => remaining();
  try {
    const kube = ports.kube ?? new Kubectl(p,input.kubeBearer);
    const http = ports.request ?? request;
    const crypto = ports.envelope ?? await envelopeModule(p.envelopePath);
    const verify = async () => { live(); await kube.verify(budget); live(); };
    await verify();
    const challenge = await kube.control({op:'prepare',uid:p.kube.podUid,deadline:admitBefore},budget);
    check(challenge.deadline === admitBefore && challenge.uid === p.kube.podUid && crypto.isPublicKey(challenge.publicKey));
    const start = new Date(Math.floor((now()-30000)/1000)*1000).toISOString().replace('.000Z','Z');
    const expiry = new Date(Math.floor((now()+p.minutes*60000)/1000)*1000).toISOString().replace('.000Z','Z');
    const get = async (path, version = '2023-01-01') => { live(); const r = await http(`${ARM}${path}?api-version=${version}`,'GET',input.armBearer,'',{},budget); live(); check(r.status === 200); return JSON.parse(r.body); };
    const group = await get(`/subscriptions/${p.subscriptionId}/resourceGroups/${p.resourceGroup}`,'2022-09-01');
    const account = await get(accountPath(p));
    const container = await get(`${accountPath(p)}/blobServices/default/containers/${p.container}`);
    checkArm(p,group,account,container);
    live();
    const keyResponse = await http(`https://${p.account}.blob.core.windows.net/?restype=service&comp=userdelegationkey`,'POST',input.storageBearer,`<KeyInfo><Start>${start}</Start><Expiry>${expiry}</Expiry></KeyInfo>`,{'x-ms-version':VERSION,'x-ms-date':new Date(now()).toUTCString()},budget);
    live(); check(keyResponse.status === 200);
    const key = parseKey(keyResponse.body,p,start,expiry);
    const signer = ports.signer ?? await sharedSignerModule(p.sharedBrokerDir);
    live();
    const sasToken = signer.signContainerSas({account:p.account,container:p.container,permissions:p.permissions,maxMinutes:p.receiverMaxMinutes,requesterIds:[]},{signedOid:key.SignedOid,signedTid:key.SignedTid,signedStart:key.SignedStart,signedExpiry:key.SignedExpiry,signedService:key.SignedService,signedVersion:key.SignedVersion,value:key.Value},start,expiry);
    const requestId = `rootproof-${randomBytes(16).toString('hex')}`;
    const sealed = crypto.seal(JSON.stringify({provider:'azure',subscriptionId:p.subscriptionId,account:p.account,container:p.container,permissions:p.permissions,sasToken,expiration:expiry}),challenge.publicKey,requestId);
    await verify();
    const bound = await kube.control({op:'bind',uid:p.kube.podUid,publicKey:challenge.publicKey,requestId},budget);
    exactKeys(bound,['bound']); check(bound.bound === true);
    await verify();
    const result = await kube.control({op:'deliver',uid:p.kube.podUid,publicKey:challenge.publicKey,requestId,envelope:sealed},budget);
    check(result.accepted === true && Object.keys(result).length === 1);
    await verify();
    return {schema:'azure-root-proof-delivery-receipt-v1',mode:'root-direct-user-delegation',deliveryPhase:p.deliveryPhase,applicationReadinessQualified:false,runId:p.runId,workspaceId:p.workspaceId,podUid:p.kube.podUid,requestId,subscriptionId:p.subscriptionId,account:p.account,container:p.container,permissions:p.permissions,issuerOid:p.issuerOid,tenantId:p.tenantId,expiration:expiry,accepted:true,customerRelayBrokerActivated:false};
  } finally { clearTimeout(timer); abort.abort(); }
}
async function stdin() { const chunks = []; let n=0; for await (const b of process.stdin) { n+=b.length; check(n<=100000); chunks.push(b); } return JSON.parse(Buffer.concat(chunks).toString()); }
async function main() {
  const [mode,path] = process.argv.slice(2); check(process.argv.length === 4 && ['--plan','--deliver'].includes(mode));
  const p = validatePlan(JSON.parse(protectedBytes(path)));
  if (mode === '--plan') { console.log(JSON.stringify({schema:p.schema,mode:'plan-only',runId:p.runId,workspaceId:p.workspaceId,podUid:p.kube.podUid,planSha256:hash(protectedBytes(path))})); return; }
  // Launch exclusively through launch.py, which drops core limits and ambient environment.
  check(!process.env.NODE_OPTIONS && process.execArgv.length === 0 && hash(protectedBytes(process.execPath,true)) === p.nodeSha256);
  const core = spawnSync('/usr/bin/python3',['-I','-S','-c','import resource; raise SystemExit(0 if resource.getrlimit(resource.RLIMIT_CORE) == (0,0) else 1)'],{env:{},cwd:'/',stdio:'ignore',timeout:5000});
  check(core.status === 0);
  console.log(JSON.stringify(await deliver(p,await stdin())));
}
if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) main().catch(() => { console.error('proof delivery refused'); process.exitCode = 1; });
