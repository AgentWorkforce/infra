import {test} from 'node:test';
import assert from 'node:assert/strict';
import {existsSync} from 'node:fs';
import {fileURLToPath} from 'node:url';
import {spawnSync} from 'node:child_process';
import {accountPath,canonical,hash,validatePlan,validateInputs,checkPod,checkNamespace,checkArm,parseKey,deliver,Kubectl} from './controller.mjs';

const bridgePath=fileURLToPath(new URL('./kubectl-bridge.py',import.meta.url));
const uid = n => `${String(n).padStart(8,'0')}-0000-4000-8000-000000000000`;
const digest = 'sha256:'+'a'.repeat(64);
const now = Date.parse('2026-01-01T00:02:00Z');
const clone = v => structuredClone(v);
function fixture() {
  const p = {schema:'azure-root-proof-delivery-v1',subscriptionId:uid(1),tenantId:uid(2),issuerOid:uid(3),account:'fakeproofaccount',container:'fake-container',resourceGroup:'fake-proof-rg',runId:'fake-run',workspaceId:'fake-workspace',permissions:'racwl',minutes:30,receiverMaxMinutes:60,deliveryPhase:'bootstrap',receiverUid:10001,sharedGid:10001,controlDir:'/run/control',leaseDir:'/run/lease',controlMountPath:'/run/control',leaseMountPath:'/run/lease',accountCreatedAfter:'2026-01-01T00:00:00Z',accountCreatedBefore:'2026-01-01T00:01:00Z',kubectlBridgePath:bridgePath,sharedBrokerDir:'/fake/shared',kubectlPath:'/fake/kubectl',kubectlSha256:'b'.repeat(64),nodePath:'/fake/node',nodeSha256:'c'.repeat(64),envelopePath:'/fake/envelope.ts',kube:{server:'https://fake.example.invalid/',caData:Buffer.from('fake-public-ca'.repeat(20)).toString('base64'),context:'fake-proof',namespace:'fake-namespace',pod:'fake-pod',receiver:'receiver',podUid:uid(4),namespaceUid:uid(5),clusterUid:uid(6),podSpecSha256:'d'.repeat(64),syntheticSecretRefs:[],syntheticSecretVolumes:[],initImageIds:{},imageIds:{receiver:digest,app:digest}}};
  const sec = {runAsUser:10001,runAsGroup:10001,runAsNonRoot:true,readOnlyRootFilesystem:true,allowPrivilegeEscalation:false,capabilities:{drop:['ALL']}};
  const pod = {metadata:{name:p.kube.pod,namespace:p.kube.namespace,uid:p.kube.podUid,labels:{'agentrelay.com/proof-run':p.runId,'agentrelay.com/proof-workspace':p.workspaceId}},spec:{automountServiceAccountToken:false,containers:[{name:'receiver',image:'fake.invalid/receiver@'+digest,command:['node','/app/receiver.mjs'],args:['serve',p.controlDir,p.leaseDir,'$(POD_UID)',p.subscriptionId,p.account,p.container,p.permissions,String(p.receiverMaxMinutes)],env:[{name:'POD_UID',valueFrom:{fieldRef:{fieldPath:'metadata.uid'}}}],securityContext:sec,volumeMounts:[{name:'control',mountPath:p.controlDir},{name:'lease',mountPath:p.leaseDir}]},{name:'app',image:'fake.invalid/app@'+digest,securityContext:{...sec,runAsUser:10002},volumeMounts:[{name:'lease',mountPath:'/run/lease',readOnly:true}]}],volumes:[{name:'control',emptyDir:{medium:'Memory'}},{name:'lease',emptyDir:{medium:'Memory'}}]},status:{containerStatuses:['receiver','app'].map(name => ({name,ready:true,imageID:'containerd://'+digest,state:{running:{}}}))}};
  p.kube.podSpecSha256 = hash(canonical(pod.spec));
  function token(aud,extra={}) { return [Buffer.from('{}').toString('base64url'),Buffer.from(JSON.stringify({tid:p.tenantId,oid:p.issuerOid,aud,iss:`https://sts.windows.net/${p.tenantId}/`,exp:now/1000+3600,nbf:now/1000-60,...extra})).toString('base64url'),'syntheticSignature'].join('.'); }
  const input = {armBearer:token('https://management.azure.com/'),storageBearer:token('https://storage.azure.com/'),kubeBearer:'syntheticKubeBearerFixtureOnly'};
  const group={id:`/subscriptions/${p.subscriptionId}/resourceGroups/${p.resourceGroup}`,tags:{runId:p.runId}};
  const account={id:accountPath(p),name:p.account,tags:{runId:p.runId},kind:'StorageV2',properties:{creationTime:'2026-01-01T00:00:30Z',provisioningState:'Succeeded',isHnsEnabled:false}};
  const container={id:`${accountPath(p)}/blobServices/default/containers/${p.container}`,properties:{publicAccess:'None'}};
  return {p,pod,input,token,group,account,container};
}
function xml(p,start,expiry,extra={}) { return '<UserDelegationKey>'+Object.entries({SignedOid:p.issuerOid,SignedTid:p.tenantId,SignedStart:start,SignedExpiry:expiry,SignedService:'b',SignedVersion:'2023-11-03',Value:Buffer.alloc(32,7).toString('base64'),...extra}).map(([k,v])=>`<${k}>${v}</${k}>`).join('')+'</UserDelegationKey>'; }

test('fixed scope, permission, bounded lifetime and exact public identity plan',()=>{
  const {p}=fixture(); assert.equal(validatePlan(p),p);
  for (const change of [{minutes:14},{minutes:60},{permissions:'racwdl'},{account:'other.example.invalid'},{container:'bad--container'},{subscriptionId:'not-id'}]) assert.throws(()=>validatePlan({...p,...change}));
  for (const server of ['http://fake.invalid/','https://user:pass@fake.invalid/','https://fake.invalid/?token=x']) assert.throws(()=>validatePlan({...p,kube:{...p.kube,server}}));
});
test('both actual cloud bearers constrained to same expected issuer, tenant, audiences and valid lifetime',()=>{
  const {p,input,token}=fixture(); validateInputs(p,input,now);
  for (const extra of [{oid:uid(9)},{tid:uid(9)},{aud:'https://graph.microsoft.com/'},{exp:now/1000+30},{nbf:now/1000+60},{iss:'https://fake.invalid/'}]) assert.throws(()=>validateInputs(p,{...input,storageBearer:token('https://storage.azure.com/',extra)},now));
  assert.throws(()=>validateInputs(p,{...input,armBearer:input.storageBearer},now));
  assert.throws(()=>validateInputs(p,{...input,parentKey:'not-accepted'},now));
});
test('pod identity, exact admitted spec, images, isolation and namespace labels are checked',()=>{
  const {p,pod}=fixture(); checkPod(p,pod);
  checkNamespace(p,{metadata:{uid:p.kube.namespaceUid,labels:pod.metadata.labels}});
  for (const mutate of [x=>x.metadata.uid=uid(8),x=>x.metadata.labels['agentrelay.com/proof-workspace']='other',x=>x.status.containerStatuses[0].imageID='containerd://sha256:'+'f'.repeat(64),x=>x.status.containerStatuses[0].ready=false,x=>x.spec.containers[1].volumeMounts.push({name:'control',mountPath:'/stolen'}),x=>x.spec.automountServiceAccountToken=true,x=>x.spec.containers[0].env.push({name:'NODE_OPTIONS',value:'--inspect'})]) {
    const v=clone(pod); mutate(v); const q=clone(p); q.kube.podSpecSha256=hash(canonical(v.spec)); assert.throws(()=>checkPod(q,v));
  }
});
test('only completed immutable nonrestartable init may initialize private tmpfs',()=>{
  const {p,pod}=fixture(); pod.spec.initContainers=[{name:'init-fs',image:'fake.invalid/init@sha256:'+'f'.repeat(64)}]; p.kube.initImageIds={'init-fs':digest}; pod.status.initContainerStatuses=[{name:'init-fs',imageID:'containerd://'+digest,state:{terminated:{exitCode:0}}}]; p.kube.podSpecSha256=hash(canonical(pod.spec)); checkPod(p,pod);
  pod.spec.initContainers[0].restartPolicy='Always'; p.kube.podSpecSha256=hash(canonical(pod.spec)); assert.throws(()=>checkPod(p,pod));
});
test('fresh ARM account and container belong to exact owned run, never caller supplied endpoints',()=>{
  const {p,group,account,container}=fixture(); checkArm(p,group,account,container);
  for (const mutate of [x=>x.tags.runId='other',x=>x.id+='/other',x=>x.properties.creationTime='2025-01-01',x=>x.properties.isHnsEnabled=true]) { const v=clone(account); mutate(v); assert.throws(()=>checkArm(p,group,v,container)); }
  assert.throws(()=>checkArm(p,{...group,tags:{}},account,container));
  assert.throws(()=>checkArm(p,{...group,tags:{runId:'wrong-run'}},account,container));
  assert.throws(()=>checkArm(p,group,{...account,tags:{}},container));
  assert.throws(()=>checkArm(p,group,account,{...container,properties:{publicAccess:'Blob'}}));
  assert.throws(()=>checkArm(p,group,account,{...container,properties:{publicAccess:'None',hasLegalHold:true}}));
});
test('delegation key parser rejects duplicate, injected, wrong identity or widened key lifetime',()=>{
  const {p}=fixture(), s='2026-01-01T00:01:30Z',e='2026-01-01T00:32:00Z'; const good=xml(p,s,e); parseKey(good,p,s,e);
  for (const bad of [good.replace('</UserDelegationKey>','<Value>duplicate</Value></UserDelegationKey>'),good+'<evil/>','<!DOCTYPE evil>'+good,good.replace('<SignedOid>','<SignedOid>&xx;'),xml(p,s,e,{SignedOid:uid(8)}),xml(p,s,e,{SignedExpiry:'2026-01-01T01:32:00Z'}),xml(p,s,e,{SignedVersion:'2025-01-05'}),xml(p,s,e,{Value:'not-base64'})]) assert.throws(()=>parseKey(bad,p,s,e));
});
test('delegation key parser accepts exactly one initial Azure XML BOM',()=>{
  const {p}=fixture(),s='2026-01-01T00:01:30Z',e='2026-01-01T00:32:00Z',good=xml(p,s,e);
  for(const body of [good,'<?xml version="1.0" encoding="utf-8"?>'+good])assert.deepEqual(parseKey('\uFEFF'+body,p,s,e),parseKey(body,p,s,e));
});
test('delegation key parser rejects double or interior BOMs and never trims arbitrary content',()=>{
  const {p}=fixture(),s='2026-01-01T00:01:30Z',e='2026-01-01T00:32:00Z',good=xml(p,s,e);
  for(const bad of ['\uFEFF\uFEFF'+good,good.replace('</SignedOid>','</SignedOid>\uFEFF'),good.replace('<Value>','<Value>\uFEFF'),' '+good,'\uFEFF '+good,good+'\uFEFF'])assert.throws(()=>parseKey(bad,p,s,e));
});
test('initial BOM preserves complete field, identity, expiry and XML refusal checks',()=>{
  const {p}=fixture(),s='2026-01-01T00:01:30Z',e='2026-01-01T00:32:00Z',good=xml(p,s,e);
  for(const bad of [good.replace('<UserDelegationKey>','<UserDelegationKey xmlns="urn:fake">'),good.replace('<SignedOid>','<SignedOid>&amp;'),xml(p,s,e,{Unknown:'fake'}),xml(p,s,e,{SignedOid:uid(8)}),xml(p,s,e,{SignedExpiry:'2026-01-01T01:32:00Z'}),xml(p,s,e,{Value:'not-base64'})])assert.throws(()=>parseKey('\uFEFF'+bad,p,s,e));
});
async function flow(mutate={}) {
  const f=fixture(), events=[],control=[],calls=[]; let captured;
  const kube={verify:async()=>{events.push('verify'); if(mutate.podChange&&events.filter(x=>x==='verify').length===2)throw Error('changed');},control:async frame=>{control.push(frame); events.push(frame.op); if(frame.op==='prepare')return {uid:f.p.kube.podUid,publicKey:'fixturePublic',...(mutate.oldReceiver?{}:{deadline:frame.deadline})}; if(frame.op==='bind')return {bound:!mutate.bindRefused}; return {accepted:true};}};
  const request=async (url,method,bearer,body)=>{calls.push({url,method}); assert.ok(bearer===f.input.armBearer||bearer===f.input.storageBearer); if(method==='GET') { const data=url.includes('/containers/')?f.container:url.includes('/storageAccounts/')?f.account:f.group; return {status:mutate.armStatus??200,body:JSON.stringify(data)}; } assert.match(url,/^https:\/\/fakeproofaccount\.blob\.core\.windows\.net\/\?restype=service&comp=userdelegationkey$/); const [,s,e]=body.match(/<Start>([^<]+)<\/Start><Expiry>([^<]+)<\/Expiry>/); return {status:mutate.keyStatus??200,body:(mutate.keyBom?'\uFEFF':'')+xml(f.p,s,e,mutate.keyFields)}; };
  const envelope={isPublicKey:v=>v==='fixturePublic',seal:(plaintext,publicKey,id)=>{captured=JSON.parse(plaintext); return {synthetic:true};}};
  const receipt=await deliver(f.p,f.input,{now:()=>now,kube,request,envelope,signer:{signContainerSas:()=> 'synthetic-sas-not-a-live-signature'}});
  return {receipt,events,control,calls,captured,...f};
}
test('Root-direct uses actual owned ARM200 and Storage200, binds challenge, encrypts then verifies pod after delivery',async()=>{
  const r=await flow(); assert.deepEqual(r.events,['verify','prepare','verify','bind','verify','deliver','verify']); assert.equal(r.calls.length,4); assert.equal(r.receipt.customerRelayBrokerActivated,false);
  assert.equal(r.captured.account,r.p.account); assert.equal(r.captured.container,r.p.container); assert.equal(r.receipt.accepted,true);
  const output=JSON.stringify(r.receipt); assert.ok(!output.includes('sasToken')&&!output.includes('Bearer')&&!output.includes('syntheticSignature'));
  assert.equal(r.control[2].requestId,r.control[1].requestId);
});
test('Root-direct delivery accepts one BOM without changing request or receiver sequencing',async()=>{const r=await flow({keyBom:true});assert.equal(r.receipt.accepted,true);assert.equal(r.calls.length,4);assert.deepEqual(r.events,['verify','prepare','verify','bind','verify','deliver','verify']);});
for (const [label,mutation] of Object.entries({ARM403:{armStatus:403},Storage403:{keyStatus:403},WrongIssuer:{keyFields:{SignedOid:uid(8)}},PodChanged:{podChange:true},BindRefused:{bindRefused:true},OldReceiver:{oldReceiver:true}})) test(`delivery refuses ${label}`,async()=>{await assert.rejects(flow(mutation));});
test('kubectl receives kubeconfig only through reopenable anonymous descriptor, control envelope through stdin',async()=>{
  // Real local process/FD test with synthetic tokens, no Kubernetes/cloud endpoint.
  const {mkdtempSync,writeFileSync,chmodSync,rmSync,readFileSync}=await import('node:fs'); const {homedir}=await import('node:os');
  const dir=mkdtempSync((await import('node:fs')).realpathSync(homedir())+'/.proof-fd-');
  try {
    const path=dir+'/fake-kubectl';
    writeFileSync(path,'#!/usr/bin/env python3\nimport os,sys,json\npath=next(a.split("=",1)[1] for a in sys.argv if a.startswith("--kubeconfig=")); c=json.load(open(path)); f=json.load(sys.stdin)\nif sys.platform.startswith("linux"):\n import fcntl\n seals=fcntl.F_SEAL_WRITE|fcntl.F_SEAL_SHRINK|fcntl.F_SEAL_GROW|fcntl.F_SEAL_SEAL\n assert fcntl.fcntl(int(path.rsplit("/",1)[1]),fcntl.F_GET_SEALS)&seals==seals\nassert os.environ.get("KUBE_TOKEN") is None\nassert not any("syntheticKube" in a for a in sys.argv)\nassert c["users"][0]["user"]["token"] == "syntheticKubeBearerFixtureOnly"\nassert f["op"] == "deliver"\nprint(json.dumps({"accepted": True}))\n'); chmodSync(path,0o700);
    const {p,input}=fixture(); p.kubectlPath=path;p.kubectlSha256=hash(readFileSync(path));
    // tmpdir often contains symlink parents on macOS; resolve the real protected directory.
    p.kubectlPath=(await import('node:fs')).realpathSync(path);
    const k=new Kubectl(p,input.kubeBearer); assert.deepEqual(await k.call(['exec'],{op:'deliver',envelope:{synthetic:true}}),{accepted:true});
  } finally {rmSync(dir,{recursive:true,force:true});}
});

test('native receiver sidecar is admitted only as the exact running ready pinned receiver; other init remains terminated',()=>{
  const {p,pod}=fixture();
  const receiver=pod.spec.containers.shift(); receiver.restartPolicy='Always'; pod.spec.initContainers=[receiver];
  pod.status.initContainerStatuses=[pod.status.containerStatuses.shift()]; delete p.kube.imageIds.receiver; p.kube.initImageIds.receiver=digest;
  p.kube.podSpecSha256=hash(canonical(pod.spec)); checkPod(p,pod);
  pod.status.initContainerStatuses[0].ready=false; assert.throws(()=>checkPod(p,pod));
  pod.status.initContainerStatuses[0].ready=true; pod.status.initContainerStatuses[0].state={terminated:{exitCode:0}}; assert.throws(()=>checkPod(p,pod));
});

test('bootstrap can deliver before consumer ready, but runtime image identity is mandatory and renewal requires readiness',()=>{
  const {p,pod}=fixture();pod.status.containerStatuses[1].ready=false;checkPod(p,pod);
  const renewal={...p,deliveryPhase:'renewal'};assert.throws(()=>checkPod(renewal,pod));
  delete pod.status.containerStatuses[1].imageID;assert.throws(()=>checkPod(p,pod));
});
test('receiver maximum lease arg is independent of strictly shorter issued SAS lifetime',()=>{
  const {p,pod}=fixture();assert.equal(p.receiverMaxMinutes,60);assert.equal(p.minutes,30);validatePlan(p);checkPod(p,pod);
  assert.throws(()=>validatePlan({...p,receiverMaxMinutes:29}));
  pod.spec.containers[0].args[pod.spec.containers[0].args.length-1]='30';p.kube.podSpecSha256=hash(canonical(pod.spec));assert.throws(()=>checkPod(p,pod));
});

test('bootstrap accepts observed exact-image CrashLoopBackOff consumer; renewal refuses it',()=>{
  const {p,pod}=fixture();pod.status.containerStatuses[1].state={waiting:{reason:'CrashLoopBackOff'}};pod.status.containerStatuses[1].ready=false;checkPod(p,pod);
  assert.throws(()=>checkPod({...p,deliveryPhase:'renewal'},pod));
  pod.status.containerStatuses[1].state={waiting:{reason:'ContainerCreating'}};assert.throws(()=>checkPod(p,pod));
});
test('only exact operator-declared synthetic env refs allowed; cloud credential refs and drift denied',()=>{
  const {p,pod}=fixture();const ref={container:'app',env:'DATABASE_URL',secretName:'fake-synthetic-db',key:'url',purpose:'synthetic-database'};p.kube.syntheticSecretRefs=[ref];pod.spec.containers[1].env=[{name:'DATABASE_URL',valueFrom:{secretKeyRef:{name:ref.secretName,key:ref.key}}}];p.kube.podSpecSha256=hash(canonical(pod.spec));validatePlan(p);checkPod(p,pod);
  assert.throws(()=>checkPod({...p,kube:{...p.kube,syntheticSecretRefs:[]}},pod));
  assert.throws(()=>validatePlan({...p,kube:{...p.kube,syntheticSecretRefs:[{...ref,env:'AZURE_STORAGE_KEY'}]}}));
  pod.spec.containers[1].env[0].valueFrom.secretKeyRef.name='foreign';p.kube.podSpecSha256=hash(canonical(pod.spec));assert.throws(()=>checkPod(p,pod));
});

test('actual private socket subdirectories bind distinct tmpfs mount roots with no alias',()=>{
 const {p,pod}=fixture();p.controlMountPath='/ctl';p.leaseMountPath='/lease';p.controlDir='/ctl/socket';p.leaseDir='/lease/socket';const c=pod.spec.containers[0];c.volumeMounts[0].mountPath='/ctl';c.volumeMounts[1].mountPath='/lease';c.args[1]=p.controlDir;c.args[2]=p.leaseDir;p.kube.podSpecSha256=hash(canonical(pod.spec));validatePlan(p);checkPod(p,pod);
 assert.throws(()=>validatePlan({...p,controlDir:'/ctl-not-owned/socket'}));
 assert.throws(()=>validatePlan({...p,leaseMountPath:'/ctl/shared',leaseDir:'/ctl/shared/socket'}));
});
test('exact synthetic keyring volume allowed read-only to its consumer; receiver/cloud/unbounded/drift refs refused',()=>{
 const {p,pod}=fixture();const ref={container:'app',volumeName:'summary-keys',secretName:'fake-app-secrets',key:'SUMMARY_MASTER_KEYS',path:'summary-master-keys',mountPath:'/run/app-secrets',purpose:'synthetic-keyring'};p.kube.syntheticSecretVolumes=[ref];pod.spec.volumes.push({name:ref.volumeName,secret:{secretName:ref.secretName,items:[{key:ref.key,path:ref.path}]}});pod.spec.containers[1].volumeMounts.push({name:ref.volumeName,mountPath:ref.mountPath,readOnly:true});p.kube.podSpecSha256=hash(canonical(pod.spec));validatePlan(p);checkPod(p,pod);
 assert.throws(()=>checkPod({...p,kube:{...p.kube,syntheticSecretVolumes:[]}},pod));
 assert.throws(()=>validatePlan({...p,kube:{...p.kube,syntheticSecretVolumes:[{...ref,key:'AZURE_STORAGE_KEY'}]}}));
 pod.spec.containers[1].volumeMounts.at(-1).readOnly=false;p.kube.podSpecSha256=hash(canonical(pod.spec));assert.throws(()=>checkPod(p,pod));
});

test('inline cloud parent and SAS environment inputs are refused independently of admitted spec hash',()=>{
 for(const name of ['AZURE_STORAGE_KEY','LOCKER_AZURE_ACCOUNT_KEY','LOCKER_AZURE_SAS_TOKEN','AWS_SECRET_ACCESS_KEY']) {
  const {p,pod}=fixture();pod.spec.containers[1].env=[{name,value:'synthetic-rejected'}];p.kube.podSpecSha256=hash(canonical(pod.spec));assert.throws(()=>checkPod(p,pod));
 }
});

const actualKubectl=process.env.PROOF_KUBECTL_BINARY ?? ['/usr/local/bin/kubectl','/usr/bin/kubectl'].find(existsSync);
test('real kubectl reopens memory-only kubeconfig by pathname on this platform without network',{skip:!actualKubectl},async()=>{
 const fs=await import('node:fs'),{homedir}=await import('node:os');const dir=fs.mkdtempSync(fs.realpathSync(homedir())+'/.proof-real-kube-');
 try{const path=dir+'/kubectl';fs.copyFileSync(fs.realpathSync(actualKubectl),path);fs.chmodSync(path,0o700);const {p,input}=fixture();p.kubectlPath=path;p.kubectlSha256=hash(fs.readFileSync(path));const r=await new Kubectl(p,input.kubeBearer).call(['config','view','-o','json']);assert.equal(r['current-context'],p.kube.context);assert.equal(r.users[0].user.token,'REDACTED');}
 finally{fs.rmSync(dir,{recursive:true,force:true});}
});
test('remaining monotonic budget propagates through each verification and aborts despite wall clock rollback',async()=>{
 const {p,input}=fixture();let monotonic=0,wall=now,prepares=0;const kube={verify:async budget=>{assert.equal(budget.remaining(),90000);monotonic=90001;wall-=120000;},control:async()=>{prepares++;}};
 await assert.rejects(deliver(p,input,{now:()=>wall,monotonic:()=>monotonic,kube,envelope:{},signer:{}}));assert.equal(prepares,0);
});
test('actual bridge abort is bounded by remaining handoff budget',async()=>{
 const fs=await import('node:fs'),{homedir}=await import('node:os');const dir=fs.mkdtempSync(fs.realpathSync(homedir())+'/.proof-timeout-');
 try{const path=dir+'/wait';fs.writeFileSync(path,'#!/usr/bin/env python3\nimport time\ntime.sleep(30)\n');fs.chmodSync(path,0o700);const {p,input}=fixture();p.kubectlPath=path;p.kubectlSha256=hash(fs.readFileSync(path));const start=Date.now();await assert.rejects(new Kubectl(p,input.kubeBearer).call(['config','view'],undefined,{remaining:()=>100}));assert.ok(Date.now()-start<2000);}
 finally{fs.rmSync(dir,{recursive:true,force:true});}
});

test('actual Kubectl.call ignores hostile cwd json/resource/sitecustomize modules',async()=>{
 const fs=await import('node:fs'),{homedir}=await import('node:os');const dir=fs.mkdtempSync(fs.realpathSync(homedir())+'/.proof-hostile-cwd-'),cwd=process.cwd();
 try{
  const marker=dir+'/loaded-marker';
  for(const name of ['json','resource','sitecustomize'])fs.writeFileSync(dir+'/'+name+'.py',`open(${JSON.stringify(marker)},'w').write('loaded')\nraise RuntimeError('hostile stdlib module loaded')\n`);
  const executable=dir+'/fake-kubectl';fs.writeFileSync(executable,'#!/usr/bin/python3 -I\nimport json,sys\np=next(a.split("=",1)[1] for a in sys.argv if a.startswith("--kubeconfig="));c=json.load(open(p));f=json.load(sys.stdin);assert c["users"][0]["user"]["token"]=="syntheticKubeBearerFixtureOnly";assert f["op"]=="deliver";print(json.dumps({"accepted":True}))\n');fs.chmodSync(executable,0o700);
  const {p,input}=fixture();p.kubectlPath=executable;p.kubectlSha256=hash(fs.readFileSync(executable));process.chdir(dir);
  assert.deepEqual(await new Kubectl(p,input.kubeBearer).call(['exec'],{op:'deliver',envelope:{synthetic:true}}),{accepted:true});assert.equal(fs.existsSync(marker),false);
 }finally{process.chdir(cwd);fs.rmSync(dir,{recursive:true,force:true});}
});
test('isolated launcher ignores hostile cwd and PYTHONPATH before reading plan',async()=>{
 const fs=await import('node:fs'),{homedir}=await import('node:os');const dir=fs.mkdtempSync(fs.realpathSync(homedir())+'/.proof-isolated-launch-');
 try{
  const marker=dir+'/loaded-marker';for(const name of ['json','resource','sitecustomize'])fs.writeFileSync(dir+'/'+name+'.py',`open(${JSON.stringify(marker)},'w').write('loaded')\nraise RuntimeError('hostile import')\n`);
  const {p}=fixture();p.nodePath=fs.realpathSync(process.execPath);p.nodeSha256=hash(fs.readFileSync(p.nodePath));const plan=dir+'/plan.json';fs.writeFileSync(plan,JSON.stringify(p),{mode:0o600});
  const r=spawnSync('/usr/bin/python3',['-I','-S',fileURLToPath(new URL('./launch.py',import.meta.url)),'--plan',plan],{cwd:dir,env:{PATH:'/usr/bin:/bin',PYTHONPATH:dir},encoding:'utf8',timeout:5000});assert.equal(r.status,0,r.stderr);assert.equal(JSON.parse(r.stdout).mode,'plan-only');assert.equal(fs.existsSync(marker),false);
  for(const incomplete of [['-S'],['-I']]){const refused=spawnSync('/usr/bin/python3',[...incomplete,fileURLToPath(new URL('./launch.py',import.meta.url)),'--plan',plan],{cwd:dir,env:{PATH:'/usr/bin:/bin',PYTHONPATH:dir},encoding:'utf8',timeout:5000});assert.equal(refused.status,1);assert.equal(refused.stderr.trim(),'proof delivery refused');assert.equal(fs.existsSync(marker),false);}
 }finally{fs.rmSync(dir,{recursive:true,force:true});}
});

for (const nativeSidecar of [false,true]) test(`bare containerd digest preserves exact runtime identity for ${nativeSidecar?'init':'regular'} receiver`,()=>{
  const {p,pod}=fixture();
  for(const status of pod.status.containerStatuses) status.imageID=digest;
  if(nativeSidecar){
    const receiver=pod.spec.containers.shift();receiver.restartPolicy='Always';pod.spec.initContainers=[receiver];
    pod.status.initContainerStatuses=[pod.status.containerStatuses.shift()];delete p.kube.imageIds.receiver;p.kube.initImageIds.receiver=digest;
    p.kube.podSpecSha256=hash(canonical(pod.spec));
  }
  checkPod(p,pod);
  const status=nativeSidecar?pod.status.initContainerStatuses[0]:pod.status.containerStatuses[0];
  for(const invalid of ['sha256:'+'f'.repeat(64),'prefix'+digest,' '+digest,digest+' ',digest+'suffix','sha256:'+'a'.repeat(63),'sha256:'+'a'.repeat(65),'sha256:'+'A'.repeat(64),'sha512:'+'a'.repeat(64)]){
    status.imageID=invalid;assert.throws(()=>checkPod(p,pod),invalid);
  }
});
