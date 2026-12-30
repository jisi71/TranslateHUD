"""Score the same input bytes per image. Never replace a reference during a run."""
import importlib
import math
from pathlib import Path
import platform
import re
import statistics
import sys

from common import fingerprint, load, now, sha, state, write

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
tiers = importlib.import_module("verify-screenshot-tiers")
grid = importlib.import_module("score-screenshot-tables")
fixtures = importlib.import_module("score-screenshot-fixtures")
extra = importlib.import_module("score-table-evidence")
shots = importlib.import_module("test-screenshot-regression")
crop_reasons = importlib.import_module("score-local-ocr").ALL
TYPES = ("release","development")


def timings(values):
    x = sorted(values)
    if not x or any(type(v) not in (int,float) or v <= 0 or not math.isfinite(v) for v in x):
        raise ValueError("计时样本为空或无效")
    i = .95 * (len(x)-1)
    p95 = x[int(i)] + (x[math.ceil(i)] - x[int(i)]) * (i - int(i))
    return dict(n=len(x),mean=statistics.mean(x),p95=p95)


def output_key(data):
    # Compare content and reading structure. Exclude timings, bounding boxes and font styling.
    parts = []
    for block in data["blocks"]:
        if block["type"] == "text":
            parts.append(("text", block.get("heading"), fixtures.normalized(block["text"])))
        elif block["type"] == "table":
            rows = [[fixtures.normalized(cell) for cell in row] for row in block["rows"]]
            spans = sorted(tuple(x[k] for k in grid.SPAN_FIELDS) for x in block.get("spans", []))
            parts.append(("table", rows, spans))
        else:
            raise ValueError("遇到未知识别块")
    if not parts:
        raise ValueError("没有可用识别块")
    return fingerprint(parts)


def snapshot(directory, inputs, sample_root, *, legacy=False, fixed_groups=None):
    """Use one scorer for the release-tag export, accepted commit and new candidate."""
    directory, inputs, sample_root = map(Path,(directory, inputs, sample_root))
    fixed = tiers.verify(sample_root, groups=fixed_groups)
    info = tiers.report_for(fixed,{g:directory/g/"ocr" for g in fixed_groups or tiers.GROUPS})
    refs = {"tiers":sha(tiers.BASELINE)}
    quality = None
    if fixed_groups is None or "table" in fixed_groups:
        quality = grid.evaluate(sample_root,directory/"table/ocr")
        refs["table"] = quality["referenceSHA256"]
    values = {}

    def record(group, i, expected, tier, data, metrics):
        if (expected in values or data["index"] != i or data["sha256"] != expected or
                data.get("expectedSHA256") != expected or data["stage"]!="complete" or data["outcome"]!="ready"):
            raise ValueError("重复、错图或未完成的识别")
        counts = data.get("localOCR")
        if counts is None and not legacy:
            raise ValueError("缺少局部识别次数")
        if counts is not None and any(type(v) is not int or v<0 for v in counts.values()):
            raise ValueError("局部调用次数无效")
        values[expected] = dict(id=f"{group}-{i:02}",tier=tier,signature=output_key(data),
                                ms=data["analysisMS"],calls=None if counts is None else sum(counts.get(k,0) for k in crop_reasons),
                                checks=metrics)

    classification = {x["sha256"]:x for x in info["cases"]}
    tables = {x["sha256"]:x for x in quality["cases"]} if quality else {}
    for row in fixed:
        digest, g, i = row["sha256"], row["group"], row["index"]
        result = load(directory/g/"ocr"/f"{i:02}.json")
        checks = {"class":classification[digest]["correct"]}
        if g == "table":
            item = tables[digest]
            checks.update(primary=item["primary"]["passed"], errors=-item["primary"]["edits"])
            if item["structure"]:
                checks.update(grid=item["structure"]["gridOK"], cells=item["structure"]["correctCells"])
        record(g,i,digest,row["tier"],result,checks)

    for group, (count,_,__) in (shots.FIXTURES.items() if fixed_groups is None else ()):
        folder = directory/group/"ocr"
        manifest = inputs/"generated"/group/"manifest.json"
        refs[group] = sha(manifest)
        cases = fixtures.evaluate(manifest,folder)["cases"]
        if len(cases) != count or len(list(folder.glob("*.json"))) != count:
            raise ValueError("补充样本数不一致")
        for x in cases:
            checks = dict(classified=x["classified"],edits=-x["edits"])
            for key in ("gridOK","correctCells","boundaryF1","orderOK","extraLineMatches","deletions"):
                if key in x and x[key] is not None:
                    checks[key] = -x[key] if key in ("extraLineMatches","deletions") else x[key]
            i=x["index"]
            record(group,i,x["sha256"],x["tier"],load(folder/f"{i:02}.json"),checks)

    if quality:
        manifest = inputs/"evidence/images/manifest.json"
        refs["evidence"] = sha(manifest)
        cases = load(manifest)["cases"]
        if len(cases)!=sum(extra.GROUPS.values()):
            raise ValueError("新增表格数不一致")
        for item in cases:
            i=item["index"]
            image = manifest.parent/item["file"]
            if image.is_symlink() or image.parent!=manifest.parent or sha(image)!=item["sha256"]:
                raise ValueError("网格图片不匹配")
            result=load(directory/"evidence/results/ocr"/f"{i:02}.json")
            scoring=extra.score(item,result)
            shape=scoring["structure"]
            record("evidence",i,item["sha256"],"P1",result,dict(grid=shape["gridOK"],
                blanks=shape["correctBlanks"],cells=shape["correctCells"],edits=-scoring["text"]["edits"]))
    times=timings([c["ms"] for c in values.values()])
    local=None if any(c["calls"] is None for c in values.values()) else sum(c["calls"]>0 for c in values.values())
    return dict(references=refs, platform=[platform.mac_ver()[0],platform.machine()],
                cases=values, counts=dict(images=len(values),ordinary=info["ordinaryText"]["correct"],
                fixed=info["all"]["correct"],table=quality["summary"]["primary"]["passed"] if quality else None,
                localImages=local), timing=times)


def compare(old, new):
    if old["references"] != new["references"] or old["cases"].keys() != new["cases"].keys():
        raise ValueError("样本或参考答案已变更，需使用同一版本重新对照")
    if old["platform"] != new["platform"]:
        raise ValueError("识别环境不一致，需同机同系统对照")
    regressions, review, watch, improved = [], [], [], []
    for digest, a in old["cases"].items():
        b = new["cases"][digest]
        if (a["tier"],a["id"]) != (b["tier"],b["id"]):
            raise ValueError("分级或编号发生变化")
        changed = a["signature"] != b["signature"]
        if a["tier"]=="P2":
            if changed: watch.append(a["id"])
            continue
        worse = [k for k, v in a["checks"].items() if k not in b["checks"] or b["checks"][k]<v]
        if worse:
            regressions.append(dict(id=a["id"],metrics=worse))
        elif changed:
            if any(k in a["checks"] and v>a["checks"][k] for k,v in b["checks"].items()):
                improved.append(a["id"])
            else:
                review.append(a["id"])
    delta={k:round(new["timing"][k]/old["timing"][k]-1,5) for k in ("mean","p95")}
    return dict(reference=old["counts"], current=new["counts"], regressions=regressions,
                review=review, improved=improved, observation=watch, elapsedChange=delta)


def freeze(role, revision, snapshot_data, label, *, previous=None):
    if role not in TYPES or not re.fullmatch("[0-9a-f]{40}",revision) or not label.strip():
        raise ValueError("需要明确的基线来源与标签")
    store = state()/"baselines"
    pointer = store/(role+".json")
    if pointer.exists():
        if not previous or previous != load(pointer)["hash"]:
            raise ValueError("已有基线。更新须明确提供旧基线摘要，旧版本将保留。")
    record=dict(version=1,role=role,revision=revision,label=label,created=now(),snapshot=snapshot_data)
    digest=fingerprint(record)
    write(store/(digest+".json"),record)
    write(pointer,dict(hash=digest))
    return digest


def current(role):
    store=state()/"baselines"
    digest=load(store/(role+".json"))["hash"]
    if not re.fullmatch("[0-9a-f]{64}",digest):
        raise ValueError("基线标识错误")
    record=load(store/(digest+".json"))
    if record["role"]!=role or fingerprint(record)!=digest:
        raise ValueError("基线记录被改动")
    return record


def fixed_subset(snapshot_data, groups):
    """Project a frozen reference by group, never by candidate IDs or candidate output."""
    if not groups or not set(groups) <= tiers.GROUPS.keys():
        raise ValueError("固定截图范围无效")
    selected = set(groups)
    refs = {"tiers"}
    if "table" in selected:
        refs.update(("table", "evidence"))
        selected.add("evidence")
    cases = {k:v for k,v in snapshot_data["cases"].items() if v["id"].split("-")[0] in selected}
    counts = dict(images=len(cases), ordinary=sum(v["checks"]["class"] for v in cases.values()
                  if v["id"].startswith("text-") and v["tier"] != "P2"),
                  fixed=sum(v["checks"].get("class", False) for v in cases.values()),
                  table=sum(v["checks"].get("primary", False) for v in cases.values()) if "table" in groups else None,
                  localImages=None if any(v["calls"] is None for v in cases.values()) else
                              sum(v["calls"] > 0 for v in cases.values()))
    return dict(snapshot_data, references={k:snapshot_data["references"][k] for k in refs},
                cases=cases, counts=counts, timing=timings([v["ms"] for v in cases.values()]))


def compare_both(snapshot_data, *, fixed_groups=None):
    bases={role:current(role) for role in TYPES}
    ids = {k:fingerprint(r) for k,r in bases.items()}
    if fixed_groups is not None:
        bases = {k:dict(r, snapshot=fixed_subset(r["snapshot"], fixed_groups)) for k,r in bases.items()}
    results={role:compare(b["snapshot"],snapshot_data) for role,b in bases.items()}
    # Known inherited differences against the shipping release remain visible.
    # Only a NEW difference can be introduced by the current change.
    dev=results["development"]
    release=results["release"]
    carried=compare(bases["release"]["snapshot"],bases["development"]["snapshot"])
    def lost(r):
        return {(x["id"],m) for x in r["regressions"] for m in x["metrics"]}
    inherited=lost(release) & lost(carried)
    new=lost(release)-inherited
    return dict(baselineIDs=ids, comparisons=results,
                inheritedReleaseRegressions=sorted(inherited), newReleaseRegressions=sorted(new),
                requiresReview=dev["review"], observations=dev["observation"],
                passed=not (dev["regressions"] or dev["review"] or new))
