"""Read only allow-listed local aggregates. Never send data or change distribution."""
import math
import re

from common import fingerprint

COUNTS={"attempts","completed","timeouts","errors","duplicateCharges","incorrectSettlements","invalidPackages"}
TIMINGS={"firstP95MS","completeP95MS","tokensPerSuccess"}
FIELDS=COUNTS|TIMINGS
CHECKS={"download","update","route","selection","screenshot","settlement"}
LIMITS={"minimumAttempts","maxErrorRateIncrease","maxTimeoutRateIncrease","maxLatencyIncrease","maxCostIncrease"}


def numeric(v):
    return type(v) in (float,int) and math.isfinite(v) and v>=0


def validate(window):
    if set(window)!={"version","build","sequence","checks","metrics","channel"} or window["channel"] not in ("app","service"):
        raise ValueError("仅接收指定渠道的脱敏汇总字段")
    if not re.fullmatch(r"\d+\.\d+\.\d+",window["version"]):
        raise ValueError("版本号无效")
    if not all(type(window[x]) is int and window[x]>0 for x in ("build","sequence")):
        raise ValueError("窗口或构建号无效")
    checks=window["checks"]
    if set(checks)!=CHECKS or any(x is not None and type(x) is not bool for x in checks.values()):
        raise ValueError("需明确报告所有线上复核状态")
    data=window["metrics"]
    if set(data)!=FIELDS or not all(type(data[k]) is int and data[k]>=0 for k in COUNTS):
        raise ValueError("不接受逐条日志、原文、截图或非法的计数")
    if data["completed"]+data["errors"]+data["timeouts"]!=data["attempts"]:
        raise ValueError("成功、错误与超时必须互斥且覆盖全部请求")
    if any(data[k] is not None and not numeric(data[k]) for k in TIMINGS):
        raise ValueError("未知用量须留空，不能填成错误的数值")
    return data


def decide(policy,window):
    if set(policy)!={"reference","candidate","limits"} or set(policy["limits"])!=LIMITS:
        raise ValueError("缺完整参考窗口、候选版本或显式阈值")
    limits=policy["limits"]
    if (any(not numeric(n) for n in limits.values()) or type(limits["minimumAttempts"]) is not int
            or limits["minimumAttempts"]<1 or max(limits["maxErrorRateIncrease"],limits["maxTimeoutRateIncrease"])>1):
        raise ValueError("阈值无效")
    a,b=validate(policy["reference"]),validate(window)
    if policy["candidate"]!={k:window[k] for k in ("version","build","channel")} or window["channel"]!=policy["reference"]["channel"]:
        raise ValueError("候选版本、构建或渠道不匹配")
    if not all(v is True for v in policy["reference"]["checks"].values()):
        raise ValueError("参考窗口未验收")
    stop,hold=[],[]
    for k in sorted(CHECKS):
        condition=window["checks"][k]
        if condition is not True: (hold if condition is None else stop).append(k)
    for k in ("duplicateCharges","incorrectSettlements","invalidPackages"):
        if b[k]: stop.append(k)
        if a[k]: hold.append("invalidReference")
    if min(a["attempts"],b["attempts"])<limits["minimumAttempts"]:
        hold.append("tooFewAttempts")
    if b["attempts"] and not b["completed"]:
        stop.append("noSuccessfulTranslations")
    if min(a["attempts"],b["attempts"])>0:
        for metric,cap in (("errors","maxErrorRateIncrease"),("timeouts","maxTimeoutRateIncrease")):
            if b[metric]/b["attempts"]-a[metric]/a["attempts"]>limits[cap]+1e-10:
                stop.append(metric)
    for k in sorted(TIMINGS):
        if not a[k] or not b[k]:
            hold.append(k)
        elif b[k]/a[k]-1>limits["maxCostIncrease" if k=="tokensPerSuccess" else "maxLatencyIncrease"]+1e-10:
            stop.append(k)
    return dict(decision="STOP" if stop else ("HOLD" if hold else "REVIEW_FOR_EXPANSION"),
                 reasons=stop+hold, policy=fingerprint(policy),window=fingerprint(window),
                 channel=window["channel"], automaticAction=False,
                 nextStep=("保留请求和账单，暂停扩大。客户端停推并准备修复版本，服务端核实基线后按预案回退。"
                           if stop else "补齐数据再评估" if hold else "等待人工决定是否扩大分发"))
