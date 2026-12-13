"""Runs the instrumented app on made-up data, where it can't reach anything real."""
import json
import os
import plistlib
import shutil
import signal
import subprocess
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

ROOT = Path(__file__).resolve().parents[2]
BENCH = ROOT / ".build/bench"
# One without daylight saving, so a day always has 24 hours and results don't depend on the season.
ZONE = "America/Phoenix"

# macOS enforces this on every benchmark and on every app it starts.
GUARD = """(version 1)
(allow default)
(deny network-outbound (remote ip))
(deny network-inbound)
(deny file-read* (subpath "/Users"))
(allow file-read-metadata (subpath "/Users"))
(allow file-read* (subpath "{root}"))
(deny file-write* (subpath "/"))
(allow file-write* (literal "/dev/null") (subpath "{bench}"))
(deny user-preference-write)
(deny process-exec* (subpath "/Users") (subpath "/opt") (subpath "/usr/local"))
(allow process-exec* (subpath "{bench}"))
(deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc"))
"""


class BenchError(Exception):
    pass


def today():
    return datetime.now(ZoneInfo(ZONE)).strftime("%Y-%m-%d")


def wipe(path):
    """Deletes a folder, but only ever inside .build/bench."""
    path = Path(path)
    if BENCH not in path.parents or path.is_symlink():
        raise BenchError(f"won't delete {path}")
    shutil.rmtree(path, ignore_errors=True)


def fixture(scale):
    return BENCH / f"fixtures/{scale}x"


LIVE = BENCH / "sandbox/live"


class Variant:
    """One build, with a home of its own. It's moved to `LIVE` for each run, so both builds run from the same
    path with the same bundle id. With paths of their own, one was always 256 KB heavier at launch."""

    def __init__(self, name, app, binary):
        self.name = name
        self.folder = BENCH / "sandbox" / {"baseline": "base", "candidate": "cand"}[name]
        self.source = Path(app)
        wipe(LIVE)
        wipe(self.folder)
        for part in ("home", "tmp", "db", "digests"):
            (self.folder / part).mkdir(parents=True)
        self._install("app", app)
        self._install("bench", app, binary)

    def _install(self, part, app, binary=None):
        copy = self.folder / part / "Headroom.app"
        shutil.copytree(app, copy, symlinks=True)
        if binary:
            shutil.copy(binary, copy / "Contents/MacOS/Headroom")
        info = copy / "Contents/Info.plist"
        contents = plistlib.loads(info.read_bytes())
        contents["CFBundleIdentifier"] = f"io.github.jaybirdzhang.Headroom.bench.live.{part}"
        # As in a release, so that waiting for the next update check is measured too. There's no network to check with.
        contents.update(SUFeedURL="https://127.0.0.1/appcast.xml", SUPublicEDKey="11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=")
        info.write_bytes(plistlib.dumps(contents))
        subprocess.run(["codesign", "--force", "--sign", "-", copy], check=True, capture_output=True)

    def prepare(self):
        """Today's prices, limits and an imported 1x database."""
        self.run("seed")
        self.prices = self.prices_file.read_bytes()
        (self.folder / "db/ready.sqlite").unlink(missing_ok=True)
        self.run("database")

    @property
    def prices_file(self):
        return self.folder / "home/Library/Application Support/Headroom/prices.json"

    def run(self, command, **options):
        """One process, one sample. Returns its report."""
        self.folder.rename(LIVE)
        try:
            return self._run(command, **options)
        finally:
            LIVE.rename(self.folder)

    def _run(self, command, scale=1, db="ready", timeout=300, extra=(), **options):
        home, out, pid_file = LIVE / "home", LIVE / "report.json", LIVE / "pid"
        for old in (out, pid_file):
            old.unlink(missing_ok=True)
        gemini = home / ".gemini"
        gemini.unlink(missing_ok=True)
        gemini.symlink_to(fixture(scale) / "gemini")
        digests = LIVE / f"digests/{command}-{scale}x"
        digests.mkdir(exist_ok=True)
        # Nothing is inherited: CLAUDE_CONFIG_DIR, for one, would lead to real history.
        env = {
            "HOME": str(home), "CFFIXED_USER_HOME": str(home), "PATH": "/usr/bin:/bin", "TZ": ZONE, "LANG": "en_US.UTF-8",
            "CLAUDE_CONFIG_DIR": str(fixture(scale) / "claude"), "HEADROOM_DB": str(LIVE / f"db/{db}.sqlite"),
            # The same dictionary order every time, so the same work every time.
            "SWIFT_DETERMINISTIC_HASHING": "1",
        }
        options = {"bench": command, "root": BENCH, "out": out, "fixture": fixture(scale), "scale": scale, "digest-dir": digests, "app": LIVE / "app/Headroom.app", "pid-file": pid_file, **options}
        words = [str(LIVE / "bench/Headroom.app/Contents/MacOS/Headroom")]
        for name, value in options.items():
            words += [f"--{name.replace('_', '-')}", str(value)]
        profile = BENCH / "guard.sb"
        profile.write_text(GUARD.format(root=ROOT, bench=BENCH))
        process = subprocess.Popen(["/usr/bin/sandbox-exec", "-f", str(profile), *words, *extra], env=env, cwd=LIVE, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, errors="replace")
        try:
            _, errors = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            raise BenchError(f"{self.name} {command} took over {timeout} s") from None
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            self._stop_leftover(pid_file)
        if process.returncode or not out.exists():
            raise BenchError(f"{self.name} {command} failed ({process.returncode}): {errors.strip()[-600:]}")
        return json.loads(out.read_text())

    def _stop_leftover(self, pid_file):
        """The probe stops the app it starts. If the probe died first, this does, after checking it's ours."""
        try:
            pid = int(pid_file.read_text())
        except (FileNotFoundError, ValueError):
            return
        path = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "comm="], capture_output=True, text=True).stdout.strip()
        if path.startswith(f"{LIVE}/"):
            os.kill(pid, signal.SIGKILL)


def ensure_fixture(scale, variant, log):
    """Makes the history for a scale unless it's there, current, and ends today. Returns whether it did."""
    version = variant.run("check", extra=("-movesPointer", "<false/>"))["info"]["fixture_version"]
    manifest = fixture(scale) / "fixture.json"
    if manifest.exists():
        have = json.loads(manifest.read_text())
        if (have["version"], have["anchor"], have["time_zone"], have["scale"]) == (version, today(), ZONE, scale):
            return False
    needed = scale * 80_000_000
    if shutil.disk_usage(BENCH).free < needed:
        raise BenchError(f"{scale}x needs {needed / 1e9:.0f} GB of free space")
    log(f"making {scale}x history")
    fixture(scale).mkdir(parents=True, exist_ok=True)
    variant.run("fixtures", scale=scale, timeout=600)
    made = json.loads(manifest.read_text())
    if made["scale"] != scale:
        raise BenchError(f"asked for {scale}x history and got {made['scale']}x")
    return True
