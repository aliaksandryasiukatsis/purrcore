# Mac mini M4 · recorded sessions, 16 December 2026

[Study](mac-under-load-study.md) · [Methods](mac-under-load-method.md)

The two reports below are recorded output, before the automatic run-order warning was added. A and B in the first table are both controls. In the second, the first run took longer in **every pair**, including the three where the model was idle first. Read the pairs before interpreting the aggregate.

# Control · no model loaded by this script in either arm

## Mac Under Load · PurrCore

macOS 27.2.1 · 16 GiB RAM · 6 pairs

**Median (min–max)** · A: 3.514 s (3.475–3.746) · B: 3.503 s (3.460–3.542)

**Elapsed change (B/A − 1): -0.310%**

Conditions set by operator. RAM and swap are system-wide, not per process. RAM sampled ~100 ms apart; brief peaks may be missed.

| Run | Mode | Elapsed (s) | Sampled peak RAM (MiB) | Swap in (MiB) | Swap out (MiB) |
|---:|:---:|---:|---:|---:|---:|
| 1 | A | 3.475 | 10889.641 | 31.234 | 0.000 |
| 2 | B | 3.460 | 11001.219 | 0.062 | 0.000 |
| 3 | B | 3.489 | 11026.141 | 0.188 | 0.000 |
| 4 | A | 3.504 | 10971.266 | 0.812 | 0.000 |
| 5 | A | 3.540 | 11042.109 | 0.656 | 0.000 |
| 6 | B | 3.512 | 11086.031 | 0.125 | 0.000 |
| 7 | B | 3.527 | 11168.594 | 0.250 | 0.000 |
| 8 | A | 3.746 | 11350.250 | 0.625 | 0.000 |
| 9 | A | 3.507 | 10980.891 | 0.062 | 0.000 |
| 10 | B | 3.542 | 10951.359 | 0.125 | 0.000 |
| 11 | B | 3.494 | 10939.406 | 0.000 | 0.000 |
| 12 | A | 3.521 | 10949.812 | 0.125 | 0.000 |

Pressure at readiness (wait for normal on warning): normal, normal, normal, normal, normal, normal, normal, normal, normal, normal, normal, normal.


# Comparison · A idle, B generating

## Mac Under Load · PurrCore

macOS 27.2.1 · 16 GiB RAM · 6 pairs

**Median (min–max)** · A baseline: 3.942 s (3.577–4.425) · B comparison: 3.986 s (3.887–4.108)

**Elapsed change (B/A − 1): 1.121%**

Conditions set by operator. RAM and swap are system-wide, not per process. RAM sampled ~100 ms apart; brief peaks may be missed.

| Run | Mode | Elapsed (s) | Sampled peak RAM (MiB) | Swap in (MiB) | Swap out (MiB) |
|---:|:---:|---:|---:|---:|---:|
| 1 | A | 4.244 | 13293.562 | 0.391 | 0.000 |
| 2 | B | 3.887 | 13751.609 | 0.000 | 0.000 |
| 3 | B | 4.075 | 13431.484 | 0.125 | 0.000 |
| 4 | A | 3.577 | 13374.469 | 0.312 | 0.000 |
| 5 | A | 4.425 | 13340.391 | 0.062 | 0.000 |
| 6 | B | 3.921 | 13976.250 | 0.000 | 0.000 |
| 7 | B | 4.108 | 13810.297 | 0.000 | 0.000 |
| 8 | A | 3.640 | 14127.125 | 0.125 | 0.000 |
| 9 | A | 4.381 | 13175.875 | 0.000 | 0.000 |
| 10 | B | 3.969 | 13185.422 | 0.000 | 0.000 |
| 11 | B | 4.004 | 13326.547 | 0.062 | 0.000 |
| 12 | A | 3.588 | 13319.547 | 0.000 | 0.000 |

Pressure at readiness (wait for normal on warning): normal, normal, normal, normal, normal, normal, normal, normal, normal, normal, normal, normal.

### Token deliveries during the observer window

| Run | Window (s) | Tokens | Pre-roll (tok/s) | Observed (tok/s) | Max gap (s) |
|---:|---:|---:|---:|---:|---:|
| 2 | 3.887 | 132 | 33.2 | 34.0 | 0.035 |
| 3 | 4.076 | 139 | 34.2 | 34.1 | 0.033 |
| 6 | 3.921 | 134 | 34.3 | 34.2 | 0.032 |
| 7 | 4.109 | 139 | 33.6 | 33.8 | 0.035 |
| 10 | 3.969 | 135 | 34.5 | 34.0 | 0.034 |
| 11 | 4.004 | 136 | 34.3 | 34.0 | 0.034 |
