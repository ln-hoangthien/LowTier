#!/bin/bash
# ------------------------------------------------------------------------------
# Kernel & Tiered Memory Setup Script
# Configures kernel tiering parameters, baselines, prefetch sysfs, and THP
# Usage: sudo ./setup_kernel.sh [--cleanup | --status | --autotie-start | --autotie-stop | --wrap-cmd <cmd> | --help]
# ------------------------------------------------------------------------------

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
KERNEL_VER="$(uname -r)"
KERNEL_VER_LC="${KERNEL_VER,,}"

source "${SCRIPT_DIR}/common.sh"
source "${SCRIPT_DIR}/cpu_config.sh"

# Default parameter resolution
THP_MODE="${THP_MODE:-madvise}"
PREFETCH_ENABLED="${PREFETCH_ENABLED:-1}"
PREFETCH_NAIVE="${PREFETCH_NAIVE:-0}"
PREFETCH_ADAPTIVE="${PREFETCH_ADAPTIVE:-1}"
PREFETCH_HINT="${PREFETCH_HINT:-0}"
PREFETCH_PROMOTE_DISTANCE="${PREFETCH_PROMOTE_DISTANCE:-5}"
PREFETCH_DEMOTE_DISTANCE="${PREFETCH_DEMOTE_DISTANCE:-2}"
PREFETCH_MIN_DISTANCE="${PREFETCH_MIN_DISTANCE:-0}"
PREFETCH_MAX_DISTANCE="${PREFETCH_MAX_DISTANCE:-12}"
TARGET_EXE_NAME="${TARGET_EXE_NAME:-pr}"

# ------------------------------------------------------------------------------
# Helper: Write and verify kernel sysfs attribute
# ------------------------------------------------------------------------------
write_sysfs_verified() {
    local file="$1" val="$2" label="${3:-$(basename "$1")}"
    [ -f "$file" ] || return 1

    if ! echo "$val" > "$file" 2>/dev/null; then
        log_echo "${YELLOW}[WARNING] Failed to write '$val' to sysfs attribute '$label' ($file)!${NC}"
        return 1
    fi
    local readback=""
    read -r readback < "$file" 2>/dev/null || true
    if [ "$readback" != "$val" ]; then
        log_echo "${YELLOW}[WARNING] Sysfs mismatch for '$label': requested '$val', but kernel read back '$readback'!${NC}"
        return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Helper: Detect active migration prefetch sysfs interface
# ------------------------------------------------------------------------------
get_prefetch_sysfs() {
    if [ -d "/sys/kernel/mm/page_prefetch" ]; then
        echo "/sys/kernel/mm/page_prefetch"
    elif [ -d "/sys/kernel/mm/pact_prefetch" ]; then
        echo "/sys/kernel/mm/pact_prefetch"
    fi
}

# ------------------------------------------------------------------------------
# Helper: Resolve baseline directory with glob fallback
# ------------------------------------------------------------------------------
resolve_baseline_dir() {
    local preferred="$1" prefix="$2" d
    if [ -d "$preferred" ]; then
        echo "$preferred"
        return 0
    fi
    for d in "${ROOT_DIR}/baselines/${prefix}"*; do
        [ -d "$d" ] && { echo "$d"; return 0; }
    done
    echo "$preferred"
}

get_hybridtier_hook() {
    local base="${1:-${ROOT_DIR}/baselines/hybridtier}"
    local name="hook.so"
    [ "${THP_MODE:-madvise}" == "always" ] && name="hook_huge.so"
    echo "${HYBRIDTIER_HOOK:-${base}/hook/${name}}"
}

# ------------------------------------------------------------------------------
# Helper: Compute usable Node 0 byte quota for Memtis cgroup
# ------------------------------------------------------------------------------
compute_memtis_node0_quota() {
    local node0_total_kb="$(read_node_meminfo_kb 0 MemTotal)"
    local reserve_kb=2306868  # 2.2 GiB (OS_HEADROOM=3 GiB minus ~0.8 GiB hardware/boot hole)
    local quota_kb=$(( node0_total_kb - reserve_kb ))
    [ "${quota_kb}" -lt 131072 ] && quota_kb=131072
    echo $(( quota_kb * 1024 ))
}

# ------------------------------------------------------------------------------
# Helper: Detect stuck kmigraterd spin loop (Memtis 5.15 LRU underflow bug)
# ------------------------------------------------------------------------------
is_kmigraterd_stuck() {
    local pid st1 t1 st2 t2
    for pid in $(pgrep -x 'kmigraterd[0-9]+' 2>/dev/null || true); do
        read -r st1 t1 <<< "$(awk '{print $3, $14 + $15}' "/proc/${pid}/stat" 2>/dev/null || echo "S 0")"
        [ "${st1}" = "R" ] || continue
        sleep 1
        read -r st2 t2 <<< "$(awk '{print $3, $14 + $15}' "/proc/${pid}/stat" 2>/dev/null || echo "S 0")"
        [ "${st2}" = "R" ] && [ $(( t2 - t1 )) -ge 50 ] && return 0
    done
    return 1
}

_drain_memtis_procs() {
    local cgroup="$1" pid
    for pid in $(cat "${cgroup}/cgroup.procs" 2>/dev/null || true); do
        echo "$pid" > /sys/fs/cgroup/cgroup.procs 2>/dev/null || true
    done
}

_disable_memtis_htmm() {
    echo "disabled" > "$1/memory.htmm_enabled"
}

# ------------------------------------------------------------------------------
# Helper: Safely drain and reset Memtis workload cgroup
# ------------------------------------------------------------------------------
reset_memtis_cgroup() {
    local memtis_cgroup="/sys/fs/cgroup/memtis_workload"
    if [ -d "${memtis_cgroup}" ]; then
        # Short-circuit in-flight demote_node() warm-page rescans before any cgroup/RCU teardown.
        # Raise max_at_node0 to 512 GiB (never "max", which maps to PAGE_COUNTER_MAX != ULONG_MAX).
        [ -f /sys/kernel/mm/htmm/htmm_nowarm ] && echo 1 > /sys/kernel/mm/htmm/htmm_nowarm 2>/dev/null || true
        [ -f "${memtis_cgroup}/memory.max_at_node0" ] && echo 549755813888 > "${memtis_cgroup}/memory.max_at_node0" 2>/dev/null || true

        # Check for wedged kmigraterd FIRST: writing cgroup.procs or memory.htmm_enabled calls
        # synchronize_rcu()/kthread_stop() and deadlocks in D state if kmigraterd0 is spinning.
        local abort_reason=""
        if is_kmigraterd_stuck; then
            abort_reason="kmigraterd is stuck spinning (Memtis LRU underflow); skipping cgroup teardown and scheduling immediate reboot."
        elif [ -f "${memtis_cgroup}/cgroup.procs" ] && ! run_detached_bounded 10 _drain_memtis_procs "${memtis_cgroup}"; then
            abort_reason="cgroup.procs drain stalled >5s (RCU blocked); scheduling immediate reboot."
        else
            sleep 0.5
            if is_kmigraterd_stuck; then
                abort_reason="kmigraterd is stuck spinning (Memtis LRU underflow); skipping htmm_enabled=disabled and scheduling immediate reboot."
            elif [ -f "${memtis_cgroup}/memory.htmm_enabled" ] && ! run_detached_bounded 20 _disable_memtis_htmm "${memtis_cgroup}"; then
                abort_reason="memory.htmm_enabled=disabled stalled >10s (kthread_stop); scheduling immediate reboot."
            fi
        fi

        if [ -n "${abort_reason}" ]; then
            log_echo "${YELLOW}[WARNING] ${abort_reason}${NC}"
            touch /run/lowtier_need_reboot 2>/dev/null || true
        else
            rmdir "${memtis_cgroup}" 2>/dev/null || true
        fi
    fi
    [ -f /sys/kernel/mm/htmm/htmm_nowarm ] && echo 0 > /sys/kernel/mm/htmm/htmm_nowarm 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# Helper: Stop Memtis ksamplingd daemon (syscall 450)
# ------------------------------------------------------------------------------
stop_memtis_ksamplingd() {
    if pgrep -x ksamplingd >/dev/null 2>&1; then
        python3 -c "import ctypes; ctypes.CDLL(None).syscall(450, -1)" 2>/dev/null || true
    fi
}

# ------------------------------------------------------------------------------
# Helper: Start Memtis ksamplingd daemon (syscall 449)
# ------------------------------------------------------------------------------
start_memtis_ksamplingd() {
    local ksamp_cpu="${MEMTIS_KSAMPLINGD_CPU:-${PACT_MONITOR_CPU:-30}}"
    local ksamp_pid="$(pgrep -x ksamplingd 2>/dev/null | head -n 1 || true)"
    local status_msg="active"
    if [ -n "${ksamp_pid}" ]; then
        status_msg="already active"
    else
        python3 -c "import ctypes; ctypes.CDLL(None).syscall(449, -1, 0)" 2>/dev/null || true
        sleep 0.5
        ksamp_pid="$(pgrep -x ksamplingd 2>/dev/null | head -n 1 || true)"
    fi
    if [ -n "${ksamp_pid}" ]; then
        command -v taskset >/dev/null 2>&1 && taskset -pc "${ksamp_cpu}" "${ksamp_pid}" >/dev/null 2>&1 || true
        log_echo "[+] Memtis ksamplingd daemon is ${status_msg} (PID ${ksamp_pid}, pinned to CPU ${ksamp_cpu})."
    else
        log_echo "${RED}[ERROR] Memtis ksamplingd failed to start or is not running!${NC}"
    fi
}

# ------------------------------------------------------------------------------
# Helper: Ensure kernel module is compiled and loaded
# ------------------------------------------------------------------------------
ensure_module_loaded() {
    local mod_name="$1" base_dir="$2" sub_dir="$3" label="$4"
    local mod_id="${mod_name//-/_}"
    local target_dir="${base_dir}${sub_dir:+/${sub_dir}}"

    [ -d "${target_dir}" ] || return 1

    if grep -q "^${mod_id}[[:space:]]" /proc/modules 2>/dev/null; then
        rmmod "${mod_id}" 2>/dev/null || true
    fi

    local mod_file="${target_dir}/${mod_name}.ko"
    local mod_vermagic=""
    [ -f "${mod_file}" ] && mod_vermagic="$(modinfo -F vermagic "${mod_file}" 2>/dev/null | awk '{print $1}' || true)"

    if [ "${mod_vermagic}" != "${KERNEL_VER}" ]; then
        local kdir="/lib/modules/${KERNEL_VER}/build"
        log_echo "[*] Cleaning and compiling ${label} ${mod_name}.ko for ${KERNEL_VER}..."
        if [ -d "${kdir}" ]; then
            make -C "${kdir}" M="${target_dir}" clean >/dev/null 2>&1 || true
            make -C "${kdir}" M="${target_dir}" modules CC=gcc-11 HOSTCC=gcc-11 >/dev/null 2>&1 || true
        else
            make -C "${target_dir}" clean >/dev/null 2>&1 || true
            make -C "${target_dir}" CC=gcc-11 HOSTCC=gcc-11 >/dev/null 2>&1 || true
        fi
    fi

    if [ -f "${mod_file}" ]; then
        log_echo "[*] Loading ${label} ${mod_name} module (${mod_file})..."
        insmod "${mod_file}" 2>/dev/null || true
    fi

    if grep -q "^${mod_id}[[:space:]]" /proc/modules 2>/dev/null; then
        log_echo "[+] ${label} ${mod_name} module loaded."
        return 0
    fi
    log_echo "${YELLOW}[WARNING] ${label} kernel detected but ${mod_name}.ko is not loaded!${NC}"
    return 1
}

# ------------------------------------------------------------------------------
# Helper: Log active migration prefetch sysfs parameters
# ------------------------------------------------------------------------------
log_prefetch_status() {
    local prefetch_sysfs="$1" prefix="${2:-Migration Prefetch}"
    local cur_en="$(read_sysfs "${prefetch_sysfs}/enabled")"
    local cur_naive="$(read_sysfs "${prefetch_sysfs}/naive")"
    local cur_hint="$(read_sysfs "${prefetch_sysfs}/hint")"
    local cur_adap="$(read_sysfs "${prefetch_sysfs}/adaptive")"
    local cur_prom="$(read_sysfs "${prefetch_sysfs}/promote_distance")"
    local cur_dem="$(read_sysfs "${prefetch_sysfs}/demote_distance")"
    local cur_min="$(read_sysfs "${prefetch_sysfs}/min_distance")"
    local cur_max="$(read_sysfs "${prefetch_sysfs}/max_distance")"

    local engine_str="deep-tune"
    [ "$cur_naive" == "1" ] && engine_str="naive"

    if [ "$cur_en" == "0" ]; then
        log_echo "[*] ${prefix} (${prefetch_sysfs}): enabled=0 (disabled), hint=${cur_hint:-0}"
    elif [ -f "${prefetch_sysfs}/promote_distance" ]; then
        local mode_str="static"
        [ "$cur_adap" == "1" ] && mode_str="adaptive"
        log_echo "[*] ${prefix} (${prefetch_sysfs}): enabled=${cur_en} (engine=${engine_str}, promote=${cur_prom:-N/A}, demote=${cur_dem:-N/A}, mode=${mode_str}${cur_min:+, min_dist=${cur_min}}${cur_max:+, max_dist=${cur_max}}), hint=${cur_hint:-0}"
    else
        log_echo "[*] ${prefix} (${prefetch_sysfs}): enabled=${cur_en} (engine=${engine_str}), hint=${cur_hint:-0}"
    fi
}

# ------------------------------------------------------------------------------
# Helper: Log active Node 0 tiering status and watermark buffer
# ------------------------------------------------------------------------------
log_tiering_status() {
    local demote_en="$(read_sysfs /sys/kernel/mm/numa/demotion_enabled)"
    local numa_bal="$(sysctl -n kernel.numa_balancing 2>/dev/null || true)"
    local tiers="" d
    for d in /sys/devices/virtual/memory_tiering/memory_tier*; do
        [ -d "$d" ] && tiers+="${tiers:+ }${d##*/}"
    done
    log_echo "[*] Node 0 Tiering Status: demotion_enabled=${demote_en:-false}, numa_balancing=${numa_bal}${tiers:+, tiers=[${tiers}]}"
    log_echo "[*] Node 0 Watermark Buffer: min_free_kbytes=$(sysctl -n vm.min_free_kbytes 2>/dev/null || echo N/A), watermark_scale_factor=$(sysctl -n vm.watermark_scale_factor 2>/dev/null || echo N/A)"
}

# ------------------------------------------------------------------------------
# Show current kernel tiering, prefetch, and THP configuration status
# ------------------------------------------------------------------------------
show_status() {
    local prefetch_sysfs="$(get_prefetch_sysfs)"

    log_echo "=========================================================================================="
    log_echo " Kernel Tiering & Prefetch Configuration Status (${KERNEL_VER})"
    log_echo "=========================================================================================="
    if [ -n "$prefetch_sysfs" ]; then
        log_prefetch_status "$prefetch_sysfs" "Migration Prefetch"
    else
        log_echo "[*] Migration Prefetch: Not present in this kernel"
    fi

    local cur_thp="$(read_sysfs /sys/kernel/mm/transparent_hugepage/enabled)"
    local cur_defrag="$(read_sysfs /sys/kernel/mm/transparent_hugepage/defrag)"
    log_echo "[*] Transparent Huge Pages (THP): enabled=${cur_thp:-N/A}, defrag=${cur_defrag:-N/A}"

    log_tiering_status
    log_echo "=========================================================================================="
}

# ------------------------------------------------------------------------------
# Configure kernel tiering, baseline environments, prefetch sysfs, and THP
# ------------------------------------------------------------------------------
configure_kernel() {
    log_echo "[*] Starting kernel setup for: ${KERNEL_VER}..."
    sysctl -w kernel.perf_event_paranoid=-1 >/dev/null 2>&1 || true

    if grep -q "^kswapdrst[[:space:]]" /proc/modules 2>/dev/null; then
        log_echo "[*] Unloading kswapdrst module to allow direct allocation fallback to Node 1..."
        rmmod kswapdrst 2>/dev/null || true
    fi

    # Rebuild tier-prefetch-mon only when missing or any source/header/Makefile changed
    if [[ "${KERNEL_VER_LC}" == *mace* || "${KERNEL_VER_LC}" == *prefetch* ]]; then
        local mon_dir="${ROOT_DIR}/baselines/tier-prefetch-mon"
        local mon_bin="${mon_dir}/tier-prefetch-mon"
        if [ -d "${mon_dir}" ] && { [ ! -x "${mon_bin}" ] || [ -n "$(find "${mon_dir}" -maxdepth 1 \( -name '*.c' -o -name '*.h' -o -name 'Makefile' \) -newer "${mon_bin}" 2>/dev/null)" ]; }; then
            make -C "${mon_dir}" clean >/dev/null 2>&1 || true
            make -C "${mon_dir}" >/dev/null 2>&1 || true
        fi
        killall -9 tier-prefetch-mon 2>/dev/null || true
    fi

    # ------------------
    # NOMAD Setup
    # ------------------
    if [[ "${KERNEL_VER_LC}" == *nomad* ]]; then
        local nomad_pref="${ROOT_DIR}/baselines/nomad"
        [[ "${KERNEL_VER_LC}" == *alto* ]] && nomad_pref+="-alto"
        local nomad_dir="$(resolve_baseline_dir "$nomad_pref" "nomad")"
        ensure_module_loaded "async_promote" "${nomad_dir}" "nomad_module" "Nomad" || true

        log_echo "[*] Activating Nomad Tiered NUMA Balancing (mode 2) and demotion..."
        sysctl -w kernel.numa_balancing=2 >/dev/null 2>&1 || true
        echo true > /sys/kernel/mm/numa/demotion_enabled 2>/dev/null || true

    # ------------------
    # Memtis Setup
    # ------------------
    elif [[ "${KERNEL_VER_LC}" == *memtis* || "${KERNEL_VER_LC}" == *htmm* ]]; then
        log_echo "[*] Activating Memtis kernel tiering environment (htmm_mode=2 from T=0)..."
        sysctl -w kernel.numa_balancing=0 >/dev/null 2>&1 || true
        echo false > /sys/kernel/mm/numa/demotion_enabled 2>/dev/null || true

        [ -f /sys/kernel/mm/htmm/htmm_cxl_mode ] && echo "enabled" > /sys/kernel/mm/htmm/htmm_cxl_mode 2>/dev/null || true

        # Attach caller shell before workload fork/exec so mm->htmm_enabled and pginfo initialize cleanly
        local memtis_cgroup="/sys/fs/cgroup/memtis_workload"
        reset_memtis_cgroup
        mkdir -p "${memtis_cgroup}" 2>/dev/null || true

        echo "+memory" > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null || true
        echo "+cpuset" > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null || true
        [ -f "${memtis_cgroup}/memory.htmm_enabled" ] && echo "enabled" > "${memtis_cgroup}/memory.htmm_enabled" 2>/dev/null || true
        if [ -f "${memtis_cgroup}/cgroup.procs" ]; then
            echo "${PPID}" > "${memtis_cgroup}/cgroup.procs" 2>/dev/null || true
            echo $$ > "${memtis_cgroup}/cgroup.procs" 2>/dev/null || true
        fi

        # Apply memory.max_at_node0 immediately so Memtis manages Node 0 from T=0
        local node0_usable_bytes="$(compute_memtis_node0_quota)"
        if [ -f "${memtis_cgroup}/memory.max_at_node0" ]; then
            echo "${node0_usable_bytes}" > "${memtis_cgroup}/memory.max_at_node0" 2>/dev/null || true
            log_echo "[*] Memtis Node 0 Memory Quota set to: $(read_sysfs "${memtis_cgroup}/memory.max_at_node0" || echo "${node0_usable_bytes}") bytes"
        fi

        # Activate HTMM sampling & migration immediately (no autotie deferral)
        [ -f /sys/kernel/mm/htmm/htmm_mode ] && echo 2 > /sys/kernel/mm/htmm/htmm_mode 2>/dev/null || true
        start_memtis_ksamplingd

    # ------------------
    # Colloid Setup
    # ------------------
    elif [[ "${KERNEL_VER_LC}" == *colloid* ]]; then
        local colloid_pref="${ROOT_DIR}/baselines/colloid-tpp"
        [[ "${KERNEL_VER_LC}" == *alto* ]] && colloid_pref+="-alto"
        local colloid_dir="$(resolve_baseline_dir "$colloid_pref" "colloid")"

        ensure_module_loaded "tierinit" "${colloid_dir}" "tierinit" "Colloid" || true
        ensure_module_loaded "colloid-mon" "${colloid_dir}" "colloid-mon" "Colloid" || true

        log_echo "[*] Activating Colloid Tiered NUMA Balancing (mode 6: TIERING | COLLOID) and demotion..."
        sysctl -w kernel.numa_balancing=6 >/dev/null 2>&1 || true
        echo true > /sys/kernel/mm/numa/demotion_enabled 2>/dev/null || true

    # ------------------
    # PACT Setup
    # ------------------
    elif [[ "${KERNEL_VER_LC}" == *pact* ]]; then
        local pact_dir="$(resolve_baseline_dir "${ROOT_DIR}/baselines/pact" "pact")"

        ensure_module_loaded "tierinit" "${pact_dir}" "tierinit" "PACT" || true
        ensure_module_loaded "kswapdrst" "${pact_dir}" "kswapdrst" "PACT" || true

        if [ ! -x "${pact_dir}/src/pact" ] && [ -d "${pact_dir}/src" ]; then
            log_echo "[*] Building PACT daemon (${pact_dir}/src/pact)..."
            make -C "${pact_dir}/src" >/dev/null 2>&1 || true
        fi
        [ -x "${pact_dir}/src/pact" ] || log_echo "${RED}[ERROR] PACT daemon binary not found or failed to build: ${pact_dir}/src/pact${NC}"

        # Keep kernel LRU demotion continuously enabled (matching MoatLab/PACT main's continuous
        # demotion behavior) with zone_reclaim_mode=0 so Node 0 overflows cleanly to Node 1 and
        # PACT's balance loop never permanently locks demotion_enabled=0 after an ingestion burst.
        log_echo "[*] Activating PACT kernel tiering environment (demotion_enabled=true)..."
        sysctl -w vm.zone_reclaim_mode=0 >/dev/null 2>&1 || true
        sysctl -w kernel.numa_balancing=0 >/dev/null 2>&1 || true
        echo true > /sys/kernel/mm/numa/demotion_enabled 2>/dev/null || true

    # ------------------
    # HybridTier Setup
    # ------------------
    elif [[ "${KERNEL_VER_LC}" == *hybridtier* ]]; then
        local hybridtier_dir="$(resolve_baseline_dir "${ROOT_DIR}/baselines/hybridtier" "hybridtier")"
        local hook_so="$(get_hybridtier_hook "${hybridtier_dir}")"
        local hook_target="$(basename "${hook_so}")"
        local node0_kb="$(read_node_meminfo_kb 0 MemTotal)"
        local fast_mem_gb=$(( (node0_kb + 524288) / 1048576 ))
        [ "${fast_mem_gb}" -lt 1 ] && fast_mem_gb=1

        if [ -d "${hybridtier_dir}/hook" ]; then
            make -B -C "${hybridtier_dir}/hook" "${hook_target}" TARGET_EXE_NAME="${TARGET_EXE_NAME}" FAST_MEMORY_SIZE_GB="${fast_mem_gb}" >/dev/null 2>&1 || true
        fi
        if [ -f "${hook_so}" ]; then
            log_echo "[+] HybridTier hook library built: ${hook_so} (target=${TARGET_EXE_NAME}, fast_mem=${fast_mem_gb} GB)"
        else
            log_echo "${RED}[ERROR] HybridTier hook library missing: ${hook_so}${NC}"
        fi

        log_echo "[*] Activating HybridTier kernel environment..."
        sysctl -w vm.zone_reclaim_mode=0 >/dev/null 2>&1 || true
        sysctl -w kernel.numa_balancing=0 >/dev/null 2>&1 || true
        sysctl -w vm.watermark_scale_factor=10 >/dev/null 2>&1 || true
        echo false > /sys/kernel/mm/numa/demotion_enabled 2>/dev/null || true
        echo 0x0000 > /sys/kernel/mm/lru_gen/enabled 2>/dev/null || true
        sysctl -w kernel.perf_event_max_sample_rate=150000 >/dev/null 2>&1 || true
        sysctl -w kernel.perf_cpu_time_max_percent=0 >/dev/null 2>&1 || true

        if [ ! -e "/ssd1/songxin8/thesis/autonuma/linux-6.1-rc6/tools/perf/perf" ]; then
            mkdir -p /ssd1/songxin8/thesis/autonuma/linux-6.1-rc6/tools/perf 2>/dev/null || true
            ln -sf "$(command -v perf || echo /usr/bin/perf)" /ssd1/songxin8/thesis/autonuma/linux-6.1-rc6/tools/perf/perf 2>/dev/null || true
        fi

    # ------------------------------------
    # AutoNUMA / Generic Setup
    # ------------------------------------
    elif [[ "${KERNEL_VER_LC}" == *generic* || "${KERNEL_VER_LC}" == *autonuma* ]]; then
        ensure_module_loaded "tierinit" "${ROOT_DIR}/baselines/autonuma" "tierinit" "AutoNUMA" || true

        log_echo "[*] Activating AutoNUMA + Tiered Balancing (mode 3) and demotion..."
        sysctl -w kernel.numa_balancing=3 >/dev/null 2>&1 || sysctl -w kernel.numa_balancing=2 >/dev/null 2>&1 || sysctl -w kernel.numa_balancing=1 >/dev/null 2>&1 || true
        echo true > /sys/kernel/mm/numa/demotion_enabled 2>/dev/null || true

    # ------------------------------------
    # Upstream TPP / Generic Fallback
    # ------------------------------------
    else
        log_echo "[*] Activating TPP Tiered NUMA Balancing (mode 2) and demotion..."
        sysctl -w kernel.numa_balancing=2 >/dev/null 2>&1 || sysctl -w kernel.numa_balancing=1 >/dev/null 2>&1 || true
        echo true > /sys/kernel/mm/numa/demotion_enabled 2>/dev/null || true
    fi

    # ------------------------------------------------------------------------------------------
    # Migration Prefetch Online Configuration
    # ------------------------------------------------------------------------------------------
    local prefetch_sysfs="$(get_prefetch_sysfs)"

    if [ -n "$prefetch_sysfs" ]; then
        write_sysfs_verified "${prefetch_sysfs}/enabled" "${PREFETCH_ENABLED}" "enabled" || true
        [ -f "${prefetch_sysfs}/naive" ] && write_sysfs_verified "${prefetch_sysfs}/naive" "${PREFETCH_NAIVE}" "naive" || true
        write_sysfs_verified "${prefetch_sysfs}/adaptive" "${PREFETCH_ADAPTIVE}" "adaptive" || true
        write_sysfs_verified "${prefetch_sysfs}/hint" "${PREFETCH_HINT}" "hint" || true

        write_sysfs_verified "${prefetch_sysfs}/min_distance" "${PREFETCH_MIN_DISTANCE}" "min_distance" || true
        write_sysfs_verified "${prefetch_sysfs}/max_distance" "${PREFETCH_MAX_DISTANCE}" "max_distance" || true

        if [ -f "${prefetch_sysfs}/promote_distance" ] && [ "${PREFETCH_ENABLED}" != "0" ]; then
            write_sysfs_verified "${prefetch_sysfs}/promote_distance" "${PREFETCH_PROMOTE_DISTANCE}" "promote_distance" || true
            write_sysfs_verified "${prefetch_sysfs}/demote_distance"  "${PREFETCH_DEMOTE_DISTANCE}"  "demote_distance" || true
        fi
        log_prefetch_status "$prefetch_sysfs" "Migration Prefetch Online Parameters"
    fi

    # ------------------------------------------------------------------------------------------
    # Transparent Huge Pages (THP) Online Configuration
    # ------------------------------------------------------------------------------------------
    local thp_target="${THP_MODE:-madvise}"
    [[ "${thp_target}" =~ ^(always|madvise|never)$ ]] || thp_target="madvise"

    # Always keep defrag=madvise (Linux default) to avoid synchronous compaction stalls on a tight fast tier
    local defrag_target="madvise"

    echo "${thp_target}" > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
    echo "${defrag_target}" > /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null || true
    local cur_thp="$(read_sysfs /sys/kernel/mm/transparent_hugepage/enabled)"
    local cur_defrag="$(read_sysfs /sys/kernel/mm/transparent_hugepage/defrag)"

    log_echo "[*] Transparent Huge Pages (THP): enabled=${cur_thp:-N/A} (target=${thp_target}), defrag=${cur_defrag:-N/A} (target=${defrag_target})"

    log_tiering_status
}

# ------------------------------------------------------------------------------
# Helper Daemons: Start userspace tiering/prefetch daemons immediately (no autotie wait)
# ------------------------------------------------------------------------------
autotie_start() {
    # Ensure helper daemons (PACT, tier-prefetch-mon) run in root cgroup, not memtis_workload
    [ -f /sys/fs/cgroup/cgroup.procs ] && echo $$ > /sys/fs/cgroup/cgroup.procs 2>/dev/null || true

    local target_exe="${TARGET_EXE_NAME:-pr}"
    local pact_actual_pid_file="/tmp/pact_actual_pid"
    local pact_watcher_pid_file="/tmp/pact_watcher_pid"
    rm -f "${pact_actual_pid_file}" "${pact_watcher_pid_file}"

    local pact_dir="$(resolve_baseline_dir "${ROOT_DIR}/baselines/pact" "pact")"
    local pact_bin="${pact_dir}/src/pact"

    local is_pact=0 need_pact=0
    if [[ "${KERNEL_VER_LC}" == *pact* ]]; then
        is_pact=1
        if [ -x "${pact_bin}" ]; then
            need_pact=1
        else
            log_echo "${RED}[ERROR] PACT kernel running but binary is missing: ${pact_bin}${NC}"
        fi
    fi

    local is_prefetch=0 has_embedded_mon=0
    [[ "${KERNEL_VER_LC}" == *mace* || "${KERNEL_VER_LC}" == *prefetch* ]] && is_prefetch=1
    if [ ${need_pact} -eq 1 ] && strings "${pact_bin}" 2>/dev/null | grep -q "prefetch_coro"; then
        has_embedded_mon=1
    elif [[ "${KERNEL_VER_LC}" == *hybridtier* ]]; then
        local hybrid_hook="$(get_hybridtier_hook)"
        if [ -f "${hybrid_hook}" ] && strings "${hybrid_hook}" 2>/dev/null | grep -q "hybridtier_prefetch"; then
            has_embedded_mon=1
        fi
    fi

    # Start adaptive prefetch monitor immediately unless the active daemon already embeds mig_telemetry
    if [ ${is_prefetch} -eq 1 ] && [ ${has_embedded_mon} -eq 0 ] && { [ ${is_pact} -eq 0 ] || [ ${need_pact} -eq 1 ]; }; then
        local mon_bin="${ROOT_DIR}/baselines/tier-prefetch-mon/tier-prefetch-mon"
        local prefetch_mon_log="${TARGET_DIR:-/tmp}/prefetch_mon_${FILENAME_SUFFIX:-run}.log"
        if [ "${PREFETCH_ENABLED:-1}" != "0" ] && [ "${PREFETCH_ADAPTIVE:-1}" == "1" ] && [ -x "${mon_bin}" ]; then
            local mon_interval_ms="${PREFETCH_MON_INTERVAL_MS:-50}"
            log_echo "[+] Starting tier-prefetch-mon daemon immediately for ${KERNEL_VER} (cpu_mask=${WORKLOAD_CPU_MASK}, interval=${mon_interval_ms}ms, cpu=${PREFETCH_MON_CPU})..."
            taskset -c "${PREFETCH_MON_CPU}" "${mon_bin}" --daemon --interval-ms "${mon_interval_ms}" --cpu-mask "${WORKLOAD_CPU_MASK}" > "${prefetch_mon_log}" 2>&1 &
            echo $! > /tmp/tier_prefetch_mon.pid
        fi
    fi

    # PACT is a userspace daemon that requires the workload's PID (--workload <PID>).
    # Wait briefly for the workload process to spawn, then attach immediately.
    # Default PACT_DEMOTION_MARGIN=UINT64_MAX keeps /sys/kernel/mm/numa/demotion_enabled=1
    # continuously (balance.c saturates n_promoted + margin to UINT64_MAX), preventing
    # ingestion-phase kswapd bursts from permanently locking demotion off.
    if [ ${need_pact} -eq 1 ]; then
        local pact_log_file="${TARGET_DIR:-/tmp}/pact_${FILENAME_SUFFIX:-run}.log"
        local pact_margin="${PACT_DEMOTION_MARGIN:-18446744073709551615}"
        local is_multi_pid=0
        local spec_pgrep_pat="_base\\."
        if [ "${target_exe}" = "runcpu" ] || [ "${target_exe}" = "specperl" ]; then
            is_multi_pid=1
        elif [[ "${target_exe}" == *_base.* ]]; then
            is_multi_pid=1
            spec_pgrep_pat="${target_exe}"
        fi
        : > "${pact_log_file}"

        (
            local last_attached_pid=""
            local attached_any=0

            while true; do
                local target_pid=""
                local attempts=0
                local max_attempts=150 # up to 30 seconds for single-process spawn

                while true; do
                    if [ "${target_exe}" = "run_redis.sh" ] || [ "${target_exe}" = "redis-server" ]; then
                        target_pid="$(pgrep -n -x redis-server 2>/dev/null || true)"
                    elif [ ${is_multi_pid} -eq 1 ]; then
                        target_pid="$(pgrep -n -f "${spec_pgrep_pat}" 2>/dev/null || true)"
                    elif [ -n "${target_exe}" ] && [ "${target_exe}" != "*" ]; then
                        target_pid="$(pgrep -n -x "${target_exe}" 2>/dev/null || true)"
                    fi

                    if [ -n "${target_pid}" ] && [ "${target_pid}" != "${last_attached_pid}" ]; then
                        break
                    fi
                    if [ ${is_multi_pid} -eq 0 ]; then
                        attempts=$((attempts + 1))
                        [ ${attempts} -ge ${max_attempts} ] && break
                    fi
                    sleep 0.2
                done

                if [ -z "${target_pid}" ] || [ "${target_pid}" = "${last_attached_pid}" ]; then
                    if [ ${attached_any} -eq 0 ]; then
                        echo -e "${RED}[!] WARNING: PACT attacher could not find running workload '${target_exe}'!${NC}" >&2
                    fi
                    break
                fi

                # Brief settle matching original run-pact.sh (sleep 2) so the process completes exec
                # and initial first-touch overflow before PACT toggles demotion_enabled online.
                sleep 2

                # For SPEC multi-invocation wrappers, refresh to the newest child in case we woke on a launcher shell
                if [ ${is_multi_pid} -eq 1 ]; then
                    local newer_pid="$(pgrep -n -f "${spec_pgrep_pat}" 2>/dev/null || true)"
                    if [ -n "${newer_pid}" ] && [ "${newer_pid}" != "${last_attached_pid}" ]; then
                        target_pid="${newer_pid}"
                    fi
                fi

                if kill -0 "${target_pid}" 2>/dev/null; then
                    last_attached_pid="${target_pid}"
                    attached_any=1
                    echo "[+] PACT daemon attaching immediately to PID ${target_pid} (demotion_margin=${pact_margin})..."

                    # Temporarily expand Thread 0's affinity so PACT discovers all workload cores at startup, then restore
                    local orig_mask="$(taskset -p "${target_pid}" 2>/dev/null | awk '{print $NF}' || true)"
                    taskset -p -c "${WORKLOAD_CPU_RANGE}" "${target_pid}" >/dev/null 2>&1 || true

                    "${pact_bin}" --workload "${target_pid}" --monitor-cpu "${PACT_MONITOR_CPU}" --migration-cpu "${PACT_MIGRATION_CPU}" --demotion-margin "${pact_margin}" --log-level 2 >> "${pact_log_file}" 2>&1 &
                    local actual_pact_pid=$!
                    echo "${actual_pact_pid}" > "${pact_actual_pid_file}"

                    ( sleep 0.5; [ -n "${orig_mask}" ] && taskset -p "${orig_mask}" "${target_pid}" >/dev/null 2>&1 || true ) &
                    wait "${actual_pact_pid}" || true
                    rm -f "${pact_actual_pid_file}"
                fi

                [ ${is_multi_pid} -eq 0 ] && break
            done
        ) &
        local watcher_pid=$!
        echo "${watcher_pid}" > "${pact_watcher_pid_file}"
        log_echo "[+] PACT PID attacher started (PID ${watcher_pid}, multi_pid=${is_multi_pid})."
    fi
}

# ------------------------------------------------------------------------------
# Helper Daemons: Stop userspace daemons and clean up tiering state
# ------------------------------------------------------------------------------
autotie_stop() {
    stop_pid_gracefully "$(read_sysfs /tmp/tier_prefetch_mon.pid)" 4 INT
    rm -f /tmp/tier_prefetch_mon.pid

    local pact_actual_pid_file="/tmp/pact_actual_pid"
    local pact_watcher_pid_file="/tmp/pact_watcher_pid"

    # Stop watcher first so a multi-PID loop cannot spawn a new PACT during teardown
    local watcher_pid="$(read_sysfs "${pact_watcher_pid_file}")"
    [ -n "${watcher_pid}" ] && kill -9 "${watcher_pid}" 2>/dev/null || true

    local actual_pact_pid="$(read_sysfs "${pact_actual_pid_file}")"
    if [ -n "${actual_pact_pid}" ] && kill -0 "${actual_pact_pid}" 2>/dev/null; then
        log_echo "[*] Waiting for PACT daemon (PID ${actual_pact_pid}) to finalize..."
        local i
        for (( i = 0; i < 20; i++ )); do
            kill -0 "${actual_pact_pid}" 2>/dev/null || break
            sleep 0.1
        done
        stop_pid_gracefully "${actual_pact_pid}" 10 INT
    fi
    rm -f "${pact_actual_pid_file}" "${pact_watcher_pid_file}"

    # Terminate orphan perf stat process spawned by HybridTier's hook.so
    if [[ "${KERNEL_VER_LC}" == *hybridtier* ]]; then
        pkill -f "perf stat -I 60000" 2>/dev/null || true
    fi

    if [[ "${KERNEL_VER_LC}" == *memtis* || "${KERNEL_VER_LC}" == *htmm* ]]; then
        # 1) Stop ksamplingd first while htmm_mode=2 (fast 2ms exit, stops lru_lock/cooling churn)
        # 2) Stop kmigraterd before setting htmm_mode=0 (avoids promote_node() HTMM_NO_MIG uninitialized-tmp bug)
        stop_memtis_ksamplingd
        reset_memtis_cgroup
        [ -f /sys/kernel/mm/htmm/htmm_mode ] && echo 0 > /sys/kernel/mm/htmm/htmm_mode 2>/dev/null || true
    elif [[ "${KERNEL_VER_LC}" == *pact* ]]; then
        echo false > /sys/kernel/mm/numa/demotion_enabled 2>/dev/null || true
    elif [[ "${KERNEL_VER_LC}" != *hybridtier* ]]; then
        sysctl -w kernel.numa_balancing=0 >/dev/null 2>&1 || true
    fi
}

# ------------------------------------------------------------------------------
# Baseline Autotie: Wrap workload command with stack limit & preload environment
# ------------------------------------------------------------------------------
autotie_wrap() {
    shift
    local prefix=""
    command -v prlimit >/dev/null 2>&1 && prefix="prlimit --stack=unlimited -- "
    if [[ "${KERNEL_VER_LC}" == *hybridtier* ]]; then
        local hybrid_hook="$(get_hybridtier_hook)"
        if [ -f "${hybrid_hook}" ]; then
            echo "${prefix}env LD_PRELOAD=\"${hybrid_hook}\${LD_PRELOAD:+:\$LD_PRELOAD}\" TARGET_EXE_NAME=\"${TARGET_EXE_NAME}\" $*"
            return 0
        fi
    fi
    echo "${prefix}$*"
}

# ------------------------------------------------------------------------------
# Clean up kernel tiering state and unload baseline modules
# ------------------------------------------------------------------------------
cleanup_kernel() {
    log_echo "[*] Cleaning up kernel tiering state and modules..."

    echo "madvise" > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
    echo "madvise" > /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null || true
    sync
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true

    killall tier-prefetch-mon 2>/dev/null || true
    rmmod colloid-mon 2>/dev/null || true
    rmmod kswapdrst 2>/dev/null || true
    sleep 1 # wait for all cleanup to complete. Ensure the synchronization.

    log_echo "[+] Kernel tiering state cleaned up."
}

# ------------------------------------------------------------------------------
# Help / Usage Banner
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
Usage: sudo $0 [--cleanup | --status | --autotie-start | --autotie-stop | --wrap-cmd <cmd> | --help]
  (No arguments)  : Configure kernel tiering, baseline daemons, prefetch sysfs, and THP
  --autotie-start : Start baseline autotie background watcher / cgroup attachment
  --autotie-stop  : Stop baseline autotie daemons and cleanup
  --wrap-cmd <cmd>: Wrap workload command with required preload environment (HybridTier)
  --cleanup, -c   : Reset kernel tiering state (cgroup/THP) and unload tiering modules
  --status,  -s   : Show current kernel tiering and prefetch parameters
EOF
}

# Handle read-only commands before root elevation
case "${1:-}" in
    -h|--help)   show_help; exit 0 ;;
    -s|--status) show_status; exit 0 ;;
    --wrap-cmd)  autotie_wrap "$@"; exit 0 ;;
esac

# ------------------------------------------------------------------------------
# Root Privilege Elevation (write/configure commands require root; status/help do not)
# ------------------------------------------------------------------------------
if [ "$EUID" -ne 0 ]; then
    echo "[!] Kernel setup requires root privileges. Elevating via sudo..."
    exec sudo env PATH="$PATH" ROOT_DIR="$ROOT_DIR" THP_MODE="${THP_MODE}" \
        PREFETCH_ENABLED="${PREFETCH_ENABLED}" PREFETCH_NAIVE="${PREFETCH_NAIVE}" \
        PREFETCH_ADAPTIVE="${PREFETCH_ADAPTIVE}" PREFETCH_HINT="${PREFETCH_HINT}" \
        PREFETCH_PROMOTE_DISTANCE="${PREFETCH_PROMOTE_DISTANCE}" \
        PREFETCH_DEMOTE_DISTANCE="${PREFETCH_DEMOTE_DISTANCE}" \
        PREFETCH_MIN_DISTANCE="${PREFETCH_MIN_DISTANCE}" \
        PREFETCH_MAX_DISTANCE="${PREFETCH_MAX_DISTANCE}" \
        TARGET_EXE_NAME="${TARGET_EXE_NAME}" \
        TARGET_DIR="${TARGET_DIR:-}" FILENAME_SUFFIX="${FILENAME_SUFFIX:-}" \
        REGRESS_LOG_FILE="${REGRESS_LOG_FILE:-}" "$0" "$@"
fi

# ------------------------------------------------------------------------------
# Main Dispatcher
# ------------------------------------------------------------------------------
case "${1:-}" in
    --cleanup|-c|--restore|-r) cleanup_kernel ;;
    --autotie-start)           autotie_start ;;
    --autotie-stop)            autotie_stop ;;
    "")                        configure_kernel ;;
    *)                         echo "Error: Unknown option '$1'" >&2; show_help >&2; exit 1 ;;
esac
