"""Compare local per-attempt measurements. Count billed retries and missing usage explicitly."""
from collections import defaultdict
import math

from baseline import timings
from common import fingerprint


def read(records):
    groups=defaultdict(list)
    for row in records:
        key=(row["sample"], row["round"], row["protocol"],row["inputID"])
        if not all(isinstance(k,str) and k for k in (key[0],key[2],key[3])) or type(key[1]) is not int or key[1]<1:
            raise ValueError("无效的配对标识")
        if type(row["attempt"]) is not int or row["attempt"]<1 or type(row["ok"]) is not bool:
            raise ValueError("无效的请求状态")
        if type(row.get("requests",1)) is not int or row.get("requests",1) < 1:
            raise ValueError("每次尝试都要记录实际请求数")
        total,first,usage=row["totalMS"],row.get("firstMS"),row.get("tokens")
        if type(total) not in (float,int) or not math.isfinite(total) or total<=0:
            raise ValueError("无效的请求耗时")
        if first is not None and (type(first) not in (float,int) or not 0<first<=total):
            raise ValueError("无效的首字耗时")
        if usage is not None and (type(usage) is not int or usage<0):
            raise ValueError("无效的 Token 用量")
        groups[key].append(row)
    if not groups:
        raise ValueError("没有实测记录")
    for group in groups.values():
        group.sort(key=lambda x:x["attempt"])
        if [r["attempt"] for r in group]!=list(range(1,len(group)+1)) or any(r["ok"] for r in group[:-1]):
            raise ValueError("尝试次序缺失、重复或已成功后重发")
    return groups


def summarize(groups):
    success,first,complete,spent,missing,attempts=0,[],[],0,0,0
    for group in groups.values():
        attempts+=len(group)
        missing+=sum(r.get("tokens") is None for r in group)
        spent+=sum(r.get("tokens") or 0 for r in group)
        if group[-1]["ok"]:
            success+=1
            # Only report the accepted attempt's first content, including time lost on prior attempts.
            if group[-1]["protocol"] != "batch" and group[-1].get("firstMS") is not None:
                first.append(sum(r["totalMS"] for r in group[:-1])+group[-1]["firstMS"])
            complete.append(sum(r["totalMS"] for r in group))
    requests = sum(row.get("requests",1) for group in groups.values() for row in group)
    return dict(cases=len(groups),attempts=attempts,requests=requests,success=success,acceptance=success/len(groups),
                firstMS=timings(first) if first else None, totalMS=timings(complete) if complete else None,
                accountedTokens=spent,unknownUsage=missing,
                tokensPerSuccess=spent/success if success and not missing else None)


def compare_group(a,b):
    result={"before":summarize(a),"after":summarize(b),"paired":{},"worse":[],
            "inputSet":fingerprint(sorted(a))}
    pairs=[k for k in sorted(a) if a[k][-1]["ok"] and b[k][-1]["ok"]]
    paired=result["paired"]
    for label,group in (("before",a),("after",b)):
        paired[label]=summarize({k:group[k] for k in pairs}) if pairs else None
    result["worse"]=[{"id":k[0],"round":k[1],"protocol":k[2]} for k in a if a[k][-1]["ok"] and not b[k][-1]["ok"]]
    result["unverified"]=[]
    result["changes"]={}
    # Non-streaming provider JSON has no first-text event. Keep it out of the
    # stream latency denominator, even if a caller passed final response times.
    visible = [k for k in pairs if k[2] != "batch"]
    result["firstTextPairs"] = len(visible)
    if not pairs:
        result["unverified"].append("noPairedSuccess")
    else:
        for field in ["firstMS","totalMS"]:
            expected = len(visible) if field == "firstMS" else len(pairs)
            if not expected:
                continue
            if field == "firstMS":
                for label,group in (("before",a),("after",b)):
                    paired[label][field]=summarize({k:group[k] for k in visible})[field]
            x,y=paired["before"][field],paired["after"][field]
            if not x or not y or x["n"]!=expected or y["n"]!=expected:
                result["unverified"].append(field)
            else:
                result["changes"][field]={key:y[key]/x[key]-1 for key in ("mean","p95")}
    x,y=result["before"]["tokensPerSuccess"],result["after"]["tokensPerSuccess"]
    if x is None or y is None or x==0:
        result["unverified"].append("tokensPerSuccess")
    else:
        result["changes"]["tokensPerSuccess"]=y/x-1
    result["status"]="REGRESSION" if result["worse"] else ("INCOMPLETE" if result["unverified"] else "MEASURED")
    return result


def compare(left,right):
    a,b=read(left),read(right)
    if a.keys()!=b.keys():
        raise ValueError("两版输入、轮次或传输协议不一致")
    result=compare_group(a,b)
    result["byProtocol"]={}
    for protocol in sorted({key[2] for key in a}):
        keys=[key for key in a if key[2]==protocol]
        group=compare_group({k:a[k] for k in keys},{k:b[k] for k in keys})
        result["byProtocol"][protocol]=group
        if group["unverified"]:
            result["unverified"].extend(protocol+"."+name for name in group["unverified"])
    if result["unverified"] and not result["worse"]:
        result["status"]="INCOMPLETE"
    return result
