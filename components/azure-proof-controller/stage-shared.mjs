// Stage the unmodified shared signer and its closed Node-only dependency set.
import {createHash} from 'node:crypto';
import {mkdir,readFile,writeFile,rm} from 'node:fs/promises';
import {join} from 'node:path';
export const SHARED_COMMIT = '346b1fe834210004e299782577dba7e997889e83';
export const SHARED_FILES = {
  "azure.ts": "bbcea49092dc37713588ebc080dcdd4506431c946ff5ef4f38118f68963b109c",
  "audit.ts": "ca181c1c0f13ef8f885b42f91ce04a11e81f2b96d9c243b4992ebfb8ee3f4ad5",
  "envelope.ts": "5464ef5920743b3c02b31152cbe7ed44e2f3963d9c3758f7db603fe0f1367d6f",
  "lock.ts": "0f9be3d7f56216e316d2428555f8392ec23c3f7409d39be715de76c2d259d86a",
  "relay.ts": "6745a73b0507df6d63856db36d06516f5e713fa173f26f8349d54092d9d6b865"
};
export async function stage(source,destination){
 const inputs={};for(const [file,digest]of Object.entries(SHARED_FILES)){const bytes=await readFile(join(source,file));if(createHash('sha256').update(bytes).digest('hex')!==digest)throw Error('Shared signer digest mismatch');inputs[file]=bytes;}
 await mkdir(destination,{mode:0o700});
 try{for(const [file,bytes]of Object.entries(inputs))await writeFile(join(destination,file),bytes,{flag:'wx',mode:0o600});}
 catch(e){await rm(destination,{recursive:true,force:true});throw e;}
}
if(process.argv[1] && new URL(import.meta.url).protocol==='file:' && (await import('node:url')).pathToFileURL(process.argv[1]).href===import.meta.url){
 if(process.argv.length!==4)throw Error('Usage: node stage-shared.mjs CANONICAL_BROKER_DIRECTORY NEW_DIRECTORY');
 await stage(process.argv[2],process.argv[3]);
}
