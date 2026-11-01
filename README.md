# xnumemtop

A live, top-style dashboard for macOS that monitors:

1. **`💽 Volumes :: Disk Monitor`**: Attached volumes, mount points, storage space, and disk usage bars.
2. **`🧠 Memory :: RAM Monitor`**: System RAM breakdown (`TOTAL`, `USED`, `AVAILABLE`, `CACHED`, `FREE`) with trend indicators and interactive explanation (`?`).
3. **`🟪 CPU :: Core Usage Monitor`**: Per-core metrics (Performance vs Efficiency cores, Fahrenheit temperatures, Braille sparklines, usage bars, and GPU telemetry).
4. **`🟣 CPU :: Activity Graph`**: 60-second real-time historical CPU activity graph rendered in high-resolution Unicode Braille.
5. **`🔶 PROC :: Processes Monitor`**: Live process list sorted by CPU% or Memory%, interactive search/filter (`/`), and multi-column sorting (`s`).

---

## Preview

```text
  💽 Volumes :: Disk Monitor                                               

  VOLUME                  USED      FREE       TOTAL  USAGE
  ────────────────────────────────────────────────────────────────────────────
  250GB             156.24 GB 688.17 GB        2 TB  ██░░░░░░░░░░░░░░░░░░░░   7.8%
  TIMEMACHINE_2TB     1.16 TB 594.42 GB     1.75 TB  ███████████████░░░░░░░  66.0%
  Macintosh HD      816.99 GB 138.25 GB   994.66 GB  ██████████████████░░░░  82.1%
  ────────────────────────────────────────────────────────────────────────────

  🧠 Memory :: RAM Monitor                                                 

  MEMORY                  SIZE                 TOTAL  USAGE
  ────────────────────────────────────────────────────────────────────────────
  TOTAL                 32 GB                 32 GB  ██████████████████████ 100.0%
  USED               26.67 GB                 32 GB  ██████████████████░░░░  83.3%
  AVAILABLE           4.52 GB                 32 GB  ███░░░░░░░░░░░░░░░░░░░  14.1%
  CACHED              3.97 GB                 32 GB  ███░░░░░░░░░░░░░░░░░░░  12.4%
  FREE               563.9 MB                 32 GB  ░░░░░░░░░░░░░░░░░░░░░░   1.7%
  ────────────────────────────────────────────────────────────────────────────

▶ 🟪 CPU :: Core Usage Monitor                                 [ACTIVE] ◀

  CPU|GPU  TYPE          TEMP(°F)   STATS           USAGE
  ────────────────────────────────────────────────────────────────────────────
  TOTAL    ---              142°   12(8P|4E)       █████████░░░░░░░░░░░░░  41.2%
  C0       PERFORMANCE      142°   ⠤⠤⠤⠤⠤⠤⠤⣠  ███████████░░░░░░░░░░░  47.8%
  C1       PERFORMANCE      142°   ⠤⠤⠤⠤⠤⠤⠤⣠  ██████████░░░░░░░░░░░░  43.5%
  C2       PERFORMANCE      142°   ⠤⠤⠤⠤⠤⠤⠤⣠  █████████░░░░░░░░░░░░░  40.9%
  C3       PERFORMANCE      141°   ⠤⠤⠤⠤⠤⠤⠤⣠  ███████░░░░░░░░░░░░░░░  30.4%
  C4       PERFORMANCE      141°   ⠤⠤⠤⠤⠤⠤⠤⣰  ███████████████░░░░░░░  66.7%
  C5       PERFORMANCE      145°   ⠤⠤⠤⠤⠤⠤⠤⣰  ████████████░░░░░░░░░░  56.5%
  C6       PERFORMANCE      142°   ⠤⠤⠤⠤⠤⠤⠤⣰  ███████████░░░░░░░░░░░  52.2%
  C7       PERFORMANCE      143°   ⠤⠤⠤⠤⠤⠤⠤⣠  █████████░░░░░░░░░░░░░  39.1%
  C8       EFFICIENCY       141°   ⠤⠤⠤⠤⠤⠤⠤⣰  ███████████░░░░░░░░░░░  52.2%
  C9       EFFICIENCY       142°   ⠤⠤⠤⠤⠤⠤⠤⣠  ██████░░░░░░░░░░░░░░░░  29.2%
  C10      EFFICIENCY       141°   ⠤⠤⠤⠤⠤⠤⠤⣠  ████░░░░░░░░░░░░░░░░░░  17.4%
  C11      EFFICIENCY       141°   ⠤⠤⠤⠤⠤⠤⠤⣠  ████░░░░░░░░░░░░░░░░░░  17.4%
  GPU      ---              143°   16.60W 2/32G    ██████████████████░░░░  81.0%
  ────────────────────────────────────────────────────────────────────────────

  🟣 CPU :: Activity Graph                                                 

100% ┤                                                             
 75% ┤                                                             
 50% ┤                                                            ⣶
 25% ┤                                                            ⣿
  0% ┴────────────────────────────────────────────────────────────
      60s ago                                                   Now

  🔶 PROC :: Processes Monitor                                             

  PID      NAME                        CPU%▼     MEM%       MEMORY
  ────────────────────────────────────────────────────────────────────────────
  41144    Google Chrome Helper (Aper     0.5%     0.5%     165.2 MB
  55626    Google Chrome Helper (Aper     0.4%     0.4%     145.3 MB
  32453    Google Chrome Helper (Aper     0.4%     2.8%     902.2 MB
  81121    kitty                          0.4%     0.3%     102.7 MB
  49522    agy                            0.3%     1.2%     393.1 MB
  76779    agy                            0.2%     0.9%     300.5 MB
  87054    Google Chrome Helper (Aper     0.1%     0.4%     127.5 MB
  99843    lazygit                        0.1%     0.1%      32.4 MB
  31775    xnumemtop                      0.1%     0.0%       8.3 MB
  733      NotificationCenter             0.1%     0.1%      44.9 MB
  ────────────────────────────────────────────────────────────────────────────

  Tip: [Tab/Shift+Tab] Hop Section | [↑/↓] Nav/Scroll | [/] Search | [s] Sort | [?] Help | [q] Quit
```

---

## Color Thresholds

### CPU / GPU Temperatures (°F)
- **Below 105°**: Cyan
- **105° to 124°**: Green
- **125° to 144°**: Purple
- **145° to 169°**: Yellow
- **170° to 194°**: Orange
- **195° and above**: Red

### CPU Usage (%)
- **Below 16%**: Cyan (dimmed background `\033[48;5;23m`)
- **16% to 34%**: Blue (dimmed background `\033[48;5;18m`)
- **35% to 50%**: Purple (dimmed background `\033[48;5;53m`)
- **51% to 67%**: Yellow (dimmed background `\033[48;5;58m`)
- **68% to 84%**: Orange (dimmed background `\033[48;5;130m`)
- **85% to 100%**: Red (dimmed background `\033[48;5;52m`)

---

## Braille Sparklines

Each core displays an 8-character sparkline summarizing the last 16 samples using Unicode Braille transitions:

| Level | Range | Height | Steady Char |
| :--- | :--- | :--- | :--- |
| **LOW** | 1%–25% | 1 dot | `⣀` |
| **MED** | >25%–50% | 2 dots | `⣤` |
| **HIGH** | >50%–75% | 3 dots | `⣶` |
| **MAX** | >75%–100% | 4 dots | `⣿` |

---

## Interactive Controls

| Key | Action |
| :--- | :--- |
| **`<Tab>`** | Hop to next section (active section header highlighted with `▶ ... [ACTIVE] ◀`) |
| **`<Shift+Tab>`** | Hop to previous section |
| **`<Up>` / `<Down>`** | In `PROC`: navigate and scroll process list. In other sections: move between sections. |
| **`</>`** | Start real-time search / filter in `PROC` by process name or PID |
| **`<Esc>`** | Exit search mode and clear filter |
| **`s` / `S`** | Cycle sorting in `PROC`: `CPU%` → `MEM%` → `PID` → `NAME` |
| **`r` / `R`** | Toggle sort order (ascending vs descending) |
| **`?` or `h`** | Toggle Memory Explanation Guide (`AVAILABLE`, `CACHED`, `FREE`) |
| **`Space` / `Enter`**| Trigger immediate refresh |
| **`q` or `Q` / `Ctrl+C`** | Exit cleanly and restore terminal mode |

---

## Building and Running

```bash
cd /Users/azizzo/Source/OBJC/xnumemtop
make clean && make
./xnumemtop
```
