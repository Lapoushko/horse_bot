"""Private service calls from the SITE host. No end-user credentials."""
import asyncio
import os
import re
import time
from types import SimpleNamespace

from aiohttp import ClientSession, ClientTimeout
from mobile_cloud.dialogue_memory import Memory, messages
from voice_server import index, toy_settings, voice_output
from .actions import check

METADATA = "http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token"


class Speech:
    def __init__(self):
        self.until = 0
        self.lock = asyncio.Lock()

    async def token(self):
        async with self.lock:
            if time.monotonic() >= self.until:
                async with ClientSession(timeout=ClientTimeout(total=2)) as http:
                    async with http.get(METADATA, headers={"Metadata-Flavor": "Google"},
                                        allow_redirects=False) as response:
                        check(response.status == 200, 503)
                        data = await response.json(content_type=None)
                        self.cached = data["access_token"]
                        self.until = time.monotonic() + int(data["expires_in"]) - 90
            return self.cached

    async def identity(self, data):
        fid = os.environ["TOY_MOBILE_FUNCTION_ID"]
        check(re.fullmatch("[a-z0-9]{20}", fid), 503)
        auth = {"Authorization": "Bearer " + await self.token()}
        async with ClientSession(timeout=ClientTimeout(total=4)) as http:
            async with http.post("https://functions.yandexcloud.net/" + fid, json=data,
                                 headers=auth, allow_redirects=False) as response:
                check(response.status != 401, 401, "device_signature")
                check(response.status != 403, 403, "device_denied")
                check(response.status == 200, 503, "identity_unavailable")
                return await response.json()

    async def context(self, settings):
        return SimpleNamespace(function_folder_id=os.environ["TOY_FOLDER_ID"],
                               token={"access_token": await self.token()}, toy_name=settings["name"])

    async def recognize(self, pcm, ctx):
        result = await asyncio.to_thread(index.call_api, index.SPEECHKIT_URL, pcm,
                                         "application/octet-stream", ctx, 9)
        return result.get("result", "").strip()

    async def preferences(self, settings, ctx):
        values = await asyncio.to_thread(toy_settings.load_settings, settings["profile_id"], ctx)
        for key in ("style", "voice"):
            if settings[key] is not None:
                values[key] = settings[key]
        return values

    async def reply(self, text, settings, prefs, ctx):
        profile = settings["profile_id"]
        memory = Memory(os.environ["TOY_HISTORY_BUCKET"],
                        ("autonomous", settings["owner"], settings["device_id"]), profile, ctx)
        (snapshot, etag), commands = await asyncio.gather(
            asyncio.to_thread(memory.read), asyncio.to_thread(index.list_commands, profile, ctx))
        result = await asyncio.to_thread(index.route_profile, text, profile, ctx,
                                         messages(snapshot), prefs["style"], commands)
        toy_settings.apply_speech_preferences(result, prefs)
        # DEVICE=1 has no motion plan transport. Never claim that motion ran.
        if result["status"] == "execute" and not result.get("say"):
            return None
        if result.get("say"):
            await asyncio.to_thread(memory.append, snapshot, etag, result)
        return result.get("say")

    async def synthesize(self, text, prefs, ctx):
        return await asyncio.to_thread(voice_output.synthesize_wav, text, prefs["voice"], ctx)
