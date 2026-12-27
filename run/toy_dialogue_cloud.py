"""Windows microphone client using the existing SpeechKit path in toy-recognize."""

import argparse
import base64
import json
import os
import re
import shutil
import subprocess
import sys
import time
from array import array
from collections import deque
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, Request, build_opener

DEFAULT_URL = "https://functions.yandexcloud.net/" + os.getenv("TOY_RECOGNIZE_ID", "missing-TOY_RECOGNIZE_ID")
SAMPLE_RATE = 16_000
ACTION_SECONDS = {"dance": 3, "blink": 1}

SPEAK_SCRIPT = """
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Speech
$engine = New-Object System.Speech.Synthesis.SpeechSynthesizer
try {
    $voices = @($engine.GetInstalledVoices() | Where-Object { $_.Enabled })
    $voice = $null
    if ($env:TOY_SAY_VOICE -and $env:TOY_SAY_VOICE -ne 'default') {
        $voice = $voices | Where-Object { $_.VoiceInfo.Name -ceq $env:TOY_SAY_VOICE } |
            Select-Object -First 1
    }
    if (-not $voice) {
        $voice = $voices | Where-Object { $_.VoiceInfo.Culture.Name -eq 'ru-RU' } |
            Select-Object -First 1
    }
    if (-not $voice) { exit 2 }
    $engine.SelectVoice($voice.VoiceInfo.Name)
    $engine.Speak($env:TOY_SAY_TEXT)
} finally {
    $engine.Dispose()
}
"""


class DirectRequest(HTTPRedirectHandler):
    def redirect_request(self, request, stream, code, message, headers, url):
        return None


def pcm16_little_endian(recorded, input_rate):
    """Average each output sample's interval before converting to 16 kHz."""
    samples = array("h")
    samples.frombytes(recorded)
    if input_rate == SAMPLE_RATE:
        output = samples
    else:
        output = array("h")
        sample_index = 0
        available = SAMPLE_RATE
        for _ in range(len(samples) * SAMPLE_RATE // input_rate):
            ticks = input_rate
            total = 0
            while ticks:
                elapsed = min(ticks, available)
                total += samples[sample_index] * elapsed
                ticks -= elapsed
                available -= elapsed
                if not available:
                    sample_index += 1
                    available = SAMPLE_RATE
            output.append(int(total / input_rate))
    if sys.byteorder != "little":
        output.byteswap()
    return output.tobytes()


def record_audio(sound, device, seconds):
    info = sound.query_devices(device, "input")
    rate = int(info["default_samplerate"])
    print(f'Говори сейчас. Запись {seconds} с, микрофон {info["name"]}.', flush=True)
    with sound.RawInputStream(samplerate=rate, device=device, channels=1, dtype="int16") as stream:
        samples, overflowed = stream.read(rate * seconds)
    if overflowed:
        raise RuntimeError("В записи пропали сэмплы. Попробуй ещё раз.")
    return pcm16_little_endian(samples, rate)


def iam_token(yc_path):
    result = subprocess.run(
        [yc_path, "iam", "create-token"],
        capture_output=True, timeout=30, encoding="utf-8-sig", errors="replace",
    )
    token = result.stdout.strip()
    if result.returncode or not token or any(char.isspace() for char in token):
        raise RuntimeError("Команда yc iam create-token не выдала токен. Проверь профиль Yandex Cloud CLI.")
    return token


def post_audio(opener, url, token, profile, audio, history):
    if not audio or len(audio) > 160_000 or len(audio) % 2:
        raise RuntimeError("Клиенту нужен моно PCM16 длительностью от одного сэмпла до пяти секунд.")
    payload = {
        "profile_id": profile,
        "mode": "dialogue",
        "audio": base64.b64encode(audio).decode("ascii"),
        "history": list(history),
    }
    request = Request(
        url, data=json.dumps(payload, ensure_ascii=False).encode("utf-8"), method="POST",
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json; charset=utf-8"},
    )
    with opener.open(request, timeout=40) as response:
        result = json.load(response)
    if not isinstance(result, dict):
        raise RuntimeError("Сервер вернул неожиданный формат ответа.")
    return result


def error_summary(error):
    with error:
        body = error.read(2048)
    try:
        data = json.loads(body)
    except ValueError:
        data = None
    details = []
    if isinstance(data, dict):
        for key in ("error", "reason", "upstream_status", "finish_reason"):
            value = data.get(key)
            if isinstance(value, (str, int)) and len(str(value)) <= 200:
                details.append(f"{key}={value}")
    return f"HTTP {error.code}" + (" · " + " · ".join(details) if details else "")


def simulate_plan(result):
    steps = result.get("steps")
    if not steps and result.get("action"):
        steps = [[result["action"]]]
    if not isinstance(steps, list) or not steps or any(
        not isinstance(step, list) or not step or
        any(not isinstance(action, str) or action not in ACTION_SECONDS for action in step)
        for step in steps
    ):
        print("Сервер вернул план с неизвестным действием или неверным форматом.")
        return
    start = time.monotonic()
    for number, step in enumerate(steps, 1):
        for action in step:
            print(f"{time.monotonic() - start:.2f} с — шаг {number}, старт {action}")
        time.sleep(max(ACTION_SECONDS[action] for action in step))
        print(f"{time.monotonic() - start:.2f} с — шаг {number} завершён")


def speak(text, voice, keyboard):
    process = subprocess.Popen(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", SPEAK_SCRIPT],
        env={**os.environ, "TOY_SAY_VOICE": voice, "TOY_SAY_TEXT": text},
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        while process.poll() is None:
            if keyboard.kbhit() and keyboard.getwch() == "\r":
                return True
            time.sleep(0.03)
        if process.returncode:
            print("Озвучка Windows недоступна. Проверь голос в редакторе настроек.")
        return False
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait()


def dialogue(args, sound, keyboard, yc_path):
    history = deque(maxlen=4)
    opener = build_opener(DirectRequest())
    token = None
    next_recording = False
    device = int(args.device) if args.device and args.device.isdecimal() else args.device
    print(f"Профиль {args.profile}. Распознавание в Yandex SpeechKit.")
    print("Enter — говорить или прервать ответ. r — новая тема, q — выход.")
    while True:
        selection = "" if next_recording else input("\nНажми Enter, чтобы начать запись: ").strip().lower()
        next_recording = False
        if selection == "q":
            return
        if selection == "r":
            history.clear()
            print("История очищена.")
            continue
        if selection:
            continue
        try:
            if token is None:
                token = iam_token(yc_path)
            audio = record_audio(sound, device, args.seconds)
            try:
                result = post_audio(opener, args.url, token, args.profile, audio, history)
            except HTTPError as error:
                if error.code != 401:
                    raise
                error.close()
                token = iam_token(yc_path)
                result = post_audio(opener, args.url, token, args.profile, audio, history)
        except HTTPError as error:
            print(f"Ошибка сервера — {error_summary(error)}")
            continue
        except (RuntimeError, ValueError, OSError, URLError, subprocess.TimeoutExpired, sound.PortAudioError) as error:
            print(f"Ошибка — {error}")
            continue

        status = result.get("status")
        recognized = result.get("text") or ""
        print(f"SpeechKit: {recognized or '(речь не распознана)'}")
        if status == "execute":
            simulate_plan(result)
            continue
        reply = result.get("say")
        if status not in {"chat", "command_unknown"} or not isinstance(reply, str) or not reply:
            continue
        if status == "chat" and isinstance(recognized, str) and recognized.strip():
            history.extend((
                {"role": "user", "text": recognized[:300]},
                {"role": "assistant", "text": reply[:300]},
            ))
        settings = result.get("speech")
        voice = settings.get("voice") if isinstance(settings, dict) else None
        print(reply)
        try:
            next_recording = speak(reply, voice if isinstance(voice, str) else "default", keyboard)
        except OSError as error:
            print(f"Не удалось запустить озвучку Windows — {error}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="demo-light")
    parser.add_argument("--url", default=DEFAULT_URL)
    parser.add_argument("--seconds", type=int, choices=range(1, 6), default=5)
    parser.add_argument("--device", help="Имя или номер микрофона PortAudio")
    args = parser.parse_args()
    if not re.fullmatch(r"https://functions\.yandexcloud\.net/[a-z0-9]+", args.url):
        parser.error("--url должен содержать HTTPS-ссылку на функцию Yandex Cloud")
    if os.name != "nt":
        parser.error("Этот голосовой клиент рассчитан на Windows.")

    import msvcrt

    try:
        import sounddevice
    except ImportError:
        print("Установи sounddevice командой py -m pip install sounddevice")
        return 1
    yc_path = shutil.which("yc")
    if yc_path is None:
        print("Команда yc не найдена. Запусти клиент там, где работает Yandex Cloud CLI.")
        return 1
    try:
        dialogue(args, sounddevice, msvcrt, yc_path)
    except (KeyboardInterrupt, EOFError):
        print("\nВыход.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
