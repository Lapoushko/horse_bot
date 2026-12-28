import argparse
import hashlib
import json
import hmac
import re
import secrets
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
from zipfile import ZipFile

from mobile_api import ADMIN, DEVICE_ID, HISTORY_PATH, PAIR_PATHS, SITE_PATHS, RECOGNIZE, ROUTES, encode

ACCOUNT = "esp32-mobile-invoker"
FUNCTION = "esp32-mobile-api"
GATEWAY = "esp32-mobile-gateway"
USERNAME = "owner-demo"
PROFILE = "demo-light"


def yc(*args, folder=None):
    command = ["yc", *args, "--format", "json"]
    if folder:
        command += ["--folder-id", folder]
    result = subprocess.run(command, stdout=subprocess.PIPE, timeout=180, encoding="utf-8-sig")
    if result.returncode:
        # Keep session keys and verifiers out of any diagnostic command.
        raise RuntimeError(f"Ошибка yc в операции {' '.join(args[:4])}.")
    return json.loads(result.stdout) if result.stdout.strip() else None


def resource(commands, name, folder, *settings):
    current = next((item for item in yc(*commands, "list", folder=folder) if item["name"] == name), None)
    if current is None:
        current = yc(*commands, "create", "--name", name, *settings, folder=folder)
    return current


def grant(function, account):
    subject = {"id": account, "type": "serviceAccount"}
    role = "functions.functionInvoker"
    bindings = yc("serverless", "function", "list-access-bindings", "--id", function) or []
    if not any(item["role_id"] == role and item["subject"] == subject for item in bindings):
        yc("serverless", "function", "add-access-binding", "--id", function,
           "--role", role, "--subject", f"serviceAccount:{account}")


def gateway_spec(function, account):
    routes = [("GET", "/health"), ("POST", "/v1/auth/login"), ("GET", "/v1/profiles"), *ROUTES]
    routes.extend(("POST", path) for path in PAIR_PATHS + SITE_PATHS)
    routes.append(("DELETE", HISTORY_PATH))
    paths = {}
    for method, path in routes:
        paths.setdefault(path, {})[method.lower()] = {
            "responses": {"200": {"description": "JSON response"}},
            "x-yc-apigateway-integration": {
                "type": "cloud_functions", "function_id": function,
                "service_account_id": account, "payload_format_version": "1.0",
            },
        }
    return {"openapi": "3.0.0", "info": {"title": "ESP32 Toy Mobile", "version": "1.0"}, "paths": paths}


def request(url, data=None, token=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["X-Toy-Session"] = token
    body = json.dumps(data).encode() if data is not None else None
    try:
        with urlopen(Request(url, data=body, headers=headers), timeout=12) as result:
            return result.status, json.load(result)
    except HTTPError as error:
        with error:
            return error.code, {}


def verify(base, password, device_id=None, device_key=None):
    for delay in (0, 3, 5, 8, 12):
        time.sleep(delay)
        try:
            if request(base + "/health")[0] == 200:
                break
        except (URLError, TimeoutError, ValueError):
            continue
    else:
        raise RuntimeError("HTTPS-шлюз пока не отвечает на /health.")
    status, session = request(base + "/v1/auth/login", {"username": USERNAME, "password": password})
    if status != 200:
        raise RuntimeError(f"Вход вернул HTTP {status}.")
    token = session["access_token"]
    checks = [
        request(base + "/v1/profiles")[0] == 401,
        request(base + "/v1/profiles", token=token) == (200, {"profiles": [PROFILE]}),
        request(base + "/v1/preferences?profile_id=demo-dance", token=token)[0] == 403,
        request(base + f"/v1/preferences?profile_id={PROFILE}", token=token)[0] == 200,
    ]
    if not all(checks):
        raise RuntimeError(f"Проверки приватности и чтения настроек: {checks}")

    if device_id is not None:
        verifier = secrets.token_bytes(32)
        status, challenge = request(base + PAIR_PATHS[0], {
            "device_id": device_id, "verifier_hash": hashlib.sha256(verifier).hexdigest(),
        })
        if status != 200:
            raise RuntimeError(f"Начало привязки вернуло HTTP {status}.")
        proof = hmac.digest(bytes.fromhex(device_key),
                            f"esp32-toy-pair-v1:{device_id}:{challenge['nonce']}".encode("ascii"),
                            "sha256").hex()
        payload = {"challenge": challenge["challenge"], "verifier": verifier.hex(), "proof": proof}
        status, paired = request(base + PAIR_PATHS[1], payload)
        if status != 200 or paired.get("profiles") != [PROFILE]:
            raise RuntimeError(f"Подтверждение привязки вернуло HTTP {status}.")
        wrong = {**payload, "verifier": secrets.token_hex(32)}
        status, refreshed = request(base + PAIR_PATHS[2], {
            "refresh_token": paired["refresh_token"], "verifier": verifier.hex(),
        })
        if (request(base + PAIR_PATHS[1], wrong)[0] != 401
                or status != 200
                or request(base + "/v1/profiles", token=refreshed["access_token"]) != (200, {"profiles": [PROFILE]})):
            raise RuntimeError("Проверка изоляции привязки или обновления сеанса не прошла.")
        print("Проверены привязка тестового устройства и обновление сеанса.")


def key_file(device_id, path):
    if not DEVICE_ID.fullmatch(device_id):
        raise ValueError("ID устройства должен содержать только строчные латинские буквы, цифры и дефис.")
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("x", encoding="ascii") as output:
            output.write(secrets.token_hex(32) + "\n")
    key = path.read_text(encoding="ascii").strip()
    if not re.fullmatch(r"[0-9a-f]{64}", key):
        raise ValueError("В файле устройства ожидаются 64 строчных шестнадцатеричных символа.")
    return key


def deploy(device_id=None, device_key=None):
    if any(not re.fullmatch(r"[a-z0-9]{20}", url.rsplit("/", 1)[-1]) for url in (RECOGNIZE, ADMIN)) or ADMIN == RECOGNIZE:
        raise ValueError("Set distinct TOY_ADMIN_ID and TOY_RECOGNIZE_ID")
    expected = {url.rsplit("/", 1)[-1] for url in (RECOGNIZE, ADMIN)}
    originals = [yc("serverless", "function", "get", "--id", item) for item in sorted(expected)]
    folders = {item["folder_id"] for item in originals}
    if len(folders) != 1:
        raise RuntimeError("Прежние функции находятся в разных каталогах.")
    folder = folders.pop()
    account = resource(("iam", "service-account"), ACCOUNT, folder)["id"]
    function = resource(("serverless", "function"), FUNCTION, folder)["id"]
    for target in (*sorted(expected), function):
        grant(target, account)

    password = secrets.token_urlsafe(24)
    salt = secrets.token_bytes(16)
    digest = hashlib.scrypt(password.encode(), salt=salt, n=2**14, r=8, p=1).hex()
    accounts = {USERNAME: {"salt": salt.hex(), "digest": digest, "profiles": [PROFILE]}}
    variables = f"TOY_RECOGNIZE_ID={RECOGNIZE.split('/')[-1]},TOY_ADMIN_ID={ADMIN.split('/')[-1]},TOY_SESSION_KEY={secrets.token_hex(32)},TOY_ACCOUNTS={encode(json.dumps(accounts).encode())}"
    if device_id is not None:
        devices = {device_id: {"key": device_key, "profiles": [PROFILE], "owner": USERNAME}}
        variables += ",TOY_DEVICES=" + encode(json.dumps(devices).encode())
    with tempfile.TemporaryDirectory(prefix="esp32-mobile-") as directory:
        bundle = Path(directory) / "server.zip"
        with ZipFile(bundle, "w") as archive:
            archive.write(Path(__file__).with_name("mobile_api.py"), "mobile_api.py")
            archive.write(Path(__file__).with_name("dialogue_memory.py"), "dialogue_memory.py")
        yc("serverless", "function", "version", "create", "--function-id", function,
           "--runtime", "python314", "--entrypoint", "mobile_api.handler",
           "--memory", "128m", "--execution-timeout", "35s", "--service-account-id", account,
           "--source-path", str(bundle), "--environment", variables)
        spec = Path(directory) / "openapi.json"
        spec.write_text(json.dumps(gateway_spec(function, account)), encoding="utf-8")
        gateway = next((item for item in yc("serverless", "api-gateway", "list", folder=folder)
                        if item["name"] == GATEWAY), None)
        if gateway is None:
            gateway = yc("serverless", "api-gateway", "create", "--name", GATEWAY,
                         "--spec", str(spec), folder=folder)
        else:
            gateway = yc("serverless", "api-gateway", "update", "--id", gateway["id"], "--spec", str(spec))
    base = "https://" + gateway["domain"]
    print(f"HTTPS: {base}\nЛогин: {USERNAME}\nПароль: {password}", flush=True)
    verify(base, password, device_id, device_key)
    print("Проверены HTTPS, вход, запрет доступа к другому профилю и чтение настроек.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Publish the ESP32 mobile test API in the esp32-toy folder.")
    parser.add_argument("--deploy", action="store_true", required=True)
    parser.add_argument("--pair-device", help="ID одного тестового устройства")
    parser.add_argument("--device-key-file", type=Path, help="Путь к локальному файлу ключа прошивки")
    args = parser.parse_args()
    if bool(args.pair_device) != bool(args.device_key_file):
        parser.error("--pair-device и --device-key-file указываются вместе")
    try:
        key = key_file(args.pair_device, args.device_key_file) if args.pair_device else None
        deploy(args.pair_device, key)
    except (RuntimeError, ValueError, KeyError, OSError, subprocess.TimeoutExpired) as error:
        print(f"Развёртывание остановлено: {error}", file=sys.stderr)
        sys.exit(1)
