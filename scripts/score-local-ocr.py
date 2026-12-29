#!/usr/bin/env python3
"""Score a single complete local OCR export without recording any source text."""
import argparse
import hashlib
import json
import math
import re
import statistics
from pathlib import Path


NARROW = ("empty", "conflict", "structured", "brand", "risk", "han")
ALL = NARROW + ("column", "region")


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def read(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Missing file or symlink: {path.name}")
    return path.read_bytes()


def check_grid(rows):
    if not (isinstance(rows, list) and rows and all(
        isinstance(row, list) and row and len(row) == len(rows[0])
        and all(isinstance(cell, str) for cell in row) for row in rows
    )):
        raise ValueError("Invalid table grid")
    return rows


def extract(blocks):
    if not isinstance(blocks, list) or not blocks:
        raise ValueError("Missing blocks")
    parts, tables = [], []
    for block in blocks:
        kind = block.get("type") if isinstance(block, dict) else None
        if kind == "text" and isinstance(block.get("text"), str):
            parts.append(block["text"])
        elif kind == "table":
            rows = check_grid(block.get("rows"))
            tables.append(rows)
            parts.extend(cell for row in rows for cell in row)
        else:
            raise ValueError("Malformed OCR block")
    return "\n".join(parts), tables


def aligned_offsets(reference, observed):
    """Map exact tokens along one minimum-edit path. Prefer diagonal ties."""
    tokens = re.compile(r"\w+|[^\w\s]")
    left, right = (list(tokens.finditer(text)) for text in (reference, observed))
    if len(left) * len(right) > 4_000_000:
        raise ValueError("Excessive target alignment size")
    prev = list(range(len(right) + 1))
    steps = []
    for i, a in enumerate(left, 1):
        cur = [i]
        row = bytearray()
        for j, b in enumerate(right, 1):
            costs = (prev[j - 1] + (a[0] != b[0]), prev[j] + 1, cur[-1] + 1)
            best = min(costs)
            row.append(costs.index(best))
            cur.append(best)
        prev = cur
        steps.append(row)
    i, j = len(left), len(right)
    offsets = {}
    while i and j:
        step = steps[i - 1][j - 1]
        if step == 0:
            a, b = left[i - 1], right[j - 1]
            if a[0] == b[0]:
                offsets[a.start()] = b.start()
        i -= step != 2
        j -= step != 1
    return offsets


def targets(sample, observed, tables):
    specs = sample.get("targets", [])
    if not isinstance(specs, list):
        raise ValueError("Invalid target list")
    if not specs:
        return []
    rows = sample.get("rows")
    if rows:
        ref = "\n".join(cell for row in check_grid(rows) for cell in row)
    else:
        paragraphs = sample.get("paragraphs")
        if not isinstance(paragraphs, list) or not paragraphs:
            raise ValueError("Missing target reference")
        ref = "\n".join(paragraphs)
        offsets = aligned_offsets(ref, observed)
    results = []
    seen = set()
    for ordinal, spec in enumerate(specs, 1):
        term, kind = spec["text"], spec["kind"]
        if (not isinstance(term, str) or not term or term.strip() != term or term in seen
                or not isinstance(kind, str) or not kind):
            raise ValueError(f"Invalid or duplicate target {ordinal}")
        seen.add(term)
        # Punctuation can be part of a protected literal, e.g. a path.
        pattern = re.compile((r"(?<!\w)" if re.match(r"\w", term) else "") + re.escape(term)
                             + (r"(?!\w)" if re.search(r"\w$", term) else ""))
        expected = list(pattern.finditer(ref))
        if not expected:
            raise ValueError(f"Target {ordinal} missing from reference")
        hits = list(pattern.finditer(observed))
        matched = len(expected) == len(hits)
        if rows:
            def locations(grid):
                return [(i, j) for i, row in enumerate(grid) for j, cell in enumerate(row)
                        for _ in pattern.finditer(cell)]
            matched = matched and len(tables) == 1 and locations(rows) == locations(tables[0])
        else:
            matched = matched and all(offsets.get(a.start()) == b.start() for a, b in zip(expected, hits))
        results.append(dict(ordinal=ordinal, kind=kind, expected=len(expected), observed=len(hits),
                            matched=matched))
    return results


def measure(sample, path):
    raw = read(path)
    data = json.loads(raw)
    if (not isinstance(data, dict) or type(data.get("index")) is not int
            or any(data.get(k) != sample[k] for k in ("index", "file", "sha256"))
            or data.get("expectedSHA256") != sample["sha256"]
            or data.get("stage") != "complete" or data.get("outcome") != "ready"):
        raise ValueError("Wrong identity or incomplete OCR")
    ms, counts = data.get("analysisMS"), data.get("localOCR")
    if type(ms) not in (float, int) or not math.isfinite(ms) or ms <= 0:
        raise ValueError("Invalid analysisMS")
    if not isinstance(counts, dict) or any(type(v) is not int or v < 0 for v in counts.values()):
        raise ValueError("Invalid localOCR counters")
    observed, tables = extract(data.get("blocks"))
    scores = targets(sample, observed, tables)
    return dict(index=sample["index"], sha256=sample["sha256"], outputSHA256=digest(raw),
                holdout=sample.get("holdout"), analysisMS=ms, counts=counts,
                calls=sum(counts.get(k, 0) for k in ALL),
                narrowCalls=sum(counts.get(k, 0) for k in NARROW),
                targets=scores, missed=[t["ordinal"] for t in scores if not t["matched"]])


def summary(rows):
    n = len(rows)
    times = sorted(r["analysisMS"] for r in rows)
    timing = dict(mean=None, median=None, p95=None)
    if times:
        p = (n - 1) * 0.95
        a, b = times[math.floor(p)], times[math.ceil(p)]
        timing = dict(mean=statistics.mean(times), median=statistics.median(times),
                      p95=a + (b - a) * (p % 1))

    def activity(key, reasons):
        images = sum(r[key] > 0 for r in rows)
        by_reason = {k: sum(r["counts"].get(k, 0) for r in rows) for k in reasons}
        return dict(images=images, rate=images / n if n else None,
                    calls=sum(by_reason.values()), byReason=by_reason)

    def accuracy(items):
        correct = sum(t["matched"] for t in items)
        return dict(total=len(items), correct=correct, accuracy=correct / len(items) if items else None)

    checks = [t for r in rows for t in r["targets"]]
    by_kind = {k: accuracy([t for t in checks if t["kind"] == k])
               for k in sorted({t["kind"] for t in checks})}
    return dict(count=n, analysisMS=timing, localOCR=activity("calls", ALL),
                narrowOCR=activity("narrowCalls", NARROW), targets=dict(accuracy(checks), byKind=by_kind))


def evaluate(manifest, images, ocr):
    if any(not p.is_dir() or p.is_symlink() for p in (ocr, images)):
        raise ValueError("Invalid input directory")
    raw = read(manifest)
    doc = json.loads(raw)
    cases = doc.get("cases") if isinstance(doc, dict) else None
    if not isinstance(cases, list) or not cases or doc.get("inputCount", len(cases)) != len(cases):
        raise ValueError("Missing or incomplete manifest")
    if not all(isinstance(c, dict) for c in cases) or any(
            len({c[k] for c in cases}) != len(cases) for k in ("index", "file", "sha256")):
        raise ValueError("Duplicate or invalid sample identities")
    rows = []
    for sample in cases:
        i, name = sample["index"], sample["file"]
        if (type(i) is not int or i < 1 or not isinstance(name, str) or not name
                or Path(name).name != name or "\\" in name
                or ("holdout" in sample and type(sample["holdout"]) is not bool)
                or digest(read(images / name)) != sample["sha256"]):
            raise ValueError(f"Invalid input or SHA-256 mismatch at index {i}")
        try:
            rows.append(measure(sample, ocr / f"{i:02}.json"))
        except (ValueError, KeyError, TypeError) as exc:
            raise ValueError(f"Sample {i}: {exc}") from exc
    if {p.name for p in ocr.glob("*.json")} != {f"{r['index']:02}.json" for r in rows}:
        raise ValueError("Unexpected OCR exports")
    groups = dict(all=rows, development=[r for r in rows if r["holdout"] is False],
                  holdout=[r for r in rows if r["holdout"] is True])
    return dict(schemaVersion=1, manifestSHA256=digest(raw), scorerSHA256=digest(read(Path(__file__))),
                definitions=dict(
                    localOCR="Images with at least one crop divided by all images. Includes column and region.",
                    narrowOCR="Only empty, conflict, structured, brand, risk and Chinese line checks. Other counters are diagnostic.",
                    analysisMS="P95 interpolated at 0.95 * (n-1).",
                    targets="One-based manifest order. Exact case, token boundaries and occurrence count. "
                            "Table targets must be in the same cell. Prose targets require token alignment."),
                summary={key: summary(items) for key, items in groups.items()}, cases=rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("manifest", "images", "ocr", "output"):
        parser.add_argument("--" + flag, type=Path, required=True)
    args = parser.parse_args()
    try:
        result = evaluate(args.manifest, args.images, args.ocr)
        with args.output.open("x", encoding="utf-8") as out:
            json.dump(result, out, indent=2, allow_nan=False)
            out.write("\n")
    except (OSError, ValueError, TypeError, KeyError) as exc:
        parser.exit(1, f"Scoring failed: {exc}\n")
    print(json.dumps(result["summary"]["all"], allow_nan=False))


if __name__ == "__main__":
    main()
