#!/bin/bash
# ==============================================================================
# Kernel Compile, Management & GRUB Setup Script
# Location: ~/thienle/LowTier/baselines/scripts/manage_kernels.sh
#
# Usage:
#   sudo ./manage_kernels.sh [target] [build|install|compile_only|update_grub|clean|purge]
#                            [--benchmark <name>] [--ratio <F:S>] [--memmap <param>] [--reboot]
#   sudo ./manage_kernels.sh clean_grub
#   ./manage_kernels.sh resolve_memmap <benchmark> <ratio>
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
BASELINES_DIR="${ROOT_DIR}/baselines"

BASELINE_TARGETS=(
    autonuma autonuma-prefetch
    memtis memtis-prefetch
    nomad nomad-prefetch nomad-noinline nomad-alto nomad-alto-prefetch nomad-alto-noinline
    tpp tpp-prefetch colloid-tpp colloid-tpp-alto colloid-tpp-prefetch colloid-tpp-alto-prefetch
    pact pact-prefetch
    hybridtier hybridtier-prefetch
)

source "${ROOT_DIR}/workloads/scripts/common.sh"

# ------------------------------------------------------------------------------
# Target Metadata & Kernel Matching Resolver
# ------------------------------------------------------------------------------
# Target metadata resolver: returns "kdir|kernel_release|display_name"
get_kernel_meta() {
    case "$1" in
        autonuma)                  echo "${BASELINES_DIR}/autonuma/linux|7.3.0-AutoNUMA|AutoNUMA" ;;
        autonuma-prefetch)         echo "${BASELINES_DIR}/autonuma/linux|7.3.0-AutoNUMA-Prefetch|AutoNUMA-Prefetch" ;;
        memtis)                    echo "${BASELINES_DIR}/memtis/linux|5.15.19-htmm-Memtis|Memtis" ;;
        memtis-prefetch)           echo "${BASELINES_DIR}/memtis/linux|5.15.19-htmm-Memtis-Prefetch|Memtis-Prefetch" ;;
        nomad)                     echo "${BASELINES_DIR}/nomad/linux|5.13.0-rc6-Nomad|Nomad" ;;
        nomad-prefetch)            echo "${BASELINES_DIR}/nomad/linux|5.13.0-rc6-Nomad-Prefetch|Nomad-Prefetch" ;;
        nomad-noinline)            echo "${BASELINES_DIR}/nomad-noinline/linux|5.13.0-rc6-Nomad-Noinline|Nomad-Noinline" ;;
        nomad-alto)                echo "${BASELINES_DIR}/nomad-alto/linux|5.13.0-rc6-Nomad-Alto|Nomad-Alto" ;;
        nomad-alto-prefetch)       echo "${BASELINES_DIR}/nomad-alto/linux|5.13.0-rc6-Nomad-Alto-Prefetch|Nomad-Alto-Prefetch" ;;
        nomad-alto-noinline)       echo "${BASELINES_DIR}/nomad-alto-noinline/linux|5.13.0-rc6-Nomad-Alto-Noinline|Nomad-Alto-Noinline" ;;
        tpp)                       echo "${BASELINES_DIR}/tpp/linux|5.15.0-TPP|TPP" ;;
        tpp-prefetch)              echo "${BASELINES_DIR}/tpp/linux|5.15.0-TPP-Prefetch|TPP-Prefetch" ;;
        colloid-tpp)               echo "${BASELINES_DIR}/colloid-tpp/linux|6.3.0-Colloid-TPP|Colloid-TPP" ;;
        colloid-tpp-alto)          echo "${BASELINES_DIR}/colloid-tpp-alto/linux|6.3.0-Colloid-TPP-Alto|Colloid-TPP-Alto" ;;
        colloid-tpp-prefetch)      echo "${BASELINES_DIR}/colloid-tpp/linux|6.3.0-Colloid-TPP-Prefetch|Colloid-TPP-Prefetch" ;;
        colloid-tpp-alto-prefetch) echo "${BASELINES_DIR}/colloid-tpp-alto/linux|6.3.0-Colloid-TPP-Alto-Prefetch|Colloid-TPP-Alto-Prefetch" ;;
        pact)                      echo "${BASELINES_DIR}/pact/linux|6.3.0-PACT|PACT" ;;
        pact-prefetch)             echo "${BASELINES_DIR}/pact/linux|6.3.0-PACT-Prefetch|PACT-Prefetch" ;;
        hybridtier)                echo "${BASELINES_DIR}/hybridtier/linux|6.2.0-hybridtier|HybridTier" ;;
        hybridtier-prefetch)       echo "${BASELINES_DIR}/hybridtier/linux|6.2.0-Hybridtier-Prefetch|HybridTier-Prefetch" ;;
        generic)                   echo "/boot|generic|Generic" ;;
        *)                         echo "" ;;
    esac
}

# Validate kernel target against BASELINE_TARGETS (plus generic / all)
validate_kernel_target() {
    local target="$1" b
    for b in "${BASELINE_TARGETS[@]}" generic all; do
        [ "$target" == "$b" ] && return 0
    done
    echo -e "${RED}Error: Invalid kernel target '${target}'.${NC}"
    echo "Valid targets: ${BASELINE_TARGETS[*]} generic all"
    return 1
}

# ------------------------------------------------------------------------------
# Helpers: Benchmark RSS and Fast-Tier Memmap Resolution
# ------------------------------------------------------------------------------
get_rss() {
    case "$1" in
        # GAPBS graph workloads (within-1GiB peers snapped to share memmap)
        gapbs_pr_kron|gapbs_pr_urand)         echo 18 ;;
        gapbs_pr_twitter)                     echo 12 ;;
        gapbs_tc_kron)                        echo 38 ;;
        gapbs_tc_urand)                       echo 18 ;;
        gapbs_tc_twitter)                     echo 20 ;; # Actually 21
        gapbs_bfs_kron|gapbs_bfs_urand)       echo 18 ;;
        gapbs_bfs_twitter)                    echo 12 ;;
        gapbs_bc_kron)                        echo 18 ;; # Actually 19
        gapbs_bc_urand)                       echo 20 ;;
        gapbs_bc_twitter)                     echo 12 ;; # Actually 13
        gapbs_cc_kron|gapbs_cc_urand)         echo 18 ;;
        gapbs_cc_twitter)                     echo 12 ;;
        gapbs_sssp_kron)                      echo 34 ;;
        gapbs_sssp_urand)                     echo 36 ;;
        gapbs_sssp_twitter)                   echo 22 ;; # Actually 23

        # In-memory databases & microbenchmarks
        silo_tpcc)                            echo 20 ;; # ~19-20 GiB peak RSS (--scale-factor 50 --runtime 25)
        silo_ycsb)                            echo 20 ;; # ~20 GiB peak RSS (--scale-factor 120000 --runtime 60)
        redis)                                echo 20 ;; # ~20 GiB peak RSS (-r 2060000 -n 15000000 -d 8192)
        xsbench)                              echo 18 ;;

        # SPEC CPU 2026 benchmarks
        spec2026_708.sqlite_r)                echo 28 ;;
        spec2026_820.cloverleaf_s)            echo 22 ;;
        spec2026_849.fotonik3d_s)             echo 49 ;; # Actually 48
        spec2026_854.graph500_s)              echo 35 ;; # ~35.2 GiB peak RSS (36,865,572 kB)
        spec2026_865.roms_s)                  echo 22 ;; # Actually 23
        spec2026_881.neutron_s)               echo 49 ;;

        # Fallback default
        *)                                    echo 20 ;;
    esac
}

calc_fast_gb() {
    local rss="$1" ratio="${2:-1:1}"
    local f="${ratio%%:*}" s="${ratio##*:}"
    awk -v rss="$rss" -v f="$f" -v s="$s" \
        -v os="${OS_HEADROOM:-3}" -v min_f="${MIN_FAST:-1}" 'BEGIN {
        fast = int((rss * f) / (f + s) + os + 0.5);
        if (fast < min_f) fast = min_f;
        if (fast > 40) fast = 40;
        print fast;
    }'
}

# Node 0 has 256 GiB DRAM mapped across [0, 2G) (DMA32) and [4G, 258G) (Zone Normal)
# around the 2 GiB PCIe/MMIO hole [2G, 4G). Node 1 starts at 258G.
# Use '$' (E820_TYPE_RESERVED, 0 metadata overhead) and shift start by +2G so
# (fast_gb + 2) + (256 - fast_gb) = 258G keeps Zone Normal contiguous.
resolve_memmap() {
    local bench="$1" ratio="${2:-1:1}"
    local rss fast_gb
    rss=$(get_rss "$bench")
    fast_gb=$(calc_fast_gb "$rss" "$ratio")
    echo "memmap=$((256 - fast_gb))G\$$((fast_gb + 2))G"
}

# ------------------------------------------------------------------------------
# Help Documentation
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
Usage: sudo $0 [target] [build|install|compile_only|update_grub|clean|purge] [--benchmark|-b <name>] [--ratio|-R <ratio>] [--memmap <param>] [--reboot|-r]
       sudo $0 clean_grub
       $0 resolve_memmap <benchmark> <ratio>

Actions:
  build (default) Full build: auto-clone repo, compile, install kernel/modules, update GRUB & set default
  install         Install kernel & modules from compiled source tree, update GRUB & set default (skip compile)
  compile_only    Compile kernel & modules ONLY (no installation to /boot or /lib/modules, no GRUB changes)
  update_grub     Only set GRUB default boot entry (without compiling or installing)
  clean_grub      Clean all duplicate .old backup kernel images and links from /boot and update GRUB
  clean / purge   Uninstall specified kernel target (or all) from /boot & /lib/modules, remove source tree, and update GRUB

Targets:
  autonuma, autonuma-prefetch
  memtis, memtis-prefetch
  nomad, nomad-prefetch, nomad-noinline, nomad-alto, nomad-alto-prefetch, nomad-alto-noinline
  tpp, tpp-prefetch
  colloid-tpp, colloid-tpp-prefetch, colloid-tpp-alto, colloid-tpp-alto-prefetch
  pact, pact-prefetch, pact-prefetch-batch
  hybridtier, hybridtier-prefetch
  generic, all

Options:
  -b, --benchmark <name>   Target benchmark (e.g. gapbs_bc_kron, xsbench, spec2026_*) for RSS calculation
  -R, --ratio <ratio>      Tier ratio Fast:Slow relative to RSS (e.g. 1:16, 1:8, 1:4, 1:2, 1:1)
  --memmap <param>         Explicit Linux memmap parameter (e.g. 'memmap=251G\$7G')
  -r, --reboot             Automatically reboot system after completing task
  -h, --help               Show this help message

Examples:
  sudo $0 generic update_grub --benchmark gapbs_bc_kron --ratio 1:8 --reboot
  sudo $0 colloid-tpp update_grub -b xsbench -R 1:4 --reboot
  sudo $0 tpp update_grub --memmap 'memmap=251G\$7G'
  sudo $0 clean_grub
EOF
}

# ------------------------------------------------------------------------------
# Git Shallow Clone Helper & Kernel Repositories
# ------------------------------------------------------------------------------
find_git_ref() {
    local d
    for d in "$@"; do
        [ -d "$d/.git" ] && { echo "$d"; return 0; }
    done
}

clone_target() {
    local target="$1"
    local kdir fallback name
    IFS='|' read -r kdir fallback name <<< "$(get_kernel_meta "$target")"
    [ -d "$kdir" ] && return 0

    local branch url ref_dir=""
    case "$target" in
        autonuma*)
            branch="v7.3"
            url="https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git"
            ref_dir="$(find_git_ref "${BASELINES_DIR}/autonuma/linux" "${BASELINES_DIR}/colloid-tpp/linux")"
            ;;
        memtis*)
            branch="v5.15.19"
            url="https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
            ref_dir="$(find_git_ref "${BASELINES_DIR}/memtis/linux")"
            ;;
        nomad*)
            branch="v5.13-rc6"
            url="https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git"
            ref_dir="$(find_git_ref "${BASELINES_DIR}/nomad/linux" "${BASELINES_DIR}/nomad-alto/linux")"
            ;;
        tpp*)
            branch="v5.15"
            url="https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git"
            ;;
        hybridtier*)
            branch="v6.2"
            url="https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git"
            ref_dir="${BASELINES_DIR}/colloid-tpp/linux"
            ;;
        colloid*|pact*)
            branch="v6.3"
            url="https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git"
            ref_dir="$(find_git_ref "${BASELINES_DIR}/colloid-tpp/linux" "${BASELINES_DIR}/colloid-tpp-alto/linux" "${BASELINES_DIR}/pact/linux")"
            ;;
        *)
            return 0
            ;;
    esac

    echo -e "${CYAN}Linux folder missing at ${kdir}. Auto-cloning ${name} kernel tree (${branch})...${NC}"
    if [ -n "$ref_dir" ] && [ -d "${ref_dir}/.git" ] && git -C "${ref_dir}" rev-parse --verify "${branch}" >/dev/null 2>&1; then
        echo -e "${CYAN}Fast-cloning from local repository reference (${ref_dir})...${NC}"
        git clone --depth=1 --branch "${branch}" "${ref_dir}" "$kdir"
    else
        git clone --depth=1 --branch "${branch}" "${url}" "$kdir"
    fi
}

# ------------------------------------------------------------------------------
# Kernel Release & Boot Cleanup Helpers
# ------------------------------------------------------------------------------
get_latest_generic_release() {
    local rel
    rel=$(ls /boot/vmlinuz-*-generic 2>/dev/null | sort -V | tail -n 1 || true)
    echo "${rel#/boot/vmlinuz-}"
}

# Exported for baseline compile*.sh scripts
configure_single_socket_numa() {
    local kdir="$1"
    if [ -d "$kdir" ] && [ -f "$kdir/scripts/config" ]; then
        echo -e "${CYAN:-}Applying single-socket NUMA kernel configurations...${NC:-}"
        (
            cd "$kdir"
            touch .scmversion
            scripts/config --disable LOCALVERSION_AUTO \
                           --enable SMP --enable NUMA --enable NUMA_BALANCING \
                           --enable MEMCG --enable NUMA_EMU
        )
    fi
}
export -f configure_single_socket_numa

remove_boot_kernel() {
    local kver="$1"
    rm -f "/boot/vmlinuz-${kver}" "/boot/initrd.img-${kver}" \
          "/boot/System.map-${kver}" "/boot/config-${kver}" 2>/dev/null || true
    rm -rf "/lib/modules/${kver}" 2>/dev/null || true
}

GRUB_DROPIN="/etc/default/grub.d/zz-memmap.cfg"

# ------------------------------------------------------------------------------
# GRUB Default Configuration
# ------------------------------------------------------------------------------
set_grub_default() {
    local krelease="$1" name="$2"
    echo -e "\n${CYAN}==> Updating GRUB configuration for ${name} (${krelease})...${NC}"

    local memmap_param="${CUSTOM_MEMMAP:-memmap=240G\$18G}"
    [ -n "${BENCHMARK:-}" ] && [ -n "${RATIO:-}" ] && memmap_param="$(resolve_memmap "$BENCHMARK" "$RATIO")"
    echo -e "${CYAN}Applying Node 0 fast-tier limit: ${memmap_param}${NC}"

    local grub_entry="Advanced options for Ubuntu>Ubuntu, with Linux ${krelease}"
    [ "$name" == "Generic" ] && grub_entry="0"

    # Drop-in zz-memmap.cfg runs last (after /etc/default/grub and kdump-tools.cfg),
    # overriding GRUB_DEFAULT & GRUB_CMDLINE_LINUX_DEFAULT cleanly without in-place edits.
    # Escape '$' as '\\\$' so update-grub emits '\$' and GRUB2 passes literal '$' to /proc/cmdline.
    mkdir -p "$(dirname "$GRUB_DROPIN")"
    cat <<EOF > "$GRUB_DROPIN"
GRUB_DEFAULT="${grub_entry}"
GRUB_CMDLINE_LINUX_DEFAULT="quiet splash ${memmap_param//\$/\\\\\\$}"
EOF

    # Remove inactive custom kernels from /boot and /lib/modules (skip during update_grub)
    if [ "$ACTION" != "update_grub" ]; then
        local vmlinuz kver
        for vmlinuz in /boot/vmlinuz-*; do
            [ -f "$vmlinuz" ] || continue
            kver="${vmlinuz#/boot/vmlinuz-}"
            [[ "$kver" == *generic* || "$kver" == "$krelease" ]] && continue
            echo -e "${YELLOW}Removing inactive custom kernel '${kver}' from /boot & /lib/modules...${NC}"
            remove_boot_kernel "$kver"
        done
    fi
    rm -f /boot/*.old /boot/*.bak 2>/dev/null || true

    echo -e "${CYAN}Setting GRUB default entry: '${grub_entry}'${NC}"
    update-grub
    echo -e "${GREEN}==> Successfully set default boot kernel to ${name} (${krelease}) [GRUB_DEFAULT='${grub_entry}'].${NC}"
}

# ------------------------------------------------------------------------------
# Post-Install Hook (Tier Modules, Daemons & Runtime Libs)
# ------------------------------------------------------------------------------
run_post_install_hook() {
    local target="$1" kdir="$2"
    local cdir="${kdir%/linux}" mod

    for mod in tierinit kswapdrst colloid-mon; do
        if [ -d "${cdir}/${mod}" ]; then
            echo -e "${CYAN}Building ${mod}.ko for ${target}...${NC}"
            make -C "$kdir" M="${cdir}/${mod}" modules || true
        fi
    done
}

# ------------------------------------------------------------------------------
# Compile, Install, Build & GRUB Pipelines
# ------------------------------------------------------------------------------
compile_target() {
    local target="$1"
    local kdir krelease name
    IFS='|' read -r kdir krelease name <<< "$(get_kernel_meta "$target")"
    local dir="${kdir%/linux}"

    local script_name="compile.sh"
    [[ "$target" == *prefetch* ]] && script_name="compile-prefetch.sh"

    echo -e "\n${BLUE}====================================================${NC}"
    echo -e "${BLUE} Compiling ${name} Kernel ${NC}"
    echo -e "${BLUE}====================================================${NC}"
    if [ ! -f "${dir}/${script_name}" ]; then
        echo -e "${RED}Error: ${dir}/${script_name} not found.${NC}"
        exit 1
    fi
    clone_target "$target"
    echo -e "${CYAN}Running ${script_name}...${NC}"
    (cd "${dir}" && bash "${script_name}")
}

set_generic_default() {
    local krelease
    krelease="$(get_latest_generic_release)"
    set_grub_default "${krelease:-generic}" "Generic"
}

set_target_default() {
    local target="$1"
    local kdir krelease name
    IFS='|' read -r kdir krelease name <<< "$(get_kernel_meta "$target")"

    local tree_rel=""
    if [ -d "$kdir" ] && [ -f "$kdir/.config" ]; then
        tree_rel=$(make -s -C "$kdir" kernelrelease 2>/dev/null || true)
    fi
    if [ -z "$tree_rel" ] || [ "$tree_rel" != "$krelease" ] || \
       { [ ! -f "$kdir/arch/x86/boot/bzImage" ] && [ ! -f "$kdir/vmlinux" ]; }; then
        echo -e "${YELLOW}Source tree at ${kdir} holds '${tree_rel:-none}', which does not match '${krelease}'. Compiling '${target}' first...${NC}"
        compile_target "$target"
    fi

    if [ -d "$kdir" ] && [ -f "$kdir/.config" ]; then
        echo -e "${CYAN}Installing ${name} modules and kernel...${NC}"
        make -C "$kdir" modules_install
        make -C "$kdir" install
        echo -e "${CYAN}Updating initramfs for ${krelease}...${NC}"
        update-initramfs -u -k "${krelease}" || update-initramfs -c -k "${krelease}" || true
        run_post_install_hook "$target" "$kdir"
    fi
    set_grub_default "$krelease" "$name"
}

build_target() {
    compile_target "$1" && set_target_default "$1"
}

update_target_grub() {
    local target="$1"
    local kdir krelease name
    IFS='|' read -r kdir krelease name <<< "$(get_kernel_meta "$target")"

    if [ -f "/boot/vmlinuz-${krelease}" ]; then
        echo -e "${GREEN}Kernel '${krelease}' already installed in /boot. Skipping make install & updating GRUB only...${NC}"
        set_grub_default "$krelease" "$name"
    else
        echo -e "${YELLOW}Kernel '${krelease}' not found in /boot. Installing modules and kernel...${NC}"
        set_target_default "$target"
    fi
}

# ------------------------------------------------------------------------------
# Kernel Uninstallation & GRUB Cleaning
# ------------------------------------------------------------------------------
uninstall_target_files() {
    local target="$1"
    if [ "$target" == "generic" ]; then
        echo -e "${YELLOW}Notice: 'generic' is the official Ubuntu distribution kernel and will never be removed.${NC}"
        return 0
    fi

    local kdir krelease name
    IFS='|' read -r kdir krelease name <<< "$(get_kernel_meta "$target")"
    local target_dir="${kdir%/linux}"
    local base_target="${target_dir##*/}"

    echo -e "${YELLOW}Uninstalling ${name} kernel from /boot & /lib/modules...${NC}"
    remove_boot_kernel "$krelease"

    if [ "$target" == "$base_target" ]; then
        rm -rf "${target_dir}/linux" "${target_dir}/log" 2>/dev/null || true
    fi
    rm -f "${target_dir}"/tierinit/*.ko "${target_dir}"/kswapdrst/*.ko \
          "${target_dir}"/colloid-mon/*.ko "${target_dir}"/nomad_module/*.ko \
          "${target_dir}"/hook/*.so "${target_dir}/src/pact" 2>/dev/null || true
}

clean_kernel() {
    local target="$1"
    echo -e "\n${BLUE}====================================================${NC}"
    echo -e "${BLUE} Cleaning GRUB & Kernel: '${target}' ${NC}"
    echo -e "${BLUE}====================================================${NC}"

    if [ "$target" == "all" ]; then
        echo -e "${YELLOW}Purging all custom baseline kernels from /boot, /lib/modules, and removing all source trees...${NC}"
        local t
        for t in "${BASELINE_TARGETS[@]}"; do
            uninstall_target_files "$t"
        done
        [ -L /boot/vmlinuz ] && rm -f /boot/vmlinuz
        [ -L /boot/initrd.img ] && rm -f /boot/initrd.img
    elif [[ ! "$target" =~ ^(grub|clean_grub|old)$ ]]; then
        uninstall_target_files "$target"
    fi

    rm -f /boot/*.old /boot/*.bak 2>/dev/null || true

    echo -e "${CYAN}Removing ${GRUB_DROPIN} and updating GRUB configuration...${NC}"
    rm -f "$GRUB_DROPIN"
    [ -f /etc/default/grub.bak ] && cp /etc/default/grub.bak /etc/default/grub
    update-grub
    echo -e "${GREEN}==> GRUB cleaned successfully.${NC}"
}

# ------------------------------------------------------------------------------
# Main Entrypoint
# ------------------------------------------------------------------------------
main() {
    case "${1:-}" in
        ""|-h|--help|help) show_help; exit 0 ;;
        resolve_memmap)    resolve_memmap "${2:-gapbs_bc_kron}" "${3:-1:1}"; exit 0 ;;
        get_kernel_meta)   get_kernel_meta "${2:-}"; exit 0 ;;
    esac

    if [ "$EUID" -ne 0 ]; then
        echo -e "${YELLOW}Notice: Root privileges are required. Re-running with sudo...${NC}"
        exec sudo env PATH="$PATH" ROOT_DIR="$ROOT_DIR" bash "$0" "$@"
    fi

    # 1. Parse target & action
    TARGET="" ACTION="build" AUTO_REBOOT=false
    BENCHMARK="" RATIO="" CUSTOM_MEMMAP=""

    if [ "$1" == "clean_grub" ]; then
        TARGET="grub"; ACTION="clean"; shift
    else
        validate_kernel_target "$1" || exit 0
        TARGET="$1"; shift
        [[ $# -gt 0 && "$1" != -* ]] && { ACTION="$1"; shift; }
    fi

    # 2. Parse options
    while [ $# -gt 0 ]; do
        case "$1" in
            -r|--reboot)    AUTO_REBOOT=true; shift ;;
            -b|--benchmark) BENCHMARK="${2:?Error: $1 requires an argument.}"; shift 2 ;;
            -R|--ratio)     RATIO="${2:?Error: $1 requires an argument.}"; shift 2 ;;
            --memmap)       CUSTOM_MEMMAP="${2:?Error: $1 requires an argument.}"; shift 2 ;;
            *)              echo -e "${RED}Error: Unknown option '$1'.${NC}\n"; show_help; exit 1 ;;
        esac
    done

    # 3. Execute action
    local -a targets=("$TARGET")
    [ "$TARGET" == "all" ] && targets=("${BASELINE_TARGETS[@]}")

    case "$ACTION" in
        clean)
            clean_kernel "$TARGET" ;;
        compile_only)
            [ "$TARGET" == "generic" ] && { echo -e "${GREEN}==> Target 'generic' requires no compilation.${NC}"; return 0; }
            for t in "${targets[@]}"; do compile_target "$t"; done
            echo -e "\n${GREEN}==> Kernel compilation completed for '${TARGET}'.${NC}"
            return 0 ;;
        update_grub)
            [ "$TARGET" == "generic" ] && set_generic_default || { for t in "${targets[@]}"; do update_target_grub "$t"; done; } ;;
        install)
            [ "$TARGET" == "generic" ] && set_generic_default || { for t in "${targets[@]}"; do set_target_default "$t"; done; } ;;
        build)
            [ "$TARGET" == "generic" ] && set_generic_default || { for t in "${targets[@]}"; do build_target "$t"; done; } ;;
        *)
            echo -e "${RED}Error: Unknown action '${ACTION}'.${NC}\n"; show_help; exit 1 ;;
    esac

    # 4. Optional reboot
    if [ "$AUTO_REBOOT" = true ]; then
        echo -e "\n${GREEN}Auto-reboot requested. Rebooting in 3 seconds...${NC}"
        sleep 3
        systemctl reboot -i || reboot
    elif [ -t 0 ]; then
        read -rp $'\nKernel task completed. Reboot into default kernel now? (y/N): ' answer
        [[ "$answer" =~ ^[Yy]$ ]] && { echo -e "${GREEN}Rebooting system...${NC}"; systemctl reboot -i || reboot; }
    fi
}

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && main "$@"
