#!/usr/bin/env python3
"""Normalize simctl and CoreDevice device lists, including Xcode 27 fields."""
import argparse
import json
import subprocess
import sys
import time


def command_json(args, timeout=10):
    proc = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    if proc.returncode:
        raise RuntimeError(proc.stderr.strip()[-400:] or "Device discovery failed")
    return json.loads(proc.stdout)


def physical_device(device):
    props = device.get("properties", {})
    hw = {**device.get("hardwareProperties", {}), **props.get("hardware", {})}
    conn = {**device.get("connectionProperties", {}), **props.get("connection", {})}
    state = {**device.get("deviceProperties", {}), **props.get("state", {})}
    transport = conn.get("transportType")
    if hw.get("reality") == "simulated" or transport == "sameMachine" or hw.get("platform") not in (None, "iOS"):
        return None
    udid = hw.get("udid") or device.get("identifier")
    if not udid:
        return None
    devmode = state.get("developerModeStatus")
    return {"udid": udid, "name": state.get("name", "iPhone"), "kind": "physical",
            "model": hw.get("marketingName") or hw.get("productType"),
            "connection": {"wired": "usb", "localNetwork": "wifi"}.get(transport, transport),
            "state": conn.get("state", conn.get("tunnelState")),
            "developer_mode": devmode == "enabled" or isinstance(devmode, dict) and "enabled" in devmode,
            "tunnel_ip": conn.get("tunnelIPAddress")}


def discover():
    result = {"ok": True, "simulators": [], "physical": []}
    errors = []
    try:
        sim = command_json(["xcrun", "simctl", "list", "devices", "booted", "-j"])
        for runtime, devices in sim["devices"].items():
            result["simulators"].extend({"udid": d["udid"], "name": d["name"], "kind": "simulator", "runtime": runtime, "state": d["state"]}
                                        for d in devices if d["state"] == "Booted")
    except (RuntimeError, ValueError, KeyError, OSError, subprocess.TimeoutExpired) as error:
        errors.append({"source": "simctl", "message": str(error)})
    try:
        devices = command_json(["xcrun", "devicectl", "list", "devices", "--quiet", "--json-output", "/dev/stdout"])["result"]["devices"]
        seen = set()
        probe_deadline = time.monotonic() + 5
        for device in devices:
            entry = physical_device(device)
            if not entry or entry["udid"] in seen:
                continue
            seen.add(entry["udid"])
            # A disconnected tunnel can still belong to an attached USB device.
            # Details establishes the tunnel; never list a stale paired phone as ready.
            if entry["state"] != "connected":
                remaining = probe_deadline - time.monotonic()
                if remaining <= 0:
                    continue
                try:
                    detail = command_json(["xcrun", "devicectl", "device", "info", "details", "--device", entry["udid"], "--quiet", "--json-output", "/dev/stdout"], remaining)
                    entry = physical_device(detail["result"])
                except (RuntimeError, ValueError, KeyError, OSError, subprocess.TimeoutExpired):
                    continue
            if entry and entry["state"] == "connected":
                result["physical"].append({k: v for k, v in entry.items() if v is not None})
    except (RuntimeError, ValueError, KeyError, OSError, subprocess.TimeoutExpired) as error:
        errors.append({"source": "devicectl", "message": str(error)})
    if errors:
        result["errors"] = errors
        if not result["simulators"] and not result["physical"]:
            result.update(ok=False, error_code="device_discovery_failed")
    if not result["simulators"] and not result["physical"]:
        result["hint"] = "Boot a simulator or unlock/connect the iPhone. If discovery is blocked by the agent sandbox, grant CoreDevice access and retry."
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--compact", action="store_true")
    parser.add_argument("--wait", type=float, default=0)
    args = parser.parse_args()
    deadline = time.monotonic() + args.wait
    while True:
        result = discover()
        if result["simulators"] or result["physical"] or time.monotonic() >= deadline:
            break
        time.sleep(min(1, max(0, deadline - time.monotonic())))
    print(json.dumps(result, ensure_ascii=False, indent=None if args.compact else 2,
                     separators=(",", ":") if args.compact else None))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
