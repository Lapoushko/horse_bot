"""DEVICE=1 contract tests with real HTTP, WSS protocol on loopback and fake providers."""
import asyncio
import hashlib
import hmac
import io
import json
import os
from pathlib import Path
import sqlite3
import sys
import ssl
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch
import wave

from aiohttp.test_utils import TestClient, TestServer

from .actions import Error, Store
from .device import reserve, turn
from .service import application
from .probe_device import probe
from .speech import Speech
from voice_server import index, voice_output, toy_settings

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "mobile_cloud"))
import mobile_api as api

NOW = 1700000000
OWNER = hashlib.sha256(b"alice").hexdigest()
CONFIG = dict(device_id="demo", enabled=True, profile_id="demo-light", name="Искорка",
              voice="soft", style="concise", allow_sites=True, revision=0)
PATH = "/v1/device/dialogue"
SETTINGS = "/v1/device/settings"
AUTH = {"X-Toy-Session": "test-owner"}


def wav(count=16000):
    buf = io.BytesIO()
    with wave.open(buf, "wb") as file:
        file.setparams((1, 2, 16000, 0, "NONE", ""))
        file.writeframes(bytes(count * 2))
    return buf.getvalue()


def headers(body, stamp=NOW, nonce=bytes(range(16)).hex()):
    digest = hashlib.sha256(body).hexdigest()
    message = f"toy-dialog-v1:demo:{stamp}:{nonce}:{digest}".encode()
    return {"Content-Type": "audio/wav", "X-Toy-Id": "demo", "X-Toy-Time": str(stamp),
            "X-Toy-Nonce": nonce, "X-Toy-Mac": hmac.digest(bytes(range(32)), message, "sha256").hex()}


class Fake(Speech):
    text = "Искорка, привет"
    calls = 0
    answer = "Привет!"
    output = wav()

    async def identity(self, data):
        with patch.object(api, "time") as clock:
            clock.time.return_value = NOW
            result = api.handler(dict(path="/", httpMethod="POST", body=json.dumps(data)), None)
        if result["statusCode"] != 200:
            raise Error(result["statusCode"])
        return json.loads(result["body"])

    async def context(self, state):
        return None

    async def preferences(self, settings, ctx):
        return settings

    async def recognize(self, audio, ctx):
        self.calls += 1
        self.length = len(audio)
        return self.text

    async def reply(self, text, settings, prefs, ctx):
        self.routed = (text, settings["profile_id"], prefs["style"])
        return self.answer

    async def synthesize(self, text, prefs, ctx):
        self.spoken = text
        return self.output


class Device(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        def enc(data):
            return api.encode(json.dumps(data).encode())
        accounts = {"alice": {"profiles": ["demo-light"]}}
        toys = {"demo": {"owner": "alice", "key": bytes(range(32)).hex(), "profiles": ["demo-light"]}}
        self.enterContext(patch.dict(os.environ, TOY_DEVICES=enc(toys), TOY_ACCOUNTS=enc(accounts)))

        async def gateway(path, token, body):
            return {"owner": OWNER if token != "other" else "other", "admin": token != "paired"}

        self.store = Store(":memory:", lambda: NOW)
        self.addCleanup(self.store.db.close)
        self.backend = Fake()
        self.client = TestClient(TestServer(application(self.store, gateway, self.backend)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    async def enable(self, **values):
        resp = await self.client.put(SETTINGS, headers=AUTH, json=dict(CONFIG, **values))
        self.assertEqual(resp.status, 200)
        return await resp.json()

    async def post(self, body=None, signed=None, status=200):
        body = wav() if body is None else body
        resp = await self.client.post(PATH, data=body, headers=signed or headers(body))
        raw = await resp.read()
        self.assertEqual(resp.status, status)
        if status == 200:
            self.assertEqual(resp.content_type, "audio/wav")
            self.assertEqual(int(resp.headers["Content-Length"]), len(raw))
            self.assertEqual(raw, self.backend.output)
        else:
            self.assertEqual(len(raw), 0)

    async def test_https(self):
        import trustme
        ca = trustme.CA()
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ca.issue_cert("127.0.0.1").configure_cert(tls)
        client_tls = ssl.create_default_context()
        ca.configure_trust(client_tls)
        await self.enable()
        server = TestServer(application(self.store, None, self.backend))
        await server.start_server(ssl=tls)
        async with TestClient(server) as client:
            await probe(str(server.make_url("/")).rstrip("/"), client_tls)
            response = await client.post(PATH, ssl=client_tls, headers=headers(wav()), data=wav())
            self.assertEqual(response.url.scheme, "https")
            self.assertEqual(response.status, 200)
            self.assertEqual(await response.read(), wav())

    async def test_voice_stack(self):
        state = await self.enable(voice=None)
        ctx = SimpleNamespace(toy_name=state["name"], function_folder_id="test", token={"access_token": "fixture"})
        backend = Speech()
        calls = []

        def provider(url, data, *args, **kwargs):
            if url == index.SPEECHKIT_URL:
                self.assertEqual(data, wav()[44:])
                return {"result": "Искорка, как дела"}
            req = json.loads(data)
            calls.append(req["messages"])
            answer = json.dumps({"decision": "chat", "reply": "Хорошо."}) if len(calls) == 1 else "Отлично."
            return {"choices": [{"message": {"content": answer}, "finish_reason": "stop"}]}

        with (patch.object(backend, "context", return_value=ctx),
              patch.object(index, "call_api", side_effect=provider),
              patch.object(index, "list_commands", return_value=[]),
              patch.object(toy_settings, "load_settings", return_value={"voice": "bright", "style": "playful"}),
              patch.dict(os.environ, TOY_HISTORY_BUCKET="test-bucket"),
              patch("site_server.speech.Memory") as memory,
              patch.object(voice_output.STORAGE, "open") as output):
            memory.return_value.read.return_value = ({"pairs": [{"messages": [
                {"role": "user", "text": "Привет"}]}]}, "etag")
            output.return_value.__enter__.return_value.read.return_value = bytes(32000)
            result = await turn(self.store, backend, {"owner": OWNER, "profiles": ["demo-light"]},
                                state, wav()[44:])
            self.assertEqual(result, wav())
            model_data = json.loads(calls[0][1]["content"])
            self.assertEqual(model_data["toy_name"], state["name"])
            self.assertEqual(model_data["history"][0]["text"], "Привет")
            self.assertIn(toy_settings.STYLE_PROMPTS["concise"], calls[1][0]["content"])
            self.assertIn(b"voice=jane", output.call_args.args[0].data)
            memory.return_value.append.assert_called_once()

    async def test_vector_and_wav(self):
        await self.enable()
        # The public firmware fixture is deliberately independent of the signer above.
        signed = headers(wav())
        signed["X-Toy-Mac"] = "54a3666d67d1a4efaba42b13d40ccef8d051d84696dac1e72381fbc4265b8105"
        await self.post(signed=signed)
        self.assertEqual(self.backend.routed, ("привет", "demo-light", "concise"))

    async def test_permission_and_settings(self):
        url = SETTINGS + "?device_id=demo"
        self.assertEqual((await self.client.get(url)).status, 401)
        for token in ("paired", "other"):
            self.assertEqual((await self.client.get(url, headers={"X-Toy-Session": token})).status, 403)
        self.assertFalse((await (await self.client.get(url, headers=AUTH)).json())["enabled"])
        await self.post(status=403)
        self.assertEqual(self.backend.calls, 0)
        for extra, code in [({"profile_id": "foreign"}, 403), ({"voice": "other"}, 400),
                            ({"allow_sites": True, "enabled": False}, 403), ({"owner": "alice"}, 400)]:
            resp = await self.client.put(SETTINGS, headers=AUTH, json=dict(CONFIG, **extra))
            self.assertEqual(resp.status, code)
        updated = await self.enable()
        self.assertEqual(updated["revision"], 1)
        self.assertEqual((await self.client.put(SETTINGS, headers=AUTH, json=CONFIG)).status, 409)
        await self.enable(revision=1, enabled=False, allow_sites=False)
        await self.post(signed=headers(wav(), nonce="b"*32), status=403)

    async def test_boundaries(self):
        await self.enable()
        self.backend.output = wav(480000)
        for count, skew in [(1, -90), (480000, 90)]:
            body = wav(count)
            await self.post(body, headers(body, NOW+skew, f"{count:032x}"))
            self.assertEqual(self.backend.length, 2*count)
        await self.post(wav(480001), status=413)
        self.backend.output = wav(480001)
        await self.post(status=503)

    async def test_invalid_requests(self):
        await self.enable()
        body = wav()
        for bad in (wav(0), body[:-1], body[:24] + bytes(4) + body[28:], b"RIFF", body + b"ab"):
            await self.post(bad, status=400)
        for k, v in (("X-Toy-Nonce", "A"*32), ("X-Toy-Mac", "1"*64), ("X-Toy-Id", "unknown")):
            await self.post(signed={**headers(body), k: v}, status=401)
        for skew in (-91, 91):
            await self.post(signed=headers(body, NOW+skew), status=401)
        await self.post(signed={**headers(body), "Content-Type": "multipart/form-data"}, status=400)
        await self.post(body[:-1] + b"x", headers(body), 401)
        self.assertEqual(self.backend.calls, 0)
        await self.post()

    async def test_no_speech(self):
        await self.enable()
        self.backend.answer = None
        await self.post(status=204)

    async def test_concurrent_replay(self):
        await self.enable()
        responses = await asyncio.gather(*(self.client.post(PATH, data=wav(), headers=headers(wav()))
                                           for _ in range(5)))
        self.assertEqual(sorted(r.status for r in responses), [200, 409, 409, 409, 409])
        for r in responses:
            await r.read()
        self.assertEqual(self.backend.calls, 1)

    def site(self):
        def create(path, data):
            return self.store.atomic(self.store.request, OWNER, True, "POST", path, data, None, None)
        pc = create("devices", dict(deviceId="pc", name="pc", platform="Windows",
                                    version="1", capabilities=["open_site"]))
        create("sites", dict(name="YouTube", aliases=["ютуб"], deviceId="pc", route="hybrid",
                             url="https://example.org"))
        self.backend.text = "Искорка, открой ютуб!"
        return {"X-Device-Id": "pc", "X-Device-Key": pc["deviceKey"]}

    async def test_direct_site(self):
        await self.enable()
        async with self.client.ws_connect("/v1/executor", headers=self.site()) as ws:
            registry = await ws.receive_json(timeout=2)
            sid = registry["sites"][0]["siteId"]
            await ws.send_json(dict(type="ready", sites=[sid]))
            await ws.receive_json(timeout=2)
            turn = asyncio.create_task(self.post())
            job = await ws.receive_json(timeout=2)
            self.assertEqual(job["siteId"], sid)
            self.assertNotIn("url", job)
            await ws.send_json(dict(type="ack", op=job["op"]))
            await ws.receive_json(timeout=2)
            self.assertFalse(turn.done())
            await ws.send_json(dict(type="result", outcome="OK", op=job["op"]))
            await turn
            await self.post(status=409)
            self.assertEqual(self.backend.spoken, "Сайт открыт.")
            self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM jobs").fetchone()[0], 1)

    async def test_sites_disabled(self):
        await self.enable(allow_sites=False)
        self.site()
        await self.post()
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM jobs").fetchone()[0], 0)

    async def test_revocation_during_recognition(self):
        state = await self.enable()
        self.site()

        async def disable(pcm, ctx):
            await self.enable(revision=state["revision"], enabled=False, allow_sites=False)
            return self.backend.text

        with patch.object(self.backend, "recognize", side_effect=disable):
            await self.post(status=403)
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM jobs").fetchone()[0], 0)

    async def test_ambiguous_never_dispatched(self):
        await self.enable()
        self.site()
        card = dict(name="ютуб", deviceId="pc", route="cloud", url="https://example.org/2")
        self.store.atomic(self.store.request, OWNER, True, "POST", "sites", card, None, None)
        await self.post()
        self.assertIn("Уточни", self.backend.spoken)
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM jobs").fetchone()[0], 0)

    async def test_offline_site(self):
        await self.enable()
        self.site()
        await self.post()
        self.assertIn("недоступно", self.backend.spoken)

    async def test_restart_and_migration(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"test.db"
            db = sqlite3.connect(path)
            db.executescript(Path(__file__).with_name("001.sql").read_text("utf8"))
            db.execute("INSERT INTO devices(owner,deviceId,name) VALUES('alice','pc','PC')")
            db.commit()
            db.close()
            store = Store(path, lambda: NOW)
            args = (store, {"owner": OWNER}, dict(device_id="demo", time=str(NOW), nonce="b"*32))
            store.atomic(reserve, *args)
            store.db.close()
            store = Store(path, lambda: NOW+90)
            try:
                self.assertEqual(store.db.execute("SELECT COUNT(*) FROM devices").fetchone()[0], 1)
                with self.assertRaises(Error) as exc:
                    store.atomic(reserve, store, *args[1:])
                self.assertEqual(exc.exception.status, 409)
                self.assertGreaterEqual(store.db.execute("SELECT valid_until FROM toy_nonces").fetchone()[0], NOW+200)
            finally:
                store.db.close()
