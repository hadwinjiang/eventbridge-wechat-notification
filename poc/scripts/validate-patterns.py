#!/usr/bin/env python3
"""校验 event-patterns/manifest.json 中的全部规则。

本地检查（总是执行）:
  - JSON 合法、规则名唯一、文件与清单一一对应
  - pattern 长度 <= 4096（PutRule EventPattern 上限）
  - 同一 eventSource:eventName 不出现在两条规则中（否则会重复告警）

远程检查（默认执行，--offline 跳过）:
  调用 aws events test-event-pattern（只做匹配计算，不创建任何资源），对每条规则:
  - 每个 eventName / $or 分支各生成一条样例事件，必须匹配
  - 失败调用（带 errorCode）、无关 eventName、不含关键参数的 requestParameters，必须不匹配

用法: python3 -I scripts/validate-patterns.py [--offline] [--region eu-central-1]
"""

import argparse
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

POC_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PATTERN_DIR = os.path.join(POC_DIR, "event-patterns")
MAX_PATTERN_LEN = 4096


def example(cond):
    """把 pattern 子树转换成一个能匹配它的样例值。"""
    if isinstance(cond, dict):
        out = {}
        for k, v in cond.items():
            if k == "$or":
                out.update(example(v[0]))
            elif isinstance(v, list) and v and v[0] == {"exists": False}:
                continue  # 字段不存在
            else:
                out[k] = example(v)
        return out
    if isinstance(cond, list):
        first = cond[0]
        if isinstance(first, str):
            return first
        if "prefix" in first:
            return first["prefix"] + "20150331"
        if "exists" in first:
            return "x"
        if "numeric" in first:
            return first["numeric"][1]
    raise ValueError(f"不支持的条件: {cond}")


def variants(detail):
    """展开 detail：每个 eventName 值、每个 $or 分支各一个样例。"""
    out = []
    branches = detail.get("$or") or [{}]
    for br in branches:
        merged = {k: v for k, v in detail.items() if k != "$or"}
        merged.update(br)
        names = merged.get("eventName")
        for n in names if isinstance(names, list) else [None]:
            d = dict(merged)
            if n is not None:
                d["eventName"] = [n]
            rp = d.get("requestParameters")
            if isinstance(rp, dict) and "$or" in rp:
                for rb in rp["$or"]:
                    d2 = dict(d)
                    d2["requestParameters"] = rb
                    out.append(example(d2))
            else:
                out.append(example(d))
    return out


def envelope(pattern, detail):
    src = pattern.get("source")
    if src:
        source = src[0]
    else:
        source = "aws." + detail.get("eventSource", "x.amazonaws.com").split(".")[0]
    return {
        "version": "0",
        "id": "00000000-0000-0000-0000-000000000000",
        "detail-type": pattern["detail-type"][0],
        "source": source,
        "account": "123456789012",
        "time": "2026-12-08T00:00:00Z",
        "region": "eu-central-1",
        "resources": [],
        "detail": detail,
    }


def cases(pattern):
    """返回 [(描述, 事件, 期望是否匹配)]。"""
    pos = variants(pattern["detail"])
    result = [(f"+ {d.get('eventSource', pattern.get('source'))}:{d.get('eventName', '')}", envelope(pattern, d), True) for d in pos]
    base = pos[0]
    if pattern["detail"].get("errorCode") == [{"exists": False}]:
        d = dict(base, errorCode="AccessDenied")
        result.append(("- 失败调用 errorCode=AccessDenied", envelope(pattern, d), False))
    if "eventName" in base:
        d = dict(base, eventName="DescribeSomething")
        result.append(("- 无关 eventName", envelope(pattern, d), False))
    if "requestParameters" in base:
        d = dict(base, requestParameters={"dBInstanceIdentifier": "db-1", "backupRetentionPeriod": 7})
        result.append(("- 不含关键参数的 requestParameters", envelope(pattern, d), False))
    return result


def pairs(pattern):
    """返回规则覆盖的 (eventSource, eventName) 集合，用于重叠检查。"""
    out = set()
    for d in variants(pattern["detail"]):
        if "eventSource" in d:
            out.add((d["eventSource"], d["eventName"]))
    return out


def test_remote(region, pattern, event):
    r = subprocess.run(
        ["aws", "events", "test-event-pattern", "--region", region,
         "--event-pattern", json.dumps(pattern), "--event", json.dumps(event),
         "--query", "Result", "--output", "text"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip())
    return r.stdout.strip() == "True"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--offline", action="store_true")
    ap.add_argument("--region", default=os.environ.get("DEPLOY_REGION", "eu-central-1"))
    args = ap.parse_args()

    with open(os.path.join(PATTERN_DIR, "manifest.json"), encoding="utf-8") as f:
        manifest = json.load(f)["rules"]
    errors = []

    names = [r["rule"] for r in manifest]
    if len(names) != len(set(names)):
        errors.append("规则名重复")
    listed = {r["file"] for r in manifest}
    on_disk = {f"rules/{n}" for n in os.listdir(os.path.join(PATTERN_DIR, "rules")) if n.endswith(".json")}
    for f in sorted(on_disk - listed):
        errors.append(f"{f} 未登记到 manifest.json")
    for f in sorted(listed - on_disk):
        errors.append(f"manifest.json 中的 {f} 不存在")

    patterns, owner = {}, {}
    for r in manifest:
        path = os.path.join(PATTERN_DIR, r["file"])
        if not os.path.exists(path):
            continue
        with open(path, encoding="utf-8") as f:
            p = json.load(f)
        patterns[r["rule"]] = p
        size = len(json.dumps(p, separators=(",", ":")))
        if size > MAX_PATTERN_LEN:
            errors.append(f"{r['rule']}: pattern 长度 {size} > {MAX_PATTERN_LEN}")
        for pr in pairs(p):
            if pr in owner:
                errors.append(f"{pr[0]}:{pr[1]} 同时出现在 {owner[pr]} 和 {r['rule']}")
            owner[pr] = r["rule"]

    total_names = len(owner)
    print(f"规则 {len(patterns)} 条，覆盖 eventSource:eventName {total_names} 个")

    if not args.offline:
        jobs = [(rule, desc, p, ev, exp) for rule, p in patterns.items() for desc, ev, exp in cases(p)]
        with ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(lambda j: test_remote(args.region, j[2], j[3]), jobs))
        failed = 0
        for (rule, desc, _, _, exp), got in zip(jobs, results):
            if got != exp:
                failed += 1
                errors.append(f"{rule}: {desc} 期望{'匹配' if exp else '不匹配'}，实际{'匹配' if got else '不匹配'}")
        print(f"test-event-pattern 用例 {len(jobs)} 个，失败 {failed} 个")

    for e in errors:
        print(f"[FAIL] {e}")
    if errors:
        sys.exit(1)
    print("[ OK ] 全部通过")


if __name__ == "__main__":
    main()
