# Candidate pools for labeling: for each query, the cards worth looking at, so the labeler doesn't read all 938.
#   python3 bench/search/pool.py dev [run ...]
# A pool is the union of: what the app found and its rough-search top 25 (from runs/<run>.<set>.jsonl, every run given),
# the top 15 by a plain word-overlap score over all text (a second opinion that doesn't share the app's blind spots), and the query's own targets.
# Cards already labeled are left out, so after a new run only the new cards need labeling.
import json, math, os, re, sys, collections

HERE = os.path.dirname(os.path.abspath(__file__))

def library():
    cards = json.load(open(f"{HERE}/corpus.json"))
    gen = json.load(open(f"{HERE}/generated.json")) if os.path.exists(f"{HERE}/generated.json") else {}
    for c in cards:
        if "generated" not in c and c["key"] in gen: c["generated"] = gen[c["key"]]
    return {c["key"]: c for c in cards}

def terms(text):
    text = text.lower()
    out = re.findall(r"[a-z0-9]+", text)
    han = re.findall(r"[一-鿿]+", text)
    for run in han:
        out += [run[i:i + 2] for i in range(len(run) - 1)] or [run]
    return out

def full_text(c):
    g = c.get("generated") or {}
    return " ".join(filter(None, [c.get("title"), g.get("title"), g.get("caption"), g.get("detail"), " ".join(g.get("tags") or []),
                                  g.get("summary"), c.get("text"), c.get("body")]))

class BM25:
    def __init__(self, docs):
        self.docs = {k: collections.Counter(terms(t)) for k, t in docs.items()}
        self.len = {k: sum(v.values()) for k, v in self.docs.items()}
        self.avg = sum(self.len.values()) / len(self.len)
        df = collections.Counter(t for v in self.docs.values() for t in v)
        n = len(self.docs)
        self.idf = {t: math.log(1 + (n - d + 0.5) / (d + 0.5)) for t, d in df.items()}

    def top(self, query, k):
        q = set(terms(query))
        scores = {}
        for key, tf in self.docs.items():
            s = sum(self.idf.get(t, 0) * tf[t] * 2.2 / (tf[t] + 1.2 * (0.25 + 0.75 * self.len[key] / self.avg)) for t in q if t in tf)
            if s > 0: scores[key] = s
        return sorted(scores, key=scores.get, reverse=True)[:k]

def brief(c):
    g = c.get("generated") or {}
    parts = [f"[{c['kind']}{'·' + c['format'] if c.get('format') else ''}] {g.get('title') or c.get('title')}",
             f"收藏于 {c['days']} 天前"]
    if c.get("title") and c.get("title") != g.get("title"): parts.append(f"原标题：{c['title']}")
    if g.get("caption"): parts.append(f"描述：{g['caption']}")
    if g.get("detail"): parts.append(f"详细描述：{g['detail'][:220]}")
    if g.get("tags"): parts.append("标签：" + "、".join(g["tags"]))
    if g.get("summary"): parts.append("要点：" + g["summary"][:260])
    body = c.get("text") or c.get("body")
    if body and not g.get("caption"): parts.append("正文开头：" + body[:200])
    return "；".join(parts)

def main():
    which, runs = sys.argv[1], sys.argv[2:] or ["pool-local"]
    cards = library()
    bm = BM25({k: full_text(c) for k, c in cards.items()})
    queries = json.load(open(f"{HERE}/queries/{which}.json"))
    found = collections.defaultdict(list)
    for run in runs:
        path = f"{HERE}/runs/{run}.{which}.jsonl"
        if not os.path.exists(path): continue
        for line in open(path):
            r = json.loads(line)
            found[r["id"]] += r["shown"] + r["ranked"][:25]
    pools, total = [], 0
    for q in queries:
        keys = list(dict.fromkeys(q.get("targets", []) + found[q["id"]] + bm.top(q["text"], 15)))
        keys = [k for k in keys if k in cards and k not in q["relevant"] and k not in q.get("irrelevant", [])]
        total += len(keys)
        pools.append({"id": q["id"], "text": q["text"], "type": q["type"],
                      "conditions": {k: q[k] for k in ("kinds", "days", "color") if k in q},
                      "candidates": [{"key": k, "brief": brief(cards[k])} for k in keys]})
    os.makedirs(f"{HERE}/pools", exist_ok=True)
    json.dump(pools, open(f"{HERE}/pools/{which}.json", "w"), ensure_ascii=False, indent=1)
    # Split into parts of about the same number of cards, one per labeler
    parts = int(os.environ.get("PARTS", "1"))
    if parts > 1:
        chunks, size, cur = [[] for _ in range(parts)], total / parts, 0
        for p in pools:
            chunks[min(parts - 1, int(cur / size))].append(p)
            cur += len(p["candidates"])
        for i, c in enumerate(chunks):
            json.dump(c, open(f"{HERE}/pools/{which}-{i + 1}.json", "w"), ensure_ascii=False, indent=1)
    print(f"{len(pools)} queries, {total} cards to label")

if __name__ == "__main__":
    main()
