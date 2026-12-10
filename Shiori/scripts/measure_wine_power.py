#!/usr/bin/env python3
"""Read-only power sampler for Shiori / Wine Steam / games.

Samples `top` (energy impact + idle wakeups) and `ps` (cumulative CPU time)
for every process of the current user, classifies them by role and prints a
per-role summary. It never signals, attaches to or modifies any process.

    python3 -I scripts/measure_wine_power.py --seconds 60 --label idle
    python3 -I scripts/measure_wine_power.py --seconds 120 --label in-game \
        --jsonl ~/shiori-power.jsonl

Roles:
  shiori          Shiori.app main process
  wine-steam      Wine steam.exe (the Steam client inside a Wine prefix)
  steamwebhelper  Wine steamwebhelper.exe (CEF UI / overlay renderer)
  steam-service   steamservice.exe, gameoverlayui.exe, steamerrorreporter.exe
  wineserver      wineserver
  wine-runtime    C:\\windows\\system32\\* services (winedevice, explorer ...)
  game            any other Windows process (the game itself)
  native-steam    macOS Steam (steam_osx, Steam Helper, ipcserver)
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from collections import defaultdict
from dataclasses import dataclass, field

ROLES = [
    "shiori", "wine-steam", "steamwebhelper", "steam-service", "wineserver",
    "wine-runtime", "game", "native-steam",
]

STEAM_SERVICE_EXES = {"steamservice.exe", "gameoverlayui.exe", "gameoverlayui64.exe",
                      "steamerrorreporter.exe", "steamerrorreporter64.exe"}


def windows_basename(command: str) -> str:
    return re.split(r"[\\/]", command.rstrip())[-1].lower()


def is_windows_process(command: str) -> bool:
    lower = command.lower()
    return (re.match(r"^[a-z]:\\", lower) is not None
            or "/drive_c/" in lower
            or lower.endswith(".exe"))


def classify(command: str) -> str | None:
    lower = command.lower()
    if lower.endswith("/shiori.app/contents/macos/shiori"):
        return "shiori"
    if lower.endswith("/wineserver"):
        return "wineserver"
    if "steam.appbundle" in lower or lower.endswith("/steam_osx"):
        return "native-steam"
    if not is_windows_process(command):
        return None
    name = windows_basename(command)
    if name == "steam.exe":
        return "wine-steam"
    if name == "steamwebhelper.exe":
        return "steamwebhelper"
    if name in STEAM_SERVICE_EXES:
        return "steam-service"
    if "\\windows\\system32\\" in lower or "\\windows\\syswow64\\" in lower:
        return "wine-runtime"
    return "game"


def parse_cputime(value: str) -> float:
    """ps TIME: [[dd-]hh:]mm:ss.cc -> seconds."""
    days = 0
    if "-" in value:
        d, value = value.split("-", 1)
        days = int(d)
    parts = [float(p) for p in value.split(":")]
    seconds = 0.0
    for p in parts:
        seconds = seconds * 60 + p
    return days * 86400 + seconds


def ps_snapshot() -> dict[int, tuple[str, float]]:
    out = subprocess.run(["ps", "-U", str(os.getuid()), "-o", "pid=,time=,comm="],
                         capture_output=True, text=True, check=True).stdout
    result = {}
    for line in out.splitlines():
        m = re.match(r"\s*(\d+)\s+(\S+)\s+(.*)$", line)
        if m:
            result[int(m.group(1))] = (m.group(3), parse_cputime(m.group(2)))
    return result


def parse_count(value: str) -> int:
    return int(value.rstrip("+"))


def top_samples(seconds: int, interval: int) -> list[dict[int, tuple[float, int]]]:
    samples = max(2, seconds // interval + 1)
    out = subprocess.run(
        ["top", "-l", str(samples), "-s", str(interval), "-U", os.environ.get("USER", ""),
         "-n", "2000", "-stats", "pid,cpu,idlew,power"],
        capture_output=True, text=True, check=True).stdout
    blocks: list[dict[int, tuple[float, int]]] = []
    current: dict[int, tuple[float, int]] | None = None
    for line in out.splitlines():
        if line.startswith("PID"):
            current = {}
            blocks.append(current)
            continue
        if current is None:
            continue
        fields = line.split()
        if len(fields) == 4 and fields[0].isdigit():
            try:
                current[int(fields[0])] = (float(fields[3]), parse_count(fields[2]))
            except ValueError:
                pass
        elif not line.strip():
            current = None
    return blocks


@dataclass
class RoleStats:
    pids: set = field(default_factory=set)
    cpu_seconds: float = 0.0
    power_sum: float = 0.0
    wakeups: int = 0


def measure(seconds: int, interval: int) -> dict:
    before = ps_snapshot()
    started = time.monotonic()
    blocks = top_samples(seconds, interval)
    elapsed = time.monotonic() - started
    after = ps_snapshot()

    stats = {role: RoleStats() for role in ROLES}
    commands = {**{p: c for p, (c, _) in before.items()}, **{p: c for p, (c, _) in after.items()}}
    for pid, command in commands.items():
        role = classify(command)
        if role is None:
            continue
        s = stats[role]
        s.pids.add(pid)
        cpu_before = before.get(pid, (command, 0.0))[1]
        cpu_after = after.get(pid, (command, cpu_before))[1]
        s.cpu_seconds += max(0.0, cpu_after - cpu_before)
        # first top sample is a since-boot snapshot: skip it for averages
        energy = [b[pid][0] for b in blocks[1:] if pid in b]
        s.power_sum += sum(energy) / max(1, len(blocks) - 1)
        seen = [b[pid][1] for b in blocks if pid in b]
        if len(seen) >= 2:
            s.wakeups += max(0, seen[-1] - seen[0])

    top_elapsed = max(1, (len(blocks) - 1) * interval)
    roles = {}
    for role, s in stats.items():
        roles[role] = {
            "processes": len(s.pids),
            "cpu_percent": round(100 * s.cpu_seconds / elapsed, 2),
            "energy_impact": round(s.power_sum, 2),
            "idle_wakeups_per_s": round(s.wakeups / top_elapsed, 1),
        }
    return {"elapsed_s": round(elapsed, 1), "samples": len(blocks), "roles": roles}


def power_source() -> str:
    out = subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True).stdout
    return out.splitlines()[0].split("'")[1] if "'" in out else "unknown"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--seconds", type=int, default=60)
    parser.add_argument("--interval", type=int, default=5)
    parser.add_argument("--label", default="unlabelled")
    parser.add_argument("--jsonl", help="append the result as one JSON line")
    args = parser.parse_args(argv)

    result = measure(args.seconds, args.interval)
    result.update({"label": args.label, "time": time.strftime("%Y-%m-%dT%H:%M:%S"),
                   "power_source": power_source()})

    print(f"{result['label']}  {result['time']}  {result['elapsed_s']} s, "
          f"{result['samples']} top samples, {result['power_source']}")
    print(f"{'role':<15}{'procs':>6}{'CPU %':>9}{'energy':>9}{'wakeups/s':>11}")
    for role in ROLES:
        r = result["roles"][role]
        print(f"{role:<15}{r['processes']:>6}{r['cpu_percent']:>9.2f}"
              f"{r['energy_impact']:>9.2f}{r['idle_wakeups_per_s']:>11.1f}")
    if args.jsonl:
        with open(os.path.expanduser(args.jsonl), "a", encoding="utf-8") as f:
            f.write(json.dumps(result, ensure_ascii=False) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
