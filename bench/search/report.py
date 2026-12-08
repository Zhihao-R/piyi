# Scores runs against the labels.
#   python3 bench/search/report.py <run> [<baseline>]            development set: per type, where wanted cards were lost, which queries changed
#   python3 bench/search/report.py --holdout <run> [<baseline>]  held-out set: totals only, never per query
# <run> is the name in runs/, e.g. base-local, r1-cloud.
import collections, json, math, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
TOP = 8
NOW_DAYS = 0

def load(run, which):
    path = f"{HERE}/runs/{run}.{which}.jsonl"
    return {r["id"]: r for r in map(json.loads, open(path))} if os.path.exists(path) else None

def cards():
    c = {x["key"]: x for x in json.load(open(f"{HERE}/corpus.json"))}
    return c

def ndcg(shown, rel):
    gains = [rel.get(k, 0) for k in shown[:TOP]]
    dcg = sum((2 ** g - 1) / math.log2(i + 2) for i, g in enumerate(gains))
    ideal = sorted(rel.values(), reverse=True)[:TOP]
    idcg = sum((2 ** g - 1) / math.log2(i + 2) for i, g in enumerate(ideal))
    return dcg / idcg if idcg else None

def score(q, r):
    """Per-query numbers. For queries with nothing to find, only how much was shown"""
    rel = {k: g for k, g in q["relevant"].items() if g > 0}
    shown = r["shown"] if r else []
    labeled = set(rel) | set(q.get("irrelevant", []))
    s = {"shown": len(shown), "unlabeled": [k for k in shown[:24] if k not in labeled],
         "noise": sum(1 for k in shown[:24] if k in labeled and k not in rel) / len(shown[:24]) if shown else 0.0}
    if not rel: return s
    s["ndcg"] = ndcg(shown, rel)
    s["recall"] = len([k for k in shown[:TOP] if k in rel]) / min(len(rel), TOP)
    s["first"] = 1.0 if shown and shown[0] in rel else 0.0
    return s

def lost(q, r, corpus):
    """Where wanted cards (grade 2) missing from the first eight were lost. Only as many as the first eight had room for:
    a query with twenty wanted cards and eight of them shown has lost nothing"""
    out = collections.Counter()
    if not r: return out
    wanted = [k for k, g in q["relevant"].items() if g == 2]
    room = min(len(wanted), TOP) - sum(1 for k in r["shown"][:TOP] if k in wanted)
    order = {k: i for i, k in enumerate(r["shown"] + r["ranked"])}
    missing = sorted((k for k in wanted if k not in r["shown"][:TOP]), key=lambda k: order.get(k, 10_000))[:max(room, 0)]
    for k in missing:
        c = corpus[k]
        if r.get("kinds") and c["kind"] not in r["kinds"] or r.get("days") is not None and c["days"] > r["days"]: out["条件过滤掉"] += 1
        elif q["type"] in ("describe", "short", "visual", "deep", "english", "condition") and r["intent"] not in ("find",): out["意图判错"] += 1
        elif k in r["shown"]: out["排得太靠后"] += 1
        elif k in r["candidates"]: out["进了候选没留下"] += 1
        elif k in r["ranked"]: out["粗排排名太低"] += 1
        else: out["没捞到"] += 1
    return out

def mean(xs):
    xs = [x for x in xs if x is not None]
    return sum(xs) / len(xs) if xs else float("nan")

def table(queries, runs, names):
    """Per type: nDCG@8, recall@8, first right, noise; and shown count for queries with nothing to find"""
    types = list(dict.fromkeys(q["type"] for q in queries)) + ["全部"]
    rows = []
    for t in types:
        qs = [q for q in queries if t == "全部" or q["type"] == t]
        row = [t, str(len(qs))]
        for run in runs:
            ss = [score(q, run.get(q["id"])) for q in qs]
            if t == "none":
                row.append(f"平均出 {mean([s['shown'] for s in ss]):.1f} 张")
            else:
                row.append(f"{mean([s.get('ndcg') for s in ss]):.3f} / {mean([s.get('recall') for s in ss]):.2f} / {mean([s.get('first') for s in ss]):.2f} / {mean([s['noise'] for s in ss if 'ndcg' in s]):.2f}")
        rows.append(row)
    head = ["题型", "题数"] + [f"{n}：排序分 / 前8找全 / 首张对 / 噪音" for n in names]
    widths = [max(len(str(r[i])) for r in rows + [head]) for i in range(len(head))]
    for r in [head] + rows: print("  ".join(str(x).ljust(w) for x, w in zip(r, widths)))

def main():
    args = sys.argv[1:]
    holdout = args and args[0] == "--holdout"
    if holdout: args = args[1:]
    which = "holdout" if holdout else "dev"
    queries = json.load(open(f"{HERE}/queries/{which}.json"))
    runs = [load(a, which) for a in args]
    if any(r is None for r in runs): sys.exit(f"missing run: {args}")
    table(queries, runs, args)
    if holdout: return

    corpus = cards()
    print("\n丢失环节（「正是要找的」卡不在前 8 张）：")
    for name, run in zip(args, runs):
        total = collections.Counter()
        for q in queries: total += lost(q, run.get(q["id"]), corpus)
        print(f"  {name}: " + "，".join(f"{k} {v}" for k, v in total.most_common()))
    unl = {q["id"]: score(q, runs[0].get(q["id"]))["unlabeled"] for q in queries}
    n = sum(len(v) for v in unl.values())
    if n: print(f"\n{args[0]} 结果里有 {n} 张未标注的卡（pool.py 会把它们放进下一次标注）")
    if len(runs) == 2:
        print("\n变化最大的题（排序分）：")
        diffs = []
        for q in queries:
            a, b = score(q, runs[0].get(q["id"])), score(q, runs[1].get(q["id"]))
            if a.get("ndcg") is not None and b.get("ndcg") is not None and abs(a["ndcg"] - b["ndcg"]) > 0.05:
                diffs.append((a["ndcg"] - b["ndcg"], q))
            elif q["type"] == "none" and a["shown"] != b["shown"]:
                print(f"  {q['id']} {q['text']}：出 {b['shown']} → {a['shown']} 张")
        for d, q in sorted(diffs, key=lambda x: x[0]):
            print(f"  {d:+.2f} {q['id']} [{q['type']}] {q['text']}")

if __name__ == "__main__":
    main()
