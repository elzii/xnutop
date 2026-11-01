# Netmon & Networktop

A suite of high-performance, native macOS terminal network monitors written in C99, featuring `btop`-inspired ASCII/Braille visualizations, per-process bandwidth tracking, and live socket inspection.

---

## Table of Contents
- [Project Overview](#project-overview)
- [Binaries & Components](#binaries--components)
- [Key Features of `networktop`](#key-features-of-networktop)
  - [1. Real-Time Flowing Network Chart](#1-real-time-flowing-network-chart)
  - [2. Session Tally vs. Lifetime Totals](#2-session-tally-vs-lifetime-totals)
  - [3. Refined Process Table & Dynamic Activity Meter](#3-refined-process-table--dynamic-activity-meter)
  - [4. Modernized Keybinds & Page Navigation](#4-modernized-keybinds--page-navigation)
  - [5. Interactive Socket Inspection Drawer](#5-interactive-socket-inspection-drawer)
- [Building & Installation](#building--installation)
- [CLI Options & Usage](#cli-options--usage)
- [Keyboard Shortcuts](#keyboard-shortcuts)
- [Architecture & Implementation Details](#architecture--implementation-details)

---

## Project Overview

macOS provides a built-in `/usr/bin/nettop`, but it lacks modern interactive visual interfaces, responsive auto-scaling, customizable graph styles, and fine-grained session control. 

This project began with prototype Python monitors and evolved into pure C implementations designed for speed, zero external dependencies, minimal CPU utilization, and an aesthetically polished terminal experience inspired by `btop`.

---

## Binaries & Components

| Target | Source | Description |
| :--- | :--- | :--- |
| **`networktop`** | [`nettop.c`](file:///Users/azizzo/Source/PYTHON/netmon/nettop.c) | Flagship monitor featuring real-time Braille/Block history graphs, session tallying, dynamic activity indicators, socket drawer, and responsive terminal layout. |
| **`netmon`** | [`netmon.c`](file:///Users/azizzo/Source/PYTHON/netmon/netmon.c) | High-performance C monitor displaying per-process bandwidth and socket inspection. |
| **`ntop`** | [`ntop.c`](file:///Users/azizzo/Source/PYTHON/netmon/ntop.c) | Lightweight terminal network monitor. |
| *Python Scripts* | `*.py` | Reference prototypes (`netmon.py`, `ntop.py`, `nettop_mon.py`, `nettop_find_hogs.py`). |

---

## Key Features of `networktop`

### 1. Real-Time Flowing Network Chart
- **Dual-Band Visualization**:
  - **Upload (Tx)**: Displayed on the **top 3 rows**, ascending from the baseline in bold **Red** (`\033[38;2;224;108;117m`).
  - **Download (Rx)**: Displayed on the **bottom 4 rows**, descending from the baseline in bold **Green** (`\033[38;2;152;195;121m`).
- **Render Styles**:
  - `braille` (Default): High-resolution 2×4 dot Braille curves (`⢀`, `⣠`, `⣰`, `⣸`, `⣿`, etc.).
  - `block`: Distinct block-drawing steps (`▄`, `▅`, `▆`, `▇`, `█`).
- **Anti-Spike Smoothing**:
  - Implements a 2-pass smoothing stencil (`0.25 * prev + 0.50 * curr + 0.25 * next`) to produce natural, organic hills rather than jagged needles.
  - Features an adaptive scale floor (`CHART_MIN_SCALE = 64 KiB/s`) with decaying peak history to ensure background pings don't skew the chart scale.
- **Stats Panel**:
  - Right-justified info box displaying instantaneous rates in IEC (`KiB/s`, `MiB/s`) and Metric bits (`kbit/s`, `Mbit/s`), alongside session/lifetime volume totals.

### 2. Session Tally vs. Lifetime Totals
- **Session Tally (Default)**: Automatically zeroes byte counts upon launch to measure network transfer only during the active monitoring session.
- **Lifetime Totals (`--totals` / `t`)**: Toggle between active session delta and cumulative lifetime totals recorded since process boot.
- **Process Isolation**: Prevents long-running background daemons (such as `mDNSResponder`) from skewing session data.

### 3. Refined Process Table & Dynamic Activity Meter
- **Header**: Columns include `PID`, `Application / Process`, `Conns`, `Down/s`, `Up/s`, `Total Down`, `Total Up`, and `IN ↹ OUT`.
- **Expanded Process Width**: The compact `IN ↹ OUT` activity column (10 columns wide) maximizes horizontal room for full process names and paths.
- **Dynamic Activity Meter**:
  - Instead of static blocks, the character dynamically represents relative bandwidth load:
    - Low: `▄`
    - Moderate: `▅`
    - Medium: `▆`
    - Higher: `▇`
    - Peak / Very High: `█`
  - Inbound traffic is rendered in Green on the left; outbound traffic is rendered in Red on the right.

### 4. Modernized Keybinds & Page Navigation
- **Discreet Header Toggle**: The footer keybinds bar is hidden by default. In the top-right header, `[?] Show Keybinds` informs the user of help availability.
- **Navigation Controls**:
  - Arrow Up / Down (`↑` / `k`, `↓` / `j`): Select process row.
  - `Shift+Up` and `Shift+Down`: Full-page scrolling (supporting xterm `\033[1;2A`/`\033[1;2B`, rxvt `\033[a`/`\033[b`, and modified forms).
  - Legacy `PgUp`/`PgDn` bindings and tooltips were removed for a cleaner experience.

### 5. Interactive Socket Inspection Drawer
- Pressing `Enter` or `Space` expands a drawer underneath the active table displaying live sockets opened by the selected PID:
  - Protocol (`TCP` / `UDP`)
  - Local address & port (`IP:port`)
  - Foreign address & port (`IP:port`)
  - TCP State (`ESTABLISHED`, `LISTEN`, `CLOSE_WAIT`, etc.)
  - Per-socket byte metrics.

---

## Building & Installation

Requirements: macOS with Xcode Command Line Tools (`clang`).

```bash
# Build all targets (ntop, netmon, networktop)
make all

# Clean build artifacts
make clean

# Optional: Install ntop to /usr/local/bin
sudo make install
```

---

## CLI Options & Usage

```bash
./networktop [options]
```

### Options:
- `-u <seconds>`: Set polling update interval (default: `2.0` seconds).
- `--style <braille|block>`: Graph drawing style (default: `braille`).
- `--totals`: Launch with cumulative lifetime totals instead of starting a new session tally.
- `-h, --help`: Display usage summary.

---

## Keyboard Shortcuts

| Key | Action |
| :--- | :--- |
| `q` | Quit |
| `↑` / `k` | Move selection up |
| `↓` / `j` | Move selection down |
| `Shift+Up` | Scroll page up |
| `Shift+Down` | Scroll page down |
| `g` | Toggle network throughput chart |
| `G` | Jump to bottom of process list |
| `t` | Toggle session tally vs. lifetime totals |
| `s` | Cycle sort column (`Down/s`, `Up/s`, `Conns`, `Total Down`, `Total Up`, `PID`) |
| `d` | Toggle sort direction (Ascending / Descending) |
| `Enter` / `Space` | Open / close socket details drawer for selected process |
| `?` / `h` | Toggle footer keybinds help bar |

---

## Architecture & Implementation Details

- **Language & Standards**: C99 (`-std=c99 -Wall -Wextra -pedantic -O3`).
- **macOS Kernel APIs**:
  - `proc_pidinfo()` (`PROC_PIDLISTFDS`, `PROC_PIDFDSOCKETINFO`) to retrieve file descriptors, TCP/UDP connection state, and socket endpoints.
  - `sysctl()` with `CTL_NET`, `PF_ROUTE`, `NET_RT_IFLIST2` to query interface-level byte counters.
- **Rendering Pipeline**:
  - Double-buffered `FrameBuffer` dynamically allocated and written to stdout in a single write call to prevent terminal tearing and flicker.
  - Multi-byte UTF-8 width-aware string formatting to avoid border column shifts when displaying Box Drawing, Braille, and mathematical symbols.
