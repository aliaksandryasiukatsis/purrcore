# Reproduce the Swift × local generation experiment

The [interactive walkthrough](mac-under-load.md) tests the CLI. This page describes the separate, automated experiment on one Mac. You can run the control without Python machine-learning packages. To run the comparison you need a compatible local MLX language model and a trusted Python environment. No weights are included or fetched.

## Commands

From the repository root, with Swift 6 or later. These experiments run many real compilations; use an otherwise idle Mac, not a production workload. For the second command group use the Python interpreter in your existing MLX environment. Pick fresh output names.

```sh
swift build -c release --product purrcorectl
python3 -B -m unittest discover -s script -p test_mac_under_load.py
(set -C; python3 -IB script/mac_under_load.py --control > control.md)
```

```sh
(set -C; python3 -IB script/mac_under_load.py /path/to/trusted/local/mlx-model \
  --png comparison.png > comparison.md)
```

Check the exit status. A failed series is not a result, even if shell redirection created an empty file. On a pressure warning the runner waits for normal memory pressure before continuing. Critical or unrecognized readings, persistent warnings, failed commands and missing token coverage stop the series. These are checkpoints, not continuous monitoring. Cancel with Ctrl-C if other work is affected. The ten-minute watchdog is a backstop, not a real-time guarantee.

## What runs

The [runner](../script/mac_under_load.py) measures a batch of three **sequential** compiler invocations on the same public Swift file. A single invocation is short enough that startup jitter can dominate. Filesystem caches stay warm. No project cleanup, linking or incremental build is involved.

```sh
for i in 1 2 3; do
  /usr/bin/xcrun swiftc -O -c Sources/PurrCoreCore/Models.swift -o /dev/null
done
```

1. **Control:** one discarded warm-up batch, then six pairs, AB BA AB BA AB BA. No model is loaded by the script in either condition. This is a separate run, not a randomized third treatment.
2. **Comparison:** another warm-up batch. For each of six pairs load the same weights, generate 32 warm-up tokens, synchronize and clear the allocator cache. Wait two seconds. A keeps that model loaded with no generation requested. B begins a fresh greedy decode with 32 pre-roll tokens and generates through the end of the batch. The fixed prompt is in the script. It asks for a sequence of Swift functions. This is a token workload, not a code-quality test. Nothing generated is executed.
3. **Order:** AB BA AB BA AB BA again, three seconds after each trial. The runner releases its model references between pairs and clears the MLX cache. It does not force the OS to evict file pages. A memory-pressure wait can lengthen the pause. The comparison is within pairs, not between sessions. Median change is computed across all A and all B times.

## What counts as overlap

The Python driver timestamps each token returned by the MLX iterator, not lines buffered in a log. The observation window opens just before confirming B and closes when an independent reader observes the CLI's completion message. It encloses the measured command plus a small amount of coordination. A valid B needs token deliveries before and after the window, at least ten within it, and no uncovered interval above 500 ms, including the edges. A stalled stream or an early burst followed by silence fails the check.

The CLI clock runs from just before launching the shell to its termination callback. The observer window is **not** identical to that clock. Token counts are deliveries in the observer window, not hardware counters or an exact count inside the compiler. Pre-roll measures 31 inter-token intervals. Pre-roll and concurrent rates cover different context lengths; do not treat their ratio as a second controlled experiment.

## Reference environment

- Mac mini M4, 16 GiB, arm64, macOS 27.2.1, Swift 6.4, optimized PurrCore CLI.
- Python 3.11.14, MLX 0.32.5, MLX-LM 0.32.3.dev8+g0d4d3d04f, Transformers 5.25.1. MLX cache limit 64 MiB. No remote model code. Greedy generation, 35 input tokens on this tokenizer, output cap 1,024 per B.
- Local Gemma 4 E4B Atomic PLE2 variant, default 4-bit quantization with group size 64 and per-layer overrides. This is a specific local conversion, not a promise of identical behavior with other weights. Model artifacts are not redistributed. An alternative compatible model is a new condition: identify it when sharing.
- SHA-256 identifiers for the exact inputs:

| Input | SHA-256 |
|---|---|
| Swift file | `2a33a20e69090e7e30318a6839f482aa3e4cb26e6015b30a68c54a3fa2f19218` |
| Weights | `4ee2d6859b0dcc6f4610c547a02d547604cf3accbb7d0223212458647ebd790f` |
| Model config | `d59f51138730575cdde368ee9ae53fa388165c6d941022af30e3b52615f65642` |
| Tokenizer | `cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f` |
