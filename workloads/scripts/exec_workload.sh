#!/bin/bash
# -------------------------------------------------------------------
# Pure Workload Execution Dispatcher
# Resolves and executes the numactl --physcpubind=... command for a
# given workload target alias directly without benchmark setup delays.
# Usage: ./exec_workload.sh [TARGET_ALIAS] [DATASET: kron | urand | twitter | web | road]
# -------------------------------------------------------------------

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
WORKLOAD_DIR="${ROOT_DIR}/workloads"

source "${SCRIPT_DIR}/common.sh"
source "${SCRIPT_DIR}/cpu_config.sh"

export WORKLOAD_CORES
export OMP_NUM_THREADS="${OMP_NUM_THREADS:-${WORKLOAD_CORES}}"
export OMP_PROC_BIND="${OMP_PROC_BIND:-true}"
export OMP_PLACES="${OMP_PLACES:-cores}"

# Graph datasets & GAPBS execution parameters
GAPBS_DIR="${WORKLOAD_DIR}/gapbs"
GAPBS_GRAPH_DIR="${GAPBS_DIR}/benchmark/graphs"
GAPBS_BC_NUM_TRIALS="${GAPBS_BC_NUM_TRIALS:-3}"
GAPBS_BC_URAND_NUM_TRIALS="${GAPBS_BC_URAND_NUM_TRIALS:-3}"
GAPBS_TC_NUM_TRIALS="${GAPBS_TC_NUM_TRIALS:-1}"
GAPBS_PR_NUM_TRIALS="${GAPBS_PR_NUM_TRIALS:-3}"
GAPBS_BFS_NUM_TRIALS="${GAPBS_BFS_NUM_TRIALS:-16}"
GAPBS_SSSP_NUM_TRIALS="${GAPBS_SSSP_NUM_TRIALS:-16}"
GAPBS_CC_NUM_TRIALS="${GAPBS_CC_NUM_TRIALS:-16}"
GAPBS_PR_ITERS="${GAPBS_PR_ITERS:-100}"
GAPBS_PR_TOL="${GAPBS_PR_TOL:-1e-7}"
GAPBS_BC_ITERS="${GAPBS_BC_ITERS:-4}"

# Redis execution parameters (~20 GiB peak server RSS)
REDIS_KEYS="${REDIS_KEYS:-2060000}"
REDIS_REQUESTS="${REDIS_REQUESTS:-15000000}"
REDIS_DATA_SIZE="${REDIS_DATA_SIZE:-8192}"
REDIS_CLIENTS="${REDIS_CLIENTS:-50}"
REDIS_THREADS="${REDIS_THREADS:-4}"
REDIS_TESTS="${REDIS_TESTS:-set,get}"
REDIS_EXTRA_ARGS="${REDIS_EXTRA_ARGS:-}"

# SPEC CPU 2026 execution parameters
SPEC2026_DIR="${SPEC2026_DIR:-${WORKLOAD_DIR}/spec2026}"
SPEC_CONFIG="${SPEC_CONFIG:-${WORKLOAD_DIR}/scripts/gcc-linux-x86.cfg}"
SPEC_COPIES="${SPEC_COPIES:-${WORKLOAD_CORES}}"
SPEC_THREADS="${SPEC_THREADS:-${WORKLOAD_CORES}}"
SPEC_EXTRA_ARGS="${SPEC_EXTRA_ARGS:-}"

# Silo runtime & scale parameters (TPCC/YCSB sized for ~20 GiB peak RSS)
SILO_RUNTIME="${SILO_RUNTIME:-180}"
SILO_TPCC_SCALE_FACTOR="${SILO_TPCC_SCALE_FACTOR:-50}"
SILO_TPCC_RUNTIME="${SILO_TPCC_RUNTIME:-25}"
SILO_YCSB_SCALE_FACTOR="${SILO_YCSB_SCALE_FACTOR:-120000}"
SILO_YCSB_RUNTIME="${SILO_YCSB_RUNTIME:-60}"
SILO_BID_RUNTIME="${SILO_BID_RUNTIME:-20}"

show_help() {
    echo "=========================================================================================="
    echo " Pure Workload Execution Dispatcher"
    echo "=========================================================================================="
    echo "Usage:"
    echo "  $0 [TARGET_ALIAS] [DATASET: kron | urand | twitter | web | road]"
    echo ""
    echo "Options:"
    echo "  -h, --help           Show this help message and exit"
    echo "  --get-cmd            [Review Only] Print the benchmark execution command string only"
    echo "  --get-preload-cmd    [Review Only] Print the dataset preload command string only"
    echo "  --get-target-exe     [Review Only] Print the target executable name for tracing/hooking"
    echo ""
    echo "Environment Variable Overrides (GAPBS):"
    echo "  GAPBS_NUM_TRIALS        Default trial count for all GAPBS algorithms"
    echo "  GAPBS_<ALGO>_NUM_TRIALS Per-algorithm trials (BC, TC, PR, BFS, SSSP, CC)"
    echo "  GAPBS_PR_ITERS          PageRank max iterations (default: 100)"
    echo "  GAPBS_PR_TOL            PageRank tolerance (default: 1e-7)"
    echo "  GAPBS_BC_ITERS          Betweenness Centrality iterations (default: 4)"
    echo "  GAPBS_SSSP_DELTA        SSSP delta step (default: 50000 for road, 2 for others)"
    echo "  GAPBS_EXTRA_ARGS        Additional arguments passed to GAPBS binaries"
    echo ""
    echo "Environment Variable Overrides (Silo):"
    echo "  SILO_RUNTIME            Benchmark runtime in seconds (default: 180)"
    echo "  SILO_BID_RUNTIME        Benchmark runtime for silo_bid in seconds (default: 20)"
    echo ""
    echo "Environment Variable Overrides (Redis):"
    echo "  REDIS_KEYS              Keyspace length (default: 4300000)"
    echo "  REDIS_REQUESTS          Total request count (default: 35000000)"
    echo "  REDIS_DATA_SIZE         Payload size in bytes (default: 8192 -> ~26GB RSS)"
    echo "  REDIS_CLIENTS           Parallel client connections (default: 50)"
    echo "  REDIS_THREADS           Benchmark worker threads (default: 4)"
    echo "  REDIS_TESTS             Benchmark tests to execute (default: set,get)"
    echo "  REDIS_EXTRA_ARGS        Additional arguments passed to redis-benchmark"
    echo ""
    echo "Environment Variable Overrides (SPEC CPU 2026):"
    echo "  SPEC2026_DIR            SPEC installation directory (default: <ROOT_DIR>/workloads/spec2026)"
    echo "  SPEC_CONFIG             Config file path (default: <ROOT_DIR>/workloads/scripts/gcc-linux-x86.cfg)"
    echo "  SPEC_COPIES             Number of rate copies (default: WORKLOAD_CORES)"
    echo "  SPEC_THREADS            Number of threads per copy (default: WORKLOAD_CORES)"
    echo "  SPEC_EXTRA_ARGS         Additional arguments passed to runcpu (e.g. --fake)"
    echo ""
    echo "Available Targets:"
    echo "  stream, stream_copy,"
    echo "  gapbs_pr, gapbs_tc, gapbs_bfs, gapbs_bc, gapbs_cc, gapbs_sssp,"
    echo "  (supports composite aliases: gapbs_<algo>_<dataset>, e.g., gapbs_bc_kron),"
    echo "  silo_tpcc, silo_ycsb, silo_queue, silo_bid, silo_encstress,"
    echo "  redis, xsbench,"
    echo "  SPECrate®2026 benchmarks:"
    echo "    spec2026_706.stockfish_r, spec2026_707.ntest_r, spec2026_708.sqlite_r,"
    echo "    spec2026_709.cactus_r, spec2026_710.omnetpp_r, spec2026_714.cpython_r,"
    echo "    spec2026_721.gcc_r, spec2026_722.palm_r, spec2026_723.llvm_r,"
    echo "    spec2026_727.cppcheck_r, spec2026_729.abc_r, spec2026_731.astcenc_r,"
    echo "    spec2026_734.vpr_r, spec2026_735.gem5_r, spec2026_736.ocio_r,"
    echo "    spec2026_737.gmsh_r, spec2026_748.flightdm_r, spec2026_749.fotonik3d_r,"
    echo "    spec2026_750.sealcrypto_r, spec2026_753.ns3_r, spec2026_765.roms_r,"
    echo "    spec2026_766.femflow_r, spec2026_767.nest_r, spec2026_772.marian_r,"
    echo "    spec2026_777.zstd_r, spec2026_782.lbm_r, spec2026_999.specrand_r,"
    echo "  SPECspeed®2026 benchmarks:"
    echo "    spec2026_800.pot3d_s, spec2026_801.xz_s, spec2026_803.sph_exa_s,"
    echo "    spec2026_807.ntest_s, spec2026_809.cactus_s, spec2026_811.tealeaf_s,"
    echo "    spec2026_816.nab_s, spec2026_817.flac_s, spec2026_820.cloverleaf_s,"
    echo "    spec2026_821.gcc_s, spec2026_822.palm_s, spec2026_823.llvm_s,"
    echo "    spec2026_827.cppcheck_s, spec2026_829.abc_s, spec2026_834.vpr_s,"
    echo "    spec2026_835.gem5_s, spec2026_838.diamond_s, spec2026_846.minizinc_s,"
    echo "    spec2026_849.fotonik3d_s, spec2026_853.ns3_s, spec2026_854.graph500_s,"
    echo "    spec2026_857.namd_s, spec2026_865.roms_s, spec2026_867.nest_s,"
    echo "    spec2026_872.marian_s, spec2026_881.neutron_s, spec2026_998.specrand_s"
    echo "=========================================================================================="
    exit 0
}

resolve_target_exe() {
    local t="$1"
    case "$t" in
        gapbs_*)            echo "${t#gapbs_}" ;;
        silo_*)             echo "dbtest" ;;
        redis)              echo "redis-server" ;;
        xsbench)            echo "XSBench" ;;
        spec2026_*)
            local bname="${t#spec2026_}" f base
            for f in "${SPEC2026_DIR}/benchspec/CPU/${bname}/exe/"*_base.*; do
                [ -f "$f" ] || continue
                base="${f##*/}"
                [[ "$base" =~ (_compare_|stats_|testrunner_) ]] && continue
                echo "$base"
                return 0
            done
            local exename
            exename=$(awk -F"'" '/^\$exename[[:space:]]*=/ {print $2; exit}' "${SPEC2026_DIR}/benchspec/CPU/${bname}/Spec/object.pm" 2>/dev/null || true)
            if [ -n "${exename}" ]; then
                echo "${exename}_base.mytest"
            else
                echo "runcpu"
            fi
            ;;
        *) echo "" ;;
    esac
}

resolve_graph_file() {
    local t="$1" ds="$2" gname
    case "$t" in
        gapbs_sssp) gname="${ds}.wsg" ;;
        gapbs_tc)   gname="${ds}U.sg" ;;
        *)          gname="${ds}.sg" ;;
    esac

    local target_path="${GAPBS_GRAPH_DIR}/${gname}"
    if [ ! -e "${target_path}" ] && [ -e "${GAPBS_DIR}/${gname}" ]; then
        target_path="${GAPBS_DIR}/${gname}"
    fi

    if [ -e "${target_path}" ]; then
        realpath "${target_path}" 2>/dev/null || echo "${target_path}"
    else
        echo "${target_path}"
    fi
}

resolve_preload_cmd() {
    local t="$1" ds="$2"
    if [[ "$t" == gapbs_* ]]; then
        echo "numactl --membind 1 vmtouch -f -t -m 64G $(resolve_graph_file "$t" "$ds")"
    fi
}

check_spec2026() {
    if [ ! -d "${SPEC2026_DIR}" ]; then
        cat >&2 <<EOF
==========================================================================================
 [WARNING] SPEC CPU 2026 directory not found: ${SPEC2026_DIR}
 SPEC CPU 2026 is a proprietary licensed benchmark suite and cannot be distributed
 or installed automatically with this repository.

 Place your SPEC CPU 2026 installation at: ${SPEC2026_DIR}
==========================================================================================
EOF
        exit 1
    fi
    if [ ! -f "${SPEC2026_DIR}/shrc" ] || [ ! -f "${SPEC2026_DIR}/bin/harness/runcpu" ]; then
        cat >&2 <<EOF
==========================================================================================
 [WARNING] SPEC CPU 2026 installation incomplete in: ${SPEC2026_DIR}
 Please run './install.sh' inside ${SPEC2026_DIR} to build and install SPEC tools.
==========================================================================================
EOF
        exit 1
    fi
    if [ ! -f "${SPEC_CONFIG}" ]; then
        cat >&2 <<EOF
==========================================================================================
 [WARNING] SPEC CPU 2026 configuration file not found: ${SPEC_CONFIG}
 Default configuration is located at: ${WORKLOAD_DIR}/scripts/gcc-linux-x86.cfg
==========================================================================================
EOF
        exit 1
    fi
}

resolve_cmd() {
    local t="$1" ds="$2"
    local run_prefix="env OMP_NUM_THREADS=${OMP_NUM_THREADS} OMP_PROC_BIND=${OMP_PROC_BIND} OMP_PLACES=${OMP_PLACES} numactl --physcpubind=${SELECTED_CPUS}"
    local graph_file="" cmd=""
    [[ "$t" == gapbs_* ]] && graph_file="$(resolve_graph_file "$t" "$ds")"

    local silo_bin="${WORKLOAD_DIR}/silo/out-perf.masstree/benchmarks/dbtest"
    [ -f "$silo_bin" ] || silo_bin="${WORKLOAD_DIR}/silo/out-perf/benchmarks/dbtest"
    local silo_base="${run_prefix} ${silo_bin} --verbose --bench"

    case "$t" in
        gapbs_pr)
            cmd="${run_prefix} ${GAPBS_DIR}/pr -f ${graph_file} -i ${GAPBS_PR_ITERS} -t ${GAPBS_PR_TOL} -n ${GAPBS_PR_NUM_TRIALS}"
            ;;
        gapbs_tc)
            cmd="${run_prefix} ${GAPBS_DIR}/tc -f ${graph_file} -n ${GAPBS_TC_NUM_TRIALS}"
            ;;
        gapbs_bfs)
            cmd="${run_prefix} ${GAPBS_DIR}/bfs -f ${graph_file} -n ${GAPBS_BFS_NUM_TRIALS}"
            ;;
        gapbs_bc)
            local trials="${GAPBS_BC_NUM_TRIALS}"
            [ "$ds" == "urand" ] && trials="${GAPBS_BC_URAND_NUM_TRIALS}"
            cmd="${run_prefix} ${GAPBS_DIR}/bc -f ${graph_file} -i ${GAPBS_BC_ITERS} -n ${trials}"
            ;;
        gapbs_cc)
            cmd="${run_prefix} ${GAPBS_DIR}/cc -f ${graph_file} -n ${GAPBS_CC_NUM_TRIALS}"
            ;;
        gapbs_sssp)
            local delta="${GAPBS_SSSP_DELTA:-2}"
            [ -z "${GAPBS_SSSP_DELTA:-}" ] && [ "$ds" == "road" ] && delta=50000
            cmd="${run_prefix} ${GAPBS_DIR}/sssp -f ${graph_file} -n ${GAPBS_SSSP_NUM_TRIALS} -d ${delta}"
            ;;
        silo_tpcc)
            cmd="${silo_base} tpcc --num-threads ${WORKLOAD_CORES} --scale-factor ${SILO_TPCC_SCALE_FACTOR} --parallel-loading --runtime ${SILO_TPCC_RUNTIME}"
            ;;
        silo_ycsb)
            cmd="${silo_base} ycsb --num-threads ${WORKLOAD_CORES} --scale-factor ${SILO_YCSB_SCALE_FACTOR} --parallel-loading --runtime ${SILO_YCSB_RUNTIME}"
            ;;
        silo_queue)
            cmd="${silo_base} queue --num-threads 1 --scale-factor 1 --runtime ${SILO_RUNTIME}"
            ;;
        silo_bid)
            cmd="${silo_base} bid --num-threads ${WORKLOAD_CORES} --scale-factor 55000 --parallel-loading --runtime ${SILO_BID_RUNTIME}"
            ;;
        silo_encstress)
            cmd="${silo_base} encstress --num-threads ${WORKLOAD_CORES} --scale-factor 240000 --parallel-loading --runtime ${SILO_RUNTIME}"
            ;;
        redis)
            cmd="${run_prefix} ${WORKLOAD_DIR}/scripts/run_redis.sh -t ${REDIS_TESTS} -n ${REDIS_REQUESTS} -r ${REDIS_KEYS} -d ${REDIS_DATA_SIZE} -c ${REDIS_CLIENTS} --threads ${REDIS_THREADS}${REDIS_EXTRA_ARGS:+ ${REDIS_EXTRA_ARGS}}"
            ;;
        xsbench)
            cmd="${run_prefix} ${WORKLOAD_DIR}/xsbench/openmp-threading/XSBench -g 37000 -p 5000000"
            ;;
        spec2026_*)
            check_spec2026
            local bname="${t#spec2026_}"
            if [ ! -d "${SPEC2026_DIR}/benchspec/CPU/${bname}" ]; then
                echo "Error: Unknown SPEC CPU 2026 benchmark '$bname'" >&2
                exit 1
            fi
            local nobuild_flag=""
            if [[ "${SPEC_EXTRA_ARGS}" != *"--rebuild"* ]] && [[ "${SPEC_EXTRA_ARGS}" != *"--nobuild"* ]] && [[ "${SPEC_EXTRA_ARGS}" != *"--action"* ]]; then
                nobuild_flag=" --nobuild"
            fi
            cmd="${run_prefix} ${SPEC2026_DIR}/bin/runcpu --config=${SPEC_CONFIG} --copies=${SPEC_COPIES} --threads=${SPEC_THREADS} --size=ref${nobuild_flag} ${bname}${SPEC_EXTRA_ARGS:+ ${SPEC_EXTRA_ARGS}}"
            ;;
        *)
            echo "Error: Unknown target '$t'" >&2
            exit 1
            ;;
    esac

    echo "$cmd"
}

MODE="RUN"
PARSED_OPTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --get-cmd)         MODE="GET_CMD"; shift ;;
        --get-preload-cmd) MODE="GET_PRELOAD"; shift ;;
        --get-target-exe)  MODE="GET_TARGET_EXE"; shift ;;
        *)                 PARSED_OPTS+=("$1"); shift ;;
    esac
done
set -- ${PARSED_OPTS[@]+"${PARSED_OPTS[@]}"}

if [ -z "${1:-}" ] || [ "$1" == "-h" ] || [ "$1" == "--help" ]; then
    show_help
fi

TARGET="$1"
DATASET="${2:-}"
split_gapbs_alias
DATASET_INPUT="${DATASET:-kron}"

case "$MODE" in
    GET_TARGET_EXE) resolve_target_exe "$TARGET" ;;
    GET_CMD)        resolve_cmd "$TARGET" "$DATASET_INPUT" ;;
    GET_PRELOAD)    resolve_preload_cmd "$TARGET" "$DATASET_INPUT" ;;
    *)
        CMD="$(resolve_cmd "$TARGET" "$DATASET_INPUT")"
        echo "[exec_workload] Running: $TARGET -> $CMD"
        eval "$CMD"
        ;;
esac
