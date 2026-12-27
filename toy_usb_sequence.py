import argparse
import json
from time import monotonic

from sequence_server.profiles import command_steps, validate_steps
from toy_commands_sequence import PROFILES, RECOGNIZE_URL, ServiceError, cloud_call, iam_token


DEMO_STEPS = [["dance", "blink"], ["blink"]]
BAUD_RATE = 115200
MAX_STEPS = 16
MAX_LINE_BYTES = 511


def fetch_steps(profile, phrase):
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
    parser.add_argument("--profile", choices=sorted(PROFILES), default="demo-light")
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
