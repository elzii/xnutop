# AGENTS.md — Developer & AI Agent Operations Manual for `xnutop`

> **Project:** `xnutop` (formerly `xnumemtop`)  
> **Repository Root:** `/Users/azizzo/Source/OBJC/xnumemtop`  
> **Target OS:** macOS (Darwin 24+ / macOS Sequoia, Apple Silicon ARM64 & Intel x86_64)  
> **Languages & Frameworks:** Objective-C / C99, Cocoa, IOKit, CoreFoundation, IOBluetooth, libproc, Mach Subsystem.

---

## 1. Project Overview & Architecture

`xnutop` is a high-performance, real-time terminal dashboard engineered for macOS. It marries granular system telemetry (volumes, memory decomposition, per-core CPU usage, activity sparklines, and process resource utilization) with live network telemetry (per-interface bandwidth graphs, network socket drawers, process bandwidth monitors) and nearby Bluetooth peripheral discovery.

```
┌────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┐
│                                                        XNUTOP                                                          │
├──────────────────────────────────────────────────────┬─────────────────────────────────────────────────────────────────┤
│                     LEFT PANE                        │                           RIGHT PANE                            │
│         (Meters, Graphs & Bluetooth)                 │                   (50/50 Process Tables)                        │
├──────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────┤
│ 💽 Volumes :: Disk Monitor                          │ 🔶 PROC :: Processes Monitor (50% height)                       │
│   • APFS/HFS Volume sizes, used/free, sparkbars      │   • CPU%, MEM%, Memory Bytes, PID, Process Name                 │
│                                                      │   • '/' Search (red), 'k' Kill (-9), 'Enter' Inspect, 'Z' Zoom  │
│ 🧠 Memory :: RAM Monitor                             ├─────────────────────────────────────────────────────────────────┤
│   • Breakdown: TOTAL, USED, AVAILABLE, CACHED, FREE  │ 📡 NET :: Network Processes & Sockets (50% height)              │
│   • Mach vm_statistics64 + Darwin sysctl hw.memsize  │   • Sockets (libproc PROC_PIDLISTFDS), CONN, DOWN/s, UP/s       │
│                                                      │   • Bidirectional Activity Meter (IN ↹ OUT)                     │
│ 🟪 CPU :: Core Usage Monitor                         │   • 'Enter' Network Inspector (graph, sockets, PTR/WHOIS/trace) │
│   • TOTAL CPU, Core breakdown (P-cores / E-cores)    │   • 'Z' Zoom fullscreen; extends to bottom of right pane        │
│   • Temperature color coding, CPU usage color scales │                                                                 │
│   • GPU utilization, wattage, and shared RAM         │                                                                 │
│                                                      │                                                                 │
│ 🟣 CPU :: Activity Graph (hidden unless --graph-cpu) │                                                                 │
│   • 60-second Unicode braille activity graph         │                                                                 │
│                                                      │                                                                 │
│ 🌐 NET :: Bandwidth Monitor                          │                                                                 │
│   • Upload/Download graph (braille) & rate stats box │                                                                 │
│   • Live interface switching (en0, en7, lo0, utun0)  │                                                                 │
│                                                      │                                                                 │
│ 🌀 BLUETOOTH :: Nearby Devices                       │                                                                 │
│   • Native IOBluetoothDeviceInquiry scanner          │                                                                 │
│   • Signal RSSI meter, Status, MAC addresses         │                                                                 │
│   • 'Enter' BT Inspector (RSSI graph, Octet 0, OUI)  │                                                                 │
│   • 'Z' Zoom fullscreen; extends to bottom of left   │                                                                 │
├──────────────────────────────────────────────────────┴─────────────────────────────────────────────────────────────────┤
│ 💡 Pinned Status Bar: [Tab] Section | [←/→] Panes | [↑/↓] Select | [/] Search | [k] Kill | [i] Info | [?] Help | [q]   │
└────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┘
```

- **Full-Screen 2-Page, 3-Column Info Screen (`i` toggle, `<` / `>` pages)**:
  - **Page `< 1/2 >`**: Left (`💾 RAM`, `📟 GPU`, `🅰️ CPU`, `🌐 NETWORK`, `🔋 BATTERY`), Middle (white-header `💻 SYSTEM`), and Right (`#FE256D` `🚀 IBOOT` + `⏏️ USB`).
  - **Page `< 2/2 >`**: Left (`💾 STORAGE & NVME`, `⚡ POWER & PMU`), Middle (`🧬 KERNEL & VM ENGINE`, `🎛️ HID & SENSORS`), and Right (`🖥️ DISPLAYS & AGX`, `🔊 AUDIO & PORTS`).
  - Powered natively via Mach/IOKit/Metal/CoreGraphics/CoreAudio (`cols >= 180` 3-col, `120..179` 2-col, `< 120` stacked), with full-column-width color banners (`pad_info_col_line` supporting 256-color and 24-bit truecolor) and `▐` overflow scrollbar.

---

## 2. Source Tree Layout

- **`main.m`**:
  - Application entry point, CLI flags (`--interval`, `--graph-cpu`, `--proc-icons`, `--once`, `--help`), terminal compositor, event loop (`poll()`), signal handling (`SIGWINCH`, `SIGINT`).
  - System metrics collectors: Disks via `statfs`, Memory via `host_statistics64`, CPU/GPU via `host_processor_info` and IOKit SMC/AGX.
  - Process monitor: `libproc` process traversal (`proc_listpids`, `proc_pidinfo`), delta CPU calculation, per-PID CPU/GPU/MEM ring-buffer history (`ProcHistSlot`), incremental search (`/`), `SIGKILL` confirmation modal (`k`), and **Process Inspector** modal (`<Enter>`) with spawn lineage, `KERN_PROCARGS2`/`procargs` argument extraction, `ps` snapshot, and 0.5s live Braille/bar telemetry.
  - Side-by-side dual-pane dashboard compositor (`left_w + 3 + right_w == cols`), dimmed-background modal overlay renderer, and 3-column `xnu_info` screen renderer (`render_info_screen`).
  - Viewport scrollbars (`\x1b[38;5;248m▐`), mouse wheel scrolling, and pinned bottom status bar renderer.
- **`xnu_info.m` / `xnu_info.h`**:
  - Standalone (`main()`) and embedded (`-DXNU_INFO_EMBEDDED`) 2-page hardware, firmware, kernel & network info engine.
  - Exposes `xnu_info_run_with_callback`, `xnu_info_run_dual_with_callback`, `xnu_info_run_tri_with_callback`, and `xnu_info_run_pages_with_callback`.
  - Native frameworks with zero child processes: Mach VM (`RAM`, `KERNEL & VM`), Metal + `AGXAccelerator` (`GPU`, `DISPLAYS & AGX`), `host_processor_info` (`CPU`), `SystemConfiguration`/`getifaddrs` + `NSURLSession` (`NETWORK`), IOKit `IOUSBHostDevice` (`⏏️ USB`), `AppleSmartBattery` (`🔋 BATTERY`), `IODeviceTree` (`💻 SYSTEM` + `🚀 IBOOT` `DRTB` profiler & breadcrumbs), `AppleEmbeddedNVMeController`/`IOBlockStorageDriver`/`getmntinfo` (`💾 STORAGE & NVME`), `IOPMrootDomain` (`⚡ POWER & PMU`), `IOHIDEventService` (`🎛️ HID & SENSORS`), and `CoreGraphics`/`CoreAudio`/`IOThunderboltController`/`ANEHWDevice` (`🖥️ DISPLAYS & AGX`, `🔊 AUDIO & PORTS`).
- **`netmon.c` / `netmon.h`**:
  - Asynchronous network monitoring engine.
  - Background worker thread collecting network interfaces via `getifaddrs`, bandwidth rates via sysctl routing socket queries.
  - Socket inspection via `proc_pidinfo(PROC_PIDLISTFDS)` for TCP/UDP connections.
  - Network process table formatting, multi-column sorting, `▐` scrollbar, ASCII/Braille chart rendering, and `utf8_char_step` / `term_display_width` (`wcwidth` + `U+FE0F` emoji presentation handling).
- **`bluetooth.m` / `bluetooth.h`**:
  - Native macOS `IOBluetooth` (`IOBluetoothDeviceInquiry`) + `CoreBluetooth` (`CbRssiMonitor` via `CBCentralManager` `readRSSI` and BLE scan) integration.
  - Scans paired and nearby Bluetooth devices, monitors RSSI changes for inquiry responders and connected/advertising BLE peripherals, classifies device classes (Keyboards, Trackpads, Watches, Audio, Phones).
  - Thread-safe table renderer with sorting, `▐` scrollbar, and signal bar formatting.
- **`Makefile`**:
  - Builds the binary `xnutop` with Clang (`cc -std=c99 -Wall -Wextra -O2 -DXNU_INFO_EMBEDDED`), linking `Foundation`, `CoreServices`, `IOKit`, `CoreFoundation`, `IOBluetooth`, `CoreBluetooth`, `SystemConfiguration`, `Metal`, `CoreGraphics`, `CoreAudio`, and `pthread`.
  - Compiles `main.m`, `netmon.c`, `bluetooth.m`, and `xnu_info.m`.
- **`TRANSCRIPT.md`**:
  - Human-readable chronological log of the complete agentic development process.

---

## 3. Core Architectural Rules & Conventions

When modifying this codebase, **always adhere to the following strict conventions**:

### A. Dual-Pane Compositor & Width Guarantee
1. **Never let a rendered line exceed `cols`**:
   The compositor computes:
   - `left_w = (cols >= 180) ? 82 : 80;`
   - `right_w = cols - left_w - 3;`
   - Separator divider: `" │ "` (width 3).
   - Total width: `left_w + 3 + right_w == cols`.
2. Every line in the left and right buffers **must be passed through `pad_line_to_width`** (which safely clamps and pads to the exact column width).
3. Any character string formatting and slicing (`pad_line_to_width`, `get_slice_dimmed`, `append_detail_wrapped`) MUST use `utf8_char_step` / `term_display_width` (`wcwidth` after UTF-8 `LC_CTYPE` locale setup, plus `U+FE0F` emoji presentation detection) rather than `strlen` or byte heuristics, ensuring wide emojis (`❎`, `⏏️`, `🅰️`, `ℹ️`), Braille (`⣿`), bullets (`●`), and arrows (`▲`/`▼`) never shift panel borders or wrap lines.
4. Omit `[ACTIVE]` text badges, leading `▶` markers, and trailing `◀` markers from section headers; active styling (`\x1b[48;5;250;38;5;236;1m`) indicates focus cleanly across terminal themes.
5. Draw right-edge scrollbars using `\x1b[38;5;248m▐\x1b[0m` in `PROC`, `NET_PROC`, `BLUETOOTH`, Process Inspector, and overflowing `Info` screens.

### B. Table Column Alignment & Sorting Carets
1. **Space before Sorting Caret**: Always format table column headers with a space preceding the sorting indicator (e.g. `CPU% ▼`, `DOWN/s ▼`, `STATUS ▼`).
2. **Width Preservation**: The display width of a column header MUST remain identical whether the column is currently sorted or unsorted. Padded spaces must compensate so columns do not shift left or right when sorting is toggled.
3. **No Bottom Separator on Terminal Lists**:
   - `🌀 BLUETOOTH :: Nearby Devices` (bottom of Right Pane) omits its bottom separator rule and expands dynamically to row `rows - 1`. Right-pane tables share vertical space at ~45% `PROC`, ~38% `NET_PROC`, and ~17% `BLUETOOTH`.

### C. Polling & Event Loop Decoupling
1. **Zero UI Blocking**: Network polling (`netmon`) and Bluetooth scanning (`bluetooth`) run on dedicated background threads.
2. The UI event loop in `main.m` must never perform blocking network or I/O operations. User input (`Tab`, arrow keys, mouse clicks) must redraw instantly without waiting for an interval timer.
3. Always synchronize shared state access using the respective subsystem mutex (`pthread_mutex_lock(&g_mutex)` for netmon, `pthread_mutex_lock(&g_bt_mutex)` for bluetooth).

---

## 4. Keybindings & Interactive Controls

| Key / Action | Scope | Description |
| :--- | :--- | :--- |
| `Tab` / `Shift+Tab` | Global | Hop focus forward / backward across all 8 dashboard sections |
| `←` / `→` (Left/Right) | Global / Net Chart | Switch active pane or cycle monitored network interface (`en0`, `en7`, `lo0`, `bridge0`, etc.) |
| `↑` / `↓` (Up/Down) | Active List | Navigate / scroll selected row in the currently focused list (`PROC`, `NET_PROC`, or `BLUETOOTH`) |
| `s` / `S` | Active Table | Cycle sort column in active table |
| `r` / `R` | Active Table | Reverse sorting direction (`▼` Descending ⇋ `▲` Ascending) |
| `c` | Proc / Net Proc | Toggle CPU `PER CORE` vs `TOTAL` percentages in `PROC`; sort `CONN` in `NET_PROC` |
| `C` / `m` / `p` / `n` | Active Table | Direct jump sort: `C` (CPU%), `m` (Mem), `p` (PID/Type), `n` (Name) |
| `Enter` | Proc / Net / BT | Open Inspector modal: Process Inspector (`PROC`), Network Inspector (`NET`), or Bluetooth Inspector (`BLUETOOTH`) |
| `z` / `Z` | Proc / Net / BT | Toggle tmux-style fullscreen zoom for active table; displays red `🔍 ZOOMED :: <SECTION>` on right of status bar |
| `/` | Proc | Enter incremental process search mode (query & matches highlighted in red) |
| `k` / `K` | Proc / Inspector | Open `kill -9` (`SIGKILL`) confirmation dialog for selected / inspected PID |
| `i` / `I` | Global / Info | Toggle full-screen 2-page, 3-column `xnu_info` dashboard |
| `<` / `>` | Info | Switch Info page (`< 1/2 >` ⇋ `< 2/2 >`); `←` / `→` also supported in Info mode |
| `t` / `T` | Net Proc | Toggle session bandwidth totals vs lifetime interface totals |
| `?` | Global | Toggle centered Help overlay modal (dimmed background) |
| `Esc` | Global / Modals | Open `XNUTOP` Escape Menu (`Persist Settings` ~/.config/xnutop/xnutop.conf + `Quit`), or close active modal/Info/Search |
| `q` / `Ctrl+C` | Global | Clean exit, restoring terminal raw mode and cursor visibility |
| **Mouse Click / Wheel** | Global | Click headers to focus, column headers to sort, interface badge to cycle; scroll wheel scrolls `PROC`, `NET_PROC`, `BLUETOOTH`, Process Inspector, and `Info` |

---

## 5. Mandatory Agent Protocol: Updating the Transcript

Whenever the USER prompts:
> **`"Update transcript"`** (or any variation like *"update the transcript"*, *"refresh TRANSCRIPT.md"*):

The agent **MUST ALWAYS** execute the following update procedure:
1. Locate the active session transcript at:
   `/Users/azizzo/.gemini/antigravity-cli/brain/<conversation-id>/.system_generated/logs/transcript.jsonl`
2. Parse all steps (including `USER_INPUT`, `PLANNER_RESPONSE`, tool executions, and file modifications).
3. Regenerate or update `/Users/azizzo/Source/OBJC/xnumemtop/TRANSCRIPT.md`:
   - Include the full chronological narrative from Turn 1 to the latest turn.
   - Document user prompts, engineering decisions, bug root causes, file diffs, and verification steps.
4. Verify that `TRANSCRIPT.md` is complete, properly formatted with GitHub Flavored Markdown, and saved cleanly.

---

## 6. Session Additions Log (Latest Feature Milestone)

- **Clean UI & CLI Options**: Removed `[ACTIVE]` text from headers; hid `CPU :: Activity Graph` by default (opt-in via `--graph-cpu`) so `PROC` dynamically expands to fill left-pane height.
- **Interactive Process Controls**: Added `/` incremental process search in bold red, `k` `SIGKILL` (`kill -9`) confirmation modal, and `<Enter>` **Process Inspector** modal with spawn lineage (`PPID` chain), `KERN_PROCARGS2` / `procargs` argument parsing, `ps` snapshot, and 0.5s live CPU / Apple Silicon `AGXAccelerator` GPU / MEM bars & Braille history graphs.
- **Scrollbars & Mouse Scrolling**: Added `\x1b[38;5;248m▐` scrollbars and mouse-wheel support to `PROC`, `NET_PROC`, `BLUETOOTH`, Process Inspector, and `Info`.
- **UTF-8 Display Width Precision**: Added `setlocale(LC_CTYPE, ...)` + `wcwidth`-backed `utf8_char_step` (including `U+FE0F` variation selector-16 handling) in `netmon.c` and shared across `pad_line_to_width`, `get_slice_dimmed`, and modal wrappers.
- **2-Page, 3-Column `xnu_info` Integration (`i`, `<` / `>`)**: Integrated `xnu_info.m` with Page 1 (`RAM`/`GPU`/`CPU`/`NETWORK`/`🔋 BATTERY` | white `💻 SYSTEM` | `#FE256D` `🚀 IBOOT` + `⏏️ USB`) and Page 2 (`💾 STORAGE & NVME` + `⚡ POWER & PMU` | `🧬 KERNEL & VM ENGINE` + `🎛️ HID & SENSORS` | `🖥️ DISPLAYS & AGX` + `🔊 AUDIO & PORTS`), full-column-width banners (including 24-bit truecolor), decoded `DRTB` boot profiler & breadcrumbs, `IODeviceTree:/chosen` properties, `gpu-core-count` `CFNumber` fix, responsive collapse, and overflow scrollbar support.
