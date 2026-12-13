#!/usr/bin/env python3
"""Prints what got clearly worse since the last release, and fails if anything did. make-release.sh runs it.

    worse.py bench.json [previous sizes.txt] [new sizes.txt]
"""
import json
import sys
from pathlib import Path

# The numbers someone would notice. `bench` already leaves out what's within the spread of its own runs, and these are
# how much more than that it takes to stop a release.
WATCHED = {
    "launch": ("cpu_ms", "window_visible_ms", "peak_phys_footprint_bytes", "phys_footprint_bytes"),
    "memory": ("shipped_after_phys_footprint_bytes",),
    "idle": ("idle_phys_footprint_bytes", "idle_cpu_user_ms", "idle_interrupt_wakeups_count"),
}
MARGIN = {"size": 0.02, "launch": 0.10, "memory": 0.05, "idle": 0.05}
# Doing nothing is so cheap that a millisecond or two more is noise.
LEAST = {"idle_cpu_user_ms": 2, "idle_interrupt_wakeups_count": 3}

found = []
departments = json.loads(Path(sys.argv[1]).read_text())["departments"]
for department, names in WATCHED.items():
    for name in names:
        metric = departments.get(department, {}).get("metrics", {}).get(name, {})
        if metric.get("verdict") != "worse":
            continue
        before, after = metric["baseline"]["median"], metric["candidate"]["median"]
        if after - before > max(before * MARGIN[department], LEAST.get(name, 0)):
            found.append(f"  {department} {name}: {before:,.4g} to {after:,.4g}")
if len(sys.argv) > 3:
    before, after = (dict(line.split() for line in Path(path).read_text().splitlines()) for path in sys.argv[2:4])
    for name in ("download", "update", "app"):
        if int(after[name]) > int(before[name]) * (1 + MARGIN["size"]):
            found.append(f"  {name}: {int(before[name]) / 1e6:.2f} MB to {int(after[name]) / 1e6:.2f} MB")
print("\n".join(found))
sys.exit(bool(found))
