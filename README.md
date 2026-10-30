# xnumemtop

A live, top-style dashboard for macOS that monitors attached **disks/volumes** and **system memory**, building on the architecture and visual design of `xnuvolumes`.

Instead of tracking recent filesystem events, `xnumemtop` provides a real-time memory monitor featuring live progress graphs with trend indicators for:

- `TOTAL`
- `USED`
- `AVAILABLE`
- `CACHED`
- `FREE`

---

## Preview

```text
 💽 🧠  xnumemtop :: Live Volume & Memory Monitor                               

  VOLUME                    USED      FREE       TOTAL  USAGE
  ──────────────────────────────────────────────────────────────────────────────
  250GB               156.28 GB 694.65 GB        2 TB  ██░░░░░░░░░░░░░░░░░░░░░░░░░░   7.8%
  TIMEMACHINE_2TB       1.15 TB 600.94 GB     1.75 TB  ██████████████████░░░░░░░░░░  65.6%
  Macintosh HD        803.92 GB 163.13 GB   994.66 GB  ███████████████████████░░░░░  80.8%
  ──────────────────────────────────────────────────────────────────────────────
  Updated: 2026-10-30 14:24:00     Refresh: 5s     Volumes: 3
  Press '?' for memory help | 'q' or Ctrl+C to quit

  MEMORY                    SIZE                 TOTAL  USAGE
  ──────────────────────────────────────────────────────────────────────────────
  TOTAL                   32 GB                 32 GB  ████████████████████████████ 100.0%
  USED                 23.49 GB                 32 GB  █████████████████████░░░░░░░  73.4%
  AVAILABLE             7.74 GB                 32 GB  ███████░░░░░░░░░░░░░░░░░░░░░  24.2%
  CACHED                7.03 GB                 32 GB  ██████░░░░░░░░░░░░░░░░░░░░░░  22.0%
  FREE                 732.2 MB                 32 GB  █░░░░░░░░░░░░░░░░░░░░░░░░░░░   2.2%
  ──────────────────────────────────────────────────────────────────────────────
  Tip: Press '?' to explain the difference between Available, Cached, and Free.
```

When pressing `?`, an interactive explanation appears right below the memory graph:

```text
  ┌── Memory Breakdown Guide ('?' to hide) ─────────────────────────────────────┐
  │ • AVAILABLE: Memory ready for apps without disk paging.                    │
  │              Formula: AVAILABLE = FREE + CACHED                            │
  │ • CACHED:    Files and purgeable data kept in RAM for speed.               │
  │              macOS frees this instantaneously when apps need memory.       │
  │ • FREE:      Completely unallocated RAM with no data stored.               │
  │              macOS keeps this low (unused RAM is wasted RAM).              │
  └─────────────────────────────────────────────────────────────────────────────┘
```

---

## Memory Concepts: Available vs Cached vs Free

| Metric | macOS Mach VM Mapping | Description |
| :--- | :--- | :--- |
| **AVAILABLE** | `Free + Cached` (or `Total - Used`) | Total RAM that can be handed to applications immediately without having to page memory out to disk or swap. |
| **CACHED** | `Purgeable + External (file-backed)` | Disk cache and reusable data held in RAM so reopening files or apps is instantaneous. macOS releases these pages instantaneously when an app needs memory. |
| **FREE** | `Free Count` | Raw, completely unallocated RAM containing zeros or garbage. On macOS, free memory is deliberately kept small because unused RAM is wasted RAM. |
| **USED** | `App + Wired + Compressed` | Actively utilized memory that cannot be discarded without paging out or terminating processes. |
| **TOTAL** | `hw.memsize` | Total physical RAM installed in the machine. |

---

## Features & Visual Style

- **Volume and Disk Space**: Scans `/Volumes/*` and displays `USED`, `FREE`, `TOTAL`, and percentage usage bars matching `xnuvolumes`.
- **System Memory**: Reads Darwin Mach VM statistics (`HOST_VM_INFO64`) and physical hardware memory (`hw.memsize`) using 64-bit page calculations.
- **Trend Flashing**: Filled progress bar blocks flash:
  - **Flashing Green**: Usage grew since previous sample.
  - **Flashing Red**: Usage shrank since previous sample.
  - **Cyan**: Stable since previous sample.
- **Interactive TTY**:
  - `?` or `h`: Toggle the interactive memory explanation guide.
  - `q` or `Q`: Graceful exit.
  - `Space` / `Enter`: Trigger immediate refresh without waiting for interval.
  - `Ctrl+C`: Gracefully restore terminal mode and cursor.

---

## Building and Running

### Requirements
- macOS (tested on macOS 14 / macOS 15+ Apple Silicon and Intel)
- Clang / Xcode Command Line Tools

### Compilation
```bash
make
```

### Running
```bash
./xnumemtop
```

### Options
```bash
# Refresh every 2 seconds
./xnumemtop --interval 2

# Run a single sample and exit (similar to top -l 1)
./xnumemtop --once

# Show help and usage options
./xnumemtop --help
```
