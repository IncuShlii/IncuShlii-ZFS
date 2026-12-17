#!/usr/bin/env bash
# ============================================================================
# ZFS 预编译模块打包工具
# 在 Debian 编译机上运行，可为多个内核版本编译 ZFS 模块并打包
#
# 用法:
#   交互式菜单: sudo bash zfs-builder.sh
#   命令行模式: sudo bash zfs-builder.sh --all
#
# 产出: ./output/zfs-modules-<内核版本>.tar.gz
# ============================================================================
set -euo pipefail

# ========================== 颜色定义 ==========================
readonly RED='\033[1;31m'
readonly GREEN='\033[1;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[1;34m'
readonly CYAN='\033[1;36m'
readonly BOLD='\033[1m'
readonly DIM='\033[2m'
readonly NC='\033[0m'

# ========================== 全局变量 ==========================
ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)
OUTPUT_DIR="$(pwd)/output"
KERNEL_LIST=()         # 可用内核版本缓存
TARGET_KERNELS=()      # 选中要编译的内核版本
CLI_MODE=""            # 命令行模式（空 = 交互式）
ASSUME_YES=false       # 非交互模式自动确认
FAIL_ON_ERROR=false    # 有失败时以非零状态退出，适合 CI 使用
SKIP_PACKAGES_FILE="${SKIP_PACKAGES_FILE:-}"  # 已有 Release 资产名列表，每行一个文件名

# ========================== 工具函数 ==========================
log()   { echo -e "${GREEN}[✓]${NC} $1"; }
info()  { echo -e "${BLUE}[i]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[✗]${NC} $1"; }
step()  { echo -e "\n${CYAN}[▶]${NC} ${BOLD}$1${NC}"; }

divider() {
    echo -e "${DIM}────────────────────────────────────────────────────${NC}"
}

get_zfs_dkms_version() {
    local ver=""

    # 1. 优先从 /usr/src/zfs-* 源码目录获取（安装 zfs-dkms 后必定存在，最直接可靠）
    ver=$(find /usr/src -maxdepth 1 -type d -name "zfs-*" 2>/dev/null | head -n1 | sed -E 's|.*/zfs-||' || true)
    if [[ -n "$ver" ]]; then
        echo "$ver"
        return 0
    fi

    # 2. 从 dpkg-query 查询已安装的 zfs-dkms 版本
    ver=$(dpkg-query -W -f='${Version}' zfs-dkms 2>/dev/null | sed -E 's/^[0-9]+://' | cut -d- -f1 || true)
    if [[ -n "$ver" ]]; then
        echo "$ver"
        return 0
    fi

    # 3. 回退到 dkms status
    dkms status 2>/dev/null \
        | awk -F'[/, ]+' '$1 == "zfs" { for (i = 2; i <= NF; i++) if ($i ~ /^[0-9][0-9A-Za-z.+:~_-]*:?$/) { sub(/:$/, "", $i); print $i; exit } }' \
        | head -n1 || true
}

package_in_skip_list() {
    local package_file="$1"

    [[ -n "$SKIP_PACKAGES_FILE" && -f "$SKIP_PACKAGES_FILE" ]] || return 1
    grep -Fxq -- "$package_file" "$SKIP_PACKAGES_FILE"
}

run_logged() {
    local description="$1"
    shift

    local log_file
    log_file=$(mktemp /tmp/zfs-build.XXXXXX.log)

    "$@" >"$log_file" 2>&1 &
    local pid=$!
    local start_time=$SECONDS
    local next_report=60
    local elapsed

    while kill -0 "$pid" 2>/dev/null; do
        sleep 5
        kill -0 "$pid" 2>/dev/null || break

        elapsed=$(( SECONDS - start_time ))
        if (( elapsed >= next_report )); then
            echo -e "${DIM}  ${description} 仍在运行，已耗时 ${elapsed} 秒...${NC}"
            if [[ -s "$log_file" ]]; then
                tail -n 8 "$log_file" | sed 's/^/    /'
            fi
            next_report=$(( next_report + 60 ))
        fi
    done

    local rc=0
    wait "$pid" || rc=$?

    if [[ "$rc" -eq 0 ]]; then
        rm -f "$log_file"
        return 0
    fi

    error "${description} 失败 (退出码: ${rc})"
    if [[ -s "$log_file" ]]; then
        echo -e "${DIM}  ---- ${description} 输出开始 ----${NC}"
        tail -n 80 "$log_file"
        echo -e "${DIM}  ---- ${description} 输出结束 ----${NC}"
    fi
    rm -f "$log_file"
    return "$rc"
}

print_dkms_make_log() {
    local zfs_ver="$1"
    local kernel_ver="$2"
    local log_file

    log_file=$(find "/var/lib/dkms/zfs/${zfs_ver}" -type f -name make.log 2>/dev/null \
        | grep -F "/${kernel_ver}/" \
        | head -n1 || true)

    [[ -n "$log_file" && -f "$log_file" ]] || return 0

    echo -e "${DIM}  ---- DKMS make.log: ${log_file} ----${NC}"
    tail -n 120 "$log_file"
    echo -e "${DIM}  ---- DKMS make.log 结束 ----${NC}"
}

with_dkms_autoinstall_disabled() {
    local flag="/etc/dkms/no-autoinstall"
    local created=false
    local rc=0

    mkdir -p /etc/dkms
    if [[ ! -e "$flag" ]]; then
        : > "$flag"
        created=true
    fi

    "$@" || rc=$?

    if [[ "$created" == "true" ]]; then
        rm -f "$flag"
    fi

    return "$rc"
}

supported_kernel_flavors() {
    case "$ARCH" in
        amd64|arm64)
            printf "%s, cloud-%s" "$ARCH" "$ARCH"
            ;;
        *)
            printf "%s" "$ARCH"
            ;;
    esac
}

is_supported_kernel_version() {
    local kver="$1"
    local stem tail

    # 必须是具体内核版本 (X.Y.Z...)，排除 6.12-amd64 这类缺少 ABI/patch 版本的元包
    [[ "$kver" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || return 1

    case "$ARCH" in
        amd64|arm64)
            if [[ "$kver" == *"-cloud-${ARCH}" ]]; then
                return 0
            fi

            [[ "$kver" == *"-${ARCH}" ]] || return 1

            stem="${kver%-${ARCH}}"
            if [[ "$stem" != *"-"* ]]; then
                return 0
            fi

            tail="${stem##*-}"
            [[ "$tail" =~ ^[0-9]+$ ]]
            ;;
        *)
            return 1
            ;;
    esac
}

kernel_requires_backports_zfs() {
    local kver="$1"
    local codename="${2:-}"
    if [[ -z "$codename" && -f /etc/os-release ]]; then
        codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
    fi

    local major minor
    major=$(echo "$kver" | cut -d. -f1)
    minor=$(echo "$kver" | cut -d. -f2 | cut -d- -f1 | cut -d+ -f1)
    [[ "$major" =~ ^[0-9]+$ ]] || return 1

    case "$codename" in
        bookworm)
            # Debian 12 (bookworm) 默认 6.1 内核；6.2+ 来自 bookworm-backports
            if [[ "$minor" =~ ^[0-9]+$ ]]; then
                if (( major > 6 || (major == 6 && minor >= 2) )); then
                    return 0
                fi
            fi
            ;;
        trixie)
            # Debian 13 (trixie) 默认就是 6.12+ 内核，源内已包含兼容的 zfs-dkms，无需 backports
            return 1
            ;;
        *)
            # 其他发行版默认根据版本判断
            if [[ "$minor" =~ ^[0-9]+$ ]]; then
                if (( major > 6 || (major == 6 && minor >= 2) )); then
                    return 0
                fi
            fi
            ;;
    esac
    return 1
}

# ========================== 显示横幅 ==========================
show_banner() {
    clear 2>/dev/null || true
    echo ""
    echo -e "${CYAN}  ╔══════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}  ║                                                  ║${NC}"
    echo -e "${CYAN}  ║        ${BOLD}ZFS 预编译模块打包工具${NC}${CYAN}                   ║${NC}"
    echo -e "${CYAN}  ║        ${DIM}Multi-Kernel ZFS Module Builder${NC}${CYAN}            ║${NC}"
    echo -e "${CYAN}  ║                                                  ║${NC}"
    echo -e "${CYAN}  ╚══════════════════════════════════════════════════╝${NC}"
    echo ""
}

# ========================== 环境检查 ==========================
check_environment() {
    if [[ "$EUID" -ne 0 ]]; then
        error "请以 root 权限运行此脚本"
        echo -e "  ${DIM}用法: sudo bash $0${NC}"
        exit 1
    fi

    if [[ ! -f /etc/os-release ]]; then
        error "无法检测操作系统"
        exit 1
    fi

    source /etc/os-release
    if [[ "${ID:-}" != "debian" || ! "${VERSION_CODENAME:-}" =~ ^(bookworm|trixie)$ ]]; then
        error "此脚本仅支持 Debian 12 / 13（当前: ${ID:-unknown}）"
        exit 1
    fi
}

# ========================== 显示系统信息 ==========================
show_system_info() {
    source /etc/os-release 2>/dev/null || true

    divider
    echo -e "  ${BOLD}编译机信息${NC}"
    divider
    echo -e "  操作系统  :  ${GREEN}Debian ${VERSION_ID:-?}${NC} (${VERSION_CODENAME:-?})"
    echo -e "  当前内核  :  ${GREEN}$(uname -r)${NC}"
    echo -e "  系统架构  :  ${GREEN}${ARCH}${NC}"
    echo -e "  输出目录  :  ${GREEN}${OUTPUT_DIR}${NC}"

    # 检查已生成的预编译包
    if [[ -d "$OUTPUT_DIR" ]]; then
        local pkg_count
        pkg_count=$(find "$OUTPUT_DIR" -name "zfs-modules-*.tar.gz" 2>/dev/null | wc -l)
        if [[ "$pkg_count" -gt 0 ]]; then
            echo -e "  已有产出  :  ${YELLOW}${pkg_count} 个预编译包${NC}"
        else
            echo -e "  已有产出  :  ${DIM}无${NC}"
        fi
    else
        echo -e "  已有产出  :  ${DIM}无${NC}"
    fi

    # 检查编译基础是否就绪
    if command -v dkms &>/dev/null && dpkg -l build-essential 2>/dev/null | grep -q '^ii'; then
        echo -e "  编译环境  :  ${GREEN}已就绪${NC}"
    else
        echo -e "  编译环境  :  ${DIM}未安装（首次编译时自动安装）${NC}"
    fi

    divider
    echo ""
}

# ========================== 获取可用内核列表 ==========================
refresh_kernel_list() {
    info "查询可用的内核版本..."
    info "仅保留内核 flavor: $(supported_kernel_flavors)"
    apt-get update -qq 2>/dev/null

    KERNEL_LIST=()
    local headers
    local ignored=0
    headers=$(apt-cache search --names-only '^linux-headers-[0-9]' 2>/dev/null \
        | awk '{print $1}' \
        | sed 's/^linux-headers-//' \
        | grep -Ev '(^|-)common($|-)|-dbg$|-dbgsym$|-all(-|$)' \
        | sort -V || true)

    while IFS= read -r kver; do
        [[ -z "$kver" ]] && continue
        if is_supported_kernel_version "$kver"; then
            KERNEL_LIST+=("$kver")
        else
            ignored=$((ignored + 1))
        fi
    done <<< "$headers"

    log "找到 ${#KERNEL_LIST[@]} 个可用内核版本"
    if [[ "$ignored" -gt 0 ]]; then
        info "已过滤 ${ignored} 个非目标内核 flavor"
    fi
}

# ========================== 显示内核版本列表 ==========================
show_kernel_list() {
    if [[ ${#KERNEL_LIST[@]} -eq 0 ]]; then
        refresh_kernel_list
    fi

    local current
    current=$(uname -r)

    echo ""
    divider
    echo -e "  ${BOLD}可用的内核版本（共 ${#KERNEL_LIST[@]} 个）${NC}"
    divider

    local i
    for i in "${!KERNEL_LIST[@]}"; do
        local kver="${KERNEL_LIST[$i]}"
        local num=$((i + 1))

        # 检查是否已有预编译包
        local has_pkg=""
        if [[ -f "${OUTPUT_DIR}/zfs-modules-${kver}.tar.gz" ]]; then
            has_pkg="  ${GREEN}[已编译]${NC}"
        fi

        # 标记当前内核
        if [[ "$kver" == "$current" ]]; then
            printf "    ${CYAN}%2d)${NC}  ${GREEN}%-40s${NC} ${YELLOW}← 当前内核${NC}%b\n" "$num" "$kver" "$has_pkg"
        else
            printf "    ${CYAN}%2d)${NC}  %-40s%b\n" "$num" "$kver" "$has_pkg"
        fi
    done

    divider
    echo ""
}

# ========================== 显示已编译的包 ==========================
show_packages() {
    echo ""
    divider
    echo -e "  ${BOLD}已生成的预编译包${NC}"
    divider

    if [[ ! -d "$OUTPUT_DIR" ]]; then
        echo -e "  ${DIM}暂无产出文件${NC}"
        divider
        echo ""
        return
    fi

    local count=0
    for f in "${OUTPUT_DIR}"/zfs-modules-*.tar.gz; do
        [[ -f "$f" ]] || continue
        count=$((count + 1))

        local fname
        fname=$(basename "$f")
        local fsize
        fsize=$(du -h "$f" | awk '{print $1}')
        local fdate
        fdate=$(date -r "$f" "+%Y-%m-%d %H:%M" 2>/dev/null || echo "?")
        local fmd5
        fmd5=$(md5sum "$f" 2>/dev/null | awk '{print $1}' || echo "?")

        # 提取内核版本
        local kver="${fname#zfs-modules-}"
        kver="${kver%.tar.gz}"

        echo -e "  ${GREEN}✓${NC}  ${BOLD}${fname}${NC}"
        echo -e "     内核: ${kver}  |  大小: ${fsize}  |  日期: ${fdate}"
        echo -e "     MD5:  ${DIM}${fmd5}${NC}"
        echo ""
    done

    if [[ "$count" -eq 0 ]]; then
        echo -e "  ${DIM}暂无产出文件${NC}"
    else
        echo -e "  共 ${GREEN}${count}${NC} 个预编译包"
    fi

    divider
    echo ""
}

# ========================== 主菜单 ==========================
show_menu() {
    echo -e "  ${BOLD}请选择操作：${NC}"
    echo ""
    echo -e "    ${CYAN}1)${NC}  编译当前内核版本  ${DIM}─  快速编译 $(uname -r)${NC}"
    echo -e "    ${CYAN}2)${NC}  选择内核版本编译  ${DIM}─  从列表中选择${NC}"
    echo -e "    ${CYAN}3)${NC}  编译所有可用版本  ${DIM}─  批量全部编译${NC}"
    echo ""
    echo -e "    ${CYAN}4)${NC}  查看可用内核版本"
    echo -e "    ${CYAN}5)${NC}  查看已编译的包"
    echo -e "    ${CYAN}6)${NC}  查看编译机信息"
    echo -e "    ${CYAN}0)${NC}  退出"
    echo ""
    echo -ne "  ${BOLD}请输入选项 [0-6]: ${NC}"
}

# ========================== 选择内核版本 ==========================
select_kernels() {
    if [[ ${#KERNEL_LIST[@]} -eq 0 ]]; then
        refresh_kernel_list
    fi

    if [[ ${#KERNEL_LIST[@]} -eq 0 ]]; then
        error "未找到任何可用的内核版本"
        return 1
    fi

    show_kernel_list

    echo -e "  ${DIM}输入编号选择要编译的版本，多个用空格分隔${NC}"
    echo -e "  ${DIM}输入 A 编译全部，输入 0 返回菜单${NC}"
    echo ""
    echo -ne "  ${BOLD}请选择: ${NC}"
    read -r selection

    if [[ "$selection" == "0" ]]; then
        return 1
    fi

    TARGET_KERNELS=()

    if [[ "$selection" =~ ^[aA]$ ]]; then
        TARGET_KERNELS=("${KERNEL_LIST[@]}")
        return 0
    fi

    for num in $selection; do
        if [[ "$num" =~ ^[0-9]+$ ]] && [[ "$num" -ge 1 ]] && [[ "$num" -le "${#KERNEL_LIST[@]}" ]]; then
            TARGET_KERNELS+=("${KERNEL_LIST[$((num - 1))]}")
        else
            warn "忽略无效编号: ${num}"
        fi
    done

    if [[ ${#TARGET_KERNELS[@]} -eq 0 ]]; then
        warn "未选择任何内核版本"
        return 1
    fi

    return 0
}

# ========================== 安装编译基础 ==========================
install_build_base() {
    step "安装编译基础环境..."

    export DEBIAN_FRONTEND=noninteractive

    # 确保 contrib 源已启用
    local contrib_modified=false
    local codename=""
    if [[ -f /etc/os-release ]]; then
        codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
    fi

    if [[ -f /etc/apt/sources.list.d/debian.sources ]]; then
        if ! grep -E '^\s*Components:.*\bcontrib\b' /etc/apt/sources.list.d/debian.sources &>/dev/null; then
            info "在 debian.sources 中启用 contrib 组件..."
            sed -i -E '/^Components:/ { /(^| )contrib( |$)/! s/$/ contrib/ }' \
                /etc/apt/sources.list.d/debian.sources 2>/dev/null || true
            contrib_modified=true
        fi
    fi
    if [[ -f /etc/apt/sources.list ]]; then
        if ! grep -E '^\s*deb\s+.*\bcontrib\b' /etc/apt/sources.list &>/dev/null; then
            info "在 sources.list 中启用 contrib 组件..."
            sed -i '/^deb.*main/ { /contrib/! s/main/main contrib/ }' \
                /etc/apt/sources.list 2>/dev/null || true
            contrib_modified=true
        fi
    fi

    # 检查是否需要 backports 支持 (Linux 6.2+ 内核)
    local need_backports_zfs=false
    for k in "${TARGET_KERNELS[@]}"; do
        if kernel_requires_backports_zfs "$k" "$codename"; then
            need_backports_zfs=true
            break
        fi
    done

    if [[ "$need_backports_zfs" == "true" && -n "$codename" ]]; then
        if [[ ! -f /etc/apt/sources.list.d/backports.list ]] && ! grep -rq "${codename}-backports" /etc/apt/sources.list* 2>/dev/null; then
            info "目标内核包含 Linux 6.2+，启用 ${codename}-backports 源..."
            echo "deb http://deb.debian.org/debian ${codename}-backports main contrib" > /etc/apt/sources.list.d/backports.list
            contrib_modified=true
        fi
    fi

    # 无论是否修改，都必须确保在纯净 Docker 容器中更新 APT 软件包索引
    info "更新 APT 软件包索引..."
    if ! apt-get update -qq; then
        warn "APT 更新出现警告或部分源失败，继续尝试安装依赖..."
    fi

    # 安装编译工具链及必要依赖
    # kmod: 提供 depmod (dkms install 必须) 和 modinfo
    # dwarves: 提供 pahole (Linux 6.x+ BTF 生成必须)
    # bc, libelf-dev, libssl-dev: 内核模块构建标准依赖
    info "安装编译工具链及内核构建依赖..."
    if ! run_logged "安装构建依赖包" apt-get install -y -qq build-essential dkms kmod dwarves bc libelf-dev libssl-dev; then
        error "编译基础依赖包安装失败"
        return 1
    fi
    log "编译工具链与内核依赖就绪"

    # 安装 ZFS DKMS 源码
    if [[ "$need_backports_zfs" == "true" && -n "$codename" ]]; then
        info "目标内核包含 Linux 6.2+，从 ${codename}-backports 安装兼容的 zfs-dkms..."
        if ! run_logged "安装 zfs-dkms (${codename}-backports)" apt-get install -y -qq -t "${codename}-backports" zfs-dkms; then
            warn "从 backports 安装失败，回退尝试默认源..."
            run_logged "安装 zfs-dkms" apt-get install -y -qq zfs-dkms || true
        fi
    else
        info "安装 ZFS DKMS 源码包..."
        if ! run_logged "安装 zfs-dkms" apt-get install -y -qq zfs-dkms; then
            error "zfs-dkms 安装失败，请确认 Debian contrib 源可用"
            return 1
        fi
    fi

    # 兼容处理：部分新版 DKMS (如 DKMS 3.1+) 对 AUTOINSTALL="Y" 大小写敏感
    for dkms_conf in /usr/src/zfs-*/dkms.conf; do
        if [[ -f "$dkms_conf" ]] && grep -q 'AUTOINSTALL="Y"' "$dkms_conf" 2>/dev/null; then
            info "修正 ${dkms_conf} 中 AUTOINSTALL 配置..."
            sed -i 's/AUTOINSTALL="Y"/AUTOINSTALL="yes"/' "$dkms_conf" 2>/dev/null || true
        fi
    done

    local zfs_ver
    zfs_ver=$(get_zfs_dkms_version || true)
    zfs_ver=${zfs_ver:-?}
    log "ZFS DKMS 源码版本: ${zfs_ver}"
}

# ========================== 为单个内核编译 ==========================
build_for_kernel() {
    local kernel_ver="$1"
    local index="$2"
    local total="$3"
    local package_name="zfs-modules-${kernel_ver}"
    local package_file="${package_name}.tar.gz"

    echo ""
    divider
    echo -e "  ${BOLD}编译 [${index}/${total}]${NC}  内核: ${GREEN}${kernel_ver}${NC}"
    divider

    # 检查是否已有包
    if [[ -f "${OUTPUT_DIR}/${package_file}" ]]; then
        info "已存在预编译包，跳过（如需重新编译请先删除旧包）"
        return 2
    fi
    if package_in_skip_list "$package_file"; then
        info "Release 中已存在 ${package_file}，跳过"
        return 2
    fi

    # 安装对应的内核头文件
    local codename=""
    if [[ -f /etc/os-release ]]; then
        codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
    fi
    local -a apt_target_args=()
    if kernel_requires_backports_zfs "$kernel_ver" "$codename" && [[ -n "$codename" ]]; then
        apt_target_args=(-t "${codename}-backports")
        # 确保已安装匹配该内核的 backports zfs-dkms (例如在交互式菜单先编 6.1 后编 6.12 的情况)
        local current_zfs_ver
        current_zfs_ver=$(get_zfs_dkms_version || true)
        if [[ -z "$current_zfs_ver" ]] || [[ "$current_zfs_ver" =~ ^2\.[01]\. ]]; then
            info "升级 zfs-dkms 到 ${codename}-backports 以支持 ${kernel_ver}..."
            run_logged "升级 zfs-dkms (${codename}-backports)" apt-get install -y -qq -t "${codename}-backports" zfs-dkms || true
        fi
    fi

    info "安装 linux-headers-${kernel_ver}..."
    if ! run_logged "安装 linux-headers-${kernel_ver}" with_dkms_autoinstall_disabled apt-get install -y -qq "${apt_target_args[@]}" "linux-headers-${kernel_ver}"; then
        local header_zfs_ver
        header_zfs_ver=$(get_zfs_dkms_version || true)
        if [[ -n "$header_zfs_ver" ]]; then
            print_dkms_make_log "$header_zfs_ver" "$kernel_ver"
        fi
        return 1
    fi

    # 获取 ZFS DKMS 版本号
    local zfs_ver
    zfs_ver=$(get_zfs_dkms_version || true)
    if [[ -z "$zfs_ver" ]]; then
        error "无法获取 ZFS DKMS 版本号"
        return 1
    fi

    # DKMS 编译
    info "DKMS 编译 ZFS ${zfs_ver} → ${kernel_ver}..."
    local start_time=$SECONDS

    dkms remove "zfs/${zfs_ver}" -k "$kernel_ver" 2>/dev/null || true
    if ! run_logged "DKMS build zfs/${zfs_ver} for ${kernel_ver}" dkms build "zfs/${zfs_ver}" -k "$kernel_ver"; then
        print_dkms_make_log "$zfs_ver" "$kernel_ver"
        return 1
    fi
    if ! run_logged "DKMS install zfs/${zfs_ver} for ${kernel_ver}" dkms install "zfs/${zfs_ver}" -k "$kernel_ver"; then
        print_dkms_make_log "$zfs_ver" "$kernel_ver"
        return 1
    fi

    local elapsed=$(( SECONDS - start_time ))
    info "编译耗时: ${elapsed} 秒"

    # 查找模块文件
    local found_dir=""
    local search_dirs=(
        "/lib/modules/${kernel_ver}/updates/dkms"
        "/lib/modules/${kernel_ver}/extra"
    )
    for dir in "${search_dirs[@]}"; do
        if [[ -d "$dir" ]] && find "$dir" -name "zfs.ko*" 2>/dev/null | grep -q .; then
            found_dir="$dir"
            break
        fi
    done
    if [[ -z "$found_dir" ]]; then
        found_dir=$(find "/lib/modules/${kernel_ver}" -name "zfs.ko*" -printf '%h\n' 2>/dev/null | head -n1 || true)
    fi
    if [[ -z "$found_dir" ]]; then
        error "编译后未找到模块文件"
        return 1
    fi

    # 打包
    local pack_tmp
    pack_tmp=$(mktemp -d /tmp/zfs-pack.XXXXXX)
    local pack_dir="${pack_tmp}/${package_name}"
    mkdir -p "${pack_dir}/modules"

    find "$found_dir" -name "*.ko*" -type f -exec cp {} "${pack_dir}/modules/" \;

    local ko_count
    ko_count=$(find "${pack_dir}/modules" -name "*.ko*" -type f | wc -l)
    local rel_path="${found_dir#/lib/modules/${kernel_ver}/}"

    local zfs_modver
    zfs_modver=$(modinfo "${pack_dir}/modules/"zfs.ko* 2>/dev/null | awk '/^version:/ {print $2}' | head -n1 || echo "$zfs_ver")

    # 元数据
    cat > "${pack_dir}/metadata.txt" <<META
# ZFS 预编译模块元数据
kernel_version=${kernel_ver}
architecture=${ARCH}
debian_version=$(cat /etc/debian_version 2>/dev/null || echo "unknown")
debian_codename=${VERSION_CODENAME:-unknown}
module_path=${rel_path}
zfs_version=${zfs_modver}
build_date=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
module_count=${ko_count}
META

    mkdir -p "$OUTPUT_DIR"
    tar -czf "${OUTPUT_DIR}/${package_name}.tar.gz" -C "$pack_tmp" "${package_name}/"
    chmod -R a+rX "$OUTPUT_DIR" 2>/dev/null || true

    local file_size
    file_size=$(du -h "${OUTPUT_DIR}/${package_name}.tar.gz" | awk '{print $1}')

    rm -rf "$pack_tmp" 2>/dev/null || true

    log "完成: ${package_name}.tar.gz (${file_size}, ${ko_count} 个模块)"
    return 0
}

# ========================== 执行编译 ==========================
do_build() {
    local total=${#TARGET_KERNELS[@]}
    local -a build_targets=()
    local success=0
    local skipped=0
    local failed=0

    # 显示编译计划
    echo ""
    divider
    echo -e "  ${BOLD}编译计划（共 ${total} 个内核版本）${NC}"
    divider
    for kver in "${TARGET_KERNELS[@]}"; do
        local package_file="zfs-modules-${kver}.tar.gz"
        if [[ -f "${OUTPUT_DIR}/${package_file}" ]]; then
            echo -e "    ${YELLOW}•${NC}  ${kver}  ${DIM}(已有本地产物，将跳过)${NC}"
            skipped=$((skipped + 1))
        elif package_in_skip_list "$package_file"; then
            echo -e "    ${YELLOW}•${NC}  ${kver}  ${DIM}(Release 已有，将跳过)${NC}"
            skipped=$((skipped + 1))
        else
            echo -e "    ${CYAN}•${NC}  ${kver}"
            build_targets+=("$kver")
        fi
    done
    divider
    echo ""
    local confirm
    if [[ "$ASSUME_YES" == "true" ]]; then
        confirm="y"
        info "已启用自动确认"
    else
        echo -ne "  ${BOLD}确认开始编译？${NC}[y/N]: "
        read -r confirm || confirm=""
    fi
    [[ "$confirm" =~ ^[yY]$ ]] || { info "已取消"; return; }

    if [[ ${#build_targets[@]} -eq 0 ]]; then
        info "没有需要新编译的内核版本"
    else
        # 安装编译基础
        install_build_base

        # 逐个编译
        local i=0
        local build_total=${#build_targets[@]}

        for kernel_ver in "${build_targets[@]}"; do
            i=$((i + 1))
            if build_for_kernel "$kernel_ver" "$i" "$build_total"; then
                success=$((success + 1))
            else
                local rc=$?
                if [[ "$rc" -eq 2 ]]; then
                    skipped=$((skipped + 1))
                else
                    failed=$((failed + 1))
                    warn "跳过失败的版本，继续..."
                fi
            fi
        done
    fi

    # 结果
    echo ""
    echo -e "${GREEN}  ╔══════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}  ║                                                  ║${NC}"
    echo -e "${GREEN}  ║          ✓  编译完成                             ║${NC}"
    echo -e "${GREEN}  ║                                                  ║${NC}"
    echo -e "${GREEN}  ╚══════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  新编译: ${GREEN}${success}${NC}  |  跳过: ${YELLOW}${skipped}${NC}  |  失败: ${RED}${failed}${NC}  |  总计: ${total}"
    echo ""

    show_packages

    divider
    echo -e "  ${BOLD}后续操作：${NC}"
    echo ""
    echo -e "  1. 将 ${CYAN}output/${NC} 目录中的文件拉回本地"
    echo -e "  2. 在 GitHub 仓库创建或更新 Release（Tag: ${CYAN}Debian-ZFS${NC}）"
    echo -e "  3. 将所有 .tar.gz 文件上传为 Release Assets"
    echo -e "  4. 更新 Incudal.sh 中的 ${CYAN}ZFS_PREBUILT_URL${NC} 地址"
    divider
    echo ""

    if [[ "$failed" -gt 0 && "$FAIL_ON_ERROR" == "true" ]]; then
        return 1
    fi
}

# ========================== CLI 参数解析 ==========================
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --all|-a)
                CLI_MODE="all"; shift ;;
            --list|-l)
                CLI_MODE="list"; shift ;;
            --yes|-y)
                ASSUME_YES=true; shift ;;
            --ci)
                ASSUME_YES=true
                FAIL_ON_ERROR=true
                shift ;;
            --kernel|-k)
                if [[ $# -lt 2 || "${2:-}" == -* ]]; then
                    error "--kernel 需要指定内核版本"
                    exit 1
                fi
                CLI_MODE="specific"
                TARGET_KERNELS+=("$2"); shift 2 ;;
            --help|-h)
                echo "用法: sudo bash $0 [选项]"
                echo ""
                echo "选项:"
                echo "  (无参数)              进入交互式菜单"
                echo "  --all, -a             编译所有可用内核版本"
                echo "  --kernel, -k <VER>    编译指定内核版本（可多次使用）"
                echo "  --list, -l            列出可用内核版本"
                echo "  --yes, -y             自动确认，适合 CI 使用"
                echo "  --ci                  CI 模式：自动确认，任一目标失败则返回非零状态"
                echo "  --help, -h            显示帮助"
                exit 0 ;;
            *)
                error "未知参数: $1"; exit 1 ;;
        esac
    done
}

# ========================== 主流程 ==========================
main() {
    parse_args "$@"
    show_banner
    check_environment

    # CLI 快捷模式
    case "$CLI_MODE" in
        list)
            refresh_kernel_list
            show_kernel_list
            exit 0
            ;;
        all)
            refresh_kernel_list
            TARGET_KERNELS=("${KERNEL_LIST[@]}")
            do_build
            exit 0
            ;;
        specific)
            do_build
            exit 0
            ;;
    esac

    # ---- 交互式菜单循环 ----
    show_system_info

    while true; do
        show_menu
        read -r choice
        echo ""

        case "$choice" in
            1)
                # 编译当前内核
                TARGET_KERNELS=("$(uname -r)")
                do_build
                ;;
            2)
                # 选择内核版本
                if select_kernels; then
                    do_build
                fi
                ;;
            3)
                # 编译全部
                if [[ ${#KERNEL_LIST[@]} -eq 0 ]]; then
                    refresh_kernel_list
                fi
                if [[ ${#KERNEL_LIST[@]} -eq 0 ]]; then
                    error "未找到可用的内核版本"
                    continue
                fi
                TARGET_KERNELS=("${KERNEL_LIST[@]}")
                do_build
                ;;
            4)
                # 查看可用内核
                if [[ ${#KERNEL_LIST[@]} -eq 0 ]]; then
                    refresh_kernel_list
                fi
                show_kernel_list
                ;;
            5)
                # 查看已编译的包
                show_packages
                ;;
            6)
                # 查看系统信息
                show_system_info
                ;;
            0)
                info "再见！"
                exit 0
                ;;
            *)
                warn "无效选项，请重新选择"
                ;;
        esac
    done
}

main "$@"
