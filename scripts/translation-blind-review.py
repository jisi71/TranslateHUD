#!/usr/bin/env python3
"""Offline paired translation review. No model calls or persistent credentials.

prepare consumes a directory of JSON records with sample, arm, round, source,
status and output. Send only the generated review.json to the reviewer. Set
score to 0 (failure), 1 (partial) or 2 (pass), then run summarize locally.
"""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import secrets


def write(path, data):
    with path.open("x", encoding="utf-8") as stream:
        json.dump(data, stream, ensure_ascii=False, indent=2)


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def fingerprint(sample, source, output):
    content = json.dumps([sample, source, output], ensure_ascii=False).encode()
    return hashlib.sha256(content).hexdigest()


def prepare(records, directory):
    sources, candidates, slots = {}, {}, {}
    groups, repeats = set(), set()
    for path in sorted(records.glob("*.json")):
        item = read(path)
        sample, arm, repeat = (item[k] for k in ("sample", "arm", "round"))
        source = item["source"]
        if sources.setdefault(sample, source) != source:
            raise ValueError(f"Inconsistent source for {sample}")
        slot = (sample, arm, repeat)
        if slot in slots:
            raise ValueError(f"Duplicate record {slot}")
        groups.add(arm)
        repeats.add(repeat)
        output = item.get("output") or ""
        if item["status"] not in ("ok", "warning") or not output.strip():
            slots[slot] = None  # Incomplete attempts remain in the denominator.
            continue
        digest = fingerprint(sample, source, output)
        if digest not in candidates:
            candidates[digest] = dict(id=secrets.token_hex(12), sample=sample,
                                      source=source, output=output, score=None)
        slots[slot] = candidates[digest]["id"]
    if not sources or len(groups) < 2 or len(slots) != len(sources)*len(groups)*len(repeats):
        raise ValueError("Expected a complete paired design with at least two groups")
    rows = list(candidates.values())
    secrets.SystemRandom().shuffle(rows)
    rows.sort(key=lambda row: row["sample"])
    directory.mkdir(parents=True, exist_ok=False)
    write(directory / "review.json", rows)
    write(directory / "private.json", {
        "fingerprints": {row["id"]: digest for digest, row in candidates.items()},
        "assignments": [[*slot, uid] for slot, uid in slots.items()]
    })


def summarize(directory):
    key = read(directory / "private.json")
    scores = {None: 0}
    for row in read(directory / "review.json"):
        uid, grade = row["id"], row["score"]
        digest = fingerprint(row["sample"], row["source"], row["output"])
        if uid in scores or key["fingerprints"].get(uid) != digest:
            raise ValueError("Duplicate, missing or edited candidate")
        if type(grade) is not int or grade not in (0, 1, 2):
            raise ValueError(f"Missing or invalid score for {uid}")
        scores[uid] = grade
    grouped = defaultdict(lambda: defaultdict(dict))
    for sample, arm, repeat, uid in key["assignments"]:
        grouped[arm][sample][repeat] = scores[uid]
    result = {}
    for arm, by_sample in grouped.items():
        totals = Counter(s for rounds in by_sample.values() for s in rounds.values())
        result[arm] = dict(attempts=sum(totals.values()), passed=totals[2],
                           partial=totals[1], failed=totals[0], samples=len(by_sample),
                           stable=sum(min(r.values()) == 2 for r in by_sample.values()),
                           scores=by_sample)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("prepare")
    create.add_argument("records", type=Path)
    create.add_argument("directory", type=Path)
    commands.add_parser("summarize").add_argument("directory", type=Path)
    args = parser.parse_args()
    if args.command == "prepare":
        prepare(args.records, args.directory)
    else:
        print(json.dumps(summarize(args.directory), indent=2, ensure_ascii=False))
