import json
import os
import re
from concurrent.futures import ThreadPoolExecutor
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, Request, build_opener
from xml.etree import ElementTree

DEMO_PROFILES = {
    "demo-dance": {"dance": "Танцевать, двигаться под музыку, исполнить танец."},
    "demo-light": {"blink": "Помигать огнями или подать световой сигнал."},
}
SUPPORTED_ACTIONS = {"dance", "blink", "say"}


class ProfileStoreError(Exception):
    pass


class ProfileConflict(Exception):
    pass


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


STORAGE = build_opener(NoRedirect())


def normalize_phrase(text):
    return " ".join(re.findall(r"[^\W_]+", text.casefold().replace("ё", "е")))


def validate_steps(steps):
    if not isinstance(steps, list) or not steps:
        raise ValueError("Add at least one step")
    for step in steps:
        if not isinstance(step, list) or not step:
            raise ValueError("Choose at least one action in each step")
        if any(not isinstance(action, str) or action not in SUPPORTED_ACTIONS for action in step):
            raise ValueError("Unsupported action")
        if len(set(step)) != len(step):
            raise ValueError("Use each action only once per step")
    return steps


def command_steps(command):
    steps = validate_steps(command.get("steps", [[command.get("action")]]))
    say = command.get("say")
    speech_steps = sum("say" in step for step in steps)
    if speech_steps:
        if speech_steps > 4 or len(steps) > 16 or not isinstance(say, str) or not say.strip() or len(say) > 240:
            raise ValueError("Provide say up to 240 characters, up to 4 say actions and 16 steps")
    elif say is not None:
        raise ValueError("Add a say action to speak the supplied text")
    return steps


def single_action(steps):
    return steps[0][0] if len(steps) == 1 and len(steps[0]) == 1 else None


def profile_request(profile_id, context, *, speech=False, **options):
    bucket = os.environ["PROFILE_BUCKET"]
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", bucket):
        raise ProfileStoreError("Invalid bucket configuration")
    headers = {"Authorization": f"Bearer {context.token['access_token']}"}
    headers.update(options.pop("headers", {}))
    return Request(
        f"https://storage.yandexcloud.net/{bucket}/profiles/{profile_id}{'.speech' if speech else ''}.json",
        headers=headers,
        **options,
    )


def load_profile(profile_id, context, *, speech=False):
    try:
        with STORAGE.open(profile_request(profile_id, context, speech=speech), timeout=4) as result:
            commands = json.load(result)
            etag = result.headers["ETag"]
    except HTTPError as error:
        if error.code == 404:
            try:
                details = ElementTree.fromstring(error.read())
                if details.findtext("Code") == "NoSuchKey":
                    return {}, None
            except ElementTree.ParseError:
                pass
        raise ProfileStoreError(f"Object Storage read returned {error.code}") from error
    except (URLError, TimeoutError, ValueError, KeyError) as error:
        raise ProfileStoreError("Unable to read profile") from error
    if not isinstance(commands, dict) or not etag:
        raise ProfileStoreError("Unexpected profile data")
    for phrase_key, command in commands.items():
        if (
            not isinstance(command, dict)
            or not isinstance(command.get("phrase"), str)
            or normalize_phrase(command["phrase"]) != phrase_key
        ):
            raise ProfileStoreError("Invalid command in saved profile")
        try:
            command_steps(command)
        except ValueError as error:
            raise ProfileStoreError("Invalid action steps in saved profile") from error
    return commands, etag


def list_commands(profile_id, context):
    with ThreadPoolExecutor(max_workers=1) as executor:
        speech_request = executor.submit(load_profile, profile_id, context, speech=True)
        commands, _ = load_profile(profile_id, context)
        spoken, _ = speech_request.result()
    commands.update(spoken)
    result = []
    for phrase_key, command in sorted(commands.items()):
        steps = command_steps(command)
        entry = {
            "phrase_key": phrase_key,
            "phrase": command["phrase"],
            "action": single_action(steps),
            "steps": steps,
        }
        if command.get("say") is not None:
            entry["say"] = command["say"]
        result.append(entry)
    return result


def save_command(profile_id, phrase, steps, context, say=None):
    phrase_key = normalize_phrase(phrase)
    action = single_action(steps)
    command = {"phrase": phrase, "action": action} if action else {"phrase": phrase, "steps": steps}
    if say is not None:
        command["say"] = say
    command_steps(command)
    if say is not None:
        write_command(profile_id, phrase_key, command, context, speech=True)
    else:
        write_command(profile_id, phrase_key, command, context)
        write_command(profile_id, phrase_key, None, context, speech=True)


def write_command(profile_id, phrase_key, command, context, *, speech=False):
    for _ in range(3):
        commands, etag = load_profile(profile_id, context, speech=speech)
        if commands.get(phrase_key) == command:
            return
        if command is None:
            commands.pop(phrase_key)
        else:
            commands[phrase_key] = command
        condition = {"If-Match": etag} if etag else {"If-None-Match": "*"}
        request = profile_request(
            profile_id,
            context,
            speech=speech,
            method="PUT",
            data=json.dumps(commands, ensure_ascii=False).encode("utf-8"),
            headers={"Content-Type": "application/json", **condition},
        )
        try:
            with STORAGE.open(request, timeout=4):
                return
        except HTTPError as error:
            if error.code in (409, 412) or (error.code == 404 and etag):
                continue
            raise ProfileStoreError(f"Object Storage write returned {error.code}") from error
        except (URLError, TimeoutError) as error:
            raise ProfileStoreError("Unable to save profile") from error
    raise ProfileConflict("Profile changed during concurrent writes")
