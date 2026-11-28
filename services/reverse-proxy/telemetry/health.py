#!/usr/bin/python3
from datetime import datetime, timedelta, timezone
import json
import os
import socket
import subprocess


CERTIFICATE = "/etc/reverse-proxy/tls/current/fullchain.pem"
LOG = "/var/log/reverse-proxy/health.json"
JOURNAL_LIMIT = 128
JOURNAL_LEVELS = {"warning", "error", "fatal", "panic"}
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


def crowdsec_diagnostics(now):
    timestamp_format = "%Y-%m-%d %H:%M:%S.%f UTC"
    since = (now - timedelta(seconds=65)).strftime(timestamp_format)
    until = now.strftime(timestamp_format)
    query = ["/usr/bin/journalctl", "--quiet", "--no-pager", "--boot", "--output=json"]
    try:
        result = subprocess.run(
            [*query, "--reverse",
             '--grep=^\\{.*"level":"(warning|error|fatal|panic)"',
             "--output-fields=MESSAGE", f"--lines={JOURNAL_LIMIT + 1}",
             f"--since={since}", f"--until={until}", "_SYSTEMD_UNIT=crowdsec.service"],
            capture_output=True, text=True, timeout=3,
        )
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return {"crowdsec_journal_status": "unavailable"}
    if result.returncode != 0:
        # Grep returns the same status for no matches and no journal files.
        empty = result.returncode == 1 and not result.stdout and not result.stderr
        if not empty or not run(*query, "--lines=1", "--output-fields=PRIORITY"):
            return {"crowdsec_journal_status": "unavailable"}
    entries = result.stdout.splitlines()
    levels = []
    partial = len(entries) > JOURNAL_LIMIT
    for entry in entries[:JOURNAL_LIMIT]:
        try:
            level = json.loads(json.loads(entry)["MESSAGE"])["level"]
        except (TypeError, ValueError, KeyError, RecursionError):
            partial = True
            continue
        if isinstance(level, str) and level in JOURNAL_LEVELS:
            levels.append(level)
    warnings = levels.count("warning")
    return {
        "crowdsec_journal_status": "partial" if partial else "available",
        "crowdsec_warnings": warnings,
        "crowdsec_errors": len(levels) - warnings,
    }


def main():
    now = datetime.now(timezone.utc)
    certificate, remaining = certificate_status(now)
    record = {
        "observed_at": now.isoformat(timespec="microseconds"),
        "nginx": unit_state("nginx.service", "ActiveState", UNIT_STATES),
        "crowdsec": unit_state("crowdsec.service", "ActiveState", UNIT_STATES),
        "collector": unit_state("reverse-proxy-telemetry.service", "ActiveState", UNIT_STATES),
        "lapi_listener_up": listener_up(8080),
        "appsec_listener_up": listener_up(7422),
        "certificate": certificate,
        "certificate_seconds_remaining": remaining,
        "certbot_result": unit_result("certbot.service"),
        "hub_update_result": unit_result("crowdsec-hub-update.service"),
        **crowdsec_diagnostics(now),
    }
    fd = os.open(LOG, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
    with os.fdopen(fd, "a", encoding="ascii") as output:
        output.write(json.dumps(record, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    main()
