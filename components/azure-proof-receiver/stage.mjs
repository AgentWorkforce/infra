// Offline build step. Stage only the reviewed source and verified dependency.
import {createHash} from 'node:crypto';
import {mkdir, readFile, rm, writeFile} from 'node:fs/promises';
import {join} from 'node:path';

const [artifact, destination] = process.argv.slice(2);
if (!artifact || !destination || process.argv.length !== 4) {
  throw new Error('Usage: node stage.mjs CANONICAL_ENVELOPE NEW_DIRECTORY');
}
// AgentWorkforce/layered-agents@346b1fe834210004e299782577dba7e997889e83
// src/broker/envelope.ts
const digest = '5464ef5920743b3c02b31152cbe7ed44e2f3963d9c3758f7db603fe0f1367d6f';
const bytes = await readFile(artifact);
if (createHash('sha256').update(bytes).digest('hex') !== digest) {
  throw new Error('Canonical envelope digest mismatch');
}
await mkdir(destination);
try {
  await writeFile(join(destination, 'envelope.ts'), bytes, {flag:'wx'});
  for (const file of ['receiver.mjs', 'receiver.test.mjs']) {
    await writeFile(join(destination, file), await readFile(new URL(file, import.meta.url)), {flag:'wx'});
  }
} catch (error) {
  await rm(destination, {recursive:true, force:true});
  throw error;
}
