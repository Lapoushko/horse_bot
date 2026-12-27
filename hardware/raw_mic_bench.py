"""Replaces the volatile microphone buffer with a synthetic tone."""
import base64
import re
import serial
import struct
import sys
import time

def send(command):
    port.write((command+'\n').encode())

def ask(command, prefix):
    send(command)
    line=port.readline().decode().strip()
    assert line.startswith(prefix), command
    return line

with serial.Serial(sys.argv[1],115200,timeout=2) as port:
    time.sleep(2)
    port.reset_input_buffer()
    print(ask('PAIR STATUS','PAIR LINKED'))
    print(ask('CRYPTO STATUS','CRYPTO OK'))
    print(ask('CAPS','CAPS'))
    record=re.search(r'id=(\d+)',ask('MIC TONE','MIC ready')).group(1)
    ask('PROTO 2','PROTO 2 OK')
    try:
        ask(f'MIC RAW {record} 1 1','MIC ERR offset')
        ask(f'MIC RAW {record} 0 7','MIC ERR raw_request')
        raw=bytearray()
        groups=0
        while len(raw)<16000:
            send(f'MIC RAW {record} {len(raw)} 6')
            groups+=1
            while True:
                marker,left,n,rid,offset,total=struct.unpack('<BBHIII',port.read(16))
                assert marker==177 and rid==int(record) and offset==len(raw) and total==16000
                assert n==min(576,total-offset)
                raw.extend(port.read(n))
                if not left:
                    break
        ask(f'MIC RAW {record} 16000 1','MIC EOF')
        old=bytearray()
        while len(old)<len(raw):
            line=ask(f'MIC READ {record} {len(old)//2}','MIC DATA ')
            old.extend(base64.b64decode(line.split()[-1],validate=True))
        assert old==raw and any(raw)
        print('RAW OK',len(raw),'bytes',groups,'groups')
    finally:
        send('MIC CLEAR')
        send('RELEASE')
        port.flush()
