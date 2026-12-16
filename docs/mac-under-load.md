# Mac Under Load

**Does a background job slow down the work you actually do?** Time one repeatable, non-interactive command on the same Mac, first without and then with a background workload. PurrCore prints a Markdown comparison. No menu bar app, history database, account or telemetry required.

## Try it with Swift

From this checkout, on macOS 14+ with the Swift toolchain:

```sh
swift build --product purrcorectl
# Warm up the same workload once. Discard its output.
/usr/bin/xcrun swiftc -O -emit-sil Sources/PurrCoreCore/Models.swift -o /dev/null
"$(swift build --show-bin-path)/purrcorectl" under-load --pairs 1 -- \
  /usr/bin/xcrun swiftc -O -emit-sil Sources/PurrCoreCore/Models.swift -o /dev/null
```

1. **A** — leave the background job off. Type A and press Return. Wait for the next prompt.
2. **B** — start your own background job in another terminal. When it is doing steady work, type B and press Return. Keep it running through the entire command, then stop your own job.
3. Read the report. One pair checks the setup, not the hypothesis. Repeat with `--pairs 6` for twelve runs in AB BA AB BA AB BA order. Follow each prompt. The CLI does **not** start, stop or verify the background job.

Only run a trusted, repeatable command: it really executes twice per pair (1–10 pairs). Use an absolute executable path, not a shell string. Standard input, output and error of the measured command are discarded. It still has your working directory, environment, file access and network access. Run it by itself first to catch errors. Wrong confirmation or EOF cancels the comparison. A failed command stops the series with its exit status and no report.

## Share a result others can reproduce

Redirect stdout to a **new** file or copy the final table. Prompts go to stderr. The report omits arguments, paths, prompts, process lists and command output, but does include the OS version and installed memory. Review it before sharing.

- Add chip, toolchain, commit, safe reproduction steps, cache state and the exact background workload. For local generation include runtime, model, quantization, context and how you checked continuous generation. Loading weights is not generation.
- Keep power, other applications and input fixed. Use the same warm-up and a consistent recovery interval. Do not compare a clean build with a cached no-op.
- If the load stops early, thermal state changes materially, or unrelated work starts, record the reason, discard the series and repeat after recovery. Keep null results too.
- Report medians and ranges, not just the fastest run. Elapsed change is the ratio of the two medians minus one. Positive means slower under B. Check the individual pairs: overlapping ranges and order effects call for another session, not a causal claim.

RAM is the highest **observed** system usage for each run, not the command's allocation. Sampling roughly every 100 ms misses short spikes. Swap in/out is activity across the whole Mac during the run, not space occupied. Missing counters appear as `n/a`, not zero. Timings include process startup and observation overhead; avoid subsecond commands.

## По-русски

Собери утилиту и прогрей компилятор командами выше. Введи A без фоновой задачи, затем запусти её отдельно и введи B, когда нагрузка станет устойчивой. Утилита сама не управляет фоном. Для шести пар выполни ту же команду с `--pairs 6`: порядок меняется, следуй подсказкам. Используй только безопасную для повторения команду: она действительно выполнится 12 раз. Неверный ответ или ошибка прерывают серию.

Положительный процент означает, что медианное время выросло. Память и обмен со свопом измеряются для всего Mac. Если нагрузка завершилась раньше команды или включилась другая тяжёлая задача, отметь причину и повтори серию. Перед публикацией проверь отчёт, допиши условия и убери личные сведения.
