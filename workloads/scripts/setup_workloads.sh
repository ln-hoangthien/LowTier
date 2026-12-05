#!/bin/bash
# ===================================================================
# Master Workload Setup & Build Script
# Usage: sudo ./setup_workloads.sh [--help] [TARGET [ARGS...]]
# Targets: gapbs | silo | redis | xsbench | spec2026 | all
# ===================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
WORKLOAD_DIR="${ROOT_DIR}/workloads"
REGRESSION_LIST="${REGRESSION_LIST:-${ROOT_DIR}/regression/regression_list}"
SPEC2026_DIR="${SPEC2026_DIR:-${WORKLOAD_DIR}/spec2026}"
SPEC_CONFIG="${SPEC_CONFIG:-${WORKLOAD_DIR}/scripts/gcc-linux-x86.cfg}"
NUM_JOBS="$(nproc)"
BUILT_DIRS=()

source "${SCRIPT_DIR}/common.sh"

show_help() {
    echo "=========================================================================================="
    echo " Workload Cloning, Setup & Compilation Script"
    echo "=========================================================================================="
    echo "Usage:"
    echo "  sudo ./setup_workloads.sh [TARGET [ARGS...]]"
    echo ""
    echo "Available Targets:"
    echo "  gapbs          Clone & Build GAPBS binaries + graph datasets if missing"
    echo "  silo           Clone & Build Silo OLTP Database (dbtest)"
    echo "  redis          Clone & Build Redis In-Memory Key-Value Server"
    echo "  xsbench        Clone & Build XSBench Nuclear Reactor Simulation Benchmark"
    echo "  spec2026       Clean & pre-build SPEC CPU 2026 targets (args or regression_list)"
    echo "  all            Setup and compile ALL workloads [Default]"
    echo "=========================================================================================="
    exit 0
}

if [ "${1:-}" == "-h" ] || [ "${1:-}" == "--help" ]; then
    show_help
fi

if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}ERROR: This script must be run with root/sudo privileges.${NC}"
    echo "Usage: sudo ./setup_workloads.sh [TARGET [ARGS...]]"
    exit 1
fi

# Allow git operations across mismatched users under sudo
git config --global safe.directory '*' 2>/dev/null || true

log_section() {
    echo ""
    echo "-------------------------------------------------------------------"
    echo " $1"
    echo "-------------------------------------------------------------------"
}

clone_if_missing() {
    local dir="$1" url="$2" name="$3"
    if [ ! -d "$dir" ]; then
        echo "Cloning ${name} repository..."
        git clone "$url" "$dir"
    fi
}

clean_repo() {
    if [ -d ".git" ]; then
        git reset --hard HEAD 2>/dev/null || true
        git clean -fd 2>/dev/null || true
    fi
}

# Load BENCHMARKS array from REGRESSION_LIST (supports bash array or whitespace string)
load_regression_benchmarks() {
    BENCHMARKS=()
    if [ -f "${REGRESSION_LIST}" ]; then
        # shellcheck source=/dev/null
        source "${REGRESSION_LIST}"
        read -ra BENCHMARKS <<< "${BENCHMARKS[*]:-}"
    fi
}

# -------------------------------------------------------------------
# GAPBS: Graph benchmark suite and graph dataset generation
# -------------------------------------------------------------------
setup_gapbs() {
    log_section "Building GAPBS Workloads & Datasets via benchmark/bench.mk..."
    clone_if_missing "${WORKLOAD_DIR}/gapbs" "https://github.com/sbeamer/gapbs.git" "GAPBS"
    cd "${WORKLOAD_DIR}/gapbs"
    clean_repo

    mkdir -p benchmark/out benchmark/graphs/raw
    make clean
    make -j"${NUM_JOBS}" all

    # Build missing graph datasets sequentially (-j1) so multi-threaded ./converter
    # runs do not OOM in parallel, and fail loudly on errors.
    local graphs_to_build="${GAPBS_GRAPHS:-kron urand twitter}"
    if [ "${GAPBS_BUILD_GRAPHS:-0}" = "1" ] || [ "${GAPBS_BUILD_GRAPHS:-0}" = "all" ]; then
        graphs_to_build="kron urand twitter web road"
    fi

    local missing_targets=() g ext target
    for g in ${graphs_to_build}; do
        for ext in ".sg" ".wsg" "U.sg"; do
            target="benchmark/graphs/${g}${ext}"
            [ ! -e "${target}" ] && missing_targets+=("${target}")
        done
    done

    if [ ${#missing_targets[@]} -gt 0 ]; then
        echo "Building missing GAPBS graphs sequentially via bench.mk: ${missing_targets[*]}"
        for target in "${missing_targets[@]}"; do
            echo "  -> make -j1 ${target}"
            make -j1 "${target}"
        done
    fi

    BUILT_DIRS+=("${WORKLOAD_DIR}/gapbs")
    echo -e "${GREEN}GAPBS workloads and datasets ready in ${WORKLOAD_DIR}/gapbs!${NC}"
}

# -------------------------------------------------------------------
# Silo: In-memory OLTP database benchmark (TPC-C / YCSB)
# -------------------------------------------------------------------
setup_silo() {
    log_section "Building Silo Database Workload..."

    local need_pkgs=0 hdr
    for hdr in /usr/include/db_cxx.h /usr/include/numa.h /usr/include/libaio.h /usr/include/zlib.h /usr/include/openssl/ssl.h; do
        [ -f "$hdr" ] || { need_pkgs=1; break; }
    done
    command -v autoreconf >/dev/null 2>&1 || need_pkgs=1

    if [ "$need_pkgs" -eq 1 ]; then
        echo "Installing Silo dependencies (libdb++-dev, libnuma-dev, libjemalloc-dev, libaio-dev, zlib1g-dev, libssl-dev, autoconf, automake)..."
        apt-get update -qq 2>/dev/null || true
        apt-get install -y libdb++-dev libdb5.3++-dev libnuma-dev libjemalloc-dev libaio-dev zlib1g-dev libssl-dev autoconf automake libtool 2>/dev/null || true
    fi

    clone_if_missing "${WORKLOAD_DIR}/silo" "https://github.com/stephentu/silo.git" "Silo"
    cd "${WORKLOAD_DIR}/silo"
    clean_repo

    # Sync and update Masstree submodule over HTTPS
    if [ -d ".git" ]; then
        sed -i 's|git://github.com/|https://github.com/|g' .gitmodules 2>/dev/null || true
        git config submodule.masstree.url https://github.com/kohler/masstree-beta.git 2>/dev/null || true
        git submodule sync 2>/dev/null || true
        git submodule update --init --recursive 2>/dev/null || true
    fi

    sed -i 's/-Werror//g' Makefile 2>/dev/null || true
    make clean
    rm -rf out-* masstree/config.h masstree/config.status

    # Define std::pair operator<< in namespace std for GCC 12+ ADL in util.h
    mkdir -p config
    cat << 'EOF' > config/pair_stream.h
#ifndef PAIR_STREAM_H
#define PAIR_STREAM_H
#include <iostream>
#include <utility>
namespace std {
template <typename Stream, typename A, typename B>
inline Stream& operator<<(Stream& os, const std::pair<A, B>& p) {
  os << "[" << p.first << ", " << p.second << "]";
  return os;
}
}
#endif
EOF

    if ! grep -q "config/pair_stream.h" Makefile; then
        sed -i 's|CXXFLAGS :=|CXXFLAGS := -include config/pair_stream.h |g' Makefile 2>/dev/null || true
    fi

    echo "Using system GCC (gcc / g++) for Silo compilation..."
    MODE=perf make -j"${NUM_JOBS}" CC=gcc CXX=g++ dbtest

    BUILT_DIRS+=("${WORKLOAD_DIR}/silo")
    echo -e "${GREEN}Silo DB binary compiled successfully!${NC}"
}

# -------------------------------------------------------------------
# Redis: In-memory key-value database
# -------------------------------------------------------------------
setup_redis() {
    log_section "Building Redis Database Workload..."
    clone_if_missing "${WORKLOAD_DIR}/redis_src" "https://github.com/redis/redis.git" "Redis"
    cd "${WORKLOAD_DIR}/redis_src"
    clean_repo
    make distclean 2>/dev/null || true

    # Pre-build dependencies to prevent parallel build race
    make -C deps -j"${NUM_JOBS}" 2>/dev/null || true
    make build redis -j"${NUM_JOBS}" C_EXTRA_FLAGS="-Wno-error"

    BUILT_DIRS+=("${WORKLOAD_DIR}/redis_src")
    echo -e "${GREEN}Redis binaries compiled successfully!${NC}"
}

# -------------------------------------------------------------------
# XSBench: Monte Carlo neutron transport cross-section lookup
# -------------------------------------------------------------------
setup_xsbench() {
    log_section "Building XSBench Workload..."
    clone_if_missing "${WORKLOAD_DIR}/xsbench" "https://github.com/ANL-CESAR/XSBench.git" "XSBench"
    cd "${WORKLOAD_DIR}/xsbench"
    clean_repo

    if [ -d "${WORKLOAD_DIR}/xsbench/openmp-threading" ]; then
        cd "${WORKLOAD_DIR}/xsbench/openmp-threading"
        make clean
        make -j"${NUM_JOBS}"
        BUILT_DIRS+=("${WORKLOAD_DIR}/xsbench")
        echo -e "${GREEN}XSBench binary compiled successfully!${NC}"
    fi
}

# -------------------------------------------------------------------
# SPEC CPU 2026: Clean and pre-build selected benchmarks
# -------------------------------------------------------------------
setup_spec2026() {
    local targets=("$@")
    log_section "Cleaning & Pre-building SPEC CPU 2026 Benchmarks..."

    if [ ! -f "${SPEC2026_DIR}/shrc" ] || [ ! -f "${SPEC2026_DIR}/bin/harness/runcpu" ]; then
        echo -e "${YELLOW}[WARNING] SPEC CPU 2026 not installed in ${SPEC2026_DIR}; skipping.${NC}"
        return 1
    fi
    if [ ! -f "${SPEC_CONFIG}" ]; then
        echo -e "${RED}ERROR: SPEC config not found at ${SPEC_CONFIG}${NC}"
        return 1
    fi

    if [ ${#targets[@]} -eq 0 ]; then
        local b BENCHMARKS=()
        load_regression_benchmarks
        for b in "${BENCHMARKS[@]}"; do
            [[ "$b" == spec2026_* ]] && targets+=("$b")
        done
    fi
    if [ ${#targets[@]} -eq 0 ]; then
        targets=(820.cloverleaf_s 849.fotonik3d_s 865.roms_s 881.neutron_s)
    fi

    local spec_benches=() t bname
    for t in "${targets[@]}"; do
        bname="${t#spec2026_}"
        if [ ! -d "${SPEC2026_DIR}/benchspec/CPU/${bname}" ]; then
            echo -e "${RED}ERROR: Unknown SPEC CPU 2026 benchmark '${bname}'${NC}"
            return 1
        fi
        [[ " ${spec_benches[*]} " != *" ${bname} "* ]] && spec_benches+=("${bname}")
    done

    echo "SPEC CPU 2026 targets: ${spec_benches[*]}"
    # Wipe build/ and exe/ directly so leftover dirs from other users are also cleaned
    for bname in "${spec_benches[@]}"; do
        rm -rf "${SPEC2026_DIR}/benchspec/CPU/${bname}/build" "${SPEC2026_DIR}/benchspec/CPU/${bname}/exe"
        BUILT_DIRS+=("${SPEC2026_DIR}/benchspec/CPU/${bname}/build" "${SPEC2026_DIR}/benchspec/CPU/${bname}/exe")
    done
    BUILT_DIRS+=("${SPEC_CONFIG}" "${SPEC2026_DIR}/result")
    (
        cd "${SPEC2026_DIR}"
        # shellcheck source=/dev/null
        source shrc
        runcpu --config="${SPEC_CONFIG}" --action=build "${spec_benches[@]}"
    )
    echo -e "${GREEN}SPEC CPU 2026 benchmarks pre-built successfully!${NC}"
}

# -------------------------------------------------------------------
# Target Dispatcher
# -------------------------------------------------------------------
TARGET_INPUT="${1:-all}"
[ $# -gt 0 ] && shift

case "$TARGET_INPUT" in
    gapbs)    setup_gapbs ;;
    silo)     setup_silo ;;
    redis)    setup_redis ;;
    xsbench)  setup_xsbench ;;
    spec2026) setup_spec2026 "$@" ;;
    all)
        echo "=== Setting up ALL workloads in: ${WORKLOAD_DIR} ==="
        setup_gapbs
        setup_silo
        setup_redis
        setup_xsbench
        [ -f "${SPEC2026_DIR}/shrc" ] && setup_spec2026 "$@"
        echo ""
        echo "==================================================================="
        echo -e " ${GREEN}ALL WORKLOADS SETUP & COMPILED SUCCESSFULLY!${NC}"
        echo " Ready for evaluation with: run_workloads.sh all"
        echo "==================================================================="
        ;;
    *)
        echo "Error: Unknown target '$TARGET_INPUT'"
        echo "Run './setup_workloads.sh --help' for available targets."
        exit 1
        ;;
esac

# Restore file ownership for rebuilt paths when executed via sudo
if [ -n "${SUDO_USER:-}" ] && [ ${#BUILT_DIRS[@]} -gt 0 ]; then
    chown -R "${SUDO_USER}:${SUDO_USER}" "${BUILT_DIRS[@]}" 2>/dev/null || true
fi
