import importlib
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"ci"))
import backend
from common import fingerprint, load, sha, write

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
comparison = importlib.import_module("backend-ab")


class ServiceGate(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.root = Path(home.name)
        self.zip = self.root/"test.zip"

    def test_never_extracts_changed_baselines_or_links(self):
        for i, path in enumerate(("src/shared", "../sibling", "/absolute", "src\\file")):
            with zipfile.ZipFile(self.zip, "w") as z:
                info = zipfile.ZipInfo(path)
                info.external_attr = (stat.S_IFLNK if not i else stat.S_IFREG) << 16
                z.writestr(info, "unsafe")
            with self.assertRaises(ValueError):
                backend.extract_verified(self.zip, sha(self.zip), self.root/str(i))
        with self.assertRaises(ValueError):
            backend.extract_verified(self.zip, "0"*64, self.root/"bad-hash")
        self.assertFalse((self.root/"bad-hash").exists())
        self.assertFalse((self.root/"sibling").exists())

    def test_only_runtime_files_and_executable_bootstrap_are_extracted(self):
        with zipfile.ZipFile(self.zip, "w") as z:
            for key, mode in [("scf_bootstrap", stat.S_IFREG | 0o755), ("src/data", stat.S_IFREG | 0o644),
                              ("node_modules/.bin/tool", stat.S_IFLNK | 0o777)]:
                info = zipfile.ZipInfo(key)
                info.external_attr = mode << 16
                z.writestr(info, "fixture")
        d = self.root/"extracted"
        backend.extract_verified(self.zip, sha(self.zip), d)
        self.assertEqual((d/"src/data").read_text(), "fixture")
        self.assertTrue(os.access(d/"scf_bootstrap", os.X_OK))
        self.assertFalse((d/"node_modules/.bin").exists())

    def test_install_rejects_unpinned_or_unsafe_dependencies_before_execution(self):
        write(self.root/"package.json", {"dependencies": {}})
        for bad in ({"resolved": "file:../bad"}, {"resolved": "https://registry.npmjs.org/bad.tgz"}):
            write(self.root/"package-lock.json", {"packages": {"": {"dependencies": {}}, "node_modules/bad": bad}})
            with self.assertRaises(ValueError):
                backend.install_locked(self.root, self.root)

    def scored_run(self, supplement):
        run = {"revision": "rev", "services": "manifest"}
        manifest = {"targets": {backend.WORKER: {"baselineSHA256": "base"}},
                    "artifacts": {backend.WORKER: {"sha256": "candidate"}}}
        golden = self.root/"inputs.json"
        write(golden, [{"id": "one", "protocol": "stream", "text": "Good evening.",
                        "language": "Simplified Chinese (简体中文)", "lineCount": 1, "modes": ["first"]}])
        extra = self.root/"other.json" if supplement else None
        if extra:
            write(extra, [{"id": "another", "text": "Good night.", "concepts": [["晚安"]]}])
        with patch.object(comparison.model, "build_cases", return_value=load(golden)):
            cases, supplements, jobs = comparison.prepare(golden, extra, 2)
        model = {"goldenSHA256": sha(golden), "model": "same", "items": [{"id": "one-first"}]}
        plan = {"simulation": False, "revision": "rev", "manifest": "manifest", "baseline": "base",
                "candidate": "candidate", "model": "same", "rounds": 2, "perSide": len(jobs),
                **comparison.input_manifest(jobs, golden, extra)}
        write(self.root/"plan.json", plan)
        for i, job in enumerate(jobs):
            row = dict(id=job["id"], round=job["round"], status=200, content="晚安", error=None,
                       totalMS=12, firstMS=8, forwarded=1, settled=True, finish="stop",
                       meter=dict(receipts=1, events=1, paid=job["paid"], sourceTokens=0 if job["paid"] else 3),
                       usage=dict(total_tokens=12, prompt_tokens=9, completion_tokens=3,
                                  prompt_cache_hit_tokens=0, prompt_cache_miss_tokens=9))
            write(self.root/f"pair-{i}.json", dict(index=i, before=row, after=row))
        comparison.summarize(self.root, cases, supplements, jobs, plan)
        file = self.root/"ab.json"
        backend.verify_comparison(file, manifest, run, model)
        return file, manifest, run, model

    def test_cannot_reuse_simulation_stale_score_or_tampered_response(self):
        file, manifest, run, model = self.scored_run(False)
        output = load(file)
        for bad in (dict(output, simulation=True), dict(output, revision="old"), dict(output, all={})):
            write(file, bad)
            with self.assertRaises(ValueError):
                backend.verify_comparison(file, manifest, run, model)
        write(file, output)
        source = self.root/"pair-0.json"
        write(source, {"changed": True})
        with self.assertRaises(ValueError):
            backend.verify_comparison(file, manifest, run, model)

    def test_supplement_preserves_input_hash_and_per_request_evidence(self):
        file, manifest, run, model = self.scored_run(True)
        report = load(file)
        self.assertEqual(report["extraSHA256"], sha(self.root/"other.json"))
        self.assertEqual(report["extra"]["after"]["success"], 2)
        write(file, dict(report, extra=report["extraSHA256"]))
        with self.assertRaises(ValueError):
            backend.verify_comparison(file, manifest, run, model)
        source = self.root/"pair-1.json"
        pair = load(source)
        pair["after"]["meter"]["receipts"] = 2
        write(source, pair)
        report["pairDigest"] = fingerprint([sha(self.root/f"pair-{i}.json") for i in range(report["perSide"])])
        write(file, report)
        with self.assertRaises(ValueError):
            backend.verify_comparison(file, manifest, run, model)
