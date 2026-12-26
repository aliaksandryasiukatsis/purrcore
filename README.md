# PurrCore

[![CI](https://github.com/aliaksandryasiukatsis/purrcore/actions/workflows/ci.yml/badge.svg)](https://github.com/aliaksandryasiukatsis/purrcore/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/aliaksandryasiukatsis/purrcore)](https://github.com/aliaksandryasiukatsis/purrcore/releases/latest)
[![macOS 14+ Apple Silicon & Intel](https://img.shields.io/badge/macOS_14%2B-Apple_Silicon_%26_Intel-2c313c.svg)](#install-or-build)
[![License: GPLv3](https://img.shields.io/badge/license-GPLv3-blue.svg)](LICENSE)

[Русский](README.ru.md) · English

**Keep your own pet right on your screen all day — running in your macOS menu bar at the pace of your Mac.**

PurrCore turns a single photo, GIF, or AI sprite sheet of **your actual cat, dog, or any pet** into a smooth, proportion-adapted menu-bar companion that speeds up when the CPU is busy and rests calmly when idle (**macOS 14+, native Apple Silicon & Intel**).

```bash
brew install --cask aliaksandryasiukatsis/tap/purrcore
```

Underneath sits a calm, native **RunCat alternative** and zero-root hardware monitor for both **Apple Silicon and Intel Macs**: per-core `P`/`E` clusters and Intel core/thread load, plain-English explanations of ~65 macOS processes, Activity Monitor-aligned RAM/Swap metrics, awake-time tracking, read-only SSD SMART health, a built-in **Pet Studio** (no Photoshop or CLI needed), **Services & Tunnels**, and a **Hardware & Ports** inspector with live Mac + monitor + USB-C/Thunderbolt topology, EDID refresh diagnostics, Dock A→B check (including audio output switching), peripheral batteries, and honest wattage.

![PurrCore menu bar popover](docs/screenshots/menu-panel.png)

![PurrCore Hardware & Ports connection map](docs/screenshots/hardware.png)

![PurrCore USB-C port inspector and pinout diagram](docs/screenshots/hardware-usbc.png)

![PurrCore built-in Pet Studio](docs/screenshots/pet-studio.png)

## New in v0.10.0 (build 26)

- **Native Apple Silicon (`arm64`) & Intel (`x86_64`) support:** Dual-architecture releases, Homebrew Cask, and rolling in-app updates, plus Intel-aware core/thread load (`physical` / `logical`), honest built-in & external display inspection when `IOPort` is absent, and safe signed SMC power decoding.
- **Honest pet motion & Reduce Motion override:** Every surface now shows why the pet is running, resting, or paused; when macOS Reduce Motion pauses animation, a 1-click **Animate** button in the popover header (and Settings toggle) lets the pet keep running while popover transitions still respect Reduce Motion.
- **Pet Studio upgrades & Share Run Card:** Click the pet in the popover to open Pet Studio; isolate a single pet on multi-subject photos with a click via Vision; enjoy subtle GPU-only micro-reactions (sleep breathing, wake stretch, click response); and export a privacy-safe 6-second animated **Run Card** (GIF/PNG) locally.
- **Quiet hardware & localhost insights:** Detects `localhost` IPv4 vs IPv6 split-owner conflicts in **Services & Tunnels**, surfaces kernel CPU budget throttling (`IOPMCopyCPUPowerStatus`) on the Processor tab, reports macOS audio output switches during **Dock Check (A → B)**, and adds a native macOS `AppIcon.icns`.

## New in v0.9.1 (build 23)

PurrCore now loads hardware details on demand and releases the popover when it closes. The Dashboard streams process rankings from SQLite and loads only the history it needs. Charts leave gaps for unavailable readings and announce values with units.

## New in v0.9.0 (build 22)

- **Watch until exit** from a process menu. The pet watches one PID at a time, even for a group. Cancel with ×. An exit gets a gentle nod (unless motion is reduced) and, with permission in the app, a notification. Exit doesn't imply success.
- **Services & Tunnels** distinguishes local checkouts by up to two working-folder names for verified processes you own. Home paths and suspect labels are omitted. The same short labels can appear in exported JSON.
- **Who holds this disk?** on an external SSD checks your processes only when asked. It shows names, not open files, and never ejects anything. System processes, other users and caches may also block ejection.
- **Memory** separates swap space in use from current swap-in and swap-out rates. **Time → Awake today** shows which apps request that the system or display stay awake, on opening or refreshing the view.

## What it does

- **Menu-bar pet & CPU/GPU/RAM monitor:** Animates your pet at the pace of CPU load (resting calmly below 3%), shows Apple Silicon `P`/`E` core clusters and per-core/thread load on Intel Macs, hardware GPU utilization (`IOAccelerator`), kernel memory pressure, and lets you display `CPU`, `GPU`, `Memory`, `Network`, `Disk`, or `Thermal` next to the pet.
- **Readable process groups:** Explains ~65 common macOS, WebKit, developer, and AI processes in plain language, groups helpers under their parent app, measures physical footprint (`ri_phys_footprint`), auto-sorts by `Memory` when `RAM` is shown in the menu bar, and offers 1-click Reveal / Quit / Force Quit for user apps.
- **Zero-root Hardware & Ports inspector:**
  - **Connection map:** Visual topology of your Mac (`Mac mini`, `MacBook`, `Mac Studio`, `iMac`) wired to each logical USB-C / Thunderbolt / HDMI port and connected device (`ADATA SC750`, `iPad`, displays, hubs).
  - **Display & EDID diagnostics («Where did my 16 Hz go?»):** Compares checksum-verified **EDID declared Hz** vs **macOS offered Hz** vs **active Hz** + video link (`HBR3 × 4`, `HDR`, `VRR`), plus a 1-replug **Dock Check (A → B)** to compare two connections on the same display. Dock Check requires a unique monitor match and a usable serial descriptor in the display’s EDID. Otherwise it won’t compare refresh rates.
  - **USB-C / Thunderbolt & E-Marker:** Reads active transports (`CC`, `USB2`, `USB3`, `DisplayPort`, `USB4`), distinguishes DP Alt Mode vs USB4 tunneling, decodes real USB-PD 3.0 `SOP'` E-Marker cable ratings (`3A/5A`, `60/100/240 W EPR`), and shows a specification-accurate oval USB-C pinout diagram (only highlighting signal pairs when orientation and active transports are known).
  - **Peripheral batteries with honest freshness:** Tracks wireless HID/Bluetooth batteries without resetting measurement age on repeated reads, preserving last known values on disconnect and never turning unknown into `0%`.
  - **Honest watts:** Single-snapshot battery flow (`V × I`) on MacBooks; honest unavailability on desktop Macs (never summing CPU+GPU as whole-Mac power), plus optional Home Assistant smart-plug power readout (`W`/`Вт`, `kW`/`кВт`, or `mW`; energy readings such as `kWh` are rejected). The Keychain token is scoped to the configured server origin.
- **Services & Tunnels inspector (zero-root, zero background polling):** Lists listening TCP sockets (and optional UDP endpoints) with honest interface bindings (`Loopback`, `LAN / All`, `Tailscale`), read-only **Tailscale** `status` / `serve` / `funnel` detection, passive discovery of `ssh -R/-L/-D`, `cloudflared` (local `ingress:` or remote-managed), and common proxy/tunnel agents without exposing raw command lines or secrets. Filter by exposure (`All`, `Exposed`, `Tunnels`, `This Mac`), rank by cumulative process traffic, current memory, or port, inspect uptime, cumulative CPU time, active connections, and per-refresh traffic delta, and explicitly **Check HTTPS origin** or **Test local port**. A local response doesn't establish external reachability.
- **Calm diagnostic status line:** Surfaces at most one verifiable fact in the popover (sustained high memory pressure ≥ 2 min, sustained high CPU, verified display Hz mismatch, or fresh low peripheral battery) and stays silent when nothing needs attention.
- **Built-in Pet Studio (your own pet on screen all day):** Drop or paste (`⌘V`) any sprite sheet (`4×2`, `1×8`, `2×4`, `3×3`, custom), animated GIF/APNG, or single pet photo (PNG, JPEG, WebP, HEIC, TIFF). Auto-detects grids or single photos, adapts menu bar width to any animal's proportions, cuts chromatic backgrounds + enclosed leg pockets without damaging white fur, runs 2-pass torso-core stabilization + scale equalization, provides an interactive frame filmstrip & 1-click **Smooth frame order**, and includes an upgraded 8-phase gait prompt for **any AI chat** (ChatGPT, Gemini, Claude, Grok).
- **Local history, awake time & SSD health:** 7-day SQLite history (`1h`, `24h`, `7d`), awake-time and battery discharge tracking, on-demand read-only internal & external SSD SMART indicators.
- **Instant language switch & in-app updates:** Switch between `System`, `English`, and `Русский` instantly without restarting, and update in 1 click directly from GitHub commits.

SwiftUI + AppKit, native system APIs, and SQLite. Zero telemetry, zero background daemons, zero third-party runtime packages.

## Install or build

### Option 1: Homebrew Cask (macOS 14+, Apple Silicon & Intel)

```bash
brew install --cask aliaksandryasiukatsis/tap/purrcore
```

### Option 2: Download prebuilt archive

On macOS 14+, download the ZIP for your Mac (`arm64` for Apple Silicon or `x86_64` for Intel) from [GitHub Releases](https://github.com/aliaksandryasiukatsis/purrcore/releases/latest), unzip, and move `PurrCore.app` to `/Applications`.

> [!NOTE]
> **First launch on macOS (not Apple-notarized):** Prebuilt releases are ad-hoc signed, so macOS Gatekeeper will show *"Apple could not verify 'PurrCore' is free of malware"* on first launch. To open it once:
> - **Without Terminal:** click **Done** (not *Move to Trash*), open **System Settings → Privacy & Security**, scroll down to **Security**, and click **Open Anyway**.
> - **Or via Terminal:** `xattr -dr com.apple.quarantine /Applications/PurrCore.app`

### Option 3: Build from source

Requires macOS 14+ and a Swift 6 toolchain. CI targets Apple Silicon and Intel runners (`macos-15`, `macos-15-intel`, `macos-26`).

```bash
swift test
bash script/build_and_run.sh build
open dist/PurrCore.app
```

## Make your own running pet (Pet Studio)

1. Open **Settings → Open Pet Studio**.
2. Drop or paste (`⌘V`) a single photo of your pet (instant gentle bounce or sticker — no AI required), an animated GIF, or a sprite sheet from **any AI chat** (ChatGPT, Gemini, Claude, Grok — copy the built-in universal prompt in 1 click).
3. Verify the grid lines, background mask («What was removed?»), and real-size Light/Dark menu bar preview, then click **Apply Pet**.

PurrCore processes photos locally and never uploads them. Custom sheets with up to 72 frames reload after restart.

## Local data

Data lives in `~/Library/Application Support/PurrCore/`. Each Mac has its own SQLite database and pet assets. There is no telemetry or cloud sync. Home Assistant smart-plug tokens (if configured) are stored in macOS Keychain.

## Optional command-line tool

```bash
./dist/purrcorectl live
./dist/purrcorectl history --range 24h --points 120
./dist/purrcorectl top --by cpu --range 1h --limit 10
./dist/purrcorectl usage
./dist/purrcorectl ssd
./dist/purrcorectl services --json              # add --traffic for process counters
./dist/purrcorectl hardware --json
./dist/purrcorectl run --json --report-out report.json --source example --task-id demo --label "Example task" -- your-command
```

The optional `cwd_suffix` is a checkout hint, not a full path. Sensitive or credential-like path components suppress the hint. Review folder names before sharing a report.

`run` leaves stdout to the command and writes the report to stderr (text in a terminal, JSON when redirected; override with `--text` or `--json`). `--report-out` always saves JSON. `swap_delta_bytes` counts bytes swapped in and out **across the Mac** between the two kernel readings, even when no history samples fall inside the run. macOS may cache counters, so zero means no change was observed. Averages and peaks skip unavailable readings independently for each metric. If none are valid, the task report shows `null` in JSON or a dash in text. `samples` counts all history rows in the interval.

Use the matching v0.9 app and CLI: opening history upgrades SQLite to schema 4, which older versions cannot read. `history` and `live` expose `availability` flags. In `live` and `top`, use `resident_rss_bytes` and `phys_footprint_bytes` instead of `resident_bytes` or `residentBytes`. `top` reports independent peaks; `memoryBytes` is the ranking value, not necessarily RSS. Older rows have no separate RSS or footprint measurements.

## Inspiration and license

[RunCat](https://github.com/Kyome22/menubar_runcat) and [RunCatNeo](https://github.com/runcat-dev/RunCatNeo) inspired CPU-driven running and layer-based animation. [StillCore](https://stillcore.app/) inspired the compact resource-monitor concept.

Code and bundled artwork: [GNU GPLv3](LICENSE). See [NOTICE](NOTICE) for upstream attribution.
