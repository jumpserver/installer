"""Choose the Web stop budget for an explicit EE engine change only."""
import json
import subprocess
import sys


def can_shorten(bindings, sockets):
    # Compare container ports, not configurable external port numbers. UDP
    # has no established state. Never infer that an exposed UDP port is idle.
    published = {p for p, addresses in bindings.items() if addresses}
    if not published.intersection({"80/tcp", "443/tcp"}) or any(not p.endswith("/tcp") for p in published):
        return False
    streams = {int(p.split("/")[0]) for p in published} - {80, 443}
    if "local_address" not in sockets:
        return False
    for line in sockets.splitlines():
        fields = line.split()
        if not fields or fields[0] == "sl":
            continue
        if len(fields) < 4:
            return False
        # Ignore LISTEN, TIME_WAIT and closed sockets only. Half-open and
        # half-closed stream sessions still need the normal drain time.
        if fields[3] not in ("0A", "06", "07") and int(fields[1].rsplit(":", 1)[1], 16) in streams:
            return False
    return True


def idle_streams():
    def docker(*args):
        return subprocess.check_output(["docker", *args], text=True, timeout=5, stderr=subprocess.DEVNULL)

    try:
        bindings = json.loads(docker("inspect", "-f", "{{json .NetworkSettings.Ports}}", "jms_web"))
        sockets = docker("exec", "jms_web", "cat", "/proc/net/tcp", "/proc/net/tcp6")
        return isinstance(bindings, dict) and can_shorten(bindings, sockets)
    except (OSError, subprocess.SubprocessError, ValueError, IndexError):
        return False


if __name__ == "__main__":
    sys.exit(0 if idle_streams() else 1)
