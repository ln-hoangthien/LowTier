#!/bin/bash
# Shared helpers sourced across workloads/scripts/*.sh

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

log_echo() {
    echo -e "$@"
    if [ -n "${REGRESS_LOG_FILE:-}" ]; then
        echo -e "$@" >> "${REGRESS_LOG_FILE}"
    fi
}

# Read a sysfs file without forking cat; prints empty string if missing/unreadable
read_sysfs() {
    local file="$1"
    [ -r "$file" ] || return 0
    printf '%s\n' "$(<"$file")" 2>/dev/null || true
}

# Read a single kB counter (e.g. MemTotal, MemFree, FilePages) from a NUMA node's meminfo
read_node_meminfo_kb() {
    local node="$1" field="$2" val=""
    if [ -r "/sys/devices/system/node/node${node}/meminfo" ]; then
        val=$(awk -v f="${field}:" '$3 == f {print $4; exit}' "/sys/devices/system/node/node${node}/meminfo" 2>/dev/null || true)
    fi
    echo "${val:-0}"
}

# Return Node 1 (slow tier) used memory in MB
get_node1_used_mb() {
    local meminfo="/sys/devices/system/node/node1/meminfo"
    if [ -r "$meminfo" ]; then
        local used_mb
        used_mb=$(awk '
            $3 == "MemUsed:"  {u=$4; exit}
            $3 == "MemTotal:" {t=$4}
            $3 == "MemFree:"  {f=$4}
            END {if (u) print int(u/1024); else if (t && f) print int((t-f)/1024); else print 0}
        ' "$meminfo" 2>/dev/null || true)
        if [ -n "$used_mb" ] && [ "$used_mb" -gt 0 ] 2>/dev/null; then
            echo "$used_mb"
            return 0
        fi
    fi
    numactl -H 2>/dev/null | awk '
        /node 1 size:/ {s=$4}
        /node 1 free:/ {f=$4}
        END {print (s && f) ? s - f : 0}
    ' || echo 0
}

# Decompose composite GAPBS alias (e.g. gapbs_bc_kron -> TARGET=gapbs_bc, DATASET=kron)
split_gapbs_alias() {
    if [[ "${TARGET:-}" =~ ^(gapbs_[a-z]+)_(kron|urand|twitter|web|road)$ ]]; then
        [ -z "${DATASET:-}" ] && DATASET="${BASH_REMATCH[2]}"
        TARGET="${BASH_REMATCH[1]}"
    fi
}

# Run a command in a detached background subshell and wait up to max_polls * 0.5s.
# Returns 0 if it finished in time, 1 if it stalled (e.g. wedged in D state).
run_detached_bounded() {
    local max_polls="$1"
    shift
    ( "$@" ) </dev/null >/dev/null 2>&1 &
    local pid=$! i
    for (( i = 0; i < max_polls; i++ )); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.5
    done
    kill -0 "$pid" 2>/dev/null && return 1 || return 0
}

# Signal a PID gracefully, poll up to max_polls * 0.05s for exit, then SIGKILL if alive
stop_pid_gracefully() {
    local pid="${1:-}" max_polls="${2:-4}" sig="${3:-INT}" i
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 0
    kill "-${sig}" "$pid" 2>/dev/null || true
    for (( i = 0; i < max_polls; i++ )); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.05
    done
    kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true
}
