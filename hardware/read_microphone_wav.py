import argparse
import base64
from pathlib import Path
from time import monotonic
import wave

from serial import Serial, SerialException


def wait_for(port, matches, timeout=None):
    deadline = None if timeout is None else monotonic() + timeout
    pending = bytearray()
    while deadline is None or monotonic() < deadline:
        pending.extend(port.readline())
        if not pending.endswith(b"\n"):
            continue
        line = pending.decode("utf-8", errors="replace").strip()
        pending.clear()
        if line.startswith("MIC ERR "):
            raise RuntimeError(line)
        if matches(line):
            return line
    raise TimeoutError("Плата не ответила на команду микрофона.")


def command(port, text, matches):
    port.write((text + "\n").encode("ascii"))
    return wait_for(port, matches, timeout=2)


def is_status(line):
    return line.startswith("MIC ") and " armed=" in line and " samples=" in line


def parse_status(line):
    _, state, *values = line.split()
    return state, dict(value.split("=", 1) for value in values)


def download(port, recording_id, sample_count):
    pcm = bytearray()
    while len(pcm) < sample_count * 2:
        offset = len(pcm) // 2
        prefix = f"MIC DATA {recording_id} {offset} "
        line = command(port, f"MIC READ {recording_id} {offset}", lambda line: line.startswith(prefix))
        chunk = base64.b64decode(line[len(prefix):], validate=True)
        if not chunk or len(chunk) % 2 or len(pcm) + len(chunk) > sample_count * 2:
            raise RuntimeError("Плата вернула некорректный блок PCM.")
        pcm.extend(chunk)
    return pcm


def record(port):
    for _ in range(4):
        try:
            state, _ = parse_status(command(port, "MIC STATUS", is_status))
            break
        except TimeoutError:
            continue
    else:
        raise RuntimeError("Проверь COM-порт и версию прошивки.")

    if state == "recording":
        raise RuntimeError("Уже идёт запись. Сначала останови её кнопкой или командой MIC STOP.")

    command(port, "MIC ARM", lambda line: is_status(line) and " armed=1 " in line)
    try:
        print("Нажми внешнюю кнопку, чтобы начать запись.", flush=True)
        _, start = parse_status(wait_for(port, lambda line: line.startswith("MIC recording ")))
        print(f"Идёт запись. Нажми кнопку ещё раз для остановки. "
              f"В буфере {int(start['capacity']) / int(start['rate']):g} сек.", flush=True)
        line = wait_for(
            port,
            lambda line: is_status(line)
            and line.split()[1] in {"ready", "full", "error"}
            and parse_status(line)[1]["id"] == start["id"],
        )
        state, status = parse_status(line)
        if state == "error" or int(status["samples"]) == 0:
            raise RuntimeError("ESP32 не получила запись с микрофона.")
        if state == "full":
            print("Буфер заполнен. Сохраняю записанную часть.", flush=True)
        print("Загружаю запись по USB…", flush=True)
        return int(status["rate"]), download(port, status["id"], int(status["samples"]))
    finally:
        for text in ("MIC STOP", "MIC DISARM"):
            try:
                command(port, text, is_status)
            except (TimeoutError, RuntimeError, SerialException):
                pass


def main():
    parser = argparse.ArgumentParser(description="Запись с CU21 по кнопке и выгрузка в WAV.")
    parser.add_argument("--port", required=True, help="COM-порт ESP32.")
    parser.add_argument("output", type=Path, help="Имя нового WAV-файла.")
    args = parser.parse_args()
    if args.output.exists():
        parser.exit(1, f"Файл уже существует: {args.output}\n")
    port = Serial(baudrate=115200, timeout=0.15, write_timeout=2)
    port.dtr = False
    port.rts = False
    port.port = args.port
    try:
        with port:
            rate, pcm = record(port)
        with args.output.open("xb") as file, wave.open(file, "wb") as wav:
            wav.setparams((1, 2, rate, 0, "NONE", "not compressed"))
            wav.writeframes(pcm)
    except KeyboardInterrupt:
        parser.exit(130, "\nПроверка прервана.\n")
    except (OSError, RuntimeError, ValueError) as error:
        parser.exit(1, f"Ошибка: {error}\n")
    print(f"Сохранено {len(pcm) / (2 * rate):.2f} сек. в {args.output}")


if __name__ == "__main__":
    main()
