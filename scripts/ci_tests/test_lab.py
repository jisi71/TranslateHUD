from pathlib import Path
import copy
import io
import importlib
import json
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"ci"))
import baseline
import cohorts
import metrics

model=importlib.import_module("translation-regression")


class Lab(unittest.TestCase):
    def fixture(self):
        return dict(references={"manifest":"frozen"},platform=["os","cpu"],counts={},
            timing={"mean":100,"p95":130},cases={str(i):dict(id=str(i),signature="a",
            tier=t,checks={"class":i!=1}) for i,t in enumerate(("P0","P1","P2"))})

    def test_new_pass_cannot_offset_regression(self):
        old=self.fixture()
        new=copy.deepcopy(old)
        new["cases"]["0"]["checks"]["class"]=False
        new["cases"]["1"]["checks"]["class"]=True
        new["cases"]["2"].update(signature="x",checks={"class":False})
        result=baseline.compare(old,new)
        self.assertEqual(result["regressions"],[dict(id="0",metrics=["class"])])
        self.assertEqual(result["observation"],["2"])

    def test_unscored_text_or_layout_change_requires_review(self):
        old=self.fixture()
        new=copy.deepcopy(old)
        new["cases"]["0"]["signature"]="changed"
        self.assertEqual(baseline.compare(old,new)["review"],["0"])
        new["references"]={}
        with self.assertRaises(ValueError):
            baseline.compare(old,new)

    def test_reference_cannot_advance_silently(self):
        with tempfile.TemporaryDirectory() as p,patch.object(baseline,"state",return_value=Path(p)):
            a=baseline.freeze("development","a"*40,self.fixture(),"source")
            with self.assertRaises(ValueError):
                baseline.freeze("development","b"*40,self.fixture(),"new")
            baseline.freeze("development","b"*40,self.fixture(),"new",previous=a)
            self.assertTrue((Path(p)/"baselines"/(a+".json")).is_file())

    def test_duplicate_inputs_and_relabelled_content_refused(self):
        item=dict(id="one",sha256="1",truth="a")
        for candidate in (dict(id="two",sha256="2",truth="a"),dict(id="two",sha256="1",truth="b")):
            with self.assertRaises(ValueError):
                cohorts.verify_disjoint({"a":dict(id="a",cases=[item]),"b":dict(id="b",cases=[candidate])},[])
        with self.assertRaises(ValueError):
            cohorts.verify_disjoint({"a":dict(id="a",cases=[item])},["1"])

    def test_one_use_even_when_pair_crashes(self):
        with tempfile.TemporaryDirectory() as td:
            p=Path(td)
            batch={"purpose":"blind","id":"a","cases":[{"truth":"abcd"}]}
            data=dict(lots={"new":batch})
            with patch.object(cohorts,"state",return_value=p),patch.object(cohorts,"load",return_value=data),patch.object(cohorts,"inspect_lot",return_value=batch):
                cohorts.claim(p,"new",p/"out1")
                with self.assertRaises(FileExistsError):
                    cohorts.claim(p,"new",p/"out2")

    def entry(self,**change):
        return dict(dict(sample="A",round=1,attempt=1,ok=True,protocol="stream",inputID="x",
                         totalMS=250,firstMS=50,tokens=10),**change)

    def test_failed_attempts_count_in_cost_and_time(self):
        a=[self.entry()]
        b=[self.entry(ok=False,tokens=9),self.entry(attempt=2)]
        answer=metrics.compare(a,b)
        self.assertEqual(answer["after"]["tokensPerSuccess"],19)
        self.assertEqual(answer["after"]["firstMS"]["mean"],300)
        self.assertEqual(answer["after"]["totalMS"]["mean"],500)
        self.assertEqual(metrics.compare(a,[self.entry(ok=False)])["status"],"REGRESSION")

    def test_unknown_usage_is_not_zero_or_a_pass(self):
        a=[self.entry()]
        b=[self.entry(tokens=None)]
        self.assertIsNone(metrics.compare(a,b)["after"]["tokensPerSuccess"])
        self.assertEqual(metrics.compare(a,b)["status"],"INCOMPLETE")
        for invalid in [[self.entry(inputID="other")],a+a,[],[self.entry(firstMS=9999)]]:
            with self.assertRaises(ValueError):
                metrics.compare(a,invalid)

    def test_batch_does_not_mask_or_fabricate_stream_first_text(self):
        batch = self.entry(protocol="batch", requests=2, firstMS=None)
        stream = self.entry(firstMS=100)
        result = metrics.compare([batch,stream], [batch,self.entry(firstMS=120)])
        self.assertEqual(result["status"],"MEASURED")
        self.assertEqual(result["firstTextPairs"],1)
        self.assertEqual(result["before"]["requests"],3)
        self.assertAlmostEqual(result["changes"]["firstMS"]["mean"],.2)
        self.assertNotIn("firstMS",result["byProtocol"]["batch"]["changes"])
        self.assertEqual(metrics.compare([batch,stream],[batch,self.entry(firstMS=None)])["status"],"INCOMPLETE")
        with self.assertRaises(ValueError):
            metrics.compare([batch],[dict(batch,requests=0)])

    def simulate(self, opener):
        with patch.object(model,"load_backend_messages",return_value=[{"content":"lines"}]),patch.object(
                model.urllib.request,"build_opener",return_value=opener):
            return model.call_model("https://example.invalid/","local","fake",
                           dict(id="local",protocol="stream",language="en",text="test"),"first")

    def test_actual_stream_content_not_header_and_usage_event(self):
        from unittest.mock import Mock
        response=io.BytesIO(b'data: {"choices":[{"delta":{"content":""}}]}\n'
            b'data: {"choices":[{"delta":{"content":"hello"},"finish_reason":"stop"}]}\n'
            b'data: {"choices":[],"usage":{"total_tokens":14}}\ndata: [DONE]\n')
        response.status=200
        opener=Mock()
        opener.open.return_value=response
        result=self.simulate(opener)
        self.assertEqual(result["usage"]["total_tokens"],14)
        self.assertEqual(result["content"],"hello")
        self.assertLessEqual(result["firstMS"],result["totalMS"])

    def test_validator_checks_decoded_rows_not_json_length(self):
        plan = [dict(id="a", pairs=[{}]), dict(id="b", pairs=[{}, {}])]
        a = dict(id="a", flags=[[]], status="pass")
        b = dict(id="b", flags=[["underTranslated"], []], status="warning")
        self.assertEqual(model.validator_results(plan, json.dumps([b, a], indent=2)), {"a": a, "b": b})
        for invalid in ([a], [a, a], [a, b, b], [a, dict(b, id="c")], [a, dict(b, flags=[])],
                        [a, dict(b, status="skipped")]):
            with self.assertRaises(ValueError):
                model.validator_results(plan, json.dumps(invalid))

    def test_indexed_stream_first_token_excludes_prefix(self):
        from unittest.mock import Mock
        for part, expected in (("", False), ("Translated", True)):
            response = io.BytesIO(b"".join(b"data: " + json.dumps({"choices":[{"delta":{"content":v}}]}).encode()
                + b"\n" for v in ["[", "1] ", part]) + b"data: [DONE]\n")
            response.status = 200
            opener = Mock()
            opener.open.return_value = response
            with patch.object(model, "load_backend_messages", return_value=[{"content":"Indexed lines v1."}]), \
                    patch.object(model.urllib.request,"build_opener", return_value=opener):
                result = model.call_model("https://example.invalid/", "local", "fake",
                                         dict(id="local", protocol="stream", language="en", text="test"), "first")
            self.assertEqual(result["firstMS"] is not None, expected)
            body = json.loads(opener.open.call_args.args[0].data)
            self.assertIs(body["stream_options"]["include_usage"], True)

    def test_ambiguous_network_outcome_no_resend(self):
        from unittest.mock import Mock
        opener=Mock()
        opener.open.side_effect=TimeoutError("private")
        result=self.simulate(opener)
        self.assertEqual(opener.open.call_count,1)
        self.assertEqual(result["error"],"TimeoutError")
