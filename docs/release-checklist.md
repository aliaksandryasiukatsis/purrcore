# Before a stable binary release — PurrCore v0.10.0 (build 26)

## Release candidate checks

- [ ] Compare the packaged version, build and embedded commit with the intended source. Test both architectures on macOS 14+; run `swift test`, lint both string tables and check `git diff --check`.
- [ ] Verify both `arm64` and `x86_64` CI artifacts feed the Ubuntu publisher (`latest-main.json` + `latest-main-x86_64.json`). Check the current main SHA, archive SHA-256, `AppIcon.icns`, and `lipo -archs` inside both bundles. A stale manifest, bad digest or wrong embedded commit must not install. Distinguish a missing build from rejected metadata and unsupported architecture. Check timeout and error messages for private paths.
- [ ] Compare two checkouts serving different ports in Services and `purrcorectl services --json`. Inspect short labels, not home paths, credentials, command lines or hostnames. Check that split IPv4/IPv6 owners and incomplete scans offer no ambiguous browser action. Test opt-in traffic and `hardware --json`.
- [ ] On an external SSD with multiple mounted volumes, open a file, check **Who holds this disk?**, close it, and check again. Try unplugging and a failed volume probe; an incomplete inventory must not read as zero owners. No filenames, eject actions or automatic holder scans.
- [ ] From both process menus, watch a short nonzero exit, replace and cancel watches, and test allowed, pending and denied notifications in the app. Check neutral exit wording, VoiceOver and Reduce Motion.
- [ ] Compare idle allocated swap with active paging. Check `run --text`, `run --json` and `--report-out` for whole-Mac swap deltas, even with no history samples. Migrate a disposable v3 database with the v0.9 app and CLI. Check that missing readings do not depress averages and legacy process rows acquire no invented RSS or footprint.
- [ ] Check Time with separate display and system sleep requests. Refresh after each ends. Confirm neither sleep assertions nor SSD holders are polled in the background.
- [ ] Try Dock Check with two similar displays and with missing identity data. Check Home Assistant W/kW/mW vs kWh and origin changes without credential reuse. Restart with a small eight-frame sheet and an 18-frame sheet. Check both locales and appearances.
- [ ] On macOS 14 and 15+, check a valid–missing–valid trace with VoiceOver. Each chart should announce its metric and units, without connecting the gap. A failed chart read must leave Time and the Popover’s valid usage report visible.
- [ ] Reopen Hardware with a pending display or port selection and an initially empty topology. Replace a corrupt reference photo and verify its warning clears without dismissing an unrelated animation error.
- [ ] Meet [ADR 0001](adr/0001-local-single-process-monitor.md) with default settings and an imported pet: below 0.7% average CPU and 60 MB raw RSS when closed. Check energy use and sampling cadence. Retest after closing both the Popover and Dashboard.

### v0.9.1 (23) · closed-window verification · December 13, 2026

**Raw RSS still fails the release check.** All three settled means were below 60 MB, but every settled RSS peak exceeded it. Settled physical footprint stayed below 60 MB and average CPU below 0.7% in each run. Physical footprint briefly reached 127.190 MB in the first five seconds after Dashboard close. Neither footprint nor an average replaces the raw RSS check.

**Cadence.** With history enabled and smart alerts off, the monitor seeds process counters at tick 0 and resolves groups at tick 1. When closed it next samples groups for persistence every 60 ticks, unless explicitly refreshed. With the Popover or Dashboard open, or with smart alerts enabled, the interval is 5–15 ticks. System metrics continue every tick and persist every 15 ticks. The first process write came 62.58–63.04 s after the first system write in these trials. The closed cadence differs from ADR 0001’s 5–15 s background wording. The ADR and the raw RSS gate have not been changed.

**Method.** Mac mini M4, 16 GB, macOS 27.2.1 (26B131), 2× display, native arm64 Release, built-in pet. One fresh process per scenario, isolated home and preferences, separate test bundle ID, automatic updates off. A temporary in-process driver opened the app’s own windows and marked closure. No concurrent builds, debugger or forced memory pressure. The installed app stayed running. These are observations, not guarantees or an imported-pet test.

- **F0A:** empty home, no window. **F1B/C:** fresh SQLite online backups of the same read-only snapshot (schema 4, 29,728,768 bytes, 38,789 system rows and 143,100 process rows across 9,690 timestamps and 188 groups). The normal seven-day purge ran on startup. The ranking query used `process_samples_timestamp_idx` without a temporary sorting tree.
- **F1B:** Popover (404 × 607 pt), 3.557 s from open request to close. **F1C:** Dashboard Overview (880 × 652 pt), switched to seven days, 4.612 s from open request to close. It showed 715 history points and retained zero in the displayed-history cache after close. Both openings were requested about six seconds after startup.
- **Measurement:** external `proc_pid_rusage` V4, decimal MB, `ri_resident_size` (RSS) and `ri_phys_footprint` (FP). Sampling interval ≈20 ms for 3 s, then 50–100 ms. Settled window: +20 to +110 s after launch (A) or actual close (B/C). CPU is the Mach-timebase-adjusted user + system time delta divided by elapsed time, one core = 100%. IOSurface is resident KiB in a subsequent `vmmap --summary`; — means no listed region.

| Run | A: 0–3 s peak RSS / FP; B/C: open peak FP | First 5 s closed peak RSS / FP | Settled RSS mean / median / peak | Settled FP mean / median / peak | Avg CPU | IOSurface |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| F0A | 79.757 / 17.499 | — | 39.208 / 33.898 / 70.337 | 17.395 / 17.302 / 17.925 | 0.2973% | — |
| F1B | 51.496 | 92.979 / 46.073 | 42.895 / 44.958 / 62.816 | 34.436 / 34.276 / 34.850 | 0.3317% | 0K |
| F1C | 142.542 | 128.811 / 127.190 | 57.174 / 48.415 / 86.901 | 50.928 / 50.857 / 51.365 | 0.3056% | 0K |

**Bare control.** Ten six-second launches of a minimal AppKit + Foundation accessory with one text status item, no PurrCore code, internal sampling or charts. The first five had 0–3 s peak RSS of **72.09–72.27 MB** and median sustained FP of **12.65 MB**. Across all ten the RSS peaks ranged from **72.090 to 72.335 MB** (median 72.188), median peak FP was 12.764 MB, and median sustained FP was 12.682 MB (median of each run’s 4–5.5 s median). This measures launch overhead on this host, not a universal minimum for settled RSS or an exception to ADR 0001.

### Intermediate comparison only · not v0.9.1 results

HEAD below is `924c18a`. The **intermediate** prototype sampled detailed groups every five ticks when closed. Do not use these numbers for the restored cadence. Same host, fixtures, metrics and settled window as above. B/C began after 30 s; F0B ran for 15 s, F0C for 6 s and F1C for 30 s. F1B closed early on the prototype (3.128 s vs 15 s on HEAD); treat it as unpaired. F1C displayed 720 points on HEAD and 719 on the prototype. The open FP peak fell from 184.813 to 139.839 MB, but some closed RSS peaks rose.

| Run | A: 0–3 s peak RSS / FP; B/C: open peak FP | First 5 s closed peak RSS / FP | Settled RSS mean / median / peak | Settled FP mean / median / peak | Avg CPU | IOSurface |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| F0A · HEAD | 90.046 / 24.151 | — | 64.505 / 66.503 / 68.698 | 21.480 / 21.366 / 21.956 | 0.1557% | — |
| F0A · intermediate | 79.626 / 17.483 | — | 59.978 / 48.808 / 77.070 | 17.194 / 17.139 / 17.745 | 0.1997% | — |
| F1A · HEAD | 90.227 / 23.938 | — | 75.978 / 76.169 / 90.505 | 21.319 / 21.251 / 21.628 | 0.1257% | — |
| F1A · intermediate | 77.332 / 17.581 | — | 69.005 / 76.710 / 77.152 | 17.579 / 17.532 / 18.236 | 0.2410% | — |
| F0B · HEAD | 53.708 | 85.934 / 49.055 | 36.591 / 35.963 / 45.908 | 46.464 / 46.384 / 46.925 | 0.1732% | 8512K |
| F0B · intermediate | 51.594 | 110.871 / 48.186 | 67.482 / 79.069 / 103.498 | 39.593 / 39.650 / 39.896 | 0.3498% | — |
| F1B · HEAD | 54.101 | 111.067 / 52.217 | 57.825 / 54.182 / 98.845 | 45.830 / 45.860 / 46.073 | 0.1283% | 8512K |
| F1B · intermediate | 54.494 | 115.802 / 52.200 | 53.729 / 40.255 / 102.121 | 39.529 / 38.880 / 41.862 | 0.4050% | — |
| F0C · HEAD | 139.740 | 126.583 / 131.302 | 46.317 / 45.679 / 82.788 | 53.318 / 54.085 / 54.806 | 0.2844% | 0K |
| F0C · intermediate | 122.996 | 119.013 / 114.624 | 64.674 / 65.290 / 111.624 | 45.601 / 45.663 / 45.958 | 0.4832% | 0K |
| F1C · HEAD | 184.813 | 148.865 / 129.566 | 51.645 / 47.317 / 80.626 | 59.236 / 59.246 / 59.442 | 0.1596% | 0K |
| F1C · intermediate | 139.839 | 129.417 / 72.877 | 52.953 / 52.969 / 55.001 | 51.568 / 54.085 / 54.363 | 0.1832% | 0K |

## Earlier evidence and remaining distribution checks

Earlier checks below do not certify this release candidate.

- [x] Core suite: 64+ tests and a local release build on Apple Silicon (v0.6.3: reliable in-app GitHub updater relaunch without MainActor termination deadlock; v0.6.2: ux-ui-craft instrument refinement across popover, dashboard, settings, and SSD health; v0.6.1: crisp pet sprite rendering; v0.6.0: CPU/RAM popover switcher synced to menu bar metric, safe process actions, P/E core clusters, IOAccelerator GPU utilization + SQLite v3, idle rest state, right-click menu bar menu, smart alerts, and 1-click GitHub commit-SHA in-app updater; v0.5.3: desktop Mac battery UI hiding; v0.5.2: outside-click popover dismissal; v0.5.1: pure AppKit lifecycle).
- [x] Pet import, persistence, reset and running toggle tested in the rendered app.
- [x] MacBook battery operation, discharge estimates and awake-time tracking confirmed by the owner on 2026-10-04.
- [x] Russian/English localization and named accessibility labels implemented. English settings inspected in the rendered app.
- [x] Battery retention defaults to indefinite storage; boundary and active-session behavior tested. The rendered confirmation and cancellation were checked in an isolated data directory.
- [ ] Verify retention apply and restart, both appearances, VoiceOver and system Reduce Motion in the rendered app.
- [ ] Run the prepared CI on the declared macOS and Intel runners.
- [ ] Sign with Developer ID Application, notarize and check installation on a clean Mac. An ad-hoc build is not notarized.
- [ ] Generate and import a new pet animation through an available Codex image tool. The prepared-frame import test does not verify fresh generation or animal resemblance.

No other pet artwork is required for the current version: users can import any pet.
