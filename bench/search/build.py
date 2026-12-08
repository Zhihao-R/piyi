# Search benchmark, step one: assembles corpus.json, the library the benchmark searches.
#   python3 bench/search/build.py
# Three parts:
#   - the sample board (Sources/Piyi/Resources/Seed): images, quotes, documents, video, audio, web pages, already understood in Chinese;
#     web pages get their English Wikipedia text, documents their text
#   - the 883 Chinese Wikipedia leads from the sorting benchmark, as web cards
#   - LONG of those replaced by the full article, so "only said in the second half" can be tested
# Generated fields (title, description, tags, key points) for the Wikipedia cards are written later by the app's own prompts (SearchBench understand step).
# Re-running keeps what was already generated for cards whose text didn't change.
import html as ihtml, json, re, os, random, subprocess, sys, time, urllib.parse, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
SEED = f"{ROOT}/Sources/Piyi/Resources/Seed"
UA = {"User-Agent": "PiyiSearchBench/1.0 (local test set)"}
# A fixed "now" for collection dates, so time conditions mean the same on every run
NOW = 1796601600  # 2026-12-07
LONG = 30

def get(url, params):
    req = urllib.request.Request(url + "?" + urllib.parse.urlencode(params), headers=UA)
    # Wikipedia limits request rates: pace every request, and back off longer each time it says too many
    for attempt in range(6):
        time.sleep(1.5)
        try:
            return json.load(urllib.request.urlopen(req, timeout=30))
        except Exception as e:
            last = e
            time.sleep(10 * (attempt + 1))
    raise last

def wiki(lang, title, intro=False):
    params = {"action": "query", "format": "json", "prop": "extracts", "explaintext": 1, "redirects": 1, "titles": title}
    if intro: params["exintro"] = 1
    if lang == "zh": params["variant"] = "zh-cn"
    pages = get(f"https://{lang}.wikipedia.org/w/api.php", params)["query"]["pages"]
    text = next(iter(pages.values())).get("extract", "")
    # Section headings come as "== x ==": keep them as their own lines, drop blank runs
    return "\n".join(line.strip("= ").strip() for line in text.split("\n") if line.strip())

def page_text(url):
    """Title and main text of a Stanford Encyclopedia entry: tags stripped, one paragraph per line"""
    html = urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=30).read().decode()
    title = re.search(r"<title>(.*?)</title>", html, re.S).group(1).split("(")[0].strip()
    main = html[html.find('id="main-text"'):html.find('id="bibliography"')]
    paras = [ihtml.unescape(re.sub(r"<[^>]+>", "", p)).strip() for p in re.findall(r"<p>(.*?)</p>", main, re.S)]
    return title, "\n".join(" ".join(p.split()) for p in paras if p)

def file_text(path):
    ext = path.rsplit(".", 1)[-1].lower()
    if ext == "md": return open(path).read()
    if ext == "docx": return subprocess.run(["textutil", "-convert", "txt", "-stdout", path], capture_output=True, text=True).stdout
    if ext == "pdf":
        script = "import PDFKit; print(PDFDocument(url: URL(fileURLWithPath: CommandLine.arguments[1]))?.string ?? \"\")"
        return subprocess.run(["swift", "-e", script, path], capture_output=True, text=True).stdout
    return None

def seed_cards():
    cards = []
    for n, item in enumerate(json.load(open(f"{SEED}/manifest.json"))):
        u = item["understood"]["zh"]
        c = {"key": f"s{n}", "days": max(0, (NOW - item["createdAt"]) // 86400), "title": item.get("title"), "source": item.get("source"),
             "url": item.get("url"), "generated": {k: u.get(k) for k in ("title", "caption", "detail", "tags", "summary")}}
        k, f = item["kind"], item.get("file")
        if k == "image":
            c.update(kind="image", cover=f"images/{f}")
        elif k == "quote":
            c.update(kind="text", text=item["text"])
        elif k == "url" and ("youtube.com" in item["url"] or "bilibili.com" in item["url"]):
            # Subtitles aren't fetched here: the card is found by what understanding wrote about it
            c.update(kind="video", format="YouTube" if "youtube" in item["url"] else "B站")
        elif k in ("url", "link"):
            url = item["url"]
            if "wikipedia.org" in url:
                title = urllib.parse.unquote(url.rsplit("/", 1)[-1]).replace("_", " ")
                c.update(kind="web", format="维基百科", body=wiki("en", title), source=c["source"] or "en.wikipedia.org")
            else:
                title, body = page_text(url)
                c.update(kind="web", body=body, source=urllib.parse.urlparse(url).netloc)
            if f: c["cover"] = f"images/{f}"
            c["title"] = c["title"] or title
        else:
            ext = f.rsplit(".", 1)[-1].lower()
            if ext in ("jpg", "png", "gif"):
                c.update(kind="image", cover=f"files/{f}", form="animated" if ext == "gif" else "long" if "long" in f else None)
            elif ext == "mp4": c.update(kind="video", title=f.rsplit(".", 1)[0])
            elif ext == "mp3": c.update(kind="audio", title=f.rsplit(".", 1)[0])
            else:
                text = file_text(f"{SEED}/files/{f}")
                c.update(kind="document", title=f.rsplit(".", 1)[0], format=ext.upper() if ext != "md" else "Markdown", body=text)
        cards.append({k: v for k, v in c.items() if v is not None})
    return cards

def wiki_cards(old):
    pages = json.load(open(f"{ROOT}/bench/sorting/cards.json"))
    rng = random.Random(7)
    titles = sorted(pages)
    long = set(rng.sample(titles, LONG * 2))
    cards, longs = [], 0
    for t in titles:
        p = pages[t]
        c = {"key": f"w:{p['title']}", "kind": "web", "title": p["title"], "source": "zh.wikipedia.org",
             "url": "https://zh.wikipedia.org/wiki/" + urllib.parse.quote(p["title"]), "days": rng.randint(0, 540), "body": p["text"]}
        prev = old.get(c["key"])
        if t in long and longs < LONG:
            full = prev["body"] if prev and prev.get("long") else wiki("zh", p["title"])
            # Only articles long enough that the opening 600 characters leave most of it out
            if len(full) >= 6000:
                c.update(body=full[:60000], long=True)
                longs += 1
                print(f"long {longs}: {p['title']} {len(full)}", file=sys.stderr)
        if prev and prev.get("body") == c["body"] and prev.get("generated"): c["generated"] = prev["generated"]
        cards.append(c)
    return cards

def main():
    path = f"{HERE}/corpus.json"
    old = {c["key"]: c for c in json.load(open(path))} if os.path.exists(path) else {}
    cards = seed_cards() + wiki_cards(old)
    json.dump(cards, open(path, "w"), ensure_ascii=False, indent=0)
    print(f"{len(cards)} cards, {sum(1 for c in cards if c.get('long'))} long, {sum(1 for c in cards if 'generated' in c)} understood")

main()
