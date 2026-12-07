#!/bin/bash
# ==============================================================================
# Automated Multi-Kernel & Multi-Ratio Regression Orchestrator
# Location: ~/thienle/LowTier/regression/run_auto_regression.sh
# ==============================================================================
# Description:
#   Reads kernels, tier ratios, and benchmarks from regression_list.
#   For each (Kernel, Benchmark, Ratio), fast-tier capacity is dynamically
#   calculated from the workload RSS, set via memmap in GRUB, and rebooted.
#   Post-reboot, executes the targeted benchmark directly.
#
# Usage:
#   sudo ./run_auto_regression.sh [start | resume | status | stop | reset]
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
REGRESSION_LIST="${REGRESSION_LIST:-${SCRIPT_DIR}/regression_list}"
STATE_FILE="${SCRIPT_DIR}/.regression_state"
SERVICE_NAME="lowtier-regression.service"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}"
LOG_FILE="${SCRIPT_DIR}/auto_regression_orchestrator.log"
RERUN_LOG_FILE="${SCRIPT_DIR}/failed_reruns.sh"
RUN_WORKLOADS="${ROOT_DIR}/workloads/scripts/run_workloads.sh"
SETUP_WORKLOADS="${ROOT_DIR}/workloads/scripts/setup_workloads.sh"
SETUP_MACHINE="${ROOT_DIR}/workloads/scripts/setup_machine.sh"
MANAGE_KERNELS="${ROOT_DIR}/baselines/scripts/manage_kernels.sh"

source "${ROOT_DIR}/workloads/scripts/common.sh"

# Guard root check when script is executed directly vs sourced
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    ACTION="${1:-start}"
    if [[ "$ACTION" != "status" && "$ACTION" != "-h" && "$ACTION" != "--help" && "$ACTION" != "help" ]]; then
        if [ "$EUID" -ne 0 ]; then
            echo -e "${YELLOW}Notice: Root privileges are required to manage GRUB, reboots, and services.${NC}"
            exec sudo env PATH="$PATH" ROOT_DIR="$ROOT_DIR" bash "$0" "$@"
        fi
    fi
fi

# ------------------------------------------------------------------------------
# Log message with timestamp to stdout and orchestrator log file
# ------------------------------------------------------------------------------
log() {
    local timestamp="[$(date '+%Y-%m-%d %H:%M:%S')]"
    local raw_msg="$1"
    echo -e "${timestamp} ${raw_msg}"
    local clean_msg
    clean_msg=$(printf '%b' "${raw_msg}" | sed -E 's/\x1B\[[0-9;]*[a-zA-Z]//g')
    echo "${timestamp} ${clean_msg}" >> "$LOG_FILE"
}

# ------------------------------------------------------------------------------
# Ensure all logical CPU cores are brought online
# ------------------------------------------------------------------------------
ensure_cpus_online() {
    for cpu in /sys/devices/system/cpu/cpu[0-9]*/online; do
        [ -f "$cpu" ] && echo 1 > "$cpu" 2>/dev/null || true
    done
}

restore_machine() {
    bash "$SETUP_MACHINE" --restore 2>/dev/null || ensure_cpus_online
}

# ------------------------------------------------------------------------------
# Configure kernel sysctls to auto-reboot on Oops, soft lockup, or hard lockup
# ------------------------------------------------------------------------------
enable_hang_auto_reboot() {
    local kv
    for kv in \
        "kernel.panic=5" \
        "kernel.panic_on_oops=1" \
        "kernel.softlockup_panic=0" \
        "kernel.hardlockup_panic=1" \
        "kernel.hung_task_panic=1" \
        "kernel.hung_task_timeout_secs=600" \
        "kernel.nmi_watchdog=1" \
        "kernel.watchdog_thresh=60"; do
        sysctl -w "$kv" >/dev/null 2>&1 || true
    done
}

# ------------------------------------------------------------------------------
# Check if kernel name contains MACE (or legacy prefetch) support
# ------------------------------------------------------------------------------
is_prefetch_kernel() {
    [[ "${1,,}" =~ (mace|prefetch) ]]
}

# ------------------------------------------------------------------------------
# Resolve required memmap boot parameter for benchmark and tier ratio
# ------------------------------------------------------------------------------
resolve_memmap() {
    local bench="$1" ratio="${2:-1:1}"
    bash "$MANAGE_KERNELS" resolve_memmap "$bench" "$ratio"
}

# ------------------------------------------------------------------------------
# Resolve kernel metadata ("kdir|kernel_release|display_name") from manage_kernels.sh
# ------------------------------------------------------------------------------
get_kernel_meta() {
    bash "$MANAGE_KERNELS" get_kernel_meta "$1"
}

# ------------------------------------------------------------------------------
# Check if compiled kernel binary exists in baseline source tree
# ------------------------------------------------------------------------------
is_kernel_ready() {
    local target="$1" kdir krelease name
    [ "$target" == "generic" ] && return 0

    IFS='|' read -r kdir krelease name <<< "$(get_kernel_meta "$target")"
    [ -n "$kdir" ] && [ -d "$kdir" ] || return 1
    ([ -f "$kdir/arch/x86/boot/bzImage" ] || [ -f "$kdir/vmlinux" ]) || return 1

    # Verify the compiled binary in the source tree actually matches target
    if [ -f "$kdir/.config" ]; then
        local krel
        krel=$(make -s -C "$kdir" kernelrelease 2>/dev/null || true)
        [ -n "$krel" ] && [ "$krel" == "$krelease" ]
        return
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Check if current running kernel matches target kernel alias
# ------------------------------------------------------------------------------
is_kernel_running() {
    local target="$1" kdir krelease name
    if [ "$target" == "generic" ]; then
        [[ "$(uname -r)" == *generic* ]]
        return
    fi
    IFS='|' read -r kdir krelease name <<< "$(get_kernel_meta "$target")"
    [ -n "$krelease" ] && [ "$(uname -r)" == "$krelease" ]
}

# ------------------------------------------------------------------------------
# Check if kernel image is installed in /boot
# ------------------------------------------------------------------------------
is_kernel_installed() {
    local target="$1" kdir krelease name
    if [ "$target" == "generic" ]; then
        compgen -G "/boot/vmlinuz-*-generic" >/dev/null
        return
    fi
    IFS='|' read -r kdir krelease name <<< "$(get_kernel_meta "$target")"
    [ -n "$krelease" ] && [ -f "/boot/vmlinuz-${krelease}" ]
}

# ------------------------------------------------------------------------------
# Verify both target kernel and required memmap are currently active
# ------------------------------------------------------------------------------
is_target_and_memmap_running() {
    local target_kernel="$1" target_memmap="$2"
    is_kernel_running "$target_kernel" || return 1
    if [ -n "$target_memmap" ] && ! tr ' ' '\n' < /proc/cmdline | grep -qxF -- "$target_memmap"; then
        return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Install systemd service for automated regression resume on reboot
# ------------------------------------------------------------------------------
install_service() {
    log "${CYAN}Installing systemd autostart service: ${SERVICE_FILE}...${NC}"
    cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=LowTier Automated Multi-Kernel Regression Service
After=multi-user.target network.target

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=infinity
TimeoutSec=infinity
Environment="PATH=${PATH}"
Environment="ROOT_DIR=${ROOT_DIR}"
ExecStart=/bin/bash ${SCRIPT_DIR}/run_auto_regression.sh resume
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || true
}

# ------------------------------------------------------------------------------
# Disable and remove autostart systemd service
# ------------------------------------------------------------------------------
remove_service() {
    if [ -f "$SERVICE_FILE" ]; then
        log "${CYAN}Disabling and removing systemd autostart service...${NC}"
        systemctl disable "${SERVICE_NAME}" >/dev/null 2>&1 || true
        rm -f "$SERVICE_FILE"
        systemctl daemon-reload
    fi
}

# ------------------------------------------------------------------------------
# Parse regression_list and construct the execution target matrix
# ------------------------------------------------------------------------------
load_targets() {
    [ ! -f "$REGRESSION_LIST" ] && { echo -e "${RED}Error: regression_list not found at ${REGRESSION_LIST}${NC}"; exit 1; }
    [ ! -s "$REGRESSION_LIST" ] && { echo -e "${RED}Error: regression_list at ${REGRESSION_LIST} is empty${NC}"; exit 1; }

    TIER_RATIOS=()
    BENCHMARKS=()
    KERNELS=()
    PREFETCH_DISTANCES=()
    PREFETCH_BOUNDS=()
    PREFETCH_ADAPTIVE_MODES=()
    PREFETCH_HINTS=()
    PREFETCH_NAIVE_MODES=()
    THP_MODES=()
    local env_reboot_every="${REBOOT_EVERY_STEPS:-}"
    # shellcheck source=/dev/null
    source "$REGRESSION_LIST"
    REBOOT_EVERY_STEPS="${env_reboot_every:-${REBOOT_EVERY_STEPS:-18}}"
    read -ra TIER_RATIOS <<< "${TIER_RATIOS[*]:-}"
    read -ra BENCHMARKS <<< "${BENCHMARKS[*]:-}"
    read -ra KERNELS <<< "${KERNELS[*]:-}"
    read -ra PREFETCH_DISTANCES <<< "${PREFETCH_DISTANCES[*]:-}"
    read -ra PREFETCH_BOUNDS <<< "${PREFETCH_BOUNDS[*]:-}"
    read -ra PREFETCH_ADAPTIVE_MODES <<< "${PREFETCH_ADAPTIVE_MODES[*]:-}"
    read -ra PREFETCH_HINTS <<< "${PREFETCH_HINTS[*]:-}"
    read -ra PREFETCH_NAIVE_MODES <<< "${PREFETCH_NAIVE_MODES[*]:-}"
    read -ra THP_MODES <<< "${THP_MODES[*]:-}"

    [ ${#KERNELS[@]} -eq 0 ] && { echo -e "${RED}Error: No target kernels specified in ${REGRESSION_LIST}${NC}"; exit 1; }
    [ ${#BENCHMARKS[@]} -eq 0 ] && { echo -e "${RED}Error: No benchmarks specified in ${REGRESSION_LIST}${NC}"; exit 1; }
    [ ${#TIER_RATIOS[@]} -eq 0 ] && { echo -e "${RED}Error: No tier ratios specified in ${REGRESSION_LIST}${NC}"; exit 1; }

    [ ${#PREFETCH_ADAPTIVE_MODES[@]} -eq 0 ] && PREFETCH_ADAPTIVE_MODES=(1)
    [ ${#PREFETCH_HINTS[@]} -eq 0 ] && PREFETCH_HINTS=(0)
    [ ${#PREFETCH_NAIVE_MODES[@]} -eq 0 ] && PREFETCH_NAIVE_MODES=(0)
    [ ${#THP_MODES[@]} -eq 0 ] && THP_MODES=(madvise)

    # Pre-build prefetch evaluation configurations: "adaptive_mode|distance|bounds|hint|naive"
    local prefetch_configs=()
    for naive in "${PREFETCH_NAIVE_MODES[@]}"; do
        for h in "${PREFETCH_HINTS[@]}"; do
            for a in "${PREFETCH_ADAPTIVE_MODES[@]}"; do
                if [ "$a" == "1" ]; then
                    # Adaptive mode: evaluates dynamically adjusted lookahead within bounds
                    if [ ${#PREFETCH_BOUNDS[@]} -gt 0 ]; then
                        for bound in "${PREFETCH_BOUNDS[@]}"; do
                            prefetch_configs+=("1||${bound}|${h}|${naive}")
                        done
                    else
                        prefetch_configs+=("1|||${h}|${naive}")
                    fi
                elif [ "$a" == "0" ]; then
                    # Static mode: evaluates fixed lookahead distances (clamp bounds do not apply)
                    if [ ${#PREFETCH_DISTANCES[@]} -gt 0 ]; then
                        for d in "${PREFETCH_DISTANCES[@]}"; do
                            prefetch_configs+=("0|${d}||${h}|${naive}")
                        done
                    else
                        prefetch_configs+=("0|p5_d2||${h}|${naive}")
                    fi
                fi
            done
        done
    done

    # Execution matrix: Kernel -> Ratio -> Benchmark -> THP -> PrefetchConfig
    # Grouping benchmarks under the same (Kernel, Ratio) lets workloads sharing the
    # same memmap (e.g. pr/bfs/bc/cc on kron.sg) stay on one boot without rebooting.
    TARGET_ITEMS=()
    for k in "${KERNELS[@]}"; do
        local configs=()
        if is_prefetch_kernel "$k"; then
            configs=("${prefetch_configs[@]}")
        else
            configs=("||||")
        fi

        for r in "${TIER_RATIOS[@]}"; do
            for b in "${BENCHMARKS[@]}"; do
                for thp in "${THP_MODES[@]}"; do
                    for cfg in "${configs[@]}"; do
                        IFS='|' read -r a d bound h naive <<< "$cfg"
                        TARGET_ITEMS+=("${k}|${b}|${r}|${d}|${a}|${bound}|${thp}|${h}|${naive}")
                    done
                done
            done
        done
    done
}

# ------------------------------------------------------------------------------
# Print summary of regression configuration and parameter sweeps
# ------------------------------------------------------------------------------
print_regression_config() {
    echo -e " Configured Kernels : ${KERNELS[*]}"
    echo -e " Benchmarks         : ${BENCHMARKS[*]}"
    echo -e " Tier Ratios        : ${TIER_RATIOS[*]}"
    echo -e " THP Modes          : ${THP_MODES[*]}"
    if [ "${REBOOT_EVERY_STEPS:-0}" -gt 0 ] 2>/dev/null; then
        echo -e " Periodic Reboot    : every ${REBOOT_EVERY_STEPS} steps"
    fi

    local has_prefetch=0
    for k in "${KERNELS[@]}"; do
        is_prefetch_kernel "$k" && { has_prefetch=1; break; }
    done

    if [ "$has_prefetch" == "1" ]; then
        echo -e " Prefetch Engines   : ${PREFETCH_NAIVE_MODES[*]} (0=Deep-tune, 1=Naive)"
        echo -e " Prefetch Hints     : ${PREFETCH_HINTS[*]} (0=NTA, 1=L3, 2=L2, 3=L1)"
        echo -e " Prefetch Modes     : ${PREFETCH_ADAPTIVE_MODES[*]} (for *-MACE: 0=Static, 1=Adaptive)"
        if [[ " ${PREFETCH_ADAPTIVE_MODES[*]} " =~ [[:space:]]0[[:space:]] ]]; then
            if [ ${#PREFETCH_DISTANCES[@]} -gt 0 ]; then
                echo -e " Prefetch Distances : ${PREFETCH_DISTANCES[*]} (for Static mode)"
            else
                echo -e " Prefetch Distances : Default static range"
            fi
        fi
        if [ ${#PREFETCH_BOUNDS[@]} -gt 0 ]; then
            echo -e " Prefetch Bounds    : ${PREFETCH_BOUNDS[*]} (min:max clamp)"
        fi
    fi
}

# ------------------------------------------------------------------------------
# Immediate SysRq reboot (bypasses systemd/RCU teardown when a kthread is stuck)
# ------------------------------------------------------------------------------
force_sysrq_reboot() {
    timeout 5 sync 2>/dev/null || true
    echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true
    echo s > /proc/sysrq-trigger 2>/dev/null || true
    sleep 1
    echo u > /proc/sysrq-trigger 2>/dev/null || true
    sleep 1
    echo b > /proc/sysrq-trigger 2>/dev/null || reboot -f
}

# ------------------------------------------------------------------------------
# Update GRUB default boot entry to target kernel and trigger system reboot
# ------------------------------------------------------------------------------
switch_kernel_and_reboot() {
    local target_kernel="$1" target_memmap="$2"
    log "${BLUE}================================================================================${NC}"
    log "${BLUE} Switching to: '${target_kernel}' with ${target_memmap} ${NC}"
    log "${BLUE}================================================================================${NC}"

    if is_kernel_installed "$target_kernel"; then
        log "${GREEN}[*] Kernel '${target_kernel}' found in /boot. Updating GRUB default...${NC}"
        bash "$MANAGE_KERNELS" "$target_kernel" update_grub --memmap "$target_memmap" --reboot
    elif is_kernel_ready "$target_kernel"; then
        log "${YELLOW}[!] Kernel '${target_kernel}' built in tree but not installed in /boot. Installing and updating GRUB...${NC}"
        bash "$MANAGE_KERNELS" "$target_kernel" install --memmap "$target_memmap" --reboot
    else
        log "${YELLOW}[!] Source/binary for '${target_kernel}' not built. Compiling and installing...${NC}"
        ensure_cpus_online
        bash "$MANAGE_KERNELS" "$target_kernel" build --memmap "$target_memmap" --reboot
    fi

    # Fallback reboot in case manage_kernels.sh returned without rebooting
    sleep 2
    log "${YELLOW}[*] Triggering system reboot...${NC}"
    systemctl reboot -i || reboot
}

# ------------------------------------------------------------------------------
# Parse shorthand distance/bound tokens (e.g. p5_d2, 5:2, min0_max6, 0:6, or
# plain integers) into numeric PREFETCH_* values for run_workloads.sh
# ------------------------------------------------------------------------------
parse_prefetch_params() {
    local dist="${1:-}" bound="${2:-}" hint="${3:-0}"
    PREFETCH_P_PROM=""
    PREFETCH_P_DEM=""
    PREFETCH_P_MIN=""
    PREFETCH_P_MAX=""
    PREFETCH_P_HINT="${hint}"

    if [ -n "${dist}" ]; then
        if [[ "${dist}" =~ ^p([0-9]+)_d([0-9]+)(_h([0-9]+)|_hint([0-9]+))?$ || "${dist}" =~ ^([0-9]+):([0-9]+)$ ]]; then
            PREFETCH_P_PROM="${BASH_REMATCH[1]}"
            PREFETCH_P_DEM="${BASH_REMATCH[2]}"
            [ -n "${BASH_REMATCH[4]:-}" ] && PREFETCH_P_HINT="${BASH_REMATCH[4]}"
            [ -n "${BASH_REMATCH[5]:-}" ] && PREFETCH_P_HINT="${BASH_REMATCH[5]}"
        elif [[ "${dist}" =~ ^[0-9]+$ ]]; then
            PREFETCH_P_PROM="${dist}"
            PREFETCH_P_DEM="${dist}"
        else
            log "${RED}[ERROR] Invalid PREFETCH_DISTANCES entry: '${dist}' (expected p<prom>_d<dem>, <prom>:<dem>, or integer)${NC}" >&2
            return 1
        fi
    fi

    if [ -n "${bound}" ]; then
        if [[ "${bound}" =~ ^min([0-9]+)_max([0-9]+)$ || "${bound}" =~ ^([0-9]+):([0-9]+)$ ]]; then
            PREFETCH_P_MIN="${BASH_REMATCH[1]}"
            PREFETCH_P_MAX="${BASH_REMATCH[2]}"
        elif [[ "${bound}" =~ ^[0-9]+$ ]]; then
            PREFETCH_P_MIN="1"
            PREFETCH_P_MAX="${bound}"
        else
            log "${RED}[ERROR] Invalid PREFETCH_BOUNDS entry: '${bound}' (expected min<min>_max<max>, <min>:<max>, or integer)${NC}" >&2
            return 1
        fi
    fi
}

# ------------------------------------------------------------------------------
# Record skipped/failed benchmark command into an executable rerun script
# ------------------------------------------------------------------------------
record_failed_rerun() {
    local reason="$1" step_idx="$2" total="$3" kernel="$4" memmap="$5" bench="$6" ratio="${7:-}" dist="${8:-}" adaptive="${9:-}" bound="${10:-}" thp="${11:-}" hint="${12:-0}" naive="${13:-0}"
    local ts="[$(date '+%Y-%m-%d %H:%M:%S')]"

    if [ ! -f "$RERUN_LOG_FILE" ]; then
        {
            echo "#!/bin/bash"
            echo "# Auto-generated list of skipped/failed regression commands to rerun"
            echo ""
        } > "$RERUN_LOG_FILE"
        chmod +x "$RERUN_LOG_FILE"
    fi

    local env_vars="TIER_RATIO='${ratio}' THP_MODE='${thp}'"
    if is_prefetch_kernel "$kernel"; then
        parse_prefetch_params "${dist}" "${bound}" "${hint}"
        [ -n "${PREFETCH_P_PROM}" ] && env_vars+=" PREFETCH_PROMOTE_DISTANCE='${PREFETCH_P_PROM}'"
        [ -n "${PREFETCH_P_DEM}" ]  && env_vars+=" PREFETCH_DEMOTE_DISTANCE='${PREFETCH_P_DEM}'"
        [ -n "${PREFETCH_P_MIN}" ]  && env_vars+=" PREFETCH_MIN_DISTANCE='${PREFETCH_P_MIN}'"
        [ -n "${PREFETCH_P_MAX}" ]  && env_vars+=" PREFETCH_MAX_DISTANCE='${PREFETCH_P_MAX}'"
        env_vars+=" PREFETCH_ADAPTIVE='${adaptive}' PREFETCH_HINT='${PREFETCH_P_HINT}' PREFETCH_NAIVE='${naive}'"
    fi

    {
        echo "# ${ts} Step $((step_idx + 1))/${total} | Reason: ${reason} | Kernel: ${kernel} | Memmap: ${memmap}"
        echo "# Boot cmd: sudo bash '${MANAGE_KERNELS}' '${kernel}' update_grub --memmap '${memmap}' --reboot"
        echo "sudo ${env_vars} bash '${RUN_WORKLOADS}' '${bench}'"
        echo ""
    } >> "$RERUN_LOG_FILE"
    sync
    log "${YELLOW}[!] Logged rerun command to ${RERUN_LOG_FILE}${NC}"
}

# ------------------------------------------------------------------------------
# Execute workload with inline prefetch, ratio, and THP environment options
# ------------------------------------------------------------------------------
run_target_benchmark() {
    local bench="$1" ratio="${2:-}" dist="${3:-}" adaptive="${4:-}" bound="${5:-}" thp="${6:-}" hint="${7:-0}" naive="${8:-0}" extra_flag="${9:-}"

    parse_prefetch_params "${dist}" "${bound}" "${hint}" || return 1

    KEEP_MACHINE_CONFIG=1 \
    TIER_RATIO="${ratio}" \
    THP_MODE="${thp}" \
    PREFETCH_PROMOTE_DISTANCE="${PREFETCH_P_PROM}" \
    PREFETCH_DEMOTE_DISTANCE="${PREFETCH_P_DEM}" \
    PREFETCH_MIN_DISTANCE="${PREFETCH_P_MIN}" \
    PREFETCH_MAX_DISTANCE="${PREFETCH_P_MAX}" \
    PREFETCH_ADAPTIVE="${adaptive}" \
    PREFETCH_HINT="${PREFETCH_P_HINT}" \
    PREFETCH_NAIVE="${naive}" \
    bash "$RUN_WORKLOADS" ${extra_flag:+"$extra_flag"} "$bench"
}

# ------------------------------------------------------------------------------
# Safely load regression state without shell-expanding values (e.g. memmap=252G$6G)
# ------------------------------------------------------------------------------
load_state() {
    [ -f "$STATE_FILE" ] || return 1
    local k v
    while IFS='=' read -r k v || [ -n "$k" ]; do
        [[ -z "$k" || "$k" == \#* ]] && continue
        # Strip optional surrounding single or double quotes
        v="${v#\'}" ; v="${v%\'}"
        v="${v#\"}" ; v="${v%\"}"
        printf -v "$k" '%s' "$v"
    done < "$STATE_FILE"
}

# ------------------------------------------------------------------------------
# Format prefetch & THP tags for step logs and status display
# ------------------------------------------------------------------------------
format_step_tags() {
    local kernel="$1" dist="$2" adaptive="$3" bound="$4" thp="$5" hint="$6" naive="$7" sep="${8:- | }" kv="${9:-: }"
    local out=""
    if is_prefetch_kernel "$kernel"; then
        [ "$naive" == "1" ] && out+="${sep}Engine${kv}Naive"
        [ "$naive" == "0" ] && out+="${sep}Engine${kv}Deep-tune"
        [ -n "$hint" ] && out+="${sep}Hint${kv}${hint}"
        [ "$adaptive" == "1" ] && out+="${sep}Mode${kv}Adaptive"
        [ "$adaptive" == "0" ] && out+="${sep}Mode${kv}Static"
        [ -n "$dist" ] && out+="${sep}Distance${kv}${dist}"
        [ -n "$bound" ] && out+="${sep}Bounds${kv}${bound}"
    fi
    [ -n "$thp" ] && out+="${sep}THP${kv}${thp}"
    echo "$out"
}

# ------------------------------------------------------------------------------
# Persist regression execution state to disk
# ------------------------------------------------------------------------------
save_state() {
    local idx="$1" last_exec="${2:-}" exec_attempts="${3:-0}" reboot_kernel="${4:-}" reboot_memmap="${5:-}" reboot_attempts="${6:-}"
    {
        printf "CURRENT_INDEX=%s\nSTARTED_TIME=%s\n" "$idx" "${STARTED_TIME:-$(date +%s)}"
        if [ -n "$reboot_kernel" ]; then
            printf "LAST_REBOOT_KERNEL=%s\nLAST_REBOOT_MEMMAP='%s'\nREBOOT_ATTEMPTS=%s\n" \
                "$reboot_kernel" "$reboot_memmap" "${reboot_attempts:-1}"
        else
            printf "LAST_EXEC_INDEX=%s\nEXEC_ATTEMPTS=%s\n" "$last_exec" "$exec_attempts"
        fi
    } > "$STATE_FILE"
    timeout 5 sync 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# Iterate through regression matrix, manage reboots, and execute benchmarks
# ------------------------------------------------------------------------------
execute_step() {
    load_targets
    [ ! -f "$STATE_FILE" ] && { log "${RED}No active regression state found. Exiting.${NC}"; exit 0; }
    enable_hang_auto_reboot

    load_state
    local total="${#TARGET_ITEMS[@]}"
    local start_idx="${CURRENT_INDEX:-0}"
    local steps_run_this_boot=0
    local bench_pid=""
    trap 'trap - INT TERM; [ -n "${bench_pid:-}" ] && kill "${bench_pid}" 2>/dev/null || true; restore_machine; exit 130' INT TERM

    for ((idx = start_idx; idx < total; idx++)); do
        IFS='|' read -r CURRENT_KERNEL CURRENT_BENCHMARK CURRENT_RATIO CURRENT_DIST CURRENT_ADAPTIVE CURRENT_BOUND CURRENT_THP CURRENT_HINT CURRENT_NAIVE <<< "${TARGET_ITEMS[$idx]}"
        CURRENT_THP="${CURRENT_THP:-}"
        CURRENT_HINT="${CURRENT_HINT:-0}"
        CURRENT_NAIVE="${CURRENT_NAIVE:-0}"
        CURRENT_MEMMAP=$(resolve_memmap "$CURRENT_BENCHMARK" "$CURRENT_RATIO")

        # Force immediate SysRq reboot if a wedged kernel daemon (e.g. Memtis kmigraterd0)
        # requested a reset: do this BEFORE update-grub / systemd reboot because a spinning
        # kthread stalls RCU grace periods and deadlocks graceful shutdown or unmount.
        if [ -f /run/lowtier_need_reboot ]; then
            rm -f /run/lowtier_need_reboot
            log "${YELLOW}[!] Kernel daemon reset requested (/run/lowtier_need_reboot). Forcing immediate SysRq reboot...${NC}"
            save_state "$idx" "${LAST_EXEC_INDEX:-}" "${EXEC_ATTEMPTS:-0}"
            trap - INT TERM
            force_sysrq_reboot
            return 0
        fi

        # If current running system doesn't match required kernel and memmap, configure & reboot
        if ! is_target_and_memmap_running "$CURRENT_KERNEL" "$CURRENT_MEMMAP"; then
            local last_k="${LAST_REBOOT_KERNEL:-}" last_m="${LAST_REBOOT_MEMMAP:-}" attempts="${REBOOT_ATTEMPTS:-0}"
            [ "$last_k" == "$CURRENT_KERNEL" ] && [ "$last_m" == "$CURRENT_MEMMAP" ] && attempts=$((attempts + 1)) || attempts=1

            if [ "$attempts" -ge 4 ]; then
                log "${RED}[ERROR] System failed to switch to '${CURRENT_KERNEL}' with ${CURRENT_MEMMAP} after 3 reboot attempts.${NC}"
                log "${RED}[ERROR] Aborting automated regression to prevent an infinite reboot loop / hang.${NC}"
                remove_service
                exit 1
            fi

            # Record reboot attempt in state file (single-quote memmap to prevent '$' expansion)
            save_state "$idx" "" 0 "$CURRENT_KERNEL" "$CURRENT_MEMMAP" "$attempts"

            log "${YELLOW}[!] Current system does not match target '${CURRENT_KERNEL}' or ${CURRENT_MEMMAP} (Attempt ${attempts}/3).${NC}"
            trap - INT TERM
            switch_kernel_and_reboot "$CURRENT_KERNEL" "$CURRENT_MEMMAP"
            return 0
        fi

        # Successfully running target kernel and memmap; reset reboot attempts
        LAST_REBOOT_KERNEL=""
        LAST_REBOOT_MEMMAP=""
        REBOOT_ATTEMPTS=0

        # Reboot cleanly before next step on periodic step limit or Node 0 unreclaimable drift
        # after a prior benchmark in this boot (never on a fresh boot)
        local reboot_reason=""
        if [ "${steps_run_this_boot}" -gt 0 ]; then
            local reboot_every="${REBOOT_EVERY_STEPS:-18}"
            if [ "${reboot_every}" -gt 0 ] && [ "${steps_run_this_boot}" -ge "${reboot_every}" ]; then
                reboot_reason="Periodic reboot reached (${steps_run_this_boot}/${reboot_every} steps completed in this boot). Rebooting for clean Node 0 headroom..."
            elif [ -f /sys/devices/system/node/node0/meminfo ]; then
                local n0_unreclaim_kb drift_limit_kb="${NODE0_DRIFT_LIMIT_KB:-1945600}" # 1,900 MiB
                n0_unreclaim_kb=$(awk '
                    $3 == "MemTotal:"     { t = $4 }
                    $3 == "MemFree:"      { f = $4 }
                    $3 == "FilePages:"    { fp = $4 }
                    $3 == "SReclaimable:" { sr = $4 }
                    END { u = t - f - fp - sr; print (t > 0 && u > 0) ? u : 0 }
                ' /sys/devices/system/node/node0/meminfo 2>/dev/null || echo 0)
                if [ "${n0_unreclaim_kb}" -gt "${drift_limit_kb}" ]; then
                    reboot_reason="Node 0 memory drift detected ($(( n0_unreclaim_kb / 1024 )) MiB unreclaimable > $(( drift_limit_kb / 1024 )) MiB). Rebooting for clean headroom..."
                fi
            fi
        fi
        if [ -n "${reboot_reason}" ]; then
            log "${YELLOW}[!] ${reboot_reason}${NC}"
            save_state "$idx" "${LAST_EXEC_INDEX:-}" "${EXEC_ATTEMPTS:-0}"
            trap - INT TERM
            sleep 2 && (systemctl reboot -i || reboot)
            return 0
        fi

        # Crash-loop skip guard: track mid-benchmark panics/reboots per step
        local max_exec_attempts="${MAX_EXEC_ATTEMPTS:-3}"
        local last_exec_idx="${LAST_EXEC_INDEX:-}"
        local exec_attempts="${EXEC_ATTEMPTS:-0}"

        # If a prior attempt already wrote a completed log before a teardown panic/reboot,
        # preserve it and advance instead of overwriting/retrying it.
        if [ "${last_exec_idx}" == "${idx}" ]; then
            local prev_log
            prev_log=$(run_target_benchmark "$CURRENT_BENCHMARK" "$CURRENT_RATIO" "$CURRENT_DIST" "$CURRENT_ADAPTIVE" "${CURRENT_BOUND:-}" "${CURRENT_THP:-}" "${CURRENT_HINT}" "${CURRENT_NAIVE}" --get-log-path 2>/dev/null || true)
            if [ -n "${prev_log}" ] && [ -f "${prev_log}" ] && \
               [ "$(stat -c %Y "${prev_log}" 2>/dev/null || echo 0)" -ge "${STARTED_TIME:-0}" ] && \
               grep -qF "[+] Workload completed (status=0)." "${prev_log}" 2>/dev/null; then
                log "${GREEN}[+] Step $((idx + 1))/${total} already completed before teardown reboot (${prev_log}); advancing.${NC}"
                CURRENT_INDEX=$((idx + 1))
                LAST_EXEC_INDEX=""
                EXEC_ATTEMPTS=0
                save_state "${CURRENT_INDEX}" "" 0
                continue
            fi
            exec_attempts=$((exec_attempts + 1))
        else
            exec_attempts=1
        fi

        if [ "${exec_attempts}" -gt "${max_exec_attempts}" ]; then
            log "${RED}[ERROR] Step $((idx + 1))/${total} (${CURRENT_KERNEL} | ${CURRENT_BENCHMARK} | ${CURRENT_RATIO}${CURRENT_THP:+ | THP: ${CURRENT_THP}}) crashed/rebooted ${max_exec_attempts} times.${NC}"
            log "${YELLOW}[!] Skipping unstable step $((idx + 1))/${total} to prevent an infinite crash-reboot loop.${NC}"
            record_failed_rerun "crashed/rebooted ${max_exec_attempts} times" "$idx" "$total" "$CURRENT_KERNEL" "$CURRENT_MEMMAP" "$CURRENT_BENCHMARK" "$CURRENT_RATIO" "$CURRENT_DIST" "$CURRENT_ADAPTIVE" "${CURRENT_BOUND:-}" "${CURRENT_THP:-}" "${CURRENT_HINT}" "${CURRENT_NAIVE}"
            CURRENT_INDEX=$((idx + 1))
            LAST_EXEC_INDEX=""
            EXEC_ATTEMPTS=0
            save_state "${CURRENT_INDEX}" "" 0
            continue
        fi

        # Persist current step attempt BEFORE launching workload so it survives a kernel panic/reboot
        LAST_EXEC_INDEX="${idx}"
        EXEC_ATTEMPTS="${exec_attempts}"
        save_state "${idx}" "${LAST_EXEC_INDEX}" "${EXEC_ATTEMPTS}"

        # Build informative logging tag for prefetch and THP parameters
        local dist_tag
        dist_tag="$(format_step_tags "$CURRENT_KERNEL" "$CURRENT_DIST" "$CURRENT_ADAPTIVE" "${CURRENT_BOUND:-}" "$CURRENT_THP" "$CURRENT_HINT" "$CURRENT_NAIVE")"

        log "${CYAN}================================================================================${NC}"
        log "${CYAN} [Step $((idx + 1))/${total}] Kernel: ${CURRENT_KERNEL} | Workload: ${CURRENT_BENCHMARK} | Ratio: ${CURRENT_RATIO}${dist_tag} (${CURRENT_MEMMAP}) [Attempt ${exec_attempts}/${max_exec_attempts}]${NC}"
        log "${CYAN}================================================================================${NC}"

        # Settle system before running benchmark
        log "Allowing system to settle for 10 seconds before starting benchmark..."
        sleep 10

        # Execute targeted workload and watch its log so post-completion teardown hangs
        # (e.g. D-state stall after "Workload completed") trigger an immediate SysRq reboot
        local step_log=""
        step_log=$(run_target_benchmark "$CURRENT_BENCHMARK" "$CURRENT_RATIO" "$CURRENT_DIST" "$CURRENT_ADAPTIVE" "${CURRENT_BOUND:-}" "${CURRENT_THP:-}" "${CURRENT_HINT}" "${CURRENT_NAIVE}" --get-log-path 2>/dev/null || true)
        [ -n "${step_log}" ] && rm -f "${step_log}"

        log "${GREEN}Executing targeted benchmark: ${CURRENT_BENCHMARK} (Ratio: ${CURRENT_RATIO}${dist_tag})...${NC}"
        local bench_rc=0
        run_target_benchmark "$CURRENT_BENCHMARK" "$CURRENT_RATIO" "$CURRENT_DIST" "$CURRENT_ADAPTIVE" "${CURRENT_BOUND:-}" "${CURRENT_THP:-}" "${CURRENT_HINT}" "${CURRENT_NAIVE}" &
        local bench_pid=$!

        local completed_at=0 post_complete_stalled=0
        local post_complete_timeout="${POST_COMPLETE_TIMEOUT:-30}"
        while kill -0 "${bench_pid}" 2>/dev/null; do
            if [ "${completed_at}" -eq 0 ] && [ -n "${step_log}" ] && [ -f "${step_log}" ] && \
               grep -qF "[+] Workload completed (" "${step_log}" 2>/dev/null; then
                completed_at=$(date +%s)
            elif [ "${completed_at}" -gt 0 ]; then
                if [ $(( $(date +%s) - completed_at )) -ge "${post_complete_timeout}" ]; then
                    post_complete_stalled=1
                    break
                fi
            fi
            sleep 2
        done

        if [ "${post_complete_stalled}" -eq 1 ]; then
            log "${YELLOW}[!] Post-completion teardown stalled >${post_complete_timeout}s after 'Workload completed' in ${step_log}; saving progress and forcing immediate SysRq reboot...${NC}"
            if ! grep -qF "[+] Workload completed (status=0)." "${step_log}" 2>/dev/null; then
                record_failed_rerun "non-zero exit + teardown stall" "$idx" "$total" "$CURRENT_KERNEL" "$CURRENT_MEMMAP" "$CURRENT_BENCHMARK" "$CURRENT_RATIO" "$CURRENT_DIST" "$CURRENT_ADAPTIVE" "${CURRENT_BOUND:-}" "${CURRENT_THP:-}" "${CURRENT_HINT}" "${CURRENT_NAIVE}"
            fi
            CURRENT_INDEX=$((idx + 1))
            LAST_EXEC_INDEX=""
            EXEC_ATTEMPTS=0
            save_state "${CURRENT_INDEX}" "" 0
            trap - INT TERM
            force_sysrq_reboot
            return 0
        fi

        wait "${bench_pid}" || bench_rc=$?
        if [ "${bench_rc}" -ne 0 ]; then
            log "${RED}[WARNING] Benchmark ${CURRENT_BENCHMARK} exited with status ${bench_rc}${NC}"
            record_failed_rerun "exited with status ${bench_rc}" "$idx" "$total" "$CURRENT_KERNEL" "$CURRENT_MEMMAP" "$CURRENT_BENCHMARK" "$CURRENT_RATIO" "$CURRENT_DIST" "$CURRENT_ADAPTIVE" "${CURRENT_BOUND:-}" "${CURRENT_THP:-}" "${CURRENT_HINT}" "${CURRENT_NAIVE}"
        fi

        log "${GREEN}Completed benchmark: ${CURRENT_BENCHMARK} (Ratio: ${CURRENT_RATIO}${dist_tag}).${NC}"
        steps_run_this_boot=$((steps_run_this_boot + 1))

        # Advance to next item and reset crash-loop counters
        CURRENT_INDEX=$((idx + 1))
        LAST_EXEC_INDEX=""
        EXEC_ATTEMPTS=0
        save_state "${CURRENT_INDEX}" "" 0
    done

    # Clean up state and service upon completing all execution steps
    trap - INT TERM
    log "${GREEN}================================================================================${NC}"
    log "${GREEN} ALL MULTI-KERNEL & MULTI-RATIO REGRESSIONS COMPLETED (${total}/${total})! ${NC}"
    log "${GREEN}================================================================================${NC}"
    restore_machine
    remove_service
    rm -f "$STATE_FILE"
}

# ------------------------------------------------------------------------------
# Initialize state and start regression suite from step 0
# ------------------------------------------------------------------------------
start_regression() {
    load_targets
    local total="${#TARGET_ITEMS[@]}"

    # Start fresh logs for a new regression run (resume preserves existing logs)
    rm -f "$LOG_FILE" "$RERUN_LOG_FILE"

    echo -e "${CYAN}================================================================================${NC}"
    echo -e "${CYAN} Starting Automated Multi-Kernel & Multi-Ratio Regression Suite (${total} Steps) ${NC}"
    print_regression_config
    echo -e "${CYAN}================================================================================${NC}"

    # Always clean & pre-build all benchmarks once before starting reboots
    ensure_cpus_online
    log "${CYAN}Cleaning and pre-building all benchmarks...${NC}"
    bash "$SETUP_WORKLOADS" all
    log "${GREEN}Completed benchmark clean & pre-build.${NC}"

    STARTED_TIME=$(date +%s)
    save_state 0
    install_service
    execute_step
}

# ------------------------------------------------------------------------------
# Display current regression progress, system status, and active target
# ------------------------------------------------------------------------------
show_status() {
    load_targets
    local total="${#TARGET_ITEMS[@]}"

    echo -e "${CYAN}================================================================================${NC}"
    echo -e "${CYAN}                  Automated Regression Status                                   ${NC}"
    echo -e "${CYAN}================================================================================${NC}"
    print_regression_config
    echo -e "${CYAN}================================================================================${NC}"
    echo -e "${CYAN} Current Configs:                                                               ${NC}"
    echo -e " Total Steps        : ${total}"
    echo -e " Running Kernel     : $(uname -r)"
    echo -e " Active Cmdline     : $(grep -oE 'memmap=[^ ]+' /proc/cmdline 2>/dev/null || echo 'none')"
    echo -e " Active THP Mode    : $(read_sysfs /sys/kernel/mm/transparent_hugepage/enabled || echo "N/A")"
    local svc_status="inactive"
    if [ -f "$SERVICE_FILE" ]; then
        svc_status="$(timeout 2 systemctl is-active "${SERVICE_NAME}" 2>/dev/null)" || svc_status="${svc_status:-inactive}"
    fi
    echo -e " Autostart Service  : ${svc_status}"

    if [ ! -f "$STATE_FILE" ]; then
        echo -e "\n${YELLOW}No active regression in progress.${NC}"
    else
        load_state
        local curr="${CURRENT_INDEX:-0}"
        if [ "$curr" -lt "$total" ]; then
            IFS='|' read -r k b r d a bound thp h naive <<< "${TARGET_ITEMS[$curr]}"
            local m
            m=$(resolve_memmap "$b" "$r")
            echo -e "\n Current Progress   : Step $((curr + 1)) of ${total}"
            local tag_str
            tag_str="$(format_step_tags "$k" "$d" "$a" "$bound" "$thp" "$h" "$naive" ", " "=")"
            echo -e " Active Target      : Kernel='${k}', Benchmark='${b}', Ratio='${r}'${tag_str} (${m})"
        else
            echo -e "\n Current Progress   : Completed all ${total} steps"
        fi
    fi
    echo -e "${CYAN}================================================================================${NC}"
}

# ------------------------------------------------------------------------------
# Cancel running regression, bring CPUs online, and reset state
# ------------------------------------------------------------------------------
abort_regression() {
    local clean_all="${1:-0}"
    log "${YELLOW}Aborting automated regression and cleaning up...${NC}"
    restore_machine
    remove_service
    if [ "${clean_all}" == "1" ]; then
        rm -f "$STATE_FILE" "$LOG_FILE" "$RERUN_LOG_FILE"
        echo -e "${GREEN}Automated regression reset (state and logs cleared).${NC}"
    else
        log "${GREEN}Automated regression stopped (state preserved for resume).${NC}"
    fi
}

# ------------------------------------------------------------------------------
# CLI Router and Entry Point
# ------------------------------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    ACTION="${1:-start}"

    case "$ACTION" in
        start)
            start_regression
            ;;
        resume)
            if [ ! -f "$SERVICE_FILE" ]; then
                sed -i 's/^REBOOT_ATTEMPTS=.*/REBOOT_ATTEMPTS=0/; s/^EXEC_ATTEMPTS=.*/EXEC_ATTEMPTS=0/; s/^LAST_EXEC_INDEX=.*/LAST_EXEC_INDEX=/' "$STATE_FILE" 2>/dev/null || true
                install_service
            fi
            execute_step
            ;;
        status)
            show_status
            ;;
        stop|abort)
            abort_regression 0
            ;;
        reset)
            abort_regression 1
            ;;
        -h|--help|help)
            echo "Usage: sudo $0 [start | resume | status | stop | reset]"
            echo ""
            echo "Commands:"
            echo "  start (default) : Clean & pre-build benchmarks, then start fresh automated regression"
            echo "  resume          : Resume regression from current state step (preserves logs)"
            echo "  status          : Display current progress and active target"
            echo "  stop / abort    : Cancel running regression and remove autostart service (keeps state & logs)"
            echo "  reset           : Clear state, logs, failed_reruns.sh, remove service, and online CPUs"
            ;;
        *)
            echo "Usage: sudo $0 [start | resume | status | stop | reset]"
            exit 1
            ;;
    esac
fi
