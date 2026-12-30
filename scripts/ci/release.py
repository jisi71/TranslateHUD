"""Local release evidence. No notarization, deployment, login, or model calls here."""
import importlib
import json
import re
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET
from common import (build_id, head, latest, checked_source, assert_source, load, make_run, now,
                    run_step, root, sha, state, write, fingerprint, local_config)
from checks import validated
import artifacts
from privacy import git

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
groups=importlib.import_module("test-groups")
project=importlib.import_module("check-release-consistency")
model=importlib.import_module("translation-regression")
from update_appcast import SPARKLE_NS

OPERATIONS={
 "identity":"正式 Developer ID、新旧指定要求兼容、旧版备份和配置保留",
 "table":"真实截图表格、中文与英文规格、数字和布局",
 "selection":"划词长文流式显示、路径及行内代码",
 "isolation":"带上下文时只翻译选区",
 "billingFeedback":"额度、重试不重复收费、主动反馈的提交和取消",
 "privacy":"确认反馈接口能力、截图可选、数据清理与访问控制",
 "caseReview":"逐图检查 OCR 变化、历史疑点、分段与合并格，保留原分数",
 "semantic":"真实模型语义、术语、普通大写词和单位，人工核对可读性",
 "performance":"核对同输入的准确率、流式首字、完整耗时、P95 和每次成功的 Token。缺失值与新增退步须先处理",
 "rollback":"留存上个可用版本，确认网站、应用和服务端各自的停止与恢复方式"
}


def native():
    directory, verified=validated()
    info=checked_source()
    def worker(path,record):
        product,=(directory/"offline/DerivedData/Build/Products").glob("*.xctestrun")
        if sha(product)!=verified["results"]["testPlan"]:
            raise ValueError("测试构建与离线验证不符")
        record["offline"]=sha(directory/"report.json")
        with artifacts.execution(path/"native.xcresult") as outputs:
            cmd=["xcodebuild","test-without-building","-xctestrun",product,"-destination","platform=macOS",
                 "-parallel-testing-enabled","NO",*outputs]
            prefix = path/"synthetic"
            record["steps"].append(run_step(path,"client",cmd,root(),extra_env={
                "TEST_RUNNER_TRANSLATEHUD_SYNTHETIC_REPORT_OUTPUT":str(prefix)+".json"}))
        record["steps"].append(run_step(path,"backend",["node","--test","--test-reporter=tap",
            *sorted((root()/"backend/test").glob("*.test.js"))],root()))
        record["steps"].append(run_step(path,"feedback-wire",
            ["node","scripts/ci/feedback-wire.cjs",prefix],root()))
        if build_id(product) != verified["results"]["buildID"]:
            raise ValueError("全量测试期间构建发生改变")
        record["evidence"].update({f.name:sha(f) for f in path.glob("synthetic*.*")})
        counts=groups.node_result(path/"backend.log")
        if any(counts[k] for k in ("fail","skipped","cancelled","todo")):
            raise ValueError("后端原始全量未全部通过")
        catalog,_=groups.catalog()
        actual=groups.apple_result(path/"client.log",catalog,require_local=True)
        record.update(backend=counts,clientPassed=sum(v=="passed" for v in actual.values()),skips={})
        for name,status in actual.items():
            if status=="passed": continue
            config=catalog[name]
            if status!="skipped" or config["group"] not in ("external","diagnostic"):
                raise ValueError("原始全量存在必测失败或跳过")
            key=config["key"]
            if config["group"]=="diagnostic": reason="按需诊断，不计质量通过"
            elif key=="failure-history": reason="本机历史单独验证，不计通过"
            elif key in ("screenshots","recorded-responses","multi-table","merged-table",
                         "blue-table","orange-table","orange-variants"):
                reason="原始入口跳过，另见本提交独立离线记录"
            else: raise ValueError("存在未登记的外部跳过")
            record["skips"][name]=reason
        assert_source(info)
    return make_run("native",info,worker)


def verify_model(doc,revision,golden):
    ids={c["id"]+"-"+m for c in model.build_cases(True,golden) for m in c["modes"]}
    items=doc["items"]
    stats=doc["stats"]
    if (doc["revision"]!=revision or doc["dirty"] is not False or doc["mode"]!="full"
            or doc["goldenSHA256"]!=sha(golden) or doc["kind"]!="provider-regression"
            or {i["id"] for i in items}!=ids or len(items)!=len(ids) or doc["planned"]!=len(ids)
            or stats["totalCalls"]!=len(ids) or stats["http200"]!=len(ids)
            or stats["streamTotal"]+stats["batchTotal"]!=len(ids)
            or any(i["status"]!=200 or i["issues"] for i in items)):
        raise ValueError("真实模型结果缺失、版本不符或未全量通过")
    for a,b in (("batchJsonOk","batchTotal"),("streamLineOk","streamTotal"),
                ("protectedOk","protectedTotal"),("semanticOk","semanticTotal"),
                ("nonChineseLeakFree","nonChineseTotal")):
        if type(stats[b]) is not int or not stats[b] or stats[a]!=stats[b]:
            raise ValueError(f"模型验收未达到要求 {a}")
    validators=doc["validatorSummary"]
    checked=[i for i in items if "validator" in i]
    if (validators["total"]!=len(checked) or validators["blocked"]!=0 or
             any(i["validator"] not in ("pass","warning") for i in checked)):
        raise ValueError("客户端校验器存在拦截或缺项")
    required={c["id"]+"-"+m for c in model.build_cases(True,golden)
              if c["protocol"]=="batch" and c["language"] in ("Simplified Chinese (简体中文)","English") for m in c["modes"]}
    if required!={i["id"] for i in checked}:
        raise ValueError("客户端校验器未完整执行")


def identifiers():
    data=(root()/"project.yml").read_text()
    return dict(revision=head(),version=project.setting(data,"MARKETING_VERSION"),
                build=project.setting(data,"CURRENT_PROJECT_VERSION"))


def requirements():
    items=dict(OPERATIONS)
    # The release candidate must not silently drop a backend-specific acceptance path.
    tags=git("tag","--merged","HEAD","--list","v*","--sort=-version:refname").decode().splitlines()
    if not tags or git("diff","--name-only",tags[0],"HEAD","--","backend/src","backend/functions"):
        items["services"]="按实际线上基线检查接口、鉴权、配额、反馈及回退。客户端发布不部署后端"
    return items


def review_template():
    return dict(**identifiers(),modelReport="",checks={
        key:dict(scope=value,passed=False,evidence="") for key,value in requirements().items()})


def review_evidence(checks, expected, parent):
    if set(checks)!=set(expected):
        raise ValueError("实机与专项清单和候选要求不匹配")
    hashes={}
    for key,value in checks.items():
        if value.get("passed") is not True or not value.get("evidence") or value["scope"]!=expected[key]:
            raise ValueError("待验收 "+key)
        path=parent/value["evidence"]
        if not path.is_file() or path.is_symlink() or not path.stat().st_size:
            raise ValueError("缺少凭证 "+key)
        hashes[key]=sha(path)
    return hashes


def readiness(review=None):
    ids=identifiers()
    results={}
    blockers=[]
    for stage in ("full","native","model","review","version"):
        try:
            if stage=="full":
                folder,record=validated()
                results["full"]=sha(folder/"report.json")
            elif stage=="native":
                path,status=latest("native",ids["revision"])
                if status["offline"]!=results.get("full"):
                    raise ValueError("客户端全量与离线验证不属于同一构建")
                results["native"]=sha(path/"report.json")
            elif stage in ("model","review"):
                if not review: raise ValueError("未提供真模型记录" if stage=="model" else "待实机、质量及回退核验")
                data=load(review)
                if any(data[k]!=v for k,v in ids.items()):
                    raise ValueError("候选标识有变化")
                if stage=="model":
                    samples=Path(local_config()["trusted"][str(root())]["samples"])
                    file=review.parent/data["modelReport"]
                    verify_model(load(file),ids["revision"],samples/"docs/翻译失败黄金测试集/cases.json")
                    results["model"]=sha(file)
                else:
                    results["review"]=review_evidence(data["checks"],requirements(),review.parent)
                    results["manifest"]=sha(review)
            else:
                assert_source(checked_source())
                feed=root()/"appcast.xml"
                previous=ET.parse(feed).find("./channel/item")
                if not ids["build"].isdigit() or int(ids["build"])<=int(previous.findtext(f"{{{SPARKLE_NS}}}version")):
                    raise ValueError("发版前须递增构建号，当前仍为已发布版本")
                if previous.findtext(f"{{{SPARKLE_NS}}}shortVersionString")==ids['version']:
                    raise ValueError("发布版本号还未更新")
                results["feed"]=sha(feed)
        except (KeyError, OSError, ValueError,TypeError, AttributeError,subprocess.SubprocessError,ET.ParseError) as exc:
            blockers.append({"stage":stage,"reason":str(exc)})
    info=dict(**ids,checks=results,blocking=blockers)
    info.update(status="BLOCKED" if blockers else "READY_FOR_APPROVAL",
                evidenceID=fingerprint(info) if not blockers else None)
    return info


def require_approved(report,approval):
    if report["status"]!="READY_FOR_APPROVAL" or not approval or approval!=report["evidenceID"]:
        raise ValueError("缺少本次候选的验收证据或明确发布批准")


def verify_assets(dest,version,build,interval):
    files=[f"TranslateHUD-{version}.{ext}" for ext in ("dmg","zip")]+["appcast.xml"]
    if not re.fullmatch(r"\d+\.\d+\.\d+",version):
        raise ValueError("版本无效")
    for name in files:
        if (dest/name).is_symlink() or not (dest/name).is_file() or not (dest/name).stat().st_size:
            raise ValueError("发布附件不完整")
    item=ET.parse(dest/"appcast.xml").find("./channel/item")
    enc=item.find("enclosure")
    if (item.findtext(f"{{{SPARKLE_NS}}}shortVersionString")!=version or
            item.findtext(f"{{{SPARKLE_NS}}}version")!=build or
            item.findtext(f"{{{SPARKLE_NS}}}phasedRolloutInterval")!=(str(interval) if interval else None) or
            not enc.get(f"{{{SPARKLE_NS}}}edSignature") or not enc.get("url","").endswith("/"+files[1]) or
            int(enc.get("length"))!=(dest/files[1]).stat().st_size):
        raise ValueError("更新清单、签名字段、分批间隔、包名或大小不一致")
    return {name:sha(dest/name) for name in files}


def match_package(revision, previous, version, build, dest, feed, receipts):
    """Pin the release tree to the reviewed parent. Distribution itself is always manual."""
    if git("diff","--name-only","-z",previous,revision) != b"appcast.xml\0":
        raise ValueError("公证后只允许单独提交生成的 appcast.xml，其他改动需重新验收")
    if feed.is_symlink() or feed.read_bytes() != (dest/"appcast.xml").read_bytes():
        raise ValueError("订阅和已打包的更新清单不一致")
    for path in receipts.glob("*/*.json"):
        record = load(path)
        if (record.get("revision") != previous or record.get("version") != version or
                record.get("build") != build or record.get("evidenceID") != path.parent.name or
                fingerprint(record) != path.stem or record["assets"].get("appcast.xml") != sha(feed)):
            continue
        if record["assets"] != verify_assets(dest, version, build, record["intervalSeconds"]):
            raise ValueError("成品哈希与批准记录不一致，请找回原包")
        return record
    raise ValueError("没有找到与当前源码和更新清单相符的本机成品记录")


def distribution():
    _, run = validated()
    ids = identifiers()
    if ids["revision"] != run["revision"] or run.get("pendingPackage"):
        raise ValueError("请提交最终订阅并重新执行本机完整回归")
    parents = git("show","-s","--format=%P",ids["revision"]).decode().split()
    if len(parents) != 1:
        raise ValueError("最终订阅提交必须直接基于已验收的构建提交")
    record = match_package(ids["revision"], parents[0], ids["version"], ids["build"],
                           root()/"releases",root()/"appcast.xml",state()/"packages")
    assert_source(run)
    return dict(**ids, approvedSource=parents[0], assets=record["assets"],
                intervalSeconds=record["intervalSeconds"], evidenceID=record["evidenceID"],
                status="READY_FOR_DISTRIBUTION_REVIEW", published=False)
