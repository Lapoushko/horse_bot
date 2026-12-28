"""Publish the voice release behind the existing gateway."""

import argparse
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile

from deploy import GATEWAY, gateway_spec, grant, resource, yc
from mobile_api import ADMIN, RECOGNIZE

HERE = Path(__file__).resolve().parent
OLD_MOBILE = "esp32-mobile-api"


def version(function):
    return yc("serverless", "function", "version", "get-by-tag", "--function-id", function, "--tag", "$latest")


def new_version(function, previous, account, entrypoint, archive, changes, log_group):
    environment = {**previous.get("environment", {}), **changes}
    if any("," in value for value in environment.values()):
        raise ValueError("A function environment value contains a comma")
    args = ["serverless", "function", "version", "create", "--function-id", function,
            "--runtime", previous["runtime"], "--entrypoint", entrypoint,
            "--memory", str(int(previous["resources"]["memory"]) // 1048576) + "m",
            "--execution-timeout", "55s", "--service-account-id", account,
            "--source-path", str(archive)]
    if environment:
        args += ["--environment", ",".join(f"{key}={value}" for key, value in environment.items())]
    for secret in previous.get("secrets", []):
        args += ["--secret", ",".join(f"{key.replace('_', '-')}={secret[key]}"
                 for key in ("secret_id", "version_id", "key", "environment_variable") if secret.get(key))]
    if log_group:
        args += ["--log-group-id", log_group]
    yc(*args)


def bundle(directory, files, destination):
    with ZipFile(destination, "w", ZIP_DEFLATED) as archive:
        for name in files:
            archive.write(directory / name, name)
    return destination


def parse_spec(original):
    try:
        specification = json.loads(original)
    except ValueError:
        try:
            import yaml
        except ImportError as error:
            raise ValueError("Install PyYAML to read the existing YAML gateway specification: py -m pip install PyYAML") from error
        try:
            specification = yaml.safe_load(original)
        except yaml.YAMLError as error:
            raise ValueError("Gateway API specification contains invalid YAML") from error
    return specification


def read_gateway(gateway_id):
    original = subprocess.run(
        ["yc", "serverless", "api-gateway", "get-spec", "--id", gateway_id],
        check=True, stdout=subprocess.PIPE, encoding="utf-8-sig", timeout=60,
    ).stdout
    specification = parse_spec(original)
    if isinstance(specification, dict):
        envelope = specification.get("openapi_spec") or specification.get("openapiSpec")
        if isinstance(envelope, str):
            original = envelope
            specification = parse_spec(original)
    if not isinstance(specification, dict) or not isinstance(specification.get("paths"), dict):
        raise ValueError("Gateway API specification could not be read")
    return original, specification


def update_routes(current, mobile, account, eligible_ids):
    for path, methods in gateway_spec(mobile, account)["paths"].items():
        existing = current["paths"].setdefault(path, {})
        for method, operation in methods.items():
            integration = operation["x-yc-apigateway-integration"]
            if method in existing:
                previous = existing[method].get("x-yc-apigateway-integration", {})
                if previous.get("function_id") not in eligible_ids:
                    raise ValueError(f"Existing {method.upper()} {path} belongs to another integration")
                previous.update(integration)
                previous.pop("tag", None)
            else:
                existing[method] = operation
    return current


def install(args):
    if any(not re.fullmatch(r"[a-z0-9]{20}", url.rsplit("/", 1)[-1]) for url in (RECOGNIZE, ADMIN)) or ADMIN == RECOGNIZE:
        raise ValueError("Set distinct TOY_ADMIN_ID and TOY_RECOGNIZE_ID")
    old_recognize = RECOGNIZE.rsplit("/", 1)[-1]
    old_admin = ADMIN.rsplit("/", 1)[-1]
    folder = yc("serverless", "function", "get", "--id", old_recognize)["folder_id"]
    functions = yc("serverless", "function", "list", folder=folder)
    old_mobile = next(item["id"] for item in functions if item["name"] == OLD_MOBILE)
    recognize_config, admin_config, mobile_config = map(version, (old_recognize, old_admin, old_mobile))
    # On upgrades keep the current users, pairing verifiers and session signing key.
    active = next((f for f in functions if f["name"] == "esp32-voice-v2-mobile"), None)
    if active:
        mobile_config = version(active["id"])
    for config in (recognize_config, admin_config):
        if not config.get("environment", {}).get("PROFILE_BUCKET"):
            raise ValueError("PROFILE_BUCKET missing from existing function configuration")
    if not {"TOY_SESSION_KEY", "TOY_ACCOUNTS"} <= mobile_config.get("environment", {}).keys():
        raise ValueError("Missing existing session configuration")
    mobile_account = mobile_config["service_account_id"]
    gateway = next(item for item in yc("serverless", "api-gateway", "list", folder=folder)
                   if item["name"] == GATEWAY)
    original, specification = read_gateway(gateway["id"])
    backup = args.rollback_directory / (gateway["id"] + ".yaml")
    if not backup.exists():
        backup.parent.mkdir(parents=True, exist_ok=True)
        with backup.open("x", encoding="utf-8") as file:
            file.write(original)
    print(f"Rollback spec: {backup}", flush=True)

    with tempfile.TemporaryDirectory(prefix="esp32-voice-") as directory:
        temporary = Path(directory)
        voice = bundle(HERE.parent / "voice_server",
                       ("index.py", "profiles.py", "profile_admin.py", "preferences_api.py",
                        "toy_settings.py", "voice_output.py"), temporary / "voice.zip")
        facade = bundle(HERE, ("mobile_api.py", "dialogue_memory.py"), temporary / "gateway.zip")
        new_ids = {}
        for name in ("recognize", "admin", "mobile"):
            new_ids[name] = resource(("serverless", "function"), "esp32-voice-v2-" + name, folder)["id"]
            grant(new_ids[name], mobile_account)
        updated_spec = update_routes(specification, new_ids["mobile"], mobile_account,
                                     {old_mobile, new_ids["mobile"]})
        new_version(new_ids["recognize"], recognize_config, recognize_config["service_account_id"],
                    "index.handler", voice, {"TOY_TTS_ENABLED": str(int(args.enable_tts))}, args.log_group_id)
        new_version(new_ids["admin"], admin_config, admin_config["service_account_id"],
                    "preferences_api.handler", voice, {}, args.log_group_id)
        new_version(new_ids["mobile"], mobile_config, mobile_account, "mobile_api.handler", facade, {
            "TOY_ADMIN_ID": new_ids["admin"], "TOY_RECOGNIZE_ID": new_ids["recognize"],
            "TOY_HISTORY_BUCKET": args.history_bucket, "TOY_HISTORY_TTL_SECONDS": str(args.history_ttl),
        }, args.log_group_id)
        spec = temporary / "openapi.json"
        spec.write_text(json.dumps(updated_spec), encoding="utf-8")
        updated = yc("serverless", "api-gateway", "update", "--id", gateway["id"], "--spec", str(spec))
    print(f"Gateway ID: {gateway['id']}")
    print("HTTPS: https://" + updated["domain"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--history-bucket", required=True)
    parser.add_argument("--history-ttl", type=int, default=86400)
    parser.add_argument("--enable-tts", action="store_true")
    parser.add_argument("--log-group-id")
    parser.add_argument("--rollback-directory", type=Path, default=HERE / "rollback")
    args = parser.parse_args()
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", args.history_bucket):
        parser.error("Invalid history bucket")
    if not 60 <= args.history_ttl <= 86400:
        parser.error("--history-ttl must be between 60 and 86400 seconds")
    try:
        install(args)
    except (OSError, RuntimeError, ValueError, KeyError, StopIteration, subprocess.SubprocessError) as error:
        # A subprocess exception may hold command arguments with credentials.
        if isinstance(error, subprocess.SubprocessError):
            print("Voice deployment stopped: yc failed or timed out.", file=sys.stderr)
        else:
            print(f"Voice deployment stopped: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
