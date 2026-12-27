import argparse
import json
import msvcrt
import os
import subprocess
import sys
from collections import deque
from pathlib import Path
from time import monotonic, sleep
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

from vosk import KaldiRecognizer, Model, SetLogLevel




from contextvars import ContextVar as _ToyContextVar

_toy_pending_voice = _ToyContextVar("toy_pending_voice", default="default")


def _toy_reply_mapping(message):
    speech = message.get("speech")
    voice = speech.get("voice") if isinstance(speech, dict) else None
    _toy_pending_voice.set(voice if isinstance(voice, str) and voice else "default")
    return message


def _toy_take_voice():
    voice = _toy_pending_voice.get()
    _toy_pending_voice.set("default")
    return voice


FUNCTION_URL = "https://functions.yandexcloud.net/" + os.getenv("TOY_RECOGNIZE_ID", "missing-TOY_RECOGNIZE_ID")
DEFAULT_MODEL = (
    Path.home() / "Downloads" / "vosk-ru" / "vosk-model-small-ru-0.22"
)
RECORD_SECONDS = 6
MAX_HISTORY_MESSAGES = 4
SAY_COMMAND = "\n$ErrorActionPreference = 'Stop'\nAdd-Type -AssemblyName System.Speech\n$voice = New-Object System.Speech.Synthesis.SpeechSynthesizer\ntry {\n    $russian = $voice.GetInstalledVoices() |\n        Where-Object { $_.Enabled -and $_.VoiceInfo.Culture.Name -eq 'ru-RU' } |\n        Select-Object -First 1\n    $toyWanted = $env:TOY_SAY_VOICE\n    if ($toyWanted -and $toyWanted -ne 'default') {\n        $toyInstalled = $voice.GetInstalledVoices() | Where-Object {\n            $_.Enabled -and $_.VoiceInfo.Name -ceq $toyWanted\n        } | Select-Object -First 1\n        if ($toyInstalled) { $russian = $toyInstalled }\n    }\n    if (-not $russian) { exit 2 }\n    $voice.SelectVoice($russian.VoiceInfo.Name)\n    $voice.Speak($env:TOY_SAY_TEXT)\n} finally {\n    $voice.Dispose()\n}\n"


def iam_token():
    try:
        result = subprocess.run(
            ["yc", "iam", "create-token"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=30,
            check=False,
        )
    except FileNotFoundError as error:
        raise RuntimeError("Команда yc не найдена в PATH.") from error
    except subprocess.TimeoutExpired as error:
        raise RuntimeError("Yandex Cloud не ответил на запрос авторизации.") from error

    token = result.stdout.strip()
    if result.returncode or not token or len(token.split()) != 1:
        raise RuntimeError("Не удалось получить IAM-токен. Проверь вход через yc init.")
    return token


def microphone_audio(sd, sample_rate, device=None):
    remaining = sample_rate * RECORD_SECONDS
    with sd.RawInputStream(
        device=device, samplerate=sample_rate, channels=1, dtype="int16"
    ) as stream:
        print(f"Говори сейчас. Запись идёт {RECORD_SECONDS} секунд.", flush=True)
        while remaining:
            frames = min(remaining, 4000)
            data, overflowed = stream.read(frames)
            if overflowed:
                raise RuntimeError("Микрофон пропустил часть записи. Попробуй ещё раз.")
            yield bytes(data)
            remaining -= frames


def recognize(model, sample_rate, chunks):
    recognizer = KaldiRecognizer(model, sample_rate)
    parts = []
    for data in chunks:
        if recognizer.AcceptWaveform(data):
            parts.append(json.loads(recognizer.Result())["text"])
    parts.append(json.loads(recognizer.FinalResult())["text"])
    return " ".join(part for part in parts if part)


def route_text(text, profile, token, history):
    payload = json.dumps(
        {"profile_id": profile, "text": text, "mode": "dialogue", "history": list(history)},
        ensure_ascii=False,
    ).encode("utf-8")
    request = Request(
        FUNCTION_URL,
        data=payload,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json; charset=utf-8",
        },
        method="POST",
    )
    try:
        with urlopen(request, timeout=30) as reply:
            result = json.load(reply)
        if not isinstance(result, dict) or result.get("mode") != "dialogue":
            raise RuntimeError("На toy-recognize ещё не включён режим диалога.")
        return result
    except HTTPError as error:
        if error.code in (401, 403):
            raise RuntimeError(
                f"Сервер отклонил IAM-токен (HTTP {error.code}). Проверь вход через yc init."
            ) from error
        raise RuntimeError(f"Сервер вернул HTTP {error.code}.") from error
    except (URLError, TimeoutError, ValueError) as error:
        raise RuntimeError("Не удалось получить ответ от toy-recognize.") from error


def speak(text):
    try:
        playback = subprocess.Popen(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", SAY_COMMAND],
            env={**({**os.environ, "TOY_SAY_TEXT": text}), "TOY_SAY_VOICE": _toy_take_voice()},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            creationflags=subprocess.CREATE_NO_WINDOW,
        )
    except OSError:
        print("Не удалось запустить локальную озвучку.")
        return False

    console_input = sys.stdin.isatty()
    deadline = monotonic() + 30
    try:
        while playback.poll() is None:
            if console_input and msvcrt.kbhit() and msvcrt.getwch() in ("\r", "\n"):
                return True
            if monotonic() >= deadline:
                print("Локальная озвучка не завершилась вовремя.")
                return False
            sleep(0.04)
    finally:
        if playback.poll() is None:
            playback.terminate()
            try:
                playback.wait(timeout=3)
            except subprocess.TimeoutExpired as error:
                raise RuntimeError("Озвучка ещё не остановилась.") from error

    if playback.returncode == 2:
        print("Для озвучки установи русский голос в параметрах речи Windows.")
    elif playback.returncode:
        print("Windows не удалось озвучить ответ.")
    return False


def main():
    parser = argparse.ArgumentParser(description="Голосовой тест игрушки ESP32 на Windows.")
    parser.add_argument("--model", type=Path, default=DEFAULT_MODEL)
    parser.add_argument("--profile", choices=("demo-light", "demo-dance"), default="demo-light")
    parser.add_argument("--mic", type=int, help="Номер микрофона из списка --list-mics.")
    parser.add_argument("--list-mics", action="store_true", help="Показать микрофоны.")
    args = parser.parse_args()

    try:
        import sounddevice as sd
    except ImportError:
        parser.exit(1, "Установи sounddevice в том же окружении Python.\n")

    if args.list_mics:
        for number, device in enumerate(sd.query_devices()):
            if device["max_input_channels"]:
                host = sd.query_hostapis(device["hostapi"])["name"]
                print(f"{number}: {device['name']} ({host})")
        return

    if not (args.model / "am" / "final.mdl").is_file():
        parser.exit(1, f"Папка модели Vosk не найдена: {args.model}\n")

    try:
        device = sd.query_devices(args.mic, kind="input")
        sample_rate = int(device["default_samplerate"])
        sd.check_input_settings(
            device=args.mic, channels=1, dtype="int16", samplerate=sample_rate
        )
        print(f"Микрофон: {device['name']} ({sample_rate} Гц).")
        print("Загружаю модель Vosk…", flush=True)
        SetLogLevel(-1)
        model = Model(str(args.model))
        token = iam_token()
    except (sd.PortAudioError, OSError, RuntimeError, ValueError) as error:
        parser.exit(1, f"Ошибка запуска: {error}\n")
    except (KeyboardInterrupt, EOFError):
        return

    history = deque(maxlen=MAX_HISTORY_MESSAGES)
    record_now = False
    print(f"Профиль {args.profile}. Enter во время ответа прерывает озвучку.")
    print("Для выхода введи q. Для новой темы введи r.")
    while True:
        try:
            if not record_now:
                answer = input("\nНажми Enter, чтобы начать запись: ").strip().casefold()
                if answer == "q":
                    return
                if answer == "r":
                    history.clear()
                    print("Начат новый разговор.")
                    continue
                if answer:
                    continue
            record_now = False
            text = recognize(model, sample_rate, microphone_audio(sd, sample_rate, args.mic))
            if not text:
                print("Фраза не распознана.")
                continue
            print(f"Vosk: {text}")
            result = route_text(text, args.profile, token, history)
            if result.get("action"):
                print(f"Действие: {result['action']}")
            elif result.get("steps"):
                for number, step in enumerate(result["steps"], start=1):
                    together = " + ".join(step)
                    print(f"Шаг {number}: {together}")
            if _toy_reply_mapping(result).get("say"):
                reply = _toy_reply_mapping(result)["say"]
                print(reply)
                record_now = speak(reply)
                if result["status"] == "chat":
                    if record_now:
                        reply += "\nОзвучивание ответа было прервано."
                    history.extend((
                        {"role": "user", "text": text},
                        {"role": "assistant", "text": reply},
                    ))
            elif result.get("status") == "ignored":
                print("Фраза пропущена.")
        except (KeyboardInterrupt, EOFError):
            print("\nТест завершён.")
            return
        except (sd.PortAudioError, RuntimeError) as error:
            print(f"Ошибка: {error}")


if __name__ == "__main__":
    main()
