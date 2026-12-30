"""SITE=1. Single process, one persistent database, no network I/O in transactions."""
import hashlib
import hmac
import json
import re
import secrets
import sqlite3
import threading
import time
import unicodedata
from pathlib import Path
from urllib.parse import urlsplit


class Error(Exception):
    def __init__(self, status=400, code="invalid_request"):
        self.status, self.code = status, code


def check(ok, status=400, code="invalid_request"):
    if not ok:
        raise Error(status, code)


def label(value, limit=80):
    check(isinstance(value, str) and 0 < len(value) <= limit and value.strip()
          and value.isprintable())
    return value.strip()


def identifier(value):
    check(isinstance(value, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,24}", value))
    return value


def address(url):
    check(label(url, 2048) == url and not re.search(r'[\s\\]|%(?:0[0-9a-f]|1[0-9a-f]|7f)', url, re.I))
    try:
        parts = urlsplit(url)
        check(parts.scheme == "https" and parts.hostname and parts.username is None
              and "%" not in parts.netloc and parts.port != 0 and not parts.netloc.endswith(":"))
        host = parts.hostname.encode("idna").decode()
        check(all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part, re.I)
                  for part in host.split(".")))
    except (ValueError, UnicodeError):
        raise Error() from None
    return url


NUM = dict(enumerate("ноль один два три четыре пять шесть семь восемь девять десять "
                     "одиннадцать двенадцать тринадцать четырнадцать пятнадцать шестнадцать "
                     "семнадцать восемнадцать девятнадцать".split()))
WORDS = {w: i for i, w in NUM.items()}
WORDS.update(одна=1, одно=1, две=2, нуль=0)
for scale, words in [(10, "десять двадцать тридцать сорок пятьдесят шестьдесят семьдесят восемьдесят девяносто"),
                     (100, "сто двести триста четыреста пятьсот шестьсот семьсот восемьсот девятьсот")]:
    WORDS.update({word: i * scale for i, word in enumerate(words.split(), 1)})


def normalize(text):
    tokens = re.findall(r"[^\W_]+", unicodedata.normalize("NFKC", text).casefold().replace("ё", "е"))
    if tokens[:1] == ["открой"]:
        tokens.pop(0)
    result = []
    previous = 0
    for word in tokens:
        value = WORDS.get(word)
        if value is None:
            result.append(word)
            previous = 0
        else:
            if (previous >= 100 and 0 < value < 100) or (20 <= previous < 100 and 0 < value < 10):
                result[-1] = str(int(result[-1]) + value)
            else:
                result.append(str(value))
            previous = value
    return " ".join(result)


def digest(key):
    return hashlib.sha256(key.encode()).hexdigest()


def migrate(db):
    version = db.execute("PRAGMA user_version").fetchone()[0]
    check(version in (0, 1, 2), 503, "schema_version")
    if version == 0:
        db.executescript(Path(__file__).with_name("001.sql").read_text("utf8"))
    if version < 2:
        db.executescript(Path(__file__).with_name("002.sql").read_text("utf8"))
    # No delivery session survives a process restart.
    db.execute("""UPDATE jobs SET outcome=CASE WHEN sent IS NULL THEN 'UNAVAILABLE'
                ELSE 'UNKNOWN' END WHERE outcome IS NULL""")
    db.commit()


class Store:
    def __init__(self, path, clock=time.time, blocked=()):
        self.db = sqlite3.connect(path, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA foreign_keys=ON")
        self.db.execute("PRAGMA journal_mode=WAL")
        migrate(self.db)
        self.clock, self.blocked = clock, set(blocked)
        self.lock = threading.RLock()
        self.live = {}

    def atomic(self, fn, *args):
        with self.lock, self.db:
            self.db.execute("BEGIN IMMEDIATE")
            now = int(self.clock())
            self.db.execute("""UPDATE jobs SET outcome=CASE WHEN sent IS NULL THEN 'UNAVAILABLE'
                ELSE 'UNKNOWN' END WHERE expiresAt<=? AND outcome IS NULL""", (now,))
            return fn(now, *args)

    def device(self, owner, did, key=None, cap=None):
        row = self.db.execute("SELECT * FROM devices WHERE owner=? AND deviceId=? AND revoked=0",
                              (owner, identifier(did))).fetchone()
        check(row, 403, "device_denied")
        if key is not None:
            check(isinstance(key, str) and hmac.compare_digest(row["secretHash"], digest(key)),
                  403, "device_denied")
        if cap:
            check(cap in json.loads(row["capabilities"]), 403, "missing_capability")
        return row

    def cards(self, owner, did=None):
        result = []
        for row in self.db.execute("SELECT * FROM sites WHERE owner=? ORDER BY siteId", (owner,)):
            if did and (row["deviceId"] != did or not row["enabled"]):
                continue
            card = dict(row)
            del card["owner"]
            card["enabled"] = bool(card["enabled"])
            card["aliases"] = [x[0] for x in self.db.execute(
                "SELECT phrase FROM aliases WHERE owner=? AND siteId=? ORDER BY rowid", (owner, row["siteId"]))]
            result.append(card)
        return result

    def invalidate(self, now, owner, site, revoke=True):
        if revoke:
            self.db.execute("""UPDATE jobs SET cancelled=?,outcome=CASE WHEN sent IS NULL THEN 'DENIED'
                ELSE 'UNKNOWN' END WHERE owner=? AND siteId=? AND outcome IS NULL""", (now, owner, site))
        self.db.execute("DELETE FROM sites WHERE owner=? AND siteId=?", (owner, site))

    def edit(self, now, owner, method, data):
        check(data.keys() <= {"siteId", "name", "aliases", "url", "deviceId", "route", "enabled", "revision"})
        cards = self.cards(owner)
        old = {}
        if method != "POST":
            sid = identifier(data.get("siteId"))
            old = next((c for c in cards if c["siteId"] == sid), None)
            check(old, 404, "site_not_found")
            if method == "GET":
                return old
            check(type(data.get("revision")) is int and data["revision"] == old["revision"], 409, "stale")
            if method == "DELETE":
                self.invalidate(now, owner, sid)
                return {"deleted": sid}
        else:
            check("siteId" not in data and "revision" not in data)
            check(len(cards) < 32, 409, "site_limit")
        card = {"aliases": [], "enabled": True, **old, **data}
        name = label(card.get("name"))
        aliases = card["aliases"]
        check(normalize(name) and isinstance(aliases, list) and len(aliases) <= 16)
        aliases = [label(a) for a in aliases]
        check(all(map(normalize, aliases)) and len(set(aliases)) == len(aliases))
        check(type(card["enabled"]) is bool and card.get("route") in ("cloud", "local", "hybrid"))
        self.device(owner, card.get("deviceId"), cap="open_site")
        changed = any(card[k] != old.get(k) for k in ("enabled", "deviceId", "route")) or card.get("url") != old.get("url")
        if old:
            self.invalidate(now, owner, old["siteId"], revoke=changed)
        sid = secrets.token_hex(12) if changed else old["siteId"]
        self.db.execute("INSERT INTO sites VALUES(?,?,?,?,?,?,?,?)",
                        (owner, sid, name, address(card.get("url")), card["deviceId"], card["route"],
                         card["enabled"], old.get("revision", 0) + 1))
        self.db.executemany("INSERT INTO aliases VALUES(?,?,?)", [(owner, sid, a) for a in aliases])
        return next(c for c in self.cards(owner) if c["siteId"] == sid)

    def resolve(self, owner, text):
        phrase = normalize(label(text, 300))
        found = [{k: c[k] for k in ("siteId", "deviceId", "route", "name")}
                 for c in self.cards(owner) if c["enabled"] and
                 phrase in map(normalize, [c["name"], *c["aliases"]])]
        result = {"text": text, "say": None, "action": None}
        if len(found) == 1:
            return dict(result, status="site_intent", action="open_site", site=found[0])
        return dict(result, status="ambiguous" if found else "no_match", choices=found)

    def online(self, now, owner, did):
        session = self.live.get((owner, did))
        return session if session and now - session["seen"] < 6 and now < session["until"] else None

    def devices(self, now, owner, method, data):
        if method == "GET":
            rows = []
            for row in self.db.execute("SELECT * FROM devices WHERE owner=?", (owner,)):
                d = dict(row)
                del d["secretHash"], d["owner"]
                d.update(online=bool(self.online(now, owner, d["deviceId"])),
                         capabilities=json.loads(d["capabilities"]), revoked=bool(d["revoked"]))
                rows.append(d)
            return {"devices": rows}
        did = identifier(data.get("deviceId"))
        if method == "DELETE":
            self.device(owner, did)
            for c in self.cards(owner):
                if c["deviceId"] == did:
                    self.invalidate(now, owner, c["siteId"])
            self.db.execute("UPDATE devices SET revoked=1,secretHash=NULL WHERE owner=? AND deviceId=?", (owner, did))
            self.db.execute("""UPDATE jobs SET cancelled=?,outcome=CASE WHEN sent IS NULL THEN 'DENIED'
                ELSE 'UNKNOWN' END WHERE owner=? AND source=? AND outcome IS NULL""", (now, owner, did))
            self.live.pop((owner, did), None)
            return {"revoked": did}
        check(set(data) == {"deviceId", "name", "platform", "version", "capabilities"})
        caps = data["capabilities"]
        check(isinstance(caps, list) and 1 <= len(caps) <= 2 and
              all(c in ("controller", "open_site") for c in caps))
        key = secrets.token_urlsafe(32)
        row = self.db.execute("INSERT OR IGNORE INTO devices VALUES(?,?,?,?,?,?,?,NULL,0)",
                              (owner, did, label(data["name"]), label(data["platform"], 32),
                               label(data["version"], 32), json.dumps(caps), digest(key)))
        check(row.rowcount, 409, "device_exists")
        return {"deviceId": did, "deviceKey": key}

    def job(self, owner, did, op):
        check(isinstance(op, str) and re.fullmatch("[0-9a-f]{32}", op))
        return self.db.execute("SELECT * FROM jobs WHERE owner=? AND deviceId=? AND op=?",
                               (owner, identifier(did), op)).fetchone()

    @staticmethod
    def report(row):
        return {k: row[k] for k in ("op", "deviceId", "siteId", "created", "expiresAt",
                                     "sent", "ack", "outcome", "cancelled")}

    def request(self, now, owner, admin, method, path, data, source, key):
        check(owner not in self.blocked, 403, "parental_block")
        if path == "devices":
            check(admin, 403, "owner_required")
            return self.devices(now, owner, method, data)
        if path == "sites" and method != "GET":
            check(admin, 403, "owner_required")
            return self.edit(now, owner, method, data)
        if path == "history":
            check(admin, 403, "owner_required")
            return {"jobs": [self.report(r) for r in self.db.execute(
                "SELECT * FROM jobs WHERE owner=? ORDER BY created DESC,rowid DESC LIMIT 100", (owner,))]}
        if path == "sites" and admin:
            return self.edit(now, owner, method, data) if data else {"sites": self.cards(owner)}
        check(key, 403, "device_denied")
        self.device(owner, source, key, "controller")
        self.db.execute("UPDATE devices SET lastSeen=? WHERE owner=? AND deviceId=?", (now, owner, source))
        if path == "sites":
            cards = self.cards(owner)
            if data:
                cards = [c for c in cards if c["siteId"] == identifier(data.get("siteId"))]
                check(cards, 404, "site_not_found")
            for c in cards:
                del c["url"]
            return cards[0] if data else {"sites": cards}
        if path == "resolve":
            return self.resolve(owner, data.get("text"))
        return self.dispatch(now, owner, source, method, data)

    def dispatch(self, now, owner, source, method, data):
        """Only after controller authorization or verified device consent."""
        check(owner not in self.blocked, 403, "parental_block")
        did, op = data.get("deviceId"), data.get("op")
        row = self.job(owner, did, op)
        args = (owner, did, op)
        if method == "POST":
            check(set(data) == {"v", "type", "op", "deviceId", "siteId", "expiresAt"}
                  and type(data["v"]) is int and data["v"] == 1 and data["type"] == "open_site"
                  and type(data["expiresAt"]) is int)
            sid = identifier(data["siteId"])
            if row:
                check(row["siteId"] == sid, 409, "op_conflict")
            else:
                self.device(owner, did, cap="open_site")
                site = self.db.execute("SELECT * FROM sites WHERE owner=? AND siteId=? AND deviceId=?",
                                       (owner, sid, did)).fetchone()
                session = self.online(now, owner, did)
                expires = min(now + 15, data["expiresAt"])
                check(0 <= data["expiresAt"] < 2**63)
                outcome = None
                if not site or not site["enabled"] or site["route"] == "local":
                    outcome = "DENIED"
                elif expires <= now or not session or sid not in session["ready"]:
                    outcome = "UNAVAILABLE"
                self.db.execute("INSERT INTO jobs VALUES(?,?,?,?,?,?,?,NULL,NULL,?,NULL)",
                                (*args, sid, source, now, expires, outcome))
        else:
            check(set(data) == {"op", "deviceId"})
            check(row, 404, "job_not_found")
            if method == "DELETE" and not row["outcome"]:
                self.db.execute("""UPDATE jobs SET cancelled=?, outcome=CASE WHEN sent IS NULL THEN
                    'UNAVAILABLE' ELSE 'UNKNOWN' END WHERE owner=? AND deviceId=? AND op=?""", (now, *args))
        return self.report(self.job(*args))

    def disconnect(self, now, owner, did, session):
        if self.live.get((owner, did)) is session:
            del self.live[owner, did]
            self.db.execute("""UPDATE jobs SET outcome=CASE WHEN sent IS NULL THEN 'UNAVAILABLE'
                ELSE 'UNKNOWN' END WHERE owner=? AND deviceId=? AND outcome IS NULL""", (owner, did))

    def connect(self, now, owner, did, key, until):
        check(owner not in self.blocked, 403, "parental_block")
        check(key, 403, "device_denied")
        self.device(owner, did, key, "open_site")
        old = self.live.get((owner, did))
        if old:
            self.disconnect(now, owner, did, old)
        session = {"seen": now, "until": until, "ready": set(), "sent": set(), "snapshot": None}
        self.live[owner, did] = session
        self.touch(now, owner, did, session)
        return session

    def touch(self, now, owner, did, session):
        session["seen"] = now
        self.db.execute("UPDATE devices SET lastSeen=? WHERE owner=? AND deviceId=?", (now, owner, did))

    def receive(self, now, owner, did, session, msg):
        check(self.online(now, owner, did) is session, 403, "disconnected")
        kind = msg.get("type", "result")
        if kind == "heartbeat":
            self.touch(now, owner, did, session)
            return {"type": "pong", "time": now}
        if kind == "ready":
            ids = msg.get("sites")
            check(isinstance(ids, list) and len(ids) <= 32)
            allowed = {c["siteId"] for c in self.cards(owner, did)}
            session["ready"] = {identifier(s) for s in ids} & allowed
            return {"type": "ready", "sites": sorted(session["ready"])}
        op = msg.get("op")
        job = self.job(owner, did, op)
        check(job and job["sent"] is not None and (job["outcome"] or op in session["sent"]), 409, "not_sent")
        if not job["outcome"]:
            if kind == "ack":
                self.db.execute("UPDATE jobs SET ack=COALESCE(ack,?) WHERE owner=? AND deviceId=? AND op=?",
                                (now, owner, did, op))
            else:
                check(kind == "result" and msg.get("outcome") in ("OK", "DENIED", "UNKNOWN"))
                self.db.execute("UPDATE jobs SET outcome=? WHERE owner=? AND deviceId=? AND op=?",
                                (msg["outcome"], owner, did, op))
        return {"type": "receipt", "op": op, "outcome": self.job(owner, did, op)["outcome"]}

    def poll(self, now, owner, did, session):
        check(self.online(now, owner, did) is session, 403, "disconnected")
        cards = self.cards(owner, did)
        if cards != session["snapshot"]:
            session["snapshot"] = cards
            session["ready"].intersection_update(c["siteId"] for c in cards)
            return {"v": 1, "type": "registry", "sites": cards}
        for op in list(session["sent"]):
            row = self.job(owner, did, op)
            if row["outcome"]:
                session["sent"].discard(op)
                if row["cancelled"]:
                    return {"v": 1, "type": "cancel", "op": op, "deviceId": did, "siteId": row["siteId"]}
        row = self.db.execute("""SELECT * FROM jobs WHERE owner=? AND deviceId=? AND outcome IS NULL
            AND sent IS NULL ORDER BY rowid LIMIT 1""", (owner, did)).fetchone()
        if not row:
            return None
        op = row["op"]
        if row["siteId"] not in session["ready"]:
            self.db.execute("UPDATE jobs SET outcome='UNAVAILABLE' WHERE owner=? AND deviceId=? AND op=?",
                            (owner, did, op))
            return None
        self.db.execute("UPDATE jobs SET sent=? WHERE owner=? AND deviceId=? AND op=?", (now, owner, did, op))
        session["sent"].add(op)
        return {"v": 1, "type": "open_site", "deviceId": did, "op": op,
                "siteId": row["siteId"], "expiresAt": row["expiresAt"]}
