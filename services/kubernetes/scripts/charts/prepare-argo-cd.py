#!/usr/bin/env python3
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import yaml


def prepare(query):
    limit = 1024 * 1024
    with Path(query["archive"]).open("rb") as archive:
        content = archive.read(limit + 1)
    if len(content) > limit or hashlib.sha256(content).hexdigest() != query["sha256"]:
        raise ValueError("Argo CD archive differs from the reviewed chart checksum.")

    resources = ["application", "applicationset", "appproject"]
    with tempfile.TemporaryDirectory(prefix="argo-cd-chart-") as directory:
        chart = Path(directory) / "argo-cd.tgz"
        chart.write_bytes(content)
        command = ["helm", "template", "argocd", str(chart), "--namespace", "argocd"]
        for resource in resources:
            command.extend(["--show-only", f"templates/crds/crd-{resource}.yaml"])
        rendered = subprocess.run(command, capture_output=True, check=True, timeout=60)

    definitions = {}
    for manifest in yaml.safe_load_all(rendered.stdout):
        if manifest["kind"] != "CustomResourceDefinition":
            raise ValueError("Argo CD CRD rendering returned an unexpected resource.")
        metadata = manifest["metadata"]
        metadata.pop("annotations", None)
        metadata.pop("labels", None)
        definitions[metadata["name"]] = manifest

    expected = {f"{resource}s.argoproj.io" for resource in resources}
    if definitions.keys() != expected:
        raise ValueError("Argo CD CRD rendering differs from the reviewed inventory.")
    return {
        "content": base64.b64encode(content).decode("ascii"),
        "definitions": json.dumps(definitions, separators=(",", ":")),
    }


if __name__ == "__main__":
    try:
        json.dump(prepare(json.load(sys.stdin)), sys.stdout)
    except ValueError as error:
        sys.exit(str(error))
    except (KeyError, OSError, TypeError, subprocess.SubprocessError, yaml.YAMLError):
        sys.exit("Could not prepare the Argo CD chart and CRDs. Check the archive, Helm, and PyYAML.")
