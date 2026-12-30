"""The only CI network write: a fixed commit status on an already published commit."""
import json
import subprocess
import re
import xml.etree.ElementTree as ET

from checks import validated
from common import assert_source, head, latest, make_run, sha
from hooks import module_receipt
from privacy import git
from pathlib import Path

REPO = "jisi71/TranslateHUD"
CONTEXT = "TranslateHUD / local-validation"
RULESET = {
    "name": "TranslateHUD main local validation",
    "target": "branch",
    "enforcement": "active",
    "conditions": {"ref_name":{"include":["refs/heads/main"], "exclude":[]}},
    "rules": [
        {"type":"deletion"}, {"type":"non_fast_forward"},
        {"type":"required_status_checks","parameters":{
            "required_status_checks":[{"context":CONTEXT}],
            "strict_required_status_checks_policy":True
        }}
    ]
}


def api(path, data=None):
    cmd = ["gh","api","--hostname","github.com","repos/"+REPO+"/"+path]
    if data is not None:
        cmd += ["--method","POST","--input","-"]
    s = subprocess.run(cmd, input=json.dumps(data).encode() if data is not None else None,
                       stdout=subprocess.PIPE, timeout=45,check=True)
    return json.loads(s.stdout)


def payload():
    # No target_url, free-form descriptions, paths, sample names or account information.
    return {"context":CONTEXT,"state":"success"}


def verify_base(revision):
    if head() != revision:
        raise ValueError("提交已改变")
    public=api("branches/main")["commit"]["sha"]
    git("merge-base","--is-ancestor",public,revision)
    if api("commits/"+revision).get("sha") != revision:
        raise ValueError("必须先同步相同版本到已审核的开发分支")
    return public


def published_assets(doc,version):
    if (not re.fullmatch(r"\d+\.\d+\.\d+",version) or doc.get("draft") is not False or
            doc.get("prerelease") is not False or doc.get("tag_name")!="v"+version):
        raise ValueError("当前发布页未正式可用")
    assets={a["name"]:a for a in doc["assets"] if a.get("state")=="uploaded" and a.get("size",0)>0}
    names={f"TranslateHUD-{version}.dmg",f"TranslateHUD-{version}.zip","appcast.xml"}
    if not names.issubset(assets):
        raise ValueError("正式发布页缺少安装包、更新包或更新清单")
    return {k:assets[k] for k in names}


def check_distribution(public,revision):
    if not git("diff","--name-only",public,revision,"--","appcast.xml","website/js/download.js"):
        return
    feed=Path("appcast.xml")
    version=ET.parse(feed).findtext("./channel/item/{*}shortVersionString")
    if git("diff","--name-only",public,revision,"--","appcast.xml"):
        from release import distribution
        if distribution()["revision"] != revision:
            raise ValueError("正式成品与待同步提交不符")
    assets=published_assets(api("releases/latest"),version)
    for name,entry in assets.items():
        file=feed if name=="appcast.xml" else Path("releases")/name
        if (not file.is_file() or file.is_symlink() or entry.get("digest")!="sha256:"+sha(file)):
            raise ValueError("线上附件摘要和本机发布文件不符或缺失，拦截官网切换")


def submit():
    revision = head()
    if Path("Config/test-impact.json").is_file() and not git(
            "diff", "--name-only", "refs/remotes/origin/main", revision, "--", "appcast.xml"):
        from impact import main_base, plan
        path, tested = module_receipt(revision, main_base(revision))
        assert_source(tested)
        if tested["plan"] != plan(tested["files"], Path.cwd()):
            raise ValueError("选测计划与当前清单不一致")
        latest("quick", revision)
    else:
        path, tested = validated()
    if tested["revision"] != revision:
        raise ValueError("本机验证与提交不一致")
    if tested.get("pendingPackage"):
        raise ValueError("待公证版本不能同步到主线，请先验收并提交最终订阅")
    public=verify_base(revision)
    if tested.get("kind") == "merge" and public != tested["base"]:
        raise ValueError("远端主线已变化，请更新主线后重新选测")
    check_distribution(public,revision)
    def worker(folder, report):
        assert_source(tested)
        successful = lambda entry: (entry.get("context")==CONTEXT and entry.get("state")=="success")
        def readback():
            r = api(f"commits/{revision}/status?per_page=100")
            return r.get("sha")==revision and any(successful(x) for x in r["statuses"])
        if not readback():
            if not successful(api("statuses/"+revision,payload())):
                raise ValueError("状态回执不符")
        if not readback():
            raise ValueError("没有读回预期的提交状态，请先核对远端")
        if verify_base(revision) != public:
            raise ValueError("回传期间主线已变化，请重新验证")
        report.update(offline=sha(path/"report.json"), context=CONTEXT, base=public,
                      validation=tested.get("kind", "full"))
        report["steps"].append({"name":"github","code":0,"digest":sha(folder/"github.log")})
    def prepare(folder, report):
        (folder/"github.log").write_text(f"{CONTEXT} {revision}\n")
        worker(folder,report)
    return make_run("attestation",dict(revision=revision, tree=tested["tree"]),prepare)
