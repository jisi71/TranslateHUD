#!/usr/bin/env python3
"""只读回放真实失败回包。日志只保留分项状态，不写入本机自动采集库。"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

# Pin input, response headers and body together. The source images are checked
# separately against imageSHA256. A new recording requires explicit review.
PIN = {
    "RP-15": "d15b991295ed010a21667fb3ae9848d679133def4a9018e0639f3d16f6cc9265",
    "RP-37": "378f8d1c105e9f4ccbfc95c44dc54de27e4f3a3706f0e06feb76d06a56f344e0",
    "RP-39": "3c51373dc4a78038f78f3668325d7703de8832398586dab7defcb2b27d88ec79",
    "RP-40": "529b504f3d88f02cfcb1f70902f70bbd9eb5dc9dea62d574e9664da25736ad94",
    "RP-42": "bcad31fb098b7228d0ab20620d93e47a2d564cc2f4fef8c3a627f5ad169ac3fd",
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def recordings(path, root):
    result = {}
    for case in json.loads(path.read_bytes())["cases"]:
        key = case["id"]
        if "recordedResponse" not in case:
            continue
        data, response = case["input"], case["recordedResponse"]
        if key in result or PIN.get(key) != sha(json.dumps([data, response], sort_keys=True).encode()):
            raise ValueError("重复或未经核验的历史记录")
        body = base64.b64decode(response["bodyBase64"], validate=True)
        if response["status"] != 200 or sha(body) != response["bodySHA256"]:
            raise ValueError(f"{key} 回包不匹配")
        if sha((root / data["image"]).read_bytes()) != data["imageSHA256"]:
            raise ValueError(f"{key} 原图不匹配")
        blocks = data["ocrBlocks"]
        item = dict(id=key, target=data["target"])
        if data["mode"] == "screenshot_text_stream":
            parts = [line[5:].strip() for line in body.splitlines() if line.startswith(b"data:")]
            if not parts or parts.pop() != b"[DONE]":
                raise ValueError("流式回包缺结束标记")
            text = "".join(choice["delta"].get("content") or ""
                           for part in parts for choice in json.loads(part).get("choices", []))
            item.update(paragraphs=[b["text"] for b in blocks], output=text)
        else:
            table, = blocks
            results = json.loads(json.loads(body)["choices"][0]["message"]["content"])["results"]
            ordered = sorted(results, key=lambda r: r["i"])
            if [r["i"] for r in ordered] != list(range(len(results))):
                raise ValueError("表格回包索引异常")
            item.update(rows=table["rows"], spans=table["spans"], response=body.decode(),
                        headers=response["headers"], expected=[r["t"] for r in ordered])
        result[key] = item
    if result.keys() != PIN.keys():
        raise ValueError("五份真实回包未全部提供")
    return list(result.values())


def main():
    os.umask(0o077)
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--golden-cases", type=Path, required=True)
    p.add_argument("--root", type=Path, help="含表格目录的根路径，默认从黄金集 docs 目录推断")
    p.add_argument("--xctestrun", type=Path)
    p.add_argument("--output", type=Path, required=True)
    args = p.parse_args()
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=False)
    report = dict(status="INCOMPLETE", results={}, onlineRequests=0)
    try:
        source = args.golden_cases.resolve()
        fixtures = recordings(source, args.root or source.parent.parent.parent)
        cmd = [sys.executable, "-B", Path(__file__).with_name("test-groups.py"),
               "recorded-responses", "--output", out / "client"]
        if args.xctestrun:
            cmd += ["--xctestrun", args.xctestrun]
        with tempfile.TemporaryDirectory(dir=out) as temp:
            archive = Path(temp) / "recordings.json"
            archive.write_text(json.dumps(fixtures, ensure_ascii=False))
            env = {k: v for k, v in os.environ.items() if not k.startswith("TEST_RUNNER_TRANSLATEHUD_")}
            env["TRANSLATEHUD_RECORDED_FIXTURES"] = str(archive)
            run = subprocess.run(cmd, env=env)
        log = (out / "client/client.log").read_text(errors="replace")
        matches = re.findall(r"^RECORDED (RP-\d+) ((?:rejected|rendered|warning) [0-9/]+(?: cells)?)$", log, re.M)
        report["results"] = dict(matches)
        if run.returncode or len(matches) != len(PIN) or report["results"].keys() != PIN.keys():
            state = json.loads((out / "client/summary.json").read_bytes())
            if "failed" in state["client"].values():
                report["status"] = "FAIL"
            raise ValueError("历史回放未通过，见 client/client.log")
        report["status"] = "PASS"
    finally:
        (out / "summary.json").write_text(json.dumps(report, indent=2) + "\n")
        print(json.dumps(report))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError) as exc:
        sys.exit(str(exc))
