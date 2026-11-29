import assert from 'node:assert/strict';
import {test} from 'node:test';
import {spawn, spawnSync} from 'node:child_process';
import {once} from 'node:events';
import {mkdtempSync,mkdirSync,readdirSync,rmSync} from 'node:fs';
import {join} from 'node:path';
import {fileURLToPath} from 'node:url';
import http from 'node:http';
import {setTimeout as delay} from 'node:timers/promises';
import {seal} from './envelope.ts';

test('private stdin, scope refusal, atomic renewal, expiry and cold restart', async t => {
  const base = mkdtempSync('/dev/shm/sas-fixture-');
  const ctl = join(base,'control'), app = join(base,'app');
  mkdirSync(ctl,{mode:0o700}); mkdirSync(app,{mode:0o750});
  const file = fileURLToPath(new URL('./receiver.mjs',import.meta.url));
  let proc, exited, log = '';
  t.after(async () => { if (proc && proc.exitCode === null && !proc.signalCode) {proc.kill(); await exited;} rmSync(base,{recursive:true,force:true}); });
  const uid = 'pod-fixture';
  function submit(frame, success=true) {
    const p = spawnSync(process.execPath,[file,'submit',ctl],{env:{},input:JSON.stringify(frame),encoding:'utf8'});
    log += p.stdout + p.stderr;
    assert.equal(p.status,success?0:1);
    if (success) return JSON.parse(p.stdout);
  }
  function get() {
    return new Promise((ok,fail) => http.get({socketPath:join(app,'lease.sock'),path:'/lease'},res => {
      let data=''; res.on('data',s=>data+=s); res.on('end',()=>ok([res.statusCode,data && JSON.parse(data)]));
    }).on('error',fail));
  }
  async function start() {
    proc=spawn(process.execPath,[file,'serve',ctl,app,uid,'sub','testacct','container','r','15'],{env:{},stdio:['ignore','pipe','pipe']});
    exited=once(proc,'exit');
    for(const stream of [proc.stdout,proc.stderr]) stream.on('data',s=>log+=s);
    for(let n=0;n<100;n++) {try {if((await get())[0]===403)return;}catch{} await delay(20);}
    assert.fail('receiver did not start');
  }
  let counter=0;
  function delivery(label,lifetime,override={},deadline) {
    const {publicKey}=submit({op:'prepare',uid,...(deadline?{deadline}:{})});
    const requestId='req-'+(++counter);
    submit({op:'bind',uid,publicKey,requestId});
    const expiration=new Date(Date.now()+lifetime).toISOString();
    const start=new Date(Date.now()-60000).toISOString();
    const sasToken=new URLSearchParams({sp:'r',st:start,se:expiration,spr:'https',sv:'2023-11-03',sr:'c',
      skoid:'fixture',sktid:'fixture',skt:start,ske:expiration,sks:'b',skv:'fixture',sig:label}).toString();
    const envelope=seal(JSON.stringify({provider:'azure',account:'testacct',container:'container',
      subscriptionId:'sub',permissions:'r',sasToken,expiration,...override}),publicKey,requestId);
    return {op:'deliver',uid,publicKey,requestId,envelope};
  }
  await start();
  const deadline=Date.now()+300;
  const late=delivery('synthetic-private-expired-handoff',5000,{},deadline);
  await delay(Math.max(0,deadline-Date.now())+30);
  submit(late,false); assert.equal((await get())[0],403);
  const first=delivery('synthetic-private-first',8000);
  submit({...first,uid:'another-pod'},false);
  submit({...first,requestId:'other'},false);
  submit(first); submit(first,false);
  const original = await get();
  assert.equal(original[0],200);
  assert.match(original[1].sas,/synthetic-private-first/);
  for(const override of [{account:'otheracct'},{container:'other'},{permissions:'racwl'}]) {
    submit(delivery('synthetic-private-rejected',5000,override),false);
    assert.deepEqual(await get(), original);
  }
  submit(delivery('synthetic-private-earlier',1000),false);
  assert.deepEqual(await get(), original);
  const second=delivery('synthetic-private-renewal',10000);
  submit(second);
  const renewed=(await get())[1];
  assert.match(renewed.sas,/synthetic-private-renewal/);
  await delay(Math.max(0,Date.parse(renewed.expiresAt)-Date.now())+50);
  assert.equal((await get())[0],403);
  const prior=delivery('synthetic-private-restart',15000);
  submit(prior);
  proc.kill('SIGKILL'); await exited; await start();
  submit(prior,false); assert.equal((await get())[0],403);
  submit(delivery('synthetic-private-fresh',15000));
  assert.match((await get())[1].sas,/synthetic-private-fresh/);
  assert.deepEqual(readdirSync(ctl),['control.sock']);
  assert.deepEqual(readdirSync(app),['lease.sock']);
  assert.ok(!log.includes('synthetic-private'));
});

test('deadline is rechecked after actual canonical decryption before installing a lease', async t => {
  const base=mkdtempSync('/dev/shm/sas-deadline-'),ctl=join(base,'ctl'),app=join(base,'app');
  mkdirSync(ctl,{mode:0o700});mkdirSync(app,{mode:0o750});
  const file=fileURLToPath(new URL('./receiver.mjs',import.meta.url));
  // Test-only instrumentation wraps the real cipher and delays its already
  // authenticated final result. No production source or crypto is substituted.
  const preload=`import crypto from 'node:crypto';import {syncBuiltinESMExports} from 'node:module';import {performance} from 'node:perf_hooks';const original=crypto.createDecipheriv;crypto.createDecipheriv=(...args)=>{const d=original(...args),final=d.final.bind(d);d.final=(...a)=>{const out=final(...a);process.stderr.write('test_decrypt_completed\\n');const until=performance.now()+900;while(performance.now()<until){}return out;};return d;};syncBuiltinESMExports();`;
  let log='';const proc=spawn(process.execPath,['--import','data:text/javascript;base64,'+Buffer.from(preload).toString('base64'),file,'serve',ctl,app,'pod-deadline','sub','testacct','container','r','15'],{env:{},stdio:['ignore','pipe','pipe']});const exited=once(proc,'exit');
  for(const s of [proc.stdout,proc.stderr])s.on('data',x=>log+=x);
  t.after(async()=>{proc.kill('SIGKILL');await exited;rmSync(base,{recursive:true,force:true});});
  const get=()=>new Promise((ok,fail)=>http.get({socketPath:join(app,'lease.sock'),path:'/lease'},r=>{r.resume();r.on('end',()=>ok(r.statusCode));}).on('error',fail));
  for(let n=0;n<100;n++){try{if(await get()===403)break;}catch{}await delay(20);}
  const submit=frame=>spawnSync(process.execPath,[file,'submit',ctl],{env:{},input:JSON.stringify(frame),encoding:'utf8'});
  const deadline=Date.now()+600;
  const prepared=submit({op:'prepare',uid:'pod-deadline',deadline});assert.equal(prepared.status,0);const {publicKey,deadline:echo}=JSON.parse(prepared.stdout);assert.equal(echo,deadline);
  const requestId='deadline-final';assert.equal(submit({op:'bind',uid:'pod-deadline',publicKey,requestId}).status,0);
  const expiration=new Date(Date.now()+5000).toISOString(),start=new Date(Date.now()-60000).toISOString();
  const sasToken=new URLSearchParams({sp:'r',st:start,se:expiration,spr:'https',sv:'2023-11-03',sr:'c',skoid:'fake',sktid:'fake',skt:start,ske:expiration,sks:'b',skv:'fake',sig:'synthetic-private-never-installed'}).toString();
  const envelope=seal(JSON.stringify({provider:'azure',subscriptionId:'sub',account:'testacct',container:'container',permissions:'r',sasToken,expiration}),publicKey,requestId);
  const delivered=submit({op:'deliver',uid:'pod-deadline',publicKey,requestId,envelope});assert.equal(delivered.status,1);assert.equal(await get(),403);
  await delay(10);assert.match(log,/test_decrypt_completed/);assert.ok(!log.includes('synthetic-private'));
});
