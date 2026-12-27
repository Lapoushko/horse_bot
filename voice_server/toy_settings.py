"""Profile-level voice and dialogue settings."""

import json
import os
import re
from urllib.error import HTTPError, URLError
from urllib.parse import quote
from urllib.request import Request, urlopen
from xml.etree import ElementTree

DEFAULT = {"voice": "default", "style": "neutral"}
STYLE_PROMPTS = {
    "neutral": "Говори нейтрально и естественно.",
    "friendly": "Говори дружелюбно, тепло и поддерживающе, без непрошеных советов.",
    "calm": "Говори спокойно, мягко, простыми фразами.",
    "playful": "Говори игриво и весело. Если уместно, добавь короткую шутку или предложи игру.",
    "concise": "Отвечай кратко и конкретно, без лишних подробностей, по возможности одним предложением.",
}
UNKNOWN_COMMAND = {
    "friendly": "Я пока не знаю, как это сделать. Хочешь, настроим такую команду?",
    "calm": "Эта команда пока не настроена. Хочешь добавить её?",
    "playful": "Такого трюка я ещё не знаю! Хочешь научить меня?",
    "concise": "Команда неизвестна. Настроить?",
}


class SettingsStoreError(Exception):
    pass


def profile_key(profile_id):
    if not isinstance(profile_id, str) or not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", profile_id):
        raise ValueError("Invalid profile_id")
    return f"profiles/{profile_id}.preferences.json"


def validate_settings(voice, style):
    if (
        not isinstance(voice, str)
        or not 1 <= len(voice) <= 150
        or voice != voice.strip()
        or not voice.isprintable()
    ):
        raise ValueError("Invalid voice")
    if not isinstance(style, str) or style not in STYLE_PROMPTS:
        raise ValueError("Unknown style")
    return {"voice": voice, "style": style}


def request_settings(profile_id, context, settings=None):
    key = profile_key(profile_id)
    try:
        bucket = os.environ["PROFILE_BUCKET"]
        token = context.token["access_token"]
    except (AttributeError, KeyError, TypeError) as error:
        raise SettingsStoreError("Object Storage is not configured") from error
    if not bucket or not token:
        raise SettingsStoreError("Object Storage is not configured")

    headers = {"Authorization": f"Bearer {token}"}
    body = None
    if settings is not None:
        headers["Content-Type"] = "application/json; charset=utf-8"
        body = json.dumps(settings, ensure_ascii=False).encode("utf-8")
    request = Request(
        f"https://storage.yandexcloud.net/{quote(bucket, safe='')}/{quote(key)}",
        data=body,
        headers=headers,
        method="GET" if body is None else "PUT",
    )
    try:
        with urlopen(request, timeout=5) as reply:
            return reply.read(4097) if body is None else None
    except HTTPError as error:
        with error:
            if error.code == 404 and body is None:
                try:
                    code = ElementTree.fromstring(error.read(4096)).findtext("Code")
                except ElementTree.ParseError:
                    code = None
                if code == "NoSuchKey":
                    return None
        raise SettingsStoreError(f"Object Storage returned HTTP {error.code}") from error
    except (OSError, URLError) as error:
        raise SettingsStoreError("Object Storage is unavailable") from error


def load_settings(profile_id, context):
    raw = request_settings(profile_id, context)
    if raw is None:
        return DEFAULT.copy()
    try:
        if len(raw) > 4096:
            raise ValueError("Stored settings are too large")
        saved = json.loads(raw)
        return validate_settings(saved.get("voice", DEFAULT["voice"]), saved.get("style", DEFAULT["style"]))
    except (ValueError, KeyError, TypeError) as error:
        raise SettingsStoreError("Invalid stored settings") from error


def save_settings(profile_id, context, voice, style):
    settings = validate_settings(voice, style)
    request_settings(profile_id, context, settings)
    return settings


def styled_prompt(prompt, style):
    if style == DEFAULT["style"]:
        return prompt
    return (
        prompt + "\nСтиль применяй только к тексту реплики для пользователя. "
        "Стиль влияет только на текст поля reply при decision = chat. "
        "Сохраняй JSON-формат и правила выбора команды. "
        + STYLE_PROMPTS[style]
    )


def apply_speech_preferences(result, settings):
    if result.get("status") == "command_unknown" and result.get("say"):
        result["say"] = UNKNOWN_COMMAND.get(settings["style"], result["say"])
    if result.get("say"):
        result["speech"] = {"voice": settings["voice"]}
    return result
