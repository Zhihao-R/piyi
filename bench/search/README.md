# 搜索测试集

用应用自己的搜索代码，在一个固定的卡片库上跑一组标好答案的搜索，给出分数和每张想要的卡丢在哪一步。改搜索、改重排问法、换判断模型之前和之后各跑一遍。计划见 `迭代计划.md`，每轮结果见 `日志.md`。

## 文件

- `corpus.json`：卡片库，938 张。示例画板 55 张，中文维基条目 883 张（其中 18 篇是全文）。`build.py` 生成。
- `generated.json`：维基卡的标题、描述、标签、要点，由应用自己的提示词写。
- `queries/dev.json`：练习集 73 题，迭代时可以看明细。`queries/holdout.json`：单独留出的 40 题，迭代的人只看总分，不看题目。
- `标注说明.md`：怎么判 2（正是要找的）、1（相关）、0（无关）。
- `runs/`：每次跑分的结果。`spend.json`：云端花费累计。`patches/`：每轮改动的代码差异。

## 怎么跑

```sh
python3 bench/search/build.py                       # 重建卡片库（一般不用）
SEARCH_BENCH=$PWD/bench/search SEARCH_STEP=understand bench/search/swifttest.sh --filter SearchBench   # 给缺标题要点的卡写上，花钱
SEARCH_BENCH=$PWD/bench/search SEARCH_MODE=local SEARCH_TAG=名字 bench/search/swifttest.sh --filter SearchBench   # 本机模式，不花钱
SEARCH_BENCH=$PWD/bench/search SEARCH_MODE=cloud SEARCH_TAG=名字 bench/search/swifttest.sh --filter SearchBench   # 云端模式，判断有缓存，重跑只为新问题花钱
python3 bench/search/report.py 名字-cloud 对比-cloud          # 练习集：分题型分数、丢失环节、变化最大的题
python3 bench/search/report.py --holdout 名字-cloud 对比-cloud  # 留出组：只看总分
```

- 长文按段落算向量，和应用里一样（第 10 轮接入）；新卡第一次要多算一会儿，之后走缓存。
- 云端花费累计到 `SEARCH_CAP`（默认 2 美元）就停。
- `swifttest.sh` 是只装了 Command Line Tools 时跑 `swift test` 用的，补上 Swift Testing 的路径。
- 卡片的收藏时间按 2026-12-07 算，「三月份」「去年」这类题换了月份跑，结果会偏。

## 结果里冒出没标过的卡

改动会让以前没出现过的卡进结果，没标过的一律按不相关算分，新版本会吃亏。`report.py` 会提示有几张。补标：

```sh
python3 bench/search/pool.py dev 名字-cloud     # 把没标过的卡列进 pools/dev.json
# 按 标注说明.md 标注，写 labels/dev.json：{"d04": {"2": [...], "1": [...]}}
python3 bench/search/merge.py dev
```

留出组的补标交给不参与迭代的人，标完删掉 `pools/holdout.json`。

## 局限

- 卡片库大半是维基条目，没有社交平台内容；图片卡只有示例画板的 30 来张。
- 标注由模型完成，没有人工复核；留出组也是模型标的，可信度比人工标注低一档。
- 只测「找出哪些卡、什么顺序」，不测回答、灵感写得好不好。
