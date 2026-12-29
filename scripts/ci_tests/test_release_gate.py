import copy
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"ci"))
import release
import attest
import rollout
import update_appcast as feed


class ReleaseGate(unittest.TestCase):
    def test_rollout_scope_and_approval(self):
        with self.assertRaises(ValueError):release.require_approved({"status":"BLOCKED","evidenceID":"x"},"x")
        for approved in (None,"","old"):
            with self.assertRaises(ValueError):
                release.require_approved({"status":"READY_FOR_APPROVAL","evidenceID":"new"},approved)
        release.require_approved({"status":"READY_FOR_APPROVAL","evidenceID":"new"},"new")

    def test_explicit_device_evidence_required(self):
        with tempfile.TemporaryDirectory() as d:
            folder=Path(d)
            row=dict(scope="device",passed=True,evidence="proof")
            with self.assertRaises(ValueError):
                release.review_evidence({"device":row},{"device":"device"},folder)
            (folder/"proof").write_text("actual result")
            self.assertEqual(len(release.review_evidence({"device":row},{"device":"device"},folder)),1)
            row["passed"]="yes"
            with self.assertRaises(ValueError):
                release.review_evidence({"device":row},{"device":"device"},folder)

    def test_phased_feed_and_artifact_mismatch(self):
        args=feed.parse_args(["--appcast","unused","--version","1.2.3","--build","24",
           "--download-url","https://example.invalid/TranslateHUD-1.2.3.zip",
           "--ed-signature","synthetic","--length","3","--phased-rollout-interval","86400"])
        with tempfile.TemporaryDirectory() as d:
            dest=Path(d)
            root=ET.Element("rss")
            ET.SubElement(root,"channel").append(feed.build_item(args,"notes"))
            ET.ElementTree(root).write(dest/"appcast.xml")
            (dest/"TranslateHUD-1.2.3.zip").write_bytes(b"zip")
            (dest/"TranslateHUD-1.2.3.dmg").write_bytes(b"dmg")
            self.assertEqual(len(release.verify_assets(dest,"1.2.3","24",86400)),3)
            with self.assertRaises(ValueError):release.verify_assets(dest,"1.2.3","24",0)
            (dest/"TranslateHUD-1.2.3.zip").write_bytes(b"not the same file")
            with self.assertRaises(ValueError):release.verify_assets(dest,"1.2.3","24",86400)
        args.phased_rollout_interval=0
        self.assertIsNone(feed.build_item(args,"notes").find("{*}phasedRolloutInterval"))
        args.phased_rollout_interval=-1
        with self.assertRaises(SystemExit):feed.build_item(args,"notes")

    def test_draft_or_missing_asset_cannot_switch_site(self):
        d={"draft":False,"prerelease":False,"tag_name":"v1.2.3","assets":[
            {"name":name,"state":"uploaded","size":1} for name in
            ("TranslateHUD-1.2.3.dmg","TranslateHUD-1.2.3.zip","appcast.xml")]}
        self.assertEqual(len(attest.published_assets(d,"1.2.3")),3)
        for bad in (dict(d,draft=True),dict(d,prerelease=True),dict(d,assets=d["assets"][:-1])):
            with self.assertRaises(ValueError):attest.published_assets(bad,"1.2.3")

    def test_distribution_only_allows_the_packaged_feed_as_a_final_change(self):
        with tempfile.TemporaryDirectory() as d:
            dest = Path(d)
            feed_path = dest/"appcast.xml"
            feed_path.write_text("verified test feed")
            files = {"appcast.xml":release.sha(feed_path), "app.dmg":"original"}
            receipt = dict(revision="abc", version="1.2.3", build="24", assets=files, intervalSeconds=86400,
                           evidenceID="local", checkedAt="2026-01-01")
            store = dest/"receipts"
            release.write(store/"local"/(release.fingerprint(receipt)+".json"),receipt)
            def verify():
                return release.match_package("def","abc","1.2.3","24",dest,feed_path,store)
            with patch.object(release, "git", return_value=b"appcast.xml\0") as diff, \
                    patch.object(release, "verify_assets", return_value=files) as assets:
                self.assertEqual(verify(),receipt)
                assets.return_value = dict(files, extra="unapproved")
                with self.assertRaises(ValueError): verify()
                assets.return_value = files
                diff.return_value = b"appcast.xml\0app.swift\0"
                with self.assertRaises(ValueError): verify()
                diff.return_value = b"appcast.xml\0"
                feed_path.write_text("changed")
                with self.assertRaises(ValueError): verify()

    def test_model_plan_or_old_version_does_not_pass(self):
        with patch.object(release.model,"build_cases",return_value=[]):
            for data in ({"items":[],"stats":{},"revision":"old"},
                         {"items":[],"stats":{},"revision":"same","dirty":False,"mode":"plan"}):
                with self.assertRaises(ValueError):release.verify_model(data,"same",Path("unused"))

    def window(self):
        return dict(version="1.2.2",build=23,channel="app",sequence=1,checks={k:True for k in rollout.CHECKS},
            metrics=dict(attempts=100,completed=98,errors=1,timeouts=1,duplicateCharges=0,
                         incorrectSettlements=0,invalidPackages=0,firstP95MS=320,completeP95MS=710,tokensPerSuccess=310))

    def policy(self):
        return dict(reference=self.window(),candidate={"version":"1.2.3","build":24,"channel":"app"},
            limits=dict(minimumAttempts=10,maxErrorRateIncrease=.01,maxTimeoutRateIncrease=.01,
                        maxLatencyIncrease=.1,maxCostIncrease=.1))

    def test_observation_only_no_automatic_expansion(self):
        w=dict(self.window(),version="1.2.3",build=24)
        decision=rollout.decide(self.policy(),w)
        self.assertEqual(decision["decision"],"REVIEW_FOR_EXPANSION")
        self.assertFalse(decision["automaticAction"])
        w["metrics"]["firstP95MS"]=None
        self.assertEqual(rollout.decide(self.policy(),w)["decision"],"HOLD")
        w["metrics"]["duplicateCharges"]=1
        self.assertEqual(rollout.decide(self.policy(),w)["decision"],"STOP")

    def test_low_volume_failure_and_privacy(self):
        w=dict(self.window(),version="1.2.3",build=24)
        w["metrics"].update(attempts=2,completed=2,errors=0,timeouts=0)
        self.assertEqual(rollout.decide(self.policy(),w)["decision"],"HOLD")
        w["checks"]["update"]=False
        self.assertEqual(rollout.decide(self.policy(),w)["decision"],"STOP")
        w["metrics"]["source"]="private"
        with self.assertRaises(ValueError):rollout.decide(self.policy(),w)

    def test_latency_cost_or_error_increase_pauses_rollout(self):
        for delta in [dict(firstP95MS=400),dict(completeP95MS=800),dict(tokensPerSuccess=370),
                      dict(completed=92,timeouts=7),dict(completed=94,errors=5)]:
            w=dict(self.window(),version="1.2.3",build=24)
            w["metrics"].update(delta)
            self.assertEqual(rollout.decide(self.policy(),w)["decision"],"STOP")
