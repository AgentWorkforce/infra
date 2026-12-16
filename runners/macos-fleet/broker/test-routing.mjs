import assert from "node:assert/strict";
import { createHash, generateKeyPairSync } from "node:crypto";
import broker from "./worker.js";
const hash = k => createHash("sha256").update(k).digest("hex");
const env = {
  GITHUB_APP_PRIVATE_KEY: generateKeyPairSync("rsa", {modulusLength:2048}).privateKey.export({type:"pkcs8",format:"pem"}),
  MACHINE_KEYS: JSON.stringify({[hash("legacy")]:{repo:"AgentWorkforce/relay",installation_id:123,name:"legacy"}}),
  LINUYC_CORE_SHA256:hash("core"), LINUYC_INFRA_SHA256:hash("infra"),
  LINUYC_RELAY_SHA256:hash("lin"), FINN_RELAY_SHA256:hash("finn"),
  SF_RELAY_SHA256:hash("sf"), DOGPATCH_CLOUD_SHA256:hash("dp")
};
const calls = [];
globalThis.fetch = async (url, init) => {
  if (init.method === "GET") {
    assert.match(url, /^https:\/\/api[.]github[.]com\/repos\/AgentWorkforce\/(relay-app|cloud|relay|infra)\/installation$/);
    return Response.json({id:456});
  }
  calls.push([url,JSON.parse(init.body)]);
  return Response.json({token:"fixture",encoded_jit_config:"fixture"});
};
const request = (key,slot) => broker.fetch(new Request("https://example.org/mint",{
  method:"POST", headers:{authorization:"Bearer "+key}, body:JSON.stringify({slot,repo:"ignored"})
}), env);
for (const [k,s] of [["dp","a"],["sf","cloud"],["unknown","a"],["lin","mac"],["finn","linux"],["lin","cloud"],["core","infra"],["infra","core"]]) {
  assert.equal((await request(k,s)).status,403);
}
assert.equal(calls.length,0);
for (const [key,slot,repo,label] of [
  ["legacy","a","relay","fleet-macos-arm64"],
  ["sf","a","relay-app","sf-mini-relay"],
  ["core","core","relay","linuyc-relay-core"],
  ["infra","infra","infra","linuyc-infra"],
  ["lin","linux","relay-app","linuyc-relay"],
  ["finn","mac","relay-app","finn-mini-relay"],
  ["dp","cloud","cloud","dogpatch-mini-cloud"]
]) {
  assert.equal((await request(key,slot)).status,200);
  const [endpoint,scope]=calls.shift();
  assert.equal(endpoint,"https://api.github.com/app/installations/"+(key==="legacy"?123:456)+"/access_tokens");
  assert.deepEqual(scope.repositories,[repo]);
  const [url,body]=calls.shift();
  assert.equal(url,"https://api.github.com/repos/AgentWorkforce/"+repo+"/actions/runners/generate-jitconfig");
  assert.deepEqual(body.labels,[label]);
}

env.CLOUD_IDLE_READ_SHA256 = hash("reader");
const idle = key => broker.fetch(new Request("https://example.org/idle/cloud", {
  headers: {authorization:"Bearer "+key}
}), env);
assert.equal((await request("reader","cloud")).status,403);
assert.equal((await idle("dp")).status,403);
const row = {id:1001,name:"dogpatch-mini-cloud-test",status:"online",busy:false,labels:[{name:"dogpatch-mini-cloud"}]};
let registrations = [row];
globalThis.fetch = async (url, init) => {
  if (url.endsWith("/repos/AgentWorkforce/cloud/installation")) return Response.json({id:456});
  if (url.endsWith("/app/installations/456/access_tokens")) {
    assert.deepEqual(JSON.parse(init.body), {repositories:["cloud"], permissions:{administration:"read"}});
    return Response.json({token:"fixture"});
  }
  const page=Number(new URL(url).searchParams.get("page"));
  assert.equal(url,"https://api.github.com/repos/AgentWorkforce/cloud/actions/runners?per_page=100&page="+page);
  return Response.json({runners:registrations.slice((page-1)*100,page*100),total_count:registrations.length});
};
assert.equal(await (await idle("reader")).text(),"idle");
registrations=[...Array.from({length:100},(_,id)=>({...row,id,status:"offline"})),row];
assert.equal(await (await idle("reader")).text(),"idle");
for (registrations of [[],[row,row],[row,{...row,id:1002}],[{...row,busy:true}],[{...row,status:"offline"}],[{...row,name:"other"}]]) {
  assert.equal(await (await idle("reader")).text(),"unavailable");
}
globalThis.fetch = async () => { throw new Error("test outage"); };
assert.equal((await idle("reader")).status,503);

const access = key => broker.fetch(new Request("https://example.org/access/linuyc", {
  headers:{authorization:"Bearer "+key}
}), env);
assert.equal((await access("dp")).status,403);
assert.equal((await access("lin")).status,503);
globalThis.fetch = async (url,init) => {
  assert.equal(init.method,"GET");
  if (url.endsWith("/relay/installation")) return Response.json({id:456, permissions:{administration:"write"}});
  return Response.json({message:"Not Found"},{status:404});
};
assert.deepEqual(await (await access("lin")).json(),{relay:true,infra:false});

env.RELAY_IDLE_READ_SHA256 = hash("app-reader");
const appIdle = key => broker.fetch(new Request("https://example.org/idle/relay-app", {
  headers: {authorization:"Bearer " + key}
}),env);
assert.equal((await request("app-reader","linux")).status,403);
assert.equal((await idle("app-reader")).status,403);
for (const key of ["reader","dp","lin","sf"]) assert.equal((await appIdle(key)).status,403);
const linux = {id:1,name:"linuyc-linux-test",status:"online",busy:false,labels:[{name:"linuyc-relay"}]};
const mac = {id:2,name:"sf-mini-a-test",status:"online",busy:false,labels:[{name:"sf-mini-relay"}]};
let inventory = {total_count:2,runners:[linux,mac]};
globalThis.fetch = async (url, init) => {
  if (url.endsWith("/repos/AgentWorkforce/relay-app/installation")) return Response.json({id:456});
  if (url.endsWith("/app/installations/456/access_tokens")) {
    assert.deepEqual(JSON.parse(init.body), {repositories:["relay-app"], permissions:{administration:"read"}});
    return Response.json({token:"read-only"});
  }
  assert.equal(init.method,"GET");
  assert.equal(init.headers.authorization,"Bearer read-only");
  assert.equal(url,"https://api.github.com/repos/AgentWorkforce/relay-app/actions/runners?per_page=100");
  return Response.json(inventory);
};
assert.deepEqual(await (await appIdle("app-reader")).json(),{linux:"linuyc-relay",mac:"sf-mini-relay"});
for (const runs of [[{...linux,busy:true},{...mac,status:"offline"}],[linux,{...linux,id:2}],[{...linux,name:"other"},row]]) {
  inventory.runners=runs;
  assert.deepEqual(await (await appIdle("app-reader")).json(),{linux:"",mac:""});
}
inventory.total_count = 101;
assert.equal((await appIdle("app-reader")).status,503);
console.log("Relay App reader tests passed");
