"""Binary DEVICE=1 endpoint and owner-only settings, mounted on the SITE origin."""
import asyncio
import hashlib
import json
import re
import secrets
import struct
import time

from aiohttp import web

from .actions import Error, check, label

MAX_WAV = 960044
ID = re.compile("[a-z0-9-]{1,48}")
FIELDS = {"device_id", "revision", "enabled", "allow_sites", "profile_id", "name", "voice", "style"}
HEADERS = {"Cache-Control": "no-store"}


def pcm(body):
    size = len(body) - 44
    check(2 <= size <= 960000 and size % 2 == 0)
    header = struct.pack("<4sI4s4sIHHIIHH4sI", b"RIFF", size + 36, b"WAVE", b"fmt ",
                         16, 1, 1, 16000, 32000, 2, 16, b"data", size)
    check(body[:44] == header)
    return body[44:]


def proof(request, body):
    values = {}
    for key, pattern in (("id", ID), ("time", r"[0-9]{1,12}"),
                         ("nonce", "[0-9a-f]{32}"), ("mac", "[0-9a-f]{64}")):
        fields = request.headers.getall("X-Toy-" + key, [])
        check(len(fields) == 1 and re.fullmatch(pattern, fields[0]), 401)
        values[key] = fields[0]
    values["device_id"] = values.pop("id")
    return dict(values, purpose="verify", digest=hashlib.sha256(body).hexdigest())


def current(store, owner, did):
    row = store.db.execute("SELECT revision,settings FROM autonomous WHERE device=? AND owner=?",
                           (did, owner)).fetchone()
    if row:
        return dict(json.loads(row["settings"]), revision=row["revision"], device_id=did)
    return dict(device_id=did, revision=0, enabled=False, allow_sites=False,
                profile_id=None, name="Искорка", voice=None, style=None)


def configure(now, store, info, did, data):
    owner = info["owner"]
    check(owner not in store.blocked, 403, "parental_block")
    state = current(store, owner, did)
    if data is None:
        return state
    check(set(data) == FIELDS and type(data["revision"]) is int)
    check(data["revision"] == state["revision"], 409, "stale")
    check(type(data["enabled"]) is bool and type(data["allow_sites"]) is bool)
    check(not data["allow_sites"] or (data["enabled"] and info["sitesAllowed"]), 403, "sites_denied")
    check(data["profile_id"] in info["profiles"], 403, "profile_access_denied")
    check(data["voice"] in (None, "soft", "bright", "calm"))
    check(data["style"] in (None, "friendly", "playful", "concise"))
    name = label(data["name"], 32)
    check(re.fullmatch(r"[^\W\d_]+(?:[ -][^\W\d_]+)*", name))
    state = dict(data, name=name, revision=data["revision"] + 1)
    store.db.execute("INSERT OR REPLACE INTO autonomous VALUES(?,?,?,?)",
                     (did, owner, state["revision"], json.dumps(state)))
    # An edit invalidates queued work. Already dispatched work is uncertain.
    store.db.execute("""UPDATE jobs SET cancelled=?, outcome=CASE WHEN sent IS NULL THEN
        'DENIED' ELSE 'UNKNOWN' END WHERE source=? AND outcome IS NULL""", (now, "toy:" + did))
    return state


def reserve(now, store, identity, signed):
    did = signed["device_id"]
    check(abs(now - int(signed["time"])) <= 90, 401)
    store.db.execute("DELETE FROM toy_nonces WHERE valid_until<=?", (now,))
    saved = store.db.execute("INSERT OR IGNORE INTO toy_nonces VALUES(?,?,?)",
                             (did, signed["nonce"], now + 240))
    check(saved.rowcount, 409, "replay")
    return current(store, identity["owner"], did)


def require_active(store, identity, state):
    check(state["enabled"] and state["profile_id"] in identity["profiles"]
          and identity["owner"] not in store.blocked, 403, "device_denied")


def strip_name(text, name):
    def fold(s):
        return s.lower().replace("ё", "е")
    if fold(text[:len(name)]) == fold(name) and (len(text) == len(name) or not text[len(name)].isalnum()):
        return text[len(name):].lstrip(" ,.!?:;—-")
    return text


def send_site(now, store, identity, state, site):
    require_active(store, identity, state)
    check(identity["sitesAllowed"] and state["allow_sites"], 403)
    owner, did = identity["owner"], state["device_id"]
    check(current(store, owner, did) == state, 403, "settings_changed")
    job = dict(v=1, type="open_site", deviceId=site["deviceId"], siteId=site["siteId"],
               op=secrets.token_hex(16), expiresAt=now + 10)
    return store.dispatch(now, owner, "toy:" + did, "POST", job)


async def site_reply(store, backend, identity, state, intent):
    if intent["status"] == "ambiguous":
        return "Нашлось несколько сайтов. Уточни название."
    if not state["allow_sites"] or not identity["sitesAllowed"] or intent["site"]["route"] == "local":
        return "Для этого сайта автономное открытие запрещено."
    fresh = await backend.identity({"purpose": "binding", "device_id": state["device_id"]})
    check(fresh["owner"] == identity["owner"], 403)
    result = store.atomic(send_site, store, fresh, state, intent["site"])
    deadline = time.monotonic() + 10
    while result["outcome"] is None and time.monotonic() < deadline:
        await asyncio.sleep(.1)
        result = store.atomic(lambda now: store.job(fresh["owner"], result["deviceId"], result["op"]))
    return {"OK": "Сайт открыт.", "DENIED": "Открытие запрещено.",
            "UNAVAILABLE": "Устройство сейчас недоступно."}.get(result["outcome"], "Не удалось подтвердить открытие.")


async def turn(store, backend, identity, state, audio):
    ctx = await backend.context(state)
    text, prefs = await asyncio.gather(backend.recognize(audio, ctx), backend.preferences(state, ctx))
    text = strip_name(text, state["name"])
    if not text:
        return None
    owner = identity["owner"]
    check(current(store, owner, state["device_id"]) == state, 403)
    # Never turn a truncated sentence into an executable intent.
    intent = store.resolve(owner, text) if len(text) <= 300 else None
    if intent is None:
        say = "Скажи, пожалуйста, чуть короче."
    elif intent["status"] == "no_match":
        say = await backend.reply(text, dict(state, owner=owner), prefs, ctx)
    else:
        say = await site_reply(store, backend, identity, state, intent)
    if not say:
        return None
    result = await backend.synthesize(say, prefs, ctx)
    check(current(store, owner, state["device_id"]) == state, 403)
    try:
        pcm(result)
    except Error:
        raise Error(503, "invalid_synthesis") from None
    return result


def mount(app, store, gateway, backend, limit):
    busy = set()

    async def settings(request):
        token = request.headers.get("X-Toy-Session") or request.headers.get("Authorization", "").removeprefix("Bearer ")
        check(token and len(token) <= 2048, 401, "session_required")
        auth = await gateway("site/identity", token, {})
        check(auth["admin"], 403, "owner_required")
        limit(app, ("settings", auth["owner"]), 60)
        if request.method == "PUT":
            check(request.content_type == "application/json")
            data = await request.json()
            check(isinstance(data, dict))
            did = data.get("device_id")
        else:
            data = None
            did = request.query.get("device_id")
        check(isinstance(did, str) and ID.fullmatch(did))
        identity = await backend.identity({"purpose": "binding", "device_id": did})
        check(identity["owner"] == auth["owner"], 403, "device_denied")
        return web.json_response(store.atomic(configure, store, identity, did, data), headers=HEADERS)

    async def process(request):
        check(not request.query_string and len(request.headers.getall("Content-Type", [])) == 1
              and request.content_type == "audio/wav"
              and "Content-Encoding" not in request.headers)
        check(request.content_length is None or request.content_length <= MAX_WAV, 413)
        body = await request.read()
        audio = pcm(body)
        signed = proof(request, body)
        did = signed["device_id"]
        check(abs(int(store.clock()) - int(signed["time"])) <= 90, 401)
        identity = await backend.identity(signed)
        state = store.atomic(reserve, store, identity, signed)
        require_active(store, identity, state)
        limit(app, ("turn", did), 20)
        check(did not in busy and len(busy) < 16, 429)
        busy.add(did)
        try:
            result = await turn(store, backend, identity, state, audio)
            if result is None:
                return web.Response(status=204, headers=HEADERS)
            return web.Response(body=result, content_type="audio/wav", headers=HEADERS)
        finally:
            busy.remove(did)

    async def dialogue(request):
        try:
            async with asyncio.timeout(27):
                return await process(request)
        except Error as exc:
            status = exc.status
        except web.HTTPRequestEntityTooLarge:
            status = 413
        except Exception:
            status = 503
        return web.Response(status=status, headers=HEADERS)

    app.router.add_post("/v1/device/dialogue", dialogue)
    app.router.add_get("/v1/device/settings", settings, allow_head=False)
    app.router.add_put("/v1/device/settings", settings)
