import base64
import io
import json
import os
import time
import wave
from contextlib import contextmanager
from contextvars import ContextVar
from http.client import HTTPException
from urllib.parse import urlencode
from urllib.request import Request

if __package__:
    from .profiles import STORAGE
else:
    from profiles import STORAGE

URL = "https://tts.api.cloud.yandex.net/speech/v1/tts:synthesize"
VOICES = {
    "soft": ("marina", "friendly", "0.95"),
    "bright": ("jane", "good", "1.08"),
    "calm": ("marina", "neutral", "0.87"),
}
RATE = 16000
MAX_PCM = RATE * 2 * 30
TIMES = ContextVar("dialogue_times", default=None)


@contextmanager
def measure(stage):
    start = time.monotonic()
    try:
        yield
    finally:
        times = TIMES.get()
        if times is not None:
            times[stage] += (time.monotonic() - start) * 1000


def synthesize_wav(text, voice, context):
    speaker, emotion, speed = VOICES.get(voice, VOICES["soft"])
    data = urlencode({"text": text, "lang": "ru-RU", "voice": speaker,
                      "emotion": emotion, "speed": speed, "format": "lpcm",
                      "sampleRateHertz": RATE}).encode()
    request = Request(URL, data=data, headers={
        "Authorization": f"Bearer {context.token['access_token']}",
        "Content-Type": "application/x-www-form-urlencoded",
        "x-data-logging-enabled": "false",
    })
    with STORAGE.open(request, timeout=3) as reply:
        pcm = reply.read(MAX_PCM + 1)
    if not pcm or len(pcm) > MAX_PCM or len(pcm) % 2:
        raise ValueError("Invalid PCM size")
    output = io.BytesIO()
    with wave.open(output, "wb") as wav:
        wav.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
        wav.writeframes(pcm)
    return output.getvalue()


def synthesize(text, voice, context):
    return base64.b64encode(synthesize_wav(text, voice, context)).decode("ascii")


def include_audio(result, settings, context):
    if os.getenv("TOY_TTS_ENABLED") != "1" or not result.get("say"):
        return
    times = TIMES.get()
    try:
        with measure("tts_ms"):
            result["audio_wav"] = synthesize(result["say"], settings["voice"], context)
        if times is not None:
            times["tts"] = "ok"
    except (OSError, ValueError, TypeError, KeyError, HTTPException, wave.Error):
        if times is not None:
            times["tts"] = "fallback"


def measured_dialogue(callback, event, context):
    times = dict.fromkeys(("stt_ms", "profile_ms", "generation_ms", "tts_ms", "total_ms"), 0.0)
    times["tts"] = "skipped"
    token = TIMES.set(times)
    try:
        with measure("total_ms"):
            return callback(event, context)
    finally:
        TIMES.reset(token)
        print(json.dumps({"event": "toy_dialogue_timing", **{
            key: round(value, 1) if isinstance(value, float) else value
            for key, value in times.items()
        }}))
