import sys

import yaml


REPLACED_SECRET = "replaced-by-post-renderer"
VOLUME = "openbao-files"
APP_MOUNT = "/run/n8n/app"
RUNNER_TOKEN = "/run/n8n-runner-token"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def replace_secret_env(container, name, key, file_path=None):
    env = container["env"]
    matches = [entry for entry in env if entry["name"] == name]
    expected = {"name": name, "valueFrom": {"secretKeyRef": {"name": REPLACED_SECRET, "key": key}}}
    require(matches == [expected], f"{container['name']}: unexpected {name} reference")
    env.remove(matches[0])
    if file_path:
        require(
            not any(entry["name"] == f"{name}_FILE" for entry in env),
            f"{container['name']}: duplicate {name}_FILE",
        )
        env.append({"name": f"{name}_FILE", "value": file_path})


def mount(container, path, sub_path=None):
    mounts = container.setdefault("volumeMounts", [])
    require(
        not any(m["name"] == VOLUME or m["mountPath"] == path for m in mounts),
        f"{container['name']}: conflicting CSI mount",
    )
    entry = {"name": VOLUME, "mountPath": path, "readOnly": True}
    if sub_path:
        entry["subPath"] = sub_path
    mounts.append(entry)


def render(documents):
    deployments = [doc for doc in documents if doc["kind"] == "Deployment"]
    require(
        len(deployments) == 1 and deployments[0]["metadata"]["name"] == "n8n-main",
        "expected exactly one n8n-main Deployment",
    )
    require(not any(doc["kind"] == "Secret" for doc in documents), "chart rendered a Secret")
    pod = deployments[0]["spec"]["template"]["spec"]
    containers = {container["name"]: container for container in pod["containers"]}
    require(
        len(pod["containers"]) == 2 and set(containers) == {"n8n-main", "task-runner"}
        and not pod.get("initContainers"),
        "unexpected n8n pod containers",
    )
    require(pod["serviceAccountName"] == "n8n-runtime", "unexpected n8n service account")
    volumes = pod["volumes"]
    require(not any(v["name"] == VOLUME for v in volumes), "conflicting CSI volume")
    volumes.append(
        {
            "name": VOLUME,
            "csi": {
                "driver": "secrets-store.csi.k8s.io",
                "readOnly": True,
                "volumeAttributes": {"secretProviderClass": "n8n-files"},
            },
        }
    )

    main = containers["n8n-main"]
    replace_secret_env(main, "DB_POSTGRESDB_PASSWORD", "password", f"{APP_MOUNT}/database-password")
    replace_secret_env(main, "N8N_RUNNERS_AUTH_TOKEN", "N8N_RUNNERS_AUTH_TOKEN", f"{APP_MOUNT}/runner-token")
    mount(main, APP_MOUNT)

    runner = containers["task-runner"]
    replace_secret_env(runner, "N8N_RUNNERS_AUTH_TOKEN", "N8N_RUNNERS_AUTH_TOKEN")
    require(not runner.get("command") and not runner.get("args"), "unexpected runner entrypoint")
    mount(runner, RUNNER_TOKEN, sub_path="runner-token")
    runner["command"] = ["tini", "--", "/bin/sh", "-ec"]
    runner["args"] = [
        f'N8N_RUNNERS_AUTH_TOKEN="$(cat {RUNNER_TOKEN})"\n'
        'test -n "$N8N_RUNNERS_AUTH_TOKEN"\n'
        "export N8N_RUNNERS_AUTH_TOKEN\n"
        "exec /usr/local/bin/task-runner-launcher javascript python"
    ]
    require(
        not any(
            "secretKeyRef" in entry.get("valueFrom", {})
            for container in containers.values()
            for entry in container["env"]
        ),
        "unexpected Secret reference",
    )
    return documents


if __name__ == "__main__":
    try:
        documents = [doc for doc in yaml.safe_load_all(sys.stdin) if doc is not None]
        sys.stdout.write(yaml.safe_dump_all(render(documents), sort_keys=False))
    except (KeyError, TypeError, ValueError, yaml.YAMLError) as error:
        sys.exit(f"n8n Helm post-render: {error}")
