"""Choose an available iPhone simulator compatible with the deployment target."""
import json
import re
import subprocess
import sys


def select(devices):
    candidates = []
    for runtime, phones in devices.items():
        match = re.fullmatch(r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-([0-9-]+)", runtime)
        if not match:
            continue
        version = tuple(map(int, match[1].split("-")))
        if version[0] < 27:
            continue
        for phone in phones:
            if ".iPhone-" in phone.get("deviceTypeIdentifier", ""):
                candidates.append((phone["state"] == "Booted", version, phone["udid"]))
    return max(candidates)[2] if candidates else None


if __name__ == "__main__":
    data = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"])
    udid = select(json.loads(data)["devices"])
    if not udid:
        sys.exit("iOS 27 以上の iPhone Simulator が見つかりません。Xcode で追加してください。")
    print(udid)
