"""One-time USB setup, no secret in arguments or logs."""
import os
import sys
import time
from pathlib import Path
import serial

key = Path(os.environ.get('TOY_OTA_FILE') or
           Path(os.environ['LOCALAPPDATA']) / 'ESP32-Toy' / 'Toy-ABCDEF.ota')
port = serial.Serial(None, 115200, timeout=.2)
port.dtr = port.rts = False
port.port = sys.argv[1]

def ask(command, prefix):
    port.write(command + b'\n')
    end = time.monotonic() + 5
    while time.monotonic() < end:
        line = port.readline().strip()
        if line.startswith(prefix):
            return line
    raise TimeoutError(prefix)

with port:
    status = ask(b'OTA STATUS', b'OTA app')
    print(status.decode())
    if status.endswith(b'key=0') and '--init' in sys.argv:
        key.parent.mkdir(exist_ok=True, parents=True)
        if not key.exists():
            with key.open('xb') as f:
                f.write(os.urandom(32))
        secret = key.read_bytes()
        if len(secret) != 32:
            raise ValueError('Bad key size')
        print(ask(b'OTA KEY '+secret.hex().encode(), b'OTA KEY ').decode())
    print(ask(b'WIFI STATUS', b'WIFI ').decode())
    print(ask(b'CRYPTO STATUS', b'CRYPTO ').decode())
