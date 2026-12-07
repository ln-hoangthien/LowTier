# MACE Telemetry Controller Daemon (`tier-prefetch-mon`)

The userspace control plane for **MACE: A Telemetry-Guided Adaptive Copy Engine for Tiered Memory Systems**. This lightweight, non-intrusive PMU daemon (pinned to Core 31 by `setup_kernel.sh`) monitors per-tier memory latency (Little's Law: $W = \frac{\Delta\text{TOR\_OCCUPANCY}}{\Delta\text{TOR\_INSERTS}} / f_{\text{uncore}}$), fast-tier demand-read bandwidth ($\text{BW} = \frac{\Delta\text{TOR\_INSERTS} \times 64\text{ B}}{\Delta t}$), and migration-worker copy interval ($T_{\text{int}}$) to dynamically tune prefetch lookahead distances and THP demotion store mode across all `*-MACE` kernel baselines (**AutoNUMA**, **Memtis**, **Nomad**, **Nomad-Alto**, **TPP**, **Colloid-TPP**, **Colloid-TPP-Alto**, **HybridTier**; **PACT-MACE** links `mig_cha_mon.c` and `mig_telemetry.c` directly into the PACT daemon).

---

## Key Features

1. **Uncore CHA PMU Discovery via `perf_event_open` (`mig_cha_mon.c`)**:
   - Discovers Intel Caching and Home Agent (CHA) devices (`/sys/devices/uncore_cha_*`).
   - Programs Table of Requests (TOR) demand-read counters (`TOR_OCCUPANCY`, `TOR_INSERTS`) filtered to local DRAM (`DRD_LOC`, fast tier) and remote/CXL memory (`DRD_REM`, slow tier) without MSR hacks or kernel modules.

2. **Little's Law Distance Pacing & Store-Mode Selection (`mig_telemetry.c`)**:
   - Samples real-time tier latencies ($L_{\text{slow}}$, $L_{\text{fast}}$), demand-read bandwidth, and migration-worker cacheline copy interval ($T_{\text{int}}$) by attaching `CPU_CLK_UNHALTED.THREAD` to a single dedicated migration worker (`async_promote`, `kmigraterd1`, `kswapd0`, `knuma_migrated`) matched against `/proc/vmstat` or `/proc/perfnomad`.
   - Computes lookahead distances ($\text{dist} = \text{clamp}(L / T_{\text{int}},\ \text{min},\ \text{max})$) with dual-alpha EMA smoothing and MLC-calibrated latency-cliff throttling (`440 ns` fast / `940 ns` slow).
   - Dynamically toggles 2 MB THP demotion between temporal ERMS (`demote_nt = 0`, forcing `d_dist = 0` to skip SWPF on unsaturated demotions) and AVX-512 NT stores (`demote_nt = 1`) with hysteresis on fast-tier saturation (`BW_fast > 64 GB/s` or `L_fast > 440 ns`).

3. **Direct Kernel Sysfs Integration**:
   - Writes updated controls to `/sys/kernel/mm/page_prefetch/{promote_distance,demote_distance,demote_nt}`.
   - Respects `/sys/kernel/mm/page_prefetch/{adaptive,min_distance,max_distance}` dynamically at runtime.

---

## Building & Usage

```bash
# Build binary
make

# Run in foreground with verbose output
sudo ./tier-prefetch-mon -v

# Run as a background daemon pinned to Core 31 (as launched by setup_kernel.sh)
sudo taskset -c 31 ./tier-prefetch-mon -d -c 0x1fffffe

# Stop daemon
sudo killall tier-prefetch-mon
```

### CLI Options

| Flag | Description |
| :--- | :--- |
| `-m, --mig-tid TID` | Explicit migration worker TID to monitor (`default`: auto-detect; `-1` disables) |
| `-c, --cpu-mask MASK` | CPU mask (hex/dec) for active workload cores (`default`: `0xffffff`; `0` disables CHA PMUs) |
| `-d, --daemon` | Run in background as a daemon |
| `-i, --interval-ms MS` | Sampling interval in milliseconds (`default`: `50`) |
| `-t, --t-copy-ns NS` | Fallback migration copy interval per cache line in ns (`default`: `18.0`) |
| `-H, --thp` | Force 2 MB THP latency thresholds |
| `-v, --verbose` | Enable verbose telemetry logging |
| `-h, --help` | Print usage help |
