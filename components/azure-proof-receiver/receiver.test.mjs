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
  function delivery(label,lifetime,override={}) {
    const {publicKey}=submit({op:'prepare',uid});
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
