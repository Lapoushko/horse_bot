import fs from 'node:fs';
import crypto from 'node:crypto';
import assert from 'node:assert/strict';
const load=p=>fs.readFileSync(new URL(p,import.meta.url));
const raw=Buffer.from(load('esp32_wifi_test/release_key.h').toString().match(/\{([\d,]+)\}/)[1].split(',').map(Number));
assert.equal(raw.length,65);
assert.equal(raw[0],4);
const key=crypto.createPublicKey({format:'jwk',key:{kty:'EC',crv:'P-256',
  x:raw.subarray(1,33).toString('base64url'),y:raw.subarray(33).toString('base64url')}});
const m=load('updates/stable.dat');
function valid(data){
  return data.length===112 && crypto.verify('sha256',data.subarray(0,48),
    {key,dsaEncoding:'ieee-p1363'},data.subarray(48));
}
assert(valid(m));
for(let i=0;i<m.length;i++){
  const bad=Buffer.from(m);
  bad[i]^=1;
  assert(!valid(bad));
}
const v=m.readUInt32BE(8);
const b=load('updates/toy-'+v+'.bin');
assert.equal(m.subarray(0,8).toString(),'TOYS3R8!');
assert.equal(m.readUInt32BE(12),b.length);
assert(crypto.createHash('sha256').update(b).digest().equals(m.subarray(16,48)));
assert(b.includes(raw) && b.includes(Buffer.from('TOYS3R8:'+v+'\0')));
assert(!b.includes(Buffer.from('LOCAL_ONLY_BOOTSTRAP')));
console.log('Verified signature, 112 mutation tests, size and digest for version',v);
