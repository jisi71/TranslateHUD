#!/usr/bin/env python3
"""Score local screenshot fixtures with pre-existing paragraph or table truth.

Reads the testExportLocalAnalysisPrefix export. Does not call OCR or a model.
Rates are fractions, with null for an empty denominator. No OCR text is copied.
"""

import argparse
import hashlib
import json
import math
import re
import unicodedata
from collections import Counter
from pathlib import Path


PUNCTUATION = str.maketrans({"。": ".", "‘": "'", "’": "'", "“": '"', "”": '"',
                             "‐": "-", "‑": "-", "–": "-", "—": "-"})


def normalized(s):
    return "".join(unicodedata.normalize("NFKC", s).translate(PUNCTUATION).split())


def ratio(num, den):
    return num / den if den else None


def boundaries(parts):
    # The end of the last block is not a paragraph boundary.
    offsets, total = set(), 0
    for text in parts:
        total += len(text)
        if text:
            offsets.add(total)
    offsets.discard(total)
    return offsets


def align(ref, got, ref_edges, got_edges):
    """Unit-cost Levenshtein, ties prefer a diagonal, then deletion.

    A paragraph edge is a position *between* characters. Each side may be
    credited once on the chosen edit path, including adjacent gaps.
    """
    if ref == got:
        return 0, 0, 0, len(ref_edges & got_edges)
    n, m = len(ref), len(got)
    prev = list(range(m + 1))
    path = [bytearray([2]) * (m + 1)]
    for i, a in enumerate(ref, 1):
        cur = [i] + [0] * m
        step = bytearray(m + 1)
        step[0] = 1
        for j, b in enumerate(got, 1):
            cost = prev[j - 1] + (a != b)
            if prev[j] + 1 < cost:
                cost = prev[j] + 1
                step[j] = 1
            if cur[j - 1] + 1 < cost:
                cost = cur[j - 1] + 1
                step[j] = 2
            cur[j] = cost
        path.append(step)
        prev = cur
    i, j = n, m
    matched = deleted = inserted = replaced = 0
    last_i, last_j = n, m
    while i or j:
        if i < last_i and j < last_j and i in ref_edges and j in got_edges:
            matched += 1
            last_i, last_j = i, j
        if path[i][j] == 1:
            deleted += 1
            i -= 1
        elif path[i][j] == 2:
            inserted += 1
            j -= 1
        else:
            replaced += ref[i - 1] != got[j - 1]
            i -= 1
            j -= 1
    return deleted, inserted, replaced, matched


def column_order(sample, parts, got):
    """Use reference-unique alphanumeric anchors, never a sample-specific token.

    Require evidence from each paragraph. A lost or ambiguous paragraph is
    unverified, included in the denominator of the conservative success rate.
    """
    def alnum(s):
        return "".join(c for c in s if c.isalnum())

    truth = alnum("".join(parts))
    output = alnum(got)
    first = int(sample.get("spanTitle", False))
    split = sample["columnBreak"]
    if not first < split < len(parts):
        raise ValueError("Invalid column boundary")
    positions = [[], []]
    covered = 0
    for index in range(first, len(parts)):
        text = alnum(parts[index])
        size = min(len(text), 8)
        if size < 2:
            continue
        found = set()
        for offset in range(len(text) - size + 1):
            anchor = text[offset:offset + size]
            if truth.find(anchor) != truth.rfind(anchor):
                continue
            pos = output.find(anchor)
            if pos >= 0 and pos == output.rfind(anchor):
                found.add(pos)
        if found:
            covered += 1
            positions[int(index >= split)].extend(found)
    total = len(parts) - first
    verdict = None
    if positions[0] and positions[1] and max(positions[0]) > min(positions[1]):
        verdict = False
    elif covered == total:
        verdict = True
    return dict(orderOK=verdict, anchoredParagraphs=covered, columnParagraphs=total,
                leftAnchors=len(positions[0]), rightAnchors=len(positions[1]))


def text_metrics(sample, got, blocks):
    parts = [normalized(s) for s in sample["paragraphs"]]
    if not parts or not all(parts):
        raise ValueError("Text truth requires non-empty paragraphs")
    expected = boundaries(parts)
    # Tables contribute to character distance but their cells are not text paragraphs.
    offset, observed = 0, set()
    last_text = False
    for b in blocks:
        if b["type"] == "text":
            piece = normalized(b["text"])
            if not piece:
                continue
            if last_text:
                observed.add(offset)
            last_text = True
        else:
            piece = "".join(normalized(c) for row in b["rows"] for c in row)
            last_text = False
        offset += len(piece)
    lines = sample.get("visibleLines") or [[s] for s in parts]
    ref = "".join(parts)
    visible = "".join(normalized(s) for group in lines for s in group)
    # Count exact surplus occurrences of complete rendered lines. Use the
    # larger source count when rejoining discretionary hyphens changes a line.
    keys = {normalized(s) for group in lines for s in group if len(normalized(s)) >= 8}
    repeats = sum(max(0, got.count(k) - max(visible.count(k), ref.count(k))) for k in keys)
    result = dict(paragraphs=len(parts), textBlocks=sum(b["type"] == "text" for b in blocks),
                  expectedBoundaries=len(expected), observedBoundaries=len(observed),
                  extraLineMatches=repeats)
    if sample["columns"] == 2:
        result.update(column_order(sample, parts, got))
    return ref, result, expected, observed


def table_metrics(sample, tables):
    rows = sample["rows"]
    if not rows or not rows[0] or any(len(row) != len(rows[0]) for row in rows):
        raise ValueError("Table truth requires a rectangular cell grid")
    first = tables[0] if len(tables) == 1 else {}
    actual = first.get("rows", [])
    shape_ok = [len(r) for r in actual] == [len(r) for r in rows]
    spans_ok = sorted(first.get("spans", []), key=str) == sorted(sample.get("spans", []), key=str)
    cells = sum(len(row) for row in rows)
    exact = sum(i < len(actual) and j < len(actual[i]) and normalized(t) == normalized(actual[i][j])
                for i, row in enumerate(rows) for j, t in enumerate(row))
    return dict(gridOK=shape_ok and spans_ok, expectedCells=cells, correctCells=exact,
                cellAccuracy=ratio(exact, cells), exactTable=shape_ok and spans_ok and exact == cells)


def score(sample, payload):
    row = {k: sample[k] for k in ("index", "group", "tier", "columns", "holdout")}
    outcome = payload["outcome"]
    if payload["stage"] != "complete" or outcome not in ("ready", "empty", "unrenderable"):
        raise ValueError(f"Incomplete OCR execution for image {row['index']}")
    blocks = payload["blocks"] if outcome == "ready" else []
    if any(b["type"] not in ("text", "table") for b in blocks):
        raise ValueError("Unknown block type")
    tables = [b for b in blocks if b["type"] == "table"]
    got = "".join(normalized(b["text"]) if b["type"] == "text"
                  else "".join(normalized(c) for r in b["rows"] for c in r) for b in blocks)
    table = sample["group"] == "table"
    ready = outcome == "ready" and bool(got)
    row.update(outcome=outcome, ready=ready, tableCount=len(tables),
               classified=ready and bool(tables) == table)
    if table:
        ref = "".join(normalized(c) for r in sample["rows"] for c in r)
        row.update(table_metrics(sample, tables))
        expected, observed = set(), set()
    else:
        ref, metrics, expected, observed = text_metrics(sample, got, blocks)
        row.update(metrics)
    if not ref:
        raise ValueError("Empty reference")
    deleted, inserted, replaced, hits = align(ref, got, expected, observed)
    if not table:
        row.update(boundaryMatches=hits, boundaryF1=ratio(2 * hits, len(expected) + len(observed)))
    edits = deleted + inserted + replaced
    missing = sum((Counter(ref) - Counter(got)).values())
    extra = sum((Counter(got) - Counter(ref)).values())
    row.update(chars=len(ref), outputChars=len(got), edits=edits, cer=ratio(edits, len(ref)),
               deletions=deleted, insertions=inserted, substitutions=replaced,
               missingChars=missing, extraChars=extra)
    for key in ("analysisMS", "planMS"):
        if key in payload:
            v = payload[key]
            if not math.isfinite(v) or v < 0:
                raise ValueError("Invalid timing")
            row[key] = v
    return row


def percentile(values, q):
    x = sorted(values)
    offset = q * (len(x) - 1)
    i = int(offset)
    return x[i] + (offset - i) * (x[math.ceil(offset)] - x[i])


def summarize(rows):
    def total(k):
        return sum(r.get(k, 0) for r in rows)

    result = dict(n=len(rows), ready=total("ready"), classified=total("classified"),
                  classificationAccuracy=ratio(total("classified"), len(rows)))
    for k in ("chars", "outputChars", "edits", "deletions", "insertions", "substitutions",
              "missingChars", "extraChars"):
        result[k] = total(k)
    result.update(cer=ratio(total("edits"), total("chars")),
                  missingRate=ratio(total("missingChars"), total("chars")),
                  extraRate=ratio(total("extraChars"), total("chars")))
    if any(r["group"] == "text" for r in rows):
        hits, expected, observed = map(total, ("boundaryMatches", "expectedBoundaries", "observedBoundaries"))
        result.update(paragraphs=total("paragraphs"), textBlocks=total("textBlocks"),
                      expectedBoundaries=expected, observedBoundaries=observed,
                      boundaryMatches=hits, boundaryF1=ratio(2 * hits, expected + observed),
                      boundaryPrecision=ratio(hits, observed), boundaryRecall=ratio(hits, expected),
                      extraLineMatches=total("extraLineMatches"))
    dual = [r for r in rows if "orderOK" in r]
    if dual:
        correct = sum(r["orderOK"] is True for r in dual)
        result.update(orderTotal=len(dual), orderCorrect=correct,
                      orderUnverified=sum(r["orderOK"] is None for r in dual),
                      orderRate=ratio(correct, len(dual)), anchoredParagraphs=total("anchoredParagraphs"),
                      columnParagraphs=total("columnParagraphs"))
    if any(r["group"] == "table" for r in rows):
        result.update(gridCorrect=total("gridOK"), exactTables=total("exactTable"),
                      expectedCells=total("expectedCells"), correctCells=total("correctCells"),
                      cellAccuracy=ratio(total("correctCells"), total("expectedCells")))
    for k in ("analysisMS", "planMS"):
        if rows and all(k in r for r in rows):
            result[k] = {p: percentile([r[k] for r in rows], q)
                         for p, q in [("p50", .5), ("p95", .95)]}
    return result


def subsets(rows):
    return dict(overall=summarize(rows),
                text=summarize([r for r in rows if r["group"] == "text"]),
                dual=summarize([r for r in rows if r["group"] == "text" and r["columns"] == 2]),
                single=summarize([r for r in rows if r["group"] == "text" and r["columns"] == 1]),
                table=summarize([r for r in rows if r["group"] == "table"]),
                **{k: summarize([r for r in rows if r["tier"] == k]) for k in ("P0", "P1", "P2")})


def evaluate(manifest, ocr):
    raw = manifest.read_bytes()
    cases = json.loads(raw)["cases"]
    if not cases or any(len({s[k] for s in cases}) != len(cases) for k in ("index", "file", "sha256")):
        raise ValueError("Empty or duplicate case identities")
    rows = []
    for s in cases:
        i, name, digest = s["index"], s["file"], s["sha256"]
        image = manifest.parent / name
        if (not isinstance(i, int) or i < 1 or not isinstance(s["holdout"], bool)
                or s["group"] not in ("text", "table") or s["tier"] not in ("P0", "P1", "P2")
                or not re.fullmatch("[a-f0-9]{64}", digest) or Path(name).name != name
                or image.is_symlink() or hashlib.sha256(image.read_bytes()).hexdigest() != digest):
            raise ValueError(f"Invalid fixture identity at {i}")
        path = ocr / f"{i:02d}.json"
        if path.is_symlink():
            raise ValueError(f"Linked OCR input at {i}")
        blob = path.read_bytes()
        data = json.loads(blob)
        if (any(s[k] != data[k] for k in ("index", "file", "sha256"))
                or data["expectedSHA256"].lower() != digest):
            raise ValueError(f"Mismatched OCR payload for image {i}")
        rows.append(dict(score(s, data), sha256=digest, outputSHA256=hashlib.sha256(blob).hexdigest()))
    summary = dict(all=subsets(rows), holdout=subsets([r for r in rows if r["holdout"]]),
                   development=subsets([r for r in rows if not r["holdout"]]))
    return dict(schemaVersion=1, manifestSHA256=hashlib.sha256(raw).hexdigest(),
                scoringSHA256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                definitions={
                    "cer": "Micro Levenshtein error rate after NFKC, punctuation folding and whitespace removal. Case is preserved. Table cells flatten in row order.",
                    "missingChars/extraChars": "Order-independent character histogram deficits and surpluses. Substitution can count in both. Not a literal count of dropped lines.",
                    "extraLineMatches": "Surplus exact occurrences of distinct rendered lines with >=8 normalized characters. Short/partial repeats are not measured.",
                    "boundaryF1": "Micro F1 for adjacent text-block edges, matched one-to-one on a global edit path. Includes headings.",
                    "orderRate": "All observed unique anchors of the left column precede those on the right. At least one per paragraph; shared heading excluded. Unverified pages stay in denominator.",
                    "cellAccuracy": "Normalized exact text in the same row/column of the sole returned table. Missing positions count as errors. Structure and spans scored separately.",
                }, summary=summary, cases=rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--ocr", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    result = evaluate(args.manifest, args.ocr)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("x", encoding="utf-8") as out:
        json.dump(result, out, indent=2, ensure_ascii=False, allow_nan=False)
        out.write("\n")
    for name, group in result["summary"].items():
        print(name, json.dumps(group["overall"], sort_keys=True))


if __name__ == "__main__":
    main()
