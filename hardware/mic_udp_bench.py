"""Use only on an idle board. Replaces volatile audio with a test tone."""
import base64, re, serial, socket, struct, subprocess, sys, time

decrypt = """
const crypto=require('crypto'), b=require('fs').readFileSync(0);
for(let pos=32;pos<b.length;){
  const len=b.readUInt16BE(pos), p=b.subarray(pos+2,pos+2+len);
  const iv=Buffer.alloc(12);p.copy(iv,8,0,4);
  const c=crypto.createDecipheriv('aes-256-gcm',b.subarray(0,32),iv);
  c.setAAD(p.subarray(0,8));c.setAuthTag(p.subarray(-16));
  process.stdout.write(Buffer.concat([c.update(p.subarray(8,-16)),c.final()]));
  pos+=2+len;
}
"""

def ask(cmd,prefix):
    p.write((cmd+'\n').encode())
    line=p.readline().decode().strip()
    assert line.startswith(prefix),cmd
    return line

with serial.Serial(sys.argv[1],115200,timeout=2) as p, socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
    time.sleep(2)
    p.reset_input_buffer()
    print(ask('PAIR STATUS','PAIR LINKED'),ask('CRYPTO STATUS','CRYPTO OK'))
    ip=ask('WIFI STATUS','WIFI ONLINE').split()[2]
    sock.connect((ip,4213))
    sock.settimeout(.35)
    addr,port=sock.getsockname()
    rid=re.search(r'id=(\d+)',ask('MIC TONE','MIC ready')).group(1)
    ask('PROTO 2','PROTO 2 OK')
    cmd=f'MIC UDP {addr} '
    try:
        key=bytes.fromhex(ask(cmd+f'OPEN {rid} {port}',f'MIC UDP READY {rid} 16000 4213 ').split()[-1])
        blocks={}
        seen=set()
        for offset in [0,0,4800,9600,14400]:
            for attempt in range(5):
                ack=ask(cmd+f'GET {rid} {offset} 4','MIC UDP SENT')
                try:
                    for _ in range(int(ack.split()[-1])):
                        b=sock.recv(1500)
                        seq,pos=struct.unpack('>II',b[:8])
                        assert seq not in seen
                        seen.add(seq)
                        blocks[pos]=struct.pack('>H',len(b))+b
                except socket.timeout:
                    continue
                if all(i in blocks for i in range(offset,min(offset+4800,16000),1200)):
                    break
        ask(cmd+'CLOSE','MIC UDP CLOSED')
        ask(cmd+f'GET {rid} 0 1','MIC ERR inactive')
        pcm=subprocess.check_output(['node','-e',decrypt],input=key+b''.join(blocks[i] for i in sorted(blocks)))
        old=bytearray()
        while len(old)<16000:
            old.extend(base64.b64decode(ask(f'MIC READ {rid} {len(old)//2}','MIC DATA ').split()[-1]))
        assert pcm==old and any(pcm)
        print('MIC UDP OK',len(pcm),'bytes',len(blocks),'blocks',len(seen),'packets')
    finally:
        p.write(b'MIC CLEAR\nRELEASE\n')
        p.flush()
