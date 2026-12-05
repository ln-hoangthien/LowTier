#!/bin/bash
# ===================================================================
# Multi-Kernel NUMA & Tiered Memory Performance Monitor
# Measures VMSTAT faults, kernel-specific tiering counters, and bandwidth
# Calculates before/after deltas and outputs performance summary reports
#
# Usage:
#   $0 --start                    # 1. Capture baseline counters before execution
#   $0 --stop [COMMAND...]        # 2. Capture final counters, calculate deltas & report
#   $0 --cleanup                  # 3. Stop sampler and remove session temp files
#   $0 <command>                  # 4. Standalone wrapper execution mode
# ===================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"

source "${SCRIPT_DIR}/common.sh"
source "${SCRIPT_DIR}/cpu_config.sh"

# Session-based state files to decouple start, execution, and stop
PERF_STATE_DIR="${PERF_STATE_DIR:-/tmp}"
PERF_SESSION_ID="${PERF_SESSION_ID:-${PPID}}"
STATE_META="${PERF_STATE_DIR}/perf_monitor_${PERF_SESSION_ID}.meta"
STATE_VMSTAT="${PERF_STATE_DIR}/perf_monitor_${PERF_SESSION_ID}.vmstat"
STATE_PERFNOMAD="${PERF_STATE_DIR}/perf_monitor_${PERF_SESSION_ID}.perfnomad"
STATE_DAEMON_CPU="${PERF_STATE_DIR}/perf_monitor_${PERF_SESSION_ID}.daemon_cpu"
STATE_TS_PID="${PERF_STATE_DIR}/perf_monitor_${PERF_SESSION_ID}.ts_pid"
STATE_UNCORE="${PERF_STATE_DIR}/perf_monitor_${PERF_SESSION_ID}.uncore"

TS_MON_SRC="${SCRIPT_DIR}/tier_ts_mon.c"
TS_MON_BIN="${SCRIPT_DIR}/tier_ts_mon"

ENABLE_TIMESERIES="${ENABLE_TIMESERIES:-1}"
TS_INTERVAL_SEC="${TS_INTERVAL_SEC:-1}"
TS_OUT_FILE="${TS_OUT_FILE:-}"
SETTLE_SLEEP="${SETTLE_SLEEP:-5}"
KERNEL_VER="$(uname -r)"
KERNEL_VER_LC="${KERNEL_VER,,}"

if [ -z "${ENABLE_AUTONUMA_PMU:-}" ]; then
    [[ "${KERNEL_VER_LC}" == *autonuma* ]] && ENABLE_AUTONUMA_PMU=1 || ENABLE_AUTONUMA_PMU=0
fi

CLK_TCK="$(getconf CLK_TCK 2>/dev/null || echo 100)"
[[ "${CLK_TCK}" =~ ^[1-9][0-9]*$ ]] || CLK_TCK=100

# ------------------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------------------
cleanup_state_files() {
    rm -f "${STATE_META}" "${STATE_VMSTAT}" "${STATE_PERFNOMAD}" \
          "${STATE_DAEMON_CPU}" "${STATE_TS_PID}" "${STATE_UNCORE}" 2>/dev/null || true
}

# Read integer key-value file (/proc/vmstat, /proc/perfnomad) into an associative array
read_kv_file() {
    local -n _arr=$1
    local src="$2" k v _rest
    [ -r "$src" ] || return 0
    while read -r k v _rest; do
        [[ -n "$k" && "$v" =~ ^[0-9]+$ ]] && _arr["$k"]="$v"
    done < "$src"
}

# Compute non-negative deltas for all keys in _after vs _before (zero forks)
compute_kv_deltas() {
    local -n _after=$1 _before=$2 _out=$3
    local k a b
    for k in "${!_after[@]}"; do
        a="${_after[$k]:-0}"
        b="${_before[$k]:-0}"
        _out["$k"]=$(( a >= b ? a - b : 0 ))
    done
}

get_pmi_count() {
    awk '/^[[:space:]]*PMI:/ {s=0; for(i=2;i<=NF;i++) s+=$i; print s; exit}' /proc/interrupts 2>/dev/null || echo 0
}

# Capture CPU ticks (utime + stime from /proc/<pid>/stat) for tiering/migration daemons
capture_daemon_cpu() {
    local stat_file line comm pid rest utime stime
    local -a fields
    for stat_file in /proc/[0-9]*/stat; do
        [ -r "${stat_file}" ] || continue
        IFS= read -r line < "${stat_file}" 2>/dev/null || continue
        comm="${line#*(}"
        comm="${comm%)*}"
        case "${comm}" in
            kmigraterd*|kmigrated*|knuma_migrated*|kswapd*|ksamplingd|kcompactd*|khugepaged|pact|hybridtier|tier-prefetch*)
                pid="${line%% *}"
                rest="${line##*) }"
                read -ra fields <<< "${rest}"
                # After ') ': fields[11]=utime(14), fields[12]=stime(15)
                utime="${fields[11]:-0}"
                stime="${fields[12]:-0}"
                echo "${pid} ${comm} $(( utime + stime ))"
                ;;
        esac
    done
}

read_daemon_cpu() {
    local -n _ticks_arr=$1 _comm_arr=$2
    local pid comm ticks
    while read -r pid comm ticks; do
        [ -n "${pid}" ] || continue
        _ticks_arr["${pid}"]="${ticks:-0}"
        _comm_arr["${pid}"]="${comm}"
    done
}

# ------------------------------------------------------------------------------------------
# Lightweight 1s Background Time-Series & Uncore DRAM Sampler (Core/Node from cpu_config.sh)
# ------------------------------------------------------------------------------------------
ensure_ts_mon_bin() {
    if [ -x "${TS_MON_BIN}" ] && { [ ! -f "${TS_MON_SRC}" ] || [ "${TS_MON_BIN}" -nt "${TS_MON_SRC}" ]; }; then
        return 0
    fi
    if [ -f "${TS_MON_SRC}" ] && command -v gcc >/dev/null 2>&1; then
        gcc -O2 -Wall -Wextra -o "${TS_MON_BIN}" "${TS_MON_SRC}" 2>/dev/null || true
    fi
    [ -x "${TS_MON_BIN}" ]
}

start_timeseries_sampler() {
    local csv_target="${1:-}"
    if [ -n "${csv_target}" ]; then
        mkdir -p "$(dirname "${csv_target}")" 2>/dev/null || true
    else
        csv_target="-"
    fi

    local -a pin_cmd=() extra_args=()
    if command -v numactl >/dev/null 2>&1 && [ -d "/sys/devices/system/node/node${TIMESERIES_MEMNODE}" ]; then
        pin_cmd=(numactl --physcpubind="${TIMESERIES_CPU}" --membind="${TIMESERIES_MEMNODE}")
    elif command -v taskset >/dev/null 2>&1; then
        pin_cmd=(taskset -c "${TIMESERIES_CPU}")
    fi

    if [ "${ENABLE_AUTONUMA_PMU:-0}" -ne 0 ] && [ -n "${WORKLOAD_CPU_RANGE:-}" ]; then
        extra_args=(--core-cpus "${WORKLOAD_CPU_RANGE}")
    fi

    rm -f "${STATE_UNCORE}" 2>/dev/null || true
    if ensure_ts_mon_bin; then
        "${pin_cmd[@]}" "${TS_MON_BIN}" --interval "${TS_INTERVAL_SEC}" --summary "${STATE_UNCORE}" --csv "${csv_target}" "${extra_args[@]}" </dev/null >/dev/null 2>&1 &
        echo "$!" > "${STATE_TS_PID}"
    fi
}

stop_timeseries_sampler() {
    local ts_pid=""
    if [ -f "${STATE_TS_PID}" ]; then
        ts_pid="$(read_sysfs "${STATE_TS_PID}")"
        rm -f "${STATE_TS_PID}" 2>/dev/null || true
    fi
    stop_pid_gracefully "${ts_pid}" 20 TERM
}

# ------------------------------------------------------------------------------------------
# 1. Start Telemetry Baseline
# ------------------------------------------------------------------------------------------
start_monitor() {
    [ "${SETTLE_SLEEP}" -gt 0 ] && sleep "${SETTLE_SLEEP}"

    local pmi_before node1_before start_time ts_csv=""
    pmi_before="$(get_pmi_count)"
    node1_before="$(get_node1_used_mb)"
    start_time="$(date +%s)"
    if [ "${ENABLE_TIMESERIES:-1}" -ne 0 ]; then
        ts_csv="${TS_OUT_FILE:-${PERF_STATE_DIR}/perf_monitor_${PERF_SESSION_ID}.timeseries.csv}"
    fi

    cat <<EOF > "${STATE_META}"
START_TIME=${start_time}
PMI_BEFORE=${pmi_before:-0}
NODE1_BEFORE=${node1_before:-0}
TS_CSV_FILE="${ts_csv}"
EOF

    [ -f /proc/vmstat ] && cp /proc/vmstat "${STATE_VMSTAT}" 2>/dev/null || true
    [ -f /proc/perfnomad ] && cp /proc/perfnomad "${STATE_PERFNOMAD}" 2>/dev/null || true
    capture_daemon_cpu > "${STATE_DAEMON_CPU}" 2>/dev/null || true
    start_timeseries_sampler "${ts_csv}"
}

# ------------------------------------------------------------------------------------------
# 2. Stop Telemetry, Compute Deltas, and Print Summary Reports
# ------------------------------------------------------------------------------------------
stop_monitor() {
    local cmd="$*"
    local end_time
    end_time="$(date +%s)"

    # Fallback to newest session file if exact match is missing
    if [ ! -f "${STATE_META}" ]; then
        local latest_meta
        latest_meta="$(ls -t "${PERF_STATE_DIR}"/perf_monitor_*.meta 2>/dev/null | head -n 1 || true)"
        if [ -n "${latest_meta}" ] && [ -f "${latest_meta}" ]; then
            STATE_META="${latest_meta}"
            STATE_VMSTAT="${latest_meta%.meta}.vmstat"
            STATE_PERFNOMAD="${latest_meta%.meta}.perfnomad"
            STATE_DAEMON_CPU="${latest_meta%.meta}.daemon_cpu"
            STATE_TS_PID="${latest_meta%.meta}.ts_pid"
            STATE_UNCORE="${latest_meta%.meta}.uncore"
        fi
    fi

    stop_timeseries_sampler

    local START_TIME="" PMI_BEFORE=0 NODE1_BEFORE=0 TS_CSV_FILE=""
    if [ -f "${STATE_META}" ]; then
        # shellcheck disable=SC1090
        source "${STATE_META}"
    fi

    local WORKLOAD_RUNTIME=1
    if [ -z "${START_TIME}" ]; then
        echo -e "${RED}[ERROR] Unable to load baseline START_TIME from '${STATE_META}'!${NC}" >&2
    else
        WORKLOAD_RUNTIME=$(( end_time - START_TIME ))
        [ "${WORKLOAD_RUNTIME}" -le 0 ] && WORKLOAD_RUNTIME=1
    fi

    [ "${SETTLE_SLEEP}" -gt 0 ] && sleep "${SETTLE_SLEEP}"

    # Read Memtis cgroup hotness before cleanup
    local memtis_hot=0 memtis_warm=0 memtis_cold=0
    local memtis_hotness_file="/sys/fs/cgroup/memtis_workload/memory.hotness_stat"
    if [ -r "${memtis_hotness_file}" ]; then
        read -r _ memtis_hot _ memtis_warm _ memtis_cold < "${memtis_hotness_file}" 2>/dev/null || true
        [[ "${memtis_hot}" =~ ^[0-9]+$ ]] || memtis_hot=0
        [[ "${memtis_warm}" =~ ^[0-9]+$ ]] || memtis_warm=0
        [[ "${memtis_cold}" =~ ^[0-9]+$ ]] || memtis_cold=0
    fi

    # Read baseline and final counters (zero-fork delta calculation)
    declare -A VMS_B=() PN_B=() VMS_A=() PN_A=() VMD=() PND=()
    declare -A DCPU_B=() DCOMM_B=() DCPU_A=() DCOMM_A=() DCPU_BY_COMM=()
    read_kv_file VMS_B "${STATE_VMSTAT}"
    read_kv_file PN_B "${STATE_PERFNOMAD}"
    read_kv_file VMS_A "/proc/vmstat"
    read_kv_file PN_A "/proc/perfnomad"
    compute_kv_deltas VMS_A VMS_B VMD
    compute_kv_deltas PN_A PN_B PND

    [ -f "${STATE_DAEMON_CPU}" ] && read_daemon_cpu DCPU_B DCOMM_B < "${STATE_DAEMON_CPU}"
    read_daemon_cpu DCPU_A DCOMM_A < <(capture_daemon_cpu)

    local pmi_after node1_after
    pmi_after="$(get_pmi_count)"
    node1_after="$(get_node1_used_mb)"

    # Load uncore DRAM traffic (and optional AutoNUMA core PMU) totals written by tier_ts_mon
    local UNCORE_IMC_CNT=0 UNCORE_UPI_CNT=0 UNCORE_ELAPSED_MS=0
    local NODE0_RD_BYTES=0 NODE0_WR_BYTES=0 NODE1_RD_BYTES=0 NODE1_WR_BYTES=0
    local CORE_PMU_ENABLED=0 CORE_PMU_CPUS="${WORKLOAD_CPU_RANGE:-1-24}" CORE_PMU_OPEN_FDS=0 CORE_PMU_RUN_PCT="0.00"
    local CORE_USER_INST=0 CORE_USER_CYCLES=0 CORE_USER_LLC_MISS=0 CORE_USER_LLC_REF=0
    local CORE_KERN_SWPF_HIT=0 CORE_KERN_SWPF_MISS=0 CORE_KERN_ALL_HWPF=0 CORE_KERN_FB_FULL=0
    if [ -f "${STATE_UNCORE}" ]; then
        # shellcheck disable=SC1090
        source "${STATE_UNCORE}" 2>/dev/null || true
    fi

    cleanup_state_files

    # Aggregate daemon CPU tick deltas by comm name
    local total_mig_daemon_ticks=0 total_all_daemon_ticks=0
    local pid comm t_after t_before dt
    for pid in "${!DCPU_A[@]}"; do
        comm="${DCOMM_A[$pid]}"
        t_after="${DCPU_A[$pid]:-0}"
        [ "${DCOMM_B[$pid]:-}" == "${comm}" ] && t_before="${DCPU_B[$pid]:-0}" || t_before=0
        dt=$(( t_after >= t_before ? t_after - t_before : t_after ))
        DCPU_BY_COMM["${comm}"]=$(( ${DCPU_BY_COMM[${comm}]:-0} + dt ))
        total_all_daemon_ticks=$(( total_all_daemon_ticks + dt ))
        case "${comm}" in
            kmigraterd*|kmigrated*|knuma_migrated*|kswapd*|pact|hybridtier)
                total_mig_daemon_ticks=$(( total_mig_daemon_ticks + dt ))
                ;;
        esac
    done

    # Derived integer deltas
    local delta_pgf="${VMD[pgfault]:-0}"
    local delta_numa="${VMD[numa_hint_faults]:-0}"
    local delta_numa_local="${VMD[numa_hint_faults_local]:-0}"
    local delta_numa_remote=$(( delta_numa > delta_numa_local ? delta_numa - delta_numa_local : 0 ))
    local delta_numa_pages_mig="${VMD[numa_pages_migrated]:-0}"
    local delta_pgalloc=$(( ${VMD[pgalloc_normal]:-0} + ${VMD[pgalloc_dma32]:-0} ))
    local delta_numa_hit="${VMD[numa_hit]:-0}"
    local delta_numa_miss="${VMD[numa_miss]:-0}"
    local delta_allocstall=$(( ${VMD[allocstall_normal]:-0} + ${VMD[allocstall_movable]:-0} ))

    local delta_prom_cand="${VMD[pgpromote_candidate]:-0}"
    local delta_prom_cand_dem="${VMD[pgpromote_candidate_demoted]:-0}"
    local delta_prom_tried="${VMD[pgpromote_tried]:-0}"
    local delta_prom_succ="${VMD[pgpromote_success]:-0}"
    local delta_prom_page=$(( ${VMD[pgpromote_anon]:-0} + ${VMD[pgpromote_file]:-0} ))
    [ "${delta_prom_page}" -eq 0 ] && [ "${delta_prom_succ}" -gt 0 ] && delta_prom_page="${delta_prom_succ}"
    [ "${delta_prom_page}" -eq 0 ] && [ "${delta_numa_pages_mig}" -gt 0 ] && delta_prom_page="${delta_numa_pages_mig}"

    local delta_dem_page_anon="${VMD[pgdemote_anon]:-0}"
    local delta_dem_page_file="${VMD[pgdemote_file]:-0}"
    local delta_dem_kswapd="${VMD[pgdemote_kswapd]:-0}"
    local delta_dem_direct="${VMD[pgdemote_direct]:-0}"
    local total_dem_pages=$(( delta_dem_kswapd + delta_dem_direct + ${VMD[pgdemote_khugepaged]:-0} + ${VMD[pgdemote_proactive]:-0} ))
    [ "${total_dem_pages}" -eq 0 ] && total_dem_pages=$(( delta_dem_page_anon + delta_dem_page_file ))

    local delta_mig_succ="${VMD[pgmigrate_success]:-0}"
    local delta_mig_fail="${VMD[pgmigrate_fail]:-0}"
    local mig_total=$(( delta_mig_succ + delta_mig_fail ))
    local delta_mig_dst_full="${VMD[pgmigrate_dst_node_full_fail]:-0}"
    local delta_mig_isolate_fail="${VMD[pgmigrate_numa_isolate_fail]:-0}"
    local delta_mig_nomem_fail="${VMD[pgmigrate_nomem_fail]:-0}"
    local delta_mig_refcnt_fail="${VMD[pgmigrate_refcount_fail]:-0}"

    local delta_thp_mig_succ="${VMD[thp_migration_success]:-0}"
    local delta_thp_mig_fail="${VMD[thp_migration_fail]:-0}"
    local delta_thp_mig_split="${VMD[thp_migration_split]:-0}"

    local delta_memtis_prom="${VMD[htmm_nr_promoted]:-0}"
    local delta_memtis_dem="${VMD[htmm_nr_demoted]:-0}"
    local delta_memtis_alloc_dram="${VMD[htmm_alloc_dram]:-0}"
    local delta_memtis_alloc_nvm="${VMD[htmm_alloc_nvm]:-0}"
    local delta_memtis_split_dram="${VMD[htmm_missed_dramread]:-0}"
    local delta_memtis_split_nvm="${VMD[htmm_missed_nvmread]:-0}"

    local delta_pmi=$(( ${pmi_after:-0} > ${PMI_BEFORE:-0} ? ${pmi_after:-0} - ${PMI_BEFORE:-0} : 0 ))
    local delta_node1=$(( ${node1_after:-0} > ${NODE1_BEFORE:-0} ? ${node1_after:-0} - ${NODE1_BEFORE:-0} : 0 ))

    local eff_migrated_pages="${delta_mig_succ}"
    if [ "${eff_migrated_pages}" -eq 0 ] && [ $(( delta_memtis_prom + delta_memtis_dem )) -gt 0 ]; then
        eff_migrated_pages=$(( delta_memtis_prom + delta_memtis_dem ))
    fi

    # 1. VMSTAT Fault & Allocation Report (single awk)
    awk -v kver="${KERNEL_VER}" -v rt="${WORKLOAD_RUNTIME}" \
        -v pgf="${delta_pgf}" -v numa="${delta_numa}" -v numa_rem="${delta_numa_remote}" \
        -v numa_mig="${delta_numa_pages_mig}" -v pmi="${delta_pmi}" \
        -v pgalloc="${delta_pgalloc}" -v hit="${delta_numa_hit}" -v miss="${delta_numa_miss}" \
        -v stall="${delta_allocstall}" -v dem_dir="${delta_dem_direct}" -v dem_tot="${total_dem_pages}" \
        -v mig_s="${delta_mig_succ}" -v mig_f="${delta_mig_fail}" \
        -v thp_s="${delta_thp_mig_succ}" -v thp_f="${delta_thp_mig_fail}" -v thp_sp="${delta_thp_mig_split}" '
    function pct(n, d) { return (d > 0) ? (n * 100.0 / d) : 0.0 }
    BEGIN {
        p_gb = 4096.0 / 1073741824.0;
        p_bw = 4096.0 / (1048576.0 * rt);
        printf "\n==========================================================\n"
        printf "          WORKLOAD VMSTAT FAULT & ALLOCATION REPORT       \n"
        printf "==========================================================\n"
        printf " Kernel Release                         : %s\n", kver
        printf " Workload Execution Runtime             : %d seconds\n", rt
        printf " Total Page Faults Delta (pgfault)      : %d\n", pgf
        printf " NUMA Hint Faults Delta (numa_hint)     : %d\n", numa
        printf " NUMA Remote Hint Faults (remote_hint)  : %d (%.2f%% of hints, %.2f%% migrated)\n", numa_rem, pct(numa_rem, numa), pct(numa_mig, numa_rem)
        printf " NUMA Pages Migrated (numa_pages_mig)   : %d\n", numa_mig
        printf " PMI Interrupts Delta (interrupts)      : %d\n", pmi
        printf "----------------------------------------------------------\n"
        printf " Total Allocated Pages (pgalloc)        : %d (%.2f GB, %.2f MB/s)\n", pgalloc, pgalloc * p_gb, pgalloc * p_bw
        printf " NUMA Local Alloc Hits (numa_hit)       : %d (%.2f GB)\n", hit, hit * p_gb
        printf " NUMA Remote Alloc Misses (numa_miss)   : %d (%.2f GB, %.2f%% spillover)\n", miss, miss * p_gb, pct(miss, hit + miss)
        printf " Direct Allocation Stalls (allocstall)  : %d\n", stall
        printf " Direct Demotion Stall Rate             : %.2f%% (%d direct / %d total)\n", pct(dem_dir, dem_tot), dem_dir, dem_tot
        printf " Total Migrated Pages Delta (pgmigrate) : %d\n", mig_s
        printf " Migration Failures (pgmigrate_fail)    : %d (%.2f%% fail rate)\n", mig_f, pct(mig_f, mig_s + mig_f)
        printf " THP Migration (succ / fail / split)    : %d / %d / %d (%.2f%% fail+split)\n", thp_s, thp_f, thp_sp, pct(thp_f + thp_sp, thp_s + thp_f + thp_sp)
        printf "==========================================================\n"
    }'

    # 2. Migration Daemon CPU & Efficiency Report (single awk)
    local wl_cores="${WORKLOAD_CORES:-1}" ts_rows=0
    [ "${wl_cores}" -le 0 ] 2>/dev/null && wl_cores=1
    if [ -n "${TS_CSV_FILE}" ] && [ -s "${TS_CSV_FILE}" ]; then
        ts_rows=$(( $(wc -l < "${TS_CSV_FILE}") - 1 ))
        [ "${ts_rows}" -lt 0 ] && ts_rows=0
    fi

    {
        for comm in "${!DCPU_BY_COMM[@]}"; do
            if [ "${DCPU_BY_COMM[$comm]:-0}" -gt 0 ]; then
                printf '%s %s\n' "${comm}" "${DCPU_BY_COMM[$comm]}"
            fi
        done | sort
    } | awk -v rt="${WORKLOAD_RUNTIME}" -v hz="${CLK_TCK}" -v cores="${wl_cores}" \
        -v mig_t="${total_mig_daemon_ticks}" -v all_t="${total_all_daemon_ticks}" \
        -v eff_p="${eff_migrated_pages}" \
        -v wc="${VMD[mig_wait_count]:-0}" -v wu="${VMD[mig_wait_us]:-0}" \
        -v whc="${VMD[mig_wait_huge_count]:-0}" -v whu="${VMD[mig_wait_huge_us]:-0}" \
        -v cns="${VMD[mig_copy_ns]:-0}" \
        -v cpns="${VMD[mig_copy_promote_ns]:-0}" -v cppg="${VMD[mig_copy_promote_pages]:-0}" \
        -v cdns="${VMD[mig_copy_demote_ns]:-0}" -v cdpg="${VMD[mig_copy_demote_pages]:-0}" \
        -v ts_file="${TS_CSV_FILE}" -v ts_rows="${ts_rows}" \
        -v ts_cpu="${TIMESERIES_CPU}" -v ts_node="${TIMESERIES_MEMNODE}" '
    function pct(n, d) { return (d > 0) ? (n * 100.0 / d) : 0.0 }
    BEGIN {
        wt = rt * hz;
        wl_us = rt * cores * 1000000.0;
        active = 0;
        printf "\n==========================================================\n"
        printf "          MIGRATION DAEMON CPU & EFFICIENCY REPORT        \n"
        printf "==========================================================\n"
    }
    NF >= 2 {
        active = 1;
        printf " %-38s : %.2f s (%.2f%% CPU)\n", "Daemon CPU (" $1 ")", $2 / hz, pct($2, wt)
    }
    END {
        if (!active)
            printf " Active Migration Daemons               : none (0.00 s)\n"
        printf "----------------------------------------------------------\n"
        printf " Total Migration Daemon CPU             : %.2f s (%.2f%% CPU)\n", mig_t / hz, pct(mig_t, wt)
        printf " Total All Tiering Daemon CPU           : %.2f s (%.2f%% CPU)\n", all_t / hz, pct(all_t, wt)
        printf " Daemon CPU Cost per Migrated Page      : %.2f us/page (%d pages)\n", (eff_p > 0 ? (mig_t * 1000000.0) / (hz * eff_p) : 0.0), eff_p
        printf " Active Daemon Migration Bandwidth      : %.2f MB/s\n", (mig_t > 0 ? (eff_p * 4096.0 * hz) / (1048576.0 * mig_t) : 0.0)
        printf "----------------------------------------------------------\n"
        printf " %-38s : %d waits, %.2f ms (%.2f%% of %d-core time, avg %.2f us/wait)\n", "Migration Wait 4KB (mig_wait)", wc, wu / 1000.0, pct(wu, wl_us), cores, (wc > 0 ? wu / wc : 0.0)
        printf " %-38s : %d waits, %.2f ms (%.2f%% of %d-core time, avg %.2f us/wait)\n", "Migration Wait Huge (mig_wait_huge)", whc, whu / 1000.0, pct(whu, wl_us), cores, (whc > 0 ? whu / whc : 0.0)
        tot_w = wu + whu;
        printf " Total Migration Stall Time             : %.2f ms (%.2f%% of %d-core time, %.2f ms/thread)\n", tot_w / 1000.0, pct(tot_w, wl_us), cores, tot_w / (1000.0 * cores)
        printf " Batch Migration Time (mig_copy_ns)     : %.2f ms (%.2f%% of 1 core, avg %.2f us/page)\n", cns / 1e6, pct(cns, rt * 1e9), (eff_p > 0 ? cns / (1000.0 * eff_p) : 0.0)
        if (cppg + cdpg > 0) {
            printf " Page Copy Promote (mig_copy_prom_ns)   : %.2f ms (%.2f%% of 1 core, avg %.2f us/page, %d pages)\n", cpns / 1e6, pct(cpns, rt * 1e9), (cppg > 0 ? cpns / (1000.0 * cppg) : 0.0), cppg
            printf " Page Copy Demote  (mig_copy_dem_ns)    : %.2f ms (%.2f%% of 1 core, avg %.2f us/page, %d pages)\n", cdns / 1e6, pct(cdns, rt * 1e9), (cdpg > 0 ? cdns / (1000.0 * cdpg) : 0.0), cdpg
        }
        if (ts_file != "" && ts_rows > 0)
            printf " Time-Series CSV (1s, Core %s/Node %s) : %s (%d samples)\n", ts_cpu, ts_node, ts_file, ts_rows
        printf "==========================================================\n"
    }'

    # 3. Uncore DRAM Traffic Report (Node 0 IMC vs. Node 1 UPI)
    awk -v imc="${UNCORE_IMC_CNT:-0}" -v upi="${UNCORE_UPI_CNT:-0}" \
        -v ems="${UNCORE_ELAPSED_MS:-0}" -v rt="${WORKLOAD_RUNTIME}" \
        -v n0r="${NODE0_RD_BYTES:-0}" -v n0w="${NODE0_WR_BYTES:-0}" \
        -v n1r="${NODE1_RD_BYTES:-0}" -v n1w="${NODE1_WR_BYTES:-0}" '
    function pct(n, d) { return (d > 0) ? (n * 100.0 / d) : 0.0 }
    BEGIN {
        sec = (ems > 0) ? (ems / 1000.0) : (rt + 0.0);
        if (sec <= 0) sec = 1.0;
        gb = 1073741824.0; mb_s = 1048576.0 * sec;
        tot_r = n0r + n1r; tot_w = n0w + n1w;
        tot_0 = n0r + n0w; tot_1 = n1r + n1w; tot_a = tot_0 + tot_1;
        printf "\n==========================================================\n"
        printf "       UNCORE DRAM TRAFFIC REPORT (NODE 0 vs. NODE 1)     \n"
        printf "==========================================================\n"
        printf " Uncore PMUs Active (IMC / UPI)         : %d IMC / %d UPI (%.2f s)\n", imc, upi, sec
        printf " Node 0 (Fast Tier) DRAM Read           : %.2f GB (%.2f MB/s)\n", n0r / gb, n0r / mb_s
        printf " Node 0 (Fast Tier) DRAM Write          : %.2f GB (%.2f MB/s)\n", n0w / gb, n0w / mb_s
        printf " Node 1 (Slow Tier) DRAM Read (UPI Rx)  : %.2f GB (%.2f MB/s)\n", n1r / gb, n1r / mb_s
        printf " Node 1 (Slow Tier) DRAM Write (UPI Tx) : %.2f GB (%.2f MB/s)\n", n1w / gb, n1w / mb_s
        printf "----------------------------------------------------------\n"
        printf " DRAM Read Traffic Share (Node 0 / 1)   : %.2f%% / %.2f%% (%.2f GB total)\n", pct(n0r, tot_r), pct(n1r, tot_r), tot_r / gb
        printf " DRAM Write Traffic Share (Node 0 / 1)  : %.2f%% / %.2f%% (%.2f GB total)\n", pct(n0w, tot_w), pct(n1w, tot_w), tot_w / gb
        printf " DRAM Total Traffic Share (Node 0 / 1)  : %.2f%% / %.2f%% (%.2f GB total)\n", pct(tot_0, tot_a), pct(tot_1, tot_a), tot_a / gb
        printf "==========================================================\n"
    }'

    # 4. AutoNUMA Core PMU Report (0% mux: HW/SW Prefetch Interplay + Cache Pollution)
    if [ "${CORE_PMU_ENABLED:-0}" -ne 0 ] || [ "${ENABLE_AUTONUMA_PMU:-0}" -ne 0 ]; then
        awk -v cpus="${CORE_PMU_CPUS}" -v fds="${CORE_PMU_OPEN_FDS:-0}" -v rpct="${CORE_PMU_RUN_PCT:-0.00}" \
            -v inst="${CORE_USER_INST:-0}" -v cyc="${CORE_USER_CYCLES:-0}" \
            -v lmiss="${CORE_USER_LLC_MISS:-0}" -v lref="${CORE_USER_LLC_REF:-0}" \
            -v shit="${CORE_KERN_SWPF_HIT:-0}" -v smiss="${CORE_KERN_SWPF_MISS:-0}" \
            -v hwpf="${CORE_KERN_ALL_HWPF:-0}" -v fbf="${CORE_KERN_FB_FULL:-0}" \
            -v mig="${eff_migrated_pages}" '
        function pct(n, d) { return (d > 0) ? (n * 100.0 / d) : 0.0 }
        BEGIN {
            ipc = (cyc > 0) ? (inst / cyc) : 0.0;
            mpki = (inst > 0) ? (lmiss * 1000.0 / inst) : 0.0;
            sw_tot = shit + smiss;
            fbf_pg = (mig > 0) ? (fbf / mig) : 0.0;
            printf "\n==========================================================\n"
            printf "   AUTONUMA CORE PMU (HW/SW PREFETCH & CACHE POLLUTION)   \n"
            printf "==========================================================\n"
            printf " Monitored Workload Cores (PMU Status)  : %s (%d fds, %.2f%% running)\n", cpus, fds, rpct + 0.0
            printf "----------------------------------------------------------\n"
            printf " User Instructions / Cycles (IPC)       : %.0f / %.0f (IPC %.2f)\n", inst, cyc, ipc
            printf " User LLC Misses / Refs (Miss Rate)     : %.0f / %.0f (%.2f%%)\n", lmiss, lref, pct(lmiss, lref)
            printf " User LLC MPKI (Cache Pollution)        : %.3f misses / 1K inst\n", mpki
            printf "----------------------------------------------------------\n"
            printf " Kernel SWPF Hit / Miss (Redundancy)    : %.0f / %.0f (%.2f%% hit)\n", shit, smiss, pct(shit, sw_tot)
            printf " Kernel HWPF Requests (l2_rqsts.hwpf)   : %.0f (SWPF/HWPF %.2f%%)\n", hwpf, pct(sw_tot, hwpf)
            printf " Kernel L1D Fill-Buffer Full (fb_full)  : %.0f cycles (%.2f cyc/mig_pg)\n", fbf, fbf_pg
            printf "==========================================================\n"
        }'
    fi

    # 5. Kernel-Specific Application-Wide Performance Report (single awk per branch)
    local now_ts
    now_ts="$(date +%H:%M:%S)"

    if [ -f /proc/perfnomad ] || [[ "${KERNEL_VER_LC}" == *nomad* ]]; then
        awk -v cmd="${cmd}" -v rt="${WORKLOAD_RUNTIME}" -v ts="${now_ts}" \
            -v n1="${node1_after}" -v dn1="${delta_node1}" \
            -v d_try="${PND[try_to_promote_nr]:-0}" -v d_succ="${PND[success_nr]:-0}" \
            -v d_ret="${PND[retry_nr]:-0}" -v d_txs="${PND[transactional_success_nr]:-0}" \
            -v d_txf="${PND[transactional_fail_nr]:-0}" -v d_rtr="${PND[retreated_page_nr]:-0}" \
            -v dem_tot="${total_dem_pages}" -v mig_tot="${mig_total}" \
            -v pcand="${delta_prom_cand}" -v pcand_d="${delta_prom_cand_dem}" -v ptried="${delta_prom_tried}" \
            -v dfull="${delta_mig_dst_full}" -v diso="${delta_mig_isolate_fail}" \
            -v dnomem="${delta_mig_nomem_fail}" -v dref="${delta_mig_refcnt_fail}" '
        function pct(n, d) { return (d > 0) ? (n * 100.0 / d) : 0.0 }
        BEGIN {
            p_mb = 4096.0 / 1048576.0; p_bw = p_mb / rt;
            df_den = (ptried > 0) ? ptried : mig_tot;
            printf "\n==========================================================================================\n"
            printf "                   NOMAD APPLICATION-WIDE PERFORMANCE REPORT                              \n"
            printf "==========================================================================================\n"
            printf " Executed Command          : %s\n", cmd
            printf " Application Runtime       : %d seconds\n", rt
            printf " Timestamp                 : %s\n", ts
            printf "------------------------------------------------------------------------------------------\n"
            printf " Total Promotion Candidates (try_nr)      : %d\n", d_try
            printf " Successful Async Promotions (success_nr) : %d (%.2f MB Promoted)\n", d_succ, d_succ * p_mb
            printf " Retried/Aborted Promotions (retry_nr)    : %d\n", d_ret
            printf " Transactional Promotions Succeeded       : %d\n", d_txs
            printf " Transactional Promotions Failed          : %d (%.2f%% tx fail rate)\n", d_txf, pct(d_txf, d_txs + d_txf)
            printf " Retreated Inactive Pages                 : %d (%.2f%% of try_nr)\n", d_rtr, pct(d_rtr, d_try)
            printf " Average Promotion Bandwidth              : %.2f MB/s\n", d_succ * p_bw
            printf " Average Demotion Bandwidth               : %.2f MB/s\n", dem_tot * p_bw
            printf " Overall Application Abortion Rate        : %.2f%%\n", pct(d_ret, d_succ + d_ret)
            printf " Ping-Pong / Re-promotion Rate            : %.2f%% (%d / %d candidates)\n", pct(pcand_d, pcand), pcand_d, pcand
            printf " Migration Failure Breakdown              : dst_full=%d (%.2f%%), isolate=%d, nomem=%d, refcnt=%d\n", dfull, pct(dfull, df_den), diso, dnomem, dref
            printf " Slow Tier Node 1 Used Memory             : %d MB (Growth: +%d MB)\n", n1, dn1
            printf "==========================================================================================\n\n"
        }'

    elif [ "${delta_memtis_prom}" -gt 0 ] || [ "${delta_memtis_dem}" -gt 0 ] || [[ "${KERNEL_VER_LC}" == *memtis* || "${KERNEL_VER_LC}" == *htmm* ]]; then
        awk -v cmd="${cmd}" -v rt="${WORKLOAD_RUNTIME}" -v ts="${now_ts}" \
            -v n1="${node1_after}" -v dn1="${delta_node1}" \
            -v m_prom="${delta_memtis_prom}" -v m_dem="${delta_memtis_dem}" \
            -v a_dram="${delta_memtis_alloc_dram}" -v a_nvm="${delta_memtis_alloc_nvm}" \
            -v sp_dram="${delta_memtis_split_dram}" -v sp_nvm="${delta_memtis_split_nvm}" \
            -v h_hot="${memtis_hot}" -v h_warm="${memtis_warm}" -v h_cold="${memtis_cold}" '
        function pct(n, d) { return (d > 0) ? (n * 100.0 / d) : 0.0 }
        BEGIN {
            p_mb = 4096.0 / 1048576.0; p_bw = p_mb / rt;
            a_tot = a_dram + a_nvm; h_tot = h_hot + h_warm + h_cold;
            printf "\n==========================================================================================\n"
            printf "                   MEMTIS (HTMM) APPLICATION-WIDE PERFORMANCE REPORT                     \n"
            printf "==========================================================================================\n"
            printf " Executed Command          : %s\n", cmd
            printf " Application Runtime       : %d seconds\n", rt
            printf " Timestamp                 : %s\n", ts
            printf "------------------------------------------------------------------------------------------\n"
            printf " Promoted Pages (htmm_nr_promoted)   : %d (%.2f MB Promoted)\n", m_prom, m_prom * p_mb
            printf " Demoted Pages (htmm_nr_demoted)     : %d (%.2f MB Demoted)\n", m_dem, m_dem * p_mb
            printf " Promotion Share of Migrations       : %.2f%%\n", pct(m_prom, m_prom + m_dem)
            printf " Direct DRAM Allocations             : %d\n", a_dram
            printf " Direct NVM / Slow Allocations       : %d\n", a_nvm
            printf " Slow-Tier Allocation Spillover Rate : %.2f%% (%d / %d)\n", pct(a_nvm, a_tot), a_nvm, a_tot
            printf " Deferred THP Splits (DRAM / NVM)    : %d / %d\n", sp_dram, sp_nvm
            printf " Cgroup Hotness (hot / warm / cold)  : %d (%.2f%%) / %d (%.2f%%) / %d (%.2f%%)\n", h_hot, pct(h_hot, h_tot), h_warm, pct(h_warm, h_tot), h_cold, pct(h_cold, h_tot)
            printf " Average Promotion Bandwidth         : %.2f MB/s\n", m_prom * p_bw
            printf " Average Demotion Bandwidth          : %.2f MB/s\n", m_dem * p_bw
            printf " Slow Tier Node 1 Used Memory        : %d MB (Growth: +%d MB)\n", n1, dn1
            printf "==========================================================================================\n\n"
        }'

    else
        local prom_pages="${delta_prom_page}"
        if [ "${prom_pages}" -eq 0 ] && [ "${delta_prom_cand}" -eq 0 ] && [ "${delta_prom_tried}" -eq 0 ]; then
            prom_pages="${delta_mig_succ}"
        fi
        awk -v cmd="${cmd}" -v rt="${WORKLOAD_RUNTIME}" -v ts="${now_ts}" \
            -v n1="${node1_after}" -v dn1="${delta_node1}" \
            -v pcand="${delta_prom_cand}" -v pcand_d="${delta_prom_cand_dem}" \
            -v ptried="${delta_prom_tried}" -v ppage="${delta_prom_page}" -v ppages="${prom_pages}" \
            -v dem_tot="${total_dem_pages}" -v dem_anon="${delta_dem_page_anon}" -v dem_file="${delta_dem_page_file}" \
            -v dem_ks="${delta_dem_kswapd}" -v dem_dir="${delta_dem_direct}" \
            -v mig_tot="${mig_total}" -v dfull="${delta_mig_dst_full}" -v diso="${delta_mig_isolate_fail}" \
            -v dnomem="${delta_mig_nomem_fail}" -v dref="${delta_mig_refcnt_fail}" '
        function pct(n, d) { return (d > 0) ? (n * 100.0 / d) : 0.0 }
        BEGIN {
            p_mb = 4096.0 / 1048576.0; p_bw = p_mb / rt;
            p_den = (ptried > 0) ? ptried : pcand;
            p_drop = (pcand > ppage) ? (pcand - ppage) : 0;
            df_den = (ptried > 0) ? ptried : mig_tot;
            printf "\n==========================================================================================\n"
            printf "                 TIERED MEMORY MIGRATION & BANDWIDTH SUMMARY                              \n"
            printf "==========================================================================================\n"
            printf " Executed Command          : %s\n", cmd
            printf " Application Runtime       : %d seconds\n", rt
            printf " Timestamp                 : %s\n", ts
            printf "------------------------------------------------------------------------------------------\n"
            printf " Promotion Candidates (pgpromote_cand)    : %d\n", pcand
            printf " Promotion Tried (pgpromote_tried)        : %d\n", ptried
            printf " Promoted Memory Volume                   : %.2f MB (%d pages)\n", ppages * p_mb, ppages
            printf " Promotion Success Rate (prom / tried)    : %.2f%% (Drop vs cand: %.2f%%)\n", pct(ppage, p_den), pct(p_drop, pcand)
            printf " Ping-Pong / Re-promotion Rate            : %.2f%% (%d / %d candidates)\n", pct(pcand_d, pcand), pcand_d, pcand
            printf " Migration Failure Breakdown              : dst_full=%d (%.2f%%), isolate=%d, nomem=%d, refcnt=%d\n", dfull, pct(dfull, df_den), diso, dnomem, dref
            printf " Demoted Memory Volume                    : %.2f MB (%d pages)\n", dem_tot * p_mb, dem_tot
            printf " Demoted Pages (anon / file)              : %d anon / %d file\n", dem_anon, dem_file
            printf " Demoted By (kswapd / direct)             : %d kswapd / %d direct (%.2f%% direct)\n", dem_ks, dem_dir, pct(dem_dir, dem_tot)
            printf " Average Promotion Bandwidth              : %.2f MB/s\n", ppages * p_bw
            printf " Average Demotion Bandwidth               : %.2f MB/s\n", dem_tot * p_bw
            printf " Slow Tier Node 1 Used Memory             : %d MB (Growth: +%d MB)\n", n1, dn1
            printf "==========================================================================================\n\n"
        }'
    fi
}

# ------------------------------------------------------------------------------------------
# Main Dispatcher
# ------------------------------------------------------------------------------------------
case "${1:-}" in
    --start|-s)
        start_monitor
        ;;
    --stop)
        shift
        stop_monitor "$@"
        ;;
    --cleanup|-c)
        stop_timeseries_sampler
        cleanup_state_files
        ;;
    --help|-h)
        cat <<EOF
Usage:
  $0 --start                    # Capture baseline counters before execution
  $0 --stop [WORKLOAD_COMMAND]  # Capture final counters, calculate deltas and print report
  $0 --cleanup                  # Stop sampler and remove session state files
  $0 <command>                  # Standalone execution wrapped under GNU time
EOF
        exit 0
        ;;
    *)
        if [ $# -eq 0 ]; then
            echo "Usage: $0 [--start | --stop <cmd> | --cleanup | <command>]" >&2
            exit 1
        fi
        start_monitor
        _status=0
        /usr/bin/time -v bash -c "exec $*" || _status=$?
        stop_monitor "$@"
        exit "$_status"
        ;;
esac
