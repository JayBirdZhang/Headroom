"""Medians, spreads and comparisons."""

UNITS = ("ms", "bytes", "count", "instructions", "mj", "lines", "seconds")

# Not better when lower: how much there was to do, what the hardware allows, and fixed numbers.
# The dashboard's drawing peak isn't judged either: the same build uses 13 MB in most runs and 21 MB in some.
NEUTRAL = ("records_added", "records_count", "files_scanned", "bytes_read", "floor_", "frames_count", "dwell_ms",
           "models_dev_json", "idle_seconds", "code.", "dashboard.line.offscreen_draw_peak_delta", "dashboard.bars.offscreen_draw_peak_delta")

# Two copies of one build still differ by up to about 2% from run to run, and by a few pages of memory.
# A measured change has to be bigger than that to be called better or worse. File sizes and line counts are exact.
SMALLEST_CHANGE = 0.03
SMALLEST_MEMORY = 64 * 1024
EXACT = ("size.", "code.shipped", "db_size_bytes")


def percentile(values, p):
    ordered = sorted(values)
    place = p * (len(ordered) - 1)
    low = int(place)
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (place - low)


def summary(samples):
    return {
        "median": percentile(samples, 0.5), "iqr": percentile(samples, 0.75) - percentile(samples, 0.25),
        "p10": percentile(samples, 0.1), "p90": percentile(samples, 0.9),
        "min": min(samples), "max": max(samples), "samples": samples,
    }


def unit(name):
    last = name.rsplit("_", 1)[-1].rsplit(".", 1)[-1]
    return last if last in UNITS else ""


def compare(department, name, baseline, candidate):
    """Ratio is baseline / candidate, so over 1 means the candidate is quicker, smaller or lighter."""
    b, c = baseline["median"], candidate["median"]
    spread = baseline["iqr"] + candidate["iqr"]
    ratio = b / c if c else (1.0 if b == c else None)
    differs = abs(b - c) > spread
    neutral = any(key in f"{department}.{name}" for key in NEUTRAL)
    smallest = 0 if any(key in f"{department}.{name}" for key in EXACT) else SMALLEST_CHANGE * abs(b)
    if "footprint" in name or "peak_delta" in name:
        smallest = max(smallest, SMALLEST_MEMORY)
    real = differs and abs(b - c) > smallest
    verdict = "neutral" if neutral else "same" if not real else "better" if c < b else "worse"
    return {"baseline": baseline, "candidate": candidate, "ratio": ratio, "combined_iqr": spread,
            "exceeds_spread": differs, "verdict": verdict}


def collect(department, runs):
    """`runs` is {variant: [metrics of each run]}. A metric that only one build has is kept, uncompared."""
    out = {}
    for name in sorted({name for samples in runs.values() for metrics in samples for name in metrics}):
        found = {}
        for variant, samples in runs.items():
            values = [metrics[name] for metrics in samples if name in metrics]
            if values:
                found[variant] = summary(values)
        if len(runs) == 1:
            entry = found["candidate"]
        elif len(found) == 2:
            entry = compare(department, name, found["baseline"], found["candidate"])
        else:
            entry = {**found, "only_in": next(iter(found))}
        out[name] = {"unit": unit(name), **entry}
    return out
