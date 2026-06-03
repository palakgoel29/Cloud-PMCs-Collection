# collectPMCs.sh

A self-contained bash script that collects AMD Performance Monitoring Counter (PMC) data from any AMD XML event file and produces a colour-coded Excel report.

---

## How it works

1. Parses the XML event file at runtime. Every event is split into two lists: regular PMC events (≤ 0xEFFF) and IBS events (≥ 0xF000), since they use different hardware mechanisms.
2. PMC events are collected in groups of 5 (Zen has 6 GP counters; one slot kept spare). For each group, `perf stat -e ... -- stress-ng` launches a fresh stress-ng workload and perf inherits into all its child workers, so every event is counted against the real CPU load with no multiplexing.
3. IBS events are collected separately using `perf record -e ibs_fetch -e ibs_op -- stress-ng`. The dedicated `ibs_fetch` / `ibs_op` PMU samples are then decoded by Python to derive per-event counts from the raw IBS MSR bit fields.
4. Post-processes everything into a CSV and a colour-coded XLSX workbook with four sheets: **PMC Results**, **Needs Attention** (zero-count events), **IBS Results**, and **System Info**.

---

## Requirements

The script will attempt to install missing dependencies automatically via `apt-get` (suppress with `-S`):

- `perf` (`linux-tools-common`, `linux-tools-generic`)
- `stress-ng`
- `python3` + `openpyxl`
- `curl`, `lscpu`

---

## Usage

```bash
./collectPMCs.sh <events.xml> [options]
```

`<events.xml>` must be the **first argument**.

---

## CLI Options

| Flag | Description | Default |
|------|-------------|---------|
| `<events.xml>` | AMD PMC events XML file. Must be the first argument. | *(required)* |
| `-d <sec>` | `stress-ng --timeout` per group. Each group of 5 events spawns its own stress-ng for this duration. Also used for the IBS collection window. | `20` |
| `-c <n>` | Number of `stress-ng --cpu` worker threads. `0` uses all logical CPUs. | `0` |
| `-o <dir>` | Output directory where all result files are written. | `pmc_run_<timestamp>` |
| `-S` | Skip dependency installation. Use this if all tools are already installed or if you do not have sudo for `apt-get`. | off |
| `-T` | Skip kernel tunable adjustments. By default the script sets `perf_event_paranoid=-1`, `kptr_restrict=0`, `nmi_watchdog=0`, CPU governor to `performance`, and loads the `msr` module. Pass `-T` to leave these unchanged. | off |
| `-y` | Auto-approve the kernel tunable changes without the interactive `[y/N]` prompt. Required for non-interactive / CI runs. | off |
| `-h` | Print usage and exit. | — |

---

## Output files

All files are written to the output directory (`pmc_run_<timestamp>` by default).

| File | Contents |
|------|----------|
| `pmc_results.xlsx` | Colour-coded Excel workbook with four sheets: **PMC Results** (all PMC events, red=0, amber=not counted), **Needs Attention** (just the zero-count events for triage), **IBS Results** (sample-derived IBS event counts), **System Info** (run metadata). |
| `pmc_results.csv` | Plain CSV of PMC events with columns: Event value, umask, Event Name, Count. |
| `result.txt` | Raw `perf stat` output for all PMC groups, for debugging. |
| `groups.txt` | Per-group debug log. For every group: the events it contained, the exact `perf stat` command used, and `ok`/`partial` status. Each `COMMAND:` block is a copy-pasteable one-liner so you can re-run any failing group in isolation. Ends with a summary line. |
| `ibs.data` | Raw IBS sample data captured by `perf record`. |
| `ibs_result.tsv` | Decoded IBS event counts (event_name TAB count). |
| `system_info.txt` | System metadata: hostname, kernel, CPU family/model/stepping, cloud provider, instance type, run parameters. |
| `events.tsv` | PMC event manifest (event hex, umask hex, perf name). |
| `ibs_events.tsv` | IBS event manifest. |

---

## Examples

**Standard run — all CPUs, 20s per group, auto-approve kernel knobs:**
```bash
./collectPMCs.sh Zen5_0x1a_0x1_core.events.xml -y
```

**Quick smoke test — 5s per group:**
```bash
./collectPMCs.sh Zen5_0x1a_0x1_core.events.xml -d 5 -y
```

**Single-core measurement, named output directory:**
```bash
./collectPMCs.sh Zen5_0x1a_0x1_core.events.xml -c 1 -o zen5_single_core -y
```

**Long stable run for production characterization:**
```bash
./collectPMCs.sh Zen5_0x1a_0x1_core.events.xml -d 60 -o zen5_production -y
```

**Skip installation and kernel tuning (already configured system):**
```bash
./collectPMCs.sh Zen5_0x1a_0x1_core.events.xml -S -T -y
```

---

## Estimated runtime

```
Total time ≈ (PMC groups × duration) + duration  (IBS run)
           = (ceil(PMC events / 5) + 1) × -d
```

For the Zen5 XML (175 PMC + 103 IBS events → 35 PMC groups + 1 IBS run) with default `-d 20`:

```
(35 + 1) × 20 = 720s ≈ 12 minutes
```

---

## Debugging `partial` groups

If the progress output shows `partial` for any group (e.g. `[41/41] 3 events partial`), it means at least one event in that group could not be programmed by perf. Other events in the same group may still have valid counts.

To investigate, open `<outdir>/groups.txt` and find the matching group block. Each block lists the events it contained and the exact `perf stat` command. You can copy the `COMMAND:` line and re-run it in your shell to reproduce the failure interactively.

Useful one-liners:

```bash
# Jump straight to all partial groups
grep -B2 -A12 "STATUS: partial" pmc_run_<ts>/groups.txt

# Total counts at a glance
tail -3 pmc_run_<ts>/groups.txt

# Re-run group 41 manually (copy the COMMAND line from groups.txt)
sudo perf stat -e cpu/event=0xf292,umask=0x0,name=foo/,... -- stress-ng --cpu 0 --timeout 20
```

To find the single bad event in a partial group, bisect: re-run the command with the first half of the `-e` list, then the second half, then narrow down. The offending event will show `<not counted>` or `<not supported>` in perf's output — usually meaning the encoding isn't supported on your CPU rev or by your kernel's perf driver.

---

## Kernel tunables applied

The script shows a table of proposed changes and asks for approval before applying (bypass with `-y`, skip entirely with `-T`). All changes are runtime-only and do not persist across reboot.

| Knob | Value set | Reason |
|------|-----------|--------|
| `kernel.perf_event_paranoid` | `-1` | Allow unprivileged perf to read all events |
| `kernel.kptr_restrict` | `0` | Allow kernel symbols in perf output |
| `kernel.nmi_watchdog` | `0` | Free the 1 PMC slot consumed by the NMI watchdog |
| `cpufreq scaling_governor` | `performance` | Lock CPU to max frequency for stable counts |
| `msr` kernel module | loaded | Required by some perf event groups |

---

## Notes

- The script targets **AMD processors**. It will warn and pause for 5 seconds if an Intel CPU is detected.
- Tested against Family 1Ah (Zen 5). Should work on Family 17h (Zen/Zen2) and 19h (Zen3/Zen4) with appropriate XML files.
- Events are collected in groups of 5 to stay within the 6 available hardware PMC registers without multiplexing — all counts are exact measurements, not scaled estimates.
