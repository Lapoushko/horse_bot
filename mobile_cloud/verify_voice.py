import argparse
import base64
import getpass
import io
import json
import sys
import wave
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def call(base, path, *, method="GET", body=None, token=None):
    headers = {"Content-Type": "application/json; charset=utf-8"}
    if token:
        headers["X-Toy-Session"] = token
    data = json.dumps(body, ensure_ascii=False).encode() if body is not None else None
    request = Request(base + path, method=method, headers=headers, data=data)
    with build_opener(NoRedirect()).open(request, timeout=55) as result:
        return json.load(result)


def verify_audio(encoded):
    raw = base64.b64decode(encoded, validate=True)
    with wave.open(io.BytesIO(raw), "rb") as wav:
        if (len(raw) > 960044 or raw[36:40] != b"data"
                or (wav.getsampwidth(), wav.getnchannels(), wav.getframerate()) != (2, 1, 16000)
                or not 1 <= wav.getnframes() <= 480000
                or len(raw) != 44 + 2 * wav.getnframes()):
            raise ValueError("Unexpected WAV layout")
    print(f"WAV: {len(raw)} bytes, PCM16 mono 16 kHz")


def main():
    parser = argparse.ArgumentParser(description="Smoke-test the ESP32 voice gateway.")
    parser.add_argument("base")
    parser.add_argument("--profile", default="demo-light")
    parser.add_argument("--username", default="owner-demo")
    parser.add_argument("--require-audio", action="store_true")
    parser.add_argument("--pcm", type=Path, help="Raw PCM16 LE, 16 kHz mono, up to 5 seconds")
    parser.add_argument("--clear-history", action="store_true")
    args = parser.parse_args()
    base = args.base.rstrip("/")
    address = urlsplit(base)
    if address.scheme != "https" or not address.hostname or address.path or address.query or address.fragment:
        parser.error("Provide the HTTPS base URL without a path")

    try:
        stage = "login"
        token = call(base, "/v1/auth/login", method="POST", body={
            "username": args.username, "password": getpass.getpass("Owner password: "),
        })["access_token"]
        query = urlencode({"profile_id": args.profile})
        stage = "preferences"
        preferences = call(base, "/v1/preferences?" + query, token=token)
        print(f"Preferences: {preferences['style']}, {preferences['voice']}")
        if args.clear_history:
            stage = "clear history"
            print(call(base, "/v1/dialogue/history?" + query, method="DELETE", token=token)["status"])
        stage = "dialogue"
        input_data = {"text": "Почему идёт дождь?"}
        if args.pcm:
            pcm = args.pcm.read_bytes()
            if not pcm or len(pcm) > 160000 or len(pcm) % 2:
                raise ValueError("Invalid input PCM size")
            input_data = {"audio": base64.b64encode(pcm).decode()}
        turn = call(base, "/v1/dialogue", method="POST", token=token,
                    body={"profile_id": args.profile, **input_data})
        if turn["status"] != "chat" or not turn.get("say"):
            raise ValueError("Expected a conversational response")
        if turn.get("audio_wav"):
            verify_audio(turn["audio_wav"])
        elif args.require_audio:
            raise ValueError("The server returned text only")
        stage = "saved command"
        command = call(base, "/v1/dialogue", method="POST", token=token,
                       body={"profile_id": args.profile, "text": "Световой танец"})
        if command.get("status") != "execute" or command.get("steps") != [["dance", "blink"], ["blink"]]:
            raise ValueError("The saved test plan differs from the expected plan")
        print("OK: dialogue, preferences and the original parallel plan.")
    except HTTPError as error:
        print(f"{stage}: HTTP {error.code}", file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, wave.Error) as error:
        # Error values from providers and token contents are not printed.
        print(f"{stage}: {type(error).__name__}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
