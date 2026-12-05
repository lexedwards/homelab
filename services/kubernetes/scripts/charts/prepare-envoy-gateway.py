#!/usr/bin/env python3
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import yaml


PLATFORM = Path(__file__).resolve().parents[2] / "platform" / "envoy-gateway"
LIMIT = 8 * 1024 * 1024
NAMESPACE = "envoy-gateway-system"


def checked_archive(source, digest, component):
    path = Path(source)
    if not path.is_absolute() or not path.is_file():
        raise ValueError(f"Supply an absolute path to the verified Envoy {component} archive.")
    with path.open("rb") as file:
        content = file.read(LIMIT + 1)
    if len(content) > LIMIT or hashlib.sha256(content).hexdigest() != digest:
        raise ValueError(f"Envoy {component} archive differs from the reviewed checksum.")
    return content


def render(chart, kube_version, *options):
    process = subprocess.run(
        ["helm", "template", "envoy-gateway", str(chart), "--namespace", NAMESPACE,
         "--kube-version", kube_version, *options],
        capture_output=True,
        check=False,
        timeout=60,
    )
    if process.returncode:
        raise ValueError("Helm could not render the pinned Envoy chart.")
    return [obj for obj in yaml.safe_load_all(process.stdout) if obj is not None]


def definitions(objects, names):
    result = {}
    for obj in objects:
        if obj.get("apiVersion") != "apiextensions.k8s.io/v1" or obj.get("kind") != "CustomResourceDefinition":
            raise ValueError("Envoy CRD chart emitted an unexpected resource.")
        name = obj["metadata"]["name"]
        if obj["spec"]["group"] != "gateway.envoyproxy.io" or name not in names or name in result:
            raise ValueError("Envoy CRD chart did not preserve the approved CRD inventory.")
        result[name] = obj
    if set(result) != names:
        raise ValueError("Envoy CRD chart did not render all pinned Envoy definitions.")
    return result


def check_controller(objects):
    if any(
        obj["apiVersion"].startswith("gateway.networking.k8s.io/")
        or obj["kind"] in {
            "CustomResourceDefinition", "ValidatingAdmissionPolicy", "ValidatingAdmissionPolicyBinding", "Ingress",
        }
        or (obj["kind"] == "Service" and
            (obj["spec"].get("type", "ClusterIP") != "ClusterIP" or obj["spec"].get("externalIPs")))
        for obj in objects
    ):
        raise ValueError("The controller chart would change shared Gateway API ownership or expose an endpoint.")
    deployments = [obj["metadata"]["name"] for obj in objects if obj["kind"] == "Deployment"]
    if deployments != ["envoy-gateway"]:
        raise ValueError("Expected exactly the pinned Envoy Gateway controller deployment.")


def prepare(query):
    pins = json.loads((PLATFORM / "artifacts.json").read_text())
    controller = checked_archive(query["controller_archive"], pins["controller_sha256"], "controller")
    crds = checked_archive(query["crds_archive"], pins["crds_sha256"], "CRD")
    with tempfile.TemporaryDirectory(prefix="envoy-gateway-") as directory:
        controller_path = Path(directory) / "controller.tgz"
        crds_path = Path(directory) / "crds.tgz"
        controller_path.write_bytes(controller)
        crds_path.write_bytes(crds)
        check_controller(render(
            controller_path, pins["kubernetes_version"], "--include-crds",
            "--values", str(PLATFORM / "values.yaml"),
        ))
        manifests = definitions(
            render(crds_path, pins["kubernetes_version"],
                   "--set", "crds.gatewayAPI.enabled=false", "--set", "crds.envoyGateway.enabled=true"),
            set(pins["envoy_crds"]),
        )
    return {
        "controller_chart": base64.b64encode(controller).decode("ascii"),
        "definitions": json.dumps(manifests, separators=(",", ":")),
    }


if __name__ == "__main__":
    try:
        json.dump(prepare(json.load(sys.stdin)), sys.stdout)
    except ValueError as error:
        sys.exit(f"Envoy Gateway: {error}")
    except (AttributeError, KeyError, OSError, TypeError, yaml.YAMLError, subprocess.TimeoutExpired):
        sys.exit("Envoy Gateway preparation failed. Check the pinned archives, Helm, and PyYAML.")
