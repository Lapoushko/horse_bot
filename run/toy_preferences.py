"""Edit voice and style for a prototype profile from Windows PowerShell."""

import argparse
import json
import os
import shutil
import subprocess
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

ADMIN_URL = "https://functions.yandexcloud.net/" + os.getenv("TOY_ADMIN_ID", "missing-TOY_ADMIN_ID")
STYLE_NAMES = {
    "neutral": "Нейтральный",
    "friendly": "Дружелюбный",
    "calm": "Спокойный",
    "playful": "Игривый",
    "concise": "Краткий",
}

LIST_VOICES = """
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Speech
$engine = New-Object System.Speech.Synthesis.SpeechSynthesizer
try {
    $items = @($engine.GetInstalledVoices() | Where-Object { $_.Enabled } | ForEach-Object {
        @{ name = $_.VoiceInfo.Name; culture = $_.VoiceInfo.Culture.Name }
    })
    ConvertTo-Json -InputObject $items -Compress
} finally {
    $engine.Dispose()
}
"""

PREVIEW = """
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Speech
$engine = New-Object System.Speech.Synthesis.SpeechSynthesizer
try {
    $installed = @($engine.GetInstalledVoices() | Where-Object { $_.Enabled })
    if ($env:TOY_PREVIEW_VOICE -eq 'default') {
        $chosen = $installed | Where-Object { $_.VoiceInfo.Culture.Name -eq 'ru-RU' } |
            Select-Object -First 1
    } else {
        $chosen = $installed | Where-Object { $_.VoiceInfo.Name -ceq $env:TOY_PREVIEW_VOICE } |
            Select-Object -First 1
    }
    if (-not $chosen) { exit 2 }
    $engine.SelectVoice($chosen.VoiceInfo.Name)
    $engine.Speak($env:TOY_PREVIEW_TEXT)
} finally {
    $engine.Dispose()
}
"""


class DirectRequest(HTTPRedirectHandler):
    def redirect_request(self, request, stream, code, message, headers, url):
        return None


def local_powershell(code, values=None):
    return subprocess.run(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", code],
        env={**os.environ, **(values or {})},
        capture_output=True,
        encoding="utf-8-sig",
        errors="replace",
        timeout=20,
        check=True,
    ).stdout


def admin(token, url, profile, preferences=None):
    headers = {"Authorization": f"Bearer {token}"}
    if preferences is None:
        url += "?" + urlencode({"resource": "preferences", "profile_id": profile})
        data, method = None, "GET"
    else:
        headers["Content-Type"] = "application/json; charset=utf-8"
        data = json.dumps(
            {"resource": "preferences", "profile_id": profile, **preferences},
            ensure_ascii=False,
        ).encode("utf-8")
        method = "PUT"
    request = Request(url, data=data, headers=headers, method=method)
    try:
        with build_opener(DirectRequest()).open(request, timeout=35) as reply:
            return json.load(reply)
    except HTTPError as error:
        with error:
            details = error.read(2048).decode("utf-8", "replace")
        raise RuntimeError(f"Функция настроек вернула HTTP {error.code}. {details}") from error


def choose(title, options, selected):
    print(f"\n{title}")
    for number, (value, label) in enumerate(options.items(), 1):
        marker = " (выбрано)" if selected == value else ""
        print(f"  {number}. {label}{marker}")
    while True:
        answer = input("Номер, Enter — оставить выбранное: ").strip()
        if not answer:
            return selected
        if answer.isascii() and answer.isdecimal() and len(answer) <= len(str(len(options))):
            number = int(answer)
            if 1 <= number <= len(options):
                return list(options)[number - 1]
        print("Выбери номер из списка.")


def edit(url, profile):
    cli = shutil.which("yc")
    if not cli:
        raise RuntimeError("Команда yc не найдена. Запусти скрипт из PowerShell с настроенным Yandex Cloud CLI.")
    token = subprocess.run(
        [cli, "iam", "create-token"], capture_output=True, text=True, timeout=30, check=True
    ).stdout.strip()
    if not token:
        raise RuntimeError("Команда yc не вернула IAM-токен.")
    saved = admin(token, url, profile)
    installed = json.loads(local_powershell(LIST_VOICES))
    russian = next((voice["name"] for voice in installed if voice["culture"] == "ru-RU"), None)
    automatic = russian or "русский голос Windows не найден"
    voices = {"default": f"Автоматически — {automatic}"}
    voices.update({
        voice["name"]: f'{voice["name"]} ({voice["culture"]})'
        for voice in installed
    })
    if saved["voice"] not in voices:
        voices[saved["voice"]] = f'{saved["voice"]} (нет на этом ПК)'

    print(f"Профиль {profile}")
    candidate = {"voice": saved["voice"], "style": saved["style"]}
    while True:
        print(f'\nГолос — {voices[candidate["voice"]]}')
        print(f'Стиль — {STYLE_NAMES[candidate["style"]]}')
        print("  1. Выбрать голос\n  2. Выбрать стиль\n  3. Послушать голос\n  4. Сохранить\n  0. Выйти")
        action = input("Действие: ").strip()
        if action == "1":
            candidate["voice"] = choose("Голос", voices, candidate["voice"])
        elif action == "2":
            candidate["style"] = choose("Стиль общения", STYLE_NAMES, candidate["style"])
        elif action == "3":
            try:
                local_powershell(PREVIEW, {
                    "TOY_PREVIEW_VOICE": candidate["voice"],
                    "TOY_PREVIEW_TEXT": "Привет! Так будет звучать мой голос.",
                })
            except subprocess.CalledProcessError:
                print("Этот голос недоступен для прослушивания на текущем ПК.")
        elif action == "4":
            saved = admin(token, url, profile, candidate)
            print(f'Настройки сохранены для {saved["profile_id"]}.')
            return
        elif action == "0":
            return


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="demo-light")
    parser.add_argument("--url", default=ADMIN_URL)
    args = parser.parse_args()
    target = urlsplit(args.url)
    if (
        target.scheme != "https"
        or target.netloc != "functions.yandexcloud.net"
        or not target.path.strip("/")
        or target.query
        or target.fragment
    ):
        parser.error("--url должен содержать HTTPS-ссылку на функцию Yandex Cloud")
    try:
        edit(args.url, args.profile)
    except subprocess.CalledProcessError as error:
        print(f"Команда завершилась с ошибкой. Проверь yc и наличие голосов Windows. Код {error.returncode}.")
        return 1
    except (TimeoutError, subprocess.TimeoutExpired, URLError, OSError, ValueError, KeyError, RuntimeError) as error:
        print(error)
        return 1
    except (KeyboardInterrupt, EOFError):
        print("\nВыход из редактора.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
