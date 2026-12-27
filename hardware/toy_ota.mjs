// Node 20+, local maintenance credential, distinct from phone and cloud.
import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import assert from 'node:assert/strict';
import {once} from 'node:events';
const [host,file,mode]=process.argv.slice(2);
assert(net.isIPv4(host),'Expected board IPv4');
const key=fs.readFileSync(process.env.TOY_OTA_FILE || path.join(process.env.LOCALAPPDATA,'ESP32-Toy','Toy-ABCDEF.ota'));
assert.equal(key.length,32);
const socket=net.createConnection(4211,host);
socket.setNoDelay(true);
socket.setTimeout(15000,()=>socket.destroy(new Error('OTA timeout')));
const chunks=socket[Symbol.asyncIterator]();
let buf=Buffer.alloc(0);
async function take(n){
  while(buf.length<n){
    const r=await chunks.next();
    if(r.done) throw Error('Disconnected');
    buf=Buffer.concat([buf,r.value]);
  }
  const data=buf.subarray(0,n); buf=buf.subarray(n); return data;
}
const hash=b=>crypto.createHash('sha256').update(b).digest();
function iv(i){const v=Buffer.alloc(12);v.writeUInt32BE(i,8);return v;}
try {
  await once(socket,'connect');
  const hello=Buffer.concat([Buffer.from('U'),crypto.randomBytes(32)]);
  socket.write(hello);
  const salt=hash(Buffer.concat([hello,await take(32)]));
  const derive=d=>Buffer.from(crypto.hkdfSync('sha256',key,salt,'toy2/'+d,32));
  const tx=derive('c2d'),rx=derive('d2c');
  let sent=0,received=0;
  function send(data){
    const b=Buffer.from(data), header=Buffer.alloc(2);
    header.writeUInt16BE(b.length+16);
    const c=crypto.createCipheriv('aes-256-gcm',tx,iv(++sent));
    c.setAAD(header);
    socket.write(Buffer.concat([header,c.update(b),c.final(),c.getAuthTag()]));
  }
  async function read(expected){
    const h=await take(2),n=h.readUInt16BE();
    assert(n>16 && n<=616);
    const b=await take(n),c=crypto.createDecipheriv('aes-256-gcm',rx,iv(++received));
    c.setAAD(h);c.setAuthTag(b.subarray(-16));
    const s=Buffer.concat([c.update(b.subarray(0,-16)),c.final()]).toString();
    if(expected) assert.equal(s,expected);
    return s;
  }
  send('OPEN');await read('AUTH OK');
  send('STATUS');console.log('Running',await read());
  if(file){
    const b=fs.readFileSync(file);
    assert.equal(path.basename(file),'esp32_wifi_test.ino.bin');
    assert(b.length<=0x300000 && b[0]===0xe9 && b.readUInt16LE(12)===9);
    assert(b.includes(Buffer.from('OTA KEY REFUSED')));
    assert(!mode || mode==='--interrupt' || mode==='--bad-hash');
    const digest=hash(b);
    if(mode==='--bad-hash') digest[0]^=1;
    send('BEGIN '+b.length+' '+digest.toString('hex'));await read('READY');
    let off=0;
    while(off<b.length){
      let n=0;
      while(n<8 && off<b.length){
        const h=Buffer.alloc(5);h[0]=0xb1;h.writeUInt32BE(off,1);
        const block=b.subarray(off,off+506);
        send(Buffer.concat([h,block]));off+=block.length;n++;
      }
      while(n--) await read('OK');
      if(mode==='--interrupt') break;
    }
    if(off===b.length){
      send('END');console.log(off,await read(mode==='--bad-hash'?'ERR verify':'REBOOT'));
    }else console.log('Interrupted at',off);
  }
} finally {socket.destroy();}
