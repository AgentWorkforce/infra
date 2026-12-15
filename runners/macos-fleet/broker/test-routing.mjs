import assert from "node:assert/strict";
import { createHash, generateKeyPairSync } from "node:crypto";
import broker from "./worker.js";
const hash = k => createHash("sha256").update(k).digest("hex");
const env = {
  GITHUB_APP_PRIVATE_KEY: generateKeyPairSync("rsa", {modulusLength:2048}).privateKey.export({type:"pkcs8",format:"pem"}),
  MACHINE_KEYS: JSON.stringify({[hash("legacy")]:{repo:"AgentWorkforce/relay",installation_id:123,name:"legacy"}}),
  SF_RELAY_SHA256:hash("sf"), DOGPATCH_CLOUD_SHA256:hash("dp")
};
const calls = [];
globalThis.fetch = async (url, init) => {
  calls.push([url,JSON.parse(init.body)]);
  return Response.json({token:"fixture",encoded_jit_config:"fixture"});
};
const request = (key,slot) => broker.fetch(new Request("https://example.org/mint",{
  method:"POST", headers:{authorization:"Bearer "+key}, body:JSON.stringify({slot,repo:"ignored"})
}), env);
for (const [k,s] of [["dp","a"],["sf","cloud"],["unknown","a"]]) {
  assert.equal((await request(k,s)).status,403);
}
assert.equal(calls.length,0);
for (const [key,slot,repo,label] of [
  ["legacy","a","relay","fleet-macos-arm64"],
  ["sf","a","relay-app","sf-mini-relay"],
  ["dp","cloud","cloud","dogpatch-mini-cloud"]
]) {
  assert.equal((await request(key,slot)).status,200);
  assert.deepEqual(calls.shift()[1].repositories,[repo]);
  const [url,body]=calls.shift();
  assert.equal(url,"https://api.github.com/repos/AgentWorkforce/"+repo+"/actions/runners/generate-jitconfig");
  assert.deepEqual(body.labels,[label]);
}
