"""Departments, turn-taking and the report."""
import argparse
import fcntl
import json
import os
import platform
import shutil
import subprocess
import sys
import time
from pathlib import Path

from . import static, stats
from .sandbox import BENCH, ROOT, ZONE, BenchError, Variant, ensure_fixture, fixture, today

DEPARTMENTS = ["size", "launch", "memory", "idle", "glance", "dashboard", "history", "limits", "code"]
# -enable-testing lets the driver reach UsageCore's internals; -Osize matches Scripts/build-app.sh.
BENCH_FLAGS = ["-Xswiftc", "-DHEADROOM_BENCH", "-Xswiftc", "-enable-testing", "-Xswiftc", "-Osize"]
QUIET_POINTER = ("--demo", "-movesPointer", "<false/>")


def log(text):
    print(f"[{time.strftime('%H:%M:%S')}] {text}", file=sys.stderr, flush=True)


def output(*words):
    return subprocess.run(words, cwd=ROOT, capture_output=True, text=True).stdout.strip()


def build():
    """The app as shipped, and the same code with the driver in it. Separate folders, so they never mix."""
    log("building")
    steps = ([str(ROOT / "Scripts/build-app.sh")],
             ["swift", "build", "-c", "release", "--product", "Headroom", "--scratch-path", str(BENCH / "swift-bench"), *BENCH_FLAGS])
    for words in steps:
        done = subprocess.run(words, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if done.returncode:
            raise BenchError(f"the build failed:\n{done.stdout[-3000:]}")
    app, binary = ROOT / "build/Headroom.app", BENCH / "swift-bench/release/Headroom"
    if "BenchDriver" in output("strings", str(app / "Contents/MacOS/Headroom")):
        raise BenchError("the shipped app has the benchmark driver in it")
    return app, binary


def describe_build():
    return {"commit": output("git", "rev-parse", "HEAD"), "dirty": bool(output("git", "status", "--porcelain")),
            "branch": output("git", "rev-parse", "--abbrev-ref", "HEAD"), "bench_flags": BENCH_FLAGS}


def save(folder, app, binary, manifest):
    folder = Path(folder).resolve()
    if folder.exists() and any(folder.iterdir()) and not (folder / "manifest.json").exists():
        raise BenchError(f"{folder} isn't empty and isn't a kept build")
    folder.mkdir(parents=True, exist_ok=True)
    shutil.rmtree(folder / "Headroom.app", ignore_errors=True)
    shutil.copytree(app, folder / "Headroom.app", symlinks=True)
    shutil.copy(binary, folder / "Headroom-bench")
    (folder / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    log(f"kept this build in {folder}")


class Suite:
    def __init__(self, options, variants, manifests):
        self.options, self.variants, self.manifests = options, variants, manifests
        self.quick, self.results = options.quick, {}
        self.scales = [1, 10] if options.quick else [1, 10, 100]
        self.candidate = variants[-1]

    def runs(self, quick, full):
        return self.options.runs or (quick if self.quick else full)

    def prepare(self, scales):
        """Also called between samples: past midnight, yesterday's history would give different answers."""
        made = [scale for scale in scales if ensure_fixture(scale, self.candidate, log)]
        if 1 in made or not hasattr(self, "prepared"):
            for variant in self.variants:
                variant.prepare()
        self.prepared = True

    def sample(self, department, count, command, scale=1, prefix="", warm=0, variants=None, **options):
        """`count` rounds, each with one run of every build in turn."""
        variants = variants or self.variants
        entry = self.results.setdefault(department, {"runs": {}, "digests": {}, "info": {}})
        label = f"{department} {prefix}".strip()
        for variant in variants:
            for _ in range(warm):
                variant.run(command, scale=scale, **options)
        runs = {variant.name: [] for variant in variants}
        for i in range(count):
            log(f"{label.rstrip('.')}: {command} {i + 1} of {count}")
            for variant in variants:
                while True:
                    self.prepare({1, scale})
                    day = today()
                    report = variant.run(command, scale=scale, **options)
                    if day == today():
                        break
                    log("midnight passed, so that run is done again")
                runs[variant.name].append({prefix + name: value for name, value in report["metrics"].items()})
                for name, value in report["digests"].items():
                    entry["digests"].setdefault(prefix + name, {}).setdefault(variant.name, set()).add(value)
                for name, value in report["info"].items():
                    entry["info"].setdefault(prefix + name, {}).setdefault(variant.name, []).append(value)
        for name, samples in runs.items():
            entry["runs"].setdefault(name, []).extend(samples)

    def fixed(self, department, measure):
        entry = self.results.setdefault(department, {"runs": {}, "digests": {}, "info": {}})
        for variant in self.variants:
            entry["runs"].setdefault(variant.name, []).append(measure(variant))

    # One method for each department.

    def size(self):
        self.fixed("size", lambda variant: static.sizes(variant.source, BENCH))

    def launch(self):
        # The first start after signing has macOS check the copy, which happens once per install.
        count = self.runs(7, 11)
        self.sample("launch", count, "probe", warm=1)
        self.sample("launch", count, "launch", warm=1, extra=QUIET_POINTER)

    def memory(self):
        self.sample("memory", self.runs(5, 7), "memory")
        self.sample("memory", self.runs(5, 7), "probe", prefix="shipped_after_", warm=1)

    def idle(self):
        seconds = self.options.idle or (5 if self.quick else 15)
        self.sample("idle", self.runs(5, 7), "probe", warm=1, idle=seconds)
        # What came before the idling belongs to the launch department.
        for samples in self.results["idle"]["runs"].values():
            samples[:] = [{k: v for k, v in metrics.items() if k.startswith("idle_")} for metrics in samples]

    def glance(self):
        for layout in ("meters", "rings"):
            self.sample("glance", self.runs(5, 9), "glance", prefix=layout + ".", layout=layout, iterations=5 if self.quick else 8)

    def dashboard(self):
        for chart in ("line", "bars"):
            self.sample("dashboard", self.runs(5, 7), "dashboard", prefix=chart + ".", chart=chart, toggles=10 if self.quick else 20, opens=3, rounds=2 if self.quick else 3)

    def history(self):
        for scale in self.scales:
            prefix, count = f"{scale}x.", self.runs(5, 9 if scale == 1 else 7 if scale == 10 else 3)
            self.prepare({1, scale})
            # The hardware is the same for both builds, so only one measures it.
            self.sample("history", 3, "floors", scale=scale, prefix=prefix, variants=[self.candidate], repeats=3)
            self.sample("history", count, "history", scale=scale, prefix=prefix, db="work", timeout=1800)
            if scale < 100:
                self.sample("history", count, "import", scale=scale, prefix=prefix + "background_", db="work", timeout=1800)
            for variant in self.variants:
                for file in (variant.folder / "db").glob("work*"):
                    file.unlink()
            self.results["history"].setdefault("fixtures", {})[f"{scale}x"] = json.loads((fixture(scale) / "fixture.json").read_text())

    def limits(self):
        self.sample("limits", self.runs(5, 9), "limits", iterations=100)

    def code(self):
        self.fixed("code", lambda variant: self.manifests[variant.name]["code"])

    def report(self):
        out = {}
        for department, entry in self.results.items():
            found = {"metrics": stats.collect(department, entry["runs"])}
            if entry["digests"]:
                found["digests"] = {name: self._digest(by) for name, by in sorted(entry["digests"].items())}
            info = {}
            for name, by in sorted(entry["info"].items()):
                values = [value for samples in by.values() for value in samples]
                info[name] = values[0] if all(value == values[0] for value in values) else by
            if info:
                found["info"] = info
            visible = [v for name, by in entry["info"].items() if name.endswith("window_visible") for samples in by.values() for v in samples]
            if visible:
                # Without a display there are no animation frames, so the work is less and the times are others.
                found["valid"] = all(visible)
                for name, metric in found["metrics"].items():
                    if not found["valid"] and "verdict" in metric and not name.startswith("shipped_") and "offscreen" not in name:
                        metric["verdict"] = "invalid"
            if "fixtures" in entry:
                found["fixtures"] = entry["fixtures"]
            out[department] = found
        return out

    def _digest(self, by):
        out = {name: sorted(values)[0] if len(values) == 1 else sorted(values) for name, values in by.items()}
        out["repeatable"] = all(len(values) == 1 for values in by.values())
        if len(self.variants) == 2:
            out["identical"] = out["repeatable"] and len(set().union(*by.values())) == 1 and len(by) == 2
        return out


def number(value, unit):
    if value is None:
        return "–"
    if unit == "bytes":
        return f"{value / 1e6:.2f} MB" if abs(value) >= 1e6 else f"{value / 1e3:.1f} KB"
    if unit == "instructions":
        return f"{value / 1e6:.1f} M"
    if unit in ("count", "lines"):
        return f"{value:,.0f}"
    return f"{value:,.3f} {unit}" if abs(value) < 10 else f"{value:,.1f} {unit}"


def summarize(report):
    comparing = "baseline" in report["meta"]["builds"]
    for department, found in report["departments"].items():
        note = "" if found.get("valid", True) else "  NOT VALID: the display was asleep, locked or covered, so nothing animated. Only offscreen and shipped numbers count"
        print(f"\n{department}{note}", file=sys.stderr)
        for name, m in found["metrics"].items():
            if comparing and "ratio" in m:
                ratio = f"{m['ratio']:.3f}x" if m["ratio"] is not None else "–"
                sides = f"{number(m['baseline']['median'], m['unit']):>14} → {number(m['candidate']['median'], m['unit']):>14}"
                print(f"  {name:<58}{sides}  {ratio:>9}  {m['verdict']}", file=sys.stderr)
            elif "median" in m:
                print(f"  {name:<58}{number(m['median'], m['unit']):>14}  ± {number(m['iqr'], m['unit'])}", file=sys.stderr)
        for name, digest in found.get("digests", {}).items():
            if not digest["repeatable"] or digest.get("identical") is False:
                print(f"  {name}: RESULTS DIFFER", file=sys.stderr)


def departments(text):
    if not text:
        return DEPARTMENTS
    chosen = set()
    for word in text.split(","):
        word = word.strip().lower()
        if word.isdigit() and 1 <= int(word) <= len(DEPARTMENTS):
            word = DEPARTMENTS[int(word) - 1]
        if word not in DEPARTMENTS:
            raise BenchError(f"no department called {word!r}. There are: {', '.join(DEPARTMENTS)}")
        chosen.add(word)
    return [name for name in DEPARTMENTS if name in chosen]


def bench(options):
    chosen = departments(options.only)
    app, binary = build()
    manifests = {"candidate": {**describe_build(), "code": static.lines(ROOT)}}
    if options.measure_build:
        log("timing builds")
        manifests["candidate"]["code"].update(static.build_times(ROOT, BENCH))
    if options.save_artifacts:
        save(options.save_artifacts, app, binary, manifests["candidate"])
        if not options.only and not options.out and not options.compare and not options.quick:
            return None

    variants = []
    if options.compare:
        folder = Path(options.compare).resolve()
        if not (folder / "manifest.json").exists():
            raise BenchError(f"{folder} isn't a kept build. Make one with --save-artifacts")
        manifests["baseline"] = json.loads((folder / "manifest.json").read_text())
        variants.append(Variant("baseline", folder / "Headroom.app", folder / "Headroom-bench"))
    variants.append(Variant("candidate", app, binary))

    started, load = time.time(), os.getloadavg()
    suite = Suite(options, variants, manifests)
    if set(chosen) - {"size", "code"}:
        if options.awake:
            # Lasts until this script ends, whatever ends it.
            subprocess.Popen(["/usr/bin/caffeinate", "-d", "-u", "-t", "86400", "-w", str(os.getpid())], stdin=subprocess.DEVNULL)
            time.sleep(3)
        suite.prepare({1})
        check = suite.candidate.run("check", extra=("-movesPointer", "<false/>"))["info"]
        if not check["pointer_setting_works"]:
            raise BenchError("the app would be free to move the pointer, so it wasn't started")
        if abs(check["cpu_ms_for_200ms_spin"] - 200) > 40:
            log(f"CPU times look off: 200 ms of work measured as {check['cpu_ms_for_200ms_spin']:.0f} ms")
        if check["display_asleep"] or check["screen_locked"]:
            log("the display is asleep or locked, so glance, dashboard and memory numbers won't be valid")
    else:
        check = {}
    drivers = {v.name: v.run("check")["driver"] for v in variants} if check else {}
    if len(set(drivers.values())) > 1:
        log(f"the two builds have different drivers {drivers}, so some numbers may not mean the same")
    for name in chosen:
        getattr(suite, name)()
    if hasattr(suite, "prepared") and any(v.prices_file.read_bytes() != v.prices for v in variants):
        raise BenchError("a run rewrote prices.json, so it tried to fetch prices")

    return {
        "meta": {
            "mode": "quick" if options.quick else "full", "started": time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(started)),
            "seconds": round(time.time() - started), "builds": manifests, "time_zone": ZONE, "check": check, "drivers": drivers,
            "machine": {"model": output("sysctl", "-n", "hw.model"), "chip": output("sysctl", "-n", "machdep.cpu.brand_string"),
                        "memory_bytes": int(output("sysctl", "-n", "hw.memsize")), "macos": platform.mac_ver()[0],
                        "power": output("pmset", "-g", "batt").split("\n")[0], "swift": output("swift", "--version").split("\n")[0]},
            "load_average": {"before": load, "after": os.getloadavg()},
        },
        "departments": suite.report(),
    }


def main(usage):
    parser = argparse.ArgumentParser(description=usage, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--quick", action="store_true", help="fewer runs, and no 100x history")
    parser.add_argument("--only", metavar="NAMES", help=", ".join(f"{i + 1} {name}" for i, name in enumerate(DEPARTMENTS)))
    parser.add_argument("--compare", metavar="DIR", help="a build kept with --save-artifacts")
    parser.add_argument("--save-artifacts", metavar="DIR", help="keep this build. Alone, it measures nothing else")
    parser.add_argument("--out", metavar="FILE", help="where the JSON goes, instead of stdout")
    parser.add_argument("--runs", type=int, metavar="N", help="runs of everything, instead of the usual number")
    parser.add_argument("--idle", type=int, metavar="SECONDS", help="how long the app idles (15, or 5 with --quick)")
    parser.add_argument("--awake", action="store_true", help="turn the display on and keep it on until done, for views that need it")
    parser.add_argument("--measure-build", action="store_true", help="also time a clean and an incremental build")
    options = parser.parse_args()
    BENCH.mkdir(parents=True, exist_ok=True)
    with open(BENCH / "lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("bench: another run is using .build/bench", file=sys.stderr)
            return 1
        try:
            report = bench(options)
        except BenchError as error:
            print(f"bench: {error}", file=sys.stderr)
            return 1
        except KeyboardInterrupt:
            print("bench: stopped", file=sys.stderr)
            return 130
    if report is None:
        return 0
    text = json.dumps(report, indent=2) + "\n"
    if options.out:
        Path(options.out).parent.mkdir(parents=True, exist_ok=True)
        Path(options.out).write_text(text)
    else:
        sys.stdout.write(text)
    summarize(report)
    return 0
