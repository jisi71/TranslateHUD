#!/usr/bin/env python3
"""Exercise the offline release check in copies of the release files."""

from pathlib import Path
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

from update_appcast import DEFAULT_DOWNLOAD_BASE, SPARKLE_NS


SCRIPTS = Path(__file__).resolve().parent
HOMEPAGES = ("website/index.html", "website/en/index.html")
DOWNLOAD_PAGES = (*HOMEPAGES, "website/privacy/index.html")
FILES = (
    "project.yml", "README.md", "appcast.xml", "docs/updates.md",
    *DOWNLOAD_PAGES, "website/js/download.js",
)


class ReleaseConsistencyTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for name in FILES:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(SCRIPTS.parent / name, path)
        self.pending = os.environ.get("TRANSLATEHUD_CI_PRE_PACKAGE") == "1"
        if self.pending:
            shutil.copytree(SCRIPTS.parent / "docs/releases", self.root / "docs/releases")

    def run_check(self, *args, error=None):
        result = subprocess.run(
            [sys.executable, str(SCRIPTS / "check-release-consistency.py"), "--root", str(self.root),
             *(["--pre-package"] if self.pending else []), *args],
            text=True, capture_output=True,
        )
        output = result.stdout + result.stderr
        if error is None:
            self.assertEqual(result.returncode, 0, output)
        else:
            self.assertEqual(result.returncode, 1, output)
            self.assertIn(error, result.stderr)

    def replace(self, name, pattern, value):
        path = self.root / name
        new, count = re.subn(pattern, value, path.read_text(encoding="utf-8"), count=1)
        self.assertEqual(count, 1, f"{name} missing {pattern}")
        path.write_text(new, encoding="utf-8")

    def check_page_drift(self, pages, pattern, replacement, message):
        for name in pages:
            with self.subTest(name=name):
                try:
                    self.replace(name, pattern, replacement)
                    self.run_check(error=f"{name} 的{message}")
                finally:
                    shutil.copyfile(SCRIPTS.parent / name, self.root / name)

    def test_current_release(self):
        self.run_check()

    def test_readme_build_drift(self):
        self.replace("README.md", r"（构建号 [0-9]+）", "（构建号 999999）")
        self.run_check(error="README.md 的当前版本和构建号")

    def test_readme_release_notes_drift(self):
        self.replace("README.md", r"docs/releases/v[0-9.]+\.md", "docs/releases/v0.0.0.md")
        self.run_check(error="README.md 的更新说明")

    def test_download_links_on_both_pages(self):
        # The JSON-LD downloadUrl precedes the actual button on both homepages.
        self.check_page_drift(DOWNLOAD_PAGES, r'(href="[^"]*/releases/download/)v[0-9.]+/',
                              r"\g<1>v0.0.0/", " DMG 链接")

    def test_homepage_install_label_drift(self):
        self.check_page_drift(HOMEPAGES, r"((?:构建|Build) )[0-9]+ ·", r"\g<1>999999 ·", "安装版本和构建号")

    def test_homepage_install_version_drift(self):
        self.check_page_drift(HOMEPAGES, r"v[0-9.]+ · (?=构建|Build)", "v0.0.0 · ", "安装版本和构建号")

    def test_homepage_version_drift(self):
        self.check_page_drift(HOMEPAGES, r'(<p class="compatibility">)v[0-9.]+', r"\g<1>v0.0.0", "首页版本")

    def test_missing_homepage(self):
        for name in HOMEPAGES:
            with self.subTest(name=name):
                path = self.root / name
                path.unlink()
                try:
                    self.run_check(error=name)
                finally:
                    shutil.copyfile(SCRIPTS.parent / name, path)

    def test_script_overrides_static_links(self):
        self.replace("website/js/download.js", r"TranslateHUD-[0-9.]+\.dmg", "TranslateHUD-0.0.0.dmg")
        self.run_check(error="website/js/download.js 的 DOWNLOAD_URL")

    def test_script_cache_parameter_drift(self):
        self.check_page_drift(DOWNLOAD_PAGES, r"download\.js\?v=[0-9.]+", "download.js?v=0.0.0",
                              " download.js 版本参数")

    def test_empty_feed(self):
        (self.root / "appcast.xml").write_text("<rss><channel /></rss>", encoding="utf-8")
        self.run_check(error="appcast.xml 缺少发布条目")

    def test_appcast_build_drift(self):
        path = self.root / "appcast.xml"
        tree = ET.parse(path)
        tree.find(f"./channel/item/{{{SPARKLE_NS}}}version").text = "999999"
        tree.write(path, encoding="utf-8")
        self.run_check(error="appcast.xml 的最新版本和构建号")

    def test_candidate_feed_with_custom_download_base(self):
        base = "https://downloads.example.com/translatehud"
        path = self.root / "candidate.xml"
        tree = ET.parse(self.root / "appcast.xml")
        enclosure = tree.find("./channel/item/enclosure")
        enclosure.set("url", enclosure.get("url").replace(DEFAULT_DOWNLOAD_BASE, base, 1))
        tree.write(path, encoding="utf-8")
        self.run_check("--appcast", str(path), error="candidate.xml 的更新 ZIP")
        self.run_check("--appcast", str(path), "--download-base", base)

    def test_documented_feed_drift(self):
        self.replace("docs/updates.md", r"https://[^\s]+/appcast\.xml", "https://example.com/appcast.xml")
        self.run_check(error="docs/updates.md 的订阅地址")


if __name__ == "__main__":
    unittest.main()
