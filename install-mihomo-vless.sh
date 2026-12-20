#!/usr/bin/env bash
# Alpine 最小镜像请先执行：apk add --no-cache bash curl
if [ -z "${BASH_VERSION:-}" ]; then
    printf '%s\n' '请使用 bash 运行；Alpine 请先执行 apk add --no-cache bash curl。' >&2
    exit 1
fi
set -Eeuo pipefail

# ============================================================
# mihomo VLESS Reality 一键服务端
#
# 不带参数运行 = 进入交互菜单。
#
# 也支持直接用子命令（便于脚本化调用）：
#   install
#   status
#   info
#   diagnose
#   restart
#   add-user <username>
#   del-user <username>
#   list-user
#   uninstall
#   menu
#
# 默认：
#   Port = 随机高位端口（20000-60000）
#   SNI  = www.apple.com
#   DEST = www.apple.com:443
#
# 自定义：
#   SNI=www.microsoft.com \
#   DEST=www.microsoft.com:443 \
#   bash install-mihomo-vless.sh
#
# ============================================================

export DEBIAN_FRONTEND=noninteractive

SCRIPT_VERSION="1.4.0"
SNELL_VERSION="5.0.1"
SNELL_BACKEND="standalone"
OS_ID=""
OS_NAME=""
INIT_SYSTEM=""
LOG_DIR="/var/log/mihomo"

BIN="/usr/local/bin/mihomo"
CONF_DIR="/etc/mihomo"
CONF_FILE="${CONF_DIR}/config.yaml"
USERS_FILE="${CONF_DIR}/users"
INFO_FILE="${CONF_DIR}/node-info"
SERVER_ENV="${CONF_DIR}/server.env"
CLIENT_DIR="${CONF_DIR}/clients"
SNELL_BIN="/usr/local/bin/snell-server"
SNELL_CONF_DIR="/etc/snell"
SNELL_CONF_FILE="${SNELL_CONF_DIR}/snell-server.conf"
SNELL_SERVICE_FILE="/etc/systemd/system/snell.service"

SERVICE_FILE="/etc/systemd/system/mihomo.service"

PORT="${PORT:-}"
TUIC_PORT="${TUIC_PORT:-}"
SNELL_PORT="${SNELL_PORT:-}"
SNI="${SNI:-www.apple.com}"
DEST="${DEST:-${SNI}:443}"
TUIC_UUID="${TUIC_UUID:-}"
TUIC_PASSWORD="${TUIC_PASSWORD:-}"
SNELL_PSK="${SNELL_PSK:-}"
TUIC_CERT="${CONF_DIR}/tuic-cert.pem"
TUIC_KEY="${CONF_DIR}/tuic-key.pem"

# 记录"用户显式用环境变量指定"的端口。
# server.env 载入之后要把它们盖回来，保证环境变量优先级最高。
ENV_PORT="${PORT}"
ENV_TUIC_PORT="${TUIC_PORT}"
ENV_SNELL_PORT="${SNELL_PORT}"

# 可重复调用版本：菜单每次回到主界面都会刷新，
# 否则安装/卸载之后界面上显示的还是旧端口。
refresh_settings() {

    if [[ -r "${SERVER_ENV}" ]]; then
        # shellcheck disable=SC1090
        source "${SERVER_ENV}"
    else
        PORT="${ENV_PORT}"
        TUIC_PORT="${ENV_TUIC_PORT}"
        SNELL_PORT="${ENV_SNELL_PORT}"
    fi

    if [[ -n "${ENV_PORT}" ]]; then
        PORT="${ENV_PORT}"
    fi

    if [[ -n "${ENV_TUIC_PORT}" ]]; then
        TUIC_PORT="${ENV_TUIC_PORT}"
    fi

    if [[ -n "${ENV_SNELL_PORT}" ]]; then
        SNELL_PORT="${ENV_SNELL_PORT}"
    fi
}

TMP_DIR=""
ACTIVE_WORK_DIR=""

dir_free_kb() {
    local target_dir="$1"
    df -Pk "${target_dir}" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

report_dir_space() {
    local target_dir="$1"
    df -Pk "${target_dir}" 2>/dev/null |
        awk -v dir="${target_dir}" 'NR == 2 { printf "      目录：%s 可用 %d MB（已用 %s）\n", dir, int($4 / 1024), $5 }' >&2 || true
    df -Pi "${target_dir}" 2>/dev/null |
        awk -v dir="${target_dir}" 'NR == 2 { printf "      inode：%s 可用 %s（已用 %s）\n", dir, $4, $5 }' >&2 || true
}

dir_is_executable() {
    local target_dir="$1"
    local probe=""
    probe="$(mktemp "${target_dir}/mihomo-exec.XXXXXX" 2>/dev/null)" || return 1
    if printf '#!/bin/sh\nexit 0\n' >"${probe}" 2>/dev/null &&
        chmod 0700 "${probe}" 2>/dev/null &&
        "${probe}" >/dev/null 2>&1; then
        rm -f "${probe}"
        return 0
    fi
    rm -f "${probe}"
    return 1
}

create_work_dir() {
    local min_kb="${1:-16384}"
    local require_exec="${2:-0}"
    local -a candidates=()
    local -a checked=()
    local candidate="" resolved="" free_kb="" chosen="" created="" seen=""

    if [[ -n "${TMPDIR:-}" ]]; then
        candidates+=("${TMPDIR}")
    fi
    candidates+=("/var/tmp" "/tmp")
    if [[ -n "${HOME:-}" ]]; then
        candidates+=("${HOME}")
    fi
    if [[ "${require_exec}" == "1" ]]; then
        candidates+=("$(dirname "${BIN}")")
    fi

    for candidate in "${candidates[@]}"; do
        [[ -d "${candidate}" && -w "${candidate}" ]] || continue
        resolved="$(cd "${candidate}" 2>/dev/null && pwd -P)" || continue
        seen=0
        local existing=""
        for existing in "${checked[@]:-}"; do
            if [[ "${existing}" == "${resolved}" ]]; then
                seen=1
                break
            fi
        done
        [[ "${seen}" -eq 0 ]] || continue
        checked+=("${resolved}")

        free_kb="$(dir_free_kb "${resolved}" || true)"
        if ! [[ "${free_kb}" =~ ^[0-9]+$ ]] || (( 10#${free_kb} < 10#${min_kb} )); then
            if [[ -n "${TMPDIR:-}" && "${candidate}" == "${TMPDIR}" ]]; then
                warn "指定的 TMPDIR=${TMPDIR} 可用空间不足，改为自动选择其他目录。"
            fi
            continue
        fi
        if [[ "${require_exec}" == "1" ]] && ! dir_is_executable "${resolved}"; then
            if [[ -n "${TMPDIR:-}" && "${candidate}" == "${TMPDIR}" ]]; then
                warn "指定的 TMPDIR=${TMPDIR} 不支持执行文件，改为自动选择其他目录。"
            fi
            continue
        fi
        chosen="${resolved}"
        break
    done

    if [[ -z "${chosen}" ]]; then
        local exec_note=""
        if [[ "${require_exec}" == "1" ]]; then
            exec_note="且支持执行"
        fi
        error "找不到可用的临时目录（需要至少 $((min_kb / 1024)) MB 可用空间${exec_note}）。"
        for resolved in "${checked[@]:-}"; do
            [[ -n "${resolved}" ]] || continue
            report_dir_space "${resolved}"
        done
        die "请清理磁盘空间或调整挂载设置，也可通过 TMPDIR=/path/to/dir 指定可用目录。"
    fi

    created="$(mktemp -d "${chosen%/}/mihomo-install.XXXXXX")" ||
        die "无法在 ${chosen} 创建临时目录。"
    printf '%s\n' "${created}"
}

ensure_tmp_dir() {
    if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR}" && -w "${TMP_DIR}" ]]; then
        return 0
    fi
    TMP_DIR="$(create_work_dir 1024 0)"
}

clear_work_dir() {
    if [[ -n "${ACTIVE_WORK_DIR:-}" ]]; then
        rm -rf "${ACTIVE_WORK_DIR}" 2>/dev/null || true
        ACTIVE_WORK_DIR=""
    fi
}

curl_download() {
    local url="$1"
    local dest="$2"
    local max_time="${3:-120}"
    local label="${4:-文件}"
    local rc=0
    local dest_dir=""

    dest_dir="$(dirname "${dest}")"
    curl -fsSL \
        --retry 3 \
        --connect-timeout 15 \
        --max-time "${max_time}" \
        "${url}" \
        -o "${dest}" || rc=$?

    if [[ "${rc}" -ne 0 ]]; then
        rm -f "${dest}" 2>/dev/null || true
        if [[ "${rc}" -eq 23 ]]; then
            error "${label}写入临时文件失败（curl 退出码 23）：${dest}"
            error "通常是临时目录空间不足、inode 用尽或挂载限制，当前状态："
            report_dir_space "${dest_dir}"
            warn "可通过 TMPDIR=/有足够空间的目录 重新运行脚本。"
        else
            error "${label}下载失败（curl 退出码 ${rc}）：${url}"
        fi
        return "${rc}"
    fi
}

cleanup() {
    clear_work_dir
    if [[ -n "${TMP_DIR:-}" ]]; then
        rm -rf "${TMP_DIR}" 2>/dev/null || true
        TMP_DIR=""
    fi
}

trap cleanup EXIT

# ============================================================
# 基础函数
# ============================================================

C_RESET="" C_BOLD="" C_GREEN="" C_YELLOW="" C_RED="" C_CYAN=""

init_ui() {
    if [[ -t 1 && "${TERM:-dumb}" != "dumb" && -z "${NO_COLOR+x}" ]]; then
        C_RESET=$'\033[0m' C_BOLD=$'\033[1m'
        C_GREEN=$'\033[32m' C_YELLOW=$'\033[33m'
        C_RED=$'\033[31m' C_CYAN=$'\033[36m'
    fi
}

log() {
    printf '  %s[+]%s %s\n' "${C_GREEN}" "${C_RESET}" "$*"
}

warn() {
    printf '  %s[!]%s %s\n' "${C_YELLOW}" "${C_RESET}" "$*" >&2
}

error() {
    printf '  %s[x]%s %s\n' "${C_RED}" "${C_RESET}" "$*" >&2
}

title() {
    printf '\n%s%s%s\n' "${C_BOLD}" "$*" "${C_RESET}"
    printf '%s\n' '----------------------------------------------------'
}

section() {
    printf '\n%s%s%s\n' "${C_CYAN}" "$*" "${C_RESET}"
}

step() {
    section "[$1/6] $2"
}

# 正常执行时收起包管理器、服务管理器的冗长输出；失败时保留原因。
run_quiet() {
    local label="$1"
    shift
    local output
    ensure_tmp_dir
    output="$(mktemp "${TMP_DIR}/command.XXXXXX")"
    if "$@" >"${output}" 2>&1; then
        rm -f "${output}"
    else
        error "${label}失败："
        tail -n 20 "${output}" >&2
        rm -f "${output}"
        return 1
    fi
}

die() {
    error "$*"
    exit 1
}

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "请使用 root 运行。"
    fi
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# ============================================================
# 交互输入
# ============================================================

# 用 `bash <(curl ...)` 运行时 stdin 还是终端，直接 read 没问题；
# 但用 `curl ... | bash` 运行时 stdin 是脚本正文，read 会读到脚本内容。
# 所以优先从 /dev/tty 读，两种方式都能正常交互。
ask() {
    local prompt="$1"
    local varname="$2"
    local value=""

    if [[ -r /dev/tty ]]; then
        read -r -p "${prompt}" value < /dev/tty || return 1
    else
        read -r -p "${prompt}" value || return 1
    fi

    printf -v "${varname}" '%s' "${value}"
}

interactive_available() {
    [[ -r /dev/tty ]] || [[ -t 0 ]]
}

pause() {
    # shellcheck disable=SC2034 # ask 通过变量名间接写入。
    local discard=""

    echo
    ask "按回车继续..." discard || true
}

confirm() {
    local prompt="$1"
    local answer=""

    ask "${prompt} [y/N]： " answer || return 1

    [[ "${answer}" == "y" || "${answer}" == "Y" ]]
}

# ============================================================
# 安装状态 / 服务状态
# ============================================================

service_exists() {
    local unit="$1"
    if [[ "${INIT_SYSTEM}" == "openrc" ]]; then
        [[ -f "/etc/init.d/${unit}" ]]
    else
        [[ -f "/etc/systemd/system/${unit}.service" ]] ||
            systemctl cat "${unit}.service" >/dev/null 2>&1
    fi
}

is_installed() {
    [[ -f "${SERVICE_FILE}" ]] || service_exists mihomo
}

service_is_active() {
    if [[ "${INIT_SYSTEM}" == "openrc" ]]; then
        rc-service "$1" status >/dev/null 2>&1
    else
        systemctl is-active --quiet "$1" >/dev/null 2>&1
    fi
}

service_action() {
    local action="$1" unit="$2"
    if [[ "${INIT_SYSTEM}" == "openrc" ]]; then
        run_quiet "${unit} ${action}" rc-service "${unit}" "${action}"
    else
        run_quiet "${unit} ${action}" systemctl "${action}" "${unit}"
    fi
}

service_enable() {
    if [[ "${INIT_SYSTEM}" == "openrc" ]]; then
        run_quiet "设置 $1 自启动" rc-update add "$1" default
    else
        run_quiet "设置 $1 自启动" systemctl enable "$1"
    fi
}

service_disable() {
    service_exists "$1" || return 0
    if [[ "${INIT_SYSTEM}" == "openrc" ]]; then
        service_action stop "$1" || true
        rc-update del "$1" default >/dev/null 2>&1 || true
    else
        systemctl disable --now "$1" >/dev/null 2>&1 || true
    fi
}

service_logs() {
    local unit="$1" lines="${2:-30}"
    if [[ "${INIT_SYSTEM}" == "openrc" ]]; then
        if [[ -f "${LOG_DIR}/${unit}.log" ]]; then
            tail -n "${lines}" "${LOG_DIR}/${unit}.log"
        else
            printf '  暂无 %s 日志（%s/%s.log）\n' "${unit}" "${LOG_DIR}" "${unit}"
        fi
    else
        journalctl -u "$unit" --no-pager -n "${lines}" || true
    fi
}

# 输出：运行中 / 已停止 / 未安装
unit_state() {
    if [[ "$1" == "snell" && "${SNELL_BACKEND}" == "mihomo" ]]; then
        printf '%s（mihomo 内置）\n' "$(unit_state mihomo)"
        return
    fi
    if ! service_exists "$1"; then
        echo "未安装"
    elif service_is_active "$1"; then
        echo "运行中"
    else
        echo "已停止"
    fi
}

start_managed_service() {
    local unit="$1"
    if ! service_action restart "${unit}"; then
        service_logs "${unit}"
        die "${unit} 启动失败。"
    fi
    sleep 2
    if ! service_is_active "${unit}"; then
        service_logs "${unit}"
        die "${unit} 未保持运行，请检查以上日志。"
    fi
    log "${unit} 正常运行。"
}

verify_listeners() {
    for _ in {1..5}; do
        if ! port_is_available "${PORT}" tcp &&
            ! port_is_available "${TUIC_PORT}" udp &&
            ! port_is_available "${SNELL_PORT}" tcp; then
            log "VLESS / TUIC / Snell 监听正常。"
            return 0
        fi
        sleep 1
    done
    check_listen tcp "${PORT}" "VLESS"
    check_listen udp "${TUIC_PORT}" "TUIC"
    check_listen tcp "${SNELL_PORT}" "Snell"
    service_logs mihomo
    [[ "${SNELL_BACKEND}" != "standalone" ]] || service_logs snell
    die "部分协议端口未监听，请检查配置及以上日志。"
}

# 检查某端口是否处于监听状态，打印带标记的一行。
# 注意 grep 无匹配会返回 1，这里必须 || true，否则 set -e 直接退出。
check_listen() {
    local proto="$1"
    local port="$2"
    local label="$3"
    local found=""

    if [[ -z "${port}" ]]; then
        printf "  [ -- ] %-6s %s %-6s 未配置\n" "${label}" "${proto}" "-"
        return
    fi

    if [[ "${proto}" == "udp" ]]; then
        found="$(ss -lunpH 2>/dev/null | grep -E ":${port}[[:space:]]" || true)"
    else
        found="$(ss -lntpH 2>/dev/null | grep -E ":${port}[[:space:]]" || true)"
    fi

    if [[ -n "${found}" ]]; then
        printf "  [ OK ] %-6s %s %-6s 正在监听\n" "${label}" "${proto}" "${port}"
    else
        printf "  [FAIL] %-6s %s %-6s 未监听\n" "${label}" "${proto}" "${port}"
    fi
}

# ============================================================
# 检查系统
# ============================================================

detect_platform() {
    local os_release="${1:-/etc/os-release}"
    [[ "$(uname -s)" == "Linux" ]] || die "仅支持 Linux 系统。"
    [[ -r "${os_release}" ]] || die "无法读取系统信息。"

    local ID="" PRETTY_NAME=""
    # shellcheck disable=SC1090
    source "${os_release}"
    OS_ID="${ID}"
    OS_NAME="${PRETTY_NAME:-${ID}}"

    case "${OS_ID}" in
        debian|ubuntu)
            INIT_SYSTEM="systemd"
            SNELL_BACKEND="standalone"
            SERVICE_FILE="/etc/systemd/system/mihomo.service"
            SNELL_SERVICE_FILE="/etc/systemd/system/snell.service"
            command_exists systemctl || die "${OS_NAME} 需要 systemd。"
            ;;
        alpine)
            INIT_SYSTEM="openrc"
            SNELL_BACKEND="mihomo"
            SERVICE_FILE="/etc/init.d/mihomo"
            SNELL_SERVICE_FILE="/etc/init.d/snell"
            # 不在容器中强行安装或替换 init；由宿主提供正常运行的 OpenRC。
            command_exists rc-service && command_exists rc-update ||
                die "Alpine 需要 OpenRC；请在已启用 OpenRC 的系统运行。"
            ;;
        *)
            die "不支持 ${OS_NAME}；支持 Debian、Ubuntu、Alpine。"
            ;;
    esac
}

check_os() {
    log "系统：${OS_NAME} · ${INIT_SYSTEM}"
    if [[ "${INIT_SYSTEM}" == "systemd" && ! -d /run/systemd/system ]]; then
        die "systemd 尚未运行，请在以 systemd 启动的系统中安装。"
    fi
}

# ============================================================
# 安装系统依赖
# ============================================================

install_dependencies() {

    log "安装 / 检查依赖..."

    if [[ "${OS_ID}" == "alpine" ]]; then
        run_quiet "安装 Alpine 依赖" apk add --no-cache \
            bash ca-certificates curl wget gzip unzip openssl \
            iproute2 procps nftables jq socat ||
            die "依赖安装失败，请检查 apk 软件源。"
    else
        run_quiet "更新软件源" apt-get update -qq || die "软件源更新失败。"
        run_quiet "安装系统依赖" apt-get install -y -qq \
            ca-certificates curl wget gzip unzip openssl \
            iproute2 procps nftables jq socat libstdc++6 || die "依赖安装失败。"
        if ! command_exists awk; then
            run_quiet "安装 awk" apt-get install -y -qq mawk || die "awk 安装失败。"
        fi
    fi

    local required_commands=(
        curl
        wget
        gzip
        openssl
        ip
        ss
        jq
        awk
        sed
        grep
    )
    if [[ "${SNELL_BACKEND}" == "standalone" ]]; then
        required_commands+=(unzip)
    fi

    local cmd

    for cmd in "${required_commands[@]}"; do
        if ! command_exists "${cmd}"; then
            die "缺少必要命令：${cmd}"
        fi
    done

    log "系统依赖检查通过。"
}

# ============================================================
# CPU 架构
# ============================================================

detect_arch() {
    ARCH="$(uname -m)"
    local user_arch="${ARCH}"

    # 内核可能为 64 位、用户空间却为 32 位，优先采用发行版包架构。
    if [[ "${OS_ID}" == "alpine" ]]; then
        user_arch="$(apk --print-arch)"
        # Alpine 的 armhf 基线是 ARMv6，与 Debian armhf（ARMv7）不同。
        [[ "${user_arch}" != "armhf" ]] || die "暂不支持 Alpine armhf（ARMv6）；请使用 ARMv7 或 ARM64。"
    elif command_exists dpkg; then
        user_arch="$(dpkg --print-architecture)"
    fi

    case "${user_arch}" in
        x86_64|amd64)
            TARGET_ARCH="amd64"
            SNELL_ARCH="amd64"
            ;;
        aarch64|arm64)
            TARGET_ARCH="arm64"
            SNELL_ARCH="aarch64"
            ;;
        armv7l|armv7|armv8l|armhf)
            TARGET_ARCH="armv7"
            SNELL_ARCH="armv7l"
            ;;
        *)
            die "不支持架构 ${user_arch}；支持 x86_64、ARM64、ARMv7。"
            ;;
    esac
    log "架构：${user_arch}（mihomo ${TARGET_ARCH} / Snell ${SNELL_ARCH}）"
}

# ============================================================
# 获取 mihomo 最新稳定版
# ============================================================

get_mihomo_release() {

    log "获取 mihomo 最新稳定版..."

    RELEASE_JSON="$(
        curl -fsSL \
            --retry 3 \
            --connect-timeout 10 \
            --max-time 30 \
            "https://api.github.com/repos/MetaCubeX/mihomo/releases/latest"
    )" || die "无法访问 GitHub API。"

    MIHOMO_VERSION="$(
        echo "${RELEASE_JSON}" |
        jq -r '.tag_name // empty'
    )"

    [[ -n "${MIHOMO_VERSION}" ]] ||
        die "无法获取 mihomo 版本。"

    log "mihomo 版本：${MIHOMO_VERSION}"
}

# ============================================================
# 根据 Release Asset 自动选择下载文件
# ============================================================

select_mihomo_asset() {
    local variants=() variant candidate
    case "${TARGET_ARCH}" in
        amd64) variants=(amd64-compatible amd64-v1 amd64) ;;
        arm64) variants=(arm64-v8 arm64) ;;
        armv7) variants=(armv7) ;;
        *) return 1 ;;
    esac
    for variant in "${variants[@]}"; do
        candidate="mihomo-linux-${variant}-${MIHOMO_VERSION}.gz"
        if jq -e --arg name "${candidate}" \
            'any(.assets[]; .name == $name)' <<<"${RELEASE_JSON}" >/dev/null; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    return 1
}

download_mihomo() {
    local asset=""
    asset="$(select_mihomo_asset)" || true

    [[ -n "${asset}" ]] ||
        die "没有找到 ${TARGET_ARCH} 对应的 mihomo Release 文件。"

    log "下载文件：${asset}"

    local download_url

    download_url="$(
        echo "${RELEASE_JSON}" |
        jq -r \
            --arg name "${asset}" \
            '.assets[] | select(.name == $name) | .browser_download_url'
    )"

    [[ -n "${download_url}" ]] ||
        die "无法获取下载地址。"

    clear_work_dir
    ACTIVE_WORK_DIR="$(create_work_dir 102400 1)"
    local gz_file="${ACTIVE_WORK_DIR}/mihomo.gz"
    local bin_file="${ACTIVE_WORK_DIR}/mihomo"

    if ! curl_download "${download_url}" "${gz_file}" 180 "mihomo"; then
        clear_work_dir
        die "下载 mihomo 失败。"
    fi

    if ! gzip -dc "${gz_file}" > "${bin_file}"; then
        error "解压 mihomo 失败，临时目录空间状态："
        report_dir_space "${ACTIVE_WORK_DIR}"
        clear_work_dir
        die "解压 mihomo 失败。"
    fi

    rm -f "${gz_file}"
    chmod +x "${bin_file}"

    if ! "${bin_file}" -v >/dev/null 2>&1; then
        clear_work_dir
        die "下载的 mihomo 无法运行。"
    fi

    if ! install -m 0755 "${bin_file}" "${BIN}"; then
        clear_work_dir
        die "安装 mihomo 失败。"
    fi

    clear_work_dir
    log "mihomo 安装完成。"
}

# ============================================================
# 创建系统用户
# ============================================================

create_system_user() {

    if ! id mihomo >/dev/null 2>&1; then

        log "创建 mihomo 系统用户..."

        if [[ "${OS_ID}" == "alpine" ]]; then
            if ! grep -q '^mihomo:' /etc/group; then
                addgroup -S mihomo
            fi
            adduser -S -D -H -s /sbin/nologin -G mihomo mihomo
        else
            useradd --system --user-group --no-create-home \
                --shell /usr/sbin/nologin mihomo
        fi
    fi

    mkdir -p \
        "${CONF_DIR}" \
        "${CLIENT_DIR}"

    touch "${USERS_FILE}"

    chown -R mihomo:mihomo "${CONF_DIR}"

    chmod 755 "${CONF_DIR}"
    chmod 700 "${CLIENT_DIR}"
    chmod 600 "${USERS_FILE}"
}

# ============================================================
# 公网 IPv4
# ============================================================

detect_ipv4() {

    log "检测公网 IPv4..."

    PUBLIC_IPV4=""

    local apis=(
        "https://api.ipify.org"
        "https://ipv4.icanhazip.com"
        "https://ifconfig.me/ip"
    )

    local api
    local result

    for api in "${apis[@]}"; do

        result="$(
            curl -4fsSL \
                --connect-timeout 5 \
                --max-time 10 \
                "${api}" 2>/dev/null |
            tr -d '[:space:]' || true
        )"

        if [[ "${result}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            PUBLIC_IPV4="${result}"
            break
        fi
    done

    [[ -n "${PUBLIC_IPV4}" ]] ||
        die "无法检测公网 IPv4。"

    log "公网 IPv4：${PUBLIC_IPV4}"
}

# ============================================================
# 公网 IPv6
# ============================================================

detect_ipv6() {

    log "检测公网 IPv6..."

    PUBLIC_IPV6=""

    local apis=(
        "https://api6.ipify.org"
        "https://ipv6.icanhazip.com"
    )

    local api
    local result

    for api in "${apis[@]}"; do

        result="$(
            curl -6fsSL \
                --connect-timeout 5 \
                --max-time 10 \
                "${api}" 2>/dev/null |
            tr -d '[:space:]' || true
        )"

        if [[ "${result}" == *:* ]]; then
            PUBLIC_IPV6="${result}"
            break
        fi
    done

    if [[ -n "${PUBLIC_IPV6}" ]]; then
        log "公网 IPv6：${PUBLIC_IPV6}"
    else
        warn "未检测到公网 IPv6。"
    fi
}

# ============================================================
# IPv6 / IP Forwarding
# ============================================================

configure_network() {

    log "配置 IPv4 / IPv6 网络参数..."

    mkdir -p /etc/sysctl.d
    cat > /etc/sysctl.d/99-mihomo-network.conf <<'EOF'
# mihomo network configuration

net.ipv4.ip_forward=1

net.ipv6.conf.all.disable_ipv6=0
net.ipv6.conf.default.disable_ipv6=0

net.ipv6.conf.all.forwarding=1
net.ipv6.conf.default.forwarding=1
EOF

    sysctl -p /etc/sysctl.d/99-mihomo-network.conf >/dev/null 2>&1 || true

    if [[ -n "${PUBLIC_IPV6}" ]]; then
        log "IPv6 已检测到并保持启用。"
    else
        warn "当前 VPS 没有可用公网 IPv6，不会人为伪造 IPv6 配置。"
    fi
}

# ============================================================
# BBR
# ============================================================

configure_bbr() {

    log "检测 BBR..."

    if [[ ! -f /proc/sys/net/ipv4/tcp_available_congestion_control ]]; then
        warn "当前内核无法检测 TCP 拥塞控制算法。"
        return
    fi

    local available
    available="$(
        cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null ||
        true
    )"

    if echo "${available}" | grep -qw bbr; then

        cat > /etc/sysctl.d/99-mihomo-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF

        sysctl -p /etc/sysctl.d/99-mihomo-bbr.conf >/dev/null 2>&1 || true

        local current
        current="$(
            cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null ||
            true
        )"

        if [[ "${current}" == "bbr" ]]; then
            log "BBR 已启用。"
        else
            warn "内核支持 BBR，但当前算法为：${current}"
        fi

    else

        warn "当前 Linux 内核没有 BBR。"
        warn "不会自动替换内核，以避免破坏 VPS。"

    fi
}

# ============================================================
# 选择并检查监听端口
# ============================================================

port_is_available() {
    local sockets flags="-lntH"
    [[ "${2:-tcp}" != "udp" ]] || flags="-lnuH"
    sockets="$(ss "${flags}" 2>/dev/null)" || die "无法读取监听端口，请检查 iproute2。"
    awk -v port="$1" '$4 ~ (":" port "$") { found = 1 } END { exit(found ? 1 : 0) }' <<<"${sockets}"
}

select_port() {
    if [[ -n "${PORT}" ]]; then
        [[ "${PORT}" =~ ^[0-9]+$ ]] &&
            (( PORT >= 1024 && PORT <= 65535 )) ||
            die "PORT 必须是 1024-65535 之间的整数。"
        return
    fi

    local candidate
    for _ in {1..100}; do
        candidate="$((20000 + ((RANDOM << 1 | RANDOM & 1)) % 40001))"
        if port_is_available "${candidate}"; then
            PORT="${candidate}"
            log "随机 VLESS 监听端口：${PORT}"
            return
        fi
    done

    die "无法找到可用的随机 TCP 端口。"
}

select_aux_port() {
    local variable_name="$1"
    local label="$2"
    local current="${!variable_name}"
    local proto="${3:-tcp}"
    local candidate

    if [[ -n "${current}" ]]; then
        [[ "${current}" =~ ^[0-9]+$ ]] &&
            (( current >= 1024 && current <= 65535 )) ||
            die "${label}端口必须是 1024-65535 之间的整数。"
        if ! port_is_available "${current}" "${proto}"; then
            die "${label}端口 ${current} 已被占用。"
        fi
        return
    fi

    for _ in {1..100}; do
        candidate="$((20000 + ((RANDOM << 1 | RANDOM & 1)) % 40001))"
        if [[ "${candidate}" != "${PORT}" && "${candidate}" != "${TUIC_PORT}" &&
              "${candidate}" != "${SNELL_PORT}" ]] && port_is_available "${candidate}" "${proto}"; then
            printf -v "${variable_name}" '%s' "${candidate}"
            log "随机 ${label}监听端口：${candidate}"
            return
        fi
    done

    die "无法为 ${label} 找到可用的随机端口。"
}

check_port() {
    log "检查 TCP ${PORT}..."

    if ! port_is_available "${PORT}"; then
        die "TCP ${PORT} 已被其他程序占用。"
    fi
}

# ============================================================
# 防火墙
# ============================================================

configure_firewall() {

    log "配置防火墙..."

    # UFW
    if command_exists ufw; then

        if ufw status 2>/dev/null |
            grep -q "Status: active"; then

            ufw allow "${PORT}/tcp" >/dev/null || true
            ufw allow "${PORT}/udp" >/dev/null || true
            ufw allow "${TUIC_PORT}/tcp" >/dev/null || true
            ufw allow "${TUIC_PORT}/udp" >/dev/null || true
            ufw allow "${SNELL_PORT}/tcp" >/dev/null || true

            log "UFW：已放行 VLESS ${PORT}、TUIC ${TUIC_PORT}、Snell ${SNELL_PORT}。"
        fi
    fi

    # firewalld
    if command_exists firewall-cmd; then

        if firewall-cmd --state >/dev/null 2>&1; then

            firewall-cmd \
                --permanent \
                --add-port="${PORT}/tcp" >/dev/null || true
            firewall-cmd --permanent --add-port="${PORT}/udp" >/dev/null || true
            firewall-cmd --permanent --add-port="${TUIC_PORT}/tcp" >/dev/null || true
            firewall-cmd --permanent --add-port="${TUIC_PORT}/udp" >/dev/null || true
            firewall-cmd --permanent --add-port="${SNELL_PORT}/tcp" >/dev/null || true

            firewall-cmd \
                --reload >/dev/null || true

            log "firewalld：已放行 VLESS ${PORT}、TUIC ${TUIC_PORT}、Snell ${SNELL_PORT}。"
        fi
    fi

    warn "如果 VPS 使用云厂商安全组，请放行 VLESS TCP ${PORT}、TUIC UDP ${TUIC_PORT}、Snell TCP ${SNELL_PORT}。"
}

# ============================================================
# 生成 UUID
# ============================================================

generate_uuid() {
    if command_exists uuidgen; then
        uuidgen
    elif [[ -r /proc/sys/kernel/random/uuid ]]; then
        # Linux 内核提供 UUID，Alpine 无需额外安装 uuid-runtime。
        local uuid
        read -r uuid < /proc/sys/kernel/random/uuid
        printf '%s\n' "${uuid}"
    else
        local hex variant
        hex="$(openssl rand -hex 16)"
        printf -v variant '%x' "$(( (16#${hex:16:1} & 3) | 8 ))"
        printf '%s-%s-4%s-%s%s-%s\n' "${hex:0:8}" "${hex:8:4}" \
            "${hex:13:3}" "${variant}" "${hex:17:3}" "${hex:20:12}"
    fi
}

# ============================================================
# 生成 Reality Key
# ============================================================

generate_reality_keypair() {

    log "生成 Reality KeyPair..."

    local output

    output="$("${BIN}" generate reality-keypair)" ||
        die "Reality KeyPair 生成失败。"

    PRIVATE_KEY="$(
        echo "${output}" |
        sed -n 's/^PrivateKey: *//p' |
        head -n1 |
        tr -d '[:space:]'
    )"

    PUBLIC_KEY="$(
        echo "${output}" |
        sed -n 's/^PublicKey: *//p' |
        head -n1 |
        tr -d '[:space:]'
    )"

    [[ -n "${PRIVATE_KEY}" ]] ||
        die "没有获取到 Reality PrivateKey。"

    [[ -n "${PUBLIC_KEY}" ]] ||
        die "没有获取到 Reality PublicKey。"

    log "Reality KeyPair 生成完成。"
}

# ============================================================
# Short ID
# ============================================================

generate_short_id() {

    SHORT_ID="$(openssl rand -hex 8)"

    log "Reality Short ID：${SHORT_ID}"
}

# ============================================================
# TUIC / Snell 凭据和服务
# ============================================================

generate_aux_credentials() {
    [[ -n "${TUIC_UUID}" ]] || TUIC_UUID="$(generate_uuid)"
    [[ -n "${TUIC_PASSWORD}" ]] || TUIC_PASSWORD="$(openssl rand -hex 16)"
    [[ -n "${SNELL_PSK}" ]] || SNELL_PSK="$(openssl rand -hex 16)"

    mkdir -p "${SNELL_CONF_DIR}"

    if [[ ! -s "${TUIC_CERT}" || ! -s "${TUIC_KEY}" ]]; then
        openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout "${TUIC_KEY}" \
            -out "${TUIC_CERT}" \
            -days 3650 \
            -subj "/CN=${SNI}" >/dev/null 2>&1 ||
            die "TUIC 证书生成失败。"
    fi

    chmod 600 "${TUIC_KEY}"
    chmod 644 "${TUIC_CERT}"

    # 证书位于 ${CONF_DIR}（mihomo SAFE_PATHS 允许的目录），
    # 由 root 通过 openssl 生成；私钥为 600 权限，必须让 mihomo 服务用户可读。
    chown mihomo:mihomo "${TUIC_KEY}" "${TUIC_CERT}" 2>/dev/null || true
}

write_snell_config() {
    mkdir -p "${SNELL_CONF_DIR}"

    # snell-server v4/v5 只接受 listen / psk / ipv6 / dns / egress-interface。
    # obfs、obfs-host 在 v4 之后已移除；version 由二进制本身决定，不是配置项。
    # 写入这些无效键会让服务端与开启 obfs 的客户端握手失败（表现为"能连上端口但不通"）。
    cat > "${SNELL_CONF_FILE}" <<EOF
[snell-server]
listen = 0.0.0.0:${SNELL_PORT}
psk = ${SNELL_PSK}
ipv6 = false
EOF

    chmod 600 "${SNELL_CONF_FILE}"
}

install_snell() {
    if [[ -z "${SNELL_URL:-}" && -x "${SNELL_BIN}" ]]; then
        local installed_snell_ver=""
        installed_snell_ver="$("${SNELL_BIN}" -v 2>&1 || true)"
        if printf '%s\n' "${installed_snell_ver}" | grep -Eq "snell-server v${SNELL_VERSION//./\\.}([^0-9]|$)"; then
            log "检测到已安装 Snell ${SNELL_VERSION}，跳过下载。"
            return 0
        fi
    fi

    command_exists unzip || die "缺少必要命令：unzip"

    local snell_url="${SNELL_URL:-https://dl.nssurge.com/snell/snell-server-v${SNELL_VERSION}-linux-${SNELL_ARCH}.zip}"
    log "下载 Snell ${SNELL_VERSION}（${SNELL_ARCH}）..."

    clear_work_dir
    ACTIVE_WORK_DIR="$(create_work_dir 16384 1)"
    local zip_file="${ACTIVE_WORK_DIR}/snell.zip"
    local snell_bin="${ACTIVE_WORK_DIR}/snell-server"
    local check_log="${ACTIVE_WORK_DIR}/snell-check.log"

    if ! curl_download "${snell_url}" "${zip_file}" 120 "Snell"; then
        clear_work_dir
        die "Snell 下载失败。"
    fi

    if ! unzip -p "${zip_file}" snell-server > "${snell_bin}"; then
        error "解压 Snell 失败，临时目录空间状态："
        report_dir_space "${ACTIVE_WORK_DIR}"
        clear_work_dir
        die "Snell 压缩包格式无效或临时目录空间不足。"
    fi

    rm -f "${zip_file}"
    chmod 0755 "${snell_bin}"

    if ! "${snell_bin}" -v >"${check_log}" 2>&1; then
        tail -n 10 "${check_log}" >&2 || true
        clear_work_dir
        die "Snell 无法运行：请检查 CPU 架构、glibc 和 libstdc++ 运行库。"
    fi

    if ! install -m 0755 "${snell_bin}" "${SNELL_BIN}"; then
        clear_work_dir
        die "安装 Snell 失败。"
    fi

    clear_work_dir
}

create_snell_systemd() {
    cat > "${SNELL_SERVICE_FILE}" <<EOF
[Unit]
Description=Snell v5 Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${SNELL_BIN} -c ${SNELL_CONF_FILE}
Restart=on-failure
RestartSec=3
User=root

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    service_enable snell
}

start_snell() {
    if [[ "${SNELL_BACKEND}" == "mihomo" ]]; then
        log "Snell v5 已由 mihomo 托管。"
    else
        start_managed_service snell
    fi
}

# ============================================================
# 初始化用户
# ============================================================

initialize_user() {

    if [[ -s "${USERS_FILE}" ]]; then

        FIRST_LINE="$(head -n1 "${USERS_FILE}")"

        DEFAULT_USERNAME="$(echo "${FIRST_LINE}" | cut -d'|' -f1)"
        DEFAULT_UUID="$(echo "${FIRST_LINE}" | cut -d'|' -f2)"

        return
    fi

    DEFAULT_USERNAME="user1"
    DEFAULT_UUID="$(generate_uuid)"

    echo "${DEFAULT_USERNAME}|${DEFAULT_UUID}" > "${USERS_FILE}"

    chmod 600 "${USERS_FILE}"

    log "初始用户：${DEFAULT_USERNAME}"
}

# ============================================================
# 写入 mihomo 配置
# ============================================================

write_config() {

    log "生成 mihomo 配置..."
    local listen_addr="0.0.0.0"
    [[ -z "${PUBLIC_IPV6:-}" ]] || listen_addr="::"

    cat > "${CONF_FILE}" <<EOF
mixed-port: 7890
mode: direct
log-level: info
ipv6: true

listeners:
  - name: vless-reality
    type: vless
    listen: "${listen_addr}"
    port: ${PORT}

    users:
EOF

    while IFS='|' read -r username uuid; do

        [[ -n "${username}" ]] || continue
        [[ -n "${uuid}" ]] || continue

        cat >> "${CONF_FILE}" <<EOF
      - username: ${username}
        uuid: ${uuid}
        flow: xtls-rprx-vision
EOF

    done < "${USERS_FILE}"

    cat >> "${CONF_FILE}" <<EOF

    reality-config:
      dest: ${DEST}
      private-key: ${PRIVATE_KEY}

      short-id:
        - ${SHORT_ID}

      server-names:
        - ${SNI}
EOF

    cat >> "${CONF_FILE}" <<EOF

  - name: tuic
    type: tuic
    listen: "${listen_addr}"
    port: ${TUIC_PORT}
    users:
      ${TUIC_UUID}: ${TUIC_PASSWORD}
    certificate: ${TUIC_CERT}
    private-key: ${TUIC_KEY}
    congestion-controller: bbr
    max-idle-time: 15000
    authentication-timeout: 1000
    alpn:
      - h3
EOF

    if [[ "${SNELL_BACKEND}" == "mihomo" ]]; then
        cat >> "${CONF_FILE}" <<EOF

  - name: snell
    type: snell
    listen: "${listen_addr}"
    port: ${SNELL_PORT}
    psk: "${SNELL_PSK}"
    version: 5
    udp: true
EOF
    fi

    chmod 600 "${CONF_FILE}"
    chown mihomo:mihomo "${CONF_FILE}"
}

# ============================================================
# 验证 mihomo 配置
# ============================================================

validate_config() {

    log "验证 mihomo 配置..."

    if "${BIN}" \
        -d "${CONF_DIR}" \
        -f "${CONF_FILE}" \
        -t >/dev/null 2>&1; then

        log "mihomo 配置验证通过。"

    else

        echo
        error "mihomo 配置验证失败。"
        echo

        "${BIN}" \
            -d "${CONF_DIR}" \
            -f "${CONF_FILE}" \
            -t || true

        return 1
    fi
}

# ============================================================
# 创建 systemd
# ============================================================

create_systemd() {

    log "创建 systemd 服务..."

    cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=mihomo VLESS Reality Server
Documentation=https://wiki.metacubex.one/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple

User=mihomo
Group=mihomo

ExecStart=${BIN} -d ${CONF_DIR} -f ${CONF_FILE}

Restart=on-failure
RestartSec=3

LimitNOFILE=1048576

NoNewPrivileges=true

PrivateTmp=true
ProtectHome=true
ProtectSystem=full

ReadWritePaths=${CONF_DIR}

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    service_enable mihomo
}

# ============================================================
# 启动 mihomo
# ============================================================

start_mihomo() {
    start_managed_service mihomo
}

# Alpine 使用 OpenRC 的进程监管，日志可通过 diagnose 查看。
create_openrc_service() {
    local unit="$1" binary="$2" args="$3" user="$4"
    local service_file="$5"
    cat > "${service_file}" <<EOF
#!/sbin/openrc-run
description="${unit} proxy server"
supervisor="supervise-daemon"
command="${binary}"
command_args="${args}"
command_user="${user}"
pidfile="/run/${unit}.pid"
respawn_delay=3
respawn_max=5
respawn_period=60
output_log="${LOG_DIR}/${unit}.log"
error_log="${LOG_DIR}/${unit}.log"

depend() {
    need net
    after firewall
}

start_pre() {
    checkpath --directory --mode 0755 --owner root:root "${LOG_DIR}"
    checkpath --file --mode 0640 --owner ${user} "${LOG_DIR}/${unit}.log"
}
EOF
    chmod 0755 "${service_file}"
    service_enable "${unit}"
}

create_services() {
    if [[ "${INIT_SYSTEM}" == "openrc" ]]; then
        # 迁移到内置入站后，旧独立 Snell 不应在下次开机时抢占端口。
        if service_exists snell; then
            service_disable snell
        fi
        create_openrc_service mihomo "${BIN}" "-d ${CONF_DIR} -f ${CONF_FILE}" \
            mihomo:mihomo "${SERVICE_FILE}"
    else
        create_systemd
        create_snell_systemd
    fi
}

# ============================================================
# 生成 VLESS URI
# ============================================================

make_vless_uri() {

    local uuid="$1"
    local username="$2"
    local address="$3"

    echo "vless://${uuid}@${address}:${PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp#mihomo-${username}"
}

make_tuic_uri() {
    local address="$1"
    echo "tuic://${TUIC_UUID}:${TUIC_PASSWORD}@${address}:${TUIC_PORT}?alpn=h3&congestion_control=bbr&udp_relay_mode=native&allow_insecure=1&sni=${SNI}#mihomo-tuic"
}

make_snell_line() {
    local address="$1"
    # 不能带 obfs：snell-server v5 不支持混淆，客户端开启会导致握手失败。
    echo "mihomo-snell = snell, ${address}, ${SNELL_PORT}, psk=${SNELL_PSK}, version=5, reuse=true, tfo=true"
}

# ============================================================
# 生成客户端配置
# ============================================================

generate_client_configs() {

    log "生成客户端配置..."

    mkdir -p "${CLIENT_DIR}"

    chmod 700 "${CLIENT_DIR}"

    local first_line
    first_line="$(head -n1 "${USERS_FILE}")"

    local username
    local uuid

    username="$(echo "${first_line}" | cut -d'|' -f1)"
    uuid="$(echo "${first_line}" | cut -d'|' -f2)"

    local uri

    uri="$(make_vless_uri "${uuid}" "${username}" "${PUBLIC_IPV4}")"

    echo "${uri}" > "${CLIENT_DIR}/vless-uri.txt"

    # --------------------------------------------------------
    # Mihomo / Clash Meta
    # --------------------------------------------------------

    cat > "${CLIENT_DIR}/mihomo.yaml" <<EOF
proxies:
  - name: mihomo-vless-reality
    type: vless
    server: ${PUBLIC_IPV4}
    port: ${PORT}
    uuid: ${uuid}
    udp: true
    tls: true
    servername: ${SNI}
    flow: xtls-rprx-vision
    client-fingerprint: chrome
    reality-opts:
      public-key: ${PUBLIC_KEY}
      short-id: ${SHORT_ID}
EOF

    # --------------------------------------------------------
    # sing-box
    # --------------------------------------------------------

    cat > "${CLIENT_DIR}/sing-box.json" <<EOF
{
  "outbounds": [
    {
      "type": "vless",
      "tag": "mihomo-vless-reality",
      "server": "${PUBLIC_IPV4}",
      "server_port": ${PORT},
      "uuid": "${uuid}",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "${SNI}",
        "utls": {
          "enabled": true,
          "fingerprint": "chrome"
        },
        "reality": {
          "enabled": true,
          "public_key": "${PUBLIC_KEY}",
          "short_id": "${SHORT_ID}"
        }
      }
    }
  ]
}
EOF

    # --------------------------------------------------------
    # V2RayN
    # --------------------------------------------------------

    echo "${uri}" > "${CLIENT_DIR}/v2rayn-vless.txt"

    cat > "${CLIENT_DIR}/tuic.yaml" <<EOF
proxies:
  - name: mihomo-tuic
    type: tuic
    server: ${PUBLIC_IPV4}
    port: ${TUIC_PORT}
    uuid: ${TUIC_UUID}
    password: ${TUIC_PASSWORD}
    alpn:
      - h3
    disable-sni: false
    reduce-rtt: true
    udp-relay-mode: native
    congestion-controller: bbr
    skip-cert-verify: true
    sni: ${SNI}
EOF

    cat > "${CLIENT_DIR}/tuic-uri.txt" <<EOF
$(make_tuic_uri "${PUBLIC_IPV4}")
EOF

    cat > "${CLIENT_DIR}/snell-surge.conf" <<EOF
$(make_snell_line "${PUBLIC_IPV4}")
EOF

    # --------------------------------------------------------
    # IPv6 URI
    # --------------------------------------------------------

    if [[ -n "${PUBLIC_IPV6}" ]]; then

        local ipv6_uri

        ipv6_uri="$(make_vless_uri "${uuid}" "${username}-IPv6" "[${PUBLIC_IPV6}]")"

        echo "${ipv6_uri}" > "${CLIENT_DIR}/vless-ipv6-uri.txt"

    fi

    chmod 600 "${CLIENT_DIR}"/*

    chown -R mihomo:mihomo "${CLIENT_DIR}"
}

# ============================================================
# 保存服务端信息
# ============================================================

save_info() {
    local name
    local settings=(PORT TUIC_PORT SNELL_PORT SNI DEST PUBLIC_IPV4 PUBLIC_IPV6
        PRIVATE_KEY PUBLIC_KEY SHORT_ID TUIC_UUID TUIC_PASSWORD SNELL_PSK SNELL_BACKEND MIHOMO_VERSION)
    # 使用 shell 转义，重载时不会误解释空格或特殊字符。
    for name in "${settings[@]}"; do
        printf '%s=%q\n' "${name}" "${!name}"
    done > "${SERVER_ENV}"
    chmod 600 "${SERVER_ENV}"
    chown mihomo:mihomo "${SERVER_ENV}"

    cat > "${INFO_FILE}" <<EOF
mihomo 多协议节点 · 脚本 ${SCRIPT_VERSION}
----------------------------------------------------
  内核    ${MIHOMO_VERSION}
  IPv4    ${PUBLIC_IPV4}
  IPv6    ${PUBLIC_IPV6:-未检测到}
  SNI     ${SNI}
  DEST    ${DEST}
  用户    ${DEFAULT_USERNAME} / ${DEFAULT_UUID}

VLESS Reality · TCP ${PORT}
$(make_vless_uri "${DEFAULT_UUID}" "${DEFAULT_USERNAME}" "${PUBLIC_IPV4}")

TUIC · UDP ${TUIC_PORT}
$(make_tuic_uri "${PUBLIC_IPV4}")
  使用自签证书，客户端需开启跳过证书验证。

Snell v5 · TCP ${SNELL_PORT}
$(make_snell_line "${PUBLIC_IPV4}")
  不使用 obfs；客户端需支持 Snell v5。

客户端配置：${CLIENT_DIR}
  mihomo.yaml / sing-box.json / v2rayn-vless.txt
  tuic.yaml / tuic-uri.txt / snell-surge.conf
EOF
    if [[ -n "${PUBLIC_IPV6}" ]]; then
        printf '\nVLESS IPv6\n%s\n' "$(cat "${CLIENT_DIR}/vless-ipv6-uri.txt")" >> "${INFO_FILE}"
    fi
    chmod 600 "${INFO_FILE}"
    chown mihomo:mihomo "${INFO_FILE}"
}

show_install_summary() {
    title "安装完成 · ${MIHOMO_VERSION}"
    printf '  地址    %s\n' "${PUBLIC_IPV4}"
    printf '  服务    mihomo %s · Snell %s\n' "$(unit_state mihomo)" "$(unit_state snell)"
    section "VLESS Reality · TCP ${PORT}"
    make_vless_uri "${DEFAULT_UUID}" "${DEFAULT_USERNAME}" "${PUBLIC_IPV4}"
    section "TUIC · UDP ${TUIC_PORT} · 自签证书"
    make_tuic_uri "${PUBLIC_IPV4}"
    section "Snell v5 · TCP ${SNELL_PORT}"
    make_snell_line "${PUBLIC_IPV4}"
    if [[ -n "${PUBLIC_IPV6}" ]]; then
        section "VLESS Reality · IPv6"
        make_vless_uri "${DEFAULT_UUID}" "${DEFAULT_USERNAME}-IPv6" "[${PUBLIC_IPV6}]"
    fi
    section "配置与管理"
    printf '  节点信息  %s\n  客户端    %s\n' "${INFO_FILE}" "${CLIENT_DIR}"
    printf '  管理菜单  bash %s\n' "$0"
    printf '  查看链接  bash %s info\n  连通诊断  bash %s diagnose\n\n' "$0" "$0"
}

# ============================================================
# 安装
# ============================================================

install_all() {
    require_root
    title "mihomo 多协议节点安装 · v${SCRIPT_VERSION}"

    step 1 "检查环境"
    check_os
    detect_arch
    install_dependencies

    step 2 "下载程序"
    get_mihomo_release
    download_mihomo
    # 提前检查 Snell 可执行性，避免停掉旧服务后才发现架构 / libc 不兼容。
    if [[ "${SNELL_BACKEND}" == "standalone" ]]; then
        install_snell
    else
        log "Snell v5 使用 mihomo 原生入站，无需 glibc 兼容层。"
    fi

    step 3 "准备节点"
    create_system_user
    detect_ipv4
    detect_ipv6
    local unit
    for unit in mihomo snell; do
        if service_exists "${unit}"; then
            service_action stop "${unit}" || die "无法停止旧 ${unit} 服务。"
        fi
    done
    # 清理未由服务管理器托管的旧实例，释放重装所需端口。
    pkill -x mihomo 2>/dev/null || true
    pkill -x snell-server 2>/dev/null || true
    sleep 1
    select_port
    select_aux_port TUIC_PORT "TUIC" udp
    select_aux_port SNELL_PORT "Snell" tcp
    [[ "${SNELL_PORT}" != "${PORT}" ]] || die "Snell 与 VLESS 不能使用相同 TCP 端口。"
    check_port
    generate_aux_credentials
    generate_reality_keypair
    generate_short_id
    initialize_user

    step 4 "写入配置"
    configure_network
    configure_bbr
    write_config
    validate_config
    if [[ "${SNELL_BACKEND}" == "standalone" ]]; then
        write_snell_config
    fi
    generate_client_configs
    save_info

    step 5 "注册服务与防火墙"
    create_services
    configure_firewall

    step 6 "启动并验证"
    start_mihomo
    start_snell
    verify_listeners
    show_install_summary
}

# ============================================================
# status
# ============================================================

show_status() {
    require_root
    title "服务状态 · ${INIT_SYSTEM}"
    printf '  mihomo  %s\n  Snell   %s\n' "$(unit_state mihomo)" "$(unit_state snell)"
    section "监听端口"
    check_listen tcp "${PORT}" "VLESS"
    check_listen udp "${TUIC_PORT}" "TUIC"
    check_listen tcp "${SNELL_PORT}" "Snell"
    printf '\n  节点链接：bash %s info\n  详细诊断：bash %s diagnose\n\n' "$0" "$0"
}

# ============================================================
# 查看节点信息
# ============================================================

show_nodes() {

    require_root

    [[ -f "${INFO_FILE}" ]] ||
        die "找不到 ${INFO_FILE}，请先安装节点。"

    cat "${INFO_FILE}"
}

# ============================================================
# 诊断
# ============================================================

diagnose() {
    require_root
    title "节点诊断 · ${INIT_SYSTEM}"
    printf '  mihomo  %s · Snell %s\n' "$(unit_state mihomo)" "$(unit_state snell)"
    section "监听端口"
    check_listen tcp "${PORT}" "VLESS"
    check_listen udp "${TUIC_PORT}" "TUIC"
    check_listen tcp "${SNELL_PORT}" "Snell"

    section "TUIC 证书"
    local cert_path="${TUIC_CERT}" key_path="${TUIC_KEY}" from_conf=""
    if [[ -r "${CONF_FILE}" ]]; then
        from_conf="$(awk '/^[[:space:]]*certificate:[[:space:]]*\// { print $2; exit }' "${CONF_FILE}")"
        [[ -z "${from_conf}" ]] || cert_path="${from_conf}"
        from_conf="$(awk '/^[[:space:]]*private-key:[[:space:]]*\// { print $2; exit }' "${CONF_FILE}")"
        [[ -z "${from_conf}" ]] || key_path="${from_conf}"
    fi
    if [[ -s "${cert_path}" && -s "${key_path}" ]]; then
        log "证书 / 私钥存在；私钥 $(stat -c '%U:%G %a' "${key_path}" 2>/dev/null || echo '权限未知')"
        if [[ "${key_path}" != "${CONF_DIR}/"* ]]; then
            error "私钥必须放在 ${CONF_DIR} 内，并同步修改 config.yaml。"
        fi
        if id mihomo >/dev/null 2>&1; then
            if command_exists runuser; then
                if runuser -u mihomo -- test -r "${key_path}"; then
                    log "mihomo 用户可读私钥。"
                else
                    error "mihomo 用户无法读取私钥，请检查属主和权限。"
                fi
            elif command_exists su; then
                # 通过位置参数传递路径，兼容 Alpine BusyBox su。
                if su -s /bin/sh -c 'test -r "$1"' mihomo sh "${key_path}"; then
                    log "mihomo 用户可读私钥。"
                else
                    error "mihomo 用户无法读取私钥，请检查属主和权限。"
                fi
            fi
        fi
    else
        error "证书或私钥缺失：${cert_path} / ${key_path}"
    fi

    section "配置校验"
    if [[ -x "${BIN}" && -r "${CONF_FILE}" ]]; then
        if run_quiet "mihomo 配置校验" "${BIN}" -d "${CONF_DIR}" -f "${CONF_FILE}" -t; then
            log "mihomo 配置有效。"
        fi
    else
        warn "尚未安装，跳过配置校验。"
    fi

    section "防火墙"
    local rules=""
    if command_exists ufw; then
        rules="$(ufw status 2>/dev/null || true)"
        if [[ "${rules}" == *"Status: active"* ]]; then
            if [[ -n "${TUIC_PORT}" && "${rules}" == *"${TUIC_PORT}/udp"* ]]; then
                log "UFW 已放行 TUIC UDP ${TUIC_PORT}。"
            else
                warn "请检查 UFW：ufw allow ${TUIC_PORT:-<端口>}/udp"
            fi
        fi
    fi
    if command_exists nft; then
        rules="$(nft list ruleset 2>/dev/null || true)"
        if [[ "${rules}" == *drop* || "${rules}" == *reject* ]]; then
            warn "nftables 存在拦截规则，请用 nft list ruleset 确认端口放行。"
        else
            log "未发现 nftables drop/reject 规则。"
        fi
    fi
    printf '  云安全组：TCP %s、UDP %s、TCP %s\n' \
        "${PORT:-未配置}" "${TUIC_PORT:-未配置}" "${SNELL_PORT:-未配置}"

    section "最近异常日志"
    local logs=""
    logs="$(service_logs mihomo 100 2>/dev/null | grep -iE 'error|warn|fail|tuic' | tail -n 10 || true)"
    printf '%s\n' "${logs:-  无异常记录；此结果不能单独证明连接正常。}"
    printf '\n  TUIC 使用自签证书，客户端需开启跳过证书验证。\n'
    printf '  仍无法连接时抓包：tcpdump -ni any udp port %s\n\n' "${TUIC_PORT:-<端口>}"
}

# ============================================================
# restart
# ============================================================

restart_service() {
    require_root
    is_installed || die "请先安装节点。"
    start_mihomo
    if service_exists snell; then
        start_snell
    fi
}

# ============================================================
# 添加用户
# ============================================================

add_user() {

    require_root

    local username="${1:-}"

    [[ -n "${username}" ]] ||
        die "用法：$0 add-user <username>"

    if ! [[ "${username}" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        die "用户名只能包含：字母、数字、.、_、-"
    fi

    if grep -q "^${username}|" "${USERS_FILE}" 2>/dev/null; then
        die "用户 ${username} 已存在。"
    fi

    local uuid
    uuid="$(generate_uuid)"

    echo "${username}|${uuid}" >> "${USERS_FILE}"

    chmod 600 "${USERS_FILE}"

    write_config
    validate_config

    service_action restart mihomo

    sleep 2

    if ! service_is_active mihomo; then

        warn "添加用户后 mihomo 启动失败。"

        service_logs mihomo

        exit 1
    fi

    local uri

    uri="$(make_vless_uri "${uuid}" "${username}" "${PUBLIC_IPV4}")"

    cat > "${CLIENT_DIR}/${username}.yaml" <<EOF
proxies:
  - name: mihomo-${username}
    type: vless
    server: ${PUBLIC_IPV4}
    port: ${PORT}
    uuid: ${uuid}
    udp: true
    tls: true
    servername: ${SNI}
    flow: xtls-rprx-vision
    client-fingerprint: chrome
    reality-opts:
      public-key: ${PUBLIC_KEY}
      short-id: ${SHORT_ID}
EOF

    cat > "${CLIENT_DIR}/${username}-sing-box.json" <<EOF
{
  "outbounds": [
    {
      "type": "vless",
      "tag": "mihomo-${username}",
      "server": "${PUBLIC_IPV4}",
      "server_port": ${PORT},
      "uuid": "${uuid}",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "${SNI}",
        "utls": {
          "enabled": true,
          "fingerprint": "chrome"
        },
        "reality": {
          "enabled": true,
          "public_key": "${PUBLIC_KEY}",
          "short_id": "${SHORT_ID}"
        }
      }
    }
  ]
}
EOF

    echo "${uri}" \
        > "${CLIENT_DIR}/${username}-v2rayn.txt"

    chmod 600 "${CLIENT_DIR}"/*

    chown -R mihomo:mihomo "${CLIENT_DIR}"

    title "用户添加成功"
    echo "用户名：${username}"
    echo "UUID：${uuid}"
    echo
    echo "VLESS URI："
    echo
    echo "${uri}"
    echo
}

# ============================================================
# 删除用户
# ============================================================

delete_user() {

    require_root

    local username="${1:-}"

    [[ -n "${username}" ]] ||
        die "用法：$0 del-user <username>"

    grep -q "^${username}|" "${USERS_FILE}" ||
        die "用户 ${username} 不存在。"

    local count

    count="$(grep -c '|' "${USERS_FILE}" || true)"

    if [[ "${count}" -le 1 ]]; then
        die "不能删除最后一个用户。"
    fi

    cp "${USERS_FILE}" "${USERS_FILE}.bak"

    grep -v "^${username}|" \
        "${USERS_FILE}.bak" \
        > "${USERS_FILE}"

    write_config

    if ! validate_config; then

        cp "${USERS_FILE}.bak" "${USERS_FILE}"

        write_config

        die "删除用户失败，已恢复原配置。"
    fi

    if ! ( service_action restart mihomo && sleep 2 && service_is_active mihomo ); then
        cp "${USERS_FILE}.bak" "${USERS_FILE}"
        write_config
        service_action restart mihomo || true
        die "删除用户后 mihomo 启动失败，已恢复原配置。"
    fi

    rm -f "${USERS_FILE}.bak"
    rm -f \
        "${CLIENT_DIR}/${username}.yaml" \
        "${CLIENT_DIR}/${username}-sing-box.json" \
        "${CLIENT_DIR}/${username}-v2rayn.txt"

    log "用户 ${username} 已删除。"
}

# ============================================================
# 用户列表
# ============================================================

list_users() {

    require_root

    title "用户列表"

    if [[ ! -s "${USERS_FILE}" ]]; then
        echo "没有用户。"
        return
    fi

    printf "%-24s %s\n" "USERNAME" "UUID"
    printf "%-24s %s\n" "--------" "----"

    while IFS='|' read -r username uuid; do

        [[ -n "${username}" ]] || continue

        printf "%-24s %s\n" \
            "${username}" \
            "${uuid}"

    done < "${USERS_FILE}"

    echo
}

# ============================================================
# 卸载
# ============================================================

uninstall_all() {

    require_root

    title "卸载 mihomo / Snell"
    echo "将删除："
    echo
    echo "  ${BIN}"
    echo "  ${CONF_DIR}"
    echo "  ${SERVICE_FILE}"
    echo "  ${SNELL_BIN} / ${SNELL_CONF_DIR} / ${SNELL_SERVICE_FILE}"
    echo
    echo "并删除本脚本创建的 BBR / 网络 sysctl 文件。"
    echo

    local answer=""

    # 走 ask() 而不是裸 read：通过 `curl ... | bash` 运行时
    # stdin 是脚本正文，裸 read 会读到脚本内容而不是用户输入。
    ask "确认卸载？输入 YES： " answer ||
        die "无法读取输入，已取消。"

    [[ "${answer}" == "YES" ]] ||
        die "已取消。"

    service_disable mihomo
    service_disable snell

    rm -f "${SERVICE_FILE}" "${SNELL_SERVICE_FILE}"
    rm -f "${BIN}" "${SNELL_BIN}"

    if [[ "${INIT_SYSTEM}" == "systemd" ]]; then
        systemctl daemon-reload
    fi

    rm -rf "${CONF_DIR}"
    rm -rf "${SNELL_CONF_DIR}"
    rm -f "${LOG_DIR}/mihomo.log" "${LOG_DIR}/snell.log"
    rmdir "${LOG_DIR}" 2>/dev/null || true

    rm -f /etc/sysctl.d/99-mihomo-bbr.conf
    rm -f /etc/sysctl.d/99-mihomo-network.conf

    # 删除持久化文件不会撤销当前内核参数，由系统在下次启动时重新加载。
    echo
    echo "mihomo 已卸载。"
    echo "网络参数配置已删除，当前内核参数需重启后按系统配置重新加载。"
    echo
    echo "注意：没有自动删除防火墙规则。"
}

# ============================================================
# 交互菜单
# ============================================================

# 菜单里的动作统一放进子 shell 执行。
# 原因：脚本里到处是 die()（内部就是 exit 1），
# 在主 shell 直接调用会把整个菜单一起带走。
# 子 shell 不会继承 EXIT trap，所以 TMP_DIR 也不会被提前清理。
run_action() {
    local rc=0
    # 不把子 shell 放进 || 条件，否则 Bash 会在整个动作中忽略 errexit。
    set +e
    (
        set -e
        TMP_DIR=""
        ACTIVE_WORK_DIR=""
        trap cleanup EXIT
        "$@"
    )
    rc=$?
    set -e
    if [[ "${rc}" -ne 0 ]]; then
        warn "操作未完成（退出码 ${rc}），请查看以上错误。"
    fi
    return 0
}

menu_header() {
    title "mihomo 节点管理 · v${SCRIPT_VERSION}"
    printf '  服务    mihomo %s · Snell %s\n' "$(unit_state mihomo)" "$(unit_state snell)"
    if is_installed; then
        printf '  地址    %s\n' "${PUBLIC_IPV4:-未知}"
        printf '  端口    VLESS %s/TCP · TUIC %s/UDP · Snell %s\n' \
            "${PORT:-未知}" "${TUIC_PORT:-未知}" "${SNELL_PORT:-未知}"
    else
        printf '  节点    尚未安装\n'
    fi
    printf '\n'
    printf '%s\n' \
        '  1) 安装 / 重装' \
        '  2) 节点链接 / 客户端配置' \
        '  3) 服务状态' \
        '  4) 连通性诊断' \
        '  5) 重启服务' \
        '  6) 用户管理' \
        '  7) 卸载' \
        '  0) 退出'
    printf '\n'
}

user_menu() {

    local choice=""
    local username=""

    while true; do

        title "用户管理"
        echo "  1) 用户列表"
        echo "  2) 添加用户"
        echo "  3) 删除用户"
        echo "  0) 返回主菜单"
        echo "------------------------------------------------------------"
        echo

        ask "请选择 [0-3]： " choice || return 0

        case "${choice}" in

            1)
                run_action list_users
                pause
                ;;

            2)
                if ask "新用户名（字母/数字/.、_、-）： " username; then
                    run_action add_user "${username}"
                fi
                pause
                ;;

            3)
                run_action list_users

                if ask "要删除的用户名： " username; then
                    run_action delete_user "${username}"
                fi
                pause
                ;;

            0)
                return 0
                ;;

            *)
                warn "无效选择：${choice}"
                ;;
        esac
    done
}

main_menu() {

    require_root

    local choice=""

    while true; do

        # 安装/卸载会改写 server.env，
        # 动作跑在子 shell 里不会影响主 shell 的变量，
        # 所以每轮都重新载入一次，界面才不会显示旧端口。
        refresh_settings

        menu_header

        ask "请选择 [0-7]： " choice || return 0

        case "${choice}" in

            1)
                if is_installed; then
                    echo
                    warn "检测到已安装。重装会重新生成 Reality 密钥对和 short-id，"
                    warn "现有 VLESS 客户端配置将全部失效，需要重新导入。"
                    echo

                    if ! confirm "确认继续重装？"; then
                        echo "已取消。"
                        pause
                        continue
                    fi
                fi

                run_action install_all
                pause
                ;;

            2)
                run_action show_nodes
                pause
                ;;

            3)
                run_action show_status
                pause
                ;;

            4)
                run_action diagnose
                pause
                ;;

            5)
                run_action restart_service
                pause
                ;;

            6)
                user_menu
                ;;

            7)
                run_action uninstall_all
                pause
                ;;

            0)
                echo
                echo "退出。"
                return 0
                ;;

            *)
                warn "无效选择：${choice}"
                pause
                ;;
        esac
    done
}

# ============================================================
# 用法
# ============================================================

usage() {
    echo
    title "mihomo 多协议节点 · v${SCRIPT_VERSION}"
    echo "支持 Debian / Ubuntu（systemd）、Alpine（OpenRC）"
    echo "架构 x86_64 / ARM64 / ARMv7；Alpine 先 apk add --no-cache bash curl"
    echo
    echo "用法：不带参数进入菜单，或使用子命令："
    echo
    echo "  $0                     # 交互菜单"
    echo "  $0 menu"
    echo "  $0 install"
    echo "  $0 status"
    echo "  $0 info                # 只打印节点信息"
    echo "  $0 diagnose            # 连通性诊断"
    echo "  $0 restart"
    echo "  $0 add-user <username>"
    echo "  $0 del-user <username>"
    echo "  $0 list-user"
    echo "  $0 uninstall"
    echo
}

# ============================================================
# Main
# ============================================================

main() {

    local command="${1:-}"

    if [[ "${command}" =~ ^PORT=([0-9]+)$ ]]; then
        PORT="${BASH_REMATCH[1]}"
        ENV_PORT="${PORT}"
        shift
        command="${1:-}"
    fi

    init_ui
    case "${command}" in
        -h|--help|help) usage; return ;;
    esac
    detect_platform
    refresh_settings

    # 无参数：能交互就进菜单。
    # 不能交互（例如 CI、cron、`curl | bash` 且没有 /dev/tty）时，
    # 保持旧行为直接安装，避免自动化调用卡在菜单上。
    if [[ -z "${command}" ]]; then

        if interactive_available; then
            main_menu
            return
        fi

        command="install"
    fi

    case "${command}" in

        menu)
            main_menu
            ;;

        install)
            install_all
            ;;

        status)
            show_status
            ;;

        info|node|nodes)
            show_nodes
            ;;

        diagnose|doctor|check)
            diagnose
            ;;

        restart)
            restart_service
            ;;

        add-user)
            add_user "${2:-}"
            ;;

        del-user)
            delete_user "${2:-}"
            ;;

        list-user|list-users)
            list_users
            ;;

        uninstall)
            uninstall_all
            ;;

        -h|--help|help)
            usage
            ;;

        *)
            usage
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
