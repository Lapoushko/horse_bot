import hashlib
import json
import os
import re
import secrets
import time
from urllib.error import HTTPError
from urllib.request import HTTPRedirectHandler, Request, build_opener
from xml.etree import ElementTree


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


STORAGE = build_opener(NoRedirect())
MAX_PAIRS = 5


def history_key(owner, profile):
    payload = json.dumps([*owner, profile], separators=(",", ":"), ensure_ascii=False)
    return "dialogue/" + hashlib.sha256(payload.encode()).hexdigest() + ".json"


class Memory:
    def __init__(self, bucket, owner, profile, context):
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", bucket):
            raise ValueError("Invalid history bucket")
        self.url = "https://storage.yandexcloud.net/" + bucket + "/" + history_key(owner, profile)
        self.headers = {"Authorization": f"Bearer {context.token['access_token']}"}
        self.ttl = int(os.getenv("TOY_HISTORY_TTL_SECONDS", "86400"))
        if not 60 <= self.ttl <= 86400:
            raise ValueError("Invalid history TTL")

    def read(self):
        try:
            with STORAGE.open(Request(self.url, headers=self.headers), timeout=2) as reply:
                etag = reply.headers["ETag"]
                data = json.loads(reply.read(32769))
        except HTTPError as error:
            with error:
                if error.code == 404:
                    details = ElementTree.fromstring(error.read(4096))
                    if details.findtext("Code") == "NoSuchKey":
                        return {"epoch": "", "pairs": []}, None
            raise
        cutoff = time.time() - self.ttl
        data["pairs"] = [pair for pair in data["pairs"] if pair["time"] > cutoff][-MAX_PAIRS:]
        return data, etag

    def write(self, snapshot, etag):
        condition = {"If-Match": etag} if etag else {"If-None-Match": "*"}
        request = Request(self.url, data=json.dumps(snapshot, ensure_ascii=False).encode(), method="PUT",
                          headers={**self.headers, **condition, "Content-Type": "application/json"})
        try:
            with STORAGE.open(request, timeout=2):
                return True
        except HTTPError as error:
            with error:
                if error.code in (409, 412) or (etag and error.code == 404):
                    return False
            raise

    def append(self, snapshot, etag, result):
        texts = (result.get("text"), result.get("say"))
        if not all(isinstance(text, str) and text.strip() for text in texts):
            return
        pair = {"time": time.time(), "messages": [
            {"role": role, "text": text.strip()[:300]}
            for role, text in zip(("user", "assistant"), texts)
        ]}
        epoch = snapshot["epoch"]
        for attempt in range(3):
            if attempt:
                snapshot, etag = self.read()
                if snapshot["epoch"] != epoch:
                    return
            pairs = sorted([*snapshot["pairs"], pair], key=lambda entry: entry["time"])[-MAX_PAIRS:]
            if self.write({"epoch": epoch, "pairs": pairs}, etag):
                return
        raise OSError("History update conflict")

    def clear(self):
        snapshot = {"epoch": secrets.token_hex(16), "pairs": []}
        for _ in range(3):
            _, etag = self.read()
            if self.write(snapshot, etag):
                return
        raise OSError("History clear conflict")


def messages(snapshot):
    return [message for pair in snapshot["pairs"] for message in pair["messages"]]
