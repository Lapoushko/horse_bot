"""Send a local PCM WAV to the toy over Wi-Fi using USB for the one-time URL."""
import argparse
import http.client
import io
import time
import wave
from urllib.parse import urlsplit

import serial


def prepare(path):
    with wave.open(str(path), 'rb') as source:
        if (source.getframerate(), source.getnchannels(), source.getsampwidth()) != (16000, 1, 2):
            raise ValueError("Expected 16000 Hz mono PCM16")
        count = source.getnframes()
        if not 0 < count <= 480000:
            raise ValueError("Expected 0 < duration <= 30 seconds")
        data = source.readframes(count)
        if len(data) != count * 2:
            raise ValueError("Truncated WAV")
    buf = io.BytesIO()
    with wave.open(buf, 'wb') as out:
        out.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
        out.writeframes(data)
    return buf.getvalue()


def request(port, cmd, prefixes, timeout=5):
    if cmd:
        port.write((cmd+'\n').encode())
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        line = port.readline().decode(errors='replace').strip()
        if line.startswith(prefixes):
            return line
        if line.startswith('AUDIO ERR'):
            raise RuntimeError(line)
    raise TimeoutError(cmd or str(prefixes))


def grant(port):
    for _ in range(10):
        line = request(port, 'WIFI STATUS', 'WIFI ')
        if line.startswith('WIFI ONLINE '):
            break
        time.sleep(1)
    else:
        raise RuntimeError("Board Wi-Fi offline")
    url = urlsplit(request(port, 'AUDIO PUT', 'AUDIO URL ').split()[-1])
    if url.hostname != line.split()[2] or url.port != 8081 or not url.path.startswith('/voice/'):
        raise ValueError('Unexpected destination')
    return url


def upload(url, wav):
    conn = http.client.HTTPConnection(url.hostname, url.port, timeout=10)
    try:
        conn.request('PUT', url.path, wav, {'Content-Type': 'audio/wav'})
        return conn.getresponse().status
    finally:
        conn.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('wav')
    parser.add_argument('--port', default='COM6')
    parser.add_argument('--eq', type=int, choices=(0, 1, 2))
    parser.add_argument('--volume', type=int, choices=range(101), metavar='0-100')
    args = parser.parse_args()
    wav = prepare(args.wav)
    with serial.Serial(args.port, 115200, timeout=.25) as port:
        time.sleep(2)
        url = grant(port)
        if args.eq is not None:
            print(request(port, f'AUDIO EQ {args.eq}', 'AUDIO EQ '))
        if args.volume is not None:
            print(request(port, f'AUDIO VOLUME {args.volume}', 'AUDIO upload'))
        status = upload(url, wav)
        print('HTTP', status)
        if status != 202:
            raise RuntimeError('Upload rejected')
        print(request(port, '', 'AUDIO PLAYING'))
        print(request(port, '', ('AUDIO DONE', 'AUDIO STOPPED'), 35))


if __name__ == '__main__':
    main()
