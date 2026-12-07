#!/bin/bash
# -------------------------------------------------------------------
# Tiered Memory Workload Runner & Orchestrator
# Usage: sudo ./run_workloads.sh [TARGET_ALIAS] [DATASET] [TIER_RATIO]
# -------------------------------------------------------------------

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
OUTPUT_DIR="${ROOT_DIR}/workloads/output"

source "${SCRIPT_DIR}/common.sh"

show_help() {
    cat <<EOF
==========================================================================================
 Tiered Memory Workload Runner & Orchestrator
==========================================================================================
Usage (Normal / Manual Runs):
  sudo $0 [TARGET_ALIAS] [DATASET: kron | urand | twitter | ...]

Usage (Automated Regression Only):
  sudo $0 [TARGET_ALIAS] [DATASET] [TIER_RATIO: 1:1 | 1:2 | ...]

Arguments & Options:
  TARGET_ALIAS   Workload target (e.g. gapbs_pr, silo_tpcc, redis, xsbench, spec2026_<bench>)
  DATASET        Graph dataset for GAPBS (kron, urand, twitter, web, road)
  TIER_RATIO     [REGRESSION ONLY] Fast:Slow ratio tag passed by run_auto_regression.sh
  THP / THP_MODE Transparent Huge Pages mode: always, madvise, never

Examples:
  sudo $0 gapbs_pr urand
  sudo $0 gapbs_bc kron
  sudo $0 silo_tpcc
  sudo $0 redis
  sudo $0 spec2026_820.cloverleaf_s
==========================================================================================
EOF
    exit 0
}

if [ -z "${1:-}" ] || [ "$1" == "-h" ] || [ "$1" == "--help" ]; then
    show_help
fi

GET_LOG_PATH=0
if [ "${1:-}" == "--get-log-path" ]; then
    GET_LOG_PATH=1
    shift
fi

# ------------------------------------------------------------------------------------------
# Parameter Normalization, Target Resolution & Output Path Setup
# ------------------------------------------------------------------------------------------
normalize_params() {
    PREFETCH_ENABLED="${PREFETCH_ENABLED:-1}"
    PREFETCH_NAIVE="${PREFETCH_NAIVE:-0}"
    PREFETCH_ADAPTIVE="${PREFETCH_ADAPTIVE:-1}"
    PREFETCH_HINT="${PREFETCH_HINT:-0}"
    PREFETCH_PROMOTE_DISTANCE="${PREFETCH_PROMOTE_DISTANCE:-5}"
    PREFETCH_DEMOTE_DISTANCE="${PREFETCH_DEMOTE_DISTANCE:-2}"
    PREFETCH_MIN_DISTANCE="${PREFETCH_MIN_DISTANCE:-0}"
    PREFETCH_MAX_DISTANCE="${PREFETCH_MAX_DISTANCE:-12}"
    THP_MODE="${THP_MODE:-${THP:-madvise}}"

    local _v
    for _v in PREFETCH_PROMOTE_DISTANCE PREFETCH_DEMOTE_DISTANCE PREFETCH_MIN_DISTANCE PREFETCH_MAX_DISTANCE; do
        if [[ ! "${!_v}" =~ ^[0-9]+$ ]]; then
            log_echo "${RED}[ERROR] ${_v} must be a non-negative integer (got '${!_v}').${NC}" >&2
            exit 1
        fi
    done

    if [ "${PREFETCH_PROMOTE_DISTANCE}" == "0" ] || [ "${PREFETCH_DEMOTE_DISTANCE}" == "0" ]; then
        if [ "${PREFETCH_ADAPTIVE}" == "1" ]; then
            log_echo "${RED}[ERROR] PREFETCH_ADAPTIVE=1 cannot be used with distance 0!${NC}" >&2
            exit 1
        fi
        PREFETCH_ENABLED=0
    fi
}

resolve_workload_target() {
    TARGET="${1:-}"
    DATASET="${2:-}"
    RATIO="${3:-${TIER_RATIO:-}}"

    # If $2 matches ratio format (e.g. 1:1, 1:2, 1_1, ratio_1_1) and $3 was not given
    if [[ "$DATASET" =~ ^(ratio_)?[0-9]+[:_][0-9]+$ ]] && [ -z "${3:-}" ]; then
        RATIO="$DATASET"
        DATASET=""
    fi

    split_gapbs_alias

    RATIO_TAG=""
    if [ -n "$RATIO" ]; then
        RATIO_TAG="${RATIO//:/_}"
        RATIO_TAG="${RATIO_TAG#ratio_}"
    fi

    WORKLOAD_CMD="$(RATIO_TAG="${RATIO_TAG}" "${SCRIPT_DIR}/exec_workload.sh" --get-cmd "$TARGET" ${DATASET:+"$DATASET"} 2>/dev/null || true)"
    if [ -z "$WORKLOAD_CMD" ]; then
        log_echo "${RED}[ERROR] Failed to resolve executable command for target '$*'. Check exec_workload.sh --help.${NC}" >&2
        exit 1
    fi

    TARGET_EXE_NAME="$("${SCRIPT_DIR}/exec_workload.sh" --get-target-exe "$TARGET" 2>/dev/null || true)"
}

resolve_output_paths() {
    KERNEL_VER="$(uname -r)"
    TARGET_DIR="${TARGET_DIR:-${OUTPUT_DIR}/${KERNEL_VER}}"

    FILENAME_SUFFIX="${TARGET}${DATASET:+_${DATASET}}${RATIO_TAG:+_${RATIO_TAG}}"
    if [[ "${KERNEL_VER,,}" == *mace* || "${KERNEL_VER,,}" == *prefetch* ]]; then
        local adapt_tag="" engine_tag="_deeptune"
        [ "${PREFETCH_ADAPTIVE}" == "1" ] && adapt_tag="_min${PREFETCH_MIN_DISTANCE}_max${PREFETCH_MAX_DISTANCE}_adapt"
        [ "${PREFETCH_ADAPTIVE}" == "0" ] && adapt_tag="_static"
        [ "${PREFETCH_NAIVE}" == "1" ] && engine_tag="_naive"

        if [ "${PREFETCH_ENABLED}" == "0" ] || { [ "${PREFETCH_PROMOTE_DISTANCE}" == "0" ] && [ "${PREFETCH_DEMOTE_DISTANCE}" == "0" ]; }; then
            FILENAME_SUFFIX+="_0"
        else
            FILENAME_SUFFIX+="_p${PREFETCH_PROMOTE_DISTANCE}_d${PREFETCH_DEMOTE_DISTANCE}_h${PREFETCH_HINT}${engine_tag}${adapt_tag}"
        fi
    fi
    FILENAME_SUFFIX+="_${THP_MODE}"

    REGRESS_LOG_FILE="${TARGET_DIR}/regress_${FILENAME_SUFFIX}.log"
    if [ "${GET_LOG_PATH}" -eq 1 ]; then
        echo "${REGRESS_LOG_FILE}"
        exit 0
    fi
}

normalize_params
resolve_workload_target "$@"
resolve_output_paths

# Root privilege elevation (after fast --help / --get-log-path exit)
if [ "$EUID" -ne 0 ]; then
    echo "[!] This script requires root privileges. Elevating via sudo..."
    exec sudo env PATH="$PATH" ROOT_DIR="$ROOT_DIR" TIER_RATIO="${TIER_RATIO:-}" RATIO="${RATIO:-}" \
        THP_MODE="${THP_MODE}" \
        PREFETCH_ENABLED="${PREFETCH_ENABLED}" PREFETCH_NAIVE="${PREFETCH_NAIVE}" \
        PREFETCH_ADAPTIVE="${PREFETCH_ADAPTIVE}" \
        PREFETCH_PROMOTE_DISTANCE="${PREFETCH_PROMOTE_DISTANCE}" \
        PREFETCH_DEMOTE_DISTANCE="${PREFETCH_DEMOTE_DISTANCE}" \
        PREFETCH_MIN_DISTANCE="${PREFETCH_MIN_DISTANCE}" \
        PREFETCH_MAX_DISTANCE="${PREFETCH_MAX_DISTANCE}" \
        PREFETCH_HINT="${PREFETCH_HINT}" \
        KEEP_MACHINE_CONFIG="${KEEP_MACHINE_CONFIG:-0}" \
        WORKLOAD_TIMEOUT="${WORKLOAD_TIMEOUT:-}" \
        TARGET_DIR="${TARGET_DIR}" "$0" "$@"
fi

mkdir -p "${TARGET_DIR}"
rm -f "${REGRESS_LOG_FILE}"

# Redis disables THP via prctl(PR_SET_THP_DISABLE) when THP=always, and pre-main jemalloc
# THPs across daemonize() fork trigger kernel crashes on HTMM/Memtis.
if [ "${TARGET}" = "redis" ] && [ "${THP_MODE}" = "always" ]; then
    log_echo "[SKIP] Workload '${TARGET}' with THP_MODE='${THP_MODE}' (redis + THP=always) is banned; skipping execution."
    exit 0
fi

# ------------------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------------------
run_setup_kernel() {
    THP_MODE="${THP_MODE}" \
    PREFETCH_ENABLED="${PREFETCH_ENABLED}" \
    PREFETCH_NAIVE="${PREFETCH_NAIVE}" \
    PREFETCH_ADAPTIVE="${PREFETCH_ADAPTIVE}" \
    PREFETCH_HINT="${PREFETCH_HINT}" \
    PREFETCH_PROMOTE_DISTANCE="${PREFETCH_PROMOTE_DISTANCE}" \
    PREFETCH_DEMOTE_DISTANCE="${PREFETCH_DEMOTE_DISTANCE}" \
    PREFETCH_MIN_DISTANCE="${PREFETCH_MIN_DISTANCE}" \
    PREFETCH_MAX_DISTANCE="${PREFETCH_MAX_DISTANCE}" \
    TARGET_EXE_NAME="${TARGET_EXE_NAME}" \
    TARGET_DIR="${TARGET_DIR}" \
    FILENAME_SUFFIX="${FILENAME_SUFFIX}" \
    REGRESS_LOG_FILE="${REGRESS_LOG_FILE}" \
    "${SCRIPT_DIR}/setup_kernel.sh" "$@"
}

evict_background_to_node1() {
    command -v migratepages >/dev/null 2>&1 || return 0

    local thp_str cur_thp="" pid
    thp_str="$(read_sysfs /sys/kernel/mm/transparent_hugepage/enabled)"
    [[ "$thp_str" =~ \[([^]]+)\] ]] && cur_thp="${BASH_REMATCH[1]}"
    [ "$cur_thp" = "always" ] && echo madvise > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true

    for pid in $(ps -eo pid=,rss=,comm= | awk '$1 > 1 && $2 > 0 && $3 !~ /^(systemd.*|sshd|dbus-daemon|irqbalance|agetty|sudo|rg|ps|awk|migratepages|vmtouch|perf|pact|tier-prefetch.*)$/ {print $1}'); do
        [ "$pid" -eq "$$" ] || [ "$pid" -eq "$PPID" ] && continue
        grep -q "/memtis_workload" "/proc/${pid}/cgroup" 2>/dev/null && continue
        migratepages "$pid" 0 1 2>/dev/null || true
    done

    [ "$cur_thp" = "always" ] && echo always > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
}

log_node_headroom() {
    local label="$1" free0_mb free1_mb
    free0_mb=$(( $(read_node_meminfo_kb 0 MemFree) / 1024 ))
    free1_mb=$(( $(read_node_meminfo_kb 1 MemFree) / 1024 ))
    log_echo "[+] ${label}: Node 0 = ${free0_mb} MB free | Node 1 = ${free1_mb} MB free"
}

clean_memory_caches() {
    log_echo "[*] Cleaning all memory caches, compacting memory & quiescing..."
    swapoff -a 2>/dev/null || true
    evict_background_to_node1

    sync
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
    sleep 1
    echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
    sleep 1
    log_node_headroom "Clean Headroom at T=0"
}

STATUS=1

cleanup() {
    trap - INT TERM EXIT
    killall -9 pact perf redis-server dbtest XSBench pr bc bfs cc sssp tc specperl runcpu specmake 2>/dev/null || true
    pkill -9 -f "_base\." 2>/dev/null || true

    PERF_SESSION_ID="$$" "${SCRIPT_DIR}/monitor_performance.sh" --cleanup 2>/dev/null || true

    # Detached timeout guard so a wedged kernel thread cannot block teardown in D state
    if ! run_detached_bounded 40 "${SCRIPT_DIR}/setup_kernel.sh" --autotie-stop; then
        log_echo "${YELLOW}[WARNING] setup_kernel.sh --autotie-stop stalled >20s; requesting immediate reboot.${NC}"
        touch /run/lowtier_need_reboot 2>/dev/null || true
    fi

    # Skip kernel cleanup and CPU restore if a daemon reset reboot was already requested
    if [ ! -f /run/lowtier_need_reboot ]; then
        "${SCRIPT_DIR}/setup_kernel.sh" --cleanup 2>/dev/null || true

        if [ "${KEEP_MACHINE_CONFIG:-0}" != "1" ]; then
            "${SCRIPT_DIR}/setup_machine.sh" --restore 2>/dev/null || true
        fi
    fi

    if [ -n "${SUDO_USER:-}" ]; then
        chown -R "${SUDO_USER}:${SUDO_USER}" "${TARGET_DIR}" 2>/dev/null || true
    fi
}
trap cleanup INT TERM EXIT

# ------------------------------------------------------------------------------------------
# Step 1: Machine Setup (CPU & Uncore Frequency Locking, Topology Pinning)
# ------------------------------------------------------------------------------------------
log_echo "[*] Step 1: Configuring machine hardware environment..."
REGRESS_LOG_FILE="${REGRESS_LOG_FILE}" "${SCRIPT_DIR}/setup_machine.sh"

# ------------------------------------------------------------------------------------------
# Step 2: Cache Cleaning & Dataset Preload (before enabling THP=always / Memtis cgroup)
# ------------------------------------------------------------------------------------------
clean_memory_caches
PRELOAD_CMD="$(RATIO_TAG="${RATIO_TAG}" "${SCRIPT_DIR}/exec_workload.sh" --get-preload-cmd "$TARGET" ${DATASET:+"$DATASET"})"
if [ -n "${PRELOAD_CMD}" ]; then
    log_echo "[+] Preloading dataset onto Slow Tier (Node 1): ${PRELOAD_CMD}"
    set +e
    eval "${PRELOAD_CMD}" 2>&1 | tee -a "${REGRESS_LOG_FILE}"
    set -e
    sync
    echo 1 > /proc/sys/vm/compact_memory 2>/dev/null || true
    sleep 1
    log_node_headroom "Post-Preload Headroom at T=0"
fi

# ------------------------------------------------------------------------------------------
# Step 3: Kernel & Tiered Memory Setup (Baselines, Prefetch Sysfs, THP)
# ------------------------------------------------------------------------------------------
log_echo "[*] Step 3: Configuring kernel tiering and prefetch parameters..."
run_setup_kernel

{
    echo "=========================================================================================="
    echo " Starting Tiered Memory Workload Execution:"
    echo " Kernel Version : ${KERNEL_VER}"
    echo " Workload       : ${TARGET} ${DATASET:-}"
    [ -n "$RATIO" ] && echo " Tier Ratio     : ${RATIO}"
    echo " THP Mode       : ${THP_MODE} ($(read_sysfs /sys/kernel/mm/transparent_hugepage/enabled))"
    echo " Current Memmap : $(grep -oE 'memmap=[^ ]+' /proc/cmdline 2>/dev/null || echo 'none')"
    echo " Regression Log : ${REGRESS_LOG_FILE}"
    echo "=========================================================================================="
} | tee -a "${REGRESS_LOG_FILE}"

# Step 4: Clear kernel dmesg ring buffer so the log only contains this run's data
dmesg -c >/dev/null 2>&1 || true
log_echo "------------------------------------------------------------------------------------------"

# ------------------------------------------------------------------------------------------
# Step 5: Execute Workload with Telemetry & Helper Daemons
# ------------------------------------------------------------------------------------------
# shellcheck disable=SC2086
WORKLOAD_EXEC_CMD="$(run_setup_kernel --wrap-cmd ${WORKLOAD_CMD})"
log_echo "[run_workloads] Running workload: ${WORKLOAD_EXEC_CMD}"

TS_CSV_FILE="${TARGET_DIR}/timeseries_${FILENAME_SUFFIX}.csv"
PERF_SESSION_ID="$$" TS_OUT_FILE="${TS_CSV_FILE}" "${SCRIPT_DIR}/monitor_performance.sh" --start
run_setup_kernel --autotie-start

log_echo "------------------------------------------------------------------------------------------"
if [ -z "${WORKLOAD_TIMEOUT:-}" ]; then
    [[ "${TARGET,,}" == spec* ]] && WORKLOAD_TIMEOUT=7200 || WORKLOAD_TIMEOUT=1800
fi
log_echo "[run_workloads] Workload timeout: ${WORKLOAD_TIMEOUT}s (SIGKILL after +30s)"

set +e
timeout --kill-after=30 "${WORKLOAD_TIMEOUT}" \
    /usr/bin/time -v bash -c "exec ${WORKLOAD_EXEC_CMD}" 2>&1 | tee -a "${REGRESS_LOG_FILE}"
STATUS="${PIPESTATUS[0]}"
set -e

# XSBench returns 1 on custom -g/-p params (hardcoded reference checksum mismatch) on normal completion
if [ "${TARGET}" = "xsbench" ] && [ "${STATUS}" -eq 1 ] && \
   grep -q "Simulation complete\." "${REGRESS_LOG_FILE}" 2>/dev/null && \
   grep -q "Verification checksum:" "${REGRESS_LOG_FILE}" 2>/dev/null; then
    STATUS=0
fi
if [ "${STATUS}" -eq 124 ] || [ "${STATUS}" -eq 137 ]; then
    log_echo "${RED}[ERROR] Workload '${TARGET}' TIMED OUT after ${WORKLOAD_TIMEOUT}s (exit=${STATUS}) — likely kernel livelock/hang.${NC}"
fi

# Print telemetry delta report before dropping caches
PERF_SESSION_ID="$$" "${SCRIPT_DIR}/monitor_performance.sh" --stop "${WORKLOAD_EXEC_CMD}" 2>&1 | tee -a "${REGRESS_LOG_FILE}"

log_echo "------------------------------------------------------------------------------------------"
log_echo "[+] Workload completed (status=${STATUS}). Compiling final statistics..."

# Step 6: Stop daemons, clean up kernel state, drop all caches, and restore machine configuration
cleanup
if [ ! -f /run/lowtier_need_reboot ]; then
    timeout 5 sync 2>/dev/null || true
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
fi

echo "=========================================================================================="
echo " Workload Execution Completed (exit status: ${STATUS})."
echo " Regression Summary saved to : ${REGRESS_LOG_FILE}"
echo "=========================================================================================="
exit "${STATUS}"
