#!/usr/bin/python3 -I
"""Fail when the pgBackRest stanza is unhealthy or its newest backup is stale."""

import argparse
import json
import subprocess
import sys
import time


def fail(message):
    print(f"PostgreSQL backup age: {message}", file=sys.stderr)
    sys.exit(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stanza", default="main", help="pgBackRest stanza (default: main)")
    parser.add_argument("--max-age-hours", type=int, default=36,
                        help="maximum age of the newest completed backup (default: 36)")
    args = parser.parse_args()

    result = subprocess.run(
        ["pgbackrest", f"--stanza={args.stanza}", "--log-level-file=off", "--output=json", "info"],
        capture_output=True, text=True, check=False,
    )
    if result.returncode != 0:
        sys.stderr.write(result.stderr)
        fail("pgbackrest info failed")
    try:
        stanzas = json.loads(result.stdout)
    except json.JSONDecodeError:
        fail("pgbackrest info returned invalid JSON")
    stanza = next((entry for entry in stanzas if entry.get("name") == args.stanza), None)
    if stanza is None:
        fail(f"stanza {args.stanza} is missing")
    status = stanza.get("status", {})
    if status.get("code") != 0:
        fail(f"stanza {args.stanza} status: {status.get('message', 'unknown')}")

    stops = [backup["timestamp"]["stop"] for backup in stanza.get("backup", []) if not backup.get("error", False)]
    if not stops:
        fail("no completed backup exists")
    age_hours = (time.time() - max(stops)) / 3600
    if age_hours > args.max_age_hours:
        fail(f"newest completed backup is {age_hours:.1f} hours old (limit {args.max_age_hours})")
    print(f"Newest completed backup is {age_hours:.1f} hours old.")


if __name__ == "__main__":
    main()
