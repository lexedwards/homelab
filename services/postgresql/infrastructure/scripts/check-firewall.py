import json
import shlex
import subprocess


def commands(legacy):
    result = subprocess.run(
        ["tofu", "console", f"-var=retain_pre_talos_bootstrap={legacy}"],
        input="jsonencode(local.cloud_config.runcmd)\n",
        text=True, capture_output=True, check=True,
    )
    return json.loads(json.loads(result.stdout))


legacy = commands("true")
current = commands("false")
assert [cmd for cmd in legacy if "nftables.service" in cmd] == [
    ["systemctl", "enable", "--now", "nftables.service"]
]

# Package installation already started nftables with the distribution defaults.
fixture = """
loaded=no
systemctl() {
    case "$*" in
        'reload nftables.service') loaded=yes; return "$reload_status" ;;
        *postgresql-certificate*) echo "certificate timers: $loaded" ;;
    esac
}
"""
script = "\n".join(
    shlex.join(cmd) if isinstance(cmd, list) else cmd
    for cmd in current if "systemctl" in cmd
)
for status in (0, 1):
    run = subprocess.run(
        ["/bin/sh"], input=fixture + script, text=True, capture_output=True,
        env={"PATH": "/nonexistent", "reload_status": str(status)},
    )
    if status == 0:
        assert run.returncode == 0 and run.stdout.strip() == "certificate timers: yes"
    else:
        assert run.returncode != 0 and not run.stdout
