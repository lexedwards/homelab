#!/usr/bin/python3
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import ssl
import stat
import sys
import tempfile
from urllib.error import HTTPError
from urllib.request import HTTPSHandler, HTTPRedirectHandler, ProxyHandler, Request, build_opener


CONFIG = Path("/etc/reverse-proxy/openbao.json")
IDENTITY = Path("/etc/reverse-proxy/reader-identity.json")
TOKEN = r"[A-Za-z0-9._-]{16,2048}"
UUID = r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}"
READER_FIELDS = {"address", "auth_mount", "role_name", "role_id", "reader_policy", "secret_path"}


class ReaderError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise ReaderError(message)


def matches(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def private_json(path):
    info = path.stat(follow_symlinks=False)
    require(info.st_uid == 0 and stat.S_ISREG(info.st_mode) and not info.st_mode & 0o077,
            f"{path.name} must be a root-owned private regular file")
    with path.open("rb") as file:
        data = file.read(8193)
    require(len(data) <= 8192, f"{path.name} is too large")
    return json_object(data, path.name)


def json_object(data, label):
    value = json.loads(data)
    require(isinstance(value, dict), f"{label} must contain a JSON object")
    return value


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *_args, **_kwargs):
        return None


class Reader:
    def __init__(self, config):
        require(set(config) == READER_FIELDS and matches(r"https://[A-Za-z0-9.-]+(?::[0-9]{1,5})?", config["address"]),
                "invalid OpenBao reader configuration")
        mount, path = config["auth_mount"], config["secret_path"]
        require(matches(r"[a-z][a-z0-9-]*", mount) and matches(r"[a-z][a-z0-9-]*/data/[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*", path)
                and path.split("/", 1)[0] not in {"sys", "auth", "identity", "cubbyhole"},
                "invalid AppRole mount or KV-v2 data path")
        require(config["role_name"] == "reverse-proxy-routes" and config["reader_policy"] == "reverse-proxy-routes-read"
                and matches(UUID, config["role_id"]), "invalid reverse proxy AppRole identity")
        self.config = config
        self.binding = hashlib.sha256(json.dumps(config, sort_keys=True).encode()).hexdigest()
        self.issuer = f"auth/{mount}/role/{config['role_name']}/secret-id"
        self.login = f"auth/{mount}/login"
        context = ssl.create_default_context(cafile="/etc/ssl/certs/ca-certificates.crt")
        self.client = build_opener(ProxyHandler({}), NoRedirect(), HTTPSHandler(context=context))

    def call(self, path, *, token=None, body=None):
        headers = {"Content-Type": "application/json"}
        if token is not None:
            require(matches(TOKEN, token), "invalid OpenBao token format")
            headers["X-Vault-Token"] = token
        data = None if body is None else json.dumps(body).encode()
        request = Request(f"{self.config['address']}/v1/{path}", data=data, headers=headers)
        try:
            with self.client.open(request, timeout=6) as response:
                raw = response.read(65537)
            require(len(raw) <= 65536, "OpenBao response too large")
            return json.loads(raw) if raw else {}
        except HTTPError as error:
            step = {
                "sys/wrapping/lookup": "wrapper lookup",
                "sys/wrapping/unwrap": "wrapper unwrap",
                "auth/token/revoke-self": "token revocation",
                self.login: "AppRole login",
            }.get(path, "reader value retrieval")
            raise ReaderError(f"OpenBao {step} returned HTTP {error.code}") from None
        except (OSError, ValueError, RecursionError):
            raise ReaderError("OpenBao request failed; check private connectivity and authorization") from None

    def unwrapped_identity(self, wrapped_token):
        lookup = self.call("sys/wrapping/lookup", token=wrapped_token, body={})["data"]
        require(lookup["creation_path"] == self.issuer and type(lookup["creation_ttl"]) is int
                and 60 <= lookup["creation_ttl"] <= 300, "wrapped token was not issued for this reader role")
        data = self.call("sys/wrapping/unwrap", token=wrapped_token, body={})["data"]
        require(data["secret_id_num_uses"] == 0 and data["secret_id_ttl"] == 0 and matches(UUID, data["secret_id"])
                and matches(UUID, data["secret_id_accessor"]), "unexpected SecretID scope or lifetime")
        return {"secret_id": data["secret_id"], "secret_id_accessor": data["secret_id_accessor"], "binding": self.binding}

    def check_identity(self, identity):
        require(set(identity) == {"binding", "secret_id", "secret_id_accessor"} and
                identity["binding"] == self.binding and matches(UUID, identity["secret_id"]) and
                matches(UUID, identity["secret_id_accessor"]),
                "the installed identity does not match this AppRole configuration")

    def credentials(self, identity):
        self.check_identity(identity)
        auth = self.call(self.login, body={"role_id": self.config["role_id"], "secret_id": identity["secret_id"]})["auth"]
        token = auth.get("client_token")
        require(matches(TOKEN, token), "invalid reader token response")
        try:
            require(auth["policies"] == [self.config["reader_policy"]] and type(auth["lease_duration"]) is int
                    and 0 < auth["lease_duration"] <= 900, "unexpected OpenBao token policy or lifetime")
            value = self.call(self.config["secret_path"], token=token)["data"]["data"]
            key, secret = value["AWS_ACCESS_KEY_ID"], value["AWS_SECRET_ACCESS_KEY"]
            require(matches(r"[A-Za-z0-9_-]{3,128}", key) and matches(r"[A-Za-z0-9+_.=/~-]{8,256}", secret),
                    "invalid RustFS reader credential fields")
            return f"[default]\naws_access_key_id = {key}\naws_secret_access_key = {secret}\n"
        finally:
            try:
                self.call("auth/token/revoke-self", token=token, body={})
            except ReaderError:
                print("Reverse proxy reader: could not revoke the short-lived OpenBao token.", file=sys.stderr)


def create_private_json(path, value):
    with tempfile.TemporaryDirectory(prefix=f".{path.stem}.", dir=path.parent) as directory:
        candidate = Path(directory) / "value.json"
        candidate.write_text(json.dumps(value) + "\n")
        os.link(candidate, path)


def configure():
    data = sys.stdin.buffer.read(8193)
    require(len(data) <= 8192, "reader configuration is too large")
    config = json_object(data, "reader configuration")
    Reader(config)
    try:
        create_private_json(CONFIG, config)
    except FileExistsError:
        require(private_json(CONFIG) == config, "the existing reader configuration is different")


def enroll(reader):
    require(not IDENTITY.exists() and not IDENTITY.is_symlink(), "a reader identity is already installed")
    token = sys.stdin.read(2049).strip()
    require(matches(TOKEN, token), "expected a wrapped token on standard input")
    identity = reader.unwrapped_identity(token)
    reader.credentials(identity)
    create_private_json(IDENTITY, identity)


def main():
    parser = argparse.ArgumentParser(description="Enroll and use the proxy's OpenBao RustFS reader.")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("configure", help="install reader metadata from standard input without replacing it")
    commands.add_parser("check", help="check the local identity without contacting OpenBao; exits 10 if absent")
    commands.add_parser("enroll", help="unwrap a new SecretID from standard input; never overwrite an identity")
    fetch = commands.add_parser("fetch", help="write AWS credentials to a new protected file")
    fetch.add_argument("destination", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        require(os.geteuid() == 0, "run as root")
        if args.command == "configure":
            configure()
            return 0
        reader = Reader(private_json(CONFIG))
        if args.command == "check":
            try:
                identity = private_json(IDENTITY)
            except FileNotFoundError:
                return 10
            reader.check_identity(identity)
        elif args.command == "enroll":
            enroll(reader)
        else:
            value = reader.credentials(private_json(IDENTITY))
            with args.destination.open("x") as file:
                file.write(value)
    except ReaderError as error:
        print(f"Reverse proxy reader: {error}", file=sys.stderr)
        return 1
    except (OSError, ValueError, TypeError, KeyError, AttributeError, RecursionError):
        print("Reverse proxy reader: enrollment or credential retrieval failed.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
