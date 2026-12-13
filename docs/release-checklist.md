# Before a stable binary release — PurrCore v0.9.0 (build 22)

## Release candidate checks

- [ ] Compare the packaged version, build and embedded commit with the intended source. Test both architectures on macOS 14+; run `swift test`, lint both string tables and check `git diff --check`.
- [ ] Verify one arm64 CI artifact feeds the Ubuntu publisher. Check the current main SHA, archive SHA-256 and architecture. A stale manifest, bad digest or wrong embedded commit must not install. Distinguish a missing build from rejected metadata and unsupported architecture. Check timeout and error messages for private paths.
- [ ] Compare two checkouts serving different ports in Services and `purrcorectl services --json`. Inspect short labels, not home paths, credentials, command lines or hostnames. Check that split IPv4/IPv6 owners and incomplete scans offer no ambiguous browser action. Test opt-in traffic and `hardware --json`.
- [ ] On an external SSD with multiple mounted volumes, open a file, check **Who holds this disk?**, close it, and check again. Try unplugging and a failed volume probe; an incomplete inventory must not read as zero owners. No filenames, eject actions or automatic holder scans.
- [ ] From both process menus, watch a short nonzero exit, replace and cancel watches, and test allowed, pending and denied notifications in the app. Check neutral exit wording, VoiceOver and Reduce Motion.
- [ ] Compare idle allocated swap with active paging. Check `run --text`, `run --json` and `--report-out` for whole-Mac swap deltas, even with no history samples. Migrate a disposable v3 database with the v0.9 app and CLI. Check that missing readings do not depress averages and legacy process rows acquire no invented RSS or footprint.
- [ ] Check Time with separate display and system sleep requests. Refresh after each ends. Confirm neither sleep assertions nor SSD holders are polled in the background.
- [ ] Try Dock Check with two similar displays and with missing identity data. Check Home Assistant W/kW/mW vs kWh and origin changes without credential reuse. Restart with a small eight-frame sheet and an 18-frame sheet. Check both locales and appearances.
- [ ] Measure closed-window defaults and an imported pet against [ADR 0001](adr/0001-local-single-process-monitor.md): under 0.7% average CPU and 60 MB RSS. Record RSS and physical footprint separately at launch and after closing the dashboard. Check energy use and sampling cadence.

**Local check, December 13, 2026 — RSS budget not met.** Mac mini M4, arm64 release, built-in pet, isolated home, automatic updates and alerts off. Each run sampled the app PID 31 times over 90 seconds after a 20-second warm-up. Values below are decimal MB from `proc_pid_rusage`, not process-group estimates.

| Window state | RSS mean / peak | Physical footprint mean / peak | Average CPU |
| --- | ---: | ---: | ---: |
| No window opened, before audit fixes | 29.42 / 35.32 | 21.24 / 21.55 | 0.233% |
| No window opened, intermediate build | 36.01 / 43.79 | 21.32 / 21.91 | 0.178% |
| No window opened, final local build | 70.77 / 89.88 | 22.89 / 23.38 | 0.277% |
| After closing the dashboard, two probe runs | 52.31 / 123.13; 51.20 / 76.35 | 53.09 / 56.00; 51.90 / 52.23 | 0.289%; 0.244% |
| After closing, experimental cache clearing | 50.71 / 81.66 | 59.77 / 151.95 | 0.777% |

The last two rows used an off-screen release harness that verified window closure. Dropping chart and process-history caches did not keep RSS below 60 MB; that change was not retained. Memory pressure varied, and a debug build overlapped the first run. These are observations, not a controlled estimate of the cost of the fixes.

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
