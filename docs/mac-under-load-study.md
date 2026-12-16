# I switched the order of two Swift runs. The result flipped.

On a Mac mini M4 with 16 GB of memory, I wanted to know whether a local model generating code made the compiler slower. The first pair looked like a win for the model. Swift took **4.244 seconds** while Gemma was idle and **3.887 seconds** while it was generating tokens.

Then I reversed the order. The run with generation took **4.075 seconds** and the idle run took **3.577 seconds**.

One pair suggested that generating tokens made Swift faster. The next suggested the opposite. Both had something much simpler in common: **the first run took longer**. That pattern held in all six pairs.

[Try it on your Mac](mac-under-load.md) · [All 24 timings](mac-under-load-data.md) · [Reproduction protocol](mac-under-load-method.md) · [Итог по-русски](#итог)

![PurrCore comparison: median 3.942 seconds idle versus 3.986 generating; first run slower in every pair](screenshots/mac-under-load.png)

*A = Gemma loaded and idle. B = the same model generating tokens. A trial is three sequential compilations of one Swift file, not a complete app build.*

## The six pairs

| Pair | Ran first | A · Idle (s) | B · Generating (s) | B minus A (s) |
|---:|:---|---:|---:|---:|
| 1 | Idle | 4.244 | 3.887 | −0.357 |
| 2 | Generating | 3.577 | 4.075 | +0.498 |
| 3 | Idle | 4.425 | 3.921 | −0.504 |
| 4 | Generating | 3.640 | 4.108 | +0.468 |
| 5 | Idle | 4.381 | 3.969 | −0.412 |
| 6 | Generating | 3.588 | 4.004 | +0.416 |

If I had kept the same order, I could have told either story three times in a row. Across all six pairs the median was **3.942 s idle** and **3.986 s generating**, a difference of **+1.1%**. The two ranges overlap. The gap between the medians is smaller than the difference within any one pair.

The run order gives a more useful clue than the percentage. In the three idle-first pairs, the median B−A was **−412 ms**. In the other three it was **+468 ms**. The sign depends on which job went first. That is why Mac Under Load now flags a series when the first or second run is consistently slower. It does not silently drop the inconvenient runs.

## Was there actually a model running?

A process can be alive without doing work. Instead of watching a PID, the driver recorded the arrival of individual tokens from the local MLX generator. Each B run began after 32 pre-roll tokens and continued until a token arrived after the foreground command finished.

Across the six observation windows, **815 tokens** arrived, **132–139 per window**. The largest observed gap, including the edges, was **35 ms**. These windows include the command and a small amount of coordination. They show ongoing delivery, not exact GPU utilization or a count taken inside the compiler.

## What the control did and did not tell me

Before the script loaded a model, I ran the same workload twelve times with no deliberate difference between A and B. The medians were **3.514 s** and **3.503 s**. The first run was slower in two of those six pairs. That control was a separate session, so subtracting it from the model run would not isolate the cost of keeping weights in memory.

The experiment ran on a working Mac, not an isolated test bench. A first attempt exposed a CLI completion bug. Other attempts stopped at memory-pressure warnings. I changed the protocol to release model references between pairs and warm the model again before the next pair. The table contains every pair in the completed comparison. All readiness checks in that series reported normal pressure; that does not establish normal pressure throughout.

Reloading the model before each pair is a plausible contributor to the first-run difference. So are cache and scheduling effects. This experiment cannot distinguish them. It also cannot tell you whether 16 GB is enough for your IDE, Docker stack or next model.

## Try to make the pattern disappear

The question I would like another Mac owner to answer: **does the first-run effect survive a longer warm-up?** Keep the input fixed, run six alternating pairs, and disclose any changes to the protocol. Try a second series with an extra discarded compilation after loading the model. A different result is just as useful.

[Run the no-model demo](mac-under-load.md#try-it) or [repeat the experiment](mac-under-load-method.md). To share, open a [PurrCore issue](https://github.com/aliaksandryasiukatsis/purrcore/issues/new) titled **Mac Under Load: chip / workload**. Include the order, hardware, software versions and table. Leave out paths, prompts, private files and system identifiers.

## Итог

На Mac mini M4 с 16 ГБ я сравнил компиляцию одного Swift-файла при загруженной, но простаивающей Gemma и при генерации токенов. Каждый замер — три последовательные компиляции. Медианы различались на 1,1%, но во всех шести парах медленнее был первый запуск. Если менять порядок, меняется и знак разницы. Это повод проверить прогрев и порядок, а не утверждать, что локальная модель замедляет или ускоряет сборку. [Инструкция](mac-under-load.md#по-русски) · [Таблицы](mac-under-load-data.md).
