#!/usr/bin/python3 -I
"""Fail when the local record of a successful PostgreSQL backup is stale."""

import argparse
from pathlib import Path
import stat
import sys
import time


def fail(message):
    print(f"PostgreSQL backup age: {message}", file=sys.stderr)
    sys.exit(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("success_record", type=Path, help="local file updated after a successful backup")
    parser.add_argument("--max-age-hours", type=int, default=36,
                        help="maximum age of the success record (default: 36)")
    args = parser.parse_args()

    if args.max_age_hours < 1:
        parser.error("--max-age-hours must be positive")
    try:
        record = args.success_record.lstat()
    except OSError as error:
        fail(f"cannot read the local backup success record: {error.strerror}")
    if not stat.S_ISREG(record.st_mode):
        fail("backup success record is not a regular file")
    age_hours = (time.time() - record.st_mtime) / 3600
    if age_hours < 0:
        fail("backup success record is dated in the future")
    if age_hours > args.max_age_hours:
        fail(f"last successful backup is {age_hours:.1f} hours old (limit {args.max_age_hours})")
    print(f"Last successful backup is {age_hours:.1f} hours old.")


if __name__ == "__main__":
    main()
