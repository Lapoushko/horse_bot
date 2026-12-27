import argparse
import json
import os
import subprocess
import wave
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

from vosk import KaldiRecognizer, Model, SetLogLevel


FUNCTION_URL = "https://functions.yandexcloud.net/" + os.getenv("TOY_RECOGNIZE_ID", "missing-TOY_RECOGNIZE_ID")
DEFAULT_MODEL = (
    Path.home() / "Downloads" / "vosk-ru" / "vosk-model-small-ru-0.22"
)
RECORD_SECONDS = 4
SAY_COMMAND = """
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Speech
$voice = New-Object System.Speech.Synthesis.SpeechSynthesizer
try {
    $russian = $voice.GetInstalledVoices() |
        Where-Object { $_.Enabled -and $_.VoiceInfo.Culture.Name -eq 'ru-RU' } |
        Select-Object -First 1
    if (-not $russian) { exit 2 }
    $voice.SelectVoice($russian.VoiceInfo.Name)
    $voice.Speak($env:TOY_SAY_TEXT)
} finally {
    $voice.Dispose()
}
"""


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
        print(f"Говори сейчас. Запись идёт {RECORD_SECONDS} секунды.", flush=True)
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


def check_microphone(sd, model, sample_rate, device, destination):
    if destination.exists():
        raise RuntimeError(f"Файл {destination} уже существует. Выбери другое имя.")

    input("Нажми Enter, чтобы записать диагностическую фразу: ")
    pcm = b"".join(microphone_audio(sd, sample_rate, device))
    with destination.open("xb") as file:
        with wave.open(file, "wb") as recording:
            recording.setparams((1, 2, sample_rate, 0, "NONE", "not compressed"))
            recording.writeframes(pcm)

    text = recognize(model, sample_rate, [pcm])
    print(f"Vosk: {text}" if text else "Фраза не распознана.")
    print(f"Запись для прослушивания: {destination.resolve()}")


def route_text(text, profile, token):
    payload = json.dumps(
        {"profile_id": profile, "text": text}, ensure_ascii=False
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
            return json.load(reply)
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
        result = subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", SAY_COMMAND],
            env={**os.environ, "TOY_SAY_TEXT": text},
            capture_output=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        print("Не удалось запустить локальную озвучку.")
        return
    if result.returncode == 2:
        print("Для озвучки установи русский голос в параметрах речи Windows.")
    elif result.returncode:
        print("Windows не удалось озвучить ответ.")


def main():
    parser = argparse.ArgumentParser(description="Голосовой тест игрушки ESP32 на Windows.")
    parser.add_argument("--model", type=Path, default=DEFAULT_MODEL)
    parser.add_argument("--profile", choices=("demo-light", "demo-dance"), default="demo-light")
    parser.add_argument("--mic", type=int, help="Номер микрофона из списка --list-mics.")
    parser.add_argument("--list-mics", action="store_true", help="Показать микрофоны.")
    parser.add_argument(
        "--check-mic", type=Path, metavar="WAV",
        help="Записать одну локальную пробу в новый WAV-файл и распознать её.",
    )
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
        if args.check_mic is not None:
            check_microphone(sd, model, sample_rate, args.mic, args.check_mic)
            return
        token = iam_token()
    except (sd.PortAudioError, OSError, RuntimeError, ValueError) as error:
        parser.exit(1, f"Ошибка запуска: {error}\n")
    except (KeyboardInterrupt, EOFError):
        return

    print(f"Профиль {args.profile}. Для выхода введи q.")
    while True:
        try:
            answer = input("\nНажми Enter, чтобы начать запись: ").strip().casefold()
            if answer == "q":
                return
            if answer:
                continue
            text = recognize(model, sample_rate, microphone_audio(sd, sample_rate, args.mic))
            if not text:
                print("Фраза не распознана.")
                continue
            print(f"Vosk: {text}")
            result = route_text(text, args.profile, token)
            if result.get("action"):
                print(f"Действие: {result['action']}")
            if result.get("say"):
                print(result["say"])
                speak(result["say"])
            elif result.get("status") == "ignored":
                print("Фраза пропущена.")
        except (KeyboardInterrupt, EOFError):
            print("\nТест завершён.")
            return
        except (sd.PortAudioError, RuntimeError) as error:
            print(f"Ошибка: {error}")


if __name__ == "__main__":
    main()
