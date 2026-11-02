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
│                  (System Monitor)                    │                        (Network Monitor)                        │
├──────────────────────────────────────────────────────┼─────────────────────────────────────────────────────────────────┤
│ 💽 Volumes :: Disk Monitor                          │ 🌐 NET :: Bandwidth Monitor                                     │
│   • APFS/HFS Volume sizes, used/free, sparkbars      │   • Upload/Download graph (braille) & rate stats box            │
│                                                      │   • Live interface switching (en0, en7, lo0, bridge0, utun0)    │
│ 🧠 Memory :: RAM Monitor                             ├─────────────────────────────────────────────────────────────────┤
│   • Breakdown: TOTAL, USED, AVAILABLE, CACHED, FREE  │ 📡 NET :: Network Processes & Sockets                           │
│   • Mach vm_statistics64 + Darwin sysctl hw.memsize  │   • Sockets (libproc PROC_PIDLISTFDS), CONN, DOWN/s, UP/s       │
│                                                      │   • Bidirectional Activity Meter (IN ↹ OUT)                     │
│ 🟪 CPU :: Core Usage Monitor                         ├─────────────────────────────────────────────────────────────────┤
│   • TOTAL CPU, Core breakdown (P-cores / E-cores)    │ 🌀 BLUETOOTH :: Nearby Devices                                  │
│   • Temperature color coding, CPU usage color scales │   • Native IOBluetoothDeviceInquiry scanner                     │
│   • GPU utilization, wattage, and shared RAM         │   • Signal RSSI meter (████ -55dBm), Status, MAC addresses      │
│                                                      │   • Extends dynamically to bottom of right pane                 │
│ 🟣 CPU :: Activity Graph                             │                                                                 │
│   • 60-second Unicode braille activity graph         │                                                                 │
│                                                      │                                                                 │
│ 🔶 PROC :: Processes Monitor                         │                                                                 │
│   • CPU%, MEM%, Memory Bytes, PID, Process Name      │                                                                 │
│   • Extends dynamically to bottom of left pane       │                                                                 │
├──────────────────────────────────────────────────────┴─────────────────────────────────────────────────────────────────┤
│ 💡 Pinned Status Bar: [Tab/Shift+Tab] Hop Section | [←/→] IF/Panes | [↑/↓] Select | [s] Sort | [r] Rev Sort | [?] Help │
└────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┘
```

---

## 2. Source Tree Layout

- **`main.m`**:
  - Application entry point, terminal compositor, event loop (`poll()`), signal handling (`SIGWINCH`, `SIGINT`).
  - System metrics collectors: Disks via `statfs`, Memory via `host_statistics64`, CPU/GPU via `host_processor_info` and IOKit SMC/AGX.
  - Process monitor: `libproc` process traversal (`proc_listpids`, `proc_pidinfo`), delta CPU calculation, and memory aggregation.
  - Side-by-side terminal compositor (`left_w + 3 + right_w == cols`).
  - Viewport scroll manager, pinned bottom status bar renderer.
- **`netmon.c` / `netmon.h`**:
  - Asynchronous network monitoring engine.
  - Background worker thread collecting network interfaces via `getifaddrs`, bandwidth rates via sysctl routing socket queries.
  - Socket inspection via `proc_pidinfo(PROC_PIDLISTFDS)` for TCP/UDP connections.
  - Network process table formatting, multi-column sorting, and ASCII/Braille chart rendering.
- **`bluetooth.m` / `bluetooth.h`**:
  - Native macOS `IOBluetooth` integration using `IOBluetoothDeviceInquiry`.
  - Scans paired and nearby Bluetooth devices, monitors RSSI changes, classifies device classes (Keyboards, Trackpads, Watches, Audio, Phones).
  - Thread-safe table renderer with sorting and signal bar formatting.
- **`Makefile`**:
  - Builds the binary `xnutop` with Clang (`cc -std=c99 -Wall -Wextra -O2`), linking `Foundation`, `CoreServices`, `IOKit`, `CoreFoundation`, `IOBluetooth`, and `pthread`.
  - Automatically creates a symlink `xnumemtop -> xnutop`.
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
3. Any character string formatting must account for multi-byte Unicode characters (such as Braille `⣿`, bullets `●`, and arrows `▲`/`▼`) using `term_display_width` rather than `strlen`.

### B. Table Column Alignment & Sorting Carets
1. **Space before Sorting Caret**: Always format table column headers with a space preceding the sorting indicator (e.g. `CPU% ▼`, `DOWN/s ▼`, `STATUS ▼`).
2. **Width Preservation**: The display width of a column header MUST remain identical whether the column is currently sorted or unsorted. Padded spaces must compensate so columns do not shift left or right when sorting is toggled.
3. **No Bottom Separator on Terminal Lists**:
   - Both `🔶 PROC :: Processes Monitor` (bottom of Left Pane) and `🌀 BLUETOOTH :: Nearby Devices` (bottom of Right Pane) must omit bottom separator rules. They dynamically expand to display as many rows as the terminal height allows down to row `rows - 1`.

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
| `c` / `m` / `p` / `n` | Active Table | Direct jump sort: `c` (CPU/Conn), `m` (Mem), `p` (PID/Type), `n` (Name) |
| `Enter` | Net Proc | Toggle detailed socket drawer for selected network process |
| `t` / `T` | Net Proc | Toggle session bandwidth totals vs lifetime interface totals |
| `?` | Memory / Help | Toggle Memory Breakdown Guide tooltip |
| `q` / `Ctrl+C` | Global | Clean exit, restoring terminal raw mode and cursor visibility |
| **Mouse Click** | Global | Click any section header to focus it; click table column headers to sort; click interface badge to cycle |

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
