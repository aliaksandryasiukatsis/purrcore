# Mac Under Load

**How much longer does your work take while something else is running?** Compare the same command under two conditions on your Mac. Get individual timings, median and range, sampled system RAM and swap activity as Markdown, plus an optional PNG. No account, telemetry, history database or menu bar app. Part of PurrCore, GPLv3.

[Try it](#try-it) · [Read the experiment](mac-under-load-study.md) · [По-русски](#по-русски)

## Try it

**No AI model needed.** Use Terminal on macOS 14+ with Git and Swift 6. This is a source preview: the default branch, the v0.9.1 app and the Homebrew cask do **not** contain this command. [See a real report without installing anything](mac-under-load-data.md).

**First time?** In a folder where `purrcore-under-load` does not yet exist, copy this whole block. The first build takes longer than the test.

```sh
git clone --depth 1 --branch codex/mac-under-load https://github.com/aliaksandryasiukatsis/purrcore.git purrcore-under-load &&
  cd purrcore-under-load &&
  sh script/demo-under-load.sh
```

**Already in this branch?** Run only `sh script/demo-under-load.sh` from its root. If Git says the folder exists, do not delete it. Use a fresh folder or check your existing checkout with `git branch --show-current`. If Swift is missing or too old, check `xcrun swiftc --version` and select a Swift 6 toolchain before retrying.

**What success looks like:** after a warm-up you’ll see `Finished A.`, `Finished B.`, a two-row table and `Smoke test only`. The demo answers the prompts for you. Neither run adds load. Different timings are normal; this is **not** a measurement of AI overhead. [Compare your own workload](#use-your-own-workload) or create a card below.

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

**Проверка без модели.** Нужны macOS 14+, Git и Swift 6. В основной ветке, приложении v0.9.1 и пакете Homebrew этой команды нет. [Посмотреть готовый отчёт без установки](mac-under-load-data.md).

**Первый запуск.** Открой Терминал в папке, где ещё нет каталога `purrcore-under-load`, и вставь весь блок. Первая сборка займёт больше времени, чем сам тест.

```sh
git clone --depth 1 --branch codex/mac-under-load https://github.com/aliaksandryasiukatsis/purrcore.git purrcore-under-load &&
  cd purrcore-under-load &&
  sh script/demo-under-load.sh
```

**Уже скачал эту ветку?** В корне проекта достаточно `sh script/demo-under-load.sh`. Если Git сообщает, что папка занята, ничего не удаляй: начни в другой папке или проверь ветку командой `git branch --show-current`. Версию компилятора покажет `xcrun swiftc --version`. Если компилятора нет или версия ниже 6, сначала выбери инструменты со Swift 6.

**Что увидишь.** После прогрева появятся `Finished A.` и `Finished B.`, таблица с двумя строками и пометка `Smoke test only` — это проверка запуска. Ответы вводятся автоматически. Ни в одном из двух запусков демо не создаёт дополнительной нагрузки. Разница во времени нормальна и ничего не говорит о влиянии AI.

**Как получить карточку.** В том же окне Терминала из корня проекта запусти:

```sh
ctl="$(swift build -c release --show-bin-path)/purrcorectl"
"$ctl" under-load --pairs 1 --png example.png -- \
  /usr/bin/xcrun swiftc -O -c Sources/PurrCoreCore/Models.swift -o /dev/null
```

1. На `Ready A?` оставь фоновую задачу в покое, введи латинскую **A** и нажми Return.
2. На `Ready B?` запусти фоновую задачу отдельно, дождись устойчивой работы и введи **B**. После `Finished B.` останови её сам. Любой другой ответ отменяет серию.
3. Открой `example.png`. Если файл уже есть, выбери новое имя: утилита не перезаписывает файлы. Таблица останется в Терминале даже при ошибке записи PNG.

**Как читать отчёт.** Плюс означает, что медианное время B больше. Память и обмен со свопом измеряются для всего Mac. `First run slower in every pair` означает, что в каждой паре медленнее был первый запуск; `Second run slower in every pair` — второй. Сначала проверь прогрев и порядок. Для шести пар укажи `--pairs 6` и следуй подсказкам: порядок чередуется, иногда одна буква повторяется.

**Своя задача.** Шесть пар — это 12 реальных запусков с твоими правами. Бери только проверенную команду, которая не требует ввода и которую безопасно повторять. Прерывание не откатывает изменения. Перед публикацией проверь таблицу, не прикладывай пути, запросы и личные данные. [Описать результат или проблему в публичном issue](https://github.com/aliaksandryasiukatsis/purrcore/issues/new) · [Разбор опыта](mac-under-load-study.md#итог).
