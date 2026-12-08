# Sorting benchmark, step two: asks cloud models the questions in tasks.json through OpenRouter and reports how often each would place a card wrongly.
#   python3 run.py --cards 150 --cap 1.0 jev deepseek/deepseek-v4.1-flash
# Every answer is saved to results.jsonl as it arrives, so a rerun only pays for what's missing. Stops sending once the spend reported by OpenRouter reaches --cap (USD).
import argparse, json, os, random, re, sys, threading, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
BASE = "https://openrouter.ai/api/v1/"
KEY = os.environ.get("OPENROUTER_API_KEY") or json.load(open(os.path.expanduser("~/Library/Application Support/Piyi/keys.json")))["OpenRouter"]
JEV = "typesafe/jev-1.13"
RESULTS = f"{HERE}/results.jsonl"
lock = threading.Lock()
spent = 0.0
thinkers = set()

def post(path, body):
    req = urllib.request.Request(BASE + path, json.dumps(body).encode(), {"Authorization": f"Bearer {KEY}", "Content-Type": "application/json", "X-Title": "Piyi"})
    last = None
    for attempt in range(3):
        try:
            return json.load(urllib.request.urlopen(req, timeout=90))
        except urllib.error.HTTPError as e:
            # A rejected request (bad parameter) won't pass on a retry: hand back the provider's message
            if e.code == 400: return json.load(e)
            last = e
            time.sleep(1 + attempt)
        except Exception as e:
            last = e
            time.sleep(1 + attempt)
    raise last

def charge(reply):
    global spent
    cost = (reply.get("usage") or {}).get("cost") or 0
    with lock: spent += cost
    return cost

def ask_jev(task):
    """One request per card with every candidate board, as the app does; gives the probability of "belongs" per board"""
    ids = [f"q{i}" for i in range(len(task["candidates"]))]
    reply = post("systemone", {"model": JEV, "state": {"新卡片": task["brief"]},
                               "questions": {i: {"type": "noul", "instructions": c["question"]} for i, c in zip(ids, task["candidates"])}})
    cost = charge(reply)
    return [{"p": reply["answers"][i]["noul"], "cost": cost / len(ids)} for i in ids]

# Wordings tried for the three-way question; a model is run with one by writing model@name
GUIDES = {
    "": "拿不准或只是沾边时选 3。",
    "strict": "判断标准：新卡片讲的东西本身必须是这个画板收的那一类，和画板里已有的卡是同一类东西（比如都是电影、都是作曲家）；只是相关、沾边、同属一个大领域都不算。画板写了收什么、不收什么的，以那句话为准。没有十足把握就不要选 1。",
}

def ask_jev3(task):
    """Jev with the same three options: placed when "belongs" is the most likely one"""
    ids = [f"q{i}" for i in range(len(task["candidates"]))]
    options = {"belongs": "属于", "not": "不属于", "unsure": "拿不准"}
    reply = post("systemone", {"model": JEV, "state": {"新卡片": task["brief"]},
                               "questions": {i: {"type": "choice", "instructions": c["question"], "criteria": options} for i, c in zip(ids, task["candidates"])}})
    cost = charge(reply)
    rows = []
    for i in ids:
        p = reply["answers"][i]["probabilities"]
        rows.append({"choice": 1 + list(options).index(max(options, key=lambda k: p.get(k, 0))), "p": p.get("belongs", 0), "cost": cost / len(ids)})
    return rows

def ask_three(model, task, candidate):
    """Belongs, doesn't, or unsure: one request per board, thinking off"""
    model, _, guide = model.partition("@")
    prompt = f"新卡片：{task['brief']}\n\n{candidate['question']}\n\n选项：\n1. 属于\n2. 不属于\n3. 拿不准\n\n{GUIDES.get(guide, '')}只输出 JSON：{{\"choice\": 选项编号}}"
    # The prompt exactly as the app sends it (Sorter.question with general: true, through GeneratedJudgment)
    if guide == "app":
        prompt = (f"新卡片：{task['brief']}\n\n{candidate['question']}\n{GUIDES['strict'].replace('不要选 1', '不要选「属于」')}\n\n选项：\n1. 属于\n2. 不属于\n3. 拿不准\n\n"
                  "只输出 JSON：{\"choice\": 选项编号, \"confidence\": 0 到 1 之间的数，表示你有多大把握}")
    body = {"model": model, "messages": [{"role": "user", "content": prompt}], "response_format": {"type": "json_object"}, "usage": {"include": True}}
    reply = post("chat/completions", body | {"reasoning": {"effort": "low"} if model in thinkers else {"enabled": False}})
    # Some models can't turn thinking off: use the lowest tier for them from then on
    if "mandatory" in str(reply.get("error", "")):
        thinkers.add(model)
        reply = post("chat/completions", body | {"reasoning": {"effort": "low"}})
    if "error" in reply: raise RuntimeError(reply["error"].get("message"))
    text = reply["choices"][0]["message"]["content"] or ""
    found = re.search(r'"choice"\s*:\s*"?(\d)', text)
    return {"choice": int(found.group(1)) if found else 0, "cost": charge(reply)}

def sample(tasks, count):
    """Two thirds cards that belong somewhere, one third that belong nowhere; the same cards every run"""
    rng = random.Random(7)
    homed = [t for t in tasks if t["belongs"]]
    stray = [t for t in tasks if not t["belongs"]]
    return rng.sample(homed, min(len(homed), count * 2 // 3)) + rng.sample(stray, min(len(stray), count - count * 2 // 3))

def load():
    done = {}
    if os.path.exists(RESULTS):
        for line in open(RESULTS):
            r = json.loads(line)
            done[(r["model"], r["card"], r["board"])] = r
    return done

def save(rows):
    with lock, open(RESULTS, "a") as f:
        for r in rows: f.write(json.dumps(r, ensure_ascii=False) + "\n")

def run(model, tasks, done, cap):
    def one(task):
        missing = [c for c in task["candidates"] if (model, task["card"], c["board"]) not in done]
        if not missing or spent >= cap: return
        try:
            if model in ("jev", "jev3"):
                answers = (ask_jev if model == "jev" else ask_jev3)(task)
                save([{"model": model, "card": task["card"], "board": c["board"], "label": c["label"], **a} for c, a in zip(task["candidates"], answers)])
            else:
                for c in missing:
                    if spent >= cap: return
                    save([{"model": model, "card": task["card"], "board": c["board"], "label": c["label"], **ask_three(model, task, c)}])
        except Exception as e:
            print(f"  {model} {task['card']}: {e}", file=sys.stderr)
    with ThreadPoolExecutor(8) as pool: list(pool.map(one, tasks))

def report(models, tasks, done):
    owed = sum(len(t["belongs"]) for t in tasks)
    print(f"\n{len(tasks)} 张卡，应放 {owed} 处")
    print(f"{'模型':34}{'判了':>6}{'放进':>6}{'错放':>6}{'错放率':>8}{'放入率':>8}{'花费$':>8}")
    for model in models:
        rows = [done[k] for t in tasks for c in t["candidates"] if (k := (model, t["card"], c["board"])) in done]
        lines = [0.5, 0.7, 0.85, 0.9, 0.95] if model == "jev" else [None]
        for line in lines:
            placed = [r for r in rows if (r["p"] >= line if line else r["choice"] == 1)]
            if not rows: continue
            right = sum(r["label"] == "yes" for r in placed)
            wrong = sum(r["label"] == "no" for r in placed)
            name = f"{model} ≥{line}" if line else model
            print(f"{name:36}{len(rows):>6}{len(placed):>6}{wrong:>6}{wrong / max(1, wrong + right):>8.1%}{right / max(1, owed):>8.1%}{sum(r['cost'] for r in rows):>8.3f}")

def main():
    global spent
    p = argparse.ArgumentParser()
    p.add_argument("models", nargs="*")
    p.add_argument("--cards", type=int, default=150)
    p.add_argument("--cap", type=float, default=1.0)
    p.add_argument("--report", action="store_true", help="only print the table from saved answers")
    a = p.parse_args()
    tasks = sample(json.load(open(f"{HERE}/tasks.json")), a.cards)
    done = load()
    spent = sum(r["cost"] for r in done.values())
    models = a.models or sorted({k[0] for k in done})
    if not a.report:
        for model in models:
            run(model, tasks, done, a.cap)
            done = load()
            print(f"{model}: 累计花费 ${spent:.3f}", file=sys.stderr)
    report(models, tasks, done)

main()
