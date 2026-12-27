import base64
import hashlib
import io
import json
import sys
import types
import unittest
import wave
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch
from urllib.parse import parse_qs

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "voice_server"))

import dialogue_memory
import deploy_voice
import index
import mobile_api
import preferences_api
import profiles
import toy_settings
import voice_output


CONTEXT = types.SimpleNamespace(function_folder_id="test", token={"access_token": "private-token"})
PROFILE = "demo-light"
PLAN = [["blink", "say"], ["dance"]]
PHRASE = "Световой танец"


def event(body, method="POST", path="/v1/dialogue", **extra):
    return {"body": json.dumps(body), "httpMethod": method, "path": path, **extra}


def payload(result, status=200):
    assert result["statusCode"] == status, result
    return json.loads(result["body"])


def completion(content):
    return {"choices": [{"message": {"content": content}}]}


class VoiceTests(unittest.TestCase):
    def test_preference_round_trip_for_app_enums(self):
        stored = {}

        def storage(profile, context, value=None):
            if value is not None:
                stored[profile] = json.dumps(value).encode()
            return stored.get(profile)

        with patch.object(toy_settings, "request_settings", side_effect=storage):
            for style, voice in zip(("friendly", "playful", "concise"), voice_output.VOICES):
                settings = {"profile_id": PROFILE, "resource": "preferences", "style": style, "voice": voice}
                saved = payload(preferences_api.handler(event(settings, method="PUT"), CONTEXT))
                read = payload(preferences_api.handler(event({}, method="GET", queryStringParameters={
                    "profile_id": PROFILE, "resource": "preferences"}), CONTEXT))
                for result in (saved, read):
                    self.assertEqual((result["style"], result["voice"]), (style, voice))

    def test_every_style_has_same_routing_for_text_and_audio(self):
        for style in toy_settings.STYLE_PROMPTS:
            for body in ({"text": "Расскажи о дожде"}, {"audio": "AAA="}):
                with self.subTest(style=style, body=body), redirect_stdout(io.StringIO()) as logs:
                    prompts = []

                    def model(url, data, *args, **kwargs):
                        if url == index.SPEECHKIT_URL:
                            return {"result": "Расскажи о дожде"}
                        prompts.append(json.loads(data)["messages"][0]["content"])
                        if len(prompts) == 1:
                            return completion(json.dumps({"decision": "chat", "reply": "Ответ"}))
                        return completion(f"Ответ в стиле {style}")

                    with (
                        patch.object(index, "load_settings", return_value={"voice": "soft", "style": style}),
                        patch.object(index, "list_commands", return_value=[]),
                        patch.object(index, "call_api", side_effect=model),
                        patch.dict("os.environ", {"TOY_TTS_ENABLED": "0"}),
                    ):
                        result = payload(index.handler(event({"profile_id": PROFILE, "mode": "dialogue", **body}), CONTEXT))
                    self.assertEqual(prompts[0], index.DIALOGUE_PROMPT)
                    if style == "neutral":
                        self.assertEqual(len(prompts), 1)
                    else:
                        self.assertIn(toy_settings.STYLE_PROMPTS[style], prompts[1])
                    self.assertNotIn("audio_wav", result)
                    timing = json.loads(logs.getvalue())
                    self.assertEqual(set(timing), {"event", "stt_ms", "profile_ms", "generation_ms",
                                                   "tts_ms", "total_ms", "tts"})
                    self.assertNotIn(result["text"], logs.getvalue())

    def test_voice_mapping_wav_and_fallback(self):
        class Reply(io.BytesIO):
            pass

        for name, (speaker, emotion, speed) in voice_output.VOICES.items():
            pcm = b"\x00\x80" * (30 * voice_output.RATE)
            with patch.object(voice_output.STORAGE, "open", return_value=Reply(pcm)) as open_request:
                audio = base64.b64decode(voice_output.synthesize("Привет", name, CONTEXT))
                sent = parse_qs(open_request.call_args.args[0].data.decode())
                self.assertEqual([sent[key][0] for key in ("voice", "emotion", "speed")],
                                 [speaker, emotion, speed])
            self.assertEqual(len(audio), 960044)
            self.assertEqual(audio[36:40], b"data")
            with wave.open(io.BytesIO(audio), "rb") as wav:
                self.assertEqual((wav.getnchannels(), wav.getsampwidth(), wav.getframerate()), (1, 2, 16000))
                self.assertEqual(wav.readframes(1), b"\x00\x80")
        for invalid in (b"", b"x", b"xx" * (30 * voice_output.RATE + 1)):
            with (patch.object(voice_output.STORAGE, "open", return_value=Reply(invalid)),
                  patch.dict("os.environ", {"TOY_TTS_ENABLED": "1"})):
                result = {"say": "Ответ"}
                voice_output.include_audio(result, {"voice": "soft"}, CONTEXT)
            self.assertEqual(result, {"say": "Ответ"})

    def test_exact_and_fuzzy_spoken_command_keep_original_parallel_plan(self):
        command = {"phrase": PHRASE, "phrase_key": profiles.normalize_phrase(PHRASE),
                   "steps": PLAN, "say": "Смотри, как я умею!"}
        with (patch.object(index, "list_commands", return_value=[command]),
              patch.object(index, "call_api", return_value=completion('{"decision":"routine_1","reply":""}')) as model):
            for style in ("friendly", "playful", "concise"):
                for phrase in (PHRASE, "Покажи световой танец"):
                    result = index.route_profile(phrase, PROFILE, CONTEXT, [], style)
                    self.assertEqual(result["steps"], PLAN)
                    self.assertEqual(result["say"], command["say"])
            self.assertEqual(model.call_count, 3)
            for call in model.call_args_list:
                self.assertEqual(json.loads(call.args[1])["messages"][0]["content"], index.DIALOGUE_PROMPT)
            command.pop("say")
            command["steps"] = [["blink", "dance"], ["blink"]]
            self.assertIsNone(index.route_profile(PHRASE, PROFILE, CONTEXT, [])["say"])

    def test_spoken_commands_are_stored_outside_legacy_records(self):
        with patch.object(profiles, "write_command") as write:
            profiles.save_command(PROFILE, PHRASE, PLAN, CONTEXT, say="Готово")
            self.assertEqual(write.call_args.kwargs, {"speech": True})
            with self.assertRaises(ValueError):
                profiles.save_command(PROFILE, PHRASE, PLAN, CONTEXT)
            profiles.save_command(PROFILE, PHRASE, [["blink"]], CONTEXT)
            self.assertIsNone(write.call_args.args[2])


class MemoryTests(unittest.TestCase):
    def test_existing_refresh_token_scopes_memory_to_each_phone(self):
        devices = {"toy": {"profiles": [PROFILE]}}
        owners = []
        with patch.dict("os.environ", {"TOY_SESSION_KEY": "71" * 32}):
            for byte in (b"a", b"b"):
                verifier = byte * 32
                digest = hashlib.sha256(verifier).hexdigest()
                old_refresh = mobile_api.issue("refresh", "toy", 60, digest)
                session = mobile_api.pairing("/v1/auth/refresh", {
                    "refresh_token": old_refresh, "verifier": verifier.hex(),
                }, devices)
                owner, allowed = mobile_api.authorized_profiles({
                    "headers": {"X-Toy-Session": session["access_token"]},
                }, {}, devices)
                self.assertEqual(allowed, [PROFILE])
                owners.append(owner)
            self.assertNotEqual(*owners)
            legacy = mobile_api.issue("device", "toy", 60)
            self.assertEqual(mobile_api.authorized_profiles({
                "headers": {"X-Toy-Session": legacy},
            }, {}, devices), (None, [PROFILE]))

    def test_owner_profile_and_pairing_isolation(self):
        keys = {
            dialogue_memory.history_key(owner, profile)
            for owner in (("account", "first"), ("account", "second"),
                          ("paired", "same-device", "phone-a"), ("paired", "same-device", "phone-b"))
            for profile in ("demo-light", "demo-dance")
        }
        self.assertEqual(len(keys), 8)

    def test_expiry_limit_and_clear_vs_inflight(self):
        class Reply(io.BytesIO):
            headers = {"ETag": "test-version"}

        history = [{"time": timestamp, "messages": [{"text": str(timestamp)}]} for timestamp in
                   [1, *range(995, 1002)]]
        with (
            patch.dict("os.environ", {"TOY_HISTORY_TTL_SECONDS": "60"}),
            patch.object(dialogue_memory.time, "time", return_value=1002),
            patch.object(dialogue_memory.STORAGE, "open", return_value=Reply(
                json.dumps({"epoch": "", "pairs": history}).encode())),
        ):
            memory = dialogue_memory.Memory("test-bucket", ("account", "owner"), PROFILE, CONTEXT)
            snapshot, etag = memory.read()
        self.assertEqual([pair["time"] for pair in snapshot["pairs"]], list(range(997, 1002)))
        with (patch.object(memory, "write", return_value=False) as write,
              patch.object(memory, "read", return_value=({"epoch": "cleared", "pairs": []}, "new"))):
            memory.append(snapshot, etag, {"text": "Вопрос", "say": "Ответ"})
            write.assert_called_once()

    def test_gateway_checks_access_and_replaces_client_history(self):
        accounts = {"one": {"profiles": [PROFILE]}, "two": {"profiles": [PROFILE]}}
        with (
            patch.dict("os.environ", {"TOY_SESSION_KEY": "71" * 32,
                                     "TOY_ACCOUNTS": mobile_api.encode(json.dumps(accounts).encode()),
                                     "TOY_HISTORY_BUCKET": "test-bucket"}),
            patch.object(mobile_api, "Memory") as memory,
            patch.object(mobile_api, "proxy", return_value=mobile_api.response(200, {
                "status": "chat", "text": "Вопрос", "say": "Ответ",
            })) as proxy,
            redirect_stdout(io.StringIO()),
        ):
            memory.return_value.read.return_value = ({"epoch": "", "pairs": []}, None)
            for user in accounts:
                token = mobile_api.issue("account", user, 60)
                headers = {"X-Toy-Session": token}
                payload(mobile_api.handler(event({"profile_id": "demo-dance"}, headers=headers), CONTEXT), 403)
                payload(mobile_api.handler(event({"profile_id": PROFILE, "text": "Вопрос",
                                                  "history": [{"text": "client data"}]}, headers=headers), CONTEXT))
                self.assertEqual(memory.call_args.args[1:3], (("account", user), PROFILE))
                self.assertEqual(proxy.call_args.args[2]["history"], [])
            payload(mobile_api.handler(event({}, method="DELETE", path=mobile_api.HISTORY_PATH,
                                             headers=headers, queryStringParameters={"profile_id": PROFILE}), CONTEXT))
            memory.return_value.clear.assert_called_once()

    def test_release_preserves_existing_gateway_routes(self):
        previous = deploy_voice.gateway_spec("previous", "service")
        previous["paths"]["/custom"] = {"get": {"description": "Unrelated operation"}}
        updated = deploy_voice.update_routes(previous, "voice", "service", {"previous"})
        self.assertIn("/custom", updated["paths"])
        for path, methods in updated["paths"].items():
            if path != "/custom":
                for method in methods.values():
                    self.assertEqual(method["x-yc-apigateway-integration"]["function_id"], "voice")


if __name__ == "__main__":
    unittest.main()
