import asyncio
import json
import os
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

from aiohttp.test_utils import TestClient, TestServer

from .actions import Error, Store, address, normalize
from .service import application

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "mobile_cloud"))
import mobile_api as api

CARD = dict(name="Моя карта", aliases=["Карта", "счёт 23"], url="https://example.org/map",
            route="hybrid", enabled=True, deviceId="pc")


def device(did, cap):
    return dict(name=did, platform="Windows", version="1", deviceId=did, capabilities=[cap])


def envelope(card, now):
    return dict(v=1, type="open_site", op="a" * 32, siteId=card["siteId"], deviceId="pc", expiresAt=now + 15)


class Actions(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "sites.db"
        self.now = 100
        self.s = Store(self.path, lambda: self.now)
        self.addCleanup(lambda: self.s.db.close())
        self.phone = self.call("devices", device("phone", "controller"))["deviceKey"]
        self.pc = self.call("devices", device("pc", "open_site"))["deviceKey"]
        self.c = self.call("sites", CARD)
        self.j = envelope(self.c, self.now)

    def call(self, path, data, method="POST", owner="alice"):
        return self.s.atomic(self.s.request, owner, True, method, path, data, "phone", getattr(self, "phone", ""))

    def connect(self):
        session = self.s.atomic(self.s.connect, "alice", "pc", self.pc, 500)
        self.args = ("alice", "pc", session)
        self.s.atomic(self.s.receive, *self.args, dict(type="ready", sites=[self.c["siteId"]]))
        self.assertEqual(self.s.atomic(self.s.poll, *self.args)["type"], "registry")

    def test_isolation_and_urls(self):
        self.assertFalse(self.call("sites", {}, "GET", "bob")["sites"])
        with self.assertRaises(Error):
            self.call("sites", CARD, owner="bob")
        with self.assertRaises(Error):
            self.s.atomic(self.s.connect, "bob", "pc", self.pc, 500)
        for url in ["http://test.org", "file:///etc", "https://a@b", "https://a\\b", "https://a/%0a"]:
            with self.assertRaises(Error):
                address(url)
        with self.assertRaises(Error):
            self.call("jobs", dict(self.j, url=CARD["url"]))
        for bad in ["a" * 25, "with space", ""]:
            with self.assertRaises(Error):
                self.call("devices", device(bad, "open_site"))

    def test_edits_and_revoke(self):
        updated = self.call("sites", dict(self.c, aliases=["План"]), "PUT")
        self.assertEqual(updated["siteId"], self.c["siteId"])
        with self.assertRaises(Error):
            self.call("sites", self.c, "PUT")
        updated = self.call("sites", dict(updated, url="https://example.org/new"), "PUT")
        self.assertNotEqual(updated["siteId"], self.c["siteId"])
        self.assertEqual(self.call("jobs", self.j)["outcome"], "DENIED")
        disabled = self.call("sites", dict(updated, enabled=False), "PUT")
        self.assertNotEqual(updated["siteId"], disabled["siteId"])
        self.call("sites", disabled, "DELETE")
        self.assertEqual(self.call("sites", {}, "GET")["sites"], [])

    def test_match(self):
        self.assertEqual(normalize(" ОТКРОЙ, СЧЁТ двадцать три!"), "счет 23")
        self.assertEqual(self.call("resolve", {"text": "Открой счёт двадцать три!"})["status"], "site_intent")
        self.call("sites", CARD)
        self.assertEqual(self.call("resolve", {"text": "КАРТА"})["status"], "ambiguous")
        self.assertEqual(self.call("history", {}, "GET")["jobs"], [])

    def test_atomic_and_restart(self):
        self.connect()
        with ThreadPoolExecutor(8) as pool:
            rows = list(pool.map(lambda _: self.call("jobs", self.j), range(30)))
        self.assertTrue(all(r["outcome"] is None for r in rows))
        self.assertEqual(self.s.atomic(self.s.poll, *self.args), self.j)
        self.assertIsNone(self.s.atomic(self.s.poll, *self.args))
        self.s.db.close()
        self.s = Store(self.path, lambda: self.now)
        self.assertEqual(self.call("jobs", self.j)["outcome"], "UNKNOWN")
        self.assertEqual(len(self.call("history", {}, "GET")["jobs"]), 1)
        with self.assertRaises(Error):
            self.call("jobs", dict(self.j, siteId="other"))

    def test_offline_expiry(self):
        self.assertEqual(self.call("jobs", self.j)["outcome"], "UNAVAILABLE")
        self.connect()
        self.assertEqual(self.call("jobs", self.j)["outcome"], "UNAVAILABLE")
        self.assertIsNone(self.s.atomic(self.s.poll, *self.args))
        other = dict(self.j, op="b" * 32, expiresAt=self.now + 1)
        self.call("jobs", other)
        self.now += 2
        self.assertIsNone(self.s.atomic(self.s.poll, *self.args))
        self.assertEqual(self.call("jobs", other)["outcome"], "UNAVAILABLE")

    def test_lost_ack_and_reconnect(self):
        self.connect()
        self.call("jobs", self.j)
        self.s.atomic(self.s.poll, *self.args)
        self.connect()
        self.assertEqual(self.call("jobs", self.j)["outcome"], "UNKNOWN")
        self.assertIsNone(self.s.atomic(self.s.poll, *self.args))

    def test_revoke(self):
        self.connect()
        self.call("jobs", self.j)
        self.call("devices", {"deviceId": "pc"}, "DELETE")
        self.assertEqual(self.call("history", {}, "GET")["jobs"][0]["outcome"], "DENIED")
        with self.assertRaises(Error):
            self.connect()

    def test_cancel(self):
        self.connect()
        query = {"deviceId": "pc", "op": self.j["op"]}
        self.call("jobs", self.j)
        self.assertEqual(self.call("jobs", query, "DELETE")["outcome"], "UNAVAILABLE")
        other = dict(self.j, op="c" * 32)
        self.call("jobs", other)
        self.s.atomic(self.s.poll, *self.args)
        self.assertEqual(self.call("jobs", dict(query, op=other["op"]), "DELETE")["outcome"], "UNKNOWN")
        self.assertEqual(self.s.atomic(self.s.poll, *self.args)["type"], "cancel")

    def test_parental(self):
        self.s.blocked.add("alice")
        with self.assertRaises(Error):
            self.call("sites", {}, "GET")

    def test_heartbeat_timeout_before_dispatch(self):
        self.connect()
        self.now += 6
        self.assertEqual(self.call("jobs", self.j)["outcome"], "UNAVAILABLE")

    def test_late_result(self):
        self.connect()
        self.call("jobs", dict(self.j, expiresAt=self.now + 1))
        self.s.atomic(self.s.poll, *self.args)
        self.now += 2
        receipt = self.s.atomic(self.s.receive, *self.args, dict(op=self.j["op"], outcome="OK"))
        self.assertEqual(receipt["outcome"], "UNKNOWN")

    def test_revoke_after_dispatch(self):
        self.connect()
        self.call("jobs", self.j)
        self.s.atomic(self.s.poll, *self.args)
        self.call("sites", dict(self.c, enabled=False), "PUT")
        self.assertEqual(self.s.atomic(self.s.poll, *self.args)["sites"], [])
        self.assertEqual(self.s.atomic(self.s.poll, *self.args)["type"], "cancel")
        self.assertEqual(self.call("jobs", self.j)["outcome"], "UNKNOWN")

    def test_missing_device_key_and_paired_admin(self):
        for admin, path in [(True, "jobs"), (False, "devices")]:
            with self.assertRaises(Error):
                self.s.atomic(self.s.request, "alice", admin, "POST", path, self.j, "phone", None)

    def test_existing_auth(self):
        def enc(data):
            return api.encode(json.dumps(data).encode())
        accounts = {"alice": {"profiles": ["p"]}}
        devices = {"toy": {"profiles": ["p"], "owner": "alice"}}
        with patch.dict(os.environ, TOY_SESSION_KEY=os.urandom(32).hex(),
                        TOY_ACCOUNTS=enc(accounts), TOY_DEVICES=enc(devices)):
            def identity(token):
                return api.handler({"httpMethod": "POST", "path": "/v1/site/identity",
                                    "headers": {"X-Toy-Session": token}}, None)
            owner = json.loads(identity(api.issue("account", "alice", 60))["body"])
            token = api.issue("paired", "toy", 60, "verifier")
            paired = json.loads(identity(token)["body"])
            self.assertEqual(owner["owner"], paired["owner"])
            self.assertFalse(paired["admin"])
            del devices["toy"]["owner"]
            os.environ["TOY_DEVICES"] = enc(devices)
            self.assertEqual(identity(token)["statusCode"], 403)
            self.assertEqual(identity("bad")["statusCode"], 401)
            os.environ["TOY_SITE_OWNERS_B64"] = enc({"toy": "alice"})
            self.assertEqual(identity(token)["statusCode"], 200)
            event = {"httpMethod": "POST", "path": "/v1/site/transcribe",
                     "headers": {"X-Toy-Session": token},
                     "body": json.dumps({"profile_id": "p", "audio": "AAA=", "text": "ignored"})}
            with patch.object(api, "proxy", return_value=api.response(200, {"text": "test"})) as proxy:
                self.assertEqual(api.handler(event, None)["statusCode"], 200)
                self.assertEqual(proxy.call_args.args[2], {"audio": "AAA="})
                event["body"] = json.dumps({"profile_id": "other", "audio": "AAA="})
                self.assertEqual(api.handler(event, None)["statusCode"], 403)
                proxy.assert_called_once()


class Exchange(unittest.IsolatedAsyncioTestCase):
    async def test_rate_and_auth(self):
        async def gateway(*args):
            return dict(owner="test", admin=True)
        store = Store(":memory:")
        self.addCleanup(store.db.close)
        async with TestClient(TestServer(application(store, gateway))) as client:
            self.assertEqual((await client.get("/v1/sites")).status, 401)
            headers = {"X-Toy-Session": "test"}
            with patch("site_server.service.time", new=type("Clock", (), {"monotonic": lambda: 60})):
                for _ in range(40):
                    self.assertEqual((await client.post("/v1/jobs", json={}, headers=headers)).status, 403)
                self.assertEqual((await client.post("/v1/jobs", json={}, headers=headers)).status, 429)

    async def test_clients(self):
        async def gateway(path, token, data):
            self.assertEqual(token, "test")
            if path == "site/transcribe":
                return {"text": "Открой карту"}
            if path == "dialogue":
                return {"status": "chat", "say": "Привет"}
            return dict(owner="alice", admin=True, profiles=["p"])

        store = Store(":memory:")
        self.addCleanup(store.db.close)
        app = application(store, gateway)
        async with TestClient(TestServer(app)) as phone:
            async def post(path, body):
                resp = await phone.post("/v1/" + path, json=body, headers=headers)
                self.assertEqual(resp.status, 200)
                return await resp.json()
            headers = {"X-Toy-Session": "test"}
            pc = await post("devices", device("pc", "open_site"))
            ctl = await post("devices", device("phone", "controller"))
            headers.update({"X-Device-Id": "phone", "X-Device-Key": ctl["deviceKey"]})
            card = await post("sites", dict(CARD, aliases=["карту"]))
            voice = await post("dialogue", {"profile_id": "p", "audio": "AAA="})
            self.assertEqual(voice["site"]["siteId"], card["siteId"])
            self.assertEqual((await post("dialogue", {"profile_id": "p", "text": "привет"}))["status"], "chat")
            async with phone.ws_connect("/v1/executor", headers={
                    "X-Device-Id": "pc", "X-Device-Key": pc["deviceKey"]}) as ws:
                async def read():
                    return await asyncio.wait_for(ws.receive_json(), 2)
                self.assertEqual((await read())["sites"], [card])
                await ws.send_json(dict(type="ready", sites=[card["siteId"]]))
                self.assertEqual((await read())["type"], "ready")
                await ws.send_json(dict(type="heartbeat"))
                self.assertEqual((await read())["type"], "pong")
                job = envelope(card, int(store.clock()))
                self.assertIsNone((await post("jobs", job))["outcome"])
                self.assertEqual(await read(), job)
                await ws.send_json(dict(type="ack", op=job["op"]))
                self.assertIsNone((await read())["outcome"])
                await ws.send_json(dict(type="result", op=job["op"], outcome="OK"))
                self.assertEqual((await read())["outcome"], "OK")
                self.assertEqual((await post("jobs", job))["outcome"], "OK")
