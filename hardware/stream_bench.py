"""USB test of the ESP32 v2 handler. No keys, network or microphone capture."""
import base64
import hashlib
import json
import math
import struct
import sys
import time
import zlib
import serial
import wave

real='--voices' in sys.argv
def voice(name):
    with wave.open('hardware/'+name+'.wav','rb') as wav:
        assert wav.getparams()[:3]==(1,2,16000)
        return wav.readframes(wav.getnframes())

port = serial.Serial(sys.argv[1], 115200, timeout=.25)
time.sleep(2)
port.reset_input_buffer()

def send(line):
    port.write((line+'\n').encode())

def wait(prefix, timeout=8):
    deadline = time.monotonic()+timeout
    while time.monotonic()<deadline:
        line = port.readline().decode(errors='replace').strip()
        if line.startswith('BENCH USB ') and ('bytes=76800 ' in line or ' done ' not in line):
            print(line,flush=True)
        if line.startswith(prefix):
            return line
        if 'ERR' in line or 'TIMEOUT' in line:
            raise RuntimeError(line.split()[:3])
    raise TimeoutError(prefix)

def ask(line, prefix):
    send(line)
    return wait(prefix)

def tone(freq):
    return b''.join(struct.pack('<h', int(16000*math.sin(i*math.tau*freq/16000))) for i in range(1600))

def clip(slot):
    body=voice(['','hello_pavel','hello'][slot]) if real else tone(300*slot)
    wav=struct.pack('<4sI4s4sIHHIIHH4sI',b'RIFF',36+len(body),b'WAVE',b'fmt ',16,1,1,16000,32000,2,16,b'data',len(body))+body
    cmd=f'WAV {turn} '
    ask(cmd+f'BEGIN {slot} {len(wav)} '+hashlib.sha256(wav).hexdigest(),'WAV ACK 0')
    for i in range(0,len(wav),300):
        ask(cmd+f'DATA {i} '+base64.b64encode(wav[i:i+300]).decode(),'WAV ACK')
    ask(cmd+'END',f'WAV READY {slot}')

print(ask('CAPS','CAPS'))
ask('PROTO 2','PROTO 2 OK')
status=ask('AUDIO STATUS','AUDIO ')
volume=status.split('volume=')[1].split()[0]
try:
    ask('AUDIO VOLUME 0','AUDIO ')
    ask('AUDIO DIALOG','AUDIO DIALOG OK')
    turn=ask('REQUEST','TURN ').split()[1]
    clip(1)
    clip(2)
    send(json.dumps(dict(id=42,turn=turn,steps=[['blink','say'],['dance'],['say']],clips=[1,2])))
    done=['DONE step=1 action=say','DONE step=1 action=blink']
    if real: done.reverse()
    for event in ['ACK','START step=1 action=blink','START step=1 action=say',*done,'START step=2','DONE step=2','START step=3','DONE step=3','PLAN DONE']:
        wait('PLAN 42 '+event)
    print('PLAN OK')
    ask('STREAM 1','STREAM 1 OK')
    turn=ask('REQUEST','TURN ').split()[1]
    cmd=f'STREAM {turn} '
    ask(cmd+'BEGIN 556020 8192','STREAM ACK')
    for i in range(7):
        send(cmd+f'DATA {300*i} {zlib.crc32(bytes(300)):08x} '+ 'A'*400)
    wait(f'STREAM ACK {turn} 2100 ',2)
    for i in range(7,15):
        send(cmd+f'DATA {300*i} {zlib.crc32(bytes(300)):08x} '+ 'A'*400)
    wait(f'STREAM ACK {turn} 4500 ',2)
    ask('AUDIO STOP','AUDIO STOPPED')
    print('PARTIAL ACK OK')
    turn=ask('REQUEST','TURN ').split()[1]
    assert ask(f'STREAM {turn} BEGIN 960000 8192','STREAM ACK')==f'STREAM ACK {turn} 0 65536'
    ask('AUDIO STOP','AUDIO STOPPED')
    for partial in (False,True):
        turn=ask('REQUEST','TURN ').split()[1]
        cmd=f'STREAM {turn} '
        ask(cmd+'BEGIN 3600 3200','STREAM ACK')
        if partial:
            for i in range(12):
                send(cmd+f'DATA {300*i} {zlib.crc32(bytes(300)):08x} '+ 'A'*400)
            wait('AUDIO PLAYING')
        ask('AUDIO STOP','AUDIO STOPPED')
        ask(cmd+'BEGIN 32000 3200','STREAM ERR stale')
    print('STOP OK',flush=True)
    for cycle in range(51):
        turn=ask('REQUEST','TURN ').split()[1]
        cmd=f'STREAM {turn} '
        body=tone(440)*(1 if cycle else 24)
        ask(cmd+f'BEGIN {len(body)} 3200','STREAM ACK')
        if cycle==0:
            ask(cmd+'DATA 0 00000000 AAA=',f'STREAM ACK {turn} 0 ')
            ask(cmd+'DATA 2 41d912ff AAA=',f'STREAM ACK {turn} 0 ')
        for i in range(0,len(body),300):
            block=body[i:i+300]
            send(cmd+f'DATA {i} {zlib.crc32(block):08x} '+base64.b64encode(block).decode())
            if (i//300+1)%8==0 or i+len(block)==len(body):
                wait(f'STREAM ACK {turn} {i+len(block)} ')
        wait('AUDIO DONE')
        ask(cmd+'OFFSET','STREAM ERR stale')
        if cycle%10==0:
            print(cycle,ask('MEM STATUS','MEM '),flush=True)
finally:
    send('AUDIO STOP')
    send('AUDIO VOLUME '+volume)
    send('RELEASE')
    port.flush()
    port.close()
