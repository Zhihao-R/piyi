# Builds cards.json for the sorting benchmark: looks up every title in boards.json on Chinese Wikipedia and keeps the lead paragraph as the card's text.
# Titles that don't exist, are disambiguation pages, or have too little text are dropped and listed at the end.
import json, os, sys, time, urllib.parse, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
API = "https://zh.wikipedia.org/w/api.php"

def query(titles):
    params = {"action": "query", "format": "json", "prop": "extracts|pageprops", "exintro": 1, "explaintext": 1, "exlimit": "max",
              "redirects": 1, "converttitles": 1, "variant": "zh-cn", "ppprop": "disambiguation", "titles": "|".join(titles)}
    req = urllib.request.Request(API + "?" + urllib.parse.urlencode(params), headers={"User-Agent": "PiyiSortBench/1.0 (local test set)"})
    for attempt in range(4):
        try:
            return json.load(urllib.request.urlopen(req, timeout=30))["query"]
        except Exception as e:
            time.sleep(2 * (attempt + 1)); last = e
    raise last

def main():
    spec = json.load(open(f"{HERE}/boards.json"))
    titles = [t for b in spec["boards"] for t in b["have"] + b["new"]] + spec["none"]
    found = {}
    for i in range(0, len(titles), 20):
        batch = titles[i:i + 20]
        q = query(batch)
        # asked title -> final title, following conversion and redirects
        step = {}
        for kind in ("converted", "normalized", "redirects"):
            for m in q.get(kind, []): step[m["from"]] = m["to"]
        pages = {p["title"]: p for p in q["pages"].values()}
        for t in batch:
            final = t
            for _ in range(4): final = step.get(final, final)
            p = pages.get(final)
            text = " ".join((p or {}).get("extract", "").split())
            if p and "missing" not in p and "disambiguation" not in p.get("pageprops", {}) and len(text) >= 40:
                found[t] = {"title": p["title"], "text": text}
        print(f"{min(i + 20, len(titles))}/{len(titles)}", file=sys.stderr)
        time.sleep(0.3)
    json.dump(found, open(f"{HERE}/cards.json", "w"), ensure_ascii=False, indent=1)
    missing = [t for t in titles if t not in found]
    print(f"kept {len(found)}, dropped {len(missing)}: {missing}")

main()
