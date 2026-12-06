#!/usr/bin/env python3
"""Render the reviewed qualification fixture for the exact HTTPS hostname."""

import argparse
from pathlib import Path
import re

import yaml


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("zone", help="Private DNS zone for the gateway-check hostname")
    args = parser.parse_args()
    if len(args.zone) > 239 or not re.fullmatch(r"([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}", args.zone):
        parser.error("expected a lowercase DNS zone without a trailing dot")

    hostname = f"gateway-check.{args.zone}"
    source = Path(__file__).resolve().parents[2] / "examples/gateway-qualification.yaml"
    resources = list(yaml.safe_load_all(source.read_text()))
    for resource in resources:
        if resource["kind"] != "HTTPRoute":
            continue
        resource["spec"]["hostnames"] = [hostname]
        for rule in resource["spec"]["rules"]:
            for item in rule.get("filters", []):
                if item["type"] == "RequestRedirect":
                    item["requestRedirect"]["hostname"] = hostname
    print(yaml.safe_dump_all(resources, sort_keys=False), end="")


if __name__ == "__main__":
    main()
