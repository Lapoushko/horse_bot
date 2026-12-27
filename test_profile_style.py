import base64
import importlib
import json
import sys
import types
import unittest
from unittest.mock import patch


from pathlib import Path
archive = str(Path(__file__).resolve().parent / "voice_server")
profiles = types.ModuleType("profiles")
profiles.STORAGE = None
profiles.DEMO_PROFILES = {name: {"dance": "Танец", "blink": "Мигание"}
                          for name in ("demo-light", "demo-dance")}
profiles.ProfileStoreError = type("ProfileStoreError", (Exception,), {})
profiles.normalize_phrase = str.casefold
PLAN = [["dance", "blink"], ["blink"]]
profiles.list_commands = lambda *_: [{"phrase_key": "световой танец",
                                      "phrase": "Световой танец", "steps": PLAN}]
profiles.single_action = lambda steps: None
sys.modules["profiles"] = profiles
sys.path.insert(0, archive)
index = importlib.import_module("index")
settings = importlib.import_module("toy_settings")


class ProfileStyleTests(unittest.TestCase):
    def setUp(self):
        self.calls = []
        self.utterance = "Привет"
        self.context = types.SimpleNamespace(function_folder_id="test")
        for target in (
            patch.object(index, "call_api", side_effect=self.model),
            patch.object(settings, "request_settings", side_effect=self.preferences),
        ):
            target.start()
            self.addCleanup(target.stop)

    def preferences(self, profile, context):
        data = {"voice": "default"}
        if profile in self.styles:
            data["style"] = self.styles[profile]
        return json.dumps(data).encode()

    def model(self, url, data, *args, **kwargs):
        if url == index.SPEECHKIT_URL:
            return {"result": self.utterance}
        request = json.loads(data)
        prompt = request["messages"][0]["content"]
        self.calls.append(prompt)
        if "response_format" in request:
            choice = {"decision": "routine_1", "reply": ""} if self.utterance == "Потанцуй" else {
                "decision": "chat", "reply": "Привет!"}
            text = json.dumps(choice)
        else:
            text = next(instruction for instruction in settings.STYLE_PROMPTS.values()
                        if instruction in prompt)
        return {"choices": [{"message": {"content": text}}]}

    def reply(self, profile, audio=False):
        body = {"profile_id": profile, "mode": "dialogue", "history": []}
        body.update({"audio": base64.b64encode(b"\x00\x00").decode()} if audio else {"text": self.utterance})
        result = index.handler({"httpMethod": "POST", "body": json.dumps(body)}, self.context)
        self.assertEqual(result["statusCode"], 200, result)
        return json.loads(result["body"])

    def test_styles_after_routing_for_text_and_audio(self):
        self.styles = {"demo-light": "calm", "demo-dance": "playful"}
        replies = [self.reply(profile, audio=audio)["say"]
                   for profile, audio in (("demo-light", False), ("demo-dance", True))]
        self.assertEqual(replies, [settings.STYLE_PROMPTS["calm"], settings.STYLE_PROMPTS["playful"]])
        self.assertEqual(self.calls[0], self.calls[2])
        self.assertNotEqual(self.calls[1], self.calls[3])

    def test_command_preserves_steps(self):
        self.styles = {"demo-light": "calm", "demo-dance": "playful"}
        for utterance in ("Потанцуй", "Световой танец"):
            self.utterance = utterance
            for profile in self.styles:
                reply = self.reply(profile)
                self.assertEqual(reply["steps"], PLAN)
                self.assertIsNone(reply["say"])
        self.assertEqual(self.calls, [index.DIALOGUE_PROMPT] * 2)

    def test_missing_style_uses_default(self):
        self.styles = {}
        self.assertEqual(self.reply("demo-light")["say"], "Привет!")
        self.assertEqual(self.calls, [index.DIALOGUE_PROMPT])


if __name__ == "__main__":
    unittest.main()
