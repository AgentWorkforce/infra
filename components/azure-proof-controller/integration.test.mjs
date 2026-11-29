// Execute with canonical envelope and staged receiver supplied as nonsecret paths.
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {mkdtempSync,mkdirSync,rmSync,readdirSync} from 'node:fs';
import {spawn,spawnSync} from 'node:child_process';
import {once} from 'node:events';
import http from 'node:http';
import {setTimeout as delay} from 'node:timers/promises';
import {deliver,envelopeModule,accountPath,sharedSignerModule} from './controller.mjs';
const [canonicalPath,receiverPath,sharedPath] = process.argv.slice(2);
if (!canonicalPath || !receiverPath || !sharedPath) throw Error('Supply canonical envelope and staged receiver paths');
test('canonical handoff through actual receiver stdin; no credential output or files',async t=>{
  const base=mkdtempSync('/dev/shm/controller-fixture-'),control=base+'/control',lease=base+'/lease';mkdirSync(control,{mode:0o700});mkdirSync(lease,{mode:0o750});
  const uuid=n=>`${String(n).padStart(8,'0')}-0000-4000-8000-000000000000`;
  const p={schema:'azure-root-proof-delivery-v1',subscriptionId:uuid(1),tenantId:uuid(2),issuerOid:uuid(3),account:'fakeproofaccount',container:'fake-container',resourceGroup:'fake-rg',runId:'fake-run',workspaceId:'fake-workspace',permissions:'racwl',minutes:15,receiverMaxMinutes:60,deliveryPhase:'bootstrap',receiverUid:10001,sharedGid:10001,controlDir:control,leaseDir:lease,controlMountPath:control,leaseMountPath:lease,accountCreatedAfter:'2026-01-01T00:00:00Z',accountCreatedBefore:'2026-01-01T00:01:00Z',kubectlBridgePath:'/fake/bridge.py',sharedBrokerDir:sharedPath,nodeSha256:'a'.repeat(64),kubectlSha256:'b'.repeat(64),kube:{server:'https://fake.example.invalid/',caData:Buffer.alloc(100,7).toString('base64'),context:'fake',namespace:'fake-ns',pod:'fake-pod',receiver:'receiver',podUid:uuid(4),namespaceUid:uuid(5),clusterUid:uuid(6),podSpecSha256:'c'.repeat(64),syntheticSecretRefs:[],syntheticSecretVolumes:[],initImageIds:{},imageIds:{receiver:'sha256:'+'d'.repeat(64),app:'sha256:'+'e'.repeat(64)}}};
  let log='';const child=spawn(process.execPath,[receiverPath,'serve',control,lease,p.kube.podUid,p.subscriptionId,p.account,p.container,p.permissions,String(p.receiverMaxMinutes)],{env:{},stdio:['ignore','pipe','pipe']});const exited=once(child,'exit');
  for(const stream of [child.stdout,child.stderr])stream.on('data',x=>log+=x);
  t.after(async()=>{child.kill('SIGKILL');await exited;rmSync(base,{recursive:true,force:true});});
  async function get(){return await new Promise((ok,fail)=>http.get({socketPath:lease+'/lease.sock',path:'/lease'},r=>{let b='';r.on('data',x=>b+=x);r.on('end',()=>ok({status:r.statusCode,body:b}));}).on('error',fail));}
  for(let n=0;n<100;n++){try{if((await get()).status===403)break;}catch{}await delay(20);}
  const token=aud=>['e30',Buffer.from(JSON.stringify({tid:p.tenantId,oid:p.issuerOid,aud,iss:`https://sts.windows.net/${p.tenantId}/`,exp:Date.now()/1000+3600})).toString('base64url'),'synthetic'].join('.');
  const input={armBearer:token('https://management.azure.com/'),storageBearer:token('https://storage.azure.com/'),kubeBearer:'syntheticKubeBearerFixtureOnly'};
  const kube={verify:async()=>{},control:async frame=>{const r=spawnSync(process.execPath,[receiverPath,'submit',control],{env:{},input:JSON.stringify(frame),encoding:'utf8'});log+=r.stdout+r.stderr;assert.equal(r.status,0);return JSON.parse(r.stdout);}};
  let signedStart,signedExpiry;
  const request=async(url,method,bearer,body)=>{
    if(method==='POST'){const [,start,expiry]=body.match(/<Start>([^<]+)<\/Start><Expiry>([^<]+)<\/Expiry>/);signedStart=start;signedExpiry=expiry;return{status:200,body:'<UserDelegationKey>'+Object.entries({SignedOid:p.issuerOid,SignedTid:p.tenantId,SignedStart:start,SignedExpiry:expiry,SignedService:'b',SignedVersion:'2023-11-03',Value:Buffer.alloc(32,9).toString('base64')}).map(([k,v])=>`<${k}>${v}</${k}>`).join('')+'</UserDelegationKey>'};}
    const data=url.includes('/containers/')?{id:accountPath(p)+'/blobServices/default/containers/'+p.container,properties:{publicAccess:'None'}}:url.includes('/storageAccounts/')?{id:accountPath(p),name:p.account,tags:{runId:p.runId},kind:'StorageV2',properties:{creationTime:'2026-01-01T00:00:30Z',provisioningState:'Succeeded'}}:{id:`/subscriptions/${p.subscriptionId}/resourceGroups/${p.resourceGroup}`,tags:{runId:p.runId}};return{status:200,body:JSON.stringify(data)};
  };
  const crypto=await envelopeModule(canonicalPath),signer=await sharedSignerModule(sharedPath),receipt=await deliver(p,input,{kube,request,envelope:crypto,signer});assert.equal(receipt.accepted,true);
  const result=await get();assert.equal(result.status,200);const value=JSON.parse(result.body);assert.equal(new URLSearchParams(value.sas).get('skoid'),p.issuerOid);assert.equal(value.expiresAt,receipt.expiration);
  assert.equal(value.sas,signer.signContainerSas(p,{signedOid:p.issuerOid,signedTid:p.tenantId,signedStart,signedExpiry,signedService:'b',signedVersion:'2023-11-03',value:Buffer.alloc(32,9).toString('base64')},signedStart,signedExpiry));
  assert.ok(!log.includes('sasToken')&&!log.includes('skoid')&&!log.includes(input.armBearer)&&!log.includes(input.storageBearer));assert.deepEqual(readdirSync(control),['control.sock']);assert.deepEqual(readdirSync(lease),['lease.sock']);
});
