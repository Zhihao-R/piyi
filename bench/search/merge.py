# Folds labels into the queries: python3 bench/search/merge.py dev
# For every pool part pools/<set>-<n>.json (or pools/<set>.json) with a label file labels/<same name>, the labeled cards go into relevant
# with their grade, and every other card of that pool into irrelevant, so pool.py won't hand them out again.
import glob, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))

def main():
    which = sys.argv[1]
    path = f"{HERE}/queries/{which}.json"
    queries = json.load(open(path))
    by_id = {q["id"]: q for q in queries}
    merged = 0
    for pool_file in sorted(glob.glob(f"{HERE}/pools/{which}-*.json")) + [f"{HERE}/pools/{which}.json"]:
        label_file = f"{HERE}/labels/{os.path.basename(pool_file)}"
        if not os.path.exists(label_file): continue
        labels = json.load(open(label_file))
        for pool in json.load(open(pool_file)):
            q, got = by_id[pool["id"]], labels.get(pool["id"])
            if got is None: continue
            grades = {k: int(g) for g, keys in got.items() for k in keys}
            irrelevant = set(q.get("irrelevant", []))
            for c in pool["candidates"]:
                if c["key"] in grades: q["relevant"][c["key"]] = grades[c["key"]]
                else: irrelevant.add(c["key"])
            q["irrelevant"] = sorted(irrelevant - set(q["relevant"]))
            merged += 1
        os.rename(label_file, label_file + ".merged")
    json.dump(queries, open(path, "w"), ensure_ascii=False, indent=1)
    print(f"merged {merged} queries into {which}.json")

main()
