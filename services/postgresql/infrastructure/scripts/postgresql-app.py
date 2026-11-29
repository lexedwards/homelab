#!/usr/bin/python3 -I
"""Create or rotate a PostgreSQL application role and its database.

The password is read from standard input. Only a SCRAM-SHA-256 verifier
computed here reaches the server, so the plaintext never enters SQL text,
server logs, arguments, or the environment.
"""

import argparse
import base64
import hashlib
import hmac
import os
import re
import secrets
import subprocess
import sys

NAME = re.compile(r"^[a-z][a-z0-9_]{0,30}$")
RESERVED = {"postgres", "template0", "template1", "public"}
ITERATIONS = 4096
MIN_PASSWORD_LENGTH = 16


def fail(message):
    print(f"postgresql-app: {message}", file=sys.stderr)
    sys.exit(1)


def app_name(value):
    if not NAME.fullmatch(value) or value in RESERVED or value.startswith("pg_"):
        raise argparse.ArgumentTypeError(
            "use 1-31 lowercase letters, digits, or underscores, starting with a letter; "
            "reserved and pg_ names are refused"
        )
    return value


def read_password():
    if sys.stdin.isatty():
        fail("pipe the password on standard input; interactive entry is not supported")
    data = sys.stdin.buffer.read(4097)
    if data.endswith(b"\n"):
        data = data[:-1]
    if not MIN_PASSWORD_LENGTH <= len(data) <= 1024:
        fail(f"the password must be {MIN_PASSWORD_LENGTH}-1024 bytes")
    if any(byte < 0x21 or byte > 0x7E for byte in data):
        fail("the password must be printable ASCII without spaces")
    return data


def scram_verifier(password):
    salt = secrets.token_bytes(16)
    salted = hashlib.pbkdf2_hmac("sha256", password, salt, ITERATIONS)
    client_key = hmac.digest(salted, b"Client Key", "sha256")
    stored_key = hashlib.sha256(client_key).digest()
    server_key = hmac.digest(salted, b"Server Key", "sha256")
    encode = lambda value: base64.b64encode(value).decode("ascii")
    return f"SCRAM-SHA-256${ITERATIONS}:{encode(salt)}${encode(stored_key)}:{encode(server_key)}"


def psql(database, sql, capture=False):
    result = subprocess.run(
        ["runuser", "-u", "postgres", "--", "psql", "-X", "-q", "-A", "-t",
         "-v", "ON_ERROR_STOP=1", f"--dbname={database}"],
        input=sql, text=True, capture_output=capture, check=False,
    )
    if result.returncode != 0:
        if capture:
            sys.stderr.write(result.stderr)
        fail(f"psql failed in database {database}")
    return result.stdout.strip() if capture else None


def exists(app):
    found = psql("postgres", f"""
SELECT (SELECT count(*) FROM pg_roles WHERE rolname = '{app}')
    || ':' || (SELECT count(*) FROM pg_database WHERE datname = '{app}');
""", capture=True)
    role, database = found.split(":")
    return role == "1", database == "1"


def create(app, verifier, connection_limit):
    role, database = exists(app)
    if role or database:
        fail(f"role or database {app} already exists; use rotate for an existing application")
    psql("postgres", f"""
REVOKE ALL ON DATABASE postgres FROM PUBLIC;
REVOKE ALL ON DATABASE template1 FROM PUBLIC;
CREATE ROLE {app} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    CONNECTION LIMIT {connection_limit} PASSWORD '{verifier}';
CREATE DATABASE {app} OWNER {app};
REVOKE ALL ON DATABASE {app} FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE {app} TO {app};
""")
    psql(app, f"""
REVOKE ALL ON SCHEMA public FROM PUBLIC;
ALTER SCHEMA public OWNER TO {app};
""")
    print(f"Created role and database {app}.")


def rotate(app, verifier):
    role, database = exists(app)
    if not (role and database):
        fail(f"application {app} does not exist; use create first")
    privileged = psql("postgres", f"""
SELECT rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls
FROM pg_roles WHERE rolname = '{app}';
""", capture=True)
    if privileged != "f":
        fail(f"role {app} is privileged; refusing to treat it as an application role")
    psql("postgres", f"ALTER ROLE {app} PASSWORD '{verifier}';\n")
    print(f"Rotated the password for {app}. Existing sessions stay connected until they reconnect.")


def main():
    parser = argparse.ArgumentParser(
        description="Create or rotate an application's PostgreSQL role and database. "
        "Run as root; the password is read from standard input.",
    )
    commands = parser.add_subparsers(dest="command", required=True)
    create_parser = commands.add_parser("create", help="create a login role and its own database")
    create_parser.add_argument("app", type=app_name, help="application role and database name")
    create_parser.add_argument("--connection-limit", type=int, default=20, choices=range(1, 501),
                               metavar="N", help="maximum concurrent connections (1-500, default 20)")
    rotate_parser = commands.add_parser("rotate", help="replace an existing application's password")
    rotate_parser.add_argument("app", type=app_name, help="application role and database name")
    args = parser.parse_args()

    if os.geteuid() != 0:
        fail("run as root")
    verifier = scram_verifier(read_password())
    if args.command == "create":
        create(args.app, verifier, args.connection_limit)
    else:
        rotate(args.app, verifier)


if __name__ == "__main__":
    main()
