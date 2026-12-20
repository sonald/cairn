#!/usr/bin/env python3
"""Recompute Journey evidence and paired measurements offline, without a provider."""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
import math
from pathlib import Path
import random
from statistics import mean, median

ROOT = Path(__file__).resolve().parents[1]


def source(root, path):
    if not isinstance(path, str) or set(path.split("/")) & {"", ".", ".."}:
        raise ValueError(f"invalid project-relative path: {path}")
    file = (root / path).resolve()
    file.relative_to(root.resolve())
    raw = file.read_bytes()
    # Swift LineTable uses LF byte offsets. The final LF is not a blank line.
    return raw.count(b"\n") + int(bool(raw) and not raw.endswith(b"\n")), hashlib.sha256(raw).digest()


def reference(location):
    path, span = location.rsplit(":", 1)
    first, _, last = span.partition("-")
    return path, int(first), int(last or first)


def load_gold(gold, projects):
    tasks = {}
    for file in sorted(gold.glob("*.json")):
        root = projects / file.stem
        for task in json.loads(file.read_text()):
            uid, facts = task["id"], task["facts"]
            if uid in tasks or not facts or not task["question"].strip() or not task["forbidden"]:
                raise ValueError(f"{uid}: duplicate id or incomplete gold")
            for fact in facts:
                if not fact["claim"].strip() or not fact["any"]:
                    raise ValueError(f"{uid}: incomplete fact")
                for span in fact["any"]:
                    path, start, end = reference(span)
                    if not 1 <= start <= end <= source(root, path)[0]:
                        raise ValueError(f"{uid}: invalid range {span}")
            for left, right, kind in task["links"]:
                if not (0 <= left < len(facts) and 0 <= right < len(facts) and left != right and kind):
                    raise ValueError(f"{uid}: invalid link")
            tasks[uid] = dict(task, project=file.stem)
    if not tasks:
        raise ValueError(f"No gold files in {gold}")
    return tasks


def evidence(route, task, root):
    """Reject a stale route as a whole, as the live panel would."""
    if route["question"] != task["question"] or not 1 <= len(route["steps"]) <= 24:
        raise ValueError("question mismatch or invalid step count")
    lines, matched, contained = [], [], set()
    sources = {}
    for step in route["steps"]:
        path, a, b = step["path"], step["startLine"], step["endLine"]
        if path not in sources:
            count, digest = source(root, path)
            if route["contentIDs"][path] != {"algorithm": 1, "bytes": list(digest)}:
                raise ValueError(f"SHA-256 mismatch: {path}")
            sources[path] = count
        if type(a) is not int or type(b) is not int or not 1 <= a <= b <= sources[path]:
            raise ValueError(f"invalid citation: {path}:{a}-{b}")
        if not all(step[key].strip() for key in ("title", "explanation", "connection")):
            raise ValueError("empty step text")
        lines.append(b - a + 1)
        hits = set()
        for i, fact in enumerate(task["facts"]):
            for file, start, end in map(reference, fact["any"]):
                if file == path and max(a, start) <= min(b, end):
                    hits.add(i)
                    if a <= start and b >= end:
                        contained.add(i)
        matched.append(sorted(hits))
    found = set().union(*matched)
    links = task["links"]
    return {
        "lines": lines, "stepFacts": matched,
        "missed": sorted(set(range(len(task["facts"]))) - found),
        "coverage": len(found) / len(task["facts"]),
        "contained": len(contained) / len(task["facts"]),
        "endpoints": mean(a in found and b in found for a, b, _ in links) if links else None,
        "unmatched": matched.count([]) / len(matched),
    }


def prefetch_metrics(route, task, locations):
    """Diagnostic only. A partial line overlap cannot authorize a full citation."""
    pool = [reference(loc) for loc in locations]

    def intersects(span):
        path, start, end = span
        return any(p == path and a <= end and start <= b for p, a, b in pool)

    cited = [(step["path"], step["startLine"], step["endLine"]) for step in route["steps"]]
    return {
        "prefetchCount": len(pool),
        "prefetchGold": mean(any(intersects(reference(loc)) for loc in fact["any"]) for fact in task["facts"]),
        "prefetchOverlap": mean(intersects(step) for step in cited),
        "prefetchFull": mean(any(p == path and a <= start and end <= b for p, a, b in pool)
                             for path, start, end in cited),
    }


def quantile(values, fraction):
    if not values:
        return None
    ordered = sorted(values)
    i = (len(ordered) - 1) * fraction
    lo = int(i)
    return ordered[lo] + (ordered[math.ceil(i)] - ordered[lo]) * (i - lo)


def interval(by_question, statistic=mean):
    """Cluster bootstrap. All repeats of a question travel together."""
    values = [by_question[key] for key in sorted(by_question)]
    if not values:
        return {"estimate": None, "questions": 0, "ci95": None}
    ci = None
    if len(values) >= 2:
        rng = random.Random(931)
        samples = [statistic(rng.choices(values, k=len(values))) for _ in range(2000)]
        ci = [quantile(samples, q) for q in (0.025, 0.975)]
    return {"estimate": statistic(values), "questions": len(values), "ci95": ci}


def blind_scores(judgment, n, task, conclusion=False):
    steps, claims, violations = (judgment[k] for k in ("steps", "facts", "violations"))
    if not (len(steps) == n and len(claims) == len(task["facts"])
            and all(type(i) is int and 0 <= i < len(task["forbidden"]) for i in violations)
            and all(type(b) is bool for b in claims + [judgment["severe"]])
            and all(type(step[key]) is bool for step in steps for key in ("supported", "relevant", "link"))):
        raise ValueError("judge dimensions, flags or violation indexes")
    if conclusion and not (type(judgment.get("conclusionSupported")) is bool
                           and isinstance(judgment.get("conclusionReason"), str)
                           and judgment["conclusionReason"].strip()):
        raise ValueError("missing or invalid conclusion verdict")
    return {
        **({"conclusionSupported": judgment["conclusionSupported"],
            "conclusionReason": judgment["conclusionReason"]} if conclusion else {}),
        "support": mean(step["supported"] for step in steps),
        "relevance": mean(step["relevant"] for step in steps),
        "link": mean(step["link"] for step in steps[:-1]) if n > 1 else None,
        "facts": mean(claims), "violations": violations, "severe": judgment["severe"],
    }


COSTS = ["seconds", "tools", "rounds", "inputTokens", "outputBytes", "prefetchSeconds", "jevSeconds", "candidates"]
PROXIES = ["coverage", "contained", "endpoints", "unmatched"]
SEMANTIC = ["support", "relevance", "link", "facts", "severe"]
DIAGNOSTIC = ["prefetchCount", "prefetchGold", "prefetchOverlap", "prefetchFull"]
STAGES = ["planSeconds", "extraReads", "checkedClaims", "weakClaims", "decisionSeconds", "revised", "planFallback"]
FAST_PLAN = ["planLocal", "plannedTerms", "patchSteps", "repairFallback"]
RECOVERY = ["retries", "recovered", "evidenceReads"]
CONCLUSION = ["conclusionReads", "conclusionChecks"]
FLAGS = {"revised", "planFallback", "planLocal", "repairFallback", "recovered"}
BAD_DATA = (ValueError, TypeError, KeyError, AttributeError, OSError)


def score(folder, task, projects, conclusion=False):
    row = {"ok": False, "judged": False, "status": "missing"}
    result = folder / "result.json"
    if not result.exists():
        return row
    try:
        raw = json.loads(result.read_text())
        for key in COSTS:
            value = raw.get(key)
            if value is not None:
                if type(value) not in (int, float) or not math.isfinite(value) or value < 0:
                    raise ValueError(f"invalid {key}")
                row[key] = value
        for key in ("planFailure", "firstFailure"):
            if raw.get(key) is not None:
                if not isinstance(raw[key], str):
                    raise ValueError(f"invalid {key}")
                row[key] = raw[key]
        for key in STAGES + FAST_PLAN + RECOVERY + CONCLUSION:
            value = raw.get(key)
            if value is None:
                continue
            if key in FLAGS:
                valid = type(value) is bool
            elif key.endswith("Seconds"):
                valid = type(value) in (int, float) and math.isfinite(value) and value >= 0
            else:
                valid = type(value) is int and value >= 0
            if not valid:
                raise ValueError(f"invalid {key}")
            row[key] = value
        if "checkedClaims" in row and row.get("weakClaims", 0) > row["checkedClaims"]:
            raise ValueError("weak claims exceed checked claims")
        if raw["status"] != "ok":
            row.update(status=raw["status"], error=raw.get("error"))
            return row
        if row["seconds"] <= 0:
            raise ValueError("invalid duration")
        metrics = evidence(raw["route"], task, projects / task["project"])
        if raw.get("arm") in ("B", "C", "D", "E", "F", "G", "H", "I") and "prefetched" in raw:
            metrics.update(prefetch_metrics(raw["route"], task, raw["prefetched"]))
    except BAD_DATA as error:
        row.update(status="invalid", error=str(error))
        return row
    row.update(metrics, ok=True, status="ok")
    judge = folder / "judge.json"
    if judge.exists():
        try:
            row.update(blind_scores(json.loads(judge.read_text()), len(metrics["lines"]), task, conclusion), judged=True)
        except BAD_DATA as error:
            row.update(judgeError=str(error))
    return row


def recovery_counts(rows):
    # Include unsuccessful attempts. A missing diagnostic is not a negative.
    first = [r for r in rows if "firstFailure" in r]
    failures = [r for r in first if r["firstFailure"]]
    recoveries = [r for r in failures if "recovered" in r]
    retries = [r["retries"] for r in rows if "retries" in r]
    return {
        "firstReported": len(first), "firstFailures": len(failures),
        "firstReasons": dict(Counter(r["firstFailure"] for r in failures)),
        "retryReported": len(retries), "retried": sum(n > 0 for n in retries),
        "retries": sum(retries),
        "recoveryReported": len(recoveries),
        "recovered": sum(r["recovered"] and r["ok"] for r in recoveries),
        "finalFailures": sum(not r["ok"] for r in rows),
    }


def summarize(rows):
    valid = [r for r in rows if r["ok"]]
    values = lambda k: [r[k] for r in valid if r.get(k) is not None]
    optional = STAGES + FAST_PLAN + ["evidenceReads", "conclusionSupported"] + CONCLUSION
    metrics = COSTS + PROXIES + SEMANTIC + DIAGNOSTIC + [key for key in optional if values(key)]
    times = values("seconds")
    lines = [size for r in valid for size in r["lines"]]
    return {
        **({"recovery": recovery_counts(rows)}
           if any("firstFailure" in r or "retries" in r or "recovered" in r for r in rows) else {}),
        **({"planFailures": dict(Counter(r["planFailure"] for r in rows if r.get("planFailure")))}
           if any("planFailure" in r for r in rows) else {}),
        "planned": len(rows), "ok": len(valid), "judged": sum(r["judged"] for r in rows),
        "statuses": dict(Counter(r["status"] for r in rows)),
        "eligible": {k: len(values(k)) for k in metrics},
        "mean": {k: mean(values(k)) if values(k) else None for k in metrics},
        "p50": quantile(times, 0.5), "p90": quantile(times, 0.9),
        "coverageAll": mean(r.get("coverage", 0) for r in rows),
        "steps": len(lines), "linesP90": quantile(lines, 0.9),
        "over25": sum(v > 25 for v in lines),
        "violations": sum(bool(r.get("violations")) for r in rows),
        "severe": sum(r.get("severe", False) for r in rows),
        "allMeasuredSeconds": sum(r.get("seconds", 0) for r in rows),
    }


def compare(before, after):
    # Repetition i is paired only with repetition i, never the next successful run.
    diffs = defaultdict(lambda: defaultdict(list))
    for key, a in before.items():
        b = after[key]
        question, _ = key
        diffs["completion"][question].append(b["ok"] - a["ok"])
        diffs["coverageAll"][question].append(b.get("coverage", 0) - a.get("coverage", 0))
        if a["ok"] and b["ok"]:
            diffs["timeSaved"][question].append(1 - b["seconds"] / a["seconds"])
            for name in COSTS + PROXIES + SEMANTIC + ["conclusionSupported"]:
                if a.get(name) is not None and b.get(name) is not None:
                    diffs[name][question].append(b[name] - a[name])
    outcome = {}
    for name, grouped in diffs.items():
        statistic = median if name in ("timeSaved", "seconds") else mean
        item = interval({key: statistic(v) for key, v in grouped.items()}, statistic)
        item["pairs"] = sum(map(len, grouped.values()))
        outcome[name] = item
    return outcome


def report(tasks, arms, repeats, projects, runs):
    grouped = {arm: {(uid, rep): score(runs / arm / uid / str(rep), task, projects, "I" in arms)
                     for uid, task in tasks.items() for rep in range(1, repeats + 1)} for arm in arms}
    projects_used = sorted({t["project"] for t in tasks.values()})
    return {
        "questions": len(tasks), "repeats": repeats,
        "arms": {k: summarize(list(rows.values())) for k, rows in grouped.items()},
        "projects": {project: {arm: summarize([r for (uid, _), r in rows.items()
                                               if tasks[uid]["project"] == project])
                               for arm, rows in grouped.items()} for project in projects_used},
        "paired": {a + "→" + b: compare(grouped[a], grouped[b]) for i, a in enumerate(arms) for b in arms[i+1:]},
        "runs": [dict(r, id=uid, repeat=rep, arm=arm, project=tasks[uid]["project"])
                 for arm, rows in grouped.items() for (uid, rep), r in rows.items()],
    }


def show(value, percent=False):
    if value is None:
        return "—"
    return f"{value:.1%}" if percent else f"{value:.2f}"


def markdown(data):
    out = ["# Code Journey 对照评估", "",
           f"共 {data['questions']} 题，每题每组计划 {data['repeats']} 次。缺失、超时、失败及本地复核未通过均计入计划数。其余分母见表和 JSON 的 eligible。",
           "", "## 完成率、耗时与用量", "",
           "|组别|成功 / 计划|P50 秒|P90 秒|工具次数|模型轮次|输入 token|输出字节|预取秒|Jev 秒|",
           "|---|---|---|---|---|---|---|---|---|---|"]
    for arm, s in data["arms"].items():
        values = [s["p50"], s["p90"]] + [s["mean"][k] for k in COSTS[1:-1]]
        out.append(f"|{arm}|{s['ok']} / {s['planned']}|" + "|".join(map(show, values)) + "|")
    out.extend(["", "耗时和用量仅统计本地复核通过且有该值的运行。除分位数外均为平均值，输入 token 含各轮历史，输出字节仅计工具调用参数，不代表完整生成量或账单。", "",
                "## 对照参考行的机械指标", "",
                "|组别|证据命中（全计划）|命中（成功）|完整包含|关系两端命中|未命中步占比|引用行数 P90|超 25 行 / 步数|",
                "|---|---|---|---|---|---|---|---|"])
    for arm, s in data["arms"].items():
        metrics = [s["coverageAll"]] + [s["mean"][k] for k in PROXIES]
        out.append(f"|{arm}|" + "|".join(show(x, True) for x in metrics)
                   + f"|{show(s['linesP90'])}|{s['over25']} / {s['steps']}|")
    out.extend(["", "核对相对路径、行号和整文件 SHA-256。单步与任一备选关键行区间相交算命中，覆盖整个备选区间算完整包含。全计划命中按失败为零计，其余以成功结果为准。关系两端命中不保证推理成立，未命中步也可能是有用补充。", "",
                "## 独立语义审查", "",
                "|组别|已评 / 成功|解释有依据|相关步骤|衔接成立|事实覆盖|命中禁断言次数（运行）|严重错误（运行）|",
                "|---|---|---|---|---|---|---|---|"])
    for arm, s in data["arms"].items():
        flags = f"{s['violations']}|{s['severe']}" if s["judged"] else "—|—"
        out.append(f"|{arm}|{s['judged']} / {s['ok']}|"
                   + "|".join(show(s["mean"][k], True) for k in SEMANTIC[:-1]) + f"|{flags}|")
    out.extend(["", "只纳入存在且格式有效的 judge.json。逐条路线先算步骤或事实比例，再算平均。衔接不含最后一步，单步路线无该项。模型判断仍需抽检。", ""])
    if "I" in data["arms"]:
        out.extend(["## 路线总结", "",
                    "|组别|已评 / 成功|总结有据|平均总结补读数|平均总结核验数|",
                    "|---|---|---|---|---|"])
        for arm, summary in data["arms"].items():
            n = summary["eligible"].get("conclusionSupported", 0)
            metrics = [show(summary["mean"].get("conclusionSupported"), True)]
            metrics.extend(show(summary["mean"].get(k)) for k in CONCLUSION)
            out.append(f"|{arm}|{n} / {summary['ok']}|" + "|".join(metrics) + "|")
        out.extend(["", "用整条路线引用的源码独立核对最后一步的总结，包括排他断言、异常和反例。"
                    "补读与核验仅统计成功且上报该项的运行，缺失不计为零。", ""])
    if "H" in data["arms"]:
        out.extend(["## 首轮与恢复", "",
                    "|组别|首轮失败 / 已报首轮|重试运行 / 已报重试|重试次数|恢复成功 / 已报恢复的首轮失败|最终未成功 / 计划|平均补证段数|",
                    "|---|---|---|---|---|---|---|"])
        for arm, summary in data["arms"].items():
            c = summary.get("recovery")
            counts = ([f"{c['firstFailures']} / {c['firstReported']}",
                       f"{c['retried']} / {c['retryReported']}", str(c["retries"]) if c["retryReported"] else "—",
                       f"{c['recovered']} / {c['recoveryReported']}"] if c else ["—"] * 4)
            out.append(f"|{arm}|" + "|".join(counts)
                       + f"|{summary['planned'] - summary['ok']} / {summary['planned']}|"
                       + show(summary["mean"].get("evidenceReads")) + "|")
        out.extend(["", "首轮与重试统计包括最终失败的运行。恢复须通过本地复核。最终未成功含缺失、超时和本地复核失败。"
                    "补证段数按成功且已报样本平均。配对使用含重试的完整耗时，每个计划单元只计一次。", ""])
    if {"D", "E", "F", "G", "H", "I"} & data["arms"].keys():
        out.extend(["## 检索与修订诊断", "",
                    "|组别|规划秒|补读段数|核验断言数|证据弱的断言数|决策秒|修订率|规划回退率|",
                    "|---|---|---|---|---|---|---|---|"])
        for arm, summary in data["arms"].items():
            if arm in ("D", "E", "F", "G", "H", "I"):
                values = [show(summary["mean"].get(k), k in FLAGS) for k in STAGES]
                out.append(f"|{arm}|" + "|".join(values) + "|")
        if {"F", "G", "H", "I"} & data["arms"].keys():
            out.extend(["", "|组别|本地规划率|规划词数|补丁步数|修订回退率|",
                        "|---|---|---|---|---|"])
            for arm, summary in data["arms"].items():
                if arm in ("D", "F", "G", "H", "I"):
                    values = [show(summary["mean"].get(k), k in FLAGS) for k in FAST_PLAN]
                    out.append(f"|{arm}|" + "|".join(values) + "|")
            if "I" in data["arms"]:
                description = "D 为 V1.2 默认规划，H 为 V1.4 恢复与补证，I 为 V1.5 总结核验。"
            elif "H" in data["arms"]:
                description = "D 为 V1.2 默认规划，F 为 V1.3 快速规划，H 在快速规划上加入恢复与补证。"
            else:
                description = "A 为同期原版，D 使用 V1.2 检索规划，F 使用 V1.3 快速规划，G 在 F 上加入选择性核验。"
        else:
            description = "A 为同期原版，D 加入检索规划、并行召回和补读，E 在 D 上加入断言核验与至多一次修订。"
        out.extend(["", description + "按成功且上报该项的运行取均值，未上报不作零处理。决策分数不参与盲评。", ""])
    if any(s["eligible"]["prefetchCount"] for s in data["arms"].values()):
        out.extend(["## 预读诊断", "",
                    "|组别|样本|平均预读段数|参考事实行命中|与最终步骤相交|完整覆盖最终步骤|",
                    "|---|---|---|---|---|---|"])
        for arm, summary in data["arms"].items():
            count = summary["eligible"]["prefetchCount"]
            if count:
                values = [show(summary["mean"][k], i > 0) for i, k in enumerate(DIAGNOSTIC)]
                out.append(f"|{arm}|{count}|" + "|".join(values) + "|")
        out.extend(["", "探索性诊断。完整覆盖指单个预读片段包含该步全部引用行，先在路线内计算比例再取平均。该指标不参与盲评。", ""])
    out.extend(["## 同题配对", "",
                "|对照|指标|配对运行数|问题数|估计|95% 区间|",
                "|---|---|---|---|---|---|"])
    labels = {"timeSaved": "相对节时", "seconds": "耗时差（秒）", "completion": "完成率差",
              "coverageAll": "全计划命中差", "coverage": "命中差", "support": "解释有依据差",
              "relevance": "相关步骤差", "facts": "事实覆盖差", "link": "衔接成立差", "severe": "严重错误率差"}
    if "I" in data["arms"]:
        labels["conclusionSupported"] = "总结有据差"
    for pair, result in data["paired"].items():
        for key, label in labels.items():
            item = result.get(key, {})
            bounds = item.get("ci95")
            ci = " 至 ".join(show(v, key != "seconds") for v in bounds) if bounds else "—"
            out.append(f"|{pair}|{label}|{item.get('pairs', 0)}|{item.get('questions', 0)}|"
                       + show(item.get("estimate"), key != "seconds") + f"|{ci}|")
    out.extend(["", "按题号和重复序号配对。相对节时为 1 − 后组耗时 / 前组耗时，正值表示更快。其余为后组减前组，比例之差用百分比显示。耗时及节时在题内和题间均取中位数，其他差值均取平均。除完成率和全计划命中外，仅纳入两边都成功且指标齐全的配对。", "",
                "按题有放回重采样 2,000 次，种子 931，取 2.5% 与 97.5% 分位数。少于两题不报区间。重复运行不增加独立问题数。区间未涵盖服务时段、项目选择和审查偏差。", "",
                "## 失败与缺失", ""])
    for arm, s in data["arms"].items():
        out.append(f"- {arm}　" + "，".join(f"{status} {n}" for status, n in s["statuses"].items()))
        if s.get("planFailures"):
            out.append("  - 规划失败原因（含回退后成功）　" +
                       "，".join(f"{reason} {n}" for reason, n in s["planFailures"].items()))
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--projects", type=Path, required=True)
    parser.add_argument("--gold", type=Path, default=ROOT / "goldset/journey")
    parser.add_argument("--runs", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--arms", default="A,B,C")
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    tasks = load_gold(args.gold, args.projects)
    print(f"Verified {len(tasks)} gold questions")
    if args.check_only:
        return
    arms = args.arms.split(",")
    if (not args.runs or not args.runs.is_dir() or args.repeats < 1
            or len(arms) != len(set(arms)) or not set(arms) <= {"A", "B", "C", "D", "E", "F", "G", "H", "I"}):
        parser.error("Provide --runs DIR, distinct arms from A,B,C,D,E,F,G,H,I and a positive repeat count")
    data = report(tasks, arms, args.repeats, args.projects, args.runs)
    directory = args.output or args.runs
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "summary.json").write_text(json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + "\n")
    (directory / "summary.md").write_text(markdown(data))
    print(directory / "summary.md")


if __name__ == "__main__":
    main()
