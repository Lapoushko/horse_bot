"""USB control, encrypted UDP audio. Never print session keys."""
import socket
import subprocess
import sys
import time
import wave
from pathlib import Path
import serial

encrypt = """
const crypto=require('crypto'), b=require('fs').readFileSync(0);
for(let off=0;off<b.length-32;off+=1200){
  const iv=Buffer.alloc(12);iv.writeUInt32BE(off,8);
  const header=iv.subarray(8);
  const c=crypto.createCipheriv('aes-256-gcm',b.subarray(0,32),iv);
  c.setAAD(header);
  process.stdout.write(Buffer.concat([header,c.update(b.subarray(32+off,1232+off)),c.final(),c.getAuthTag()]));
}
"""

def send(line):
    port.write((line+'\n').encode())

def read(prefix, seconds=4):
    deadline=time.monotonic()+seconds
    while time.monotonic()<deadline:
        line=port.readline().decode(errors='ignore').strip()
        if line.startswith(('BENCH ','TRACE start','TRACE buffering','FACE ','Backtrace','assert failed')):
            print(line,flush=True)
        if line.startswith(prefix):
            return line
        if 'ERR ' in line or line.startswith(('AUDIO TIMEOUT','rst:','Guru Meditation')):
            raise RuntimeError(line[:45])
    raise TimeoutError(prefix)

def ask(line,prefix):
    send(line)
    return read(prefix)

def run(pcm, faults, ref=None):
    if ref is None:
        ref=ask('REQUEST','TURN ').split()[1]
    cmd='STREAM '+ref+' '
    ack='STREAM ACK '+ref+' '
    ask(cmd+f'BEGIN {len(pcm)} 8192',ack)
    key=bytes.fromhex(ask(cmd+'UDP','STREAM UDP 4212 ').split()[-1])
    buf=subprocess.check_output(['node','-e',encrypt],input=key+pcm)
    chunks=[buf[i:i+1220] for i in range(0,len(buf),1220)]
    start=time.monotonic()
    offset=retries=0
    while offset<len(pcm):
        i=offset//1200
        if faults and not offset:
            sock.send(chunks[0][:-1]+bytes([chunks[0][-1]^1]))
            sock.send(chunks[1])
            assert ask(cmd+'OFFSET',ack).split()[3]=='0'
            sock.send(chunks[0])
            sock.send(chunks[0])
            sock.send(chunks[2])
            assert int(read(ack).split()[3])==1200
            offset=1200
            faults=False
            continue
        for data in chunks[i:i+4]:
            sock.send(data)
            time.sleep(.001)
        try:
            line=read(ack,.3)
        except TimeoutError:
            line=ask(cmd+'OFFSET',ack)
        next_offset=int(line.split()[3])
        if next_offset<min(len(pcm),offset+4800):
            retries+=1
        assert offset<=next_offset<=len(pcm) and retries<100
        offset=next_offset
    print('PCM',len(pcm),'seconds',round(time.monotonic()-start,3),'retries',retries,flush=True)
    read('AUDIO DONE',36)

with wave.open(str(Path(__file__).with_name('hello.wav')),'rb') as wav:
    assert wav.getparams()[:3]==(1,2,16000)
    raw=wav.readframes(wav.getnframes())
with serial.Serial(sys.argv[1],115200,timeout=.025) as port, socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
    time.sleep(2)
    port.reset_input_buffer()
    ip=ask('WIFI STATUS','WIFI ONLINE').split()[2]
    sock.connect((ip,4212))
    print(ask('CAPS','CAPS'))
    ask('PROTO 2','PROTO 2 OK')
    try:
        volume=ask('AUDIO STATUS','AUDIO ').split('volume=')[1].split()[0]
        compare = '--compare' in sys.argv
        ask('AUDIO VOLUME 0','AUDIO ')
        ask('STREAM 1','STREAM 1 OK')
        if '--dialog' in sys.argv:
            ask('AUDIO DIALOG','AUDIO DIALOG OK')
            for level in (0,40,75):
                ask('AUDIO VOLUME '+str(level),'AUDIO ')
                ask('MIC START','MIC recording')
                time.sleep(2)
                ask('MIC STOP','MIC ready')
                ref=read('TURN M').split()[1]
                time.sleep(1)
                run(raw,False,ref)
            ask('MIC CLEAR','STATUS MIC idle')
        elif compare:
            for level in (0,35,75,100):
                print('Volume',level,flush=True)
                ask('AUDIO VOLUME '+str(level),'AUDIO ')
                run(raw,False)
        else:
            for n in (32000,96000,160000,299300,320000,960000):
                run((raw*6)[:n],n==32000)
    finally:
        send('AUDIO STOP')
        if 'volume' in globals(): send('AUDIO VOLUME '+volume)
        send('RELEASE')
        port.flush()
