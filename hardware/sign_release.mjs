import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import assert from 'node:assert/strict';
import {fileURLToPath} from 'node:url';
const dir=fileURLToPath(new URL('./esp32_wifi_test/',import.meta.url));
const root=path.join(process.env.LOCALAPPDATA,'ESP32-Toy');
const pem=path.join(root,'release-p256.pem');
const [action,image,out]=process.argv.slice(2);
if(action==='init' && !fs.existsSync(pem)){
  fs.mkdirSync(root,{recursive:true});
  const {privateKey}=crypto.generateKeyPairSync('ec',{namedCurve:'prime256v1'});
  fs.writeFileSync(pem,privateKey.export({format:'pem',type:'pkcs8'}),{flag:'wx',mode:0o600});
}
const key=crypto.createPrivateKey(fs.readFileSync(pem));
const pub=crypto.createPublicKey(key);
const {x,y,crv}=pub.export({format:'jwk'});
assert.equal(crv,'P-256');
const raw=Buffer.concat([Buffer.of(4),Buffer.from(x,'base64url'),Buffer.from(y,'base64url')]);
const header='#pragma once\nstatic constexpr unsigned char releasePublicKey[65]={'+[...raw].join(',')+'};\n';
const dest=path.join(dir,'release_key.h');
if(action==='init'&&!fs.existsSync(dest))fs.writeFileSync(dest,header,{flag:'wx'});
assert(fs.readFileSync(dest,'utf8').replaceAll('\r','')===header,'Signing key mismatch');
if(action==='sign'){
 const b=fs.readFileSync(image);
 const version=Number(fs.readFileSync(path.join(dir,'internet_ota.h'),'utf8').match(/^#define TOY_VERSION (\d+)$/m)[1]);
 assert(version>0 && version<0xffffffff);
 assert(b.length>=1024 && b.length<=0x300000 && b[0]===233 && b.readUInt16LE(12)===9);
 assert(b.includes(Buffer.from('TOYS3R8:'+version+'\0')) && b.includes(raw));
 assert(!b.includes(Buffer.from('LOCAL_ONLY_BOOTSTRAP')));
 assert(!/[a-z]:[\\\/]+users[\\\/]/i.test(b.toString('latin1')),'Local path in image');
 const m=Buffer.alloc(48);
 m.write('TOYS3R8!');m.writeUInt32BE(version,8);m.writeUInt32BE(b.length,12);
 crypto.createHash('sha256').update(b).digest().copy(m,16);
 const sig=crypto.sign('sha256',m,{key,dsaEncoding:'ieee-p1363'});
 const valid=data=>crypto.verify('sha256',data,{key:pub,dsaEncoding:'ieee-p1363'},sig);
 assert(valid(m));
 for(let i=0;i<m.length;i++){const bad=Buffer.from(m);bad[i]^=1;assert(!valid(bad));}
 fs.mkdirSync(out,{recursive:true});
 fs.writeFileSync(path.join(out,'toy-'+version+'.bin'),b,{flag:'wx'});
 fs.writeFileSync(path.join(out,'stable.dat'),Buffer.concat([m,sig]),{flag:'wx'});
 console.log('Verified release',version,b.length);
}else assert.equal(action,'init');
