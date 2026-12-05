#!/bin/bash
# ==============================================================================
# Redis Server Lifecycle & Benchmark Runner
# All benchmark options (-t, -n, -r, -d, -c, --threads) are configured by
# workloads/scripts/exec_workload.sh and passed via "$@".
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
WORKLOAD_DIR="${ROOT_DIR}/workloads"
REDIS_DIR="${WORKLOAD_DIR}/redis_src"
[ -d "$REDIS_DIR" ] || REDIS_DIR="${WORKLOAD_DIR}/redis"

REDIS_SERVER="${REDIS_DIR}/src/redis-server"
REDIS_BENCH="${REDIS_DIR}/src/redis-benchmark"
REDIS_CLI="${REDIS_DIR}/src/redis-cli"

if [ ! -x "$REDIS_SERVER" ] || [ ! -x "$REDIS_BENCH" ] || [ ! -x "$REDIS_CLI" ]; then
    echo "ERROR: Redis binaries not built. Run 'sudo ./setup_workloads.sh redis' first." >&2
    exit 1
fi

CONFIG_FILE=""
[ -f "${REDIS_DIR}/redis.conf" ] && CONFIG_FILE="${REDIS_DIR}/redis.conf"

# Ensure memory overcommit is enabled
if [ "$(id -u)" -eq 0 ]; then
    sysctl -w vm.overcommit_memory=1 >/dev/null 2>&1 || true
fi

shutdown_redis() {
    "${REDIS_CLI}" shutdown 2>/dev/null || true
}
trap shutdown_redis EXIT INT TERM

# Stop any prior redis instance safely
shutdown_redis

echo "==> Starting Redis server (Config: ${CONFIG_FILE:-default})..."
"${REDIS_SERVER}" ${CONFIG_FILE:+"$CONFIG_FILE"} --daemonize yes --protected-mode no --save ""

# Wait up to 5 seconds for redis-server to respond
ready=0
for _ in {1..50}; do
    if "${REDIS_CLI}" ping 2>/dev/null | grep -q "PONG"; then
        ready=1
        break
    fi
    sleep 0.1
done
if [ "$ready" -ne 1 ]; then
    echo "ERROR: Redis server failed to start within 5 seconds." >&2
    exit 1
fi

echo "==> Executing redis-benchmark: $*"
BENCH_ARGS=("$@")
[ $# -eq 0 ] && BENCH_ARGS=(-t set,get -n 15000000 -r 2060000 -d 8192 -c 50 --threads 4)
"${REDIS_BENCH}" "${BENCH_ARGS[@]}"

# Capture peak server RSS before shutdown so profilers record the true footprint
SERVER_PID="$("${REDIS_CLI}" info server 2>/dev/null | awk -F: '/^process_id:/ {gsub(/\r/, "", $2); print $2; exit}' || true)"
SERVER_RSS_GB=""
if [ -n "${SERVER_PID}" ] && [ -r "/proc/${SERVER_PID}/status" ]; then
    SERVER_RSS_GB="$(awk '/^VmHWM:/ {printf "%.2f", $2 / 1048576; exit}' "/proc/${SERVER_PID}/status" 2>/dev/null || true)"
fi
if [ -z "${SERVER_RSS_GB}" ]; then
    SERVER_RSS_GB="$("${REDIS_CLI}" info memory 2>/dev/null | awk -F: '/^used_memory_rss:/ {gsub(/\r/, "", $2); if ($2 > 0) printf "%.2f", $2 / 1073741824; exit}' || true)"
fi
[ -n "${SERVER_RSS_GB}" ] && echo "Peak Resident Set Size (redis-server): ${SERVER_RSS_GB} GB"

echo "==> Shutting down Redis server..."
shutdown_redis
trap - EXIT INT TERM
echo "==> Redis workload finished cleanly."
