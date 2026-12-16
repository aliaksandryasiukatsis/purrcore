# Mac Under Load

**How much longer does your work take while something else is running?** Compare the same command under two conditions on your Mac. Get individual timings, median and range, sampled system RAM and swap activity as Markdown, plus an optional PNG. No account, telemetry, history database or menu bar app. Part of PurrCore, GPLv3.

[Try it](#try-it) · [Read the experiment](mac-under-load-study.md) · [По-русски](#по-русски)

## Try it

Use macOS 14+ and a Swift 6 toolchain. This is a **source release**. The prebuilt PurrCore v0.9.1 app and Homebrew cask do not contain this command. From the repository root, run an **automatic control** (one warm-up, then two timed compilations without a deliberately added load):

```sh
sh script/demo-under-load.sh
```

For an interactive comparison with an optional share card:

```sh
swift build -c release --product purrcorectl
ctl="$(swift build -c release --show-bin-path)/purrcorectl"
"$ctl" under-load --help
```

**Interactive walkthrough.** No model required. Warm the compiler once, then compare the same source file twice. Copy the following into Terminal, then answer the prompts there:

```sh
/usr/bin/xcrun swiftc -O -c Sources/PurrCoreCore/Models.swift -o /dev/null
"$ctl" under-load --pairs 1 --png example.png -- \
  /usr/bin/xcrun swiftc -O -c Sources/PurrCoreCore/Models.swift -o /dev/null
```

| Prompt | What you do | What happens |
|:--|:--|:--|
| Ready A? | Leave the background job idle. Type **A** and press Return. | The compiler runs once. |
| Ready B? | Start your background work elsewhere. Wait for steady progress, type **B** and press Return. | The same command runs while you keep the job active. |
| Finished B. | Stop your own background job. | Markdown prints to the terminal. Open `example.png` to see the summary. |

To check your setup without another workload, leave both conditions idle. That is a **control**, not a performance result. For a meaningful series use `--pairs 6`. The order alternates **AB BA AB BA AB BA**. Follow the prompts, including two consecutive B or A runs. PurrCore does not start, verify or stop your background job.

## Use your own workload

Run `"$ctl" under-load --pairs 6 -- /absolute/path/to/program arg1 arg2`. For a command on your PATH, use an absolute path returned by `command -v` and check it first. Avoid subsecond tasks. Use an isolated test project, a fixed input, identical warm-up and cache state, and consistent pauses. A cached no-op is not a second build.

- **Real execution:** only use trusted, repeatable, non-interactive commands. One to ten pairs means **two to twenty executions** with your working directory, environment, filesystem and network privileges. No sandbox or rollback. The child receives no stdin; its output is suppressed. Test it alone first. Avoid deployments, migrations, destructive jobs, daemons and commands that hang.
- **Cancel:** type anything except the requested letter at a prompt, or send EOF. A failed command stops the series without a comparison. Interrupting a running trial can forcibly stop its process group; it does not undo writes or stop detached jobs.
- **Save:** select a fresh PNG filename before `--` or omit `--png`. Existing files are not replaced. If PNG writing fails after measurement, keep the Markdown; the command returns an error. To save Markdown use shell redirection to a new file, preferably with `set -C` in a subshell to prevent overwrites. Prompts go to stderr.
- **Interpret:** positive means B took longer. The percentage uses unrounded medians, not an average of pairwise percentages. Range means minimum to maximum. Times include process startup and observation overhead. If the first or second run is consistently slower across two or more pairs, both exports flag the pattern. A tie or mixed ordering does not trigger a warning. Neither a small gap nor six pairs proves causation.
- **Memory:** RAM is the highest observed system usage sampled roughly every 100 ms. Short spikes can be missed. Swap in/out is activity, not disk space occupied. Missing values are `n/a`. None of these counters belongs to the command alone.

## Share a result

Post a table, not a screenshot of your whole desktop. Neither export includes the command line, its output, usernames, paths or prompts. Both include OS version, memory size and timings. Review before sharing. Add your chip, toolchain, commit, workload, A/B conditions, repeat count, any failed attempts and how you verified overlap. Do not include private data. If background work ended early, repeat after recovery and explain why.

[Report a reproduction or a problem](https://github.com/aliaksandryasiukatsis/purrcore/issues/new) — title it **Mac Under Load: …**. An unchanged or faster result is useful too.

## По-русски

Это сборка из исходников, а не функция готовой версии 0.9.1. Выполни команды из [Try it](#try-it). Компилятор сначала прогреется. Введи A без фоновой задачи, а затем запусти её отдельно и введи B, когда нагрузка станет устойчивой. Программа напечатает таблицу и сохранит карточку в новом файле `example.png`. Можно оставить оба режима одинаковыми для проверки. Утилита сама не управляет фоном.

Используй только безопасную для повторения команду: шесть пар — это 12 реальных запусков с твоими правами. Порядок меняется, следуй подсказкам. Другой ответ отменяет серию. У прерывания нет отката. Положительный процент означает, что медианное время выросло. Показатели памяти и обмена со свопом относятся ко всему Mac. Перед публикацией добавь условия A и B и проверь отсутствие личных данных. [Разбор опыта](mac-under-load-study.md#итог).
