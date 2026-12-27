import argparse
import json
from time import monotonic

import os
import subprocess
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, Request, build_opener

SUPPORTED_ACTIONS = {"dance", "blink"}

def validate_steps(steps):
    if not isinstance(steps, list) or not steps:
        raise ValueError("Add at least one step")
    for step in steps:
        if not isinstance(step, list) or not step:
            raise ValueError("Choose at least one action in each step")
        if any(not isinstance(action, str) or action not in SUPPORTED_ACTIONS for action in step):
            raise ValueError("Unsupported action")
        if len(set(step)) != len(step):
            raise ValueError("Use each action only once per step")
    return steps


def command_steps(command):
    if "steps" in command:
        return validate_steps(command["steps"])
    return validate_steps([[command.get("action")]])


class ServiceError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


CLOUD_HTTP = build_opener(NoRedirect())


def iam_token():
    try:
        result = subprocess.run(
            ["yc", "iam", "create-token"],
            capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=40,
        )
    except FileNotFoundError as error:
        raise RuntimeError("Команда yc не найдена в PATH.") from error
    except subprocess.TimeoutExpired as error:
        raise RuntimeError("Yandex Cloud не ответил на запрос авторизации.") from error
    token = result.stdout.strip()
    if result.returncode or len(token.split()) != 1:
        raise RuntimeError("Не удалось получить IAM-токен. Проверь вход через yc init.")
    return token


def cloud_call(url, method, token, data=None):
    body = json.dumps(data, ensure_ascii=False).encode("utf-8") if data is not None else None
    headers = {"Authorization": f"Bearer {token}"}
    if body is not None:
        headers["Content-Type"] = "application/json; charset=utf-8"
    request = Request(url, method=method, headers=headers, data=body)
    try:
        with CLOUD_HTTP.open(request, timeout=32) as reply:
            result = json.load(reply)
        if not isinstance(result, dict):
            raise ValueError("Expected object")
        return result
    except HTTPError as error:
        if error.code in (401, 403):
            raise ServiceError(
                error.code, "Yandex Cloud отклонил запрос. Проверь свой вход через yc init и перезапусти страницу настроек."
            ) from error
        if error.code == 409:
            raise ServiceError(409, "Профиль обновился. Попробуй сохранить ещё раз.") from error
        raise ServiceError(error.code, f"Функция Yandex Cloud вернула HTTP {error.code}.") from error
    except (URLError, TimeoutError, ValueError) as error:
        raise ServiceError(502, "Не удалось получить ответ от Yandex Cloud.") from error


DEMO_STEPS = [["dance", "blink"], ["blink"]]
BAUD_RATE = 115200
MAX_STEPS = 16
MAX_LINE_BYTES = 511


def fetch_steps(profile, phrase):
    RECOGNIZE_URL = os.environ.get("TOY_RECOGNIZE_URL", "")
    if not RECOGNIZE_URL.startswith("https://"):
        raise ValueError("Set TOY_RECOGNIZE_URL to a trusted HTTPS endpoint or use --demo")
    result = cloud_call(
        RECOGNIZE_URL, "POST", iam_token(), {"profile_id": profile, "text": phrase}
    )
    if result.get("status") != "execute":
        raise RuntimeError(result.get("say") or "Сервер не вернул план для этой фразы.")
    return command_steps(result)


def encode_plan(steps):
    validate_steps(steps)
    if len(steps) > MAX_STEPS:
        raise ValueError(f"В тестовой прошивке помещается до {MAX_STEPS} шагов.")
    line = json.dumps({"steps": steps}, separators=(",", ":")).encode("ascii")
    if len(line) > MAX_LINE_BYTES:
        raise ValueError("План не помещается в одну строку для ESP32.")
    return line + b"\n"


def read_lines(port, seconds):
    deadline = monotonic() + seconds
    pending = bytearray()
    while monotonic() < deadline:
        chunk = port.readline()
        if not chunk:
            continue
        pending.extend(chunk)
        if chunk.endswith(b"\n"):
            yield pending.decode("utf-8", errors="replace").strip()
            pending.clear()


def wait_until_ready(port):
    port.reset_input_buffer()
    for _ in range(5):
        port.write(b"PING\n")
        if any(line == "PONG" for line in read_lines(port, 0.6)):
            return
    raise RuntimeError("ESP32 не ответила на PING. Проверь порт и версию скетча.")


def send_plan(port, steps):
    payload = encode_plan(steps)
    wait_until_ready(port)
    port.write(payload)
    expected_ack = f"ACK steps={len(steps)}"
    acknowledged = False
    for line in read_lines(port, len(steps) * 3 + 5):
        if not line:
            continue
        print(line, flush=True)
        if line.startswith("ERR "):
            raise RuntimeError(f"ESP32 отклонила план ({line}).")
        if line == expected_ack:
            acknowledged = True
        if line == "PLAN DONE" and acknowledged:
            return
    expected = "PLAN DONE" if acknowledged else expected_ack
    raise RuntimeError(f"Истекло время ожидания {expected}.")


def main():
    parser = argparse.ArgumentParser(description="Отправка плана игрушке ESP32 по USB.")
    parser.add_argument("--port", required=True, help="Порт ESP32, например COM6.")
    parser.add_argument("--profile", default="demo-light")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--text", default="Световой танец", help="Фраза для сервера.")
    mode.add_argument("--demo", action="store_true", help="Использовать план без сети.")
    args = parser.parse_args()

    try:
        from serial import Serial, SerialException
    except ImportError:
        parser.exit(1, "Установи pyserial командой python -m pip install pyserial.\n")

    try:
        steps = DEMO_STEPS if args.demo else fetch_steps(args.profile, args.text)
        print(f"План для {args.port}: {json.dumps(steps, ensure_ascii=False)}", flush=True)
        port = Serial(port=None, baudrate=BAUD_RATE, timeout=0.15, write_timeout=2)
        port.dtr = False
        port.rts = False
        port.port = args.port
        with port:
            send_plan(port, steps)
    except SerialException as error:
        parser.exit(1, f"Ошибка USB: {error}\nПроверь порт и закрой Serial Monitor в Arduino IDE.\n")
    except (RuntimeError, ValueError, ServiceError) as error:
        parser.exit(1, f"Ошибка: {error}\n")


if __name__ == "__main__":
    main()
