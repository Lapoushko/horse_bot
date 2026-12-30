"""Unauthenticated post-deploy smoke check. No real device credentials or recordings."""
import argparse
import asyncio
import io
import wave
from urllib.parse import urlsplit

from aiohttp import ClientSession, ClientTimeout


async def probe(origin, ssl=True):
    url = urlsplit(origin)
    if not (url.scheme == "https" and url.hostname and "@" not in url.netloc
            and origin == "https://" + url.netloc and "\\" not in origin):
        raise ValueError("Expected HTTPS origin without path")
    endpoint = origin + "/v1/device/dialogue"
    buf = io.BytesIO()
    with wave.open(buf, "wb") as file:
        file.setparams((1, 2, 16000, 0, "NONE", ""))
        file.writeframes(bytes(960000))
    async with ClientSession(timeout=ClientTimeout(total=25)) as client:
        for body, expected in ((b"invalid", 400), (buf.getvalue(), 401)):
            async with client.post(endpoint, ssl=ssl, headers={"Content-Type": "audio/wav"},
                                   data=body, allow_redirects=False) as response:
                if response.status != expected or await response.content.read(1):
                    raise RuntimeError(f"Expected empty HTTP {expected}, received {response.status}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("origin")
    args = parser.parse_args()
    asyncio.run(probe(args.origin))
    print("HTTPS reachable. Malformed WAV rejected. Full unsigned WAV rejected. Signed turn still required.")
