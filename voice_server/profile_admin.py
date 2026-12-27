import base64
import json

from index import response
from profiles import (
    DEMO_PROFILES,
    ProfileConflict,
    ProfileStoreError,
    command_steps,
    list_commands,
    normalize_phrase,
    save_command,
    single_action,
)


def handler(event, context):
    method = event.get("httpMethod")
    if method not in ("GET", "PUT"):
        return response(405, {"error": "Use GET or PUT"})

    try:
        if method == "GET":
            payload = event.get("queryStringParameters") or {}
        else:
            body = event["body"]
            if event.get("isBase64Encoded"):
                body = base64.b64decode(body, validate=True)
            payload = json.loads(body)
        if not isinstance(payload, dict):
            raise ValueError("Expected object")
    except (KeyError, TypeError, ValueError):
        return response(400, {"error": "Expected a JSON object"})

    try:
        profile_id = payload.get("profile_id")
        if not isinstance(profile_id, str) or profile_id not in DEMO_PROFILES:
            return response(400, {"error": "Unknown test profile_id"})

        if method == "GET":
            commands = list_commands(profile_id, context)
            return response(200, {
                "profile_id": profile_id,
                "commands": [
                    {key: value for key, value in command.items() if key != "phrase_key"}
                    for command in commands
                ],
            })

        phrase = payload.get("phrase")
        if not isinstance(phrase, str) or len(phrase) > 100 or not normalize_phrase(phrase):
            return response(400, {"error": "Provide a phrase up to 100 characters"})
        try:
            steps = command_steps(payload)
        except ValueError as error:
            return response(400, {"error": str(error)})

        phrase = phrase.strip()
        say = payload.get("say")
        save_command(profile_id, phrase, steps, context, say=say)
        result = {
            "status": "saved", "profile_id": profile_id, "phrase": phrase,
            "action": single_action(steps), "steps": steps,
        }
        if say is not None:
            result["say"] = say
        return response(200, result)
    except ProfileConflict:
        return response(409, {"error": "Profile changed during concurrent writes"})
    except ProfileStoreError as error:
        print(error)
        return response(503, {"error": "Profile store unavailable"})
