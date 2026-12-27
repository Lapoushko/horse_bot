"""Create reproducible mono PCM fixtures. Never overwrite an existing file."""
import math
import struct
import wave
from pathlib import Path


def generate(folder):
    for name, base in (("hello", 330), ("hello_pavel", 220)):
        target = folder / (name + ".wav")
        if target.exists():
            continue
        pcm = bytearray()
        for i in range(5 * 16000):
            note, t = divmod(i, 8000)
            hz = base * (1, 1.25, 1.5, 2, 1.5)[note % 5]
            gain = min(t, 7999 - t, 300) / 300
            pcm.extend(struct.pack("<h", round(4200 * gain * math.sin(math.tau * hz * t / 16000))))
        with target.open("xb") as f, wave.open(f, "wb") as w:
            w.setparams((1, 2, 16000, 0, "NONE", "NONE"))
            w.writeframes(pcm)


if __name__ == "__main__":
    generate(Path(__file__).resolve().parent)
