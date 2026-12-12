"""What can be measured without running the app: sizes, lines and build times."""
import os
import shutil
import struct
import subprocess
import time
from pathlib import Path


def macho(path):
    """Segment and section sizes of a thin 64-bit Mach-O file."""
    data = Path(path).read_bytes()
    magic, _, _, _, count, _, _, _ = struct.unpack_from("<8I", data)
    if magic != 0xFEEDFACF:
        raise SystemExit(f"bench: {path} isn't a thin 64-bit Mach-O file")
    out, at = {}, 32
    for _ in range(count):
        command, size = struct.unpack_from("<2I", data, at)
        if command == 0x19:  # LC_SEGMENT_64
            name, _, vm, _, file, _, _, sections, _ = struct.unpack_from("<16s4Q2i2I", data, at + 8)
            segment = name.rstrip(b"\0").decode()
            if segment != "__PAGEZERO":
                out[f"segment{segment}_bytes"] = file
                out[f"segment{segment}_vm_bytes"] = vm
            for i in range(sections):
                section, _, _, length = struct.unpack_from("<16s16s2Q", data, at + 72 + 80 * i)
                if section.rstrip(b"\0") == b"__text":
                    out["section__text_bytes"] = length
        elif command == 0x1D:  # LC_CODE_SIGNATURE
            out["signature_bytes"] = struct.unpack_from("<2I", data, at + 8)[1]
        at += size
    return out


def sizes(app, scratch):
    app = Path(app)
    binary = app / "Contents/MacOS/Headroom"
    files = [p for p in app.rglob("*") if p.is_file() and not p.is_symlink()]
    archive = Path(scratch) / "Headroom.zip"
    archive.unlink(missing_ok=True)
    subprocess.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive], check=True)
    out = {
        "binary_bytes": binary.stat().st_size, "icon_bytes": (app / "Contents/Resources/AppIcon.icns").stat().st_size,
        "bundle_bytes": sum(p.stat().st_size for p in files), "bundle_disk_bytes": sum(p.stat().st_blocks * 512 for p in files),
        "zip_bytes": archive.stat().st_size, **macho(binary),
    }
    archive.unlink()
    return out


def lines(root):
    def count(paths):
        return sum(path.read_bytes().count(b"\n") for path in paths)

    root, out = Path(root), {}
    for name, folder in (("UsageCore", "Sources/UsageCore"), ("Headroom", "Sources/Headroom"), ("usage-cli", "Sources/usage-cli"), ("Tests", "Tests")):
        # The driver isn't part of the app.
        files = [p for p in (root / folder).rglob("*.swift") if p.name != "BenchDriver.swift"]
        out[f"{name}_lines"] = count(files)
        out[f"{name}_files_count"] = len(files)
    out["shipped_lines"] = out["UsageCore_lines"] + out["Headroom_lines"]
    out["bench_lines"] = count([root / "Sources/Headroom/BenchDriver.swift", *(root / "Scripts/bench_lib").glob("*.py"), root / "Scripts/bench"])
    return out


def build_times(root, scratch):
    """Builds a copy, so neither your build folder nor your files are touched."""
    root, copy = Path(root), Path(scratch) / "build-check"
    shutil.rmtree(copy, ignore_errors=True)
    copy.mkdir(parents=True)
    shutil.copy(root / "Package.swift", copy)
    for folder in ("Sources", "Tests"):
        shutil.copytree(root / folder, copy / folder)

    def build():
        start = time.monotonic()
        subprocess.run(["swift", "build", "-c", "release", "--product", "Headroom"], cwd=copy, check=True,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return (time.monotonic() - start) * 1000

    out = {"build_clean_ms": build()}
    for name, file in (("app", "Sources/Headroom/UsageModel.swift"), ("core", "Sources/UsageCore/Usage/UsageStore.swift")):
        with open(copy / file, "a") as f:
            f.write(f"\nprivate let benchTouched{os.getpid()} = 1\n")
        out[f"build_incremental_{name}_ms"] = build()
    shutil.rmtree(copy, ignore_errors=True)
    return out
