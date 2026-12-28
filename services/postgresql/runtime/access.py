"""Render a complete PostgreSQL HBA candidate without installing it."""

import argparse
import ipaddress
import re


def network(value):
    try:
        result = ipaddress.IPv4Network(value)
    except ValueError:
        raise argparse.ArgumentTypeError("expected an IPv4 network") from None
    if str(result) != value or result.prefixlen < 8:
        raise argparse.ArgumentTypeError("use canonical IPv4 CIDR, /8 through /32")
    return result


def host(value):
    result = network(value)
    if result.prefixlen != 32:
        raise argparse.ArgumentTypeError("use a single IPv4 host (/32)")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--operator", required=True)
    parser.add_argument("--operator-source", required=True, type=host)
    parser.add_argument("--plugin-source", required=True, type=host)
    parser.add_argument("--network", action="append", type=network, required=True)
    for name in ("n8n", "talos", "observer"):
        parser.add_argument(f"--{name}", action="append", type=host, default=[])
    args = parser.parse_args()
    if not re.fullmatch(r"[a-z][a-z0-9_]{0,62}", args.operator) or args.operator in {
        "postgres", "alloy", "n8n", "talos", "openbao_n8n", "openbao_talos", "talos_observer"
    }:
        parser.error("expected a distinct operator login")
    if args.observer and not args.talos:
        parser.error("observer requires Talos enrollment")
    for source in args.n8n + args.talos + args.observer:
        if not any(source.subnet_of(net) for net in args.network):
            parser.error("source outside approved client networks")

    print("local all postgres peer")
    print("local postgres alloy peer")
    print("local all all reject")
    print("hostnossl all all all reject")
    print(f'hostssl postgres "{args.operator}" {args.operator_source} scram-sha-256')
    for app, sources in (("n8n", args.n8n), ("talos", args.talos)):
        if sources:
            print(f"hostssl postgres openbao_{app} {args.plugin_source} scram-sha-256")
        for source in sorted(set(sources)):
            print(f"hostssl {app} {app} {source} scram-sha-256")
    for source in sorted(set(args.observer)):
        print(f"hostssl talos talos_observer {source} scram-sha-256")
    print("host all all all reject")


if __name__ == "__main__":
    main()
