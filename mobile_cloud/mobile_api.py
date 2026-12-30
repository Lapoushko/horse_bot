import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import HTTPRedirectHandler, Request, build_opener
from xml.etree import ElementTree

from dialogue_memory import Memory, messages

RECOGNIZE = "https://functions.yandexcloud.net/" + os.getenv("TOY_RECOGNIZE_ID", "missing-TOY_RECOGNIZE_ID")
ADMIN = "https://functions.yandexcloud.net/" + os.getenv("TOY_ADMIN_ID", "missing-TOY_ADMIN_ID")
ROUTES = {
    ("POST", "/v1/commands/resolve"): (RECOGNIZE, None),
    ("POST", "/v1/dialogue"): (RECOGNIZE, "dialogue"),
    ("GET", "/v1/commands"): (ADMIN, None),
    ("PUT", "/v1/commands"): (ADMIN, None),
    ("GET", "/v1/preferences"): (ADMIN, "preferences"),
    ("PUT", "/v1/preferences"): (ADMIN, "preferences"),
}
SESSION_SECONDS = 12 * 3600
PAIR_SECONDS = 120
REFRESH_SECONDS = 30 * 24 * 3600
SITE_PATHS = ("/v1/site/identity", "/v1/site/transcribe")
PAIR_PATHS = ("/v1/pairing/start", "/v1/pairing/finish", "/v1/auth/refresh")
HEX32 = re.compile(r"[0-9a-f]{64}")
DEVICE_ID = re.compile(r"[a-z0-9-]{1,48}")


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def response(status, data):
    return {"statusCode": status, "headers": {
        "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store",
    }, "body": json.dumps(data, ensure_ascii=False)}


def encode(raw):
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


def decode(value):
    return base64.b64decode(value + "=" * (-len(value) % 4), altchars=b"-_", validate=True)


def sign(payload):
    return encode(hmac.digest(bytes.fromhex(os.environ["TOY_SESSION_KEY"]), payload.encode(), "sha256"))


def login(data, accounts):
    username = data.get("username")
    password = data.get("password")
    if not isinstance(username, str) or not isinstance(password, str) or len(password) > 256:
        raise ApiError(401, "invalid_credentials")
    account = accounts.get(username)
    # Installer generates a high-entropy password. A salt and keyed comparison
    # keep the stored verifier separate from the password and the session key.
    salt = account["salt"] if account else "0" * 32
    expected = account["digest"] if account else "0" * 64
    digest = hashlib.scrypt(password.encode(), salt=bytes.fromhex(salt), n=2**14, r=8, p=1).hex()
    if not hmac.compare_digest(digest, expected) or account is None:
        raise ApiError(401, "invalid_credentials")
    return session_response("account", username, account["profiles"])


def issue(kind, subject, lifetime, *extra):
    payload = encode(json.dumps([kind, subject, int(time.time()) + lifetime, *extra]).encode())
    return payload + "." + sign(payload)


def claims(token, kind, extra_count):
    if not isinstance(token, str) or len(token) > 2048:
        raise ApiError(401, "invalid_or_expired_session")
    try:
        payload, signature = token.split(".")
        if not hmac.compare_digest(sign(payload), signature):
            raise ValueError()
        actual, subject, expires, *extra = json.loads(decode(payload))
        if actual != kind or expires <= time.time() or len(extra) != extra_count:
            raise ValueError()
        return subject, expires, extra
    except (ValueError, KeyError, TypeError):
        raise ApiError(401, "invalid_or_expired_session") from None


def session_response(kind, subject, profiles, *extra):
    return {"access_token": issue(kind, subject, SESSION_SECONDS, *extra), "token_type": "Bearer",
            "expires_in": SESSION_SECONDS, "profiles": profiles}


def hex_field(data, name):
    value = data.get(name)
    if not isinstance(value, str) or not HEX32.fullmatch(value):
        raise ApiError(400, "invalid_" + name)
    return value


def pairing(path, data, devices):
    if path == "/v1/pairing/start":
        device = data.get("device_id")
        if not isinstance(device, str) or not DEVICE_ID.fullmatch(device):
            raise ApiError(400, "invalid_device_id")
        verifier_hash = hex_field(data, "verifier_hash")
        nonce = secrets.token_hex(32)
        # Issue challenges even for unprovisioned IDs. The proof check below
        # decides whether the device may access a profile.
        challenge = issue("challenge", device, PAIR_SECONDS, nonce, verifier_hash)
        return {"challenge": challenge, "nonce": nonce, "expires_in": PAIR_SECONDS}

    verifier = bytes.fromhex(hex_field(data, "verifier"))
    if path == "/v1/pairing/finish":
        device, _, (nonce, expected_hash) = claims(data.get("challenge"), "challenge", 2)
        proof = hex_field(data, "proof")
        record = devices.get(device)
        if record is None:
            raise ApiError(401, "invalid_pairing_proof")
        message = f"esp32-toy-pair-v1:{device}:{nonce}".encode("ascii")
        expected_proof = hmac.digest(bytes.fromhex(record["key"]), message, "sha256").hex()
        if not (hmac.compare_digest(expected_hash, hashlib.sha256(verifier).hexdigest())
                and hmac.compare_digest(expected_proof, proof)):
            raise ApiError(401, "invalid_pairing_proof")
        result = session_response("paired", device, record["profiles"], expected_hash)
        result["refresh_token"] = issue("refresh", device, REFRESH_SECONDS, expected_hash)
        result["refresh_expires_in"] = REFRESH_SECONDS
        return result

    device, _, (expected_hash,) = claims(data.get("refresh_token"), "refresh", 1)
    if device not in devices or not hmac.compare_digest(expected_hash, hashlib.sha256(verifier).hexdigest()):
        raise ApiError(401, "invalid_refresh")
    return session_response("paired", device, devices[device]["profiles"], expected_hash)


def authorized_profiles(event, accounts, devices):
    headers = {key.lower(): value for key, value in (event.get("headers") or {}).items()}
    session = headers.get("x-toy-session") or headers.get("authorization", "")
    if session.startswith("Bearer "):
        session = session[7:]
    try:
        device, _, (verifier_hash,) = claims(session, "paired", 1)
        return ("paired", device, verifier_hash), devices[device]["profiles"]
    except (ApiError, KeyError):
        pass
    # Existing owner login and device sessions have separate signed purposes.
    for kind, records in (("account", accounts), ("device", devices)):
        try:
            subject, _, _ = claims(session, kind, 0)
            return (kind, subject) if kind == "account" else None, records[subject]["profiles"]
        except (ApiError, KeyError):
            continue
    raise ApiError(401, "invalid_or_expired_session")


def read_body(event):
    body = event.get("body") or "{}"
    if len(body) > 320_000:
        raise ApiError(413, "request_too_large")
    try:
        if event.get("isBase64Encoded"):
            body = base64.b64decode(body, validate=True)
        data = json.loads(body)
        if isinstance(data, dict):
            return data
    except (ValueError, TypeError):
        pass
    raise ApiError(400, "expected_json_object")


def proxy(url, method, data, context):
    setting = "TOY_RECOGNIZE_ID" if url == RECOGNIZE else "TOY_ADMIN_ID"
    target_id = os.getenv(setting)
    if not re.fullmatch(r"[a-z0-9]{20}", target_id or ""):
        raise ApiError(503, "upstream_not_configured")
    url = f"https://functions.yandexcloud.net/{target_id}"
    headers = {"Authorization": f"Bearer {context.token['access_token']}",
               "Content-Type": "application/json"}
    if method == "GET":
        url += "?" + urlencode(data)
        body = None
    else:
        body = json.dumps(data).encode()
    request = Request(url, method=method, data=body, headers=headers)
    try:
        with build_opener(NoRedirect()).open(request, timeout=45) as result:
            return response(result.status, json.load(result))
    except HTTPError as error:
        if error.code == 400:
            try:
                with error:
                    return response(400, json.load(error))
            except ValueError:
                pass
        raise ApiError(502, "upstream_failed") from None
    except (URLError, OSError, ValueError):
        raise ApiError(502, "upstream_failed") from None


HISTORY_PATH = "/v1/dialogue/history"
DIALOGUE_PATH = "/v1/dialogue"
MEMORY_ERRORS = (OSError, ValueError, TypeError, KeyError, ElementTree.ParseError)


def handle_dialogue(data, owner, profile, context, clear=False):
    if owner is None:
        if clear:
            raise ApiError(409, "refresh_session_for_history")
        return proxy(RECOGNIZE, "POST", data, context)
    bucket = os.getenv("TOY_HISTORY_BUCKET")
    if not bucket:
        if clear:
            raise ApiError(503, "history_not_configured")
        return proxy(RECOGNIZE, "POST", data, context)
    try:
        memory = Memory(bucket, owner, profile, context)
        if clear:
            memory.clear()
            return response(200, {"status": "cleared"})
        snapshot, etag = memory.read()
        data["history"] = messages(snapshot)
    except MEMORY_ERRORS:
        raise ApiError(503, "history_unavailable") from None
    result = proxy(RECOGNIZE, "POST", data, context)
    if result["statusCode"] == 200:
        try:
            memory.append(snapshot, etag, json.loads(result["body"]))
        except MEMORY_ERRORS:
            print('{"event":"toy_dialogue_history_write_failed"}')
    return result


def handler(event, context):
    if event.get("path") != DIALOGUE_PATH:
        return handle_request(event, context)
    start = time.monotonic()
    try:
        return handle_request(event, context)
    finally:
        print(json.dumps({"event": "toy_dialogue_gateway_timing",
                          "total_ms": round((time.monotonic() - start) * 1000, 1)}))


def bound_account(device, record):
    if record.get("owner"):
        return record["owner"]
    encoded = os.getenv("TOY_SITE_OWNERS_B64")
    links = json.loads(decode(encoded) if encoded else os.getenv("TOY_SITE_OWNERS", "{}"))
    return links.get(device)


def device_identity(data, devices, accounts):
    """Private IAM invocation only. Public gateway has no root integration."""
    device = data.get("device_id")
    if not isinstance(device, str) or not DEVICE_ID.fullmatch(device):
        raise ApiError(400, "invalid_device")
    record = devices.get(device)
    if data.get("purpose") == "verify":
        stamp, nonce, digest, mac = (data.get(k) for k in ("time", "nonce", "digest", "mac"))
        if not (all(isinstance(x, str) for x in (stamp, nonce, digest, mac))
                and re.fullmatch("[0-9]{1,12}", stamp) and abs(int(time.time()) - int(stamp)) <= 90
                and re.fullmatch("[0-9a-f]{32}", nonce) and HEX32.fullmatch(digest) and HEX32.fullmatch(mac)):
            raise ApiError(401, "device_signature")
        key = bytes.fromhex(record["key"]) if record else bytes(32)
        message = f"toy-dialog-v1:{device}:{stamp}:{nonce}:{digest}".encode("ascii")
        expected = hmac.digest(key, message, "sha256").hex()
        if not hmac.compare_digest(expected, mac) or not record or len(key) != 32:
            raise ApiError(401, "device_signature")
    elif data.get("purpose") != "binding":
        raise ApiError(400, "invalid_purpose")
    if not record or record.get("revoked") or record.get("autonomyBlocked"):
        raise ApiError(403, "device_denied")
    username = bound_account(device, record)
    account = accounts.get(username)
    if not account or account.get("autonomyBlocked"):
        raise ApiError(403, "device_denied")
    profiles = [p for p in record["profiles"] if p in account["profiles"]]
    if not profiles:
        raise ApiError(403, "device_denied")
    return {"owner": hashlib.sha256(username.encode()).hexdigest(), "profiles": profiles,
            "sitesAllowed": not (account.get("sitesBlocked") or record.get("sitesBlocked"))}


def handle_request(event, context):
    method = event.get("httpMethod")
    path = event.get("path")
    if (method, path) == ("GET", "/health"):
        return response(200, {"status": "ok"})
    accounts = json.loads(decode(os.environ["TOY_ACCOUNTS"]))
    try:
        if (method, path) == ("POST", "/v1/auth/login"):
            return response(200, login(read_body(event), accounts))
        devices = json.loads(decode(os.environ.get("TOY_DEVICES", "e30")))
        if method == "POST" and path in ("", "/"):
            return response(200, device_identity(read_body(event), devices, accounts))
        if method == "POST" and path in PAIR_PATHS:
            if not devices:
                raise ApiError(404, "pairing_not_configured")
            return response(200, pairing(path, read_body(event), devices))
        owner, profiles = authorized_profiles(event, accounts, devices)
        if (method, path) == ("GET", "/v1/profiles"):
            return response(200, {"profiles": profiles})
        if method == "POST" and path in SITE_PATHS:
            if owner is None:
                raise ApiError(403, "owner_required")
            admin = owner[0] == "account"
            account = owner[1] if admin else bound_account(owner[1], devices[owner[1]])
            if not account or account not in accounts or accounts[account].get("sitesBlocked"):
                raise ApiError(403, "site_access_denied")
            allowed = [p for p in profiles if p in accounts[account]["profiles"]]
            if not allowed:
                raise ApiError(403, "site_access_denied")
            if path == SITE_PATHS[0]:
                headers = {k.lower(): v for k, v in event["headers"].items()}
                token = headers.get("x-toy-session") or headers.get("authorization", "")
                _, expires, _ = claims(token.removeprefix("Bearer "), owner[0], 0 if admin else 1)
                return response(200, {"owner": hashlib.sha256(account.encode()).hexdigest(),
                                      "admin": admin, "profiles": allowed, "expiresAt": expires})
            payload = read_body(event)
            if payload.get("profile_id") not in allowed:
                raise ApiError(403, "profile_access_denied")
            return proxy(RECOGNIZE, "POST", {"audio": payload.get("audio")}, context)
        route = ROUTES.get((method, path))
        clear = (method, path) == ("DELETE", HISTORY_PATH)
        if route is None and not clear:
            raise ApiError(404, "route_not_found")
        data = dict(event.get("queryStringParameters") or {}) if method in ("GET", "DELETE") else read_body(event)
        profile = data.get("profile_id")
        if profile not in profiles:
            raise ApiError(403, "profile_access_denied")
        if clear:
            return handle_dialogue(data, owner, profile, context, clear=True)
        url, mode = route
        if url == RECOGNIZE:
            data["mode"] = mode or "commands"
            if mode is None:
                text = data.get("text")
                if not isinstance(text, str) or not text.strip() or len(text) > 300:
                    raise ApiError(400, "expected_text")
                data = {"profile_id": profile, "mode": "commands", "text": text}
        elif mode == "preferences":
            data["resource"] = "preferences"
        else:
            data.pop("resource", None)
        if path == DIALOGUE_PATH:
            return handle_dialogue(data, owner, profile, context)
        return proxy(url, method, data, context)
    except ApiError as error:
        return response(error.status, {"error": str(error)})
