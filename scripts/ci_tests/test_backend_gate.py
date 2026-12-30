import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"ci"))
import backend
from common import fingerprint, sha, write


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

    def test_cannot_reuse_simulation_stale_score_or_tampered_response(self):
        run = {"revision": "rev", "services": "manifest"}
        manifest = {"targets": {backend.WORKER: {"baselineSHA256": "base"}},
                    "artifacts": {backend.WORKER: {"sha256": "candidate"}}}
        model = {"goldenSHA256": "golden", "model": "same", "items": [{"id": "one"}]}
        file = self.root/"ab.json"
        plan = {"simulation": False, "revision": "rev", "manifest": "manifest", "baseline": "base",
                "candidate": "candidate", "model": "same", "golden": "golden", "rounds": 1, "perSide": 1}
        write(self.root/"plan.json", plan)
        row = dict(sample="one", round=1, attempt=1, inputID="a", protocol="stream",
                   totalMS=12, firstMS=8, tokens=12, ok=True, group="full")
        import metrics
        source = self.root/"pair-0.json"
        write(source, {"example": True})
        output = dict(plan, pairDigest=fingerprint([sha(source)]), results={}, all=metrics.compare([row], [row]))
        for side in ("before", "after"):
            d = self.root/side
            write(d/"attempts.json", [row])
            write(d/"graded.json", [{"id":"one"}])
            output["results"][side] = dict(settled=1, attemptsSHA256=sha(d/"attempts.json"),
                                           gradesSHA256=sha(d/"graded.json"))
        write(file, output)
        backend.verify_comparison(file, manifest, run, model)
        for bad in (dict(output, simulation=True), dict(output, revision="old"), dict(output, all={})):
            write(file, bad)
            with self.assertRaises(ValueError):
                backend.verify_comparison(file, manifest, run, model)
        write(file, output)
        write(source, {"changed": True})
        with self.assertRaises(ValueError):
            backend.verify_comparison(file, manifest, run, model)
