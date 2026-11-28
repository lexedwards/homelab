#!/usr/bin/python3
import argparse
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass


BASE = Path("/etc/reverse-proxy")
SITES = BASE / "sites"
CURRENT = SITES / "current"
LOCK = Path("/run/lock/reverse-proxy-config.lock")
MAX_DECLARATION = 16_384
MAX_ROUTES = 32
ID = r"[a-z](?:[a-z0-9-]{0,58}[a-z0-9])?"
LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
FQDN = rf"(?:{LABEL}\.)+{LABEL}"
GENERATION = r"release\.[a-z0-9_]+"
SAFE_PATH = r"/[a-zA-Z0-9/._~-]{0,255}"


class ActivationError(Exception):
    pass


@dataclass(frozen=True)
class Site:
    hostname: str
    backend: str
    probe_path: str
    probe_status: int
    websocket: bool = False


def require(condition, message):
    if not condition:
        raise ActivationError(message)


def matches(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def no_duplicate_keys(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "JSON contains duplicate keys")
        result[key] = value
    return result


def json_object(data, label):
    try:
        value = json.loads(data, object_pairs_hook=no_duplicate_keys)
    except (ValueError, RecursionError):
        raise ActivationError(f"{label} is not valid JSON") from None
    require(isinstance(value, dict), f"{label} must be a JSON object")
    return value


def require_private_file(path):
    info = path.stat(follow_symlinks=False)
    require(
        info.st_uid == 0 and stat.S_ISREG(info.st_mode) and not info.st_mode & 0o077,
        f"{path.name} must be a root-owned private regular file",
    )


def read_limited(path, maximum):
    with path.open("rb") as file:
        data = file.read(maximum + 1)
    require(len(data) <= maximum, f"{path.name} is too large")
    return data


def source_scope():
    path = BASE / "storage.json"
    require_private_file(path)
    value = json_object(read_limited(path, 4096), "storage configuration")
    require(set(value) == {"endpoint", "bucket", "region"}, "invalid storage configuration fields")
    require(matches(r"https://[A-Za-z0-9.-]+(?::[0-9]{1,5})?", value["endpoint"]), "storage needs an HTTPS origin")
    require(matches(r"[a-z][a-z0-9-]{1,61}[a-z0-9]", value["bucket"]), "invalid route bucket name")
    require(matches(r"[a-z0-9-]{1,40}", value["region"]), "invalid storage region")
    return value


def selection(path):
    value = json_object(read_limited(path, 16_384), "release selection")
    require(set(value) == {"objects"} and isinstance(value["objects"], list), "expected a release objects list")
    require(len(value["objects"]) <= MAX_ROUTES, "too many objects in this release")
    keys = set()
    for item in value["objects"]:
        require(isinstance(item, dict) and set(item) == {"object_key", "version_id", "expected_sha256"},
                "each selection needs an object key, version ID and expected SHA-256")
        key = item["object_key"]
        require(matches(rf"routes/{ID}\.json", key) and key not in keys, "invalid or repeated route object key")
        require(matches(r"[A-Za-z0-9_+=/-]{1,256}", item["version_id"]) and item["version_id"] != "null",
                "each route must select an exact object version")
        require(matches(r"[a-f0-9]{64}", item["expected_sha256"]), "invalid expected SHA-256")
        keys.add(key)
    return value["objects"]


def run(command, label, timeout=10, env=None):
    try:
        result = subprocess.run(command, capture_output=True, timeout=timeout, check=False, env=env)
    except (OSError, subprocess.TimeoutExpired):
        raise ActivationError(label) from None
    require(result.returncode == 0, label)
    return result.stdout


def fetch_route(entry, scope, client_config, credentials, destination):
    environ = {
        "PATH": "/usr/sbin:/usr/bin",
        "HOME": "/nonexistent",
        "AWS_SHARED_CREDENTIALS_FILE": str(credentials),
        "AWS_CONFIG_FILE": str(client_config),
        "AWS_EC2_METADATA_DISABLED": "true",
        "AWS_PAGER": "",
    }
    version = entry["version_id"]
    result = run(
        ["/usr/bin/aws", "--endpoint-url", scope["endpoint"], "--region", scope["region"],
         "--cli-connect-timeout", "3", "--cli-read-timeout", "4", "--output", "json", "s3api", "get-object",
         "--bucket", scope["bucket"], "--key", entry["object_key"], f"--version-id={version}",
         "--range", f"bytes=0-{MAX_DECLARATION}", str(destination)],
        "could not retrieve an approved route version from RustFS", timeout=12, env=environ,
    )
    data = read_limited(destination, MAX_DECLARATION)
    require(json_object(result, "S3 response").get("VersionId") == version, "RustFS returned a different version")
    require(hashlib.sha256(data).hexdigest() == entry["expected_sha256"], "route SHA-256 does not match the approval")
    return json_object(data, "route declaration")


def approved_suffix():
    text = read_limited(BASE / "tls/wildcard", 256).decode("ascii").strip()
    require(matches(rf"\*\.{FQDN}", text) and len(text) <= 232, "invalid installed TLS wildcard")
    return text[2:]


def site_from_declaration(value, suffix):
    if value == {"withdrawn": True} and value["withdrawn"] is True:
        return None
    require({"hostname", "backend"} <= value.keys() <= {"hostname", "backend", "probe_path", "probe_status", "websocket"},
            "invalid route declaration fields")
    hostname, backend = value["hostname"], value["backend"]
    require(matches(rf"{LABEL}\.{re.escape(suffix)}", hostname) and not hostname.startswith("reverse-proxy-health."),
            "route hostname is reserved or outside the TLS wildcard")
    match = re.fullmatch(rf"(https?)://({FQDN})(?::([0-9]{{1,5}}))?", backend) if isinstance(backend, str) else None
    require(match and len(match[2]) <= 253 and (match[3] is None or 0 < int(match[3]) <= 65535),
            "backend must be an HTTP(S) origin with a DNS name or IPv4 address and optional valid port")
    try:
        address = ipaddress.ip_address(match[2])
    except ValueError:
        address = None
    require(address is None or match[1] == "http", "HTTPS backends must use a certificate DNS name")
    probe_path = value.get("probe_path", "/")
    require(matches(SAFE_PATH, probe_path) and not {".", ".."}.intersection(probe_path.split("/")),
            "probe path must be a simple absolute path")
    probe_status = value.get("probe_status", 200)
    require(type(probe_status) is int and 200 <= probe_status <= 399, "probe must expect a successful HTTP status")
    websocket = value.get("websocket", False)
    require(type(websocket) is bool, "websocket must be a JSON boolean")
    return Site(hostname, backend, probe_path, probe_status, websocket)


def render(site):
    upgrade = "$reverse_proxy_websocket_upgrade" if site.websocket else '""'
    connection = "$reverse_proxy_websocket_connection" if site.websocket else '""'
    return f"""server {{
    listen 443 ssl;
    http2 on;
    server_name {site.hostname};
    otel_trace on;
    otel_trace_context propagate;
    if ($ssl_server_name != $server_name) {{ return 421; }}
    location / {{
        include /etc/reverse-proxy/security/active/route.conf;
        proxy_http_version 1.1;
        proxy_set_header Host $server_name;
        proxy_set_header X-Forwarded-Host $server_name;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header Forwarded "";
        proxy_set_header Upgrade {upgrade};
        proxy_set_header Connection {connection};
        proxy_ssl_server_name on;
        proxy_ssl_verify on;
        proxy_ssl_verify_depth 3;
        proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
        proxy_pass {site.backend};
    }}
}}
"""


def active_generation():
    if not CURRENT.is_symlink():
        require(not CURRENT.exists(), "the current release path is not a managed link")
        return None
    name = os.readlink(CURRENT)
    path = SITES / name
    require(matches(GENERATION, name) and path.is_dir() and not path.is_symlink(), "invalid current release link")
    return name


def switch(next_name, scratch):
    if next_name is None:
        CURRENT.unlink()
    else:
        link = scratch / "selection"
        link.symlink_to(next_name)
        link.replace(CURRENT)


def validate(candidate):
    config = (BASE / "nginx.conf").read_text()
    prefix = f"include {CURRENT}/"
    require(config.count(prefix) == 2, "installed Nginx config does not have the managed release includes")
    path = candidate / "nginx-check.conf.tmp"
    path.write_text(config.replace(prefix, f"include {candidate}/"))
    run(["/usr/sbin/nginx", "-t", "-q", "-c", str(path)], "candidate failed Nginx configuration validation")
    path.unlink()


def reload():
    run(["/usr/bin/systemctl", "reload", "nginx.service"], "Nginx reload failed")


def marker_is(name):
    for _ in range(8):
        try:
            marker = run(["/usr/bin/curl", "-q", "--silent", "--fail", "--noproxy", "*", "--max-time", "1",
                          "http://127.0.0.1:18743/"], "cannot read the Nginx release marker", timeout=2)
            if marker == f"{name or 'none'}\n".encode():
                return True
        except ActivationError:
            pass
        time.sleep(0.25)
    return False


def probe(site):
    status = run(
        ["/usr/bin/curl", "-q", "--silent", "--noproxy", "*", "--max-time", "5",
         "--resolve", f"{site.hostname}:443:127.0.0.1", "--output", "/dev/null",
         "--write-out", "%{http_code}", f"https://{site.hostname}{site.probe_path}"],
        "HTTPS route probe could not connect", timeout=6,
    )
    require(status == str(site.probe_status).encode(), "HTTPS route probe returned an unexpected status")


def activate(approved):
    require(os.geteuid() == 0, "run this operator command as root")
    entries = selection(approved)
    suffix = approved_suffix()
    scope = source_scope() if entries else None
    SITES.mkdir(mode=0o700, exist_ok=True)
    with LOCK.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        previous = active_generation()
        run(["/usr/bin/systemctl", "is-active", "--quiet", "nginx.service"], "Nginx must be active")
        candidate = Path(tempfile.mkdtemp(prefix="release.", dir=SITES))
        committed = False
        keep_candidate = False
        try:
            with (
                tempfile.TemporaryDirectory(prefix=".stage.", dir=SITES) as directory,
                tempfile.TemporaryDirectory(prefix="reverse-proxy-reader.", dir="/run") as credentials_dir,
            ):
                scratch = Path(directory)
                aws_config = scratch / "aws-config"
                credentials = Path(credentials_dir) / "s3.credentials"
                aws_config.write_text("[default]\nretry_mode = standard\nmax_attempts = 1\ns3 =\n  addressing_style = path\n")
                if entries:
                    run(["/usr/local/sbin/reverse-proxy-reader", "fetch", str(credentials)],
                        "could not obtain the enrolled RustFS reader from OpenBao", timeout=30)
                sites = {}
                for entry in entries:
                    value = fetch_route(entry, scope, aws_config, credentials, scratch / "object")
                    site = site_from_declaration(value, suffix)
                    if site is None:
                        continue
                    require(site.hostname not in sites, "two declarations claim the same hostname")
                    sites[site.hostname] = site
                    (candidate / f"{len(sites)}.conf").write_text(render(site))
                credentials.unlink(missing_ok=True)
                (candidate / "marker.inc").write_text(f"/ {candidate.name};\n")
                validate(candidate)
                require(marker_is(previous), "the running Nginx does not match the previously selected release")
                try:
                    switch(candidate.name, scratch)
                    reload()
                    require(marker_is(candidate.name), "Nginx did not start serving the new release")
                    for site in sites.values():
                        probe(site)
                    committed = True
                finally:
                    if not committed and active_generation() == candidate.name:
                        keep_candidate = True
                        switch(previous, scratch)
                        reload()
                        require(marker_is(previous), "rollback reload was not confirmed; inspect Nginx before retrying")
                        print("The previous Nginx release was restored.", file=sys.stderr)
        finally:
            if not committed and not keep_candidate:
                shutil.rmtree(candidate)
    print("Activated and verified the approved Nginx release.")


def stop(_number, _frame):
    raise ActivationError("activation interrupted")


def main():
    parser = argparse.ArgumentParser(description="Activate an approved set of exact RustFS route versions.")
    parser.add_argument("release", type=Path, help="protected operator-approved JSON selection")
    args = parser.parse_args()
    os.umask(0o077)
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)
    try:
        activate(args.release)
    except ActivationError as error:
        print(f"Reverse proxy: {error}", file=sys.stderr)
        return 1
    except (OSError, UnicodeError, KeyboardInterrupt):
        print("Reverse proxy: activation failed; inspect protected inputs and Nginx state.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
