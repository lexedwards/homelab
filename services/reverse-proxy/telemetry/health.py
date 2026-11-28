#!/usr/bin/python3
from datetime import datetime, timezone
import json
import os
import socket
import subprocess


CERTIFICATE = "/etc/reverse-proxy/tls/current/fullchain.pem"
LOG = "/var/log/reverse-proxy/health.json"
UNIT_STATES = {"active", "inactive", "failed", "activating", "deactivating", "reloading", "maintenance", "refreshing"}
UNIT_RESULTS = {"success", "exit-code", "signal", "core-dump", "timeout", "watchdog", "resources", "start-limit-hit", "oom-kill"}


def run(*args):
    try:
        result = subprocess.run(args, capture_output=True, check=True, text=True, timeout=3)
        return result.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def unit_state(name, property_name, allowed):
    result = run("/usr/bin/systemctl", "show", "--property", property_name, "--value", name)
    return result if result in allowed else "unknown"


def unit_result(name):
    output = run(
        "/usr/bin/systemctl", "show", "--property=LoadState,ActiveState,Result,ExecMainExitTimestampMonotonic", name
    )
    props = dict(line.split("=", 1) for line in output.splitlines() if "=" in line)
    if props.get("LoadState") != "loaded":
        return "unknown"
    if props.get("ActiveState") in {"activating", "deactivating", "reloading", "refreshing"}:
        return "running"
    result = props.get("Result")
    if result not in UNIT_RESULTS:
        return "unknown"
    if result != "success":
        return result
    exited = props.get("ExecMainExitTimestampMonotonic", "")
    if not exited.isdecimal():
        return "unknown"
    return "success" if int(exited) > 0 else "not_run"


def listener_up(port):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1):
            return True
    except OSError:
        return False


def certificate_status(now):
    value = run("/usr/bin/openssl", "x509", "-in", CERTIFICATE, "-noout", "-enddate", "-dateopt", "iso_8601")
    try:
        expiry = datetime.fromisoformat(value.removeprefix("notAfter="))
        remaining = int((expiry - now).total_seconds())
    except (TypeError, ValueError):
        return "unavailable", None
    if remaining <= 0:
        return "expired", remaining
    return ("expiring" if remaining <= 14 * 86400 else "valid"), remaining


def main():
    now = datetime.now(timezone.utc)
    certificate, remaining = certificate_status(now)
    record = {
        "observed_at": now.isoformat(timespec="seconds"),
        "nginx": unit_state("nginx.service", "ActiveState", UNIT_STATES),
        "crowdsec": unit_state("crowdsec.service", "ActiveState", UNIT_STATES),
        "collector": unit_state("reverse-proxy-telemetry.service", "ActiveState", UNIT_STATES),
        "lapi_listener_up": listener_up(8080),
        "appsec_listener_up": listener_up(7422),
        "certificate": certificate,
        "certificate_seconds_remaining": remaining,
        "certbot_result": unit_result("certbot.service"),
        "hub_update_result": unit_result("crowdsec-hub-update.service"),
    }
    fd = os.open(LOG, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
    with os.fdopen(fd, "a", encoding="ascii") as output:
        output.write(json.dumps(record, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    main()
