"""Routes preferences alongside the current command administration API."""

import base64
import binascii
import json

import profile_admin
from index import response
from toy_settings import SettingsStoreError, load_settings, save_settings


def handler(event, context):
    query = event.get("queryStringParameters") or {}
    method = event.get("httpMethod")
    profile_id = query.get("profile_id")

    if method == "GET" and query.get("resource") == "preferences":
        operation = load_settings
        arguments = (profile_id, context)
    elif method == "PUT":
        try:
            body = event.get("body")
            if event.get("isBase64Encoded") and isinstance(body, str):
                body = base64.b64decode(body, validate=True)
            data = body if isinstance(body, dict) else json.loads(body)
        except (ValueError, TypeError, binascii.Error):
            return profile_admin.handler(event, context)
        if not isinstance(data, dict) or data.get("resource") != "preferences":
            return profile_admin.handler(event, context)
        operation = save_settings
        profile_id = data.get("profile_id")
        arguments = (profile_id, context, data.get("voice"), data.get("style"))
    else:
        return profile_admin.handler(event, context)

    try:
        settings = operation(*arguments)
    except ValueError as error:
        return response(400, {"error": str(error)})
    except SettingsStoreError as error:
        print(f"Preferences: {error}")
        return response(502, {"error": "Could not access profile preferences"})

    result = {"profile_id": profile_id, **settings}
    if method == "PUT":
        result["status"] = "saved"
    return response(200, result)
