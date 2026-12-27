"""Provision the demo key over USB or verify a captured BLE proof locally."""
import argparse
import hashlib
import hmac
import os
from pathlib import Path
import re
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--key", type=Path, default=Path(os.environ.get("LOCALAPPDATA") or Path.home() / ".local" / "share")
                        / "ESP32-Toy" / "esp32-demo-01.key")
    parser.add_argument("--port", default="COM6")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--provision", action="store_true")
    mode.add_argument("--verify", nargs=2, metavar=("NONCE", "PROOF"))
    args = parser.parse_args()
    key = args.key.read_text(encoding="ascii").strip()
    hex64 = re.compile(r"[0-9a-f]{64}")
    if not hex64.fullmatch(key):
        raise SystemExit("Invalid device key file")
    if args.verify:
        nonce, proof = args.verify
        if not all(hex64.fullmatch(value) for value in (nonce, proof)):
            raise SystemExit("Invalid nonce or proof format")
        message = f"esp32-toy-pair-v1:esp32-demo-01:{nonce}".encode("ascii")
        expected = hmac.new(bytes.fromhex(key), message, hashlib.sha256).hexdigest()
        if not hmac.compare_digest(expected, proof):
            raise SystemExit("Proof mismatch")
        print("Proof OK")
        return
    import serial
    with serial.Serial(args.port, 115200, timeout=0.25) as port:
        time.sleep(2)
        port.reset_input_buffer()
        port.write(b"CLOUD KEY " + key.encode("ascii") + b"\n")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            answer = port.readline().strip()
            if answer == b"CLOUD KEY OK":
                print("Device key provisioned")
                return
            if answer == b"CLOUD KEY ERROR":
                raise SystemExit("Board rejected the key")
    raise SystemExit("No provisioning acknowledgement")


if __name__ == "__main__":
    main()
