"""Run behind a TLS reverse proxy, with exactly one worker per SQLite file."""
import asyncio
import json
import os
import time
from urllib.parse import urlsplit

from aiohttp import ClientError, ClientSession, ClientTimeout, WSMsgType, web

from . import device
from .speech import Speech
from .actions import Error, Store, check, digest, identifier

DB = web.AppKey("store", Store)
GATEWAY = web.AppKey("gateway", object)
LIMITS = web.AppKey("limits", dict)


class Gateway:
    def __init__(self, base):
        url = urlsplit(base)
        check(url.scheme == "https" and url.hostname and not url.username and not url.query and not url.fragment)
        self.base = base.rstrip("/")

    async def __call__(self, path, token, data):
        timeout = 3 if path == "site/identity" else 45
        try:
            async with ClientSession(timeout=ClientTimeout(total=timeout)) as client:
                async with client.post(self.base + "/v1/" + path, json=data, allow_redirects=False,
                                       headers={"X-Toy-Session": token}) as reply:
                    if reply.status in (401, 403, 429):
                        raise Error(reply.status, "gateway_denied")
                    if reply.status == 400:
                        raise Error(400, "invalid_voice_request")
                    check(reply.status == 200, 503, "gateway_unavailable")
                    return await reply.json()
        except (ClientError, TimeoutError, ValueError):
            raise Error(503, "gateway_unavailable") from None


def limit(app, scope, count):
    limits = app[LIMITS]
    now = int(time.monotonic()) // 60
    if limits.get(None) != now:
        limits.clear()
        limits[None] = now
    limits[scope] = limits.get(scope, 0) + 1
    check(limits[scope] <= count, 429, "rate_limit")


def reply(value, status=200):
    return web.json_response(value, status=status, headers={"Cache-Control": "no-store"})


@web.middleware
async def protect(request, handler):
    try:
        # The reverse proxy must overwrite X-Real-IP. The service only binds loopback.
        ip = request.headers.get("X-Real-IP", request.remote)
        if request.path == "/v1/device/dialogue":
            try:
                limit(request.app, ("device-ip", ip), 120)
            except Error:
                return web.Response(status=429, headers=device.HEADERS)
        else:
            check(request.content_length is None or request.content_length <= 320000, 413)
            if request.content_length is None and request.method in ("POST", "PUT"):
                request = request.clone(client_max_size=320000)
            limit(request.app, ("ip", ip), 600)
        return await handler(request)
    except Error as exc:
        return reply({"error": exc.code}, exc.status)
    except web.HTTPException as exc:
        return reply({"error": "http_error"}, exc.status)
    except (ValueError, UnicodeError, RecursionError):
        return reply({"error": "invalid_request"}, 400)
    except Exception:
        return reply({"error": "service_unavailable"}, 503)


async def api(request):
    store = request.app[DB]
    gateway = request.app[GATEWAY]
    token = request.headers.get("X-Toy-Session") or request.headers.get("Authorization", "").removeprefix("Bearer ")
    check(token and len(token) <= 2048, 401, "session_required")
    source = request.headers.get("X-Device-Id")
    key = request.headers.get("X-Device-Key")
    if request.method in ("GET", "DELETE"):
        data = dict(request.query)
        if "revision" in data:
            data["revision"] = int(data["revision"])
    else:
        check(request.content_type == "application/json")
        data = await request.json()
        check(isinstance(data, dict))
    info = await gateway("site/identity", token, {})
    owner, admin = info["owner"], info["admin"]
    limit(request.app, ("owner", owner), 300)
    path = request.path.rsplit("/", 1)[1]
    if path == "dialogue":
        check(data.get("profile_id") in info["profiles"], 403, "profile_access_denied")
        check(("text" in data) != ("audio" in data))
        check(key, 403, "device_denied")
        store.device(owner, source, key, "controller")
        if "audio" in data:
            stt = await gateway("site/transcribe", token, {"audio": data.pop("audio"),
                                                          "profile_id": data["profile_id"]})
            data["text"] = stt["text"]
        result = store.atomic(store.request, owner, admin, "POST", "resolve", data, source, key)
        if result["status"] == "no_match":
            return reply(await gateway("dialogue", token, data))
        return reply(dict(result, mode="dialogue"))
    if request.method == "POST" and path in ("devices", "sites", "jobs"):
        limit(request.app, ("create", owner, path), 40)
    return reply(store.atomic(store.request, owner, admin, request.method, path, data, source, key))


async def stream(request):
    store = request.app[DB]
    did = identifier(request.headers.get("X-Device-Id"))
    key = request.headers.get("X-Device-Key")
    check(key and len(key) <= 128 and "Origin" not in request.headers, 403, "device_denied")
    row = store.db.execute("SELECT owner FROM devices WHERE deviceId=? AND secretHash=? AND revoked=0",
                           (did, digest(key))).fetchone()
    check(row, 403, "device_denied")
    owner = row[0]
    limit(request.app, ("connect", owner, did), 20)
    ws = web.WebSocketResponse(max_msg_size=4096, compress=False)
    await ws.prepare(request)
    session = None
    try:
        session = store.atomic(store.connect, owner, did, key, int(store.clock()) + 3600)
        args = (owner, did, session)
        while not ws.closed:
            outgoing = store.atomic(store.poll, *args)
            if outgoing:
                await asyncio.wait_for(ws.send_json(outgoing), 1)
            try:
                frame = await ws.receive(timeout=0.15)
            except TimeoutError:
                continue
            if frame.type != WSMsgType.TEXT:
                break
            limit(request.app, ("ws", owner, did), 240)
            message = json.loads(frame.data)
            check(isinstance(message, dict))
            result = store.atomic(store.receive, *args, message)
            await asyncio.wait_for(ws.send_json(result), 1)
    except (Error, ValueError, TimeoutError, ConnectionError, RecursionError):
        await ws.close(code=1008)
    finally:
        if session:
            store.atomic(store.disconnect, *args)
    return ws


def application(store, gateway, backend=None):
    app = web.Application(middlewares=[protect], client_max_size=device.MAX_WAV,
                          handler_args={"auto_decompress": False})
    app[DB], app[GATEWAY], app[LIMITS] = store, gateway, {}
    device.mount(app, store, gateway, backend or Speech(), limit)
    for path, methods in {"sites": "GET POST PUT DELETE", "devices": "GET POST DELETE",
                          "history": "GET", "jobs": "POST GET DELETE", "resolve": "POST",
                          "dialogue": "POST"}.items():
        for method in methods.split():
            app.router.add_route(method, "/v1/" + path, api)
    app.router.add_get("/v1/executor", stream)
    return app


if __name__ == "__main__":
    web.run_app(application(Store(os.environ["SITE_DB"], blocked=os.getenv("SITE_BLOCKED", "").split(",")),
                            Gateway(os.environ["TOY_GATEWAY"])), host="127.0.0.1", port=8787, access_log=None)
